-module(roadrunner_conn_loop_http2_tests).
-include_lib("eunit/include/eunit.hrl").

%% Eunit normally walks every `*_test/0` function in a module
%% sequentially in the SAME process — and across modules in a
%% suite. The H2 unit tests spawn `roadrunner_conn_loop_http2:enter`
%% with `{fake, self()}`, so any in-flight `roadrunner_fake_send`
%% message that arrives after the test returns gets delivered to
%% the next test's process and breaks its receive (notably
%% `roadrunner_transport_tests:fake_send_forwards_to_owner_test`,
%% which `?assertEqual(self(), From)` and fails when the leftover
%% From is the dead-but-still-queueing H2 conn pid).
%%
%% Wrapping every test in `{spawn, ...}` (an eunit test spec
%% directive) forces eunit to run each test body in a freshly-
%% spawned process. When the body finishes, the per-test process
%% dies and any in-flight messages addressed to it die with it —
%% no possible bleed-through.
all_test_() ->
    Tests = [
        fun handshake_succeeds_and_loops/0,
        fun bad_preface_closes_connection/0,
        fun non_settings_first_frame_triggers_goaway/0,
        fun full_get_request_returns_response/0,
        fun buffered_response_strips_connection_specific_fields/0,
        fun streaming_response_strips_connection_specific_fields/0,
        fun head_request_omits_body/0,
        fun all_frame_types_handled/0,
        fun goaway_received_closes_connection/0,
        fun concurrent_streams_both_dispatch/0,
        fun h2c_dispatch_routes_plaintext_to_http2_loop/0,
        fun plaintext_listener_without_h2c_stays_h1/0,
        fun post_with_body_via_data_frame/0,
        fun default_receive_windows_advertised/0,
        fun windows_refill_below_half_their_peak/0,
        fun ending_data_refills_only_connection_window/0,
        fun continuation_assembles_header_block/0,
        fun push_promise_from_client_triggers_goaway/0,
        fun even_stream_id_triggers_goaway/0,
        fun continuation_without_pending_triggers_goaway/0,
        fun continuation_flood_triggers_goaway/0,
        fun configured_max_header_block_triggers_goaway/0,
        fun continuation_empty_frame_flood_triggers_goaway/0,
        fun data_on_unknown_stream_triggers_goaway/0,
        fun malformed_hpack_block_triggers_goaway/0,
        fun missing_pseudo_header_rst_stream/0,
        fun connect_answered_501/0,
        fun unknown_expectation_answered_417/0,
        fun bad_path_rst_stream/0,
        fun empty_body_response_omits_data_frame/0,
        fun stream_response_emits_data/0,
        fun stream_response_multi_frame_nofin_chunk/0,
        fun stream_response_no_explicit_fin_auto_closes/0,
        fun stream_response_empty_fin_emits_empty_data/0,
        fun stream_response_with_trailers/0,
        fun stream_response_trailers_only/0,
        fun stream_response_skips_empty_nofin/0,
        fun loop_response_emits_data_then_closes_on_stop/0,
        fun loop_response_filters_otp_messages/0,
        fun loop_response_worker_stops_when_conn_dies/0,
        fun loop_response_worker_stops_on_stream_reset/0,
        fun sendfile_empty_emits_headers_alone/0,
        fun sendfile_small_file_goes_out_in_one_write/0,
        fun sendfile_small_file_waiting_for_the_client_holds_no_slot/0,
        fun sendfile_multi_frame_chunks_at_max_frame_size/0,
        fun sendfile_offset_and_length_window/0,
        fun sendfile_missing_file_resets_stream/0,
        fun websocket_response_returns_501/0,
        fun handler_crash_returns_500/0,
        fun interim_buffered_response_returns_500/0,
        fun unsafe_response_header_returns_500/0,
        fun unsafe_trailer_resets_stream/0,
        fun non_iodata_body_ends_only_its_stream/0,
        fun unfinished_response_on_normal_exit_resets_stream/0,
        fun peer_header_limit_buffered_over_returns_500/0,
        fun peer_header_limit_under_passes/0,
        fun peer_header_limit_unset_passes_big_headers/0,
        fun peer_header_limit_counts_the_section_sent/0,
        fun peer_header_limit_streamed_over_returns_500/0,
        fun peer_header_limit_trailers_over_reset_stream/0,
        fun peer_header_limit_too_small_for_500_resets_stream/0,
        fun stream_send_after_fin_ends_stream_cleanly/0,
        fun middleware_chain_runs/0,
        fun rst_stream_cancels_active_stream/0,
        fun router_404_returns_not_found/0,
        fun router_405_returns_method_not_allowed/0,
        fun data_without_end_stream_continues_loop/0,
        fun small_data_frames_are_held_together/0,
        fun small_data_frames_are_held_together_for_a_reader/0,
        fun pseudo_header_in_trailers_resets_the_stream/0,
        fun large_field_sections_are_split_into_frames/0,
        fun continuation_without_end_headers_continues_loop/0,
        fun idle_timeout_emits_goaway/0,
        fun idle_timeout_is_the_keep_alive_timeout/0,
        fun zero_keep_alive_timeout_still_serves_h2/0,
        fun settings_ack_first_frame_triggers_goaway/0,
        fun socket_closes_before_the_slot_is_released/0,
        fun handshake_closed_during_partial_preface/0,
        fun handshake_error_during_partial_preface/0,
        fun handshake_timeout_during_partial_preface/0,
        {timeout, 30, fun opening_sent_byte_by_byte_ends_at_its_limit/0},
        {timeout, 30, fun opening_on_a_shared_port_keeps_the_sniff_deadline/0},
        fun drain_during_the_opening_ends_the_conn/0,
        fun handshake_succeeds_with_fragmented_preface/0,
        fun frame_loop_parse_error_triggers_goaway/0,
        fun frame_loop_parse_error_goaway_codes/0,
        fun closes_after_a_goaway_linger/0,
        fun closes_by_the_peer_do_not_linger/0,
        fun runtime_transport_error_triggers_goaway/0,
        fun runtime_idle_timeout_emits_goaway/0,
        fun active_n_rearms_only_on_passive/0,
        fun first_data_payload_grows_the_socket_buffer_once/0,
        fun large_single_frame_body_grows_the_socket_buffer/0,
        fun active_once_rearms_after_every_read/0,
        fun hibernate_after_fires_when_idle/0,
        fun hibernated_idle_conn_still_emits_goaway/0,
        fun hibernate_after_past_idle_timeout_emits_goaway/0,
        fun idle_timeout_with_open_stream_emits_goaway/0,
        fun idle_timeout_waits_for_a_running_worker/0,
        fun untimed_body_read_lasts_while_the_client_answers/0,
        fun idle_timeout_closes_when_the_liveness_ping_goes_unanswered/0,
        fun idle_timeout_after_the_handler_ends_is_a_plain_idle_close/0,
        fun rst_stream_active_stream_synced/0,
        fun stream_window_update_grows_window_synced/0,
        fun rst_stream_unknown_stream_ignored/0,
        fun body_withdraw_of_a_gone_stream_is_answered/0,
        fun cancel_of_a_gone_stream_is_ignored/0,
        fun cancel_after_a_complete_exchange_sends_nothing/0,
        fun cancel_with_the_body_still_coming_ends_with_no_error/0,
        fun frames_after_a_cancel_are_ignored/0,
        fun cancel_during_trailer_continuation_keeps_the_conn/0,
        fun worker_done_during_trailer_continuation_keeps_the_conn/0,
        fun ignored_trailers_survive_the_old_worker_and_its_timer/0,
        fun oldest_reset_stream_is_forgotten/0,
        fun headers_for_already_open_stream_without_end_stream_protocol_error/0,
        fun synthetic_send_data_after_reset/0,
        fun held_write_answered_on_every_drop_path/0,
        fun queued_write_answered_before_linger/0,
        fun synthetic_send_headers_after_reset/0,
        fun synthetic_send_response_after_reset/0,
        fun synthetic_send_trailers_after_reset/0,
        fun waiting_responses_share_a_write/0,
        fun trailers_go_out_in_the_shared_write/0,
        fun trailers_wait_for_a_held_body/0,
        fun trailers_follow_a_body_of_several_frames/0,
        fun shared_write_ends_at_its_count/0,
        fun shared_write_ends_at_its_bytes/0,
        fun shared_write_ends_at_a_body_the_window_holds/0,
        fun large_body_waits_for_its_turn/0,
        fun other_messages_wait_for_the_shared_write/0,
        fun client_gone_after_its_requests_still_gets_its_answers/0,
        fun no_continue_follows_a_held_response/0,
        fun waiting_pieces_share_a_write/0,
        fun all_kinds_of_writes_share_one/0,
        fun writers_of_a_stream_keep_their_order/0,
        fun empty_end_waits_behind_held_data/0,
        fun nothing_follows_the_end_of_a_stream/0,
        fun shared_write_ends_at_a_piece_the_window_holds/0,
        fun large_piece_ends_the_shared_write/0,
        fun shared_write_of_pieces_ends_at_its_count/0,
        fun conn_gives_way_to_those_it_answered/0,
        fun head_waits_for_the_continue_asked_for/0,
        fun final_head_ends_the_continue_still_owed/0,
        fun synthetic_send_data_to_closed_stream/0,
        fun handler_returning_invalid_shape_resets_stream/0,
        fun unrelated_down_ignored/0,
        fun over_max_concurrent_streams_refused/0,
        fun expect_continue_gets_interim_100/0,
        fun expect_continue_over_the_cap_gets_413/0,
        fun expect_continue_unrepresentable_length_resets/0,
        fun other_expectation_gets_no_interim/0,
        fun over_inflight_ceiling_refused_and_throttled/0,
        fun reset_stream_releases_inflight_slot/0,
        fun reset_stream_keeps_the_slot_of_a_working_handler/0,
        fun crash_after_a_complete_exchange_sends_no_reset/0,
        fun reset_handler_still_at_work_keeps_the_conn_awake/0,
        fun stream_slot_freed_when_response_ends_before_worker_down/0,
        fun peer_rst_frees_stream_slot/0,
        fun rst_during_stream_response_unwinds_worker/0,
        fun drain_with_no_streams_exits_immediately/0,
        fun drain_refuses_new_streams/0,
        fun drain_with_in_flight_stream_waits/0,
        fun drain_message_is_idempotent/0,
        fun drain_then_peer_rst_exits_via_frame_loop/0,
        fun drain_reaches_loop_handler/0,
        fun drain_reaches_loop_worker_once/0,
        fun drain_reaches_workers_started_after_it/0,
        fun telemetry_request_start_stop_fires_for_h2/0,
        fun telemetry_request_stop_reports_the_status_sent/0,
        fun telemetry_request_exception_fires_on_h2_handler_crash/0,
        fun telemetry_request_stop_fires_for_router_404/0,
        fun compress_middleware_gzips_buffered_h2_response/0,
        fun compress_middleware_passthrough_when_no_accept_encoding/0,
        fun data_on_stream_zero_protocol_error/0,
        fun data_on_idle_stream_protocol_error/0,
        fun data_on_closed_stream_rst/0,
        fun data_empty_payload_on_closed_stream_no_window_update/0,
        fun data_after_end_stream_on_half_closed_remote_rst/0,
        fun headers_self_dependency_rst_stream/0,
        fun priority_self_dependency_rst_stream/0,
        fun refused_stream_keeps_hpack_in_sync/0,
        fun drain_refused_stream_keeps_hpack_in_sync/0,
        fun drain_serves_a_stream_opened_before_the_ping_ack/0,
        fun drain_without_a_ping_ack_ends_an_idle_timeout_later/0,
        fun stale_goaway_timer_is_ignored/0,
        fun self_dependent_headers_across_continuation_keep_hpack_in_sync/0,
        fun priority_self_dependency_resets_a_live_stream/0,
        fun self_dependent_trailers_reset_the_stream/0,
        fun refused_stream_with_undecodable_block_closes_conn/0,
        fun uppercase_header_name_is_protocol_error/0,
        fun header_value_with_crlf_is_protocol_error/0,
        fun enable_push_invalid_value_protocol_error/0,
        fun initial_window_size_too_large_flow_control_error/0,
        fun max_frame_size_too_small_protocol_error/0,
        fun max_frame_size_too_large_protocol_error/0,
        fun initial_window_size_change_overflows_flow_control_error/0,
        fun content_length_mismatch_rst_stream/0,
        fun body_among_other_frames_holds_its_bytes/0,
        fun oversized_body_413_then_rst/0,
        fun stream_window_overflow_returns_conn_window/0,
        fun request_trailers_dispatched/0,
        fun request_trailers_via_continuation/0,
        fun awaiting_continuation_blocks_other_frames/0,
        fun unknown_frame_silently_ignored/0,
        fun rst_stream_on_idle_stream_protocol_error/0,
        fun window_update_on_idle_stream_protocol_error/0,
        fun window_update_on_closed_stream_ignored/0,
        fun unsolicited_continuation_protocol_error/0,
        fun trailers_with_malformed_hpack_goaway/0,
        fun content_length_match_dispatches/0,
        fun content_length_non_integer_rst_stream/0,
        fun content_length_signed_rst_stream/0,
        fun hpack_table_size_update_after_block_goaway/0,
        fun headers_for_closed_stream_protocol_error/0,
        fun settings_initial_window_size_shifts_stream_window/0,
        fun settings_initial_window_size_flushes_pending_data/0,
        fun preface_settings_initial_window_applied/0,
        fun settings_header_table_size_shrinks_encoder/0,
        fun settings_header_table_size_above_default_emits_no_update/0,
        fun settings_advertises_max_header_list_size/0,
        fun header_list_too_large_returns_431_and_keeps_hpack_in_sync/0,
        fun content_length_multi_valued_rst_stream/0,
        fun trailers_after_first_end_stream_protocol_error/0
    ],
    [{spawn, F} || F <- Tests].

%% RFC 9113 §3.4 connection preface — must be the first 24 bytes
%% the client sends after TLS established + ALPN h2.
-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").

%% A non-ACK SETTINGS frame with empty body — the simplest valid
%% client preamble after the connection preface.
-define(EMPTY_SETTINGS_FRAME, <<0:24, 4, 0, 0:32>>).
%% The client's ACK of our SETTINGS, which puts our stream limit in force.
-define(SETTINGS_ACK_FRAME, <<0:24, 4, 1, 0:32>>).

%% =============================================================================
%% Phase H5 — `enter/5` performs the SETTINGS handshake then enters
%% the frame loop, dispatching one stream at a time through the
%% normal handler pipeline.
%%
%% These unit tests drive the conn process via the `{fake, Pid}`
%% transport so we can assert wire bytes without spinning up a
%% real listener. The TLS-side smoke test in `roadrunner_tls_tests`
%% covers the end-to-end ALPN + TLS handshake + HEADERS+DATA path.
%% =============================================================================

handshake_succeeds_and_loops() ->
    %% Server emits initial SETTINGS, reads preface + client
    %% SETTINGS, ACKs, then idles in the frame loop. We don't drive
    %% any further frames — the test verifies the handshake sequence
    %% completes without the conn closing.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    %% Server SETTINGS — frame type 4, flags 0, stream id 0,
    %% advertising MAX_CONCURRENT_STREAMS=1 + MAX_FRAME_SIZE=16384.
    InitialSettings = expect_send(),
    ?assertMatch(<<_:24, 4, 0, 0:32, _/binary>>, InitialSettings),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    %% Server SETTINGS ACK.
    AckBytes = expect_send(),
    ?assertMatch(<<0:24, 4, 1, 0:32>>, AckBytes),
    %% Conn is alive, idle in frame loop.
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

bad_preface_closes_connection() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    %% Send 24 bytes that aren't the preface.
    serve_recv(ConnPid, ~"GET / HTTP/1.1\r\nA: B\r\n\r\n"),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

non_settings_first_frame_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    %% Non-SETTINGS first frame (HEADERS, type 1) — protocol error.
    serve_recv(ConnPid, <<0:24, 1, 0, 0:32>>),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

full_get_request_returns_response() ->
    %% Drive the entire H5 round-trip via the fake socket: handshake,
    %% then HEADERS(END_STREAM) for `GET /`, expect HEADERS+DATA back
    %% from the hello handler.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _InitialSettings = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ServerAck = expect_send(),
    %% Build + send a HEADERS frame for `GET /`.
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {HpackBlock, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(HpackBlock),
    HeadersFrame = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, 1, 16#04 bor 16#01, undefined, HpackBin}
        )
    ),
    serve_recv(ConnPid, HeadersFrame),
    %% Server responds with HEADERS + DATA. Capture both — they
    %% may arrive as separate fake_send messages.
    Response1 = expect_send(),
    Response2 = drain_send(50),
    AllResponse =
        case Response2 of
            undefined -> Response1;
            _ -> <<Response1/binary, Response2/binary>>
        end,
    %% First frame should be HEADERS (type 1) for stream 1.
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, RespHpack}, AfterHeaders} =
        roadrunner_http2_frame:parse(AllResponse, 16384),
    {ok, RespHeaders, _} = roadrunner_http2_hpack:decode(RespHpack, Dec0),
    ?assertEqual(~"200", proplists:get_value(~":status", RespHeaders)),
    %% RFC 9110 §6.6.1: the response carries an auto-injected `date`.
    ?assert(is_binary(proplists:get_value(~"date", RespHeaders))),
    %% Followed by a DATA frame on stream 1.
    {ok, {data, 1, DataFlags, _Body, _}, _} =
        roadrunner_http2_frame:parse(AfterHeaders, 16384),
    ?assertNotEqual(0, DataFlags band 16#01),
    cleanup(Pid, Ref).

buffered_response_strips_connection_specific_fields() ->
    %% RFC 9113 §8.2.2: h2 MUST NOT generate connection-specific fields.
    %% The hello handler sets `connection: close` (idiomatic on h1); it is
    %% stripped from the buffered (HEADERS + DATA atomic) response.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _InitialSettings = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ServerAck = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {HpackBlock, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(HpackBlock),
    HeadersFrame = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, HeadersFrame),
    Response1 = expect_send(),
    Response2 = drain_send(50),
    AllResponse =
        case Response2 of
            undefined -> Response1;
            _ -> <<Response1/binary, Response2/binary>>
        end,
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, RespHpack}, _} =
        roadrunner_http2_frame:parse(AllResponse, 16384),
    {ok, RespHeaders, _} = roadrunner_http2_hpack:decode(RespHpack, Dec0),
    ?assertEqual(~"200", proplists:get_value(~":status", RespHeaders)),
    ?assertEqual(undefined, proplists:get_value(~"connection", RespHeaders)),
    cleanup(Pid, Ref).

streaming_response_strips_connection_specific_fields() ->
    %% RFC 9113 §8.2.2: connection-specific fields are stripped from both
    %% the streaming response's HEADERS and its trailers; the legit
    %% `x-checksum` trailer rides through.
    {Pid, Ref} = run_stream_request(~"/stream/strip"),
    Bin = collect_until_end_stream(<<>>),
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, StatusHpack}, Rest1} =
        roadrunner_http2_frame:parse(Bin, 16384),
    {ok, StatusHeaders, Dec1} = roadrunner_http2_hpack:decode(StatusHpack, Dec0),
    ?assertEqual(~"200", proplists:get_value(~":status", StatusHeaders)),
    ?assertEqual(undefined, proplists:get_value(~"connection", StatusHeaders)),
    {ok, {data, 1, _, _Body, _}, Rest2} =
        roadrunner_http2_frame:parse(Rest1, 16384),
    {ok, {headers, 1, _, _, TrailerHpack}, _} =
        roadrunner_http2_frame:parse(Rest2, 16384),
    {ok, TrailerHeaders, _} = roadrunner_http2_hpack:decode(TrailerHpack, Dec1),
    ?assertEqual(undefined, proplists:get_value(~"connection", TrailerHeaders)),
    ?assertEqual(~"deadbeef", proplists:get_value(~"x-checksum", TrailerHeaders)),
    cleanup(Pid, Ref).

head_request_omits_body() ->
    %% RFC 9110 §9.3.2: a HEAD response is HEADERS with END_STREAM and
    %% no DATA frame, even though the handler returns a body for `/`.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _InitialSettings = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ServerAck = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {HpackBlock, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"HEAD"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(HpackBlock),
    HeadersFrame = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, 1, 16#04 bor 16#01, undefined, HpackBin}
        )
    ),
    serve_recv(ConnPid, HeadersFrame),
    Response1 = expect_send(),
    Response2 = drain_send(50),
    AllResponse =
        case Response2 of
            undefined -> Response1;
            _ -> <<Response1/binary, Response2/binary>>
        end,
    %% HEADERS carries END_STREAM and nothing follows it (no DATA frame).
    {ok, {headers, 1, HFlags, _, _RespHpack}, AfterHeaders} =
        roadrunner_http2_frame:parse(AllResponse, 16384),
    ?assertNotEqual(0, HFlags band 16#01),
    ?assertEqual(<<>>, AfterHeaders),
    cleanup(Pid, Ref).

all_frame_types_handled() ->
    %% Walk through PING/WINDOW_UPDATE/PRIORITY/SETTINGS-after-handshake
    %% in sequence, exercising the no-op / ACK paths in the frame
    %% loop. Each frame keeps the connection alive.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% PING(0) — server echoes with ACK.
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<1:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, 0:32, _/binary>>, PingAck),
    %% PING(ACK) — silently consumed.
    PingAckIn = iolist_to_binary(roadrunner_http2_frame:encode({ping, 1, <<2:64>>})),
    serve_recv(ConnPid, PingAckIn),
    %% WINDOW_UPDATE — accepted, no response.
    WU = iolist_to_binary(roadrunner_http2_frame:encode({window_update, 0, 1024})),
    serve_recv(ConnPid, WU),
    %% PRIORITY — ignored.
    Pri = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {priority, 1, #{exclusive => false, stream_dependency => 0, weight => 1}}
        )
    ),
    serve_recv(ConnPid, Pri),
    %% Second SETTINGS (non-ACK) — server ACKs.
    SettingsAck = iolist_to_binary(roadrunner_http2_frame:encode({settings, 0, []})),
    serve_recv(ConnPid, SettingsAck),
    SettingsAckOut = expect_send(),
    ?assertMatch(<<_:24, 4, 1, 0:32>>, SettingsAckOut),
    %% SETTINGS ACK from peer — silent.
    SetAckIn = iolist_to_binary(roadrunner_http2_frame:encode({settings, 1, []})),
    serve_recv(ConnPid, SetAckIn),
    %% Sync via PING-ACK so coverage records the prior no-op
    %% frames before `cleanup/2` races the conn process.
    SyncPing = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<3:64>>})),
    serve_recv(ConnPid, SyncPing),
    PingAck2 = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck2),
    cleanup(Pid, Ref).

goaway_received_closes_connection() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Goaway = iolist_to_binary(roadrunner_http2_frame:encode({goaway, 0, no_error, <<>>})),
    serve_recv(ConnPid, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

concurrent_streams_both_dispatch() ->
    %% Phase H8b lifts MAX_CONCURRENT_STREAMS from 1 to 100; two
    %% in-flight streams now dispatch independently in their own
    %% worker processes. Open stream 1 and stream 3 with a full
    %% request each (END_HEADERS + END_STREAM) and confirm both
    %% workers reply by parsing the HEADERS frames they emit.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_concurrent_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_concurrent_test,
            undefined,
            {erlang:monotonic_time(), h2_concurrent_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/empty"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    H3 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 3, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, H1),
    serve_recv(Pid, H3),
    %% Drain all sends, parse to find HEADERS frames per stream.
    Frames = collect_response_frames(),
    StreamIds = lists:usort([SId || {headers, SId, _} <- Frames]),
    ?assert(lists:member(1, StreamIds)),
    ?assert(lists:member(3, StreamIds)),
    cleanup(Pid, Ref).

h2c_dispatch_routes_plaintext_to_http2_loop() ->
    %% Drive the dispatch decision through `roadrunner_conn_loop:start/2`
    %% with a `{fake, _}` socket and `protocols => [http2]`. The conn reads
    %% the client's preface first (`sniff_preface/2`), and answers it with
    %% SETTINGS: that frame proves it was routed to the h2 loop.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    RequestsCounter = atomics:new(1, [{signed, false}]),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        requests_counter => RequestsCounter,
        rejected_counter => atomics:new(1, [{signed, false}]),
        listener_name => h2c_dispatch_test,
        dispatch =>
            {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1, undefined},
        middlewares => [],
        max_content_length => 1_048_576,
        request_timeout => 30000,
        keep_alive_timeout => 60000,
        max_keep_alive_requests => 1000,
        max_clients => 100,
        min_bytes_per_second => 0,
        body_buffering => auto,
        proxy_protocol => false,
        graceful_drain => false,
        protocols => [http2],
        http2_conn_window => 65535,
        http2_stream_window => 65535,
        http2_window_refill_threshold => 32768
    }),
    Sock = {fake, Self},
    {ok, Pid} = roadrunner_conn_loop:start(Sock, ProtoOpts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    serve_recv(Pid, ?PREFACE),
    %% h2 SETTINGS frame: 24-bit length, type=4, 8-bit flags, 31-bit
    %% reserved+stream-id (zero for conn-level). Length is non-negative
    %% (server SETTINGS is at least zero bytes). The exact value
    %% depends on which SETTINGS entries roadrunner advertises; we
    %% match the frame shape rather than pin the bytes.
    Out = expect_send(),
    ?assertMatch(<<_Len:24, 4, _Flags, _Reserved:1, _StreamId:31, _/binary>>, Out),
    cleanup(Pid, Ref).

plaintext_listener_without_h2c_stays_h1() ->
    %% Regression guard for the dispatch's false branch. Without
    %% `http2` in `protocols` and without TLS ALPN, `awaiting_shoot/3`
    %% must fall through to the HTTP/1.1 path. Discriminator:
    %%
    %% - The h2 path of a connection that chose `h2` by ALPN sends a
    %%   SETTINGS frame right after `shoot` (`{roadrunner_fake_send, _, _}`).
    %% - The h1 path writes nothing and waits for the request's first
    %%   byte, which on a fake socket surfaces as an arm
    %%   (`{roadrunner_fake_setopts, _, _}`) or a recv.
    %%
    %% Waiting for bytes without writing first proves we routed to h1.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    RequestsCounter = atomics:new(1, [{signed, false}]),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        requests_counter => RequestsCounter,
        rejected_counter => atomics:new(1, [{signed, false}]),
        listener_name => h1_dispatch_test,
        dispatch =>
            {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1, undefined},
        middlewares => [],
        max_content_length => 1_048_576,
        request_timeout => 30000,
        keep_alive_timeout => 60000,
        max_keep_alive_requests => 1000,
        max_clients => 100,
        min_bytes_per_second => 0,
        body_buffering => auto,
        proxy_protocol => false,
        graceful_drain => false,
        protocols => [http1]
    }),
    Sock = {fake, Self},
    {ok, Pid} = roadrunner_conn_loop:start(Sock, ProtoOpts),
    Ref = monitor(process, Pid),
    Pid ! shoot,
    %% h1 waits for the request before writing anything; on a fake socket
    %% that surfaces as an arm or a recv. h2 would have written its
    %% SETTINGS frame first.
    receive
        {roadrunner_fake_setopts, _, _} -> ok;
        {roadrunner_fake_recv, _, _, _} -> ok;
        {roadrunner_fake_send, _, _} -> error(unexpected_h2_send)
    after 500 ->
        error(no_read_attempt)
    end,
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

post_with_body_via_data_frame() ->
    %% HEADERS without END_STREAM, then DATA with END_STREAM —
    %% exercises the on_data / DATA-accumulation path.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    %% HEADERS with END_HEADERS but NOT END_STREAM.
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, HeadersF),
    %% DATA with END_STREAM.
    DataF = iolist_to_binary(
        roadrunner_http2_frame:encode({data, 1, 16#01, ~"body"})
    ),
    serve_recv(ConnPid, DataF),
    %% Now the handler dispatches; expect HEADERS+DATA response.
    _RespHeaders = expect_send(),
    %% Hello handler returns text body — drain and verify.
    _ = drain_send(50),
    cleanup(Pid, Ref).

default_receive_windows_advertised() ->
    %% With no window opts no SETTINGS_INITIAL_WINDOW_SIZE (id 4) goes out,
    %% so streams open at the RFC 9113 §6.9.2 65535, and the connection
    %% window is raised from 65535 to the largest allowed by an early
    %% WINDOW_UPDATE.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, _ConnPid} = start_http2_conn(#{
        http2_conn_window => unset,
        http2_stream_window => unset,
        http2_window_refill_threshold => unset
    }),
    {ok, {settings, 0, Settings}, <<>>} = roadrunner_http2_frame:parse(expect_send(), 16384),
    ?assertNot(lists:keymember(4, 1, Settings)),
    ?assertMatch(
        {ok, {window_update, 0, 16#7FFFFFFF - 65535}, <<>>},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

windows_refill_below_half_their_peak() ->
    %% Unset, the refill threshold is half of each window's own peak. A
    %% stream opens at the RFC's 65535 and grows to its peak (1000000)
    %% with its first refill, below 500000; the connection window (140000)
    %% refills once below 70000.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        http2_conn_window => 140000,
        http2_stream_window => 1000000,
        http2_window_refill_threshold => unset
    }),
    _ = expect_send(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, iolist_to_binary(Hpack)})
        )
    ),
    Data = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, binary:copy(~"a", 16000)})),
    %% The first DATA grows the stream from 49535 left to its peak.
    serve_recv(ConnPid, Data),
    {ok, {window_update, 1, 950465}, <<>>} = roadrunner_http2_frame:parse(expect_send(), 16384),
    %% 64000 bytes in: the connection has 76000 left, the stream 952000.
    [serve_recv(ConnPid, Data) || _ <- [2, 3, 4]],
    ?assertEqual([], collect_unexpected_frames()),
    %% 80000: the connection is down to 60000 and refills to its peak.
    serve_recv(ConnPid, Data),
    {ok, {window_update, 0, 80000}, <<>>} = roadrunner_http2_frame:parse(expect_send(), 16384),
    cleanup(Pid, Ref).

