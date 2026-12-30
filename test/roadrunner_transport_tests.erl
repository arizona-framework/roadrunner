-module(roadrunner_transport_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% TLS hardened defaults — see roadrunner_transport:default_tls_opts/0 and the
%% OTP ssl_hardening guide.
%% =============================================================================

default_tls_opts_pins_security_keys_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    Opts = roadrunner_transport:default_tls_opts(),
    ?assertEqual(
        {versions, ['tlsv1.3', 'tlsv1.2']}, lists:keyfind(versions, 1, Opts)
    ),
    ?assertEqual(
        {honor_cipher_order, true}, lists:keyfind(honor_cipher_order, 1, Opts)
    ),
    ?assertEqual(
        {client_renegotiation, false}, lists:keyfind(client_renegotiation, 1, Opts)
    ),
    ?assertEqual(
        {secure_renegotiate, true}, lists:keyfind(secure_renegotiate, 1, Opts)
    ),
    ?assertEqual({early_data, disabled}, lists:keyfind(early_data, 1, Opts)),
    ?assertEqual({reuse_sessions, true}, lists:keyfind(reuse_sessions, 1, Opts)),
    ?assertEqual(
        {alpn_preferred_protocols, [~"http/1.1"]},
        lists:keyfind(alpn_preferred_protocols, 1, Opts)
    ).

max_handshake_size_by_client_certs_test_() ->
    %% 16 KB, and 64 KB where a client may be asked for its certificate. What
    %% `ssl` will not take as an option is left for it to refuse.
    {ok, _} = application:ensure_all_started(ssl),
    Peer = {verify, verify_peer},
    Sni = fun(Hosts) -> [{sni_hosts, Hosts}] end,
    [
        ?_assertEqual([Size], [
            N
         || {max_handshake_size, N} <- roadrunner_transport:build_tls_opts([http1], UserOpts)
        ])
     || {Size, UserOpts} <- [
            {16384, []},
            {16384, [{verify, verify_none}]},
            {65536, [Peer]},
            {65536, [Peer, {fail_if_no_peer_cert, false}]},
            {16384, Sni([{"a.test", [{certfile, "a.pem"}]}, {"b.test", []}])},
            {65536, Sni([{"a.test", []}, {"b.test", [Peer]}])},
            {65536, [{sni_fun, fun(_Host) -> undefined end}]},
            {16384, Sni(none)},
            {16384, Sni([none, {"a.test", none}])},
            {50000, [{max_handshake_size, 50000}]},
            {50000, [Peer, {max_handshake_size, 50000}]},
            {50000, [{max_handshake_size, 50000}, Peer]}
        ]
    ].

default_tls_opts_ciphers_are_aead_pfs_only_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    {ciphers, Ciphers} = lists:keyfind(ciphers, 1, roadrunner_transport:default_tls_opts()),
    ?assertNotEqual([], Ciphers),
    %% Every cipher uses AEAD MAC.
    [?assertMatch(#{mac := aead}, C) || C <- Ciphers],
    %% Key exchange is either TLS 1.3 ('any') or TLS 1.2 ECDHE — no
    %% static-RSA, no DH-DSS, no ECDH (non-ephemeral).
    [
        ?assert(lists:member(KX, [any, ecdhe_ecdsa, ecdhe_rsa]))
     || #{key_exchange := KX} <- Ciphers
    ],
    %% List passes ssl:filter_cipher_suites/2 round-trip — guards
    %% against typos that silently drop suites at handshake time.
    ?assertEqual(Ciphers, ssl:filter_cipher_suites(Ciphers, [])).

default_tls_opts_signature_algs_excludes_sha1_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    {signature_algs, Algs} = lists:keyfind(
        signature_algs, 1, roadrunner_transport:default_tls_opts()
    ),
    ?assertNotEqual([], Algs),
    %% No legacy {sha, _} entries. (OTP defaults already exclude
    %% them; this test guards against future drift.)
    [
        ?assertNot(element(1, A) =:= sha)
     || A <- Algs, is_tuple(A)
    ].

default_tls_opts_supported_groups_match_otp_default_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    {supported_groups, Groups} =
        lists:keyfind(supported_groups, 1, roadrunner_transport:default_tls_opts()),
    %% We pass `ssl:groups(default)` through verbatim, so the leading
    %% group depends on the underlying OpenSSL build. Modern builds
    %% (OpenSSL 3.5+) put `x25519mlkem768` (PQ hybrid) first; older
    %% builds fall back to classical `x25519`. Either is acceptable —
    %% asserting just `x25519` is present catches the only invariant
    %% we rely on (a sane default of classical X25519 always available).
    ?assert(lists:member(x25519, Groups)),
    ?assertEqual(ssl:groups(default), Groups).

apply_tls_defaults_with_empty_user_opts_returns_all_defaults_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    ?assertEqual(
        roadrunner_transport:default_tls_opts(), roadrunner_transport:apply_tls_defaults([])
    ).

apply_tls_defaults_user_opt_overrides_default_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    Result = roadrunner_transport:apply_tls_defaults([{versions, ['tlsv1.3']}]),
    %% User's versions wins; no second {versions, _} entry.
    ?assertEqual({versions, ['tlsv1.3']}, lists:keyfind(versions, 1, Result)),
    OnlyOne = [Opt || {versions, _} = Opt <- Result],
    ?assertEqual(1, length(OnlyOne)),
    %% Other defaults still present.
    ?assertMatch({honor_cipher_order, true}, lists:keyfind(honor_cipher_order, 1, Result)).

%% `ssl` refuses an option that none of the user's `versions` has, and a
%% listener with it.
tls_opts_listen_with_any_versions_test_() ->
    {ok, _} = application:ensure_all_started(ssl),
    [
        ?_assertEqual(
            ok,
            listen_with([{versions, Versions} | roadrunner_test_certs:server_opts()])
        )
     || Versions <- [
            ['tlsv1.3', 'tlsv1.2'], ['tlsv1.2'], ['tlsv1.3'], ['tlsv1.2', 'tlsv1.1']
        ]
    ].

listen_with(UserOpts) ->
    case ssl:listen(0, roadrunner_transport:build_tls_opts([http1, http2], UserOpts)) of
        {ok, LSocket} -> ssl:close(LSocket);
        {error, _} = Error -> Error
    end.

%% Only what the versions do not have is left out, the last `versions` counts
%% as for `ssl`, and an option the user sets stays for `ssl` to judge.
apply_tls_defaults_leaves_out_what_the_versions_lack_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    All = proplists:get_keys(roadrunner_transport:default_tls_opts()),
    LeftOut = fun(UserOpts) ->
        lists:sort(All -- proplists:get_keys(roadrunner_transport:apply_tls_defaults(UserOpts)))
    end,
    Tls13 = [early_data, supported_groups],
    Older = [client_renegotiation, reuse_sessions, secure_renegotiate],
    ?assertEqual([], LeftOut([])),
    ?assertEqual([], LeftOut([{versions, ['tlsv1.3', 'tlsv1.2']}])),
    ?assertEqual(Tls13, LeftOut([{versions, ['tlsv1.2']}])),
    ?assertEqual(Older, LeftOut([{versions, ['tlsv1.3']}])),
    ?assertEqual(Older, LeftOut([{versions, ['tlsv1.2']}, {versions, ['tlsv1.3']}])),
    ?assertEqual(
        {reuse_sessions, false},
        lists:keyfind(
            reuse_sessions,
            1,
            roadrunner_transport:apply_tls_defaults([
                {versions, ['tlsv1.3']}, {reuse_sessions, false}
            ])
        )
    ).

apply_tls_defaults_preserves_user_cert_opts_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    UserOpts = [{cert, ~"DER-bytes"}, {key, {rsa, ~"key-bytes"}}],
    Result = roadrunner_transport:apply_tls_defaults(UserOpts),
    ?assertEqual({cert, ~"DER-bytes"}, lists:keyfind(cert, 1, Result)),
    ?assertEqual({key, {rsa, ~"key-bytes"}}, lists:keyfind(key, 1, Result)),
    ?assertMatch({versions, _}, lists:keyfind(versions, 1, Result)).

build_tls_opts_derives_alpn_from_protocols_h1_only_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    Result = roadrunner_transport:build_tls_opts([http1], []),
    ?assertEqual(
        {alpn_preferred_protocols, [~"http/1.1"]},
        lists:keyfind(alpn_preferred_protocols, 1, Result)
    ).

build_tls_opts_derives_alpn_from_protocols_h2_only_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    Result = roadrunner_transport:build_tls_opts([http2], []),
    ?assertEqual(
        {alpn_preferred_protocols, [~"h2"]},
        lists:keyfind(alpn_preferred_protocols, 1, Result)
    ).

build_tls_opts_derives_alpn_from_protocols_h1_and_h2_test() ->
    %% The server takes the first of its own protocols the client offers,
    %% so `h2` leads in either order: a client that speaks HTTP/2 gets it.
    {ok, _} = application:ensure_all_started(ssl),
    [
        ?assertEqual(
            {alpn_preferred_protocols, [~"h2", ~"http/1.1"]},
            lists:keyfind(
                alpn_preferred_protocols, 1, roadrunner_transport:build_tls_opts(Protocols, [])
            )
        )
     || Protocols <- [[http1, http2], [http2, http1]]
    ].

build_tls_opts_user_alpn_overrides_derivation_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    UserOpts = [{alpn_preferred_protocols, [~"http/1.1"]}],
    Result = roadrunner_transport:build_tls_opts([http1, http2], UserOpts),
    ?assertEqual(
        {alpn_preferred_protocols, [~"http/1.1"]},
        lists:keyfind(alpn_preferred_protocols, 1, Result)
    ).

%% =============================================================================
%% Negative ssl-side coverage. Happy paths are exercised by the gen_tcp
%% conn tests and the roadrunner_tls_tests integration test.
%% =============================================================================

listen_tls_with_no_cert_returns_error_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    %% No cert/key in opts — ssl:listen rejects before binding.
    ?assertMatch({error, _}, roadrunner_transport:listen_tls(0, [])).

accept_returns_tls_socket_before_handshake_test() ->
    %% `accept/1` hands a TLS socket back pre-handshake: the peer is
    %% already known, and the handshake is the new owner's job.
    {ok, _} = application:ensure_all_started(ssl),
    ServerOpts = roadrunner_test_certs:server_opts(),
    {ok, LSocket} = roadrunner_transport:listen_tls(
        0, ServerOpts ++ [binary, {active, false}, {reuseaddr, true}]
    ),
    {ok, Port} = roadrunner_transport:port(LSocket),
    {ok, Client} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
    ),
    {ok, {ssl, _} = Pre} = roadrunner_transport:accept(LSocket),
    ?assertMatch({ok, {{127, 0, 0, 1}, _}}, roadrunner_transport:peername(Pre)),
    roadrunner_transport:close(Pre),
    roadrunner_transport:close(LSocket),
    %% A closed listen socket is the listener going away: bare `closed`.
    ?assertEqual({error, closed}, roadrunner_transport:accept(LSocket)),
    gen_tcp:close(Client).

handshake_failure_returns_tagged_error_test() ->
    %% Set up a TLS listener, connect to it via plain TCP, send non-TLS
    %% bytes — `handshake/2` on the accepted socket fails, and the error
    %% comes back tagged as this connection's, distinct from the listen
    %% socket's own `closed`.
    {ok, _} = application:ensure_all_started(ssl),
    ServerOpts = roadrunner_test_certs:server_opts(),
    {ok, LSocket} = roadrunner_transport:listen_tls(
        0, ServerOpts ++ [binary, {active, false}, {reuseaddr, true}]
    ),
    {ok, Port} = roadrunner_transport:port(LSocket),
    Self = self(),
    spawn(fun() ->
        {ok, Pre} = roadrunner_transport:accept(LSocket),
        Self ! {handshake_result, roadrunner_transport:handshake(Pre, 5000)}
    end),
    {ok, Client} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
    ),
    %% Plain HTTP bytes can't form a TLS hello.
    ok = gen_tcp:send(Client, ~"GET / HTTP/1.1\r\n\r\n"),
    Result =
        receive
            {handshake_result, R} -> R
        after 5000 -> error(handshake_timeout)
        end,
    ?assertMatch({error, {handshake, _}}, Result),
    roadrunner_transport:close(LSocket),
    gen_tcp:close(Client).

handshake_times_out_on_silent_client_test() ->
    %% A client that connects and never sends a ClientHello must not
    %% park its owner forever: the bound turns it into a tagged
    %% `{handshake, timeout}` error, and the parked connection is closed
    %% so the peer sees the socket go away.
    {ok, _} = application:ensure_all_started(ssl),
    ServerOpts = roadrunner_test_certs:server_opts(),
    {ok, LSocket} = roadrunner_transport:listen_tls(
        0, ServerOpts ++ [binary, {active, false}, {reuseaddr, true}]
    ),
    {ok, Port} = roadrunner_transport:port(LSocket),
    Self = self(),
    spawn(fun() ->
        {ok, Pre} = roadrunner_transport:accept(LSocket),
        Self ! {handshake_result, roadrunner_transport:handshake(Pre, 200)}
    end),
    {ok, Silent} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
    ),
    Result =
        receive
            {handshake_result, R} -> R
        after 5000 -> error(handshake_timeout)
        end,
    ?assertEqual({error, {handshake, timeout}}, Result),
    ?assertEqual({error, closed}, gen_tcp:recv(Silent, 0, 5000)),
    roadrunner_transport:close(LSocket),
    gen_tcp:close(Silent).

