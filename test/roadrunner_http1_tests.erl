-module(roadrunner_http1_tests).

-include_lib("eunit/include/eunit.hrl").

%% --- happy path ---

parses_minimal_get_test() ->
    ?assertEqual(
        {ok, ~"GET", ~"/", {1, 1}, ~""},
        roadrunner_http1:parse_request_line(~"GET / HTTP/1.1\r\n")
    ).

parses_post_with_target_and_leftover_test() ->
    ?assertEqual(
        {ok, ~"POST", ~"/api/users", {1, 0}, ~"leftover"},
        roadrunner_http1:parse_request_line(~"POST /api/users HTTP/1.0\r\nleftover")
    ).

stops_at_first_crlf_test() ->
    %% Property the next parser (parse_headers/1) relies on: anything after
    %% the first CRLF must come back unchanged in Rest.
    ?assertEqual(
        {ok, ~"GET", ~"/", {1, 1}, ~"Host: x\r\nAccept: */*\r\n\r\n"},
        roadrunner_http1:parse_request_line(~"GET / HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\n")
    ).

tolerates_one_leading_crlf_test() ->
    %% RFC 7230 §3.5: server SHOULD ignore one empty line before the
    %% request-line.
    ?assertEqual(
        {ok, ~"GET", ~"/", {1, 1}, ~""},
        roadrunner_http1:parse_request_line(~"\r\nGET / HTTP/1.1\r\n")
    ).

rejects_two_leading_crlfs_test() ->
    %% Tolerance is bounded — two consecutive CRLFs leave a malformed
    %% request-line which still fails. Prevents a slowloris-style
    %% padding vector.
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"\r\n\r\nGET / HTTP/1.1\r\n")
    ).

at_size_limit_accepted_test() ->
    %% Boundary: 8192-byte request line (target padded to fill it) must pass.
    Pad = binary:copy(~"a", 8192 - byte_size(~"GET / HTTP/1.1")),
    Bin = <<"GET /", Pad/binary, " HTTP/1.1\r\n">>,
    ?assertMatch({ok, ~"GET", _, {1, 1}, ~""}, roadrunner_http1:parse_request_line(Bin)).

parses_common_methods_test_() ->
    Methods = [~"GET", ~"POST", ~"PUT", ~"DELETE", ~"PATCH", ~"HEAD", ~"OPTIONS"],
    [
        ?_assertEqual(
            {ok, M, ~"/", {1, 1}, ~""},
            roadrunner_http1:parse_request_line(<<M/binary, " / HTTP/1.1\r\n">>)
        )
     || M <- Methods
    ].

parses_custom_uppercase_method_test() ->
    %% Non-fast-path method (any uppercase ASCII letters) must still parse.
    ?assertEqual(
        {ok, ~"BREW", ~"/coffee", {1, 1}, ~""},
        roadrunner_http1:parse_request_line(~"BREW /coffee HTTP/1.1\r\n")
    ).

%% --- incremental / partial ---

empty_input_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_request_line(~"")).

partial_method_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_request_line(~"GET")).

partial_version_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_request_line(~"GET / HTT")).

no_crlf_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_request_line(~"GET / HTTP/1.1")).

half_crlf_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_request_line(~"GET / HTTP/1.1\r")).

%% --- bad version ---

http_2_rejected_test() ->
    ?assertEqual(
        {error, bad_version},
        roadrunner_http1:parse_request_line(~"GET / HTTP/2.0\r\n")
    ).

http_0_9_rejected_test() ->
    ?assertEqual(
        {error, bad_version},
        roadrunner_http1:parse_request_line(~"GET / HTTP/0.9\r\n")
    ).

ftp_rejected_test() ->
    ?assertEqual(
        {error, bad_version},
        roadrunner_http1:parse_request_line(~"GET / FTP/1.1\r\n")
    ).

http_11_no_dot_rejected_test() ->
    ?assertEqual(
        {error, bad_version},
        roadrunner_http1:parse_request_line(~"GET / HTTP/11\r\n")
    ).

higher_http1_minor_served_as_http11_test() ->
    %% RFC 9112 §2.3: a higher minor version within a major version the
    %% server implements is processed as its highest one, HTTP/1.1; a
    %% two-digit or non-digit minor is outside `DIGIT "." DIGIT`.
    [
        ?assertEqual(
            {ok, ~"GET", ~"/", {1, 1}, ~"Host: x\r\n"},
            roadrunner_http1:parse_request_line(<<"GET / HTTP/1.", M, "\r\nHost: x\r\n">>)
        )
     || M <- lists:seq($2, $9)
    ],
    [
        ?assertEqual({error, bad_version}, roadrunner_http1:parse_request_line(Line), Line)
     || Line <- [~"GET / HTTP/1.10\r\n", ~"GET / HTTP/1.a\r\n", ~"GET / HTTP/1.\r\n"]
    ],
    ?assertMatch(
        {ok, #{version := {1, 1}}, ~""},
        roadrunner_http1:parse_request(~"GET / HTTP/1.2\r\nHost: x\r\n\r\n")
    ).

%% --- bad request line ---

empty_method_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~" / HTTP/1.1\r\n")
    ).

lowercase_method_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"get / HTTP/1.1\r\n")
    ).

missing_target_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"GET HTTP/1.1\r\n")
    ).

empty_target_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"GET  HTTP/1.1\r\n")
    ).

double_space_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"GET  / HTTP/1.1\r\n")
    ).

bare_lf_at_start_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"\n")
    ).

bare_lf_at_end_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"GET / HTTP/1.1\n")
    ).

control_char_in_target_rejected_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request_line(~"GET /\x{00} HTTP/1.1\r\n")
    ).

%% --- limits ---

oversized_no_crlf_rejected_test() ->
    Big = <<"GET /", (binary:copy(~"a", 8200))/binary>>,
    ?assertEqual(
        {error, request_line_too_long},
        roadrunner_http1:parse_request_line(Big)
    ).

oversized_with_crlf_rejected_test() ->
    Line = <<"GET /", (binary:copy(~"a", 8193))/binary, " HTTP/1.1">>,
    ?assertEqual(
        {error, request_line_too_long},
        roadrunner_http1:parse_request_line(<<Line/binary, "\r\n">>)
    ).

oversized_method_not_implemented_test() ->
    %% RFC 9112 §3: a method longer than any the server implements gets
    %% 501, not the 414 meant for a long target; that the method alone
    %% fills the limit is what tells the two apart, with or without the
    %% line's end in the buffer.
    Method = binary:copy(~"A", 8200),
    [
        ?assertEqual({error, not_implemented}, roadrunner_http1:parse_request_line(Line))
     || Line <- [Method, <<Method/binary, " / HTTP/1.1\r\n">>]
    ].

oversized_line_without_method_rejected_test() ->
    %% With no space in the limit and bytes no method may hold, the line
    %% is malformed rather than long.
    Junk = binary:copy(~"a", 8200),
    [
        ?assertEqual({error, bad_request_line}, roadrunner_http1:parse_request_line(Line))
     || Line <- [Junk, <<Junk/binary, "\r\n">>]
    ].

%% =============================================================================
%% Header lines (parse_headers/1)
%% =============================================================================

%% --- happy path ---

%% One header line through `parse_headers/1`, with the blank line that
%% ends the block appended, reported as that line's own result: the
%% parsed name and value with what follows the block, or the error.
header_line(Line) ->
    case roadrunner_http1:parse_headers(<<Line/binary, "\r\n">>) of
        {ok, [{Name, Value}], Rest} -> {ok, Name, Value, Rest};
        Other -> Other
    end.

header_parses_simple_test() ->
    ?assertEqual(
        {ok, ~"host", ~"example.com", ~""},
        header_line(~"Host: example.com\r\n")
    ).

header_lowercases_name_test() ->
    ?assertEqual(
        {ok, ~"content-type", ~"text/html", ~""},
        header_line(~"Content-Type: text/html\r\n")
    ).

%% Every name interned as a literal clause in
%% `roadrunner_http1:fast_header/6`. Driving each one is
%% what keeps this list and that one in step: a clause added there and
%% not here leaves that clause uncovered, and the precommit gate
%% requires full coverage.
interned_header_names() ->
    [
        ~"Accept",
        ~"Accept-Charset",
        ~"Accept-Encoding",
        ~"Accept-Language",
        ~"Access-Control-Request-Headers",
        ~"Access-Control-Request-Method",
        ~"Authorization",
        ~"Cache-Control",
        ~"Connection",
        ~"Content-Disposition",
        ~"Content-Encoding",
        ~"Content-Language",
        ~"Content-Length",
        ~"Content-Type",
        ~"Cookie",
        ~"Date",
        ~"DNT",
        ~"Expect",
        ~"Forwarded",
        ~"From",
        ~"Host",
        ~"If-Match",
        ~"If-Modified-Since",
        ~"If-None-Match",
        ~"If-Range",
        ~"If-Unmodified-Since",
        ~"Max-Forwards",
        ~"Origin",
        ~"Pragma",
        ~"Proxy-Authorization",
        ~"Range",
        ~"Referer",
        ~"Sec-Fetch-Dest",
        ~"Sec-Fetch-Mode",
        ~"Sec-Fetch-Site",
        ~"Sec-Fetch-User",
        ~"Sec-WebSocket-Extensions",
        ~"Sec-WebSocket-Key",
        ~"Sec-WebSocket-Protocol",
        ~"Sec-WebSocket-Version",
        ~"TE",
        ~"Trailer",
        ~"Transfer-Encoding",
        ~"Upgrade",
        ~"Upgrade-Insecure-Requests",
        ~"User-Agent",
        ~"Via",
        ~"X-Forwarded-For",
        ~"X-Forwarded-Host",
        ~"X-Forwarded-Proto",
        ~"X-Real-IP",
        ~"X-Requested-With"
    ].

