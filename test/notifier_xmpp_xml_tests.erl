%% SPDX-License-Identifier: Apache-2.0
-module(notifier_xmpp_xml_tests).

-include_lib("eunit/include/eunit.hrl").

-define(HDR,
    <<"<?xml version='1.0'?><stream:stream xmlns:stream='http://etherx.jabber.org/streams' ",
        "xmlns='jabber:component:accept' from='push.example.com' id='abc'>">>
).

started() ->
    {ok, [{stream_start, #{<<"id">> := <<"abc">>}}], P} = notifier_xmpp_xml:feed(
        ?HDR, notifier_xmpp_xml:new(1024)
    ),
    P.

feed_all(Bin, P) ->
    notifier_xmpp_xml:feed(Bin, P).

stream_header_test() ->
    _ = started().

byte_by_byte_test() ->
    Bin = <<?HDR/binary, "<handshake/> <iq type='get' id='1'><query xmlns='q'/></iq></stream:stream>">>,
    {Events, _} = lists:foldl(
        fun(B, {Acc, P}) ->
            {ok, Es, P1} = notifier_xmpp_xml:feed(<<B>>, P),
            {Acc ++ Es, P1}
        end,
        {[], notifier_xmpp_xml:new(1024)},
        binary_to_list(Bin)
    ),
    ?assertMatch(
        [
            {stream_start, _},
            {element, #{name := <<"handshake">>, ns := <<"jabber:component:accept">>}},
            {element, #{name := <<"iq">>, children := [#{name := <<"query">>, ns := <<"q">>}]}},
            stream_end
        ],
        Events
    ).

namespaces_and_prefixes_test() ->
    {ok, [{element, El}], _} = feed_all(
        <<"<p:a xmlns:p='urn:p'><b/><p:c xmlns='urn:d'><e x='1'/></p:c></p:a>">>, started()
    ),
    ?assertMatch(#{name := <<"a">>, ns := <<"urn:p">>}, El),
    [B, C] = notifier_xmpp_xml:children(El),
    ?assertMatch(#{name := <<"b">>, ns := <<"jabber:component:accept">>}, B),
    ?assertMatch(#{name := <<"c">>, ns := <<"urn:p">>}, C),
    ?assertMatch(
        #{ns := <<"urn:d">>, attrs := #{<<"x">> := <<"1">>}}, notifier_xmpp_xml:child(C, <<"e">>, <<"urn:d">>)
    ).

entities_and_cdata_test() ->
    {ok, [{element, El}], _} = feed_all(
        <<"<m a='&lt;&amp;&quot;'>x &gt; &#65;&#x42; <![CDATA[<raw>]]></m>">>, started()
    ),
    ?assertEqual(<<"<&\"">>, notifier_xmpp_xml:attr(El, <<"a">>)),
    ?assertEqual(<<"x > AB <raw>">>, notifier_xmpp_xml:text(El)).

utf8_text_test() ->
    {ok, [{element, El}], _} = feed_all(<<"<m>h\xc3\xa9</m>">>, started()),
    ?assertEqual(<<"h\xc3\xa9">>, notifier_xmpp_xml:text(El)).

rejects_test_() ->
    Bad = [
        {forbidden_markup, <<"<m><!-- c --></m>">>},
        {forbidden_markup, <<"<m><?pi x?></m>">>},
        {forbidden_markup, <<"<m><!DOCTYPE x></m>">>},
        {bad_entity, <<"<m>&ent;</m>">>},
        {bad_entity, <<"<m>&#0;</m>">>},
        {unbound_prefix, <<"<x:m/>">>},
        {mismatched_tag, <<"<m></n>">>},
        {duplicate_attr, <<"<m a='1' a='2'/>">>},
        {invalid_utf8, <<"<m>", 255, "</m>">>},
        {bad_attr_value, <<"<m a='<'/>">>},
        {text_at_stream_level, <<"hello">>}
    ],
    [?_assertEqual({error, R}, feed_all(B, started())) || {R, B} <- Bad].

doctype_before_stream_rejected_test() ->
    ?assertMatch(
        {error, _}, notifier_xmpp_xml:feed(<<"<!DOCTYPE x [<!ENTITY a 'b'>]>">>, notifier_xmpp_xml:new(1024))
    ).

wrong_stream_header_test() ->
    ?assertEqual(
        {error, bad_stream_header},
        notifier_xmpp_xml:feed(<<"<stream xmlns='jabber:client'>">>, notifier_xmpp_xml:new(1024))
    ).

too_large_complete_test() ->
    Big = binary:copy(<<"a">>, 2000),
    ?assertEqual({error, stanza_too_large}, feed_all(<<"<m>", Big/binary, "</m>">>, started())).

too_large_incomplete_test() ->
    Big = binary:copy(<<"a">>, 2000),
    ?assertEqual({error, stanza_too_large}, feed_all(<<"<m>", Big/binary>>, started())).

too_deep_test() ->
    Open = binary:copy(<<"<a>">>, 20),
    ?assertEqual({error, too_deep}, feed_all(Open, started())).

data_after_stream_end_test() ->
    ?assertEqual({error, data_after_stream_end}, feed_all(<<"</stream:stream><m/>">>, started())).

encode_escapes_test() ->
    Out = iolist_to_binary(
        notifier_xmpp_xml:encode(
            {<<"iq">>, [{<<"id">>, <<"a'<">>}], [{<<"b">>, [], [<<"x&y">>]}, {<<"c">>, [], []}]}
        )
    ),
    ?assertEqual(<<"<iq id='a&apos;&lt;'><b>x&amp;y</b><c/></iq>">>, Out),
    {ok, [{element, El}], _} = feed_all(Out, started()),
    ?assertEqual(<<"a'<">>, notifier_xmpp_xml:attr(El, <<"id">>)).
