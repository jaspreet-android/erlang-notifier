%%%----------------------------------------------------------------------
%%% File    : notifier_amqp_conn.erl
%%% Author  : Jaspreet
%%% Purpose : Owns the single AMQP connection shared by every consumer
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Owns the single AMQP connection shared by every consumer (one TCP
%%% connection, one channel per consumer — the standard topology).
%%%
%%% Connects asynchronously and retries with exponential backoff
%%% (1 s → 30 s) when the broker is unreachable or the connection drops,
%%% so the application boots — and keeps serving REST — while RabbitMQ
%%% is down. Consumers poll {@link get_connection/0} and monitor the
%%% returned connection pid.
%%% @end
-module(notifier_amqp_conn).
-behaviour(gen_server).

-include("notifier.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-export([start_link/0, get_connection/0, connected/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(MIN_BACKOFF_MS, 1000).
-define(MAX_BACKOFF_MS, 30000).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec get_connection() -> {ok, pid()} | {error, not_connected}.
get_connection() ->
    try
        gen_server:call(?MODULE, get_connection, 5000)
    catch
        exit:_ -> {error, not_connected}
    end.

-spec connected() -> boolean().
connected() ->
    element(1, get_connection()) =:= ok.

init([]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #{conn => undefined, backoff => ?MIN_BACKOFF_MS}}.

handle_call(get_connection, _From, #{conn := undefined} = S) -> {reply, {error, not_connected}, S};
handle_call(get_connection, _From, #{conn := C} = S) -> {reply, {ok, C}, S};
handle_call(_Req, _From, S) -> {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(connect, #{conn := undefined, backoff := Backoff} = S) ->
    case amqp_connection:start(params()) of
        {ok, Conn} ->
            link(Conn),
            ?LOG_INFO(#{what => amqp_connected, host => notifier_config:get(amqp_host)}),
            {noreply, S#{conn := Conn, backoff := ?MIN_BACKOFF_MS}};
        {error, Reason} ->
            ?LOG_WARNING(#{what => amqp_connect_failed, reason => Reason, retry_in_ms => Backoff}),
            erlang:send_after(Backoff, self(), connect),
            {noreply, S#{backoff := min(Backoff * 2, ?MAX_BACKOFF_MS)}}
    end;
handle_info({'EXIT', Conn, Reason}, #{conn := Conn} = S) ->
    ?LOG_WARNING(#{what => amqp_connection_lost, reason => Reason}),
    erlang:send_after(?MIN_BACKOFF_MS, self(), connect),
    {noreply, S#{conn := undefined}};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{conn := Conn}) when is_pid(Conn) ->
    try
        amqp_connection:close(Conn)
    catch
        _:_ -> ok
    end,
    ok;
terminate(_Reason, _S) ->
    ok.

params() ->
    #amqp_params_network{
        host = notifier_config:get(amqp_host),
        port = notifier_config:get(amqp_port),
        username = notifier_config:get(amqp_user),
        password = notifier_config:get(amqp_password),
        virtual_host = notifier_config:get(amqp_vhost),
        heartbeat = notifier_config:get(amqp_heartbeat),
        connection_timeout = 10000
    }.
