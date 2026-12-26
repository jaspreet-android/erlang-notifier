%%%----------------------------------------------------------------------
%%% File    : notifier_metrics.erl
%%% Author  : Jaspreet
%%% Purpose : Prometheus metric declarations and counters
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Prometheus metric declarations and the counter every structured
%%% log event feeds into.
%%%
%%% Rather than hand-instrumenting each call site (`notifier_apns',
%%% `notifier_fcm', `notifier_token_handler', ...), a single counter
%%% is incremented by {@link notifier_metrics_logger_handler} for
%%% every `?LOG_*(#{what := _, ...})' call in the application — the
%%% same structured events already flowing to your log store (see
%%% `notifier_apns', `notifier_fcm') double as
%%% the metric source, so a new log call site is automatically a new
%%% metric with no extra code.
%%%
%%% Labelled only by `event' (the `what' atom) and `level' — NOT by
%%% anything request-scoped like `event_id' or `token', which would
%%% make the time series cardinality unbounded. Per-call tracing stays
%%% in your log store; Prometheus answers rate/count questions ("how many
%%% apns_send_failed in the last hour").
%%% @end
-module(notifier_metrics).

-export([setup/0, count/2, delivery/2]).
-export([xmpp_stanza/1, xmpp_connected/1, xmpp_inflight/1, xmpp_restart/0]).

%% @doc Declare the counter(s) this module owns. Idempotent — safe to
%% call more than once (e.g. across Common Test suites sharing a node).
%% Must run before {@link count/2} is ever called or before `/metrics'
%% is first scraped.
%% @end
-spec setup() -> ok.
setup() ->
    _ = prometheus_counter:declare([
        {name, notifier_events_total},
        {help, "Notifier structured log events, by `what' and level"},
        {labels, [event, level]}
    ]),
    _ = prometheus_counter:declare([
        {name, notifier_deliveries_total},
        {help, "Per-device delivery outcomes, by provider and status"},
        {labels, [provider, status]}
    ]),
    _ = prometheus_counter:declare([
        {name, notifier_xmpp_stanzas_total},
        {help, "XMPP component stanza outcomes (delivered, token_dead, overloaded, ...)"},
        {labels, [result]}
    ]),
    _ = prometheus_gauge:declare([
        {name, notifier_xmpp_connected},
        {help, "1 while the XMPP component stream is authenticated, else 0"}
    ]),
    _ = prometheus_gauge:declare([
        {name, notifier_xmpp_inflight},
        {help, "XMPP push deliveries currently in flight"}
    ]),
    _ = prometheus_counter:declare([
        {name, notifier_xmpp_component_restarts_total},
        {help, "XMPP component restarts scheduled after a crash or failed start"}
    ]),
    %% Declares prometheus_httpd's own scrape_duration/scrape_size summaries
    %% -- required before notifier_metrics_handler's first render, or
    %% prometheus_http_impl:reply/1 fails observing an undeclared metric.
    _ = prometheus_http_impl:setup(),
    ok.

%% @doc Increment the event counter for one structured log event.
%%
%% @param Event The event name — the `what' field of the log report.
%% @param Level The log level (`info' | `warning' | `error' | ...).
%% @returns `ok', always — a metrics failure must never take down the
%%          caller (in practice, the Logger handler calling this).
%% @end
-spec count(atom(), atom()) -> ok.
count(Event, Level) when is_atom(Event), is_atom(Level) ->
    safe(fun() -> prometheus_counter:inc(notifier_events_total, [Event, Level]) end);
count(_Event, _Level) ->
    ok.

%% @doc Count one per-device delivery outcome (`ok', `unregistered', ...).
-spec delivery(atom(), atom()) -> ok.
delivery(Provider, Status) ->
    safe(fun() -> prometheus_counter:inc(notifier_deliveries_total, [Provider, Status]) end).

%% @doc Count one XMPP stanza outcome; `Result' is from a fixed set of atoms.
-spec xmpp_stanza(atom()) -> ok.
xmpp_stanza(Result) ->
    safe(fun() -> prometheus_counter:inc(notifier_xmpp_stanzas_total, [Result]) end).

-spec xmpp_connected(boolean()) -> ok.
xmpp_connected(Connected) ->
    V =
        case Connected of
            true -> 1;
            false -> 0
        end,
    safe(fun() -> prometheus_gauge:set(notifier_xmpp_connected, V) end).

-spec xmpp_restart() -> ok.
xmpp_restart() ->
    safe(fun() -> prometheus_counter:inc(notifier_xmpp_component_restarts_total) end).

-spec xmpp_inflight(non_neg_integer()) -> ok.
xmpp_inflight(N) ->
    safe(fun() -> prometheus_gauge:set(notifier_xmpp_inflight, N) end).

safe(Fun) ->
    try
        _ = Fun()
    catch
        _:_ -> ok
    end,
    ok.
