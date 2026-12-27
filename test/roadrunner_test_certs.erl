-module(roadrunner_test_certs).
-moduledoc """
Test fixture — generates a self-signed test PKI via
`public_key:pkix_test_data/1` once per Erlang VM session and caches
the result in `persistent_term`. RSA keygen is slow, so callers
share certs across tests.
""".

-export([server_opts/0, client_opts/0, chained/2]).

-include_lib("public_key/include/public_key.hrl").

-spec server_opts() -> [ssl:tls_server_option()].
server_opts() ->
    maps:get(server_config, certs()).

-spec client_opts() -> [ssl:tls_client_option()].
client_opts() ->
    maps:get(client_config, certs()).

-doc """
The options of a server and of a client whose certificate comes with
`Intermediates` others, each with `Bytes` more in an extension, so the
client's chain is as long as a test needs.
""".
-spec chained(non_neg_integer(), non_neg_integer()) ->
    {[ssl:tls_server_option()], [ssl:tls_client_option()]}.
chained(Intermediates, Bytes) ->
    Cert = fun(Extensions) ->
        [
            {key, public_key:generate_key({namedCurve, secp256r1})},
            {digest, sha256},
            {extensions, Extensions}
        ]
    end,
    Long = #'Extension'{
        extnID = {1, 3, 6, 1, 4, 1, 99999, 1}, critical = false, extnValue = <<0:Bytes/unit:8>>
    },
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => Cert([]), intermediates => [], peer => Cert([])},
        client_chain => #{
            root => Cert([]),
            intermediates => [Cert([Long]) || _ <- lists:seq(1, Intermediates)],
            peer => Cert([])
        }
    }),
    {Server, Client}.

certs() ->
    case persistent_term:get({?MODULE, certs}, undefined) of
        undefined ->
            Certs = generate(),
            persistent_term:put({?MODULE, certs}, Certs),
            Certs;
        Cached ->
            Cached
    end.

generate() ->
    Key = fun() -> public_key:generate_key({rsa, 2048, 65537}) end,
    public_key:pkix_test_data(#{
        server_chain => #{
            root => [{key, Key()}, {digest, sha256}],
            peer => [{key, Key()}, {digest, sha256}]
        },
        client_chain => #{
            root => [{key, Key()}, {digest, sha256}],
            peer => [{key, Key()}, {digest, sha256}]
        }
    }).