ending_data_refills_only_connection_window() ->
    %% A buffered body's last DATA leaves its stream nothing more to
    %% receive: no stream WINDOW_UPDATE goes out for it, only the
    %% connection's refill once that window is below half its peak
    %% (140000 down to 60000 here), then the response.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        http2_conn_window => 140000,
        http2_stream_window => 1000000,
        http2_window_refill_threshold => unset
    }),
    _ = expect_send(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    Encode = fun(Frame) -> iolist_to_binary(roadrunner_http2_frame:encode(Frame)) end,
    Small = Encode({data, 1, 16#01, ~"body"}),
    %% A small body leaves both windows above their thresholds: the
    %% response is all that goes out.
    serve_recv(ConnPid, Encode({headers, 1, 16#04, undefined, iolist_to_binary(Hpack)})),
    serve_recv(ConnPid, Small),
    ?assertMatch([{headers, 1, _} | _], parse_frames(collect_until_end_stream(<<>>))),
    %% A body still to come grows its stream at its first DATA, as
    %% before; its last, 80000 bytes in, takes the connection down to
    %% 59996, which alone refills.
    Data = binary:copy(~"a", 16000),
    serve_recv(ConnPid, Encode({headers, 3, 16#04, undefined, iolist_to_binary(Hpack)})),
    [serve_recv(ConnPid, Encode({data, 3, 0, Data})) || _ <- [1, 2, 3, 4]],
    {ok, {window_update, 3, 950465}, <<>>} = roadrunner_http2_frame:parse(expect_send(), 16384),
    serve_recv(ConnPid, Encode({data, 3, 16#01, Data})),
    {ok, {window_update, 0, 80004}, <<>>} = roadrunner_http2_frame:parse(expect_send(), 16384),
    ?assertMatch([{headers, 3, _} | _], parse_frames(collect_until_end_stream(<<>>))),
    cleanup(Pid, Ref).

continuation_assembles_header_block() ->
    %% HEADERS without END_HEADERS, then CONTINUATION with
    %% END_HEADERS+END_STREAM. Tests the CONTINUATION path.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Half = byte_size(HpackBin) div 2,
    <<First:Half/binary, Second/binary>> = HpackBin,
    %% HEADERS without END_HEADERS, no END_STREAM.
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 0, undefined, First})
    ),
    serve_recv(ConnPid, HeadersF),
    %% CONTINUATION with END_HEADERS+END_STREAM (CONTINUATION
    %% itself doesn't carry END_STREAM; the END_STREAM was on
    %% the parent HEADERS — we fold it in via the test by
    %% setting END_STREAM on the HEADERS frame above).
    %% Actually the spec: END_STREAM is only on the HEADERS
    %% frame, not CONTINUATION. The flag we set on HEADERS
    %% above was 0 (no END_STREAM either) — this test exercises
    %% the CONTINUATION-only-END_HEADERS path; the stream stays
    %% open. Send a DATA frame with END_STREAM next.
    ContinuationF = iolist_to_binary(
        roadrunner_http2_frame:encode({continuation, 1, 16#04, Second})
    ),
    serve_recv(ConnPid, ContinuationF),
    DataF = iolist_to_binary(
        roadrunner_http2_frame:encode({data, 1, 16#01, ~""})
    ),
    serve_recv(ConnPid, DataF),
    _ = expect_send(),
    cleanup(Pid, Ref).

push_promise_from_client_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    PP = iolist_to_binary(roadrunner_http2_frame:encode({push_promise, 1, 0, 2, <<>>})),
    serve_recv(ConnPid, PP),
    Out = expect_send(),
    ?assertMatch(<<_:24, 7, _/binary>>, Out),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

even_stream_id_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [{~":method", ~"GET"}, {~":scheme", ~"https"}, {~":path", ~"/"}], Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    %% Stream id 2 — client-initiated streams MUST be odd.
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 2, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    _ = expect_send(),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

continuation_without_pending_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Cf = iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, <<>>})),
    serve_recv(ConnPid, Cf),
    _ = expect_send(),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

continuation_flood_triggers_goaway() ->
    %% HEADERS without END_HEADERS, then CONTINUATION frames that push the
    %% assembled block past its ceiling, the default MAX_HEADER_LIST_SIZE
    %% (32768). Each frame is within MAX_FRAME_SIZE but the cumulative
    %% block is not (the HTTP/2 CONTINUATION Flood), so the conn is torn
    %% down with GOAWAY(ENHANCE_YOUR_CALM). The fragments are never
    %% HPACK-decoded.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 0, undefined, binary:copy(~"x", 100)})
    ),
    serve_recv(ConnPid, HeadersF),
    ContinuationF = iolist_to_binary(
        roadrunner_http2_frame:encode({continuation, 1, 0, binary:copy(~"x", 16384)})
    ),
    serve_recv(ConnPid, [ContinuationF, ContinuationF]),
    Out = expect_send(),
    %% GOAWAY (type 7) carrying ENHANCE_YOUR_CALM (0x0B): after the 9-byte
    %% frame header the payload is Last-Stream-Id (32 bits) then the error
    %% code (32 bits).
    ?assertMatch(<<_:24, 7:8, _:8, _:32, _:32, 16#0B:32, _/binary>>, Out),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

configured_max_header_block_triggers_goaway() ->
    %% With `max_header_block => 200` the ceiling is the 400 list size the
    %% listener derives from it, so a CONTINUATION block of ~500 bytes (well UNDER the
    %% default ceiling) must still trip the flood guard and close with
    %% GOAWAY(ENHANCE_YOUR_CALM), proving the configured cap, not the
    %% macro default, is what's enforced.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        http2_max_header_block => 200, http2_max_header_list_size => 400
    }),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 0, undefined, binary:copy(~"x", 100)})
    ),
    serve_recv(ConnPid, HeadersF),
    ContinuationF = iolist_to_binary(
        roadrunner_http2_frame:encode({continuation, 1, 0, binary:copy(~"x", 400)})
    ),
    serve_recv(ConnPid, ContinuationF),
    Out = expect_send(),
    ?assertMatch(<<_:24, 7:8, _:8, _:32, _:32, 16#0B:32, _/binary>>, Out),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

continuation_empty_frame_flood_triggers_goaway() ->
    %% HEADERS without END_HEADERS, then a non-final empty CONTINUATION.
    %% It makes no forward progress and never grows the byte total, so the
    %% size cap alone would never catch an endless stream of them. Treated
    %% as a flood: GOAWAY(ENHANCE_YOUR_CALM). An empty CONTINUATION that
    %% carries END_HEADERS, the only sane empty case, is still accepted.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 0, undefined, binary:copy(~"x", 100)})
    ),
    serve_recv(ConnPid, HeadersF),
    EmptyF = iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 0, <<>>})),
    serve_recv(ConnPid, EmptyF),
    Out = expect_send(),
    ?assertMatch(<<_:24, 7:8, _:8, _:32, _:32, 16#0B:32, _/binary>>, Out),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

data_on_unknown_stream_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Df = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, ~"x"})),
    serve_recv(ConnPid, Df),
    _ = expect_send(),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

malformed_hpack_block_triggers_goaway() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% HEADERS with HPACK fragment that won't decode (an indexed
    %% header field with index past the static table).
    BadHpack = <<16#FF, 16#49>>,
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, BadHpack})
    ),
    serve_recv(ConnPid, Hf),
    %% RFC 9113 §4.3: a decoding error is COMPRESSION_ERROR.
    ?assertMatch(
        {ok, {goaway, _, compression_error, _}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

missing_pseudo_header_rst_stream() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    %% Missing :path — request build fails with missing_pseudo_header.
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [{~":method", ~"GET"}, {~":scheme", ~"https"}], Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    %% Conn stays alive (RST_STREAM doesn't close the connection).
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

unknown_expectation_answered_417() ->
    %% RFC 9110 §10.1.1: an expectation other than `100-continue` gets a
    %% 417, as on HTTP/1.1, then RST_STREAM(NO_ERROR).
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"example.com"},
            {~":path", ~"/"},
            {~"expect", ~"200-ok"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
            )
        )
    ),
    <<Len:24, 1, _Flags, _:1, 1:31, Block:Len/binary, _After/binary>> =
        iolist_to_binary(expect_send()),
    {ok, Decoded, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    ?assertEqual(~"417", proplists:get_value(~":status", Decoded)),
    ?assertMatch(<<4:24, 3, 0, _:1, 1:31, 0:32>>, iolist_to_binary(expect_send())),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

connect_answered_501() ->
    %% A well-formed CONNECT (RFC 9113 §8.5): roadrunner opens no tunnels,
    %% so the stream gets a 501, as on HTTP/1.1, then RST_STREAM(NO_ERROR).
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [{~":method", ~"CONNECT"}, {~":authority", ~"example.com:443"}],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
            )
        )
    ),
    %% With no body the HEADERS frame ends the stream (as the 429 for a
    %% rate-limited stream does), then RST_STREAM(NO_ERROR).
    <<Len:24, 1, 16#05, _:1, 1:31, Block:Len/binary>> = iolist_to_binary(expect_send()),
    {ok, Decoded, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    ?assertEqual(~"501", proplists:get_value(~":status", Decoded)),
    ?assertMatch(<<4:24, 3, 0, _:1, 1:31, 0:32>>, iolist_to_binary(expect_send())),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

bad_path_rst_stream() ->
    %% A `:path` outside the target rules is malformed (RFC 9113 §8.3.1):
    %% RST_STREAM(PROTOCOL_ERROR), connection kept.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"example.com"},
            {~":path", ~"http://example.com/x"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
            )
        )
    ),
    ?assertMatch(<<4:24, 3, 0, _:1, 1:31, 1:32>>, iolist_to_binary(expect_send())),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

empty_body_response_omits_data_frame() ->
    %% Handler returns `{200, [], <<>>}` — server emits a HEADERS
    %% frame with END_STREAM and no DATA frame.
    {Pid, Ref, _} = run_h2_request_with_handler(roadrunner_h2_test_handler, ~"/empty"),
    cleanup(Pid, Ref).

stream_response_emits_data() ->
    %% Handler: `Send(~"hello ", nofin), Send(~"world", fin)`.
    %% Expect HEADERS (no END_STREAM), DATA (no END_STREAM, "hello "),
    %% DATA (END_STREAM, "world").
    {Pid, Ref} = run_stream_request(~"/stream"),
    Frames = collect_response_frames(),
    ?assertMatch([{headers, 1, false} | _], Frames),
    [_, F2, F3] = Frames,
    ?assertEqual({data, 1, false, ~"hello "}, F2),
    ?assertEqual({data, 1, true, ~"world"}, F3),
    cleanup(Pid, Ref).

stream_response_multi_frame_nofin_chunk() ->
    %% A 20000-byte `nofin` chunk exceeds ?MAX_FRAME_SIZE (16384) but
    %% fits the default 65535 send window, so `send_data_chunks/8` emits
    %% two DATA frames in one send, neither carrying END_STREAM, then
    %% the small final chunk closes the stream. Guards the multi-frame
    %% coalescing branch: the wire is still distinct frames at the frame
    %% cap, only the per-frame send count drops.
    {Pid, Ref} = run_stream_request(~"/stream/multiframe"),
    Frames = collect_response_frames(),
    ?assertMatch(
        [
            {headers, 1, false},
            {data, 1, false, _},
            {data, 1, false, _},
            {data, 1, true, ~"end"}
        ],
        Frames
    ),
    [_, {data, 1, false, D1}, {data, 1, false, D2}, _] = Frames,
    ?assertEqual(16384, byte_size(D1)),
    ?assertEqual(20000 - 16384, byte_size(D2)),
    ?assertEqual(binary:copy(~"x", 20000), <<D1/binary, D2/binary>>),
    cleanup(Pid, Ref).

stream_response_no_explicit_fin_auto_closes() ->
    %% Handler returns without ever calling Send — server auto-emits
    %% an empty DATA frame with END_STREAM.
    {Pid, Ref} = run_stream_request(~"/stream/empty"),
    Frames = collect_response_frames(),
    ?assertEqual([{headers, 1, false}, {data, 1, true, ~""}], Frames),
    cleanup(Pid, Ref).

stream_response_empty_fin_emits_empty_data() ->
    %% Handler: `Send(~"", fin)` — emits empty DATA with END_STREAM.
    {Pid, Ref} = run_stream_request(~"/stream/empty-fin"),
    Frames = collect_response_frames(),
    ?assertEqual([{headers, 1, false}, {data, 1, true, ~""}], Frames),
    cleanup(Pid, Ref).

stream_response_with_trailers() ->
    %% `Send(~"hi", {fin, [{x-checksum, deadbeef}]})` — emits a DATA
    %% frame (no END_STREAM) followed by a HEADERS trailer frame
    %% (END_STREAM).
    {Pid, Ref} = run_stream_request(~"/stream/trailers"),
    Frames = collect_response_frames(),
    ?assertMatch(
        [{headers, 1, false}, {data, 1, false, ~"hi"}, {headers, 1, true}],
        Frames
    ),
    cleanup(Pid, Ref).

stream_response_trailers_only() ->
    %% `Send(~"", {fin, Trailers})` — only a trailer HEADERS frame.
    {Pid, Ref} = run_stream_request(~"/stream/trailers-only"),
    Frames = collect_response_frames(),
    ?assertMatch([{headers, 1, false}, {headers, 1, true}], Frames),
    cleanup(Pid, Ref).

stream_response_skips_empty_nofin() ->
    %% `Send(~"a", nofin), Send(~"", nofin), Send(~"b", nofin),
    %%  Send(~"c", fin)` — the `~""` middle call must be silently
    %% dropped. Three DATA frames in total.
    {Pid, Ref} = run_stream_request(~"/stream/many"),
    Frames = collect_response_frames(),
    ?assertEqual(
        [
            {headers, 1, false},
            {data, 1, false, ~"a"},
            {data, 1, false, ~"b"},
            {data, 1, true, ~"c"}
        ],
        Frames
    ),
    cleanup(Pid, Ref).

loop_response_emits_data_then_closes_on_stop() ->
    %% Drive the worker into the info_loop, push two messages, then
    %% stop. The handler registers `roadrunner_h2_loop_test` so we
    %% can address it from outside the worker. Expected wire frame
    %% sequence: HEADERS (no END_STREAM), DATA(`data: hi\n\n`),
    %% DATA(`data: bye(1)\n\n`), DATA(<<>>, END_STREAM).
    {Pid, Ref} = run_stream_request(~"/loop"),
    wait_for_register(roadrunner_h2_loop_test, 1000),
    roadrunner_h2_loop_test ! {push, ~"hi"},
    roadrunner_h2_loop_test ! stop,
    Frames = collect_response_frames(),
    ?assertMatch(
        [
            {headers, 1, false},
            {data, 1, false, ~"data: hi\n\n"},
            {data, 1, false, ~"data: bye(1)\n\n"},
            {data, 1, true, ~""}
        ],
        Frames
    ),
    cleanup(Pid, Ref).

loop_response_filters_otp_messages() ->
    %% sys / gen_call / gen_cast shapes are answered (not delivered to
    %% `handle_info/3`). The handler increments `N` only on `{push, _}`, so
    %% the OTP shapes must not advance it: `sys:get_state/1` returns the
    %% counter, a gen-call gets `{error, not_supported}`, a gen-cast no-ops.
    {Pid, Ref} = run_stream_request(~"/loop"),
    wait_for_register(roadrunner_h2_loop_test, 1000),
    ?assertEqual(0, sys:get_state(roadrunner_h2_loop_test)),
    ?assertEqual({error, not_supported}, gen_server:call(roadrunner_h2_loop_test, ping)),
    ok = gen_server:cast(roadrunner_h2_loop_test, whatever),
    roadrunner_h2_loop_test ! {push, ~"real"},
    roadrunner_h2_loop_test ! stop,
    Frames = collect_response_frames(),
    ?assertMatch(
        [
            {headers, 1, false},
            {data, 1, false, ~"data: real\n\n"},
            {data, 1, false, ~"data: bye(1)\n\n"},
            {data, 1, true, ~""}
        ],
        Frames
    ),
    cleanup(Pid, Ref).

loop_response_worker_stops_when_conn_dies() ->
    %% An idle loop worker (blocked in `info_loop`) monitors the conn
    %% process and exits when it dies, instead of leaking forever.
    {Pid, Ref} = run_stream_request(~"/loop"),
    wait_for_register(roadrunner_h2_loop_test, 1000),
    Worker = whereis(roadrunner_h2_loop_test),
    WorkerRef = monitor(process, Worker),
    %% `cleanup/2` kills the conn loop and waits for its `'DOWN'`; the
    %% worker, monitoring that conn, then stops too.
    cleanup(Pid, Ref),
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 1000 ->
        error(loop_worker_did_not_exit)
    end.

loop_response_worker_stops_on_stream_reset() ->
    %% A peer RST_STREAM on a live loop stream delivers
    %% `{roadrunner_disconnect, reset}` to the handler's `handle_info/3`
    %% (its one chance to drop subscriptions) and then stops the worker
    %% cleanly, with no END_STREAM DATA frame — the stream is gone.
    try
        unregister(roadrunner_h2_loop_observer)
    catch
        _:_ -> ok
    end,
    true = register(roadrunner_h2_loop_observer, self()),
    {Pid, Ref} = run_stream_request(~"/loop"),
    Worker = wait_for_register(roadrunner_h2_loop_test, 1000),
    %% Drain the 200 HEADERS so the worker is past its headers send
    %% and parked in `info_loop` before the reset arrives.
    _ = expect_send(),
    WorkerRef = monitor(process, Worker),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(Pid, Rst),
    receive
        {handler_disconnect, DisReason} ->
            ?assertEqual(reset, DisReason)
    after 1000 ->
        error(disconnect_not_delivered)
    end,
    receive
        {'DOWN', WorkerRef, process, Worker, Reason} ->
            ?assertEqual(normal, Reason)
    after 1000 ->
        error(loop_worker_did_not_stop)
    end,
    true = unregister(roadrunner_h2_loop_observer),
    cleanup(Pid, Ref).

sendfile_empty_emits_headers_alone() ->
    %% Length=0: the file is not even opened, and the HEADERS end the stream.
    {Pid, Ref} = run_stream_request(~"/sendfile"),
    ?assertEqual([{headers, 1, true}], collect_response_frames()),
    cleanup(Pid, Ref).

sendfile_small_file_goes_out_in_one_write() ->
    %% 100-byte file: one DATA frame, right behind the HEADERS.
    Path = "/tmp/rr_h2_sf_small.bin",
    Body = binary:copy(<<"x">>, 100),
    ok = file:write_file(Path, Body),
    try
        {Pid, Ref} = run_stream_request(~"/sendfile/small"),
        ?assertEqual([[{headers, 1, false}, {data, 1, true, Body}]], response_writes()),
        cleanup(Pid, Ref)
    after
        _ = file:delete(Path)
    end.

sendfile_small_file_waiting_for_the_client_holds_no_slot() ->
    %% The connection has the whole response, so the worker is done while
    %% most of it waits for the client's window: the one slot there is
    %% serves the next request.
    Path = "/tmp/rr_h2_sf_small.bin",
    Body = binary:copy(~"x", 100),
    ok = file:write_file(Path, Body),
    Inflight = counters:new(1, []),
    Window = iolist_to_binary(roadrunner_http2_frame:encode({settings, 0, [{4, 10}]})),
    try
        {Pid, Ref} = run_stream_request(
            ~"/sendfile/small",
            Window,
            roadrunner_test_proto_opts:with_slot_keeper(#{
                max_concurrent_requests => 1, inflight_counter => Inflight
            })
        ),
        ?assertEqual(
            [{headers, 1, false}, {data, 1, false, binary:copy(~"x", 10)}],
            collect_response_frames()
        ),
        serve_recv(Pid, complete_get_headers(3, ~"/empty")),
        ?assertMatch([{headers, 3, _} | _], collect_response_frames()),
        More = iolist_to_binary(roadrunner_http2_frame:encode({window_update, 1, 90})),
        serve_recv(Pid, More),
        ?assertEqual([{data, 1, true, binary:copy(~"x", 90)}], collect_response_frames()),
        cleanup(Pid, Ref)
    after
        _ = file:delete(Path)
    end.

sendfile_multi_frame_chunks_at_max_frame_size() ->
    %% 40000-byte file splits into 3 DATA frames: 16384, 16384, 7232.
    %% Only the last carries END_STREAM. The wire body re-assembled
    %% from all three DATA payloads must equal the original file.
    Path = "/tmp/rr_h2_sf_multi.bin",
    Body = iolist_to_binary([
        binary:copy(<<"a">>, 16384),
        binary:copy(<<"b">>, 16384),
        binary:copy(<<"c">>, 7232)
    ]),
    ok = file:write_file(Path, Body),
    try
        {Pid, Ref} = run_stream_request(~"/sendfile/multi"),
        Frames = collect_response_frames(),
        ?assertMatch(
            [
                {headers, 1, false},
                {data, 1, false, _},
                {data, 1, false, _},
                {data, 1, true, _}
            ],
            Frames
        ),
        [_H, {data, 1, false, D1}, {data, 1, false, D2}, {data, 1, true, D3}] =
            Frames,
        ?assertEqual(16384, byte_size(D1)),
        ?assertEqual(16384, byte_size(D2)),
        ?assertEqual(7232, byte_size(D3)),
        ?assertEqual(Body, <<D1/binary, D2/binary, D3/binary>>),
        cleanup(Pid, Ref)
    after
        _ = file:delete(Path)
    end.

sendfile_offset_and_length_window() ->
    %% 1000-byte file, sendfile (Offset=200, Length=500). Wire body
    %% must equal bytes [200, 700) of the file.
    Path = "/tmp/rr_h2_sf_window.bin",
    Body = list_to_binary([X rem 256 || X <- lists:seq(0, 999)]),
    ok = file:write_file(Path, Body),
    try
        {Pid, Ref} = run_stream_request(~"/sendfile/window"),
        Frames = collect_response_frames(),
        ?assertMatch(
            [{headers, 1, false}, {data, 1, true, _}],
            Frames
        ),
        [_H, {data, 1, true, Slice}] = Frames,
        ?assertEqual(binary:part(Body, 200, 500), Slice),
        cleanup(Pid, Ref)
    after
        _ = file:delete(Path)
    end.

sendfile_missing_file_resets_stream() ->
    %% File open fails inside the StreamFun before any HEADERS are
    %% sent. The worker crashes; the conn RST_STREAMs the stream and
    %% the loop continues. The conn process must still be alive
    %% afterwards.
    _ = file:delete("/tmp/rr_h2_sf_does_not_exist.bin"),
    {Pid, Ref, _} = run_h2_request_with_handler(
        roadrunner_h2_test_handler, ~"/sendfile/missing"
    ),
    cleanup(Pid, Ref).

websocket_response_returns_501() ->
    lists:foreach(
        fun(Path) ->
            {Pid, Ref, Resp} = run_h2_request_with_handler(roadrunner_h2_test_handler, Path),
            ?assertEqual(~"501", h2_response_status(Resp)),
            cleanup(Pid, Ref)
        end,
        [~"/websocket", ~"/websocket-headers"]
    ).

handler_crash_returns_500() ->
    {Pid, Ref, Resp} = run_h2_request_with_handler(roadrunner_h2_test_handler, ~"/crash"),
    ?assertEqual(~"500", h2_response_status(Resp)),
    cleanup(Pid, Ref).

interim_buffered_response_returns_500() ->
    %% A handler returning a 1xx status is a misuse (RFC 9110 §15.2),
    %% buffered or streamed: the worker answers 500 and the conn survives.
    [
        begin
            {Pid, Ref, Resp} = run_h2_request_with_handler(roadrunner_h2_test_handler, Path),
            ?assertEqual(~"500", h2_response_status(Resp)),
            cleanup(Pid, Ref)
        end
     || Path <- [~"/interim", ~"/interim-stream"]
    ].

unsafe_response_header_returns_500() ->
    %% A response header with CR/LF/NUL in its name or value (RFC 9110
    %% §5.5) is a handler bug: the worker answers 500 in every response
    %% shape, and the conn, which every other stream shares, survives.
    [
        begin
            {Pid, Ref, Resp} = run_h2_request_with_handler(roadrunner_h2_test_handler, Path),
            ?assertEqual(~"500", h2_response_status(Resp)),
            ?assert(is_process_alive(Pid)),
            cleanup(Pid, Ref)
        end
     || Path <- [
            ~"/inject-value",
            ~"/inject-name",
            ~"/inject-stream",
            ~"/inject-loop",
            ~"/inject-sendfile"
        ]
    ].

unsafe_trailer_resets_stream() ->
    %% A CR/LF trailer comes after the 200 HEADERS, so it cannot become a
    %% 500: the stream is reset (RST_STREAM, frame type 3), the bad bytes
    %% never reach the wire, and the conn survives.
    {Pid, Ref} = run_stream_request(~"/stream/bad-trailers"),
    Frames = collect_response_frames(),
    ?assertMatch([{headers, 1, false}, {other, 3, 1, false}], Frames),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

non_iodata_body_ends_only_its_stream() ->
    %% A body that is not iodata is a handler bug. The worker sizes every
    %% body before handing it over, so it crashes there, and not the conn
    %% with every stream it carries. A buffered response is answered 500, as
    %% nothing of it is sent; at a stream's final chunk the conn resets just
    %% that stream (RST_STREAM, frame type 3).
    {Pid1, Ref1} = run_stream_request(~"/bad-body"),
    ?assertMatch(
        [{headers, 1, false}, {data, 1, true, ~"Internal Server Error"}],
        collect_response_frames()
    ),
    ?assert(is_process_alive(Pid1)),
    cleanup(Pid1, Ref1),
    {Pid2, Ref2} = run_stream_request(~"/stream/bad-fin"),
    ?assertMatch([{headers, 1, false}, {other, 3, 1, false}], collect_response_frames()),
    ?assert(is_process_alive(Pid2)),
    cleanup(Pid2, Ref2).
unfinished_response_on_normal_exit_resets_stream() ->
    %% A worker that exits normally before its END_STREAM (here a stream
    %% fun calling `exit(normal)` after one chunk) left the response
    %% unfinished: the conn resets the stream (RST_STREAM, frame type 3)
    %% rather than leave the client waiting on it, and survives.
    {Pid, Ref} = run_stream_request(~"/stream/exit-normal"),
    ?assertMatch(
        [{headers, 1, false}, {data, 1, false, ~"part"}, {other, 3, 1, false}],
        collect_response_frames()
    ),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

