%%%----------------------------------------------------------------------
%%% File    : notifier_api.erl
%%% Author  : Jaspreet
%%% Purpose : Shared helpers for the REST handlers
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc Shared helpers for the REST handlers: API-key auth, JSON body
%%% reading and JSON replies.
-module(notifier_api).

-export([authorize/1, read_json/1, reply/3, error_reply/4]).

-define(MAX_BODY_BYTES, 1048576).

%% @doc When `API_KEY' is set, require `Authorization: Bearer <key>'
%% (constant-time compare). Replies 401 itself on failure.
-spec authorize(cowboy_req:req()) -> ok | {halt, cowboy_req:req()}.
authorize(Req) ->
    case notifier_config:get(api_key) of
        <<>> ->
            ok;
        Key ->
            Given =
                case cowboy_req:header(<<"authorization">>, Req) of
                    <<"Bearer ", T/binary>> -> T;
                    <<"bearer ", T/binary>> -> T;
                    _ -> <<>>
                end,
            case byte_size(Given) =:= byte_size(Key) andalso crypto:hash_equals(Given, Key) of
                true -> ok;
                false -> {halt, error_reply(401, unauthorized, <<"missing or invalid API key">>, Req)}
            end
    end.

%% @doc Read and decode a JSON request body (max 1 MiB).
-spec read_json(cowboy_req:req()) -> {ok, term(), cowboy_req:req()} | {error, binary(), cowboy_req:req()}.
read_json(Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY_BYTES, period => 15000}) of
        {ok, Body, Req} ->
            try
                {ok, jsx:decode(Body, [return_maps]), Req}
            catch
                _:_ -> {error, <<"request body is not valid JSON">>, Req}
            end;
        {more, _, Req} ->
            {error, <<"request body too large">>, Req}
    end.

-spec reply(cowboy:http_status(), term(), cowboy_req:req()) -> cowboy_req:req().
reply(Status, Json, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Json), Req).

-spec error_reply(cowboy:http_status(), atom(), binary(), cowboy_req:req()) -> cowboy_req:req().
error_reply(Status, Code, Message, Req) ->
    reply(Status, #{error => Code, message => Message}, Req).
