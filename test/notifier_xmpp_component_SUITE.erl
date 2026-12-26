%% SPDX-License-Identifier: Apache-2.0
%%
%% Protocol and lifecycle tests for the XEP-0114 push component.
%%
%% The real supervision tree (notifier_xmpp_sup: workers supervisor +
%% keeper + component) talks to a fake ejabberd: a gen_tcp listener on
%% port 0 driven by the test process. Only the provider call
%% (notifier_fcm:send/2) and the token store are mocked, so the real
%% notifier_dispatch:deliver/2 runs, including its bookkeeping calls.
%%
%% Synchronisation is by messages and bytes, not sleeps:
%% - the fake server reads exact bytes (expect/2) and fails on mismatch;
%% - the mocked provider tells the test which worker is delivering
%%   ({fcm_called, Worker, Token}) and "block-" tokens wait for
%%   {release, Outcome};
%% - the mocked token store reports bookkeeping ({bookkeeping, ...});
%% - sync/1 sends a disco#info get and expects its exact reply as the
%%   very next bytes, proving nothing else was written before it.
%% Only the delivery-timeout and backoff tests depend on timers, because
%% that is the behaviour under test; they assert lower bounds.
-module(notifier_xmpp_component_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(DOMAIN, <<"push.example.com">>).
-define(SECRET, <<"test-shared-secret">>).
-define(T, 5000).
-define(CLIENT_HEADER,
    <<"<?xml version='1.0'?><stream:stream xmlns='jabber:component:accept' ",
        "xmlns:stream='http://etherx.jabber.org/streams' to='push.example.com'>">>
).

all() ->
    [
        handshake_digest_and_disco,
        invalid_secret_disconnects_and_reconnects,
        oversized_stanza_is_policy_violation,
        malformed_xml_is_not_well_formed,
        stanza_validation_replies,
        sender_allow_list,
        publish_result_and_bookkeeping,
        permanent_and_temporary_errors,
        inflight_limit_and_release,
        timeout_replies_wait_and_worker_finishes,
        worker_crash_is_answered_component_survives,
        killed_worker_is_answered,
        late_reply_dropped_after_reconnect,
        component_crash_does_not_kill_worker,
        reconnect_backoff_doubles_and_caps,
        keeper_restarts_component_with_backoff,
        gauge_tracks_survivors_during_restart_backoff
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(prometheus),
    ok = notifier_metrics:setup(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}, {packet, raw}
    ]),
    {ok, Port} = inet:port(LSock),
    [{lsock, LSock}, {port, Port} | Config].

end_per_testcase(_Case, Config) ->
    stop_sup(),
    try
        meck:unload()
    catch
        _:_ -> ok
    end,
    _ = gen_tcp:close(?config(lsock, Config)),
    ok.

%% -------------------------------------------------------------------
%% Handshake and stream

