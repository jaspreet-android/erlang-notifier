%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_component.erl
%%% Purpose : XEP-0114 external component connection to the XMPP server
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% One TCP connection to the XMPP server's component listener
%%% (XEP-0114, `jabber:component:accept'), owned by this process for its
%%% whole life: connect, stream header, `<handshake/>' with
%%% `hex(sha1(StreamId ++ Secret))', then stanzas until the stream ends;
%%% on any loss it reconnects with bounded exponential backoff (+/-20%
%%% jitter, reset after a successful handshake).
%%%
%%% Publishes ({@link notifier_xmpp_push}) are delivered by temporary
%%% workers under `notifier_xmpp_workers', never in this process, so the
%%% connection is never blocked by FCM. Each job is tagged with the
%%% connection generation it arrived on; a result for an older generation
%%% (the connection dropped meanwhile) is discarded, never written to the
%%% new stream. Concurrency is bounded by `max_inflight' (excess publishes
%%% get a `wait' error at once); each job has a reply deadline
%%% (`delivery_timeout_ms'), after which the IQ is answered with a `wait'
%%% error. Workers are never killed: `notifier_dispatch:deliver/2' does
%%% token bookkeeping (`mark_success/1', dead-token `delete/1') after the
%%% provider answers, and killing it could skip that. An overdue worker
%%% keeps its `max_inflight' slot until it ends by itself; it is bounded
%%% by the provider HTTP timeout and the token-store pool timeout.
%%% `max_inflight' and the `notifier_xmpp_inflight' gauge count the live
%%% children of `notifier_xmpp_workers', not this process's own job map:
%%% workers outlive a component restart, so after one the new process
%%% still sees (and is limited by) the survivors, and a periodic refresh
%%% (`inflight_refresh_ms', default 1000) lowers the gauge as they end.
%%% @end
-module(notifier_xmpp_component).
-behaviour(gen_server).

-include("notifier.hrl").

-export([start_link/1, status/0, info/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

-ifdef(TEST).
-export([sample_state_for_test/2]).
-endif.

-define(NS_COMPONENT, <<"jabber:component:accept">>).
-define(NS_STREAM, <<"http://etherx.jabber.org/streams">>).
-define(NS_STREAM_ERRORS, <<"urn:ietf:params:xml:ns:xmpp-streams">>).

-record(job, {
    iq :: map(),
    gen :: non_neg_integer(),
    pid :: pid(),
    mref :: reference(),
    tref :: reference() | undefined,
    event_id :: binary(),
    replied = false :: boolean()
}).

-record(st, {
    cfg :: map(),
    phase = disconnected :: disconnected | handshaking | connected,
    sock :: gen_tcp:socket() | undefined,
    parser :: notifier_xmpp_xml:parser() | undefined,
    gen = 0 :: non_neg_integer(),
    backoff :: pos_integer(),
    timer :: reference() | undefined,
    ping :: reference() | undefined,
    jobs = #{} :: #{reference() => #job{}}
}).

-spec start_link(map()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% @doc `connected' | `connecting' | `disconnected' | `down' (process not running).
%% Never blocks for more than a second.
-spec status() -> connected | connecting | disconnected | down.
status() ->
    try
        gen_server:call(?MODULE, status, 1000)
    catch
        exit:{noproc, _} -> down;
        exit:_ -> disconnected
    end.

-spec info() -> map().
info() ->
    gen_server:call(?MODULE, info, 1000).

%% -------------------------------------------------------------------

init(Cfg) ->
    process_flag(trap_exit, true),
    notifier_metrics:xmpp_connected(false),
    self() ! connect,
    S = #st{cfg = Cfg, backoff = maps:get(reconnect_min_ms, Cfg)},
    %% Workers of a previous component process may still be running (they
    %% are siblings, not children): count them, do not assume zero.
    _ = inflight(S),
    schedule_inflight_tick(Cfg),
    {ok, S}.

%% gen_server error reports and sys:get_status/1 (not sys:get_state/1,
%% which returns the raw state): no secret, no parser buffer (partial
%% stanzas with device tokens), jobs reduced to their count. The last
%% message (raw XML from the server) and the reason are reduced to a tag
%% and the sys debug log is dropped for the same reason.
format_status(Status) ->
    maps:map(fun scrub_status/2, Status).

scrub_status(state, #st{cfg = Cfg, jobs = Jobs} = S) ->
    %% A plain map, not the #st{} record: `jobs' is reduced to a count,
    %% which the record's field type does not allow.
    #{
        cfg => notifier_xmpp_redact:scrub_cfg(Cfg),
        phase => S#st.phase,
        generation => S#st.gen,
        backoff_ms => S#st.backoff,
        socket_open => S#st.sock =/= undefined,
        inflight_jobs => map_size(Jobs)
    };
scrub_status(state, _Other) ->
    redacted;
scrub_status(message, Msg) ->
    notifier_xmpp_redact:message_tag(Msg);
scrub_status(reason, Reason) ->
    notifier_xmpp_redact:message_tag(Reason);
scrub_status(log, _) ->
    [];
scrub_status(_, V) ->
    V.

frames(Stack) ->
    [{M, F, arity(A)} || {M, F, A, _} <- lists:sublist(Stack, 3)].

arity(A) when is_list(A) -> length(A);
arity(A) -> A.

-ifdef(TEST).
sample_state_for_test(Cfg, Iq) ->
    Ref = make_ref(),
    Job = #job{iq = Iq, gen = 1, pid = self(), mref = Ref, event_id = <<"e1">>},
    #st{cfg = Cfg, backoff = 1000, jobs = #{Ref => Job}}.
-endif.

handle_call(status, _From, #st{phase = Phase} = S) ->
    Status =
        case Phase of
            connected -> connected;
            handshaking -> connecting;
            disconnected -> disconnected
        end,
    {reply, Status, S};
handle_call(info, _From, #st{phase = Phase, gen = Gen} = S) ->
    {reply, #{phase => Phase, generation => Gen, inflight => active_workers(S)}, S};
handle_call(_, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_, S) ->
    {noreply, S}.

%% A crash here would otherwise reach the proc_lib crash report with the
%% raw stanza (device token, notification content) in the stacktrace
%% arguments or the reason. Log the class, a reason tag and the frames
%% without arguments, then exit with a reason that carries no data.
handle_info(Msg, S) ->
    try
        handle_info_(Msg, S)
    catch
        Class:Reason:Stack ->
            Tag = reason_tag(Reason),
            ?LOG_ERROR(#{
                what => xmpp_component_crashed, class => Class, reason => Tag, where => frames(Stack)
            }),
            exit({xmpp_component_crashed, Class, Tag})
    end.

handle_info_(connect, #st{phase = disconnected} = S) ->
    {noreply, connect(S#st{timer = undefined})};
handle_info_({tcp, Sock, Data}, #st{sock = Sock, parser = P} = S) ->
    _ = inet:setopts(Sock, [{active, once}]),
    case notifier_xmpp_xml:feed(Data, P) of
        {ok, Events, P1} ->
            {noreply, events(Events, S#st{parser = P1})};
        {error, Reason} ->
            Cond =
                case Reason of
                    stanza_too_large -> <<"policy-violation">>;
                    _ -> <<"not-well-formed">>
                end,
            _ = raw_send(S, stream_error(Cond)),
            {noreply, disconnect({xml_error, Reason}, S)}
    end;
handle_info_({tcp_closed, Sock}, #st{sock = Sock} = S) ->
    {noreply, disconnect(tcp_closed, S)};
handle_info_({tcp_error, Sock, Reason}, #st{sock = Sock} = S) ->
    {noreply, disconnect({tcp_error, Reason}, S)};
handle_info_({send_failed, Gen, Reason}, #st{gen = Gen, phase = Phase} = S) when Phase =/= disconnected ->
    {noreply, disconnect({send_failed, Reason}, S)};
handle_info_({timeout, TRef, handshake_timeout}, #st{timer = TRef, phase = handshaking} = S) ->
    {noreply, disconnect(handshake_timeout, S#st{timer = undefined})};
handle_info_({timeout, TRef, ping}, #st{ping = TRef, phase = connected} = S) ->
    S1 = send(S, <<" ">>),
    {noreply, S1#st{ping = start_ping(S1)}};
handle_info_({xmpp_delivery, Ref, Outcome}, #st{jobs = Jobs} = S) ->
    case maps:take(Ref, Jobs) of
        error ->
            {noreply, S};
        {J, Jobs1} ->
            cancel(J#job.tref),
            erlang:demonitor(J#job.mref, [flush]),
            ?LOG_INFO(#{
                what => xmpp_delivery_done,
                event_id => J#job.event_id,
                status => outcome_status(Outcome),
                late => J#job.replied
            }),
            S1 = reply_unless_replied(J, Outcome, S#st{jobs = Jobs1}),
            {noreply, inflight(S1)}
    end;
handle_info_({timeout, _TRef, {delivery_timeout, Ref}}, #st{jobs = Jobs} = S) ->
    case maps:find(Ref, Jobs) of
        {ok, #job{replied = false} = J} ->
            %% Answer now (type `wait', so the push session is kept) but let
            %% the worker finish its token bookkeeping; it keeps its slot.
            ?LOG_WARNING(#{what => xmpp_delivery_timeout, event_id => J#job.event_id}),
            S1 = reply_unless_replied(J, timeout, S),
            {noreply, S1#st{jobs = Jobs#{Ref := J#job{replied = true, tref = undefined}}}};
        _ ->
            {noreply, S}
    end;
handle_info_({'DOWN', MRef, process, _Pid, Reason}, #st{jobs = Jobs} = S) ->
    case [{Ref, J} || {Ref, #job{mref = M} = J} <- maps:to_list(Jobs), M =:= MRef] of
        [{Ref, J}] ->
            cancel(J#job.tref),
            ?LOG_ERROR(#{what => xmpp_worker_exited, event_id => J#job.event_id, reason => reason_tag(Reason)}),
            S1 = reply_unless_replied(J, worker_crashed, S#st{jobs = maps:remove(Ref, Jobs)}),
            {noreply, inflight(S1)};
        [] ->
            {noreply, S}
    end;
handle_info_(inflight_tick, #st{cfg = Cfg} = S) ->
    %% Results of workers started by an earlier component process go to
    %% that dead process, so nothing here ever hears of them finishing:
    %% re-reading the worker count is what lets the gauge fall again.
    schedule_inflight_tick(Cfg),
    {noreply, inflight(S)};
handle_info_(_Other, S) ->
    {noreply, S}.

terminate(_Reason, #st{sock = Sock, phase = Phase} = S) when Sock =/= undefined ->
    _ =
        case Phase of
            connected -> raw_send(S, <<"</stream:stream>">>);
            _ -> ok
        end,
    _ = gen_tcp:close(Sock),
    notifier_metrics:xmpp_connected(false);
terminate(_Reason, _S) ->
    notifier_metrics:xmpp_connected(false).

%% -------------------------------------------------------------------
%% Connection lifecycle

connect(#st{cfg = Cfg, gen = Gen0} = S0) ->
    S = S0#st{gen = Gen0 + 1},
    #{host := Host, port := Port, domain := Domain} = Cfg,
    Opts = [
        binary,
        {packet, raw},
        {active, once},
        {nodelay, true},
        {keepalive, true},
        {send_timeout, 5000},
        {send_timeout_close, true}
    ],
    case gen_tcp:connect(Host, Port, Opts, maps:get(connect_timeout_ms, Cfg, 5000)) of
        {ok, Sock} ->
            Header = [
                <<"<?xml version='1.0'?><stream:stream xmlns='jabber:component:accept' ">>,
                <<"xmlns:stream='http://etherx.jabber.org/streams' to='">>,
                notifier_xmpp_xml:encode(Domain),
                <<"'>">>
            ],
            TRef = erlang:start_timer(maps:get(handshake_timeout_ms, Cfg, 10000), self(), handshake_timeout),
            S1 = S#st{
                phase = handshaking,
                sock = Sock,
                parser = notifier_xmpp_xml:new(maps:get(max_stanza_bytes, Cfg)),
                timer = TRef
            },
            send(S1, Header);
        {error, Reason} ->
            ?LOG_WARNING(#{what => xmpp_connect_failed, host => Host, port => Port, reason => Reason}),
            schedule_reconnect(S)
    end.

disconnect(Reason, #st{sock = Sock, phase = Phase} = S) ->
    case Sock of
        undefined -> ok;
        _ -> _ = gen_tcp:close(Sock)
    end,
    cancel(S#st.timer),
    cancel(S#st.ping),
    case Phase of
        connected -> ?LOG_WARNING(#{what => xmpp_disconnected, reason => Reason});
        _ -> ?LOG_WARNING(#{what => xmpp_connect_failed, reason => Reason})
    end,
    notifier_metrics:xmpp_connected(false),
    schedule_reconnect(S#st{
        phase = disconnected, sock = undefined, parser = undefined, timer = undefined, ping = undefined
    }).

schedule_reconnect(#st{backoff = B, cfg = Cfg} = S) ->
    Jitter = B div 5,
    Delay = max(1, B - Jitter + rand:uniform(2 * Jitter + 1) - 1),
    ?LOG_INFO(#{what => xmpp_reconnect_scheduled, delay_ms => Delay}),
    TRef = erlang:send_after(Delay, self(), connect),
    S#st{phase = disconnected, timer = TRef, backoff = min(B * 2, maps:get(reconnect_max_ms, Cfg))}.

events([], S) ->
    S;
events([E | Rest], S) ->
    S1 = event(E, S),
    case S1#st.phase =:= disconnected orelse S1#st.gen =/= S#st.gen of
        true -> S1;
        false -> events(Rest, S1)
    end.

event({stream_start, Attrs}, #st{phase = handshaking, cfg = #{secret := Secret}} = S) ->
    case maps:get(<<"id">>, Attrs, <<>>) of
        <<>> ->
            disconnect(missing_stream_id, S);
        Id ->
            Key = notifier_xmpp_redact:reveal(Secret),
            Digest = binary:encode_hex(crypto:hash(sha, <<Id/binary, Key/binary>>), lowercase),
            send(S, [<<"<handshake>">>, Digest, <<"</handshake>">>])
    end;
event(stream_end, S) ->
    _ = raw_send(S, <<"</stream:stream>">>),
    disconnect(stream_closed_by_server, S);
event({element, #{name := <<"error">>, ns := ?NS_STREAM} = El}, S) ->
    Cond =
        case
            [N || #{name := N, ns := ?NS_STREAM_ERRORS} <- notifier_xmpp_xml:children(El), N =/= <<"text">>]
        of
            [C | _] -> C;
            [] -> <<"undefined-condition">>
        end,
    ?LOG_ERROR(#{what => xmpp_stream_error, condition => Cond}),
    disconnect({stream_error, Cond}, S);
event({element, #{name := <<"handshake">>, ns := ?NS_COMPONENT}}, #st{phase = handshaking, cfg = Cfg} = S) ->
    cancel(S#st.timer),
    ?LOG_INFO(#{what => xmpp_connected, domain => maps:get(domain, Cfg), generation => S#st.gen}),
    notifier_metrics:xmpp_connected(true),
    S1 = S#st{phase = connected, timer = undefined, backoff = maps:get(reconnect_min_ms, Cfg)},
    S1#st{ping = start_ping(S1)};
event({element, _}, #st{phase = handshaking} = S) ->
    disconnect(unexpected_stanza_before_handshake, S);
event({element, El}, #st{phase = connected} = S) ->
    stanza(El, S);
event(_, S) ->
    S.

%% -------------------------------------------------------------------
%% Stanzas and deliveries

stanza(El, #st{cfg = Cfg} = S) ->
    case notifier_xmpp_push:handle(El, Cfg) of
        {drop, Reason} ->
            ?LOG_DEBUG(#{what => xmpp_stanza_dropped, reason => Reason}),
            notifier_metrics:xmpp_stanza(Reason),
            S;
        {reply, Reply, Reason} ->
            case Reason of
                disco_info -> ok;
                _ -> ?LOG_INFO(#{what => xmpp_publish_rejected, reason => Reason})
            end,
            notifier_metrics:xmpp_stanza(Reason),
            send(S, notifier_xmpp_xml:encode(Reply));
        {publish, Job} ->
            start_job(Job, S)
    end.

start_job(#{iq := Iq} = Job, #st{cfg = Cfg} = S) ->
    case active_workers(S) >= maps:get(max_inflight, Cfg) of
        true ->
            ?LOG_WARNING(#{what => xmpp_publish_rejected, reason => overloaded}),
            reply(notifier_xmpp_push:outcome_reply(overloaded, Iq), S);
        false ->
            case notifier_xmpp_push:build_event(Job, Cfg) of
                {error, _} ->
                    ?LOG_INFO(#{what => xmpp_publish_rejected, reason => invalid_event}),
                    notifier_metrics:xmpp_stanza(invalid_event),
                    send(
                        S,
                        notifier_xmpp_xml:encode(
                            notifier_xmpp_push:error_reply(Iq, <<"modify">>, <<"bad-request">>)
                        )
                    );
                {ok, #{id := EventId} = Event, Target} ->
                    spawn_job(Iq, EventId, Event, Target, S)
            end
    end.

spawn_job(Iq, EventId, Event, Target, #st{cfg = Cfg, jobs = Jobs, gen = Gen} = S) ->
    Ref = make_ref(),
    Self = self(),
    Fun = fun() -> Self ! {xmpp_delivery, Ref, safe_deliver(EventId, Event, Target)} end,
    StartWorker = maps:get(start_worker, Cfg, fun notifier_xmpp_sup:start_worker/1),
    case StartWorker(Fun) of
        {ok, Pid} when is_pid(Pid) ->
            MRef = erlang:monitor(process, Pid),
            TRef = erlang:start_timer(maps:get(delivery_timeout_ms, Cfg), self(), {delivery_timeout, Ref}),
            ?LOG_INFO(#{what => xmpp_publish_accepted, event_id => EventId}),
            J = #job{iq = Iq, gen = Gen, pid = Pid, mref = MRef, tref = TRef, event_id = EventId},
            inflight(S#st{jobs = Jobs#{Ref => J}});
        Other ->
            ?LOG_ERROR(#{what => xmpp_worker_start_failed, reason => reason_tag(Other)}),
            reply(notifier_xmpp_push:outcome_reply(worker_crashed, Iq), S)
    end.

%% Runs in the worker. A crash is caught here so the crash report (which
%% would carry the event and the device token in its stacktrace arguments)
%% is never logged; only the error class and a reason tag are.
safe_deliver(EventId, Event, Target) ->
    try
        notifier_dispatch:deliver(Event, Target)
    catch
        Class:Reason ->
            ?LOG_ERROR(#{
                what => xmpp_worker_crashed,
                event_id => EventId,
                class => Class,
                reason => reason_tag(Reason)
            }),
            worker_crashed
    end.

%% `worker_crashed' comes from safe_deliver/3, not from notifier_dispatch.
outcome_status(worker_crashed) -> worker_crashed;
outcome_status(Outcome) -> notifier_dispatch:status_of(Outcome).

reason_tag(R) when is_atom(R) -> R;
reason_tag(R) when is_tuple(R), tuple_size(R) > 0, is_atom(element(1, R)) -> element(1, R);
reason_tag(_) -> other.

reply_unless_replied(#job{replied = true}, _Outcome, S) ->
    S;
reply_unless_replied(
    #job{gen = Gen, iq = Iq, event_id = EventId}, Outcome, #st{gen = Gen, phase = connected} = S
) ->
    {_, Label} = R = notifier_xmpp_push:outcome_reply(Outcome, Iq),
    ?LOG_DEBUG(#{what => xmpp_publish_replied, event_id => EventId, result => Label}),
    reply(R, S);
reply_unless_replied(#job{event_id = EventId}, _Outcome, S) ->
    %% The connection this IQ arrived on is gone: never answer it on another.
    ?LOG_INFO(#{what => xmpp_reply_dropped, event_id => EventId, reason => stale_connection}),
    notifier_metrics:xmpp_stanza(reply_dropped),
    S.

reply({Reply, Label}, S) ->
    notifier_metrics:xmpp_stanza(Label),
    send(S, notifier_xmpp_xml:encode(Reply)).

inflight(S) ->
    notifier_metrics:xmpp_inflight(active_workers(S)),
    S.

%% Deliveries really running: the live children of the workers supervisor.
%% Unlike `jobs' this survives a component restart, when surviving workers
%% are no longer tracked here but still hold a provider connection and a
%% token-store slot. With no workers supervisor the tracked jobs are the
%% best answer there is.
active_workers(#st{jobs = Jobs}) ->
    try
        proplists:get_value(active, supervisor:count_children(notifier_xmpp_workers), 0)
    catch
        _:_ -> map_size(Jobs)
    end.

schedule_inflight_tick(Cfg) ->
    erlang:send_after(maps:get(inflight_refresh_ms, Cfg, 1000), self(), inflight_tick).

%% -------------------------------------------------------------------

send(#st{sock = undefined} = S, _Data) ->
    S;
send(#st{gen = Gen} = S, Data) ->
    case raw_send(S, Data) of
        ok ->
            S;
        {error, Reason} ->
            %% Handled from the mailbox so callers never deal with a
            %% half-torn-down state.
            self() ! {send_failed, Gen, Reason},
            S
    end.

raw_send(#st{sock = undefined}, _) -> {error, closed};
raw_send(#st{sock = Sock}, Data) -> gen_tcp:send(Sock, Data).

stream_error(Cond) ->
    [
        <<"<stream:error><">>,
        Cond,
        <<" xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error></stream:stream>">>
    ].

start_ping(#st{cfg = Cfg}) ->
    erlang:start_timer(maps:get(ping_interval_ms, Cfg, 60000), self(), ping).

cancel(undefined) ->
    ok;
cancel(TRef) ->
    _ = erlang:cancel_timer(TRef),
    ok.
