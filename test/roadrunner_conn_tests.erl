-module(roadrunner_conn_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../include/roadrunner_body_reader.hrl").

%% ======================================================================
%% parse_loop/2 — pure unit tests with a mock recv fun
%% ======================================================================

parse_loop_full_buffer_test() ->
    Buf = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    NoRecv = fun() -> error(should_not_be_called) end,
    {ok, Req, Rest} = roadrunner_conn:parse_loop(Buf, NoRecv),
    ?assertEqual(~"GET", maps:get(method, Req)),
    ?assertEqual(~"", Rest).

parse_loop_more_then_done_test() ->
    Buf = ~"GET / HTTP/1.1\r\n",
    Recv = fun() -> {ok, ~"Host: x\r\n\r\n"} end,
    {ok, Req, _Rest} = roadrunner_conn:parse_loop(Buf, Recv),
    ?assertEqual(~"GET", maps:get(method, Req)).

parse_loop_recv_error_test() ->
    Buf = ~"GET / HTTP/1.1\r\n",
    Recv = fun() -> {error, closed} end,
    ?assertEqual({error, closed}, roadrunner_conn:parse_loop(Buf, Recv)).

parse_loop_parse_error_test() ->
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, bad_request_line},
        roadrunner_conn:parse_loop(~"BAD\r\n\r\n", NoRecv)
    ).

%% ======================================================================
%% read_body/5 — pure unit tests with a mock recv fun
%% ======================================================================

body_framing_no_content_length_test() ->
    %% Per RFC 7230 §3.3.3: a request without Content-Length or
    %% Transfer-Encoding has zero body length, so the conn loop reads no
    %% body for it (any buffered bytes are the pipelined next request).
    ?assertEqual(none, roadrunner_conn:body_framing(req_with_headers([]))).

body_framing_combines_transfer_encoding_lines_test_() ->
    %% A request map built without `cached_decisions` frames by the same
    %% rules: every Transfer-Encoding line counts, not just the first.
    [
        ?_assertEqual(Want, roadrunner_conn:body_framing(req_with_headers(Headers)))
     || {Headers, Want} <- [
            {[{~"transfer-encoding", ~"chunked"}], chunked},
            {
                [{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~"gzip"}],
                {error, bad_transfer_encoding}
            },
            {
                [{~"transfer-encoding", ~"chunked"}, {~"transfer-encoding", ~"chunked"}],
                {error, bad_transfer_encoding}
            },
            {[{~"content-length", ~"3"}], {content_length, 3}},
            {[{~"content-length", ~"x"}], {error, bad_content_length}}
        ]
    ].

body_framing_http10_transfer_encoding_test_() ->
    %% RFC 9112 §6.1: an HTTP/1.0 request with Transfer-Encoding has faulty
    %% framing (400), `chunked` included, and so has one ending in chunked
    %% after an unsupported coding, which HTTP/1.1 answers 501. Without one
    %% it frames as before.
    [
        ?_assertEqual(Want, roadrunner_conn:body_framing(Req))
     || {Req, Want} <- [
            {req_v10([{~"transfer-encoding", ~"chunked"}]), {error, bad_transfer_encoding}},
            {req_v10([{~"transfer-encoding", ~"gzip"}]), {error, bad_transfer_encoding}},
            {req_v10([{~"transfer-encoding", ~"gzip, chunked"}]), {error, bad_transfer_encoding}},
            {
                req_with_headers([{~"transfer-encoding", ~"gzip, chunked"}]),
                {error, unsupported_transfer_coding}
            },
            {req_v10([{~"content-length", ~"3"}]), {content_length, 3}},
            {req_v10([]), none}
        ]
    ].

body_with_a_length_in_tiny_pieces_takes_its_size_test_() ->
    %% A byte per read, whether the connection reads the whole body or a
    %% handler asks for it: it is held as bytes, not as a term for each.
    {spawn, fun() ->
        Size = 20000,
        Body = binary:copy(~"0123456789", Size div 10),
        Recv = fun(_Deadline) ->
            At = get(at),
            _ = put(at, At + 1),
            {ok, binary:part(Body, At, 1)}
        end,
        _ = put(at, 1),
        {ok, Whole, ~""} = roadrunner_conn:read_body(
            {content_length, Size}, ~"0", fun() -> Recv(infinity) end, Size, {100, 100, 10}
        ),
        ?assertEqual(Body, iolist_to_binary(Whole)),
        ?assert(erts_debug:flat_size(Whole) < 100),
        _ = put(at, 1),
        Reader = roadrunner_conn:make_body_reader(
            {content_length, Size},
            ~"0",
            Recv,
            Size,
            {100, 100, 10},
            erlang:monotonic_time(millisecond)
        ),
        {ok, Read, _} = roadrunner_conn:consume_body_reader(Reader, all),
        ?assertEqual(Body, iolist_to_binary(Read)),
        ?assert(erts_debug:flat_size(Read) < 100)
    end}.

