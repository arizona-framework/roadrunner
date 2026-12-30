-module(roadrunner_quic_tls_auth_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(M, roadrunner_quic_tls_auth).
-define(FRAME, roadrunner_quic_tls_handshake).

%% =============================================================================
%% Certificate (RFC 8446 §4.4.2).
%% =============================================================================

build_certificate_structure_test() ->
    Leaf = <<"leaf-cert-der">>,
    Chain = <<"chain-cert-der">>,
    {ok, {11, Body}, <<>>} = ?FRAME:decode(iolist_to_binary(?M:build_certificate([Leaf, Chain]))),
    CertList =
        <<(byte_size(Leaf)):24, Leaf/binary, 0:16, (byte_size(Chain)):24, Chain/binary, 0:16>>,
    %% Empty certificate_request_context, then the CertificateEntry list.
    ?assertEqual(<<0:8, (byte_size(CertList)):24, CertList/binary>>, Body).

build_certificate_single_cert_test() ->
    {ok, {11, Body}, <<>>} = ?FRAME:decode(iolist_to_binary(?M:build_certificate([<<"only">>]))),
    ?assertEqual(<<0:8, 9:24, 4:24, "only", 0:16>>, Body).

%% =============================================================================
%% CertificateVerify (RFC 8446 §4.4.3) — sign, then verify the signature.
%% RSA-PSS and ECDSA are randomized, so the test is a verify roundtrip.
%% =============================================================================

%% Each kind of key signs with its scheme, under the code `ssl` has for it.
certificate_verify_test_() ->
    [
        {atom_to_list(Scheme), ?_test(certificate_verify_roundtrip(Scheme, Key))}
     || {Scheme, Key} <- signing_keys()
    ].

signing_keys() ->
    Rsa = public_key:generate_key({rsa, 2048, 65537}),
    Pss = fun(Hash) ->
        {Rsa, #'RSASSA-PSS-params'{hashAlgorithm = #'HashAlgorithm'{algorithm = Hash}}}
    end,
    [
        {rsa_pss_rsae_sha256, Rsa},
        {rsa_pss_pss_sha256, Pss(?'id-sha256')},
        %% What a key for RSA-PSS without parameters is read as.
        {rsa_pss_pss_sha256, Pss(?'id-sha1')},
        {rsa_pss_pss_sha384, Pss(?'id-sha384')},
        {rsa_pss_pss_sha512, Pss(?'id-sha512')}
        | [
            {Scheme, public_key:generate_key({namedCurve, Curve})}
         || {Scheme, Curve} <- [
                {ecdsa_secp256r1_sha256, secp256r1},
                {ecdsa_secp384r1_sha384, secp384r1},
                {ecdsa_secp521r1_sha512, secp521r1},
                {eddsa_ed25519, ed25519},
                {eddsa_ed448, ed448}
            ]
        ]
    ].

%% An RSA key signs with its primes, in a third of the time (RFC 8017 §5.1.2), and
%% without them when it has none.
rsa_signs_with_its_primes_test() ->
    Key = public_key:generate_key({rsa, 2048, 65537}),
    #'RSAPrivateKey'{
        publicExponent = E,
        modulus = N,
        privateExponent = D,
        prime1 = P1,
        prime2 = P2,
        exponent1 = E1,
        exponent2 = E2,
        coefficient = C
    } = Key,
    ?assertEqual([E, N, D, P1, P2, E1, E2, C], signs_with(Key)),
    ?assertEqual([E, N, D], signs_with(without_primes(Key))).

%% However its primes are, the signature is right.
rsa_with_odd_primes_test_() ->
    Key = public_key:generate_key({rsa, 2048, 65537}),
    #'RSAPrivateKey'{prime1 = P1, prime2 = P2, coefficient = C} = Key,
    [
        {What, ?_test(certificate_verify_roundtrip(rsa_pss_rsae_sha256, Odd))}
     || {What, Odd} <- [
            {"none", without_primes(Key)},
            {"swapped", Key#'RSAPrivateKey'{prime1 = P2, prime2 = P1}},
            {"a wrong coefficient", Key#'RSAPrivateKey'{coefficient = C bxor 2}},
            {"even", Key#'RSAPrivateKey'{prime1 = P1 + 1, prime2 = P2 + 1}},
            {"three, of which the key names two", of_three_primes(Key)}
        ]
    ].

%% A key of three primes (RFC 8017 §3.2): the third stands apart from the two that
%% every key has, so those two do not make up its modulus.
of_three_primes(#'RSAPrivateKey'{publicExponent = E, prime1 = P1, prime2 = P2} = Key) ->
    #'RSAPrivateKey'{prime1 = P3} = public_key:generate_key({rsa, 2048, E}),
    D = inverse(E, (P1 - 1) * (P2 - 1) * (P3 - 1)),
    Key#'RSAPrivateKey'{
        version = 'multi',
        modulus = P1 * P2 * P3,
        privateExponent = D,
        exponent1 = D rem (P1 - 1),
        exponent2 = D rem (P2 - 1),
        otherPrimeInfos = [
            #'OtherPrimeInfo'{
                prime = P3, exponent = D rem (P3 - 1), coefficient = inverse(P1 * P2, P3)
            }
        ]
    }.

%% The number that gives 1 when multiplied with `A`, modulo `M`.
inverse(A, M) ->
    {1, X, _Y} = gcd(A rem M, M),
    (X rem M + M) rem M.

gcd(0, B) ->
    {B, 0, 1};
gcd(A, B) ->
    {G, X, Y} = gcd(B rem A, A),
    {G, Y - (B div A) * X, X}.

%% What some tools write for a key whose primes are not known.
without_primes(Key) ->
    Key#'RSAPrivateKey'{prime1 = 0, prime2 = 0, exponent1 = 0, exponent2 = 0, coefficient = 0}.

signs_with(Key) ->
    {ok, {_Scheme, Secret}} = ?M:signer(Key),
    [binary:decode_unsigned(Number) || Number <- roadrunner_secret:reveal(Secret)].

%% A kind of key that TLS 1.3 has no scheme for is named, and nothing of it.
signer_refuses_other_keys_test_() ->
    On = fun(Curve) -> public_key:generate_key({namedCurve, Curve}) end,
    [
        ?_assertEqual({error, Kind}, ?M:signer(Key))
     || {Kind, Key} <- [
            {secp256k1, On(secp256k1)},
            {x25519, On(x25519)},
            {x448, On(x448)},
            {brainpoolP256r1, On(brainpoolP256r1)},
            %% One that OTP has no name for.
            {{curve, {1, 2, 3}}, #'ECPrivateKey'{
                privateKey = ~"k", parameters = {namedCurve, {1, 2, 3}}
            }},
            {curve_without_name, #'ECPrivateKey'{
                privateKey = ~"k", parameters = {ecParameters, its_numbers}
            }},
            {rsa_pss_with_another_hash,
                {public_key:generate_key({rsa, 2048, 65537}), #'RSASSA-PSS-params'{
                    hashAlgorithm = #'HashAlgorithm'{algorithm = ?'id-sha224'}
                }}},
            {'DSAPrivateKey', #'DSAPrivateKey'{}}
        ]
    ].

%% A signer shows its scheme and not its key.
signer_hides_the_key_test() ->
    {ok, Signer} = ?M:signer(public_key:generate_key({namedCurve, secp256r1})),
    Printed = iolist_to_binary(io_lib:format("~p", [Signer])),
    ?assertMatch({match, _}, re:run(Printed, "^{ecdsa_secp256r1_sha256,#Fun<")).

%% A key that signs nothing is refused at the start: one that is no number on
%% its curve, and ones too short for what they have to sign.
signer_tries_the_key_out_test_() ->
    Short = public_key:generate_key({rsa, 512, 65537}),
    Pss = #'RSASSA-PSS-params'{hashAlgorithm = #'HashAlgorithm'{algorithm = ?'id-sha512'}},
    [
        ?_assertEqual({error, cannot_sign}, ?M:signer(Key))
     || Key <- [
            #'ECPrivateKey'{
                version = 1,
                privateKey = binary:copy(<<255>>, 64),
                parameters = {namedCurve, ?'secp256r1'}
            },
            Short,
            {public_key:generate_key({rsa, 1024, 65537}), Pss}
        ]
    ].

