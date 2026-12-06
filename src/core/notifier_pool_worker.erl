%%%----------------------------------------------------------------------
%%% File    : notifier_pool_worker.erl
%%% Author  : Jaspreet
%%% Purpose : Stateless pool worker for event delivery
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc Stateless pool worker: `{deliver, Event, Target}' casts run
%%% {@link notifier_dispatch:deliver/2}, which never raises.
-module(notifier_pool_worker).
-behaviour(gen_server).

-export([start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link(?MODULE, [], []).

init([]) -> {ok, #{}}.

handle_call(_Req, _From, State) -> {reply, {error, unknown_call}, State}.

handle_cast({deliver, Event, Target}, State) ->
    _ = notifier_dispatch:deliver(Event, Target),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) -> {noreply, State}.
