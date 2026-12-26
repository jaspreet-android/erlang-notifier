%% SPDX-License-Identifier: Apache-2.0
-module(notifier_xmpp_push_tests).

-include_lib("eunit/include/eunit.hrl").

-define(CFG, #{
    domain => <<"push.example.com">>,
    allowed_from => [<<"localhost">>],
    include_summary => false
}).

parse(Xml) ->
    {ok, [_], P} = notifier_xmpp_xml:feed(
        <<"<stream:stream xmlns='jabber:component:accept' ",
            "xmlns:stream='http://etherx.jabber.org/streams' id='s'>">>,
        notifier_xmpp_xml:new(65536)
    ),
    {ok, [{element, El}], _} = notifier_xmpp_xml:feed(iolist_to_binary(Xml), P),
    El.

field(Var, Value) ->
    ["<field var='", Var, "'><value>", Value, "</value></field>"].

opts_form(Fields) ->
    [
        "<publish-options><x xmlns='jabber:x:data' type='submit'>",
        field("FORM_TYPE", "http://jabber.org/protocol/pubsub#publish-options"),
        Fields,
        "</x></publish-options>"
    ].

publish(From, Options) ->
    publish(From, <<"push.example.com">>, Options).

publish(From, To, Options) ->
    parse([
        "<iq type='set' id='p1' from='",
        From,
        "' to='",
        To,
        "'>",
        "<pubsub xmlns='http://jabber.org/protocol/pubsub'><publish node='n1'><item>",
        "<notification xmlns='urn:xmpp:push:0'><x xmlns='jabber:x:data' type='form'>",
        field("FORM_TYPE", "urn:xmpp:push:summary"),
        field("message-count", "3"),
        field("last-message-sender", "bob@localhost/phone"),
        field("last-message-body", "hello"),
        "</x></notification></item></publish>",
        Options,
        "</pubsub></iq>"
    ]).

handle(El) -> notifier_xmpp_push:handle(El, ?CFG).

reply_has(Reply, Sub) ->
    binary:match(iolist_to_binary(notifier_xmpp_xml:encode(Reply)), Sub) =/= nomatch.

valid_publish_test() ->
    {publish, Job} = handle(publish(<<"localhost">>, opts_form(field("token", "tok-123")))),
    ?assertMatch(
        #{
            iq := #{id := <<"p1">>, from := <<"localhost">>},
            node := <<"n1">>,
            token := <<"tok-123">>,
            platform := <<"unknown">>,
            summary := #{<<"message_count">> := <<"3">>, <<"last_message_body">> := <<"hello">>}
        },
        Job
    ).

