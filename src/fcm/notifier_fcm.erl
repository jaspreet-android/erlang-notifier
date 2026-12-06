%%%----------------------------------------------------------------------
%%% File    : notifier_fcm.erl
%%% Author  : Jaspreet
%%% Purpose : Delivers one event to one device through the FCM HTTP v1 API
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Delivers one event to one device through the FCM HTTP v1 API
%%% (`POST https://fcm.googleapis.com/v1/projects/{project}/messages:send').
%%%
%%% Response handling:
%%% <ul>
%%%   <li>200 → `ok'.</li>
%%%   <li>404 `UNREGISTERED' → `{dead, unregistered, _}' (token deleted).</li>
%%%   <li>400 `INVALID_ARGUMENT' mentioning the registration token →
%%%       `{dead, invalid_token, _}'; any other 400 is a payload problem
%%%       and never deletes a token.</li>
%%%   <li>401 → OAuth token invalidated and the send retried once.</li>
%%%   <li>429 / 5xx / transport errors → up to 3 attempts with a short
%%%       linear backoff, then `{failed, _, _}'.</li>
%%% </ul>
%%%
%%% {@link build_message/2} is pure and exported so payload shapes can
%%% be unit tested.
%%% @end
-module(notifier_fcm).

-include("notifier.hrl").

-export([send/2, build_message/2, string_data/1]).

-define(MAX_ATTEMPTS, 3).
-define(BACKOFF_MS, 250).
%% FCM and APNs reject payloads above 4096 bytes; the body is the only
%% unbounded field, so it is truncated (on a UTF-8 boundary).
-define(MAX_BODY_BYTES, 1024).

-define(ENDPOINT(Project),
    "https://fcm.googleapis.com/v1/projects/" ++ binary_to_list(Project) ++ "/messages:send"
).

%% @doc Send `Event' to the FCM token in `Target'.
-spec send(notifier_event:event(), notifier_event:target()) -> notifier_dispatch:outcome().
send(Event, Target) ->
    Body = jsx:encode(#{message => build_message(Event, Target)}),
    attempt(Event, Target, Body, 1, false).

%% @doc The FCM v1 `message' object for one device.
-spec build_message(notifier_event:event(), notifier_event:target()) -> map().
build_message(#{type := Type} = Event, #{token := Token}) ->
    Base = #{token => Token},
    WithData =
        case data_for(Event) of
            Data when map_size(Data) =:= 0 -> Base;
            Data -> Base#{data => Data}
        end,
    WithNotification =
        case Type of
            notification -> WithData#{notification => notification(Event)};
            _ -> WithData
        end,
    WithNotification#{android => android(Event), apns => apns(Event)}.

%% @doc FCM `data' values must be strings: binaries pass through,
%% numbers and booleans are stringified, objects/arrays JSON-encoded.
-spec string_data(map()) -> #{binary() => binary()}.
string_data(Data) ->
    maps:fold(
        fun(K, V, Acc) -> Acc#{to_key(K) => to_string(V)} end,
        #{},
        maps:filter(fun(_, V) -> V =/= null end, Data)
    ).

%% -------------------------------------------------------------------
%% Payload
%% -------------------------------------------------------------------

data_for(#{type := Type, id := Id, data := Data} = Event) ->
    Extra =
        case Type of
            %% Data-only messages carry the text in `data' too, so an app
            %% that renders its own notification has everything it needs.
            notification ->
                #{};
            _ ->
                maps:fold(
                    fun
                        (K, V, Acc) when K =:= title; K =:= body -> Acc#{atom_to_binary(K) => V};
                        (_, _, Acc) -> Acc
                    end,
                    #{},
                    truncated(maps:get(notification, Event, #{}))
                )
        end,
    string_data(
        maps:merge(Extra, Data#{<<"notifier_event_id">> => Id, <<"notifier_type">> => atom_to_binary(Type)})
    ).

notification(#{notification := N}) ->
    maps:with([title, body, image], truncated(N)).

truncated(#{body := Body} = N) -> N#{body := truncate_utf8(Body, ?MAX_BODY_BYTES)};
truncated(N) -> N.

android(#{type := Type, priority := Priority} = Event) ->
    A0 = #{priority => atom_to_binary(android_priority(Type, Priority))},
    A1 = put_opt(ttl, ttl_string(maps:get(ttl, Event, undefined)), A0),
    A2 = put_opt(collapse_key, maps:get(collapse_key, Event, undefined), A1),
    case Type of
        notification ->
            N = maps:get(notification, Event),
            AN = maps:with([sound], N),
            AN1 =
                case maps:get(badge, N, undefined) of
                    undefined -> AN;
                    B -> AN#{notification_count => B}
                end,
            case map_size(AN1) of
                0 -> A2;
                _ -> A2#{notification => AN1}
            end;
        _ ->
            A2
    end.

%% Calls must wake the device; everything else follows the request.
android_priority(voip, _) -> high;
android_priority(_, high) -> high;
android_priority(_, normal) -> normal.

apns(#{type := notification, priority := Priority} = Event) ->
    N = maps:get(notification, Event),
    Aps0 = #{
        <<"alert">> => maps:from_list([
            {atom_to_binary(K), V}
         || {K, V} <- maps:to_list(maps:with([title, body], truncated(N)))
        ]),
        <<"mutable-content">> => 1
    },
    Aps1 = put_opt(<<"sound">>, maps:get(sound, N, undefined), Aps0),
    Aps2 = put_opt(<<"badge">>, maps:get(badge, N, undefined), Aps1),
    Headers = apns_headers(
        #{
            <<"apns-push-type">> => <<"alert">>,
            <<"apns-priority">> =>
                case Priority of
                    high -> <<"10">>;
                    normal -> <<"5">>
                end
        },
        Event
    ),
    Apns = #{headers => Headers, payload => #{aps => Aps2}},
    case maps:get(image, N, undefined) of
        undefined -> Apns;
        Image -> Apns#{fcm_options => #{image => Image}}
    end;
apns(Event) ->
    %% Background (silent) push. Apple requires priority 5 for
    %% `background' pushes; priority 10 ones are throttled or dropped.
    #{
        headers => apns_headers(
            #{<<"apns-push-type">> => <<"background">>, <<"apns-priority">> => <<"5">>}, Event
        ),
        payload => #{aps => #{<<"content-available">> => 1}}
    }.

apns_headers(H0, Event) ->
    H1 =
        case maps:get(ttl, Event, undefined) of
            undefined -> H0;
            0 -> H0#{<<"apns-expiration">> => <<"0">>};
            Ttl -> H0#{<<"apns-expiration">> => integer_to_binary(erlang:system_time(second) + Ttl)}
        end,
    put_opt(<<"apns-collapse-id">>, maps:get(collapse_key, Event, undefined), H1).

ttl_string(undefined) -> undefined;
ttl_string(N) -> <<(integer_to_binary(N))/binary, "s">>.

put_opt(_K, undefined, M) -> M;
put_opt(K, V, M) -> M#{K => V}.

to_key(K) when is_binary(K) -> K;
to_key(K) when is_atom(K) -> atom_to_binary(K).

to_string(V) when is_binary(V) -> V;
to_string(V) when is_integer(V) -> integer_to_binary(V);
to_string(V) when is_float(V) -> float_to_binary(V, [short]);
to_string(true) -> <<"true">>;
to_string(false) -> <<"false">>;
to_string(V) when is_atom(V) -> atom_to_binary(V);
to_string(V) -> jsx:encode(V).

%% Trim to at most Max bytes without splitting a UTF-8 sequence.
truncate_utf8(Bin, Max) when byte_size(Bin) =< Max ->
    Bin;
truncate_utf8(Bin, Max) ->
    case unicode:characters_to_binary(binary:part(Bin, 0, Max), utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        {incomplete, Valid, _} -> Valid;
        {error, Valid, _} -> Valid
    end.

%% -------------------------------------------------------------------
%% Transport
%% -------------------------------------------------------------------

attempt(#{id := Id} = Event, #{token := Token} = Target, Body, N, Reauthed) ->
    case {notifier_fcm_oauth:get_token(), notifier_fcm_oauth:project_id()} of
        {{ok, Access}, Project} when is_binary(Project) ->
            Headers = [{"authorization", "Bearer " ++ binary_to_list(Access)}],
            Result = notifier_httpc:post(?ENDPOINT(Project), Headers, "application/json", Body),
            case classify(Result) of
                ok ->
                    ?LOG_INFO(#{what => fcm_sent, event_id => Id, attempt => N}),
                    ok;
                reauth when not Reauthed ->
                    notifier_fcm_oauth:invalidate(),
                    attempt(Event, Target, Body, N, true);
                reauth ->
                    log_failure(Id, Token, auth_error, Result),
                    {failed, auth_error, response_body(Result)};
                {retry, Status} when N < ?MAX_ATTEMPTS ->
                    log_failure(Id, Token, Status, Result),
                    timer:sleep(?BACKOFF_MS * N),
                    attempt(Event, Target, Body, N + 1, Reauthed);
                {retry, Status} ->
                    log_failure(Id, Token, Status, Result),
                    {failed, Status, response_body(Result)};
                {Kind, Status} ->
                    log_failure(Id, Token, Status, Result),
                    {Kind, Status, response_body(Result)}
            end;
        {{ok, _}, undefined} ->
            {failed, not_configured, no_project_id};
        {{error, not_configured}, _} ->
            {failed, not_configured, fcm_credentials_missing};
        {{error, Reason}, _} ->
            {failed, auth_error, Reason}
    end.

classify({ok, {200, _, _}}) -> ok;
classify({ok, {401, _, _}}) -> reauth;
classify({ok, {404, _, _}}) -> {dead, unregistered};
classify({ok, {400, _, Body}}) -> classify_400(Body);
classify({ok, {403, _, _}}) -> {failed, auth_error};
classify({ok, {429, _, _}}) -> {retry, rate_limited};
classify({ok, {Code, _, _}}) when Code >= 500 -> {retry, server_error};
classify({ok, {_, _, _}}) -> {failed, unexpected};
classify({error, _}) -> {retry, transport_error}.

%% INVALID_ARGUMENT means either a bad payload or a bad token; only the
%% latter (FCM's message names the registration token) deletes it.
classify_400(Body) ->
    try jsx:decode(Body, [return_maps]) of
        #{<<"error">> := #{<<"message">> := Msg}} when is_binary(Msg) ->
            case binary:match(string:lowercase(Msg), <<"registration token">>) of
                nomatch -> {failed, invalid_payload};
                _ -> {dead, invalid_token}
            end;
        _ ->
            {failed, invalid_payload}
    catch
        _:_ -> {failed, invalid_payload}
    end.

response_body({ok, {_, _, Body}}) -> Body;
response_body({error, Reason}) -> Reason.

log_failure(Id, Token, Status, Result) ->
    ?LOG_WARNING(#{
        what => fcm_send_failed,
        event_id => Id,
        status => Status,
        token => redact(Token),
        response => response_body(Result)
    }).

redact(<<Prefix:8/binary, _/binary>>) -> <<Prefix/binary, "...">>;
redact(T) -> T.
