%%%----------------------------------------------------------------------
%%% File    : rdbms_pgsql.erl
%%% Author  : Jaspreet
%%% Purpose : PostgreSQL driver layer wrapping epgsql
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% PostgreSQL driver layer — wraps `epgsql' and normalises its return
%%% values into a unified `rdbms_result()' type.
%%%
%%% epgsql return shapes (input):
%%% <ul>
%%%   <li>`{ok, Count}' — plain DML (no RETURNING)</li>
%%%   <li>`{ok, Count, Cols, Rows}' — DML + RETURNING clause</li>
%%%   <li>`{ok, Cols, Rows}' — SELECT</li>
%%%   <li>`{error, #error{}}' — driver error</li>
%%% </ul>
%%%
%%% Normalised shapes (output):
%%% <ul>
%%%   <li>`{updated, Count}' — plain DML</li>
%%%   <li>`{updated, Count, Rows}' — DML + RETURNING</li>
%%%   <li>`{selected, Rows}' — SELECT</li>
%%%   <li>`{error, duplicate_key}' — unique constraint violation
%%%       (SQLSTATE 23505)</li>
%%%   <li>`{error, Reason}' — any other error</li>
%%% </ul>
%%% @end
-module(rdbms_pgsql).

-export([connect/1, disconnect/1, query/3, squery/2, transaction/2]).

-type rdbms_result() :: rdbms:rdbms_result().

%% -------------------------------------------------------------------
%% Connection management
%% -------------------------------------------------------------------

%% @doc Open a new PostgreSQL connection.
%%
%% Connection options are taken from a proplist with the same shape as
%% the `postgres' application environment key.  Missing keys fall back
%% to safe defaults (`localhost:5432', user `postgres').
%%
%% @param Opts Proplist of connection options
%%             (`host', `port', `username', `password', `database', `ssl').
%% @returns `{ok, Connection}' or `{error, Reason}'.
%% @end
-spec connect(proplists:proplist()) -> {ok, epgsql:connection()} | {error, term()}.
connect(Opts) ->
    epgsql:connect(#{
        host => to_str(proplists:get_value(host, Opts, "localhost")),
        port => to_int(proplists:get_value(port, Opts, 5432)),
        username => to_str(proplists:get_value(username, Opts, "postgres")),
        password => to_str(proplists:get_value(password, Opts, "")),
        database => to_str(proplists:get_value(database, Opts, "notifier")),
        ssl => proplists:get_value(ssl, Opts, false),
        timeout => 10000
    }).

%% @doc Close a PostgreSQL connection.
%%
%% Wraps `epgsql:close/1' in `catch' so callers don't have to worry
%% about a connection that has already died.
%%
%% @param Conn The epgsql connection to close.
%% @returns `ok' (always).
%% @end
-spec disconnect(epgsql:connection()) -> ok.
disconnect(Conn) ->
    try
        epgsql:close(Conn)
    catch
        _:_ -> ok
    end,
    ok.

%% -------------------------------------------------------------------
%% Query execution
%% -------------------------------------------------------------------

%% @doc Run a parameterised query and normalise the result.
%%
%% @param Conn   The epgsql connection.
%% @param SQL    SQL with `$1', `$2'... placeholders.
%% @param Params Bind parameters matching the placeholders.
%% @returns A normalised `rdbms_result()'.
%% @end
-spec query(epgsql:connection(), iodata(), [term()]) -> rdbms_result().
query(Conn, SQL, Params) ->
    to_rdbms(epgsql:equery(Conn, SQL, Params)).

%% @doc Run a simple (non-parameterised) statement.
%%
%% Used for DDL and transaction control (`BEGIN', `COMMIT', `ROLLBACK').
%% The raw epgsql result is returned unchanged.
%%
%% @param Conn The epgsql connection.
%% @param SQL  The SQL statement (iodata).
%% @returns The raw epgsql result.
%% @end
-spec squery(epgsql:connection(), iodata()) -> term().
squery(Conn, SQL) ->
    epgsql:squery(Conn, SQL).

%% -------------------------------------------------------------------
%% Transaction
%% -------------------------------------------------------------------

%% @doc Run `Fun(Conn)' inside a BEGIN/COMMIT block.
%%
%% `Fun' should return its result directly on success.  To abort and
%% trigger a ROLLBACK, `Fun' returns `{rollback, Reason}' — this is
%% preferred over `throw' because it avoids the stacktrace cost on the
%% common conflict path.  Throws are still caught for compatibility;
%% unexpected exceptions are re-raised after rolling back.
%%
%% @param Conn The epgsql connection.
%% @param Fun  Function of arity 1 taking the connection.
%% @returns `{ok, T}' on COMMIT, or `{error, Reason}' on ROLLBACK.
%% @end
-spec transaction(epgsql:connection(), fun((epgsql:connection()) -> T)) ->
    {ok, T} | {error, term()}.
transaction(Conn, Fun) ->
    _ = squery(Conn, "BEGIN"),
    try
        case Fun(Conn) of
            {rollback, RollbackReason} ->
                _ = squery(Conn, "ROLLBACK"),
                {error, RollbackReason};
            Result ->
                _ = squery(Conn, "COMMIT"),
                {ok, Result}
        end
    catch
        throw:Reason ->
            _ = squery(Conn, "ROLLBACK"),
            {error, Reason};
        Class:Reason:Stack ->
            _ = squery(Conn, "ROLLBACK"),
            erlang:raise(Class, Reason, Stack)
    end.

%% -------------------------------------------------------------------
%% Internal — epgsql result normalisation
%% -------------------------------------------------------------------

%% @private
%% Translate the various epgsql return shapes into a uniform
%% `rdbms_result()'.  Unique-key violations get a stable atom so callers
%% don't have to pattern-match on PostgreSQL error tuples.
-spec to_rdbms(term()) -> rdbms_result().
to_rdbms({ok, Count}) when is_integer(Count) ->
    {updated, Count};
to_rdbms({ok, Count, _Cols, Rows}) when is_integer(Count) ->
    {updated, Count, Rows};
to_rdbms({ok, _Cols, Rows}) ->
    {selected, Rows};
to_rdbms({error, {error, error, <<"23505">>, _, _, _}}) ->
    {error, duplicate_key};
to_rdbms({error, Reason}) ->
    {error, Reason}.

%% -------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------

%% @private
to_str(V) when is_binary(V) -> binary_to_list(V);
to_str(V) when is_list(V) -> V;
to_str(V) when is_atom(V) -> atom_to_list(V).

%% @private
to_int(V) when is_list(V) -> list_to_integer(V);
to_int(V) when is_integer(V) -> V.
