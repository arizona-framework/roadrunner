-module(roadrunner_listen_sockets_SUITE).
-moduledoc """
Listeners that bind several listen sockets to one port
(`num_listen_sockets`): every socket is served, they share one port, a
second listener on the port still fails to start, a drain closes every
one, a start that fails part way holds none of them, TLS listeners bind
one by default, and the sockets share the port on the `socket` backend
too. The same for the UDP sockets of HTTP/3, and for ports that are meant
to be shared (`reuseport`).
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-if(?OTP_RELEASE >= 29).
-define(SOCKET_BACKEND_SOCKETS, 2).
-else.
-define(SOCKET_BACKEND_SOCKETS, 1).
-endif.

%% Where a test sets the directory the list of sockets is read from, and the
%% system and the number of schedulers the listener takes itself to run on.
-define(PROC, {roadrunner_port_claim, proc}).
-define(LISTEN_OS, {roadrunner_listener, listen_os}).
-define(SCHEDULERS, {roadrunner_listener, schedulers}).

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    every_socket_is_served/1,
    sockets_share_one_port/1,
    a_held_port_is_refused/1,
    a_fixed_port_restarts_over_time_wait/1,
    a_drain_closes_every_socket/1,
    auto_follows_the_number_of_schedulers/1,
    tls_binds_one_socket_by_default/1,
    the_socket_backend_shares_the_port/1,
    a_failed_first_bind_fails_the_start/1,
    a_failed_bind_closes_the_bound_sockets/1,
    several_tls_sockets_are_alone_on_their_port/1,
    without_proof_the_listener_binds_one_socket/1,
    reuseport_shares_the_port/1,
    reuseport_needs_a_port_that_can_be_shared/1,
    a_held_http3_port_is_refused/1,
    http3_restarts_on_its_port/1,
    http3_without_proof_binds_one_socket/1,
    http3_reuseport_shares_the_port/1
]).
%% Run inside the peer node of `a_failed_bind_closes_the_bound_sockets/1`.
-export([start_with_a_full_port_table/0]).

suite() ->
    [{timetrap, {seconds, 60}}].

%% The backend test switches the node's default `inet_backend`; the switch
%% is undone here, so a failure in it cannot leave the backend changed for
%% the cases and suites that run after it.
init_per_testcase(the_socket_backend_shares_the_port, Config) ->
    [
        {inet_backend, persistent_term:get({kernel, inet_backend}, inet)},
        {inet_backend_env, application:get_env(kernel, inet_backend)}
        | Config
    ];
init_per_testcase(_Case, Config) ->
    Config.

end_per_testcase(the_socket_backend_shares_the_port, Config) ->
    ok = persistent_term:put({kernel, inet_backend}, proplists:get_value(inet_backend, Config)),
    restore_env(proplists:get_value(inet_backend_env, Config));
end_per_testcase(_Case, _Config) ->
    %% A listener that takes this node for a Mac's turns on sliced sends for the node.
    _ = persistent_term:erase({roadrunner_transport, slice_sends}),
    _ = persistent_term:erase(?PROC),
    _ = persistent_term:erase(?LISTEN_OS),
    _ = persistent_term:erase(?SCHEDULERS),
    ok.

all() ->
    [
        every_socket_is_served,
        sockets_share_one_port,
        a_held_port_is_refused,
        a_fixed_port_restarts_over_time_wait,
        a_drain_closes_every_socket,
        auto_follows_the_number_of_schedulers,
        tls_binds_one_socket_by_default,
        the_socket_backend_shares_the_port,
        a_failed_first_bind_fails_the_start,
        a_failed_bind_closes_the_bound_sockets,
        several_tls_sockets_are_alone_on_their_port,
        without_proof_the_listener_binds_one_socket,
        reuseport_shares_the_port,
        reuseport_needs_a_port_that_can_be_shared,
        a_held_http3_port_is_refused,
        http3_restarts_on_its_port,
        http3_without_proof_binds_one_socket,
        http3_reuseport_shares_the_port
    ].

every_socket_is_served(_Config) ->
    %% Three sockets, one acceptor asked for: each socket gets one, and the
    %% kernel hands each socket a share of the new connections, so a socket
    %% nobody accepts on would leave some of these requests unanswered.
    {ok, Pid} = roadrunner_listener:start_link(
        rr_sockets_a, opts(#{num_acceptors => 1, num_listen_sockets => 3})
    ),
    ?assertEqual(3, length(listen_sockets(Pid))),
    ?assertEqual(3, length(acceptors(Pid))),
    Port = roadrunner_listener:port(rr_sockets_a),
    _ = [?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)) || _ <- lists:seq(1, 30)],
    ok = roadrunner_listener:stop(rr_sockets_a).

sockets_share_one_port(_Config) ->
    %% Port 0: the first socket gets a free port and the others bind that
    %% one, instead of each getting a port of its own.
    {ok, Pid} = roadrunner_listener:start_link(rr_sockets_a, opts(#{num_listen_sockets => 3})),
    Port = roadrunner_listener:port(rr_sockets_a),
    ?assertEqual(
        [{ok, Port}, {ok, Port}, {ok, Port}],
        [roadrunner_transport:port(S) || S <- listen_sockets(Pid)]
    ),
    ok = roadrunner_listener:stop(rr_sockets_a).

a_held_port_is_refused(_Config) ->
    %% Sockets that share a port with `SO_REUSEPORT` would let another
    %% socket that sets it join them. Another listener on the port fails to
    %% start instead, whatever its socket count, as it does against one.
    {ok, _} = roadrunner_listener:start_link(rr_sockets_a, opts(#{num_listen_sockets => 2})),
    Port = roadrunner_listener:port(rr_sockets_a),
    process_flag(trap_exit, true),
    _ = [
        ?assertEqual(
            {error, {listen_failed, eaddrinuse}},
            roadrunner_listener:start_link(
                rr_sockets_b, opts(#{port => Port, num_listen_sockets => Count})
            )
        )
     || Count <- [1, 2, auto]
    ],
    ok = roadrunner_listener:stop(rr_sockets_a).

a_fixed_port_restarts_over_time_wait(_Config) ->
    %% Connections the server closed first wait out TIME_WAIT on its side.
    %% They hold the port, but a listener starting again on it must not
    %% take them for another listener: the check, like the sockets, sets
    %% `SO_REUSEADDR`.
    Port = free_port(),
    {ok, _} = roadrunner_listener:start_link(
        rr_sockets_a, opts(#{port => Port, num_listen_sockets => 2})
    ),
    _ = [?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)) || _ <- lists:seq(1, 5)],
    ok = roadrunner_listener:stop(rr_sockets_a),
    {ok, _} = roadrunner_listener:start_link(
        rr_sockets_a, opts(#{port => Port, num_listen_sockets => 2})
    ),
    ?assertEqual(Port, roadrunner_listener:port(rr_sockets_a)),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)),
    ok = roadrunner_listener:stop(rr_sockets_a).

a_drain_closes_every_socket(_Config) ->
    %% While a drain waits on a connection, every listen socket is closed:
    %% one left open would take some of these connections in. Each acceptor
    %% ends once its socket is closed, which says when to try.
    {ok, Pid} = roadrunner_listener:start_link(rr_sockets_a, #{
        port => 0,
        num_acceptors => 1,
        num_listen_sockets => 3,
        routes => [{~"/sleep", roadrunner_drain_ignore_handler, #{}}]
    }),
    Port = roadrunner_listener:port(rr_sockets_a),
    {ok, Held} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Held, ~"GET /sleep HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = wait_for(Held, ~"started", <<>>),
    Monitors = [monitor(process, A) || A <- acceptors(Pid)],
    ?assertEqual(3, length(Monitors)),
    Self = self(),
    Drainer = spawn_link(fun() ->
        Self ! {drained, roadrunner_listener:drain(rr_sockets_a, 2000)}
    end),
    %% The first acceptor to end says the drain has begun; the status call
    %% after it is answered once the drain has closed what it closes.
    First =
        receive
            {'DOWN', FirstRef, process, _, normal} -> FirstRef
        end,
    ?assertEqual(draining, roadrunner_listener:status(rr_sockets_a)),
    Results = [
        gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000)
     || _ <- lists:seq(1, 20)
    ],
    ?assertEqual([], [S || {ok, S} <- Results]),
    receive
        {drained, Drained} -> ?assertMatch({timeout, _}, Drained)
    end,
    _ = [
        receive
            {'DOWN', Ref, process, _, normal} -> ok
        end
     || Ref <- Monitors -- [First]
    ],
    true = unlink(Drainer),
    ok = gen_tcp:close(Held).

auto_follows_the_number_of_schedulers(_Config) ->
    %% The acceptors are ten on each, spread over the sockets, and so is the
    %% room for waiting clients, up to what the kernel allows one socket.
    {ok, Limit} = file:read_file("/proc/sys/net/core/somaxconn"),
    Somaxconn = binary_to_integer(string:trim(Limit)),
    [
        begin
            ok = persistent_term:put(?SCHEDULERS, Schedulers),
            {ok, Pid} = roadrunner_listener:start_link(
                rr_sockets_a, opts(Opts#{num_acceptors => 10})
            ),
            ?assertEqual({Sockets, 10}, {length(listen_sockets(Pid)), length(acceptors(Pid))}),
            Room = Sockets * min(10240 div Sockets, Somaxconn),
            ?assertMatch(#{max_waiting_clients := Room}, roadrunner_listener:info(rr_sockets_a)),
            ok = roadrunner_listener:stop(rr_sockets_a)
        end
     || {Schedulers, Sockets} <- [{4, 1}, {12, 2}, {24, 4}, {64, 10}],
        Opts <- [
            #{},
            #{num_listen_sockets => auto},
            %% Its sockets are plain TCP: each connection starts TLS after the
            %% PROXY header.
            #{proxy_protocol => true, tls => roadrunner_test_certs:server_opts()}
        ]
    ].

tls_binds_one_socket_by_default(_Config) ->
    %% OTP keeps a TLS listener's session cache and TLS 1.3 ticket keys per
    %% listen socket, so `auto` binds one; a count is still taken as given.
    ok = persistent_term:put(?SCHEDULERS, 64),
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    {ok, One} = roadrunner_listener:start_link(rr_sockets_a, opts(Tls)),
    ?assertEqual(1, length(listen_sockets(One))),
    {ok, Two} = roadrunner_listener:start_link(rr_sockets_b, opts(Tls#{num_listen_sockets => 2})),
    ?assertEqual(2, length(listen_sockets(Two))),
    ok = roadrunner_listener:stop(rr_sockets_b),
    ok = roadrunner_listener:stop(rr_sockets_a).

the_socket_backend_shares_the_port(_Config) ->
    %% `SO_REUSEPORT` through `reuseport`, which the `socket` backend takes
    %% from OTP 29 as the `inet` one does; before it, that backend's
    %% `gen_tcp` raises `badarg` for `reuseport`, so the listener binds one
    %% socket. Either way, a node running `gen_tcp` on it starts the
    %% listener and serves every socket.
    ok = persistent_term:put({kernel, inet_backend}, socket),
    ok = application:set_env(kernel, inet_backend, socket),
    process_flag(trap_exit, true),
    {ok, Pid} = roadrunner_listener:start_link(
        rr_sockets_a, opts(#{num_acceptors => 1, num_listen_sockets => 2})
    ),
    ?assertEqual(?SOCKET_BACKEND_SOCKETS, length(listen_sockets(Pid))),
    Port = roadrunner_listener:port(rr_sockets_a),
    _ = [?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)) || _ <- lists:seq(1, 10)],
    ok = roadrunner_listener:stop(rr_sockets_a).

a_failed_first_bind_fails_the_start(_Config) ->
    %% A first socket that cannot bind fails the start with its reason, as
    %% one socket does. 192.0.2.1 is a documentation address (RFC 5737)
    %% that no host has.
    process_flag(trap_exit, true),
    ?assertEqual(
        {error, {listen_failed, eaddrnotavail}},
        roadrunner_listener:start_link(
            rr_sockets_a, opts(#{ip => {192, 0, 2, 1}, num_listen_sockets => 2})
        )
    ).

a_failed_bind_closes_the_bound_sockets(_Config) ->
    %% A node whose port table has room for one more port: the first socket
    %% binds, the second cannot. The start fails with that reason, as a
    %% single socket's would, and leaves neither the socket it bound nor
    %% its routes behind.
    PaArgs = lists:append([["-pa", Dir] || Dir <- code:get_path()]),
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io, args => ["+Q", "1024" | PaArgs]
    }),
    try
        ?assertEqual(
            {{error, {listen_failed, system_limit}}, ports_released, routes_erased},
            peer:call(Peer, ?MODULE, start_with_a_full_port_table, [])
        )
    after
        peer:stop(Peer)
    end.

start_with_a_full_port_table() ->
    {ok, _} = application:ensure_all_started(roadrunner),
    _ = process_flag(trap_exit, true),
    %% Inet driver ports that open no socket: a port slot each and no file
    %% descriptor.
    Free = erlang:system_info(port_limit) - erlang:system_info(port_count),
    _ = [erlang:open_port({spawn_driver, "udp_inet"}, [binary]) || _ <- lists:seq(1, Free - 1)],
    Before = erlang:system_info(port_count),
    Result = roadrunner_listener:start_link(
        rr_sockets_full, opts(#{num_acceptors => 1, num_listen_sockets => 3})
    ),
    Ports =
        case erlang:system_info(port_count) of
            Before -> ports_released;
            Other -> {ports_left, Other - Before}
        end,
    Routes =
        case persistent_term:get({roadrunner_routes, rr_sockets_full}, undefined) of
            undefined -> routes_erased;
            _ -> routes_left
        end,
    {Result, Ports, Routes}.

several_tls_sockets_are_alone_on_their_port(_Config) ->
    %% A plain socket holds the port until the TLS ones are bound, and is gone
    %% then: each of these requests reaches a TLS socket.
    Tls = #{tls => roadrunner_test_certs:server_opts(), num_listen_sockets => 2},
    {ok, Pid} = roadrunner_listener:start_link(rr_sockets_a, opts(Tls)),
    ?assertEqual(2, length(listen_sockets(Pid))),
    Port = roadrunner_listener:port(rr_sockets_a),
    process_flag(trap_exit, true),
    ?assertEqual(
        {error, {listen_failed, eaddrinuse}},
        roadrunner_listener:start_link(rr_sockets_b, opts(Tls#{port => Port}))
    ),
    _ = [
        begin
            {ok, Sock} = ssl:connect({127, 0, 0, 1}, Port, [{verify, verify_none}], 5000),
            ok = ssl:close(Sock)
        end
     || _ <- lists:seq(1, 10)
    ],
    ok = roadrunner_listener:stop(rr_sockets_a).

without_proof_the_listener_binds_one_socket(_Config) ->
    %% A system that does not list its sockets cannot show that no other
    %% server shares the port. One socket needs no list: the kernel refuses a
    %% second server.
    ok = persistent_term:put(?PROC, "/no/such/directory"),
    ok = persistent_term:put(?SCHEDULERS, 64),
    process_flag(trap_exit, true),
    {ok, Pid} = roadrunner_listener:start_link(rr_sockets_a, opts(#{num_acceptors => 4})),
    ?assertEqual({1, 4}, {length(listen_sockets(Pid)), length(acceptors(Pid))}),
    Port = roadrunner_listener:port(rr_sockets_a),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)),
    ?assertEqual(
        {error, {listen_failed, eaddrinuse}},
        roadrunner_listener:start_link(rr_sockets_b, opts(#{port => Port, num_listen_sockets => 1}))
    ),
    ok = roadrunner_listener:stop(rr_sockets_a),
    %% A count someone set is not dropped without a word.
    ?assertEqual(
        {error, {listen_failed, {listener_opt_conflict, num_listen_sockets, 2, needs_reuseport}}},
        roadrunner_listener:start_link(rr_sockets_a, opts(#{num_listen_sockets => 2}))
    ).

reuseport_shares_the_port(_Config) ->
    %% Every listener that sets it gets on the port, a single socket too and
    %% without a list of sockets. One that does not is refused.
    ok = persistent_term:put(?PROC, "/no/such/directory"),
    Shared = #{reuseport => true},
    {ok, One} = roadrunner_listener:start_link(
        rr_sockets_a, opts(Shared#{num_listen_sockets => 1})
    ),
    Port = roadrunner_listener:port(rr_sockets_a),
    {ok, Two} = roadrunner_listener:start_link(
        rr_sockets_b, opts(Shared#{port => Port, num_listen_sockets => 2})
    ),
    ?assertEqual({1, 2}, {length(listen_sockets(One)), length(listen_sockets(Two))}),
    process_flag(trap_exit, true),
    ?assertEqual(
        {error, {listen_failed, eaddrinuse}},
        roadrunner_listener:start_link(rr_sockets_c, opts(#{port => Port, num_listen_sockets => 1}))
    ),
    _ = [?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)) || _ <- lists:seq(1, 10)],
    %% One goes, and the other serves the port alone.
    ok = roadrunner_listener:stop(rr_sockets_a),
    _ = [?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, request(Port)) || _ <- lists:seq(1, 10)],
    ok = roadrunner_listener:stop(rr_sockets_b).

reuseport_needs_a_port_that_can_be_shared(Config) ->
    process_flag(trap_exit, true),
    Start = fun(Extra) -> roadrunner_listener:start_link(rr_sockets_a, opts(Extra)) end,
    Path = filename:join(proplists:get_value(priv_dir, Config), "rr.sock"),
    ?assertMatch(
        {error, {{listener_opt_conflict, reuseport, true, unix_socket_has_no_port}, _}},
        Start(#{reuseport => true, ip => {local, Path}})
    ),
    ?assertMatch({error, {{invalid_listener_opt, reuseport, yes}, _}}, Start(#{reuseport => yes})),
    %% macOS takes the option and hands every connection to one socket.
    Mac = {unix, darwin},
    ok = persistent_term:put(?LISTEN_OS, {Mac, {23, 0, 0}}),
    ?assertMatch(
        {error, {{listener_opt_conflict, reuseport, true, {no_port_sharing, Mac, inet}}, _}},
        Start(#{reuseport => true})
    ),
    %% A count stands for as many as the system can use, and the pool of an
    %% HTTP/3 listener is one there as well.
    {ok, Tcp} = Start(#{num_listen_sockets => 4, reuseport => false}),
    ?assertEqual(1, length(listen_sockets(Tcp))),
    ok = roadrunner_listener:stop(rr_sockets_a),
    {ok, _} = Start(http3(#{listeners => 4})),
    ?assertEqual(1, quic_listeners(rr_sockets_a)),
    ok = roadrunner_listener:stop(rr_sockets_a).

a_held_http3_port_is_refused(_Config) ->
    %% Its sockets share the port, so another pool could join them and would
    %% get packets of this one's connections.
    {ok, _} = roadrunner_listener:start_link(rr_sockets_a, opts(http3(#{}))),
    ?assertEqual(8, quic_listeners(rr_sockets_a)),
    Port = roadrunner_listener:quic_port(rr_sockets_a),
    process_flag(trap_exit, true),
    _ = [
        ?assertMatch(
            {error, {listen_failed, _}},
            roadrunner_listener:start_link(rr_sockets_b, (opts(http3(Http3)))#{port => Port})
        )
     || Http3 <- [#{}, #{listeners => 1}]
    ],
    ok = http3_request(Port),
    ok = roadrunner_listener:stop(rr_sockets_a).

http3_restarts_on_its_port(_Config) ->
    %% The port is free again when the listener has stopped.
    {ok, _} = roadrunner_listener:start_link(rr_sockets_a, opts(http3(#{}))),
    Port = roadrunner_listener:quic_port(rr_sockets_a),
    _ = [
        begin
            ok = http3_request(Port),
            ok = roadrunner_listener:stop(rr_sockets_a),
            {ok, _} = roadrunner_listener:start_link(
                rr_sockets_a, (opts(http3(#{})))#{port => Port}
            )
        end
     || _ <- lists:seq(1, 3)
    ],
    ok = http3_request(Port),
    ok = roadrunner_listener:stop(rr_sockets_a).

http3_without_proof_binds_one_socket(_Config) ->
    ok = persistent_term:put(?PROC, "/no/such/directory"),
    process_flag(trap_exit, true),
    {ok, _} = roadrunner_listener:start_link(rr_sockets_a, opts(http3(#{}))),
    ?assertEqual(1, quic_listeners(rr_sockets_a)),
    ok = http3_request(roadrunner_listener:quic_port(rr_sockets_a)),
    ok = roadrunner_listener:stop(rr_sockets_a),
    %% The error names the count alone, not the secret next to it.
    Set = #{listeners => 2, secret => binary:copy(~"s", 32)},
    ?assertEqual(
        {error,
            {listen_failed,
                {listener_opt_conflict, protocols, {http3, #{listeners => 2}}, needs_reuseport}}},
        roadrunner_listener:start_link(rr_sockets_a, opts(http3(Set)))
    ).

http3_reuseport_shares_the_port(_Config) ->
    Shared = fun(Http3) -> (opts(http3(Http3)))#{reuseport => true} end,
    {ok, _} = roadrunner_listener:start_link(rr_sockets_a, Shared(#{listeners => 1})),
    Port = roadrunner_listener:quic_port(rr_sockets_a),
    {ok, _} = roadrunner_listener:start_link(rr_sockets_b, (Shared(#{listeners => 2}))#{
        port => Port
    }),
    ?assertEqual(Port, roadrunner_listener:quic_port(rr_sockets_b)),
    ok = roadrunner_listener:stop(rr_sockets_a),
    ok = http3_request(Port),
    ok = roadrunner_listener:stop(rr_sockets_b).

%% =============================================================================
%% Helpers
%% =============================================================================

opts(Extra) ->
    maps:merge(#{port => 0, routes => roadrunner_hello_handler}, Extra).

%% Options for a listener that serves HTTP/3 only.
http3(Http3) ->
    #{protocols => [{http3, Http3}], tls => roadrunner_test_certs:server_opts()}.

%% How many sockets the listener's HTTP/3 pool has.
quic_listeners(Name) ->
    Label = {roadrunner_quic_listener, roadrunner_listener:quic_port(Name)},
    length([Pid || Pid <- processes(), proc_lib:get_label(Pid) =:= Label]).

http3_request(Port) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    Reply = roadrunner_quic_test_h3:get(Conn, ~"/"),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertMatch({200, _Headers, _Body}, Reply),
    ok.

listen_sockets(Pid) ->
    roadrunner_secret:reveal(element(2, sys:get_state(Pid))).

%% The linked processes among the listener's own list of its acceptors, the
%% last field of its state. An acceptor sets its label only once it runs, so
%% one that has just started may have none to find it by.
acceptors(Pid) ->
    State = sys:get_state(Pid),
    {links, Links} = process_info(Pid, links),
    [A || A := _ <- element(tuple_size(State), State), lists:member(A, Links)].

free_port() ->
    {ok, Probe} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(Probe),
    ok = gen_tcp:close(Probe),
    Port.

request(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 1000),
    ok = gen_tcp:close(Sock),
    Reply.

wait_for(Sock, Want, Acc) ->
    case binary:match(Acc, Want) of
        nomatch ->
            {ok, More} = gen_tcp:recv(Sock, 0, 2000),
            wait_for(Sock, Want, <<Acc/binary, More/binary>>);
        _ ->
            ok
    end.

restore_env({ok, Backend}) -> application:set_env(kernel, inet_backend, Backend);
restore_env(undefined) -> application:unset_env(kernel, inet_backend).
