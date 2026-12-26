%%%----------------------------------------------------------------------
%%% File    : notifier_health_handler.erl
%%% Author  : Jaspreet
%%% Purpose : GET /health — liveness plus a snapshot of each component
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc `GET /health' — liveness plus a snapshot of each component.
%%% Always 200 while the node is up (a missing provider is a
%%% configuration choice, not an outage); orchestrators that want a
%%% stricter readiness signal can inspect `components'.
-module(notifier_health_handler).
-behaviour(cowboy_handler).
-behaviour(trails_handler).

-export([init/2, trails/0]).

-ifdef(TEST).
-export([xmpp_status/0]).
-endif.

trails() ->
    Meta = #{
        get => #{
            tags => [<<"Health">>],
            description => <<"Liveness and component status">>,
            responses => #{<<"200">> => #{description => <<"Service is up">>}}
        }
    },
    [trails:trail("/health", ?MODULE, [], Meta)].

init(Req, State) ->
    Components = #{
        fcm => configured(notifier_fcm_oauth:configured()),
        apns_voip => configured(notifier_apns_auth:configured()),
        token_store =>
            case notifier_token_store:enabled() of
                true -> postgres;
                false -> disabled
            end,
        amqp => amqp_status(),
        xmpp => xmpp_status()
    },
    {ok, notifier_api:reply(200, #{status => ok, components => Components}, Req), State}.

configured(true) -> configured;
configured(false) -> not_configured.

amqp_status() ->
    case notifier_config:amqp_enabled() of
        false ->
            disabled;
        true ->
            case notifier_amqp_conn:connected() of
                true -> connected;
                false -> disconnected
            end
    end.

xmpp_status() ->
    case notifier_config:xmpp_enabled() of
        false ->
            disabled;
        true ->
            case notifier_xmpp_component:status() of
                %% No component process: the keeper is waiting to restart
                %% it, or has not yet seen it exit (`restarting'), or is
                %% itself gone (`down').
                down ->
                    case notifier_xmpp_keeper:status() of
                        down -> down;
                        _ -> restarting
                    end;
                Status ->
                    Status
            end
    end.
