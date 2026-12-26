%%%----------------------------------------------------------------------
%%% File    : notifier_boot_matrix_SUITE.erl
%%% Purpose : API_ENABLED x AMQP_ENABLED x XMPP_COMPONENT_ENABLED boot matrix
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc Boots the application once per combination of the three ingress
%%% flags and checks that exactly the enabled ingresses run, while the
%%% shared supervisor stays up. TOKEN_STORE stays `none', so no database
%%% is touched. AMQP and XMPP point at closed local ports: both only
%%% retry with backoff, which is enough to prove they were started.
%%%
%%% Isolation: every OS variable behind a setting is saved and unset for
%%% the suite and restored (set or unset, as it was) at the end. The whole
%%% application env is saved before each case and restored after it, even
%%% when the case fails, because `notifier_config:load/0' writes every
%%% setting into it. After each case the HTTP listener must be gone from
%%% Ranch.
-module(notifier_boot_matrix_SUITE).

-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    api_off_amqp_off_xmpp_off/1,
    api_off_amqp_off_xmpp_on/1,
    api_off_amqp_on_xmpp_off/1,
    api_off_amqp_on_xmpp_on/1,
    api_on_amqp_off_xmpp_off/1,
    api_on_amqp_off_xmpp_on/1,
    api_on_amqp_on_xmpp_off/1,
    api_on_amqp_on_xmpp_on/1,
    api_env_var_false_wins/1,
    defaults_unchanged/1,
    mim_amqp_requires_token_store/1,
    mim_amqp_blank_queue_needs_no_token_store/1,
    mim_queue_ignored_when_amqp_disabled/1
]).

-define(APP, erlang_notifier).
-define(LISTENER, notifier_http_listener).

%% Every setting of notifier_config:?SETTINGS whose OS variable is the
%% upper-cased key name. Keep in sync with that list.
-define(KEYS, [
    api_enabled,
    http_port,
    api_key,
    token_store,
    tokens_per_user_limit,
    amqp_enabled,
    amqp_host,
    amqp_port,
    amqp_user,
    amqp_password,
    amqp_vhost,
    amqp_heartbeat,
    amqp_consumers,
    amqp_prefetch,
    amqp_queue,
    amqp_exchange,
    amqp_exchange_type,
    amqp_routing_keys,
    amqp_declare,
    fcm_service_account_json,
    fcm_project_id,
    fcm_pool_size,
    apns_auth_key_p8,
    apns_key_id,
    apns_team_id,
    apns_topic,
    apns_use_sandbox,
    apns_pool_size,
    xmpp_component_enabled,
    xmpp_component_host,
    xmpp_component_port,
    xmpp_component_domain,
    xmpp_component_secret,
    xmpp_component_allowed_from,
    xmpp_component_max_inflight,
    xmpp_component_delivery_timeout_ms,
    xmpp_component_max_stanza_bytes,
    xmpp_component_reconnect_min_ms,
    xmpp_component_reconnect_max_ms,
    xmpp_component_include_summary,
    mongooseim_http_route,
    mongooseim_amqp_queue,
    mongooseim_amqp_exchanges,
    mongooseim_amqp_exchange_type,
    mongooseim_amqp_routing_keys,
    mongooseim_amqp_include_summary
]).
%% Settings whose OS variable is not the upper-cased key (pg_* -> POSTGRES_*).
-define(EXTRA_VARS, [
    "POSTGRES_HOST",
    "POSTGRES_PORT",
    "POSTGRES_USER",
    "POSTGRES_PASSWORD",
    "POSTGRES_DATABASE",
    "POSTGRES_POOL_SIZE",
    "POSTGRES_SSL"
]).

all() ->
    [
        api_off_amqp_off_xmpp_off,
        api_off_amqp_off_xmpp_on,
        api_off_amqp_on_xmpp_off,
        api_off_amqp_on_xmpp_on,
        api_on_amqp_off_xmpp_off,
        api_on_amqp_off_xmpp_on,
        api_on_amqp_on_xmpp_off,
        api_on_amqp_on_xmpp_on,
        api_env_var_false_wins,
        defaults_unchanged,
        mim_amqp_requires_token_store,
        mim_amqp_blank_queue_needs_no_token_store,
        mim_queue_ignored_when_amqp_disabled
    ].

