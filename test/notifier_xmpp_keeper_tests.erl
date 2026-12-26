%% SPDX-License-Identifier: Apache-2.0
%% Keeper restart backoff and health status mapping. Synchronisation is by
%% message: the fake start fun reports every start to the test process.
-module(notifier_xmpp_keeper_tests).

-include_lib("eunit/include/eunit.hrl").

-define(K, notifier_xmpp_keeper).

%% A start fun whose children just wait; every start is reported.
ok_start(Test) ->
    fun(_Cfg) ->
        Pid = spawn_link(fun() ->
            receive
                stop -> ok
            end
        end),
        Test ! {started, Pid},
        {ok, Pid}
    end.

%% Fails (returns an error, then raises) for the first `Fails' calls.
flaky_start(Test, Fails) ->
    C = counters:new(1, []),
    Ok = ok_start(Test),
    fun(Cfg) ->
        counters:add(C, 1, 1),
        case counters:get(C, 1) of
            1 when Fails >= 1 ->
                Test ! {failed, 1},
                {error, nope};
            N when N =< Fails ->
                Test ! {failed, N},
                error(boom_in_start);
            _ ->
                Ok(Cfg)
        end
    end.

start_keeper(Cfg) ->
    {ok, K} = ?K:start_link(Cfg),
    unlink(K),
    K.

stop_keeper() ->
    try
        gen_server:stop(?K)
    catch
        exit:_ -> ok
    end,
    ok.

started() ->
    receive
        {started, P} -> P
    after 5000 -> error(no_start)
    end.

failed(N) ->
    receive
        {failed, N} -> ok
    after 5000 -> error({no_failed_start, N})
    end.

%% Crash the child; return the new child and how long the restart took.
crash(P) ->
    T0 = erlang:monotonic_time(millisecond),
    exit(P, boom),
    P2 = started(),
    {P2, erlang:monotonic_time(millisecond) - T0}.

keeper_test_() ->
    {foreach, fun() -> ok end, fun(_) -> stop_keeper() end, [
        fun defaults/0,
        fun backoff_doubles_to_max/0,
        fun reset_after_stable_period/0,
        fun failed_starts_back_off/0,
        fun status_running_restarting_down/0,
        fun stop_shuts_child_down/0
    ]}.

defaults() ->
    start_keeper(#{keeper_start => ok_start(self())}),
    _ = started(),
    ?assertMatch(
        #{
            state := running,
            restarts := 0,
            min_ms := 5000,
            max_ms := 300000,
            %% 10 minutes
            stable_ms := 600000,
            next_delay_ms := 5000
        },
        ?K:info()
    ).

backoff_doubles_to_max() ->
    start_keeper(#{
        keeper_start => ok_start(self()),
        restart_min_ms => 20,
        restart_max_ms => 80,
        restart_stable_ms => 600000
    }),
    P1 = started(),
    {P2, T1} = crash(P1),
    ?assert(T1 >= 20),
    ?assertMatch(#{restarts := 1, next_delay_ms := 40, state := running}, ?K:info()),
    {P3, T2} = crash(P2),
    ?assert(T2 >= 40),
    ?assertMatch(#{restarts := 2, next_delay_ms := 80}, ?K:info()),
    {P4, T3} = crash(P3),
    ?assert(T3 >= 80),
    %% Capped at the maximum.
    ?assertMatch(#{restarts := 3, next_delay_ms := 80}, ?K:info()),
    {_P5, T4} = crash(P4),
    ?assert(T4 >= 80),
    ?assertMatch(#{restarts := 4, next_delay_ms := 80}, ?K:info()).

%% stable_ms = 0: every child counts as having run long enough, so each
%% crash restarts after the minimum delay instead of a doubled one.
reset_after_stable_period() ->
    start_keeper(#{
        keeper_start => ok_start(self()),
        restart_min_ms => 20,
        restart_max_ms => 80,
        restart_stable_ms => 0
    }),
    P1 = started(),
    {P2, _} = crash(P1),
    ?assertMatch(#{restarts := 1, next_delay_ms := 40}, ?K:info()),
    {P3, _} = crash(P2),
    ?assertMatch(#{restarts := 2, next_delay_ms := 40}, ?K:info()),
    {_, _} = crash(P3),
    ?assertMatch(#{restarts := 3, next_delay_ms := 40}, ?K:info()).

failed_starts_back_off() ->
    start_keeper(#{
        keeper_start => flaky_start(self(), 2),
        restart_min_ms => 50,
        restart_max_ms => 1000,
        restart_stable_ms => 600000
    }),
    failed(1),
    %% init/1 succeeded although the first start failed: no crash loop,
    %% the keeper waits.
    ?assertEqual(restarting, ?K:status()),
    failed(2),
    _ = started(),
    ?assertMatch(#{state := running, restarts := 2, next_delay_ms := 200}, ?K:info()).

status_running_restarting_down() ->
    ?assertEqual(down, ?K:status()),
    start_keeper(#{
        keeper_start => flaky_start(self(), 1),
        restart_min_ms => 60000,
        restart_stable_ms => 600000
    }),
    failed(1),
    ?assertEqual(restarting, ?K:status()),
    stop_keeper(),
    ?assertEqual(down, ?K:status()),
    start_keeper(#{keeper_start => ok_start(self())}),
    _ = started(),
    ?assertEqual(running, ?K:status()).

stop_shuts_child_down() ->
    start_keeper(#{keeper_start => ok_start(self())}),
    P = started(),
    M = monitor(process, P),
    stop_keeper(),
    receive
        {'DOWN', M, process, P, _} -> ok
    after 5000 -> error(child_alive)
    end.

%% -------------------------------------------------------------------
%% Health: notifier_health_handler:xmpp_status/0

health_test_() ->
    {foreach,
        fun() ->
            ok = meck:new(notifier_config, [passthrough]),
            ok = meck:expect(notifier_config, xmpp_enabled, 0, true)
        end,
        fun(_) ->
            stop_keeper(),
            meck:unload()
        end,
        [
            fun health_disabled/0,
            fun health_component_states/0,
            fun health_no_component_no_keeper_is_down/0,
            fun health_keeper_waiting_is_restarting/0,
            fun health_component_gone_keeper_not_yet_noticed_is_restarting/0
        ]}.

health_disabled() ->
    ok = meck:expect(notifier_config, xmpp_enabled, 0, false),
    ?assertEqual(disabled, notifier_health_handler:xmpp_status()).

health_component_states() ->
    ok = meck:new(notifier_xmpp_component, [passthrough]),
    [
        begin
            ok = meck:expect(notifier_xmpp_component, status, 0, S),
            ?assertEqual(S, notifier_health_handler:xmpp_status())
        end
     || S <- [connected, connecting, disconnected]
    ].

%% Unmocked: no component process and no keeper.
health_no_component_no_keeper_is_down() ->
    ?assertEqual(down, notifier_xmpp_component:status()),
    ?assertEqual(down, notifier_health_handler:xmpp_status()).

%% Unmocked component (not running), keeper waiting for its next try.
health_keeper_waiting_is_restarting() ->
    start_keeper(#{
        keeper_start => flaky_start(self(), 1),
        restart_min_ms => 60000,
        restart_stable_ms => 600000
    }),
    failed(1),
    ?assertEqual(restarting, notifier_health_handler:xmpp_status()).

%% The component is gone but the keeper still thinks its child runs
%% (its 'EXIT' not handled yet): never report `running'.
health_component_gone_keeper_not_yet_noticed_is_restarting() ->
    start_keeper(#{keeper_start => ok_start(self())}),
    _ = started(),
    ?assertEqual(running, ?K:status()),
    ?assertEqual(restarting, notifier_health_handler:xmpp_status()).
