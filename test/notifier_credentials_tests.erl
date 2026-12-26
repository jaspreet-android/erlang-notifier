%% SPDX-License-Identifier: Apache-2.0
%%
%% Credential loading and token caching for FCM (service account +
%% OAuth access token) and APNs (.p8 key + provider JWT). The gen_server
%% callbacks are driven directly; the OAuth token endpoint is mocked.
-module(notifier_credentials_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ENV_KEYS, [
    fcm_service_account_json,
    fcm_project_id,
    apns_auth_key_p8,
    apns_key_id,
    apns_team_id,
    apns_topic
]).

%% -------------------------------------------------------------------
%% Fixtures
%% -------------------------------------------------------------------

setup() ->
    Level = maps:get(level, logger:get_primary_config()),
    logger:set_primary_config(level, none),
    Dir = filename:join(
        filename:basedir(user_cache, "erlang_notifier_tests"),
        integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Dir),
    #{dir => Dir, level => Level}.

cleanup(#{dir := Dir, level := Level}) ->
    [application:unset_env(erlang_notifier, K) || K <- ?ENV_KEYS],
    file:del_dir_r(Dir),
    logger:set_primary_config(level, Level),
    try
        meck:unload(notifier_httpc)
    catch
        _:_ -> ok
    end,
    ok.

with_fixture(Tests) ->
    {foreach, fun setup/0, fun cleanup/1, [fun(Ctx) -> {Name, fun() -> T(Ctx) end} end || {Name, T} <- Tests]}.

write(#{dir := Dir}, Name, Bin) ->
    Path = filename:join(Dir, Name),
    ok = file:write_file(Path, Bin),
    Path.

set(K, V) -> application:set_env(erlang_notifier, K, V).

pem(Key) -> public_key:pem_encode([public_key:pem_entry_encode('PrivateKeyInfo', Key)]).

service_account(Ctx, Extra) ->
    SA = maps:merge(
        #{
            client_email => <<"notifier@proj.iam.gserviceaccount.com">>,
            private_key => pem(public_key:generate_key({rsa, 2048, 65537}))
        },
        Extra
    ),
    write(Ctx, "sa.json", jsx:encode(SA)).

token_reply(Token) ->
    {ok, {200, [], jsx:encode(#{access_token => Token, expires_in => 3600})}}.

mock_token_endpoint(Replies) ->
    meck:new(notifier_httpc, [non_strict]),
    meck:expect(notifier_httpc, post, 4, meck:seq(Replies)).

reply({reply, R, S}) -> {R, S}.

%% -------------------------------------------------------------------
%% FCM service account and OAuth token
%% -------------------------------------------------------------------

fcm_oauth_test_() ->
    with_fixture([
        {"no service account path: not configured", fun(_) ->
            {ok, S} = notifier_fcm_oauth:init([]),
            ?assertMatch({false, _}, reply(notifier_fcm_oauth:handle_call(configured, self(), S))),
            ?assertMatch(
                {{error, not_configured}, _}, reply(notifier_fcm_oauth:handle_call(get_token, self(), S))
            )
        end},
        {"unreadable, invalid or incomplete files are rejected", fun(Ctx) ->
            Paths = [
                filename:join(maps:get(dir, Ctx), "missing.json"),
                write(Ctx, "bad.json", <<"{not json">>),
                write(Ctx, "partial.json", jsx:encode(#{client_email => <<"x">>}))
            ],
            [
                begin
                    set(fcm_service_account_json, P),
                    {ok, S} = notifier_fcm_oauth:init([]),
                    ?assertEqual(undefined, maps:get(sa, S))
                end
             || P <- Paths
            ]
        end},
        {"project id comes from the service account unless configured", fun(Ctx) ->
            set(fcm_service_account_json, service_account(Ctx, #{project_id => <<"from-sa">>})),
            {ok, S1} = notifier_fcm_oauth:init([]),
            ?assertMatch({<<"from-sa">>, _}, reply(notifier_fcm_oauth:handle_call(project_id, self(), S1))),
            ?assertMatch({true, _}, reply(notifier_fcm_oauth:handle_call(configured, self(), S1))),
            set(fcm_project_id, <<"override">>),
            {ok, S2} = notifier_fcm_oauth:init([]),
            ?assertEqual(<<"override">>, maps:get(project_id, S2))
        end},
        {"access token is minted once, cached, and re-minted when stale or invalidated", fun(Ctx) ->
            set(fcm_service_account_json, service_account(Ctx, #{})),
            mock_token_endpoint([token_reply(<<"a1">>), token_reply(<<"a2">>), token_reply(<<"a3">>)]),
            {ok, S0} = notifier_fcm_oauth:init([]),
            {{ok, <<"a1">>}, S1} = reply(notifier_fcm_oauth:handle_call(get_token, self(), S0)),
            {{ok, <<"a1">>}, S1} = reply(notifier_fcm_oauth:handle_call(get_token, self(), S1)),
            ?assertEqual(1, meck:num_calls(notifier_httpc, post, 4)),
            %% The minted assertion is posted to Google's token endpoint.
            ?assertEqual(
                "https://oauth2.googleapis.com/token", meck:capture(first, notifier_httpc, post, 4, 1)
            ),
            Stale = S1#{expires_at := erlang:system_time(second) + 30},
            {{ok, <<"a2">>}, _} = reply(notifier_fcm_oauth:handle_call(get_token, self(), Stale)),
            {noreply, S2} = notifier_fcm_oauth:handle_cast(invalidate, S1),
            ?assertMatch({{ok, <<"a3">>}, _}, reply(notifier_fcm_oauth:handle_call(get_token, self(), S2)))
        end},
        {"token endpoint failures are returned and nothing is cached", fun(Ctx) ->
            set(fcm_service_account_json, service_account(Ctx, #{})),
            mock_token_endpoint([
                {ok, {400, [], <<"invalid_grant">>}},
                {ok, {200, [], jsx:encode(#{unexpected => true})}},
                {error, nxdomain}
            ]),
            {ok, S} = notifier_fcm_oauth:init([]),
            Call = fun() -> reply(notifier_fcm_oauth:handle_call(get_token, self(), S)) end,
            ?assertMatch({{error, {http_error, 400, <<"invalid_grant">>}}, S}, Call()),
            ?assertMatch({{error, {unexpected_token_response, _}}, S}, Call()),
            ?assertMatch({{error, nxdomain}, S}, Call())
        end},
        {"unknown messages are ignored", fun(_) ->
            {ok, S} = notifier_fcm_oauth:init([]),
            ?assertMatch({{error, unknown_call}, S}, reply(notifier_fcm_oauth:handle_call(nope, self(), S))),
            ?assertEqual({noreply, S}, notifier_fcm_oauth:handle_cast(nope, S)),
            ?assertEqual({noreply, S}, notifier_fcm_oauth:handle_info(nope, S))
        end}
    ]).

%% -------------------------------------------------------------------
%% APNs .p8 key and provider JWT
%% -------------------------------------------------------------------

configure_apns(Ctx) ->
    set(apns_auth_key_p8, write(Ctx, "AuthKey.p8", pem(public_key:generate_key({namedCurve, secp256r1})))),
    set(apns_key_id, <<"KEYID">>),
    set(apns_team_id, <<"TEAMID">>),
    set(apns_topic, <<"com.example.app">>).

apns_auth_test_() ->
    with_fixture([
        {"no key path: not configured and no topic", fun(_) ->
            {ok, S} = notifier_apns_auth:init([]),
            ?assertMatch({false, _}, reply(notifier_apns_auth:handle_call(configured, self(), S))),
            ?assertMatch({undefined, _}, reply(notifier_apns_auth:handle_call(topic, self(), S))),
            ?assertMatch(
                {{error, not_configured}, _}, reply(notifier_apns_auth:handle_call(get_token, self(), S))
            )
        end},
        {"unreadable or empty key files are rejected", fun(Ctx) ->
            configure_apns(Ctx),
            [
                begin
                    set(apns_auth_key_p8, P),
                    {ok, S} = notifier_apns_auth:init([]),
                    ?assertEqual(undefined, maps:get(key, S))
                end
             || P <- [
                    filename:join(maps:get(dir, Ctx), "missing.p8"), write(Ctx, "empty.p8", <<"no pem here">>)
                ]
            ]
        end},
        {"a key without key id, team id or topic is not enough", fun(Ctx) ->
            configure_apns(Ctx),
            set(apns_key_id, <<>>),
            {ok, S} = notifier_apns_auth:init([]),
            ?assertEqual(undefined, maps:get(key, S))
        end},
        {"provider JWT is minted, cached, and re-minted when old or invalidated", fun(Ctx) ->
            configure_apns(Ctx),
            {ok, S0} = notifier_apns_auth:init([]),
            ?assertMatch({true, _}, reply(notifier_apns_auth:handle_call(configured, self(), S0))),
            ?assertMatch(
                {<<"com.example.app">>, _}, reply(notifier_apns_auth:handle_call(topic, self(), S0))
            ),
            {{ok, T1}, S1} = reply(notifier_apns_auth:handle_call(get_token, self(), S0)),
            ?assertMatch({{ok, T1}, _}, reply(notifier_apns_auth:handle_call(get_token, self(), S1))),
            Old = S1#{minted_at := erlang:system_time(second) - 3600},
            {{ok, T2}, _} = reply(notifier_apns_auth:handle_call(get_token, self(), Old)),
            ?assertNotEqual(T1, T2),
            {noreply, S2} = notifier_apns_auth:handle_cast(invalidate, S1),
            ?assertEqual(undefined, maps:get(token, S2))
        end},
        {"unknown messages are ignored", fun(_) ->
            {ok, S} = notifier_apns_auth:init([]),
            ?assertMatch({{error, unknown_call}, S}, reply(notifier_apns_auth:handle_call(nope, self(), S))),
            ?assertEqual({noreply, S}, notifier_apns_auth:handle_cast(nope, S)),
            ?assertEqual({noreply, S}, notifier_apns_auth:handle_info(nope, S))
        end}
    ]).

%% invalidate/0 is a cast, so it is safe even before the servers start.
invalidate_without_server_test() ->
    ?assertEqual(ok, notifier_apns_auth:invalidate()),
    ?assertEqual(ok, notifier_fcm_oauth:invalidate()).
