-module(roadrunner_acceptor_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% Acceptor wired into roadrunner_listener — hand off to roadrunner_conn.
%% =============================================================================

acceptor_serves_request_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(acceptor_test_serves, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(acceptor_test_serves)
        end,
        fun(_) -> ok = roadrunner_listener:stop(acceptor_test_serves) end, fun(Port) ->
            {"connection is accepted, served, then closed", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                Reply = recv_until_closed(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                ok = gen_tcp:close(Sock)
            end}
        end}.

acceptor_serves_multiple_connections_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(acceptor_test_loop, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(acceptor_test_loop)
        end,
        fun(_) -> ok = roadrunner_listener:stop(acceptor_test_loop) end, fun(Port) ->
            {"three sequential requests are all served", fun() ->
                lists:foreach(
                    fun(_) ->
                        {ok, Sock} = gen_tcp:connect(
                            {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                        ),
                        ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                        Reply = recv_until_closed(Sock),
                        ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                        ok = gen_tcp:close(Sock)
                    end,
                    lists:seq(1, 3)
                )
            end}
        end}.

acceptor_processes_carry_listener_name_and_index_label_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(
                acceptor_test_labels, #{
                    port => 0, num_acceptors => 3, routes => roadrunner_hello_handler
                }
            ),
            acceptor_test_labels
        end,
        fun(Name) -> ok = roadrunner_listener:stop(Name) end, fun(Name) ->
            {"acceptor pool labels include listener name + 1-based index", fun() ->
                ?assertEqual(
                    [
                        {roadrunner_acceptor, Name, 1},
                        {roadrunner_acceptor, Name, 2},
                        {roadrunner_acceptor, Name, 3}
                    ],
                    lists:sort([await_label(A) || A <- acceptor_pids(Name)])
                )
            end}
        end}.

%% An acceptor sets its label as the first thing it does, but the listener does
%% not wait for that.
await_label(Pid) ->
    case proc_lib:get_label(Pid) of
        undefined ->
            true = erlang:yield(),
            await_label(Pid);
        Label ->
            Label
    end.

conn_process_carries_listener_name_and_peer_label_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(conn_test_labels, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            {conn_test_labels, roadrunner_listener:port(conn_test_labels)}
        end,
        fun({Name, _}) -> ok = roadrunner_listener:stop(Name) end, fun({Name, Port}) ->
            {"conn label is {roadrunner_conn, ListenerName, Peer} once peername is known", fun() ->
                %% Connect but don't send — the conn enters its recv loop
                %% holding the request_timeout (default 30s) so we have
                %% time to inspect its label.
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Tiny grace for the spawn → set_label race.
                ok = wait_for_conn_label(Name, 50, 20),
                ConnLabels = matching_labels(roadrunner_conn, Name),
                ?assertMatch([{roadrunner_conn, Name, {{127, 0, 0, 1}, _}}], ConnLabels),
                gen_tcp:close(Sock)
            end}
        end}.

acceptor_retries_on_transient_accept_error_test() ->
    %% Accepting on a connected (non-listen) socket fails with a transient
    %% error (einval here, standing in for emfile descriptor exhaustion). The
    %% acceptor must report it via telemetry and keep looping, NOT exit and
    %% leave the listener silently deaf. Closing the socket then yields
    %% {error, closed}, which ends the loop cleanly.
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(LSock),
    {ok, CSock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = {?MODULE, make_ref()},
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, listener, accept_error],
        fun(_Event, _Measure, Meta, _Cfg) -> Self ! {accept_error, Meta} end,
        undefined
    ),
    {ok, Pid} = roadrunner_acceptor:start_link(
        {gen_tcp, CSock},
        roadrunner_test_proto_opts:new(#{
            listener_name => acceptor_test_accept_error, tls_handshake_timeout => 5000
        }),
        1
    ),
    receive
        {accept_error, Meta} ->
            ?assertEqual(acceptor_test_accept_error, maps:get(listener_name, Meta)),
            ?assertNotEqual(closed, maps:get(reason, Meta))
    after 2000 ->
        error(no_accept_error_telemetry)
    end,
    %% Survived the transient error.
    ?assert(is_process_alive(Pid)),
    %% Closing the socket turns the next accept into {error, closed} → exit.
    MRef = watch(Pid),
    ok = gen_tcp:close(CSock),
    receive
        {'DOWN', MRef, process, Pid, normal} -> ok
    after 2000 ->
        error(acceptor_did_not_stop)
    end,
    ok = telemetry:detach(HandlerId),
    ok = gen_tcp:close(LSock).

