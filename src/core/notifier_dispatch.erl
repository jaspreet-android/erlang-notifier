%%%----------------------------------------------------------------------
%%% File    : notifier_dispatch.erl
%%% Author  : Jaspreet
%%% Purpose : Turns a parsed notifier_event into per-device deliveries
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Turns a parsed {@link notifier_event} into per-device deliveries.
%%%
%%% <ol>
%%%   <li>Resolve targets: the event's explicit `tokens' plus, when the
%%%       token store is enabled, every token registered to its
%%%       `user_ids' (restricted to the event's providers, minus
%%%       `exclude_device_ids'). Duplicates are dropped.</li>
%%%   <li>Deliver each target through its provider
%%%       ({@link notifier_fcm} / {@link notifier_apns}) — either
%%%       asynchronously through the worker pools ({@link submit/1}) or
%%%       in parallel in the caller ({@link submit_sync/1}).</li>
%%%   <li>Book-keep the outcome in the token store: stamp
%%%       `last_success' on success, delete the token when the provider
%%%       says it is dead (FCM `UNREGISTERED', APNs `410', ...).</li>
%%% </ol>
%%% @end
-module(notifier_dispatch).

-include("notifier.hrl").

-export([submit/1, submit_resolved/2, submit_sync/1, deliver/2, resolve_targets/1, status_of/1]).

-type outcome() ::
    ok
    | {dead, Status :: atom(), Detail :: term()}
    | {failed, Status :: atom(), Detail :: term()}.
%% `token_store_unavailable': the database failed, so the recipients are
%% unknown. Not `no_targets': callers must retry or report an error, never
%% drop the event as if the user had no device.
-type resolve_error() :: no_targets | token_store_disabled | token_store_unavailable.
-export_type([outcome/0, resolve_error/0]).

-define(SYNC_TIMEOUT_MS, 30000).

