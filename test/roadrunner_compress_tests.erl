-module(roadrunner_compress_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% Pure unit tests against `call/3` — no listener, no socket.
%% =============================================================================

passes_through_when_client_does_not_accept_gzip_test() ->
    Req = req([]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{Status, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(200, Status),
    %% Body was not compressed.
    ?assertEqual(iolist_to_binary(Body), iolist_to_binary(OutBody)),
    %% No Content-Encoding header added.
    ?assertEqual(false, lists:keymember(~"content-encoding", 1, Headers)).

compresses_when_client_accepts_gzip_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
    %% Round-trip via zlib:gunzip.
    ?assertEqual(iolist_to_binary(Body), zlib:gunzip(iolist_to_binary(OutBody))).

deflate_window_follows_body_size_test() ->
    %% A buffered body is compressed with the smallest window covering it
    %% plus deflate's 262-byte lookahead, which the zlib header's CINFO
    %% records (`(windowBits - 8) bsl 4 bor 8`): the threshold's 860 bytes
    %% take 2 KB, then each step to 32 KB, a byte either side. The data
    %% still inflates whole.
    Deflate = fun(Size) ->
        Body = binary:copy(~"a", Size),
        {{200, _, Out}, _} = roadrunner_compress:call(
            req([{~"accept-encoding", ~"deflate"}]), fun(R) -> {{200, [], Body}, R} end, undefined
        ),
        ?assertEqual(Body, zlib:uncompress(Out), Size),
        <<Cmf, _/binary>> = Out,
        Cmf bsr 4 + 8
    end,
    [
        ?assertEqual(Want, Deflate(Size), Size)
     || {Size, Want} <- [
            {860, 11},
            {(1 bsl 11) - 262, 11},
            {(1 bsl 11) - 261, 12},
            {(1 bsl 12) - 262, 12},
            {(1 bsl 12) - 261, 13},
            {(1 bsl 14) - 262, 14},
            {(1 bsl 14) - 261, 15},
            {100000, 15}
        ]
    ].

gzip_output_stays_as_small_as_the_full_window_test() ->
    %% A guard, not a regression test: on either side of each window step,
    %% both wrappers inflate whole, and this word-built text comes out no
    %% larger than `zlib:gzip/1` makes it (other text can take a few bytes
    %% more; `deflate_mem_level_follows_the_window_test` checks the settings).
    rand:seed(exsss, {11, 12, 13}),
    Words = [~"\"id\":", ~"\"name\":\"Item ", ~"\",\"price\":", ~"},{", ~"lorem ipsum "],
    [
        begin
            Text = iolist_to_binary(
                [lists:nth(rand:uniform(length(Words)), Words) || _ <- lists:seq(1, Size)]
            ),
            Body = binary:part(Text, 0, Size),
            Gzip = compressed(~"gzip", Body),
            ?assertEqual(Body, zlib:gunzip(Gzip), Size),
            ?assertEqual(Body, zlib:uncompress(compressed(~"deflate", Body)), Size),
            ?assert(byte_size(Gzip) =< byte_size(zlib:gzip(Body)), Size)
        end
     || Step <- [10, 11, 12, 13, 14, 15],
        Size <- [(1 bsl Step) - 263, (1 bsl Step) - 261],
        Size >= 860
    ].

deflate_mem_level_follows_the_window_test() ->
    %% `memLevel` is the window's `windowBits - 7`, 4 at the 2 KB window up
    %% to zlib's default 8 at 32 KB: the output is what zlib gives with
    %% those settings. Random bytes do not compress, so deflate stores them
    %% in a block per half window of symbols, and every block past the
    %% first adds 5 bytes; at the default 8 they would take one block.
    rand:seed(exsss, {14, 15, 16}),
    [
        begin
            Body = rand:bytes(Size),
            Gzip = compressed(~"gzip", Body),
            ?assertEqual(sized_deflate(Body, 16 + Bits, Bits - 7), Gzip, Size),
            ?assertEqual(Body, zlib:gunzip(Gzip), Size),
            Deflate = compressed(~"deflate", Body),
            ?assertEqual(sized_deflate(Body, Bits, Bits - 7), Deflate, Size),
            ?assertEqual(Body, zlib:uncompress(Deflate), Size),
            ?assertEqual(byte_size(zlib:gzip(Body)) + Extra, byte_size(Gzip), Size)
        end
     || {Size, Bits, Extra} <- [
            {1500, 11, 5},
            {(1 bsl 12) - 262, 12, 5},
            {(1 bsl 13) - 262, 13, 5},
            {(1 bsl 14) - 262, 14, 5},
            {100000, 15, 0}
        ]
    ].

compresses_when_gzip_listed_among_others_test() ->
    Req = req([{~"accept-encoding", ~"deflate, gzip, br"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

skips_when_only_other_encodings_offered_test() ->
    %% `br` is not supported (would require a Brotli NIF dep). When it's
    %% the only offer, no compression engages.
    Req = req([{~"accept-encoding", ~"br"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(undefined, header(~"content-encoding", Headers)).

compresses_with_deflate_when_only_deflate_offered_test() ->
    Req = req([{~"accept-encoding", ~"deflate"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"deflate", header(~"content-encoding", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
    %% RFC 9110 §8.4.1.3: deflate = zlib data format (RFC 1950) — round-
    %% trip via `zlib:uncompress/1`, NOT `zlib:unzip/1` (which expects
    %% raw deflate without the zlib header).
    ?assertEqual(iolist_to_binary(Body), zlib:uncompress(iolist_to_binary(OutBody))).

prefers_gzip_when_both_gzip_and_deflate_offered_test() ->
    %% Tie-break: gzip wins. See moduledoc rationale.
    Req = req([{~"accept-encoding", ~"deflate, gzip"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)),
    ?assertEqual(iolist_to_binary(Body), zlib:gunzip(iolist_to_binary(OutBody))).

%% ---- qvalue (RFC 9110 §12.5.3) tests ----

qvalue_zero_excludes_encoding_test() ->
    %% `gzip;q=0` is explicit refusal — must not engage gzip.
    Req = req([{~"accept-encoding", ~"gzip;q=0"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(undefined, header(~"content-encoding", Headers)).

higher_qvalue_wins_when_gzip_lower_test() ->
    %% deflate;q=0.8 beats gzip;q=0.5 — deflate engages despite the
    %% gzip-preferred tie-break (tie-break only applies to equal q).
    Req = req([{~"accept-encoding", ~"gzip;q=0.5, deflate;q=0.8"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"deflate", header(~"content-encoding", Headers)),
    ?assertEqual(iolist_to_binary(Body), zlib:uncompress(iolist_to_binary(OutBody))).

qvalue_grammar_edges_test() ->
    %% RFC 9110 §12.4.2 grammar edges through the negotiation: every
    %% arm of the binary qvalue parser, including the malformed
    %% fallbacks (which default to 1.0, the no-q default).
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    Winner = fun(AE) ->
        {{200, Headers, _}, _} =
            roadrunner_compress:call(req([{~"accept-encoding", AE}]), Next, undefined),
        header(~"content-encoding", Headers)
    end,
    %% `1.` / `1.00` / `1.000` are exactly 1.0 — beat a 0.9.
    ?assertEqual(~"gzip", Winner(~"gzip;q=1., deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=1.0, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=1.00, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=1.000, deflate;q=0.9")),
    %% Two- and three-digit fractions order correctly.
    ?assertEqual(~"deflate", Winner(~"gzip;q=0.85, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=0.125, deflate;q=0.1")),
    %% `0.` is an explicit refusal, same as `0`.
    ?assertEqual(undefined, Winner(~"gzip;q=0.")),
    %% Malformed values fall back to the default 1.0: a garbage
    %% suffix, a fraction after `1.` that isn't zeros, out-of-grammar
    %% integers, and non-digit fractions.
    ?assertEqual(~"gzip", Winner(~"gzip;q=0.8x, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=1.5, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=2, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=0.x9, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=0.9!!, deflate;q=0.9")),
    ?assertEqual(~"gzip", Winner(~"gzip;q=0.12!, deflate;q=0.9")).

equal_qvalues_tie_break_to_gzip_test() ->
    Req = req([{~"accept-encoding", ~"gzip;q=0.5, deflate;q=0.5"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

wildcard_with_positive_qvalue_accepts_supported_test() ->
    %% `*;q=1` covers any encoding the server supports — gzip wins
    %% the tie-break.
    Req = req([{~"accept-encoding", ~"*;q=1"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

wildcard_zero_excludes_unlisted_encodings_test() ->
    %% `*;q=0` says "any encoding I didn't explicitly list is forbidden".
    %% Without a positive gzip/deflate token, no compression engages.
    Req = req([{~"accept-encoding", ~"*;q=0"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(undefined, header(~"content-encoding", Headers)).

explicit_token_overrides_wildcard_test() ->
    %% `*;q=0, gzip;q=1` — the explicit gzip beats the wildcard refusal.
    Req = req([{~"accept-encoding", ~"*;q=0, gzip;q=1"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

absent_qvalue_defaults_to_one_test() ->
    %% `gzip` (no q) defaults to q=1 per RFC 9110 §12.5.3 — beats
    %% `deflate;q=0.5`.
    Req = req([{~"accept-encoding", ~"deflate;q=0.5, gzip"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

non_q_parameters_are_ignored_test() ->
    %% `gzip;something=value` (not q=) — q defaults to 1, gzip wins.
    Req = req([{~"accept-encoding", ~"gzip;level=fast"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

malformed_qvalue_falls_back_to_default_test() ->
    %% `q=garbage` is unparseable — fall back to default 1.0 so the
    %% encoding still engages (lenient handling of broken clients).
    Req = req([{~"accept-encoding", ~"gzip;q=garbage"}]),
    Body = big_body(),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, _OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

skips_when_response_already_encoded_test() ->
    %% Handler set Content-Encoding itself (e.g. served a pre-compressed asset).
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = zlib:gzip(big_body()),
    Headers0 = [{~"content-encoding", ~"gzip"}],
    Next = fun(R) -> {{200, Headers0, Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    %% Body and Content-Encoding unchanged.
    ?assertEqual(iolist_to_binary(Body), iolist_to_binary(OutBody)),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

skips_when_body_below_threshold_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = ~"tiny",
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(iolist_to_binary(Body), iolist_to_binary(OutBody)),
    ?assertEqual(undefined, header(~"content-encoding", Headers)),
    %% Vary still added so a cache keys on Accept-Encoding.
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)).

updates_content_length_on_compress_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = big_body(),
    OriginalLength = integer_to_binary(byte_size(iolist_to_binary(Body))),
    Headers0 = [
        {~"content-type", ~"text/plain"},
        {~"content-length", OriginalLength}
    ],
    Next = fun(R) -> {{200, Headers0, Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    NewLength = header(~"content-length", Headers),
    ?assertEqual(
        integer_to_binary(byte_size(iolist_to_binary(OutBody))),
        NewLength
    ),
    %% And it differs from the original (i.e. compression actually shrunk it).
    ?assert(byte_size(NewLength) =< byte_size(OriginalLength)).

body_just_below_threshold_not_compressed_test() ->
    %% Threshold is 860 bytes. Anything strictly less skips
    %% compression but still gets `Vary: Accept-Encoding` so caches
    %% key correctly.
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = binary:copy(~"a", 859),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(undefined, header(~"content-encoding", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
    ?assertEqual(Body, iolist_to_binary(OutBody)).

iolist_body_below_threshold_not_compressed_test() ->
    %% A small binary skips negotiation; an iolist has no free size, so it
    %% negotiates first and is still left uncompressed below the threshold.
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = [~"small", [~" iolist", ~" body"]],
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(undefined, header(~"content-encoding", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
    ?assertEqual(Body, OutBody).

body_at_threshold_compressed_test() ->
    %% Exactly 860 bytes — at the threshold, compression engages.
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Body = binary:copy(~"a", 860),
    Next = fun(R) -> {{200, [], Body}, R} end,
    {{200, Headers, OutBody}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)),
    ?assertEqual(Body, zlib:gunzip(iolist_to_binary(OutBody))).

adds_accept_encoding_to_the_vary_already_there_test_() ->
    %% RFC 9110 §12.5.5: a `Vary` that leaves out `Accept-Encoding` lets a
    %% cache serve the compressed variant to a client that did not ask for
    %% it. One field, not a second one.
    Vary = fun(Values) ->
        Headers = [{~"vary", V} || V <- Values],
        Next = fun(R) -> {{200, Headers, big_body()}, R} end,
        {{200, Buffered, _}, _} = roadrunner_compress:call(
            req([{~"accept-encoding", ~"gzip"}]), Next, undefined
        ),
        {Stream, gzip} = roadrunner_compress:stream_headers(
            req([{~"accept-encoding", ~"gzip"}]), Headers
        ),
        Got = proplists:get_all_values(~"vary", Stream),
        ?assertEqual(Got, proplists:get_all_values(~"vary", Buffered)),
        Got
    end,
    [
        ?_assertEqual(Want, Vary(Values))
     || {Values, Want} <- [
            {[~"Origin"], [~"Origin, Accept-Encoding"]},
            {[~"Origin", ~"Cookie"], [~"Origin, Accept-Encoding", ~"Cookie"]},
            {[~"Origin", ~"Cookie , accept-encoding"], [~"Origin", ~"Cookie , accept-encoding"]},
            {[~"*"], [~"*"]},
            %% A longer name that holds the token is another field.
            {[~"X-Accept-Encoding"], [~"X-Accept-Encoding, Accept-Encoding"]}
        ]
    ].

only_a_vary_field_varies_by_encoding_test() ->
    %% Another field that names `Accept-Encoding` says nothing about how the
    %% response varies: `Vary` still has to.
    Allow = {~"access-control-allow-headers", ~"Accept-Encoding"},
    {Headers, gzip} = roadrunner_compress:stream_headers(
        req([{~"accept-encoding", ~"gzip"}]), [Allow, {~"vary", ~"Origin"}]
    ),
    ?assertEqual(~"Origin, Accept-Encoding", header(~"vary", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"access-control-allow-headers", Headers)).

leaves_part_of_a_representation_alone_test_() ->
    %% RFC 9110 §14.4: a range counts the bytes of the representation it
    %% names, so its part cannot change encoding on its own.
    Accepts = req([{~"accept-encoding", ~"gzip"}]),
    Range = [{~"content-range", ~"bytes 0-1999/5000"}],
    Body = iolist_to_binary(big_body()),
    Varied = [{~"vary", ~"Accept-Encoding"} | Range],
    Call = fun(Response) ->
        element(1, roadrunner_compress:call(Accepts, fun(R) -> {Response, R} end, undefined))
    end,
    Fun = fun(Send) -> Send(Body, fin) end,
    [
        ?_assertEqual({206, Varied, Body}, Call({206, Range, Body})),
        %% `multipart/byteranges` names its ranges inside the body.
        ?_assertEqual({206, [{~"vary", ~"Accept-Encoding"}], Body}, Call({206, [], Body})),
        ?_assertEqual({stream, 206, Varied, Fun}, Call({stream, 206, Range, Fun})),
        ?_assertEqual(
            {stream, 206, [{~"vary", ~"Accept-Encoding"}], Fun}, Call({stream, 206, [], Fun})
        ),
        ?_assertEqual({Varied, Body}, roadrunner_compress:buffered(Accepts, Range, Body)),
        ?_assertEqual({Varied, none}, roadrunner_compress:stream_headers(Accepts, Range)),
        ?_assertEqual(
            {206, [{~"content-encoding", ~"br"}], Body},
            Call({206, [{~"content-encoding", ~"br"}], Body})
        )
    ].

a_304_carries_the_etag_its_200_had_test_() ->
    %% RFC 9110 §15.4.5. The tag the client sent back tells which of the two
    %% it was: a response this middleware leaves alone, such as a file's,
    %% keeps its strong one.
    Etag = fun(IfNoneMatch, Accepts, Tag) ->
        {{304, Headers, ~""}, _} = roadrunner_compress:call(
            req([{~"if-none-match", IfNoneMatch} | Accepts]),
            fun(R) -> {{304, [{~"etag", Tag}], ~""}, R} end,
            undefined
        ),
        ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
        header(~"etag", Headers)
    end,
    Gzip = [{~"accept-encoding", ~"gzip"}],
    [
        ?_assertEqual(~"W/\"v1\"", Etag(~"W/\"v1\"", Gzip, ~"\"v1\"")),
        ?_assertEqual(~"W/\"v1\"", Etag(~"\"v0\", W/\"v1\"", Gzip, ~"\"v1\"")),
        ?_assertEqual(~"W/\"v1\"", Etag(~"W/\"v1\"", Gzip, ~"W/\"v1\"")),
        ?_assertEqual(~"\"v1\"", Etag(~"\"v1\"", Gzip, ~"\"v1\"")),
        ?_assertEqual(~"\"v1\"", Etag(~"*", Gzip, ~"\"v1\"")),
        ?_assertEqual(~"\"v1\"", Etag(~"W/\"v1\"", [], ~"\"v1\""))
    ].

a_304_without_an_etag_or_a_condition_is_left_alone_test() ->
    Accepts = [{~"accept-encoding", ~"gzip"}],
    Call = fun(Headers) ->
        element(
            1,
            roadrunner_compress:call(
                req(Accepts), fun(R) -> {{304, Headers, ~""}, R} end, undefined
            )
        )
    end,
    Vary = {~"vary", ~"Accept-Encoding"},
    ?assertEqual({304, [Vary], ~""}, Call([])),
    ?assertEqual({304, [Vary, {~"etag", ~"\"v1\""}], ~""}, Call([{~"etag", ~"\"v1\""}])),
    ?assertEqual({304, [{~"content-encoding", ~"br"}], ~""}, Call([{~"content-encoding", ~"br"}])).

a_304_keeps_no_length_its_200_may_not_have_test_() ->
    %% RFC 9110 §8.6: only the length of the 200 is allowed, and that one may have
    %% been compressed.
    Length = fun(Accepts, Headers) ->
        {304, Sent, ~""} = middleware(req(Accepts), {
            304, [{~"content-length", ~"1280"} | Headers], ~""
        }),
        header(~"content-length", Sent)
    end,
    Gzip = [{~"accept-encoding", ~"gzip"}],
    [
        ?_assertEqual(undefined, Length(Gzip, [])),
        ?_assertEqual(~"1280", Length([], [])),
        ?_assertEqual(~"1280", Length(Gzip, [{~"content-encoding", ~"br"}])),
        ?_assertEqual(~"1280", Length(Gzip, [{~"repr-digest", ~"sha-256=:AAAA:"}]))
    ].

leaves_a_response_with_a_checksum_uncompressed_test_() ->
    %% It is that of the bytes the client gets (RFC 9530, RFC 3230 and RFC 1864).
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Vary = {~"vary", ~"Accept-Encoding"},
    [
        {Name, fun() ->
            Checksum = {Name, ~"sha-256=:AAAA:"},
            Headers = [{~"etag", ~"\"v1\""}, Checksum],
            Fun = fun(Send) -> Send(big_body(), fin) end,
            Body = big_body(),
            ?assertEqual(
                {200, [Vary | Headers], Body}, middleware(Req, {200, Headers, Body})
            ),
            ?assertEqual(
                {stream, 200, [Vary | Headers], Fun}, middleware(Req, {stream, 200, Headers, Fun})
            )
        end}
     || Name <- [~"content-digest", ~"repr-digest", ~"digest", ~"content-md5"]
    ].

weakens_a_strong_etag_when_it_compresses_test_() ->
    %% RFC 9110 §8.8.1: a strong validator names one exact sequence of bytes.
    Etag = fun(Request, Tag) ->
        {Buffered, _} = roadrunner_compress:buffered(Request, [{~"etag", Tag}], big_body()),
        {Stream, _} = roadrunner_compress:stream_headers(Request, [{~"etag", Tag}]),
        ?assertEqual(header(~"etag", Buffered), header(~"etag", Stream)),
        header(~"etag", Stream)
    end,
    Accepts = req([{~"accept-encoding", ~"gzip"}]),
    [
        ?_assertEqual(~"W/\"v1\"", Etag(Accepts, ~"\"v1\"")),
        ?_assertEqual(~"W/\"v1\"", Etag(Accepts, ~"W/\"v1\"")),
        ?_assertEqual(~"\"v1\"", Etag(req([]), ~"\"v1\""))
    ].

drops_the_length_of_a_stream_it_compresses_test() ->
    %% It counts the uncompressed body. HTTP/2 and HTTP/3 take a body of another length
    %% for a broken response (RFC 9113 §8.1.1, RFC 9114 §4.1.2).
    Length = fun(Request) ->
        Fun = fun(Send) -> Send(big_body(), fin) end,
        Sized = {stream, 200, [{~"content-length", ~"1280"}], Fun},
        {stream, 200, Headers, _} = middleware(Request, Sized),
        header(~"content-length", Headers)
    end,
    ?assertEqual(undefined, Length(req([{~"accept-encoding", ~"gzip"}]))),
    ?assertEqual(~"1280", Length(req([]))).

ends_a_stream_whose_fun_did_not_test_() ->
    Writes = fun(Encoding, Pieces) ->
        Self = self(),
        Fun = fun(Send) -> [ok = Send(Data, Flag) || {Data, Flag} <- Pieces] end,
        {stream, 200, _, Wrapped} = middleware(
            req([{~"accept-encoding", Encoding}]), {stream, 200, [], Fun}
        ),
        Wrapped(fun(Data, Flag) ->
            Self ! {write, iolist_to_binary(Data), Flag},
            ok
        end),
        writes()
    end,
    Body = fun(Sent) -> iolist_to_binary([Data || {Data, _} <- Sent]) end,
    [
        fun() ->
            Sent = Writes(~"gzip", [{~"hello ", nofin}, {~"world", nofin}]),
            ?assertMatch([{_, nofin}, {_, nofin}, {_, fin}], Sent),
            ?assertEqual(~"hello world", zlib:gunzip(Body(Sent)))
        end,
        fun() ->
            Sent = Writes(~"deflate", [{~"hello", nofin}]),
            ?assertMatch([{_, nofin}, {_, fin}], Sent),
            ?assertEqual(~"hello", zlib:uncompress(Body(Sent)))
        end,
        fun() ->
            Sent = Writes(~"gzip", []),
            ?assertMatch([{_, fin}], Sent),
            ?assertEqual(~"", zlib:gunzip(Body(Sent)))
        end,
        %% One that did is not ended twice.
        ?_assertMatch([{_, nofin}, {_, fin}], Writes(~"gzip", [{~"a", nofin}, {~"", fin}])),
        ?_assertMatch([{_, {fin, [_]}}], Writes(~"gzip", [{~"a", {fin, [{~"x", ~"y"}]}}]))
    ].

writes_no_end_to_a_response_without_content_test_() ->
    %% To HEAD and with a 204 or a 304, a fun that writes nothing sends nothing.
    [
        fun() ->
            Self = self(),
            Req = (req([{~"accept-encoding", ~"gzip"}]))#{method := Method},
            Response = {stream, Status, [], fun(_Send) -> ok end},
            {stream, Status, _, Wrapped} = middleware(Req, Response),
            _ = Wrapped(fun(Data, Flag) -> Self ! {write, iolist_to_binary(Data), Flag} end),
            ?assertEqual([], writes())
        end
     || {Method, Status} <- [{~"HEAD", 200}, {~"GET", 204}, {~"GET", 304}]
    ].

a_write_after_the_end_changes_nothing_test() ->
    %% It fails, and a fun that goes on all the same has a whole body, not a crash.
    Self = self(),
    Fun = fun(Send) ->
        ok = Send(~"all", fin),
        ?assertError(_, Send(~"more", nofin))
    end,
    {stream, 200, _, Wrapped} = middleware(
        req([{~"accept-encoding", ~"gzip"}]), {stream, 200, [], Fun}
    ),
    Wrapped(fun(Data, Flag) ->
        Self ! {write, iolist_to_binary(Data), Flag},
        ok
    end),
    [{Body, fin}] = writes(),
    ?assertEqual(~"all", zlib:gunzip(Body)).

does_not_end_a_stream_whose_fun_crashed_test() ->
    %% The client has to see that something is missing.
    Self = self(),
    Fun = fun(Send) ->
        ok = Send(~"half", nofin),
        error(crashed)
    end,
    {stream, 200, _, Wrapped} = middleware(
        req([{~"accept-encoding", ~"gzip"}]), {stream, 200, [], Fun}
    ),
    Send = fun(Data, Flag) ->
        Self ! {write, iolist_to_binary(Data), Flag},
        ok
    end,
    ?assertError(crashed, Wrapped(Send)),
    ?assertMatch([{_, nofin}], writes()).

stream_response_passes_through_when_client_does_not_accept_gzip_test() ->
    Req = req([]),
    Fun = fun(_Send) -> ok end,
    Next = fun(R) -> {{stream, 200, [], Fun}, R} end,
    {{stream, 200, Headers, OutFun}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    %% Same fun, no Content-Encoding added.
    ?assertEqual(Fun, OutFun),
    ?assertEqual(undefined, header(~"content-encoding", Headers)).

stream_response_passes_through_when_already_encoded_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Fun = fun(_Send) -> ok end,
    Headers0 = [{~"content-encoding", ~"gzip"}],
    Next = fun(R) -> {{stream, 200, Headers0, Fun}, R} end,
    {{stream, 200, Headers, OutFun}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    %% Already-encoded response is passed through verbatim.
    ?assertEqual(Fun, OutFun),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)).

stream_response_wrapped_with_gzip_test() ->
    %% When the client accepts gzip and the response isn't already
    %% encoded, the Send callback is wrapped with a deflate context.
    %% We capture what the wrapped Send writes "to the wire" (here a
    %% bag-of-bytes accumulator) and gunzip-verify it round-trips.
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Self = self(),
    Fun = fun(Send) ->
        ok = Send(~"hello ", nofin),
        ok = Send(~"world", fin)
    end,
    Next = fun(R) -> {{stream, 200, [], Fun}, R} end,
    {{stream, 200, Headers, WrappedFun}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"gzip", header(~"content-encoding", Headers)),
    ?assertEqual(~"Accept-Encoding", header(~"vary", Headers)),
    Capture = fun(Data, _Flag) ->
        Self ! {chunk, iolist_to_binary(Data)},
        ok
    end,
    WrappedFun(Capture),
    Compressed = collect_chunks(),
    ?assertEqual(~"hello world", zlib:gunzip(Compressed)).

stream_response_wrapped_with_deflate_test() ->
    %% Same as the gzip stream wrap test but for `Accept-Encoding: deflate`.
    %% Round-trip via `zlib:uncompress/1` (zlib-wrapped, not raw).
    Req = req([{~"accept-encoding", ~"deflate"}]),
    Self = self(),
    Fun = fun(Send) ->
        ok = Send(~"hello ", nofin),
        ok = Send(~"world", fin)
    end,
    Next = fun(R) -> {{stream, 200, [], Fun}, R} end,
    {{stream, 200, Headers, WrappedFun}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertEqual(~"deflate", header(~"content-encoding", Headers)),
    Capture = fun(Data, _Flag) ->
        Self ! {chunk, iolist_to_binary(Data)},
        ok
    end,
    WrappedFun(Capture),
    Compressed = collect_chunks(),
    ?assertEqual(~"hello world", zlib:uncompress(Compressed)).

%% What has gone out after a write is all of the text so far: zlib keeps no short write back.
stream_response_sends_each_write_at_once_test_() ->
    [
        {Name, fun() ->
            Fun = fun(Send) ->
                ok = Send(~"one ", nofin),
                ?assertEqual(~"one ", inflated(Bits, sent())),
                Before = sent(),
                ok = Send([<<>>, []], nofin),
                ?assertEqual(Before, sent()),
                ok = Send(~"two ", nofin),
                ?assertEqual(~"one two ", inflated(Bits, sent())),
                ok = Send(~"three", fin)
            end,
            ok = sent_through(Name, Fun, fun(Data) -> put(sent, [get(sent), Data]) end),
            ?assertEqual(~"one two three", inflated(Bits, sent()))
        end}
     || {Name, Bits} <- [{"gzip", 15 + 16}, {"deflate", 15}]
    ].

%% With nothing to write, a `Send` cannot tell that the client has left. The first write
%% always has something: the header of the compressed body.
stream_response_tells_a_short_write_that_the_client_left_test() ->
    Fun = fun(Send) ->
        ok = Send(~"tick", nofin),
        put(left, true),
        ?assertEqual({error, closed}, Send(~"tick", nofin))
    end,
    Write = fun(Data) -> get(left) =:= true andalso iolist_size(Data) > 0 andalso throw(closed) end,
    ok = sent_through("gzip", Fun, Write),
    erase(left).

%% Runs the fun of a stream response as the middleware wraps it.
sent_through(Encoding, Fun, Write) ->
    put(sent, []),
    Req = req([{~"accept-encoding", list_to_binary(Encoding)}]),
    Next = fun(R) -> {{stream, 200, [], Fun}, R} end,
    {{stream, 200, _, Wrapped}, _} = roadrunner_compress:call(Req, Next, undefined),
    Wrapped(fun(Data, _Fin) ->
        try Write(Data) of
            _ -> ok
        catch
            throw:closed -> {error, closed}
        end
    end),
    ok.

sent() ->
    iolist_to_binary(get(sent)).

inflated(WindowBits, Bytes) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, WindowBits),
    Text = iolist_to_binary(zlib:inflate(Z, Bytes)),
    ok = zlib:close(Z),
    Text.

stream_response_wrapped_with_gzip_passes_trailers_test() ->
    %% `{fin, Trailers}` finishes the deflate (just like `fin`) and
    %% forwards the trailers to the conn's real Send unchanged.
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Self = self(),
    Trailers = [{~"x-md5", ~"deadbeef"}],
    Fun = fun(Send) ->
        ok = Send(~"hello", {fin, Trailers})
    end,
    Next = fun(R) -> {{stream, 200, [], Fun}, R} end,
    {{stream, 200, _Headers, WrappedFun}, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    Capture = fun(Data, Flag) ->
        Self ! {emit, iolist_to_binary(Data), Flag},
        ok
    end,
    WrappedFun(Capture),
    receive
        {emit, Compressed, FinFlag} ->
            ?assertEqual({fin, Trailers}, FinFlag),
            ?assertEqual(~"hello", zlib:gunzip(Compressed))
    after 50 -> error(no_emit)
    end.

passes_loop_response_through_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Next = fun(R) -> {{loop, 200, [], state}, R} end,
    {Response, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertMatch({loop, 200, _, state}, Response).

passes_websocket_response_through_test() ->
    Req = req([{~"accept-encoding", ~"gzip"}]),
    Next = fun(R) -> {{websocket, some_mod, init_state}, R} end,
    {Response, _Req2} = roadrunner_compress:call(Req, Next, undefined),
    ?assertMatch({websocket, some_mod, init_state}, Response).

%% =============================================================================
%% End-to-end through roadrunner_listener.
%% =============================================================================

end_to_end_compresses_html_response_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(compress_e2e, #{
                port => 0,
                routes => roadrunner_compress_test_handler,
                middlewares => [roadrunner_compress]
            }),
            roadrunner_listener:port(compress_e2e)
        end,
        fun(_) -> ok = roadrunner_listener:stop(compress_e2e) end, fun(Port) ->
            {"compresses HTML response when client sends Accept-Encoding: gzip", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "GET / HTTP/1.1\r\nHost: x\r\n",
                        "Accept-Encoding: gzip\r\n",
                        "Connection: close\r\n\r\n"
                    >>
                ),
                Reply = recv_all(Sock, <<>>),
                ok = gen_tcp:close(Sock),
                {match, _} = re:run(Reply, ~"content-encoding: gzip", [caseless]),
                {match, _} = re:run(Reply, ~"vary: Accept-Encoding", [caseless]),
                %% Body comes after \r\n\r\n; gunzip should round-trip.
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                Decompressed = zlib:gunzip(Body),
                {match, _} = re:run(Decompressed, ~"<h1>arizona</h1>")
            end}
        end}.

%% --- helpers ---

%% --- the functions for a response sent another way ---

buffered_compresses_like_the_middleware_test() ->
    %% Same rules as a `{Status, Headers, Body}` through `call/3`: the
    %% body is gzipped, Content-Length follows it, Vary is added.
    Body = binary:copy(~"hello world ", 200),
    Req = req([{~"accept-encoding", ~"gzip"}]),
    {Headers, Compressed} = roadrunner_compress:buffered(
        Req, [{~"content-length", ~"2400"}], Body
    ),
    ?assertEqual(Body, zlib:gunzip(Compressed)),
    ?assertEqual({~"content-encoding", ~"gzip"}, lists:keyfind(~"content-encoding", 1, Headers)),
    ?assertEqual(
        {~"content-length", integer_to_binary(byte_size(Compressed))},
        lists:keyfind(~"content-length", 1, Headers)
    ),
    ?assertEqual({~"vary", ~"Accept-Encoding"}, lists:keyfind(~"vary", 1, Headers)),
    {Status, MwHeaders, MwBody} = middleware(Req, {200, [{~"content-length", ~"2400"}], Body}),
    ?assertEqual({200, Headers, Compressed}, {Status, MwHeaders, MwBody}).

buffered_leaves_small_unaccepted_and_encoded_bodies_test() ->
    Big = binary:copy(~"x", 2000),
    %% Below the threshold: only Vary.
    ?assertEqual(
        {[{~"vary", ~"Accept-Encoding"}], ~"short"},
        roadrunner_compress:buffered(req([{~"accept-encoding", ~"gzip"}]), [], ~"short")
    ),
    %% Not accepted: only Vary.
    ?assertEqual(
        {[{~"vary", ~"Accept-Encoding"}], Big}, roadrunner_compress:buffered(req([]), [], Big)
    ),
    %% Already encoded: untouched.
    Encoded = [{~"content-encoding", ~"br"}],
    ?assertEqual(
        {Encoded, Big},
        roadrunner_compress:buffered(req([{~"accept-encoding", ~"gzip"}]), Encoded, Big)
    ).

stream_headers_and_stream_deflate_compress_chunks_test() ->
    Req = req([{~"accept-encoding", ~"deflate"}]),
    {Headers, deflate} = roadrunner_compress:stream_headers(Req, [{~"x-a", ~"1"}]),
    ?assertEqual({~"content-encoding", ~"deflate"}, lists:keyfind(~"content-encoding", 1, Headers)),
    ?assertEqual({~"vary", ~"Accept-Encoding"}, lists:keyfind(~"vary", 1, Headers)),
    ?assertEqual({~"x-a", ~"1"}, lists:keyfind(~"x-a", 1, Headers)),
    Z = roadrunner_compress:stream_deflate(deflate),
    Wire = iolist_to_binary([zlib:deflate(Z, ~"chunk one, ", sync), zlib:deflate(Z, ~"two", finish)]),
    ok = zlib:close(Z),
    ?assertEqual(~"chunk one, two", zlib:uncompress(Wire)),
    G = roadrunner_compress:stream_deflate(gzip),
    Gz = iolist_to_binary(zlib:deflate(G, ~"gzipped", finish)),
    ok = zlib:close(G),
    ?assertEqual(~"gzipped", zlib:gunzip(Gz)).

stream_headers_without_an_encoding_test() ->
    %% Not accepted: Vary only, `none`. Already encoded: untouched, `none`.
    ?assertEqual(
        {[{~"vary", ~"Accept-Encoding"}], none}, roadrunner_compress:stream_headers(req([]), [])
    ),
    Encoded = [{~"content-encoding", ~"br"}],
    ?assertEqual(
        {Encoded, none},
        roadrunner_compress:stream_headers(req([{~"accept-encoding", ~"gzip"}]), Encoded)
    ).

writes() ->
    receive
        {write, Data, Flag} -> [{Data, Flag} | writes()]
    after 0 -> []
    end.

middleware(Req, Response) ->
    {Result, _} = roadrunner_compress:call(Req, fun(R) -> {Response, R} end, undefined),
    Result.

req(Headers) ->
    #{
        method => ~"GET",
        target => ~"/",
        version => {1, 1},
        headers => Headers
    }.

%% A body well above the 860-byte threshold so compression isn't skipped.
big_body() ->
    iolist_to_binary(lists:duplicate(80, ~"<h1>arizona</h1>")).

header(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, V} -> V;
        false -> undefined
    end.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 1000) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

collect_chunks() ->
    receive
        {chunk, Bytes} -> <<Bytes/binary, (collect_chunks())/binary>>
    after 50 -> <<>>
    end.

compressed(Encoding, Body) ->
    {{200, _, Out}, _} = roadrunner_compress:call(
        req([{~"accept-encoding", Encoding}]), fun(R) -> {{200, [], Body}, R} end, undefined
    ),
    Out.

sized_deflate(Body, WindowBits, MemLevel) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, WindowBits, MemLevel, default),
    Out = iolist_to_binary(zlib:deflate(Z, Body, finish)),
    ok = zlib:close(Z),
    Out.