handshake_passes_plain_and_fake_sockets_through_test() ->
    %% No handshake to run on plain TCP or the test transport: the socket
    %% comes back unchanged.
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, {gen_tcp, _} = Sock} = roadrunner_transport:accept({gen_tcp, LSock}),
    ?assertEqual({ok, Sock}, roadrunner_transport:handshake(Sock, 5000)),
    ?assertEqual({ok, {fake, self()}}, roadrunner_transport:handshake({fake, self()}, 5000)),
    roadrunner_transport:close(Sock),
    gen_tcp:close(Client),
    gen_tcp:close(LSock).

port_on_closed_ssl_socket_returns_error_test() ->
    {ok, _} = application:ensure_all_started(ssl),
    ServerOpts = roadrunner_test_certs:server_opts(),
    {ok, S} = roadrunner_transport:listen_tls(
        0, ServerOpts ++ [binary, {active, false}, {reuseaddr, true}]
    ),
    roadrunner_transport:close(S),
    ?assertMatch({error, _}, roadrunner_transport:port(S)).

%% =============================================================================
%% close_sent/1: a socket gone when it returns.
%% =============================================================================

close_sent_drops_what_the_emulator_timeout_leaves_test_() ->
    %% The emulator's own `send_timeout` runs on a send only, so the close
    %% ends the wait for a client that takes nothing, and drops the rest:
    %% the client then finds the connection ended before the last byte.
    {timeout, 30, fun() ->
        Size = 40_000_000,
        {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {send_timeout, 100}]),
        {ok, Port} = inet:port(LSock),
        {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
        {ok, Sock} = roadrunner_transport:accept({gen_tcp, LSock}),
        _ = roadrunner_transport:send(Sock, binary:copy(~"x", Size)),
        ok = roadrunner_transport:close_sent(Sock, wait),
        ?assert(received_until_closed(Client) < Size),
        %% Closed already: nothing left to wait for.
        ok = roadrunner_transport:close_sent(Sock, wait),
        gen_tcp:close(Client),
        gen_tcp:close(LSock)
    end}.

