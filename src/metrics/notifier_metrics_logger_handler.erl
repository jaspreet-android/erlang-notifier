%%%----------------------------------------------------------------------
%%% File    : notifier_metrics_logger_handler.erl
%%% Author  : Jaspreet
%%% Purpose : Logger handler that counts structured log events in Prometheus
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% A `logger_handler' that turns every structured log event
%%% (`?LOG_*(#{what := EventName, ...})') into a Prometheus counter
%%% increment via {@link notifier_metrics}. Registered as an
%%% additional handler in `sys.config' alongside the `default' (flatlog)
%%% handler — it never formats or writes output, so it can't affect
%%% what operators see in `kubectl logs' / your log store.
%%%
%%% Events without a `what' field (raw strings, `io:format'-style
%%% reports from third-party libraries) are silently ignored — this
%%% handler only measures this application's own structured events.
%%% @end
-module(notifier_metrics_logger_handler).

-export([log/2]).

%% @doc `logger_handler' callback — never allowed to throw, since a
%% crashing handler is disabled by the `logger' framework, silently
%% losing metrics for the rest of the node's lifetime.
%% @end
-spec log(logger:log_event(), logger:handler_config()) -> ok.
log(#{level := Level, msg := {report, #{what := What}}}, _Config) when is_atom(What) ->
    notifier_metrics:count(What, Level);
log(_Event, _Config) ->
    ok.
