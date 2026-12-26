%% SPDX-License-Identifier: Apache-2.0
%%
%% Integration tests against a real PostgreSQL (token store) and
%% RabbitMQ (consumer). Each group is skipped when its service is not
%% reachable; `docker compose up -d postgres rabbitmq' provides both on
%% the default ports. Override with POSTGRES_* / AMQP_* env vars.
%%
%% Push providers are still mocked at the HTTP seam.
-module(notifier_integration_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-compile([export_all, nowarn_export_all]).

-define(PORT, 18081).

all() -> [{group, postgres}, {group, amqp}].

groups() ->
    [
        {postgres, [sequence], [
            register_and_send_by_user_id,
            voip_token_registered_alongside,
            device_id_replaces_old_token,
            token_moves_to_new_user,
            dead_token_is_deleted_and_success_stamped,
            exclude_device_ids_skips_device,
            unregister_token,
            migrations_are_idempotent
        ]},
        {amqp, [sequence], [
            amqp_event_is_consumed_and_delivered,
            amqp_invalid_event_is_rejected,
            amqp_batch_retry_never_duplicates
        ]}
    ].

init_per_group(postgres, Config) ->
    case reachable(env("POSTGRES_HOST", "localhost"), list_to_integer(env("POSTGRES_PORT", "5432"))) of
        false ->
            {skip, postgres_not_reachable};
        true ->
            %% Default to the docker-compose.yml credentials; POSTGRES_* env vars still win.
            boot(
                [
                    {"TOKEN_STORE", "postgres"},
                    {"AMQP_ENABLED", "false"},
                    {"POSTGRES_PASSWORD", env("POSTGRES_PASSWORD", "notifier")}
                ],
                Config
            )
    end;
init_per_group(amqp, Config) ->
    case reachable(env("AMQP_HOST", "localhost"), list_to_integer(env("AMQP_PORT", "5672"))) of
        false ->
            {skip, rabbitmq_not_reachable};
        true ->
            Queue = <<"notifier.test.", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
            boot(
                [
                    {"TOKEN_STORE", "none"},
                    {"AMQP_ENABLED", "true"},
                    {"AMQP_CONSUMERS", "1"},
                    {"AMQP_QUEUE", binary_to_list(Queue)},
                    {"AMQP_EXCHANGE", "notifier.test"}
                ],
                [{queue, Queue} | Config]
            )
    end.

end_per_group(_, _Config) ->
    application:stop(erlang_notifier),
    ok.

boot(Env, Config) ->
    application:stop(erlang_notifier),
    application:unload(erlang_notifier),
    [os:putenv(K, V) || {K, V} <- [{"HTTP_PORT", integer_to_list(?PORT)}, {"API_KEY", ""} | Env]],
    {ok, _} = application:ensure_all_started(erlang_notifier),
    {ok, _} = application:ensure_all_started(inets),
    Config.

init_per_testcase(_Case, Config) ->
    case notifier_config:token_store_enabled() of
        true -> {updated, _} = rdbms:sql_query("DELETE FROM device_tokens");
        false -> ok
    end,
    ets:new(sent, [named_table, public, duplicate_bag]),
    meck:new([notifier_fcm_oauth, notifier_httpc, notifier_apns_auth, notifier_apns_http], [passthrough]),
    meck:expect(notifier_fcm_oauth, get_token, fun() -> {ok, <<"access">>} end),
    meck:expect(notifier_fcm_oauth, project_id, fun() -> <<"p">> end),
    meck:expect(notifier_apns_auth, get_token, fun() -> {ok, <<"jwt">>} end),
    meck:expect(notifier_apns_auth, topic, fun() -> <<"com.example.app">> end),
    respond(fun(_) -> 200 end),
    Config.

end_per_testcase(_Case, _Config) ->
    meck:unload(),
    ets:delete(sent),
    ok.

%% -------------------------------------------------------------------
%% postgres
%% -------------------------------------------------------------------

register_and_send_by_user_id(_) ->
    204 = register(#{user_id => <<"alice">>, token => <<"fcm-1">>, platform => <<"android">>}),
    204 = register(#{user_id => <<"alice">>, token => <<"fcm-2">>, platform => <<"ios">>}),
    {200, #{<<"success">> := true, <<"results">> := R}} =
        send(#{type => notification, user_id => <<"alice">>, alert => #{title => <<"Hi">>}}),
    ?assertEqual([<<"fcm-1">>, <<"fcm-2">>], lists:sort([maps:get(<<"token">>, X) || X <- R])).

voip_token_registered_alongside(_) ->
    204 = register(#{
        user_id => <<"bob">>, token => <<"fcm-b">>, voip_token => <<"voip-b">>, platform => <<"ios">>
    }),
    %% A notification only uses FCM...
    {200, #{<<"results">> := [#{<<"token">> := <<"fcm-b">>}]}} =
        send(#{type => notification, user_id => <<"bob">>, alert => #{body => <<"x">>}}),
    %% ...a call uses both.
    {200, #{<<"results">> := R}} = send(#{type => voip, user_id => <<"bob">>}),
    ?assertEqual(
        [{<<"apns_voip">>, <<"voip-b">>}, {<<"fcm">>, <<"fcm-b">>}],
        lists:sort([{maps:get(<<"provider">>, X), maps:get(<<"token">>, X)} || X <- R])
    ).

device_id_replaces_old_token(_) ->
    204 = register(#{user_id => <<"carol">>, token => <<"old">>, device_id => <<"dev-1">>}),
    204 = register(#{user_id => <<"carol">>, token => <<"new">>, device_id => <<"dev-1">>}),
    ?assertEqual([<<"new">>], tokens_of(<<"carol">>)).

token_moves_to_new_user(_) ->
    204 = register(#{user_id => <<"dave">>, token => <<"shared">>}),
    204 = register(#{user_id => <<"erin">>, token => <<"shared">>}),
    ?assertEqual([], tokens_of(<<"dave">>)),
    ?assertEqual([<<"shared">>], tokens_of(<<"erin">>)).

dead_token_is_deleted_and_success_stamped(_) ->
    204 = register(#{user_id => <<"frank">>, token => <<"alive">>}),
    204 = register(#{user_id => <<"frank">>, token => <<"dead">>}),
    respond(fun
        (<<"dead">>) -> 404;
        (_) -> 200
    end),
    {200, #{<<"success">> := false}} = send(#{type => data, user_id => <<"frank">>}),
    ?assertEqual([<<"alive">>], tokens_of(<<"frank">>)),
    {selected, [{Stamp}]} = rdbms:sql_query("SELECT last_success FROM device_tokens WHERE token = 'alive'"),
    ?assertNotEqual(null, Stamp).

exclude_device_ids_skips_device(_) ->
    204 = register(#{user_id => <<"gina">>, token => <<"t-phone">>, device_id => <<"phone">>}),
    204 = register(#{user_id => <<"gina">>, token => <<"t-tablet">>, device_id => <<"tablet">>}),
    {200, #{<<"results">> := [#{<<"token">> := <<"t-tablet">>}]}} =
        send(#{type => data, user_id => <<"gina">>, exclude_device_ids => [<<"phone">>]}).

unregister_token(_) ->
    204 = register(#{user_id => <<"hank">>, token => <<"bye">>}),
    {ok, {{_, 204, _}, _, _}} = httpc:request(
        delete,
        {url("/v1/tokens"), [], "application/json", jsx:encode(#{user_id => <<"hank">>, token => <<"bye">>})},
        [],
        []
    ),
    {404, #{<<"error">> := <<"no_targets">>}} = send(#{type => data, user_id => <<"hank">>}).

migrations_are_idempotent(_) ->
    ok = notifier_migrate:run(),
    {selected, Rows} = rdbms:sql_query("SELECT version FROM schema_migrations"),
    ?assert(lists:member({<<"001_device_tokens.sql">>}, Rows)).

%% -------------------------------------------------------------------
%% amqp
%% -------------------------------------------------------------------

amqp_event_is_consumed_and_delivered(Config) ->
    ok = wait_until(fun notifier_amqp_conn:connected/0),
    timer:sleep(500),
    publish(Config, jsx:encode(#{type => data, tokens => [#{token => <<"from-amqp">>}]})),
    ok = wait_until(fun() -> ets:lookup(sent, <<"from-amqp">>) =/= [] end).

amqp_invalid_event_is_rejected(Config) ->
    publish(Config, <<"{\"type\":\"bogus\"}">>),
    publish(Config, jsx:encode(#{type => data, tokens => [#{token => <<"after-bad">>}]})),
    %% The consumer survived the bad message and keeps consuming.
    ok = wait_until(fun() -> ets:lookup(sent, <<"after-bad">>) =/= [] end).

%% A token store failure on one event of a JSON-array message requeues the
%% whole message through real RabbitMQ with nothing delivered; after the store
%% recovers, the redelivery delivers every event exactly once.
amqp_batch_retry_never_duplicates(Config) ->
    ok = wait_until(fun notifier_amqp_conn:connected/0),
    timer:sleep(500),
    meck:new(notifier_token_store, [passthrough]),
    meck:expect(notifier_token_store, enabled, fun() -> true end),
    meck:expect(notifier_token_store, mark_success, fun(_) -> ok end),
    meck:expect(notifier_token_store, lookup, fun
        (<<"u-ok">>, _) -> {ok, [#{token => <<"stored-1">>, provider => fcm}]};
        (<<"u-down">>, _) -> {error, db_down}
    end),
    try
        publish(
            Config,
            jsx:encode([
                #{type => data, tokens => [#{token => <<"direct-1">>}]},
                #{type => data, user_id => <<"u-ok">>},
                #{type => data, user_id => <<"u-down">>}
            ])
        ),
        ok = wait_until(fun() ->
            meck:num_calls(notifier_token_store, lookup, [<<"u-down">>, '_']) >= 1
        end),
        %% Failed attempt: nothing was delivered, not even the events that resolved.
        ?assertEqual([], ets:tab2list(sent)),
        meck:expect(notifier_token_store, lookup, fun
            (<<"u-ok">>, _) -> {ok, [#{token => <<"stored-1">>, provider => fcm}]};
            (<<"u-down">>, _) -> {ok, [#{token => <<"stored-2">>, provider => fcm}]}
        end),
        %% The consumer requeues after a delay (default 5 s), then redelivers.
        ok = wait_until(fun() -> length(ets:tab2list(sent)) >= 3 end, 200),
        timer:sleep(500),
        ?assertEqual(
            [<<"direct-1">>, <<"stored-1">>, <<"stored-2">>],
            lists:sort([T || {T} <- ets:tab2list(sent)])
        )
    after
        meck:unload(notifier_token_store)
    end.

%% -------------------------------------------------------------------

respond(StatusFun) ->
    meck:expect(notifier_httpc, post, fun(_Url, _H, _CT, Body) ->
        #{<<"message">> := #{<<"token">> := T}} = jsx:decode(Body, [return_maps]),
        ets:insert(sent, {T}),
        {ok, {StatusFun(T), [], <<"{}">>}}
    end),
    meck:expect(notifier_apns_http, post, fun(_Host, <<"/3/device/", T/binary>>, _H, _B) ->
        ets:insert(sent, {T}),
        {ok, {StatusFun(T), [], <<>>}}
    end).

register(Body) ->
    {ok, {{_, Status, _}, _, _}} =
        httpc:request(post, {url("/v1/tokens"), [], "application/json", jsx:encode(Body)}, [], []),
    Status.

send(Event) ->
    {ok, {{_, Status, _}, _, Resp}} =
        httpc:request(
            post,
            {url("/v3/notification?sync=true"), [], "application/json", jsx:encode(Event)},
            [],
            [{body_format, binary}]
        ),
    {Status, jsx:decode(Resp, [return_maps])}.

tokens_of(User) ->
    {selected, Rows} = rdbms:sql_query("SELECT token FROM device_tokens WHERE user_id = $1 ORDER BY token", [
        User
    ]),
    [T || {T} <- Rows].

publish(Config, Payload) ->
    {ok, Conn} = notifier_amqp_conn:get_connection(),
    {ok, Ch} = amqp_connection:open_channel(Conn),
    ok = amqp_channel:call(
        Ch,
        #'basic.publish'{exchange = <<"notifier.test">>, routing_key = <<"user.event">>},
        #amqp_msg{payload = Payload}
    ),
    amqp_channel:close(Ch),
    _ = Config,
    ok.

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