%% A TLS listen socket holds the listener's options. It is an argument of what
%% fails here.
acceptor_crash_does_not_show_its_socket_test() ->
    _ = process_flag(trap_exit, true),
    {ok, Pid} = roadrunner_acceptor:start_link(
        {no_transport, ~"a key"},
        roadrunner_test_proto_opts:new(#{
            listener_name => acceptor_test_crash, tls_handshake_timeout => 5000
        }),
        1
    ),
    receive
        {'EXIT', Pid, Reason} ->
            ?assertMatch({function_clause, [{roadrunner_transport, accept, 1, _} | _]}, Reason)
    after 2000 ->
        error(acceptor_did_not_crash)
    end.

acceptor_ends_when_its_socket_closed_between_two_accepts_test() ->
    %% Erlang's `socket` backend answers an accept made after the close with
    %% `einval`, not `closed`. The acceptor has to end then too, or it would
    %% retry for ever after its listener is gone.
    {ok, LSock} = gen_tcp:listen(0, [{inet_backend, socket}, binary, {active, false}]),
    ok = gen_tcp:close(LSock),
    {ok, Pid} = roadrunner_acceptor:start_link(
        {gen_tcp, LSock},
        roadrunner_test_proto_opts:new(#{
            listener_name => acceptor_test_closed_between, tls_handshake_timeout => 5000
        }),
        1
    ),
    MRef = erlang:monitor(process, Pid),
    receive
        %% `noproc` when it ended before the monitor was set.
        {'DOWN', MRef, process, Pid, Reason} -> ?assert(lists:member(Reason, [normal, noproc]))
    after 2000 ->
        error(acceptor_did_not_stop)
    end.

a_tls_socket_whose_options_are_gone_is_closed_test() ->
    %% `ssl` keeps the listen socket's options in a process that ends with
    %% it. A client accepted right before the close finds it gone, and the
    %% call into it exits. Here the process alone is ended.
    {ok, _} = application:ensure_all_started(ssl),
    Before = supervisor:which_children(ssl_listen_tracker_sup),
    {ok, LSock} = ssl:listen(0, roadrunner_test_certs:server_opts()),
    [{_, Tracker, _, _}] = supervisor:which_children(ssl_listen_tracker_sup) -- Before,
    MRef = erlang:monitor(process, Tracker),
    true = exit(Tracker, kill),
    receive
        {'DOWN', MRef, process, Tracker, _} -> ok
    end,
    {ok, {_, Port}} = ssl:sockname(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ?assertEqual({error, closed}, roadrunner_transport:accept({ssl, LSock})),
    ok = gen_tcp:close(Client),
    ok = ssl:close(LSock).

listen_socket_closed_test() ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    Socket = {gen_tcp, LSock},
    ?assert(roadrunner_acceptor:listen_socket_closed(closed, Socket)),
    ?assertNot(roadrunner_acceptor:listen_socket_closed(emfile, Socket)),
    ?assertNot(roadrunner_acceptor:listen_socket_closed(einval, Socket)),
    ok = gen_tcp:close(LSock),
    ?assert(roadrunner_acceptor:listen_socket_closed(einval, Socket)).

hand_over_to_a_connection_that_a_drain_ended_test() ->
    %% The drain reached the connection before its socket did, so it closed
    %% the socket and ended. The acceptor goes on: a crash here would take
    %% down the listener that is draining.
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(LSock),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    {ok, Sock} = gen_tcp:accept(LSock, 1000),
    %% The slot the acceptor took for the connection.
    Slots = counters:new(1, []),
    ok = counters:add(Slots, 1, 1),
    {ok, Conn} = roadrunner_conn:start(
        {gen_tcp, Sock},
        roadrunner_test_proto_opts:new(#{
            listener_name => acceptor_test_hand_over,
            tls_handshake_timeout => 5000,
            client_counter => Slots
        })
    ),
    MRef = erlang:monitor(process, Conn),
    Conn ! {roadrunner_drain, erlang:monotonic_time(millisecond)},
    receive
        {'DOWN', MRef, process, Conn, normal} -> ok
    after 2000 ->
        error(connection_did_not_end)
    end,
    ?assertEqual(ok, roadrunner_acceptor:hand_over({gen_tcp, Sock}, Conn, shoot)),
    ?assertEqual(0, counters:get(Slots, 1)),
    [ok = gen_tcp:close(S) || S <- [Client, LSock]],
    ok.

