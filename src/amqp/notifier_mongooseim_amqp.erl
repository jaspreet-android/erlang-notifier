%%%----------------------------------------------------------------------
%%% File    : notifier_mongooseim_amqp.erl
%%% Purpose : MongooseIM 6.6.0 mod_event_pusher_rabbit AMQP consumer
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Native MongooseIM 6.6.0 `mod_event_pusher_rabbit' AMQP consumer.
%%%
%%% Reuses the shared {@link notifier_amqp_conn} connection, opens its
%%% own channel, declares the configured durable queue
%%% (`MONGOOSEIM_AMQP_QUEUE'), declares the configured topic exchanges
%%% (`chat_msg', `groupchat_msg') and binds the configured routing keys
%%% (`#.chat_msg_recv', `#.groupchat_msg_recv' by default).
%%%
%%% Started by {@link notifier_amqp_sup} only when `AMQP_ENABLED=true'
%%% and `MONGOOSEIM_AMQP_QUEUE' is non-empty.
%%%
%%% Failure handling:
%%% <ul>
%%%   <li>A failure of the delivery path itself (`notifier_dispatch:submit/1'
%%%       raising, e.g. the token store is down) is retried: the message is
%%%       requeued after a delay (no tight redelivery loop). Every other
%%%       failure (bad JSON, bad event) is a permanent `reject'.</li>
%%%   <li>Each subscription has its own consumer tag. Acks and delayed
%%%       requeues carry it, so one that belongs to an earlier channel (the
%%%       connection was lost and re-established meanwhile) is dropped
%%%       instead of being applied to a delivery tag of the new channel.</li>
%%%   <li>A channel that was opened but could not be set up (qos, declare,
%%%       consume failed) is closed and unlinked before the retry.</li>
%%% </ul>
%%%
%%% Privacy: with `MONGOOSEIM_AMQP_INCLUDE_SUMMARY=false' (the default) no
%%% chat content or JID reaches FCM: the notification is generic and the
%%% `data' map is empty.
%%% @end
-module(notifier_mongooseim_amqp).
-behaviour(gen_server).

-include("notifier.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-export([start_link/1, handle_message/2, handle_message/3, bare_jid/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(RETRY_MS, 1000).
-define(REQUEUE_DELAY_MS, 1000).
-define(GENERIC_TITLE, <<"New message">>).
-define(GENERIC_BODY, <<"You have a new message">>).

-type result() :: ack | reject | {retry, atom()}.

-spec start_link(map()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [Cfg], []).

%% @doc Process one message with the default (privacy-preserving) options; exported for tests.
-spec handle_message(binary(), binary()) -> result().
handle_message(RoutingKey, Body) ->
    handle_message(RoutingKey, Body, #{include_summary => false}).

%% @doc Process one MongooseIM RabbitMQ message body and routing key.
%% `ack' and `reject' are final; `{retry, Reason}' asks for a delayed requeue.
-spec handle_message(binary(), binary(), #{include_summary := boolean()}) -> result().
handle_message(RoutingKey, Body, Opts) ->
    case decode(Body) of
        {ok, Json} ->
            try
                process_payload(RoutingKey, Json, Opts)
            catch
                Class:Reason ->
                    ?LOG_ERROR(#{
                        what => mongooseim_amqp_handler_crashed,
                        class => Class,
                        reason => reason_tag(Reason)
                    }),
                    reject
            end;
        error ->
            reject
    end.

decode(Body) ->
    try jsx:decode(Body, [return_maps]) of
        Json when is_map(Json) ->
            {ok, Json};
        _ ->
            ?LOG_WARNING(#{what => mongooseim_amqp_invalid_payload, bytes => byte_size(Body)}),
            error
    catch
        _:_ ->
            ?LOG_WARNING(#{what => mongooseim_amqp_invalid_json, bytes => byte_size(Body)}),
            error
    end.

%% @doc Normalize a JID binary to lowercase bare `user@domain'.
-spec bare_jid(binary()) -> {ok, binary()} | error.
bare_jid(Jid) when is_binary(Jid) ->
    Bare =
        case binary:split(Jid, <<"/">>) of
            [B | _] -> B;
            _ -> Jid
        end,
    Lower = string:lowercase(string:trim(Bare)),
    case binary:split(Lower, <<"@">>) of
        [User, Domain] when User =/= <<>>, Domain =/= <<>> ->
            {ok, <<User/binary, "@", Domain/binary>>};
        _ ->
            error
    end;
bare_jid(_) ->
    error.

%% -------------------------------------------------------------------
%% gen_server callbacks
%% -------------------------------------------------------------------

init([Cfg]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #{
        cfg => Cfg,
        ops => ops(Cfg),
        conn => undefined,
        channel => undefined,
        conn_ref => undefined,
        ctag => undefined
    }}.

handle_call(_Req, _From, S) -> {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(connect, #{cfg := Cfg, ops := Ops, channel := undefined} = S) ->
    case (maps:get(get_connection, Ops))() of
        {ok, Conn} ->
            case subscribe(Conn, Cfg, Ops) of
                {ok, Channel, CTag} ->
                    ?LOG_INFO(#{
                        what => mongooseim_amqp_consumer_started,
                        queue => maps:get(queue, Cfg)
                    }),
                    Ref = erlang:monitor(process, Conn),
                    {noreply, S#{conn := Conn, channel := Channel, conn_ref := Ref, ctag := CTag}};
                {error, Reason} ->
                    ?LOG_WARNING(#{what => mongooseim_amqp_subscribe_failed, reason => Reason}),
                    retry(S)
            end;
        {error, not_connected} ->
            retry(S)
    end;
handle_info(#'basic.consume_ok'{}, S) ->
    {noreply, S};
handle_info(#'basic.cancel'{}, S) ->
    ?LOG_WARNING(#{what => mongooseim_amqp_consumer_cancelled}),
    retry(close_channel(S));
handle_info(
    {#'basic.deliver'{consumer_tag = CTag, delivery_tag = Tag, routing_key = RoutingKey}, #amqp_msg{
        payload = Body
    }},
    #{channel := Ch, ctag := CTag, cfg := Cfg, ops := #{cast := Cast}} = S
) when Ch =/= undefined ->
    Opts = #{include_summary => maps:get(include_summary, Cfg, false) =:= true},
    case handle_message(RoutingKey, Body, Opts) of
        ack ->
            Cast(Ch, #'basic.ack'{delivery_tag = Tag});
        reject ->
            Cast(Ch, #'basic.reject'{delivery_tag = Tag, requeue = false});
        {retry, Reason} ->
            %% Hold the message unacked for a while, then requeue it. The
            %% timer carries the consumer tag of this subscription: if the
            %% channel is gone by then, the tag means nothing any more.
            ?LOG_WARNING(#{what => mongooseim_amqp_retry_scheduled, reason => Reason}),
            erlang:send_after(requeue_delay(Cfg), self(), {requeue, CTag, Tag})
    end,
    {noreply, S};
handle_info({#'basic.deliver'{}, #amqp_msg{}}, S) ->
    %% A delivery of a channel that is no longer ours (or no channel at all):
    %% never ack it on another channel. The broker redelivers it, since it
    %% was never acknowledged.
    ?LOG_INFO(#{what => mongooseim_amqp_stale_delivery_dropped}),
    {noreply, S};
handle_info({requeue, CTag, Tag}, #{channel := Ch, ctag := CTag, ops := #{cast := Cast}} = S) when
    Ch =/= undefined
->
    Cast(Ch, #'basic.reject'{delivery_tag = Tag, requeue = true}),
    {noreply, S};
handle_info({requeue, _CTag, _Tag}, S) ->
    ?LOG_INFO(#{what => mongooseim_amqp_stale_requeue_dropped}),
    {noreply, S};
handle_info({'DOWN', Ref, process, _, Reason}, #{conn_ref := Ref} = S) ->
    ?LOG_WARNING(#{what => mongooseim_amqp_conn_down, reason => reason_tag(Reason)}),
    retry(close_channel(S));
handle_info({'EXIT', Ch, Reason}, #{channel := Ch} = S) ->
    ?LOG_WARNING(#{what => mongooseim_amqp_channel_down, reason => reason_tag(Reason)}),
    retry(close_channel(S));
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) ->
    _ = close_channel(S),
    ok.

%% -------------------------------------------------------------------
%% Internal payload processing
%% -------------------------------------------------------------------

process_payload(_RoutingKey, #{<<"user_id">> := _, <<"present">> := _}, _Opts) ->
    %% Presence events are explicitly ignored for push notifications.
    ack;
process_payload(
    RoutingKey, #{<<"to_user_id">> := RawTo, <<"from_user_id">> := RawFrom, <<"message">> := Msg}, Opts
) when
    is_binary(RawTo), is_binary(RawFrom), is_binary(Msg)
->
    case is_sent_routing_key(RoutingKey) of
        true ->
            %% Avoid duplicate processing of sender-side events.
            ack;
        false ->
            dispatch_chat(RawFrom, RawTo, Msg, Opts)
    end;
process_payload(_RoutingKey, _Other, _Opts) ->
    ?LOG_WARNING(#{what => mongooseim_amqp_unsupported_event}),
    reject.

dispatch_chat(_RawFrom, _RawTo, <<>>, _Opts) ->
    %% Empty message body (e.g. chat state / marker) does not trigger a visible push.
    ack;
dispatch_chat(RawFrom, RawTo, Msg, Opts) ->
    case {bare_jid(RawFrom), bare_jid(RawTo)} of
        {{ok, From}, {ok, To}} when From =:= To ->
            %% Do not notify sender for their own message.
            ack;
        {{ok, From}, {ok, To}} ->
            EventMap = #{
                <<"type">> => <<"notification">>,
                <<"user_id">> => To,
                <<"providers">> => [<<"fcm">>],
                <<"notification">> => notification(From, Msg, Opts),
                <<"data">> => data(From, To, Opts)
            },
            case notifier_event:parse(EventMap) of
                {ok, Event} ->
                    submit(Event);
                {error, Reason} ->
                    ?LOG_WARNING(#{what => mongooseim_amqp_event_invalid, reason => Reason}),
                    reject
            end;
        _ ->
            ?LOG_WARNING(#{what => mongooseim_amqp_invalid_jid}),
            reject
    end.

%% Everything that reaches FCM comes from these two functions (notification
%% title/body and the `data' map; the provider adds only the event id and
%% type). Without the summary opt-in neither carries chat content or JIDs.
notification(From, Msg, #{include_summary := true}) ->
    #{<<"title">> => From, <<"body">> => Msg};
notification(_From, _Msg, _Opts) ->
    #{<<"title">> => ?GENERIC_TITLE, <<"body">> => ?GENERIC_BODY}.

data(From, To, #{include_summary := true}) ->
    #{<<"from_user_id">> => From, <<"to_user_id">> => To};
data(_From, _To, _Opts) ->
    #{}.

%% Only a failure of the delivery path is retried; it says nothing about
%% the message itself. Logged with the error class and a reason tag only:
%% a raw reason could carry user ids from the event.
submit(Event) ->
    try notifier_dispatch:submit(Event) of
        {ok, _} ->
            ack;
        {error, no_targets} ->
            ack;
        {error, token_store_unavailable} ->
            {retry, token_store_unavailable};
        {error, token_store_disabled} ->
            ?LOG_ERROR(#{what => mongooseim_amqp_token_store_disabled}),
            reject
    catch
        Class:Reason ->
            ?LOG_ERROR(#{what => mongooseim_amqp_submit_failed, class => Class, reason => reason_tag(Reason)}),
            {retry, submit_failed}
    end.

is_sent_routing_key(RoutingKey) when is_binary(RoutingKey) ->
    Size = byte_size(RoutingKey),
    Size >= 5 andalso binary:part(RoutingKey, Size - 5, 5) =:= <<"_sent">>;
is_sent_routing_key(_) ->
    false.

reason_tag(R) when is_atom(R) -> R;
reason_tag(R) when is_tuple(R), tuple_size(R) > 0, is_atom(element(1, R)) -> element(1, R);
reason_tag(_) -> other.

requeue_delay(Cfg) -> maps:get(requeue_delay_ms, Cfg, ?REQUEUE_DELAY_MS).

%% -------------------------------------------------------------------
%% AMQP setup & channel lifecycle
%% -------------------------------------------------------------------

%% The AMQP client calls, replaceable through `ops' in the consumer config
%% (tests drive the lifecycle without a broker).
ops(Cfg) ->
    maps:merge(
        #{
            get_connection => fun notifier_amqp_conn:get_connection/0,
            open_channel => fun amqp_connection:open_channel/1,
            call => fun amqp_channel:call/2,
            subscribe => fun amqp_channel:subscribe/3,
            cast => fun amqp_channel:cast/2,
            close => fun amqp_channel:close/1
        },
        maps:get(ops, Cfg, #{})
    ).

subscribe(Conn, #{queue := Queue} = Cfg, Ops) ->
    case open_channel(Conn, Ops) of
        {ok, Ch} ->
            link(Ch),
            CTag = new_consumer_tag(),
            Call = maps:get(call, Ops),
            try
                #'basic.qos_ok'{} = Call(Ch, #'basic.qos'{prefetch_count = notifier_config:get(amqp_prefetch)}),
                case notifier_config:get(amqp_declare) of
                    true -> declare(Ch, Cfg, Call);
                    false -> ok
                end,
                #'basic.consume_ok'{} = (maps:get(subscribe, Ops))(
                    Ch, #'basic.consume'{queue = Queue, consumer_tag = CTag, no_ack = false}, self()
                ),
                {ok, Ch, CTag}
            catch
                Class:Reason ->
                    %% The channel is ours and linked: without this it would
                    %% stay open (and linked) on every failed attempt.
                    discard_channel(Ch, Ops),
                    {error, {Class, reason_tag(Reason)}}
            end;
        {error, _} = Err ->
            Err
    end.

open_channel(Conn, Ops) ->
    try (maps:get(open_channel, Ops))(Conn) of
        {ok, Ch} when is_pid(Ch) -> {ok, Ch};
        Other -> {error, {open_channel, reason_tag(Other)}}
    catch
        Class:Reason -> {error, {Class, reason_tag(Reason)}}
    end.

new_consumer_tag() ->
    iolist_to_binary(["notifier-mongooseim-", integer_to_list(erlang:unique_integer([positive]))]).

declare(Ch, #{queue := Queue, exchanges := Exchanges, exchange_type := ExType, routing_keys := Keys}, Call) ->
    #'queue.declare_ok'{} = Call(Ch, #'queue.declare'{queue = Queue, durable = true}),
    lists:foreach(
        fun(Exchange) ->
            #'exchange.declare_ok'{} = Call(Ch, #'exchange.declare'{
                exchange = Exchange, type = ExType, durable = false
            }),
            lists:foreach(
                fun(Key) ->
                    #'queue.bind_ok'{} = Call(Ch, #'queue.bind'{
                        queue = Queue, exchange = Exchange, routing_key = Key
                    })
                end,
                Keys
            )
        end,
        Exchanges
    ).

%% Close and unlink a channel; flush its EXIT message when it died first.
discard_channel(Ch, Ops) ->
    unlink(Ch),
    receive
        {'EXIT', Ch, _} -> ok
    after 0 -> ok
    end,
    try
        (maps:get(close, Ops))(Ch)
    catch
        _:_ -> ok
    end,
    ok.

close_channel(#{channel := Ch, conn_ref := Ref, ops := Ops} = S) ->
    case Ref of
        undefined -> ok;
        _ -> erlang:demonitor(Ref, [flush])
    end,
    case Ch of
        undefined -> ok;
        _ -> discard_channel(Ch, Ops)
    end,
    S#{channel := undefined, conn := undefined, conn_ref := undefined, ctag := undefined}.

retry(S) ->
    erlang:send_after(?RETRY_MS, self(), connect),
    {noreply, S}.
