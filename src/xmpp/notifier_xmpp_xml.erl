%%%----------------------------------------------------------------------
%%% File    : notifier_xmpp_xml.erl
%%% Purpose : Minimal, bounded XMPP stream parser and serializer
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% A small incremental parser for the restricted XML of an XMPP stream
%%% (RFC 6120 section 11) and a serializer for outgoing stanzas.
%%%
%%% Why not xmerl: xmerl turns element and attribute names into atoms
%%% (unbounded atom creation from network input) and is not incremental.
%%%
%%% Safety properties:
%%% <ul>
%%%   <li>Names, attribute values and text stay binaries; no atoms are created.</li>
%%%   <li>DTDs, comments and processing instructions are rejected (only the
%%%       XML declaration before the stream header is accepted), so there is
%%%       no entity expansion; only the five predefined entities and
%%%       character references are decoded.</li>
%%%   <li>A top-level element larger than the configured limit, nesting
%%%       deeper than 16, more than 32 attributes or names longer than 256
%%%       bytes end the stream with an error.</li>
%%%   <li>Text and attribute values must be valid UTF-8.</li>
%%% </ul>
%%%
%%% Parsed elements are namespace-resolved maps:
%%% `#{name := Local, ns := Uri, attrs := #{RawName => Value}, children := [...]}'
%%% where `xmlns' declarations are removed from `attrs'.
%%% @end
-module(notifier_xmpp_xml).

-export([new/1, feed/2, encode/1, attr/2, child/3, children/1, text/1]).
-export_type([xmlel/0, build/0, event/0, parser/0]).

-define(NS_STREAM, <<"http://etherx.jabber.org/streams">>).
-define(NS_XML, <<"http://www.w3.org/XML/1998/namespace">>).
-define(MAX_DEPTH, 16).
-define(MAX_ATTRS, 32).
-define(MAX_NAME, 256).