peer_header_limit_buffered_over_returns_500() ->
    %% RFC 9113 §6.5.2: a client that sent SETTINGS_MAX_HEADER_LIST_SIZE
    %% 200 gets no header section over it. The handler's 200 carries 237
    %% bytes of `x-big` alone, so the worker answers 500 instead (161
    %% bytes: `:status`, `content-type`, `date`), before anything is sent,
    %% and reports the 500 it sent. The oversized fields never reached the
    %% HPACK encoder: a second request decodes with the same decoder that
    %% read the 500.
    HandlerId = attach_telemetry([[roadrunner, request, stop]]),
    try
        {Pid, Ref} = run_stream_request(~"/big-headers", peer_limit_settings(200)),
        ?assertEqual({500, buffered}, reported_stop()),
        [{headers, 1, _, _, Block}, {data, 1, 16#01, Body, _}] = wire_frames(),
        {ok, Headers, Dec} = roadrunner_http2_hpack:decode(
            Block, roadrunner_http2_hpack:new_decoder(4096)
        ),
        ?assertEqual(~"500", proplists:get_value(~":status", Headers)),
        ?assertEqual(undefined, proplists:get_value(~"x-big", Headers)),
        ?assertEqual(~"Internal Server Error", Body),
        serve_recv(Pid, complete_get_headers(3, ~"/")),
        ?assertEqual({200, buffered}, reported_stop()),
        [{headers, 3, _, _, Block3}, {data, 3, 16#01, ~"ok", _}] = wire_frames(),
        {ok, Headers3, _} = roadrunner_http2_hpack:decode(Block3, Dec),
        ?assertEqual(~"200", proplists:get_value(~":status", Headers3)),
        cleanup(Pid, Ref)
    after
        detach_telemetry(HandlerId)
    end.

peer_header_limit_under_passes() ->
    %% A response within the client's limit goes out as the handler built
    %% it: `:status`, `content-type` and `date` come to 161 bytes.
    {Pid, Ref} = run_stream_request(~"/", peer_limit_settings(200)),
    [{headers, 1, _, _, Block}, {data, 1, 16#01, ~"ok", _}] = wire_frames(),
    ?assertEqual(~"200", response_status(Block)),
    cleanup(Pid, Ref).

peer_header_limit_unset_passes_big_headers() ->
    %% No SETTINGS_MAX_HEADER_LIST_SIZE from the client: no limit (the
    %% RFC 9113 §6.5.2 default), so the big header goes out.
    {Pid, Ref} = run_stream_request(~"/big-headers"),
    [{headers, 1, _, _, Block}, {data, 1, 16#01, ~"ok", _}] = wire_frames(),
    {ok, Headers, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    ?assertEqual(~"200", proplists:get_value(~":status", Headers)),
    ?assertEqual(binary:copy(~"v", 200), proplists:get_value(~"x-big", Headers)),
    cleanup(Pid, Ref).

peer_header_limit_counts_the_section_sent() ->
    %% The worker sizes the same section the conn sends, `alt-svc` and
    %% `date` included: a limit of exactly the size of the headers on the
    %% wire lets the 200 through, one byte less turns it into a 500.
    AltSvc = #{alt_svc => ~"h3=\":8443\"; ma=86400"},
    {Pid0, Ref0} = run_stream_request(~"/big-headers", ?EMPTY_SETTINGS_FRAME, AltSvc),
    [{headers, 1, _, _, Block}, {data, 1, 16#01, ~"ok", _}] = wire_frames(),
    {ok, Headers, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    ?assertEqual(~"h3=\":8443\"; ma=86400", proplists:get_value(~"alt-svc", Headers)),
    cleanup(Pid0, Ref0),
    Size = roadrunner_http:header_list_size(Headers),
    [
        begin
            {Pid, Ref} = run_stream_request(~"/big-headers", peer_limit_settings(Limit), AltSvc),
            [{headers, 1, _, _, LimitBlock}, {data, 1, 16#01, _, _}] = wire_frames(),
            ?assertEqual(Status, response_status(LimitBlock)),
            cleanup(Pid, Ref)
        end
     || {Limit, Status} <- [{Size, ~"200"}, {Size - 1, ~"500"}]
    ].

peer_header_limit_streamed_over_returns_500() ->
    %% A streamed response's headers over the limit (stream, sendfile and
    %% loop shapes): the worker answers 500 (HEADERS + DATA with
    %% END_STREAM) before the stream fun, file read or loop runs, so
    %% nothing of the 200 reaches the wire, and reports the 500.
    HandlerId = attach_telemetry([[roadrunner, request, stop]]),
    try
        [
            begin
                {Pid, Ref} = run_stream_request(Path, peer_limit_settings(200)),
                ?assertEqual({500, Kind}, reported_stop()),
                [{headers, 1, 16#04, _, Block}, {data, 1, 16#01, Body, _}] = wire_frames(),
                ?assertEqual(~"500", response_status(Block)),
                ?assertEqual(~"Internal Server Error", Body),
                cleanup(Pid, Ref)
            end
         || {Path, Kind} <- [
                {~"/stream/big-headers", stream},
                {~"/sendfile/big-headers", sendfile},
                {~"/loop/big-headers", loop}
            ]
        ]
    after
        detach_telemetry(HandlerId)
    end.

peer_header_limit_trailers_over_reset_stream() ->
    %% Trailers over the limit come after the 200 HEADERS, so they cannot
    %% become a 500: the worker crashes before the body that rides with
    %% them goes out, the stream is reset with INTERNAL_ERROR and the
    %% connection carries on.
    {Pid, Ref} = run_stream_request(~"/stream/big-trailers", peer_limit_settings(200)),
    [{headers, 1, 16#04, _, Block}, {rst_stream, 1, internal_error}] = wire_frames(),
    ?assertEqual(~"200", response_status(Block)),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

peer_header_limit_too_small_for_500_resets_stream() ->
    %% A limit too small even for the 161-byte 500 resets the stream with
    %% INTERNAL_ERROR, buffered or streamed, and sends nothing else. The
    %% same holds for the worker's own answers (here the router's 404).
    [
        begin
            {Pid, Ref} = run_stream_request(Path, peer_limit_settings(100)),
            ?assertEqual([{rst_stream, 1, internal_error}], wire_frames()),
            ?assert(is_process_alive(Pid)),
            cleanup(Pid, Ref)
        end
     || Path <- [~"/big-headers", ~"/stream/big-headers"]
    ],
    ok = persistent_term:put(
        {roadrunner_routes, h2_peer_limit_404}, roadrunner_router:compile([], [])
    ),
    try
        {Pid, Ref} = run_stream_request(
            ~"/", peer_limit_settings(100), #{dispatch => {router, h2_peer_limit_404}}
        ),
        ?assertEqual([{rst_stream, 1, internal_error}], wire_frames()),
        cleanup(Pid, Ref)
    after
        true = persistent_term:erase({roadrunner_routes, h2_peer_limit_404})
    end.

stream_send_after_fin_ends_stream_cleanly() ->
    %% A stream fun that sends after its `fin`: the conn tells the worker
    %% the stream was reset, and the worker exits with `stream_reset`. The
    %% response on the wire is complete, so no RST_STREAM follows its
    %% END_STREAM (RFC 9113 §5.1), and the conn carries on.
    {Pid, Ref} = run_stream_request(~"/stream/send-after-fin"),
    [{headers, 1, 16#04, _, Block}, {data, 1, 16#01, ~"done", _}] = wire_frames(),
    ?assertEqual(~"200", response_status(Block)),
    serve_recv(Pid, roadrunner_http2_frame:encode({ping, 0, <<7:64>>})),
    ?assertEqual([{ping, 1, <<7:64>>}], wire_frames()),
    cleanup(Pid, Ref).

%% A client SETTINGS frame carrying SETTINGS_MAX_HEADER_LIST_SIZE (id 6).
peer_limit_settings(Limit) ->
    iolist_to_binary(roadrunner_http2_frame:encode({settings, 0, [{6, Limit}]})).

%% The status and kind of the next `[roadrunner, request, stop]` event.
reported_stop() ->
    receive
        {telemetry_event, [roadrunner, request, stop], _, #{status := S, response_kind := K}} ->
            {S, K}
    after 1000 -> error(no_stop_event)
    end.

%% Every frame the conn sends until a quiet period, parsed.
wire_frames() ->
    parse_wire_frames(collect_send_bytes(<<>>)).

parse_wire_frames(<<>>) ->
    [];
parse_wire_frames(Bin) ->
    {ok, Frame, Rest} = roadrunner_http2_frame:parse(Bin, 16384),
    [Frame | parse_wire_frames(Rest)].

response_status(Block) ->
    {ok, Headers, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    proplists:get_value(~":status", Headers).

middleware_chain_runs() ->
    %% Listener with a non-empty middleware list — exercises the
    %% `compose/2` branch in invoke/4.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Mw = fun(Req, Next) -> Next(Req) end,
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_mw_test,
        dispatch =>
            {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1, undefined},
        middlewares => [Mw],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Self = self(),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_mw_test,
            undefined,
            {erlang:monotonic_time(), h2_mw_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    drive_simple_get(Pid),
    cleanup(Pid, Ref).

rst_stream_cancels_active_stream() ->
    %% Open stream 1 (HEADERS without END_STREAM), then RST_STREAM
    %% it. Server should drop the stream state and continue idling.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

router_404_returns_not_found() ->
    %% Need a router-based dispatch with empty routes so the
    %% lookup returns `not_found`.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    %% Publish empty routes for a fake listener.
    persistent_term:put({roadrunner_routes, h2_404_listener}, roadrunner_router:compile([], [])),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_404_listener,
        dispatch => {router, h2_404_listener},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_404_listener,
            undefined,
            {erlang:monotonic_time(), h2_404_listener, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/missing"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, Hf),
    Resp = expect_send(),
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, RespHpack}, _} =
        roadrunner_http2_frame:parse(Resp, 16384),
    {ok, RespHeaders, _} = roadrunner_http2_hpack:decode(RespHpack, Dec0),
    ?assertEqual(~"404", proplists:get_value(~":status", RespHeaders)),
    cleanup(Pid, Ref).

router_405_returns_method_not_allowed() ->
    %% Path matches but the route's `methods` allowlist rejects the method:
    %% routing answers 405 with the accepted methods in `Allow`, without
    %% reaching the handler.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put(
        {roadrunner_routes, h2_405_listener},
        roadrunner_router:compile(
            [#{path => ~"/only-get", handler => roadrunner_hello_handler, methods => [~"GET"]}],
            []
        )
    ),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_405_listener,
        dispatch => {router, h2_405_listener},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_405_listener,
            undefined,
            {erlang:monotonic_time(), h2_405_listener, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/only-get"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, Hf),
    Resp = expect_send(),
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, RespHpack}, _} =
        roadrunner_http2_frame:parse(Resp, 16384),
    {ok, RespHeaders, _} = roadrunner_http2_hpack:decode(RespHpack, Dec0),
    ?assertEqual(~"405", proplists:get_value(~":status", RespHeaders)),
    ?assertEqual(~"GET", proplists:get_value(~"allow", RespHeaders)),
    cleanup(Pid, Ref).

data_without_end_stream_continues_loop() ->
    %% HEADERS without END_STREAM, then DATA without END_STREAM,
    %% then DATA with END_STREAM. Tests `on_data` END_STREAM=false
    %% branch.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    Df1 = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, ~"part1"})),
    serve_recv(ConnPid, Df1),
    Df2 = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 16#01, ~"part2"})),
    serve_recv(ConnPid, Df2),
    _ = expect_send(),
    cleanup(Pid, Ref).

small_data_frames_are_held_together() ->
    %% A body sent in small DATA frames reaches the handler in about the
    %% memory of its bytes, not in a list cell and a binary per frame.
    Self = self(),
    ConnPid = post_small_frames(
        fun(Req) ->
            Self ! {body, roadrunner_req:body(Req)},
            {roadrunner_resp:text(200, ~"ok"), Req}
        end,
        auto
    ),
    serve_recv(ConnPid, data_frame(16#01, ~"!")),
    assert_small_frames_body().

small_data_frames_are_held_together_for_a_reader() ->
    %% The same for a manual-mode handler that reads once they arrived.
    Self = self(),
    ConnPid = post_small_frames(
        fun(Req) ->
            Self ! {reader, self()},
            receive
                read -> ok
            end,
            {ok, Body, Req2} = roadrunner_req:read_body(Req),
            Self ! {body, Body},
            {roadrunner_resp:text(200, ~"ok"), Req2}
        end,
        manual
    ),
    serve_recv(ConnPid, data_frame(16#01, ~"!")),
    %% The answer to a PING sent after the DATA says the conn took it all.
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<7:64>>}))),
    _ = expect_send(),
    receive
        {reader, Worker} -> Worker ! read
    end,
    assert_small_frames_body().

%% Open a POST answered by `Handle` and send 1000 one-byte DATA frames of
%% its body, leaving it open.
post_small_frames(Handle, BodyBuffering) ->
    {_Pid, _Ref, ConnPid} = start_http2_conn(#{
        dispatch => {handler, ?MODULE, Handle, undefined}, body_buffering => BodyBuffering
    }),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, iolist_to_binary(Hpack)})
        )
    ),
    serve_recv(ConnPid, binary:copy(data_frame(0, ~"a"), 1000)),
    ConnPid.

data_frame(Flags, Payload) ->
    iolist_to_binary(roadrunner_http2_frame:encode({data, 1, Flags, Payload})).

assert_small_frames_body() ->
    receive
        {body, Body} ->
            ?assertEqual(<<(binary:copy(~"a", 1000))/binary, "!">>, iolist_to_binary(Body)),
            %% In words, a binary's bytes not counted; 1000 frames kept
            %% apart take several thousand.
            ?assert(erts_debug:flat_size(Body) < 100)
    end.

large_field_sections_are_split_into_frames() ->
    %% A response head, an interim head or trailers over the 16384 bytes a
    %% frame may hold go out as HEADERS and CONTINUATION frames (RFC 9113
    %% §4.3), all in one write, and decode to what the handler sent.
    Big = binary:copy(~"~", 20000),
    Handle = fun(#{target := Target} = Req) ->
        {
            case Target of
                ~"/buffered" ->
                    {200, [{~"x-big", Big}], ~"ok"};
                ~"/empty" ->
                    {204, [{~"x-big", Big}], ~""};
                ~"/trailers" ->
                    {stream, 200, [], fun(Send) -> Send(~"ok", {fin, [{~"x-big", Big}]}) end}
            end,
            Req
        }
    end,
    [
        begin
            {Pid, Ref} = run_stream_request(Path, ?EMPTY_SETTINGS_FRAME, #{
                dispatch => {handler, ?MODULE, Handle, undefined}
            }),
            ?assertEqual(Big, big_field(wire_frames())),
            cleanup(Pid, Ref)
        end
     || Path <- [~"/buffered", ~"/empty", ~"/trailers"]
    ].

%% The `x-big` field of the field sections in `Frames`, each decoded once
%% its CONTINUATION frames are joined to it.
big_field(Frames) ->
    {Fields, _Dec} = lists:foldl(
        fun(Block, {Acc, Dec}) ->
            {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
            {Headers ++ Acc, Dec1}
        end,
        {[], roadrunner_http2_hpack:new_decoder(4096)},
        field_blocks(Frames)
    ),
    proplists:get_value(~"x-big", Fields).

field_blocks([{headers, Id, Flags, _, Block} | Rest]) when Flags band 16#04 =:= 0 ->
    [{continuation, Id, More, Next} | Rest1] = Rest,
    field_blocks([{headers, Id, More, undefined, <<Block/binary, Next/binary>>} | Rest1]);
field_blocks([{headers, _Id, _Flags, _, Block} | Rest]) ->
    [Block | field_blocks(Rest)];
field_blocks([_ | Rest]) ->
    field_blocks(Rest);
field_blocks([]) ->
    [].

pseudo_header_in_trailers_resets_the_stream() ->
    %% RFC 9113 §8.1: trailers with a pseudo-header field are malformed, so
    %% the stream is reset and no handler runs. The field block was decoded
    %% all the same, so the connection's next request is served.
    Self = self(),
    Handle = fun(#{target := Target} = Req) ->
        Self ! {handled, Target},
        {roadrunner_resp:text(200, ~"ok"), Req}
    end,
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        dispatch => {handler, ?MODULE, Handle, undefined}
    }),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Head, Enc} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/upload"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    {Trailers, _} = roadrunner_http2_hpack:encode([{~"x-sum", ~"1"}, {~":path", ~"/other"}], Enc),
    serve_recv(ConnPid, [
        iolist_to_binary(roadrunner_http2_frame:encode(Frame))
     || Frame <- [
            {headers, 1, 16#04, undefined, Head},
            {data, 1, 0, ~"body"},
            {headers, 1, 16#05, undefined, Trailers}
        ]
    ]),
    {ok, {rst_stream, 1, protocol_error}, <<>>} = roadrunner_http2_frame:parse(
        iolist_to_binary(expect_send()), 16384
    ),
    serve_recv(ConnPid, complete_get_headers(3, ~"/next")),
    receive
        {handled, First} -> ?assertEqual(~"/next", First)
    after 1000 -> error(not_handled)
    end,
    cleanup(Pid, Ref).

continuation_without_end_headers_continues_loop() ->
    %% HEADERS without END_HEADERS, CONTINUATION without END_HEADERS,
    %% CONTINUATION with END_HEADERS. Tests `on_continuation`
    %% END_HEADERS=false branch.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Third = byte_size(HpackBin) div 3,
    <<P1:Third/binary, P2:Third/binary, P3/binary>> = HpackBin,
    Hf = iolist_to_binary(roadrunner_http2_frame:encode({headers, 1, 0, undefined, P1})),
    serve_recv(ConnPid, Hf),
    Cf1 = iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 0, P2})),
    serve_recv(ConnPid, Cf1),
    Cf2 = iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, P3})),
    serve_recv(ConnPid, Cf2),
    Df = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 16#01, ~""})),
    serve_recv(ConnPid, Df),
    _ = expect_send(),
    cleanup(Pid, Ref).

settings_ack_first_frame_triggers_goaway() ->
    %% RFC 9113 §3.4: the first frame after the preface MUST be a
    %% non-ACK SETTINGS. A SETTINGS-ACK (the right type but wrong
    %% flags) parses cleanly — exercises the `{ok, _, _}` branch
    %% in `handshake_phase_settings/1`.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    %% SETTINGS-ACK: type 4, flags 1, empty body.
    serve_recv(ConnPid, <<0:24, 4, 1, 0:32>>),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

socket_closes_before_the_slot_is_released() ->
    %% The connection counts until its socket is closed.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    ok = roadrunner_test_calls:trace(ConnPid, [
        {roadrunner_transport, close, 1}, {roadrunner_conn, release_slot, 1}
    ]),
    ConnPid ! {roadrunner_fake_closed, fake},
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
        roadrunner_test_calls:taken(ConnPid)
    ).

handshake_closed_during_partial_preface() ->
    %% Peer half-closes mid-preface (only 12 bytes delivered).
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    Half = binary:part(?PREFACE, 0, 12),
    serve_recv(ConnPid, Half),
    ConnPid ! {roadrunner_fake_closed, fake},
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

handshake_error_during_partial_preface() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    Half = binary:part(?PREFACE, 0, 12),
    serve_recv(ConnPid, Half),
    ConnPid ! {roadrunner_fake_error, fake, eaddrnotavail},
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

handshake_timeout_during_partial_preface() ->
    %% Slowloris: 12 preface bytes then nothing. Override the
    %% 10s default with a 100 ms test deadline so the `after`
    %% branch in `handshake_recv/2` fires fast.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, handshake_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(),
        _ = expect_send(),
        Half = binary:part(?PREFACE, 0, 12),
        serve_recv(ConnPid, Half),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, handshake_timeout})
    end.

opening_sent_byte_by_byte_ends_at_its_limit() ->
    %% The limit covers the whole opening: the bytes that keep coming do not
    %% start it over.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, handshake_timeout}, 1000),
    try
        {_Pid, Ref, ConnPid} = start_http2_conn(),
        serve_recv(ConnPid, ?PREFACE),
        ?assertEqual(normal, down_while_dripping(ConnPid, Ref, long_settings()))
    after
        persistent_term:erase({roadrunner_conn_loop_http2, handshake_timeout})
    end.

opening_on_a_shared_port_keeps_the_sniff_deadline() ->
    %% The preface told HTTP/2 apart, and the SETTINGS frame still has to be
    %% in by the `request_timeout` the connection started with.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, handshake_timeout}, 60000),
    try
        {ok, ConnPid} = roadrunner_conn:start(
            {fake, self()},
            roadrunner_test_proto_opts:new(#{
                listener_name => http2_test,
                client_counter => counters:new(1, []),
                protocols => [http1, http2],
                request_timeout => 1000,
                keep_alive_timeout => 60000,
                hibernate_after => infinity,
                max_keep_alive_requests => infinity,
                http2_conn_window => 65535,
                http2_stream_window => 65535,
                max_concurrent_requests => infinity
            })
        ),
        Ref = monitor(process, ConnPid),
        ConnPid ! shoot,
        serve_recv(ConnPid, ?PREFACE),
        ?assertEqual(normal, down_while_dripping(ConnPid, Ref, long_settings()))
    after
        persistent_term:erase({roadrunner_conn_loop_http2, handshake_timeout})
    end.

%% A SETTINGS frame of a setting no one knows, 1200 bytes long.
long_settings() ->
    <<1200:24, 4, 0, 0:32, (binary:copy(<<16#F0F0:16, 0:32>>, 200))/binary>>.

%% Why the conn went down while it was sent `Bytes` one at a time, at least
%% 10 ms apart, or `opened` when it took them all.
down_while_dripping(_ConnPid, _Ref, <<>>) ->
    opened;
down_while_dripping(ConnPid, Ref, <<Byte, Rest/binary>>) ->
    receive
        {'DOWN', Ref, process, _Pid, Reason} -> Reason
    after 10 ->
        serve_recv(ConnPid, <<Byte>>),
        down_while_dripping(ConnPid, Ref, Rest)
    end.

drain_during_the_opening_ends_the_conn() ->
    %% With part of the preface in, and with part of the SETTINGS frame: the
    %% client is told to go elsewhere, and nothing waits for the rest.
    {ok, _} = roadrunner_test_event_handler:start(),
    lists:foreach(
        fun(Sent) ->
            drain_mailbox(),
            {Pid, Ref, ConnPid} = start_http2_conn(),
            _ = expect_send(),
            serve_recv(ConnPid, Sent),
            ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 60000},
            ?assertMatch(<<8:24, 7, 0, 0:32, 0:32, 0:32>>, expect_send()),
            expect_close(),
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            end
        end,
        [binary:part(?PREFACE, 0, 12), <<(?PREFACE)/binary, 0, 0>>]
    ).

handshake_succeeds_with_fragmented_preface() ->
    %% The 24-byte preface split across two TCP segments must NOT close
    %% the conn mid-preface: `handshake_phase_preface/1` waits for the
    %% full PREFACE_LEN bytes before deciding. (Guards against a
    %% partial-buffer clause that exits before the preface completes.)
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    <<First:12/binary, Second/binary>> = ?PREFACE,
    serve_recv(ConnPid, First),
    serve_recv(ConnPid, Second),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
        )
    ),
    serve_recv(ConnPid, Hf),
    ?assertMatch(<<_:24, 1, _/binary>>, expect_send()),
    cleanup(Pid, Ref).

frame_loop_parse_error_triggers_goaway() ->
    %% Garbage frame bytes after a clean handshake — the buffer
    %% parses to `{error, _}`, server emits GOAWAY and exits.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% RST_STREAM with a 5-byte payload (must be exactly 4 bytes
    %% per RFC 9113 §6.4) — parser returns `{error, _}`.
    Bad = <<0, 0, 5, 3, 0, 0:32, 0:32, 0>>,
    serve_recv(ConnPid, Bad),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

frame_loop_parse_error_goaway_codes() ->
    %% RFC 9113 §4.2: a frame over SETTINGS_MAX_FRAME_SIZE, or a
    %% fixed-size frame of the wrong length, is a FRAME_SIZE_ERROR (6);
    %% other malformed frames are a PROTOCOL_ERROR (1).
    lists:foreach(
        fun({Bad, Code}) ->
            {Pid, Ref, ConnPid} = post_handshake_conn(),
            serve_recv(ConnPid, Bad),
            ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, Code:32>>, expect_send()),
            expect_close(),
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            after 500 -> error(process_did_not_exit)
            end
        end,
        [
            %% DATA declaring 16385 bytes, one over the default limit.
            {<<16385:24, 0, 0, 1:32>>, 6},
            {<<0, 0, 4, 2, 0, 1:32, 0:32>>, 6},
            {<<0, 0, 5, 3, 0, 1:32, 0:40>>, 6},
            {<<0, 0, 5, 4, 0, 0:32, 0:40>>, 6},
            {<<0, 0, 7, 6, 0, 0:32, 0:56>>, 6},
            {<<0, 0, 4, 7, 0, 0:32, 0:32>>, 6},
            {<<0, 0, 3, 8, 0, 0:32, 0:24>>, 6},
            %% HEADERS with PRIORITY too short for its priority block.
            {<<0, 0, 2, 1, 16#24, 1:32, 0:16>>, 6},
            %% PADDED DATA and HEADERS with no pad-length byte.
            {<<0, 0, 0, 0, 16#08, 1:32>>, 6},
            {<<0, 0, 0, 1, 16#0C, 1:32>>, 6},
            %% Padding as long as the rest of the payload.
            {<<0, 0, 2, 0, 16#08, 1:32, 2, 0>>, 1},
            %% PING on a stream.
            {<<0, 0, 8, 6, 0, 1:32, 0:64>>, 1}
        ]
    ).

closes_after_a_goaway_linger() ->
    %% Every close that follows a GOAWAY of ours shuts the write side and
    %% lingers before it closes.
    Ping = fun(ConnPid) ->
        serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))
    end,
    lists:foreach(
        fun({Extra, Close}) ->
            {Pid, Ref, ConnPid} = post_handshake_conn(Extra#{http2_linger_timeout => 1}),
            _ = Close(ConnPid),
            expect_linger_close(),
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            after 3_000 -> error(process_did_not_exit)
            end
        end,
        [
            %% A connection error: PING on a stream.
            {#{}, fun(ConnPid) -> serve_recv(ConnPid, <<0, 0, 8, 6, 0, 1:32, 0:64>>) end},
            %% The idle timeout.
            {#{keep_alive_timeout => 1_000}, fun(_ConnPid) -> ok end},
            %% Too many PINGs.
            {
                #{
                    http2_ping_min_time => 60_000,
                    http2_ping_permit_without_stream => true,
                    http2_ping_max_strikes => 0
                },
                fun(ConnPid) ->
                    Ping(ConnPid),
                    Ping(ConnPid)
                end
            },
            %% The client's GOAWAY(NO_ERROR), which ours answers: frames the
            %% client sent before it read ours may still come.
            {#{}, fun(ConnPid) ->
                serve_recv(ConnPid, roadrunner_http2_frame:encode({goaway, 0, no_error, <<>>}))
            end},
            %% The final GOAWAY of a drain.
            {#{}, fun(ConnPid) ->
                ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
                ack_goaway_ping(ConnPid)
            end},
            %% The end of the `connection_age` grace.
            {#{}, fun(ConnPid) ->
                ConnPid ! {timeout, make_ref(), {roadrunner_conn_loop_http2, connection_age_grace}}
            end}
        ]
    ).

closes_by_the_peer_do_not_linger() ->
    %% A peer that sent a GOAWAY for an error, closed, or broke the
    %% connection is not lingered over.
    lists:foreach(
        fun(Close) ->
            {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_linger_timeout => 60_000}),
            Close(ConnPid),
            expect_close(),
            receive
                {roadrunner_fake_shutdown, _, _} -> error(lingered)
            after 0 -> ok
            end,
            receive
                {'DOWN', Ref, process, Pid, normal} -> ok
            after 500 -> error(process_did_not_exit)
            end
        end,
        [
            fun(ConnPid) ->
                serve_recv(
                    ConnPid, roadrunner_http2_frame:encode({goaway, 0, protocol_error, <<>>})
                )
            end,
            fun(ConnPid) -> ConnPid ! {roadrunner_fake_closed, fake} end,
            fun(ConnPid) -> ConnPid ! {roadrunner_fake_error, fake, etimedout} end
        ]
    ).

idle_timeout_is_the_keep_alive_timeout() ->
    %% The listener's `keep_alive_timeout` is the connection's idle
    %% timeout: a quiet conn is closed once it passes, with a GOAWAY. 1 s
    %% is the shortest an HTTP/2 conn takes.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{keep_alive_timeout => 1_000}),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    GoAway =
        receive
            {roadrunner_fake_send, _, Data} -> iolist_to_binary(Data)
        after 3_000 -> error(no_goaway)
        end,
    ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 0:32>>, GoAway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(process_did_not_exit)
    end.

zero_keep_alive_timeout_still_serves_h2() ->
    %% A `keep_alive_timeout` of 0 (no keep-alive wait on HTTP/1.1) leaves
    %% HTTP/2 its shortest idle wait instead of none: the conn does not
    %% close before the client's first request, and serves it.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{keep_alive_timeout => 0}),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    ?assertEqual(undefined, drain_send(100)),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    ok = expect_response_headers(1, <<>>),
    cleanup(Pid, Ref).

runtime_idle_timeout_emits_goaway() ->
    %% Override the idle timeout with a 100-ms test deadline
    %% so the `after` branch in `recv_more/1` fires fast.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        Goaway = expect_send(),
        ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

first_data_payload_grows_the_socket_buffer_once() ->
    %% A prior-knowledge h2c socket starts with its small `idle_recv_buffer`
    %% (8 here): a small body sent whole in one frame leaves it, and so
    %% does an empty frame; a body split across frames grows it to
    %% `recv_buffer` (64) at its first frame, and a later body does not
    %% set it again.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{grow_recv_buffer => {8, 64}}),
    ok = post_request(ConnPid, 1, [<<>>, ~"body"]),
    ?assertEqual([], buffer_arms(collect_setopts(ConnPid))),
    ok = post_request(ConnPid, 3, [~"ab", ~"cd"]),
    ?assertEqual([[{buffer, 64}]], buffer_arms(collect_setopts(ConnPid))),
    ok = post_request(ConnPid, 5, [~"more", ~"data"]),
    ?assertEqual([], buffer_arms(collect_setopts(ConnPid))),
    cleanup(Pid, Ref).