read_body_cl_within_buffer_test() ->
    Req = req_with_headers([{~"content-length", ~"5"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {ok, ~"hello", ~" world"},
        read_body(Req, ~"hello world", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_cl_needs_more_recv_test() ->
    Req = req_with_headers([{~"content-length", ~"11"}]),
    Recv = fun() -> {ok, ~" world"} end,
    {ok, Body, Leftover} = read_body(Req, ~"hello", Recv, 1000, {8192, 10240, 100}),
    ?assertEqual(~"hello world", iolist_to_binary(Body)),
    ?assertEqual(<<>>, Leftover).

read_body_cl_multi_chunk_recv_test() ->
    %% Body arrives in three separate recv chunks, none individually
    %% enough to satisfy Content-Length. Exercises the body-recursive
    %% iolist accumulator in `read_body_until_io/2`.
    Req = req_with_headers([{~"content-length", ~"15"}]),
    Recv = chunked_recv([~"abc", ~"defgh", ~"ijklmnop"]),
    {ok, Body, Leftover} = read_body(Req, <<>>, Recv, 1000, {8192, 10240, 100}),
    ?assertEqual(~"abcdefghijklmno", iolist_to_binary(Body)),
    ?assertEqual(~"p", Leftover).

read_body_cl_recv_error_test() ->
    %% First recv returns an error before any body bytes arrive.
    Req = req_with_headers([{~"content-length", ~"5"}]),
    Recv = fun() -> {error, closed} end,
    ?assertEqual(
        {error, closed},
        read_body(Req, <<>>, Recv, 1000, {8192, 10240, 100})
    ).

read_body_cl_too_large_test() ->
    Req = req_with_headers([{~"content-length", ~"99999999"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, content_length_too_large},
        read_body(Req, ~"", NoRecv, 1000, {8192, 10240, 100})
    ).

linger_zero_closes_at_once_test() ->
    %% No shutdown, no read: the close follows at once.
    Self = self(),
    Sink = spawn(fun() -> script_sink(Self, []) end),
    ok = roadrunner_conn:linger({fake, Sink}, 0, roadrunner_conn:new_linger_budget(1)),
    Sink ! stop,
    ?assertEqual(0, recv_calls(0)),
    receive
        {roadrunner_fake_shutdown, _, _} -> ?assert(false)
    after 0 -> ok
    end.

linger_reads_until_the_peer_closes_test() ->
    %% The write side is shut, then what the peer sends is read and dropped
    %% until it closes.
    Self = self(),
    Script = [{recv, ~"rest of"}, {recv, ~" the body"}, {error, closed}],
    Sink = spawn(fun() -> shutdown_sink(Self, Script) end),
    ok = roadrunner_conn:linger({fake, Sink}, 5000, roadrunner_conn:new_linger_budget(1)),
    Sink ! stop,
    ?assertEqual(
        write,
        receive
            {sink_shutdown, How} -> How
        after 1000 -> none
        end
    ),
    ?assertEqual(3, recv_calls(0)).

linger_collects_what_it_drops_test_() ->
    %% A large read is dropped and collected as the linger goes on, not
    %% held until the process next collects on its own. Its own process:
    %% the binaries it holds are process state.
    {spawn, fun() ->
        Sink = spawn(fun() ->
            script_sink(undefined, [{recv, binary:copy(~"a", 65536)}, {recv, ~"x"}])
        end),
        ok = roadrunner_conn:linger({fake, Sink}, 5000, roadrunner_conn:new_linger_budget(1)),
        Sink ! stop,
        {binary, Held} = erlang:process_info(self(), binary),
        ?assertEqual([], [Size || {_, Size, _} <- Held, Size >= 65536])
    end}.

linger_disarms_an_armed_socket_test_() ->
    %% An HTTP/1 socket armed with `{active, N}` goes passive before the
    %% reads, which would otherwise fail at once and close with input
    %% unread. Its own process: the arm is process state.
    {spawn, fun() ->
        Self = self(),
        Sink = spawn(fun() -> setopts_sink(Self, [{recv, ~"rest"}, {error, closed}]) end),
        ok = roadrunner_conn:armed(16),
        ok = roadrunner_conn:linger({fake, Sink}, 5000, roadrunner_conn:new_linger_budget(1)),
        Sink ! stop,
        ?assertEqual(
            [{active, false}],
            receive
                {sink_setopts, Opts} -> Opts
            after 1000 -> none
            end
        ),
        ?assertEqual(2, recv_calls(0))
    end}.

linger_over_the_budget_closes_at_once_test() ->
    %% With the budget full, the close follows at once: no shutdown, no
    %% read, and the skip is counted.
    Self = self(),
    Sink = spawn(fun() -> script_sink(Self, []) end),
    {Table, _, 1} = Budget = roadrunner_conn:new_linger_budget(1),
    Other = spawn(fun() -> ok end),
    true = ets:insert(Table, {Other}),
    ok = roadrunner_conn:linger({fake, Sink}, 5000, Budget),
    Sink ! stop,
    ?assertEqual(0, recv_calls(0)),
    ?assertEqual({1, 1}, roadrunner_conn:linger_counts(Budget)).

linger_gives_its_budget_back_test() ->
    %% A linger counts while it reads and gives its count back as it ends.
    Self = self(),
    Sink = spawn(fun() -> shutdown_sink(Self, [{error, closed}]) end),
    Budget = roadrunner_conn:new_linger_budget(1),
    ok = roadrunner_conn:linger({fake, Sink}, 5000, Budget),
    Sink ! stop,
    ?assertEqual(1, recv_calls(0)),
    ?assertEqual({0, 0}, roadrunner_conn:linger_counts(Budget)).

prune_lingering_drops_dead_conns_test() ->
    %% A conn killed while it lingers left its row; pruning drops it and
    %% keeps the live ones.
    {Table, _, _} = Budget = roadrunner_conn:new_linger_budget(4),
    Dead = spawn(fun() -> ok end),
    Ref = monitor(process, Dead),
    receive
        {'DOWN', Ref, process, Dead, _} -> ok
    end,
    true = ets:insert(Table, [{Dead}, {self()}]),
    ok = roadrunner_conn:prune_lingering(Budget),
    ?assertEqual({1, 0}, roadrunner_conn:linger_counts(Budget)).

linger_ends_at_its_deadline_test() ->
    %% A peer that never stops sending is cut off by the deadline.
    Sink = spawn(fun() -> endless_sink() end),
    ?assertEqual(
        ok, roadrunner_conn:linger({fake, Sink}, 20, roadrunner_conn:new_linger_budget(1))
    ),
    Sink ! stop.

script_sink(Reporter, Script) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            case Reporter of
                undefined -> ok;
                _ -> Reporter ! recv_called
            end,
            case Script of
                [] ->
                    ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
                    script_sink(Reporter, []);
                [{error, _} = Err | Rest] ->
                    ConnPid ! {roadrunner_fake_recv_reply, Err},
                    script_sink(Reporter, Rest);
                [{recv, Bytes} | Rest] ->
                    ConnPid ! {roadrunner_fake_recv_reply, {ok, Bytes}},
                    script_sink(Reporter, Rest)
            end;
        _ ->
            script_sink(Reporter, Script)
    end.

%% A `script_sink/2` that reports the shutdown it is sent first.
shutdown_sink(Reporter, Script) ->
    receive
        {roadrunner_fake_shutdown, _ConnPid, How} -> Reporter ! {sink_shutdown, How}
    end,
    script_sink(Reporter, Script).

%% A `script_sink/2` that reports the first setopts it is sent.
setopts_sink(Reporter, Script) ->
    receive
        {roadrunner_fake_setopts, _ConnPid, Opts} -> Reporter ! {sink_setopts, Opts}
    end,
    script_sink(Reporter, Script).

%% A peer that answers every read with more bytes.
endless_sink() ->
    receive
        stop ->
            ok;
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {ok, ~"x"}},
            endless_sink();
        _ ->
            endless_sink()
    end.

recv_calls(Acc) ->
    receive
        recv_called -> recv_calls(Acc + 1)
    after 0 -> Acc
    end.

read_body_bad_cl_test() ->
    Req = req_with_headers([{~"content-length", ~"abc"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, bad_content_length},
        read_body(Req, ~"", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_negative_cl_test() ->
    Req = req_with_headers([{~"content-length", ~"-5"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, bad_content_length},
        read_body(Req, ~"", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_signed_cl_test() ->
    NoRecv = fun() -> error(should_not_be_called) end,
    [
        ?assertEqual(
            {error, bad_content_length},
            read_body(
                req_with_headers([{~"content-length", V}]), ~"", NoRecv, 1000, {8192, 10240, 100}
            )
        )
     || V <- [~"+5", ~"-0"]
    ].

read_body_recv_error_test() ->
    Req = req_with_headers([{~"content-length", ~"100"}]),
    Recv = fun() -> {error, closed} end,
    ?assertEqual(
        {error, closed},
        read_body(Req, ~"hi", Recv, 1000, {8192, 10240, 100})
    ).

%% --- chunked transfer-encoding ---

read_body_chunked_single_in_buffer_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {ok, ~"hello", <<>>},
        read_body(Req, ~"5\r\nhello\r\n0\r\n\r\n", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_multiple_in_buffer_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {ok, ~"hellofoo", <<>>},
        read_body(
            Req, ~"5\r\nhello\r\n3\r\nfoo\r\n0\r\n\r\n", NoRecv, 1000, {8192, 10240, 100}
        )
    ).

read_body_chunked_needs_more_recv_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    %% First chunk in buffer, terminator chunk arrives via recv.
    Recv = fun() -> {ok, ~"0\r\n\r\n"} end,
    ?assertEqual(
        {ok, ~"hi", <<>>},
        read_body(Req, ~"2\r\nhi\r\n", Recv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_large_chunk_in_pieces_test() ->
    %% A large chunk is handed on as it comes, not parsed again from its
    %% start for each read: what the parser is given adds up to about the
    %% bytes on the wire. The chunks after it, and what follows the body, are
    %% read as ever, wherever the reads cut.
    Large = binary:copy(~"0123456789abcdef", 6250),
    Wire = iolist_to_binary([
        ~"186A0\r\n", Large, ~"\r\n3\r\nxyz\r\n186A0\r\n", Large, ~"\r\n0\r\n\r\nNEXT"
    ]),
    [
        begin
            {Result, Parsed} = parsed_bytes(fun() ->
                roadrunner_conn:read_body(
                    chunked, ~"", pieces(Wire, Size), 1000000, {8192, 10240, 100}
                )
            end),
            {ok, Body, Leftover} = Result,
            ?assertEqual(<<Large/binary, "xyz", Large/binary>>, iolist_to_binary(Body)),
            ?assertEqual(prefix, prefix_of(Leftover, ~"NEXT")),
            ?assert(Parsed < 3 * byte_size(Wire) + 100000)
        end
     || Size <- [1, 7, 1000, 70000, byte_size(Wire)]
    ].

read_body_chunked_large_chunk_cut_short_test() ->
    %% The client is gone partway through a large chunk.
    [
        ?assertEqual(
            {error, closed},
            roadrunner_conn:read_body(
                chunked, Buf, fun() -> {error, closed} end, 1000000, {8192, 10240, 100}
            )
        )
     || Buf <- [~"186A0\r\n", ~"186A0\r\nabc"]
    ].

%% The bytes handed to the chunk parser, one call after another, while `Fun`
%% runs.
parsed_bytes(Fun) ->
    Self = self(),
    Pid = spawn_link(fun() ->
        receive
            go ->
                Result = Fun(),
                Delivered = erlang:trace_delivered(self()),
                receive
                    {trace_delivered, _, Delivered} -> Self ! {self(), Result}
                end
        end
    end),
    Calls = [{roadrunner_http1, F, '_'} || F <- [parse_chunk, parse_chunk_part]],
    [_ = erlang:trace_pattern(MFA, true, [global]) || MFA <- Calls],
    1 = erlang:trace(Pid, true, [call]),
    Pid ! go,
    Sum = sum_parsed(Pid, 0),
    [_ = erlang:trace_pattern(MFA, false, [global]) || MFA <- Calls],
    Sum.

sum_parsed(Pid, Sum) ->
    receive
        {trace, Pid, call, {roadrunner_http1, _, [Bin | _]}} ->
            sum_parsed(Pid, Sum + byte_size(Bin));
        {Pid, Result} ->
            {Result, Sum}
    end.

%% A recv fun that hands out `Bin` in pieces of `Size` bytes.
pieces(Bin, Size) ->
    Ref = atomics:new(1, []),
    fun() ->
        At = atomics:add_get(Ref, 1, Size) - Size,
        {ok, binary:copy(binary:part(Bin, At, min(Size, byte_size(Bin) - At)))}
    end.

prefix_of(Part, Whole) ->
    case binary:longest_common_prefix([Part, Whole]) of
        Len when Len =:= byte_size(Part) -> prefix;
        _ -> {not_a_prefix, Part}
    end.

read_body_chunked_exceeds_max_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    %% MaxCL=3 but the single chunk is 5 bytes.
    ?assertEqual(
        {error, content_length_too_large},
        read_body(Req, ~"5\r\nhello\r\n0\r\n\r\n", NoRecv, 3, {8192, 10240, 100})
    ).

read_body_chunked_second_chunk_exceeds_max_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    %% First chunk fits (3 <= 4), second chunk pushes total to 6 > 4 —
    %% the error must propagate out of the recursive read_chunked call.
    ?assertEqual(
        {error, content_length_too_large},
        read_body(
            Req, ~"3\r\nfoo\r\n3\r\nbar\r\n0\r\n\r\n", NoRecv, 4, {8192, 10240, 100}
        )
    ).

read_body_chunked_extensions_count_toward_the_max_test() ->
    %% Ten bytes of data in chunks of one, the size line of each 101 bytes
    %% long with its extension. A plain size line does not count, however
    %% small the chunk: that body fits a cap of its ten bytes.
    Read = fun(Extension, Max) ->
        read_body(
            req_with_headers([{~"transfer-encoding", ~"chunked"}]),
            one_byte_chunks(10, Extension),
            fun() -> error(should_not_be_called) end,
            Max,
            {8192, 10240, 100}
        )
    end,
    Extension = <<";", (binary:copy(~"e", 99))/binary>>,
    ?assertMatch({ok, ~"aaaaaaaaaa", ~""}, Read(~"", 10)),
    ?assertEqual({error, content_length_too_large}, Read(~"", 9)),
    ?assertMatch({ok, ~"aaaaaaaaaa", ~""}, Read(Extension, 1020)),
    ?assertEqual({error, content_length_too_large}, Read(Extension, 1019)),
    ?assertEqual({error, content_length_too_large}, Read(Extension, 500)).

read_body_chunked_extension_of_the_last_chunk_test() ->
    %% It ends the body, so it does not count: there is no more to come.
    ?assertEqual(
        {ok, ~"a", ~"next"},
        read_body(
            req_with_headers([{~"transfer-encoding", ~"chunked"}]),
            ~"1\r\na\r\n0;e=1\r\n\r\nnext",
            fun() -> error(should_not_be_called) end,
            1,
            {8192, 10240, 100}
        )
    ).

read_body_chunked_extension_of_a_chunk_in_parts_test() ->
    %% A chunk over 64 KB is handed on as it arrives: its extension counts
    %% once, with the part its size line came in.
    Data = binary:copy(~"a", 70000),
    Parts = [~"11170;eeeeeeeeeeeeeeeeeeeeeeeee\r\n", binary:part(Data, 0, 40000)],
    Read = fun(First, Max) ->
        _ = put(?FUNCTION_NAME, [
            binary:part(Data, 40000, 30000), ~"\r\n1\r\nb\r\n0\r\n\r\n"
        ]),
        Recv = fun() ->
            [Next | More] = get(?FUNCTION_NAME),
            _ = put(?FUNCTION_NAME, More),
            {ok, Next}
        end,
        Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
        read_body(Req, iolist_to_binary(First), Recv, Max, {8192, 10240, 100})
    end,
    Whole = <<Data/binary, "b">>,
    %% The size line has 31 bytes.
    ?assertMatch({ok, Whole, ~""}, Read(Parts, 70032)),
    ?assertEqual({error, content_length_too_large}, Read(Parts, 70031)).

%% A chunked body of `N` bytes in chunks of one.
one_byte_chunks(N, Extension) ->
    <<(binary:copy(<<"1", Extension/binary, "\r\na\r\n">>, N))/binary, "0\r\n\r\n">>.

read_body_chunked_declared_size_over_max_rejected_before_buffering_test() ->
    %% A chunk that DECLARES a huge size but supplies no body bytes is
    %% rejected on its size line, before any recv. `NoRecv` proves the
    %% cap fires from the declared size alone: pre-fix this looped into
    %% RecvFun asking for the ~2GB body before any 413.
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, content_length_too_large},
        read_body(Req, ~"7fffffff\r\n", NoRecv, 100, {8192, 10240, 100})
    ).

read_body_chunked_bad_chunk_size_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, bad_chunk_size},
        read_body(Req, ~"xyz\r\nhello\r\n", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_recv_error_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    Recv = fun() -> {error, closed} end,
    ?assertEqual(
        {error, closed},
        read_body(Req, ~"5\r\nhel", Recv, 1000, {8192, 10240, 100})
    ).

read_body_unknown_transfer_encoding_rejected_test() ->
    Req = req_with_headers([{~"transfer-encoding", ~"gzip"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    ?assertEqual(
        {error, bad_transfer_encoding},
        read_body(Req, ~"", NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_trailer_limits_enforced_test() ->
    %% A chunked body with a ~40-byte trailer block: rejected when the
    %% configured trailer `max_header_block` is 16, accepted at the
    %% default 10240. Proves the configured limits reach the trailer
    %% parser (not just request headers).
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    Body = ~"5\r\nhello\r\n0\r\nX-Trace: 0123456789abcdef\r\n\r\n",
    ?assertEqual(
        {error, header_block_too_long},
        read_body(Req, Body, NoRecv, 1000, {8192, 16, 100})
    ),
    ?assertEqual(
        {ok, ~"hello", <<>>},
        read_body(Req, Body, NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_trailer_count_enforced_test() ->
    %% Two trailer headers: rejected when the trailer `max_header_count`
    %% is 1, accepted at 100.
    Req = req_with_headers([{~"transfer-encoding", ~"chunked"}]),
    NoRecv = fun() -> error(should_not_be_called) end,
    Body = ~"5\r\nhello\r\n0\r\nA: 1\r\nB: 2\r\n\r\n",
    ?assertEqual(
        {error, too_many_headers},
        read_body(Req, Body, NoRecv, 1000, {8192, 10240, 1})
    ),
    ?assertEqual(
        {ok, ~"hello", <<>>},
        read_body(Req, Body, NoRecv, 1000, {8192, 10240, 100})
    ).

read_body_chunked_case_insensitive_test() ->
    %% RFC 9110 §10.1.4: transfer-coding names are case-insensitive.
    %% `Chunked`, `CHUNKED`, `chunked` all mean the same thing.
    NoRecv = fun() -> error(should_not_be_called) end,
    [
        ?assertEqual(
            {ok, ~"hi", <<>>},
            read_body(
                req_with_headers([{~"transfer-encoding", V}]),
                ~"2\r\nhi\r\n0\r\n\r\n",
                NoRecv,
                1000,
                {8192, 10240, 100}
            )
        )
     || V <- [~"chunked", ~"Chunked", ~"CHUNKED", ~"ChUnKeD"]
    ].

%% --- expects_continue / keep_alive_decision fallbacks ---

%% These two helpers have a fast path for parser-built request maps
%% (which carry `cached_decisions`) and a fallback for manually-built
%% maps (which don't). Cover the fallback explicitly.

expects_continue_without_cached_decisions_uses_header_test() ->
    %% Manually-built Req, no `cached_decisions`: the header is read and
    %% matched case-insensitively.
    ?assert(roadrunner_conn:expects_continue(req_with_headers([{~"expect", ~"100-Continue"}]))).

expects_continue_without_cached_decisions_no_expect_test() ->
    ?assertNot(roadrunner_conn:expects_continue(req_with_headers([]))).

expects_continue_ignores_http10_test() ->
    %% RFC 9110 §10.1.1, §15.2: an HTTP/1.0 client's expectation is
    %% ignored and it never gets a 1xx, whether or not the parser cached
    %% the decision.
    Req = req_v10([{~"expect", ~"100-continue"}]),
    ?assertNot(roadrunner_conn:expects_continue(Req)),
    ?assertNot(
        roadrunner_conn:expects_continue(Req#{cached_decisions => continue_decisions()})
    ).

expects_continue_from_cached_decisions_test() ->
    Req = req_with_headers([]),
    ?assert(
        roadrunner_conn:expects_continue(Req#{cached_decisions => continue_decisions()})
    ).

continue_decisions() ->
    roadrunner_http1:compute_cached_decisions([{~"expect", ~"100-continue"}]).

send_continue_writes_interim_response_test() ->
    %% A fake socket that records send calls.
    Self = self(),
    Sink = spawn(fun() -> continue_sink_loop(Self) end),
    ok = roadrunner_conn:send_continue({fake, Sink}),
    Sink ! stop,
    receive
        {sent, Bytes} ->
            ?assertMatch(<<"HTTP/1.1 100 Continue\r\n\r\n">>, iolist_to_binary(Bytes))
    after 1000 ->
        ?assert(false)
    end.

%% RFC 9110 §6.6.1: an origin server with a clock MUST send `Date` on
%% 2xx-4xx responses. Every framework-built final response carries exactly
%% one, like a handler's.
framework_responses_carry_date_test_() ->
    {spawn, fun() ->
        Self = self(),
        Sink = spawn(fun() -> continue_sink_loop(Self) end),
        Socket = {fake, Sink},
        Senders = [
            fun() -> roadrunner_conn:send_bad_request(Socket) end,
            fun() -> roadrunner_conn:send_status(Socket, 431) end,
            fun() -> roadrunner_conn:send_payload_too_large(Socket) end,
            fun() -> roadrunner_conn:send_retry_later(Socket, 429, 1) end,
            fun() -> roadrunner_conn:send_retry_later(Socket, 503, 1) end,
            fun() -> roadrunner_conn:send_not_found(Socket) end,
            fun() -> roadrunner_conn:send_method_not_allowed(Socket, [~"GET"]) end,
            fun() -> roadrunner_conn:send_request_timeout(Socket) end,
            fun() -> roadrunner_conn:send_internal_error(Socket) end
        ],
        lists:foreach(
            fun(Send) ->
                ok = Send(),
                receive
                    {sent, Bytes} ->
                        Lines = binary:split(iolist_to_binary(Bytes), ~"\r\n", [global]),
                        ?assertEqual(1, length([L || <<"date: ", _/binary>> = L <- Lines]))
                after 1000 -> error(no_send)
                end
            end,
            Senders
        ),
        Sink ! stop
    end}.

continue_sink_loop(Reporter) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_send, ConnPid, Data} ->
            Reporter ! {sent, Data},
            ConnPid ! {roadrunner_fake_send_reply, ok},
            continue_sink_loop(Reporter);
        _ ->
            continue_sink_loop(Reporter)
    end.

keep_alive_decision_without_cached_decisions_uses_header_test() ->
    %% Manually-built Req with HTTP/1.1 + Connection: close → close.
    Req = req_with_headers([{~"connection", ~"Close"}]),
    ?assertEqual(close, roadrunner_conn:keep_alive_decision(Req, [])).

keep_alive_decision_without_cached_decisions_no_connection_header_keeps_alive_test() ->
    %% HTTP/1.1 default is keep-alive when neither side requests close.
    Req = req_with_headers([]),
    ?assertEqual(keep_alive, roadrunner_conn:keep_alive_decision(Req, [])).

keep_alive_decision_close_substring_is_not_the_token_test() ->
    %% RFC 9110 §7.6.1: `Connection` is a comma-separated token list. A
    %% value that merely contains "close" as a substring (`enclosed`) is
    %% not the `close` token, so an HTTP/1.1 conn stays keep-alive.
    Req = req_with_headers([{~"connection", ~"enclosed"}]),
    ?assertEqual(keep_alive, roadrunner_conn:keep_alive_decision(Req, [])).

keep_alive_decision_close_token_in_list_with_ows_test() ->
    %% `close` as one OWS-padded token in a list still forces close.
    Req = req_with_headers([{~"connection", ~"close , x-foo"}]),
    ?assertEqual(close, roadrunner_conn:keep_alive_decision(Req, [])).

keep_alive_decision_http10_keep_alive_substring_is_not_the_token_test() ->
    %% HTTP/1.0 default is close; `x-keep-alive` is not the `keep-alive`
    %% token, so it must NOT opt into keep-alive.
    Req = req_v10([{~"connection", ~"x-keep-alive"}]),
    ?assertEqual(close, roadrunner_conn:keep_alive_decision(Req, [])).

keep_alive_decision_http10_keep_alive_token_in_list_test() ->
    %% HTTP/1.0 + `keep-alive` as a list token opts into keep-alive.
    Req = req_v10([{~"connection", ~"keep-alive, x-foo"}]),
    ?assertEqual(keep_alive, roadrunner_conn:keep_alive_decision(Req, [])).

%% --- peer/1 ---

peer_on_closed_socket_returns_undefined_test() ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, Server} = gen_tcp:accept(Listen, 1000),
    ok = gen_tcp:close(Server),
    ?assertEqual(undefined, roadrunner_conn:peer({gen_tcp, Server})),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(Listen).

%% `read_body/5` takes the framing; these cases describe a request.
read_body(Req, Buffered, Recv, MaxCL, TrailerLimits) ->
    roadrunner_conn:read_body(
        roadrunner_conn:body_framing(Req), Buffered, Recv, MaxCL, TrailerLimits
    ).

req_with_headers(Headers) ->
    #{
        method => ~"POST",
        target => ~"/",
        version => {1, 1},
        headers => Headers
    }.

req_v10(Headers) ->
    (req_with_headers(Headers))#{version => {1, 0}}.

%% Recv closure that yields the given chunks one per call, then
%% `{error, closed}` once exhausted. Backed by the process dictionary
%% so the same fun can drive multiple recv invocations.
chunked_recv(Chunks) ->
    Key = {?MODULE, chunked_recv, make_ref()},
    erlang:put(Key, Chunks),
    fun() ->
        case erlang:get(Key) of
            [Chunk | Rest] ->
                erlang:put(Key, Rest),
                {ok, Chunk};
            _ ->
                {error, closed}
        end
    end.

%% ======================================================================
%% resolve_handler/2 — dispatch tag → {ok, Mod, Bindings, Pipeline, State, Limits}
%% ======================================================================

resolve_handler_passes_pipeline_and_state_through_test() ->
    %% The handler-form dispatch tag just unpacks: the pre-baked
    %% pipeline fun comes back as the 4th element and the user's
    %% attached state as the 5th. Bindings is empty and there are no
    %% route limits (no router involved).
    Pipeline = fun some_mod:handle/1,
    State = #{role => admin},
    ?assertEqual(
        {ok, some_mod, #{}, Pipeline, State, undefined},
        roadrunner_conn:resolve_handler(
            {handler, some_mod, Pipeline, State}, dummy_req()
        )
    ).

resolve_handler_returns_undefined_state_for_stateless_handler_test() ->
    Pipeline = fun some_mod:handle/1,
    ?assertEqual(
        {ok, some_mod, #{}, Pipeline, undefined, undefined},
        roadrunner_conn:resolve_handler(
            {handler, some_mod, Pipeline, undefined}, dummy_req()
        )
    ).

resolve_handler_router_no_match_returns_not_found_test() ->
    Name = resolve_handler_router_no_match,
    persistent_term:put(
        {roadrunner_routes, Name},
        roadrunner_router:compile([{~"/known", some_mod}], [])
    ),
    try
        Req = #{method => ~"GET", target => ~"/missing"},
        ?assertEqual(not_found, roadrunner_conn:resolve_handler({router, Name}, Req))
    after
        persistent_term:erase({roadrunner_routes, Name})
    end.

resolve_handler_router_method_not_allowed_test() ->
    %% Path matches a method-restricted route but the verb doesn't:
    %% resolve_handler surfaces the 405 + Allow set for the conn loop.
    Name = resolve_handler_router_method_not_allowed,
    persistent_term:put(
        {roadrunner_routes, Name},
        roadrunner_router:compile(
            [#{path => ~"/known", handler => some_mod, methods => [~"POST"]}], []
        )
    ),
    try
        Req = #{method => ~"GET", target => ~"/known"},
        ?assertEqual(
            {method_not_allowed, [~"POST"]},
            roadrunner_conn:resolve_handler({router, Name}, Req)
        ),
        %% A method nobody knows is a 501, and only where the path is known.
        ?assertEqual(
            not_implemented,
            roadrunner_conn:resolve_handler({router, Name}, Req#{method => ~"FOOBAR"})
        ),
        ?assertEqual(
            not_found,
            roadrunner_conn:resolve_handler(
                {router, Name}, #{method => ~"FOOBAR", target => ~"/unknown"}
            )
        )
    after
        persistent_term:erase({roadrunner_routes, Name})
    end.

%% ======================================================================
%% body_cap/2, route_body_cap/3 — a route's own max_content_length
%% ======================================================================

body_cap_test() ->
    %% A route's own cap replaces the listener's, larger or smaller; a
    %% route without one, a 404 / 405 and a single handler keep the
    %% listener's.
    ?assertEqual(64, roadrunner_conn:body_cap({ok, m, #{}, p, s, 64}, 8)),
    ?assertEqual(2, roadrunner_conn:body_cap({ok, m, #{}, p, s, 2}, 8)),
    ?assertEqual(8, roadrunner_conn:body_cap({ok, m, #{}, p, s, undefined}, 8)),
    ?assertEqual(8, roadrunner_conn:body_cap(not_found, 8)),
    ?assertEqual(8, roadrunner_conn:body_cap({method_not_allowed, [~"GET"]}, 8)).

route_body_cap_test() ->
    Name = route_body_cap,
    persistent_term:put(
        {roadrunner_routes, Name},
        roadrunner_router:compile(
            [
                #{path => ~"/up", handler => up, methods => [~"POST"], max_content_length => 64},
                {~"/plain", plain}
            ],
            []
        )
    ),
    Cap = fun(Headers) -> roadrunner_conn:route_body_cap({router, Name}, Headers, 8) end,
    try
        %% The route of `:method` and `:path` (query stripped) sets the cap.
        ?assertEqual(64, Cap([{~":method", ~"POST"}, {~":path", ~"/up?x=1"}])),
        %% No cap on the route, another method, no route, or a field
        %% section without `:method` / `:path` (malformed; dispatch rejects
        %% it): the listener's.
        ?assertEqual(8, Cap([{~":method", ~"POST"}, {~":path", ~"/plain"}])),
        ?assertEqual(8, Cap([{~":method", ~"PUT"}, {~":path", ~"/up"}])),
        ?assertEqual(8, Cap([{~":method", ~"POST"}, {~":path", ~"/missing"}])),
        ?assertEqual(8, Cap([{~":path", ~"/up"}])),
        ?assertEqual(8, Cap([{~":method", ~"POST"}]))
    after
        persistent_term:erase({roadrunner_routes, Name})
    end,
    %% A single-handler listener has no routes.
    ?assertEqual(
        8,
        roadrunner_conn:route_body_cap(
            {handler, some_mod, fun some_mod:handle/1, undefined},
            [{~":method", ~"POST"}, {~":path", ~"/up"}],
            8
        )
    ),
    %% Routes gone with their listener: the listener's cap, as the stream
    %% worker refuses the request anyway.
    ?assertEqual(8, Cap([{~":method", ~"POST"}, {~":path", ~"/up"}])).

resolve_handler_after_the_listener_is_gone_test() ->
    ?assertEqual(
        listener_gone,
        roadrunner_conn:resolve_handler({router, resolve_gone}, #{
            method => ~"GET", target => ~"/"
        })
    ).

dummy_req() ->
    #{target => ~"/"}.

%% ======================================================================
%% End-to-end integration over a real TCP socket
%% ======================================================================

conn_serves_200_on_get_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_get, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_get)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_get) end, fun(Port) ->
            [
                {"GET request gets a 200 with the hello body", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    {match, _} = re:run(Reply, ~"Hello, roadrunner!"),
                    ok = gen_tcp:close(Sock)
                end},
                {"response auto-injects Date header per RFC 9110 §6.6.1", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    {match, _} = re:run(
                        Reply,
                        %% IMF-fixdate: e.g. "date: Sun, 06 Nov 1994 08:49:37 GMT"
                        "date: [A-Z][a-z]{2}, \\d{2} [A-Z][a-z]{2} \\d{4} "
                        "\\d{2}:\\d{2}:\\d{2} GMT",
                        []
                    ),
                    ok = gen_tcp:close(Sock)
                end}
            ]
        end}.

conn_handler_emitted_date_is_preserved_test_() ->
    %% When a handler explicitly sets `Date` (e.g. for replay or
    %% pre-recorded fixtures), the framework's auto-injection MUST
    %% NOT override it.
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_date, #{
                port => 0,
                routes => roadrunner_explicit_date_handler
            }),
            roadrunner_listener:port(conn_test_date)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_date) end, fun(Port) ->
            {"handler's explicit Date wins over auto-injection", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                {match, _} = re:run(
                    Reply,
                    "date: Sun, 06 Nov 1994 08:49:37 GMT",
                    []
                ),
                %% No second Date header — the auto-inject should have
                %% deferred to the handler's value.
                Lines = binary:split(Reply, ~"\r\n", [global]),
                DateCount = length([
                    L
                 || L <- Lines,
                    binary:match(L, ~"date:") =:= {0, 5} orelse
                        binary:match(L, ~"Date:") =:= {0, 5}
                ]),
                ?assertEqual(1, DateCount),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_serves_400_on_bad_request_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_bad, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_bad)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_bad) end, fun(Port) ->
            {"malformed request gets a 400", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Lowercase method violates our token grammar (uppercase only).
                ok = gen_tcp:send(Sock, ~"get / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 400 Bad Request", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_dispatches_to_custom_handler_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_custom, #{
                port => 0, routes => roadrunner_test_handler
            }),
            roadrunner_listener:port(conn_test_custom)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_custom) end, fun(Port) ->
            {"custom handler's response is sent on the wire", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 201 Created", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"custom handler response"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_handler_can_read_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_body, #{
                port => 0, routes => roadrunner_echo_body_handler
            }),
            roadrunner_listener:port(conn_test_body)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_body) end, fun(Port) ->
            {"handler reads request body via roadrunner_req:body/1", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello world"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_rejects_excessive_content_length_test_() ->
    {setup,
        fun() ->
            %% Configure a small max so the test is fast.
            {ok, _} = roadrunner_listener:start_link(conn_test_413, #{
                port => 0,
                max_content_length => 100,
                routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_413)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_413) end, fun(Port) ->
            {"Content-Length above the configured max returns 413", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Claim a body 10x the limit; we never have to actually send it.
                ok = gen_tcp:send(
                    Sock,
                    ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 413 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_rejects_malformed_content_length_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_bad_cl, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_bad_cl)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_bad_cl) end, fun(Port) ->
            {"non-integer Content-Length returns 400", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 400 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_decodes_chunked_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_chunked, #{
                port => 0, routes => roadrunner_echo_body_handler
            }),
            roadrunner_listener:port(conn_test_chunked)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_chunked) end, fun(Port) ->
            {"chunked body is decoded before reaching the handler", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ChunkedBody = ~"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                ok = gen_tcp:send(
                    Sock,
                    <<"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n",
                        ChunkedBody/binary>>
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_dispatches_via_router_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_routes, #{
                port => 0,
                routes => [
                    {~"/", roadrunner_hello_handler, undefined},
                    {~"/created", roadrunner_test_handler, undefined},
                    #{
                        path => ~"/post-only",
                        handler => roadrunner_test_handler,
                        methods => [~"POST"]
                    }
                ]
            }),
            roadrunner_listener:port(conn_test_routes)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_routes) end, fun(Port) ->
            [
                {"path / dispatches to roadrunner_hello_handler", fun() ->
                    assert_status(Port, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n", 200)
                end},
                {"path /created dispatches to roadrunner_test_handler", fun() ->
                    assert_status(Port, ~"GET /created HTTP/1.1\r\nHost: x\r\n\r\n", 201)
                end},
                {"unknown path returns 404", fun() ->
                    assert_status(Port, ~"GET /missing HTTP/1.1\r\nHost: x\r\n\r\n", 404)
                end},
                {"disallowed method on a matched path returns 405", fun() ->
                    assert_status(Port, ~"GET /post-only HTTP/1.1\r\nHost: x\r\n\r\n", 405)
                end}
            ]
        end}.

conn_passes_bindings_to_handler_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_bindings, #{
                port => 0,
                routes => [{~"/users/:id", roadrunner_bindings_handler, undefined}]
            }),
            roadrunner_listener:port(conn_test_bindings)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_bindings) end, fun(Port) ->
            {"handler reads :id from roadrunner_req:bindings/1", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET /users/42 HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"id=42"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_request_timeout_returns_408_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_timeout, #{
                port => 0,
                request_timeout => 100,
                routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_timeout)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_timeout) end, fun(Port) ->
            {"silent client gets 408 after request_timeout", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Send nothing; wait for the server's deadline.
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 408 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_request_timeout_during_body_returns_408_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_timeout_body, #{
                port => 0,
                request_timeout => 200,
                routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(conn_test_timeout_body)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_timeout_body) end, fun(Port) ->
            {"client that stops mid-body gets 408", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Full headers, no body — server reads body up to
                %% Content-Length and times out waiting.
                ok = gen_tcp:send(
                    Sock,
                    ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 408 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_websocket_echo_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"WebSocket upgrade + text echo + clean close", fun() ->
            Sock = ws_handshake(Port),
            send_text_frame(Sock, ~"Hi"),
            {ok, Echo} = gen_tcp:recv(Sock, 4, 1000),
            ?assertEqual(<<16#81, 16#02, "Hi">>, Echo),
            send_close_frame(Sock),
            {ok, CloseEcho} = gen_tcp:recv(Sock, 2, 1000),
            ?assertEqual(<<16#88, 16#00>>, CloseEcho),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_ping_pong_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"server replies pong with same payload as the client ping", fun() ->
            Sock = ws_handshake(Port),
            Mask = <<9, 8, 7, 6>>,
            Masked = mask_test_payload(~"abc", Mask),
            ok = gen_tcp:send(Sock, <<16#89, 16#83, Mask/binary, Masked/binary>>),
            {ok, Pong} = gen_tcp:recv(Sock, 5, 1000),
            ?assertEqual(<<16#8a, 16#03, "abc">>, Pong),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_binary_no_reply_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"binary frame yields no reply ({ok, _}); next text still echoes", fun() ->
            Sock = ws_handshake(Port),
            Mask = <<1, 2, 3, 4>>,
            BinMasked = mask_test_payload(<<7, 8>>, Mask),
            ok = gen_tcp:send(Sock, <<16#82, 16#82, Mask/binary, BinMasked/binary>>),
            send_text_frame(Sock, ~"hi"),
            {ok, Echo} = gen_tcp:recv(Sock, 4, 1000),
            ?assertEqual(<<16#81, 16#02, "hi">>, Echo),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_handler_close_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"handler returning {close, _} closes the connection", fun() ->
            Sock = ws_handshake(Port),
            send_text_frame(Sock, ~"stop"),
            {ok, CloseEcho} = gen_tcp:recv(Sock, 2, 1000),
            ?assertEqual(<<16#88, 16#00>>, CloseEcho),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_pong_silently_handled_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"client pong is silently dropped; subsequent text still echoes", fun() ->
            Sock = ws_handshake(Port),
            Mask = <<5, 6, 7, 8>>,
            PongMasked = mask_test_payload(~"x", Mask),
            %% pong frame from client (opcode 0xA = 10)
            ok = gen_tcp:send(Sock, <<16#8a, 16#81, Mask/binary, PongMasked/binary>>),
            send_text_frame(Sock, ~"hi"),
            {ok, Echo} = gen_tcp:recv(Sock, 4, 1000),
            ?assertEqual(<<16#81, 16#02, "hi">>, Echo),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_bad_frame_closes_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"frame with RSV bit set closes with a 1002 protocol-error frame", fun() ->
            Sock = ws_handshake(Port),
            %% byte1 = 0xc1: FIN=1, RSV1=1, opcode=text — RSV1 forbidden.
            ok = gen_tcp:send(Sock, <<16#c1, 16#80, 1, 2, 3, 4>>),
            %% RFC 6455 §5.5.1: a 1002 Close frame, then the TCP close.
            ?assertEqual({ok, <<16#88, 2, 1002:16>>}, gen_tcp:recv(Sock, 0, 1000)),
            ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 1000)),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_unmasked_frame_closes_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"RFC 6455 §5.1: client MUST mask frames; server closes with 1002 on unmasked", fun() ->
            Sock = ws_handshake(Port),
            %% byte1 = 0x81 (FIN+text), byte2 = 0x05 (mask=0, len=5), then
            %% raw payload. Server rejects with a 1002 Close, then closes.
            ok = gen_tcp:send(Sock, <<16#81, 16#05, "hello">>),
            ?assertEqual({ok, <<16#88, 2, 1002:16>>}, gen_tcp:recv(Sock, 0, 1000)),
            ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 1000)),
            ok = gen_tcp:close(Sock)
        end}
    end}.

conn_websocket_client_disconnect_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"client closing the TCP socket exits the ws loop cleanly", fun() ->
            %% Connect, handshake, then disconnect without sending a frame —
            %% the server's recv returns {error, closed} and ws_loop ends.
            Sock = ws_handshake(Port),
            ok = gen_tcp:close(Sock),
            %% Give the server a beat to process the FIN.
            timer:sleep(50)
        end}
    end}.

conn_websocket_bad_handshake_returns_400_test_() ->
    {setup, fun ws_setup/0, fun ws_cleanup/1, fun(Port) ->
        {"upgrade missing Sec-WebSocket-Key falls back to 400", fun() ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
            ),
            ok = gen_tcp:send(
                Sock,
                ~"GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
            ),
            Reply = recv_until_closed(Sock),
            ?assertMatch(<<"HTTP/1.1 400 ", _/binary>>, Reply),
            ok = gen_tcp:close(Sock)
        end}
    end}.

%% --- WebSocket helpers ---

ws_setup() ->
    {ok, _} = roadrunner_listener:start_link(conn_test_ws, #{
        port => 0, routes => roadrunner_ws_upgrade_handler
    }),
    roadrunner_listener:port(conn_test_ws).

ws_cleanup(_) ->
    ok = roadrunner_listener:stop(conn_test_ws).

ws_handshake(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(
        Sock,
        ~"GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ),
    _ = recv_until(Sock, ~"\r\n\r\n"),
    Sock.

send_text_frame(Sock, Payload) ->
    Mask = <<1, 2, 3, 4>>,
    Masked = mask_test_payload(Payload, Mask),
    Len = byte_size(Payload),
    ok = gen_tcp:send(Sock, <<16#81, 1:1, Len:7, Mask/binary, Masked/binary>>).

send_close_frame(Sock) ->
    ok = gen_tcp:send(Sock, <<16#88, 16#80, 1, 2, 3, 4>>).

mask_test_payload(Payload, MaskKey) ->
    list_to_binary([
        B bxor binary:at(MaskKey, I rem 4)
     || {I, B} <- lists:enumerate(0, binary_to_list(Payload))
    ]).

recv_until(Sock, Marker) ->
    recv_until(Sock, Marker, <<>>).

recv_until(Sock, Marker, Acc) ->
    case binary:match(Acc, Marker) of
        nomatch ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 1000),
            recv_until(Sock, Marker, <<Acc/binary, Data/binary>>);
        _ ->
            Acc
    end.

%% --- chunked-stream empty-data special case ---

conn_streams_empty_send_nofin_emits_nothing_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_empty_send, #{
                port => 0, routes => roadrunner_empty_send_handler
            }),
            roadrunner_listener:port(conn_test_empty_send)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_empty_send) end, fun(Port) ->
            [
                {"empty Send(_, nofin) does not emit a stray 0-chunk terminator", fun() ->
                    %% Handler does Send(<<>>, nofin) then Send(<<"hi">>, fin).
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                    ?assertEqual(~"2\r\nhi\r\n0\r\n\r\n", Body),
                    ok = gen_tcp:close(Sock)
                end},
                {"empty Send(_, fin) emits just the terminator (no leading chunk)", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET /fin-empty HTTP/1.1\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                    %% Body: "2\r\nhi\r\n0\r\n\r\n" — chunk for "hi"
                    %% then terminator with no extra empty chunk.
                    ?assertEqual(~"2\r\nhi\r\n0\r\n\r\n", Body),
                    ok = gen_tcp:close(Sock)
                end},
                {"a stream fun that returns without fin gets the terminator", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET /unfinished HTTP/1.1\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                    ?assertEqual(~"2\r\nhi\r\n0\r\n\r\n", Body),
                    ok = gen_tcp:close(Sock)
                end}
            ]
        end}.

conn_pipelined_get_does_not_leak_next_request_as_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_pipe, #{
                port => 0, routes => roadrunner_echo_body_handler
            }),
            roadrunner_listener:port(conn_test_pipe)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_pipe) end, fun(Port) ->
            {"GET with no framing must not see the next pipelined request as body", fun() ->
                %% Two GETs back-to-back. The first has no Content-Length
                %% / Transfer-Encoding so its body is zero per RFC 7230
                %% §3.3.3. Previously the conn returned the buffered
                %% bytes (which were the second request) as body, and
                %% the echo handler would echo those bytes — leaking
                %% one request's bytes into another's response.
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "POST /echo HTTP/1.1\r\nHost: x\r\n\r\n",
                        "GET /next HTTP/1.1\r\nHost: x\r\n\r\n"
                    >>
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                %% Body must be empty — the second request's bytes must
                %% not leak into the response.
                ?assertEqual(<<>>, Body),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_loop_empty_push_emits_nothing_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_empty_push, #{
                port => 0, routes => roadrunner_empty_push_handler
            }),
            roadrunner_listener:port(conn_test_empty_push)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_empty_push) end, fun(Port) ->
            {"empty Push(<<>>) is a no-op — does not emit the chunk terminator", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                wait_registered(roadrunner_empty_push_test_conn),
                roadrunner_empty_push_test_conn ! empty_push,
                roadrunner_empty_push_test_conn ! {push, ~"hello"},
                roadrunner_empty_push_test_conn ! stop,
                Reply = recv_until_closed(Sock),
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                %% A loop response always closes, so the server must signal it
                %% (RFC 9112 §9.6) so a proxy stops reusing the connection.
                ?assertNotEqual(nomatch, binary:match(Reply, ~"\r\nconnection: close\r\n")),
                %% Empty push is no-op; only "hello" chunk + terminator.
                ?assertEqual(~"5\r\nhello\r\n0\r\n\r\n", Body),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_trailer_with_crlf_in_value_crashes_test_() ->
    {setup,
        fun() ->
            ok = logger:set_primary_config(level, none),
            {ok, _} = roadrunner_listener:start_link(conn_test_trailer_inject, #{
                port => 0, routes => roadrunner_evil_trailers_handler
            }),
            roadrunner_listener:port(conn_test_trailer_inject)
        end,
        fun(_) ->
            ok = roadrunner_listener:stop(conn_test_trailer_inject),
            ok = logger:set_primary_config(level, notice)
        end,
        fun(Port) ->
            {"trailer with CRLF in value triggers header_injection crash → 500", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                %% The handler started streaming (so headers are already
                %% on the wire as 200). The trailer crash happens during
                %% the size-0 chunk write — the wire output gets cut off
                %% before the malicious bytes reach the client.
                Lower = string:lowercase(Reply),
                ?assertEqual(
                    nomatch,
                    binary:match(Lower, ~"injected: yes")
                ),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_streams_chunked_with_trailers_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_trailers, #{
                port => 0, routes => roadrunner_trailers_handler
            }),
            roadrunner_listener:port(conn_test_trailers)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_trailers) end, fun(Port) ->
            {"chunked response emits trailer headers after the 0-chunk", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"transfer-encoding: chunked", [caseless]),
                {match, _} = re:run(Reply, ~"trailer: x-trailer-one", [caseless]),
                %% After the size-0 chunk we expect the trailer headers
                %% before the final blank line.
                {match, _} = re:run(Reply, ~"\r\n0\r\nx-trailer-one: alpha\r\n"),
                {match, _} = re:run(Reply, ~"x-trailer-two: beta\r\n\r\n"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_streams_chunked_response_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_stream, #{
                port => 0, routes => roadrunner_stream_handler
            }),
            roadrunner_listener:port(conn_test_stream)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_stream) end, fun(Port) ->
            {"streaming handler delivers a chunked 200 response", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"transfer-encoding: chunked", [caseless]),
                %% A stream response always closes, so the server must say so
                %% (RFC 9112 §9.6) or a proxy will try to reuse the connection.
                ?assertNotEqual(nomatch, binary:match(Reply, ~"\r\nconnection: close\r\n")),
                %% The chunk framing should land "hello world" in the body.
                {match, _} = re:run(Reply, ~"hello"),
                {match, _} = re:run(Reply, ~"world"),
                %% Final size-0 terminator chunk.
                {match, _} = re:run(Reply, ~"\r\n0\r\n\r\n"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_keep_alive_serves_two_requests_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_ka, #{
                port => 0, routes => roadrunner_keepalive_handler
            }),
            roadrunner_listener:port(conn_test_ka)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_ka) end, fun(Port) ->
            {"two HTTP/1.1 requests on the same connection both get served", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                Reply1 = send_and_recv(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
                Reply2 = send_and_recv(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
                %% Below the ceiling the connection is reused, so neither
                %% response should carry `Connection: close`.
                ?assertEqual(nomatch, binary:match(Reply1, ~"\r\nconnection: close\r\n")),
                ?assertEqual(nomatch, binary:match(Reply2, ~"\r\nconnection: close\r\n")),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_keep_alive_count_limit_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_ka_max, #{
                port => 0,
                routes => roadrunner_keepalive_handler,
                max_keep_alive_requests => 1
            }),
            roadrunner_listener:port(conn_test_ka_max)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_ka_max) end, fun(Port) ->
            {"max_keep_alive_requests=1 sends Connection: close then closes", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                %% `recv_until_closed/1` returns only once the socket is closed,
                %% so reaching this line already proves the server closed.
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                %% RFC 9112 §9.6: the ceiling-tripping response MUST tell the
                %% client we are closing, so a fronting proxy stops reusing it.
                ?assertNotEqual(nomatch, binary:match(Reply, ~"\r\nconnection: close\r\n")),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_http10_default_close_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_ka_10, #{
                port => 0, routes => roadrunner_keepalive_handler
            }),
            roadrunner_listener:port(conn_test_ka_10)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_ka_10) end, fun(Port) ->
            [
                {"HTTP/1.0 default-closes even when handler omits Connection: close", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.0\r\nHost: x\r\n\r\n"),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    ok = gen_tcp:close(Sock)
                end},
                {"HTTP/1.0 with Connection: keep-alive serves two requests on one conn", fun() ->
                    %% RFC 7230 §6.1: HTTP/1.0 default is close, but
                    %% `Connection: keep-alive` from the client opts in.
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(
                        Sock,
                        ~"GET / HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n"
                    ),
                    First = recv_response_with_body(Sock, 7),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, First),
                    %% Conn must still be alive — send a second request.
                    ok = gen_tcp:send(
                        Sock,
                        ~"GET / HTTP/1.0\r\nHost: x\r\nConnection: close\r\n\r\n"
                    ),
                    Second = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Second),
                    ok = gen_tcp:close(Sock)
                end}
            ]
        end}.

conn_http11_explicit_close_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_ka_close, #{
                port => 0, routes => roadrunner_keepalive_handler
            }),
            roadrunner_listener:port(conn_test_ka_close)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_ka_close) end, fun(Port) ->
            {"HTTP/1.1 with Connection: close in request closes after response", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

send_and_recv(Sock, Request) ->
    ok = gen_tcp:send(Sock, Request),
    {ok, Data} = gen_tcp:recv(Sock, 0, 1000),
    Data.

conn_handler_crash_returns_500_test_() ->
    {setup,
        fun() ->
            %% Silence the expected logger:error/1 call so the test output
            %% stays clean.
            ok = logger:set_primary_config(level, none),
            {ok, _} = roadrunner_listener:start_link(conn_test_crash, #{
                port => 0, routes => roadrunner_crashing_handler
            }),
            roadrunner_listener:port(conn_test_crash)
        end,
        fun(_) ->
            ok = roadrunner_listener:stop(conn_test_crash),
            ok = logger:set_primary_config(level, notice)
        end,
        fun(Port) ->
            {"crashing handler returns 500 instead of dropping the connection", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 500 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

%% --- in-flight slot accounting ---

%% `refuse` is the default shape and must stay a pure counters path: no
%% queue process, no messages, and the same false the conn loops already
%% turn into REFUSED_STREAM / H3_REQUEST_REJECTED.
slot_refuse_mode_is_pure_counters_test() ->
    Counter = counters:new(1, [write_concurrency]),
    Cell = atomics:new(1, []),
    ?assert(roadrunner_conn:acquire_request_slot(1, Counter, Cell, refuse, s1)),
    ?assertNot(roadrunner_conn:acquire_request_slot(1, Counter, Cell, refuse, s2)),
    ok = roadrunner_conn:cancel_slot_wait(refuse, s2),
    ok = roadrunner_conn:release_request_slot(1, Counter, Cell, refuse),
    ?assertEqual(0, counters:get(Counter, 1)),
    %% `infinity` short-circuits both directions.
    ?assert(roadrunner_conn:acquire_request_slot(infinity, Counter, undefined, refuse, s3)),
    ok = roadrunner_conn:release_request_slot(infinity, Counter, undefined, refuse),
    ?assertEqual(0, counters:get(Counter, 1)).

%% `shed` is the same counters path with a different answer at the
%% ceiling: the `Retry-After` seconds the caller sends with its 503. Nothing
%% parks, so withdrawing and releasing never message anyone.
slot_shed_mode_answers_with_its_retry_after_test() ->
    Counter = counters:new(1, [write_concurrency]),
    Cell = atomics:new(1, []),
    Shed = {shed, 7},
    ?assert(roadrunner_conn:acquire_request_slot(1, Counter, Cell, Shed, s1)),
    ?assertEqual({shed, 7}, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Shed, s2)),
    ?assertEqual(1, counters:get(Counter, 1)),
    ok = roadrunner_conn:cancel_slot_wait(Shed, s2),
    ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Shed),
    ?assertEqual(0, counters:get(Counter, 1)).

