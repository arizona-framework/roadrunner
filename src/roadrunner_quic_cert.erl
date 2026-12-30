-module(roadrunner_quic_cert).
-moduledoc false.

%% The certificate, its chain and the private key of an HTTP/3 listener, from
%% the `tls` options that `ssl` serves TCP with. The QUIC listener wants them
%% decoded, and the key as what signs with it, so they are read here, in every
%% form `ssl` takes them: as DER or from PEM files, an encrypted key with its
%% `password`, inside `certs_keys` or beside it.
%%
%% An error names the option, the file and what is wrong with it, and never
%% what the file or the option holds: errors end in crash reports and logs.
%% So whatever `public_key` raises is replaced, as its reasons can hold the
%% bytes it could not decode.
%%
%% A certificate is renewed while the listener runs. `ssl` reads the files again
%% for TCP, two minutes after they changed at the latest. So the listener has them
%% looked at as often here (`renew/3`), and each new connection takes the
%% certificate from the store (`current/1`).

-include_lib("kernel/include/file.hrl").

-export([load/1, look/1, new_store/1, current/1, renew/3]).
-export_type([cert/0, store/0, seen/0]).

-type cert() :: {Leaf :: binary(), Chain :: [binary()], roadrunner_quic_tls_auth:signer()}.

-type source() :: #{atom() => term()}.

%% Belongs to the listener's process, and the listeners of its QUIC pool read it.
-type store() :: ets:table().

%% The files that the options name, and how each one looked.
-opaque seen() :: [{file:name_all(), looks()}].
-type looks() ::
    {Size :: integer(), Changed :: integer(), Inode :: integer()} | file:posix() | badarg.

%% `ssl` takes the last of an option given twice, and `certs_keys` over the
%% options for one certificate. One that is `undefined` is as good as none.
-spec load([ssl:tls_server_option()]) -> cert().
load(TlsOpts) ->
    case maps:from_list([Opt || {_, Value} = Opt <- TlsOpts, Value =/= undefined]) of
        #{certs_keys := Confs} -> first_that_signs(Confs);
        #{} = Opts -> cert(Opts)
    end.

