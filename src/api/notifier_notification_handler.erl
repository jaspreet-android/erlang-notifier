%%%----------------------------------------------------------------------
%%% File    : notifier_notification_handler.erl
%%% Purpose : Unified Notification API (POST /v3/notification and /:device_id)
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Unified Notification API handler.
%%%
%%% Exposes both the collection-level route (`POST /v3/notification') and
%%% the device-specific native MongooseIM route
%%% (`POST /v3/notification/:device_id', configured via
%%% `MONGOOSEIM_HTTP_ROUTE') on the shared Cowboy listener.
%%%
%%% Normalizes MongooseIM 6.6.0 `mod_push_service_mongoosepush' payloads
%%% and extended application payloads through one shared validation flow,
%%% then passes the normalized event to {@link notifier_event:parse/1} and
%%% {@link notifier_dispatch}.
%%% @end
-module(notifier_notification_handler).
-behaviour(cowboy_handler).
-behaviour(trails_handler).

-include("notifier.hrl").

-export([init/2, trails/0]).
-export([parse_request/2, normalize/2, outcome_to_status/1]).

-define(MAX_TOKEN_BYTES, 4096).

%% @doc Register collection-level and device-specific notification routes.
-spec trails() -> [trails:trail()].
trails() ->
    {ok, CollectionRoute, DeviceRoute} = notifier_config:notification_http_routes(),
    TokenSchema = #{
        type => object,
        required => [token],
        properties => #{
            token => #{type => string},
            provider => #{type => string, enum => [fcm, apns_voip], default => fcm},
            platform => #{type => string},
            device_id => #{type => string}
        }
    },
    AlertSchema = #{
        type => object,
        properties => #{
            title => #{type => string},
            body => #{type => string},
            image => #{type => string},
            sound => #{type => string},
            badge => #{type => integer, minimum => 0},
            tag => #{type => string},
            click_action => #{type => string}
        }
    },
    CommonProps = #{
        service => #{type => string, enum => [fcm, apns_voip, apns]},
        id => #{type => string, description => <<"Correlation id; generated when absent">>},
        type => #{type => string, enum => [notification, data, voip]},
        alert => AlertSchema,
        data => #{type => object, additionalProperties => true},
        priority => #{type => string, enum => [high, normal], default => high},
        time_to_live => #{type => integer, minimum => 0, maximum => 2419200},
        collapse_key => #{type => string},
        providers => #{type => array, items => #{type => string, enum => [fcm, apns_voip]}},
        mode => #{
            type => string,
            enum => [prod, dev],
            description =>
                <<"Accepted and validated for MongooseIM compatibility; not applied by current providers">>
        },
        topic => #{
            type => string,
            description =>
                <<"Accepted and validated for MongooseIM compatibility; not applied by current providers">>
        },
        mutable_content => #{
            type => boolean,
            description =>
                <<"Accepted and validated for MongooseIM compatibility; not applied by current providers">>
        }
    },
    CollectionSchema = #{
        type => object,
        additionalProperties => false,
        properties => maps:merge(CommonProps, #{
            user_id => #{type => string},
            user_ids => #{type => array, maxItems => 1000, items => #{type => string}},
            tokens => #{type => array, items => TokenSchema},
            exclude_device_ids => #{type => array, items => #{type => string}}
        })
    },
    DeviceSchema = #{
        type => object,
        required => [service],
        additionalProperties => false,
        properties => CommonProps
    },
    CollectionExamples = #{
        alert => #{
            summary => <<"Visible notification">>,
            value => #{
                service => fcm,
                tokens => [#{token => <<"FCM_TOKEN">>, platform => android}],
                alert => #{title => <<"Hello">>, body => <<"You have a new message">>, badge => 1},
                data => #{conversation_id => <<"42">>}
            }
        },
        data => #{
            summary => <<"Silent data message">>,
            value => #{
                service => fcm,
                priority => normal,
                tokens => [#{token => <<"FCM_TOKEN">>, platform => ios}],
                data => #{action => <<"sync">>, conversation_id => <<"42">>}
            }
        },
        voip => #{
            summary => <<"Incoming call (PushKit + FCM)">>,
            value => #{
                type => voip,
                tokens => [
                    #{token => <<"PUSHKIT_TOKEN">>, provider => apns_voip, platform => ios},
                    #{token => <<"FCM_TOKEN">>, provider => fcm, platform => android}
                ],
                data => #{call_id => <<"call-123">>, caller_name => <<"Alice">>}
            }
        }
    },
    DeviceExamples = #{
        alert => #{
            summary => <<"MongooseIM visible alert">>,
            value => #{
                service => fcm,
                priority => high,
                time_to_live => 300,
                alert => #{
                    title => <<"alice@example.com">>,
                    body => <<"Hello Bob">>,
                    badge => 1,
                    sound => <<"default">>
                }
            }
        },
        data => #{
            summary => <<"MongooseIM silent data">>,
            value => #{
                service => fcm,
                priority => normal,
                data => #{'message-count' => 1}
            }
        }
    },
    CollectionMeta = #{
        post => #{
            tags => [<<"Notifications">>],
            description =>
                <<
                    "Send a push notification (FCM) or an incoming-call push (APNs VoIP + FCM). "
                    "Address devices with `tokens`, or with `user_id` / `user_ids` when TOKEN_STORE=postgres."
                >>,
            parameters => [
                #{
                    name => sync,
                    in => query,
                    required => false,
                    schema => #{type => boolean},
                    description => <<"Wait for per-device results">>
                }
            ],
            requestBody => #{
                required => true,
                content => #{
                    'application/json' => #{schema => CollectionSchema, examples => CollectionExamples}
                }
            },
            responses => #{
                <<"200">> => #{description => <<"Synchronous per-device results">>},
                <<"202">> => #{description => <<"Accepted and queued">>},
                <<"400">> => #{description => <<"Invalid notification payload">>},
                <<"401">> => #{description => <<"Missing or invalid API key">>},
                <<"404">> => #{description => <<"No registered device for the recipients">>},
                <<"409">> => #{description => <<"user_id / user_ids sent while TOKEN_STORE=none">>},
                <<"503">> => #{
                    description =>
                        <<"token_store_unavailable: the token store (PostgreSQL) failed, so the recipients are unknown and nothing was sent; retry later">>
                },
                <<"501">> => #{description => <<"Unsupported provider (standard APNs)">>}
            }
        }
    },
    DeviceMeta = #{
        post => #{
            tags => [<<"Notifications">>],
            description =>
                <<"Send a synchronous push notification to a single device token (compatible with MongooseIM 6.6.0 mod_push_service_mongoosepush v3).">>,
            parameters => [
                #{
                    name => device_id,
                    in => path,
                    required => true,
                    schema => #{type => string, minLength => 1, maxLength => ?MAX_TOKEN_BYTES},
                    description => <<"Device push token">>
                }
            ],
            requestBody => #{
                required => true,
                content => #{
                    'application/json' => #{schema => DeviceSchema, examples => DeviceExamples}
                }
            },
            responses => #{
                <<"200">> => #{description => <<"Push accepted by provider">>},
                <<"400">> => #{description => <<"Invalid request or payload">>},
                <<"401">> => #{description => <<"Missing or invalid API key">>},
                <<"410">> => #{description => <<"Device token unregistered or invalid">>},
                <<"429">> => #{description => <<"Provider rate limited">>},
                <<"501">> => #{description => <<"Unsupported provider (standard APNs)">>},
                <<"502">> => #{description => <<"Provider delivery error">>},
                <<"503">> => #{description => <<"Provider not configured">>},
                <<"504">> => #{description => <<"Provider delivery timeout">>}
            }
        }
    },
    [
        trails:trail(CollectionRoute, ?MODULE, [], CollectionMeta),
        trails:trail(DeviceRoute, ?MODULE, [], DeviceMeta)
    ].

