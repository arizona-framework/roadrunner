-module(roadrunner_property_SUITE).
-moduledoc """
Common Test suite that drives PropEr (or any other property tester
on the path) via OTP's `ct_property_test` integration. Properties live
in `test/property_test/` — `init_per_suite/1` compiles them at runtime
with the right `-D…` macro so the same `?FORALL` expansions work
regardless of which tool was found.

Add a new property:

1. Drop `*_props.erl` into `test/property_test/`.
2. Add the test case here that calls
   `ct_property_test:quickcheck(<module>:<prop>(), Config)`.
""".

-include_lib("common_test/include/ct.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    percent_roundtrip/1,
    encode_output_is_unreserved_or_percent/1,
    qs_parse_encode_roundtrip/1,
    hpack_encoder_finds_what_a_full_search_finds/1,
    cookie_parse_never_crashes/1,
    cookie_parse_returns_well_formed_pairs/1,
    http1_parse_request_line_never_crashes/1,
    http1_parse_header_name_matches_reference/1,
    http1_parse_headers_never_crashes/1,
    http1_parse_request_never_crashes/1,
    http1_parse_chunk_never_crashes/1,
    http1_parse_request_line_incremental/1,
    http1_parse_request_incremental/1,
    http1_parse_chunk_incremental/1,
    loop_terminates_normal_on_random_inputs/1,
    loop_request_start_and_stop_share_request_id/1,
    http2_writes_together_as_one_by_one/1,
    router_param_bindings_round_trip/1,
    router_path_segments/1,
    router_path_is_one_spelling/1,
    quic_varint_round_trips/1,
    quic_aead_round_trips/1,
    quic_amp_invariants/1,
    quic_ack_range_invariants/1,
    quic_loss_rtt_pto_invariants/1,
    quic_loss_classification_invariants/1,
    quic_cc_newreno_invariants/1,
    quic_flow_invariants/1,
    quic_flow_marks/1,
    quic_backlog_limits/1,
    quic_tls_handshake_round_trips/1,
    quic_transport_params_round_trips/1,
    quic_tls_hello_parse_never_crashes/1,
    quic_tls_auth_certificate_verify_roundtrips/1,
    quic_stream_reassembles/1,
    quic_stream_reassembles_large_pieces/1,
    h3_request_reads_the_same_in_any_split/1,
    h3_control_stream_reads_the_same_in_any_split/1,
    grpc_frame_round_trips/1,
    grpc_status_message_round_trips/1,
    grpc_timeout_parse_never_crashes/1,
    json_is_what_the_standard_library_writes/1,
    route_keeper_model/1
]).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        percent_roundtrip,
        encode_output_is_unreserved_or_percent,
        qs_parse_encode_roundtrip,
        hpack_encoder_finds_what_a_full_search_finds,
        cookie_parse_never_crashes,
        cookie_parse_returns_well_formed_pairs,
        http1_parse_request_line_never_crashes,
        http1_parse_header_name_matches_reference,
        http1_parse_headers_never_crashes,
        http1_parse_request_never_crashes,
        http1_parse_chunk_never_crashes,
        http1_parse_request_line_incremental,
        http1_parse_request_incremental,
        http1_parse_chunk_incremental,
        loop_terminates_normal_on_random_inputs,
        loop_request_start_and_stop_share_request_id,
        http2_writes_together_as_one_by_one,
        router_param_bindings_round_trip,
        router_path_segments,
        router_path_is_one_spelling,
        quic_varint_round_trips,
        quic_aead_round_trips,
        quic_amp_invariants,
        quic_ack_range_invariants,
        quic_loss_rtt_pto_invariants,
        quic_loss_classification_invariants,
        quic_cc_newreno_invariants,
        quic_flow_invariants,
        quic_flow_marks,
        quic_backlog_limits,
        quic_tls_handshake_round_trips,
        quic_transport_params_round_trips,
        quic_tls_hello_parse_never_crashes,
        quic_tls_auth_certificate_verify_roundtrips,
        quic_stream_reassembles,
        quic_stream_reassembles_large_pieces,
        h3_request_reads_the_same_in_any_split,
        h3_control_stream_reads_the_same_in_any_split,
        grpc_frame_round_trips,
        grpc_status_message_round_trips,
        grpc_timeout_parse_never_crashes,
        json_is_what_the_standard_library_writes,
        route_keeper_model
    ].

init_per_suite(Config) ->
    ct_property_test:init_per_suite(Config).

end_per_suite(_Config) ->
    ok.

percent_roundtrip(Config) ->
    ct_property_test:quickcheck(
        roadrunner_uri_props:prop_percent_roundtrip(),
        Config
    ).

encode_output_is_unreserved_or_percent(Config) ->
    ct_property_test:quickcheck(
        roadrunner_uri_props:prop_encode_output_is_unreserved_or_percent(),
        Config
    ).

hpack_encoder_finds_what_a_full_search_finds(Config) ->
    ct_property_test:quickcheck(
        roadrunner_hpack_props:prop_encoder_finds_what_a_full_search_finds(),
        Config
    ).

qs_parse_encode_roundtrip(Config) ->
    ct_property_test:quickcheck(
        roadrunner_qs_props:prop_parse_encode_roundtrip(),
        Config
    ).

