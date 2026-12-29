-module(roadrunner_h3_manual_body_SUITE).
-moduledoc """
Manual body mode over HTTP/3: the worker starts at the end of the headers and
reads the body as it arrives, the stream's QUIC credit given back only as it
reads. The handler is `roadrunner_manual_body_handler`; each route's state
picks what it does with the body.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    reads_the_body/1,
    reads_a_body_that_came_whole_in_pieces/1,
    body_that_came_whole_over_the_cap_gets_413/1,
    reads_data_as_it_arrives/1,
    reads_data_before_its_frame_is_whole/1,
    reads_nothing_without_a_body/1,
    has_body_before_reading/1,
    trailers_end_the_body/1,
    answers_before_the_body/1,
    expect_continue_asks_on_the_first_read/1,
    streamed_answer_asks_for_the_body_first/1,
    read_then_streamed_answer_gets_one_100/1,
    expect_continue_rejected_on_the_headers/1,
    expect_continue_over_the_cap_gets_413/1,
    other_expectations_get_no_100/1,
    reset_after_the_answer_is_not_answered/1,
    body_over_the_cap_fails_the_read/1,
    credit_waits_for_the_reader/1,
    credit_comes_back_as_the_reader_reads/1,
    credit_comes_back_for_a_frame_still_arriving/1,
    credit_comes_back_for_frames_with_no_body/1,
    credit_counts_the_headers/1,
    content_length_overrun_resets/1,
    malformed_content_length_resets/1,
    reset_while_reading/1,
    stop_sending_fails_the_read_and_keeps_the_conn/1,
    reset_of_a_stopped_stream/1,
    read_of_a_stopped_stream/1,
    read_times_out/1,
    body_withdraw_of_a_gone_stream_is_answered/1,
    parked_until_a_slot_frees/1,
    stop_sending_withdraws_a_parked_request/1,
    a_wrong_body_withdraws_a_parked_request/1,
    stop_sending_after_the_answer_changes_nothing/1,
    write_after_a_short_body_fails/1,
    stop_sending_drops_a_waiting_send/1,
    connection_close_fails_a_waiting_send/1,
    post_after_a_close_reports_it/1,
    post_reports_a_close_while_its_body_waits/1,
    post_reports_its_own_close/1
]).

-define(H, roadrunner_manual_body_handler).
-define(GATED, roadrunner_h3_manual_gated).
%% RFC 9114 §8.1.
-define(H3_REQUEST_CANCELLED, 16#10c).
-define(H3_MESSAGE_ERROR, 16#10e).
-define(H3_STREAM_CREATION_ERROR, 16#103).
%% RFC 9000 §20.1 FLOW_CONTROL_ERROR.
-define(FLOW_CONTROL_ERROR, 16#3).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        reads_the_body,
        reads_a_body_that_came_whole_in_pieces,
        body_that_came_whole_over_the_cap_gets_413,
        reads_data_as_it_arrives,
        reads_data_before_its_frame_is_whole,
        reads_nothing_without_a_body,
        has_body_before_reading,
        trailers_end_the_body,
        answers_before_the_body,
        expect_continue_asks_on_the_first_read,
        streamed_answer_asks_for_the_body_first,
        read_then_streamed_answer_gets_one_100,
        expect_continue_rejected_on_the_headers,
        expect_continue_over_the_cap_gets_413,
        other_expectations_get_no_100,
        reset_after_the_answer_is_not_answered,
        body_over_the_cap_fails_the_read,
        credit_waits_for_the_reader,
        credit_comes_back_as_the_reader_reads,
        credit_comes_back_for_a_frame_still_arriving,
        credit_comes_back_for_frames_with_no_body,
        credit_counts_the_headers,
        content_length_overrun_resets,
        malformed_content_length_resets,
        reset_while_reading,
        stop_sending_fails_the_read_and_keeps_the_conn,
        reset_of_a_stopped_stream,
        read_of_a_stopped_stream,
        read_times_out,
        body_withdraw_of_a_gone_stream_is_answered,
        parked_until_a_slot_frees,
        stop_sending_withdraws_a_parked_request,
        a_wrong_body_withdraws_a_parked_request,
        stop_sending_after_the_answer_changes_nothing,
        write_after_a_short_body_fails,
        stop_sending_drops_a_waiting_send,
        connection_close_fails_a_waiting_send,
        post_after_a_close_reports_it,
        post_reports_a_close_while_its_body_waits,
        post_reports_its_own_close
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            #{
                port => 0,
                protocols => [http3],
                tls => roadrunner_test_certs:server_opts(),
                body_buffering => manual,
                max_content_length => 64,
                routes => routes(self())
            },
            extra(Case)
        )
    ),
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), client(Case)
    ),
    [{conn, Conn} | Config].

end_per_testcase(_Case, Config) ->
    _ = roadrunner_quic_test_h3:close(?config(conn, Config)),
    case whereis(?GATED) of
        undefined -> ok;
        Pid -> exit(Pid, kill)
    end,
    ok = roadrunner_listener:stop(?MODULE).

extra(read_times_out) ->
    #{request_timeout => 100};
extra(parked_until_a_slot_frees) ->
    #{max_concurrent_requests => 1, overload_mode => {queue, #{max_queued => 4, timeout => 5000}}};
extra(stop_sending_withdraws_a_parked_request) ->
    extra(parked_until_a_slot_frees);
extra(a_wrong_body_withdraws_a_parked_request) ->
    extra(parked_until_a_slot_frees);
extra(_Case) ->
    #{}.

%% The client tells the test when a send waits for the server's credit;
%% the one case that sends past that credit ignores it instead.
client(credit_waits_for_the_reader) ->
    #{ignore_credit => true};
client(_Case) ->
    #{blocked_events => true}.

routes(TestPid) ->
    [
        {~"/read", ?H, read},
        {~"/has-body", ?H, has_body},
        {~"/pieces", ?H, pieces},
        {~"/echo-pieces", ?H, echo_pieces},
        {~"/reject", ?H, reject},
        #{path => ~"/gated", handler => ?H, state => {gated, ?GATED}, max_content_length => 500000},
        {~"/gated-small", ?H, {gated, ?GATED}},
        #{
            path => ~"/held-unread",
            handler => ?H,
            state => {held_unread, TestPid},
            max_content_length => 500000
        },
        #{
            path => ~"/gated-pieces",
            handler => ?H,
            state => {gated_pieces, ?GATED, TestPid},
            max_content_length => 500000
        },
        {~"/report", ?H, {report, TestPid}},
        {~"/stream-after-read", ?H, {stream_after_read, TestPid}},
        {~"/stream-echo", ?H, stream_echo},
        {~"/read-then-stream", ?H, read_then_stream}
    ].

%% =============================================================================
%% Reading
%% =============================================================================

reads_the_body(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", true),
    ?assertMatch({200, _, ~"5"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

%% HEADERS, DATA and FIN in one send: the request arrives whole before it
%% is dispatched, and its body is still read in pieces of the length asked
%% for, as one still arriving is.
reads_a_body_that_came_whole_in_pieces(Config) ->
    Conn = ?config(conn, Config),
    StreamId = send_whole(Conn, ~"/pieces", ~"hello world!"),
    ?assertMatch({200, _, ~"3:12"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

%% Over the cap, a body that came whole is refused before dispatch.
body_that_came_whole_over_the_cap_gets_413(Config) ->
    Conn = ?config(conn, Config),
    StreamId = send_whole(Conn, ~"/read", binary:copy(~"x", 100)),
    ?assertMatch({413, _, _}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

reads_data_as_it_arrives(Config) ->
    %% The 100 shows the handler's read is waiting: each DATA then reaches it
    %% as it arrives, before the body ends.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", [{~"expect", ~"100-continue"}]),
    ok = interim_100(Conn, StreamId),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", false),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"world", true),
    ?assertMatch({200, _, ~"10"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

reads_data_before_its_frame_is_whole(Config) ->
    %% Half of a DATA frame's payload reaches the handler, which sends it
    %% back before the other half comes.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/echo-pieces", []),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, <<0, 10, "hello">>, false),
    Answer = answered(Conn, StreamId, ~"hello", <<>>),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, ~"world", true),
    _ = answered(Conn, StreamId, ~"helloworld", Answer).

reads_nothing_without_a_body(Config) ->
    Conn = ?config(conn, Config),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"/read")),
    ?assertMatch({200, _, ~"0"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

has_body_before_reading(Config) ->
    %% Known from the stream before any read: ended with its headers, or not.
    Conn = ?config(conn, Config),
    {ok, Empty} = roadrunner_quic_test_h3:open_request(Conn, headers(~"/has-body")),
    ?assertMatch({200, _, ~"false"}, roadrunner_quic_test_h3:collect(Conn, Empty)),
    ?assertMatch({200, _, ~"true"}, post(Conn, ~"/has-body", ~"hello")).

trailers_end_the_body(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", false),
    Trailers = roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode([{~"x-sum", ~"1"}])),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, iolist_to_binary(Trailers), true),
    ?assertMatch({200, _, ~"5"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

%% =============================================================================
%% Answering before the body
%% =============================================================================

answers_before_the_body(Config) ->
    %% The handler answers without reading; what the client still sends on
    %% the stream is dropped, not read as a new request, and the connection
    %% goes on serving.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/reject", []),
    ?assertMatch({401, _, ~"no"}, roadrunner_quic_test_h3:collect(Conn, StreamId)),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"late", true),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

reset_after_the_answer_is_not_answered(Config) ->
    %% The handler answered (FIN out) while the client was still sending,
    %% and the client resets its side, as one told to stop sending does:
    %% the response is complete, so nothing is reset back.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/reject", []),
    ?assertMatch({401, _, ~"no"}, roadrunner_quic_test_h3:collect(Conn, StreamId)),
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")),
    receive
        {quic_test_stream_reset, Conn, StreamId, Code} -> ct:fail({reset_back, Code})
    after 0 -> ok
    end.

expect_continue_asks_on_the_first_read(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", [{~"expect", ~"100-continue"}]),
    ok = interim_100(Conn, StreamId),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", true),
    ?assertMatch({200, _, ~"5"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

streamed_answer_asks_for_the_body_first(Config) ->
    %% The handler starts a streamed answer before it reads the body: the 100
    %% comes first, not after the 200.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/stream-echo", [{~"expect", ~"100-continue"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", true),
    ?assertEqual({[100, 200], ~"hello"}, statuses_and_body(Conn, StreamId)).

read_then_streamed_answer_gets_one_100(Config) ->
    %% The read asks for the body; the streamed answer after it sends no
    %% second 100.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read-then-stream", [{~"expect", ~"100-continue"}]),
    ok = interim_100(Conn, StreamId),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", true),
    ?assertEqual({[200], ~"hello"}, statuses_and_body(Conn, StreamId)).

expect_continue_rejected_on_the_headers(Config) ->
    %% No 100: the 401 is the first answer, and the body is never asked for.
    Conn = ?config(conn, Config),
    Expect = [{~"expect", ~"100-continue"}, {~"content-length", ~"5"}],
    StreamId = open(Conn, ~"/reject", Expect),
    ?assertMatch({401, _, ~"no"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

expect_continue_over_the_cap_gets_413(Config) ->
    %% The declared length settles it: the connection answers, not the
    %% handler, whose own 413 names the failed read.
    Conn = ?config(conn, Config),
    Expect = [{~"expect", ~"100-continue"}, {~"content-length", ~"65"}],
    StreamId = open(Conn, ~"/read", Expect),
    ?assertEqual({[413], ~"Payload Too Large"}, statuses_and_body(Conn, StreamId)).

other_expectations_get_no_100(Config) ->
    %% RFC 9110 §10.1.1: an expectation the server does not know is refused
    %% from the headers, and an empty `Expect` asks for nothing, so the body
    %% is read with no 100 first.
    Conn = ?config(conn, Config),
    Unknown = open(Conn, ~"/read", [{~"expect", ~"a-miracle"}]),
    ?assertEqual({[417], <<>>}, statuses_and_body(Conn, Unknown)),
    Empty = open(Conn, ~"/read", [{~"expect", <<>>}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, Empty, ~"hello", true),
    ?assertEqual({[200], ~"5"}, statuses_and_body(Conn, Empty)).

%% =============================================================================
%% Caps and credit
%% =============================================================================

body_over_the_cap_fails_the_read(Config) ->
    %% Past the cap while the handler is not reading yet: the rest of the body
    %% is dropped, and the handler's read fails when it comes.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated-small", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, binary:copy(~"x", 100), false),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"more", true),
    {_, _, _} = post(Conn, ~"/read", ~"sync"),
    ok = go(),
    ?assertMatch(
        {413, _, ~"content_length_too_large"}, roadrunner_quic_test_h3:collect(Conn, StreamId)
    ).

credit_waits_for_the_reader(Config) ->
    %% The handler has not read yet, so the stream's 262144-byte window is
    %% never granted again: a client that sends past it anyway is a
    %% flow-control error.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, binary:copy(~"x", 270000), false),
    receive
        {quic_test_closed, Conn, Code} -> ?assertEqual(?FLOW_CONTROL_ERROR, Code)
    after 5000 -> ct:fail(no_flow_control_error)
    end.

credit_comes_back_as_the_reader_reads(Config) ->
    %% Once the handler reads, the stream's credit comes back: the client
    %% goes on past its first window.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated-pieces", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, binary:copy(~"x", 200000), false),
    ok = go(),
    receive
        first_piece -> ok
    after 5000 -> ct:fail(no_first_piece)
    end,
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, binary:copy(~"y", 200000), true),
    ?assertMatch({200, _, ~"400000"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

credit_comes_back_for_a_frame_still_arriving(Config) ->
    %% One DATA frame larger than the stream's window, the window all in
    %% before the handler reads: the read gives back the credit of the
    %% frame's bytes so far, or the client could never send the rest of it.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", []),
    ok = read_past_the_window(Conn, StreamId, binary:copy(~"x", 300000)),
    ?assertMatch({200, _, ~"300000"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

credit_comes_back_for_frames_with_no_body(Config) ->
    %% A frame of a reserved type (RFC 9114 §7.2.8), which carries no body,
    %% ends right at the stream's window before the handler reads: the read
    %% gives its credit back, or the client could never send the body.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", []),
    Headers = iolist_size(
        roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(headers(~"/gated")))
    ),
    %% The type (one byte) and a four-byte length come before the payload.
    Payload = 262144 - Headers - 5,
    Reserved = [16#21, roadrunner_quic_varint:encode(Payload), binary:copy(<<0>>, Payload)],
    ?assertEqual(262144, Headers + iolist_size(Reserved)),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, Reserved, false),
    ok = read_past_the_window(Conn, StreamId, ~"body"),
    ?assertMatch({200, _, ~"4"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

credit_counts_the_headers(Config) ->
    %% The credit given back covers every byte of the stream, its HEADERS
    %% frame too, so a reader never shrinks its own window.
    Conn = ?config(conn, Config),
    1 = erlang:trace_pattern({roadrunner_quic, consumed, 3}, true, [global]),
    _ = erlang:trace(all, true, [call]),
    try
        StreamId = open(Conn, ~"/gated", []),
        ok = go(),
        Body = binary:copy(~"x", 1000),
        ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, Body, false),
        Sent =
            iolist_size(
                roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(headers(~"/gated")))
            ) +
                iolist_size(roadrunner_quic_h3_frame:encode_data(Body)),
        ?assertEqual(Sent, given_back(StreamId, Sent, 0)),
        ok = roadrunner_quic_test_conn:send(Conn, StreamId, <<>>, true),
        ?assertMatch({200, _, ~"1000"}, roadrunner_quic_test_h3:collect(Conn, StreamId))
    after
        _ = erlang:trace(all, false, [call]),
        _ = erlang:trace_pattern({roadrunner_quic, consumed, 3}, false, [global])
    end.

content_length_overrun_resets(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", [{~"content-length", ~"3"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", false),
    ?assertEqual(?H3_MESSAGE_ERROR, reset_code(Conn, StreamId)).

malformed_content_length_resets(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/read", [{~"content-length", ~"abc"}]),
    ?assertEqual(?H3_MESSAGE_ERROR, reset_code(Conn, StreamId)),
    %% No 100 asks for a body of no known length.
    Expecting = open(Conn, ~"/read", [{~"expect", ~"100-continue"}, {~"content-length", ~"abc"}]),
    ?assertEqual(?H3_MESSAGE_ERROR, reset_code(Conn, Expecting)),
    receive
        {quic_test_stream, Conn, Expecting, Bytes, _} -> ct:fail({answered, Bytes})
    after 0 -> ok
    end.

%% =============================================================================
%% Ending the read
%% =============================================================================

reset_while_reading(Config) ->
    %% The 100 shows the handler's read is waiting on the connection.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/report", [{~"expect", ~"100-continue"}]),
    ok = interim_100(Conn, StreamId),
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertEqual({error, closed}, read_result()).

stop_sending_fails_the_read_and_keeps_the_conn(Config) ->
    %% The client stops reading the answer (STOP_SENDING alone) while the
    %% handler waits on its body: the read fails, and what the client still
    %% sends is dropped once the handler ends, not taken for a new request.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/report", [{~"expect", ~"100-continue"}]),
    ok = interim_100(Conn, StreamId),
    ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertEqual({error, closed}, read_result()),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"late body", true),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

reset_of_a_stopped_stream(Config) ->
    %% A malformed body stops the stream while its handler is still waiting:
    %% the client's reset then ends it, and the handler's read fails.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", [{~"content-length", ~"3"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", false),
    ?H3_MESSAGE_ERROR = reset_code(Conn, StreamId),
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    {_, _, _} = post(Conn, ~"/read", ~"sync"),
    ok = go(),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

read_of_a_stopped_stream(Config) ->
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", [{~"content-length", ~"3"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", false),
    ?H3_MESSAGE_ERROR = reset_code(Conn, StreamId),
    ok = go(),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"tail", true),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

body_withdraw_of_a_gone_stream_is_answered(Config) ->
    %% A timed-out read takes its demand back; for a stream already gone
    %% the connection still answers, so the read does not wait.
    Conn = ?config(conn, Config),
    {200, _, _} = post(Conn, ~"/read", ~"ok"),
    [Loop | _] = [
        P
     || P <- processes(),
        {roadrunner_conn_loop_http3, _, _} <- [proc_lib:get_label(P)]
    ],
    Loop ! {roadrunner_body_withdraw, self(), 999_999},
    receive
        {roadrunner_body_withdrawn, 999_999} -> ok
    after 5000 -> ct:fail(no_withdraw_answer)
    end.

read_times_out(Config) ->
    Conn = ?config(conn, Config),
    _ = open(Conn, ~"/report", []),
    ?assertEqual({error, request_timeout}, read_result()).

parked_until_a_slot_frees(Config) ->
    %% One request at a time: the second, parked for the slot, keeps
    %% receiving its body and reads it once the first lets go.
    Conn = ?config(conn, Config),
    First = open(Conn, ~"/gated", []),
    ok = wait_gated(),
    Second = open(Conn, ~"/read", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, Second, ~"hello", true),
    ok = roadrunner_quic_test_h3:send_data(Conn, First, ~"a", true),
    ok = go(),
    ?assertMatch({200, _, ~"1"}, roadrunner_quic_test_h3:collect(Conn, First)),
    ?assertMatch({200, _, ~"5"}, roadrunner_quic_test_h3:collect(Conn, Second)).

stop_sending_withdraws_a_parked_request(Config) ->
    %% A request parked for the slot, its body complete, whose client stops
    %% reading the answer: it leaves the queue, so the slot the first lets
    %% go of serves the next request. Were it dispatched, the parked
    %% `/gated` would hold the slot and the last request would wait.
    Conn = ?config(conn, Config),
    First = open(Conn, ~"/gated", []),
    ok = wait_gated(),
    Parked = open(Conn, ~"/gated", []),
    ok = roadrunner_quic_test_h3:send_data(Conn, Parked, ~"x", true),
    ok = roadrunner_quic_test_conn:stop_sending(Conn, Parked, ?H3_REQUEST_CANCELLED),
    ?assertEqual(?H3_REQUEST_CANCELLED, reset_code(Conn, Parked)),
    ok = roadrunner_quic_test_h3:send_data(Conn, First, ~"a", true),
    ok = go(),
    ?assertMatch({200, _, ~"1"}, roadrunner_quic_test_h3:collect(Conn, First)),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

a_wrong_body_withdraws_a_parked_request(Config) ->
    %% The same for one that the server resets, as more of its body comes than
    %% it said.
    Conn = ?config(conn, Config),
    First = open(Conn, ~"/gated", []),
    ok = wait_gated(),
    Parked = open(Conn, ~"/gated", [{~"content-length", ~"1"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, Parked, ~"xyz", false),
    ?assertEqual(?H3_MESSAGE_ERROR, reset_code(Conn, Parked)),
    ok = roadrunner_quic_test_h3:send_data(Conn, First, ~"a", true),
    ok = go(),
    ?assertMatch({200, _, ~"1"}, roadrunner_quic_test_h3:collect(Conn, First)),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")).

stop_sending_after_the_answer_changes_nothing(Config) ->
    %% The handler answered before the body, so the server asked the client
    %% to stop sending and discards the rest. A STOP_SENDING from the client
    %% then, for an answer already complete, is not answered with another
    %% request to stop.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/reject", []),
    ?assertMatch({401, _, ~"no"}, roadrunner_quic_test_h3:collect(Conn, StreamId)),
    receive
        {quic_test_stop_sending, Conn, StreamId, _} -> ok
    after 5000 -> ct:fail(no_stop_sending)
    end,
    ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertMatch({200, _, ~"2"}, post(Conn, ~"/read", ~"ok")),
    receive
        {quic_test_stop_sending, Conn, StreamId, _} = Again -> ct:fail({stopped_again, Again})
    after 0 -> ok
    end.

write_after_a_short_body_fails(Config) ->
    %% A body shorter than its `content-length` fails the read and the
    %% server resets the stream; the handler, still running, finds its
    %% writes failing rather than seemingly sent.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/stream-after-read", [{~"content-length", ~"10"}]),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"four", true),
    ?assertMatch({error, _}, read_result()),
    receive
        {write_result, Write} -> ?assertMatch({error, _}, Write)
    after 5000 -> ct:fail(no_write_result)
    end.

stop_sending_drops_a_waiting_send(Config) ->
    %% The handler answers without reading while the client waits for
    %% credit, so the server asks the client to stop sending (RFC 9000
    %% §3.5): what the client still waits to send is dropped and its send
    %% answered.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/held-unread", []),
    ok = waiting_send(Conn, StreamId, binary:copy(~"x", 300000)),
    Handler =
        receive
            {held, Pid} -> Pid
        after 5000 -> ct:fail(never_held)
        end,
    Handler ! go,
    ?assertEqual(ok, send_answer()),
    ?assertMatch({200, _, ~"ok"}, roadrunner_quic_test_h3:collect(Conn, StreamId)).

connection_close_fails_a_waiting_send(Config) ->
    %% The server closes the connection while the client waits for credit
    %% (a second control stream, RFC 9114 §6.2.1): the send fails at once.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", []),
    ok = waiting_send(Conn, StreamId, binary:copy(~"x", 300000)),
    ok = second_control_stream(Conn),
    receive
        {quic_test_closed, Conn, Code} -> ?assertEqual(?H3_STREAM_CREATION_ERROR, Code)
    after 5000 -> ct:fail(not_closed)
    end,
    ?assertEqual({error, closed}, send_answer()).

post_after_a_close_reports_it(Config) ->
    %% A POST after the server closed the connection, its body more than the
    %% credit a stream starts with, which nothing raises after a close: it
    %% ends with the close at once, not with a send that waits it out.
    Conn = ?config(conn, Config),
    StreamId = open(Conn, ~"/gated", []),
    ok = second_control_stream(Conn),
    Closed = {error, {closed, ?H3_STREAM_CREATION_ERROR}},
    ?assertEqual(Closed, roadrunner_quic_test_h3:collect(Conn, StreamId)),
    ?assertEqual(
        Closed, roadrunner_quic_test_h3:post(Conn, ~"/gated", binary:copy(~"x", 300000))
    ).

post_reports_a_close_while_its_body_waits(Config) ->
    %% The server closes the connection while a POST's body waits for credit
    %% (the gated handler reads none of it): the POST ends with the close, as
    %% `collect/2` reports it.
    Conn = ?config(conn, Config),
    ok = when_blocked(Conn, fun() -> ok = second_control_stream(Conn) end),
    ?assertEqual(
        {error, {closed, ?H3_STREAM_CREATION_ERROR}},
        roadrunner_quic_test_h3:post(Conn, ~"/gated", binary:copy(~"x", 300000))
    ).

post_reports_its_own_close(Config) ->
    %% The client is closed from another process while a POST's body waits
    %% for credit: with no close of the server's to report, the POST fails
    %% with the send's own error rather than waiting out a response.
    Conn = ?config(conn, Config),
    ok = when_blocked(Conn, fun() -> ok = roadrunner_quic_test_h3:close(Conn) end),
    ?assertEqual(
        {error, closed}, roadrunner_quic_test_h3:post(Conn, ~"/gated", binary:copy(~"x", 300000))
    ).

%% =============================================================================
%% Helpers
%% =============================================================================

%% A whole request (HEADERS, one DATA, FIN) in a single stream send.
send_whole(Conn, Path, Body) ->
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    Frames = [
        roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(headers(Path))),
        roadrunner_quic_h3_frame:encode_data(Body)
    ],
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, iolist_to_binary(Frames), true),
    StreamId.

headers(Path) ->
    [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ].

%% Send `Body` as the rest of the request on `StreamId`, past the credit
%% the stream has left. Once the client waits for more and all it sent is
%% in, the gated handler reads: its read must give the stream's credit
%% back for the send to finish.
read_past_the_window(Conn, StreamId, Body) ->
    ok = waiting_send(Conn, StreamId, Body),
    %% A request sent after the window is answered once all of it is in.
    {_, _, _} = post(Conn, ~"/read", ~"sync"),
    ok = go(),
    send_answer().

%% A POST's HEADERS with `Extra` fields, its body to follow.
open(Conn, Path, Extra) ->
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(Path) ++ Extra, false),
    StreamId.

post(Conn, Path, Body) ->
    StreamId = open(Conn, Path, []),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, Body, true),
    roadrunner_quic_test_h3:collect(Conn, StreamId).

%% The interim 100 on `StreamId`: a HEADERS frame with `:status` alone.
interim_100(Conn, StreamId) ->
    receive
        {quic_test_stream, Conn, StreamId, Bytes, false} ->
            {ok, {headers, Block}, <<>>} = roadrunner_quic_test_h3:decode_frame(Bytes),
            {ok, [{~":status", ~"100"}]} = roadrunner_qpack:decode(Block),
            ok
    after 5000 -> ct:fail(no_interim_100)
    end.

%% Every status `StreamId` answers with, in order, and its body, read until
%% the stream ends.
statuses_and_body(Conn, StreamId) ->
    frames(stream_bytes(Conn, StreamId, <<>>), [], <<>>).

stream_bytes(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Bytes, false} ->
            stream_bytes(Conn, StreamId, <<Acc/binary, Bytes/binary>>);
        {quic_test_stream, Conn, StreamId, Bytes, true} ->
            <<Acc/binary, Bytes/binary>>
    after 5000 -> ct:fail(stream_not_ended)
    end.

%% The bytes of `StreamId`'s answer, on from `Acc`, read until its body so
%% far is `Expected`.
answered(Conn, StreamId, Expected, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Bytes, _Fin} ->
            Acc1 = <<Acc/binary, Bytes/binary>>,
            case body(Acc1) of
                Expected -> Acc1;
                _ -> answered(Conn, StreamId, Expected, Acc1)
            end
    after 5000 -> ct:fail({not_answered, Expected, Acc})
    end.

%% The DATA of the whole frames in `Bytes`.
body(Bytes) ->
    case roadrunner_quic_test_h3:decode_frame(Bytes) of
        {ok, {data, Data}, Rest} -> <<Data/binary, (body(Rest))/binary>>;
        {ok, {headers, _Block}, Rest} -> body(Rest);
        {more, _} -> <<>>
    end.

frames(<<>>, Statuses, Body) ->
    {lists:reverse(Statuses), Body};
frames(Bytes, Statuses, Body) ->
    case roadrunner_quic_test_h3:decode_frame(Bytes) of
        {ok, {headers, Block}, Rest} ->
            {ok, Fields} = roadrunner_qpack:decode(Block),
            {_, Status} = lists:keyfind(~":status", 1, Fields),
            frames(Rest, [binary_to_integer(Status) | Statuses], Body);
        {ok, {data, Data}, Rest} ->
            frames(Rest, Statuses, <<Body/binary, Data/binary>>)
    end.

reset_code(Conn, StreamId) ->
    receive
        {quic_test_stream_reset, Conn, StreamId, Code} -> Code
    after 5000 -> ct:fail(no_reset)
    end.

read_result() ->
    receive
        {read_result, Result} -> Result
    after 5000 -> ct:fail(no_read_result)
    end.

%% The bytes given back on `StreamId` (traced `roadrunner_quic:consumed/3`
%% calls), summed until they reach `Want` or a second passes with no more.
given_back(_StreamId, Want, Total) when Total >= Want ->
    Total;
given_back(StreamId, Want, Total) ->
    receive
        {trace, _Pid, call, {roadrunner_quic, consumed, [_Conn, StreamId, Bytes]}} ->
            given_back(StreamId, Want, Total + Bytes)
    after 1000 -> Total
    end.

wait_gated() ->
    wait_gated(erlang:monotonic_time(millisecond) + 5000).

wait_gated(Deadline) ->
    case whereis(?GATED) of
        undefined ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> wait_gated(Deadline);
                false -> ct:fail(gated_handler_never_registered)
            end;
        _ ->
            ok
    end.

%% Let the gated handler go on, once it has registered.
go() ->
    ok = wait_gated(),
    ?GATED ! go,
    ok.

%% Start sending `Body` on `StreamId` from another process, past the
%% credit the stream has left, and return once the client waits for more;
%% `send_answer/0` takes what the send returns.
waiting_send(Conn, StreamId, Body) ->
    Test = self(),
    _ = spawn_link(fun() ->
        Test ! {sent, roadrunner_quic_test_h3:send_data(Conn, StreamId, Body, true)}
    end),
    receive
        {quic_test_blocked, Conn, StreamId} -> ok
    after 5000 -> ct:fail(client_never_waited)
    end.

%% A second control stream, which the server closes the connection for
%% (H3_STREAM_CREATION_ERROR, RFC 9114 §6.2.1).
second_control_stream(Conn) ->
    Control = roadrunner_quic_test_conn:open_uni(Conn),
    roadrunner_quic_test_conn:send(
        Conn,
        Control,
        [
            roadrunner_quic_h3_frame:encode_stream_type(control),
            roadrunner_quic_h3_frame:encode_settings(#{qpack_max_table_capacity => 0})
        ],
        false
    ).

%% Run `Fun` in another process once the client tells the test, its owner,
%% that a send waits for credit. That process traces what the test process
%% receives, from before this returns, so it sees the event however soon
%% it comes (a process has one tracer: this needs the test process not
%% traced already).
when_blocked(Conn, Fun) ->
    Test = self(),
    _ = spawn_link(fun() ->
        1 = erlang:trace(Test, true, ['receive']),
        Test ! traced,
        receive
            {trace, Test, 'receive', {quic_test_blocked, Conn, _}} -> Fun()
        end
    end),
    receive
        traced -> ok
    end.

%% What a `waiting_send/3` returned, well before its own 5 s timeout.
send_answer() ->
    receive
        {sent, Sent} -> Sent
    after 4000 -> ct:fail(send_never_answered)
    end.