slot_release_many_test() ->
    Counter = counters:new(1, [write_concurrency]),
    Cell = atomics:new(1, []),
    true = roadrunner_conn:acquire_request_slot(3, Counter, Cell, refuse, a),
    true = roadrunner_conn:acquire_request_slot(3, Counter, Cell, refuse, b),
    ok = roadrunner_conn:release_request_slots(3, Counter, 0, refuse),
    ?assertEqual(2, counters:get(Counter, 1)),
    ok = roadrunner_conn:release_request_slots(infinity, Counter, 2, refuse),
    ?assertEqual(2, counters:get(Counter, 1)),
    ok = roadrunner_conn:release_request_slots(3, Counter, 2, refuse),
    ?assertEqual(0, counters:get(Counter, 1)).

%% In queue mode an over-ceiling acquire parks instead of refusing, and
%% the release wakes it. `{spawn, _}` because the grant lands in this
%% process's mailbox.
slot_queue_mode_parks_and_wakes_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 8, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 8},
        ?assert(roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, s1)),
        ?assertEqual(queued, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, s2)),
        ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Overload),
        Outcome =
            receive
                {roadrunner_slot, s2, O} -> O
            after 2000 -> never_granted
            end,
        ?assertEqual(granted, Outcome)
    end}.

%% A release with nobody parked must not send a message; the atomic guard
%% is what keeps queue mode off the hot path.
slot_queue_mode_release_without_waiters_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 8, high),
        Overload = {queue, Pid, roadrunner_overload_queue:waiters_ref(Pid), 5000, 8},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, s1),
        ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Overload),
        ok = roadrunner_conn:release_request_slots(1, Counter, 0, Overload),
        ?assertEqual(0, counters:get(Counter, 1)),
        ?assert(is_process_alive(Pid))
    end}.