emulator_send_timeout_is_the_sockets_own_test() ->
    {ok, LSock} = gen_tcp:listen(0, [{send_timeout, 100}]),
    ?assertEqual(100, roadrunner_transport:emulator_send_timeout({gen_tcp, LSock})),
    ok = gen_tcp:close(LSock),
    ?assertEqual(infinity, roadrunner_transport:emulator_send_timeout({gen_tcp, LSock})).

received_until_closed(Sock) ->
    case gen_tcp:recv(Sock, 0) of
        {ok, Data} -> byte_size(Data) + received_until_closed(Sock);
        {error, _ClosedOrReset} -> 0
    end.

%% =============================================================================
%% await_closed/2: the socket of a failed handshake, gone when it returns.
%% =============================================================================

await_closed_waits_for_a_client_that_sent_little_test_() ->
    {timeout, 30, fun() ->
        {Client, Sock} = pair(),
        ok = came(Sock, Client, ~"hello"),
        {Pid, Mon} = awaits_closed(Sock),
        %% Both looks are over, and only the client ends the wait.
        ok = looks(Pid),
        ok = looks(Pid),
        ok = gen_tcp:close(Client),
        ok = ended(Pid, Mon)
    end}.

await_closed_closes_a_client_that_sent_much_test_() ->
    %% The most of it is read only after the first look. The client stays.
    {timeout, 30, fun() ->
        {Client, Sock} = pair(),
        ok = came(Sock, Client, ~"hello"),
        {Pid, Mon} = awaits_closed(Sock),
        ok = looks(Pid),
        true = erlang:suspend_process(Pid),
        ok = came(Sock, Client, binary:copy(~"x", 16_384)),
        true = erlang:resume_process(Pid),
        ok = ended(Pid, Mon),
        ?assertEqual({error, closed}, gen_tcp:recv(Client, 0, 5000)),
        ok = gen_tcp:close(Client)
    end}.

await_closed_closes_a_socket_left_open_test() ->
    {ok, LSock} = gen_tcp:listen(0, []),
    ok = roadrunner_transport:await_closed({gen_tcp, LSock}, 0),
    ?assertMatch({error, _}, inet:port(LSock)).

await_closed_when_the_tcp_socket_is_not_known_test_() ->
    %% Then `ssl` closes it: here as the client is gone.
    {timeout, 30, fun() ->
        {Listen, Client, {ssl, S} = Socket} = tls_pair(),
        ok = gen_tcp:send(Client, ~"GET / HTTP/1.1\r\n\r\n"),
        {error, {handshake, _}} = roadrunner_transport:handshake(Socket, 5000),
        ok = gen_tcp:close(Client),
        ok = roadrunner_transport:await_closed({ssl, setelement(2, S, elsewhere)}, infinity),
        ok = roadrunner_transport:close(Listen)
    end}.

tcp_socket_of_an_accepted_tls_connection_test() ->
    {Listen, Client, Socket} = tls_pair(),
    ?assertEqual(
        inet:sockname(Client), inet:peername(roadrunner_transport:tcp_socket(Socket))
    ),
    ok = gen_tcp:close(Client),
    ok = roadrunner_transport:close(Listen).

tcp_socket_by_otp_release_test() ->
    %% As `ssl` keeps it from OTP 28 on, on both backends, and before.
    {ok, Port} = gen_tcp:listen(0, [{inet_backend, inet}]),
    Socket = {'$inet', gen_tcp_socket, {self(), socket}},
    _ = [
        begin
            ?assertEqual(Tcp, tcp_socket({sslsocket, Tcp, self(), self()})),
            ?assertEqual(
                Tcp, tcp_socket({sslsocket, {gen_tcp, Tcp, tls_gen_connection, []}, [self()]})
            )
        end
     || Tcp <- [Port, Socket]
    ],
    ok = gen_tcp:close(Port),
    [
        ?assertEqual(undefined, tcp_socket(Other))
     || Other <- [{sslsocket, self(), Socket}, #{tcp => Socket}, self()]
    ].

tcp_socket(SslSocket) ->
    roadrunner_transport:tcp_socket({ssl, SslSocket}).

%% =============================================================================
%% What has arrived and was not read
%% =============================================================================

take_arrived_reads_no_more_than_so_often_test() ->
    %% A peer that sends without a pause would keep the reader there for ever. One read gives
    %% ten bytes here at most, and all of them have come once the first one can be read.
    {Client, S} = pair(),
    Sock = {gen_tcp, S},
    ok = inet:setopts(S, [{active, false}, {buffer, 10}]),
    ok = gen_tcp:send(Client, binary:copy(~"x", 1000)),
    {ok, ~"x"} = gen_tcp:recv(S, 1, 5000),
    {First, open} = roadrunner_transport:take_arrived(Sock),
    {Second, open} = roadrunner_transport:take_arrived(Sock),
    ?assert(byte_size(First) > 0),
    ?assert(byte_size(Second) > 0),
    ?assert(byte_size(First) + byte_size(Second) < 999),
    ok = gen_tcp:close(S),
    ok = gen_tcp:close(Client).

%% A client and the server's end of its connection, which this process owns.
pair() ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, true}]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, Sock} = gen_tcp:accept(LSock),
    ok = gen_tcp:close(LSock),
    {Client, Sock}.

%% The same over TLS, before the handshake.
tls_pair() ->
    tls_pair([]).

tls_pair(TlsOpts) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, Listen} = roadrunner_transport:listen_tls(
        0, TlsOpts ++ roadrunner_test_certs:server_opts()
    ),
    {ok, Port} = roadrunner_transport:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, Socket} = roadrunner_transport:accept(Listen),
    {Listen, Client, Socket}.

