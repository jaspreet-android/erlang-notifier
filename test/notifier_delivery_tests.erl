%% SPDX-License-Identifier: Apache-2.0
%%
%% Delivery outcomes for APNs VoIP and FCM: every response class the
%% providers can return, retries, re-authentication and missing
%% credentials. Credentials and the HTTP transports are mocked.
-module(notifier_delivery_tests).

-include_lib("eunit/include/eunit.hrl").

-define(MOCKED, [notifier_apns_auth, notifier_apns_http, notifier_fcm_oauth, notifier_httpc]).

%% -------------------------------------------------------------------
%% Fixtures
%% -------------------------------------------------------------------

setup() ->
    Level = maps:get(level, logger:get_primary_config()),
    logger:set_primary_config(level, none),
    meck:new(?MOCKED, [non_strict]),
    meck:expect(notifier_apns_auth, topic, 0, <<"com.example.app">>),
    meck:expect(notifier_apns_auth, get_token, 0, {ok, <<"jwt">>}),
    meck:expect(notifier_apns_auth, invalidate, 0, ok),
    meck:expect(notifier_fcm_oauth, get_token, 0, {ok, <<"access">>}),
    meck:expect(notifier_fcm_oauth, project_id, 0, <<"proj">>),
    meck:expect(notifier_fcm_oauth, invalidate, 0, ok),
    application:set_env(erlang_notifier, apns_use_sandbox, true),
    Level.

cleanup(Level) ->
    application:unset_env(erlang_notifier, apns_use_sandbox),
    logger:set_primary_config(level, Level),
    meck:unload(?MOCKED).

with_mocks(Tests) ->
    {foreach, fun setup/0, fun cleanup/1, Tests}.

