-module(roadrunner_conn_loop_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% Connection-loop tests — awaiting_shoot + read_request + dispatch.
%%
%% Asserts:
%%   - `start/2` returns `{ok, Pid}` shape.
%%   - `proc_lib:get_label/1` reflects awaiting_shoot before `shoot`.
%%   - The conn registers in the listener's drain registry.
%%   - `Pid ! shoot` fires `listener_accept` telemetry.
%%   - `Pid ! {roadrunner_drain, _}` exits cleanly in awaiting_shoot
%%     (no telemetry — accept hadn't fired yet).
%%   - Stray info messages don't crash the conn.
%%   - After `shoot`, the conn enters reading_request, parses bytes
%%     via `roadrunner_http1:parse_request/1`, sends 400 on malformed
%%     input, sends 408 when the request_timeout fires before any
%%     bytes arrive, exits cleanly on drain mid-recv, stays alive
%%     across stray messages, exits silently on TCP close mid-headers.
%%   - A drain arriving while a message body is being read is picked up
%%     between drain ticks and closes the conn silently; a tick that
%%     finds no drain resumes the read instead of ending the request.
%%   - Slot release on every clean exit path.
%%   - Telemetry pairing: every `accept` is paired with a `conn_close`.
%% =============================================================================

start_returns_ok_pid_test() ->
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, fake_opts(start_ok)),
    ?assert(is_pid(Pid)),
    ?assert(is_process_alive(Pid)),
    drain_then_wait(Pid).

start_applies_handler_spawn_opts_to_process_test() ->
    %% `handler_spawn_opts` must reach the spawned connection process, not
    %% just sit in proto_opts: start a conn with a non-default
    %% `fullsweep_after` and read it back from the live process's own
    %% garbage-collection info.
    Opts = fake_opts(gc_flag, #{handler_spawn_opts => [{fullsweep_after, 42}]}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, Opts),
    {garbage_collection, GcInfo} = process_info(Pid, garbage_collection),
    ?assertEqual(42, proplists:get_value(fullsweep_after, GcInfo)),
    drain_then_wait(Pid).

conn_start_routes_through_loop_test() ->
    {ok, Pid} = roadrunner_conn:start({fake, spawn_sink()}, fake_opts(dispatch)),
    ?assertMatch({roadrunner_conn, awaiting_shoot, dispatch}, await_label(Pid)),
    drain_then_wait(Pid).

awaiting_shoot_label_set_test() ->
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, fake_opts(label)),
    ?assertMatch({roadrunner_conn, awaiting_shoot, label}, await_label(Pid)),
    drain_then_wait(Pid).

awaiting_shoot_registers_for_drain_test() ->
    %% `start/2` returns without waiting for the conn to run, and the conn
    %% is already in the drain registry by then: a drain that begins before
    %% it first runs still reaches it.
    Table = ets:new(drain_join, [set, public]),
    Opts = fake_opts(drain_join, #{drain_table => Table}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, Opts),
    ?assertEqual([{Pid, undefined}], ets:tab2list(Table)),
    drain_then_wait(Pid),
    %% The exit path takes the row back out.
    ?assertEqual([], ets:tab2list(Table)).

drain_in_awaiting_shoot_exits_without_telemetry_test() ->
    Tag = make_ref(),
    attach_telemetry(Tag, [
        [roadrunner, listener, accept],
        [roadrunner, listener, conn_close]
    ]),
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, fake_opts(drain_pre_shoot)),
    Ref = monitor(process, Pid),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% Neither accept nor conn_close fired — accept pairs with `shoot`,
    %% which never arrived.
    ?assertEqual(timeout, next_event_name(Tag, 100)),
    detach_telemetry(Tag).

stray_msg_in_awaiting_shoot_is_ignored_test() ->
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, fake_opts(stray)),
    Pid ! {stray_msg_from_buggy_lib, make_ref()},
    Pid ! 12345,
    Pid ! [some, list],
    %% Conn must still be alive after a barrage of stray messages.
    timer:sleep(20),
    ?assert(is_process_alive(Pid)),
    drain_then_wait(Pid).

slot_released_on_drain_in_awaiting_shoot_test() ->
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(slot, #{client_counter => Counter}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, Opts),
    Ref = monitor(process, Pid),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)).

socket_closes_before_the_slot_is_released_test() ->
    %% The connection counts until its socket is closed.
    {ok, _} = roadrunner_test_event_handler:start(),
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_sink()}, fake_opts(close_order)),
    ok = roadrunner_test_calls:trace(Pid, [
        {roadrunner_transport, close, 1}, {roadrunner_conn, release_slot, 1}
    ]),
    Ref = monitor(process, Pid),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    end,
    ?assertEqual(
        [
            {call, roadrunner_transport, close},
            {return, roadrunner_transport, close},
            {call, roadrunner_conn, release_slot},
            {return, roadrunner_conn, release_slot}
        ],
        roadrunner_test_calls:taken(Pid)
    ).

%% --- read_request + dispatch ---

shoot_then_valid_request_dispatches_hello_handler_test() ->
    %% The conn parses the request, dispatches the configured handler
    %% (default `roadrunner_hello_handler`), writes the 200 response,
    %% and exits cleanly.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(parse_ok)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    Sink ! stop.

bad_request_writes_400_then_exits_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"NOT-A-VALID-REQUEST-LINE\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(bad_400)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 400", _/binary>>, Sent),
    Sink ! stop.

unrepresentable_length_writes_400_then_exits_test_() ->
    %% A Content-Length or chunk size past 2^63 - 1 is malformed framing:
    %% 400, not the 413 a real body over the cap gets.
    [
        {spawn, fun() ->
            Self = self(),
            Tag = make_ref(),
            Sink = spawn_active_sink_with_send_log(Self, Tag, Bin),
            {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(huge_len_400)),
            Ref = monitor(process, Pid),
            Pid ! shoot,
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            after 2000 -> error(no_normal_exit)
            end,
            Sent = iolist_to_binary(collect_sends(Tag, 100)),
            ?assertMatch(<<"HTTP/1.1 400", _/binary>>, Sent),
            Sink ! stop
        end}
     || Bin <- [
            ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999999999999999\r\n\r\n",
            ~"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFF0\r\nhello\r\n0\r\n\r\n"
        ]
    ].

oversized_request_line_writes_414_then_exits_test() ->
    %% A request line past the 8192-byte cap is `request_line_too_long`,
    %% which answers 414 URI Too Long (RFC 9110 §15.5.15), not a generic
    %% 400.
    Self = self(),
    Tag = make_ref(),
    LongTarget = binary:copy(~"a", 9000),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, <<"GET /", LongTarget/binary, " HTTP/1.1\r\nHost: x\r\n\r\n">>
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(uri_414)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 414", _/binary>>, Sent),
    Sink ! stop.

unknown_expectation_writes_417_then_exits_test() ->
    %% RFC 9110 §10.1.1: an expectation other than `100-continue` is
    %% answered 417 Expectation Failed before any handler runs.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\nExpect: 200-ok\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(expect_417)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 417 Expectation Failed\r\n", _/binary>>, Sent),
    Sink ! stop.

too_many_headers_writes_431_then_exits_test() ->
    %% More than 100 header lines is `too_many_headers`, which answers
    %% 431 Request Header Fields Too Large (RFC 6585 §5), not a 400.
    Self = self(),
    Tag = make_ref(),
    Headers = iolist_to_binary([
        [~"X-", integer_to_binary(N), ~": v\r\n"]
     || N <- lists:seq(1, 150)
    ]),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, <<"GET / HTTP/1.1\r\nHost: x\r\n", Headers/binary, "\r\n">>
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(hdr_431)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 431", _/binary>>, Sent),
    Sink ! stop.

