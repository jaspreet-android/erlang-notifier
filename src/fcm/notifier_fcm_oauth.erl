%%%----------------------------------------------------------------------
%%% File    : notifier_fcm_oauth.erl
%%% Author  : Jaspreet
%%% Purpose : Caches a Google OAuth 2.0 access token for the FCM HTTP v1 API
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Caches a Google OAuth 2.0 access token for the FCM HTTP v1 API.
%%%
%%% Signs an RS256 JWT with the service account's private key,
%%% exchanges it at `https://oauth2.googleapis.com/token', and serves
%%% the cached access token until it is within 60 s of expiry (lazy
%%% refresh: an idle service makes no network calls).
%%% {@link invalidate/0} drops the cache, used when FCM answers 401.
%%%
%%% Boots without credentials (degraded): {@link get_token/0} then
%%% returns `{error, not_configured}' and FCM deliveries are reported
%%% as `not_configured' instead of crashing the node.
%%% @end
-module(notifier_fcm_oauth).
-behaviour(gen_server).

-include("notifier.hrl").

-export([start_link/0, get_token/0, project_id/0, invalidate/0, configured/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TOKEN_URL, "https://oauth2.googleapis.com/token").
-define(SCOPE, <<"https://www.googleapis.com/auth/firebase.messaging">>).
-define(GRANT_TYPE, <<"urn:ietf:params:oauth:grant-type:jwt-bearer">>).
-define(REFRESH_BEFORE_EXPIRY_S, 60).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc A valid access token, minting one when needed.
-spec get_token() -> {ok, binary()} | {error, term()}.
get_token() ->
    gen_server:call(?MODULE, get_token, 15000).

%% @doc The Firebase project id (from the service account, or `FCM_PROJECT_ID').
-spec project_id() -> binary() | undefined.
project_id() ->
    gen_server:call(?MODULE, project_id).

%% @doc Forget the cached access token so the next call mints a new one.
-spec invalidate() -> ok.
invalidate() ->
    gen_server:cast(?MODULE, invalidate).

%% @doc True when a service account was loaded.
-spec configured() -> boolean().
configured() ->
    gen_server:call(?MODULE, configured).

%% -------------------------------------------------------------------

init([]) ->
    Configured = notifier_config:get(fcm_project_id),
    case load_service_account() of
        {ok, SA} ->
            ProjectId =
                case Configured of
                    <<>> -> maps:get(<<"project_id">>, SA, undefined);
                    P -> P
                end,
            ?LOG_INFO(#{what => fcm_configured, project_id => ProjectId}),
            {ok, #{sa => SA, project_id => ProjectId, token => undefined, expires_at => 0}};
        {error, Reason} ->
            ?LOG_WARNING(#{what => fcm_not_configured, reason => Reason}),
            {ok, #{sa => undefined, project_id => undefined, token => undefined, expires_at => 0}}
    end.

handle_call(get_token, _From, #{sa := undefined} = S) ->
    {reply, {error, not_configured}, S};
handle_call(get_token, _From, #{token := T, expires_at := Exp} = S) when is_binary(T) ->
    case Exp - erlang:system_time(second) > ?REFRESH_BEFORE_EXPIRY_S of
        true -> {reply, {ok, T}, S};
        false -> refresh(S)
    end;
handle_call(get_token, _From, S) ->
    refresh(S);
handle_call(project_id, _From, #{project_id := P} = S) ->
    {reply, P, S};
handle_call(configured, _From, #{sa := SA} = S) ->
    {reply, SA =/= undefined, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(invalidate, S) -> {noreply, S#{token := undefined, expires_at := 0}};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(_Info, S) -> {noreply, S}.

%% -------------------------------------------------------------------

refresh(#{sa := SA} = S) ->
    case mint_token(SA) of
        {ok, Token, ExpiresIn} ->
            {reply, {ok, Token}, S#{token := Token, expires_at := erlang:system_time(second) + ExpiresIn}};
        {error, Reason} = Err ->
            ?LOG_ERROR(#{what => fcm_oauth_mint_failed, reason => Reason}),
            {reply, Err, S}
    end.

mint_token(SA) ->
    Now = erlang:system_time(second),
    Claims = #{
        iss => maps:get(<<"client_email">>, SA),
        scope => ?SCOPE,
        aud => list_to_binary(?TOKEN_URL),
        iat => Now,
        exp => Now + 3600
    },
    JWT = jwerl:sign(Claims, rs256, maps:get(<<"private_key">>, SA)),
    Body = uri_string:compose_query([{<<"grant_type">>, ?GRANT_TYPE}, {<<"assertion">>, JWT}]),
    case notifier_httpc:post(?TOKEN_URL, [], "application/x-www-form-urlencoded", Body) of
        {ok, {200, _, RespBody}} ->
            case jsx:decode(RespBody, [return_maps]) of
                #{<<"access_token">> := T, <<"expires_in">> := E} -> {ok, T, E};
                Other -> {error, {unexpected_token_response, Other}}
            end;
        {ok, {Code, _, RespBody}} ->
            {error, {http_error, Code, RespBody}};
        {error, Reason} ->
            {error, Reason}
    end.

load_service_account() ->
    case notifier_config:get(fcm_service_account_json) of
        "" ->
            {error, no_service_account_path};
        Path ->
            case file:read_file(Path) of
                {ok, Bin} ->
                    try jsx:decode(Bin, [return_maps]) of
                        #{<<"client_email">> := _, <<"private_key">> := _} = SA -> {ok, SA};
                        _ -> {error, {invalid_service_account, Path}}
                    catch
                        _:_ -> {error, {invalid_json, Path}}
                    end;
                {error, Reason} ->
                    {error, {read_failed, Path, Reason}}
            end
    end.
