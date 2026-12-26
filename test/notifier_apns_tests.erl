%% SPDX-License-Identifier: Apache-2.0
-module(notifier_apns_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-export([log/2]).

provider_jwt_verifies_test() ->
    Key = public_key:generate_key({namedCurve, secp256r1}),
    #'ECPrivateKey'{publicKey = Pub, parameters = Params} = Key,
    JWT = notifier_apns_auth:sign_token(Key, <<"KEYID">>, <<"TEAMID">>, 1700000000),
    [H, C, S] = binary:split(JWT, <<".">>, [global]),
    Dec = fun(B) -> base64:decode(B, #{mode => urlsafe, padding => false}) end,
    ?assertEqual(#{<<"alg">> => <<"ES256">>, <<"kid">> => <<"KEYID">>}, jsx:decode(Dec(H), [return_maps])),
    ?assertEqual(#{<<"iss">> => <<"TEAMID">>, <<"iat">> => 1700000000}, jsx:decode(Dec(C), [return_maps])),
    <<R:256, Sv:256>> = Dec(S),
    Der = public_key:der_encode('ECDSA-Sig-Value', #'ECDSA-Sig-Value'{r = R, s = Sv}),
    ?assert(public_key:verify(<<H/binary, ".", C/binary>>, sha256, Der, {#'ECPoint'{point = Pub}, Params})).

payload_and_headers_test() ->
    {ok, E} = notifier_event:parse(#{
        <<"id">> => <<"e1">>,
        <<"type">> => <<"voip">>,
        <<"user_id">> => <<"a">>,
        <<"notification">> => #{<<"title">> => <<"Alice">>},
        <<"data">> => #{<<"call_id">> => <<"c1">>, <<"video">> => true},
        <<"collapse_key">> => <<"c1">>
    }),
    ?assertEqual(
        #{
            <<"call_id">> => <<"c1">>,
            <<"video">> => true,
            <<"title">> => <<"Alice">>,
            <<"notifier_event_id">> => <<"e1">>,
            <<"notifier_type">> => <<"voip">>
        },
        notifier_apns:build_payload(E)
    ),
    H = maps:from_list(notifier_apns:build_headers(E, <<"com.example.app">>, <<"jwt">>)),
    ?assertEqual(
        #{
            <<"authorization">> => <<"bearer jwt">>,
            <<"apns-topic">> => <<"com.example.app.voip">>,
            <<"apns-push-type">> => <<"voip">>,
            <<"apns-priority">> => <<"10">>,
            <<"apns-expiration">> => <<"0">>,
            <<"apns-collapse-id">> => <<"c1">>
        },
        H
    ).

failure_log_redacts_token_test() ->
    Token = <<"0123456789abcdef0123456789abcdef">>,
    {ok, E} = notifier_event:parse(#{
        <<"id">> => <<"e-redact">>,
        <<"type">> => <<"voip">>,
        <<"user_id">> => <<"a">>,
        <<"data">> => #{<<"call_id">> => <<"c1">>}
    }),
    Self = self(),
    HandlerId = apns_redact_test_handler,
    ok = logger:add_handler(
        HandlerId,
        notifier_apns_tests,
        #{level => warning, config => #{pid => Self}}
    ),
    meck:new(notifier_apns_auth, [passthrough]),
    meck:new(notifier_apns_http, [passthrough]),
    meck:new(notifier_config, [passthrough]),
    try
        meck:expect(notifier_apns_auth, topic, fun() -> <<"com.example.app">> end),
        meck:expect(notifier_apns_auth, get_token, fun() -> {ok, <<"jwt">>} end),
        meck:expect(notifier_config, get, fun(apns_use_sandbox) -> true end),
        meck:expect(notifier_apns_http, post, fun(_, _, _, _) ->
            {ok, {400, [], <<"{\"reason\":\"BadDeviceToken\"}">>}}
        end),
        Result = notifier_apns:send(E, #{token => Token, provider => apns_voip, platform => <<"ios">>}),
        ?assertEqual({dead, invalid_token, <<"BadDeviceToken">>}, Result),
        receive
            {apns_log, Report} ->
                ?assertEqual(<<"***">>, maps:get(token, Report))
        after 1000 ->
            ?assert(false)
        end
    after
        meck:unload(notifier_config),
        meck:unload(notifier_apns_http),
        meck:unload(notifier_apns_auth),
        logger:remove_handler(HandlerId)
    end.

log(#{msg := {report, #{what := apns_send_failed} = Report}}, #{config := #{pid := Pid}}) ->
    Pid ! {apns_log, Report};
log(_, _) ->
    ok.
