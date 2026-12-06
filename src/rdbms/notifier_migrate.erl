%%%----------------------------------------------------------------------
%%% File    : notifier_migrate.erl
%%% Author  : Jaspreet
%%% Purpose : Versioned SQL migrations
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Versioned SQL migrations.
%%%
%%% Applies every `priv/migrations/NNN_name.sql' not yet recorded in the
%%% `schema_migrations' table, in lexicographic order, all inside one
%%% transaction guarded by a transaction-scoped advisory lock — so
%%% several replicas booting at once never apply a migration twice, and
%%% a failing migration leaves the schema untouched.
%%%
%%% Crashes the boot on failure: starting on a half-migrated schema is
%%% worse than not starting.
%%% @end
-module(notifier_migrate).

-include("notifier.hrl").

-export([run/0]).

%% Arbitrary constant: "erlang-notifier migrations".
-define(LOCK_KEY, 7193205713).

-spec run() -> ok.
run() ->
    Dir = filename:join(code:priv_dir(?APP), "migrations"),
    Files = lists:sort(filelib:wildcard("*.sql", Dir)),
    Result = rdbms:transaction(fun(Conn) ->
        ok = expect_ok(
            rdbms_pgsql:squery(Conn, ["SELECT pg_advisory_xact_lock(", integer_to_list(?LOCK_KEY), ")"])
        ),
        ok = expect_ok(
            rdbms_pgsql:squery(
                Conn,
                "CREATE TABLE IF NOT EXISTS schema_migrations ("
                "  version TEXT PRIMARY KEY,"
                "  applied_at TIMESTAMPTZ NOT NULL DEFAULT now())"
            )
        ),
        {selected, Rows} = rdbms_pgsql:query(Conn, "SELECT version FROM schema_migrations", []),
        Applied = [V || {V} <- Rows],
        [apply_one(Conn, Dir, F) || F <- Files, not lists:member(list_to_binary(F), Applied)]
    end),
    case Result of
        {ok, []} ->
            ?LOG_INFO(#{what => migrations_up_to_date});
        {ok, New} ->
            ?LOG_INFO(#{what => migrations_applied, files => New});
        {error, Reason} ->
            ?LOG_ERROR(#{what => migrations_failed, reason => Reason}),
            error({migrations_failed, Reason})
    end,
    ok.

apply_one(Conn, Dir, File) ->
    {ok, SQL} = file:read_file(filename:join(Dir, File)),
    case expect_ok(rdbms_pgsql:squery(Conn, SQL)) of
        ok ->
            {updated, 1} = rdbms_pgsql:query(
                Conn,
                "INSERT INTO schema_migrations (version) VALUES ($1)",
                [list_to_binary(File)]
            ),
            list_to_binary(File);
        {error, Reason} ->
            throw({migration_failed, File, Reason})
    end.

%% `squery' returns one result per statement for multi-statement scripts.
expect_ok(Results) when is_list(Results) ->
    case [E || {error, _} = E <- Results] of
        [] -> ok;
        [E | _] -> E
    end;
expect_ok({error, _} = E) ->
    E;
expect_ok(_) ->
    ok.
