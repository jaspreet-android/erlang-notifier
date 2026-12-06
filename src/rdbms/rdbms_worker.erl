%%%----------------------------------------------------------------------
%%% File    : rdbms_worker.erl
%%% Author  : Jaspreet
%%% Purpose : Poolboy worker holding a single persistent PostgreSQL connection
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Poolboy worker that holds a single persistent PostgreSQL connection.
%%%
%%% Delegates all connection management and result normalisation to
%%% {@link rdbms_pgsql}.  Connection parameters are taken from the
%%% `Args' proplist passed by poolboy at startup (which `erlang_notifier_sup'
%%% derives from the `postgres' application env key).
%%%
%%% Supported call types:
%%% <ul>
%%%   <li>`{query, SQL, Params}' — parameterised query via
%%%       `rdbms_pgsql:query/3'; returns a normalised `rdbms_result()'.</li>
%%%   <li>`{squery, SQL}' — simple query (DDL, transaction control).</li>
%%%   <li>`{transaction, Fun}' — runs `Fun(Conn)' inside a
%%%       BEGIN/COMMIT block via `rdbms_pgsql:transaction/2'.</li>
%%% </ul>
%%%
%%% The worker traps exits and `terminate/2' closes the connection.
%%% A connection-loss `EXIT' triggers a worker stop, which poolboy
%%% replaces with a fresh worker — natural reconnect.
%%% @end
-module(rdbms_worker).
-behaviour(gen_server).
-behaviour(poolboy_worker).

-include("notifier.hrl").

-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {conn :: epgsql:connection()}).
-opaque state() :: #state{}.
-export_type([state/0]).

%% -------------------------------------------------------------------
%% Poolboy entry point
%% -------------------------------------------------------------------

%% @doc Start and link a worker process.
%%
%% Called by poolboy for each worker slot in the pool.
%%
%% @param Args Proplist of epgsql connection options.
%% @returns `{ok, Pid}' on success, or `{error, Reason}' on failure
%%          (typically a refused PostgreSQL connection).
%% @end
-spec start_link(proplists:proplist()) -> {ok, pid()} | {error, term()}.
start_link(Args) ->
    gen_server:start_link(?MODULE, Args, []).

%% -------------------------------------------------------------------
%% gen_server callbacks
%% -------------------------------------------------------------------

%% @private
-spec init(proplists:proplist()) -> {ok, state()} | {stop, term()}.
init(Args) ->
    process_flag(trap_exit, true),
    case rdbms_pgsql:connect(Args) of
        {ok, Conn} ->
            {ok, #state{conn = Conn}};
        {error, Reason} ->
            ?LOG_ERROR(#{what => rdbms_connect_failed, reason => Reason}),
            {stop, Reason}
    end.

%% @private
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call({query, SQL, Params}, _From, #state{conn = Conn} = State) ->
    {reply, rdbms_pgsql:query(Conn, SQL, Params), State};
handle_call({squery, SQL}, _From, #state{conn = Conn} = State) ->
    {reply, rdbms_pgsql:squery(Conn, SQL), State};
handle_call({transaction, Fun}, _From, #state{conn = Conn} = State) ->
    {reply, rdbms_pgsql:transaction(Conn, Fun), State};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

%% @private
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) -> {noreply, State}.

%% @private
%% PostgreSQL connection went away — stop so poolboy replaces us.
-spec handle_info(term(), state()) -> {noreply, state()} | {stop, term(), state()}.
handle_info({'EXIT', Conn, Reason}, #state{conn = Conn} = State) ->
    ?LOG_WARNING(#{what => rdbms_connection_lost, reason => Reason}),
    {stop, Reason, State};
handle_info(_Info, State) ->
    {noreply, State}.

%% @private
-spec terminate(term(), state()) -> ok.
terminate(_Reason, #state{conn = Conn}) ->
    rdbms_pgsql:disconnect(Conn),
    ok.
