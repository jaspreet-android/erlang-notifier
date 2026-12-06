%%%----------------------------------------------------------------------
%%% File    : notifier_apns_auth.erl
%%% Author  : Jaspreet
%%% Purpose : Caches the ES256 provider JWT for Apple's APNs HTTP/2 API
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Caches the ES256 provider JWT for Apple's APNs HTTP/2 API.
%%%
%%% The JWT signed with the developer's Auth Key (`.p8') IS the bearer
%%% token. Apple: valid for at most 1 h, do not regenerate more than once
%%% per 20 min — so it is re-minted after 50 min, or immediately after
%%% {@link invalidate/0} (APNs `403 ExpiredProviderToken').
%%%
%%% Signed by hand rather than with `jwerl' because APNs requires the
%%% `kid' header, and JOSE ES256 wants the raw 64-byte R||S signature,
%%% not the DER `ECDSA-Sig-Value' that `public_key:sign/3' returns.
%%%
%%% Boots without credentials: {@link get_token/0} then returns
%%% `{error, not_configured}'.
%%% @end
-module(notifier_apns_auth).
-behaviour(gen_server).

-include("notifier.hrl").
-include_lib("public_key/include/public_key.hrl").

-export([start_link/0, get_token/0, topic/0, invalidate/0, configured/0]).
-export([sign_token/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TOKEN_TTL_S, 3000).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec get_token() -> {ok, binary()} | {error, not_configured}.
get_token() ->
    gen_server:call(?MODULE, get_token, 15000).

%% @doc The app bundle id (`APNS_TOPIC'); `.voip' is appended by the sender.
-spec topic() -> binary() | undefined.
topic() ->
    gen_server:call(?MODULE, topic).

-spec invalidate() -> ok.
invalidate() ->
    gen_server:cast(?MODULE, invalidate).

-spec configured() -> boolean().
configured() ->
    gen_server:call(?MODULE, configured).

%% -------------------------------------------------------------------

init([]) ->
    KeyId = notifier_config:get(apns_key_id),
    TeamId = notifier_config:get(apns_team_id),
    Topic =
        case notifier_config:get(apns_topic) of
            <<>> -> undefined;
            T -> T
        end,
    Base = #{key_id => KeyId, team_id => TeamId, topic => Topic, token => undefined, minted_at => 0},
    case load_key() of
        {ok, Key} when KeyId =/= <<>>, TeamId =/= <<>>, Topic =/= undefined ->
            ?LOG_INFO(#{
                what => apns_configured,
                topic => Topic,
                sandbox => notifier_config:get(apns_use_sandbox)
            }),
            {ok, Base#{key => Key}};
        {ok, _} ->
            ?LOG_WARNING(#{what => apns_not_configured, reason => missing_key_id_team_id_or_topic}),
            {ok, Base#{key => undefined}};
        {error, Reason} ->
            ?LOG_WARNING(#{what => apns_not_configured, reason => Reason}),
            {ok, Base#{key => undefined}}
    end.

handle_call(get_token, _From, #{key := undefined} = S) ->
    {reply, {error, not_configured}, S};
handle_call(get_token, _From, #{token := T, minted_at := At} = S) when is_binary(T) ->
    case erlang:system_time(second) - At < ?TOKEN_TTL_S of
        true -> {reply, {ok, T}, S};
        false -> mint(S)
    end;
handle_call(get_token, _From, S) ->
    mint(S);
handle_call(topic, _From, #{topic := T} = S) ->
    {reply, T, S};
handle_call(configured, _From, #{key := K} = S) ->
    {reply, K =/= undefined, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(invalidate, S) -> {noreply, S#{token := undefined}};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(_Info, S) -> {noreply, S}.

%% -------------------------------------------------------------------

mint(#{key := Key, key_id := KeyId, team_id := TeamId} = S) ->
    Now = erlang:system_time(second),
    Token = sign_token(Key, KeyId, TeamId, Now),
    {reply, {ok, Token}, S#{token := Token, minted_at := Now}}.

%% @doc Build and sign the provider JWT. Exported for tests.
-spec sign_token(term(), binary(), binary(), integer()) -> binary().
sign_token(Key, KeyId, TeamId, Now) ->
    Header = b64url(jsx:encode(#{alg => <<"ES256">>, kid => KeyId})),
    Claims = b64url(jsx:encode(#{iss => TeamId, iat => Now})),
    Input = <<Header/binary, ".", Claims/binary>>,
    Der = public_key:sign(Input, sha256, Key),
    #'ECDSA-Sig-Value'{r = R, s = S} = public_key:der_decode('ECDSA-Sig-Value', Der),
    <<Input/binary, ".", (b64url(<<R:256, S:256>>))/binary>>.

b64url(Bin) ->
    base64:encode(Bin, #{mode => urlsafe, padding => false}).

load_key() ->
    case notifier_config:get(apns_auth_key_p8) of
        "" ->
            {error, no_auth_key_path};
        Path ->
            case file:read_file(Path) of
                {ok, Pem} ->
                    try public_key:pem_decode(Pem) of
                        [Entry | _] -> {ok, public_key:pem_entry_decode(Entry)};
                        [] -> {error, {empty_pem, Path}}
                    catch
                        _:_ -> {error, {invalid_pem, Path}}
                    end;
                {error, Reason} ->
                    {error, {read_failed, Path, Reason}}
            end
    end.
