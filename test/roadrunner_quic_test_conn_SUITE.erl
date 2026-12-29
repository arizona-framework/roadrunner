-module(roadrunner_quic_test_conn_SUITE).
-moduledoc false.

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    native_client_completes_handshake/1,
    native_client_completes_chacha20_handshake/1,
    native_client_completes_aes_256_gcm_handshake/1,
    native_client_completes_p256_handshake/1,
    lost_initial_is_resent/1,
    duplicate_initial_is_one_connection/1,
    shortened_packet_numbers_are_restored/1,
    packets_on_their_way_are_limited/1
]).

%% A unidirectional stream of the server's that HTTP/3 does not use here.
-define(SERVER_STREAM, 403).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        native_client_completes_handshake,
        native_client_completes_chacha20_handshake,
        native_client_completes_aes_256_gcm_handshake,
        native_client_completes_p256_handshake,
        lost_initial_is_resent,
        duplicate_initial_is_one_connection,
        shortened_packet_numbers_are_restored,
        packets_on_their_way_are_limited
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

%% =============================================================================
%% The native QUIC client completes a real handshake against the native
%% connection shell over loopback, with no dep involved on either side.
%% =============================================================================

native_client_completes_handshake(_Config) ->
    assert_native_handshake(#{}).

%% The same over TLS_CHACHA20_POLY1305_SHA256, the only suite the client
%% offers: the Handshake and 1-RTT packets go out and come back under
%% ChaCha20-Poly1305 with ChaCha20 header protection (RFC 9001 §5.3, §5.4.4).
native_client_completes_chacha20_handshake(_Config) ->
    assert_native_handshake(#{cipher_suites => [16#1303]}).

%% The same over TLS_AES_256_GCM_SHA384: both ends run the key schedule over
%% SHA-384 (RFC 8446 §7.1), and the Handshake and 1-RTT packets use
%% AES-256-GCM with AES-256 header protection (RFC 9001 §5.3, §5.4.3).
native_client_completes_aes_256_gcm_handshake(_Config) ->
    assert_native_handshake(#{cipher_suites => [16#1302]}).

%% The same with secp256r1 as the only group the client offers: the server
%% answers with its own P-256 share (RFC 8446 §4.2.8.2).
native_client_completes_p256_handshake(_Config) ->
    assert_native_handshake(#{group => secp256r1}).

%% The client resends its Initial until the server answers (RFC 9002 §6.2.4),
%% so a first Initial lost on the way does not fail the connect.
lost_initial_is_resent(_Config) ->
    assert_one_connection(#{initial_sends => 0}).

%% A resent Initial that crosses the server's first reply reaches the server
%% as a duplicate: the listener routes it to the connection the first one
%% started, which still serves the request, and no second connection starts.
duplicate_initial_is_one_connection(_Config) ->
    assert_one_connection(#{initial_sends => 2}).

%% Roadrunner sends whole packet numbers, others only what the client needs (RFC
%% 9000 §17.1): one byte, while few packets are unacknowledged. Here the test
%% sends as such a server, past 255, where one byte is not the whole number any
%% more. `acks => false`, as the real server never sent these packets.
shortened_packet_numbers_are_restored(_Config) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_hello_handler
    }),
    try
        {ok, Conn} = roadrunner_quic_test_conn:connect(
            {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), #{acks => false}
        ),
        {ok, {_Ip, Port}} = roadrunner_quic_test_conn:sockname(Conn),
        {Keys, ClientSCID} = roadrunner_quic_test_conn:server_keys(Conn),
        {ok, Socket} = gen_udp:open(0, [binary]),
        First = 100,
        lists:foreach(
            fun(PN) ->
                Frame = {stream, ?SERVER_STREAM, PN - First, ~"x", false},
                Datagram = roadrunner_quic_test_client:seal_shortened(
                    PN, Keys, [Frame], ClientSCID
                ),
                ok = gen_udp:send(Socket, {127, 0, 0, 1}, Port, Datagram),
                receive
                    {quic_test_stream, Conn, ?SERVER_STREAM, ~"x", false} -> ok
                after 2000 -> error({packet_not_read, PN})
                end
            end,
            lists:seq(First, 600)
        ),
        ok = gen_udp:close(Socket),
        ok = roadrunner_quic_test_conn:close(Conn)
    after
        ok = roadrunner_listener:stop(?MODULE)
    end.

%% The client sends each packet once, so one that the server's full socket drops would
%% be missing for good. While the server's process is held up, no more than 64 packets
%% are on their way, though its credit lets a hundred go. The rest follows later.
packets_on_their_way_are_limited(_Config) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_h3_test_handler
    }),
    try
        {ok, Conn} = roadrunner_quic_test_h3:connect(
            {127, 0, 0, 1}, roadrunner_listener:port(?MODULE)
        ),
        Request = [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/echo"}
        ],
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, Request, false),
        Server = server_process(Conn),
        ok = sys:suspend(Server),
        _ = erlang:trace_pattern({roadrunner_quic_socket, send, 4}, true, [global]),
        1 = erlang:trace(Conn, true, [call]),
        Body = binary:copy(~"x", 100_000),
        Data = iolist_to_binary(roadrunner_quic_h3_frame:encode_data(Body)),
        Ref = make_ref(),
        _ = Conn ! {send, self(), Ref, StreamId, Data, true},
        %% Answered once the send before it has gone as far as it may.
        {ok, _} = roadrunner_quic_test_conn:sockname(Conn),
        Sent = full_packets_sent(Conn),
        ?assert(Sent > 0),
        ?assert(Sent =< 64),
        ?assertMatch(#{sends_waiting := 1, missing := []}, roadrunner_quic_test_conn:status(Conn)),
        ok = sys:resume(Server),
        receive
            {Ref, Result} -> ?assertEqual(ok, Result)
        after 5000 -> ct:fail(the_rest_never_went_out)
        end,
        ?assertMatch({200, _, Body}, roadrunner_quic_test_h3:collect(Conn, StreamId)),
        ok = roadrunner_quic_test_h3:close(Conn)
    after
        _ = erlang:trace_pattern({roadrunner_quic_socket, send, 4}, false, [global]),
        ok = roadrunner_listener:stop(?MODULE)
    end.

%% The server's process of the connection.
server_process(Conn) ->
    {ok, {_Ip, Port}} = roadrunner_quic_test_conn:sockname(Conn),
    Label = {roadrunner_quic_connection, {{127, 0, 0, 1}, Port}},
    [Pid] = [P || P <- processes(), proc_lib:get_label(P) =:= Label],
    Pid.

%% How many packets full of stream data `Conn` has sent since it is traced. An
%% acknowledgment is a small one.
full_packets_sent(Conn) ->
    1 = erlang:trace(Conn, false, [call]),
    Delivered = erlang:trace_delivered(Conn),
    receive
        {trace_delivered, Conn, Delivered} -> ok
    end,
    count_full_packets(Conn, 0).

count_full_packets(Conn, Count) ->
    receive
        {trace, Conn, call, {roadrunner_quic_socket, send, [_Socket, _Ip, _Port, Datagram]}} ->
            case iolist_size(Datagram) > 500 of
                true -> count_full_packets(Conn, Count + 1);
                false -> count_full_packets(Conn, Count)
            end
    after 0 ->
        Count
    end.

assert_one_connection(Opts) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_hello_handler
    }),
    try
        {ok, Conn} = roadrunner_quic_test_h3:connect(
            {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), Opts
        ),
        Request = [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"}
        ],
        ?assertMatch({200, _, _}, roadrunner_quic_test_h3:request(Conn, Request, <<>>)),
        ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(?MODULE)),
        ok = roadrunner_quic_test_h3:close(Conn)
    after
        ok = roadrunner_listener:stop(?MODULE)
    end.

