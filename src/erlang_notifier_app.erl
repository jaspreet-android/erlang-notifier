%%%----------------------------------------------------------------------
%%% File    : erlang_notifier_app.erl
%%% Author  : Jaspreet
%%% Purpose : Application callback
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Application callback. Boot order matters:
%%% <ol>
%%%   <li>load configuration from the environment;</li>
%%%   <li>declare Prometheus metrics (the logger handler counts events
%%%       from here on);</li>
%%%   <li>start the delivery pools, so the first event has somewhere to go;</li>
%%%   <li>start the supervisor (DB pool, provider credential caches);</li>
%%%   <li>run migrations, if the token store is enabled;</li>
%%%   <li>start the AMQP consumers, only when `AMQP_ENABLED' is true, after
%%%       migrations, so no event queries a missing table;</li>
%%%   <li>start the XMPP push component, only when
%%%       `XMPP_COMPONENT_ENABLED' is true (its configuration is validated
%%%       first, before anything starts, so a bad one fails the boot);</li>
%%%   <li>start the HTTP listener (REST, health, metrics, Swagger), only
%%%       when `API_ENABLED' is true (the default).</li>
%%% </ol>
%%% The three ingresses are independent: each can be on or off in any
%%% combination, while the pools, the supervisor and the provider
%%% credential caches always start. `/health' and `/metrics' are served by
%%% the HTTP listener, so they are gone when `API_ENABLED' is false.
%%% @end
-module(erlang_notifier_app).
-behaviour(application).

-include("notifier.hrl").

-export([start/2, stop/1]).

-define(LISTENER, notifier_http_listener).

start(_Type, _Args) ->
    ok = notifier_config:load(),
    case {validate_http_config(), validate_amqp_config(), xmpp_config()} of
        {{error, _} = Err, _, _} -> Err;
        {_, {error, _} = Err, _} -> Err;
        {_, _, {error, _} = Err} -> Err;
        {ok, ok, {ok, Xmpp}} -> start_all(Xmpp)
    end.

validate_http_config() ->
    case notifier_config:api_enabled() of
        false ->
            ok;
        true ->
            case notifier_config:mongooseim_http_route() of
                {ok, _} ->
                    ok;
                {error, Reason} ->
                    ?LOG_ERROR(#{what => mongooseim_http_route_invalid, reason => Reason}),
                    {error, {invalid_mongooseim_http_route, Reason}}
            end
    end.

validate_amqp_config() ->
    case notifier_config:amqp_enabled() of
        false ->
            ok;
        true ->
            case notifier_config:mongooseim_amqp_config() of
                {ok, _} ->
                    ok;
                {error, Reason} ->
                    ?LOG_ERROR(#{what => mongooseim_amqp_config_invalid, reason => Reason}),
                    {error, {invalid_mongooseim_amqp_config, Reason}}
            end
    end.

%% Validated before anything starts: an enabled but misconfigured XMPP
%% component fails the boot with a clear reason.
xmpp_config() ->
    case notifier_config:xmpp_enabled() of
        false ->
            {ok, disabled};
        true ->
            case notifier_config:xmpp_component_config() of
                {ok, Cfg} ->
                    {ok, Cfg};
                {error, Errors} ->
                    ?LOG_ERROR(#{what => xmpp_config_invalid, errors => Errors}),
                    {error, {invalid_xmpp_config, Errors}}
            end
    end.

start_all(Xmpp) ->
    ok = notifier_metrics:setup(),
    ok = notifier_pool:start(),
    {ok, Sup} = erlang_notifier_sup:start_link(),
    case notifier_config:token_store_enabled() of
        true -> ok = notifier_migrate:run();
        false -> ?LOG_INFO(#{what => token_store_disabled})
    end,
    case notifier_config:amqp_enabled() of
        true -> {ok, _} = erlang_notifier_sup:start_amqp();
        false -> ?LOG_INFO(#{what => amqp_disabled})
    end,
    case Xmpp of
        disabled -> ?LOG_INFO(#{what => xmpp_disabled});
        _ -> {ok, _} = erlang_notifier_sup:start_xmpp(Xmpp)
    end,
    case notifier_config:api_enabled() of
        true -> ok = start_http();
        false -> ?LOG_INFO(#{what => api_disabled})
    end,
    {ok, Sup}.

stop(_State) ->
    _ = cowboy:stop_listener(?LISTENER),
    ok.

start_http() ->
    {ok, Vsn} = application:get_key(erlang_notifier, vsn),
    cowboy_swagger:set_global_spec(#{
        openapi => <<"3.0.0">>,
        info => #{
            title => <<"erlang-notifier">>,
            description =>
                <<"Push gateway: FCM notifications and APNs VoIP pushes from REST or RabbitMQ events">>,
            version => list_to_binary(Vsn),
            license => #{name => <<"Apache-2.0">>, url => <<"https://www.apache.org/licenses/LICENSE-2.0">>}
        },
        components => #{securitySchemes => #{bearerAuth => #{type => http, scheme => bearer}}},
        security => [#{bearerAuth => []}]
    }),
    Trails = trails:trails([
        notifier_notification_handler,
        notifier_token_handler,
        notifier_health_handler,
        notifier_metrics_handler,
        cowboy_swagger_handler
    ]),
    trails:store(Trails),
    Dispatch = trails:single_host_compile(Trails),
    Port = notifier_config:get(http_port),
    case cowboy:start_clear(?LISTENER, [{port, Port}], #{env => #{dispatch => Dispatch}}) of
        {ok, _} ->
            ?LOG_INFO(#{what => http_listening, port => Port}),
            ok;
        {error, {already_started, _}} ->
            cowboy:set_env(?LISTENER, dispatch, Dispatch);
        {error, Reason} ->
            ?LOG_ERROR(#{what => http_listen_failed, port => Port, reason => Reason}),
            {error, Reason}
    end.
