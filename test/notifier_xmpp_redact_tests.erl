%% SPDX-License-Identifier: Apache-2.0
-module(notifier_xmpp_redact_tests).

-include_lib("eunit/include/eunit.hrl").

-define(WITHHELD, <<"[details withheld: they may contain a credential too short to mask]">>).

min_length_is_four_test() ->
    ?assertEqual(4, notifier_xmpp_redact:min_mask_chars()).

empty_secret_is_ignored_test() ->
    ?assertEqual(<<"examples/xmpp ok">>, notifier_xmpp_redact:mask("examples/xmpp ok", [<<>>, ""])).

%% The bug this module fixes: a one-character password replaced every "x".
one_char_secret_does_not_garble_text_test() ->
    Text = "no dispatch within 20 s; see examples/xmpp",
    %% Not present: the text is printed unchanged.
    ?assertEqual(<<"ok: push enabled">>, notifier_xmpp_redact:mask("ok: push enabled", ["z"])),
    %% Present: never substituted character by character, and never shown.
    Out = notifier_xmpp_redact:mask(Text, ["x"]),
    ?assertEqual(?WITHHELD, Out),
    ?assertEqual(nomatch, binary:match(Out, <<"***">>)).

short_secrets_withhold_instead_of_mask_test() ->
    %% 2 and 3 characters: below the minimum.
    ?assertEqual(?WITHHELD, notifier_xmpp_redact:mask("login failed for ab", ["ab"])),
    ?assertEqual(?WITHHELD, notifier_xmpp_redact:mask("login failed for abc", ["abc"])),
    %% Counted in characters, not bytes: 3 non-ASCII characters are still short.
    ?assertEqual(?WITHHELD, notifier_xmpp_redact:mask(<<"pw ", "äöü"/utf8>>, [<<"äöü"/utf8>>])).

normal_length_secret_is_masked_test() ->
    ?assertEqual(<<"auth with *** failed">>, notifier_xmpp_redact:mask("auth with abcd failed", ["abcd"])),
    ?assertEqual(
        <<"secret *** rejected">>,
        notifier_xmpp_redact:mask("secret s3cr3t-value rejected", [<<"s3cr3t-value">>])
    ).

repeated_secret_is_masked_everywhere_test() ->
    ?assertEqual(
        <<"*** and *** and ***">>,
        notifier_xmpp_redact:mask("hunter22 and hunter22 and hunter22", ["hunter22", "hunter22"])
    ).

overlapping_secrets_longest_first_test() ->
    %% One secret contains another: the longer one must not leak a tail.
    ?assertEqual(<<"*** / ***">>, notifier_xmpp_redact:mask("token-abcd / abcd", ["abcd", "token-abcd"])).

mixed_short_and_long_test() ->
    %% A short value that does not occur does not block masking of the rest.
    ?assertEqual(<<"pw *** ok">>, notifier_xmpp_redact:mask("pw longpass ok", ["q", "longpass"])).

