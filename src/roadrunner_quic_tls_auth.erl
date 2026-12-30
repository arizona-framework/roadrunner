-module(roadrunner_quic_tls_auth).
-moduledoc false.

%% TLS 1.3 server authentication flight (RFC 8446 §4.4) for a server-only
%% QUIC v1 endpoint: build the Certificate (§4.4.2), CertificateVerify
%% (§4.4.3), and Finished (§4.4.4) messages, and verify the client's
%% Finished. A signature scheme names its own hash (RFC 8446 §4.2.3), so the
%% CertificateVerify hashing does not change with the cipher suite; the
%% transcript hash it signs and the Finished MAC do, and the Finished
%% functions take the suite's hash.
%%
%% `roadrunner_quic_tls_handshake` frames the messages, and
%% `roadrunner_quic_tls_crypto` (finished_key/2 + verify_data/3) backs the
%% Finished MAC. The certificate chain comes from `roadrunner_quic_cert:load/1`.
%% Builders return the framed handshake message as an iolist.
%%
%% The certificate's private key signs here. `signer/1` takes it once, as the
%% listener starts, picks the scheme that goes with it and holds it as a
%% secret; a kind of key that it has no scheme for is refused then, by its
%% name.

-include_lib("public_key/include/public_key.hrl").

-export([
    signer/1,
    is_key_in/2,
    signs_for/2,
    scheme_code/1,
    build_certificate/1,
    build_certificate_verify/2,
    build_finished/3,
    verify_client_finished/4
]).

%% Handshake message types (RFC 8446 §4).
-define(CERTIFICATE, 11).
-define(CERTIFICATE_VERIFY, 15).
-define(FINISHED, 20).

%% The server CertificateVerify signature context (RFC 8446 §4.4.3).
-define(CERT_VERIFY_CONTEXT, ~"TLS 1.3, server CertificateVerify").

-export_type([signer/0]).

%% The signature schemes a certificate's key can have in TLS 1.3 (RFC 8446
%% §4.2.3), by the names `ssl` gives them.
-type scheme() ::
    rsa_pss_rsae_sha256
    | rsa_pss_pss_sha256
    | rsa_pss_pss_sha384
    | rsa_pss_pss_sha512
    | ecdsa_secp256r1_sha256
    | ecdsa_secp384r1_sha384
    | ecdsa_secp521r1_sha512
    | eddsa_ed25519
    | eddsa_ed448.

%% A private key, as `crypto` takes it, and the scheme it signs with.
-opaque signer() :: {scheme(), roadrunner_secret:t([binary() | atom()])}.

%% =============================================================================
%% signer/1 + scheme_code/1
%% =============================================================================

-doc """
What signs with a decoded private key. TLS 1.3 ties the scheme to the kind
of key (RFC 8446 §4.2.3), so there is one for each. `{error, Kind}` names a
kind that there is none for here, such as `secp256k1`. `cannot_sign` is a key
of the right kind that signs nothing, as it is too short for the hash of its
scheme or OpenSSL was built without it.
""".
-spec signer(term()) -> {ok, signer()} | {error, cannot_sign | atom() | {curve, tuple()}}.
signer(Key) ->
    maybe
        {ok, Signer} ?= signer_for(Key),
        %% Better to know at the start than with each connection.
        ok ?= try_out(Signer),
        {ok, Signer}
    end.

-spec try_out(signer()) -> ok | {error, cannot_sign}.
try_out(Signer) ->
    try sign(Signer, <<>>) of
        _Signature -> ok
    catch
        error:{signing_failed, _Scheme} -> {error, cannot_sign}
    end.

