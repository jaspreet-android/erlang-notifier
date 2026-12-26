%% SPDX-License-Identifier: Apache-2.0

-module(notifier_mongooseim_SUITE).
-moduledoc """
All native MongooseIM 6.6.0 integration tests, in one suite. MongooseIM
itself is never started: this suite plays the MongooseIM side of the two
native contracts the notifier implements.

- `http`: MongooseIM push-service style requests
  (`POST /v3/notification/:device_id`) sent over a real socket to the real
  Cowboy listener.
- `rabbitmq`: MongooseIM `mod_event_pusher_rabbit` JSON messages published
  to the real `chat_msg` / `groupchat_msg` exchanges with the native routing
  keys (`<jid>.chat_msg_recv`, ...).

Real: HTTP handlers, RabbitMQ consumer, PostgreSQL token store, event
normalization, dispatch pipeline, worker pools, provider request generation,
token success / deletion bookkeeping.

Mocked: only the outbound provider HTTP seam (`notifier_httpc` for Google
OAuth + FCM, `notifier_apns_http` for APNs). The `*_contract` groups are
unit-level cases; only they stub `notifier_dispatch`.

The `rabbitmq_flow` group needs PostgreSQL + RabbitMQ. Like the groups in
`notifier_integration_SUITE` it is skipped when they are unreachable;
`make test-all` starts both via docker compose.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-compile([export_all, nowarn_export_all]).

-define(PORT, 18082).
-define(KEY, "test-mongooseim-key").
-define(DOMAIN, "mimsuite.example.com").

all() -> [{group, http}, {group, rabbitmq}].

groups() ->
    [
        {http, [], [{group, http_contract}, {group, http_flow}]},
        {http_contract, [], http_contract_cases()},
        {http_flow, [], http_flow_cases()},
        {rabbitmq, [], [{group, rabbitmq_contract}, {group, rabbitmq_flow}]},
        {rabbitmq_contract, [], rabbitmq_contract_cases()},
        {rabbitmq_flow, [], rabbitmq_flow_cases()}
    ].

http_contract_cases() ->
    [
        route_default_and_custom,
        route_rejects_invalid_patterns,
        route_rejects_conflicts,
        notification_trails_constraints,
        parse_fcm_alert,
        parse_fcm_data,
        parse_rejections,
        outcome_mapping
    ].

http_flow_cases() ->
    [
        http_requires_api_key,
        http_fcm_alert_and_data,
        http_error_handling,
        http_fcm_unregistered_returns_410,
        http_apns_returns_501_without_dispatch,
        http_unknown_fields_return_400_without_delivery,
        http_native_fields_still_accepted
    ].

rabbitmq_contract_cases() ->
    [
        amqp_config,
        amqp_config_requires_token_store,
        bare_jid_normalization,
        handle_message_dispatches_normalized_chat,
        handle_message_ignores_non_push_events,
        handle_message_rejects_invalid,
        handle_message_dispatch_errors,
        amqp_summary_disabled_chat_and_groupchat,
        amqp_summary_enabled_chat_and_groupchat,
        amqp_failed_subscribe_closes_channel,
        amqp_failed_setup_call_closes_channel,
        amqp_submit_failure_requeues_after_delay_and_recovers,
        amqp_stale_tags_are_dropped
    ].

rabbitmq_flow_cases() ->
    [
        amqp_exchanges_are_topic_and_bound,
        amqp_chat_message_delivers_fcm,
        amqp_groupchat_message_delivers_fcm,
        amqp_ignored_events_are_not_delivered,
        amqp_missing_token_is_acked,
        amqp_invalid_messages_are_rejected,
        amqp_fcm_unregistered_deletes_token,
        amqp_summary_disabled_through_rabbitmq
    ].

%% Cases that stub notifier_dispatch (unit level only).
dispatch_stubbed_cases() ->
    [
        handle_message_dispatches_normalized_chat,
        handle_message_ignores_non_push_events,
        handle_message_rejects_invalid,
        handle_message_dispatch_errors,
        amqp_summary_disabled_chat_and_groupchat,
        amqp_summary_enabled_chat_and_groupchat,
        amqp_submit_failure_requeues_after_delay_and_recovers,
        amqp_stale_tags_are_dropped
    ].

%% -------------------------------------------------------------------
%% Setup
%% -------------------------------------------------------------------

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
    {ok, _} = application:ensure_all_started(inets),
    [{sa_path, SaPath} | Config].

end_per_suite(_Config) ->
    ok.

init_per_group(http_flow, Config) ->
    Saved = boot([
        {"HTTP_PORT", integer_to_list(?PORT)},
        {"API_ENABLED", "true"},
        {"API_KEY", ?KEY},
        {"TOKEN_STORE", "none"},
        {"AMQP_ENABLED", "false"},
        {"FCM_SERVICE_ACCOUNT_JSON", ?config(sa_path, Config)},
        {"FCM_PROJECT_ID", ""},
        {"MONGOOSEIM_HTTP_ROUTE", "/v3/notification/:device_id"},
        {"MONGOOSEIM_AMQP_QUEUE", ""}
    ]),
    [{saved_env, Saved} | Config];
init_per_group(rabbitmq_flow, Config) ->
    case missing_services() of
        [] ->
            Queue =
                <<"notifier.mongooseim.test.",
                    (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
            Saved = boot([
                {"HTTP_PORT", integer_to_list(?PORT)},
                {"API_ENABLED", "true"},
                {"API_KEY", ?KEY},
                {"TOKEN_STORE", "postgres"},
                {"POSTGRES_PASSWORD", env("POSTGRES_PASSWORD", "notifier")},
                {"AMQP_ENABLED", "true"},
                {"AMQP_CONSUMERS", "0"},
                {"AMQP_DECLARE", "true"},
                {"FCM_SERVICE_ACCOUNT_JSON", ?config(sa_path, Config)},
                {"FCM_PROJECT_ID", ""},
                {"MONGOOSEIM_AMQP_QUEUE", binary_to_list(Queue)},
                {"MONGOOSEIM_AMQP_EXCHANGES", "chat_msg,groupchat_msg"},
                {"MONGOOSEIM_AMQP_EXCHANGE_TYPE", "topic"},
                {"MONGOOSEIM_AMQP_ROUTING_KEYS", "#.chat_msg_recv,#.groupchat_msg_recv"},
                %% These flow tests assert the summary content; the privacy default is
                %% covered by amqp_summary_disabled_chat_and_groupchat.
                {"MONGOOSEIM_AMQP_INCLUDE_SUMMARY", "true"}
            ]),
            ?assertEqual(ok, wait_until(fun() -> consumer_ready(Queue) end, 100)),
            [{saved_env, Saved}, {queue, Queue} | Config];
        [postgres | _] ->
            {skip, postgres_not_reachable};
        [rabbitmq | _] ->
            {skip, rabbitmq_not_reachable}
    end;
init_per_group(_Group, Config) ->
    Config.

end_per_group(http_flow, Config) ->
    stop_notifier(Config);
end_per_group(rabbitmq_flow, Config) ->
    stop_notifier(Config),
    delete_queue(?config(queue, Config));
end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    case lists:member(Case, dispatch_stubbed_cases()) of
        true ->
            ets:new(mim_dispatch_calls, [named_table, public, bag]),
            meck:new(notifier_dispatch, [passthrough]),
            meck:expect(notifier_dispatch, submit, fun(Event) ->
                ets:insert(mim_dispatch_calls, {submit, Event}),
                {ok, #{id => maps:get(id, Event), targets => 1}}
            end);
        false ->
            ok
    end,
    case lists:member(Case, http_flow_cases() ++ rabbitmq_flow_cases()) of
        true ->
            ets:new(calls, [named_table, public, duplicate_bag]),
            meck:new(notifier_httpc, [passthrough]),
            meck:new(notifier_apns_http, [passthrough]),
            meck:expect(notifier_apns_http, post, fun(Host, Path, Headers, Body) ->
                ets:insert(calls, {apns, Host, Path, Headers, Body}),
                {ok, {200, [], <<>>}}
            end);
        false ->
            ok
    end,
    Config.

end_per_testcase(Case, _Config) ->
    meck:unload(),
    drop_table(calls),
    drop_table(mim_dispatch_calls),
    case lists:member(Case, rabbitmq_flow_cases()) of
        true ->
            {updated, _} = rdbms:sql_query("DELETE FROM device_tokens WHERE user_id LIKE $1", [
                <<"%@", ?DOMAIN>>
            ]);
        false ->
            ok
    end,
    ok.

%% -------------------------------------------------------------------
%% HTTP group: contract (unit level)
%% -------------------------------------------------------------------

route_default_and_custom(_) ->
    with_env([mongooseim_http_route], fun() ->
        application:unset_env(erlang_notifier, mongooseim_http_route),
        ?assertEqual({ok, "/v3/notification/:device_id"}, notifier_config:mongooseim_http_route()),
        ?assertEqual(
            {ok, "/v3/notification", "/v3/notification/:device_id"},
            notifier_config:notification_http_routes()
        ),
        set_route("/push/v3/:device_id"),
        ?assertEqual({ok, "/push/v3/:device_id"}, notifier_config:mongooseim_http_route()),
        ?assertEqual(
            {ok, "/push/v3", "/push/v3/:device_id"},
            notifier_config:notification_http_routes()
        )
    end).

route_rejects_invalid_patterns(_) ->
    with_env([mongooseim_http_route], fun() ->
        set_route("v3/notification/:device_id"),
        ?assertEqual({error, mongooseim_http_route_invalid}, notifier_config:mongooseim_http_route()),
        set_route("/v3/notification/"),
        ?assertEqual(
            {error, mongooseim_http_route_missing_device_id}, notifier_config:mongooseim_http_route()
        ),
        set_route("/v1/events"),
        ?assertEqual(
            {error, mongooseim_http_route_missing_device_id}, notifier_config:mongooseim_http_route()
        ),
        lists:foreach(
            fun(R) ->
                set_route(R),
                ?assertEqual(
                    {error, mongooseim_http_route_invalid}, notifier_config:notification_http_routes()
                )
            end,
            [
                "/v3/:device_id/push",
                "/v3/notification/:device_id?a=1",
                "/v3/:tenant/:device_id",
                "/v3/*/:device_id",
                "/v3/[...]/:device_id",
                "/v3/{a}/:device_id",
                "/v3//push/:device_id",
                "/v3/../:device_id",
                "/v3/./:device_id",
                123
            ]
        )
    end).

route_rejects_conflicts(_) ->
    with_env([mongooseim_http_route], fun() ->
        lists:foreach(
            fun(R) ->
                set_route(R),
                ?assertEqual(
                    {error, mongooseim_http_route_conflict}, notifier_config:notification_http_routes()
                )
            end,
            [
                "/v1/:device_id",
                "/v1/events/:device_id",
                "/health/:device_id",
                "/health/sub/:device_id",
                "/metrics/:device_id",
                "/v1/tokens/:device_id",
                "/api-docs/foo/:device_id"
            ]
        ),
        %% A sibling of a reserved prefix that shadows nothing stays valid.
        set_route("/v3/notification/:device_id"),
        ?assertMatch({ok, _, _}, notifier_config:notification_http_routes())
    end).

notification_trails_constraints(_) ->
    [CollectionTrail, DeviceTrail] = notifier_notification_handler:trails(),
    ?assertEqual("/v3/notification", trails:path_match(CollectionTrail)),
    ?assertEqual("/v3/notification/:device_id", trails:path_match(DeviceTrail)),
    #{post := CollectionPost} = trails:metadata(CollectionTrail),
    #{post := DevicePost} = trails:metadata(DeviceTrail),
    %% The collection endpoint documents 503 token_store_unavailable.
    ?assertMatch(
        #{<<"503">> := #{description := <<"token_store_unavailable", _/binary>>}},
        maps:get(responses, CollectionPost)
    ),
    #{'application/json' := #{schema := CollectionSchema}} = maps:get(
        content, maps:get(requestBody, CollectionPost)
    ),
    #{'application/json' := #{schema := DeviceSchema}} = maps:get(
        content, maps:get(requestBody, DevicePost)
    ),
    CollectionProps = maps:get(properties, CollectionSchema),
    DeviceProps = maps:get(properties, DeviceSchema),
    ?assertNot(maps:is_key(required, CollectionSchema)),
    ?assert(maps:is_key(tokens, CollectionProps)),
    ?assert(maps:is_key(user_ids, CollectionProps)),
    ?assertEqual([service], maps:get(required, DeviceSchema)),
    ?assertNot(maps:is_key(tokens, DeviceProps)),
    ?assertNot(maps:is_key(user_id, DeviceProps)),
    ?assertNot(maps:is_key(user_ids, DeviceProps)),
    ?assertNot(maps:is_key(exclude_device_ids, DeviceProps)),
    [#{name := device_id, schema := DeviceIdSchema}] = maps:get(parameters, DevicePost),
    ?assertEqual(#{type => string, minLength => 1, maxLength => 4096}, DeviceIdSchema).

parse_fcm_alert(_) ->
    Payload = #{
        <<"service">> => <<"fcm">>,
        <<"mode">> => <<"prod">>,
        <<"priority">> => <<"high">>,
        <<"time_to_live">> => 300,
        <<"alert">> => #{
            <<"title">> => <<"alice@example.com">>,
            <<"body">> => <<"hello">>,
            <<"sound">> => <<"default">>,
            <<"badge">> => 2,
            <<"tag">> => <<"chat-1">>,
            <<"click_action">> => <<"OPEN_CHAT">>
        }
    },
    {ok, Event} = notifier_notification_handler:parse_request(<<"fcm-tok-1">>, Payload),
    ?assertEqual(notification, maps:get(type, Event)),
    ?assertEqual(high, maps:get(priority, Event)),
    ?assertEqual(300, maps:get(ttl, Event)),
    ?assertEqual(
        [#{token => <<"fcm-tok-1">>, provider => fcm, platform => <<"unknown">>, device_id => undefined}],
        maps:get(tokens, Event)
    ),
    ?assertEqual(
        #{title => <<"alice@example.com">>, body => <<"hello">>, sound => <<"default">>, badge => 2},
        maps:get(notification, Event)
    ),
    ?assertEqual(
        #{<<"tag">> => <<"chat-1">>, <<"click_action">> => <<"OPEN_CHAT">>}, maps:get(data, Event)
    ).

parse_fcm_data(_) ->
    Payload = #{
        <<"service">> => <<"fcm">>,
        <<"priority">> => <<"normal">>,
        <<"data">> => #{<<"message-count">> => 3, <<"sender">> => <<"alice@example.com">>}
    },
    {ok, Event} = notifier_notification_handler:parse_request(<<"fcm-tok-2">>, Payload),
    ?assertEqual(data, maps:get(type, Event)),
    ?assertEqual(normal, maps:get(priority, Event)),
    ?assertEqual(
        #{<<"message-count">> => 3, <<"sender">> => <<"alice@example.com">>}, maps:get(data, Event)
    ).

parse_rejections(_) ->
    P = fun(Token, Body) -> notifier_notification_handler:parse_request(Token, Body) end,
    ?assertMatch(
        {error, unsupported_apns, _},
        P(<<"t">>, #{<<"service">> => <<"apns">>, <<"alert">> => #{<<"body">> => <<"hi">>}})
    ),
    ?assertMatch(
        {error, invalid_device_id, _}, P(<<>>, #{<<"service">> => <<"fcm">>, <<"data">> => #{}})
    ),
    ?assertMatch(
        {error, invalid_service, _}, P(<<"t">>, #{<<"service">> => <<"wns">>, <<"data">> => #{}})
    ),
    ?assertMatch({error, invalid_payload, _}, P(<<"t">>, #{<<"service">> => <<"fcm">>})),
    ?assertMatch(
        {ok, #{type := notification, notification := #{body := <<"a">>}, data := #{<<"k">> := <<"v">>}}},
        P(<<"t">>, #{
            <<"service">> => <<"fcm">>,
            <<"alert">> => #{<<"body">> => <<"a">>},
            <<"data">> => #{<<"k">> => <<"v">>}
        })
    ),
    ?assertMatch(
        {error, invalid_payload, _},
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"alert">> => #{<<"sound">> => <<"default">>}})
    ),
    ?assertMatch(
        {error, invalid_payload, _},
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"priority">> => <<"urgent">>, <<"data">> => #{}})
    ),
    ?assertMatch(
        {error, invalid_payload, _},
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"time_to_live">> => -1, <<"data">> => #{}})
    ),
    %% Unknown fields are rejected, with a pointer to the documented name.
    {error, invalid_payload, TtlMsg} =
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"ttl">> => 30, <<"data">> => #{}}),
    ?assertNotEqual(nomatch, binary:match(TtlMsg, <<"time_to_live">>)),
    {error, invalid_payload, AlertMsg} =
        P(<<"t">>, #{
            <<"service">> => <<"fcm">>, <<"notification">> => #{<<"body">> => <<"x">>}
        }),
    ?assertNotEqual(nomatch, binary:match(AlertMsg, <<"alert">>)),
    ?assertMatch(
        {error, invalid_payload, _},
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"bogus">> => 1, <<"data">> => #{}})
    ),
    %% MongooseIM's native fields stay accepted.
    ?assertMatch(
        {ok, #{type := data}},
        P(<<"t">>, #{
            <<"service">> => <<"fcm">>,
            <<"mode">> => <<"prod">>,
            <<"topic">> => <<"com.example.app">>,
            <<"mutable_content">> => true,
            <<"data">> => #{}
        })
    ),
    ?assertMatch(
        {error, invalid_payload, _},
        P(<<"t">>, #{<<"service">> => <<"fcm">>, <<"mutable_content">> => <<"yes">>, <<"data">> => #{}})
    ).

outcome_mapping(_) ->
    O = fun notifier_notification_handler:outcome_to_status/1,
    ?assertMatch({200, ok, _}, O(ok)),
    ?assertMatch({410, device_not_registered, _}, O({dead, unregistered, <<>>})),
    ?assertMatch({410, device_not_registered, _}, O({dead, invalid_token, <<>>})),
    ?assertMatch({400, invalid_payload, _}, O({failed, invalid_payload, <<>>})),
    ?assertMatch({503, provider_not_configured, _}, O({failed, not_configured, <<>>})),
    ?assertMatch({502, provider_auth_error, _}, O({failed, auth_error, <<>>})),
    ?assertMatch({429, rate_limited, _}, O({failed, rate_limited, <<>>})),
    ?assertMatch({504, delivery_timeout, _}, O({failed, timeout, <<>>})),
    ?assertMatch({502, delivery_failed, _}, O({failed, fcm_500, <<>>})).

%% -------------------------------------------------------------------
%% HTTP group: native MongooseIM requests to the real Cowboy listener
%% -------------------------------------------------------------------

http_requires_api_key(_) ->
    Body = #{<<"service">> => <<"fcm">>, <<"data">> => #{}},
    {401, #{<<"error">> := <<"unauthorized">>}} = request(post, "/v3/notification/mim-tok-1", Body, []),
    {401, #{<<"error">> := <<"unauthorized">>}} =
        request(post, "/v3/notification/mim-tok-1", Body, [{"authorization", "Bearer wrong"}]),
    ?assertEqual([], fcm_messages()).

http_fcm_alert_and_data(_) ->
    mock_fcm(fun(_Token) -> {200, fcm_ok_body()} end),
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
            #{<<"service">> => <<"fcm">>, <<"data">> => #{<<"message-count">> => 4}},
            auth()
        ),
    [AlertMsg, DataMsg] = fcm_messages(),
    ?assertEqual(<<"mim-tok-1">>, maps:get(<<"token">>, AlertMsg)),
    ?assertMatch(
        #{<<"title">> := <<"Alice">>, <<"body">> := <<"Ping">>}, maps:get(<<"notification">>, AlertMsg)
    ),
    ?assertEqual(<<"mim-tok-2">>, maps:get(<<"token">>, DataMsg)),
    ?assertEqual(<<"4">>, maps:get(<<"message-count">>, maps:get(<<"data">>, DataMsg))).

http_error_handling(_) ->
    {400, #{<<"error">> := <<"invalid_payload">>}} =
        request(post, "/v3/notification/tok-1", #{<<"data">> => #{}}, auth()),
    {400, #{<<"error">> := <<"invalid_request">>}} =
        raw_request(post, "/v3/notification/tok-1", <<"{bad">>, auth()),
    {405, #{<<"error">> := <<"method_not_allowed">>}} =
        request(get, "/v3/notification/tok-1", none, auth()),
    mock_fcm(fun(<<"err-tok">>) -> {500, err(<<"INTERNAL">>, <<"backend error">>)} end),
    {502, #{<<"error">> := <<"delivery_failed">>}} =
        request(
            post, "/v3/notification/err-tok", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, auth()
        ).

%% Verifies the notifier's HTTP 410 response contract only. Whether real
%% MongooseIM then removes the push subscription is MongooseIM's behavior and
%% is not exercised here.
http_fcm_unregistered_returns_410(_) ->
    mock_fcm(fun(<<"dead-tok">>) ->
        {404, err(<<"UNREGISTERED">>, <<"Requested entity was not found.">>)}
    end),
    {410, #{<<"error">> := <<"device_not_registered">>}} =
        request(
            post, "/v3/notification/dead-tok", #{<<"service">> => <<"fcm">>, <<"data">> => #{}}, auth()
        ),
    ?assertEqual([<<"dead-tok">>], fcm_tokens()).

%% Verifies the notifier's HTTP 501 response contract only (standard APNs is
%% unsupported); it says nothing about MongooseIM's subscription handling.
http_apns_returns_501_without_dispatch(_) ->
    {501, #{<<"error">> := <<"unsupported_provider">>}} =
        request(
            post,
            "/v3/notification/apns-tok",
            #{<<"service">> => <<"apns">>, <<"alert">> => #{<<"body">> => <<"Hi">>}},
            auth()
        ),
    %% Neither FCM nor APNs was called.
    ?assertEqual([], ets:tab2list(calls)).

%% Fields outside the documented schema used to be dropped silently. They are
%% a 400 now, over the real listener, and nothing reaches a provider.
http_unknown_fields_return_400_without_delivery(_) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Base = #{<<"service">> => <<"fcm">>, <<"alert">> => #{<<"body">> => <<"Hi">>}},
    Cases = [
        {<<"ttl">>, 30, <<"time_to_live">>},
        {<<"notification">>, #{<<"body">> => <<"x">>}, <<"alert">>},
        {<<"bogus">>, 1, <<"bogus">>}
    ],
    lists:foreach(
        fun({Key, Val, Hint}) ->
            {400, Resp} = request(post, "/v3/notification/mim-tok-1", Base#{Key => Val}, auth()),
            ?assertEqual(<<"invalid_payload">>, maps:get(<<"error">>, Resp)),
            ?assertNotEqual(nomatch, binary:match(jsx:encode(Resp), Hint))
        end,
        Cases
    ),
    %% The collection route validates the same schema.
    Collection = #{
        <<"service">> => <<"fcm">>,
        <<"tokens">> => [#{<<"token">> => <<"mim-tok-1">>, <<"platform">> => <<"android">>}],
        <<"alert">> => #{<<"body">> => <<"Hi">>}
    },
    lists:foreach(
        fun({Key, Val, Hint}) ->
            {400, Resp} = request(post, "/v3/notification", Collection#{Key => Val}, auth()),
            %% The collection route reports schema errors as invalid_event.
            ?assertEqual(<<"invalid_event">>, maps:get(<<"error">>, Resp)),
            ?assertNotEqual(nomatch, binary:match(jsx:encode(Resp), Hint))
        end,
        Cases
    ),
    ?assertEqual([], ets:tab2list(calls)).

%% MongooseIM's own optional fields are part of the schema and stay accepted.
http_native_fields_still_accepted(_) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    {200, #{<<"status">> := <<"ok">>}} =
        request(
            post,
            "/v3/notification/mim-tok-9",
            #{
                <<"service">> => <<"fcm">>,
                <<"mode">> => <<"prod">>,
                <<"topic">> => <<"com.example.app">>,
                <<"mutable_content">> => true,
                <<"alert">> => #{<<"body">> => <<"Hi">>}
            },
            auth()
        ),
    ?assertEqual([<<"mim-tok-9">>], fcm_tokens()).

%% -------------------------------------------------------------------
%% RabbitMQ group: contract (unit level, notifier_dispatch stubbed)
%% -------------------------------------------------------------------

amqp_config(_) ->
    with_env([mongooseim_amqp_queue, mongooseim_amqp_exchange_type, token_store], fun() ->
        application:set_env(erlang_notifier, token_store, postgres),
        application:unset_env(erlang_notifier, mongooseim_amqp_queue),
        ?assertEqual({ok, disabled}, notifier_config:mongooseim_amqp_config()),
        application:set_env(erlang_notifier, mongooseim_amqp_queue, <<"notifier.events">>),
        ?assertEqual(
            {error, mongooseim_amqp_queue_conflict}, notifier_config:mongooseim_amqp_config()
        ),
        application:set_env(erlang_notifier, mongooseim_amqp_queue, <<"mim.push">>),
        application:set_env(erlang_notifier, mongooseim_amqp_exchange_type, <<"">>),
        ?assertEqual(
            {error, mongooseim_amqp_exchange_type_invalid}, notifier_config:mongooseim_amqp_config()
        ),
        application:set_env(erlang_notifier, mongooseim_amqp_exchange_type, <<"topic">>),
        {ok, Cfg} = notifier_config:mongooseim_amqp_config(),
        ?assertEqual(<<"mim.push">>, maps:get(queue, Cfg)),
        ?assertEqual([<<"chat_msg">>, <<"groupchat_msg">>], maps:get(exchanges, Cfg))
    end).

%% MongooseIM events carry user ids only: a queue without the PostgreSQL token
%% store is a configuration error (not a consumer that rejects every event).
%% A blank or missing queue never needs the token store.
amqp_config_requires_token_store(_) ->
    with_env([mongooseim_amqp_queue, token_store], fun() ->
        application:set_env(erlang_notifier, mongooseim_amqp_queue, <<"mim.push">>),
        lists:foreach(
            fun(Store) ->
                application:set_env(erlang_notifier, token_store, Store),
                ?assertEqual(
                    {error, mongooseim_amqp_requires_token_store},
                    notifier_config:mongooseim_amqp_config()
                )
            end,
            [none, undefined]
        ),
        application:set_env(erlang_notifier, token_store, postgres),
        ?assertMatch({ok, #{queue := <<"mim.push">>}}, notifier_config:mongooseim_amqp_config()),
        application:set_env(erlang_notifier, token_store, none),
        application:set_env(erlang_notifier, mongooseim_amqp_queue, <<>>),
        ?assertEqual({ok, disabled}, notifier_config:mongooseim_amqp_config()),
        application:set_env(erlang_notifier, mongooseim_amqp_queue, <<"  ">>),
        ?assertEqual({ok, disabled}, notifier_config:mongooseim_amqp_config()),
        application:unset_env(erlang_notifier, mongooseim_amqp_queue),
        ?assertEqual({ok, disabled}, notifier_config:mongooseim_amqp_config())
    end).

bare_jid_normalization(_) ->
    ?assertEqual(
        {ok, <<"alice@example.com">>}, notifier_mongooseim_amqp:bare_jid(<<"Alice@Example.COM/mobile">>)
    ),
    ?assertEqual({ok, <<"bob@chat.local">>}, notifier_mongooseim_amqp:bare_jid(<<"bob@chat.local">>)),
    ?assertEqual(error, notifier_mongooseim_amqp:bare_jid(<<"alice">>)),
    ?assertEqual(error, notifier_mongooseim_amqp:bare_jid(<<"@example.com">>)),
    ?assertEqual(error, notifier_mongooseim_amqp:bare_jid(<<"alice@">>)),
    ?assertEqual(error, notifier_mongooseim_amqp:bare_jid(123)).

handle_message_dispatches_normalized_chat(_) ->
    Body = chat_payload(<<"Alice@Example.COM/res">>, <<"Bob@Example.COM/phone">>, <<"Hello Bob">>),
    ?assertEqual(
        ack,
        notifier_mongooseim_amqp:handle_message(
            <<"bob@example.com.chat_msg_recv">>, Body, #{include_summary => true}
        )
    ),
    [{submit, Ev}] = ets:lookup(mim_dispatch_calls, submit),
    ?assertEqual([<<"bob@example.com">>], maps:get(user_ids, Ev)),
    ?assertEqual([fcm], maps:get(providers, Ev)),
    ?assertEqual(
        #{title => <<"alice@example.com">>, body => <<"Hello Bob">>}, maps:get(notification, Ev)
    ).

handle_message_ignores_non_push_events(_) ->
    Handle = fun notifier_mongooseim_amqp:handle_message/2,
    %% Presence is ignored.
    Presence = jsx:encode(#{<<"user_id">> => <<"alice@example.com">>, <<"present">> => true}),
    ?assertEqual(ack, Handle(<<"alice@example.com.presence">>, Presence)),
    %% Outgoing _sent event is acked without dispatch.
    Sent = chat_payload(<<"alice@example.com">>, <<"bob@example.com">>, <<"hi">>),
    ?assertEqual(ack, Handle(<<"alice@example.com.chat_msg_sent">>, Sent)),
    %% Self-message is acked without dispatch.
    Self = chat_payload(<<"alice@example.com/a">>, <<"alice@example.com/b">>, <<"note">>),
    ?assertEqual(ack, Handle(<<"alice@example.com.chat_msg_recv">>, Self)),
    %% Empty message body is acked without dispatch.
    Empty = chat_payload(<<"alice@example.com">>, <<"bob@example.com">>, <<>>),
    ?assertEqual(ack, Handle(<<"bob@example.com.chat_msg_recv">>, Empty)),
    ?assertEqual([], ets:lookup(mim_dispatch_calls, submit)).

handle_message_rejects_invalid(_) ->
    %% Malformed JSON and unsupported objects are rejected (no requeue loop).
    ?assertEqual(reject, notifier_mongooseim_amqp:handle_message(<<"k">>, <<"{bad json">>)),
    ?assertEqual(reject, notifier_mongooseim_amqp:handle_message(<<"k">>, jsx:encode(#{<<"foo">> => 1}))),
    ?assertEqual([], ets:lookup(mim_dispatch_calls, submit)).

handle_message_dispatch_errors(_) ->
    Body = chat_payload(<<"alice@example.com">>, <<"bob@example.com">>, <<"hi">>),
    Key = <<"bob@example.com.chat_msg_recv">>,
    %% no_targets is acked (user has no registered FCM token).
    meck:expect(notifier_dispatch, submit, fun(_Event) -> {error, no_targets} end),
    ?assertEqual(ack, notifier_mongooseim_amqp:handle_message(Key, Body)),
    %% token_store_disabled is rejected so events are not silently dropped.
    meck:expect(notifier_dispatch, submit, fun(_Event) -> {error, token_store_disabled} end),
    ?assertEqual(reject, notifier_mongooseim_amqp:handle_message(Key, Body)).

%% --- privacy: what actually reaches FCM ---------------------------------

-define(CHAT_KEY, <<"bob@example.com.chat_msg_recv">>).
-define(GROUPCHAT_KEY, <<"room@muc.example.com.groupchat_msg_recv">>).

%% Runs one message through the real consumer logic, then builds the real FCM
%% v1 message from the event it submitted (notifier_fcm:build_message/2 is what
%% send/2 encodes and posts), and returns it as the JSON FCM would receive.
fcm_payload_for(Handle, RoutingKey) ->
    ets:delete_all_objects(mim_dispatch_calls),
    Body = chat_payload(<<"Alice@Example.COM/res">>, <<"Bob@Example.COM/phone">>, <<"Secret plan">>),
    ?assertEqual(ack, Handle(RoutingKey, Body)),
    [{submit, Ev}] = ets:lookup(mim_dispatch_calls, submit),
    Target = #{token => <<"fcm-token">>, provider => fcm, platform => <<"android">>, device_id => undefined},
    {Ev, jsx:decode(jsx:encode(notifier_fcm:build_message(Ev, Target)), [return_maps])}.

amqp_summary_disabled_chat_and_groupchat(_) ->
    Variants = [
        {default, fun(K, B) -> notifier_mongooseim_amqp:handle_message(K, B) end},
        {explicit_false, fun(K, B) ->
            notifier_mongooseim_amqp:handle_message(K, B, #{include_summary => false})
        end}
    ],
    lists:foreach(
        fun({Variant, Handle}) ->
            lists:foreach(
                fun(Key) ->
                    {Ev, Fcm} = fcm_payload_for(Handle, Key),
                    Wire = string:lowercase(jsx:encode(Fcm)),
                    %% No sender, recipient, message text or JID anywhere in the payload.
                    lists:foreach(
                        fun(Needle) ->
                            ?assertEqual({Variant, Key, nomatch}, {Variant, Key, binary:match(Wire, Needle)})
                        end,
                        [<<"alice">>, <<"bob">>, <<"secret plan">>, <<"example.com">>, <<"@">>]
                    ),
                    ?assertEqual(
                        #{<<"title">> => <<"New message">>, <<"body">> => <<"You have a new message">>},
                        maps:get(<<"notification">>, Fcm)
                    ),
                    ?assertEqual(#{}, maps:get(data, Ev)),
                    Data = maps:get(<<"data">>, Fcm, #{}),
                    ?assertNot(maps:is_key(<<"from_user_id">>, Data)),
                    ?assertNot(maps:is_key(<<"to_user_id">>, Data))
                end,
                [?CHAT_KEY, ?GROUPCHAT_KEY]
            )
        end,
        Variants
    ).

amqp_summary_enabled_chat_and_groupchat(_) ->
    Handle = fun(K, B) -> notifier_mongooseim_amqp:handle_message(K, B, #{include_summary => true}) end,
    lists:foreach(
        fun(Key) ->
            {_Ev, Fcm} = fcm_payload_for(Handle, Key),
            ?assertMatch(
                #{<<"title">> := <<"alice@example.com">>, <<"body">> := <<"Secret plan">>},
                maps:get(<<"notification">>, Fcm)
            ),
            ?assertMatch(
                #{<<"from_user_id">> := <<"alice@example.com">>, <<"to_user_id">> := <<"bob@example.com">>},
                maps:get(<<"data">>, Fcm)
            )
        end,
        [?CHAT_KEY, ?GROUPCHAT_KEY]
    ).

%% --- consumer lifecycle, driven through the `ops' seam (no broker) --------

amqp_failed_subscribe_closes_channel(_) ->
    check_failed_attempt_closes_channel(subscribe).

amqp_failed_setup_call_closes_channel(_) ->
    check_failed_attempt_closes_channel(qos).

%% The first attempt fails after the channel was opened (and linked). The
%% channel must be closed and unlinked, the consumer must stay alive, and the
%% retry must work on a fresh channel.
check_failed_attempt_closes_channel(FailStep) ->
    Consumer = {Pid, _} = start_consumer(#{}, FailStep),
    try
        {opened, 1, Ch1} = await_fake(fun
            ({opened, 1, _}) -> true;
            (_) -> false
        end),
        {closed, Ch1} = await_fake(fun(X) -> X =:= {closed, Ch1} end),
        {links, Links1} = process_info(Pid, links),
        ?assertNot(lists:member(Ch1, Links1)),
        ?assert(is_process_alive(Pid)),
        {subscribed, Ch2, _} = await_subscribed(),
        ?assertNotEqual(Ch1, Ch2),
        {links, Links2} = process_info(Pid, links),
        ?assert(lists:member(Ch2, Links2)),
        ?assertNot(lists:member(Ch1, Links2))
    after
        stop_consumer(Consumer)
    end.

amqp_submit_failure_requeues_after_delay_and_recovers(_) ->
    Calls = atomics:new(1, []),
    meck:expect(notifier_dispatch, submit, fun(Event) ->
        ets:insert(mim_dispatch_calls, {submit, Event}),
        case atomics:add_get(Calls, 1, 1) of
            1 -> error(token_store_down);
            _ -> {ok, #{id => maps:get(id, Event), targets => 1}}
        end
    end),
    Delay = 500,
    %% include_summary in the consumer config must reach the message handler.
    Consumer = {Pid, _} = start_consumer(#{requeue_delay_ms => Delay, include_summary => true}, none),
    try
        {subscribed, Ch, CTag} = await_subscribed(),
        Body = chat_payload(<<"alice@example.com">>, <<"bob@example.com">>, <<"Hello">>),
        T0 = erlang:monotonic_time(millisecond),
        deliver(Pid, CTag, 7, Body),
        %% The first cast is the delayed requeue: no early ack or reject before it.
        {cast, Ch, Requeue} = await_cast(),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        ?assertEqual(#'basic.reject'{delivery_tag = 7, requeue = true}, Requeue),
        ?assert(Elapsed >= Delay),
        ?assert(is_process_alive(Pid)),
        %% The broker redelivers it; the delivery path works again.
        deliver(Pid, CTag, 8, Body),
        {cast, Ch, Ack} = await_cast(),
        ?assertEqual(#'basic.ack'{delivery_tag = 8}, Ack),
        ?assertEqual([], [C || {cast, _, _} = C <- drain_fake()]),
        ?assert(is_process_alive(Pid)),
        Submits = [E || {submit, E} <- ets:lookup(mim_dispatch_calls, submit)],
        ?assertEqual(2, length(Submits)),
        lists:foreach(
            fun(E) ->
                ?assertMatch(#{notification := #{title := <<"alice@example.com">>}}, E)
            end,
            Submits
        )
    after
        stop_consumer(Consumer)
    end.

amqp_stale_tags_are_dropped(_) ->
    Calls = atomics:new(1, []),
    meck:expect(notifier_dispatch, submit, fun(Event) ->
        ets:insert(mim_dispatch_calls, {submit, Event}),
        case atomics:add_get(Calls, 1, 1) of
            1 -> error(token_store_down);
            _ -> {ok, #{id => maps:get(id, Event), targets => 1}}
        end
    end),
    Consumer = {Pid, _} = start_consumer(#{requeue_delay_ms => 300}, none),
    try
        {subscribed, Ch1, CTag1} = await_subscribed(),
        Body = chat_payload(<<"alice@example.com">>, <<"bob@example.com">>, <<"Hello">>),
        %% Fails, so a requeue for (CTag1, 7) is scheduled.
        deliver(Pid, CTag1, 7, Body),
        ?assertEqual(
            ok, wait_until(fun() -> length(ets:lookup(mim_dispatch_calls, submit)) =:= 1 end)
        ),
        %% The channel dies; the consumer resubscribes with a new consumer tag
        %% (the retry is 1 s away, so the 300 ms timer fires first).
        exit(Ch1, kill),
        {subscribed, Ch2, CTag2} = await_subscribed(),
        ?assertNotEqual(CTag1, CTag2),
        ?assertNotEqual(Ch1, Ch2),
        %% A requeue and a delivery of the old subscription, now that a new
        %% channel is live: neither may touch it.
        Pid ! {requeue, CTag1, 7},
        deliver(Pid, CTag1, 9, Body),
        %% Sentinel: the consumer is FIFO, so once this is acked the stale
        %% messages above have been handled.
        deliver(Pid, CTag2, 10, Body),
        {cast, Ch2, #'basic.ack'{delivery_tag = 10}} = await_cast(),
        ?assertEqual([], [C || {cast, _, _} = C <- drain_fake()]),
        ?assertEqual(2, length(ets:lookup(mim_dispatch_calls, submit))),
        ?assert(is_process_alive(Pid))
    after
        stop_consumer(Consumer)
    end.

%% Fake AMQP client: every call is reported to the test process as {fake, _}.
%% FailStep (qos | subscribe | none) makes that step exit on the first channel.
start_consumer(CfgExtra, FailStep) ->
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Attempts = atomics:new(1, []),
    Cfg = maps:merge(
        #{
            queue => <<"mim.contract">>,
            exchanges => [<<"chat_msg">>],
            exchange_type => <<"topic">>,
            routing_keys => [<<"#.chat_msg_recv">>],
            requeue_delay_ms => 300,
            include_summary => false,
            ops => fake_ops(self(), Conn, Attempts, FailStep)
        },
        CfgExtra
    ),
    {ok, Pid} = notifier_mongooseim_amqp:start_link(Cfg),
    {Pid, Conn}.

stop_consumer({Pid, Conn}) ->
    try
        gen_server:stop(Pid)
    catch
        _:_ -> ok
    end,
    Conn ! stop,
    ok.

fake_ops(Parent, Conn, Attempts, FailStep) ->
    Send = fun(X) -> Parent ! {fake, X} end,
    #{
        get_connection => fun() -> {ok, Conn} end,
        open_channel => fun(_) ->
            N = atomics:add_get(Attempts, 1, 1),
            Ch = spawn(fun() ->
                receive
                    stop -> ok
                end
            end),
            Send({opened, N, Ch}),
            {ok, Ch}
        end,
        call => fun
            (_, #'basic.qos'{}) ->
                fail_step(FailStep, qos, Attempts),
                #'basic.qos_ok'{};
            (_, #'queue.declare'{}) ->
                #'queue.declare_ok'{};
            (_, #'exchange.declare'{}) ->
                #'exchange.declare_ok'{};
            (_, #'queue.bind'{}) ->
                #'queue.bind_ok'{}
        end,
        subscribe => fun(Ch, #'basic.consume'{consumer_tag = CTag}, _) ->
            fail_step(FailStep, subscribe, Attempts),
            Send({subscribed, Ch, CTag}),
            #'basic.consume_ok'{consumer_tag = CTag}
        end,
        cast => fun(Ch, Method) ->
            Send({cast, Ch, Method}),
            ok
        end,
        close => fun(Ch) ->
            Send({closed, Ch}),
            Ch ! stop,
            ok
        end
    }.

fail_step(Step, Step, Attempts) ->
    case atomics:get(Attempts, 1) of
        1 -> exit({fake_failure, Step});
        _ -> ok
    end;
fail_step(_, _, _) ->
    ok.

await_fake(Pred) ->
    receive
        {fake, X} ->
            case Pred(X) of
                true -> X;
                false -> await_fake(Pred)
            end
    after 5000 ->
        ct:fail({timeout_waiting_for_consumer, process_info(self(), messages)})
    end.

await_subscribed() ->
    await_fake(fun
        ({subscribed, _, _}) -> true;
        (_) -> false
    end).

await_cast() ->
    await_fake(fun
        ({cast, _, _}) -> true;
        (_) -> false
    end).

drain_fake() ->
    receive
        {fake, X} -> [X | drain_fake()]
    after 0 -> []
    end.

deliver(Pid, CTag, Tag, Body) ->
    Pid !
        {
            #'basic.deliver'{
                consumer_tag = CTag, delivery_tag = Tag, routing_key = ?CHAT_KEY
            },
            #amqp_msg{payload = Body}
        },
    ok.

%% -------------------------------------------------------------------
%% RabbitMQ group: native mod_event_pusher_rabbit messages, real broker,
%% real PostgreSQL token store, real consumer and dispatch pipeline
%% -------------------------------------------------------------------

amqp_exchanges_are_topic_and_bound(Config) ->
    %% Re-declaring with the native MongooseIM attributes fails (the channel
    %% closes with PRECONDITION_FAILED) if the consumer declared them otherwise.
    {ok, Conn} = notifier_amqp_conn:get_connection(),
    lists:foreach(
        fun(Exchange) ->
            {ok, Ch} = amqp_connection:open_channel(Conn),
            #'exchange.declare_ok'{} = amqp_channel:call(Ch, #'exchange.declare'{
                exchange = Exchange, type = <<"topic">>, durable = false
            }),
            amqp_channel:close(Ch)
        end,
        [<<"chat_msg">>, <<"groupchat_msg">>]
    ),
    %% Exactly one consumer is attached to the queue; the delivery tests below
    %% prove the bindings for both exchanges.
    ?assertMatch({_, 1}, queue_info(?config(queue, Config))).

amqp_chat_message_delivers_fcm(Config) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    Token = new_token(),
    ok = register_token(Bob, Token),
    %% Native chat_msg_recv message; mixed case and resources are normalized.
    publish(
        <<"chat_msg">>,
        <<Bob/binary, ".chat_msg_recv">>,
        chat_payload(
            <<(string:uppercase(Alice))/binary, "/res">>,
            <<(string:uppercase(Bob))/binary, "/phone">>,
            <<"Hello via MongooseIM RabbitMQ">>
        )
    ),
    ?assertEqual(ok, wait_until(fun() -> lists:member(Token, fcm_tokens()) end)),
    [Msg] = fcm_messages(),
    ?assertEqual(Token, maps:get(<<"token">>, Msg)),
    ?assertMatch(
        #{<<"title">> := Alice, <<"body">> := <<"Hello via MongooseIM RabbitMQ">>},
        maps:get(<<"notification">>, Msg)
    ),
    ?assertMatch(
        #{<<"from_user_id">> := Alice, <<"to_user_id">> := Bob}, maps:get(<<"data">>, Msg)
    ),
    %% Success bookkeeping: the token is kept and stamped.
    ?assertEqual([Token], tokens_of(Bob)),
    ?assertEqual(ok, wait_until(fun() -> last_success(Token) =/= null end)),
    ?assertEqual(ok, wait_until(fun() -> queue_empty(?config(queue, Config)) end)).

amqp_groupchat_message_delivers_fcm(_) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    Token = new_token(),
    ok = register_token(Bob, Token),
    publish(
        <<"groupchat_msg">>,
        <<"room@muc.", ?DOMAIN, ".groupchat_msg_recv">>,
        chat_payload(<<Alice/binary, "/res">>, <<Bob/binary, "/phone">>, <<"Hello room">>)
    ),
    ?assertEqual(ok, wait_until(fun() -> lists:member(Token, fcm_tokens()) end)),
    [Msg] = fcm_messages(),
    ?assertMatch(
        #{<<"title">> := Alice, <<"body">> := <<"Hello room">>}, maps:get(<<"notification">>, Msg)
    ).

amqp_ignored_events_are_not_delivered(Config) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    ok = register_token(Bob, new_token()),
    ok = register_token(Alice, new_token()),
    RecvKey = <<Bob/binary, ".chat_msg_recv">>,
    %% Presence payload, empty body and self message on a consumed key.
    publish(<<"chat_msg">>, RecvKey, jsx:encode(#{<<"user_id">> => Bob, <<"present">> => true})),
    publish(<<"chat_msg">>, RecvKey, chat_payload(Alice, Bob, <<>>)),
    publish(
        <<"chat_msg">>,
        RecvKey,
        chat_payload(<<Alice/binary, "/a">>, <<Alice/binary, "/b">>, <<"note">>)
    ),
    %% Sender-side event: its routing key is not bound, so the broker drops it.
    publish(<<"chat_msg">>, <<Alice/binary, ".chat_msg_sent">>, chat_payload(Alice, Bob, <<"hi">>)),
    Sentinel = sentinel(),
    ?assertEqual([Sentinel], fcm_tokens()),
    ?assertEqual(ok, wait_until(fun() -> queue_empty(?config(queue, Config)) end)).

amqp_missing_token_is_acked(Config) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Carol = new_user(<<"carol">>),
    publish(
        <<"chat_msg">>, <<Carol/binary, ".chat_msg_recv">>, chat_payload(Alice, Carol, <<"No token">>)
    ),
    Sentinel = sentinel(),
    ?assertEqual([Sentinel], fcm_tokens()),
    %% Acked (not requeued): nothing is left in the queue.
    ?assertEqual(ok, wait_until(fun() -> queue_empty(?config(queue, Config)) end)).

amqp_invalid_messages_are_rejected(Config) ->
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    ok = register_token(Bob, new_token()),
    Key = <<Bob/binary, ".chat_msg_recv">>,
    publish(<<"chat_msg">>, Key, <<"{bad json">>),
    publish(<<"chat_msg">>, Key, jsx:encode(#{<<"foo">> => 1})),
    publish(<<"chat_msg">>, Key, chat_payload(Alice, <<"not-a-jid">>, <<"hi">>)),
    %% The consumer survives and keeps consuming; rejected messages are
    %% dropped, not requeued.
    Sentinel = sentinel(),
    ?assertEqual([Sentinel], fcm_tokens()),
    ?assertEqual(ok, wait_until(fun() -> queue_empty(?config(queue, Config)) end)).

amqp_fcm_unregistered_deletes_token(_) ->
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    Dead = new_token(),
    ok = register_token(Bob, Dead),
    Key = <<Bob/binary, ".chat_msg_recv">>,
    NotFound = jsx:encode(#{<<"error">> => #{<<"code">> => 404, <<"status">> => <<"NOT_FOUND">>}}),
    mock_fcm(fun
        (T) when T =:= Dead -> {404, NotFound};
        (_) -> {200, fcm_ok_body()}
    end),
    publish(<<"chat_msg">>, Key, chat_payload(Alice, Bob, <<"Dead token">>)),
    ?assertEqual(ok, wait_until(fun() -> lists:member(Dead, fcm_tokens()) end)),
    ?assertEqual(ok, wait_until(fun() -> tokens_of(Bob) =:= [] end)),
    %% A later message finds no token for Bob and dispatches nothing to FCM.
    ets:delete_all_objects(calls),
    publish(<<"chat_msg">>, Key, chat_payload(Alice, Bob, <<"After delete">>)),
    Sentinel = sentinel(),
    ?assertEqual([Sentinel], fcm_tokens()).

%% Privacy off (the default) through the real broker, PostgreSQL and FCM seam:
%% neither chat nor groupchat content, sender or recipient reaches the payload.
%% The group boots with the summary on, so restart the app with it off; this is
%% the last case of the group and end_per_group restores the environment.
amqp_summary_disabled_through_rabbitmq(Config) ->
    Queue = ?config(queue, Config),
    _ = application:stop(erlang_notifier),
    _ = application:unload(erlang_notifier),
    true = os:putenv("MONGOOSEIM_AMQP_INCLUDE_SUMMARY", "false"),
    {ok, _} = application:ensure_all_started(erlang_notifier),
    ?assertEqual(ok, wait_until(fun() -> consumer_ready(Queue) end, 100)),
    mock_fcm(fun(_) -> {200, fcm_ok_body()} end),
    Alice = new_user(<<"alice">>),
    Bob = new_user(<<"bob">>),
    Token = new_token(),
    ok = register_token(Bob, Token),
    Body = chat_payload(<<Alice/binary, "/res">>, <<Bob/binary, "/phone">>, <<"Secret plan">>),
    publish(<<"chat_msg">>, <<Bob/binary, ".chat_msg_recv">>, Body),
    publish(<<"groupchat_msg">>, <<"room@muc.", ?DOMAIN, ".groupchat_msg_recv">>, Body),
    ?assertEqual(ok, wait_until(fun() -> length(fcm_messages()) =:= 2 end)),
    lists:foreach(
        fun(Msg) ->
            ?assertEqual(Token, maps:get(<<"token">>, Msg)),
            ?assertEqual(
                #{<<"title">> => <<"New message">>, <<"body">> => <<"You have a new message">>},
                maps:get(<<"notification">>, Msg)
            ),
            Data = maps:get(<<"data">>, Msg, #{}),
            ?assertNot(maps:is_key(<<"from_user_id">>, Data)),
            ?assertNot(maps:is_key(<<"to_user_id">>, Data)),
            Wire = string:lowercase(jsx:encode(Msg)),
            lists:foreach(
                fun(Needle) -> ?assertEqual(nomatch, binary:match(Wire, Needle)) end,
                [<<"alice">>, <<"bob">>, <<"secret plan">>, <<"example.com">>, <<"@">>]
            )
        end,
        fcm_messages()
    ),
    ?assertEqual(ok, wait_until(fun() -> queue_empty(Queue) end)).

%% -------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------

boot(Env) ->
    Saved = [{K, os:getenv(K)} || {K, _} <- Env],
    _ = application:stop(erlang_notifier),
    _ = application:unload(erlang_notifier),
    [os:putenv(K, V) || {K, V} <- Env],
    {ok, _} = application:ensure_all_started(erlang_notifier),
    Saved.

stop_notifier(Config) ->
    _ = application:stop(erlang_notifier),
    _ = application:unload(erlang_notifier),
    lists:foreach(
        fun
            ({K, false}) -> os:unsetenv(K);
            ({K, V}) -> os:putenv(K, V)
        end,
        ?config(saved_env, Config)
    ).

%% The app is stopped by now, so open a short-lived connection with the same
%% settings and defaults as notifier_config.
delete_queue(Queue) ->
    Params = #amqp_params_network{
        host = env("AMQP_HOST", "localhost"),
        port = list_to_integer(env("AMQP_PORT", "5672")),
        username = list_to_binary(env("AMQP_USER", "guest")),
        password = list_to_binary(env("AMQP_PASSWORD", "guest")),
        virtual_host = list_to_binary(env("AMQP_VHOST", "/"))
    },
    case amqp_connection:start(Params) of
        {ok, Conn} ->
            {ok, Ch} = amqp_connection:open_channel(Conn),
            _ = amqp_channel:call(Ch, #'queue.delete'{queue = Queue}),
            amqp_connection:close(Conn),
            ok;
        {error, Reason} ->
            ct:pal("could not delete queue ~s: ~p", [Queue, Reason])
    end.

missing_services() ->
    PgPort = list_to_integer(env("POSTGRES_PORT", "5432")),
    AmqpPort = list_to_integer(env("AMQP_PORT", "5672")),
    [postgres || not reachable(env("POSTGRES_HOST", "localhost"), PgPort)] ++
        [rabbitmq || not reachable(env("AMQP_HOST", "localhost"), AmqpPort)].

with_env(Keys, Fun) ->
    Saved = [{K, application:get_env(erlang_notifier, K)} || K <- Keys],
    try
        Fun()
    after
        [restore_env(K, V) || {K, V} <- Saved]
    end.

restore_env(Key, undefined) -> application:unset_env(erlang_notifier, Key);
restore_env(Key, {ok, V}) -> application:set_env(erlang_notifier, Key, V).

set_route(R) -> application:set_env(erlang_notifier, mongooseim_http_route, R).

drop_table(Name) ->
    try
        ets:delete(Name)
    catch
        error:badarg -> ok
    end.

chat_payload(From, To, Msg) ->
    jsx:encode(#{<<"from_user_id">> => From, <<"to_user_id">> => To, <<"message">> => Msg}).

fcm_ok_body() ->
    jsx:encode(#{<<"name">> => <<"projects/test-project/messages/1">>}).

new_user(Prefix) ->
    N = integer_to_binary(erlang:unique_integer([positive])),
    <<Prefix/binary, N/binary, "@", ?DOMAIN>>.

new_token() ->
    <<"mim-tok-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>.

%% Registers an FCM token through the real /v1/tokens endpoint.
register_token(UserId, Token) ->
    Body = jsx:encode(#{
        <<"user_id">> => UserId,
        <<"provider">> => <<"fcm">>,
        <<"platform">> => <<"android">>,
        <<"token">> => Token
    }),
    {ok, {{_, 204, _}, _, _}} =
        httpc:request(post, {url("/v1/tokens"), auth(), "application/json", Body}, [], []),
    ok.

%% Delivers one more message and waits for it. The consumer is a single FIFO
%% process, so once the sentinel is delivered every earlier message has been
%% handled and "nothing else was sent" assertions are race-free.
sentinel() ->
    User = new_user(<<"sentinel">>),
    Token = new_token(),
    ok = register_token(User, Token),
    publish(
        <<"chat_msg">>,
        <<User/binary, ".chat_msg_recv">>,
        chat_payload(new_user(<<"alice">>), User, <<"sentinel">>)
    ),
    ?assertEqual(ok, wait_until(fun() -> lists:member(Token, fcm_tokens()) end)),
    Token.

tokens_of(User) ->
    {selected, Rows} = rdbms:sql_query(
        "SELECT token FROM device_tokens WHERE user_id = $1 ORDER BY token", [User]
    ),
    [T || {T} <- Rows].

last_success(Token) ->
    {selected, [{Stamp}]} =
        rdbms:sql_query("SELECT last_success FROM device_tokens WHERE token = $1", [Token]),
    Stamp.

publish(Exchange, RoutingKey, Payload) ->
    {ok, Conn} = notifier_amqp_conn:get_connection(),
    {ok, Ch} = amqp_connection:open_channel(Conn),
    ok = amqp_channel:call(
        Ch,
        #'basic.publish'{exchange = Exchange, routing_key = RoutingKey},
        #amqp_msg{payload = Payload}
    ),
    amqp_channel:close(Ch).

%% {ReadyMessages, Consumers} of the consumer queue, or undefined.
queue_info(Queue) ->
    try
        {ok, Conn} = notifier_amqp_conn:get_connection(),
        {ok, Ch} = amqp_connection:open_channel(Conn),
        #'queue.declare_ok'{message_count = M, consumer_count = C} =
            amqp_channel:call(Ch, #'queue.declare'{queue = Queue, passive = true}),
        amqp_channel:close(Ch),
        {M, C}
    catch
        _:_ -> undefined
    end.

consumer_ready(Queue) ->
    case queue_info(Queue) of
        {_, C} when C >= 1 -> true;
        _ -> false
    end.

queue_empty(Queue) ->
    case queue_info(Queue) of
        {0, _} -> true;
        _ -> false
    end.

fcm_messages() -> [M || {fcm, M} <- ets:lookup(calls, fcm)].

fcm_tokens() -> [maps:get(<<"token">>, M) || M <- fcm_messages()].

mock_fcm(Responder) ->
    meck:expect(notifier_httpc, post, fun
        ("https://oauth2.googleapis.com/token", _, _, Body) ->
            #{<<"assertion">> := _} = maps:from_list(uri_string:dissect_query(Body)),
            {ok, {200, [], jsx:encode(#{<<"access_token">> => <<"ya29.test">>, <<"expires_in">> => 3600})}};
        ("https://fcm.googleapis.com/v1/projects/test-project/messages:send", Headers, _, Body) ->
            [{"authorization", "Bearer ya29.test"}] = Headers,
            #{<<"message">> := Msg} = jsx:decode(Body, [return_maps]),
            ets:insert(calls, {fcm, Msg}),
            {Status, Resp} = Responder(maps:get(<<"token">>, Msg)),
            {ok, {Status, [], Resp}}
    end).

err(Status, Msg) ->
    jsx:encode(#{<<"error">> => #{<<"code">> => 400, <<"status">> => Status, <<"message">> => Msg}}).

auth() -> [{"authorization", "Bearer " ++ ?KEY}].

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

env(K, D) ->
    case os:getenv(K) of
        V when V =:= false; V =:= "" -> D;
        V -> V
    end.

reachable(Host, Port) ->
    case gen_tcp:connect(Host, Port, [], 1000) of
        {ok, S} ->
            gen_tcp:close(S),
            true;
        _ ->
            false
    end.

wait_until(Fun) -> wait_until(Fun, 100).
wait_until(_Fun, 0) ->
    timeout;
wait_until(Fun, N) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(100),
            wait_until(Fun, N - 1)
    end.