%% `crypto` names its arguments in what it raises.
failed_signature_hides_the_key_test() ->
    Private = binary:copy(<<255>>, 64),
    Signer = {ecdsa_secp256r1_sha256, roadrunner_secret:new([Private, secp256r1])},
    {Reason, Stack} =
        try ?M:build_certificate_verify(Signer, <<0:256>>) of
            _ -> {signed, []}
        catch
            error:R:S -> {R, S}
        end,
    ?assertEqual({signing_failed, ecdsa_secp256r1_sha256}, Reason),
    ?assertEqual(nomatch, binary:match(term_to_binary(Stack), Private)).

%% =============================================================================
%% Finished (RFC 8446 §4.4.4) — deterministic, RFC 8448 §3 vectors.
%% =============================================================================

build_finished_rfc8448_test() ->
    %% RFC 8448 §3: the server handshake traffic secret and the transcript
    %% hash through CertificateVerify yield the server Finished verify_data
    %% (the same vectors the C2 key-schedule tests pin).
    ServerHsSecret = hex("b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38"),
    TranscriptHash = hex("91208a9082bb48b14e2f607d839c0d3a55c4f8e1fbb88e3c1ba0e2a32be88a59"),
    VerifyData = hex("5d84b2762deff4fcd2a765d6567d94a9f32e4553166893ad86769457e40564ca"),
    Built = iolist_to_binary(?M:build_finished(sha256, ServerHsSecret, TranscriptHash)),
    ?assertEqual(<<20, 0, 0, 32, VerifyData/binary>>, Built).