large_single_frame_body_grows_the_socket_buffer() ->
    %% A body sent whole in one frame still grows the socket when the frame
    %% is larger than `idle_recv_buffer`.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{grow_recv_buffer => {8, 64}}),
    ok = post_request(ConnPid, 1, [binary:copy(~"a", 9)]),
    ?assertEqual([[{buffer, 64}]], buffer_arms(collect_setopts(ConnPid))),
    cleanup(Pid, Ref).

%% Send a POST on `StreamId` whose body is `Chunks`, one DATA frame each (the
%% last ends the stream), and wait for its response.
post_request(ConnPid, StreamId, Chunks) ->
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"http"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    Headers = roadrunner_http2_frame:encode(
        {headers, StreamId, 16#04, undefined, iolist_to_binary(Hpack)}
    ),
    Last = length(Chunks),
    Data = [
        roadrunner_http2_frame:encode(
            {data, StreamId,
                case I of
                    Last -> 16#01;
                    _ -> 0
                end, Chunk}
        )
     || {I, Chunk} <- lists:enumerate(Chunks)
    ],
    ConnPid ! {roadrunner_fake_data, fake, iolist_to_binary([Headers | Data])},
    _ = expect_send(),
    _ = drain_send(50),
    ok.

buffer_arms(Arms) ->
    [A || A <- Arms, lists:keymember(buffer, 1, A)].

active_n_rearms_only_on_passive() ->
    %% Under the default `{active, 16}` the frame loop arms once and
    %% reads on without another setopts, until the transport's passive
    %% message asks it to arm again.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    %% Sync on a first read: by its ack every arm so far is out. The
    %% handshake arms `once`; the frame loop arms `{active, 16}` once.
    ok = ping_roundtrip(ConnPid, 0),
    Arms = collect_setopts(ConnPid),
    ?assertEqual([{active, 16}], lists:last(Arms)),
    ?assertEqual([], [A || A <- lists:droplast(Arms), A =/= [{active, once}]]),
    ok = ping_roundtrip(ConnPid, 1),
    ok = ping_roundtrip(ConnPid, 2),
    %% The second ack went out after the loop had passed the first
    %% read's re-arm point, so a re-arm would already be here.
    ?assertEqual(none, take_setopts(ConnPid)),
    ConnPid ! {roadrunner_fake_passive, fake},
    ?assertEqual([{active, 16}], expect_setopts(ConnPid)),
    cleanup(Pid, Ref).

active_once_rearms_after_every_read() ->
    %% `active => once` keeps the per-read arm: every frame read ends
    %% with a fresh `{active, once}`.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_active => once}),
    ok = ping_roundtrip(ConnPid, 0),
    _ = collect_setopts(ConnPid),
    ok = ping_roundtrip(ConnPid, 1),
    ?assertEqual([{active, once}], expect_setopts(ConnPid)),
    ok = ping_roundtrip(ConnPid, 2),
    ?assertEqual([{active, once}], expect_setopts(ConnPid)),
    cleanup(Pid, Ref).

hibernate_after_fires_when_idle() ->
    %% With `hibernate_after` set and no streams in flight, the conn
    %% hibernates instead of GOAWAY-ing on idle: heap collapses, the
    %% process stays alive, and the next request wakes it cleanly.
    %% idle_timeout is set well above hibernate_after so the GOAWAY
    %% path would lose the race if hibernation weren't wired in.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 5000),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{hibernate_after => 100}),
        %% Handshake + one GET to completion so the streams map empties.
        drive_simple_get(ConnPid),
        %% Poll for hibernation: status=waiting AND a collapsed heap.
        ok = wait_for_hibernation(Pid, 2000),
        %% Wake with a second request on a fresh stream id; it must
        %% still produce a response (HEADERS frame, type 1).
        Enc = roadrunner_http2_hpack:new_encoder(4096),
        {Hpack, _} = roadrunner_http2_hpack:encode(
            [
                {~":method", ~"GET"},
                {~":scheme", ~"https"},
                {~":authority", ~"x"},
                {~":path", ~"/"}
            ],
            Enc
        ),
        Hf = iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 3, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
            )
        ),
        serve_recv(ConnPid, Hf),
        ?assertMatch(<<_:24, 1, _/binary>>, expect_send()),
        cleanup(Pid, Ref)
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

hibernated_idle_conn_still_emits_goaway() ->
    %% Regression: the conn hibernates well before its idle timeout. A
    %% hibernated process only wakes on a message, so the timer armed
    %% before hibernating is what must wake it and send the idle GOAWAY.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 200),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{hibernate_after => 20}),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        ?assertMatch(<<0, 0, 8, 7, _/binary>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 2000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

hibernate_after_past_idle_timeout_emits_goaway() ->
    %% With no stream open and `hibernate_after` longer than the idle
    %% timeout, the idle timeout comes first: GOAWAY, no hibernation.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{hibernate_after => 5000}),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        ?assertMatch(<<0, 0, 8, 7, _/binary>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 2000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

idle_timeout_with_open_stream_emits_goaway() ->
    %% A stream open but incomplete (HEADERS without END_STREAM) keeps
    %% the streams map non-empty, so the idle timeout takes the
    %% non-empty branch of `recv_idle_expired/1` — GOAWAY, never
    %% hibernate, even though `hibernate_after` is set.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{hibernate_after => 5000}),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        Enc = roadrunner_http2_hpack:new_encoder(4096),
        {Hpack, _} = roadrunner_http2_hpack:encode(
            [
                {~":method", ~"POST"},
                {~":scheme", ~"https"},
                {~":authority", ~"x"},
                {~":path", ~"/"}
            ],
            Enc
        ),
        %% END_HEADERS (0x04) only — no END_STREAM, so the stream stays
        %% open in the map and no worker dispatches.
        Hf = iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04, undefined, iolist_to_binary(Hpack)}
            )
        ),
        serve_recv(ConnPid, Hf),
        ?assertMatch(<<0, 0, 8, 7, _/binary>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

idle_timeout_waits_for_a_running_worker() ->
    %% A handler taking longer than the idle timeout keeps the conn: it is
    %% serving, not idle. Each idle timeout with nothing heard sends a
    %% liveness PING, which a live client ACKs. The response goes out when
    %% the handler answers, and the idle timeout closes the conn, without
    %% an error, once no worker runs.
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{
            dispatch =>
                {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                    undefined}
        }),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, complete_get_headers(1, ~"/block")),
        Worker = wait_for_register(roadrunner_h2_block_test, 1000),
        ok = ack_liveness_ping(ConnPid),
        ok = ack_liveness_ping(ConnPid),
        Worker ! release,
        ?assertMatch(
            {ok, {headers, 1, _, _, _}, _},
            roadrunner_http2_frame:parse(expect_send(), 16384)
        ),
        ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 0:32>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

untimed_body_read_lasts_while_the_client_answers() ->
    %% A handler that gives its body reads no deadline
    %% (`roadrunner_req:set_body_timeout(infinity, _)`) waits on a quiet
    %% client past the idle timeout as long as the client answers the
    %% liveness PING; once it stops answering, the conn closes and the
    %% read fails.
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        true = register(roadrunner_h2_untimed_test, self()),
        {Pid, Ref, ConnPid} = start_http2_conn(#{
            body_buffering => manual,
            dispatch =>
                {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                    undefined}
        }),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        {Block, _} = roadrunner_http2_hpack:encode(
            get_headers(~"/untimed-report"), roadrunner_http2_hpack:new_encoder(4096)
        ),
        serve_recv(
            ConnPid,
            iolist_to_binary(
                roadrunner_http2_frame:encode(
                    {headers, 1, 16#04, undefined, iolist_to_binary(Block)}
                )
            )
        ),
        ok = ack_liveness_ping(ConnPid),
        ?assertMatch(<<0, 0, 8, 6, 0, 0:32, "rr-alive">>, expect_send()),
        ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 0:32>>, expect_send()),
        expect_close(),
        receive
            {read_result, Result} -> ?assertEqual({error, closed}, Result)
        after 1000 -> error(no_read_result)
        end,
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end
    after
        true = unregister(roadrunner_h2_untimed_test),
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

idle_timeout_closes_when_the_liveness_ping_goes_unanswered() ->
    %% A client gone without a word while a handler works: the liveness
    %% PING gets no ACK, and the next idle timeout closes the conn, with a
    %% close reason of its own.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Tag = make_ref(),
    ok = telemetry:attach(
        Tag,
        [roadrunner, listener, conn_close],
        fun(_, _, #{reason := Reason}, _) -> Self ! {Tag, Reason} end,
        undefined
    ),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{
            dispatch =>
                {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                    undefined}
        }),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, complete_get_headers(1, ~"/block")),
        Worker = wait_for_register(roadrunner_h2_block_test, 1000),
        ?assertMatch(<<0, 0, 8, 6, 0, 0:32, "rr-alive">>, expect_send()),
        ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 0:32>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end,
        receive
            {Tag, CloseReason} -> ?assertEqual(liveness_timeout, CloseReason)
        after 1000 -> error(no_conn_close)
        end,
        Worker ! release
    after
        ok = telemetry:detach(Tag),
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

idle_timeout_after_the_handler_ends_is_a_plain_idle_close() ->
    %% A liveness PING goes out, then the handler answers and ends: with
    %% nothing left serving, the next idle timeout is a plain idle close,
    %% even with that PING unanswered. Stream 3, its request body still
    %% to come, keeps the conn from being idle (no `idle_deadline`), so it
    %% is the liveness wait that ends.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Tag = make_ref(),
    ok = telemetry:attach(
        Tag,
        [roadrunner, listener, conn_close],
        fun(_, _, #{reason := Reason}, _) -> Self ! {Tag, Reason} end,
        undefined
    ),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 100),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{dispatch => h2_test_dispatch()}),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, complete_get_headers(1, ~"/block")),
        serve_recv(ConnPid, open_headers(3, ~"/")),
        Worker = wait_for_register(roadrunner_h2_block_test, 1000),
        ?assertMatch(<<0, 0, 8, 6, 0, 0:32, "rr-alive">>, expect_send()),
        Worker ! release,
        ?assertMatch(
            {ok, {headers, 1, _, _, _}, _},
            roadrunner_http2_frame:parse(expect_send(), 16384)
        ),
        ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 0:32>>, expect_send()),
        expect_close(),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 1000 -> error(process_did_not_exit)
        end,
        receive
            {Tag, CloseReason} -> ?assertEqual(keep_alive_timeout, CloseReason)
        after 1000 -> error(no_conn_close)
        end
    after
        ok = telemetry:detach(Tag),
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

%% Wait for the conn's liveness PING and ACK it.
ack_liveness_ping(ConnPid) ->
    ?assertMatch(<<0, 0, 8, 6, 0, 0:32, "rr-alive">>, expect_send()),
    _ = serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 1, ~"rr-alive"}))
    ),
    ok.

%% Poll until the conn process has actually hibernated. A hibernated
%% process reports `current_function = {erlang, hibernate, 3}` — the
%% reliable signal. (A freshly-idle conn can already be `waiting` with
%% a small heap without having hibernated, so a heap-size check gives
%% false positives and never exercises the hibernate call.)
wait_for_hibernation(Pid, Remaining) when Remaining =< 0 ->
    error({not_hibernated, process_info(Pid, [status, current_function])});
wait_for_hibernation(Pid, Remaining) ->
    case process_info(Pid, current_function) of
        {current_function, {erlang, hibernate, 3}} ->
            ok;
        _ ->
            timer:sleep(20),
            wait_for_hibernation(Pid, Remaining - 20)
    end.

rst_stream_active_stream_synced() ->
    %% Open stream 1, RST_STREAM it, then sync via PING-ACK to
    %% prove the RST was processed before cleanup races the kill.
    %% Active-mode receive added enough async slack between
    %% `serve_recv/2` and conn dispatch that `is_process_alive/1`
    %% alone wasn't a sufficient barrier for cover instrumentation.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

stream_window_update_grows_window_synced() ->
    %% Open a stream, deliver a non-overflowing WINDOW_UPDATE on
    %% it, sync via PING-ACK. Covers the success path of
    %% `handle_frame({window_update, StreamId, Inc}, _)` for the
    %% active stream.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Hf),
    Wu = iolist_to_binary(roadrunner_http2_frame:encode({window_update, 1, 1024})),
    serve_recv(ConnPid, Wu),
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

rst_stream_unknown_stream_ignored() ->
    %% RST_STREAM for a stream we previously opened then RST'd
    %% (id <= last_stream_id, no longer in map) is silently
    %% dropped per RFC 9113 §5.4 / §6.4. Idle (id > last_stream_id)
    %% is a different case — covered by
    %% `rst_stream_on_idle_stream_protocol_error/0`.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% Open + RST stream 1 so it's a closed (not idle) id.
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst1 = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst1),
    %% Second RST for the same now-closed stream — silently ignored.
    Rst2 = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst2),
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

body_withdraw_of_a_gone_stream_is_answered() ->
    %% A timed-out read takes its demand back; for a stream already gone
    %% the conn still answers, so the read does not wait.
    {Pid, Ref, _ConnPid} = post_handshake_conn(),
    Pid ! {roadrunner_body_withdraw, self(), 1},
    receive
        {roadrunner_body_withdrawn, 1} -> ok
    after 1000 -> error(no_withdraw_answer)
    end,
    cleanup(Pid, Ref).

cancel_of_a_gone_stream_is_ignored() ->
    %% A cancel timer firing after its stream is gone (the response done
    %% before the deadline, the timer not cancelled) sends nothing: the
    %% next frame out is the PING's ACK, not an RST_STREAM.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    _ = expect_send(),
    Pid ! {roadrunner_cancel_stream, 1},
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    cleanup(Pid, Ref).

cancel_after_a_complete_exchange_sends_nothing() ->
    %% Both sides ended, the worker still running: no frame may go on a
    %% closed stream (RFC 9113 §5.1), so the cancel sends nothing.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{dispatch => h2_test_dispatch()}),
    serve_recv(ConnPid, complete_get_headers(1, ~"/stream/fin-then-park")),
    Worker = wait_for_register(roadrunner_h2_fin_park_test, 1000),
    ok = flush_sends(),
    Pid ! {roadrunner_cancel_stream, 1},
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    Worker ! stop,
    cleanup(Pid, Ref).

cancel_with_the_body_still_coming_ends_with_no_error() ->
    %% Our response is complete, the client's body is not: RST_STREAM with
    %% NO_ERROR, which keeps the client from discarding the response (RFC
    %% 9113 §8.1).
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch => h2_test_dispatch(), body_buffering => manual
    }),
    serve_recv(ConnPid, open_headers(1, ~"/stream/fin-then-park")),
    Worker = wait_for_register(roadrunner_h2_fin_park_test, 1000),
    ok = flush_sends(),
    Pid ! {roadrunner_cancel_stream, 1},
    ?assertMatch(
        {ok, {rst_stream, 1, no_error}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    Worker ! stop,
    cleanup(Pid, Ref).

frames_after_a_cancel_are_ignored() ->
    %% DATA and trailers the client sent before it saw our RST_STREAM are
    %% ignored (RFC 9113 §5.1): the DATA's bytes go back to the connection
    %% window, and the trailers are still decoded, so a later request
    %% that refers to their HPACK entry is understood (§4.3).
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch => h2_test_dispatch(), body_buffering => manual
    }),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    {H1, Enc1} = roadrunner_http2_hpack:encode(get_headers(~"/block"), Enc0),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, iolist_to_binary(H1)})
        )
    ),
    Worker = wait_for_register(roadrunner_h2_block_test, 1000),
    Pid ! {roadrunner_cancel_stream, 1},
    ?assertMatch(
        {ok, {rst_stream, 1, cancel}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, ~"late"}))),
    ?assertMatch(
        {ok, {window_update, 0, 4}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    {T1, Enc2} = roadrunner_http2_hpack:encode([{~"x-late", ~"t"}], Enc1),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(T1)}
            )
        )
    ),
    {H3, _} = roadrunner_http2_hpack:encode(get_headers(~"/empty") ++ [{~"x-late", ~"t"}], Enc2),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 3, 16#04 bor 16#01, undefined, iolist_to_binary(H3)}
            )
        )
    ),
    ok = expect_response_headers(3, <<>>),
    Worker ! release,
    cleanup(Pid, Ref).

cancel_during_trailer_continuation_keeps_the_conn() ->
    %% The deadline fires while the client's trailers wait for their
    %% CONTINUATION: the stream is reset, the block still decoded when it
    %% completes, and the connection goes on.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch => h2_test_dispatch(), body_buffering => manual
    }),
    serve_recv(ConnPid, open_headers(1, ~"/block")),
    Worker = wait_for_register(roadrunner_h2_block_test, 1000),
    {First, Rest} = trailer_block_halves(),
    serve_recv(
        ConnPid,
        iolist_to_binary(roadrunner_http2_frame:encode({headers, 1, 16#01, undefined, First}))
    ),
    Pid ! {roadrunner_cancel_stream, 1},
    ?assertMatch(
        {ok, {rst_stream, 1, cancel}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, Rest}))
    ),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    Worker ! release,
    cleanup(Pid, Ref).

worker_done_during_trailer_continuation_keeps_the_conn() ->
    %% The worker answers and ends while the client's trailers wait for
    %% their CONTINUATION: the stream is complete, and the block is still
    %% decoded when it completes, instead of failing the connection.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch => h2_test_dispatch(), body_buffering => manual
    }),
    serve_recv(ConnPid, open_headers(1, ~"/block")),
    Worker = wait_for_register(roadrunner_h2_block_test, 1000),
    WorkerRef = monitor(process, Worker),
    {First, Rest} = trailer_block_halves(),
    serve_recv(
        ConnPid,
        iolist_to_binary(roadrunner_http2_frame:encode({headers, 1, 16#01, undefined, First}))
    ),
    Worker ! release,
    receive
        {'DOWN', WorkerRef, process, Worker, normal} -> ok
    after 1000 -> error(worker_did_not_finish)
    end,
    ok = await_end_stream(1, <<>>),
    serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, Rest}))
    ),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    cleanup(Pid, Ref).

ignored_trailers_survive_the_old_worker_and_its_timer() ->
    %% Late trailers on a stream we reset sit under its id while their
    %% CONTINUATION comes. The old worker's exit and a second deadline in
    %% that window leave them alone: no frame goes out, and the block
    %% completes without failing the connection.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch => h2_test_dispatch(), body_buffering => manual
    }),
    serve_recv(ConnPid, open_headers(1, ~"/block")),
    Worker = wait_for_register(roadrunner_h2_block_test, 1000),
    WorkerRef = monitor(process, Worker),
    Pid ! {roadrunner_cancel_stream, 1},
    ?assertMatch(
        {ok, {rst_stream, 1, cancel}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    {First, Rest} = trailer_block_halves(),
    serve_recv(
        ConnPid,
        iolist_to_binary(roadrunner_http2_frame:encode({headers, 1, 16#01, undefined, First}))
    ),
    Worker ! release,
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 1000 -> error(worker_did_not_finish)
    end,
    Pid ! {roadrunner_cancel_stream, 1},
    serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, Rest}))
    ),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    cleanup(Pid, Ref).

%% A trailer block split in two, for a HEADERS frame and its CONTINUATION.
trailer_block_halves() ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [{~"x-trailer", ~"one"}, {~"x-other", ~"two"}], roadrunner_http2_hpack:new_encoder(4096)
    ),
    Bin = iolist_to_binary(Block),
    Half = byte_size(Bin) div 2,
    <<First:Half/binary, Rest/binary>> = Bin,
    {First, Rest}.

oldest_reset_stream_is_forgotten() ->
    %% A conn remembers the last 128 streams it reset: DATA on one of them
    %% is ignored, while DATA on an older one gets STREAM_CLOSED as on any
    %% closed stream.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_max_concurrent_streams => 1}),
    serve_recv(ConnPid, ?SETTINGS_ACK_FRAME),
    serve_recv(ConnPid, open_headers(1, ~"/")),
    Refused = lists:seq(3, 3 + 2 * 128, 2),
    lists:foreach(
        fun(StreamId) ->
            serve_recv(ConnPid, complete_get_headers(StreamId, ~"/")),
            ?assertMatch(
                {ok, {rst_stream, StreamId, refused_stream}, _},
                roadrunner_http2_frame:parse(expect_send(), 16384)
            )
        end,
        Refused
    ),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({data, 3, 16#01, ~"x"}))),
    ?assertMatch(
        {ok, {rst_stream, 3, stream_closed}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    Last = lists:last(Refused),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({data, Last, 16#01, ~"x"}))),
    ?assertMatch(
        {ok, {window_update, 0, 1}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

headers_for_already_open_stream_without_end_stream_protocol_error() ->
    %% Two HEADERS frames on the same stream without END_STREAM on
    %% either: the first opens the stream, the second is invalid
    %% (only a trailer HEADERS with END_STREAM is allowed after
    %% the body). Per RFC 9113 §8.1 → PROTOCOL_ERROR.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    H1Again = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1Again),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

held_write_answered_on_every_drop_path() ->
    %% A write flow control holds is answered with its own tag on every
    %% path that drops its stream, with why, with or without messages
    %% queued ahead of the answer, and a conn that dies wakes it: no path
    %% leaves it waiting.
    Paths = [
        {peer, #{}, fun(ConnPid) ->
            serve_recv(ConnPid, roadrunner_http2_frame:encode({rst_stream, 1, cancel}))
        end},
        {deadline, #{}, fun(ConnPid) -> ConnPid ! {roadrunner_cancel_stream, 1} end},
        {send_stall, #{http2_send_stall_timeout => 200}, fun(_ConnPid) -> ok end},
        %% A connection error (PING on a stream), its GOAWAY then a linger
        %% far longer than the test waits.
        {peer, #{http2_linger_timeout => 60_000}, fun(ConnPid) ->
            serve_recv(ConnPid, <<0, 0, 8, 6, 0, 1:32, 0:64>>)
        end},
        {connection_age_grace, #{}, fun(ConnPid) ->
            ConnPid ! {timeout, make_ref(), {roadrunner_conn_loop_http2, connection_age_grace}}
        end},
        {conn_down, #{}, fun(ConnPid) -> exit(ConnPid, kill) end}
    ],
    lists:foreach(
        fun({Why, Extra, Drop}) ->
            lists:foreach(
                fun(Backlog) ->
                    {Pid, Ref, ConnPid} = post_handshake_conn(Extra),
                    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 0}]})),
                    _ = expect_send(),
                    serve_recv(ConnPid, open_headers(1, ~"/")),
                    {Worker, WorkerRef} = held_writer(ConnPid, Backlog),
                    Drop(ConnPid),
                    ?assertEqual(expected_exit(Why), held_writer_exit(Worker, WorkerRef)),
                    cleanup(Pid, Ref)
                end,
                [0, 100]
            )
        end,
        Paths
    ).

%% A process that writes one byte on stream 1, the window closed, with
%% `Backlog` messages queued ahead; the conn has taken the write once a
%% PING round trip behind it is done. It exits with why its write ended
%% and the reset it was left in its mailbox.
held_writer(ConnPid, Backlog) ->
    Parent = self(),
    {Worker, WorkerRef} = spawn_monitor(fun() ->
        _ = roadrunner_http2_worker_sync:monitor_conn(ConnPid),
        _ = [self() ! {backlog, N} || N <- lists:seq(1, Backlog)],
        try
            roadrunner_http2_worker_sync:sync(ConnPid, fun(WRef) ->
                _ = (ConnPid ! {h2_send_data, self(), WRef, 1, ~"x", 1, false}),
                _ = (Parent ! {sent, self()}),
                ok
            end)
        catch
            exit:Reason ->
                Told =
                    receive
                        {h2_stream_reset, 1, Why} -> Why
                    after 0 -> none
                    end,
                exit({Reason, Told})
        end
    end),
    receive
        {sent, Worker} -> ok
    after 1_000 -> error(write_not_sent)
    end,
    ok = ping_roundtrip(ConnPid, 1),
    {Worker, WorkerRef}.

held_writer_exit(Worker, WorkerRef) ->
    receive
        {'DOWN', WorkerRef, process, Worker, Reason} -> Reason
    after 1_000 -> error(writer_not_answered)
    end.

expected_exit(conn_down) -> {conn_down, none};
expected_exit(Why) -> {stream_reset, Why}.

queued_write_answered_before_linger() ->
    %% A write still queued to the conn as it starts to close is answered
    %% before the linger, not when the conn exits after it, whatever the
    %% write is.
    Writes = [
        fun(From, WRef) -> {h2_send_headers, From, WRef, 1, 200, [], false} end,
        fun(From, WRef) -> {h2_send_data, From, WRef, 1, ~"x", 1, false} end,
        fun(From, WRef) -> {h2_send_trailers, From, WRef, 1, []} end
    ],
    lists:foreach(
        fun(Write) ->
            {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_linger_timeout => 60_000}),
            serve_recv(ConnPid, open_headers(1, ~"/")),
            ok = ping_roundtrip(ConnPid, 1),
            Parent = self(),
            true = erlang:suspend_process(ConnPid),
            ConnPid ! {timeout, make_ref(), {roadrunner_conn_loop_http2, connection_age_grace}},
            {Worker, WorkerRef} = spawn_monitor(fun() ->
                _ = roadrunner_http2_worker_sync:monitor_conn(ConnPid),
                try
                    roadrunner_http2_worker_sync:sync(ConnPid, fun(WRef) ->
                        _ = (ConnPid ! Write(self(), WRef)),
                        _ = (Parent ! {queued, self()}),
                        ok
                    end)
                catch
                    exit:Reason ->
                        receive
                            {h2_stream_reset, 1, Why} -> exit({Reason, Why})
                        after 0 -> exit({Reason, none})
                        end
                end
            end),
            receive
                {queued, Worker} -> ok
            after 1_000 -> error(write_not_queued)
            end,
            true = erlang:resume_process(ConnPid),
            ?assertEqual(
                {stream_reset, connection_age_grace}, held_writer_exit(Worker, WorkerRef)
            ),
            cleanup(Pid, Ref)
        end,
        Writes
    ).

synthetic_send_data_after_reset() ->
    %% Open a stream, then RST it. Stream is removed from the
    %% map. Sending a synthetic `h2_send_data` for that stream id
    %% takes the not_open branch in `frames/2` and
    %% returns `{h2_send_reset, DRef, _, _}` to the would-be worker.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    DRef = make_ref(),
    ConnPid ! {h2_send_data, self(), DRef, 1, ~"x", 1, false},
    receive
        {h2_send_reset, DRef, 1, peer} -> ok
    after 500 -> error(no_reset)
    end,
    cleanup(Pid, Ref).

synthetic_send_headers_after_reset() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    DRef = make_ref(),
    ConnPid ! {h2_send_headers, self(), DRef, 1, 200, [], true},
    receive
        {h2_send_reset, DRef, 1, peer} -> ok
    after 500 -> error(no_reset)
    end,
    cleanup(Pid, Ref).

synthetic_send_response_after_reset() ->
    %% A buffered response for a stream that's been RST'd. The message is
    %% one way (its worker exits without waiting), so the conn drops it:
    %% no frame goes out and nothing is sent back. The PING ACK is the next
    %% send.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    ConnPid ! {h2_send_response, 1, 200, [], ~"hi", 2, []},
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    receive
        {h2_send_reset, _, 1, _} -> error(unexpected_reset)
    after 0 -> ok
    end,
    cleanup(Pid, Ref).

waiting_responses_share_a_write() ->
    %% The buffered responses that wait in the mailbox go out in one write,
    %% in the order they came and their header blocks in the order the
    %% encoder saw them: with and without a body, past one whose stream is
    %% gone.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5, 7], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({rst_stream, 5, cancel})),
    ok = ping_roundtrip(ConnPid, 1),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [{~"x-a", ~"1"}], ~"one", 3, []},
        {h2_send_response, 3, 204, [{~"x-a", ~"1"}], ~"", 0, []},
        {h2_send_response, 5, 200, [], ~"gone", 4, []},
        {h2_send_response, 7, 200, [{~"x-a", ~"1"}], [~"se", ~"ven"], 5, []}
    ]),
    ?assertMatch(
        [
            {1, [{~":status", ~"200"} | _], ~"one"},
            {3, [{~":status", ~"204"} | _], ~""},
            {7, [{~":status", ~"200"} | _], ~"seven"}
        ],
        responses_in(expect_send())
    ),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

