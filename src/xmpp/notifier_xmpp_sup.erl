%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_sup.erl
%%% Purpose : Supervisor for the XMPP push component
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Started only with `XMPP_COMPONENT_ENABLED=true'.
%%%
%%% Children, in start order:
%%% <ol>
%%%   <li>`notifier_xmpp_workers' - a `simple_one_for_one' supervisor of
%%%       temporary delivery workers. It is a sibling of the component, not
%%%       under it, so a component crash or restart never kills a worker
%%%       in the middle of its token bookkeeping;</li>
%%%   <li>{@link notifier_xmpp_keeper} - starts the connection
%%%       ({@link notifier_xmpp_component}) and restarts it after any exit
%%%       with bounded exponential backoff (no tight loop, never
%%%       permanently down).</li>
%%% </ol>
%%% Neither child is expected to crash (the workers supervisor has only
%%% temporary children, the keeper only waits and restarts). On shutdown
%%% the keeper goes first (the component closes the stream), then
%%% in-flight workers get up to 5 s to finish.
%%% @end
-module(notifier_xmpp_sup).
-behaviour(supervisor).

-export([start_link/1, start_worker/1, start_worker_link/1, init/1]).

-define(WORKERS, notifier_xmpp_workers).

-spec start_link(map()) -> supervisor:startlink_ret().
start_link(Cfg) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, {top, Cfg}).

%% @doc Run `Fun' in a new temporary, supervised worker.
-spec start_worker(fun(() -> term())) -> supervisor:startchild_ret().
start_worker(Fun) ->
    supervisor:start_child(?WORKERS, [Fun]).

%% @private
%% The worker traps exits so the supervisor's `shutdown' signal does not
%% kill it at once: it finishes its delivery (token bookkeeping included)
%% and is killed only if it is still running after the 5 s shutdown time.
-spec start_worker_link(fun(() -> term())) -> {ok, pid()}.
start_worker_link(Fun) ->
    {ok,
        proc_lib:spawn_link(fun() ->
            process_flag(trap_exit, true),
            Fun()
        end)}.

init({top, Cfg}) ->
    Children = [
        #{
            id => ?WORKERS,
            start => {supervisor, start_link, [{local, ?WORKERS}, ?MODULE, workers]},
            type => supervisor,
            shutdown => infinity
        },
        #{
            id => notifier_xmpp_keeper,
            start => {notifier_xmpp_keeper, start_link, [Cfg]},
            shutdown => 10000
        }
    ],
    {ok, {#{strategy => one_for_one, intensity => 3, period => 60}, Children}};
init(workers) ->
    Worker = #{
        id => worker,
        start => {?MODULE, start_worker_link, []},
        restart => temporary,
        shutdown => 5000
    },
    {ok, {#{strategy => simple_one_for_one, intensity => 0, period => 1}, [Worker]}}.