%% The interned clause must return exactly what the general
%% validate-and-lowercase path would have returned for the same name.
header_interned_names_test_() ->
    [
        {
            binary_to_list(Name),
            ?_assertEqual(
                {ok, roadrunner_bin:ascii_lowercase(Name), ~"v", ~""},
                header_line(<<Name/binary, ": v\r\n">>)
            )
        }
     || Name <- interned_header_names()
    ].

%% A near-miss sharing a long prefix with an interned name must still
%% take the general path rather than the clause it almost matched.
header_interned_near_miss_test_() ->
    [
        ?_assertEqual(
            {ok, ~"accept-encodinx", ~"v", ~""},
            header_line(~"Accept-Encodinx: v\r\n")
        ),
        ?_assertEqual(
            {ok, ~"hos", ~"v", ~""},
            header_line(~"Hos: v\r\n")
        ),
        ?_assertEqual(
            {ok, ~"hostx", ~"v", ~""},
            header_line(~"Hostx: v\r\n")
        ),
        %% Same name, a casing no interned clause covers.
        ?_assertEqual(
            {ok, ~"host", ~"v", ~""},
            header_line(~"hOST: v\r\n")
        ),
        %% An interned name with a non-tchar byte appended is still rejected.
        ?_assertEqual(
            {error, bad_header},
            header_line(~"Host(: v\r\n")
        )
    ].

header_allows_digit_in_name_test() ->
    ?assertEqual(
        {ok, ~"x1-y2", ~"foo", ~""},
        header_line(~"X1-Y2: foo\r\n")
    ).

header_trims_ows_test() ->
    %% SP and HTAB on both sides are trimmed; internal whitespace preserved.
    ?assertEqual(
        {ok, ~"x-y", ~"a b", ~""},
        header_line(~"X-Y: \t a b \t\r\n")
    ).

header_allows_htab_in_value_test() ->
    ?assertEqual(
        {ok, ~"x-foo", ~"a\tb", ~""},
        header_line(~"X-Foo: a\tb\r\n")
    ).

header_accepts_non_ascii_value_test() ->
    %% Bytes >= 0x80 are accepted in values (lenient — same as cowboy).
    ?assertEqual(
        {ok, ~"x-y", ~"café", ~""},
        header_line(~"X-Y: café\r\n")
    ).

header_empty_value_accepted_test() ->
    ?assertEqual(
        {ok, ~"x-empty", ~"", ~""},
        header_line(~"X-Empty:\r\n")
    ).

header_all_ows_value_trims_to_empty_test() ->
    ?assertEqual(
        {ok, ~"x-y", ~"", ~""},
        header_line(~"X-Y:    \r\n")
    ).

header_consecutive_lines_test() ->
    ?assertEqual(
        {ok, [{~"host", ~"x"}, {~"accept", ~"y"}], ~"body"},
        roadrunner_http1:parse_headers(~"Host: x\r\nAccept: y\r\n\r\nbody")
    ).

%% --- end of headers ---

header_end_of_headers_test() ->
    ?assertEqual(
        {ok, [], ~""},
        roadrunner_http1:parse_headers(~"\r\n")
    ).

header_end_of_headers_with_body_test() ->
    ?assertEqual(
        {ok, [], ~"hello body"},
        roadrunner_http1:parse_headers(~"\r\nhello body")
    ).

%% --- incremental ---

header_empty_input_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"")).

header_partial_name_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"Host")).

header_partial_after_colon_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"Host:")).

header_partial_value_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"Host: example.com")).

header_partial_cr_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"Host: example.com\r")).

%% --- bare LF ---

header_bare_lf_at_start_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"\n")).

header_bare_lf_mid_buffer_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"Host\nfoo")).

%% --- bad header ---

header_empty_name_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~": value\r\n")).

header_name_with_space_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"Ho st: x\r\n")).

header_name_with_control_char_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"Ho\x{01}st: x\r\n")).

%% Hits the lowercase-only scan path's digit + mark + invalid clauses.
header_lowercase_name_with_digit_test() ->
    ?assertEqual(
        {ok, ~"x-rate-1", ~"y", ~""},
        header_line(~"x-rate-1: y\r\n")
    ).

header_lowercase_name_with_mark_test() ->
    ?assertEqual(
        {ok, ~"x.foo!", ~"y", ~""},
        header_line(~"x.foo!: y\r\n")
    ).

header_lowercase_name_with_invalid_byte_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"x bad: y\r\n")).

%% Hits the mixed-case scan path's digit + mark clauses.
header_mixed_case_name_with_mark_test() ->
    ?assertEqual(
        {ok, ~"x.foo!", ~"y", ~""},
        header_line(~"X.foo!: y\r\n")
    ).

header_missing_colon_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"Host example.com\r\n")).

%% --- header injection ---

header_cr_in_value_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"X-Inj: foo\rbar\r\n")).

header_nul_in_value_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"X-Inj: foo\x{00}bar\r\n")).

header_value_every_byte_at_every_position_test() ->
    %% Every byte value at every position of a 19-byte value: each SWAR
    %% lane of both 7-byte words and the tail. The `a` at each end keeps
    %% OWS trimming out of the way. Allowed: HTAB, 0x20-0x7E, >= 0x80.
    Fill = binary:copy(~"a", 19),
    [
        begin
            <<Pre:Pos/binary, _, Post/binary>> = Fill,
            Value = <<Pre/binary, B, Post/binary>>,
            Result = header_line(<<"x-test: ", Value/binary, "\r\n">>),
            case B =:= 16#09 orelse (B >= 16#20 andalso B =/= 16#7F) of
                true -> ?assertEqual({ok, ~"x-test", Value, <<>>}, Result);
                false -> ?assertMatch({error, _}, Result)
            end
        end
     || Pos <- lists:seq(1, 17), B <- lists:seq(0, 255)
    ].

header_value_tab_then_invalid_byte_rejected_test() ->
    %% A tab hands the rest of the value to the byte check, which must
    %% still catch a CTL after it.
    ?assertEqual(
        {error, bad_header}, header_line(~"x-test: a\tbc\x{01}defghijklmnop\r\n")
    ).

%% --- obs-fold ---

header_obs_fold_space_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"  continuation\r\n")).

header_obs_fold_tab_rejected_test() ->
    ?assertEqual({error, bad_header}, header_line(~"\tcontinuation\r\n")).

%% --- limits ---

header_oversized_no_crlf_rejected_test() ->
    Big = <<"X: ", (binary:copy(~"a", 8200))/binary>>,
    ?assertEqual({error, header_too_long}, header_line(Big)).

header_oversized_with_crlf_rejected_test() ->
    Big = <<(binary:copy(~"a", 8193))/binary, "\r\n">>,
    ?assertEqual({error, header_too_long}, header_line(Big)).

%% =============================================================================
%% parse_headers/1
%% =============================================================================

%% --- happy path ---

block_empty_test() ->
    ?assertEqual({ok, [], ~""}, roadrunner_http1:parse_headers(~"\r\n")).

block_single_header_test() ->
    ?assertEqual(
        {ok, [{~"host", ~"x"}], ~""},
        roadrunner_http1:parse_headers(~"Host: x\r\n\r\n")
    ).

block_preserves_order_test() ->
    ?assertEqual(
        {ok, [{~"host", ~"a"}, {~"accept", ~"b"}, {~"x-trace", ~"c"}], ~""},
        roadrunner_http1:parse_headers(~"Host: a\r\nAccept: b\r\nX-Trace: c\r\n\r\n")
    ).

block_keeps_repeated_headers_test() ->
    %% Two Set-Cookie entries must both appear, in order.
    ?assertEqual(
        {ok, [{~"set-cookie", ~"a=1"}, {~"set-cookie", ~"b=2"}], ~""},
        roadrunner_http1:parse_headers(~"Set-Cookie: a=1\r\nSet-Cookie: b=2\r\n\r\n")
    ).

block_with_body_test() ->
    ?assertEqual(
        {ok, [{~"host", ~"x"}], ~"hello"},
        roadrunner_http1:parse_headers(~"Host: x\r\n\r\nhello")
    ).

%% --- incremental ---

block_empty_input_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"")).

block_partial_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_headers(~"Host: x\r\n")).

%% --- limits ---

block_too_long_rejected_test() ->
    %% 50 headers × ~210 bytes = ~10500 bytes; trips the 10240 block cap
    %% before the 100-header count cap.
    ValuePad = binary:copy(~"a", 200),
    HdrLine = fun(N) ->
        I = integer_to_binary(N),
        <<"X-H", I/binary, ": ", ValuePad/binary, "\r\n">>
    end,
    Lines = iolist_to_binary([HdrLine(N) || N <- lists:seq(1, 50)]),
    ?assertEqual(
        {error, header_block_too_long},
        roadrunner_http1:parse_headers(<<Lines/binary, "\r\n">>)
    ).

block_too_many_headers_rejected_test() ->
    %% 101 short headers stays well under the byte cap; trips the count cap.
    HdrLine = fun(N) ->
        I = integer_to_binary(N),
        <<"X-H", I/binary, ": v\r\n">>
    end,
    Lines = iolist_to_binary([HdrLine(N) || N <- lists:seq(1, 101)]),
    ?assertEqual(
        {error, too_many_headers},
        roadrunner_http1:parse_headers(<<Lines/binary, "\r\n">>)
    ).

block_at_count_limit_accepted_test() ->
    %% Boundary: exactly 100 headers must be accepted (limit is "at most 100").
    HdrLine = fun(N) ->
        I = integer_to_binary(N),
        <<"X-H", I/binary, ": v\r\n">>
    end,
    Lines = iolist_to_binary([HdrLine(N) || N <- lists:seq(1, 100)]),
    {ok, Headers, ~""} = roadrunner_http1:parse_headers(<<Lines/binary, "\r\n">>),
    ?assertEqual(100, length(Headers)).

