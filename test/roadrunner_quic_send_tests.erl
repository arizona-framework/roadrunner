-module(roadrunner_quic_send_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../include/roadrunner_quic.hrl").

-define(M, roadrunner_quic_send).

-define(DCID, <<1, 2, 3, 4, 5, 6, 7, 8>>).
-define(SCID, <<9, 10, 11, 12>>).

%% =============================================================================
%% Round trips: a sent datagram decodes back through roadrunner_quic_recv
%% (the RFC-9001-A.3-validated inverse) to the same frames/level/pn.
%% =============================================================================

%% An Initial-bearing datagram is padded to 1200 and decodes to its frames
%% (the trailing zero padding is ignored by the receiver).
initial_round_trip_test() ->
    Frames = [{crypto, 0, <<"server-hello-bytes">>}],
    Entries = #{initial => #quic_entry{frames = Frames, keys = initial_keys(), pn = 0}},
    {Datagram, Sent} = datagram(Entries, ?DCID, ?SCID),
    ?assertEqual(1200, byte_size(Datagram)),
    ?assertEqual(
        [{ok, #quic_decoded{level = initial, pn = 0, frames = Frames}}],
        recv(Datagram, #{initial => initial_keys()})
    ),
    ?assertMatch([#quic_sent{level = initial, pn = 0, ack_eliciting = true}], Sent).

%% An Initial packet that does not ask for an ACK leaves its datagram as it is:
%% only a client pads every one (RFC 9000 §14.1).
initial_without_an_ack_eliciting_frame_is_not_padded_test() ->
    [
        begin
            Entries = #{initial => #quic_entry{frames = [Frame], keys = initial_keys(), pn = 2}},
            {Datagram, [#quic_sent{length = Length}]} = datagram(Entries, ?DCID, ?SCID),
            ?assertEqual(Length, byte_size(Datagram)),
            ?assert(Length < 100)
        end
     || Frame <- [{ack, 1, 0, 1, [], undefined}, {connection_close, transport, 10, 0, <<>>}]
    ].

%% `packet_size/5` is what the packet takes, or a byte more when its Length
%% field takes one byte and not two (RFC 9000 §16: up to 63).
packet_size_test() ->
    Extra = fun(Level, Keys, PN, Frames) ->
        Entry = #quic_entry{frames = Frames, keys = Keys, pn = PN},
        {_, [#quic_sent{length = Length}]} = datagram(#{Level => Entry}, ?DCID, ?SCID),
        ?M:packet_size(Level, ?DCID, ?SCID, PN, Frames) - Length
    end,
    Crypto = fun(Size) -> [{crypto, 0, binary:copy(~"x", Size)}] end,
    ?assertEqual(1, Extra(initial, initial_keys(), 0, [ping])),
    ?assertEqual(1, Extra(handshake, handshake_keys(), 0, [ping])),
    ?assertEqual(0, Extra(initial, initial_keys(), 0, Crypto(120))),
    ?assertEqual(0, Extra(initial, initial_keys(), 300, Crypto(900))),
    ?assertEqual(0, Extra(handshake, handshake_keys(), 70000, Crypto(900))).

%% A Handshake-only datagram is not padded to 1200.
handshake_round_trip_test() ->
    Frames = [{crypto, 0, <<"encrypted-extensions-and-cert">>}],
    Entries = #{handshake => #quic_entry{frames = Frames, keys = handshake_keys(), pn = 5}},
    {Datagram, Sent} = datagram(Entries, ?DCID, ?SCID),
    ?assert(byte_size(Datagram) < 1200),
    ?assertEqual(
        [{ok, #quic_decoded{level = handshake, pn = 5, frames = Frames}}],
        recv(Datagram, #{handshake => handshake_keys()})
    ),
    %% A single non-Initial packet is the whole (unpadded) datagram, so its
    %% recorded length equals the datagram size; the record also carries the
    %% frames for retransmission.
    ?assertEqual(
        [
            #quic_sent{
                level = handshake,
                pn = 5,
                length = byte_size(Datagram),
                ack_eliciting = true,
                frames = Frames
            }
        ],
        Sent
    ).

%% A multi-byte packet number is encoded at its minimal width and decodes
%% back to the same value.
multi_byte_pn_round_trip_test() ->
    Frames = [{crypto, 0, <<"handshake-with-a-wide-packet-number">>}],
    Entries = #{handshake => #quic_entry{frames = Frames, keys = handshake_keys(), pn = 16#1234}},
    {Datagram, Sent} = datagram(Entries, ?DCID, ?SCID),
    ?assertEqual(
        [{ok, #quic_decoded{level = handshake, pn = 16#1234, frames = Frames}}],
        recv(Datagram, #{handshake => handshake_keys()})
    ),
    ?assertMatch([#quic_sent{pn = 16#1234}], Sent).

%% Version, DCID, and SCID are not header-protected, so a produced long
%% packet's header fields can be read straight off the wire (pins the
%% encode_long arguments independently of the receiver).
header_fields_test() ->
    Frames = [{crypto, 0, <<"handshake-crypto-payload">>}],
    Entries = #{handshake => #quic_entry{frames = Frames, keys = handshake_keys(), pn = 5}},
    {Datagram, _} = datagram(Entries, ?DCID, ?SCID),
    <<_FirstByte, Version:32, DCIDLen, AfterDCIDLen/binary>> = Datagram,
    <<DCID:DCIDLen/binary, SCIDLen, SCID:SCIDLen/binary, _/binary>> = AfterDCIDLen,
    ?assertEqual(16#00000001, Version),
    ?assertEqual(?DCID, DCID),
    ?assertEqual(?SCID, SCID).

%% Coalescing an Initial with a 1-RTT packet is a contract violation (the
%% trailing 1200 pad would corrupt the short-header packet).
initial_with_application_rejected_test() ->
    Entries = #{
        initial => #quic_entry{
            frames = [{crypto, 0, <<"server-hello">>}], keys = initial_keys(), pn = 0
        },
        application => #quic_entry{
            frames = [{stream, 0, 0, <<"body">>, true}], keys = application_keys(), pn = 0
        }
    },
    ?assertError(initial_with_application_coalesced, datagram(Entries, ?DCID, ?SCID)).

%% A 1-RTT short-header datagram carries the explicit key phase.
application_round_trip_test() ->
    Frames = [{stream, 0, 0, <<"application-response-body">>, true}],
    Entries = #{
        application => #quic_entry{
            frames = Frames, keys = application_keys(), pn = 9, key_phase = 1
        }
    },
    {Datagram, _Sent} = datagram(Entries, ?DCID, ?SCID),
    ?assert(byte_size(Datagram) < 1200),
    ?assertMatch(
        [{ok, #quic_decoded{level = application, pn = 9, frames = Frames, key_phase = 1}}],
        recv(Datagram, #{application => application_keys()})
    ).

%% Key phase defaults to 0 when omitted.
%% RFC 9000 §8.2: a 1-RTT packet with `pad_to` is expanded with PADDING
%% frames to exactly that size, and still decodes to its frames; one already
%% larger stays as it is.
application_pad_to_test() ->
    Frames = [{path_response, ~"8 bytes!"}],
    Entry = #quic_entry{frames = Frames, keys = application_keys(), pn = 3, pad_to = 1200},
    {Datagram, [#quic_sent{length = 1200}]} = datagram(#{application => Entry}, ?DCID, ?SCID),
    ?assertEqual(1200, byte_size(Datagram)),
    ?assertMatch(
        [
            {ok, #quic_decoded{
                level = application, pn = 3, frames = [{path_response, ~"8 bytes!"}, padding]
            }}
        ],
        recv(Datagram, #{application => application_keys()})
    ),
    Small = Entry#quic_entry{pad_to = 10},
    {Bare, _} = datagram(#{application => Small}, ?DCID, ?SCID),
    {Unpadded, _} = datagram(#{application => Entry#quic_entry{pad_to = 0}}, ?DCID, ?SCID),
    ?assertEqual(byte_size(Unpadded), byte_size(Bare)).

%% RFC 9000 §10.3: a 1-RTT packet is at least 30 bytes (22 more than the
%% server's 8-byte ids), padded when the client's id is shorter, so a reset
%% from the client is indistinguishable from any packet of ours. A pad_to
%% below that changes nothing.
application_min_packet_size_test() ->
    Entry = #quic_entry{frames = [ping], keys = application_keys(), pn = 1},
    {Datagram, _} = datagram(#{application => Entry}, <<>>, ?SCID),
    ?assertEqual(30, byte_size(Datagram)),
    {Small, _} = datagram(#{application => Entry#quic_entry{pad_to = 10}}, <<>>, ?SCID),
    ?assertEqual(30, byte_size(Small)),
    ?assertMatch(
        [{ok, #quic_decoded{level = application, frames = [ping]}}],
        roadrunner_quic_recv:datagram(Datagram, 0, #{application => application_keys()}, #{})
    ).

application_default_key_phase_test() ->
    Frames = [{stream, 0, 0, <<"more-body-data">>, false}],
    Entries = #{application => #quic_entry{frames = Frames, keys = application_keys(), pn = 1}},
    {Datagram, _} = datagram(Entries, ?DCID, ?SCID),
    ?assertMatch(
        [{ok, #quic_decoded{level = application, pn = 1, frames = Frames, key_phase = 0}}],
        recv(Datagram, #{application => application_keys()})
    ).

%% Initial and Handshake coalesce into one 1200-byte datagram, in order,
%% and each decodes with its own level keys.
coalesced_datagram_test() ->
    InitialFrames = [{crypto, 0, <<"server-hello">>}],
    HandshakeFrames = [{crypto, 0, <<"ee-cert-certverify-finished">>}],
    Entries = #{
        initial => #quic_entry{frames = InitialFrames, keys = initial_keys(), pn = 0},
        handshake => #quic_entry{frames = HandshakeFrames, keys = handshake_keys(), pn = 0}
    },
    {Datagram, Sent} = datagram(Entries, ?DCID, ?SCID),
    ?assertEqual(1200, byte_size(Datagram)),
    ?assertEqual(
        [
            {ok, #quic_decoded{level = initial, pn = 0, frames = InitialFrames}},
            {ok, #quic_decoded{level = handshake, pn = 0, frames = HandshakeFrames}}
        ],
        recv(Datagram, #{initial => initial_keys(), handshake => handshake_keys()})
    ),
    ?assertMatch([#quic_sent{level = initial}, #quic_sent{level = handshake}], Sent).

%% A sub-4-byte payload (one PING) is padded for the header-protection
%% sample; the PING survives and trailing PADDING frames fill the rest.
small_packet_padded_test() ->
    Entries = #{handshake => #quic_entry{frames = [ping], keys = handshake_keys(), pn = 3}},
    {Datagram, _} = datagram(Entries, ?DCID, ?SCID),
    [{ok, #quic_decoded{frames = Frames}}] = recv(Datagram, #{handshake => handshake_keys()}),
    ?assertEqual(ping, hd(Frames)),
    ?assert(lists:all(fun(F) -> F =:= padding end, tl(Frames))).

%% =============================================================================
%% Sent records: ack-eliciting classification (RFC 9002 §2).
%% =============================================================================

ack_eliciting_classification_test() ->
    Cases = [
        {[{crypto, 0, <<"data">>}], true},
        {[{ack, 0, 0, 0, [], undefined}], false},
        {[{connection_close, transport, 0, 0, <<>>}], false},
        {[padding, padding, padding, padding], false}
    ],
    [
        begin
            Entry = #quic_entry{frames = Frames, keys = handshake_keys(), pn = 1},
            {_, [#quic_sent{ack_eliciting = AckEliciting}]} = datagram(
                #{handshake => Entry}, ?DCID, ?SCID
            ),
            ?assertEqual(Expected, AckEliciting)
        end
     || {Frames, Expected} <- Cases
    ].

%% =============================================================================
%% STREAM data budget: a budgeted slice fills the 1200-byte datagram without
%% exceeding it (RFC 9000 §14).
%% =============================================================================

%% With the minimal overhead (8-byte DCID, 1-byte packet number, stream 0 at
%% offset 0, no same-packet ACK), the budgeted slice plus its framing exactly
%% fills the 1200-byte datagram.
stream_room_fills_to_limit_test() ->
    {Budget, Size} = budget_datagram_size(?DCID, 0, [], 0, 0),
    ?assertEqual(1170, Budget),
    ?assertEqual(1200, Size).

%% Across a same-packet ACK, wide stream id / offset / packet number, and a
%% zero-length DCID, the budgeted slice never pushes the datagram past 1200.
stream_room_never_exceeds_limit_test() ->
    Cases = [
        {?DCID, 0, [{ack, 5, 0, 3, [], undefined}], 0, 0},
        {?DCID, 16#1234, [], 100000, 1000000},
        {?DCID, 16#123456, [{ack, 9, 0, 0, [{0, 0}], undefined}], 16#3FFFFFFF, 16#3FFFFFFF},
        {<<>>, 0, [], 0, 0}
    ],
    [
        begin
            {Budget, Size} = budget_datagram_size(DCID, PN, AckFrames, Sid, Offset),
            ?assert(Budget > 0),
            ?assert(Size =< 1200)
        end
     || {DCID, PN, AckFrames, Sid, Offset} <- Cases
    ].

%% =============================================================================
%% Helpers
%% =============================================================================

%% Build a 1-RTT datagram whose STREAM frame carries exactly a budgeted slice
%% (preceded by any same-packet ACK), returning the budget and the datagram
%% size for the fits-within-1200 assertions.
budget_datagram_size(DCID, PN, AckFrames, Sid, Offset) ->
    Budget = ?M:stream_room(DCID, PN, AckFrames) - ?M:stream_header_size(Sid, Offset),
    Frames = AckFrames ++ [{stream, Sid, Offset, <<0:(Budget * 8)>>, false}],
    Entry = #quic_entry{frames = Frames, keys = application_keys(), pn = PN},
    {Datagram, _} = datagram(#{application => Entry}, DCID, ?SCID),
    {Budget, byte_size(Datagram)}.

%% A datagram as the other side gets it.
datagram(Entries, DCID, SCID) ->
    {Datagram, Sent} = ?M:datagram(Entries, DCID, SCID),
    {iolist_to_binary(Datagram), Sent}.

recv(Datagram, Keys) ->
    roadrunner_quic_recv:datagram(Datagram, byte_size(?DCID), Keys, #{}).

initial_keys() ->
    #quic_keys{key = {aes_128_gcm, <<31:128>>}, iv = <<32:96>>, hp = {aes_128_ecb, <<33:128>>}}.
handshake_keys() ->
    #quic_keys{key = {aes_128_gcm, <<11:128>>}, iv = <<12:96>>, hp = {aes_128_ecb, <<13:128>>}}.
application_keys() ->
    #quic_keys{key = {aes_128_gcm, <<21:128>>}, iv = <<22:96>>, hp = {aes_128_ecb, <<23:128>>}}.