handshake_digest_and_disco(Config) ->
    start(Config),
    _S = handshake(Config, <<"stream-id-1">>),
    ?assertEqual(connected, notifier_xmpp_component:status()),
    ?assertMatch(#{phase := connected, generation := 1, inflight := 0}, notifier_xmpp_component:info()).

invalid_secret_disconnects_and_reconnects(Config) ->
    start(Config),
    S1 = accept(Config),
    expect(S1, ?CLIENT_HEADER),
    send(S1, server_header(<<"id-1">>)),
    expect(S1, [<<"<handshake>">>, digest(<<"id-1">>, ?SECRET), <<"</handshake>">>]),
    ?assertEqual(connecting, notifier_xmpp_component:status()),
    %% What ejabberd sends when the digest does not match its secret.
    send(
        S1, <<"<stream:error><not-authorized xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error>">>
    ),
    expect_closed(S1),
    %% The component reconnects on its own, on a new generation.
    _S2 = handshake(Config, <<"id-2">>),
    ?assertMatch(#{phase := connected, generation := 2}, notifier_xmpp_component:info()).

oversized_stanza_is_policy_violation(Config) ->
    start(Config, #{max_stanza_bytes => 2048}),
    S = handshake(Config),
    send(S, [
        <<"<iq type='get' id='big' from='localhost' to='push.example.com'><x>">>, binary:copy(<<"a">>, 3000)
    ]),
    expect(
        S,
        <<"<stream:error><policy-violation xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error></stream:stream>">>
    ),
    expect_closed(S),
    _S2 = handshake(Config),
    ?assertMatch(#{phase := connected, generation := 2}, notifier_xmpp_component:info()).

malformed_xml_is_not_well_formed(Config) ->
    start(Config),
    S = handshake(Config),
    send(S, <<"<iq type=get/>">>),
    expect(
        S,
        <<"<stream:error><not-well-formed xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error></stream:stream>">>
    ),
    expect_closed(S),
    _S2 = handshake(Config),
    ?assertMatch(#{phase := connected, generation := 2}, notifier_xmpp_component:info()).

%% -------------------------------------------------------------------
%% Stanzas

stanza_validation_replies(Config) ->
    start(Config),
    S = handshake(Config),
    %% Addressed to another domain.
    send(S, publish(<<"w1">>, <<"localhost">>, <<"other.example.com">>, fields(<<"ok-w1">>))),
    expect(S, err(<<"w1">>, <<"localhost">>, <<"other.example.com">>, <<"cancel">>, <<"item-not-found">>)),
    %% Messages, presences and IQ responses are ignored (no reply at all).
    send(S, <<"<message from='localhost' to='push.example.com'><body>x</body></message>">>),
    send(S, <<"<presence from='localhost' to='push.example.com'/>">>),
    send(S, <<"<iq type='result' id='r1' from='localhost' to='push.example.com'/>">>),
    send(S, <<"<iq type='error' id='r2' from='localhost' to='push.example.com'/>">>),
    sync(S),
    %% Other IQ gets and sets.
    send(
        S,
        <<"<iq type='get' id='g1' from='localhost' to='push.example.com'><query xmlns='jabber:iq:version'/></iq>">>
    ),
    expect(S, err(<<"g1">>, <<"cancel">>, <<"service-unavailable">>)),
    send(
        S, <<"<iq type='set' id='g2' from='localhost' to='push.example.com'><foo xmlns='urn:example'/></iq>">>
    ),
    expect(S, err(<<"g2">>, <<"cancel">>, <<"service-unavailable">>)),
    %% Publish with the notification in the wrong namespace.
    send(
        S,
        <<"<iq type='set' id='n1' from='localhost' to='push.example.com'>",
            "<pubsub xmlns='http://jabber.org/protocol/pubsub'><publish node='n'><item>",
            "<notification xmlns='urn:xmpp:push:1'/></item></publish></pubsub></iq>">>
    ),
    expect(S, err(<<"n1">>, <<"modify">>, <<"bad-request">>)),
    %% Publish-options problems.
    BadRequest = [
        {<<"m1">>, [{<<"platform">>, <<"android">>}]},
        {<<"m2">>, [{<<"token">>, <<"ok-m2">>}, {<<"platform">>, <<"symbian">>}]},
        {<<"m3">>, [{<<"token">>, <<"ok-m3">>}, {<<"token">>, <<"ok-m3b">>}]},
        {<<"m4">>, [{<<"token">>, <<"has space">>}]}
    ],
    lists:foreach(
        fun({Id, F}) ->
            send(S, publish(Id, <<"localhost">>, ?DOMAIN, F)),
            expect(S, err(Id, <<"modify">>, <<"bad-request">>))
        end,
        BadRequest
    ),
    send(
        S,
        publish(<<"v1">>, <<"localhost">>, ?DOMAIN, [
            {<<"token">>, <<"ok-v1">>}, {<<"provider">>, <<"apns_voip">>}
        ])
    ),
    expect(S, err(<<"v1">>, <<"cancel">>, <<"feature-not-implemented">>)),
    ?assertNot(meck:called(notifier_fcm, send, '_')),
    ?assertMatch(#{phase := connected, generation := 1, inflight := 0}, notifier_xmpp_component:info()).

sender_allow_list(Config) ->
    start(Config),
    S = handshake(Config),
    Forbidden = [<<"evil.example">>, <<"bob@localhost">>, <<"localhost/res">>, <<"sub.localhost">>],
    lists:foreach(
        fun(From) ->
            send(S, publish(<<"f1">>, From, ?DOMAIN, fields(<<"ok-f1">>))),
            expect(S, err(<<"f1">>, From, ?DOMAIN, <<"auth">>, <<"forbidden">>))
        end,
        Forbidden
    ),
    ?assertNot(meck:called(notifier_fcm, send, '_')),
    %% The exact configured domain is accepted, case-insensitively.
    send(S, publish(<<"a1">>, <<"LocalHost">>, ?DOMAIN, fields(<<"ok-a1">>))),
    expect(S, <<"<iq type='result' id='a1' from='push.example.com' to='LocalHost'/>">>).

%% -------------------------------------------------------------------
%% Deliveries

publish_result_and_bookkeeping(Config) ->
    start(Config),
    S = handshake(Config),
    send(S, publish(<<"p1">>, <<"ok-p1">>)),
    expect(S, result(<<"p1">>)),
    W = await_fcm(<<"ok-p1">>),
    await_bookkeeping(mark_success, W, <<"ok-p1">>),
    [{_, {notifier_fcm, send, [_Event, Target]}, _}] = meck:history(notifier_fcm),
    ?assertMatch(#{token := <<"ok-p1">>, provider := fcm}, Target),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()).

permanent_and_temporary_errors(Config) ->
    start(Config),
    S = handshake(Config),
    %% Dead token: permanent (`cancel'), the token is deleted.
    send(S, publish(<<"d1">>, <<"dead-d1">>)),
    expect(S, err(<<"d1">>, <<"cancel">>, <<"item-not-found">>)),
    await_bookkeeping(delete, await_fcm(<<"dead-d1">>), <<"dead-d1">>),
    %% Temporary provider failure: `wait', so ejabberd keeps the session.
    send(S, publish(<<"t1">>, <<"fail-t1">>)),
    expect(S, err(<<"t1">>, <<"wait">>, <<"internal-server-error">>)),
    _ = await_fcm(<<"fail-t1">>),
    sync(S),
    receive
        {bookkeeping, _, _, <<"fail-t1">>} -> ct:fail(bookkeeping_on_temporary_failure)
    after 0 -> ok
    end.

inflight_limit_and_release(Config) ->
    start(Config, #{max_inflight => 2}),
    S = handshake(Config),
    send(S, publish(<<"b1">>, <<"block-b1">>)),
    W1 = await_fcm(<<"block-b1">>),
    send(S, publish(<<"b2">>, <<"block-b2">>)),
    W2 = await_fcm(<<"block-b2">>),
    send(S, publish(<<"b3">>, <<"ok-b3">>)),
    expect(S, err(<<"b3">>, <<"wait">>, <<"resource-constraint">>)),
    ?assertMatch(#{inflight := 2}, notifier_xmpp_component:info()),
    W1 ! {release, ok},
    expect(S, result(<<"b1">>)),
    ?assertMatch(#{inflight := 1}, notifier_xmpp_component:info()),
    %% The freed slot is usable again.
    send(S, publish(<<"b4">>, <<"ok-b4">>)),
    expect(S, result(<<"b4">>)),
    W2 ! {release, ok},
    expect(S, result(<<"b2">>)),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()),
    assert_capacity(S, 2).

timeout_replies_wait_and_worker_finishes(Config) ->
    start(Config, #{max_inflight => 2, delivery_timeout_ms => 1000}),
    S = handshake(Config),
    send(S, publish(<<"to1">>, <<"block-to1">>)),
    W = await_fcm(<<"block-to1">>),
    MRef = erlang:monitor(process, W),
    %% The reply deadline passes: answered `wait', worker left running.
    expect(S, err(<<"to1">>, <<"wait">>, <<"remote-server-timeout">>)),
    ?assert(is_process_alive(W)),
    %% It keeps its slot until it ends.
    ?assertMatch(#{inflight := 1}, notifier_xmpp_component:info()),
    W ! {release, ok},
    %% Bookkeeping still happens after the timeout reply.
    await_bookkeeping(mark_success, W, <<"block-to1">>),
    receive
        {'DOWN', MRef, process, W, Reason} -> ?assertEqual(normal, Reason)
    after ?T -> ct:fail(worker_did_not_finish)
    end,
    %% No second reply for to1, and the slot is released exactly once.
    sync(S),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()),
    assert_capacity(S, 2).

worker_crash_is_answered_component_survives(Config) ->
    %% Regression: a worker_crashed outcome used to crash the component
    %% (notifier_dispatch:status_of/1 has no clause for it), which would
    %% drop the stream and make ejabberd disable users' push.
    start(Config, #{max_inflight => 2}),
    S = handshake(Config),
    C0 = whereis(notifier_xmpp_component),
    send(S, publish(<<"c1">>, <<"crash-c1">>)),
    expect(S, err(<<"c1">>, <<"wait">>, <<"internal-server-error">>)),
    _ = await_bookkeeping(mark_success, await_fcm(<<"crash-c1">>), <<"crash-c1">>),
    ?assertEqual(C0, whereis(notifier_xmpp_component)),
    ?assertMatch(#{phase := connected, generation := 1, inflight := 0}, notifier_xmpp_component:info()),
    ?assertMatch(#{restarts := 0, state := running}, notifier_xmpp_keeper:info()),
    assert_capacity(S, 2).

killed_worker_is_answered(Config) ->
    start(Config, #{max_inflight => 2}),
    S = handshake(Config),
    send(S, publish(<<"k1">>, <<"block-k1">>)),
    W = await_fcm(<<"block-k1">>),
    exit(W, kill),
    expect(S, err(<<"k1">>, <<"wait">>, <<"internal-server-error">>)),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()),
    assert_capacity(S, 2).

%% -------------------------------------------------------------------
%% Lifecycle

late_reply_dropped_after_reconnect(Config) ->
    start(Config),
    S1 = handshake(Config),
    send(S1, publish(<<"l1">>, <<"block-l1">>)),
    W = await_fcm(<<"block-l1">>),
    MRef = erlang:monitor(process, W),
    ok = gen_tcp:close(S1),
    S2 = handshake(Config),
    ?assertMatch(#{generation := 2, inflight := 1}, notifier_xmpp_component:info()),
    W ! {release, ok},
    await_bookkeeping(mark_success, W, <<"block-l1">>),
    receive
        {'DOWN', MRef, process, W, normal} -> ok
    after ?T -> ct:fail(worker_did_not_finish)
    end,
    %% The result for l1 (generation 1) is never written to generation 2.
    sync(S2),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()).

component_crash_does_not_kill_worker(Config) ->
    start(Config, #{max_inflight => 2, inflight_refresh_ms => 50}),
    S1 = handshake(Config),
    send(S1, publish(<<"x1">>, <<"block-x1">>)),
    W = await_fcm(<<"block-x1">>),
    MRef = erlang:monitor(process, W),
    ?assertMatch(#{inflight := 1}, notifier_xmpp_component:info()),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 1 end)),
    C0 = whereis(notifier_xmpp_component),
    exit(C0, kill),
    expect_closed(S1),
    %% The keeper starts a new component; the worker is untouched.
    S2 = handshake(Config),
    C1 = whereis(notifier_xmpp_component),
    ?assertNotEqual(C0, C1),
    ?assert(is_process_alive(W)),
    ?assertMatch(#{restarts := 1, state := running}, notifier_xmpp_keeper:info()),
    %% The new process does not forget the survivor: it still counts, in
    %% info/0 and in the gauge (the keeper sets it to the live count).
    ?assertMatch(#{inflight := 1}, notifier_xmpp_component:info()),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 1 end)),
    %% Capacity: one free slot only, the survivor holds the other.
    send(S2, publish(<<"x2">>, <<"block-x2">>)),
    W2 = await_fcm(<<"block-x2">>),
    ?assertMatch(#{inflight := 2}, notifier_xmpp_component:info()),
    send(S2, publish(<<"x3">>, <<"ok-x3">>)),
    expect(S2, err(<<"x3">>, <<"wait">>, <<"resource-constraint">>)),
    ?assertNot(meck:called(notifier_fcm, send, ['_', #{token => <<"ok-x3">>}])),
    ?assertMatch(#{inflight := 2}, notifier_xmpp_component:info()),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 2 end)),
    %% The survivor finishes: its result goes nowhere (not onto the new
    %% stream), the slot is freed and the gauge follows.
    W ! {release, ok},
    await_bookkeeping(mark_success, W, <<"block-x1">>),
    receive
        {'DOWN', MRef, process, W, normal} -> ok
    after ?T -> ct:fail(worker_did_not_finish)
    end,
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 1 end)),
    ?assertMatch(#{inflight := 1}, notifier_xmpp_component:info()),
    W2 ! {release, ok},
    expect(S2, result(<<"x2">>)),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 0 end)),
    ?assertEqual(C1, whereis(notifier_xmpp_component)),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()),
    assert_capacity(S2, 2).

gauge() ->
    prometheus_gauge:value(notifier_xmpp_inflight).

wait_until(Fun) ->
    wait_until(Fun, 100).

wait_until(_Fun, 0) ->
    timeout;
wait_until(Fun, N) ->
    case Fun() of
        true ->
            ok;
        _ ->
            timer:sleep(50),
            wait_until(Fun, N - 1)
    end.

reconnect_backoff_doubles_and_caps(Config) ->
    %% Delays 100, 200, 400, 400 ms, each with +/-20% jitter.
    start(Config, #{reconnect_min_ms => 100, reconnect_max_ms => 400}),
    Times = [
        begin
            S = accept(Config),
            T = erlang:monotonic_time(millisecond),
            ok = gen_tcp:close(S),
            T
        end
     || _ <- lists:seq(1, 5)
    ],
    [G1, G2, G3, G4] = gaps(Times),
    ct:pal("reconnect gaps (ms): ~p", [[G1, G2, G3, G4]]),
    ?assert(G1 >= 80),
    ?assert(G2 >= 160),
    ?assert(G3 >= 320),
    ?assert(G4 >= 320),
    %% Capped: an uncapped 800 ms delay would be at least 640 ms.
    ?assert(G4 < 640),
    ?assertMatch(#{restarts := 0}, notifier_xmpp_keeper:info()).

keeper_restarts_component_with_backoff(Config) ->
    start(Config, #{restart_min_ms => 100, restart_max_ms => 400}),
    _S1 = handshake(Config),
    C0 = whereis(notifier_xmpp_component),
    exit(C0, kill),
    _S2 = handshake(Config),
    C1 = whereis(notifier_xmpp_component),
    ?assertNotEqual(C0, C1),
    ?assertMatch(#{restarts := 1, state := running, next_delay_ms := 200}, notifier_xmpp_keeper:info()),
    T0 = erlang:monotonic_time(millisecond),
    exit(C1, kill),
    _S3 = handshake(Config),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 200),
    ?assertNotEqual(C1, whereis(notifier_xmpp_component)),
    ?assertMatch(#{restarts := 2, state := running, next_delay_ms := 400}, notifier_xmpp_keeper:info()),
    %% The rest of the tree is untouched.
    ?assert(is_pid(whereis(notifier_xmpp_sup))),
    ?assert(is_pid(whereis(notifier_xmpp_workers))).

gauge_tracks_survivors_during_restart_backoff(Config) ->
    %% Long backoff: the component stays down while the survivor finishes,
    %% so the keeper alone must bring the gauge down to the real count.
    start(Config, #{
        max_inflight => 2,
        inflight_refresh_ms => 50,
        restart_min_ms => 1500,
        restart_max_ms => 1500
    }),
    S1 = handshake(Config),
    send(S1, publish(<<"g1">>, <<"block-g1">>)),
    W = await_fcm(<<"block-g1">>),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 1 end)),
    exit(whereis(notifier_xmpp_component), kill),
    expect_closed(S1),
    %% Down, survivor still running: gauge is its count, not 0.
    ?assertEqual(undefined, whereis(notifier_xmpp_component)),
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 1 end)),
    W ! {release, ok},
    await_bookkeeping(mark_success, W, <<"block-g1">>),
    %% Survivor done before the restart: gauge reaches 0 while still down.
    ?assertEqual(ok, wait_until(fun() -> gauge() =:= 0 end)),
    ?assertEqual(undefined, whereis(notifier_xmpp_component)),
    %% The new component starts with full capacity.
    S2 = handshake(Config),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()),
    ?assertEqual(0, gauge()),
    assert_capacity(S2, 2).

%% -------------------------------------------------------------------
%% Helpers: the component

start(Config) ->
    start(Config, #{}).

start(Config, Over) ->
    mock(self()),
    Cfg = maps:merge(
        #{
            host => "127.0.0.1",
            port => ?config(port, Config),
            domain => ?DOMAIN,
            secret => ?SECRET,
            allowed_from => [<<"localhost">>],
            max_inflight => 10,
            delivery_timeout_ms => 60000,
            max_stanza_bytes => 65536,
            reconnect_min_ms => 50,
            reconnect_max_ms => 200,
            include_summary => false,
            restart_min_ms => 50,
            restart_max_ms => 200,
            restart_stable_ms => 600000
        },
        Over
    ),
    {ok, Sup} = notifier_xmpp_sup:start_link(Cfg),
    unlink(Sup),
    Cfg.

stop_sup() ->
    case whereis(notifier_xmpp_sup) of
        undefined ->
            ok;
        Pid ->
            MRef = erlang:monitor(process, Pid),
            exit(Pid, shutdown),
            receive
                {'DOWN', MRef, process, Pid, _} -> ok
            after 20000 -> error(xmpp_sup_did_not_stop)
            end
    end.

mock(Test) ->
    ok = meck:new(notifier_fcm, [passthrough, no_link]),
    ok = meck:expect(notifier_fcm, send, fun(_Event, #{token := T}) ->
        Test ! {fcm_called, self(), T},
        fcm_outcome(T)
    end),
    ok = meck:new(notifier_token_store, [passthrough, no_link]),
    ok = meck:expect(notifier_token_store, mark_success, fun(T) ->
        Test ! {bookkeeping, mark_success, self(), T},
        case T of
            <<"crash-", _/binary>> -> error(boom);
            _ -> ok
        end
    end),
    ok = meck:expect(notifier_token_store, delete, fun(T) ->
        Test ! {bookkeeping, delete, self(), T},
        ok
    end).

fcm_outcome(<<"block-", _/binary>>) ->
    receive
        {release, Outcome} -> Outcome
    end;
fcm_outcome(<<"dead-", _/binary>>) ->
    {dead, unregistered, <<"gone">>};
fcm_outcome(<<"fail-", _/binary>>) ->
    {failed, unavailable, <<"503">>};
fcm_outcome(_) ->
    ok.

await_fcm(Token) ->
    receive
        {fcm_called, W, Token} -> W
    after ?T -> ct:fail({fcm_not_called, Token})
    end.

await_bookkeeping(What, W, Token) ->
    receive
        {bookkeeping, What, W, Token} -> W
    after ?T -> ct:fail({no_bookkeeping, What, Token})
    end.

%% Fill all N slots with blocked deliveries, check one more is refused,
%% then let them finish. Proves the in-flight count is exactly zero.
assert_capacity(S, N) ->
    Ws = [
        begin
            Id = <<"cap-", (integer_to_binary(I))/binary>>,
            Token = <<"block-", Id/binary>>,
            send(S, publish(Id, Token)),
            {Id, await_fcm(Token)}
        end
     || I <- lists:seq(1, N)
    ],
    send(S, publish(<<"cap-over">>, <<"ok-cap-over">>)),
    expect(S, err(<<"cap-over">>, <<"wait">>, <<"resource-constraint">>)),
    lists:foreach(
        fun({Id, W}) ->
            W ! {release, ok},
            expect(S, result(Id))
        end,
        Ws
    ),
    ?assertMatch(#{inflight := 0}, notifier_xmpp_component:info()).

gaps([A, B | Rest]) -> [B - A | gaps([B | Rest])];
gaps(_) -> [].

%% -------------------------------------------------------------------
%% Helpers: the fake ejabberd

accept(Config) ->
    {ok, S} = gen_tcp:accept(?config(lsock, Config), ?T),
    put({buf, S}, <<>>),
    S.

handshake(Config) ->
    handshake(Config, <<"abc123">>).

handshake(Config, StreamId) ->
    S = accept(Config),
    expect(S, ?CLIENT_HEADER),
    send(S, server_header(StreamId)),
    expect(S, [<<"<handshake>">>, digest(StreamId, ?SECRET), <<"</handshake>">>]),
    send(S, <<"<handshake/>">>),
    sync(S),
    S.

server_header(Id) ->
    [
        <<"<?xml version='1.0'?><stream:stream xmlns='jabber:component:accept' ">>,
        <<"xmlns:stream='http://etherx.jabber.org/streams' from='push.example.com' id='">>,
        Id,
        <<"'>">>
    ].

%% XEP-0114: lowercase hex SHA-1 of StreamId ++ Secret, computed here
%% independently of the component's implementation.
digest(Id, Secret) ->
    list_to_binary([io_lib:format("~2.16.0b", [B]) || <<B>> <= crypto:hash(sha, <<Id/binary, Secret/binary>>)]).

sync(S) ->
    Id = integer_to_binary(erlang:unique_integer([positive])),
    send(S, [
        <<"<iq type='get' id='s">>,
        Id,
        <<"' from='localhost' to='push.example.com'><query xmlns='http://jabber.org/protocol/disco#info'/></iq>">>
    ]),
    expect(S, [
        <<"<iq type='result' id='s">>,
        Id,
        <<"' from='push.example.com' to='localhost'><query xmlns='http://jabber.org/protocol/disco#info'>">>,
        <<"<identity category='pubsub' type='push'/><feature var='http://jabber.org/protocol/disco#info'/>">>,
        <<"<feature var='urn:xmpp:push:0'/></query></iq>">>
    ]).

send(S, Data) ->
    ok = gen_tcp:send(S, Data).

%% The next bytes on S must be exactly Expected.
expect(S, Expected0) ->
    Expected = iolist_to_binary(Expected0),
    N = byte_size(Expected),
    <<Got:N/binary, Rest/binary>> = fill(S, get({buf, S}), N),
    ?assertEqual(Expected, Got),
    put({buf, S}, Rest),
    ok.

fill(_S, Buf, N) when byte_size(Buf) >= N ->
    Buf;
fill(S, Buf, N) ->
    case gen_tcp:recv(S, 0, ?T) of
        {ok, Data} -> fill(S, <<Buf/binary, Data/binary>>, N);
        {error, Reason} -> ct:fail({recv, Reason, Buf})
    end.

expect_closed(S) ->
    ?assertEqual(<<>>, get({buf, S})),
    ?assertEqual({error, closed}, gen_tcp:recv(S, 0, ?T)).

%% -------------------------------------------------------------------
%% Helpers: stanzas

fields(Token) ->
    [{<<"token">>, Token}, {<<"platform">>, <<"android">>}].

publish(Id, Token) ->
    publish(Id, <<"localhost">>, ?DOMAIN, fields(Token)).

publish(Id, From, To, Fields) ->
    [
        <<"<iq type='set' id='">>,
        Id,
        <<"' from='">>,
        From,
        <<"' to='">>,
        To,
        <<"'><pubsub xmlns='http://jabber.org/protocol/pubsub'><publish node='node-1'><item>">>,
        <<"<notification xmlns='urn:xmpp:push:0'><x xmlns='jabber:x:data' type='submit'>">>,
        <<"<field var='FORM_TYPE'><value>urn:xmpp:push:summary</value></field>">>,
        <<"<field var='message-count'><value>1</value></field></x></notification></item></publish>">>,
        <<"<publish-options><x xmlns='jabber:x:data' type='submit'>">>,
        <<"<field var='FORM_TYPE'><value>http://jabber.org/protocol/pubsub#publish-options</value></field>">>,
        [[<<"<field var='">>, K, <<"'><value>">>, V, <<"</value></field>">>] || {K, V} <- Fields],
        <<"</x></publish-options></pubsub></iq>">>
    ].

result(Id) ->
    [<<"<iq type='result' id='">>, Id, <<"' from='push.example.com' to='localhost'/>">>].

err(Id, Type, Cond) ->
    err(Id, <<"localhost">>, ?DOMAIN, Type, Cond).

err(Id, From, To, Type, Cond) ->
    [
        <<"<iq type='error' id='">>,
        Id,
        <<"' from='">>,
        To,
        <<"' to='">>,
        From,
        <<"'><error type='">>,
        Type,
        <<"'><">>,
        Cond,
        <<" xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></iq>">>
    ].