-type xmlel() :: #{
    name := binary(),
    ns := binary(),
    attrs := #{binary() => binary()},
    children := [xmlel() | binary()]
}.
%% Outgoing element: {QName, Attributes, Children}.
-type build() :: {binary(), [{binary(), binary()}], [build() | binary()]}.
-type event() :: {stream_start, #{binary() => binary()}} | {element, xmlel()} | stream_end.
-opaque parser() :: #{buf := binary(), max := pos_integer(), ctx := undefined | closed | map()}.

%% @doc A parser for a new stream; `MaxBytes' bounds any one top-level element.
-spec new(pos_integer()) -> parser().
new(MaxBytes) ->
    #{buf => <<>>, max => MaxBytes, ctx => undefined}.

%% @doc Feed bytes; returns the complete events found so far.
-spec feed(binary(), parser()) -> {ok, [event()], parser()} | {error, atom()}.
feed(Data, #{buf := Buf} = P) ->
    try
        loop(P#{buf := <<Buf/binary, Data/binary>>}, [])
    catch
        throw:{bad, Reason} -> {error, Reason}
    end.

%% @doc Serialize an outgoing element (or text) to iodata.
-spec encode(build() | binary()) -> iodata().
encode({Name, Attrs, []}) ->
    [$<, Name, enc_attrs(Attrs), "/>"];
encode({Name, Attrs, Children}) ->
    [$<, Name, enc_attrs(Attrs), $>, [encode(C) || C <- Children], "</", Name, $>];
encode(Text) when is_binary(Text) ->
    escape(Text).

-spec attr(xmlel(), binary()) -> binary() | undefined.
attr(#{attrs := A}, Name) -> maps:get(Name, A, undefined).

%% @doc The first child element with this local name and namespace.
-spec child(xmlel(), binary(), binary()) -> xmlel() | undefined.
child(El, Name, Ns) ->
    case [C || #{name := N, ns := S} = C <- children(El), N =:= Name, S =:= Ns] of
        [C | _] -> C;
        [] -> undefined
    end.

-spec children(xmlel()) -> [xmlel()].
children(#{children := Cs}) -> [C || C <- Cs, is_map(C)].

-spec text(xmlel()) -> binary().
text(#{children := Cs}) -> iolist_to_binary([C || C <- Cs, is_binary(C)]).

%% -------------------------------------------------------------------

loop(#{buf := Buf0, max := Max, ctx := Ctx} = P, Acc) ->
    Buf = skip_ws(Buf0),
    case Buf of
        <<>> ->
            {ok, lists:reverse(Acc), P#{buf := <<>>}};
        _ ->
            case step(Buf, Ctx) of
                more when byte_size(Buf) > Max ->
                    bad(stanza_too_large);
                more ->
                    {ok, lists:reverse(Acc), P#{buf := Buf}};
                {Event, Rest, Ctx1} ->
                    ok = check(byte_size(Buf) - byte_size(Rest) =< Max, stanza_too_large),
                    Acc1 =
                        case Event of
                            skip -> Acc;
                            _ -> [Event | Acc]
                        end,
                    loop(P#{buf := Rest, ctx := Ctx1}, Acc1)
            end
    end.

step(_, closed) ->
    bad(data_after_stream_end);
step(B, Ctx) ->
    try
        do_step(B, Ctx)
    catch
        throw:more -> more
    end.

do_step(<<"<?", _/binary>> = B, undefined) ->
    case binary:match(B, <<"?>">>) of
        nomatch ->
            throw(more);
        {Pos, 2} ->
            <<Decl:Pos/binary, "?>", Rest/binary>> = B,
            case Decl of
                <<"<?xml", C, _/binary>> when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
                    {skip, Rest, undefined};
                _ ->
                    bad(forbidden_markup)
            end
    end;
do_step(<<"<", R0/binary>>, undefined) ->
    {QName, R1} = name(R0),
    {Attrs, R2, Empty} = attrs(R1, []),
    ok = check(not Empty, bad_stream_header),
    {Decls, Plain} = split_decls(Attrs),
    Ctx = maps:merge(#{<<"xml">> => ?NS_XML}, Decls),
    {Ns, Local} = resolve(QName, Ctx),
    ok = check(Ns =:= ?NS_STREAM andalso Local =:= <<"stream">>, bad_stream_header),
    {{stream_start, Plain}, R2, Ctx};
do_step(<<"</", R0/binary>>, Ctx) when is_map(Ctx) ->
    {QName, R1} = name(R0),
    case skip_ws(R1) of
        <<>> ->
            throw(more);
        <<">", R2/binary>> ->
            case resolve(QName, Ctx) of
                {?NS_STREAM, <<"stream">>} -> {stream_end, R2, closed};
                _ -> bad(mismatched_tag)
            end;
        _ ->
            bad(bad_tag)
    end;
do_step(<<"<", _/binary>> = B, Ctx) when is_map(Ctx) ->
    {El, Rest} = element(B, Ctx, 1),
    {{element, El}, Rest, Ctx};
do_step(_, _) ->
    bad(text_at_stream_level).

element(<<"<", R0/binary>>, Ctx0, Depth) ->
    ok = check(Depth =< ?MAX_DEPTH, too_deep),
    {QName, R1} = name(R0),
    {Attrs, R2, Empty} = attrs(R1, []),
    {Decls, Plain} = split_decls(Attrs),
    Ctx = maps:merge(Ctx0, Decls),
    {Ns, Local} = resolve(QName, Ctx),
    El = #{name => Local, ns => Ns, attrs => Plain, children => []},
    case Empty of
        true ->
            {El, R2};
        false ->
            {Children, R3} = content(R2, QName, Ctx, Depth, []),
            {El#{children := Children}, R3}
    end.

content(B, QName, Ctx, Depth, Acc) ->
    case B of
        <<>> ->
            throw(more);
        <<"</", R0/binary>> ->
            {Name, R1} = name(R0),
            case skip_ws(R1) of
                <<>> -> throw(more);
                <<">", R2/binary>> when Name =:= QName -> {lists:reverse(Acc), R2};
                _ -> bad(mismatched_tag)
            end;
        <<"<![CDATA[", R/binary>> ->
            case binary:match(R, <<"]]>">>) of
                nomatch ->
                    throw(more);
                {Pos, _} ->
                    <<T:Pos/binary, "]]>", R2/binary>> = R,
                    content(R2, QName, Ctx, Depth, add_text(utf8(T), Acc))
            end;
        <<"<!", _/binary>> when byte_size(B) < 9 ->
            case binary:longest_common_prefix([B, <<"<![CDATA[">>]) =:= byte_size(B) of
                true -> throw(more);
                false -> bad(forbidden_markup)
            end;
        <<"<!", _/binary>> ->
            bad(forbidden_markup);
        <<"<?", _/binary>> ->
            bad(forbidden_markup);
        <<"<", _/binary>> ->
            {Child, R} = element(B, Ctx, Depth + 1),
            content(R, QName, Ctx, Depth, [Child | Acc]);
        _ ->
            case binary:match(B, <<"<">>) of
                nomatch ->
                    throw(more);
                {Pos, _} ->
                    <<T:Pos/binary, R/binary>> = B,
                    content(R, QName, Ctx, Depth, add_text(unescape(T), Acc))
            end
    end.

add_text(<<>>, Acc) -> Acc;
add_text(T, [Prev | Acc]) when is_binary(Prev) -> [<<Prev/binary, T/binary>> | Acc];
add_text(T, Acc) -> [T | Acc].

name(B) -> name(B, 0).

name(B, N) ->
    case B of
        <<_:N/binary>> ->
            throw(more);
        <<Name:N/binary, C, _/binary>> ->
            case is_delim(C) of
                true when N =:= 0 ->
                    bad(bad_name);
                true ->
                    <<_:N/binary, Rest/binary>> = B,
                    {utf8(Name), Rest};
                false when N >= ?MAX_NAME ->
                    bad(name_too_long);
                false ->
                    name(B, N + 1)
            end
    end.

is_delim(C) ->
    lists:member(C, [$\s, $\t, $\r, $\n, $/, $>, $=, $<, $", $', $!, $?, $&]).

attrs(B0, Acc) ->
    B = skip_ws(B0),
    case B of
        <<>> ->
            throw(more);
        <<"/>", R/binary>> ->
            {lists:reverse(Acc), R, true};
        <<"/">> ->
            throw(more);
        <<"/", _/binary>> ->
            bad(bad_tag);
        <<">", R/binary>> ->
            {lists:reverse(Acc), R, false};
        _ when length(Acc) >= ?MAX_ATTRS ->
            bad(too_many_attrs);
        _ ->
            {Name, R1} = name(B),
            ok = check(not lists:keymember(Name, 1, Acc), duplicate_attr),
            case skip_ws(R1) of
                <<>> -> throw(more);
                <<"=", R2/binary>> -> attr_value(skip_ws(R2), Name, Acc);
                _ -> bad(bad_attr)
            end
    end.

attr_value(<<>>, _, _) ->
    throw(more);
attr_value(<<Q, R/binary>>, Name, Acc) when Q =:= $"; Q =:= $' ->
    case binary:match(R, <<Q>>) of
        nomatch ->
            throw(more);
        {Pos, _} ->
            <<Raw:Pos/binary, _, Rest/binary>> = R,
            ok = check(binary:match(Raw, <<"<">>) =:= nomatch, bad_attr_value),
            attrs(Rest, [{Name, unescape(Raw)} | Acc])
    end;
attr_value(_, _, _) ->
    bad(bad_attr_value).

%% xmlns declarations become namespace context; the rest are plain attributes.
split_decls(Attrs) ->
    lists:foldl(
        fun
            ({<<"xmlns">>, V}, {D, P}) ->
                {D#{<<>> => V}, P};
            ({<<"xmlns:", Prefix/binary>>, V}, {D, P}) ->
                ok = check(Prefix =/= <<>> andalso V =/= <<>>, bad_namespace_decl),
                {D#{Prefix => V}, P};
            ({K, V}, {D, P}) ->
                {D, P#{K => V}}
        end,
        {#{}, #{}},
        Attrs
    ).

resolve(QName, Ctx) ->
    case binary:split(QName, <<":">>, [global]) of
        [Local] ->
            {maps:get(<<>>, Ctx, <<>>), Local};
        [Prefix, Local] when Prefix =/= <<>>, Local =/= <<>> ->
            case maps:find(Prefix, Ctx) of
                {ok, Ns} -> {Ns, Local};
                error -> bad(unbound_prefix)
            end;
        _ ->
            bad(bad_name)
    end.

unescape(Bin) -> utf8(unescape(Bin, <<>>)).

unescape(Bin, Acc) ->
    case binary:match(Bin, <<"&">>) of
        nomatch ->
            <<Acc/binary, Bin/binary>>;
        {Pos, _} ->
            <<Pre:Pos/binary, "&", Rest/binary>> = Bin,
            case binary:match(Rest, <<";">>) of
                {Q, _} when Q =< 10 ->
                    <<Ent:Q/binary, ";", Rest2/binary>> = Rest,
                    unescape(Rest2, <<Acc/binary, Pre/binary, (entity(Ent))/binary>>);
                _ ->
                    bad(bad_entity)
            end
    end.

entity(<<"lt">>) -> <<"<">>;
entity(<<"gt">>) -> <<">">>;
entity(<<"amp">>) -> <<"&">>;
entity(<<"quot">>) -> <<"\"">>;
entity(<<"apos">>) -> <<"'">>;
entity(<<"#x", Hex/binary>>) -> char_ref(Hex, 16);
entity(<<"#", Dec/binary>>) -> char_ref(Dec, 10);
entity(_) -> bad(bad_entity).

char_ref(Digits, Base) ->
    C =
        try
            binary_to_integer(Digits, Base)
        catch
            error:badarg -> bad(bad_entity)
        end,
    ok = check(xml_char(C), bad_entity),
    <<C/utf8>>.

xml_char(C) ->
    C =:= 16#9 orelse C =:= 16#A orelse C =:= 16#D orelse
        (C >= 16#20 andalso C =< 16#D7FF) orelse
        (C >= 16#E000 andalso C =< 16#FFFD) orelse
        (C >= 16#10000 andalso C =< 16#10FFFF).

utf8(B) ->
    case unicode:characters_to_binary(B, utf8, utf8) of
        Bin when is_binary(Bin) -> Bin;
        _ -> bad(invalid_utf8)
    end.

skip_ws(<<C, R/binary>>) when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n -> skip_ws(R);
skip_ws(B) -> B.

enc_attrs(Attrs) ->
    [[$\s, K, "='", escape(V), $'] || {K, V} <- Attrs].

escape(B) ->
    <<<<(esc(C))/binary>> || <<C>> <= B>>.

esc($&) -> <<"&amp;">>;
esc($<) -> <<"&lt;">>;
esc($>) -> <<"&gt;">>;
esc($") -> <<"&quot;">>;
esc($') -> <<"&apos;">>;
esc(C) -> <<C>>.

check(true, _) -> ok;
check(false, Reason) -> bad(Reason).

-spec bad(atom()) -> no_return().
bad(Reason) -> throw({bad, Reason}).
