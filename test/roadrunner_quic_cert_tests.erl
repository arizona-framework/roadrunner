-module(roadrunner_quic_cert_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

%% The certificate and key of an HTTP/3 listener, read in every form `ssl`
%% takes them for TCP, and the errors for what cannot be read, which never
%% hold what is in a file or an option.

-define(PASSWORD, "open sesame 7319").

%% =============================================================================
%% What it reads
%% =============================================================================

%% Every kind of key from every form of file, with the certificate beside it.
reads_every_key_from_every_file_test_() ->
    in_dir(fun(Dir) ->
        [
            {
                atom_to_list(Kind) ++ ", " ++ Form,
                ?_assertEqual({Cert, [], bare(Key)}, load(Opts))
            }
         || {Kind, Key} <- keys(),
            Cert <- [cert(Key)],
            {Form, Opts} <- forms(Dir, Kind, Cert, Key)
        ]
    end).

forms(Dir, Kind, Cert, Key) ->
    CertFile = pem(Dir, [Kind, "_cert"], [{'Certificate', Cert, not_encrypted}]),
    With = fun(Name, Entries) -> pem(Dir, [Kind, "_", Name], Entries) end,
    CertOpt = {certfile, CertFile},
    Encrypted = {keyfile, With("encrypted", [locked(Key)])},
    [
        {"DER", [{cert, Cert}, {key, {'PrivateKeyInfo', der(Key)}}]},
        {"a list of DER", [{cert, [Cert]}, {key, {'PrivateKeyInfo', der(Key)}}]},
        {"a file", [CertOpt, {keyfile, With("plain", [entry('PrivateKeyInfo', Key)])}]},
        {"a file named by a binary", [
            {certfile, list_to_binary(CertFile)},
            {keyfile, list_to_binary(With("named", [entry('PrivateKeyInfo', Key)]))}
        ]},
        {"encrypted, password a string", [CertOpt, Encrypted, {password, ?PASSWORD}]},
        {"encrypted, password a binary", [CertOpt, Encrypted, {password, <<?PASSWORD>>}]},
        {"encrypted, password an iolist", [
            CertOpt, Encrypted, {password, ["open", ~" sesame", [" 7319"]]}
        ]},
        {"encrypted, password from a fun", [
            CertOpt, Encrypted, {password, fun() -> ?PASSWORD end}
        ]},
        {"a password for a key that needs none", [
            CertOpt,
            {keyfile, With("needless", [entry('PrivateKeyInfo', Key)])},
            {password, ?PASSWORD}
        ]},
        {"certificate and key in one file", [
            {certfile,
                With("both", [
                    {'Certificate', Cert, not_encrypted}, locked(Key)
                ])},
            {password, ?PASSWORD}
        ]},
        {"certificate before the key in keyfile", [
            CertOpt,
            {keyfile,
                With("after_cert", [
                    {'Certificate', Cert, not_encrypted}, entry('PrivateKeyInfo', Key)
                ])}
        ]},
        {"the first of two keys in keyfile", [
            CertOpt,
            {keyfile,
                With("two_keys", [
                    entry('PrivateKeyInfo', Key), entry('PrivateKeyInfo', another(Key))
                ])}
        ]},
        {"certs_keys with files", [
            {certs_keys, [
                maps:from_list([CertOpt, Encrypted, {password, ?PASSWORD}]),
                #{certfile => "not read"}
            ]}
        ]},
        {"certs_keys, the first that signs with HTTP/3", [
            {certs_keys, [
                #{cert => Cert, key => {'PrivateKeyInfo', der(on(secp256k1))}},
                #{cert => Cert, key => #{algorithm => ecdsa, sign_fun => fun(_, _, _) -> ~"" end}},
                #{
                    cert => Cert,
                    key => {'PrivateKeyInfo', der(public_key:generate_key({rsa, 512, 65537}))}
                },
                #{cert => Cert, key => {'PrivateKeyInfo', der(Key)}}
            ]}
        ]},
        {"certs_keys over the others", [
            {certfile, "not read"},
            {certs_keys, [#{cert => Cert, key => {'PrivateKeyInfo', der(Key)}}]}
        ]},
        {"options that are not set", [
            CertOpt, Encrypted, {password, ?PASSWORD}, {key, undefined}, {cert, undefined}
        ]},
        {"the last of an option given twice", [
            {certfile, "not read"},
            CertOpt,
            Encrypted,
            {password, "not used"},
            {password, ?PASSWORD}
        ]}
    ] ++ old_forms(With, CertOpt, Key).

another(#'ECPrivateKey'{parameters = Curve}) ->
    public_key:generate_key(Curve);
another(_Rsa) ->
    public_key:generate_key({rsa, 2048, 65537}).

%% The forms from before PKCS#8, which Ed25519 never had.
old_forms(_With, _CertOpt, #'ECPrivateKey'{parameters = {namedCurve, ?'id-Ed25519'}}) ->
    [];
old_forms(With, CertOpt, Key) ->
    Type = element(1, Key),
    Old = {{"AES-256-CBC", crypto:strong_rand_bytes(16)}, ?PASSWORD},
    [
        {"the old form", [CertOpt, {keyfile, With("old", [entry(Type, Key)])}]},
        {"the old form, encrypted", [
            CertOpt,
            {keyfile, With("old_encrypted", [entry(Type, Key, Old)])},
            {password, ?PASSWORD}
        ]},
        {"the old form, encrypted, password a binary", [
            CertOpt,
            {keyfile, With("old_encrypted_2", [entry(Type, Key, Old)])},
            {password, <<?PASSWORD>>}
        ]},
        {"the old form, encrypted, password a binary from a fun", [
            CertOpt,
            {keyfile, With("old_encrypted_3", [entry(Type, Key, Old)])},
            {password, fun() -> <<?PASSWORD>> end}
        ]}
    ] ++
        [
            {"after the curve's parameters, as openssl ecparam writes it", [
                CertOpt,
                {keyfile,
                    With("ecparam", [
                        public_key:pem_entry_encode(
                            'EcpkParameters', Key#'ECPrivateKey'.parameters
                        ),
                        entry(Type, Key)
                    ])}
            ]}
         || is_record(Key, 'ECPrivateKey')
        ].

%% The chain in the file's order, the leaf first.
reads_the_chain_test_() ->
    in_dir(fun(Dir) ->
        [{_, Key} | _] = keys(),
        [Leaf, Middle, Root] = [cert(Key) || _ <- lists:seq(1, 3)],
        File = pem(Dir, "chain", [{'Certificate', C, not_encrypted} || C <- [Leaf, Middle, Root]]),
        KeyOpt = {key, {'PrivateKeyInfo', der(Key)}},
        [
            ?_assertEqual(
                {Leaf, [Middle, Root], bare(Key)}, load([{certfile, File}, KeyOpt])
            ),
            ?_assertEqual(
                {Leaf, [Middle, Root], bare(Key)}, load([{cert, [Leaf, Middle, Root]}, KeyOpt])
            )
        ]
    end).

%% What is inside a certificate is for the clients to judge, so none of these
%% keeps a listener from starting. The decoder of a newer OTP refuses some.
takes_unusual_certificates_test_() ->
    Key = on(secp256r1),
    KeyOpt = {key, {'PrivateKeyInfo', der(Key)}},
    Name = [{common_name, 16#0C, "localhost"}],
    Serial = <<16#02, 1, 17>>,
    Dates = [{16#17, "250101000000Z"}, {16#17, "450101000000Z"}],
    Version3 = <<16#A0, 3, 16#02, 1, 2>>,
    AltName = extension(<<16#55, 16#1D, 16#11>>, [], tlv(16#30, tlv(16#82, "localhost"))),
    [
        {What,
            ?_assertEqual(
                {Cert, [Cert], bare(Key)}, load([{cert, [Cert, Cert]}, KeyOpt])
            )}
     || {What, Version, Number, Names, Validity, Extensions} <- [
            {"as usual", Version3, Serial, Name, Dates, [AltName]},
            {"a common name of 71 letters", Version3, Serial,
                [{common_name, 16#0C, lists:duplicate(71, $a)}], Dates, [AltName]},
            {"a country as UTF-8", Version3, Serial, [{country, 16#0C, "BR"} | Name], Dates, [
                AltName
            ]},
            {"a country of three letters", Version3, Serial, [{country, 16#13, "BRA"} | Name],
                Dates, [AltName]},
            {"an e-mail address as UTF-8", Version3, Serial, [{email, 16#0C, "a@example.com"}],
                Dates, [AltName]},
            {"a domain component as printable text", Version3, Serial,
                [{domain_component, 16#13, "example"}], Dates, [AltName]},
            {"no name at all", Version3, Serial, [], Dates, [AltName]},
            {"a negative serial number", Version3, <<16#02, 1, 16#85>>, Name, Dates, [AltName]},
            {"a serial number of 21 bytes", Version3, tlv(16#02, [1 | lists:duplicate(20, 7)]),
                Name, Dates, [AltName]},
            {"a time of another type", Version3, Serial, Name,
                [{16#18, "20250101000000Z"}, {16#18, "20450101000000Z"}], [AltName]},
            {"an unknown critical extension", Version3, Serial, Name, Dates, [
                AltName, extension(<<16#2A, 3, 4>>, <<16#01, 1, 16#FF>>, "anything")
            ]},
            {"version 1", [], Serial, Name, Dates, []}
        ],
        Made <- [certificate(Key, Version, Number, Names, Validity, Extensions)],
        %% Also with the length of the whole left open, as BER has it.
        Cert <- [Made, open_length(Made)]
    ].

open_length(<<16#30, 1:1, N:7, Length:N/unit:8, Parts:Length/binary>>) ->
    <<16#30, 16#80, Parts/binary, 0, 0>>.

%% A certificate written by hand (RFC 5280 §4.1), so that each part stays as it
%% is given.
certificate(#'ECPrivateKey'{publicKey = Point} = Key, Version, Serial, Names, Validity, Extensions) ->
    EcdsaWithSha256 = tlv(16#30, oid(<<16#2A, 16#86, 16#48, 16#CE, 16#3D, 4, 3, 2>>)),
    Name = tlv(16#30, [
        tlv(16#31, tlv(16#30, [oid(attribute(Type)), tlv(Tag, Text)]))
     || {Type, Tag, Text} <- Names
    ]),
    Curve = [
        oid(<<16#2A, 16#86, 16#48, 16#CE, 16#3D, 2, 1>>),
        oid(<<16#2A, 16#86, 16#48, 16#CE, 16#3D, 3, 1, 7>>)
    ],
    First = tlv(16#30, [
        Version,
        Serial,
        EcdsaWithSha256,
        Name,
        tlv(16#30, [tlv(Tag, Time) || {Tag, Time} <- Validity]),
        Name,
        tlv(16#30, [tlv(16#30, Curve), tlv(16#03, [0, Point])]),
        [tlv(16#A3, tlv(16#30, Extensions)) || Extensions =/= []]
    ]),
    Signature = public_key:sign(First, sha256, Key),
    tlv(16#30, [First, EcdsaWithSha256, tlv(16#03, [0, Signature])]).

extension(Id, Critical, Value) ->
    tlv(16#30, [oid(Id), Critical, tlv(16#04, Value)]).

attribute(common_name) -> <<16#55, 4, 3>>;
attribute(country) -> <<16#55, 4, 6>>;
attribute(email) -> <<16#2A, 16#86, 16#48, 16#86, 16#F7, 16#0D, 1, 9, 1>>;
attribute(domain_component) -> <<9, 16#92, 16#26, 16#89, 16#93, 16#F2, 16#2C, 16#64, 1, 25>>.

oid(Id) ->
    tlv(16#06, Id).

tlv(Tag, Content) ->
    Bytes = iolist_to_binary(Content),
    case byte_size(Bytes) of
        Short when Short < 128 ->
            <<Tag, Short, Bytes/binary>>;
        Long ->
            Length = binary:encode_unsigned(Long),
            <<Tag, 1:1, (byte_size(Length)):7, Length/binary, Bytes/binary>>
    end.

%% =============================================================================
%% What it refuses
%% =============================================================================

%% A file with both that lost the last line of the certificate: the key's text
%% becomes a part of it. How the two meet depends on the certificate's length.
a_truncated_file_starts_nothing_test_() ->
    in_dir(fun(Dir) ->
        [{_, Key} | _] = keys(),
        [
            {Name,
                ?_test(begin
                    #{cert := Cert} = public_key:pkix_test_root_cert(Name, [
                        {key, Key}, {digest, sha256}
                    ]),
                    Whole = public_key:pem_encode([
                        {'Certificate', Cert, not_encrypted}, entry('PrivateKeyInfo', Key)
                    ]),
                    File = filename:join(Dir, Name ++ ".pem"),
                    ok = file:write_file(
                        File, binary:replace(Whole, ~"-----END CERTIFICATE-----\n", <<>>)
                    ),
                    {Raised, Stack} = raised([
                        {certfile, File}, {key, {'PrivateKeyInfo', der(Key)}}
                    ]),
                    ?assertMatch(
                        {invalid_listener_opt, tls, {certfile, File, Fault}} when
                            Fault =:= not_a_certificate; Fault =:= invalid_pem,
                        Raised
                    ),
                    ?assertNot(holds({Raised, Stack}, Key#'ECPrivateKey'.privateKey))
                end)}
         || Name <- ["a", "ab", "abc", "abcd", "abcde", "abcdef"]
        ]
    end).

%% Each error says which option, which file and what is wrong, and holds
%% neither a key nor a password, encrypted or not.
names_the_fault_and_no_secret_test_() ->
    in_dir(fun(Dir) ->
        [{_, Key} | _] = keys(),
        Cert = cert(Key),
        CertFile = pem(Dir, "cert", [{'Certificate', Cert, not_encrypted}]),
        Plain = pem(Dir, "plain", [entry('PrivateKeyInfo', Key)]),
        {_, LockedDer, _} = LockedEntry = locked(Key),
        Locked = pem(Dir, "locked", [LockedEntry]),
        Broken = pem(Dir, "broken", [{'PrivateKeyInfo', broken(der(Key)), not_encrypted}]),
        Junk = filename:join(Dir, "junk.pem"),
        ok = file:write_file(Junk, [~"-----BEGIN PRIVATE KEY-----\n", der(Key)]),
        None = filename:join(Dir, "none.pem"),
        K1 = on(secp256k1),
        X25519 = on(x25519),
        Short = public_key:generate_key({rsa, 512, 65537}),
        Pem = public_key:pem_encode([entry('PrivateKeyInfo', Key)]),
        Koblitz = pem(Dir, "k1", [entry('PrivateKeyInfo', K1)]),
        KoblitzLocked = pem(Dir, "k1_locked", [locked(K1)]),
        CertOpt = {certfile, CertFile},
        KeyOpt = {key, {'PrivateKeyInfo', der(Key)}},
        CertEntry = {'Certificate', Cert, not_encrypted},
        KeyAsCert = pem(Dir, "key_as_cert", [CertEntry, {'Certificate', der(Key), not_encrypted}]),
        KeyBehind = pem(Dir, "key_behind", [
            {'Certificate', <<Cert/binary, (der(Key))/binary>>, not_encrypted}
        ]),
        Secrets = [
            K1#'ECPrivateKey'.privateKey,
            X25519#'ECPrivateKey'.privateKey,
            der(Key),
            Key#'ECPrivateKey'.privateKey,
            LockedDer,
            <<?PASSWORD>>,
            ~"a wrong one"
        ],
        [
            {
                lists:flatten(io_lib:format("~0p", [Fault])),
                ?_test(begin
                    {Raised, Stack} = raised(Opts),
                    ?assertEqual({invalid_listener_opt, tls, Fault}, Raised),
                    ?assertEqual([], [S || S <- Secrets, holds({Raised, Stack}, S)])
                end)
            }
         || {Fault, Opts} <- [
                {{certfile, missing}, []},
                {{certfile, None, enoent}, [{certfile, None}]},
                {{certfile, Dir, eisdir}, [{certfile, Dir}]},
                {{certfile, Plain, no_certificate}, [{certfile, Plain}, {keyfile, CertFile}]},
                {{cert, not_a_certificate}, [{cert, <<?PASSWORD>>, extra}, {cert, ?PASSWORD}]},
                {{cert, not_a_certificate}, [{cert, []}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, [Cert | der(Key)]}, KeyOpt]},
                %% What a file with both holds, the key itself, and that behind
                %% the certificate.
                {{cert, not_a_certificate}, [
                    {cert,
                        public_key:pem_encode([
                            {'Certificate', Cert, not_encrypted}, entry('PrivateKeyInfo', Key)
                        ])},
                    KeyOpt
                ]},
                {{cert, not_a_certificate}, [{cert, der(Key)}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, [Cert, der(Key)]}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, [Cert, ?PASSWORD]}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, <<Cert/binary, (der(Key))/binary>>}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, [Cert, <<Cert/binary, 0>>]}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, binary:part(Cert, 0, 200)}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, stretched(Cert, <<5, 0>>)}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, <<16#30, 16#80, Cert/binary, 0, 0>>}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, LockedDer}, KeyOpt]},
                {{cert, not_a_certificate}, [{cert, [[Cert]]}, KeyOpt]},
                {{cert, not_a_certificate}, [
                    {cert, <<(open_length(Cert))/binary, (der(Key))/binary>>}, KeyOpt
                ]},
                {{cert, not_a_certificate}, [
                    {certs_keys, [
                        #{cert => <<Cert/binary, (der(Key))/binary>>, key => element(2, KeyOpt)}
                    ]}
                ]},
                {{certfile, KeyAsCert, not_a_certificate}, [{certfile, KeyAsCert}, KeyOpt]},
                {{certfile, KeyBehind, not_a_certificate}, [{certfile, KeyBehind}, KeyOpt]},
                {{certs_keys, no_certificate}, [{certs_keys, []}]},
                %% Another fault than the kind of key is not passed over.
                {{certfile, None, enoent}, [
                    {certs_keys, [#{certfile => None}, #{certfile => CertFile, keyfile => Plain}]}
                ]},
                {{keyfile, missing}, [{cert, Cert}, {password, ?PASSWORD}]},
                {{keyfile, None, enoent}, [CertOpt, {keyfile, None}]},
                {{keyfile, CertFile, no_key}, [CertOpt, {keyfile, CertFile}]},
                {{certfile, CertFile, no_key}, [CertOpt]},
                {{keyfile, Junk, invalid_pem}, [CertOpt, {keyfile, Junk}]},
                {{keyfile, Broken, invalid_key}, [CertOpt, {keyfile, Broken}]},
                {{key, cannot_sign}, [CertOpt, {key, {'PrivateKeyInfo', der(Short)}}]},
                %% What belongs into the file, where its path does.
                {{keyfile, redacted, enoent}, [CertOpt, {keyfile, Pem}]},
                {{keyfile, redacted, enoent}, [CertOpt, {keyfile, binary_to_list(Pem)}]},
                {{keyfile, redacted, badarg}, [CertOpt, {keyfile, der(Key)}]},
                {{certfile, redacted, enoent}, [{certfile, Pem}]},
                %% Of several, the fault of the last.
                {{key, {not_supported_with_http3, x25519}}, [
                    {certs_keys, [
                        #{cert => Cert, key => {'PrivateKeyInfo', der(K1)}},
                        #{cert => Cert, key => {'PrivateKeyInfo', der(X25519)}}
                    ]}
                ]},
                {{certs_keys, no_certificate}, [
                    {certs_keys, [[{cert, Cert}, {key, {'PrivateKeyInfo', der(Key)}}]]}
                ]},
                {{keyfile, Locked, wrong_password}, [
                    CertOpt, {keyfile, Locked}, {password, "a wrong one"}
                ]},
                {{keyfile, Locked, no_password}, [CertOpt, {keyfile, Locked}]},
                {{keyfile, Locked, no_password}, [
                    CertOpt, {keyfile, Locked}, {password, undefined}
                ]},
                {{keyfile, Locked, no_password}, [CertOpt, {keyfile, Locked}, {password, false}]},
                {{keyfile, Locked, no_password}, [
                    CertOpt, {keyfile, Locked}, {password, fun() -> false end}
                ]},
                {{keyfile, Locked, no_password}, [
                    {certs_keys, [
                        #{certfile => CertFile, keyfile => Locked, password => undefined}
                    ]}
                ]},
                {{keyfile, Koblitz, {not_supported_with_http3, secp256k1}}, [
                    CertOpt, {keyfile, Koblitz}
                ]},
                {{keyfile, KoblitzLocked, {not_supported_with_http3, secp256k1}}, [
                    CertOpt, {keyfile, KoblitzLocked}, {password, ?PASSWORD}
                ]},
                {{key, {not_supported_with_http3, x25519}}, [
                    CertOpt, {key, {'PrivateKeyInfo', der(X25519)}}
                ]},
                {{keyfile, Locked, password_fun_crashed}, [
                    CertOpt, {keyfile, Locked}, {password, fun() -> error(?PASSWORD) end}
                ]},
                {{key, invalid_key}, [CertOpt, {key, {'PrivateKeyInfo', broken(der(Key))}}]},
                {{key, {not_supported_with_http3, not_der}}, [
                    CertOpt,
                    {key, #{algorithm => ecdsa, engine => e, key_id => ~"1", password => ?PASSWORD}}
                ]}
                %% Inside the certificate, with lengths that cover it: behind its last
                %% part, and behind the last field of its first.
                | [
                    {{cert, not_a_certificate}, [
                        {cert, Stretch(cert(Inside), der(Inside))},
                        {key, {'PrivateKeyInfo', der(Inside)}}
                    ]}
                 || Stretch <- [fun stretched/2, fun stretched_inside/2],
                    Inside <- [Key, on(ed25519), public_key:generate_key({rsa, 2048, 65537})]
                ]
            ]
        ]
    end).

stretched(<<16#30, 16#82, Length:16, Parts:Length/binary>>, More) ->
    <<16#30, 16#82, (Length + byte_size(More)):16, Parts/binary, More/binary>>.

stretched_inside(<<16#30, 16#82, _:16, 16#30, 16#82, Length:16, Rest/binary>>, More) ->
    <<Fields:Length/binary, Others/binary>> = Rest,
    First = stretched(<<16#30, 16#82, Length:16, Fields/binary>>, More),
    <<16#30, 16#82, (byte_size(First) + byte_size(Others)):16, First/binary, Others/binary>>.

%% =============================================================================
%% When it looks again
%% =============================================================================

%% Which files count: those that are read, of each of several certificates.
looks_at_the_files_it_reads_test_() ->
    in_dir(fun(Dir) ->
        [A, B] = [pem(Dir, Name, [entry('PrivateKeyInfo', on(ed25519))]) || Name <- ["a", "b"]],
        Files = fun(Opts) ->
            case roadrunner_quic_cert:look(Opts) of
                none -> none;
                Seen -> [File || {File, _} <- Seen]
            end
        end,
        [
            ?_assertEqual(Seen, Files(Opts))
         || {Seen, Opts} <- [
                {[A, B], [{certfile, A}, {keyfile, B}]},
                {[A], [{certfile, A}]},
                {[A], [{certfile, A}, {keyfile, undefined}]},
                {[B], [{cert, ~"der"}, {certfile, A}, {keyfile, B}]},
                {[A], [{certfile, A}, {key, {'PrivateKeyInfo', ~"der"}}, {keyfile, B}]},
                {[A, B], [{certs_keys, [#{certfile => A}, #{cert => ~"der", keyfile => B}]}]},
                {none, [{cert, ~"der"}, {key, {'PrivateKeyInfo', ~"der"}}]}
            ]
        ]
    end).

%% From each kind of key to the next one, in the two steps of a renewal: between them the
%% certificate and the key do not fit, and the one from before stays.
renews_every_kind_of_key_test_() ->
    in_dir(fun(Dir) ->
        fun() ->
            Cert = fun(Key) -> pem(Dir, "cert", [{'Certificate', cert(Key), not_encrypted}]) end,
            Kept = fun(Key) -> pem(Dir, "key", [entry('PrivateKeyInfo', Key)]) end,
            [{_, First} | Others] = keys(),
            Opts = [{certfile, Cert(First)}, {keyfile, Kept(First)}],
            Store = roadrunner_quic_cert:new_store(roadrunner_quic_cert:load(Opts)),
            Now = fun() ->
                {_Leaf, _Chain, Signer} = roadrunner_quic_cert:current(Store),
                signs_with(Signer)
            end,
            lists:foldl(
                fun({_Kind, Key}, {Before, Seen}) ->
                    _ = Cert(Key),
                    Seen1 = roadrunner_quic_cert:renew(Store, Opts, Seen),
                    ?assertEqual(bare(Before), Now()),
                    _ = Kept(Key),
                    Seen2 = roadrunner_quic_cert:renew(Store, Opts, Seen1),
                    ?assertEqual(bare(Key), Now()),
                    {Key, Seen2}
                end,
                {First, roadrunner_quic_cert:look(Opts)},
                Others
            )
        end
    end).

%% What looks like a certificate and has no public key changes nothing.
renewed_with_nonsense_test_() ->
    in_dir(fun(Dir) ->
        [
            ?_test(begin
                Key = on(secp256r1),
                File = fun(Der) -> pem(Dir, "cert", [{'Certificate', Der, not_encrypted}]) end,
                KeyFile = pem(Dir, "key", [entry('PrivateKeyInfo', Key)]),
                Opts = [{certfile, File(cert(Key))}, {keyfile, KeyFile}],
                Cert = roadrunner_quic_cert:load(Opts),
                Store = roadrunner_quic_cert:new_store(Cert),
                Seen = roadrunner_quic_cert:look(Opts),
                _ = File(<<16#30, (byte_size(Parts)), Parts/binary>>),
                ?assertMatch({_, _, _}, roadrunner_quic_cert:load(Opts)),
                ?assertNotEqual(Seen, roadrunner_quic_cert:renew(Store, Opts, Seen)),
                ?assertEqual(Cert, roadrunner_quic_cert:current(Store))
            end)
         || Parts <- [
                %% Its first part is not built of parts, or has no fields.
                <<16#10, 1, 7, 16#30, 0, 16#03, 1, 0>>,
                <<16#30, 0, 16#30, 0, 16#03, 1, 0>>
            ]
        ]
    end).

%% The files are read again only when one of them changed.
reads_again_what_changed_test_() ->
    in_dir(fun(Dir) ->
        fun() ->
            Write = fun(Key) ->
                pem(Dir, "both", [
                    {'Certificate', cert(Key), not_encrypted}, entry('PrivateKeyInfo', Key)
                ])
            end,
            Key = on(secp256r1),
            Opts = [{certfile, Write(Key)}],
            Seen = roadrunner_quic_cert:look(Opts),
            Cert = roadrunner_quic_cert:load(Opts),
            Store = roadrunner_quic_cert:new_store(Cert),
            ?assertEqual(Seen, roadrunner_quic_cert:renew(Store, Opts, Seen)),
            ?assertEqual(Cert, roadrunner_quic_cert:current(Store)),
            %% Another size.
            _ = Write(on(secp384r1)),
            Seen1 = roadrunner_quic_cert:renew(Store, Opts, Seen),
            ?assertNotEqual(Seen, Seen1),
            {Leaf, _, _} = roadrunner_quic_cert:current(Store),
            {New, _, _} = roadrunner_quic_cert:load(Opts),
            ?assertEqual(New, Leaf),
            ?assertNotEqual(element(1, Cert), Leaf)
        end
    end).

load(Opts) ->
    {Leaf, Chain, Signer} = roadrunner_quic_cert:load(Opts),
    {Leaf, Chain, signs_with(Signer)}.

%% The key a signer holds, and its scheme.
bare(Key) ->
    {ok, Signer} = roadrunner_quic_tls_auth:signer(Key),
    signs_with(Signer).

signs_with({Scheme, Key}) ->
    {Scheme, roadrunner_secret:reveal(Key)}.

raised(Opts) ->
    try roadrunner_quic_cert:load(Opts) of
        Loaded -> Loaded
    catch
        error:Reason:Stack -> {Reason, Stack}
    end.

%% Whether a term holds the bytes anywhere, whatever it prints like.
holds(Term, Secret) ->
    binary:match(term_to_binary(Term), Secret) =/= nomatch.

%% =============================================================================
%% Keys, certificates and files
%% =============================================================================

on(Curve) ->
    public_key:generate_key({namedCurve, Curve}).

keys() ->
    [
        {p256, public_key:generate_key({namedCurve, secp256r1})},
        {p384, public_key:generate_key({namedCurve, secp384r1})},
        {p521, public_key:generate_key({namedCurve, secp521r1})},
        {ed25519, public_key:generate_key({namedCurve, ed25519})},
        {rsa, public_key:generate_key({rsa, 2048, 65537})}
    ].

cert(Key) ->
    #{cert := Der} = public_key:pkix_test_root_cert("test", [{key, Key}]),
    Der.

der(Key) ->
    public_key:der_encode('PrivateKeyInfo', Key).

broken(Der) ->
    binary:part(Der, 0, byte_size(Der) - 9).

entry(Type, Key) ->
    {Type, public_key:der_encode(Type, Key), not_encrypted}.

entry(Type, Key, Encryption) ->
    public_key:pem_entry_encode(Type, Key, Encryption).

locked(Key) ->
    roadrunner_test_certs:encrypted_key(Key, ?PASSWORD).

pem(Dir, Name, Entries) ->
    roadrunner_test_certs:pem_file(Dir, lists:concat(lists:flatten([Name])), Entries).

in_dir(Tests) ->
    {setup,
        fun() ->
            {ok, _} = application:ensure_all_started(public_key),
            Name = "roadrunner_quic_cert_" ++ integer_to_list(erlang:unique_integer([positive])),
            Dir = filename:join([
                filename:basedir(user_cache, "roadrunner_tests"), os:getpid(), Name
            ]),
            ok = filelib:ensure_path(Dir),
            Dir
        end,
        fun(Dir) -> ok = file:del_dir_r(Dir) end, fun(Dir) -> Tests(Dir) end}.
