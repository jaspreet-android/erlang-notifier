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
-export([
    token_store_enabled/0,
    api_enabled/0,
    amqp_enabled/0,
    xmpp_enabled/0,
    xmpp_component_config/0,
    mongooseim_http_route/0,
    notification_http_routes/0,
    mongooseim_amqp_config/0
]).

%% {AppEnvKey, EnvVar, Type, Default}
-define(SETTINGS, [
    {api_enabled, "API_ENABLED", bool, true},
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
    {apns_pool_size, "APNS_POOL_SIZE", int, 20},

    {xmpp_component_enabled, "XMPP_COMPONENT_ENABLED", bool, false},
    {xmpp_component_host, "XMPP_COMPONENT_HOST", str, "localhost"},
    {xmpp_component_port, "XMPP_COMPONENT_PORT", int, 5275},
    {xmpp_component_domain, "XMPP_COMPONENT_DOMAIN", bin, <<>>},
    {xmpp_component_secret, "XMPP_COMPONENT_SECRET", bin, <<>>},
    {xmpp_component_allowed_from, "XMPP_COMPONENT_ALLOWED_FROM", bin_list, []},
    {xmpp_component_max_inflight, "XMPP_COMPONENT_MAX_INFLIGHT", int, 100},
    {xmpp_component_delivery_timeout_ms, "XMPP_COMPONENT_DELIVERY_TIMEOUT_MS", int, 20000},
    {xmpp_component_max_stanza_bytes, "XMPP_COMPONENT_MAX_STANZA_BYTES", int, 65536},
    {xmpp_component_reconnect_min_ms, "XMPP_COMPONENT_RECONNECT_MIN_MS", int, 1000},
    {xmpp_component_reconnect_max_ms, "XMPP_COMPONENT_RECONNECT_MAX_MS", int, 60000},
    {xmpp_component_include_summary, "XMPP_COMPONENT_INCLUDE_SUMMARY", bool, false},

    {mongooseim_http_route, "MONGOOSEIM_HTTP_ROUTE", str, "/v3/notification/:device_id"},
    {mongooseim_amqp_queue, "MONGOOSEIM_AMQP_QUEUE", bin, <<>>},
    {mongooseim_amqp_exchanges, "MONGOOSEIM_AMQP_EXCHANGES", bin_list, [
        <<"chat_msg">>, <<"groupchat_msg">>
    ]},
    {mongooseim_amqp_exchange_type, "MONGOOSEIM_AMQP_EXCHANGE_TYPE", bin, <<"topic">>},
    {mongooseim_amqp_routing_keys, "MONGOOSEIM_AMQP_ROUTING_KEYS", bin_list, [
        <<"#.chat_msg_recv">>, <<"#.groupchat_msg_recv">>
    ]},
    {mongooseim_amqp_include_summary, "MONGOOSEIM_AMQP_INCLUDE_SUMMARY", bool, false}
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

%% @doc True when the HTTP API listener should run (default true).
-spec api_enabled() -> boolean().
api_enabled() ->
    get(api_enabled) =:= true.

%% @doc True when the RabbitMQ consumer should run.
-spec amqp_enabled() -> boolean().
amqp_enabled() ->
    get(amqp_enabled) =:= true.

%% @doc True when the XMPP push component (XEP-0114) should run.
-spec xmpp_enabled() -> boolean().
xmpp_enabled() ->
    get(xmpp_component_enabled) =:= true.

%% @doc The validated XMPP component settings, or every problem found.
-spec xmpp_component_config() -> {ok, map()} | {error, [atom()]}.
xmpp_component_config() ->
    Cfg = #{
        host => get(xmpp_component_host),
        port => get(xmpp_component_port),
        domain => string:lowercase(get(xmpp_component_domain)),
        secret => get(xmpp_component_secret),
        allowed_from => [string:lowercase(D) || D <- get(xmpp_component_allowed_from)],
        max_inflight => get(xmpp_component_max_inflight),
        delivery_timeout_ms => get(xmpp_component_delivery_timeout_ms),
        max_stanza_bytes => get(xmpp_component_max_stanza_bytes),
        reconnect_min_ms => get(xmpp_component_reconnect_min_ms),
        reconnect_max_ms => get(xmpp_component_reconnect_max_ms),
        include_summary => get(xmpp_component_include_summary)
    },
    #{host := Host, domain := Domain, secret := Secret, allowed_from := Allowed} = Cfg,
    Int = fun(K, Min, Max) ->
        V = maps:get(K, Cfg),
        is_integer(V) andalso V >= Min andalso V =< Max
    end,
    Checks = [
        {is_list(Host) andalso Host =/= "", xmpp_component_host_missing},
        {Int(port, 1, 65535), xmpp_component_port_invalid},
        {bare_domain(Domain), xmpp_component_domain_invalid},
        {is_binary(Secret) andalso Secret =/= <<>>, xmpp_component_secret_missing},
        {Allowed =/= [] andalso lists:all(fun bare_domain/1, Allowed), xmpp_component_allowed_from_invalid},
        {Int(max_inflight, 1, 10000), xmpp_component_max_inflight_invalid},
        {Int(delivery_timeout_ms, 1000, 120000), xmpp_component_delivery_timeout_ms_invalid},
        {Int(max_stanza_bytes, 1024, 1048576), xmpp_component_max_stanza_bytes_invalid},
        {Int(reconnect_min_ms, 100, 3600000), xmpp_component_reconnect_min_ms_invalid},
        {
            Int(reconnect_max_ms, maps:get(reconnect_min_ms, Cfg), 3600000),
            xmpp_component_reconnect_max_ms_invalid
        }
    ],
    case [Err || {false, Err} <- Checks] of
        %% Wrapped: the config is passed through supervisor child specs,
        %% which supervisor reports print.
        [] -> {ok, Cfg#{secret := notifier_xmpp_redact:wrap(Secret)}};
        Errors -> {error, Errors}
    end.

%% @doc Validated MongooseIM HTTP push route pattern.
-spec mongooseim_http_route() -> {ok, string()} | {error, atom()}.
mongooseim_http_route() ->
    case notification_http_routes() of
        {ok, _CollectionRoute, DeviceRoute} -> {ok, DeviceRoute};
        {error, _} = Err -> Err
    end.

%% @doc Validated `{CollectionRoute, DeviceRoute}' pair derived from `MONGOOSEIM_HTTP_ROUTE'.
-spec notification_http_routes() -> {ok, string(), string()} | {error, atom()}.
notification_http_routes() ->
    case get(mongooseim_http_route) of
        Raw when is_list(Raw) ->
            validate_notification_route(string:trim(Raw));
        _ ->
            {error, mongooseim_http_route_invalid}
    end.

validate_notification_route([$/ | _] = Route) ->
    Reserved = ["/", "/v1/events", "/v1/tokens", "/health", "/metrics", "/api-docs", "/api-docs/[...]"],
    ReservedPrefixes = ["/v1/events/", "/v1/tokens/", "/health/", "/metrics/", "/api-docs/"],
    ReservedConcrete = ["/v1/events", "/v1/tokens", "/health", "/metrics", "/api-docs"],
    Suffix = "/:device_id",
    HasBadChars =
        lists:any(
            fun(C) ->
                C < 32 orelse C =:= 127 orelse C =:= $\s orelse C =:= $? orelse C =:= $# orelse
                    C =:= $\\ orelse C =:= $* orelse C =:= $[ orelse C =:= $] orelse C =:= ${ orelse
                    C =:= $}
            end,
            Route
        ),
    HasBinding = string:find(Route, ":device_id") =/= nomatch,
    EndsWithBinding =
        length(Route) > length(Suffix) andalso
            lists:suffix(Suffix, Route),
    Prefix =
        case EndsWithBinding of
            true -> lists:sublist(Route, length(Route) - length(Suffix));
            false -> ""
        end,
    ValidPrefix =
        case Prefix of
            [$/ | Rest] when Rest =/= "" ->
                Segments = string:split(Rest, "/", all),
                lists:all(
                    fun(Seg) ->
                        Seg =/= "" andalso Seg =/= "." andalso Seg =/= ".." andalso
                            string:find(Seg, ":") =:= nomatch
                    end,
                    Segments
                );
            _ ->
                false
        end,
    MatchesReservedPrefix =
        fun(Path) ->
            lists:any(fun(P) -> lists:prefix(P, Path) end, ReservedPrefixes)
        end,
    %% `:device_id' matches any single segment, so `<Prefix>/:device_id' also
    %% matches every concrete reserved route one level below Prefix
    %% (`/v1/:device_id' would match `/v1/tokens' and `/v1/events').
    ReservedParents = lists:usort([reserved_parent(R) || R <- ReservedConcrete]),
    Conflicts =
        lists:member(Route, Reserved) orelse
            MatchesReservedPrefix(Route) orelse
            (EndsWithBinding andalso
                (lists:member(Prefix, Reserved) orelse
                    MatchesReservedPrefix(Prefix) orelse
                    lists:member(Prefix, ReservedParents))),
    if
        HasBadChars -> {error, mongooseim_http_route_invalid};
        not HasBinding -> {error, mongooseim_http_route_missing_device_id};
        not EndsWithBinding; not ValidPrefix -> {error, mongooseim_http_route_invalid};
        Conflicts -> {error, mongooseim_http_route_conflict};
        true -> {ok, Prefix, Route}
    end;
validate_notification_route(_) ->
    {error, mongooseim_http_route_invalid}.

%% Parent path of a concrete reserved route ("/v1/tokens" -> "/v1", "/health" -> "").
reserved_parent(Path) ->
    Segs = string:split(tl(Path), "/", all),
    case lists:droplast(Segs) of
        [] -> "";
        Parent -> lists:flatten(["/" | lists:join("/", Parent)])
    end.

%% @doc Validated MongooseIM AMQP consumer settings, or `disabled' when no queue is set.
%% MongooseIM events carry user ids only, so a queue needs `TOKEN_STORE=postgres':
%% otherwise every event would be rejected, so this is an error instead.
%% A blank queue never needs a token store.
-spec mongooseim_amqp_config() -> {ok, disabled | map()} | {error, atom()}.
mongooseim_amqp_config() ->
    case string:trim(get(mongooseim_amqp_queue)) of
        <<>> ->
            {ok, disabled};
        Queue ->
            MainQueue = get(amqp_queue),
            ExType = string:trim(get(mongooseim_amqp_exchange_type)),
            TokenStore = token_store_enabled(),
            if
                Queue =:= MainQueue ->
                    {error, mongooseim_amqp_queue_conflict};
                ExType =:= <<>> ->
                    {error, mongooseim_amqp_exchange_type_invalid};
                not TokenStore ->
                    {error, mongooseim_amqp_requires_token_store};
                true ->
                    {ok, #{
                        queue => Queue,
                        exchanges => get(mongooseim_amqp_exchanges),
                        exchange_type => ExType,
                        routing_keys => get(mongooseim_amqp_routing_keys),
                        include_summary => get(mongooseim_amqp_include_summary) =:= true
                    }}
            end
    end.

%% -------------------------------------------------------------------

bare_domain(D) ->
    is_binary(D) andalso D =/= <<>> andalso byte_size(D) =< 1023 andalso
        binary:match(D, [<<"@">>, <<"/">>, <<" ">>, <<"*">>]) =:= nomatch.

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