slot_queue_mode_cancel_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 8, high),
        Overload = {queue, Pid, roadrunner_overload_queue:waiters_ref(Pid), 5000, 8},
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, s1),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, s2),
        %% Wait for the park to land before cancelling. A cancel that
        %% races an in-flight grant is legal and the caller has to give
        %% that slot back, but this test is about the ordered case.
        ?assert(until(fun() -> roadrunner_overload_queue:waiting(Waiters) end)),
        ok = roadrunner_conn:cancel_slot_wait(Overload, s2),
        ?assert(until(fun() -> not roadrunner_overload_queue:waiting(Waiters) end)),
        ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Overload),
        %% Withdrawn before the slot freed, so no grant arrives.
        Got =
            receive
                {roadrunner_slot, s2, O} -> O
            after 200 -> nothing
            end,
        ?assertEqual(nothing, Got)
    end}.

%% Queue mode is first in, first out: while a request is parked, a new one
%% parks behind it, even when a slot has freed and the queue process has not
%% handed it on yet. Suspending that process stands in for a busy server
%% where it waits for its turn to run.
slot_queue_mode_late_request_waits_behind_a_parked_one_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 8, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 8},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, first),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, second),
        ?assert(until(fun() -> roadrunner_overload_queue:waiting(Waiters) end)),
        ok = sys:suspend(Pid),
        ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Overload),
        %% The slot is free, but `second` asked for it first.
        ?assertEqual(
            queued, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, third)
        ),
        ok = sys:resume(Pid),
        ?assertEqual(granted, slot_outcome(second, 2000)),
        ?assertEqual(nothing, slot_outcome(third, 200))
    end}.