accept_error_class_test() ->
    %% Per-connection failures retry immediately; resource exhaustion
    %% and unknowns back off. Exhaustive over the classifier's clauses.
    ?assertEqual(retry, roadrunner_acceptor:accept_error_class(econnaborted)),
    ?assertEqual(backoff, roadrunner_acceptor:accept_error_class(emfile)),
    ?assertEqual(backoff, roadrunner_acceptor:accept_error_class(enfile)),
    ?assertEqual(backoff, roadrunner_acceptor:accept_error_class(system_limit)),
    ?assertEqual(backoff, roadrunner_acceptor:accept_error_class(einval)).

pace_after_error_test() ->
    %% `retry` goes straight back to accept; `backoff` sits out the
    %% pause first.
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual(ok, roadrunner_acceptor:pace_after_error(retry)),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 50),
    ?assertEqual(ok, roadrunner_acceptor:pace_after_error(backoff)),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 100).

acceptor_hands_tls_sockets_off_before_the_handshake_test() ->
    %% The acceptor takes a TLS socket pre-handshake and hands it to a
    %% conn, which runs the handshake itself. A garbage ClientHello
    %% therefore never touches the acceptor: the conn reports it as a
    %% `{handshake, _}` accept_error and gives the slot back, while the
    %% acceptor keeps accepting and reserves plain `closed` (the listen
    %% socket going away) for its clean exit.
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    ServerOpts =
        roadrunner_test_certs:server_opts() ++
            [binary, {active, false}, {reuseaddr, true}],
    {ok, LSock} = roadrunner_transport:listen_tls(0, ServerOpts),
    {ok, Port} = roadrunner_transport:port(LSock),
    Self = self(),
    HandlerId = {?MODULE, make_ref()},
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, listener, accept_error],
        fun(_Event, _Measure, Meta, _Cfg) -> Self ! {accept_error, Meta} end,
        undefined
    ),
    Counter = counters:new(1, [write_concurrency]),
    {ok, Pid} = roadrunner_acceptor:start_link(
        LSock,
        roadrunner_test_proto_opts:new(#{
            listener_name => acceptor_test_tls_noise,
            tls_handshake_timeout => 5000,
            proxy_protocol => false,
            client_counter => Counter,
            max_clients => 10,
            graceful_drain => false,
            handler_spawn_opts => [{fullsweep_after, 0}]
        }),
        1
    ),
    %% Plain-HTTP bytes can't form a TLS hello — the conn's handshake fails.
    {ok, Noise} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Noise, ~"GET / HTTP/1.1\r\n\r\n"),
    receive
        {accept_error, Meta} ->
            ?assertEqual(acceptor_test_tls_noise, maps:get(listener_name, Meta)),
            ?assertMatch({handshake, _}, maps:get(reason, Meta))
    after 5000 ->
        error(no_handshake_error_telemetry)
    end,
    ok = gen_tcp:close(Noise),
    %% The slot taken at accept is released by the failing conn.
    ok = wait_for_counter(Counter, 0, 200),
    %% Survived the noise connection.
    ?assert(is_process_alive(Pid)),
    %% Closing the listen socket ends the loop cleanly.
    MRef = watch(Pid),
    ok = roadrunner_transport:close(LSock),
    receive
        {'DOWN', MRef, process, Pid, normal} -> ok
    after 2000 ->
        error(acceptor_did_not_stop)
    end,
    ok = telemetry:detach(HandlerId).

