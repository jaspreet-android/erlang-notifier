%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_redact.erl
%%% Purpose : Keep the component secret (and test credentials) out of
%%%           logs, crash reports and printed diagnostics
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Accidental-disclosure helpers. None of this is encryption or a
%%% security boundary: the secret is in the node's memory in clear, and
%%% anyone who can run code on the node (remote shell, `sys:get_state/1',
%%% `erlang:fun_info/1') can read it. The goal is only that ordinary
%%% diagnostics never print it.
%%% <ul>
%%%   <li>`wrap/1' / `reveal/1': the shared secret travels through the
%%%       supervisor child specs and process states inside a closure, so a
%%%       supervisor report, crash report or `sys:get_state/1' prints
%%%       `#Fun<...>' instead of the value. `reveal/1' also accepts a
%%%       plain binary (tests and scripts). It is called only where the
%%%       handshake digest is computed;</li>
%%%   <li>`scrub_cfg/1' and `message_tag/1': for `format_status/1';</li>
%%%   <li>`mask/2': replace known secret values in text that is about to
%%%       be printed. Values shorter than `?MIN_MASK_CHARS' characters are
%%%       not substituted (replacing every "e" would garble the text and
%%%       still reveal the value by its absence); if such a value occurs in
%%%       the text at all, the whole text is withheld instead. `mask/2'
%%%       never raises: on any internal error it withholds the text.</li>
%%% </ul>
%%% @end
-module(notifier_xmpp_redact).

-export([wrap/1, reveal/1, scrub_cfg/1, message_tag/1, mask/2, min_mask_chars/0]).

-define(MIN_MASK_CHARS, 4).
-define(MASK, <<"***">>).
-define(WITHHELD, <<"[details withheld: they may contain a credential too short to mask]">>).
-define(WITHHELD_ERROR, <<"[details withheld: they could not be masked]">>).

-type secret() :: binary() | fun(() -> binary()).
-export_type([secret/0]).

-spec wrap(binary()) -> fun(() -> binary()).
wrap(Secret) when is_binary(Secret) ->
    fun() -> Secret end.

-spec reveal(secret()) -> binary().
reveal(Secret) when is_binary(Secret) -> Secret;
reveal(Fun) when is_function(Fun, 0) -> Fun().

-spec scrub_cfg(term()) -> term().
scrub_cfg(#{secret := _} = Cfg) -> Cfg#{secret := ?MASK};
scrub_cfg(Other) -> Other.

%% @doc An atom (or `{Tag, ...}' reduced to `Tag') that is safe to print
%% in place of a message or exit reason that may carry stanza data.
-spec message_tag(term()) -> atom() | {atom(), '...'}.
message_tag(A) when is_atom(A) -> A;
message_tag(T) when is_tuple(T), tuple_size(T) > 0, is_atom(element(1, T)) -> {element(1, T), '...'};
message_tag(_) -> redacted.

-spec min_mask_chars() -> pos_integer().
min_mask_chars() -> ?MIN_MASK_CHARS.

%% @doc `Text' (chardata) with every occurrence of each secret replaced by
%% `***'. Empty values are ignored. Longer values are replaced first, so a
%% secret that contains another is masked whole.
-spec mask(unicode:chardata() | term(), [unicode:chardata() | secret()]) -> binary().
mask(Text, Secrets) ->
    try
        do_mask(Text, Secrets)
    catch
        _:_ -> ?WITHHELD_ERROR
    end.

do_mask(Text, Secrets) ->
    Bin = to_bin(Text),
    Values = lists:usort([V || S <- Secrets, V <- [to_bin(S)], V =/= <<>>]),
    {Short, Long} = lists:partition(fun(V) -> char_count(V) < ?MIN_MASK_CHARS end, Values),
    case lists:any(fun(V) -> binary:match(Bin, V) =/= nomatch end, Short) of
        true ->
            ?WITHHELD;
        false ->
            Ordered = lists:sort(fun(A, B) -> byte_size(A) >= byte_size(B) end, Long),
            Masked = lists:foldl(fun(V, Acc) -> binary:replace(Acc, V, ?MASK, [global]) end, Bin, Ordered),
            %% Defensive: if any value is still present, print nothing.
            case lists:any(fun(V) -> binary:match(Masked, V) =/= nomatch end, Ordered) of
                true -> ?WITHHELD_ERROR;
                false -> Masked
            end
    end.

%% Characters for valid UTF-8, bytes otherwise (never raises).
char_count(B) ->
    case unicode:characters_to_list(B) of
        L when is_list(L) -> length(L);
        _ -> byte_size(B)
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(F) when is_function(F, 0) -> reveal(F);
to_bin(Chars) ->
    Converted =
        try
            unicode:characters_to_binary(Chars)
        catch
            error:badarg -> not_chardata
        end,
    case Converted of
        B when is_binary(B) -> B;
        _ -> iolist_to_binary(io_lib:format("~0tp", [Chars]))
    end.
