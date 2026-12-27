-module(roadrunner_tls_handshake_SUITE).
-moduledoc """
The TLS handshake runs in the connection process, not the acceptor.

Drives a real `roadrunner_listener` over TLS with clients that never
complete a handshake, and checks the three things that follow from
where the handshake runs: a failed handshake is reported as an
`accept_error` and frees its `max_clients` slot once its connection is
closed, a silent peer is cut
off by `tls_handshake_timeout` without ever firing `accept`, and
parked peers do not stop other connections from being accepted. Also
checks that a client turned away at `max_clients` leaves nothing behind,
that only a TLS listener starts the `ssl` application, and how long a
client's handshake messages may be.

Lives as a CT suite so every case gets its own process and its own
listener, and a parked connection left by one case cannot leak into
the next.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    garbage_hello_reports_accept_error_and_releases_slot/1,
    refused_client_counts_until_it_is_closed/1,
    refused_client_behind_a_proxy_counts_until_it_is_closed/1,
    silent_peer_times_out_without_accept_telemetry/1,
    parked_handshakes_do_not_block_accepting/1,
    client_refused_at_max_clients_is_closed/1,
    tls_listener_starts_ssl/1,
    plain_listener_leaves_ssl_stopped/1,
    too_long_message_is_refused_at_its_start/1,
    client_hello_over_several_records/1,
    post_quantum_keys/1,
    long_client_certificate_chain/1,
    too_long_client_certificate_chain/1,
    long_client_certificate_chain_for_one_server_name/1
]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        garbage_hello_reports_accept_error_and_releases_slot,
        refused_client_counts_until_it_is_closed,
        refused_client_behind_a_proxy_counts_until_it_is_closed,
        silent_peer_times_out_without_accept_telemetry,
        parked_handshakes_do_not_block_accepting,
        client_refused_at_max_clients_is_closed,
        tls_listener_starts_ssl,
        plain_listener_leaves_ssl_stopped,
        too_long_message_is_refused_at_its_start,
        client_hello_over_several_records,
        post_quantum_keys,
        long_client_certificate_chain,
        too_long_client_certificate_chain,
        long_client_certificate_chain_for_one_server_name
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = {?MODULE, Case},
    ok = telemetry:attach_many(
        HandlerId,
        [[roadrunner, listener, accept], [roadrunner, listener, accept_error]],
        fun(Event, _Measure, Meta, _Cfg) -> Self ! {lists:last(Event), Meta} end,
        undefined
    ),
    [{handler_id, HandlerId} | Config].

end_per_testcase(_Case, Config) ->
    ok = telemetry:detach(?config(handler_id, Config)),
    ok = roadrunner_listener:stop(?MODULE).

garbage_hello_reports_accept_error_and_releases_slot(_Config) ->
    Port = start_listener(#{}),
    {ok, Noise} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    %% Plain HTTP bytes can't form a TLS hello: the conn's handshake fails.
    ok = gen_tcp:send(Noise, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    receive
        {accept_error, Meta} ->
            ?assertEqual(?MODULE, maps:get(listener_name, Meta)),
            ?assertMatch({handshake, _}, maps:get(reason, Meta))
    after 5000 ->
        error(no_handshake_accept_error)
    end,
    ok = gen_tcp:close(Noise),
    %% The slot the acceptor took for the noise connection is given back.
    ok = wait_for_active_clients(0),
    %% And the listener is none the worse for it.
    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, tls_get(Port, 5000)),
    ok.

refused_client_counts_until_it_is_closed(_Config) ->
    counts_until_it_is_closed(#{}, ~"").

refused_client_behind_a_proxy_counts_until_it_is_closed(_Config) ->
    %% There the connection starts as plain TCP.
    counts_until_it_is_closed(
        #{proxy_protocol => true}, ~"PROXY TCP4 192.0.2.1 192.0.2.2 1234 443\r\n"
    ).

%% The order the connection process takes: the wait for the socket returns,
%% then the slot is given back.
counts_until_it_is_closed(Opts, First) ->
    Port = start_listener(Opts),
    Calls = [{roadrunner_transport, await_closed, 2}, {roadrunner_conn, release_slot, 1}],
    _ = [{module, M} = code:ensure_loaded(M) || {M, _, _} <- Calls],
    _ = [1 = erlang:trace_pattern(C, [{'_', [], [{return_trace}]}], [local]) || C <- Calls],
    _ = erlang:trace(new_processes, true, [call]),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Client, [First, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"]),
    {ok, <<21, _/binary>>} = gen_tcp:recv(Client, 0, 5000),
    ok = gen_tcp:close(Client),
    ?assertMatch(
        [
            {call, {roadrunner_transport, await_closed, _}},
            {return_from, {roadrunner_transport, await_closed, 2}},
            {call, {roadrunner_conn, release_slot, _}},
            {return_from, {roadrunner_conn, release_slot, 1}}
        ],
        [traced() || _ <- lists:seq(1, 4)]
    ),
    _ = erlang:trace(new_processes, false, [call]),
    ok = wait_for_active_clients(0).

traced() ->
    receive
        {trace, _Conn, call, MFA} -> {call, MFA};
        {trace, _Conn, return_from, MFA, _Result} -> {return_from, MFA}
    end.

silent_peer_times_out_without_accept_telemetry(_Config) ->
    Port = start_listener(#{tls_handshake_timeout => 200}),
    {ok, Silent} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    receive
        {accept_error, Meta} ->
            ?assertEqual({handshake, timeout}, maps:get(reason, Meta))
    after 5000 ->
        error(no_handshake_timeout)
    end,
    %% The parked connection was closed, so the peer sees it go away ...
    ?assertEqual({error, closed}, gen_tcp:recv(Silent, 0, 5000)),
    ok = gen_tcp:close(Silent),
    ok = wait_for_active_clients(0),
    %% ... and nothing was ever accepted: `accept` pairs with a served peer.
    receive
        {accept, _} -> error(accept_fired_for_unhandshaken_peer)
    after 0 -> ok
    end.

parked_handshakes_do_not_block_accepting(_Config) ->
    %% One acceptor, three peers that never send a ClientHello. With the
    %% handshake in the acceptor each would park it for the whole
    %% `tls_handshake_timeout` and a real client would wait behind them;
    %% with the handshake in the connection process the acceptor is free
    %% the moment it has handed the socket over.
    Port = start_listener(#{num_acceptors => 1, tls_handshake_timeout => 10000}),
    Parked = [
        begin
            {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
            S
        end
     || _ <- lists:seq(1, 3)
    ],
    %% While parked, each conn is labelled as handshaking, so an operator
    %% can tell a silent-peer pile-up from conns that were never shot.
    ok = wait_for_labels({roadrunner_conn, tls_handshake, ?MODULE}, 3),
    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, tls_get(Port, 2000)),
    lists:foreach(fun gen_tcp:close/1, Parked).

client_refused_at_max_clients_is_closed(_Config) ->
    %% `ssl` has set up a connection of its own by the time the acceptor
    %% turns the client away, and does not close one whose handshake has not
    %% begun. The client must see it closed, after the TLS alerts `ssl` sends,
    %% and nothing of it may stay.
    Port = start_listener(#{max_clients => 1}),
    {ok, Served} = ssl:connect(
        {127, 0, 0, 1},
        Port,
        [{verify, verify_none} | roadrunner_test_certs:client_opts()] ++ [binary, {active, false}],
        5000
    ),
    receive
        {accept, _Meta} -> ok
    end,
    Before = supervisor:which_children(tls_connection_sup),
    {ok, Refused} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ?assertEqual({error, closed}, recv_after_alerts(Refused)),
    ?assertMatch(#{rejected := 1}, roadrunner_listener:info(?MODULE)),
    ok = wait_until(fun() -> supervisor:which_children(tls_connection_sup) -- Before =:= [] end),
    ok = gen_tcp:close(Refused),
    ok = ssl:close(Served).

%% A TLS alert is a record of type 21.
recv_after_alerts(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, <<21, _/binary>>} -> recv_after_alerts(Sock);
        Other -> Other
    end.

wait_until(Fun) ->
    case Fun() of
        true ->
            ok;
        false ->
            true = erlang:yield(),
            wait_until(Fun)
    end.

tls_listener_starts_ssl(_Config) ->
    %% `ssl` is not a start-up application of roadrunner's: a TLS listener
    %% brings it up itself.
    ok = application:stop(ssl),
    Port = start_listener(#{}),
    ?assert(lists:keymember(ssl, 1, application:which_applications())),
    ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, tls_get(Port, 5000)).

plain_listener_leaves_ssl_stopped(_Config) ->
    ok = application:stop(ssl),
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE, #{port => 0, routes => roadrunner_hello_handler}
    ),
    ?assertNot(lists:keymember(ssl, 1, application:which_applications())).

too_long_message_is_refused_at_its_start(_Config) ->
    %% The first bytes of a ClientHello announced as one byte over 16 KB: the
    %% listener does not wait for the rest of it, which would take until the
    %% handshake timeout, past this case's own. Behind a PROXY header too.
    [
        begin
            Port = start_listener(Extra#{tls_handshake_timeout => 60000}),
            {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
            ok = gen_tcp:send(S, [First, <<22, 3, 1, 100:16, 1, 16385:24, 3, 3, 0:94/unit:8>>]),
            ?assertEqual({error, closed}, recv_after_alerts(S)),
            receive
                {accept_error, #{reason := {handshake, {tls_alert, {handshake_failure, _}}}}} -> ok
            after 5000 -> error(no_handshake_accept_error)
            end,
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Extra, First} <- [
            {#{}, ~""},
            {#{proxy_protocol => true}, ~"PROXY TCP4 192.0.2.1 192.0.2.2 1111 443\r\n"}
        ]
    ],
    start_listener(#{}).

client_hello_over_several_records(_Config) ->
    %% A ClientHello made long by the protocols it offers: 12 KB are fine,
    %% 17 KB are too many, unless the listener's own `max_handshake_size`
    %% takes them.
    Offer = fun(N) ->
        Long = [<<I:16, 0:253/unit:8>> || I <- lists:seq(1, N)],
        [{alpn_advertised_protocols, Long ++ [~"http/1.1"]}]
    end,
    Port = start_listener(#{}),
    ?assertEqual(answered, request(Port, Offer(48))),
    ?assertEqual(refused, request(Port, Offer(68))),
    ok = roadrunner_listener:stop(?MODULE),
    Own = [{max_handshake_size, 20000} | roadrunner_test_certs:server_opts()],
    ?assertEqual(answered, request(start_listener(#{}, Own), Offer(68))).

post_quantum_keys(_Config) ->
    %% The largest key shares there are, where OTP and OpenSSL have them (OTP
    %% 28 and OpenSSL 3.5 on): a client sends its key for every group it names.
    Port = start_listener(#{}),
    Known = [G || G <- [secp384r1mlkem1024, x25519mlkem768], lists:member(G, ssl:groups())],
    ?assertEqual(answered, request(Port, [{supported_groups, Known ++ [x25519]}])),
    ok = roadrunner_listener:stop(?MODULE),
    Own = [{supported_groups, Known ++ [x25519]} | roadrunner_test_certs:server_opts()],
    [
        ?assertEqual(answered, request(Port1, [{supported_groups, [G]}]))
     || Port1 <- [start_listener(#{}, Own)], G <- Known
    ].

long_client_certificate_chain(_Config) ->
    %% Seven certificates of 5 KB: longer than any other message may be.
    {Server, Client} = roadrunner_test_certs:chained(6, 5000),
    Port = start_listener(#{}, [{verify, verify_peer}, {fail_if_no_peer_cert, true} | Server]),
    [?assertEqual(answered, request(Port, [V | Client])) || V <- versions()].

too_long_client_certificate_chain(_Config) ->
    %% 112 KB are over what a listener takes that asks for certificates, in
    %% the client's second flight as in its first, and fine for one that says
    %% so itself.
    {Server, Client} = roadrunner_test_certs:chained(8, 14000),
    Ask = [{verify, verify_peer}, {fail_if_no_peer_cert, true} | Server],
    Port = start_listener(#{}, Ask),
    [?assertEqual(refused, request(Port, [V | Client])) || V <- versions()],
    ok = roadrunner_listener:stop(?MODULE),
    Own = start_listener(#{}, [{max_handshake_size, 200000} | Ask]),
    [?assertEqual(answered, request(Own, [V | Client])) || V <- versions()].

long_client_certificate_chain_for_one_server_name(_Config) ->
    %% One host asks for a certificate: its clients may send a long chain.
    {Server, Client} = roadrunner_test_certs:chained(6, 5000),
    Hosts = [{"certs.test", [{verify, verify_peer}, {fail_if_no_peer_cert, true} | Server]}],
    Port = start_listener(#{}, [{sni_hosts, Hosts} | roadrunner_test_certs:server_opts()]),
    [
        ?assertEqual(
            answered, request(Port, [V, {server_name_indication, "certs.test"} | Client])
        )
     || V <- versions()
    ].

versions() ->
    [{versions, [V]} || V <- ['tlsv1.2', 'tlsv1.3']].

%% Whether a client with these options gets an answer. With TLS 1.3 it is
%% connected before the server has seen its certificate, so it only learns
%% from its first read that it was refused.
request(Port, ClientOpts) ->
    maybe
        {ok, Sock} ?=
            ssl:connect(
                {127, 0, 0, 1},
                Port,
                [{verify, verify_none}, binary, {active, false} | ClientOpts],
                10000
            ),
        ok ?= ssl:send(Sock, ~"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
        {ok, <<"HTTP/1.1 200 OK", _/binary>>} ?= ssl:recv(Sock, 0, 10000),
        ok = ssl:close(Sock),
        answered
    else
        {error, _} -> refused
    end.

%% --- helpers ---

start_listener(Extra) ->
    start_listener(Extra, roadrunner_test_certs:server_opts()).

start_listener(Extra, TlsOpts) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE, Extra#{port => 0, tls => TlsOpts, routes => roadrunner_hello_handler}
    ),
    roadrunner_listener:port(?MODULE).

%% A full TLS request; `Timeout` bounds connect + handshake, which is the
%% part these cases are about.
tls_get(Port, Timeout) ->
    ClientOpts = [{verify, verify_none} | roadrunner_test_certs:client_opts()],
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1}, Port, ClientOpts ++ [binary, {active, false}], Timeout
    ),
    ok = ssl:send(Sock, ~"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    {ok, Reply} = ssl:recv(Sock, 0, 5000),
    ok = ssl:close(Sock),
    Reply.

%% Labels are set by the conn after the acceptor's handoff, so poll for
%% the expected count rather than assert on the first read.
wait_for_labels(Label, N) ->
    wait_for_labels(Label, N, erlang:monotonic_time(millisecond) + 5000).

wait_for_labels(Label, N, Deadline) ->
    case length([P || P <- processes(), proc_lib:get_label(P) =:= Label]) of
        N ->
            ok;
        Other ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    wait_for_labels(Label, N, Deadline);
                false ->
                    error({labelled_conns, Other, expected, N})
            end
    end.

%% Slot release happens after the telemetry event, so poll the counter
%% until it settles rather than assert on the first read.
wait_for_active_clients(N) ->
    wait_for_active_clients(N, erlang:monotonic_time(millisecond) + 5000).

wait_for_active_clients(N, Deadline) ->
    case roadrunner_listener:info(?MODULE) of
        #{active_clients := N} ->
            ok;
        #{active_clients := Other} ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    wait_for_active_clients(N, Deadline);
                false ->
                    error({active_clients, Other, expected, N})
            end
    end.