%% The emulator holds a monitor back until the caller waits. Closing a socket is no wait, and
%% could end the process before that knows of the monitor.
watch(Pid) ->
    MRef = monitor(process, Pid),
    true = erlang:yield(),
    MRef.

priority_after_test() ->
    %% Exhaustive over the transition table: a rejection at `max_clients`
    %% drops to `normal`, the next admitted connection goes back to `high`,
    %% and `fixed` (accept_priority => normal) never moves.
    ?assertEqual(high, roadrunner_acceptor:priority_after(admitted, high)),
    ?assertEqual(high, roadrunner_acceptor:priority_after(admitted, normal)),
    ?assertEqual(normal, roadrunner_acceptor:priority_after(rejected, high)),
    ?assertEqual(normal, roadrunner_acceptor:priority_after(rejected, normal)),
    ?assertEqual(fixed, roadrunner_acceptor:priority_after(admitted, fixed)),
    ?assertEqual(fixed, roadrunner_acceptor:priority_after(rejected, fixed)).

over_allowance_test() ->
    %% What a socket holds up to 8 KB does not count; the rest does.
    ?assertEqual(0, roadrunner_acceptor:over_allowance(0)),
    ?assertEqual(0, roadrunner_acceptor:over_allowance(8192)),
    ?assertEqual(1, roadrunner_acceptor:over_allowance(8193)),
    ?assertEqual(122880, roadrunner_acceptor:over_allowance(131072)).

next_skip_test() ->
    %% After a socket that counted nothing, the next seven go unchecked;
    %% after one that counted bytes, the next is checked too.
    ?assertEqual(7, roadrunner_acceptor:next_skip(0)),
    ?assertEqual(0, roadrunner_acceptor:next_skip(1)).

turn_due_test() ->
    %% A turn is due once 2 MB more were counted since the last one.
    ?assertNot(roadrunner_acceptor:turn_due(0, 0)),
    ?assertNot(roadrunner_acceptor:turn_due(2097151, 0)),
    ?assert(roadrunner_acceptor:turn_due(2097152, 0)),
    ?assertNot(roadrunner_acceptor:turn_due(4194303, 2097152)),
    ?assert(roadrunner_acceptor:turn_due(4194304, 2097152)).

turn_allowed_test() ->
    ?assert(roadrunner_acceptor:turn_allowed(-5, -5)),
    ?assert(roadrunner_acceptor:turn_allowed(-4, -5)),
    ?assertNot(roadrunner_acceptor:turn_allowed(-6, -5)).

next_turn_test() ->
    %% The acceptor gets half of what its last turn took.
    ?assertEqual(-900, roadrunner_acceptor:next_turn(-900, -900)),
    ?assertEqual(150_000, roadrunner_acceptor:next_turn(0, 100_000)),
    ?assertEqual(-50, roadrunner_acceptor:next_turn(-350, -150)).

queued_where_the_kernel_does_not_tell_test() ->
    %% As for `held/2` below: only Linux tells, and only a plain-TCP listen
    %% socket is asked. A real one is covered in
    %% roadrunner_accept_steps_SUITE.
    ?assertEqual(0, roadrunner_acceptor:queued({gen_tcp, undefined}, {unix, darwin})),
    ?assertEqual(0, roadrunner_acceptor:queued({gen_tcp, undefined}, {win32, nt})),
    ?assertEqual(0, roadrunner_acceptor:queued({ssl, undefined}, {unix, linux})),
    ?assertEqual(0, roadrunner_acceptor:queued({fake, self()}, {unix, linux})).