%% A park still on its way to the queue process counts too: with that
%% process behind on its mailbox (suspended here), a request that comes
%% after it waits behind it even with a slot free.
slot_queue_mode_park_on_its_way_holds_back_a_later_request_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 8, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 8},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, first),
        ok = sys:suspend(Pid),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, second),
        ok = roadrunner_conn:release_request_slot(1, Counter, Cell, Overload),
        ?assertEqual(
            queued, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, third)
        ),
        ok = sys:resume(Pid),
        ?assertEqual(granted, slot_outcome(second, 2000)),
        ?assertEqual(nothing, slot_outcome(third, 200))
    end}.

%% A full queue with a slot free still parks the request, so the queue
%% process hears of the slot and hands it to the oldest. The slot freed
%% here without a wake-up, as when a release and the queue process both
%% failed to take it at once.
slot_queue_mode_full_queue_with_a_free_slot_parks_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 1, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 1},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, first),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, second),
        _ = roadrunner_overload_queue:waiters_ref(Pid),
        ok = atomics:sub(Cell, 1, 1),
        ok = counters:sub(Counter, 1, 1),
        ?assertEqual(
            queued, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, third)
        ),
        ?assertEqual(granted, slot_outcome(second, 2000)),
        ?assertEqual(nothing, slot_outcome(third, 200))
    end}.

%% A request that found nobody parked can race a park that fills the queue:
%% its attempt and the queue process's attempt for the oldest both fail on
%% each other's add, and it reads the queue process's add as every slot
%% taken. It is refused, and it wakes the queue process, so the slot both
%% let go of goes to the oldest. The slot frees here without a wake-up,
%% as one the queue process already took, the queue process is suspended
%% as if mid-race, and this test's add stands in for its own.
slot_queue_mode_raced_refusal_wakes_the_queue_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 1, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 1},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, first),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, second),
        _ = roadrunner_overload_queue:waiters_ref(Pid),
        ok = atomics:sub(Cell, 1, 1),
        ok = counters:sub(Counter, 1, 1),
        ok = sys:suspend(Pid),
        ok = counters:add(Counter, 1, 1),
        ?assertEqual(
            false, roadrunner_conn:take_request_slot(1, Counter, Cell, Overload, third)
        ),
        ok = counters:sub(Counter, 1, 1),
        ok = sys:resume(Pid),
        ?assertEqual(granted, slot_outcome(second, 2000))
    end}.

%% A request that finds `max_queued` parked and every slot taken is
%% refused by its own connection, without a message to the queue process,
%% so a flood over the queue never keeps that process busy.
slot_queue_mode_full_queue_refuses_without_a_message_test_() ->
    {spawn, fun() ->
        Counter = counters:new(1, [write_concurrency]),
        Cell = atomics:new(1, []),
        {ok, Pid} = roadrunner_overload_queue:start_link(1, Counter, 1, high),
        Waiters = roadrunner_overload_queue:waiters_ref(Pid),
        Overload = {queue, Pid, Waiters, 5000, 1},
        true = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, first),
        queued = roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, second),
        ?assert(until(fun() -> roadrunner_overload_queue:waiting(Waiters) end)),
        ok = sys:suspend(Pid),
        ?assertEqual(
            false, roadrunner_conn:acquire_request_slot(1, Counter, Cell, Overload, third)
        ),
        ?assertEqual({message_queue_len, 0}, erlang:process_info(Pid, message_queue_len)),
        ok = sys:resume(Pid)
    end}.

slot_outcome(Token, Ms) ->
    receive
        {roadrunner_slot, Token, Outcome} -> Outcome
    after Ms -> nothing
    end.

until(Fun) ->
    until(Fun, 200).

until(_Fun, 0) ->
    false;
until(Fun, N) ->
    case Fun() of
        true ->
            true;
        false ->
            receive
            after 5 -> ok
            end,
            until(Fun, N - 1)
    end.

%% --- make_recv/4 — pure unit tests ---

%% A queued drain is reported before the socket is touched, and ONLY the
%% drain is taken. `manual` body buffering runs these reads from inside
%% the handler, so anything else in the mailbox belongs to the handler
%% (a `{loop, ...}` response's pushes, say) and has to survive the check.
%% Runs in its own process: the test drives its own mailbox.
make_recv_reports_drain_and_spares_other_messages_test_() ->
    {spawn, fun() ->
        Deadline = erlang:monotonic_time(millisecond) + 5000,
        %% The socket is never read — the drain short-circuits ahead of it.
        Recv = roadrunner_conn:make_recv({fake, self()}, Deadline, 0, {0, 0}),
        self() ! {push, ~"for the handler"},
        self() ! {roadrunner_drain, infinity},
        ?assertEqual({error, drained}, Recv()),
        Survived =
            receive
                {push, Bytes} -> Bytes
            after 0 -> none
            end,
        ?assertEqual(~"for the handler", Survived),
        Leftover =
            receive
                {roadrunner_drain, _} -> drain
            after 0 -> none
            end,
        ?assertEqual(none, Leftover)
    end}.

%% With the socket armed (`armed/1`), body reads come from the mailbox:
%% data, a close and an error as the transport's messages, the passive
%% message arming it again, a drain at once, the deadline as a timeout.
%% Other messages stay for the handler. Each case runs in its own
%% process: the test drives its own mailbox.
make_recv_armed_reads_socket_messages_test_() ->
    Far = fun() -> erlang:monotonic_time(millisecond) + 5000 end,
    Armed = fun(Deadline, MinRate) ->
        ok = roadrunner_conn:armed(4),
        roadrunner_conn:make_recv({fake, self()}, Deadline, MinRate, {0, 0})
    end,
    [
        {spawn, fun() ->
            %% The bytes come only once the socket is armed again.
            Recv = Armed(Far(), 0),
            self() ! {push, ~"for the handler"},
            self() ! {roadrunner_fake_passive, fake},
            _ = erlang:send_after(50, self(), {roadrunner_fake_data, fake, ~"body"}),
            ?assertEqual({ok, ~"body"}, Recv()),
            ?assertEqual(
                [{active, 4}],
                receive
                    {roadrunner_fake_setopts, _, Opts} -> Opts
                after 0 -> none
                end
            ),
            ?assertEqual(
                ~"for the handler",
                receive
                    {push, B} -> B
                after 0 -> none
                end
            )
        end},
        {spawn, fun() ->
            Recv = Armed(Far(), 0),
            self() ! {roadrunner_fake_closed, fake},
            ?assertEqual({error, closed}, Recv())
        end},
        {spawn, fun() ->
            Recv = Armed(Far(), 0),
            self() ! {roadrunner_fake_error, fake, econnreset},
            ?assertEqual({error, econnreset}, Recv())
        end},
        {spawn, fun() ->
            Recv = Armed(Far(), 0),
            self() ! {roadrunner_drain, infinity},
            ?assertEqual({error, drained}, Recv())
        end},
        {spawn, fun() ->
            %% The client stays silent until the deadline, which passes while
            %% the read waits.
            Deadline = erlang:monotonic_time(millisecond) + 20,
            Recv = Armed(Deadline, 0),
            ?assertEqual({error, request_timeout}, Recv()),
            ?assert(erlang:monotonic_time(millisecond) >= Deadline)
        end},
        {spawn, fun() ->
            %% A passive message on a socket that is gone.
            Dead = spawn(fun() -> ok end),
            Ref = monitor(process, Dead),
            receive
                {'DOWN', Ref, process, Dead, _} -> ok
            end,
            ok = roadrunner_conn:armed(4),
            Recv = roadrunner_conn:make_recv({fake, Dead}, Far(), 0, {0, 0}),
            self() ! {roadrunner_fake_passive, fake},
            ?assertEqual({error, einval}, Recv())
        end}
    ].

%% How long a silent client is waited for, with a minimum of 100 bytes a
%% second: 10 s for the body's first byte, whatever its head's size, then as
%% long as all bytes of the request average the minimum, at least 1 s. The
%% wait for the first byte is not part of that. The time waited so far is set
%% by the test, in the counter the reads share.
make_recv_waits_longer_for_the_first_body_byte_test_() ->
    Read = fun(Sent, WaitedMs) ->
        ok = roadrunner_conn:armed(4),
        Recv = roadrunner_conn:make_recv({fake, self()}, infinity, 100, Sent),
        Counter = atomics:new(2, [{signed, false}]),
        ok = atomics:put(Counter, 1, element(1, Sent)),
        ok = atomics:put(Counter, 2, WaitedMs * 1000),
        _ = put({roadrunner_conn, recv_bytes}, Counter),
        {Recv, Counter}
    end,
    %% A read that may go on takes the bytes that come behind the first tick
    %% of silence; the others end at that tick.
    Result = fun(Sent, WaitedMs) ->
        {Recv, _Counter} = Read(Sent, WaitedMs),
        _ = erlang:send_after(300, self(), {roadrunner_fake_data, fake, ~"body"}),
        Recv()
    end,
    [
        {spawn, fun() -> ?assertEqual(Expected, Result(Sent, WaitedMs)) end}
     || {Sent, WaitedMs, Expected} <- [
            {{60, 0}, 0, {ok, ~"body"}},
            {{60, 0}, 9000, {ok, ~"body"}},
            {{60, 0}, 10000, {error, request_timeout}},
            {{5000, 0}, 10000, {error, request_timeout}},
            {{60, 1}, 0, {ok, ~"body"}},
            {{60, 1}, 1000, {error, slow_client}},
            {{500, 1}, 1000, {ok, ~"body"}},
            {{500, 1}, 5000, {error, slow_client}}
        ]
    ] ++
        [
            {spawn, fun() ->
                %% The first byte ends its wait, and the next one starts at 0.
                {Recv, Counter} = Read({60, 0}, 9000),
                self() ! {roadrunner_fake_data, fake, ~"b"},
                ?assertEqual({ok, ~"b"}, Recv()),
                ?assertEqual({61, 0}, {atomics:get(Counter, 1), atomics:get(Counter, 2)}),
                ok = atomics:put(Counter, 2, 1000_000),
                ?assertEqual({error, slow_client}, Recv())
            end},
            {spawn, fun() ->
                %% Without a minimum rate only the deadline ends the wait.
                ok = roadrunner_conn:armed(4),
                Recv = roadrunner_conn:make_recv({fake, self()}, infinity, 0, {60, 0}),
                _ = erlang:send_after(50, self(), {roadrunner_fake_data, fake, ~"body"}),
                ?assertEqual({ok, ~"body"}, Recv())
            end}
        ].

%% The deadline passes while the reader waits for its turn, in a tick that began before it.
%% What came by then is taken with one last read. With a real socket, whose driver ends the
%% tick, and not the reader's own clock.
make_recv_reads_once_after_a_late_turn_test_() ->
    [
        {spawn, fun() -> ?assertEqual(Expected, read_after_a_late_turn(MinRate, Meanwhile)) end}
     || MinRate <- [0, 100],
        {Meanwhile, Expected} <- [
            {fun(Client) -> gen_tcp:send(Client, ~"rest") end, {ok, ~"rest"}},
            {fun(_Client) -> ok end, {error, request_timeout}},
            {fun(Client) -> gen_tcp:close(Client) end, {error, closed}}
        ]
    ].

%% The reader stands still from a tick that began in time until the deadline has passed. On
%% a machine that was too slow for that another one begins.
read_after_a_late_turn(MinRate, Meanwhile) ->
    {Client, Sock} = tcp_pair(),
    Deadline = erlang:monotonic_time(millisecond) + 400,
    {Reader, Monitor} = spawn_monitor(fun() ->
        Recv = roadrunner_conn:make_recv({gen_tcp, Sock}, Deadline, MinRate, {60, 1}),
        exit({read, Recv()})
    end),
    Read =
        case waits_in_a_read(Reader) andalso stands_still(Reader) of
            true ->
                %% The driver says when the tick is over.
                InTime =
                    erlang:monotonic_time(millisecond) < Deadline - 100 andalso
                        until(fun() -> message_queue(Reader) > 0 end),
                ok = until_after(Deadline),
                ok = Meanwhile(Client),
                true = erlang:resume_process(Reader),
                receive
                    {'DOWN', Monitor, process, Reader, {read, Result}} when InTime -> Result;
                    {'DOWN', Monitor, process, Reader, _} -> too_late
                end;
            false ->
                too_late
        end,
    [ok = gen_tcp:close(S) || S <- [Client, Sock]],
    case Read of
        too_late -> read_after_a_late_turn(MinRate, Meanwhile);
        _ -> Read
    end.

tcp_pair() ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {ok, Sock} = gen_tcp:accept(Listen),
    ok = gen_tcp:close(Listen),
    {Client, Sock}.

waits_in_a_read(Reader) ->
    case erlang:process_info(Reader, [status, current_stacktrace]) of
        undefined ->
            false;
        [{status, waiting}, {current_stacktrace, [{prim_inet, _, _, _} | _]}] ->
            true;
        _NotYet ->
            ok = until_after(erlang:monotonic_time(millisecond)),
            waits_in_a_read(Reader)
    end.

stands_still(Reader) ->
    try
        erlang:suspend_process(Reader)
    catch
        error:badarg -> false
    end.

message_queue(Pid) ->
    {message_queue_len, Length} = erlang:process_info(Pid, message_queue_len),
    Length.

until_after(Time) ->
    case erlang:monotonic_time(millisecond) > Time of
        true ->
            ok;
        false ->
            receive
            after 5 -> until_after(Time)
            end
    end.

%% An HTTP/1.1 manual-mode reader keeps its deadline: one already passed
%% is moved by `set_body_timeout/2` (here to never) before the read, which
%% then takes the body. Its own process: it drives its own mailbox.
h1_reader_set_body_timeout_test_() ->
    {spawn, fun() ->
        Req = #{body_reader => h1_reader()},
        Req1 = roadrunner_req:set_body_timeout(infinity, Req),
        self() ! {roadrunner_fake_data, fake, ~"body"},
        {ok, Body, _} = roadrunner_req:read_body(Req1),
        ?assertEqual(~"body", iolist_to_binary(Body))
    end}.

%% A read that fails ends the body, on HTTP/1.1 too: a later one fails the
%% same way, whatever arrived since, and the connection does not drain it.
h1_failed_read_ends_the_body_test_() ->
    {spawn, fun() ->
        Reader = h1_reader(),
        ok = roadrunner_conn:own_reader(Reader),
        Req = #{body_reader => Reader},
        ?assertEqual({error, request_timeout}, roadrunner_req:read_body(Req)),
        ?assertEqual({error, request_timeout}, roadrunner_req:read_body(Req)),
        self() ! {roadrunner_fake_data, fake, ~"body"},
        ?assertEqual(
            {error, request_timeout},
            roadrunner_req:read_body(roadrunner_req:set_body_timeout(infinity, Req))
        ),
        ?assert(roadrunner_conn:closes_after(Reader)),
        ?assertEqual({error, request_timeout}, roadrunner_conn:latest_reader(Reader)),
        %% The failure is this body's alone.
        Next = h1_reader(),
        ok = roadrunner_conn:own_reader(Next),
        ?assertNot(roadrunner_conn:closes_after(Reader)),
        ?assertEqual({ok, Next}, roadrunner_conn:latest_reader(Reader))
    end}.

%% The drain goes by the deadline the handler set on the request it gave
%% back: its reader is taken before the connection's own, as far on as it is.
h1_drain_takes_the_deadline_given_back_test_() ->
    {spawn, fun() ->
        Reader = h1_reader(),
        ok = roadrunner_conn:own_reader(Reader),
        #{body_reader := Moved} = roadrunner_req:set_body_timeout(60_000, #{body_reader => Reader}),
        ?assertNotEqual(Reader, Moved),
        ?assertEqual({ok, Moved}, roadrunner_conn:latest_reader(Moved))
    end}.

%% A content-length 4 reader on an armed fake socket, its deadline now.
h1_reader() ->
    ok = roadrunner_conn:armed(4),
    roadrunner_conn:make_body_reader(
        {content_length, 4},
        <<>>,
        roadrunner_conn:make_reader_recv({fake, self()}, 0, {0, 0}),
        100,
        {8192, 10240, 100},
        erlang:monotonic_time(millisecond)
    ).

%% Past its deadline a body read fails though more bytes wait, on the socket
%% or in the mailbox: a client that sends faster than its body is read is cut
%% off too. A drain that is pending still comes first. Each case runs in its
%% own process: it drives its own mailbox.
make_recv_past_its_deadline_leaves_waiting_bytes_test_() ->
    [
        {spawn, fun() ->
            {Conn, _Client} = sent(~"more of the body"),
            Recv = past_recv({gen_tcp, Conn}),
            ?assertEqual({error, request_timeout}, Recv()),
            self() ! {roadrunner_drain, infinity},
            ?assertEqual({error, drained}, Recv()),
            %% The bytes are still there.
            ?assertEqual({ok, ~"more of the body"}, gen_tcp:recv(Conn, 0, 5000))
        end},
        {spawn, fun() ->
            ok = roadrunner_conn:armed(4),
            Recv = past_recv({fake, self()}),
            self() ! {roadrunner_fake_data, fake, ~"more of the body"},
            ?assertEqual({error, request_timeout}, Recv()),
            self() ! {roadrunner_drain, infinity},
            ?assertEqual({error, drained}, Recv())
        end}
    ].

%% So is the drain of a body the handler left unread, while what came with
%% the head needs no read and is there at any time.
body_past_its_deadline_is_read_only_from_the_buffer_test_() ->
    Reader = fun(Length, Socket) ->
        roadrunner_conn:make_body_reader(
            {content_length, Length},
            ~"body",
            roadrunner_conn:make_reader_recv(Socket, 0, {0, 0}),
            1000,
            {8192, 10240, 100},
            erlang:monotonic_time(millisecond)
        )
    end,
    {spawn, fun() ->
        {Conn, _Client} = sent(~"more of the body"),
        ?assertMatch(
            {ok, ~"body", _}, roadrunner_conn:consume_body_reader(Reader(4, {gen_tcp, Conn}), all)
        ),
        ?assertEqual(
            {error, request_timeout}, roadrunner_conn:drain_reader(Reader(20, {gen_tcp, Conn}))
        ),
        %% A handler that gave its reads no deadline still gets it all.
        Recv = roadrunner_conn:make_reader_recv({gen_tcp, Conn}, 0, {0, 0}),
        ?assertEqual({ok, ~"more of the body"}, Recv(infinity))
    end}.

past_recv(Socket) ->
    roadrunner_conn:make_recv(Socket, erlang:monotonic_time(millisecond), 0, {0, 0}).

%% A server-side socket whose client has sent `Bytes`.
sent(Bytes) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary]),
    {ok, Conn} = gen_tcp:accept(Listen, 5000),
    ok = gen_tcp:send(Client, Bytes),
    {Conn, Client}.