%% The client sends `Data`, and all of it is read from the server's end.
came(Sock, Client, Data) ->
    ok = gen_tcp:send(Client, Data),
    came(Sock, byte_size(Data)).

came(_Sock, 0) ->
    ok;
came(Sock, Left) ->
    receive
        {tcp, Sock, Data} -> came(Sock, Left - byte_size(Data))
    end.

awaits_closed(Sock) ->
    {Pid, Mon} = spawn_monitor(fun() ->
        receive
            go -> ok = roadrunner_transport:await_closed({gen_tcp, Sock}, infinity)
        end
    end),
    {module, _} = code:ensure_loaded(roadrunner_transport),
    1 = erlang:trace_pattern({roadrunner_transport, recv_count, 1}, true, [local]),
    1 = erlang:trace(Pid, true, [call]),
    Pid ! go,
    {Pid, Mon}.

%% Once more, at how much the client sent.
looks(Pid) ->
    receive
        {trace, Pid, call, {roadrunner_transport, recv_count, _}} -> ok
    end.

ended(Pid, Mon) ->
    receive
        {'DOWN', Mon, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    end.

%% =============================================================================
%% Fake transport — message-driven test backend.
%% =============================================================================

a_send_that_timed_out_reads_as_closed_on_the_socket_backend_test() ->
    %% Both backends close the socket when a send waited `send_timeout`, but
    %% only `inet` says so with a message of its own, and only from Erlang 29
    %% on. Callers that ignore the result of a send wait for that message.
    {ok, LSock} = gen_tcp:listen(0, [
        {inet_backend, socket},
        binary,
        {active, false},
        {send_timeout, 50},
        {send_timeout_close, true}
    ]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, Sock} = gen_tcp:accept(LSock, 1000),
    %% Far more than both kernel buffers hold for a client that reads nothing.
    Data = binary:copy(~"x", 32 * 1024 * 1024),
    %% One message, though the socket has sent one already.
    self() ! {tcp_closed, Sock},
    ?assertEqual({error, timeout}, roadrunner_transport:send({gen_tcp, Sock}, Data)),
    Told = fun() ->
        receive
            {tcp_closed, Sock} -> true
        after 0 -> false
        end
    end,
    ?assert(Told()),
    ?assertNot(Told()),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(LSock).

fake_send_forwards_to_owner_test() ->
    Sock = {fake, self()},
    ok = roadrunner_transport:send(Sock, [~"hello ", ~"world"]),
    receive
        {roadrunner_fake_send, From, Data} ->
            ?assertEqual(self(), From),
            ?assertEqual(~"hello world", iolist_to_binary(Data))
    after 1000 -> error(no_send_message)
    end.

fake_recv_blocks_for_reply_test() ->
    Sock = {fake, self()},
    Self = self(),
    spawn(fun() ->
        Result = roadrunner_transport:recv(Sock, 0, 100),
        Self ! {recv_returned, Result}
    end),
    receive
        {roadrunner_fake_recv, ConnPid, _Len, _Timeout} ->
            ConnPid ! {roadrunner_fake_recv_reply, {ok, ~"data"}}
    after 1000 -> error(no_recv_message)
    end,
    receive
        {recv_returned, R} -> ?assertEqual({ok, ~"data"}, R)
    after 1000 -> error(no_recv_return)
    end.

fake_close_forwards_to_owner_test() ->
    Sock = {fake, self()},
    ok = roadrunner_transport:close(Sock),
    receive
        {roadrunner_fake_close, From} -> ?assertEqual(self(), From)
    after 1000 -> error(no_close_message)
    end.

fake_peername_returns_stub_test() ->
    ?assertEqual({ok, {{127, 0, 0, 1}, 0}}, roadrunner_transport:peername({fake, self()})).

%% =============================================================================
%% negotiated_alpn/1 — ALPN protocol probe used by the conn dispatch
%% to fork between HTTP/1.1 and HTTP/2.
%% =============================================================================

negotiated_alpn_on_fake_returns_undefined_test() ->
    %% Fake transport never has TLS — no ALPN to negotiate.
    ?assertEqual(undefined, roadrunner_transport:negotiated_alpn({fake, self()})).

negotiated_alpn_on_gen_tcp_returns_undefined_test() ->
    %% Plain TCP transport — no ALPN concept.
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    ?assertEqual(undefined, roadrunner_transport:negotiated_alpn({gen_tcp, LSock})),
    ok = gen_tcp:close(LSock).

%% =============================================================================
%% setopts/2 + messages/1 — active-mode foundation. Real gen_tcp / ssl
%% paths are exercised via the listener integration tests; the fake-
%% transport coverage and the static atom triples are unit-tested here.
%% =============================================================================

fake_setopts_forwards_to_owner_test() ->
    Sock = {fake, self()},
    ok = roadrunner_transport:setopts(Sock, [{active, once}]),
    receive
        {roadrunner_fake_setopts, ConnPid, Opts} ->
            ?assertEqual(self(), ConnPid),
            ?assertEqual([{active, once}], Opts)
    after 1000 -> error(no_setopts_message)
    end.

setopts_on_real_gen_tcp_socket_test() ->
    %% Loopback listen + connect so we have a real gen_tcp socket pair
    %% to exercise the inet:setopts path. Validates the wrapper actually
    %% reaches inet, not just that it compiles.
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {ok, Accepted} = gen_tcp:accept(LSock),
    Sock = {gen_tcp, Accepted},
    ?assertEqual(ok, roadrunner_transport:setopts(Sock, [{active, once}])),
    %% Round-trip: send from client, recv as info event because we just
    %% armed once-mode.
    ok = gen_tcp:send(Client, ~"x"),
    receive
        {tcp, Accepted, ~"x"} -> ok
    after 1000 -> error(no_active_data_event)
    end,
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(Accepted),
    ok = gen_tcp:close(LSock).

messages_returns_per_transport_atom_triples_test() ->
    ?assertEqual({tcp, tcp_closed, tcp_error}, roadrunner_transport:messages({gen_tcp, dummy})),
    ?assertEqual({ssl, ssl_closed, ssl_error}, roadrunner_transport:messages({ssl, dummy})),
    ?assertEqual(
        {roadrunner_fake_data, roadrunner_fake_closed, roadrunner_fake_error},
        roadrunner_transport:messages({fake, self()})
    ).

passive_message_returns_per_transport_tag_test() ->
    ?assertEqual(tcp_passive, roadrunner_transport:passive_message({gen_tcp, dummy})),
    ?assertEqual(ssl_passive, roadrunner_transport:passive_message({ssl, dummy})),
    ?assertEqual(roadrunner_fake_passive, roadrunner_transport:passive_message({fake, self()})).

setopts_on_real_ssl_socket_test() ->
    %% Drive the `ssl:setopts` branch through a real handshake so the
    %% wrapper is exercised end-to-end, not just typechecked.
    {ok, _} = application:ensure_all_started(ssl),
    ServerOpts =
        roadrunner_test_certs:server_opts() ++
            [binary, {active, false}, {reuseaddr, true}],
    {ok, LSock} = ssl:listen(0, ServerOpts),
    {ok, {_, Port}} = ssl:sockname(LSock),
    Self = self(),
    Acceptor = spawn_link(fun() ->
        {ok, Pre} = ssl:transport_accept(LSock),
        {ok, ServerSock} = ssl:handshake(Pre),
        %% Hand the server socket's controller over to the test process
        %% so active-mode messages land in our mailbox.
        ok = ssl:controlling_process(ServerSock, Self),
        Self ! {server_sock, ServerSock},
        receive
            stop -> ssl:close(ServerSock)
        end
    end),
    ClientOpts =
        [{verify, verify_none} | roadrunner_test_certs:client_opts()] ++
            [binary, {active, false}],
    {ok, ClientSock} = ssl:connect({127, 0, 0, 1}, Port, ClientOpts, 5000),
    ServerSock =
        receive
            {server_sock, S} -> S
        after 5000 -> error(no_handshake)
        end,
    try
        ?assertEqual(
            ok,
            roadrunner_transport:setopts({ssl, ServerSock}, [{active, once}])
        ),
        ok = ssl:send(ClientSock, ~"y"),
        receive
            {ssl, ServerSock, ~"y"} -> ok
        after 1000 -> error(no_active_data_event)
        end
    after
        Acceptor ! stop,
        ssl:close(ClientSock),
        ssl:close(LSock)
    end.

%% =============================================================================
%% sendfile/5 — gen_tcp covered via roadrunner_static integration tests; the
%% remaining variants (fake, ssl) and error branches need direct coverage.
%% =============================================================================

sendfile_via_fake_forwards_slice_test() ->
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, ~"abcdefghij"),
    try
        ok = roadrunner_transport:sendfile({fake, self()}, ~"head ", Path, 2, 5),
        [
            receive
                {roadrunner_fake_send, From, Data} ->
                    ?assertEqual(self(), From),
                    ?assertEqual(Expected, iolist_to_binary(Data))
            after 1000 -> error(no_send_message)
            end
         || Expected <- [~"head ", ~"cdefg"]
        ]
    after
        file:delete(Path)
    end.

