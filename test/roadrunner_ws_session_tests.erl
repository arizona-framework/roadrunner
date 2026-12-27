-module(roadrunner_ws_session_tests).

-include_lib("eunit/include/eunit.hrl").

%% `roadrunner_ws_session:start/6` must check the handler **before** the
%% 101 upgrade response is written. A module that cannot serve a session
%% (here an unknown one) must never see a 101 on the wire: a 500 goes out
%% instead, with `{rejected, 500}` telling the caller there is no session to run.
start_with_unloadable_handler_sends_500_and_no_101_test() ->
    Tag = make_ref(),
    Self = self(),
    Sink = spawn_send_log_sink(Self, Tag),
    Req = upgrade_req(),
    {rejected, 500} = roadrunner_ws_session:start(
        {fake, Sink},
        Req,
        this_module_does_not_exist_xyz_42,
        undefined,
        roadrunner_ws_session:handshake(Req, #{}, ws_proto_opts()),
        fun() -> {ok, <<>>} end
    ),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    ?assertEqual(nomatch, binary:match(Sent, ~"101")),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"500")).

start_with_bad_handshake_still_returns_400_test() ->
    %% Regression check: bad handshake path is unchanged — 400 on the
    %% wire, `{rejected, 400}` to the caller, no session spawned.
    Tag = make_ref(),
    Self = self(),
    Sink = spawn_send_log_sink(Self, Tag),
    Req = #{
        headers => [{~"host", ~"x"}],
        peer => undefined,
        listener_name => undefined,
        request_id => undefined
    },
    {rejected, 400} = roadrunner_ws_session:start(
        {fake, Sink},
        Req,
        roadrunner_ws_echo_handler,
        undefined,
        roadrunner_ws_session:handshake(Req, #{}, ws_proto_opts()),
        fun() -> {ok, <<>>} end
    ),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    ?assertNotEqual(nomatch, binary:match(Sent, ~"400")),
    ?assertEqual(nomatch, binary:match(Sent, ~"101")).

start_with_unsupported_version_sends_426_test() ->
    %% RFC 6455 §4.4: an unsupported `Sec-WebSocket-Version` aborts the
    %% handshake with an error status and a `Sec-WebSocket-Version`
    %% header naming the versions the server speaks; a 426 also MUST
    %% carry `Upgrade` (RFC 9110 §15.5.22).
    Tag = make_ref(),
    Self = self(),
    Sink = spawn_send_log_sink(Self, Tag),
    #{headers := Headers} = Req0 = upgrade_req(),
    Req = Req0#{
        headers := lists:keystore(
            ~"sec-websocket-version", 1, Headers, {~"sec-websocket-version", ~"8"}
        )
    },
    {rejected, 426} = roadrunner_ws_session:start(
        {fake, Sink},
        Req,
        roadrunner_ws_echo_handler,
        undefined,
        roadrunner_ws_session:handshake(Req, #{}, ws_proto_opts()),
        fun() -> {ok, <<>>} end
    ),
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    ?assertMatch(<<"HTTP/1.1 426 Upgrade Required\r\n", _/binary>>, Sent),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"\r\nsec-websocket-version: 13\r\n")),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"\r\nupgrade: websocket\r\n")),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"\r\nconnection: upgrade, close\r\n")),
    ?assertEqual(nomatch, binary:match(Sent, ~"101")).

ws_buffer_opt_applied_before_101_test() ->
    %% `ws.recv_buffer` set: the session must resize the socket's inet
    %% `buffer` while the conn still owns the socket — i.e. the setopts
    %% must land BEFORE the 101 goes out. The events sink logs setopts
    %% and sends into one ordered stream; a seeded close frame ends the
    %% session so `run/6` returns.
    Tag = make_ref(),
    Self = self(),
    Sink = spawn_events_sink(Self, Tag),
    {session, Ref, Pid} = start_upgrade(
        {fake, Sink},
        upgrade_req(),
        roadrunner_ws_echo_handler,
        undefined,
        #{},
        frame(close, <<1000:16>>),
        ws_proto_opts_with(#{ws_buffer => 4096})
    ),
    ok = await_down(Ref, Pid),
    Events = collect_events(Tag, 100),
    Sink ! stop,
    BufferIdx = find_event_index(
        fun
            ({setopts, Opts}) -> Opts =:= [{buffer, 4096}];
            (_) -> false
        end,
        Events
    ),
    SendIdx = find_event_index(
        fun
            ({send, Data}) -> binary:match(iolist_to_binary(Data), ~"101") =/= nomatch;
            (_) -> false
        end,
        Events
    ),
    ?assertNotEqual(not_found, BufferIdx),
    ?assertNotEqual(not_found, SendIdx),
    ?assert(BufferIdx < SendIdx).

ws_buffer_opt_unset_leaves_socket_buffer_alone_test() ->
    %% Default (`ws_buffer => undefined`): no `{buffer, _}` setopts may
    %% reach the socket — the session inherits the listener's buffer.
    Tag = make_ref(),
    Self = self(),
    Sink = spawn_events_sink(Self, Tag),
    {session, Ref, Pid} = start_upgrade(
        {fake, Sink},
        upgrade_req(),
        roadrunner_ws_echo_handler,
        undefined,
        #{},
        frame(close, <<1000:16>>),
        ws_proto_opts()
    ),
    ok = await_down(Ref, Pid),
    Events = collect_events(Tag, 100),
    Sink ! stop,
    BufferSetopts = [
        Opts
     || {setopts, Opts} <- Events, lists:keyfind(buffer, 1, Opts) =/= false
    ],
    ?assertEqual([], BufferSetopts).

adaptive_buffer_starts_at_its_base_test() ->
    %% Unset `ws.recv_buffer` (the listener turns it into
    %% `{adaptive, Base, Max}`): an active-once session drops the socket to
    %% `Base` once, before the 101, and sets nothing for a small message
    %% after.
    Events = adaptive_events(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 65536}}),
        [{recv, frame(text, ~"hi")}, {recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{buffer, 8192}]],
        [Opts || {setopts, Opts} <- Events, lists:keymember(buffer, 1, Opts)]
    ).

adaptive_buffer_grows_for_large_frames_and_shrinks_after_16_small_ones_test() ->
    %% A 20000-byte frame (20008 bytes on the wire) split across two reads:
    %% the re-arm after the first part grows the buffer to fit the frame,
    %% rounded up to 4 KB. Small messages mixed with large ones keep it
    %% (a large one restarts the count), and 16 small messages in a row
    %% bring it back to 8 KB, on the 16th.
    Big = binary:copy(~"x", 20000),
    <<Head:100/binary, Tail/binary>> = frame16(text, Big),
    Small = {recv, frame(text, ~"hi")},
    Arms = adaptive_arms(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 65536}}),
        [{recv, Head}, {recv, Tail}] ++
            lists:duplicate(15, Small) ++
            [{recv, frame16(text, Big)}] ++
            lists:duplicate(16, Small) ++
            [{recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{active, once}], [{active, once}, {buffer, 20480}]] ++
            lists:duplicate(1 + 15 + 1 + 15, [{active, once}]) ++
            [[{active, once}, {buffer, 8192}]],
        Arms
    ).

adaptive_buffer_shrinks_after_messages_without_a_reply_test() ->
    %% The echo handler answers a binary frame with `{ok, State}`: that
    %% path counts toward the shrink too.
    <<Head:10/binary, Tail/binary>> = frame16(binary, binary:copy(~"x", 20000)),
    Arms = adaptive_arms(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 65536}}),
        [{recv, Head}, {recv, Tail}] ++
            lists:duplicate(16, {recv, frame(binary, ~"b")}) ++
            [{recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{active, once}], [{active, once}, {buffer, 20480}]] ++
            lists:duplicate(1 + 15, [{active, once}]) ++
            [[{active, once}, {buffer, 8192}]],
        Arms
    ).

adaptive_buffer_keeps_its_base_for_a_split_small_frame_test() ->
    %% A small frame split across reads already fits the 8 KB base, so
    %% the re-arm between its parts leaves the buffer as it is.
    <<Head:3/binary, Tail/binary>> = frame(text, ~"hello"),
    Arms = adaptive_arms(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 65536}}),
        [{recv, Head}, {recv, Tail}, {recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual([[{active, once}], [{active, once}], [{active, once}]], Arms).

adaptive_buffer_stops_at_its_cap_test() ->
    %% A frame with a 64-bit length, larger than the cap (the listener's
    %% `recv_buffer`): the buffer grows to the cap and no further, and a
    %% second partial read of it does not ask again. A frame whose length
    %% is not buffered yet (one byte) leaves the buffer as it is.
    Frame = frame64(binary, binary:copy(~"x", 70000)),
    <<One:1/binary, Head:99/binary, Mid:30000/binary, Tail/binary>> = Frame,
    Arms = adaptive_arms(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 16384}}),
        [{recv, One}, {recv, Head}, {recv, Mid}, {recv, Tail}, {recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [
            [{active, once}],
            [{active, once}],
            [{active, once}, {buffer, 16384}],
            [{active, once}],
            [{active, once}]
        ],
        Arms
    ).

small_listener_buffer_is_kept_test() ->
    %% A listener `recv_buffer` no larger than the buffer the adaptive one
    %% starts at: no room to grow, so after setting its base before the 101
    %% the session never resizes.
    <<Head:100/binary, Tail/binary>> = frame16(text, binary:copy(~"x", 20000)),
    Events = adaptive_events(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 8192}}),
        [{recv, Head}, {recv, Tail}, {recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{buffer, 8192}]],
        [Opts || {setopts, Opts} <- Events, lists:keymember(buffer, 1, Opts)]
    ).

fixed_buffer_never_resizes_test() ->
    %% An explicit `ws.recv_buffer` is applied once, before the 101, and
    %% never changes after.
    <<Head:100/binary, Tail/binary>> = frame16(text, binary:copy(~"x", 20000)),
    Events = adaptive_events(
        ws_proto_opts_with(#{ws_buffer => 4096}),
        [{recv, Head}, {recv, Tail}, {recv, frame(text, ~"hi")}, {recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{buffer, 4096}]],
        [Opts || {setopts, Opts} <- Events, lists:keymember(buffer, 1, Opts)]
    ).

active_n_session_reads_with_the_listener_cap_test() ->
    %% Only an `{active, once}` session adapts: one reading with
    %% `{active, N}` re-arms once per N reads and cannot resize per
    %% message, so a plain socket is set to the cap (`recv_buffer`) once,
    %% before the 101, and never changed after.
    Events = adaptive_events(
        ws_proto_opts_with(#{ws_buffer => {adaptive, 8192, 65536}, ws_active => 4}),
        [{recv, frame(close, <<1000:16>>)}]
    ),
    ?assertEqual(
        [[{buffer, 65536}]],
        [Opts || {setopts, Opts} <- Events, lists:keymember(buffer, 1, Opts)]
    ).

coalesced_first_frame_seeded_in_buffer_is_processed_test() ->
    %% A client that pipelines its first frame in the same segment as
    %% the upgrade handshake: the conn read it past the request and
    %% seeds it as the `Buffered` arg. The session must process it with
    %% NO socket delivery — the sink's script is empty, so an echo can
    %% only come from the seeded frame.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            frame(text, ~"hello"),
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hello")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

coalesced_split_first_frame_completes_from_socket_test() ->
    %% A partial first frame in the seed buffer is held until the rest
    %% arrives from the socket, then dispatched once.
    Self = self(),
    Tag = make_ref(),
    Full = frame(text, ~"hello"),
    Half = byte_size(Full) div 2,
    <<First:Half/binary, Second/binary>> = Full,
    Sink = spawn_active_sink(Self, Tag, [{recv, Second}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            First,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hello")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

coalesced_split_after_header_completes_test() ->
    %% Full header buffered but the body split across reads. Exercises the
    %% `parse_frame_known {more}` re-arm in `process_parsed_frame/4` (the
    %% header is decoded once by the peek; the body just isn't all here yet).
    Self = self(),
    Tag = make_ref(),
    Full = frame(text, ~"hello"),
    %% 6-byte header+mask for the 5-byte payload; split mid-body at byte 8.
    <<First:8/binary, Second/binary>> = Full,
    Sink = spawn_active_sink(Self, Tag, [{recv, Second}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            First,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hello")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

%% =============================================================================
%% Active-mode frame_loop — hibernate, transport error, and stray-info
%% paths. Drives the gen_statem directly (skipping the run/5 launcher)
%% with a script-driven fake sink that delivers `roadrunner_fake_data`
%% messages on `setopts({active, once})`.
%% =============================================================================

frame_loop_hibernates_when_handler_returns_hibernate_opt_test() ->
    %% Send a text frame; handler returns {reply, _, _, [hibernate]}.
    %% After processing the frame, the gen_statem must hibernate —
    %% verified via `process_info(Pid, status) =:= waiting` and
    %% `total_heap_size` shrunk to the OTP hibernation minimum
    %% (~233 words; we cap at 256 to absorb future drift).
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [
        {recv, frame(text, ~"hello")}
    ]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_hibernate_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    %% Wait for the echo reply to come back (= handler ran).
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hello")),
    %% Process must be hibernated.
    ?assert(is_hibernating(Pid, 200)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

ws_hibernate_after_parks_idle_session_and_wakes_on_frame_test() ->
    %% `ws.hibernate_after` set: a session with no traffic for the idle
    %% window hibernates on its own — no handler opt-in (the echo
    %% handler returns plain 3-tuples). A frame delivered after the
    %% park wakes the continuation straight into recv_loop, gets
    %% echoed, and the session parks again once idle. The default
    %% (`infinity`) is pinned by every other test in this file — none
    %% hibernate without the handler opt.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts_with(#{ws_hibernate_after => 30})
        },
        []
    ),
    Pid ! socket_ready,
    %% Idle past the window — parked without any handler cooperation.
    ?assert(is_hibernating(Pid, 1000)),
    Pid ! {roadrunner_fake_data, fake, frame(text, ~"hi")},
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"hi")),
    %% ...and it parks again after the next idle window.
    ?assert(is_hibernating(Pid, 1000)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_hibernates_on_ok_opt_variant_test() ->
    %% Binary frame → {ok, _, [hibernate]} → no reply but hibernate.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [
        {recv, frame(binary, ~"data")}
    ]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_hibernate_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    ?assert(is_hibernating(Pid, 500)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_no_hibernate_for_3_tuple_returns_test() ->
    %% The echo handler returns a 3-tuple `{reply, _, _}` (no hibernate
    %% opt), so the session keeps running normally and processes the next
    %% frame without a wake. Drive two frames and confirm both echo back:
    %% the second echo proves the session stayed in its loop after the
    %% first 3-tuple return. (The hibernate-opt path is covered by the
    %% hibernate test above; asserting "did not hibernate" directly is
    %% unreliable here, since fullsweep_after=0 shrinks a parked process's
    %% heap the same as a hibernated one.)
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [
        {recv, frame(text, ~"one")},
        {recv, frame(text, ~"two")}
    ]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 500)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"one")),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"two")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_stops_on_transport_error_event_test() ->
    %% A `{roadrunner_fake_error, _, _}` info event ends the session
    %% cleanly with `normal` exit (parity with `{tcp_error, _, _}`).
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [{error, econnreset}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_normal_exit)
    end,
    Sink ! stop.

frame_loop_closed_after_partial_frame_stops_cleanly_test() ->
    %% A `roadrunner_fake_closed` arriving after a partial frame
    %% (parser sees `{more, _}`, re-arms setopts, then close fires)
    %% must terminate the session cleanly. Locks in the active-mode
    %% partial-then-close path.
    Self = self(),
    Tag = make_ref(),
    %% First chunk: 2 bytes of a frame header (parser returns {more, _}).
    %% Then close.
    Sink = spawn_active_sink(Self, Tag, [
        {recv, <<16#81, 16#80>>},
        {error, closed}
    ]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_normal_exit)
    end,
    Sink ! stop.

frame_loop_setopts_error_stops_cleanly_test() ->
    %% If the kernel reports the socket as closed when re-arming
    %% (peer RST between events), `setopts/2` returns `{error, _}`.
    %% Pre-fix this badmatched and crashed; post-fix the session
    %% stops cleanly via `arm_or_stop/3` so terminate/3 still runs.
    %%
    %% Drive: spawn the gen_statem with a sink, kill the sink BEFORE
    %% sending socket_ready so frame_loop's state_enter `setopts`
    %% sees a dead-process socket and returns `{error, einval}`.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    %% Kill the sink so the next `setopts` on `{fake, Sink}` returns
    %% an error.
    exit(Sink, kill),
    %% Wait for the sink to actually be dead.
    erlang:demonitor(monitor(process, Sink), [flush]),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_normal_exit)
    end.

frame_loop_processes_multiple_frames_in_one_chunk_test() ->
    %% Real `inet:setopts({active, once})` can deliver several
    %% complete frames in a single `{tcp, _, Bytes}` event when the
    %% kernel buffered them before we re-armed. `process_buffer/2`
    %% must drain ALL complete frames in one callback pass and
    %% reply to each, not just the first one. Verifies the inline
    %% recursive shape of process_buffer is correct under
    %% multi-frame buffering.
    Self = self(),
    Tag = make_ref(),
    %% One script item delivering two complete text frames
    %% concatenated. The echo handler replies to each.
    TwoFrames = <<(frame(text, ~"first"))/binary, (frame(text, ~"second"))/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, TwoFrames}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Both frames echoed back — assert both payloads appear.
    ?assertNotEqual(nomatch, binary:match(Sent, ~"first")),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"second")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_ok_mid_chunk_keeps_draining_test() ->
    %% The echo handler answers a binary frame with `{ok, State}`; the
    %% text frame after it in the same chunk must still be handled, and
    %% only its echo goes out.
    Self = self(),
    Tag = make_ref(),
    Chunk = <<(frame(binary, ~"quiet"))/binary, (frame(text, ~"loud"))/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Chunk}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    ?assertEqual(<<16#81, 4, "loud">>, iolist_to_binary(collect_sends(Tag, 200))),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_echoes_16bit_length_frame_test() ->
    %% A 200-byte text frame carries the 16-bit extended length.
    Self = self(),
    Tag = make_ref(),
    Payload = binary:copy(~"x", 200),
    Sink = spawn_active_sink(Self, Tag, [{recv, frame16(text, Payload)}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    ?assertEqual(
        <<16#81, 126, 200:16, Payload/binary>>, iolist_to_binary(collect_sends(Tag, 200))
    ),
    Sink ! stop,
    ok = stop_ws_session(Pid).

frame_loop_drops_unexpected_info_event_test() ->
    %% A stray info message that doesn't match any of the transport
    %% tags gets dropped and the session re-arms the socket; verified
    %% by the session still being alive afterwards.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    %% Let frame_loop arm the socket, then deliver a stray info.
    timer:sleep(20),
    Pid ! {stray, make_ref()},
    timer:sleep(20),
    ?assert(is_process_alive(Pid)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

%% =============================================================================
%% Optional callbacks: init/1 and handle_info/2 (arizona-compat)
%% =============================================================================

init_callback_runs_once_at_session_start_test() ->
    %% Handler exports `init/1`. It must run BEFORE the first frame
    %% arrives; verified by an `event init` arriving at the sink before
    %% any data is sent.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => ok},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    receive
        {event, init} -> ok
    after 200 -> ?assert(false)
    end,
    ?assert(is_process_alive(Pid)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

init_callback_can_push_priming_frames_test() ->
    %% Handler returns `{reply, Frames, _}` from init — frames must
    %% reach the wire before the session reads any inbound bytes.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {reply, [{text, ~"snapshot"}]}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"snapshot")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

init_callback_can_request_hibernate_test() ->
    %% Handler returns `{ok, _, [hibernate]}` from init — session must
    %% hibernate immediately after the transition to frame_loop.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => ok_hibernate},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    receive
        {event, init} -> ok
    after 200 -> ?assert(false)
    end,
    ?assert(is_hibernating(Pid, 200)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

init_callback_close_terminates_session_test() ->
    %% Handler refuses the upgrade by returning `{close, _}` from init —
    %% session must send a close frame and stop normally.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => close},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    %% A close frame is opcode 0x88 — first byte of the encoded frame.
    ?assertEqual(16#88, binary:first(Sent)),
    Sink ! stop.

handle_info_callback_forwards_stray_message_test() ->
    %% Handler exports `handle_info/2` and replies — a stray info
    %% message must reach the handler and produce wire output.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_info => {reply, [{text, ~"forwarded"}]}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! {pubsub, broadcast, payload},
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"forwarded")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

handle_info_callback_can_request_hibernate_test() ->
    %% Handler returns `{ok, _, [hibernate]}` from handle_info — session
    %% hibernates after handling the stray message.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_info => ok_hibernate},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! some_async_message,
    receive
        {event, info} -> ok
    after 200 -> ?assert(false)
    end,
    ?assert(is_hibernating(Pid, 200)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

handle_info_callback_close_terminates_session_test() ->
    %% Handler returns `{close, _}` from handle_info — session sends a
    %% close frame and stops normally.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_info => close},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! shut_me_down,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    %% The handler emits exactly one frame — the close. Opcode 0x88.
    ?assertMatch(<<16#88, _/binary>>, Sent),
    Sink ! stop.

%% =============================================================================
%% Drain dispatch (handle_drain/2).
%% =============================================================================

handle_drain_callback_dispatches_when_exported_test() ->
    %% Handler exports handle_drain/2 — drain message must reach it and
    %% produce wire output via the returned reply frames.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_drain => {reply, [{text, ~"draining"}]}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    receive
        {event, drain} -> ok
    after 200 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"draining")),
    Sink ! stop,
    ok = stop_ws_session(Pid).

