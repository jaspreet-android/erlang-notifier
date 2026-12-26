%%%----------------------------------------------------------------------
%%% File    : notifier_token_store.erl
%%% Author  : Jaspreet
%%% Purpose : Facade over the device-token store
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Facade over the device-token store.
%%%
%%% With `TOKEN_STORE=postgres' calls go to {@link notifier_token_db};
%%% with `TOKEN_STORE=none' (the default) there is no store: events
%%% must carry explicit `tokens', book-keeping calls are no-ops, and the
%%% registration endpoints answer 503.
%%% @end
-module(notifier_token_store).

-export([enabled/0, register/1, unregister/2, list/2, lookup/2, delete/1, mark_success/1]).

-type registration() :: #{
    user_id := binary(),
    token := binary(),
    provider := notifier_event:provider(),
    platform := binary(),
    device_id := binary() | undefined,
    app_version := binary() | undefined
}.
-export_type([registration/0]).

-spec enabled() -> boolean().
enabled() -> notifier_config:token_store_enabled().

-spec register(registration()) -> ok | {error, term()}.
register(Reg) -> if_enabled(fun() -> notifier_token_db:upsert(Reg) end, {error, token_store_disabled}).

-spec unregister(binary(), binary()) -> ok | {error, term()}.
unregister(UserId, Token) ->
    if_enabled(fun() -> notifier_token_db:delete_for_user(UserId, Token) end, {error, token_store_disabled}).

-spec list(binary(), [notifier_event:provider()]) -> [notifier_event:target()].
list(UserId, Providers) -> if_enabled(fun() -> notifier_token_db:list(UserId, Providers) end, []).

%% Unlike `list/2' a database failure is returned, not hidden as `[]'.
-spec lookup(binary(), [notifier_event:provider()]) -> {ok, [notifier_event:target()]} | {error, term()}.
lookup(UserId, Providers) -> if_enabled(fun() -> notifier_token_db:lookup(UserId, Providers) end, {ok, []}).

-spec delete(binary()) -> ok.
delete(Token) -> if_enabled(fun() -> notifier_token_db:delete(Token) end, ok).

-spec mark_success(binary()) -> ok.
mark_success(Token) -> if_enabled(fun() -> notifier_token_db:mark_success(Token) end, ok).

if_enabled(Fun, Disabled) ->
    case enabled() of
        true -> Fun();
        false -> Disabled
    end.
