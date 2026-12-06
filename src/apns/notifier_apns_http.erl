%%%----------------------------------------------------------------------
%%% File    : notifier_apns_http.erl
%%% Author  : Jaspreet
%%% Purpose : A single HTTP/2 POST to APNs over gun
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% A single HTTP/2 POST to APNs over `gun'.
%%%
%%% Opens a connection per request: simple and robust. Apple recommends
%%% reusing connections for high volume — a pooled implementation can
%%% replace this module without touching the sender. Also the mocking
%%% seam for tests.
%%% @end
-module(notifier_apns_http).

-export([post/4]).

-define(CONNECT_TIMEOUT_MS, 10000).
-define(REQUEST_TIMEOUT_MS, 10000).

-spec post(Host :: string(), Path :: binary(), Headers :: [{binary(), binary()}], Body :: binary()) ->
    {ok, {non_neg_integer(), [{binary(), binary()}], binary()}} | {error, term()}.
post(Host, Path, Headers, Body) ->
    Opts = #{
        protocols => [http2],
        transport => tls,
        tls_opts => [
            {verify, verify_peer},
            {cacerts, public_key:cacerts_get()},
            {server_name_indication, Host},
            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
        ],
        connect_timeout => ?CONNECT_TIMEOUT_MS,
        retry => 0
    },
    case gun:open(Host, 443, Opts) of
        {ok, Conn} ->
            try
                request(Conn, Path, Headers, Body)
            after
                gun:close(Conn)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

request(Conn, Path, Headers, Body) ->
    case gun:await_up(Conn, ?CONNECT_TIMEOUT_MS) of
        {ok, http2} ->
            Ref = gun:post(Conn, Path, Headers, Body),
            case gun:await(Conn, Ref, ?REQUEST_TIMEOUT_MS) of
                {response, fin, Status, RespHeaders} ->
                    {ok, {Status, RespHeaders, <<>>}};
                {response, nofin, Status, RespHeaders} ->
                    case gun:await_body(Conn, Ref, ?REQUEST_TIMEOUT_MS) of
                        {ok, RespBody} -> {ok, {Status, RespHeaders, RespBody}};
                        {error, Reason} -> {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {ok, Other} ->
            {error, {unexpected_protocol, Other}};
        {error, Reason} ->
            {error, Reason}
    end.