env_vars() ->
    [string:uppercase(atom_to_list(K)) || K <- ?KEYS] ++ ?EXTRA_VARS.

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(inets),
    %% A set OS variable would win over the app env this suite sets.
    SavedOs = [{V, os:getenv(V)} || V <- env_vars()],
    SavedApp = application:get_all_env(?APP),
    lists:foreach(fun os:unsetenv/1, env_vars()),
    [{saved_os_env, SavedOs}, {suite_app_env, SavedApp} | Config].

end_per_suite(Config) ->
    _ = application:stop(?APP),
    restore_os_env(?config(saved_os_env, Config)),
    restore_app_env(?config(suite_app_env, Config)),
    ok.

init_per_testcase(_Case, Config) ->
    _ = application:stop(?APP),
    Saved = application:get_all_env(?APP),
    lists:foreach(fun(K) -> application:unset_env(?APP, K) end, ?KEYS),
    application:set_env(?APP, token_store, none),
    application:set_env(?APP, http_port, free_port()),
    application:set_env(?APP, amqp_port, free_port()),
    application:set_env(?APP, xmpp_component_host, "127.0.0.1"),
    application:set_env(?APP, xmpp_component_port, free_port()),
    application:set_env(?APP, xmpp_component_domain, <<"push.example.test">>),
    application:set_env(?APP, xmpp_component_secret, <<"matrix-test-secret">>),
    application:set_env(?APP, xmpp_component_allowed_from, [<<"example.test">>]),
    [{saved_app_env, Saved} | Config].

%% Runs after a failed case too. The listener check comes first; the
%% restore always runs, and a leaked listener is stopped so it cannot
%% disturb the next case.
end_per_testcase(_Case, Config) ->
    _ = application:stop(?APP),
    try
        assert_no_listener()
    after
        try
            cowboy:stop_listener(?LISTENER)
        catch
            _:_ -> ok
        end,
        lists:foreach(fun os:unsetenv/1, env_vars()),
        restore_app_env(?config(saved_app_env, Config))
    end,
    ok.

api_off_amqp_off_xmpp_off(_) -> run(false, false, false).
api_off_amqp_off_xmpp_on(_) -> run(false, false, true).
api_off_amqp_on_xmpp_off(_) -> run(false, true, false).
api_off_amqp_on_xmpp_on(_) -> run(false, true, true).
api_on_amqp_off_xmpp_off(_) -> run(true, false, false).
api_on_amqp_off_xmpp_on(_) -> run(true, false, true).
api_on_amqp_on_xmpp_off(_) -> run(true, true, false).
api_on_amqp_on_xmpp_on(_) -> run(true, true, true).

%% API_ENABLED from the OS environment: it wins over an app env that says
%% true, and the listener must not start. end_per_testcase unsets it.
api_env_var_false_wins(_) ->
    true = os:putenv("API_ENABLED", "false"),
    application:set_env(?APP, api_enabled, true),
    ok = notifier_config:load(),
    false = notifier_config:api_enabled(),
    boot(),
    check(false, false, false).

%% No flag set at all: API on, AMQP off, XMPP off, as before this change.
defaults_unchanged(_) ->
    lists:foreach(
        fun(K) -> application:unset_env(?APP, K) end,
        [api_enabled, amqp_enabled, xmpp_component_enabled]
    ),
    boot(),
    check(true, false, false).

