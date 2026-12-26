%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_push.erl
%%% Purpose : XEP-0357 publish handling (pure: no I/O, no processes)
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Turns stanzas received by the XEP-0114 component into decisions:
%%% drop it, answer it at once, or publish (deliver a push).
%%%
%%% Metadata contract (the client puts these in the `publish-options'
%%% form of its XEP-0357 `<enable/>'; the XMPP server copies them into
%%% every publish):
%%% <ul>
%%%   <li>`token' (required) - the FCM registration token.</li>
%%%   <li>`provider' (optional, default `fcm') - only `fcm' is supported;
%%%       anything else (including `apns_voip') is answered
%%%       `feature-not-implemented'.</li>
%%%   <li>`platform' (optional, default `unknown') - `android' | `ios' |
%%%       `web' | `unknown'.</li>
%%% </ul>
%%% Other fields (e.g. `secret') are ignored: this component does not
%%% implement XEP-0357 publish-options credential checks; it relies on
%%% the exact sender-domain allow-list instead.
%%%
%%% Each publish becomes a `data' event (high priority) for exactly one
%%% `fcm' target, built through {@link notifier_event:parse/1}.
%%%
%%% Reply mapping (ejabberd's mod_push disables the push session on any
%%% error whose type is not `wait'):
%%% <ul>
%%%   <li>delivered - IQ result;</li>
%%%   <li>token dead (`{dead, _, _}') - `cancel' / `item-not-found';</li>
%%%   <li>temporary provider failure - `wait' / `internal-server-error';</li>
%%%   <li>delivery timeout - `wait' / `remote-server-timeout' (a result for
%%%       a connection that has since dropped is discarded, not sent);</li>
%%%   <li>too many deliveries in flight - `wait' / `resource-constraint';</li>
%%%   <li>malformed publish - `modify' / `bad-request';</li>
%%%   <li>sender domain not allowed - `auth' / `forbidden'.</li>
%%% </ul>
%%% @end
-module(notifier_xmpp_push).

-export([handle/2, build_event/2, outcome_reply/2, error_reply/3, iq_error/4]).
-export_type([job/0, decision/0, cfg/0]).

-define(NS_COMPONENT, <<"jabber:component:accept">>).
-define(NS_PUBSUB, <<"http://jabber.org/protocol/pubsub">>).
-define(NS_PUSH, <<"urn:xmpp:push:0">>).
-define(NS_XDATA, <<"jabber:x:data">>).
-define(NS_DISCO_INFO, <<"http://jabber.org/protocol/disco#info">>).
-define(NS_STANZAS, <<"urn:ietf:params:xml:ns:xmpp-stanzas">>).
-define(FT_PUBLISH_OPTIONS, <<"http://jabber.org/protocol/pubsub#publish-options">>).
-define(FT_SUMMARY, <<"urn:xmpp:push:summary">>).

-define(MAX_ID, 256).
-define(MAX_NODE, 1024).
-define(MAX_TOKEN, 4096).
-define(MAX_SENDER, 256).
-define(MAX_BODY, 512).
-define(PLATFORMS, [<<"android">>, <<"ios">>, <<"web">>, <<"unknown">>]).

-type cfg() :: #{
    domain := binary(),
    allowed_from := [binary()],
    include_summary := boolean()
}.
-type iq() :: #{id := binary(), from := binary(), to := binary()}.
-type job() :: #{
    iq := iq(),
    node := binary(),
    token := binary(),
    platform := binary(),
    summary := #{binary() => binary()}
}.
-type decision() ::
    {drop, atom()}
    | {reply, notifier_xmpp_xml:build(), atom()}
    | {publish, job()}.

