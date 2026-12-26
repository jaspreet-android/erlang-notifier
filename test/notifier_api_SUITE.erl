%% SPDX-License-Identifier: Apache-2.0
%%
%% End-to-end tests through the real HTTP listener with TOKEN_STORE=none
%% and AMQP disabled — no PostgreSQL or RabbitMQ needed. Only the two
%% outbound HTTP seams (notifier_httpc for Google/FCM, notifier_apns_http
%% for APNs) are mocked; credentials are freshly generated keys, so the
%% OAuth exchange and the APNs JWT signing run for real.
-module(notifier_api_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(PORT, 18080).
-define(KEY, "test-api-key").

all() ->
    [
        health_reports_components,
        v1_events_is_removed,
        rejects_missing_api_key,
        rejects_invalid_event,
        async_event_is_accepted_and_delivered,
        sync_notification_reports_per_device_outcomes,
        sync_retries_fcm_5xx_then_succeeds,
        fcm_401_refreshes_access_token,
        sync_voip_goes_to_apns_and_fcm,
        apns_dead_token_reported,
        user_ids_without_store_is_409,
        token_endpoints_need_store,
        token_endpoints_validate_input,
        amqp_body_ack_and_reject,
        token_db_failures_are_sanitized,
        token_store_failure_is_not_no_targets,
        long_unicode_unknown_key_is_400,
        mongooseim_http_fcm_alert_and_data,
        mongooseim_http_errors_and_apns_501,
        metrics_exposed
    ].

init_per_suite(Config) ->
    Priv = ?config(priv_dir, Config),
    SaPath = filename:join(Priv, "service-account.json"),
    RsaKey = public_key:generate_key({rsa, 2048, 65537}),
    RsaPem = public_key:pem_encode([public_key:pem_entry_encode('RSAPrivateKey', RsaKey)]),
    ok = file:write_file(
        SaPath,
        jsx:encode(#{
            <<"type">> => <<"service_account">>,
            <<"project_id">> => <<"test-project">>,
            <<"client_email">> => <<"notifier@test-project.iam.gserviceaccount.com">>,
            <<"private_key">> => RsaPem
        })
    ),
    P8Path = filename:join(Priv, "AuthKey_TEST.p8"),
    EcKey = public_key:generate_key({namedCurve, secp256r1}),
    ok = file:write_file(P8Path, public_key:pem_encode([public_key:pem_entry_encode('ECPrivateKey', EcKey)])),
    Env = [
        {"HTTP_PORT", integer_to_list(?PORT)},
        {"API_KEY", ?KEY},
        {"TOKEN_STORE", "none"},
        {"AMQP_ENABLED", "false"},
        {"FCM_SERVICE_ACCOUNT_JSON", SaPath},
        {"FCM_PROJECT_ID", ""},
        {"APNS_AUTH_KEY_P8", P8Path},
        {"APNS_KEY_ID", "KEY123"},
        {"APNS_TEAM_ID", "TEAM123"},
        {"APNS_TOPIC", "com.example.app"},
        {"APNS_USE_SANDBOX", "true"}
    ],
    [os:putenv(K, V) || {K, V} <- Env],
    {ok, _} = application:ensure_all_started(erlang_notifier),
    {ok, _} = application:ensure_all_started(inets),
    Config.

end_per_suite(_Config) ->
    application:stop(erlang_notifier).

init_per_testcase(_Case, Config) ->
    ets:new(calls, [named_table, public, duplicate_bag]),
    meck:new(notifier_httpc, [passthrough]),
    meck:new(notifier_apns_http, [passthrough]),
    Config.

end_per_testcase(_Case, _Config) ->
    meck:unload(notifier_apns_http),
    meck:unload(notifier_httpc),
    ets:delete(calls),
    ok.

%% -------------------------------------------------------------------

health_reports_components(_) ->
    {200, Body} = request(get, "/health", none, []),
    ?assertMatch(
        #{
            <<"status">> := <<"ok">>,
            <<"components">> := #{
                <<"fcm">> := <<"configured">>,
                <<"apns_voip">> := <<"configured">>,
                <<"token_store">> := <<"disabled">>,
                <<"amqp">> := <<"disabled">>
            }
        },
        Body
    ).

v1_events_is_removed(_) ->
    {404, _} = request(post, "/v1/events", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, auth()).

