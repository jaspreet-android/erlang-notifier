%% SPDX-License-Identifier: Apache-2.0
%%
%% The HTTP transports return {error, _} instead of crashing when the
%% remote end is unreachable (nothing listens on these local ports), and
%% the logger handler turns structured reports into metrics.
-module(notifier_transport_tests).

-include_lib("eunit/include/eunit.hrl").

httpc_connection_refused_test() ->
    {ok, _} = application:ensure_all_started(inets),
    ?assertMatch(
        {error, _}, notifier_httpc:post("http://127.0.0.1:1/token", [], "application/json", <<"{}">>)
    ).

apns_http_connection_refused_test() ->
    {ok, _} = application:ensure_all_started(gun),
    ?assertMatch({error, _}, notifier_apns_http:post("127.0.0.1", <<"/3/device/t">>, [], <<"{}">>)).

metrics_logger_handler_test_() ->
    {setup,
        fun() ->
            meck:new(notifier_metrics, [non_strict]),
            meck:expect(notifier_metrics, count, 2, ok)
        end,
        fun(_) -> meck:unload(notifier_metrics) end, [
            ?_test(begin
                ok = notifier_metrics_logger_handler:log(
                    #{level => warning, msg => {report, #{what => fcm_send_failed}}}, #{}
                ),
                ?assert(meck:called(notifier_metrics, count, [fcm_send_failed, warning]))
            end),
            ?_assertEqual(
                ok, notifier_metrics_logger_handler:log(#{level => info, msg => {string, "x"}}, #{})
            )
        ]}.
