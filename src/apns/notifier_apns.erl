%%%----------------------------------------------------------------------
%%% File    : notifier_apns.erl
%%% Author  : Jaspreet
%%% Purpose : Delivers a voip event to one PushKit token through APNs
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Delivers a `voip' event to one PushKit token through APNs
%%% (`POST https://api[.sandbox].push.apple.com/3/device/{token}',
%%% `apns-push-type: voip', topic `<APNS_TOPIC>.voip').
%%%
%%% The JSON body is the event's `data' object plus `notifier_event_id'
%%% (and `title'/`body' from `notification' when given) — PushKit
%%% payloads are entirely app-defined. Remember that on iOS 13+ every
%%% PushKit push MUST be reported to CallKit by the app, so never use
%%% this for anything but an incoming call.
%%%
%%% Response handling:
%%% <ul>
%%%   <li>200 → `ok'.</li>
%%%   <li>410 (`Unregistered') / 400 `BadDeviceToken' → `{dead, _, _}'.</li>
%%%   <li>403 `ExpiredProviderToken' / `InvalidProviderToken' → provider
%%%       JWT invalidated and the send retried once.</li>
%%%   <li>429 / 5xx / transport errors → up to 3 attempts.</li>
%%%   <li>Any other 4xx → `{failed, _, _}', token kept.</li>
%%% </ul>
%%% @end
-module(notifier_apns).

-include("notifier.hrl").

-export([send/2, build_payload/1, build_headers/3]).

-define(MAX_ATTEMPTS, 3).
-define(BACKOFF_MS, 250).

-spec send(notifier_event:event(), notifier_event:target()) -> notifier_dispatch:outcome().
send(Event, Target) ->
    case notifier_apns_auth:topic() of
        undefined -> {failed, not_configured, apns_topic_missing};
        Topic -> attempt(Event, Target, Topic, jsx:encode(build_payload(Event)), 1, false)
    end.

%% @doc The PushKit JSON payload.
-spec build_payload(notifier_event:event()) -> map().
build_payload(#{id := Id, type := Type, data := Data} = Event) ->
    Text = maps:from_list([
        {atom_to_binary(K), V}
     || {K, V} <- maps:to_list(maps:with([title, body], maps:get(notification, Event, #{})))
    ]),
    maps:merge(Text, Data#{<<"notifier_event_id">> => Id, <<"notifier_type">> => atom_to_binary(Type)}).

%% @doc APNs request headers for a VoIP push.
-spec build_headers(notifier_event:event(), binary(), binary()) -> [{binary(), binary()}].
build_headers(Event, Topic, JWT) ->
    Expiration =
        case maps:get(ttl, Event, 0) of
            T when T =:= 0; T =:= undefined -> <<"0">>;
            T -> integer_to_binary(erlang:system_time(second) + T)
        end,
    Base = [
        {<<"authorization">>, <<"bearer ", JWT/binary>>},
        {<<"apns-topic">>, <<Topic/binary, ".voip">>},
        {<<"apns-push-type">>, <<"voip">>},
        {<<"apns-priority">>, <<"10">>},
        {<<"apns-expiration">>, Expiration}
    ],
    case maps:get(collapse_key, Event, undefined) of
        undefined -> Base;
        Key -> Base ++ [{<<"apns-collapse-id">>, Key}]
    end.

%% -------------------------------------------------------------------

attempt(#{id := Id} = Event, #{token := Token} = Target, Topic, Body, N, Reauthed) ->
    case notifier_apns_auth:get_token() of
        {ok, JWT} ->
            Result = notifier_apns_http:post(
                host(),
                <<"/3/device/", Token/binary>>,
                build_headers(Event, Topic, JWT),
                Body
            ),
            case classify(Result) of
                ok ->
                    ?LOG_INFO(#{what => apns_sent, event_id => Id, attempt => N}),
                    ok;
                reauth when not Reauthed ->
                    notifier_apns_auth:invalidate(),
                    attempt(Event, Target, Topic, Body, N, true);
                reauth ->
                    log_failure(Id, Token, auth_error, Result),
                    {failed, auth_error, reason(Result)};
                {retry, Status} when N < ?MAX_ATTEMPTS ->
                    log_failure(Id, Token, Status, Result),
                    timer:sleep(?BACKOFF_MS * N),
                    attempt(Event, Target, Topic, Body, N + 1, Reauthed);
                {retry, Status} ->
                    log_failure(Id, Token, Status, Result),
                    {failed, Status, reason(Result)};
                {Kind, Status} ->
                    log_failure(Id, Token, Status, Result),
                    {Kind, Status, reason(Result)}
            end;
        {error, not_configured} ->
            {failed, not_configured, apns_credentials_missing}
    end.

classify({ok, {200, _, _}}) ->
    ok;
classify({ok, {410, _, _}}) ->
    {dead, unregistered};
classify({ok, {400, _, Body}}) ->
    case reason_of(Body) of
        <<"BadDeviceToken">> -> {dead, invalid_token};
        _ -> {failed, invalid_payload}
    end;
classify({ok, {403, _, Body}}) ->
    case reason_of(Body) of
        R when R =:= <<"ExpiredProviderToken">>; R =:= <<"InvalidProviderToken">> -> reauth;
        _ -> {failed, auth_error}
    end;
classify({ok, {429, _, _}}) ->
    {retry, rate_limited};
classify({ok, {Code, _, _}}) when Code >= 500 -> {retry, server_error};
classify({ok, {_, _, _}}) ->
    {failed, unexpected};
classify({error, _}) ->
    {retry, transport_error}.

reason_of(Body) ->
    try jsx:decode(Body, [return_maps]) of
        #{<<"reason">> := R} -> R;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

reason({ok, {_, _, Body}}) ->
    case reason_of(Body) of
        undefined -> Body;
        R -> R
    end;
reason({error, R}) ->
    R.

host() ->
    case notifier_config:get(apns_use_sandbox) of
        true -> "api.sandbox.push.apple.com";
        false -> "api.push.apple.com"
    end.

log_failure(Id, Token, Status, Result) ->
    ?LOG_WARNING(#{
        what => apns_send_failed,
        event_id => Id,
        status => Status,
        token => redact(Token),
        response => reason(Result)
    }).

redact(<<Prefix:8/binary, _/binary>>) -> <<Prefix/binary, "...">>;
redact(T) -> T.
