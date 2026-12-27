-module(roadrunner_h3_unfinished_request_SUITE).
-moduledoc """
HTTP/3 requests the client leaves unfinished, with `auto` body buffering:
a field section and a body have as long to arrive as HTTP/1.1 gives them,
and a request takes its slot of `max_concurrent_requests` before its body
is read and gives it back exactly once, however it ends. Also what trailers
that break the rules do to the request they end.

The test process plays the QUIC connection: it hands the loop the stream
events and answers its calls, so every order is the test's own.
""".
-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0]).
-export([
    unfinished_body_is_answered_408/1,
    later_body_keeps_its_own_deadline/1,
    unfinished_field_section_is_answered_408/1,
    blocked_field_section_is_answered_408/1,
    body_takes_its_slot_before_it_is_read/1,
    shed_request_is_answered_before_its_body/1,
    refused_request_is_not_asked_for_its_body/1,
    client_over_its_rate_takes_no_slot/1,
    unfinished_requests_are_charged_once/1,
    unrouted_request_is_answered_at_once/1,
    unrouted_request_holds_no_blocked_trailers/1,
    request_refused_for_its_headers/1,
    abandoned_body_gives_its_slot_back/1,
    connection_close_gives_the_slots_back/1,
    connection_error_keeps_a_running_handlers_slot/1,
    connection_error_keeps_a_reading_handlers_slot/1,
    queued_request_takes_its_slot_once_read/1,
    malformed_trailers_reset_the_stream/1,
    malformed_trailers_fail_a_read/1,
    refused_stream_is_dropped_in_its_turn/1,
    request_stopped_before_it_came_is_not_served/1,
    arriving_request_whose_100_stalled_is_not_served/1,
    parked_request_whose_100_stalled_is_not_served/1,
    blocked_request_whose_100_stalled_is_not_served/1,
    read_whose_100_stalled_fails/1,
    refusal_that_stalled_releases_its_stream/1
]).

