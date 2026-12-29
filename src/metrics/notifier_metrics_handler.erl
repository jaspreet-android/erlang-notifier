%%%----------------------------------------------------------------------
%%% File    : notifier_metrics_handler.erl
%%% Author  : Jaspreet
%%% Purpose : Exposes GET /metrics in Prometheus text-exposition format
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Exposes `GET /metrics' in Prometheus text-exposition format.
%%%
%%% Thin `trails' wrapper around `prometheus_http_impl:reply/1' (the
%%% same rendering logic `prometheus_cowboy2_handler' uses) — a
%%% dedicated module rather than pulling in `prometheus_cowboy''s own
%%% handler because that one expects a raw `cowboy_router' route, not
%%% a `trails_handler', and this app's dispatch table is entirely
%%% `trails'-compiled (see `erlang_notifier_app:start/2').
%%%
%%% Always serves the `default' registry — this app doesn't use any
%%% other.
%%% @end
-module(notifier_metrics_handler).
-behaviour(cowboy_handler).
-behaviour(trails_handler).

-export([init/2, trails/0]).

%% @doc `trails' route for `/metrics'. Excluded from the OpenAPI
%% `tags' Swagger UI groups by feature (Health, Tokens, ...) since this
%% is operational, not part of the public API surface.
%% @end
-spec trails() -> trails:trails().
trails() ->
    Metrics = #{
        get => #{
            tags => [<<"Metrics">>],
            description => <<"Prometheus text-exposition format metrics">>,
            responses => #{
                <<"200">> => #{
                    description => <<"Prometheus metrics">>,
                    content => #{'text/plain' => #{schema => #{type => string}}}
                }
            }
        }
    },
    [trails:trail("/metrics", ?MODULE, [], Metrics)].

%% @doc Cowboy entry point — renders the `default' registry via
%% `prometheus_http_impl'.
%% @end
%% `path => true' (matching prometheus_cowboy2_handler's own `URI = true')
%% is a real, intentional divergence from prometheus_http_impl's published
%% spec (`path := string()') -- it means "render metrics, skip the
%% path-prefix/index-page logic", not a mistake. prometheus_cowboy2_handler
%% suppresses the same warning on its own handler function for the same
%% reason; do the same here rather than mis-widening the spec.
-dialyzer({nowarn_function, [init/2]}).
-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    GetHeader = fun(Name, Default) ->
        cowboy_req:header(iolist_to_binary(Name), Req, Default)
    end,
    {Code, RespHeaders, Body} = prometheus_http_impl:reply(#{
        path => true,
        headers => GetHeader,
        registry => default,
        standalone => false
    }),
    Headers = maps:from_list(prometheus_cowboy:to_cowboy_headers(RespHeaders)),
    Reply = cowboy_req:reply(Code, Headers, Body, Req),
    {ok, Reply, State}.
