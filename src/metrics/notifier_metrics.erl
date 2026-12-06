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
    try
        prometheus_counter:inc(notifier_events_total, [Event, Level])
    catch
        _:_ -> ok
    end,
    ok;
count(_Event, _Level) ->
    ok.

%% @doc Count one per-device delivery outcome (`ok', `unregistered', ...).
-spec delivery(atom(), atom()) -> ok.
delivery(Provider, Status) ->
    try
        prometheus_counter:inc(notifier_deliveries_total, [Provider, Status])
    catch
        _:_ -> ok
    end,
    ok.
