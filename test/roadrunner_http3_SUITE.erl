-module(roadrunner_http3_SUITE).
-moduledoc """
End-to-end HTTP/3 tests. Each testcase starts a roadrunner h3 listener
(`protocols => [http3]` over QUIC) and drives it with the native test
client (`roadrunner_quic_test_h3` / `roadrunner_quic_test_conn`).

Lives as a CT suite (not eunit) so each testcase runs in its own
process with its own listener, mirroring `roadrunner_http2_*_SUITE`.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(H3_REQUEST_CANCELLED, 16#010C).

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    server_cancel_resets_an_unfinished_answer/1,
    server_cancel_leaves_a_complete_answer/1,
    get_default/1,
    response_has_date/1,
    get_method/1,
    post_echo/1,
    empty_204/1,
    large_body/1,
    nat_rebinding_follows_client/1,
    rebound_client_is_served_through_other_listeners/1,
    active_migration_follows_client/1,
    head_request/1,
    large_post/1,
    uploads_in_small_pieces/1,
    not_found/1,
    method_not_allowed/1,
    options_star/1,
    star_with_other_method_is_malformed/1,
    crash_500/1,
    interim_response_500/1,
    rate_limited/1,
    forbidden_response_header_stripped/1,
    unsafe_response_header_500/1,
    unsupported_shapes_501/1,
    loop_response/1,
    loop_filters_otp/1,
    loop_conn_close_stops_worker/1,
    loop_push_after_conn_down_returns_error/1,
    loop_stop_after_conn_down_ends_normally/1,
    stop_closes_connections_with_no_error/1,
    stop_ends_the_loop_of_a_closed_connection/1,
    loop_stream_reset_delivers_disconnect/1,
    reset_cancels_the_response/1,
    stop_sending_cancels_the_response/1,
    stop_sending_and_reset_cancel_once/1,
    reset_of_an_unanswered_request_cancels_it/1,
    stop_sending_while_the_body_comes_keeps_the_conn/1,
    loop_push_flushes_per_event/1,
    loop_backpressure_reset_while_parked/1,
    stream_response/1,
    stream_trailers/1,
    stream_autoclose/1,
    stream_forbidden_header_stripped/1,
    stream_forbidden_trailer_stripped/1,
    stream_unsafe_header_500/1,
    stream_trailer_injection_aborts/1,
    client_header_limit_buffered_500/1,
    client_header_limit_stream_500/1,
    client_header_limit_trailers_reset/1,
    client_header_limit_below_500_resets/1,
    unfinished_stream_on_normal_exit_resets/1,
    sendfile_empty/1,
    sendfile_small/1,
    sendfile_large/1,
    head_sendfile/1,
    oversized_413/1,
    real_ip_resolves_client_behind_trusted_proxy/1,
    expect_continue_gets_interim_100/1,
    expect_continue_without_credit_holds_up_nothing/1,
    expect_continue_without_length_gets_interim_100/1,
    expect_continue_over_the_cap_gets_413/1,
    expect_continue_unrepresentable_length_resets/1,
    route_body_cap_raises/1,
    route_body_cap_lowers/1,
    route_body_cap_expect_continue/1,
    route_rate_limit_refuses/1,
    other_expectation_gets_no_interim/1,
    oversized_headers_431/1,
    advertises_max_field_section_size/1,
    idle_timeout_is_the_keep_alive_timeout/1,
    advertises_grease_setting/1,
    field_section_too_large_431/1,
    protocols_tuple_form/1,
    certfile_keyfile/1,
    encrypted_keyfile/1,
    certs_keys_form/1,
    cert_chain/1,
    quic_start_failure_releases_tcp/1,
    co_listen/1,
    ip_binds_loopback/1,
    rejects_http3_without_tls/1,
    rejects_http3_without_tls_1_3/1,
    co_listen_on_tls_1_3_alone/1,
    rejects_http3_with_required_client_certs/1,
    max_clients_refuse/1,
    unproven_addresses_wait_for_a_place/1,
    single_listener_ephemeral_port/1,
    max_concurrent_requests_refuse/1,
    max_concurrent_requests_shed/1,
    max_concurrent_requests_queue/1,
    max_concurrent_requests_queue_expires/1,
    stop_sending_withdraws_a_parked_request/1,
    reset_of_an_unparked_stream_leaves_the_queue_alone/1,
    reset_withdraws_a_parked_request/1,
    max_concurrent_requests_queue_stale_grant/1,
    max_concurrent_requests_queue_survives_drain/1,
    stream_cancel/1,
    response_to_cancelled_stream/1,
    badheaders_answered/1,
    fin_without_headers/1,
    malformed_request/1,
    connect_not_implemented/1,
    unknown_expectation_417/1,
    refused_upload_is_stopped/1,
    data_before_headers/1,
    request_with_trailers/1,
    malformed_frame/1,
    large_post_in_one_frame/1,
    qpack_decompression_failed/1,
    qpack_decompression_failed_before_body/1,
    extra_data_after_413/1,
    refused_request_with_fin_is_dropped/1,
    stop_sending_ignored/1,
    peer_push_stream_closes_conn/1,
    peer_allows_no_uni_stream_closes_conn/1,
    peer_control_stream_closed/1,
    peer_control_id_errors_close_conn/1,
    unknown_uni_stream_ignored/1,
    peer_control_stream_reset/1,
    peer_stops_our_control_stream/1,
    noncritical_uni_stream_reset/1,
    drain/1,
    refuse_request_during_drain/1,
    drain_refuses_new_connections/1,
    drain_closes_a_mid_handshake_connection/1,
    drain_waits_for_a_response_flow_control_holds/1,
    drain_resends_a_lost_response_before_closing/1,
    drain_released_by_peer_stop_sending/1,
    drain_released_by_peer_reset/1,
    drain_reaches_loop_handler/1,
    drain_reaches_loop_worker_once/1,
    drain_reaches_workers_started_after_it/1,
    request_refused_once_routes_are_gone/1,
    request_refused_once_rate_limit_table_is_gone/1,
    unfinished_request_refused_once_rate_limit_table_is_gone/1,
    crashed_worker_frees_its_slot/1
]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        server_cancel_resets_an_unfinished_answer,
        server_cancel_leaves_a_complete_answer,
        get_default,
        response_has_date,
        get_method,
        post_echo,
        empty_204,
        large_body,
        nat_rebinding_follows_client,
        rebound_client_is_served_through_other_listeners,
        active_migration_follows_client,
        head_request,
        large_post,
        uploads_in_small_pieces,
        not_found,
        method_not_allowed,
        options_star,
        star_with_other_method_is_malformed,
        crash_500,
        interim_response_500,
        rate_limited,
        forbidden_response_header_stripped,
        unsafe_response_header_500,
        unsupported_shapes_501,
        loop_response,
        loop_filters_otp,
        loop_conn_close_stops_worker,
        loop_push_after_conn_down_returns_error,
        loop_stop_after_conn_down_ends_normally,
        stop_closes_connections_with_no_error,
        stop_ends_the_loop_of_a_closed_connection,
        loop_stream_reset_delivers_disconnect,
        reset_cancels_the_response,
        stop_sending_cancels_the_response,
        stop_sending_and_reset_cancel_once,
        reset_of_an_unanswered_request_cancels_it,
        stop_sending_while_the_body_comes_keeps_the_conn,
        loop_push_flushes_per_event,
        loop_backpressure_reset_while_parked,
        stream_response,
        stream_trailers,
        stream_autoclose,
        stream_forbidden_header_stripped,
        stream_forbidden_trailer_stripped,
        stream_unsafe_header_500,
        stream_trailer_injection_aborts,
        client_header_limit_buffered_500,
        client_header_limit_stream_500,
        client_header_limit_trailers_reset,
        client_header_limit_below_500_resets,
        unfinished_stream_on_normal_exit_resets,
        sendfile_empty,
        sendfile_small,
        sendfile_large,
        head_sendfile,
        oversized_413,
        real_ip_resolves_client_behind_trusted_proxy,
        expect_continue_gets_interim_100,
        expect_continue_without_credit_holds_up_nothing,
        expect_continue_without_length_gets_interim_100,
        expect_continue_over_the_cap_gets_413,
        expect_continue_unrepresentable_length_resets,
        route_body_cap_raises,
        route_body_cap_lowers,
        route_body_cap_expect_continue,
        route_rate_limit_refuses,
        other_expectation_gets_no_interim,
        oversized_headers_431,
        advertises_max_field_section_size,
        idle_timeout_is_the_keep_alive_timeout,
        advertises_grease_setting,
        field_section_too_large_431,
        protocols_tuple_form,
        certfile_keyfile,
        encrypted_keyfile,
        certs_keys_form,
        cert_chain,
        quic_start_failure_releases_tcp,
        co_listen,
        ip_binds_loopback,
        rejects_http3_without_tls,
        rejects_http3_without_tls_1_3,
        co_listen_on_tls_1_3_alone,
        rejects_http3_with_required_client_certs,
        max_clients_refuse,
        unproven_addresses_wait_for_a_place,
        single_listener_ephemeral_port,
        max_concurrent_requests_refuse,
        max_concurrent_requests_shed,
        max_concurrent_requests_queue,
        max_concurrent_requests_queue_expires,
        stop_sending_withdraws_a_parked_request,
        reset_of_an_unparked_stream_leaves_the_queue_alone,
        reset_withdraws_a_parked_request,
        max_concurrent_requests_queue_stale_grant,
        max_concurrent_requests_queue_survives_drain,
        stream_cancel,
        response_to_cancelled_stream,
        badheaders_answered,
        fin_without_headers,
        malformed_request,
        connect_not_implemented,
        unknown_expectation_417,
        refused_upload_is_stopped,
        data_before_headers,
        request_with_trailers,
        malformed_frame,
        large_post_in_one_frame,
        qpack_decompression_failed,
        qpack_decompression_failed_before_body,
        extra_data_after_413,
        refused_request_with_fin_is_dropped,
        stop_sending_ignored,
        peer_push_stream_closes_conn,
        peer_allows_no_uni_stream_closes_conn,
        peer_control_stream_closed,
        peer_control_id_errors_close_conn,
        unknown_uni_stream_ignored,
        peer_control_stream_reset,
        peer_stops_our_control_stream,
        noncritical_uni_stream_reset,
        drain,
        refuse_request_during_drain,
        drain_refuses_new_connections,
        drain_closes_a_mid_handshake_connection,
        drain_waits_for_a_response_flow_control_holds,
        drain_resends_a_lost_response_before_closing,
        drain_released_by_peer_stop_sending,
        drain_released_by_peer_reset,
        drain_reaches_loop_handler,
        drain_reaches_loop_worker_once,
        drain_reaches_workers_started_after_it,
        request_refused_once_routes_are_gone,
        request_refused_once_rate_limit_table_is_gone,
        unfinished_request_refused_once_rate_limit_table_is_gone,
        crashed_worker_frees_its_slot
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

%% Most testcases share a default single-handler h3 listener; the few
%% that need a bespoke config (router, small body cap, co-listen,
%% max_clients, no TLS) start their own and skip this one.
init_per_testcase(Case, Config) when
    Case =:= not_found;
    Case =:= method_not_allowed;
    Case =:= options_star;
    Case =:= rate_limited;
    Case =:= oversized_413;
    Case =:= real_ip_resolves_client_behind_trusted_proxy;
    Case =:= expect_continue_over_the_cap_gets_413;
    Case =:= route_body_cap_raises;
    Case =:= route_body_cap_lowers;
    Case =:= route_body_cap_expect_continue;
    Case =:= route_rate_limit_refuses;
    Case =:= request_refused_once_routes_are_gone;
    Case =:= request_refused_once_rate_limit_table_is_gone;
    Case =:= unfinished_request_refused_once_rate_limit_table_is_gone;
    Case =:= protocols_tuple_form;
    Case =:= certfile_keyfile;
    Case =:= encrypted_keyfile;
    Case =:= certs_keys_form;
    Case =:= cert_chain;
    Case =:= quic_start_failure_releases_tcp;
    Case =:= co_listen;
    Case =:= ip_binds_loopback;
    Case =:= rejects_http3_without_tls;
    Case =:= rejects_http3_without_tls_1_3;
    Case =:= co_listen_on_tls_1_3_alone;
    Case =:= rejects_http3_with_required_client_certs;
    Case =:= max_clients_refuse;
    Case =:= unproven_addresses_wait_for_a_place;
    Case =:= rebound_client_is_served_through_other_listeners;
    Case =:= single_listener_ephemeral_port;
    Case =:= max_concurrent_requests_refuse;
    Case =:= stop_ends_the_loop_of_a_closed_connection;
    Case =:= max_concurrent_requests_shed;
    Case =:= max_concurrent_requests_queue;
    Case =:= max_concurrent_requests_queue_expires;
    Case =:= stop_sending_withdraws_a_parked_request;
    Case =:= reset_of_an_unparked_stream_leaves_the_queue_alone;
    Case =:= reset_withdraws_a_parked_request;
    Case =:= max_concurrent_requests_queue_stale_grant;
    Case =:= max_concurrent_requests_queue_survives_drain;
    Case =:= crashed_worker_frees_its_slot;
    Case =:= drain_reaches_loop_handler;
    Case =:= extra_data_after_413;
    Case =:= refused_request_with_fin_is_dropped;
    Case =:= oversized_headers_431;
    Case =:= advertises_max_field_section_size;
    Case =:= idle_timeout_is_the_keep_alive_timeout;
    Case =:= field_section_too_large_431
->
    Config;
init_per_testcase(Case, Config) ->
    Name = listener_name(Case),
    {ok, _} = start_h3(Name, #{}),
    [{listener, Name}, {port, roadrunner_listener:port(Name)} | Config].

end_per_testcase(_Case, Config) ->
    case ?config(listener, Config) of
        undefined ->
            ok;
        Name ->
            %% A failing testcase exits and takes its linked listener
            %% with it, so tolerate an already-gone listener on cleanup.
            try
                roadrunner_listener:stop(Name)
            catch
                _:_ -> ok
            end
    end.

%% --- testcases ---

get_default(Config) ->
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    close(Conn).

response_has_date(Config) ->
    %% RFC 9110 §6.6.1: every HTTP/3 response carries a `date` header.
    Conn = connect(?config(port, Config)),
    {200, Headers, _Body} = get(Conn, ~"/"),
    ?assert(is_binary(proplists:get_value(~"date", Headers))),
    close(Conn).

get_method(Config) ->
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"GET"}, status_body(get(Conn, ~"/method"))),
    close(Conn).

post_echo(Config) ->
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"hello h3 body"}, status_body(post(Conn, ~"/echo", ~"hello h3 body"))),
    close(Conn).

empty_204(Config) ->
    Conn = connect(?config(port, Config)),
    ?assertEqual({204, ~""}, status_body(get(Conn, ~"/empty"))),
    close(Conn).

large_body(Config) ->
    Conn = connect(?config(port, Config)),
    {200, _Headers, Body} = get(Conn, ~"/big"),
    ?assertEqual(100_000, byte_size(Body)),
    close(Conn).

nat_rebinding_follows_client(Config) ->
    %% RFC 9000 §9.3: the client's port changes mid-connection while it keeps
    %% its connection ids, as in a NAT rebinding. The server validates the
    %% new address with a PATH_CHALLENGE the client answers there, and keeps
    %% serving on it, past the anti-amplification limit once validated.
    %% Requests after the move report the new address as their peer.
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, client_port(Conn)}, status_body(get(Conn, ~"/peer"))),
    ok = roadrunner_quic_test_conn:rebind(Conn),
    {200, _Headers, Body} = get(Conn, ~"/big"),
    ?assertEqual(100_000, byte_size(Body)),
    ?assertEqual({200, client_port(Conn)}, status_body(get(Conn, ~"/peer"))),
    close(Conn).

rebound_client_is_served_through_other_listeners(_Config) ->
    %% The kernel picks the listener by the client's address, so the packets of
    %% a client whose port changed can come in on another one, the more likely
    %% the more there are. The listeners share the registry of connections: the
    %% same connection goes on.
    Name = listener_name(rebound_client_is_served_through_other_listeners),
    {ok, Listener} = start_h3(Name, #{protocols => [{http3, #{listeners => 64}}]}),
    Pool = roadrunner_quic_listener_sup:get_listeners(element(7, sys:get_state(Listener))),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        ?assertMatch([_One], received(Pool)),
        ok = rebind_until_received(Conn, Pool, 4),
        ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(Name))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

%% Gives the client new ports until `Count` listeners took packets of it in. A
%% new port may fall to a listener that did before.
rebind_until_received(Conn, Pool, Count) ->
    ok = roadrunner_quic_test_conn:rebind(Conn),
    {200, _Headers, Body} = get(Conn, ~"/big"),
    ?assertEqual(100_000, byte_size(Body)),
    ?assertEqual({200, client_port(Conn)}, status_body(get(Conn, ~"/peer"))),
    case length(received(Pool)) of
        Received when Received < Count -> rebind_until_received(Conn, Pool, Count);
        _ -> ok
    end.

%% The listeners whose socket took a packet in.
received(Pool) ->
    [
        Listener
     || Port <- erlang:ports(),
        {connected, Listener} <- [erlang:port_info(Port, connected)],
        lists:member(Listener, Pool),
        inet:getstat(Port, [recv_cnt]) =/= {ok, [{recv_cnt, 0}]}
    ].

active_migration_follows_client(Config) ->
    %% RFC 9000 §9.2 / §9.5: the client gives the server a spare id of its
    %% own, then moves to a spare id of the server's and to a new port at
    %% once. The server follows it there, addressing the client's fresh id.
    %% The request after NEW_CONNECTION_ID makes sure the server holds the
    %% spare before the move.
    Conn = connect(?config(port, Config)),
    ok = roadrunner_quic_test_conn:new_connection_id(Conn),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    #{1 := Spare} = roadrunner_quic_test_conn:server_cids(Conn),
    ok = roadrunner_quic_test_conn:use_server_cid(Conn, Spare),
    ok = roadrunner_quic_test_conn:rebind(Conn),
    {200, _Headers, Body} = get(Conn, ~"/big"),
    ?assertEqual(100_000, byte_size(Body)),
    ?assertEqual({200, client_port(Conn)}, status_body(get(Conn, ~"/peer"))),
    close(Conn).

head_request(Config) ->
    %% RFC 9110 §9.3.2: a HEAD response carries the GET headers but no
    %% body — `/big` would be 100 KB on GET, empty on HEAD.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"HEAD", ~"/big")),
    ?assertEqual({200, ~""}, status_body(collect(Conn, StreamId))),
    close(Conn).

large_post(Config) ->
    Conn = connect(?config(port, Config)),
    Payload = binary:copy(<<"abcdefgh">>, 12_500),
    {200, _Headers, Body} = post(Conn, ~"/echo", Payload),
    ?assertEqual(Payload, Body),
    close(Conn).

uploads_in_small_pieces(Config) ->
    %% Four uploads at once, a megabyte each and a DATA frame per 500 bytes.
    %% Every stream goes past its window several times, and all of them past
    %% the connection's, so they end only if the client gets its credit back
    %% all along.
    Conn = connect(?config(port, Config), #{stream_window => 2_000_000}),
    Piece = binary:copy(~"0123456789", 50),
    Streams = [
        begin
            {ok, StreamId} = roadrunner_quic_test_h3:open_request(
                Conn, headers(~"POST", ~"/echo"), false
            ),
            StreamId
        end
     || _ <- lists:seq(1, 4)
    ],
    [
        case roadrunner_quic_test_h3:send_data(Conn, StreamId, Piece, N =:= 2000) of
            ok -> ok;
            NotSent -> ct:fail({NotSent, StreamId, N, waits_for(Conn, Config)})
        end
     || N <- lists:seq(1, 2000), StreamId <- Streams
    ],
    Upload = binary:copy(Piece, 2000),
    [
        case collect(Conn, StreamId) of
            {200, _, Body} -> ?assert(Body =:= Upload);
            NoAnswer -> ct:fail({NoAnswer, StreamId, waits_for(Conn, Config)})
        end
     || StreamId <- Streams
    ],
    close(Conn).

%% What an upload that goes on no more waits for: what the client has sent, may send and
%% misses, and what the listener and the kernel have dropped, the latter on the whole
%% machine (`RcvbufErrors`, only on Linux).
waits_for(Conn, Config) ->
    #{dropped_datagrams := Dropped} = roadrunner_listener:info(?config(listener, Config)),
    Kernel =
        case file:read_file("/proc/net/snmp") of
            {ok, Snmp} -> [L || <<"Udp:", _/binary>> = L <- binary:split(Snmp, ~"\n", [global])];
            {error, _} -> unknown
        end,
    #{
        client => roadrunner_quic_test_conn:status(Conn),
        dropped_by_listener => Dropped,
        kernel => Kernel
    }.

not_found(_Config) ->
    Name = listener_name(not_found),
    {ok, _} = start_h3(Name, #{routes => [{~"/known", roadrunner_h3_test_handler}]}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({404, _}, status_body(get(Conn, ~"/missing")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

method_not_allowed(_Config) ->
    %% The path matches but the route's `methods` allowlist does not answer
    %% POST, so routing decides a 405 and carries the accepted methods in
    %% `Allow` rather than reaching the handler.
    Name = listener_name(method_not_allowed),
    {ok, _} = start_h3(Name, #{
        routes => [
            #{path => ~"/only-get", handler => roadrunner_h3_test_handler, methods => [~"GET"]}
        ]
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {Status, Headers, _Body} = post(Conn, ~"/only-get", ~""),
        ?assertEqual(405, Status),
        ?assertEqual(~"GET", proplists:get_value(~"allow", Headers)),
        ?assertMatch({200, _}, status_body(get(Conn, ~"/only-get")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

options_star(_Config) ->
    %% `OPTIONS *` is about the server, not a resource (RFC 9110 §9.3.7):
    %% a listener with routes answers it itself, a 200 with no body,
    %% without reaching the `/*path` route that would match `*`, and the
    %% connection serves the next request.
    Name = listener_name(options_star),
    {ok, _} = start_h3(Name, #{
        routes => [{~"/", roadrunner_h3_test_handler}, {~"/*path", roadrunner_test_handler}]
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"OPTIONS", ~"*")),
        ?assertMatch({200, _, ~""}, collect(Conn, StreamId)),
        ?assertMatch({200, _}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

star_with_other_method_is_malformed(Config) ->
    %% `*` is a `:path` only for OPTIONS (RFC 9114 §4.3.1): with any other
    %% method the request is malformed, its stream reset with
    %% H3_MESSAGE_ERROR, and the connection lives on.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"*")),
    ?assertEqual({error, {stream_reset, 16#10e}}, collect(Conn, StreamId)),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    close(Conn).

crash_500(Config) ->
    %% The crash also emits `request_exception`, with the handler's
    %% stacktrace, through the test handler's telemetry forwarding.
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = make_ref(),
    Listener = ?config(listener, Config),
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, request, exception],
        fun
            (_Event, _Measurements, #{listener_name := Name} = Metadata, _) when
                Name =:= Listener
            ->
                Self ! {HandlerId, Metadata};
            (_Event, _Measurements, _OtherListener, _) ->
                ok
        end,
        undefined
    ),
    try
        Conn = connect(?config(port, Config)),
        ?assertMatch({500, _}, status_body(get(Conn, ~"/crash"))),
        ok = close(Conn),
        receive
            {HandlerId, Metadata} ->
                ?assertMatch(
                    #{
                        kind := error,
                        reason := boom,
                        stacktrace := [{roadrunner_h3_test_handler, handle, 1, _} | _]
                    },
                    Metadata
                )
        after 2000 -> error(no_exception_event)
        end
    after
        ok = telemetry:detach(HandlerId)
    end.

interim_response_500(Config) ->
    %% A handler returning a buffered 1xx status is a misuse (RFC 9110
    %% §15.2): the worker rejects it with 500 rather than send an invalid
    %% interim status as the final response.
    Conn = connect(?config(port, Config)),
    ?assertMatch({500, _}, status_body(get(Conn, ~"/interim"))),
    %% The stream shape too.
    ?assertMatch({500, _}, status_body(get(Conn, ~"/interim-stream"))),
    close(Conn).

rate_limited(_Config) ->
    %% Per-peer rate guard over h3: the first request (full bucket) reaches the
    %% handler; the second from the same peer is refused with 429 + Retry-After
    %% (a real response, not H3_REQUEST_REJECTED).
    Name = listener_name(rate_limited),
    {ok, _} = start_h3(Name, #{rate_limit => #{rate => 1, burst => 1}}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({200, _}, status_body(get(Conn, ~"/"))),
        {429, Headers, _} = get(Conn, ~"/"),
        ?assertEqual(~"1", proplists:get_value(~"retry-after", Headers))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

forbidden_response_header_stripped(Config) ->
    %% A handler returning any connection-specific header has it stripped
    %% (RFC 9114 §4.2): the client sees a clean 200 without the field.
    Conn = connect(?config(port, Config)),
    lists:foreach(
        fun(Name) ->
            {200, Headers, ~"x"} = get(Conn, <<"/forbidden/", Name/binary>>),
            ?assertEqual(false, lists:keymember(Name, 1, Headers))
        end,
        [~"connection", ~"keep-alive", ~"proxy-connection", ~"transfer-encoding", ~"upgrade"]
    ),
    close(Conn).

unsafe_response_header_500(Config) ->
    %% A handler returning a response header with CR/LF/NUL in the name or
    %% value is rejected (RFC 9110 §5.5): 500, and the connection survives.
    Conn = connect(?config(port, Config)),
    ?assertMatch({500, _}, status_body(get(Conn, ~"/inject-value"))),
    ?assertMatch({500, _}, status_body(get(Conn, ~"/inject-name"))),
    close(Conn).

unsupported_shapes_501(Config) ->
    Conn = connect(?config(port, Config)),
    lists:foreach(
        fun(Path) ->
            ?assertMatch({501, _}, status_body(get(Conn, Path)))
        end,
        [~"/websocket", ~"/websocket-headers"]
    ),
    close(Conn).

loop_response(Config) ->
    %% A `{loop, ...}` response: HEADERS, then DATA chunks pushed from
    %% the handler's `handle_info/3`, FIN on `{stop, _}`.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    Worker ! {push, ~"hi"},
    Worker ! push_empty,
    Worker ! stop,
    {200, _Headers, Body} = collect(Conn, StreamId),
    ?assertEqual(~"data: hi\n\ndata: bye(1)\n\n", Body),
    close(Conn).

loop_filters_otp(Config) ->
    %% OTP message shapes are answered by `roadrunner_loop_sys` (not
    %% delivered to `handle_info/3`), so only the real push advances the
    %% counter: `sys:get_state/1` returns the loop counter, a gen-call
    %% gets `{error, not_supported}`, and a gen-cast is a no-op.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    ?assertEqual(0, sys:get_state(Worker)),
    ?assertEqual({error, not_supported}, gen_server:call(Worker, ping)),
    ok = gen_server:cast(Worker, noop),
    Worker ! {push, ~"x"},
    Worker ! stop,
    {200, _Headers, Body} = collect(Conn, StreamId),
    ?assertEqual(~"data: x\n\ndata: bye(1)\n\n", Body),
    close(Conn).

loop_conn_close_stops_worker(Config) ->
    %% An idle `{loop, _}` worker stops when its connection dies, rather
    %% than blocking forever in `receive`. Stopping the listener kills
    %% the QUIC connection, which fires the worker's monitor.
    Name = ?config(listener, Config),
    Conn = connect(?config(port, Config)),
    {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    WorkerRef = monitor(process, Worker),
    ok = roadrunner_listener:stop(Name),
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 5000 ->
        ct:fail(loop_worker_did_not_exit)
    end,
    close(Conn).

loop_push_after_conn_down_returns_error(Config) ->
    %% A push once the connection is gone returns `{error, closed}`, as on
    %% HTTP/1.1, rather than exiting the worker: the handler pushes from its
    %% `{roadrunner_disconnect, conn_down}`, which comes only once the QUIC
    %% connection is down (stopping the listener takes it down).
    Name = ?config(listener, Config),
    Conn = connect(?config(port, Config)),
    {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    true = register(roadrunner_h3_loop_push_observer, self()),
    WorkerRef = monitor(process, Worker),
    ok = roadrunner_listener:stop(Name),
    receive
        {disconnect_push, Reason, Result} ->
            ?assertEqual({conn_down, {error, closed}}, {Reason, Result})
    after 5000 ->
        ct:fail(no_disconnect_push)
    end,
    receive
        {'DOWN', WorkerRef, process, Worker, ExitReason} -> ?assertEqual(normal, ExitReason)
    after 5000 ->
        ct:fail(loop_worker_did_not_exit)
    end,
    true = unregister(roadrunner_h3_loop_push_observer),
    close(Conn).

loop_stop_after_conn_down_ends_normally(Config) ->
    %% A handler busy in `handle_info/3` as the listener stops pushes until a
    %% push fails with the connection gone, then stops: the worker ends
    %% normally, nothing left to finish on the wire.
    Name = ?config(listener, Config),
    Conn = connect(?config(port, Config)),
    {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    WorkerRef = monitor(process, Worker),
    Worker ! {hold, self()},
    receive
        {holding, Worker} -> ok
    after 5000 -> ct:fail(not_holding)
    end,
    ok = roadrunner_listener:stop(Name),
    Worker ! release,
    receive
        {push_failed, Failed} -> ?assertEqual({error, closed}, Failed)
    after 5000 ->
        ct:fail(no_failed_push)
    end,
    receive
        {'DOWN', WorkerRef, process, Worker, Reason} -> ?assertEqual(normal, Reason)
    after 5000 ->
        ct:fail(loop_worker_did_not_exit)
    end,
    close(Conn).

stop_closes_connections_with_no_error(Config) ->
    %% Stopping the listener takes its QUIC connections down with it: each
    %% tells its client first with a CONNECTION_CLOSE carrying H3_NO_ERROR
    %% (RFC 9114 §5.2), rather than leaving it to its idle timeout. A
    %% `{loop, ...}` response still running keeps the connection from
    %% closing on its own as it winds down, so the close comes from the
    %% stop.
    Conn = connect(?config(port, Config)),
    {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    _Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    ok = roadrunner_listener:stop(?config(listener, Config)),
    ?assertEqual(16#0100, ll_await_close_code(Conn)),
    close(Conn).

stop_ends_the_loop_of_a_closed_connection(_Config) ->
    %% A connection the stop closes tells its request loop, which ends then
    %% instead of outliving the connection, its slot with it. The stop of a
    %% listener with a request ceiling waits for every loop to be gone, so
    %% one left behind would hold it forever. The loop is linked to its
    %% connection, which, closed, ends normally once its drain window
    %% elapses: the connection's own report is all that ends the loop. A
    %% second connection that does not answer its close keeps the pool's
    %% stop waiting long past that window, so the first connection is gone
    %% before the pool takes the rest down.
    Name = listener_name(stop_ends_the_loop_of_a_closed_connection),
    {ok, Listener} = start_h3(Name, #{max_concurrent_requests => 10}),
    true = unlink(Listener),
    Port = roadrunner_listener:port(Name),
    Held = connect(Port),
    Stuck = connect(Port),
    true = register(roadrunner_h3_loop_observer, self()),
    try
        {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Held, headers(~"GET", ~"/loop")),
        Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
        ?assertEqual({200, ~"ok"}, status_body(get(Stuck, ~"/"))),
        %% Each loop is labelled with its QUIC connection, and the held
        %% one monitors the worker it started.
        Loops = [
            {Loop, Conn}
         || Loop <- processes(),
            {roadrunner_conn_loop_http3, N, Conn} <- [proc_lib:get_label(Loop)],
            N =:= Name
        ],
        [{HeldLoop, _HeldConn}] = [
            L
         || {Loop, _Conn} = L <- Loops,
            {monitors, Monitors} <- [process_info(Loop, monitors)],
            lists:member({process, Worker}, Monitors)
        ],
        [StuckConn] = [Conn || {Loop, Conn} <- Loops, Loop =/= HeldLoop],
        LoopMon = monitor(process, HeldLoop),
        WorkerMon = monitor(process, Worker),
        ok = sys:suspend(StuckConn),
        Test = self(),
        Stopper = spawn(fun() -> Test ! {stopped, self(), roadrunner_listener:stop(Name)} end),
        receive
            {stopped, Stopper, Result} -> ?assertEqual(ok, Result)
        after 15000 ->
            ct:fail({stop_did_not_return, process_info(Listener, current_stacktrace)})
        end,
        receive
            {'DOWN', LoopMon, process, HeldLoop, LoopReason} -> ?assertEqual(normal, LoopReason)
        after 5000 -> ct:fail(loop_outlived_the_stop)
        end,
        %% The handler is told its connection went away, and ends.
        receive
            {handler_disconnect, Disconnect} -> ?assertEqual(conn_down, Disconnect)
        after 5000 -> ct:fail(handler_not_told)
        end,
        receive
            {'DOWN', WorkerMon, process, Worker, WorkerReason} ->
                ?assertEqual(normal, WorkerReason)
        after 5000 -> ct:fail(worker_outlived_the_stop)
        end
    after
        true = unregister(roadrunner_h3_loop_observer),
        close(Held),
        close(Stuck),
        exit(Listener, kill)
    end.

loop_stream_reset_delivers_disconnect(Config) ->
    %% A peer cancelling a live `{loop, _}` stream (RESET_STREAM) is routed
    %% by the conn loop to the worker, which hands the handler
    %% `{roadrunner_disconnect, reset}` and stops — rather than leaking
    %% until the whole connection dies.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    true = register(roadrunner_h3_loop_observer, self()),
    WorkerRef = monitor(process, Worker),
    ok = roadrunner_quic_test_h3:cancel(Conn, StreamId),
    receive
        {handler_disconnect, Reason} -> ?assertEqual(reset, Reason)
    after 5000 ->
        ct:fail(disconnect_not_delivered)
    end,
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 5000 ->
        ct:fail(loop_worker_did_not_exit)
    end,
    true = unregister(roadrunner_h3_loop_observer),
    close(Conn).

reset_cancels_the_response(Config) ->
    %% A client cancelling its request with RESET_STREAM alone, while the
    %% handler still works on it: the server abandons the response with
    %% RESET_STREAM(H3_REQUEST_CANCELLED) on its side too (RFC 9114
    %% §4.1.1), and the handler's eventual answer goes nowhere.
    cancels_the_response(Config, fun(Conn, StreamId) ->
        roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED)
    end).

stop_sending_cancels_the_response(Config) ->
    %% A STOP_SENDING alone calls for a RESET_STREAM back (RFC 9000 §3.5).
    cancels_the_response(Config, fun(Conn, StreamId) ->
        roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED)
    end).

stop_sending_and_reset_cancel_once(Config) ->
    %% The cancel RFC 9114 §4.1.1 recommends, STOP_SENDING and RESET_STREAM
    %% together: our side is reset once, not once per frame.
    cancels_the_response(Config, fun(Conn, StreamId) ->
        ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED),
        roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED)
    end).

cancels_the_response(Config, Cancel) ->
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/block")),
    Worker = wait_for_register(roadrunner_h3_block_test, 1000),
    WorkerRef = monitor(process, Worker),
    ok = Cancel(Conn, StreamId),
    ?assertEqual(?H3_REQUEST_CANCELLED, server_reset(Conn, StreamId)),
    Worker ! release,
    receive
        {'DOWN', WorkerRef, process, Worker, Reason} -> ?assertEqual(normal, Reason)
    after 5000 ->
        ct:fail(worker_did_not_finish)
    end,
    %% The connection keeps serving, and the handler's late answer never
    %% reached the wire: nothing more came on the reset stream.
    ?assertMatch({200, _, _}, get(Conn, ~"/")),
    receive
        {quic_test_stream, Conn, StreamId, Late, _} -> ct:fail({data_after_reset, Late})
    after 0 -> ok
    end,
    receive
        {quic_test_stream_reset, Conn, StreamId, _} = Again -> ct:fail({second_reset, Again})
    after 0 -> ok
    end,
    close(Conn).

reset_of_an_unanswered_request_cancels_it(Config) ->
    %% A request still being received (no FIN yet, so not dispatched) and
    %% then reset is never answered: its response side is reset too.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/"), false),
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertEqual(?H3_REQUEST_CANCELLED, server_reset(Conn, StreamId)),
    close(Conn).

stop_sending_while_the_body_comes_keeps_the_conn(Config) ->
    %% A client that stops reading the answer to a request it is still
    %% uploading (STOP_SENDING alone): the server resets its side, asks the
    %% client to stop too, and drops what the client still sends instead of
    %% taking it for a new request, so the connection goes on.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/"), false),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"part1", false),
    ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ?assertEqual(?H3_REQUEST_CANCELLED, server_reset(Conn, StreamId)),
    receive
        {quic_test_stop_sending, Conn, StreamId, _} -> ok
    after 5000 -> ct:fail(no_stop_sending)
    end,
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"part2", true),
    ?assertMatch({200, _, _}, get(Conn, ~"/")),
    close(Conn).

loop_push_flushes_per_event(Config) ->
    %% Each Push on a `{loop, _}` stream reaches the wire at emit time: the
    %% client receives event 1 *before* event 2 is pushed, so there is no
    %% coalescing that would batch SSE notifications behind a later flush
    %% boundary (the QUIC send path emits a STREAM frame per push).
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    Worker ! {push, ~"e1"},
    Acc1 = await_stream_bytes(Conn, StreamId, ~"data: e1\n\n", <<>>),
    Worker ! {push, ~"e2"},
    _Acc2 = await_stream_bytes(Conn, StreamId, ~"data: e2\n\n", Acc1),
    Worker ! stop,
    close(Conn).

loop_backpressure_reset_while_parked(Config) ->
    %% A loop worker blocked on a Push under a stalled per-stream send window
    %% (the deferred-ack backpressure) is released and disconnected when the
    %% client resets the stream — it does not hang in send_data forever.
    Conn = connect(?config(port, Config), #{stream_window => 2000}),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    true = register(roadrunner_h3_loop_observer, self()),
    WorkerRef = monitor(process, Worker),
    %% A push far larger than the 2000-byte per-stream window parks the worker
    %% (the client withholds MAX_STREAM_DATA, so it cannot drain).
    Worker ! {push, binary:copy(~"x", 16000)},
    ok = roadrunner_quic_test_h3:cancel(Conn, StreamId),
    receive
        {handler_disconnect, Reason} -> ?assertEqual(reset, Reason)
    after 5000 ->
        ct:fail(disconnect_not_delivered)
    end,
    receive
        {'DOWN', WorkerRef, process, Worker, _} -> ok
    after 5000 ->
        ct:fail(loop_worker_did_not_exit)
    end,
    true = unregister(roadrunner_h3_loop_observer),
    close(Conn).

%% Accumulate the stream's raw bytes until they contain `Needle` (the SSE
%% payload appears verbatim in the DATA frame), failing if it doesn't
%% arrive — proving the bytes were flushed without waiting for a later
%% push or the FIN. `Acc` threads bytes already pulled from the mailbox.
await_stream_bytes(Conn, StreamId, Needle, Acc) ->
    case binary:match(Acc, Needle) of
        nomatch ->
            receive
                {quic_test_stream, Conn, StreamId, Data, _Fin} ->
                    await_stream_bytes(Conn, StreamId, Needle, <<Acc/binary, Data/binary>>)
            after 2000 ->
                ct:fail({event_not_flushed, Needle})
            end;
        _ ->
            Acc
    end.

sendfile_empty(Config) ->
    %% A zero-length sendfile range is a header-only response.
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~""}, status_body(get(Conn, ~"/sendfile"))),
    close(Conn).

sendfile_small(Config) ->
    %% 100 bytes from /dev/zero, sent in a single DATA frame.
    Conn = connect(?config(port, Config)),
    {200, _Headers, Body} = get(Conn, ~"/sendfile-small"),
    ?assertEqual(binary:copy(<<0>>, 100), Body),
    close(Conn).

sendfile_large(Config) ->
    %% 100 KB from /dev/zero — exceeds the read chunk, so multiple DATA
    %% frames are streamed and reassembled by the client.
    Conn = connect(?config(port, Config)),
    {200, _Headers, Body} = get(Conn, ~"/sendfile-large"),
    ?assertEqual(binary:copy(<<0>>, 100_000), Body),
    close(Conn).

head_sendfile(Config) ->
    %% RFC 9110 §9.3.2: HEAD on a sendfile route returns the headers but
    %% no body (and never reads the file).
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn, headers(~"HEAD", ~"/sendfile-small")
    ),
    ?assertEqual({200, ~""}, status_body(collect(Conn, StreamId))),
    close(Conn).

stream_response(Config) ->
    %% A `{stream, ...}` response: HEADERS then DATA chunks then FIN.
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"chunk1-chunk2"}, status_body(get(Conn, ~"/stream"))),
    close(Conn).

stream_trailers(Config) ->
    %% `Send(Data, {fin, Trailers})` ends with a trailing HEADERS frame.
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"body"}, status_body(get(Conn, ~"/stream-trailers"))),
    close(Conn).

stream_autoclose(Config) ->
    %% A stream fun that returns without `fin` is auto-closed.
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"data"}, status_body(get(Conn, ~"/stream-noend"))),
    close(Conn).

stream_forbidden_header_stripped(Config) ->
    %% A streaming response carrying a connection-specific header has it
    %% stripped (RFC 9114 §4.2), same as the buffered path.
    Conn = connect(?config(port, Config)),
    {200, Headers, ~"x"} = get(Conn, ~"/stream-forbidden"),
    ?assertEqual(false, lists:keymember(~"connection", 1, Headers)),
    close(Conn).

stream_forbidden_trailer_stripped(Config) ->
    %% A connection-specific field in a response trailer is stripped
    %% (RFC 9114 §4.2); a legitimate trailer rides through.
    Conn = connect(?config(port, Config)),
    {200, _Headers, ~"body"} = get(Conn, ~"/stream-forbidden-trailers"),
    close(Conn).

stream_unsafe_header_500(Config) ->
    %% A streaming response carrying a header with CR/LF/NUL is rejected
    %% with 500 (RFC 9110 §5.5), same as the buffered path.
    Conn = connect(?config(port, Config)),
    ?assertMatch({500, _}, status_body(get(Conn, ~"/stream-inject"))),
    close(Conn).

stream_trailer_injection_aborts(Config) ->
    %% Wire-level proof that a CR/LF in a response trailer never reaches the
    %% wire. A raw client reads the server's actual stream bytes: with the
    %% check the server sends the 200 HEADERS then RESETS the stream, so the
    %% malformed value ("a\r\nb" = <<97,13,10,98>>) is never emitted; without
    %% it, QPACK encodes those bytes into a trailer frame and the stream
    %% finishes cleanly. A conformant h3 client cannot show this -- it
    %% rejects the bad field either way -- so this drives a raw client.
    Conn = ll_connect(?config(port, Config)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        Block = roadrunner_qpack:encode(headers(~"GET", ~"/stream-bad-trailers")),
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_headers(Block), true
        ),
        Result = ll_collect_until_end(Conn, StreamId, <<>>),
        %% The server aborts the stream rather than completing it normally,
        ?assertMatch({reset, _, _}, Result),
        {reset, _ErrorCode, Bytes} = Result,
        %% and the malformed trailer value never appears on the wire.
        ?assertEqual(nomatch, binary:match(Bytes, <<$a, $\r, $\n, $b>>))
    after
        ll_close(Conn)
    end.

client_header_limit_buffered_500(Config) ->
    %% RFC 9114 §4.2.2: a client that sent SETTINGS_MAX_FIELD_SECTION_SIZE
    %% gets no header section over it. A response whose headers are over
    %% the client's 500 bytes becomes a 500; one within it is sent as is,
    %% and a client that set no limit gets the large headers.
    Port = ?config(port, Config),
    Limited = connect(Port, #{h3_settings => #{max_field_section_size => 500}}),
    ?assertMatch({500, _}, status_body(get(Limited, ~"/big-header"))),
    ?assertEqual({200, ~"ok"}, status_body(get(Limited, ~"/"))),
    close(Limited),
    Unlimited = connect(Port),
    {200, Headers, ~"big"} = get(Unlimited, ~"/big-header"),
    ?assertEqual(binary:copy(~"v", 1000), proplists:get_value(~"x-big", Headers)),
    close(Unlimited).

client_header_limit_stream_500(Config) ->
    %% The same for a streamed response: its headers are checked before
    %% they are sent, so it can still become a 500.
    Conn = connect(?config(port, Config), #{h3_settings => #{max_field_section_size => 500}}),
    ?assertMatch({500, _}, status_body(get(Conn, ~"/stream-big-header"))),
    ?assertEqual({200, ~"chunk1-chunk2"}, status_body(get(Conn, ~"/stream"))),
    close(Conn).

client_header_limit_trailers_reset(Config) ->
    %% Trailers over the client's limit come after the status is sent, so
    %% the stream is reset (H3_INTERNAL_ERROR) instead; trailers within it
    %% are sent.
    Conn = connect(?config(port, Config), #{h3_settings => #{max_field_section_size => 500}}),
    ?assertEqual({error, {stream_reset, 16#0102}}, get(Conn, ~"/stream-big-trailers")),
    ?assertEqual({200, ~"body"}, status_body(get(Conn, ~"/stream-trailers"))),
    close(Conn).

client_header_limit_below_500_resets(Config) ->
    %% A limit too small for even the 500's few fields: nothing the server
    %% can answer fits, so the stream is reset (H3_INTERNAL_ERROR).
    Conn = connect(?config(port, Config), #{h3_settings => #{max_field_section_size => 50}}),
    ?assertEqual({error, {stream_reset, 16#0102}}, get(Conn, ~"/")),
    close(Conn).

unfinished_stream_on_normal_exit_resets(Config) ->
    %% A stream fun that ends its worker with `exit(normal)` before the FIN
    %% gets the stream reset (H3_INTERNAL_ERROR), not left open; after the
    %% FIN the same exit leaves the complete response alone.
    Conn = ll_connect(?config(port, Config)),
    try
        Unfinished = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn,
            Unfinished,
            roadrunner_quic_h3_frame:encode_headers(
                roadrunner_qpack:encode(headers(~"GET", ~"/stream-exit-normal"))
            ),
            true
        ),
        ?assertMatch({reset, 16#0102, _}, ll_collect_until_end(Conn, Unfinished, <<>>)),
        Finished = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn,
            Finished,
            roadrunner_quic_h3_frame:encode_headers(
                roadrunner_qpack:encode(headers(~"GET", ~"/stream-fin-exit-normal"))
            ),
            true
        ),
        ?assertMatch({fin, _}, ll_collect_until_end(Conn, Finished, <<>>))
    after
        ll_close(Conn)
    end.

expect_continue_gets_interim_100(Config) ->
    %% RFC 9110 §10.1.1: a request expecting `100-continue` with a body to
    %% follow gets the interim 100 right away (a HEADERS frame with
    %% `:status` alone, no FIN), then its final response once the body is in.
    Conn = ll_connect(?config(port, Config)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, expect_headers(~"3", ~"100-continue"), false
        ),
        receive
            {quic_test_stream, Conn, StreamId, Interim, false} ->
                {ok, {headers, Block}, <<>>} = roadrunner_quic_test_h3:decode_frame(Interim),
                ?assertEqual({ok, [{~":status", ~"100"}]}, roadrunner_qpack:decode(Block))
        after 5000 -> ct:fail(no_interim_response)
        end,
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_data(~"abc", 3), true
        ),
        {fin, Bytes} = ll_collect_until_end(Conn, StreamId, <<>>),
        {ok, {headers, Final}, _} = roadrunner_quic_test_h3:decode_frame(Bytes),
        ?assertMatch({ok, [{~":status", ~"200"} | _]}, roadrunner_qpack:decode(Final))
    after
        ll_close(Conn)
    end.

expect_continue_without_credit_holds_up_nothing(Config) ->
    %% The client grants the stream no credit, so the 100 waits for it. The
    %% connection's other requests are served meanwhile, and a drain reaches
    %% the client; once the credit comes, so does the 100, and the request
    %% goes on.
    Conn = connect(?config(port, Config), #{stream_window => 0}),
    {ok, Held} = roadrunner_quic_test_h3:open_request(
        Conn, headers(~"POST", ~"/echo") ++ [{~"expect", ~"100-continue"}], false
    ),
    {ok, Other} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/method")),
    ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, Other, 10_000),
    ?assertMatch({200, _, ~"GET"}, collect(Conn, Other)),
    [LoopPid] = drain_members(?config(listener, Config)),
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    %% The control stream, open since the handshake, had none either.
    ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, 3, 10_000),
    ?assertEqual({goaway, Other + 4}, await_goaway(Conn)),
    ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, Held, 10_000),
    ok = roadrunner_quic_test_h3:send_data(Conn, Held, ~"hi", true),
    ?assertMatch(
        {[[{~":status", ~"100"}], [{~":status", ~"200"} | _]], ~"hi"},
        roadrunner_quic_test_h3:collect_all(Conn, Held)
    ),
    close(Conn).

expect_continue_without_length_gets_interim_100(Config) ->
    %% No declared length to hold against the cap: the client is asked for
    %% its body, and the cap applies as it arrives.
    Conn = ll_connect(?config(port, Config)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn,
            StreamId,
            roadrunner_quic_h3_frame:encode_headers(
                roadrunner_qpack:encode(
                    headers(~"POST", ~"/echo") ++ [{~"expect", ~"100-continue"}]
                )
            ),
            false
        ),
        receive
            {quic_test_stream, Conn, StreamId, Interim, false} ->
                {ok, {headers, Block}, <<>>} = roadrunner_quic_test_h3:decode_frame(Interim),
                ?assertEqual({ok, [{~":status", ~"100"}]}, roadrunner_qpack:decode(Block))
        after 5000 -> ct:fail(no_interim_response)
        end,
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_data(~"abc", 3), true
        ),
        {fin, Bytes} = ll_collect_until_end(Conn, StreamId, <<>>),
        {ok, {headers, Final}, _} = roadrunner_quic_test_h3:decode_frame(Bytes),
        ?assertMatch({ok, [{~":status", ~"200"} | _]}, roadrunner_qpack:decode(Final))
    after
        ll_close(Conn)
    end.

expect_continue_over_the_cap_gets_413(_Config) ->
    %% A declared `content-length` already over `max_content_length` is the
    %% final status the headers settle: 413 at once, not a 100 that would
    %% have the client send a body we refuse.
    Name = listener_name(expect_continue_over_the_cap_gets_413),
    {ok, _} = start_h3(Name, #{max_content_length => 2}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(
            Conn,
            headers(~"POST", ~"/echo") ++
                [{~"content-length", ~"3"}, {~"expect", ~"100-Continue"}],
            false
        ),
        ?assertMatch({413, _, _}, collect(Conn, StreamId))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

expect_continue_unrepresentable_length_resets(Config) ->
    %% A `content-length` past 2^63 - 1 is malformed (RFC 9114 §4.1.2): the
    %% stream is reset with H3_MESSAGE_ERROR, and no 100 asks for its body.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn,
        headers(~"POST", ~"/echo") ++
            [{~"content-length", ~"99999999999999999999"}, {~"expect", ~"100-continue"}],
        false
    ),
    ?assertEqual({error, {stream_reset, 16#10e}}, collect(Conn, StreamId)),
    ?assertMatch({200, _, _}, get(Conn, ~"/")),
    close(Conn).

route_body_cap_raises(_Config) ->
    %% `/up` raises the 8-byte listener cap to 64: a body past the listener's
    %% cap asks its route once, and is then held to the route's.
    Name = listener_name(route_body_cap_raises),
    {ok, _} = start_h3(Name, route_cap_opts()),
    Port = roadrunner_listener:port(Name),
    Conn = connect(Port),
    try
        ?assertEqual({200, ~"20"}, status_body(post(Conn, ~"/up", binary:copy(~"x", 20)))),
        ?assertMatch({413, _, _}, post(Conn, ~"/up", binary:copy(~"x", 65))),
        ?assertMatch({413, _, _}, post(Conn, ~"/plain", binary:copy(~"x", 9))),
        %% HEADERS and an over-cap DATA frame in one chunk: the field section
        %% is decoded to route the body, and kept for dispatch.
        Raw = ll_connect(Port),
        try
            StreamId = roadrunner_quic_test_conn:open_bidi(Raw),
            ok = roadrunner_quic_test_conn:send(
                Raw,
                StreamId,
                [
                    roadrunner_quic_h3_frame:encode_headers(
                        roadrunner_qpack:encode(headers(~"POST", ~"/up"))
                    ),
                    roadrunner_quic_h3_frame:encode_data(binary:copy(~"x", 20), 20)
                ],
                false
            ),
            ok = roadrunner_quic_test_conn:send(
                Raw, StreamId, roadrunner_quic_h3_frame:encode_data(~"12345", 5), true
            ),
            {fin, Bytes} = ll_collect_until_end(Raw, StreamId, <<>>),
            {ok, {headers, Final}, Rest} = roadrunner_quic_test_h3:decode_frame(Bytes),
            ?assertMatch({ok, [{~":status", ~"200"} | _]}, roadrunner_qpack:decode(Final)),
            ?assertMatch({ok, {data, ~"25"}, _}, roadrunner_quic_test_h3:decode_frame(Rest)),
            %% The same with the end of the request in the chunk too.
            Whole = roadrunner_quic_test_conn:open_bidi(Raw),
            ok = roadrunner_quic_test_conn:send(
                Raw,
                Whole,
                [
                    roadrunner_quic_h3_frame:encode_headers(
                        roadrunner_qpack:encode(headers(~"POST", ~"/up"))
                    ),
                    roadrunner_quic_h3_frame:encode_data(binary:copy(~"x", 20), 20)
                ],
                true
            ),
            {fin, WholeBytes} = ll_collect_until_end(Raw, Whole, <<>>),
            {ok, {headers, WholeFinal}, WholeRest} = roadrunner_quic_test_h3:decode_frame(
                WholeBytes
            ),
            ?assertMatch({ok, [{~":status", ~"200"} | _]}, roadrunner_qpack:decode(WholeFinal)),
            ?assertMatch({ok, {data, ~"20"}, _}, roadrunner_quic_test_h3:decode_frame(WholeRest))
        after
            ll_close(Raw)
        end
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

route_body_cap_lowers(_Config) ->
    %% `/small` lowers the cap to 2: the connection holds the body to the
    %% listener's cap, and the route's smaller one applies once routed.
    Name = listener_name(route_body_cap_lowers),
    {ok, _} = start_h3(Name, route_cap_opts()),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({413, _, _}, post(Conn, ~"/small", ~"abc")),
        ?assertEqual({200, ~"2"}, status_body(post(Conn, ~"/small", ~"ab")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

route_body_cap_expect_continue(_Config) ->
    %% The interim 100 and the early 413 follow the route's cap.
    Name = listener_name(route_body_cap_expect_continue),
    {ok, _} = start_h3(Name, route_cap_opts()),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        Within = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn, Within, route_expect_headers(~"/up", ~"20"), false
        ),
        receive
            {quic_test_stream, Conn, Within, Interim, false} ->
                {ok, {headers, Block}, <<>>} = roadrunner_quic_test_h3:decode_frame(Interim),
                ?assertEqual({ok, [{~":status", ~"100"}]}, roadrunner_qpack:decode(Block))
        after 5000 -> ct:fail(no_interim_response)
        end,
        ok = roadrunner_quic_test_conn:send(
            Conn, Within, roadrunner_quic_h3_frame:encode_data(binary:copy(~"x", 20), 20), true
        ),
        {fin, Bytes} = ll_collect_until_end(Conn, Within, <<>>),
        {ok, {headers, Final}, _} = roadrunner_quic_test_h3:decode_frame(Bytes),
        ?assertMatch({ok, [{~":status", ~"200"} | _]}, roadrunner_qpack:decode(Final)),
        Over = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn, Over, route_expect_headers(~"/small", ~"3"), false
        ),
        {fin, Refused} = ll_collect_until_end(Conn, Over, <<>>),
        {ok, {headers, Refusal}, _} = roadrunner_quic_test_h3:decode_frame(Refused),
        ?assertMatch({ok, [{~":status", ~"413"} | _]}, roadrunner_qpack:decode(Refusal))
    after
        ll_close(Conn),
        roadrunner_listener:stop(Name)
    end.

route_rate_limit_refuses(_Config) ->
    %% `/login` allows one request a minute per client, checked by the stream
    %% worker once the request is routed; `/open` sets no limit.
    Name = listener_name(route_rate_limit_refuses),
    {ok, _} = start_h3(Name, #{
        routes => [
            #{
                path => ~"/login",
                handler => roadrunner_client_ip_handler,
                rate_limit => #{rate => 1, period => 60}
            },
            {~"/open", roadrunner_client_ip_handler}
        ]
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({200, _, _}, get(Conn, ~"/login")),
        {429, Headers, _} = get(Conn, ~"/login"),
        ?assertEqual({~"retry-after", ~"60"}, lists:keyfind(~"retry-after", 1, Headers)),
        ?assertMatch({200, _, _}, get(Conn, ~"/open"))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

%% An 8-byte listener cap and routes that raise it (`/up`), lower it
%% (`/small`) or keep it (`/plain`).
route_cap_opts() ->
    #{
        max_content_length => 8,
        routes => [
            #{path => ~"/up", handler => roadrunner_body_size_handler, max_content_length => 64},
            #{path => ~"/small", handler => roadrunner_body_size_handler, max_content_length => 2},
            {~"/plain", roadrunner_body_size_handler}
        ]
    }.

%% A POST HEADERS frame to `Path`, its body to follow, with a declared
%% `content-length` and `expect: 100-continue`.
route_expect_headers(Path, ContentLength) ->
    roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode(
            headers(~"POST", Path) ++
                [{~"content-length", ContentLength}, {~"expect", ~"100-continue"}]
        )
    ).

other_expectation_gets_no_interim(Config) ->
    %% Only `100-continue` asks for the interim response. Any other
    %% expectation is refused from the headers, before the body.
    Conn = ll_connect(?config(port, Config)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, expect_headers(~"3", ~"something-else"), false
        ),
        ?assertMatch({417, _}, ll_collect(Conn, StreamId, <<>>))
    after
        ll_close(Conn)
    end.

%% A POST HEADERS frame, its body to follow, with a declared
%% `content-length` and an `expect` field.
expect_headers(ContentLength, Expect) ->
    roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode(
            headers(~"POST", ~"/echo") ++
                [{~"content-length", ContentLength}, {~"expect", Expect}]
        )
    ).

real_ip_resolves_client_behind_trusted_proxy(_Config) ->
    %% The loopback peer is a trusted proxy here, so the client address
    %% comes from its `X-Forwarded-For`.
    Name = listener_name(real_ip_resolves_client_behind_trusted_proxy),
    {ok, _} = start_h3(Name, #{
        real_ip => #{trusted_proxies => [~"127.0.0.1"]},
        routes => roadrunner_client_ip_handler
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(
            Conn, headers(~"GET", ~"/") ++ [{~"x-forwarded-for", ~"203.0.113.7, 127.0.0.1"}]
        ),
        ?assertEqual({200, ~"203.0.113.7"}, status_body(collect(Conn, StreamId)))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

oversized_413(_Config) ->
    Name = listener_name(oversized_413),
    {ok, _} = start_h3(Name, #{max_content_length => 8}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(
            Conn, headers(~"POST", ~"/echo"), false
        ),
        %% First chunk already exceeds the 8-byte cap → 413.
        ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, binary:copy(<<"x">>, 32), false),
        ?assertMatch({413, _, _}, collect(Conn, StreamId)),
        %% A trailing chunk on the already-answered stream is ignored.
        _ = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"more", true),
        ok
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

oversized_headers_431(_Config) ->
    %% A request whose encoded field section exceeds `max_header_block` is
    %% answered 431, rejected by the conn loop before dispatch (parity with
    %% the body 413). A small cap keeps the over-cap header inside one packet,
    %% so the server rejects it on the first frame rather than mid-flood.
    Name = listener_name(oversized_headers_431),
    {ok, _} = start_h3(Name, #{
        protocols => [{http3, #{max_header_block => 100}}]
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        Headers = headers(~"GET", ~"/") ++ [{~"x-big", binary:copy(<<"v">>, 300)}],
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, Headers, false),
        ?assertMatch({431, _, _}, collect(Conn, StreamId)),
        %% The connection survives the rejection and serves a fresh request.
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

advertises_max_field_section_size(_Config) ->
    %% RFC 9114 §7.2.4.1: the server advertises SETTINGS_MAX_FIELD_SECTION_SIZE
    %% on its control stream so conformant clients self-limit (§4.2.2). A
    %% connected client reads it back via get_peer_settings.
    Name = listener_name(advertises_max_field_section_size),
    {ok, _} = start_h3(Name, #{
        protocols => [{http3, #{max_field_section_size => 54321}}]
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        Settings = roadrunner_quic_test_h3:get_peer_settings(Conn),
        ?assertEqual(54321, maps:get(max_field_section_size, Settings))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

idle_timeout_is_the_keep_alive_timeout(_Config) ->
    %% The QUIC max_idle_timeout the server offers (RFC 9000 §10.1) is the
    %% listener's keep_alive_timeout, at least 1 s: a 0 there means "no
    %% keep-alive wait" on HTTP/1.1, while a 0 here would mean no limit.
    ?assertEqual(60000, offered_idle_timeout(#{})),
    ?assertEqual(2500, offered_idle_timeout(#{keep_alive_timeout => 2500})),
    ?assertEqual(1000, offered_idle_timeout(#{keep_alive_timeout => 0})).

offered_idle_timeout(Opts) ->
    Name = listener_name(idle_timeout_is_the_keep_alive_timeout),
    {ok, _} = start_h3(Name, Opts),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        roadrunner_quic_test_conn:max_idle_timeout(Conn)
    after
        ll_close(Conn),
        roadrunner_listener:stop(Name)
    end.

advertises_grease_setting(Config) ->
    %% RFC 9114 §7.2.4.1: the server includes a reserved "GREASE" setting
    %% (id 0x1f*N+0x21) in its control-stream SETTINGS so peers that
    %% mishandle unknown settings are caught early. A conformant client
    %% keeps the unknown id under its integer key and otherwise ignores it.
    Conn = connect(?config(port, Config)),
    Settings = roadrunner_quic_test_h3:get_peer_settings(Conn),
    ?assertMatch(#{16#1f21 := 0}, Settings),
    close(Conn).

field_section_too_large_431(_Config) ->
    %% RFC 9114 §4.2.2: a request whose DECODED field section exceeds the
    %% advertised MAX_FIELD_SECTION_SIZE is answered 431. A conformant h3
    %% client self-limits to the advertised value, so this drives a raw,
    %% non-conformant client (the same codecs roadrunner's server uses)
    %% over a plain QUIC stream. A 300-byte header stays well under
    %% the 16384 encoded cap but blows the tiny 200-byte decoded limit.
    Name = listener_name(field_section_too_large_431),
    {ok, _} = start_h3(Name, #{
        protocols => [{http3, #{max_field_section_size => 200}}]
    }),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        Headers = headers(~"GET", ~"/") ++ [{~"x-pad", binary:copy(<<"v">>, 300)}],
        Block = iolist_to_binary(roadrunner_qpack:encode(Headers)),
        %% Stay under the 16384 encoded cap so the ENCODED gate can't fire;
        %% the decoded size (well over the 200 cap) is what triggers the 431.
        ?assert(byte_size(Block) < 16384),
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_headers(Block), true
        ),
        ?assertEqual(431, raw_h3_response_status(Conn, StreamId, <<>>))
    after
        ll_close(Conn),
        roadrunner_listener:stop(Name)
    end.

%% Accumulate raw QUIC stream data on `StreamId` until the leading h3
%% HEADERS frame is complete, then QPACK-decode it and return `:status`
%% as an integer. Ignores frames on the server's control / QPACK streams.
raw_h3_response_status(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Bin, _Fin} ->
            Buf = <<Acc/binary, Bin/binary>>,
            case roadrunner_quic_test_h3:decode_frame(Buf) of
                {ok, {headers, Block}, _Rest} ->
                    {ok, Hdrs} = roadrunner_qpack:decode(Block),
                    binary_to_integer(proplists:get_value(~":status", Hdrs));
                {more, _} ->
                    raw_h3_response_status(Conn, StreamId, Buf);
                {error, Reason} ->
                    ct:fail({h3_frame_decode_error, Reason})
            end
    after 5000 ->
        ct:fail(no_h3_response)
    end.

protocols_tuple_form(_Config) ->
    Name = listener_name(protocols_tuple_form),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http3, #{}}],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_h3_test_handler
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

%% `ip` restricts the whole listener, including the HTTP/3 UDP socket, to a
%% single interface: an h3 listener bound to loopback still serves a request
%% over loopback, proving `ip` threads through to the QUIC bind, not just TCP.
ip_binds_loopback(_Config) ->
    Name = listener_name(ip_binds_loopback),
    {ok, _} = start_h3(Name, #{ip => {127, 0, 0, 1}}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

certfile_keyfile(Config) ->
    %% Drive the listener through `certfile` / `keyfile` PEM paths
    %% (the production form) rather than inline DER, by writing the
    %% test PKI out to disk first.
    Server = roadrunner_test_certs:server_opts(),
    {cert, CertDer} = lists:keyfind(cert, 1, Server),
    {key, {KeyType, KeyDer}} = lists:keyfind(key, 1, Server),
    Dir = ?config(priv_dir, Config),
    CertFile = filename:join(Dir, "h3_cert.pem"),
    KeyFile = filename:join(Dir, "h3_key.pem"),
    ok = file:write_file(
        CertFile, public_key:pem_encode([{'Certificate', CertDer, not_encrypted}])
    ),
    ok = file:write_file(KeyFile, public_key:pem_encode([{KeyType, KeyDer, not_encrypted}])),
    Name = listener_name(certfile_keyfile),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        %% Exercise the `{http3, #{...}}` tuple form + the
        %% `max_header_block` flatten path through a real boot.
        protocols => [{http3, #{max_header_block => 32768}}],
        tls => [{certfile, CertFile}, {keyfile, KeyFile}],
        routes => roadrunner_h3_test_handler
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

encrypted_keyfile(Config) ->
    %% One set of options, with a password for the key, serves TCP and QUIC.
    Server = roadrunner_test_certs:server_opts(),
    {cert, CertDer} = lists:keyfind(cert, 1, Server),
    {key, {KeyType, KeyDer}} = lists:keyfind(key, 1, Server),
    Dir = ?config(priv_dir, Config),
    CertFile = filename:join(Dir, "h3_encrypted_cert.pem"),
    KeyFile = filename:join(Dir, "h3_encrypted_key.pem"),
    ok = file:write_file(
        CertFile, public_key:pem_encode([{'Certificate', CertDer, not_encrypted}])
    ),
    ok = file:write_file(
        KeyFile,
        public_key:pem_encode([
            public_key:pem_entry_encode(
                KeyType,
                public_key:der_decode(KeyType, KeyDer),
                {{"AES-256-CBC", crypto:strong_rand_bytes(16)}, "a password"}
            )
        ])
    ),
    Name = listener_name(encrypted_keyfile),
    Port = free_tcp_and_udp_port(),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => Port,
        protocols => [http1, http3],
        tls => [{certfile, CertFile}, {keyfile, KeyFile}, {password, "a password"}],
        routes => roadrunner_h3_test_handler
    }),
    try
        {ok, Sock} = ssl:connect({127, 0, 0, 1}, Port, [{verify, verify_none}], 5000),
        ok = ssl:close(Sock),
        Conn = connect(Port),
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        close(Conn)
    after
        roadrunner_listener:stop(Name)
    end.

certs_keys_form(_Config) ->
    %% OTP's modern `certs_keys` form (a list of cert/key config maps)
    %% works for h3, the same as on the TCP listener.
    Server = roadrunner_test_certs:server_opts(),
    {cert, CertDer} = lists:keyfind(cert, 1, Server),
    {key, Key} = lists:keyfind(key, 1, Server),
    Name = listener_name(certs_keys_form),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [http3],
        tls => [{certs_keys, [#{cert => CertDer, key => Key}]}],
        routes => roadrunner_h3_test_handler
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

cert_chain(Config) ->
    %% A `certfile` bundling the leaf cert and an intermediate (a
    %% Let's Encrypt style `fullchain.pem`) is split into the leaf and
    %% its chain; the listener starts and serves with the chain set.
    Server = roadrunner_test_certs:server_opts(),
    {cert, LeafDer} = lists:keyfind(cert, 1, Server),
    {key, {KeyType, KeyDer}} = lists:keyfind(key, 1, Server),
    {cacerts, [CaDer | _]} = lists:keyfind(cacerts, 1, Server),
    Dir = ?config(priv_dir, Config),
    FullChain = filename:join(Dir, "h3_fullchain.pem"),
    KeyFile = filename:join(Dir, "h3_chain_key.pem"),
    ok = file:write_file(
        FullChain,
        public_key:pem_encode([
            {'Certificate', LeafDer, not_encrypted},
            {'Certificate', CaDer, not_encrypted}
        ])
    ),
    ok = file:write_file(KeyFile, public_key:pem_encode([{KeyType, KeyDer, not_encrypted}])),
    Name = listener_name(cert_chain),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [http3],
        tls => [{certfile, FullChain}, {keyfile, KeyFile}],
        routes => roadrunner_h3_test_handler
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

quic_start_failure_releases_tcp(_Config) ->
    %% TCP binds but the QUIC listener can't (its UDP port is taken), so
    %% `init/1` closes the TCP socket it already opened and fails to start.
    process_flag(trap_exit, true),
    %% Pin a port that is free for TCP but occupied for UDP, so the TCP
    %% listen reliably succeeds and only the QUIC (UDP) bind fails. Using
    %% a bare UDP-ephemeral port let the TCP listen occasionally fail
    %% first (when that port happened to be TCP-taken), which dodged the
    %% "release TCP after QUIC fails" branch this test is meant to cover.
    {Occupier, Port} = udp_occupied_tcp_free_port(),
    try
        Result = roadrunner_listener:start_link(listener_name(quic_start_failure_releases_tcp), #{
            port => Port,
            protocols => [http1, http3],
            tls => roadrunner_test_certs:server_opts(),
            routes => roadrunner_h3_test_handler
        }),
        ?assertMatch({error, {listen_failed, _}}, Result)
    after
        ok = gen_udp:close(Occupier)
    end.

co_listen(_Config) ->
    Name = listener_name(co_listen),
    Port = free_tcp_and_udp_port(),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => Port,
        protocols => [http1, http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_h3_test_handler
    }),
    try
        ?assertEqual(Port, roadrunner_listener:port(Name)),
        %% h1 over TCP+TLS on the same port.
        {ok, Sock} = ssl:connect(
            {127, 0, 0, 1},
            Port,
            [
                {verify, verify_none},
                binary,
                {active, false},
                {alpn_advertised_protocols, [~"http/1.1"]}
            ],
            5000
        ),
        ok = ssl:send(Sock, ~"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
        {ok, Reply} = ssl:recv(Sock, 0, 5000),
        ReplyBin = iolist_to_binary(Reply),
        ?assertMatch(<<"HTTP/1.1 200", _/binary>>, ReplyBin),
        %% RFC 7838: the h1 response advertises the co-served h3 endpoint.
        AltSvc = <<"h3=\":", (integer_to_binary(Port))/binary, "\"">>,
        ?assertNotEqual(nomatch, binary:match(ReplyBin, AltSvc)),
        ok = ssl:close(Sock),
        %% h3 over UDP on the same port.
        Conn = connect(Port),
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        close(Conn)
    after
        roadrunner_listener:stop(Name)
    end.

rejects_http3_without_tls(_Config) ->
    process_flag(trap_exit, true),
    Result = roadrunner_listener:start_link(listener_name(rejects_http3_without_tls), #{
        port => 0,
        protocols => [http3],
        routes => roadrunner_h3_test_handler
    }),
    ?assertMatch(
        {error, {{listener_opt_conflict, protocols, [http3], http3_requires_tls}, _Stack}},
        Result
    ).

rejects_http3_without_tls_1_3(_Config) ->
    %% QUIC speaks TLS 1.3 and nothing older (RFC 9001 §4.2), so `versions`
    %% without it and `http3` contradict each other.
    process_flag(trap_exit, true),
    [
        ?assertMatch(
            {error, {
                {listener_opt_conflict, protocols, [http1, http3], http3_requires_tls_1_3},
                _Stack
            }},
            roadrunner_listener:start_link(listener_name(rejects_http3_without_tls_1_3), #{
                port => 0,
                protocols => [http1, http3],
                tls => Versions ++ roadrunner_test_certs:server_opts(),
                routes => roadrunner_h3_test_handler
            })
        )
     || Versions <- [
            [{versions, ['tlsv1.2']}],
            %% `ssl` takes the last of an option given twice.
            [{versions, ['tlsv1.3']}, {versions, ['tlsv1.2']}]
        ]
    ].

co_listen_on_tls_1_3_alone(_Config) ->
    %% `versions` is about TCP; HTTP/3 has TLS 1.3 in any case.
    Name = listener_name(co_listen_on_tls_1_3_alone),
    Port = free_tcp_and_udp_port(),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => Port,
        protocols => [http1, http3],
        tls => [{versions, ['tlsv1.3']} | roadrunner_test_certs:server_opts()],
        routes => roadrunner_h3_test_handler
    }),
    try
        {ok, Sock} = ssl:connect({127, 0, 0, 1}, Port, [{verify, verify_none}]),
        ?assertEqual({ok, [{protocol, 'tlsv1.3'}]}, ssl:connection_information(Sock, [protocol])),
        ok = ssl:close(Sock),
        Conn = connect(Port),
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        close(Conn)
    after
        roadrunner_listener:stop(Name)
    end.

rejects_http3_with_required_client_certs(_Config) ->
    %% HTTP/3 asks no client for a certificate, so it cannot serve a
    %% listener that requires one, which `verify_peer` does unless
    %% `fail_if_no_peer_cert` is `false`. Asking without requiring is fine,
    %% and so is requiring one over TCP alone.
    process_flag(trap_exit, true),
    Name = listener_name(rejects_http3_with_required_client_certs),
    Certs = roadrunner_test_certs:server_opts(),
    Requires = [{verify, verify_peer} | Certs],
    Asks = [{fail_if_no_peer_cert, false} | Requires],
    Start = fun(Protocols, Tls) ->
        roadrunner_listener:start_link(Name, #{
            port => 0, protocols => Protocols, tls => Tls, routes => roadrunner_h3_test_handler
        })
    end,
    [
        ?assertMatch(
            {error, {
                {listener_opt_conflict, protocols, [http1, http3], http3_has_no_client_certs},
                _Stack
            }},
            Start([http1, http3], Tls)
        )
     || Tls <- [
            Requires,
            [{fail_if_no_peer_cert, true} | Requires],
            [{sni_hosts, [{"a.test", []}, {"b.test", [{verify, verify_peer}]}]} | Certs],
            [{sni_hosts, [{"a.test", [{fail_if_no_peer_cert, true}]}]} | Asks],
            %% `ssl` takes the last of an option given twice.
            [{verify, verify_none}, {verify, verify_peer} | Certs],
            Requires ++ [{fail_if_no_peer_cert, false}, {fail_if_no_peer_cert, true}],
            [{sni_hosts, []}, {sni_hosts, [{"b.test", [{verify, verify_peer}]}]} | Certs],
            %% A host that turns `verify_peer` on does not take the `false`
            %% around it.
            [
                {fail_if_no_peer_cert, false},
                {sni_hosts, [{"b.test", [{verify, verify_peer}]}]}
                | Certs
            ]
        ]
    ],
    [
        begin
            {ok, _} = Start(Protocols, Tls),
            ok = roadrunner_listener:stop(Name)
        end
     || {Protocols, Tls} <- [
            {[http1, http3], Asks},
            {[http1, http3], [{sni_hosts, [{"a.test", []}]} | Certs]},
            {[http1, http3], [{sni_hosts, [{"a.test", [{verify, verify_peer}]}]} | Asks]},
            {[http1, http3], [{verify, verify_peer}, {verify, verify_none} | Certs]},
            {[http1, http2], Requires}
        ]
    ].

max_clients_refuse(_Config) ->
    Name = listener_name(max_clients_refuse),
    {ok, _} = start_h3(Name, #{max_clients => 1}),
    Port = roadrunner_listener:port(Name),
    Conn1 = connect(Port),
    try
        %% Conn1 holds the only slot and stays open.
        ?assertEqual({200, ~"ok"}, status_body(get(Conn1, ~"/"))),
        %% Conn2 is refused: either the handshake never completes, or it
        %% connects but no request gets a response before the close.
        case try_connect(Port) of
            {ok, Conn2} ->
                ?assertEqual(error, try_get(Conn2, ~"/")),
                close(Conn2);
            {error, _} ->
                ok
        end
    after
        close(Conn1),
        roadrunner_listener:stop(Name)
    end.

unproven_addresses_wait_for_a_place(_Config) ->
    %% Of the clients whose address is not proven, 16 may start without finishing at
    %% each listener, and a quarter of `max_clients` in all, in the time a handshake
    %% has, here an hour. With as many that never answer, the next client is asked to
    %% prove its address first (RFC 9000 §8.1.2), and is served all the same.
    [
        begin
            Name = listener_name(unproven_addresses_wait_for_a_place),
            {ok, _} = start_h3(Name, Opts#{
                protocols => [{http3, #{listeners => 1}}], tls_handshake_timeout => 3600000
            }),
            Port = roadrunner_listener:port(Name),
            {ok, Silent} = roadrunner_quic_socket:open(0),
            try
                [ok = first_packet(Silent, Port) || _ <- lists:seq(2, Places)],
                ?assertNot(asked_to_prove_its_address(Port)),
                ok = first_packet(Silent, Port),
                ?assert(asked_to_prove_its_address(Port))
            after
                roadrunner_quic_socket:close(Silent),
                roadrunner_listener:stop(Name)
            end
        end
     || {Opts, Places} <- [{#{}, 16}, {#{max_clients => 8}, 2}, {#{max_clients => 3}, 1}]
    ].

%% The first packet of a client that never says more.
first_packet(Socket, Port) ->
    DCID = crypto:strong_rand_bytes(8),
    Initial = roadrunner_quic_test_client:seal(
        initial, 0, roadrunner_quic_keys:initial_client(DCID), [ping], DCID, ~"silent01"
    ),
    roadrunner_quic_socket:send(Socket, {127, 0, 0, 1}, Port, Initial).

asked_to_prove_its_address(Port) ->
    Conn = connect(Port),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    Retried = roadrunner_quic_test_conn:retried(Conn),
    close(Conn),
    Retried.

single_listener_ephemeral_port(_Config) ->
    %% A pool of one binds without reuseport, so it takes the ephemeral port
    %% itself rather than one a reuseport probe holds.
    Name = listener_name(single_listener_ephemeral_port),
    {ok, _} = start_h3(Name, #{protocols => [{http3, #{listeners => 1}}]}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/")))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

max_concurrent_requests_refuse(_Config) ->
    %% A listener with an in-flight ceiling of 1. A `/loop` request parks a
    %% long-lived worker holding the only slot; a second request on the same
    %% connection is refused (H3_REQUEST_REJECTED) and bumps the `throttled`
    %% count from `info/1`. Stopping the loop worker frees the slot.
    Name = listener_name(max_concurrent_requests_refuse),
    {ok, _} = start_h3(Name, #{max_concurrent_requests => 1}),
    Port = roadrunner_listener:port(Name),
    Conn = connect(Port),
    try
        {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
        %% The parked worker holds the single in-flight slot, so the next
        %% request is over the ceiling and gets no response.
        ?assertEqual(error, try_get(Conn, ~"/")),
        ?assert(maps:get(throttled, roadrunner_listener:info(Name)) >= 1),
        %% Releasing the worker frees the slot; a fresh request succeeds once
        %% the worker's `DOWN` has run (the slot release is async, so retry).
        WorkerRef = monitor(process, Worker),
        Worker ! stop,
        receive
            {'DOWN', WorkerRef, process, Worker, _} -> ok
        after 5000 -> ct:fail(loop_worker_did_not_exit)
        end,
        ?assertEqual({200, ~"ok"}, status_body(retry_get(Conn, ~"/", 50)))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

max_concurrent_requests_shed(_Config) ->
    %% The same ceiling of 1 on a shed listener: the request over it is
    %% answered 503 with the configured Retry-After instead of being reset
    %% with H3_REQUEST_REJECTED, no handler runs for it, and it is counted
    %% as throttled. The connection carries on once the slot frees.
    Name = listener_name(max_concurrent_requests_shed),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1, overload_mode => {shed, #{retry_after => 7}}
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ok = wait_for_unregister(roadrunner_h3_loop_test, 5000),
        {ok, _StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
        {503, Headers, Body} = get(Conn, ~"/loop"),
        ?assertEqual(~"7", proplists:get_value(~"retry-after", Headers)),
        ?assertEqual(~"", iolist_to_binary(Body)),
        %% A handler run for the shed request would have re-registered
        %% the name.
        ?assertEqual(Worker, whereis(roadrunner_h3_loop_test)),
        ?assertMatch(#{throttled := 1}, roadrunner_listener:info(Name)),
        WorkerRef = monitor(process, Worker),
        Worker ! stop,
        receive
            {'DOWN', WorkerRef, process, Worker, _} -> ok
        after 5000 -> ct:fail(loop_worker_did_not_exit)
        end,
        ?assertEqual({200, ~"ok"}, status_body(retry_get(Conn, ~"/", 50)))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

max_concurrent_requests_queue(_Config) ->
    %% Same ceiling of 1, but the listener queues instead of refusing. The
    %% second request parks until the loop worker lets go of the slot, and
    %% is then served rather than rejected. `open_request/2` and
    %% `collect/2` are separate calls, so the request can be in flight
    %% while the slot is freed.
    Name = listener_name(max_concurrent_requests_queue),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        %% An earlier case uses the same registered name, so wait for it to
        %% be free before claiming it.
        ok = wait_for_unregister(roadrunner_h3_loop_test, 5000),
        {ok, _} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        First = wait_for_register(roadrunner_h3_loop_test, 1000),
        %% Both requests go to `/loop`, whose handler re-registers the
        %% name. That makes dispatch observable: while the second is
        %% parked the name still points at the first worker, and it only
        %% moves once the parked request is granted a slot. Asserting that
        %% is what stops this passing without ever exercising the queue.
        {ok, _} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        timer:sleep(200),
        ?assertEqual(First, whereis(roadrunner_h3_loop_test)),
        FirstRef = monitor(process, First),
        First ! stop,
        receive
            {'DOWN', FirstRef, process, First, _} -> ok
        after 5000 -> ct:fail(loop_worker_did_not_exit)
        end,
        Second = wait_for_new_register(roadrunner_h3_loop_test, First, 5000),
        ?assertNotEqual(First, Second),
        Second ! stop
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

stop_sending_withdraws_a_parked_request(_Config) ->
    %% A complete request parked for an in-flight slot, whose client then
    %% stops reading the answer: it leaves the queue, its side is reset,
    %% and the slot freed later goes to no one. Were it dispatched, the
    %% parked `/block` would hold the only slot and the last request could
    %% not be served.
    Name = listener_name(stop_sending_withdraws_a_parked_request),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        {ok, _} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/block")),
        Worker = wait_for_register(roadrunner_h3_block_test, 1000),
        {ok, Parked} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/block")),
        ok = roadrunner_quic_test_conn:stop_sending(Conn, Parked, ?H3_REQUEST_CANCELLED),
        ?assertEqual(?H3_REQUEST_CANCELLED, server_reset(Conn, Parked)),
        Worker ! release,
        ?assertMatch({200, _, _}, get(Conn, ~"/")),
        receive
            {quic_test_stream, Conn, Parked, Late, _} -> ct:fail({parked_answered, Late})
        after 0 -> ok
        end
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

reset_withdraws_a_parked_request(_Config) ->
    %% As `stop_sending_withdraws_a_parked_request`, for a RESET_STREAM: the
    %% parked request leaves the queue, its side is reset, and the slot
    %% freed later goes to no one, so the last request is served. Were it
    %% dispatched, the parked `/block` would hold the only slot; were it
    %% dropped here but never withdrawn from the queue, the count of parked
    %% requests would stay up until the park expired. A guard for the reset
    %% path's withdrawal of a parked stream: it passes on the earlier code
    %% too.
    Name = listener_name(reset_withdraws_a_parked_request),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    #{overload := {queue, _Keeper, Waiters, _Timeout, _MaxQueued}} =
        roadrunner_test_proto_opts:to_map(element(4, sys:get_state(whereis(Name)))),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ok = wait_for_unregister(roadrunner_h3_block_test, 5000),
        {ok, _} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/block")),
        Worker = wait_for_register(roadrunner_h3_block_test, 1000),
        {ok, Parked} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/block")),
        ok = roadrunner_quic_test_conn:reset_stream(Conn, Parked, ?H3_REQUEST_CANCELLED),
        ?assertEqual(?H3_REQUEST_CANCELLED, server_reset(Conn, Parked)),
        ok = wait_until_unparked(Waiters, 1000),
        Worker ! release,
        ?assertMatch({200, _, _}, get(Conn, ~"/")),
        receive
            {quic_test_stream, Conn, Parked, Late, _} -> ct:fail({parked_answered, Late})
        after 0 -> ok
        end
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

reset_of_an_unparked_stream_leaves_the_queue_alone(_Config) ->
    %% A request still coming in was never parked, so a RESET_STREAM or a
    %% STOP_SENDING on it sends the queue process nothing: a client that
    %% resets streams cannot keep that high-priority process busy. The
    %% queue process's mailbox is traced, and the request served after the
    %% two resets shows the connection got to both.
    Name = listener_name(reset_of_an_unparked_stream_leaves_the_queue_alone),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    #{slot_keeper := Keeper} =
        roadrunner_test_proto_opts:to_map(element(4, sys:get_state(whereis(Name)))),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        1 = erlang:trace(Keeper, true, ['receive']),
        {ok, Reset} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/"), false),
        ok = roadrunner_quic_test_conn:reset_stream(Conn, Reset, ?H3_REQUEST_CANCELLED),
        {ok, Stopped} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/"), false),
        ok = roadrunner_quic_test_conn:stop_sending(Conn, Stopped, ?H3_REQUEST_CANCELLED),
        ?assertMatch({200, _, _}, get(Conn, ~"/")),
        1 = erlang:trace(Keeper, false, ['receive']),
        Delivered = erlang:trace_delivered(Keeper),
        receive
            {trace_delivered, Keeper, Delivered} -> ok
        end,
        ?assertEqual([], traced_receives(Keeper))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

traced_receives(Pid) ->
    receive
        {trace, Pid, 'receive', Message} -> [Message | traced_receives(Pid)]
    after 0 -> []
    end.

max_concurrent_requests_queue_expires(_Config) ->
    %% Nothing frees a slot before the deadline, so a parked request falls
    %% back to exactly the refusal `refuse` mode would have produced.
    Name = listener_name(max_concurrent_requests_queue_expires),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 50}}
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        %% An earlier case uses the same route and registered name, so wait
        %% for it to be free: a stale pid here would mean the slot was
        %% never actually held and nothing ever parked.
        ok = wait_for_unregister(roadrunner_h3_loop_test, 5000),
        {ok, _} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
        ?assertEqual(error, try_get(Conn, ~"/")),
        ?assert(maps:get(throttled, roadrunner_listener:info(Name)) >= 1),
        Worker ! stop
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

max_concurrent_requests_queue_stale_grant(_Config) ->
    %% A grant for a request the loop no longer has is the one leak the
    %% design must handle: the queue took that slot on our behalf, so it
    %% has to be given back. Injected directly, because the window it
    %% happens in is a race by nature.
    Name = listener_name(max_concurrent_requests_queue_stale_grant),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 4,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        [ConnPid] = drain_members(Name),
        ConnPid ! {roadrunner_slot, 999, granted},
        ConnPid ! {roadrunner_slot, 999, timeout},
        %% The connection carries on serving as if nothing happened.
        ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
        ?assert(is_process_alive(ConnPid))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

max_concurrent_requests_queue_survives_drain(_Config) ->
    %% A parked request is in neither `streams` nor `worker_refs`, so a
    %% drain-complete check that looks only at those closes the connection
    %% under it and drops a request the peer already sent. The slot is
    %% deliberately held by a DIFFERENT connection, so the parked one has
    %% nothing else keeping it alive.
    Name = listener_name(max_concurrent_requests_queue_survives_drain),
    {ok, _} = start_h3(Name, #{
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 4, timeout => 5000}}
    }),
    Port = roadrunner_listener:port(Name),
    Holder = connect(Port),
    Parked = connect(Port),
    try
        ok = wait_for_unregister(roadrunner_h3_loop_test, 5000),
        {ok, _} = roadrunner_quic_test_h3:open_request(Holder, headers(~"GET", ~"/loop")),
        First = wait_for_register(roadrunner_h3_loop_test, 1000),
        %% Parks: the only slot is held by the other connection.
        {ok, _} = roadrunner_quic_test_h3:open_request(Parked, headers(~"GET", ~"/loop")),
        timer:sleep(200),
        ?assertEqual(First, whereis(roadrunner_h3_loop_test)),
        %% Drain, then free the slot. The parked request must still be
        %% dispatched rather than dropped with the connection.
        Self = self(),
        _ = spawn(fun() -> Self ! {drained, roadrunner_listener:drain(Name, 5000)} end),
        timer:sleep(200),
        First ! stop,
        Second = wait_for_new_register(roadrunner_h3_loop_test, First, 5000),
        ?assertNotEqual(First, Second),
        Second ! stop,
        receive
            {drained, _} -> ok
        after 10000 -> ct:fail(drain_never_returned)
        end
    after
        close(Holder),
        close(Parked)
    end.

%% Retry a GET until it succeeds: the in-flight slot is released on the
%% worker's `DOWN`, which is processed by the conn loop slightly after the
%% monitor fires here, so the first follow-up request can still race it.
retry_get(_Conn, _Path, 0) ->
    error(retry_get_exhausted);
retry_get(Conn, Path, Tries) ->
    case get(Conn, Path) of
        {error, _} ->
            timer:sleep(20),
            retry_get(Conn, Path, Tries - 1);
        timeout ->
            timer:sleep(20),
            retry_get(Conn, Path, Tries - 1);
        Response ->
            Response
    end.

%% A stream cancelled from the server side (`cancel_after/2`) while its
%% answer is unfinished is reset with H3_REQUEST_CANCELLED (RFC 9114
%% §4.1.1), and the connection goes on serving.
server_cancel_resets_an_unfinished_answer(Config) ->
    %% A second cancel for the stream, cancelled already, is left alone;
    %% the request after it proves the loop got past it.
    true = register(h3_cancel_test, self()),
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn, headers(~"GET", ~"/cancel-unfinished")
    ),
    ?assertEqual(
        {error, {stream_reset, ?H3_REQUEST_CANCELLED}},
        roadrunner_quic_test_h3:collect(Conn, StreamId)
    ),
    receive
        {cancel_unfinished, cancelled_again} -> ok
    end,
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    close(Conn).

%% A complete answer is left as it went out, and its worker is still told.
server_cancel_leaves_a_complete_answer(Config) ->
    true = register(h3_cancel_test, self()),
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/cancel-answered"))),
    receive
        {cancel_answered, Armed, told} -> ?assertMatch({ok, _}, Armed)
    end,
    close(Conn).

stream_cancel(Config) ->
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/echo"), false),
    _ = roadrunner_quic_test_h3:cancel(Conn, StreamId),
    %% The connection survives a peer stream cancel — a fresh request works.
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    close(Conn).

response_to_cancelled_stream(Config) ->
    %% The client STOP_SENDINGs a request stream while the (slow) handler
    %% is still running, so the worker's later send onto the stopped
    %% stream fails — that must be tolerated, not crash the connection.
    Conn = ll_connect(?config(port, Config)),
    Frame = roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode(headers(~"GET", ~"/slow"))
    ),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, Frame, true),
    _ = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, 0),
    timer:sleep(300),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

badheaders_answered(Config) ->
    Conn = connect(?config(port, Config)),
    %% The handler returns a malformed response: a 500, and the conn stays up
    %% for later requests.
    ?assertEqual({500, ~"Internal Server Error"}, status_body(get(Conn, ~"/badheaders"))),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    close(Conn).

fin_without_headers(Config) ->
    %% A request stream that ends with no HEADERS frame is malformed; the
    %% conn resets it but stays up. Driven over a raw QUIC stream so the
    %% bytes reach the conn loop verbatim.
    Conn = ll_connect(?config(port, Config)),
    _ = ll_send(Conn, <<>>, true),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

malformed_request(Config) ->
    %% A syntactically valid HEADERS block that's missing a required
    %% pseudo-header (`:path`) is a malformed message (RFC 9114 §4.1.2):
    %% the stream is reset with H3_MESSAGE_ERROR, the connection lives.
    Conn = ll_connect(?config(port, Config)),
    Block = roadrunner_qpack:encode([{~":method", ~"GET"}, {~":scheme", ~"https"}]),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn, StreamId, roadrunner_quic_h3_frame:encode_headers(Block), true
    ),
    timer:sleep(100),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

connect_not_implemented(Config) ->
    %% A well-formed CONNECT (RFC 9114 §4.4): roadrunner opens no tunnels,
    %% so the stream gets a 501, as on HTTP/1.1, and the connection lives.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn, [{~":method", ~"CONNECT"}, {~":authority", ~"localhost:443"}]
    ),
    ?assertMatch({501, _, _}, collect(Conn, StreamId)),
    ?assertMatch({200, _, _}, get(Conn, ~"/")),
    close(Conn).

refused_upload_is_stopped(Config) ->
    %% RFC 9114 §4.1.1: a request refused while its body is still coming has
    %% both directions ended, whatever refused it: a bad `content-length`, a
    %% header HTTP/3 forbids, a pseudo-header in its trailers, or a drain.
    Conn = connect(?config(port, Config)),
    Upload = fun(Extra) ->
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(
            Conn, headers(~"POST", ~"/echo") ++ Extra, false
        ),
        StreamId
    end,
    ok = ended_both_ways(Conn, Upload([{~"content-length", ~"four"}]), 16#10E),
    ok = ended_both_ways(Conn, Upload([{~"connection", ~"close"}]), 16#10E),
    Trailed = Upload([]),
    Trailers = roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode([{~":path", ~"/"}])),
    ok = roadrunner_quic_test_conn:send(Conn, Trailed, Trailers, false),
    ok = ended_both_ways(Conn, Trailed, 16#10E),
    %% One still arriving holds the drained connection open for the last one.
    Held = Upload([{~"expect", ~"100-continue"}]),
    [LoopPid] = drain_members(?config(listener, Config)),
    receive
        {quic_test_stream, Conn, Held, _, false} -> ok
    after 5000 -> ct:fail(no_interim_100)
    end,
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    {goaway, _} = await_goaway(Conn),
    ok = ended_both_ways(Conn, Upload([]), 16#10B),
    close(Conn).

%% The server resets its side of the stream and asks the client to stop.
ended_both_ways(Conn, StreamId, Code) ->
    ?assertEqual(Code, server_reset(Conn, StreamId)),
    receive
        {quic_test_stop_sending, Conn, StreamId, Asked} -> ?assertEqual(Code, Asked)
    after 5000 -> ct:fail({not_stopped, StreamId})
    end.

unknown_expectation_417(Config) ->
    %% RFC 9110 §10.1.1: an expectation other than `100-continue` gets a
    %% 417, as on HTTP/1.1, and the connection lives.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn,
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"},
            {~"expect", ~"200-ok"}
        ]
    ),
    ?assertMatch({417, _, _}, collect(Conn, StreamId)),
    ?assertMatch({200, _, _}, get(Conn, ~"/")),
    close(Conn).

data_before_headers(Config) ->
    %% A DATA frame before any HEADERS is an invalid frame sequence
    %% (RFC 9114 §4.1) → H3_FRAME_UNEXPECTED connection error.
    Conn = ll_connect(?config(port, Config)),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn, StreamId, roadrunner_quic_h3_frame:encode_data(~"x"), false
    ),
    ll_await_closed(Conn).

request_with_trailers(Config) ->
    %% A request with trailing HEADERS (trailers) after the body is valid
    %% (RFC 9114 §4.1); the trailers are ignored and the request is served.
    Conn = ll_connect(?config(port, Config)),
    ReqHeaders = roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode(headers(~"POST", ~"/echo"))
    ),
    Data = roadrunner_quic_h3_frame:encode_data(~"body"),
    Trailers = roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode([{~"x-checksum", ~"abc"}])
    ),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn, StreamId, [ReqHeaders, Data, Trailers], true
    ),
    ?assertEqual({200, ~"body"}, ll_collect(Conn, StreamId, <<>>)),
    ll_close(Conn).

malformed_frame(Config) ->
    %% Frame type 0x02 is reserved for HTTP/2 — a connection error of
    %% type H3_FRAME_UNEXPECTED (RFC 9114 §7.2.8): the whole connection
    %% closes.
    Conn = ll_connect(?config(port, Config)),
    _ = ll_send(Conn, <<2, 0>>, true),
    ll_await_closed(Conn).

large_post_in_one_frame(Config) ->
    %% Some clients send a body of a known length as one DATA frame, however
    %% long: only `max_content_length` limits it.
    Conn = connect(?config(port, Config), #{stream_window => 2_000_000}),
    Payload = binary:copy(~"abcdefgh", 150_000),
    {200, _Headers, Body} = post(Conn, ~"/echo", Payload),
    ?assertEqual(Payload, Body),
    close(Conn).

qpack_decompression_failed(Config) ->
    %% A HEADERS frame whose field block can't be QPACK-decoded is a
    %% connection error (RFC 9204 §2.2): the connection closes.
    Conn = ll_connect(?config(port, Config)),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn, StreamId, roadrunner_quic_h3_frame:encode_headers(<<>>), true
    ),
    ll_await_closed(Conn).

qpack_decompression_failed_before_body(Config) ->
    %% The same when the field block arrives ahead of a body still to
    %% come, where it is decoded as it arrives rather than at dispatch.
    Conn = ll_connect(?config(port, Config)),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn, StreamId, roadrunner_quic_h3_frame:encode_headers(<<>>), false
    ),
    ll_await_closed(Conn).

extra_data_after_413(_Config) ->
    %% A body over the cap is answered with 413 and the stream enters
    %% `discarding`. Residual in-flight body (further DATA frames, with
    %% and without FIN) must be ignored — neither leaking, re-triggering
    %% a 413, nor tripping the DATA-before-HEADERS check — and the
    %% connection keeps serving.
    Name = listener_name(extra_data_after_413),
    {ok, _} = start_h3(Name, #{max_content_length => 8}),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
        ReqHeaders = roadrunner_quic_h3_frame:encode_headers(
            roadrunner_qpack:encode(headers(~"POST", ~"/echo"))
        ),
        Over = roadrunner_quic_h3_frame:encode_data(binary:copy(<<"x">>, 32)),
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, [ReqHeaders, Over], false
        ),
        timer:sleep(100),
        %% residual DATA without FIN — ignored
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_data(~"more"), false
        ),
        timer:sleep(50),
        %% final residual DATA with FIN — drops the discarding marker
        ok = roadrunner_quic_test_conn:send(
            Conn, StreamId, roadrunner_quic_h3_frame:encode_data(~"end"), true
        ),
        timer:sleep(50),
        ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/"))
    after
        ll_close(Conn),
        roadrunner_listener:stop(Name)
    end.

refused_request_with_fin_is_dropped(_Config) ->
    %% A request refused (413, 431) in the chunk that also carries its FIN
    %% leaves nothing behind: no more data or reset comes for that stream, so
    %% an entry kept for it would never be freed and would hold a graceful
    %% drain open until its deadline.
    Name = listener_name(refused_request_with_fin_is_dropped),
    {ok, _} = start_h3(Name, #{
        max_content_length => 8, protocols => [{http3, #{max_header_block => 100}}]
    }),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        TooLarge = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn,
            TooLarge,
            [
                roadrunner_quic_h3_frame:encode_headers(
                    roadrunner_qpack:encode(headers(~"POST", ~"/echo"))
                ),
                roadrunner_quic_h3_frame:encode_data(binary:copy(~"x", 32))
            ],
            true
        ),
        ?assertMatch({fin, _}, ll_collect_until_end(Conn, TooLarge, <<>>)),
        BigHeaders = roadrunner_quic_test_conn:open_bidi(Conn),
        ok = roadrunner_quic_test_conn:send(
            Conn,
            BigHeaders,
            roadrunner_quic_h3_frame:encode_headers(
                roadrunner_qpack:encode(
                    headers(~"GET", ~"/") ++ [{~"x-big", binary:copy(~"v", 300)}]
                )
            ),
            true
        ),
        ?assertMatch({fin, _}, ll_collect_until_end(Conn, BigHeaders, <<>>)),
        ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 2000))
    after
        ll_close(Conn)
    end.

stop_sending_ignored(Config) ->
    %% A peer STOP_SENDING surfaces as an event the conn loop doesn't act
    %% on; it is ignored and the connection keeps serving.
    Conn = ll_connect(?config(port, Config)),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, <<>>, false),
    _ = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, 0),
    timer:sleep(100),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

peer_push_stream_closes_conn(Config) ->
    %% RFC 9114 §6.2.2 / §7.2.5: only servers open push streams, so a
    %% client-initiated one is a connection error
    %% (H3_STREAM_CREATION_ERROR) — the connection closes.
    Conn = ll_connect(?config(port, Config)),
    _ = ll_open_uni(Conn, roadrunner_quic_h3_frame:encode_stream_type(push), false),
    ll_await_closed(Conn).

peer_allows_no_uni_stream_closes_conn(Config) ->
    %% RFC 9114 §6.2: a client MUST allow the server at least three
    %% unidirectional streams. One allowing none leaves no room for the
    %% server's control stream (RFC 9000 §4.6), so the server closes the
    %% connection with H3_GENERAL_PROTOCOL_ERROR.
    {ok, Conn} = roadrunner_quic_test_conn:connect(
        {127, 0, 0, 1}, ?config(port, Config), #{max_streams_uni => 0}
    ),
    receive
        {quic_test_closed, Conn, ErrorCode} -> ?assertEqual(16#0101, ErrorCode)
    after 5000 ->
        ct:fail(connection_not_closed)
    end.

peer_control_stream_closed(Config) ->
    %% RFC 9114 §6.2.1: the control stream is critical; the peer closing
    %% it (FIN) is a connection error of type H3_CLOSED_CRITICAL_STREAM.
    Conn = ll_connect(?config(port, Config)),
    _ = ll_open_uni(Conn, control_with_settings(), true),
    ll_await_closed(Conn).

peer_control_id_errors_close_conn(Config) ->
    %% A control frame whose ID breaks the rules closes the connection with
    %% H3_ID_ERROR: any CANCEL_PUSH, in or beyond MAX_PUSH_ID, as roadrunner
    %% never promises a push (RFC 9114 §7.2.3), a MAX_PUSH_ID that goes down
    %% (§7.2.7), a GOAWAY ID that goes up (§5.2).
    lists:foreach(
        fun(Frames) ->
            Conn = ll_connect(?config(port, Config)),
            _ = ll_open_uni(Conn, [control_with_settings() | Frames], false),
            ?assertEqual(16#0108, ll_await_close_code(Conn))
        end,
        [
            [id_frame(16#0d, 2), id_frame(16#03, 1)],
            [id_frame(16#0d, 2), id_frame(16#03, 3)],
            [id_frame(16#0d, 2), id_frame(16#0d, 1)],
            [roadrunner_quic_h3_frame:encode_goaway(0), roadrunner_quic_h3_frame:encode_goaway(4)]
        ]
    ).

unknown_uni_stream_ignored(Config) ->
    %% RFC 9114 §6.2.3: an unknown unidirectional stream type is ignored
    %% (read and discarded); the connection keeps serving.
    Conn = ll_connect(?config(port, Config)),
    _ = ll_open_uni(Conn, roadrunner_quic_h3_frame:encode_stream_type(16#21), true),
    timer:sleep(50),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

peer_control_stream_reset(Config) ->
    %% RESET_STREAM on the control stream aborts a critical stream →
    %% H3_CLOSED_CRITICAL_STREAM connection error.
    Conn = ll_connect(?config(port, Config)),
    StreamId = ll_open_uni(Conn, control_with_settings(), false),
    %% Round-trip a request so the server has surely classified the
    %% control stream (processed its SETTINGS, sent before this request)
    %% before we reset it — a fixed sleep races under load, leaving the
    %% reset to hit an unclassified stream that is silently dropped.
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    _ = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, 0),
    ll_await_closed(Conn).

peer_stops_our_control_stream(Config) ->
    %% STOP_SENDING on our control stream (id 3) asks us to close a
    %% critical stream → H3_CLOSED_CRITICAL_STREAM connection error (RFC
    %% 9114 §6.2.1).
    Conn = ll_connect(?config(port, Config)),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    _ = roadrunner_quic_test_conn:stop_sending(Conn, 3, 0),
    ll_await_closed(Conn).

noncritical_uni_stream_reset(Config) ->
    %% RESET_STREAM on a non-critical uni stream just drops its state;
    %% the connection keeps serving.
    Conn = ll_connect(?config(port, Config)),
    StreamId = ll_open_uni(Conn, roadrunner_quic_h3_frame:encode_stream_type(16#21), false),
    timer:sleep(50),
    _ = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, 0),
    timer:sleep(50),
    ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
    ll_close(Conn).

drain(Config) ->
    Name = ?config(listener, Config),
    Conn = connect(?config(port, Config)),
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    %% The h3 conn loop registered in the listener's drain registry.
    ?assertMatch([_ | _], drain_members(Name)),
    %% With no request in flight, draining sends a GOAWAY and closes the
    %% idle connection cleanly, so the listener drains before the
    %% deadline (exercises the conn-loop drain branch + clean close).
    ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 2000)),
    close(Conn).

refuse_request_during_drain(Config) ->
    %% RFC 9114 §5.2: after GOAWAY, a request stream opened at or beyond
    %% the GOAWAY id is rejected with H3_REQUEST_REJECTED, while an
    %% in-flight request still completes.
    Name = ?config(listener, Config),
    Conn = ll_connect(?config(port, Config)),
    %% A request parked in its handler keeps a worker in flight across the
    %% drain. Drain only once it has started: with nothing in flight the
    %% drain closes the connection at once, and no reset ever comes.
    true = register(roadrunner_h3_block_observer, self()),
    BlockId = ll_send(Conn, request_frame(~"/block"), true),
    Worker =
        receive
            {block_worker, Pid} -> Pid
        after 5000 -> ct:fail(no_worker)
        end,
    true = unregister(roadrunner_h3_block_observer),
    %% Drive the conn loop's drain directly, the same message the
    %% listener broadcasts (its synchronous `drain/2` would block here).
    [LoopPid] = drain_members(Name),
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    {goaway, GoawayId} = await_goaway(Conn),
    ?assert(GoawayId > BlockId),
    %% A request opened after the GOAWAY is rejected.
    Rejected = ll_send(Conn, request_frame(~"/"), true),
    ?assertEqual(16#10b, ll_await_reset(Conn, Rejected)),
    %% The in-flight request still completes.
    Worker ! release,
    ?assertEqual({200, ~"ok"}, ll_collect(Conn, BlockId, <<>>)),
    ll_close(Conn).

drain_waits_for_a_response_flow_control_holds(Config) ->
    %% A buffered response goes to the QUIC connection one way, so its worker
    %% exits while flow control still holds most of the body (the client's
    %% 2000-byte stream window, never raised on its own). A drain started
    %% then must keep the connection open until the rest goes out with the
    %% FIN, and close it (H3_NO_ERROR) right after.
    {Conn, StreamId} = drain_with_held_response(Config),
    ok = roadrunner_quic_test_conn:grant_stream_credit(Conn, StreamId, 200_000),
    {fin, Bytes} = ll_collect_until_end(Conn, StreamId, <<>>),
    ?assertEqual({200, binary:copy(~"x", 100_000)}, ll_decode(Bytes)),
    ?assertEqual(16#100, ll_await_close_code(Conn)).

drain_resends_a_lost_response_before_closing(Config) ->
    %% The datagram carrying the response's FIN is lost. The drain's close
    %% waits for the client to acknowledge every byte, so the server finds
    %% the loss and resends it before closing: a CONNECTION_CLOSE right after
    %% the FIN would end retransmission (RFC 9000 §10.2) and leave the body
    %% short.
    {Conn, StreamId} = drain_with_held_response(Config),
    ok = roadrunner_quic_test_conn:drop_fin(Conn, StreamId),
    ok = roadrunner_quic_test_conn:grant_stream_credit(Conn, StreamId, 200_000),
    {fin, Bytes} = ll_collect_until_end(Conn, StreamId, <<>>),
    ?assertEqual({200, binary:copy(~"x", 100_000)}, ll_decode(Bytes)),
    ?assertEqual(16#100, ll_await_close_code(Conn)).

drain_released_by_peer_stop_sending(Config) ->
    %% The client gives up on the held response (STOP_SENDING): nothing is
    %% owed on the stream any more, so the drain closes the connection
    %% instead of waiting for bytes that will never be sent.
    {Conn, StreamId} = drain_with_held_response(Config),
    ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, 16#10c),
    ?assertEqual(16#100, ll_await_close_code(Conn)).

drain_released_by_peer_reset(Config) ->
    %% The client resets the stream of the held response (RESET_STREAM):
    %% the stream is abandoned, so the drain closes the connection.
    {Conn, StreamId} = drain_with_held_response(Config),
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, 16#10c),
    ?assertEqual(16#100, ll_await_close_code(Conn)).

drain_reaches_loop_handler(_Config) ->
    %% The conn loop passes the listener's drain on to the stream worker, so
    %% a `{loop, ...}` handler sees `{roadrunner_drain, _}` in
    %% `handle_info/3`, as it does on HTTP/1.1, and stops: its stream ends
    %% with a FIN and `drain/2` finishes before the deadline.
    Name = listener_name(drain_reaches_loop_handler),
    {ok, _} = start_h3(Name, #{routes => [{~"/loop", roadrunner_drain_handler, #{}}]}),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    StreamId = ll_send(Conn, request_frame(~"/loop"), true),
    Acc = await_stream_bytes(Conn, StreamId, ~"started", <<>>),
    ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 5000)),
    {fin, Bytes} = ll_collect_until_end(Conn, StreamId, Acc),
    ?assertEqual({200, ~"started"}, ll_decode(Bytes)),
    ll_close(Conn).

drain_reaches_loop_worker_once(Config) ->
    %% A repeated drain message is passed on only once: the handler counts
    %% each drain it sees, and its `bye(1)` shows it saw one. The rejected
    %% request proves the conn loop read both drains before the stop.
    Conn = connect(?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    [LoopPid] = drain_members(?config(listener, Config)),
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    Rejected = ll_send(Conn, request_frame(~"/"), true),
    ?assertEqual(16#10b, ll_await_reset(Conn, Rejected)),
    Worker ! stop,
    {200, _Headers, Body} = collect(Conn, StreamId),
    ?assertEqual(~"data: drain\n\ndata: bye(1)\n\n", Body),
    close(Conn).

drain_reaches_workers_started_after_it(Config) ->
    %% Requests opened before the GOAWAY are still served, and a worker
    %% started once the drain began (here, at the stream's FIN) gets the
    %% drain message as it starts. The loop sees it; the buffered answer
    %% leaves it unread and completes as usual.
    Conn = connect(?config(port, Config)),
    {ok, LoopId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop"), false),
    {ok, PlainId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/"), false),
    %% Served after both HEADERS, so the conn loop has read them.
    ?assertEqual({200, ~"ok"}, status_body(get(Conn, ~"/"))),
    [LoopPid] = drain_members(?config(listener, Config)),
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    {goaway, GoawayId} = await_goaway(Conn),
    ?assert(GoawayId > LoopId andalso GoawayId > PlainId),
    ok = roadrunner_quic_test_conn:send(Conn, PlainId, <<>>, true),
    ok = roadrunner_quic_test_conn:send(Conn, LoopId, <<>>, true),
    ?assertEqual({200, ~"ok"}, status_body(collect(Conn, PlainId))),
    Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
    Worker ! stop,
    {200, _Headers, Body} = collect(Conn, LoopId),
    ?assertEqual(~"data: drain\n\ndata: bye(1)\n\n", Body),
    close(Conn).

%% Leave a buffered response held by flow control with its worker gone, then
%% drain: returns once the drain's close is waiting on that response.
drain_with_held_response(Config) ->
    {ok, Conn} = roadrunner_quic_test_conn:connect(
        {127, 0, 0, 1}, ?config(port, Config), #{stream_window => 2000}
    ),
    true = register(roadrunner_h3_big_observer, self()),
    StreamId = ll_send(Conn, request_frame(~"/big-observed"), true),
    Worker =
        receive
            {big_worker, Pid} -> Pid
        after 5000 -> ct:fail(no_worker)
        end,
    true = unregister(roadrunner_h3_big_observer),
    WorkerRef = monitor(process, Worker),
    receive
        %% `noproc`: it was already gone when the monitor was set.
        {'DOWN', WorkerRef, process, Worker, Why} when Why =:= normal; Why =:= noproc -> ok
    after 5000 -> ct:fail(worker_did_not_exit)
    end,
    [LoopPid] = drain_members(?config(listener, Config)),
    LoopPid ! {roadrunner_drain, erlang:monotonic_time(millisecond) + 5000},
    {goaway, GoawayId} = await_goaway(Conn),
    ?assert(GoawayId > StreamId),
    %% The conn loop asks for the close right after the GOAWAY and before it
    %% reads anything else, so once it rejects a request opened after the
    %% GOAWAY, the close is waiting. Had it closed at once, the reset would
    %% never come.
    Rejected = ll_send(Conn, request_frame(~"/"), true),
    ?assertEqual(16#10b, ll_await_reset(Conn, Rejected)),
    {Conn, StreamId}.

request_refused_once_routes_are_gone(_Config) ->
    %% An HTTP/3 connection closes with its listener's QUIC sockets, so it
    %% finds the routes gone only while the listener stops. Erased here with
    %% the listener up, they are gone before the stream worker runs anything:
    %% the request is rejected retry-safe (H3_REQUEST_REJECTED, RFC 9114
    %% §4.1.1) and the connection goes away.
    Name = listener_name(request_refused_once_routes_are_gone),
    {ok, _} = start_h3(Name, #{routes => [{~"/", roadrunner_h3_test_handler}]}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({200, _}, status_body(get(Conn, ~"/"))),
        true = persistent_term:erase({roadrunner_routes, Name}),
        ?assertEqual({error, {stream_reset, 16#10b}}, get(Conn, ~"/")),
        ?assertMatch({goaway, _}, await_goaway(Conn))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

request_refused_once_rate_limit_table_is_gone(_Config) ->
    %% As above, for the table of the listener's `rate_limit` buckets, which
    %% the connection reads before it starts a worker.
    Name = listener_name(request_refused_once_rate_limit_table_is_gone),
    {ok, _} = start_h3(Name, #{rate_limit => #{rate => 1000, sweep_interval => 3_600_000}}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({200, _}, status_body(get(Conn, ~"/"))),
        #{rate_limit := #{table := Table}} = roadrunner_test_proto_opts:to_map(
            element(4, sys:get_state(whereis(Name)))
        ),
        true = ets:delete(Table),
        ?assertEqual({error, {stream_reset, 16#10b}}, get(Conn, ~"/")),
        ?assertMatch({goaway, _}, await_goaway(Conn))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

unfinished_request_refused_once_rate_limit_table_is_gone(_Config) ->
    %% The same for a request whose body is still to come, which is charged
    %% to its client's rate before the body: it is refused there and then.
    Name = listener_name(unfinished_request_refused_once_rate_limit_table_is_gone),
    {ok, _} = start_h3(Name, #{rate_limit => #{rate => 1000, sweep_interval => 3_600_000}}),
    Conn = connect(roadrunner_listener:port(Name)),
    try
        ?assertMatch({200, _}, status_body(get(Conn, ~"/"))),
        #{rate_limit := #{table := Table}} = roadrunner_test_proto_opts:to_map(
            element(4, sys:get_state(whereis(Name)))
        ),
        true = ets:delete(Table),
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", ~"/"), false),
        ?assertEqual(16#10b, ll_await_reset(Conn, StreamId)),
        ?assertMatch({goaway, _}, await_goaway(Conn))
    after
        close(Conn),
        roadrunner_listener:stop(Name)
    end.

crashed_worker_frees_its_slot(_Config) ->
    %% A worker that crashes after the head (on an unsafe trailer) gives
    %% its in-flight slot back exactly once, before its stream is reset: with
    %% a ceiling of one, the next request is served and the gauge reads zero.
    Name = listener_name(crashed_worker_frees_its_slot),
    {ok, _} = start_h3(Name, #{max_concurrent_requests => 1}),
    Conn = ll_connect(roadrunner_listener:port(Name)),
    try
        Bad = ll_send(Conn, request_frame(~"/stream-bad-trailers"), true),
        ?assertEqual(16#102, ll_await_reset(Conn, Bad)),
        ?assertEqual(0, inflight(Name)),
        ?assertEqual({200, ~"ok"}, ll_get(Conn, ~"/")),
        Again = ll_send(Conn, request_frame(~"/stream-bad-trailers"), true),
        ?assertEqual(16#102, ll_await_reset(Conn, Again)),
        ?assertEqual(0, inflight(Name))
    after
        ll_close(Conn),
        roadrunner_listener:stop(Name)
    end.

drain_refuses_new_connections(Config) ->
    %% Once draining, the listener drops a new client's Initial, so no
    %% connection starts that would miss the drain broadcast and hold the
    %% drain to its deadline. The open connection still finishes its
    %% in-flight request.
    Name = ?config(listener, Config),
    Port = ?config(port, Config),
    Conn = connect(Port),
    try
        ok = wait_for_unregister(roadrunner_h3_loop_test, 5000),
        {ok, LoopId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", ~"/loop")),
        Worker = wait_for_register(roadrunner_h3_loop_test, 1000),
        Self = self(),
        _ = spawn(fun() -> Self ! {drained, roadrunner_listener:drain(Name, 10000)} end),
        %% The GOAWAY goes out after the accept gate closed, so the new
        %% connection below is attempted while draining.
        ?assertEqual({goaway, LoopId + 4}, await_goaway(Conn)),
        ?assertMatch({error, _}, try_connect(Port)),
        Worker ! stop,
        ?assertMatch({200, _, _}, roadrunner_quic_test_h3:collect(Conn, LoopId)),
        receive
            {drained, Drained} -> ?assertEqual({ok, drained}, Drained)
        after 10000 -> ct:fail(drain_never_returned)
        end
    after
        close(Conn)
    end.

drain_closes_a_mid_handshake_connection(Config) ->
    %% A connection still handshaking when the drain arrives has no control
    %% stream for a GOAWAY, so it is closed outright and frees its slot,
    %% and the drain finishes well before its deadline. A relay forwards
    %% the client's packets to the listener but drops the replies, so the
    %% server's handshake can never complete.
    Name = ?config(listener, Config),
    Port = ?config(port, Config),
    {ok, Relay} = gen_udp:open(0, [binary, {ip, {127, 0, 0, 1}}, {active, true}]),
    {ok, RelayPort} = inet:port(Relay),
    Self = self(),
    Client = spawn(fun() -> Self ! {client, try_connect(RelayPort)} end),
    try
        receive
            {udp, Relay, _, ClientPort, Initial} when ClientPort =/= Port ->
                ok = gen_udp:send(Relay, {127, 0, 0, 1}, Port, Initial)
        after 5000 -> ct:fail(no_client_initial)
        end,
        %% The server answers once it holds a connection for the Initial.
        receive
            {udp, Relay, _, Port, _ServerReply} -> ok
        after 5000 -> ct:fail(no_server_reply)
        end,
        ?assertMatch([_], drain_members(Name)),
        ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 5000))
    after
        exit(Client, kill),
        ok = gen_udp:close(Relay)
    end.

%% --- listener helpers ---

listener_name(Case) ->
    list_to_atom("rr_h3_" ++ atom_to_list(Case)).

start_h3(Name, Extra) ->
    roadrunner_listener:start_link(
        Name,
        maps:merge(
            #{
                port => 0,
                protocols => [http3],
                tls => roadrunner_test_certs:server_opts(),
                routes => roadrunner_h3_test_handler
            },
            Extra
        )
    ).

%% A port free for both UDP and TCP, for a listener that co-serves h1 and
%% h3 on it. A port checked only for UDP can still be taken for TCP, and the
%% listener binds TCP first, so it would fail with `eaddrinuse`.
free_tcp_and_udp_port() ->
    {Occupier, Port} = udp_occupied_tcp_free_port(),
    ok = gen_udp:close(Occupier),
    Port.

%% Return an open UDP socket plus its port, having confirmed that port is
%% also free for TCP. The caller occupies UDP while leaving TCP free, so
%% a co-listening h1+h3 listener binds TCP fine and only its QUIC bind
%% fails. Retries until it finds a port free for both protocols.
udp_occupied_tcp_free_port() ->
    {ok, Occupier} = gen_udp:open(0, []),
    {ok, Port} = inet:port(Occupier),
    case gen_tcp:listen(Port, []) of
        {ok, Probe} ->
            ok = gen_tcp:close(Probe),
            {Occupier, Port};
        {error, _} ->
            ok = gen_udp:close(Occupier),
            udp_occupied_tcp_free_port()
    end.

%% --- h3 client helpers ---

connect(Port) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    Conn.

connect(Port, Opts) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, Opts),
    Conn.

try_connect(Port) ->
    roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port).

close(Conn) ->
    _ = roadrunner_quic_test_h3:close(Conn),
    ok.

%% The error code of the server's RESET_STREAM on `StreamId`.
server_reset(Conn, StreamId) ->
    receive
        {quic_test_stream_reset, Conn, StreamId, Code} -> Code
    after 5000 ->
        ct:fail(no_server_reset)
    end.

get(Conn, Path) ->
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", Path)),
    collect(Conn, StreamId).

post(Conn, Path, Body) ->
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"POST", Path), false),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, Body, true),
    collect(Conn, StreamId).

%% A request expected to fail (reset / no response) — returns `error`.
try_get(Conn, Path) ->
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, headers(~"GET", Path)),
    case collect(Conn, StreamId) of
        {error, _} -> error;
        timeout -> error;
        _Response -> ok
    end.

headers(Method, Path) ->
    [
        {~":method", Method},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ].

status_body({Status, _Headers, Body}) -> {Status, Body};
status_body(Other) -> Other.

%% The client's local port as text, as the `/peer` route answers it.
client_port(Conn) ->
    {ok, {_Ip, Port}} = roadrunner_quic_test_conn:sockname(Conn),
    integer_to_binary(Port).

collect(Conn, StreamId) ->
    roadrunner_quic_test_h3:collect(Conn, StreamId).

%% --- low-level QUIC client (raw h3 framing under our control) ---
%%
%% Drives the server over a raw QUIC connection (`roadrunner_quic_test_conn`)
%% so a testcase can put exact bytes on a request stream — malformed frames, a
%% FIN with no HEADERS, trailing DATA — that a conformant h3 client would never
%% emit. We own the HEADERS/QPACK framing here.

ll_connect(Port) ->
    {ok, Conn} = roadrunner_quic_test_conn:connect({127, 0, 0, 1}, Port),
    Conn.

ll_close(Conn) ->
    _ = roadrunner_quic_test_conn:close(Conn),
    ok.

ll_await_closed(Conn) ->
    receive
        {quic_test_closed, Conn, _} -> ok
    after 5000 ->
        ct:fail(connection_not_closed)
    end.

%% Wait for the server to close the connection, returning its error code.
ll_await_close_code(Conn) ->
    receive
        {quic_test_closed, Conn, ErrorCode} -> ErrorCode
    after 5000 ->
        ct:fail(connection_not_closed)
    end.

%% A GET request's HEADERS frame for `Path`.
request_frame(Path) ->
    roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(headers(~"GET", Path))).

%% The listener's in-flight request gauge, read straight out of its state
%% (`#state{proto_opts = #{inflight_counter := Counter}}`).
inflight(Name) ->
    #{inflight_counter := Counter} = roadrunner_test_proto_opts:to_map(
        element(4, sys:get_state(whereis(Name)))
    ),
    counters:get(Counter, 1).

%% Wait for the server to reset `StreamId`, returning the error code.
ll_await_reset(Conn, StreamId) ->
    receive
        {quic_test_stream_reset, Conn, StreamId, ErrorCode} -> ErrorCode
    after 5000 ->
        ct:fail(no_stream_reset)
    end.

%% Read every byte the server writes on `StreamId` until it finishes the
%% stream (`{fin, Bytes}`) or resets it (`{reset, ErrorCode, Bytes}`), so a
%% test can inspect exactly what reached the wire.
ll_collect_until_end(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Bin, true} ->
            {fin, <<Acc/binary, Bin/binary>>};
        {quic_test_stream, Conn, StreamId, Bin, false} ->
            ll_collect_until_end(Conn, StreamId, <<Acc/binary, Bin/binary>>);
        {quic_test_stream_reset, Conn, StreamId, ErrorCode} ->
            {reset, ErrorCode, Acc}
    after 5000 ->
        ct:fail(no_stream_end)
    end.

%% Spin until a `{loop, _}` handler registers `Name` (it does so from
%% `handle/1`), so the test can address the worker from outside.
wait_for_new_register(_Name, _Old, RemainingMs) when RemainingMs =< 0 ->
    ct:fail(parked_request_never_dispatched);
wait_for_new_register(Name, Old, RemainingMs) ->
    case whereis(Name) of
        undefined ->
            timer:sleep(10),
            wait_for_new_register(Name, Old, RemainingMs - 10);
        Old ->
            timer:sleep(10),
            wait_for_new_register(Name, Old, RemainingMs - 10);
        New ->
            New
    end.

%% Wait for the queue to have every park withdrawn or answered.
wait_until_unparked(_Waiters, RemainingMs) when RemainingMs =< 0 ->
    ct:fail(still_parked);
wait_until_unparked(Waiters, RemainingMs) ->
    case roadrunner_overload_queue:waiting(Waiters) of
        false ->
            ok;
        true ->
            timer:sleep(10),
            wait_until_unparked(Waiters, RemainingMs - 10)
    end.

wait_for_unregister(_Name, RemainingMs) when RemainingMs =< 0 ->
    ct:fail(worker_still_registered);
wait_for_unregister(Name, RemainingMs) ->
    case whereis(Name) of
        undefined ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_unregister(Name, RemainingMs - 10)
    end.

wait_for_register(_Name, RemainingMs) when RemainingMs =< 0 ->
    ct:fail(worker_not_registered);
wait_for_register(Name, RemainingMs) ->
    case whereis(Name) of
        undefined ->
            timer:sleep(10),
            wait_for_register(Name, RemainingMs - 10);
        Pid ->
            Pid
    end.

ll_send(Conn, Bytes, Fin) ->
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, Bytes, Fin),
    StreamId.

%% Open a client-initiated unidirectional stream and write `Bytes` (the
%% stream-type prefix + any frames) onto it.
ll_open_uni(Conn, Bytes, Fin) ->
    StreamId = roadrunner_quic_test_conn:open_uni(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, Bytes, Fin),
    StreamId.

%% A valid control stream payload: the control stream-type prefix
%% followed by a SETTINGS frame.
control_with_settings() ->
    iolist_to_binary([
        roadrunner_quic_h3_frame:encode_stream_type(control),
        roadrunner_quic_h3_frame:encode_settings(#{qpack_max_table_capacity => 0})
    ]).

%% A frame whose payload is one varint ID, for the client-only frames the
%% native h3 codec has no encoder for (MAX_PUSH_ID 0x0d, CANCEL_PUSH 0x03).
id_frame(Type, Id) ->
    Payload = roadrunner_quic_varint:encode(Id),
    [
        roadrunner_quic_varint:encode(Type),
        roadrunner_quic_varint:encode(iolist_size(Payload)),
        Payload
    ].

ll_get(Conn, Path) ->
    Frame = roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(headers(~"GET", Path))),
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, Frame, true),
    ll_collect(Conn, StreamId, <<>>).

ll_collect(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Data, true} ->
            ll_decode(<<Acc/binary, Data/binary>>);
        {quic_test_stream, Conn, StreamId, Data, false} ->
            ll_collect(Conn, StreamId, <<Acc/binary, Data/binary>>)
    after 5000 ->
        ct:fail(ll_no_response)
    end.

ll_decode(Bytes) ->
    {ok, {headers, Block}, Rest} = roadrunner_quic_test_h3:decode_frame(Bytes),
    {ok, RespHeaders} = roadrunner_qpack:decode(Block),
    Status = binary_to_integer(proplists:get_value(~":status", RespHeaders)),
    Body =
        case roadrunner_quic_test_h3:decode_frame(Rest) of
            {ok, {data, Data}, _} -> Data;
            _ -> <<>>
        end,
    {Status, Body}.

%% Read the server's control stream until its GOAWAY frame, skipping the
%% SETTINGS that precede it. Frames may arrive split across messages.
await_goaway(Conn) ->
    await_goaway(Conn, <<>>).

await_goaway(Conn, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Data, _Fin} when StreamId rem 4 =:= 3 ->
            Buf = <<Acc/binary, Data/binary>>,
            {ok, control, Frames} = roadrunner_quic_h3_frame:decode_stream_type(Buf),
            case find_goaway(Frames) of
                {ok, Id} -> {goaway, Id};
                more -> await_goaway(Conn, Buf)
            end
    after 5000 -> ct:fail(no_goaway)
    end.

find_goaway(Frames) ->
    case roadrunner_quic_test_h3:decode_frame(Frames) of
        {ok, {goaway, Id}, _Rest} -> {ok, Id};
        {ok, _Frame, Rest} -> find_goaway(Rest);
        {more, _Need} -> more
    end.

%% Pids registered in the listener's drain registry, read straight out of
%% the listener state (`#state{proto_opts = #{drain_table := Table}}`).
drain_members(Name) ->
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(whereis(Name)))),
    [Pid || {Pid, _Cell} <- ets:tab2list(maps:get(drain_table, ProtoOpts))].
