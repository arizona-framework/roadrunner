-module(roadrunner_quic_send).
-moduledoc false.

%% QUIC v1 send pipeline (RFC 9000 §12.2/§14.1, RFC 9001 §5), pure: the
%% inverse of `roadrunner_quic_recv`.
%%
%% Given the frames to send per encryption level (each with its keys and
%% packet number), it encodes the frames, AEAD-seals each packet (the
%% unprotected header is the associated data), applies header protection,
%% and coalesces the packets into ONE UDP datagram in increasing
%% encryption-level order (Initial, then Handshake, then 1-RTT). It returns
%% the datagram bytes plus a per-packet record (level, packet number,
%% length, ack-eliciting?) the connection loop feeds into loss/ACK/CC
%% tracking.
%%
%% Pure and stateless: the chosen frames, keys, and packet numbers are
%% inputs. Frame selection, ACK generation, retransmission, packet-number
%% assignment, and all anti-amplification/CC/loss state stay in the loop;
%% this module assembles whatever it is handed. The loop gates the result
%% against the §8.1 anti-amplification budget (it owns `roadrunner_quic_amp`)
%% before sending, so this module never caps or defers.
%%
%% Two paddings, deliberately distinct: every packet's plaintext is padded
%% to the RFC 9001 §5.4.2 header-protection-sample minimum before sealing,
%% and a datagram whose Initial packet asks for an ACK is padded once at the
%% end to the RFC 9000 §14.1 minimum of 1200 bytes with trailing zero bytes
%% (`roadrunner_quic_recv` stops at them). The trailing pad is valid only
%% when the datagram's last packet is long-header, so coalescing an Initial
%% with a 1-RTT (short-header) packet is rejected: a server never holds
%% 1-RTT keys while still sending Initials, so it never arises. A 1-RTT
%% packet that must fill its datagram (one carrying PATH_CHALLENGE or
%% PATH_RESPONSE, RFC 9000 §8.2) is instead expanded inside its plaintext
%% with PADDING frames, to the size its entry's `pad_to` asks for.
%%
%% A sent-record's `length` is the bare per-packet wire size; the §14.1
%% trailing pad belongs to the datagram, not any packet, so the loop
%% accounts anti-amplification and congestion-control datagram bytes via
%% the returned datagram's size. The record also carries the packet's
%% frames so the loop can retransmit them if it is later declared lost.

-export([datagram/3, stream_data_budget/5, max_payload/4, packet_size/5]).
%% Exported for the connection loop's ack-tracking and loss-retransmit
%% decisions: the single source of truth for which frames are ack-eliciting.
-export([ack_eliciting/1, is_ack_eliciting/1]).

-include("roadrunner_quic.hrl").

-export_type([level/0, entry/0, sent/0]).