-define(REQUEST_REJECTED, 16#010B).
-define(REQUEST_CANCELLED, 16#010C).
-define(MESSAGE_ERROR, 16#010E).
-define(NO_ERROR, 16#0100).
-define(FRAME_UNEXPECTED, 16#0105).
-define(QPACK_DECOMPRESSION_FAILED, 16#0200).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        unfinished_body_is_answered_408,
        later_body_keeps_its_own_deadline,
        unfinished_field_section_is_answered_408,
        blocked_field_section_is_answered_408,
        body_takes_its_slot_before_it_is_read,
        shed_request_is_answered_before_its_body,
        refused_request_is_not_asked_for_its_body,
        client_over_its_rate_takes_no_slot,
        unfinished_requests_are_charged_once,
        unrouted_request_is_answered_at_once,
        unrouted_request_holds_no_blocked_trailers,
        request_refused_for_its_headers,
        abandoned_body_gives_its_slot_back,
        connection_close_gives_the_slots_back,
        connection_error_keeps_a_running_handlers_slot,
        connection_error_keeps_a_reading_handlers_slot,
        queued_request_takes_its_slot_once_read,
        malformed_trailers_reset_the_stream,
        malformed_trailers_fail_a_read,
        refused_stream_is_dropped_in_its_turn,
        request_stopped_before_it_came_is_not_served,
        arriving_request_whose_100_stalled_is_not_served,
        parked_request_whose_100_stalled_is_not_served,
        blocked_request_whose_100_stalled_is_not_served,
        read_whose_100_stalled_fails,
        refusal_that_stalled_releases_its_stream
    ].

%% =============================================================================
%% Cases
%% =============================================================================

unfinished_body_is_answered_408(_Config) ->
    %% Both timeouts at their least, so the body has 1 s. Its request is
    %% answered 408 and the client asked to stop, its slot free again;
    %% what still comes is dropped, and the connection serves on.
    Inflight = counters:new(1, []),
    Loop = start_loop(short(#{max_concurrent_requests => 1, inflight_counter => Inflight})),
    post(Loop, 0, ~"/slow", []),
    data(Loop, 0, ~"some", false),
    ?assertEqual([{answer, 0, ~"408"}, {stop, 0, ?NO_ERROR}], steps(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),
    data(Loop, 0, ~"rest", true),
    post(Loop, 4, ~"/next", []),
    data(Loop, 4, ~"x", true),
    ?assertEqual([{answer, 4, ~"200"}], steps(1)),
    stop(Loop).

later_body_keeps_its_own_deadline(_Config) ->
    %% One check serves every stream: when it runs for the first body, a
    %% body that began later still has time left, and is refused at its own.
    Loop = start_loop(short(#{})),
    post(Loop, 0, ~"/slow", []),
    ok = spin(300),
    post(Loop, 4, ~"/slow", []),
    ?assertEqual([{answer, 0, ~"408"}, {stop, 0, ?NO_ERROR}], steps(2)),
    ?assertEqual([{answer, 4, ~"408"}, {stop, 4, ?NO_ERROR}], steps(2)),
    stop(Loop).

unfinished_field_section_is_answered_408(_Config) ->
    %% A HEADERS frame cut short holds its stream alone.
    Loop = start_loop(short(#{})),
    <<Part:5/binary, _/binary>> = head(~"/slow", []),
    stream(Loop, 0, Part, false),
    ?assertEqual([{answer, 0, ~"408"}, {stop, 0, ?NO_ERROR}], steps(2)),
    stop(Loop).

blocked_field_section_is_answered_408(_Config) ->
    %% So does one waiting on QPACK inserts that never come. With its FIN in
    %% there is nothing to stop.
    Loop = start_loop(short(#{})),
    Block = <<2, 0, 16#80>>,
    Blocked = iolist_to_binary(roadrunner_quic_h3_frame:encode_headers(Block)),
    stream(Loop, 0, Blocked, false),
    ?assertEqual([{answer, 0, ~"408"}, {stop, 0, ?NO_ERROR}], steps(2)),
    stream(Loop, 4, Blocked, true),
    ?assertEqual([{answer, 4, ~"408"}], steps(1)),
    stop(Loop).

body_takes_its_slot_before_it_is_read(_Config) ->
    Inflight = counters:new(1, []),
    Loop = start_loop(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    post(Loop, 0, ~"/hold", []),
    post(Loop, 4, ~"/over", []),
    ?assertEqual(
        [{reset, 4, ?REQUEST_REJECTED}, {stop, 4, ?REQUEST_REJECTED}, {release, 4}], steps(3)
    ),
    ?assertEqual(1, counters:get(Inflight, 1)),
    %% The handler runs on the slot its request already holds.
    data(Loop, 0, ~"x", true),
    Worker = holding(),
    ?assertEqual(1, counters:get(Inflight, 1)),
    Worker ! release,
    ?assertEqual([{answer, 0, ~"200"}], steps(1)),
    ok = wait_inflight(Inflight, 0),
    stop(Loop).

shed_request_is_answered_before_its_body(_Config) ->
    %% The client is still sending: what comes after the 503 is dropped, not
    %% taken for a new request.
    Loop = start_loop(#{
        max_concurrent_requests => 1, inflight_counter => counters:new(1, []), overload => {shed, 7}
    }),
    post(Loop, 0, ~"/slow", []),
    post(Loop, 4, ~"/over", []),
    ?assertEqual([{answer, 4, ~"503"}, {stop, 4, ?NO_ERROR}], steps(2)),
    data(Loop, 4, ~"more", true),
    data(Loop, 0, ~"x", true),
    ?assertEqual([{answer, 0, ~"200"}], steps(1)),
    stop(Loop).

refused_request_is_not_asked_for_its_body(_Config) ->
    %% `Expect: 100-continue`: the 100 goes to the request that has a slot,
    %% and one over the ceiling is refused without it.
    Loop = start_loop(#{max_concurrent_requests => 1, inflight_counter => counters:new(1, [])}),
    post(Loop, 0, ~"/slow", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    post(Loop, 4, ~"/over", [{~"expect", ~"100-continue"}]),
    ?assertEqual(
        [{reset, 4, ?REQUEST_REJECTED}, {stop, 4, ?REQUEST_REJECTED}, {release, 4}], steps(3)
    ),
    stop(Loop).

client_over_its_rate_takes_no_slot(_Config) ->
    %% The rate is charged before the slot is taken, so a client over its rate
    %% cannot fill the ceiling with uploads it never finishes. The request is
    %% counted as it is refused, and what is left of its body is dropped.
    Inflight = counters:new(1, []),
    Served = atomics:new(1, [{signed, false}]),
    Loop = start_loop(
        (rate_limited(1))#{
            max_concurrent_requests => 5, inflight_counter => Inflight, requests_counter => Served
        }
    ),
    post(Loop, 0, ~"/slow", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    post(Loop, 4, ~"/over", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 4, ~"429"}, {stop, 4, ?NO_ERROR}], steps(2)),
    ?assertEqual(1, counters:get(Inflight, 1)),
    ?assertEqual(1, atomics:get(Served, 1)),
    data(Loop, 4, ~"more", true),
    %% The first is not charged again when its body is in.
    data(Loop, 0, ~"x", true),
    ?assertEqual([{answer, 0, ~"200"}], steps(1)),
    ?assertEqual(2, atomics:get(Served, 1)),
    stop(Loop).

unfinished_requests_are_charged_once(_Config) ->
    %% A request reset with its body still to come stays charged.
    Loop = start_loop(rate_limited(1)),
    post(Loop, 0, ~"/slow", []),
    Loop ! {quic, self(), {stream_reset, 0, 7}},
    ?assertMatch([{reset, 0, _}, {release, 0}], steps(2)),
    post(Loop, 4, ~"/slow", []),
    ?assertEqual([{answer, 4, ~"429"}, {stop, 4, ?NO_ERROR}], steps(2)),
    stop(Loop).

unrouted_request_is_answered_at_once(_Config) ->
    %% The 404 goes out while the body is still coming, and the rest of the
    %% body is dropped. No 100 asks for it.
    Name = ?FUNCTION_NAME,
    ok = persistent_term:put({roadrunner_routes, Name}, roadrunner_router:compile([], [])),
    try
        Inflight = counters:new(1, []),
        Loop = start_loop(#{
            dispatch => {router, Name}, max_concurrent_requests => 1, inflight_counter => Inflight
        }),
        post(Loop, 0, ~"/none", [{~"expect", ~"100-continue"}]),
        ?assertEqual([{answer, 0, ~"404"}, {stop, 0, ?NO_ERROR}], steps(2)),
        data(Loop, 0, ~"more", true),
        ok = wait_inflight(Inflight, 0),
        post(Loop, 4, ~"/none", []),
        ?assertEqual([{answer, 4, ~"404"}, {stop, 4, ?NO_ERROR}], steps(2)),
        stop(Loop)
    after
        persistent_term:erase({roadrunner_routes, Name})
    end.

unrouted_request_holds_no_blocked_trailers(_Config) ->
    %% The 404 comes from a worker. Trailers that wait on QPACK inserts
    %% while it is at work, and more than the stream may hold after them,
    %% are let go: the 404 stands, and the one blocked stream allowed is
    %% free for another request. All of it waits in the loop's mailbox
    %% before the worker starts, so none of it can come after the worker's
    %% end.
    Name = ?FUNCTION_NAME,
    ok = persistent_term:put({roadrunner_routes, Name}, roadrunner_router:compile([], [])),
    try
        Loop = start_loop(#{
            dispatch => {router, Name},
            max_concurrent_requests => 1,
            inflight_counter => counters:new(1, []),
            max_content_length => 8,
            http3_max_header_block => 100,
            http3_qpack_blocked_streams => 1
        }),
        Blocked = trailers(<<2, 0, 16#80>>),
        true = erlang:suspend_process(Loop),
        post(Loop, 0, ~"/none", []),
        stream(Loop, 0, Blocked, false),
        data(Loop, 0, binary:copy(~"x", 300), false),
        stream(Loop, 4, Blocked, false),
        true = erlang:resume_process(Loop),
        ?assertEqual([{answer, 0, ~"404"}, {stop, 0, ?NO_ERROR}], steps(2)),
        data(Loop, 0, ~"more", true),
        post(Loop, 8, ~"/none", []),
        ?assertEqual([{answer, 8, ~"404"}, {stop, 8, ?NO_ERROR}], steps(2)),
        stop(Loop)
    after
        persistent_term:erase({roadrunner_routes, Name})
    end.

request_refused_for_its_headers(_Config) ->
    %% What the headers alone decide is answered before the body, as it is for
    %% a request that has none: a CONNECT, a field section over the limit, and
    %% a `content-length` that is not a length.
    Loop = start_loop(#{http3_max_field_section_size => 300}),
    Connect = roadrunner_qpack:encode([{~":method", ~"CONNECT"}, {~":authority", ~"a:443"}]),
    stream(Loop, 0, trailers(Connect), false),
    ?assertEqual([{answer, 0, ~"501"}, {stop, 0, ?NO_ERROR}], steps(2)),
    post(Loop, 4, ~"/slow", [{~"x-large", binary:copy(~"v", 300)}]),
    ?assertEqual([{answer, 4, ~"431"}, {stop, 4, ?NO_ERROR}], steps(2)),
    post(Loop, 8, ~"/slow", [{~"content-length", ~"four"}]),
    ?assertEqual([{reset, 8, ?MESSAGE_ERROR}, {stop, 8, ?MESSAGE_ERROR}, {release, 8}], steps(3)),
    post(Loop, 12, ~"/slow", [{~"connection", ~"close"}]),
    ?assertEqual(
        [{reset, 12, ?MESSAGE_ERROR}, {stop, 12, ?MESSAGE_ERROR}, {release, 12}], steps(3)
    ),
    stop(Loop).

abandoned_body_gives_its_slot_back(_Config) ->
    %% Reset by the client, stopped by it, over its cap, or malformed: the
    %% slot is free for the next request each time, once.
    Inflight = counters:new(1, []),
    Loop = start_loop(#{
        max_concurrent_requests => 1, inflight_counter => Inflight, max_content_length => 8
    }),
    post(Loop, 0, ~"/slow", []),
    Loop ! {quic, self(), {stream_reset, 0, 7}},
    ?assertMatch([{reset, 0, _}, {release, 0}], steps(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),

    post(Loop, 4, ~"/slow", []),
    Loop ! {quic, self(), {stop_sending, 4, 7}},
    ?assertEqual([{stop, 4, ?NO_ERROR}, {release, 4}], steps(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),

    post(Loop, 8, ~"/slow", []),
    data(Loop, 8, ~"far too long", false),
    ?assertEqual([{answer, 8, ~"413"}, {stop, 8, ?NO_ERROR}], steps(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),

    post(Loop, 12, ~"/slow", [{~"content-length", ~"1"}]),
    data(Loop, 12, ~"four", true),
    ?assertEqual(
        [{reset, 12, ?MESSAGE_ERROR}, {stop, 12, ?MESSAGE_ERROR}, {release, 12}], steps(3)
    ),
    %% The slot goes back once the stream is dropped, after these calls.
    ok = wait_inflight(Inflight, 0),
    stop(Loop).

connection_close_gives_the_slots_back(_Config) ->
    Inflight = counters:new(1, []),
    Loop = start_loop(#{max_concurrent_requests => 2, inflight_counter => Inflight}),
    post(Loop, 0, ~"/slow", []),
    post(Loop, 4, ~"/slow", []),
    ok = wait_inflight(Inflight, 2),
    stop(Loop),
    ?assertEqual(0, counters:get(Inflight, 1)).

connection_error_keeps_a_running_handlers_slot(_Config) ->
    %% One QPACK insert lets two requests go on: the first one's handler
    %% starts, and the second one, with a frame type of HTTP/2, ends the
    %% connection.
    Inflight = counters:new(1, []),
    Loop = start_loop(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    Request = trailers(<<2, 0, 16#80, 16#D1, 16#D7, 16#50, 1, $a>>),
    stream(Loop, 2, <<2, 16#3F, 16#E1, 16#1F>>, false),
    stream(Loop, 0, Request, true),
    stream(Loop, 4, <<Request/binary, 2, 0>>, true),
    stream(Loop, 2, <<16#45, ":path", 5, "/hold">>, false),
    ended_with_a_handler(
        Loop, Inflight, [open_uni, {data, 7}, {data, 7}, {close, ?FRAME_UNEXPECTED}]
    ).

connection_error_keeps_a_reading_handlers_slot(_Config) ->
    %% In manual mode a handler starts once the headers are in. Trailers in
    %% the same chunk wait on an insert, on one stream more than may.
    Inflight = counters:new(1, []),
    Loop = start_loop(#{
        body_buffering => manual,
        http3_qpack_blocked_streams => 0,
        max_concurrent_requests => 1,
        inflight_counter => Inflight
    }),
    stream(Loop, 0, <<(head(~"/hold", []))/binary, (trailers(<<2, 0, 16#80>>))/binary>>, false),
    ended_with_a_handler(Loop, Inflight, [{close, ?QPACK_DECOMPRESSION_FAILED}]).

%% The loop ends over `Steps`, the last one a connection error, while the one
%% handler it started runs on, which holds its slot until it ends.
ended_with_a_handler(Loop, Inflight, Steps) ->
    Ref = monitor(process, Loop),
    ?assertEqual(Steps, steps(length(Steps))),
    receive
        {'DOWN', Ref, process, Loop, _Reason} -> ok
    after 5000 -> ct:fail(loop_never_ended)
    end,
    Worker = holding(),
    ?assertEqual(1, counters:get(Inflight, 1)),
    Worker ! release,
    ok = wait_inflight(Inflight, 0).

queued_request_takes_its_slot_once_read(_Config) ->
    %% In queue mode a request waits for its slot with its body in hand, so
    %% one still arriving holds none: the 100 shows its headers are in.
    Inflight = counters:new(1, []),
    Fields = roadrunner_test_proto_opts:with_slot_keeper(#{
        max_concurrent_requests => 1, inflight_counter => Inflight
    }),
    Loop = start_loop(queueing(Fields)),
    post(Loop, 0, ~"/hold", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    ?assertEqual(0, counters:get(Inflight, 1)),
    data(Loop, 0, ~"x", true),
    Worker = holding(),
    ?assertEqual(1, counters:get(Inflight, 1)),
    Worker ! release,
    ?assertEqual([{answer, 0, ~"200"}], steps(1)),
    ok = wait_inflight(Inflight, 0),
    stop(Loop).

malformed_trailers_reset_the_stream(_Config) ->
    %% RFC 9114 §4.3: a pseudo-header in trailers, here ones that need no
    %% dynamic table, then ones that do and are acknowledged first.
    Inflight = counters:new(1, []),
    Loop = start_loop(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    post(Loop, 0, ~"/never", []),
    stream(Loop, 0, trailers(roadrunner_qpack:encode([{~":path", ~"/admin"}])), true),
    ?assertEqual([{reset, 0, ?MESSAGE_ERROR}, {stop, 0, ?MESSAGE_ERROR}, {release, 0}], steps(3)),

    %% The encoder stream: a 4096-byte table and one entry, `:path: /admin`.
    Entry = <<16#45, ":path", 6, "/admin">>,
    stream(Loop, 2, <<2, 16#3F, 16#E1, 16#1F, Entry/binary>>, false),
    ?assertEqual([open_uni, {data, 7}], steps(2)),
    post(Loop, 4, ~"/never", []),
    stream(Loop, 4, trailers(<<2, 0, 16#80>>), true),
    ?assertEqual(
        [
            {data, 7},
            {reset, 4, ?MESSAGE_ERROR},
            {stop, 4, ?MESSAGE_ERROR},
            {data, 7},
            {release, 4}
        ],
        steps(5)
    ),
    ok = wait_inflight(Inflight, 0),
    stop(Loop).

malformed_trailers_fail_a_read(_Config) ->
    %% In manual mode the handler is at work already: its read fails and the
    %% stream is reset. Trailers over the field section cap end it the same.
    Loop = start_loop(#{body_buffering => manual, http3_max_header_block => 100}),
    Malformed = trailers(roadrunner_qpack:encode([{~":path", ~"/admin"}])),
    Large = trailers(<<0, 0, (binary:copy(<<16#D1>>, 100))/binary>>),
    [
        begin
            post(Loop, StreamId, ~"/read", []),
            Worker = holding(),
            stream(Loop, StreamId, Trailers, false),
            ?assertEqual(
                [
                    {reset, StreamId, ?MESSAGE_ERROR},
                    {stop, StreamId, ?MESSAGE_ERROR},
                    {stop, StreamId, ?NO_ERROR}
                ],
                steps(3)
            ),
            Worker ! release,
            receive
                {read, Result} -> ?assertEqual({error, closed}, Result)
            after 5000 -> ct:fail(read_never_failed)
            end,
            %% Its answer finds the stream reset, and its end releases it.
            ?assertEqual([{answer, StreamId, ~"400"}, {release, StreamId}], steps(2))
        end
     || {StreamId, Trailers} <- [{0, Malformed}, {4, Large}]
    ],
    stop(Loop).

refused_stream_is_dropped_in_its_turn(_Config) ->
    %% The client went on sending on a request this side refused. What waits
    %% in the mailbox is not looked for, which would walk through all that is
    %% queued once per refusal: it is dropped in its turn, its end and a
    %% reset included, and never read as a new request.
    Loop = start_loop(#{}),
    true = erlang:suspend_process(Loop),
    Bad = [{~"content-length", ~"four"}],
    post(Loop, 0, ~"/refused", Bad),
    post(Loop, 4, ~"/refused", Bad),
    data(Loop, 0, ~"late", true),
    Loop ! {quic, self(), {stop_sending, 0, 7}},
    Loop ! {quic, self(), {stream_reset, 0, 7}},
    true = erlang:resume_process(Loop),
    ?assertEqual([{reset, 0, ?MESSAGE_ERROR}, {stop, 0, ?MESSAGE_ERROR}, {release, 0}], steps(3)),
    receive
        {quic_call, Loop, Ref, {reset_stream, 4, ?MESSAGE_ERROR}} ->
            {messages, Queue} = process_info(Loop, messages),
            ?assertMatch(
                [
                    {stream_data, 0, <<_, _/binary>>, true},
                    {stop_sending, 0, 7},
                    {stream_reset, 0, 7},
                    {stream_released, 0}
                ],
                [Event || {quic, _, Event} <- Queue]
            ),
            Loop ! {quic_reply, Ref, ok}
    after 5000 -> ct:fail(not_refused)
    end,
    ?assertEqual([{stop, 4, ?MESSAGE_ERROR}, {release, 4}], steps(2)),
    post(Loop, 8, ~"/next", []),
    data(Loop, 8, ~"x", true),
    ?assertEqual([{answer, 8, ~"200"}], steps(1)),
    stop(Loop).

request_stopped_before_it_came_is_not_served(_Config) ->
    %% The client's STOP_SENDING overtook its request: nobody waits for the
    %% answer, so the client is asked to stop and no handler runs.
    Loop = start_loop(#{}),
    true = erlang:suspend_process(Loop),
    Loop ! {quic, self(), {stop_sending, 0, 7}},
    stream(Loop, 0, head(~"/hold", []), true),
    true = erlang:resume_process(Loop),
    ?assertEqual([{stop, 0, ?NO_ERROR}, {release, 0}], steps(2)),
    post(Loop, 4, ~"/next", []),
    data(Loop, 4, ~"x", true),
    ?assertEqual([{answer, 4, ~"200"}], steps(1)),
    stop(Loop).

arriving_request_whose_100_stalled_is_not_served(_Config) ->
    %% The client granted no credit for the 100 Continue, so the QUIC
    %% connection reset the stream, and no answer can follow. Its slot is free
    %% again, the client is asked to stop, and what still comes is dropped.
    %% Its deadline, which passes while the next request waits for its own,
    %% finds nothing of it.
    Inflight = counters:new(1, []),
    Loop = start_loop(short(#{max_concurrent_requests => 1, inflight_counter => Inflight})),
    post(Loop, 0, ~"/never", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    Loop ! {quic, self(), {send_stalled, 0}},
    data(Loop, 0, ~"x", true),
    ?assertEqual([{stop, 0, ?NO_ERROR}, {release, 0}], steps(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),
    post(Loop, 4, ~"/slow", []),
    ?assertEqual([{answer, 4, ~"408"}, {stop, 4, ?NO_ERROR}], steps(2)),
    stop(Loop).

parked_request_whose_100_stalled_is_not_served(_Config) ->
    %% The request came whole and waits for a slot: it leaves the queue, and
    %% the slot goes to the next one.
    Inflight = counters:new(1, []),
    Loop = start_loop(
        queueing(
            roadrunner_test_proto_opts:with_slot_keeper(#{
                max_concurrent_requests => 1, inflight_counter => Inflight
            })
        )
    ),
    post(Loop, 0, ~"/hold", []),
    data(Loop, 0, ~"x", true),
    Worker = holding(),
    post(Loop, 4, ~"/hold", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 4, ~"100"}], steps(1)),
    data(Loop, 4, ~"x", true),
    Loop ! {quic, self(), {send_stalled, 4}},
    ?assertEqual([{stop, 4, ?NO_ERROR}, {release, 4}], steps(2)),
    Worker ! release,
    ?assertEqual([{answer, 0, ~"200"}], steps(1)),
    post(Loop, 8, ~"/next", []),
    data(Loop, 8, ~"x", true),
    ?assertEqual([{answer, 8, ~"200"}], steps(1)),
    ok = wait_inflight(Inflight, 0),
    stop(Loop).

blocked_request_whose_100_stalled_is_not_served(_Config) ->
    %% Its trailers wait for a QPACK insert, which finds nothing of it as it
    %% comes.
    Loop = start_loop(#{}),
    post(Loop, 0, ~"/never", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    stream(Loop, 0, trailers(<<2, 0, 16#80>>), true),
    Loop ! {quic, self(), {send_stalled, 0}},
    ?assertEqual([{release, 0}], steps(1)),
    stream(Loop, 2, <<2, 16#3F, 16#E1, 16#1F, 16#45, ":path", 6, "/admin">>, false),
    ?assertEqual([open_uni, {data, 7}], steps(2)),
    post(Loop, 4, ~"/next", []),
    data(Loop, 4, ~"x", true),
    ?assertEqual([{answer, 4, ~"200"}], steps(1)),
    stop(Loop).

read_whose_100_stalled_fails(_Config) ->
    %% In manual mode the 100 goes out as the handler reads, and the body it
    %% waits for would not come without.
    Loop = start_loop(#{body_buffering => manual}),
    post(Loop, 0, ~"/read", [{~"expect", ~"100-continue"}]),
    Worker = holding(),
    Worker ! release,
    ?assertEqual([{answer, 0, ~"100"}], steps(1)),
    Loop ! {quic, self(), {send_stalled, 0}},
    ?assertEqual([{reset, 0, ?REQUEST_CANCELLED}], steps(1)),
    receive
        {read, Result} -> ?assertEqual({error, closed}, Result)
    after 5000 -> ct:fail(read_never_failed)
    end,
    %% The handler's answer finds the stream reset, and its end asks the
    %% client to stop and releases it.
    ?assertEqual([{answer, 0, ~"400"}, {stop, 0, ?NO_ERROR}, {release, 0}], steps(3)),
    stop(Loop).

refusal_that_stalled_releases_its_stream(_Config) ->
    %% The client was asked to stop as the request was refused. Once the
    %% stream is released a second word of it changes nothing.
    Loop = start_loop(#{max_content_length => 8}),
    post(Loop, 0, ~"/slow", []),
    data(Loop, 0, ~"far too long", false),
    ?assertEqual([{answer, 0, ~"413"}, {stop, 0, ?NO_ERROR}], steps(2)),
    true = erlang:suspend_process(Loop),
    Loop ! {quic, self(), {send_stalled, 0}},
    Loop ! {quic, self(), {send_stalled, 0}},
    true = erlang:resume_process(Loop),
    ?assertEqual([{release, 0}], steps(1)),
    post(Loop, 4, ~"/next", []),
    data(Loop, 4, ~"x", true),
    ?assertEqual([{answer, 4, ~"200"}], steps(1)),
    stop(Loop).

%% =============================================================================
%% Helpers
%% =============================================================================

short(Fields) ->
    Fields#{request_timeout => 0, keep_alive_timeout => 0}.

%% One request may wait for a slot, for 5 s.
queueing(#{slot_keeper := Queue} = Fields) ->
    Fields#{overload => {queue, Queue, roadrunner_overload_queue:waiters_ref(Queue), 5000, 1}}.

%% A listener's rate limit of `Burst` requests, refilled far slower than a
%% test runs.
rate_limited(Burst) ->
    #{
        rate_limit => #{
            rate => 1,
            period => 3600,
            burst => Burst,
            table => ets:new(?MODULE, [public, {write_concurrency, true}])
        },
        rate_limited_counter => atomics:new(1, [{signed, false}])
    }.

%% A loop over this process as its QUIC connection, whose handler, for
%% `/hold` and `/read`, tells this process and waits to be released.
start_loop(Extra) ->
    Self = self(),
    Counter = counters:new(1, []),
    Handle = fun(#{target := Target} = Req) ->
        case Target of
            ~"/hold" ->
                ok = hold(Self),
                {roadrunner_resp:text(200, ~"ok"), Req};
            ~"/read" ->
                ok = hold(Self),
                Result = roadrunner_req:read_body(Req),
                Self ! {read, Result},
                {roadrunner_resp:text(400, ~"cut"), Req};
            _ ->
                {roadrunner_resp:text(200, ~"ok"), Req}
        end
    end,
    Fields =
        case Extra of
            #{slot_keeper := _} -> Extra;
            #{} -> roadrunner_test_proto_opts:with_slot_keeper(Extra)
        end,
    ProtoOpts = roadrunner_test_proto_opts:new(
        maps:merge(
            #{
                max_clients => 1,
                client_counter => Counter,
                throttled_counter => atomics:new(1, [{signed, false}]),
                listener_name => ?MODULE,
                dispatch => {handler, ?MODULE, Handle, undefined},
                middlewares => []
            },
            Fields
        )
    ),
    {ok, Loop} = roadrunner_conn_loop_http3:start(Self, ProtoOpts),
    receive
        {quic_call, Loop, Ref, peername} -> Loop ! {quic_reply, Ref, {ok, {{127, 0, 0, 1}, 4433}}}
    after 5000 -> ct:fail(loop_never_started)
    end,
    Loop.

hold(Test) ->
    Test ! {holding, self()},
    receive
        release -> ok
    end.

stop(Loop) ->
    Ref = monitor(process, Loop),
    Loop ! {quic, self(), {closed, {peer, 0}}},
    receive
        {'DOWN', Ref, process, Loop, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(loop_never_ended)
    end.

post(Loop, StreamId, Path, Fields) ->
    stream(Loop, StreamId, head(Path, Fields), false).

head(Path, Fields) ->
    iolist_to_binary(
        roadrunner_quic_h3_frame:encode_headers(
            roadrunner_qpack:encode([
                {~":method", ~"POST"},
                {~":scheme", ~"https"},
                {~":authority", ~"localhost"},
                {~":path", Path}
                | Fields
            ])
        )
    ).

data(Loop, StreamId, Payload, Fin) ->
    stream(Loop, StreamId, iolist_to_binary(roadrunner_quic_h3_frame:encode_data(Payload)), Fin).

trailers(Block) ->
    iolist_to_binary(roadrunner_quic_h3_frame:encode_headers(Block)).

stream(Loop, StreamId, Bytes, Fin) ->
    Loop ! {quic, self(), {stream_data, StreamId, Bytes, Fin}},
    ok.

%% The next `N` things the loop or its workers ask of the connection, each
%% call answered. The connection sends no STOP_SENDING for a request that has
%% ended, nor a second one, so the loop asks whenever one may be due. The
%% loop never sends as a worker does (`quic_send`), whose answer waits until
%% the bytes are out: one that did would get none here.
steps(0) -> [];
steps(N) -> [step() | steps(N - 1)].

step() ->
    receive
        {quic_call, From, Ref, open_uni} ->
            replied(From, Ref, {ok, 7}, open_uni);
        {quic_call, From, Ref, {reset_stream, StreamId, Code}} ->
            replied(From, Ref, ok, {reset, StreamId, Code});
        {quic_call, From, Ref, {stop_sending, StreamId, Code}} ->
            replied(From, Ref, ok, {stop, StreamId, Code});
        {quic_call, From, Ref, {close, Code, _Reason}} ->
            replied(From, Ref, ok, {close, Code});
        {quic_call, From, Ref, {release_stream, StreamId}} ->
            From ! {quic, self(), {stream_released, StreamId}},
            replied(From, Ref, ok, {release, StreamId});
        {quic_call, From, Ref, {queue_data, StreamId, _Bytes}} when StreamId rem 4 =:= 3 ->
            replied(From, Ref, ok, {data, StreamId});
        {quic_call, From, Ref, {queue_data, StreamId, Bytes}} ->
            replied(From, Ref, ok, {answer, StreamId, status(Bytes)});
        {quic_send_later, StreamId, _Bytes} when StreamId rem 4 =:= 3 ->
            {data, StreamId};
        {quic_send_final, StreamId, Bytes} ->
            {answer, StreamId, status(Bytes)}
    after 5000 -> ct:fail(nothing_asked)
    end.

replied(From, Ref, Result, Step) ->
    From ! {quic_reply, Ref, Result},
    Step.

status(Bytes) ->
    {ok, {headers, Block}, _} = roadrunner_quic_test_h3:decode_frame(iolist_to_binary(Bytes)),
    {ok, Fields, 0} = roadrunner_qpack:decode(Block, roadrunner_qpack_table:new(0)),
    proplists:get_value(~":status", Fields).

holding() ->
    receive
        {holding, Worker} -> Worker
    after 5000 -> ct:fail(not_handled)
    end.

wait_inflight(Counter, Want) ->
    wait_inflight(Counter, Want, erlang:monotonic_time(millisecond) + 5000).

wait_inflight(Counter, Want, Deadline) ->
    case counters:get(Counter, 1) of
        Want ->
            ok;
        Other ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline, {inflight, Other}),
            erlang:yield(),
            wait_inflight(Counter, Want, Deadline)
    end.

spin(Ms) ->
    spin_until(erlang:monotonic_time(millisecond) + Ms).

spin_until(Until) ->
    case erlang:monotonic_time(millisecond) >= Until of
        true ->
            ok;
        false ->
            erlang:yield(),
            spin_until(Until)
    end.