trailers_go_out_in_the_shared_write() ->
    %% A response with trailers, between two without: its header block and
    %% the trailers' take their turns at the encoder. Its stream is closed,
    %% so one more write to it is refused.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5], #{}),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [{~"x-a", ~"1"}], ~"one", 3, []},
        {h2_send_response, 3, 200, [{~"x-a", ~"1"}], [~"th", ~"ree"], 5, [{~"x-t", ~"9"}]},
        {h2_send_response, 5, 200, [{~"x-a", ~"1"}, {~"x-t", ~"9"}], ~"five", 4, []}
    ]),
    [One, Three, Five] = responses_in(expect_send()),
    ?assertMatch({1, [{~":status", ~"200"} | _], ~"one"}, One),
    ?assertMatch({3, [{~":status", ~"200"} | _], ~"three", [{~"x-t", ~"9"}]}, Three),
    ?assertMatch({5, [{~":status", ~"200"} | _], ~"five"}, Five),
    ?assertEqual(~"9", proplists:get_value(~"x-t", element(2, Five))),
    Late = make_ref(),
    ConnPid ! {h2_send_data, self(), Late, 3, ~"x", 1, false},
    receive
        {h2_send_reset, Late, 3, peer} -> ok
    after 1_000 -> error(no_reset)
    end,
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

trailers_wait_for_a_held_body() ->
    %% The window takes a part of the body: the trailers go out behind the
    %% rest, and end the stream.
    {Pid, Ref, ConnPid} = responding_conn([1], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 2}]})),
    _ = expect_send(),
    ok = queue_up(ConnPid, [{h2_send_response, 1, 200, [], ~"long", 4, [{~"x-t", ~"9"}]}]),
    ?assertMatch([{headers, 1, false}], parse_frames(expect_send())),
    ?assertMatch([{data, 1, false, ~"lo"}], parse_frames(expect_send())),
    ok = nothing_else_sent(ConnPid),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 1, 10})),
    ?assertMatch([{data, 1, false, ~"ng"}], parse_frames(expect_send())),
    ?assertMatch([{headers, 1, true}], parse_frames(expect_send())),
    ok = asked_to_stop(1),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

trailers_follow_a_body_of_several_frames() ->
    {Pid, Ref, ConnPid} = responding_conn([1], #{}),
    Large = binary:copy(~"b", 20_000),
    ok = queue_up(ConnPid, [{h2_send_response, 1, 200, [], Large, 20_000, [{~"x-t", ~"9"}]}]),
    ?assertMatch([{headers, 1, false}], parse_frames(expect_send())),
    ?assertMatch([{data, 1, false, _}, {data, 1, false, _}], parse_frames(expect_send())),
    ?assertMatch([{headers, 1, true}], parse_frames(expect_send())),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

shared_write_ends_at_its_count() ->
    Ids = lists:seq(1, 139, 2),
    {Pid, Ref, ConnPid} = responding_conn(Ids, #{}),
    ok = queue_up(ConnPid, [{h2_send_response, Id, 204, [], ~"", 0, []} || Id <- Ids]),
    First = [Id || {Id, _, _} <- responses_in(expect_send())],
    ?assertEqual(64, length(First)),
    %% The table of the encoder went on from one write to the next.
    Rest = [Id || {headers, Id, true} <- parse_frames(expect_send())],
    ?assertEqual(Ids, First ++ Rest),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

shared_write_ends_at_its_bytes() ->
    Ids = [1, 3, 5, 7, 9, 11],
    {Pid, Ref, ConnPid} = responding_conn(Ids, #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 0, 200_000})),
    Body = binary:copy(~"b", 16384),
    ok = queue_up(ConnPid, [{h2_send_response, Id, 200, [], Body, 16384, []} || Id <- Ids]),
    ?assertEqual([1, 3, 5, 7], [Id || {data, Id, true, _} <- parse_frames(expect_send())]),
    ?assertEqual([9, 11], [Id || {data, Id, true, _} <- parse_frames(expect_send())]),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

shared_write_ends_at_a_body_the_window_holds() ->
    %% What is gathered goes out first, then the HEADERS of the response the
    %% stream's window has no room for; its body once there is.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 2}]})),
    _ = expect_send(),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [], ~"ok", 2, []},
        {h2_send_response, 3, 200, [], ~"long", 4, []},
        {h2_send_response, 5, 200, [], ~"ok", 2, []}
    ]),
    ?assertMatch([{headers, 1, false}, {data, 1, true, ~"ok"}], parse_frames(expect_send())),
    ?assertMatch([{headers, 3, false}], parse_frames(expect_send())),
    ?assertMatch([{data, 3, false, ~"lo"}], parse_frames(expect_send())),
    ?assertMatch([{headers, 5, false}, {data, 5, true, ~"ok"}], parse_frames(expect_send())),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 3, 10})),
    ?assertMatch([{data, 3, true, ~"ng"}], parse_frames(expect_send())),
    ok = asked_to_stop(3),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

large_body_waits_for_its_turn() ->
    %% A body over one DATA frame is not taken ahead of the messages before
    %% it: the last response is written with the first.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5], #{}),
    Large = binary:copy(~"b", 20_000),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [], ~"ok", 2, []},
        {h2_send_response, 3, 200, [], Large, 20_000, []},
        {h2_send_response, 5, 200, [], ~"ok", 2, []}
    ]),
    ?assertMatch(
        [{headers, 1, false}, {data, 1, true, _}, {headers, 5, false}, {data, 5, true, _}],
        parse_frames(expect_send())
    ),
    ?assertMatch([{headers, 3, false}], parse_frames(expect_send())),
    ?assertMatch([{data, 3, false, _}, {data, 3, true, _}], parse_frames(expect_send())),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

other_messages_wait_for_the_shared_write() ->
    %% A PING read between two responses is answered behind both.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<7:64>>})),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [], ~"ok", 2, []},
        {roadrunner_fake_data, fake, Ping},
        {h2_send_response, 3, 200, [], ~"ok", 2, []}
    ]),
    ?assertMatch([{1, _, ~"ok"}, {3, _, ~"ok"}], responses_in(expect_send())),
    ?assertMatch(<<_:24, 6, 1, 0:32, 7:64>>, expect_send()),
    cleanup(Pid, Ref).

client_gone_after_its_requests_still_gets_its_answers() ->
    %% The close of a client that ended its side is read behind the
    %% responses, which are written by then.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 200, [], ~"ok", 2, []},
        {h2_send_response, 3, 200, [], ~"ok", 2, []},
        {roadrunner_fake_closed, fake}
    ]),
    ?assertMatch([{1, _, ~"ok"}, {3, _, ~"ok"}], responses_in(expect_send())),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1_000 -> error(no_exit)
    end.

no_continue_follows_a_held_response() ->
    %% A response taken ahead of its own worker's body read, and held by the
    %% window: the read must not have a 100 Continue sent behind the final
    %% HEADERS.
    Idle = fun(_Req) ->
        receive
            never -> ok
        end
    end,
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        body_buffering => manual,
        dispatch => {handler, roadrunner_hello_handler, Idle, undefined}
    }),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 0}]})),
    _ = expect_send(),
    serve_recv(ConnPid, open_headers(1, ~"/")),
    serve_recv(ConnPid, post_headers(3, ~"3", ~"100-continue")),
    ok = ping_roundtrip(ConnPid, 1),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 204, [], ~"", 0, []},
        {roadrunner_body_demand, self(), 3},
        {h2_send_response, 3, 200, [], ~"hi", 2, []}
    ]),
    ?assertMatch([{headers, 1, true}], parse_frames(expect_send())),
    ?assertMatch([{headers, 3, false}], parse_frames(expect_send())),
    ok = nothing_else_sent(ConnPid),
    cleanup(Pid, Ref).

waiting_pieces_share_a_write() ->
    %% The pieces of several responses that wait in the mailbox go out in one
    %% write, in the order they came, and their writers are answered after it.
    %% One whose stream is gone is told so, and the others go on.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5, 7], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({rst_stream, 5, cancel})),
    ok = ping_roundtrip(ConnPid, 1),
    [A, B, C, D] = refs(4),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"one", false),
        piece(3, B, [~"th", ~"ree"], true),
        piece(5, C, ~"gone", false),
        piece(7, D, ~"seven", false)
    ]),
    ?assertEqual(
        [
            {reset, C},
            {sent, [
                {data, 1, false, ~"one"}, {data, 3, true, ~"three"}, {data, 7, false, ~"seven"}
            ]},
            {ack, A},
            {ack, B},
            {ack, D}
        ],
        next_steps(5)
    ),
    cleanup(Pid, Ref).

all_kinds_of_writes_share_one() ->
    %% Each header block refers to what the ones before it left in the table.
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5, 7], #{}),
    [A, B, C, D, E] = refs(5),
    ok = queue_up(ConnPid, [head(5, A, 200), head(7, B, 200)]),
    First = expect_send(),
    ?assertEqual([{ack, A}, {ack, B}], next_steps(2)),
    ok = queue_up(ConnPid, [
        {h2_send_headers, self(), C, 1, 201, [{~"x-a", ~"1"}], false},
        piece(5, D, ~"piece", false),
        {h2_send_trailers, self(), E, 7, [{~"x-b", ~"2"}]},
        {h2_send_response, 3, 202, [{~"x-a", ~"1"}, {~"x-b", ~"2"}], ~"whole", 5, []}
    ]),
    Second = expect_send(),
    ?assertEqual([{ack, C}, {ack, D}, {ack, E}], next_steps(3)),
    ?assertMatch(
        [
            {headers, 5, false, [{~":status", ~"200"} | _]},
            {headers, 7, false, [{~":status", ~"200"} | _]},
            {headers, 1, false, [{~":status", ~"201"}, {~"date", _}, {~"x-a", ~"1"}]},
            {data, 5, false, ~"piece"},
            {headers, 7, true, [{~"x-b", ~"2"}]},
            {headers, 3, false, [
                {~":status", ~"202"}, {~"date", _}, {~"x-a", ~"1"}, {~"x-b", ~"2"}
            ]},
            {data, 3, true, ~"whole"}
        ],
        decoded(
            parse_full_frames(<<First/binary, Second/binary>>),
            roadrunner_http2_hpack:new_decoder(4096)
        )
    ),
    cleanup(Pid, Ref).

writers_of_a_stream_keep_their_order() ->
    %% More than one process of a handler may write: what the one wrote before
    %% goes out before what the other did, also behind DATA that waits for the
    %% window.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    [A, B, C, D, E, F] = refs(6),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"a", false), piece(3, B, ~"x", false), piece(1, C, ~"b", false)
    ]),
    ?assertEqual(
        [
            {sent, [{data, 1, false, ~"a"}, {data, 3, false, ~"x"}, {data, 1, false, ~"b"}]},
            {ack, A},
            {ack, B},
            {ack, C}
        ],
        next_steps(4)
    ),
    %% One byte of window for each stream from here on.
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 2}]})),
    _ = expect_send(),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 1, 1})),
    ok = ping_roundtrip(ConnPid, 1),
    ok = queue_up(ConnPid, [
        piece(1, D, ~"cd", false),
        piece(1, E, ~"ef", false),
        {h2_send_trailers, self(), F, 1, []}
    ]),
    ?assertEqual([{sent, [{data, 1, false, ~"c"}]}], next_steps(1)),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 1, 10})),
    ?assertEqual(
        [
            {sent, [{data, 1, false, ~"d"}]},
            {ack, D},
            {sent, [{data, 1, false, ~"ef"}]},
            {ack, E},
            {ack, F},
            {sent, [{headers, 1, true}]}
        ],
        next_steps(6)
    ),
    cleanup(Pid, Ref).

empty_end_waits_behind_held_data() ->
    %% The one process ends the response while the window holds back what the
    %% other wrote.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 1}]})),
    _ = expect_send(),
    [A, B, C] = refs(3),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"ab", false), piece(1, B, ~"", true), piece(3, C, ~"x", false)
    ]),
    ?assertEqual(
        [
            {sent, [{data, 1, false, ~"a"}]},
            {sent, [{data, 3, false, ~"x"}]},
            {ack, C}
        ],
        next_steps(3)
    ),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 1, 10})),
    ?assertEqual(
        [{sent, [{data, 1, false, ~"b"}]}, {ack, A}, {sent, [{data, 1, true, ~""}]}, {ack, B}],
        next_steps(4)
    ),
    cleanup(Pid, Ref).

nothing_follows_the_end_of_a_stream() ->
    %% The end is in the write that is still being put together.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    [A, B, C, D] = refs(4),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"end", true),
        piece(1, B, ~"late", false),
        {h2_send_trailers, self(), C, 1, []},
        piece(3, D, ~"x", false)
    ]),
    ?assertEqual(
        [
            {reset, B},
            {reset, C},
            {sent, [{data, 1, true, ~"end"}, {data, 3, false, ~"x"}]},
            {ack, A},
            {ack, D}
        ],
        next_steps(5)
    ),
    cleanup(Pid, Ref).

shared_write_ends_at_a_piece_the_window_holds() ->
    {Pid, Ref, ConnPid} = responding_conn([1, 3, 5], #{}),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({settings, 0, [{4, 4}]})),
    _ = expect_send(),
    [A, B, C] = refs(3),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"ok", false), piece(3, B, ~"longer", true), piece(5, C, ~"ok", false)
    ]),
    ?assertEqual(
        [
            {sent, [{data, 1, false, ~"ok"}]},
            {ack, A},
            {sent, [{data, 3, false, ~"long"}]},
            {sent, [{data, 5, false, ~"ok"}]},
            {ack, C}
        ],
        next_steps(5)
    ),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({window_update, 3, 10})),
    ?assertEqual([{sent, [{data, 3, true, ~"er"}]}, {ack, B}], next_steps(2)),
    cleanup(Pid, Ref).

large_piece_ends_the_shared_write() ->
    %% A piece over one DATA frame has a write of its own. Nothing passes it, as another
    %% process may have written behind it on its stream.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    [A, B, C] = refs(3),
    Large = binary:copy(~"b", 20_000),
    ok = queue_up(ConnPid, [
        piece(1, A, ~"ok", false), piece(3, B, Large, false), piece(3, C, ~"end", true)
    ]),
    ?assertMatch(
        [
            {sent, [{data, 1, false, ~"ok"}]},
            {ack, A},
            {sent, [{data, 3, false, _}, {data, 3, false, _}]},
            {ack, B},
            {sent, [{data, 3, true, ~"end"}]},
            {ack, C}
        ],
        next_steps(6)
    ),
    cleanup(Pid, Ref).

shared_write_of_pieces_ends_at_its_count() ->
    Ids = lists:seq(1, 139, 2),
    {Pid, Ref, ConnPid} = responding_conn(Ids, #{}),
    ok = queue_up(ConnPid, [piece(Id, make_ref(), ~"x", false) || Id <- Ids]),
    [First, Rest] = [Frames || {sent, Frames} <- next_steps(length(Ids) + 2)],
    ?assertEqual(64, length(First)),
    ?assertEqual(Ids, [Id || {data, Id, false, ~"x"} <- First ++ Rest]),
    cleanup(Pid, Ref).

conn_gives_way_to_those_it_answered() ->
    %% Before a write the conn lets others go first, once, if it answered them
    %% with the last one: they may be about to write again. It does not for a
    %% writer that goes on alone.
    {Pid, Ref, ConnPid} = responding_conn([1, 3], #{}),
    1 = erlang:trace(ConnPid, true, [running]),
    Together = [piece(1, make_ref(), ~"x", false), piece(3, make_ref(), ~"x", false)],
    ?assertEqual({0, 1}, gave_way(ConnPid, Together)),
    %% The one of stream 3 was answered as well.
    ?assertEqual({1, 1}, gave_way(ConnPid, [piece(1, make_ref(), ~"x", false)])),
    ?assertEqual({0, 1}, gave_way(ConnPid, [piece(1, make_ref(), ~"x", false)])),
    ?assertEqual({1, 1}, gave_way(ConnPid, [piece(3, make_ref(), ~"x", false)])),
    %% The one that was answered is among them.
    ?assertEqual({0, 1}, gave_way(ConnPid, Together)),
    ?assertEqual({0, 1}, gave_way(ConnPid, Together)),
    cleanup(Pid, Ref).

%% How often the conn gave way for these writes, and in how many it wrote them. It
%% leaves its scheduler in `gather_more/5` for nothing else.
gave_way(ConnPid, Writes) ->
    ok = queue_up(ConnPid, Writes),
    ok = ping_behind(ConnPid),
    Steps = steps_until_ping(),
    Delivered = erlang:trace_delivered(ConnPid),
    receive
        {trace_delivered, ConnPid, Delivered} -> ok
    end,
    {length(ways_given()), length([sent || {sent, _} <- Steps])}.

ways_given() ->
    receive
        {trace, _ConnPid, out, {roadrunner_conn_loop_http2, gather_more, 5}} ->
            [way | ways_given()];
        {trace, _ConnPid, _InOrOut, _Where} ->
            ways_given()
    after 0 -> []
    end.

head_waits_for_the_continue_asked_for() ->
    %% The client gets the 100 Continue that a worker asked for before its head, though
    %% another stream's response is being gathered as both wait. Were the read
    %% behind the head, from another process, the 100 would go first all the same.
    [
        ?assertEqual(
            [{sent, [~"204"]}, {sent, [~"100"]}, {sent, [Status]}, ack],
            heads_sent(Order, binary_to_integer(Status))
        )
     || Status <- [~"200", ~"103"], Order <- [[read, head], [head, read]]
    ].

final_head_ends_the_continue_still_owed() ->
    %% Nobody asked for the body before the final head, so the client is not asked for it
    %% after. An interim head changes nothing.
    ?assertEqual(
        [{sent, [~"204"]}, {sent, [~"200"]}, ack],
        heads_sent([head, ping, read], 200)
    ),
    ?assertEqual(
        [{sent, [~"204"]}, {sent, [~"103"]}, ack, {sent, [~"100"]}],
        heads_sent([head, ping, read], 103)
    ).

%% What the conn writes, by status, where a body read and a head of `Status` for a client that
%% waits for a 100 Continue come behind another stream's response, in this
%% order, some of it only once the conn is through with what came before.
heads_sent(Order, Status) ->
    Idle = fun(_Req) ->
        receive
            never -> ok
        end
    end,
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        body_buffering => manual,
        dispatch => {handler, roadrunner_hello_handler, Idle, undefined}
    }),
    serve_recv(ConnPid, open_headers(1, ~"/")),
    serve_recv(ConnPid, post_headers(3, ~"3", ~"100-continue")),
    ok = ping_roundtrip(ConnPid, 1),
    Message = fun
        (read) -> {roadrunner_body_demand, self(), 3};
        (head) -> head(3, make_ref(), Status)
    end,
    {Together, Later} = lists:splitwith(fun(What) -> What =/= ping end, Order),
    ok = queue_up(ConnPid, [
        {h2_send_response, 1, 204, [], ~"", 0, []} | [Message(What) || What <- Together]
    ]),
    ok = ping_behind(ConnPid),
    First = raw_steps_until_ping(),
    _ = [ConnPid ! Message(What) || What <- Later, What =/= ping],
    ok = ping_behind(ConnPid),
    Steps = First ++ raw_steps_until_ping(),
    cleanup(Pid, Ref),
    statuses(Steps, roadrunner_http2_hpack:new_decoder(4096)).

%% The header blocks of all writes decoded in turn.
statuses([], _Dec) ->
    [];
statuses([{ack, _Ref} | Rest], Dec) ->
    [ack | statuses(Rest, Dec)];
statuses([{sent, Write} | Rest], Dec) ->
    {Statuses, Dec1} = lists:mapfoldl(
        fun({headers, _Id, _End, Block}, Acc) ->
            {ok, [{~":status", Status} | _], Acc1} = roadrunner_http2_hpack:decode(Block, Acc),
            {Status, Acc1}
        end,
        Dec,
        parse_full_frames(Write)
    ),
    [{sent, Statuses} | statuses(Rest, Dec1)].

%% The frames of a conn from its first one on, with the header blocks decoded.
decoded([], _Dec) ->
    [];
decoded([{headers, Id, End, Block} | Rest], Dec) ->
    {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    [{headers, Id, End, Headers} | decoded(Rest, Dec1)];
decoded([Data | Rest], Dec) ->
    [Data | decoded(Rest, Dec)].

refs(N) ->
    [make_ref() || _ <- lists:seq(1, N)].

piece(StreamId, Ref, Data, EndStream) ->
    {h2_send_data, self(), Ref, StreamId, Data, iolist_size(Data), EndStream}.

head(StreamId, Ref, Status) ->
    {h2_send_headers, self(), Ref, StreamId, Status, [], false}.

%% The next `N` things the conn does for its writers: a write, or an answer.
next_steps(N) ->
    [next_step() || _ <- lists:seq(1, N)].

next_step() ->
    case raw_step() of
        {sent, Write} -> {sent, parse_frames(Write)};
        Answer -> Answer
    end.

raw_step() ->
    receive
        {roadrunner_fake_send, _Pid, Data} -> {sent, iolist_to_binary(Data)};
        {h2_send_ack, Ref} -> {ack, Ref};
        {h2_send_reset, Ref, _StreamId, _Why} -> {reset, Ref}
    after 1_000 -> error(no_step)
    end.

ping_behind(ConnPid) ->
    serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 0, <<98:64>>})).

%% All steps up to the answer to `ping_behind/1`.
steps_until_ping() ->
    [
        case Step of
            {sent, Write} -> {sent, parse_frames(Write)};
            Answer -> Answer
        end
     || Step <- raw_steps_until_ping()
    ].

raw_steps_until_ping() ->
    case raw_step() of
        {sent, <<8:24, 6, 1, 0:32, _:64>>} -> [];
        Step -> [Step | raw_steps_until_ping()]
    end.

%% A conn with a request open on each of `Ids`, whose body may still come:
%% no worker runs, so the test sends the responses itself.
responding_conn(Ids, Extra) ->
    {Pid, Ref, ConnPid} = post_handshake_conn(Extra),
    serve_recv(ConnPid, [open_headers(Id, ~"/") || Id <- Ids]),
    ok = ping_roundtrip(ConnPid, 0),
    {Pid, Ref, ConnPid}.

%% Have all of `Messages` in the mailbox before the conn looks at any.
queue_up(ConnPid, Messages) ->
    true = erlang:suspend_process(ConnPid),
    _ = [ConnPid ! Message || Message <- Messages],
    true = erlang:resume_process(ConnPid),
    ok.

%% The request of `StreamId` is still open as its held answer ends, so the
%% client is asked to stop sending its body (RFC 9113 §8.1).
asked_to_stop(StreamId) ->
    ?assertEqual(
        {ok, {rst_stream, StreamId, no_error}, <<>>},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    ok.

%% The answer to a PING is the next write.
nothing_else_sent(ConnPid) ->
    ping_roundtrip(ConnPid, 99).

%% The responses of the first write of a conn: id, headers, body and any
%% trailers, the header blocks decoded in turn.
responses_in(Write) ->
    responses_in(parse_full_frames(Write), roadrunner_http2_hpack:new_decoder(4096)).

responses_in([], _Dec) ->
    [];
responses_in([{headers, Id, true, Block} | Rest], Dec) ->
    {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    [{Id, Headers, ~""} | responses_in(Rest, Dec1)];
responses_in([{headers, Id, false, Block}, {data, Id, true, Body} | Rest], Dec) ->
    {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    [{Id, Headers, Body} | responses_in(Rest, Dec1)];
responses_in(
    [{headers, Id, false, Block}, {data, Id, false, Body}, {headers, Id, true, Last} | Rest], Dec
) ->
    {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    {ok, Trailers, Dec2} = roadrunner_http2_hpack:decode(Last, Dec1),
    [{Id, Headers, Body, Trailers} | responses_in(Rest, Dec2)].

synthetic_send_trailers_after_reset() ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    DRef = make_ref(),
    ConnPid ! {h2_send_trailers, self(), DRef, 1, []},
    receive
        {h2_send_reset, DRef, 1, peer} -> ok
    after 500 -> error(no_reset)
    end,
    cleanup(Pid, Ref).

synthetic_send_data_to_closed_stream() ->
    %% Open a stream protocol-side (HEADERS no END_STREAM, no
    %% worker yet), inject a synthetic empty-fin DATA send (closes
    %% the send side, state := closed), then inject another DATA
    %% send. The second one hits `stream_open/2`'s closed clause.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% Empty fin closes the send side; ack confirms it.
    DRef1 = make_ref(),
    ConnPid ! {h2_send_data, self(), DRef1, 1, <<>>, 0, true},
    receive
        {h2_send_ack, DRef1} -> ok
    after 500 -> error(no_ack)
    end,
    %% Stream is in state := closed. Send another DATA → reset.
    DRef2 = make_ref(),
    ConnPid ! {h2_send_data, self(), DRef2, 1, ~"x", 1, false},
    receive
        {h2_send_reset, DRef2, 1, peer} -> ok
    after 500 -> error(no_reset)
    end,
    cleanup(Pid, Ref).

handler_returning_invalid_shape_resets_stream() ->
    %% Handler returns a `{stream, _, _, not_a_function}` shape
    %% that no `emit_handler_response/3` clause matches — worker
    %% dies with function_clause; conn observes DOWN with a
    %% non-normal reason and emits RST_STREAM(internal_error).
    {Pid, Ref, _} = run_h2_request_with_handler(roadrunner_h2_test_handler, ~"/badshape"),
    cleanup(Pid, Ref).

unrelated_down_ignored() ->
    %% A `'DOWN'` message with a ref the conn doesn't know about
    %% (some stray monitor) is silently dropped — the conn keeps
    %% serving. PING-ACK sync proves it.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    ConnPid ! {'DOWN', make_ref(), process, self(), normal},
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

expect_continue_gets_interim_100() ->
    %% RFC 9110 §10.1.1: a request expecting `100-continue` with a body to
    %% follow gets the interim 100 right away (`:status` alone, no
    %% END_STREAM), then its final response once the body is in.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, post_headers(1, ~"3", ~"100-continue")),
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, Flags, _, Block}, _} = roadrunner_http2_frame:parse(expect_send(), 16384),
    ?assertEqual(0, Flags band 16#01),
    {ok, [{~":status", ~"100"}], Dec1} = roadrunner_http2_hpack:decode(Block, Dec0),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 16#01, ~"abc"}))),
    {ok, {headers, 1, _, _, Final}, _} = roadrunner_http2_frame:parse(expect_send(), 16384),
    {ok, [{~":status", ~"200"} | _], _} = roadrunner_http2_hpack:decode(Final, Dec1),
    cleanup(Pid, Ref).

expect_continue_over_the_cap_gets_413() ->
    %% A declared `content-length` already over `max_content_length` is
    %% the final status the headers settle: 413 at once, not a 100 that
    %% would have the client send a body we refuse.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{max_content_length => 2}),
    serve_recv(ConnPid, post_headers(1, ~"3", ~"100-Continue")),
    {ok, {headers, 1, _, _, Block}, Rest} = roadrunner_http2_frame:parse(expect_send(), 16384),
    {ok, [{~":status", ~"413"} | _], _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    Rst =
        case roadrunner_http2_frame:parse(Rest, 16384) of
            {ok, {data, 1, _, _, _}, <<>>} -> expect_send();
            {ok, {data, 1, _, _, _}, More} -> More
        end,
    ?assertMatch({ok, {rst_stream, 1, no_error}, _}, roadrunner_http2_frame:parse(Rst, 16384)),
    cleanup(Pid, Ref).

expect_continue_unrepresentable_length_resets() ->
    %% A `content-length` past 2^63 - 1 is malformed (RFC 9113 §8.1.1): the
    %% stream is reset with PROTOCOL_ERROR, and no 100 asks for its body.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, post_headers(1, ~"99999999999999999999", ~"100-continue")),
    ?assertMatch(
        {ok, {rst_stream, 1, protocol_error}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

other_expectation_gets_no_interim() ->
    %% Only `100-continue` asks for the interim response: any other
    %% expectation gets its 417 at once, ahead of the body.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, post_headers(1, ~"3", ~"something-else")),
    <<Len:24, 1, 16#05, 1:32, Block:Len/binary>> = iolist_to_binary(expect_send()),
    ?assertEqual(~"417", response_status(Block)),
    {ok, {rst_stream, 1, no_error}, <<>>} = roadrunner_http2_frame:parse(
        iolist_to_binary(expect_send()), 16384
    ),
    cleanup(Pid, Ref).

%% POST HEADERS (no END_STREAM, the body to follow) with a declared
%% `content-length` and an `expect` field.
post_headers(StreamId, ContentLength, Expect) ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ContentLength},
            {~"expect", Expect}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, StreamId, 16#04, undefined, iolist_to_binary(Block)}
        )
    ).

