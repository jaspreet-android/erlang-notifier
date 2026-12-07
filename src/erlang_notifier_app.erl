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
%%%   <li>start the AMQP consumers, if enabled — after migrations, so
%%%       no event queries a missing table;</li>
%%%   <li>start the HTTP listener.</li>
%%% </ol>
%%% @end
-module(erlang_notifier_app).
-behaviour(application).

-include("notifier.hrl").

-export([start/2, stop/1]).

-define(LISTENER, notifier_http_listener).

start(_Type, _Args) ->
    ok = notifier_config:load(),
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
    ok = start_http(),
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
        notifier_event_handler,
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
