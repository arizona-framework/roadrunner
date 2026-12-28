-module(roadrunner_static_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% =============================================================================
%% Built-in static file handler — end-to-end via a real listener and tmpdir.
%% =============================================================================

static_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({Dir, Port}) ->
        [
            {"serves a file with text/html content-type", fun() ->
                Reply = http_get(Port, ~"/static/hello.html"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(
                    Reply, ~"content-type: text/html; charset=utf-8", [caseless]
                ),
                {match, _} = re:run(Reply, ~"<h1>Hello</h1>")
            end},
            {"serves a CSS file with text/css content-type", fun() ->
                Reply = http_get(Port, ~"/static/main.css"),
                {match, _} = re:run(Reply, ~"content-type: text/css", [caseless]),
                {match, _} = re:run(Reply, ~"color: red")
            end},
            {"serves an unknown extension as application/octet-stream", fun() ->
                Reply = http_get(Port, ~"/static/blob.bin"),
                {match, _} = re:run(
                    Reply, ~"content-type: application/octet-stream", [caseless]
                )
            end},
            {"missing file returns 404", fun() ->
                Reply = http_get(Port, ~"/static/missing.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"path traversal with .. returns 404", fun() ->
                Reply = http_get(Port, ~"/static/../etc/passwd"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"empty path returns 404 (read on directory fails)", fun() ->
                Reply = http_get(Port, ~"/static/"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"sets an ETag header on successful responses", fun() ->
                Reply = http_get(Port, ~"/static/hello.html"),
                {match, [_, ETag]} = re:run(
                    Reply, ~"etag: (\"[^\"]+\")", [caseless, {capture, all, binary}]
                ),
                ?assertMatch(<<$", _/binary>>, ETag),
                %% Same request with the matching If-None-Match must 304.
                Reply2 = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-None-Match", ETag}]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2)
            end},
            {"non-matching If-None-Match still returns 200", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-None-Match", ~"\"stale-etag\""}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"Range: bytes=0-3 returns 206 with the first 4 bytes", fun() ->
                %% hello.html is "<h1>Hello</h1>" (14 bytes); 0-3 → "<h1>".
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=0-3"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 0-3/14", [caseless]),
                {match, _} = re:run(Reply, ~"content-length: 4", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"<h1>", Body)
            end},
            {"Range: bytes=4- returns suffix from byte 4 to end", fun() ->
                %% bytes 4..13 → "Hello</h1>" (10 bytes).
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=4-"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 4-13/14", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"Hello</h1>", Body)
            end},
            {"Range: bytes=-5 returns the last 5 bytes", fun() ->
                %% Last 5 bytes of "<h1>Hello</h1>" → "</h1>".
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=-5"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 9-13/14", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"</h1>", Body)
            end},
            {"unsatisfiable range returns 416", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=100-200"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply),
                %% Per RFC 7233 §4.4 the response should carry
                %% Content-Range: bytes */<size> so clients can detect
                %% the resource size.
                {match, _} = re:run(Reply, ~"content-range: bytes \\*/14", [caseless])
            end},
            {"malformed Range header falls through to 200", fun() ->
                %% RFC 7233 §3.1: server MUST ignore Range it doesn't
                %% understand. We'd rather serve the full file than 416.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"items=0-3"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"multi-range request falls through to 200", fun() ->
                %% Multipart/byteranges responses aren't implemented; we
                %% serve the full file rather than the first range only.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=0-3,5-9"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"suffix length of 0 is unsatisfiable", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=-0"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply)
            end},
            {"open-ended range with start beyond size is unsatisfiable", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=100-"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply)
            end},
            {"open-ended range with non-numeric start falls through to 200", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=abc-"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"full range with non-numeric start falls through to 200", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=abc-5"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"range with no dash falls through to 200", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=abc"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"negative suffix length is malformed and falls through to 200", fun() ->
                %% `bytes=--1` parses to suffix-spec "-1" which is a
                %% negative integer — per RFC 7233 §3.1 the server MUST
                %% ignore a Range it doesn't understand.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=--1"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"non-numeric suffix length falls through to 200", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=-abc"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"signed range bounds are malformed and fall through to 200", fun() ->
                [
                    ?assertMatch(
                        <<"HTTP/1.1 200 ", _/binary>>,
                        http_get_with(Port, ~"/static/hello.html", [{~"Range", V}])
                    )
                 || V <- [~"bytes=+0-", ~"bytes=0-+4", ~"bytes=+0-4", ~"bytes=-+4"]
                ]
            end},
            {"sets a Last-Modified header in IMF-fixdate format", fun() ->
                Reply = http_get(Port, ~"/static/hello.html"),
                {match, _} = re:run(
                    Reply,
                    %% Sun, 06 Nov 1994 08:49:37 GMT — three-letter
                    %% day, two-digit day, three-letter month, four-digit
                    %% year, HH:MM:SS, literal GMT.
                    ~"last-modified: [A-Z][a-z][a-z], \\d{2} [A-Z][a-z][a-z] \\d{4} \\d{2}:\\d{2}:\\d{2} GMT",
                    [caseless]
                )
            end},
            {"If-Modified-Since matching the file's mtime returns 304", fun() ->
                %% First fetch the actual Last-Modified to feed back.
                Reply1 = http_get(Port, ~"/static/hello.html"),
                {match, [_, LastMod]} = re:run(
                    Reply1,
                    ~"last-modified: ([^\r\n]+)",
                    [caseless, {capture, all, binary}]
                ),
                Reply2 = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-Modified-Since", LastMod}]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2)
            end},
            {"If-Modified-Since older than mtime returns 200", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-Modified-Since", ~"Mon, 01 Jan 1990 00:00:00 GMT"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"If-Modified-Since with a signed field is ignored", fun() ->
                %% `+6` is not a decimal day: the whole date is invalid, so
                %% the far-future date must not turn the reply into a 304.
                Reply = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-Modified-Since", ~"Fri, +6 Nov 2099 08:49:37 GMT"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"malformed If-Modified-Since is ignored", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-Modified-Since", ~"not a real date"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"If-Modified-Since with valid format but bogus month is ignored", fun() ->
                %% Pattern-matches the IMF-fixdate shape but `Xyz` isn't
                %% a real month — exercises the try/catch error path.
                Reply = http_get_with(
                    Port,
                    ~"/static/hello.html",
                    [{~"If-Modified-Since", ~"Sun, 06 Xyz 1994 08:49:37 GMT"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"empty file with no Range serves 200 with empty body", fun() ->
                Reply = http_get(Port, ~"/static/empty.txt"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-length: 0", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"", Body)
            end},
            {"suffix range on empty file is unsatisfiable", fun() ->
                %% Suffix `bytes=-5` against a 0-byte file: the suffix
                %% logic guard is `S > 0, Size > 0`; Size=0 fails → 416.
                Reply = http_get_with(
                    Port, ~"/static/empty.txt", [{~"Range", ~"bytes=-5"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes \\*/0", [caseless])
            end},
            {"open-ended range on empty file is unsatisfiable", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/empty.txt", [{~"Range", ~"bytes=0-"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply)
            end},
            {"range past end clamps to last byte", fun() ->
                %% hello.html is 14 bytes; bytes=10-100 → end clamps to 13.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=10-100"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 10-13/14", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"/h1>", Body)
            end},
            {"range covering exactly the whole file returns 206", fun() ->
                %% bytes=0-13 against 14-byte file = entire content as 206.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=0-13"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 0-13/14", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"<h1>Hello</h1>", Body)
            end},
            {"suffix length larger than file size returns whole file", fun() ->
                %% bytes=-100 on 14-byte file → suffix-spec 100, S > Size,
                %% Start = max(0, Size - S) = max(0, -86) = 0; range 0-13.
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=-100"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-range: bytes 0-13/14", [caseless])
            end},
            {"HEAD returns headers only — no body bytes follow", fun() ->
                Reply = http_request(Port, ~"HEAD", ~"/static/hello.html", []),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-length: 14", [caseless]),
                [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(<<>>, Body)
            end},
            {"percent-encoded .. decodes to a .. segment and is rejected", fun() ->
                %% The router now percent-decodes captured segments, so
                %% `%2E%2E` becomes `..`; here it lands as its own
                %% segment (there is a raw `/` after it), which the
                %% `..` validator rejects → 404. (Before decoding this
                %% 404'd only incidentally, as a literal missing entry.)
                Reply = http_get(Port, ~"/static/%2E%2E/hello.html"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"percent-encoded ../ inside one segment cannot escape the docroot", fun() ->
                %% The dangerous case decoding introduces: `%2e%2e%2f...`
                %% has no raw `/`, so it is ONE captured segment that
                %% decodes to `../<docroot>/hello.html` — a real, existing
                %% file reached by escaping and re-entering the docroot. A
                %% whole-segment `=:= ".."` check would pass this and serve
                %% the file; `validate_segments/1` splits the segment and
                %% rejects the `..` component → 404.
                Base = list_to_binary(filename:basename(Dir)),
                Escape = iolist_to_binary([~"/static/%2e%2e%2f", Base, ~"%2fhello.html"]),
                Reply = http_get(Port, Escape),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"percent-encoded absolute path cannot escape the docroot", fun() ->
                %% The other case decoding introduces: encoding every `/` as
                %% `%2f` leaves no raw `/`, so the whole thing is ONE captured
                %% segment that decodes to an ABSOLUTE path (here hello.html's
                %% own absolute path — a real, existing file). `filename:join/1`
                %% drops the docroot the moment a component is absolute, so a
                %% `..`-only check would serve the file; `validate_segments/1`
                %% rejects the absolute segment → 404.
                AbsFile = list_to_binary(filename:join(Dir, "hello.html")),
                Encoded = binary:replace(AbsFile, ~"/", ~"%2f", [global]),
                Reply = http_get(Port, <<"/static/", Encoded/binary>>),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"percent-encoded control byte in a segment → 404, no crash", fun() ->
                %% Decoding now hands the handler attacker-controlled bytes,
                %% including the control range `%00`-`%1f`. A decoded NUL
                %% passes the traversal check (relative, no `..`) and reaches
                %% `file:read_link_info/2`, which returns `{error, badarg}` —
                %% the catch-all serves 404 rather than letting the badarg
                %% crash the connection process.
                Reply = http_get(Port, ~"/static/foo%00bar"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"directory path resolves to a non-regular file → 404", fun() ->
                Reply = http_get(Port, ~"/static/subdir"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"trailing slash on a file still serves the file", fun() ->
                %% `filename:join([Dir, "hello.html", <<>>])` collapses
                %% the empty trailing segment back to `Dir/hello.html`,
                %% so `/static/hello.html/` and `/static/hello.html`
                %% are equivalent. Locked in so a future "strip empty
                %% segments differently" change is deliberate.
                Reply = http_get(Port, ~"/static/hello.html/"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply)
            end},
            {"in-docroot symlink with relative target is followed by default", fun() ->
                %% Default `symlink_policy => refuse_escapes`
                %% allows relative-target symlinks that don't
                %% contain `..`. The notes_link.txt → notes.txt
                %% target lives in the same directory.
                Reply = http_get(Port, ~"/static/notes_link.txt"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello via link")
            end},
            {"absolute symlink pointing outside the docroot is refused", fun() ->
                %% This is the headline hardening: a symlink whose
                %% absolute target leaves `dir` returns 404 by
                %% default, even though the kernel would happily
                %% follow it.
                Reply = http_get(Port, ~"/static/escape_link.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"absolute symlink whose target lives inside the docroot is followed", fun() ->
                %% Covers the acceptance side of the absolute-pathtype
                %% branch; the prefix check on `[absname(Dir), $/]`
                %% must say `=/= nomatch`.
                Reply = http_get(Port, ~"/static/inside_abs_link.txt"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello via link")
            end},
            {"absolute symlink to a sibling-prefixed dir is refused", fun() ->
                %% `<Dir>_evil/leak.txt` shares a prefix with `<Dir>`
                %% but is NOT inside it. The trailing `/` on the
                %% prefix check is what saves us here — without it,
                %% `string:prefix` would match and the leak would
                %% pass.
                Reply = http_get(Port, ~"/static/sibling_attack.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"relative symlink with .. segments in target is refused", fun() ->
                Reply = http_get(Port, ~"/static/dotdot_link.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"relative .. symlink to an existing file outside is refused", fun() ->
                Reply = http_get(Port, ~"/static/dotdot_real_link.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply),
                ?assertEqual(nomatch, binary:match(Reply, ~"sibling leak"))
            end},
            {"relative symlink chained to one that escapes is refused", fun() ->
                %% Each hop of the chain is checked, not just the first:
                %% `chain_link.txt` names an in-docroot link, which names
                %% a file outside.
                Reply = http_get(Port, ~"/static/chain_link.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply),
                ?assertEqual(nomatch, binary:match(Reply, ~"sibling leak"))
            end},
            {"symlink loop is refused once the kernel's hop limit is spent", fun() ->
                Reply = http_get(Port, ~"/static/loop_a.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"symlink chained to one that stays inside is served", fun() ->
                Reply = http_get(Port, ~"/static/chain_safe_link.txt"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply)
            end},
            {"symlink whose target is a directory still returns 404", fun() ->
                %% After the symlink-policy gate approves the follow,
                %% `read_file_info` on the target reports
                %% `type = directory` — non-regular → 404.
                Reply = http_get(Port, ~"/static/subdir_link"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
            end},
            {"Accept-Encoding gzip serves .gz sibling with Content-Encoding", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/compressible.css",
                    [{~"Accept-Encoding", ~"gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: gzip", [caseless]),
                {match, _} = re:run(Reply, ~"vary: Accept-Encoding", [caseless]),
                %% Content-Type still reflects the original file's extension.
                {match, _} = re:run(Reply, ~"content-type: text/css", [caseless]),
                %% Body is the exact bytes of `<file>.gz` on disk.
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                Expected = zlib:gzip(
                    <<"body { background: white; padding: 1em; }">>
                ),
                ?assertEqual(Expected, Body)
            end},
            {"Accept-Encoding gzip with no .gz sibling falls back to plain", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/main.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                {match, _} = re:run(Reply, ~"color: red")
            end},
            {"no Accept-Encoding serves plain file even when .gz exists", fun() ->
                Reply = http_get(Port, ~"/static/compressible.css"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(
                    <<"body { background: white; padding: 1em; }">>, Body
                )
            end},
            {"Range header disables gzip-sibling and serves raw bytes", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/compressible.css",
                    [
                        {~"Accept-Encoding", ~"gzip"},
                        {~"Range", ~"bytes=0-3"}
                    ]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"body", Body)
            end},
            {"If-None-Match from a gzip-served response still 304s", fun() ->
                %% ETag is the original file's, so cache validation
                %% works regardless of which variant the client first
                %% received.
                Reply = http_get_with(
                    Port,
                    ~"/static/compressible.css",
                    [{~"Accept-Encoding", ~"gzip"}]
                ),
                {match, [_, ETag]} = re:run(
                    Reply, ~"etag: (\"[^\"]+\")", [caseless, {capture, all, binary}]
                ),
                Reply2 = http_get_with(
                    Port,
                    ~"/static/compressible.css",
                    [
                        {~"Accept-Encoding", ~"gzip"},
                        {~"If-None-Match", ETag}
                    ]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2)
            end},
            {"Accept-Encoding br serves the .br sibling with Content-Encoding", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/bronly.css", [{~"Accept-Encoding", ~"br"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: br", [caseless]),
                {match, _} = re:run(Reply, ~"vary: Accept-Encoding", [caseless]),
                %% Content-Type reflects the original `.css`, not `.br`.
                {match, _} = re:run(Reply, ~"content-type: text/css", [caseless]),
                %% Content-Length is the `.br` sibling's size (19 bytes).
                {match, _} = re:run(Reply, ~"content-length: 19", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"brotli-bytes-bronly", Body)
            end},
            {"br is preferred over gzip when both siblings exist", fun() ->
                %% Browsers send `br;q=1, gzip;q=0.8`; plain substring of
                %% both tokens matches, and brotli wins.
                Reply = http_get_with(
                    Port,
                    ~"/static/both.css",
                    [{~"Accept-Encoding", ~"br;q=1, gzip;q=0.8"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: br", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"brotli-bytes-both", Body)
            end},
            {"br accepted but no .br sibling falls back to the .gz sibling", fun() ->
                %% compressible.css has a `.gz` but no `.br`; a client that
                %% accepts both gets gzip.
                Reply = http_get_with(
                    Port,
                    ~"/static/compressible.css",
                    [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: gzip", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(
                    zlib:gzip(<<"body { background: white; padding: 1em; }">>), Body
                )
            end},
            {"br-only accept with just a .gz sibling serves raw", fun() ->
                %% br is accepted but no `.br` exists; gzip is not accepted,
                %% so the existing `.gz` is not served — raw file wins.
                Reply = http_get_with(
                    Port, ~"/static/compressible.css", [{~"Accept-Encoding", ~"br"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(<<"body { background: white; padding: 1em; }">>, Body)
            end},
            {"both encodings accepted but no siblings on disk serves raw", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/main.css", [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                {match, _} = re:run(Reply, ~"color: red")
            end},
            {"Range header disables the br-sibling and serves raw bytes", fun() ->
                Reply = http_get_with(
                    Port,
                    ~"/static/bronly.css",
                    [
                        {~"Accept-Encoding", ~"br"},
                        {~"Range", ~"bytes=0-1"}
                    ]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                nomatch = re:run(Reply, ~"content-encoding:", [caseless]),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"h1", Body)
            end},
            {"If-None-Match from a br-served response still 304s", fun() ->
                %% ETag is the original file's, reused across variants.
                Reply = http_get_with(
                    Port, ~"/static/bronly.css", [{~"Accept-Encoding", ~"br"}]
                ),
                {match, [_, ETag]} = re:run(
                    Reply, ~"etag: (\"[^\"]+\")", [caseless, {capture, all, binary}]
                ),
                Reply2 = http_get_with(
                    Port,
                    ~"/static/bronly.css",
                    [
                        {~"Accept-Encoding", ~"br"},
                        {~"If-None-Match", ETag}
                    ]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2)
            end}
        ]
    end}.

%% =============================================================================
%% Symlink policy modes — exercised on dedicated listeners so the route
%% opts differ from the default `refuse_escapes` setup above.
%% =============================================================================

symlink_policy_follow_test_() ->
    {setup, fun() -> setup_with_policy(static_test_follow, follow) end,
        fun({Name, _, _}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, _Dir, Port}) ->
            {"policy=follow serves a symlink that escapes the docroot", fun() ->
                Reply = http_get(Port, ~"/static/escape_link.txt"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"escaped content")
            end}
        end}.

symlink_policy_refuse_test_() ->
    {setup, fun() -> setup_with_policy(static_test_refuse, refuse) end,
        fun({Name, _, _}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, _Dir, Port}) ->
            [
                {"policy=refuse rejects even an in-docroot relative symlink", fun() ->
                    Reply = http_get(Port, ~"/static/notes_link.txt"),
                    ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply)
                end},
                {"policy=refuse still serves regular files", fun() ->
                    Reply = http_get(Port, ~"/static/notes.txt"),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply)
                end}
            ]
        end}.

%% =============================================================================
%% Every part of the path is held to the policy: directories, targets with
%% `..`, and precompressed siblings.
%% =============================================================================

symlink_policy_holds_for_the_whole_path_test_() ->
    {setup, fun setup_links/0, fun cleanup_links/1, fun({_Tmp, Get}) ->
        Served = fun(Policy, Path, Body) ->
            {atom_to_list(Policy) ++ " serves " ++ binary_to_list(Path), fun() ->
                Reply = Get(Policy, Path),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                ?assertMatch([_, Body], binary:split(Reply, ~"\r\n\r\n"))
            end}
        end,
        Refused = fun(Policy, Path) ->
            {atom_to_list(Policy) ++ " refuses " ++ binary_to_list(Path), fun() ->
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Get(Policy, Path))
            end}
        end,
        [
            %% A directory link out of the docroot, directly and behind
            %% another link, and one that stays inside.
            Refused(refuse_escapes, ~"out/secret.txt"),
            Refused(refuse_escapes, ~"to_out/secret.txt"),
            Served(refuse_escapes, ~"in/a.txt", ~"inside"),
            Served(refuse_escapes, ~"abs_in/a.txt", ~"inside"),
            Refused(refuse, ~"in/a.txt"),
            Served(refuse, ~"sub/deep/a.txt", ~"inside"),
            Served(follow, ~"out/secret.txt", ~"outside"),
            %% No file there: a missing one, a link to a directory.
            Refused(follow, ~"missing.txt"),
            Refused(follow, ~"in"),
            %% `..` in a target: it may climb, not past the docroot.
            Served(refuse_escapes, ~"sub/up.txt", ~"top"),
            Refused(refuse_escapes, ~"sub/up_out.txt"),
            Refused(refuse_escapes, ~"abs_up_out.txt"),
            %% A `..` after a directory link climbs from where it led.
            Served(refuse_escapes, ~"through_link.txt", ~"beside"),
            %% A `.` segment is no directory of its own.
            Served(refuse_escapes, ~"sub/./deep/a.txt", ~"inside"),
            Refused(refuse_escapes, ~"sub/."),
            Refused(refuse_escapes, ~""),
            Refused(refuse_escapes, ~"top.txt/more"),
            %% A `/` at the end of a target makes it a directory.
            Refused(refuse_escapes, ~"file_as_dir.txt"),
            Served(refuse_escapes, ~"in_slash/a.txt", ~"inside"),
            %% A link to the docroot itself, by its two spellings.
            Served(refuse_escapes, ~"self/top.txt", ~"top"),
            Served(refuse_escapes, ~"self_slash/top.txt", ~"top"),
            %% A name that is not UTF-8.
            Served(refuse_escapes, ~"to_latin1.txt", ~"latin1"),
            %% A sibling link: the plain file is served in its place.
            Served(refuse_escapes, ~"top.txt", ~"top"),
            Served(refuse, ~"top.txt", ~"top"),
            Served(follow, ~"top.txt", ~"outside"),
            Served(refuse_escapes, ~"sibling_in.txt", ~"inside"),
            Served(refuse, ~"sibling_in.txt", ~"plain")
        ]
    end}.

a_cached_file_is_not_shared_across_policies_test() ->
    %% A `follow` route caches what it serves through a directory link; a
    %% stricter route on the same directory must still refuse it.
    ok = start_static_cache(),
    Tmp = string:trim(os:cmd("mktemp -d")),
    Dir = filename:join(Tmp, "www"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = filelib:ensure_dir(filename:join(Tmp, "out/x")),
    ok = file:write_file(filename:join(Tmp, "out/secret.txt"), ~"outside"),
    ok = file:make_symlink("../out", filename:join(Dir, "out")),
    Route = fun(Path, Policy) ->
        {Path, roadrunner_static, #{dir => Dir, symlink_policy => Policy, cache_ttl_ms => infinity}}
    end,
    {ok, _} = roadrunner_listener:start_link(static_test_shared, #{
        port => 0, routes => [Route(~"/f/*path", follow), Route(~"/r/*path", refuse_escapes)]
    }),
    Port = roadrunner_listener:port(static_test_shared),
    Followed = http_get(Port, ~"/f/out/secret.txt"),
    Refused = http_get(Port, ~"/r/out/secret.txt"),
    ok = roadrunner_listener:stop(static_test_shared),
    ok = stop_static_cache(),
    ok = file:del_dir_r(Tmp),
    ?assertMatch([_, ~"outside"], binary:split(Followed, ~"\r\n\r\n")),
    ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Refused).

a_docroot_spelled_with_dots_is_served_test_() ->
    [
        {binary_to_list(Suffix), fun() ->
            Tmp = string:trim(os:cmd("mktemp -d")),
            ok = file:write_file(filename:join(Tmp, "a.txt"), ~"dotted"),
            Dir = iolist_to_binary([Tmp, Suffix]),
            Req = #{
                method => ~"GET",
                headers => [],
                bindings => #{~"path" => [~"a.txt"]},
                state => roadrunner_static:init_route(#{dir => Dir})
            },
            {Response, _} = roadrunner_static:handle(Req),
            ok = file:del_dir_r(Tmp),
            ?assertMatch({sendfile, 200, _, {_, 0, 6}}, Response)
        end}
     || Suffix <- [~"/.", ~"/./", ~"/././.", ~"/"]
    ].

the_path_served_is_the_one_joined_test_() ->
    %% The file is found where `filename:join/1` puts the request's segments
    %% below the docroot, whichever docroot and however many they are.
    {setup,
        fun() ->
            Tmp = list_to_binary(string:trim(os:cmd("mktemp -d"))),
            ok = filelib:ensure_dir(filename:join(Tmp, ~"a/b/c/x")),
            [ok = file:write_file(filename:join(Tmp, F), ~"12") || F <- [~"f", ~"a/f", ~"a/b/c/f"]],
            Tmp
        end,
        fun(Tmp) -> ok = file:del_dir_r(Tmp) end, fun(Tmp) ->
            Below = tl(filename:split(Tmp)),
            [
                {lists:flatten(io_lib:format("~0p", [{Dir, Segments, Policy}])), fun() ->
                    Req = #{
                        method => ~"GET",
                        headers => [],
                        bindings => #{~"path" => Segments},
                        state => roadrunner_static:init_route(#{
                            dir => Dir, symlink_policy => Policy
                        })
                    },
                    Path = filename:join([Dir | Segments]),
                    ?assertMatch(
                        {{sendfile, 200, _, {{fresh, Path}, 0, 2}}, _},
                        roadrunner_static:handle(Req)
                    )
                end}
             || {Dir, Segments} <- [
                    {Tmp, [~"f"]},
                    {Tmp, [~"a", ~"f"]},
                    {Tmp, [~"a", ~"b", ~"c", ~"f"]},
                    {Tmp, [~".", ~"a", ~".", ~".", ~"f"]},
                    {~"/", Below ++ [~"a", ~"f"]},
                    {~"/", [~"." | Below] ++ [~"f"]}
                ],
                Policy <- [follow, refuse_escapes]
            ]
        end}.

a_file_that_changes_while_it_is_read_is_not_held_test() ->
    Info = fun(Size, Mtime) -> {ok, #file_info{type = regular, size = Size, mtime = Mtime}} end,
    Same = Info(3, 100),
    Check = fun(Before, Read, After) ->
        roadrunner_static:unchanged(Before, Read, After, 3, 100)
    end,
    ?assertEqual({ok, ~"abc"}, Check(Same, {ok, ~"abc"}, Same)),
    Error = {error, estale},
    [
        ?assertEqual(changed, Check(Before, Read, After))
     || {Before, Read, After} <- [
            {Info(4, 100), {ok, ~"abc"}, Same},
            {Info(3, 101), {ok, ~"abc"}, Same},
            {{ok, #file_info{type = device, size = 3, mtime = 100}}, {ok, ~"abc"}, Same},
            {Error, {ok, ~"abc"}, Same},
            {Same, {ok, ~"ab"}, Same},
            {Same, {ok, ~"abcd"}, Same},
            {Same, eof, Same},
            {Same, Error, Same},
            {Same, {ok, ~"abc"}, Info(4, 100)},
            {Same, {ok, ~"abc"}, Info(3, 101)},
            {Same, {ok, ~"abc"}, Error}
        ]
    ].

only_a_size_looked_up_for_the_request_is_fresh_test() ->
    %% With the metadata cache the size may be an old one, and the step that
    %% reads a fresh file has no limit.
    {ok, _} = application:ensure_all_started(roadrunner),
    Tmp = list_to_binary(string:trim(os:cmd("mktemp -d"))),
    Path = filename:join(Tmp, ~"f"),
    Br = <<Path/binary, ".br">>,
    [ok = file:write_file(F, Bytes) || {F, Bytes} <- [{Path, ~"12"}, {Br, ~"b"}]],
    Sources = fun(Opts, Headers) ->
        Req = #{
            method => ~"GET",
            headers => Headers,
            bindings => #{~"path" => [~"f"]},
            state => roadrunner_static:init_route(Opts#{dir => Tmp})
        },
        [
            begin
                {{sendfile, _, _, {Source, _, _}}, _} = roadrunner_static:handle(Req),
                Source
            end
         || _ <- [first, second]
        ]
    end,
    AcceptBr = [{~"accept-encoding", ~"br"}],
    ?assertEqual([{fresh, Path}, {fresh, Path}], Sources(#{}, [])),
    ?assertEqual([{fresh, Br}, {fresh, Br}], Sources(#{}, AcceptBr)),
    %% A range is not all of the file.
    ?assertEqual([Path, Path], Sources(#{}, [{~"range", ~"bytes=0-0"}])),
    ok = roadrunner_static:cache_clear(),
    ?assertEqual([Path, Path], Sources(#{cache_ttl_ms => infinity}, [])),
    ?assertEqual([Br, Br], Sources(#{cache_ttl_ms => infinity}, AcceptBr)),
    ok = roadrunner_static:cache_clear(),
    ok = file:del_dir_r(Tmp).

a_file_in_the_root_directory_is_served_test() ->
    %% The docroot `/` has no other `/` to add before a path below it.
    Tmp = string:trim(os:cmd("mktemp -d")),
    ok = file:write_file(filename:join(Tmp, "a.txt"), ~"rooted"),
    {ok, _} = roadrunner_listener:start_link(static_test_root, #{
        port => 0, routes => [{~"/s/*path", roadrunner_static, #{dir => ~"/"}}]
    }),
    Reply = http_get(
        roadrunner_listener:port(static_test_root), list_to_binary(["/s", Tmp, "/a.txt"])
    ),
    ok = roadrunner_listener:stop(static_test_root),
    ok = file:del_dir_r(Tmp),
    ?assertMatch([_, ~"rooted"], binary:split(Reply, ~"\r\n\r\n")).

setup_links() ->
    Tmp = string:trim(os:cmd("mktemp -d")),
    Dir = filename:join(Tmp, "www"),
    Out = filename:join(Tmp, "out"),
    Write = fun(Path, Body) ->
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Body)
    end,
    Link = fun(Target, Name) -> ok = file:make_symlink(Target, filename:join(Dir, Name)) end,
    Write(filename:join(Out, "secret.txt"), ~"outside"),
    Write(filename:join(Dir, "top.txt"), ~"top"),
    Write(filename:join(Dir, "sibling_in.txt"), ~"plain"),
    Write(filename:join(Dir, "sub/beside.txt"), ~"beside"),
    Write(filename:join(Dir, "sub/deep/a.txt"), ~"inside"),
    Link(Out, "out"),
    Link("out", "to_out"),
    Link("sub/deep", "in"),
    Link(filename:join(Dir, "sub/deep"), "abs_in"),
    Link("../top.txt", "sub/up.txt"),
    Link("../../out/secret.txt", "sub/up_out.txt"),
    Link(Dir ++ "/../out/secret.txt", "abs_up_out.txt"),
    Link("in/../beside.txt", "through_link.txt"),
    Link(filename:join(Out, "secret.txt"), "top.txt.gz"),
    Link("sub/deep/a.txt", "sibling_in.txt.gz"),
    Link("top.txt/", "file_as_dir.txt"),
    Link("sub/deep/", "in_slash"),
    Link(Dir, "self"),
    Link(Dir ++ "/", "self_slash"),
    Write(filename:join(list_to_binary(Dir), <<"l", 16#E8>>), ~"latin1"),
    Link(<<"l", 16#E8>>, "to_latin1.txt"),
    Policies = [follow, refuse, refuse_escapes],
    {ok, _} = roadrunner_listener:start_link(static_test_links, #{
        port => 0,
        routes => [
            {<<"/", (atom_to_binary(P))/binary, "/*path">>, roadrunner_static, #{
                dir => Dir, symlink_policy => P
            }}
         || P <- Policies
        ]
    }),
    Port = roadrunner_listener:port(static_test_links),
    Get = fun(Policy, Path) ->
        http_get_with(
            Port, <<"/", (atom_to_binary(Policy))/binary, "/", Path/binary>>, [
                {~"accept-encoding", ~"gzip"}
            ]
        )
    end,
    {Tmp, Get}.

cleanup_links({Tmp, _Get}) ->
    ok = roadrunner_listener:stop(static_test_links),
    ok = file:del_dir_r(Tmp).

%% =============================================================================
%% Content-Type lookup: the built-in table directly, then the `mime_types`
%% route opt on a dedicated listener.
%% =============================================================================

content_type_for_test_() ->
    [
        {"built-in types for common web assets", fun() ->
            ?assertEqual(~"font/woff2", content_type(~"/a/f.woff2")),
            ?assertEqual(~"font/woff", content_type(~"f.woff")),
            ?assertEqual(~"application/wasm", content_type(~"m.wasm")),
            ?assertEqual(~"text/javascript; charset=utf-8", content_type(~"app.mjs")),
            ?assertEqual(~"application/manifest+json", content_type(~"site.webmanifest")),
            ?assertEqual(~"image/avif", content_type(~"p.avif")),
            ?assertEqual(~"video/webm", content_type(~"v.webm"))
        end},
        {"extension is matched without regard to case", fun() ->
            ?assertEqual(~"image/png", content_type(~"logo.PNG")),
            ?assertEqual(~"font/woff2", content_type(~"f.WoFf2"))
        end},
        {"unknown or missing extension is application/octet-stream", fun() ->
            ?assertEqual(~"application/octet-stream", content_type(~"x.bin")),
            ?assertEqual(~"application/octet-stream", content_type(~"README"))
        end},
        {"a route's table is the only one looked up", fun() ->
            %% `init_route/1` merges the route's types into the built-in
            %% table, so the table handed in is complete.
            Table = #{~".glb" => ~"model/gltf-binary"},
            ?assertEqual(~"model/gltf-binary", roadrunner_static:content_type_for(~"s.GLB", Table)),
            ?assertEqual(
                ~"application/octet-stream", roadrunner_static:content_type_for(~"a.css", Table)
            )
        end}
    ].

content_type(FilePath) ->
    roadrunner_static:content_type_for(FilePath, builtin).

%% =============================================================================
%% init_route/1: the options are checked when the routes compile.
%% =============================================================================

init_route_test_() ->
    Bad = fun(Opts) ->
        try roadrunner_static:init_route(Opts) of
            State -> error({accepted, State})
        catch
            error:Reason -> Reason
        end
    end,
    [
        {"a dir as a binary or a string is accepted", fun() ->
            _ = roadrunner_static:init_route(#{dir => ~"/var/www"}),
            _ = roadrunner_static:init_route(#{dir => "/var/www"}),
            _ = roadrunner_static:init_route(#{dir => ~"relative/www"}),
            _ = roadrunner_static:init_route(#{file => "/var/www/index.html"}),
            ok
        end},
        {"every option is accepted together", fun() ->
            _ = roadrunner_static:init_route(#{
                dir => ~"/var/www",
                cache_control => ~"no-cache",
                symlink_policy => follow,
                cache_ttl_ms => infinity,
                cache_max_bytes => 0,
                cache_max_file_size => 1,
                mime_types => #{~".GLB" => ~"model/gltf-binary"}
            }),
            _ = roadrunner_static:init_route(#{
                dir => ~"/var/www", symlink_policy => refuse, cache_ttl_ms => 0, mime_types => #{}
            }),
            _ = roadrunner_static:init_route(#{
                file => ~"/var/www/a.txt", cache_ttl_ms => 1000, mime_types => #{}
            }),
            ok
        end},
        {"an unknown key is refused", fun() ->
            ?assertEqual({unknown_static_opt, root}, Bad(#{dir => ~"/x", root => ~"/y"}))
        end},
        {"both dir and file are refused", fun() ->
            ?assertEqual(
                {static_opt_conflict, dir, file}, Bad(#{dir => ~"/x", file => ~"/x/a.txt"})
            )
        end},
        {"neither dir nor file is refused", fun() ->
            ?assertEqual({missing_static_opt, dir_or_file}, Bad(#{})),
            ?assertEqual(
                {missing_static_opt, dir_or_file}, Bad(#{cache_control => ~"no-cache"})
            )
        end},
        {"a state that is not a map is refused", fun() ->
            ?assertEqual({invalid_static_opts, undefined}, Bad(undefined)),
            ?assertEqual({invalid_static_opts, [{dir, ~"/x"}]}, Bad([{dir, ~"/x"}]))
        end},
        {"a dir or file of the wrong shape is refused", fun() ->
            ?assertEqual({invalid_static_opt, dir, ~""}, Bad(#{dir => ~""})),
            ?assertEqual({invalid_static_opt, dir, ""}, Bad(#{dir => ""})),
            ?assertEqual({invalid_static_opt, dir, www}, Bad(#{dir => www})),
            ?assertEqual({invalid_static_opt, file, [~"a"]}, Bad(#{file => [~"a"]})),
            ?assertEqual(
                {invalid_static_opt, dir, {priv, "kernel", ~"x"}},
                Bad(#{dir => {priv, "kernel", ~"x"}})
            ),
            ?assertEqual(
                {invalid_static_opt, file, {priv, kernel, 42}},
                Bad(#{file => {priv, kernel, 42}})
            )
        end},
        {"a priv path for an unknown application is refused", fun() ->
            ?assertEqual(
                {static_app_not_found, dir, roadrunner_no_such_app},
                Bad(#{dir => {priv, roadrunner_no_such_app, ~"static"}})
            ),
            ?assertEqual(
                {static_app_not_found, file, roadrunner_no_such_app},
                Bad(#{file => {priv, roadrunner_no_such_app, "a.txt"}})
            )
        end},
        {"a symlink_policy on a file route is refused", fun() ->
            ?assertEqual(
                {static_opt_conflict, file, symlink_policy},
                Bad(#{file => ~"/x/a.txt", symlink_policy => follow})
            )
        end},
        {"a bad cache_control is refused", fun() ->
            ?assertEqual(
                {invalid_static_opt, cache_control, "no-cache"},
                Bad(#{dir => ~"/x", cache_control => "no-cache"})
            )
        end},
        {"a bad symlink_policy is refused", fun() ->
            ?assertEqual(
                {invalid_static_opt, symlink_policy, folow},
                Bad(#{dir => ~"/x", symlink_policy => folow})
            )
        end},
        {"a bad size for the files in memory is refused", fun() ->
            [
                ?assertEqual({invalid_static_opt, Key, Value}, Bad(#{dir => ~"/x", Key => Value}))
             || {Key, Value} <- [
                    {cache_max_bytes, -1},
                    {cache_max_bytes, infinity},
                    {cache_max_file_size, 0},
                    {cache_max_file_size, 1.0}
                ]
            ]
        end},
        {"a size for the cache is refused without cache_ttl_ms", fun() ->
            [
                ?assertEqual({missing_static_opt, cache_ttl_ms}, Bad(#{dir => ~"/x", Key => 1}))
             || Key <- [cache_max_bytes, cache_max_file_size]
            ],
            _ = roadrunner_static:init_route(#{
                dir => ~"/x", cache_ttl_ms => 0, cache_max_bytes => 1
            })
        end},
        {"a bad cache_ttl_ms is refused", fun() ->
            ?assertEqual(
                {invalid_static_opt, cache_ttl_ms, -1}, Bad(#{dir => ~"/x", cache_ttl_ms => -1})
            ),
            ?assertEqual(
                {invalid_static_opt, cache_ttl_ms, forever},
                Bad(#{dir => ~"/x", cache_ttl_ms => forever})
            )
        end},
        {"a bad mime_types is refused", fun() ->
            ?assertEqual(
                {invalid_static_opt, mime_types, [not_a_map]},
                Bad(#{dir => ~"/x", mime_types => [not_a_map]})
            ),
            ?assertEqual(
                {invalid_static_opt, mime_types, {~"glb", ~"model/gltf-binary"}},
                Bad(#{dir => ~"/x", mime_types => #{~"glb" => ~"model/gltf-binary"}})
            ),
            ?assertEqual(
                {invalid_static_opt, mime_types, {".glb", ~"model/gltf-binary"}},
                Bad(#{dir => ~"/x", mime_types => #{".glb" => ~"model/gltf-binary"}})
            ),
            ?assertEqual(
                {invalid_static_opt, mime_types, {~".glb", "model/gltf-binary"}},
                Bad(#{dir => ~"/x", mime_types => #{~".glb" => "model/gltf-binary"}})
            )
        end},
        {"mime_types keys that differ only in case are refused", fun() ->
            Types = #{~".glb" => ~"model/gltf-binary", ~".GLB" => ~"model/other"},
            ?assertEqual(
                {invalid_static_opt, mime_types, Types}, Bad(#{dir => ~"/x", mime_types => Types})
            )
        end}
    ].

mime_types_test_() ->
    {setup, fun mime_types_setup/0, fun mime_types_cleanup/1, fun({_Name, _Dir, Port}) ->
        [
            {"route type overrides a built-in on a 200", fun() ->
                Reply = http_get(Port, ~"/static/notes.txt"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_content_type(Reply, ~"text/plain; charset=iso-8859-1")
            end},
            {"route type adds a new extension, matched without regard to case", fun() ->
                Reply = http_get(Port, ~"/static/scene.GLB"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_content_type(Reply, ~"model/gltf-binary")
            end},
            {"route type rides a 206 range", fun() ->
                Reply = http_get_with(Port, ~"/static/scene.GLB", [{~"Range", ~"bytes=0-1"}]),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                assert_content_type(Reply, ~"model/gltf-binary")
            end},
            {"route type rides a precompressed sibling", fun() ->
                Reply = http_get_with(Port, ~"/static/notes.txt", [{~"Accept-Encoding", ~"gzip"}]),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: gzip", [caseless]),
                assert_content_type(Reply, ~"text/plain; charset=iso-8859-1")
            end},
            {"built-in types still apply to other extensions", fun() ->
                Reply = http_get(Port, ~"/static/font.woff2"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_content_type(Reply, ~"font/woff2")
            end}
        ]
    end}.

mime_types_setup() ->
    %% An uppercase key is lowercased when the routes compile.
    mime_types_listener(static_test_mime, #{
        ~".txt" => ~"text/plain; charset=iso-8859-1",
        ~".GLB" => ~"model/gltf-binary"
    }).

mime_types_listener(Name, MimeTypes) ->
    Dir = filename:join(
        "/tmp", "rr_mime_types_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "notes.txt"), ~"plain notes"),
    ok = file:write_file(filename:join(Dir, "notes.txt.gz"), zlib:gzip(~"plain notes")),
    ok = file:write_file(filename:join(Dir, "scene.GLB"), ~"glTF-bytes"),
    ok = file:write_file(filename:join(Dir, "font.woff2"), ~"wOF2-bytes"),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => [
            {~"/static/*path", roadrunner_static, #{dir => Dir, mime_types => MimeTypes}}
        ]
    }),
    {Name, Dir, roadrunner_listener:port(Name)}.

mime_types_cleanup({Name, Dir, _Port}) ->
    ok = roadrunner_listener:stop(Name),
    _ = file:del_dir_r(Dir),
    ok.

%% =============================================================================
%% Cache-Control route opt — the configured value rides every cacheable
%% response (200 full file, 200 precompressed sibling, 206 range, 304) and
%% never the 404 / 416. A dedicated listener carries the opt; the default
%% setup (opt unset) guards the no-header regression.
%% =============================================================================

-define(CACHE_CONTROL_VALUE, ~"public, max-age=31536000, immutable").

cache_control_test_() ->
    {setup, fun cache_control_setup/0, fun cache_control_cleanup/1, fun({_Name, _Dir, Port}) ->
        [
            {"200 full file carries the configured Cache-Control verbatim", fun() ->
                Reply = http_get(Port, ~"/static/asset.css"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_cache_control(Reply, ?CACHE_CONTROL_VALUE)
            end},
            {"200 gzip sibling carries Cache-Control", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/asset.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: gzip", [caseless]),
                assert_cache_control(Reply, ?CACHE_CONTROL_VALUE)
            end},
            {"200 br sibling carries Cache-Control", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/asset.css", [{~"Accept-Encoding", ~"br"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"content-encoding: br", [caseless]),
                assert_cache_control(Reply, ?CACHE_CONTROL_VALUE)
            end},
            {"206 range carries Cache-Control", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/asset.css", [{~"Range", ~"bytes=0-3"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                assert_cache_control(Reply, ?CACHE_CONTROL_VALUE)
            end},
            {"304 Not Modified carries Cache-Control", fun() ->
                Reply1 = http_get(Port, ~"/static/asset.css"),
                {match, [_, ETag]} = re:run(
                    Reply1, ~"etag: (\"[^\"]+\")", [caseless, {capture, all, binary}]
                ),
                Reply2 = http_get_with(
                    Port, ~"/static/asset.css", [{~"If-None-Match", ETag}]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2),
                assert_cache_control(Reply2, ?CACHE_CONTROL_VALUE)
            end},
            {"416 unsatisfiable range never carries Cache-Control", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/asset.css", [{~"Range", ~"bytes=999-1000"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end},
            {"404 missing file never carries Cache-Control", fun() ->
                Reply = http_get(Port, ~"/static/nope.css"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end}
        ]
    end}.

cache_control_unset_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({_Dir, Port}) ->
        [
            {"unset: 200 full file has no Cache-Control header", fun() ->
                Reply = http_get(Port, ~"/static/hello.html"),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end},
            {"unset: 200 gzip sibling has no Cache-Control header", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/compressible.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end},
            {"unset: 206 range has no Cache-Control header", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=0-3"}]
                ),
                ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end},
            {"unset: 304 has no Cache-Control header", fun() ->
                Reply1 = http_get(Port, ~"/static/hello.html"),
                {match, [_, ETag]} = re:run(
                    Reply1, ~"etag: (\"[^\"]+\")", [caseless, {capture, all, binary}]
                ),
                Reply2 = http_get_with(
                    Port, ~"/static/hello.html", [{~"If-None-Match", ETag}]
                ),
                ?assertMatch(<<"HTTP/1.1 304 ", _/binary>>, Reply2),
                assert_no_cache_control(Reply2)
            end},
            {"unset: 416 has no Cache-Control header", fun() ->
                Reply = http_get_with(
                    Port, ~"/static/hello.html", [{~"Range", ~"bytes=100-200"}]
                ),
                ?assertMatch(<<"HTTP/1.1 416 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end},
            {"unset: 404 has no Cache-Control header", fun() ->
                Reply = http_get(Port, ~"/static/missing.txt"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply),
                assert_no_cache_control(Reply)
            end}
        ]
    end}.

cache_control_setup() ->
    Name = static_test_cache_control,
    Dir = filename:join(
        "/tmp", "rr_cache_control_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Css = ~"body { color: red; }",
    ok = file:write_file(filename:join(Dir, "asset.css"), Css),
    %% Both siblings present so the gzip and brotli 200 paths are reachable.
    ok = file:write_file(filename:join(Dir, "asset.css.gz"), zlib:gzip(Css)),
    ok = file:write_file(filename:join(Dir, "asset.css.br"), ~"brotli-bytes-asset"),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => [
            {~"/static/*path", roadrunner_static, #{
                dir => Dir, cache_control => ?CACHE_CONTROL_VALUE
            }}
        ]
    }),
    {Name, Dir, roadrunner_listener:port(Name)}.

cache_control_cleanup({Name, Dir, _Port}) ->
    ok = roadrunner_listener:stop(Name),
    _ = file:del_dir_r(Dir),
    ok.

%% =============================================================================
%% Metadata cache — direct cache helpers plus end-to-end coverage of the
%% `cache_ttl_ms` route opt.
%% =============================================================================

cache_helpers_test_() ->
    {setup, fun cache_helpers_setup/0, fun cache_helpers_cleanup/1, fun({Dir}) ->
        [
            {"cache_get returns miss when no entry exists", fun() ->
                FilePath = filename:join(Dir, "no_cache_yet.txt"),
                ?assertEqual(miss, roadrunner_static_cache:lookup(FilePath))
            end},
            {"cache_put then cache_get within TTL returns the entry", fun() ->
                FilePath = filename:join(Dir, "fresh.txt"),
                Gen = roadrunner_static_cache:store(
                    FilePath, 100, 1700000000, ~"etag-fresh", ~"lm-fresh", #{}, 60000
                ),
                ?assertEqual(
                    {ok, 100, 1700000000, ~"etag-fresh", ~"lm-fresh", #{}, Gen},
                    roadrunner_static_cache:lookup(FilePath)
                )
            end},
            {"cache_get tells of an entry whose TTL is over until it is dropped", fun() ->
                FilePath = filename:join(Dir, "expiring.txt"),
                _ = roadrunner_static_cache:store(FilePath, 50, 1700000000, ~"e", ~"lm", #{}, 1),
                timer:sleep(20),
                ?assertEqual(expired, roadrunner_static_cache:lookup(FilePath)),
                ok = roadrunner_static_cache:forget_expired(FilePath),
                ?assertEqual(miss, roadrunner_static_cache:lookup(FilePath)),
                %% One looked up again since is kept.
                _ = roadrunner_static_cache:store(
                    FilePath, 50, 1700000000, ~"e", ~"lm", #{}, 60000
                ),
                ok = roadrunner_static_cache:forget_expired(FilePath),
                ?assertMatch({ok, 50, _, _, _, _, _}, roadrunner_static_cache:lookup(FilePath))
            end},
            {"cache_ttl_ms => infinity entries never expire", fun() ->
                %% No `monotonic_time + infinity` arithmetic; sleeping
                %% past any finite TTL must still return the entry. The
                %% siblings map carries both encodings' sizes.
                FilePath = filename:join(Dir, "forever.txt"),
                Gen = roadrunner_static_cache:store(
                    FilePath, 42, 1700000000, ~"etag-fvr", ~"lm-fvr", #{br => 9, gz => 17}, infinity
                ),
                ?assertEqual(
                    {ok, 42, 1700000000, ~"etag-fvr", ~"lm-fvr", #{br => 9, gz => 17}, Gen},
                    roadrunner_static_cache:lookup(FilePath)
                ),
                timer:sleep(10),
                ?assertEqual(
                    {ok, 42, 1700000000, ~"etag-fvr", ~"lm-fvr", #{br => 9, gz => 17}, Gen},
                    roadrunner_static_cache:lookup(FilePath)
                )
            end},
            {"cache_clear/0 drops every cached entry", fun() ->
                F1 = filename:join(Dir, "clear_a.txt"),
                F2 = filename:join(Dir, "clear_b.txt"),
                _ = roadrunner_static_cache:store(
                    F1, 10, 1700000000, ~"e1", ~"lm1", #{}, infinity
                ),
                _ = roadrunner_static_cache:store(F2, 20, 1700000000, ~"e2", ~"lm2", #{}, 60000),
                ok = roadrunner_static:cache_clear(),
                ?assertEqual(miss, roadrunner_static_cache:lookup(F1)),
                ?assertEqual(miss, roadrunner_static_cache:lookup(F2))
            end}
        ]
    end}.

cache_populated_after_request_test_() ->
    {setup, fun cache_enabled_setup/0, fun cache_enabled_cleanup/1, fun(
        {_Name, Dir, Port}
    ) ->
        [
            {"first request populates the metadata cache when ttl > 0", fun() ->
                %% The handler builds FilePath from `Dir` + binary segments
                %% so the resulting cache key is a binary; match that here.
                FilePath = filename:join([Dir, ~"cached.txt"]),
                ok = roadrunner_static:cache_clear(),
                ?assertEqual(miss, roadrunner_static_cache:lookup(route_key(Dir, FilePath))),
                _Reply = http_get(Port, ~"/static/cached.txt"),
                ?assertMatch(
                    {ok, _Size, _Mtime, _ETag, _LastMod, _Siblings, _Gen},
                    roadrunner_static_cache:lookup(route_key(Dir, FilePath))
                )
            end},
            {"second request hits the cache and serves the same body", fun() ->
                %% Drive `serve_file` through its cache-hit branch by
                %% issuing a follow-up GET after the first populated the
                %% cache. Body must match.
                Reply1 = http_get(Port, ~"/static/cached.txt"),
                Reply2 = http_get(Port, ~"/static/cached.txt"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
                [_, Body1] = binary:split(Reply1, ~"\r\n\r\n"),
                [_, Body2] = binary:split(Reply2, ~"\r\n\r\n"),
                ?assertEqual(Body1, Body2),
                ?assertEqual(~"cached", Body1)
            end},
            {"cache hit serves the gzip sibling from the cached result", fun() ->
                %% Two gzip requests to a cached, .gz-backed file: the cold
                %% one caches the gzip-sibling result, the hit serves from it
                %% (no per-request `.gz` stat). Both carry gzip encoding.
                R1 = http_get_with(
                    Port, ~"/static/gz_cached.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                R2 = http_get_with(
                    Port, ~"/static/gz_cached.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                {match, _} = re:run(R1, ~"content-encoding: gzip", [caseless]),
                {match, _} = re:run(R2, ~"content-encoding: gzip", [caseless])
            end},
            {"cache hit serves the br sibling from the cached map", fun() ->
                R1 = http_get_with(
                    Port, ~"/static/br_cached.css", [{~"Accept-Encoding", ~"br"}]
                ),
                R2 = http_get_with(
                    Port, ~"/static/br_cached.css", [{~"Accept-Encoding", ~"br"}]
                ),
                {match, _} = re:run(R1, ~"content-encoding: br", [caseless]),
                {match, _} = re:run(R2, ~"content-encoding: br", [caseless]),
                [_, Body] = binary:split(R2, ~"\r\n\r\n"),
                ?assertEqual(~"brotli-cached-bytes", Body)
            end},
            {"cache hit prefers br over gz from the cached map", fun() ->
                R1 = http_get_with(
                    Port, ~"/static/dual_cached.css", [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                R2 = http_get_with(
                    Port, ~"/static/dual_cached.css", [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                {match, _} = re:run(R1, ~"content-encoding: br", [caseless]),
                {match, _} = re:run(R2, ~"content-encoding: br", [caseless]),
                [_, Body] = binary:split(R2, ~"\r\n\r\n"),
                ?assertEqual(~"brotli-dual-bytes", Body)
            end},
            {"cached br-absent falls back to gz from the map", fun() ->
                %% gz_cached.css has only a `.gz`; a client accepting both
                %% gets gzip from the cached map (no per-request stat).
                R1 = http_get_with(
                    Port, ~"/static/gz_cached.css", [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                R2 = http_get_with(
                    Port, ~"/static/gz_cached.css", [{~"Accept-Encoding", ~"br, gzip"}]
                ),
                {match, _} = re:run(R1, ~"content-encoding: gzip", [caseless]),
                {match, _} = re:run(R2, ~"content-encoding: gzip", [caseless])
            end},
            {"cached gz-absent with gzip-only serves raw", fun() ->
                %% br_cached.css has only a `.br`; a gzip-only client gets
                %% the raw file from the cached map.
                R1 = http_get_with(
                    Port, ~"/static/br_cached.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                R2 = http_get_with(
                    Port, ~"/static/br_cached.css", [{~"Accept-Encoding", ~"gzip"}]
                ),
                nomatch = re:run(R1, ~"content-encoding:", [caseless]),
                nomatch = re:run(R2, ~"content-encoding:", [caseless]),
                [_, Body] = binary:split(R2, ~"\r\n\r\n"),
                ?assertEqual(~"a{}", Body)
            end}
        ]
    end}.

cache_default_off_test_() ->
    {setup,
        fun() ->
            ok = start_static_cache(),
            setup()
        end,
        fun(X) ->
            cleanup(X),
            ok = stop_static_cache()
        end,
        fun({Dir, Port}) ->
            {"default cache_ttl_ms is 0; nothing is cached", fun() ->
                FilePath = filename:join([Dir, ~"hello.html"]),
                ok = roadrunner_static:cache_clear(),
                _Reply = http_get(Port, ~"/static/hello.html"),
                ?assertEqual(miss, roadrunner_static_cache:lookup(route_key(Dir, FilePath)))
            end}
        end}.

%% Cover the static-cache owner's gen_server callbacks (init is covered by
%% the start in the cache setups; the call/cast clauses are not otherwise
%% exercised). The sync call after the cast guarantees the cast was
%% processed (so handle_cast actually ran) before the assertion.
static_cache_owner_test_() ->
    {setup, fun() -> ok = start_static_cache() end, fun(_) -> ok = stop_static_cache() end, [
        {"handle_call replies ok", fun() ->
            ?assertEqual(ok, gen_server:call(roadrunner_static_cache, ping))
        end},
        {"another message is dropped", fun() ->
            _ = (roadrunner_static_cache ! another),
            ?assertEqual(ok, gen_server:call(roadrunner_static_cache, sync))
        end},
        {"handle_cast is accepted", fun() ->
            ok = gen_server:cast(roadrunner_static_cache, noop),
            ?assertEqual(ok, gen_server:call(roadrunner_static_cache, sync))
        end}
    ]}.

cache_helpers_setup() ->
    ok = start_static_cache(),
    Dir = filename:join(
        "/tmp", "rr_cache_helpers_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {Dir}.

cache_helpers_cleanup({Dir}) ->
    ok = roadrunner_static:cache_clear(),
    ok = stop_static_cache(),
    _ = file:del_dir_r(Dir),
    ok.

%% The cache key of a file a default `dir` route on `Dir` serves.
route_key(Dir, FilePath) ->
    {FilePath, list_to_binary([Dir, $/]), refuse_escapes}.

%% The static-meta cache lives in a node-global ETS table owned by
%% `roadrunner_static_cache`. eunit bypasses the app supervisor, so the
%% tests that drive the cache start the owner themselves.
start_static_cache() ->
    case roadrunner_static_cache:start_link() of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end.

stop_static_cache() ->
    case whereis(roadrunner_static_cache) of
        undefined -> ok;
        Pid -> ok = gen_server:stop(Pid)
    end.

cache_enabled_setup() ->
    ok = start_static_cache(),
    Name = static_test_cache_on,
    Dir = filename:join(
        "/tmp", "rr_cache_on_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "cached.txt"), ~"cached"),
    ok = file:write_file(filename:join(Dir, "gz_cached.css"), ~"body{}"),
    ok = file:write_file(filename:join(Dir, "gz_cached.css.gz"), zlib:gzip(~"body{}")),
    %% Brotli-only and both-siblings fixtures for the cached negotiation.
    ok = file:write_file(filename:join(Dir, "br_cached.css"), ~"a{}"),
    ok = file:write_file(filename:join(Dir, "br_cached.css.br"), ~"brotli-cached-bytes"),
    ok = file:write_file(filename:join(Dir, "dual_cached.css"), ~"b{}"),
    ok = file:write_file(filename:join(Dir, "dual_cached.css.br"), ~"brotli-dual-bytes"),
    ok = file:write_file(filename:join(Dir, "dual_cached.css.gz"), zlib:gzip(~"b{}")),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => [
            {~"/static/*path", roadrunner_static, #{
                dir => Dir, cache_ttl_ms => 60000
            }}
        ]
    }),
    {Name, Dir, roadrunner_listener:port(Name)}.

cache_enabled_cleanup({Name, Dir, _Port}) ->
    ok = roadrunner_listener:stop(Name),
    ok = stop_static_cache(),
    _ = file:del_dir_r(Dir),
    ok.

%% =============================================================================
%% Sendfile responses are now keep-alive eligible (same wire framing as
%% buffered 3-tuple responses: Content-Length + bounded body).
%% =============================================================================

sendfile_response_supports_keep_alive_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({_Dir, Port}) ->
        {"two sendfile responses succeed on a single TCP conn", fun() ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
            ),
            %% No `Connection: close`: rely on HTTP/1.1's keep-alive
            %% default and the new sendfile keep-alive support.
            Req = ~"GET /static/hello.html HTTP/1.1\r\nHost: x\r\n\r\n",
            ok = gen_tcp:send(Sock, Req),
            {Reply1, Rest1} = recv_response_with_body(Sock, <<>>, 14),
            ok = gen_tcp:send(Sock, Req),
            {Reply2, _Rest2} = recv_response_with_body(Sock, Rest1, 14),
            ok = gen_tcp:close(Sock),
            ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
            ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
            ?assertNotEqual(nomatch, binary:match(Reply1, ~"<h1>Hello</h1>")),
            ?assertNotEqual(nomatch, binary:match(Reply2, ~"<h1>Hello</h1>"))
        end}
    end}.

sendfile_range_response_supports_keep_alive_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({_Dir, Port}) ->
        {"two 206 range responses succeed on a single TCP conn", fun() ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
            ),
            %% `bytes=0-3` against `hello.html` (14 bytes) returns
            %% 206 with the first 4 bytes `<h1>` as body. The 206 path
            %% emits a sendfile response with a partial Length; the
            %% conn must keep-alive after it just like a full 200.
            Req = ~"GET /static/hello.html HTTP/1.1\r\nHost: x\r\nRange: bytes=0-3\r\n\r\n",
            ok = gen_tcp:send(Sock, Req),
            {Reply1, Rest1} = recv_response_with_body(Sock, <<>>, 4),
            ok = gen_tcp:send(Sock, Req),
            {Reply2, _Rest2} = recv_response_with_body(Sock, Rest1, 4),
            ok = gen_tcp:close(Sock),
            ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply1),
            ?assertMatch(<<"HTTP/1.1 206 ", _/binary>>, Reply2),
            ?assertNotEqual(nomatch, binary:match(Reply1, ~"<h1>")),
            ?assertNotEqual(nomatch, binary:match(Reply2, ~"<h1>"))
        end}
    end}.

pipelined_sendfile_responses_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({_Dir, Port}) ->
        {"two pipelined sendfile GETs return ordered responses", fun() ->
            %% Pipelining: send two complete requests in a single
            %% `gen_tcp:send` before reading either response. The conn
            %% loop must process both, emit two responses in order, and
            %% keep the conn alive between them. Exercises the
            %% `pipelined_leftover` carry-forward in `buffered_finish`
            %% when sendfile takes that path.
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
            ),
            Req = ~"GET /static/hello.html HTTP/1.1\r\nHost: x\r\n\r\n",
            ok = gen_tcp:send(Sock, <<Req/binary, Req/binary>>),
            {Reply1, Rest1} = recv_response_with_body(Sock, <<>>, 14),
            {Reply2, _Rest2} = recv_response_with_body(Sock, Rest1, 14),
            ok = gen_tcp:close(Sock),
            ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
            ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
            ?assertNotEqual(nomatch, binary:match(Reply1, ~"<h1>Hello</h1>")),
            ?assertNotEqual(nomatch, binary:match(Reply2, ~"<h1>Hello</h1>"))
        end}
    end}.

%% Read one response (headers + `BodyLen` body bytes) starting from any
%% bytes already in `Buf`, returning `{Response, Rest}` where `Rest` is
%% the unconsumed remainder. Pipelined callers feed `Rest` into the next
%% read: a single `gen_tcp:recv` often returns both pipelined responses
%% at once, and without carrying the remainder forward the second
%% response's bytes get dropped and the next recv then blocks.
recv_response_with_body(Sock, Buf, BodyLen) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [Head, Body] when byte_size(Body) >= BodyLen ->
            <<Resp:(byte_size(Head) + 4 + BodyLen)/binary, Rest/binary>> = Buf,
            {Resp, Rest};
        _ ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            recv_response_with_body(Sock, <<Buf/binary, Data/binary>>, BodyLen)
    end.

setup_with_policy(Name, Policy) ->
    Dir = filename:join(
        "/tmp",
        "roadrunner_static_pol_" ++ atom_to_list(Policy) ++ "_" ++
            integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "notes.txt"), ~"plain"),
    _ = file:make_symlink("notes.txt", filename:join(Dir, "notes_link.txt")),
    OutsideDir = filename:join(
        "/tmp", "roadrunner_outside_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(OutsideDir, "x")),
    ok = file:write_file(filename:join(OutsideDir, "escape.txt"), ~"escaped content"),
    _ = file:make_symlink(
        filename:join(OutsideDir, "escape.txt"),
        filename:join(Dir, "escape_link.txt")
    ),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => [
            {~"/static/*path", roadrunner_static, #{
                dir => Dir, symlink_policy => Policy
            }}
        ]
    }),
    {Name, Dir, roadrunner_listener:port(Name)}.

%% --- helpers ---

setup() ->
    Dir = filename:join(
        "/tmp", "roadrunner_static_test_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "hello.html"), <<"<h1>Hello</h1>">>),
    ok = file:write_file(filename:join(Dir, "main.css"), <<"body { color: red; }">>),
    ok = file:write_file(filename:join(Dir, "blob.bin"), <<1, 2, 3, 4>>),
    %% Gzip-sibling fixtures: a CSS file alongside its pre-compressed
    %% sibling. The .gz body intentionally differs from a fresh
    %% `zlib:gzip/1` of the original (different mtime/level) so tests
    %% that read the served bytes verify which file was opened.
    GzOriginal = <<"body { background: white; padding: 1em; }">>,
    ok = file:write_file(filename:join(Dir, "compressible.css"), GzOriginal),
    ok = file:write_file(filename:join(Dir, "compressible.css.gz"), zlib:gzip(GzOriginal)),
    %% Brotli-sibling fixtures. We serve a `.br` sibling verbatim with no
    %% codec dependency, so its bytes are an opaque marker — distinct from
    %% the original so tests can verify which file was opened.
    ok = file:write_file(filename:join(Dir, "bronly.css"), ~"h1 { color: blue; }"),
    ok = file:write_file(filename:join(Dir, "bronly.css.br"), ~"brotli-bytes-bronly"),
    %% Both siblings present — brotli must win when the client accepts both.
    ok = file:write_file(filename:join(Dir, "both.css"), ~"p { margin: 0; }"),
    ok = file:write_file(filename:join(Dir, "both.css.br"), ~"brotli-bytes-both"),
    ok = file:write_file(filename:join(Dir, "both.css.gz"), zlib:gzip(~"p { margin: 0; }")),
    ok = file:write_file(filename:join(Dir, "empty.txt"), <<>>),
    ok = file:write_file(filename:join(Dir, "notes.txt"), ~"hello via link"),
    %% Safe in-docroot symlink (relative target, no `..`).
    _ = file:make_symlink("notes.txt", filename:join(Dir, "notes_link.txt")),
    %% Hostile symlinks — the default policy must refuse both.
    OutsideDir = filename:join(
        "/tmp", "roadrunner_outside_" ++ integer_to_list(rand:uniform(1000000))
    ),
    ok = filelib:ensure_dir(filename:join(OutsideDir, "x")),
    ok = file:write_file(filename:join(OutsideDir, "escape.txt"), ~"escaped"),
    _ = file:make_symlink(
        filename:join(OutsideDir, "escape.txt"),
        filename:join(Dir, "escape_link.txt")
    ),
    _ = file:make_symlink(~"../etc/passwd", filename:join(Dir, "dotdot_link.txt")),
    %% Absolute symlink that DOES land inside the docroot — the
    %% pathtype/2 absolute branch must accept this. (The other
    %% absolute test only covers rejection.)
    _ = file:make_symlink(
        filename:join(Dir, "notes.txt"),
        filename:join(Dir, "inside_abs_link.txt")
    ),
    %% Sibling-prefix attack: a directory whose name shares a prefix
    %% with `Dir`. Without the trailing `/` in the prefix check,
    %% `string:prefix("<Dir>_evil/leak.txt", "<Dir>")` would match
    %% and let the symlink through. With the `/`, it must be refused.
    SiblingDir = Dir ++ "_evil",
    ok = filelib:ensure_dir(filename:join(SiblingDir, "x")),
    ok = file:write_file(filename:join(SiblingDir, "leak.txt"), ~"sibling leak"),
    _ = file:make_symlink(
        filename:join(SiblingDir, "leak.txt"),
        filename:join(Dir, "sibling_attack.txt")
    ),
    %% Relative `..` symlink to a file that exists outside the docroot: the
    %% `dotdot_link.txt` target above does not exist, so it would 404 even
    %% if the `..` check let it through.
    _ = file:make_symlink(
        "../" ++ filename:basename(SiblingDir) ++ "/leak.txt",
        filename:join(Dir, "dotdot_real_link.txt")
    ),
    %% A chain whose first hop stays in the docroot and whose second
    %% leaves it, and one whose every hop stays inside.
    _ = file:make_symlink(
        "../" ++ filename:basename(SiblingDir) ++ "/leak.txt",
        filename:join(Dir, "chain_hop.txt")
    ),
    _ = file:make_symlink("chain_hop.txt", filename:join(Dir, "chain_link.txt")),
    _ = file:make_symlink("chain_safe_hop.txt", filename:join(Dir, "chain_safe_link.txt")),
    _ = file:make_symlink("loop_b.txt", filename:join(Dir, "loop_a.txt")),
    _ = file:make_symlink("loop_a.txt", filename:join(Dir, "loop_b.txt")),
    _ = file:make_symlink("notes.txt", filename:join(Dir, "chain_safe_hop.txt")),
    %% Empty subdirectory — `filename:join` can resolve a path to it,
    %% but `file:read_file_info` reports `type = directory` so the
    %% handler returns 404 instead of trying to send it.
    ok = filelib:ensure_dir(filename:join([Dir, "subdir", "x"])),
    %% In-docroot symlink whose target is a directory — passes the
    %% symlink-escape gate but fails the regular-file check.
    _ = file:make_symlink("subdir", filename:join(Dir, "subdir_link")),
    {ok, _} = roadrunner_listener:start_link(static_test, #{
        port => 0,
        routes => [{~"/static/*path", roadrunner_static, #{dir => Dir}}]
    }),
    {Dir, roadrunner_listener:port(static_test)}.

cleanup({Dir, _}) ->
    ok = roadrunner_listener:stop(static_test),
    _ = file:del_dir_r(Dir),
    ok.

http_get(Port, Path) ->
    http_get_with(Port, Path, []).

http_get_with(Port, Path, ExtraHeaders) ->
    http_request(Port, ~"GET", Path, ExtraHeaders).

http_request(Port, Method, Path, ExtraHeaders) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
    ),
    Headers = [
        [Name, ~": ", Value, ~"\r\n"]
     || {Name, Value} <- ExtraHeaders
    ],
    Req = iolist_to_binary([
        Method,
        ~" ",
        Path,
        ~" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n",
        Headers,
        ~"\r\n"
    ]),
    ok = gen_tcp:send(Sock, Req),
    Reply = recv_until_closed(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    Reply.

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

assert_cache_control(Reply, Value) ->
    {match, [_, Got]} = re:run(
        Reply, ~"cache-control: ([^\r\n]+)", [caseless, {capture, all, binary}]
    ),
    ?assertEqual(Value, Got).

assert_content_type(Reply, Value) ->
    {match, [_, Got]} = re:run(
        Reply, ~"content-type: ([^\r\n]+)", [caseless, {capture, all, binary}]
    ),
    ?assertEqual(Value, Got).

assert_no_cache_control(Reply) ->
    ?assertEqual(nomatch, re:run(Reply, ~"cache-control:", [caseless])).