voip_event() ->
    voip_event(#{}).

voip_event(Extra) ->
    {ok, E} = notifier_event:parse(
        maps:merge(
            #{
                <<"id">> => <<"e1">>,
                <<"type">> => <<"voip">>,
                <<"tokens">> => [#{<<"token">> => <<"pushkit-token-1">>, <<"provider">> => <<"apns_voip">>}],
                <<"data">> => #{<<"call_id">> => <<"c1">>}
            },
            Extra
        )
    ),
    E.

notification_event() ->
    {ok, E} = notifier_event:parse(#{
        <<"id">> => <<"e2">>,
        <<"tokens">> => [#{<<"token">> => <<"fcm-token-1">>}],
        <<"notification">> => #{<<"title">> => <<"Hi">>}
    }),
    E.

apns_target() -> #{token => <<"pushkit-token-1">>, provider => apns_voip, platform => <<"ios">>}.
fcm_target() -> #{token => <<"fcm-token-1">>, provider => fcm, platform => <<"android">>}.

apns_replies(Replies) ->
    meck:expect(notifier_apns_http, post, 4, meck:seq(Replies)).

fcm_replies(Replies) ->
    meck:expect(notifier_httpc, post, 4, meck:seq(Replies)).

reason(R) -> jsx:encode(#{reason => R}).

apns_send() -> notifier_apns:send(voip_event(), apns_target()).
fcm_send() -> notifier_fcm:send(notification_event(), fcm_target()).

%% -------------------------------------------------------------------
%% APNs
%% -------------------------------------------------------------------

apns_outcomes_test_() ->
    with_mocks([
        {"200 is delivered", fun() ->
            apns_replies([{ok, {200, [], <<>>}}]),
            ?assertEqual(ok, apns_send())
        end},
        {"410 marks the token dead", fun() ->
            apns_replies([{ok, {410, [], reason(<<"Unregistered">>)}}]),
            ?assertEqual({dead, unregistered, <<"Unregistered">>}, apns_send())
        end},
        {"400 BadDeviceToken marks the token dead", fun() ->
            apns_replies([{ok, {400, [], reason(<<"BadDeviceToken">>)}}]),
            ?assertEqual({dead, invalid_token, <<"BadDeviceToken">>}, apns_send())
        end},
        {"other 400 is a payload error and keeps the token", fun() ->
            apns_replies([{ok, {400, [], reason(<<"PayloadTooLarge">>)}}]),
            ?assertEqual({failed, invalid_payload, <<"PayloadTooLarge">>}, apns_send())
        end},
        {"non-JSON error body is returned as is", fun() ->
            apns_replies([{ok, {400, [], <<"oops">>}}]),
            ?assertEqual({failed, invalid_payload, <<"oops">>}, apns_send())
        end},
        {"403 without a provider-token reason is an auth error", fun() ->
            apns_replies([{ok, {403, [], reason(<<"TopicDisallowed">>)}}]),
            ?assertEqual({failed, auth_error, <<"TopicDisallowed">>}, apns_send())
        end},
        {"expired provider token is re-minted and the send retried once", fun() ->
            apns_replies([{ok, {403, [], reason(<<"ExpiredProviderToken">>)}}, {ok, {200, [], <<>>}}]),
            ?assertEqual(ok, apns_send()),
            ?assertEqual(1, meck:num_calls(notifier_apns_auth, invalidate, 0))
        end},
        {"a second provider-token rejection gives up", fun() ->
            apns_replies([{ok, {403, [], reason(<<"InvalidProviderToken">>)}}]),
            ?assertEqual({failed, auth_error, <<"InvalidProviderToken">>}, apns_send()),
            ?assertEqual(2, meck:num_calls(notifier_apns_http, post, 4))
        end},
        {"429 is retried", fun() ->
            apns_replies([{ok, {429, [], reason(<<"TooManyRequests">>)}}, {ok, {200, [], <<>>}}]),
            ?assertEqual(ok, apns_send())
        end},
        {"transport errors are retried", fun() ->
            apns_replies([{error, closed}, {ok, {200, [], <<>>}}]),
            ?assertEqual(ok, apns_send())
        end},
        {"5xx is retried at most 3 times", fun() ->
            apns_replies([{ok, {503, [], reason(<<"ServiceUnavailable">>)}}]),
            ?assertEqual({failed, server_error, <<"ServiceUnavailable">>}, apns_send()),
            ?assertEqual(3, meck:num_calls(notifier_apns_http, post, 4))
        end},
        {"an unexpected status fails without retry", fun() ->
            apns_replies([{ok, {418, [], <<>>}}]),
            ?assertMatch({failed, unexpected, _}, apns_send()),
            ?assertEqual(1, meck:num_calls(notifier_apns_http, post, 4))
        end},
        {"missing topic is reported as not configured", fun() ->
            meck:expect(notifier_apns_auth, topic, 0, undefined),
            ?assertEqual({failed, not_configured, apns_topic_missing}, apns_send())
        end},
        {"missing key is reported as not configured", fun() ->
            meck:expect(notifier_apns_auth, get_token, 0, {error, not_configured}),
            ?assertEqual({failed, not_configured, apns_credentials_missing}, apns_send())
        end},
        {"sandbox and production hosts", fun() ->
            apns_replies([{ok, {200, [], <<>>}}]),
            ok = apns_send(),
            ?assertEqual("api.sandbox.push.apple.com", meck:capture(last, notifier_apns_http, post, 4, 1)),
            application:set_env(erlang_notifier, apns_use_sandbox, false),
            ok = apns_send(),
            ?assertEqual("api.push.apple.com", meck:capture(last, notifier_apns_http, post, 4, 1))
        end}
    ]).

apns_ttl_header_test() ->
    Now = erlang:system_time(second),
    H = maps:from_list(notifier_apns:build_headers(voip_event(#{<<"ttl">> => 30}), <<"t">>, <<"jwt">>)),
    Exp = binary_to_integer(maps:get(<<"apns-expiration">>, H)),
    ?assert(Exp >= Now + 30 andalso Exp =< Now + 32).

%% -------------------------------------------------------------------
%% FCM
%% -------------------------------------------------------------------

fcm_error(Msg) -> jsx:encode(#{error => #{message => Msg}}).

fcm_outcomes_test_() ->
    with_mocks([
        {"200 is delivered to the configured project", fun() ->
            fcm_replies([{ok, {200, [], <<"{}">>}}]),
            ?assertEqual(ok, fcm_send()),
            ?assertEqual(
                "https://fcm.googleapis.com/v1/projects/proj/messages:send",
                meck:capture(last, notifier_httpc, post, 4, 1)
            )
        end},
        {"401 refreshes the access token and retries once", fun() ->
            fcm_replies([{ok, {401, [], <<"expired">>}}, {ok, {200, [], <<"{}">>}}]),
            ?assertEqual(ok, fcm_send()),
            ?assertEqual(1, meck:num_calls(notifier_fcm_oauth, invalidate, 0))
        end},
        {"a second 401 gives up", fun() ->
            fcm_replies([{ok, {401, [], <<"denied">>}}]),
            ?assertEqual({failed, auth_error, <<"denied">>}, fcm_send())
        end},
        {"403 is an auth error", fun() ->
            fcm_replies([{ok, {403, [], <<"forbidden">>}}]),
            ?assertEqual({failed, auth_error, <<"forbidden">>}, fcm_send())
        end},
        {"404 marks the token dead", fun() ->
            fcm_replies([{ok, {404, [], <<"gone">>}}]),
            ?assertEqual({dead, unregistered, <<"gone">>}, fcm_send())
        end},
        {"400 naming the registration token marks it dead", fun() ->
            Body = fcm_error(<<"The registration token is not a valid FCM registration token">>),
            fcm_replies([{ok, {400, [], Body}}]),
            ?assertEqual({dead, invalid_token, Body}, fcm_send())
        end},
        {"other 400s are payload errors and keep the token", fun() ->
            [
                begin
                    fcm_replies([{ok, {400, [], B}}]),
                    ?assertEqual({failed, invalid_payload, B}, fcm_send())
                end
             || B <- [fcm_error(<<"Invalid data payload">>), jsx:encode(#{other => 1}), <<"not json">>]
            ]
        end},
        {"429 and transport errors are retried", fun() ->
            fcm_replies([{ok, {429, [], <<>>}}, {error, timeout}, {ok, {200, [], <<"{}">>}}]),
            ?assertEqual(ok, fcm_send()),
            ?assertEqual(3, meck:num_calls(notifier_httpc, post, 4))
        end},
        {"5xx is retried at most 3 times", fun() ->
            fcm_replies([{ok, {503, [], <<"unavailable">>}}]),
            ?assertEqual({failed, server_error, <<"unavailable">>}, fcm_send()),
            ?assertEqual(3, meck:num_calls(notifier_httpc, post, 4))
        end},
        {"exhausted transport retries keep the error reason", fun() ->
            fcm_replies([{error, nxdomain}]),
            ?assertEqual({failed, transport_error, nxdomain}, fcm_send())
        end},
        {"an unexpected status fails without retry", fun() ->
            fcm_replies([{ok, {302, [], <<>>}}]),
            ?assertEqual({failed, unexpected, <<>>}, fcm_send())
        end},
        {"missing project id", fun() ->
            meck:expect(notifier_fcm_oauth, project_id, 0, undefined),
            ?assertEqual({failed, not_configured, no_project_id}, fcm_send())
        end},
        {"missing service account", fun() ->
            meck:expect(notifier_fcm_oauth, get_token, 0, {error, not_configured}),
            ?assertEqual({failed, not_configured, fcm_credentials_missing}, fcm_send())
        end},
        {"token minting failure", fun() ->
            meck:expect(notifier_fcm_oauth, get_token, 0, {error, {http_error, 400, <<"bad">>}}),
            ?assertEqual({failed, auth_error, {http_error, 400, <<"bad">>}}, fcm_send())
        end}
    ]).

%% -------------------------------------------------------------------
%% FCM message building
%% -------------------------------------------------------------------

fcm_message_details_test() ->
    {ok, E} = notifier_event:parse(#{
        <<"id">> => <<"e3">>,
        <<"tokens">> => [#{<<"token">> => <<"t">>}],
        <<"priority">> => <<"normal">>,
        <<"notification">> => #{<<"title">> => <<"T">>, <<"image">> => <<"https://img">>},
        <<"data">> => #{<<"f">> => 1.5, <<"off">> => false, <<"skip">> => null}
    }),
    M = notifier_fcm:build_message(E, #{token => <<"t">>}),
    #{apns := #{headers := H} = Apns} = M,
    ?assertEqual(<<"5">>, maps:get(<<"apns-priority">>, H)),
    ?assertEqual(#{image => <<"https://img">>}, maps:get(fcm_options, Apns)),
    ?assertMatch(#{<<"f">> := <<"1.5">>, <<"off">> := <<"false">>}, maps:get(data, M)),
    ?assertNot(maps:is_key(<<"skip">>, maps:get(data, M))).

string_data_test() ->
    ?assertEqual(
        #{<<"a">> => <<"atom">>, <<"b">> => <<"[1,2]">>},
        notifier_fcm:string_data(#{a => atom, <<"b">> => [1, 2]})
    ).

long_body_is_truncated_on_a_character_boundary_test() ->
    %% 3-byte characters: a byte limit rarely lands on a boundary.
    Body = binary:copy(<<"€"/utf8>>, 2000),
    {ok, E} = notifier_event:parse(#{
        <<"id">> => <<"e4">>,
        <<"type">> => <<"data">>,
        <<"tokens">> => [#{<<"token">> => <<"t">>}],
        <<"notification">> => #{<<"body">> => Body}
    }),
    #{data := #{<<"body">> := Short}} = notifier_fcm:build_message(E, #{token => <<"t">>}),
    ?assert(byte_size(Short) < byte_size(Body)),
    ?assertEqual(Short, unicode:characters_to_binary(Short)).