rejects_missing_api_key(_) ->
    {401, #{<<"error">> := <<"unauthorized">>}} = request(post, "/v3/notification", #{}, []),
    {401, _} = request(post, "/v3/notification", #{}, [{"authorization", "Bearer wrong"}]).

rejects_invalid_event(_) ->
    {400, #{<<"error">> := <<"invalid_event">>}} = post_event(#{<<"type">> => <<"data">>}, false),
    {400, #{<<"error">> := <<"invalid_event">>}} =
        post_event(
            #{
                <<"service">> => <<"fcm">>,
                <<"providers">> => [<<"apns_voip">>],
                <<"tokens">> => [#{<<"token">> => <<"t1">>}],
                <<"data">> => #{<<"k">> => <<"v">>}
            },
            false
        ),
    {501, #{<<"error">> := <<"unsupported_provider">>}} =
        post_event(
            #{
                <<"service">> => <<"apns">>,
                <<"tokens">> => [#{<<"token">> => <<"t1">>}],
                <<"alert">> => #{<<"body">> => <<"Hi">>}
            },
            false
        ),
    {400, #{<<"error">> := <<"invalid_request">>}} =
        raw_request(post, "/v3/notification", <<"{not json">>, auth()).

async_event_is_accepted_and_delivered(_) ->
    mock_fcm(fun(_Token) -> {200, <<"{\"name\":\"projects/test-project/messages/1\"}">>} end),
    {202, #{<<"id">> := <<"evt-async">>, <<"targets">> := 2}} =
        post_event(
            #{
                <<"id">> => <<"evt-async">>,
                <<"type">> => <<"data">>,
                <<"tokens">> => [
                    #{<<"token">> => <<"a1">>},
                    #{<<"token">> => <<"a2">>},
                    #{<<"token">> => <<"a1">>}
                ]
            },
            false
        ),
    ok = wait_until(fun() -> length(ets:lookup(calls, fcm)) =:= 2 end),
    Sent = lists:sort([maps:get(<<"token">>, M) || {fcm, M} <- ets:lookup(calls, fcm)]),
    ?assertEqual([<<"a1">>, <<"a2">>], Sent).

sync_notification_reports_per_device_outcomes(_) ->
    notifier_fcm_oauth:invalidate(),
    mock_fcm(fun
        (<<"good">>) ->
            {200, <<"{}">>};
        (<<"gone">>) ->
            {404, err(<<"NOT_FOUND">>, <<"Requested entity was not found.">>)};
        (<<"badtok">>) ->
            {400,
                err(
                    <<"INVALID_ARGUMENT">>, <<"The registration token is not a valid FCM registration token">>
                )};
        (<<"badpayload">>) ->
            {400, err(<<"INVALID_ARGUMENT">>, <<"Invalid value at 'message.data'">>)}
    end),
    {200, #{<<"success">> := false, <<"results">> := Results}} =
        post_event(
            #{
                <<"service">> => <<"fcm">>,
                <<"time_to_live">> => 120,
                <<"collapse_key">> => <<"chat-1">>,
                <<"alert">> => #{
                    <<"title">> => <<"Hi">>,
                    <<"body">> => <<"There">>,
                    <<"badge">> => 1,
                    <<"sound">> => <<"default">>
                },
                <<"data">> => #{<<"conversation_id">> => <<"123">>},
                <<"tokens">> => [
                    #{<<"token">> => T}
                 || T <- [<<"good">>, <<"gone">>, <<"badtok">>, <<"badpayload">>]
                ]
            },
            true
        ),
    ?assertEqual(
        [
            {<<"good">>, <<"ok">>},
            {<<"gone">>, <<"unregistered">>},
            {<<"badtok">>, <<"invalid_token">>},
            {<<"badpayload">>, <<"invalid_payload">>}
        ],
        [{maps:get(<<"token">>, R), maps:get(<<"status">>, R)} || R <- Results]
    ),
    [Msg | _] = [M || {fcm, #{<<"token">> := <<"good">>} = M} <- ets:lookup(calls, fcm)],
    ?assertEqual(#{<<"title">> => <<"Hi">>, <<"body">> => <<"There">>}, maps:get(<<"notification">>, Msg)),
    %% The OAuth exchange happened once and the access token was reused.
    ?assertEqual(1, length(ets:lookup(calls, oauth))).

sync_retries_fcm_5xx_then_succeeds(_) ->
    Counter = counters:new(1, []),
    mock_fcm(fun(_) ->
        counters:add(Counter, 1, 1),
        case counters:get(Counter, 1) of
            1 -> {503, <<"unavailable">>};
            _ -> {200, <<"{}">>}
        end
    end),
    {200, #{<<"success">> := true}} =
        post_event(#{<<"type">> => <<"data">>, <<"tokens">> => [#{<<"token">> => <<"t">>}]}, true),
    ?assertEqual(2, counters:get(Counter, 1)).

fcm_401_refreshes_access_token(_) ->
    notifier_fcm_oauth:invalidate(),
    Counter = counters:new(1, []),
    mock_fcm(fun(_) ->
        counters:add(Counter, 1, 1),
        case counters:get(Counter, 1) of
            1 -> {401, <<"unauthenticated">>};
            _ -> {200, <<"{}">>}
        end
    end),
    {200, #{<<"success">> := true}} =
        post_event(#{<<"type">> => <<"data">>, <<"tokens">> => [#{<<"token">> => <<"t">>}]}, true),
    ?assertEqual(2, length(ets:lookup(calls, oauth))).

sync_voip_goes_to_apns_and_fcm(_) ->
    mock_fcm(fun(_) -> {200, <<"{}">>} end),
    mock_apns(fun(_) -> {200, <<>>} end),
    {200, #{<<"success">> := true, <<"results">> := Results}} =
        post_event(
            #{
                <<"type">> => <<"voip">>,
                <<"alert">> => #{<<"title">> => <<"Alice">>},
                <<"data">> => #{<<"call_id">> => <<"c1">>},
                <<"tokens">> => [
                    #{<<"token">> => <<"android-fcm">>, <<"provider">> => <<"fcm">>},
                    #{<<"token">> => <<"ios-voip">>, <<"provider">> => <<"apns_voip">>}
                ]
            },
            true
        ),
    ?assertEqual([<<"fcm">>, <<"apns_voip">>], [maps:get(<<"provider">>, R) || R <- Results]),
    [{apns, Host, Path, Headers, Payload}] = ets:lookup(calls, apns),
    ?assertEqual("api.sandbox.push.apple.com", Host),
    ?assertEqual(<<"/3/device/ios-voip">>, Path),
    ?assertMatch(
        #{
            <<"apns-topic">> := <<"com.example.app.voip">>,
            <<"apns-push-type">> := <<"voip">>,
            <<"authorization">> := <<"bearer ", _/binary>>
        },
        maps:from_list(Headers)
    ),
    ?assertMatch(#{<<"call_id">> := <<"c1">>, <<"title">> := <<"Alice">>}, Payload),
    [{fcm, FcmMsg}] = ets:lookup(calls, fcm),
    ?assertMatch(#{<<"android">> := #{<<"priority">> := <<"high">>, <<"ttl">> := <<"0s">>}}, FcmMsg).

apns_dead_token_reported(_) ->
    mock_apns(fun
        (<<"/3/device/gone">>) -> {410, <<"{\"reason\":\"Unregistered\"}">>};
        (<<"/3/device/bad">>) -> {400, <<"{\"reason\":\"BadDeviceToken\"}">>};
        (<<"/3/device/topic">>) -> {400, <<"{\"reason\":\"DeviceTokenNotForTopic\"}">>}
    end),
    {200, #{<<"results">> := Results}} =
        post_event(
            #{
                <<"type">> => <<"voip">>,
                <<"providers">> => [<<"apns_voip">>],
                <<"tokens">> => [
                    #{<<"token">> => T, <<"provider">> => <<"apns_voip">>}
                 || T <- [<<"gone">>, <<"bad">>, <<"topic">>]
                ]
            },
            true
        ),
    ?assertEqual(
        [<<"unregistered">>, <<"invalid_token">>, <<"invalid_payload">>],
        [maps:get(<<"status">>, R) || R <- Results]
    ),
    ?assertEqual(<<"DeviceTokenNotForTopic">>, maps:get(<<"detail">>, lists:last(Results))).

user_ids_without_store_is_409(_) ->
    {409, #{<<"error">> := <<"token_store_disabled">>}} =
        post_event(#{<<"type">> => <<"data">>, <<"user_id">> => <<"alice">>}, false).

token_endpoints_need_store(_) ->
    {503, #{<<"error">> := <<"token_store_disabled">>}} =
        request(post, "/v1/tokens", #{<<"user_id">> => <<"a">>, <<"token">> => <<"t">>}, auth()).

token_endpoints_validate_input(_) ->
    {405, #{<<"error">> := <<"method_not_allowed">>}} = request(get, "/v1/tokens", none, auth()),
    %% Without a store every request is a 503; validation runs before any storage call.
    meck:new(notifier_token_store, [passthrough]),
    meck:expect(notifier_token_store, enabled, fun() -> true end),
    try
        {400, #{<<"error">> := <<"invalid_request">>, <<"message">> := <<"body must be a JSON object">>}} =
            request(post, "/v1/tokens", [<<"a">>], auth()),
        [
            {400, #{<<"error">> := <<"invalid_request">>}} = request(post, "/v1/tokens", Body, auth())
         || Body <- [
                #{<<"token">> => <<"t">>},
                #{<<"user_id">> => <<"a">>},
                #{<<"user_id">> => <<"a">>, <<"token">> => <<>>}
            ]
        ],
        {400, #{<<"message">> := <<"provider must be fcm or apns_voip">>}} =
            request(
                post,
                "/v1/tokens",
                #{<<"user_id">> => <<"a">>, <<"token">> => <<"t">>, <<"provider">> => <<"x">>},
                auth()
            ),
        ?assertNot(meck:called(notifier_token_store, register, '_'))
    after
        meck:unload(notifier_token_store)
    end.

amqp_body_ack_and_reject(_) ->
    mock_fcm(fun(_) -> {200, <<"{}">>} end),
    Good = jsx:encode(#{<<"type">> => <<"data">>, <<"tokens">> => [#{<<"token">> => <<"q">>}]}),
    ?assertEqual(ack, notifier_amqp_consumer:handle_body(Good)),
    ?assertEqual(ack, notifier_amqp_consumer:handle_body(<<"[", Good/binary, ",", Good/binary, "]">>)),
    ?assertEqual(reject, notifier_amqp_consumer:handle_body(<<"nope">>)),
    ?assertEqual(reject, notifier_amqp_consumer:handle_body(<<"{\"type\":\"data\"}">>)),
    %% A valid event with no deliverable device is consumed, not dead-lettered.
    ?assertEqual(ack, notifier_amqp_consumer:handle_body(<<"{\"type\":\"data\",\"user_id\":\"x\"}">>)).

%% SQL query boundary: every way the query can fail or answer oddly is an
%% {error, Kind} with a short kind, never a row, token or raw driver term, in
%% the return value or in the logs. A real answer, including an empty one, is {ok, _}.
token_db_failures_are_sanitized(_) ->
    Secret = <<"SECRET-TOKEN-abc123">>,
    ets:new(db_logs, [named_table, public, bag]),
    ok = logger:add_handler(db_log_cap, ?MODULE, #{}),
    meck:new(rdbms, [non_strict]),
    Lookup = fun(Fun) ->
        meck:expect(rdbms, sql_query, Fun),
        notifier_token_db:lookup(<<"u1">>, [fcm])
    end,
    try
        Failures = [
            {fun(_, _) -> {error, {pgsql_error, Secret}} end, pgsql_error},
            {fun(_, _) -> {error, Secret} end, unknown},
            {fun(_, _) -> exit({timeout, {gen_server, call, [pool, {sql, Secret}]}}) end, {exit, timeout}},
            {fun(_, _) -> error({badarg, Secret}) end, {error, badarg}},
            {fun(_, _) -> {updated, 1} end, unexpected_result},
            {fun(_, _) -> {weird, Secret} end, unexpected_result},
            {fun(_, _) -> {selected, Secret} end, unexpected_result},
            {
                fun(_, _) -> {selected, [{Secret, <<"no_such_provider_zz">>, <<"x">>, null}]} end,
                malformed_rows
            }
        ],
        [?assertEqual({error, Kind}, Lookup(Fun)) || {Fun, Kind} <- Failures],
        ?assertEqual({ok, []}, Lookup(fun(_, _) -> {selected, []} end)),
        ?assertMatch(
            {ok, [#{token := <<"t1">>, provider := fcm}]},
            Lookup(fun(_, _) -> {selected, [{<<"t1">>, <<"fcm">>, <<"android">>, null}]} end)
        ),
        Events = [E || {_, E} <- ets:tab2list(db_logs)],
        ?assert(
            lists:any(
                fun
                    (#{msg := {report, #{what := token_lookup_failed}}}) -> true;
                    (_) -> false
                end,
                Events
            )
        ),
        ?assertEqual(nomatch, binary:match(iolist_to_binary(io_lib:format("~w", [Events])), Secret))
    after
        logger:remove_handler(db_log_cap),
        meck:unload(rdbms),
        ets:delete(db_logs)
    end.

%% logger handler callback for token_db_failures_are_sanitized.
log(Event, _Config) ->
    try
        ets:insert(db_logs, {log, Event})
    catch
        error:badarg -> ok
    end,
    ok.

%% PostgreSQL failing is 503 / retry; a user with no tokens is 404 / ack.
token_store_failure_is_not_no_targets(_) ->
    mock_fcm(fun(_) -> {200, <<"{}">>} end),
    meck:new(notifier_token_store, [passthrough]),
    meck:expect(notifier_token_store, enabled, fun() -> true end),
    Event = #{<<"type">> => <<"data">>, <<"user_id">> => <<"u1">>},
    Body = jsx:encode(Event),
    try
        meck:expect(notifier_token_store, lookup, fun(_, _) -> {error, db_down} end),
        {503, #{<<"error">> := <<"token_store_unavailable">>}} = post_event(Event, false),
        {503, #{<<"error">> := <<"token_store_unavailable">>}} = post_event(Event, true),
        ?assertEqual({retry, token_store_unavailable}, notifier_amqp_consumer:handle_body(Body)),
        ?assertEqual([], ets:lookup(calls, fcm)),
        meck:expect(notifier_token_store, lookup, fun(_, _) -> {ok, []} end),
        {404, #{<<"error">> := <<"no_targets">>}} = post_event(Event, true),
        ?assertEqual(ack, notifier_amqp_consumer:handle_body(Body)),
        ?assertEqual([], ets:lookup(calls, fcm))
    after
        meck:unload(notifier_token_store)
    end.

%% Unknown-field validation must answer 400 for long multi-byte keys, and send nothing.
long_unicode_unknown_key_is_400(_) ->
    mock_fcm(fun(_) -> {200, <<"{}">>} end),
    LongKey = unicode:characters_to_binary(lists:duplicate(100, 16#00E9)),
    ?assert(byte_size(LongKey) > 64),
    {400, #{<<"error">> := _}} =
        post_event(
            #{
                <<"type">> => <<"data">>,
                <<"tokens">> => [#{<<"token">> => <<"t1">>}],
                LongKey => <<"x">>
            },
            false
        ),
    ?assertEqual([], ets:lookup(calls, fcm)),
    {400, #{<<"error">> := _}} =
        request(
            post,
            "/v3/notification/tok-1",
            #{<<"service">> => <<"fcm">>, <<"data">> => #{}, LongKey => 1},
            auth()
        ),
    ?assertEqual([], ets:lookup(calls, fcm)).

mongooseim_http_fcm_alert_and_data(_) ->
    mock_fcm(fun(_Token) -> {200, <<"{\"name\":\"projects/test-project/messages/mim-1\"}">>} end),
    {401, #{<<"error">> := <<"unauthorized">>}} =
        request(post, "/v3/notification/mim-tok-1", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, []),
    {200, #{<<"status">> := <<"ok">>}} =
        request(
            post,
            "/v3/notification/mim-tok-1",
            #{
                <<"service">> => <<"fcm">>,
                <<"priority">> => <<"high">>,
                <<"alert">> => #{<<"title">> => <<"Alice">>, <<"body">> => <<"Ping">>}
            },
            auth()
        ),
    {200, #{<<"status">> := <<"ok">>}} =
        request(
            post,
            "/v3/notification/mim-tok-2",
            #{
                <<"service">> => <<"fcm">>,
                <<"data">> => #{<<"message-count">> => 4}
            },
            auth()
        ),
    FcmCalls = [M || {fcm, M} <- ets:lookup(calls, fcm)],
    ?assertEqual(2, length(FcmCalls)),
    [AlertMsg, DataMsg] = FcmCalls,
    ?assertEqual(<<"mim-tok-1">>, maps:get(<<"token">>, AlertMsg)),
    ?assertMatch(
        #{<<"title">> := <<"Alice">>, <<"body">> := <<"Ping">>}, maps:get(<<"notification">>, AlertMsg)
    ),
    ?assertEqual(<<"mim-tok-2">>, maps:get(<<"token">>, DataMsg)),
    ?assertEqual(<<"4">>, maps:get(<<"message-count">>, maps:get(<<"data">>, DataMsg))).

mongooseim_http_errors_and_apns_501(_) ->
    {501, #{<<"error">> := <<"unsupported_provider">>}} =
        request(
            post,
            "/v3/notification/apns-tok",
            #{<<"service">> => <<"apns">>, <<"alert">> => #{<<"body">> => <<"Hi">>}},
            auth()
        ),
    {400, #{<<"error">> := <<"invalid_payload">>}} =
        request(post, "/v3/notification/tok-1", #{<<"data">> => #{}}, auth()),
    {400, #{<<"error">> := <<"invalid_request">>}} =
        raw_request(post, "/v3/notification/tok-1", <<"{bad">>, auth()),
    {405, #{<<"error">> := <<"method_not_allowed">>}} =
        request(get, "/v3/notification/tok-1", none, auth()),
    mock_fcm(fun
        (<<"dead-tok">>) -> {404, err(<<"UNREGISTERED">>, <<"Requested entity was not found.">>)};
        (<<"err-tok">>) -> {500, err(<<"INTERNAL">>, <<"backend error">>)}
    end),
    {410, #{<<"error">> := <<"device_not_registered">>}} =
        request(post, "/v3/notification/dead-tok", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, auth()),
    {502, #{<<"error">> := <<"delivery_failed">>}} =
        request(post, "/v3/notification/err-tok", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, auth()).

metrics_exposed(_) ->
    {ok, {{_, 200, _}, _, Body}} = httpc:request(get, {url("/metrics"), []}, [], [{body_format, binary}]),
    ?assertNotEqual(nomatch, binary:match(Body, <<"notifier_deliveries_total">>)).

%% -------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------

mock_fcm(Responder) ->
    meck:expect(notifier_httpc, post, fun
        ("https://oauth2.googleapis.com/token", _, _, Body) ->
            #{<<"assertion">> := _} = maps:from_list(uri_string:dissect_query(Body)),
            ets:insert(calls, {oauth, Body}),
            {ok, {200, [], jsx:encode(#{<<"access_token">> => <<"ya29.test">>, <<"expires_in">> => 3600})}};
        ("https://fcm.googleapis.com/v1/projects/test-project/messages:send", Headers, _, Body) ->
            [{"authorization", "Bearer ya29.test"}] = Headers,
            #{<<"message">> := Msg} = jsx:decode(Body, [return_maps]),
            ets:insert(calls, {fcm, Msg}),
            {Status, Resp} = Responder(maps:get(<<"token">>, Msg)),
            {ok, {Status, [], Resp}}
    end).

mock_apns(Responder) ->
    meck:expect(notifier_apns_http, post, fun(Host, Path, Headers, Body) ->
        ets:insert(calls, {apns, Host, Path, Headers, jsx:decode(Body, [return_maps])}),
        {Status, Resp} = Responder(Path),
        {ok, {Status, [], Resp}}
    end).

err(Status, Msg) ->
    jsx:encode(#{<<"error">> => #{<<"code">> => 400, <<"status">> => Status, <<"message">> => Msg}}).

auth() -> [{"authorization", "Bearer " ++ ?KEY}].

post_event(Event, Sync) ->
    Path =
        case Sync of
            true -> "/v3/notification?sync=true";
            false -> "/v3/notification"
        end,
    request(post, Path, Event, auth()).

request(get, Path, none, Headers) ->
    {ok, {{_, Status, _}, _, Body}} = httpc:request(get, {url(Path), Headers}, [], [{body_format, binary}]),
    {Status, jsx:decode(Body, [return_maps])};
request(Method, Path, Json, Headers) ->
    raw_request(Method, Path, jsx:encode(Json), Headers).

raw_request(Method, Path, Body, Headers) ->
    {ok, {{_, Status, _}, _, Resp}} =
        httpc:request(Method, {url(Path), Headers, "application/json", Body}, [], [{body_format, binary}]),
    {Status,
        case Resp of
            <<>> -> #{};
            _ -> jsx:decode(Resp, [return_maps])
        end}.

url(Path) -> "http://127.0.0.1:" ++ integer_to_list(?PORT) ++ Path.

wait_until(Fun) -> wait_until(Fun, 50).
wait_until(_Fun, 0) ->
    timeout;
wait_until(Fun, N) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(50),
            wait_until(Fun, N - 1)
    end.