%% --- request smuggling defenses ---

block_te_and_cl_rejected_test() ->
    ?assertEqual(
        {error, conflicting_framing},
        roadrunner_http1:parse_headers(~"Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n")
    ).

block_differing_cls_rejected_test() ->
    ?assertEqual(
        {error, conflicting_framing},
        roadrunner_http1:parse_headers(~"Content-Length: 5\r\nContent-Length: 7\r\n\r\n")
    ).

block_identical_cls_accepted_test() ->
    ?assertEqual(
        {ok, [{~"content-length", ~"5"}, {~"content-length", ~"5"}], ~""},
        roadrunner_http1:parse_headers(~"Content-Length: 5\r\nContent-Length: 5\r\n\r\n")
    ).

block_only_te_accepted_test() ->
    ?assertEqual(
        {ok, [{~"transfer-encoding", ~"chunked"}], ~""},
        roadrunner_http1:parse_headers(~"Transfer-Encoding: chunked\r\n\r\n")
    ).

block_only_cl_accepted_test() ->
    ?assertEqual(
        {ok, [{~"content-length", ~"42"}], ~""},
        roadrunner_http1:parse_headers(~"Content-Length: 42\r\n\r\n")
    ).

%% --- error propagation ---

block_propagates_bad_header_test() ->
    ?assertEqual(
        {error, bad_header},
        roadrunner_http1:parse_headers(~"Host: x\r\nbad header\r\n\r\n")
    ).

block_propagates_header_too_long_test() ->
    Big = <<(binary:copy(~"a", 8193))/binary, "\r\n">>,
    ?assertEqual(
        {error, header_too_long},
        roadrunner_http1:parse_headers(<<"Host: x\r\n", Big/binary>>)
    ).

%% =============================================================================
%% parse_request/1
%% =============================================================================

%% --- happy path ---

request_full_test() ->
    ?assertEqual(
        {ok,
            #{
                method => ~"GET",
                target => ~"/foo",
                path => ~"/foo",
                version => {1, 1},
                headers => [{~"host", ~"x"}],
                cached_decisions => roadrunner_http1:compute_cached_decisions([{~"host", ~"x"}])
            },
            ~"body"},
        roadrunner_http1:parse_request(~"GET /foo HTTP/1.1\r\nHost: x\r\n\r\nbody")
    ).

header_name_with_trailing_space_rejected_test() ->
    %% RFC 9112 §5.1 / 7230 §3.2.4: no whitespace between header
    %% name and colon. `Host : x` (space before colon) is malformed
    %% and a known request-smuggling vector with proxies.
    ?assertEqual(
        {error, bad_header},
        header_line(~"Host : example.com\r\n")
    ).

request_http10_no_host_accepted_test() ->
    %% RFC 7230 §5.4: HTTP/1.0 doesn't require Host. A 1.0 request
    %% with no headers is valid.
    ?assertEqual(
        {ok,
            #{
                method => ~"GET",
                target => ~"/",
                path => ~"/",
                version => {1, 0},
                headers => [],
                cached_decisions => roadrunner_http1:compute_cached_decisions([])
            },
            ~""},
        roadrunner_http1:parse_request(~"GET / HTTP/1.0\r\n\r\n")
    ).

request_repeated_host_returns_error_test() ->
    %% RFC 9112 §3.2: more than one Host field line is a 400, on any
    %% version, even when the values agree.
    [
        ?assertEqual(
            {error, duplicate_host},
            roadrunner_http1:parse_request(
                <<"GET / HTTP/", V/binary, "\r\nHost: a\r\nX: 1\r\nHost: ", Second/binary,
                    "\r\n\r\n">>
            )
        )
     || V <- [~"1.1", ~"1.0"], Second <- [~"a", ~"evil"]
    ].

request_invalid_host_returns_error_test() ->
    %% RFC 9112 §3.2: a Host field with an invalid value is a 400 like a
    %% missing one, on any version: userinfo, a path, a second host after
    %% a comma, and an empty value (an http URI with an empty host is
    %% invalid, RFC 9110 §4.2.1).
    [
        ?assertEqual(
            {error, bad_host},
            roadrunner_http1:parse_request(
                <<"GET / HTTP/", V/binary, "\r\nHost: ", Host/binary, "\r\n\r\n">>
            ),
            Host
        )
     || V <- [~"1.1", ~"1.0"],
        Host <- [
            ~"user@localhost:8080",
            ~"localhost:8080/path",
            ~"localhost:8080, other.example.com",
            ~""
        ]
    ].