-spec signer_for(term()) -> {ok, signer()} | {error, atom() | {curve, tuple()}}.
signer_for(#'RSAPrivateKey'{} = Key) ->
    {ok, rsa_signer(rsa_pss_rsae_sha256, Key)};
signer_for({#'RSAPrivateKey'{} = Key, #'RSASSA-PSS-params'{hashAlgorithm = Algorithm}}) ->
    %% A key for RSA-PSS alone may be tied to one hash. One that is not is
    %% read as if it were to SHA-1, the default of its parameters (RFC 4055
    %% §3.1), which TLS 1.3 does not have.
    case Algorithm#'HashAlgorithm'.algorithm of
        ?'id-sha1' -> {ok, rsa_signer(rsa_pss_pss_sha256, Key)};
        ?'id-sha256' -> {ok, rsa_signer(rsa_pss_pss_sha256, Key)};
        ?'id-sha384' -> {ok, rsa_signer(rsa_pss_pss_sha384, Key)};
        ?'id-sha512' -> {ok, rsa_signer(rsa_pss_pss_sha512, Key)};
        _ -> {error, rsa_pss_with_another_hash}
    end;
signer_for(#'ECPrivateKey'{privateKey = Private, parameters = {namedCurve, Curve}}) ->
    case Curve of
        ?'secp256r1' -> {ok, ec_signer(ecdsa_secp256r1_sha256, Private, secp256r1)};
        ?'secp384r1' -> {ok, ec_signer(ecdsa_secp384r1_sha384, Private, secp384r1)};
        ?'secp521r1' -> {ok, ec_signer(ecdsa_secp521r1_sha512, Private, secp521r1)};
        ?'id-Ed25519' -> {ok, ec_signer(eddsa_ed25519, Private, ed25519)};
        ?'id-Ed448' -> {ok, ec_signer(eddsa_ed448, Private, ed448)};
        _ -> {error, curve_name(Curve)}
    end;
signer_for(#'ECPrivateKey'{}) ->
    %% With the numbers of its curve in place of the name.
    {error, curve_without_name};
signer_for(Key) when is_atom(element(1, Key)) ->
    {error, element(1, Key)}.

%% The name of a curve, or its number where OTP has no name for it.
-spec curve_name(tuple()) -> atom() | {curve, tuple()}.
curve_name(Curve) ->
    try
        pubkey_cert_records:namedCurves(Curve)
    catch
        error:function_clause -> {curve, Curve}
    end.

-doc "Whether the private part of the key that signs is somewhere in `Bytes`.".
-spec is_key_in(binary(), signer()) -> boolean().
is_key_in(Bytes, {_Scheme, Key}) ->
    Private =
        case roadrunner_secret:reveal(Key) of
            [Number, _Curve] -> Number;
            [_E, _N, D | _Primes] -> D
        end,
    binary:match(Bytes, Private) =/= nomatch.

%% With its primes a key signs in about a third of the time (RFC 8017 §5.1.2).
%% OpenSSL checks what it makes with them, and signs without them where they do not
%% fit the key. A key that comes with 0 in their place signs only without them.
-spec rsa_signer(scheme(), #'RSAPrivateKey'{}) -> signer().
rsa_signer(Scheme, #'RSAPrivateKey'{
    publicExponent = E,
    modulus = N,
    privateExponent = D,
    prime1 = P1,
    prime2 = P2,
    exponent1 = E1,
    exponent2 = E2,
    coefficient = C
}) ->
    Signer = rsa_signer_of(Scheme, [E, N, D, P1, P2, E1, E2, C]),
    case try_out(Signer) of
        ok -> Signer;
        {error, cannot_sign} -> rsa_signer_of(Scheme, [E, N, D])
    end.

%% Every connection holds the signer: as binaries the numbers are shared by all of
%% them, not copied to each.
-spec rsa_signer_of(scheme(), [non_neg_integer()]) -> signer().
rsa_signer_of(Scheme, Numbers) ->
    {Scheme, roadrunner_secret:new([binary:encode_unsigned(Number) || Number <- Numbers])}.

-spec ec_signer(scheme(), binary(), atom()) -> signer().
ec_signer(Scheme, Private, Curve) ->
    {Scheme, roadrunner_secret:new([Private, Curve])}.

-doc "The code of the scheme it signs with, as clients list it in signature_algorithms.".
-spec scheme_code(signer()) -> 0..16#FFFF.
scheme_code({Scheme, _Key}) ->
    {Code, _Algorithm, _Hash, _Options} = scheme(Scheme),
    Code.

-doc """
Whether what the key signs is good for the public key of a certificate, given as it stands
there: the point of a curve, or an RSAPublicKey.
""".
-spec signs_for(binary(), signer()) -> boolean().
signs_for(PublicKey, {Scheme, Key} = Signer) ->
    Content = ~"roadrunner",
    Signature = sign(Signer, Content),
    {_Code, Algorithm, Hash, Options} = scheme(Scheme),
    Public =
        case roadrunner_secret:reveal(Key) of
            [_Private, Curve] -> fun() -> [PublicKey, Curve] end;
            [_E, _N, _D | _Primes] -> fun() -> rsa_public(PublicKey) end
        end,
    try
        crypto:verify(Algorithm, Hash, Content, Signature, Public(), Options)
    catch
        %% The certificate has another kind of key.
        _:_ -> false
    end.

-spec rsa_public(binary()) -> [integer()].
rsa_public(Der) ->
    #'RSAPublicKey'{publicExponent = E, modulus = N} = public_key:der_decode('RSAPublicKey', Der),
    [E, N].

%% =============================================================================
%% build_certificate/1
%% =============================================================================

-doc """
Build a Certificate message (RFC 8446 §4.4.2) from the server's DER
certificate chain (leaf first), framed as an iolist. The
certificate_request_context is empty (a server responding to a
ClientHello), and each entry carries an empty extensions vector.
""".
-spec build_certificate([binary()]) -> iolist().
build_certificate(Certs) ->
    CertList = cert_list(Certs),
    Body = [<<0:8, (iolist_size(CertList)):24>>, CertList],
    roadrunner_quic_tls_handshake:encode(?CERTIFICATE, Body).

%% =============================================================================
%% build_certificate_verify/2
%% =============================================================================

-doc """
Build a CertificateVerify message (RFC 8446 §4.4.3), framed as an iolist.
Signs the server CertificateVerify content (64 spaces, the context
string, a 0 separator, then `TranscriptHash` through the Certificate
message) with `Signer`. RSA-PSS and ECDSA signatures are randomized, so the
output is not reproducible byte-for-byte.
""".
-spec build_certificate_verify(signer(), binary()) -> iolist().
build_certificate_verify(Signer, TranscriptHash) ->
    Content = [binary:copy(<<16#20>>, 64), ?CERT_VERIFY_CONTEXT, 0, TranscriptHash],
    Signature = sign(Signer, iolist_to_binary(Content)),
    Body = [<<(scheme_code(Signer)):16, (byte_size(Signature)):16>>, Signature],
    roadrunner_quic_tls_handshake:encode(?CERTIFICATE_VERIFY, Body).

%% =============================================================================
%% build_finished/3 + verify_client_finished/4
%% =============================================================================

-doc """
Build a Finished message (RFC 8446 §4.4.4), framed as an iolist. The
verify_data is `HMAC(finished_key(TrafficSecret), TranscriptHash)` under
the cipher suite's `Hash`; the server passes its handshake traffic secret
and the transcript hash through CertificateVerify.
""".
-spec build_finished(roadrunner_quic_hkdf:hash(), binary(), binary()) -> iolist().
build_finished(Hash, TrafficSecret, TranscriptHash) ->
    roadrunner_quic_tls_handshake:encode(
        ?FINISHED, finished_verify_data(Hash, TrafficSecret, TranscriptHash)
    ).

-doc """
Verify a client's Finished verify_data (RFC 8446 §4.4.4) in constant
time. Recomputes `HMAC(finished_key(TrafficSecret), TranscriptHash)`
under the cipher suite's `Hash` (the client's handshake traffic secret,
over the transcript through the server Finished) and compares it to
`Received`. A `Received` of the wrong length (not the hash length) does
not match.
""".
-spec verify_client_finished(roadrunner_quic_hkdf:hash(), binary(), binary(), binary()) ->
    boolean().
verify_client_finished(Hash, Received, TrafficSecret, TranscriptHash) ->
    Expected = finished_verify_data(Hash, TrafficSecret, TranscriptHash),
    byte_size(Received) =:= byte_size(Expected) andalso crypto:hash_equals(Received, Expected).

%% =============================================================================
%% Internal
%% =============================================================================

%% The CertificateEntry list (RFC 8446 §4.4.2): each cert is a 24-bit
%% length-prefixed DER blob followed by an empty extensions vector. Body
%% recursion, consing on the way out.
-spec cert_list([binary()]) -> iolist().
cert_list([]) ->
    [];
cert_list([Cert | Rest]) ->
    [<<(byte_size(Cert)):24>>, Cert, <<0:16>> | cert_list(Rest)].

%% The Finished verify_data via the C2 key schedule.
-spec finished_verify_data(roadrunner_quic_hkdf:hash(), binary(), binary()) -> binary().
finished_verify_data(Hash, TrafficSecret, TranscriptHash) ->
    FinishedKey = roadrunner_quic_tls_crypto:finished_key(Hash, TrafficSecret),
    roadrunner_quic_tls_crypto:verify_data(Hash, FinishedKey, TranscriptHash).

%% `crypto` names its arguments in what it raises, the key among them, so its
%% errors end here.
-spec sign(signer(), binary()) -> binary().
sign({Scheme, Key}, Content) ->
    {_Code, Algorithm, Hash, Options} = scheme(Scheme),
    try
        crypto:sign(Algorithm, Hash, Content, roadrunner_secret:reveal(Key), Options)
    catch
        _:_ -> error({signing_failed, Scheme})
    end.

%% A scheme's code in TLS (RFC 8446 §4.2.3), and how `crypto` signs with it.
-spec scheme(scheme()) ->
    {Code :: 0..16#FFFF, rsa | ecdsa | eddsa, sha256 | sha384 | sha512 | none, [
        {atom(), atom() | integer()}
    ]}.
scheme(rsa_pss_rsae_sha256) -> {16#0804, rsa, sha256, pss()};
scheme(rsa_pss_pss_sha256) -> {16#0809, rsa, sha256, pss()};
scheme(rsa_pss_pss_sha384) -> {16#080A, rsa, sha384, pss()};
scheme(rsa_pss_pss_sha512) -> {16#080B, rsa, sha512, pss()};
scheme(ecdsa_secp256r1_sha256) -> {16#0403, ecdsa, sha256, []};
scheme(ecdsa_secp384r1_sha384) -> {16#0503, ecdsa, sha384, []};
scheme(ecdsa_secp521r1_sha512) -> {16#0603, ecdsa, sha512, []};
scheme(eddsa_ed25519) -> {16#0807, eddsa, none, []};
scheme(eddsa_ed448) -> {16#0808, eddsa, none, []}.

%% The salt is as long as the hash (RFC 8446 §4.2.3).
-spec pss() -> [{atom(), atom() | integer()}].
pss() ->
    [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, -1}].