held_where_the_kernel_does_not_tell_test() ->
    %% Only Linux reports what a socket holds, and only a plain-TCP socket is
    %% asked: off Linux, on TLS and on the test transport it is 0, with no
    %% socket call. A real socket on Linux is covered in
    %% roadrunner_accept_steps_SUITE.
    ?assertEqual(0, roadrunner_acceptor:held({gen_tcp, undefined}, {unix, darwin})),
    ?assertEqual(0, roadrunner_acceptor:held({gen_tcp, undefined}, {win32, nt})),
    ?assertEqual(0, roadrunner_acceptor:held({ssl, undefined}, {unix, linux})),
    ?assertEqual(0, roadrunner_acceptor:held({fake, self()}, {unix, linux})).

acceptor_priority_follows_the_max_clients_cap_test_() ->
    %% The acceptor sets its priority before it starts or closes a
    %% connection, so each client-visible step below (a response, a close)
    %% is the sync point for the priority check that follows it.
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(acceptor_test_priority_cap, #{
                port => 0,
                num_acceptors => 1,
                max_clients => 1,
                routes => roadrunner_keepalive_handler
            }),
            acceptor_test_priority_cap
        end,
        fun(Name) -> ok = roadrunner_listener:stop(Name) end, fun(Name) ->
            {"high while admitting, normal after a rejection at the cap, high again", fun() ->
                Port = roadrunner_listener:port(Name),
                [Acceptor] = acceptor_pids(Name),
                %% Admitted: served, and the acceptor runs at high priority.
                First = connect_and_get(Port),
                ?assertEqual({priority, high}, process_info(Acceptor, priority)),
                %% Over the cap: closed without a response, and the
                %% acceptor dropped to normal priority.
                {ok, Over} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ?assertEqual({error, closed}, gen_tcp:recv(Over, 0, 2000)),
                ?assertEqual({priority, normal}, process_info(Acceptor, priority)),
                ?assertMatch(#{rejected := 1}, roadrunner_listener:info(Name)),
                %% Free the slot: the first conn exits on close.
                [Conn] = conn_pids(Name),
                MRef = erlang:monitor(process, Conn),
                ok = gen_tcp:close(First),
                receive
                    {'DOWN', MRef, process, Conn, _} -> ok
                after 2000 -> error(conn_did_not_exit)
                end,
                %% Admitted again: back at high priority.
                Next = connect_and_get(Port),
                ?assertEqual({priority, high}, process_info(Acceptor, priority)),
                ok = gen_tcp:close(Next),
                ok = gen_tcp:close(Over)
            end}
        end}.

acceptor_priority_normal_stays_normal_test_() ->
    {setup,
        fun() ->
            {ok, _} = roadrunner_listener:start_link(acceptor_test_priority_normal, #{
                port => 0,
                num_acceptors => 1,
                max_clients => 1,
                accept_priority => normal,
                routes => roadrunner_keepalive_handler
            }),
            acceptor_test_priority_normal
        end,
        fun(Name) -> ok = roadrunner_listener:stop(Name) end, fun(Name) ->
            {"accept_priority => normal stays normal through admits and rejections", fun() ->
                Port = roadrunner_listener:port(Name),
                [Acceptor] = acceptor_pids(Name),
                First = connect_and_get(Port),
                ?assertEqual({priority, normal}, process_info(Acceptor, priority)),
                {ok, Over} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ?assertEqual({error, closed}, gen_tcp:recv(Over, 0, 2000)),
                ?assertEqual({priority, normal}, process_info(Acceptor, priority)),
                ?assertMatch(#{rejected := 1}, roadrunner_listener:info(Name)),
                ok = gen_tcp:close(First),
                ok = gen_tcp:close(Over)
            end}
        end}.

%% --- helpers ---

%% Connect, send one keep-alive GET and read the response head, leaving
%% the connection open (it holds its `max_clients` slot).
connect_and_get(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Sock, 0, 2000),
    Sock.

conn_pids(Name) ->
    [
        P
     || P <- processes(),
        L <- [proc_lib:get_label(P)],
        is_tuple(L),
        element(1, L) =:= roadrunner_conn,
        tuple_size(L) >= 2,
        element(2, L) =:= Name
    ].

%% The listener's own list of its acceptors, the last field of its state. One
%% that has just started may not have its label yet.
acceptor_pids(Name) ->
    State = sys:get_state(Name),
    maps:keys(element(tuple_size(State), State)).

