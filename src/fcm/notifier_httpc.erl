%%%----------------------------------------------------------------------
%%% File    : notifier_httpc.erl
%%% Author  : Jaspreet
%%% Purpose : Thin wrapper around httpc for outbound HTTP/1.1 POSTs
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Thin wrapper around `httpc' for outbound HTTP/1.1 POSTs (FCM and
%%% Google OAuth).
%%%
%%% Also a mocking seam: `httpc' is a sticky OTP module, so tests mock
%%% this module instead.
%%% @end
-module(notifier_httpc).

-export([post/4]).

-define(TIMEOUT_MS, 10000).

-spec post(Url :: string(), Headers :: [{string(), string()}], ContentType :: string(), Body :: iodata()) ->
    {ok, {Status :: non_neg_integer(), Headers :: list(), Body :: binary()}} | {error, term()}.
post(Url, Headers, ContentType, Body) ->
    HttpOpts = [
        {timeout, ?TIMEOUT_MS},
        {connect_timeout, ?TIMEOUT_MS},
        {ssl, [
            {verify, verify_peer},
            {cacerts, public_key:cacerts_get()},
            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
        ]}
    ],
    case
        httpc:request(
            post,
            {Url, Headers, ContentType, iolist_to_binary(Body)},
            HttpOpts,
            [{body_format, binary}]
        )
    of
        {ok, {{_, Status, _}, RespHeaders, RespBody}} -> {ok, {Status, RespHeaders, RespBody}};
        {error, Reason} -> {error, Reason}
    end.
