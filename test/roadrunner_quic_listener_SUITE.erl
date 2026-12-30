-module(roadrunner_quic_listener_SUITE).
-moduledoc """
Integration tests for `roadrunner_quic_listener`.

A CT suite rather than eunit: the load-bearing case drives the native QUIC
client through a real handshake against the native listener over
loopback, and the process-loop edges (sys/gen messages, monitor cleanup,
datagram routing) need a live listener process with the suite timetrap as
an outer guard. The pure routing decision (`classify/2`) is unit-tested in
`roadrunner_quic_listener_tests`.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    native_client_handshakes_through_listener/1,
    issued_connection_id_routes_through_listener/1,
    bind_failure_is_reported/1,
    stop_closes_listener/1,
    parent_shutdown_closes_connections_first/1,
    close_connections_closes_the_gate_and_keeps_the_listener/1,
    parent_shutdown_after_close_connections_asks_no_more/1,
    close_connections_takes_an_answered_connections_end_in_stride/1,
    unsupported_gen_call_replies_error/1,
    gen_cast_is_ignored/1,
    system_message_exposes_state/1,
    stray_message_is_ignored/1,
    malformed_datagram_is_dropped/1,
    listener_stays_without_a_process_for_the_owner/1,
    rearms_after_active_batch/1,
    sends_version_negotiation_for_unsupported_version/1,
    sends_stateless_reset_for_unknown_connection/1,
    restarted_listener_resets_forgotten_connection/1,
    returning_client_token_validates_its_address/1,
    undecryptable_initial_starts_no_connection/1,
    malformed_initial_starts_a_connection/1,
    retry_validates_the_client_first/1,
    client_with_a_token_gets_no_retry/1,
    invalid_retry_token_is_refused/1,
    token_too_long_to_be_ours_is_none/1,
    second_half_of_a_retried_hello_starts_nothing/1,
    unfinished_handshakes_have_new_clients_validated_first/1,
    no_end_of_a_handshake_makes_room/1,
    the_period_makes_room/1,
    a_finished_handshake_makes_room/1,
    a_validated_client_takes_no_room/1,
    first_initial_is_not_decoded_by_the_listener/1,
    uses_injected_registry/1,
    what_waits_for_a_connection_is_limited/1,
    what_waits_for_all_connections_is_limited/1,
    a_connection_far_behind_catches_up/1,
    conn_death_before_set_owner_does_not_wedge/1,
    conn_down_is_cleaned_up/1
]).

-define(LOOPBACK, {127, 0, 0, 1}).
-define(QUIC_V1, 16#00000001).
-define(HOUR, 3600000).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        native_client_handshakes_through_listener,
        issued_connection_id_routes_through_listener,
        bind_failure_is_reported,
        stop_closes_listener,
        parent_shutdown_closes_connections_first,
        close_connections_closes_the_gate_and_keeps_the_listener,
        parent_shutdown_after_close_connections_asks_no_more,
        close_connections_takes_an_answered_connections_end_in_stride,
        unsupported_gen_call_replies_error,
        gen_cast_is_ignored,
        system_message_exposes_state,
        stray_message_is_ignored,
        malformed_datagram_is_dropped,
        listener_stays_without_a_process_for_the_owner,
        rearms_after_active_batch,
        sends_version_negotiation_for_unsupported_version,
        sends_stateless_reset_for_unknown_connection,
        restarted_listener_resets_forgotten_connection,
        returning_client_token_validates_its_address,
        undecryptable_initial_starts_no_connection,
        malformed_initial_starts_a_connection,
        retry_validates_the_client_first,
        client_with_a_token_gets_no_retry,
        invalid_retry_token_is_refused,
        token_too_long_to_be_ours_is_none,
        second_half_of_a_retried_hello_starts_nothing,
        unfinished_handshakes_have_new_clients_validated_first,
        no_end_of_a_handshake_makes_room,
        the_period_makes_room,
        a_finished_handshake_makes_room,
        a_validated_client_takes_no_room,
        first_initial_is_not_decoded_by_the_listener,
        uses_injected_registry,
        what_waits_for_a_connection_is_limited,
        what_waits_for_all_connections_is_limited,
        a_connection_far_behind_catches_up,
        conn_death_before_set_owner_does_not_wedge,
        conn_down_is_cleaned_up
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

%% =============================================================================
%% The native client completes a real handshake routed through the native
%% listener: this exercises the whole spawn ordering (spawn -> register CIDs ->
%% run handler -> set_owner_sync -> feed first Initial), the active-socket read
%% path, and datagram routing (the first Initial spawns, every follow-up
%% datagram forwards to the registered connection by its server SCID).
%% =============================================================================

native_client_handshakes_through_listener(_Config) ->
    %% Report the spawned owner so it can be torn down with the case rather than
    %% leaking an idle drain process for the rest of the suite run.
    Test = self(),
    Handler = fun(_ConnPid) ->
        Owner = spawn(fun drain/0),
        Test ! {owner, Owner},
        {ok, Owner}
    end,
    {Listener, Port} = start_listener(Handler),

    %% A {ok, _} from connect/2 means the full QUIC + TLS 1.3 handshake
    %% completed (the server's HANDSHAKE_DONE arrived) through the listener.
    Result =
        case roadrunner_quic_test_conn:connect(?LOOPBACK, Port) of
            {ok, Conn} ->
                ok = roadrunner_quic_test_conn:close(Conn),
                ok;
            {error, Reason} ->
                {error, Reason}
        end,

    receive
        {owner, Owner} -> exit(Owner, kill)
    after 0 -> ok
    end,
    ok = roadrunner_quic_listener:stop(Listener),
    ?assertEqual(ok, Result).

%% RFC 9000 §5.1.1 / §19.16 end to end: the spare connection id the server
%% issues on confirmation routes through the listener's registry, so the
%% client can move to it; retiring the handshake id then stops that one
%% routing and draws a replacement, and data the client addresses to the
%% spare id reaches the connection's owner.
issued_connection_id_routes_through_listener(_Config) ->
    Test = self(),
    Registry = roadrunner_quic_cid_registry:new(),
    Handler = fun(_ConnPid) ->
        Owner = spawn(fun() -> forward(Test) end),
        Test ! {owner, Owner},
        {ok, Owner}
    end,
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{registry => Registry}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port, #{cid_events => true}),
    #{0 := SCID, 1 := CID1} = roadrunner_quic_test_conn:server_cids(Conn),
    {ok, ServerConn, Backlog} = roadrunner_quic_cid_registry:lookup(Registry, SCID),
    ?assertEqual({ok, ServerConn, Backlog}, roadrunner_quic_cid_registry:lookup(Registry, CID1)),

    ok = roadrunner_quic_test_conn:use_server_cid(Conn, CID1),
    ok = roadrunner_quic_test_conn:retire_connection_id(Conn, 0),
    CID2 =
        receive
            {quic_test_new_cid, Conn, 2, NewCID} -> NewCID
        after 5000 -> ct:fail(no_replacement_connection_id)
        end,
    ?assertEqual(error, roadrunner_quic_cid_registry:lookup(Registry, SCID)),
    ?assertEqual({ok, ServerConn, Backlog}, roadrunner_quic_cid_registry:lookup(Registry, CID2)),

    Sid = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, Sid, ~"via a spare id", true),
    receive
        {forwarded, {quic, ServerConn, {stream_data, Sid, ~"via a spare id", true}}} -> ok
    after 5000 -> ct:fail(stream_data_not_routed)
    end,

    %% Once the connection closes it has removed its own routing rows: the
    %% listener reaps a normal exit without scanning the registry.
    Mon = monitor(process, ServerConn),
    ok = roadrunner_quic_test_conn:close(Conn),
    receive
        {'DOWN', Mon, process, ServerConn, normal} -> ok
    after 5000 -> ct:fail(connection_did_not_close)
    end,
    ?assertEqual(error, roadrunner_quic_cid_registry:lookup(Registry, CID1)),
    ?assertEqual(error, roadrunner_quic_cid_registry:lookup(Registry, CID2)),
    receive
        {owner, Owner} -> exit(Owner, kill)
    after 0 -> ok
    end,
    ok = roadrunner_quic_listener:stop(Listener).

%% A bind onto a port already held without reuseport surfaces synchronously as
%% {error, _} from start_link (init's error clause): a plain gen_udp blocker
%% (no reuseaddr) refuses the second bind.
bind_failure_is_reported(_Config) ->
    {ok, Blocker} = gen_udp:open(0, [binary, {active, false}]),
    {ok, {_Ip, Port}} = inet:sockname(Blocker),
    ?assertMatch(
        {error, _}, roadrunner_quic_listener:start_link(listener_opts(Port, drain_handler()))
    ),
    ok = gen_udp:close(Blocker).

%% stop/1 replies ok, closes the socket, and exits normally.
stop_closes_listener(_Config) ->
    {Listener, _Port} = start_listener(drain_handler()),
    Mon = monitor(process, Listener),
    ?assertEqual(ok, roadrunner_quic_listener:stop(Listener)),
    receive
        {'DOWN', Mon, process, Listener, normal} -> ok
    after 2000 ->
        ct:fail(listener_did_not_stop)
    end.

%% Shut down by its parent, the listener asks every connection it links to
%% close with H3_NO_ERROR before it closes its socket, and waits for each,
%% until it answers, is gone, or the wait runs out, before exiting with its
%% parent's reason. Stand-ins linked to it take the connections' place: one
%% answers, one dies, one stays silent.
parent_shutdown_closes_connections_first(_Config) ->
    Test = self(),
    Parent = spawn(fun() ->
        {ok, L} = roadrunner_quic_listener:start_link(listener_opts(0, drain_handler())),
        Test ! {listener, L},
        receive
            shutdown -> exit(L, shutdown)
        end,
        receive
        after infinity -> ok
        end
    end),
    Listener =
        receive
            {listener, L} -> L
        end,
    Mon = monitor(process, Listener),
    Conns = [stand_in(Listener, Answer) || Answer <- [reply, die, silent]],
    Parent ! shutdown,
    ?assertEqual(
        [{shutdown, 16#0100} || _ <- Conns],
        [
            receive
                {asked, Conn, Request} -> Request
            after 5000 -> ct:fail({not_asked, Conn})
            end
         || Conn <- Conns
        ]
    ),
    receive
        {'DOWN', Mon, process, Listener, Reason} -> ?assertEqual(shutdown, Reason)
    after 5000 ->
        ct:fail(listener_did_not_stop)
    end.

%% A pool about to stop has every listener close its connections at once:
%% each closes the pool's accept gate, asks its connections to close, and
%% answers, its socket still open. A listener without a gate (standalone)
%% has none to close, and one already gone is skipped.
close_connections_closes_the_gate_and_keeps_the_listener(_Config) ->
    Gate = roadrunner_quic_listener:new_accept_gate(),
    {ok, Gated} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{accept_gate => Gate}
    ),
    {Plain, _Port} = start_listener(drain_handler()),
    Gone = spawn(fun() -> ok end),
    GoneMon = monitor(process, Gone),
    receive
        {'DOWN', GoneMon, process, Gone, _} -> ok
    end,
    Conns = [stand_in(Gated, reply), stand_in(Plain, reply)],
    ?assertEqual(ok, roadrunner_quic_listener:close_connections([Gated, Plain, Gone])),
    ?assertEqual(
        [{shutdown, 16#0100} || _ <- Conns],
        [
            receive
                {asked, Conn, Request} -> Request
            after 5000 -> ct:fail({not_asked, Conn})
            end
         || Conn <- Conns
        ]
    ),
    ?assertEqual(1, atomics:get(Gate, 1)),
    ?assert(is_integer(roadrunner_quic_listener:get_port(Gated))),
    ?assert(is_integer(roadrunner_quic_listener:get_port(Plain))),
    _ = [exit(Conn, kill) || Conn <- Conns],
    ok = roadrunner_quic_listener:stop(Gated),
    ok = roadrunner_quic_listener:stop(Plain).

%% A pool stopped through `roadrunner_quic_listener_sup:stop/1` has its
%% listeners ask their connections to close, all within one deadline, before
%% the supervisor shuts them down one by one. A listener so asked does not
%% ask (and wait) again as its parent shuts it down: a connection that did
%% not answer the first time would otherwise hold each listener in turn.
%% The stand-in counts the calls it gets until the listener's exit, which
%% comes after any call the listener sent it.
parent_shutdown_after_close_connections_asks_no_more(_Config) ->
    Test = self(),
    Parent = spawn(fun() ->
        {ok, L} = roadrunner_quic_listener:start_link(listener_opts(0, drain_handler())),
        Test ! {listener, L},
        receive
            shutdown -> exit(L, shutdown)
        end,
        receive
        after infinity -> ok
        end
    end),
    Listener =
        receive
            {listener, L} -> L
        end,
    Conn = spawn(fun() ->
        _ = process_flag(trap_exit, true),
        true = link(Listener),
        Test ! {linked, self()},
        count_calls(Test, Listener, 0)
    end),
    receive
        {linked, Conn} -> ok
    end,
    ?assertEqual(ok, roadrunner_quic_listener:close_connections([Listener])),
    Parent ! shutdown,
    receive
        {calls, Conn, Calls} -> ?assertEqual(1, Calls)
    after 5000 ->
        ct:fail(listener_did_not_stop)
    end.

%% A connection that answers and then ends, while another has yet to answer,
%% sends its normal exit into the wait for the rest, which takes it in stride
%% (as the listener's loop would) rather than leave it queued ahead of the
%% answers still to come. A guard: a queued exit is only rescanned, so the
%% wait ends the same either way.
close_connections_takes_an_answered_connections_end_in_stride(_Config) ->
    {Listener, _Port} = start_listener(drain_handler()),
    Answered = stand_in(Listener, reply_and_end),
    AnsweredMon = monitor(process, Answered),
    Silent = stand_in(Listener, silent),
    ?assertEqual(ok, roadrunner_quic_listener:close_connections([Listener])),
    ?assertEqual(
        [{shutdown, 16#0100}, {shutdown, 16#0100}],
        [
            receive
                {asked, Conn, Request} -> Request
            after 5000 -> ct:fail({not_asked, Conn})
            end
         || Conn <- [Answered, Silent]
        ]
    ),
    receive
        {'DOWN', AnsweredMon, process, Answered, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(answered_did_not_end)
    end,
    ?assert(is_integer(roadrunner_quic_listener:get_port(Listener))),
    true = exit(Silent, kill),
    ok = roadrunner_quic_listener:stop(Listener).

%% Count the control calls a silent stand-in gets, and report them once the
%% listener is gone.
count_calls(Test, Listener, Calls) ->
    receive
        {quic_call, _From, _Ref, {shutdown, _Code}} ->
            count_calls(Test, Listener, Calls + 1);
        {'EXIT', Listener, _Reason} ->
            Test ! {calls, self(), Calls}
    end.

%% A process linked to `Listener` as a connection is, reporting the control
%% call it gets and then answering it, dying, or staying silent.
stand_in(Listener, Answer) ->
    Test = self(),
    Pid = spawn(fun() ->
        true = link(Listener),
        Test ! {linked, self()},
        receive
            {quic_call, From, Ref, Request} ->
                Test ! {asked, self(), Request},
                case Answer of
                    reply ->
                        From ! {quic_reply, Ref, ok};
                    reply_and_end ->
                        From ! {quic_reply, Ref, ok},
                        exit(normal);
                    die ->
                        exit(gone);
                    silent ->
                        ok
                end
        end,
        receive
        after infinity -> ok
        end
    end),
    receive
        {linked, Pid} -> Pid
    end.

%% A stray gen_server:call (anything but get_port/stop) is answered with
%% {error, not_supported} so the caller fails fast instead of hanging.
unsupported_gen_call_replies_error(_Config) ->
    {Listener, _Port} = start_listener(drain_handler()),
    ?assertEqual({error, not_supported}, gen_server:call(Listener, bogus_request)),
    ok = roadrunner_quic_listener:stop(Listener).

%% A gen_server:cast is dropped; the loop survives (a later get_port answers).
gen_cast_is_ignored(_Config) ->
    {Listener, Port} = start_listener(drain_handler()),
    ok = gen_server:cast(Listener, anything),
    ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
    ok = roadrunner_quic_listener:stop(Listener).

%% The OTP system protocol works via roadrunner_loop_sys: sys:get_state returns
%% the listener's own state record.
system_message_exposes_state(_Config) ->
    {Listener, _Port} = start_listener(drain_handler()),
    State = sys:get_state(Listener),
    ?assertEqual(listener, element(1, State)),
    ok = roadrunner_quic_listener:stop(Listener).

%% A message that is neither an OTP nor a socket message parses to `ignore`
%% (handle_message's ignore clause) and is dropped; the loop survives.
stray_message_is_ignored(_Config) ->
    {Listener, Port} = start_listener(drain_handler()),
    _ = Listener ! not_a_datagram,
    ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
    ok = roadrunner_quic_listener:stop(Listener).

%% A datagram whose header cannot be classified is dropped (route's drop
%% clause), and a connection_handler that refuses (e.g. {error, max_clients})
%% does not get an owner installed (install_owner's error clause). Both are
%% driven from one ordered send: a malformed datagram, then a v1 Initial.
%% Loopback delivers the two in order to the active socket, so the handler
%% firing for the Initial proves the malformed datagram was already read and
%% routed to drop. The refusing handler also keeps the spawned connection
%% owner-less, so killing it for cleanup cannot race a set_owner_sync.
malformed_datagram_is_dropped(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {error, max_clients}
    end,
    {Listener, Port} = start_listener(Handler),
    {ok, Client} = roadrunner_quic_socket:open(0),
    %% A short-header first byte with too few bytes for the fixed 8-byte SCID:
    %% dcid/2 reports {error, truncated}, so classify -> drop.
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, <<16#40, 1, 2, 3>>),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, crafted_initial()),
    ConnPid = receive_server_conn(),
    ?assert(is_pid(ConnPid)),
    ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
    exit(ConnPid, kill),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% The connection got its process and its owner did not: the listener goes on, and
%% serves the next one.
listener_stays_without_a_process_for_the_owner(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {error, no_process}
    end,
    {Listener, Port} = start_listener(Handler),
    [
        begin
            {ok, Client} = roadrunner_quic_socket:open(0),
            ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, crafted_initial()),
            ConnPid = receive_server_conn(),
            ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
            exit(ConnPid, kill),
            ok = roadrunner_quic_socket:close(Client)
        end
     || _ <- [1, 2]
    ],
    ok = roadrunner_quic_listener:stop(Listener).

%% The shared socket runs in `{active, N}` mode, so it delivers up to ?ACTIVE_N
%% datagrams and then a `{udp_passive, _}` notice that drives handle_message's
%% `passive` branch (re-arm via activate/2). Flooding more than ?ACTIVE_N
%% malformed datagrams (each dropped) before a valid Initial proves the re-arm
%% works: the Initial lands past the first batch, so the handler firing for it
%% means a passive re-arm already ran. The refusing handler keeps the spawned
%% connection owner-less, so killing it for cleanup cannot race a set_owner_sync.
rearms_after_active_batch(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {error, max_clients}
    end,
    {Listener, Port} = start_listener(Handler),
    {ok, Client} = roadrunner_quic_socket:open(0),
    %% More than roadrunner_quic_listener's ?ACTIVE_N (100), so at least one
    %% batch boundary is crossed before the Initial is delivered.
    _ = [
        roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, <<16#40, 1, 2, 3>>)
     || _ <- lists:seq(1, 120)
    ],
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, crafted_initial()),
    ConnPid = receive_server_conn(),
    ?assert(is_pid(ConnPid)),
    ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
    exit(ConnPid, kill),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% RFC 9000 §5.2.2/§17.2.1: an unsupported-version Initial at the 1200-byte
%% floor draws a Version Negotiation reply listing the supported versions, with
%% the client's connection ids echoed swapped (the reply's destination id is the
%% client's source id, its source id is the client's destination id). No
%% connection is spawned.
sends_version_negotiation_for_unsupported_version(_Config) ->
    {Listener, Port} = start_listener(drain_handler()),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = <<1, 2, 3, 4, 5, 6, 7, 8>>,
    SCID = <<9, 9, 9>>,
    Header =
        <<16#C0, 16#FF000001:32, (byte_size(DCID)), DCID/binary, (byte_size(SCID)), SCID/binary>>,
    Initial = <<Header/binary, 0:((1200 - byte_size(Header)) * 8)>>,
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    VN =
        case roadrunner_quic_socket:recv(Client, 2000) of
            {ok, _Peer, Datagram} -> Datagram;
            Other -> ct:fail({no_version_negotiation, Other})
        end,
    <<FirstByte, 0:32, VNDcidLen, VNDcid:VNDcidLen/binary, VNScidLen, VNScid:VNScidLen/binary,
        VersionsBin/binary>> = VN,
    %% Long-header form bit and the RFC7983 fixed-bit position are both set.
    ?assertEqual(16#C0, FirstByte band 16#C0),
    ?assertEqual(SCID, VNDcid),
    ?assertEqual(DCID, VNScid),
    ?assertEqual([?QUIC_V1], [V || <<V:32>> <= VersionsBin]),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% RFC 9000 §10.3: a short-header packet for a connection the listener does
%% not have draws a Stateless Reset: smaller than the packet (§10.3.3), in
%% the short-header form, ending in the token of the packet's destination
%% id under the registry's reset key. One too small to answer (21 bytes)
%% draws nothing, which the next reply, answering a later packet, shows.
sends_stateless_reset_for_unknown_connection(_Config) ->
    Registry = roadrunner_quic_cid_registry:new(<<1:256>>),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{registry => Registry}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = crypto:strong_rand_bytes(8),
    Token = roadrunner_quic_cid_registry:reset_token(
        roadrunner_quic_cid_registry:reset_key(Registry), DCID
    ),
    Short = fun(Size) -> <<16#40, DCID/binary, 0:((Size - 9) * 8)>> end,
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Short(1200)),
    Reset = receive_datagram(Client),
    ?assert(byte_size(Reset) >= 43 andalso byte_size(Reset) =< 64),
    Skip = byte_size(Reset) - 16,
    ?assertMatch(<<0:1, 1:1, _:6, _:(Skip - 1)/binary, Token:16/binary>>, Reset),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Short(21)),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Short(30)),
    Reply = receive_datagram(Client),
    ?assertEqual(29, byte_size(Reply)),
    %% RFC 9000 §10.3.3: at most 100 resets a second. However the burst
    %% falls across a second boundary, 250 packets draw at most 200.
    _ = [
        ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Short(30))
     || _ <- lists:seq(1, 250)
    ],
    ?assert(flight_count(Client) =< 200),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% RFC 9000 §10.3, §10.3.2: the handshake id's token rides in the server's
%% transport parameters, and a listener restarted with the same secret has
%% forgotten the connection but derives the same token, so the client's
%% next packet draws a Stateless Reset the client recognises at once.
restarted_listener_resets_forgotten_connection(_Config) ->
    Secret = crypto:strong_rand_bytes(32),
    Registry = roadrunner_quic_cid_registry:new(Secret),
    {ok, First} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{registry => Registry}
    ),
    Port = roadrunner_quic_listener:get_port(First),
    {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    #{0 := SCID} = roadrunner_quic_test_conn:server_cids(Conn),
    Key = roadrunner_quic_cid_registry:reset_key(Registry),
    ?assert(
        lists:member(
            roadrunner_quic_cid_registry:reset_token(Key, SCID),
            roadrunner_quic_test_conn:reset_tokens(Conn)
        )
    ),
    {ok, ServerConn, _Backlog} = roadrunner_quic_cid_registry:lookup(Registry, SCID),
    ok = roadrunner_quic_listener:stop(First),
    exit(ServerConn, kill),
    {ok, Second} = roadrunner_quic_listener:start_link(
        (listener_opts(Port, drain_handler()))#{
            registry => roadrunner_quic_cid_registry:new(Secret)
        }
    ),
    Sid = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, Sid, ~"anyone there?", false),
    receive
        {quic_test_stateless_reset, Conn} -> ok
    after 5000 -> ct:fail(no_stateless_reset)
    end,
    ok = roadrunner_quic_test_conn:close(Conn),
    ok = roadrunner_quic_listener:stop(Second).

%% RFC 9000 §8.1.3 end to end: a connection gives the client a NEW_TOKEN
%% token, and a later Initial carrying it from the same IP address counts
%% as validated, so the server's whole first flight (made larger than three
%% times the 1200-byte Initial by a big certificate chain) goes out at once
%% instead of stopping at the anti-amplification limit. The token is good
%% once (§8.1.4), and only from the address it was issued to. A token the
%% server cannot open is no token: the handshake still completes, and one
%% carrying a good token completes too.
returning_client_token_validates_its_address(_Config) ->
    {CertChain, PrivKey} = cert_key(),
    Opts = (listener_opts(0, drain_handler()))#{
        cert_chain => CertChain ++ [binary:copy(<<0>>, 5000)],
        signer => roadrunner_quic_test_client:signer(PrivKey)
    },
    {ok, Listener} = roadrunner_quic_listener:start_link(Opts),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, First} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    [Token] = roadrunner_quic_test_conn:new_tokens(First),
    ok = roadrunner_quic_test_conn:close(First),
    ?assert(first_flight(?LOOPBACK, Port, <<>>) =< 3 * 1200),
    ?assert(first_flight(?LOOPBACK, Port, Token) > 3 * 1200),
    ?assert(first_flight(?LOOPBACK, Port, Token) =< 3 * 1200),

    {ok, Forged} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port, #{token => <<1, 0:400>>}),
    [Fresh] = roadrunner_quic_test_conn:new_tokens(Forged),
    ok = roadrunner_quic_test_conn:close(Forged),
    ?assert(first_flight({127, 0, 0, 2}, Port, Fresh) =< 3 * 1200),
    {ok, Returning} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port, #{token => Fresh}),
    ok = roadrunner_quic_test_conn:close(Returning),
    ok = roadrunner_quic_listener:stop(Listener).

%% The bytes of the server's first flight answering a client Initial from
%% `Ip` that carries `Token` and a real ClientHello, read until the server
%% falls quiet: the client sends nothing more, so a server holding to the
%% anti-amplification limit sends no more than three times its Initial.
first_flight(Ip, Port, Token) ->
    {ok, Client} = roadrunner_quic_socket:open(0, #{ip => Ip}),
    {Scheme, _PrivKey} = roadrunner_quic_test_client:key_material(),
    {ClientPub, _ClientPriv} = roadrunner_quic_test_client:gen_keypair(),
    DCID = crypto:strong_rand_bytes(8),
    SCID = crypto:strong_rand_bytes(8),
    Hello = roadrunner_quic_test_client:client_hello_framed(Scheme, ClientPub, SCID),
    Initial = roadrunner_quic_test_client:seal_initial(
        0, roadrunner_quic_keys:initial_client(DCID), [{crypto, 0, Hello}], DCID, SCID, Token
    ),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    Bytes = flight_bytes(Client),
    ok = roadrunner_quic_socket:close(Client),
    Bytes.

flight_bytes(Socket) ->
    case roadrunner_quic_socket:recv(Socket, 300) of
        {ok, _Peer, Datagram} -> byte_size(Datagram) + flight_bytes(Socket);
        {error, timeout} -> 0
    end.

%% When a spawned connection dies, the listener's monitor fires and the CID
%% registry row is dropped (delete_pid). This is proven, not merely
%% line-covered: an Initial with the dead connection's DCID is forwarded to it
%% while it lives, but once its row is gone the SAME DCID classifies as a new
%% connection and spawns a fresh one. So a different connection answering the
%% repeated Initial is direct evidence the row was removed. (delete_pid's own
%% correctness is unit-tested in roadrunner_quic_cid_registry_tests.)
%%
%% A refusing handler is used so no owner is installed (no set_owner_sync to
%% race the kill) while the connection is still spawned and registered.
conn_down_is_cleaned_up(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {error, max_clients}
    end,
    {Listener, Port} = start_listener(Handler),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = <<9, 9, 9, 9, 9, 9, 9, 9>>,
    Initial = crafted_initial(DCID),

    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    Conn1 = receive_server_conn(),

    %% Kill the connection; the listener must drop its DCID row so the next
    %% Initial with the same DCID spawns a *different* connection.
    Mon = monitor(process, Conn1),
    exit(Conn1, kill),
    receive
        {'DOWN', Mon, process, Conn1, killed} -> ok
    after 2000 ->
        ct:fail(conn_not_killed)
    end,
    Conn2 = await_respawn(Client, Port, Initial, Conn1, 25),
    ?assertNotEqual(Conn1, Conn2),

    exit(Conn2, kill),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% A connection that dies before accepting ownership does not wedge the listener
%% in set_owner_sync: its private monitor sees the death and aborts, so the loop
%% keeps serving. Without the guard the loop would block on the never-arriving
%% reply forever, a silent loss of a pool listener (no crash, no restart).
conn_death_before_set_owner_does_not_wedge(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        %% Kill the connection before returning, so set_owner_sync races a dead
        %% conn (a stand-in for the connection crashing in its own init).
        exit(ConnPid, kill),
        Test ! {killed, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    {Listener, Port} = start_listener(Handler),
    {ok, Client} = roadrunner_quic_socket:open(0),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, crafted_initial()),
    receive
        {killed, _ConnPid} -> ok
    after 2000 ->
        ct:fail(handler_not_invoked)
    end,
    %% The listener did not wedge: it still answers.
    ?assertEqual(Port, roadrunner_quic_listener:get_port(Listener)),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% Only an Initial that opens with the keys of its destination id starts a
%% connection (RFC 9000 §5.2): one that does not, or whose length runs past
%% the datagram, is dropped before the handler runs. Datagrams reach the
%% listener in the order sent, so the one connection is the last one's.
undecryptable_initial_starts_no_connection(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    Registry = roadrunner_quic_cid_registry:new(),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{registry => Registry}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    Header = fun(DCID, Length) -> <<16#C0, ?QUIC_V1:32, 8, DCID/binary, 0, 0, 1:2, Length:14>> end,
    Pad = fun(Bin) -> <<Bin/binary, 0:((1200 - byte_size(Bin)) * 8)>> end,
    Undecryptable = Pad(Header(~"no-keys1", 1000)),
    Overlong = Pad(Header(~"no-keys2", 16000)),
    DCID = ~"has-keys",
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Undecryptable),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Overlong),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, crafted_initial(DCID)),
    Conn = receive_server_conn(),
    ?assertMatch({ok, Conn, _Backlog}, roadrunner_quic_cid_registry:lookup(Registry, DCID)),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% An authentic Initial with a malformed frame does start a connection, which
%% answers it with a CONNECTION_CLOSE. The datagram is 1200 bytes, the most
%% the test socket sends in one piece.
malformed_initial_starts_a_connection(_Config) ->
    {Listener, Port} = start_listener(drain_handler()),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = crypto:strong_rand_bytes(8),
    Initial = roadrunner_quic_test_client:seal_raw(
        initial,
        0,
        roadrunner_quic_keys:initial_client(DCID),
        <<16#21, 0:(1156 * 8)>>,
        DCID,
        <<"client01">>
    ),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    Code = roadrunner_quic_error:code_int(frame_encoding_error),
    ?assertEqual(
        [{connection_close, transport, Code, 0, <<>>}],
        roadrunner_quic_test_client:frames(
            [receive_datagram(Client)],
            initial,
            #{initial => roadrunner_quic_keys:initial_server(DCID)},
            8
        )
    ),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% RFC 9000 §8.1.2: with no room for a client that is not validated (here there
%% never is) an Initial is answered with a Retry and starts nothing.
%% The client's second Initial, with the Retry's token, starts the one
%% connection, whose handshake completes: the client checks the Retry's tag
%% and the ids the server's transport parameters name (§7.3).
retry_validates_the_client_first(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{max_unvalidated => {0, ?HOUR}}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    ?assert(roadrunner_quic_test_conn:retried(Conn)),
    _ = receive_server_conn(),
    ?assertEqual([], flushed_conns()),
    ok = roadrunner_quic_test_conn:close(Conn),
    ok = roadrunner_quic_listener:stop(Listener).

%% A client back with a NEW_TOKEN token is validated already, whatever room there
%% is; and with room left no client is asked to retry.
client_with_a_token_gets_no_retry(_Config) ->
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{max_unvalidated => {0, ?HOUR}}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, First} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    [Token] = roadrunner_quic_test_conn:new_tokens(First),
    ok = roadrunner_quic_test_conn:close(First),
    {ok, Back} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port, #{token => Token}),
    ?assertNot(roadrunner_quic_test_conn:retried(Back)),
    ok = roadrunner_quic_test_conn:close(Back),
    ok = roadrunner_quic_listener:stop(Listener),

    {ok, Calm} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{max_unvalidated => {1, ?HOUR}}
    ),
    {ok, Conn} = roadrunner_quic_test_conn:connect(
        ?LOOPBACK, roadrunner_quic_listener:get_port(Calm)
    ),
    ?assertNot(roadrunner_quic_test_conn:retried(Conn)),
    ok = roadrunner_quic_test_conn:close(Conn),
    ok = roadrunner_quic_listener:stop(Calm).

%% A ClientHello in two datagrams, with no room for its handshake at the first
%% and room at the second: both draw a Retry. The second half alone would start
%% a connection the client left with the first Retry.
second_half_of_a_retried_hello_starts_nothing(_Config) ->
    {Listener, Port} = start_listener_with_room(1, ?HOUR),
    {ok, Silent} = roadrunner_quic_socket:open(0),
    Open = open_handshake(Silent, Port),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = ~"splithel",
    Half = fun(PN, Offset) ->
        Initial = roadrunner_quic_test_client:seal(
            initial,
            PN,
            roadrunner_quic_keys:initial_client(DCID),
            [{crypto, Offset, binary:copy(~"h", 1000)}],
            DCID,
            ~"client01"
        ),
        ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
        receive_datagram(Client)
    end,
    ?assertMatch(<<2#1111:4, _:4, _/binary>>, Half(0, 0)),
    %% As the connection says once its client has finished the handshake.
    Listener ! {quic_connected, Open},
    ok = until_no_retry(Port),
    _ = flushed_conns(),
    ?assertMatch(<<2#1111:4, _:4, _/binary>>, Half(1, 1000)),
    ?assertEqual([], flushed_conns()),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_socket:close(Silent),
    ok = roadrunner_quic_listener:stop(Listener).

%% With no room for another client that has not proven its address, a new one does
%% so first (RFC 9000 §8.1.2, §21.1.1.2), and is served then.
unfinished_handshakes_have_new_clients_validated_first(_Config) ->
    {Listener, Port} = start_listener_with_room(1, ?HOUR),
    {ok, Silent} = roadrunner_quic_socket:open(0),
    _ = open_handshake(Silent, Port),
    {ok, Next} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    ?assert(roadrunner_quic_test_conn:retried(Next)),
    ok = roadrunner_quic_test_conn:close(Next),
    ok = roadrunner_quic_socket:close(Silent),
    ok = roadrunner_quic_listener:stop(Listener).

%% However a handshake ends that its client does not finish, it was computed: of
%% twenty clients at a time no more than there is room for have one.
no_end_of_a_handshake_makes_room(_Config) ->
    [
        ?assertEqual({How, 3, 3}, {How, Started, Signed})
     || {How, Hello, Later} <- unfinished_handshakes(),
        {Started, Signed} <- [handshakes_of(20, 3, Hello, Later)]
    ].

%% What the first datagram of such a client holds, and what comes in a second one.
unfinished_handshakes() ->
    Close = {connection_close, transport, 0, 0, <<>>},
    [
        {silent, {[], []}, []},
        {closed_at_once, {[], [Close]}, []},
        {closed_next, {[], []}, [Close]},
        {broken_at_once, {[], [{stream, 0, 0, ~"x", true}]}, []},
        {broken_next, {[], []}, [handshake_done]},
        {acknowledged, {[{max_idle_timeout, 1}], []}, [{ack, 0, 0, 0, [], undefined}]}
    ].

%% How many connections `Count` such clients start where there is room for `Max`, and
%% how many times the server signs for them.
handshakes_of(Count, Max, {Params, Frames}, Later) ->
    {Listener, Port} = start_listener_with_room(Max, ?HOUR),
    Sign = {roadrunner_quic_tls_auth, build_certificate_verify, 2},
    1 = erlang:trace(Listener, true, [call, set_on_spawn]),
    1 = erlang:trace_pattern(Sign, true, [global]),
    {ok, Client} = roadrunner_quic_socket:open(0),
    Send = fun(DCID, PN, Sent) ->
        Keys = roadrunner_quic_keys:initial_client(DCID),
        Datagram = roadrunner_quic_test_client:seal(initial, PN, Keys, Sent, DCID, ~"client01"),
        ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Datagram)
    end,
    {Pub, _Priv} = roadrunner_quic_test_client:gen_keypair(),
    Hello = roadrunner_quic_test_client:client_hello_framed(#{
        scheme => 16#0804,
        key_shares => [{16#001D, Pub}],
        client_scid => ~"client01",
        transport_params => Params
    }),
    Started = lists:append([
        begin
            DCID = crypto:strong_rand_bytes(8),
            Send(DCID, 0, [{crypto, 0, Hello} | Frames]),
            Conns = started_or_retried(Client),
            [Send(DCID, 1, Later) || _ <- Conns, Later =/= []],
            Conns
        end
     || _ <- lists:seq(1, Count)
    ]),
    Signed = length(Started) - length(lists:filter(fun(Conn) -> not signed(Conn) end, Started)),
    1 = erlang:trace_pattern(Sign, false, [global]),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener),
    {length(Started), Signed}.

%% The connection that a first Initial starts, or none when a Retry answers it.
started_or_retried(Client) ->
    receive
        {server_conn, Conn} -> [Conn]
    after 0 ->
        case roadrunner_quic_socket:recv(Client, 10) of
            {ok, _Peer, <<2#1111:4, _:4, _/binary>>} -> [];
            _ -> started_or_retried(Client)
        end
    end.

signed(Conn) ->
    receive
        {trace, Conn, call, {roadrunner_quic_tls_auth, build_certificate_verify, _}} -> true
    after 5000 -> false
    end.

%% A client that did not finish its handshake makes room once its time is over.
the_period_makes_room(_Config) ->
    {Listener, Port} = start_listener_with_room(1, 300),
    {ok, Silent} = roadrunner_quic_socket:open(0),
    _ = open_handshake(Silent, Port),
    ok = until_no_retry(Port),
    ok = roadrunner_quic_socket:close(Silent),
    ok = roadrunner_quic_listener:stop(Listener).

%% A client that is connected keeps nobody else from starting at once, however
%% long it stays.
a_finished_handshake_makes_room(_Config) ->
    Test = self(),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, fun(_ConnPid) -> {ok, spawn_link(fun() -> forward(Test) end)} end))#{
            max_unvalidated => {1, ?HOUR}
        }
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    Conns = [
        begin
            {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
            %% The connection tells its listener first, then its owner.
            receive
                {forwarded, {quic, _ConnPid, {connected, _}}} -> Conn
            end
        end
     || _ <- [1, 2, 3]
    ],
    ?assertEqual(
        [false, false, false], [roadrunner_quic_test_conn:retried(Conn) || Conn <- Conns]
    ),
    [ok = roadrunner_quic_test_conn:close(Conn) || Conn <- Conns],
    ok = roadrunner_quic_listener:stop(Listener).

%% A client that has proven its address and then says no more is at its address, so
%% it keeps nobody else from starting at once. It gets its token from a listener that
%% asks everybody, and shows it to one that has room for one client not validated.
a_validated_client_takes_no_room(_Config) ->
    Registry = roadrunner_quic_cid_registry:new(),
    {Asking, AskingPort} = start_listener_with_room(0, ?HOUR, #{registry => Registry}),
    {Listener, Port} = start_listener_with_room(1, ?HOUR, #{registry => Registry}),
    {ok, Client} = roadrunner_quic_socket:open(0),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, AskingPort, crafted_initial(~"original")),
    Datagram = receive_datagram(Client),
    Retry = binary:part(Datagram, 0, byte_size(Datagram) - 16),
    {ok, ?QUIC_V1, SCID, RetrySCID} = roadrunner_quic_packet:long_header_info(Retry),
    HeaderLen = 7 + byte_size(SCID) + byte_size(RetrySCID),
    <<_:HeaderLen/binary, Token/binary>> = Retry,
    ok = roadrunner_quic_socket:send(
        Client,
        ?LOOPBACK,
        Port,
        roadrunner_quic_test_client:seal_initial(
            1, roadrunner_quic_keys:initial_client(RetrySCID), [ping], RetrySCID, SCID, Token
        )
    ),
    _ = receive_server_conn(),
    {ok, Next} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    ?assertNot(roadrunner_quic_test_conn:retried(Next)),
    ok = roadrunner_quic_test_conn:close(Next),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Asking),
    ok = roadrunner_quic_listener:stop(Listener).

%% The listener serves every client, so it only checks that a first Initial
%% is authentic and leaves its frames, of which a large datagram holds tens
%% of thousands, to the connection.
first_initial_is_not_decoded_by_the_listener(_Config) ->
    {Listener, Port} = start_listener(drain_handler()),
    1 = erlang:trace(Listener, true, [call]),
    1 = erlang:trace_pattern({roadrunner_quic_frame, decode_all, 1}, true, [global]),
    {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    Delivered = erlang:trace_delivered(Listener),
    receive
        {trace_delivered, Listener, Delivered} -> ok
    end,
    1 = erlang:trace_pattern({roadrunner_quic_frame, decode_all, 1}, false, [global]),
    ?assertEqual(
        [],
        receive
            {trace, Listener, call, Call} -> [Call]
        after 0 -> []
        end
    ),
    ok = roadrunner_quic_test_conn:close(Conn),
    ok = roadrunner_quic_listener:stop(Listener).

%% RFC 9000 §8.1.3: an Initial with a Retry token that is not good (here one
%% sent to another port) is closed with INVALID_TOKEN, and starts nothing.
invalid_retry_token_is_refused(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    Registry = roadrunner_quic_cid_registry:new(),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{registry => Registry}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    {ok, {_Ip, ClientPort}} = roadrunner_quic_socket:sockname(Client),
    DCID = ~"retryscd",
    Token = roadrunner_quic_token:new_retry(
        roadrunner_secret:reveal(roadrunner_quic_cid_registry:token_key(Registry)),
        {?LOOPBACK, ClientPort bxor 1},
        DCID,
        ~"original"
    ),
    Initial = roadrunner_quic_test_client:seal_initial(
        0, roadrunner_quic_keys:initial_client(DCID), [ping], DCID, ~"client01", Token
    ),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    Code = roadrunner_quic_error:code_int(invalid_token),
    ?assertEqual(
        [{connection_close, transport, Code, 0, <<>>}],
        roadrunner_quic_test_client:frames(
            [receive_datagram(Client)],
            initial,
            #{initial => roadrunner_quic_keys:initial_server(DCID)},
            8
        )
    ),
    ?assertEqual([], flushed_conns()),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% A valid Initial with a token over the 512 bytes a server token can take is
%% a client without one: here, with no budget left, it is sent a Retry and
%% starts nothing.
token_too_long_to_be_ours_is_none(_Config) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{max_unvalidated => {0, ?HOUR}}
    ),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    DCID = ~"longtokn",
    Initial = roadrunner_quic_test_client:seal_initial(
        0,
        roadrunner_quic_keys:initial_client(DCID),
        [ping],
        DCID,
        ~"client01",
        binary:copy(~"t", 513)
    ),
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    ?assertMatch(<<2#1111:4, _:4, _/binary>>, receive_datagram(Client)),
    ?assertEqual([], flushed_conns()),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% A listener routes through an INJECTED registry (the pool's shared table), not
%% a private one: a datagram for a connection id registered in the injected
%% table is forwarded to that connection. This is what lets a SO_REUSEPORT pool
%% route a datagram landing on any listener to the owning connection.
uses_injected_registry(_Config) ->
    Registry = roadrunner_quic_cid_registry:new(),
    DCID = <<1, 2, 3, 4, 5, 6, 7, 8>>,
    ok = roadrunner_quic_cid_registry:register_pair(
        Registry, DCID, <<9, 9, 9, 9, 9, 9, 9, 9>>, self(), roadrunner_quic_backlog:new()
    ),
    Opts = (listener_opts(0, drain_handler()))#{registry => Registry},
    {ok, Listener} = roadrunner_quic_listener:start_link(Opts),
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    %% A short-header (1-RTT) datagram whose destination id is the registered id.
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, <<16#40, DCID/binary, 0>>),
    receive
        {quic_datagram, _Peer, _Bytes} -> ok
    after 2000 ->
        ct:fail(not_forwarded_via_injected_registry)
    end,
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_quic_listener:stop(Listener).

%% A connection far behind has room for a full flow-control window of 1200-byte
%% packets and not for much more: what comes past that is dropped and counted,
%% by whichever of its ids it comes, until the connection catches up.
what_waits_for_a_connection_is_limited(_Config) ->
    Test = self(),
    Registry = roadrunner_quic_cid_registry:new(),
    Backlog = roadrunner_quic_backlog:new(),
    Behind = spawn_link(fun() -> behind(Test, Backlog) end),
    ok = roadrunner_quic_cid_registry:register_pair(
        Registry, ~"behind01", ~"behind02", Behind, Backlog
    ),
    Dropped = atomics:new(1, []),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{registry => Registry, dropped_datagrams => Dropped}
    ),
    Send = flooder(Listener, Registry),
    ok = Send(~"behind01", 1200, 2000),
    Waiting = queue_length(Behind),
    ?assert(Waiting * 1200 >= 1048576),
    ?assert(Waiting * 1200 =< 2 * 1048576),
    ?assertEqual(2000 - Waiting, atomics:get(Dropped, 1)),
    ok = Send(~"behind02", 1200, 10),
    ?assertEqual(Waiting, queue_length(Behind)),
    ?assertEqual(2010 - Waiting, atomics:get(Dropped, 1)),
    Behind ! {Test, catch_up},
    receive
        {Behind, caught_up} -> ok
    end,
    %% Small ones take more than their bytes, and are counted with that.
    ok = Send(~"behind02", 30, 8000),
    Small = queue_length(Behind),
    ?assert(Small >= 100),
    ?assert(Small * 424 =< 2 * 1048576),
    unlink(Behind),
    exit(Behind, kill),
    ok = roadrunner_quic_listener:stop(Listener).

%% Connections that are all far behind get no more than 16 MB together, with
%% what each datagram takes besides its bytes. The others still get theirs.
what_waits_for_all_connections_is_limited(_Config) ->
    Test = self(),
    Registry = roadrunner_quic_cid_registry:new(),
    Behind = [
        begin
            Backlog = roadrunner_quic_backlog:new(),
            Pid = spawn_link(fun() -> behind(Test, Backlog) end),
            CID = <<"behind", N:16>>,
            ok = roadrunner_quic_cid_registry:register_pair(
                Registry, CID, <<"spare-", N:16>>, Pid, Backlog
            ),
            {CID, Pid}
        end
     || N <- lists:seq(1, 10)
    ],
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, drain_handler()))#{registry => Registry}
    ),
    Send = flooder(Listener, Registry),
    ok = lists:foreach(fun({CID, _Pid}) -> ok = Send(CID, 1200, 1500) end, Behind),
    Waiting = [queue_length(Pid) || {_CID, Pid} <- Behind],
    Far = [Length * 1624 || Length <- Waiting, Length * 1624 > 32768],
    ?assert(lists:sum(Far) =< 16777216),
    ?assert(lists:sum(Far) > 16777216 - 2 * 1048576),
    ?assert(lists:min(Waiting) >= 20),
    lists:foreach(
        fun({_CID, Pid}) ->
            unlink(Pid),
            exit(Pid, kill)
        end,
        Behind
    ),
    ok = roadrunner_quic_listener:stop(Listener).

%% A connection that was far behind goes on where it was once it catches up,
%% with nothing of the flood left in its count.
a_connection_far_behind_catches_up(_Config) ->
    Test = self(),
    Registry = roadrunner_quic_cid_registry:new(),
    Handler = fun(_ConnPid) ->
        Owner = spawn(fun() -> forward(Test) end),
        Test ! {owner, Owner},
        {ok, Owner}
    end,
    Dropped = atomics:new(1, []),
    {ok, Listener} = roadrunner_quic_listener:start_link(
        (listener_opts(0, Handler))#{registry => Registry, dropped_datagrams => Dropped}
    ),
    Send = flooder(Listener, Registry),
    {ok, Conn} = roadrunner_quic_test_conn:connect(
        ?LOOPBACK, roadrunner_quic_listener:get_port(Listener)
    ),
    #{0 := SCID} = roadrunner_quic_test_conn:server_cids(Conn),
    {ok, ServerConn, Backlog} = roadrunner_quic_cid_registry:lookup(Registry, SCID),
    ?assertEqual(0, atomics:get(Dropped, 1)),
    true = erlang:suspend_process(ServerConn),
    ok = Send(SCID, 1200, 2000),
    ?assert(atomics:get(Dropped, 1) > 0),
    true = erlang:resume_process(ServerConn),
    Sid = roadrunner_quic_test_conn:open_bidi(Conn),
    ok = roadrunner_quic_test_conn:send(Conn, Sid, ~"still here", true),
    receive
        {forwarded, {quic, ServerConn, {stream_data, Sid, ~"still here", true}}} -> ok
    after 10000 -> ct:fail(connection_did_not_catch_up)
    end,
    ok = until_nothing_waits(ServerConn, Backlog),
    ok = roadrunner_quic_test_conn:close(Conn),
    receive
        {owner, Owner} -> exit(Owner, kill)
    after 0 -> ok
    end,
    ok = roadrunner_quic_listener:stop(Listener).

%% =============================================================================
%% Helpers
%% =============================================================================

%% A connection's process that leaves its datagrams waiting until told.
behind(Test, Backlog) ->
    receive
        {Test, catch_up} ->
            ok = take_all(Backlog),
            Test ! {self(), caught_up},
            behind(Test, Backlog)
    end.

take_all(Backlog) ->
    receive
        {quic_datagram, _Peer, Datagram} ->
            ok = roadrunner_quic_backlog:taken(byte_size(Datagram), Backlog),
            take_all(Backlog)
    after 0 -> ok
    end.

queue_length(Pid) ->
    {message_queue_len, Length} = process_info(Pid, message_queue_len),
    Length.

%% Sends short-header packets nobody can open for a connection id, and returns
%% once the listener has dealt with all of them. They go 50 at a time, which
%% the socket has room for, and behind each lot comes one for an id that
%% routes to the test, which the listener reaches last.
flooder(Listener, Registry) ->
    Port = roadrunner_quic_listener:get_port(Listener),
    {ok, Client} = roadrunner_quic_socket:open(0),
    Backlog = roadrunner_quic_backlog:new(),
    ok = roadrunner_quic_cid_registry:register_pair(
        Registry, ~"lot-over", ~"lot-done", self(), Backlog
    ),
    fun(CID, Size, Count) -> flood(Client, Port, Backlog, short_packet(CID, Size), Count) end.

flood(_Client, _Port, _Backlog, _Packet, 0) ->
    ok;
flood(Client, Port, Backlog, Packet, Count) ->
    Lot = min(50, Count),
    lists:foreach(
        fun(Datagram) -> ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Datagram) end,
        lists:duplicate(Lot, Packet) ++ [short_packet(~"lot-over", 30)]
    ),
    receive
        {quic_datagram, _Peer, <<16#40, "lot-over", _/binary>> = Datagram} ->
            ok = roadrunner_quic_backlog:taken(byte_size(Datagram), Backlog)
    after 5000 -> ct:fail(listener_did_not_get_there)
    end,
    flood(Client, Port, Backlog, Packet, Count - Lot).

short_packet(CID, Size) ->
    <<16#40, CID/binary, 0:((Size - 1 - byte_size(CID)) * 8)>>.

%% Waits until the connection has taken every datagram that came for it. The
%% suite's time limit ends this if its count never gets there.
until_nothing_waits(Conn, Backlog) ->
    _State = sys:get_state(Conn),
    case atomics:get(Backlog, 1) of
        0 -> ok;
        _ -> until_nothing_waits(Conn, Backlog)
    end.

%% A listener where so many clients not validated may start in so many milliseconds
%% without finishing. It reports its connections.
start_listener_with_room(Max, Period) ->
    start_listener_with_room(Max, Period, #{}).

start_listener_with_room(Max, Period, Opts) ->
    Test = self(),
    Handler = fun(ConnPid) ->
        Test ! {server_conn, ConnPid},
        {ok, spawn(fun drain/0)}
    end,
    {ok, Listener} = roadrunner_quic_listener:start_link(
        maps:merge((listener_opts(0, Handler))#{max_unvalidated => {Max, Period}}, Opts)
    ),
    {Listener, roadrunner_quic_listener:get_port(Listener)}.

%% The connection of a client that says no more after its first Initial.
open_handshake(Socket, Port) ->
    ok = roadrunner_quic_socket:send(Socket, ?LOOPBACK, Port, crafted_initial()),
    receive_server_conn().

%% Waits until a new client starts at once. The suite's time limit ends this if
%% none ever does.
until_no_retry(Port) ->
    {ok, Conn} = roadrunner_quic_test_conn:connect(?LOOPBACK, Port),
    Retried = roadrunner_quic_test_conn:retried(Conn),
    ok = roadrunner_quic_test_conn:close(Conn),
    case Retried of
        false ->
            ok;
        true ->
            timer:sleep(20),
            until_no_retry(Port)
    end.

start_listener(Handler) ->
    {ok, Listener} = roadrunner_quic_listener:start_link(listener_opts(0, Handler)),
    Port = roadrunner_quic_listener:get_port(Listener),
    {Listener, Port}.

%% The next datagram the client socket reads.
receive_datagram(Socket) ->
    case roadrunner_quic_socket:recv(Socket, 2000) of
        {ok, _Peer, Datagram} -> Datagram;
        Other -> ct:fail({no_datagram, Other})
    end.

%% The datagrams the socket reads until the sender falls quiet.
flight_count(Socket) ->
    case roadrunner_quic_socket:recv(Socket, 300) of
        {ok, _Peer, _Datagram} -> 1 + flight_count(Socket);
        {error, timeout} -> 0
    end.

%% The connection pid reported by a spawn-signalling connection_handler.
receive_server_conn() ->
    receive
        {server_conn, Pid} -> Pid
    after 2000 ->
        ct:fail(handler_not_invoked)
    end.

%% The connection pids reported so far.
flushed_conns() ->
    receive
        {server_conn, Pid} -> [Pid | flushed_conns()]
    after 0 -> []
    end.

%% Resend an Initial until a *different* connection answers it. While the dead
%% connection's DCID row lingers the Initial forwards to it (no new spawn, no
%% signal); once the row is dropped the same DCID spawns a fresh connection. So
%% a different pid answering is direct proof the row was removed. Bounded, so a
%% genuine cleanup failure fails the case rather than looping forever.
await_respawn(_Client, _Port, _Initial, _Old, 0) ->
    ct:fail(cid_row_not_cleaned_up);
await_respawn(Client, Port, Initial, Old, Attempts) ->
    ok = roadrunner_quic_socket:send(Client, ?LOOPBACK, Port, Initial),
    receive
        {server_conn, New} when New =/= Old -> New
    after 200 ->
        await_respawn(Client, Port, Initial, Old, Attempts - 1)
    end.

listener_opts(Port, Handler) ->
    {CertChain, PrivKey} = cert_key(),
    #{
        port => Port,
        cert_chain => CertChain,
        signer => roadrunner_quic_test_client:signer(PrivKey),
        alpn => ~"h3",
        transport_params => roadrunner_quic_transport_params:new([
            {initial_max_data, 1048576},
            {initial_max_stream_data_bidi_local, 262144},
            {initial_max_stream_data_bidi_remote, 262144},
            {initial_max_stream_data_uni, 262144},
            {initial_max_streams_bidi, 100},
            {initial_max_streams_uni, 100},
            {max_idle_timeout, 30000}
        ]),
        connection_handler => Handler
    }.

%% A handler returning a process that swallows the connection's emitted events,
%% so a real handshake can run to completion.
drain_handler() ->
    fun(_ConnPid) -> {ok, spawn(fun drain/0)} end.

drain() ->
    receive
        _ -> drain()
    end.

%% An owner that hands every connection event on to the test process.
forward(Test) ->
    receive
        Message ->
            Test ! {forwarded, Message},
            forward(Test)
    end.

%% A valid client Initial with a fresh 8-byte DCID, at the RFC 9000 §14.1
%% 1200-byte floor, so the listener spawns for it; it carries only a PING, so
%% the spawned connection idles.
crafted_initial() ->
    crafted_initial(crypto:strong_rand_bytes(8)).

crafted_initial(DCID) ->
    roadrunner_quic_test_client:seal(
        initial, 0, roadrunner_quic_keys:initial_client(DCID), [ping], DCID, ~"client01"
    ).

cert_key() ->
    Opts = roadrunner_test_certs:server_opts(),
    {cert, CertDer} = lists:keyfind(cert, 1, Opts),
    {key, {KeyType, KeyDer}} = lists:keyfind(key, 1, Opts),
    {[CertDer], public_key:der_decode(KeyType, KeyDer)}.
