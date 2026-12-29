-module(roadrunner_quic_test_client).
-moduledoc false.

%% Shared in-test QUIC client driver: the crypto/codec primitives a test
%% needs to play the QUIC client against the native server modules, used by
%% both the pure-value `roadrunner_quic_conn_state` tests and the
%% `roadrunner_quic_connection` process tests. The TLS 1.3 key schedule
%% itself is a handful of `roadrunner_quic_tls_crypto` calls each test makes
%% inline (the explicit client derivation is part of what the test asserts);
%% this module supplies the ClientHello codec, the packet sealing, and the
%% server-reply decoding so neither is duplicated.

-include_lib("public_key/include/public_key.hrl").
-include("../include/roadrunner_quic.hrl").

-export([key_material/0, signer/1, gen_keypair/0]).
-export([client_hello_framed/1, client_hello_framed/3, client_hello_framed/4]).
-export([seal/6, seal_initial/6, seal_raw/6, seal_raw_reserved/6, seal_shortened/4]).
-export([crypto_bytes/4, frames/4]).
-export([server_hello_key_share/1, deframe_all/1]).
-export([
    parse_server_hello/1,
    parse_encrypted_extensions/1,
    parse_certificate/1,
    parse_certificate_verify/1,
    parse_finished/1
]).
-export([verify_server_certificate_verify/4]).

%% TLS handshake message types (RFC 8446 §4).
-define(CLIENT_HELLO, 1).
-define(SERVER_HELLO, 2).