platform_and_provider_test() ->
    Opts = opts_form([field("token", "t"), field("provider", "fcm"), field("platform", "android")]),
    ?assertMatch({publish, #{platform := <<"android">>}}, handle(publish(<<"localhost">>, Opts))).

allowed_domain_case_insensitive_test() ->
    ?assertMatch({publish, _}, handle(publish(<<"LocalHost">>, opts_form(field("token", "t"))))).

rejections_test_() ->
    T = field("token", "t"),
    Cases = [
        {sender_forbidden, <<"auth">>, <<"forbidden">>, publish(<<"evil.example">>, opts_form(T))},
        {sender_forbidden, <<"auth">>, <<"forbidden">>, publish(<<"user@localhost">>, opts_form(T))},
        {sender_forbidden, <<"auth">>, <<"forbidden">>, publish(<<"localhost/res">>, opts_form(T))},
        {sender_forbidden, <<"auth">>, <<"forbidden">>, publish(<<"sub.localhost">>, opts_form(T))},
        {wrong_recipient, <<"cancel">>, <<"item-not-found">>,
            publish(<<"localhost">>, <<"other.example.com">>, opts_form(T))},
        {missing_token, <<"modify">>, <<"bad-request">>, publish(<<"localhost">>, opts_form([]))},
        {invalid_token, <<"modify">>, <<"bad-request">>,
            publish(<<"localhost">>, opts_form(field("token", "has space")))},
        {invalid_token, <<"modify">>, <<"bad-request">>,
            publish(
                <<"localhost">>, opts_form(["<field var='token'><value>a</value><value>b</value></field>"])
            )},
        {unsupported_provider, <<"cancel">>, <<"feature-not-implemented">>,
            publish(<<"localhost">>, opts_form([T, field("provider", "apns_voip")]))},
        {invalid_platform, <<"modify">>, <<"bad-request">>,
            publish(<<"localhost">>, opts_form([T, field("platform", "symbian")]))},
        {missing_publish_options, <<"modify">>, <<"bad-request">>, publish(<<"localhost">>, [])},
        {bad_publish_options, <<"modify">>, <<"bad-request">>,
            publish(<<"localhost">>, [
                "<publish-options><x xmlns='jabber:x:data' type='submit'>",
                field("FORM_TYPE", "urn:other"),
                T,
                "</x></publish-options>"
            ])},
        {bad_publish_options, <<"modify">>, <<"bad-request">>,
            publish(<<"localhost">>, ["<publish-options><x xmlns='urn:wrong'/></publish-options>"])}
    ],
    [
        ?_test(begin
            {reply, Reply, R} = handle(El),
            ?assertEqual(Reason, R),
            ?assert(reply_has(Reply, <<"type='error'">>)),
            ?assert(reply_has(Reply, <<"<error type='", Type/binary, "'><", Cond/binary>>)),
            ?assert(reply_has(Reply, <<"from='">>)),
            ?assert(reply_has(Reply, <<"id='p1'">>))
        end)
     || {Reason, Type, Cond, El} <- Cases
    ].

wrong_pubsub_namespace_test() ->
    El = parse(
        "<iq type='set' id='p1' from='localhost' to='push.example.com'>"
        "<pubsub xmlns='http://jabber.org/protocol/pubsub#owner'/></iq>"
    ),
    ?assertMatch({reply, _, unsupported_iq}, handle(El)).

missing_notification_test() ->
    El = parse([
        "<iq type='set' id='p1' from='localhost' to='push.example.com'>",
        "<pubsub xmlns='http://jabber.org/protocol/pubsub'><publish node='n1'><item/></publish>",
        opts_form(field("token", "t")),
        "</pubsub></iq>"
    ]),
    ?assertMatch({reply, _, missing_notification}, handle(El)).

drops_test_() ->
    [
        ?_assertMatch(
            {drop, iq_response},
            handle(parse("<iq type='result' id='1' from='localhost' to='push.example.com'/>"))
        ),
        ?_assertMatch(
            {drop, iq_response},
            handle(parse("<iq type='error' id='1' from='localhost' to='push.example.com'/>"))
        ),
        ?_assertMatch(
            {drop, bad_iq_addressing},
            handle(parse("<iq type='set' from='localhost' to='push.example.com'/>"))
        ),
        ?_assertMatch({drop, bad_iq_type}, handle(parse("<iq type='bogus' id='1'/>"))),
        ?_assertMatch({drop, unsupported_stanza}, handle(parse("<message from='localhost'/>"))),
        ?_assertMatch({drop, unknown_element}, handle(parse("<foo xmlns='urn:x'/>")))
    ].

disco_info_test() ->
    El = parse(
        "<iq type='get' id='d1' from='localhost' to='push.example.com'>"
        "<query xmlns='http://jabber.org/protocol/disco#info'/></iq>"
    ),
    {reply, Reply, disco_info} = handle(El),
    ?assert(reply_has(Reply, <<"type='result'">>)),
    ?assert(reply_has(Reply, <<"var='urn:xmpp:push:0'">>)).

build_event_default_excludes_private_summary_test() ->
    {publish, Job} = handle(publish(<<"localhost">>, opts_form(field("token", "tok-123")))),
    {ok, Event, Target} = notifier_xmpp_push:build_event(Job, ?CFG),
    ?assertMatch(#{token := <<"tok-123">>, provider := fcm, platform := <<"unknown">>}, Target),
    ?assertMatch(#{type := data, priority := high, providers := [fcm], user_ids := []}, Event),
    Data = maps:get(data, Event),
    ?assertEqual(<<"3">>, maps:get(<<"message_count">>, Data)),
    ?assertEqual(<<"n1">>, maps:get(<<"xmpp_node">>, Data)),
    ?assertNot(maps:is_key(<<"last_message_body">>, Data)),
    ?assertNot(maps:is_key(<<"last_message_sender">>, Data)).

build_event_with_summary_test() ->
    {publish, Job} = handle(publish(<<"localhost">>, opts_form(field("token", "t")))),
    {ok, #{data := Data}, _} = notifier_xmpp_push:build_event(Job, maps:put(include_summary, true, ?CFG)),
    ?assertEqual(<<"hello">>, maps:get(<<"last_message_body">>, Data)),
    ?assertEqual(<<"bob@localhost/phone">>, maps:get(<<"last_message_sender">>, Data)).

outcome_mapping_test_() ->
    Iq = #{id => <<"p1">>, from => <<"localhost">>, to => <<"push.example.com">>},
    Cases = [
        {ok, delivered, <<"type='result'">>},
        {{dead, unregistered, x}, token_dead, <<"<error type='cancel'><item-not-found">>},
        {{dead, invalid_token, x}, token_dead, <<"<error type='cancel'>">>},
        {{failed, unavailable, x}, delivery_failed, <<"<error type='wait'><internal-server-error">>},
        {{failed, auth_error, x}, delivery_failed, <<"<error type='wait'>">>},
        {{failed, not_configured, x}, delivery_failed, <<"<error type='wait'>">>},
        {{failed, internal_error, x}, delivery_failed, <<"<error type='wait'>">>},
        {timeout, timeout, <<"<error type='wait'><remote-server-timeout">>},
        {overloaded, overloaded, <<"<error type='wait'><resource-constraint">>},
        {worker_crashed, worker_crashed, <<"<error type='wait'>">>}
    ],
    [
        ?_test(begin
            {Reply, L} = notifier_xmpp_push:outcome_reply(Outcome, Iq),
            ?assertEqual(Label, L),
            ?assert(reply_has(Reply, Sub)),
            ?assert(reply_has(Reply, <<"from='push.example.com' to='localhost'">>))
        end)
     || {Outcome, Label, Sub} <- Cases
    ].

%% Regression: the real path publish -> notifier_dispatch:deliver/2 ->
%% notifier_fcm:send/2 when FCM has no credentials or no project id.
%% The provider reports {failed, not_configured, _}; the publish must be
%% answered wait/internal-server-error so mod_push keeps the session.
fcm_not_configured_end_to_end_test_() ->
    {foreach,
        fun() ->
            meck:new(notifier_fcm_oauth, [non_strict]),
            meck:expect(notifier_fcm_oauth, invalidate, 0, ok),
            meck:new(notifier_httpc, [non_strict]),
            meck:expect(notifier_httpc, post, 4, {error, must_not_be_called})
        end,
        fun(_) -> meck:unload([notifier_fcm_oauth, notifier_httpc]) end, [
            {"no service account", fun() ->
                meck:expect(notifier_fcm_oauth, get_token, 0, {error, not_configured}),
                meck:expect(notifier_fcm_oauth, project_id, 0, undefined),
                assert_not_configured(fcm_credentials_missing)
            end},
            {"service account without project id", fun() ->
                meck:expect(notifier_fcm_oauth, get_token, 0, {ok, <<"access">>}),
                meck:expect(notifier_fcm_oauth, project_id, 0, undefined),
                assert_not_configured(no_project_id)
            end}
        ]}.

assert_not_configured(Detail) ->
    {publish, #{iq := Iq} = Job} = handle(publish(<<"localhost">>, opts_form(field("token", "tok-123456")))),
    {ok, Event, Target} = notifier_xmpp_push:build_event(Job, ?CFG),
    Outcome = notifier_dispatch:deliver(Event, Target),
    ?assertEqual({failed, not_configured, Detail}, Outcome),
    ?assertNot(meck:called(notifier_httpc, post, '_')),
    {Reply, Label} = notifier_xmpp_push:outcome_reply(Outcome, Iq),
    ?assertEqual(delivery_failed, Label),
    ?assert(reply_has(Reply, <<"<error type='wait'><internal-server-error">>)).

config_validation_test_() ->
    {setup,
        fun() ->
            Keys = [
                xmpp_component_domain, xmpp_component_secret, xmpp_component_allowed_from, xmpp_component_host
            ],
            [application:unset_env(erlang_notifier, K) || K <- Keys],
            Keys
        end,
        fun(Keys) -> [application:unset_env(erlang_notifier, K) || K <- Keys] end, [
            ?_test(begin
                {error, Errs} = notifier_config:xmpp_component_config(),
                ?assert(lists:member(xmpp_component_domain_invalid, Errs)),
                ?assert(lists:member(xmpp_component_secret_missing, Errs)),
                ?assert(lists:member(xmpp_component_allowed_from_invalid, Errs))
            end),
            ?_test(begin
                application:set_env(erlang_notifier, xmpp_component_domain, <<"Push.Example.com">>),
                application:set_env(erlang_notifier, xmpp_component_secret, <<"s">>),
                application:set_env(erlang_notifier, xmpp_component_allowed_from, [<<"*.example.com">>]),
                ?assertEqual(
                    {error, [xmpp_component_allowed_from_invalid]}, notifier_config:xmpp_component_config()
                ),
                application:set_env(erlang_notifier, xmpp_component_allowed_from, [<<"LocalHost">>]),
                {ok, Cfg} = notifier_config:xmpp_component_config(),
                ?assertMatch(#{domain := <<"push.example.com">>, allowed_from := [<<"localhost">>]}, Cfg)
            end),
            ?_assertNot(notifier_config:xmpp_enabled())
        ]}.

%% Regression: a delivery worker must survive the supervisor's shutdown
%% signal long enough to finish (the sup gives it 5 s, then kills it).
worker_survives_shutdown_signal_test() ->
    Self = self(),
    {ok, Pid} = notifier_xmpp_sup:start_worker_link(fun() ->
        Self ! {started, self()},
        receive
            finish -> Self ! {done, self()}
        end
    end),
    unlink(Pid),
    %% The fun runs only after the worker has set trap_exit.
    receive
        {started, Pid} -> ok
    after 1000 -> ?assert(false)
    end,
    exit(Pid, shutdown),
    timer:sleep(20),
    ?assert(is_process_alive(Pid)),
    Pid ! finish,
    receive
        {done, Pid} -> ok
    after 1000 -> ?assert(false)
    end.
