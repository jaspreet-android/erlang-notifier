%%%----------------------------------------------------------------------
%%% File    : notifier_token_db.erl
%%% Author  : Jaspreet
%%% Purpose : PostgreSQL persistence for device tokens
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% PostgreSQL persistence for device tokens (`device_tokens' table,
%%% see `priv/migrations/').
%%%
%%% Registration rules ({@link upsert/1}):
%%% <ul>
%%%   <li>A token belongs to one user at a time: registering it for a
%%%       user removes its rows under every other user (account switch
%%%       on the same handset), so pushes never reach a previous owner.</li>
%%%   <li>One token per (user, device, provider): when a `device_id' is
%%%       given, the same device's older token of the same provider is
%%%       removed (e.g. FCM rotated the token after a reinstall).</li>
%%% </ul>
%%%
%%% Lookups are capped at `TOKENS_PER_USER_LIMIT' rows per user and
%%% provider set; truncation is logged.
%%% @end
-module(notifier_token_db).

-include("notifier.hrl").

-export([upsert/1, list/2, delete/1, delete_for_user/2, mark_success/1]).

-spec upsert(notifier_token_store:registration()) -> ok | {error, term()}.
upsert(#{user_id := User, token := Token, provider := Provider} = Reg) ->
    ProviderBin = atom_to_binary(Provider),
    DeviceId = maps:get(device_id, Reg, undefined),
    Result = rdbms:transaction(fun(Conn) ->
        {updated, _} = rdbms_pgsql:query(
            Conn,
            "DELETE FROM device_tokens WHERE token = $1 AND user_id <> $2",
            [Token, User]
        ),
        _ =
            case DeviceId of
                undefined ->
                    ok;
                _ ->
                    {updated, _} = rdbms_pgsql:query(
                        Conn,
                        "DELETE FROM device_tokens "
                        "WHERE user_id = $1 AND device_id = $2 AND provider = $3 AND token <> $4",
                        [User, DeviceId, ProviderBin, Token]
                    )
            end,
        case
            rdbms_pgsql:query(
                Conn,
                "INSERT INTO device_tokens (user_id, token, provider, platform, device_id, app_version) "
                "VALUES ($1, $2, $3, $4, $5, $6) "
                "ON CONFLICT (user_id, token) DO UPDATE SET "
                "  provider = EXCLUDED.provider, platform = EXCLUDED.platform, "
                "  device_id = EXCLUDED.device_id, app_version = EXCLUDED.app_version, "
                "  updated_at = now()",
                [
                    User,
                    Token,
                    ProviderBin,
                    maps:get(platform, Reg, <<"unknown">>),
                    null(DeviceId),
                    null(maps:get(app_version, Reg, undefined))
                ]
            )
        of
            {updated, 1} -> ok;
            {error, Reason} -> {rollback, Reason}
        end
    end),
    case Result of
        {ok, ok} -> ok;
        {error, Reason} -> {error, Reason}
    end.

-spec list(binary(), [notifier_event:provider()]) -> [notifier_event:target()].
list(User, Providers) ->
    Limit = notifier_config:get(tokens_per_user_limit),
    SQL =
        "SELECT token, provider, platform, device_id FROM device_tokens "
        "WHERE user_id = $1 AND provider = ANY($2::text[]) "
        "ORDER BY updated_at DESC LIMIT $3",
    case rdbms:sql_query(SQL, [User, [atom_to_binary(P) || P <- Providers], Limit + 1]) of
        {selected, Rows} ->
            case length(Rows) > Limit of
                true -> ?LOG_WARNING(#{what => tokens_truncated, user_id => User, limit => Limit});
                false -> ok
            end,
            [
                #{token => T, provider => binary_to_existing_atom(P), platform => Pl, device_id => undef(D)}
             || {T, P, Pl, D} <- lists:sublist(Rows, Limit)
            ];
        {error, Reason} ->
            ?LOG_ERROR(#{what => token_lookup_failed, user_id => User, reason => Reason}),
            []
    end.

%% @doc Remove a dead token everywhere (best effort).
-spec delete(binary()) -> ok.
delete(Token) ->
    _ = rdbms:sql_query("DELETE FROM device_tokens WHERE token = $1", [Token]),
    ok.

%% @doc Remove one user's token (logout).
-spec delete_for_user(binary(), binary()) -> ok | {error, term()}.
delete_for_user(User, Token) ->
    case rdbms:sql_query("DELETE FROM device_tokens WHERE user_id = $1 AND token = $2", [User, Token]) of
        {updated, _} -> ok;
        {error, Reason} -> {error, Reason}
    end.

%% @doc Stamp `last_success' (best effort).
-spec mark_success(binary()) -> ok.
mark_success(Token) ->
    case rdbms:sql_query("UPDATE device_tokens SET last_success = now() WHERE token = $1", [Token]) of
        {error, Reason} -> ?LOG_WARNING(#{what => mark_success_failed, reason => Reason});
        _ -> ok
    end,
    ok.

null(undefined) -> null;
null(V) -> V.

undef(null) -> undefined;
undef(V) -> V.