request_repeated_content_type_returns_error_test() ->
    %% Content-Type is a singleton field (RFC 9110 §5.3, §8.3): a second
    %% line, whatever its value, is a 400.
    [
        ?assertEqual(
            {error, duplicate_content_type},
            roadrunner_http1:parse_request(
                <<"POST / HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n",
                    "Content-Length: 0\r\nContent-Type: ", Second/binary, "\r\n\r\n">>
            )
        )
     || Second <- [~"text/plain", ~"application/json"]
    ],
    ?assertMatch(
        {ok, #{headers := [_, {~"content-type", ~"text/plain"}]}, ~""},
        roadrunner_http1:parse_request(
            ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n\r\n"
        )
    ).

request_http11_missing_host_returns_error_test() ->
    %% RFC 9112 §3.2 / 7230 §5.4: HTTP/1.1 requests MUST include a
    %% Host header. Absent → 400 (request-smuggling mitigation +
    %% spec compliance).
    ?assertEqual(
        {error, missing_host},
        roadrunner_http1:parse_request(~"GET / HTTP/1.1\r\n\r\n")
    ).

request_query_sliced_into_path_test() ->
    %% The parser slices the `?query` off into `path` while keeping the full
    %% `target`, so `roadrunner_req:path/1` is an O(1) field read.
    ?assertMatch(
        {ok, #{target := ~"/foo?a=1&b=2", path := ~"/foo"}, ~""},
        roadrunner_http1:parse_request(~"GET /foo?a=1&b=2 HTTP/1.1\r\nHost: x\r\n\r\n")
    ).

request_empty_query_keeps_path_test() ->
    %% A trailing `?` with no query: path is the bytes before it, query empty.
    ?assertMatch(
        {ok, #{target := ~"/foo?", path := ~"/foo"}, ~""},
        roadrunner_http1:parse_request(~"GET /foo? HTTP/1.1\r\nHost: x\r\n\r\n")
    ).

target_every_byte_at_every_position_test() ->
    %% Every byte value at every position of a 19-byte path and of a
    %% 19-byte query: each SWAR lane of both 7-byte words and the tail,
    %% in both walks. Allowed: 0x21 to 0x7E (US-ASCII without CTL, SP and
    %% DEL) except `#` and `\\`. A `?` in the path
    %% starts the query; a `?` in the query is a plain query byte. SP,
    %% CR and LF never reach the check (they split the request line),
    %% so only the error is asserted for them.
    Fill = binary:copy(~"a", 18),
    Valid = fun(B) -> B > 16#20 andalso B < 16#7F andalso B =/= $# andalso B =/= $\\ end,
    Parse = fun(Target) ->
        roadrunner_http1:parse_request(<<"GET ", Target/binary, " HTTP/1.1\r\nhost: x\r\n\r\n">>)
    end,
    [
        begin
            <<Pre:Pos/binary, _, Post/binary>> = Fill,
            PathTarget = <<"/", Pre/binary, B, Post/binary>>,
            QueryTarget = <<"/q?", Pre/binary, B, Post/binary>>,
            case Valid(B) of
                true ->
                    WantPath =
                        case B of
                            $? -> <<"/", Pre/binary>>;
                            _ -> PathTarget
                        end,
                    ?assertMatch({ok, #{path := WantPath}, _}, Parse(PathTarget)),
                    ?assertMatch({ok, #{path := ~"/q"}, _}, Parse(QueryTarget));
                false ->
                    ?assertMatch({error, _}, Parse(PathTarget)),
                    ?assertMatch({error, _}, Parse(QueryTarget))
            end
        end
     || Pos <- lists:seq(0, 17), B <- lists:seq(0, 255)
    ].

control_char_in_query_after_clean_word_rejected_test() ->
    %% `/abcdef` fills one clean SWAR word, so the `?` is met by the
    %% word walk's own byte clauses rather than the byte loop.
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request(~"GET /abcdef?\x{01} HTTP/1.1\r\nhost: x\r\n\r\n")
    ).

control_char_in_query_rejected_test() ->
    %% Query bytes obey the same target char rules: a control char after the
    %% `?` is still a malformed request-line.
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request(~"GET /foo?a=\x{00} HTTP/1.1\r\nHost: x\r\n\r\n")
    ).

%% What the conn layer reads off the decisions, as one map so a test can
%% compare it whole.
decisions(Headers) ->
    D = roadrunner_http1:compute_cached_decisions(Headers),
    #{
        framing => roadrunner_http1:framing(D),
        expectation => roadrunner_http1:expectation(D),
        connection_lower => roadrunner_http1:connection_lower(D)
    }.

cached_decisions_join_repeated_connection_lines_test_() ->
    [
        ?_assertMatch(
            #{connection_lower := Expected},
            decisions([{~"connection", First}, {~"connection", Second}])
        )
     || {First, Second, Expected} <- [
            {~"close", ~"x", ~"close, x"},
            {~"close", ~"keep-alive", ~"close, keep-alive"},
            {~"keep-alive", ~"close", ~"keep-alive, close"},
            {~"X", ~"Close", ~"x, close"}
        ]
    ].

cached_decisions_empty_for_empty_headers_test() ->
    ?assertEqual(
        #{framing => none, expectation => none, connection_lower => ~""},
        decisions([])
    ).

cached_decisions_chunked_lowercased_match_test() ->
    %% RFC 9110 §10.1.4: case-insensitive. Each casing must flip the flag.
    [
        ?assertMatch(#{framing := chunked}, decisions([{~"transfer-encoding", V}]))
     || V <- [~"chunked", ~"Chunked", ~"CHUNKED", ~"ChUnKeD"]
    ].

cached_decisions_unknown_te_is_bad_framing_test() ->
    %% A non-chunked Transfer-Encoding is rejected without re-reading the
    %% header, whatever the Content-Length says.
    ?assertMatch(
        #{framing := {error, bad_transfer_encoding}},
        decisions([{~"transfer-encoding", ~"gzip"}])
    ),
    ?assertMatch(
        #{framing := {error, bad_transfer_encoding}},
        decisions([{~"transfer-encoding", ~"gzip"}, {~"content-length", ~"5"}])
    ).

cached_decisions_chunked_wins_over_content_length_test() ->
    ?assertMatch(
        #{framing := chunked},
        decisions([{~"content-length", ~"5"}, {~"transfer-encoding", ~"chunked"}])
    ).

cached_decisions_caches_valid_content_length_test() ->
    ?assertMatch(#{framing := {content_length, 256}}, decisions([{~"content-length", ~"256"}])).

cached_decisions_caches_zero_content_length_test() ->
    ?assertMatch(#{framing := {content_length, 0}}, decisions([{~"content-length", ~"0"}])).

cached_decisions_caches_bad_content_length_test() ->
    [
        ?assertMatch(
            #{framing := {error, bad_content_length}}, decisions([{~"content-length", V}])
        )
     || V <- [~"abc", ~"-1", ~"+5", ~"-0"]
    ].

cached_decisions_expect_continue_any_case_test() ->
    [
        ?assertMatch(#{expectation := continue}, decisions([{~"expect", V}]))
     || V <- [~"100-continue", ~"100-Continue", ~"100-CONTINUE"]
    ].

cached_decisions_unknown_expect_is_unsupported_test() ->
    ?assertMatch(
        #{expectation := unsupported}, decisions([{~"expect", ~"the-spanish-inquisition"}])
    ).

cached_decisions_expect_lines_combine_test_() ->
    %% Every `Expect` line counts: an unsupported member on any line makes
    %% the request's expectation unsupported, an empty line changes nothing.
    [
        ?_assertMatch(#{expectation := Want}, decisions([{~"expect", V} || V <- Lines]))
     || {Lines, Want} <- [
            {[~"100-continue", ~""], continue},
            {[~"", ~"100-continue"], continue},
            {[~"100-continue", ~"100-continue"], continue},
            {[~"100-continue", ~"foo"], unsupported},
            {[~"foo", ~"100-continue"], unsupported},
            {[~"", ~""], none}
        ]
    ].

parse_request_unknown_expectation_rejected_test_() ->
    %% RFC 9110 §10.1.1: a server MAY answer an expectation it can't meet
    %% with 417; roadrunner does, on HTTP/1.0 as on HTTP/1.1.
    [
        ?_assertEqual(
            {error, unsupported_expectation},
            roadrunner_http1:parse_request(Bin)
        )
     || Bin <- [
            ~"GET / HTTP/1.1\r\nHost: x\r\nExpect: 200-ok\r\n\r\n",
            ~"GET / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue, foo\r\n\r\n",
            ~"GET / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nExpect: foo\r\n\r\n",
            ~"GET / HTTP/1.0\r\nExpect: 200-ok\r\n\r\n"
        ]
    ].

cached_decisions_connection_lowercased_test() ->
    ?assertMatch(
        #{connection_lower := ~"keep-alive, upgrade"},
        decisions([{~"connection", ~"Keep-Alive, Upgrade"}])
    ).

cached_decisions_full_map_test_() ->
    %% Every field and its repeats, checked against the whole decisions view
    %% so each one lands in its own field and leaves the others at their
    %% defaults. Host and Content-Type only feed `parse_request/2`'s checks,
    %% covered by its own tests.
    Default = #{framing => none, expectation => none, connection_lower => ~""},
    [
        ?_assertEqual(maps:merge(Default, Want), decisions(Headers))
     || {Headers, Want} <- [
            {[], #{}},
            {[{~"x-other", ~"v"}], #{}},
            {[{~"host", ~"x"}, {~"content-type", ~"text/plain"}], #{}},
            {[{~"transfer-encoding", ~"chunked"}], #{framing => chunked}},
            {[{~"transfer-encoding", ~"Chunked"}], #{framing => chunked}},
            {[{~"transfer-encoding", ~"gzip"}], #{framing => {error, bad_transfer_encoding}}},
            %% Lines combine into one list (RFC 9110 §5.3): it must be chunked alone.
            {[{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~"gzip"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip"}, {~"transfer-encoding", ~"chunked"}], #{
                framing => {error, unsupported_transfer_coding}
            }},
            {[{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~"chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~"Chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip"}, {~"transfer-encoding", ~"gzip"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {
                [
                    {~"transfer-encoding", ~"chunked"},
                    {~"transfer-encoding", ~"gzip"},
                    {~"transfer-encoding", ~"chunked"}
                ],
                #{framing => {error, bad_transfer_encoding}}
            },
            {[{~"transfer-encoding", ~""}, {~"transfer-encoding", ~"chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~""}], #{
                framing => {error, bad_transfer_encoding}
            }},
            %% One line: chunked last and once, no other coding.
            {[{~"transfer-encoding", ~"chunked, gzip"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip, chunked"}], #{
                framing => {error, unsupported_transfer_coding}
            }},
            {[{~"transfer-encoding", ~"chunked, chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"chunked;q=1"}], #{framing => {error, bad_transfer_encoding}}},
            {[{~"transfer-encoding", ~"chunkedx"}], #{framing => {error, bad_transfer_encoding}}},
            {[{~"transfer-encoding", ~"xchunked"}], #{framing => {error, bad_transfer_encoding}}},
            {[{~"transfer-encoding", ~""}], #{framing => {error, bad_transfer_encoding}}},
            {[{~"transfer-encoding", ~","}], #{framing => {error, bad_transfer_encoding}}},
            % Ends in one chunked after codings roadrunner doesn't implement:
            % the length is known but the body can't be decoded (501).
            {[{~"transfer-encoding", ~"GZIP, deflate ,chunked"}], #{
                framing => {error, unsupported_transfer_coding}
            }},
            {[{~"transfer-encoding", ~"gzip;q=1, chunked"}], #{
                framing => {error, unsupported_transfer_coding}
            }},
            {[{~"transfer-encoding", ~"gzip"}, {~"transfer-encoding", ~", chunked"}], #{
                framing => {error, unsupported_transfer_coding}
            }},
            {[{~"transfer-encoding", ~"gzip, chunked, chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip, chunked"}, {~"transfer-encoding", ~"gzip"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip, chunked"}, {~"transfer-encoding", ~"chunked"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip"}, {~"transfer-encoding", ~""}], #{
                framing => {error, bad_transfer_encoding}
            }},
            {[{~"transfer-encoding", ~"gzip, deflate"}], #{
                framing => {error, bad_transfer_encoding}
            }},
            %% Empty list elements and the whitespace around them are skipped.
            {[{~"transfer-encoding", ~",chunked"}], #{framing => chunked}},
            {[{~"transfer-encoding", ~"chunked,"}], #{framing => chunked}},
            {[{~"transfer-encoding", ~", CHUNKED ,"}], #{framing => chunked}},
            {[{~"transfer-encoding", <<"\tchunked\t">>}], #{framing => chunked}},
            {[{~"expect", ~"100-continue"}], #{expectation => continue}},
            {[{~"expect", ~"100-continue"}, {~"expect", ~"foo"}], #{expectation => unsupported}},
            {[{~"connection", ~"keep-alive"}], #{connection_lower => ~"keep-alive"}},
            {[{~"connection", ~"close"}], #{connection_lower => ~"close"}},
            {[{~"connection", ~"Upgrade"}], #{connection_lower => ~"upgrade"}},
            {[{~"content-length", ~"42"}], #{framing => {content_length, 42}}},
            {[{~"content-length", ~"x"}], #{framing => {error, bad_content_length}}},
            {
                [
                    {~"host", ~"x"},
                    {~"content-type", ~"text/plain"},
                    {~"content-length", ~"5"},
                    {~"connection", ~"keep-alive"},
                    {~"expect", ~"100-continue"}
                ],
                #{
                    framing => {content_length, 5},
                    connection_lower => ~"keep-alive",
                    expectation => continue
                }
            }
        ]
    ].

parse_request_attaches_cached_decisions_for_chunked_request_test() ->
    Bin = ~"POST /u HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n",
    {ok, #{cached_decisions := D}, _} = roadrunner_http1:parse_request(Bin),
    ?assertEqual(chunked, roadrunner_http1:framing(D)),
    ?assertEqual(none, roadrunner_http1:expectation(D)).

parse_request_attaches_cached_decisions_for_expect_continue_test() ->
    Bin = ~"PUT /u HTTP/1.1\r\nHost: x\r\nExpect: 100-Continue\r\nContent-Length: 0\r\n\r\n",
    {ok, #{cached_decisions := D}, _} = roadrunner_http1:parse_request(Bin),
    ?assertEqual(continue, roadrunner_http1:expectation(D)).

request_http11_with_host_accepted_test() ->
    %% Sanity: Host present satisfies validation.
    ?assertMatch(
        {ok, #{headers := [{~"host", ~"x"}]}, ~""},
        roadrunner_http1:parse_request(~"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    ).

%% --- incremental ---

request_returns_more_until_complete_test_() ->
    %% Every byte-prefix shorter than the full message must return {more, _}.
    Full = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Len = byte_size(Full),
    [
        ?_assertMatch(
            {more, _},
            roadrunner_http1:parse_request(binary:part(Full, 0, N))
        )
     || N <- lists:seq(0, Len - 1)
    ].

%% --- error propagation ---

request_request_line_error_propagates_test() ->
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_http1:parse_request(~"BAD\r\n\r\n")
    ).

request_bad_version_propagates_test() ->
    ?assertEqual(
        {error, bad_version},
        roadrunner_http1:parse_request(~"GET / HTTP/2.0\r\n\r\n")
    ).

request_bad_header_propagates_test() ->
    ?assertEqual(
        {error, bad_header},
        roadrunner_http1:parse_request(~"GET / HTTP/1.1\r\nbad header\r\n\r\n")
    ).

request_smuggling_propagates_test() ->
    ?assertEqual(
        {error, conflicting_framing},
        roadrunner_http1:parse_request(
            ~"GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n"
        )
    ).

%% =============================================================================
%% parse_chunk/1
%% =============================================================================

%% --- happy path: regular chunks ---

chunk_single_test() ->
    ?assertEqual(
        {ok, ~"hello", ~""},
        roadrunner_http1:parse_chunk(~"5\r\nhello\r\n")
    ).

chunk_size_past_largest_length_rejected_test_() ->
    %% A chunk size past 2^63 - 1 can't describe a chunk anyone sends: it is
    %% malformed (400), not a body over the cap (413). Leading zeros past the
    %% fast path's 15 digits still parse.
    [
        ?_assertEqual(
            {error, bad_chunk_size},
            roadrunner_http1:parse_chunk(~"FFFFFFFFFFFFFFFF0\r\nhello\r\n0\r\n\r\n")
        ),
        ?_assertEqual(
            {error, bad_chunk_size},
            roadrunner_http1:parse_chunk(~"8000000000000000\r\nhello\r\n")
        ),
        ?_assertEqual(
            {ok, ~"hello", ~""},
            roadrunner_http1:parse_chunk(~"00000000000000005\r\nhello\r\n")
        ),
        ?_assertMatch(
            {more, _},
            roadrunner_http1:parse_chunk(~"7FFFFFFFFFFFFFFF\r\nhello")
        )
    ].

chunk_lowercase_hex_size_test() ->
    %% 0xa = 10
    ?assertEqual(
        {ok, ~"helloworld", ~""},
        roadrunner_http1:parse_chunk(~"a\r\nhelloworld\r\n")
    ).

chunk_uppercase_hex_size_test() ->
    ?assertEqual(
        {ok, ~"helloworld", ~""},
        roadrunner_http1:parse_chunk(~"A\r\nhelloworld\r\n")
    ).

chunk_hex_letter_sizes_with_extension_test() ->
    %% An extension takes the general size-line path, which must read hex
    %% letters the same way as the fast path.
    ?assertEqual(
        {ok, ~"helloworld", ~""}, roadrunner_http1:parse_chunk(~"a;name=v\r\nhelloworld\r\n")
    ),
    ?assertEqual(
        {ok, ~"helloworld", ~""}, roadrunner_http1:parse_chunk(~"A ;name\r\nhelloworld\r\n")
    ).

chunk_size_with_sixteen_digits_test() ->
    %% Past 15 digits the fast path gives way to the general one.
    ?assertEqual(
        {ok, ~"hello", ~""}, roadrunner_http1:parse_chunk(~"0000000000000005\r\nhello\r\n")
    ).

chunk_size_line_split_across_reads_test() ->
    %% A size line without its CRLF yet asks for more bytes.
    ?assertEqual({more, undefined}, roadrunner_http1:parse_chunk(~"5")),
    ?assertEqual({more, undefined}, roadrunner_http1:parse_chunk(~"5\r")).

chunk_multi_digit_size_test() ->
    %% 0x10 = 16
    Data = binary:copy(~"x", 16),
    ?assertEqual(
        {ok, Data, ~""},
        roadrunner_http1:parse_chunk(<<"10\r\n", Data/binary, "\r\n">>)
    ).

chunk_passes_rest_test() ->
    %% Multi-chunk stream — first call returns the first chunk + rest of buffer.
    ?assertEqual(
        {ok, ~"hello", ~"3\r\nfoo\r\n0\r\n\r\n"},
        roadrunner_http1:parse_chunk(~"5\r\nhello\r\n3\r\nfoo\r\n0\r\n\r\n")
    ).

chunk_extensions_ignored_test() ->
    ?assertEqual(
        {ok, ~"hello", ~""},
        roadrunner_http1:parse_chunk(~"5;ext=value\r\nhello\r\n")
    ).

chunk_size_with_bws_before_ext_test() ->
    %% BWS (bad whitespace) around `;` is RFC-permitted — strip it.
    ?assertEqual(
        {ok, ~"hello", ~""},
        roadrunner_http1:parse_chunk(~"5 ;ext=value\r\nhello\r\n")
    ).

chunk_extensions_valid_forms_test() ->
    %% RFC 9112 §7.1.1: any number of extensions, a name alone or with a
    %% token or quoted-string value, BWS around `;` and `=`.
    [
        ?assertEqual(
            {ok, ~"hello", ~""}, roadrunner_http1:parse_chunk(<<Line/binary, "\r\nhello\r\n">>)
        )
     || Line <- [
            ~"5;name",
            ~"5;a=1;b;c=x",
            ~"5 ; a = 1 ;\tb",
            ~"5;sig=\"a b;c=d\"",
            ~"5;q=\"esc \\\" quote \\\\ \"",
            ~"5;q=\"\";next=v",
            <<"5;q=\"", 16#80, "\"">>,
            ~"5;!#$%&'*+-.^_`|~0aZ"
        ]
    ].

chunk_size_line_malformed_rejected_test() ->
    %% A size line outside the grammar is rejected rather than read past:
    %% trailing whitespace with no `;`, an empty extension, bytes no
    %% token allows, a bare CR or LF (which another parser could take as
    %% the end of the line), and broken quoted-strings.
    [
        ?assertEqual(
            {error, bad_chunk_size},
            roadrunner_http1:parse_chunk(<<Line/binary, "\r\nhello\r\n">>),
            Line
        )
     || Line <- [
            ~"5 ",
            ~"5\t",
            ~"5;",
            ~"5; ",
            ~"5;;a",
            ~"5;a;",
            ~"5;a ",
            ~"5;bad[=x",
            ~"5;a=",
            ~"5;a=b c",
            ~"5;a=[b",
            ~"5x",
            <<"5;", 0, "ext">>,
            ~"5;a\rX",
            ~"5;\nhello",
            ~"5;q=\"open",
            ~"5;q=\"bad \\",
            <<"5;q=\"", 16#7F, "\"">>,
            <<"5;q=\"\\", 16#7F, "\"">>,
            ~"5;q=\"v\"x"
        ]
    ].

chunk_size_line_every_prefix_asks_for_more_test() ->
    %% A size line split across reads: every prefix of a valid line, cut
    %% anywhere before its CRLF (including between CR and LF, inside a
    %% name, a value, BWS, or a quoted-string and its escape), asks for
    %% more rather than deciding early.
    [
        ?assertEqual(
            {more, undefined},
            roadrunner_http1:parse_chunk(binary:part(Line, 0, Cut)),
            {Line, Cut}
        )
     || Line <- [
            ~"5;name\r\n",
            ~"5 ; a = 1 ;\tb\r\n",
            ~"5;q=\"esc \\\" x\"\r\n",
            ~"0000000000000000005;a=b\r\n"
        ],
        Cut <- lists:seq(1, byte_size(Line) - 1)
    ].

chunk_size_line_over_the_cap_rejected_test() ->
    %% The size line, extensions included, is capped at 8192 bytes: a
    %% complete line over it and a partial one already past it are both
    %% refused, while one exactly at the cap is read.
    Name = fun(N) -> binary:copy(~"a", N) end,
    ?assertEqual(
        {ok, ~"hello", ~""},
        roadrunner_http1:parse_chunk(<<"5;", (Name(8190))/binary, "\r\nhello\r\n">>)
    ),
    ?assertEqual(
        {error, bad_chunk},
        roadrunner_http1:parse_chunk(<<"5;", (Name(8191))/binary, "\r\nhello\r\n">>)
    ),
    ?assertEqual(
        {error, bad_chunk},
        roadrunner_http1:parse_chunk(<<"5;", (Name(8191))/binary>>)
    ),
    ?assertEqual(
        {error, bad_chunk},
        roadrunner_http1:parse_chunk(binary:copy(~"0", 8193))
    ).

chunk_size_line_bare_lf_is_not_a_line_end_test() ->
    %% The size line ends at CRLF only. `5;\nhello\r\n` used to read
    %% `\nhello` as an extension and then wait for 5 data bytes that the
    %% sender meant as the next chunk.
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~"5;\nhello\r\n0\r\n\r\n")
    ).

chunk_size_with_leading_space_rejected_test() ->
    %% chunk-size = 1*HEXDIG (RFC 7230 §4.1) — no whitespace permitted
    %% before the size. Regression: previously `trim_ows` stripped both
    %% sides and would have accepted ` 5\r\n...`.
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~" 5\r\nhello\r\n")
    ).

chunk_size_with_leading_tab_rejected_test() ->
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~"\t5\r\nhello\r\n")
    ).

%% --- last chunk ---

chunk_last_no_trailers_test() ->
    ?assertEqual(
        {ok, last, [], ~""},
        roadrunner_http1:parse_chunk(~"0\r\n\r\n")
    ).

chunk_last_with_trailers_test() ->
    ?assertEqual(
        {ok, last, [{~"x-foo", ~"bar"}], ~""},
        roadrunner_http1:parse_chunk(~"0\r\nX-Foo: bar\r\n\r\n")
    ).

chunk_last_passes_rest_after_trailers_test() ->
    ?assertEqual(
        {ok, last, [], ~"NEXT"},
        roadrunner_http1:parse_chunk(~"0\r\n\r\nNEXT")
    ).

%% --- incremental ---

chunk_empty_input_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"")).

chunk_partial_size_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"5")).

chunk_size_no_data_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"5\r\n")).

chunk_partial_data_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"5\r\nhel")).

chunk_data_no_trailing_crlf_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"5\r\nhello")).

chunk_partial_trailing_crlf_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"5\r\nhello\r")).

chunk_last_partial_trailers_returns_more_test() ->
    ?assertMatch({more, _}, roadrunner_http1:parse_chunk(~"0\r\nX-Foo: bar\r\n")).

%% --- bad chunks ---

chunk_bad_hex_rejected_test() ->
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~"xyz\r\nhello\r\n")
    ).

chunk_empty_size_rejected_test() ->
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~"\r\nhello\r\n")
    ).

chunk_size_with_only_ext_rejected_test() ->
    %% Empty size before `;` is malformed.
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_http1:parse_chunk(~";ext=value\r\nhello\r\n")
    ).

%% The size line's length cap, reached through a long extension: a long
%% run of digits is refused sooner, as a size past 2^63 - 1.
chunk_oversized_header_no_crlf_rejected_test() ->
    Big = <<"5;", (binary:copy(~"a", 8200))/binary>>,
    ?assertEqual({error, bad_chunk}, roadrunner_http1:parse_chunk(Big)).

chunk_oversized_header_with_crlf_rejected_test() ->
    Big = <<"5;", (binary:copy(~"a", 8193))/binary, "\r\n">>,
    ?assertEqual({error, bad_chunk}, roadrunner_http1:parse_chunk(Big)).

chunk_missing_crlf_after_data_rejected_test() ->
    %% 5 bytes data + 2 bytes that aren't \r\n; full buffer present.
    ?assertEqual(
        {error, bad_chunk},
        roadrunner_http1:parse_chunk(~"5\r\nhelloXX\r\n")
    ).

chunk_last_bad_trailer_propagates_test() ->
    ?assertEqual(
        {error, bad_header},
        roadrunner_http1:parse_chunk(~"0\r\nbad trailer\r\n\r\n")
    ).

%% =============================================================================
%% response/3
%% =============================================================================

response_minimal_test() ->
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\n\r\n",
        iolist_to_binary(roadrunner_http1:response(200, [], ~""))
    ).

response_with_body_test() ->
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\n\r\nhello",
        iolist_to_binary(roadrunner_http1:response(200, [], ~"hello"))
    ).

response_with_single_header_test() ->
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n\r\nhi",
        iolist_to_binary(
            roadrunner_http1:response(200, [{~"content-type", ~"text/plain"}], ~"hi")
        )
    ).

response_preserves_header_order_test() ->
    %% Headers must appear in the order the caller supplied them — important
    %% for repeated headers like Set-Cookie.
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\nset-cookie: a=1\r\nset-cookie: b=2\r\nx-trace: 7\r\n\r\n",
        iolist_to_binary(
            roadrunner_http1:response(
                200,
                [{~"set-cookie", ~"a=1"}, {~"set-cookie", ~"b=2"}, {~"x-trace", ~"7"}],
                ~""
            )
        )
    ).

response_accepts_iolist_body_test() ->
    %% iodata input flows through without forcing a flatten.
    Result = roadrunner_http1:response(200, [], [~"hello", ~" ", [~"wo", ~"rld"]]),
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\n\r\nhello world",
        iolist_to_binary(Result)
    ).

response_status_reason_phrases_test_() ->
    Cases = [
        {101, ~"Switching Protocols"},
        {200, ~"OK"},
        {201, ~"Created"},
        {202, ~"Accepted"},
        {204, ~"No Content"},
        {206, ~"Partial Content"},
        {301, ~"Moved Permanently"},
        {302, ~"Found"},
        {303, ~"See Other"},
        {304, ~"Not Modified"},
        {307, ~"Temporary Redirect"},
        {308, ~"Permanent Redirect"},
        {400, ~"Bad Request"},
        {401, ~"Unauthorized"},
        {403, ~"Forbidden"},
        {404, ~"Not Found"},
        {405, ~"Method Not Allowed"},
        {408, ~"Request Timeout"},
        {409, ~"Conflict"},
        {410, ~"Gone"},
        {413, ~"Content Too Large"},
        {414, ~"URI Too Long"},
        {415, ~"Unsupported Media Type"},
        {416, ~"Range Not Satisfiable"},
        {417, ~"Expectation Failed"},
        {422, ~"Unprocessable Content"},
        {426, ~"Upgrade Required"},
        {429, ~"Too Many Requests"},
        {431, ~"Request Header Fields Too Large"},
        {500, ~"Internal Server Error"},
        {501, ~"Not Implemented"},
        {502, ~"Bad Gateway"},
        {503, ~"Service Unavailable"},
        {504, ~"Gateway Timeout"},
        {505, ~"HTTP Version Not Supported"}
    ],
    [
        ?_assertEqual(
            <<"HTTP/1.1 ", (integer_to_binary(S))/binary, " ", R/binary, "\r\n\r\n">>,
            iolist_to_binary(roadrunner_http1:response(S, [], ~""))
        )
     || {S, R} <- Cases
    ].

response_unknown_status_has_empty_reason_test() ->
    %% RFC 9112 §4 makes reason-phrase optional; we emit an empty one.
    ?assertEqual(
        ~"HTTP/1.1 599 \r\n\r\n",
        iolist_to_binary(roadrunner_http1:response(599, [], ~""))
    ).

%% --- header injection / response splitting defenses ---

response_with_auto_headers_matches_auto_headers_list_test() ->
    %% `response/4` puts the same bytes on the wire as `response/3` over
    %% `roadrunner_http:auto_headers/2`'s list: Alt-Svc, then Date, then
    %% the handler's headers. Same-second pair so both read one clock.
    Headers = [{~"content-type", ~"text/plain"}],
    lists:foreach(
        fun(AltSvc) ->
            {Fast, Reference} = same_second(fun() ->
                {
                    iolist_to_binary(roadrunner_http1:response(200, Headers, ~"hi", AltSvc)),
                    iolist_to_binary(
                        roadrunner_http1:response(
                            200, roadrunner_http:auto_headers(Headers, AltSvc), ~"hi"
                        )
                    )
                }
            end),
            ?assertEqual(Reference, Fast)
        end,
        [undefined, ~"h3=\":8443\"; ma=86400"]
    ).

response_with_auto_headers_keeps_handler_date_test() ->
    %% A handler-set Date wins: no second Date line.
    Resp = iolist_to_binary(
        roadrunner_http1:response(
            200, [{~"date", ~"Sun, 06 Nov 1994 08:49:37 GMT"}], ~"", undefined
        )
    ),
    ?assertEqual(
        ~"HTTP/1.1 200 OK\r\ndate: Sun, 06 Nov 1994 08:49:37 GMT\r\n\r\n",
        Resp
    ).

response_with_auto_headers_still_checks_handler_headers_test() ->
    ?assertError(
        {header_injection, value, _},
        roadrunner_http1:response(200, [{~"x-foo", ~"line1\nline2"}], ~"", undefined)
    ).

response_date_line_caches_per_process_test_() ->
    %% Fresh process so the dictionary starts empty: the first response
    %% formats the line (miss branch), a same-second second one reuses it
    %% (hit branch).
    {spawn, fun() ->
        {A, B} = same_second(fun() ->
            {
                iolist_to_binary(roadrunner_http1:response(204, [], ~"", undefined)),
                iolist_to_binary(roadrunner_http1:response(204, [], ~"", undefined))
            }
        end),
        ?assertEqual(A, B),
        ?assertMatch(<<"HTTP/1.1 204 No Content\r\ndate: ", _:29/binary, "\r\n\r\n">>, A)
    end}.

%% Run `Fun` until it starts and ends in the same Posix second, so its
%% results read one value of the cached clock.
same_second(Fun) ->
    S0 = erlang:system_time(second),
    Result = Fun(),
    case erlang:system_time(second) of
        S0 -> Result;
        _ -> same_second(Fun)
    end.

response_rejects_cr_in_header_value_test() ->
    %% Classic HTTP response splitting: CRLF in a header value would
    %% let the attacker inject arbitrary headers (or a whole second
    %% response) into the wire output. Must crash before it hits the
    %% socket.
    ?assertError(
        {header_injection, value, _},
        roadrunner_http1:response(
            302, [{~"location", ~"http://x.com\r\nX-Inject: evil"}], ~""
        )
    ).

response_rejects_lf_in_header_value_test() ->
    ?assertError(
        {header_injection, value, _},
        roadrunner_http1:response(200, [{~"x-foo", ~"line1\nline2"}], ~"")
    ).

response_rejects_nul_in_header_value_test() ->
    ?assertError(
        {header_injection, value, _},
        roadrunner_http1:response(200, [{~"x-foo", <<"a", 0, "b">>}], ~"")
    ).

response_rejects_cr_in_header_name_test() ->
    %% A CR in the NAME would also enable injection (the second line
    %% becomes a fresh header).
    ?assertError(
        {header_injection, name, _},
        roadrunner_http1:response(200, [{~"x-name\r\nInjected", ~"v"}], ~"")
    ).

response_rejects_lf_in_header_name_test() ->
    ?assertError(
        {header_injection, name, _},
        roadrunner_http1:response(200, [{~"x-name\nbad", ~"v"}], ~"")
    ).

response_rejects_nul_in_header_name_test() ->
    ?assertError(
        {header_injection, name, _},
        roadrunner_http1:response(200, [{<<"x-name", 0, "bad">>, ~"v"}], ~"")
    ).

%% --- parse_request/2 configurable limits ---

%% Each limit's reject path flips when the configured limit changes:
%% the same request is rejected under a tight limit and accepted under a
%% loose one. `Limits` is
%% `{max_request_line, max_header_line, max_header_block, max_header_count}`.

config_max_request_line_enforced_test() ->
    %% A 40-byte request line: rejected at a 16-byte cap, accepted at 8192.
    Req = ~"GET /a-fairly-long-path HTTP/1.1\r\nHost: x\r\n\r\n",
    ?assertEqual(
        {error, request_line_too_long},
        roadrunner_http1:parse_request(Req, {16, 8192, 10240, 100})
    ),
    ?assertMatch(
        {ok, #{method := ~"GET"}, _},
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 100})
    ).

config_max_header_line_enforced_test() ->
    %% A ~60-byte header line: rejected at a 20-byte cap, accepted at 8192.
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\nX-Trace: 0123456789abcdef0123456789\r\n\r\n",
    ?assertEqual(
        {error, header_too_long},
        roadrunner_http1:parse_request(Req, {8192, 20, 10240, 100})
    ),
    ?assertMatch(
        {ok, _, _},
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 100})
    ).

config_max_header_count_enforced_test() ->
    %% Three headers: rejected when the count cap is 2, accepted at 100.
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\nA: 1\r\nB: 2\r\n\r\n",
    ?assertEqual(
        {error, too_many_headers},
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 2})
    ),
    ?assertMatch(
        {ok, _, _},
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 100})
    ).

config_max_header_block_enforced_test() ->
    %% The cumulative header block is ~30 bytes: rejected at a 20-byte
    %% block cap, accepted at 10240.
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\nA: 1\r\nB: 2\r\n\r\n",
    ?assertEqual(
        {error, header_block_too_long},
        roadrunner_http1:parse_request(Req, {8192, 8192, 20, 100})
    ),
    ?assertMatch(
        {ok, _, _},
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 100})
    ).

