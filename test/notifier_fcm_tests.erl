%% SPDX-License-Identifier: Apache-2.0
-module(notifier_fcm_tests).

-include_lib("eunit/include/eunit.hrl").

event(Json) ->
    {ok, E} = notifier_event:parse(Json#{<<"id">> => <<"e1">>}),
    E.

target() -> #{token => <<"tok">>, provider => fcm, platform => <<"android">>}.

notification_message_test() ->
    E = event(#{
        <<"user_id">> => <<"a">>,
        <<"notification">> => #{
            <<"title">> => <<"T">>,
            <<"body">> => <<"B">>,
            <<"badge">> => 2,
            <<"sound">> => <<"default">>
        },
        <<"data">> => #{<<"n">> => 5, <<"flag">> => true, <<"obj">> => #{<<"k">> => 1}},
        <<"collapse_key">> => <<"chat-1">>,
        <<"ttl">> => 60
    }),
    M = notifier_fcm:build_message(E, target()),
    ?assertEqual(<<"tok">>, maps:get(token, M)),
    ?assertEqual(#{title => <<"T">>, body => <<"B">>}, maps:get(notification, M)),
    ?assertEqual(
        #{
            <<"n">> => <<"5">>,
            <<"flag">> => <<"true">>,
            <<"obj">> => <<"{\"k\":1}">>,
            <<"notifier_event_id">> => <<"e1">>,
            <<"notifier_type">> => <<"notification">>
        },
        maps:get(data, M)
    ),
    ?assertMatch(
        #{
            priority := <<"high">>,
            ttl := <<"60s">>,
            collapse_key := <<"chat-1">>,
            notification := #{sound := <<"default">>, notification_count := 2}
        },
        maps:get(android, M)
    ),
    #{headers := H, payload := #{aps := Aps}} = maps:get(apns, M),
    ?assertMatch(
        #{
            <<"apns-push-type">> := <<"alert">>,
            <<"apns-priority">> := <<"10">>,
            <<"apns-collapse-id">> := <<"chat-1">>
        },
        H
    ),
    ?assertMatch(
        #{
            <<"alert">> := #{<<"title">> := <<"T">>, <<"body">> := <<"B">>},
            <<"badge">> := 2,
            <<"sound">> := <<"default">>
        },
        Aps
    ).

data_message_is_silent_test() ->
    E = event(#{
        <<"type">> => <<"data">>,
        <<"user_id">> => <<"a">>,
        <<"priority">> => <<"normal">>,
        <<"data">> => #{<<"k">> => <<"v">>}
    }),
    M = notifier_fcm:build_message(E, target()),
    ?assertNot(maps:is_key(notification, M)),
    ?assertMatch(#{priority := <<"normal">>}, maps:get(android, M)),
    ?assertMatch(
        #{
            headers := #{<<"apns-push-type">> := <<"background">>, <<"apns-priority">> := <<"5">>},
            payload := #{aps := #{<<"content-available">> := 1}}
        },
        maps:get(apns, M)
    ).

voip_over_fcm_is_high_priority_data_test() ->
    E = event(#{
        <<"type">> => <<"voip">>,
        <<"user_id">> => <<"a">>,
        <<"priority">> => <<"normal">>,
        <<"notification">> => #{<<"title">> => <<"Alice">>},
        <<"data">> => #{<<"call_id">> => <<"c1">>}
    }),
    M = notifier_fcm:build_message(E, target()),
    ?assertNot(maps:is_key(notification, M)),
    ?assertMatch(#{priority := <<"high">>, ttl := <<"0s">>}, maps:get(android, M)),
    ?assertMatch(
        #{<<"call_id">> := <<"c1">>, <<"title">> := <<"Alice">>, <<"notifier_type">> := <<"voip">>},
        maps:get(data, M)
    ).

body_truncated_on_utf8_boundary_test() ->
    Body = binary:copy(<<"é"/utf8>>, 700),
    E = event(#{<<"user_id">> => <<"a">>, <<"notification">> => #{<<"body">> => Body}}),
    #{notification := #{body := B}} = notifier_fcm:build_message(E, target()),
    ?assert(byte_size(B) =< 1024),
    ?assertEqual(B, unicode:characters_to_binary(B)).
