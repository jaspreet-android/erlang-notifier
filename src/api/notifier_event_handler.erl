%%%----------------------------------------------------------------------
%%% File    : notifier_event_handler.erl
%%% Author  : Jaspreet
%%% Purpose : POST /v1/events — submit one notification event
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% `POST /v1/events' — submit one notification event (schema in
%%% {@link notifier_event}).
%%%
%%% <ul>
%%%   <li>Default (asynchronous): `202 {"id", "targets"}' once the
%%%       deliveries are queued.</li>
%%%   <li>`?sync=true': waits for every device and answers
%%%       `200 {"id", "success", "results": [{token, provider, status}]}'.
%%%       `success' is true only if every device accepted the push.</li>
%%% </ul>
%%% Errors: 400 invalid event, 401 bad API key, 404 no registered
%%% device, 409 `user_ids' given while the token store is disabled.
%%% @end
-module(notifier_event_handler).
-behaviour(cowboy_handler).
-behaviour(trails_handler).

-export([init/2, trails/0]).

trails() ->
    Token = #{
        type => object,
        required => [token],
        properties => #{
            token => #{type => string},
            provider => #{type => string, enum => [fcm, apns_voip], default => fcm},
            platform => #{type => string}
        }
    },
    Event = #{
        type => object,
        properties => #{
            id => #{type => string, description => <<"Correlation id; generated when absent">>},
            type => #{type => string, enum => [notification, data, voip], default => notification},
            user_id => #{type => string},
            user_ids => #{type => array, items => #{type => string}},
            tokens => #{type => array, items => Token},
            notification => #{
                type => object,
                properties => #{
                    title => #{type => string},
                    body => #{type => string},
                    image => #{type => string},
                    sound => #{type => string},
                    badge => #{type => integer}
                }
            },
            data => #{type => object, additionalProperties => true},
            priority => #{type => string, enum => [high, normal], default => high},
            ttl => #{type => integer, description => <<"Seconds; voip defaults to 0">>},
            collapse_key => #{type => string},
            providers => #{type => array, items => #{type => string, enum => [fcm, apns_voip]}},
            exclude_device_ids => #{type => array, items => #{type => string}}
        }
    },
    %% Explicit tokens so every example works without a token store;
    %% user_id / user_ids need TOKEN_STORE=postgres.
    Examples = #{
        notification => #{
            summary => <<"Visible notification">>,
            value => #{
                type => notification,
                tokens => [#{token => <<"FCM_TOKEN">>, provider => fcm, platform => android}],
                notification => #{title => <<"Hello">>, body => <<"You have a new message">>, badge => 1},
                data => #{conversation_id => <<"42">>}
            }
        },
        data => #{
            summary => <<"Silent data message">>,
            value => #{
                type => data,
                tokens => [#{token => <<"FCM_TOKEN">>, provider => fcm, platform => ios}],
                data => #{action => <<"sync">>, conversation_id => <<"42">>}
            }
        },
        voip => #{
            summary => <<"Incoming call (PushKit + FCM)">>,
            value => #{
                type => voip,
                tokens => [
                    #{token => <<"PUSHKIT_TOKEN">>, provider => apns_voip, platform => ios},
                    #{token => <<"FCM_TOKEN">>, provider => fcm, platform => android}
                ],
                notification => #{title => <<"Alice">>, body => <<"Incoming call">>},
                data => #{call_id => <<"call-123">>, caller_name => <<"Alice">>}
            }
        }
    },
    Meta = #{
        post => #{
            tags => [<<"Events">>],
            description =>
                <<
                    "Send a push notification (FCM) or an incoming-call push (APNs VoIP + FCM). "
                    "Address devices with `tokens`, or with `user_id` / `user_ids` when TOKEN_STORE=postgres."
                >>,
            parameters => [
                #{
                    name => sync,
                    in => query,
                    required => false,
                    schema => #{type => boolean},
                    description => <<"Wait for per-device results">>
                }
            ],
            requestBody => #{
                required => true,
                content => #{'application/json' => #{schema => Event, examples => Examples}}
            },
            responses => #{
                <<"200">> => #{description => <<"Synchronous per-device results">>},
                <<"202">> => #{description => <<"Accepted and queued">>},
                <<"400">> => #{description => <<"Invalid event">>},
                <<"401">> => #{description => <<"Missing or invalid API key">>},
                <<"404">> => #{description => <<"No registered device for the recipients">>},
                <<"409">> => #{description => <<"user_id / user_ids sent while TOKEN_STORE=none">>}
            }
        }
    },
    [trails:trail("/v1/events", ?MODULE, [], Meta)].

init(#{method := <<"POST">>} = Req0, State) ->
    case notifier_api:authorize(Req0) of
        {halt, Req} -> {ok, Req, State};
        ok -> {ok, handle(Req0), State}
    end;
init(Req, State) ->
    {ok, notifier_api:error_reply(405, method_not_allowed, <<"use POST">>, Req), State}.

handle(Req0) ->
    case notifier_api:read_json(Req0) of
        {error, Msg, Req} ->
            notifier_api:error_reply(400, invalid_request, Msg, Req);
        {ok, Json, Req} ->
            case notifier_event:parse(Json) of
                {error, Msg} -> notifier_api:error_reply(400, invalid_event, Msg, Req);
                {ok, Event} -> submit(Event, is_sync(Req), Req)
            end
    end.

submit(Event, false, Req) ->
    case notifier_dispatch:submit(Event) of
        {ok, Accepted} -> notifier_api:reply(202, Accepted, Req);
        {error, Reason} -> no_targets(Reason, Req)
    end;
submit(Event, true, Req) ->
    case notifier_dispatch:submit_sync(Event) of
        {ok, #{id := Id, results := Results}} ->
            Rows = [result_row(T, O) || {T, O} <- Results],
            notifier_api:reply(
                200,
                #{
                    id => Id,
                    success => lists:all(fun({_, O}) -> O =:= ok end, Results),
                    results => Rows
                },
                Req
            );
        {error, Reason} ->
            no_targets(Reason, Req)
    end.

result_row(#{token := Token, provider := Provider}, Outcome) ->
    Base = #{token => Token, provider => Provider, status => notifier_dispatch:status_of(Outcome)},
    case Outcome of
        {_, _, Detail} when is_binary(Detail), byte_size(Detail) =< 512 -> Base#{detail => Detail};
        {_, _, Detail} when is_atom(Detail) -> Base#{detail => Detail};
        _ -> Base
    end.

no_targets(token_store_disabled, Req) ->
    notifier_api:error_reply(
        409,
        token_store_disabled,
        <<"user_ids need TOKEN_STORE=postgres; send explicit tokens instead">>,
        Req
    );
no_targets(no_targets, Req) ->
    notifier_api:error_reply(404, no_targets, <<"no registered device for the given recipients">>, Req).

is_sync(Req) ->
    case lists:keyfind(<<"sync">>, 1, cowboy_req:parse_qs(Req)) of
        {_, V} when V =:= <<"true">>; V =:= <<"1">>; V =:= true -> true;
        _ -> false
    end.