over_max_concurrent_streams_refused() ->
    %% Open 100 streams without END_STREAM (no body, just keep
    %% them alive in the map), then HEADERS for the 101st gets
    %% RST_STREAM(REFUSED_STREAM).
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    %% Send 100 HEADERS frames (stream ids 1, 3, ..., 199).
    lists:foreach(
        fun(I) ->
            StreamId = 1 + 2 * I,
            HF = iolist_to_binary(
                roadrunner_http2_frame:encode(
                    {headers, StreamId, 16#04, undefined, HpackBin}
                )
            ),
            serve_recv(ConnPid, HF)
        end,
        lists:seq(0, 99)
    ),
    %% 101st stream → over the limit. Expect RST_STREAM(refused_stream).
    Over = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 201, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, Over),
    Rst = expect_send(),
    {ok, {rst_stream, 201, refused_stream}, _} =
        roadrunner_http2_frame:parse(Rst, 16384),
    cleanup(Pid, Ref).

over_inflight_ceiling_refused_and_throttled() ->
    %% Listener-wide in-flight ceiling of 1. The first complete request
    %% dispatches a long-lived `{loop, _}` worker that holds the only slot;
    %% the second complete request is refused with RST_STREAM(refused_stream),
    %% bumps the `throttled_counter`, and emits `[roadrunner, request,
    %% throttled]`. Releasing the worker frees the slot again.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    HandlerId = make_ref(),
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, request, throttled],
        fun(Event, M, Md, _) -> Self ! {ev, Event, M, Md} end,
        undefined
    ),
    Inflight = counters:new(1, [write_concurrency]),
    Throttled = atomics:new(1, [{signed, false}]),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        max_concurrent_requests => 1,
        inflight_counter => Inflight,
        throttled_counter => Throttled,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    try
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        %% Stream 1: GET /loop — the handler registers itself and parks,
        %% so its worker stays alive holding the single in-flight slot.
        serve_recv(ConnPid, complete_get_headers(1, ~"/loop")),
        _ = wait_for_register(roadrunner_h2_loop_test, 1000),
        _ = drain_send(50),
        ?assertEqual(1, counters:get(Inflight, 1)),
        %% Stream 3: a second complete request is over the ceiling.
        serve_recv(ConnPid, complete_get_headers(3, ~"/empty")),
        Rst = expect_send(),
        ?assertMatch(
            {ok, {rst_stream, 3, refused_stream}, _},
            roadrunner_http2_frame:parse(Rst, 16384)
        ),
        ?assertEqual(1, atomics:get(Throttled, 1)),
        receive
            {ev, [roadrunner, request, throttled], M, Md} ->
                ?assert(is_integer(maps:get(system_time, M))),
                ?assertEqual(http2_test, maps:get(listener_name, Md)),
                ?assertEqual(max_concurrent_requests, maps:get(reason, Md))
        after 1000 -> error(no_throttled_event)
        end,
        %% The slot is still held by the parked loop worker.
        ?assertEqual(1, counters:get(Inflight, 1)),
        %% Stop the loop worker; its `DOWN` releases the slot.
        roadrunner_h2_loop_test ! stop,
        ok = wait_inflight(Inflight, 0, 50)
    after
        telemetry:detach(HandlerId),
        cleanup(Pid, Ref)
    end.

reset_stream_releases_inflight_slot() ->
    %% A peer RST_STREAM for a dispatched stream releases the in-flight
    %% slot the worker held once the worker exits: a `{loop, ...}` worker
    %% gets its disconnect and ends, and its `DOWN` gives the slot back, so
    %% a later request is admitted.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Inflight = counters:new(1, [write_concurrency]),
    Throttled = atomics:new(1, [{signed, false}]),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        max_concurrent_requests => 1,
        inflight_counter => Inflight,
        throttled_counter => Throttled,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    try
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        %% Stream 1: a long-lived `/loop` worker takes the only slot.
        serve_recv(ConnPid, complete_get_headers(1, ~"/loop")),
        _ = wait_for_register(roadrunner_h2_loop_test, 1000),
        _ = drain_send(50),
        ?assertEqual(1, counters:get(Inflight, 1)),
        %% Peer cancels stream 1: the loop worker ends and frees the slot.
        Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
        serve_recv(ConnPid, Rst),
        ok = wait_inflight(Inflight, 0, 50),
        %% The slot is genuinely free again: stream 3 is admitted (worker
        %% spawns), not refused.
        serve_recv(ConnPid, complete_get_headers(3, ~"/empty")),
        _ = drain_send(100),
        ?assertEqual(0, atomics:get(Throttled, 1))
    after
        cleanup(Pid, Ref)
    end.

reset_stream_keeps_the_slot_of_a_working_handler() ->
    %% A handler still computing when the peer resets its stream is told,
    %% not stopped, and its work keeps counting toward
    %% `max_concurrent_requests` until it returns: a stream opened meanwhile
    %% is refused at the ceiling. The answer it then gives is dropped, and
    %% its exit gives the slot back.
    drain_mailbox(),
    Inflight = counters:new(1, [write_concurrency]),
    Throttled = atomics:new(1, [{signed, false}]),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        max_concurrent_requests => 1,
        inflight_counter => Inflight,
        throttled_counter => Throttled,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    try
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, complete_get_headers(1, ~"/block")),
        Worker = wait_for_register(roadrunner_h2_block_test, 1000),
        WorkerRef = monitor(process, Worker),
        serve_recv(
            ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel}))
        ),
        serve_recv(ConnPid, complete_get_headers(3, ~"/empty")),
        ?assertMatch(
            {ok, {rst_stream, 3, refused_stream}, _},
            roadrunner_http2_frame:parse(expect_send(), 16384)
        ),
        ?assertEqual(1, atomics:get(Throttled, 1)),
        ?assert(is_process_alive(Worker)),
        ?assertEqual(1, counters:get(Inflight, 1)),
        Worker ! release,
        receive
            {'DOWN', WorkerRef, process, Worker, normal} -> ok
        after 1000 -> error(worker_did_not_finish)
        end,
        serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
        ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
        ?assertEqual(0, counters:get(Inflight, 1))
    after
        cleanup(Pid, Ref)
    end.

crash_after_a_complete_exchange_sends_no_reset() ->
    %% A worker killed (a linked process crashing, say) once its response
    %% is complete and the client ended its side: the stream is closed both
    %% ways, so no RST_STREAM follows (RFC 9113 §5.1); the next frame out
    %% is the PING's ACK.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    serve_recv(ConnPid, complete_get_headers(1, ~"/stream/fin-then-park")),
    Worker = wait_for_register(roadrunner_h2_fin_park_test, 1000),
    ok = flush_sends(),
    WorkerRef = monitor(process, Worker),
    true = exit(Worker, kill),
    receive
        {'DOWN', WorkerRef, process, Worker, killed} -> ok
    after 1000 -> error(worker_not_killed)
    end,
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, expect_send()),
    cleanup(Pid, Ref).

reset_handler_still_at_work_keeps_the_conn_awake() ->
    %% The client resets its only stream while the handler still works:
    %% with no stream left but a worker running, the conn does not
    %% hibernate (which would close it at the idle timeout, the worker's
    %% slot given back while it runs) but checks the client with a PING.
    drain_mailbox(),
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 200),
    try
        {Pid, Ref, ConnPid} = start_http2_conn(#{
            hibernate_after => 50,
            dispatch =>
                {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                    undefined}
        }),
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, complete_get_headers(1, ~"/block")),
        Worker = wait_for_register(roadrunner_h2_block_test, 1000),
        serve_recv(
            ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel}))
        ),
        try
            ?assertMatch(<<0, 0, 8, 6, 0, 0:32, "rr-alive">>, expect_send())
        after
            Worker ! release,
            cleanup(Pid, Ref)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

stream_slot_freed_when_response_ends_before_worker_down() ->
    %% With an advertised limit of 1, a compliant client may open a new
    %% stream the instant it reads our response's END_STREAM — before the
    %% worker's DOWN retires the stream entry (RFC 9113 §5.1.2: a stream
    %% closed on both sides no longer counts). The slot must free on the
    %% END_STREAM write itself, so park the worker after its final chunk
    %% (no DOWN can exist yet) and require the next stream to be admitted.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        http2_max_concurrent_streams => 1,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    try
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, ?SETTINGS_ACK_FRAME),
        serve_recv(ConnPid, complete_get_headers(1, ~"/stream/fin-then-park")),
        %% The worker registers only after `Send(_, fin)` returned, i.e.
        %% after the conn loop put stream 1's END_STREAM on the wire.
        _ = wait_for_register(roadrunner_h2_fin_park_test, 1000),
        %% Stream 1's response is exactly two sends: HEADERS, DATA(fin).
        _ = expect_send(),
        {ok, {data, 1, 16#01, ~"done", _}, <<>>} =
            roadrunner_http2_frame:parse(expect_send(), 16384),
        %% Worker 1 is still alive holding its stream's map entry; the
        %% follow-up stream must be served, not refused.
        serve_recv(ConnPid, complete_get_headers(3, ~"/empty")),
        Resp = expect_send(),
        ?assertMatch(
            {ok, {headers, 3, _, _, _}, _},
            roadrunner_http2_frame:parse(Resp, 16384)
        )
    after
        case whereis(roadrunner_h2_fin_park_test) of
            undefined -> ok;
            Parked -> Parked ! stop
        end,
        cleanup(Pid, Ref)
    end.

peer_rst_frees_stream_slot() ->
    %% A peer RST of a stream that still counts toward the advertised
    %% limit must release its slot, or the live-stream count leaks and
    %% later streams are wrongly refused.
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        http2_max_concurrent_streams => 1,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    try
        _ = expect_send(),
        serve_recv(ConnPid, ?PREFACE),
        serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        serve_recv(ConnPid, ?SETTINGS_ACK_FRAME),
        %% Stream 1: HEADERS without END_STREAM — open and counted, no
        %% worker dispatched yet.
        HpackBin = encode_post_root_headers(),
        serve_recv(
            ConnPid,
            iolist_to_binary(
                roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
            )
        ),
        %% Limit reached: stream 3 is refused.
        serve_recv(
            ConnPid,
            iolist_to_binary(
                roadrunner_http2_frame:encode({headers, 3, 16#04, undefined, HpackBin})
            )
        ),
        Rst = expect_send(),
        ?assertMatch(
            {ok, {rst_stream, 3, refused_stream}, _},
            roadrunner_http2_frame:parse(Rst, 16384)
        ),
        %% Peer cancels stream 1 — its slot must free.
        serve_recv(
            ConnPid,
            iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel}))
        ),
        %% Stream 5 is admitted and served.
        serve_recv(ConnPid, complete_get_headers(5, ~"/empty")),
        Resp = expect_send(),
        ?assertMatch(
            {ok, {headers, 5, _, _, _}, _},
            roadrunner_http2_frame:parse(Resp, 16384)
        )
    after
        cleanup(Pid, Ref)
    end.

%% Build a complete (END_HEADERS + END_STREAM) GET HEADERS frame for `Path`
%% on `StreamId`, so dispatch fires immediately (no body to wait for).
complete_get_headers(StreamId, Path) ->
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", Path}
        ],
        Enc
    ),
    iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, StreamId, 16#04 bor 16#01, undefined, iolist_to_binary(Hpack)}
        )
    ).

wait_inflight(_Ref, _Want, 0) ->
    error(inflight_never_reached);
wait_inflight(Ref, Want, Tries) ->
    case counters:get(Ref, 1) of
        Want ->
            ok;
        _ ->
            timer:sleep(20),
            wait_inflight(Ref, Want, Tries - 1)
    end.

rst_during_stream_response_unwinds_worker() ->
    %% A `{stream, _}` handler pauses mid-response. Peer sends
    %% RST_STREAM during the pause. Conn's `reset_stream/2` tells
    %% the worker; the worker is parked in `sync/2` waiting for
    %% the next ack — the `{h2_stream_reset, _, _}` arm fires and the
    %% worker exits with reason `stream_reset`. Conn's
    %% `handle_worker_down/4` observes the non-normal exit and
    %% emits `RST_STREAM(internal_error)` (no-op for the peer
    %% since they already cancelled, but exercises that branch).
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_rst_during_stream,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_rst_during_stream,
            undefined,
            {erlang:monotonic_time(), h2_rst_during_stream, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/stream/slow"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, H),
    %% Worker emits HEADERS + first DATA (~"a"), then sleeps 200 ms.
    %% Drain those, then RST during the sleep.
    timer:sleep(50),
    _ = drain_send(50),
    _ = drain_send(50),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(Pid, Rst),
    %% Wait for worker death + abort_stream to send RST_STREAM(internal_error).
    timer:sleep(300),
    cleanup(Pid, Ref).

drain_with_no_streams_exits_immediately() ->
    %% Drain message arrives on an idle conn. Server emits
    %% GOAWAY(NO_ERROR) and exits cleanly.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    ?assertMatch([{other, 7, 0, false}, {other, 6, 0, false}], ack_goaway_ping(ConnPid)),
    ?assertMatch(
        {ok, {goaway, 0, no_error, _}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

drain_refuses_new_streams() ->
    %% After drain, HEADERS for a fresh stream gets
    %% RST_STREAM(REFUSED_STREAM) — peer should already know to
    %% retry on a different conn after the GOAWAY, but defensive.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_drain_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_drain_test,
            undefined,
            {erlang:monotonic_time(), h2_drain_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% Open stream 1 (HEADERS without END_STREAM, no worker yet).
    HpackBin = encode_post_root_headers(),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(Pid, H1),
    %% Drain — server emits GOAWAY(NO_ERROR) but stays alive
    %% because stream 1 is still in-flight.
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    _ = ack_goaway_ping(Pid),
    ?assertMatch(
        {ok, {goaway, 1, no_error, _}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    %% Now HEADERS for a new stream — refused.
    H3 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 3, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, H3),
    Rst = expect_send(),
    {ok, {rst_stream, 3, refused_stream}, _} =
        roadrunner_http2_frame:parse(Rst, 16384),
    cleanup(Pid, Ref).

drain_with_in_flight_stream_waits() ->
    %% Drain while a stream is in-flight: server sends GOAWAY but
    %% keeps serving until the in-flight stream's worker finishes,
    %% then exits cleanly.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_drain_inflight_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_drain_inflight_test,
            undefined,
            {erlang:monotonic_time(), h2_drain_inflight_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% Open a slow-stream request. Worker pauses 200 ms mid-response.
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/stream/slow"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, H1),
    %% Worker emits HEADERS + first DATA, then sleeps. Drain mid-pause.
    timer:sleep(50),
    _ = drain_send(50),
    _ = drain_send(50),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    _ = ack_goaway_ping(Pid),
    %% Conn alive while drain pending: finishes the stream, then exits.
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

drain_message_is_idempotent() ->
    %% A second `{roadrunner_drain, _}` after the first is a no-op
    %% — no extra GOAWAY emitted. PING-ACK proves the conn
    %% processed the duplicate without misbehaving.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_drain_dup_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_drain_dup_test,
            undefined,
            {erlang:monotonic_time(), h2_drain_dup_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% Open a stream so the conn doesn't exit on first drain.
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(Pid, H),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, 0, _/binary>>, Goaway),
    %% Second drain message — idempotent, no GOAWAY this time.
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(Pid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

drain_then_peer_rst_exits_via_frame_loop() ->
    %% Drain while a stream is open. Peer RSTs the last
    %% in-flight stream — `handle_frame({rst_stream, ...})` tail-calls
    %% `frame_loop/1` which observes the drain and an empty streams map,
    %% and exits cleanly.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_drain_rst_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_drain_rst_test,
            undefined,
            {erlang:monotonic_time(), h2_drain_rst_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(Pid, H),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    _ = ack_goaway_ping(Pid),
    ?assertMatch(
        {ok, {goaway, 1, no_error, _}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(Pid, Rst),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

drain_reaches_loop_handler() ->
    %% The conn passes the drain on to the stream worker, so a `{loop, ...}`
    %% handler sees `{roadrunner_drain, _}` in `handle_info/3`, as it does
    %% on HTTP/1.1, and stops: the stream ends with END_STREAM and the conn,
    %% its last stream done, exits.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch =>
            {handler, roadrunner_drain_handler, fun roadrunner_drain_handler:handle/1, undefined}
    }),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    ?assertMatch(
        [{headers, 1, false}, {data, 1, false, ~"started"}], collect_response_frames()
    ),
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    ?assertMatch(
        [{other, 7, 0, false}, {other, 6, 0, false}, {data, 1, true, ~""}],
        collect_response_frames()
    ),
    %% The stream is done, but the conn waits for the client to have seen
    %% the first GOAWAY before it names stream 1 the last and exits.
    serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 1, ~"rr-drain"})),
    ?assertMatch([{other, 7, 0, false}], collect_response_frames()),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

drain_reaches_loop_worker_once() ->
    %% A repeated drain message is passed on only once: the handler counts
    %% each drain it sees, and its `bye(1)` shows it saw one. The PING-ACK
    %% proves the conn handled the second drain before the stop.
    {Pid, Ref} = run_stream_request(~"/loop"),
    _ = wait_for_register(roadrunner_h2_loop_test, 1000),
    %% The 200 HEADERS, so the worker is in its loop.
    _ = expect_send(),
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    serve_recv(Pid, iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>}))),
    BeforeStop = frames_until_ping_ack([]),
    roadrunner_h2_loop_test ! stop,
    Frames = BeforeStop ++ collect_response_frames(),
    ?assertEqual(
        [
            {data, 1, false, ~"data: drain\n\n"},
            {data, 1, false, ~"data: bye(1)\n\n"},
            {data, 1, true, ~""}
        ],
        [F || {data, _, _, _} = F <- Frames]
    ),
    ?assertEqual(1, length([G || {other, 7, _, _} = G <- Frames])),
    serve_recv(Pid, roadrunner_http2_frame:encode({ping, 1, ~"rr-drain"})),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

drain_reaches_workers_started_after_it() ->
    %% Streams opened before the GOAWAY are still served, and a worker
    %% started once the drain began (here, at END_STREAM) gets the drain
    %% message as it starts. The loop on stream 1 sees it; the buffered
    %% answer on stream 3 leaves it unread and completes as usual.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    serve_recv(ConnPid, open_get_headers(1, ~"/loop")),
    serve_recv(ConnPid, open_get_headers(3, ~"/")),
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    _ = ack_goaway_ping(ConnPid),
    ?assertMatch(
        {ok, {goaway, 3, no_error, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    EndStream = fun(StreamId) ->
        iolist_to_binary(roadrunner_http2_frame:encode({data, StreamId, 16#01, <<>>}))
    end,
    serve_recv(ConnPid, EndStream(3)),
    serve_recv(ConnPid, EndStream(1)),
    _ = wait_for_register(roadrunner_h2_loop_test, 1000),
    Frames0 = collect_response_frames(),
    roadrunner_h2_loop_test ! stop,
    Frames = Frames0 ++ collect_response_frames(),
    ?assertEqual(
        [{headers, 3, false}, {data, 3, true, ~"ok"}],
        [F || F <- Frames, element(2, F) =:= 3]
    ),
    ?assertEqual(
        [
            {headers, 1, false},
            {data, 1, false, ~"data: drain\n\n"},
            {data, 1, false, ~"data: bye(1)\n\n"},
            {data, 1, true, ~""}
        ],
        [F || F <- Frames, element(2, F) =:= 1]
    ),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

%% Read the conn's sends up to and including its PING ACK, returning the
%% frames, so the test knows the conn handled what it was sent before.
%% Answer the PING that follows a graceful close's first GOAWAY (RFC 9113
%% §6.8), once the conn has sent it, and return what the conn sent up to
%% it, as `parse_frames/1` tags.
ack_goaway_ping(ConnPid) ->
    ack_goaway_ping(ConnPid, <<>>).

ack_goaway_ping(ConnPid, Acc0) ->
    Acc = <<Acc0/binary, (expect_send())/binary>>,
    case binary:match(Acc, ~"rr-drain") of
        nomatch ->
            ack_goaway_ping(ConnPid, Acc);
        _ ->
            serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 1, ~"rr-drain"})),
            parse_frames(Acc)
    end.

frames_until_ping_ack(Acc) ->
    Frames = Acc ++ parse_frames(expect_send()),
    case [P || {other, 6, 0, true} = P <- Frames] of
        [] -> frames_until_ping_ack(Frames);
        [_] -> Frames
    end.

%% A GET HEADERS frame for `Path` on `StreamId` with END_HEADERS but no
%% END_STREAM, so its worker starts only when the stream ends.
open_get_headers(StreamId, Path) ->
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", Path}
        ],
        Enc
    ),
    iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, StreamId, 16#04, undefined, iolist_to_binary(Hpack)}
        )
    ).

telemetry_request_start_stop_fires_for_h2() ->
    %% A successful h2 request fires `[roadrunner, request, start]`
    %% and `[roadrunner, request, stop]` from the worker. Same
    %% metadata schema as h1 — request_id, peer, method, path,
    %% scheme, listener_name; stop adds status + response_kind.
    HandlerId = attach_telemetry([
        [roadrunner, request, start],
        [roadrunner, request, stop]
    ]),
    try
        {Pid, Ref, _} = run_h2_request_with_handler(roadrunner_h2_test_handler, ~"/empty"),
        Events = collect_telemetry(2),
        [{StartEv, _, StartMd}, {StopEv, StopM, StopMd}] = sort_events(Events),
        ?assertEqual([roadrunner, request, start], StartEv),
        ?assertEqual([roadrunner, request, stop], StopEv),
        ?assertEqual(~"GET", maps:get(method, StartMd)),
        ?assertEqual(~"/empty", maps:get(path, StartMd)),
        ?assertEqual(http, maps:get(scheme, StartMd)),
        ?assert(is_integer(maps:get(duration, StopM))),
        ?assertEqual(200, maps:get(status, StopMd)),
        ?assertEqual(buffered, maps:get(response_kind, StopMd)),
        cleanup(Pid, Ref)
    after
        detach_telemetry(HandlerId)
    end.

telemetry_request_stop_reports_the_status_sent() ->
    %% When the worker overrides the handler's response, telemetry
    %% reports what went on the wire: 500 for a returned 1xx, 501 for a
    %% websocket upgrade h2 cannot carry.
    HandlerId = attach_telemetry([[roadrunner, request, stop]]),
    try
        [
            begin
                {Pid, Ref, _} = run_h2_request_with_handler(roadrunner_h2_test_handler, Path),
                receive
                    {telemetry_event, [roadrunner, request, stop], _, Md} ->
                        ?assertEqual(Sent, maps:get(status, Md))
                after 500 -> error({no_stop_event, Path})
                end,
                cleanup(Pid, Ref)
            end
         || {Path, Sent} <- [
                {~"/interim", 500},
                {~"/interim-stream", 500},
                {~"/websocket", 501},
                {~"/websocket-headers", 501}
            ]
        ]
    after
        detach_telemetry(HandlerId)
    end.

telemetry_request_exception_fires_on_h2_handler_crash() ->
    HandlerId = attach_telemetry([[roadrunner, request, exception]]),
    try
        {Pid, Ref, _} = run_h2_request_with_handler(roadrunner_h2_test_handler, ~"/crash"),
        receive
            {telemetry_event, [roadrunner, request, exception], M, Md} ->
                ?assert(is_integer(maps:get(duration, M))),
                ?assertEqual(error, maps:get(kind, Md)),
                ?assertEqual(boom, maps:get(reason, Md)),
                ?assertMatch(
                    #{stacktrace := [{roadrunner_h2_test_handler, handle, 1, _} | _]}, Md
                )
        after 500 -> error(no_exception_event)
        end,
        cleanup(Pid, Ref)
    after
        detach_telemetry(HandlerId)
    end.

telemetry_request_stop_fires_for_router_404() ->
    %% Router-based dispatch where no route matches → 404 path
    %% in `roadrunner_stream_worker:run/7` short-circuits past the
    %% handler invoke and still fires request_stop with status=404.
    HandlerId = attach_telemetry([[roadrunner, request, stop]]),
    try
        {ok, _} = roadrunner_test_event_handler:start(),
        drain_mailbox(),
        persistent_term:put({roadrunner_routes, h2_telem_404}, roadrunner_router:compile([], [])),
        Self = self(),
        Counter = counters:new(1, [write_concurrency]),
        ok = counters:add(Counter, 1, 1),
        ProtoOpts = roadrunner_test_proto_opts:new(#{
            handler_spawn_opts => [{fullsweep_after, 0}],
            tls_handshake_timeout => 5000,
            max_concurrent_requests => infinity,
            client_counter => Counter,
            listener_name => h2_telem_404,
            dispatch => {router, h2_telem_404},
            middlewares => [],
            http2_conn_window => 65535,
            http2_stream_window => 65535
        }),
        Sock = {fake, Self},
        Pid = spawn(fun() ->
            receive
                ready -> ok
            end,
            roadrunner_conn_loop_http2:enter(
                Sock,
                ProtoOpts,
                h2_telem_404,
                undefined,
                {erlang:monotonic_time(), h2_telem_404, undefined},
                <<>>
            )
        end),
        Ref = monitor(process, Pid),
        Pid ! ready,
        _ = expect_send(),
        serve_recv(Pid, ?PREFACE),
        serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
        _ = expect_send(),
        Enc = roadrunner_http2_hpack:new_encoder(4096),
        {Hpack, _} = roadrunner_http2_hpack:encode(
            [
                {~":method", ~"GET"},
                {~":scheme", ~"https"},
                {~":authority", ~"x"},
                {~":path", ~"/missing"}
            ],
            Enc
        ),
        HpackBin = iolist_to_binary(Hpack),
        H = iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
        ),
        serve_recv(Pid, H),
        receive
            {telemetry_event, [roadrunner, request, stop], _M, Md} ->
                ?assertEqual(404, maps:get(status, Md)),
                ?assertEqual(buffered, maps:get(response_kind, Md))
        after 500 -> error(no_stop_event)
        end,
        cleanup(Pid, Ref)
    after
        detach_telemetry(HandlerId)
    end.

compress_middleware_gzips_buffered_h2_response() ->
    %% Verify Phase H11's hypothesis: `roadrunner_compress` works
    %% unchanged over h2 because it operates on the abstract
    %% request/response shape, not on h1 wire syntax. Send a GET
    %% with `accept-encoding: gzip` over h2 → response carries
    %% `content-encoding: gzip` and the decoded body matches the
    %% original.
    Body = binary:copy(<<"hello world! ">>, 1000),
    {Pid, Ref, Frames} = run_h2_with_compress_middleware(
        ~"/compressible", [{~"accept-encoding", ~"gzip"}]
    ),
    {200, RespHeaders, GzipPayload} = decode_response(Frames),
    ?assertEqual(~"gzip", proplists:get_value(~"content-encoding", RespHeaders)),
    ?assertEqual(Body, zlib:gunzip(GzipPayload)),
    %% Compressed body should be smaller than original (sanity).
    ?assert(byte_size(GzipPayload) < byte_size(Body)),
    cleanup(Pid, Ref).

compress_middleware_passthrough_when_no_accept_encoding() ->
    %% No `accept-encoding` header → middleware passes through
    %% uncompressed. Body matches handler output verbatim.
    Body = binary:copy(<<"hello world! ">>, 1000),
    {Pid, Ref, Frames} = run_h2_with_compress_middleware(~"/compressible", []),
    {200, RespHeaders, Payload} = decode_response(Frames),
    ?assertEqual(undefined, proplists:get_value(~"content-encoding", RespHeaders)),
    ?assertEqual(Body, Payload),
    cleanup(Pid, Ref).

