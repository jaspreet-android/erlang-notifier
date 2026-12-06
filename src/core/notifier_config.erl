%%%----------------------------------------------------------------------
%%% File    : notifier_config.erl
%%% Author  : Jaspreet
%%% Purpose : Runtime configuration
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Runtime configuration.
%%%
%%% Every setting comes from an OS environment variable (twelve-factor
%%% style) and is copied into the `erlang_notifier' application env by
%%% {@link load/0} at boot. Values already present in the application
%%% env (e.g. set from a `sys.config' or by a test) win over the
%%% defaults but NOT over an explicitly set environment variable.
%%%
%%% See `.env.example' for the documented list.
%%% @end
-module(notifier_config).

-include("notifier.hrl").

-compile({no_auto_import, [get/1]}).

-export([load/0, get/1, get/2]).
-export([token_store_enabled/0, amqp_enabled/0]).

%% {AppEnvKey, EnvVar, Type, Default}
-define(SETTINGS, [
    {http_port, "HTTP_PORT", int, 8080},
    {api_key, "API_KEY", bin, <<>>},
    {token_store, "TOKEN_STORE", atom, none},
    {tokens_per_user_limit, "TOKENS_PER_USER_LIMIT", int, 100},

    {pg_host, "POSTGRES_HOST", str, "localhost"},
    {pg_port, "POSTGRES_PORT", int, 5432},
    {pg_user, "POSTGRES_USER", str, "notifier"},
    {pg_password, "POSTGRES_PASSWORD", str, ""},
    {pg_database, "POSTGRES_DATABASE", str, "notifier"},
    {pg_pool_size, "POSTGRES_POOL_SIZE", int, 10},
    {pg_ssl, "POSTGRES_SSL", bool, false},

    {amqp_enabled, "AMQP_ENABLED", bool, false},
    {amqp_host, "AMQP_HOST", str, "localhost"},
    {amqp_port, "AMQP_PORT", int, 5672},
    {amqp_user, "AMQP_USER", bin, <<"guest">>},
    {amqp_password, "AMQP_PASSWORD", bin, <<"guest">>},
    {amqp_vhost, "AMQP_VHOST", bin, <<"/">>},
    {amqp_heartbeat, "AMQP_HEARTBEAT", int, 30},
    {amqp_consumers, "AMQP_CONSUMERS", int, 2},
    {amqp_prefetch, "AMQP_PREFETCH", int, 50},
    {amqp_queue, "AMQP_QUEUE", bin, <<"notifier.events">>},
    {amqp_exchange, "AMQP_EXCHANGE", bin, <<"notifier">>},
    {amqp_exchange_type, "AMQP_EXCHANGE_TYPE", bin, <<"topic">>},
    {amqp_routing_keys, "AMQP_ROUTING_KEYS", bin_list, [<<"#">>]},
    {amqp_declare, "AMQP_DECLARE", bool, true},

    {fcm_service_account_json, "FCM_SERVICE_ACCOUNT_JSON", str, ""},
    {fcm_project_id, "FCM_PROJECT_ID", bin, <<>>},
    {fcm_pool_size, "FCM_POOL_SIZE", int, 20},

    {apns_auth_key_p8, "APNS_AUTH_KEY_P8", str, ""},
    {apns_key_id, "APNS_KEY_ID", bin, <<>>},
    {apns_team_id, "APNS_TEAM_ID", bin, <<>>},
    {apns_topic, "APNS_TOPIC", bin, <<>>},
    {apns_use_sandbox, "APNS_USE_SANDBOX", bool, false},
    {apns_pool_size, "APNS_POOL_SIZE", int, 20}
]).

%% @doc Copy every setting from the OS environment into the app env.
-spec load() -> ok.
load() ->
    lists:foreach(
        fun({Key, Var, Type, Default}) ->
            Value =
                case os:getenv(Var) of
                    V when V =:= false; V =:= "" ->
                        application:get_env(?APP, Key, Default);
                    V ->
                        convert(Type, V, Var)
                end,
            application:set_env(?APP, Key, Value)
        end,
        ?SETTINGS
    ).

%% @doc Read a setting; crashes if it was never loaded nor defaulted.
-spec get(atom()) -> term().
get(Key) ->
    case application:get_env(?APP, Key) of
        {ok, V} -> V;
        undefined -> default_of(Key)
    end.

%% @doc Read a setting with an explicit fallback.
-spec get(atom(), term()) -> term().
get(Key, Default) ->
    application:get_env(?APP, Key, Default).

%% @doc True when device tokens are persisted in PostgreSQL.
-spec token_store_enabled() -> boolean().
token_store_enabled() ->
    get(token_store) =:= postgres.

%% @doc True when the RabbitMQ consumer should run.
-spec amqp_enabled() -> boolean().
amqp_enabled() ->
    get(amqp_enabled) =:= true.

%% -------------------------------------------------------------------

default_of(Key) ->
    case lists:keyfind(Key, 1, ?SETTINGS) of
        {Key, _, _, Default} -> Default;
        false -> error({unknown_setting, Key})
    end.

convert(str, V, _) ->
    V;
convert(bin, V, _) ->
    list_to_binary(V);
convert(int, V, Var) ->
    try
        list_to_integer(string:trim(V))
    catch
        error:badarg -> error({invalid_integer_env, Var, V})
    end;
convert(bool, V, _) ->
    lists:member(string:lowercase(string:trim(V)), ["true", "1", "yes", "on"]);
convert(atom, V, _) ->
    list_to_atom(string:lowercase(string:trim(V)));
convert(bin_list, V, _) ->
    [list_to_binary(string:trim(P)) || P <- string:split(V, ",", all), string:trim(P) =/= ""].