formatted_term_is_masked_test() ->
    Reason = {badmatch, #{secret => <<"very-secret">>, password => "p4ssword"}},
    Out = notifier_xmpp_redact:mask(io_lib:format("~0tP", [Reason, 20]), [<<"very-secret">>, "p4ssword"]),
    ?assertEqual(nomatch, binary:match(Out, <<"very-secret">>)),
    ?assertEqual(nomatch, binary:match(Out, <<"p4ssword">>)).

wrapped_secret_test() ->
    W = notifier_xmpp_redact:wrap(<<"very-secret">>),
    ?assertEqual(<<"very-secret">>, notifier_xmpp_redact:reveal(W)),
    ?assertEqual(<<"plain">>, notifier_xmpp_redact:reveal(<<"plain">>)),
    %% Printing the config (as a supervisor or crash report does) never
    %% shows the value.
    Printed = iolist_to_binary(io_lib:format("~p", [#{secret => W, domain => <<"push.example.com">>}])),
    ?assertEqual(nomatch, binary:match(Printed, <<"very-secret">>)),
    %% mask/2 accepts the wrapped form too.
    ?assertEqual(<<"x *** y">>, notifier_xmpp_redact:mask("x very-secret y", [W])).

scrub_cfg_test() ->
    ?assertEqual(
        #{secret => <<"***">>, port => 1}, notifier_xmpp_redact:scrub_cfg(#{secret => <<"abc">>, port => 1})
    ),
    ?assertEqual(#{port => 1}, notifier_xmpp_redact:scrub_cfg(#{port => 1})).

%% Crash reports and sys:get_state/1 go through format_status/1.
component_format_status_hides_secret_and_jobs_test() ->
    Status = #{state => sample_state(), message => x, reason => r, log => []},
    #{state := S} = notifier_xmpp_component:format_status(Status),
    Printed = iolist_to_binary(io_lib:format("~p", [S])),
    ?assertEqual(nomatch, binary:match(Printed, <<"very-secret">>)),
    ?assertEqual(nomatch, binary:match(Printed, <<"device-token-1">>)).

keeper_format_status_hides_secret_test() ->
    {ok, S0} = keeper_state(),
    #{state := S} = notifier_xmpp_keeper:format_status(#{state => S0}),
    Printed = iolist_to_binary(io_lib:format("~p", [S])),
    ?assertEqual(nomatch, binary:match(Printed, <<"very-secret">>)).

message_tag_test() ->
    ?assertEqual(connect, notifier_xmpp_redact:message_tag(connect)),
    ?assertEqual({tcp, '...'}, notifier_xmpp_redact:message_tag({tcp, sock, <<"<iq>token</iq>">>})),
    ?assertEqual(redacted, notifier_xmpp_redact:message_tag(<<"raw">>)),
    ?assertEqual(redacted, notifier_xmpp_redact:message_tag({<<"x">>, 1})).

%% mask/2 runs inside error handlers: it must never raise.
mask_never_raises_test() ->
    %% Not chardata at all.
    Out1 = notifier_xmpp_redact:mask({error, <<"very-secret">>, [1, 2]}, [<<"very-secret">>]),
    ?assert(is_binary(Out1)),
    ?assertEqual(nomatch, binary:match(Out1, <<"very-secret">>)),
    %% Invalid UTF-8 in the text and in a secret.
    Out2 = notifier_xmpp_redact:mask(<<255, "very-secret", 254>>, [<<255, 254, 253, 252>>, <<"very-secret">>]),
    ?assertEqual(nomatch, binary:match(Out2, <<"very-secret">>)),
    %% Garbage in the secrets list.
    ?assert(is_binary(notifier_xmpp_redact:mask("text", [{not_a, secret}, 42]))).

unicode_secret_is_masked_test() ->
    S = <<"pässördü"/utf8>>,
    ?assertEqual(<<"pw *** end"/utf8>>, notifier_xmpp_redact:mask(<<"pw ", S/binary, " end">>, [S])).

%% A crash while handling a stanza exits with a reason that carries no
%% stanza data (the proc_lib crash report prints the reason).
component_crash_reason_has_no_data_test() ->
    S0 = sample_state(),
    %% Corrupt `jobs' so the 'DOWN' clause raises {badmap, Jobs}.
    S = setelement(10, S0, {leak, <<"device-token-1">>}),
    Reason =
        try
            notifier_xmpp_component:handle_info({'DOWN', make_ref(), process, self(), normal}, S),
            no_exit
        catch
            exit:R -> R
        end,
    ?assertEqual({xmpp_component_crashed, error, badmap}, Reason).

%% sys:get_status/1 on a live keeper goes through format_status/1.
keeper_sys_get_status_hides_secret_test() ->
    meck:new(notifier_metrics, [passthrough, no_link]),
    meck:expect(notifier_metrics, xmpp_restart, fun() -> ok end),
    Cfg = #{
        secret => <<"very-secret">>, keeper_start => fun(_) -> {error, test} end, restart_min_ms => 60000
    },
    {ok, Pid} = gen_server:start(notifier_xmpp_keeper, Cfg, []),
    try
        Printed = iolist_to_binary(io_lib:format("~p", [sys:get_status(Pid)])),
        ?assertEqual(nomatch, binary:match(Printed, <<"very-secret">>))
    after
        gen_server:stop(Pid),
        meck:unload(notifier_metrics)
    end.

%% The production config path wraps the secret.
config_secret_is_wrapped_test() ->
    Keys = [
        {xmpp_component_domain, <<"push.example.com">>},
        {xmpp_component_secret, <<"very-secret">>},
        {xmpp_component_allowed_from, [<<"localhost">>]}
    ],
    [application:set_env(erlang_notifier, K, V) || {K, V} <- Keys],
    try
        {ok, #{secret := W} = Cfg} = notifier_config:xmpp_component_config(),
        ?assert(is_function(W, 0)),
        ?assertEqual(<<"very-secret">>, notifier_xmpp_redact:reveal(W)),
        Printed = iolist_to_binary(io_lib:format("~p", [{notifier_xmpp_sup, start_link, [Cfg]}])),
        ?assertEqual(nomatch, binary:match(Printed, <<"very-secret">>))
    after
        [application:unset_env(erlang_notifier, K) || {K, _} <- Keys]
    end.

%% A component state record as `notifier_xmpp_component' builds it, with a
%% plain (unwrapped) secret and one job whose IQ carries a token.
sample_state() ->
    notifier_xmpp_component:sample_state_for_test(
        #{secret => <<"very-secret">>, reconnect_min_ms => 1000},
        #{token => <<"device-token-1">>}
    ).

keeper_state() ->
    Cfg = #{
        secret => <<"very-secret">>, keeper_start => fun(_) -> {error, test} end, restart_min_ms => 60000
    },
    meck:new(notifier_metrics, [passthrough, no_link]),
    meck:expect(notifier_metrics, xmpp_restart, fun() -> ok end),
    %% init/1 traps exits and arms a restart timer: run it in a throwaway
    %% process so neither leaks into the test process.
    Self = self(),
    Pid = spawn(fun() -> Self ! {keeper_state, notifier_xmpp_keeper:init(Cfg)} end),
    try
        receive
            {keeper_state, Result} -> Result
        after 5000 -> error({keeper_init_timeout, Pid})
        end
    after
        meck:unload(notifier_metrics)
    end.