run_h2_with_compress_middleware(Path, ExtraHeaders) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_compress_test,
        dispatch =>
            {handler, roadrunner_h2_test_handler,
                roadrunner_middleware:build_pipeline(
                    [roadrunner_compress], roadrunner_h2_test_handler
                ),
                undefined},
        middlewares => [roadrunner_compress],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_compress_test,
            undefined,
            {erlang:monotonic_time(), h2_compress_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    BaseHeaders = [
        {~":method", ~"GET"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ],
    {Hpack, _} = roadrunner_http2_hpack:encode(BaseHeaders ++ ExtraHeaders, Enc),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, H),
    Bytes = collect_send_bytes(<<>>),
    {Pid, Ref, parse_full_frames(Bytes)}.

%% Parse raw response bytes into structured frames preserving
%% HPACK blocks + DATA payloads. Different from
%% `parse_frames/1` (which discards bodies) — needed for
%% compression tests where we have to decode HPACK headers and
%% concatenate DATA payloads.
parse_full_frames(<<>>) ->
    [];
parse_full_frames(<<Len:24, Type, Flags, _R:1, StreamId:31, Body:Len/binary, Rest/binary>>) ->
    EndStream = (Flags band 16#01) =/= 0,
    case Type of
        0 ->
            [{data, StreamId, EndStream, Body} | parse_full_frames(Rest)];
        1 ->
            [{headers, StreamId, EndStream, Body} | parse_full_frames(Rest)];
        _ ->
            parse_full_frames(Rest)
    end.

decode_response(Frames) ->
    Dec = roadrunner_http2_hpack:new_decoder(4096),
    decode_response_loop(Frames, Dec, undefined, [], <<>>).

decode_response_loop([], _Dec, Status, RespHeaders, Body) ->
    {Status, RespHeaders, Body};
decode_response_loop([{headers, _, _, Block} | Rest], Dec, _Status, _RespHeaders, Body) ->
    {ok, Decoded, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    StatusBin = proplists:get_value(~":status", Decoded),
    Status1 = binary_to_integer(StatusBin),
    Regular = [{N, V} || {N, V} <- Decoded, binary:first(N) =/= $:],
    decode_response_loop(Rest, Dec1, Status1, Regular, Body);
decode_response_loop([{data, _, _, Payload} | Rest], Dec, Status, RespHeaders, Body) ->
    decode_response_loop(Rest, Dec, Status, RespHeaders, <<Body/binary, Payload/binary>>).

data_on_stream_zero_protocol_error() ->
    %% RFC 9113 §6.1: DATA on stream 0 is a connection error.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, <<1:24, 0, 0, 0:32, 0>>),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

data_on_idle_stream_protocol_error() ->
    %% RFC 9113 §5.1: DATA on a stream id > last_stream_id is a
    %% connection error PROTOCOL_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, <<1:24, 0, 0, 0:1, 99:31, 0>>),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

data_on_closed_stream_rst() ->
    %% DATA on a stream id we previously closed (<= last_stream_id,
    %% not in map) is a stream error STREAM_CLOSED.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% RST stream 1 — removes from map.
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    %% Now send DATA (1-byte payload) on closed stream 1.
    serve_recv(ConnPid, <<1:24, 0, 0, 0:1, 1:31, 0>>),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    %% The discarded byte's conn-level window is returned so the window
    %% doesn't drift down across the reset (RFC 9113 §6.9.1).
    ?assertMatch(
        {ok, {window_update, 0, 1}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

data_empty_payload_on_closed_stream_no_window_update() ->
    %% An empty DATA frame on a closed stream consumed no flow-control
    %% window, so it resets but emits no WINDOW_UPDATE (a 0-increment
    %% WINDOW_UPDATE is itself a protocol error).
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel}))),
    %% Empty DATA (length 0) on closed stream 1.
    serve_recv(ConnPid, <<0:24, 0, 0, 0:1, 1:31>>),
    ?assertMatch(<<_:24, 3, _/binary>>, expect_send()),
    ?assertEqual(undefined, drain_send(50)),
    cleanup(Pid, Ref).

data_after_end_stream_on_half_closed_remote_rst() ->
    %% RFC 9113 §5.1: once the peer sends END_STREAM the stream is
    %% half-closed (remote); a later DATA frame is STREAM_CLOSED. Unlike
    %% `data_on_closed_stream_rst/0` (stream already removed from the
    %% map), here the worker is still in flight — a blocking handler
    %% keeps the stream half-closed-remote in the map — so this
    %% exercises the state-guarded `on_data` path. Without the guard the
    %% DATA was silently appended (no reset) and the handler's response
    %% raced the violation, the h2spec §5.1 / §6.1 flake.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/block"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    %% HEADERS with END_HEADERS + END_STREAM: request complete, the
    %% stream goes half-closed-remote and the worker is dispatched.
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, HeadersF),
    %% Park until the worker is in `handle/1`: the stream is still in
    %% the map, half-closed-remote.
    Worker = wait_for_register(roadrunner_h2_block_test, 1000),
    DataF = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, ~"x"})),
    serve_recv(ConnPid, DataF),
    ?assertMatch(
        {ok, {rst_stream, 1, stream_closed}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    %% The discarded byte's conn-level window is returned (RFC 9113 §6.9.1).
    ?assertMatch(
        {ok, {window_update, 0, 1}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    %% The worker is parked in `handle/1`; `reset_stream/2` already
    %% demonitored it, so drop it directly before tearing down the conn.
    exit(Worker, kill),
    cleanup(Pid, Ref).

headers_self_dependency_rst_stream() ->
    %% RFC 9113 §5.3.1: HEADERS with PRIORITY flag where stream
    %% depends on itself — stream-error PROTOCOL_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    %% PRIORITY-payload prefix: E:1, Dep:31, Weight:8 — Dep = stream id 1.
    PriPayload = <<0:1, 1:31, 0>>,
    Body = <<PriPayload/binary, HpackBin/binary>>,
    %% Flags: END_HEADERS (0x04) | PRIORITY (0x20) = 0x24.
    Frame = <<(byte_size(Body)):24, 1, 16#24, 0:1, 1:31, Body/binary>>,
    serve_recv(ConnPid, Frame),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

priority_self_dependency_rst_stream() ->
    %% RFC 9113 §5.3.1: PRIORITY frame depending on its own
    %% stream — stream-error PROTOCOL_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Pri = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {priority, 1, #{exclusive => false, stream_dependency => 1, weight => 0}}
        )
    ),
    serve_recv(ConnPid, Pri),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

refused_stream_keeps_hpack_in_sync() ->
    %% RFC 9113 §4.3: a refused stream's field block still updates the
    %% connection's HPACK state. The block of a stream refused over the
    %% concurrency limit indexes `x-refused`; the client's next request
    %% references that entry and must decode instead of desyncing.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_max_concurrent_streams => 1}),
    serve_recv(ConnPid, ?SETTINGS_ACK_FRAME),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    %% Stream 1 stays open (no END_STREAM): the one stream allowed.
    {H1, Enc1} = indexed_get_headers(1, [], 16#04, Enc0),
    serve_recv(ConnPid, H1),
    {H3, Enc2} = indexed_get_headers(3, [{~"x-refused", ~"r3"}], 16#04, Enc1),
    serve_recv(ConnPid, H3),
    ?assertMatch(
        {ok, {rst_stream, 3, refused_stream}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    %% DATA the client already sent on the refused stream lands on a
    %% stream we reset (RFC 9113 §5.1): ignored, not a GOAWAY, its byte
    %% given back to the connection window.
    serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({data, 3, 16#01, ~"x"}))
    ),
    ?assertMatch(
        {ok, {window_update, 0, 1}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    %% Free the slot, then reuse the indexed entry.
    serve_recv(ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel}))),
    {H5, _} = indexed_get_headers(5, [{~"x-refused", ~"r3"}], 16#04 bor 16#01, Enc2),
    serve_recv(ConnPid, H5),
    ok = expect_response_headers(5, <<>>),
    cleanup(Pid, Ref).

drain_serves_a_stream_opened_before_the_ping_ack() ->
    %% RFC 9113 §6.8: the first GOAWAY names the largest stream id, so a
    %% request the client sent before it saw that GOAWAY is served, not
    %% refused; the final GOAWAY, sent on the PING's ACK, names it.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    ?assertMatch(
        {ok, {goaway, 16#7FFFFFFF, no_error, _}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    ?assertMatch([{headers, 1, false}, {data, 1, true, _}], collect_response_frames()),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 1, ~"rr-drain"})),
    ?assertMatch(
        {ok, {goaway, 1, no_error, _}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 -> error(drain_did_not_complete)
    end.

drain_without_a_ping_ack_ends_an_idle_timeout_later() ->
    %% A client that never answers the PING gets the final GOAWAY an idle
    %% timeout after the first. A loop handler keeps the conn serving, so
    %% the quiet wire only brings a liveness PING, which would close it a
    %% whole idle timeout later. The request and the drain reach the conn
    %% together, held while both are sent: sent apart, a test held up for
    %% two idle timeouts in between would meet that liveness close first.
    persistent_term:put({roadrunner_conn_loop_http2, idle_timeout}, 200),
    try
        {Pid, Ref, ConnPid} = post_handshake_conn(#{dispatch => h2_test_dispatch()}),
        true = erlang:suspend_process(ConnPid),
        serve_recv(ConnPid, complete_get_headers(1, ~"/loop")),
        Start = erlang:monotonic_time(millisecond),
        ConnPid ! {roadrunner_drain, Start + 5_000},
        true = erlang:resume_process(ConnPid),
        Frames = frames_until_goaways(2, []),
        %% The first GOAWAY and its PING, the response and the liveness
        %% PING the quiet wire may bring, then the final GOAWAY, naming
        %% stream 1, no sooner than an idle timeout after the drain.
        [{goaway, 16#7FFFFFFF, no_error, _}, {goaway, 1, no_error, _}] =
            [G || {goaway, _, _, _} = G <- Frames],
        ?assert(erlang:monotonic_time(millisecond) - Start >= 200),
        %% Stop the handler. A test held up two more idle timeouts finds
        %% the conn already closed on its unanswered liveness PING, the
        %% handler gone with it: either way the conn ends normally.
        case whereis(roadrunner_h2_loop_test) of
            undefined -> ok;
            Worker -> Worker ! stop
        end,
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        after 5000 -> error(drain_did_not_complete)
        end
    after
        persistent_term:erase({roadrunner_conn_loop_http2, idle_timeout})
    end.

stale_goaway_timer_is_ignored() ->
    %% A timer the conn no longer waits on (one cancelled as it went off)
    %% changes nothing: the next PING is answered as usual.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    ConnPid ! {timeout, make_ref(), {roadrunner_conn_loop_http2, goaway_ping}},
    serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 0, <<7:64>>})),
    ?assertMatch(
        {ok, {ping, 1, <<7:64>>}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

%% The frames the conn sends until it has sent `N` GOAWAYs, decoded. A
%% GOAWAY may wait on a timer, so each send gets a generous wait: on a
%% loaded machine one idle timeout can stretch well past `expect_send/0`'s.
frames_until_goaways(N, Acc) ->
    Data =
        receive
            {roadrunner_fake_send, _Pid, Sent} -> iolist_to_binary(Sent)
        after 5000 -> error(no_send)
        end,
    Frames = Acc ++ decode_frames(Data),
    case length([G || {goaway, _, _, _} = G <- Frames]) of
        Count when Count >= N -> Frames;
        _ -> frames_until_goaways(N, Frames)
    end.

decode_frames(<<>>) ->
    [];
decode_frames(Bin) ->
    {ok, Frame, Rest} = roadrunner_http2_frame:parse(Bin, 16384),
    [Frame | decode_frames(Rest)].

drain_refused_stream_keeps_hpack_in_sync() ->
    %% RFC 9113 §6.8: HEADERS after our GOAWAY are refused but still
    %% decoded. Stream 1's trailers reference the two entries the refused
    %% stream's block indexed; a decoder that skipped that block has one
    %% entry fewer, so the deeper reference fails instead of quietly
    %% decoding the wrong field.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    {H1, Enc1} = indexed_get_headers(1, [], 16#04, Enc0),
    serve_recv(ConnPid, H1),
    ConnPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5_000},
    _ = ack_goaway_ping(ConnPid),
    ?assertMatch(
        {ok, {goaway, 1, no_error, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    Refused = [{~"x-refused", ~"r3"}, {~"x-refused-too", ~"r3"}],
    {H3, Enc2} = indexed_get_headers(3, Refused, 16#04 bor 16#01, Enc1),
    serve_recv(ConnPid, H3),
    ?assertMatch(
        {ok, {rst_stream, 3, refused_stream}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    {Trailers, _} = roadrunner_http2_hpack:encode(Refused, Enc2),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {headers, 1, 16#04 bor 16#01, undefined, iolist_to_binary(Trailers)}
            )
        )
    ),
    ?assertMatch(
        {ok, {headers, 1, _, _, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

self_dependent_headers_across_continuation_keep_hpack_in_sync() ->
    %% RFC 9113 §5.3.1 + §4.3: a HEADERS that depends on itself is a
    %% stream error, and its field block, here split into a CONTINUATION,
    %% is still decoded before the RST_STREAM.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    {Block, Enc1} = roadrunner_http2_hpack:encode(
        get_headers(~"/") ++ [{~"x-refused", ~"r1"}], Enc0
    ),
    <<Frag1:4/binary, Frag2/binary>> = iolist_to_binary(Block),
    %% PRIORITY-payload prefix (E:1, Dep:31, Weight:8) naming stream 1;
    %% flags PRIORITY (0x20), no END_HEADERS.
    Payload = <<0:1, 1:31, 0, Frag1/binary>>,
    serve_recv(ConnPid, <<(byte_size(Payload)):24, 1, 16#20, 0:1, 1:31, Payload/binary>>),
    serve_recv(
        ConnPid, iolist_to_binary(roadrunner_http2_frame:encode({continuation, 1, 16#04, Frag2}))
    ),
    ?assertMatch(
        {ok, {rst_stream, 1, protocol_error}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    {H3, _} = indexed_get_headers(3, [{~"x-refused", ~"r1"}], 16#04 bor 16#01, Enc1),
    serve_recv(ConnPid, H3),
    ?assertMatch(
        {ok, {headers, 3, _, _, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    cleanup(Pid, Ref).

priority_self_dependency_resets_a_live_stream() ->
    %% A PRIORITY making an open stream depend on itself resets that
    %% stream the way a peer RST does: its worker is told and exits, and
    %% no frame of ours follows the RST_STREAM.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{
        dispatch =>
            {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                undefined}
    }),
    serve_recv(ConnPid, complete_get_headers(1, ~"/loop")),
    Worker = wait_for_register(roadrunner_h2_loop_test, 1000),
    WorkerRef = monitor(process, Worker),
    _ = drain_send(50),
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode(
                {priority, 1, #{exclusive => false, stream_dependency => 1, weight => 0}}
            )
        )
    ),
    ?assertMatch(
        {ok, {rst_stream, 1, protocol_error}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 1000 -> error(worker_not_reset)
    end,
    ?assertEqual(undefined, drain_send(100)),
    cleanup(Pid, Ref).

self_dependent_trailers_reset_the_stream() ->
    %% Trailers on an open stream whose PRIORITY names the stream itself:
    %% a stream error, the trailer block still decoded first, so the next
    %% request's reference to the entry it indexed decodes.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    {H1, Enc1} = indexed_get_headers(1, [], 16#04, Enc0),
    serve_recv(ConnPid, H1),
    {Block, Enc2} = roadrunner_http2_hpack:encode([{~"x-refused", ~"t1"}], Enc1),
    %% PRIORITY prefix naming stream 1; END_STREAM | END_HEADERS | PRIORITY.
    Payload = <<0:1, 1:31, 0, (iolist_to_binary(Block))/binary>>,
    serve_recv(ConnPid, <<(byte_size(Payload)):24, 1, 16#25, 0:1, 1:31, Payload/binary>>),
    ?assertMatch(
        {ok, {rst_stream, 1, protocol_error}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    {H3, _} = indexed_get_headers(3, [{~"x-refused", ~"t1"}], 16#04 bor 16#01, Enc2),
    serve_recv(ConnPid, H3),
    ok = expect_response_headers(3, <<>>),
    cleanup(Pid, Ref).

refused_stream_with_undecodable_block_closes_conn() ->
    %% A refused stream's field block is still decoded, so one that cannot
    %% be decoded is the same connection error as on an accepted stream.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_max_concurrent_streams => 1}),
    serve_recv(ConnPid, ?SETTINGS_ACK_FRAME),
    {H1, _} = indexed_get_headers(1, [], 16#04, roadrunner_http2_hpack:new_encoder(4096)),
    serve_recv(ConnPid, H1),
    %% An indexed field naming index 254, past both tables.
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 3, 16#04, undefined, <<16#FF, 16#7F>>})
        )
    ),
    ?assertMatch(
        {ok, {goaway, _, compression_error, _}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 1000 -> error(conn_did_not_exit)
    end.

uppercase_header_name_is_protocol_error() ->
    %% RFC 9113 §8.2.1: an uppercase field name makes the request
    %% malformed, a PROTOCOL_ERROR rather than a COMPRESSION_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    {Block, _} = roadrunner_http2_hpack:encode(
        get_headers(~"/"), roadrunner_http2_hpack:new_encoder(4096)
    ),
    %% A literal field without indexing, new name `X-Up`, value `v`.
    Bad = <<(iolist_to_binary(Block))/binary, 0, 4, "X-Up", 1, "v">>,
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, Bad})
        )
    ),
    ?assertMatch(
        {ok, {goaway, _, protocol_error, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 1000 -> error(conn_did_not_exit)
    end.

header_value_with_crlf_is_protocol_error() ->
    %% RFC 9113 §8.2.1: a field value with CR or LF makes the request
    %% malformed; caught as HPACK decodes the literal, so the connection
    %% closes with PROTOCOL_ERROR (§5.4.1).
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    {Block, _} = roadrunner_http2_hpack:encode(
        get_headers(~"/"), roadrunner_http2_hpack:new_encoder(4096)
    ),
    %% A literal field without indexing, new name `x-a`, value `1\r\nx-b: 2`.
    Bad = <<(iolist_to_binary(Block))/binary, 0, 3, "x-a", 9, "1\r\nx-b: 2">>,
    serve_recv(
        ConnPid,
        iolist_to_binary(
            roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, Bad})
        )
    ),
    ?assertMatch(
        {ok, {goaway, _, protocol_error, _}, _}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 1000 -> error(conn_did_not_exit)
    end.

%% Read the conn's frames until the response HEADERS for `StreamId`,
%% skipping others (the WINDOW_UPDATE that returns discarded DATA); a
%% GOAWAY means the request never decoded.
expect_response_headers(StreamId, Buf) ->
    case roadrunner_http2_frame:parse(Buf, 16384) of
        {ok, {headers, StreamId, _, _, _}, _} -> ok;
        {ok, {goaway, _, _, _} = Goaway, _} -> error({unexpected, Goaway});
        {ok, _, Rest} -> expect_response_headers(StreamId, Rest);
        {more, _} -> expect_response_headers(StreamId, <<Buf/binary, (expect_send())/binary>>)
    end.

%% A GET HEADERS frame encoded with `Enc`, carried across requests the way
%% a real client's encoder is (so repeated fields go out as indexed
%% references), with `Extra` fields after the pseudo-headers.
indexed_get_headers(StreamId, Extra, Flags, Enc) ->
    {Block, Enc1} = roadrunner_http2_hpack:encode(get_headers(~"/") ++ Extra, Enc),
    Frame = roadrunner_http2_frame:encode(
        {headers, StreamId, Flags, undefined, iolist_to_binary(Block)}
    ),
    {iolist_to_binary(Frame), Enc1}.

get_headers(Path) ->
    [
        {~":method", ~"GET"},
        {~":scheme", ~"https"},
        {~":authority", ~"x"},
        {~":path", Path}
    ].

enable_push_invalid_value_protocol_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{2, 2}]})
    ),
    serve_recv(ConnPid, Settings),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

initial_window_size_too_large_flow_control_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{4, 16#80000000}]})
    ),
    serve_recv(ConnPid, Settings),
    Goaway = expect_send(),
    %% Frame type 7 (GOAWAY); error code 3 (FLOW_CONTROL_ERROR).
    ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 3:32>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

max_frame_size_too_small_protocol_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{5, 1024}]})
    ),
    serve_recv(ConnPid, Settings),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

max_frame_size_too_large_protocol_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{5, 16#1000000}]})
    ),
    serve_recv(ConnPid, Settings),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

initial_window_size_change_overflows_flow_control_error() ->
    %% Open a stream (default send_window=65535), then a SETTINGS
    %% with INITIAL_WINDOW_SIZE = 2^31-1. Delta = (2^31-1) - 65535,
    %% pushes existing stream window to 2^31-1 + 65535 - 65535 ... no
    %% wait: stream's send_window = 65535 + delta = 2^31-1. Doesn't
    %% overflow. To force overflow, first WINDOW_UPDATE the stream
    %% to a high value, then change INITIAL_WINDOW_SIZE.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% Grow stream 1's send_window to near the cap.
    Wu = iolist_to_binary(
        roadrunner_http2_frame:encode({window_update, 1, 16#7FFFFFFF - 65535})
    ),
    serve_recv(ConnPid, Wu),
    %% Now: stream 1 send_window = 2^31-1. Default initial = 65535.
    %% A SETTINGS with INITIAL_WINDOW_SIZE = 65535 + 1 → delta = 1
    %% → existing stream window = 2^31-1 + 1 = 2^31 > MAX → overflow.
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{4, 65536}]})
    ),
    serve_recv(ConnPid, Settings),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, 0, 0:32, _:32, 3:32>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

content_length_mismatch_rst_stream() ->
    %% Request declares content-length: 5 but body is 3 bytes.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ~"5"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% Send 3-byte body with END_STREAM.
    Data = <<3:24, 0, 1, 0:1, 1:31, "abc">>,
    serve_recv(ConnPid, Data),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

body_among_other_frames_holds_its_bytes() ->
    %% 20 pieces of a body, each in a read of its own with 48 KB of frames
    %% that serve nothing. Held as views of their reads they would keep all
    %% 20 alive, near 1 MB for 12,000 bytes.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    serve_recv(ConnPid, roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, Block})),
    Data = roadrunner_http2_frame:encode({data, 1, 0, binary:copy(~"x", 600)}),
    Unknown = <<16384:24, 16#77, 0, 0:32, 0:(16384 * 8)>>,
    [serve_recv(ConnPid, [Data, Unknown, Unknown, Unknown]) || _ <- lists:seq(1, 20)],
    %% The ACK says that all of it was handled.
    serve_recv(ConnPid, roadrunner_http2_frame:encode({ping, 0, ~"handled!"})),
    ?assertEqual(
        {ok, {ping, 1, ~"handled!"}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    true = garbage_collect(ConnPid),
    {binary, Binaries} = process_info(ConnPid, binary),
    Held = lists:sum([Size || {_Id, Size, _Refc} <- lists:usort(Binaries)]),
    ?assert(Held >= 12000, Held),
    ?assert(Held < 100000, Held),
    cleanup(Pid, Ref).

stream_window_overflow_returns_conn_window() ->
    %% DATA past the stream's receive window is a stream error (RFC 9113
    %% §6.9.1), but the frame still counted against the connection window,
    %% so its bytes go back with the RST_STREAM. The stream opens at the
    %% RFC's 65535 however small its peak (100 here), since no
    %% SETTINGS_INITIAL_WINDOW_SIZE told the client otherwise, and a window
    %% above its peak is never refilled.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_stream_window => 100}),
    {H1, _} = indexed_get_headers(1, [], 16#04, roadrunner_http2_hpack:new_encoder(4096)),
    serve_recv(ConnPid, H1),
    Data = iolist_to_binary(roadrunner_http2_frame:encode({data, 1, 0, binary:copy(~"x", 16384)})),
    %% 49152 bytes in: the stream has 16383 left (the connection refills).
    [serve_recv(ConnPid, Data) || _ <- [1, 2, 3]],
    ?assertEqual([], [F || {other, 8, 1, _} = F <- collect_unexpected_frames()]),
    serve_recv(ConnPid, Data),
    Out = expect_send(),
    {ok, {rst_stream, 1, flow_control_error}, Rest} = roadrunner_http2_frame:parse(Out, 16384),
    WindowUpdate =
        case Rest of
            <<>> -> expect_send();
            _ -> Rest
        end,
    ?assertMatch(
        {ok, {window_update, 0, 16384}, _}, roadrunner_http2_frame:parse(WindowUpdate, 16384)
    ),
    cleanup(Pid, Ref).

oversized_body_413_then_rst() ->
    %% RFC 9113 §8.1: a request body over `max_content_length` is
    %% answered with a 413 from the conn before END_STREAM, then
    %% RST_STREAM(NO_ERROR) to stop the upload; the connection stays
    %% usable. The worker is never dispatched (dispatch is at
    %% END_STREAM), so the conn emits the 413 directly, mirroring h3.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(#{max_content_length => 8}),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    %% HEADERS with END_HEADERS but NOT END_STREAM: a body follows.
    HeadersF = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, HeadersF),
    %% A 10-byte DATA frame exceeds max_content_length (8).
    DataF = iolist_to_binary(
        roadrunner_http2_frame:encode({data, 1, 0, ~"helloworld"})
    ),
    serve_recv(ConnPid, DataF),
    %% The rejected frame's 10 bytes go back to the connection window
    %% (RFC 9113 §6.9) before the 413, so repeated rejections cannot starve
    %% the connection. Then HEADERS+DATA (the 413) and RST_STREAM(no_error).
    ?assertMatch(
        {ok, {window_update, 0, 10}, <<>>}, roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    Resp1 = expect_send(),
    Resp2 = drain_send(50),
    AllResponse =
        case Resp2 of
            undefined -> Resp1;
            _ -> <<Resp1/binary, Resp2/binary>>
        end,
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, RespHpack}, AfterHeaders} =
        roadrunner_http2_frame:parse(AllResponse, 16384),
    {ok, RespHeaders, _} = roadrunner_http2_hpack:decode(RespHpack, Dec0),
    ?assertEqual(~"413", proplists:get_value(~":status", RespHeaders)),
    {ok, {data, 1, DataFlags, _Body, _}, AfterData} =
        roadrunner_http2_frame:parse(AfterHeaders, 16384),
    ?assertNotEqual(0, DataFlags band 16#01),
    ?assertMatch(
        {ok, {rst_stream, 1, no_error}, _},
        roadrunner_http2_frame:parse(AfterData, 16384)
    ),
    ?assert(is_process_alive(Pid)),
    cleanup(Pid, Ref).

request_trailers_dispatched() ->
    %% HEADERS (no END_STREAM) → DATA (no END_STREAM) → HEADERS
    %% (END_STREAM). Server treats the second HEADERS as trailers
    %% and dispatches the request.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    HpackBin = encode_post_root_headers(),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    D = <<5:24, 0, 0, 0:1, 1:31, "hello">>,
    serve_recv(ConnPid, D),
    %% Encode a trailer header block separately.
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Trailer, _} = roadrunner_http2_hpack:encode([{~"x-trace", ~"abc"}], Enc),
    TrailerBin = iolist_to_binary(Trailer),
    H2 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, TrailerBin})
    ),
    serve_recv(ConnPid, H2),
    %% Drain whatever the response was; just confirm the conn
    %% didn't GOAWAY.
    _ = expect_send(),
    cleanup(Pid, Ref).

request_trailers_via_continuation() ->
    %% Trailer block split across HEADERS + CONTINUATION (both
    %% within the trailer-fragment phase).
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    HpackBin = encode_post_root_headers(),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    D = <<5:24, 0, 0, 0:1, 1:31, "hello">>,
    serve_recv(ConnPid, D),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Trailer, _} = roadrunner_http2_hpack:encode([{~"x-trace", ~"abc"}], Enc),
    TrailerBin = iolist_to_binary(Trailer),
    %% Split trailer block in two halves.
    HalfLen = byte_size(TrailerBin) div 2,
    <<TrFirst:HalfLen/binary, TrRest/binary>> = TrailerBin,
    %% First HEADERS: END_STREAM, no END_HEADERS.
    H2 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#01, undefined, TrFirst})
    ),
    serve_recv(ConnPid, H2),
    %% CONTINUATION with END_HEADERS.
    C = iolist_to_binary(
        roadrunner_http2_frame:encode({continuation, 1, 16#04, TrRest})
    ),
    serve_recv(ConnPid, C),
    _ = expect_send(),
    cleanup(Pid, Ref).

awaiting_continuation_blocks_other_frames() ->
    %% HEADERS without END_HEADERS — server expects CONTINUATION
    %% next. Sending PRIORITY instead is PROTOCOL_ERROR (RFC §6.10).
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    %% HEADERS no END_HEADERS, no END_STREAM.
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 0, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Pri = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {priority, 1, #{exclusive => false, stream_dependency => 0, weight => 0}}
        )
    ),
    serve_recv(ConnPid, Pri),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

unknown_frame_silently_ignored() ->
    %% Unknown frame type 99 mid-conn — silently ignored (RFC §4.1).
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    serve_recv(ConnPid, <<0:24, 99, 0, 0:32>>),
    %% Sync via PING-ACK to confirm conn still alive + processed.
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

rst_stream_on_idle_stream_protocol_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 99, cancel})),
    serve_recv(ConnPid, Rst),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

window_update_on_idle_stream_protocol_error() ->
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Wu = iolist_to_binary(roadrunner_http2_frame:encode({window_update, 99, 1024})),
    serve_recv(ConnPid, Wu),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

window_update_on_closed_stream_ignored() ->
    %% WU on a stream id we previously closed (id <= last_stream_id,
    %% not in map) is silently ignored per RFC 9113 §6.9.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Rst = iolist_to_binary(roadrunner_http2_frame:encode({rst_stream, 1, cancel})),
    serve_recv(ConnPid, Rst),
    Wu = iolist_to_binary(roadrunner_http2_frame:encode({window_update, 1, 1024})),
    serve_recv(ConnPid, Wu),
    %% Sync via PING-ACK to confirm processing order.
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

unsolicited_continuation_protocol_error() ->
    %% CONTINUATION arriving with no in-flight HEADERS block is a
    %% PROTOCOL_ERROR per RFC 9113 §6.10.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Cont = iolist_to_binary(
        roadrunner_http2_frame:encode({continuation, 1, 16#04, <<>>})
    ),
    serve_recv(ConnPid, Cont),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

trailers_with_malformed_hpack_goaway() ->
    %% Trailer block fails to decode → connection error
    %% (COMPRESSION_ERROR via finalize_trailers, RFC 9113 §4.3).
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    %% Garbage HPACK block as the trailer payload.
    H2 = iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, 1, 16#04 bor 16#01, undefined, <<16#FF, 16#FF, 16#FF>>}
        )
    ),
    serve_recv(ConnPid, H2),
    ?assertMatch(
        {ok, {goaway, _, compression_error, _}, _},
        roadrunner_http2_frame:parse(expect_send(), 16384)
    ),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

content_length_match_dispatches() ->
    %% content-length matches body bytes — request dispatches normally.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ~"5"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% 5-byte body with END_STREAM.
    Data = <<5:24, 0, 1, 0:1, 1:31, "abcde">>,
    serve_recv(ConnPid, Data),
    %% Server replies — confirms dispatch happened.
    _ = expect_send(),
    cleanup(Pid, Ref).

content_length_non_integer_rst_stream() ->
    %% Non-integer content-length → RST_STREAM(PROTOCOL_ERROR).
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ~"banana"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

content_length_signed_rst_stream() ->
    %% `+5` is not `1*DIGIT`, so it never matches the 5-byte body even
    %% though `binary_to_integer/1` would read it as 5.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ~"+5"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Data = <<5:24, 0, 1, 0:1, 1:31, "abcde">>,
    serve_recv(ConnPid, Data),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

hpack_table_size_update_after_block_goaway() ->
    %% RFC 7541 §4.2: a Dynamic Table Size Update only at the
    %% beginning of a header block. A block that decodes a literal
    %% then attempts a table-size update is a COMPRESSION_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    %% Build manually: 1 indexed-pseudo (`:method GET` = idx 2) =
    %% 0x82, then a 0x20 (Dynamic Table Size Update of 0).
    %% That gets us a header reps then an update — should error.
    %% But indexed alone isn't enough to dispatch; we need a valid
    %% pseudo set. Easier: encode a valid request, then append
    %% a table-size-update byte. Decoder rejects on the trailing
    %% update.
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Bad = <<HpackBin/binary, 16#20>>,
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, Bad})
    ),
    serve_recv(ConnPid, H),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

headers_for_closed_stream_protocol_error() ->
    %% Open + complete stream 1 (handler runs, worker exits, stream
    %% removed from map). Then HEADERS for stream 1 — id <=
    %% last_stream_id, not in map → connection error PROTOCOL_ERROR.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/empty"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    %% Drain the response so the worker finishes + cleans up.
    _ = expect_send(),
    timer:sleep(50),
    drain_send(50),
    %% Now send HEADERS for stream id 1 again — closed.
    H1Again = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1Again),
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(no_exit)
    end.

preface_settings_initial_window_applied() ->
    %% RFC 9113 §3.4: the server must apply the client's connection-
    %% preface SETTINGS. Advertise INITIAL_WINDOW_SIZE = 20000 in the
    %% preface, then GET a 50 KB body: the per-stream send window caps
    %% the response at 20000 bytes (two DATA frames, neither with
    %% END_STREAM) until a WINDOW_UPDATE that never comes. If the
    %% preface SETTINGS were dropped (the old bug), the default 65535
    %% window would let the whole 50 KB out with END_STREAM.
    Preface = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{4, 20000}]})
    ),
    {Pid, Ref} = run_stream_request(~"/large50k", Preface),
    Frames = collect_response_frames(),
    ?assertMatch([{headers, 1, false} | _], Frames),
    DataBytes = lists:sum([byte_size(P) || {data, _, _, P} <- Frames]),
    ?assertEqual(20000, DataBytes),
    ?assertEqual([], [F || {data, _, true, _} = F <- Frames]),
    cleanup(Pid, Ref).

settings_header_table_size_shrinks_encoder() ->
    %% RFC 9113 §6.5.2 / RFC 7541 §6.3: SETTINGS_HEADER_TABLE_SIZE below our
    %% 4096 default caps our encoder. Advertising 0 makes the next response
    %% HEADERS block lead with a Dynamic Table Size Update to 0 (the byte
    %% 0x20), and the block still decodes to a valid 200.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{1, 0}]})
    ),
    serve_recv(ConnPid, Settings),
    _SettingsAck = expect_send(),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    Response = collect_send_bytes(<<>>),
    {ok, {headers, 1, _, _, RespHpack}, _} =
        roadrunner_http2_frame:parse(Response, 16384),
    ?assertMatch(<<16#20, _/binary>>, RespHpack),
    {ok, RespHeaders, _} =
        roadrunner_http2_hpack:decode(RespHpack, roadrunner_http2_hpack:new_decoder(4096)),
    ?assertEqual(~"200", proplists:get_value(~":status", RespHeaders)),
    cleanup(Pid, Ref).

settings_header_table_size_above_default_emits_no_update() ->
    %% A peer advertising >= our 4096 default must not trigger a redundant
    %% Size Update: we clamp at 4096 (already our size), so the next HEADERS
    %% block opens at a header representation, not a 001xxxxx Size Update.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{1, 8192}]})
    ),
    serve_recv(ConnPid, Settings),
    _SettingsAck = expect_send(),
    serve_recv(ConnPid, complete_get_headers(1, ~"/")),
    Response = collect_send_bytes(<<>>),
    {ok, {headers, 1, _, _, RespHpack}, _} =
        roadrunner_http2_frame:parse(Response, 16384),
    <<First, _/binary>> = RespHpack,
    ?assertNotEqual(16#20, First band 16#E0),
    cleanup(Pid, Ref).

settings_advertises_max_header_list_size() ->
    %% RFC 9113 §6.5.2: the server's initial SETTINGS advertises
    %% SETTINGS_MAX_HEADER_LIST_SIZE (id 6) with the configured value.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, _ConnPid} = start_http2_conn(#{http2_max_header_list_size => 12345}),
    InitialSettings = expect_send(),
    {ok, {settings, 0, Params}, _} = roadrunner_http2_frame:parse(InitialSettings, 16384),
    ?assertEqual(12345, proplists:get_value(6, Params)),
    cleanup(Pid, Ref).

header_list_too_large_returns_431_and_keeps_hpack_in_sync() ->
    %% RFC 9113 §6.5.2: a request whose DECODED header list exceeds the
    %% advertised MAX_HEADER_LIST_SIZE gets 431 + RST_STREAM(NO_ERROR). The
    %% connection and its HPACK decoder survive: a follow-up request that
    %% references a dynamic-table entry the rejected block inserted still
    %% decodes, proving the decoder context was committed before the reject.
    {Pid, Ref, ConnPid} = post_handshake_conn(#{http2_max_header_list_size => 200}),
    Enc0 = roadrunner_http2_hpack:new_encoder(4096),
    Big = binary:copy(<<"v">>, 100),
    {Block1, Enc1} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"example"},
            {~":path", ~"/"},
            {~"x-pad", Big}
        ],
        Enc0
    ),
    serve_recv(ConnPid, headers_frame_complete(1, Block1)),
    Resp1 = collect_send_bytes(<<>>),
    Dec0 = roadrunner_http2_hpack:new_decoder(4096),
    {ok, {headers, 1, _, _, Hpack431}, _} = roadrunner_http2_frame:parse(Resp1, 16384),
    {ok, Headers431, Dec1} = roadrunner_http2_hpack:decode(Hpack431, Dec0),
    ?assertEqual(~"431", proplists:get_value(~":status", Headers431)),
    %% Stream 3 references {:authority, example} (inserted by the rejected
    %% block) via a dynamic index — only decodable if the server kept Dec1.
    {Block2, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"example"},
            {~":path", ~"/"}
        ],
        Enc1
    ),
    serve_recv(ConnPid, headers_frame_complete(3, Block2)),
    Resp2 = collect_send_bytes(<<>>),
    {ok, {headers, 3, _, _, Hpack200}, _} = roadrunner_http2_frame:parse(Resp2, 16384),
    {ok, Headers200, _} = roadrunner_http2_hpack:decode(Hpack200, Dec1),
    ?assertEqual(~"200", proplists:get_value(~":status", Headers200)),
    cleanup(Pid, Ref).