config_defaults_match_parse_request_1_test() ->
    %% parse_request/1 must equal parse_request/2 with the default tuple.
    Req = ~"GET /x HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\n",
    ?assertEqual(
        roadrunner_http1:parse_request(Req),
        roadrunner_http1:parse_request(Req, {8192, 8192, 10240, 100})
    ).

%% --- extension methods take the general request-line path ---

extension_method_request_lines_test() ->
    %% Standard methods are matched as literals by the one-pass parser;
    %% an extension method goes through the general path, which must
    %% split the target the same way.
    [
        ?assertMatch(
            {ok, #{method := ~"PURGE", target := Target, path := Path, version := Version}, ~""},
            roadrunner_http1:parse_request(
                <<"PURGE ", Target/binary, " ", VersionBin/binary, "\r\nhost: x\r\n\r\n">>
            )
        )
     || {Target, Path, VersionBin, Version} <- [
            {~"/a?b", ~"/a", ~"HTTP/1.1", {1, 1}},
            {~"/?x", ~"/", ~"HTTP/1.1", {1, 1}},
            {~"/a?", ~"/a", ~"HTTP/1.1", {1, 1}},
            {~"/a", ~"/a", ~"HTTP/1.0", {1, 0}}
        ]
    ].

request_line_non_ascii_target_rejected_test() ->
    %% A request-target is US-ASCII (RFC 3986 §2): raw UTF-8 or other
    %% high bytes are a bad request line (RFC 9112 §3.2), in the path or
    %% the query, whether the 7-byte word scan or the byte walk meets them.
    [
        ?assertEqual(
            {error, bad_request_line},
            roadrunner_http1:parse_request_line(<<"GET ", Target/binary, " HTTP/1.1\r\n">>),
            Target
        )
     || Target <- [
            <<"/caf", 16#C3, 16#A9>>,
            <<"/", 16#C0, 16#AF>>,
            <<"/long/path/caf", 16#C3, 16#A9, "/more/path">>,
            <<"/p?q=caf", 16#C3, 16#A9>>,
            <<"/p?long=query&caf", 16#C3, 16#A9, "=more">>,
            <<"/", 16#80>>,
            <<"/", 16#FF>>
        ]
    ].

request_line_fragment_and_backslash_rejected_test() ->
    %% A fragment is never part of a request-target (RFC 9112 §3.2) and a
    %% backslash is no URI byte: both are a bad request line, in the path
    %% or the query. Bytes browsers send raw (`{` `}` `|` `^` `` ` ``) stay
    %% accepted.
    Parse = fun(Target) ->
        roadrunner_http1:parse_request_line(<<"GET ", Target/binary, " HTTP/1.1\r\n">>)
    end,
    [
        ?assertEqual({error, bad_request_line}, Parse(T), T)
     || T <- [~"/path#frag", ~"/a?b#c", ~"/path\\file", ~"/a?b=c\\d", ~"/long/path/here#x"]
    ],
    [
        ?assertMatch({ok, ~"GET", T, {1, 1}, ~""}, Parse(T), T)
     || T <- [~"/a|b^c", ~"/q?f={\"a\":1}&x=a|b^c`d"]
    ].

request_line_target_form_follows_method_test() ->
    %% RFC 9112 §3.2: origin-form for any method, absolute-form for an
    %% `http` or `https` URI with a valid host (§3.2.2), asterisk-form only
    %% for OPTIONS (§3.2.4), authority-form only for CONNECT (§3.2.3).
    Parse = fun(Method, Target) ->
        roadrunner_http1:parse_request_line(
            <<Method/binary, " ", Target/binary, " HTTP/1.1\r\n">>
        )
    end,
    ?assertMatch({ok, ~"OPTIONS", ~"*", {1, 1}, ~""}, Parse(~"OPTIONS", ~"*")),
    ?assertMatch(
        {ok, ~"GET", ~"http://example.com/a", _, _}, Parse(~"GET", ~"http://example.com/a")
    ),
    ?assertMatch({ok, ~"GET", ~"http://example.com", _, _}, Parse(~"GET", ~"http://example.com")),
    ?assertMatch(
        {ok, ~"GET", ~"HTTPS://Example.com:8443?q", _, _},
        Parse(~"GET", ~"HTTPS://Example.com:8443?q")
    ),
    ?assertMatch({ok, ~"PURGE", ~"/a", _, _}, Parse(~"PURGE", ~"/a")),
    [
        ?assertEqual({error, bad_request_line}, Parse(Method, Target), {Method, Target})
     || {Method, Target} <- [
            {~"GET", ~"*"},
            {~"POST", ~"*"},
            {~"OPTIONS", ~"*x"},
            {~"GET", ~"example.com:443"},
            {~"GET", ~"localhost:"},
            {~"GET", ~"a"},
            {~"GET", ~"1http://example.com/"},
            {~"GET", ~"ht~tp://example.com/"},
            {~"GET", ~"?q"},
            {~"GET", ~"urn:example:a"},
            {~"GET", ~"ftp://example.com/"},
            {~"GET", ~"httpx://example.com/"},
            {~"GET", ~"http:/example.com/"},
            {~"GET", ~"http://"},
            {~"GET", ~"http:///a"},
            {~"GET", ~"http://user@example.com/"},
            {~"GET", ~"https://exa mple.com/"}
        ]
    ].

request_absolute_form_routes_on_its_origin_form_test() ->
    %% RFC 9112 §3.2.2: an origin server MUST accept the absolute-form,
    %% and uses the target's host instead of the Host field. The request
    %% then reads like its origin-form: the path and query (an empty path
    %% read as `/`) for routing and `qs/1`, and the URI's authority as the
    %% Host, added when an HTTP/1.0 request sent none.
    Parse = fun(Target, Version, HostLines) ->
        {ok, Req, ~""} = roadrunner_http1:parse_request(
            <<"GET ", Target/binary, " HTTP/", Version/binary, "\r\n", HostLines/binary, "\r\n">>
        ),
        {
            roadrunner_req:path(Req),
            roadrunner_req:qs(Req),
            roadrunner_req:header(~"host", Req),
            [V || {~"host", V} <- roadrunner_req:headers(Req)]
        }
    end,
    ?assertEqual(
        {~"/a/b", ~"x=1", ~"example.com", [~"example.com"]},
        Parse(~"http://example.com/a/b?x=1", ~"1.1", ~"Host: other.example\r\n")
    ),
    ?assertEqual(
        {~"/", ~"", ~"Example.com:8080", [~"Example.com:8080"]},
        Parse(~"HTTP://Example.com:8080", ~"1.1", ~"Host: Example.com:8080\r\n")
    ),
    ?assertEqual(
        {~"/", ~"q", ~"[::1]:8443", [~"[::1]:8443"]},
        Parse(~"https://[::1]:8443?q", ~"1.1", ~"Host: x\r\n")
    ),
    ?assertEqual(
        {~"/a", ~"", ~"example.com", [~"example.com"]},
        Parse(~"http://example.com/a", ~"1.0", ~"")
    ).

request_asterisk_form_kept_as_sent_test() ->
    %% A server-wide `OPTIONS *` keeps its target and its Host.
    ?assertMatch(
        {ok, #{target := ~"*", path := ~"*", headers := [{~"host", ~"x"}]}, ~""},
        roadrunner_http1:parse_request(~"OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n")
    ).

request_absolute_form_still_needs_a_valid_host_field_test() ->
    %% The target's host wins, but the Host field rules still hold: an
    %% HTTP/1.1 request without one, or with an invalid one, is a 400
    %% (RFC 9112 §3.2).
    ?assertEqual(
        {error, missing_host},
        roadrunner_http1:parse_request(~"GET http://example.com/ HTTP/1.1\r\n\r\n")
    ),
    ?assertEqual(
        {error, bad_host},
        roadrunner_http1:parse_request(
            ~"GET http://example.com/ HTTP/1.1\r\nHost: a b\r\n\r\n"
        )
    ).

request_absolute_form_ignores_an_empty_host_test() ->
    %% RFC 9112 §3.2.2: the target's authority counts, on any version.
    [
        ?assertMatch(
            {ok,
                #{
                    target := ~"/a?b",
                    path := ~"/a",
                    headers := [{~"x", ~"1"}, {~"host", ~"example.com:81"}]
                },
                ~""},
            roadrunner_http1:parse_request(
                <<"GET http://example.com:81/a?b HTTP/", Version/binary, "\r\nX: 1\r\n",
                    Host/binary, "\r\n\r\n">>
            )
        )
     || Version <- [~"1.1", ~"1.0"], Host <- [~"Host:", ~"Host: ", ~"Host: \t "]
    ].

request_empty_host_without_absolute_form_is_bad_test() ->
    [
        ?assertEqual({error, bad_host}, roadrunner_http1:parse_request(Request))
     || Request <- [
            ~"GET / HTTP/1.1\r\nHost:\r\n\r\n",
            ~"GET //example.com/ HTTP/1.1\r\nHost:\r\n\r\n",
            ~"OPTIONS * HTTP/1.1\r\nHost:\r\n\r\n"
        ]
    ].

request_absolute_form_refuses_what_two_readers_may_read_apart_test() ->
    %% A proxy in front may take another line, or another part of a value, for
    %% the Host than we do, so none of these is guessed at (RFC 9112 §3.2).
    [
        ?assertEqual(
            {Fields, {error, Reason}},
            {Fields,
                roadrunner_http1:parse_request(
                    <<"GET http://a.example/ HTTP/1.1\r\n", Fields/binary, "\r\n">>
                )}
        )
     || {Fields, Reason} <- [
            {~"Host: a.example\r\nHost: b.example\r\n", duplicate_host},
            {~"Host: a.example\r\nHost: a.example\r\n", duplicate_host},
            {~"Host:\r\nHost: b.example\r\n", duplicate_host},
            {~"Host: b.example\r\nHost:\r\n", duplicate_host},
            {~"Host:\r\nHost:\r\n", duplicate_host},
            {~"Host: a.example, b.example\r\n", bad_host},
            {~"Host: user@a.example\r\n", bad_host},
            {~"Host: a.example/b\r\n", bad_host},
            {~"Host: :80\r\n", bad_host},
            {~"", missing_host}
        ]
    ],
    %% A line that is no field at all does not count as one.
    [
        ?assertMatch(
            {Fields, {error, _}},
            {Fields,
                roadrunner_http1:parse_request(
                    <<"GET http://a.example/ HTTP/1.1\r\n", Fields/binary, "\r\n">>
                )}
        )
     || Fields <- [
            ~"Host :\r\n",
            ~" Host:\r\n",
            ~"Host:\r\n b.example\r\n",
            ~"Host:\n\r\n"
        ]
    ].

request_absolute_form_replaces_another_host_test() ->
    %% As before: a valid Host beside the target is ignored, whatever it names. A
    %% comma is a byte of a host name (RFC 3986 §3.2.2), so the last one is one
    %% name and no list.
    [
        ?assertMatch(
            {Host, {ok, #{headers := [{~"host", ~"a.example"}]}, ~""}},
            {Host,
                roadrunner_http1:parse_request(
                    <<"GET http://a.example/ HTTP/1.1\r\nHost: ", Host/binary, "\r\n\r\n">>
                )}
        )
     || Host <- [~"b.example", ~"a.example:81", ~"b.example,c.example"]
    ].

request_line_connect_not_implemented_test() ->
    %% RFC 9110 §9.3.6: CONNECT asks for a tunnel, which roadrunner doesn't
    %% open, so it is a 501 whatever its target.
    [
        ?assertEqual(
            {error, not_implemented},
            roadrunner_http1:parse_request_line(<<"CONNECT ", Target/binary, " HTTP/1.1\r\n">>)
        )
     || Target <- [~"example.com:443", ~"/"]
    ],
    ?assertEqual(
        {error, not_implemented},
        roadrunner_http1:parse_request(
            ~"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"
        )
    ).

request_line_cut_inside_short_query_asks_for_more_test() ->
    %% The buffer ends a few bytes into the query: no space or CRLF yet.
    ?assertEqual({more, undefined}, roadrunner_http1:parse_request(~"GET /a?b")).

parse_chunk_size_over_budget_test() ->
    %% Refused from its size line, before any of its data.
    L = {8192, 10240, 100},
    ?assertEqual({error, content_length_too_large}, roadrunner_http1:parse_chunk(~"4\r\n", L, 3)),
    ?assertEqual({ok, ~"abc", <<>>}, roadrunner_http1:parse_chunk(~"3\r\nabc\r\n", L, 3)).

%% `parse_chunk_part/4` hands a chunk over 64 KB back as it arrives; a
%% smaller one, the last chunk, a partial size line and errors come as from
%% `parse_chunk/3`.
parse_chunk_part_test() ->
    L = {8192, 10240, 100},
    ?assertEqual(
        {part, ~"ab", 65535}, roadrunner_http1:parse_chunk_part(~"10001\r\nab", L, infinity, 0)
    ),
    ?assertEqual({part, ~"cd", 1}, roadrunner_http1:parse_chunk_part(~"cd", L, infinity, 3)),
    ?assertEqual({ok, ~"e", ~"x"}, roadrunner_http1:parse_chunk_part(~"e\r\nx", L, infinity, 1)),
    ?assertEqual({more, undefined}, roadrunner_http1:parse_chunk_part(~"3\r\nab", L, infinity, 0)),
    ?assertEqual({ok, ~"abc", <<>>}, roadrunner_http1:parse_chunk_part(~"3\r\nabc\r\n", L, 3, 0)),
    ?assertEqual({more, undefined}, roadrunner_http1:parse_chunk_part(~"1", L, infinity, 0)),
    ?assertEqual({ok, last, [], ~"n"}, roadrunner_http1:parse_chunk_part(~"0\r\n\r\nn", L, 0, 0)),
    ?assertEqual(
        {error, content_length_too_large}, roadrunner_http1:parse_chunk_part(~"4\r\n", L, 3, 0)
    ),
    ?assertEqual(
        {error, bad_chunk_size}, roadrunner_http1:parse_chunk_part(~"x\r\n", L, infinity, 0)
    ).

%% --- parse_head_again/2 ---

head_in_pieces_parses_like_the_whole_test() ->
    %% However two cuts split them, requests parse to the same as whole: the
    %% last piece that completes a head is parsed, the pieces before it only
    %% where that is due.
    lists:foreach(
        fun(Bytes) ->
            Whole = roadrunner_http1:parse_request(Bytes),
            Size = byte_size(Bytes),
            [
                ?assertEqual(Whole, parse_pieces(Bytes, [A, B, Size]))
             || A <- lists:seq(1, Size - 2), B <- lists:seq(A + 1, Size - 1)
            ]
        end,
        [
            ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
            ~"\r\nGET /a?b HTTP/1.1\r\nHost: x\r\nX-Y: z\r\n\r\n",
            ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\n\r\n\r\n",
            ~"GET / HTTP/1.1\r\nHost x\r\n\r\n",
            ~"GET / HTTP/1.1\r\n\r\n"
        ]
    ).

head_past_a_limit_is_refused_on_the_way_test() ->
    %% One byte at a time and no end in sight: refused within a KB of the
    %% limit it passes.
    Limits = {8192, 8192, 10240, 100},
    lists:foreach(
        fun({Start, Fill, Limit, Reason}) ->
            {Refused, {error, Reason}} = drip(Start, Fill, Limits),
            ?assert(Refused > Limit),
            ?assert(Refused =< Limit + byte_size(Start) + 1024)
        end,
        [
            {~"GET /", ~"a", 8192, request_line_too_long},
            {~"GET / HTTP/1.1\r\nHost: x\r\nX: ", ~"a", 8192, header_too_long}
        ]
    ).

head_is_parsed_again_at_its_end_and_each_kb_test() ->
    Again = fun roadrunner_http1:parse_head_again/2,
    ?assertNot(Again(~"GET / HTTP/1.1\r\nHost: x\r\n", 1)),
    ?assertNot(Again(~"GET / HTTP/1.1\r\nHost: x\r\n\r", 1)),
    ?assert(Again(~"GET / HTTP/1.1\r\nHost: x\r\n\r\n", 1)),
    ?assert(Again(~"GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HT", 10)),
    ?assertNot(Again(binary:copy(~"a", 1023), 1)),
    ?assert(Again(binary:copy(~"a", 1024), 1)),
    ?assertNot(Again(binary:copy(~"a", 1025), 1)),
    ?assert(Again(binary:copy(~"a", 3000), 1500)).

%% The parse of `Bytes` cut at `Ends`, as the connection does it: the first
%% piece always, later ones where they may complete the head.
parse_pieces(Bytes, [First | Ends]) ->
    parse_pieces(Bytes, First, Ends, parse_to(Bytes, First)).

parse_pieces(Bytes, Last, [End | Ends], {more, _}) ->
    Read = binary:part(Bytes, 0, End),
    case roadrunner_http1:parse_head_again(Read, End - Last) of
        true -> parse_pieces(Bytes, End, Ends, parse_to(Bytes, End));
        false -> parse_pieces(Bytes, End, Ends, {more, undefined})
    end;
parse_pieces(Bytes, Last, _Ends, {ok, Req, Rest}) ->
    %% What comes after the head stays, whole.
    {ok, Req, <<Rest/binary, (binary:part(Bytes, Last, byte_size(Bytes) - Last))/binary>>};
parse_pieces(_Bytes, _Last, _Ends, Result) ->
    Result.

parse_to(Bytes, End) ->
    roadrunner_http1:parse_request(binary:part(Bytes, 0, End)).

drip(Read0, Fill, Limits) ->
    Read = <<Read0/binary, Fill/binary>>,
    case
        roadrunner_http1:parse_head_again(Read, byte_size(Fill)) andalso
            roadrunner_http1:parse_request(Read, Limits)
    of
        {error, _} = Error -> {byte_size(Read), Error};
        _NotYet -> drip(Read, Fill, Limits)
    end.