sendfile_result_full_send_returns_ok_test() ->
    ?assertEqual(ok, roadrunner_transport:sendfile_result(100, {ok, 100})).

sendfile_result_short_write_returns_error_test() ->
    %% `file:sendfile/5` returning fewer bytes than requested means the
    %% wire is mid-framing — the client has the Content-Length header
    %% but only part of the body. The classifier flips this to
    %% `{error, short_write}` so the caller can close the conn.
    ?assertEqual(
        {error, short_write},
        roadrunner_transport:sendfile_result(100, {ok, 50})
    ).

sendfile_result_propagates_error_test() ->
    %% Raw errors from `file:sendfile/5` pass through unchanged.
    ?assertEqual(
        {error, closed},
        roadrunner_transport:sendfile_result(100, {error, closed})
    ).

sendfile_missing_file_sends_nothing_test_() ->
    {spawn, fun() ->
        ?assertEqual(
            {unread, enoent},
            roadrunner_transport:sendfile(
                {fake, self()}, ~"head ", "/no/such/path/roadrunner_xx", 0, 1
            )
        ),
        ?assertEqual([], sent())
    end}.

sendfile_via_ssl_streams_through_chunked_fallback_test() ->
    %% TLS hides the kernel sendfile path, so roadrunner_transport falls
    %% back to a positioned read + ssl:send loop. Drive a >64 KiB file
    %% so the loop iterates more than once.
    {ok, _} = application:ensure_all_started(ssl),
    Path = tmp_path(?FUNCTION_NAME),
    Payload = binary:copy(<<"x">>, 96 * 1024),
    ok = file:write_file(Path, Payload),
    try
        ServerOpts =
            roadrunner_test_certs:server_opts() ++
                [binary, {active, false}, {reuseaddr, true}],
        {ok, LSock} = ssl:listen(0, ServerOpts),
        {ok, {_, Port}} = ssl:sockname(LSock),
        Self = self(),
        spawn_link(fun() ->
            {ok, Pre} = ssl:transport_accept(LSock),
            {ok, ServerSock} = ssl:handshake(Pre),
            Got = read_all_ssl(ServerSock, <<>>),
            Self ! {got, Got},
            ssl:close(ServerSock)
        end),
        ClientOpts =
            [{verify, verify_none} | roadrunner_test_certs:client_opts()] ++
                [binary, {active, false}],
        {ok, ClientSock} = ssl:connect({127, 0, 0, 1}, Port, ClientOpts, 5000),
        try
            ok = roadrunner_transport:sendfile(
                {ssl, ClientSock}, ~"", Path, 0, byte_size(Payload)
            )
        after
            ssl:close(ClientSock),
            ssl:close(LSock)
        end,
        receive
            {got, Received} -> ?assertEqual(Payload, Received)
        after 5000 -> error(no_payload)
        end
    after
        file:delete(Path)
    end.