%% Disarmed with reads still queued (`disarmed/0`): those come first, in
%% order, then the socket. Its own process: it drives its own mailbox.
make_recv_disarmed_reads_queued_then_socket_test_() ->
    {spawn, fun() ->
        Sink = spawn(fun() -> script_sink(undefined, [{recv, ~"third"}]) end),
        ok = roadrunner_conn:disarmed(),
        Recv = roadrunner_conn:make_recv(
            {fake, Sink}, erlang:monotonic_time(millisecond) + 5000, 0, {0, 0}
        ),
        self() ! {roadrunner_fake_data, fake, ~"first"},
        self() ! {roadrunner_fake_data, fake, ~"second"},
        ?assertEqual({ok, ~"first"}, Recv()),
        ?assertEqual({ok, ~"second"}, Recv()),
        ?assertEqual({ok, ~"third"}, Recv()),
        Sink ! stop
    end}.

%% --- consume_body_reader/2 — pure unit tests ---

consume_state_no_framing_returns_empty_test() ->
    %% No framing → zero-length body per RFC 7230 §3.3.3. The
    %% `buffered` bytes are pipelined-leftover, not body — preserved
    %% in the body_reader so `roadrunner_conn_loop`'s finishing phase can
    %% thread them into the next reading_request parse.
    State = #h1_body_reader{
        framing = none,
        buffered = ~"hi",
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertMatch(
        {ok, <<>>, #h1_body_reader{buffered = ~"hi"}},
        roadrunner_conn:consume_body_reader(State, all)
    ).

consume_state_already_drained_returns_empty_test() ->
    State = #h1_body_reader{
        framing = {content_length, 5},
        buffered = <<>>,
        bytes_read = 5,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertMatch({ok, <<>>, _}, roadrunner_conn:consume_body_reader(State, all)).

consume_state_length_returns_more_then_ok_test() ->
    State0 = #h1_body_reader{
        framing = {content_length, 6},
        buffered = ~"abcdef",
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    {more, First, State1} = roadrunner_conn:consume_body_reader(State0, {length, 4}),
    ?assertEqual(~"abcd", First),
    {ok, Last, _State2} = roadrunner_conn:consume_body_reader(State1, {length, 4}),
    ?assertEqual(~"ef", Last).

consume_state_length_recv_error_propagates_test() ->
    State = #h1_body_reader{
        framing = {content_length, 100},
        buffered = <<>>,
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> {error, closed} end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertEqual({error, closed}, roadrunner_conn:consume_body_reader(State, all)).

%% Exercise `fill_n` / `fill_iolist`'s recursive branch where one
%% recv returns less than `Need` and a SECOND recv has to land
%% before the request is satisfied. Ensures the iolist accumulator
%% / leftover threading work correctly across multiple chunks.
consume_state_length_multi_recv_test() ->
    %% First recv returns 4 bytes ("abcd"); second returns 6 bytes
    %% ("efghij"). The handler asks for 8 — should consume the
    %% first chunk plus 4 bytes of the second, leave "ij" buffered.
    Counter = counters:new(1, []),
    Recv = fun() ->
        N = counters:get(Counter, 1),
        counters:add(Counter, 1, 1),
        case N of
            0 -> {ok, ~"abcd"};
            1 -> {ok, ~"efghij"};
            _ -> error(unused)
        end
    end,
    State0 = #h1_body_reader{
        framing = {content_length, 100},
        buffered = <<>>,
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> Recv() end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    {more, Bytes, State1} = roadrunner_conn:consume_body_reader(State0, {length, 8}),
    ?assertEqual(~"abcdefgh", iolist_to_binary(Bytes)),
    %% State1's buffered should now hold the leftover "ij".
    ?assertMatch(#h1_body_reader{buffered = ~"ij"}, State1).

%% Exercise `fill_iolist`'s recursive error branch — first recv
%% delivers SOME bytes, the second recv fails. The error should
%% propagate back up the recursion to the caller.
consume_state_length_multi_recv_error_test() ->
    Counter = counters:new(1, []),
    Recv = fun() ->
        N = counters:get(Counter, 1),
        counters:add(Counter, 1, 1),
        case N of
            0 -> {ok, ~"abcd"};
            _ -> {error, closed}
        end
    end,
    State = #h1_body_reader{
        framing = {content_length, 100},
        buffered = <<>>,
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> Recv() end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertEqual(
        {error, closed},
        roadrunner_conn:consume_body_reader(State, {length, 8})
    ).

consume_state_request_too_large_test() ->
    State = #h1_body_reader{
        framing = {content_length, 100},
        buffered = <<>>,
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 10,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertEqual(
        {error, content_length_too_large},
        roadrunner_conn:consume_body_reader(State, all)
    ).

consume_state_request_too_large_in_pieces_test() ->
    %% Each piece is under the cap, but the declared body is not: the first
    %% read already fails, with the whole body in hand.
    State = #h1_body_reader{
        framing = {content_length, 100},
        buffered = binary:copy(~"x", 100),
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 10,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertEqual(
        {error, content_length_too_large},
        roadrunner_conn:consume_body_reader(State, {length, 4})
    ).

consume_state_chunked_full_drain_test() ->
    State = chunked_state(~"5\r\nhello\r\n0\r\n\r\n", fun() -> error(unused) end),
    {ok, Bytes, _} = roadrunner_conn:consume_body_reader(State, all),
    ?assertEqual(~"hello", iolist_to_binary(Bytes)).

consume_state_small_chunks_are_held_together_test() ->
    %% A chunk of one byte costs about one byte: the bytes are gathered, not
    %% kept in a list cell and a binary each.
    Chunks = [binary:copy(~"1\r\na\r\n", 1000), ~"0\r\n\r\n"],
    State = chunked_state(iolist_to_binary(Chunks), fun() -> error(unused) end),
    {ok, Bytes, _} = roadrunner_conn:consume_body_reader(State, all),
    assert_gathered(1000, Bytes).

consume_stream_small_pieces_are_held_together_test() ->
    %% The same for a read that waits as DATA of one byte at a time comes in.
    Conn = spawn_link(fun() -> one_byte_at_a_time(1000) end),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    Reader = roadrunner_conn:stream_body_reader(Conn, 1, Deadline, 10000, false),
    {ok, Bytes, _} = roadrunner_conn:consume_body_reader(Reader, all),
    assert_gathered(1000, Bytes).

one_byte_at_a_time(0) ->
    ok;
one_byte_at_a_time(Left) ->
    receive
        {roadrunner_body_demand, Reader, StreamId} ->
            Reader ! {roadrunner_body, StreamId, [[], ~"a"], Left =:= 1},
            one_byte_at_a_time(Left - 1)
    end.

%% In words, a binary's bytes not counted; pieces kept apart take several
%% thousand.
assert_gathered(Size, Bytes) ->
    ?assertEqual(binary:copy(~"a", Size), iolist_to_binary(Bytes)),
    ?assert(erts_debug:flat_size(Bytes) < 100).

consume_state_chunked_error_propagates_test() ->
    State = chunked_state(~"xyz\r\nhello\r\n", fun() -> error(unused) end),
    ?assertEqual({error, bad_chunk_size}, roadrunner_conn:consume_body_reader(State, all)).

consume_state_chunked_length_streams_within_chunk_test() ->
    %% Chunk decodes to "hello"; reading with length=2 yields he/ll/o.
    State = chunked_state(~"5\r\nhello\r\n0\r\n\r\n", fun() -> error(unused) end),
    {more, B1, S1} = roadrunner_conn:consume_body_reader(State, {length, 2}),
    ?assertEqual(~"he", iolist_to_binary(B1)),
    {more, B2, S2} = roadrunner_conn:consume_body_reader(S1, {length, 2}),
    ?assertEqual(~"ll", iolist_to_binary(B2)),
    {ok, B3, _S3} = roadrunner_conn:consume_body_reader(S2, {length, 2}),
    ?assertEqual(~"o", iolist_to_binary(B3)).

consume_state_chunked_length_crosses_chunk_boundary_test() ->
    %% Two chunks "hel" + "lo world"; read length=4 yields "hell", "o wo", "rld".
    State = chunked_state(
        ~"3\r\nhel\r\n8\r\nlo world\r\n0\r\n\r\n",
        fun() -> error(unused) end
    ),
    {more, B1, S1} = roadrunner_conn:consume_body_reader(State, {length, 4}),
    ?assertEqual(~"hell", iolist_to_binary(B1)),
    {more, B2, S2} = roadrunner_conn:consume_body_reader(S1, {length, 4}),
    ?assertEqual(~"o wo", iolist_to_binary(B2)),
    {ok, B3, _S3} = roadrunner_conn:consume_body_reader(S2, {length, 4}),
    ?assertEqual(~"rld", iolist_to_binary(B3)).

consume_state_chunked_length_recvs_more_test() ->
    %% Buffer has the size line but the chunk body arrives via recv.
    Self = self(),
    State = chunked_state(~"5\r\nhe", fun() ->
        Self ! recv_called,
        {ok, ~"llo\r\n0\r\n\r\n"}
    end),
    {ok, Bytes, _S2} = roadrunner_conn:consume_body_reader(State, {length, 100}),
    ?assertEqual(~"hello", iolist_to_binary(Bytes)),
    receive
        recv_called -> ok
    after 100 -> error(recv_was_not_called)
    end.

consume_state_chunked_length_recv_error_test() ->
    State = chunked_state(~"5\r\nhe", fun() -> {error, closed} end),
    ?assertEqual({error, closed}, roadrunner_conn:consume_body_reader(State, {length, 4})).

consume_state_chunked_length_after_done_returns_empty_test() ->
    %% Drain the body fully via the all path, then try to read more.
    State0 = chunked_state(~"3\r\nhel\r\n0\r\n\r\n", fun() -> error(unused) end),
    {ok, Drained, State1} = roadrunner_conn:consume_body_reader(State0, all),
    ?assertEqual(~"hel", iolist_to_binary(Drained)),
    {ok, MoreBytes, _} = roadrunner_conn:consume_body_reader(State1, {length, 4}),
    ?assertEqual(<<>>, iolist_to_binary(MoreBytes)).

consume_state_next_chunk_returns_one_chunk_test() ->
    %% Two chunks "hel" and "lo"; next_chunk yields each one in turn.
    State0 = chunked_state(~"3\r\nhel\r\n2\r\nlo\r\n0\r\n\r\n", fun() -> error(unused) end),
    {more, B1, S1} = roadrunner_conn:consume_body_reader(State0, next_chunk),
    ?assertEqual(~"hel", B1),
    {more, B2, S2} = roadrunner_conn:consume_body_reader(S1, next_chunk),
    ?assertEqual(~"lo", B2),
    {ok, B3, _S3} = roadrunner_conn:consume_body_reader(S2, next_chunk),
    ?assertEqual(<<>>, B3).

consume_state_next_chunk_drains_pending_first_test() ->
    %% Pending non-empty (e.g. left over from a length-bounded read) is
    %% returned as the next "chunk" before another wire chunk is parsed.
    State = (chunked_state(~"3\r\nfoo\r\n0\r\n\r\n", fun() -> error(unused) end))#h1_body_reader{
        pending = ~"leftover"
    },
    {more, B, _S} = roadrunner_conn:consume_body_reader(State, next_chunk),
    ?assertEqual(~"leftover", B).

consume_state_next_chunk_recvs_more_test() ->
    Self = self(),
    State = chunked_state(~"5\r\nhe", fun() ->
        Self ! recv_called,
        {ok, ~"llo\r\n0\r\n\r\n"}
    end),
    {more, B, _S} = roadrunner_conn:consume_body_reader(State, next_chunk),
    ?assertEqual(~"hello", B),
    receive
        recv_called -> ok
    after 100 -> error(recv_was_not_called)
    end.

consume_state_next_chunk_recv_error_test() ->
    State = chunked_state(~"5\r\nhe", fun() -> {error, closed} end),
    ?assertEqual({error, closed}, roadrunner_conn:consume_body_reader(State, next_chunk)).

consume_state_next_chunk_exceeds_max_test() ->
    State = (chunked_state(~"5\r\nhello\r\n0\r\n\r\n", fun() -> error(unused) end))#h1_body_reader{
        max = 2
    },
    ?assertEqual(
        {error, content_length_too_large},
        roadrunner_conn:consume_body_reader(State, next_chunk)
    ).