handle_drain_callback_close_terminates_session_test() ->
    %% Handler returns `{close, 1000, _, _}` from handle_drain — session
    %% sends a close frame and exits normal. Cleanest production path:
    %% client reconnects to the new server version.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_drain => {close, 1000, ~"draining"}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    ?assertMatch(<<16#88, _/binary>>, Sent),
    Sink ! stop.

handle_drain_drops_when_handler_does_not_export_test() ->
    %% Echo handler exports only handle_frame; no handle_drain. Session
    %% must drop the drain message silently — handler never sees it
    %% (not even as a stray info, because drain has dedicated dispatch).
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    timer:sleep(20),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    timer:sleep(50),
    ?assertEqual(<<>>, iolist_to_binary(collect_sends(Tag, 50))),
    ?assert(is_process_alive(Pid)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

start_hands_back_a_session_the_caller_runs_test() ->
    %% `start/6`'s contract: the 101 is on the wire and the caller holds
    %% the session to run in its own process (`start_upgrade/7` plays the
    %% conn). A drain sent to that process dispatches handle_drain/2,
    %% whose `{close, _, _, _}` return ends the session through the
    %% caller's finish.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => ok, on_drain => {close, 1000, ~"draining"}},
    {session, Ref, Pid} = start_upgrade(
        {fake, Sink},
        upgrade_req(),
        roadrunner_ws_lifecycle_handler,
        State,
        #{},
        <<>>,
        ws_proto_opts()
    ),
    %% The lifecycle handler notifies init — the session start →
    %% frame_loop transition is done, so the drain hits the steady-state
    %% dispatch and not the postpone path (covered separately below).
    receive
        {event, init} -> ok
    after 500 -> ?assert(false)
    end,
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    receive
        {event, drain} -> ok
    after 500 -> ?assert(false)
    end,
    ok = await_down(Ref, Pid),
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    ?assertNotEqual(nomatch, binary:match(Sent, ~"101")),
    %% Close frame opcode 0x88.
    ?assertNotEqual(nomatch, binary:match(Sent, <<16#88>>)),
    Sink ! stop.

drain_queued_before_the_session_starts_is_handled_test() ->
    %% A drain that reaches the process before the session runs (the conn
    %% is in the drain registry from its start) stays queued and is
    %% dispatched once the frame loop receives.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_drain => {close, 1000, ~"draining"}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    %% Drain BEFORE socket_ready — must be postponed and replayed in
    %% frame_loop.
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    Pid ! socket_ready,
    receive
        {event, drain} -> ok
    after 500 -> ?assert(false)
    end,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sink ! stop.

%% =============================================================================
%% Handler-driven close with status code + reason (RFC 6455 §5.5.1).
%% =============================================================================

close_with_code_emits_status_and_reason_test() ->
    %% Handler returns `{close, 1000, ~"bye", State}` from init —
    %% session must send a close frame whose payload is
    %% <<1000:16, "bye">>.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 1000, ~"bye"}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    %% Frame: 0x88 (FIN+close), 5 (payload length), <<1000:16, "bye">>.
    ?assertEqual(<<16#88, 5, 1000:16, "bye">>, Sent),
    Sink ! stop.

close_with_code_accepts_iodata_reason_test() ->
    %% Reason is iodata per the type spec — pass an iolist that
    %% iolist_to_binary flattens to <<"hello world">>.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 1001, [~"hello", ~" ", ~"world"]}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    ?assertEqual(<<16#88, 13, 1001:16, "hello world">>, Sent),
    Sink ! stop.

close_with_empty_reason_emits_only_code_test() ->
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 1000, ~""}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    ?assertEqual(<<16#88, 2, 1000:16>>, Sent),
    Sink ! stop.

close_with_invalid_code_ends_session_without_sending_it_test() ->
    %% Code 5000 isn't in any RFC 6455 §7.4 / §7.4.1 valid range —
    %% the session refuses to emit the malformed close; the raise is
    %% caught and the session ends cleanly.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 5000, ~"reason"}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    %% The session ends through its finish, and the malformed close is
    %% never written.
    ?assertEqual(nomatch, binary:match(iolist_to_binary(collect_sends(Tag, 50)), <<16#88>>)),
    Sink ! stop.

close_with_invalid_utf8_reason_ends_session_without_sending_it_test() ->
    %% A bare 0xFF byte isn't valid UTF-8 — session refuses to emit
    %% the malformed close and crashes.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 1000, <<16#FF>>}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    %% The session ends through its finish, and the malformed close is
    %% never written.
    ?assertEqual(nomatch, binary:match(iolist_to_binary(collect_sends(Tag, 50)), <<16#88>>)),
    Sink ! stop.

handler_close_with_overlong_reason_ends_session_without_sending_it_test() ->
    %% A reason over 123 bytes would make a close frame over the 125-byte
    %% control-frame limit: refused like any other malformed close.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, []),
    State = #{sink => Self, on_init => {close, 1000, binary:copy(~"a", 124)}},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_lifecycle_handler,
            State,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> ?assert(false)
    end,
    %% The session ends through its finish, and the malformed close is
    %% never written.
    ?assertEqual(nomatch, binary:match(iolist_to_binary(collect_sends(Tag, 50)), <<16#88>>)),
    Sink ! stop.

%% =============================================================================
%% permessage-deflate (RFC 7692) — end-to-end through the session.
%% =============================================================================

pmd_uses_the_negotiated_window_and_memory_level_test() ->
    %% A session negotiated with a 12-bit server window and memLevel 4
    %% deflates its replies with them; a client inflating with its usual
    %% 15-bit window reads them, as RFC 7692 allows any smaller window.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [{recv, pmd_frame(text, pmd_compress(~"hello"))}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 12,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 4
            },
            ~"permessage-deflate; server_max_window_bits=12"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    <<16#c1, Len, Body/binary>> = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertEqual(Len, byte_size(Body)),
    ?assertEqual(~"hello", pmd_decompress(Body)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_inflates_compressed_inbound_text_message_test() ->
    %% Client sends a single-fragment compressed text "hello"; server
    %% inflates it and dispatches to the echo handler. Echo replies
    %% with another compressed frame.
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(~"hello"),
    %% RSV1=1, FIN=1, masked, opcode text.
    InboundFrame = pmd_frame(text, Compressed),
    Sink = spawn_active_sink(Self, Tag, [{recv, InboundFrame}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% The wire response is also compressed (RSV1=1) — first byte
    %% has FIN(1) RSV1(1) opcode(0001) = 0xC1.
    ?assertMatch(<<16#c1, _/binary>>, Sent),
    %% Body bytes: strip the 2-byte header, append PMD trailer, inflate.
    <<16#c1, Len, Body/binary>> = Sent,
    ?assertEqual(Len, byte_size(Body)),
    Decompressed = pmd_decompress(Body),
    ?assertEqual(~"hello", Decompressed),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_large_compressed_frame_inflates_test() ->
    %% A single compressed frame over 64 KB (64-bit length) takes the
    %% general path and is inflated as a one-fragment message. Base64 of
    %% random bytes is valid text that still compresses to over 64 KB.
    Self = self(),
    Tag = make_ref(),
    Payload = base64:encode(crypto:strong_rand_bytes(90000)),
    Compressed = pmd_compress(Payload),
    Mask = <<5, 6, 7, 8>>,
    Frame =
        <<16#C1, (16#80 bor 127), (byte_size(Compressed)):64, Mask/binary,
            (mask(Compressed, Mask))/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Frame}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    <<16#c1, 127, Len:64, Body/binary>> = iolist_to_binary(collect_sends(Tag, 200)),
    ?assertEqual(Len, byte_size(Body)),
    ?assertEqual(Payload, pmd_decompress(Body)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_concatenates_compressed_fragments_before_inflate_test() ->
    %% Compressed message split across two fragments — first has
    %% RSV1=1 FIN=0, continuation has RSV1=0 FIN=1. Server must
    %% concatenate both fragment payloads, append the per-message
    %% trailer, then inflate.
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(~"hello world"),
    %% Split the compressed bytes roughly in half.
    Mid = byte_size(Compressed) div 2,
    <<First:Mid/binary, Second/binary>> = Compressed,
    Frame1 = pmd_frame_fragment(text, First, false, true),
    Frame2 = pmd_frame_fragment(continuation, Second, true, false),
    TwoFrames = <<Frame1/binary, Frame2/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, TwoFrames}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    <<16#c1, Len, Body/binary>> = Sent,
    ?assertEqual(Len, byte_size(Body)),
    Decompressed = pmd_decompress(Body),
    ?assertEqual(~"hello world", Decompressed),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_uncompressed_frame_passes_through_when_pmd_negotiated_test() ->
    %% Even with PMD negotiated, a frame with RSV1=0 is uncompressed.
    %% Should reach the handler with payload as-sent.
    Self = self(),
    Tag = make_ref(),
    InboundFrame = frame(text, ~"plain"),
    Sink = spawn_active_sink(Self, Tag, [{recv, InboundFrame}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Server's reply is still compressed (PMD active for outbound) —
    %% RSV1=1 → 0xC1. Inflate to verify echo content.
    <<16#c1, Len, Body/binary>> = Sent,
    ?assertEqual(Len, byte_size(Body)),
    ?assertEqual(~"plain", pmd_decompress(Body)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_three_way_fragmented_compressed_message_test() ->
    %% 3 fragments: first (RSV1=1, FIN=0) + middle continuation (FIN=0)
    %% + last continuation (FIN=1). Exercises the per-fragment Acc
    %% accumulation branch (Acc is non-undefined when middle arrives).
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(~"hello world!"),
    %% Split into 3 roughly-equal pieces.
    Sz = byte_size(Compressed),
    A = Sz div 3,
    B = (2 * Sz) div 3,
    <<P1:A/binary, P2:(B - A)/binary, P3/binary>> = Compressed,
    Frame1 = pmd_frame_fragment(text, P1, false, true),
    Frame2 = pmd_frame_fragment(continuation, P2, false, false),
    Frame3 = pmd_frame_fragment(continuation, P3, true, false),
    Three = <<Frame1/binary, Frame2/binary, Frame3/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Three}]),
    Negotiated = pmd_negotiated(),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    <<16#c1, Len, Body/binary>> = Sent,
    ?assertEqual(Len, byte_size(Body)),
    ?assertEqual(~"hello world!", pmd_decompress(Body)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_rsv1_on_ping_closes_1002_test() ->
    %% RFC 7692 §6.1: RSV1 on a control frame fails the connection, even
    %% with permessage-deflate negotiated.
    Self = self(),
    Tag = make_ref(),
    Mask = <<5, 6, 7, 8>>,
    Ping = <<16#C9, (16#80 bor 2), Mask/binary, (mask(~"hi", Mask))/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Ping}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    ?assertEqual(<<16#88, 2, 1002:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

pmd_corrupt_compressed_payload_stops_session_test() ->
    %% Garbage bytes in a frame with RSV1=1 — inflate fails. Session
    %% must terminate cleanly (no crash, no half-sent reply).
    Self = self(),
    Tag = make_ref(),
    Garbage = <<255, 254, 253, 252, 251>>,
    Frame = pmd_frame(text, Garbage),
    Sink = spawn_active_sink(Self, Tag, [{recv, Frame}]),
    Negotiated = pmd_negotiated(),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 2000 -> error(no_normal_exit_on_corrupt_payload)
    end,
    Sink ! stop.

pmd_no_context_takeover_resets_inflate_after_each_message_test() ->
    %% With client_no_context_takeover negotiated, the server's
    %% inflate context resets after every message. Two compressed
    %% messages each compressed with a fresh deflate context — both
    %% must round-trip correctly even though the server's inflate
    %% state was reset between them.
    Self = self(),
    Tag = make_ref(),
    First = pmd_compress(~"hello"),
    Second = pmd_compress(~"world"),
    Two = <<(pmd_frame(text, First))/binary, (pmd_frame(text, Second))/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Two}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => true,
                client_no_context_takeover => true,
                mem_level => 8
            },
            ~"permessage-deflate; server_no_context_takeover; client_no_context_takeover"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Decompose into two RSV1=1 frames and verify each.
    <<16#c1, L1, B1:L1/binary, 16#c1, L2, B2:L2/binary>> = Sent,
    ?assertEqual(~"hello", pmd_decompress_fresh(B1)),
    ?assertEqual(~"world", pmd_decompress_fresh(B2)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

fragmented_text_message_dispatches_complete_payload_test() ->
    %% Two-fragment uncompressed text message: handler must see ONE
    %% reassembled `text` frame with the concatenated payload, NOT two
    %% individual fragments.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, ~"part1", false),
    F2 = uncompressed_fragment(continuation, ~"part2", true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Single text frame echoed back: opcode 0x81, length 10, "part1part2".
    ?assertEqual(<<16#81, 10, "part1part2">>, Sent),
    Sink ! stop,
    ok = stop_ws_session(Pid).

continuation_outside_message_closes_with_protocol_error_test() ->
    %% Per RFC 6455 §5.4 a continuation frame without a preceding
    %% non-FIN text/binary frame is a protocol violation — close 1002.
    Self = self(),
    Tag = make_ref(),
    Stray = uncompressed_fragment(continuation, ~"orphan", true),
    Sink = spawn_active_sink(Self, Tag, [{recv, Stray}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Close frame with status 1002 (protocol error).
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent),
    Sink ! stop.

unmasked_client_frame_closes_with_protocol_error_test() ->
    %% RFC 6455 §5.1: a client frame without the MASK bit is a protocol
    %% error. The session must send a 1002 Close, not drop TCP silently.
    Self = self(),
    Tag = make_ref(),
    Unmasked = <<16#81, 5, "hello">>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Unmasked}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1002:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

high_bit_64bit_length_closes_with_protocol_error_test() ->
    %% RFC 6455 §5.2: a 64-bit extended length with the most significant
    %% bit set is a protocol error (1002), not an oversize (1009).
    Self = self(),
    Tag = make_ref(),
    BadLen = <<16#82, 16#FF, (1 bsl 63):64, 1, 2, 3, 4>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, BadLen}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1002:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

oversized_single_frame_closes_with_1009_test() ->
    %% A single frame whose declared payload exceeds `ws_max_frame_size`
    %% is rejected with RFC 6455 §7.4 code 1009. Cap set to 10 bytes;
    %% the frame declares a 50-byte payload.
    Self = self(),
    Tag = make_ref(),
    Big = frame(binary, binary:copy(<<$x>>, 50)),
    Sink = spawn_active_sink(Self, Tag, [{recv, Big}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts(10, 16777216)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

continuation_flood_over_message_cap_closes_with_1009_test() ->
    %% A fragmented message that never sets fin=1 must not grow without
    %% bound. Each 100-byte fragment is under `ws_max_frame_size` but
    %% the running total crosses `ws_max_message_size` (150) on the
    %% second fragment, closing with code 1009.
    Self = self(),
    Tag = make_ref(),
    Chunk = binary:copy(<<$a>>, 100),
    Start = uncompressed_fragment(text, Chunk, false),
    Cont = uncompressed_fragment(continuation, Chunk, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<Start/binary, Cont/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts(16777216, 150)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

final_fragment_over_message_cap_closes_with_1009_test() ->
    %% The cap also fires when the FINAL (fin=1) fragment is what pushes
    %% the reassembled message over `ws_max_message_size` — close 1009.
    Self = self(),
    Tag = make_ref(),
    Chunk = binary:copy(<<$a>>, 100),
    Start = uncompressed_fragment(text, Chunk, false),
    Final = uncompressed_fragment(continuation, Chunk, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<Start/binary, Final/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts(16777216, 150)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

empty_continuation_flood_over_message_cap_closes_with_1009_test() ->
    %% Empty continuation frames (payload <<>>, fin=0) carry no payload
    %% bytes but still grow the reassembly buffer. Each fragment is
    %% charged at least ?WS_FRAGMENT_OVERHEAD (64) toward the cap, so a
    %% flood of empties is bounded: with cap 200, the 2-byte start
    %% charges 64, then each empty charges 64 — the 3rd empty crosses
    %% 200 and closes 1009.
    Self = self(),
    Tag = make_ref(),
    Start = uncompressed_fragment(text, ~"ab", false),
    Empty = uncompressed_fragment(continuation, <<>>, false),
    Flood = <<Start/binary, Empty/binary, Empty/binary, Empty/binary, Empty/binary>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Flood}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts(16777216, 200)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

size_cap_rejection_emits_frame_rejected_telemetry_test() ->
    %% A cap rejection emits [roadrunner, ws, frame_rejected] with the
    %% reason and offending size before the 1009 close. Here a 50-byte
    %% frame trips a 10-byte frame cap.
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = make_ref(),
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, ws, frame_rejected],
        fun(Event, M, Md, _) -> Self ! {tev, Event, M, Md} end,
        undefined
    ),
    try
        Tag = make_ref(),
        Big = frame(binary, binary:copy(<<$x>>, 50)),
        Sink = spawn_active_sink(Self, Tag, [{recv, Big}]),
        {ok, Pid} = start_ws_session(
            roadrunner_ws_session,
            {
                {fake, Sink},
                roadrunner_ws_echo_handler,
                undefined,
                ws_ctx(),
                none,
                <<>>,
                ws_proto_opts(10, 16777216)
            },
            []
        ),
        Ref = monitor(process, Pid),
        Pid ! socket_ready,
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(no_close)
        end,
        receive
            {tev, [roadrunner, ws, frame_rejected], M, Md} ->
                ?assertEqual(max_frame_size, maps:get(reason, Md)),
                ?assertEqual(50, maps:get(size, M))
        after 500 -> error(no_frame_rejected_event)
        end,
        Sink ! stop
    after
        telemetry:detach(HandlerId)
    end.

text_frame_ending_mid_character_emits_frame_in_then_1007_test() ->
    %% A whole text frame whose payload ends in a cut-off character takes
    %% the general path: the frame is counted in (`ws_frame_in`, 4
    %% bytes) and the session then closes with 1007.
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = make_ref(),
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, ws, frame_in],
        fun(Event, M, Md, _) -> Self ! {tev, Event, M, Md} end,
        undefined
    ),
    try
        Tag = make_ref(),
        Sink = spawn_active_sink(Self, Tag, [{recv, frame(text, <<"ab", 16#E2, 16#82>>)}]),
        {ok, Pid} = start_ws_session(
            roadrunner_ws_session,
            {
                {fake, Sink},
                roadrunner_ws_echo_handler,
                undefined,
                ws_ctx(),
                none,
                <<>>,
                ws_proto_opts()
            },
            []
        ),
        Ref = monitor(process, Pid),
        Pid ! socket_ready,
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(no_close)
        end,
        receive
            {tev, [roadrunner, ws, frame_in], M, Md} ->
                ?assertEqual(text, maps:get(opcode, Md)),
                ?assertEqual(4, maps:get(payload_size, M))
        after 500 -> error(no_frame_in_event)
        end,
        ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 50))),
        Sink ! stop
    after
        telemetry:detach(HandlerId)
    end.

permessage_deflate_inflate_bomb_closes_with_1009_test() ->
    %% A small compressed frame whose inflated payload exceeds
    %% `ws_max_message_size` must be rejected during inflate (RFC 6455
    %% §7.4 code 1009), not expanded in full. 5000 bytes deflate to a
    %% tiny frame and inflate in a single zlib chunk; the cap is 1000.
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(binary:copy(<<$a>>, 5000)),
    InboundFrame = pmd_frame(binary, Compressed),
    Sink = spawn_active_sink(Self, Tag, [{recv, InboundFrame}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ws_proto_opts(16777216, 1000)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

permessage_deflate_chunked_inflate_bomb_closes_with_1009_test() ->
    %% zlib inflates in 16 KiB chunks. A payload that decompresses to
    %% 50000 bytes crosses the 1000-byte cap on the FIRST chunk, so the
    %% bounded loop bails mid-stream (1009) without producing the rest.
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(binary:copy(<<$a>>, 50000)),
    InboundFrame = pmd_frame(binary, Compressed),
    Sink = spawn_active_sink(Self, Tag, [{recv, InboundFrame}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ws_proto_opts(16777216, 1000)
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1009:16>>, Sent),
    Sink ! stop.

permessage_deflate_large_message_under_cap_inflates_test() ->
    %% A 50000-byte message inflates across several 16 KiB zlib chunks
    %% but stays under the default cap — the bounded loop must reassemble
    %% all chunks and dispatch the complete payload, not reject it. The
    %% echo handler replies with a compressed text frame (0xC1), proving
    %% the message was accepted rather than closed (0x88).
    Self = self(),
    Tag = make_ref(),
    Compressed = pmd_compress(binary:copy(<<$a>>, 50000)),
    InboundFrame = pmd_frame(text, Compressed),
    Sink = spawn_active_sink(Self, Tag, [{recv, InboundFrame}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 300)),
    ?assertMatch(<<16#c1, _/binary>>, Sent),
    Sink ! stop,
    ok = stop_ws_session(Pid).

new_data_frame_mid_message_closes_with_protocol_error_test() ->
    %% A non-FIN text frame in progress, then ANOTHER text frame
    %% (instead of a continuation) — protocol error.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, ~"start", false),
    F2 = uncompressed_fragment(text, ~"second", true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent),
    Sink ! stop.

invalid_utf8_in_text_message_closes_1007_test() ->
    %% Text message with invalid UTF-8 byte: close with 1007.
    Self = self(),
    Tag = make_ref(),
    %% 0xC0 is invalid as a UTF-8 start byte (overlong-encoding form).
    F = uncompressed_fragment(text, <<"hello", 16#C0, 16#C0>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, F}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1007:16>>, Sent),
    Sink ! stop.

out_of_range_utf8_at_fragment_2_closes_immediately_test() ->
    %% Autobahn 6.4.2 case: F4 prefix (legitimate start of a 4-byte
    %% codepoint up to U+10FFFF) followed by 0x90 makes the codepoint
    %% out of range (would be ≥ U+110000). Close 1007 must fire on
    %% fragment 2, NOT wait for fragment 3 / FIN. Validates the
    %% `incomplete_is_provably_invalid` fail-fast path.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, <<16#CE, 16#BA, 16#F4>>, false),
    F2 = uncompressed_fragment(continuation, <<16#90>>, false),
    %% Fragment 3 should never be processed — close fires on fragment 2.
    F3 = uncompressed_fragment(continuation, <<16#80, 16#80>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary, F3/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    %% Close frame with status 1007.
    ?assertEqual(<<16#88, 2, 1007:16>>, Sent),
    Sink ! stop.

close_with_status_code_echoes_code_back_test() ->
    %% RFC 6455 §5.5.1: when the peer's close carries a status code,
    %% the server's echoed close should carry the same code (so a
    %% "bring me down with code 1000" handshake completes cleanly).
    Sent = run_close_test(<<1000:16>>),
    %% Echoed close: opcode 0x88, length 2, code 1000.
    ?assertEqual(<<16#88, 2, 1000:16>>, Sent).

close_with_status_and_reason_echoes_only_code_test() ->
    %% Server echoes JUST the status code, dropping the peer's reason
    %% text (RFC 6455 doesn't require propagating it back).
    Sent = run_close_test(<<1000:16, "bye">>),
    ?assertEqual(<<16#88, 2, 1000:16>>, Sent).

close_without_status_code_echoes_empty_test() ->
    %% Bare close (no payload) → bare close echo.
    Sent = run_close_test(<<>>),
    ?assertEqual(<<16#88, 0>>, Sent).

close_with_malformed_one_byte_payload_replies_1002_test() ->
    %% A 1-byte close payload is malformed (status code requires 2
    %% bytes). Per RFC 6455 §7.4.1 reply with 1002 (protocol error).
    Sent = run_close_test(<<16#FF>>),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent).

close_with_invalid_status_code_replies_1002_test() ->
    %% Code 0 is reserved/never-used per RFC 6455 §7.4. Reply 1002.
    Sent = run_close_test(<<0:16>>),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent).

close_with_reserved_status_code_replies_1002_test() ->
    %% 1004/1005/1006 are reserved and MUST NOT appear on the wire.
    Sent = run_close_test(<<1005:16>>),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent).

close_with_app_range_status_code_echoes_test() ->
    %% 4000-4999 is the application-private range — valid on the wire.
    Sent = run_close_test(<<4242:16>>),
    ?assertEqual(<<16#88, 2, 4242:16>>, Sent).

close_each_valid_assigned_code_echoes_test() ->
    %% Run once per assigned valid close code (RFC 6455 §7.4.1) to
    %% lock the per-code branches in `is_valid_close_code/1`.
    [
        ?assertEqual(<<16#88, 2, Code:16>>, run_close_test(<<Code:16>>))
     || Code <- [1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1014]
    ].

close_with_invalid_utf8_reason_replies_1007_or_1002_test() ->
    %% Reason text MUST be valid UTF-8. Invalid → 1002 (we pick that
    %% over 1007 since the close handshake is itself the protocol layer).
    Sent = run_close_test(<<1000:16, 16#FF>>),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent).

empty_text_frame_round_trips_test() ->
    %% Empty-payload text frame (FIN=1, payload length 0). Wire-level
    %% peek returns Available=0 → ToValidate=0 path. Echoes back
    %% empty payload.
    Self = self(),
    Tag = make_ref(),
    %% FIN+text=0x81, MASK+0=0x80, mask key, no payload.
    Empty = <<16#81, 16#80, 1, 2, 3, 4>>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Empty}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Echoed empty text frame: 0x81, length 0.
    ?assertEqual(<<16#81, 0>>, Sent),
    Sink ! stop,
    ok = stop_ws_session(Pid).

continuation_with_invalid_utf8_at_fin_closes_1007_test() ->
    %% Multi-fragment text message; final continuation fragment
    %% contains an invalid UTF-8 byte. Wire-level skips continuation
    %% frames (peek matches opcode=text only), so the continuation's
    %% own UTF-8 check runs and catches the error.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, ~"hello", false),
    %% 0x80 is a stray continuation byte without a leader — invalid.
    F2 = uncompressed_fragment(continuation, <<16#80>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

continuation_with_incomplete_utf8_at_fin_closes_1007_test() ->
    %% Multi-fragment text message; final continuation ends with a
    %% partial multi-byte sequence (no continuation bytes follow).
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, ~"hi", false),
    %% 0xC3 starts a 2-byte sequence; nothing follows.
    F2 = uncompressed_fragment(continuation, <<16#C3>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

overlong_3byte_e0_8x_closes_immediately_test() ->
    %% E0 followed by 80..9F is overlong (encodes U+0000..U+07FF
    %% which fit in 1- or 2-byte sequences). RFC 3629 §3 forbids
    %% overlongs.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, <<"x", 16#E0>>, false),
    F2 = uncompressed_fragment(continuation, <<16#80>>, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

overlong_4byte_f0_8x_closes_immediately_test() ->
    %% F0 followed by 80..8F is overlong (encodes U+0000..U+FFFF).
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, <<"x", 16#F0>>, false),
    F2 = uncompressed_fragment(continuation, <<16#80>>, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

invalid_leader_f5_closes_immediately_test() ->
    %% F5..FF as a leader byte is always invalid in modern UTF-8 —
    %% the encoding scheme tops out at F4.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, <<"x", 16#F5>>, false),
    F2 = uncompressed_fragment(continuation, <<16#80>>, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

incomplete_utf8_at_fin_closes_with_1007_test() ->
    %% A text message that ends with a partial multi-byte sequence
    %% (no continuation bytes following) is invalid at FIN per
    %% RFC 6455 §8.1. Covers the incomplete-sequence check at FIN.
    Self = self(),
    Tag = make_ref(),
    %% Single-fragment, FIN=1, payload ends mid-codepoint.
    F = uncompressed_fragment(text, <<"hello", 16#C3>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, F}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

split_incomplete_utf8_at_fin_closes_with_1007_test() ->
    %% The same frame split across two reads: the first part is
    %% validated as it arrives, and FIN finds the sequence still
    %% incomplete.
    Self = self(),
    Tag = make_ref(),
    F = uncompressed_fragment(text, <<"hello", 16#C3>>, true),
    {Head, Tail} = split_binary(F, 2 + 4 + 3),
    Sink = spawn_active_sink(Self, Tag, [{recv, Head}, {recv, Tail}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

empty_text_start_fragment_then_continuation_echoes_test() ->
    %% A message opened by an empty non-final text frame and finished
    %% by a continuation is dispatched whole.
    Self = self(),
    Tag = make_ref(),
    Chunk = <<
        (uncompressed_fragment(text, <<>>, false))/binary,
        (uncompressed_fragment(continuation, ~"hi", true))/binary
    >>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Chunk}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    ?assertEqual(<<16#81, 2, "hi">>, iolist_to_binary(collect_sends(Tag, 200))),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_compressed_text_with_invalid_utf8_closes_1007_test() ->
    %% Compressed text message whose INFLATED payload is not valid
    %% UTF-8. PMD frames bypass per-fragment UTF-8 checks (wire bytes
    %% are deflate-compressed); validation runs on the inflated
    %% payload at FIN. Verifies the post_finalize_validate path.
    Self = self(),
    Tag = make_ref(),
    %% Compress a payload containing an invalid UTF-8 byte (0xFF).
    Compressed = pmd_compress(<<"hi", 16#FF>>),
    F = pmd_frame(text, Compressed),
    Sink = spawn_active_sink(Self, Tag, [{recv, F}]),
    Negotiated = pmd_negotiated(),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

surrogate_pair_in_utf8_closes_immediately_test() ->
    %% ED A0 starts a sequence that would decode to U+D800 — a
    %% surrogate, banned in UTF-8 (RFC 3629 §3). Validates the
    %% surrogate-detection branch of incomplete_is_provably_invalid.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, <<"hi", 16#ED>>, false),
    F2 = uncompressed_fragment(continuation, <<16#A0>>, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1007:16>>, Sent),
    Sink ! stop.

large_frames_in_pieces_test_() ->
    %% However the reads cut them, frames give the same messages, and the
    %% bytes looked at add up to about those on the wire: a frame begun is
    %% not matched again from its start for each read.
    Text = binary:copy(<<"caf", 16#C3, 16#A9, " latte ">>, 6000),
    <<T1:30001/binary, T2/binary>> = Text,
    Binary = binary:copy(<<16#FE, 0, 1>>, 20000),
    Wire = iolist_to_binary([
        frame16(text, binary:part(Text, 0, 44000)),
        fragment16(16#01, T1),
        fragment16(16#80, T2),
        frame16(binary, Binary),
        frame(text, ~"end")
    ]),
    Echoed = [
        {16#81, binary:part(Text, 0, 44000)}, {16#81, Text}, {16#82, Binary}, {16#81, ~"end"}
    ],
    [
        {timeout, 30, fun() ->
            {Sent, Looked} = echoed_in_pieces(Wire, Size),
            ?assertEqual(Echoed, Sent),
            ?assert(Looked > 0),
            ?assert(Looked < 4 * byte_size(Wire))
        end}
     || Size <- [101, 1000, 30000, byte_size(Wire)]
    ].

large_frame_in_pieces_with_active_n_test() ->
    %% A session that reads with `{active, N}` is not armed per read: the
    %% pieces come on their own.
    Text = binary:copy(<<"caf", 16#C3, 16#A9, " ">>, 5000),
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, []),
    {ok, Pid} = start_echo_session(Sink, ws_proto_opts_with(#{ws_active => 100})),
    Pid ! socket_ready,
    [Pid ! {roadrunner_fake_data, fake, P} || P <- cut(frame16(text, Text), 1000)],
    ?assertEqual([{16#81, Text}], echoes(iolist_to_binary(collect_sends(Tag, 200)))),
    Sink ! stop,
    ok = stop_ws_session(Pid).

invalid_utf8_in_a_piece_of_a_large_frame_closes_at_once_test() ->
    %% The frame is far from complete when the byte comes.
    <<Head:5000/binary, _/binary>> = frame16(
        text, <<(binary:copy(~"a", 3000))/binary, 16#FE, (binary:copy(~"a", 37000))/binary>>
    ),
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, [{recv, P} || P <- cut(Head, 700)]),
    {ok, Pid} = start_echo_session(Sink),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    ?assertEqual(<<16#88, 2, 1007:16>>, iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop.

%% What an echo session answers `Wire` delivered in pieces of `Size` bytes,
%% and how many bytes its frame parser was shown.
echoed_in_pieces(Wire, Size) ->
    Tag = make_ref(),
    Close = frame(close, <<1000:16>>),
    Sink = spawn_active_sink(
        self(), Tag, [{recv, P} || P <- cut(Wire, Size)] ++ [{recv, Close}]
    ),
    {ok, Pid} = start_echo_session(Sink),
    Calls = [{roadrunner_ws, F, '_'} || F <- [match_data_frame, peek_frame_header]],
    [_ = erlang:trace_pattern(MFA, true, [global]) || MFA <- Calls],
    %% Added up in a process of its own, as this one is sent the sink's
    %% events.
    {Tracer, Ref} = spawn_monitor(fun() -> exit({looked, looked_at(monitor(process, Pid), 0)}) end),
    1 = erlang:trace(Pid, true, [call, {tracer, Tracer}]),
    Pid ! socket_ready,
    Looked =
        receive
            {'DOWN', Ref, process, Tracer, {looked, Sum}} -> Sum
        end,
    [_ = erlang:trace_pattern(MFA, false, [global]) || MFA <- Calls],
    Sent = echoes(iolist_to_binary(collect_sends(Tag, 100))),
    Sink ! stop,
    {lists:droplast(Sent), Looked}.

looked_at(Ref, Sum) ->
    receive
        {trace, _Pid, call, {roadrunner_ws, _, [Buf | _]}} -> looked_at(Ref, Sum + byte_size(Buf));
        {'DOWN', Ref, process, _, normal} -> Sum
    after 20000 -> exit(session_did_not_end)
    end.

start_echo_session(Sink) ->
    start_echo_session(Sink, ws_proto_opts()).

start_echo_session(Sink, ProtoOpts) ->
    start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_autobahn_handler,
            no_state,
            ws_ctx(),
            none,
            <<>>,
            ProtoOpts
        },
        []
    ).

cut(Bin, Size) when byte_size(Bin) > Size ->
    <<Piece:Size/binary, Rest/binary>> = Bin,
    [Piece | cut(Rest, Size)];
cut(Bin, _Size) ->
    [Bin].

echoes(<<Op, 127, Len:64, Payload:Len/binary, Rest/binary>>) ->
    [{Op, Payload} | echoes(Rest)];
echoes(<<Op, 126, Len:16, Payload:Len/binary, Rest/binary>>) ->
    [{Op, Payload} | echoes(Rest)];
echoes(<<Op, Len, Payload:Len/binary, Rest/binary>>) ->
    [{Op, Payload} | echoes(Rest)];
echoes(<<>>) ->
    [].

%% A masked frame of 126..65535 bytes with `First` as its first byte.
fragment16(First, Payload) ->
    Masked = mask(Payload, <<1, 2, 3, 4>>),
    <<First, (16#80 bor 126), (byte_size(Payload)):16, 1, 2, 3, 4, Masked/binary>>.

invalid_utf8_mid_fragment_closes_immediately_test() ->
    %% Multi-fragment text message; second fragment introduces an
    %% invalid UTF-8 byte. Close 1007 immediately on the second
    %% fragment, BEFORE waiting for FIN.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(text, ~"valid", false),
    %% 0xFE is never a valid UTF-8 byte.
    F2 = uncompressed_fragment(continuation, <<16#FE>>, false),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    ?assertEqual(<<16#88, 2, 1007:16>>, Sent),
    Sink ! stop.

incomplete_utf8_at_fragment_boundary_carries_forward_test() ->
    %% Multi-byte UTF-8 codepoint split across fragments. First
    %% fragment ends mid-sequence (incomplete but valid prefix);
    %% second fragment completes it. Should reassemble cleanly and
    %% echo the full message.
    Self = self(),
    Tag = make_ref(),
    %% U+00E9 (é) = 0xC3 0xA9. Split it.
    F1 = uncompressed_fragment(text, <<"caf", 16#C3>>, false),
    F2 = uncompressed_fragment(continuation, <<16#A9, " latte">>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Echo: 1 text frame, length 10 (4 + 1 + 1 + 6 = "caf" + 0xC3 +
    %% 0xA9 + " latte" actually byte_size of <<"café latte"/utf8>>
    %% is 11). Just check the payload survives intact.
    ?assertMatch(<<16#81, _, _Body/binary>>, Sent),
    [_, _ | Body] = binary_to_list(Sent),
    ?assertEqual(<<"café latte"/utf8>>, list_to_binary(Body)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

binary_fragments_skip_utf8_validation_test() ->
    %% Binary messages have NO encoding constraint. Even bytes that
    %% would be invalid UTF-8 must round-trip cleanly. Uses
    %% `roadrunner_autobahn_handler` which echoes both text and binary.
    Self = self(),
    Tag = make_ref(),
    F1 = uncompressed_fragment(binary, <<16#FE, 16#FF>>, false),
    F2 = uncompressed_fragment(continuation, <<16#C0, 16#C1>>, true),
    Sink = spawn_active_sink(Self, Tag, [{recv, <<F1/binary, F2/binary>>}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_autobahn_handler,
            no_state,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% opcode 0x82 (binary), length 4, payload = the 4 bytes verbatim.
    ?assertEqual(<<16#82, 4, 16#FE, 16#FF, 16#C0, 16#C1>>, Sent),
    Sink ! stop,
    ok = stop_ws_session(Pid).

pmd_control_frames_stay_uncompressed_test() ->
    %% RFC 7692 §6.1: control frames MUST NOT be compressed. Server's
    %% auto-pong reply to an inbound ping must NOT have RSV1=1.
    Self = self(),
    Tag = make_ref(),
    Ping = ping_frame(~"hi"),
    Sink = spawn_active_sink(Self, Tag, [{recv, Ping}]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sent = iolist_to_binary(collect_sends(Tag, 200)),
    %% Auto-pong: opcode 0xA, FIN=1, RSV1=0 → 0x8A.
    ?assertMatch(<<16#8a, _/binary>>, Sent),
    Sink ! stop,
    ok = stop_ws_session(Pid).

%% Pings read together each get a pong, in order (Autobahn 2.10 sends
%% ten in one write and expects ten pongs).
pings_read_together_each_get_a_pong_test() ->
    Pings = <<(ping_frame(~"p1"))/binary, (ping_frame(~"p2"))/binary, (ping_frame(~"p3"))/binary>>,
    ?assertEqual(
        [<<16#8A, 2, "p1", 16#8A, 2, "p2", 16#8A, 2, "p3">>], echo_sends([{recv, Pings}])
    ).

%% Pong payloads are echoed exactly, the empty one and the 125-byte
%% maximum included, in the order of their pings.
pongs_echo_payloads_exactly_test() ->
    Max = binary:copy(~"m", 125),
    Pings = <<(ping_frame(<<>>))/binary, (ping_frame(~"p"))/binary, (ping_frame(Max))/binary>>,
    ?assertEqual(
        [<<16#8A, 0, 16#8A, 1, "p", 16#8A, 125, Max/binary>>], echo_sends([{recv, Pings}])
    ).

%% RFC 6455 §5.5.3: past 16 pongs between two writes only the latest
%% ping is answered, after the others, so a client that floods pings and
%% reads nothing has at most 17 pongs queued per write.
ping_flood_gets_the_latest_pong_test() ->
    ?assertEqual(
        [<<(pongs(11, 26))/binary, (pong(30))/binary>>], echo_sends([{recv, pings(11, 30)}])
    ).

%% The cap counts per write: each read's pings get their own 16 pongs
%% and the latest.
ping_flood_cap_resets_per_write_test() ->
    ?assertEqual(
        [
            <<(pongs(11, 26))/binary, (pong(30))/binary>>,
            <<(pongs(31, 46))/binary, (pong(50))/binary>>
        ],
        echo_sends([{recv, pings(11, 30)}, {recv, pings(31, 50)}])
    ).

%% A client may have 256 pings and pongs waiting at once, however often: the
%% count starts over with each write, or once the pongs are read. One more
%% closes the session with 1008, after the pongs queued before it, and the
%% frames behind it are not read.
control_frame_flood_closes_with_1008_test() ->
    Pongs = binary:copy(pong_frame(~"p"), 256),
    ?assertEqual(
        {
            [
                <<(pongs(1, 16))/binary, (pong(256))/binary>>,
                <<(pongs(1, 16))/binary, (pong(256))/binary>>,
                <<(pongs(1, 16))/binary, (pong(256))/binary, 16#88, 2, 1008:16>>
            ],
            normal
        },
        ending_session(
            roadrunner_ws_echo_handler,
            [{recv, pings(1, 256)}, {recv, pings(1, 256)}, {recv, pings(1, 300)}],
            []
        )
    ),
    ?assertEqual(
        {[<<16#88, 2, 1008:16>>], normal},
        ending_session(
            roadrunner_ws_echo_handler,
            [{recv, Pongs}, {recv, Pongs}, {recv, <<Pongs/binary, (pings(1, 1))/binary>>}],
            []
        )
    ).

%% A close read after a flood ends the write, after every pong.
ping_flood_then_close_ends_with_the_close_test() ->
    In = <<(pings(11, 30))/binary, (frame(close, <<1000:16>>))/binary>>,
    ?assertEqual(
        [<<(pongs(11, 26))/binary, (pong(30))/binary, 16#88, 2, 1000:16>>],
        echo_sends([{recv, In}])
    ).

%% A ping after the client's close is not answered.
ping_after_close_gets_no_pong_test() ->
    In = <<(frame(close, <<1000:16>>))/binary, (ping_frame(~"p1"))/binary>>,
    ?assertEqual([<<16#88, 2, 1000:16>>], echo_sends([{recv, In}])).

%% A ping between the fragments of a message is answered, and the
%% message arrives whole after it (RFC 6455 §5.4).
ping_inside_a_fragmented_message_test() ->
    In = <<
        (uncompressed_fragment(text, ~"ab", false))/binary,
        (ping_frame(~"p1"))/binary,
        (uncompressed_fragment(continuation, ~"cd", true))/binary
    >>,
    ?assertEqual([<<16#8A, 2, "p1", 16#81, 4, "abcd">>], echo_sends([{recv, In}])).

%% A ping between two messages: replies and the pong keep the order they
%% were produced in, none lost or repeated.
ping_between_replies_keeps_their_order_test() ->
    In = <<(frame(text, ~"a"))/binary, (ping_frame(~"p1"))/binary, (frame(text, ~"b"))/binary>>,
    ?assertEqual(
        [<<16#81, 1, "a", 16#8A, 2, "p1", 16#81, 1, "b">>], echo_sends([{recv, In}])
    ).

%% With permessage-deflate negotiated, pongs go out uncompressed (RFC
%% 7692 §6.1) with their payloads exact.
pmd_pongs_are_uncompressed_and_exact_test() ->
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, [
        {recv, <<(ping_frame(~"hi"))/binary, (ping_frame(~"yo"))/binary>>}
    ]),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => false,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sends = [iolist_to_binary(Send) || Send <- collect_sends(Tag, 1000)],
    ok = stop_ws_session(Pid),
    Sink ! stop,
    ?assertEqual([<<16#8A, 2, "hi", 16#8A, 2, "yo">>], Sends).

%% `handle_control/2` sees every ping, those past the cap included, while
%% the pongs stop at 16 and the latest.
handle_control_sees_every_ping_of_a_flood_test() ->
    Sends = control_sends([{recv, pings(11, 30)}]),
    Seen = <<16#81, 4, "seen">>,
    Answered = <<<<(pong(I))/binary, Seen/binary>> || I <- lists:seq(11, 26)>>,
    Rest = binary:copy(Seen, 4),
    ?assertEqual([<<Answered/binary, Rest/binary, (pong(30))/binary>>], Sends),
    ?assertEqual(
        [{control, ping, integer_to_binary(I)} || I <- lists:seq(11, 30)],
        [receive_control() || _ <- lists:seq(11, 30)]
    ).

%% A raw `close` frame in a reply's list ends the session like a
%% `{close, ...}` return: the held pong goes before it, the frames after
%% it in the list are dropped, and nothing follows it.
raw_close_in_a_reply_ends_the_session_after_the_pongs_test() ->
    In = <<(pings(11, 27))/binary, (frame(text, ~"raw-close"))/binary>>,
    {Sends, Down} = control_session([{recv, In}], []),
    Seen = <<16#81, 4, "seen">>,
    Answered = <<<<(pong(I))/binary, Seen/binary>> || I <- lists:seq(11, 26)>>,
    ?assertEqual(
        [
            <<Answered/binary, Seen/binary, 16#81, 1, "o", (pong(27))/binary, 16#88, 2, 1000:16>>
        ],
        Sends
    ),
    ?assertEqual(normal, Down).

%% The same when the reply is the only output (the direct write) and
%% from a reply with options.
raw_close_in_a_lone_reply_ends_the_session_test() ->
    {Sends, Down} = control_session([{recv, frame(text, ~"raw-close")}], []),
    ?assertEqual([<<16#81, 1, "o", 16#88, 2, 1000:16>>], Sends),
    ?assertEqual(normal, Down),
    {Sends2, Down2} = control_session([{recv, frame(text, ~"raw-close-hibernate")}], []),
    ?assertEqual([<<16#81, 1, "h", 16#88, 2, 1000:16>>], Sends2),
    ?assertEqual(normal, Down2).

%% The same from the frames of a `{close, ...}` return: the raw close is
%% the one sent, the return's own close is not.
raw_close_in_a_close_return_is_the_one_sent_test() ->
    {Sends, Down} = control_session([{recv, frame(text, ~"raw-close-on-close")}], []),
    ?assertEqual([<<16#81, 1, "o", 16#88, 2, 1000:16>>], Sends),
    ?assertEqual(normal, Down).

%% The same from `handle_control/2`, with pings read after it unanswered.
raw_close_from_handle_control_ends_the_session_test() ->
    In = <<(ping_frame(~"raw-close"))/binary, (ping_frame(~"p2"))/binary>>,
    {Sends, Down} = control_session([{recv, In}], []),
    ?assertEqual(
        [<<16#8A, 9, "raw-close", 16#81, 1, "c", 16#88, 2, 1000:16>>], Sends
    ),
    ?assertEqual(normal, Down).

%% The same from `handle_info/2`.
raw_close_from_handle_info_ends_the_session_test() ->
    {Sends, Down} = control_session([], [raw_close]),
    ?assertEqual([<<16#81, 1, "i", 16#88, 2, 1000:16>>], Sends),
    ?assertEqual(normal, Down).

%% Run `roadrunner_ws_control_handler` over `Script`, then send it
%% `Messages`; what it wrote, per write, and how it exited, which it
%% must do on its own.
control_session(Script, Messages) ->
    ending_session(roadrunner_ws_control_handler, Script, Messages).

ending_session(Handler, Script, Messages) ->
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            Handler,
            self(),
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    [Pid ! Message || Message <- Messages],
    Down =
        receive
            {'DOWN', Ref, process, Pid, Reason} -> Reason
        after 2000 -> error(session_did_not_exit)
        end,
    Sends = [iolist_to_binary(Send) || Send <- collect_sends(Tag, 1000)],
    Sink ! stop,
    ok = drop_controls(),
    {Sends, Down}.

%% Drop the `{control, ...}` reports the handler sent, so a later test
%% does not read them.
drop_controls() ->
    receive
        {control, _, _} -> drop_controls()
    after 0 -> ok
    end.

%% With permessage-deflate, the frames of one reply share the deflate
%% stream in the order they go on the wire: a client inflating them in
%% that order with one stream gets each payload back exactly. Covers
%% replies of two and three frames from `handle_frame/2`, `handle_info/2`
%% and the frames of a `{close, ...}` return, with context takeover (the
%% default) and without.
pmd_multi_frame_replies_inflate_in_wire_order_test_() ->
    [
        {"context takeover " ++ What, fun() -> pmd_multi_frame_check(false, Script, Msgs, N) end}
     || {What, Script, Msgs, N} <- pmd_multi_frame_cases()
    ] ++
        [
            {"no context takeover " ++ What, fun() ->
                pmd_multi_frame_check(true, Script, Msgs, N)
            end}
         || {What, Script, Msgs, N} <- pmd_multi_frame_cases()
        ].

pmd_multi_frame_cases() ->
    [
        {"two frames", [{recv, frame(text, ~"two")}], [], 2},
        {"three frames", [{recv, frame(text, ~"three")}], [], 3},
        {"twice in a row",
            [{recv, <<(frame(text, ~"three"))/binary, (frame(text, ~"two"))/binary>>}], [], 5},
        {"handle_info", [], [push], 3},
        {"close frames", [{recv, frame(text, ~"close")}], [], 2}
    ].

pmd_multi_frame_check(NoTakeover, Script, Messages, Count) ->
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, Script),
    Negotiated =
        {permessage_deflate,
            #{
                server_max_window_bits => 15,
                client_max_window_bits => 15,
                server_no_context_takeover => NoTakeover,
                client_no_context_takeover => false,
                mem_level => 8
            },
            ~"permessage-deflate"},
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_multi_frame_handler,
            undefined,
            ws_ctx(),
            Negotiated,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    [Pid ! Message || Message <- Messages],
    Wire = iolist_to_binary(collect_sends(Tag, 1000)),
    _ = stop_ws_session(Pid),
    Sink ! stop,
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, -15),
    Texts = [
        iolist_to_binary(zlib:inflate(Z, <<Payload/binary, 0, 0, 16#FF, 16#FF>>))
     || {16#C1, Payload} <- server_frames(Wire)
    ],
    ok = zlib:close(Z),
    ?assertEqual(lists:duplicate(Count, ~"hello world"), Texts).

pmd_reads_on_after_a_final_deflate_block_test() ->
    %% RFC 7692 §7.2.3.5: a message may end in a block with BFINAL set, here
    %% the RFC's own bytes for "Hello". The messages after it are read too,
    %% and their context is taken over from it on (§7.2.3.2's bytes).
    Final = <<16#F3, 16#48, 16#CD, 16#C9, 16#C9, 16#07, 0>>,
    Hello = <<16#F2, 16#48, 16#CD, 16#C9, 16#C9, 16#07, 0>>,
    Again = <<16#F2, 0, 16#11, 0, 0>>,
    Messages = [Hello, Again, <<Final/binary, 0>>, <<Final/binary, 0>>, Hello, Again],
    Wire = pmd_echoes(Messages, ws_proto_opts()),
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, -15),
    Texts = [
        iolist_to_binary(zlib:inflate(Z, <<Payload/binary, 0, 0, 16#FF, 16#FF>>))
     || {16#C1, Payload} <- server_frames(Wire)
    ],
    ok = zlib:close(Z),
    ?assertEqual(lists:duplicate(6, ~"Hello"), Texts).

pmd_final_blocks_count_toward_the_message_cap_test() ->
    %% One message of many deflate streams, each ended by a final block, is
    %% held to `max_message_size` over all of them.
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, -15, 8, default),
    Stream = iolist_to_binary(zlib:deflate(Z, binary:copy(~"a", 600), finish)),
    ok = zlib:close(Z),
    Message = <<(binary:copy(Stream, 3))/binary, 0>>,
    ?assertEqual(
        <<16#88, 2, 1009:16>>, pmd_echoes([Message], ws_proto_opts(1500, 1500))
    ),
    <<16#C1, _/binary>> = pmd_echoes([Message], ws_proto_opts(1800, 1800)).

pmd_empty_final_blocks_count_toward_the_message_cap_test() ->
    %% Each final block costs a round of inflating, whatever comes out of
    %% it, so a message made of empty ones is over the cap long before its
    %% output is.
    Empty = <<3, 0>>,
    ?assertEqual(
        <<16#88, 2, 1009:16>>,
        pmd_echoes([<<(binary:copy(Empty, 5000))/binary, 0>>], ws_proto_opts(100000, 100000))
    ),
    %% A few are no reason to refuse a message.
    ?assertMatch(
        <<16#C1, _/binary>>, pmd_echoes([<<(binary:copy(Empty, 10))/binary, 0>>], ws_proto_opts())
    ).

pmd_a_message_at_the_cap_is_taken_test_() ->
    %% Rounds are charged only once a message takes more of them than its
    %% size explains: one of exactly the cap passes, in one deflate stream or
    %% ended by a final block, and a byte more does not.
    Cap = 200000,
    Deflated = fun(Size, Flush) ->
        Z = zlib:open(),
        ok = zlib:deflateInit(Z, default, deflated, -15, 8, default),
        Bin = iolist_to_binary(zlib:deflate(Z, binary:copy(~"a", Size), Flush)),
        ok = zlib:close(Z),
        case Flush of
            sync -> binary:part(Bin, 0, byte_size(Bin) - 4);
            finish -> <<Bin/binary, 0>>
        end
    end,
    [
        ?_assertMatch(
            <<First, _/binary>> when First =:= Want,
            pmd_echoes([Deflated(Size, Flush)], ws_proto_opts(Cap, Cap))
        )
     || Flush <- [sync, finish], {Size, Want} <- [{Cap, 16#C1}, {Cap + 1, 16#88}]
    ].

%% What an echo session writes for compressed text messages, until the
%% client goes.
pmd_echoes(Messages, ProtoOpts) ->
    Tag = make_ref(),
    Script = [{recv, pmd_text(Message)} || Message <- Messages] ++ [{error, closed}],
    Sink = spawn_active_sink(self(), Tag, Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ProtoOpts
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    ok = await_down(Ref, Pid),
    Sent = iolist_to_binary(collect_sends(Tag, 1000)),
    Sink ! stop,
    Sent.

%% A compressed text message in one frame, of any size up to 64 KB.
pmd_text(Message) when byte_size(Message) < 126 ->
    pmd_frame(text, Message);
pmd_text(Message) ->
    <<16#C1, 16#FE, (byte_size(Message)):16, 1, 2, 3, 4, (mask(Message, <<1, 2, 3, 4>>))/binary>>.

%% The frames a server wrote (unmasked, short payloads): first byte and
%% payload.
server_frames(<<>>) ->
    [];
server_frames(<<First, Len, Payload:Len/binary, Rest/binary>>) when Len < 126 ->
    [{First, Payload} | server_frames(Rest)].

%% Masked pings carrying `From`..`To`, two-digit payloads.
pings(From, To) ->
    <<<<(ping_frame(integer_to_binary(I)))/binary>> || I <- lists:seq(From, To)>>.

%% The pongs the session writes for `pings(From, To)`.
pongs(From, To) ->
    <<<<(pong(I))/binary>> || I <- lists:seq(From, To)>>.

pong(I) ->
    Payload = integer_to_binary(I),
    <<16#8A, (byte_size(Payload)), Payload/binary>>.

%% The pong goes out ahead of the frames queued with it, so a close the
%% same read brings stays last.
pong_goes_ahead_of_a_close_test() ->
    In = <<
        (ping_frame(~"p1"))/binary, (frame(text, ~"hi"))/binary, (frame(close, <<1000:16>>))/binary
    >>,
    ?assertEqual(
        [<<16#8A, 2, "p1", 16#81, 2, "hi", 16#88, 2, 1000:16>>], echo_sends([{recv, In}])
    ).

%% A ping and the message after it in one read go out in one write, the
%% pong first.
ping_then_message_go_out_together_test() ->
    In = <<(ping_frame(~"p1"))/binary, (frame(text, ~"hi"))/binary>>,
    ?assertEqual([<<16#8A, 2, "p1", 16#81, 2, "hi">>], echo_sends([{recv, In}])).

%% Pings in separate reads each get their pong.
pings_read_apart_each_get_a_pong_test() ->
    ?assertEqual(
        [<<16#8A, 2, "p1">>, <<16#8A, 2, "p2">>],
        echo_sends([{recv, ping_frame(~"p1")}, {recv, ping_frame(~"p2")}])
    ).

%% What the session wrote, per write, for a script against
%% `roadrunner_ws_echo_handler`.
echo_sends(Script) ->
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sends = [iolist_to_binary(Send) || Send <- collect_sends(Tag, 1000)],
    _ = stop_ws_session(Pid),
    Sink ! stop,
    Sends.

replies_to_frames_read_together_go_out_as_they_add_up_test() ->
    %% One read of many frames with a reply each: the replies are not held
    %% until the last frame, which is as much memory as the handler's
    %% replies take, but written each time they pass 64 KB, in order.
    Payload = binary:copy(~"r", 10000),
    Frames = binary:copy(frame16(text, Payload), 20),
    Sends = echo_sends([{recv, Frames}, {error, closed}]),
    Reply = <<16#81, 126, 10000:16, Payload/binary>>,
    ?assertEqual(binary:copy(Reply, 20), iolist_to_binary(Sends)),
    ?assertEqual([7, 7, 6], [byte_size(Send) div byte_size(Reply) || Send <- Sends]).

a_large_message_is_not_kept_by_an_idle_session_test_() ->
    %% The handler is done with the message, but a process that runs nothing
    %% collects nothing: the session collects once itself.
    Size = 1000000,
    Payload = binary:copy(~"b", Size),
    Half = Size div 2,
    <<First:Half/binary, Second/binary>> = Payload,
    Fragmented = iolist_to_binary([
        <<16#02, 16#FF, Half:64, 1, 2, 3, 4>>,
        mask(First, <<1, 2, 3, 4>>),
        <<16#80, 16#FF, Half:64, 1, 2, 3, 4>>,
        mask(Second, <<1, 2, 3, 4>>)
    ]),
    Compressed = pmd_compress(Payload),
    Deflated = iolist_to_binary([
        <<16#C2, 16#FE, (byte_size(Compressed)):16, 1, 2, 3, 4>>,
        mask(Compressed, <<1, 2, 3, 4>>)
    ]),
    [
        {What,
            {timeout, 30, fun() ->
                Sink = self(),
                {ok, Pid} = start_ws_session(
                    roadrunner_ws_session,
                    {
                        {fake, Sink},
                        roadrunner_ws_multi_frame_handler,
                        undefined,
                        ws_ctx(),
                        Negotiated,
                        <<>>,
                        ws_proto_opts()
                    },
                    []
                ),
                1 = erlang:trace(Pid, true, [garbage_collection]),
                Pid ! socket_ready,
                receive
                    {roadrunner_fake_setopts, Pid, _} ->
                        Pid ! {roadrunner_fake_data, fake, Bytes}
                after 2000 -> error(not_armed)
                end,
                %% Armed again: the message was handled.
                receive
                    {roadrunner_fake_setopts, Pid, _} -> ok
                after 5000 -> error(not_armed_again)
                end,
                ?assertEqual(ok, await_binaries_gone(Pid)),
                ok = stop_ws_session(Pid)
            end}}
     || {What, Bytes, Negotiated} <- [
            {"one frame", frame64(binary, Payload), none},
            {"in fragments", Fragmented, none},
            {"compressed", Deflated, pmd_negotiated()}
        ]
    ].

hibernating_after_a_large_message_drops_its_collection_test() ->
    %% Hibernating collects already: the timer would only wake the session.
    Frame = frame64(binary, binary:copy(~"b", 100000)),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, self()},
            roadrunner_ws_multi_frame_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts_with(#{ws_hibernate_after => 100})
        },
        []
    ),
    Pid ! socket_ready,
    receive
        {roadrunner_fake_setopts, Pid, _} -> Pid ! {roadrunner_fake_data, fake, Frame}
    after 2000 -> error(not_armed)
    end,
    %% Armed again: the message was handled.
    receive
        {roadrunner_fake_setopts, Pid, _} -> ok
    after 5000 -> error(not_armed_again)
    end,
    ?assert(is_hibernating(Pid, 5000)),
    {dictionary, Dictionary} = process_info(Pid, dictionary),
    ?assertNot(lists:keymember('$roadrunner_ws_collect_timer', 1, Dictionary)),
    ok = stop_ws_session(Pid).

hibernating_drops_a_collection_that_is_already_due_test_() ->
    %% The timer fired while the handler was busy: its message is in the
    %% mailbox when the handler asks to hibernate, and would wake the
    %% session at once.
    {timeout, 30, fun() ->
        Pid = start_gate_session(),
        ok = armed(Pid),
        1 = erlang:trace(Pid, true, ['receive']),
        Pid ! {roadrunner_fake_data, fake, frame64(binary, binary:copy(~"b", 100000))},
        ok = armed(Pid),
        Pid ! {roadrunner_fake_data, fake, frame(text, ~"wait")},
        ok = waiting(Pid),
        receive
            {trace, Pid, 'receive', {timeout, _, ws_collect}} -> ok
        after 10000 -> error(no_collection_due)
        end,
        Pid ! go,
        ok = armed(Pid),
        ?assertNotEqual({current_function, {roadrunner_ws_session, recv_loop, 1}}, parked(Pid)),
        ok = stop_ws_session(Pid)
    end}.

hibernating_when_the_handler_took_the_due_collection_test_() ->
    %% The timer fired, but the handler emptied its mailbox: the session
    %% hibernates without its message, and serves the next frame.
    {timeout, 30, fun() ->
        Pid = start_gate_session(),
        ok = armed(Pid),
        1 = erlang:trace(Pid, true, ['receive']),
        Pid ! {roadrunner_fake_data, fake, frame64(binary, binary:copy(~"b", 100000))},
        ok = armed(Pid),
        Pid ! {roadrunner_fake_data, fake, frame(text, ~"flush")},
        ok = waiting(Pid),
        receive
            {trace, Pid, 'receive', {timeout, _, ws_collect}} -> ok
        after 10000 -> error(no_collection_due)
        end,
        Pid ! go,
        ok = armed(Pid),
        ?assertNotEqual({current_function, {roadrunner_ws_session, recv_loop, 1}}, parked(Pid)),
        Pid ! {roadrunner_fake_data, fake, frame(text, ~"wait")},
        ?assertEqual(ok, waiting(Pid)),
        Pid ! go,
        ok = armed(Pid),
        ok = stop_ws_session(Pid)
    end}.

large_messages_in_a_row_share_one_collection_test() ->
    %% The four frames come in one read, so the session takes no message of
    %% its own between them: the collection the first large one asked for is
    %% still to come at the second, which does not ask for another.
    Pid = start_gate_session(),
    ok = armed(Pid),
    Large = frame64(binary, binary:copy(~"b", 100000)),
    Wait = frame(text, ~"wait"),
    Pid ! {roadrunner_fake_data, fake, iolist_to_binary([Large, Wait, Large, Wait])},
    ok = waiting(Pid),
    First = collect_timer(Pid),
    Pid ! go,
    ok = waiting(Pid),
    ?assert(is_reference(First)),
    ?assertEqual(First, collect_timer(Pid)),
    Pid ! go,
    ok = armed(Pid),
    ok = stop_ws_session(Pid).

start_gate_session() ->
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, self()},
            roadrunner_ws_gate_handler,
            self(),
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Pid.

%% The session asked its socket for more: what it read is handled.
armed(Pid) ->
    receive
        {roadrunner_fake_setopts, Pid, _} -> ok
    after 5000 -> error(not_armed)
    end.

%% The session is in `roadrunner_ws_gate_handler`, held there until `go`.
waiting(Pid) ->
    receive
        {waiting, Pid} -> ok
    after 5000 -> error(not_waiting)
    end.

%% The timer of the collection still to come.
collect_timer(Pid) ->
    {dictionary, Dictionary} = process_info(Pid, dictionary),
    proplists:get_value('$roadrunner_ws_collect_timer', Dictionary).

%% Where the session waits, once it does.
parked(Pid) ->
    case process_info(Pid, [status, message_queue_len, current_function]) of
        [{status, waiting}, {message_queue_len, 0}, Where] ->
            Where;
        _ ->
            erlang:yield(),
            parked(Pid)
    end.

%% Wait until the session refers to no binaries worth 64 KB, looking again
%% after each collection it runs: `{kept, Bytes}` when none comes.
await_binaries_gone(Pid) ->
    {binary, Refs} = process_info(Pid, binary),
    case lists:sum([Size || {_Id, Size, _Count} <- Refs]) of
        Held when Held < 65536 ->
            ok;
        Held ->
            receive
                {trace, Pid, gc_major_end, _Info} -> await_binaries_gone(Pid)
            after 10000 -> {kept, Held}
            end
    end.

%% The proc_lib loop speaks the OTP sys protocol via `roadrunner_loop_sys`
%% (mirroring the conn loops): `sys:get_state/1` works, a stray
%% `gen_server:call/2` fails fast instead of hanging, and a
%% `gen_server:cast/2` is ignored — none of these reach the handler's
%% `handle_info/2`.
loop_sys_handles_system_and_gen_messages_test() ->
    Self = self(),
    Tag = make_ref(),
    %% Empty script: the session arms active-once and parks in recv_loop.
    Sink = spawn_active_sink(Self, Tag, []),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    %% {system, _, _} -> handle_system -> system_get_state returns #data.
    %% (socket_ready is consumed first; the queued sys message is then
    %% handled in recv_loop, so no settle is needed.)
    ?assertEqual(data, element(1, sys:get_state(Pid))),
    %% '$gen_call' is answered {error, not_supported} (fail fast, no hang).
    ?assertEqual({error, not_supported}, gen_server:call(Pid, ping, 1000)),
    %% '$gen_cast' is ignored; the session stays alive.
    gen_server:cast(Pid, noop),
    ?assert(is_process_alive(Pid)),
    Sink ! stop,
    ok = stop_ws_session(Pid).

%% --- helpers ---

%% Run a session in a process of its own, as the conn would run it in
%% its own process: `serve/2` with a `Finish` that tells the test
%% (`{ws_finished, Pid}`) and exits normally, so a test sees the session
%% end through its finish as that message then a `normal` 'DOWN'. The process waits for
%% `socket_ready` before it starts, so a test can queue messages (a drain,
%% a sys request) ahead of the session. The 101 is `start/6`'s, covered
%% through `start_upgrade/7`; here the handler is assumed valid and no 101
%% is written, so a test's expected sends are the session's alone.
start_ws_session(
    roadrunner_ws_session,
    {Socket, Mod, State, {ListenerName, Peer, RequestId}, Negotiated, Buffered, ProtoOpts},
    SpawnOpts
) ->
    Test = self(),
    Pid = proc_lib:spawn_opt(
        fun() ->
            receive
                socket_ready -> ok
            end,
            %% `start/6` loads the handler when it checks it; `serve/2`
            %% relies on that to see the optional callbacks.
            {module, Mod} = code:ensure_loaded(Mod),
            Span = roadrunner_event:ws_upgrade(ListenerName, Peer, RequestId, Mod),
            Self = self(),
            roadrunner_ws_session:serve(
                fun() ->
                    Test ! {ws_finished, Self},
                    exit(normal)
                end,
                {Socket, Mod, State, {ListenerName, Span}, Negotiated, Buffered, ProtoOpts}
            )
        end,
        SpawnOpts
    ),
    {ok, Pid}.

%% `handshake/3` and `start/6` in a process of its own, standing in for the
%% conn: answer the upgrade and, when it is accepted, run the session
%% there. Hands back the `{session, MonitorRef, Pid}` a test waits on.
start_upgrade(Socket, Req, Mod, State, Opts, Buffered, ProtoOpts) ->
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Handshake = roadrunner_ws_session:handshake(Req, Opts, ProtoOpts),
        case
            roadrunner_ws_session:start(Socket, Req, Mod, State, Handshake, fun() ->
                {ok, Buffered}
            end)
        of
            {upgrade, Run} ->
                Self ! {upgraded, self()},
                Run(fun() -> exit(normal) end);
            {rejected, _Status} ->
                Self ! {upgraded, self()},
                exit(rejected)
        end
    end),
    receive
        {upgraded, Pid} -> {session, Ref, Pid}
    after 2000 -> error(no_upgrade)
    end.

%% Synchronously stop a session (the proc_lib analogue of
%% `gen_statem:stop/1`). The session has no graceful-stop message, so
%% kill it and wait for the exit, mirroring the conn-loop test cleanup.
stop_ws_session(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _Reason} -> ok
    end.

ws_ctx() ->
    {probe_ws, undefined, undefined}.

%% Wait for the session's 'DOWN' the way the conn does after `start/6`.
await_down(Ref, Pid) ->
    receive
        {'DOWN', Ref, process, Pid, _Reason} -> ok
    after 2000 -> error(session_did_not_exit)
    end.

%% A request map carrying a valid upgrade handshake, for tests driving
%% the full `handshake/3` and `start/6` entry.
upgrade_req() ->
    #{
        headers => [
            {~"upgrade", ~"websocket"},
            {~"connection", ~"Upgrade"},
            {~"sec-websocket-key", ~"dGhlIHNhbXBsZSBub25jZQ=="},
            {~"sec-websocket-version", ~"13"}
        ],
        peer => undefined,
        listener_name => undefined,
        request_id => undefined
    }.

%% Minimal `proto_opts` slice the session reads in `init/1`. Defaults to
%% the production 16 MB caps so existing small-frame tests are
%% unaffected; cap tests call `ws_proto_opts/2` with tight values.
ws_proto_opts() ->
    ws_proto_opts(16777216, 16777216).

ws_proto_opts_with(Fields) ->
    roadrunner_test_proto_opts:set(Fields, ws_proto_opts()).

ws_proto_opts(MaxFrame, MaxMsg) ->
    roadrunner_test_proto_opts:new(#{
        ws_max_frame_size => MaxFrame,
        ws_max_message_size => MaxMsg,
        ws_buffer => undefined,
        ws_hibernate_after => infinity,
        ws_compress => roadrunner_ws:compress_config(true),
        ws_idle_timeout => infinity,
        ws_active => undefined,
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000
    }).

%% A minimal text/binary single-fragment unmasked frame. Server-side
%% receives masked frames per the WebSocket spec, so we mark fin=true
%% and apply a XOR mask to the payload via roadrunner_ws.
frame(Opcode, Payload) ->
    Masked = mask(Payload, <<1, 2, 3, 4>>),
    Len = byte_size(Payload),
    OpcodeByte =
        case Opcode of
            text -> 16#81;
            binary -> 16#82;
            close -> 16#88
        end,
    <<OpcodeByte, (16#80 bor Len), 1, 2, 3, 4, Masked/binary>>.

%% Like `frame/2`, for a 126..65535-byte payload (16-bit extended length).
frame16(Opcode, Payload) ->
    Masked = mask(Payload, <<1, 2, 3, 4>>),
    OpcodeByte =
        case Opcode of
            text -> 16#81;
            binary -> 16#82
        end,
    <<OpcodeByte, (16#80 bor 126), (byte_size(Payload)):16, 1, 2, 3, 4, Masked/binary>>.

%% Like `frame/2`, for a payload of 65536 bytes or more (64-bit length).
frame64(binary, Payload) ->
    Masked = mask(Payload, <<1, 2, 3, 4>>),
    <<16#82, (16#80 bor 127), (byte_size(Payload)):64, 1, 2, 3, 4, Masked/binary>>.

%% Run an upgrade whose socket delivers `Script`, one step per `setopts`
%% that arms it, and return every socket event in order.
adaptive_events(ProtoOpts, Script) ->
    Tag = make_ref(),
    Sink = spawn_scripted_events_sink(self(), Tag, Script),
    {session, Ref, Pid} = start_upgrade(
        {fake, Sink}, upgrade_req(), roadrunner_ws_echo_handler, undefined, #{}, <<>>, ProtoOpts
    ),
    ok = await_down(Ref, Pid),
    Events = collect_events(Tag, 100),
    Sink ! stop,
    Events.

%% The options of every `setopts` that armed the socket, in order.
adaptive_arms(ProtoOpts, Script) ->
    [
        Opts
     || {setopts, Opts} <- adaptive_events(ProtoOpts, Script), lists:member({active, once}, Opts)
    ].

%% Events sink whose socket delivers the next `Script` step each time it is
%% armed (`{active, once}` or `{active, N}`).
spawn_scripted_events_sink(Logger, Tag, Script) ->
    spawn(fun() -> scripted_events_sink_loop(Logger, Tag, Script) end).

scripted_events_sink_loop(Logger, Tag, Script) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {evt, Tag, {send, Data}},
            scripted_events_sink_loop(Logger, Tag, Script);
        {roadrunner_fake_setopts, ConnPid, Opts} ->
            Logger ! {evt, Tag, {setopts, Opts}},
            case {lists:keymember(active, 1, Opts), Script} of
                {true, [{recv, Bytes} | Rest]} ->
                    ConnPid ! {roadrunner_fake_data, fake, Bytes},
                    scripted_events_sink_loop(Logger, Tag, Rest);
                _ ->
                    scripted_events_sink_loop(Logger, Tag, Script)
            end;
        _ ->
            scripted_events_sink_loop(Logger, Tag, Script)
    end.

mask(Bin, Key) ->
    KeyBin = binary:copy(Key, (byte_size(Bin) div 4) + 1),
    <<KeySlice:(byte_size(Bin))/binary, _/binary>> = KeyBin,
    crypto:exor(Bin, KeySlice).

%% Build a single-fragment compressed text/binary frame: FIN=1, RSV1=1,
%% masked, with the given (already-deflated) compressed payload.
pmd_frame(Opcode, Compressed) ->
    pmd_frame_fragment(Opcode, Compressed, true, true).

%% Build a compressed-message fragment with explicit FIN/RSV1 control.
pmd_frame_fragment(Opcode, CompressedPayload, Fin, Rsv1) ->
    OpcodeByte = pmd_opcode_byte(Opcode, Fin, Rsv1),
    Mask = <<5, 6, 7, 8>>,
    Masked = mask(CompressedPayload, Mask),
    Len = byte_size(CompressedPayload),
    <<OpcodeByte, (16#80 bor Len), Mask/binary, Masked/binary>>.

pmd_opcode_byte(text, Fin, Rsv1) ->
    pmd_byte_with_flags(16#01, Fin, Rsv1);
pmd_opcode_byte(binary, Fin, Rsv1) ->
    pmd_byte_with_flags(16#02, Fin, Rsv1);
pmd_opcode_byte(continuation, Fin, Rsv1) ->
    pmd_byte_with_flags(16#00, Fin, Rsv1).

pmd_byte_with_flags(OpNibble, Fin, Rsv1) ->
    FinBit =
        case Fin of
            true -> 16#80;
            false -> 0
        end,
    Rsv1Bit =
        case Rsv1 of
            true -> 16#40;
            false -> 0
        end,
    FinBit bor Rsv1Bit bor OpNibble.

%% Compress a payload through a fresh deflate context with windowBits=15
%% (raw deflate, matches the session's negotiated default), then strip
%% the trailing per-message DEFLATE tail (\x00\x00\xff\xff) per
%% RFC 7692 §7.2.1.
pmd_compress(Payload) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, default, deflated, -15, 8, default),
        Bin = iolist_to_binary(zlib:deflate(Z, Payload, sync)),
        Size = byte_size(Bin),
        binary:part(Bin, 0, Size - 4)
    after
        zlib:close(Z)
    end.

%% Decompress a payload that the server emitted (RSV1=1 frame body) by
%% appending the per-message DEFLATE tail and inflating with
%% windowBits=15 (raw inflate).
pmd_decompress(CompressedBody) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, -15),
        iolist_to_binary(zlib:inflate(Z, <<CompressedBody/binary, 0, 0, 16#FF, 16#FF>>))
    after
        zlib:close(Z)
    end.

%% Masked client ping frame with arbitrary payload (≤125 bytes).
ping_frame(Payload) ->
    Mask = <<9, 10, 11, 12>>,
    Masked = mask(Payload, Mask),
    Len = byte_size(Payload),
    %% Opcode 0x9 = ping, FIN=1, RSV*=0, MASK=1.
    <<16#89, (16#80 bor Len), Mask/binary, Masked/binary>>.

%% A pong the session did not ask for.
pong_frame(Payload) ->
    <<16#89, Rest/binary>> = ping_frame(Payload),
    <<16#8A, Rest/binary>>.

%% Uncompressed text/binary/continuation fragment with explicit FIN.
uncompressed_fragment(Opcode, Payload, Fin) ->
    Mask = <<13, 14, 15, 16>>,
    Masked = mask(Payload, Mask),
    Len = byte_size(Payload),
    OpByte =
        case {Opcode, Fin} of
            {text, true} -> 16#81;
            {text, false} -> 16#01;
            {binary, true} -> 16#82;
            {binary, false} -> 16#02;
            {continuation, true} -> 16#80;
            {continuation, false} -> 16#00
        end,
    <<OpByte, (16#80 bor Len), Mask/binary, Masked/binary>>.

%% Run a single masked close frame with the given payload and return
%% whatever bytes the server emits before terminating. Encapsulates
%% the "session terminates on close" cleanup — no need to call
%% `gen_statem:stop` afterwards.
run_close_test(ClosePayload) ->
    Self = self(),
    Tag = make_ref(),
    Mask = <<1, 2, 3, 4>>,
    Len = byte_size(ClosePayload),
    Frame =
        case Len of
            0 ->
                <<16#88, 16#80, Mask/binary>>;
            _ ->
                Masked = mask(ClosePayload, Mask),
                <<16#88, (16#80 bor Len), Mask/binary, Masked/binary>>
        end,
    Sink = spawn_active_sink(Self, Tag, [{recv, Frame}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(no_close_exit)
    end,
    Sent = iolist_to_binary(collect_sends(Tag, 100)),
    Sink ! stop,
    Sent.

%% Default-shape negotiated permessage-deflate (context takeover ON,
%% windowBits=15) — used by the majority of PMD tests.
pmd_negotiated() ->
    {permessage_deflate,
        #{
            server_max_window_bits => 15,
            client_max_window_bits => 15,
            server_no_context_takeover => false,
            client_no_context_takeover => false,
            mem_level => 8
        },
        ~"permessage-deflate"}.

%% Decompress with a FRESH inflate context — for asserting messages
%% emitted under server_no_context_takeover (server resets its deflate
%% context after each message, so each message is independently
%% decompressible from a fresh inflate state).
pmd_decompress_fresh(CompressedBody) ->
    pmd_decompress(CompressedBody).

is_hibernating(Pid, TimeoutMs) ->
    is_hibernating_loop(
        Pid,
        hibernation_heap_threshold(),
        erlang:monotonic_time(millisecond) + TimeoutMs
    ).

%% A hibernated process is in `status =:= waiting` AND has had its
%% heap shrunk to the OTP-configured minimum.
%% `current_function` for a process resumed from hibernation is the
%% M:F:A it'll re-enter when woken (so we can't rely on it being
%% `{erlang, hibernate, _}`). Read the actual minimum from
%% `erlang:system_info(min_heap_size)` so the threshold tracks the
%% running OTP version (233 words on default 28+; +64 word slack
%% for sys-debug / process-dict allocations that survive hibernation).
hibernation_heap_threshold() ->
    {min_heap_size, Min} = erlang:system_info(min_heap_size),
    Min + 64.

is_hibernating_loop(Pid, Threshold, Deadline) ->
    case process_info(Pid, [status, total_heap_size, message_queue_len]) of
        [{status, waiting}, {total_heap_size, H}, {message_queue_len, 0}] when
            H =< Threshold
        ->
            true;
        _ ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    false;
                false ->
                    timer:sleep(10),
                    is_hibernating_loop(Pid, Threshold, Deadline)
            end
    end.

spawn_send_log_sink(Logger, Tag) ->
    spawn(fun() -> sink_loop(Logger, Tag) end).

%% Events sink: like the send-log sink, but logs `setopts` calls too,
%% into the same ordered stream — for tests that assert on the ORDER
%% of socket operations (e.g. `ws.recv_buffer` applied before the 101).
spawn_events_sink(Logger, Tag) ->
    spawn(fun() -> events_sink_loop(Logger, Tag) end).

events_sink_loop(Logger, Tag) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {evt, Tag, {send, Data}},
            events_sink_loop(Logger, Tag);
        {roadrunner_fake_setopts, _Pid, Opts} ->
            Logger ! {evt, Tag, {setopts, Opts}},
            events_sink_loop(Logger, Tag);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
            events_sink_loop(Logger, Tag);
        _ ->
            events_sink_loop(Logger, Tag)
    end.

%% Same settle discipline as `collect_sends/2`, over `{evt, _, _}`
%% messages from the events sink.
collect_events(Tag, Timeout) ->
    collect_events_loop(Tag, [], Timeout, Timeout).

collect_events_loop(Tag, Acc, _InitialTimeout, SettleMs) when Acc =/= [] ->
    receive
        {evt, Tag, Event} -> collect_events_loop(Tag, [Event | Acc], SettleMs, SettleMs)
    after SettleMs ->
        lists:reverse(Acc)
    end;
collect_events_loop(Tag, [], InitialTimeout, SettleMs) ->
    receive
        {evt, Tag, Event} -> collect_events_loop(Tag, [Event], InitialTimeout, SettleMs)
    after InitialTimeout ->
        []
    end.

%% 1-based index of the first event the (total) predicate accepts, or
%% `not_found`.
find_event_index(Pred, Events) ->
    find_event_index(Pred, Events, 1).

find_event_index(_Pred, [], _N) ->
    not_found;
find_event_index(Pred, [Event | Rest], N) ->
    case Pred(Event) of
        true -> N;
        false -> find_event_index(Pred, Rest, N + 1)
    end.

sink_loop(Logger, Tag) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {sent, Tag, Data},
            sink_loop(Logger, Tag);
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {error, closed}},
            sink_loop(Logger, Tag);
        _ ->
            sink_loop(Logger, Tag)
    end.

%% Active-mode sink: when the conn arms `setopts({active, once})`, the
%% sink dispatches the next script step (data | closed | error) to
%% the conn pid using the roadrunner_fake_* message tags from
%% `roadrunner_transport:messages/1`.
spawn_active_sink(Logger, Tag, Script) ->
    spawn(fun() -> active_sink_loop(Logger, Tag, Script) end).

active_sink_loop(Logger, Tag, Script) ->
    receive
        stop ->
            ok;
        {roadrunner_fake_send, _Pid, Data} ->
            Logger ! {sent, Tag, Data},
            active_sink_loop(Logger, Tag, Script);
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            case Script of
                [{recv, Bytes} | Rest] ->
                    ConnPid ! {roadrunner_fake_data, fake, Bytes},
                    active_sink_loop(Logger, Tag, Rest);
                [{error, closed} | Rest] ->
                    ConnPid ! {roadrunner_fake_closed, fake},
                    active_sink_loop(Logger, Tag, Rest);
                [{error, Reason} | Rest] ->
                    ConnPid ! {roadrunner_fake_error, fake, Reason},
                    active_sink_loop(Logger, Tag, Rest);
                [] ->
                    %% No more script — leave the session armed and
                    %% silently dormant; the test will stop the
                    %% gen_statem itself.
                    active_sink_loop(Logger, Tag, [])
            end;
        _ ->
            active_sink_loop(Logger, Tag, Script)
    end.

collect_sends(Tag, Timeout) ->
    collect_sends_loop(Tag, [], Timeout, Timeout).

%% Wait up to `InitialTimeout` for the FIRST message; after each
%% received message wait up to `SettleMs` for the next one. Dropping
%% the post-message wait to 0 (the prior shape) raced with the gen_statem's
%% scheduling — when two echoes were emitted from a single `process_buffer`
%% pass, the second `receive` could return `nothing queued yet` even
%% though the second echo was milliseconds away. 50 ms is comfortably
%% above the BEAM's reduction-budget gap on idle scheduling.
collect_sends_loop(Tag, Acc, _InitialTimeout, SettleMs) when Acc =/= [] ->
    receive
        {sent, Tag, Data} -> collect_sends_loop(Tag, [Data | Acc], SettleMs, SettleMs)
    after SettleMs ->
        lists:reverse(Acc)
    end;
collect_sends_loop(Tag, [], InitialTimeout, SettleMs) ->
    receive
        {sent, Tag, Data} -> collect_sends_loop(Tag, [Data], InitialTimeout, SettleMs)
    after InitialTimeout ->
        []
    end.

%% =============================================================================
%% unmask_slice/3 — direct unit tests on the chunked unmask path. The
%% function is exercised end-to-end by the WS conformance tests with
%% small payloads, but the 16-byte fast path (4 × 32-bit words at a
%% time) and trailing 24/16/8-bit residuals only land when the slice
%% size lines up. Test those explicitly so coverage is honest.
%% =============================================================================

unmask_slice_empty_test() ->
    ?assertEqual(<<>>, roadrunner_ws_session:unmask_slice(<<>>, <<1, 2, 3, 4>>, 0)).

unmask_slice_1_byte_test() ->
    ?assertEqual(
        <<(1 bxor 1)>>,
        roadrunner_ws_session:unmask_slice(<<1>>, <<1, 2, 3, 4>>, 0)
    ).

unmask_slice_2_bytes_test() ->
    Mask = <<1, 2, 3, 4>>,
    Bytes = <<10, 20>>,
    Expected = <<(10 bxor 1), (20 bxor 2)>>,
    ?assertEqual(Expected, roadrunner_ws_session:unmask_slice(Bytes, Mask, 0)).

unmask_slice_3_bytes_test() ->
    Mask = <<1, 2, 3, 4>>,
    Bytes = <<10, 20, 30>>,
    Expected = <<(10 bxor 1), (20 bxor 2), (30 bxor 3)>>,
    ?assertEqual(Expected, roadrunner_ws_session:unmask_slice(Bytes, Mask, 0)).

unmask_slice_one_word_test() ->
    Mask = <<1, 2, 3, 4>>,
    Bytes = <<10, 20, 30, 40, 50, 60, 70, 80>>,
    Expected = <<
        (10 bxor 1),
        (20 bxor 2),
        (30 bxor 3),
        (40 bxor 4),
        (50 bxor 1),
        (60 bxor 2),
        (70 bxor 3),
        (80 bxor 4)
    >>,
    ?assertEqual(Expected, roadrunner_ws_session:unmask_slice(Bytes, Mask, 0)).

unmask_slice_16_byte_chunk_test() ->
    %% Exercises the 4-word fast path.
    Mask = <<1, 2, 3, 4>>,
    Bytes = <<
        10,
        20,
        30,
        40,
        50,
        60,
        70,
        80,
        90,
        100,
        110,
        120,
        130,
        140,
        150,
        160
    >>,
    Cycle = [1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4],
    Plain = binary_to_list(Bytes),
    Expected = list_to_binary([B bxor M || {B, M} <- lists:zip(Plain, Cycle)]),
    ?assertEqual(Expected, roadrunner_ws_session:unmask_slice(Bytes, Mask, 0)).

unmask_slice_offset_test() ->
    %% Non-zero offset: slice[0] aligns to MaskKey[Offset rem 4].
    Mask = <<1, 2, 3, 4>>,
    Bytes = <<10, 20, 30, 40>>,
    Expected = <<(10 bxor 2), (20 bxor 3), (30 bxor 4), (40 bxor 1)>>,
    ?assertEqual(Expected, roadrunner_ws_session:unmask_slice(Bytes, Mask, 1)).

%% --- terminate/2 ---

terminate_reasons_test_() ->
    {spawn, [
        {"handler close is normal, with its last state", fun() ->
            ?assertEqual(
                {normal, #{closed_by => frame}},
                terminated([{recv, frame(text, ~"hi")}], #{close_on_frame => true})
            )
        end},
        {"client close frame carries its code", fun() ->
            ?assertMatch(
                {{remote, 1000, <<>>}, _}, terminated([{recv, frame(close, <<1000:16>>)}], #{})
            )
        end},
        {"client close frame carries its code and reason", fun() ->
            ?assertMatch(
                {{remote, 4000, ~"bye"}, _},
                terminated([{recv, frame(close, <<4000:16, "bye">>)}], #{})
            )
        end},
        {"client close frame without a code is remote", fun() ->
            ?assertMatch({remote, _}, terminated([{recv, frame(close, <<>>)}], #{}))
        end},
        {"client close frame with a reserved code is a protocol error", fun() ->
            ?assertMatch(
                {{error, protocol_error}, _},
                terminated([{recv, frame(close, <<1005:16>>)}], #{})
            )
        end},
        {"client close frame with an invalid UTF-8 reason is a protocol error", fun() ->
            ?assertMatch(
                {{error, protocol_error}, _},
                terminated([{recv, frame(close, <<1000:16, 16#FF>>)}], #{})
            )
        end},
        {"client close frame of one byte is a protocol error", fun() ->
            ?assertMatch(
                {{error, protocol_error}, _}, terminated([{recv, frame(close, <<3>>)}], #{})
            )
        end},
        {"socket closed without a close frame", fun() ->
            ?assertMatch({{error, closed}, _}, terminated([{error, closed}], #{}))
        end},
        {"transport error", fun() ->
            ?assertMatch({{error, econnreset}, _}, terminated([{error, econnreset}], #{}))
        end},
        {"unmasked client frame is a protocol error", fun() ->
            ?assertMatch(
                {{error, protocol_error}, _}, terminated([{recv, <<16#81, 2, "hi">>}], #{})
            )
        end},
        {"invalid UTF-8 text is an invalid payload", fun() ->
            ?assertMatch(
                {{error, invalid_payload}, _}, terminated([{recv, frame(text, <<255>>)}], #{})
            )
        end},
        {"frame over the cap", fun() ->
            ?assertMatch(
                {{error, max_frame_size}, _},
                terminated([{recv, frame(text, ~"hello")}], #{}, ws_proto_opts(4, 16777216))
            )
        end},
        {"message over the cap", fun() ->
            ?assertMatch(
                {{error, max_message_size}, _},
                terminated([{recv, frame(text, ~"hello")}], #{}, ws_proto_opts(16777216, 4))
            )
        end},
        {"close from handle_drain is shutdown", fun() ->
            {Pid, Sink} = terminate_session([], #{}, ws_proto_opts()),
            Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
            ?assertEqual({shutdown, #{closed_by => drain}}, await_terminated(Sink))
        end},
        {"socket gone when re-arming", fun() ->
            {Pid, Sink} = start_terminate_session([], #{}, ws_proto_opts()),
            exit(Sink, kill),
            erlang:demonitor(monitor(process, Sink), [flush]),
            Pid ! socket_ready,
            ?assertMatch({{error, _}, _}, await_terminated(Sink))
        end}
    ]}.

%% The reason and the state (without the `report` key) `terminate/2` got.
terminated(Script, State) ->
    terminated(Script, State, ws_proto_opts()).

terminated(Script, State, ProtoOpts) ->
    {_Pid, Sink} = terminate_session(Script, State, ProtoOpts),
    await_terminated(Sink).

terminate_session(Script, State, ProtoOpts) ->
    {Pid, Sink} = start_terminate_session(Script, State, ProtoOpts),
    Pid ! socket_ready,
    {Pid, Sink}.

start_terminate_session(Script, State, ProtoOpts) ->
    Sink = spawn_active_sink(self(), make_ref(), Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_terminate_handler,
            State#{report => self()},
            ws_ctx(),
            none,
            <<>>,
            ProtoOpts
        },
        []
    ),
    {Pid, Sink}.

await_terminated(Sink) ->
    receive
        {terminated, Reason, State} ->
            Sink ! stop,
            {Reason, maps:without([report, close_on_frame], State)}
    after 2000 -> error(no_terminate)
    end.

idle_timeout_test_() ->
    {spawn, [
        {"a silent client closes the session with 1001", fun() ->
            {_Pid, Sink} = terminate_session([], #{}, idle_proto_opts()),
            ?assertMatch({timeout, _}, await_terminated(Sink))
        end},
        {"socket gone when arming", fun() ->
            {Pid, Sink} = start_terminate_session([], #{}, idle_proto_opts()),
            exit(Sink, kill),
            erlang:demonitor(monitor(process, Sink), [flush]),
            Pid ! socket_ready,
            ?assertMatch({{error, einval}, _}, await_terminated(Sink))
        end},
        {"socket gone when the timer fires", fun() ->
            {Pid, Sink} = terminate_session([], #{}, idle_proto_opts()),
            %% Answered only from the frame loop, so the timer is armed.
            _ = sys:get_state(Pid),
            exit(Sink, kill),
            ?assertMatch({{error, einval}, _}, await_terminated(Sink))
        end}
    ]}.

idle_proto_opts() ->
    ws_proto_opts_with(#{ws_idle_timeout => 50}).

%% --- close with frames, IANA close codes, handle_control/2 ---

close_and_control_test_() ->
    {spawn, [
        {"frames then the close go out in one write", fun() ->
            ?assertEqual(
                [<<16#81, 4, "last", 16#88, 5, 1000:16, "bye">>],
                control_sends([{recv, frame(text, ~"stop")}])
            )
        end},
        {"a handler may close with 1012", fun() ->
            ?assertEqual(
                [<<16#88, 2, 1012:16>>], control_sends([{recv, frame(text, ~"restart")}])
            )
        end},
        {"a client's 1013 close is echoed, not refused", fun() ->
            ?assertEqual(
                [<<16#88, 2, 1013:16>>], control_sends([{recv, frame(close, <<1013:16>>)}])
            )
        end},
        {"handle_control/2 sees a ping after the session's pong", fun() ->
            Sends = control_sends([{recv, control(16#89, ~"p1")}]),
            ?assertEqual([<<16#8A, 2, "p1", 16#81, 4, "seen">>], Sends),
            ?assertEqual({control, ping, ~"p1"}, receive_control())
        end},
        {"handle_control/2 sees a pong", fun() ->
            ?assertEqual([<<16#81, 4, "seen">>], control_sends([{recv, control(16#8A, ~"p2")}])),
            ?assertEqual({control, pong, ~"p2"}, receive_control())
        end}
    ]}.

%% What the session wrote, per write, for a script against
%% `roadrunner_ws_control_handler`.
control_sends(Script) ->
    Tag = make_ref(),
    Sink = spawn_active_sink(self(), Tag, Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_control_handler,
            self(),
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Pid ! socket_ready,
    Sends = [iolist_to_binary(Send) || Send <- collect_sends(Tag, 1000)],
    ok = stop_ws_session(Pid),
    Sink ! stop,
    Sends.

%% A masked control frame (`Op` is the first byte, FIN set).
control(Op, Payload) ->
    <<Op, (16#80 bor byte_size(Payload)), 1, 2, 3, 4, (mask(Payload, <<1, 2, 3, 4>>))/binary>>.

receive_control() ->
    receive
        {control, _, _} = Msg -> Msg
    after 1000 -> error(no_control)
    end.

%% =============================================================================
%% Handler crashes: the session runs in the conn process, so a raising
%% callback is caught and the session still ends through its `Finish`
%% (here a normal exit), which in production closes the connection and
%% releases its listener slot at once.
%% =============================================================================

init_crash_ends_session_through_finish_test() ->
    {Pid, Ref, Sink} = crash_session(roadrunner_ws_lifecycle_handler, #{on_init => crash}, []),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handle_frame_crash_on_a_whole_frame_ends_session_test() ->
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler, #{on_frame => crash}, [{recv, frame(text, ~"boom")}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handle_frame_crash_on_a_fragmented_message_ends_session_test() ->
    %% The final fragment dispatches through the reassembly path.
    Chunk = <<
        (uncompressed_fragment(text, ~"bo", false))/binary,
        (uncompressed_fragment(continuation, ~"om", true))/binary
    >>,
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler, #{on_frame => crash}, [{recv, Chunk}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handle_info_crash_ends_session_test() ->
    {Pid, Ref, Sink} = crash_session(roadrunner_ws_lifecycle_handler, #{on_info => crash}, []),
    Pid ! socket_ready,
    Pid ! {push, ~"boom"},
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handle_drain_crash_ends_session_test() ->
    {Pid, Ref, Sink} = crash_session(roadrunner_ws_lifecycle_handler, #{on_drain => crash}, []),
    Pid ! socket_ready,
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 30000},
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handle_control_crash_ends_session_test() ->
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_control_handler, self(), [{recv, ping_frame(~"crash")}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

terminate_crash_still_ends_session_through_finish_test() ->
    %% `terminate/2` raising after the close: logged, and the session
    %% still finishes normally.
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_terminate_handler,
        #{report => self(), crash_in_terminate => true},
        [{recv, frame(close, <<1000:16>>)}]
    ),
    Pid ! socket_ready,
    receive
        {terminated, {remote, 1000, <<>>}, _} -> ok
    after 2000 -> error(no_terminate)
    end,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

bad_return_ends_session_through_finish_test() ->
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler, #{on_frame => bad_return}, [{recv, frame(text, ~"x")}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handler_exit_normal_ends_session_through_finish_test() ->
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler, #{on_frame => exit_normal}, [{recv, frame(text, ~"x")}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

handler_exit_shutdown_ends_session_through_finish_test() ->
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler, #{on_frame => exit_shutdown}, [{recv, frame(text, ~"x")}]
    ),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

crash_after_hibernating_ends_session_through_finish_test() ->
    %% A session that hibernated resumes through `resume/1`, which guards
    %% the rest of the session again: a crash after the wake still ends
    %% it through its finish.
    {Pid, Ref, Sink} = crash_session(
        roadrunner_ws_lifecycle_handler,
        #{on_init => ok_hibernate, on_info => crash},
        []
    ),
    Pid ! socket_ready,
    ?assert(is_hibernating(Pid, 500)),
    Pid ! {push, ~"boom"},
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

crash_session(Mod, State, Script) ->
    Sink = spawn_active_sink(self(), make_ref(), Script),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {{fake, Sink}, Mod, State, ws_ctx(), none, <<>>, ws_proto_opts()},
        []
    ),
    {Pid, monitor(process, Pid), Sink}.

%% The session ended through its finish (sent before the exit) and the
%% process exited normally.
await_normal_down(Ref, Pid) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error(session_did_not_exit)
    end,
    receive
        {ws_finished, Pid} -> ok
    after 0 -> error(finish_not_run)
    end.

pmd_corrupt_fragmented_payload_ends_session_test() ->
    %% A compressed message in two fragments whose bytes do not inflate:
    %% the reassembly path closes the session (1002) and it ends through
    %% its finish.
    Self = self(),
    Tag = make_ref(),
    Chunk = <<
        (pmd_frame_fragment(text, <<255, 254, 253>>, false, true))/binary,
        (pmd_frame_fragment(continuation, <<252, 251>>, true, false))/binary
    >>,
    Sink = spawn_active_sink(Self, Tag, [{recv, Chunk}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            pmd_negotiated(),
            <<>>,
            ws_proto_opts()
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    ok = await_normal_down(Ref, Pid),
    Sent = iolist_to_binary(collect_sends(Tag, 50)),
    ?assertEqual(<<16#88, 2, 1002:16>>, Sent),
    Sink ! stop.

passive_rearm_on_a_closed_socket_ends_session_test() ->
    %% A session reading with `{active, N}` re-arms on the passive
    %% message; if the socket died meanwhile the re-arm fails and the
    %% session ends cleanly.
    Self = self(),
    Tag = make_ref(),
    Sink = spawn_active_sink(Self, Tag, [{recv, frame(text, ~"hi")}]),
    {ok, Pid} = start_ws_session(
        roadrunner_ws_session,
        {
            {fake, Sink},
            roadrunner_ws_echo_handler,
            undefined,
            ws_ctx(),
            none,
            <<>>,
            ws_proto_opts_with(#{ws_active => 2})
        },
        []
    ),
    Ref = monitor(process, Pid),
    Pid ! socket_ready,
    %% The echo shows the initial `{active, N}` arm went through.
    receive
        {sent, Tag, _} -> ok
    after 2000 -> error(no_echo)
    end,
    SinkRef = monitor(process, Sink),
    exit(Sink, kill),
    receive
        {'DOWN', SinkRef, process, Sink, _} -> ok
    end,
    Pid ! {roadrunner_fake_passive, fake},
    ok = await_normal_down(Ref, Pid).

sys_terminate_ends_session_through_finish_test() ->
    %% `sys:terminate/2` exits the session with the given reason from
    %% inside the loop; the session ends through its finish like any
    %% other end, without logging a crash for `shutdown`.
    {Pid, Ref, Sink} = crash_session(roadrunner_ws_echo_handler, undefined, []),
    Pid ! socket_ready,
    ok = sys:terminate(Pid, shutdown),
    ok = await_normal_down(Ref, Pid),
    Sink ! stop.

%% =============================================================================
%% ends_ahead/1: whether the bytes read after a message's first fragment
%% hold its final fragment whole.
%% =============================================================================

ends_ahead_test_() ->
    Fin = ahead_frame(16#80, ~"end"),
    More = ahead_frame(16#00, ~"more"),
    [
        ?_assert(roadrunner_ws_session:ends_ahead(Fin)),
        ?_assert(
            roadrunner_ws_session:ends_ahead(<<More/binary, More/binary, Fin/binary, "next">>)
        ),
        %% Pings and pongs may come between.
        ?_assert(
            roadrunner_ws_session:ends_ahead(
                <<(ahead_frame(16#89, ~"p"))/binary, (ahead_frame(16#8A, <<>>))/binary, Fin/binary>>
            )
        ),
        %% 16- and 64-bit lengths.
        ?_assert(
            roadrunner_ws_session:ends_ahead(
                <<(ahead_frame(16#00, binary:copy(~"a", 200)))/binary, Fin/binary>>
            )
        ),
        ?_assert(roadrunner_ws_session:ends_ahead(ahead_frame(16#80, binary:copy(~"a", 70000)))),
        %% Nothing read, or the final fragment not read whole.
        ?_assertNot(roadrunner_ws_session:ends_ahead(<<>>)),
        ?_assertNot(roadrunner_ws_session:ends_ahead(More)),
        ?_assertNot(roadrunner_ws_session:ends_ahead(binary:part(Fin, 0, byte_size(Fin) - 1))),
        %% A close, a new message, an unmasked frame, an RSV bit.
        ?_assertNot(
            roadrunner_ws_session:ends_ahead(<<
                (ahead_frame(16#88, <<1000:16>>))/binary, Fin/binary
            >>)
        ),
        ?_assertNot(
            roadrunner_ws_session:ends_ahead(<<(ahead_frame(16#81, ~"new"))/binary, Fin/binary>>)
        ),
        ?_assertNot(roadrunner_ws_session:ends_ahead(<<16#80, 3, "end">>)),
        ?_assertNot(roadrunner_ws_session:ends_ahead(ahead_frame(16#C0, ~"rsv"))),
        %% A 16-bit length whose frame is not all read is not taken for a
        %% 7-bit one, though 126 bytes and more follow, a final fragment
        %% first among them.
        ?_assertNot(
            roadrunner_ws_session:ends_ahead(
                <<16#80, 1:1, 126:7, 1000:16, 1, 2, 3, 4, (binary:copy(Fin, 20))/binary>>
            )
        )
    ].

%% A masked client frame with first byte `B0`, its payload left as is (the
%% walk does not unmask).
ahead_frame(B0, Payload) ->
    LenBytes =
        case byte_size(Payload) of
            Len when Len < 126 -> <<1:1, Len:7>>;
            Len when Len < 65536 -> <<1:1, 126:7, Len:16>>;
            Len -> <<1:1, 127:7, Len:64>>
        end,
    <<B0, LenBytes/binary, 1, 2, 3, 4, Payload/binary>>.