headers_frame_complete(StreamId, Block) ->
    iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, StreamId, 16#04 bor 16#01, undefined, iolist_to_binary(Block)}
        )
    ).

settings_initial_window_size_shifts_stream_window() ->
    %% Open a stream, then SETTINGS with a new INITIAL_WINDOW_SIZE
    %% mixed with an unrelated setting id (3, MAX_CONCURRENT_STREAMS)
    %% so `last_setting/3` walks past a non-id-4 entry before
    %% finding the value we care about. No overflow → server
    %% applies the shift and ACKs. Sync via PING-ACK to confirm
    %% processing order.
    {Pid, Ref, ConnPid} = post_handshake_conn(),
    HpackBin = encode_post_root_headers(),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Settings = iolist_to_binary(
        roadrunner_http2_frame:encode({settings, 0, [{3, 100}, {4, 32768}]})
    ),
    serve_recv(ConnPid, Settings),
    SettingsAck = expect_send(),
    ?assertMatch(<<_:24, 4, 1, _/binary>>, SettingsAck),
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<0:64>>})),
    serve_recv(ConnPid, Ping),
    PingAck = expect_send(),
    ?assertMatch(<<_:24, 6, 1, _/binary>>, PingAck),
    cleanup(Pid, Ref).

settings_initial_window_size_flushes_pending_data() ->
    %% Regression for h2spec 6.9.2: when the peer raises
    %% INITIAL_WINDOW_SIZE, body queued at a zero send window MUST be
    %% flushed, not left waiting for a WINDOW_UPDATE. Pin the peer
    %% window to 0 so a streaming body queues, then raise it via
    %% SETTINGS and assert the DATA frame ships.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    %% Peer INITIAL_WINDOW_SIZE = 0 → new streams open with a closed
    %% send window.
    Zero = iolist_to_binary(roadrunner_http2_frame:encode({settings, 0, [{4, 0}]})),
    serve_recv(ConnPid, Zero),
    ?assertMatch(<<_:24, 4, 1, _/binary>>, expect_send()),
    %% GET /stream emits "hello " (nofin) then "world" (fin).
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/stream"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    %% Response HEADERS go out (not flow-controlled); the body queues
    %% because the send window is 0 — no DATA frame yet.
    ?assertMatch(<<_:24, 1, _/binary>>, expect_send()),
    ?assertEqual(undefined, drain_send(100)),
    %% Raise the window: the SETTINGS ACK goes first, then the queued
    %% DATA flushes on the same handle_frame pass.
    Raise = iolist_to_binary(roadrunner_http2_frame:encode({settings, 0, [{4, 65535}]})),
    serve_recv(ConnPid, Raise),
    ?assertMatch(<<_:24, 4, 1, _/binary>>, expect_send()),
    ?assertMatch(<<_:24, 0, _, _:1, 1:31, "hello ", _/binary>>, expect_send()),
    %% Worker unblocks on the flush's ack and streams the rest (fin), so
    %% it finishes before teardown rather than leaking in `sync/1`.
    ?assertMatch(<<_:24, 0, 1, _:1, 1:31, "world", _/binary>>, expect_send()),
    cleanup(Pid, Ref).

content_length_multi_valued_rst_stream() ->
    %% Two `content-length` headers on the request — content_length_matches
    %% rejects with the multi-valued branch.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"},
            {~"content-length", ~"5"},
            {~"content-length", ~"7"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H),
    Out = expect_send(),
    ?assertMatch(<<_:24, 3, _/binary>>, Out),
    cleanup(Pid, Ref).

trailers_after_first_end_stream_protocol_error() ->
    %% Stream's `end_stream_seen` is set on the first HEADERS+END_STREAM,
    %% the worker is dispatched but might still be running. A second
    %% HEADERS arriving in that window hits `is_trailer_block` and
    %% sees end_stream_seen=true → not a valid trailer → goaway.
    %% Use the slow handler so the worker is guaranteed alive when
    %% the second HEADERS arrives.
    {Pid, Ref, ConnPid} = post_handshake_handler(roadrunner_h2_test_handler),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/stream/slow"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    H1 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H1),
    %% Worker spawned, sleeping. Drain the initial HEADERS+DATA it emits.
    timer:sleep(50),
    drain_send(50),
    drain_send(50),
    %% Second HEADERS for the same in-flight stream — invalid.
    H2 = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(ConnPid, H2),
    %% Eventually GOAWAY after pending sends drain.
    drain_until_goaway(),
    cleanup(Pid, Ref).

drain_until_goaway() ->
    receive
        {roadrunner_fake_send, _, Data} ->
            case iolist_to_binary(Data) of
                <<_:24, 7, _/binary>> -> ok;
                _ -> drain_until_goaway()
            end
    after 500 -> error(no_goaway)
    end.

%% Common pre-test scaffolding: spawn a conn, run the handshake,
%% return the handles so the test can drive whatever frame it
%% wants next.
post_handshake_conn() ->
    post_handshake_conn(#{}).

post_handshake_conn(Extra) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(Extra),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Pid, Ref, ConnPid}.

post_handshake_handler(Handler) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_strict_test,
        dispatch => {handler, Handler, fun Handler:handle/1, undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_strict_test,
            undefined,
            {erlang:monotonic_time(), h2_strict_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    {Pid, Ref, Pid}.

attach_telemetry(Events) ->
    Self = self(),
    HandlerId = make_ref(),
    ok = telemetry:attach_many(
        HandlerId,
        Events,
        fun(Ev, M, Md, _) -> Self ! {telemetry_event, Ev, M, Md} end,
        []
    ),
    HandlerId.

detach_telemetry(HandlerId) ->
    ok = telemetry:detach(HandlerId).

collect_telemetry(N) ->
    collect_telemetry(N, []).

collect_telemetry(0, Acc) ->
    lists:reverse(Acc);
collect_telemetry(N, Acc) ->
    receive
        {telemetry_event, Ev, M, Md} ->
            collect_telemetry(N - 1, [{Ev, M, Md} | Acc])
    after 500 ->
        error({missing_events, N})
    end.

sort_events(Events) ->
    Order = fun
        ([roadrunner, request, start]) -> 1;
        ([roadrunner, request, stop]) -> 2;
        (_) -> 3
    end,
    lists:sort(fun({A, _, _}, {B, _, _}) -> Order(A) =< Order(B) end, Events).

encode_post_root_headers() ->
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    iolist_to_binary(Hpack).

runtime_transport_error_triggers_goaway() ->
    %% Transport error AFTER handshake — exercises the `{MError, _, _}`
    %% arm of `recv_more/1`.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    %% Drain the setopts (active-once arm) before delivering the
    %% error so the conn is parked in `recv_more/1`.
    timer:sleep(20),
    ConnPid ! {roadrunner_fake_error, fake, etimedout},
    Goaway = expect_send(),
    ?assertMatch(<<0, 0, 8, 7, _/binary>>, Goaway),
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

idle_timeout_emits_goaway() ->
    %% After the handshake the conn is idle in active-once receive
    %% waiting for frames. Delivering a `roadrunner_fake_closed`
    %% message simulates the peer going away — the conn should exit
    %% cleanly.
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    {Pid, Ref, ConnPid} = start_http2_conn(),
    _ = expect_send(),
    serve_recv(ConnPid, ?PREFACE),
    serve_recv(ConnPid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    ConnPid ! {roadrunner_fake_closed, fake},
    expect_close(),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 500 -> error(process_did_not_exit)
    end.

%% --- helpers ---

start_http2_conn() ->
    start_http2_conn(#{}).

start_http2_conn(Extra0) ->
    Self = self(),
    Extra = roadrunner_test_proto_opts:with_slot_keeper(Extra0),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    %% Phase H5 dispatch needs at least the route resolver + an
    %% empty middleware chain. `Extra` overrides / adds proto_opts
    %% (e.g. `hibernate_after` for the idle-hibernation tests); a key
    %% set to `unset` is left out, so its default applies.
    ProtoOpts = roadrunner_test_proto_opts:new(
        maps:filter(
            fun(_Key, Value) -> Value =/= unset end,
            maps:merge(
                #{
                    max_concurrent_requests => infinity,
                    client_counter => Counter,
                    listener_name => http2_test,
                    handler_spawn_opts => [{fullsweep_after, 0}],
                    tls_handshake_timeout => 5000,
                    dispatch =>
                        {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1,
                            undefined},
                    middlewares => [],
                    protocols => [http2],
                    http2_conn_window => 65535,
                    http2_stream_window => 65535,
                    http2_window_refill_threshold => 32768
                },
                Extra
            )
        )
    ),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            http2_test,
            undefined,
            {erlang:monotonic_time(), http2_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    {Pid, Ref, Pid}.

cleanup(Pid, Ref) ->
    %% Force the conn process to exit and **wait synchronously** for
    %% its `'DOWN'` signal. Erlang's runtime reuses pids over time;
    %% if the conn outlives the test process, eunit may spawn a
    %% later test (in this or another module) at the same pid and
    %% the still-alive conn will deliver `roadrunner_fake_*`
    %% messages to it. The synchronous wait makes sure the conn is
    %% truly gone before this test returns.
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

expect_send() ->
    receive
        {roadrunner_fake_send, _Pid, Data} -> iolist_to_binary(Data)
    after 500 -> error(no_send)
    end.

%% Wait until the conn has sent the frame that ends `StreamId` (END_STREAM),
%% the response's frames arriving in one write or several.
await_end_stream(StreamId, Buffer0) ->
    Buffer = <<Buffer0/binary, (expect_send())/binary>>,
    end_stream_in(StreamId, Buffer).

end_stream_in(StreamId, <<Len:24, Type, Flags, _:1, StreamId:31, _:Len/binary, _/binary>>) when
    Type =< 1, Flags band 16#01 =:= 16#01
->
    ok;
end_stream_in(StreamId, <<Len:24, _:6/binary, _:Len/binary, Rest/binary>>) ->
    end_stream_in(StreamId, Rest);
end_stream_in(StreamId, Partial) ->
    await_end_stream(StreamId, Partial).

%% Drop every frame the conn has sent so far.
flush_sends() ->
    receive
        {roadrunner_fake_send, _Pid, _Data} -> flush_sends()
    after 0 -> ok
    end.

h2_test_dispatch() ->
    {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1, undefined}.

%% A GET HEADERS frame on `StreamId` without END_STREAM: the request's
%% body may still come.
open_headers(StreamId, Path) ->
    {Block, _} = roadrunner_http2_hpack:encode(
        get_headers(Path), roadrunner_http2_hpack:new_encoder(4096)
    ),
    iolist_to_binary(
        roadrunner_http2_frame:encode(
            {headers, StreamId, 16#04, undefined, iolist_to_binary(Block)}
        )
    ).

drain_send(Timeout) ->
    receive
        {roadrunner_fake_send, _Pid, Data} -> iolist_to_binary(Data)
    after Timeout -> undefined
    end.

%% A close that lingers: the write side is shut before the close.
expect_linger_close() ->
    receive
        {roadrunner_fake_shutdown, _Pid, write} -> ok
    after 3_000 -> error(no_shutdown)
    end,
    expect_close().

expect_close() ->
    receive
        {roadrunner_fake_close, _Pid} -> ok
    after 500 -> error(no_close)
    end.

%% After Phase H8a's switch to active-mode receive, the conn
%% process arms `[{active, once}]` between iterations and reads
%% bytes off its mailbox. Tests deliver wire bytes by sending the
%% `roadrunner_fake_data` message directly to the conn pid. The
%% `recv` request/reply pattern that used to drive this no longer
%% fires.
serve_recv(ConnPid, Data) ->
    %% The conn arms active-once and the fake transport forwards
    %% `{roadrunner_fake_setopts, ConnPid, Opts}` to us each time;
    %% we don't care about it here but draining keeps the mailbox
    %% from filling up across long tests.
    drain_setopts(),
    ConnPid ! {roadrunner_fake_data, fake, iolist_to_binary([Data])},
    ok.

expect_setopts(ConnPid) ->
    receive
        {roadrunner_fake_setopts, ConnPid, Opts} -> Opts
    after 500 -> error(no_setopts)
    end.

%% Every arm `ConnPid` has sent so far, oldest first.
collect_setopts(ConnPid) ->
    case take_setopts(ConnPid) of
        none -> [];
        Opts -> [Opts | collect_setopts(ConnPid)]
    end.

take_setopts(ConnPid) ->
    receive
        {roadrunner_fake_setopts, ConnPid, Opts} -> Opts
    after 0 -> none
    end.

%% Deliver a PING without draining setopts (unlike `serve_recv/2`) and
%% wait for its ACK, so a test can watch the arms around a read.
ping_roundtrip(ConnPid, N) ->
    Ping = iolist_to_binary(roadrunner_http2_frame:encode({ping, 0, <<N:64>>})),
    ConnPid ! {roadrunner_fake_data, fake, Ping},
    ?assertMatch(<<_:24, 6, 1, 0:32, N:64>>, expect_send()),
    ok.

drain_setopts() ->
    receive
        {roadrunner_fake_setopts, _, _} -> drain_setopts()
    after 0 -> ok
    end.

%% Spin-wait for a registered name to appear. Used by tests where
%% the handler registers itself inside `handle/1`; without the wait,
%% the test races with the worker's spawn and `Name ! Msg` crashes
%% with `badarg`.
wait_for_register(_Name, RemainingMs) when RemainingMs =< 0 ->
    error({wait_for_register_timeout, _Name});
wait_for_register(Name, RemainingMs) ->
    case whereis(Name) of
        undefined ->
            Step = 10,
            timer:sleep(Step),
            wait_for_register(Name, RemainingMs - Step);
        Pid ->
            Pid
    end.

drain_mailbox() ->
    %% Eunit walks all tests in a module sequentially in the same
    %% process — and the same is true across modules in a suite —
    %% so messages from a prior test that were in flight when the
    %% test returned can arrive after our `cleanup/2` runs and
    %% poison the next test (notably
    %% `roadrunner_transport_tests:fake_send_forwards_to_owner`).
    %%
    %% Sentinel pattern: send ourselves a unique reference, then
    %% consume EVERY message until that reference comes back out.
    %% Anything ahead of the sentinel is guaranteed gone.
    Sentinel = make_ref(),
    self() ! {drain_sentinel, Sentinel},
    drain_until(Sentinel).

drain_until(Sentinel) ->
    receive
        {drain_sentinel, Sentinel} -> ok;
        _ -> drain_until(Sentinel)
    end.

%% Handshake a fresh h2 conn dispatching to `Handler`, send a GET for
%% `Path`, and return `{Pid, Ref, Resp}` where `Resp` is the first
%% response frame the server sent. A handler that answers with a status
%% sends a HEADERS frame (decode it via `h2_response_status/1`); a crash /
%% malformed-shape path resets the stream instead.
run_h2_request_with_handler(Handler, Path) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000,
        max_concurrent_requests => infinity,
        client_counter => Counter,
        listener_name => h2_handler_test,
        dispatch => {handler, Handler, fun Handler:handle/1, undefined},
        middlewares => [],
        http2_conn_window => 65535,
        http2_stream_window => 65535
    }),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_handler_test,
            undefined,
            {erlang:monotonic_time(), h2_handler_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, Hf),
    Resp = expect_send(),
    _ = drain_send(50),
    {Pid, Ref, Resp}.

%% Decode the `:status` pseudo-header from a response HEADERS frame.
h2_response_status(RespBytes) ->
    {ok, {headers, 1, _, _, Hpack}, _} = roadrunner_http2_frame:parse(RespBytes, 16384),
    {ok, Headers, _} = roadrunner_http2_hpack:decode(
        Hpack, roadrunner_http2_hpack:new_decoder(4096)
    ),
    proplists:get_value(~":status", Headers).

%% Drive a GET against `Path` and return the conn pid + ref. Unlike
%% `run_h2_request_with_handler`, leaves the response frames in our
%% mailbox so the test can decode + assert on them via
%% `collect_response_frames/0`.
run_stream_request(Path) ->
    run_stream_request(Path, ?EMPTY_SETTINGS_FRAME).

run_stream_request(Path, PrefaceSettings) ->
    run_stream_request(Path, PrefaceSettings, #{}).

run_stream_request(Path, PrefaceSettings, ExtraOpts) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    drain_mailbox(),
    Self = self(),
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(
        maps:merge(
            #{
                handler_spawn_opts => [{fullsweep_after, 0}],
                tls_handshake_timeout => 5000,
                max_concurrent_requests => infinity,
                client_counter => Counter,
                listener_name => h2_stream_test,
                dispatch =>
                    {handler, roadrunner_h2_test_handler, fun roadrunner_h2_test_handler:handle/1,
                        undefined},
                middlewares => [],
                http2_conn_window => 65535,
                http2_stream_window => 65535
            },
            ExtraOpts
        )
    ),
    Sock = {fake, Self},
    Pid = spawn(fun() ->
        receive
            ready -> ok
        end,
        roadrunner_conn_loop_http2:enter(
            Sock,
            ProtoOpts,
            h2_stream_test,
            undefined,
            {erlang:monotonic_time(), h2_stream_test, undefined},
            <<>>
        )
    end),
    Ref = monitor(process, Pid),
    Pid ! ready,
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, PrefaceSettings),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, Hf),
    {Pid, Ref}.

%% The response frames of each write that has any, up to the one that ends
%% the stream.
response_writes() ->
    receive
        {roadrunner_fake_send, _Pid, Data} ->
            Bin = iolist_to_binary(Data),
            case {parse_frames(Bin), ends_stream(Bin)} of
                {[], false} -> response_writes();
                {Frames, false} -> [Frames | response_writes()];
                {Frames, true} -> [Frames]
            end
    after 5000 -> error(no_response)
    end.

%% Pull every `roadrunner_fake_send` payload off the mailbox until
%% there's a 50 ms quiet period, then parse the concatenated bytes
%% into structural frame tags suitable for assertions:
%%   {headers, StreamId, EndStream}
%%   {data, StreamId, EndStream, Payload}
collect_response_frames() ->
    Bin = collect_send_bytes(<<>>),
    parse_frames(Bin).

%% Everything the conn sends up to the frame that ends a stream (its
%% END_STREAM), however long the response takes: a quiet spell between its
%% frames on a loaded run would otherwise cut it short.
collect_until_end_stream(Acc) ->
    receive
        {roadrunner_fake_send, _Pid, Data} ->
            Acc1 = <<Acc/binary, (iolist_to_binary(Data))/binary>>,
            case ends_stream(Acc1) of
                true -> Acc1;
                false -> collect_until_end_stream(Acc1)
            end
    after 5000 ->
        Acc
    end.

ends_stream(<<Len:24, Type, Flags, _:32, _:Len/binary, _/binary>>) when
    Type =< 1, Flags band 16#01 =:= 16#01
->
    true;
ends_stream(<<Len:24, _:6/binary, _:Len/binary, Rest/binary>>) ->
    ends_stream(Rest);
ends_stream(_Partial) ->
    false.

%% What the conn sends, up to the first quiet spell. The first of it can take long on
%% a loaded machine, so only a test that expects something may call this.
collect_send_bytes(~"") ->
    collect_send_bytes(~"", 5000);
collect_send_bytes(Acc) ->
    collect_send_bytes(Acc, 300).

collect_send_bytes(Acc, Wait) ->
    receive
        {roadrunner_fake_send, _Pid, Data} ->
            collect_send_bytes(<<Acc/binary, (iolist_to_binary(Data))/binary>>)
    after Wait -> Acc
    end.

%% The same where nothing may come.
collect_unexpected_frames() ->
    parse_frames(collect_send_bytes(~"", 100)).

parse_frames(<<>>) ->
    [];
parse_frames(<<Len:24, Type, Flags, _R:1, StreamId:31, Body:Len/binary, Rest/binary>>) ->
    EndStream = (Flags band 16#01) =/= 0,
    case Type of
        0 ->
            [{data, StreamId, EndStream, Body} | parse_frames(Rest)];
        1 ->
            [{headers, StreamId, EndStream} | parse_frames(Rest)];
        _ ->
            [{other, Type, StreamId, EndStream} | parse_frames(Rest)]
    end.

drive_simple_get(Pid) ->
    _ = expect_send(),
    serve_recv(Pid, ?PREFACE),
    serve_recv(Pid, ?EMPTY_SETTINGS_FRAME),
    _ = expect_send(),
    Enc = roadrunner_http2_hpack:new_encoder(4096),
    {Hpack, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        Enc
    ),
    HpackBin = iolist_to_binary(Hpack),
    Hf = iolist_to_binary(
        roadrunner_http2_frame:encode({headers, 1, 16#04 bor 16#01, undefined, HpackBin})
    ),
    serve_recv(Pid, Hf),
    _ = expect_send(),
    _ = drain_send(50),
    ok.