%% ClientHello wire constants (RFC 8446 §4.1.2).
-define(LEGACY_VERSION, 16#0303).
-define(TLS_1_3, 16#0304).
-define(CIPHER_AES_128_GCM_SHA256, 16#1301).
-define(GROUP_X25519, 16#001D).
-define(EXT_SUPPORTED_GROUPS, 16#000A).
-define(EXT_SIGNATURE_ALGORITHMS, 16#000D).
-define(EXT_ALPN, 16#0010).
-define(EXT_SUPPORTED_VERSIONS, 16#002B).
-define(EXT_KEY_SHARE, 16#0033).
-define(EXT_QUIC_TRANSPORT_PARAMS, 16#0039).

%% Signature schemes (RFC 8446 §4.2.3) the server may sign with.
-define(SIG_RSA_PSS_RSAE_SHA256, 16#0804).
-define(SIG_ECDSA_SECP256R1_SHA256, 16#0403).
-define(SIG_ED25519, 16#0807).

%% The server CertificateVerify signature context (RFC 8446 §4.4.3).
-define(CERT_VERIFY_CONTEXT, ~"TLS 1.3, server CertificateVerify").

%% =============================================================================
%% Key material
%% =============================================================================

-doc """
An RSA key pair and its signature scheme (rsa_pss_rsae_sha256): one for all
tests of the node, as making it takes longer than the handshakes it is for.
""".
-spec key_material() -> {Scheme :: 16#0804, public_key:private_key()}.
key_material() ->
    case persistent_term:get({?MODULE, private_key}, undefined) of
        undefined ->
            PrivKey = public_key:generate_key({rsa, 2048, 65537}),
            ok = persistent_term:put({?MODULE, private_key}, PrivKey),
            {16#0804, PrivKey};
        PrivKey ->
            {16#0804, PrivKey}
    end.

-doc "What a server signs with, for a private key.".
-spec signer(public_key:private_key()) -> roadrunner_quic_tls_auth:signer().
signer(PrivKey) ->
    {ok, Signer} = roadrunner_quic_tls_auth:signer(PrivKey),
    Signer.

-doc "A fresh x25519 ephemeral key pair.".
-spec gen_keypair() -> {Pub :: binary(), Priv :: binary()}.
gen_keypair() ->
    crypto:generate_key(ecdh, x25519).

%% =============================================================================
%% ClientHello
%% =============================================================================

-doc """
A framed ClientHello (handshake-message bytes, RFC 8446 §4.1.2) offering
TLS 1.3, TLS_AES_128_GCM_SHA256, the given signature scheme, the x25519 group
with its key share, the `h3` ALPN, and a quic_transport_parameters extension
carrying `ClientSCID` as the `initial_source_connection_id` (the server
checks it against the client's Initial SCID, RFC 9000 §7.3, and requires the
extension's presence, RFC 9001 §8.2). `ClientSCID = none` omits the
extension entirely, to exercise the §8.2 missing-extension path. These bytes
are both the CRYPTO-frame payload and the first transcript element.
""".
-spec client_hello_framed(
    Scheme :: non_neg_integer(), ClientPub :: binary(), ClientSCID :: binary() | none
) -> binary().
client_hello_framed(Scheme, ClientPub, ClientSCID) ->
    client_hello_framed(Scheme, ClientPub, ClientSCID, []).

-doc """
As `client_hello_framed/3` but with the `{Key, Value}` `Overrides` set over
the default transport parameters, so a test can pin a small per-stream send window
(`initial_max_stream_data_*`) to exercise stream-level backpressure, or a
small `initial_max_streams_uni` to limit the server's own streams.
""".
-spec client_hello_framed(
    Scheme :: non_neg_integer(),
    ClientPub :: binary(),
    ClientSCID :: binary() | none,
    Overrides :: [
        {
            roadrunner_quic_transport_params:param_key(),
            roadrunner_quic_transport_params:param_value()
        }
    ]
) -> binary().
client_hello_framed(Scheme, ClientPub, ClientSCID, Overrides) ->
    client_hello_framed(#{
        scheme => Scheme,
        key_shares => [{?GROUP_X25519, ClientPub}],
        client_scid => ClientSCID,
        transport_params => Overrides
    }).

-doc """
As `client_hello_framed/4`, from a map: `scheme`, `key_shares` (the
`{Group, KeyExchange}` entries of the key_share extension, RFC 8446 §4.2.8)
and `client_scid` are required; `groups` (the supported_groups list, by
default the groups of the key shares), `signature_algorithms` (the offered
signature schemes, default `[scheme]`), `transport_params` (the overrides of
`client_hello_framed/4`, default none), `cipher_suites` (the offered suite
codepoints, default TLS_AES_128_GCM_SHA256 only) and `versions` (the
supported_versions list, default TLS 1.3 only) are optional, so a test can
steer the server's version, cipher suite and group negotiation. `none` for
`key_shares` or `groups` omits that extension.
""".
-spec client_hello_framed(#{
    scheme := non_neg_integer(),
    key_shares := [{non_neg_integer(), binary()}] | none,
    client_scid := binary() | none,
    groups => [non_neg_integer()] | none,
    signature_algorithms => [non_neg_integer()],
    transport_params => [
        {
            roadrunner_quic_transport_params:param_key(),
            roadrunner_quic_transport_params:param_value()
        }
    ],
    cipher_suites => [non_neg_integer()],
    versions => [non_neg_integer()]
}) -> binary().
client_hello_framed(#{scheme := Scheme, key_shares := KeyShares, client_scid := ClientSCID} = Opts) ->
    Random = crypto:strong_rand_bytes(32),
    Extensions = iolist_to_binary([
        supported_versions_ext(maps:get(versions, Opts, [?TLS_1_3])),
        supported_groups_ext(maps:get(groups, Opts, share_groups(KeyShares))),
        signature_algorithms_ext(maps:get(signature_algorithms, Opts, [Scheme])),
        alpn_ext(~"h3"),
        key_share_ext(KeyShares),
        transport_params_ext(ClientSCID, maps:get(transport_params, Opts, []))
    ]),
    CipherSuites = <<<<C:16>> || C <- maps:get(cipher_suites, Opts, [?CIPHER_AES_128_GCM_SHA256])>>,
    Body =
        <<?LEGACY_VERSION:16, Random/binary, 0:8, (byte_size(CipherSuites)):16, CipherSuites/binary,
            1:8, 0:8, (byte_size(Extensions)):16, Extensions/binary>>,
    iolist_to_binary(roadrunner_quic_tls_handshake:encode(?CLIENT_HELLO, Body)).

supported_versions_ext(Versions) ->
    List = <<<<V:16>> || V <- Versions>>,
    extension(?EXT_SUPPORTED_VERSIONS, <<(byte_size(List)):8, List/binary>>).

share_groups(none) -> none;
share_groups(KeyShares) -> [Group || {Group, _KeyExchange} <- KeyShares].

supported_groups_ext(none) ->
    <<>>;
supported_groups_ext(Groups) ->
    List = <<<<G:16>> || G <- Groups>>,
    extension(?EXT_SUPPORTED_GROUPS, <<(byte_size(List)):16, List/binary>>).

signature_algorithms_ext(Schemes) ->
    List = <<<<S:16>> || S <- Schemes>>,
    extension(?EXT_SIGNATURE_ALGORITHMS, <<(byte_size(List)):16, List/binary>>).

alpn_ext(Protocol) ->
    Entry = <<(byte_size(Protocol)):8, Protocol/binary>>,
    extension(?EXT_ALPN, <<(byte_size(Entry)):16, Entry/binary>>).

key_share_ext(none) ->
    <<>>;
key_share_ext(KeyShares) ->
    Entries = <<<<Group:16, (byte_size(Key)):16, Key/binary>> || {Group, Key} <- KeyShares>>,
    extension(?EXT_KEY_SHARE, <<(byte_size(Entries)):16, Entries/binary>>).

%% A quic_transport_parameters extension carrying the client's
%% initial_source_connection_id plus flow-control and stream limits, encoded
%% with the production codec so the wire bytes stay authoritative. The
%% 800000-byte windows are what the server seeds its send windows from
%% (deliberately distinct from roadrunner_quic_flow's 786432 default, so a
%% send test proves the window is the client's advertised value, not a
%% hardcoded fallback). The 3 unidirectional streams are the RFC 9114 §6.2
%% minimum an HTTP/3 client must allow the server. `none` emits no extension
%% at all; `Overrides` replace any of the defaults.
transport_params_ext(none, _Overrides) ->
    <<>>;
transport_params_ext(ClientSCID, Overrides) ->
    Defaults = [
        {initial_source_connection_id, ClientSCID},
        {initial_max_data, 800000},
        {initial_max_stream_data_bidi_local, 800000},
        {initial_max_stream_data_uni, 800000},
        {initial_max_streams_uni, 3}
    ],
    Body = iolist_to_binary(
        roadrunner_quic_transport_params:encode(
            roadrunner_quic_transport_params:new(Defaults ++ Overrides)
        )
    ),
    extension(?EXT_QUIC_TRANSPORT_PARAMS, Body).

extension(Type, Data) ->
    <<Type:16, (byte_size(Data)):16, Data/binary>>.

%% =============================================================================
%% Packet sealing (build client datagrams)
%% =============================================================================

-doc """
Build a one-level client datagram through the send pipeline. An Initial is
padded to 1200, satisfying the server's anti-amplification budget.
""".
-spec seal(
    roadrunner_quic_send:level(),
    non_neg_integer(),
    roadrunner_quic_keys:keys(),
    [roadrunner_quic_frame:frame()],
    binary(),
    binary()
) -> binary().
seal(Level, PN, Keys, Frames, DCID, SCID) ->
    Entries = #{Level => #quic_entry{frames = Frames, keys = Keys, pn = PN}},
    {Datagram, _Sent} = roadrunner_quic_send:datagram(Entries, DCID, SCID),
    fill(Level, iolist_to_binary(Datagram)).

%% A client fills up every datagram with an Initial packet, one with an ACK
%% alone as well (RFC 9000 §14.1). The send pipeline is a server's, which need
%% not.
-spec fill(roadrunner_quic_send:level(), binary()) -> binary().
fill(initial, Datagram) when byte_size(Datagram) < 1200 ->
    <<Datagram/binary, 0:((1200 - byte_size(Datagram)) * 8)>>;
fill(_Level, Datagram) ->
    Datagram.

-doc """
Build a client Initial datagram carrying `Token` in its Token field (RFC
9000 §17.2.2), as a client returning with a NEW_TOKEN token does, padded
with PADDING frames to the 1200-byte floor (§14.1).
""".
-spec seal_initial(
    non_neg_integer(),
    roadrunner_quic_keys:keys(),
    [roadrunner_quic_frame:frame()],
    binary(),
    binary(),
    binary()
) -> binary().
seal_initial(PN, #quic_keys{key = Key, iv = IV, hp = HP}, Frames, DCID, SCID, Token) ->
    PNLen = roadrunner_quic_packet:pn_length(PN),
    Encoded = iolist_to_binary([roadrunner_quic_frame:encode(F) || F <- Frames]),
    %% The header with a 2-byte Length field (every size up to 16383), so
    %% the plaintext that fills the datagram to 1200 bytes is known first.
    [Probe, _] = roadrunner_quic_packet:encode_long(initial, 1, DCID, SCID, Token, PN, <<
        0:(1000 * 8)
    >>),
    Fill = max(byte_size(Encoded), 1200 - byte_size(Probe) - 16),
    Plaintext = <<Encoded/binary, 0:((Fill - byte_size(Encoded)) * 8)>>,
    [Header, _] = roadrunner_quic_packet:encode_long(initial, 1, DCID, SCID, Token, PN, <<
        0:((Fill + 16) * 8)
    >>),
    Sealed = roadrunner_quic_aead:seal(Key, IV, PN, Header, Plaintext),
    Protected = roadrunner_quic_aead:protect_header(HP, Header, Sealed, byte_size(Header) - PNLen),
    <<Protected/binary, Sealed/binary>>.

-doc """
Seal raw plaintext (bypassing frame encoding) so a packet can carry a
deliberately malformed frame, mirroring the send path's header sizing.
""".
-spec seal_raw(
    roadrunner_quic_packet:long_type(),
    non_neg_integer(),
    roadrunner_quic_keys:keys(),
    binary(),
    binary(),
    binary()
) -> binary().
seal_raw(Level, PN, #quic_keys{key = Key, iv = IV, hp = HP}, Plaintext, DCID, SCID) ->
    PNLen = roadrunner_quic_packet:pn_length(PN),
    SealedSize = byte_size(Plaintext) + 16,
    [Header, _Payload] = roadrunner_quic_packet:encode_long(Level, 1, DCID, SCID, <<>>, PN, <<
        0:(SealedSize * 8)
    >>),
    Sealed = roadrunner_quic_aead:seal(Key, IV, PN, Header, Plaintext),
    Protected = roadrunner_quic_aead:protect_header(HP, Header, Sealed, byte_size(Header) - PNLen),
    <<Protected/binary, Sealed/binary>>.

-doc """
Like `seal_raw/6`, but sets the long-header reserved bits (mask 0x0c) — a
conformant packet leaves them 0, so the server MUST close with
PROTOCOL_VIOLATION once it authenticates (RFC 9000 §17.2).
""".
-spec seal_raw_reserved(
    roadrunner_quic_packet:long_type(),
    non_neg_integer(),
    roadrunner_quic_keys:keys(),
    binary(),
    binary(),
    binary()
) -> binary().
seal_raw_reserved(Level, PN, #quic_keys{key = Key, iv = IV, hp = HP}, Plaintext, DCID, SCID) ->
    PNLen = roadrunner_quic_packet:pn_length(PN),
    SealedSize = byte_size(Plaintext) + 16,
    [<<FirstByte, HeaderRest/binary>>, _Payload] = roadrunner_quic_packet:encode_long(
        Level, 1, DCID, SCID, <<>>, PN, <<0:(SealedSize * 8)>>
    ),
    Header = <<(FirstByte bor 16#0c), HeaderRest/binary>>,
    Sealed = roadrunner_quic_aead:seal(Key, IV, PN, Header, Plaintext),
    Protected = roadrunner_quic_aead:protect_header(HP, Header, Sealed, byte_size(Header) - PNLen),
    <<Protected/binary, Sealed/binary>>.

-doc """
A 1-RTT datagram with one byte of its packet number, all that one with fewer
than 128 packets unacknowledged has to send (RFC 9000 §17.1). `seal/6` always
sends the whole number.
""".
-spec seal_shortened(
    non_neg_integer(), roadrunner_quic_keys:keys(), [roadrunner_quic_frame:frame()], binary()
) -> binary().
seal_shortened(PN, #quic_keys{key = Key, iv = IV, hp = HP}, Frames, DCID) ->
    Header = <<2#01000000, DCID/binary, PN:8>>,
    Plaintext = iolist_to_binary([roadrunner_quic_frame:encode(F) || F <- Frames]),
    Sealed = roadrunner_quic_aead:seal(Key, IV, PN, Header, Plaintext),
    Protected = roadrunner_quic_aead:protect_header(HP, Header, Sealed, byte_size(Header) - 1),
    <<Protected/binary, Sealed/binary>>.

%% =============================================================================
%% Decode server datagrams
%% =============================================================================

-doc """
Contiguous CRYPTO bytes for a level across the server's datagrams. The
per-level keys map filters out the other levels' packets (they decode to
`{drop, no_keys}`, or `{held, _}` for 1-RTT); with no in-test loss a sorted
concat reassembles the flight.
""".
-spec crypto_bytes(
    [binary()],
    roadrunner_quic_recv:level(),
    #{roadrunner_quic_recv:level() => roadrunner_quic_recv:keys()},
    non_neg_integer()
) -> binary().
crypto_bytes(Datagrams, Level, Keys, DCIDLen) ->
    Slices = [{Offset, Data} || {crypto, Offset, Data} <- frames(Datagrams, Level, Keys, DCIDLen)],
    iolist_to_binary([Data || {_Offset, Data} <- lists:sort(Slices)]).

-doc "Every frame decoded at a level across the server's datagrams.".
-spec frames(
    [binary()],
    roadrunner_quic_recv:level(),
    #{roadrunner_quic_recv:level() => roadrunner_quic_recv:keys()},
    non_neg_integer()
) -> [roadrunner_quic_frame:frame()].
frames(Datagrams, Level, Keys, DCIDLen) ->
    lists:append([level_frames(Datagram, Level, Keys, DCIDLen) || Datagram <- Datagrams]).

level_frames(Datagram, Level, Keys, DCIDLen) ->
    Outcomes = roadrunner_quic_recv:datagram(Datagram, DCIDLen, Keys, #{}),
    lists:append([Fs || {ok, #quic_decoded{level = L, frames = Fs}} <- Outcomes, L =:= Level]).

%% =============================================================================
%% Handshake-message decoding
%% =============================================================================

-doc "The server's public key from a (framed) ServerHello's key_share extension.".
-spec server_hello_key_share(binary()) -> binary().
server_hello_key_share(ServerHello) ->
    [{?SERVER_HELLO, Body} | _] = deframe_all(ServerHello),
    maps:get(key_share, parse_server_hello(Body)).

extract_extension(Type, <<Type:16, Len:16, Data:Len/binary, _Rest/binary>>) ->
    Data;
extract_extension(Type, <<_OtherType:16, Len:16, _Data:Len/binary, Rest/binary>>) ->
    extract_extension(Type, Rest).

-doc "Decode all framed handshake messages into `{Type, Body}` pairs.".
-spec deframe_all(iodata()) -> [{byte(), binary()}].
deframe_all(Iolist) ->
    deframe_all_bin(iolist_to_binary(Iolist)).

deframe_all_bin(<<>>) ->
    [];
deframe_all_bin(Bin) ->
    {ok, {Type, Body}, Rest} = roadrunner_quic_tls_handshake:decode(Bin),
    [{Type, Body} | deframe_all_bin(Rest)].

%% =============================================================================
%% Server-flight parsing (the client mirror of the server-side build,
%% RFC 8446 §4.1.3/§4.3.1/§4.4). Each takes a deframed handshake-message body.
%% These parse trusted server output in tests, so they pattern-match strictly
%% and let it crash on a malformed buffer rather than returning `{error, _}`.
%% =============================================================================

-doc """
ServerHello body: the server random, echoed session id, selected cipher and
group, and the server's key share. A HelloRetryRequest (the same structure,
RFC 8446 §4.1.4) names the group only, so it parses without `key_share`.
""".
-spec parse_server_hello(binary()) ->
    #{
        random := binary(),
        session_id := binary(),
        cipher := non_neg_integer(),
        group := non_neg_integer(),
        key_share => binary()
    }.
parse_server_hello(Body) ->
    <<?LEGACY_VERSION:16, Random:32/binary, SidLen:8, SessionId:SidLen/binary, Cipher:16, 0:8,
        ExtsLen:16, Exts:ExtsLen/binary>> = Body,
    Fields = #{random => Random, session_id => SessionId, cipher => Cipher},
    case extract_extension(?EXT_KEY_SHARE, Exts) of
        <<Group:16, KeyLen:16, KeyShare:KeyLen/binary>> ->
            Fields#{group => Group, key_share => KeyShare};
        <<Group:16>> ->
            Fields#{group => Group}
    end.

-doc """
EncryptedExtensions body: the selected ALPN protocol and the server's raw
QUIC transport-parameters bytes, each present when the server sent it. The
parameters are kept as raw bytes rather than decoded: the production decoder
is the server's (it rejects the server-only parameters a server legitimately
sends, e.g. original_destination_connection_id), and the test client does
not need to interpret them (it sends within the generous default windows).
""".
-spec parse_encrypted_extensions(binary()) -> #{alpn => binary(), transport_params => binary()}.
parse_encrypted_extensions(<<ExtsLen:16, Exts:ExtsLen/binary>>) ->
    ExtMap = extension_map(Exts),
    add_transport_params(ExtMap, add_alpn(ExtMap, #{})).

add_alpn(#{?EXT_ALPN := <<_ListLen:16, NameLen:8, Proto:NameLen/binary>>}, Acc) ->
    Acc#{alpn => Proto};
add_alpn(#{}, Acc) ->
    Acc.

add_transport_params(#{?EXT_QUIC_TRANSPORT_PARAMS := Data}, Acc) ->
    Acc#{transport_params => Data};
add_transport_params(#{}, Acc) ->
    Acc.

-doc "Certificate body: the DER certificate chain, leaf first (RFC 8446 §4.4.2).".
-spec parse_certificate(binary()) -> [binary()].
parse_certificate(<<CtxLen:8, _Ctx:CtxLen/binary, ListLen:24, List:ListLen/binary>>) ->
    cert_entries(List).

cert_entries(<<>>) ->
    [];
cert_entries(<<CertLen:24, Cert:CertLen/binary, ExtLen:16, _Exts:ExtLen/binary, Rest/binary>>) ->
    [Cert | cert_entries(Rest)].

-doc "CertificateVerify body: the signature scheme and signature bytes (RFC 8446 §4.4.3).".
-spec parse_certificate_verify(binary()) -> {non_neg_integer(), binary()}.
parse_certificate_verify(<<Scheme:16, SigLen:16, Signature:SigLen/binary>>) ->
    {Scheme, Signature}.

-doc "Finished body: the verify_data MAC itself (RFC 8446 §4.4.4).".
-spec parse_finished(binary()) -> binary().
parse_finished(VerifyData) ->
    VerifyData.

%% A lenient type => data map of an extension vector, for the optional
%% EncryptedExtensions extensions.
extension_map(<<>>) ->
    #{};
extension_map(<<Type:16, Len:16, Data:Len/binary, Rest/binary>>) ->
    (extension_map(Rest))#{Type => Data}.

%% =============================================================================
%% Server CertificateVerify verification (RFC 8446 §4.4.3) - the client side
%% of the server's signing. Reconstructs the signed content (64 spaces, the
%% context string, a 0 separator, then the transcript hash through the
%% Certificate message) and verifies `Signature` under `Scheme` with the
%% server's public key.
%% =============================================================================

-doc "Verify a server CertificateVerify signature over `TranscriptHash` with the server's `PublicKey`.".
-spec verify_server_certificate_verify(
    non_neg_integer(), binary(), public_key:public_key(), binary()
) -> boolean().
verify_server_certificate_verify(Scheme, Signature, PublicKey, TranscriptHash) ->
    Content = iolist_to_binary([
        binary:copy(<<16#20>>, 64), ?CERT_VERIFY_CONTEXT, 0, TranscriptHash
    ]),
    {SigAlg, HashAlg, Options} = verify_params(Scheme),
    crypto:verify(SigAlg, HashAlg, Content, Signature, crypto_pubkey(Scheme, PublicKey), Options).

-spec verify_params(non_neg_integer()) -> {atom(), atom(), [{atom(), atom() | integer()}]}.
verify_params(Pss) when Pss =:= ?SIG_RSA_PSS_RSAE_SHA256; Pss =:= 16#0809 ->
    {rsa, sha256, [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, -1}]};
verify_params(?SIG_ECDSA_SECP256R1_SHA256) ->
    {ecdsa, sha256, []};
verify_params(16#0503) ->
    {ecdsa, sha384, []};
verify_params(16#0603) ->
    {ecdsa, sha512, []};
verify_params(Eddsa) when Eddsa =:= ?SIG_ED25519; Eddsa =:= 16#0808 ->
    {eddsa, none, []}.

%% Convert the public_key public-key term into the key form crypto:verify
%% expects for the scheme (mirror of the server-side crypto_key/2).
-spec crypto_pubkey(non_neg_integer(), public_key:public_key()) -> [integer() | binary() | atom()].
crypto_pubkey(Pss, #'RSAPublicKey'{publicExponent = E, modulus = N}) when
    Pss =:= ?SIG_RSA_PSS_RSAE_SHA256; Pss =:= 16#0809
->
    [E, N];
crypto_pubkey(?SIG_ECDSA_SECP256R1_SHA256, {#'ECPoint'{point = Point}, _Params}) ->
    [Point, secp256r1];
crypto_pubkey(16#0503, {#'ECPoint'{point = Point}, _Params}) ->
    [Point, secp384r1];
crypto_pubkey(16#0603, {#'ECPoint'{point = Point}, _Params}) ->
    [Point, secp521r1];
crypto_pubkey(16#0808, {#'ECPoint'{point = Point}, _Params}) ->
    [Point, ed448];
crypto_pubkey(?SIG_ED25519, {#'ECPoint'{point = Point}, _Params}) ->
    [Point, ed25519].
