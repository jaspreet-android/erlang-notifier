%%%----------------------------------------------------------------------
%%% File    : notifier_token_handler.erl
%%% Author  : Jaspreet
%%% Purpose : Device-token registration handler
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Device-token registration (needs `TOKEN_STORE=postgres', else 503).
%%%
%%% <ul>
%%%   <li>`POST /v1/tokens' — register or refresh a token:<br/>
%%%       `{"user_id", "token", "provider": "fcm"|"apns_voip",
%%%         "platform", "device_id", "app_version", "voip_token"}'.<br/>
%%%       `voip_token' is a convenience for iOS apps registering their
%%%       FCM and PushKit tokens in one call (stored as two rows).</li>
%%%   <li>`DELETE /v1/tokens' — `{"user_id", "token"}' (logout).</li>
%%% </ul>
%%%
%%% These endpoints trust the caller about `user_id': expose them only
%%% behind your own authenticated backend, or set `API_KEY'.
%%% @end
-module(notifier_token_handler).
-behaviour(cowboy_handler).
-behaviour(trails_handler).

-include("notifier.hrl").

-export([init/2, trails/0]).

trails() ->
    Register = #{
        type => object,
        required => [user_id, token],
        properties => #{
            user_id => #{type => string},
            token => #{type => string},
            provider => #{type => string, enum => [fcm, apns_voip], default => fcm},
            platform => #{type => string, enum => [android, ios, web, unknown], default => unknown},
            device_id => #{
                type => string,
                description => <<"Stable per-install id; replaces older tokens of the same device">>
            },
            app_version => #{type => string},
            voip_token => #{type => string, description => <<"Optional PushKit token registered alongside">>}
        }
    },
    Unregister = #{
        type => object,
        required => [user_id, token],
        properties => #{user_id => #{type => string}, token => #{type => string}}
    },
    Meta = #{
        post => #{
            tags => [<<"Tokens">>],
            description => <<"Register or refresh a device token">>,
            requestBody => #{required => true, content => #{'application/json' => #{schema => Register}}},
            responses => #{
                <<"204">> => #{description => <<"Registered">>},
                <<"400">> => #{description => <<"Invalid request">>},
                <<"503">> => #{description => <<"Token store disabled">>}
            }
        },
        delete => #{
            tags => [<<"Tokens">>],
            description => <<"Remove a user's device token">>,
            requestBody => #{required => true, content => #{'application/json' => #{schema => Unregister}}},
            responses => #{<<"204">> => #{description => <<"Removed (or was absent)">>}}
        }
    },
    [trails:trail("/v1/tokens", ?MODULE, [], Meta)].

init(#{method := Method} = Req0, State) when Method =:= <<"POST">>; Method =:= <<"DELETE">> ->
    Req =
        case notifier_api:authorize(Req0) of
            {halt, R} ->
                R;
            ok ->
                case notifier_token_store:enabled() of
                    false ->
                        notifier_api:error_reply(
                            503,
                            token_store_disabled,
                            <<"set TOKEN_STORE=postgres to store device tokens">>,
                            Req0
                        );
                    true ->
                        with_body(Method, Req0)
                end
        end,
    {ok, Req, State};
init(Req, State) ->
    {ok, notifier_api:error_reply(405, method_not_allowed, <<"use POST or DELETE">>, Req), State}.

with_body(Method, Req0) ->
    case notifier_api:read_json(Req0) of
        {error, Msg, Req} -> notifier_api:error_reply(400, invalid_request, Msg, Req);
        {ok, Json, Req} when is_map(Json) -> handle(Method, Json, Req);
        {ok, _, Req} -> notifier_api:error_reply(400, invalid_request, <<"body must be a JSON object">>, Req)
    end.

handle(<<"POST">>, Json, Req) ->
    case registrations(Json) of
        {error, Msg} ->
            notifier_api:error_reply(400, invalid_request, Msg, Req);
        {ok, Regs} ->
            case first_error([notifier_token_store:register(R) || R <- Regs]) of
                ok ->
                    cowboy_req:reply(204, Req);
                {error, Reason} ->
                    ?LOG_ERROR(#{what => token_register_failed, reason => Reason}),
                    notifier_api:error_reply(500, storage_error, <<"could not store token">>, Req)
            end
    end;
handle(<<"DELETE">>, #{<<"user_id">> := U, <<"token">> := T}, Req) when
    is_binary(U), U =/= <<>>, is_binary(T), T =/= <<>>
->
    case notifier_token_store:unregister(U, T) of
        ok -> cowboy_req:reply(204, Req);
        {error, _} -> notifier_api:error_reply(500, storage_error, <<"could not delete token">>, Req)
    end;
handle(<<"DELETE">>, _, Req) ->
    notifier_api:error_reply(400, invalid_request, <<"user_id and token are required">>, Req).

registrations(#{<<"user_id">> := U, <<"token">> := T} = J) when
    is_binary(U), U =/= <<>>, is_binary(T), T =/= <<>>
->
    try
        Base = #{
            user_id => U,
            platform => str(J, <<"platform">>, <<"unknown">>),
            device_id => str(J, <<"device_id">>, undefined),
            app_version => str(J, <<"app_version">>, undefined)
        },
        Main = Base#{token => T, provider => provider(maps:get(<<"provider">>, J, <<"fcm">>))},
        case str(J, <<"voip_token">>, undefined) of
            undefined -> {ok, [Main]};
            Voip -> {ok, [Main, Base#{token => Voip, provider => apns_voip}]}
        end
    catch
        throw:{invalid, Msg} -> {error, Msg}
    end;
registrations(_) ->
    {error, <<"user_id and token are required non-empty strings">>}.

provider(<<"fcm">>) -> fcm;
provider(<<"apns_voip">>) -> apns_voip;
provider(_) -> throw({invalid, <<"provider must be fcm or apns_voip">>}).

str(J, K, Default) ->
    case maps:get(K, J, null) of
        null -> Default;
        V when is_binary(V), V =/= <<>>, byte_size(V) =< 4096 -> V;
        _ -> throw({invalid, <<K/binary, " must be a non-empty string">>})
    end.

first_error(Results) ->
    case [E || {error, _} = E <- Results] of
        [] -> ok;
        [E | _] -> E
    end.
