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

rejects_missing_api_key(_) ->
    {401, #{<<"error">> := <<"unauthorized">>}} = request(post, "/v1/events", #{}, []),
    {401, _} = request(post, "/v1/events", #{}, [{"authorization", "Bearer wrong"}]).

rejects_invalid_event(_) ->
    {400, #{<<"error">> := <<"invalid_event">>}} = post_event(#{<<"type">> => <<"data">>}, false),
    {400, #{<<"error">> := <<"invalid_request">>}} =
        raw_request(post, "/v1/events", <<"{not json">>, auth()).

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
                <<"notification">> => #{<<"title">> => <<"Hi">>, <<"body">> => <<"There">>},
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
                <<"notification">> => #{<<"title">> => <<"Alice">>},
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
            true -> "/v1/events?sync=true";
            false -> "/v1/events"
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
