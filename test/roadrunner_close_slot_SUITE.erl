-module(roadrunner_close_slot_SUITE).
-moduledoc """
A connection counts toward `max_clients` and stays in the drain registry
until its socket is closed: a client that does not read what it was sent
cannot make room for another one while the server still holds its bytes.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2, init_per_testcase/2, end_per_testcase/2]).
-export([
    unread_response_keeps_the_slot/1,
    unread_response_ends_with_the_client/1,
    client_that_never_reads_is_closed/1,
    drain_does_not_wait_out_a_client_that_never_answers/1,
    drain_waits_for_an_unread_response/1,
    drain_kills_an_unread_response_at_its_deadline/1,
    failed_handshake_keeps_the_slot_until_closed/1,
    drain_before_the_handshake_closes_the_client/1
]).
%% Handler callback.
-export([handle/1]).

%% Far over what the kernel and the client's `ssl` process take in for a
%% client that reads nothing.
-define(BODY_SIZE, 40_000_000).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        {group, tcp},
        {group, tls},
        failed_handshake_keeps_the_slot_until_closed,
        drain_before_the_handshake_closes_the_client
    ].

groups() ->
    Cases = [
        unread_response_keeps_the_slot,
        unread_response_ends_with_the_client,
        client_that_never_reads_is_closed,
        drain_waits_for_an_unread_response,
        drain_kills_an_unread_response_at_its_deadline
    ],
    [{tcp, Cases}, {tls, [drain_does_not_wait_out_a_client_that_never_answers | Cases]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner_test_event_handler:start(),
    ok = persistent_term:put(?MODULE, binary:copy(~"x", ?BODY_SIZE)),
    {ok, Listen} = gen_tcp:listen(0, []),
    ok = gen_tcp:close(Listen),
    [{queues, is_port(Listen)} | Config].

end_per_suite(_Config) ->
    _ = persistent_term:erase(?MODULE),
    ok = application:stop(roadrunner).

init_per_group(tcp, Config) ->
    [{transport, gen_tcp}, {listener, #{}} | Config];
init_per_group(tls, Config) ->
    [{transport, ssl}, {listener, #{tls => roadrunner_test_certs:server_opts()}} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) when
    Case =:= failed_handshake_keeps_the_slot_until_closed;
    Case =:= drain_before_the_handshake_closes_the_client
->
    Config;
init_per_testcase(Case, Config) ->
    Ref = telemetry_test:attach_event_handlers(self(), [
        [roadrunner, listener, conn_rejected]
    ]),
    Opts = (?config(listener, Config))#{
        port => 0, routes => ?MODULE, max_clients => 1, send_timeout => send_timeout(Case)
    },
    {ok, _} = roadrunner:start_listener(?MODULE, Opts),
    [{events, Ref} | Config].

end_per_testcase(Case, _Config) when
    Case =:= failed_handshake_keeps_the_slot_until_closed;
    Case =:= drain_before_the_handshake_closes_the_client
->
    ok;
end_per_testcase(_Case, Config) ->
    ok = telemetry:detach(?config(events, Config)),
    ok = roadrunner:stop_listener(?MODULE).

send_timeout(client_that_never_reads_is_closed) -> 1000;
send_timeout(_Case) -> infinity.

handle(#{target := ~"/small"} = Req) ->
    {{200, [], ~"ok"}, Req};
handle(Req) ->
    {{200, [{~"connection", ~"close"}], persistent_term:get(?MODULE)}, Req}.

unread_response_keeps_the_slot(Config) ->
    {Client, _Conn} = unread(Config),
    ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(?MODULE)),
    %% The next client is turned away, though the response was all sent as
    %% far as the handler can tell.
    {ok, Next} = gen_tcp:connect({127, 0, 0, 1}, port(), [binary, {active, false}], 5000),
    ok = event([roadrunner, listener, conn_rejected], Config),
    ok = gen_tcp:close(Next),
    ok = close(Client).

unread_response_ends_with_the_client(Config) ->
    {Client, Conn} = unread(Config),
    Mon = monitor(process, Conn),
    %% Every byte reaches a client that reads late, and the slot comes back
    %% once, by the time the connection process is gone.
    ?assert(read_all(Client) > ?BODY_SIZE),
    ok = close(Client),
    ok = down(Mon, normal),
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(?MODULE)).

client_that_never_reads_is_closed(Config) ->
    %% `send_timeout` bounds the wait for a client that takes nothing.
    {Client, Conn} = unread(Config),
    Mon = monitor(process, Conn),
    ok = down(Mon, normal),
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(?MODULE)),
    ok = close(Client).

drain_waits_for_an_unread_response(Config) ->
    {Client, _Conn} = unread(Config),
    Self = self(),
    _ = spawn_link(fun() -> Self ! {drained, roadrunner_listener:drain(?MODULE, 50_000)} end),
    %% The drain began, and goes on while the client has not read.
    ok = until(fun() ->
        roadrunner_listener:status(?MODULE) =:= draining
    end),
    ?assert(read_all(Client) > ?BODY_SIZE),
    ok = close(Client),
    receive
        {drained, Result} -> ?assertEqual({ok, drained}, Result)
    end.

drain_kills_an_unread_response_at_its_deadline(Config) ->
    {Client, Conn} = unread(Config),
    Mon = monitor(process, Conn),
    ?assertEqual({timeout, 1}, roadrunner_listener:drain(?MODULE, 0)),
    ok = down(Mon, killed),
    ok = close(Client).

drain_does_not_wait_out_a_client_that_never_answers(_Config) ->
    %% An idle client that never closes its side of the connection, as one
    %% that went away behind a proxy: `ssl` alone would hold the slot, and
    %% the drain, for 5 s, past this drain's deadline.
    Relay = spawn_link(fun() -> relay(port()) end),
    Relay ! {port, self()},
    Port =
        receive
            {relay_port, P} -> P
        end,
    {ok, Client} = ssl:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false} | tls_opts(ssl)], 5000
    ),
    ok = ssl:send(Client, ~"GET /small HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, <<"HTTP/1.1 200", _/binary>>} = ssl:recv(Client, 0, 5000),
    Relay ! {mute, self()},
    receive
        muted -> ok
    end,
    ?assertEqual({ok, drained}, roadrunner_listener:drain(?MODULE, 4000)),
    unlink(Relay),
    exit(Relay, kill),
    ok = ssl:close(Client).

failed_handshake_keeps_the_slot_until_closed(_Config) ->
    %% `ssl` holds the socket of a failed handshake while the client keeps
    %% its side open. Both ways to run one: on a TLS listen socket, and as
    %% an upgrade of a plain socket.
    TlsOpts = [binary, {active, false} | roadrunner_test_certs:server_opts()],
    {ok, {ssl, _} = TlsListen} = roadrunner_transport:listen_tls(0, TlsOpts),
    {ok, TcpListen} = roadrunner_transport:listen(0, [binary, {active, false}]),
    [
        failed_handshake(Listen, Upgrade)
     || {Listen, Upgrade} <- [
            {TlsListen, undefined}, {TcpListen, roadrunner_secret:new(TlsOpts)}
        ]
    ],
    ok = roadrunner_transport:close(TlsListen),
    ok = roadrunner_transport:close(TcpListen).

%% The order the connection process takes: the wait for the socket returns,
%% then the slot is given back.
failed_handshake(Listen, Upgrade) ->
    {ok, Port} = roadrunner_transport:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    {ok, Socket} = roadrunner_transport:accept(Listen),
    Counter = counters:new(1, []),
    ok = counters:add(Counter, 1, 1),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        listener_name => ?MODULE, client_counter => Counter, tls_upgrade => Upgrade
    }),
    {ok, Conn} = roadrunner_conn:start(Socket, ProtoOpts),
    ok = roadrunner_transport:controlling_process(Socket, Conn),
    ok = roadrunner_test_calls:trace(Conn, [
        {roadrunner_transport, await_closed, 2}, {roadrunner_conn, release_slot, 1}
    ]),
    Mon = monitor(process, Conn),
    Conn ! shoot,
    ok = gen_tcp:send(Client, ~"GET / HTTP/1.1\r\n\r\n"),
    %% The alert, then the close, once this side is closed too.
    {ok, _Alert} = gen_tcp:recv(Client, 0, 5000),
    ok = gen_tcp:close(Client),
    ok = down(Mon, normal),
    ?assertEqual(
        [
            {call, roadrunner_transport, await_closed},
            {return, roadrunner_transport, await_closed},
            {call, roadrunner_conn, release_slot},
            {return, roadrunner_conn, release_slot}
        ],
        roadrunner_test_calls:taken(Conn)
    ),
    ?assertEqual(0, counters:get(Counter, 1)).

drain_before_the_handshake_closes_the_client(_Config) ->
    %% A drain that meets a TLS connection before its handshake: `ssl:close/1`
    %% does nothing then, so the slot would be back with the socket open. The
    %% process that accepted it, this one, lives on, as an acceptor does.
    {ok, {ssl, _} = Listen} = roadrunner_transport:listen_tls(
        0, roadrunner_test_certs:server_opts()
    ),
    {ok, Port} = roadrunner_transport:port(Listen),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {ok, Accepted} = roadrunner_transport:accept(Listen),
    Counter = counters:new(1, []),
    ok = counters:add(Counter, 1, 1),
    {ok, Conn} = roadrunner_conn_loop:start(
        Accepted,
        roadrunner_test_proto_opts:new(#{listener_name => ?MODULE, client_counter => Counter})
    ),
    Mon = monitor(process, Conn),
    ok = roadrunner_transport:controlling_process(Accepted, Conn),
    Conn ! {roadrunner_drain, 0},
    ok = down(Mon, normal),
    ?assertEqual({error, closed}, after_alert(gen_tcp:recv(Client, 0, 5000), Client)),
    ?assertEqual(0, counters:get(Counter, 1)),
    ok = roadrunner_transport:close(Listen).

%% `ssl` may say why it closes before it does (RFC 8446 §6: type 21).
after_alert({ok, <<21, _/binary>>}, Client) ->
    after_alert(gen_tcp:recv(Client, 0, 5000), Client);
after_alert(Result, _Client) ->
    Result.

%% --- helpers ---

%% A client that asked for the response and reads none of it, and its
%% connection process, stopped where it waits for that client: as it closes
%% on the `inet` backend, which queues what it sends, and in the send on
%% `socket`, which does not. In the send on `inet` too when it goes out in
%% slices, which a listener of an earlier suite can have turned on for the
%% node (`roadrunner_transport:slice_sends/1`).
unread(Config) ->
    Transport = ?config(transport, Config),
    {ok, Sock} = Transport:connect(
        {127, 0, 0, 1},
        port(),
        [binary, {active, false}, {recbuf, 4096} | tls_opts(Transport)],
        5000
    ),
    ok = Transport:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = until(fun() -> conns() =/= [] end),
    [Conn] = conns(),
    ok = until(fun() -> waits_for_client(Conn, ?config(queues, Config)) end),
    {{Transport, Sock}, Conn}.

%% Pass bytes between one client and the listener, until told to go mute:
%% from then on nothing the client sends, its close included, arrives.
relay(ServerPort) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    receive
        {port, From} -> From ! {relay_port, Port}
    end,
    {ok, Client} = gen_tcp:accept(Listen),
    %% Its own side stays open when the listener closes the other.
    {ok, Server} = gen_tcp:connect({127, 0, 0, 1}, ServerPort, [
        binary, {active, true}, {exit_on_close, false}
    ]),
    relay(Client, Server).

relay(Client, Server) ->
    receive
        {tcp, Client, Data} ->
            ok = gen_tcp:send(Server, Data),
            relay(Client, Server);
        {tcp, Server, Data} ->
            ok = gen_tcp:send(Client, Data),
            relay(Client, Server);
        {mute, From} ->
            From ! muted,
            receive
                never -> ok
            end
    end.

waits_for_client(Conn, Queues) ->
    {current_stacktrace, Stack} = process_info(Conn, current_stacktrace),
    process_info(Conn, status) =:= {status, waiting} andalso
        lists:any(fun({M, F, _Arity, _Loc}) -> waits_in(M, F, Queues) end, Stack).

waits_in(roadrunner_transport, F, true) -> lists:member(F, [await_sent, close, send_slices]);
waits_in(M, _F, false) -> M =:= gen_tcp_socket orelse M =:= tls_sender;
waits_in(_M, _F, true) -> false.

until(Fun) ->
    case Fun() of
        true ->
            ok;
        false ->
            receive
            after 5 -> until(Fun)
            end
    end.

tls_opts(ssl) -> [{verify, verify_none}];
tls_opts(gen_tcp) -> [].

port() ->
    roadrunner_listener:port(?MODULE).

%% The listener's connection processes, from its drain registry.
conns() ->
    ProtoOpts = element(4, sys:get_state(?MODULE)),
    [Pid || {Pid, _} <- ets:tab2list(roadrunner_test_proto_opts:get(drain_table, ProtoOpts))].

read_all({Transport, Sock} = Client) ->
    case Transport:recv(Sock, 0) of
        {ok, Data} -> byte_size(Data) + read_all(Client);
        {error, closed} -> 0
    end.

close({Transport, Sock}) ->
    Transport:close(Sock).

event(Event, Config) ->
    Ref = ?config(events, Config),
    receive
        {Event, Ref, _Measurements, #{listener_name := ?MODULE}} -> ok
    end.

down(Mon, Expected) ->
    receive
        {'DOWN', Mon, process, _Pid, Reason} ->
            ?assertEqual(Expected, Reason),
            ok
    end.