%% Native MongooseIM RabbitMQ ingestion (MONGOOSEIM_AMQP_QUEUE) needs the
%% PostgreSQL token store: the boot fails with a clear reason instead of
%% starting a consumer that rejects every event. Nothing may be left running.
mim_amqp_requires_token_store(_) ->
    application:set_env(?APP, amqp_enabled, true),
    application:set_env(?APP, mongooseim_amqp_queue, <<"mim.push">>),
    {error, {?APP, {{invalid_mongooseim_amqp_config, mongooseim_amqp_requires_token_store}, _}}} =
        application:ensure_all_started(?APP),
    undefined = whereis(erlang_notifier_sup),
    undefined = whereis(notifier_amqp_sup),
    ok.

%% Generic RabbitMQ consumers still run without a token store when the
%% MongooseIM queue is blank.
mim_amqp_blank_queue_needs_no_token_store(_) ->
    application:set_env(?APP, mongooseim_amqp_queue, <<"  ">>),
    run(false, true, false).

%% AMQP disabled: MONGOOSEIM_AMQP_QUEUE is not validated, no PostgreSQL needed.
mim_queue_ignored_when_amqp_disabled(_) ->
    application:set_env(?APP, mongooseim_amqp_queue, <<"mim.push">>),
    run(true, false, false).

run(Api, Amqp, Xmpp) ->
    application:set_env(?APP, api_enabled, Api),
    application:set_env(?APP, amqp_enabled, Amqp),
    application:set_env(?APP, xmpp_component_enabled, Xmpp),
    boot(),
    check(Api, Amqp, Xmpp).

boot() ->
    {ok, _} = application:ensure_all_started(?APP).

check(Api, Amqp, Xmpp) ->
    %% Shared parts stay up whatever is enabled.
    true = is_pid(whereis(erlang_notifier_sup)),
    true = is_pid(whereis(notifier_fcm_oauth)),
    true = is_pid(whereis(notifier_apns_auth)),
    Api = http_listening(),
    Api = listener_registered(),
    case Api of
        true -> health_ok();
        false -> ok
    end,
    Amqp = is_pid(whereis(notifier_amqp_sup)),
    Xmpp = is_pid(whereis(notifier_xmpp_sup)),
    ok.

http_port() ->
    application:get_env(?APP, http_port, undefined).

http_listening() ->
    case gen_tcp:connect("127.0.0.1", http_port(), [binary], 1000) of
        {ok, S} ->
            gen_tcp:close(S),
            true;
        {error, _} ->
            false
    end.

%% A real request: 200 and the documented body.
health_ok() ->
    Url = "http://127.0.0.1:" ++ integer_to_list(http_port()) ++ "/health",
    {ok, {{_, 200, _}, _, Body}} =
        httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}]),
    {match, _} = re:run(Body, <<"\"status\"\\s*:\\s*\"ok\"">>),
    ok.

%% Ranch's own registry, not our supervisor: this is where a leaked
%% listener would show.
listener_registered() ->
    case whereis(ranch_server) of
        undefined -> false;
        _ -> maps:is_key(?LISTENER, ranch:info())
    end.

assert_no_listener() ->
    wait_until(fun() -> not listener_registered() end, 20, {http_listener_leaked, ?LISTENER}).

wait_until(_Fun, 0, Reason) ->
    ct:fail(Reason);
wait_until(Fun, N, Reason) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(50),
            wait_until(Fun, N - 1, Reason)
    end.

restore_os_env(Saved) ->
    lists:foreach(
        fun
            ({V, false}) -> os:unsetenv(V);
            ({V, Val}) -> os:putenv(V, Val)
        end,
        Saved
    ).

%% Put the application env back exactly: drop what the case added
%% (including everything load/0 wrote), set back what was there.
restore_app_env(Saved) ->
    lists:foreach(
        fun({K, _}) ->
            case lists:keymember(K, 1, Saved) of
                true -> ok;
                false -> application:unset_env(?APP, K)
            end
        end,
        application:get_all_env(?APP)
    ),
    lists:foreach(fun({K, V}) -> application:set_env(?APP, K, V) end, Saved).

free_port() ->
    {ok, L} = gen_tcp:listen(0, []),
    {ok, P} = inet:port(L),
    gen_tcp:close(L),
    P.
