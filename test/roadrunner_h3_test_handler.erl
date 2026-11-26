-module(roadrunner_h3_test_handler).
-moduledoc """
Test fixture for `roadrunner_http3_SUITE` — dispatches on `:path` so a
single h3 listener can drive every response shape. Responses carry
only h3-legal headers (no `connection` / `keep-alive`, which RFC 9114
§4.2 forbids and the QUIC client rejects).
""".

-behaviour(roadrunner_handler).

-export([handle/1]).
-export([handle_info/3]).

-spec handle(roadrunner_req:request()) ->
    {roadrunner_handler:response(), roadrunner_req:request()}.
handle(#{target := ~"/cancel-unfinished"} = Req) ->
    %% Starts the answer, then has its stream cancelled and waits to be
    %% told. Once told, it cancels the stream again as its timer would,
    %% before telling the test (registered as `h3_cancel_test`): sent from
    %% the worker, that second cancel reaches the loop before anything the
    %% test does next, and finds the stream cancelled already.
    {
        {send, [], fun(R) ->
            {ok, Send} = roadrunner_send:stream(200, [], R),
            ok = Send(~"part", nofin),
            {ok, _} = roadrunner_send_writer:cancel_after(0, R),
            receive
                {roadrunner_stream_reset, StreamId, deadline} ->
                    _ =
                        (roadrunner_http3_stream_worker:loop() !
                            {roadrunner_cancel_stream, StreamId}),
                    _ = (h3_cancel_test ! {cancel_unfinished, cancelled_again}),
                    R
            end
        end},
        Req
    };
handle(#{target := ~"/cancel-answered"} = Req) ->
    %% Answers in full, then has its stream cancelled: nothing to reset,
    %% but the fun is told, and tells the test (registered as
    %% `h3_cancel_test`) what it saw.
    {
        {send, [], fun(R) ->
            ok = roadrunner_send:reply(200, [], ~"ok", R),
            Armed = roadrunner_send_writer:cancel_after(0, R),
            receive
                {roadrunner_stream_reset, _, deadline} ->
                    h3_cancel_test ! {cancel_answered, Armed, told}
            end,
            R
        end},
        Req
    };
handle(#{target := ~"/echo"} = Req) ->
    {{200, [{~"content-type", ~"text/plain"}], roadrunner_req:body(Req)}, Req};
handle(#{target := ~"/method"} = Req) ->
    {{200, [{~"content-type", ~"text/plain"}], roadrunner_req:method(Req)}, Req};
handle(#{target := <<"/header/", Name/binary>>} = Req) ->
    %% The value of the request header the path names, empty when absent,
    %% so a test can check how the request's headers decoded.
    Value =
        case roadrunner_req:header(Name, Req) of
            undefined -> ~"";
            Found -> Found
        end,
    {{200, [{~"content-type", ~"text/plain"}], Value}, Req};
handle(#{target := ~"/peer"} = Req) ->
    %% The peer port the request reports, so a test can follow a migration.
    {_Ip, Port} = roadrunner_req:peer(Req),
    {{200, [{~"content-type", ~"text/plain"}], integer_to_binary(Port)}, Req};
handle(#{target := ~"/empty"} = Req) ->
    {{204, [], ~""}, Req};
handle(#{target := ~"/big"} = Req) ->
    {{200, [{~"content-type", ~"application/octet-stream"}], binary:copy(<<"x">>, 100_000)}, Req};
handle(#{target := ~"/big-observed"} = Req) ->
    %% `/big`, telling a registered test process which worker answers it,
    %% so the test can wait for that worker to exit.
    _ = (roadrunner_h3_big_observer ! {big_worker, self()}),
    {{200, [{~"content-type", ~"application/octet-stream"}], binary:copy(<<"x">>, 100_000)}, Req};
handle(#{target := ~"/block"} = Req) ->
    %% Park the worker in the handler so a test can cancel the request
    %% while it is still computing its answer; `release` lets it answer.
    %% A registered observer hears which worker parked.
    try
        unregister(roadrunner_h3_block_test)
    catch
        _:_ -> ok
    end,
    true = register(roadrunner_h3_block_test, self()),
    _ =
        case whereis(roadrunner_h3_block_observer) of
            undefined -> ok;
            Observer -> Observer ! {block_worker, self()}
        end,
    receive
        release -> {{200, [], ~"ok"}, Req}
    end;
handle(#{target := ~"/slow"} = Req) ->
    %% Sleeps so a test can cancel the stream before the worker sends,
    %% exercising the response path's tolerance of a gone stream.
    timer:sleep(100),
    {{200, [], ~"slow"}, Req};
handle(#{target := <<"/forbidden/", Name/binary>>} = Req) ->
    %% Emits a connection-specific response header (named by the path),
    %% which RFC 9114 §4.2 forbids over h3 — the server strips it.
    {{200, [{Name, ~"x"}], ~"x"}, Req};
handle(#{target := ~"/inject-value"} = Req) ->
    %% A response header VALUE with CR/LF (RFC 9110 §5.5 bans CTLs) → 500.
    {{200, [{~"x-evil", ~"a\r\nb"}], ~"x"}, Req};
handle(#{target := ~"/inject-name"} = Req) ->
    %% A response header NAME with CR/LF → 500.
    {{200, [{~"x-ev\r\nil", ~"v"}], ~"x"}, Req};
handle(#{target := ~"/stream-inject"} = Req) ->
    %% Same defect on a streaming response's headers → 500.
    {{stream, 200, [{~"x-evil", ~"a\r\nb"}], fun(Send) -> ok = Send(~"x", fin) end}, Req};
handle(#{target := ~"/interim-stream"} = Req) ->
    %% The same misuse in the stream shape: still answered with 500.
    {{stream, 103, [], fun(Send) -> Send(~"never sent", fin) end}, Req};
handle(#{target := ~"/interim"} = Req) ->
    %% A buffered 1xx (interim) status returned as a final response is a
    %% misuse (RFC 9110 §15.2); the worker rejects it with 500.
    {{103, [], ~""}, Req};
handle(#{target := ~"/crash"} = _Req) ->
    error(boom);
handle(#{target := ~"/badheaders"} = Req) ->
    %% Headers must be a `[{Name, Value}]` list; a non-list crashes the
    %% worker inside `send_buffered/5` (QPACK encode), so the conn loop
    %% resets the stream on the worker's abnormal `'DOWN'`.
    {{200, not_a_list, ~"x"}, Req};
handle(#{target := ~"/stream"} = Req) ->
    %% Empty `nofin` is a no-op; two real chunks then `fin`.
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(<<>>, nofin),
            ok = Send(~"chunk1-", nofin),
            ok = Send(~"chunk2", fin)
        end},
        Req
    };
handle(#{target := ~"/stream-trailers"} = Req) ->
    {{stream, 200, [], fun(Send) -> ok = Send(~"body", {fin, [{~"x-trailer", ~"v"}]}) end}, Req};
handle(#{target := ~"/stream-bad-trailers"} = Req) ->
    %% CR/LF in a trailer value → the injection check crashes mid-stream
    %% (status already sent), so the conn loop resets the stream.
    {
        {stream, 200, [], fun(Send) -> ok = Send(~"body", {fin, [{~"x-trailer", ~"a\r\nb"}]}) end},
        Req
    };
handle(#{target := ~"/big-header"} = Req) ->
    %% A 1000-byte header value, over a small client header limit.
    {{200, [{~"x-big", binary:copy(~"v", 1000)}], ~"big"}, Req};
handle(#{target := ~"/stream-big-header"} = Req) ->
    {
        {stream, 200, [{~"x-big", binary:copy(~"v", 1000)}], fun(Send) -> ok = Send(~"x", fin) end},
        Req
    };
handle(#{target := ~"/stream-big-trailers"} = Req) ->
    %% Small headers, then a trailer section over a small client limit.
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(~"body", {fin, [{~"x-trailer", binary:copy(~"v", 1000)}]})
        end},
        Req
    };
handle(#{target := ~"/stream-exit-normal"} = Req) ->
    %% The stream fun ends the worker normally before the stream's FIN.
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(~"part", nofin),
            exit(normal)
        end},
        Req
    };
handle(#{target := ~"/stream-fin-exit-normal"} = Req) ->
    %% The same after the FIN: the response is complete.
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(~"done", fin),
            exit(normal)
        end},
        Req
    };
handle(#{target := ~"/stream-noend"} = Req) ->
    %% Returns without a `fin` — the framework auto-closes the stream.
    {{stream, 200, [], fun(Send) -> ok = Send(~"data", nofin) end}, Req};
handle(#{target := ~"/stream-forbidden"} = Req) ->
    %% A connection-specific header on a stream response → stripped.
    {{stream, 200, [{~"connection", ~"close"}], fun(Send) -> ok = Send(~"x", fin) end}, Req};
handle(#{target := ~"/stream-forbidden-trailers"} = Req) ->
    %% A connection-specific field in a trailer → stripped; the legit
    %% trailer rides through (RFC 9114 §4.2).
    {
        {stream, 200, [], fun(Send) ->
            ok = Send(~"body", {fin, [{~"connection", ~"close"}, {~"x-trailer", ~"v"}]})
        end},
        Req
    };
handle(#{target := ~"/loop"} = Req) ->
    %% Register the worker so the test can drive it from outside.
    %% Unregister first in case a prior test's worker leaked the name.
    try
        unregister(roadrunner_h3_loop_test)
    catch
        _:_ -> ok
    end,
    true = register(roadrunner_h3_loop_test, self()),
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], 0}, Req};
handle(#{target := ~"/sendfile"} = Req) ->
    %% Zero-length range — header-only, exercises the empty-range path.
    {{sendfile, 200, [], {"/dev/null", 0, 0}}, Req};
handle(#{target := ~"/sendfile-small"} = Req) ->
    %% 100 zero bytes from /dev/zero — a single read chunk.
    {{sendfile, 200, [{~"content-length", ~"100"}], {"/dev/zero", 0, 100}}, Req};
handle(#{target := ~"/sendfile-large"} = Req) ->
    %% 100 KB — exceeds the read chunk, so the loop fragments.
    {{sendfile, 200, [{~"content-length", ~"100000"}], {"/dev/zero", 0, 100_000}}, Req};
handle(#{target := ~"/websocket"} = Req) ->
    {{websocket, some_module, state}, Req};
handle(#{target := ~"/websocket-headers"} = Req) ->
    {{websocket, some_module, state, #{headers => [{~"set-cookie", ~"a=b"}]}}, Req};
handle(Req) ->
    {{200, [{~"content-type", ~"text/plain"}], ~"ok"}, Req}.

%% `handle_info/3` is consulted only by `{loop, _}` responses. The
%% `/loop` clause registers the worker; the test sends `{push, _}` to
%% emit an SSE chunk, `push_empty` to exercise the empty-push no-op, and
%% `stop` to terminate. On a client disconnect the framework delivers
%% `{roadrunner_disconnect, _}`, surfaced to a test observer (if
%% registered) so the reset path can be asserted. A push observer (if
%% registered) gets what a push made from the disconnect returned.
-spec handle_info(term(), roadrunner_handler:push_fun(), term()) ->
    {ok, term()} | {stop, term()}.
handle_info({push, Data}, Push, N) ->
    _ = Push([~"data: ", Data, ~"\n\n"]),
    {ok, N + 1};
handle_info(push_empty, Push, N) ->
    _ = Push(<<>>),
    {ok, N};
handle_info(stop, Push, N) ->
    _ = Push([~"data: bye(", integer_to_binary(N), ~")\n\n"]),
    {stop, N};
handle_info({hold, To}, Push, N) ->
    %% Wait for `release`, then push until a push fails (the connection
    %% gone), report it, and stop.
    To ! {holding, self()},
    receive
        release -> ok
    after 5000 -> ok
    end,
    Failed = push_until_failed(Push),
    To ! {push_failed, Failed},
    {stop, N};
handle_info({roadrunner_drain, _Deadline}, Push, N) ->
    %% A listener drain, passed on by the conn. Counted like a push, so a
    %% test can tell from the `bye(N)` the handler saw it exactly once.
    _ = Push(~"data: drain\n\n"),
    {ok, N + 1};
handle_info({roadrunner_disconnect, Reason}, Push, N) ->
    _ =
        case whereis(roadrunner_h3_loop_observer) of
            undefined -> ok;
            Observer -> Observer ! {handler_disconnect, Reason}
        end,
    _ =
        case whereis(roadrunner_h3_loop_push_observer) of
            undefined -> ok;
            PushObserver -> PushObserver ! {disconnect_push, Reason, Push(~"data: late\n\n")}
        end,
    {stop, N}.

push_until_failed(Push) ->
    case Push(~"data: x\n\n") of
        ok -> push_until_failed(Push);
        Failed -> Failed
    end.