%% Over SHA-384 (TLS_AES_256_GCM_SHA384) the verify_data is 48 bytes; one of
%% another length (here SHA-256's 32) does not match, and does not crash.
verify_client_finished_sha384_test() ->
    Secret = binary:copy(<<5>>, 48),
    Hash = crypto:hash(sha384, ~"transcript"),
    Expected = roadrunner_quic_tls_crypto:verify_data(
        sha384, roadrunner_quic_tls_crypto:finished_key(sha384, Secret), Hash
    ),
    ?assertEqual(48, byte_size(Expected)),
    ?assertEqual(
        iolist_to_binary(roadrunner_quic_tls_handshake:encode(20, Expected)),
        iolist_to_binary(?M:build_finished(sha384, Secret, Hash))
    ),
    ?assert(?M:verify_client_finished(sha384, Expected, Secret, Hash)),
    <<Short:32/binary, _/binary>> = Expected,
    ?assertNot(?M:verify_client_finished(sha384, Short, Secret, Hash)),
    ?assertNot(?M:verify_client_finished(sha384, <<>>, Secret, Hash)).

verify_client_finished_test() ->
    Secret = hex("b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21"),
    Hash = hex("96088718a85d2c0d2b21a16a7f637eba132bd1a01feac57b8f8ec571ef41c47c"),
    Expected = roadrunner_quic_tls_crypto:verify_data(
        sha256, roadrunner_quic_tls_crypto:finished_key(sha256, Secret), Hash
    ),
    ?assert(?M:verify_client_finished(sha256, Expected, Secret, Hash)),
    %% A single flipped byte fails the constant-time compare.
    <<First, Rest/binary>> = Expected,
    ?assertNot(?M:verify_client_finished(sha256, <<(First bxor 1), Rest/binary>>, Secret, Hash)).

%% =============================================================================
%% Helpers
%% =============================================================================

%% Sign a CertificateVerify, peel the framing, and verify the signature
%% over the reconstructed signed content with the matching public key.
certificate_verify_roundtrip(Scheme, Key) ->
    {ok, Signer} = ?M:signer(Key),
    Hash = crypto:strong_rand_bytes(32),
    {ok, {15, Body}, <<>>} = ?FRAME:decode(
        iolist_to_binary(?M:build_certificate_verify(Signer, Hash))
    ),
    <<Code:16, SigLen:16, Signature:SigLen/binary>> = Body,
    ?assertEqual(ssl_cipher:signature_scheme(Scheme), Code),
    ?assertEqual(Code, ?M:scheme_code(Signer)),
    Content =
        <<
            (binary:copy(<<16#20>>, 64))/binary, "TLS 1.3, server CertificateVerify", 0, Hash/binary
        >>,
    {Algorithm, Digest, Options} = verify_with(Scheme),
    ?assert(crypto:verify(Algorithm, Digest, Content, Signature, public(Key), Options)).

verify_with(eddsa_ed25519) ->
    {eddsa, none, []};
verify_with(eddsa_ed448) ->
    {eddsa, none, []};
verify_with(Scheme) ->
    [Algorithm | Rest] = string:lexemes(atom_to_list(Scheme), "_"),
    Digest = list_to_existing_atom(lists:last(Rest)),
    case Algorithm of
        "ecdsa" -> {ecdsa, Digest, []};
        "rsa" -> {rsa, Digest, [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, -1}]}
    end.

public({#'RSAPrivateKey'{} = Key, _Params}) ->
    public(Key);
public(#'RSAPrivateKey'{publicExponent = E, modulus = N}) ->
    [E, N];
public(#'ECPrivateKey'{publicKey = Point, parameters = {namedCurve, Curve}}) ->
    [Point, curve(Curve)].

curve(?'id-Ed25519') -> ed25519;
curve(?'id-Ed448') -> ed448;
curve(Oid) -> pubkey_cert_records:namedCurves(Oid).

hex(Hex) ->
    Bytes = <<<<B>> || <<B>> <= iolist_to_binary(Hex), B =/= $\s, B =/= $\n>>,
    binary:decode_hex(string:uppercase(Bytes)).

is_key_in_test_() ->
    [
        ?_test(begin
            {ok, Signer} = roadrunner_quic_tls_auth:signer(Key),
            ?assert(roadrunner_quic_tls_auth:is_key_in(<<"a", Private/binary, "b">>, Signer)),
            ?assertNot(roadrunner_quic_tls_auth:is_key_in(<<"a", 0, Private:20/binary>>, Signer))
        end)
     || {Key, Private} <- [
            begin
                EcKey = public_key:generate_key({namedCurve, secp256r1}),
                {EcKey, EcKey#'ECPrivateKey'.privateKey}
            end,
            begin
                RsaKey = public_key:generate_key({rsa, 2048, 65537}),
                {RsaKey, binary:encode_unsigned(RsaKey#'RSAPrivateKey'.privateExponent)}
            end
        ]
    ].

%% What a key signs is good for its own public key and for no other, of its kind or another.
signs_for_its_own_certificate_test_() ->
    Bits = fun(Key) ->
        case public(Key) of
            [E, N] when is_integer(E) ->
                public_key:der_encode('RSAPublicKey', #'RSAPublicKey'{
                    publicExponent = E, modulus = N
                });
            [Point, _Curve] ->
                Point
        end
    end,
    Keys = [Key || {_Scheme, Key} <- signing_keys()],
    Others = [Bits(Key) || {_Scheme, Key} <- signing_keys()] ++ [~"", ~"no key"],
    [
        ?_test(begin
            {ok, Signer} = ?M:signer(Key),
            ?assert(?M:signs_for(Bits(Key), Signer)),
            ?assertEqual([], [Other || Other <- Others, ?M:signs_for(Other, Signer)])
        end)
     || Key <- Keys
    ].