assert_native_handshake(Opts) ->
    %% A minimal in-test listener: the pump owns one UDP socket, reads it, and
    %% routes each datagram to a per-peer native shell that replies on the same
    %% socket (the same harness the dep-client interop suite uses).
    Test = self(),
    Pump = spawn_link(fun() ->
        {ok, Socket} = roadrunner_quic_socket:open(0),
        {ok, {_Ip, Port}} = roadrunner_quic_socket:sockname(Socket),
        Test ! {pump_port, self(), Port},
        pump_loop(Socket, #{})
    end),
    Port =
        receive
            {pump_port, Pump, P} -> P
        after 2000 ->
            exit(pump_no_port)
        end,

    Result =
        case roadrunner_quic_test_conn:connect({127, 0, 0, 1}, Port, Opts) of
            {ok, Conn} ->
                ok = roadrunner_quic_test_conn:close(Conn),
                ok;
            {error, Reason} ->
                {error, Reason}
        end,

    unlink(Pump),
    exit(Pump, shutdown),
    ?assertEqual(ok, Result).

%% =============================================================================
%% Listener pump + per-connection shell wiring (mirrors the interop suite)
%% =============================================================================

pump_loop(Socket, Conns) ->
    case roadrunner_quic_socket:recv(Socket, 500) of
        {ok, Peer, Datagram} ->
            Shell =
                case Conns of
                    #{Peer := Existing} -> Existing;
                    #{} -> start_shell(Socket, Peer, Datagram)
                end,
            Shell ! {quic_datagram, Peer, Datagram},
            pump_loop(Socket, Conns#{Peer => Shell});
        {error, timeout} ->
            pump_loop(Socket, Conns)
    end.

start_shell(Socket, Peer, FirstDatagram) ->
    {ok, ClientDCID} = roadrunner_quic_packet:dcid(FirstDatagram, 8),
    {ok, _Version, _DCID, ClientSCID} = roadrunner_quic_packet:long_header_info(FirstDatagram),
    ServerSCID = crypto:strong_rand_bytes(8),
    {CertChain, PrivKey} = cert_key(),
    Settings = roadrunner_quic_conn_state:settings(
        CertChain,
        roadrunner_quic_test_client:signer(PrivKey),
        ~"h3",
        roadrunner_quic_transport_params:new([
            {initial_max_data, 1048576},
            {initial_max_stream_data_bidi_local, 262144},
            {initial_max_stream_data_bidi_remote, 262144},
            {initial_max_stream_data_uni, 262144},
            {initial_max_streams_bidi, 100},
            {initial_max_streams_uni, 100},
            {max_idle_timeout, 30000}
        ]),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        on_receipt,
        infinity,
        infinity
    ),
    %% The pump routes by peer address, so the ids the connection issues are
    %% registered in a table nothing reads.
    {ok, Shell} = roadrunner_quic_connection:start(
        Socket,
        roadrunner_quic_cid_registry:new(),
        Settings,
        Peer,
        ClientDCID,
        ServerSCID,
        ClientSCID,
        false,
        roadrunner_quic_backlog:new(),
        #{}
    ),
    true = link(Shell),
    Shell.

cert_key() ->
    Opts = roadrunner_test_certs:server_opts(),
    {cert, CertDer} = lists:keyfind(cert, 1, Opts),
    {key, {KeyType, KeyDer}} = lists:keyfind(key, 1, Opts),
    {[CertDer], public_key:der_decode(KeyType, KeyDer)}.