consume_state_next_chunk_bad_chunk_test() ->
    State = chunked_state(~"xyz\r\nhello\r\n", fun() -> error(unused) end),
    ?assertEqual(
        {error, bad_chunk_size},
        roadrunner_conn:consume_body_reader(State, next_chunk)
    ).

register_for_drain_registers_pid_test() ->
    Table = ets:new(register_for_drain, [set, public]),
    ProtoOpts = roadrunner_test_proto_opts:new(#{drain_table => Table}),
    ?assertEqual(ok, roadrunner_conn:register_for_drain(self(), ProtoOpts)),
    ?assertEqual([{self(), undefined}], ets:tab2list(Table)),
    ?assertEqual(
        ok, roadrunner_conn:unregister_for_drain(roadrunner_conn:close_opts(ProtoOpts))
    ),
    ?assertEqual([], ets:tab2list(Table)).

register_for_drain_disabled_skips_registry_test() ->
    %% `graceful_drain => false` short-circuits without touching the
    %% registry — the opt-out callers use on short-lived workloads.
    Table = ets:new(register_for_drain_disabled, [set, public]),
    ?assertEqual(
        ok,
        roadrunner_conn:register_for_drain(
            self(),
            roadrunner_test_proto_opts:new(#{graceful_drain => false, drain_table => Table})
        )
    ),
    ?assertEqual([], ets:tab2list(Table)).

register_for_drain_without_registry_is_noop_test() ->
    %% Hand-built proto_opts (tests) carry no table: nothing to register or
    %% unregister.
    ProtoOpts = roadrunner_test_proto_opts:new(#{}),
    ?assertEqual(ok, roadrunner_conn:register_for_drain(self(), ProtoOpts)),
    ?assertEqual(
        ok, roadrunner_conn:unregister_for_drain(roadrunner_conn:close_opts(ProtoOpts))
    ).

unregister_for_drain_after_listener_gone_is_noop_test() ->
    %% The listener owns the table and `stop/1` does not wait for conns, so
    %% a conn outliving its listener leaves a table that no longer exists.
    Self = self(),
    Owner = spawn(fun() ->
        Table = ets:new(orphaned_registry, [set, public]),
        Self ! {table, Table},
        receive
            stop -> ok
        end
    end),
    Table =
        receive
            {table, T} -> T
        end,
    MRef = monitor(process, Owner),
    Owner ! stop,
    receive
        {'DOWN', MRef, process, Owner, _} -> ok
    end,
    ?assertEqual(
        ok,
        roadrunner_conn:unregister_for_drain(
            roadrunner_conn:close_opts(roadrunner_test_proto_opts:new(#{drain_table => Table}))
        )
    ).

close_that_raises_gives_the_slot_back_test() ->
    %% The slot comes back, and once, and the row goes, whatever the close
    %% of the socket does.
    Table = ets:new(close_that_raises, [set, public]),
    Counter = counters:new(1, []),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{drain_table => Table, client_counter => Counter}),
    ok = roadrunner_conn:register_for_drain(self(), ProtoOpts),
    ?assertError(
        _, roadrunner_conn:close({ssl, not_a_socket}, roadrunner_conn:close_opts(ProtoOpts), normal)
    ),
    ?assertEqual(0, counters:get(Counter, 1)),
    ?assertEqual([], ets:tab2list(Table)).

consume_state_next_chunk_for_content_length_drains_fully_test() ->
    %% Non-chunked framing: `next_chunk` drains the full body in one
    %% shot — there are no chunk boundaries to honor.
    State = #h1_body_reader{
        framing = {content_length, 5},
        buffered = ~"hello",
        bytes_read = 0,
        pending = <<>>,
        done = false,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> error(unused) end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    ?assertMatch({ok, ~"hello", _}, roadrunner_conn:consume_body_reader(State, next_chunk)).

consume_state_next_chunk_after_done_returns_empty_test() ->
    %% Calling next_chunk on a state where the size-0 last chunk has
    %% already been seen returns `{ok, <<>>, _}` without parsing more.
    State = (chunked_state(<<>>, fun() -> error(unused) end))#h1_body_reader{done = true},
    ?assertMatch({ok, <<>>, _}, roadrunner_conn:consume_body_reader(State, next_chunk)).

consume_state_chunked_exceeds_max_test() ->
    %% Single chunk of 5 bytes, max=2 — must reject before pending swells.
    State = (chunked_state(~"5\r\nhello\r\n0\r\n\r\n", fun() -> error(unused) end))#h1_body_reader{
        max = 2
    },
    ?assertEqual(
        {error, content_length_too_large},
        roadrunner_conn:consume_body_reader(State, all)
    ).

consume_state_chunked_extensions_count_toward_the_max_test() ->
    %% However the handler reads: the body whole, in lengths or by the chunk.
    Extension = <<";", (binary:copy(~"e", 99))/binary>>,
    Read = fun(Ext, Max, Mode) ->
        State = chunked_state(one_byte_chunks(10, Ext), fun() -> error(unused) end),
        read_all(State#h1_body_reader{max = Max}, Mode, ~"")
    end,
    [
        begin
            ?assertEqual({ok, ~"aaaaaaaaaa"}, Read(~"", 10, Mode)),
            ?assertEqual({ok, ~"aaaaaaaaaa"}, Read(Extension, 1020, Mode)),
            ?assertEqual({error, content_length_too_large}, Read(Extension, 1019, Mode)),
            ?assertEqual({ok, ~"aaaaaaaaaa"}, Read(Extension, infinity, Mode))
        end
     || Mode <- [all, {length, 3}, next_chunk]
    ].

consume_state_chunked_extension_of_a_chunk_in_parts_test() ->
    %% The size line of a chunk over 64 KB comes alone, or with some of the
    %% data: its extension counts once.
    Line = ~"11170;eeeeeeeeeeeeeeeeeeeeeeeee\r\n",
    Data = binary:copy(~"a", 70000),
    Read = fun(First, Max, Mode) ->
        Have = byte_size(First),
        _ = put(?FUNCTION_NAME, [
            <<(binary:part(Data, Have, 70000 - Have))/binary, "\r\n1\r\nb\r\n0\r\n\r\n">>
        ]),
        Recv = fun() ->
            [Next | More] = get(?FUNCTION_NAME),
            _ = put(?FUNCTION_NAME, More),
            {ok, Next}
        end,
        State = chunked_state(<<Line/binary, First/binary>>, Recv),
        read_all(State#h1_body_reader{max = Max}, Mode, ~"")
    end,
    [
        begin
            ?assertEqual({ok, <<Data/binary, "b">>}, Read(First, 70032, Mode)),
            ?assertEqual({error, content_length_too_large}, Read(First, 70031, Mode))
        end
     || First <- [~"", binary:part(Data, 0, 40000)], Mode <- [all, {length, 50000}, next_chunk]
    ].

read_all(State, Mode, Acc) ->
    case roadrunner_conn:consume_body_reader(State, Mode) of
        {more, Data, State2} ->
            read_all(State2, Mode, <<Acc/binary, (iolist_to_binary(Data))/binary>>);
        {ok, Data, _State2} ->
            {ok, <<Acc/binary, (iolist_to_binary(Data))/binary>>};
        {error, _} = Error ->
            Error
    end.

chunked_state(Buf, Recv) ->
    #h1_body_reader{
        framing = chunked,
        buffered = Buf,
        bytes_read = 0,
        pending = <<>>,
        done = false,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) -> Recv() end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    }.

consume_state_recvs_more_when_buffer_short_test() ->
    %% Buffer has only 2 bytes, content-length is 5 — fill_n must recv
    %% more. Exercises the success path of the recv loop.
    Self = self(),
    State = #h1_body_reader{
        framing = {content_length, 5},
        buffered = ~"he",
        bytes_read = 0,
        deadline = infinity,
        id = erlang:unique_integer(),
        recv = fun(_Deadline) ->
            Self ! recv_called,
            {ok, ~"llo"}
        end,
        max = 1000,
        trailer_limits = {8192, 10240, 100},
        chunk_left = 0
    },
    {ok, Bytes, _} = roadrunner_conn:consume_body_reader(State, all),
    ?assertEqual(~"hello", iolist_to_binary(Bytes)),
    receive
        recv_called -> ok
    after 100 -> error(recv_was_not_called)
    end.

%% --- end-to-end manual mode error cases ---

conn_manual_body_buffering_bad_transfer_encoding_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_te, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_te)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_te) end, fun(Port) ->
            {"manual mode rejects unknown Transfer-Encoding with 400", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /full HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 400 ", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_keep_alive_after_full_read_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_ka_full, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_ka_full)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_ka_full) end, fun(Port) ->
            {"manual mode keep-alive: two POSTs on the same conn after full read", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /echo-keepalive HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"
                ),
                {ok, R1} = gen_tcp:recv(Sock, 0, 1000),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, R1),
                {match, _} = re:run(R1, ~"hello"),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /echo-keepalive HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nworld"
                ),
                {ok, R2} = gen_tcp:recv(Sock, 0, 1000),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, R2),
                {match, _} = re:run(R2, ~"world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_drain_error_forces_close_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_drain_err, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_drain_err)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_drain_err) end, fun(Port) ->
            {"manual-mode drain error on malformed chunked body forces close", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Handler skips body, conn drains. The chunk size `xyz` is
                %% non-hex — `consume_body_reader` returns `{error, ...}`
                %% and `drain_body` collapses the keep_alive into a close.
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "POST /skip-keepalive HTTP/1.1\r\n",
                        "Host: x\r\n",
                        "Transfer-Encoding: chunked\r\n\r\n",
                        "xyz\r\nbroken\r\n"
                    >>
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_drains_unread_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_drain, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_drain)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_drain) end, fun(Port) ->
            {"manual mode drains a body the handler ignored, then serves next request", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Handler /skip-keepalive doesn't call read_body. The conn
                %% has to drain the 5-byte body itself, otherwise the next
                %% request would parse "hello" as a request line.
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /skip-keepalive HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"
                ),
                {ok, R1} = gen_tcp:recv(Sock, 0, 1000),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, R1),
                {match, _} = re:run(R1, ~"skipped"),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /echo-keepalive HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nbye"
                ),
                {ok, R2} = gen_tcp:recv(Sock, 0, 1000),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, R2),
                {match, _} = re:run(R2, ~"bye"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_per_chunk_read_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_per_chunk, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_per_chunk)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_per_chunk) end, fun(Port) ->
            {"manual mode + read_body_chunked/1 yields one chunk per call", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "POST /per-chunk HTTP/1.1\r\nHost: x\r\n",
                        "Transfer-Encoding: chunked\r\n\r\n",
                        "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
                    >>
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"n=2 body=hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_chunked_request_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_chunked, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_chunked)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_chunked) end, fun(Port) ->
            {"manual mode decodes chunked request bodies on demand", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                Body = ~"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "POST /full HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n",
                        Body/binary
                    >>
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_full_read_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_full, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_full)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_full) end, fun(Port) ->
            {"manual mode: read_body/1 returns the full body", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /full HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello world"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_manual_body_buffering_chunked_reads_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_manual_chunks, #{
                port => 0,
                routes => roadrunner_stream_body_handler,
                body_buffering => manual
            }),
            roadrunner_listener:port(conn_test_manual_chunks)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_manual_chunks) end, fun(Port) ->
            {"manual mode: read_body/2 with length yields multiple chunks", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% 11-byte body, length=4 → 3 reads (4, 4, 3).
                ok = gen_tcp:send(
                    Sock,
                    ~"POST /chunks HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello world"
                ),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                {match, _} = re:run(Reply, ~"chunks=3 body=hello world"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_min_bytes_per_second_drops_slow_client_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_slow, #{
                port => 0,
                routes => roadrunner_keepalive_handler,
                %% Require 1 MB/s — any trickle below that after grace closes.
                min_bytes_per_second => 1000000,
                request_timeout => 5000
            }),
            roadrunner_listener:port(conn_test_slow)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_slow) end, fun(Port) ->
            [
                {"trickle during request line / headers is dropped after grace", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    %% Gaps shorter than the silence check's tick: the
                    %% read that brings a byte is what fails the rate.
                    ok = gen_tcp:send(Sock, ~"GET"),
                    trickle_bytes(Sock, ~" / HTTP/1.1\r\nHost: x\r\n\r\n", 50),
                    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 2000)),
                    ok = gen_tcp:close(Sock)
                end},
                {"trickle during body (after headers parse) is dropped too", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    %% Headers complete instantly — Content-Length promises
                    %% 50 bytes but we send them one-per-50ms, well under
                    %% the 1 MB/s minimum. Each gap is shorter than the
                    %% silence check's tick, so the read that brings a byte
                    %% is what fails the rate.
                    ok = gen_tcp:send(
                        Sock,
                        ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 50\r\n\r\n"
                    ),
                    Body = binary:copy(~"a", 50),
                    trickle_bytes(Sock, Body, 50),
                    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 2000)),
                    ok = gen_tcp:close(Sock)
                end}
            ]
        end}.

trickle_bytes(_Sock, <<>>, _Delay) ->
    ok;
trickle_bytes(Sock, <<B, Rest/binary>>, Delay) ->
    case gen_tcp:send(Sock, <<B>>) of
        ok ->
            timer:sleep(Delay),
            trickle_bytes(Sock, Rest, Delay);
        {error, _} ->
            ok
    end.