%% @doc Resolve targets and enqueue one asynchronous delivery per target.
-spec submit(notifier_event:event()) ->
    {ok, #{id := binary(), targets := non_neg_integer()}}
    | {error, resolve_error()}.
submit(#{id := Id} = Event) ->
    case resolve_targets(Event) of
        {ok, Targets} ->
            submit_resolved(Event, Targets);
        {error, Reason} = Err ->
            ?LOG_INFO(#{what => event_no_targets, event_id => Id, reason => Reason}),
            Err
    end.

%% @doc Enqueue deliveries for targets already returned by
%% {@link resolve_targets/1}. Lets a caller resolve a whole batch first and
%% enqueue only when every event resolved, so a retry never re-delivers.
-spec submit_resolved(notifier_event:event(), [notifier_event:target(), ...]) ->
    {ok, #{id := binary(), targets := non_neg_integer()}}.
submit_resolved(#{id := Id} = Event, Targets) ->
    lists:foreach(fun(T) -> notifier_pool:enqueue(Event, T) end, Targets),
    ?LOG_INFO(#{
        what => event_accepted,
        event_id => Id,
        type => maps:get(type, Event),
        targets => length(Targets)
    }),
    {ok, #{id => Id, targets => length(Targets)}}.

%% @doc Resolve targets and deliver to all of them in parallel, waiting
%% for every per-device outcome (bounded by a 30 s overall timeout).
-spec submit_sync(notifier_event:event()) ->
    {ok, #{id := binary(), results := [{notifier_event:target(), outcome()}]}}
    | {error, resolve_error()}.
submit_sync(#{id := Id} = Event) ->
    case resolve_targets(Event) of
        {ok, Targets} ->
            {ok, #{id => Id, results => pmap(fun(T) -> deliver(Event, T) end, Targets)}};
        {error, _} = Err ->
            Err
    end.

%% @doc Deliver one event to one device and record the outcome.
%% Never raises: a crash inside a provider becomes `{failed, internal_error, _}'.
-spec deliver(notifier_event:event(), notifier_event:target()) -> outcome().
deliver(#{id := Id} = Event, #{token := Token, provider := Provider} = Target) ->
    Outcome =
        try
            case Provider of
                fcm -> notifier_fcm:send(Event, Target);
                apns_voip -> notifier_apns:send(Event, Target)
            end
        catch
            Class:Reason:Stack ->
                ?LOG_ERROR(#{
                    what => deliver_crashed,
                    event_id => Id,
                    provider => Provider,
                    class => Class,
                    reason => Reason,
                    stack => Stack
                }),
                {failed, internal_error, Reason}
        end,
    notifier_metrics:delivery(Provider, status_of(Outcome)),
    case Outcome of
        ok ->
            notifier_token_store:mark_success(Token);
        {dead, Status, _} ->
            ?LOG_INFO(#{
                what => token_dead,
                event_id => Id,
                provider => Provider,
                status => Status,
                token => redact(Token)
            }),
            notifier_token_store:delete(Token);
        {failed, _, _} ->
            ok
    end,
    Outcome.

%% @doc The explicit tokens of an event plus the stored tokens of its users.
-spec resolve_targets(notifier_event:event()) ->
    {ok, [notifier_event:target(), ...]} | {error, resolve_error()}.
resolve_targets(#{tokens := Direct, user_ids := UserIds, providers := Providers} = Event) ->
    StoreEnabled = notifier_token_store:enabled(),
    case lookup_stored(StoreEnabled, UserIds, Providers) of
        {error, _} ->
            ?LOG_ERROR(#{what => token_store_unavailable, event_id => maps:get(id, Event, undefined)}),
            {error, token_store_unavailable};
        {ok, Stored} ->
            Excluded = maps:get(exclude_device_ids, Event, []),
            Kept = [T || T <- Stored, not lists:member(maps:get(device_id, T, undefined), Excluded)],
            case dedupe(Direct ++ Kept) of
                [] when UserIds =/= [], not StoreEnabled -> {error, token_store_disabled};
                [] -> {error, no_targets};
                Targets -> {ok, Targets}
            end
    end.

%% One failed lookup fails the whole event: delivering to the rest would
%% silently skip that user.
lookup_stored(false, _UserIds, _Providers) ->
    {ok, []};
lookup_stored(true, UserIds, Providers) ->
    lookup_each(UserIds, Providers, []).

lookup_each([], _Providers, Acc) ->
    {ok, lists:append(lists:reverse(Acc))};
lookup_each([U | Rest], Providers, Acc) ->
    case notifier_token_store:lookup(U, Providers) of
        {ok, Targets} -> lookup_each(Rest, Providers, [Targets | Acc]);
        {error, _} = Err -> Err
    end.

%% @doc The status atom of an outcome, as reported by the HTTP API.
-spec status_of(outcome()) -> atom().
status_of(ok) -> ok;
status_of({_, Status, _}) -> Status.

%% -------------------------------------------------------------------

dedupe(Targets) ->
    {_, Acc} = lists:foldl(
        fun(#{token := T, provider := P} = Target, {Seen, Out}) ->
            case sets:is_element({P, T}, Seen) of
                true -> {Seen, Out};
                false -> {sets:add_element({P, T}, Seen), [Target | Out]}
            end
        end,
        {sets:new([{version, 2}]), []},
        Targets
    ),
    lists:reverse(Acc).

%% Parallel map preserving order; a worker that does not answer in time
%% is killed and reported as a timeout.
pmap(Fun, Items) ->
    Parent = self(),
    Refs = [
        begin
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() -> Parent ! {Ref, Fun(Item)} end),
            {Item, Ref, Pid, MRef}
        end
     || Item <- Items
    ],
    Deadline = erlang:monotonic_time(millisecond) + ?SYNC_TIMEOUT_MS,
    [collect(Item, Ref, Pid, MRef, Deadline) || {Item, Ref, Pid, MRef} <- Refs].

collect(Item, Ref, Pid, MRef, Deadline) ->
    Wait = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Result} ->
            erlang:demonitor(MRef, [flush]),
            {Item, Result};
        {'DOWN', MRef, process, Pid, Reason} ->
            {Item, {failed, internal_error, Reason}}
    after Wait ->
        exit(Pid, kill),
        erlang:demonitor(MRef, [flush]),
        {Item, {failed, timeout, sync_timeout}}
    end.

redact(_) -> <<"***">>.
