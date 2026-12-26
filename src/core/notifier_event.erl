%%%----------------------------------------------------------------------
%%% File    : notifier_event.erl
%%% Author  : Jaspreet
%%% Purpose : Notification event schema and parsing
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% The notification event: one schema shared by the REST API
%%% (`POST /v3/notification' and `POST /v3/notification/:device_id',
%%% normalized by {@link notifier_notification_handler}) and the RabbitMQ consumer.
%%%
%%% ```
%%% {
%%%   "id":       "optional correlation id (generated when absent)",
%%%   "type":     "notification" | "data" | "voip",      default notification
%%%   "user_ids": ["alice", "bob"],    recipients, resolved via the token store
%%%   "user_id":  "alice",             shorthand for a single recipient
%%%   "tokens":   [{"token": "...", "provider": "fcm" | "apns_voip",
%%%                 "platform": "ios" | "android" | "web" | "unknown"}],
%%%   "notification": {"title": "...", "body": "...", "image": "https://...",
%%%                    "sound": "default", "badge": 3},
%%%   "data":     {"any": "key/value pairs"},
%%%   "priority": "high" | "normal",   default high
%%%   "ttl":      3600,                seconds; default 0 for voip, unset otherwise
%%%   "collapse_key": "optional",
%%%   "providers": ["fcm", "apns_voip"],   restrict which providers are used
%%%   "exclude_device_ids": ["..."]        skip these devices (token store only)
%%% }
%%% '''
%%%
%%% At least one of `user_ids'/`user_id'/`tokens' is required.
%%%
%%% Routing by `type':
%%% <ul>
%%%   <li>`notification' — a visible alert, sent through FCM (which also
%%%       delivers to iOS via its APNs bridge). Needs a title or a body.</li>
%%%   <li>`data' — a silent, data-only push through FCM (background
%%%       `content-available' push on iOS).</li>
%%%   <li>`voip' — an incoming-call push: an APNs PushKit push to every
%%%       `apns_voip' token, plus a high-priority data-only FCM message to
%%%       every `fcm' token (how Android apps ring).</li>
%%% </ul>
%%%
%%% {@link parse/1} validates and normalises the decoded JSON into the
%%% internal `event()' map with atom keys; it never crashes on bad input.
%%% @end
-module(notifier_event).

-export([parse/1, allowed_providers/1, new_id/0]).

-type provider() :: fcm | apns_voip.
-type event_type() :: notification | data | voip.
-type target() :: #{
    token := binary(),
    provider := provider(),
    platform := binary(),
    device_id => binary() | undefined
}.
-type event() :: #{
    id := binary(),
    type := event_type(),
    user_ids := [binary()],
    tokens := [target()],
    notification := map(),
    data := map(),
    priority := high | normal,
    ttl := non_neg_integer() | undefined,
    collapse_key := binary() | undefined,
    providers := [provider()],
    exclude_device_ids := [binary()]
}.
-export_type([event/0, target/0, provider/0, event_type/0]).

-define(MAX_RECIPIENTS, 1000).
-define(MAX_ID_BYTES, 128).

%% @doc Validate and normalise a decoded JSON object.
-spec parse(term()) -> {ok, event()} | {error, binary()}.
parse(Json) when is_map(Json) ->
    try
        {ok, do_parse(Json)}
    catch
        throw:{invalid, Msg} -> {error, Msg}
    end;
parse(_) ->
    {error, <<"event must be a JSON object">>}.

%% @doc Providers an event of this type may use when none are given.
-spec allowed_providers(event_type()) -> [provider()].
allowed_providers(voip) -> [fcm, apns_voip];
allowed_providers(_) -> [fcm].

%% @doc A random 128-bit hex correlation id.
-spec new_id() -> binary().
new_id() ->
    binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

%% -------------------------------------------------------------------

do_parse(J) ->
    Type = type(maps:get(<<"type">>, J, <<"notification">>)),
    Providers = providers(Type, maps:get(<<"providers">>, J, null)),
    UserIds = user_ids(J),
    Tokens = tokens(maps:get(<<"tokens">>, J, []), Providers),
    case UserIds =:= [] andalso Tokens =:= [] of
        true -> invalid(<<"one of user_id, user_ids or tokens is required">>);
        false -> ok
    end,
    case length(UserIds) + length(Tokens) > ?MAX_RECIPIENTS of
        true -> invalid(<<"too many recipients (max 1000 per event)">>);
        false -> ok
    end,
    Notification = notification(maps:get(<<"notification">>, J, #{})),
    case Type =:= notification andalso not has_text(Notification) of
        true -> invalid(<<"notification events need notification.title or notification.body">>);
        false -> ok
    end,
    #{
        id => id(maps:get(<<"id">>, J, null)),
        type => Type,
        user_ids => UserIds,
        tokens => Tokens,
        notification => Notification,
        data => data(maps:get(<<"data">>, J, #{})),
        priority => priority(maps:get(<<"priority">>, J, <<"high">>)),
        ttl => ttl(Type, maps:get(<<"ttl">>, J, null)),
        collapse_key => opt_bin(<<"collapse_key">>, maps:get(<<"collapse_key">>, J, null)),
        providers => Providers,
        exclude_device_ids => bin_list(<<"exclude_device_ids">>, maps:get(<<"exclude_device_ids">>, J, []))
    }.

type(<<"notification">>) -> notification;
type(<<"data">>) -> data;
type(<<"voip">>) -> voip;
type(_) -> invalid(<<"type must be one of notification, data, voip">>).

providers(Type, null) ->
    allowed_providers(Type);
providers(Type, L) when is_list(L), L =/= [] ->
    Allowed = allowed_providers(Type),
    Ps = lists:usort([provider(P) || P <- L]),
    case Ps -- Allowed of
        [] -> Ps;
        _ -> invalid(<<"provider not allowed for this event type (apns_voip is only valid for voip)">>)
    end;
providers(_, _) ->
    invalid(<<"providers must be a non-empty array">>).

provider(<<"fcm">>) -> fcm;
provider(<<"apns_voip">>) -> apns_voip;
provider(_) -> invalid(<<"provider must be fcm or apns_voip">>).

user_ids(J) ->
    Many = bin_list(<<"user_ids">>, maps:get(<<"user_ids">>, J, [])),
    One =
        case maps:get(<<"user_id">>, J, null) of
            null -> [];
            U when is_binary(U), U =/= <<>> -> [U];
            _ -> invalid(<<"user_id must be a non-empty string">>)
        end,
    lists:usort(One ++ Many).

tokens(L, Providers) when is_list(L) ->
    [token(T, Providers) || T <- L];
tokens(_, _) ->
    invalid(<<"tokens must be an array">>).

token(#{<<"token">> := Tok} = T, Providers) when is_binary(Tok), Tok =/= <<>> ->
    Provider = provider(maps:get(<<"provider">>, T, <<"fcm">>)),
    case lists:member(Provider, Providers) of
        true -> ok;
        false -> invalid(<<"token provider not allowed for this event type">>)
    end,
    #{
        token => Tok,
        provider => Provider,
        platform => opt_bin(<<"platform">>, maps:get(<<"platform">>, T, <<"unknown">>)),
        device_id => opt_bin(<<"device_id">>, maps:get(<<"device_id">>, T, null))
    };
token(_, _) ->
    invalid(<<"each tokens[] entry needs a non-empty \"token\"">>).

notification(N) when is_map(N) ->
    Str = fun(K) -> opt_bin(K, maps:get(K, N, null)) end,
    Badge =
        case maps:get(<<"badge">>, N, null) of
            null -> undefined;
            B when is_integer(B), B >= 0 -> B;
            _ -> invalid(<<"notification.badge must be a non-negative integer">>)
        end,
    maps:filter(
        fun(_, V) -> V =/= undefined end,
        #{
            title => Str(<<"title">>),
            body => Str(<<"body">>),
            image => Str(<<"image">>),
            sound => Str(<<"sound">>),
            badge => Badge
        }
    );
notification(_) ->
    invalid(<<"notification must be an object">>).

has_text(N) -> maps:is_key(title, N) orelse maps:is_key(body, N).

data(D) when is_map(D) -> D;
data(_) -> invalid(<<"data must be an object">>).

priority(<<"high">>) -> high;
priority(<<"normal">>) -> normal;
priority(_) -> invalid(<<"priority must be high or normal">>).

ttl(voip, null) -> 0;
ttl(_, null) -> undefined;
ttl(_, N) when is_integer(N), N >= 0, N =< 2419200 -> N;
ttl(_, _) -> invalid(<<"ttl must be an integer between 0 and 2419200 seconds">>).

id(null) ->
    new_id();
id(Id) when is_binary(Id), Id =/= <<>>, byte_size(Id) =< ?MAX_ID_BYTES ->
    Id;
id(_) ->
    invalid(<<"id must be a non-empty string of at most 128 bytes">>).

opt_bin(_, null) -> undefined;
opt_bin(_, V) when is_binary(V) -> V;
opt_bin(K, _) -> invalid(<<K/binary, " must be a string">>).

bin_list(K, L) when is_list(L) ->
    case lists:all(fun(V) -> is_binary(V) andalso V =/= <<>> end, L) of
        true -> L;
        false -> invalid(<<K/binary, " must be an array of non-empty strings">>)
    end;
bin_list(K, _) ->
    invalid(<<K/binary, " must be an array">>).

-spec invalid(binary()) -> no_return().
invalid(Msg) -> throw({invalid, Msg}).
