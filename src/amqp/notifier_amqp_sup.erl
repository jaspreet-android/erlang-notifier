%%%----------------------------------------------------------------------
%%% File    : notifier_amqp_sup.erl
%%% Author  : Jaspreet
%%% Purpose : Supervises the shared AMQP connection and consumer workers
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc Supervises the shared AMQP connection and `AMQP_CONSUMERS'
%%% consumer workers. Both reconnect on their own with backoff, so a
%%% broker outage never escalates into supervisor restarts.
-module(notifier_amqp_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    N = notifier_config:get(amqp_consumers),
    Conn = #{id => notifier_amqp_conn, start => {notifier_amqp_conn, start_link, []}, shutdown => 10000},
    Consumers = [
        #{
            id => {notifier_amqp_consumer, I},
            start => {notifier_amqp_consumer, start_link, [I]},
            shutdown => 5000
        }
     || I <- lists:seq(1, N)
    ],
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60}, [Conn | Consumers]}}.