sendfile_via_closed_gen_tcp_returns_error_test() ->
    %% The write of the head fails already.
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, ~"hello"),
    try
        {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        spawn(fun() -> _ = gen_tcp:accept(LSock) end),
        timer:sleep(50),
        {ok, Sock} = gen_tcp:connect(
            {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
        ),
        ok = gen_tcp:close(Sock),
        ?assertMatch({error, _}, roadrunner_transport:sendfile({gen_tcp, Sock}, ~"", Path, 0, 5)),
        gen_tcp:close(LSock)
    after
        file:delete(Path)
    end.

sendfile_via_ssl_send_error_returns_error_test() ->
    %% Covers the SendFun-error branch in `sendfile_chunked_loop`: the peer
    %% leaves once it has the head, and the file is more than the sockets
    %% hold, so a write of the file fails. The file is sparse.
    {ok, _} = application:ensure_all_started(ssl),
    Path = tmp_path(?FUNCTION_NAME),
    Size = 256 * 1024 * 1024,
    {ok, File} = file:open(Path, [write, raw, binary]),
    ok = file:pwrite(File, Size - 1, ~"x"),
    ok = file:close(File),
    try
        ServerOpts =
            roadrunner_test_certs:server_opts() ++
                [binary, {active, false}, {reuseaddr, true}],
        {ok, LSock} = ssl:listen(0, ServerOpts),
        {ok, {_, Port}} = ssl:sockname(LSock),
        Peer = spawn_monitor(fun() ->
            {ok, Pre} = ssl:transport_accept(LSock),
            {ok, ServerSock} = ssl:handshake(Pre),
            {ok, ~"head"} = ssl:recv(ServerSock, 4),
            ssl:close(ServerSock)
        end),
        ClientOpts =
            [{verify, verify_none} | roadrunner_test_certs:client_opts()] ++
                [binary, {active, false}],
        {ok, ClientSock} = ssl:connect({127, 0, 0, 1}, Port, ClientOpts, 5000),
        ?assertMatch(
            {error, _},
            roadrunner_transport:sendfile({ssl, ClientSock}, ~"head", Path, 0, Size)
        ),
        {Pid, Ref} = Peer,
        %% It had the head: what failed is a write of the file.
        receive
            {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
        after 5000 -> error(peer_did_not_end)
        end,
        ssl:close(ClientSock),
        ssl:close(LSock)
    after
        file:delete(Path)
    end.

sendfile_via_ssl_with_length_past_eof_is_a_short_write_test() ->
    %% Covers the `eof` branch in `sendfile_chunked_loop`: caller asks
    %% for more bytes than the file holds, so the loop sends what's
    %% available and reports the short write, as plain TCP does.
    {ok, _} = application:ensure_all_started(ssl),
    Path = tmp_path(?FUNCTION_NAME),
    Payload = ~"only-three-and-some-bytes",
    ok = file:write_file(Path, Payload),
    try
        ServerOpts =
            roadrunner_test_certs:server_opts() ++
                [binary, {active, false}, {reuseaddr, true}],
        {ok, LSock} = ssl:listen(0, ServerOpts),
        {ok, {_, Port}} = ssl:sockname(LSock),
        Self = self(),
        spawn_link(fun() ->
            {ok, Pre} = ssl:transport_accept(LSock),
            {ok, ServerSock} = ssl:handshake(Pre),
            Got = read_all_ssl(ServerSock, <<>>),
            Self ! {got, Got},
            ssl:close(ServerSock)
        end),
        ClientOpts =
            [{verify, verify_none} | roadrunner_test_certs:client_opts()] ++
                [binary, {active, false}],
        {ok, ClientSock} = ssl:connect({127, 0, 0, 1}, Port, ClientOpts, 5000),
        try
            {error, short_write} = roadrunner_transport:sendfile(
                {ssl, ClientSock}, ~"", Path, 0, byte_size(Payload) + 1024
            )
        after
            ssl:close(ClientSock),
            ssl:close(LSock)
        end,
        receive
            {got, Received} -> ?assertEqual(Payload, Received)
        after 5000 -> error(no_payload)
        end
    after
        file:delete(Path)
    end.

sendfile_of_no_bytes_sends_nothing_test() ->
    %% The file holds bytes by now: a length of 0 is still 0 of them.
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, ~"grown"),
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {ok, Server} = gen_tcp:accept(LSock),
    ?assertEqual(ok, roadrunner_transport:sendfile({gen_tcp, Server}, ~"", Path, 0, 0)),
    ok = gen_tcp:close(Server),
    ?assertEqual({error, closed}, gen_tcp:recv(Client, 0, 5000)),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(LSock),
    ok = file:delete(Path).

%% =============================================================================
%% send_file/5
%% =============================================================================

send_file_sends_a_small_part_with_the_head_test_() ->
    %% The whole part in the write the head goes out in, up to 16 KB of it.
    {spawn, fun() ->
        Path = tmp_path(?FUNCTION_NAME),
        ok = file:write_file(Path, binary:copy(~"0123456789abcdef", 1025)),
        ?assertEqual(ok, send_file(Path, 14, 4)),
        ?assertEqual([~"head ef01"], sent()),
        ?assertEqual(ok, send_file(Path, 16, 16384)),
        ?assertEqual([<<"head ", (binary:copy(~"0123456789abcdef", 1024))/binary>>], sent()),
        ok = file:delete(Path)
    end}.

send_file_sends_a_large_part_behind_the_head_test_() ->
    {spawn, fun() ->
        Path = tmp_path(?FUNCTION_NAME),
        File = binary:copy(~"0123456789abcdef", 1025),
        ok = file:write_file(Path, File),
        ?assertEqual(ok, send_file(Path, 0, 16385)),
        ?assertEqual([~"head ", binary:part(File, 0, 16385)], sent()),
        ok = file:delete(Path)
    end}.

send_file_of_no_bytes_sends_the_head_test_() ->
    {spawn, fun() ->
        ?assertEqual(ok, send_file("/no/such/path/roadrunner_xx", 0, 0)),
        ?assertEqual([~"head "], sent())
    end}.

send_file_of_a_file_that_ends_early_test_() ->
    %% A small part is read before the head goes out, a large one behind it.
    {spawn, fun() ->
        Path = tmp_path(?FUNCTION_NAME),
        ok = file:write_file(Path, ~"abcdef"),
        ?assertEqual({unread, short_read}, send_file(Path, 4, 10)),
        ?assertEqual({unread, short_read}, send_file(Path, 6, 10)),
        ok = file:delete(Path),
        ?assertEqual({unread, enoent}, send_file(Path, 0, 10)),
        ?assertEqual({unread, enoent}, send_file(Path, 0, 16385)),
        ?assertEqual([], sent())
    end}.

send_file_to_a_closed_socket_test() ->
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, binary:copy(~"x", 16385)),
    {ok, LSock} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, []),
    ok = gen_tcp:close(Sock),
    ?assertEqual(
        [{error, closed}, {error, closed}],
        [
            roadrunner_transport:send_file({gen_tcp, Sock}, ~"head ", Path, 0, Length)
         || Length <- [1, 16385]
        ]
    ),
    ok = gen_tcp:close(LSock),
    ok = file:delete(Path).

small_part_test() ->
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, binary:copy(~"0123456789abcdef", 1025)),
    ?assertEqual({ok, ~"ef01"}, roadrunner_transport:small_part(Path, 14, 4)),
    ?assertEqual(
        {ok, binary:copy(~"0123456789abcdef", 1024)},
        roadrunner_transport:small_part(Path, 16, 16384)
    ),
    ?assertEqual(large, roadrunner_transport:small_part(Path, 0, 16385)),
    %% A file that ends within the part, and one that ends before it.
    ?assertEqual({error, short_read}, roadrunner_transport:small_part(Path, 16390, 20)),
    ?assertEqual({error, short_read}, roadrunner_transport:small_part(Path, 20000, 1)),
    ok = file:delete(Path),
    ?assertEqual({error, enoent}, roadrunner_transport:small_part(Path, 0, 1)),
    ?assertEqual({ok, ~""}, roadrunner_transport:small_part(Path, 0, 0)).

small_part_of_a_fresh_file_test() ->
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, ~"0123456789"),
    Part = fun(Offset, Length) ->
        roadrunner_transport:small_part({fresh, Path}, Offset, Length)
    end,
    ?assertEqual({ok, ~"0123456789"}, Part(0, 10)),
    %% One that has grown since; one that has shrunk; and a part that is not
    %% all of it.
    ?assertEqual({ok, ~"012345678"}, Part(0, 9)),
    ?assertEqual({error, short_read}, Part(0, 11)),
    ?assertEqual({ok, ~"45"}, Part(4, 2)),
    %% What it has grown by is not held on to.
    Grown = binary:copy(~"0123456789", 100),
    ok = file:write_file(Path, Grown),
    {ok, Cut} = Part(0, 999),
    ?assertEqual(binary:part(Grown, 0, 999), Cut),
    ?assertEqual(999, binary:referenced_byte_size(Cut)),
    ok = file:write_file(Path, ~""),
    ?assertEqual({error, short_read}, Part(0, 10)),
    ok = file:delete(Path),
    ?assertEqual({error, enoent}, Part(0, 10)),
    ?assertEqual({ok, ~""}, Part(0, 0)),
    ?assertEqual(large, Part(0, 16385)).