cookie_parse_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_cookie_props:prop_parse_never_crashes(),
        Config
    ).

cookie_parse_returns_well_formed_pairs(Config) ->
    ct_property_test:quickcheck(
        roadrunner_cookie_props:prop_parse_returns_well_formed_pairs(),
        Config
    ).

http1_parse_request_line_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_request_line_never_crashes(),
        Config
    ).

http1_parse_header_name_matches_reference(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_header_name_matches_reference(),
        Config
    ).

http1_parse_headers_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_headers_never_crashes(),
        Config
    ).

http1_parse_request_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_request_never_crashes(),
        Config
    ).

http1_parse_chunk_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_chunk_never_crashes(),
        Config
    ).

http1_parse_request_line_incremental(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_request_line_incremental(),
        Config
    ).

http1_parse_request_incremental(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_request_incremental(),
        Config
    ).

http1_parse_chunk_incremental(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http1_props:prop_parse_chunk_incremental(),
        Config
    ).

loop_terminates_normal_on_random_inputs(Config) ->
    ct_property_test:quickcheck(
        roadrunner_conn_loop_props:prop_loop_terminates_normal_on_random_inputs(),
        Config
    ).

loop_request_start_and_stop_share_request_id(Config) ->
    ct_property_test:quickcheck(
        roadrunner_conn_loop_props:prop_request_start_and_stop_share_request_id(),
        Config
    ).

router_param_bindings_round_trip(Config) ->
    ct_property_test:quickcheck(
        roadrunner_router_props:prop_param_bindings_round_trip(),
        Config
    ).

router_path_is_one_spelling(Config) ->
    ct_property_test:quickcheck(
        roadrunner_router_props:prop_path_is_one_spelling(),
        Config
    ).

router_path_segments(Config) ->
    ct_property_test:quickcheck(
        roadrunner_router_props:prop_path_segments_are_the_routers(),
        Config
    ).

quic_varint_round_trips(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_varint_props:prop_round_trips(),
        Config
    ).

quic_aead_round_trips(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_aead_props:prop_round_trips(),
        Config
    ).

quic_amp_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_amp_props:prop_invariants(),
        Config
    ).

quic_ack_range_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_ack_props:prop_range_invariants(),
        Config
    ).

quic_loss_rtt_pto_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_loss_props:prop_rtt_and_pto_invariants(),
        Config
    ).

quic_loss_classification_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_loss_props:prop_loss_classification_invariants(),
        Config
    ).

quic_cc_newreno_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_cc_newreno_props:prop_cwnd_never_below_minimum(),
        Config
    ).

quic_flow_invariants(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_flow_props:prop_invariants(),
        Config
    ).

quic_flow_marks(Config) ->
    ct_property_test:quickcheck(roadrunner_quic_flow_props:prop_marks(), Config).

http2_writes_together_as_one_by_one(Config) ->
    ct_property_test:quickcheck(
        roadrunner_http2_writes_props:prop_together_as_one_by_one(), Config
    ).

quic_backlog_limits(Config) ->
    ct_property_test:quickcheck(roadrunner_quic_backlog_props:prop_limits(), Config).

quic_tls_handshake_round_trips(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_tls_handshake_props:prop_encode_decode_round_trips(),
        Config
    ).

quic_transport_params_round_trips(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_transport_params_props:prop_encode_decode_round_trips(),
        Config
    ).

quic_tls_hello_parse_never_crashes(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_tls_hello_props:prop_parse_client_hello_never_crashes(),
        Config
    ).

quic_tls_auth_certificate_verify_roundtrips(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_tls_auth_props:prop_certificate_verify_roundtrips(),
        Config
    ).

quic_stream_reassembles(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_stream_props:prop_reassembles_in_any_order(),
        Config
    ).

quic_stream_reassembles_large_pieces(Config) ->
    ct_property_test:quickcheck(
        roadrunner_quic_stream_props:prop_reassembles_large_pieces_in_any_order(),
        Config
    ).

h3_request_reads_the_same_in_any_split(Config) ->
    ct_property_test:quickcheck(
        roadrunner_h3_frames_props:prop_any_split_of_a_request_reads_the_same(), Config
    ).

h3_control_stream_reads_the_same_in_any_split(Config) ->
    ct_property_test:quickcheck(
        roadrunner_h3_frames_props:prop_any_split_of_the_control_stream_reads_the_same(), Config
    ).

grpc_frame_round_trips(Config) ->
    ct_property_test:quickcheck(roadrunner_grpc_props:prop_frame_round_trips(), Config).

grpc_status_message_round_trips(Config) ->
    ct_property_test:quickcheck(roadrunner_grpc_props:prop_status_message_round_trips(), Config).

grpc_timeout_parse_never_crashes(Config) ->
    ct_property_test:quickcheck(roadrunner_grpc_props:prop_timeout_parse_never_crashes(), Config).

json_is_what_the_standard_library_writes(Config) ->
    ct_property_test:quickcheck(roadrunner_json_props:prop_writes_what_json_writes(), Config).

route_keeper_model(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    ct_property_test:quickcheck(
        roadrunner_route_keeper_props:prop_model(),
        Config
    ).