%% @doc Decide what to do with one stanza.
-spec handle(notifier_xmpp_xml:xmlel(), cfg()) -> decision().
handle(#{name := <<"iq">>, ns := ?NS_COMPONENT} = El, Cfg) ->
    A = fun(K) -> notifier_xmpp_xml:attr(El, K) end,
    Id = A(<<"id">>),
    From = A(<<"from">>),
    To = A(<<"to">>),
    case A(<<"type">>) of
        T when T =:= <<"result">>; T =:= <<"error">> ->
            {drop, iq_response};
        T when T =:= <<"get">>; T =:= <<"set">> ->
            case valid_id(Id) andalso valid_jid(From) andalso valid_jid(To) of
                false -> {drop, bad_iq_addressing};
                true -> iq(T, El, #{id => Id, from => From, to => To}, Cfg)
            end;
        _ ->
            {drop, bad_iq_type}
    end;
handle(#{name := Name}, _Cfg) when Name =:= <<"message">>; Name =:= <<"presence">> ->
    {drop, unsupported_stanza};
handle(_, _Cfg) ->
    {drop, unknown_element}.

%% @doc Build the notifier event (and its single target) for a publish job.
-spec build_event(job(), cfg()) ->
    {ok, notifier_event:event(), notifier_event:target()} | {error, binary()}.
build_event(#{iq := #{from := From}, node := Node, token := Token, platform := Platform, summary := S}, Cfg) ->
    Base = #{<<"xmpp_push">> => <<"1">>, <<"xmpp_node">> => Node, <<"xmpp_server">> => lower(From)},
    Count = maps:with([<<"message_count">>, <<"pending_subscription_count">>], S),
    Private =
        case maps:get(include_summary, Cfg, false) of
            true -> maps:with([<<"last_message_sender">>, <<"last_message_body">>], S);
            false -> #{}
        end,
    Json = #{
        <<"type">> => <<"data">>,
        <<"priority">> => <<"high">>,
        <<"providers">> => [<<"fcm">>],
        <<"tokens">> => [#{<<"token">> => Token, <<"provider">> => <<"fcm">>, <<"platform">> => Platform}],
        <<"data">> => maps:merge(maps:merge(Count, Private), Base)
    },
    case notifier_event:parse(Json) of
        {ok, #{tokens := [Target]} = Event} -> {ok, Event, Target};
        {error, _} = Err -> Err
    end.

%% @doc The reply (and a low-cardinality result label) for a delivery outcome.
-spec outcome_reply(notifier_dispatch:outcome() | timeout | overloaded | worker_crashed, iq()) ->
    {notifier_xmpp_xml:build(), atom()}.
outcome_reply(ok, Iq) ->
    {result(Iq), delivered};
outcome_reply({dead, _, _}, Iq) ->
    {iq_error(Iq, <<"cancel">>, <<"item-not-found">>, []), token_dead};
outcome_reply({failed, _, _}, Iq) ->
    {iq_error(Iq, <<"wait">>, <<"internal-server-error">>, []), delivery_failed};
outcome_reply(worker_crashed, Iq) ->
    {iq_error(Iq, <<"wait">>, <<"internal-server-error">>, []), worker_crashed};
outcome_reply(timeout, Iq) ->
    {iq_error(Iq, <<"wait">>, <<"remote-server-timeout">>, []), timeout};
outcome_reply(overloaded, Iq) ->
    {iq_error(Iq, <<"wait">>, <<"resource-constraint">>, []), overloaded}.

%% @doc An immediate error reply for a stanza-level problem.
-spec error_reply(iq(), binary(), binary()) -> notifier_xmpp_xml:build().
error_reply(Iq, Type, Condition) ->
    iq_error(Iq, Type, Condition, []).

-spec iq_error(iq(), binary(), binary(), [notifier_xmpp_xml:build()]) -> notifier_xmpp_xml:build().
iq_error(#{id := Id, from := From, to := To}, Type, Condition, Extra) ->
    {<<"iq">>, [{<<"type">>, <<"error">>}, {<<"id">>, Id}, {<<"from">>, To}, {<<"to">>, From}],
        Extra ++
            [{<<"error">>, [{<<"type">>, Type}], [{Condition, [{<<"xmlns">>, ?NS_STANZAS}], []}]}]}.

%% -------------------------------------------------------------------

iq(Type, El, Iq, #{domain := Domain, allowed_from := Allowed} = Cfg) ->
    case {lower(maps:get(to, Iq)) =:= lower(Domain), sender_allowed(maps:get(from, Iq), Allowed)} of
        {false, _} -> {reply, error_reply(Iq, <<"cancel">>, <<"item-not-found">>), wrong_recipient};
        {true, false} -> {reply, error_reply(Iq, <<"auth">>, <<"forbidden">>), sender_forbidden};
        {true, true} when Type =:= <<"get">> -> get(El, Iq);
        {true, true} -> set(El, Iq, Cfg)
    end.

%% Exact match on a bare domain JID: no node, no resource, no wildcards.
sender_allowed(From, Allowed) ->
    binary:match(From, [<<"@">>, <<"/">>]) =:= nomatch andalso
        lists:member(lower(From), [lower(D) || D <- Allowed]).

get(El, Iq) ->
    case notifier_xmpp_xml:child(El, <<"query">>, ?NS_DISCO_INFO) of
        #{} = Q when map_size(map_get(attrs, Q)) =:= 0 ->
            {reply, disco_info(Iq), disco_info};
        _ ->
            {reply, error_reply(Iq, <<"cancel">>, <<"service-unavailable">>), unsupported_iq}
    end.

disco_info(#{id := Id, from := From, to := To}) ->
    {<<"iq">>, [{<<"type">>, <<"result">>}, {<<"id">>, Id}, {<<"from">>, To}, {<<"to">>, From}], [
        {<<"query">>, [{<<"xmlns">>, ?NS_DISCO_INFO}], [
            {<<"identity">>, [{<<"category">>, <<"pubsub">>}, {<<"type">>, <<"push">>}], []},
            {<<"feature">>, [{<<"var">>, ?NS_DISCO_INFO}], []},
            {<<"feature">>, [{<<"var">>, ?NS_PUSH}], []}
        ]}
    ]}.

result(#{id := Id, from := From, to := To}) ->
    {<<"iq">>, [{<<"type">>, <<"result">>}, {<<"id">>, Id}, {<<"from">>, To}, {<<"to">>, From}], []}.

set(El, Iq, _Cfg) ->
    try
        {publish, publish(El, Iq)}
    catch
        throw:{reject, Type, Condition, Reason} ->
            {reply, error_reply(Iq, Type, Condition), Reason}
    end.

publish(El, Iq) ->
    PubSub = need(
        notifier_xmpp_xml:child(El, <<"pubsub">>, ?NS_PUBSUB),
        cancel,
        <<"service-unavailable">>,
        unsupported_iq
    ),
    Publish = need(
        notifier_xmpp_xml:child(PubSub, <<"publish">>, ?NS_PUBSUB), modify, <<"bad-request">>, missing_publish
    ),
    Node = notifier_xmpp_xml:attr(Publish, <<"node">>),
    case is_binary(Node) andalso Node =/= <<>> andalso byte_size(Node) =< ?MAX_NODE of
        true -> ok;
        false -> reject(modify, <<"bad-request">>, bad_node)
    end,
    Item = need(
        notifier_xmpp_xml:child(Publish, <<"item">>, ?NS_PUBSUB), modify, <<"bad-request">>, missing_item
    ),
    Notification = need(
        notifier_xmpp_xml:child(Item, <<"notification">>, ?NS_PUSH),
        modify,
        <<"bad-request">>,
        missing_notification
    ),
    Summary = summary(notifier_xmpp_xml:child(Notification, <<"x">>, ?NS_XDATA)),
    Opts = need(
        notifier_xmpp_xml:child(PubSub, <<"publish-options">>, ?NS_PUBSUB),
        modify,
        <<"bad-request">>,
        missing_publish_options
    ),
    OptsX = need(
        notifier_xmpp_xml:child(Opts, <<"x">>, ?NS_XDATA), modify, <<"bad-request">>, bad_publish_options
    ),
    Form = form(OptsX, bad_publish_options),
    case single(Form, <<"FORM_TYPE">>, bad_publish_options) of
        ?FT_PUBLISH_OPTIONS -> ok;
        _ -> reject(modify, <<"bad-request">>, bad_publish_options)
    end,
    case single(Form, <<"provider">>, bad_publish_options) of
        undefined -> ok;
        <<"fcm">> -> ok;
        _ -> reject(cancel, <<"feature-not-implemented">>, unsupported_provider)
    end,
    Token =
        case single(Form, <<"token">>, invalid_token) of
            undefined -> reject(modify, <<"bad-request">>, missing_token);
            T -> valid_token(T)
        end,
    Platform =
        case single(Form, <<"platform">>, invalid_platform) of
            undefined -> <<"unknown">>;
            P -> one_of(P, ?PLATFORMS, invalid_platform)
        end,
    #{iq => Iq, node => Node, token => Token, platform => Platform, summary => Summary}.

valid_token(T) ->
    Ok =
        T =/= <<>> andalso byte_size(T) =< ?MAX_TOKEN andalso
            lists:all(fun(C) -> C > 32 andalso C < 127 end, binary_to_list(T)),
    case Ok of
        true -> T;
        false -> reject(modify, <<"bad-request">>, invalid_token)
    end.

one_of(V, Allowed, Reason) ->
    case lists:member(V, Allowed) of
        true -> V;
        false -> reject(modify, <<"bad-request">>, Reason)
    end.

%% The optional urn:xmpp:push:summary form; anything unexpected is dropped,
%% never fatal (the summary is advisory).
summary(undefined) ->
    #{};
summary(X) ->
    try
        Form = form(X, bad_summary),
        case single(Form, <<"FORM_TYPE">>, bad_summary) of
            ?FT_SUMMARY ->
                Fields = [
                    {<<"message-count">>, <<"message_count">>, count},
                    {<<"pending-subscription-count">>, <<"pending_subscription_count">>, count},
                    {<<"last-message-sender">>, <<"last_message_sender">>, ?MAX_SENDER},
                    {<<"last-message-body">>, <<"last_message_body">>, ?MAX_BODY}
                ],
                maps:from_list([
                    {Key, V}
                 || {Var, Key, Kind} <- Fields,
                    V <- [summary_value(single(Form, Var, bad_summary), Kind)],
                    V =/= undefined
                ]);
            _ ->
                #{}
        end
    catch
        throw:{reject, _, _, _} -> #{}
    end.

summary_value(undefined, _) ->
    undefined;
summary_value(V, count) ->
    case
        byte_size(V) =< 9 andalso V =/= <<>> andalso
            lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(V))
    of
        true -> V;
        false -> undefined
    end;
summary_value(V, Max) ->
    truncate(V, Max).

%% Cut to at most Max bytes without splitting a UTF-8 sequence.
truncate(V, Max) when byte_size(V) =< Max -> V;
truncate(V, Max) ->
    <<Head:Max/binary, _/binary>> = V,
    case unicode:characters_to_binary(Head) of
        B when is_binary(B) -> B;
        {incomplete, B, _} -> B;
        {error, B, _} -> B
    end.

%% A data form as #{Var => [Value]}; duplicate vars are rejected.
form(X, Reason) ->
    lists:foldl(
        fun
            (#{name := <<"field">>, ns := ?NS_XDATA} = F, Acc) ->
                Var = notifier_xmpp_xml:attr(F, <<"var">>),
                case is_binary(Var) andalso not maps:is_key(Var, Acc) of
                    true ->
                        Values = [
                            notifier_xmpp_xml:text(V)
                         || #{name := <<"value">>, ns := ?NS_XDATA} = V <- notifier_xmpp_xml:children(F)
                        ],
                        Acc#{Var => Values};
                    false ->
                        reject(modify, <<"bad-request">>, Reason)
                end;
            (_, Acc) ->
                Acc
        end,
        #{},
        notifier_xmpp_xml:children(X)
    ).

single(Form, Var, Reason) ->
    case maps:get(Var, Form, []) of
        [] -> undefined;
        [V] -> V;
        _ -> reject(modify, <<"bad-request">>, Reason)
    end.

need(undefined, Type, Condition, Reason) -> reject(Type, Condition, Reason);
need(El, _, _, _) -> El.

-spec reject(atom(), binary(), atom()) -> no_return().
reject(Type, Condition, Reason) ->
    throw({reject, atom_to_binary(Type), Condition, Reason}).

valid_id(Id) -> is_binary(Id) andalso Id =/= <<>> andalso byte_size(Id) =< ?MAX_ID.

valid_jid(J) -> is_binary(J) andalso J =/= <<>> andalso byte_size(J) =< 3071.

lower(B) -> string:lowercase(B).
