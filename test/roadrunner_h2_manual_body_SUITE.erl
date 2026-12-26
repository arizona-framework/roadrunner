-module(roadrunner_h2_manual_body_SUITE).
-moduledoc """
Manual body mode over HTTP/2 (h2c): the worker starts at the end of the
headers and reads the body as DATA arrives, the stream's receive window
refilled only as it reads. The handler is `roadrunner_manual_body_handler`;
each route's state picks what it does with the body.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    reads_the_body/1,
    reads_in_pieces/1,
    reads_chunk_by_chunk/1,
    reads_data_as_it_arrives/1,
    reads_nothing_without_a_body/1,
    has_body_before_reading/1,
    trailers_end_the_body/1,
    answers_before_the_body/1,
    expect_continue_asks_on_the_first_read/1,
    streamed_answer_asks_for_the_body_first/1,
    read_then_streamed_answer_gets_one_100/1,
    expect_continue_rejected_on_the_headers/1,
    expect_continue_over_the_cap/1,
    body_over_the_cap_fails_the_read/1,
    route_cap_holds_the_read/1,
    stream_window_waits_for_the_reader/1,
    window_comes_back_for_padding/1,
    window_comes_back_for_padding_between_reads/1,
    first_read_grants_no_window/1,
    content_length_overrun_resets/1,
    content_length_shortfall_resets/1,
    malformed_content_length_resets/1,
    reset_while_reading/1,
    full_duplex_echo/1,
    reset_before_reading/1,
    read_times_out/1,
    moved_deadline_ends_the_read/1,
    body_after_the_answer_is_dropped/1,
    held_answer_ends_the_body/1
]).

-define(H, roadrunner_manual_body_handler).
-define(GATED, roadrunner_h2_manual_gated).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        reads_the_body,
        reads_in_pieces,
        reads_chunk_by_chunk,
        reads_data_as_it_arrives,
        reads_nothing_without_a_body,
        has_body_before_reading,
        trailers_end_the_body,
        answers_before_the_body,
        expect_continue_asks_on_the_first_read,
        streamed_answer_asks_for_the_body_first,
        read_then_streamed_answer_gets_one_100,
        expect_continue_rejected_on_the_headers,
        expect_continue_over_the_cap,
        body_over_the_cap_fails_the_read,
        route_cap_holds_the_read,
        stream_window_waits_for_the_reader,
        window_comes_back_for_padding,
        window_comes_back_for_padding_between_reads,
        first_read_grants_no_window,
        content_length_overrun_resets,
        content_length_shortfall_resets,
        malformed_content_length_resets,
        reset_while_reading,
        full_duplex_echo,
        reset_before_reading,
        read_times_out,
        moved_deadline_ends_the_read,
        body_after_the_answer_is_dropped,
        held_answer_ends_the_body
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            #{
                port => 0,
                %% The RFC 9113 §6.9.2 baseline windows the window cases
                %% count from.
                protocols => [
                    {http2, #{
                        conn_window => 65535,
                        stream_window => 65535,
                        window_refill_threshold => 32768
                    }}
                ],
                body_buffering => manual,
                max_content_length => 64,
                routes => routes(self())
            },
            extra(Case)
        )
    ),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(_Case, _Config) ->
    case whereis(?GATED) of
        undefined -> ok;
        Pid -> exit(Pid, kill)
    end,
    ok = roadrunner_listener:stop(?MODULE).

extra(read_times_out) -> #{request_timeout => 100};
%% The default windows: a 16 MB stream peak, refilled below half of it.
extra(first_read_grants_no_window) -> #{protocols => [http2]};
extra(_Case) -> #{}.

routes(TestPid) ->
    [
        {~"/read", ?H, read},
        {~"/reject", ?H, reject},
        {~"/reject-held", ?H, {reject, TestPid}},
        {~"/has-body", ?H, has_body},
        {~"/pieces", ?H, pieces},
        {~"/chunks", ?H, chunks},
        #{path => ~"/gated", handler => ?H, state => {gated, ?GATED}, max_content_length => 100000},
        {~"/report", ?H, {report, TestPid}},
        {~"/retimed", ?H, {retimed, TestPid}},
        {~"/gated-report", ?H, {gated_report, ?GATED, TestPid}},
        {~"/piece-held", ?H, {piece_then_held_report, TestPid}},
        {~"/answer-first", ?H, {answer_first, ?GATED, TestPid}},
        {~"/stream-echo", ?H, stream_echo},
        {~"/read-then-stream", ?H, read_then_stream},
        {~"/echo-pieces", ?H, echo_pieces},
        #{path => ~"/small", handler => ?H, state => read, max_content_length => 2}
    ].

%% =============================================================================
%% Reading
%% =============================================================================

reads_the_body(Config) ->
    C0 = send_headers(open(Config), 1, ~"/read", [], false),
    C1 = send_data(C0, 1, ~"hello", true),
    ?assertMatch({[200], ~"5", end_stream, _}, response(C1, 1)).

reads_in_pieces(Config) ->
    %% 4 bytes a read across DATA boundaries: 4 + 4 + 2.
    C0 = send_headers(open(Config), 1, ~"/pieces", [], false),
    C1 = send_data(send_data(C0, 1, ~"hello", false), 1, ~"world", true),
    ?assertMatch({[200], ~"3:10", end_stream, _}, response(C1, 1)).

reads_chunk_by_chunk(Config) ->
    C0 = send_headers(open(Config), 1, ~"/chunks", [], false),
    C1 = send_data(send_data(C0, 1, ~"hello", false), 1, ~"world", true),
    {[200], Body, end_stream, _} = response(C1, 1),
    ?assertMatch([_, ~"10"], binary:split(Body, ~":")).

reads_data_as_it_arrives(Config) ->
    %% The 100 shows the handler's read is waiting: each DATA then reaches it
    %% as it arrives, before the body ends.
    C0 = send_headers(open(Config), 1, ~"/read", [{~"expect", ~"100-continue"}], false),
    {[100], <<>>, interim, C1} = response(C0, 1),
    {_, C2} = ping_sync(send_data(C1, 1, ~"hello", false)),
    C3 = send_data(C2, 1, ~"world", true),
    ?assertMatch({[200], ~"10", end_stream, _}, response(C3, 1)).

reads_nothing_without_a_body(Config) ->
    C = send_headers(open(Config), 1, ~"/read", [], true),
    ?assertMatch({[200], ~"0", end_stream, _}, response(C, 1)).

has_body_before_reading(Config) ->
    %% Known from the stream before any read: ended with its headers, or not.
    C0 = send_headers(open(Config), 1, ~"/has-body", [], true),
    {[200], ~"false", end_stream, C1} = response(C0, 1),
    C2 = send_data(send_headers(C1, 3, ~"/has-body", [], false), 3, ~"hello", true),
    ?assertMatch({[200], ~"true", end_stream, _}, response(C2, 3)).

trailers_end_the_body(Config) ->
    C0 = send_headers(open(Config), 1, ~"/read", [], false),
    C1 = send_trailers(send_data(C0, 1, ~"hello", false), 1),
    ?assertMatch({[200], ~"5", end_stream, _}, response(C1, 1)).

%% =============================================================================
%% Answering before the body
%% =============================================================================

answers_before_the_body(Config) ->
    %% The worker starts with the headers, answers without reading, and the
    %% client is asked to stop sending (RFC 9113 §8.1).
    C0 = send_headers(open(Config), 1, ~"/reject", [], false),
    {[401], ~"no", end_stream, C1} = response(C0, 1),
    ?assertMatch({no_error, _}, rst(C1, 1)).

expect_continue_asks_on_the_first_read(Config) ->
    C0 = send_headers(open(Config), 1, ~"/read", [{~"expect", ~"100-continue"}], false),
    {[100], <<>>, interim, C1} = response(C0, 1),
    C2 = send_data(C1, 1, ~"hello", true),
    ?assertMatch({[200], ~"5", end_stream, _}, response(C2, 1)).

streamed_answer_asks_for_the_body_first(Config) ->
    %% The handler starts a streamed answer before it reads the body: the 100
    %% comes first, not after the 200.
    C0 = send_headers(open(Config), 1, ~"/stream-echo", [{~"expect", ~"100-continue"}], false),
    {[100], <<>>, interim, C1} = response(C0, 1),
    C2 = send_data(C1, 1, ~"hello", true),
    ?assertMatch({[200], ~"hello", end_stream, _}, response(C2, 1)).

read_then_streamed_answer_gets_one_100(Config) ->
    %% The read asks for the body; the streamed answer after it sends no
    %% second 100.
    C0 = send_headers(open(Config), 1, ~"/read-then-stream", [{~"expect", ~"100-continue"}], false),
    {[100], <<>>, interim, C1} = response(C0, 1),
    C2 = send_data(C1, 1, ~"hello", true),
    ?assertMatch({[200], ~"hello", end_stream, _}, response(C2, 1)).

expect_continue_rejected_on_the_headers(Config) ->
    %% No 100: the 401 is the first answer, and the body is never asked for.
    Expect = [{~"expect", ~"100-continue"}, {~"content-length", ~"5"}],
    C0 = send_headers(open(Config), 1, ~"/reject", Expect, false),
    {[401], ~"no", end_stream, C1} = response(C0, 1),
    ?assertMatch({no_error, _}, rst(C1, 1)).

expect_continue_over_the_cap(Config) ->
    %% Over the cap on the declared length alone: 413 at once, no worker.
    Expect = [{~"expect", ~"100-continue"}, {~"content-length", ~"100"}],
    C = send_headers(open(Config), 1, ~"/read", Expect, false),
    ?assertMatch({[413], _, end_stream, _}, response(C, 1)).

%% =============================================================================
%% Caps
%% =============================================================================

body_over_the_cap_fails_the_read(Config) ->
    %% The handler sees the failed read and answers.
    C0 = send_headers(open(Config), 1, ~"/read", [], false),
    C1 = send_data(C0, 1, binary:copy(~"x", 100), true),
    ?assertMatch({[413], ~"content_length_too_large", end_stream, _}, response(C1, 1)).

route_cap_holds_the_read(Config) ->
    C0 = send_headers(open(Config), 1, ~"/small", [], false),
    C1 = send_data(C0, 1, ~"hello", true),
    ?assertMatch({[413], ~"content_length_too_large", end_stream, _}, response(C1, 1)).

stream_window_waits_for_the_reader(Config) ->
    %% 40000 bytes take the stream's window below its refill threshold. Until
    %% the handler reads them the stream's window stays spent; once it does,
    %% the window comes back.
    C0 = send_headers(open(Config), 1, ~"/gated", [], false),
    C1 = send_data(C0, 1, binary:copy(~"x", 40000), false),
    {Frames, C2} = ping_sync(C1),
    ?assertEqual([], [F || {window_update, 1, _} = F <- Frames]),
    ok = go(),
    {_, C3} = until(C2, fun
        ({window_update, 1, _}) -> true;
        (_) -> false
    end),
    C4 = send_data(C3, 1, <<>>, true),
    ?assertMatch({[200], ~"40000", end_stream, _}, response(C4, 1)).

window_comes_back_for_padding(Config) ->
    %% DATA carrying only padding (RFC 9113 §6.1) takes all of the stream's
    %% window before the handler reads. With nothing to deliver, the read
    %% gives that window back, or the client could never send the body.
    C0 = send_headers(open(Config), 1, ~"/gated", [], false),
    {_, C1} = ping_sync(send_padding(C0, 1, 65535)),
    ok = go(),
    {_, C2} = until(C1, fun
        ({window_update, 1, _}) -> true;
        (_) -> false
    end),
    C3 = send_data(C2, 1, ~"hello", true),
    ?assertMatch({[200], ~"5", end_stream, _}, response(C3, 1)).

window_comes_back_for_padding_between_reads(Config) ->
    %% The handler reads a first piece and holds; DATA carrying only padding
    %% then takes the rest of the stream's window. Its next read gives that
    %% window back.
    C0 = send_headers(open(Config), 1, ~"/piece-held", [], false),
    C1 = send_data(C0, 1, ~"0123456789", false),
    Handler =
        receive
            {held, Pid} -> Pid
        after 5000 -> ct:fail(never_held)
        end,
    {_, C2} = ping_sync(send_padding(C1, 1, 65535 - 10)),
    Handler ! go,
    {_, C3} = until(C2, fun
        ({window_update, 1, _}) -> true;
        (_) -> false
    end),
    C4 = send_data(C3, 1, ~"hello", true),
    ?assertMatch({[200], ~"ok", end_stream, _}, response(C4, 1)),
    ?assertEqual({ok, 5}, read_result()).

first_read_grants_no_window(Config) ->
    %% A stream opens at the RFC's 65535 (§6.9.2), below the default 16 MB
    %% peak. A read before any DATA arrives (the 100 shows it is waiting)
    %% grants nothing, before the 100 or after it.
    C0 = send_headers(open(Config), 1, ~"/read", [{~"expect", ~"100-continue"}], false),
    {Before, C1} = until(C0, fun
        ({headers, 1, _, _}) -> true;
        (_) -> false
    end),
    {headers, 1, _, Interim} = lists:last(Before),
    ?assertEqual({~":status", ~"100"}, lists:keyfind(~":status", 1, Interim)),
    {After, C2} = ping_sync(C1),
    ?assertEqual([], [F || {window_update, 1, _} = F <- Before ++ After]),
    C3 = send_data(C2, 1, ~"hello", true),
    ?assertMatch({[200], ~"5", end_stream, _}, response(C3, 1)).

content_length_overrun_resets(Config) ->
    C0 = send_headers(open(Config), 1, ~"/read", [{~"content-length", ~"3"}], false),
    C1 = send_data(C0, 1, ~"hello", false),
    ?assertMatch({protocol_error, _}, rst(C1, 1)).

content_length_shortfall_resets(Config) ->
    C0 = send_headers(open(Config), 1, ~"/read", [{~"content-length", ~"10"}], false),
    C1 = send_data(C0, 1, ~"hello", true),
    ?assertMatch({protocol_error, _}, rst(C1, 1)).

malformed_content_length_resets(Config) ->
    C = send_headers(open(Config), 1, ~"/read", [{~"content-length", ~"abc"}], false),
    ?assertMatch({protocol_error, _}, rst(C, 1)).

%% =============================================================================
%% Reading while answering
%% =============================================================================

full_duplex_echo(Config) ->
    %% The handler answers each piece of the body while the request is
    %% still open: the client sends the next piece only once the answer
    %% to the last one came back, so neither side waits for the other's
    %% end.
    C0 = send_headers(open(Config), 1, ~"/echo-pieces", [], false),
    {_, C1} = until(C0, fun
        ({headers, 1, _, _}) -> true;
        (_) -> false
    end),
    C2 = echoed(send_data(C1, 1, ~"one", false), ~"one"),
    C3 = echoed(send_data(C2, 1, ~"two", false), ~"two"),
    ?assertMatch({[], <<>>, end_stream, _}, response(send_data(C3, 1, <<>>, true), 1)).

%% =============================================================================
%% Ending the read
%% =============================================================================

reset_while_reading(Config) ->
    %% The 100 shows the handler's read is waiting on the connection.
    C0 = send_headers(open(Config), 1, ~"/report", [{~"expect", ~"100-continue"}], false),
    {[100], <<>>, interim, C1} = response(C0, 1),
    _ = send_rst(C1, 1),
    ?assertEqual({error, closed}, read_result()).

reset_before_reading(Config) ->
    C0 = send_headers(open(Config), 1, ~"/gated-report", [], false),
    {_, _} = ping_sync(send_rst(C0, 1)),
    ok = go(),
    ?assertEqual({error, closed}, read_result()).

read_times_out(Config) ->
    _ = send_headers(open(Config), 1, ~"/report", [], false),
    ?assertEqual({error, request_timeout}, read_result()).

moved_deadline_ends_the_read(Config) ->
    %% The handler gives its reads no time (`roadrunner_req:set_body_timeout/2`),
    %% though the listener's `request_timeout` would: the read times out at
    %% once, and the DATA that comes later is not handed to it.
    C0 = send_headers(open(Config), 1, ~"/retimed", [], false),
    ?assertEqual({error, request_timeout}, read_result()),
    {_, _} = ping_sync(send_data(C0, 1, ~"body", true)).

body_after_the_answer_is_dropped(Config) ->
    %% The response ends before the client's body: reading then fails, the
    %% body that still comes is dropped, and the stream closes cleanly once
    %% the client ends it, leaving the connection serving.
    C0 = send_headers(open(Config), 1, ~"/answer-first", [], false),
    {[200], ~"done", end_stream, C1} = response(C0, 1),
    receive
        {read_after_answer, Result} -> ?assertEqual({error, closed}, Result)
    after 5000 -> ct:fail(no_read_after_answer)
    end,
    C2 = send_data(send_data(C1, 1, ~"late", false), 1, ~"end", true),
    {_, C3} = ping_sync(C2),
    ok = go(),
    C4 = send_data(send_headers(C3, 3, ~"/read", [], false), 3, ~"ok", true),
    ?assertMatch({[200], ~"2", end_stream, _}, response(C4, 3)).

held_answer_ends_the_body(Config) ->
    %% The answer waits for the client's window, its handler gone by then,
    %% while the body is still coming. Once the answer is out the client is
    %% asked to stop (RFC 9113 §8.1), and what it still sends, trailers
    %% included, is ignored and leaves the connection serving.
    #{sock := Sock} = C0 = open(Config),
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({settings, 0, [{4, 0}]})),
    C1 = send_headers(C0, 1, ~"/reject-held", [], false),
    Worker =
        receive
            {rejecting, Pid} -> Pid
        after 5000 -> ct:fail(no_handler)
        end,
    Ref = monitor(process, Worker),
    receive
        {'DOWN', Ref, process, Worker, _} -> ok
    after 5000 -> ct:fail(handler_still_there)
    end,
    {_, C2} = ping_sync(C1),
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({window_update, 1, 10})),
    {[], ~"no", end_stream, C3} = response(C2, 1),
    {no_error, C4} = rst(C3, 1),
    C5 = send_trailers(send_data(C4, 1, ~"late", false), 1),
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({settings, 0, [{4, 100}]})),
    C6 = send_data(send_headers(C5, 3, ~"/read", [], false), 3, ~"ok", true),
    ?assertMatch({[200], ~"2", end_stream, _}, response(C6, 3)).

%% =============================================================================
%% Helpers
%% =============================================================================

open(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", roadrunner_http2_frame:encode({settings, 0, []})
    ]),
    #{
        sock => Sock,
        buf => <<>>,
        enc => roadrunner_http2_hpack:new_encoder(4096),
        dec => roadrunner_http2_hpack:new_decoder(4096)
    }.

send_headers(#{sock := Sock, enc := Enc} = C, StreamId, Path, Extra, EndStream) ->
    Fields = [
        {~":method", ~"POST"},
        {~":scheme", ~"http"},
        {~":authority", ~"x"},
        {~":path", Path}
        | Extra
    ],
    {Block, Enc1} = roadrunner_http2_hpack:encode(Fields, Enc),
    ok = gen_tcp:send(
        Sock, roadrunner_http2_frame:encode({headers, StreamId, flags(EndStream), undefined, Block})
    ),
    C#{enc := Enc1}.

send_trailers(#{sock := Sock, enc := Enc} = C, StreamId) ->
    {Block, Enc1} = roadrunner_http2_hpack:encode([{~"x-checksum", ~"1"}], Enc),
    ok = gen_tcp:send(
        Sock, roadrunner_http2_frame:encode({headers, StreamId, flags(true), undefined, Block})
    ),
    C#{enc := Enc1}.

flags(true) -> 16#04 bor 16#01;
flags(false) -> 16#04.

%% DATA frames of at most 16384 bytes, the last one ending the stream when
%% `EndStream`.
send_data(#{sock := Sock} = C, StreamId, Bin, EndStream) ->
    ok = gen_tcp:send(Sock, data_frames(StreamId, Bin, EndStream)),
    C.

data_frames(StreamId, <<Chunk:16384/binary, Rest/binary>>, EndStream) when Rest =/= <<>> ->
    [
        roadrunner_http2_frame:encode({data, StreamId, 0, Chunk})
        | data_frames(StreamId, Rest, EndStream)
    ];
data_frames(StreamId, Bin, EndStream) ->
    Flags =
        case EndStream of
            true -> 16#01;
            false -> 0
        end,
    [roadrunner_http2_frame:encode({data, StreamId, Flags, Bin})].

%% DATA frames carrying only padding (RFC 9113 §6.1) that take `N` bytes of
%% the stream's window: each a pad-length byte and up to 255 bytes of
%% padding.
send_padding(#{sock := Sock} = C, StreamId, N) ->
    ok = gen_tcp:send(Sock, padding_frames(StreamId, N)),
    C.

padding_frames(StreamId, N) when N > 256 ->
    [padded(StreamId, 255) | padding_frames(StreamId, N - 256)];
padding_frames(StreamId, N) ->
    [padded(StreamId, N - 1)].

padded(StreamId, Pad) ->
    roadrunner_http2_frame:encode({data, StreamId, 16#08, <<Pad, 0:(Pad * 8)>>}).

send_rst(#{sock := Sock} = C, StreamId) ->
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({rst_stream, StreamId, cancel})),
    C.

%% Send a PING and collect every frame up to its ACK: the server handles
%% frames in order, so whatever it does about frames sent before the PING
%% is in what comes back first.
ping_sync(#{sock := Sock} = C) ->
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({ping, 0, <<1:64>>})),
    until(C, fun
        ({ping, 1, _}) -> true;
        (_) -> false
    end).

%% Let the gated handler go on, once it has registered.
go() ->
    go(erlang:monotonic_time(millisecond) + 5000).

go(Deadline) ->
    case whereis(?GATED) of
        undefined ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> go(Deadline);
                false -> ct:fail(gated_handler_never_registered)
            end;
        Pid ->
            Pid ! go,
            ok
    end.

read_result() ->
    receive
        {read_result, Result} -> Result
    after 5000 -> ct:fail(no_read_result)
    end.

%% Stream `StreamId`'s statuses, body and how it ended so far: `end_stream`,
%% `interim` (a 1xx came, the stream goes on) or `{rst, Code}`.
response(C, StreamId) ->
    response(C, StreamId, [], <<>>).

response(C, StreamId, Statuses, Body) ->
    case next_frame(C) of
        {{headers, StreamId, Flags, Headers}, C1} ->
            {_, Status} = lists:keyfind(~":status", 1, Headers),
            Statuses1 = Statuses ++ [binary_to_integer(Status)],
            case {binary_to_integer(Status), Flags band 16#01} of
                {S, _} when S < 200 -> {Statuses1, Body, interim, C1};
                {_, 0} -> response(C1, StreamId, Statuses1, Body);
                {_, _} -> {Statuses1, Body, end_stream, C1}
            end;
        {{data, StreamId, Flags, Data, _}, C1} ->
            Body1 = <<Body/binary, Data/binary>>,
            case Flags band 16#01 of
                0 -> response(C1, StreamId, Statuses, Body1);
                _ -> {Statuses, Body1, end_stream, C1}
            end;
        {{rst_stream, StreamId, Code}, C1} ->
            {Statuses, Body, {rst, Code}, C1};
        {_Other, C1} ->
            response(C1, StreamId, Statuses, Body)
    end.

%% The code of the next RST_STREAM on `StreamId`.
rst(C, StreamId) ->
    {Frames, C1} = until(C, fun
        ({rst_stream, Id, _}) -> Id =:= StreamId;
        (_) -> false
    end),
    {rst_stream, StreamId, Code} = lists:last(Frames),
    {Code, C1}.

%% Wait for stream 1's DATA carrying `Bin`.
echoed(C, Bin) ->
    {_, C1} = until(C, fun
        ({data, 1, _, Data, _}) -> Data =:= Bin;
        (_) -> false
    end),
    C1.

until(C, Pred) ->
    until(C, Pred, []).

until(C, Pred, Acc) ->
    {Frame, C1} = next_frame(C),
    case Pred(Frame) of
        true -> {lists:reverse([Frame | Acc]), C1};
        false -> until(C1, Pred, [Frame | Acc])
    end.

next_frame(#{sock := Sock, buf := Buf, dec := Dec} = C) ->
    case roadrunner_http2_frame:parse(Buf, 16384) of
        {ok, {headers, StreamId, Flags, _Priority, Block}, Rest} ->
            {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
            {{headers, StreamId, Flags, Headers}, C#{buf := Rest, dec := Dec1}};
        {ok, Frame, Rest} ->
            {Frame, C#{buf := Rest}};
        _More ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            next_frame(C#{buf := <<Buf/binary, Data/binary>>})
    end.
