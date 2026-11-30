-module(roadrunner_h2_test_handler).
-moduledoc """
Test fixture for `roadrunner_conn_loop_http2_tests` — dispatches
based on `:path` so a single h2 listener can drive every response
shape.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-export([handle_info/3]).

-spec handle(roadrunner_req:request()) ->
    {roadrunner_handler:response(), roadrunner_req:request()}.
handle(#{target := ~"/empty"} = Req) ->
    {{200, [], ~""}, Req};
handle(#{target := ~"/untimed-report"} = Req) ->
    %% Give the body reads no deadline, read, and tell the registered test
    %% process how the read ended.
    Result =
        case roadrunner_req:read_body(roadrunner_req:set_body_timeout(infinity, Req)) of
            {ok, Body, _} -> {ok, iolist_size(Body)};
            {error, _} = E -> E
        end,
    roadrunner_h2_untimed_test ! {read_result, Result},
    {{200, [], ~"ok"}, Req};
handle(#{target := ~"/block"} = Req) ->
    %% Park the worker before responding so the stream stays
    %% half-closed-remote while a test sends a protocol-violating DATA
    %% frame on it. Unregister first in case a prior failed test leaked
    %% the name (see the `/loop` clause); the test releases or kills the
    %% worker in teardown.
    try
        unregister(roadrunner_h2_block_test)
    catch
        _:_ -> ok
    end,
    true = register(roadrunner_h2_block_test, self()),
    receive
        release -> {{200, [], ~"ok"}, Req}
    end;
handle(#{target := ~"/stream"} = Req) ->
    {
        {stream, 200, [{~"content-type", ~"text/plain"}], fun(Send) ->
            Send(~"hello ", nofin),
            Send(~"world", fin)
        end},
        Req
    };
handle(#{target := ~"/stream/multiframe"} = Req) ->
    %% A single chunk larger than ?MAX_FRAME_SIZE (16384) but within the
    %% default 65535 send window, with `nofin`: `send_data_chunks/8`
    %% ships it in full as multiple DATA frames in one send, none
    %% carrying END_STREAM (the multi-frame, window-covers-the-send
    %% branch). A small final chunk then closes the stream.
    {
        {stream, 200, [], fun(Send) ->
            Send(binary:copy(~"x", 20000), nofin),
            Send(~"end", fin)
        end},
        Req
    };
handle(#{target := ~"/stream/fin-then-park"} = Req) ->
    %% Finish the response on the wire, then keep the worker alive: by the
    %% time `Send(_, fin)` returns, the conn loop has written END_STREAM,
    %% but no `DOWN` exists yet. Lets a test prove the concurrency slot
    %% frees on END_STREAM, not on the worker's exit. Unregister first in
    %% case a prior failed test leaked the name (see the `/loop` clause).
    try
        unregister(roadrunner_h2_fin_park_test)
    catch
        _:_ -> ok
    end,
    {
        {stream, 200, [], fun(Send) ->
            Send(~"done", fin),
            true = register(roadrunner_h2_fin_park_test, self()),
            receive
                stop -> ok
            end
        end},
        Req
    };
handle(#{target := ~"/stream/empty"} = Req) ->
    {{stream, 200, [], fun(_Send) -> ok end}, Req};
handle(#{target := ~"/stream/empty-fin"} = Req) ->
    {{stream, 200, [], fun(Send) -> Send(~"", fin) end}, Req};
handle(#{target := ~"/stream/trailers"} = Req) ->
    {
        {stream, 200, [{~"trailer", ~"x-checksum"}], fun(Send) ->
            Send(~"hi", {fin, [{~"x-checksum", ~"deadbeef"}]})
        end},
        Req
    };
handle(#{target := ~"/stream/strip"} = Req) ->
    %% Connection-specific fields in BOTH the streaming HEADERS and the
    %% trailers. RFC 9113 §8.2.2 forbids generating them over h2, so the
    %% server strips both; the legit `x-checksum` trailer rides through.
    {
        {stream, 200, [{~"connection", ~"close"}, {~"trailer", ~"x-checksum"}], fun(Send) ->
            Send(~"hi", {fin, [{~"connection", ~"close"}, {~"x-checksum", ~"deadbeef"}]})
        end},
        Req
    };
handle(#{target := ~"/stream/trailers-only"} = Req) ->
    {
        {stream, 200, [{~"trailer", ~"x-checksum"}], fun(Send) ->
            Send(~"", {fin, [{~"x-checksum", ~"none"}]})
        end},
        Req
    };
handle(#{target := ~"/stream/many"} = Req) ->
    {
        {stream, 200, [], fun(Send) ->
            Send(~"a", nofin),
            Send(~"", nofin),
            Send(~"b", nofin),
            Send(~"c", fin)
        end},
        Req
    };
handle(#{target := ~"/stream/slow"} = Req) ->
    %% Pauses between emissions so a test can race a peer RST in.
    %% The Send call after the sleep should return via
    %% `{h2_stream_reset, _, _}` (worker's `sync/2` exit branch).
    {
        {stream, 200, [], fun(Send) ->
            Send(~"a", nofin),
            timer:sleep(200),
            Send(~"b", fin)
        end},
        Req
    };
handle(#{target := ~"/stream/large"} = Req) ->
    %% 100 KiB across two emissions — triggers flow-control
    %% blocking when send window is artificially shrunk.
    {
        {stream, 200, [], fun(Send) ->
            Send(binary:copy(<<"x">>, 60_000), nofin),
            Send(binary:copy(<<"x">>, 40_000), fin)
        end},
        Req
    };
handle(#{target := ~"/loop"} = Req) ->
    %% Register the worker so the test can address it from outside.
    %% Unregister first in case a prior test's worker leaked the name
    %% (eunit `_test/0` crashes skip the test's cleanup; the conn is
    %% spawned not spawn_linked, so it can outlive a failed test).
    try
        unregister(roadrunner_h2_loop_test)
    catch
        _:_ -> ok
    end,
    true = register(roadrunner_h2_loop_test, self()),
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], 0}, Req};
handle(#{target := ~"/sendfile"} = Req) ->
    %% Empty-length: file is opened but never read. Exercises the
    %% sendfile_loop/3 base case (`Send(<<>>, fin)`).
    {{sendfile, 200, [], {"/dev/null", 0, 0}}, Req};
handle(#{target := ~"/sendfile/small"} = Req) ->
    %% 100-byte body, single DATA frame with END_STREAM.
    {{sendfile, 200, [], {"/tmp/rr_h2_sf_small.bin", 0, 100}}, Req};
handle(#{target := ~"/sendfile/multi"} = Req) ->
    %% 40000-byte body, splits into 3 DATA frames (16384 + 16384 + 7232).
    {{sendfile, 200, [], {"/tmp/rr_h2_sf_multi.bin", 0, 40000}}, Req};
handle(#{target := ~"/sendfile/window"} = Req) ->
    %% Offset + Length: serve bytes [200, 700) from a 1000-byte file.
    {{sendfile, 200, [], {"/tmp/rr_h2_sf_window.bin", 200, 500}}, Req};
handle(#{target := ~"/sendfile/missing"} = Req) ->
    %% File-open failure: worker crashes, conn RST_STREAMs.
    {{sendfile, 200, [], {"/tmp/rr_h2_sf_does_not_exist.bin", 0, 100}}, Req};
handle(#{target := ~"/sendfile/large"} = Req) ->
    %% 100 KB body via sendfile — exceeds the default 65535-byte
    %% conn-level window, so the server stalls and resumes after
    %% WINDOW_UPDATE. Used by the flow-control SUITE to verify
    %% sendfile-over-h2 reuses the streaming backpressure path.
    {{sendfile, 200, [], {"/tmp/rr_h2_sf_large.bin", 0, 100_000}}, Req};
handle(#{target := ~"/websocket"} = Req) ->
    {{websocket, some_module, state}, Req};
handle(#{target := ~"/websocket-headers"} = Req) ->
    {{websocket, some_module, state, #{headers => [{~"set-cookie", ~"a=b"}]}}, Req};
handle(#{target := ~"/interim-stream"} = Req) ->
    %% The same misuse in the stream shape: still answered with 500.
    {{stream, 103, [], fun(Send) -> Send(~"never sent", fin) end}, Req};
handle(#{target := ~"/interim"} = Req) ->
    %% A buffered 1xx (interim) status returned as a final response is a
    %% misuse (RFC 9110 §15.2); the worker rejects it with 500.
    {{103, [], ~""}, Req};
handle(#{target := ~"/inject-value"} = Req) ->
    %% A response header VALUE with CR/LF (RFC 9110 §5.5 bans CTLs) → 500.
    {{200, [{~"x-evil", ~"a\r\nb"}], ~"x"}, Req};
handle(#{target := ~"/inject-name"} = Req) ->
    %% A response header NAME with CR/LF → 500.
    {{200, [{~"x-ev\r\nil", ~"v"}], ~"x"}, Req};
handle(#{target := ~"/inject-stream"} = Req) ->
    %% Same defect on a streaming response's headers → 500.
    {{stream, 200, [{~"x-evil", ~"a\r\nb"}], fun(Send) -> Send(~"x", fin) end}, Req};
handle(#{target := ~"/inject-loop"} = Req) ->
    %% Same defect on a loop response's headers → 500.
    {{loop, 200, [{~"x-evil", ~"a\r\nb"}], undefined}, Req};
handle(#{target := ~"/inject-sendfile"} = Req) ->
    %% Same defect on a sendfile response's headers → 500 (the file is
    %% never opened).
    {{sendfile, 200, [{~"x-evil", ~"a\r\nb"}], {"/tmp/rr_h2_sf_does_not_exist.bin", 0, 1}}, Req};
handle(#{target := ~"/stream/bad-trailers"} = Req) ->
    %% CR/LF in a trailer value. The status is already sent, so the
    %% worker crashes and the conn resets the stream.
    {
        {stream, 200, [], fun(Send) ->
            Send(~"body", {fin, [{~"x-trailer", ~"a\r\nb"}]})
        end},
        Req
    };
handle(#{target := ~"/big-headers"} = Req) ->
    %% A 200-byte header value (237 bytes counted with its name and the 32
    %% of overhead), over a small client SETTINGS_MAX_HEADER_LIST_SIZE.
    {{200, [{~"x-big", binary:copy(~"v", 200)}], ~"ok"}, Req};
handle(#{target := ~"/stream/big-headers"} = Req) ->
    %% The same on a streamed response's headers. The worker answers 500
    %% before the fun runs, so its `a` never reaches the wire.
    {
        {stream, 200, [{~"x-big", binary:copy(~"v", 200)}], fun(Send) ->
            Send(~"a", fin)
        end},
        Req
    };
handle(#{target := ~"/sendfile/big-headers"} = Req) ->
    {{sendfile, 200, [{~"x-big", binary:copy(~"v", 200)}], {"/dev/null", 0, 0}}, Req};
handle(#{target := ~"/loop/big-headers"} = Req) ->
    {{loop, 200, [{~"x-big", binary:copy(~"v", 200)}], 0}, Req};
handle(#{target := ~"/stream/send-after-fin"} = Req) ->
    %% A stream fun that sends again after its `fin`: the conn tells the
    %% worker the stream was reset, and the worker exits `stream_reset`.
    {
        {stream, 200, [], fun(Send) ->
            Send(~"done", fin),
            Send(~"more", nofin)
        end},
        Req
    };
handle(#{target := ~"/stream/big-trailers"} = Req) ->
    %% Trailers over a small client SETTINGS_MAX_HEADER_LIST_SIZE, sent
    %% after the 200 HEADERS and the body.
    {
        {stream, 200, [], fun(Send) ->
            Send(~"body", {fin, [{~"x-big", binary:copy(~"v", 200)}]})
        end},
        Req
    };
handle(#{target := ~"/bad-body"} = Req) ->
    %% A buffered body that is not iodata: the worker crashes flattening
    %% it, before anything reaches the conn.
    {{200, [], not_iodata}, Req};
handle(#{target := ~"/stream/bad-fin"} = Req) ->
    %% The same for a stream's final chunk, after the 200 HEADERS.
    {{stream, 200, [], fun(Send) -> Send(not_iodata, fin) end}, Req};
handle(#{target := ~"/stream/exit-normal"} = Req) ->
    %% The stream fun leaves the response unfinished without crashing.
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(~"part", nofin),
            exit(normal)
        end},
        Req
    };
handle(#{target := ~"/crash"} = _Req) ->
    error(boom);
handle(#{target := ~"/badshape"} = Req) ->
    %% Returns a malformed `{stream, ...}` response — the worker's
    %% `emit_handler_response/3` clauses won't match (the trailing
    %% element isn't a function), so the worker exits with a
    %% function_clause error and the conn aborts the stream with
    %% RST_STREAM(INTERNAL_ERROR).
    {{stream, 200, [], not_a_function}, Req};
handle(#{target := ~"/compressible"} = Req) ->
    %% A response large enough to clear the compress threshold and
    %% with an obvious repeating pattern so a gzip-compressed body
    %% is significantly smaller than the original.
    Body = binary:copy(<<"hello world! ">>, 1000),
    {{200, [{~"content-type", ~"text/plain"}], Body}, Req};
handle(#{target := ~"/large50k"} = Req) ->
    {{200, [], binary:copy(<<"x">>, 50_000)}, Req};
handle(#{target := ~"/large100k"} = Req) ->
    {{200, [], binary:copy(<<"x">>, 100_000)}, Req};
handle(#{target := ~"/iolist"} = Req) ->
    %% 2000 bytes in 1000 pieces, as an encoder's output comes: under one
    %% DATA frame, and many times that on a heap as an iolist.
    {{200, [], [~"ab" || _ <- lists:seq(1, 1000)]}, Req};
handle(Req) ->
    {{200, [{~"content-type", ~"text/plain"}], ~"ok"}, Req}.

%% `handle_info/3` is consulted only by `{loop, _}` responses. The
%% `/loop` clause above registers the worker; the test then sends
%% `{push, _}` to add an SSE-style chunk and `stop` to terminate.
handle_info({push, Data}, Push, N) ->
    _ = Push([~"data: ", Data, ~"\n\n"]),
    {ok, N + 1};
handle_info(stop, Push, N) ->
    _ = Push([~"data: bye(", integer_to_binary(N), ~")\n\n"]),
    {stop, N};
handle_info({roadrunner_drain, _Deadline}, Push, N) ->
    %% A listener drain, passed on by the conn. Counted like a push, so a
    %% test can tell from the `bye(N)` the handler saw it exactly once.
    _ = Push(~"data: drain\n\n"),
    {ok, N + 1};
handle_info({roadrunner_disconnect, Reason}, _Push, N) ->
    %% The client went away: surface the reason to the test observer (if
    %% one registered) so the end-to-end disconnect path can be asserted,
    %% then stop. The wire is gone, so the loop ends regardless.
    _ =
        case whereis(roadrunner_h2_loop_observer) of
            undefined -> ok;
            Observer -> Observer ! {handler_disconnect, Reason}
        end,
    {stop, N}.
