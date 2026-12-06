%%%----------------------------------------------------------------------
%%% File    : rdbms.erl
%%% Author  : Jaspreet
%%% Purpose : Public RDBMS API — thin facade over the poolboy / rdbms_worker
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Public RDBMS API — thin facade over the poolboy / `rdbms_worker'
%%% / `rdbms_pgsql' stack.
%%%
%%% All functions check out a connection from the `rdbms_pool' poolboy
%%% pool and execute synchronously in the caller's process via
%%% `gen_server:call/2'.
%%%
%%% Result types:
%%% <ul>
%%%   <li>`{selected, [tuple()]}' — rows from a SELECT</li>
%%%   <li>`{updated, non_neg_integer()}' — affected-row count from DML</li>
%%%   <li>`{updated, non_neg_integer(), [tuple()]}' — DML with RETURNING</li>
%%%   <li>`{error, duplicate_key}' — unique constraint violation
%%%       (PostgreSQL SQLSTATE 23505) translated to a stable atom</li>
%%%   <li>`{error, term()}' — any other driver error</li>
%%% </ul>
%%% @end
-module(rdbms).

-define(POOL, rdbms_pool).

-export([sql_query/1, sql_query/2, squery/1, transaction/1]).

-type rdbms_result() ::
    {selected, [tuple()]}
    | {updated, non_neg_integer()}
    | {updated, non_neg_integer(), [tuple()]}
    | {error, duplicate_key | term()}.

-export_type([rdbms_result/0]).

%% -------------------------------------------------------------------
%% Public API
%% -------------------------------------------------------------------

%% @doc Execute a parameterised SQL statement with no bind parameters.
%%
%% Equivalent to `sql_query(SQL, [])'.
%%
%% @param SQL The SQL statement (iodata).
%% @returns A normalised `rdbms_result()'.
%% @end
-spec sql_query(iodata()) -> rdbms_result().
sql_query(SQL) -> sql_query(SQL, []).

%% @doc Execute a parameterised SQL statement with bind parameters.
%%
%% The statement is sent through `epgsql:equery/3' and the result is
%% normalised into a uniform shape (see module doc).
%%
%% @param SQL    The SQL statement, with `$1', `$2'... placeholders.
%% @param Params A list of values matching the placeholders.
%% @returns A normalised `rdbms_result()'.
%% @end
-spec sql_query(iodata(), [term()]) -> rdbms_result().
sql_query(SQL, Params) ->
    poolboy:transaction(?POOL, fun(Worker) ->
        gen_server:call(Worker, {query, SQL, Params})
    end).

%% @doc Execute a simple (non-parameterised) SQL statement.
%%
%% Used for DDL (CREATE TABLE, CREATE INDEX, ...) where parameter
%% binding is not supported by the protocol.  The raw epgsql return
%% value is passed through unchanged so callers can pattern-match on
%% `[{ok, _}, {ok, _}, ...]' for multi-statement scripts.
%%
%% @param SQL The SQL statement (iodata).
%% @returns The raw epgsql result.
%% @end
-spec squery(iodata()) -> term().
squery(SQL) ->
    poolboy:transaction(?POOL, fun(Worker) ->
        gen_server:call(Worker, {squery, SQL})
    end).

%% @doc Run `Fun(Conn)' inside a single PostgreSQL transaction.
%%
%% `Fun' receives the raw epgsql connection.  Use
%% `rdbms_pgsql:query/3' inside the fun for normalised results.
%% Throwing any term inside `Fun' triggers a ROLLBACK; the thrown value
%% is returned as `{error, Reason}'.  Returning `{rollback, Reason}'
%% is preferred over throw — it avoids stacktrace cost for the common
%% conflict path.
%%
%% @param Fun Function of arity 1 taking the epgsql connection.
%% @returns `{ok, T}' on COMMIT (where `T' is `Fun's return value),
%%          or `{error, Reason}' on ROLLBACK.
%% @end
-spec transaction(fun((epgsql:connection()) -> T)) -> {ok, T} | {error, term()}.
transaction(Fun) ->
    poolboy:transaction(?POOL, fun(Worker) ->
        gen_server:call(Worker, {transaction, Fun})
    end).