%% How the files look now, or `none` if the options hold the certificate and the
%% key themselves. Taken before they are read, so a change in between is seen later.
-spec look([ssl:tls_server_option()]) -> seen() | none.
look(TlsOpts) ->
    Confs =
        case maps:from_list([Opt || {_, Value} = Opt <- TlsOpts, Value =/= undefined]) of
            #{certs_keys := Several} -> Several;
            #{} = Opts -> [Opts]
        end,
    case [{File, looks(File)} || #{} = Conf <- Confs, File <- files(Conf)] of
        [] -> none;
        Seen -> Seen
    end.

-spec files(source()) -> [file:name_all()].
files(Conf) ->
    [
        File
     || {Instead, Option} <- [{cert, certfile}, {key, keyfile}],
        not is_map_key(Instead, Conf),
        #{Option := File} <- [Conf]
    ].

%% One that is replaced has another inode, also behind a link, which is how ACME
%% clients do it.
-spec looks(file:name_all()) -> looks().
looks(File) ->
    case file:read_file_info(File, [raw, {time, posix}]) of
        {ok, #file_info{size = Size, mtime = Changed, inode = Inode}} -> {Size, Changed, Inode};
        {error, Reason} -> Reason
    end.

-spec new_store(cert()) -> store().
new_store(Cert) ->
    Store = ets:new(?MODULE, [set, protected, {read_concurrency, true}]),
    true = ets:insert(Store, {cert, Cert}),
    Store.

-spec current(store()) -> cert().
current(Store) ->
    ets:lookup_element(Store, cert, 2).

%% Load the certificate again if a file changed since. While the files do not fit
%% together, as one is replaced after the other, the one from before stays: a
%% change of the other one is seen as well. Each change is tried once.
-spec renew(store(), [ssl:tls_server_option()], seen()) -> seen().
renew(Store, TlsOpts, Before) ->
    case look(TlsOpts) of
        Before ->
            Before;
        Seen ->
            ok = load_again(Store, TlsOpts),
            Seen
    end.

-spec load_again(store(), [ssl:tls_server_option()]) -> ok.
load_again(Store, TlsOpts) ->
    try load(TlsOpts) of
        {Leaf, _Chain, Signer} = Cert ->
            case roadrunner_quic_tls_auth:signs_for(public_key_in(Leaf), Signer) of
                true ->
                    true = ets:insert(Store, {cert, Cert}),
                    ok;
                false ->
                    not_used(key_of_another_certificate)
            end
    catch
        error:{invalid_listener_opt, tls, Fault} -> not_used(Fault)
    end.

-spec not_used(term()) -> ok.
not_used(Why) ->
    logger:warning(#{
        msg =>
            "roadrunner cannot use the changed certificate for HTTP/3, the one from before stays",
        reason => Why
    }).

%% The bits of the subject's public key (RFC 5280 §4.1), the only field that is an algorithm
%% and a bit string. Taken apart as in `is_certificate/1`, which lets some through that are
%% none. Without such a field no key fits.
-spec public_key_in(binary()) -> binary().
public_key_in(Der) ->
    case asn1rt_nif:decode_ber_tlv(Der) of
        {{16, [{16, Fields} | _]}, <<>>} when is_list(Fields) ->
            iolist_to_binary([Key || {16, [{16, _Algorithm}, {3, <<0, Key/binary>>}]} <- Fields]);
        _ ->
            <<>>
    end.

%% QUIC serves one certificate: the first whose key signs with HTTP/3.
-spec first_that_signs(term()) -> cert().
first_that_signs([#{} = Conf | Rest]) ->
    try
        cert(Conf)
    catch
        error:{invalid_listener_opt, tls, Fault} = Reason:Stack when Rest =/= [] ->
            case element(tuple_size(Fault), Fault) of
                {not_supported_with_http3, _Kind} -> first_that_signs(Rest);
                cannot_sign -> first_that_signs(Rest);
                _ -> erlang:raise(error, Reason, Stack)
            end
    end;
first_that_signs(_) ->
    refuse({certs_keys, no_certificate}).

-spec cert(source()) -> cert().
cert(Source) ->
    {[Leaf | Chain] = Ders, Fault} = certs(Source),
    maybe
        true ?= lists:all(fun is_certificate/1, Ders),
        Signer = signer(Source),
        false ?= lists:any(fun(Der) -> roadrunner_quic_tls_auth:is_key_in(Der, Signer) end, Ders),
        {Leaf, Chain, Signer}
    else
        _ -> refuse(Fault)
    end.

%% The certificate first, then those that lead to its root, as in the file, and
%% the fault if one of them is none.
-spec certs(source()) -> {[term(), ...], Fault :: tuple()}.
certs(#{cert := Der}) when is_binary(Der) ->
    {[Der], {cert, not_a_certificate}};
certs(#{cert := Ders}) when length(Ders) > 0 ->
    {Ders, {cert, not_a_certificate}};
certs(#{cert := _}) ->
    refuse({cert, not_a_certificate});
certs(#{certfile := File}) ->
    case [Der || {'Certificate', Der, not_encrypted} <- pem_entries(certfile, File)] of
        [] -> refuse({certfile, File, no_certificate});
        Ders -> {Ders, {certfile, File, not_a_certificate}}
    end;
certs(#{}) ->
    refuse({certfile, missing}).

%% A certificate is a sequence (its tag is 16) of three parts, two sequences and
%% a bit string (3), and not a byte more (RFC 5280 §4.1). What is inside of them
%% is for the clients to judge, and so is the way the lengths are written: the
%% decoder of `public_key` refuses names that are in use, such as one of more
%% than 64 characters. This function takes the parts apart for that decoder, and
%% for every other that Erlang's ASN.1 compiler makes.
-spec is_certificate(term()) -> boolean().
is_certificate(Der) when is_binary(Der) ->
    try asn1rt_nif:decode_ber_tlv(Der) of
        {{16, [{16, _}, {16, _}, {3, _}]}, <<>>} -> true;
        _ -> false
    catch
        _:_ -> false
    end;
is_certificate(_) ->
    false.

%% `keyfile` defaults to the certificate's file, which may hold both.
-spec signer(source()) -> roadrunner_quic_tls_auth:signer().
signer(#{key := {Type, Der}}) when is_atom(Type), is_binary(Der) ->
    case signer_of(fun() -> public_key:der_decode(Type, Der) end) of
        {ok, Signer} -> Signer;
        {error, Reason} -> refuse({key, Reason})
    end;
signer(#{key := _}) ->
    %% A key in an engine, or a fun that signs.
    refuse({key, {not_supported_with_http3, not_der}});
signer(#{keyfile := File} = Source) ->
    signer_from_file(keyfile, File, Source);
signer(#{certfile := File} = Source) ->
    signer_from_file(certfile, File, Source);
signer(#{}) ->
    refuse({keyfile, missing}).

%% What signs with the key that `Decode` returns.
-spec signer_of(fun(() -> term())) ->
    {ok, roadrunner_quic_tls_auth:signer()}
    | {error, invalid_key | cannot_sign | {not_supported_with_http3, atom() | {curve, tuple()}}}.
signer_of(Decode) ->
    try roadrunner_quic_tls_auth:signer(Decode()) of
        {ok, _} = Ok -> Ok;
        {error, cannot_sign} = Error -> Error;
        {error, Kind} -> {error, {not_supported_with_http3, Kind}}
    catch
        _:_ -> {error, invalid_key}
    end.

%% A file may hold other entries besides the key: the curve's parameters
%% (`openssl ecparam -genkey`) or the certificate. Of several keys the first
%% is taken, while `ssl` refuses such a file for TCP.
-spec signer_from_file(keyfile | certfile, file:name_all(), source()) ->
    roadrunner_quic_tls_auth:signer().
signer_from_file(Option, File, Source) ->
    case [Entry || {Type, _, _} = Entry <- pem_entries(Option, File), is_key(Type)] of
        [{Type, Der, not_encrypted} | _] ->
            case signer_of(fun() -> public_key:der_decode(Type, Der) end) of
                {ok, Signer} -> Signer;
                {error, Reason} -> refuse({Option, File, Reason})
            end;
        [Encrypted | _] ->
            Password = password(File, Source),
            %% The older ways to encrypt a key take it as a list only.
            Decode = fun() ->
                public_key:pem_entry_decode(Encrypted, binary_to_list(iolist_to_binary(Password)))
            end,
            case signer_of(Decode) of
                {ok, Signer} -> Signer;
                {error, invalid_key} -> refuse({Option, File, wrong_password});
                {error, Reason} -> refuse({Option, File, Reason})
            end;
        [] ->
            refuse({Option, File, no_key})
    end.

-spec is_key(atom()) -> boolean().
is_key(Type) ->
    lists:member(Type, ['PrivateKeyInfo', 'ECPrivateKey', 'RSAPrivateKey', 'DSAPrivateKey']).

-spec password(file:name_all(), source()) -> iodata().
password(File, #{password := Fun}) when is_function(Fun, 0) ->
    try Fun() of
        Password -> set_password(File, Password)
    catch
        _:_ -> refuse({keyfile, File, password_fun_crashed})
    end;
password(File, #{password := Password}) ->
    set_password(File, Password);
password(File, #{}) ->
    refuse({keyfile, File, no_password}).

%% Without it, as from a variable that is missing, no password is a wrong one.
-spec set_password(file:name_all(), term()) -> iodata().
set_password(File, NotSet) when NotSet =:= undefined; NotSet =:= false; NotSet =:= nil ->
    refuse({keyfile, File, no_password});
set_password(_File, Password) ->
    Password.

-spec pem_entries(keyfile | certfile, file:name_all()) -> [public_key:pem_entry()].
pem_entries(Option, File) ->
    case file:read_file(File) of
        {ok, Pem} ->
            try
                public_key:pem_decode(Pem)
            catch
                _:_ -> refuse({Option, File, invalid_pem})
            end;
        {error, Reason} ->
            refuse({Option, File, Reason})
    end.

%% The value of `File` can be what belongs into the file.
-spec refuse(tuple()) -> no_return().
refuse({Option, File, Fault}) ->
    error({invalid_listener_opt, tls, {Option, roadrunner_redact:path(File), Fault}});
refuse(Fault) ->
    error({invalid_listener_opt, tls, Fault}).