conn_loop_handler_pushes_messages_as_chunks_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_loop, #{
                port => 0, routes => roadrunner_loop_handler
            }),
            roadrunner_listener:port(conn_test_loop)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_loop) end, fun(Port) ->
            {"loop handler streams chunks driven by Erlang messages", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Headers = recv_until(Sock, ~"\r\n\r\n"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Headers),
                {match, _} = re:run(Headers, ~"transfer-encoding: chunked", [caseless]),
                wait_registered(roadrunner_loop_test_conn),
                roadrunner_loop_test_conn ! {push, ~"hello"},
                roadrunner_loop_test_conn ! {push, ~"world"},
                roadrunner_loop_test_conn ! stop,
                Body = recv_until_closed(Sock),
                {match, _} = re:run(Body, ~"data: hello"),
                {match, _} = re:run(Body, ~"data: world"),
                {match, _} = re:run(Body, ~"data: bye\\(2\\)"),
                %% Final size-0 terminator chunk.
                {match, _} = re:run(Body, ~"\r\n0\r\n\r\n"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

wait_registered(Name) ->
    case whereis(Name) of
        undefined ->
            timer:sleep(10),
            wait_registered(Name);
        _ ->
            ok
    end.

conn_max_clients_rejects_excess_connections_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_max_clients, #{
                port => 0,
                routes => roadrunner_keepalive_handler,
                max_clients => 1
            }),
            roadrunner_listener:port(conn_test_max_clients)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_max_clients) end, fun(Port) ->
            {"second connection past max_clients=1 is closed before any response", fun() ->
                {ok, Sock1} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock1, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                {ok, Resp1} = gen_tcp:recv(Sock1, 0, 1000),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Resp1),
                %% Sock1 is now in keep-alive — the cap is held.
                {ok, Sock2} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% The acceptor closes Sock2 immediately — recv sees EOF.
                ?assertEqual({error, closed}, gen_tcp:recv(Sock2, 0, 1000)),
                ok = gen_tcp:close(Sock1),
                ok = gen_tcp:close(Sock2)
            end}
        end}.

conn_keep_alive_timeout_closes_idle_connection_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_ka_idle, #{
                port => 0,
                routes => roadrunner_keepalive_handler,
                keep_alive_timeout => 150
            }),
            roadrunner_listener:port(conn_test_ka_idle)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_ka_idle) end, fun(Port) ->
            {"server closes a connection that sits idle past keep_alive_timeout", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                {ok, _Resp} = gen_tcp:recv(Sock, 0, 1000),
                %% Sit idle past the configured keep_alive_timeout. Server
                %% should close; recv on the closed half returns {error, closed}.
                ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 1000)),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_sends_100_continue_before_reading_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_100, #{
                port => 0, routes => roadrunner_echo_body_handler
            }),
            roadrunner_listener:port(conn_test_100)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_100) end, fun(Port) ->
            [
                {"Expect: 100-continue gets a 100 line before the body is read", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    %% Send headers only, then wait for 100 before sending body.
                    ok = gen_tcp:send(
                        Sock,
                        <<
                            "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n"
                            "Expect: 100-continue\r\n\r\n"
                        >>
                    ),
                    {ok, Continue} = gen_tcp:recv(Sock, 25, 1000),
                    ?assertEqual(~"HTTP/1.1 100 Continue\r\n\r\n", Continue),
                    %% Now ship the body and read the final response.
                    ok = gen_tcp:send(Sock, ~"hello"),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    {match, _} = re:run(Reply, ~"hello"),
                    ok = gen_tcp:close(Sock)
                end},
                {"Expect: 100-continue with the body already sent → no 100 line", fun() ->
                    %% The client didn't wait: the body arrived with the
                    %% headers, so the interim 100 would be redundant.
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(
                        Sock,
                        <<
                            "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n"
                            "Expect: 100-continue\r\n\r\nhello"
                        >>
                    ),
                    Reply = recv_until_closed(Sock),
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    {match, _} = re:run(Reply, ~"hello"),
                    ok = gen_tcp:close(Sock)
                end},
                {"no Expect header → no 100 line precedes the response", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    ok = gen_tcp:send(
                        Sock,
                        ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"
                    ),
                    Reply = recv_until_closed(Sock),
                    %% First bytes are the 200 line, not a 100 line.
                    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                    ok = gen_tcp:close(Sock)
                end}
            ]
        end}.

conn_head_drops_response_body_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_head, #{
                port => 0, routes => roadrunner_test_handler
            }),
            roadrunner_listener:port(conn_test_head)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_head) end, fun(Port) ->
            {"HEAD response keeps headers (incl. Content-Length) but drops body", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"HEAD / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 201 Created", _/binary>>, Reply),
                %% Content-Length still reflects what GET would return.
                {match, _} = re:run(Reply, ~"content-length: 23", [caseless]),
                %% No body bytes after the header terminator.
                [_Headers, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(~"", Body),
                ok = gen_tcp:close(Sock)
            end}
        end}.

conn_populates_peer_in_request_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_peer, #{
                port => 0, routes => roadrunner_peer_handler
            }),
            roadrunner_listener:port(conn_test_peer)
        end,
        fun(_) -> ok = roadrunner_listener:stop(conn_test_peer) end, fun(Port) ->
            {"handler sees a peer tuple from inet:peername/1", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                {match, _} = re:run(Reply, ~"peer=ok"),
                ok = gen_tcp:close(Sock)
            end}
        end}.

%% --- helpers ---

assert_status(Port, Request, ExpectedCode) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, Request),
    Reply = recv_until_closed(Sock),
    Prefix = iolist_to_binary([
        ~"HTTP/1.1 ", integer_to_binary(ExpectedCode), ~" "
    ]),
    Size = byte_size(Prefix),
    ?assertEqual(Prefix, binary:part(Reply, 0, Size)),
    ok = gen_tcp:close(Sock).

recv_until_closed(Sock) ->
    recv_until_closed(Sock, <<>>).

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc;
        {error, _} -> Acc
    end.

%% Read response head + exactly `BodyLen` bytes from a keep-alive
%% conn. recv_until_closed/1 would block waiting for the peer to
%% close, which never happens on a keep-alive request. `recv_until`
%% may already have buffered the body alongside the head — top up
%% only what's missing.
recv_response_with_body(Sock, BodyLen) ->
    Buf = recv_until(Sock, ~"\r\n\r\n"),
    [Head, BodySoFar] = binary:split(Buf, ~"\r\n\r\n"),
    Need = BodyLen - byte_size(BodySoFar),
    Body =
        case Need of
            0 ->
                BodySoFar;
            N when N > 0 ->
                {ok, More} = gen_tcp:recv(Sock, N, 2000),
                <<BodySoFar/binary, More/binary>>
        end,
    <<Head/binary, "\r\n\r\n", Body/binary>>.

%% ======================================================================
%% parse_error_status/1 — pure unit tests
%% ======================================================================

parse_error_status_request_line_too_long_test() ->
    ?assertEqual(414, roadrunner_conn:parse_error_status(request_line_too_long)).

parse_error_status_not_implemented_test() ->
    %% RFC 9110 §15.6.2: a method the server doesn't implement is a 501.
    ?assertEqual(501, roadrunner_conn:parse_error_status(not_implemented)).

parse_error_status_unsupported_transfer_coding_test() ->
    %% RFC 9112 §6.1: a transfer coding the server doesn't understand SHOULD
    %% be answered 501.
    ?assertEqual(501, roadrunner_conn:parse_error_status(unsupported_transfer_coding)).

parse_error_status_header_too_long_test() ->
    ?assertEqual(431, roadrunner_conn:parse_error_status(header_too_long)).

parse_error_status_header_block_too_long_test() ->
    ?assertEqual(431, roadrunner_conn:parse_error_status(header_block_too_long)).

parse_error_status_too_many_headers_test() ->
    ?assertEqual(431, roadrunner_conn:parse_error_status(too_many_headers)).

parse_error_status_other_is_400_test() ->
    ?assertEqual(400, roadrunner_conn:parse_error_status(bad_request_line)),
    ?assertEqual(400, roadrunner_conn:parse_error_status(bad_version)),
    ?assertEqual(400, roadrunner_conn:parse_error_status(missing_host)).

%% ======================================================================
%% try_acquire_request_slot/2 + release_request_slot[s] — pure unit tests
%% (`refuse` is the default overload mode: pure counters, no queue.)
%% ======================================================================

request_slot_infinity_is_noop_test() ->
    %% `infinity` short-circuits before touching any counter, so the counter
    %% ref is irrelevant (`undefined`). Acquire always succeeds; release is a
    %% no-op.
    ?assert(roadrunner_conn:try_acquire_request_slot(infinity, undefined)),
    ?assert(roadrunner_conn:try_acquire_request_slot(infinity, undefined)),
    ?assertEqual(ok, roadrunner_conn:release_request_slot(infinity, undefined, undefined, refuse)),
    ?assertEqual(ok, roadrunner_conn:release_request_slots(infinity, undefined, 5, refuse)).

request_slot_admits_up_to_cap_then_refuses_test() ->
    Ref = counters:new(1, [write_concurrency]),
    %% Two admits up to the cap, the third is refused and rolls back so the
    %% gauge stays at the cap.
    ?assert(roadrunner_conn:try_acquire_request_slot(2, Ref)),
    ?assert(roadrunner_conn:try_acquire_request_slot(2, Ref)),
    ?assertNot(roadrunner_conn:try_acquire_request_slot(2, Ref)),
    ?assertEqual(2, counters:get(Ref, 1)),
    %% Releasing one frees a slot; the next acquire succeeds again.
    ?assertEqual(ok, roadrunner_conn:release_request_slot(2, Ref, atomics:new(1, []), refuse)),
    ?assertEqual(1, counters:get(Ref, 1)),
    ?assert(roadrunner_conn:try_acquire_request_slot(2, Ref)),
    ?assertEqual(2, counters:get(Ref, 1)).

request_slot_release_many_test() ->
    Ref = counters:new(1, [write_concurrency]),
    [?assert(roadrunner_conn:try_acquire_request_slot(10, Ref)) || _ <- lists:seq(1, 4)],
    ?assertEqual(4, counters:get(Ref, 1)),
    %% Bulk release (conn teardown with N live workers) drops the gauge by N;
    %% N = 0 is a no-op.
    ?assertEqual(ok, roadrunner_conn:release_request_slots(10, Ref, 0, refuse)),
    ?assertEqual(4, counters:get(Ref, 1)),
    ?assertEqual(ok, roadrunner_conn:release_request_slots(10, Ref, 4, refuse)),
    ?assertEqual(0, counters:get(Ref, 1)).

generate_request_id_slices_a_hex_batch_test() ->
    %% A refill hex-encodes one random batch into 32 ids of 16 lowercase hex
    %% characters, handed out one per call.
    {Id, Rest} = roadrunner_conn:generate_request_id(<<>>),
    Ids = [Id | request_ids(Rest)],
    ?assertEqual(32, length(Ids)),
    ?assertEqual(32, length(lists:usort(Ids))),
    [?assertMatch({match, _}, re:run(I, "^[0-9a-f]{16}$")) || I <- Ids],
    %% Each id is its own copy, not a view that keeps the batch alive like
    %% `Rest`. The copy's size depends on the OTP version: `binary:copy/1`
    %% returns a 16-byte heap binary on OTP 28+, a 128-byte off-heap one on
    %% OTP 27.
    ?assert(binary:referenced_byte_size(Id) < binary:referenced_byte_size(Rest)).

request_ids(<<>>) ->
    [];
request_ids(Buf) ->
    {Id, Rest} = roadrunner_conn:generate_request_id(Buf),
    [Id | request_ids(Rest)].

keep_alive_decision_cached_keep_alive_request_test() ->
    %% Parser-cached `Connection: keep-alive` on HTTP/1.1 keeps the
    %% connection open unless the response asks to close it.
    Headers = [{~"connection", ~"keep-alive"}],
    Req = (req_with_headers(Headers))#{
        cached_decisions => roadrunner_http1:compute_cached_decisions(Headers)
    },
    ?assertEqual(keep_alive, roadrunner_conn:keep_alive_decision(Req, [])),
    ?assertEqual(
        close, roadrunner_conn:keep_alive_decision(Req, [{~"connection", ~"close"}])
    ).

websocket_header_list_is_a_500_test() ->
    %% The 0.11 `{websocket, Mod, State, Headers}`: the options are a map
    %% now, so the list form is answered 500, named in the log.
    ?assertEqual(
        {500, [{~"content-type", ~"text/plain"}], ~"Internal Server Error"},
        roadrunner_conn:final_response(h1, my_handler, {websocket, my_ws, state, []})
    ),
    ?assertEqual(
        {websocket, my_ws, state, #{}},
        roadrunner_conn:final_response(h1, my_handler, {websocket, my_ws, state, #{}})
    ).

%% --- responses without content ---

head_response_drops_the_content_of_a_204_and_a_304_test_() ->
    Length = {~"content-length", ~"5"},
    Other = {~"x-a", ~"b"},
    [
        ?_assertEqual(Expected, roadrunner_conn:head_response(Response, ~"GET"))
     || {Expected, Response} <- [
            {{204, [Other], ~""}, {204, [Length, Other], ~"stray"}},
            {{204, [Other], ~""}, {sendfile, 204, [Other, Length], {~"f", 0, 5}}},
            {{304, [Length], ~""}, {304, [Length], ~"stray"}},
            {{304, [Length], ~""}, {sendfile, 304, [Length], {~"f", 0, 5}}},
            {{200, [Length], ~"hello"}, {200, [Length], ~"hello"}}
        ]
    ].

head_response_drops_the_content_of_a_head_response_test_() ->
    Length = {~"content-length", ~"5"},
    [
        ?_assertEqual({200, [Length], ~""}, roadrunner_conn:head_response(Response, ~"HEAD"))
     || Response <- [{200, [Length], ~"hello"}, {sendfile, 200, [Length], {~"f", 0, 5}}]
    ].

keep_alive_http10_close_wins_over_keep_alive_test_() ->
    [
        ?_assertEqual(
            Expected,
            roadrunner_conn:keep_alive_decision(
                #{version => {1, 0}, headers => [{~"connection", Value}]}, []
            )
        )
     || {Value, Expected} <- [
            {~"keep-alive", keep_alive},
            {~"keep-alive, close", close},
            {~"close, keep-alive", close}
        ]
    ].

%% ======================================================================
%% start_process/3 — a process for a connection, when there is one to spare
%% ======================================================================

start_process_test() ->
    Me = self(),
    Go = fun(Pid) -> {went_on, Pid} end,
    ?assertEqual({went_on, Me}, roadrunner_conn:start_process(fun() -> {ok, Me} end, Go, other)),
    ?assertEqual(
        other, roadrunner_conn:start_process(fun() -> error(system_limit) end, Go, other)
    ),
    %% The log hears of it once, not for each connection.
    {_, Warned} = lists:keyfind({roadrunner_conn, warned_no_process}, 1, get()),
    ok = timer:sleep(2),
    ?assertEqual(
        other, roadrunner_conn:start_process(fun() -> error(system_limit) end, Go, other)
    ),
    ?assertEqual(Warned, get({roadrunner_conn, warned_no_process})),
    %% And again after a while.
    _ = put({roadrunner_conn, warned_no_process}, Warned - 60000),
    ok = roadrunner_conn:warn_no_process(system_limit),
    ?assert(get({roadrunner_conn, warned_no_process}) > Warned),
    %% Any other error is a fault, and so is one of what comes after.
    ?assertError(badarg, roadrunner_conn:start_process(fun() -> error(badarg) end, Go, other)),
    ?assertError(
        system_limit,
        roadrunner_conn:start_process(
            fun() -> {ok, Me} end, fun(_) -> error(system_limit) end, other
        )
    ).