%% The QUIC v1 version number (RFC 9000 §15); this is a v1-only endpoint.
-define(QUIC_V1, 16#00000001).
%% RFC 9000 §14.1: a datagram carrying an ack-eliciting Initial packet is
%% >= 1200 bytes.
-define(MIN_INITIAL_DATAGRAM, 1200).
%% RFC 9000 §14: 1200 bytes is the conservative path limit every QUIC path is
%% guaranteed to carry without fragmentation, and the ceiling a 1-RTT datagram
%% targets until path MTU discovery (a follow-up) proves a larger size.
-define(MAX_1RTT_DATAGRAM, 1200).
%% RFC 9001 §5.4.2: the header-protection sample is 16 bytes at 4 past the
%% packet-number start, so the plaintext must seal to at least that; 4
%% bytes of plaintext covers the worst case (a 1-byte packet number).
-define(MIN_SAMPLE_PLAINTEXT, 4).
%% RFC 9000 §10.3: every packet SHOULD be at least 22 bytes longer than the
%% connection ids the peer must use toward us (the server's fixed 8 bytes),
%% so a stateless reset the peer sends looks like any packet of ours. Only a
%% 1-RTT packet to a client id shorter than 8 bytes is ever smaller.
-define(MIN_SHORT_PACKET, 30).
%% AEAD authentication tag length (RFC 9001 §5.3).
-define(TAG_LEN, 16).

-type level() :: initial | handshake | application.

-type entry() :: #quic_entry{keys :: roadrunner_quic_keys:keys()}.

-type sent() :: #quic_sent{}.

-doc """
Assemble one UDP datagram from the per-level send entries. `Entries` maps
each encryption level to send to its `#quic_entry{}` (frames, keys, packet
number, and for the application level the key phase and the size to pad
to); packets are built in
Initial, Handshake, 1-RTT order. `DCID` is the destination connection id
(the peer's chosen source id) and `SCID` the server's source id (used by
long headers only). Returns the datagram bytes and one sent-record per
packet, in datagram order.
""".
-spec datagram(#{level() => entry()}, binary(), binary()) -> {binary(), [sent()]}.
datagram(Entries, DCID, SCID) ->
    {Packets, Sent} = build_levels([initial, handshake, application], Entries, DCID, SCID),
    {pad_datagram(iolist_to_binary(Packets), Entries), Sent}.

%% =============================================================================
%% Internal
%% =============================================================================

%% Build a packet for each present level in the given order; body recursion
%% so the wires and records come out in datagram order.
-spec build_levels([level()], #{level() => entry()}, binary(), binary()) ->
    {[binary()], [sent()]}.
build_levels([], _Entries, _DCID, _SCID) ->
    {[], []};
build_levels([Level | Rest], Entries, DCID, SCID) ->
    case Entries of
        #{Level := Entry} ->
            {Wire, Record} = build_packet(Level, Entry, DCID, SCID),
            {Wires, Records} = build_levels(Rest, Entries, DCID, SCID),
            {[Wire | Wires], [Record | Records]};
        #{} ->
            build_levels(Rest, Entries, DCID, SCID)
    end.

%% Encode + seal + header-protect one packet, returning the wire bytes and
%% its sent-record.
-spec build_packet(level(), entry(), binary(), binary()) -> {binary(), sent()}.
build_packet(
    Level,
    #quic_entry{
        frames = Frames,
        keys = #quic_keys{key = Key, iv = IV, hp = HP},
        pn = PN,
        key_phase = KeyPhase,
        pad_to = PadTo
    },
    DCID,
    SCID
) ->
    PNLen = roadrunner_quic_packet:pn_length(PN),
    Plaintext = pad_plaintext(
        iolist_to_binary([roadrunner_quic_frame:encode(F) || F <- Frames]),
        plaintext_floor(Level, PadTo, DCID, PNLen)
    ),
    Header = header(Level, DCID, SCID, PN, byte_size(Plaintext) + ?TAG_LEN, KeyPhase),
    Sealed = roadrunner_quic_aead:seal(Key, IV, PN, Header, Plaintext),
    Protected = roadrunner_quic_aead:protect_header(HP, Header, Sealed, byte_size(Header) - PNLen),
    Wire = <<Protected/binary, Sealed/binary>>,
    Record = #quic_sent{
        level = Level,
        pn = PN,
        length = byte_size(Wire),
        ack_eliciting = ack_eliciting(Frames),
        frames = Frames
    },
    {Wire, Record}.

%% The unprotected header through the packet number (the AEAD associated
%% data). A long header's Length must count the sealed payload, so it is
%% built with a placeholder of the sealed size; a short header has no
%% Length field and carries the key phase.
-spec header(level(), binary(), binary(), non_neg_integer(), non_neg_integer(), 0 | 1) ->
    binary().
header(application, DCID, _SCID, PN, _SealedSize, KeyPhase) ->
    [Header, _] = roadrunner_quic_packet:encode_short(DCID, PN, <<>>, false, KeyPhase),
    Header;
header(Level, DCID, SCID, PN, SealedSize, _KeyPhase) ->
    [Header, _] = roadrunner_quic_packet:encode_long(
        Level, ?QUIC_V1, DCID, SCID, <<>>, PN, <<0:(SealedSize * 8)>>
    ),
    Header.

%% The plaintext size a packet must reach: the header-protection-sample
%% minimum (RFC 9001 §5.4.2), or, for a 1-RTT packet, the size that makes
%% the whole packet (short header, plaintext and AEAD tag) its `PadTo`,
%% and never shorter than ?MIN_SHORT_PACKET, long.
-spec plaintext_floor(level(), non_neg_integer(), binary(), 1..4) -> non_neg_integer().
plaintext_floor(application, PadTo, DCID, PNLen) ->
    max(
        ?MIN_SAMPLE_PLAINTEXT,
        max(PadTo, ?MIN_SHORT_PACKET) - (1 + byte_size(DCID) + PNLen) - ?TAG_LEN
    );
plaintext_floor(_Level, _PadTo, _DCID, _PNLen) ->
    ?MIN_SAMPLE_PLAINTEXT.

%% Pad a packet's plaintext to `Floor` bytes with PADDING frames (zero
%% bytes) before it is sealed.
-spec pad_plaintext(binary(), non_neg_integer()) -> binary().
pad_plaintext(Plaintext, Floor) when byte_size(Plaintext) >= Floor ->
    Plaintext;
pad_plaintext(Plaintext, Floor) ->
    <<Plaintext/binary, 0:((Floor - byte_size(Plaintext)) * 8)>>.

%% Pad a datagram whose Initial packet asks for an ACK to the RFC 9000 §14.1
%% minimum with trailing zero bytes. One that only acknowledges or closes need
%% not be, unlike a client's, and 1200 bytes would be a third of what may go to
%% a client not validated yet (§8.1). Coalescing an Initial with a 1-RTT
%% packet is a contract violation: the 1-RTT short header has no Length, so
%% the trailing pad would fold into its ciphertext and the peer could not
%% decrypt it. A server never has 1-RTT keys while still sending Initials,
%% so this never arises; reject it rather than emit a corrupt datagram.
-spec pad_datagram(binary(), #{level() => entry()}) -> binary().
pad_datagram(_Datagram, #{initial := _, application := _}) ->
    error(initial_with_application_coalesced);
pad_datagram(Datagram, #{initial := #quic_entry{frames = Frames}}) when
    byte_size(Datagram) < ?MIN_INITIAL_DATAGRAM
->
    case ack_eliciting(Frames) of
        true -> <<Datagram/binary, 0:((?MIN_INITIAL_DATAGRAM - byte_size(Datagram)) * 8)>>;
        false -> Datagram
    end;
pad_datagram(Datagram, _Entries) ->
    Datagram.

-doc """
The largest STREAM-frame data slice whose 1-RTT datagram still fits the
conservative `?MAX_1RTT_DATAGRAM` path limit. The datagram is the short header
(first byte, the peer's `DCID`, the packet number), the ACK frame carried in
the same packet (if any), the STREAM frame header (type, Stream ID, Offset,
Length), the data, and the AEAD tag. The Length field is sized for a 2-byte
varint, which holds for every slice up to 16383 bytes (far past the limit), so
the returned budget can never make the datagram exceed it.
""".
-spec stream_data_budget(
    binary(),
    non_neg_integer(),
    [roadrunner_quic_frame:frame()],
    non_neg_integer(),
    non_neg_integer()
) ->
    non_neg_integer().
stream_data_budget(DCID, PN, AckFrames, Sid, Offset) ->
    ShortHeader = 1 + byte_size(DCID) + roadrunner_quic_packet:pn_length(PN),
    AckBytes = iolist_size([roadrunner_quic_frame:encode(F) || F <- AckFrames]),
    OffsetBytes =
        case Offset of
            0 -> 0;
            _ -> roadrunner_quic_varint:encoded_size(Offset)
        end,
    StreamHeader = 1 + roadrunner_quic_varint:encoded_size(Sid) + OffsetBytes + 2,
    Overhead = ShortHeader + AckBytes + StreamHeader + ?TAG_LEN,
    max(0, ?MAX_1RTT_DATAGRAM - Overhead).

-doc """
The frame bytes one packet at `Level` with packet number `PN` can carry and
still fit a 1200-byte datagram (RFC 9000 §14): the datagram limit less the
packet header (a long header's Length field sized for a 2-byte varint, which
holds up to 16383 bytes) and the AEAD tag.
""".
-spec max_payload(level(), binary(), binary(), non_neg_integer()) -> non_neg_integer().
max_payload(Level, DCID, SCID, PN) ->
    Header = header(Level, DCID, SCID, PN, ?MAX_1RTT_DATAGRAM, 0),
    ?MAX_1RTT_DATAGRAM - byte_size(Header) - ?TAG_LEN.

-doc """
The bytes a packet of these frames takes of its datagram, a byte too many when
its Length field fits one: what is left is room for a packet behind it (RFC
9000 §12.2).
""".
-spec packet_size(
    level(), binary(), binary(), non_neg_integer(), [roadrunner_quic_frame:frame()]
) -> non_neg_integer().
packet_size(Level, DCID, SCID, PN, Frames) ->
    Payload = iolist_size([roadrunner_quic_frame:encode(F) || F <- Frames]),
    ?MAX_1RTT_DATAGRAM - max_payload(Level, DCID, SCID, PN) + max(Payload, ?MIN_SAMPLE_PLAINTEXT).

%% A packet is ack-eliciting if it carries any frame other than PADDING,
%% ACK, or CONNECTION_CLOSE (RFC 9002 §2).
-doc false.
-spec ack_eliciting([roadrunner_quic_frame:frame()]) -> boolean().
ack_eliciting(Frames) ->
    lists:any(fun is_ack_eliciting/1, Frames).

%% A single frame is ack-eliciting unless it is PADDING, ACK, or
%% CONNECTION_CLOSE.
-doc false.
-spec is_ack_eliciting(roadrunner_quic_frame:frame()) -> boolean().
is_ack_eliciting(padding) -> false;
is_ack_eliciting({ack, _, _, _, _, _}) -> false;
is_ack_eliciting({connection_close, _, _, _, _}) -> false;
is_ack_eliciting(_) -> true.