init(#{method := <<"POST">>} = Req0, State) ->
    case notifier_api:authorize(Req0) of
        {halt, Req} -> {ok, Req, State};
        ok -> {ok, handle(Req0), State}
    end;
init(Req, State) ->
    {ok, notifier_api:error_reply(405, method_not_allowed, <<"use POST">>, Req), State}.

handle(Req0) ->
    DeviceId = cowboy_req:binding(device_id, Req0, undefined),
    case notifier_api:read_json(Req0) of
        {error, Msg, Req} ->
            notifier_api:error_reply(400, invalid_request, Msg, Req);
        {ok, Json, Req} ->
            case parse_request(DeviceId, Json) of
                {ok, Event} when DeviceId =:= undefined ->
                    submit_collection(Event, is_sync(Req), Req);
                {ok, Event} ->
                    deliver_device_sync(Event, Req);
                {error, unsupported_apns, Msg} ->
                    notifier_api:error_reply(501, unsupported_provider, Msg, Req);
                {error, _Code, Msg} when DeviceId =:= undefined ->
                    notifier_api:error_reply(400, invalid_event, Msg, Req);
                {error, _Code, Msg} ->
                    notifier_api:error_reply(400, invalid_payload, Msg, Req)
            end
    end.

%% @doc Parse and validate a canonical notification request (collection or device-specific).
-spec parse_request(undefined | binary(), term()) ->
    {ok, notifier_event:event()} | {error, atom(), binary()}.
parse_request(DeviceId, Json) ->
    case normalize(DeviceId, Json) of
        {ok, RawEvent} ->
            case notifier_event:parse(RawEvent) of
                {ok, Event} -> {ok, Event};
                {error, Msg} -> {error, invalid_payload, Msg}
            end;
        {error, _, _} = Err ->
            Err
    end.

%% @doc Normalize a canonical public notification payload into a `notifier_event:parse/1' map.
-spec normalize(undefined | binary(), term()) ->
    {ok, map()} | {error, atom(), binary()}.
normalize(DeviceId, _Json) when
    DeviceId =/= undefined,
    (not is_binary(DeviceId) orelse DeviceId =:= <<>> orelse byte_size(DeviceId) > ?MAX_TOKEN_BYTES)
->
    {error, invalid_device_id, <<"device_id must be a non-empty string up to 4096 bytes">>};
normalize(_DeviceId, Json) when not is_map(Json) ->
    {error, invalid_payload, <<"request body must be a JSON object">>};
normalize(DeviceId, Json) ->
    try
        {ok, do_normalize(DeviceId, Json)}
    catch
        throw:{reject, Code, Msg} -> {error, Code, Msg}
    end.

%% @doc Map a `notifier_dispatch:outcome()' to HTTP status, error code, and message.
%% Only permanently dead tokens (`unregistered', `invalid_token') return 410.
-spec outcome_to_status(notifier_dispatch:outcome()) -> {cowboy:http_status(), atom(), binary()}.
outcome_to_status(ok) ->
    {200, ok, <<"delivered">>};
outcome_to_status({dead, unregistered, _}) ->
    {410, device_not_registered, <<"device token is unregistered">>};
outcome_to_status({dead, invalid_token, _}) ->
    {410, device_not_registered, <<"device token is invalid">>};
outcome_to_status({failed, invalid_payload, _}) ->
    {400, invalid_payload, <<"provider rejected payload">>};
outcome_to_status({failed, not_configured, _}) ->
    {503, provider_not_configured, <<"provider is not configured">>};
outcome_to_status({failed, auth_error, _}) ->
    {502, provider_auth_error, <<"provider authentication failed">>};
outcome_to_status({failed, rate_limited, _}) ->
    {429, rate_limited, <<"provider rate limit exceeded">>};
outcome_to_status({failed, timeout, _}) ->
    {504, delivery_timeout, <<"provider delivery timed out">>};
outcome_to_status({failed, _, _}) ->
    {502, delivery_failed, <<"provider delivery failed">>}.

%% -------------------------------------------------------------------
%% Delivery helpers
%% -------------------------------------------------------------------

subject_of_sync_rows(Results) ->
    [result_row(T, O) || {T, O} <- Results].

submit_collection(Event, false, Req) ->
    case notifier_dispatch:submit(Event) of
        {ok, Accepted} -> notifier_api:reply(202, Accepted, Req);
        {error, Reason} -> no_targets(Reason, Req)
    end;
submit_collection(Event, true, Req) ->
    case notifier_dispatch:submit_sync(Event) of
        {ok, #{id := Id, results := Results}} ->
            notifier_api:reply(
                200,
                #{
                    id => Id,
                    success => lists:all(fun({_, O}) -> O =:= ok end, Results),
                    results => subject_of_sync_rows(Results)
                },
                Req
            );
        {error, Reason} ->
            no_targets(Reason, Req)
    end.

deliver_device_sync(#{id := Id} = Event, Req) ->
    case notifier_dispatch:submit_sync(Event) of
        {ok, #{results := [{_Target, ok}]}} ->
            notifier_api:reply(200, #{id => Id, status => ok}, Req);
        {ok, #{results := [{_Target, Outcome}]}} ->
            {Status, Code, Msg} = outcome_to_status(Outcome),
            ?LOG_WARNING(#{
                what => notification_device_delivery_failed,
                event_id => Id,
                status => Status,
                code => Code,
                token => <<"***">>
            }),
            notifier_api:error_reply(Status, Code, Msg, Req);
        {error, token_store_unavailable} ->
            no_targets(token_store_unavailable, Req);
        {error, Reason} ->
            ?LOG_WARNING(#{what => notification_device_dispatch_error, event_id => Id, reason => Reason}),
            notifier_api:error_reply(500, internal_error, <<"dispatch failed">>, Req)
    end.

result_row(#{token := Token, provider := Provider}, Outcome) ->
    Base = #{token => Token, provider => Provider, status => notifier_dispatch:status_of(Outcome)},
    case Outcome of
        {_, _, Detail} when is_binary(Detail), byte_size(Detail) =< 512 -> Base#{detail => Detail};
        {_, _, Detail} when is_atom(Detail) -> Base#{detail => Detail};
        _ -> Base
    end.

no_targets(token_store_disabled, Req) ->
    notifier_api:error_reply(
        409,
        token_store_disabled,
        <<"user_ids need TOKEN_STORE=postgres; send explicit tokens instead">>,
        Req
    );
no_targets(token_store_unavailable, Req) ->
    notifier_api:error_reply(503, token_store_unavailable, <<"token store unavailable; retry later">>, Req);
no_targets(no_targets, Req) ->
    notifier_api:error_reply(404, no_targets, <<"no registered device for the given recipients">>, Req).

is_sync(Req) ->
    case lists:keyfind(<<"sync">>, 1, cowboy_req:parse_qs(Req)) of
        {_, V} when V =:= <<"true">>; V =:= <<"1">>; V =:= true -> true;
        _ -> false
    end.

%% -------------------------------------------------------------------
%% Normalization helpers
%% -------------------------------------------------------------------

do_normalize(DeviceId, Json) ->
    ok = validate_known_keys(Json),
    ok = validate_native_options(Json),
    Service = parse_service(DeviceId, maps:get(<<"service">>, Json, null)),
    {Notification, AlertData} = parse_alert(maps:get(<<"alert">>, Json, null)),
    BodyData = parse_data(maps:get(<<"data">>, Json, null)),
    HasAlert = maps:is_key(<<"alert">>, Json) andalso maps:get(<<"alert">>, Json) =/= null,
    HasData = maps:is_key(<<"data">>, Json) andalso maps:get(<<"data">>, Json) =/= null,
    Type = resolve_type(maps:get(<<"type">>, Json, null), Service, HasAlert, HasData),
    case {HasAlert, HasData, Type} of
        {false, false, <<"voip">>} -> ok;
        {false, false, <<"data">>} -> ok;
        {false, false, _} -> reject(invalid_payload, <<"payload must contain alert or data">>);
        _ -> ok
    end,
    MergedData = maps:merge(AlertData, BodyData),
    {Tokens, Providers} = resolve_recipients(DeviceId, Service, Type, Json),
    M0 = #{
        <<"type">> => Type,
        <<"data">> => MergedData
    },
    M1 =
        case map_size(Notification) of
            0 -> M0;
            _ -> M0#{<<"notification">> => Notification}
        end,
    M2 = maybe_put(<<"tokens">>, Tokens, M1),
    M3 = maybe_put(<<"providers">>, Providers, M2),
    M4 = copy_recipient_fields(DeviceId, Json, M3),
    copy_common_fields(Json, M4).

%% Every field the documented schema (and MongooseIM's native payload)
%% knows. Anything else used to be dropped silently, e.g. `ttl' or
%% `notification' sent instead of `time_to_live' / `alert', so the sender
%% believed it had set something. The device route keeps the recipient
%% keys here so its own, more specific error for them still applies.
-define(KNOWN_KEYS, [
    <<"service">>,
    <<"id">>,
    <<"type">>,
    <<"alert">>,
    <<"data">>,
    <<"priority">>,
    <<"time_to_live">>,
    <<"collapse_key">>,
    <<"providers">>,
    <<"mode">>,
    <<"topic">>,
    <<"mutable_content">>,
    <<"user_id">>,
    <<"user_ids">>,
    <<"tokens">>,
    <<"exclude_device_ids">>
]).

validate_known_keys(Json) ->
    case [K || K <- maps:keys(Json), not lists:member(K, ?KNOWN_KEYS)] of
        [] ->
            ok;
        Unknown ->
            Shown = [key_hint(K) || K <- lists:sublist(lists:sort(Unknown), 5)],
            reject(
                invalid_payload,
                iolist_to_binary([<<"unsupported field(s): ">>, lists:join(<<", ">>, Shown)])
            )
    end.

key_hint(<<"ttl">>) -> <<"ttl (use time_to_live)">>;
key_hint(<<"notification">>) -> <<"notification (use alert)">>;
key_hint(K) when byte_size(K) =< 64 -> K;
key_hint(K) -> <<(utf8_prefix(K, 64))/binary, "...">>.

%% At most N bytes, never ending inside a multi-byte character.
utf8_prefix(K, N) ->
    case unicode:characters_to_binary(binary:part(K, 0, N), utf8, utf8) of
        B when is_binary(B) -> B;
        {incomplete, B, _} -> B;
        {error, B, _} -> B
    end.

validate_native_options(Json) ->
    case maps:get(<<"mode">>, Json, null) of
        null -> ok;
        M when is_binary(M), M =/= <<>> -> ok;
        _ -> reject(invalid_payload, <<"mode must be a non-empty string">>)
    end,
    case maps:get(<<"topic">>, Json, null) of
        null -> ok;
        T when is_binary(T) -> ok;
        _ -> reject(invalid_payload, <<"topic must be a string">>)
    end,
    case maps:get(<<"mutable_content">>, Json, null) of
        null -> ok;
        MC when is_boolean(MC) -> ok;
        _ -> reject(invalid_payload, <<"mutable_content must be a boolean">>)
    end.

parse_service(DeviceId, null) when DeviceId =/= undefined ->
    reject(invalid_service, <<"service is required for device-specific requests">>);
parse_service(_DeviceId, null) ->
    undefined;
parse_service(_DeviceId, <<"fcm">>) ->
    <<"fcm">>;
parse_service(_DeviceId, <<"apns_voip">>) ->
    <<"apns_voip">>;
parse_service(_DeviceId, <<"apns">>) ->
    reject(
        unsupported_apns,
        <<"APNs alert/background notifications are not supported; use fcm or apns_voip">>
    );
parse_service(_DeviceId, _) ->
    reject(invalid_service, <<"service must be fcm, apns_voip, or apns">>).

resolve_type(null, <<"apns_voip">>, _HasAlert, _HasData) ->
    <<"voip">>;
resolve_type(null, _Service, true, _HasData) ->
    <<"notification">>;
resolve_type(null, _Service, false, true) ->
    <<"data">>;
resolve_type(null, _Service, false, false) ->
    <<"notification">>;
resolve_type(Type, _Service, _HasAlert, _HasData) when is_binary(Type) ->
    Type;
resolve_type(_, _Service, _HasAlert, _HasData) ->
    reject(invalid_payload, <<"type must be a string">>).

parse_alert(null) ->
    {#{}, #{}};
parse_alert(Alert) when is_map(Alert) ->
    Title = maps:get(<<"title">>, Alert, null),
    Body = maps:get(<<"body">>, Alert, null),
    Image = maps:get(<<"image">>, Alert, null),
    Sound = maps:get(<<"sound">>, Alert, null),
    Badge = maps:get(<<"badge">>, Alert, null),
    Tag = maps:get(<<"tag">>, Alert, null),
    ClickAction = maps:get(<<"click_action">>, Alert, null),
    case
        {
            is_opt_bin(Title),
            is_opt_bin(Body),
            is_opt_bin(Image),
            is_opt_bin(Sound),
            is_opt_badge(Badge),
            is_opt_bin(Tag),
            is_opt_bin(ClickAction)
        }
    of
        {true, true, true, true, true, true, true} ->
            N0 = maybe_put(<<"title">>, Title, #{}),
            N1 = maybe_put(<<"body">>, Body, N0),
            N2 = maybe_put(<<"image">>, Image, N1),
            N3 = maybe_put(<<"sound">>, Sound, N2),
            N4 = maybe_put(<<"badge">>, Badge, N3),
            D0 = maybe_put(<<"tag">>, Tag, #{}),
            D1 = maybe_put(<<"click_action">>, ClickAction, D0),
            {N4, D1};
        _ ->
            reject(invalid_payload, <<"alert fields have invalid types">>)
    end;
parse_alert(_) ->
    reject(invalid_payload, <<"alert must be a JSON object">>).

parse_data(null) ->
    #{};
parse_data(Data) when is_map(Data) ->
    Data;
parse_data(_) ->
    reject(invalid_payload, <<"data must be a JSON object">>).

resolve_recipients(DeviceId, Service, _Type, Json) when DeviceId =/= undefined ->
    Forbidden = [<<"tokens">>, <<"user_id">>, <<"user_ids">>, <<"exclude_device_ids">>],
    case lists:any(fun(K) -> maps:is_key(K, Json) andalso maps:get(K, Json) =/= null end, Forbidden) of
        true ->
            reject(
                invalid_payload,
                <<"device-specific requests cannot include tokens, user_id, user_ids, or exclude_device_ids">>
            );
        false ->
            ok
    end,
    Providers = resolve_providers(Service, maps:get(<<"providers">>, Json, null)),
    {[#{<<"token">> => DeviceId, <<"provider">> => Service}], Providers};
resolve_recipients(undefined, Service, _Type, Json) ->
    Providers = resolve_providers(Service, maps:get(<<"providers">>, Json, null)),
    Tokens =
        case maps:get(<<"tokens">>, Json, null) of
            null -> null;
            RawTokens when is_list(RawTokens) -> [normalize_token(T, Service) || T <- RawTokens];
            _ -> reject(invalid_payload, <<"tokens must be an array">>)
        end,
    {Tokens, Providers}.

resolve_providers(undefined, null) ->
    null;
resolve_providers(Service, null) ->
    [Service];
resolve_providers(undefined, RawProviders) ->
    RawProviders;
resolve_providers(Service, RawProviders) when is_list(RawProviders), RawProviders =/= [] ->
    case lists:usort(RawProviders) of
        [Service] ->
            RawProviders;
        _ ->
            reject(invalid_payload, <<"providers filter conflicts with top-level service">>)
    end;
resolve_providers(_Service, RawProviders) ->
    RawProviders.

normalize_token(T, undefined) when is_map(T) ->
    T;
normalize_token(T, Service) when is_map(T) ->
    case maps:get(<<"provider">>, T, null) of
        null ->
            T#{<<"provider">> => Service};
        Service ->
            T;
        _Other ->
            reject(invalid_payload, <<"token provider conflicts with top-level service">>)
    end;
normalize_token(T, _Service) ->
    T.

copy_recipient_fields(DeviceId, _Json, Map) when DeviceId =/= undefined ->
    Map;
copy_recipient_fields(undefined, Json, Map) ->
    lists:foldl(
        fun(Key, Acc) ->
            case maps:find(Key, Json) of
                {ok, V} -> Acc#{Key => V};
                error -> Acc
            end
        end,
        Map,
        [<<"user_id">>, <<"user_ids">>, <<"exclude_device_ids">>]
    ).

copy_common_fields(Json, Map0) ->
    Map1 =
        case maps:find(<<"time_to_live">>, Json) of
            {ok, Ttl} -> Map0#{<<"ttl">> => Ttl};
            error -> Map0
        end,
    lists:foldl(
        fun(Key, Acc) ->
            case maps:find(Key, Json) of
                {ok, V} -> Acc#{Key => V};
                error -> Acc
            end
        end,
        Map1,
        [<<"id">>, <<"priority">>, <<"collapse_key">>]
    ).

is_opt_bin(null) -> true;
is_opt_bin(V) when is_binary(V) -> true;
is_opt_bin(_) -> false.

is_opt_badge(null) -> true;
is_opt_badge(B) when is_integer(B), B >= 0 -> true;
is_opt_badge(_) -> false.

maybe_put(_K, null, M) -> M;
maybe_put(K, V, M) -> M#{K => V}.

-spec reject(atom(), binary()) -> no_return().
reject(Code, Msg) -> throw({reject, Code, Msg}).