%% Poll the live-connection counter until it reads `Expected`; the slot
%% release runs after the accept_error event, so the first read can race it.
wait_for_counter(_Counter, Expected, 0) ->
    error({counter_never_reached, Expected});
wait_for_counter(Counter, Expected, Attempts) ->
    case counters:get(Counter, 1) of
        Expected ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_counter(Counter, Expected, Attempts - 1)
    end.

%% Poll until we see a refined `{roadrunner_conn, Name, Peer}` label or run
%% out of attempts. Avoids a fixed `timer:sleep` race on slow CI.
wait_for_conn_label(_Name, _Sleep, 0) ->
    error(no_conn_label);
wait_for_conn_label(Name, Sleep, Attempts) ->
    case matching_labels(roadrunner_conn, Name) of
        [{roadrunner_conn, Name, {_, _}}] ->
            ok;
        _ ->
            timer:sleep(Sleep),
            wait_for_conn_label(Name, Sleep, Attempts - 1)
    end.

matching_labels(Tag, Name) ->
    [
        L
     || P <- processes(),
        L <- [proc_lib:get_label(P)],
        is_tuple(L),
        element(1, L) =:= Tag,
        tuple_size(L) >= 2,
        element(2, L) =:= Name
    ].

recv_until_closed(Sock) ->
    recv_until_closed(Sock, <<>>).

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc;
        {error, _} -> Acc
    end.

%% =============================================================================
%% A connection that no process can be started for.
%% =============================================================================

gives_the_place_back_and_ends_without_a_process_test() ->
    [
        begin
            Counter = counters:new(1, [write_concurrency]),
            ok = counters:add(Counter, 1, 3),
            ProtoOpts = roadrunner_test_proto_opts:new(#{client_counter => Counter}),
            {Pid, Ref} = spawn_monitor(fun() ->
                roadrunner_acceptor:with_process(
                    fun() -> error(system_limit) end, Place, ProtoOpts
                )
            end),
            receive
                {'DOWN', Ref, process, Pid, Reason} ->
                    ?assertEqual(
                        {Place, {shutdown, {no_process, system_limit}}}, {Place, Reason}
                    )
            end,
            ?assertEqual({Place, Left}, {Place, counters:get(Counter, 1)})
        end
     || {Place, Left} <- [{has_place, 2}, {no_place, 3}]
    ].

other_errors_of_a_start_are_a_fault_test() ->
    ?assertError(
        badarg,
        roadrunner_acceptor:with_process(
            fun() -> error(badarg) end, has_place, roadrunner_test_proto_opts:new(#{})
        )
    ),
    ?assertEqual(
        started,
        roadrunner_acceptor:with_process(
            fun() -> started end, has_place, roadrunner_test_proto_opts:new(#{})
        )
    ).

may_leave_socket_test() ->
    Tls = {ssl, no_listen_socket},
    ?assert(roadrunner_acceptor:may_leave_socket(system_limit, Tls)),
    ?assert(roadrunner_acceptor:may_leave_socket({badmatch, {error, any}}, Tls)),
    [
        ?assertNot(roadrunner_acceptor:may_leave_socket(Reason, Tls))
     || Reason <- [econnaborted, emfile, enfile]
    ],
    ?assertNot(roadrunner_acceptor:may_leave_socket(system_limit, {gen_tcp, no_listen_socket})).

%% `ssl` raises what it cannot start, or answers with it. Either way it may have left
%% the accepted socket to the acceptor, which ends with it.
ends_after_a_failed_tls_accept_test() ->
    Trap = process_flag(trap_exit, true),
    {ok, Pid} = roadrunner_acceptor:start_link(
        {ssl, no_listen_socket}, roadrunner_test_proto_opts:new(#{}), 1
    ),
    receive
        {'EXIT', Pid, Reason} -> ?assertMatch({shutdown, {no_process, _}}, Reason)
    after 5000 -> error(still_there)
    end,
    process_flag(trap_exit, Trap).