request_timeout_writes_408_then_exits_test() ->
    %% No bytes — the request_timeout `after` clause should fire and
    %% the conn should write 408 before exiting.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_silent_sink_with_send_log(Self, Tag),
    Opts = fake_opts(timeout_408, #{request_timeout => 50}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 408", _/binary>>, Sent),
    Sink ! stop.

drain_during_read_request_exits_silently_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_silent_sink_with_send_log(Self, Tag),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(drain_mid)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% Tiny sleep so the conn has reached recv_request_bytes before
    %% we send drain. Without this, drain could land in the mailbox
    %% before `shoot` is consumed, exercising the awaiting_shoot drain
    %% branch instead of the read_request one.
    timer:sleep(20),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% No 4xx written — drain bypasses the response.
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

tcp_closed_while_awaiting_request_exits_silently_test() ->
    %% Peer closes while the conn waits for a request's first byte.
    %% The scripted close is delivered as the active-mode close event
    %% the conn is parked on.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_scripted_sink(Self, Tag, [{passive, {error, closed}}]),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(closed)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% No response — peer closed mid-headers.
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

tcp_error_while_awaiting_request_exits_silently_test() ->
    %% Any non-timeout, non-closed transport error (e.g. econnreset)
    %% while awaiting a request → silent exit.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_scripted_sink(Self, Tag, [{passive, {error, econnreset}}]),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(tcp_err)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

%% --- mid-request passive recv -------------------------------------
%%
%% The conn reads a request's first byte in active mode and the rest
%% passively, so these drive a PARTIAL request in first and then fail
%% the remainder. Sink: deliver `Partial` when the conn arms, then
%% behave per `Then` on the passive recv that follows.

spawn_partial_then_sink(Logger, Tag, Partial, Then) ->
    spawn(fun() -> partial_then_loop(Logger, Tag, Partial, Then, false) end).

partial_then_loop(Logger, Tag, Partial, Then, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} when not Delivered ->
            ConnPid ! {roadrunner_fake_data, fake, Partial},
            partial_then_loop(Logger, Tag, Partial, Then, true);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            case Then of
                silent ->
                    %% No reply: the transport honours the caller's
                    %% timeout, so recv returns `{error, timeout}`.
                    ok;
                {reply, Result} ->
                    ConnPid ! {roadrunner_fake_recv_reply, Result}
            end,
            partial_then_loop(Logger, Tag, Partial, Then, Delivered);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            partial_then_loop(Logger, Tag, Partial, Then, Delivered);
        _Other ->
            partial_then_loop(Logger, Tag, Partial, Then, Delivered)
    end.

%% Request line + one header, no terminating CRLF — parses as `{more, _}`
%% so the conn goes back for the remainder.
partial_request() -> ~"GET / HTTP/1.1\r\nHost: x\r\n".

drain_during_body_recv_exits_silently_test() ->
    %% Drain arriving while the conn is reading the rest of a request:
    %% picked up by the mailbox check between drain ticks, after a
    %% stray message ahead of it in the queue is skipped.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_partial_then_sink(Self, Tag, partial_request(), silent),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(drain_passive)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% Let the conn take the partial request and block on the remainder.
    timer:sleep(50),
    Pid ! {junk_from_a_buggy_lib, make_ref()},
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 3000 -> error(no_normal_exit)
    end,
    %% Drain bypasses the response — no 408 for the half-sent request.
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

request_timeout_during_body_recv_writes_408_test() ->
    %% The absolute deadline is enforced across drain ticks: a client
    %% that sends half a request and stalls gets a 408.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_partial_then_sink(Self, Tag, partial_request(), silent),
    Opts = fake_opts(timeout_passive, #{request_timeout => 250}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 5000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 408", _/binary>>, Sent),
    Sink ! stop.

drain_during_message_body_exits_silently_test() ->
    %% Drain arriving while the conn is reading a message body — the
    %% path past the header parse, where the recv closure built by
    %% `roadrunner_conn:make_recv/4` owns the socket. Each read is
    %% capped at the drain-check interval, so the tick after the drain
    %% lands closes the conn cleanly; without the cap the conn would
    %% hold the full request_timeout, outlive the drain deadline and be
    %% hard-killed by `roadrunner_listener:drain/2`.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
    Sink = spawn_headers_then_drain_sink(Self, Tag, Headers),
    Opts = fake_opts(drain_body, #{
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% Drain bypasses the response — no 408 for the half-sent body.
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

body_read_resumes_after_drain_tick_test() ->
    %% The counterpart: a drain-check tick that finds no drain must not
    %% end the request. The peer pauses (one recv timeout) and then sends
    %% the body, which still completes normally.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        {passive, {error, timeout}},
        {passive, {ok, ~"hello"}}
    ]),
    Opts = fake_opts(body_tick, #{
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertMatch({_, _}, binary:match(Sent, ~"hello")),
    Sink ! stop.

%% Delivers a full header block, then answers every body recv with a
%% drain-check tick, sending `{roadrunner_drain, _}` to the conn BEFORE
%% the reply. `roadrunner_transport:recv/3` waits on a selective receive
%% for its reply, so same-sender ordering puts the drain in the mailbox
%% before the conn loops back to check it. Deterministic — no sleep.
spawn_headers_then_drain_sink(Logger, Tag, Headers) ->
    spawn(fun() -> headers_then_drain_loop(Logger, Tag, Headers, false) end).

headers_then_drain_loop(Logger, Tag, Headers, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} when not Delivered ->
            ConnPid ! {roadrunner_fake_data, fake, Headers},
            headers_then_drain_loop(Logger, Tag, Headers, true);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_drain, infinity},
            ConnPid ! {roadrunner_fake_recv_reply, {error, timeout}},
            headers_then_drain_loop(Logger, Tag, Headers, Delivered);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            headers_then_drain_loop(Logger, Tag, Headers, Delivered);
        _Other ->
            headers_then_drain_loop(Logger, Tag, Headers, Delivered)
    end.

tcp_error_during_body_recv_exits_silently_test() ->
    %% A transport error on the remainder of a request → silent exit.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_partial_then_sink(
        Self, Tag, partial_request(), {reply, {error, econnreset}}
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(err_passive)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 3000 -> error(no_normal_exit)
    end,
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

peer_close_during_body_recv_reports_peer_closed_test() ->
    %% The peer closing (or resetting) during the passive read of a
    %% request's remainder ends the connection silently, and
    %% `listener_conn_close` names why: `peer_closed` for a close, and the
    %% transport reason otherwise. Real sockets reach these paths only when
    %% a close lands mid-request, so drive both deterministically here.
    [
        assert_mid_request_close_reason(Result, Reason)
     || {Result, Reason} <- [
            {{error, closed}, peer_closed},
            {{error, econnreset}, {transport, econnreset}}
        ]
    ].

assert_mid_request_close_reason(Result, Reason) ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [[roadrunner, listener, conn_close]]),
    Sink = spawn_partial_then_sink(Self, Tag, partial_request(), {reply, Result}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(mid_request_close)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 3000 -> error(no_normal_exit)
    end,
    ?assertMatch(
        {[roadrunner, listener, conn_close], #{reason := Reason}}, next_event(Tag, 200)
    ),
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    detach_telemetry(Tag),
    Sink ! stop.

partial_request_then_remainder_parses_test() ->
    %% Drives the `{more, _}` branch — first packet has only the request
    %% line, second packet completes the headers. Both must parse + the
    %% handler dispatches a 200.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_two_chunks_with_log(
        Self, Tag, ~"GET / HTTP/1.1\r\n", ~"Host: x\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(partial)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    Sink ! stop.

head_a_byte_at_a_time_then_a_pipelined_request_test() ->
    %% Each byte of the head is a read of its own, and the one that ends it
    %% brings the next request along: both are answered, read passively and
    %% by message (`hibernate_after`) alike.
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    <<Head:(byte_size(Req) - 1)/binary, Last/binary>> = Req,
    Script =
        [{passive, {ok, <<Byte>>}} || <<Byte>> <= Head] ++
            [{passive, {ok, <<Last/binary, Req/binary>>}}],
    lists:foreach(
        fun(Fields) ->
            Sent = sent_for(Script, Fields#{
                dispatch =>
                    {handler, roadrunner_keepalive_handler,
                        fun roadrunner_keepalive_handler:handle/1, undefined},
                max_keep_alive_requests => 2
            }),
            ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 200", [global])))
        end,
        [#{}, #{hibernate_after => 5000}]
    ).

head_in_pieces_past_the_request_line_limit_answers_414_test() ->
    %% The limit holds on the way, with no end of the head in sight.
    Script = [
        {passive, {ok, ~"GET /"}} | lists:duplicate(100, {passive, {ok, binary:copy(~"a", 100)}})
    ],
    ?assertMatch(<<"HTTP/1.1 414", _/binary>>, sent_for(Script, #{})).

%% What a connection that reads `Script` sends until it ends.
sent_for(Script, Fields) ->
    Tag = make_ref(),
    Sink = spawn_scripted_sink(self(), Tag, Script),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(head_in_pieces, Fields)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 5000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    Sent.

setopts_on_dead_socket_exits_silently_test() ->
    %% A dead sink causes `roadrunner_transport:setopts/2` to return
    %% `{error, einval}` (the fake transport mirrors real-socket
    %% behavior). The conn must exit cleanly without writing.
    %%
    %% Phase A' default path uses passive recv (no setopts call) —
    %% so to exercise this code path the test opts into the
    %% active-mode `recv_active` branch via `hibernate_after`.
    Self = self(),
    Tag = make_ref(),
    DeadSink = spawn(fun() -> ok end),
    DeadRef = monitor(process, DeadSink),
    receive
        {'DOWN', DeadRef, process, DeadSink, _} -> ok
    after 1000 -> error(dead_sink_didnt_exit)
    end,
    attach_telemetry(Tag, [
        [roadrunner, listener, accept],
        [roadrunner, listener, conn_close]
    ]),
    Opts = fake_opts(deadsock, #{hibernate_after => 5000}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, DeadSink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% accept fired (shoot transitioned to read_request_phase) and
    %% conn_close fired on exit_clean.
    ?assertEqual([roadrunner, listener, accept], next_event_name(Tag, 200)),
    ?assertEqual([roadrunner, listener, conn_close], next_event_name(Tag, 200)),
    detach_telemetry(Tag),
    _ = Self.

proxy_header_wait_on_dead_socket_closes_test() ->
    %% The PROXY header wait arms the socket `{active, once}`; on a socket
    %% that fails it, the conn reports the failure as a bad header and exits
    %% cleanly, without an accept.
    Tag = make_ref(),
    DeadSink = spawn(fun() -> ok end),
    DeadRef = monitor(process, DeadSink),
    receive
        {'DOWN', DeadRef, process, DeadSink, _} -> ok
    after 1000 -> error(dead_sink_didnt_exit)
    end,
    attach_telemetry(Tag, [
        [roadrunner, listener, accept],
        [roadrunner, listener, accept_error]
    ]),
    Opts = fake_opts(deadproxy, #{proxy_protocol => true}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, DeadSink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual([roadrunner, listener, accept_error], next_event_name(Tag, 200)),
    ?assertEqual(timeout, next_event_name(Tag, 100)),
    detach_telemetry(Tag).

slowloris_during_passive_recv_drops_client_test() ->
    %% Passive recv path: a real slowloris client dribbles bytes — one
    %% byte inside the 1 s grace, then a second byte after the grace
    %% boundary, keeping the running average far below `min_rate`. The
    %% rate window is anchored at the FIRST byte (not at phase entry), so
    %% the drop is driven by genuine slow transmission. The conn must
    %% close silently.
    Self = self(),
    %% Deliver 1 byte immediately (anchors the window), then sleep past
    %% the grace and deliver 1 more byte. Total 2 bytes over ~1.2 s
    %% (~1.7 B/s), well under 1 MB/s. The conn's drain-tick recvs during
    %% the sleep queue up; the held reply lands on whichever recv is
    %% pending when the sink wakes.
    Sink = spawn(fun() ->
        %% First byte lands on the active-mode wait for the request's
        %% first byte; the dribble that follows is read passively.
        receive
            {roadrunner_fake_setopts, C1, _} ->
                C1 ! {roadrunner_fake_data, fake, ~"G"}
        after 5000 -> ok
        end,
        timer:sleep(1200),
        receive
            {roadrunner_fake_recv, C2, _, _} ->
                C2 ! {roadrunner_fake_recv_reply, {ok, ~"E"}}
        after 5000 -> ok
        end,
        receive
            stop -> ok
        after 5000 -> ok
        end
    end),
    Opts = fake_opts(slow_passive, #{
        min_bytes_per_second => 1000000
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 4000 -> error(no_normal_exit_on_slowloris)
    end,
    Sink ! stop,
    _ = Self.

slowloris_during_active_mode_recv_drops_client_test() ->
    %% Active-mode hibernate path: a real slowloris client dribbles bytes
    %% — one byte inside the 1 s grace, then a second byte after the
    %% grace boundary, with `min_rate` set high enough that the running
    %% average falls under it. The window is anchored at the first byte.
    %% The conn must close silently (no 408, same as the passive path's
    %% slowloris branch).
    Self = self(),
    %% Deliver 1 byte immediately (anchors the window), then sleep past
    %% the grace and deliver 1 more byte. Total 2 bytes over ~1.2 s
    %% (~1.7 B/s), well under 1 MB/s.
    Sink = spawn(fun() ->
        receive
            {roadrunner_fake_setopts, C1, _} ->
                C1 ! {roadrunner_fake_data, fake, ~"G"}
        after 5000 -> ok
        end,
        timer:sleep(1200),
        receive
            {roadrunner_fake_setopts, C2, _} ->
                C2 ! {roadrunner_fake_data, fake, ~"E"}
        after 5000 -> ok
        end,
        receive
            stop -> ok
        after 5000 -> ok
        end
    end),
    Opts = fake_opts(slow_active, #{
        hibernate_after => 5000,
        min_bytes_per_second => 1000000
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 4000 -> error(no_normal_exit_on_slowloris)
    end,
    Sink ! stop,
    _ = Self.

keep_alive_reuse_after_idle_serves_second_request_passive_test() ->
    %% Regression: a reused keep-alive connection that idles past the
    %% grace before its next request must NOT be dropped. The rate window
    %% is anchored at the first byte of each request, so the idle gap is
    %% not counted as slow transmission. Under the old phase-entry anchor
    %% the second request was silently dropped (one response on the wire).
    Self = self(),
    Tag = make_ref(),
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_keepalive_idle_sink(Self, Tag, Req, 1500),
    Opts = fake_opts(ka_reuse_passive, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        max_keep_alive_requests => 2,
        keep_alive_timeout => 5000,
        request_timeout => 5000,
        min_bytes_per_second => 1000000
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 6000 -> error(no_normal_exit_on_keep_alive_reuse)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Two 200 OK responses on the wire (leading empty + one per response).
    ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    Sink ! stop.

keep_alive_reuse_after_idle_serves_second_request_hibernate_test() ->
    %% Same regression on the active-mode hibernate path: `hibernate_after`
    %% is short enough that the conn hibernates during the idle gap and
    %% wakes via `recv_request_bytes_hib` when the second request arrives.
    Self = self(),
    Tag = make_ref(),
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_keepalive_idle_sink(Self, Tag, Req, 1500),
    Opts = fake_opts(ka_reuse_hib, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        max_keep_alive_requests => 2,
        keep_alive_timeout => 5000,
        request_timeout => 5000,
        hibernate_after => 50,
        min_bytes_per_second => 1000000
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 6000 -> error(no_normal_exit_on_keep_alive_reuse)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    Sink ! stop.

stray_msg_during_read_request_is_ignored_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_silent_sink_with_send_log(Self, Tag),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(stray2)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    timer:sleep(20),
    Pid ! {junk, ref},
    Pid ! 42,
    timer:sleep(20),
    ?assert(is_process_alive(Pid)),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

shoot_fires_accept_paired_with_conn_close_test() ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [
        [roadrunner, listener, accept],
        [roadrunner, listener, conn_close]
    ]),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(accept, #{listener_name => accept}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% accept fired before close, both for the same listener
    ?assertEqual([roadrunner, listener, accept], next_event_name(Tag, 200)),
    ?assertEqual([roadrunner, listener, conn_close], next_event_name(Tag, 200)),
    detach_telemetry(Tag),
    Sink ! stop.

middleware_pipeline_runs_when_listener_has_middlewares_test() ->
    %% Covers the `false` branch of run_pipeline's empty-middleware
    %% short-circuit — when ListenerMws is non-empty, compose runs.
    %% The middleware sets a marker into the request body via a
    %% no-op continuation. Asserts the response still lands and the
    %% middleware ran (echo handler reflects the body).
    Self = self(),
    Tag = make_ref(),
    Body = ~"mw-marker",
    Req = iolist_to_binary([
        ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: ",
        integer_to_binary(byte_size(Body)),
        ~"\r\n\r\n",
        Body
    ]),
    Sink = spawn_active_sink_with_send_log(Self, Tag, Req),
    %% Identity middleware — just calls Inner(Req). Exercises the
    %% compose path without changing the response.
    Identity = fun(R, Inner) -> Inner(R) end,
    Opts = fake_opts(mw, #{
        middlewares => [Identity],
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, Body)),
    Sink ! stop.

handler_crash_writes_500_and_fires_request_exception_test() ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [
        [roadrunner, request, start],
        [roadrunner, request, stop],
        [roadrunner, request, exception]
    ]),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(crash, #{
        dispatch =>
            {handler, roadrunner_crashing_handler, fun roadrunner_crashing_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 500", _/binary>>, Sent),
    %% start fired before exception; stop did NOT fire (crash branch).
    %% The exception carries the stacktrace of the handler's raise.
    ?assertEqual([roadrunner, request, start], next_event_name(Tag, 200)),
    {[roadrunner, request, exception], #{stacktrace := Stack}} = next_event(Tag, 200),
    ?assertMatch([{roadrunner_crashing_handler, handle, 1, _} | _], Stack),
    ?assertEqual(timeout, next_event_name(Tag, 50)),
    detach_telemetry(Tag),
    Sink ! stop.

stream_crash_closes_the_conn_and_releases_the_slot_test() ->
    %% A stream fun that raises once its head is out, as one that matches
    %% `ok = Send(...)` does when the client is gone: the request ends as an
    %% exception, nothing more is written, and the conn leaves through its
    %% close path with its slot released.
    Fun = fun(Send) ->
        ok = Send(~"part", nofin),
        error(client_gone)
    end,
    {Sent, Events} = writer_ends(roadrunner_stream_handler, Fun, fun(_Conn) -> ok end),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertEqual(nomatch, binary:match(Sent, ~"HTTP/1.1 500")),
    ?assertEqual(nomatch, binary:match(Sent, ~"0\r\n\r\n")),
    ?assertMatch([{exception, #{kind := error, reason := client_gone}}, {conn_close, _}], Events).

stream_shutdown_exit_ends_the_request_as_a_stop_test() ->
    %% `{shutdown, _}` is the OTP way to stop on purpose: no exception.
    Fun = fun(_Send) -> exit({shutdown, done}) end,
    {_Sent, Events} = writer_ends(roadrunner_stream_handler, Fun, fun(_Conn) -> ok end),
    ?assertMatch([{stop, #{status := 200}}, {conn_close, _}], Events).

loop_crash_closes_the_conn_and_releases_the_slot_test() ->
    {_Sent, Events} = writer_ends(
        roadrunner_crashing_loop_handler, loop, fun(Conn) -> Conn ! boom end
    ),
    ?assertMatch([{exception, #{kind := error, reason := boom}}, {conn_close, _}], Events).

loop_terminated_by_sys_ends_the_request_as_a_stop_test() ->
    {_Sent, Events} = writer_ends(
        roadrunner_crashing_loop_handler, loop, fun(Conn) -> sys:terminate(Conn, shutdown) end
    ),
    ?assertMatch([{stop, #{status := 200}}, {conn_close, _}], Events).

handler_return_that_cannot_be_sent_is_answered_500_test_() ->
    %% A return that is no response with its request is a crash of the
    %% handler, as is a header value with a line break. The response queued
    %% before it still goes out, once and first, then a 500, and the conn
    %% closes with its slot released.
    [
        ?_assertMatch(
            [<<"HTTP/1.1 200", _/binary>>, <<" 500", _/binary>>],
            binary:split(
                crash_answer(
                    fun
                        (#{target := ~"/first"} = Req) -> {{200, [], ~"first"}, Req};
                        (Req) -> Return(Req)
                    end,
                    ~"GET /first HTTP/1.1\r\nHost: x\r\n\r\n"
                ),
                ~"firstHTTP/1.1",
                [global]
            )
        )
     || Return <- [
            fun(_Req) -> not_a_result end,
            fun(_Req) -> {{200, [], ~"ok"}, not_a_request} end,
            fun(_Req) -> {{200, [], ~"ok"}, #{}} end,
            fun(_Req) -> {{send, [], fun(Req) -> Req end}, #{}} end,
            fun(Req) -> {{not_a, response}, Req} end,
            fun(Req) -> {{stream, 200, [], not_a_fun}, Req} end,
            fun(Req) -> {{loop, not_a_status, [], state}, Req} end,
            fun(Req) -> {{sendfile, 200, [], not_a_file}, Req} end,
            fun(Req) -> {{websocket, "not_a_module", state}, Req} end,
            fun(Req) -> {{websocket, roadrunner_ws_lifecycle_handler, state, not_opts}, Req} end,
            fun(Req) -> {{200, [{~"x-a", ~"b\r\nc: d"}], ~"ok"}, Req} end
        ]
    ].

send_fun_that_returns_no_request_is_answered_test() ->
    %% It sent nothing, so the client is told.
    Handle = fun(Req) -> {{send, [], fun(_) -> not_a_request end}, Req} end,
    ?assertMatch(<<"HTTP/1.1 500", _/binary>>, crash_answer(Handle, ~"")).

send_fun_that_answers_and_returns_no_request_closes_the_conn_test() ->
    Fun = fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"done", Req),
        #{}
    end,
    Sent = crash_answer(fun(Req) -> {{send, [], Fun}, Req} end, ~""),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertEqual(nomatch, binary:match(Sent, ~" 500")).

%% What the client is sent when `Handle` fails on the last request, after the
%% ones in `Before`. The conn must end normally, its slot released, with one
%% `request_exception`.
crash_answer(Handle, Before) ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [[roadrunner, request, exception]]),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, <<Before/binary, "GET / HTTP/1.1\r\nHost: x\r\n\r\n">>
    ),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(crash_answer, #{
        client_counter => Counter,
        dispatch => {handler, roadrunner_hello_handler, Handle, undefined}
    }),
    {ok, Conn} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Conn),
    Conn ! shoot,
    receive
        {'DOWN', Ref, process, Conn, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error(no_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch({[roadrunner, request, exception], #{kind := error}}, next_event(Tag, 2000)),
    detach_telemetry(Tag),
    Sink ! stop,
    Sent.

%% Run one request answered by a stream (`Fun`) or a loop response, call
%% `Then` with the conn, and return what it sent and the events it ended
%% with, once it exited normally with its slot released.
writer_ends(Handler, Writer, Then) ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [
        [roadrunner, request, stop],
        [roadrunner, request, exception],
        [roadrunner, listener, conn_close]
    ]),
    Sink = spawn_active_sink_with_send_log(Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Handle =
        case Writer of
            loop -> fun Handler:handle/1;
            Fun -> fun(Req) -> {{stream, 200, [], Fun}, Req} end
        end,
    Opts = fake_opts(writer_ends, #{
        client_counter => Counter,
        dispatch => {handler, Handler, Handle, undefined}
    }),
    {ok, Conn} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Conn),
    Conn ! shoot,
    %% The head is out, so the writer runs from here on.
    Head =
        receive
            {Tag, sent, Data} -> Data
        after 2000 -> error(no_head)
        end,
    _ = Then(Conn),
    receive
        {'DOWN', Ref, process, Conn, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error(no_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sent = iolist_to_binary([Head | collect_sends(Tag, 100)]),
    Events = [
        begin
            {[roadrunner, _, Name], Meta} = next_event(Tag, 2000),
            {Name, Meta}
        end
     || _ <- [request, conn]
    ],
    detach_telemetry(Tag),
    Sink ! stop,
    {Sent, Events}.

interim_buffered_response_writes_500_test() ->
    %% A handler returning a 1xx status is a misuse (RFC 9110 §15.2), in
    %% any response shape: the conn loop answers 500 rather than put an
    %% invalid interim status on the wire as the final response.
    [interim_response_writes_500(Path) || Path <- [~"/", ~"/stream", ~"/loop", ~"/sendfile"]].

interim_response_writes_500(Path) ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_once(
        Self, Tag, <<"GET ", Path/binary, " HTTP/1.1\r\nHost: x\r\n\r\n">>
    ),
    Opts = fake_opts(interim, #{
        dispatch =>
            {handler, roadrunner_interim_handler, fun roadrunner_interim_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 500", _/binary>>, Sent),
    Sink ! stop.

post_body_echoes_via_auto_mode_test() ->
    Self = self(),
    Tag = make_ref(),
    Body = ~"hello-body",
    Req = iolist_to_binary([
        ~"POST /echo HTTP/1.1\r\n",
        ~"Host: x\r\n",
        ~"Content-Length: ",
        integer_to_binary(byte_size(Body)),
        ~"\r\n\r\n",
        Body
    ]),
    Sink = spawn_active_sink_with_send_log(Self, Tag, Req),
    Opts = fake_opts(echo, #{
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Response includes the echoed body — assert the body bytes are
    %% present at the end of the wire output.
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, Body)),
    Sink ! stop.

oversized_body_writes_413_and_fires_request_rejected_test() ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [[roadrunner, request, rejected]]),
    %% max_content_length is 5 bytes — declared CL of 100 must be rejected.
    Req = iolist_to_binary([
        ~"POST /echo HTTP/1.1\r\n",
        ~"Host: x\r\n",
        ~"Content-Length: 100\r\n\r\n",
        binary:copy(<<"x">>, 100)
    ]),
    Sink = spawn_active_sink_with_send_log(Self, Tag, Req),
    Opts = fake_opts(big, #{
        max_content_length => 5,
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 413", _/binary>>, Sent),
    ?assertEqual([roadrunner, request, rejected], next_event_name(Tag, 200)),
    detach_telemetry(Tag),
    Sink ! stop.

body_recv_timeout_writes_408_test() ->
    %% Headers say Content-Length: 100 but the body never arrives. Each
    %% read is capped at the drain-check interval, so the scripted
    %% timeout is only a tick; the conn keeps ticking until the absolute
    %% deadline, and that is what read_body reports as
    %% {error, request_timeout} → 408 + exit. Hence the short
    %% request_timeout — otherwise the test waits out the default.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
    %% Default recv path is passive for headers AND body, so both
    %% script items are `{passive, _}` — no `{active, _}` setopts
    %% dispatch unless `hibernate_after` is set (covered by the
    %% hibernate_path_handles_* tests below).
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        {passive, {error, timeout}}
    ]),
    Opts = fake_opts(body_to, #{
        request_timeout => 250,
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 408", _/binary>>, Sent),
    Sink ! stop.

body_slow_client_exits_silently_test() ->
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        {passive, {error, slow_client}}
    ]),
    Opts = fake_opts(body_slow, #{
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    %% Slow client → silent close, no 4xx written.
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    Sink ! stop.

body_recv_error_writes_400_test() ->
    %% Generic recv error mid-body (not timeout, not slow_client) maps
    %% to a 400.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        {passive, {error, closed}}
    ]),
    Opts = fake_opts(body_err, #{
        dispatch =>
            {handler, roadrunner_echo_body_handler, fun roadrunner_echo_body_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 400", _/binary>>, Sent),
    Sink ! stop.

manual_mode_dispatches_with_body_reader_test() ->
    %% Manual mode skips the auto-buffer read and hands a body_reader to
    %% the handler. The manual handler reads the body explicitly,
    %% returning 200 ok. Use `Connection: close` so the conn closes
    %% after the single request rather than looping back keep-alive
    %% (which the manual handler doesn't disable on its own).
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 5\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        {passive, {ok, ~"hello"}}
    ]),
    Opts = fake_opts(manual, #{
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_manual_keepalive_handler,
                fun roadrunner_manual_keepalive_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    Sink ! stop.

manual_mode_bad_framing_writes_400_test() ->
    %% Non-chunked Transfer-Encoding rejected by `body_framing/1` →
    %% 400 + exit, before the handler is invoked.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [{passive, {ok, Headers}}]),
    Opts = fake_opts(manual_bad, #{
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_manual_keepalive_handler,
                fun roadrunner_manual_keepalive_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 400", _/binary>>, Sent),
    Sink ! stop.

not_found_writes_404_test() ->
    %% Router dispatch with no matching route → 404.
    Self = self(),
    Tag = make_ref(),
    %% Publish an empty route table under the listener name so
    %% `resolve_handler/2` finds the routes ets entry but returns
    %% `not_found` for any path.
    Listener = nf404,
    Compiled = roadrunner_router:compile([], []),
    persistent_term:put({roadrunner_routes, Listener}, Compiled),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET /missing HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(Listener, #{
        dispatch => {router, Listener}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 404", _/binary>>, Sent),
    Sink ! stop,
    persistent_term:erase({roadrunner_routes, Listener}).

method_not_allowed_writes_405_test() ->
    %% Router dispatch where the path matches but the method isn't in the
    %% route's allowlist → 405 with a comma-joined, sorted Allow header,
    %% emitted before any pipeline runs.
    Self = self(),
    Tag = make_ref(),
    Listener = mna405,
    Compiled = roadrunner_router:compile(
        [
            #{
                path => ~"/post-only",
                handler => roadrunner_test_handler,
                methods => [~"POST", ~"DELETE"]
            }
        ],
        []
    ),
    persistent_term:put({roadrunner_routes, Listener}, Compiled),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET /post-only HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(Listener, #{
        dispatch => {router, Listener}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 405", _/binary>>, Sent),
    %% Allow header is sorted: DELETE < POST.
    ?assertNotEqual(nomatch, binary:match(Sent, ~"DELETE, POST")),
    Sink ! stop,
    persistent_term:erase({roadrunner_routes, Listener}).

two_pipelined_requests_in_one_packet_serve_both_test() ->
    %% RFC 7230 §6.3 pipelining — two requests delivered as one TCP
    %% packet should both be served. The keepalive handler (no
    %% `Connection: close`) lets keep-alive engage. The second
    %% request closes via the test's `max_keep_alive_requests := 2`
    %% cap so the conn exits cleanly without a third iteration.
    Self = self(),
    Tag = make_ref(),
    Both =
        ~"GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_active_sink_with_send_log(Self, Tag, Both),
    Opts = fake_opts(pipelined, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        max_keep_alive_requests => 2
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Two 200 OK responses on the wire (split into 3 tokens by the
    %% leading empty + one per response).
    ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    Sink ! stop.

pipelined_responses_coalesce_into_one_send_test() ->
    %% Three pipelined requests in one delivery: their responses queue
    %% while the loop spins on `buffered` and reach the wire as ONE
    %% send when the loop is about to block for the next request — the
    %% coalescing observable is the send COUNT, not just the bytes.
    Self = self(),
    Tag = make_ref(),
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_active_sink_once(
        Self, Tag, <<Req/binary, Req/binary, Req/binary>>
    ),
    Opts = fake_opts(coalesced, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sends = collect_sends(Tag, 200),
    ?assertEqual(1, length(Sends)),
    Sent = iolist_to_binary(Sends),
    ?assertEqual(4, length(binary:split(Sent, ~"HTTP/1.1 200", [global]))),
    Sink ! stop.

%% A burst's responses are written together, but not held past 64 KB and
%% one response: a client that pipelines small requests for large responses
%% and reads none would have the connection hold all of them. Each head
%% counts too. The order stays, and so does the close after the last.
pipelined_responses_are_written_as_they_add_up_test() ->
    Body = binary:copy(~"r", 10000),
    ?assertEqual({[7, 7, 6], 20}, burst_writes(20, Body)),
    ?assertEqual({[16], 16}, burst_writes(16, ~"hello")),
    ?assertEqual({[100], 100}, burst_writes(100, ~"hello")),
    ?assertEqual({[129, 129, 42], 300}, burst_writes(300, ~"")),
    %% A response over the limit on its own goes out as it comes.
    ?assertEqual({[1, 1, 1], 3}, burst_writes(3, binary:copy(~"r", 70000))).

%% The responses in each write of a connection whose client sent
%% `Requests` requests at once, the last asking to close, and how many
%% came back in the order of their requests.
burst_writes(Requests, Body) ->
    Tag = make_ref(),
    Get = fun(I, More) ->
        [~"GET /", integer_to_binary(I), ~" HTTP/1.1\r\nHost: x\r\n", More, ~"\r\n"]
    end,
    Burst = iolist_to_binary([
        [Get(I, ~"") || I <- lists:seq(1, Requests - 1)], Get(Requests, ~"Connection: close\r\n")
    ]),
    Sink = spawn_active_sink_once(self(), Tag, Burst),
    Answer = fun(#{target := <<"/", I/binary>>} = Req) ->
        {{200, [{~"x-request", I}], Body}, Req}
    end,
    Opts = fake_opts(burst_writes, #{
        dispatch => {handler, roadrunner_keepalive_handler, Answer, undefined},
        max_keep_alive_requests => infinity
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 5000 -> error(no_normal_exit)
    end,
    Writes = [iolist_to_binary(Send) || Send <- collect_sends(Tag, 200)],
    Sink ! stop,
    {ok, Id} = re:compile(~"x-request: ([0-9]+)"),
    {match, Ids} = re:run(iolist_to_binary(Writes), Id, [global, {capture, all_but_first, binary}]),
    InOrder = [integer_to_binary(I) || I <- lists:seq(1, Requests)],
    ?assertEqual(InOrder, lists:append(Ids)),
    {[length(binary:matches(Write, ~"HTTP/1.1 200")) || Write <- Writes], length(Ids)}.

manual_mode_bodyless_pipelined_requests_coalesce_test() ->
    %% Manual body-buffering builds a body_reader for every request —
    %% for a bodyless one its framing is `none`, so the pre-drain flush
    %% is skipped and the pipelined batch stays coalesced: both
    %% responses in one send.
    Self = self(),
    Tag = make_ref(),
    Req = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_active_sink_once(Self, Tag, <<Req/binary, Req/binary>>),
    Opts = fake_opts(manual_coalesced, #{
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sends = collect_sends(Tag, 200),
    ?assertEqual(1, length(Sends)),
    Sent = iolist_to_binary(Sends),
    ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 200", [global]))),
    Sink ! stop.

pipelined_response_precedes_error_for_malformed_followup_test() ->
    %% A valid request pipelined ahead of garbage: the queued 200 must
    %% flush BEFORE the 400 hits the wire, so the client attributes
    %% each response to the right request.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self,
        Tag,
        ~"GET / HTTP/1.1\r\nHost: x\r\n\r\nNOT-A-VALID-REQUEST-LINE\r\n\r\n"
    ),
    Opts = fake_opts(coalesce_order, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    {Pos200, _} = binary:match(Sent, ~"HTTP/1.1 200"),
    {Pos400, _} = binary:match(Sent, ~"HTTP/1.1 400"),
    ?assert(Pos200 < Pos400),
    Sink ! stop.

keep_alive_max_cap_closes_after_max_test() ->
    %% `max_keep_alive_requests := 1` — the single served request hits
    %% the cap and the conn closes (no second iteration even though
    %% keep-alive is otherwise eligible).
    Self = self(),
    Tag = make_ref(),
    Both =
        ~"GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Sink = spawn_active_sink_with_send_log(Self, Tag, Both),
    Opts = fake_opts(max1, #{max_keep_alive_requests => 1}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Exactly one 200 OK on the wire — second request never dispatched.
    ?assertEqual(2, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    Sink ! stop.

manual_mode_drain_failure_closes_cleanly_test() ->
    %% Manual handler returns 200 without reading the body. drain_body/1
    %% then has to consume the body_reader's unread bytes — when the
    %% recv in that drain returns `{error, closed}`, drain_body returns
    %% `{error, _}` and the conn must exit cleanly without crashing.
    Self = self(),
    Tag = make_ref(),
    Headers = ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
    Sink = spawn_scripted_sink(Self, Tag, [
        {passive, {ok, Headers}},
        %% No body bytes pre-buffered. The drain will recv → fail.
        {passive, {error, closed}}
    ]),
    Opts = fake_opts(drain_fail, #{
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_conn_loop_lazy_manual_handler,
                fun roadrunner_conn_loop_lazy_manual_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Handler's 200 was written before drain failed.
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    Sink ! stop.

manual_mode_pipelined_leftover_uses_manual_drain_test() ->
    %% Manual handler reads its own body to completion, returns 200
    %% keep-alive friendly. Two pipelined requests are delivered as one
    %% packet — request 1's body is part of the packet, then request 2's
    %% headers + body. After dispatch 1, drain_body returns
    %% `{ok, ManualLeftover}` where ManualLeftover is request 2.
    %% `pipelined_leftover/3` MUST take the manual-mode branch (the
    %% req has `body_reader` set) and feed ManualLeftover to the next
    %% iteration's read_request_phase. Covers the manual-mode clause
    %% of pipelined_leftover/3.
    Self = self(),
    Tag = make_ref(),
    Req1 = ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello",
    Req2 = ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nbye",
    Both = <<Req1/binary, Req2/binary>>,
    Sink = spawn_scripted_sink(Self, Tag, [{passive, {ok, Both}}]),
    Opts = fake_opts(manual_pipe, #{
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_manual_keepalive_handler,
                fun roadrunner_manual_keepalive_handler:handle/1, undefined},
        max_keep_alive_requests => 2
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Two 200 responses on the wire — second one came from request 2
    %% which lived in ManualLeftover after request 1's drain.
    ?assertEqual(3, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    Sink ! stop.

keep_alive_idle_timeout_silently_closes_test() ->
    %% After the first request, the conn waits in `read_request_phase`
    %% (phase=keep_alive) for the next request bytes. With short
    %% `keep_alive_timeout`, the receive's `after` fires and the conn
    %% closes silently — NO 408 (the peer wasn't waiting on a reply).
    %% Uses the `roadrunner_keepalive_handler` (no `Connection: close`)
    %% so keep-alive engages — otherwise the hello handler would
    %% close after request 1 and we'd never enter `phase=keep_alive`.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(ka_to, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        keep_alive_timeout => 50
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Only the first request's 200 — no 408 written for the idle
    %% keep-alive timeout.
    ?assertEqual(2, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    ?assertEqual(nomatch, binary:match(Sent, ~"HTTP/1.1 408")),
    Sink ! stop.

hibernate_after_fires_during_keep_alive_idle_test() ->
    %% With `hibernate_after` set, the conn idle in keep-alive should
    %% enter `process_info(Pid, status) =:= waiting` AND show a
    %% drastically reduced `total_heap_size` after hibernation. We
    %% poll for status=waiting + heap < 5000 words.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 50,
        keep_alive_timeout => 5000
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% Allow time for the request to dispatch and the conn to enter
    %% the keep-alive idle hibernate window.
    timer:sleep(150),
    case process_info(Pid, [status, total_heap_size]) of
        [{status, waiting}, {total_heap_size, Heap}] when Heap < 5000 ->
            ok;
        Other ->
            error({not_hibernated, Other})
    end,
    %% Send drain to wake + clean exit so the test runner doesn't
    %% leak a process.
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit_after_drain)
    end,
    Sink ! stop.

hibernate_path_handles_close_test() ->
    %% Coverage: the hibernate path's ClosedTag clause.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib_closed, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 50
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    timer:sleep(20),
    Pid ! {roadrunner_fake_closed, fake},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

hibernate_path_handles_tcp_error_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib_err, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 50
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    timer:sleep(20),
    Pid ! {roadrunner_fake_error, fake, econnreset},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

hibernate_path_handles_deadline_fired_test() ->
    %% With short keep_alive_timeout AND hibernate_after, the
    %% deadline comes before hibernation does, so the receive's
    %% `after` times the conn out without ever hibernating.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib_dl, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 5000,
        keep_alive_timeout => 50
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

hibernated_conn_still_times_out_on_keep_alive_test() ->
    %% Regression: the conn hibernates well before `keep_alive_timeout`
    %% and the peer never sends again. A hibernated process only wakes on
    %% a message, so the deadline timer armed before hibernating is what
    %% must wake it and close the conn, silently (no 408) on keep-alive.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib_ka_to, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 20,
        keep_alive_timeout => 200
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(hibernated_conn_never_timed_out)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertEqual(2, length(binary:split(Sent, ~"HTTP/1.1 ", [global]))),
    ?assertEqual(nomatch, binary:match(Sent, ~"HTTP/1.1 408")),
    Sink ! stop.

hibernated_conn_still_writes_408_on_request_timeout_test() ->
    %% Same on the first request: a peer that connects and stays silent
    %% past `hibernate_after` still gets its 408 once `request_timeout`
    %% elapses, instead of holding a hibernated conn open forever.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_silent_sink_with_send_log(Self, Tag),
    Opts = fake_opts(hib_req_to, #{
        hibernate_after => 20,
        request_timeout => 200
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(hibernated_conn_never_timed_out)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 408", _/binary>>, Sent),
    Sink ! stop.

hibernate_path_drops_stray_messages_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(hib_stray, #{
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined},
        hibernate_after => 5000,
        keep_alive_timeout => 200
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    timer:sleep(20),
    Pid ! {junk, ref},
    Pid ! 12345,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

request_start_and_stop_pair_with_shared_request_id_test() ->
    Self = self(),
    Tag = make_ref(),
    attach_telemetry(Tag, [
        [roadrunner, request, start],
        [roadrunner, request, stop]
    ]),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(pair)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    {[roadrunner, request, start], StartMeta} = next_event(Tag, 200),
    {[roadrunner, request, stop], StopMeta} = next_event(Tag, 200),
    ?assertEqual(maps:get(request_id, StartMeta), maps:get(request_id, StopMeta)),
    detach_telemetry(Tag),
    Sink ! stop.

head_method_buffered_response_omits_body_test() ->
    %% RFC 9110 §9.3.2 — HEAD must NOT include a message body even
    %% when the handler returns one. The dispatch_response/4 fast
    %% path in conn_loop pattern-matches on `method := ~"HEAD"` and
    %% forces the body to `~""`. Headers (including content-length)
    %% stay as-is so the framing matches what GET would have returned.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"HEAD / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, fake_opts(head)),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Status line + headers, but the hello body bytes should NOT
    %% be on the wire.
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertEqual(nomatch, binary:match(Sent, ~"Hello, roadrunner")),
    Sink ! stop.

stream_response_writes_chunked_body_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(stream, #{
        dispatch =>
            {handler, roadrunner_stream_handler, fun roadrunner_stream_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Stream writes a chunked-encoding response — assert at least the
    %% 200 head landed on the wire.
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hello")),
    Sink ! stop.

loop_response_runs_until_stop_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(looprsp, #{
        dispatch =>
            {handler, roadrunner_loop_handler, fun roadrunner_loop_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% Loop handler registers itself under `roadrunner_loop_test_conn`
    %% and pushes one chunk per inbound msg. Wait for it, then stop.
    timer:sleep(50),
    case whereis(roadrunner_loop_test_conn) of
        undefined ->
            error(loop_handler_not_registered);
        LoopPid ->
            LoopPid ! stop
    end,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    Sink ! stop.

sendfile_response_writes_head_then_body_test() ->
    Self = self(),
    Tag = make_ref(),
    Path = filename:join(["/tmp", "rr_conn_loop_sendfile.txt"]),
    ok = file:write_file(Path, ~"sendfile-content"),
    persistent_term:put({roadrunner_conn_loop_sendfile_handler, file}, Path),
    %% `Connection: close` so the conn exits after this single response.
    %% Sendfile responses honor keep-alive now (see finishing_phase/3);
    %% without the header the conn would idle past this test's deadline.
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ),
    Opts = fake_opts(sendf, #{
        dispatch =>
            {handler, roadrunner_conn_loop_sendfile_handler,
                fun roadrunner_conn_loop_sendfile_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"sendfile-content")),
    Sink ! stop,
    persistent_term:erase({roadrunner_conn_loop_sendfile_handler, file}),
    file:delete(Path).

sendfile_response_skips_body_for_head_method_test() ->
    %% RFC 9110 §9.3.2 — HEAD must not include a message body.
    %% Covers the `~"HEAD"` branch of dispatch_response/4's sendfile clause.
    Self = self(),
    Tag = make_ref(),
    Path = filename:join(["/tmp", "rr_conn_loop_sendfile_head.txt"]),
    ok = file:write_file(Path, ~"never-sent"),
    persistent_term:put({roadrunner_conn_loop_sendfile_handler, file}, Path),
    %% `Connection: close`: sendfile responses are keep-alive eligible,
    %% so an unconditional close header keeps this single-request test
    %% from idling past its deadline.
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"HEAD / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ),
    Opts = fake_opts(sendf_head, #{
        dispatch =>
            {handler, roadrunner_conn_loop_sendfile_handler,
                fun roadrunner_conn_loop_sendfile_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    %% File body must NOT be on the wire — HEAD bypasses the sendfile call.
    ?assertEqual(nomatch, binary:match(Sent, ~"never-sent")),
    Sink ! stop,
    persistent_term:erase({roadrunner_conn_loop_sendfile_handler, file}),
    file:delete(Path).

sendfile_at_keep_alive_ceiling_signals_close_test() ->
    %% RFC 9112 §9.6 — a sendfile response that trips
    %% `max_keep_alive_requests` on an otherwise keep-alive connection must
    %% carry `Connection: close`, even though the client never asked to
    %% close. Mirrors the buffered ceiling case: `ensure_close_signaled/3`
    %% routes both shapes through `with_close_if_closing/3`.
    Self = self(),
    Tag = make_ref(),
    Path = filename:join(["/tmp", "rr_conn_loop_sendfile_ceiling.txt"]),
    ok = file:write_file(Path, ~"sendfile-content"),
    persistent_term:put({roadrunner_conn_loop_sendfile_handler, file}, Path),
    %% No client `Connection: close`: the count ceiling, not the client,
    %% drives the close — exactly the server-initiated case under test.
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(sendf_ceiling, #{
        max_keep_alive_requests => 1,
        dispatch =>
            {handler, roadrunner_conn_loop_sendfile_handler,
                fun roadrunner_conn_loop_sendfile_handler:handle/1, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"\r\nconnection: close\r\n")),
    Sink ! stop,
    persistent_term:erase({roadrunner_conn_loop_sendfile_handler, file}),
    file:delete(Path).

sendfile_dispatch_closes_socket_on_error_test() ->
    %% Sendfile responses honor keep-alive (per finishing_phase/3), so a
    %% mid-write failure would otherwise leave the conn idling for a
    %% truncated request the client will never send. The conn closes
    %% instead.
    %%
    %% We trigger the error by returning a sendfile response pointing at
    %% a missing path: `roadrunner_transport:sendfile/4` returns
    %% `{error, enoent}` from `file:open/2`, exercising the same
    %% close-on-error path a short_write would take in production.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_once(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    HandlerFun = fun(Req) ->
        Resp =
            {sendfile, 200, [{~"content-length", ~"100"}], {
                ~"/tmp/rr_sendfile_missing_xyz_does_not_exist", 0, 100
            }},
        {Resp, Req}
    end,
    Opts = fake_opts(sendf_err, #{
        dispatch => {handler, dummy_handler, HandlerFun, undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% The conn must exit normally within the deadline. Without the
    %% close-on-error guard, the keep-alive recursion would idle in
    %% read_request_phase until `keep_alive_timeout` (5s in fake_opts)
    %% fires — well past the 2s assertion deadline.
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sink ! stop.

websocket_session_runs_in_the_conn_process_test() ->
    %% Full upgrade through the conn: the session runs in the conn process
    %% itself, takes a `{roadrunner_drain, _}` sent to that process, and
    %% once it ends (a close frame injected through the fake socket) the
    %% conn's close path runs: a normal exit with the listener slot back.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, upgrade_request_bytes()),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(ws_inline, #{
        client_counter => Counter,
        dispatch =>
            {handler, roadrunner_ws_upgrade_handler, fun roadrunner_ws_upgrade_handler:handle/1,
                undefined}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    %% The session's first active-once arm tells us the 101 handshake
    %% completed and which process runs the session.
    SessPid =
        receive
            {Tag, ws_armed, P} -> P
        after 2000 -> error(no_session_arm)
        end,
    ?assertEqual(ConnPid, SessPid),
    %% A drain reaches the session directly (the echo handler exports no
    %% handle_drain, so the session just keeps going: liveness is the
    %% observable).
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    ?assert(is_process_alive(ConnPid)),
    ConnPid ! {roadrunner_fake_data, fake, masked_close_frame()},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"101")),
    %% Close-frame reply: opcode byte 0x88.
    ?assertNotEqual(nomatch, binary:match(Sent, <<16#88>>)),
    Sink ! stop.

websocket_handler_crash_closes_conn_and_releases_slot_test() ->
    %% A WebSocket handler that raises ends the session through the conn's
    %% close path: a normal exit and the listener slot released at once,
    %% not left for the slot reaper.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, upgrade_request_bytes()),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(ws_crash, #{
        client_counter => Counter,
        dispatch =>
            {handler, roadrunner_ws_crash_upgrade_handler,
                fun roadrunner_ws_crash_upgrade_handler:handle/1, undefined}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    receive
        {Tag, ws_armed, ConnPid} -> ok
    after 2000 -> error(no_session_arm)
    end,
    ConnPid ! {roadrunner_fake_data, fake, masked_text_frame(~"boom")},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sink ! stop.

websocket_close_lingers_after_an_unread_body_test() ->
    %% Manual body mode, an upgrade request with a body the handler does not
    %% read: the session starts after it, and when it ends the close path
    %% lingers over whatever the client still sends until the client
    %% closes, then exits normally.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, <<
        "GET /ws HTTP/1.1\r\n"
        "Host: x\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "Content-Length: 5\r\n"
        "Expect: 100-continue\r\n\r\n"
        "hello"
    >>),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(ws_linger, #{
        client_counter => Counter,
        body_buffering => manual,
        dispatch =>
            {handler, roadrunner_ws_upgrade_handler, fun roadrunner_ws_upgrade_handler:handle/1,
                undefined}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    receive
        {Tag, ws_armed, ConnPid} -> ok
    after 2000 -> error(no_session_arm)
    end,
    ConnPid ! {roadrunner_fake_data, fake, masked_close_frame()},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    receive
        {Tag, shutdown} -> ok
    after 2000 -> error(no_linger)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sink ! stop.

websocket_bad_return_closes_conn_and_releases_slot_test() ->
    %% A handler result the session does not understand raises in the
    %% session's own code, after the callback returned; it still ends
    %% through the conn's close path with the slot released.
    ws_failure_releases_slot(fun roadrunner_ws_crash_upgrade_handler:bad_return/1).

websocket_invalid_close_code_closes_conn_and_releases_slot_test() ->
    %% `{close, 5000, _, _}` is refused when the close payload is built,
    %% in the session's own code; same clean end.
    ws_failure_releases_slot(fun roadrunner_ws_crash_upgrade_handler:bad_close/1).

ws_failure_releases_slot(Upgrade) ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, upgrade_request_bytes()),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(ws_failure, #{
        client_counter => Counter,
        dispatch => {handler, roadrunner_ws_crash_upgrade_handler, Upgrade, undefined}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    receive
        {Tag, ws_armed, ConnPid} -> ok
    after 2000 -> error(no_session_arm)
    end,
    ConnPid ! {roadrunner_fake_data, fake, masked_text_frame(~"go")},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sink ! stop.

upgrade_request_bytes() ->
    <<
        "GET /ws HTTP/1.1\r\n"
        "Host: x\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    >>.

websocket_upgrade_headers_reach_the_101_test() ->
    %% `{websocket, Mod, State, #{headers => Headers}}`: the handler's headers ride the
    %% 101 after the handshake's, and an entry naming a handshake header is
    %% dropped (the computed value wins, never sent twice).
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, <<
        "GET /ws HTTP/1.1\r\n"
        "Host: x\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    >>),
    Handle = fun(Req) ->
        Headers = [{~"set-cookie", ~"sid=abc; Path=/"}, {~"upgrade", ~"not-websocket"}],
        {{websocket, roadrunner_ws_echo_handler, no_state, #{headers => Headers}}, Req}
    end,
    Opts = fake_opts(ws_upgrade_headers, #{
        dispatch => {handler, roadrunner_ws_upgrade_handler, Handle, undefined}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    SessPid =
        receive
            {Tag, ws_armed, P} -> P
        after 2000 -> error(no_session_arm)
        end,
    SessPid ! {roadrunner_fake_data, fake, masked_close_frame()},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    [Head | _] = binary:split(Sent, ~"\r\n\r\n"),
    [<<"HTTP/1.1 101", _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    ?assertEqual(
        [
            {~"upgrade", ~"websocket"},
            {~"connection", ~"upgrade"},
            {~"sec-websocket-accept", ~"s3pPLMBiTxaQ9kYGzzhZRbK+xOo="},
            {~"set-cookie", ~"sid=abc; Path=/"}
        ],
        [list_to_tuple(binary:split(L, ~": ")) || L <- Lines]
    ).

pipelined_response_flushes_once_before_ws_upgrade_test() ->
    %% A GET pipelined ahead of a WS upgrade: the queued 200 must reach
    %% the wire exactly once, BEFORE the 101 — and never again from a
    %% stale accumulator when the conn finishes after the session.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_ws_sink(Self, Tag, <<
        "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
        "GET /ws HTTP/1.1\r\n"
        "Host: x\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    >>),
    Compiled = roadrunner_router:compile(
        [
            {~"/", roadrunner_keepalive_handler, undefined},
            {~"/ws", roadrunner_ws_upgrade_handler, undefined}
        ],
        []
    ),
    persistent_term:put({roadrunner_routes, ws_after_pipe}, Compiled),
    Opts = fake_opts(ws_after_pipe, #{
        dispatch => {router, ws_after_pipe}
    }),
    {ok, ConnPid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    ConnRef = monitor(process, ConnPid),
    ConnPid ! shoot,
    SessPid =
        receive
            {Tag, ws_armed, P} -> P
        after 2000 -> error(no_session_arm)
        end,
    SessPid ! {roadrunner_fake_data, fake, masked_close_frame()},
    receive
        {'DOWN', ConnRef, process, ConnPid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Exactly one 200, before the 101.
    ?assertEqual(2, length(binary:split(Sent, ~"HTTP/1.1 200", [global]))),
    {Pos200, _} = binary:match(Sent, ~"HTTP/1.1 200"),
    {Pos101, _} = binary:match(Sent, ~"HTTP/1.1 101"),
    ?assert(Pos200 < Pos101),
    Sink ! stop.

websocket_dispatch_invokes_session_run_test() ->
    %% Without proper ws upgrade headers `ws_session:start/6` writes 400
    %% and returns `{rejected, 400}`. We're covering the dispatch_response
    %% websocket clause — a full handshake test lives above and in the
    %% WS suite.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET /ws HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Opts = fake_opts(wsdisp, #{
        dispatch =>
            {handler, roadrunner_ws_upgrade_handler, fun roadrunner_ws_upgrade_handler:handle/1,
                undefined}
    }),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Bad upgrade — ws_session writes a 400.
    ?assertMatch(<<"HTTP/1.1 400", _/binary>>, Sent),
    Sink ! stop.

slot_released_after_parse_exit_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink_with_send_log(
        Self, Tag, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    ),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    Opts = fake_opts(slot_parse, #{client_counter => Counter}),
    {ok, Pid} = roadrunner_conn_loop:start({fake, Sink}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit)
    end,
    ?assertEqual(0, counters:get(Counter, 1)),
    Sink ! stop.

%% --- helpers ---

%% `start/2` returns before the conn first runs, and the conn sets its
%% label as it starts: yield until it has.
await_label(Pid) ->
    case proc_lib:get_label(Pid) of
        undefined ->
            erlang:yield(),
            await_label(Pid);
        Label ->
            Label
    end.

%% --- `{http1, #{active => N}}` reads ---

active_n_arms_once_and_again_only_on_passive_test() ->
    %% The socket is armed with `{active, N}` once, before the first
    %% request; requests and a stray message re-arm nothing; the passive
    %% message arms it again.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{http1_active => 4})),
    ?assertEqual([{active, 4}], expect_setopts(Tag)),
    ok = request_roundtrip(Tag, Pid),
    Pid ! stray,
    ok = request_roundtrip(Tag, Pid),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_passive, fake},
    ?assertEqual([{active, 4}], expect_setopts(Tag)),
    ok = request_roundtrip(Tag, Pid),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

active_n_reads_a_head_and_body_split_across_reads_test() ->
    %% The rest of a head and its body arrive as later messages, read
    %% from the mailbox like the first.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{http1_active => 4})),
    [{active, 4}] = expect_setopts(Tag),
    Pid ! {roadrunner_fake_data, fake, ~"POST / HTTP/1.1\r\nHost: x\r\n"},
    Pid ! {roadrunner_fake_data, fake, ~"Content-Length: 5\r\n\r\nab"},
    Pid ! {roadrunner_fake_data, fake, ~"cde"},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

active_n_hibernating_conn_reads_from_the_mailbox_test() ->
    %% `hibernate_after` keeps the `{active, N}` reads: no arm per request.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{http1_active => 4, hibernate_after => 60000})),
    [{active, 4}] = expect_setopts(Tag),
    ok = request_roundtrip(Tag, Pid),
    ok = request_roundtrip(Tag, Pid),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

active_n_failed_first_arm_exits_test() ->
    %% A socket gone before the first arm ends the conn cleanly.
    Dead = spawn(fun() -> ok end),
    DeadRef = monitor(process, Dead),
    receive
        {'DOWN', DeadRef, process, Dead, _} -> ok
    end,
    {ok, Pid} = roadrunner_conn_loop:start({fake, Dead}, size_opts(#{http1_active => 4})),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    ok = await_normal_exit(Ref, Pid).

active_n_failed_rearm_exits_test() ->
    %% A socket gone by the time its passive message asks for a re-arm.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{http1_active => 4})),
    [{active, 4}] = expect_setopts(Tag),
    ok = request_roundtrip(Tag, Pid),
    ok = stop_sink(Tag),
    Pid ! {roadrunner_fake_passive, fake},
    ok = await_normal_exit(Ref, Pid).

active_n_stream_response_gets_a_passive_socket_test() ->
    %% A streamed response disarms the socket first, and drops a passive
    %% message already queued.
    Tag = make_ref(),
    Opts = fake_opts(active_n_stream, #{
        dispatch =>
            {handler, roadrunner_stream_handler, fun roadrunner_stream_handler:handle/1, undefined},
        http1_active => 4
    }),
    {Pid, Ref} = start_active_n(Tag, Opts),
    [{active, 4}] = expect_setopts(Tag),
    %% Suspended, so all three are queued before it reads the first.
    true = erlang:suspend_process(Pid),
    Pid ! {roadrunner_fake_data, fake, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"},
    Pid ! {roadrunner_fake_data, fake, ~"GET /next HTTP/1.1\r\n"},
    Pid ! {roadrunner_fake_passive, fake},
    true = erlang:resume_process(Pid),
    ?assertEqual([{active, false}], expect_setopts(Tag)),
    ok = await_normal_exit(Ref, Pid),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, iolist_to_binary(collect_sends(Tag, 100))).

active_n_streaming_handler_reads_a_body_queued_at_disarm_test() ->
    %% A manual-mode handler that streams, then reads its body: body bytes
    %% that came in while the socket was armed are still read, in order,
    %% after the disarm.
    Tag = make_ref(),
    Opts = fake_opts(active_n_stream_echo, #{
        %% The handler picks its behaviour from the route state, which this
        %% dispatch form does not set.
        dispatch =>
            {handler, roadrunner_manual_body_handler,
                fun(Req) -> roadrunner_manual_body_handler:handle(Req#{state => stream_echo}) end,
                undefined},
        body_buffering => manual,
        http1_active => 4
    }),
    {Pid, Ref} = start_active_n(Tag, Opts),
    [{active, 4}] = expect_setopts(Tag),
    true = erlang:suspend_process(Pid),
    Pid ! {roadrunner_fake_data, fake, ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n"},
    Pid ! {roadrunner_fake_data, fake, ~"hello"},
    Pid ! {roadrunner_fake_data, fake, ~"world"},
    true = erlang:resume_process(Pid),
    [{active, false}] = expect_setopts(Tag),
    ok = await_normal_exit(Ref, Pid),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"helloworld")).

active_once_hibernating_conn_treats_a_passive_message_as_stray_test() ->
    %% Only an `{active, N}` socket goes passive: on an `{active, once}`
    %% one the message is a stray, and a stray leaves the arm as it is.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{hibernate_after => 60000})),
    [{active, once}] = expect_setopts(Tag),
    Pid ! {roadrunner_fake_passive, fake},
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid),
    ?assertEqual(none, take_setopts(Tag)).

%% --- growing the socket buffer before a large body ---

large_body_grows_the_socket_buffer_once_test() ->
    %% A body with more than `Idle` bytes still to come grows the socket to
    %% `Max` before it is read, once for the connection; a small one, or
    %% one already in, leaves it as it is.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    ok = post_roundtrip(Tag, Pid, 5),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_data, fake, post_head(20, binary:copy(~"a", 20))},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual(none, take_setopts(Tag)),
    ok = post_roundtrip(Tag, Pid, 20),
    ?assertEqual([{buffer, 64}], expect_setopts(Tag)),
    ok = post_roundtrip(Tag, Pid, 20),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

over_cap_body_leaves_the_socket_buffer_small_test() ->
    %% A declared length over the body cap is refused without a read of
    %% the body, so the socket keeps its idle buffer for the linger.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag,
        size_opts(#{
            http1_active => 4,
            grow_recv_buffer => {8, 64},
            max_content_length => 10,
            http1_linger_timeout => 0
        })
    ),
    [{active, 4}] = expect_setopts(Tag),
    Pid ! {roadrunner_fake_data, fake, post_head(20, <<>>)},
    ?assertMatch(<<"HTTP/1.1 413 ", _/binary>>, expect_sent(Tag)),
    ok = await_normal_exit(Ref, Pid),
    ?assertEqual([], all_setopts(Tag)).

large_head_grows_the_socket_buffer_test() ->
    %% A head that fills the idle buffer and is still incomplete grows the
    %% socket to 16 KB, once: the next large head reads as it is, and a
    %% large body still grows it to `Max`.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 65536}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    Head = post_head(5, <<>>),
    <<Part:20/binary, Rest/binary>> = Head,
    Pid ! {roadrunner_fake_data, fake, Part},
    ?assertEqual([{buffer, 16384}], expect_setopts(Tag)),
    Pid ! {roadrunner_fake_data, fake, Rest},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 5)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    Pid ! {roadrunner_fake_data, fake, Part},
    Pid ! {roadrunner_fake_data, fake, Rest},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 5)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual(none, take_setopts(Tag)),
    ok = post_roundtrip(Tag, Pid, 20000),
    ?assertEqual([{buffer, 65536}], expect_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

large_head_grows_a_small_listener_buffer_to_its_cap_test() ->
    %% With `Max` below 16 KB the head grows the socket to `Max`, and there
    %% is nothing left to grow for a body.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    <<Part:20/binary, Rest/binary>> = post_head(20, <<>>),
    Pid ! {roadrunner_fake_data, fake, Part},
    ?assertEqual([{buffer, 64}], expect_setopts(Tag)),
    Pid ! {roadrunner_fake_data, fake, Rest},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 20)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

split_small_head_keeps_the_socket_buffer_test() ->
    %% A head split before it filled the idle buffer is just a short read:
    %% the socket keeps its size.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {64, 65536}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    <<Part:10/binary, Rest/binary>> = post_head(5, <<>>),
    Pid ! {roadrunner_fake_data, fake, Part},
    Pid ! {roadrunner_fake_data, fake, Rest},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 5)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

expect_continue_body_grows_before_the_100_test() ->
    %% A client holding a large body back for `Expect: 100-continue`: the
    %% socket grows before the 100 asks for the body.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    Pid !
        {roadrunner_fake_data, fake,
            ~"POST / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 20\r\n\r\n"},
    First =
        receive
            {Tag, setopts, Opts} -> {setopts, Opts};
            {Tag, sent, Data} -> {sent, iolist_to_binary(Data)}
        after 2000 -> error(nothing_from_conn)
        end,
    ?assertEqual({setopts, [{buffer, 64}]}, First),
    ?assertMatch(<<"HTTP/1.1 100 Continue", _/binary>>, expect_sent(Tag)),
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 20)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

mostly_buffered_body_keeps_the_socket_buffer_test() ->
    %% Most of the body came in with the head: only what is still to come
    %% counts, and 5 bytes fit the idle buffer.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    Pid ! {roadrunner_fake_data, fake, post_head(20, binary:copy(~"a", 15))},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", 5)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

chunked_body_grows_the_socket_buffer_test() ->
    %% A chunked body's size is not known up front, so it grows the socket.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    Pid !
        {roadrunner_fake_data, fake,
            ~"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"},
    Pid ! {roadrunner_fake_data, fake, ~"3\r\nabc\r\n0\r\n\r\n"},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ?assertEqual([{buffer, 64}], expect_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

bad_framing_does_not_grow_the_socket_buffer_test() ->
    %% A body that will not be read (a malformed Content-Length) leaves
    %% the socket as it is.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag, size_opts(#{http1_active => 4, grow_recv_buffer => {8, 64}})
    ),
    [{active, 4}] = expect_setopts(Tag),
    Pid ! {roadrunner_fake_data, fake, ~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: x\r\n\r\n"},
    ?assertMatch(<<"HTTP/1.1 400 ", _/binary>>, expect_sent(Tag)),
    ok = await_normal_exit(Ref, Pid),
    ?assertEqual([], [Opts || Opts <- all_setopts(Tag), lists:keymember(buffer, 1, Opts)]).

manual_bodyless_request_keeps_the_socket_buffer_test() ->
    %% In manual body mode a request without a body still builds its body
    %% reader: no body to come, nothing to grow, and the conn serves it.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(
        Tag,
        size_opts(#{
            http1_active => 4, body_buffering => manual, grow_recv_buffer => {8, 64}
        })
    ),
    [{active, 4}] = expect_setopts(Tag),
    ok = request_roundtrip(Tag, Pid),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

no_grow_key_keeps_the_socket_buffer_test() ->
    %% A listener with nothing to grow (TLS, or `idle_recv_buffer` equal to
    %% `recv_buffer`) leaves the key out: a large body reads with the buffer
    %% the socket has.
    Tag = make_ref(),
    {Pid, Ref} = start_active_n(Tag, size_opts(#{http1_active => 4})),
    [{active, 4}] = expect_setopts(Tag),
    ok = post_roundtrip(Tag, Pid, 100000),
    ?assertEqual(none, take_setopts(Tag)),
    Pid ! {roadrunner_fake_closed, fake},
    ok = await_normal_exit(Ref, Pid).

%% Deliver a POST's head and then its `Len`-byte body as two socket
%% messages, and wait for its response.
post_roundtrip(Tag, Pid, Len) ->
    Pid ! {roadrunner_fake_data, fake, post_head(Len, <<>>)},
    Pid ! {roadrunner_fake_data, fake, binary:copy(~"a", Len)},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ok.

post_head(Len, Body) ->
    <<"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ", (integer_to_binary(Len))/binary, "\r\n\r\n",
        Body/binary>>.

size_opts(Extra) ->
    fake_opts(
        active_n,
        Extra#{
            dispatch =>
                {handler, roadrunner_body_size_handler, fun roadrunner_body_size_handler:handle/1,
                    undefined}
        }
    ).

start_active_n(Tag, Opts) ->
    {ok, Pid} = roadrunner_conn_loop:start({fake, spawn_log_sink(Tag)}, Opts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    {Pid, Ref}.

%% Deliver one bodyless request as a socket message and wait for its
%% response.
request_roundtrip(Tag, Pid) ->
    Pid ! {roadrunner_fake_data, fake, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, expect_sent(Tag)),
    ok.

%% A sink that reports every arm and send to the test, tagged `Tag`, and
%% registers itself for `stop_sink/1`.
spawn_log_sink(Tag) ->
    Self = self(),
    Sink = spawn(fun() -> log_sink(Self, Tag) end),
    Self ! {Tag, sink, Sink},
    Sink.

log_sink(Logger, Tag) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, _ConnPid, Opts} ->
            Logger ! {Tag, setopts, Opts},
            log_sink(Logger, Tag);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            log_sink(Logger, Tag);
        _Other ->
            log_sink(Logger, Tag)
    end.

%% Stop the sink, so the conn's next socket call fails.
stop_sink(Tag) ->
    Sink =
        receive
            {Tag, sink, S} -> S
        end,
    SinkRef = monitor(process, Sink),
    Sink ! stop,
    receive
        {'DOWN', SinkRef, process, Sink, _} -> ok
    end.

expect_setopts(Tag) ->
    receive
        {Tag, setopts, Opts} -> Opts
    after 2000 -> error(no_setopts)
    end.

%% Every arm already reported, oldest first.
all_setopts(Tag) ->
    case take_setopts(Tag) of
        none -> [];
        Opts -> [Opts | all_setopts(Tag)]
    end.

take_setopts(Tag) ->
    receive
        {Tag, setopts, Opts} -> Opts
    after 0 -> none
    end.

expect_sent(Tag) ->
    receive
        {Tag, sent, Data} -> iolist_to_binary(Data)
    after 2000 -> error(nothing_sent)
    end.

await_normal_exit(Ref, Pid) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error(no_exit)
    end.

fake_opts(ListenerName, Fields) ->
    roadrunner_test_proto_opts:set(Fields, fake_opts(ListenerName)).

fake_opts(ListenerName) ->
    roadrunner_test_proto_opts:new(#{
        dispatch =>
            {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1, undefined},
        middlewares => [],
        max_content_length => 10485760,
        %% WS session slice — read on the upgrade path (the listener
        %% always fills these in production).
        ws_max_frame_size => 10485760,
        ws_max_message_size => 10485760,
        ws_buffer => undefined,
        ws_hibernate_after => infinity,
        ws_compress => roadrunner_ws:compress_config(true),
        ws_idle_timeout => infinity,
        ws_active => undefined,
        request_timeout => 5000,
        keep_alive_timeout => 5000,
        max_keep_alive_requests => 100,
        max_clients => 10,
        max_concurrent_requests => infinity,
        client_counter => counters:new(1, [write_concurrency]),
        requests_counter => atomics:new(1, [{signed, false}]),
        rejected_counter => atomics:new(1, [{signed, false}]),
        min_bytes_per_second => 0,
        body_buffering => auto,
        proxy_protocol => false,
        listener_name => ListenerName,
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000
    }).

%% Plain sink — discards every message. Used when the test doesn't need
%% to drive bytes or capture sends; just absorbs the conn's
%% close/setopts/send chatter so it doesn't pollute the test runner.
spawn_sink() ->
    spawn(fun sink_loop/0).

sink_loop() ->
    receive
        stop -> ok;
        _ -> sink_loop()
    end.

%% Active-mode sink — when the conn arms `{active, once}`, this sink
%% delivers a single `{roadrunner_fake_data, _, Bytes}` event back to
%% the conn (simulating one inbound TCP packet). Subsequent setopts
%% calls are accepted but no further data is delivered. Also forwards
%% `roadrunner_fake_send` to `Logger` tagged with `Tag` so the test
%% can assert what the conn wrote.
%% WebSocket-flow sink: delivers the upgrade request bytes on the FIRST
%% active-once arm (from the conn), then reports every later arm to the
%% logger as `{Tag, ws_armed, ArmingPid}` — the first of those comes
%% from the freshly-started session, handing the test its pid so it can
%% inject frames as `{roadrunner_fake_data, _, Bytes}` messages. Sends
%% are logged like the other sinks.
spawn_ws_sink(Logger, Tag, UpgradeBytes) ->
    spawn(fun() -> ws_sink_loop(Logger, Tag, UpgradeBytes, false) end).

ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} when not Delivered ->
            ConnPid ! {roadrunner_fake_data, fake, UpgradeBytes},
            ws_sink_loop(Logger, Tag, UpgradeBytes, true);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} when not Delivered ->
            %% Passive-mode request read (the conn's default path).
            ConnPid ! {roadrunner_fake_recv_reply, {ok, UpgradeBytes}},
            ws_sink_loop(Logger, Tag, UpgradeBytes, true);
        {roadrunner_fake_setopts, ArmingPid, Opts} ->
            %% Only report active-once arms — the session's `ws.recv_buffer`
            %% setopts (when configured) would otherwise be mistaken for
            %% an arm.
            case lists:member({active, once}, Opts) of
                true -> Logger ! {Tag, ws_armed, ArmingPid};
                false -> ok
            end,
            ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered);
        {roadrunner_fake_shutdown, _Pid, write} ->
            %% The close path's linger shut the write side.
            Logger ! {Tag, shutdown},
            ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            %% The linger's read: the client has closed its side.
            ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
            ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered);
        _Other ->
            ws_sink_loop(Logger, Tag, UpgradeBytes, Delivered)
    end.

%% A masked client→server close frame (opcode 0x88, code 1000). RFC
%% 6455 §5.1 requires the mask bit on client frames; key 0 makes the
%% masked payload equal the payload.
masked_close_frame() ->
    <<16#88, (16#80 bor 2), 0, 0, 0, 0, 1000:16>>.

%% A masked client→server text frame, key 0 as above.
masked_text_frame(Payload) ->
    <<16#81, (16#80 bor byte_size(Payload)), 0, 0, 0, 0, Payload/binary>>.

spawn_active_sink_with_send_log(Logger, Tag, Bytes) ->
    spawn(fun() -> active_sink_loop(Logger, Tag, Bytes, false) end).

%% Same, but the peer goes away once `Bytes` have been served: the conn
%% closes instead of waiting out its keep-alive window. For tests that
%% assert on what one request wrote and then expect a clean exit.
spawn_active_sink_once(Logger, Tag, Bytes) ->
    spawn(fun() -> active_sink_once_loop(Logger, Tag, Bytes, false) end).

active_sink_once_loop(Logger, Tag, Bytes, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} when not Delivered ->
            ConnPid ! {roadrunner_fake_data, fake, Bytes},
            active_sink_once_loop(Logger, Tag, Bytes, true);
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            ConnPid ! {roadrunner_fake_closed, fake},
            active_sink_once_loop(Logger, Tag, Bytes, Delivered);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} when not Delivered ->
            ConnPid ! {roadrunner_fake_recv_reply, {ok, Bytes}},
            active_sink_once_loop(Logger, Tag, Bytes, true);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
            active_sink_once_loop(Logger, Tag, Bytes, Delivered);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            active_sink_once_loop(Logger, Tag, Bytes, Delivered);
        _Other ->
            active_sink_once_loop(Logger, Tag, Bytes, Delivered)
    end.

active_sink_loop(Logger, Tag, Bytes, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} when not Delivered ->
            %% Active-mode delivery: simulate one inbound packet.
            ConnPid ! {roadrunner_fake_data, fake, Bytes},
            active_sink_loop(Logger, Tag, Bytes, true);
        {roadrunner_fake_setopts, _ConnPid, _Opts} ->
            active_sink_loop(Logger, Tag, Bytes, Delivered);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} when not Delivered ->
            %% Passive-mode delivery (Phase A'): reply with bytes once,
            %% then subsequent recvs return `{error, closed}` so the
            %% conn exits cleanly after parsing the request.
            ConnPid ! {roadrunner_fake_recv_reply, {ok, Bytes}},
            active_sink_loop(Logger, Tag, Bytes, true);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
            active_sink_loop(Logger, Tag, Bytes, Delivered);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            active_sink_loop(Logger, Tag, Bytes, Delivered);
        _Other ->
            active_sink_loop(Logger, Tag, Bytes, Delivered)
    end.

%% Keep-alive reuse sink — serves `Req` for the first request, idles
%% `IdleMs` (so the conn loops back into the keep-alive read phase and
%% waits past the 1 s grace), then serves `Req` again for the second
%% request. Handles both the passive recv path and the active-mode
%% setopts path. Forwards sends to `Logger` so the test can count the
%% responses on the wire. No sends arrive during the idle (the first
%% response is already forwarded and the second request hasn't been
%% dispatched yet), so sleeping inline doesn't drop any.
spawn_keepalive_idle_sink(Logger, Tag, Req, IdleMs) ->
    spawn(fun() -> keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, 0) end).

keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, Delivered) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            keepalive_idle_deliver(Logger, Tag, Req, IdleMs, Delivered, ConnPid, passive);
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            keepalive_idle_deliver(Logger, Tag, Req, IdleMs, Delivered, ConnPid, active);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, Delivered);
        _Other ->
            keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, Delivered)
    end.

keepalive_idle_deliver(Logger, Tag, Req, IdleMs, Delivered, ConnPid, Mode) ->
    case Delivered of
        0 ->
            deliver_req(ConnPid, Req, Mode),
            keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, 1);
        1 ->
            %% Second request: idle past the grace, then deliver. Under
            %% the old phase-entry anchor this idle gap was miscounted as
            %% slow transmission and the request was dropped.
            timer:sleep(IdleMs),
            deliver_req(ConnPid, Req, Mode),
            keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, 2);
        _ ->
            %% No more requests — let any further passive recv close.
            deliver_close(ConnPid, Mode),
            keepalive_idle_sink_loop(Logger, Tag, Req, IdleMs, Delivered)
    end.

deliver_req(ConnPid, Req, passive) -> ConnPid ! {roadrunner_fake_recv_reply, {ok, Req}};
deliver_req(ConnPid, Req, active) -> ConnPid ! {roadrunner_fake_data, fake, Req}.

deliver_close(ConnPid, passive) -> ConnPid ! {roadrunner_fake_recv_reply, {error, closed}};
deliver_close(_ConnPid, active) -> ok.

%% Scripted sink — handles BOTH active-mode setopts (replies with
%% `{roadrunner_fake_data, _, Bytes}`) and passive-mode recv (replies
%% with `{roadrunner_fake_recv_reply, Result}`). Script is a list of:
%%   - `{active, Bytes}` — next setopts arm delivers Bytes
%%   - `{passive, Result}` — next recv replies with Result
%% Items are consumed in order. Forwards `roadrunner_fake_send` to
%% `Logger` tagged with `Tag`.
spawn_scripted_sink(Logger, Tag, Script) ->
    spawn(fun() -> scripted_sink_loop(Logger, Tag, Script) end).

scripted_sink_loop(Logger, Tag, Script) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            case take_active(Script) of
                {ok, Bytes, Rest} ->
                    ConnPid ! {roadrunner_fake_data, fake, Bytes},
                    scripted_sink_loop(Logger, Tag, Rest);
                empty ->
                    %% The conn waits for the first byte of a request in
                    %% active mode and reads the rest passively, so a
                    %% script describes socket events without knowing
                    %% which mode the conn is in when each one lands.
                    %% Deliver a `passive` entry as its active-mode
                    %% equivalent when the conn armed instead of recv'ing.
                    case take_passive(Script) of
                        {ok, Result, Rest} ->
                            ConnPid ! as_active_message(Result),
                            scripted_sink_loop(Logger, Tag, Rest);
                        empty ->
                            scripted_sink_loop(Logger, Tag, Script)
                    end
            end;
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            case take_passive(Script) of
                {ok, Result, Rest} ->
                    ConnPid ! {roadrunner_fake_recv_reply, Result},
                    scripted_sink_loop(Logger, Tag, Rest);
                empty ->
                    %% No script item — block (test will time out if it
                    %% reaches this state unexpectedly).
                    scripted_sink_loop(Logger, Tag, Script)
            end;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            scripted_sink_loop(Logger, Tag, Script);
        _Other ->
            scripted_sink_loop(Logger, Tag, Script)
    end.

take_active([{active, Bytes} | Rest]) -> {ok, Bytes, Rest};
take_active([_ | Rest]) -> take_active(Rest);
take_active([]) -> empty.

take_passive([{passive, Result} | Rest]) -> {ok, Result, Rest};
take_passive([_ | Rest]) -> take_passive(Rest);
take_passive([]) -> empty.

%% The active-mode message a `gen_tcp:recv` result corresponds to, so one
%% script drives either recv path.
as_active_message({ok, Bytes}) -> {roadrunner_fake_data, fake, Bytes};
as_active_message({error, closed}) -> {roadrunner_fake_closed, fake};
as_active_message({error, Reason}) -> {roadrunner_fake_error, fake, Reason}.

%% Two-chunk active sink — exercises the `{more, _}` parse branch.
%% First setopts arms → deliver Chunk1. Second setopts arms → deliver
%% Chunk2. Subsequent setopts (none expected) accepted but no data.
spawn_active_sink_two_chunks_with_log(Logger, Tag, Chunk1, Chunk2) ->
    spawn(fun() -> two_chunk_sink_loop(Logger, Tag, [Chunk1, Chunk2]) end).

two_chunk_sink_loop(Logger, Tag, Remaining) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            case Remaining of
                [Bytes | Rest] ->
                    ConnPid ! {roadrunner_fake_data, fake, Bytes},
                    two_chunk_sink_loop(Logger, Tag, Rest);
                [] ->
                    two_chunk_sink_loop(Logger, Tag, [])
            end;
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            %% Passive-mode delivery: reply one chunk per recv.
            case Remaining of
                [Bytes | Rest] ->
                    ConnPid ! {roadrunner_fake_recv_reply, {ok, Bytes}},
                    two_chunk_sink_loop(Logger, Tag, Rest);
                [] ->
                    ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
                    two_chunk_sink_loop(Logger, Tag, [])
            end;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            two_chunk_sink_loop(Logger, Tag, Remaining);
        _Other ->
            two_chunk_sink_loop(Logger, Tag, Remaining)
    end.

%% Silent sink — never delivers data. Used to exercise request_timeout
%% and drain-mid-recv. Forwards sends so the test can assert.
spawn_silent_sink_with_send_log(Logger, Tag) ->
    spawn(fun() -> silent_sink_loop(Logger, Tag) end).

silent_sink_loop(Logger, Tag) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_recv, _ConnPid, _Len, _Timeout} ->
            %% Passive-mode block: stay silent so request_timeout fires.
            %% The conn's deadline check will see the recv chunk timeout
            %% and exit on its own.
            silent_sink_loop(Logger, Tag);
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {Tag, sent, Data},
            silent_sink_loop(Logger, Tag);
        _Other ->
            silent_sink_loop(Logger, Tag)
    end.

drain_then_wait(Pid) ->
    Ref = monitor(process, Pid),
    Pid ! {roadrunner_drain, infinity},
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 2000 ->
        error(no_exit)
    end.

attach_telemetry(Tag, EventNames) ->
    %% Started here rather than assumed: run alone, this module used to fail
    %% six tests with `noproc` on `telemetry_handler_table` because only an
    %% earlier module in the run had started the telemetry app.
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    [
        telemetry:attach(
            {?MODULE, Tag, Event},
            Event,
            fun(EvName, _Measurements, Metadata, _) ->
                Self ! {Tag, EvName, Metadata}
            end,
            undefined
        )
     || Event <- EventNames
    ].

detach_telemetry(Tag) ->
    [
        telemetry:detach({?MODULE, Tag, Event})
     || Event <- [
            [roadrunner, listener, accept],
            [roadrunner, listener, conn_close],
            [roadrunner, request, start],
            [roadrunner, request, stop],
            [roadrunner, request, exception]
        ]
    ].

%% The send-log helper and telemetry helpers both forward `{Tag, _, _}`
%% messages to the test runner — `sent` is from
%% `roadrunner_fake_send`, telemetry events have a list-shaped name.
%% Skip `sent` so callers asserting on event order don't get
%% cross-stream interference.
next_event_name(Tag, Timeout) ->
    receive
        {Tag, sent, _Data} -> next_event_name(Tag, Timeout);
        {Tag, Name, _Metadata} -> Name
    after Timeout ->
        timeout
    end.

next_event(Tag, Timeout) ->
    receive
        {Tag, sent, _Data} -> next_event(Tag, Timeout);
        {Tag, Name, Metadata} -> {Name, Metadata}
    after Timeout ->
        timeout
    end.

collect_sends(Tag, Timeout) ->
    collect_sends_loop(Tag, [], Timeout).

collect_sends_loop(Tag, Acc, Timeout) ->
    receive
        {Tag, sent, Data} -> collect_sends_loop(Tag, [Data | Acc], Timeout)
    after Timeout -> lists:reverse(Acc)
    end.
