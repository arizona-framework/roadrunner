-module(roadrunner_quic_conn_state_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").
-include("../include/roadrunner_quic.hrl").

-define(M, roadrunner_quic_conn_state).
-define(TC, roadrunner_quic_test_client).

%% TLS handshake message types asserted on (RFC 8446 §4).
-define(CLIENT_HELLO, 1).
-define(ENCRYPTED_EXTENSIONS, 8).
-define(CERTIFICATE, 11).
-define(CERTIFICATE_VERIFY, 15).
-define(FINISHED, 20).

%% A fixed client DCID (the server's routing id), an 8-byte server SCID to
%% match the server's fixed ?SCID_LEN, the client's source id (which the
%% server's replies are addressed to, RFC 9000 §7.2: distinct from both the
%% other two so a reply DCID can be attributed to exactly one of them), the
%% peer address, and a clock.
-define(DCID, <<1, 2, 3, 4, 5, 6, 7, 8>>).
-define(SCID, <<8, 7, 6, 5, 4, 3, 2, 1>>).
-define(CLIENT_SCID, <<11, 12, 13, 14, 15, 16, 17, 18>>).
-define(PEER, {{127, 0, 0, 1}, 12345}).
%% Addresses a client moves to: the same IP on another port (a NAT
%% rebinding's usual change), and another IP.
-define(PEER2, {{127, 0, 0, 1}, 23456}).
-define(PEER3, {{10, 0, 0, 2}, 34567}).
%% A spare connection id the client gives the server.
-define(CLIENT_SPARE, <<21:64>>).
%% A path validation started at ?NOW challenges again each interval (the
%% probe timeout from the initial RTT, 1022 ms) and gives up after three.
-define(RECHALLENGE_AT, ?NOW + 1100).
-define(ABANDON_AT, ?NOW + 10000).
-define(NOW, 1000).
%% The stateless reset key the issued connection ids' tokens derive from.
-define(RESET_KEY, <<7:256>>).
%% The key the address validation tokens the server sends are sealed under.
-define(TOKEN_KEY, <<9:256>>).
%% Must match roadrunner_quic_conn_state's ?IDLE_TIMEOUT default.
-define(IDLE_TIMEOUT, 30000).
%% Advertised receive windows (RFC 9000 §4.1), deliberately small and distinct
%% from roadrunner_quic_flow's 786432-byte default so a test can prove a window
%% is seeded from the advertised value rather than that default.
-define(CONN_RECV_WINDOW, 2000).
-define(STREAM_RECV_WINDOW, 1000).
%% Advertised stream-count limits (RFC 9000 §4.6), small and distinct so a
%% bidi/uni mix-up is caught. Existing tests open client-bidi ordinals 0..2
%% (stream ids 0, 4, 8), so the bidi limit must leave those within range.
-define(MAX_STREAMS_BIDI, 3).
-define(MAX_STREAMS_UNI, 2).
%% Key exchange groups (RFC 8446 §4.2.7).
-define(GROUP_SECP256R1, 16#0017).
-define(GROUP_X25519, 16#001D).

%% =============================================================================
%% Construction
%% =============================================================================

new_starts_handshaking_test() ->
    {State, _Ctx} = new_conn([~"leaf-cert-der"]),
    ?assertEqual(handshaking, ?M:phase(State)).

peername_answers_in_handshaking_test() ->
    {State, _Ctx} = new_conn([~"leaf-cert-der"]),
    ?assertEqual({ok, ?PEER}, ?M:peername(State)).

%% RFC 9000 §7.2/§17.2: a server addresses its replies with the client's source
%% connection id, not the client's destination id (which only derives the
%% Initial keys). A strict client matches inbound packets on its own source id,
%% so a reply carrying anything else is dropped. The reply's wire DCID must be
%% the configured peer_scid, distinct from both the routing dcid and the server
%% scid.
reply_addressed_to_client_source_cid_test() ->
    #{effects1 := Effects1} = connect(),
    [InitialReply | _] = sends(Effects1),
    {ok, _Version, ReplyDCID, _SCID} = roadrunner_quic_packet:long_header_info(InitialReply),
    ?assertEqual(?CLIENT_SCID, ReplyDCID),
    ?assertNotEqual(?DCID, ReplyDCID).

%% =============================================================================
%% Full handshake: the in-test client completes a real handshake against the
%% decision core, end to end through the packet/crypto leaves.
%% =============================================================================

handshake_reaches_connected_test() ->
    #{state1 := State1, state2 := State2} = connect(),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assertEqual(connected, ?M:phase(State2)).

%% A client offering only TLS_CHACHA20_POLY1305_SHA256 completes the handshake
%% on ChaCha20-Poly1305 packet protection with ChaCha20 header protection (RFC
%% 9001 §5.3, §5.4.4): the driver reads the server's Handshake flight with
%% ChaCha20 keys, the server opens the ChaCha20-sealed client Finished, and its
%% HANDSHAKE_DONE opens under the ChaCha20 1-RTT keys. The Initial packets stay
%% AES-128-GCM (§5.2).
chacha20_handshake_reaches_connected_test() ->
    #{state2 := State2, effects2 := Effects2, server_ap_secret := ServerApSecret, aead := Aead} =
        connect(#{}, #{cipher_suites => [16#1303]}),
    ?assertEqual(chacha20_poly1305, Aead),
    ?assertEqual(connected, ?M:phase(State2)),
    Frames = ?TC:frames(
        sends(Effects2),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(chacha20_poly1305, ServerApSecret)},
        byte_size(?DCID)
    ),
    ?assert(lists:member(handshake_done, Frames)).

%% A client offering only TLS_AES_256_GCM_SHA384 completes the handshake on
%% AES-256-GCM packet protection with AES-256 header protection (RFC 9001
%% §5.3, §5.4.3), over a SHA-384 key schedule: the driver derives 48-byte
%% secrets, reads the server's Handshake flight with AES-256 keys, and the
%% server's HANDSHAKE_DONE opens under the AES-256 1-RTT keys. The Initial
%% packets stay AES-128-GCM (§5.2).
aes_256_gcm_handshake_reaches_connected_test() ->
    #{state2 := State2, effects2 := Effects2, server_ap_secret := ServerApSecret, aead := Aead} =
        connect(#{}, #{cipher_suites => [16#1302]}),
    ?assertEqual(aes_256_gcm, Aead),
    ?assertEqual(48, byte_size(ServerApSecret)),
    ?assertEqual(connected, ?M:phase(State2)),
    Frames = ?TC:frames(
        sends(Effects2),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(aes_256_gcm, ServerApSecret)},
        byte_size(?DCID)
    ),
    ?assert(lists:member(handshake_done, Frames)).

%% The server answers in the group of the client's share (x25519) with its
%% own ephemeral share, generated per connection.
server_hello_carries_server_key_share_test() ->
    #{sh_framed := ServerHello, ctx := #{client_pub := ClientPub}} = connect(),
    [{2, Body}] = ?TC:deframe_all(ServerHello),
    #{group := Group, key_share := ServerShare} = ?TC:parse_server_hello(Body),
    ?assertEqual(?GROUP_X25519, Group),
    ?assertMatch(<<_:32/binary>>, ServerShare),
    ?assertNotEqual(ClientPub, ServerShare),
    #{sh_framed := OtherServerHello} = connect(),
    ?assertNotEqual(ServerShare, ?TC:server_hello_key_share(OtherServerHello)).

%% A client offering only secp256r1 completes the handshake over P-256 ECDHE:
%% the server's share is an uncompressed P-256 point (RFC 8446 §4.2.8.2).
p256_handshake_reaches_connected_test() ->
    {P256Pub, P256Priv} = crypto:generate_key(ecdh, secp256r1),
    #{state2 := State2, sh_framed := ServerHello} =
        connect(#{}, #{key_shares => [{?GROUP_SECP256R1, P256Pub}], client_priv => P256Priv}),
    ?assertEqual(connected, ?M:phase(State2)),
    [{2, Body}] = ?TC:deframe_all(ServerHello),
    ?assertMatch(
        #{group := ?GROUP_SECP256R1, key_share := <<4, _:64/binary>>},
        ?TC:parse_server_hello(Body)
    ).

%% RFC 9002 §3: the round trip is the path's. The client acknowledges the
%% ServerHello 40 ms after it went out, and the probe timeouts of the rest of
%% the flight and of the first 1-RTT packets are made of that: 40 + 4 * 20,
%% and the 25 ms a client may hold back a 1-RTT ACK. Until then it is the
%% second for an unknown path.
round_trip_of_the_handshake_holds_for_every_space_test() ->
    {State0, #{client_priv := ClientPriv} = Ctx} = new_conn([~"leaf-cert-der"], #{}),
    {Hello, HelloFramed} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    ?assertEqual([?NOW + 333 + 4 * 166], probe_timeouts(Effects1)),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW + 40, ?PEER, initial_frames(1, [{ack, 0, 0, 0, [], undefined}]), State1
    ),
    ?assertEqual([?NOW + 40 + 4 * 20], probe_timeouts(Effects2)),
    #{state2 := State3, effects2 := Effects3} =
        finish_handshake(State2, Effects1, HelloFramed, ClientPriv),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([?NOW + 40 + 4 * 20 + 25], probe_timeouts(Effects3)).

%% So does the one a HelloRetryRequest took, for the space that opens with the
%% second ClientHello too.
round_trip_of_a_hello_retry_request_is_kept_test() ->
    {State0, #{client_priv := ClientPriv} = Ctx} = new_conn([~"leaf-cert-der"]),
    {Hello1, Hello2} = hellos_around_a_retry(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, initial_datagram(0, 0, Hello1), State0),
    Answer = [{ack, 0, 0, 0, [], undefined}, {crypto, byte_size(Hello1), Hello2}],
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW + 40, ?PEER, initial_frames(1, Answer), State1
    ),
    ?assertEqual([?NOW + 40 + 40 + 4 * 20], probe_timeouts(Effects2)),
    Retry = ?TC:crypto_bytes(
        sends(Effects1),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    #{effects2 := Effects3} = finish_handshake(
        State2, Effects2, transcript_with_a_retry(Hello1, Retry, Hello2), ClientPriv
    ),
    ?assertEqual([?NOW + 40 + 4 * 20 + 25], probe_timeouts(Effects3)).

probe_timeouts(Effects) ->
    [At || {arm_timer, pto, At} <- Effects].

%% The ClientHello of a client that lists x25519 but sends no key share, and
%% the one that follows the HelloRetryRequest.
hellos_around_a_retry(#{scheme := Scheme, client_pub := ClientPub}) ->
    Hello = #{scheme => Scheme, groups => [?GROUP_X25519], client_scid => ?CLIENT_SCID},
    {
        ?TC:client_hello_framed(Hello#{key_shares => []}),
        ?TC:client_hello_framed(Hello#{key_shares => [{?GROUP_X25519, ClientPub}]})
    }.

%% RFC 8446 §4.4.1: the first of them is its hash there.
transcript_with_a_retry(Hello1, Retry, Hello2) ->
    Digest = crypto:hash(sha256, Hello1),
    [<<254, (byte_size(Digest)):24, Digest/binary>>, Retry, Hello2].

%% A client that lists x25519 but sends no key share gets a HelloRetryRequest
%% as the only Initial CRYPTO data (RFC 8446 §4.1.4, RFC 9001 §4.7), and the
%% connection keeps handshaking. Its second ClientHello follows in the Initial
%% CRYPTO stream at the next offset; the ServerHello then follows the
%% HelloRetryRequest in the server's Initial CRYPTO stream, and the handshake
%% completes over the message_hash transcript (RFC 8446 §4.4.1).
hello_retry_request_reaches_connected_test() ->
    assert_hello_retry_request_reaches_connected(16#1301, sha256).

%% The same over TLS_AES_256_GCM_SHA384: the message_hash replacing the first
%% ClientHello is its SHA-384 hash (RFC 8446 §4.4.1), which the rest of the
%% SHA-384 key schedule builds on.
aes_256_gcm_hello_retry_request_reaches_connected_test() ->
    assert_hello_retry_request_reaches_connected(16#1302, sha384).

assert_hello_retry_request_reaches_connected(Suite, Hash) ->
    {State0, #{scheme := Scheme, client_pub := ClientPub, client_priv := ClientPriv}} =
        new_conn([~"leaf-cert-der"]),
    ClientHello1 = ?TC:client_hello_framed(#{
        scheme => Scheme,
        key_shares => [],
        groups => [?GROUP_X25519],
        client_scid => ?CLIENT_SCID,
        cipher_suites => [Suite]
    }),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER, initial_datagram(0, 0, ClientHello1), State0
    ),
    ?assertEqual(handshaking, ?M:phase(State1)),
    InitialKeys = #{initial => roadrunner_quic_keys:initial_server(?DCID)},
    [{crypto, 0, HelloRetryRequest}] =
        [
            F
         || {crypto, _, _} = F <- ?TC:frames(
                sends(Effects1), initial, InitialKeys, byte_size(?DCID)
            )
        ],
    [{2, HelloRetryBody}] = ?TC:deframe_all(HelloRetryRequest),
    ?assertMatch(#{group := ?GROUP_X25519}, ?TC:parse_server_hello(HelloRetryBody)),
    ?assertNot(maps:is_key(key_share, ?TC:parse_server_hello(HelloRetryBody))),

    ClientHello2 = ?TC:client_hello_framed(#{
        scheme => Scheme,
        key_shares => [{?GROUP_X25519, ClientPub}],
        client_scid => ?CLIENT_SCID,
        cipher_suites => [Suite]
    }),
    Datagram2 = initial_datagram(1, byte_size(ClientHello1), ClientHello2),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Datagram2, State1),
    [{crypto, ServerHelloOffset, _}] =
        [
            F
         || {crypto, _, _} = F <- ?TC:frames(
                sends(Effects2), initial, InitialKeys, byte_size(?DCID)
            )
        ],
    ?assertEqual(byte_size(HelloRetryRequest), ServerHelloOffset),

    Digest = crypto:hash(Hash, ClientHello1),
    MessageHash = <<254, (byte_size(Digest)):24, Digest/binary>>,
    #{state2 := State3} = finish_handshake(
        State2, Effects2, [MessageHash, HelloRetryRequest, ClientHello2], ClientPriv
    ),
    ?assertEqual(connected, ?M:phase(State3)).

%% RFC 8446 §4.1.2: a ClientHello after the server flight (here a second one
%% at the next Initial CRYPTO offset, before the client Finished) closes with
%% the TLS unexpected_message alert, 0x010a.
client_hello_after_flight_closes_test() ->
    #{state1 := State1, ch_framed := ClientHello} = connect(),
    Datagram = initial_datagram(1, byte_size(ClientHello), ClientHello),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, unexpected_message}}}], emits(Effects)),
    ?assertMatch([{connection_close, transport, 16#010a, 0, <<>>}], initial_close_frames(Effects)).

server_flight_carries_auth_messages_test() ->
    #{flight := Flight} = connect(),
    ?assertEqual(
        [?ENCRYPTED_EXTENSIONS, ?CERTIFICATE, ?CERTIFICATE_VERIFY, ?FINISHED],
        [Type || {Type, _Body} <- ?TC:deframe_all(Flight)]
    ).

initial_reply_acknowledges_client_test() ->
    #{effects1 := Effects1} = connect(),
    Frames = ?TC:frames(
        sends(Effects1),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    ?assert(lists:any(fun is_ack/1, Frames)).

handshake_done_emitted_when_connected_test() ->
    #{effects2 := Effects2, server_ap_secret := ServerApSecret} = connect(),
    Frames = ?TC:frames(
        sends(Effects2),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
        byte_size(?DCID)
    ),
    ?assert(lists:member(handshake_done, Frames)).

%% =============================================================================
%% Frame handling
%% =============================================================================

client_ack_processed_test() ->
    %% A valid ACK of the server's ServerHello drives loss detection and is
    %% itself not acknowledged (an ACK is not ack-eliciting).
    #{state1 := State1} = connect(),
    Datagram = ?TC:seal(
        initial,
        1,
        roadrunner_quic_keys:initial_client(?DCID),
        [{ack, 0, 0, 0, [], undefined}],
        ?DCID,
        ?SCID
    ),
    {State2, _Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State1),
    ?assertEqual(handshaking, ?M:phase(State2)).

ack_for_unsent_packet_closes_test() ->
    %% RFC 9000 §13.1: an ACK for a packet the server never sent in that space
    %% is a PROTOCOL_VIOLATION.
    #{state1 := State1} = connect(),
    Datagram = ?TC:seal(
        initial,
        1,
        roadrunner_quic_keys:initial_client(?DCID),
        [{ack, 70000, 0, 0, [], undefined}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

negative_ack_range_closes_test() ->
    %% RFC 9000 §19.3.1: an ACK range reaching below packet number 0 is a
    %% FRAME_ENCODING_ERROR.
    #{state1 := State1} = connect(),
    Datagram = ?TC:seal(
        initial,
        1,
        roadrunner_quic_keys:initial_client(?DCID),
        [{ack, 0, 0, 1, [], undefined}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, frame_encoding_error}}}], emits(Effects)).

ping_and_padding_frames_handled_test() ->
    %% A PING (ack-eliciting) padded for the header-protection sample
    %% exercises the catch-all frame handler for both PING and PADDING.
    #{state1 := State1} = connect(),
    Datagram = ?TC:seal(
        initial, 1, roadrunner_quic_keys:initial_client(?DCID), [ping], ?DCID, ?SCID
    ),
    {State2, _Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State1),
    ?assertEqual(handshaking, ?M:phase(State2)).

%% =============================================================================
%% Drop / error paths
%% =============================================================================

undecryptable_packet_dropped_test() ->
    %% A packet sealed with the wrong keys is silently dropped (RFC 9001
    %% §5.4.2); the connection neither advances nor replies.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    WrongKeys = #quic_keys{
        key = {aes_128_gcm, <<0:128>>}, iv = <<0:96>>, hp = {aes_128_ecb, <<0:128>>}
    },
    Datagram = ?TC:seal(initial, 0, WrongKeys, [{crypto, 0, ~"hello"}], ?DCID, ?SCID),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State0),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assertEqual([], sends(Effects)).

truncated_datagram_dropped_test() ->
    %% A short header too short to hold the server's connection id carries
    %% no packet; the connection neither advances nor replies.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, <<16#40, 1, 2, 3>>, State0),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assertEqual([], sends(Effects)).

malformed_frame_closes_test() ->
    %% RFC 9000 §12.4: an authenticated payload that decodes to a malformed
    %% frame (a CRYPTO frame claiming eight bytes but carrying three) is a
    %% FRAME_ENCODING_ERROR.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Datagram = ?TC:seal_raw(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        <<16#06, 16#00, 16#08, 1, 2, 3>>,
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, frame_encoding_error}}}], emits(Effects)).

reserved_bits_close_with_protocol_violation_test() ->
    %% RFC 9000 §17.2: a long-header packet whose reserved bits are non-zero
    %% (detected only after the packet authenticates) is a PROTOCOL_VIOLATION;
    %% the decision core closes rather than processing the packet.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    %% Pad like a real client Initial (RFC 9000 §14.1) so the server's 3x
    %% anti-amplification budget covers the 1200-byte Initial CONNECTION_CLOSE.
    Datagram = ?TC:seal_raw_reserved(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        binary:copy(<<0>>, 400),
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)),
    Frames = ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    Code = roadrunner_quic_error:code_int(protocol_violation),
    ?assertEqual([{connection_close, transport, Code, 0, <<>>}], Frames).

packet_for_discarded_space_ignored_test() ->
    %% One datagram coalescing the client Finished (which confirms the
    %% handshake and discards the Handshake space) with a trailing handshake
    %% packet that then lands on the now-absent space.
    #{state1 := State1, client_hs_secret := ClientHsSecret, cf_framed := ClientFinished} = connect(),
    HsKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
    Finished = ?TC:seal(handshake, 0, HsKeys, [{crypto, 0, ClientFinished}], ?DCID, ?SCID),
    Trailing = ?TC:seal(handshake, 1, HsKeys, [ping], ?DCID, ?SCID),
    {State2, _Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, <<Finished/binary, Trailing/binary>>, State1
    ),
    ?assertEqual(connected, ?M:phase(State2)).

frames_after_finished_ignored_test() ->
    %% A Handshake packet may carry more behind the Finished that confirms the
    %% handshake: an ACK of the server's flight, or a copy of the Finished.
    %% The space they are for is gone by then (RFC 9001 §4.9.2), so they act
    %% on nothing and the handshake completes.
    #{state1 := State1, client_hs_secret := ClientHsSecret, cf_framed := ClientFinished} = connect(),
    HsKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
    Finished = {crypto, 0, ClientFinished},
    [
        begin
            Datagram = ?TC:seal(handshake, 0, HsKeys, [Finished, Behind], ?DCID, ?SCID),
            {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
            ?assertEqual(connected, ?M:phase(State2)),
            ?assertEqual([{emit, self(), {connected, expected_info()}}], emits(Effects))
        end
     || Behind <- [{ack, 0, 0, 0, [], undefined}, Finished]
    ].

malformed_packet_for_discarded_space_ignored_test() ->
    %% The Handshake packet discards the Initial space (RFC 9001 §4.9.1), so
    %% the Initial behind it in the same datagram is ignored whatever it
    %% holds, here a frame of an unknown type.
    #{state1 := State1, client_hs_secret := ClientHsSecret} = connect(),
    HsKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
    Handshake = ?TC:seal(handshake, 0, HsKeys, [ping], ?DCID, ?SCID),
    BadInitial = ?TC:seal_raw(
        initial, 1, roadrunner_quic_keys:initial_client(?DCID), <<16#21, 0:64>>, ?DCID, ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, <<Handshake/binary, BadInitial/binary>>, with_owner(State1)
    ),
    ?assertEqual(handshaking, ?M:phase(State2)),
    ?assertEqual([], emits(Effects)).

close_for_discarded_level_uses_handshake_keys_test() ->
    %% A close decided at the Initial level once its keys are gone goes out in
    %% a Handshake packet, which the client can read (RFC 9000 §10.2.3).
    #{
        state1 := State1, client_hs_secret := ClientHsSecret, server_hs_secret := ServerHsSecret
    } = connect(),
    HsKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
    Ping = ?TC:seal(handshake, 0, HsKeys, [ping], ?DCID, ?SCID),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Ping, State1),
    Closing = ?M:auth_failed(initial, 1 bsl 60, State2),
    {State3, Effects} = ?M:handle_datagram(?NOW, ?PEER, Ping, Closing),
    ?assertEqual(closed, ?M:phase(State3)),
    Code = roadrunner_quic_error:code_int(aead_limit_reached),
    ?assertEqual(
        [{connection_close, transport, Code, 0, <<>>}],
        ?TC:frames(
            sends(Effects),
            handshake,
            #{handshake => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerHsSecret)},
            byte_size(?DCID)
        )
    ).

tampered_client_finished_closes_test() ->
    %% A forged Finished fails verification: the connection closes gracefully
    %% with {closed, {local, handshake_failure}} rather than crashing.
    #{state1 := State1, client_hs_secret := ClientHsSecret, cf_framed := ClientFinished} = connect(),
    <<Type, Len:24, First, Rest/binary>> = ClientFinished,
    Tampered = <<Type, Len:24, (First bxor 1), Rest/binary>>,
    HsKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
    Datagram = ?TC:seal(handshake, 0, HsKeys, [{crypto, 0, Tampered}], ?DCID, ?SCID),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, handshake_failure}}}], emits(Effects)).

malformed_client_hello_closes_test() ->
    %% A ClientHello body the TLS layer cannot parse closes the connection.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Garbage = iolist_to_binary(roadrunner_quic_tls_handshake:encode(?CLIENT_HELLO, ~"not a hello")),
    Datagram = ?TC:seal(
        initial, 0, roadrunner_quic_keys:initial_client(?DCID), [{crypto, 0, Garbage}], ?DCID, ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, malformed_client_hello}}}], emits(Effects)),
    %% The CONNECTION_CLOSE is transmitted at the Initial level (a TLS error
    %% the client can still read with Initial keys).
    Frames = ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    ?assertMatch([{connection_close, transport, _Code, 0, <<>>}], Frames).

initial_scid_mismatch_closes_test() ->
    %% RFC 9000 §7.3: a client whose initial_source_connection_id does not equal
    %% the conn's peer_scid (?CLIENT_SCID) closes with transport_parameter_error,
    %% transmitted at the Initial level with wire code 0x08.
    {State0, #{scheme := Scheme, client_pub := ClientPub}} = new_conn([~"leaf-cert-der"]),
    Framed = ?TC:client_hello_framed(Scheme, ClientPub, ?DCID),
    Datagram = ?TC:seal(
        initial, 0, roadrunner_quic_keys:initial_client(?DCID), [{crypto, 0, Framed}], ?DCID, ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, transport_parameter_error}}}], emits(Effects)),
    Frames = ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    ExpectedCode = roadrunner_quic_error:code_int(transport_parameter_error),
    ?assertMatch([{connection_close, transport, ExpectedCode, 0, <<>>}], Frames).

missing_transport_params_closes_test() ->
    %% RFC 9001 §8.2: a ClientHello without the quic_transport_parameters
    %% extension closes with missing_transport_params, transmitted at the
    %% Initial level with wire code 0x016d (CRYPTO_ERROR + missing_extension).
    {State0, #{scheme := Scheme, client_pub := ClientPub}} = new_conn([~"leaf-cert-der"]),
    Framed = ?TC:client_hello_framed(Scheme, ClientPub, none),
    Datagram = ?TC:seal(
        initial, 0, roadrunner_quic_keys:initial_client(?DCID), [{crypto, 0, Framed}], ?DCID, ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, missing_transport_params}}}], emits(Effects)),
    Frames = ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ),
    ExpectedCode = roadrunner_quic_error:code_int({crypto_error, 109}),
    ?assertMatch([{connection_close, transport, ExpectedCode, 0, <<>>}], Frames).

%% A ClientHello whose supported_versions lacks TLS 1.3 closes with the TLS
%% protocol_version alert (70), 0x0146, at the Initial level (RFC 8446 §4.2.1,
%% RFC 9001 §4.8).
no_tls_1_3_closes_with_protocol_version_test() ->
    assert_client_hello_closes(#{versions => [16#0303]}, protocol_version, 16#0146).

%% No cipher suite in common (only TLS_AES_128_CCM_SHA256 on offer) is a
%% handshake_failure (40), 0x0128 (RFC 8446 §4.1.1, RFC 9001 §4.8).
no_common_cipher_suite_closes_test() ->
    assert_client_hello_closes(#{cipher_suites => [16#1304]}, no_common_cipher_suite, 16#0128).

%% No group in common is a handshake_failure too (RFC 8446 §4.1.1).
no_common_group_closes_test() ->
    assert_client_hello_closes(
        #{key_shares => [{16#0018, crypto:strong_rand_bytes(97)}]}, no_common_group, 16#0128
    ).

%% A client that offers no scheme the certificate's key signs with closes with
%% the TLS handshake_failure alert (40), 0x0128 (RFC 8446 §4.4.2.2), whatever
%% kind the key is.
no_common_sig_alg_closes_test_() ->
    Rsa = public_key:generate_key({rsa, 2048, 65537}),
    Pss = {Rsa, #'RSASSA-PSS-params'{hashAlgorithm = #'HashAlgorithm'{algorithm = ?'id-sha256'}}},
    Curves = [secp256r1, secp384r1, secp521r1, ed25519, ed448],
    Keys = [
        {rsa, Rsa}, {rsa_pss, Pss} | [{C, public_key:generate_key({namedCurve, C})} || C <- Curves]
    ],
    %% rsa_pss_pss_sha512 and ecdsa_sha1, which no key here signs with.
    Offer = #{signature_algorithms => [16#080B, 16#0203]},
    [
        {
            atom_to_list(Kind),
            ?_test(
                assert_client_hello_closes(
                    #{signer => ?TC:signer(Key)}, Offer, no_common_sig_alg, 16#0128
                )
            )
        }
     || {Kind, Key} <- Keys
    ].

%% A ClientHello without supported_groups closes with the TLS
%% missing_extension alert (109), 0x016d (RFC 8446 §9.2).
missing_supported_groups_closes_test() ->
    assert_client_hello_closes(#{groups => none}, missing_extension, 16#016d).

%% A key share that is not a valid x25519 public value closes with the TLS
%% illegal_parameter alert (47), 0x012f (RFC 8446 §4.2.8.2).
invalid_key_share_closes_test() ->
    assert_client_hello_closes(
        #{key_shares => [{?GROUP_X25519, <<1, 2, 3>>}]}, illegal_parameter, 16#012f
    ).

assert_client_hello_closes(HelloOpts, Reason, Code) ->
    assert_client_hello_closes(#{}, HelloOpts, Reason, Code).

assert_client_hello_closes(ConnOpts, HelloOpts, Reason, Code) ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], ConnOpts),
    {Datagram, _Framed} = client_hello_datagram(Ctx, HelloOpts),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, Reason}}}], emits(Effects)),
    ?assertMatch([{connection_close, transport, Code, 0, <<>>}], initial_close_frames(Effects)).

unexpected_handshake_message_closes_test() ->
    %% An out-of-sequence handshake message type closes the connection.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Unexpected = iolist_to_binary(roadrunner_quic_tls_handshake:encode(?FINISHED, <<>>)),
    Datagram = ?TC:seal(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        [{crypto, 0, Unexpected}],
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, unexpected_message}}}], emits(Effects)),
    %% RFC 9001 §4.8 / §6: the TLS unexpected_message alert (10), 0x010a.
    ?assertMatch([{connection_close, transport, 16#010a, 0, <<>>}], initial_close_frames(Effects)).

handshake_level_tls_message_closes_test_() ->
    %% RFC 9001 §6 / §8.3: a KeyUpdate after the client Finished, or an
    %% EndOfEarlyData before it, is a TLS unexpected_message (0x010a). The
    %% EndOfEarlyData stops the fold before the Finished confirms the
    %% handshake, so its close goes at the Handshake level; the KeyUpdate
    %% follows the Finished, so its close goes at 1-RTT (RFC 9000 §10.2.3).
    EndOfEarlyData = <<5, 0, 0, 0>>,
    KeyUpdate = <<16#18, 0, 0, 1, 1>>,
    [
        ?_test(
            assert_handshake_crypto_closes(
                fun(Fin) -> <<EndOfEarlyData/binary, Fin/binary>> end, handshake
            )
        ),
        ?_test(
            assert_handshake_crypto_closes(
                fun(Fin) -> <<Fin/binary, KeyUpdate/binary>> end, application
            )
        )
    ].

assert_handshake_crypto_closes(Wrap, CloseLevel) ->
    #{
        state1 := State1,
        client_hs_secret := ClientHsSecret,
        server_hs_secret := ServerHsSecret,
        server_ap_secret := ServerApSecret,
        cf_framed := ClientFinished
    } = connect(),
    {State2a, _} = ?M:handle_call(self(), make_ref(), {set_owner, self()}, 0, State1),
    Datagram = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{crypto, 0, Wrap(ClientFinished)}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State2a),
    ?assertMatch({emit, _, {closed, {local, unexpected_message}}}, lists:last(emits(Effects))),
    ?assertNotEqual(connected, ?M:phase(State2)),
    Secrets = #{handshake => ServerHsSecret, application => ServerApSecret},
    Frames = ?TC:frames(
        sends(Effects),
        CloseLevel,
        #{
            CloseLevel => roadrunner_quic_keys:traffic_keys(
                aes_128_gcm, maps:get(CloseLevel, Secrets)
            )
        },
        byte_size(?DCID)
    ),
    ?assert(lists:member({connection_close, transport, 16#010a, 0, <<>>}, Frames)).

crypto_beyond_buffer_limit_closes_test() ->
    %% RFC 9000 §7.5: a CRYPTO frame reaching past what the server buffers
    %% ahead of the TLS layer closes with CRYPTO_BUFFER_EXCEEDED.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Datagram = ?TC:seal(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        [{crypto, 100000000, ~"x"}],
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, crypto_buffer_exceeded}}}], emits(Effects)),
    ExpectedCode = roadrunner_quic_error:code_int(crypto_buffer_exceeded),
    ?assertMatch(
        [{connection_close, transport, ExpectedCode, 0, <<>>}], initial_close_frames(Effects)
    ).

crypto_within_buffer_limit_held_test() ->
    %% An out-of-order CRYPTO frame ending exactly at the limit is held.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Datagram = ?TC:seal(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        [{crypto, 65535, ~"x"}],
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assertEqual([], emits(Effects)).

crypto_message_in_pieces_is_not_parsed_per_piece_test() ->
    %% A handshake message of 60,000 bytes, all but the last of them, in
    %% pieces of 10: what the decoder is shown stays far under what looking
    %% at the message again for each piece would come to (180 MB).
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Message = <<1, 60000:24, 0:(59999 * 8)>>,
    Shown = decoder_shown(fun() -> feed_crypto(Message, 10, 0, 0, with_owner(State0)) end),
    ?assert(Shown < 10 * byte_size(Message)).

client_hello_byte_by_byte_is_answered_test() ->
    {State0, #{client_priv := ClientPriv} = Ctx} = new_conn([~"leaf-cert-der"]),
    {_Datagram, ClientHello} = client_hello_datagram(Ctx),
    <<First:(byte_size(ClientHello) - 1)/binary, Last/binary>> = ClientHello,
    {State1, PN} = feed_crypto(First, 1, 0, 0, State0),
    ?assertEqual(handshaking, ?M:phase(State1)),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, initial_crypto(PN, [{crypto, byte_size(First), Last}]), State1
    ),
    #{state2 := State3} = finish_handshake(State2, Effects, [ClientHello], ClientPriv),
    ?assertEqual(connected, ?M:phase(State3)).

%% `Bytes` in CRYPTO frames of `Size` bytes, 100 of them a datagram.
feed_crypto(<<>>, _Size, _Offset, PN, State) ->
    {State, PN};
feed_crypto(Bytes, Size, Offset, PN, State0) ->
    {Now, Rest} = split_binary(Bytes, min(100 * Size, byte_size(Bytes))),
    Frames = [
        {crypto, Offset + At, binary:part(Now, At, min(Size, byte_size(Now) - At))}
     || At <- lists:seq(0, byte_size(Now) - 1, Size)
    ],
    {State, _Effects} = ?M:handle_datagram(?NOW, ?PEER, initial_crypto(PN, Frames), State0),
    ?assertEqual(handshaking, ?M:phase(State)),
    feed_crypto(Rest, Size, Offset + byte_size(Now), PN + 1, State).

%% The bytes the handshake decoder is shown, one call after another, while
%% `Fun` runs.
decoder_shown(Fun) ->
    {Pid, Ref} = spawn_monitor(fun() ->
        receive
            go -> Fun()
        end
    end),
    MFA = {roadrunner_quic_tls_handshake, decode, 1},
    1 = erlang:trace_pattern(MFA, true, [global]),
    1 = erlang:trace(Pid, true, [call]),
    Pid ! go,
    Shown = sum_shown(Ref, 0),
    1 = erlang:trace_pattern(MFA, false, [global]),
    Shown.

sum_shown(Ref, Sum) ->
    receive
        {trace, _Pid, call, {_, decode, [Bin]}} ->
            sum_shown(Ref, Sum + byte_size(Bin));
        {'DOWN', Ref, process, _, Reason} ->
            ?assertEqual(normal, Reason),
            Sum
    end.

%% One-byte CRYPTO pieces at every other offset, sent as Initial packets.
%% Up to 64 gaps are held; the frame that opens one more closes with
%% CRYPTO_BUFFER_EXCEEDED (RFC 9000 §7.5), before any key is agreed.
crypto_gaps_past_limit_close_test() ->
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Held = initial_crypto(0, [{crypto, Offset, ~"x"} || Offset <- lists:seq(2, 128, 2)]),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Held, with_owner(State0)),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assertEqual([], emits(Effects1)),
    %% The same pieces again open no gap.
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW,
        ?PEER,
        initial_crypto(1, [{crypto, Offset, ~"x"} || Offset <- lists:seq(2, 128, 2)]),
        State1
    ),
    ?assertEqual(handshaking, ?M:phase(State2)),
    ?assertEqual([], emits(Effects2)),
    {State3, Effects3} = ?M:handle_datagram(
        ?NOW, ?PEER, initial_crypto(2, [{crypto, 130, ~"x"}]), State2
    ),
    ?assertEqual(closed, ?M:phase(State3)),
    ?assertEqual([{emit, self(), {closed, {local, crypto_buffer_exceeded}}}], emits(Effects3)).

initial_crypto(PN, Frames) ->
    ?TC:seal(initial, PN, roadrunner_quic_keys:initial_client(?DCID), Frames, ?DCID, ?SCID).

application_close_at_initial_level_closes_test() ->
    %% An application-variant CONNECTION_CLOSE (0x1d) decoded from an Initial
    %% packet is a protocol violation (RFC 9000 §19.19, 0x1d is 1-RTT only):
    %% the connection closes with {closed, {local, protocol_violation}}.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Datagram = ?TC:seal(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        [{connection_close, application, 7, undefined, <<>>}],
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

stream_frame_at_initial_level_closes_test() ->
    %% RFC 9000 §12.4 / §12.5: STREAM is 0-RTT/1-RTT only; one in an Initial
    %% packet is a protocol violation.
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Datagram = ?TC:seal(
        initial,
        0,
        roadrunner_quic_keys:initial_client(?DCID),
        [{stream, 0, 0, ~"x", false}],
        ?DCID,
        ?SCID
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

handshake_level_frame_placement_test_() ->
    %% RFC 9000 §12.4 / §12.5: PATH_CHALLENGE, DATA_BLOCKED and
    %% STREAM_DATA_BLOCKED are 0-RTT/1-RTT only; one in a Handshake packet is
    %% a protocol violation.
    [
        ?_test(assert_handshake_frame_closes(Frame))
     || Frame <- [
            {path_challenge, <<0:64>>}, {data_blocked, 0}, {stream_data_blocked, 0, 0}
        ]
    ].

assert_handshake_frame_closes(Frame) ->
    #{state1 := State1, client_hs_secret := ClientHsSecret} = connect(),
    Datagram = ?TC:seal(
        handshake,
        1,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [Frame],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

server_only_frame_from_client_closes_test_() ->
    %% RFC 9000 §19.7 / §19.20: only a server sends NEW_TOKEN and
    %% HANDSHAKE_DONE; a server receiving either closes with
    %% PROTOCOL_VIOLATION, even at 1-RTT where both may appear.
    [
        ?_test(assert_1rtt_frame_closes(Frame))
     || Frame <- [{new_token, ~"token"}, handshake_done]
    ].

assert_1rtt_frame_closes(Frame) ->
    {State, ApSecret} = connected_with_owner(),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([Frame], 0, ApSecret), State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

unhandled_1rtt_frames_accepted_test() ->
    %% The 1-RTT frames the server does not act on yet are still legal there
    %% and leave the connection open.
    {State, ApSecret} = connected_with_owner(),
    Frames = [
        {data_blocked, 0},
        {path_challenge, <<0:64>>},
        {max_streams, bidi, 10}
    ],
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Frames, 0, ApSecret), State),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertEqual([], emits(Effects)).

%% =============================================================================
%% Connection ids (RFC 9000 §5.1)
%% =============================================================================

spare_connection_id_issued_on_confirmation_test() ->
    %% RFC 9000 §5.1.1: once the handshake is confirmed the server issues a
    %% spare connection id, up to the client's active_connection_id_limit (2
    %% when absent, the handshake's id counting): one NEW_CONNECTION_ID with
    %% sequence number 1, a fresh id of the server's fixed length, and the
    %% reset token derived from it (§10.3.2). The id routes to the connection
    %% before the datagram announcing it goes out.
    #{effects2 := Effects, server_ap_secret := ServerApSecret} = connect(),
    [{new_connection_id, 1, 0, CID, Token}] = new_cids(Effects, ServerApSecret),
    ?assertEqual(8, byte_size(CID)),
    ?assertNotEqual(?SCID, CID),
    ?assertEqual(
        roadrunner_quic_cid_registry:reset_token(roadrunner_secret:new(?RESET_KEY), CID), Token
    ),
    ?assertEqual([{register_cid, CID}], registers(Effects)),
    ?assert(index_of({register_cid, CID}, Effects) < index_of(first_send(Effects), Effects)).

routes_follow_issued_ids_test() ->
    %% The ids routing to the connection: the client's original destination
    %% id and every issued id the client has not retired.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_spare(),
    ?assertEqual(lists:sort([?DCID, ?SCID, CID1]), lists:sort(?M:routes(State))),
    Retire = app_datagram_to(CID1, [{retire_connection_id, 0}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    [{unregister_cid, ?SCID}, {register_cid, CID2}] = registers(Effects),
    ?assertEqual(lists:sort([?DCID, CID1, CID2]), lists:sort(?M:routes(State1))).

issued_up_to_client_limit_test() ->
    %% A client accepting three ids gets two spares (sequence numbers 1 and
    %% 2), each a different id with its own token.
    #{effects2 := Effects, server_ap_secret := ServerApSecret} = connect(
        #{}, #{transport_params => [{active_connection_id_limit, 3}]}
    ),
    [{new_connection_id, 1, 0, CID1, Token1}, {new_connection_id, 2, 0, CID2, Token2}] =
        lists:sort(new_cids(Effects, ServerApSecret)),
    ?assertNotEqual(CID1, CID2),
    ?assertNotEqual(Token1, Token2).

issued_ids_capped_test() ->
    %% However many ids the client accepts, the server keeps at most four
    %% active (RFC 9000 §5.1.1 lets it limit them): three spares.
    #{effects2 := Effects, server_ap_secret := ServerApSecret} = connect(
        #{}, #{transport_params => [{active_connection_id_limit, 10}]}
    ),
    ?assertEqual(
        [1, 2, 3],
        lists:sort([Seq || {new_connection_id, Seq, _, _, _} <- new_cids(Effects, ServerApSecret)])
    ).

retire_issued_connection_id_test() ->
    %% RFC 9000 §19.16 / §5.1.2: retiring an issued id stops it routing to the
    %% connection, and a replacement (the next sequence number) keeps the
    %% client supplied.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_spare(),
    Retire = app_datagram([{retire_connection_id, 1}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    ?assertEqual(connected, ?M:phase(State1)),
    [{new_connection_id, 2, 0, CID2, _Token}] = new_cids(Effects, ServerApSecret),
    ?assertEqual([{unregister_cid, CID1}, {register_cid, CID2}], registers(Effects)),
    %% A repeated RETIRE_CONNECTION_ID for the same id changes nothing.
    Again = app_datagram([{retire_connection_id, 1}], 1, ClientApSecret),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Again, State1),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], registers(Effects2)),
    ?assertEqual([], new_cids(Effects2, ServerApSecret)).

retire_unsent_connection_id_closes_test() ->
    %% RFC 9000 §19.16: retiring a sequence number never sent to the client is
    %% a PROTOCOL_VIOLATION, one issued but still waiting to go out included,
    %% here the replacement for the id retired in the same packet.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Retire = app_datagram(
        [{retire_connection_id, 1}, {retire_connection_id, 2}], 0, ClientApSecret
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

connection_id_held_back_by_the_window_stays_unsent_test() ->
    %% The replacement is unsent as long as the congestion window holds its
    %% packet back, and can be retired once it went out.
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State, Sent} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State0),
    Retire = fun(Seq, PN, S) ->
        Datagram = app_datagram([{retire_connection_id, Seq}], PN, ClientApSecret),
        ?M:handle_datagram(?NOW, ?PEER, Datagram, S)
    end,
    {Held, Effects} = Retire(1, 0, State),
    ?assertEqual([], new_cids(Effects, ServerApSecret)),
    {Early, _} = Retire(2, 1, Held),
    ?assertEqual(draining, ?M:phase(Early)),

    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 1, ClientApSecret),
    {Out, Released} = ?M:handle_datagram(?NOW, ?PEER, Ack, Held),
    ?assertMatch([{new_connection_id, 2, 0, _, _}], new_cids(Released, ServerApSecret)),
    {Later, _} = Retire(2, 2, Out),
    ?assertEqual(connected, ?M:phase(Later)).

retire_handshake_connection_id_test() ->
    %% The handshake's id (sequence number 0) can be retired too, from a
    %% packet sent to another of the server's ids.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_spare(),
    Retire = app_datagram_to(CID1, [{retire_connection_id, 0}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    ?assertEqual(connected, ?M:phase(State1)),
    [{new_connection_id, 2, 0, CID2, _Token}] = new_cids(Effects, ServerApSecret),
    ?assertEqual([{unregister_cid, ?SCID}, {register_cid, CID2}], registers(Effects)).

retire_own_destination_id_closes_test() ->
    %% RFC 9000 §19.16: the frame MUST NOT retire the id its own packet was
    %% sent to, and the server treats that as a PROTOCOL_VIOLATION.
    {State, ClientApSecret, _ServerApSecret, _CID1} = connected_with_spare(),
    Retire = app_datagram_to(?SCID, [{retire_connection_id, 0}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

retire_unissued_connection_id_closes_test() ->
    %% RFC 9000 §19.16: retiring a sequence number never issued (the server
    %% issued 0 and 1) is a PROTOCOL_VIOLATION.
    {State, ApSecret} = connected_with_owner(),
    Retire = app_datagram([{retire_connection_id, 2}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

retire_held_until_confirmation_test() ->
    %% A RETIRE_CONNECTION_ID sent before the handshake completes is held
    %% unprocessed with its packet (RFC 9001 §5.7). Confirmation issues the
    %% first spare, then the held retirement (of the handshake's id, from a
    %% packet sent to the client's original id) stops that id routing and
    %% draws a replacement.
    #{
        state1 := State1,
        client_ap_secret := ClientApSecret,
        client_hs_secret := ClientHsSecret,
        cf_framed := ClientFinished,
        aead := Aead,
        server_ap_secret := ServerApSecret
    } = connect(),
    Retire = app_datagram([{retire_connection_id, 0}], 0, ClientApSecret),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Retire, State1),
    ?assertEqual(handshaking, ?M:phase(State2)),
    ?assertEqual([], registers(Effects2)),
    Finished = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    {State3, Effects3} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    [{new_connection_id, 1, 0, CID1, _}, {new_connection_id, 2, 0, CID2, _}] = lists:sort(
        new_cids(Effects3, ServerApSecret)
    ),
    ?assertEqual(
        [{register_cid, CID1}, {unregister_cid, ?SCID}, {register_cid, CID2}], registers(Effects3)
    ).

lost_new_connection_id_resent_test() ->
    %% RFC 9000 §13.3: a lost NEW_CONNECTION_ID is resent with the same
    %% sequence number while the id is still active.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_spare(),
    Frames = lose_first_app_packet(State, ClientApSecret, ServerApSecret),
    ?assertMatch([{new_connection_id, 1, 0, CID1, _}], [
        F
     || {new_connection_id, _, _, _, _} = F <- Frames
    ]).

lost_new_connection_id_for_retired_id_not_resent_test() ->
    %% Once the client retired the id, a lost announcement of it is not resent.
    {State, ClientApSecret, ServerApSecret, _CID1} = connected_with_spare(),
    Retire = app_datagram([{retire_connection_id, 1}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    Frames = lose_first_app_packet(State1, ClientApSecret, ServerApSecret),
    ?assert(lists:member(handshake_done, Frames)),
    ?assertEqual([], [Seq || {new_connection_id, Seq, _, _, _} <- Frames, Seq =:= 1]).

client_connection_id_kept_test() ->
    %% RFC 9000 §5.1.2: a client's spare id is stored, while the server keeps
    %% addressing the id it uses. A repeat of the frame is no error (§19.15).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    New = {new_connection_id, 1, 0, <<21:64>>, <<0:128>>},
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([New], 1, ClientApSecret), State1),
    ?assertEqual(connected, ?M:phase(State2)),
    {_State3, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"x", true, ?NOW, State2),
    ?assertEqual([?CLIENT_SCID], short_header_dcids(Sent)),
    ?assertNotEqual([], sent_stream_frames(Sent, ServerApSecret)).

retire_prior_to_moves_to_new_client_id_test() ->
    %% RFC 9000 §5.1.2: a Retire Prior To covering the id the server
    %% addresses makes it retire that id and address the new one.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    New = {new_connection_id, 1, 1, <<21:64>>, <<0:128>>},
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State
    ),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assert(lists:member({retire_connection_id, 0}, sent_app_frames(Effects, ServerApSecret))),
    ?assertEqual([<<21:64>>], lists:usort(short_header_dcids(Effects))),
    %% A Retire Prior To that does not increase the largest received is
    %% ignored (§19.15): the id stays in use.
    Stale = {new_connection_id, 2, 0, <<22:64>>, <<1:128>>},
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([Stale], 1, ClientApSecret), State1),
    {_State3, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"x", true, ?NOW, State2),
    ?assertEqual([<<21:64>>], short_header_dcids(Sent)).

retire_prior_to_keeps_the_id_in_use_test() ->
    %% A Retire Prior To at or below the id the server addresses retires only
    %% the ids under it. Sequence 5 (Retire Prior To 3) takes over from 0,
    %% a late 4 joins it, and then 6 (Retire Prior To 5) retires 4 alone.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Frames = [
        {new_connection_id, 5, 3, <<25:64>>, <<5:128>>},
        {new_connection_id, 4, 0, <<24:64>>, <<4:128>>},
        {new_connection_id, 6, 5, <<26:64>>, <<6:128>>}
    ],
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Frames, 0, ClientApSecret), State
    ),
    ?assertEqual(connected, ?M:phase(State1)),
    Retired = [Seq || {retire_connection_id, Seq} <- sent_app_frames(Effects, ServerApSecret)],
    ?assertEqual([0, 4], lists:sort(Retired)),
    ?assertEqual([<<25:64>>], lists:usort(short_header_dcids(Effects))).

late_client_id_below_retire_prior_to_is_retired_test() ->
    %% RFC 9000 §19.15: an id numbered below the largest Retire Prior To
    %% received is retired at once, never used.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Newer = {new_connection_id, 2, 2, <<22:64>>, <<2:128>>},
    Late = {new_connection_id, 1, 0, <<21:64>>, <<1:128>>},
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([Newer], 0, ClientApSecret), State),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([Late], 1, ClientApSecret), State1
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assert(lists:member({retire_connection_id, 1}, sent_app_frames(Effects, ServerApSecret))),
    {_State3, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"x", true, ?NOW, State2),
    ?assertEqual([<<22:64>>], short_header_dcids(Sent)).

client_connection_id_errors_test_() ->
    %% RFC 9000 §19.15: a sequence number reused for another id may be a
    %% PROTOCOL_VIOLATION, and is here (the handshake's id is sequence 0).
    %% §5.1.1: more active ids than the active_connection_id_limit the server
    %% advertised (2 by default) is a CONNECTION_ID_LIMIT_ERROR.
    [
        ?_test(
            assert_client_cids_close(
                [{new_connection_id, 0, 0, <<21:64>>, <<0:128>>}], protocol_violation
            )
        ),
        ?_test(
            assert_client_cids_close(
                [
                    {new_connection_id, 1, 0, <<21:64>>, <<1:128>>},
                    {new_connection_id, 2, 0, <<22:64>>, <<2:128>>}
                ],
                connection_id_limit_error
            )
        )
    ].

client_ids_retired_up_to_a_limit_test() ->
    %% RFC 9000 §5.1.2: the client may make us retire ids faster than we can
    %% tell it so, up to a limit: 16 waiting here, whether each id replaces
    %% the last or comes below the largest Retire Prior To.
    Replacing = [{new_connection_id, S, S, <<(100 + S):64>>, <<S:128>>} || S <- lists:seq(1, 17)],
    assert_client_cids_retired(lists:seq(0, 15), lists:sublist(Replacing, 16)),
    assert_client_cids_close(Replacing, connection_id_limit_error),

    Newest = {new_connection_id, 90, 90, <<190:64>>, <<90:128>>},
    Late = [{new_connection_id, S, 0, <<(100 + S):64>>, <<S:128>>} || S <- lists:seq(1, 16)],
    assert_client_cids_retired(lists:seq(0, 15), [Newest | lists:sublist(Late, 15)]),
    assert_client_cids_close([Newest | Late], connection_id_limit_error),
    %% A repeated frame asks for nothing more while the first answer waits.
    assert_client_cids_retired([0, 1], [Newest | lists:duplicate(20, hd(Late))]).

assert_client_cids_retired(Seqs, Frames) ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Frames, 0, ClientApSecret), State
    ),
    ?assertEqual(connected, ?M:phase(State1)),
    Retired = [Seq || {retire_connection_id, Seq} <- sent_app_frames(Effects, ServerApSecret)],
    ?assertEqual(Seqs, lists:sort(Retired)).

assert_client_cids_close(Frames, Reason) ->
    {State, ApSecret} = connected_with_owner(),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Frames, 0, ApSecret), State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, Reason}}}], emits(Effects)).

zero_length_client_id_new_connection_id_closes_test() ->
    %% RFC 9000 §19.15: a client that chose a zero-length connection id MUST
    %% NOT send NEW_CONNECTION_ID, and receiving one is a PROTOCOL_VIOLATION.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(
        #{peer_scid => <<>>}, #{client_scid => <<>>}
    ),
    New = {new_connection_id, 1, 0, <<21:64>>, <<0:128>>},
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State
    ),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

%% =============================================================================
%% Client stateless resets (RFC 9000 §10.3, §10.3.1)
%% =============================================================================

client_reset_tokens_routed_test() ->
    %% Each client id's stateless reset token routes to the connection while
    %% the id is active, and stops routing once it is retired (§10.3: a
    %% token is invalidated with its id).
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    New = {new_connection_id, 1, 0, <<21:64>>, <<1:128>>},
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State
    ),
    ?assert(lists:member({register_reset, <<1:128>>}, Effects1)),
    ?assertEqual([<<1:128>>], ?M:reset_routes(State1)),
    Next = {new_connection_id, 2, 2, <<22:64>>, <<2:128>>},
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([Next], 1, ClientApSecret), State1
    ),
    ?assert(lists:member({register_reset, <<2:128>>}, Effects2)),
    ?assert(lists:member({unregister_reset, <<1:128>>}, Effects2)),
    ?assertEqual([<<2:128>>], ?M:reset_routes(State2)).

client_stateless_reset_drains_test() ->
    %% A datagram from the client's address that does not decrypt and ends
    %% in the token of the client id the server addresses there is a
    %% stateless reset: the connection drains (§10.3.1 MUST), telling the
    %% owner, and sends nothing more. The same holds for one too short to
    %% sample (dropped unopened) and one with no packet in it at all.
    Token = <<5:128>>,
    lists:foreach(
        fun(Reset) ->
            State = addressing_client_spare(Token),
            {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Reset, State),
            ?assertEqual(draining, ?M:phase(State1)),
            ?assertEqual([{emit, self(), {closed, {peer, stateless_reset}}}], emits(Effects)),
            ?assertEqual([], sends(Effects)),
            ?assertMatch([_], [At || {arm_timer, drain, At} <- Effects]),
            {_State2, Later} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
            ?assertEqual([], sends(Later))
        end,
        [
            <<16#40, (crypto:strong_rand_bytes(30))/binary, Token/binary>>,
            <<16#40, (crypto:strong_rand_bytes(5))/binary, Token/binary>>,
            <<16#00, (crypto:strong_rand_bytes(30))/binary, Token/binary>>
        ]
    ).

not_a_client_stateless_reset_test_() ->
    %% Not a reset (§10.3.1): another token, the token from an address the id
    %% is not used toward, a datagram too small to be a reset (21 bytes, §10.3),
    %% and the token of a client id the server has not used.
    Token = <<5:128>>,
    Unused =
        fun() ->
            {State, ClientApSecret, _ServerApSecret} = connect_owned(),
            New = {new_connection_id, 1, 0, <<21:64>>, Token},
            {State1, _} = ?M:handle_datagram(
                ?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State
            ),
            State1
        end,
    Used = fun() -> addressing_client_spare(Token) end,
    [
        ?_test(assert_not_reset(Used, ?PEER, <<16#40, 0:240, 6:128>>)),
        ?_test(assert_not_reset(Used, ?PEER3, <<16#40, 0:240, Token/binary>>)),
        ?_test(assert_not_reset(Used, ?PEER, <<16#40, 0:24, Token/binary>>)),
        ?_test(assert_not_reset(Unused, ?PEER, <<16#40, 0:240, Token/binary>>))
    ].

client_stateless_reset_on_probed_path_test() ->
    %% The client id the server answers a probing address with counts there
    %% (§10.3.1: tokens by the remote address), and not on the client's
    %% current address, where the server still addresses its handshake id.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 2, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    Reset = <<16#40, 0:240, 1:128>>,
    {Current, _} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    ?assertEqual(connected, ?M:phase(Current)),
    {Probed, _} = ?M:handle_datagram(?NOW, ?PEER2, Reset, State1),
    ?assertEqual(draining, ?M:phase(Probed)).

%% Connected, with the server addressing the client's spare id (sequence
%% number 1, carrying `Token`), its Retire Prior To having retired the
%% handshake's.
addressing_client_spare(Token) ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    New = {new_connection_id, 1, 1, <<21:64>>, Token},
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([New], 0, ClientApSecret), State),
    State1.

assert_not_reset(Setup, Peer, Datagram) ->
    {State1, Effects} = ?M:handle_datagram(?NOW, Peer, Datagram, Setup()),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertEqual([], emits(Effects)).

%% =============================================================================
%% Address validation tokens (RFC 9000 §8.1.3, §9.3, §19.7)
%% =============================================================================

new_token_sent_on_confirmation_test() ->
    %% Once the handshake confirms the client's address, the server sends a
    %% NEW_TOKEN sealed for its IP address, for the client's next connection.
    {_State, Effects, _ClientApSecret, ServerApSecret} = connect_owned_effects(#{}, #{}),
    [Token] = [T || {new_token, T} <- sent_app_frames(Effects, ServerApSecret)],
    {Ip, _Port} = ?PEER,
    Now = erlang:system_time(second),
    ?assertMatch({ok, _}, roadrunner_quic_token:open(?TOKEN_KEY, Token, Ip, Now)).

validated_address_spares_first_flight_test() ->
    %% A connection the listener started with a token that validated the
    %% client's address sends its whole first flight at once, where one
    %% without is held to three times the client's Initial (see
    %% amplification_limit_caps_first_flight_test).
    {State0, Ctx} = new_conn([binary:copy(<<0>>, 6000)], #{address_validated => true}),
    {Datagram, _CHFramed} = client_hello_datagram(Ctx),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State0),
    ?assert(lists:sum([byte_size(D) || D <- sends(Effects)]) > 3 * 1200).

new_token_after_migration_test() ->
    %% RFC 9000 §9.3 SHOULD: once a migrated client's new IP address is
    %% validated, it gets a token for that address; a move that changed
    %% only the port keeps the address the tokens already name.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {Moved, _} = ?M:handle_datagram(?NOW, ?PEER3, padded_ping(10, ClientApSecret), State),
    ?assertEqual({ok, ?PEER3}, ?M:peername(Moved)),
    [Token] = migrated_tokens(?PEER3, State, ClientApSecret, ServerApSecret),
    {Ip3, _Port3} = ?PEER3,
    Now = erlang:system_time(second),
    ?assertMatch({ok, _}, roadrunner_quic_token:open(?TOKEN_KEY, Token, Ip3, Now)),
    ?assertEqual([], migrated_tokens(?PEER2, State, ClientApSecret, ServerApSecret)).

%% The NEW_TOKEN tokens the server sends once a move to `Peer` is validated.
migrated_tokens(Peer, State, ClientApSecret, ServerApSecret) ->
    {State1, Effects} = ?M:handle_datagram(?NOW, Peer, padded_ping(10, ClientApSecret), State),
    [Data] = challenge_data(sends(Effects), ServerApSecret),
    Response = to_scid([{path_response, Data}], 11, ClientApSecret),
    {_State2, Validated} = ?M:handle_datagram(?NOW, Peer, Response, State1),
    [T || {new_token, T} <- sent_app_frames(Validated, ServerApSecret)].

application_close_at_1rtt_closes_test() ->
    %% An application-variant CONNECTION_CLOSE (0x1d) is legal at 1-RTT (an h3
    %% client's graceful close) and surfaces {closed, {peer, ErrorCode}}.
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram([{connection_close, application, 9, undefined, <<>>}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {peer, 9}}}], emits(Effects)).

%% =============================================================================
%% Timers and anti-amplification
%% =============================================================================

pto_backoff_advances_deadline_test() ->
    %% Each probe timeout that detects no loss must re-arm strictly later
    %% (RFC 9002 §6.2.1 exponential backoff), never re-fire at the same past
    %% deadline. Two fires at the same clock prove the deadline advances, so
    %% the shell never busy-spins on send_after(0).
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"tail", true, ?NOW, State),
    {State2, Effects1} = ?M:handle_timeout(?NOW, pto, State1),
    {_State3, Effects2} = ?M:handle_timeout(?NOW, pto, State2),
    ?assert(arm_deadline(Effects2) > arm_deadline(Effects1)).

handshake_pto_not_armed_while_amplification_blocked_test() ->
    %% RFC 9002 §6.2.2.1: a server the anti-amplification limit stops from
    %% sending its probe arms no probe timeout until the client sends again.
    #{state1 := State1} = connect(),
    %% The flight and each probe, which sends both handshake spaces' data in
    %% one datagram (§6.2.4), are 1200 bytes: two probes spend the budget that
    %% the ClientHello's 1200 bytes gave.
    {State2, Probes} = lists:foldl(
        fun(_, {S, Sent}) ->
            {S1, Effects} = ?M:handle_timeout(?NOW, pto, S),
            {S1, Sent ++ [byte_size(D) || D <- sends(Effects)]}
        end,
        {State1, []},
        [1, 2]
    ),
    ?assertEqual([1200, 1200], Probes),
    {_State3, Effects} = ?M:handle_timeout(?NOW, pto, State2),
    ?assertEqual([], sends(Effects)),
    ?assertMatch([{arm_timer, idle, _}], [T || {arm_timer, _, _} = T <- Effects]).

pto_sends_a_probe_test() ->
    %% RFC 9002 §6.2.4: a probe timeout sends an ack-eliciting probe. Loss
    %% detection only counts a packet older than one the peer acknowledged, so
    %% with nothing acknowledged it finds no loss to resend, and only a probe
    %% gets the flight acknowledged.
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"tail", true, ?NOW, State),
    {_State2, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State1),
    ?assert(
        lists:any(
            fun roadrunner_quic_send:is_ack_eliciting/1, sent_app_frames(Effects, ServerApSecret)
        )
    ).

%% RFC 9000 §12.2: the ServerHello and the rest of a short flight go out as one
%% datagram, which the ServerHello has filled up to 1200 bytes (§14.1).
server_flight_shares_the_server_hello_datagram_test() ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx, #{}),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    [Datagram] = sends(Effects),
    ?assertEqual(1200, byte_size(Datagram)),
    #{state2 := State2, flight := Flight} =
        finish_handshake(State1, Effects, HelloFramed, ClientPriv),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Flight)]).

%% What fits the anti-amplification limit of one ClientHello datagram (RFC 9000
%% §8.1): a flight with 2.7 KB of certificates, whole, so the client can answer
%% it at once. No datagram is over 1200 bytes (§14).
certificate_chain_fits_the_first_flight_test() ->
    {State0, Ctx} = new_conn([binary:copy(~"l", 1400), binary:copy(~"i", 1300)], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx, #{}),
    ?assertEqual(1200, byte_size(Hello)),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    ?assertMatch([_, _, _], sends(Effects)),
    ?assertEqual([], [D || D <- sends(Effects), byte_size(D) > 1200]),
    #{state2 := State2, flight := Flight} =
        finish_handshake(State1, Effects, HelloFramed, ClientPriv),
    ?assertEqual([8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Flight)]),
    ?assertEqual(connected, ?M:phase(State2)).

%% A longer chain waits for the client's address to be validated (RFC 9000
%% §8.1). The client's first Handshake packet does that, and its ACK shares the
%% next full datagram with more of the flight, which stays within 1200 bytes.
rest_of_a_long_flight_shares_the_datagram_of_an_ack_test() ->
    {State0, Ctx} = new_conn([binary:copy(~"c", 6000)], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx, #{}),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    #{aead := Aead, server_hs_secret := HsSecret, client_hs_secret := ClientHsSecret} =
        finish_handshake(State1, Effects1, HelloFramed, ClientPriv),
    Ack = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
        [{ack, 2, 0, 2, [], undefined}, ping],
        ?DCID,
        ?SCID
    ),
    {_State2, Effects2} = ?M:handle_datagram(?NOW + 40, ?PEER, Ack, State1),
    [First | _] = Rest = sends(Effects2),
    ?assertEqual([], [D || D <- Rest, byte_size(D) > 1200]),
    Keys = #{handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)},
    ?assertMatch([{ack, 0, _, 0, [], undefined}, {crypto, _, _}], hs_frames([First], Keys)),
    ?assert(byte_size(First) > 1190),
    Flight = ?TC:crypto_bytes(
        sends(Effects1) ++ Rest, handshake, Keys, byte_size(?DCID)
    ),
    ?assertEqual([8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Flight)]).

%% The congestion window is full, and holds back a datagram that both spaces
%% had filled: only the ACK in it goes, and what they had to send waits. The
%% client's first Handshake packet makes room, and the last piece follows.
shared_datagram_held_back_by_the_window_loses_nothing_test() ->
    #{
        state := State1,
        effects := Effects1,
        client := Client,
        crypto := Crypto,
        offsets := Offsets
    } = flight_out([binary:copy(~"c", 12500)]),
    %% Every Initial of 1200 bytes allows 3600 more (RFC 9000 §8.1).
    {Sent, State2} = lists:foldl(
        fun(PN, {Acc, S}) ->
            {S1, Effects} = ?M:handle_datagram(
                ?NOW + PN, ?PEER, initial_frames(PN, [ping]), S
            ),
            {Acc ++ Effects, S1}
        end,
        {Effects1, State1},
        [1, 2, 3, 4]
    ),
    {State3, Held} = ?M:handle_datagram(?NOW + 300, ?PEER, initial_frames(5, [ping]), State2),
    ?assertMatch([{ack, 5, _, _, _, _}], initial_frames_sent(Held)),
    ?assertEqual([], Offsets(Held)),
    Last = length(Offsets(Sent)) - 1,
    {_, Rest} = ?M:handle_datagram(
        ?NOW + 340, ?PEER, Client(0, [{ack, Last, 0, Last, [], undefined}, ping]), State3
    ),
    ?assertNotEqual([], Offsets(Rest)),
    ?assertEqual(
        [8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Crypto(Sent ++ Rest))]
    ).

%% The answer to an Initial packet that brings nothing is an ACK, and a
%% datagram of an ACK is not filled up to 1200 bytes (RFC 9000 §14.1).
initial_ack_alone_is_a_small_datagram_test() ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], #{}),
    {Hello, _} = client_hello_datagram(Ctx, #{}),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    Ping = ?TC:seal(
        initial, 1, roadrunner_quic_keys:initial_client(?DCID), [ping], ?DCID, ?SCID
    ),
    {_, Effects} = ?M:handle_datagram(?NOW + 1, ?PEER, Ping, State1),
    [Ack] = sends(Effects),
    ?assert(byte_size(Ack) < 100),
    ?assertMatch(
        [{ack, 1, _, 1, [], undefined}],
        ?TC:frames(
            [Ack],
            initial,
            #{initial => roadrunner_quic_keys:initial_server(?DCID)},
            byte_size(?DCID)
        )
    ).

handshake_pto_probe_resends_the_whole_flight_test() ->
    %% A handshake flight spanning several packets, none acknowledged: the
    %% probe timeout resends all of it, not only its oldest packet. The
    %% client finishes only with every byte, and under loss the ACKs that
    %% would show which packets were lost are lost too, so a probe per lost
    %% packet, each a backed-off timeout later, can outlast the idle timeout.
    {State0, Ctx} = new_conn([binary:copy(~"c", 2000)], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx, #{}),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    #{
        server_hs_secret := HsSecret,
        client_hs_secret := ClientHsSecret,
        aead := Aead
    } = finish_handshake(State1, Effects1, HelloFramed, ClientPriv),
    Keys = #{handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)},
    ?assert(length([F || {crypto, _, _} = F <- hs_frames(sends(Effects1), Keys)]) > 1),
    %% A client Handshake packet acknowledging nothing, a probe of its own:
    %% it validates the address (RFC 9000 §8.1), so the anti-amplification
    %% limit is not what holds the resend back.
    Ping = ?TC:seal(
        handshake, 0, roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret), [ping], ?DCID, ?SCID
    ),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Ping, State1),
    %% The rest of the flight, which the limit held back until then.
    Flight = lists:max([
        Off + byte_size(D)
     || {crypto, Off, D} <- hs_frames(sends(Effects1 ++ Effects2), Keys)
    ]),
    {_State3, Effects3} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    Resent = [{Off, byte_size(D)} || {crypto, Off, D} <- hs_frames(sends(Effects3), Keys)],
    ?assertEqual(Flight, lists:max([Off + Len || {Off, Len} <- Resent])),
    ?assertEqual(Flight, lists:sum([Len || {_, Len} <- Resent])).

%% RFC 9002 §6.2.3. The datagram with the ServerHello is lost: the client
%% cannot read the rest of the flight, and asks for an ACK in Initial packets.
%% The first that says anything, 20 ms after the flight, has all of it sent
%% again, each byte once, and so have the first ones 40 ms and 80 ms after
%% the last time. Then it is up to the probe timeout.
handshake_flight_goes_out_again_as_the_client_asks_test() ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    #{sh_framed := ServerHello, flight := Flight, aead := Aead, server_hs_secret := HsSecret} =
        finish_handshake(State1, Effects1, HelloFramed, ClientPriv),
    Keys = #{
        initial => roadrunner_quic_keys:initial_server(?DCID),
        handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)
    },
    Sent = fun(Effects) ->
        [
            iolist_to_binary([
                Data
             || {crypto, _, Data} <- lists:sort(
                    ?TC:frames(sends(Effects), Level, Keys, byte_size(?DCID))
                )
            ])
         || Level <- [initial, handshake]
        ]
    end,
    ?assertEqual([ServerHello, Flight], Sent(Effects1)),
    Ask = fun(After, {PN, S}) ->
        {S1, Effects} = ?M:handle_datagram(
            ?NOW + After, ?PEER, initial_frames(PN, [ping]), S
        ),
        {Sent(Effects), {PN + 1, S1}}
    end,
    {Answers, {_, Last}} = lists:mapfoldl(
        Ask, {1, State1}, [1, 19, 20, 21, 59, 60, 139, 140, 300, 900]
    ),
    None = [<<>>, <<>>],
    All = [ServerHello, Flight],
    ?assertEqual([None, None, All, None, None, All, None, All, None, None], Answers),
    {_, Probe} = ?M:handle_timeout(?NOW + 5000, pto, Last),
    ?assertEqual(All, Sent(Probe)).

%% The ServerHello arrives and the rest does not, and the ACK of it is lost
%% too, so the round trip is not known. The client's first PING in a
%% Handshake packet has that rest sent again at once.
rest_of_the_flight_goes_out_again_as_the_client_asks_test() ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], #{}),
    #{client_priv := ClientPriv} = Ctx,
    {Hello, HelloFramed} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    #{
        flight := Flight,
        aead := Aead,
        server_hs_secret := HsSecret,
        client_hs_secret := ClientHsSecret,
        cf_framed := Finished
    } = finish_handshake(State1, Effects1, HelloFramed, ClientPriv),
    Keys = #{handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)},
    Client = fun(After, PN, Frames, S) ->
        Datagram = ?TC:seal(
            handshake,
            PN,
            roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
            Frames,
            ?DCID,
            ?SCID
        ),
        {S1, Effects} = ?M:handle_datagram(?NOW + After, ?PEER, Datagram, S),
        {
            iolist_to_binary([
                Data
             || {crypto, _, Data} <- lists:sort(hs_frames(sends(Effects), Keys))
            ]),
            S1
        }
    end,
    {Answers, {_, Last}} = lists:mapfoldl(
        fun(After, {PN, S}) ->
            {Sent, S1} = Client(After, PN, [ping], S),
            {Sent, {PN + 1, S1}}
        end,
        {0, State1},
        [5, 6, 24, 25, 64, 65, 200, 900]
    ),
    ?assertEqual([Flight, <<>>, <<>>, Flight, <<>>, Flight, <<>>, <<>>], Answers),
    {<<>>, Done} = Client(901, 8, [{crypto, 0, Finished}], Last),
    ?assertEqual(connected, ?M:phase(Done)),
    %% Its Finished is no question, though it asks for an ACK.
    ?assertMatch({<<>>, _}, Client(5, 0, [{crypto, 0, Finished}], State1)).

%% A client that repeats its ClientHello asks as well. An ACK alone does not.
only_a_question_has_the_flight_sent_again_test() ->
    Crypto = fun(Effects) ->
        [F || {crypto, _, _} = F <- initial_frames_sent(Effects)]
    end,
    {State0, Ctx} = new_conn([~"leaf-cert-der"], #{}),
    {_, HelloFramed} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER, initial_datagram(0, 0, HelloFramed), State0
    ),
    [_] = ServerHello = Crypto(Effects1),
    {_, Repeated} = ?M:handle_datagram(
        ?NOW + 300, ?PEER, initial_datagram(1, 0, HelloFramed), State1
    ),
    ?assertEqual(ServerHello, Crypto(Repeated)),
    %% The ACK of a packet of ours that held no more than an ACK.
    {State2, _} = ?M:handle_datagram(?NOW + 1, ?PEER, initial_frames(1, [ping]), State1),
    {_, Quiet} = ?M:handle_datagram(
        ?NOW + 300, ?PEER, initial_frames(2, [{ack, 1, 0, 0, [], undefined}]), State2
    ),
    ?assertEqual([], Crypto(Quiet)).

%% The HelloRetryRequest is lost: the first ClientHello again has it sent
%% again, 20 ms after it, and it leaves nothing behind for the flight, which
%% is still to come. The second ClientHello is no question, though the
%% HelloRetryRequest is not acknowledged yet, nor is a first piece of it.
lost_hello_retry_request_goes_out_again_test() ->
    {State0, #{client_priv := ClientPriv} = Ctx} = new_conn([~"leaf-cert-der"], #{}),
    {Hello1, Hello2} = hellos_around_a_retry(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, initial_datagram(0, 0, Hello1), State0),
    [{crypto, 0, Retry}, {ack, 0, _, _, _, _}] = lists:sort(initial_frames_sent(Effects1)),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW + 20, ?PEER, initial_datagram(1, 0, Hello1), State1
    ),
    ?assertMatch(
        [{crypto, 0, Retry}, {ack, 1, _, _, _, _}], lists:sort(initial_frames_sent(Effects2))
    ),
    <<Piece:100/binary, Rest/binary>> = Hello2,
    {State2a, Effects2a} = ?M:handle_datagram(
        ?NOW + 300, ?PEER, initial_datagram(2, byte_size(Hello1), Piece), State2
    ),
    ?assertMatch([{ack, 2, _, _, _, _}], initial_frames_sent(Effects2a)),
    {State3, Effects3} = ?M:handle_datagram(
        ?NOW + 301, ?PEER, initial_datagram(3, byte_size(Hello1) + 100, Rest), State2a
    ),
    [{crypto, Offset, _}, {ack, 3, _, _, _, _}] = lists:sort(initial_frames_sent(Effects3)),
    ?assertEqual(byte_size(Retry), Offset),
    #{aead := Aead, server_hs_secret := HsSecret} =
        finish_handshake(
            State3, Effects3, transcript_with_a_retry(Hello1, Retry, Hello2), ClientPriv
        ),
    Keys = #{handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)},
    ?assertMatch([{crypto, 0, _}], hs_frames(sends(Effects3), Keys)).

initial_frames_sent(Effects) ->
    ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ).

%% Two probe timeouts have the flight on its way in three copies. Each probe
%% sent every byte once: its four messages, whole.
handshake_probe_sends_each_byte_once_test() ->
    #{state := State, client := Client, crypto := Crypto} = flight_out([binary:copy(~"c", 2000)]),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Client(0, [ping]), State),
    {State2, First} = ?M:handle_timeout(?NOW + 5000, pto, State1),
    {_, Second} = ?M:handle_timeout(?NOW + 10000, pto, State2),
    ?assertEqual([8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Crypto(First))]),
    ?assertEqual(Crypto(First), Crypto(Second)).

%% A flight too large for the anti-amplification limit (RFC 9000 §8.1): what
%% the client's question allows more goes to the part that has never been
%% sent, and the copies wait for the next question.
unsent_part_of_the_flight_goes_before_copies_test() ->
    #{state := State1, effects := Effects1, offsets := Offsets} =
        flight_out([binary:copy(~"c", 4000)]),
    [{0, _} | _] = Offsets(Effects1),
    {Last, Size} = lists:last(Offsets(Effects1)),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW + 300, ?PEER, initial_frames(1, [ping]), State1
    ),
    ?assertMatch([{Start, _} | _] when Start =:= Last + Size, Offsets(Effects2)),
    {_, Effects3} = ?M:handle_datagram(?NOW + 400, ?PEER, initial_frames(2, [ping]), State2),
    ?assertMatch([{0, _} | _], Offsets(Effects3)).

%% Copies are data like any other: the client's asking has no more of them sent
%% than the congestion window has room for (RFC 9002 §7), and none once it is
%% full. A probe timeout still sends (§7.5).
copies_of_the_flight_stay_within_the_window_test() ->
    #{state := State1, effects := Effects1, client := Client, offsets := Offsets} =
        flight_out([binary:copy(~"c", 6000)]),
    Ask = fun(PN, After, State) ->
        ?M:handle_datagram(?NOW + After, ?PEER, Client(PN, [ping]), State)
    end,
    {State2, Rest} = Ask(0, 1, State1),
    {State3, Copies} = Ask(1, 30, State2),
    {State4, Late} = Ask(2, 60, State3),
    %% All but the ServerHello's, which the first Handshake packet settled.
    InFlight = tl(sends(Effects1)) ++ sends(Rest) ++ sends(Copies),
    ?assert(iolist_size(InFlight) < 12000 + 1200),
    ?assertNotEqual([], Offsets(Copies)),
    ?assertEqual([], Offsets(Late)),
    {_, Probe} = ?M:handle_timeout(?NOW + 5000, pto, State4),
    ?assertNotEqual([], Offsets(Probe)).

%% Three packets that ask in one datagram are one question: two more, 20 and
%% 40 ms after the answer before, are still answered, and that was the last.
questions_in_one_datagram_count_once_test() ->
    #{state := State, client := Client, crypto := Crypto} = flight_out([~"leaf-cert-der"]),
    Three = iolist_to_binary([Client(PN, [ping]) || PN <- [0, 1, 2]]),
    {State1, Effects1} = ?M:handle_datagram(?NOW + 100, ?PEER, Three, State),
    Flight = Crypto(Effects1),
    ?assertEqual([8, 11, 15, 20], [Type || {Type, _} <- ?TC:deframe_all(Flight)]),
    {Answers, _} = lists:mapfoldl(
        fun({PN, After}, S) ->
            {S1, Effects} = ?M:handle_datagram(?NOW + After, ?PEER, Client(PN, [ping]), S),
            {Crypto(Effects), S1}
        end,
        State1,
        [{3, 120}, {4, 160}, {5, 900}]
    ),
    ?assertEqual([Flight, Flight, <<>>], Answers).

%% The probe timeout counts from the flight's last copy, and what the client
%% asked for does not back it off: the time for an unknown path, 333 + 4 * 166.
asking_leaves_the_probe_timeout_as_it_was_test() ->
    #{state := State} = flight_out([~"leaf-cert-der"]),
    {_, Effects} = ?M:handle_datagram(?NOW + 20, ?PEER, initial_frames(1, [ping]), State),
    ?assertEqual([?NOW + 20 + 997], probe_timeouts(Effects)).

%% A connection whose handshake flight for these certificates just went out at
%% ?NOW, for a ClientHello of 1200 bytes. `client` seals a client Handshake
%% packet, and `crypto` and `offsets` read the Handshake CRYPTO data of
%% effects: its bytes in order, and the offset and size of each piece.
flight_out(CertChain) ->
    {State0, #{client_priv := ClientPriv} = Ctx} = new_conn(CertChain, #{}),
    {Hello, HelloFramed} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, State0),
    #{aead := Aead, server_hs_secret := HsSecret, client_hs_secret := ClientHsSecret} =
        finish_handshake(State1, Effects1, HelloFramed, ClientPriv),
    Keys = #{handshake => roadrunner_quic_keys:traffic_keys(Aead, HsSecret)},
    ClientKeys = roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
    #{
        state => State1,
        effects => Effects1,
        client => fun(PN, Frames) ->
            ?TC:seal(handshake, PN, ClientKeys, Frames, ?DCID, ?SCID)
        end,
        crypto => fun(Effects) ->
            ?TC:crypto_bytes(sends(Effects), handshake, Keys, byte_size(?DCID))
        end,
        offsets => fun(Effects) ->
            lists:sort([
                {Offset, byte_size(Data)}
             || {crypto, Offset, Data} <- hs_frames(sends(Effects), Keys)
            ])
        end
    }.

hs_frames(Datagrams, Keys) ->
    ?TC:frames(Datagrams, handshake, Keys, byte_size(?DCID)).

pto_probe_passes_a_full_congestion_window_test() ->
    %% Probes MUST NOT be blocked by the congestion controller (RFC 9002
    %% §7.5): with the window full of unacknowledged data, the probe still
    %% goes out.
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    {_State2, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State1),
    ?assertNotEqual([], sends(Effects)),
    ?assert(
        lists:any(
            fun roadrunner_quic_send:is_ack_eliciting/1, sent_app_frames(Effects, ServerApSecret)
        )
    ).

pto_probe_resends_what_it_finds_lost_test() ->
    %% With a later packet acknowledged, the probe timeout finds the older one
    %% lost on time: the resent data is the probe, with no PING added.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 2000),
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, Payload, true, ?NOW, State),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    {_State3, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assertMatch([{stream, 0, 0, _, false} | _], [F || {stream, _, _, _, _} = F <- Frames]),
    ?assertNot(lists:member(ping, Frames)).

pto_detected_loss_reduces_congestion_window_test() ->
    %% RFC 9002 Appendix B.8: a loss the probe timeout finds on time is a
    %% congestion event like an ACK-detected one, so the window halves. A probe
    %% timeout that finds nothing lost leaves the window alone.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 2000),
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, Payload, true, ?NOW, State),
    {NothingLost, _} = ?M:handle_timeout(?NOW + 5000, pto, State1),
    ?assertEqual(?M:cwnd(State1), ?M:cwnd(NothingLost)),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    {State3, _} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    ?assertEqual(?M:cwnd(State2) div 2, ?M:cwnd(State3)).

persistent_congestion_collapses_congestion_window_test() ->
    %% RFC 9002 §7.6.2: after a first RTT sample (10ms), losses spanning far
    %% more than the persistent congestion duration ((10 + 12 + 25) * 3 = 141ms
    %% with the default max_ack_delay) collapse the window to the minimum
    %% (2400); the same ACK then grows it in slow start by at most the one
    %% datagram it acknowledges. The same losses spanning 80ms only halve it.
    ?assert(cwnd_after_spread_losses(380) =< 2400 + 1200),
    ?assert(cwnd_after_spread_losses(80) >= 6000).

%% Send, acknowledge everything 10ms later (the first RTT sample), send one
%% packet at +20 and a burst at +20+Spread, then acknowledge only the burst's
%% largest packet, declaring the +20 packet and the older burst packets lost.
cwnd_after_spread_losses(Spread) ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Sent1} = ?M:handle_send(self(), make_ref(), 0, ~"first", false, ?NOW, State),
    Largest1 = largest_app_pn(Sent1, ServerApSecret),
    Ack1 = app_datagram([{ack, Largest1, 0, Largest1, [], undefined}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW + 10, ?PEER, Ack1, State1),
    {State3, _} = ?M:handle_send(self(), make_ref(), 0, ~"second", false, ?NOW + 20, State2),
    Burst = binary:copy(~"x", 5000),
    {State4, Sent4} = ?M:handle_send(
        self(), make_ref(), 0, Burst, false, ?NOW + 20 + Spread, State3
    ),
    Largest4 = largest_app_pn(Sent4, ServerApSecret),
    Ack4 = app_datagram([{ack, Largest4, 0, 0, [], undefined}], 1, ClientApSecret),
    {State5, _} = ?M:handle_datagram(?NOW + 30 + Spread, ?PEER, Ack4, State4),
    ?M:cwnd(State5).

ack_frame_fits_a_packet_however_many_gaps_test() ->
    %% A client may skip packet numbers (RFC 9000 §12.3), and each gap is one
    %% more range to acknowledge. The ACK frame still fits in one packet:
    %% older ranges are left out (§13.2.3), so every datagram stays within
    %% the 1200 bytes any path carries (§14).
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Gappy = lists:foldl(
        fun(PN, S) ->
            {S1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], PN, ClientApSecret), S),
            S1
        end,
        State,
        lists:seq(10, 3000, 2)
    ),
    {_State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 3002, ClientApSecret), Gappy
    ),
    Sizes = [byte_size(D) || D <- sends(Effects)],
    ?assertNotEqual([], Sizes),
    ?assert(lists:all(fun(Size) -> Size =< 1200 end, Sizes)).

%% A client that never acknowledges has 128 ACK-only packets of ours remembered,
%% and one that skips packet numbers makes each report 32 ranges: those are not
%% kept, or they alone would be 20,000 words.
remembered_acks_keep_no_ranges_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Gappy = lists:foldl(
        fun(PN, S) ->
            Ping = app_datagram([ping], PN, ClientApSecret),
            {S1, [{send, _} | _]} = ?M:handle_datagram(?NOW, ?PEER, Ping, S),
            S1
        end,
        State,
        lists:seq(10, 410, 2)
    ),
    ?assert(erts_debug:flat_size(Gappy) < erts_debug:flat_size(State) + 4000).

acknowledged_ack_forgets_its_ranges_test() ->
    %% Once the peer acknowledges a packet of ours carrying an ACK frame, the
    %% packet numbers that frame acknowledged are no longer acknowledged
    %% (RFC 9000 §13.2.4).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 5, ClientApSecret), State),
    {State3, Sent} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 7, ClientApSecret), State1
    ),
    [{ack, 7, _, _, [_], _}] = [
        F
     || {ack, _, _, _, _, _} = F <- sent_app_frames(Sent, ServerApSecret)
    ],
    AckOfAck = [{ack, largest_app_pn(Sent, ServerApSecret), 0, 0, [], undefined}, ping],
    {State4, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(AckOfAck, 9, ClientApSecret), State3
    ),
    {State5, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 10, ClientApSecret), State4),
    {_State6, Sent2} = ?M:handle_timeout(?NOW + 20, ack, State5),
    %% 9..10, then 7 (the top range when the ACK was acknowledged stays); 5 is
    %% forgotten.
    ?assertMatch(
        [{ack, 10, _, 1, [{0, 0}], _}],
        [F || {ack, _, _, _, _, _} = F <- sent_app_frames(Sent2, ServerApSecret)]
    ).

acknowledged_challenge_keeps_unreported_ranges_test() ->
    %% A path challenge repeats an ACK of the first range only, so the client
    %% acknowledging it must not forget the ranges below (RFC 9000 §13.2.4
    %% forgets what an acknowledged ACK frame reported): 5 is still
    %% acknowledged after.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 5, ClientApSecret), State),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 7, ClientApSecret), State1),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 8, ClientApSecret),
    {State3, Moved} = ?M:handle_datagram(?NOW, ?PEER2, Move, State2),
    [_] = challenge_data(sends(Moved), ServerApSecret),
    AckChallenge = [{ack, largest_app_pn(Moved, ServerApSecret), 0, 0, [], undefined}, ping],
    {State4, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(AckChallenge, 9, ClientApSecret), State3
    ),
    {State5, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 10, ClientApSecret), State4),
    {_State6, Sent} = ?M:handle_timeout(?NOW + 20, ack, State5),
    Acks = [F || {ack, _, _, _, _, _} = F <- sent_app_frames(Sent, ServerApSecret)],
    %% 7..10, then 5 (and the client's earlier packets below).
    ?assertMatch([{ack, 10, _, 3, [{0, 0} | _], _}], Acks).

path_challenge_answered_test() ->
    %% RFC 9000 §8.2.2: a PATH_CHALLENGE gets a PATH_RESPONSE echoing its data.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Challenge = app_datagram([{path_challenge, ~"8 bytes!"}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Challenge, State),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assert(lists:member({path_response, ~"8 bytes!"}, sent_app_frames(Effects, ServerApSecret))),
    %% The datagram carrying it fills 1200 bytes (§8.2.2 MUST).
    ?assertEqual([1200], [byte_size(D) || D <- path_datagrams(sends(Effects), ServerApSecret)]).

only_the_latest_path_challenge_answered_test() ->
    %% Each answer fills a datagram, so a packet full of challenges draws one:
    %% the latest one's.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Challenges = [{path_challenge, <<N:64>>} || N <- lists:seq(1, 20)],
    {_State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Challenges, 0, ClientApSecret), State
    ),
    ?assertEqual([{path_response, <<20:64>>}], path_frames(sends(Effects), ServerApSecret)).

path_response_waits_for_the_congestion_window_test() ->
    %% On the current path the answer counts in the bytes in flight, so with
    %% the window full it waits, one at most, and goes out once an ACK makes
    %% room.
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State, Sent} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State0),
    Challenge = fun(N, S) ->
        ?M:handle_datagram(
            ?NOW, ?PEER, app_datagram([{path_challenge, <<N:64>>}], N, ClientApSecret), S
        )
    end,
    {Held1, Effects1} = Challenge(0, State),
    {Held2, Effects2} = Challenge(1, Held1),
    ?assertEqual([], path_frames(sends(Effects1) ++ sends(Effects2), ServerApSecret)),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 2, ClientApSecret),
    {_State1, Effects3} = ?M:handle_datagram(?NOW, ?PEER, Ack, Held2),
    ?assertEqual([{path_response, <<1:64>>}], path_frames(sends(Effects3), ServerApSecret)).

replayed_packet_is_discarded_test() ->
    %% RFC 9000 §12.3: a packet whose number was already processed in its
    %% space is discarded once it is unprotected, so a copy (one an attacker
    %% on the path replays, say) acts on nothing: here, its PATH_CHALLENGE
    %% gets no second PATH_RESPONSE.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Challenge = app_datagram([{path_challenge, ~"8 bytes!"}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Challenge, State),
    {_State2, Effects} = ?M:handle_datagram(?NOW + 10, ?PEER, Challenge, State1),
    ?assertNot(
        lists:member({path_response, ~"8 bytes!"}, sent_app_frames(Effects, ServerApSecret))
    ).

lost_path_response_not_resent_test() ->
    %% RFC 9000 §13.3: a PATH_RESPONSE is sent once. With a later packet
    %% acknowledged, the probe timeout finds the response's packet lost and
    %% resends the rest of it, never the response.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Challenge = app_datagram([{path_challenge, ~"8 bytes!"}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Challenge, State),
    {State2, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"later", true, ?NOW, State1),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 1, ClientApSecret),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, Ack, State2),
    {_State4, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State3),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assertNotEqual([], Frames),
    ?assertEqual([], [F || {path_response, _} = F <- Frames]).

%% =============================================================================
%% Connection migration (RFC 9000 §9)
%% =============================================================================

nat_rebinding_moves_to_new_address_test() ->
    %% RFC 9000 §9.3: a non-probing packet from a new address moves the
    %% connection there: the effects lead with {migrate, NewPeer}. The
    %% client still addresses the server's handshake id, so the server keeps
    %% addressing the client's (§9.5 MAY). The new address is challenged
    %% within three times what it sent (§8.2.1, §9.3.1), in a bare datagram
    %% since that is short of 1200 bytes, and the old path is challenged
    %% too, in a datagram filling 1200 bytes (§9.3.3, §8.2.1).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Ping = to_scid([ping], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Ping, State),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State1)),
    %% The owner hears of the move on it, before validation completes.
    ?assertEqual([{emit, self(), {peer_changed, ?PEER2}}], emits(Effects)),
    [NewPath] = path_datagrams(sends(Effects), ServerApSecret),
    ?assert(byte_size(NewPath) =< 50),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, NewPath}])),
    ?assertMatch([{path_challenge, _}], path_frames([NewPath], ServerApSecret)),
    [OldPath] = sends_to(?PEER, Effects),
    ?assertEqual(1200, byte_size(OldPath)),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, OldPath}])),
    ?assertMatch([{path_challenge, _}], path_frames([OldPath], ServerApSecret)),
    %% Until the address is validated nothing more fits its budget.
    {_State2, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"data", true, ?NOW, State1),
    ?assertEqual([], sent_stream_frames(Sent, ServerApSecret)).

address_then_mtu_validated_test() ->
    %% RFC 9000 §8.2.1: a response to a challenge whose datagram stayed under
    %% 1200 bytes validates only the address: the anti-amplification limit
    %% lifts, and a second challenge, expanded to 1200 bytes, validates the
    %% path MTU. A late response to the first one then changes nothing.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State
    ),
    [Data] = challenge_data(sends(Effects), ServerApSecret),
    Response = to_scid([{path_response, Data}], 1, ClientApSecret),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER2, Response, State1),
    [Mtu] = path_datagrams(sends(Effects2), ServerApSecret),
    ?assertEqual(1200, byte_size(Mtu)),
    [MtuData] = challenge_data([Mtu], ServerApSecret),
    {State3, Effects3} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([{path_response, Data}], 2, ClientApSecret), State2
    ),
    ?assertEqual([], path_datagrams(sends(Effects3), ServerApSecret)),
    {State4, _} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([{path_response, MtuData}], 3, ClientApSecret), State3
    ),
    {_State5, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"data", true, ?NOW, State4),
    ?assertNotEqual([], sent_stream_frames(Sent, ServerApSecret)),
    ?assertEqual([?CLIENT_SCID], lists:usort(short_header_dcids(Sent))).

expanded_challenge_validates_address_and_mtu_test() ->
    %% Moved by a full-size datagram, the server can expand its first
    %% challenge to 1200 bytes, so one response validates the path.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, padded_ping(0, ClientApSecret), State),
    [Challenge] = path_datagrams(sends(Effects), ServerApSecret),
    ?assertEqual(1200, byte_size(Challenge)),
    [Data] = challenge_data([Challenge], ServerApSecret),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([{path_response, Data}], 1, ClientApSecret), State1
    ),
    ?assertEqual([], path_datagrams(sends(Effects2), ServerApSecret)),
    ?assertEqual([], [T || {arm_timer, path, _} = T <- Effects2]),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State2)).

port_only_change_keeps_congestion_state_test() ->
    %% RFC 9000 §9.4: a change of port alone, the usual NAT rebinding, may
    %% keep the congestion controller and RTT estimate.
    {State, ClientApSecret, ServerApSecret} = grown_window(),
    Grown = ?M:cwnd(State),
    State1 = validated_move(?PEER2, State, ClientApSecret, ServerApSecret),
    ?assertEqual(Grown, ?M:cwnd(State1)).

address_change_resets_congestion_state_test() ->
    %% RFC 9000 §9.4 MUST: once a new IP address is validated, the
    %% congestion controller starts over from the initial window.
    {State, ClientApSecret, ServerApSecret} = grown_window(),
    ?assert(?M:cwnd(State) > 12000),
    State1 = validated_move(?PEER3, State, ClientApSecret, ServerApSecret),
    ?assertEqual(12000, ?M:cwnd(State1)).

probing_packet_answered_on_its_path_test() ->
    %% RFC 9000 §9.1 / §8.2.2: a probing packet from a new address moves
    %% nothing, and its PATH_CHALLENGE is answered on that path, in a
    %% datagram expanded to 1200 bytes, addressed with a client id never used
    %% toward another address (§9.5).
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 2, ClientApSecret
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    ?assertEqual({ok, ?PEER}, ?M:peername(State1)),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]),
    [Answer] = sends_to(?PEER2, Effects),
    ?assertEqual(1200, byte_size(Answer)),
    ?assertEqual([?CLIENT_SPARE], short_header_dcids([{send, Answer}])),
    ?assertEqual([{path_response, ~"probe-01"}], path_frames([Answer], ServerApSecret)),
    %% A second probe from the same address is answered with the same id.
    Probe2 = app_datagram_to(
        CID1, [{path_challenge, ~"probe-02"} | padding(1100)], 3, ClientApSecret
    ),
    {_State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER2, Probe2, State1),
    [Answer2] = sends_to(?PEER2, Effects2),
    ?assertEqual([?CLIENT_SPARE], short_header_dcids([{send, Answer2}])).

probe_answer_within_amplification_limit_test() ->
    %% RFC 9000 §8.2.2: the answer to a small probe, which three times what
    %% the address sent cannot expand to 1200 bytes, goes bare.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(CID1, [{path_challenge, ~"probe-01"}], 2, ClientApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    [Answer] = sends_to(?PEER2, Effects),
    ?assert(byte_size(Answer) =< 50),
    ?assertEqual([{path_response, ~"probe-01"}], path_frames([Answer], ServerApSecret)).

probe_without_client_id_dropped_test() ->
    %% RFC 9000 §9.5: a probe on another of the server's ids, with no spare
    %% client id to answer it with, is not answered.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 0, ClientApSecret
    ),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    ?assertEqual([], sends_to(?PEER2, Effects)).

probe_on_same_server_id_reuses_client_id_test() ->
    %% RFC 9000 §9.5 MAY: a probe still sent to the id the client used on the
    %% current path is answered with the current client id.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Probe = to_scid([{path_challenge, ~"probe-01"} | padding(1100)], 0, ClientApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    [Answer] = sends_to(?PEER2, Effects),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, Answer}])).

active_migration_uses_fresh_client_id_test() ->
    %% RFC 9000 §9.5: a client that moves to another of the server's ids is
    %% followed with another of its own, never the one used on the old path;
    %% once the new path is validated the old id is retired (§5.1.2).
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    [Challenge] = path_datagrams(sends(Effects), ServerApSecret),
    ?assertEqual([?CLIENT_SPARE], short_header_dcids([{send, Challenge}])),
    [OldPath] = sends_to(?PEER, Effects),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, OldPath}])),
    [Data] = challenge_data([Challenge], ServerApSecret),
    Response = app_datagram_to(CID1, [{path_response, Data}], 3, ClientApSecret),
    {_State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER2, Response, State1),
    ?assert(lists:member({retire_connection_id, 0}, sent_app_frames(Effects2, ServerApSecret))),
    ?assertEqual([?CLIENT_SPARE], lists:usort(short_header_dcids(Effects2))).

zero_length_client_id_migrates_test() ->
    %% A client that chose a zero-length id has only that one for every path.
    {State, Effects0, ClientApSecret, _ServerApSecret} = connect_owned_effects(
        #{peer_scid => <<>>}, #{client_scid => <<>>}
    ),
    [{register_cid, CID1}] = registers(Effects0),
    Move = app_datagram_to(CID1, [ping], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State1)).

reordered_packet_does_not_migrate_test() ->
    %% RFC 9000 §9.3: only the highest-numbered non-probing packet moves the
    %% connection, so a reordered older one from another address does not.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, to_scid([ping], 5, ClientApSecret), State),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 3, ClientApSecret), State1
    ),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]),
    ?assertEqual({ok, ?PEER}, ?M:peername(State2)).

no_migration_before_confirmation_test() ->
    %% RFC 9000 §9: a client MUST NOT migrate before the handshake is
    %% confirmed, and a 1-RTT packet from another address then moves nothing.
    #{state1 := State1, client_ap_secret := ClientApSecret} = connect(),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State1
    ),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]),
    ?assertEqual({ok, ?PEER}, ?M:peername(State2)).

held_packet_from_another_address_dropped_test() ->
    %% A 1-RTT packet held across the handshake (RFC 9001 §5.7) was sent
    %% before the client could confirm it, when it MUST NOT migrate (RFC 9000
    %% §9): one from another address is dropped rather than held, so the
    %% handshake's completion neither processes it nor moves the connection.
    {State1, Finished, ClientApSecret, _ServerApSecret} = handshaking_owned(),
    Early = to_scid([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER2, Early, State1),
    {State3, Effects} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([{emit, self(), {connected, expected_info()}}], emits(Effects)),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]).

released_held_packet_does_not_migrate_test() ->
    %% A held packet came from the handshake's address and is processed as
    %% received there, even when the datagram completing the handshake comes
    %% from elsewhere, so its release never moves the connection.
    {State1, Finished, ClientApSecret, _ServerApSecret} = handshaking_owned(),
    Early = to_scid([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Early, State1),
    {State3, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Finished, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertMatch(
        [
            {emit, _, {connected, _}},
            {emit, _, {stream_data, 0, _, _}}
        ],
        emits(Effects)
    ),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]),
    ?assertEqual({ok, ?PEER}, ?M:peername(State3)).

coalesced_packet_from_another_address_dropped_test() ->
    %% So is a 1-RTT packet coalesced behind the Finished from another
    %% address: the client sent it before seeing HANDSHAKE_DONE.
    {State1, Finished, ClientApSecret, _ServerApSecret} = handshaking_owned(),
    App = to_scid([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, <<Finished/binary, App/binary>>, State1
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {connected, expected_info()}}], emits(Effects)),
    ?assertEqual({ok, ?PEER}, ?M:peername(State2)).

path_validation_interval_takes_the_peer_max_ack_delay_test() ->
    %% The interval between challenges is at least the new path's probe
    %% timeout from the initial RTT (RFC 9000 §8.2.4), padded with the peer's
    %% max_ack_delay: 333 + 664 + 1000 = 1997 ms. A 10 ms RTT sample first
    %% keeps the current path's own probe timeout (1030 ms) below it, so a
    %% default padding would challenge again by 1100 ms.
    {State, ClientApSecret, ServerApSecret, CID1} =
        connected_with_client_spare(#{transport_params => [{max_ack_delay, 1000}]}),
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"a", false, ?NOW, State),
    Ack = [{ack, largest_app_pn(Sent, ServerApSecret), 0, 0, [], undefined}],
    {State2, _} = ?M:handle_datagram(
        ?NOW + 10, ?PEER, app_datagram(Ack, 3, ClientApSecret), State1
    ),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 4, ClientApSecret),
    {State3, Effects3} = ?M:handle_datagram(?NOW + 10, ?PEER2, Move, State2),
    [_First] = challenge_data(sends(Effects3), ServerApSecret),
    {_State4, Effects4} = ?M:handle_timeout(?NOW + 10 + 1100, path, State3),
    ?assertEqual([], challenge_data(sends(Effects4), ServerApSecret)).

failed_validation_returns_to_old_path_test() ->
    %% RFC 9000 §8.2.4 / §9.3.2: the new path is challenged again each
    %% interval with fresh data, and when the validation gives up the
    %% connection returns to the last validated path. The client id it used
    %% toward the failed path is kept for that address, not retired: a client
    %% that really moved there no longer reads the old path, so a retirement
    %% sent there would never bring a replacement.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    [First] = challenge_data(sends(Effects1), ServerApSecret),
    {State2, Effects2} = ?M:handle_timeout(?RECHALLENGE_AT, path, State1),
    [Second] = challenge_data(sends(Effects2), ServerApSecret),
    ?assertNotEqual(First, Second),
    {Reverted, Effects} = ?M:handle_timeout(?ABANDON_AT, path, State2),
    ?assertMatch([{migrate, ?PEER} | _], Effects),
    ?assertEqual({ok, ?PEER}, ?M:peername(Reverted)),
    %% The owner hears of the return to the old address too.
    ?assertEqual([{emit, self(), {peer_changed, ?PEER}}], emits(Effects)),
    ?assertNot(lists:member({retire_connection_id, 1}, sent_app_frames(Effects, ServerApSecret))),
    %% The client's next packet from the failed address moves the connection
    %% back there, addressed with the id kept for it.
    Again = app_datagram_to(CID1, [ping], 3, ClientApSecret),
    {Back, BackEffects} = ?M:handle_datagram(?ABANDON_AT, ?PEER2, Again, Reverted),
    ?assertMatch([{migrate, ?PEER2} | _], BackEffects),
    ?assertEqual({ok, ?PEER2}, ?M:peername(Back)),
    ?assertEqual([?CLIENT_SPARE], lists:usort(short_header_dcids(BackEffects))).

challenge_after_a_small_datagram_leaves_room_to_retry_test() ->
    %% RFC 9000 §8.1, §8.2.1: a challenge the anti-amplification limit keeps
    %% under 1200 bytes goes bare rather than spending the whole budget on
    %% padding that cannot validate the path MTU anyway, so a lost one can
    %% still be sent again from what the client's packet allowed.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State
    ),
    [First] = path_datagrams(sends(Effects1), ServerApSecret),
    ?assert(byte_size(First) =< 50),
    {_State2, Effects2} = ?M:handle_timeout(?RECHALLENGE_AT, path, State1),
    ?assertMatch([_], challenge_data(sends(Effects2), ServerApSecret)).

data_leaves_room_for_challenges_test() ->
    %% RFC 9000 §8.1: data waiting on a path still being validated spends
    %% the anti-amplification budget only down to what the validation's
    %% remaining challenges need. A client that stops receiving stops
    %% sending, so data spending all of it would leave a lost challenge no
    %% retry.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, padded_ping(0, ClientApSecret), State),
    {State2, Sent} = ?M:handle_send(
        self(), make_ref(), 0, binary:copy(~"x", 100000), false, ?NOW, State1
    ),
    ?assertNotEqual([], sent_stream_frames(Sent, ServerApSecret)),
    {State3, Effects3} = ?M:handle_timeout(?RECHALLENGE_AT, path, State2),
    ?assertMatch([_], challenge_data(sends(Effects3), ServerApSecret)),
    {_State4, Effects4} = ?M:handle_timeout(?RECHALLENGE_AT + 1100, path, State3),
    ?assertMatch([_], challenge_data(sends(Effects4), ServerApSecret)).

stranded_client_is_challenged_on_probe_timeout_test() ->
    %% A validation given up under loss returns to the old path, but a
    %% client that really moved and only receives sends nothing more from
    %% its new address. A probe timeout challenges that address too: the
    %% client must acknowledge the challenge, a non-probing packet that
    %% moves the connection back (RFC 9000 §9.3). Back there, the address is
    %% no longer one to rescue.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    {State2, _} = ?M:handle_timeout(?RECHALLENGE_AT, path, State1),
    {Reverted, _} = ?M:handle_timeout(?ABANDON_AT, path, State2),
    ?assertEqual({ok, ?PEER}, ?M:peername(Reverted)),
    {Probed, Effects} = ?M:handle_timeout(?ABANDON_AT + 1000, pto, Reverted),
    ?assertMatch([_], challenge_data(sends_to(?PEER2, Effects), ServerApSecret)),
    Ack = app_datagram_to(CID1, [{ack, 0, 0, 0, [], undefined}], 3, ClientApSecret),
    {Back, BackEffects} = ?M:handle_datagram(?ABANDON_AT + 1000, ?PEER2, Ack, Probed),
    ?assertMatch([{migrate, ?PEER2} | _], BackEffects),
    {_Later, LaterEffects} = ?M:handle_timeout(?ABANDON_AT + 3000, pto, Back),
    ?assertEqual([], [S || {send_to, _, _} = S <- LaterEffects]).

expanded_challenges_leave_room_for_a_stranded_client_test() ->
    %% Challenges filling 1200-byte datagrams spend the anti-amplification
    %% budget only down to what the challenges after them need (RFC 9000
    %% §8.1): the last one of a validation goes bare, and the address it
    %% leaves can still be challenged once the validation fails.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    %% Three times this is room for three expanded challenges and the ACK
    %% sent beside them, but not for a bare challenge more.
    Move = app_datagram_to(CID1, [ping | padding(1188)], 2, ClientApSecret),
    ?assertEqual(1215, byte_size(Move)),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    {State2, Effects2} = ?M:handle_timeout(?RECHALLENGE_AT, path, State1),
    {State3, Effects3} = ?M:handle_timeout(?RECHALLENGE_AT + 1100, path, State2),
    Sizes = [
        byte_size(D)
     || D <- path_datagrams(sends(Effects1 ++ Effects2 ++ Effects3), ServerApSecret)
    ],
    ?assertMatch([1200, 1200, Bare] when Bare =< 50, Sizes),
    {Reverted, _} = ?M:handle_timeout(?ABANDON_AT, path, State3),
    {_Probed, Effects} = ?M:handle_timeout(?ABANDON_AT + 1000, pto, Reverted),
    ?assertMatch([_], challenge_data(sends_to(?PEER2, Effects), ServerApSecret)).

return_to_validated_path_retires_left_id_test() ->
    %% RFC 9000 §9.3: a client back on the last validated path left the new
    %% one, whose client id is retired (§5.1.2). The client repeating the
    %% retired id's NEW_CONNECTION_ID does not bring it back: a further id
    %% stays within the limit of two.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Move = app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    {Returned, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, to_scid([ping], 3, ClientApSecret), State1
    ),
    ?assertEqual({ok, ?PEER}, ?M:peername(Returned)),
    ?assert(lists:member({retire_connection_id, 1}, sent_app_frames(Effects, ServerApSecret))),
    Repeat = {new_connection_id, 1, 0, ?CLIENT_SPARE, <<1:128>>},
    Next = {new_connection_id, 2, 0, <<22:64>>, <<2:128>>},
    {State2, _} = ?M:handle_datagram(
        ?NOW, ?PEER, to_scid([Repeat, Next], 4, ClientApSecret), Returned
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    %% Nor does it after a Retire Prior To that leaves its number standing
    %% (one at it, here), which retires the id in use and moves to the next.
    Later = {new_connection_id, 3, 1, <<23:64>>, <<3:128>>},
    {State3, Effects3} = ?M:handle_datagram(
        ?NOW, ?PEER, to_scid([Later, Repeat], 5, ClientApSecret), State2
    ),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([<<22:64>>], lists:usort(short_header_dcids(Effects3))).

failed_validation_replaces_earlier_probe_path_test() ->
    %% The failed path takes over from an address the client probed from
    %% before. Here every path shares the client's only id (RFC 9000 §9.5
    %% MAY, a NAT rebinding), which stays in use, so nothing is retired, and
    %% the client's next packet from the failed address moves the connection
    %% back there.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Probe = to_scid([{path_challenge, ~"probe-01"} | padding(1100)], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER3, Probe, State),
    {State2, _} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping | padding(1100)], 1, ClientApSecret), State1
    ),
    {Reverted, Effects} = ?M:handle_timeout(?ABANDON_AT, path, State2),
    ?assertEqual({ok, ?PEER}, ?M:peername(Reverted)),
    ?assertEqual(
        [], [F || {retire_connection_id, _} = F <- sent_app_frames(Effects, ServerApSecret)]
    ),
    {Back, _} = ?M:handle_datagram(
        ?ABANDON_AT, ?PEER2, to_scid([ping], 2, ClientApSecret), Reverted
    ),
    ?assertEqual({ok, ?PEER2}, ?M:peername(Back)).

amplification_blocked_ack_arms_no_timer_test() ->
    %% A due ACK the unvalidated new address cannot take yet waits for the
    %% client to send more (RFC 9000 §8.1), and no ACK or probe timeout is
    %% armed meanwhile (RFC 9002 §6.2.2.1): one already due would fire again
    %% at once, starving the path validation's own timer. The next datagram
    %% from the client lets the ACK out. The first packet's ACK rides with
    %% the challenge; the second's finds the budget spent.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State0, Effects0} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State
    ),
    ?assertNotEqual([], [F || {ack, _, _, _, _, _} = F <- sent_app_frames(Effects0, ServerApSecret)]),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 1, ClientApSecret), State0
    ),
    [AckAt] = [At || {arm_timer, ack, At} <- Effects1],
    {State2, Effects2} = ?M:handle_timeout(AckAt, ack, State1),
    ?assertEqual([], sends(Effects2)),
    ?assertMatch([{arm_timer, path, _}], [T || {arm_timer, _, _} = T <- Effects2]),
    {_State3, Effects3} = ?M:handle_datagram(
        AckAt, ?PEER2, to_scid([ping | padding(200)], 2, ClientApSecret), State2
    ),
    ?assertNotEqual([], sends(Effects3)),
    ?assertNotEqual([], [F || {ack, _, _, _, _, _} = F <- sent_app_frames(Effects3, ServerApSecret)]).

%% The same while the congestion window is full, and nothing of the held back
%% data is built any more: a client that moves with too few bytes for an ACK
%% there, and says no more, leaves no timer due at once, again and again. The
%% connection ends at its idle timeout.
moved_with_a_full_window_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Request = to_scid([{stream, 0, 0, ~"r", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {State2, _} = send_final(0, binary:copy(~"x", 100000), ?NOW, State1),
    Silent = lists:foldl(
        fun(PN, S) ->
            {S1, Effects} = ?M:handle_datagram(
                ?NOW, ?PEER2, to_scid([ping], PN, ClientApSecret), S
            ),
            %% Neither a probe (RFC 9002 §6.2.2.1) nor the delayed ACK.
            ?assertMatch([{path, _}], timers(Effects)),
            S1
        end,
        State2,
        [1, 2]
    ),
    ?assertEqual(closed, fire_timers(100, {path, ?NOW}, Silent)).

timers(Effects) ->
    [{Kind, At} || {arm_timer, Kind, At} <- Effects].

%% Fire a silent client's timers as they come due, `Left` at most: the phase
%% the connection is in then.
fire_timers(Left, {Kind, At}, State) ->
    case ?M:handle_timeout(At, Kind, State) of
        {State1, Effects} when Left > 0 ->
            case timers(Effects) of
                [Next] -> fire_timers(Left - 1, Next, State1);
                [] -> ?M:phase(State1)
            end;
        {State1, _} ->
            ?M:phase(State1)
    end.

return_to_validated_path_skips_validation_test() ->
    %% RFC 9000 §9.3: back on the last validated path the connection skips
    %% validation, sending at once without an anti-amplification limit.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, to_scid([ping], 1, ClientApSecret), State1),
    ?assertMatch([{migrate, ?PEER}, {emit, _, {peer_changed, ?PEER}} | _], Effects),
    ?assertEqual([], challenge_data(sends(Effects), ServerApSecret)),
    {_State3, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"data", true, ?NOW, State2),
    ?assertNotEqual([], sent_stream_frames(Sent, ServerApSecret)).

peer_changed_precedes_stream_events_test() ->
    %% A request on the packet that moved the connection comes from the new
    %% address: the owner hears of the move before the stream's events.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Request = to_scid([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Request, State),
    ?assertMatch(
        [{emit, _, {peer_changed, ?PEER2}}, {emit, _, {stream_data, 0, _, _}}], emits(Effects)
    ).

migration_without_owner_emits_nothing_test() ->
    %% With no owner installed yet, the move is the shell's alone; the owner
    %% reads the current address with peername/1 once installed.
    #{
        state1 := State1,
        client_hs_secret := ClientHsSecret,
        cf_framed := ClientFinished,
        client_ap_secret := ClientApSecret,
        aead := Aead
    } = connect(),
    Finished = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Finished, State1),
    {State3, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State2
    ),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    ?assertEqual([], emits(Effects)),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State3)).

failed_validation_without_validated_path_closes_test() ->
    %% RFC 9000 §9.3.2 MUST: with no validated path left to return to (the
    %% client retired the id used on the old one), a failed validation
    %% closes the connection silently.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_client_spare(),
    Move = app_datagram_to(CID1, [ping], 2, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    Retire = app_datagram_to(
        CID1, [{new_connection_id, 2, 1, <<22:64>>, <<2:128>>}], 3, ClientApSecret
    ),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER2, Retire, State1),
    {Closed, Effects} = ?M:handle_timeout(?ABANDON_AT, path, State2),
    ?assertEqual(closed, ?M:phase(Closed)),
    ?assertEqual([], sends(Effects) ++ [S || {send_to, _, _} = S <- Effects]),
    ?assertEqual([{emit, self(), {closed, {local, no_viable_path}}}], emits(Effects)).

move_on_from_unvalidated_path_test() ->
    %% Moving on while a path is still being validated abandons that
    %% validation; the last validated path stays the one to return to.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER3, to_scid([ping], 1, ClientApSecret), State1
    ),
    ?assertMatch([{migrate, ?PEER3} | _], Effects2),
    ?assertEqual([], sends_to(?PEER, Effects2)),
    {Reverted, Effects} = ?M:handle_timeout(?ABANDON_AT, path, State2),
    ?assertMatch([{migrate, ?PEER} | _], Effects),
    ?assertEqual({ok, ?PEER}, ?M:peername(Reverted)).

challenge_from_old_path_answered_there_test() ->
    %% RFC 9000 §8.2.2: while the new path is validated, a PATH_CHALLENGE
    %% from the old one is answered on the old one, with the client id used
    %% there.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER2, app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret), State
    ),
    Probe = to_scid([{path_challenge, ~"old-path"} | padding(1100)], 3, ClientApSecret),
    {_State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Probe, State1),
    [Answer] = sends_to(?PEER, Effects),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, Answer}])),
    ?assertEqual([{path_response, ~"old-path"}], path_frames([Answer], ServerApSecret)).

unknown_path_response_ignored_test() ->
    %% RFC 9000 §19.18 MAY close on a PATH_RESPONSE matching no challenge;
    %% the server ignores it, during a validation or without one.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Stray = {path_response, ~"unknown!"},
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, to_scid([Stray], 0, ClientApSecret), State),
    ?assertEqual(connected, ?M:phase(State1)),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER2, to_scid([ping], 1, ClientApSecret), State1),
    {State3, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([Stray], 2, ClientApSecret), State2
    ),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([], path_datagrams(sends(Effects), ServerApSecret)).

client_retire_prior_to_while_probing_test() ->
    %% A Retire Prior To covering the id the server addresses moves it to an
    %% id no other path uses: the one kept for a probing address is skipped.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 2, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    New = {new_connection_id, 2, 1, <<22:64>>, <<2:128>>},
    {_State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, to_scid([New], 3, ClientApSecret), State1),
    ?assert(lists:member({retire_connection_id, 0}, sent_app_frames(Effects, ServerApSecret))),
    ?assertEqual([<<22:64>>], lists:usort(short_header_dcids(Effects))).

client_retires_probing_id_test() ->
    %% A probing address whose client id the client retires in the same
    %% packet is no longer answered (RFC 9000 §5.1.2: the id MUST NOT be
    %% used again).
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_client_spare(),
    Frames = [
        {path_challenge, ~"probe-01"},
        {new_connection_id, 2, 2, <<22:64>>, <<2:128>>}
        | padding(1100)
    ],
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, app_datagram_to(CID1, Frames, 2, ClientApSecret), State
    ),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertEqual([], sends_to(?PEER2, Effects)).

challenge_retransmit_blocked_by_amplification_limit_test() ->
    %% A challenge that would exceed what the unvalidated address allows is
    %% not sent, and the validation carries on: a response to the first
    %% challenge still validates the address. Three times a bare PING is
    %% room for two bare challenges, not a third.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER2, to_scid([ping], 0, ClientApSecret), State
    ),
    [Data] = challenge_data(sends(Effects1), ServerApSecret),
    {State2a, Effects2a} = ?M:handle_timeout(?RECHALLENGE_AT, path, State1),
    ?assertMatch([_], challenge_data(sends(Effects2a), ServerApSecret)),
    {State2, Effects2} = ?M:handle_timeout(?RECHALLENGE_AT + 1100, path, State2a),
    ?assertEqual([], challenge_data(sends(Effects2), ServerApSecret)),
    Response = to_scid([{path_response, Data}], 1, ClientApSecret),
    {_State3, Effects3} = ?M:handle_datagram(?RECHALLENGE_AT, ?PEER2, Response, State2),
    ?assertEqual([1200], [byte_size(D) || D <- path_datagrams(sends(Effects3), ServerApSecret)]).

switched_server_id_then_rebinding_test() ->
    %% The client may switch to another of the server's ids on its current
    %% path (RFC 9000 §5.1.2); a rebinding still sent to that id is then the
    %% NAT kind, followed with the current client id (§9.5 MAY). A reordered
    %% older packet on the old id does not switch the path's id back.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_spare(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram_to(CID1, [ping], 5, ClientApSecret), State
    ),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, to_scid([ping], 3, ClientApSecret), State1),
    Move = app_datagram_to(CID1, [ping], 6, ClientApSecret),
    {State3, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Move, State2),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State3)),
    ?assertEqual([?CLIENT_SCID], lists:usort(short_header_dcids(Effects))).

no_client_id_for_new_server_id_stays_test() ->
    %% RFC 9000 §9.3 / §9.5: a client that moves to another of the server's
    %% ids without giving the server a spare id of its own cannot be
    %% followed; the connection stays where it is.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_spare(),
    Move = app_datagram_to(CID1, [ping], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Move, State),
    ?assertEqual([], [M || {migrate, _} = M <- Effects]),
    ?assertEqual({ok, ?PEER}, ?M:peername(State1)).

nat_rebinding_prefers_fresh_client_id_test() ->
    %% With a spare client id at hand, the server addresses a rebound client
    %% with it rather than reuse the old path's (RFC 9000 §9.5).
    {State, ClientApSecret, ServerApSecret, _CID1} = connected_with_client_spare(),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER2, padded_ping(2, ClientApSecret), State),
    [Challenge] = path_datagrams(sends(Effects), ServerApSecret),
    ?assertEqual([?CLIENT_SPARE], short_header_dcids([{send, Challenge}])).

move_to_probed_address_test() ->
    %% A client that probed an address and then moves there is addressed
    %% with the id its probes were answered with, and what it sent while
    %% probing counts toward what may be sent there (RFC 9000 §8.1).
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 2, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    Move = app_datagram_to(CID1, [ping], 3, ClientApSecret),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER2, Move, State1),
    ?assertMatch([{migrate, ?PEER2} | _], Effects),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State2)),
    [Challenge] = path_datagrams(sends(Effects), ServerApSecret),
    ?assertEqual([?CLIENT_SPARE], short_header_dcids([{send, Challenge}])),
    ?assertEqual(1200, byte_size(Challenge)).

new_probing_address_takes_over_test() ->
    %% A probe from yet another address takes over from the last probing
    %% one, whose client id is retired (RFC 9000 §5.1.2).
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    Probe = app_datagram_to(
        CID1, [{path_challenge, ~"probe-01"} | padding(1100)], 2, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, Probe, State),
    Probe3 = to_scid([{path_challenge, ~"probe-03"} | padding(1100)], 3, ClientApSecret),
    {_State2, Effects} = ?M:handle_datagram(?NOW, ?PEER3, Probe3, State1),
    [Answer] = sends_to(?PEER3, Effects),
    ?assertEqual([?CLIENT_SCID], short_header_dcids([{send, Answer}])),
    ?assert(lists:member({retire_connection_id, 1}, sent_app_frames(Effects, ServerApSecret))).

probe_during_validation_without_client_id_dropped_test() ->
    %% While the new path is validated, the ids in use toward the new and the
    %% old path are both taken, so a probe from a third address on another
    %% server id than the new path's has no id to be answered with.
    {State, ClientApSecret, _ServerApSecret, CID1} = connected_with_client_spare(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER2, app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret), State
    ),
    Probe = to_scid([{path_challenge, ~"probe-03"} | padding(1100)], 3, ClientApSecret),
    {_State2, Effects} = ?M:handle_datagram(?NOW, ?PEER3, Probe, State1),
    ?assertEqual([], sends_to(?PEER3, Effects)).

response_on_old_path_validates_new_one_test() ->
    %% RFC 9000 §8.2.3: a PATH_RESPONSE received on any path validates the
    %% path its challenge was sent on; one from the old path is a probing
    %% packet there and moves nothing.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER2, padded_ping(0, ClientApSecret), State),
    [Data] = challenge_data(sends(Effects1), ServerApSecret),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER, to_scid([{path_response, Data}], 1, ClientApSecret), State1
    ),
    ?assertEqual([], [M || {migrate, _} = M <- Effects2]),
    ?assertEqual({ok, ?PEER2}, ?M:peername(State2)),
    ?assertEqual([], [T || {arm_timer, path, _} = T <- Effects2]).

validated_after_old_path_id_retired_test() ->
    %% A validation that completes after the client retired the old path's
    %% id has no old path left to release.
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_client_spare(),
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER2, app_datagram_to(CID1, [ping | padding(1100)], 2, ClientApSecret), State
    ),
    [Data] = challenge_data(sends(Effects1), ServerApSecret),
    Frames = [{new_connection_id, 2, 1, <<22:64>>, <<2:128>>}, {path_response, Data}],
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER2, app_datagram_to(CID1, Frames, 3, ClientApSecret), State1
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], [T || {arm_timer, path, _} = T <- Effects2]),
    ?assertEqual([?CLIENT_SPARE], lists:usort(short_header_dcids(Effects2))).

lost_path_challenge_not_resent_test() ->
    %% RFC 9000 §13.3: a lost PATH_CHALLENGE is not resent as it was; the
    %% validation timer sends a new one.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER2, padded_ping(0, ClientApSecret), State),
    {State2, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"later", true, ?NOW, State1),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = to_scid([{ack, Largest, 0, 0, [], undefined}], 1, ClientApSecret),
    {State3, AckEffects} = ?M:handle_datagram(?NOW, ?PEER2, Ack, State2),
    {_State4, PtoEffects} = ?M:handle_timeout(?NOW + 5000, pto, State3),
    ?assertEqual([], challenge_data(sends(AckEffects) ++ sends(PtoEffects), ServerApSecret)).

path_timer_without_validation_test() ->
    %% A path timer that outlived its validation only re-arms the timer. A
    %% closing connection it ends.
    {State, ClientApSecret} = connected_with_owner(),
    {State1, Effects} = ?M:handle_timeout(?NOW, path, State),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertMatch([{arm_timer, _, _}], [T || {arm_timer, _, _} = T <- Effects]),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ClientApSecret),
    {Draining, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State1),
    {Closed, AtDraining} = ?M:handle_timeout(?NOW, path, Draining),
    ?assertEqual({closed, []}, {?M:phase(Closed), AtDraining}).

retransmit_of_several_lost_packets_fits_datagrams_test() ->
    %% RFC 9000 §14: every datagram stays within 1200 bytes. Losing several
    %% full packets queues all their STREAM frames for retransmission; they go
    %% out over as many datagrams as they need, never one oversized one, and
    %% every lost byte is sent again.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 5000),
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, Payload, true, ?NOW, State),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 0, ClientApSecret),
    {State2, AckEffects} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    {_State3, PtoEffects} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    Resent = sends(AckEffects) ++ sends(PtoEffects),
    ?assertEqual([], [byte_size(D) || D <- Resent, byte_size(D) > 1200]),
    LastFrames = sent_stream_frames(Sent, ServerApSecret),
    LostBytes = lists:sum([byte_size(Data) || {stream, 0, _, Data, _} <- lists:droplast(LastFrames)]),
    ResentFrames =
        sent_stream_frames(AckEffects, ServerApSecret) ++
            sent_stream_frames(PtoEffects, ServerApSecret),
    ?assertEqual(
        LostBytes, lists:sum([byte_size(Data) || {stream, 0, _, Data, _} <- ResentFrames])
    ).

fit_frames_splits_crypto_test() ->
    %% A CRYPTO frame past the room splits at an offset: the head fills the
    %% room exactly and the tail carries on from where it stops.
    Data = binary:copy(~"c", 500),
    {[{crypto, 100, Head}], [{crypto, Next, Tail}]} = ?M:fit_frames([{crypto, 100, Data}], 200),
    ?assertEqual(200, iolist_size(roadrunner_quic_frame:encode({crypto, 100, Head}))),
    ?assertEqual(100 + byte_size(Head), Next),
    ?assertEqual(Data, <<Head/binary, Tail/binary>>).

fit_frames_keeps_what_does_not_fit_test() ->
    %% A frame that cannot be split, or a STREAM / CRYPTO frame with no room
    %% for a data byte, waits whole for the next packet, as does all after it.
    Token = {new_token, binary:copy(~"t", 50)},
    Ping = ping,
    ?assertEqual({[Ping], [Token, Ping]}, ?M:fit_frames([Ping, Token, Ping], 20)),
    ?assertEqual({[], [{crypto, 0, ~"abc"}]}, ?M:fit_frames([{crypto, 0, ~"abc"}], 3)),
    ?assertEqual(
        {[], [{stream, 0, 0, ~"abc", true}]}, ?M:fit_frames([{stream, 0, 0, ~"abc", true}], 3)
    ).

pto_deadline_not_pushed_back_by_peer_packets_test() ->
    %% RFC 9002 §6.2.1: the probe timeout counts from the last ack-eliciting
    %% packet sent. Peer PINGs arriving later (no RTT sample, nothing acked)
    %% re-arm the timer at the same deadline rather than one counted from
    %% their arrival. Two of them make the ACK due at once, so no delayed-ACK
    %% deadline comes before the probe.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"data", false, ?NOW, State),
    [{arm_timer, pto, Deadline}] = [T || {arm_timer, _, _} = T <- Sent],
    {State2, _} = ?M:handle_datagram(
        ?NOW + 100, ?PEER, app_datagram([ping], 0, ClientApSecret), State1
    ),
    {_State3, Effects} = ?M:handle_datagram(
        ?NOW + 100, ?PEER, app_datagram([ping], 1, ClientApSecret), State2
    ),
    ?assertEqual([{arm_timer, pto, Deadline}], [T || {arm_timer, _, _} = T <- Effects]).

%% RFC 9002 §6.2.4: a probe timeout that finds nothing lost probes with the
%% oldest unacknowledged data rather than a PING, so a lost tail is already
%% on its way again instead of waiting for the ACK a PING would draw.
pto_probe_carries_unacked_tail_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    AckDone = app_datagram([{ack, 0, 0, 0, [], undefined}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, AckDone, State),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"tail", true, ?NOW, State1),
    {_State3, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assert(lists:member({stream, 0, 0, ~"tail", true}, Frames)),
    ?assertNot(lists:member(ping, Frames)).

pto_probe_without_data_pings_as_well_test() ->
    %% A client that has the frame already may not acknowledge a packet that
    %% only repeats it, as Chrome does not for a NEW_CONNECTION_ID, and every
    %% probe would hold the same one. A PING in it draws the ACK.
    {State, Effects, ClientApSecret, ServerApSecret} = connect_owned_effects(#{}, #{}),
    [{new_connection_id, 1, 0, CID1, _Token}] = new_cids(Effects, ServerApSecret),
    Largest = largest_app_pn(Effects, ServerApSecret),
    Retire = app_datagram_to(
        CID1,
        [{ack, Largest, 0, Largest, [], undefined}, {retire_connection_id, 0}],
        0,
        ClientApSecret
    ),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Retire, State),
    [Issued] = new_cids(Effects1, ServerApSecret),
    [ProbeAt] = [At || {arm_timer, pto, At} <- Effects1],
    {State2, Effects2} = ?M:handle_timeout(ProbeAt, pto, State1),
    ?assertEqual([ping, Issued], sent_app_frames(Effects2, ServerApSecret)),
    [ProbeAt2] = [At || {arm_timer, pto, At} <- Effects2],
    {State3, Effects3} = ?M:handle_timeout(ProbeAt2, pto, State2),
    ?assertEqual([ping, Issued], sent_app_frames(Effects3, ServerApSecret)),
    %% With the first packet acknowledged the oldest one is a probe, which is
    %% repeated with the one PING it has.
    First = largest_app_pn(Effects1, ServerApSecret),
    {State4, Effects4} = ?M:handle_datagram(
        ProbeAt2,
        ?PEER,
        app_datagram_to(CID1, [{ack, First, 0, First, [], undefined}], 1, ClientApSecret),
        State3
    ),
    [ProbeAt3] = [At || {arm_timer, pto, At} <- Effects4],
    {_, Effects5} = ?M:handle_timeout(ProbeAt3, pto, State4),
    ?assertEqual([ping, Issued], sent_app_frames(Effects5, ServerApSecret)).

%% With only data that must not be resent in flight (a PATH_RESPONSE, sent
%% once, RFC 9000 §13.3), the probe falls back to a PING.
pto_probe_pings_when_nothing_to_resend_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    AckDone = app_datagram([{ack, 0, 0, 0, [], undefined}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, AckDone, State),
    Challenge = app_datagram([{path_challenge, ~"8 bytes!"}], 1, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Challenge, State1),
    {_State3, Effects} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assert(lists:member(ping, Frames)),
    ?assertEqual([], [F || {path_response, _} = F <- Frames]).

pto_probe_ack_recovers_a_lost_tail_test() ->
    %% The last packet of a response is lost. The probe draws an ACK of the
    %% probe alone, which shows the older packet lost, and it is sent again.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"tail", true, ?NOW, State),
    {State2, Probe} = ?M:handle_timeout(?NOW + 5000, pto, State1),
    ProbePN = largest_app_pn(Probe, ServerApSecret),
    Ack = app_datagram([{ack, ProbePN, 0, 0, [], undefined}], 0, ClientApSecret),
    {_State3, Effects} = ?M:handle_datagram(?NOW + 5010, ?PEER, Ack, State2),
    ?assertEqual([{stream, 0, 0, ~"tail", true}], sent_stream_frames(Effects, ServerApSecret)).

amplification_limit_caps_first_flight_test() ->
    %% A large certificate chain makes the server flight exceed 3x the
    %% client's 1200-byte Initial, so the send pass stops before sending it
    %% all (the connection stays handshaking until more client bytes lift
    %% the limit).
    {State0, Ctx} = new_conn([binary:copy(<<0>>, 6000)]),
    {Datagram, _CHFramed} = client_hello_datagram(Ctx),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State0),
    ?assertEqual(handshaking, ?M:phase(State1)),
    ?assert(lists:sum([byte_size(D) || D <- sends(Effects)]) =< 3 * 1200).

idle_timeout_closes_test() ->
    %% A fired idle timer silently closes the connection (RFC 9000 §10.1, no
    %% CONNECTION_CLOSE) and surfaces {closed, {local, idle_timeout}}.
    {State, _ApSecret} = connected_with_owner(),
    {State1, Effects} = ?M:handle_timeout(?NOW + ?IDLE_TIMEOUT, idle, State),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, idle_timeout}}}], emits(Effects)),
    ?assertEqual([], sends(Effects)).

idle_timeout_waits_three_ptos_test() ->
    %% A negotiated idle timeout shorter than three PTOs is stretched to them
    %% (RFC 9000 §10.1): the timer firing at the short deadline re-arms it at
    %% the third PTO instead of closing, and the connection closes there.
    {State, _Ctx} = new_conn([], #{
        transport_params => roadrunner_quic_transport_params:set(
            max_idle_timeout, 1, transport_params()
        )
    }),
    {State1, Effects} = ?M:handle_timeout(?NOW + 1, idle, State),
    ?assertNotEqual(closed, ?M:phase(State1)),
    [{arm_timer, idle, Floor}] = Effects,
    ?assert(Floor > ?NOW + 1),
    {State2, _} = ?M:handle_timeout(Floor, idle, State1),
    ?assertEqual(closed, ?M:phase(State2)).

idle_floor_ignores_pto_backoff_test() ->
    %% The three-PTO floor uses the PTO before backoff (RFC 9000 §10.1): a
    %% peer gone silent while data is in flight backs the PTO off with every
    %% probe, but the connection still closes at its idle timeout.
    {State, _ServerApSecret} = connected_for_send(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"unacked", false, ?NOW, State),
    State2 = lists:foldl(
        fun(N, S) ->
            {S1, _} = ?M:handle_timeout(?NOW + N * 1000, pto, S),
            S1
        end,
        State1,
        lists:seq(1, 12)
    ),
    {State3, _} = ?M:handle_timeout(?NOW + ?IDLE_TIMEOUT, idle, State2),
    ?assertEqual(closed, ?M:phase(State3)).

peer_max_ack_delay_pads_the_probe_timeout_test() ->
    %% The application space pads its probe timeout with the peer's
    %% advertised max_ack_delay (RFC 9002 §6.2.1), not the 25 ms default.
    Default = pto_after_samples(#{}, 0),
    Padded = pto_after_samples(#{transport_params => [{max_ack_delay, 1000}]}, 0),
    ?assertEqual(975, Padded - Default).

peer_ack_delay_exponent_decodes_ack_delays_test() ->
    %% The ACK Delay field is scaled by the peer's ack_delay_exponent (RFC
    %% 9000 §19.3): 1000 at exponent 3 is 8 ms, taken off the second, 200 ms
    %% sample (192: smoothed RTT 111, variance 60, PTO 376); at exponent 20
    %% it is capped at max_ack_delay's 25 ms (175: 109 and 56, PTO 358).
    Scaled = pto_after_samples(#{}, 1000),
    Huge = pto_after_samples(#{transport_params => [{ack_delay_exponent, 20}]}, 1000),
    ?assertEqual(18, Scaled - Huge).

%% The probe timeout armed after two 1-RTT RTT samples, of 100 ms and then
%% 200 ms, each ACK carrying `DelayField`, on a connection whose ClientHello
%% takes `HelloOpts`.
pto_after_samples(HelloOpts, DelayField) ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(#{}, HelloOpts),
    {State1, Sent1} = ?M:handle_send(self(), make_ref(), 0, ~"a", false, ?NOW, State0),
    Ack1 = [{ack, largest_app_pn(Sent1, ServerApSecret), DelayField, 0, [], undefined}],
    {State2, _} = ?M:handle_datagram(
        ?NOW + 100, ?PEER, app_datagram(Ack1, 9, ClientApSecret), State1
    ),
    {State3, Sent2} = ?M:handle_send(self(), make_ref(), 0, ~"b", false, ?NOW + 200, State2),
    Ack2 = [{ack, largest_app_pn(Sent2, ServerApSecret), DelayField, 0, [], undefined}],
    {State4, _} = ?M:handle_datagram(
        ?NOW + 400, ?PEER, app_datagram(Ack2, 10, ClientApSecret), State3
    ),
    {_State5, Effects} = ?M:handle_send(self(), make_ref(), 0, ~"c", false, ?NOW + 400, State4),
    [At] = [A || {arm_timer, pto, A} <- Effects],
    At.

idle_timer_ignores_a_packet_that_fails_to_open_test() ->
    %% Only a packet received and processed successfully restarts the idle
    %% timer (RFC 9000 §10.1): one sealed with keys the connection does not
    %% hold, as anyone on the path could send, leaves the deadline alone.
    {State, _ClientApSecret} = connected_with_owner(),
    Forged = app_datagram([ping], 5, crypto:strong_rand_bytes(32)),
    {State1, _} = ?M:handle_datagram(?NOW + 20000, ?PEER, Forged, State),
    {State2, _} = ?M:handle_timeout(?NOW + ?IDLE_TIMEOUT, idle, State1),
    ?assertEqual(closed, ?M:phase(State2)).

idle_timer_ignores_a_replayed_packet_test() ->
    %% A copy of a packet already processed is discarded (RFC 9000 §12.3), so
    %% it does not restart the idle timer (§10.1) either: an attacker on the
    %% path replaying it cannot hold the connection open.
    {State, ClientApSecret} = connected_with_owner(),
    Ping = app_datagram([ping], 5, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Ping, State),
    {State2, _} = ?M:handle_datagram(?NOW + 20000, ?PEER, Ping, State1),
    {State3, _} = ?M:handle_timeout(?NOW + ?IDLE_TIMEOUT, idle, State2),
    ?assertEqual(closed, ?M:phase(State3)).

idle_timer_restarts_on_the_first_ack_eliciting_send_test() ->
    %% Sending an ack-eliciting packet restarts the idle timer when it is the
    %% first since a packet was received (RFC 9000 §10.1), so the deadline
    %% counts from it; a later send before anything is received does not.
    {State, ClientApSecret} = connected_with_owner(),
    Ping = app_datagram([ping], 5, ClientApSecret),
    {State0, _} = ?M:handle_datagram(?NOW + 10000, ?PEER, Ping, State),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"a", false, ?NOW + 20000, State0),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"b", false, ?NOW + 40000, State1),
    Deadline = ?NOW + 20000 + ?IDLE_TIMEOUT,
    {State3, _} = ?M:handle_timeout(Deadline - 1, idle, State2),
    ?assertNotEqual(closed, ?M:phase(State3)),
    {State4, _} = ?M:handle_timeout(Deadline, idle, State3),
    ?assertEqual(closed, ?M:phase(State4)).

idle_timer_armed_when_nothing_in_flight_test() ->
    %% With no ack-eliciting bytes in flight (the peer just acknowledged the
    %% server's HANDSHAKE_DONE), the idle deadline (Now + ?IDLE_TIMEOUT) is the
    %% nearest, and only, timer armed.
    {State, ApSecret} = connected_with_owner(),
    Ack = app_datagram([{ack, 0, 0, 0, [], undefined}], 0, ApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Ack, State),
    ?assertEqual([?NOW + ?IDLE_TIMEOUT], [At || {arm_timer, idle, At} <- Effects]).

idle_deadline_reset_on_receive_test() ->
    %% Each received datagram pushes the idle deadline to that datagram's Now +
    %% ?IDLE_TIMEOUT (RFC 9000 §10.1 reset-on-receive), proving the reset moved
    %% the deadline rather than leaving the birth anchor.
    {State, ApSecret} = connected_with_owner(),
    Later = ?NOW + 5000,
    Ack = app_datagram([{ack, 0, 0, 0, [], undefined}], 0, ApSecret),
    {_State1, Effects} = ?M:handle_datagram(Later, ?PEER, Ack, State),
    ?assertEqual([Later + ?IDLE_TIMEOUT], [At || {arm_timer, idle, At} <- Effects]).

idle_timer_armed_after_pto_backoff_test() ->
    %% With data in flight the probe timer is nearer (armed FIRST); only once
    %% repeated probe backoffs push the PTO deadline past the idle deadline is
    %% the idle timer armed instead.
    {State, _ApSecret} = connected_with_owner(),
    {State1, Effects1} = ?M:handle_timeout(?NOW, pto, State),
    ?assertNotEqual([], [At || {arm_timer, pto, At} <- Effects1]),
    ?assertNotEqual([], drive_until_idle_armed(State1, 12)).

drive_until_idle_armed(_State, 0) ->
    [];
drive_until_idle_armed(State, N) ->
    {State1, Effects} = ?M:handle_timeout(?NOW, pto, State),
    case [At || {arm_timer, idle, At} <- Effects] of
        [] -> drive_until_idle_armed(State1, N - 1);
        Idle -> Idle
    end.

negotiated_idle_timeout_test() ->
    %% RFC 9000 §10.1: the effective idle timeout is the minimum of the two
    %% advertised values, or the only non-zero one; with neither side advertising
    %% one it falls back to the ?IDLE_TIMEOUT default.
    ?assertEqual(?IDLE_TIMEOUT, ?M:negotiated_idle_timeout(tp([]), tp([]))),
    ?assertEqual(5000, ?M:negotiated_idle_timeout(tp([]), tp([{max_idle_timeout, 5000}]))),
    ?assertEqual(8000, ?M:negotiated_idle_timeout(tp([{max_idle_timeout, 8000}]), tp([]))),
    ?assertEqual(
        5000,
        ?M:negotiated_idle_timeout(
            tp([{max_idle_timeout, 8000}]), tp([{max_idle_timeout, 5000}])
        )
    ).

%% =============================================================================
%% Control calls + owner notification
%% =============================================================================

peername_call_replies_test() ->
    {State, _Ctx} = new_conn([~"leaf-cert-der"]),
    Ref = make_ref(),
    ?assertEqual(
        {State, [{reply, self(), Ref, {ok, ?PEER}}]},
        ?M:handle_call(self(), Ref, peername, 0, State)
    ).

owner_set_in_handshaking_gets_connected_on_completion_test() ->
    %% The normal listener ordering: the owner is installed while still
    %% handshaking (no emit yet), then the confirming datagram emits
    %% {connected, _} to it exactly once.
    #{state1 := State1, client_hs_secret := ClientHsSecret, cf_framed := ClientFinished} = connect(),
    Owner = self(),
    Ref = make_ref(),
    {State2a, Installed} = ?M:handle_call(Owner, Ref, {set_owner, Owner}, 0, State1),
    ?assertEqual([{reply, Owner, Ref, ok}], Installed),
    Datagram = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State2a),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([{emit, Owner, {connected, expected_info()}}], emits(Effects)).

owner_set_after_connection_gets_connected_now_test() ->
    %% The deferred ordering: if the handshake confirms before the owner is
    %% installed, set_owner emits {connected, _} immediately.
    #{state2 := State2} = connect(),
    Owner = self(),
    Ref = make_ref(),
    {_State3, Effects} = ?M:handle_call(Owner, Ref, {set_owner, Owner}, 0, State2),
    ?assertEqual([{reply, Owner, Ref, ok}, {emit, Owner, {connected, expected_info()}}], Effects).

connected_not_re_emitted_on_later_datagram_test() ->
    %% The once-only guard: with an owner installed, a datagram AFTER the
    %% connection completes must NOT re-emit {connected, _}. There is no
    %% emitted-flag; this pins that the emit rides the handshaking -> connected
    %% transition only, so dropping that guard would be caught here.
    #{
        state1 := State1,
        client_hs_secret := ClientHsSecret,
        cf_framed := ClientFinished,
        client_ap_secret := ClientApSecret
    } = connect(),
    Owner = self(),
    {State2a, _} = ?M:handle_call(Owner, make_ref(), {set_owner, Owner}, 0, State1),
    Finished = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    {State2, FirstEffects} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2a),
    ?assertEqual([{emit, Owner, {connected, expected_info()}}], emits(FirstEffects)),
    %% A processed 1-RTT packet once connected: still exactly zero re-emits.
    AppPing = ?TC:seal(
        application,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
        [ping],
        ?DCID,
        ?SCID
    ),
    {_State3, LaterEffects} = ?M:handle_datagram(?NOW, ?PEER, AppPing, State2),
    ?assertEqual([], emits(LaterEffects)).

%% =============================================================================
%% Application streams (receive side)
%% =============================================================================

stream_data_emitted_test() ->
    {State, ApSecret} = connected_with_owner(),
    Datagram = app_datagram([{stream, 0, 0, ~"hello", true}], 0, ApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State),
    ?assertEqual(
        [{emit, self(), {stream_data, 0, ~"hello", true}}],
        emits(Effects)
    ).

stream_fin_only_emitted_test() ->
    %% Data first (no FIN), then a FIN-only frame at the final offset yields
    %% the {<<>>, true} end-of-stream the h3 layer dispatches on.
    {State, ApSecret} = connected_with_owner(),
    {State1, E1} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, ~"hi", false}], 0, ApSecret), State
    ),
    ?assertEqual(
        [{emit, self(), {stream_data, 0, ~"hi", false}}],
        emits(E1)
    ),
    {_State2, E2} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 2, <<>>, true}], 1, ApSecret), State1
    ),
    ?assertEqual([{emit, self(), {stream_data, 0, <<>>, true}}], emits(E2)).

stream_reset_emitted_test() ->
    {State, ApSecret} = connected_with_owner(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, ~"hi", false}], 0, ApSecret), State
    ),
    {_State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{reset_stream, 0, 7, 2}], 1, ApSecret), State1
    ),
    ?assertEqual([{emit, self(), {stream_reset, 0, 7}}], emits(Effects)).

out_of_order_stream_not_delivered_test() ->
    %% A gap frame (offset ahead of the read cursor) buffers without
    %% delivering, so the owner hears nothing yet.
    {State, ApSecret} = connected_with_owner(),
    Datagram = app_datagram([{stream, 0, 5, ~"x", false}], 0, ApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State),
    ?assertEqual([], emits(Effects)).

stream_on_server_initiated_id_closes_test() ->
    %% A peer STREAM on a server-initiated id (rem 4 == 3, a send-only stream
    %% from the peer) is an RFC 9000 §19.8 STREAM_STATE_ERROR: the connection
    %% closes rather than delivering the data.
    {State, ApSecret} = connected_with_owner(),
    Bad = app_datagram([{stream, 3, 0, ~"x", true}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_state_error}}}], emits(Effects)).

reset_stream_on_server_initiated_id_closes_test() ->
    %% A RESET_STREAM on a server-initiated id (rem 4 == 1) is likewise an
    %% RFC 9000 §19.4 STREAM_STATE_ERROR.
    {State, ApSecret} = connected_with_owner(),
    Bad = app_datagram([{reset_stream, 1, 7, 0}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_state_error}}}], emits(Effects)).

stream_over_advertised_bidi_count_closes_test() ->
    %% RFC 9000 §4.6: a client bidi stream whose ordinal (id div 4) reaches the
    %% advertised initial_max_streams_bidi is a STREAM_LIMIT_ERROR, transmitted
    %% at the 1-RTT level with wire code 0x04 (not the larger no-limit default).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    OverLimit = ?MAX_STREAMS_BIDI * 4,
    Bad = app_datagram([{stream, OverLimit, 0, ~"x", true}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(Effects)),
    ExpectedCode = roadrunner_quic_error:code_int(stream_limit_error),
    ?assert(
        lists:member(
            {connection_close, transport, ExpectedCode, 0, <<>>},
            sent_app_frames(Effects, ServerApSecret)
        )
    ).

stream_over_advertised_uni_count_closes_test() ->
    %% Same §4.6 limit on client unidirectional streams (rem 4 == 2), against the
    %% distinct initial_max_streams_uni.
    {State, ApSecret} = connected_with_owner(),
    OverLimit = ?MAX_STREAMS_UNI * 4 + 2,
    Bad = app_datagram([{stream, OverLimit, 0, ~"x", true}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(Effects)).

reset_over_advertised_bidi_count_closes_test() ->
    %% A RESET_STREAM on an over-limit client bidi id is the same §4.6 error.
    {State, ApSecret} = connected_with_owner(),
    OverLimit = ?MAX_STREAMS_BIDI * 4,
    Bad = app_datagram([{reset_stream, OverLimit, 7, 0}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(Effects)).

reset_over_advertised_uni_count_closes_test() ->
    %% A RESET_STREAM on an over-limit client uni id, against initial_max_streams_uni.
    {State, ApSecret} = connected_with_owner(),
    OverLimit = ?MAX_STREAMS_UNI * 4 + 2,
    Bad = app_datagram([{reset_stream, OverLimit, 7, 0}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(Effects)).

stream_final_size_violation_closes_test() ->
    %% A FIN declaring a final size below the bytes already received is an
    %% RFC 9000 §4.5 connection error.
    {State, ApSecret} = connected_with_owner(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, ~"hello", false}], 0, ApSecret), State
    ),
    Bad = app_datagram([{stream, 0, 0, <<>>, true}], 1, ApSecret),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, final_size_error}}}], emits(Effects)).

data_past_a_reset_final_size_closes_test() ->
    %% RFC 9000 §4.5: a RESET_STREAM's final size holds the data that comes
    %% after it too. A late frame within it is ignored and costs no credit.
    {State, ApSecret} = connected_with_owner(),
    Reset = [{reset_stream, 0, 7, 10}, {stream, 0, 0, ~"0123456789", false}],
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Reset, 0, ApSecret), State),
    ?assertEqual(connected, ?M:phase(State1)),
    lists:foreach(
        fun(Late) ->
            {State2, Effects} = ?M:handle_datagram(
                ?NOW, ?PEER, app_datagram([Late], 1, ApSecret), State1
            ),
            ?assertEqual(draining, ?M:phase(State2)),
            ?assertEqual([{emit, self(), {closed, {local, final_size_error}}}], emits(Effects))
        end,
        [{stream, 0, 8, ~"abc", false}, {stream, 0, 0, ~"012", true}]
    ).

reset_final_size_violation_closes_test() ->
    %% A RESET_STREAM final size below the bytes already received is likewise
    %% an RFC 9000 §4.5 connection error.
    {State, ApSecret} = connected_with_owner(),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, ~"hello", false}], 0, ApSecret), State
    ),
    Bad = app_datagram([{reset_stream, 0, 7, 2}], 1, ApSecret),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, final_size_error}}}], emits(Effects)).

stream_over_advertised_stream_flow_limit_closes_test() ->
    %% A peer STREAM whose highest offset exceeds the per-stream receive window
    %% we advertised (initial_max_stream_data_bidi_remote) is an RFC 9000 §4.1
    %% flow-control connection error. The window is the advertised value (here
    %% ?STREAM_RECV_WINDOW, well under the connection window so it is what
    %% trips), not a larger hardcoded default that would let the overrun pass.
    {State, ApSecret} = connected_with_owner(),
    Oversized = binary:copy(~"x", ?STREAM_RECV_WINDOW + 1),
    Bad = app_datagram([{stream, 0, 0, Oversized, false}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, flow_control_error}}}], emits(Effects)).

data_over_advertised_connection_flow_limit_closes_test() ->
    %% A STREAM frame whose length exceeds the advertised connection window
    %% (initial_max_data, checked before the per-stream window) is an RFC 9000
    %% §4.1 flow-control connection error. Incremental uploads within the window
    %% are instead kept flowing by MAX_DATA grants (see
    %% recv_window_refilled_with_max_data_and_max_stream_data_test); enforcement
    %% trips only on exceeding the current limit in one shot, ahead of any grant.
    {State, ApSecret} = connected_with_owner(),
    Oversized = binary:copy(~"x", ?CONN_RECV_WINDOW + 1),
    Bad = app_datagram([{stream, 0, 0, Oversized, false}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, flow_control_error}}}], emits(Effects)).

%% A stream may leave 256 gaps in what it sent. The frame that opens one more
%% closes the connection with INTERNAL_ERROR (RFC 9000 §21.7 leaves the limit
%% to the receiver).
stream_gaps_past_limit_close_test() ->
    {State0, ClientApSecret, _} = connect_owned(#{transport_params => wide_params()}),
    {State1, PN} = feed_gaps(0, 256, 1, ClientApSecret, State0),
    ?assertEqual(connected, ?M:phase(State1)),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 514, ~"x", false}], PN, ClientApSecret), State1
    ),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, internal_error}}}], emits(Effects)).

%% A window raised past 256 KB raises the limit with it, a gap for each 1 KB.
gap_limits_grow_with_the_window_test() ->
    {State0, ClientApSecret, _} = connect_owned(#{transport_params => wide_params(524288)}),
    {State1, PN} = feed_gaps(0, 512, 1, ClientApSecret, State0),
    ?assertEqual(connected, ?M:phase(State1)),
    {State2, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 1026, ~"x", false}], PN, ClientApSecret), State1
    ),
    ?assertEqual(draining, ?M:phase(State2)).

%% All of a connection's streams together may leave 1024. A stream reset, or
%% whose gaps are filled, gives its own back.
connection_gaps_past_limit_close_test() ->
    {State0, ClientApSecret, _} = connect_owned(#{transport_params => wide_params()}),
    {State1, PN1} = lists:foldl(
        fun(Sid, {S, PN}) -> feed_gaps(Sid, 256, PN, ClientApSecret, S) end,
        {State0, 1},
        [0, 4, 8, 12]
    ),
    ?assertEqual(connected, ?M:phase(State1)),
    {Over, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 16, 2, ~"x", false}], PN1, ClientApSecret), State1
    ),
    ?assertEqual(draining, ?M:phase(Over)),
    ?assertEqual([{emit, self(), {closed, {local, internal_error}}}], emits(Effects)),
    Bytes = binary:copy(~"x", 513),
    lists:foreach(
        fun(Frame) ->
            {State2, _} = ?M:handle_datagram(
                ?NOW, ?PEER, app_datagram([Frame], PN1, ClientApSecret), State1
            ),
            {State3, PN2} = feed_gaps(16, 256, PN1 + 1, ClientApSecret, State2),
            ?assertEqual(connected, ?M:phase(State3)),
            {State4, _} = ?M:handle_datagram(
                ?NOW,
                ?PEER,
                app_datagram([{stream, 20, 2, ~"x", false}], PN2, ClientApSecret),
                State3
            ),
            ?assertEqual(draining, ?M:phase(State4))
        end,
        [{reset_stream, 4, 0, 513}, {stream, 4, 0, Bytes, false}]
    ).

%% Pieces that touch are one run, whatever order they came in, so tiny frames
%% after one lost packet leave a single gap.
stream_adjacent_pieces_are_one_gap_test() ->
    {State0, ClientApSecret, _} = connect_owned(#{transport_params => wide_params()}),
    Offsets = lists:seq(5000, 1, -1),
    {State1, PN} = feed_offsets(0, Offsets, 1, ClientApSecret, State0),
    ?assertEqual(connected, ?M:phase(State1)),
    {_State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, ~"x", false}], PN, ClientApSecret), State1
    ),
    ?assertEqual(
        [{emit, self(), {stream_data, 0, binary:copy(~"x", 5001), false}}], emits(Effects)
    ).

%% `Count` one-byte pieces of stream `Sid` at every other offset from 2.
feed_gaps(Sid, Count, PN, ClientApSecret, State) ->
    feed_offsets(Sid, lists:seq(2, 2 * Count, 2), PN, ClientApSecret, State).

%% One-byte pieces of stream `Sid`, 100 to a datagram from packet number `PN`;
%% returns the next one.
feed_offsets(_Sid, [], PN, _ClientApSecret, State) ->
    {State, PN};
feed_offsets(Sid, Offsets, PN, ClientApSecret, State) ->
    {Now, Later} = lists:split(min(100, length(Offsets)), Offsets),
    Frames = [{stream, Sid, Offset, ~"x", false} || Offset <- Now],
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Frames, PN, ClientApSecret), State
    ),
    feed_offsets(Sid, Later, PN + 1, ClientApSecret, State1).

%% Windows wide enough that flow control never closes first.
wide_params() ->
    wide_params(262144).

wide_params(StreamWindow) ->
    tp([
        {original_destination_connection_id, ?DCID},
        {initial_source_connection_id, ?SCID},
        {initial_max_data, 1048576},
        {initial_max_stream_data_bidi_remote, StreamWindow},
        {initial_max_stream_data_uni, 262144},
        {initial_max_streams_bidi, 100},
        {initial_max_streams_uni, 3}
    ]).

%% As the owner takes in an upload past the refill threshold, the server
%% advertises fresh receive credit with MAX_DATA (connection) and MAX_STREAM_DATA (stream) so a
%% large upload keeps flowing (RFC 9000 §4.1). 600 bytes is past 3/4 of both the
%% connection (2000) and stream (1000) windows.
recv_window_refilled_with_max_data_and_max_stream_data_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Upload = app_datagram([{stream, 0, 0, binary:copy(~"u", 600), false}], 0, ClientApSecret),
    {State1, Received} = ?M:handle_datagram(?NOW, ?PEER, Upload, State),
    ?assertEqual([], grants(Received, ServerApSecret)),
    {_State2, Effects} = take_in(Received, State1),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assert(lists:member({max_data, 600 + ?CONN_RECV_WINDOW}, Frames)),
    ?assert(lists:member({max_stream_data, 0, 600 + ?STREAM_RECV_WINDOW}, Frames)).

%% Bytes past a gap earn no credit at either level until the gap is filled
%% (RFC 9000 §4.1), then they all do.
credit_waits_for_the_gap_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Later = [{stream, 0, 1, binary:copy(~"u", 599), false}],
    {State1, Effects1} = upload(app_datagram(Later, 0, ClientApSecret), State),
    ?assertEqual([], grants(Effects1, ServerApSecret)),
    {_State2, Effects2} = upload(
        app_datagram([{stream, 0, 0, ~"u", false}], 1, ClientApSecret), State1
    ),
    ?assertEqual(
        [{max_data, 600 + ?CONN_RECV_WINDOW}, {max_stream_data, 0, 600 + ?STREAM_RECV_WINDOW}],
        lists:sort(grants(Effects2, ServerApSecret))
    ).

%% Receive a datagram whose stream data the owner takes in at once.
upload(Datagram, State) ->
    {State1, Received} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State),
    {State2, Granted} = take_in(Received, State1),
    {State2, Received ++ Granted}.

%% The owner deals with what it was handed, sending each mark back as it
%% comes to it (`roadrunner_quic:mark/2`), and those that draws in turn.
take_in(Received, State) ->
    lists:foldl(
        fun(Mark, {S, Acc}) ->
            {S1, Effects} = ?M:handle_mark(Mark, ?NOW, S),
            {S2, More} = take_in(Effects, S1),
            {S2, Acc ++ Effects ++ More}
        end,
        {State, []},
        marks(Received)
    ).

marks(Effects) ->
    [Mark || {emit, _Owner, {mark, Mark}} <- Effects].

%% A client that never sends a stream's first byte is held to the first
%% window: the stream's own, or the connection's over several streams.
held_bytes_stay_within_the_windows_test() ->
    lists:foreach(
        fun(Sids) ->
            {State, ClientApSecret, _} = connect_owned(),
            Frames = [
                {stream, Sid, Offset, binary:copy(~"u", 100), false}
             || Offset <- lists:seq(1, 801, 100), Sid <- Sids
            ],
            {Held, State1} = feed_until_closed(Frames, 0, ClientApSecret, State),
            ?assertEqual(draining, ?M:phase(State1)),
            ?assert(Held =< ?CONN_RECV_WINDOW)
        end,
        [[0, 4, 8], [0, 4, 8, 12]]
    ),
    {State0, Secret, _} = connect_owned(),
    One = [{stream, 0, Offset, binary:copy(~"u", 100), false} || Offset <- lists:seq(1, 2001, 100)],
    {OneHeld, State2} = feed_until_closed(One, 0, Secret, State0),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assert(OneHeld =< ?STREAM_RECV_WINDOW).

%% In order, each level is granted a fresh window once per quarter consumed,
%% no more often.
in_order_credit_grants_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {_, _, Grants} = lists:foldl(
        fun(Offset, {S, PN, Acc}) ->
            Frame = {stream, 0, Offset, binary:copy(~"u", 100), false},
            {S1, Effects} = upload(app_datagram([Frame], PN, ClientApSecret), S),
            {S1, PN + 1, [grants(Effects, ServerApSecret) | Acc]}
        end,
        {State, 0, []},
        lists:seq(0, 1100, 100)
    ),
    ?assertEqual(
        [
            {max_stream_data, 0, 1300},
            {max_stream_data, 0, 1600},
            {max_data, 2600},
            {max_stream_data, 0, 1900},
            {max_stream_data, 0, 2200},
            {max_data, 3200}
        ],
        lists:append(lists:reverse(Grants))
    ).

%% A reset ends its stream at the final size: the bytes held past a gap, and
%% those that will never come, give the connection its credit back, once
%% (RFC 9000 §4.5).
reset_stream_returns_connection_credit_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Held = [{stream, 0, 1, binary:copy(~"u", 599), false}],
    {State1, Effects1} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Held, 0, ClientApSecret), State
    ),
    ?assertEqual([], grants(Effects1, ServerApSecret)),
    Reset = [{reset_stream, 0, 0, 900}],
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Reset, 1, ClientApSecret), State1
    ),
    ?assertEqual([{max_data, 900 + ?CONN_RECV_WINDOW}], grants(Effects2, ServerApSecret)),
    {_State3, Effects3} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Reset, 2, ClientApSecret), State2
    ),
    ?assertEqual([], grants(Effects3, ServerApSecret)).

%% A final size past the credit the client was given breaks flow control as
%% the data would have (RFC 9000 §4.5).
repeated_abort_frames_reach_the_owner_once_test() ->
    %% The peer may repeat a RESET_STREAM or a STOP_SENDING, which are small:
    %% the owner hears of each once, whether the copies share a packet or not,
    %% and whether our side of the stream is still sending or has its FIN out.
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State, _} = ?M:handle_send(self(), make_ref(), 0, ~"done", true, ?NOW, State0),
    Aborts = [{reset_stream, 4, 7, 0}, {stop_sending, 0, 8}, {stop_sending, 4, 9}],
    Twenty = lists:append(lists:duplicate(20, Aborts)),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Twenty, 0, ClientApSecret), State
    ),
    ?assertEqual(
        [{stream_reset, 4, 7}, {stop_sending, 0, 8}, {stop_sending, 4, 9}],
        [Event || {emit, _Owner, Event} <- Effects]
    ),
    {State2, Again} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Aborts, 1, ClientApSecret), State1
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], emits(Again)).

reset_stream_final_size_over_credit_closes_test() ->
    {State, ClientApSecret, _} = connect_owned(),
    Reset = [{reset_stream, 0, 0, ?STREAM_RECV_WINDOW + 1}],
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Reset, 0, ClientApSecret), State
    ),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, flow_control_error}}}], emits(Effects)).

%% A client that keeps to its credit, loses every third packet, sees the rest
%% reordered and resends what was lost, finishes two uploads several windows
%% long without running out of things it may send.
lossy_uploads_never_stall_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Size = 10000,
    Upload = #{
        conn => ?CONN_RECV_WINDOW,
        0 => {0, ?STREAM_RECV_WINDOW},
        4 => {0, ?STREAM_RECV_WINDOW}
    },
    Delivered = lossy_upload(Size, Upload, [], 0, {ClientApSecret, ServerApSecret}, State, #{
        0 => 0, 4 => 0
    }),
    ?assertEqual(#{0 => Size, 4 => Size}, Delivered).

%% One round: all the client may send, in reverse, less every third frame,
%% then the frames lost in the round before. Returns the bytes delivered per
%% stream once nothing is left to send.
lossy_upload(Size, Upload, Lost, PN, {ClientApSecret, ServerApSecret} = Keys, State, Delivered) ->
    {New, Upload1} = may_send(Size, [0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4], Upload),
    {Arrive, Lost1} = lists:partition(
        fun({N, _Frame}) -> N rem 3 =/= 0 end, lists:enumerate(New)
    ),
    case lists:reverse([Frame || {_N, Frame} <- Arrive]) ++ Lost of
        [] when Lost1 =:= [] ->
            Delivered;
        Frames ->
            {State1, PN1, Effects} = lists:foldl(
                fun(Frame, {S, P, Acc}) ->
                    {S1, E} = upload(app_datagram([Frame], P, ClientApSecret), S),
                    {S1, P + 1, Acc ++ E}
                end,
                {State, PN, []},
                Frames
            ),
            Upload2 = lists:foldl(fun raise_limit/2, Upload1, grants(Effects, ServerApSecret)),
            Delivered1 = lists:foldl(
                fun({Sid, Bytes}, Acc) -> maps:update_with(Sid, fun(N) -> N + Bytes end, Acc) end,
                Delivered,
                [{Sid, byte_size(Bin)} || {emit, _, {stream_data, Sid, Bin, _}} <- Effects]
            ),
            lossy_upload(
                Size, Upload2, [F || {_N, F} <- Lost1], PN1, Keys, State1, Delivered1
            )
    end.

%% A 100-byte frame for each listed stream that has both credits for it.
may_send(_Size, [], Upload) ->
    {[], Upload};
may_send(Size, [Sid | Sids], #{conn := Conn} = Upload) ->
    case Upload of
        #{Sid := {Offset, Max}} when Offset < Size, Offset + 100 =< Max, Conn >= 100 ->
            Frame = {stream, Sid, Offset, binary:copy(~"u", 100), Offset + 100 =:= Size},
            {Frames, Upload1} = may_send(
                Size, Sids, Upload#{Sid := {Offset + 100, Max}, conn := Conn - 100}
            ),
            {[Frame | Frames], Upload1};
        #{} ->
            may_send(Size, Sids, Upload)
    end.

%% `conn` is the credit left: the limit less what both streams have sent.
raise_limit({max_data, Max}, #{0 := {Sent0, _}, 4 := {Sent4, _}, conn := Conn} = Upload) ->
    Upload#{conn := max(Conn, Max - Sent0 - Sent4)};
raise_limit({max_stream_data, Sid, Max}, Upload) ->
    #{Sid := {Offset, Old}} = Upload,
    Upload#{Sid := {Offset, max(Old, Max)}}.

%% The credit frames among the 1-RTT frames sent.
grants(Effects, ServerApSecret) ->
    lists:filter(
        fun
            ({max_data, _}) -> true;
            ({max_stream_data, _, _}) -> true;
            (_) -> false
        end,
        sent_app_frames(Effects, ServerApSecret)
    ).

%% Feed one frame a datagram until the connection closes; the bytes taken.
feed_until_closed([], _PN, _Secret, State) ->
    {0, State};
feed_until_closed([{stream, _, _, Data, _} = Frame | Frames], PN, Secret, State) ->
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([Frame], PN, Secret), State),
    case ?M:phase(State1) of
        connected ->
            {Held, State2} = feed_until_closed(Frames, PN + 1, Secret, State1),
            {Held + byte_size(Data), State2};
        _ ->
            {0, State1}
    end.

%% With `stream_credit => on_read` a request stream's credit waits for its
%% owner to consume the data (`handle_consumed/4`): the connection's MAX_DATA
%% still goes out on receipt, MAX_STREAM_DATA only once 600 bytes are read.
held_stream_credit_granted_on_consumption_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(#{stream_credit => on_read}),
    Upload = app_datagram([{stream, 0, 0, binary:copy(~"u", 600), false}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Upload, State),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assert(lists:member({max_data, 600 + ?CONN_RECV_WINDOW}, Frames)),
    ?assertEqual([], [F || {max_stream_data, _, _} = F <- Frames]),
    {_State2, Granted} = ?M:handle_consumed(0, 600, ?NOW, State1),
    ?assert(
        lists:member(
            {max_stream_data, 0, 600 + ?STREAM_RECV_WINDOW},
            sent_app_frames(Granted, ServerApSecret)
        )
    ).

%% A client's unidirectional stream earns no credit at either level until its
%% owner consumes the data, whatever `stream_credit` says, so an owner that
%% falls behind holds the client to one window. A request stream under
%% `on_read` beside it keeps earning the connection's on receipt, its own
%% bytes only.
uni_stream_credit_granted_on_consumption_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(#{stream_credit => on_read}),
    Uni = app_datagram([{stream, 2, 0, binary:copy(~"i", 600), false}], 0, ClientApSecret),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Uni, State),
    ?assertEqual([], grants(Effects1, ServerApSecret)),
    Body = app_datagram([{stream, 0, 0, binary:copy(~"b", 600), false}], 1, ClientApSecret),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Body, State1),
    ?assertEqual([{max_data, 600 + ?CONN_RECV_WINDOW}], grants(Effects2, ServerApSecret)),
    {_State3, Granted} = take_in(Effects1, State2),
    ?assertEqual(
        [{max_data, 1200 + ?CONN_RECV_WINDOW}, {max_stream_data, 2, 600 + ?STREAM_RECV_WINDOW}],
        lists:sort(grants(Granted, ServerApSecret))
    ).

%% What a unidirectional stream brought counts for the connection when it is
%% consumed after the stream ended, so its window is never lost.
ended_uni_stream_returns_connection_credit_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Uni = app_datagram([{stream, 2, 0, binary:copy(~"i", 600), true}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Uni, State),
    ?assertEqual([], grants(Effects, ServerApSecret)),
    ?assertEqual([{connection, 600}], marks(Effects)),
    {_State2, Granted} = take_in(Effects, State1),
    ?assertEqual([{max_data, 600 + ?CONN_RECV_WINDOW}], grants(Granted, ServerApSecret)).

%% A request stream's chunks earn no credit at either level until the owner
%% has dealt with them, so many small ones hold the client to a window: one
%% byte more than the connection's, on a third stream, breaks flow control.
unread_chunks_hold_the_client_to_a_window_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Chunks = [
        {stream, Sid, Offset, ~"0123456789", false}
     || Offset <- lists:seq(0, 990, 10), Sid <- [0, 4]
    ],
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Chunks, 0, ClientApSecret), State
    ),
    ?assertEqual([], grants(Effects, ServerApSecret)),
    ?assertEqual(connected, ?M:phase(State1)),
    Over = app_datagram([{stream, 8, 0, ~"x", false}], 1, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Over, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    %% Once they are dealt with, both windows open again.
    {State3, _} = take_in(Effects, State1),
    {State4, _} = ?M:handle_datagram(?NOW, ?PEER, Over, State3),
    ?assertEqual(connected, ?M:phase(State4)).

%% What the owner never hears of, the bytes of a stream it released, counts
%% for the connection as it arrives. The chunk that ends a request waits for
%% it as the ones before do.
unheard_bytes_return_connection_credit_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    Ended = app_datagram([{stream, 0, 0, binary:copy(~"b", 600), true}], 0, ClientApSecret),
    {StateEnded, E1} = ?M:handle_datagram(?NOW, ?PEER, Ended, State0),
    ?assertEqual([], grants(E1, ServerApSecret)),
    {State1, G1} = take_in(E1, StateEnded),
    ?assertEqual([{max_data, 600 + ?CONN_RECV_WINDOW}], grants(G1, ServerApSecret)),
    Open = app_datagram([{stream, 4, 0, <<>>, false}], 1, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Open, State1),
    {State3, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 4, 7}, ?NOW, State2),
    {State4, _} = ?M:handle_call(self(), make_ref(), {release_stream, 4}, ?NOW, State3),
    Late = app_datagram([{stream, 4, 0, binary:copy(~"b", 600), false}], 2, ClientApSecret),
    {_State5, E5} = ?M:handle_datagram(?NOW, ?PEER, Late, State4),
    ?assertEqual([{max_data, 1200 + ?CONN_RECV_WINDOW}], grants(E5, ServerApSecret)).

%% However many chunks come, one mark goes out for each window, right behind
%% the chunk that takes it past the threshold, and covers what came up to it.
%% What came behind it is marked once it is back, as the client may have no
%% credit left to send more.
one_mark_per_window_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Chunks = [{stream, 0, Offset, ~"0123456789", false} || Offset <- lists:seq(0, 990, 10)],
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Chunks, 0, ClientApSecret), State
    ),
    ?assertEqual([{0, 260}, {connection, 510}], marks(Effects)),
    Bytes = fun(Mark) ->
        Before = lists:takewhile(fun(E) -> E =/= {emit, self(), {mark, Mark}} end, Effects),
        lists:sum([byte_size(Data) || {emit, _, {stream_data, 0, Data, _}} <- Before])
    end,
    ?assertEqual([260, 510], [Bytes(Mark) || Mark <- marks(Effects)]),
    {State2, Again} = ?M:handle_mark({0, 260}, ?NOW, State1),
    ?assertEqual(
        [{max_stream_data, 0, 260 + ?STREAM_RECV_WINDOW}], grants(Again, ServerApSecret)
    ),
    ?assertEqual([{0, 740}], marks(Again)),
    {_State3, Last} = ?M:handle_mark({0, 740}, ?NOW, State2),
    ?assertEqual([{max_stream_data, 0, 1000 + ?STREAM_RECV_WINDOW}], grants(Last, ServerApSecret)),
    ?assertEqual([], marks(Last)).

%% A stream's end takes its own mark with it, never the connection's.
marks_of_a_stream_that_is_gone_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    Open = app_datagram([{stream, 0, 0, binary:copy(~"b", 600), false}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Open, State0),
    ?assertEqual([{0, 600}, {connection, 600}], marks(Effects)),
    {State2, _} = send_final(0, ~"done", ?NOW, State1),
    End = app_datagram([{stream, 0, 600, <<>>, true}], 1, ClientApSecret),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, End, State2),
    ?assertEqual({State3, []}, ?M:handle_mark({0, 600}, ?NOW, State3)),
    {_State4, Granted} = ?M:handle_mark({connection, 600}, ?NOW, State3),
    ?assertEqual([{max_data, 600 + ?CONN_RECV_WINDOW}], grants(Granted, ServerApSecret)).

%% The part of a reset stream that never arrived is credited at once, which can
%% take what the owner was handed past the threshold: it is marked then, as no
%% chunk may come any more.
reset_makes_a_mark_due_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    Small = app_datagram([{stream, 0, 0, binary:copy(~"b", 240), false}], 0, ClientApSecret),
    {State1, E1} = ?M:handle_datagram(?NOW, ?PEER, Small, State0),
    ?assertEqual([], marks(E1)),
    Reset = app_datagram([{reset_stream, 4, 7, 300}], 1, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    ?assertEqual([], grants(E2, ServerApSecret)),
    ?assertEqual([{connection, 240}], marks(E2)),
    {_State3, Granted} = take_in(E2, State2),
    ?assertEqual([{max_data, 540 + ?CONN_RECV_WINDOW}], grants(Granted, ServerApSecret)).

%% A closing connection grants nothing for what its owner still consumes.
consumed_while_draining_sends_nothing_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Frames = [
        {stream, 2, 0, binary:copy(~"i", 600), false}, {connection_close, transport, 0, 0, <<>>}
    ],
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Frames, 0, ClientApSecret), State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual({State1, []}, ?M:handle_consumed(0, 600, ?NOW, State1)),
    ?assertEqual({State1, []}, ?M:handle_mark({connection, 600}, ?NOW, State1)).

%% Bytes consumed on a stream already gone grant nothing.
consumed_on_unknown_stream_test() ->
    {State, _, _} = connect_owned(#{stream_credit => on_read}),
    ?assertEqual({State, []}, ?M:handle_consumed(4, 100, ?NOW, State)).

%% Datagrams handled together leave the owner the events they would one by
%% one, in the same order, and draw one ACK for all.
datagrams_together_match_one_by_one_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Datagrams = [
        app_datagram(Frames, PN, ClientApSecret)
     || {PN, Frames} <- lists:enumerate(0, [
            [{stream, 0, 0, ~"ab", false}, {stream, 2, 0, ~"u", false}],
            %% Out of order: held until the next one fills the gap.
            [{stream, 0, 4, ~"ef", true}],
            [{stream, 0, 2, ~"cd", false}, {stream, 4, 0, ~"x", true}],
            [{reset_stream, 8, 7, 0}, {stop_sending, 0, 9}]
        ])
    ],
    {OneByOne, _} = lists:mapfoldl(
        fun(Datagram, S) ->
            {S1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, S),
            {emits(Effects), S1}
        end,
        State,
        Datagrams
    ),
    {State1, Together} = ?M:handle_datagrams(?NOW, ?PEER, Datagrams, State),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertEqual(lists:append(OneByOne), emits(Together)),
    ?assertMatch(
        [{ack, 3, _, 3, [], _}],
        [Ack || {ack, _, _, _, _, _} = Ack <- sent_app_frames(Together, ServerApSecret)]
    ).

%% Nor does it cost a client that asks several times for an answer on its path,
%% as one may get lost, all but the last (RFC 9000 §8.2.2).
path_challenges_together_are_each_answered_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Datagrams = [
        app_datagram([Frame], PN, ClientApSecret)
     || {PN, Frame} <- lists:enumerate(0, [
            ping, {path_challenge, ~"1st data"}, {path_challenge, ~"2nd data"}, ping
        ])
    ],
    {State1, Effects} = ?M:handle_datagrams(?NOW, ?PEER, Datagrams, State),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assertEqual([~"1st data", ~"2nd data"], [Data || {path_response, Data} <- Frames]),
    %% The packet behind them is received as well.
    ?assertMatch({ack, 3, _, 3, [], _}, lists:last([F || F <- Frames, is_ack(F)])),
    ?assertEqual(connected, ?M:phase(State1)).

%% The pass that answers the challenge has more to send than goes out at once:
%% the one for the datagrams behind it goes on with that, so every packet
%% leaves in the order it was built.
path_challenge_together_keeps_the_packets_in_order_test() ->
    {State, PN, ClientApSecret, ServerApSecret} = widened(),
    {State1, _} = open_requests([4], PN, State, ClientApSecret),
    {State2, Steps} = all_steps(send_final(4, binary:copy(~"x", 500000), ?NOW, State1)),
    Largest = largest_app_pn(lists:append(Steps), ServerApSecret),
    Datagrams = [
        app_datagram([Frame], PN + N, ClientApSecret)
     || {N, Frame} <- lists:enumerate([
            {ack, Largest, 0, Largest, [], undefined}, {path_challenge, ~"8 bytes!"}, ping
        ])
    ],
    {State3, Effects} = ?M:handle_datagrams(?NOW, ?PEER, Datagrams, State2),
    ?assert(length(sends(Effects)) > 32),
    {_, Sent} = performed(Effects, State3),
    PNs = app_pns(Sent, ServerApSecret),
    ?assertEqual(lists:seq(Largest + 1, Largest + length(PNs)), PNs).

%% The sends among `Effects`, in the order the shell comes to them: it goes on
%% with a pass where the effects say so.
performed([send_on | Rest], State) ->
    {State1, Effects} = ?M:send_on(?NOW, State),
    {State2, Sent} = performed(Effects, State1),
    {State3, More} = performed(Rest, State2),
    {State3, Sent ++ More};
performed([{send, _} = Send | Rest], State) ->
    {State1, More} = performed(Rest, State),
    {State1, [Send | More]};
performed([_ | Rest], State) ->
    performed(Rest, State);
performed([], State) ->
    {State, []}.

%% ACKs that come together grow the window as much as if each had let the
%% connection fill it again: that nothing was sent between them does not mean
%% that there was nothing to send (RFC 9002 §7.8).
acks_together_grow_the_window_as_one_by_one_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0], 0, State, ClientApSecret),
    {State2, Sent} = send_final(0, binary:copy(~"x", 200000), ?NOW, State1),
    Last = largest_app_pn(Sent, ServerApSecret),
    Acks = [
        app_datagram([{ack, Largest, 0, Largest, [], undefined}], 1 + N, ClientApSecret)
     || {N, Largest} <- lists:enumerate(lists:seq(Last - 8, Last, 2))
    ],
    OneByOne = lists:foldl(
        fun(Ack, S) -> element(1, ?M:handle_datagram(?NOW + 10, ?PEER, Ack, S)) end, State2, Acks
    ),
    {Together, _} = ?M:handle_datagrams(?NOW + 10, ?PEER, Acks, State2),
    ?assert(?M:cwnd(OneByOne) > ?M:cwnd(State2)),
    ?assertEqual(?M:cwnd(OneByOne), ?M:cwnd(Together)).

%% A close among them ends the connection there: what comes behind is ignored,
%% and the connection drains with one timer.
close_among_datagrams_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ClientApSecret),
    Late = app_datagram([{stream, 0, 0, ~"late", false}], 1, ClientApSecret),
    {State1, Effects} = ?M:handle_datagrams(?NOW, ?PEER, [Close, Late], State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertMatch([{arm_timer, drain, _}, {emit, _, {closed, {peer, 0}}}], Effects).

stream_retransmit_does_not_re_consume_flow_test() ->
    %% Flow control is charged by the increase in the highest received offset,
    %% so resending bytes already received does not re-consume the receive
    %% window (RFC 9000 §4.1) even when the raw byte sum exceeds it; the
    %% duplicate also delivers no new stream_data.
    {State, ApSecret} = connected_with_owner(),
    Chunk = binary:copy(~"x", ?STREAM_RECV_WINDOW - 200),
    {State1, _} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, Chunk, false}], 0, ApSecret), State
    ),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([{stream, 0, 0, Chunk, false}], 1, ApSecret), State1
    ),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], emits(Effects)).

connected_precedes_stream_events_in_coalesced_datagram_test() ->
    %% A single datagram that coalesces the client Finished (completing the
    %% handshake) with a 1-RTT STREAM must deliver {connected, _} before the
    %% stream events, so the owner opens its control stream before the request.
    #{
        state1 := State1,
        client_hs_secret := ClientHsSecret,
        cf_framed := ClientFinished,
        client_ap_secret := ClientApSecret
    } = connect(),
    Owner = self(),
    {State2a, _} = ?M:handle_call(Owner, make_ref(), {set_owner, Owner}, 0, State1),
    Finished = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    Request = app_datagram([{stream, 0, 0, ~"hi", true}], 0, ClientApSecret),
    {_State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, <<Finished/binary, Request/binary>>, State2a
    ),
    ?assertEqual(
        [
            {emit, Owner, {connected, expected_info()}},
            {emit, Owner, {stream_data, 0, ~"hi", true}}
        ],
        emits(Effects)
    ).

shortened_packet_numbers_are_restored_test() ->
    %% A client sends as few bytes of a packet number as its unacknowledged
    %% packets need, and the server restores the rest from the largest it has
    %% received (RFC 9000 §17.1, §A.3): past 255, one byte is not all of it.
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Keys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
    lists:foldl(
        fun(PN, Acc) ->
            Datagram = ?TC:seal_shortened(PN, Keys, [{stream, 0, PN, ~"x", false}], ?SCID),
            {Acc1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, Acc),
            Delivered = [Data || {emit, _, {stream_data, 0, Data, false}} <- emits(Effects)],
            ?assertEqual({PN, [~"x"]}, {PN, Delivered}),
            Acc1
        end,
        State,
        lists:seq(0, 600)
    ).

stream_without_owner_not_emitted_test() ->
    %% A connection that reached connected with no owner installed drops
    %% stream events rather than crashing.
    #{state2 := State, client_ap_secret := ApSecret} = connect(),
    Datagram = app_datagram([{stream, 0, 0, ~"hi", true}], 0, ApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State),
    ?assertEqual([], emits(Effects)).

%% =============================================================================
%% Application streams (send side)
%% =============================================================================

open_uni_allocates_server_uni_ids_test() ->
    %% Each open_unidirectional_stream hands out the next server-initiated uni
    %% id (RFC 9000 §2.1: 3, 7, 11, ...) and replies with it.
    {State, _ApSecret} = connected_for_send(),
    Ref1 = make_ref(),
    {State1, Effects1} = ?M:handle_call(self(), Ref1, open_uni, 0, State),
    ?assertEqual([{reply, self(), Ref1, {ok, 3}}], Effects1),
    Ref2 = make_ref(),
    {_State2, Effects2} = ?M:handle_call(self(), Ref2, open_uni, 0, State1),
    ?assertEqual([{reply, self(), Ref2, {ok, 7}}], Effects2).

%% The server opens no more unidirectional streams than the client's
%% initial_max_streams_uni allows (RFC 9000 §4.6): with the limit of 1 used up,
%% the open is refused and a STREAMS_BLOCKED carrying the limit goes out
%% (§19.14).
open_uni_refused_past_peer_limit_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_streams_uni, 1}]}
    ),
    {State1, _} = ?M:handle_call(self(), make_ref(), open_uni, ?NOW, State),
    Ref = make_ref(),
    {_State2, Effects} = ?M:handle_call(self(), Ref, open_uni, ?NOW, State1),
    ?assertEqual({reply, self(), Ref, {error, stream_limit}}, hd(Effects)),
    ?assertEqual(
        [{streams_blocked, uni, 1}],
        [F || {streams_blocked, _, _} = F <- sent_app_frames(Effects, ServerApSecret)]
    ).

%% A client that advertises no initial_max_streams_uni allows none (absent ->
%% 0, RFC 9000 §18.2), so even the first open is refused.
open_uni_refused_without_peer_param_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_streams_uni, 0}]}
    ),
    Ref = make_ref(),
    {_State1, Effects} = ?M:handle_call(self(), Ref, open_uni, ?NOW, State),
    ?assertEqual({reply, self(), Ref, {error, stream_limit}}, hd(Effects)).

%% A MAX_STREAMS (uni) raises the limit, so a refused open then succeeds
%% (RFC 9000 §19.11); a later one that would lower it is ignored, so the
%% raised limit still holds.
max_streams_uni_raises_server_limit_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_streams_uni, 0}]}
    ),
    Frames = [{max_streams, uni, 2}, {max_streams, uni, 1}],
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Frames, 0, ClientApSecret), State),
    Ref1 = make_ref(),
    {State2, Effects1} = ?M:handle_call(self(), Ref1, open_uni, ?NOW, State1),
    ?assertEqual([{reply, self(), Ref1, {ok, 3}}], Effects1),
    Ref2 = make_ref(),
    {State3, Effects2} = ?M:handle_call(self(), Ref2, open_uni, ?NOW, State2),
    ?assertEqual([{reply, self(), Ref2, {ok, 7}}], Effects2),
    Ref3 = make_ref(),
    {_State4, Effects3} = ?M:handle_call(self(), Ref3, open_uni, ?NOW, State3),
    ?assertEqual({reply, self(), Ref3, {error, stream_limit}}, hd(Effects3)).

%% A MAX_STREAMS (bidi) is accepted and ignored: the server opens no
%% bidirectional streams (RFC 9114 §6.1), and it does not touch the uni limit.
max_streams_bidi_ignored_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_streams_uni, 0}]}
    ),
    Datagram = app_datagram([{max_streams, bidi, 10}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Datagram, State),
    ?assertEqual(connected, ?M:phase(State1)),
    Ref = make_ref(),
    {_State2, Effects} = ?M:handle_call(self(), Ref, open_uni, ?NOW, State1),
    ?assertEqual({reply, self(), Ref, {error, stream_limit}}, hd(Effects)).

send_data_emits_stream_frame_with_fin_test() ->
    %% A finished send becomes a single STREAM frame carrying the data and FIN,
    %% and the call is acknowledged with ok.
    {State, ApSecret} = connected_for_send(),
    Ref = make_ref(),
    {_State1, Effects} = ?M:handle_send(self(), Ref, 0, ~"hello", true, ?NOW, State),
    ?assertEqual({reply, self(), Ref, ok}, hd(Effects)),
    ?assertEqual([{stream, 0, 0, ~"hello", true}], sent_stream_frames(Effects, ApSecret)).

reset_stream_sends_reset_with_final_size_test() ->
    %% reset_stream abandons the send side and emits a RESET_STREAM whose Final
    %% Size is the bytes already sent (5 from the prior send), and replies ok.
    {State, ApSecret} = connected_for_send(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", false, ?NOW, State),
    Ref = make_ref(),
    {_State2, Effects} = ?M:handle_call(self(), Ref, {reset_stream, 0, 7}, ?NOW, State1),
    ?assertEqual({reply, self(), Ref, ok}, hd(Effects)),
    ?assert(lists:member({reset_stream, 0, 7, 5}, sent_app_frames(Effects, ApSecret))).

%% Once the send side is over (FIN out, or reset already), or the stream is
%% not held at all, a local reset sends nothing: no frame may go on it, and
%% a RESET_STREAM for a pruned stream would carry a wrong final size.
reset_stream_of_an_ended_send_side_sends_nothing_test() ->
    {State, ApSecret} = connected_for_send(),
    {Finished, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", true, ?NOW, State),
    Ref = make_ref(),
    {_, E1} = ?M:handle_call(self(), Ref, {reset_stream, 0, 7}, ?NOW, Finished),
    ?assertEqual({reply, self(), Ref, ok}, hd(E1)),
    ?assertEqual([], [F || {reset_stream, _, _, _} = F <- sent_app_frames(E1, ApSecret)]),
    {Sending, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", false, ?NOW, State),
    {Reset, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, Sending),
    {_, E2} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, Reset),
    ?assertEqual([], [F || {reset_stream, _, _, _} = F <- sent_app_frames(E2, ApSecret)]),
    {_, E3} = ?M:handle_call(self(), make_ref(), {reset_stream, 4, 7}, ?NOW, State),
    ?assertEqual([], [F || {reset_stream, _, _, _} = F <- sent_app_frames(E3, ApSecret)]).

%% What was lost of a response goes out again, and the word that the client's
%% credit for it ran out, but not once its stream was reset (RFC 9000 §3.3),
%% whoever wanted that: found lost by an ACK, or as the data of a probe.
nothing_of_a_reset_stream_is_sent_again_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(#{}, #{
        transport_params => [
            {initial_max_stream_data_bidi_local, 6000}, {initial_max_data, 1 bsl 20}
        ]
    }),
    Request = app_datagram([{stream, 0, 0, ~"req", false}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {Sending, Sent} = ?M:handle_send(
        self(), make_ref(), 0, binary:copy(~"x", 9000), false, ?NOW, State1
    ),
    %% The kinds of frames that a sender may not send for a stream it has reset.
    OfStream0 = fun(Effects) ->
        lists:usort([
            element(1, Frame)
         || Frame <- sent_app_frames(Effects, ServerApSecret),
            is_tuple(Frame),
            lists:member(element(1, Frame), [stream, stream_data_blocked]),
            element(2, Frame) =:= 0
        ])
    end,
    ?assertEqual([stream, stream_data_blocked], OfStream0(Sent)),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Resent = fun(Before) ->
        %% Four small packets behind it arrived, so all that held data is lost.
        {Behind, Later} = lists:foldl(
            fun(N, {S, _}) -> ?M:handle_send(self(), make_ref(), 3, <<N>>, false, ?NOW, S) end,
            {Before, []},
            lists:seq(1, 4)
        ),
        Last = largest_app_pn(Later, ServerApSecret),
        ?assert(Last - Largest >= 4),
        Ack = app_datagram([{ack, Last, 0, 0, [], undefined}], 2, ClientApSecret),
        {State2, OnAck} = ?M:handle_datagram(?NOW + 1, ?PEER, Ack, Behind),
        {_State3, OnProbe} = ?M:handle_timeout(?NOW + 9000, pto, State2),
        OfStream0(OnAck ++ OnProbe)
    end,
    ?assertEqual([stream, stream_data_blocked], Resent(Sending)),
    {Reset, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, Sending),
    ?assertEqual([], Resent(Reset)),
    Stop = app_datagram([{stop_sending, 0, 7}], 1, ClientApSecret),
    {Stopped, _} = ?M:handle_datagram(?NOW, ?PEER, Stop, Sending),
    ?assertEqual([], Resent(Stopped)).

%% Nor what was found lost and waits for room in the congestion window as the
%% stream is reset. Another stream's data does go out then.
lost_data_that_waits_is_dropped_with_its_stream_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Requests = app_datagram(
        [{stream, Sid, 0, ~"req", false} || Sid <- [0, 4]], 0, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Requests, State),
    Send = fun(Sid, Bytes, S) ->
        ?M:handle_send(self(), make_ref(), Sid, binary:copy(~"x", Bytes), false, ?NOW, S)
    end,
    {State2, Sent} = Send(0, 100000, State1),
    {State3, _} = Send(4, 5000, State2),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Lost = app_datagram([{ack, Largest, 0, 0, [], undefined}], 1, ClientApSecret),
    {Waiting, Resent} = ?M:handle_datagram(?NOW + 1, ?PEER, Lost, State3),
    ?assert(length(sent_stream_frames(Resent, ServerApSecret)) < length(Sent) - 2),
    %% The window opens once all that went out has arrived. Which streams send then?
    Opened = fun(S, Out) ->
        Ack = ack_through(largest_app_pn(Out, ServerApSecret), 2, ClientApSecret),
        {_, Effects} = ?M:handle_datagram(?NOW + 2, ?PEER, Ack, S),
        ?assertEqual([], close_frames(Effects, ServerApSecret)),
        lists:usort([Sid || {stream, Sid, _, _, _} <- sent_stream_frames(Effects, ServerApSecret)])
    end,
    ?assert(lists:member(0, Opened(Waiting, Resent))),
    {Reset, OnReset} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW + 1, Waiting),
    ?assertEqual([4], Opened(Reset, Resent ++ OnReset)).

%% A request fully received whose response we reset stays held until its
%% owner releases it: a late write then fails and puts nothing on the wire,
%% instead of opening the stream again from offset 0 (RFC 9000 §3.1, §4.5).
reset_stream_kept_until_released_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Request = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {State2, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, State1),
    Ref = make_ref(),
    {State3, E1} = ?M:handle_send(self(), Ref, 0, ~"late", true, ?NOW, State2),
    ?assertEqual([{error, closed}], replies_for(E1, Ref)),
    ?assertEqual([], [F || {stream, 0, _, _, _} = F <- sent_app_frames(E1, ServerApSecret)]),
    ReleaseRef = make_ref(),
    {State4, E2} = ?M:handle_call(self(), ReleaseRef, {release_stream, 0}, ?NOW, State3),
    ?assertEqual([{emit, self(), {stream_released, 0}}, {reply, self(), ReleaseRef, ok}], E2),
    {_, E3} = ?M:handle_call(self(), ReleaseRef, {release_stream, 4}, ?NOW, State3),
    ?assertEqual([{emit, self(), {stream_released, 4}}, {reply, self(), ReleaseRef, ok}], E3),
    %% Released and pruned: a write still landing is dropped, not sent on a
    %% stream opened again.
    {_, E4} = ?M:handle_send(self(), make_ref(), 0, ~"later", true, ?NOW, State4),
    ?assertEqual([], [F || {stream, 0, _, _, _} = F <- sent_app_frames(E4, ServerApSecret)]).

%% A response given whole, its FIN queued behind flow control, is complete:
%% a local reset leaves it to finish (RFC 9114 §4.1.1: the peer keeps a
%% complete response).
reset_of_a_complete_response_sends_nothing_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Request = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {State2, _} = send_final(0, binary:copy(~"x", 100000), ?NOW, State1),
    {_, Effects} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, State2),
    ?assertEqual(
        [], [F || {reset_stream, _, _, _} = F <- sent_app_frames(Effects, ServerApSecret)]
    ).

%% A complete response whose FIN waits on flow control, on a stream the
%% peer then resets: the rest never goes out, so the response is not
%% complete after all, and a local reset ends our side with a RESET_STREAM.
reset_of_a_queued_response_the_peer_reset_ends_it_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Request = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {State2, Sent} = send_final(0, binary:copy(~"x", 100000), ?NOW, State1),
    %% The peer acknowledges what was sent, so the congestion window lets
    %% the next frame out, and resets its side.
    Reset = app_datagram(
        [ack_frame_through(largest_app_pn(Sent, ServerApSecret)), {reset_stream, 0, 16#10C, 3}],
        1,
        ClientApSecret
    ),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, Reset, State2),
    {_, Effects} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 16#10C}, ?NOW, State3),
    ?assertMatch(
        [{reset_stream, 0, 16#10C, _}],
        [F || {reset_stream, _, _, _} = F <- sent_app_frames(Effects, ServerApSecret)]
    ).

%% A write after the FIN went out is dropped: nothing more may go on that side.
send_after_fin_is_dropped_test() ->
    {State, ApSecret} = connected_for_send(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", true, ?NOW, State),
    {_, Effects} = ?M:handle_send(self(), make_ref(), 0, ~"more", true, ?NOW, State1),
    ?assertEqual([], [F || {stream, 0, _, _, _} = F <- sent_app_frames(Effects, ApSecret)]).

stop_sending_asks_a_sending_peer_once_test() ->
    %% A STOP_SENDING goes out for a stream the peer still sends on, once.
    {State, ClientApSecret, ApSecret} = connect_owned(),
    Open = [
        {stream, 0, 0, ~"part", false}, {stream, 4, 0, ~"whole", true}, {reset_stream, 8, 1, 0}
    ],
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram(Open, 0, ClientApSecret), State),
    Ref = make_ref(),
    {State2, Effects} = ?M:handle_call(self(), Ref, {stop_sending, 0, 7}, ?NOW, State1),
    ?assertEqual({reply, self(), Ref, ok}, hd(Effects)),
    ?assert(lists:member({stop_sending, 0, 7}, sent_app_frames(Effects, ApSecret))),
    %% None for one asked already, one whose request ended or was reset, and
    %% one that is gone.
    [
        ?assertEqual(
            {State2, [{reply, self(), Ref, ok}]},
            ?M:handle_call(self(), Ref, {stop_sending, Sid, 8}, ?NOW, State2)
        )
     || Sid <- [0, 4, 8, 12]
    ].

owner_close_sends_application_close_test() ->
    %% An owner close sends one application-variant CONNECTION_CLOSE carrying the
    %% h3 error code and reason phrase, lingers in draining with a drain timer
    %% armed, and replies ok (no {closed, _} back: the owner triggered it).
    {State, ApSecret} = connected_for_send(),
    Ref = make_ref(),
    {State1, Effects} = ?M:handle_call(self(), Ref, {close, 16#0100, ~"bye"}, ?NOW, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual({reply, self(), Ref, ok}, hd(Effects)),
    ?assertEqual([], emits(Effects)),
    ?assertMatch([_], [At || {arm_timer, drain, At} <- Effects]),
    ?assert(
        lists:member(
            {connection_close, application, 16#0100, undefined, ~"bye"},
            sent_app_frames(Effects, ApSecret)
        )
    ).

owner_close_without_reason_sends_empty_phrase_test() ->
    %% close/2 (no reason) carries an empty reason phrase.
    {State, ApSecret} = connected_for_send(),
    {State1, Effects} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assert(
        lists:member(
            {connection_close, application, 16#0100, undefined, <<>>},
            sent_app_frames(Effects, ApSecret)
        )
    ).

owner_close_before_connected_closes_silently_test() ->
    %% A close before the handshake completes (no 1-RTT keys, e.g. the
    %% connection_handler refusing on max_clients) closes the connection without
    %% sending a CONNECTION_CLOSE there are no application keys to seal one.
    #{state0 := State0} = connect(),
    {State1, Effects} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, State0),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([], sends(Effects)).

%% Once the client was sent Handshake packets, a close before the handshake
%% completes tells it in one, with APPLICATION_ERROR (RFC 9000 §10.2.3), and
%% ends the connection at once: no drain timer keeps its process.
owner_close_while_handshaking_ends_at_once_test() ->
    #{state1 := State1, server_hs_secret := ServerHsSecret, aead := Aead} = connect(),
    {State2, Effects} = ?M:handle_call(
        self(), make_ref(), {close, 16#0100, ~"handshake timeout"}, ?NOW, State1
    ),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([], [Timer || {arm_timer, _, _} = Timer <- Effects]),
    Code = roadrunner_quic_error:code_int(application_error),
    ?assertEqual(
        [{connection_close, transport, Code, 0, <<>>}],
        ?TC:frames(
            sends(Effects),
            handshake,
            #{handshake => roadrunner_quic_keys:traffic_keys(Aead, ServerHsSecret)},
            byte_size(?DCID)
        )
    ).

%% To a client not validated yet, a handshake's packets and its close stay
%% together within three times what it sent (RFC 9000 §8.1), whatever part of
%% that the certificate left.
handshake_close_keeps_the_amplification_limit_test_() ->
    [
        ?_test(assert_close_within_limit(CertSize))
     || CertSize <- lists:seq(2600, 2900, 10) ++ [100, 1000, 4000]
    ].

assert_close_within_limit(CertSize) ->
    {State0, Ctx} = new_conn([binary:copy(~"c", CertSize)]),
    {Initial, _Hello} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Initial, State0),
    {State2, Effects2} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, State1),
    ?assert(iolist_size(sends(Effects1) ++ sends(Effects2)) =< 3 * byte_size(Initial)),
    ?assertEqual(closed, ?M:phase(State2)).

%% However the connection came to close, and whatever its owner, a worker or a
%% timer asks of it by then: nothing goes out any more (RFC 9000 §10.2), and
%% the drain timer runs on.
nothing_goes_out_of_a_draining_connection_test_() ->
    Draining = draining_connections(),
    [
        {
            lists:flatten(io_lib:format("~s, then ~0p", [How, Ask])),
            fun() ->
                {State1, Effects} = ask_draining(Ask, State),
                ?assertEqual(draining, ?M:phase(State1)),
                ?assertEqual([], [
                    Effect
                 || Effect <- Effects, not lists:member(element(1, Effect), [reply, emit])
                ])
            end
        }
     || {How, State} <- Draining,
        Ask <- [
            {call, {reset_stream, 0, 7}},
            {call, {stop_sending, 4, 8}},
            {call, {release_stream, 4}},
            {call, open_uni},
            {call, {queue_data, 3, ~"late"}},
            {call, {close, 16#0100}},
            {call, {close, 16#0100, ~"again"}},
            {call, {close_when_done, 16#0100, ~""}},
            {call, {shutdown, 16#0100}},
            {handle_send, [self(), make_ref(), 0, ~"late", true, ?NOW]},
            {handle_send_finals, [[{0, ~"late"}], ?NOW]},
            {handle_send_later, [3, ~"late", ?NOW]},
            {handle_consumed, [4, 1 bsl 20, ?NOW]},
            {handle_mark, [{connection, 1 bsl 20}, ?NOW]},
            {send_on, before, [?NOW]}
        ]
    ].

%% A connection that closes has one timer. It ends with it, whatever it was
%% armed for, and nothing goes out.
any_timer_ends_a_draining_connection_test_() ->
    [
        {
            lists:flatten(io_lib:format("~s, then the ~s timer", [How, Kind])),
            fun() ->
                {State1, Effects} = ?M:handle_timeout(?NOW + 60000, Kind, State),
                ?assertEqual({closed, []}, {?M:phase(State1), Effects})
            end
        }
     || {How, State} <- draining_connections(),
        Kind <- [drain, pto, idle, ack, path, stall, unacked]
    ].

ask_draining({call, Request}, State) ->
    ?M:handle_call(self(), make_ref(), Request, ?NOW, State);
ask_draining({Function, before, Args}, State) ->
    apply(?M, Function, Args ++ [State]);
ask_draining({Function, Args}, State) ->
    apply(?M, Function, Args ++ [State]).

%% A connection in each of the ways it can begin to close, with an answered
%% request whose response is held back on stream 0, one whose body is still to
%% come on stream 4, and no unidirectional stream left to open. Its client has
%% acknowledged nothing of the response yet, for which it has a time limit.
draining_connections() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(#{send_timeout => 60000}, #{}),
    Requests = app_datagram(
        [{stream, 0, 0, ~"req", true}, {stream, 4, 0, ~"req", false}], 0, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Requests, State0),
    {State2, _} = ?M:handle_send(
        self(), make_ref(), 0, binary:copy(~"x", 100000), false, ?NOW, State1
    ),
    State = open_all_uni(State2),
    Datagram = fun(Peer, Frames) ->
        {Draining, _} = ?M:handle_datagram(
            ?NOW, Peer, app_datagram(Frames, 1, ClientApSecret), State
        ),
        Draining
    end,
    Close = {connection_close, application, 9, undefined, <<>>},
    {OwnerClosed, _} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, State),
    {ShutDown, _} = ?M:handle_call(self(), make_ref(), {shutdown, 16#0100}, ?NOW, State),
    Token = <<5:128>>,
    {Reset, _} = ?M:handle_datagram(
        ?NOW,
        ?PEER,
        <<16#40, (binary:copy(<<7>>, 30))/binary, Token/binary>>,
        addressing_client_spare(Token)
    ),
    Draining = [
        {"closed by the peer", Datagram(?PEER, [Close])},
        {"closed by a peer that has moved", Datagram(?PEER2, [Close])},
        {"reset by a peer that lost its state", Reset},
        {"closed for an error of the peer", Datagram(?PEER, [{reset_stream, 1, 7, 0}])},
        {"closed by its owner", OwnerClosed},
        {"closed by the listener", ShutDown}
    ],
    [?assertEqual({How, draining}, {How, ?M:phase(Closed)}) || {How, Closed} <- Draining],
    Draining.

open_all_uni(State) ->
    Ref = make_ref(),
    {State1, Effects} = ?M:handle_call(self(), Ref, open_uni, ?NOW, State),
    case replies_for(Effects, Ref) of
        [{ok, _Sid}] -> open_all_uni(State1);
        [{error, stream_limit}] -> State1
    end.

%% Whatever a client, the owner and the timers do, in whatever order: a
%% connection has a timer armed until it is closed, and once it closes that is
%% the end of its drain. The client moves to other addresses, acknowledges
%% little, and is silent for seconds now and then. Each run is a seed of its
%% own, with timeouts of its own.
a_connection_has_a_timer_until_it_is_closed_test_() ->
    {timeout, 60, fun() ->
        Ended = [random_connection(Seed, 60) || Seed <- lists:seq(1, 500)],
        %% The runs are worth something only if many of them close, and not all at once.
        ?assert(length([closed || closed <- Ended]) > 250)
    end}.

random_connection(Seed, Steps) ->
    _ = rand:seed(exsss, Seed),
    Idle = one_of([1000, 5000, 30000]),
    Timeouts = #{
        transport_params => roadrunner_quic_transport_params:set(
            max_idle_timeout, Idle, transport_params()
        ),
        send_timeout => one_of([1000, 5000, 60000, infinity]),
        send_stall => one_of([infinity, {5000, 16#010C}])
    },
    {State, Effects, ClientApSecret, _ServerApSecret} = connect_owned_effects(Timeouts, #{}),
    random_steps(Steps, 0, 0, #{}, ClientApSecret, watched(Seed, start, Effects, State, none)).

one_of(List) ->
    lists:nth(rand:uniform(length(List)), List).

random_steps(0, _Now, _PN, _Sent, _Secret, {State, _Armed}) ->
    ?M:phase(State);
random_steps(Left, Now, PN, Sent, Secret, {State, {_Kind, Due} = Armed}) ->
    At = Now + rand:uniform(one_of([10000 | lists:duplicate(9, 30)])),
    %% What is due by then comes first.
    Ask =
        case Due - ?NOW =< At of
            true -> timer;
            false -> random_ask(PN, Sent, Secret)
        end,
    {{State1, Effects}, PN1, Sent1, Now1} =
        case Ask of
            {client, From, Datagram, SentNow} ->
                {?M:handle_datagram(?NOW + At, From, Datagram, State), PN + 1, SentNow, At};
            timer ->
                {Kind, Deadline} = Armed,
                Fired = max(Now, Deadline - ?NOW),
                {?M:handle_timeout(?NOW + Fired, Kind, State), PN, Sent, Fired};
            {call, Request} ->
                Ref = make_ref(),
                {?M:handle_call(self(), Ref, Request, ?NOW + At, State), PN, Sent, At};
            {Function, Args} ->
                {apply(?M, Function, Args ++ [?NOW + At, State]), PN, Sent, At}
        end,
    Before =
        case Ask of
            timer -> none;
            _ -> Armed
        end,
    case watched(Ask, ?M:phase(State), Effects, State1, Before) of
        closed -> closed;
        Watched -> random_steps(Left - 1, Now1, PN1, Sent1, Secret, Watched)
    end.

%% The timer as the process has it after these effects.
watched(Ask, Phase, Effects, State, Before) ->
    {State1, Effects1} =
        case lists:member(send_on, Effects) of
            true -> sent_on(State, Effects);
            false -> {State, Effects}
        end,
    Armed = lists:foldl(
        fun
            ({arm_timer, Kind, At}, _) -> {Kind, At};
            (_Effect, Last) -> Last
        end,
        Before,
        Effects1
    ),
    case ?M:phase(State1) of
        closed ->
            closed;
        draining ->
            ?assertMatch({drain, _}, Armed, {Phase, Ask}),
            {State1, Armed};
        _ ->
            ?assertMatch({_, _}, Armed, {Phase, Ask}),
            {State1, Armed}
    end.

%% A send pass that is to go on goes on at once.
sent_on(State, Effects) ->
    {State1, More} = ?M:send_on(?NOW, State),
    case lists:member(send_on, More) of
        true -> sent_on(State1, Effects ++ More);
        false -> {State1, Effects ++ More}
    end.

random_ask(PN, Sent, Secret) ->
    Sid = 4 * (rand:uniform(4) - 1),
    Bytes = binary:copy(~"x", rand:uniform(3000)),
    case rand:uniform(20) of
        N when N =< 8 ->
            {Frames, Sent1} = random_frames(rand:uniform(3), Sid, Sent),
            From = one_of([?PEER2, ?PEER3 | lists:duplicate(10, ?PEER)]),
            {client, From, app_datagram(Frames, PN, Secret), Sent1};
        N when N =< 12 ->
            timer;
        13 ->
            {handle_send, [self(), make_ref(), Sid, Bytes, rand:uniform(2) =:= 1]};
        14 ->
            {handle_send_finals, [[{Sid, Bytes}]]};
        15 ->
            {handle_send_later, [3, ~"later"]};
        16 ->
            {handle_consumed, [Sid, rand:uniform(1 bsl 20)]};
        N ->
            Requests =
                case N of
                    20 ->
                        [{close, 16#0100}, {close_when_done, 16#0100, ~""}, {shutdown, 16#0100}];
                    _ ->
                        [
                            {reset_stream, Sid, 7},
                            {stop_sending, Sid, 8},
                            {release_stream, Sid},
                            open_uni,
                            {queue_data, 3, Bytes}
                        ]
                end,
            {call, lists:nth(rand:uniform(length(Requests)), Requests)}
    end.

%% Frames that a client may send, with what it has sent of each stream so far.
random_frames(0, _Sid, Sent) ->
    {[], Sent};
random_frames(N, Sid, Sent) ->
    {Offset, Ended} = maps:get(Sid, Sent, {0, false}),
    {Frame, Sent1} =
        case rand:uniform(16) of
            K when K =< 6, not Ended ->
                Fin = K =< 3,
                {{stream, Sid, Offset, ~"request", Fin}, Sent#{Sid => {Offset + 7, Fin}}};
            7 when not Ended ->
                {{reset_stream, Sid, 7, Offset}, Sent#{Sid => {Offset, true}}};
            8 when is_map_key(Sid, Sent) ->
                {{stop_sending, Sid, 7}, Sent};
            9 ->
                {{ack, rand:uniform(20), 0, rand:uniform(5), [], undefined}, Sent};
            10 ->
                {{max_data, rand:uniform(1 bsl 22)}, Sent};
            11 ->
                {{path_challenge, <<N:64>>}, Sent};
            12 ->
                Application = {connection_close, application, 16#0100, undefined, <<>>},
                {Application, Sent};
            13 ->
                %% An error: this id was never given.
                {{retire_connection_id, 99}, Sent};
            _ ->
                {ping, Sent}
        end,
    {Frames, Sent2} = random_frames(N - 1, Sid, Sent1),
    {[Frame | Frames], Sent2}.

shutdown_sends_application_close_before_replying_test() ->
    %% The listener's shutdown call sends one application CONNECTION_CLOSE
    %% with the given code and lingers in draining, as an owner close does,
    %% but replies only after the close: the listener closes the socket
    %% once answered. The owner did not make this close, so it is told.
    {State, ApSecret} = connected_for_send(),
    Ref = make_ref(),
    {State1, Effects} = ?M:handle_call(self(), Ref, {shutdown, 16#0100}, ?NOW, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertMatch([{send, _}, {reply, _, Ref, ok} | _], Effects),
    ?assertEqual([{emit, self(), {closed, {local, shutdown}}}], emits(Effects)),
    ?assertEqual(
        [{connection_close, application, 16#0100, undefined, <<>>}],
        sent_app_frames(Effects, ApSecret)
    ).

shutdown_cuts_a_graceful_close_short_test() ->
    %% A graceful close still held by an unsent response is overtaken by the
    %% shutdown: its close goes out now, with the shutdown's code, and the
    %% owner hears the shutdown's `{closed, _}`. Nothing more comes once
    %% the drain window elapses.
    {State, _ClientApSecret, ServerApSecret, _Largest} = held_response_closing(),
    {State1, Effects} = ?M:handle_call(self(), make_ref(), {shutdown, 16#0100}, ?NOW, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual(
        [{connection_close, application, 16#0100, undefined, <<>>}],
        close_frames(Effects, ServerApSecret)
    ),
    ?assertEqual([{emit, self(), {closed, {local, shutdown}}}], emits(Effects)),
    {_State2, Drained} = ?M:handle_timeout(?NOW + 60000, drain, State1),
    ?assertEqual([], emits(Drained)).

shutdown_of_unestablished_or_closing_connection_only_replies_test() ->
    %% Still handshaking there are no 1-RTT keys to seal a close with, and a
    %% connection already closing sent its close: the call is just answered.
    #{state0 := Handshaking} = connect(),
    {Connected, _ApSecret} = connected_for_send(),
    {Closing, _} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, Connected),
    [
        begin
            Ref = make_ref(),
            ?assertEqual(
                {State, [{reply, self(), Ref, ok}]},
                ?M:handle_call(self(), Ref, {shutdown, 16#0100}, ?NOW, State)
            )
        end
     || State <- [Handshaking, Closing]
    ].

send_data_without_fin_leaves_stream_open_test() ->
    %% A non-final send carries Fin = false (used for the control stream's
    %% SETTINGS, which keeps the stream open).
    {State, ApSecret} = connected_for_send(),
    {_State1, Effects} = ?M:handle_send(self(), make_ref(), 3, ~"settings", false, ?NOW, State),
    ?assertEqual([{stream, 3, 0, ~"settings", false}], sent_stream_frames(Effects, ApSecret)).

send_data_multi_call_advances_offset_test() ->
    %% Successive sends on one stream advance the stream offset; the FIN rides
    %% the final write.
    {State, ApSecret} = connected_for_send(),
    {State1, E1} = ?M:handle_send(self(), make_ref(), 0, ~"foo", false, ?NOW, State),
    ?assertEqual([{stream, 0, 0, ~"foo", false}], sent_stream_frames(E1, ApSecret)),
    {_State2, E2} = ?M:handle_send(self(), make_ref(), 0, ~"bar", true, ?NOW, State1),
    ?assertEqual([{stream, 0, 3, ~"bar", true}], sent_stream_frames(E2, ApSecret)).

send_data_slices_large_payload_test() ->
    %% A payload larger than the per-packet budget is sliced across datagrams
    %% (one STREAM frame each), offsets contiguous, FIN on the last slice, and
    %% the bytes reassemble to the original. Each slice fills toward the
    %% 1200-byte datagram, so the first slice carries well past the bytes an
    %% old fixed 1000-byte budget would have allowed.
    {State, ApSecret} = connected_for_send(),
    Payload = binary:copy(~"x", 2500),
    {_State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, true, ?NOW, State),
    Frames = sent_stream_frames(Effects, ApSecret),
    Sizes = [byte_size(D) || {stream, 0, _, D, _} <- Frames],
    ?assert(length(Frames) > 1),
    ?assert(hd(Sizes) > 1000),
    ?assertEqual(expected_offsets(0, Sizes), [Off || {stream, 0, Off, _, _} <- Frames]),
    ?assertEqual([false, false, true], [Fin || {stream, 0, _, _, Fin} <- Frames]),
    ?assertEqual(Payload, iolist_to_binary([D || {stream, 0, _, D, _} <- Frames])).

send_blocked_by_exhausted_send_window_test() ->
    %% Send-side flow control (RFC 9000 §4.1): across ACK-paced rounds (which grow
    %% the congestion window past the flow window) the server sends at most the
    %% client's advertised 800000-byte initial_max_data / initial_max_stream_data
    %% (see roadrunner_quic_test_client), proving the cap is sourced from the peer
    %% rather than roadrunner_quic_flow's 786432 default.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Window = 800000,
    Payload = binary:copy(~"x", Window + 1000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    {Sent, _State2, _AckPN} = flush_with_acks(State1, Effects, ServerApSecret, ClientApSecret, 0),
    ?assertEqual(Window, byte_size(Sent)).

send_resumes_after_max_data_and_max_stream_data_test() ->
    %% After the send window fills (RFC 9000 §4.1), the peer's MAX_DATA /
    %% MAX_STREAM_DATA grants raise the connection and per-stream send limits and
    %% the rest of the payload reaches the wire on the following ACK-paced rounds.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Window = 800000,
    Payload = binary:copy(~"x", Window + 1000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    {Sent1, State2, AckPN} = flush_with_acks(State1, Effects, ServerApSecret, ClientApSecret, 0),
    ?assertEqual(Window, byte_size(Sent1)),
    Grant = app_datagram(
        [{max_data, Window * 2}, {max_stream_data, 0, Window * 2}], AckPN, ClientApSecret
    ),
    {State3, E3} = ?M:handle_datagram(?NOW, ?PEER, Grant, State2),
    {Sent2, _State4, _} = flush_with_acks(State3, E3, ServerApSecret, ClientApSecret, AckPN + 1),
    ?assert(byte_size(Sent2) > 0),
    ?assertEqual(byte_size(Payload), byte_size(Sent1) + byte_size(Sent2)).

send_window_exhaustion_emits_blocked_frames_test() ->
    %% RFC 9000 §4.1 / §19.12-13: when a send fills the connection and
    %% per-stream limits, the server signals each once with DATA_BLOCKED /
    %% STREAM_DATA_BLOCKED carrying the limit it hit, so the peer knows to
    %% grant more credit.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Window = 800000,
    Payload = binary:copy(~"x", Window + 1000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Frames = flush_app_frames(State1, Effects, ServerApSecret, ClientApSecret, 0),
    ?assertEqual([{data_blocked, Window}], [F || {data_blocked, _} = F <- Frames]),
    ?assertEqual(
        [{stream_data_blocked, 0, Window}], [F || {stream_data_blocked, _, _} = F <- Frames]
    ).

congestion_window_caps_first_burst_test() ->
    %% A payload far larger than the initial congestion window is capped at about
    %% one window on the first pass, with no ACKs yet to grow it (RFC 9002 §7).
    {State, ServerApSecret} = connected_for_send(),
    Payload = binary:copy(~"x", 100000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Sent = iolist_to_binary([
        D
     || {stream, 0, _, D, _} <- sent_stream_frames(Effects, ServerApSecret)
    ]),
    ?assert(byte_size(Sent) < byte_size(Payload)),
    %% Initial window 12000 bytes; the strict-< gate allows one datagram overshoot.
    ?assert(byte_size(Sent) =< 12000 + 1200),
    ?assertEqual(12000, ?M:cwnd(State1)).

ack_grows_congestion_window_test() ->
    %% Acknowledging in-flight packets grows the window in slow start (RFC 9002
    %% §7.3.1); a duplicate ACK that acknowledges nothing new does not.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Largest = largest_app_pn(Effects, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 0, ClientApSecret),
    {State2, _E2} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    Grown = ?M:cwnd(State2),
    ?assert(Grown > ?M:cwnd(State1)),
    Dup = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 1, ClientApSecret),
    {State3, _E3} = ?M:handle_datagram(?NOW, ?PEER, Dup, State2),
    ?assertEqual(Grown, ?M:cwnd(State3)).

loss_halves_congestion_window_test() ->
    %% A gap ACK that acknowledges only the largest packet leaves the older
    %% packets past the packet threshold, so they are declared lost and the window
    %% halves (RFC 9002 §7.3.2).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Largest = largest_app_pn(Effects, ServerApSecret),
    Gap = app_datagram([{ack, Largest, 0, 0, [], undefined}], 0, ClientApSecret),
    {State2, _E2} = ?M:handle_datagram(?NOW, ?PEER, Gap, State1),
    ?assert(?M:cwnd(State2) < ?M:cwnd(State1)).

ack_only_datagram_not_congestion_controlled_test() ->
    %% A datagram carrying only an ACK is not ack-eliciting, so the congestion
    %% window never gates it (RFC 9002 §7): the gate short-circuits on
    %% not-ack-eliciting before consulting the window, full or not. Two peer
    %% PINGs with no server data to send make the ACK due at once, in exactly
    %% such an ACK-only datagram.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 0, ClientApSecret), State),
    {_State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 1, ClientApSecret), State1
    ),
    ?assert(lists:any(fun is_ack/1, sent_app_frames(Effects, ServerApSecret))).

%% RFC 9000 §13.2.1: a 1-RTT ACK may wait for data to ride with. One PING
%% sends nothing and arms the ACK timer; when it fires the ACK goes out alone,
%% reporting how long the PING waited (20 ms in 8 µs units, the default
%% ack_delay_exponent of 3).
delayed_ack_waits_then_goes_out_on_timer_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 0, ClientApSecret), State
    ),
    ?assertEqual([], sends(Effects)),
    ?assertEqual([?NOW + 20], [At || {arm_timer, ack, At} <- Effects]),
    {_State2, Fired} = ?M:handle_timeout(?NOW + 20, ack, State1),
    ?assertMatch(
        [{ack, 0, 2500, 0, [], undefined}],
        [F || {ack, _, _, _, _, _} = F <- sent_app_frames(Fired, ServerApSecret)]
    ).

%% A packet past a gap (a lost packet before it) is acknowledged at once, so
%% the peer learns of the loss without waiting (RFC 9000 §13.2.1).
out_of_order_packet_acked_at_once_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {_State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 3, ClientApSecret), State
    ),
    ?assert(lists:any(fun is_ack/1, sent_app_frames(Effects, ServerApSecret))).

%% A waiting ACK rides in the next packet that carries data.
delayed_ack_rides_with_data_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 0, ClientApSecret), State
    ),
    ?assertEqual([], sends(Effects)),
    {_State2, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"reply", true, ?NOW + 1, State1),
    Frames = sent_app_frames(Sent, ServerApSecret),
    ?assert(lists:any(fun is_ack/1, Frames)),
    ?assert(lists:any(fun(F) -> element(1, F) =:= stream end, Frames)).

%% An ACK timer that fires once the connection is closing sends nothing.
ack_timeout_while_draining_sends_nothing_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 0, ClientApSecret), State),
    Close = app_datagram([{connection_close, application, 0, undefined, <<>>}], 1, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    {State3, Effects} = ?M:handle_timeout(?NOW + 20, ack, State2),
    ?assertEqual({closed, []}, {?M:phase(State3), Effects}).

%% RFC 9002 §7: ACK-only packets are not congestion controlled. With the window
%% full of unacknowledged data, a due ACK still goes out on its own instead of
%% waiting behind the stream data it would have ridden with, which the window
%% holds back.
ack_goes_out_alone_when_window_blocks_data_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(
        self(), make_ref(), 0, binary:copy(~"x", 100000), false, ?NOW, State
    ),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], 0, ClientApSecret), State1),
    {_State3, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([ping], 1, ClientApSecret), State2
    ),
    Frames = sent_app_frames(Effects, ServerApSecret),
    ?assert(lists:any(fun is_ack/1, Frames)),
    ?assertEqual([], [F || {stream, _, _, _, _} = F <- Frames]).

%% What the full window holds back is not even built: a pass with nothing else
%% to send protects no packet, and one with a due ACK only that.
full_window_builds_no_packet_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4], 0, State, ClientApSecret),
    {{State2, Sent}, First} = protected(fun() ->
        send_final(0, binary:copy(~"x", 100000), ?NOW, State1)
    end),
    ?assertEqual(length(sends(Sent)), First),
    ?assertMatch(
        {{_, [{arm_timer, _, _}]}, 0},
        protected(fun() -> send_final(4, ~"response", ?NOW, State2) end)
    ),
    [Ping1, Ping2] = [app_datagram([ping], PN, ClientApSecret) || PN <- [2, 3]],
    {{State3, _}, 0} = protected(fun() -> ?M:handle_datagram(?NOW, ?PEER, Ping1, State2) end),
    ?assertMatch(
        {{_, [{send, _} | _]}, 1},
        protected(fun() -> ?M:handle_datagram(?NOW, ?PEER, Ping2, State3) end)
    ).

%% With room for hundreds of packets in the congestion window, a pass hands over
%% 32 at a time, and goes on once they are out until the window is full.
wide_window_goes_out_in_steps_test() ->
    {State, PN, ClientApSecret, ServerApSecret} = widened(),
    Window = ?M:cwnd(State),
    {State1, _} = open_requests([4], PN, State, ClientApSecret),
    {_, Steps} = all_steps(
        send_final(4, binary:copy(~"x", 2 * Window), ?NOW, State1)
    ),
    [Last | Full] = lists:reverse([sends(Step) || Step <- Steps]),
    ?assert(length(Full) > 2),
    ?assertEqual([32], lists:usort([length(Step) || Step <- Full])),
    ?assert(length(Last) < 32),
    ?assert(iolist_size([Last | Full]) >= Window),
    %% Not a byte is left out in between.
    ?assert(
        lists:foldl(
            fun({stream, 4, Offset, Data, false}, Offset) -> Offset + byte_size(Data) end,
            0,
            lists:append([sent_stream_frames(Step, ServerApSecret) || Step <- Steps])
        ) > 0
    ).

%% From one packet fewer to one more than go out at once: after exactly as many
%% there is nothing left to go on with.
pass_of_one_step_test() ->
    {State, PN, ClientApSecret, _ServerApSecret} = widened(),
    {State1, _} = open_requests([4], PN, State, ClientApSecret),
    Counts = [
        begin
            {_, Steps} = all_steps(send_final(4, binary:copy(~"x", Size), ?NOW, State1)),
            [length(sends(Step)) || Step <- Steps]
        end
     || Size <- lists:seq(35800, 38200, 200)
    ],
    ?assertEqual([[31], [32, 0], [32, 1]], lists:usort(Counts)).

%% A response that ends in a step earns the client credit for a stream more. It
%% goes out with the next step, not with 32 packets more in this one.
credit_for_streams_goes_out_with_the_next_step_test() ->
    {State, PN, ClientApSecret, ServerApSecret} = widened(),
    {State1, _} = open_requests([4, 8, 12], PN, State, ClientApSecret),
    {State2, Steps} = all_steps(
        send_final(12, binary:copy(~"x", 500000), ?NOW, State1)
    ),
    %% It waits for the window, and goes ahead of the large one then.
    {State3, [Waits]} = all_steps(send_final(4, ~"small", ?NOW, State2)),
    ?assertEqual([], sends(Waits)),
    Largest = largest_app_pn(lists:append(Steps), ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], PN + 3, ClientApSecret),
    {_, [First, Second | _]} = all_steps(?M:handle_datagram(?NOW, ?PEER, Ack, State3)),
    ?assertEqual([32, 32], [length(sends(Step)) || Step <- [First, Second]]),
    ?assertMatch([{stream, 4, 0, ~"small", true} | _], sent_stream_frames(First, ServerApSecret)),
    Credit = fun(Step) ->
        [Max || {max_streams, bidi, Max} <- sent_app_frames(Step, ServerApSecret)]
    end,
    ?assertEqual([[], [5]], [Credit(Step) || Step <- [First, Second]]).

%% Nothing more goes out on a connection that closed meanwhile.
send_on_after_a_close_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Close = app_datagram([{connection_close, application, 0, undefined, <<>>}], 0, ClientApSecret),
    {Closed, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    ?assertEqual(draining, ?M:phase(Closed)),
    ?assertEqual({Closed, []}, ?M:send_on(?NOW, Closed)).

%% A connection that has answered a request on stream 0, acknowledged window by
%% window, so that the next response finds a wide one, and the number of the
%% client's next packet.
widened() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0], 0, State, ClientApSecret),
    Sent = send_final(0, binary:copy(~"x", 200000), ?NOW, State1),
    {State2, PN} = acknowledged(all_steps(Sent), 1, ClientApSecret, ServerApSecret),
    {State2, PN, ClientApSecret, ServerApSecret}.

acknowledged({State, Steps}, PN, ClientApSecret, ServerApSecret) ->
    case lists:append(Steps) of
        [{send, _} | _] = Effects ->
            Largest = largest_app_pn(Effects, ServerApSecret),
            Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], PN, ClientApSecret),
            Next = all_steps(?M:handle_datagram(?NOW, ?PEER, Ack, State)),
            acknowledged(Next, PN + 1, ClientApSecret, ServerApSecret);
        _ ->
            {State, PN}
    end.

%% The effects of a send pass, and of the steps it goes on with.
all_steps({State, Effects}) ->
    case lists:member(send_on, Effects) of
        true ->
            {State1, More} = all_steps(?M:send_on(?NOW, State)),
            {State1, [Effects | More]};
        false ->
            {State, [Effects]}
    end.

%% Small responses go out in one packet, in the order of their streams. The
%% requests are over with them.
small_responses_share_a_packet_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    ?assertEqual(0, ?M:open_requests(State)),
    {State1, _} = open_requests([0, 4], 0, State, ClientApSecret),
    ?assertEqual(2, ?M:open_requests(State1)),
    {State2, Effects} = ?M:handle_send_finals([{4, ~"b"}, {0, ~"a"}], ?NOW, State1),
    ?assertEqual(0, ?M:open_requests(State2)),
    ?assertMatch([_], sends(Effects)),
    ?assertEqual(
        [{stream, 0, 0, ~"a", true}, {stream, 4, 0, ~"b", true}],
        sent_stream_frames(Effects, ServerApSecret)
    ).

%% What a small response leaves of its packet goes to the next stream, up to
%% the limit of 1200 bytes, but not for a slice hardly longer than its header.
packet_is_filled_with_the_next_stream_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4], 0, State, ClientApSecret),
    Sent = fun(Size) ->
        {_, Effects} = ?M:handle_send_finals(
            [{0, binary:copy(~"a", Size)}, {4, binary:copy(~"b", 3000)}], ?NOW, State1
        ),
        [First | _] = Datagrams = sends(Effects),
        ?assertEqual(
            #{0 => Size, 4 => 3000}, delivered(sent_stream_frames(Effects, ServerApSecret))
        ),
        {length(Datagrams), byte_size(First), [
            Sid
         || {stream, Sid, _, _, _} <- sent_stream_frames([{send, First}], ServerApSecret)
        ]}
    end,
    ?assertEqual({3, 1200, [0, 4]}, Sent(300)),
    ?assertMatch({4, _, [0]}, Sent(1120)).

%% A stream that waits for credit of its own does not hold up the ones behind
%% it, in the same packet either.
packet_goes_on_past_a_stream_without_credit_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_stream_data_bidi_local, 100}]}
    ),
    {State1, _} = open_requests([0, 4], 0, State, ClientApSecret),
    {_, Effects} = ?M:handle_send_finals(
        [{0, binary:copy(~"a", 300)}, {4, ~"b"}], ?NOW, State1
    ),
    ?assertMatch([_], sends(Effects)),
    ?assertEqual(
        [
            {stream, 0, 0, binary:copy(~"a", 100), false},
            {stream_data_blocked, 0, 100},
            {stream, 4, 0, ~"b", true}
        ],
        [F || F <- sent_app_frames(Effects, ServerApSecret), not is_ack(F)]
    ).

%% No datagram is larger than 1200 bytes (RFC 9000 §14), whatever the
%% responses' sizes, and wherever the client's credit ends: the frame that says
%% so needs room as well.
datagrams_stay_within_the_path_limit_test_() ->
    {timeout, 60, fun() ->
        Sizes = [0, 1, 63, 64, 500, 1100, 1140, 1165, 1170, 2400],
        [
            begin
                {State, ClientApSecret, ServerApSecret} = connect_owned(
                    #{}, #{transport_params => [{Limit, Credit}]}
                ),
                {State1, _} = open_requests([0, 4, 8], 0, State, ClientApSecret),
                {_, Effects} = ?M:handle_send_finals(
                    [{Sid, binary:copy(~"x", Size)} || {Sid, Size} <- [{0, A}, {4, B}, {8, 40}]],
                    ?NOW,
                    State1
                ),
                ?assertEqual([], [D || D <- sends(Effects), byte_size(D) > 1200]),
                Sent = delivered(sent_stream_frames(Effects, ServerApSecret)),
                ?assertEqual(credited(Limit, Credit, [{0, A}, {4, B}, {8, 40}]), Sent)
            end
         || Limit <- [initial_max_data, initial_max_stream_data_bidi_local],
            Credit <- lists:seq(1130, 1180, 7) ++ [1300, 3000, 100000],
            A <- Sizes,
            B <- [40, 1150]
        ]
    end}.

%% A lost packet brings the frames of all its streams again.
lost_shared_packet_is_sent_again_whole_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4], 0, State, ClientApSecret),
    {State2, Effects} = ?M:handle_send_finals([{0, ~"a"}, {4, ~"b"}], ?NOW, State1),
    Lost = sent_stream_frames(Effects, ServerApSecret),
    ?assertMatch([_, _], Lost),
    PN = largest_app_pn(Effects, ServerApSecret),
    %% Three packets behind it are acknowledged (RFC 9002 §6.1.1).
    State3 = lists:foldl(
        fun(Sid, S0) ->
            {S1, _} = open_requests([Sid], Sid, S0, ClientApSecret),
            {S2, _} = send_final(Sid, ~"later", ?NOW, S1),
            S2
        end,
        State2,
        [8, 12, 16]
    ),
    Ack = {ack, PN + 3, 0, 2, [], undefined},
    {_, Again} = ?M:handle_datagram(
        ?NOW + 1, ?PEER, app_datagram([Ack], 100, ClientApSecret), State3
    ),
    ?assertEqual(Lost, lists:sort(sent_stream_frames(Again, ServerApSecret))).

%% The bytes of each stream among STREAM frames, each byte sent once.
delivered(Frames) ->
    lists:foldl(
        fun({stream, Sid, Offset, Data, _Fin}, Acc) ->
            ?assertEqual(Offset, maps:get(Sid, Acc, 0)),
            Acc#{Sid => Offset + byte_size(Data)}
        end,
        #{},
        Frames
    ).

%% What the client's credit lets out of the responses, in order. An empty one
%% is a FIN alone, which needs none.
credited(initial_max_stream_data_bidi_local, Credit, Responses) ->
    #{Sid => min(Size, Credit) || {Sid, Size} <- Responses};
credited(initial_max_data, _Credit, []) ->
    #{};
credited(initial_max_data, Credit, [{Sid, Size} | Rest]) ->
    Sent = min(Size, Credit),
    Left = credited(initial_max_data, Credit - Sent, Rest),
    case Sent > 0 orelse Size =:= 0 of
        true -> Left#{Sid => Sent};
        false -> Left
    end.

%% What `Fun` returns, and how many datagrams it protected.
protected(Fun) ->
    MFA = {roadrunner_quic_send, datagram, 3},
    {module, _} = code:ensure_loaded(roadrunner_quic_send),
    Test = self(),
    Tracer = spawn_link(fun() -> count_calls(Test, 0) end),
    1 = erlang:trace_pattern(MFA, true, []),
    1 = erlang:trace(Test, true, [call, {tracer, Tracer}]),
    Result = Fun(),
    1 = erlang:trace(Test, false, [call]),
    _ = erlang:trace_pattern(MFA, false, []),
    Delivered = erlang:trace_delivered(Test),
    receive
        {trace_delivered, Test, Delivered} -> Tracer ! stop
    end,
    receive
        {Tracer, Calls} -> {Result, Calls}
    end.

count_calls(Test, N) ->
    receive
        {trace, Test, call, _} -> count_calls(Test, N + 1);
        stop -> Test ! {self(), N}
    end.

%% A MAX_STREAM_DATA that overtakes its stream's first STREAM frame opens the
%% stream (RFC 9000 §3.2) and its credit counts: dropped, the response would
%% wait for it for good.
early_max_stream_data_opens_the_stream_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_stream_data_bidi_local, 0}]}
    ),
    Grant = app_datagram([{max_stream_data, 4, 100}], 0, ClientApSecret),
    {State1, E1} = ?M:handle_datagram(?NOW, ?PEER, Grant, State),
    ?assertEqual([], emits(E1)),
    Request = app_datagram([{stream, 4, 0, ~"req", true}], 1, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Request, State1),
    ?assertEqual([{emit, self(), {stream_data, 4, ~"req", true}}], emits(E2)),
    {_State3, E3} = send_final(4, ~"response", ?NOW, State2),
    ?assertEqual([{stream, 4, 0, ~"response", true}], sent_stream_frames(E3, ServerApSecret)).

%% One that comes after its stream is done, and one for a stream the server
%% opened and has not written to, change nothing.
late_max_stream_data_ignored_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0], 0, State, ClientApSecret),
    {State2, _} = send_final(0, ~"ok", ?NOW, State1),
    {State3, _} = ?M:handle_call(self(), make_ref(), open_uni, ?NOW, State2),
    Late = [{max_stream_data, 0, 100}, {stop_sending, 0, 7}, {max_stream_data, 3, 100}],
    {State4, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Late, 1, ClientApSecret), State3
    ),
    ?assertEqual([], emits(Effects)),
    ?assertEqual(connected, ?M:phase(State4)).

%% Opening a stream this way counts against the stream limit (RFC 9000 §4.6).
early_frames_past_the_stream_limit_close_test() ->
    lists:foreach(
        fun(Frame) ->
            {State, ClientApSecret, _ServerApSecret} = connect_owned(),
            {State1, Effects} = ?M:handle_datagram(
                ?NOW, ?PEER, app_datagram([Frame], 0, ClientApSecret), State
            ),
            ?assertEqual(draining, ?M:phase(State1)),
            ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(Effects))
        end,
        [
            {max_stream_data, 4 * ?MAX_STREAMS_BIDI, 100},
            {stop_sending, 4 * ?MAX_STREAMS_BIDI, 7}
        ]
    ).

%% A request stream finishes both ways (client FIN received, server response +
%% FIN sent) and is pruned. A later STREAM frame for that id carrying data past
%% its final size would be a final_size_error and close the connection if the
%% stream were still tracked; pruned and guarded as closed (RFC 9000 §3) it is
%% ignored and the connection stays up.
terminal_stream_is_pruned_and_late_frame_ignored_test() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    Req = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Req, State0),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"resp", true, ?NOW, State1),
    Late = app_datagram([{stream, 0, 100, ~"late", false}], 1, ClientApSecret),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, Late, State2),
    ?assertEqual(connected, ?M:phase(State3)).

%% After a stream is pruned, a genuinely new request on a higher id (above the
%% per-type high-water) still opens normally.
new_stream_after_prune_opens_test() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    Req0 = app_datagram([{stream, 0, 0, ~"a", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Req0, State0),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"r", true, ?NOW, State1),
    Req4 = app_datagram([{stream, 4, 0, ~"b", true}], 1, ClientApSecret),
    {_State3, Effects} = ?M:handle_datagram(?NOW, ?PEER, Req4, State2),
    ?assertEqual([{stream_data, 4, ~"b", true}], [E || {emit, _Owner, E} <- Effects]).

%% RFC 9000 §3.2: opening a stream opens every lower one of its type, so a
%% request whose first packet arrives after a higher stream's (its own was
%% lost and resent) is still a new stream: it opens and its data is delivered,
%% not dropped as if it had been pruned. Stream 8 arriving first skips 0 and 4.
reordered_lower_stream_opens_test() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    Req8 = app_datagram([{stream, 8, 0, ~"c", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Req8, State0),
    Req0 = app_datagram([{stream, 0, 0, ~"a", true}], 1, ClientApSecret),
    {State2, Effects0} = ?M:handle_datagram(?NOW, ?PEER, Req0, State1),
    ?assertEqual(
        [{stream_data, 0, ~"a", true}], [E || {emit, _, E} <- Effects0]
    ),
    Req4 = app_datagram([{stream, 4, 0, ~"b", true}], 2, ClientApSecret),
    {_State3, Effects4} = ?M:handle_datagram(?NOW, ?PEER, Req4, State2),
    ?assertEqual(
        [{stream_data, 4, ~"b", true}], [E || {emit, _, E} <- Effects4]
    ).

%% A late/reordered RESET_STREAM for a pruned stream is ignored as closed
%% (RFC 9000 §3), not recreated; the connection stays up.
reset_for_pruned_stream_ignored_test() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    Req = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Req, State0),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"resp", true, ?NOW, State1),
    Rst = app_datagram([{reset_stream, 0, 7, 3}], 1, ClientApSecret),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, Rst, State2),
    ?assertEqual(connected, ?M:phase(State3)).

%% --- deferred-ack backpressure (W3): park on a stalled stream, release on
%% drain or on the stream/connection going away (so the worker never hangs) ---

%% A payload larger than the initial congestion window cannot fully flush in one
%% pass, so handle_send WITHHOLDS the reply (the worker blocks) while the
%% credit-permitted bytes still go out. This is the primary backpressure branch.
stalled_send_parks_reply_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {_State1, Effects} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(Effects, Ref)),
    ?assertNotEqual([], sent_stream_frames(Effects, ServerApSecret)).

%% A small send that fully drains in one pass is NOT parked: it replies ok
%% immediately, exactly as before the fix (the healthy/common path).
small_send_not_parked_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    {_State1, Effects} = ?M:handle_send(self(), Ref, 0, ~"hi", true, ?NOW, State),
    ?assertEqual([ok], replies_for(Effects, Ref)).

%% The owner's own write is answered at once on any stream, however little of
%% it goes out: here the client's stream window lets none of a request stream's
%% through, and the congestion window not all of a control stream's. What is
%% held goes out as the credit comes.
queued_data_is_answered_at_once_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_stream_data_bidi_local, 0}]}
    ),
    Open = app_datagram([{stream, 0, 0, ~"r", false}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Open, State),
    Ref = make_ref(),
    {State2, E2} = ?M:handle_call(self(), Ref, {queue_data, 0, ~"held"}, ?NOW, State1),
    ?assertEqual([ok], replies_for(E2, Ref)),
    ?assertEqual([], sent_stream_frames(E2, ServerApSecret)),
    Grant = app_datagram([{max_stream_data, 0, 100}], 1, ClientApSecret),
    {_State3, E3} = ?M:handle_datagram(?NOW, ?PEER, Grant, State2),
    ?assertMatch([{stream, 0, 0, ~"held", false}], sent_stream_frames(E3, ServerApSecret)),

    {Wide, _, WideSecret} = connect_owned(),
    {_, E4} = ?M:handle_call(
        self(), Ref, {queue_data, 3, binary:copy(~"x", 100000)}, ?NOW, Wide
    ),
    ?assertEqual([ok], replies_for(E4, Ref)),
    ?assertNotEqual([], sent_stream_frames(E4, WideSecret)).

%% A peer that has the owner write and never grants credit is closed, rather
%% than have what it caused pile up.
queued_data_without_end_closes_the_connection_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(
        #{}, #{transport_params => [{initial_max_stream_data_uni, 0}]}
    ),
    Queue = fun(Bytes, S) ->
        ?M:handle_call(self(), make_ref(), {queue_data, 11, Bytes}, ?NOW, S)
    end,
    %% At the limit it stays open; the write after the one that passed it
    %% closes.
    {Full, _} = Queue(binary:copy(~"x", 65536), State),
    {Over, OverEffects} = Queue(~"y", Full),
    ?assertNot(lists:member({emit, self(), {closed, {local, internal_error}}}, OverEffects)),
    ?assertEqual(connected, ?M:phase(Over)),
    {Closed, Effects} = Queue(~"z", Over),
    ?assert(lists:member({emit, self(), {closed, {local, internal_error}}}, Effects)),
    ?assertEqual(draining, ?M:phase(Closed)).

%% A write that is not urgent waits for the next packet, and shares it.
later_write_goes_out_with_the_response_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([4], 0, State, ClientApSecret),
    {State2, E2} = ?M:handle_send_later(3, ~"one", ?NOW + 1, State1),
    %% The request's own ACK is due first.
    ?assertEqual([{arm_timer, ack, ?NOW + 20}], E2),
    {State3, E3} = ?M:handle_send_later(3, ~"two", ?NOW + 2, State2),
    ?assertEqual([{arm_timer, ack, ?NOW + 20}], E3),
    {_, E4} = send_final(4, ~"response", ?NOW + 3, State3),
    ?assertMatch([_], sends(E4)),
    ?assertEqual(
        [{stream, 3, 0, ~"onetwo", false}, {stream, 4, 0, ~"response", true}],
        sent_stream_frames(E4, ServerApSecret)
    ),
    ?assertEqual([], [At || {arm_timer, ack, At} <- E4]).

%% With nothing to go out with, it goes alone after 20 ms, counted from the
%% first one.
later_write_waits_20_ms_at_most_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, E1} = ?M:handle_send_later(3, ~"one", ?NOW, State),
    ?assertEqual([{arm_timer, ack, ?NOW + 20}], E1),
    {State2, E2} = ?M:handle_send_later(3, ~"two", ?NOW + 15, State1),
    ?assertEqual([{arm_timer, ack, ?NOW + 20}], E2),
    {State3, E3} = ?M:handle_timeout(?NOW + 20, ack, State2),
    ?assertEqual([{stream, 3, 0, ~"onetwo", false}], sent_stream_frames(E3, ServerApSecret)),
    ?assertEqual([], [At || {arm_timer, ack, At} <- E3]),
    {_, E4} = ?M:handle_send_later(3, ~"three", ?NOW + 30, State3),
    ?assertEqual([{arm_timer, ack, ?NOW + 50}], E4).

%% Once they fill a packet it would save none to wait on: the next one sends
%% them all, and the one after it waits again.
later_writes_that_fill_a_packet_go_at_once_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, E1} = ?M:handle_send_later(3, binary:copy(~"x", 999), ?NOW, State),
    {State2, E2} = ?M:handle_send_later(3, ~"x", ?NOW, State1),
    ?assertEqual([], sends(E1 ++ E2)),
    {State3, E3} = ?M:handle_send_later(3, ~"x", ?NOW, State2),
    ?assertEqual(
        [{stream, 3, 0, binary:copy(~"x", 1001), false}], sent_stream_frames(E3, ServerApSecret)
    ),
    {_, E4} = ?M:handle_send_later(3, ~"y", ?NOW, State3),
    ?assertEqual([], sends(E4)).

%% As for the owner's other writes: a peer that grants no credit for them is
%% closed, and a connection that closes sends none.
later_writes_have_a_limit_test() ->
    {State, _, _} = connect_owned(
        #{}, #{transport_params => [{initial_max_stream_data_uni, 0}]}
    ),
    {Full, _} = ?M:handle_send_later(11, binary:copy(~"x", 65537), ?NOW, State),
    ?assertEqual(connected, ?M:phase(Full)),
    {Closed, Effects} = ?M:handle_send_later(11, ~"y", ?NOW, Full),
    ?assert(lists:member({emit, self(), {closed, {local, internal_error}}}, Effects)),
    ?assertEqual({Closed, []}, ?M:handle_send_later(11, ~"z", ?NOW, Closed)).

%% --- a response the client grants no credit for (`send_stall`) ---

-define(STALL, 1000).
-define(STALL_ERROR, 16#010C).

%% The client of a connection with this one's server: it acknowledges all that
%% reaches it, unless it is told not to, and grants no credit past what it
%% starts with but in a packet of its own. `effects` is what the last step
%% came to, `at` ms in.
-record(client, {
    state,
    peer = ?PEER,
    client_secret,
    server_secret,
    pn = 0,
    acks = true,
    at = 0,
    effects = []
}).

%% One that grants `StreamCredit` bytes on each stream and `ConnCredit` in all,
%% with the requests of `Sids` sent.
client(StreamCredit, ConnCredit, Sids) ->
    client(#{send_stall => {?STALL, ?STALL_ERROR}}, StreamCredit, ConnCredit, Sids).

client(Settings, StreamCredit, ConnCredit, Sids) ->
    {State, Effects, ClientApSecret, ServerApSecret} = connect_owned_effects(
        Settings,
        #{
            transport_params => [
                {initial_max_stream_data_bidi_local, StreamCredit},
                {initial_max_stream_data_uni, StreamCredit},
                {initial_max_data, ConnCredit}
            ]
        }
    ),
    Client = acknowledge(0, #client{
        state = State,
        client_secret = ClientApSecret,
        server_secret = ServerApSecret,
        effects = Effects
    }),
    lists:foldl(fun(Sid, C) -> packet([{stream, Sid, 0, ~"r", true}], 0, C) end, Client, Sids).

%% The server's response on `Sid`, `Size` bytes, `After` ms in.
respond(Sid, Size, After, Client) ->
    step(
        After,
        fun(Now, State) -> send_final(Sid, binary:copy(~"x", Size), Now, State) end,
        Client
    ).

%% More of it, with more to come.
write(Sid, Size, After, Client) ->
    step(
        After,
        fun(Now, State) ->
            Write = {queue_data, Sid, binary:copy(~"x", Size)},
            ?M:handle_call(self(), make_ref(), Write, Now, State)
        end,
        Client
    ).

%% As a handler does on stream 0 that waits until its bytes are out.
write_sync(Ref, Size, After, Client) ->
    step(
        After,
        fun(Now, State) ->
            ?M:handle_send(self(), Ref, 0, binary:copy(~"x", Size), false, Now, State)
        end,
        Client
    ).

%% A packet from the client.
packet(Frames, After, #client{pn = PN, peer = Peer, client_secret = Secret} = Client) ->
    Datagram = to_scid(Frames, PN, Secret),
    step(
        After,
        fun(Now, State) -> ?M:handle_datagram(Now, Peer, Datagram, State) end,
        Client#client{pn = PN + 1}
    ).

%% The stall timer fires: the streams the owner hears of, and those reset on
%% the wire with how much of each had gone out.
stall_timer(After, Client) ->
    #client{effects = Effects, server_secret = Secret} =
        Client1 = step(
            After, fun(Now, State) -> ?M:handle_timeout(Now, stall, State) end, Client
        ),
    Told = lists:sort([Sid || {emit, _, {send_stalled, Sid}} <- Effects]),
    Reset = lists:sort([
        {Sid, Size}
     || {reset_stream, Sid, ?STALL_ERROR, Size} <- sent_app_frames(Effects, Secret)
    ]),
    {Client1, Told, Reset}.

step(After, Fun, #client{state = State} = Client) ->
    {State1, Effects} = Fun(?NOW + After, State),
    acknowledge(After, Client#client{state = State1, at = After, effects = Effects}).

acknowledge(_After, #client{acks = false} = Client) ->
    Client;
acknowledge(After, #client{effects = Effects, server_secret = Secret} = Client) ->
    case sent_app_frames(Effects, Secret) of
        [] ->
            Client;
        [_ | _] ->
            Largest = largest_app_pn(Effects, Secret),
            Ack = [{ack, Largest, 0, Largest, [], undefined}],
            #client{effects = More} = Client1 = packet(Ack, After, Client),
            Client1#client{effects = Effects ++ More}
    end.

%% The timer that is armed, or `none` on a connection that has ended.
armed(#client{effects = Effects}) ->
    case [{Kind, At} || {arm_timer, Kind, At} <- Effects] of
        [] -> none;
        [_ | _] = Timers -> lists:last(Timers)
    end.

%% Fires the timers as they are armed, as the connection's process does, one
%% due already at once, up to `Until` ms in or the connection's end: what the
%% owner heard of, each with when, and the client then.
run_timers(Until, Client) ->
    run_timers(Until, Client, []).

run_timers(Until, #client{at = Last} = Client, Heard) ->
    case armed(Client) of
        {Kind, Deadline} when Kind =/= drain, max(Last, Deadline - ?NOW) =< Until ->
            At = max(Last, Deadline - ?NOW),
            Client1 = step(
                At, fun(Now, State) -> ?M:handle_timeout(Now, Kind, State) end, Client
            ),
            Events = [{At, Event} || {emit, _, Event} <- Client1#client.effects],
            run_timers(Until, Client1, Heard ++ Events);
        _ ->
            {Heard, Client}
    end.

%% Everything it has to say of the response goes with it, one the connection
%% holds complete included: nothing is left to send when credit comes late.
response_without_stream_credit_is_reset_test() ->
    Client = respond(0, 100, 0, client(10, 100000, [0])),
    ?assertMatch(
        [{stream, 0, 0, <<_:10/binary>>, false}],
        sent_stream_frames(Client#client.effects, Client#client.server_secret)
    ),
    {Waiting, [], []} = stall_timer(?STALL - 1, Client),
    {Reset, Told, Resets} = stall_timer(?STALL, Waiting),
    ?assertEqual({[0], [{0, 10}]}, {Told, Resets}),
    Late = packet([{max_stream_data, 0, 100}], ?STALL, Reset),
    ?assertEqual([], sent_stream_frames(Late#client.effects, Late#client.server_secret)),
    ?assertMatch({_, [], []}, stall_timer(5 * ?STALL, Late)).

%% With no credit left on the connection every response waits, and all of
%% them are reset the one time the timer fires.
responses_without_conn_credit_are_reset_at_once_test() ->
    Sids = [0, 4, 8],
    Client = lists:foldl(
        fun(Sid, C) -> respond(Sid, 100, 0, C) end, client(1000, 10, Sids), Sids
    ),
    ?assertMatch({_, Sids, [{0, 10}, {4, 0}, {8, 0}]}, stall_timer(?STALL, Client)).

%% A client that never grants the connection any has nothing sent to it, so
%% each stream counts from its own first byte.
responses_without_any_conn_credit_are_reset_test() ->
    Client = respond(4, 1, 400, respond(0, 1, 0, client(1000, 0, [0, 4]))),
    {First, Told, Resets} = stall_timer(?STALL, Client),
    ?assertEqual({[0], [{0, 0}]}, {Told, Resets}),
    ?assertMatch({_, [4], [{4, 0}]}, stall_timer(400 + ?STALL, First)).

%% A client that reads one stream keeps the ones queued behind it: they wait
%% for the connection's credit, which is spent as it comes.
response_behind_one_the_client_reads_waits_test() ->
    Client = respond(4, 100, 0, respond(0, 100, 0, client(1000, 10, [0, 4]))),
    Read = packet([{max_data, 20}], 900, Client),
    {Read1, [], []} = stall_timer(?STALL, Read),
    {Read2, [], []} = stall_timer(1899, Read1),
    ?assertMatch({_, [0, 4], [{0, 20}, {4, 0}]}, stall_timer(1900, Read2)).

%% One the client grants nothing on is reset however much of another it reads.
response_beside_one_the_client_reads_is_reset_test() ->
    Client = respond(4, 100, 0, respond(0, 100, 0, client(10, 100000, [0, 4]))),
    Read = packet([{max_stream_data, 4, 20}], 900, Client),
    ?assertMatch({_, [0], [{0, 10}]}, stall_timer(?STALL, Read)).

%% Whatever goes out on a stream starts its wait over.
sending_starts_the_wait_over_test() ->
    Client = respond(0, 100, 0, client(10, 100000, [0])),
    Read = packet([{max_stream_data, 0, 20}], 900, Client),
    {Read1, [], []} = stall_timer(1899, Read),
    ?assertMatch({_, [0], [{0, 20}]}, stall_timer(1900, Read1)).

%% Granting the credit that is not the one missing does not.
moving_the_wait_does_not_start_it_over_test() ->
    [
        ?assertMatch(
            {_, [0], [{0, 10}]},
            stall_timer(?STALL, packet([Grant], 900, respond(0, 100, 0, client(10, 10, [0]))))
        )
     || Grant <- [{max_stream_data, 0, 100}, {max_data, 100}]
    ].

%% A stream with nothing to send waits for nothing. The wait starts with the
%% first bytes that stay behind, and the ones after them join it.
wait_starts_with_what_stays_behind_test() ->
    {Idle, [], []} = stall_timer(5000, write(0, 10, 0, client(10, 100000, [0]))),
    Held = write(0, 2, 5900, write(0, 1, 5500, Idle)),
    {Held1, [], []} = stall_timer(6499, Held),
    ?assertMatch({_, [0], [{0, 10}]}, stall_timer(6500, Held1)).

%% A write that waits is answered before anything else tells of the reset.
stalled_write_is_answered_first_test() ->
    Ref = make_ref(),
    Client = write_sync(Ref, 100, 0, client(10, 100000, [0])),
    ?assertEqual([], replies_for(Client#client.effects, Ref)),
    {Reset, [0], _} = stall_timer(?STALL, Client),
    ?assertMatch(
        [{reply, _, Ref, {error, stalled}}, {emit, _, {send_stalled, 0}} | _],
        Reset#client.effects
    ),
    ?assertEqual([{error, stalled}], replies_for(Reset#client.effects, Ref)),
    %% The next one finds the send side gone.
    Late = write_sync(Ref, 100, ?STALL, Reset),
    ?assertEqual([{error, closed}], replies_for(Late#client.effects, Ref)).

%% The timer is armed as soon as something waits, whichever credit it is
%% that is missing, and only then.
stall_timer_is_armed_while_a_response_waits_test() ->
    Stall = {?STALL, ?STALL_ERROR},
    ArmedAfter = fun(Writes, SendStall, StreamCredit, ConnCredit) ->
        armed(
            lists:foldl(
                fun({Sid, Size, After}, C) -> write(Sid, Size, After, C) end,
                client(#{send_stall => SendStall}, StreamCredit, ConnCredit, [0, 4]),
                Writes
            )
        )
    end,
    Armed = {stall, ?NOW + 100 + ?STALL},
    %% The stream's credit, or the connection's, runs out as the data goes.
    ?assertEqual(Armed, ArmedAfter([{0, 100, 100}], Stall, 10, 1000)),
    ?assertEqual(Armed, ArmedAfter([{0, 100, 100}], Stall, 1000, 10)),
    %% There was none to begin with, or none is left since earlier data went.
    ?assertEqual(Armed, ArmedAfter([{0, 100, 100}], Stall, 0, 1000)),
    ?assertEqual(Armed, ArmedAfter([{0, 10, 0}, {0, 100, 100}], Stall, 10, 1000)),
    ?assertEqual(Armed, ArmedAfter([{0, 10, 0}, {4, 100, 100}], Stall, 1000, 10)),
    %% Credit that was just enough leaves nothing waiting.
    ?assertMatch({idle, _}, ArmedAfter([{0, 10, 100}], Stall, 10, 10)),
    ?assertMatch({idle, _}, ArmedAfter([{0, 100, 100}], Stall, 1000, 1000)),
    ?assertMatch({idle, _}, ArmedAfter([{0, 100, 100}], infinity, 10, 10)).

%% An address not validated yet takes little, and the timers for what is on
%% its way stand still there. This one goes on.
stall_timer_runs_at_an_address_not_validated_test() ->
    Client = respond(0, 100, 0, client(10, 100000, [0, 4])),
    Moved = packet([ping], 900, Client#client{peer = ?PEER2, acks = false}),
    Held = respond(4, 100, 900, packet([ping], 900, Moved)),
    ?assertEqual([], sent_stream_frames(Held#client.effects, Held#client.server_secret)),
    ?assertMatch({[{?STALL, {send_stalled, 0}}], _}, run_timers(?STALL, Held)).

%% The timer comes back for what did not wait long enough yet, and then stops.
stall_timer_comes_back_for_the_next_test() ->
    Client = respond(4, 100, 400, respond(0, 100, 0, client(10, 100000, [0, 4]))),
    {First, [0], [{0, 10}]} = stall_timer(?STALL, Client),
    ?assertEqual({stall, ?NOW + 400 + ?STALL}, armed(First)),
    {Second, [4], [{4, 10}]} = stall_timer(400 + ?STALL, First),
    ?assertMatch({idle, _}, armed(Second)).

%% The end of a response takes no credit, so one with only that to go is not
%% held back by the client's: here it waits for the congestion window, which
%% another response keeps full.
response_with_only_its_end_to_go_is_not_reset_test() ->
    Client = packet([{max_stream_data, 4, 100000}], 0, write(0, 10, 0, client(10, 100000, [0, 4]))),
    Full = write(4, 50000, 100, Client#client{acks = false}),
    Ended = respond(0, 0, 100, Full),
    %% Of all in flight only the last packet arrived: what was lost goes out
    %% again first.
    Last = largest_app_pn(Full#client.effects, Full#client.server_secret),
    Lossy = packet([{ack, Last, 0, 0, [], undefined}], 500, Ended),
    [
        ?assertNot(
            lists:keymember(0, 2, sent_stream_frames(C#client.effects, C#client.server_secret))
        )
     || C <- [Ended, Lossy]
    ],
    ?assertMatch({_, [], []}, stall_timer(100 + ?STALL, Lossy)).

%% The server's own streams are never reset for it, as HTTP/3 forbids it.
own_stream_without_credit_is_left_alone_test() ->
    Client = write(3, 100, 0, client(0, 100000, [0])),
    ?assertMatch({_, [], []}, stall_timer(5 * ?STALL, Client)).

%% A closing connection resets nothing more.
stall_timer_after_the_close_test() ->
    #client{state = State} = respond(0, 100, 0, client(10, 100000, [0])),
    {Draining, _} = ?M:handle_call(self(), make_ref(), {close, 0}, ?NOW, State),
    {Closed, AtDraining} = ?M:handle_timeout(?NOW + ?STALL, stall, Draining),
    ?assertEqual({closed, []}, {?M:phase(Closed), AtDraining}).

%% --- a client that acknowledges nothing (`send_timeout`) ---

-define(SEND_TIMEOUT, 1000).

%% One that grants credit for all there is to send, and once the requests of
%% `Sids` are in acknowledges nothing any more.
silent(SendTimeout, Sids) ->
    Client = client(#{send_timeout => SendTimeout}, 100000, 100000, Sids),
    Client#client{acks = false}.

%% Its PINGs keep the idle timeout away, but nothing says that any of the
%% response arrives. It is told as the connection closes.
client_that_acknowledges_nothing_is_dropped_test() ->
    Ref = make_ref(),
    {[], Sent} = run_timers(900, write_sync(Ref, 50000, 0, silent(?SEND_TIMEOUT, [0]))),
    {Heard, Closed} = run_timers(5 * ?SEND_TIMEOUT, packet([ping], 900, Sent)),
    ?assertEqual([{?SEND_TIMEOUT, {closed, {local, send_timeout}}}], Heard),
    ?assertEqual([{error, closed}], replies_for(Closed#client.effects, Ref)),
    ?assertMatch(
        [{connection_close, transport, 0, _, <<>>}],
        sent_app_frames(Closed#client.effects, Closed#client.server_secret)
    ).

%% Acknowledging any of what is in flight starts the wait over, the rest
%% being on its way for longer. The same word again does not. The limit is
%% well past three probe timeouts, as word that comes late has the client
%% taken for one far away.
acknowledging_starts_the_wait_over_test() ->
    Limit = 10 * ?SEND_TIMEOUT,
    Sent = respond(0, 50000, 0, silent(Limit, [0])),
    Some = largest_app_pn(Sent#client.effects, Sent#client.server_secret) - 5,
    Ack = [{ack, Some, 0, Some, [], undefined}],
    {[], Once} = run_timers(900, Sent),
    {[], Again} = run_timers(1500, packet(Ack, 900, Once)),
    {Heard, _} = run_timers(2 * Limit, packet(Ack, 1500, Again)),
    ?assertEqual([{900 + Limit, {closed, {local, send_timeout}}}], Heard).

%% With nothing in flight the client owes no word, however long that is. The
%% wait starts with the next packet.
quiet_connection_is_not_dropped_test() ->
    Client = client(#{send_timeout => ?SEND_TIMEOUT}, 100000, 100000, [0, 4]),
    {[], Quiet} = run_timers(5 * ?SEND_TIMEOUT, respond(0, 100, 0, Client)),
    ?assertMatch({idle, _}, armed(Quiet)),
    Silent = respond(4, 100, 5 * ?SEND_TIMEOUT, Quiet#client{acks = false}),
    ?assertMatch(
        {[{6 * ?SEND_TIMEOUT, {closed, {local, send_timeout}}}], _},
        run_timers(10 * ?SEND_TIMEOUT, Silent)
    ).

%% With the limit off only the idle timeout ends it.
client_that_acknowledges_nothing_without_a_limit_test() ->
    {Heard, _} = run_timers(1000 * ?SEND_TIMEOUT, respond(0, 100, 0, silent(infinity, [0]))),
    ?assertMatch([{_, {closed, {local, idle_timeout}}}], Heard).

%% However short the limit, the client has the time its word may take.
limit_is_three_probe_timeouts_at_least_test() ->
    {pto, At} = armed(respond(0, 100, 0, silent(infinity, [0]))),
    Limit = 3 * (At - ?NOW),
    ?assertMatch(
        {[{Limit, {closed, {local, send_timeout}}}], _},
        run_timers(?SEND_TIMEOUT, respond(0, 100, 0, silent(1, [0])))
    ).

%% One that acknowledges late is taken for one far away, but its lateness
%% stretches the limit to 10 s at most.
limit_is_stretched_to_ten_seconds_at_most_test() ->
    Sent = respond(0, 50000, 0, silent(5 * ?SEND_TIMEOUT, [0])),
    Some = largest_app_pn(Sent#client.effects, Sent#client.server_secret) - 5,
    {[], Waiting} = run_timers(4900, Sent),
    Late = packet([{ack, Some, 0, Some, [], undefined}], 4900, Waiting),
    {Heard, _} = run_timers(30 * ?SEND_TIMEOUT, Late),
    ?assertEqual([{4900 + 10000, {closed, {local, send_timeout}}}], Heard).

%% A client that comes from a new address before each probe is due holds the
%% probe timer off, not this one.
client_that_keeps_moving_is_dropped_test() ->
    Move = fun(At, Client) ->
        {[], Client1} = run_timers(At - 1, Client),
        packet([ping], At, Client1#client{peer = {{127, 0, 0, 1}, 30000 + At}})
    end,
    Sent = respond(0, 50000, 0, silent(?SEND_TIMEOUT, [0])),
    Moving = lists:foldl(Move, Sent, lists:seq(10, 990, 10)),
    {Heard, _} = run_timers(5 * ?SEND_TIMEOUT, Moving),
    ?assertEqual([{?SEND_TIMEOUT, {closed, {local, send_timeout}}}], Heard).

%% At an address that is not validated and has been sent all it may be, it is
%% dropped without a word.
client_whose_address_is_spent_is_dropped_without_a_word_test() ->
    Sent = respond(0, 50000, 0, silent(3 * ?SEND_TIMEOUT, [0])),
    {[], Later} = run_timers(99, Sent),
    {Heard, Closed} = run_timers(
        5 * ?SEND_TIMEOUT, packet([ping], 100, Later#client{peer = ?PEER2})
    ),
    ?assertEqual([{3 * ?SEND_TIMEOUT, {closed, {local, send_timeout}}}], Heard),
    ?assertEqual([], sends(Closed#client.effects)).

%% --- a graceful close whose client is gone ---

%% The owner's GOAWAY on its control stream, and its graceful close.
wind_down(After, Client) ->
    step(
        After,
        fun(Now, State) ->
            ?M:handle_call(self(), make_ref(), {close_when_done, 16#0100, ~"bye"}, Now, State)
        end,
        write(3, 10, After, Client)
    ).

%% It is owed nothing, and never acknowledges the GOAWAY. With a limit of its own on
%% that or without.
graceful_close_does_not_wait_for_a_client_that_is_gone_test() ->
    [
        begin
            Client = (client(Settings, 100000, 100000, []))#client{acks = false},
            {Heard, Closed} = run_timers(20000, wind_down(100, Client)),
            ?assertEqual([{1100, {closed, drained}}], Heard),
            ?assertEqual(
                [{connection_close, application, 16#0100, undefined, ~"bye"}],
                close_frames(Closed#client.effects, Closed#client.server_secret)
            )
        end
     || Settings <- [#{}, #{send_timeout => 30000}]
    ].

%% Its word that some of it arrived starts the wait over, and as that took 500 ms, it is
%% taken for one far away: three probe timeouts are longer than the second then.
graceful_close_waits_for_a_client_that_still_acknowledges_test() ->
    Client = (client(#{}, 100000, 100000, []))#client{acks = false},
    First = write(3, 10, 0, Client),
    Some = largest_app_pn(First#client.effects, First#client.server_secret),
    {[], Closing} = run_timers(500, wind_down(0, First)),
    Late = packet([{ack, Some, 0, 0, [], undefined}], 500, Closing),
    ?assertMatch({[], _}, run_timers(1500, Late)),
    ?assertMatch({[{_, {closed, drained}}], _}, run_timers(500 + 3 * 1000, Late)).

%% A response that is not acknowledged whole can yet arrive, so it is sent again, for
%% as long as the listener lets it. A limit of the listener's own on that still holds.
graceful_close_waits_for_a_response_to_arrive_test() ->
    Sent = fun(Settings) ->
        Client = (client(Settings, 100000, 100000, [0]))#client{acks = false},
        wind_down(0, respond(0, 100, 0, Client))
    end,
    {[], Waiting} = run_timers(20000, Sent(#{})),
    ?assertEqual(connected, ?M:phase(Waiting#client.state)),
    ?assertMatch(
        {[{3000, {closed, {local, send_timeout}}}], _},
        run_timers(20000, Sent(#{send_timeout => 3000}))
    ).

%% Nor is it gone while its request is not answered.
graceful_close_waits_for_a_response_to_come_test() ->
    Client = (client(#{}, 100000, 100000, [0]))#client{acks = false},
    {[], Waiting} = run_timers(20000, wind_down(0, Client)),
    ?assertEqual(connected, ?M:phase(Waiting#client.state)).

%% At an address that is not validated and has been sent all it may be, it cannot be told.
%% Once that address has not proved itself, the one before counts again.
graceful_close_says_nothing_to_an_address_that_is_spent_test() ->
    Client = (client(#{}, 100000, 100000, []))#client{acks = false},
    Moved = packet([ping], 0, Client#client{peer = ?PEER2}),
    {Heard, Waiting} = run_timers(3000, wind_down(0, Moved)),
    ?assertEqual({[], connected}, {Heard, ?M:phase(Waiting#client.state)}),
    ?assertMatch(
        {[{_, {peer_changed, ?PEER}}, {_, {closed, drained}}], _}, run_timers(20000, Waiting)
    ).

%% The handshake has a timeout of its own. One that needs a second
%% ClientHello has nowhere to look yet when this timer comes by.
handshake_is_left_to_its_own_timeout_test() ->
    {State, #{scheme := Scheme}} = new_conn(
        [~"leaf-cert-der"], #{send_timeout => ?SEND_TIMEOUT}
    ),
    Hello = ?TC:client_hello_framed(#{
        scheme => Scheme,
        key_shares => [],
        groups => [?GROUP_X25519],
        client_scid => ?CLIENT_SCID
    }),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, initial_datagram(0, 0, Hello), State),
    {[], Later} = run_timers(
        5 * ?SEND_TIMEOUT, #client{state = State1, acks = false, effects = Effects}
    ),
    ?assertEqual(handshaking, ?M:phase(Later#client.state)).

%% A closing connection is not given up on again.
unacked_timer_after_the_close_test() ->
    #client{state = State} = respond(0, 100, 0, silent(?SEND_TIMEOUT, [0])),
    {Draining, _} = ?M:handle_call(self(), make_ref(), {close, 0}, ?NOW, State),
    {Closed, AtDraining} = ?M:handle_timeout(?NOW + ?SEND_TIMEOUT, unacked, Draining),
    ?assertEqual({closed, []}, {?M:phase(Closed), AtDraining}).

%% Once the connection is closing the bytes are dropped.
queued_data_dropped_while_draining_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    {Draining, _} = ?M:handle_call(self(), make_ref(), {close, 0}, ?NOW, State),
    Ref = make_ref(),
    ?assertEqual(
        {Draining, [{reply, self(), Ref, ok}]},
        ?M:handle_call(self(), Ref, {queue_data, 0, ~"late"}, ?NOW, Draining)
    ).

%% Growing the congestion window with a cumulative ACK drains the parked bytes
%% and releases the deferred reply with ok — the release scan sits after
%% process_ack in the same datagram fold, so the ACK-only credit path is covered.
parked_reply_released_on_ack_credit_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 13000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Largest = largest_app_pn(E1, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 0, ClientApSecret),
    {_State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    ?assertEqual([ok], replies_for(E2, Ref)).

%% A peer RESET_STREAM while parked releases the reply with {error, closed} (not
%% ok), so a streaming worker does not treat the data as sent and re-send.
parked_reply_released_on_peer_reset_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Reset = app_datagram([{reset_stream, 0, 7, 0}], 0, ClientApSecret),
    {_State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)).

%% A peer STOP_SENDING while parked clears our send side and releases with
%% {error, closed} (closing the pre-existing no-handler hang), and surfaces it
%% to the owner so a response worker stops.
parked_reply_released_on_peer_stop_sending_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Stop = app_datagram([{stop_sending, 0, 7}], 0, ClientApSecret),
    {_State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Stop, State1),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)),
    ?assert(lists:member({stop_sending, 0, 7}, [Ev || {emit, _Owner, Ev} <- E2])).

%% RFC 9000 §3.5: a STOP_SENDING for a side still sending gets a
%% RESET_STREAM back, with its error code; a side whose FIN is out is left
%% to finish.
peer_stop_sending_answered_with_reset_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {Sending, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", false, ?NOW, State),
    Stop = app_datagram([{stop_sending, 0, 7}], 0, ClientApSecret),
    {_, E1} = ?M:handle_datagram(?NOW, ?PEER, Stop, Sending),
    ?assert(
        lists:member({reset_stream, 0, 7, 5}, sent_app_frames(E1, ServerApSecret))
    ),
    {Finished, _} = ?M:handle_send(self(), make_ref(), 0, ~"hello", true, ?NOW, State),
    {_, E2} = ?M:handle_datagram(?NOW, ?PEER, Stop, Finished),
    ?assertEqual(
        [], [F || {reset_stream, _, _, _} = F <- sent_app_frames(E2, ServerApSecret)]
    ).

%% A local reset (handle_call {reset_stream, _}) while a send on that stream is
%% parked releases the parked reply with {error, closed}; it clears send_buf, so
%% without the send_abandoned guard the generic drain scan would wrongly reply ok.
parked_reply_released_on_local_reset_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    {_State2, E2} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 7}, ?NOW, State1),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)).

%% A peer CONNECTION_CLOSE while parked drains every parked reply with
%% {error, closed} (the draining transition skips the send pass), so the worker
%% unblocks promptly instead of stalling the drain window.
parked_reply_released_on_draining_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Close = app_datagram(
        [{connection_close, application, 9, undefined, <<>>}], 0, ClientApSecret
    ),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Close, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)).

%% An owner close while parked releases the parked reply with {error, closed}.
parked_reply_released_on_owner_close_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    {State2, E2} = ?M:handle_call(self(), make_ref(), {close, 16#0100}, ?NOW, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)).

%% An idle timeout while parked releases the parked reply with {error, closed}.
parked_reply_released_on_idle_timeout_test() ->
    {State, _ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    {State2, E2} = ?M:handle_timeout(?NOW + ?IDLE_TIMEOUT, idle, State1),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)).

%% A parked reply stays parked across a send pass that drains some but not all
%% of the buffer — backpressure holds until the buffer fully drains.
parked_reply_kept_while_still_draining_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Largest = largest_app_pn(E1, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 0, ClientApSecret),
    {_State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    %% One ACK grows the window by far less than the 100000-byte payload, so the
    %% reply is still withheld.
    ?assertEqual([], replies_for(E2, Ref)).

%% --- one-way final send and the graceful close that waits on it ---

%% A final send is never answered, even when flow control holds most of it:
%% the bytes the window allows go out, the rest stay queued, and nothing parks.
send_final_never_replies_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, Effects} = send_final(0, Payload, ?NOW, State),
    ?assertEqual([], [R || {reply, _, _, _} = R <- Effects]),
    ?assertNotEqual([], sent_stream_frames(Effects, ServerApSecret)),
    ?assertEqual(connected, ?M:phase(State1)).

%% The final write finishes the stream: a small one goes out with its FIN.
send_final_carries_fin_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    {_State1, Effects} = send_final(0, ~"resp", ?NOW, State),
    ?assertMatch([{stream, 0, 0, ~"resp", true}], sent_stream_frames(Effects, ServerApSecret)).

%% A draining connection sends no application data (RFC 9000 §10.2.2): the
%% final write is dropped.
send_final_dropped_while_draining_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Close = app_datagram(
        [{connection_close, application, 9, undefined, <<>>}], 0, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    ?assertEqual({State1, []}, send_final(0, ~"resp", ?NOW, State1)).

%% With nothing owed, a graceful close goes out at once, and the owner hears
%% {closed, drained} since it did not close the connection itself.
close_when_done_closes_at_once_when_idle_test() ->
    %% Idle: no response owed and the peer has acknowledged everything sent
    %% (an ACK up to the newest packet covers the handshake's HANDSHAKE_DONE
    %% too).
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {StateSent, Sent} = ?M:handle_send(self(), make_ref(), 3, ~"settings", false, ?NOW, State),
    {StateAcked, _} = ?M:handle_datagram(
        ?NOW, ?PEER, ack_through(largest_app_pn(Sent, ServerApSecret), 0, ClientApSecret), StateSent
    ),
    Ref = make_ref(),
    {State1, Effects} = ?M:handle_call(
        self(), Ref, {close_when_done, 16#0100, ~"bye"}, ?NOW, StateAcked
    ),
    ?assertEqual([ok], replies_for(Effects, Ref)),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual(
        [{connection_close, application, 16#0100, undefined, ~"bye"}],
        close_frames(Effects, ServerApSecret)
    ),
    ?assertEqual([{closed, drained}], [Ev || {emit, _, Ev} <- Effects]).

%% A request the peer sent is owed its response: the close waits for it, and
%% then for the peer to acknowledge it, since a CONNECTION_CLOSE ends
%% retransmission (RFC 9000 §10.2) and a lost last packet would cut the
%% response short. The control stream, idle once its bytes are out, holds
%% nothing.
close_when_done_waits_for_the_response_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 3, ~"settings", false, ?NOW, State),
    Request = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State1),
    {State3, E3} = ?M:handle_call(
        self(), make_ref(), {close_when_done, 16#0100, ~""}, ?NOW, State2
    ),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([], close_frames(E3, ServerApSecret)),
    {State4, E4} = send_final(0, ~"resp", ?NOW, State3),
    ?assertMatch([{stream, 0, 0, ~"resp", true}], sent_stream_frames(E4, ServerApSecret)),
    ?assertEqual(connected, ?M:phase(State4)),
    ?assertEqual([], close_frames(E4, ServerApSecret)),
    Ack = ack_through(largest_app_pn(E4, ServerApSecret), 1, ClientApSecret),
    {State5, E5} = ?M:handle_datagram(?NOW, ?PEER, Ack, State4),
    ?assertEqual(draining, ?M:phase(State5)),
    ?assertMatch(
        [{connection_close, application, 16#0100, _, _}], close_frames(E5, ServerApSecret)
    ),
    ?assertEqual([{closed, drained}], [Ev || {emit, _, Ev} <- E5]).

%% A response packet found lost while the close waits goes out again, and
%% the close waits for that copy to be acknowledged.
close_when_done_resends_a_lost_response_test() ->
    %% Everything before the response is acknowledged, so the response is
    %% the only packet in flight (the oldest one, which a probe resends).
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {StateSent, Sent} = ?M:handle_send(self(), make_ref(), 3, ~"settings", false, ?NOW, State0),
    Request = app_datagram(
        [ack_frame_through(largest_app_pn(Sent, ServerApSecret)), {stream, 0, 0, ~"req", true}],
        0,
        ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, StateSent),
    {State2, _} = ?M:handle_call(
        self(), make_ref(), {close_when_done, 16#0100, ~""}, ?NOW, State1
    ),
    {State3, E3} = send_final(0, ~"resp", ?NOW, State2),
    Lost = largest_app_pn(E3, ServerApSecret),
    %% The probe timeout finds nothing acknowledged and resends the
    %% response, still holding the close.
    {State4, E4} = ?M:handle_timeout(?NOW + 5000, pto, State3),
    ?assertMatch([{stream, 0, 0, ~"resp", true} | _], sent_stream_frames(E4, ServerApSecret)),
    ?assertEqual([], close_frames(E4, ServerApSecret)),
    Resent = largest_app_pn(E4, ServerApSecret),
    ?assert(Resent > Lost),
    {State5, E5} = ?M:handle_datagram(
        ?NOW + 5000, ?PEER, ack_through(Resent, 1, ClientApSecret), State4
    ),
    ?assertEqual(draining, ?M:phase(State5)),
    ?assertMatch(
        [{connection_close, application, 16#0100, _, _}], close_frames(E5, ServerApSecret)
    ).

%% A response flow control holds back holds the close until the peer resets
%% the stream: STOP_SENDING abandons the bytes, so nothing is owed any more,
%% once the peer has the RESET_STREAM it calls for (RFC 9000 §3.5).
close_when_done_released_by_stop_sending_test() ->
    {State, ClientApSecret, ServerApSecret, Largest} = held_response_closing(),
    Stop = app_datagram(
        [ack_frame_through(Largest), {stop_sending, 0, 7}], 1, ClientApSecret
    ),
    {State1, E1} = ?M:handle_datagram(?NOW, ?PEER, Stop, State),
    ?assertMatch([{reset_stream, 0, 7, _}], [
        F
     || {reset_stream, _, _, _} = F <- sent_app_frames(E1, ServerApSecret)
    ]),
    ?assertEqual(connected, ?M:phase(State1)),
    Ack = ack_through(largest_app_pn(E1, ServerApSecret), 2, ClientApSecret),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertMatch(
        [{connection_close, application, 16#0100, _, _}], close_frames(Effects, ServerApSecret)
    ),
    ?assert(lists:member({closed, drained}, [Ev || {emit, _, Ev} <- Effects])).

%% The same for a peer RESET_STREAM on the held response's stream.
close_when_done_released_by_peer_reset_test() ->
    {State, ClientApSecret, ServerApSecret, Largest} = held_response_closing(),
    Reset = app_datagram(
        [ack_frame_through(Largest), {reset_stream, 0, 7, 3}], 1, ClientApSecret
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Reset, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertMatch(
        [{connection_close, application, 16#0100, _, _}], close_frames(Effects, ServerApSecret)
    ).

%% A graceful close asked of a connection already closing changes nothing.
close_when_done_while_draining_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Close = app_datagram(
        [{connection_close, application, 9, undefined, <<>>}], 0, ClientApSecret
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    Ref = make_ref(),
    ?assertEqual(
        {State1, [{reply, self(), Ref, ok}]},
        ?M:handle_call(self(), Ref, {close_when_done, 16#0100, ~""}, ?NOW, State1)
    ).

%% A STOP_SENDING that overtakes its stream's first STREAM frame opens the
%% stream too, its send side reset with nothing sent (RFC 9000 §3.5).
early_stop_sending_opens_and_resets_the_stream_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Stop = app_datagram([{stop_sending, 8, 7}], 0, ClientApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Stop, State),
    ?assertEqual(
        [{emit, self(), {stop_sending, 8, 7}}], emits(Effects)
    ),
    ?assert(lists:member({reset_stream, 8, 7, 0}, sent_app_frames(Effects, ServerApSecret))),
    {_State2, E2} = send_final(8, ~"unwanted", ?NOW, State1),
    ?assertEqual([], sent_stream_frames(E2, ServerApSecret)).

%% RFC 9000 §19.5 / §19.10: STOP_SENDING or MAX_STREAM_DATA naming a stream
%% the server cannot send on is a STREAM_STATE_ERROR: a client unidirectional
%% stream (receive-only, id 2), a server bidirectional stream (never opened,
%% id 1), or a server unidirectional stream not opened yet (id 3).
unsendable_stream_frame_closes_test_() ->
    [
        ?_test(assert_stream_state_error(Frame))
     || Frame <- [
            {stop_sending, 2, 7},
            {max_stream_data, 2, 1000},
            {stop_sending, 1, 7},
            {max_stream_data, 1, 1000},
            {stop_sending, 3, 7},
            {max_stream_data, 3, 1000}
        ]
    ].

assert_stream_state_error(Frame) ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram([Frame], 0, ClientApSecret), State
    ),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, stream_state_error}}}], emits(Effects)).

%% Once the server has opened its unidirectional stream 3, both frames may
%% name it.
opened_server_uni_stream_frames_accepted_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_call(self(), make_ref(), open_uni, ?NOW, State),
    Frames = [{max_stream_data, 3, 1000}, {stop_sending, 3, 7}],
    {State2, _Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, app_datagram(Frames, 0, ClientApSecret), State1
    ),
    ?assertEqual(connected, ?M:phase(State2)).

%% The final FIN-carrying push parks under the congestion window, then releases
%% ok once the window opens; the FIN reaches the wire (loop termination does not
%% deadlock).
parked_fin_push_released_on_drain_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 13000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, true, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Largest = largest_app_pn(E1, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 0, ClientApSecret),
    {_State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    ?assertEqual([ok], replies_for(E2, Ref)),
    ?assert(
        lists:any(
            fun
                ({stream, 0, _, _, true}) -> true;
                (_) -> false
            end,
            sent_stream_frames(E2, ServerApSecret)
        )
    ).

%% After a peer RESET_STREAM, the server must NOT re-send STREAM frames on the
%% aborted stream even once the window opens (the aborted stream leaves the
%% sendable set despite its buffered bytes).
peer_reset_does_not_resend_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Largest = largest_app_pn(E1, ServerApSecret),
    Reset = app_datagram([{reset_stream, 0, 7, 0}], 0, ClientApSecret),
    {State2, _E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    %% An ACK grows cwnd and frees the in-flight bytes; a non-aborted stream
    %% would re-send here, but the aborted stream must stay silent.
    Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], 1, ClientApSecret),
    {_State3, E3} = ?M:handle_datagram(?NOW, ?PEER, Ack, State2),
    ?assertEqual([], sent_stream_frames(E3, ServerApSecret)).

%% A send on an already-aborted stream replies {error, closed} at once (it does
%% not park on a dead stream waiting for credit that will never come).
send_on_aborted_stream_replies_error_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State1, _E1} = ?M:handle_send(self(), make_ref(), 0, ~"hi", false, ?NOW, State),
    Reset = app_datagram([{reset_stream, 0, 7, 0}], 0, ClientApSecret),
    {State2, _E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    Ref = make_ref(),
    {_State3, E3} = ?M:handle_send(self(), Ref, 0, ~"more", false, ?NOW, State2),
    ?assertEqual([{error, closed}], replies_for(E3, Ref)).

%% A parked reply is released exactly once: after the release, a later send pass
%% does not emit a second {quic_reply} for the same Ref.
parked_reply_not_double_released_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    Ref = make_ref(),
    Payload = binary:copy(~"x", 100000),
    {State1, E1} = ?M:handle_send(self(), Ref, 0, Payload, false, ?NOW, State),
    ?assertEqual([], replies_for(E1, Ref)),
    Reset = app_datagram([{reset_stream, 0, 7, 0}], 0, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    ?assertEqual([{error, closed}], replies_for(E2, Ref)),
    Ack = app_datagram([{ack, 0, 0, 0, [], undefined}], 1, ClientApSecret),
    {_State3, E3} = ?M:handle_datagram(?NOW, ?PEER, Ack, State2),
    ?assertEqual([], replies_for(E3, Ref)).

%% Opening request streams grants no bidi credit (RFC 9000 §4.6): the limit
%% (test TP = 3) bounds how many are open at once, so a fourth while three
%% are open is a STREAM_LIMIT_ERROR.
max_streams_not_granted_on_open_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, E1} = open_requests([0, 4, 8], 0, State0, ClientApSecret),
    ?assertEqual([], max_streams_frames(E1, ServerApSecret)),
    Open12 = app_datagram([{stream, 12, 0, ~"d", true}], 3, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Open12, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, stream_limit_error}}}], emits(E2)).

%% A request stream gives its credit back once both its sides are done: with
%% every stream taken, the first answered raises the limit by one, in the
%% same send pass that puts its FIN out, since the client has no credit
%% left to wait with.
max_streams_granted_as_streams_close_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4, 8], 0, State0, ClientApSecret),
    {_State2, E2} = ?M:handle_send(self(), make_ref(), 0, ~"ok", true, ?NOW, State1),
    ?assertEqual([{max_streams, bidi, 4}], max_streams_frames(E2, ServerApSecret)).

%% No MAX_STREAMS goes out once the connection is closing (RFC 9000 §10.2),
%% even when a released stream gives its credit back then.
max_streams_not_granted_while_closing_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4, 8], 0, State0, ClientApSecret),
    Reset = app_datagram([{reset_stream, 0, 16#010C, 1}], 3, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    {State3, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 16#010C}, ?NOW, State2),
    {State4, _} = ?M:handle_call(self(), make_ref(), {close, 0}, ?NOW, State3),
    {_State5, E5} = ?M:handle_call(self(), make_ref(), {release_stream, 0}, ?NOW, State4),
    ?assertEqual([], max_streams_frames(E5, ServerApSecret)).

%% A stream the owner released tells it nothing more: `stream_released` is its
%% last event, and what the client still sends on it, its end and a
%% STOP_SENDING included, is dropped, so none is read as a new request.
released_stream_tells_nothing_more_test() ->
    {State0, ClientApSecret, _ServerApSecret} = connect_owned(),
    Open = app_datagram([{stream, 0, 0, <<>>, false}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Open, State0),
    {State2, _} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 16#010C}, ?NOW, State1),
    {State3, E3} = ?M:handle_call(self(), make_ref(), {release_stream, 0}, ?NOW, State2),
    ?assertEqual([{emit, self(), {stream_released, 0}}], emits(E3)),
    More = app_datagram([{stream, 0, 0, ~"req", false}, {stop_sending, 0, 7}], 1, ClientApSecret),
    {State4, E4} = ?M:handle_datagram(?NOW, ?PEER, More, State3),
    ?assertEqual([], emits(E4)),
    lists:foreach(
        fun(End) ->
            {State5, E5} = ?M:handle_datagram(
                ?NOW, ?PEER, app_datagram([End], 2, ClientApSecret), State4
            ),
            ?assertEqual([], emits(E5)),
            ?assertEqual(connected, ?M:phase(State5))
        end,
        [{stream, 0, 3, ~"uest", true}, {reset_stream, 0, 16#010C, 3}]
    ).

%% With credit to spare, a closed stream's credit is given back only once
%% the credit left is at most half of what the raise would leave: answering
%% the one request open of three allowed raises nothing (two left of three),
%% and opening the next, which leaves one of two, does.
max_streams_granted_in_batches_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0], 0, State0, ClientApSecret),
    {State2, E2} = ?M:handle_send(self(), make_ref(), 0, ~"ok", true, ?NOW, State1),
    ?assertEqual([], max_streams_frames(E2, ServerApSecret)),
    {_State3, E3} = open_requests([4], 1, State2, ClientApSecret),
    ?assertEqual([{max_streams, bidi, 4}], max_streams_frames(E3, ServerApSecret)).

%% A request the client reset holds its credit while the owner still works
%% on it (its send side reset but not released, as while its handler runs):
%% the credit comes back, with a MAX_STREAMS, when the owner releases it.
max_streams_held_until_reset_stream_released_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4, 8], 0, State0, ClientApSecret),
    Reset = app_datagram([{reset_stream, 0, 16#010C, 1}], 3, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Reset, State1),
    {State3, E3} = ?M:handle_call(self(), make_ref(), {reset_stream, 0, 16#010C}, ?NOW, State2),
    ?assertEqual([], max_streams_frames(E2 ++ E3, ServerApSecret)),
    {_State4, E4} = ?M:handle_call(self(), make_ref(), {release_stream, 0}, ?NOW, State3),
    ?assertEqual([{max_streams, bidi, 4}], max_streams_frames(E4, ServerApSecret)).

%% Only a request stream gives bidi credit back: a client unidirectional
%% stream the owner abandons and releases, so it closes, raises nothing, even
%% with every request stream taken.
max_streams_not_granted_for_a_uni_stream_test() ->
    {State0, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = open_requests([0, 4, 8], 0, State0, ClientApSecret),
    Uni = app_datagram([{stream, 2, 0, ~"u", true}], 3, ClientApSecret),
    {State2, E2} = ?M:handle_datagram(?NOW, ?PEER, Uni, State1),
    {State3, E3} = ?M:handle_call(self(), make_ref(), {reset_stream, 2, 0}, ?NOW, State2),
    {_State4, E4} = ?M:handle_call(self(), make_ref(), {release_stream, 2}, ?NOW, State3),
    ?assertEqual([], max_streams_frames(E2 ++ E3 ++ E4, ServerApSecret)).

%% Open the request streams `Sids`, each with a whole request (FIN), one
%% packet each, numbered from `PN`.
open_requests(Sids, PN, State, ClientApSecret) ->
    {State1, Effects, _} = lists:foldl(
        fun(Sid, {S, Acc, N}) ->
            Datagram = app_datagram([{stream, Sid, 0, ~"r", true}], N, ClientApSecret),
            {S1, E} = ?M:handle_datagram(?NOW, ?PEER, Datagram, S),
            {S1, Acc ++ E, N + 1}
        end,
        {State, [], PN},
        Sids
    ),
    {State1, Effects}.

max_streams_frames(Effects, ServerApSecret) ->
    [F || {max_streams, _, _} = F <- sent_app_frames(Effects, ServerApSecret)].

send_data_on_control_then_request_stream_test() ->
    %% The two load-bearing GET writes: SETTINGS on the server control stream
    %% (id 3) then a response on the client request stream (id 0), each on its
    %% own stream.
    {State, ApSecret} = connected_for_send(),
    {State1, E1} = ?M:handle_send(self(), make_ref(), 3, ~"settings", false, ?NOW, State),
    ?assertEqual([{stream, 3, 0, ~"settings", false}], sent_stream_frames(E1, ApSecret)),
    {_State2, E2} = ?M:handle_send(self(), make_ref(), 0, ~"response", true, ?NOW, State1),
    ?assertEqual([{stream, 0, 0, ~"response", true}], sent_stream_frames(E2, ApSecret)).

fully_sent_stream_is_skipped_on_later_pass_test() ->
    %% Once a stream is finished and drained, a later send pass (here driven by
    %% a peer PING that elicits an ACK) emits no STREAM frame for it.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    {State1, _} = ?M:handle_send(self(), make_ref(), 0, ~"done", true, ?NOW, State),
    Ping = app_datagram([ping], 0, ClientApSecret),
    {_State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Ping, State1),
    ?assertEqual([], sent_stream_frames(Effects, ServerApSecret)).

%% =============================================================================
%% Connection close (peer-initiated)
%% =============================================================================

peer_connection_close_emits_closed_and_sends_nothing_test() ->
    %% A peer CONNECTION_CLOSE on an established connection lingers in `draining`
    %% with a drain timer armed, surfaces {closed, {peer, ErrorCode}} to the
    %% owner, and sends nothing back (RFC 9000 §10.2).
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ApSecret),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {peer, 0}}}], emits(Effects)),
    ?assertEqual([], sends(Effects)),
    [DrainAt] = [At || {arm_timer, drain, At} <- Effects],
    ?assert(DrainAt > ?NOW).

frames_after_connection_close_are_ignored_test() ->
    %% Once a CONNECTION_CLOSE is seen, the rest of the packet is dropped: a
    %% trailing STREAM frame produces no stream events.
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram(
        [{connection_close, transport, 7, 0, <<>>}, {stream, 0, 0, ~"x", true}], 0, ApSecret
    ),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    ?assertEqual(draining, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {peer, 7}}}], emits(Effects)).

peer_handshake_level_close_test() ->
    %% A transport CONNECTION_CLOSE at the Handshake level (the peer aborting
    %% mid-handshake) closes the connection just like a 1-RTT one.
    #{state1 := State1, client_hs_secret := ClientHsSecret} = connect(),
    Close = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{connection_close, transport, 2, 0, <<>>}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Close, with_owner(State1)),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {peer, 2}}}], emits(Effects)).

local_error_transmits_connection_close_test() ->
    %% A locally-detected error transmits one CONNECTION_CLOSE at the
    %% triggering packet's level (here application), carrying the mapped wire
    %% error code; a peer-initiated close, by contrast, sends nothing back.
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Bad = app_datagram([{stream, 3, 0, ~"x", true}], 0, ClientApSecret),
    {_State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Bad, State),
    Frames = ?TC:frames(
        sends(Effects),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
        byte_size(?DCID)
    ),
    ?assertEqual(
        [
            {connection_close, transport, roadrunner_quic_error:code_int(stream_state_error), 0,
                <<>>}
        ],
        Frames
    ).

undersized_initial_close_is_no_amplifier_test() ->
    %% The close for an undersized (spoofed or non-conformant) peer Initial is
    %% not padded, so it stays under three times that datagram (RFC 9000 §8.1).
    {State0, _Ctx} = new_conn([~"leaf-cert-der"]),
    Tiny = forbidden_initial(0),
    {State1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Tiny, with_owner(State0)),
    ?assertEqual(closed, ?M:phase(State1)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)),
    [Close] = sends(Effects),
    ?assert(byte_size(Close) =< 3 * byte_size(Tiny)).

close_past_the_anti_amplification_budget_is_suppressed_test() ->
    %% The flight has spent three times what the client sent, and the forged
    %% Initial that closes the connection comes from another address, so it
    %% adds nothing to that (RFC 9000 §8.1): the close is dropped. The
    %% connection still closes and the owner still learns via {closed, _}.
    {State0, Ctx} = new_conn([binary:copy(~"c", 4000)], #{}),
    {Hello, _} = client_hello_datagram(Ctx),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Hello, with_owner(State0)),
    ?assert(3 * byte_size(Hello) - iolist_size(sends(Effects1)) < 40),
    {State2, Effects2} = ?M:handle_datagram(
        ?NOW, {{127, 0, 0, 1}, 9}, forbidden_initial(1), State1
    ),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects2)),
    ?assertEqual([], sends(Effects2)).

%% A client Initial of the least size with a frame it may not hold (RFC 9000
%% §12.5).
forbidden_initial(PN) ->
    CloseFrame = iolist_to_binary(
        roadrunner_quic_frame:encode({connection_close, application, 7, undefined, <<>>})
    ),
    ?TC:seal_raw(
        initial, PN, roadrunner_quic_keys:initial_client(?DCID), CloseFrame, ?DCID, ?SCID
    ).

coalesced_initial_error_then_handshake_does_not_crash_test() ->
    %% A datagram coalescing an Initial-level error (a 0x1d at Initial) with a
    %% Handshake packet must not let the Handshake packet's space-discard run
    %% after the close; the connection closes cleanly without crashing on the
    %% Initial keys the pending close still needs.
    #{state1 := State1, client_hs_secret := ClientHsSecret} = connect(),
    CloseFrame = iolist_to_binary(
        roadrunner_quic_frame:encode({connection_close, application, 7, undefined, <<>>})
    ),
    %% Numbered after the ClientHello's packet 0, which it would otherwise
    %% copy (a duplicate is discarded, RFC 9000 §12.3).
    BadInitial = ?TC:seal_raw(
        initial, 1, roadrunner_quic_keys:initial_client(?DCID), CloseFrame, ?DCID, ?SCID
    ),
    HandshakePing = ?TC:seal(
        handshake,
        1,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [ping],
        ?DCID,
        ?SCID
    ),
    {State2, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER, <<BadInitial/binary, HandshakePing/binary>>, with_owner(State1)
    ),
    ?assertEqual(closed, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, protocol_violation}}}], emits(Effects)).

drain_window_leaves_out_the_probe_backoff_test() ->
    %% RFC 9000 §10.2: the drain lasts three PTOs. Unanswered probes double
    %% the PTO each time, and none of that lengthens the drain.
    {State0, ApSecret} = connected_with_owner(),
    {State, _} = ?M:handle_send(self(), make_ref(), 0, ~"x", true, ?NOW, State0),
    Probed = lists:foldl(
        fun(_, S) ->
            {S1, _} = ?M:handle_timeout(?NOW, pto, S),
            S1
        end,
        State,
        lists:seq(1, 12)
    ),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ApSecret),
    [At] = drain_deadlines(?M:handle_datagram(?NOW, ?PEER, Close, State)),
    ?assertEqual([At], drain_deadlines(?M:handle_datagram(?NOW, ?PEER, Close, Probed))).

drain_window_is_capped_test() ->
    %% A client that acknowledges late raises the RTT and so the PTO: the
    %% drain ends within 10 s all the same.
    {State0, ApSecret, ServerApSecret} = connect_owned(),
    {State, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"x", true, ?NOW, State0),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 0, ApSecret),
    {Slow, _} = ?M:handle_datagram(?NOW + 20000, ?PEER, Ack, State),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 1, ApSecret),
    ?assertEqual(
        [?NOW + 20000 + 10000],
        drain_deadlines(?M:handle_datagram(?NOW + 20000, ?PEER, Close, Slow))
    ).

drain_deadlines({_State, Effects}) ->
    [At || {arm_timer, drain, At} <- Effects].

late_packet_during_draining_is_absorbed_test() ->
    %% A packet arriving during the drain window is absorbed silently (RFC 9000
    %% §10.2.2): the phase stays draining, the late frame is not reprocessed,
    %% nothing is sent, and no timer is re-armed so the entry drain timer keeps
    %% running.
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ApSecret),
    {Draining, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    Late = app_datagram([{stream, 0, 0, ~"x", true}], 1, ApSecret),
    {Draining1, Effects} = ?M:handle_datagram(?NOW + 10, ?PEER, Late, Draining),
    ?assertEqual(draining, ?M:phase(Draining1)),
    ?assertEqual([], sends(Effects)),
    ?assertEqual([], emits(Effects)),
    ?assertEqual([], [E || {arm_timer, _, _} = E <- Effects]).

%% RFC 9000 §10.2.1: after our own CONNECTION_CLOSE, whoever asked for it, a
%% late packet means the peer may not have seen it, so the same close goes out
%% again, at packet counts 1, 2, 4, 8, ... so the answers stay rate-limited.
late_packet_after_local_close_resends_close_test_() ->
    Call = fun(Request) ->
        fun(State, _ApSecret) ->
            ?M:handle_call(self(), make_ref(), Request, ?NOW, State)
        end
    end,
    [
        {"after a close for " ++ Why, ?_test(assert_close_is_repeated(Close))}
     || {Why, Close} <- [
            {"an error of the peer", fun(State, ApSecret) ->
                Bad = app_datagram([{retire_connection_id, 9}], 0, ApSecret),
                ?M:handle_datagram(?NOW, ?PEER, Bad, State)
            end},
            {"its owner", Call({close, 16#0100, ~"bye"})},
            {"its listener", Call({shutdown, 16#0100})}
        ]
    ].

assert_close_is_repeated(Close) ->
    {State, ApSecret} = connected_with_owner(),
    {Closing, CloseEffects} = Close(State, ApSecret),
    ?assertEqual(draining, ?M:phase(Closing)),
    [CloseDatagram] = sends(CloseEffects),
    Late = fun(PN, S) ->
        ?M:handle_datagram(?NOW + PN, ?PEER, app_datagram([ping], PN, ApSecret), S)
    end,
    {S1, E1} = Late(1, Closing),
    {S2, E2} = Late(2, S1),
    {S3, E3} = Late(3, S2),
    {_S4, E4} = Late(4, S3),
    ?assertEqual([[CloseDatagram], [CloseDatagram], [], [CloseDatagram]], [
        sends(E)
     || E <- [E1, E2, E3, E4]
    ]),
    ?assertEqual([], [T || E <- [E1, E2, E3, E4], {arm_timer, _, _} = T <- E]).

drain_timeout_closes_test() ->
    %% When the drain timer fires the connection becomes closed (the shell then
    %% tears it down); the owner already learned of the close on entry, so the
    %% timeout emits nothing.
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ApSecret),
    {Draining, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    {Closed, Effects} = ?M:handle_timeout(?NOW + 999999, drain, Draining),
    ?assertEqual(closed, ?M:phase(Closed)),
    ?assertEqual([], Effects).

send_on_draining_connection_is_rejected_test() ->
    %% RFC 9000 §10.2.2: a draining connection sends no application data; an owner
    %% write is answered {error, closed} and nothing goes out.
    {State, ApSecret} = connected_with_owner(),
    Close = app_datagram([{connection_close, transport, 0, 0, <<>>}], 0, ApSecret),
    {Draining, _} = ?M:handle_datagram(?NOW, ?PEER, Close, State),
    Ref = make_ref(),
    {Draining1, Effects} = ?M:handle_send(self(), Ref, 0, ~"data", true, ?NOW, Draining),
    ?assertEqual(draining, ?M:phase(Draining1)),
    ?assertEqual([{reply, self(), Ref, {error, closed}}], Effects),
    ?assertEqual([], sends(Effects)).

%% =============================================================================
%% Key update (RFC 9001 §6)
%% =============================================================================

%% RFC 9001 §6.2: a packet in the other key phase that authenticates with the
%% next keys is a peer key update. The server updates its send keys too, so the
%% ACK of that packet goes out protected with the next generation and carrying
%% the flipped Key Phase bit; the old send keys no longer open anything.
peer_key_update_switches_both_directions_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Update = phase_datagram([ping], 0, generation_keys(ClientApSecret, 1), 1),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Update, State),
    ?assertEqual(connected, ?M:phase(State1)),
    ?assertEqual([], sends(Effects1)),
    {_State2, Effects2} = ?M:handle_timeout(?NOW + 20, ack, State1),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1, frames = [{ack, 0, _, 0, [], undefined} | _]}}],
        app_packets(Effects2, generation_keys(ServerApSecret, 1))
    ),
    ?assertEqual(
        [{auth_failed, application}], app_packets(Effects2, generation_keys(ServerApSecret, 0))
    ).

%% A flipped Key Phase bit on a packet that does not authenticate with the next
%% keys (forged, or sealed with the current ones) is dropped and changes
%% nothing: the next packet in the current phase is processed, and the server
%% still answers in key phase 0 with its current keys.
forged_key_phase_changes_nothing_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Forged = phase_datagram([ping], 0, generation_keys(ClientApSecret, 0), 1),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Forged, State),
    ?assertEqual([], sends(Effects1)),
    Data = phase_datagram(
        [{stream, 0, 0, ~"hello", true}], 1, generation_keys(ClientApSecret, 0), 0
    ),
    %% Packet 1 follows a gap (the dropped packet 0), so its ACK goes out at once.
    {_State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Data, State1),
    ?assert(lists:member({emit, self(), {stream_data, 0, ~"hello", true}}, emits(Effects2))),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0, frames = [{ack, 1, _, 0, [], undefined} | _]}}],
        app_packets(Effects2, generation_keys(ServerApSecret, 0))
    ).

%% RFC 9001 §6.5: a packet from before the update, reordered behind the one
%% that began the new phase, still opens with the previous keys.
reordered_old_phase_packet_opens_with_previous_keys_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    State1 = updated_at(2, ClientApSecret, State),
    Late = phase_datagram(
        [{stream, 0, 0, ~"late", true}], 1, generation_keys(ClientApSecret, 0), 0
    ),
    {_State2, Effects} = ?M:handle_datagram(?NOW + 1, ?PEER, Late, State1),
    ?assert(lists:member({emit, self(), {stream_data, 0, ~"late", true}}, emits(Effects))).

%% RFC 9001 §6.5: the previous keys are discarded three PTOs after the update,
%% so an old-phase packet arriving later is dropped.
previous_keys_discarded_after_three_ptos_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    State1 = updated_at(2, ClientApSecret, State),
    Late = phase_datagram(
        [{stream, 0, 0, ~"late", true}], 1, generation_keys(ClientApSecret, 0), 0
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW + 10000, ?PEER, Late, State1),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], emits(Effects)).

%% RFC 9001 §6.4: packets numbered above the start of the new phase use the new
%% keys or newer, so an old-phase packet numbered there is not opened with the
%% previous keys: it is dropped.
old_phase_packet_above_new_phase_is_dropped_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    State1 = updated_at(2, ClientApSecret, State),
    Stale = phase_datagram(
        [{stream, 0, 0, ~"stale", true}], 3, generation_keys(ClientApSecret, 0), 0
    ),
    {State2, Effects} = ?M:handle_datagram(?NOW + 1, ?PEER, Stale, State1),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual([], emits(Effects)).

%% A new-phase packet reordered below the one that began the phase lowers the
%% bound the previous keys apply under (RFC 9001 §6.5): an old-phase packet
%% between the two is then dropped (§6.4), one below both still opens.
reordered_new_phase_packet_lowers_previous_bound_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    State1 = updated_at(5, ClientApSecret, State),
    Reordered = phase_datagram([ping], 3, generation_keys(ClientApSecret, 1), 1),
    {State2, _} = ?M:handle_datagram(?NOW + 1, ?PEER, Reordered, State1),
    Between = phase_datagram(
        [{stream, 0, 0, ~"between", true}], 4, generation_keys(ClientApSecret, 0), 0
    ),
    {State3, Effects3} = ?M:handle_datagram(?NOW + 1, ?PEER, Between, State2),
    ?assertEqual([], emits(Effects3)),
    Below = phase_datagram(
        [{stream, 0, 0, ~"below", true}], 2, generation_keys(ClientApSecret, 0), 0
    ),
    {_State4, Effects4} = ?M:handle_datagram(?NOW + 1, ?PEER, Below, State3),
    ?assert(lists:member({emit, self(), {stream_data, 0, ~"below", true}}, emits(Effects4))).

%% RFC 9001 §6.2: a second update before the server has acknowledged a packet
%% of the current phase is a KEY_UPDATE_ERROR. The CONNECTION_CLOSE goes out
%% under the keys of the update that did complete.
second_update_before_ack_closes_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Update = phase_datagram([ping], 0, generation_keys(ClientApSecret, 1), 1),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Update, State),
    Again = phase_datagram([ping], 1, generation_keys(ClientApSecret, 2), 0),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Again, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, key_update_error}}}], emits(Effects)),
    ?assertMatch(
        [
            {ok, #quic_decoded{
                key_phase = 1, frames = [{connection_close, transport, 16#0e, 0, <<>>}]
            }}
        ],
        app_packets(Effects, generation_keys(ServerApSecret, 1))
    ).

%% Once the server's ACK of the new phase has gone out, the peer may update
%% again (RFC 9001 §6.1): the third generation takes over in key phase 0.
second_update_after_ack_commits_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Update = phase_datagram([ping], 0, generation_keys(ClientApSecret, 1), 1),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Update, State),
    {State2, _} = ?M:handle_timeout(?NOW + 20, ack, State1),
    Again = phase_datagram([ping], 1, generation_keys(ClientApSecret, 2), 0),
    {State3, _} = ?M:handle_datagram(?NOW + 30, ?PEER, Again, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    {_State4, Effects} = ?M:handle_timeout(?NOW + 50, ack, State3),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0, frames = [{ack, 1, _, 1, [], undefined} | _]}}],
        app_packets(Effects, generation_keys(ServerApSecret, 2))
    ).

%% A key update never changes the cipher suite (RFC 9001 §6.1): on a
%% ChaCha20-Poly1305 connection every generation is a ChaCha20-Poly1305 key
%% with the ChaCha20 header-protection key of the first. The server commits
%% the peer's first update and answers in key phase 1 with its own next
%% ChaCha20 generation, then, after that ACK, commits a second update and
%% answers in key phase 0 with the generation after; the AES-128-GCM keys of
%% the same secrets open nothing.
chacha20_peer_key_update_test() ->
    {State, ClientApSecret, ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1303]}),
    Update = phase_datagram(
        [ping], 0, generation_keys(chacha20_poly1305, ClientApSecret, 1), 1
    ),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Update, State),
    ?assertEqual(connected, ?M:phase(State1)),
    {State2, Effects2} = ?M:handle_timeout(?NOW + 20, ack, State1),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1, frames = [{ack, 0, _, 0, [], undefined} | _]}}],
        app_packets(Effects2, generation_keys(chacha20_poly1305, ServerApSecret, 1))
    ),
    ?assertEqual(
        [{auth_failed, application}], app_packets(Effects2, generation_keys(ServerApSecret, 1))
    ),
    Again = phase_datagram(
        [ping], 1, generation_keys(chacha20_poly1305, ClientApSecret, 2), 0
    ),
    {State3, _} = ?M:handle_datagram(?NOW + 30, ?PEER, Again, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    {_State4, Effects4} = ?M:handle_timeout(?NOW + 50, ack, State3),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0, frames = [{ack, 1, _, 1, [], undefined} | _]}}],
        app_packets(Effects4, generation_keys(chacha20_poly1305, ServerApSecret, 2))
    ).

%% The same on an AES-256-GCM connection: every generation is an AES-256-GCM
%% key from a SHA-384 "quic ku" secret of 48 bytes (RFC 9001 §6.1), with the
%% AES-256 header-protection key of the first.
aes_256_gcm_peer_key_update_test() ->
    {State, ClientApSecret, ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1302]}),
    {Updated, _} = roadrunner_quic_keys:update(aes_256_gcm, ClientApSecret),
    ?assertEqual(48, byte_size(Updated)),
    Update = phase_datagram([ping], 0, generation_keys(aes_256_gcm, ClientApSecret, 1), 1),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Update, State),
    ?assertEqual(connected, ?M:phase(State1)),
    {State2, Effects2} = ?M:handle_timeout(?NOW + 20, ack, State1),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1, frames = [{ack, 0, _, 0, [], undefined} | _]}}],
        app_packets(Effects2, generation_keys(aes_256_gcm, ServerApSecret, 1))
    ),
    ?assertEqual(
        [{auth_failed, application}], app_packets(Effects2, generation_keys(ServerApSecret, 1))
    ),
    Again = phase_datagram([ping], 1, generation_keys(aes_256_gcm, ClientApSecret, 2), 0),
    {State3, _} = ?M:handle_datagram(?NOW + 30, ?PEER, Again, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    {_State4, Effects4} = ?M:handle_timeout(?NOW + 50, ack, State3),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0, frames = [{ack, 1, _, 1, [], undefined} | _]}}],
        app_packets(Effects4, generation_keys(aes_256_gcm, ServerApSecret, 2))
    ).

%% RFC 9001 §6.1: a key update before the handshake is confirmed (at the
%% server, before it completes) is a KEY_UPDATE_ERROR. The packet is held
%% unopened during the handshake (§5.7), so the update is found, and the
%% connection closed, once the client Finished completes it.
key_update_before_handshake_completes_closes_test() ->
    {State1, Finished, ClientApSecret, _ServerApSecret} = handshaking_owned(),
    Update = phase_datagram([ping], 0, generation_keys(ClientApSecret, 1), 1),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Update, State1),
    ?assertEqual(handshaking, ?M:phase(State2)),
    ?assertEqual([], emits(Effects2)),
    {State3, Effects3} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2),
    ?assertEqual(draining, ?M:phase(State3)),
    ?assertEqual([{emit, self(), {closed, {local, key_update_error}}}], emits(Effects3)).

%% A key update coalesced behind the client Finished is just as premature:
%% the client sent it before our HANDSHAKE_DONE (§6.1).
key_update_coalesced_with_finished_closes_test() ->
    {State1, Finished, ClientApSecret, _ServerApSecret} = handshaking_owned(),
    Update = phase_datagram([ping], 0, generation_keys(ClientApSecret, 1), 1),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, <<Finished/binary, Update/binary>>, State1),
    ?assertEqual(draining, ?M:phase(State2)),
    ?assertEqual([{emit, self(), {closed, {local, key_update_error}}}], emits(Effects)).

%% =============================================================================
%% 1-RTT packets ahead of the handshake's completion (RFC 9001 §5.7)
%% =============================================================================

%% A 1-RTT packet that arrives before the client Finished is neither
%% processed nor acknowledged: its stream data does not reach the owner and
%% no 1-RTT ACK goes out. Once the Finished completes the handshake the held
%% packet is opened and processed, and acknowledged with the HANDSHAKE_DONE.
early_1rtt_held_until_handshake_completes_test() ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(),
    Early = app_datagram([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, Early, State1),
    ?assertEqual(handshaking, ?M:phase(State2)),
    ?assertEqual([], emits(Effects2)),
    ?assertEqual([], app_acks(Effects2, ServerApSecret)),
    {State3, Effects3} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual(
        [
            {emit, self(), {connected, expected_info()}},
            {emit, self(), {stream_data, 0, ~"hello", true}}
        ],
        emits(Effects3)
    ),
    ?assertMatch([{ack, 0, _, 0, [], undefined}], app_acks(Effects3, ServerApSecret)).

%% The common case: the client coalesces a 1-RTT packet behind the Handshake
%% packet carrying its Finished. The datagram opens with the keys of the
%% handshake, so the 1-RTT packet is held at first, then processed as soon as
%% the Finished before it in the same datagram completes the handshake.
coalesced_1rtt_after_finished_processed_test() ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(),
    App = app_datagram([{stream, 0, 0, ~"hello", true}], 0, ClientApSecret),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, <<Finished/binary, App/binary>>, State1),
    ?assertEqual(connected, ?M:phase(State2)),
    ?assertEqual(
        [
            {emit, self(), {connected, expected_info()}},
            {emit, self(), {stream_data, 0, ~"hello", true}}
        ],
        emits(Effects)
    ),
    ?assertMatch([{ack, 0, _, 0, [], undefined}], app_acks(Effects, ServerApSecret)).

%% Packets held earlier are processed ahead of the one coalesced behind the
%% Finished, in the order they arrived.
held_1rtt_processed_before_coalesced_test() ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(),
    Early = app_datagram([{stream, 0, 0, ~"hel", false}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Early, State1),
    App = app_datagram([{stream, 0, 3, ~"lo", true}], 1, ClientApSecret),
    {_State3, Effects} = ?M:handle_datagram(?NOW, ?PEER, <<Finished/binary, App/binary>>, State2),
    ?assertEqual(
        [
            {emit, self(), {connected, expected_info()}},
            {emit, self(), {stream_data, 0, ~"hel", false}},
            {emit, self(), {stream_data, 0, ~"lo", true}}
        ],
        emits(Effects)
    ),
    ?assertMatch([{ack, 1, _, 1, [], undefined}], app_acks(Effects, ServerApSecret)).

%% The hold is bounded: past 8 packets the rest are dropped, so only the
%% first 8 are processed and acknowledged once the handshake completes.
held_1rtt_bounded_test() ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(),
    State2 = lists:foldl(
        fun(PN, S) ->
            {S1, _} = ?M:handle_datagram(?NOW, ?PEER, app_datagram([ping], PN, ClientApSecret), S),
            S1
        end,
        State1,
        lists:seq(0, 9)
    ),
    {_State3, Effects} = ?M:handle_datagram(?NOW, ?PEER, Finished, State2),
    ?assertMatch([{ack, 7, _, 7, [], undefined}], app_acks(Effects, ServerApSecret)).

%% A held packet that fails authentication once opened is dropped like any
%% other (RFC 9001 §5.4.2); the packets around it are still processed.
held_1rtt_failing_authentication_dropped_test() ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(),
    Forged = phase_datagram([ping], 0, generation_keys(ServerApSecret, 0), 0),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Forged, State1),
    Early = app_datagram([ping], 1, ClientApSecret),
    {State3, _} = ?M:handle_datagram(?NOW, ?PEER, Early, State2),
    {State4, Effects} = ?M:handle_datagram(?NOW, ?PEER, Finished, State3),
    ?assertEqual(connected, ?M:phase(State4)),
    ?assertMatch([{ack, 1, _, 0, [], undefined}], app_acks(Effects, ServerApSecret)).

%% RFC 9001 §6.6: past the AEAD_AES_128_GCM integrity limit of 2^52 packets
%% failing authentication, the connection closes with AEAD_LIMIT_REACHED and
%% processes no more packets. Up to the limit it carries on.
aead_integrity_limit_closes_test() ->
    {State, ClientApSecret, _ServerApSecret} = connect_owned(),
    AtLimit = ?M:auth_failed(application, 1 bsl 52, State),
    ?assertEqual(connected, ?M:phase(AtLimit)),
    Over = ?M:auth_failed(application, (1 bsl 52) + 1, State),
    ?assertEqual(draining, ?M:phase(Over)),
    Data = app_datagram([{stream, 0, 0, ~"x", true}], 0, ClientApSecret),
    {_Over1, Effects} = ?M:handle_datagram(?NOW, ?PEER, Data, Over),
    ?assertEqual([{emit, self(), {closed, {local, aead_limit_reached}}}], emits(Effects)).

%% The integrity limit is the negotiated AEAD's (RFC 9001 §6.6): 2^36 for
%% AEAD_CHACHA20_POLY1305.
chacha20_aead_integrity_limit_closes_test() ->
    {State, _ClientApSecret, _ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1303]}),
    ?assertEqual(connected, ?M:phase(?M:auth_failed(application, 1 bsl 36, State))),
    ?assertEqual(draining, ?M:phase(?M:auth_failed(application, (1 bsl 36) + 1, State))).

%% AEAD_AES_256_GCM shares AEAD_AES_128_GCM's integrity limit of 2^52 (RFC
%% 9001 §6.6).
aes_256_gcm_aead_integrity_limit_closes_test() ->
    {State, _ClientApSecret, _ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1302]}),
    ?assertEqual(connected, ?M:phase(?M:auth_failed(application, 1 bsl 52, State))),
    ?assertEqual(draining, ?M:phase(?M:auth_failed(application, (1 bsl 52) + 1, State))).

%% RFC 9001 §6.6: halfway to the AES-128-GCM confidentiality limit of 2^23
%% packets, once the peer has acknowledged a packet of the current phase and
%% three PTOs have passed (§6.1, §6.5), the server starts a key update of its
%% own: its packets go out under the next generation with the Key Phase bit
%% flipped. The peer's response in the new phase moves only the receive keys,
%% so the server's ACK of it stays on the generation it moved to rather than
%% one further, and a later peer-initiated update still commits as usual.
own_key_update_then_peer_update_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Later = ?NOW + 60000,
    State1 = ?M:key_limit(1 bsl 22, Later, send_phase_acked(State, ClientApSecret)),
    {State2, Effects2} = ?M:handle_send(self(), make_ref(), 0, ~"hello", true, Later, State1),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1, frames = [{stream, 0, 0, ~"hello", true}]}}],
        app_packets(Effects2, generation_keys(ServerApSecret, 1))
    ),
    Response = phase_datagram([ping], 1, generation_keys(ClientApSecret, 1), 1),
    {State3, _} = ?M:handle_datagram(Later, ?PEER, Response, State2),
    ?assertEqual(connected, ?M:phase(State3)),
    {State4, Effects4} = ?M:handle_timeout(Later + 20, ack, State3),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1, frames = [{ack, 1, _, 1, [], undefined}]}}],
        app_packets(Effects4, generation_keys(ServerApSecret, 1))
    ),
    Again = phase_datagram([ping], 2, generation_keys(ClientApSecret, 2), 0),
    {State5, _} = ?M:handle_datagram(Later + 30, ?PEER, Again, State4),
    ?assertEqual(connected, ?M:phase(State5)),
    {_State6, Effects6} = ?M:handle_timeout(Later + 50, ack, State5),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0, frames = [{ack, 2, _, 2, [], undefined}]}}],
        app_packets(Effects6, generation_keys(ServerApSecret, 2))
    ).

%% Until the peer answers our key update in the new phase, its packets in the
%% old phase still open, and no second update starts even with the new phase
%% acknowledged and three PTOs gone: our keys would be two generations ahead
%% of what the peer can open (RFC 9001 §6.1).
own_key_update_waits_for_peer_response_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Later = ?NOW + 60000,
    State1 = ?M:key_limit(1 bsl 22, Later, send_phase_acked(State, ClientApSecret)),
    {State2, _} = ?M:handle_send(self(), make_ref(), 0, ~"a", false, Later, State1),
    OldPhase = app_datagram(
        [{ack, 1, 0, 1, [], undefined}, {stream, 0, 0, ~"old", false}], 1, ClientApSecret
    ),
    {State3, Effects3} = ?M:handle_datagram(Later, ?PEER, OldPhase, State2),
    ?assert(lists:member({emit, self(), {stream_data, 0, ~"old", false}}, emits(Effects3))),
    Much = Later + 60000,
    State4 = ?M:key_limit(1 bsl 22, Much, State3),
    {_State5, Effects5} = ?M:handle_send(self(), make_ref(), 0, ~"b", true, Much, State4),
    [{ok, #quic_decoded{key_phase = 1, frames = Frames}}] =
        app_packets(Effects5, generation_keys(ServerApSecret, 1)),
    ?assert(lists:member({stream, 0, 1, ~"b", true}, Frames)).

%% RFC 9001 §6.1 and §6.5: no key update of our own before the peer has
%% acknowledged a packet sent with the current keys, nor within three PTOs of
%% that ACK, nor before the handshake is confirmed. The packets stay in key
%% phase 0 under the first keys.
own_key_update_needs_acknowledged_phase_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Unacked = ?M:key_limit(1 bsl 22, ?NOW + 60000, State),
    {_, Effects1} = ?M:handle_send(self(), make_ref(), 0, ~"a", true, ?NOW + 60000, Unacked),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0}}],
        app_packets(Effects1, generation_keys(ServerApSecret, 0))
    ),
    TooSoon = ?M:key_limit(1 bsl 22, ?NOW + 1, send_phase_acked(State, ClientApSecret)),
    {_, Effects2} = ?M:handle_send(self(), make_ref(), 0, ~"a", true, ?NOW + 1, TooSoon),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0}}],
        app_packets(Effects2, generation_keys(ServerApSecret, 0))
    ),
    #{state1 := Handshaking} = connect(),
    ?assertEqual(
        closed, ?M:phase(?M:key_limit((1 bsl 23) - 1, ?NOW, with_owner(Handshaking)))
    ).

%% RFC 9001 §6.6: with no key update allowed, the keys protect at most the
%% 2^23 packets of the limit. The packet that reaches one short of it goes
%% out, then the connection closes with AEAD_LIMIT_REACHED, the close being
%% the last packet the keys protect, and drains.
confidentiality_limit_closes_without_update_test() ->
    {State, _ClientApSecret, ServerApSecret} = connect_owned(),
    Near = ?M:key_limit((1 bsl 23) - 2, ?NOW, State),
    ?assertEqual(connected, ?M:phase(Near)),
    {Closed, Effects} = ?M:handle_send(self(), make_ref(), 0, ~"last", true, ?NOW, Near),
    ?assertEqual(draining, ?M:phase(Closed)),
    ?assertMatch(
        [
            {ok, #quic_decoded{frames = [{stream, 0, 0, ~"last", true}]}},
            {ok, #quic_decoded{frames = [{connection_close, transport, 16#0f, 0, <<>>}]}}
        ],
        app_packets(Effects, generation_keys(ServerApSecret, 0))
    ),
    ?assert(lists:member({emit, self(), {closed, {local, aead_limit_reached}}}, emits(Effects))),
    ?assertMatch([_], [At || {arm_timer, drain, At} <- Effects]),
    ?assertEqual(draining, ?M:phase(?M:key_limit((1 bsl 23) - 1, ?NOW, State))).

%% RFC 9001 §6.6: probing packets count toward the limit like any other. A
%% move to a new address owes a challenge on each path; with room for one
%% packet before the close, one goes out and the connection then closes,
%% sending nothing else.
confidentiality_limit_closes_between_path_challenges_test() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Near = ?M:key_limit((1 bsl 23) - 2, ?NOW, State),
    {Closed, Effects} = ?M:handle_datagram(
        ?NOW, ?PEER2, padded_ping(0, ClientApSecret), Near
    ),
    ?assertEqual(draining, ?M:phase(Closed)),
    Sent = [iolist_to_binary(D) || {send_to, _, D} <- Effects] ++ sends(Effects),
    ?assertEqual(2, length(Sent)),
    ?assertMatch([{path_challenge, _}], path_frames(Sent, ServerApSecret)),
    ?assertEqual(
        [{connection_close, transport, 16#0f, 0, <<>>}],
        [
            F
         || {connection_close, _, _, _, _} = F <- sent_app_frames(
                [{send, D} || D <- Sent], ServerApSecret
            )
        ]
    ),
    ?assert(lists:member({emit, self(), {closed, {local, aead_limit_reached}}}, emits(Effects))).

%% The confidentiality limit is the negotiated AEAD's (RFC 9001 §6.6):
%% AEAD_CHACHA20_POLY1305's is beyond the 2^62 packet numbers, so 2^23
%% packets start no update; halfway to 2^62 one would.
chacha20_confidentiality_limit_test() ->
    {State, ClientApSecret, ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1303]}),
    Later = ?NOW + 60000,
    Acked = send_phase_acked(
        State, generation_keys(chacha20_poly1305, ClientApSecret, 0)
    ),
    Gcm = ?M:key_limit(1 bsl 23, Later, Acked),
    {_, Effects1} = ?M:handle_send(self(), make_ref(), 0, ~"a", true, Later, Gcm),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 0}}],
        app_packets(Effects1, generation_keys(chacha20_poly1305, ServerApSecret, 0))
    ),
    Half = ?M:key_limit(1 bsl 61, Later, Acked),
    {_, Effects2} = ?M:handle_send(self(), make_ref(), 0, ~"a", true, Later, Half),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1}}],
        app_packets(Effects2, generation_keys(chacha20_poly1305, ServerApSecret, 1))
    ).

%% AEAD_AES_256_GCM shares AEAD_AES_128_GCM's confidentiality limit of 2^23
%% packets (RFC 9001 §6.6): just short of halfway nothing changes, and
%% halfway there the server starts a key update of its own, to the next
%% AES-256-GCM generation.
aes_256_gcm_confidentiality_limit_test() ->
    {State, ClientApSecret, ServerApSecret} =
        connect_owned(#{}, #{cipher_suites => [16#1302]}),
    Later = ?NOW + 60000,
    Acked = send_phase_acked(State, generation_keys(aes_256_gcm, ClientApSecret, 0)),
    ?assertEqual(Acked, ?M:key_limit((1 bsl 22) - 1, Later, Acked)),
    Half = ?M:key_limit(1 bsl 22, Later, Acked),
    {_, Effects2} = ?M:handle_send(self(), make_ref(), 0, ~"a", true, Later, Half),
    ?assertMatch(
        [{ok, #quic_decoded{key_phase = 1}}],
        app_packets(Effects2, generation_keys(aes_256_gcm, ServerApSecret, 1))
    ).

%% =============================================================================
%% Handshake driver (plays the QUIC client with the shared test client)
%% =============================================================================

%% Run a full RSA handshake against a fresh connection and return every
%% intermediate the assertions need.
connect() ->
    connect(#{}).

connect(Extra) ->
    connect(Extra, #{}).

%% `HelloOpts` adds ClientHello options (`?TC:client_hello_framed/1`, such as
%% `transport_params` overriding the client's advertised transport
%% parameters, with `client_priv` the private half of a `key_shares` entry it
%% replaces); the packet keys follow the cipher suite and group the
%% ServerHello selected.
connect(Extra, HelloOpts) ->
    {State0, Ctx} = new_conn([~"leaf-cert-der"], Extra),
    #{client_priv := ClientPriv} = maps:merge(Ctx, HelloOpts),

    %% Client Initial carrying the ClientHello.
    {InitialDatagram, ClientHelloFramed} = client_hello_datagram(Ctx, HelloOpts),
    {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, InitialDatagram, State0),
    Handshake = finish_handshake(State1, Effects1, ClientHelloFramed, ClientPriv),
    Handshake#{state0 => State0, ch_framed => ClientHelloFramed, ctx => Ctx}.

%% Complete the handshake from the server's reply (`Effects1`, `State1`) to
%% the client's last ClientHello: recover the ServerHello, derive the
%% handshake secrets over `Transcript` (every handshake message before the
%% ServerHello) and the ServerHello, read the server's flight, and send the
%% client Finished.
finish_handshake(State1, Effects1, Transcript, ClientPriv) ->
    Server1 = sends(Effects1),

    %% Recover the ServerHello and derive the handshake secrets.
    ServerHello = ?TC:crypto_bytes(
        Server1, initial, #{initial => roadrunner_quic_keys:initial_server(?DCID)}, byte_size(?DCID)
    ),
    [{2, ServerHelloBody}] = ?TC:deframe_all(ServerHello),
    #{cipher := Cipher, group := Group, key_share := ServerShare} =
        ?TC:parse_server_hello(ServerHelloBody),
    {Aead, Hash} = suite(Cipher),
    Shared = crypto:compute_key(ecdh, ServerShare, ClientPriv, curve(Group)),
    HandshakeSecret = roadrunner_quic_tls_crypto:handshake_secret(
        Hash, roadrunner_quic_tls_crypto:early_secret(Hash), Shared
    ),
    HelloHash = roadrunner_quic_tls_crypto:transcript_hash(Hash, [Transcript, ServerHello]),
    ClientHsSecret = roadrunner_quic_tls_crypto:traffic_secret(
        Hash, client, handshake, HandshakeSecret, HelloHash
    ),
    ServerHsSecret = roadrunner_quic_tls_crypto:traffic_secret(
        Hash, server, handshake, HandshakeSecret, HelloHash
    ),

    %% Recover the server's authentication flight.
    Flight = ?TC:crypto_bytes(
        Server1,
        handshake,
        #{handshake => roadrunner_quic_keys:traffic_keys(Aead, ServerHsSecret)},
        byte_size(?DCID)
    ),
    FinishedHash = roadrunner_quic_tls_crypto:transcript_hash(Hash, [
        Transcript, ServerHello, Flight
    ]),

    %% Build and send the client Finished at the handshake level.
    ClientFinishedBody = roadrunner_quic_tls_crypto:verify_data(
        Hash, roadrunner_quic_tls_crypto:finished_key(Hash, ClientHsSecret), FinishedHash
    ),
    ClientFinishedFramed = iolist_to_binary(
        roadrunner_quic_tls_handshake:encode(?FINISHED, ClientFinishedBody)
    ),
    HandshakeDatagram = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
        [{crypto, 0, ClientFinishedFramed}],
        ?DCID,
        ?SCID
    ),
    {State2, Effects2} = ?M:handle_datagram(?NOW, ?PEER, HandshakeDatagram, State1),

    %% Application keys, for reading the HANDSHAKE_DONE and sealing a
    %% post-connected client 1-RTT packet.
    MasterSecret = roadrunner_quic_tls_crypto:master_secret(Hash, HandshakeSecret),
    ServerApSecret = roadrunner_quic_tls_crypto:traffic_secret(
        Hash, server, application, MasterSecret, FinishedHash
    ),
    ClientApSecret = roadrunner_quic_tls_crypto:traffic_secret(
        Hash, client, application, MasterSecret, FinishedHash
    ),

    #{
        state1 => State1,
        state2 => State2,
        effects1 => Effects1,
        effects2 => Effects2,
        sh_framed => ServerHello,
        flight => Flight,
        cf_framed => ClientFinishedFramed,
        client_hs_secret => ClientHsSecret,
        server_hs_secret => ServerHsSecret,
        server_ap_secret => ServerApSecret,
        client_ap_secret => ClientApSecret,
        aead => Aead
    }.

%% The packet-protection AEAD (RFC 9001 §5.3) and key-schedule hash (RFC
%% 8446 Appendix B.4) of a cipher suite.
suite(16#1301) -> {aes_128_gcm, sha256};
suite(16#1302) -> {aes_256_gcm, sha384};
suite(16#1303) -> {chacha20_poly1305, sha256}.

%% The `crypto` curve of a key exchange group (RFC 8446 §4.2.7).
curve(?GROUP_X25519) -> x25519;
curve(?GROUP_SECP256R1) -> secp256r1.

%% A fresh server connection plus the client material the driver reuses.
new_conn(CertChain) ->
    new_conn(CertChain, #{}).

%% `Extra` adds optional config keys (`stream_credit`, `send_stall`,
%% `send_timeout`) or overrides the defaults (`peer_scid`,
%% `transport_params`).
new_conn(CertChain, Extra) ->
    {Scheme, PrivKey} = ?TC:key_material(),
    {ClientPub, ClientPriv} = ?TC:gen_keypair(),
    Settings = ?M:settings(
        CertChain,
        maps:get(signer, Extra, ?TC:signer(PrivKey)),
        ~"h3",
        maps:get(transport_params, Extra, transport_params()),
        roadrunner_secret:new(?RESET_KEY),
        roadrunner_secret:new(?TOKEN_KEY),
        maps:get(stream_credit, Extra, on_receipt),
        maps:get(send_stall, Extra, infinity),
        maps:get(send_timeout, Extra, infinity)
    ),
    State = ?M:new(
        Settings,
        ?DCID,
        ?SCID,
        maps:get(peer_scid, Extra, ?CLIENT_SCID),
        ?PEER,
        maps:get(address_validated, Extra, false),
        ?NOW
    ),
    {State, #{
        scheme => Scheme,
        client_pub => ClientPub,
        client_priv => ClientPriv
    }}.

%% The client Initial datagram and the framed ClientHello it carries (the
%% first transcript element).
client_hello_datagram(Ctx) ->
    client_hello_datagram(Ctx, #{}).

client_hello_datagram(#{scheme := Scheme, client_pub := ClientPub}, HelloOpts) ->
    Framed = ?TC:client_hello_framed(
        maps:merge(
            #{
                scheme => Scheme,
                key_shares => [{?GROUP_X25519, ClientPub}],
                client_scid => ?CLIENT_SCID
            },
            HelloOpts
        )
    ),
    {initial_datagram(0, 0, Framed), Framed}.

%% A client Initial carrying `Bytes` at CRYPTO `Offset`, with packet number
%% `PN`.
initial_datagram(PN, Offset, Bytes) ->
    initial_frames(PN, [{crypto, Offset, Bytes}]).

%% One carrying any frames.
initial_frames(PN, Frames) ->
    ?TC:seal(initial, PN, roadrunner_quic_keys:initial_client(?DCID), Frames, ?DCID, ?SCID).

send_final(Sid, IoData, Now, State) ->
    ?M:handle_send_finals([{Sid, IoData}], Now, State).

sends(Effects) ->
    [iolist_to_binary(Datagram) || {send, Datagram} <- Effects].

is_ack({ack, _Largest, _Delay, _First, _Ranges, _Ecn}) -> true;
is_ack(_Frame) -> false.

transport_params() ->
    tp([
        {original_destination_connection_id, ?DCID},
        {initial_source_connection_id, ?SCID},
        {initial_max_data, ?CONN_RECV_WINDOW},
        {initial_max_stream_data_bidi_remote, ?STREAM_RECV_WINDOW},
        {initial_max_stream_data_uni, ?STREAM_RECV_WINDOW},
        {initial_max_streams_bidi, ?MAX_STREAMS_BIDI},
        {initial_max_streams_uni, ?MAX_STREAMS_UNI}
    ]).

tp(Params) ->
    roadrunner_quic_transport_params:new(Params).

%% The connected payload: the negotiated ALPN.
expected_info() ->
    ~"h3".

%% Install this process as the owner (no emit while handshaking) so a later
%% close surfaces {closed, _} here.
with_owner(State) ->
    {State1, _} = ?M:handle_call(self(), make_ref(), {set_owner, self()}, 0, State),
    State1.

%% Drive to connected with this process installed as owner (set during
%% handshaking, the normal ordering). Returns the state plus both application
%% secrets: the client secret seals peer 1-RTT packets (receive-side tests),
%% the server secret decodes the connection's own 1-RTT (send-side tests).
connect_owned() ->
    connect_owned(#{}).

connect_owned(Extra) ->
    connect_owned(Extra, #{}).

%% `HelloOpts` as for connect/2.
connect_owned(Extra, HelloOpts) ->
    {State2, _Effects, ClientApSecret, ServerApSecret} = connect_owned_effects(Extra, HelloOpts),
    {State2, ClientApSecret, ServerApSecret}.

%% As connect_owned/2, with the effects of the datagram that confirmed the
%% handshake.
connect_owned_effects(Extra, HelloOpts) ->
    {State1, Finished, ClientApSecret, ServerApSecret} = handshaking_owned(Extra, HelloOpts),
    {State2, Effects} = ?M:handle_datagram(?NOW, ?PEER, Finished, State1),
    {State2, Effects, ClientApSecret, ServerApSecret}.

%% Still handshaking (after the ClientHello) with this process installed as
%% owner, plus the client's Handshake datagram carrying its Finished, not yet
%% sent, and both application secrets.
handshaking_owned() ->
    handshaking_owned(#{}, #{}).

handshaking_owned(Extra, HelloOpts) ->
    #{
        state1 := State1,
        client_hs_secret := ClientHsSecret,
        cf_framed := ClientFinished,
        client_ap_secret := ClientApSecret,
        server_ap_secret := ServerApSecret,
        aead := Aead
    } = connect(Extra, HelloOpts),
    Finished = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(Aead, ClientHsSecret),
        [{crypto, 0, ClientFinished}],
        ?DCID,
        ?SCID
    ),
    {with_owner(State1), Finished, ClientApSecret, ServerApSecret}.

%% Connected with this process as owner, plus the spare connection id
%% (sequence number 1) the server issued on confirmation.
connected_with_spare() ->
    connected_with_spare(#{}).

connected_with_spare(HelloOpts) ->
    {State, Effects, ClientApSecret, ServerApSecret} = connect_owned_effects(#{}, HelloOpts),
    [{new_connection_id, 1, 0, CID1, _Token}] = new_cids(Effects, ServerApSecret),
    {State, ClientApSecret, ServerApSecret, CID1}.

%% The NEW_CONNECTION_ID frames the server sent.
new_cids(Effects, ServerApSecret) ->
    [F || {new_connection_id, _, _, _, _} = F <- sent_app_frames(Effects, ServerApSecret)].

%% The connection-id routing effects, in order.
registers(Effects) ->
    [E || E <- Effects, element(1, E) =:= register_cid orelse element(1, E) =:= unregister_cid].

index_of(Elem, List) ->
    length(lists:takewhile(fun(E) -> E =/= Elem end, List)) + 1.

first_send(Effects) ->
    hd([E || {send, _} = E <- Effects]).

%% The Destination Connection ID of each 1-RTT datagram the server sent.
short_header_dcids(Effects) ->
    [DCID || <<0:1, _:7, DCID:8/binary, _/binary>> <- sends(Effects)].

%% Lose the server's first 1-RTT packet (its HANDSHAKE_DONE flight): send a
%% later packet, acknowledge only that, and let the probe timeout declare the
%% first lost. Returns every 1-RTT frame the server sent again.
lose_first_app_packet(State, ClientApSecret, ServerApSecret) ->
    {State1, Sent} = ?M:handle_send(self(), make_ref(), 0, ~"later", true, ?NOW, State),
    Largest = largest_app_pn(Sent, ServerApSecret),
    Ack = app_datagram([{ack, Largest, 0, 0, [], undefined}], 9, ClientApSecret),
    {State2, AckEffects} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    {_State3, PtoEffects} = ?M:handle_timeout(?NOW + 5000, pto, State2),
    sent_app_frames(AckEffects, ServerApSecret) ++ sent_app_frames(PtoEffects, ServerApSecret).

%% Connected, owner installed, with the client secret for sealing peer 1-RTT.
connected_with_owner() ->
    {State2, ClientApSecret, _ServerApSecret} = connect_owned(),
    {State2, ClientApSecret}.

%% Connected, owner installed, with the server secret for decoding the
%% connection's own outbound 1-RTT.
connected_for_send() ->
    {State2, _ClientApSecret, ServerApSecret} = connect_owned(),
    {State2, ServerApSecret}.

%% Seal a peer 1-RTT (application) datagram carrying the given frames.
app_datagram(Frames, PN, ClientApSecret) ->
    app_datagram_to(?DCID, Frames, PN, ClientApSecret).

%% As app_datagram/3, addressed to the server connection id `DCID`.
app_datagram_to(DCID, Frames, PN, ClientApSecret) ->
    ?TC:seal(
        application,
        PN,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
        Frames,
        DCID,
        ?SCID
    ).

%% A client 1-RTT datagram to the server's handshake id (sequence number 0),
%% the id the client uses once it has learnt it.
to_scid(Frames, PN, ClientApSecret) ->
    app_datagram_to(?SCID, Frames, PN, ClientApSecret).

%% `N` PADDING frames, to expand a datagram as a client does for a probe.
padding(N) ->
    lists:duplicate(N, padding).

%% A non-probing client datagram expanded to 1200 bytes.
padded_ping(PN, ClientApSecret) ->
    to_scid([ping | padding(1100)], PN, ClientApSecret).

%% The server's 1-RTT datagrams that carry a PATH_CHALLENGE or PATH_RESPONSE.
path_datagrams(Datagrams, ServerApSecret) ->
    [D || D <- Datagrams, path_frames([D], ServerApSecret) =/= []].

%% The PATH_CHALLENGE and PATH_RESPONSE frames of the server's datagrams.
path_frames(Datagrams, ServerApSecret) ->
    [
        F
     || F <- ?TC:frames(
            Datagrams,
            application,
            #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
            byte_size(?DCID)
        ),
        element(1, F) =:= path_challenge orelse element(1, F) =:= path_response
    ].

%% The data of every PATH_CHALLENGE the server's datagrams carry.
challenge_data(Datagrams, ServerApSecret) ->
    [Data || {path_challenge, Data} <- path_frames(Datagrams, ServerApSecret)].

%% The datagrams the server sent to an address other than the peer's.
sends_to(Addr, Effects) ->
    [iolist_to_binary(D) || {send_to, A, D} <- Effects, A =:= Addr].

%% Connected with a spare id from each side: the server's (sequence number
%% 1, returned) and the client's (?CLIENT_SPARE, sequence number 1).
connected_with_client_spare() ->
    connected_with_client_spare(#{}).

connected_with_client_spare(HelloOpts) ->
    {State, ClientApSecret, ServerApSecret, CID1} = connected_with_spare(HelloOpts),
    New = {new_connection_id, 1, 0, ?CLIENT_SPARE, <<1:128>>},
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, to_scid([New], 1, ClientApSecret), State),
    {State1, ClientApSecret, ServerApSecret, CID1}.

%% Connected, with the congestion window grown past its initial size by an
%% acknowledged burst.
grown_window() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Payload = binary:copy(~"x", 100000),
    {State1, Effects} = ?M:handle_send(self(), make_ref(), 0, Payload, false, ?NOW, State),
    Largest = largest_app_pn(Effects, ServerApSecret),
    Ack = to_scid([{ack, Largest, 0, Largest, [], undefined}], 0, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, Ack, State1),
    {State2, ClientApSecret, ServerApSecret}.

%% Move to `Peer` with a full-size datagram and answer the server's
%% challenge, validating the new path in one step.
validated_move(Peer, State, ClientApSecret, ServerApSecret) ->
    {State1, Effects} = ?M:handle_datagram(
        ?NOW, Peer, padded_ping(10, ClientApSecret), State
    ),
    [Data] = challenge_data(sends(Effects), ServerApSecret),
    Response = to_scid([{path_response, Data}], 11, ClientApSecret),
    {State2, _} = ?M:handle_datagram(?NOW, Peer, Response, State1),
    {ok, Peer} = ?M:peername(State2),
    State2.

%% Seal a peer 1-RTT datagram with the given keys and Key Phase bit.
phase_datagram(Frames, PN, Keys, KeyPhase) ->
    Entry = #quic_entry{frames = Frames, keys = Keys, pn = PN, key_phase = KeyPhase},
    {Datagram, _Sent} = roadrunner_quic_send:datagram(#{application => Entry}, ?DCID, ?SCID),
    iolist_to_binary(Datagram).

%% A side's 1-RTT keys after `N` key updates (RFC 9001 §6.1): the AEAD key
%% and IV of the Nth "quic ku" generation, with the header-protection key of
%% the first, which never changes. Every generation is for the same AEAD
%% (AES-128-GCM unless given).
generation_keys(Secret, N) ->
    generation_keys(aes_128_gcm, Secret, N).

generation_keys(Aead, Secret, N) ->
    #quic_keys{key = Key, iv = IV} = packet_keys(Aead, Secret, N),
    (roadrunner_quic_keys:traffic_keys(Aead, Secret))#quic_keys{key = Key, iv = IV}.

packet_keys(Aead, Secret, 0) ->
    (roadrunner_quic_keys:traffic_keys(Aead, Secret))#quic_keys{hp = undefined};
packet_keys(Aead, Secret, N) ->
    {Updated, _PacketKeys} = roadrunner_quic_keys:update(Aead, Secret),
    packet_keys(Aead, Updated, N - 1).

%% Drive a peer key update on a connected state: a PING numbered 0 in key
%% phase 0, then a PING numbered `PN` in key phase 1 under the next keys.
updated_at(PN, ClientApSecret, State) ->
    Old = phase_datagram([ping], 0, generation_keys(ClientApSecret, 0), 0),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Old, State),
    New = phase_datagram([ping], PN, generation_keys(ClientApSecret, 1), 1),
    {State2, _} = ?M:handle_datagram(?NOW, ?PEER, New, State1),
    State2.

%% The client acknowledges the server's first 1-RTT packet (its
%% HANDSHAKE_DONE) at `?NOW`, from its own first 1-RTT packet: a packet of the
%% server's current key phase is acknowledged (RFC 9001 §6.1). `Keys` seal it,
%% the client's AES-128-GCM first generation unless given.
send_phase_acked(State, #quic_keys{} = Keys) ->
    Ack = phase_datagram([{ack, 0, 0, 0, [], undefined}], 0, Keys, 0),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Ack, State),
    State1;
send_phase_acked(State, ClientApSecret) ->
    send_phase_acked(State, generation_keys(ClientApSecret, 0)).

%% The ACK frames in the server's 1-RTT packets.
app_acks(Effects, ServerApSecret) ->
    [
        Frame
     || {ok, #quic_decoded{frames = Frames}} <- app_packets(
            Effects, generation_keys(ServerApSecret, 0)
        ),
        Frame <- Frames,
        is_ack(Frame)
    ].

%% Every 1-RTT packet outcome of the server's datagrams, decoded with `Keys`.
app_packets(Effects, Keys) ->
    [
        Outcome
     || Datagram <- sends(Effects),
        Outcome <- roadrunner_quic_recv:datagram(
            Datagram, byte_size(?DCID), #{application => Keys}, #{}
        )
    ].

%% Decode the application (1-RTT) frames the connection sent, then keep just
%% the STREAM frames.
sent_stream_frames(Effects, ServerApSecret) ->
    Frames = ?TC:frames(
        sends(Effects),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
        byte_size(?DCID)
    ),
    [Frame || {stream, _Sid, _Off, _Data, _Fin} = Frame <- Frames].

%% Every frame the server put on the wire at the application level (decoded with
%% its 1-RTT keys), for asserting control frames like RESET_STREAM/STOP_SENDING.
sent_app_frames(Effects, ServerApSecret) ->
    ?TC:frames(
        sends(Effects),
        application,
        #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
        byte_size(?DCID)
    ).

%% The frames of the server's Initial-level reply (a handshake-phase close).
initial_close_frames(Effects) ->
    ?TC:frames(
        sends(Effects),
        initial,
        #{initial => roadrunner_quic_keys:initial_server(?DCID)},
        byte_size(?DCID)
    ).

emits(Effects) ->
    [Emit || {emit, _Owner, _Event} = Emit <- Effects].

%% The CONNECTION_CLOSE frames among the server's 1-RTT datagrams.
close_frames(Effects, ServerApSecret) ->
    [F || {connection_close, _, _, _, _} = F <- sent_app_frames(Effects, ServerApSecret)].

%% Connected, with a request on stream 0 answered by a final write too large
%% for the congestion window, and a graceful close asked for: the close is
%% held by the unsent bytes.
held_response_closing() ->
    {State, ClientApSecret, ServerApSecret} = connect_owned(),
    Request = app_datagram([{stream, 0, 0, ~"req", true}], 0, ClientApSecret),
    {State1, _} = ?M:handle_datagram(?NOW, ?PEER, Request, State),
    {State2, Sent} = send_final(0, binary:copy(~"x", 100000), ?NOW, State1),
    {State3, Effects} = ?M:handle_call(
        self(), make_ref(), {close_when_done, 16#0100, ~""}, ?NOW, State2
    ),
    ?assertEqual(connected, ?M:phase(State3)),
    ?assertEqual([], close_frames(Effects, ServerApSecret)),
    {State3, ClientApSecret, ServerApSecret, largest_app_pn(Sent, ServerApSecret)}.

%% An ACK of every 1-RTT packet up to `Largest`, in a client datagram
%% numbered `PN`.
ack_through(Largest, PN, ClientApSecret) ->
    app_datagram([ack_frame_through(Largest)], PN, ClientApSecret).

ack_frame_through(Largest) ->
    {ack, Largest, 0, Largest, [], undefined}.

%% The reply results addressed to a given send Ref (a parked send emits none
%% until released; a released one emits exactly one).
replies_for(Effects, Ref) ->
    [Result || {reply, _From, R, Result} <- Effects, R =:= Ref].

%% The largest 1-RTT packet number among the server's sent datagrams, decoded
%% with the server's application keys; used to acknowledge what is in flight.
largest_app_pn(Effects, ServerApSecret) ->
    lists:max(app_pns(Effects, ServerApSecret)).

%% The numbers of the 1-RTT packets among them, in the order they are sent.
app_pns(Effects, ServerApSecret) ->
    Keys = #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
    [
        PN
     || Datagram <- sends(Effects),
        {ok, #quic_decoded{level = application, pn = PN}} <-
            roadrunner_quic_recv:datagram(Datagram, byte_size(?DCID), Keys, #{})
    ].

%% Drive send + ACK rounds until the server stops sending stream-0 data
%% (flow-blocked): each cumulative ACK grows the congestion window and frees the
%% in-flight bytes so the next pass sends more. Returns the total stream bytes
%% sent, the final state, and the next free client packet number.
flush_with_acks(State, Effects, ServerApSecret, ClientApSecret, AckPN) ->
    Sent = iolist_to_binary([
        D
     || {stream, 0, _, D, _} <- sent_stream_frames(Effects, ServerApSecret)
    ]),
    case Sent of
        <<>> ->
            {<<>>, State, AckPN};
        _ ->
            Largest = largest_app_pn(Effects, ServerApSecret),
            Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], AckPN, ClientApSecret),
            {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Ack, State),
            {Rest, Final, FinalAckPN} = flush_with_acks(
                State1, Effects1, ServerApSecret, ClientApSecret, AckPN + 1
            ),
            {<<Sent/binary, Rest/binary>>, Final, FinalAckPN}
    end.

%% Like flush_with_acks/5 but accumulates every application frame across the
%% ACK-paced rounds, so a test can find frames other than STREAM (e.g.
%% DATA_BLOCKED). Stops once a round carries no more stream data; the
%% accumulator order is irrelevant to the membership assertions.
flush_app_frames(State, Effects, ServerApSecret, ClientApSecret, AckPN) ->
    flush_app_frames(State, Effects, ServerApSecret, ClientApSecret, AckPN, []).

flush_app_frames(State, Effects, ServerApSecret, ClientApSecret, AckPN, Acc) ->
    Frames = sent_app_frames(Effects, ServerApSecret),
    Acc1 = lists:foldl(fun(Frame, A) -> [Frame | A] end, Acc, Frames),
    case [D || {stream, 0, _, D, _} <- Frames] of
        [] ->
            Acc1;
        _ ->
            Largest = largest_app_pn(Effects, ServerApSecret),
            Ack = app_datagram([{ack, Largest, 0, Largest, [], undefined}], AckPN, ClientApSecret),
            {State1, Effects1} = ?M:handle_datagram(?NOW, ?PEER, Ack, State),
            flush_app_frames(State1, Effects1, ServerApSecret, ClientApSecret, AckPN + 1, Acc1)
    end.

arm_deadline(Effects) ->
    [AtMs] = [At || {arm_timer, pto, At} <- Effects],
    AtMs.

%% The contiguous send offsets for a run of slice sizes: each offset is the
%% total bytes emitted before it.
expected_offsets(_Acc, []) ->
    [];
expected_offsets(Acc, [Size | Rest]) ->
    [Acc | expected_offsets(Acc + Size, Rest)].
