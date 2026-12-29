%% SPDX-License-Identifier: Apache-2.0
-module(notifier_metrics_handler_tests).

-include_lib("eunit/include/eunit.hrl").

%% The /metrics route must describe its text response the OpenAPI 3 way:
%% a `content' entry on the 200 response, not the Swagger 2 `produces' field.
metrics_openapi_content_test() ->
    [Trail] = notifier_metrics_handler:trails(),
    Metadata = trails:metadata(Trail),
    Get = maps:get(get, Metadata),
    ?assertNot(maps:is_key(produces, Get)),
    #{<<"200">> := Response} = maps:get(responses, Get),
    ?assertMatch(
        #{content := #{'text/plain' := #{schema := #{type := string}}}},
        Response
    ).