open_at_test() ->
    Path = tmp_path(?FUNCTION_NAME),
    ok = file:write_file(Path, ~"0123456789"),
    %% A step on the file is only taken when there is somewhere to go.
    ?assertEqual({~"0123", []}, read_at(Path, 0)),
    ?assertMatch({~"4567", [[_, 4]]}, read_at(Path, 4)),
    [
        ?assertMatch({~"4567", _}, read_at(Source, 4))
     || Source <- [{fresh, Path}, {cached, Path, ~"0123456789"}]
    ],
    ok = file:delete(Path),
    ?assertEqual({error, enoent}, roadrunner_transport:open_at(Path, 0)).

%% What is read of a file opened at `Offset`, with the arguments of each
%% `file:position/2` it took.
read_at(Path, Offset) ->
    _ = erlang:trace_pattern({file, position, 2}, true, []),
    Tracer = spawn_link(fun() -> calls([]) end),
    1 = erlang:trace(self(), true, [call, {tracer, Tracer}]),
    {ok, File} = roadrunner_transport:open_at(Path, Offset),
    1 = erlang:trace(self(), false, [call]),
    _ = erlang:trace_pattern({file, position, 2}, false, []),
    Delivered = erlang:trace_delivered(self()),
    receive
        {trace_delivered, _, Delivered} -> ok
    end,
    Tracer ! {self(), calls},
    Calls =
        receive
            {Tracer, Got} -> Got
        end,
    {ok, Read} = file:read(File, 4),
    ok = file:close(File),
    {Read, Calls}.

calls(Calls) ->
    receive
        {trace, _Pid, call, {file, position, Args}} -> calls([Args | Calls]);
        {From, calls} -> From ! {self(), lists:reverse(Calls)}
    end.

send_file(Path, Offset, Length) ->
    roadrunner_transport:send_file({fake, self()}, ~"head ", Path, Offset, Length).

%% What this process sent itself through the fake socket, write by write.
sent() ->
    receive
        {roadrunner_fake_send, _From, Data} -> [iolist_to_binary(Data) | sent()]
    after 0 -> []
    end.

tmp_path(Suffix) ->
    filename:join(
        "/tmp",
        "roadrunner_sendfile_test_" ++ atom_to_list(Suffix) ++ "_" ++
            integer_to_list(erlang:unique_integer([positive]))
    ).

