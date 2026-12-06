%%%----------------------------------------------------------------------
%%% File    : notifier_pool.erl
%%% Author  : Jaspreet
%%% Purpose : Manages one worker_pool per notification provider
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% One `worker_pool' per provider (`notifier_fcm_pool',
%%% `notifier_apns_pool') that performs deliveries off the caller's
%%% process.
%%%
%%% Why pools: an AMQP channel is sequential and an HTTP handler should
%%% answer `202' fast; a provider round-trip takes ~100 ms. Casting to a
%%% pool lets the caller move on while N workers do the slow HTTP calls
%%% in parallel. Separate pools mean an APNs outage cannot starve FCM
%%% deliveries and vice versa.
%%% @end
-module(notifier_pool).

-export([start/0, enqueue/2, pool_name/1]).

%% @doc Start both pools (idempotent).
-spec start() -> ok.
start() ->
    ok = start_pool(pool_name(fcm), notifier_config:get(fcm_pool_size)),
    ok = start_pool(pool_name(apns_voip), notifier_config:get(apns_pool_size)).

%% @doc Queue one delivery; returns immediately.
-spec enqueue(notifier_event:event(), notifier_event:target()) -> ok.
enqueue(Event, #{provider := Provider} = Target) ->
    wpool:cast(pool_name(Provider), {deliver, Event, Target}, available_worker).

-spec pool_name(notifier_event:provider()) -> atom().
pool_name(fcm) -> notifier_fcm_pool;
pool_name(apns_voip) -> notifier_apns_pool.

start_pool(Name, Size) ->
    case wpool:start_pool(Name, [{workers, Size}, {worker, {notifier_pool_worker, []}}]) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end.
