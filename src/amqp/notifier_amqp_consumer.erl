%%%----------------------------------------------------------------------
%%% File    : notifier_amqp_consumer.erl
%%% Author  : Jaspreet
%%% Purpose : RabbitMQ consumer
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% RabbitMQ consumer.
%%%
%%% Opens its own channel on the shared connection, optionally declares
%%% the exchange (`AMQP_EXCHANGE', `AMQP_EXCHANGE_TYPE'), the durable
%%% queue (`AMQP_QUEUE') and one binding per `AMQP_ROUTING_KEYS' entry,
%%% sets the prefetch, and consumes.
%%%
%%% Every message body is one event JSON object (see
%%% {@link notifier_event}) or a JSON array of them. Per message:
%%% <ul>
%%%   <li>valid → handed to {@link notifier_dispatch:submit/1} (the
%%%       worker pools deliver asynchronously) and ACKed;</li>
%%%   <li>undecodable / invalid → REJECTED without requeue, so a
%%%       dead-letter exchange configured on the queue receives it
%%%       instead of it looping forever;</li>
%%%   <li>valid but no deliverable device → ACKed and logged.</li>
%%% </ul>
%%%
%%% If the connection or channel goes away the worker drops back to a
%%% disconnected state and re-subscribes once the connection returns.
%%% @end
-module(notifier_amqp_consumer).
-behaviour(gen_server).

-include("notifier.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-export([start_link/1, handle_body/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(RETRY_MS, 1000).
-define(REQUEUE_DELAY_MS, 5000).

-spec start_link(pos_integer()) -> gen_server:start_ret().
start_link(Id) ->
    gen_server:start_link(?MODULE, [Id], []).

%% @doc Process one message body; exported for tests.
-spec handle_body(binary()) -> ack | reject | {retry, token_store_unavailable}.
handle_body(Body) ->
    try jsx:decode(Body, [return_maps]) of
        Events when is_list(Events), Events =/= [] ->
            handle_batch(Events);
        Event ->
            handle_batch([Event])
    catch
        _:_ ->
            ?LOG_WARNING(#{what => amqp_invalid_json, bytes => byte_size(Body)}),
            reject
    end.

%% -------------------------------------------------------------------

init([Id]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #{id => Id, conn => undefined, channel => undefined, conn_ref => undefined}}.

handle_call(_Req, _From, S) -> {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(connect, #{id := Id, channel := undefined} = S) ->
    case notifier_amqp_conn:get_connection() of
        {ok, Conn} ->
            case subscribe(Conn) of
                {ok, Channel} ->
                    ?LOG_INFO(#{
                        what => amqp_consumer_started,
                        id => Id,
                        queue => notifier_config:get(amqp_queue)
                    }),
                    Ref = erlang:monitor(process, Conn),
                    {noreply, S#{conn := Conn, channel := Channel, conn_ref := Ref}};
                {error, Reason} ->
                    ?LOG_WARNING(#{what => amqp_subscribe_failed, id => Id, reason => Reason}),
                    retry(S)
            end;
        {error, not_connected} ->
            retry(S)
    end;
handle_info(#'basic.consume_ok'{}, S) ->
    {noreply, S};
handle_info(#'basic.cancel'{}, #{id := Id} = S) ->
    %% The broker cancelled us (queue deleted, node failover).
    ?LOG_WARNING(#{what => amqp_consumer_cancelled, id => Id}),
    retry(close_channel(S));
handle_info({#'basic.deliver'{delivery_tag = Tag}, #amqp_msg{payload = Body}}, #{channel := Ch} = S) ->
    case handle_body(Body) of
        ack ->
            amqp_channel:cast(Ch, #'basic.ack'{delivery_tag = Tag});
        reject ->
            amqp_channel:cast(Ch, #'basic.reject'{delivery_tag = Tag, requeue = false});
        {retry, Reason} ->
            ?LOG_WARNING(#{what => amqp_consumer_retry, reason => Reason}),
            _ = erlang:send_after(?REQUEUE_DELAY_MS, self(), {requeue, Ch, Tag}),
            ok
    end,
    {noreply, S};
handle_info({requeue, Ch, Tag}, #{channel := Ch} = S) ->
    amqp_channel:cast(Ch, #'basic.reject'{delivery_tag = Tag, requeue = true}),
    {noreply, S};
%% A different channel now: the broker already requeued the unacked message.
handle_info({requeue, _OldCh, _Tag}, S) ->
    {noreply, S};
handle_info({'DOWN', Ref, process, _, Reason}, #{conn_ref := Ref, id := Id} = S) ->
    ?LOG_WARNING(#{what => amqp_consumer_conn_down, id => Id, reason => Reason}),
    retry(close_channel(S));
handle_info({'EXIT', Ch, Reason}, #{channel := Ch, id := Id} = S) ->
    ?LOG_WARNING(#{what => amqp_channel_down, id => Id, reason => Reason}),
    retry(close_channel(S#{channel := undefined}));
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) ->
    _ = close_channel(S),
    ok.

%% -------------------------------------------------------------------

%% Two phases so a retry never duplicates: every event is parsed and its
%% targets resolved first; deliveries are enqueued only when none of them
%% needs a retry. If any lookup failed, nothing was enqueued and the whole
%% message can be redelivered safely.
handle_batch(Events) ->
    Plans = [plan_event(E) || E <- Events],
    case lists:keyfind(retry, 1, [P || P <- Plans, is_tuple(P)]) of
        {retry, _} = Retry ->
            Retry;
        false ->
            Results = [run_plan(P) || P <- Plans],
            case lists:member(reject, Results) andalso not lists:member(ack, Results) of
                true -> reject;
                false -> ack
            end
    end.

plan_event(Json) ->
    case notifier_event:parse(Json) of
        {ok, #{id := Id} = Event} ->
            case notifier_dispatch:resolve_targets(Event) of
                {ok, Targets} ->
                    {submit, Event, Targets};
                {error, token_store_unavailable} ->
                    %% Recipients unknown: never ack, or the event is lost.
                    {retry, token_store_unavailable};
                {error, Reason} ->
                    ?LOG_INFO(#{what => event_no_targets, event_id => Id, reason => Reason}),
                    ack
            end;
        {error, Msg} ->
            ?LOG_WARNING(#{what => amqp_invalid_event, reason => Msg}),
            reject
    end.

run_plan({submit, Event, Targets}) ->
    _ = notifier_dispatch:submit_resolved(Event, Targets),
    ack;
run_plan(Result) ->
    Result.

subscribe(Conn) ->
    try
        {ok, Ch} = amqp_connection:open_channel(Conn),
        link(Ch),
        Queue = notifier_config:get(amqp_queue),
        #'basic.qos_ok'{} = amqp_channel:call(Ch, #'basic.qos'{
            prefetch_count = notifier_config:get(amqp_prefetch)
        }),
        case notifier_config:get(amqp_declare) of
            true -> declare(Ch, Queue);
            false -> ok
        end,
        #'basic.consume_ok'{} = amqp_channel:subscribe(
            Ch, #'basic.consume'{queue = Queue, no_ack = false}, self()
        ),
        {ok, Ch}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

declare(Ch, Queue) ->
    Exchange = notifier_config:get(amqp_exchange),
    #'queue.declare_ok'{} = amqp_channel:call(Ch, #'queue.declare'{queue = Queue, durable = true}),
    case Exchange of
        <<>> ->
            %% Default exchange: messages are routed by queue name.
            ok;
        _ ->
            #'exchange.declare_ok'{} = amqp_channel:call(Ch, #'exchange.declare'{
                exchange = Exchange, type = notifier_config:get(amqp_exchange_type), durable = true
            }),
            lists:foreach(
                fun(Key) ->
                    #'queue.bind_ok'{} = amqp_channel:call(Ch, #'queue.bind'{
                        queue = Queue, exchange = Exchange, routing_key = Key
                    })
                end,
                notifier_config:get(amqp_routing_keys)
            )
    end.

close_channel(#{channel := Ch, conn_ref := Ref} = S) ->
    case Ref of
        undefined -> ok;
        _ -> erlang:demonitor(Ref, [flush])
    end,
    case Ch of
        undefined ->
            ok;
        _ ->
            unlink(Ch),
            try
                amqp_channel:close(Ch)
            catch
                _:_ -> ok
            end
    end,
    S#{channel := undefined, conn := undefined, conn_ref := undefined}.

retry(S) ->
    erlang:send_after(?RETRY_MS, self(), connect),
    {noreply, S}.