read_all_ssl(Sock, Acc) ->
    case ssl:recv(Sock, 0, 2000) of
        {ok, Data} -> read_all_ssl(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

fake_controlling_process_is_noop_test() ->
    ?assertEqual(ok, roadrunner_transport:controlling_process({fake, self()}, self())).

%% End-to-end: drive roadrunner_conn with a fake socket and assert the
%% wire response, no listener / acceptor / port involved. Uses passive
%% recv (the default loop path) — the sink replies to one
%% `roadrunner_fake_recv` with the request bytes.
fake_conn_drives_handler_without_sockets_test() ->
    Self = self(),
    {ok, ConnPid} = roadrunner_conn:start(
        {fake, Self}, fake_proto_opts(roadrunner_test_handler)
    ),
    ConnPid ! shoot,
    %% The conn waits for a request's first byte in active mode, so it
    %% arms the socket and the request arrives as a data message.
    receive
        {roadrunner_fake_setopts, ConnPid, _Opts} ->
            ConnPid !
                {roadrunner_fake_data, fake, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"}
    after 1000 -> error(no_arm_for_request)
    end,
    Reply =
        receive
            {roadrunner_fake_send, ConnPid, Data} -> iolist_to_binary(Data)
        after 1000 -> error(no_send)
        end,
    ?assertMatch(<<"HTTP/1.1 201 Created", _/binary>>, Reply),
    %% roadrunner_test_handler sets `Connection: close`, so the conn closes.
    receive
        {roadrunner_fake_close, ConnPid} -> ok
    after 1000 -> error(no_close)
    end.

fake_proto_opts(Handler) ->
    roadrunner_test_proto_opts:new(#{
        dispatch => {handler, Handler, fun Handler:handle/1, undefined},
        middlewares => [],
        max_content_length => 10485760,
        request_timeout => 5000,
        keep_alive_timeout => 5000,
        max_keep_alive_requests => 100,
        max_clients => 10,
        max_concurrent_requests => infinity,
        client_counter => counters:new(1, [write_concurrency]),
        requests_counter => atomics:new(1, [{signed, false}]),
        rejected_counter => atomics:new(1, [{signed, false}]),
        min_bytes_per_second => 0,
        body_buffering => auto,
        proxy_protocol => false,
        handler_spawn_opts => [{fullsweep_after, 0}],
        tls_handshake_timeout => 5000
    }).

listen_drops_where_nobody_tells_test() ->
    {ok, LSocket} = gen_tcp:listen(0, []),
    ?assertEqual(
        undefined, roadrunner_transport:listen_drops({gen_tcp, LSocket}, {unix, darwin})
    ),
    ok = gen_tcp:close(LSocket),
    ?assertEqual(undefined, roadrunner_transport:listen_drops({gen_tcp, LSocket}, {unix, linux})),
    ?assertEqual(undefined, roadrunner_transport:listen_drops({fake, self()}, {unix, linux})).

%% =============================================================================
%% What comes back from `ssl`
%% =============================================================================

ssl_call_test_() ->
    Opts = [
        {cert, ~"a certificate"}, {key, {'PrivateKeyInfo', ~"a key"}}, {password, "a password"}
    ],
    Start = fun(Given) -> [{erlang, spawn_opt, [proc_lib, init_p, [Given]], []}] end,
    Shown = [{cert, redacted}, {key, {'PrivateKeyInfo', redacted}}, {password, redacted}],
    [
        ?_assertEqual(
            {ok, {ssl, a_socket}}, roadrunner_transport:ssl_call(fun() -> {ok, a_socket} end)
        ),
        [
            ?_assertEqual({error, Expected}, roadrunner_transport:ssl_call(fun() -> Returned end))
         || {Expected, Returned} <- [
                {closed, {error, closed}},
                {
                    {tls_alert, {handshake_failure, "its text"}},
                    {error, {tls_alert, {handshake_failure, "its text"}}}
                },
                {{options, {certs_keys, Shown}}, {error, {options, {certs_keys, Opts}}}},
                %% An answer that its docs do not name.
                {
                    {{'EXIT', {system_limit, Start(Shown)}}, a_socket},
                    {{'EXIT', {system_limit, Start(Opts)}}, a_socket}
                }
            ]
        ],
        ?_assertError(
            {badmap, [Shown]}, roadrunner_transport:ssl_call(fun() -> error({badmap, [Opts]}) end)
        ),
        ?_assertExit(
            {noproc, {gen_server, call, [a_supervisor, redacted, redacted]}},
            roadrunner_transport:ssl_call(fun() ->
                exit({noproc, {gen_server, call, [a_supervisor, {start_child, Opts}, infinity]}})
            end)
        )
    ].

%% `ssl` stops at the client's first message with this option, for more options.
%% There are none, so the handshake ends there, and nothing of it is left.
a_handshake_that_waits_for_options_ends_test_() ->
    {timeout, 30, fun() ->
        {Listen, Client, Accepted} = tls_pair([{handshake, hello}]),
        {Receiver, Sender} = ssl_processes(Accepted),
        Monitors = [monitor(process, Pid) || Pid <- [Receiver, Sender]],
        ClientPid = spawn(fun() ->
            receive
                go -> ssl:connect(Client, [{verify, verify_none}], 5000)
            end
        end),
        ok = gen_tcp:controlling_process(Client, ClientPid),
        ClientPid ! go,
        ?assertEqual(
            {error, {handshake, {options, {handshake, hello}}}},
            roadrunner_transport:handshake(Accepted, 5000)
        ),
        ok = roadrunner_transport:await_closed(Accepted, 5000),
        [
            receive
                {'DOWN', Monitor, process, _, _} -> ok
            after 5000 -> error(still_there)
            end
         || Monitor <- Monitors
        ],
        ok = roadrunner_transport:close(Listen)
    end}.

%% `ssl` runs a connection in two processes. When the one that is asked ends
%% meanwhile, whoever asked goes on.
an_ended_process_of_ssl_closes_the_connection_test_() ->
    Asks = [
        {recv, {error, closed}, fun(Socket) -> roadrunner_transport:recv(Socket, 0, infinity) end},
        {send, {error, closed}, fun(Socket) -> roadrunner_transport:send(Socket, ~"x") end},
        {send_whole, {error, closed}, fun(Socket) ->
            roadrunner_transport:send(Socket, binary:copy(~"x", 1_000_000))
        end},
        {setopts, {error, closed}, fun(Socket) ->
            roadrunner_transport:setopts(Socket, [{active, once}])
        end},
        {shutdown, {error, closed}, fun(Socket) -> roadrunner_transport:shutdown(Socket, write) end},
        {controlling_process, {error, closed}, fun(Socket) ->
            roadrunner_transport:controlling_process(Socket, self())
        end},
        {peercert, {error, closed}, fun roadrunner_transport:peercert/1},
        {tls_info, {error, closed}, fun roadrunner_transport:tls_info/1},
        {negotiated_alpn, undefined, fun roadrunner_transport:negotiated_alpn/1},
        {emulator_send_timeout, infinity, fun roadrunner_transport:emulator_send_timeout/1},
        {refuse, ok, fun roadrunner_transport:refuse/1},
        {close_sent, ok, fun(Socket) -> roadrunner_transport:close_sent(Socket, no_wait) end},
        {close, ok, fun roadrunner_transport:close/1}
    ],
    [
        {
            atom_to_list(Name),
            {timeout, 30, fun() ->
                {Socket, End} = tls_connection(),
                {Receiver, Sender} = ssl_processes(Socket),
                Asked =
                    case lists:member(Name, [send, send_whole]) of
                        true -> Sender;
                        false -> Receiver
                    end,
                ok = end_when_asked(Asked),
                ?assertEqual(Expected, Ask(Socket)),
                %% Callers that ignore the answer wait for this message.
                ?assertEqual(
                    lists:member(Name, [send, send_whole, setopts]), told_that_it_closed(Socket)
                ),
                ok = End()
            end}
        }
     || {Name, Expected, Ask} <- Asks
    ].

%% Once, and no more.
told_that_it_closed({ssl, S}) ->
    receive
        {ssl_closed, S} ->
            receive
                {ssl_closed, S} -> twice
            after 0 -> true
            end
    after 0 -> false
    end.

%% The same in a handshake, which has failed then. The client says nothing, so
%% that it is still going on.
an_ended_process_of_ssl_fails_the_handshake_test_() ->
    Failed = fun(Result) ->
        ?assertMatch({error, {handshake, _}}, Result),
        ?assertEqual(nomatch, binary:match(term_to_binary(Result), ~"a key"))
    end,
    [
        {"of a socket that ssl accepted",
            {timeout, 30, fun() ->
                {Listen, Client, Accepted} = tls_pair(),
                {Receiver, _Sender} = ssl_processes(Accepted),
                ok = end_when_asked(Receiver),
                Failed(roadrunner_transport:handshake(Accepted, 5000)),
                ok = gen_tcp:close(Client),
                ok = roadrunner_transport:close(Listen)
            end}},
        {"of a TCP socket, as behind a balancer",
            {timeout, 30, fun() ->
                {ok, _} = application:ensure_all_started(ssl),
                {Client, Sock} = pair(),
                Self = self(),
                %% This process may own other connections still.
                Others = ssl_processes_for(Self),
                _ = spawn_link(fun() ->
                    sys:terminate(new_ssl_process_for(Self, Others), {for_a_reason, ~"a key"})
                end),
                Failed(
                    roadrunner_transport:handshake(
                        {gen_tcp, Sock}, roadrunner_test_certs:server_opts(), 5000
                    )
                ),
                ok = gen_tcp:close(Client)
            end}}
    ].

%% `ssl` monitors the process whose connection it runs.
ssl_processes_for(User) ->
    {monitored_by, Monitors} = process_info(User, monitored_by),
    [Pid || Pid <- Monitors, is_pid(Pid), runs_a_connection(Pid)].

new_ssl_process_for(User, Others) ->
    case ssl_processes_for(User) -- Others of
        [Pid] ->
            Pid;
        [] ->
            timer:sleep(1),
            new_ssl_process_for(User, Others)
    end.

runs_a_connection(Pid) ->
    case proc_lib:initial_call(Pid) of
        {ssl_gen_statem, _, _} -> true;
        _ -> false
    end.

%% The server's end of a TLS connection, which this process owns, and a fun
%% that ends the rest of it.
tls_connection() ->
    {Listen, Client, Accepted} = tls_pair(),
    ClientPid = spawn(fun() ->
        receive
            go -> {ok, _} = ssl:connect(Client, [{verify, verify_none}], 5000)
        end,
        receive
            stop -> ok
        end
    end),
    ok = gen_tcp:controlling_process(Client, ClientPid),
    ClientPid ! go,
    {ok, Socket} = roadrunner_transport:handshake(Accepted, 5000),
    {Socket, fun() ->
        ClientPid ! stop,
        roadrunner_transport:close(Listen)
    end}.

%% The one that receives and the one that sends, on OTP 27 in a list.
ssl_processes({ssl, S}) ->
    case element(3, S) of
        [Receiver, Sender] -> {Receiver, Sender};
        Receiver -> {Receiver, element(4, S)}
    end.

end_when_asked(Pid) ->
    ok = sys:suspend(Pid),
    _ = spawn_link(fun() ->
        ok = until_asked(Pid),
        sys:terminate(Pid, {for_a_reason, ~"a key"})
    end),
    ok.

until_asked(Pid) ->
    {messages, Messages} = process_info(Pid, messages),
    case lists:keymember('$gen_call', 1, Messages) of
        true ->
            ok;
        false ->
            timer:sleep(1),
            until_asked(Pid)
    end.
