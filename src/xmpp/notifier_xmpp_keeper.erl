%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_keeper.erl
%%% Purpose : Restart the XMPP component with bounded exponential backoff
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Owns (links to) {@link notifier_xmpp_component}. A supervisor restarts
%%% a crashing child at once and gives up after its intensity, which is
%%% either a tight loop or a permanent outage. The keeper does neither:
%%% when the component exits for any reason it is started again after a
%%% delay that doubles from `restart_min_ms' (default 5 s) up to
%%% `restart_max_ms' (default 5 min). The delay resets once a component
%%% has stayed up for `restart_stable_ms' (default 10 min).
%%%
%%% Connection failures do not reach the keeper: the component handles
%%% them itself with its own reconnect backoff. The keeper only sees
%%% crashes (bugs) and failed starts.
%%%
%%% Every restart is counted in `notifier_xmpp_component_restarts_total';
%%% while waiting, `status/0' is `restarting' and health shows it.
%%% @end
-module(notifier_xmpp_keeper).
-behaviour(gen_server).

-include("notifier.hrl").

-export([start_link/1, status/0, info/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

-record(st, {
    cfg :: map(),
    start :: fun((map()) -> term()),
    pid :: pid() | undefined,
    timer :: reference() | undefined,
    delay :: pos_integer(),
    min :: pos_integer(),
    max :: pos_integer(),
    stable :: non_neg_integer(),
    started_at :: integer() | undefined,
    tick :: reference() | undefined,
    restarts = 0 :: non_neg_integer()
}).

-spec start_link(map()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% @doc `running' | `restarting' | `down' (keeper itself not running).
-spec status() -> running | restarting | down.
status() ->
    try
        maps:get(state, gen_server:call(?MODULE, info, 1000))
    catch
        exit:_ -> down
    end.

-spec info() -> map().
info() ->
    gen_server:call(?MODULE, info, 1000).

%% -------------------------------------------------------------------

init(Cfg) ->
    process_flag(trap_exit, true),
    Min = maps:get(restart_min_ms, Cfg, 5000),
    S = #st{
        cfg = Cfg,
        start = maps:get(keeper_start, Cfg, fun notifier_xmpp_component:start_link/1),
        delay = Min,
        min = Min,
        max = max(Min, maps:get(restart_max_ms, Cfg, 300000)),
        stable = maps:get(restart_stable_ms, Cfg, 600000)
    },
    {ok, start_child(S)}.

%% gen_server error reports and sys:get_status/1 never show the shared
%% secret (sys:get_state/1 returns the raw state, where it is wrapped).
format_status(Status) ->
    maps:map(
        fun
            (state, #st{cfg = Cfg} = S) -> S#st{cfg = notifier_xmpp_redact:scrub_cfg(Cfg)};
            (message, Msg) -> notifier_xmpp_redact:message_tag(Msg);
            (reason, Reason) -> notifier_xmpp_redact:message_tag(Reason);
            (log, _) -> [];
            (_, V) -> V
        end,
        Status
    ).

handle_call(info, _From, #st{pid = Pid, restarts = N, delay = D} = S) ->
    State =
        case Pid of
            undefined -> restarting;
            _ -> running
        end,
    {reply,
        #{
            state => State,
            restarts => N,
            next_delay_ms => D,
            min_ms => S#st.min,
            max_ms => S#st.max,
            stable_ms => S#st.stable
        },
        S};
handle_call(_, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_, S) ->
    {noreply, S}.

handle_info({'EXIT', Pid, Reason}, #st{pid = Pid} = S) ->
    Now = erlang:monotonic_time(millisecond),
    S1 =
        case Now - S#st.started_at >= S#st.stable of
            true -> S#st{delay = S#st.min};
            false -> S
        end,
    ?LOG_ERROR(#{what => xmpp_component_exited, reason => reason_tag(Reason), restart_in_ms => S1#st.delay}),
    notifier_metrics:xmpp_connected(false),
    %% Workers are siblings of the component and outlive it: the gauge is
    %% their live count, not 0. The next component refreshes it on start.
    notifier_metrics:xmpp_inflight(live_workers()),
    {noreply, schedule(S1#st{pid = undefined})};
%% No component is running, so nobody else lowers the gauge as the surviving
%% workers finish. Runs only while waiting to restart.
handle_info(inflight_tick, #st{pid = undefined, cfg = Cfg} = S) ->
    notifier_metrics:xmpp_inflight(live_workers()),
    {noreply, S#st{tick = erlang:send_after(refresh_ms(Cfg), self(), inflight_tick)}};
handle_info(inflight_tick, S) ->
    {noreply, S#st{tick = undefined}};
handle_info(restart, #st{pid = undefined} = S) ->
    {noreply, start_child(S#st{timer = undefined})};
handle_info(_Other, S) ->
    %% Includes the 'EXIT' of a start_link that failed (already handled).
    {noreply, S}.

terminate(_Reason, #st{pid = Pid}) when is_pid(Pid) ->
    exit(Pid, shutdown),
    receive
        {'EXIT', Pid, _} -> ok
    after 5000 ->
        exit(Pid, kill),
        ok
    end;
terminate(_Reason, _S) ->
    ok.

%% -------------------------------------------------------------------

start_child(#st{start = Start, cfg = Cfg} = S) ->
    Result =
        try
            Start(Cfg)
        catch
            C:R -> {error, {C, reason_tag(R)}}
        end,
    case Result of
        {ok, Pid} when is_pid(Pid) ->
            S#st{pid = Pid, started_at = erlang:monotonic_time(millisecond)};
        Other ->
            ?LOG_ERROR(#{
                what => xmpp_component_start_failed, reason => reason_tag(Other), restart_in_ms => S#st.delay
            }),
            schedule(S#st{pid = undefined})
    end.

schedule(#st{delay = D, max = Max, restarts = N} = S) ->
    notifier_metrics:xmpp_restart(),
    TRef = erlang:send_after(D, self(), restart),
    S#st{timer = TRef, tick = ensure_tick(S), delay = min(D * 2, Max), restarts = N + 1}.

ensure_tick(#st{tick = undefined, cfg = Cfg}) ->
    erlang:send_after(refresh_ms(Cfg), self(), inflight_tick);
ensure_tick(#st{tick = Tick}) ->
    Tick.

refresh_ms(Cfg) ->
    maps:get(inflight_refresh_ms, Cfg, 1000).

live_workers() ->
    try
        proplists:get_value(active, supervisor:count_children(notifier_xmpp_workers), 0)
    catch
        _:_ -> 0
    end.

reason_tag(R) when is_atom(R) -> R;
reason_tag({error, R}) -> reason_tag(R);
reason_tag(R) when is_tuple(R), tuple_size(R) > 0, is_atom(element(1, R)) -> element(1, R);
reason_tag(_) -> other.
