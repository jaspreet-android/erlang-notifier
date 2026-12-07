%% SPDX-License-Identifier: Apache-2.0
-module(notifier_event_tests).

-include_lib("eunit/include/eunit.hrl").

parse(Map) -> notifier_event:parse(Map).

notification_defaults_test() ->
    {ok, E} = parse(#{<<"user_id">> => <<"alice">>, <<"notification">> => #{<<"title">> => <<"Hi">>}}),
    ?assertMatch(
        #{
            type := notification,
            user_ids := [<<"alice">>],
            tokens := [],
            priority := high,
            ttl := undefined,
            providers := [fcm],
            notification := #{title := <<"Hi">>}
        },
        E
    ),
    ?assertEqual(32, byte_size(maps:get(id, E))).

voip_defaults_test() ->
    {ok, E} = parse(#{
        <<"type">> => <<"voip">>,
        <<"tokens">> => [#{<<"token">> => <<"t1">>, <<"provider">> => <<"apns_voip">>}]
    }),
    ?assertMatch(
        #{
            type := voip,
            ttl := 0,
            providers := [fcm, apns_voip],
            tokens := [#{token := <<"t1">>, provider := apns_voip, platform := <<"unknown">>}]
        },
        E
    ).

user_ids_merge_and_dedupe_test() ->
    {ok, #{user_ids := U}} = parse(#{
        <<"type">> => <<"data">>,
        <<"user_id">> => <<"b">>,
        <<"user_ids">> => [<<"a">>, <<"b">>]
    }),
    ?assertEqual([<<"a">>, <<"b">>], U).

explicit_id_kept_test() ->
    {ok, #{id := Id}} = parse(#{<<"id">> => <<"evt-1">>, <<"type">> => <<"data">>, <<"user_id">> => <<"a">>}),
    ?assertEqual(<<"evt-1">>, Id).

errors_test_() ->
    Bad = [
        {not_object, [1, 2]},
        {no_recipient, #{<<"type">> => <<"data">>}},
        {no_text, #{<<"user_id">> => <<"a">>}},
        {bad_type, #{<<"type">> => <<"sms">>, <<"user_id">> => <<"a">>}},
        {voip_provider_on_notification, #{
            <<"user_id">> => <<"a">>,
            <<"notification">> => #{<<"body">> => <<"x">>},
            <<"providers">> => [<<"apns_voip">>]
        }},
        {voip_token_on_data, #{
            <<"type">> => <<"data">>,
            <<"tokens">> => [#{<<"token">> => <<"t">>, <<"provider">> => <<"apns_voip">>}]
        }},
        {bad_ttl, #{<<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"ttl">> => -1}},
        {bad_badge, #{
            <<"user_id">> => <<"a">>, <<"notification">> => #{<<"title">> => <<"x">>, <<"badge">> => <<"3">>}
        }},
        {bad_priority, #{<<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"priority">> => <<"urgent">>}},
        {empty_token, #{<<"type">> => <<"data">>, <<"tokens">> => [#{<<"token">> => <<>>}]}},
        {data_not_object, #{<<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"data">> => [1]}},
        {too_many_recipients, #{
            <<"type">> => <<"data">>,
            <<"user_ids">> => [integer_to_binary(N) || N <- lists:seq(1, 1001)]
        }},
        {providers_not_array, #{
            <<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"providers">> => <<"fcm">>
        }},
        {providers_empty, #{<<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"providers">> => []}},
        {unknown_provider, #{
            <<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"providers">> => [<<"sms">>]
        }},
        {user_id_not_string, #{<<"type">> => <<"data">>, <<"user_id">> => 42}},
        {tokens_not_array, #{<<"type">> => <<"data">>, <<"tokens">> => <<"t">>}},
        {notification_not_object, #{<<"user_id">> => <<"a">>, <<"notification">> => <<"hi">>}},
        {id_too_long, #{
            <<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"id">> => binary:copy(<<"x">>, 129)
        }},
        {collapse_key_not_string, #{
            <<"type">> => <<"data">>, <<"user_id">> => <<"a">>, <<"collapse_key">> => 7
        }},
        {user_ids_bad_item, #{<<"type">> => <<"data">>, <<"user_ids">> => [<<"a">>, 1]}},
        {user_ids_not_array, #{<<"type">> => <<"data">>, <<"user_ids">> => <<"a">>}}
    ],
    [{atom_to_list(Name), ?_assertMatch({error, Msg} when is_binary(Msg), parse(J))} || {Name, J} <- Bad].
