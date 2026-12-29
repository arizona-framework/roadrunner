-module(roadrunner_listener_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% start_link/2 + stop/1 + port/1
%% =============================================================================

listener_lifecycle_test_() ->
    {setup,
        fun() ->
            Name = listener_test_one,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            {Name, Pid}
        end,
        fun({Name, _Pid}) ->
            ok = roadrunner_listener:stop(Name)
        end,
        fun({Name, Pid}) ->
            [
                {"start_link returns alive pid",
                    ?_assert(is_pid(Pid) andalso is_process_alive(Pid))},
                {"port/1 returns a non-zero ephemeral port",
                    ?_assert(roadrunner_listener:port(Name) > 0)},
                {"two consecutive port/1 calls return the same value",
                    ?_assertEqual(roadrunner_listener:port(Name), roadrunner_listener:port(Name))}
            ]
        end}.

listener_accepts_tcp_handshake_test_() ->
    {setup,
        fun() ->
            Name = listener_test_handshake,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            roadrunner_listener:port(Name)
        end,
        fun(_Port) ->
            ok = roadrunner_listener:stop(listener_test_handshake)
        end,
        fun(Port) ->
            {"client can complete TCP handshake to the bound port", fun() ->
                {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
                ok = gen_tcp:close(Sock)
            end}
        end}.

listener_stops_releases_port_test_() ->
    {setup,
        fun() ->
            Name = listener_test_release,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            Port = roadrunner_listener:port(Name),
            ok = roadrunner_listener:stop(Name),
            Port
        end,
        fun(_) -> ok end, fun(Port) ->
            {"connecting to a stopped listener fails", fun() ->
                Result = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 200
                ),
                ?assertMatch({error, _}, Result)
            end}
        end}.

listener_listen_failure_returns_error_test() ->
    %% Bind listener A to an ephemeral port, then try to bind B to the
    %% same port — second listen() must fail with eaddrinuse.
    {ok, _} = roadrunner_listener:start_link(listener_test_busy_a, #{
        port => 0, num_listen_sockets => 2, routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(listener_test_busy_a),
    process_flag(trap_exit, true),
    Result = roadrunner_listener:start_link(listener_test_busy_b, #{
        port => Port, num_listen_sockets => 2, routes => roadrunner_hello_handler
    }),
    ?assertMatch({error, _}, Result),
    ok = roadrunner_listener:stop(listener_test_busy_a).

listener_ignores_unknown_cast_test() ->
    {ok, _} = roadrunner_listener:start_link(listener_test_cast, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    gen_server:cast(listener_test_cast, surprise),
    %% Process must still answer call/1 — proves it survived the cast.
    ?assert(roadrunner_listener:port(listener_test_cast) > 0),
    ok = roadrunner_listener:stop(listener_test_cast).

listener_honors_num_acceptors_opt_test() ->
    %% Explicit override exercises the opt path (default is exercised by
    %% every other listener test).
    {ok, _} = roadrunner_listener:start_link(listener_test_pool, #{
        port => 0,
        num_acceptors => 3,
        routes => roadrunner_hello_handler
    }),
    ?assert(roadrunner_listener:port(listener_test_pool) > 0),
    ok = roadrunner_listener:stop(listener_test_pool).

listener_port_sharing_test() ->
    %% `SO_REUSEPORT` spreads a port's connections on Linux with the `inet`
    %% backend, and with the `socket` one from OTP 29 (its `gen_tcp` raises
    %% `badarg` for `reuseport` before); `SO_REUSEPORT_LB` on FreeBSD with
    %% the `inet` one only.
    Sharing = fun roadrunner_listener:port_sharing/2,
    ?assertEqual({reuseport, true}, Sharing({unix, linux}, inet)),
    ?assertEqual(socket_backend_sharing(), Sharing({unix, linux}, socket)),
    ?assertEqual({reuseport_lb, true}, Sharing({unix, freebsd}, inet)),
    ?assertEqual(none, Sharing({unix, freebsd}, socket)),
    ?assertEqual(none, Sharing({unix, darwin}, inet)),
    ?assertEqual(none, Sharing({win32, nt}, inet)).

-if(?OTP_RELEASE >= 29).
socket_backend_sharing() -> {reuseport, true}.
-else.
socket_backend_sharing() -> none.
-endif.

listener_checked_sharing_test() ->
    %% Sharing needs the `socket` module the port check binds through; a
    %% listener that wants one socket keeps one and shares nothing.
    Shared = {reuseport, true},
    ?assertEqual({Shared, 4}, roadrunner_listener:checked_sharing(Shared, 4, true)),
    ?assertEqual({none, 1}, roadrunner_listener:checked_sharing(Shared, 4, false)),
    ?assertEqual({none, 1}, roadrunner_listener:checked_sharing(Shared, 1, true)),
    ?assertEqual({none, 1}, roadrunner_listener:checked_sharing(Shared, 1, false)),
    ?assertEqual({none, 1}, roadrunner_listener:checked_sharing(none, 1, true)).

listener_listen_sockets_test() ->
    %% Ten acceptors on 24 schedulers. `auto` binds 4 where the port can be
    %% shared, except on a TLS listener without a PROXY header first, and
    %% their queues have room for 1024 clients per acceptor. A count is taken
    %% as given, with 1024 for each. One where the port cannot be shared, and
    %% for a Unix domain socket, whatever the setting.
    Shared = {reuseport, true},
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    Sockets = fun(Opts, Sharing) -> roadrunner_listener:listen_sockets(Opts, Sharing, 10, 24) end,
    ?assertEqual({4, 2560}, Sockets(#{}, Shared)),
    ?assertEqual({4, 2560}, Sockets(#{num_listen_sockets => auto}, Shared)),
    ?assertEqual({2, 1024}, Sockets(#{num_listen_sockets => 2}, Shared)),
    ?assertEqual({1, 1024}, Sockets(Tls, Shared)),
    ?assertEqual({3, 1024}, Sockets(Tls#{num_listen_sockets => 3}, Shared)),
    ?assertEqual({4, 2560}, Sockets(Tls#{proxy_protocol => true}, Shared)),
    ?assertEqual({1, 1024}, Sockets(Tls#{proxy_protocol => false}, Shared)),
    ?assertEqual({1, 1024}, Sockets(#{num_listen_sockets => 8}, none)),
    ?assertEqual({1, 1024}, Sockets(#{}, none)),
    ?assertEqual(
        {1, 1024}, Sockets(#{ip => {local, ~"/tmp/rr.sock"}, num_listen_sockets => 8}, Shared)
    ).

listener_auto_listen_sockets_test() ->
    %% One for every six schedulers, and never more than there are acceptors
    %% (10 by default, or one per scheduler on a small machine). The room for
    %% waiting clients is 1024 per acceptor in all, on every machine.
    ?assertEqual(
        [{1, 1024}, {1, 4096}, {1, 10240}, {2, 5120}, {4, 2560}, {10, 1024}, {10, 1024}],
        [
            roadrunner_listener:listen_sockets(
                #{}, {reuseport, true}, min(10, Schedulers), Schedulers
            )
         || Schedulers <- [1, 4, 11, 12, 24, 64, 128]
        ]
    ),
    ?assertEqual(1, roadrunner_listener:auto_listen_sockets(1, 64)),
    ?assertEqual(21, roadrunner_listener:auto_listen_sockets(100, 128)).

listener_honors_socket_backlog_opt_test() ->
    %% A custom `socket_backlog` must flow into `gen_tcp:listen` (the
    %% default path is exercised by every other listener test). Bind with
    %% an explicit backlog and serve one request through the socket to
    %% prove the listen option was accepted, not just stored.
    Name = listener_test_backlog,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        socket_backlog => 2048,
        routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 1000),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
    ok = gen_tcp:close(Sock),
    ok = roadrunner_listener:stop(Name).

listener_honors_ip_opt_test() ->
    %% A custom `ip` must flow into `gen_tcp:listen` and bind that
    %% interface. Bind loopback on an ephemeral port and serve one
    %% request through the socket to prove the listen option was
    %% accepted, not just stored.
    Name = listener_test_ip,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        ip => {127, 0, 0, 1},
        routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 1000),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
    ok = gen_tcp:close(Sock),
    ok = roadrunner_listener:stop(Name).

listener_honors_recv_buffer_opt_test() ->
    %% A custom `recv_buffer` must flow into `gen_tcp:listen` as the socket
    %% `buffer` (the default path is exercised by every other listener test).
    %% Bind with an explicit buffer and serve one request through the socket
    %% to prove the listen option was accepted, not just stored.
    Name = listener_test_recv_buffer,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        recv_buffer => 16384,
        routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 1000),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
    ok = gen_tcp:close(Sock),
    ok = roadrunner_listener:stop(Name).

%% =============================================================================
%% notify_drain/2 (soft drain — broadcast without stopping the listener)
%% =============================================================================

notify_drain_reaches_registered_members_test() ->
    %% Register this process in a running listener's drain registry so
    %% the broadcast reaches it, then call notify_drain and assert the
    %% message lands.
    Name = listener_test_notify_drain,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    try
        ok = roadrunner_listener:register_for_drain(Name, self()),
        Deadline = erlang:monotonic_time(millisecond) + 30000,
        ok = roadrunner_listener:notify_drain(Name, Deadline),
        receive
            {roadrunner_drain, Deadline} -> ok
        after 200 ->
            ?assert(false)
        end
    after
        ok = roadrunner_listener:stop(Name)
    end.

notify_drain_with_no_members_is_noop_test() ->
    %% Empty registry — just confirms the call returns ok and doesn't crash.
    Name = listener_test_notify_drain_empty,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    ?assertEqual(
        ok, roadrunner_listener:notify_drain(Name, erlang:monotonic_time(millisecond) + 30000)
    ),
    ok = roadrunner_listener:stop(Name).

notify_drain_on_unknown_listener_exits_test() ->
    %% Like any call into a listener that is not running.
    ?assertExit(
        {noproc, _},
        roadrunner_listener:notify_drain(
            listener_test_notify_drain_missing, erlang:monotonic_time(millisecond) + 30000
        )
    ),
    ?assertExit(
        {noproc, _},
        roadrunner_listener:register_for_drain(listener_test_notify_drain_missing, self())
    ).

%% =============================================================================
%% info/1
%% =============================================================================

slot_reconciliation_releases_a_killed_conn_once_test() ->
    %% A conn killed without its exit path leaves its slot counted: one tick
    %% gives it back and says so, and the next finds nothing more to give.
    Name = listener_test_reap,
    {ok, _} = roadrunner_test_event_handler:start(),
    Ref = telemetry_test:attach_event_handlers(self(), [[roadrunner, listener, slots_reconciled]]),
    {Listener, Table} = start_reaped(Name),
    {ok, Alive} = gen_tcp:connect({127, 0, 0, 1}, roadrunner_listener:port(Name), [binary]),
    Kept = await_row(Table, []),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, roadrunner_listener:port(Name), [binary]),
    ok = kill_and_wait(await_row(Table, [Kept])),
    ?assertMatch(#{active_clients := 2}, roadrunner_listener:info(Name)),
    Listener ! reconcile_slots,
    ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(Name)),
    ?assertEqual([{Kept, undefined}], ets:tab2list(Table)),
    receive
        {[roadrunner, listener, slots_reconciled], Ref, _, Metadata} ->
            ?assertMatch(
                #{listener_name := Name, released := 1, counter_was := 2, live_conns_bounded := 1},
                Metadata
            )
    end,
    Listener ! reconcile_slots,
    ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(Name)),
    ok = telemetry:detach(Ref),
    ok = gen_tcp:close(Client),
    ok = gen_tcp:close(Alive),
    ok = roadrunner_listener:stop(Name).

slot_reconciliation_leaves_a_conn_ending_normally_alone_test() ->
    %% A conn on its exit path has left the registry and is about to give
    %% its slot back, tick after tick: the reaper must not do it as well.
    Name = listener_test_reap_leaving,
    {Listener, _Table} = start_reaped(Name),
    ProtoOpts = element(4, sys:get_state(Listener)),
    Close = roadrunner_conn:close_opts(ProtoOpts),
    true = roadrunner_conn:try_acquire_slot(ProtoOpts),
    ok = roadrunner_conn:register_for_drain(self(), ProtoOpts),
    ok = roadrunner_conn:unregister_for_drain(Close),
    lists:foreach(
        fun(_) ->
            Listener ! reconcile_slots,
            ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(Name))
        end,
        lists:seq(1, 3)
    ),
    ok = roadrunner_conn:release_slot(Close),
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(Name)),
    ok = roadrunner_listener:stop(Name).

slot_reconciliation_leaves_out_registered_processes_test() ->
    %% A process added with `register_for_drain/2` holds no slot: alive it
    %% does not hide a killed conn's, and dead it gives none back, though its
    %% row goes. A conn that adds itself is a conn still.
    Name = listener_test_reap_registered,
    {Listener, Table} = start_reaped(Name),
    {ok, Client} = gen_tcp:connect({127, 0, 0, 1}, roadrunner_listener:port(Name), [binary]),
    Conn = await_row(Table, []),
    ok = roadrunner_listener:register_for_drain(Name, self()),
    ok = roadrunner_listener:register_for_drain(Name, Conn),
    Dead = spawn(fun() -> ok end),
    ok = kill_and_wait(Dead),
    ok = roadrunner_listener:register_for_drain(Name, Dead),
    Listener ! reconcile_slots,
    ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(Name)),
    ?assertEqual(lists:sort([self(), Conn]), registered(Table)),
    ok = kill_and_wait(Conn),
    Listener ! reconcile_slots,
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(Name)),
    ?assertEqual([self()], registered(Table)),
    ok = gen_tcp:close(Client),
    ok = roadrunner_listener:stop(Name).

%% A listener whose reaper ticks only when a test sends it one, and its
%% drain registry.
start_reaped(Name) ->
    {ok, Listener} = roadrunner_listener:start_link(Name, #{
        port => 0,
        slot_reconciliation => #{interval => 3600000},
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = element(4, sys:get_state(Listener)),
    {Listener, roadrunner_test_proto_opts:get(drain_table, ProtoOpts)}.

registered(Table) ->
    lists:sort([Pid || {Pid, _} <- ets:tab2list(Table)]).

%% The one registered process not in `Known`, once it is there.
await_row(Table, Known) ->
    case registered(Table) -- Known of
        [Pid] ->
            Pid;
        [] ->
            erlang:yield(),
            await_row(Table, Known)
    end.

kill_and_wait(Pid) ->
    Mon = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Mon, process, Pid, _Reason} -> ok
    end.

listener_threads_hibernate_after_into_proto_opts_test() ->
    %% `hibernate_after` listener opt must thread into proto_opts so
    %% `roadrunner_conn_loop` reads it and routes the recv path through
    %% the active-mode hibernation branch. Verified by reaching into
    %% the listener state and checking the proto_opts map.
    Name = listener_test_hibernate_after,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        hibernate_after => 5000,
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual(5000, maps:get(hibernate_after, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_threads_ws_buffer_into_proto_opts_test() ->
    %% Unset `ws.recv_buffer` adapts from 4 KB, or the socket's
    %% `idle_recv_buffer` when that is smaller, up to the listener's
    %% `recv_buffer` (64 KB by default); an explicit `ws.recv_buffer` stays
    %% fixed.
    Cases = [
        {#{}, {adaptive, 4096, 65536}},
        {#{recv_buffer => 32768}, {adaptive, 4096, 32768}},
        {#{recv_buffer => 2048}, {adaptive, 2048, 2048}},
        {#{idle_recv_buffer => 2048}, {adaptive, 2048, 65536}},
        {#{ws => #{recv_buffer => 4096}}, 4096}
    ],
    lists:foreach(
        fun({Extra, Expected}) ->
            Name = listener_test_ws_buffer,
            {ok, ListenerPid} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
            ?assertEqual(Expected, maps:get(ws_buffer, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        Cases
    ).

listener_threads_ws_compress_into_proto_opts_test() ->
    %% Off by default; `true` and a map resolve to the full zlib settings.
    Cases = [
        {#{}, false},
        {#{ws => #{compress => true}}, #{
            server_window_bits => 15, client_window_bits => 15, mem_level => 8
        }},
        {#{ws => #{compress => #{server_window_bits => 12, mem_level => 4}}}, #{
            server_window_bits => 12, client_window_bits => 15, mem_level => 4
        }}
    ],
    lists:foreach(
        fun({Extra, Expected}) ->
            Name = listener_test_ws_compress,
            {ok, ListenerPid} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
            ?assertEqual(Expected, maps:get(ws_compress, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        Cases
    ).

listener_resolves_max_lingering_test() ->
    %% Unset is 256 whatever `max_clients` is; a number is taken as is.
    lists:foreach(
        fun({Extra, Expected}) ->
            Name = listener_test_max_lingering,
            {ok, _} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            ?assertMatch(
                #{max_lingering := Expected, lingering := 0, lingers_skipped := 0},
                roadrunner_listener:info(Name)
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {#{}, 256},
            {#{max_clients => 100}, 256},
            {#{max_clients => 65536}, 256},
            {#{max_lingering => 3}, 3},
            {#{max_clients => 65536, max_lingering => 1024}, 1024}
        ]
    ).

listener_rejects_invalid_max_lingering_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Max) ->
            R = roadrunner_listener:start_link(listener_test_max_lingering_invalid, #{
                port => 0, max_lingering => Max, routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, max_lingering, Max}, _Stack}}, R)
        end,
        [0, -1, 16#80000000, infinity, auto]
    ).

%% Each top-level option refuses a value outside its type: an atom or a
%% binary compares above every integer, so a cap given as one would
%% otherwise cap nothing.
listener_rejects_invalid_max_content_length_test() ->
    rejects(max_content_length, [foo, -1, infinity, ~"10MB", 1.5]).

listener_rejects_invalid_min_bytes_per_second_test() ->
    rejects(min_bytes_per_second, [foo, -1, 1.5]).

listener_rejects_invalid_hibernate_after_test() ->
    rejects(hibernate_after, [foo, 0, -1, 16#100000000]).

listener_rejects_invalid_max_clients_test() ->
    rejects(max_clients, [foo, 0, infinity]).

listener_rejects_invalid_max_concurrent_requests_test() ->
    rejects(max_concurrent_requests, [foo, 0, -1]).

listener_rejects_invalid_num_acceptors_test() ->
    rejects(num_acceptors, [foo, 0]).

listener_rejects_invalid_num_listen_sockets_test() ->
    rejects(num_listen_sockets, [foo, 0, -1, 1.5]).

listener_rejects_invalid_socket_backlog_test() ->
    rejects(socket_backlog, [foo, 0, -1]).

%% The `inet` backend passes on 16 bits, so 65536 would be a queue of 0.
socket_backlog_is_capped_on_the_inet_backend_test() ->
    ?assertEqual(65535, roadrunner_listener:backlog(#{socket_backlog => 65535}, inet)),
    ?assertEqual(65535, roadrunner_listener:backlog(#{socket_backlog => 65536}, inet)),
    ?assertEqual(65536, roadrunner_listener:backlog(#{socket_backlog => 65536}, socket)).

inet_backend_test() ->
    %% Any value but `socket` means `inet`, as for `gen_tcp`.
    Before = application:get_env(kernel, inet_backend),
    Backends = lists:map(
        fun(Value) ->
            ok = application:set_env(kernel, inet_backend, Value),
            roadrunner_listener:inet_backend()
        end,
        [socket, inet, undefined, nonsense]
    ),
    ok = application:unset_env(kernel, inet_backend),
    Unset = roadrunner_listener:inet_backend(),
    case Before of
        {ok, Value} -> ok = application:set_env(kernel, inet_backend, Value);
        undefined -> ok
    end,
    ?assertEqual([socket, inet, inet, inet], Backends),
    ?assertEqual(inet, Unset).

listener_rejects_invalid_log_test() ->
    rejects(log, [
        foo,
        [{query, true}],
        #{query => foo},
        #{query => 1},
        #{unknown => true},
        #{redact => foo},
        #{max_crash_size => 0},
        #{max_crash_size => -1},
        #{max_crash_size => 1.5},
        #{max_crash_size => foo},
        #{max_crash_size => 1 bsl 50}
    ]).

%% The error has the wrong key, and not the ones that are right.
listener_names_the_wrong_key_of_log_test() ->
    process_flag(trap_exit, true),
    ?assertMatch(
        {error, {{invalid_listener_opt, log, #{querry := true} = Wrong}, _}} when
            map_size(Wrong) =:= 1,
        roadrunner_listener:start_link(listener_test_wrong_log_key, #{
            port => 0,
            routes => roadrunner_hello_handler,
            log => #{query => true, querry => true}
        })
    ).

listener_rejects_invalid_graceful_drain_test() ->
    rejects(graceful_drain, [foo, 1]).

listener_rejects_invalid_body_buffering_test() ->
    rejects(body_buffering, [foo, true]).

listener_rejects_invalid_port_test() ->
    rejects(port, [foo, -1, 65536]).

listener_rejects_invalid_ip_test() ->
    rejects(ip, [foo, "127.0.0.1", {1, 2, 3}, {local, 1}, {remote, x}]).

%% `infinity`, as for `ws.hibernate_after`, is never: the same as unset.
listener_hibernate_after_infinity_is_off_test() ->
    Name = listener_test_hibernate_infinity,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, hibernate_after => infinity, routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(#{hibernate_after := 0}, ProtoOpts),
    ok = roadrunner_listener:stop(Name).

listener_rejects_invalid_tls_test() ->
    rejects(tls, [foo]).

%% Not a list, for a routed listener and a single-handler one.
listener_rejects_invalid_middlewares_test() ->
    rejects(middlewares, [foo, #{}]),
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_invalid_top_level, #{
        port => 0, middlewares => foo, routes => [{~"/", roadrunner_hello_handler}]
    }),
    ?assertMatch({error, {{invalid_listener_opt, middlewares, foo}, _Stack}}, R).

%% The values each takes at its limits still start a listener.
listener_accepts_valid_top_level_opts_test() ->
    {ok, _} = roadrunner_listener:start_link(listener_test_valid_top_level, #{
        port => 0,
        ip => {127, 0, 0, 1},
        max_content_length => 0,
        min_bytes_per_second => 0,
        hibernate_after => 1,
        max_clients => 1,
        max_concurrent_requests => infinity,
        num_acceptors => 1,
        socket_backlog => 1,
        graceful_drain => false,
        body_buffering => manual,
        routes => roadrunner_hello_handler
    }),
    ok = roadrunner_listener:stop(listener_test_valid_top_level).

rejects(Key, Values) ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(
                listener_test_invalid_top_level,
                maps:merge(#{port => 0, routes => roadrunner_hello_handler}, #{Key => Bad})
            ),
            ?assertMatch({error, {{invalid_listener_opt, Key, Bad}, _Stack}}, R)
        end,
        Values
    ).

listener_rejects_invalid_ws_compress_test() ->
    %% zlib's raw deflate takes windows 9..15, raw inflate 8..15, and
    %% memLevel 1..9; anything else, or an unknown key, refuses to start.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Compress) ->
            R = roadrunner_listener:start_link(listener_test_ws_compress_invalid, #{
                port => 0, ws => #{compress => Compress}, routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, ws, _}, _Stack}}, R)
        end,
        [
            #{server_window_bits => 8},
            #{server_window_bits => 16},
            #{client_window_bits => 7},
            #{mem_level => 0},
            #{mem_level => 10},
            #{mem_level => bad},
            #{level => 9},
            'maybe'
        ]
    ).

listener_threads_protocols_into_proto_opts_test() ->
    %% `protocols => [http2]` listener opt threads into proto_opts so
    %% the dispatch helper `roadrunner_conn_loop:h2c_only/1` can read
    %% it and route plaintext connections to the h2 conn loop without
    %% an ALPN check.
    Name = listener_test_protocols_h2,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [http2],
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual([http2], maps:get(protocols, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_protocols_default_is_http1_only_test() ->
    %% Default for `protocols` is `[http1]`; plaintext listeners stay
    %% h1-only unless explicitly opted in.
    Name = listener_test_protocols_default,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual([http1], maps:get(protocols, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_threads_handler_spawn_defaults_into_proto_opts_test() ->
    %% With no `handler_spawn` opt the listener fills the flattened
    %% `handler_spawn_opts` proto_opts key from the default
    %% `{fullsweep_after, 0}` (reclaim the per-conn response heap instead
    %% of hoarding it as old-gen garbage across keep-alive requests).
    Name = listener_test_handler_spawn_default,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual([{fullsweep_after, 0}], maps:get(handler_spawn_opts, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_threads_custom_handler_spawn_into_proto_opts_test() ->
    %% A custom `handler_spawn` map is flattened to the top-level
    %% proto_opts key the spawn sites read directly (no nested lookup
    %% on the hot path), mirroring the `ws` / `http2` flattening. Options
    %% the caller sets win over the defaults for the same key.
    Name = listener_test_handler_spawn_custom,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        handler_spawn => #{
            opts => [{fullsweep_after, 20}, {min_bin_vheap_size, 1024}]
        },
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual(
        [{fullsweep_after, 20}, {min_bin_vheap_size, 1024}],
        lists:sort(maps:get(handler_spawn_opts, ProtoOpts))
    ),
    ok = roadrunner_listener:stop(Name).

listener_handler_spawn_opts_keep_unset_defaults_test() ->
    %% Setting one spawn option must not drop the others. Dropping
    %% `fullsweep_after` alone roughly doubles a listener's memory, and
    %% nothing in a config asking for a heap hint would explain it.
    Name = listener_test_handler_spawn_merge,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        handler_spawn => #{opts => [{min_bin_vheap_size, 1024}]},
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    Merged = maps:get(handler_spawn_opts, ProtoOpts),
    ?assert(lists:member({min_bin_vheap_size, 1024}, Merged)),
    ?assert(lists:member({fullsweep_after, 0}, Merged)),
    ok = roadrunner_listener:stop(Name).

listener_handler_spawn_opts_allow_overriding_gc_default_test() ->
    %% The escape hatch: naming `fullsweep_after` explicitly replaces the
    %% default rather than merging alongside it, so a service that would
    %% rather spend memory than sweep can have the emulator's own
    %% generational behaviour.
    Name = listener_test_handler_spawn_override,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        handler_spawn => #{opts => [{fullsweep_after, 65535}]},
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual([{fullsweep_after, 65535}], maps:get(handler_spawn_opts, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_accepts_http1_tuple_form_test() ->
    %% `{http1, #{}}` is the explicit tuple shape — an empty map keeps
    %% the defaults. Normalizes to the same internal `[http1]` atom list
    %% as the bare-atom form.
    Name = listener_test_protocols_http1_tuple,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http1, #{}}],
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual([http1], maps:get(protocols, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_threads_http1_limits_into_proto_opts_test() ->
    %% Custom `{http1, #{...}}` limits flatten to the `http1_*` proto_opts
    %% keys the conn loop reads.
    Name = listener_test_http1_limits,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [
            {http1, #{
                max_request_line => 16384,
                max_header_line => 16384,
                max_header_block => 65536,
                max_header_count => 250,
                linger_timeout => 0
            }}
        ],
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual(16384, maps:get(http1_max_request_line, ProtoOpts)),
    ?assertEqual(16384, maps:get(http1_max_header_line, ProtoOpts)),
    ?assertEqual(65536, maps:get(http1_max_header_block, ProtoOpts)),
    ?assertEqual(250, maps:get(http1_max_header_count, ProtoOpts)),
    %% `0` turns lingering off, unlike the size caps' floor of 1.
    ?assertEqual(0, maps:get(http1_linger_timeout, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_http2_max_header_list_size_threads_into_proto_opts_test() ->
    %% An explicit `max_header_list_size` flattens through verbatim;
    %% omitting it derives `2 * max_header_block` so raising the encoded
    %% cap lifts the decoded gate too.
    Explicit = listener_test_h2_hls_explicit,
    {ok, P1} = roadrunner_listener:start_link(Explicit, #{
        port => 0,
        protocols => [{http2, #{max_header_list_size => 50000}}],
        routes => roadrunner_hello_handler
    }),
    PO1 = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(P1))),
    ?assertEqual(50000, maps:get(http2_max_header_list_size, PO1)),
    ok = roadrunner_listener:stop(Explicit),
    Derived = listener_test_h2_hls_derived,
    {ok, P2} = roadrunner_listener:start_link(Derived, #{
        port => 0,
        protocols => [{http2, #{max_header_block => 65536}}],
        routes => roadrunner_hello_handler
    }),
    PO2 = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(P2))),
    ?assertEqual(65536, maps:get(http2_max_header_block, PO2)),
    ?assertEqual(131072, maps:get(http2_max_header_list_size, PO2)),
    ok = roadrunner_listener:stop(Derived).

listener_http2_active_threads_into_proto_opts_test() ->
    %% Bare `http2` defaults the read mode to `16`; `once` and an
    %% explicit count flatten through verbatim.
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_active,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ?assertEqual(
                Expected,
                maps:get(
                    http2_active, roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid)))
                )
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, 16},
            {{http2, #{active => once}}, once},
            {{http2, #{active => 1}}, 1},
            {{http2, #{active => 32767}}, 32767}
        ]
    ).

listener_http2_ping_policy_threads_into_proto_opts_test() ->
    %% The default policy, a partial map over it, and `false` (every
    %% `http2_ping_*` field `undefined`).
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_ping_policy,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(
                Expected,
                maps:with(
                    [
                        http2_ping_min_time,
                        http2_ping_permit_without_stream,
                        http2_ping_max_strikes
                    ],
                    ProtoOpts
                )
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, #{
                http2_ping_min_time => 1000,
                http2_ping_permit_without_stream => true,
                http2_ping_max_strikes => 2
            }},
            {{http2, #{ping_policy => #{min_time => 300_000, permit_without_stream => false}}}, #{
                http2_ping_min_time => 300_000,
                http2_ping_permit_without_stream => false,
                http2_ping_max_strikes => 2
            }},
            {{http2, #{ping_policy => #{max_strikes => 0}}}, #{
                http2_ping_min_time => 1000,
                http2_ping_permit_without_stream => true,
                http2_ping_max_strikes => 0
            }},
            {{http2, #{ping_policy => false}}, #{
                http2_ping_min_time => undefined,
                http2_ping_permit_without_stream => undefined,
                http2_ping_max_strikes => undefined
            }}
        ]
    ).

listener_http2_control_frame_policy_threads_into_proto_opts_test() ->
    %% The default policy, a partial map over it, and `false` (both
    %% `http2_control_frame_*` fields `undefined`).
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_control_frame_policy,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(
                Expected,
                maps:with([http2_control_frame_max, http2_control_frame_window], ProtoOpts)
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, #{http2_control_frame_max => 1000, http2_control_frame_window => 10_000}},
            {{http2, #{control_frame_policy => #{max => 50}}}, #{
                http2_control_frame_max => 50, http2_control_frame_window => 10_000
            }},
            {{http2, #{control_frame_policy => #{max => 1, window => 16#FFFFFFFF}}}, #{
                http2_control_frame_max => 1, http2_control_frame_window => 16#FFFFFFFF
            }},
            {{http2, #{control_frame_policy => false}}, #{
                http2_control_frame_max => undefined, http2_control_frame_window => undefined
            }}
        ]
    ).

listener_rejects_invalid_http2_control_frame_policy_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_control_frame_policy_invalid, #{
                port => 0,
                protocols => [{http2, #{control_frame_policy => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [
            true,
            1000,
            #{max => 0},
            #{max => 16#80000000},
            #{max => infinity},
            #{window => 0},
            #{window => 16#100000000},
            #{window => infinity},
            #{max => 10, per => 1000}
        ]
    ).

listener_http2_send_stall_timeout_threads_into_proto_opts_test() ->
    %% 60 s unless set; milliseconds or `infinity`.
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_send_stall_timeout,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(Expected, maps:get(http2_send_stall_timeout, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, 60_000},
            {{http2, #{send_stall_timeout => 1}}, 1},
            {{http2, #{send_stall_timeout => 16#FFFFFFFF}}, 16#FFFFFFFF},
            {{http2, #{send_stall_timeout => infinity}}, infinity}
        ]
    ).

listener_rejects_invalid_http2_send_stall_timeout_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_send_stall_timeout_invalid, #{
                port => 0,
                protocols => [{http2, #{send_stall_timeout => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [0, -1, 16#100000000, false, 1.5, ~"60000"]
    ).

listener_http3_send_stall_timeout_threads_into_proto_opts_test() ->
    %% 60 s unless set; milliseconds or `infinity`.
    lists:foreach(
        fun({Http3, Expected}) ->
            Name = listener_test_h3_send_stall_timeout,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http3],
                tls => roadrunner_test_certs:server_opts(),
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(Expected, maps:get(http3_send_stall_timeout, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http3, 60_000},
            {{http3, #{send_stall_timeout => 1}}, 1},
            {{http3, #{send_stall_timeout => 16#FFFFFFFF}}, 16#FFFFFFFF},
            {{http3, #{send_stall_timeout => infinity}}, infinity}
        ]
    ).

listener_rejects_invalid_http3_send_stall_timeout_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h3_send_stall_timeout_invalid, #{
                port => 0,
                protocols => [{http3, #{send_stall_timeout => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [0, -1, 16#100000000, false, 1.5, ~"60000"]
    ).

listener_http2_linger_timeout_threads_into_proto_opts_test() ->
    %% 1 s unless set; `0` turns lingering off.
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_linger_timeout,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(Expected, maps:get(http2_linger_timeout, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, 1000},
            {{http2, #{linger_timeout => 0}}, 0},
            {{http2, #{linger_timeout => 16#7FFFFFFF}}, 16#7FFFFFFF}
        ]
    ).

listener_rejects_invalid_http2_linger_timeout_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_linger_timeout_invalid, #{
                port => 0,
                protocols => [{http2, #{linger_timeout => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [-1, 16#80000000, infinity, 1.5]
    ).

listener_http2_connection_age_threads_into_proto_opts_test() ->
    %% Off by default (both `http2_connection_age_*` fields `undefined`);
    %% `grace` is `infinity` unless set.
    lists:foreach(
        fun({Http2, Expected}) ->
            Name = listener_test_h2_connection_age,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http2],
                routes => roadrunner_hello_handler
            }),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(Pid))),
            ?assertEqual(
                Expected,
                maps:with([http2_connection_age_max, http2_connection_age_grace], ProtoOpts)
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http2, #{
                http2_connection_age_max => undefined, http2_connection_age_grace => undefined
            }},
            {{http2, #{connection_age => false}}, #{
                http2_connection_age_max => undefined, http2_connection_age_grace => undefined
            }},
            {{http2, #{connection_age => #{max => 60_000}}}, #{
                http2_connection_age_max => 60_000, http2_connection_age_grace => infinity
            }},
            {{http2, #{connection_age => #{max => 60_000, grace => 0}}}, #{
                http2_connection_age_max => 60_000, http2_connection_age_grace => 0
            }}
        ]
    ).

listener_rejects_invalid_http2_connection_age_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_connection_age_invalid, #{
                port => 0,
                protocols => [{http2, #{connection_age => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [
            true,
            60_000,
            #{},
            #{grace => 1000},
            #{max => 0},
            #{max => 16#100000000},
            #{max => infinity},
            #{max => 1000, grace => -1},
            #{max => 1000, grace => 16#100000000},
            #{max => 1000, grace => forever},
            #{max => 1000, jitter => 0}
        ]
    ).

listener_rejects_invalid_http2_ping_policy_test() ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_ping_policy_invalid, #{
                port => 0,
                protocols => [{http2, #{ping_policy => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [
            true,
            1000,
            #{min_time => 0},
            #{min_time => 16#100000000},
            #{min_time => infinity},
            #{permit_without_stream => yes},
            #{max_strikes => -1},
            #{max_strikes => 16#80000000},
            #{interval => 1000}
        ]
    ).

listener_rejects_invalid_http2_active_test() ->
    %% `true` (no bound on unread data), zero, negatives, counts past
    %% what setopts accepts, and non-integers reject at `init/1`.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h2_active_invalid, #{
                port => 0,
                protocols => [{http2, #{active => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [true, false, 0, -1, 32768, 1.5, ~"16"]
    ).

listener_timeouts_reject_values_a_receive_cannot_wait_test() ->
    %% Every connection arms its waits from these, so a value a `receive`
    %% cannot take (over `16#FFFFFFFF` ms) fails the start, as does one under
    %% the option's floor.
    process_flag(trap_exit, true),
    lists:foreach(
        fun({Key, Bad}) ->
            R = roadrunner_listener:start_link(listener_test_timeout_invalid, #{
                port => 0, Key => Bad, routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, Key, Bad}, _Stack}}, R)
        end,
        [
            {request_timeout, 16#100000000},
            {request_timeout, -1},
            {request_timeout, infinity},
            {keep_alive_timeout, 16#100000000},
            {tls_handshake_timeout, 0},
            {tls_handshake_timeout, 16#100000000}
        ]
    ),
    {ok, _} = roadrunner_listener:start_link(listener_test_timeout_max, #{
        port => 0,
        request_timeout => 16#FFFFFFFF,
        keep_alive_timeout => 16#FFFFFFFF,
        tls_handshake_timeout => 16#FFFFFFFF,
        hibernate_after => 16#FFFFFFFF,
        routes => roadrunner_hello_handler
    }),
    ok = roadrunner_listener:stop(listener_test_timeout_max).

listener_http1_active_threads_into_proto_opts_test() ->
    %% Bare `http1` leaves the read mode to the connection (by transport);
    %% `once` and an explicit count flatten through verbatim.
    lists:foreach(
        fun({Http1, Expected}) ->
            Name = listener_test_h1_active,
            {ok, Pid} = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => [Http1],
                routes => roadrunner_hello_handler
            }),
            ?assertEqual(
                Expected,
                roadrunner_test_proto_opts:get(http1_active, element(4, sys:get_state(Pid)))
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {http1, undefined},
            {{http1, #{active => once}}, once},
            {{http1, #{active => 1}}, 1},
            {{http1, #{active => 32767}}, 32767}
        ]
    ).

listener_rejects_invalid_http1_active_test() ->
    %% The values HTTP/2's `active` rejects, rejected the same way.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_h1_active_invalid, #{
                port => 0,
                protocols => [{http1, #{active => Bad}}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [true, false, 0, -1, 32768, 1.5, ~"16"]
    ).

listener_http1_defaults_thread_into_proto_opts_test() ->
    %% Bare `http1` (no tuple) fills the default limits into proto_opts.
    Name = listener_test_http1_defaults,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [http1],
        routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual(8192, maps:get(http1_max_request_line, ProtoOpts)),
    ?assertEqual(100, maps:get(http1_max_header_count, ProtoOpts)),
    ?assertEqual(1000, maps:get(http1_linger_timeout, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

listener_rejects_invalid_http1_opt_test() ->
    %% Unknown keys and out-of-range / non-integer values in `{http1, _}`
    %% reject at `init/1` (mirrors the `{http2, _}` sub-opt validation).
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_http1_invalid, #{
                port => 0,
                protocols => [{http1, Bad}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [
            #{bogus_key => 1},
            #{max_header_count => 0},
            #{max_header_count => -1},
            #{max_request_line => not_an_integer},
            #{linger_timeout => -1},
            #{linger_timeout => soon}
        ]
    ).

listener_rejects_invalid_proxy_protocol_test() ->
    %% `proxy_protocol` must be a boolean.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_proxy_invalid, #{
        port => 0,
        protocols => [http1],
        proxy_protocol => yes_please,
        routes => roadrunner_hello_handler
    }),
    ?assertMatch({error, {{invalid_listener_opt, proxy_protocol, yes_please}, _Stack}}, R).

listener_rejects_invalid_accept_priority_test() ->
    %% `accept_priority` must be `high` or `normal`.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_accept_priority_invalid, #{
        port => 0,
        accept_priority => low,
        routes => roadrunner_hello_handler
    }),
    ?assertMatch({error, {{invalid_listener_opt, accept_priority, low}, _Stack}}, R).

listener_rejects_proxy_protocol_on_http3_only_test() ->
    %% PROXY protocol is a TCP-stream feature (an L4 balancer prepends it before
    %% the first byte); enabling it on an HTTP/3-only (UDP) listener conflicts.
    %% h3 requires TLS, so supply a cert to get past that check to this one.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_proxy_h3_only, #{
        port => 0,
        protocols => [http3],
        proxy_protocol => true,
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_hello_handler
    }),
    ?assertMatch(
        {error, {{listener_opt_conflict, proxy_protocol, true, no_tcp_listener}, _Stack}}, R
    ).

listener_rejects_invalid_protocols_value_test() ->
    %% Empty list, unknown atom, duplicates, and non-list shapes all
    %% reject with `{invalid_listener_opt, protocols, _}`.
    Name = listener_test_protocols_invalid,
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(Name, #{
                port => 0,
                protocols => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [[], [bogus], [http1, http1], not_a_list]
    ).

listener_rejects_invalid_http3_opt_test() ->
    %% Unknown keys and out-of-range values in `{http3, _}` reject at
    %% `init/1` (the protocol-entry normalizer runs before the
    %% http3-requires-tls check, so a bad opt fails without needing TLS).
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_http3_invalid, #{
                port => 0,
                protocols => [{http3, Bad}],
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, protocols, _}, _Stack}}, R)
        end,
        [
            #{bogus_key => 1},
            #{max_header_block => 0},
            #{max_header_block => not_an_integer},
            #{listeners => 16#80000000},
            #{max_streams_bidi => 0},
            #{max_streams_bidi => 16#80000000},
            #{max_streams_bidi => not_an_integer},
            #{max_field_section_size => 0},
            #{max_field_section_size => 16#80000000},
            #{max_field_section_size => not_an_integer},
            #{qpack_max_table_capacity => -1},
            #{qpack_max_table_capacity => 16#80000000},
            #{qpack_max_table_capacity => not_an_integer},
            #{qpack_blocked_streams => -1},
            #{qpack_blocked_streams => 16#80000000},
            #{qpack_blocked_streams => not_an_integer}
        ]
    ).

listener_rejects_ws_message_cap_below_frame_cap_test() ->
    %% A reassembled message is built from frames, so a single
    %% unfragmented frame is also a whole message — `max_message_size`
    %% below `max_frame_size` is contradictory and must reject at
    %% `init/1`.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_ws_cap_conflict, #{
        port => 0,
        ws => #{max_frame_size => 1048576, max_message_size => 1024},
        routes => roadrunner_hello_handler
    }),
    ?assertMatch(
        {error, {{listener_opt_conflict, ws, _, max_message_size_below_max_frame_size}, _Stack}},
        R
    ).

listener_ws_size_caps_default_to_1mb_test() ->
    Name = listener_test_ws_caps_default,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(#{ws_max_frame_size := 1048576, ws_max_message_size := 1048576}, ProtoOpts),
    ok = roadrunner_listener:stop(Name).

listener_ws_frame_cap_alone_raises_message_cap_test() ->
    %% A config that sets only a frame cap above the default message cap
    %% still starts: the message cap follows it.
    Name = listener_test_ws_frame_cap_alone,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        ws => #{max_frame_size => 4194304},
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(#{ws_max_frame_size := 4194304, ws_max_message_size := 4194304}, ProtoOpts),
    ok = roadrunner_listener:stop(Name).

listener_ws_small_frame_cap_keeps_message_cap_test() ->
    %% A frame cap below the default message cap leaves the message cap
    %% at its default.
    Name = listener_test_ws_small_frame_cap,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        ws => #{max_frame_size => 65536},
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(#{ws_max_frame_size := 65536, ws_max_message_size := 1048576}, ProtoOpts),
    ok = roadrunner_listener:stop(Name).

listener_rejects_ws_message_cap_below_default_frame_cap_test() ->
    %% An explicit message cap is never raised: below the default frame
    %% cap it still rejects.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_ws_msg_below_default, #{
        port => 0,
        ws => #{max_message_size => 65536},
        routes => roadrunner_hello_handler
    }),
    ?assertMatch(
        {error, {{listener_opt_conflict, ws, _, max_message_size_below_max_frame_size}, _Stack}},
        R
    ).

listener_accepts_infinity_ws_idle_opts_test() ->
    %% `infinity`, the default of both, may be set too, as an upgrade can.
    Name = listener_test_ws_idle_infinity,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        ws => #{idle_timeout => infinity, hibernate_after => infinity},
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(#{ws_idle_timeout := infinity, ws_hibernate_after := infinity}, ProtoOpts),
    ok = roadrunner_listener:stop(Name).

listener_accepts_longest_receive_wait_ws_idle_opts_test() ->
    %% Both take what the top-level `hibernate_after` does: up to the
    %% longest a `receive` waits.
    Name = listener_test_ws_idle_max,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        ws => #{idle_timeout => 16#FFFFFFFF, hibernate_after => 16#FFFFFFFF},
        routes => roadrunner_hello_handler
    }),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
    ?assertMatch(
        #{ws_idle_timeout := 16#FFFFFFFF, ws_hibernate_after := 16#FFFFFFFF}, ProtoOpts
    ),
    ok = roadrunner_listener:stop(Name).

listener_rejects_invalid_ws_opt_test() ->
    %% Unknown keys, out-of-range / non-integer values, and non-map
    %% shapes in `ws` all reject (mirrors the strict `{http2, #{...}}`
    %% sub-opt validation), so a typo can't silently fall back to the
    %% default cap.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_ws_invalid, #{
                port => 0,
                ws => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, ws, _}, _Stack}}, R)
        end,
        [
            #{frame_size => 1},
            #{max_frame_size => -1},
            #{heap_floor => 0},
            #{heap_floor => true},
            #{heap_floor => #{max => 0}},
            #{heap_floor => #{min => -1}},
            #{heap_floor => #{cap => 1}},
            #{max_frame_size => bad},
            not_a_map,
            %% `recv_buffer` is an inet buffer size and `hibernate_after` an
            %% idle interval — zero, negative, non-integer, and
            %% over-range all reject.
            #{recv_buffer => 0},
            #{recv_buffer => -1},
            #{recv_buffer => bad},
            #{recv_buffer => 16#80000000},
            #{hibernate_after => 0},
            #{hibernate_after => -1},
            #{hibernate_after => bad},
            #{hibernate_after => 16#100000000},
            %% `compress` is a boolean; `idle_timeout` an interval like
            %% `hibernate_after`.
            #{compress => yes},
            #{idle_timeout => 0},
            #{idle_timeout => bad},
            #{idle_timeout => 16#100000000},
            %% `active` is `once` or a read count `inet:setopts/2` takes;
            %% `true` (unbounded unread data) rejects.
            #{active => true},
            #{active => 0},
            #{active => 32768},
            #{active => bad},
            %% `max_unfinished_bytes` is a size cap, or `infinity`.
            #{max_unfinished_bytes => -1},
            #{max_unfinished_bytes => 16#80000000},
            #{max_unfinished_bytes => bad}
        ]
    ).

listener_ws_unfinished_budget_test() ->
    %% The budget for unfinished messages defaults to 64 MB and takes any
    %% size cap, `0` refusing every fragmented message that waits, or
    %% `infinity`, which builds none. `info/1` reports it with nothing held
    %% or refused yet.
    lists:foreach(
        fun({Ws, Max}) ->
            Name = listener_test_ws_unfinished,
            {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
                port => 0, ws => Ws, routes => roadrunner_hello_handler
            }),
            ?assertMatch(
                #{
                    ws := #{
                        max_unfinished_bytes := Max,
                        unfinished_bytes := 0,
                        unfinished_rejected := 0
                    }
                },
                roadrunner_listener:info(Name)
            ),
            ProtoOpts = element(4, sys:get_state(ListenerPid)),
            case {Max, roadrunner_test_proto_opts:get(ws_unfinished, ProtoOpts)} of
                {infinity, Budget} -> ?assertEqual(undefined, Budget);
                {_, Budget} -> ?assertMatch({_, _, Max}, Budget)
            end,
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {#{}, 67108864},
            {#{max_unfinished_bytes => 0}, 0},
            {#{max_unfinished_bytes => 16#7FFFFFFF}, 16#7FFFFFFF},
            {#{max_unfinished_bytes => infinity}, infinity}
        ]
    ).

listener_accepts_ws_session_opts_test() ->
    %% Valid `ws.recv_buffer` / `ws.hibernate_after` pass validation and the
    %% listener starts; the session-side application of each is covered
    %% in `roadrunner_ws_session_tests`.
    {ok, Pid} = roadrunner_listener:start_link(listener_test_ws_session_opts_ok, #{
        port => 0,
        ws => #{
            recv_buffer => 2048,
            hibernate_after => 15000,
            compress => false,
            idle_timeout => 30000,
            active => once
        },
        routes => roadrunner_hello_handler
    }),
    ?assert(is_process_alive(Pid)),
    ok = roadrunner_listener:stop(listener_test_ws_session_opts_ok).

listener_rejects_invalid_recv_buffer_test() ->
    %% `recv_buffer` is an inet buffer size — zero, negative,
    %% non-integer, and over-range reject at `init/1` instead of
    %% surfacing as an opaque `{listen_failed, _}` from `gen_tcp:listen`.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_recv_buffer_invalid, #{
                port => 0,
                recv_buffer => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, recv_buffer, _}, _Stack}}, R)
        end,
        [0, -1, bad, 16#80000000]
    ).

listener_max_keep_alive_requests_test() ->
    %% `infinity` (the default) and any count start; anything else does not.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Ok) ->
            {ok, _} = roadrunner_listener:start_link(listener_test_keep_alive_requests, #{
                port => 0,
                max_keep_alive_requests => Ok,
                routes => roadrunner_hello_handler
            }),
            ok = roadrunner_listener:stop(listener_test_keep_alive_requests)
        end,
        [infinity, 1, 1000]
    ),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_keep_alive_requests, #{
                port => 0,
                max_keep_alive_requests => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch(
                {error, {{invalid_listener_opt, max_keep_alive_requests, _}, _Stack}}, R
            )
        end,
        [0, -1, bad]
    ).

listener_rejects_invalid_idle_recv_buffer_test() ->
    %% `idle_recv_buffer` is an inet buffer size like `recv_buffer`.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_idle_recv_buffer_invalid, #{
                port => 0,
                idle_recv_buffer => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, idle_recv_buffer, _}, _Stack}}, R)
        end,
        [0, -1, bad, 16#80000000]
    ).

listener_socket_buffer_by_transport_test() ->
    %% A plain-TCP listener's sockets (HTTP/1.1 and prior-knowledge h2c)
    %% start at `idle_recv_buffer` (4 KB by default, lowered to
    %% `recv_buffer`) and carry `grow_recv_buffer`, the sizes a conn grows
    %% between before a large body, when that is below `recv_buffer`. TLS
    %% sockets, and TLS behind the PROXY protocol (plain until the conn
    %% upgrades it), keep `recv_buffer` and leave it `undefined`.
    Tls = roadrunner_test_certs:server_opts(),
    Cases = [
        {#{}, 4096, {4096, 65536}},
        {#{idle_recv_buffer => 16384}, 16384, {16384, 65536}},
        {#{recv_buffer => 8192}, 4096, {4096, 8192}},
        {#{recv_buffer => 2048}, 2048, undefined},
        {#{idle_recv_buffer => 32768, recv_buffer => 131072}, 32768, {32768, 131072}},
        {#{protocols => [http2]}, 4096, {4096, 65536}},
        {#{tls => Tls}, 65536, undefined},
        {#{tls => Tls, proxy_protocol => true}, 65536, undefined}
    ],
    lists:foreach(
        fun({Extra, SocketBuffer, Grow}) ->
            Name = listener_test_socket_buffer,
            {ok, ListenerPid} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            State = sys:get_state(ListenerPid),
            _ = [
                ?assertEqual({ok, [{buffer, SocketBuffer}]}, listen_buffer(LSocket))
             || LSocket <- roadrunner_secret:reveal(element(2, State))
            ],
            ?assertEqual(Grow, roadrunner_test_proto_opts:get(grow_recv_buffer, element(4, State))),
            ok = roadrunner_listener:stop(Name)
        end,
        Cases
    ).

listen_buffer({gen_tcp, LSock}) -> inet:getopts(LSock, [buffer]);
listen_buffer({ssl, LSock}) -> ssl:getopts(LSock, [buffer]).

listener_rejects_invalid_handler_spawn_test() ->
    %% `handler_spawn` must be a map; `opts` a list that does not carry the
    %% roadrunner-owned linkage (`link` / `monitor` / `{monitor, _}`,
    %% which would break the unlinked-conn + monitored-worker
    %% semantics). Anything else rejects at `init/1` rather than per-connection.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_handler_spawn_invalid, #{
                port => 0,
                handler_spawn => Bad,
                routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, handler_spawn, _}, _Stack}}, R)
        end,
        [
            #{opts => [link]},
            #{opts => [monitor]},
            #{opts => [{monitor, []}]},
            #{opts => not_a_list},
            #{heap_floor => 0},
            #{heap_floor => #{max => -1}},
            #{heap_floor => #{max => not_an_integer}},
            #{heap_floor => #{min => 1}},
            not_a_map
        ]
    ).

listener_heap_floor_into_proto_opts_test() ->
    %% `handler_spawn.heap_floor`'s `max` becomes the `heap_floor` cap, 46422
    %% unless set; `false` leaves it `undefined`.
    Cases = [
        {#{}, 46422},
        {#{handler_spawn => #{heap_floor => #{max => 5000}}}, 5000},
        {#{handler_spawn => #{heap_floor => #{}}}, 46422},
        {#{handler_spawn => #{opts => [{min_heap_size, 1000}]}}, 46422},
        {#{handler_spawn => #{heap_floor => false}}, undefined}
    ],
    lists:foreach(
        fun({Extra, Expected}) ->
            Name = listener_test_heap_floor,
            {ok, ListenerPid} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            ProtoOpts = element(4, sys:get_state(ListenerPid)),
            ?assertEqual(Expected, roadrunner_test_proto_opts:get(heap_floor, ProtoOpts)),
            ok = roadrunner_listener:stop(Name)
        end,
        Cases
    ).

listener_ws_heap_floor_into_proto_opts_test() ->
    %% `ws_heap_floor_min` and `ws_heap_floor_max`: `ws.heap_floor`'s `min` (2586 unless
    %% set) and `max`, which defaults to `handler_spawn.heap_floor`'s (`0`
    %% when either is `false`).
    Cases = [
        {#{}, {2586, 46422}},
        {#{handler_spawn => #{heap_floor => #{max => 5000}}}, {2586, 5000}},
        {#{handler_spawn => #{heap_floor => false}}, {2586, 0}},
        {#{ws => #{heap_floor => #{max => 8000}}}, {2586, 8000}},
        {
            #{handler_spawn => #{heap_floor => false}, ws => #{heap_floor => #{max => 8000}}},
            {2586, 8000}
        },
        {#{ws => #{heap_floor => #{min => 0}}}, {0, 46422}},
        {#{ws => #{heap_floor => false}}, {2586, 0}}
    ],
    lists:foreach(
        fun({Extra, Expected}) ->
            Name = listener_test_ws_heap_floor,
            {ok, ListenerPid} = roadrunner_listener:start_link(
                Name, Extra#{port => 0, routes => roadrunner_hello_handler}
            ),
            ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, sys:get_state(ListenerPid))),
            #{ws_heap_floor_min := Min, ws_heap_floor_max := Max} = ProtoOpts,
            ?assertEqual(Expected, {Min, Max}),
            ok = roadrunner_listener:stop(Name)
        end,
        Cases
    ).

slot_reconciliation_disabled_drops_reconcile_slots_message_test() ->
    %% A `reconcile_slots` arriving at a listener with reconciliation
    %% disabled (race after a hypothetical config change) is just
    %% dropped — gen_server stays alive.
    Name = listener_test_disabled_reap,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, slot_reconciliation => disabled, routes => roadrunner_hello_handler
    }),
    ListenerPid ! reconcile_slots,
    %% Process must still answer port/1.
    ?assert(roadrunner_listener:port(Name) > 0),
    ok = roadrunner_listener:stop(Name).

listener_drops_unknown_info_message_test() ->
    %% Generic info catch-all: arbitrary stray messages don't crash
    %% the listener.
    Name = listener_test_stray_info,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    ListenerPid ! {stray, make_ref()},
    ?assert(roadrunner_listener:port(Name) > 0),
    ok = roadrunner_listener:stop(Name).

slot_reconciliation_on_by_default_test() ->
    %% Nothing but the reaper gives a killed conn's slot back, so it is armed
    %% without being asked, at the one-minute default.
    Name = listener_test_default_reap,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    %% {state, LSocket, Port, ProtoOpts, Phase, Reconciliation, Quic}
    ?assertEqual(#{interval => 60000}, element(6, sys:get_state(ListenerPid))),
    ok = roadrunner_listener:stop(Name).

slot_reconciliation_disabled_keeps_orphans_test() ->
    Name = listener_test_no_reap,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, slot_reconciliation => disabled, routes => roadrunner_hello_handler
    }),
    State = sys:get_state(ListenerPid),
    ?assertEqual(disabled, element(6, State)),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    Counter = maps:get(client_counter, ProtoOpts),
    %% Plant orphan slots; without reconciliation they stay forever.
    ok = counters:add(Counter, 1, 3),
    timer:sleep(100),
    ?assertEqual(3, counters:get(Counter, 1)),
    ok = roadrunner_listener:stop(Name).

graceful_drain_off_disables_slot_reconciliation_test() ->
    %% Without a drain registry every live conn would read as an orphan, so
    %% the default reaper stays off on such a listener.
    Name = listener_test_no_registry_no_reap,
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0, graceful_drain => false, routes => roadrunner_hello_handler
    }),
    ?assertEqual(disabled, element(6, sys:get_state(ListenerPid))),
    ok = roadrunner_listener:stop(Name).

slot_reconciliation_without_registry_is_a_conflict_test() ->
    %% Asking for the reaper on a listener that keeps no registry would
    %% release live slots; refuse the combination outright.
    process_flag(trap_exit, true),
    R = roadrunner_listener:start_link(listener_test_reap_conflict, #{
        port => 0,
        graceful_drain => false,
        slot_reconciliation => #{interval => 30},
        routes => roadrunner_hello_handler
    }),
    ?assertMatch(
        {error, {
            {listener_opt_conflict, slot_reconciliation, #{interval := 30}, no_drain_registry},
            _Stack
        }},
        R
    ).

listener_rejects_invalid_slot_reconciliation_test() ->
    %% Anything but `disabled` or `#{interval := PosInt}` is a configuration
    %% error, not a silent fallback to the default.
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Bad) ->
            R = roadrunner_listener:start_link(listener_test_reap_invalid, #{
                port => 0, slot_reconciliation => Bad, routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, slot_reconciliation, Bad}, _Stack}}, R)
        end,
        [#{interval => 0}, #{interval => -5}, #{interval => fast}, enabled, 60000]
    ).

listener_info_initial_zero_test() ->
    Name = listener_test_info_init,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, max_clients => 42, routes => roadrunner_hello_handler
    }),
    Info = roadrunner_listener:info(Name),
    ?assertEqual(0, maps:get(active_clients, Info)),
    ?assertEqual(42, maps:get(max_clients, Info)),
    ?assertEqual(0, maps:get(requests_served, Info)),
    ?assertEqual(0, maps:get(rejected, Info)),
    %% `max_concurrent_requests` defaults to `infinity` (off); the
    %% cumulative `throttled` gauge starts at zero.
    ?assertEqual(infinity, maps:get(max_concurrent_requests, Info)),
    ?assertEqual(0, maps:get(throttled, Info)),
    ok = roadrunner_listener:stop(Name).

listener_info_reports_configured_max_concurrent_requests_test() ->
    Name = listener_test_info_mcr,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, max_concurrent_requests => 256, routes => roadrunner_hello_handler
    }),
    Info = roadrunner_listener:info(Name),
    ?assertEqual(256, maps:get(max_concurrent_requests, Info)),
    ?assertEqual(0, maps:get(throttled, Info)),
    ok = roadrunner_listener:stop(Name).

over_cap_connection_rejected_fires_event_and_counts_test() ->
    %% A listener at `max_clients` drops the next connection on the floor.
    %% That used to be silent; assert it now bumps `info/1`'s `rejected`
    %% and emits `[roadrunner, listener, conn_rejected]` with
    %% `reason => max_clients`.
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    HandlerId = make_ref(),
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, listener, conn_rejected],
        fun(Event, M, Md, _) -> Self ! {ev, Event, M, Md} end,
        undefined
    ),
    Name = listener_test_over_cap,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, max_clients => 1, routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(Name),
    try
        %% Hold one connection open to occupy the single slot. The slot is
        %% taken on accept (before any request is read), so an idle socket
        %% that sends nothing keeps it — the hello handler answers with
        %% `Connection: close`, so sending a request would free the slot.
        {ok, Hold} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
        %% Wait until the slot is actually accounted for before probing.
        ok = wait_active_clients(Name, 1, 50),
        %% A second connection must be rejected at the cap.
        {ok, Rejected} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
        %% The server closes it without a response — recv hits EOF.
        ?assertMatch({error, closed}, gen_tcp:recv(Rejected, 0, 1000)),
        ok = gen_tcp:close(Rejected),
        receive
            {ev, [roadrunner, listener, conn_rejected], M, Md} ->
                ?assert(is_integer(maps:get(system_time, M))),
                ?assertEqual(Name, maps:get(listener_name, Md)),
                ?assertEqual(max_clients, maps:get(reason, Md))
        after 1000 -> error(no_conn_rejected_event)
        end,
        ?assertEqual(1, maps:get(rejected, roadrunner_listener:info(Name))),
        ok = gen_tcp:close(Hold)
    after
        telemetry:detach(HandlerId),
        ok = roadrunner_listener:stop(Name)
    end.

wait_active_clients(_Name, _Want, 0) ->
    error(active_clients_never_reached);
wait_active_clients(Name, Want, Tries) ->
    case maps:get(active_clients, roadrunner_listener:info(Name)) of
        Want ->
            ok;
        _ ->
            timer:sleep(20),
            wait_active_clients(Name, Want, Tries - 1)
    end.

listener_info_counts_served_requests_test_() ->
    {setup,
        fun() ->
            Name = listener_test_info_count,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({Name, Port}) ->
            {"requests_served increments after each request", fun() ->
                send_request(Port),
                send_request(Port),
                send_request(Port),
                ?assertEqual(3, maps:get(requests_served, roadrunner_listener:info(Name)))
            end}
        end}.

send_request(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    %% Drain to EOF so the conn process completes (and bumps the counter)
    %% before we read it.
    drain(Sock),
    ok = gen_tcp:close(Sock).

drain(Sock) ->
    case gen_tcp:recv(Sock, 0, 1000) of
        {ok, _} -> drain(Sock);
        {error, _} -> ok
    end.

%% =============================================================================
%% overload_mode
%% =============================================================================

overload_mode_rejects_bad_config_test() ->
    Base = #{port => 0, routes => roadrunner_hello_handler, max_concurrent_requests => 4},
    %% Validation runs in `init/1`, so a bad opt comes back as a start
    %% error rather than an exception in the caller.
    Queue = {queue, #{max_queued => 1, timeout => 1}},
    %% Queue mode with nothing to queue behind is a configuration error,
    %% not a silent no-op.
    ?assertMatch(
        {error, {
            {invalid_listener_opt, overload_mode, {Queue, requires_max_concurrent_requests}}, _
        }},
        roadrunner_listener:start_link(
            overload_bad_1,
            maps:remove(max_concurrent_requests, Base#{overload_mode => Queue})
        )
    ),
    ?assertMatch(
        {error, {{invalid_listener_opt, overload_mode, nonsense}, _}},
        roadrunner_listener:start_link(overload_bad_2, Base#{overload_mode => nonsense})
    ),
    ?assertMatch(
        {error, {{invalid_listener_opt, overload_mode, {queue, _}}, _}},
        roadrunner_listener:start_link(overload_bad_3, Base#{
            overload_mode => {queue, #{max_queued => 0, timeout => 1}}
        })
    ),
    %% A supplied value is still validated even though it has a default.
    ?assertMatch(
        {error, {{invalid_listener_opt, overload_mode, {queue, _}}, _}},
        roadrunner_listener:start_link(overload_bad_4, Base#{
            overload_mode => {queue, #{timeout => nonsense}}
        })
    ),
    %% Shed mode with no ceiling to shed at is the same configuration error.
    Shed = {shed, #{}},
    ?assertMatch(
        {error, {
            {invalid_listener_opt, overload_mode, {Shed, requires_max_concurrent_requests}}, _
        }},
        roadrunner_listener:start_link(
            overload_bad_5,
            maps:remove(max_concurrent_requests, Base#{overload_mode => Shed})
        )
    ),
    ?assertMatch(
        {error, {{invalid_listener_opt, overload_mode, {shed, _}}, _}},
        roadrunner_listener:start_link(overload_bad_6, Base#{
            overload_mode => {shed, #{retry_after => 0}}
        })
    ),
    ?assertMatch(
        {error, {{invalid_listener_opt, overload_mode, {shed, nonsense}}, _}},
        roadrunner_listener:start_link(overload_bad_7, Base#{
            overload_mode => {shed, nonsense}
        })
    ).

%% `{shed, #{}}` sends a one-second `Retry-After`; a supplied one is kept.
overload_mode_shed_resolves_its_retry_after_test() ->
    lists:foreach(
        fun({Name, Mode, Want}) ->
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => roadrunner_hello_handler,
                max_concurrent_requests => 4,
                overload_mode => Mode
            }),
            ?assertMatch(
                #{overload := Want},
                roadrunner_test_proto_opts:to_map(element(4, sys:get_state(whereis(Name))))
            ),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {overload_shed_default, {shed, #{}}, {shed, 1}},
            {overload_shed_set, {shed, #{retry_after => 30}}, {shed, 30}}
        ]
    ).

%% Both knobs are optional: `{queue, #{}}` derives `timeout` from
%% `request_timeout` and `max_queued` from the ceiling, so the feature is
%% usable without inventing numbers.
overload_mode_queue_derives_its_knobs_test() ->
    Name = overload_queue_derived,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => roadrunner_hello_handler,
        max_concurrent_requests => 4,
        overload_mode => {queue, #{}}
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 2000),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Reply),
    ok = gen_tcp:close(Sock),
    ok = roadrunner_listener:stop(Name).

%% In queue mode the slot keeper hands out the freed slots, so it runs at
%% high priority, and the connections carry `max_queued` to refuse a full
%% queue themselves; in the other modes it only counts orphaned handlers and
%% stays at normal priority.
overload_mode_queue_keeper_runs_at_high_priority_test() ->
    lists:foreach(
        fun({Name, Mode, Priority, Want}) ->
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => roadrunner_hello_handler,
                max_concurrent_requests => 4,
                overload_mode => Mode
            }),
            #{slot_keeper := Keeper, overload := Overload} =
                roadrunner_test_proto_opts:to_map(element(4, sys:get_state(whereis(Name)))),
            ?assertEqual({priority, Priority}, erlang:process_info(Keeper, priority)),
            ?assertEqual(Want, overload_shape(Overload, Keeper)),
            ok = roadrunner_listener:stop(Name)
        end,
        [
            {overload_priority_queue, {queue, #{max_queued => 16}}, high, {queue, keeper, 16}},
            {overload_priority_refuse, refuse, normal, refuse},
            {overload_priority_shed, {shed, #{}}, normal, {shed, 1}}
        ]
    ).

overload_shape({queue, Keeper, _Waiters, _Timeout, MaxQueued}, Keeper) ->
    {queue, keeper, MaxQueued};
overload_shape(Other, _Keeper) ->
    Other.

overload_mode_queue_starts_a_listener_test() ->
    Name = overload_queue_ok,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        routes => roadrunner_hello_handler,
        max_concurrent_requests => 4,
        overload_mode => {queue, #{max_queued => 16, timeout => 1000}}
    }),
    %% A plain request is unaffected: the ceiling is nowhere near reached.
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, Reply} = gen_tcp:recv(Sock, 0, 2000),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Reply),
    ok = gen_tcp:close(Sock),
    ok = roadrunner_listener:stop(Name).

%% =============================================================================
%% Graceful shutdown via drain/2.
%% =============================================================================

drain_with_no_active_conns_returns_immediately_test_() ->
    {setup,
        fun() ->
            Name = listener_test_drain_idle,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            Name
        end,
        %% drain/2 stops the listener — cleanup is a no-op assertion.
        fun(_) -> ok end, fun(Name) ->
            {"drain returns ok,drained immediately when no conns are alive", fun() ->
                ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 1000)),
                wait_until_unregistered(Name)
            end}
        end}.

drain_waits_for_in_flight_loop_to_close_test_() ->
    {setup,
        fun() ->
            Name = listener_test_drain_loop,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => [{~"/loop", roadrunner_drain_handler, #{}}]
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun(_) -> ok end, fun({Name, Port}) ->
            {"drain delivers roadrunner_drain msg; loop handler stops cleanly", fun() ->
                %% Open a long-lived loop conn: send the request, then
                %% leave the socket open so the conn is still alive.
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(Sock, ~"GET /loop HTTP/1.1\r\nHost: x\r\n\r\n"),
                %% Wait for the loop to start (it sends a `started` chunk).
                ok = wait_for_chunk(Sock, ~"started"),
                %% Drain — handler receives {roadrunner_drain, _} and stops.
                ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 2000)),
                wait_until_unregistered(Name),
                gen_tcp:close(Sock)
            end}
        end}.

drain_timeout_kills_unresponsive_conns_test_() ->
    {setup,
        fun() ->
            Name = listener_test_drain_kill,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => [{~"/sleep", roadrunner_drain_ignore_handler, #{}}]
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun(_) -> ok end, fun({Name, Port}) ->
            {"drain timeout returns {timeout, N} and hard-kills remainders", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                ok = gen_tcp:send(
                    Sock, ~"GET /sleep HTTP/1.1\r\nHost: x\r\n\r\n"
                ),
                ok = wait_for_chunk(Sock, ~"started"),
                %% Handler ignores roadrunner_drain — drain must time out.
                ?assertMatch({timeout, N} when N > 0, roadrunner_listener:drain(Name, 100)),
                wait_until_unregistered(Name),
                gen_tcp:close(Sock)
            end}
        end}.

%% RFC 9110 §10.1.1: the interim 100 goes out once the framing says a body
%% this conn will read is coming. A request without a body gets its
%% response straight away, and a declared length over the cap gets its 413
%% at once, before the client sends any of it, with no wait to drain a
%% body the client is still holding back.
expect_continue_follows_the_body_framing_test_() ->
    {setup,
        fun() ->
            Name = listener_test_expect,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => roadrunner_echo_body_handler,
                max_content_length => 8
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            [
                {"a body within the cap gets the interim 100", fun() ->
                    Sock = expect_request(Port, ~"POST", ~"Content-Length: 3\r\n"),
                    ?assertEqual(
                        {ok, ~"HTTP/1.1 100 Continue\r\n\r\n"}, gen_tcp:recv(Sock, 0, 2000)
                    ),
                    ok = gen_tcp:send(Sock, ~"abc"),
                    {ok, Resp} = gen_tcp:recv(Sock, 0, 2000),
                    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Resp),
                    gen_tcp:close(Sock)
                end},
                {"a chunked body gets the interim 100", fun() ->
                    Sock = expect_request(Port, ~"POST", ~"Transfer-Encoding: chunked\r\n"),
                    ?assertEqual(
                        {ok, ~"HTTP/1.1 100 Continue\r\n\r\n"}, gen_tcp:recv(Sock, 0, 2000)
                    ),
                    ok = gen_tcp:send(Sock, ~"3\r\nabc\r\n0\r\n\r\n"),
                    {ok, Resp} = gen_tcp:recv(Sock, 0, 2000),
                    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Resp),
                    gen_tcp:close(Sock)
                end},
                {"a request without a body gets no 100", fun() ->
                    Sock = expect_request(Port, ~"GET", ~""),
                    {ok, Resp} = gen_tcp:recv(Sock, 0, 2000),
                    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Resp),
                    gen_tcp:close(Sock)
                end},
                {"a declared length over the cap gets an immediate 413", fun() ->
                    Sock = expect_request(Port, ~"POST", ~"Content-Length: 100\r\n"),
                    %% Well under the drain's 1 s recv timeout.
                    {ok, Resp} = gen_tcp:recv(Sock, 0, 900),
                    ?assertMatch(<<"HTTP/1.1 413 ", _/binary>>, Resp),
                    gen_tcp:close(Sock)
                end}
            ]
        end}.

expect_request(Port, Method, Framing) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(
        Sock,
        [Method, ~" / HTTP/1.1\r\nHost: x\r\n", Framing, ~"Expect: 100-continue\r\n\r\n"]
    ),
    Sock.

drain_closes_conn_stalled_mid_body_test_() ->
    {setup,
        fun() ->
            Name = listener_test_drain_body,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => roadrunner_echo_body_handler,
                %% Fifteen times the drain window below. A body read that
                %% could not see the drain would park here for the whole
                %% timeout, outlive the deadline, and be hard-killed,
                %% turning the assertion into {timeout, 1}.
                request_timeout => 30000
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun(_) -> ok end, fun({Name, Port}) ->
            {"drain closes a conn stalled mid-body instead of hard-killing it", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% `Expect: 100-continue` with no body bytes yet: the conn
                %% writes the interim 100 immediately before it starts
                %% reading the body, so receiving that line proves the conn
                %% is parked in the body read rather than still waiting on
                %% headers. Then the client goes quiet and never sends the
                %% 100 promised bytes.
                ok = gen_tcp:send(
                    Sock,
                    <<
                        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n"
                        "Expect: 100-continue\r\n\r\n"
                    >>
                ),
                ?assertMatch(
                    {ok, <<"HTTP/1.1 100 Continue", _/binary>>},
                    gen_tcp:recv(Sock, 0, 2000)
                ),
                ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 2000)),
                wait_until_unregistered(Name),
                gen_tcp:close(Sock)
            end}
        end}.

drain_closes_keep_alive_conn_after_in_flight_request_test_() ->
    {setup,
        fun() ->
            Name = listener_test_drain_ka,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_drain_pause_handler
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun(_) -> ok end, fun({Name, Port}) ->
            {"keep-alive conn closes at next loop iteration when drain msg arrives", fun() ->
                {ok, Sock} = gen_tcp:connect(
                    {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                ),
                %% Send request 1; the handler sleeps 150ms before
                %% responding. While it sleeps we kick drain in another
                %% process, which sends {roadrunner_drain, _} to this conn.
                %% Once the handler finishes, serve_loop sees the drain
                %% message in its mailbox and closes without trying
                %% to read a second keep-alive request.
                ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
                %% Brief warm-up so the conn has registered in the drain
                %% registry before drain queries members. The acceptor
                %% bumps the live-clients counter before spawning the
                %% conn; without this sleep, drain can observe
                %% counter=1 / registry=empty on a slow scheduler and
                %% time out before the handler's 150ms sleep finishes.
                timer:sleep(20),
                Self = self(),
                spawn_link(fun() ->
                    Self ! {drain_result, roadrunner_listener:drain(Name, 2000)}
                end),
                Resp1 = recv_one_full_response(Sock),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Resp1),
                %% drain returns ok,drained because the conn closes
                %% itself via the drain-pending check.
                receive
                    {drain_result, Got} ->
                        ?assertEqual({ok, drained}, Got)
                after 3000 -> error(no_drain_result)
                end,
                gen_tcp:close(Sock)
            end}
        end}.

recv_one_full_response(Sock) ->
    recv_one_full_response(Sock, <<>>).

recv_one_full_response(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Rest] ->
            CL = parse_cl(Head),
            case Rest of
                <<Body:CL/binary, _/binary>> ->
                    <<Head/binary, "\r\n\r\n", Body/binary>>;
                _ ->
                    recv_more_or_done(Sock, Acc)
            end;
        [_] ->
            recv_more_or_done(Sock, Acc)
    end.

recv_more_or_done(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, More} -> recv_one_full_response(Sock, <<Acc/binary, More/binary>>);
        %% Socket closed — return whatever's buffered so the parent
        %% match against `<<"HTTP/1.1 200 OK", _/binary>>` succeeds on
        %% the prefix bytes that did arrive before the close.
        {error, closed} -> Acc
    end.

parse_cl(Head) ->
    {match, [Cl]} = re:run(
        Head, ~"(?i)content-length:\\s*(\\d+)", [{capture, [1], binary}]
    ),
    binary_to_integer(Cl).

%% What a start says about ordinary mistakes, word for word, as it has to be
%% enough to find each one. The last ones say where it is and not what it was: a
%% value inside of an option can be a secret.
ordinary_mistakes_test_() ->
    Certs = roadrunner_test_certs:server_opts(),
    Missing = [{certfile, "/no/such.pem"}, {keyfile, "/no/such.key"}],
    Long = <<"/", (binary:copy(~"segment/", 12))/binary, "*rest/more">>,
    [
        {spawn,
            {What, fun() ->
                process_flag(trap_exit, true),
                Defaults = #{port => 0, routes => roadrunner_hello_handler},
                Result = roadrunner_listener:start_link(
                    listener_test_mistake, maps:merge(Defaults, Opts)
                ),
                Said =
                    case Result of
                        {error, {Reason, [{_, _, _, _} | _]}} -> Reason;
                        {error, Reason} -> Reason
                    end,
                ?assertEqual(Expected, Said)
            end}}
     || {What, Expected, Opts} <- [
            {"a port as text", {invalid_listener_opt, port, "8080"}, #{port => "8080"}},
            {"an empty port", {invalid_listener_opt, port, ~""}, #{port => ~""}},
            {"a port that is not set", {invalid_listener_opt, port, false}, #{port => false}},
            {"a port that is too high", {invalid_listener_opt, port, 70000}, #{port => 70000}},
            {"an address as text", {invalid_listener_opt, ip, "0.0.0.0"}, #{ip => "0.0.0.0"}},
            {"no acceptors", {invalid_listener_opt, num_acceptors, 0}, #{num_acceptors => 0}},
            {"a limit as text", {invalid_listener_opt, max_clients, ~"many"}, #{
                max_clients => ~"many"
            }},
            {"a time as text", {invalid_listener_opt, send_timeout, "5s"}, #{send_timeout => "5s"}},
            {"an unknown protocol", {invalid_listener_opt, protocols, [http4]}, #{
                protocols => [http4]
            }},
            {"a protocol as a number", {invalid_listener_opt, protocols, [http1, 2]}, #{
                protocols => [http1, 2]
            }},
            {"a misspelled option of a protocol",
                {invalid_listener_opt, protocols, [{http2, #{max_stream => 1}}]}, #{
                    protocols => [{http2, #{max_stream => 1}}]
                }},
            {"HTTP/3 without tls", {listener_opt_conflict, protocols, [http3], http3_requires_tls},
                #{
                    protocols => [http3]
                }},
            {"a missing certificate with HTTP/3",
                {invalid_listener_opt, tls, {certfile, "/no/such.pem", enoent}}, #{
                    tls => Missing, protocols => [http1, http3]
                }},
            {"tls as a list with a wrong end",
                {invalid_listener_opt, tls, [{certfile, "cert.pem"} | keyfile]}, #{
                    tls => [{certfile, "cert.pem"} | keyfile]
                }},
            {"a path with a line break",
                {invalid_listener_opt, tls, {certfile, "/no/such.pem\n", enoent}}, #{
                    tls => [{certfile, "/no/such.pem\n"}], protocols => [http3]
                }},
            {"a password that is not set", {listen_failed, {options, {password, false}}}, #{
                tls => [{password, false} | Certs]
            }},
            {"a path that is no binary", {invalid_route, {"/users", roadrunner_hello_handler}}, #{
                routes => [{"/users", roadrunner_hello_handler}]
            }},
            {"a handler as text", {invalid_route, {~"/users", "a_handler"}}, #{
                routes => [{~"/users", "a_handler"}]
            }},
            {"methods as text", {invalid_route_methods, ["GET"]}, #{
                routes => [
                    #{path => ~"/", handler => roadrunner_hello_handler, methods => ["GET"]}
                ]
            }},
            {"a wildcard inside of a long path", {invalid_route_path, Long, wildcard_not_last}, #{
                routes => [{Long, roadrunner_hello_handler}]
            }},
            {"an unknown option of static files",
                {init_route_failed, ~"/files/*path", roadrunner_static, {unknown_static_opt, dirr}},
                #{routes => [{~"/files/*path", roadrunner_static, #{dirr => "x"}}]}},
            {"a middleware that is not there",
                {invalid_middleware, no_such_middleware, {not_loaded, nofile}}, #{
                    middlewares => [no_such_middleware]
                }},
            {"a middleware as text", {invalid_middleware, "compress", not_a_middleware}, #{
                middlewares => ["compress"]
            }},
            {"a wrong option of a middleware",
                {init_middleware_failed, roadrunner_cors, {invalid_cors_opt, origins, wrong}}, #{
                    middlewares => [{roadrunner_cors, #{origins => wrong}}]
                }},
            {"tls as a map", {invalid_listener_opt, tls, #{certfile => redacted}}, #{
                tls => #{certfile => "cert.pem"}
            }},
            {"a wrong value of HTTP/3",
                {invalid_listener_opt, protocols, [{http3, #{listeners => redacted}}]}, #{
                    tls => Certs, protocols => [{http3, #{listeners => "2"}}]
                }},
            {"a rate as text", {invalid_listener_opt, rate_limit, #{rps => redacted}}, #{
                rate_limit => #{rps => ~"10"}
            }},
            {"a wrong network",
                {invalid_listener_opt, real_ip, #{trusted_proxies => [~"::1", ~"10.0.0.0/33"]}}, #{
                    real_ip => #{trusted_proxies => [~"::1", ~"10.0.0.0/33"]}
                }},
            {"a wrong value of WebSocket", {invalid_listener_opt, ws, #{idle_timeout => redacted}},
                #{
                    ws => #{idle_timeout => "5"}
                }}
            %% On OTP 27 `ssl` looks at the files only when a client comes.
            | [
                {"a missing certificate",
                    {listen_failed, {options, {certfile, {"/no/such.pem", enoent}}}}, #{
                        tls => Missing
                    }}
             || list_to_integer(erlang:system_info(otp_release)) >= 28
            ]
        ]
    ].

%% A function that returns the options may fail itself.
opts_that_fail_test_() ->
    {spawn,
        ?_test(begin
            process_flag(trap_exit, true),
            Opts = fun() -> error({badkey, ~"port"}) end,
            ?assertMatch(
                {error, {{listener_opts_failed, {badkey, ~"port"}}, [_ | _]}},
                roadrunner_listener:start_link(listener_test_opts_that_fail, Opts)
            )
        end)}.

unreachable_route_stops_the_listener_from_starting_test_() ->
    %% The reachability check runs in `init/1`, so a table with a dead route
    %% fails the boot instead of registering a listener that 404s the route.
    %% Spawned: the linked `init/1` failure sends this process an `'EXIT'` that
    %% must not bleed into the next test in the module.
    {spawn, fun() ->
        process_flag(trap_exit, true),
        Result = roadrunner_listener:start_link(listener_test_unreachable_route, #{
            port => 0,
            routes => [
                {~"/static/*path", roadrunner_hello_handler, #{}},
                {~"/static/assets/*path", roadrunner_hello_handler, #{}}
            ]
        }),
        ?assertMatch(
            {error, {{unreachable_route, 2, ~"/static/assets/*path", [{1, ~"/static/*path"}]}, _}},
            Result
        )
    end}.

reload_routes_swaps_dispatch_table_test_() ->
    {setup,
        fun() ->
            Name = listener_test_reload,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => [{~"/old", roadrunner_hello_handler, #{}}]
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({Name, Port}) ->
            {"reload_routes/2 makes new path resolvable, old one 404", fun() ->
                %% Old path is live.
                Reply1 = http_get_close(Port, ~"/old"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
                %% Swap routes — `/old` removed, `/new` added.
                ok = roadrunner_listener:reload_routes(
                    Name, [{~"/new", roadrunner_hello_handler, #{}}]
                ),
                Reply2 = http_get_close(Port, ~"/new"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
                Reply3 = http_get_close(Port, ~"/old"),
                ?assertMatch(<<"HTTP/1.1 404 ", _/binary>>, Reply3)
            end}
        end}.

reload_routes_refuses_an_unworkable_table_test_() ->
    %% A replacement table that cannot work comes back as a value. Raising here
    %% would take down a listener (and the caller) that has a perfectly good
    %% table already published, so the running one is left exactly as it was.
    {setup,
        fun() ->
            Name = listener_test_reload_reject,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => [{~"/old", roadrunner_hello_handler, #{}}]
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({Name, Port}) ->
            {"reload_routes/2 rejects a bad table and keeps serving the old one", fun() ->
                ?assertEqual(
                    {error, {unreachable_route, 2, ~"/old", [{1, ~"/old"}]}},
                    roadrunner_listener:reload_routes(Name, [
                        {~"/old", roadrunner_hello_handler, #{}},
                        {~"/old", roadrunner_hello_handler, #{}}
                    ])
                ),
                %% Still up, and the table it booted with still answers.
                ?assertEqual(accepting, roadrunner_listener:status(Name)),
                ?assertMatch(
                    <<"HTTP/1.1 200 OK", _/binary>>, http_get_close(Port, ~"/old")
                ),
                %% And a workable table still swaps in afterwards.
                ?assertEqual(
                    ok,
                    roadrunner_listener:reload_routes(
                        Name, [{~"/new", roadrunner_hello_handler, #{}}]
                    )
                ),
                ?assertMatch(
                    <<"HTTP/1.1 200 OK", _/binary>>, http_get_close(Port, ~"/new")
                )
            end}
        end}.

reload_routes_rebakes_listener_middlewares_test_() ->
    %% reload_routes/2 must re-bake the listener's `middlewares` opt
    %% onto the new route cfg. Regression guard for `do_reload_routes/2`
    %% accidentally passing `[]` instead of the real `ListenerMws` from
    %% proto_opts — that would silently strip listener-level
    %% middlewares on reloaded routes.
    {setup,
        fun() ->
            Name = listener_test_reload_listener_mws,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                middlewares => [fun roadrunner_test_middlewares:wrap_response/3],
                routes => [{~"/old", roadrunner_hello_handler, undefined}]
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({Name, Port}) ->
            {"listener middleware survives reload_routes/2 onto the new routes", fun() ->
                Reply1 = http_get_close(Port, ~"/old"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply1),
                {match, _} = re:run(Reply1, ~"x-wrapped: yes", [caseless]),
                ok = roadrunner_listener:reload_routes(
                    Name, [{~"/new", roadrunner_hello_handler, undefined}]
                ),
                Reply2 = http_get_close(Port, ~"/new"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply2),
                {match, _} = re:run(Reply2, ~"x-wrapped: yes", [caseless])
            end}
        end}.

reload_routes_with_no_proper_list_test() ->
    Name = listener_test_reload_no_list,
    Routes = [{~"/x", roadrunner_hello_handler}],
    {ok, Listener} = roadrunner_listener:start_link(Name, #{port => 0, routes => Routes}),
    try
        [
            ?assertEqual(
                {error, routes_are_no_list}, roadrunner_listener:reload_routes(Name, NoList)
            )
         || NoList <- [#{}, Routes ++ {~"/y", roadrunner_hello_handler}]
        ],
        ?assertEqual(Listener, whereis(Name))
    after
        ok = roadrunner_listener:stop(Name)
    end.

reload_routes_on_handler_listener_returns_no_routes_error_test() ->
    Name = listener_test_reload_no_routes,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => roadrunner_hello_handler
    }),
    try
        ?assertEqual(
            {error, no_routes},
            roadrunner_listener:reload_routes(Name, [{~"/x", roadrunner_hello_handler, #{}}])
        ),
        ?assertEqual(
            {error, no_routes}, roadrunner_listener:reload_routes(Name, roadrunner_hello_handler)
        )
    after
        ok = roadrunner_listener:stop(Name)
    end.

routes_persistent_term_erased_on_listener_stop_test() ->
    Name = listener_test_pt_erase,
    Routes = [{~"/x", roadrunner_hello_handler, #{}}],
    {ok, _} = roadrunner_listener:start_link(Name, #{port => 0, routes => Routes}),
    %% Term is published.
    Compiled = persistent_term:get({roadrunner_routes, Name}),
    ?assertNotEqual(undefined, Compiled),
    ok = roadrunner_listener:stop(Name),
    %% Stopping the listener erases it.
    ?assertException(error, badarg, persistent_term:get({roadrunner_routes, Name})).

single_handler_tuple_form_threads_state_test_() ->
    {setup,
        fun() ->
            Name = listener_test_single_handler_state,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => {roadrunner_state_echo_handler, #{greeting => ~"hi"}}
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            {"routes => {Mod, State} surfaces State via roadrunner_req:state/1", fun() ->
                Reply = http_get_close(Port, ~"/"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(#{greeting => ~"hi"}, binary_to_term(Body))
            end}
        end}.

single_handler_map_form_threads_state_test_() ->
    {setup,
        fun() ->
            Name = listener_test_single_handler_map,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => #{
                    handler => roadrunner_state_echo_handler,
                    state => #{greeting => ~"map"}
                }
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            {"routes => #{handler, state, ...} surfaces state via roadrunner_req:state/1", fun() ->
                Reply = http_get_close(Port, ~"/"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(#{greeting => ~"map"}, binary_to_term(Body))
            end}
        end}.

single_handler_map_form_without_state_yields_undefined_state_test_() ->
    {setup,
        fun() ->
            Name = listener_test_single_handler_map_no_state,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0,
                routes => #{handler => roadrunner_state_echo_handler}
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            {"routes => #{handler} (no state key) leaves state/1 as undefined", fun() ->
                Reply = http_get_close(Port, ~"/"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(undefined, binary_to_term(Body))
            end}
        end}.

single_handler_bare_atom_form_yields_undefined_state_test_() ->
    {setup,
        fun() ->
            Name = listener_test_single_handler_no_state,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_state_echo_handler
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            {"routes => Mod leaves state/1 as undefined", fun() ->
                Reply = http_get_close(Port, ~"/"),
                ?assertMatch(<<"HTTP/1.1 200 OK", _/binary>>, Reply),
                [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
                ?assertEqual(undefined, binary_to_term(Body))
            end}
        end}.

listener_without_routes_opt_falls_back_to_default_handler_test() ->
    Name = listener_test_default_handler_fallback,
    {ok, _} = roadrunner_listener:start_link(Name, #{port => 0}),
    try
        Port = roadrunner_listener:port(Name),
        Reply = http_get_close(Port, ~"/"),
        ?assertMatch({match, _}, re:run(Reply, ~"^HTTP/1\\.1 404")),
        ?assertMatch({match, _}, re:run(Reply, ~"no routes configured"))
    after
        ok = roadrunner_listener:stop(Name)
    end.

http_get_close(Port, Path) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
    ),
    Req = iolist_to_binary([
        ~"GET ",
        Path,
        ~" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ]),
    ok = gen_tcp:send(Sock, Req),
    Reply = drain_close(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    Reply.

drain_close(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 1000) of
        {ok, Data} -> drain_close(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

status_returns_phase_test_() ->
    {setup,
        fun() ->
            Name = listener_test_status,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_hello_handler
            }),
            Name
        end,
        fun(Name) ->
            case whereis(Name) of
                undefined -> ok;
                _ -> ok = roadrunner_listener:stop(Name)
            end
        end,
        fun(Name) ->
            {"status/1 returns accepting before drain", fun() ->
                ?assertEqual(accepting, roadrunner_listener:status(Name))
            end}
        end}.

%% gen_server replies to `drain/2` *before* `terminate/2` finishes, so
%% there's a brief window where `whereis/1` still returns the pid even
%% though the listener is on its way out. Poll until the name unregisters.
wait_until_unregistered(Name) ->
    wait_until_unregistered(Name, 50).

wait_until_unregistered(Name, 0) ->
    ?assertEqual(undefined, whereis(Name));
wait_until_unregistered(Name, N) ->
    case whereis(Name) of
        undefined ->
            ok;
        _ ->
            timer:sleep(20),
            wait_until_unregistered(Name, N - 1)
    end.

wait_for_chunk(Sock, Needle) ->
    wait_for_chunk(Sock, Needle, <<>>, 20).

wait_for_chunk(_Sock, _Needle, _Acc, 0) ->
    error(needle_not_found);
wait_for_chunk(Sock, Needle, Acc, Attempts) ->
    case gen_tcp:recv(Sock, 0, 200) of
        {ok, Data} ->
            New = <<Acc/binary, Data/binary>>,
            case binary:match(New, Needle) of
                nomatch -> wait_for_chunk(Sock, Needle, New, Attempts - 1);
                _ -> ok
            end;
        {error, _} ->
            wait_for_chunk(Sock, Needle, Acc, Attempts - 1)
    end.

%% =============================================================================
%% Per-request `logger` metadata + `roadrunner_req:request_id/1` correlation.
%% =============================================================================

logger_metadata_set_for_each_request_test_() ->
    {setup,
        fun() ->
            Name = listener_test_logger_md,
            {ok, _} = roadrunner_listener:start_link(Name, #{
                port => 0, routes => roadrunner_logger_probe_handler
            }),
            {Name, roadrunner_listener:port(Name)}
        end,
        fun({Name, _Port}) -> ok = roadrunner_listener:stop(Name) end, fun({_Name, Port}) ->
            [
                {"handler sees request_id + logger metadata populated", fun() ->
                    {Md, Id} = probe_one(Port),
                    ?assertMatch(<<_:16/binary>>, Id),
                    ?assert(is_hex_lowercase(Id)),
                    ?assertEqual(Id, maps:get(request_id, Md)),
                    ?assertEqual(~"GET", maps:get(method, Md)),
                    ?assertEqual(~"/", maps:get(path, Md)),
                    ?assertMatch({{127, 0, 0, 1}, _}, maps:get(peer, Md))
                end},
                {"keep-alive requests get distinct request_ids", fun() ->
                    {ok, Sock} = gen_tcp:connect(
                        {127, 0, 0, 1}, Port, [binary, {active, false}], 1000
                    ),
                    Id1 = probe_via_sock(Sock),
                    Id2 = probe_via_sock(Sock),
                    ok = gen_tcp:close(Sock),
                    ?assertNotEqual(Id1, Id2)
                end}
            ]
        end}.

probe_one(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    Reply = drain_to_binary(Sock),
    ok = gen_tcp:close(Sock),
    Body = http_body(Reply),
    Probe = binary_to_term(Body, [safe]),
    {maps:get(logger_metadata, Probe), maps:get(request_id, Probe)}.

probe_via_sock(Sock) ->
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    Reply = drain_one_response(Sock),
    Probe = binary_to_term(http_body(Reply), [safe]),
    maps:get(request_id, Probe).

drain_to_binary(Sock) -> drain_to_binary(Sock, <<>>).
drain_to_binary(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 1000) of
        {ok, Data} -> drain_to_binary(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

%% Read until the body of one fixed-content-length response is buffered.
drain_one_response(Sock) ->
    drain_one_response(Sock, <<>>).
drain_one_response(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Rest] ->
            CL = parse_content_length(Head),
            case Rest of
                <<Body:CL/binary, _/binary>> -> <<Head/binary, "\r\n\r\n", Body/binary>>;
                _ -> drain_one_response(Sock, recv_more(Sock, Acc))
            end;
        [_] ->
            drain_one_response(Sock, recv_more(Sock, Acc))
    end.

recv_more(Sock, Acc) ->
    {ok, Data} = gen_tcp:recv(Sock, 0, 1000),
    <<Acc/binary, Data/binary>>.

http_body(Reply) ->
    [_Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
    Body.

parse_content_length(Head) ->
    {match, [Cl]} = re:run(Head, ~"(?i)content-length:\\s*(\\d+)", [{capture, [1], binary}]),
    binary_to_integer(Cl).

is_hex_lowercase(Bin) ->
    lists:all(
        fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
        binary_to_list(Bin)
    ).

%% =============================================================================
%% try_acceptor/4 — a new acceptor for one that ended.
%% =============================================================================

acceptor_waits_for_room_test() ->
    Start = fun() -> {ok, self()} end,
    Me = self(),
    ?assertEqual(#{Me => 3}, roadrunner_listener:try_acceptor(Start, 3, 64, 10)),
    ?assertEqual(#{}, roadrunner_listener:try_acceptor(Start, 3, 63, 2)),
    ?assertEqual(1, looks_left(3)),
    %% On a node that never has much to spare it does not wait for good.
    ?assertEqual(#{Me => 3}, roadrunner_listener:try_acceptor(Start, 3, 16, 0)),
    %% But not without any: a connection could not start.
    ?assertEqual(#{}, roadrunner_listener:try_acceptor(Start, 5, 15, 0)),
    ?assertEqual(0, looks_left(5)),
    %% The log hears of it, however long no acceptor is there to say it.
    _ = erase({roadrunner_conn, warned_no_process}),
    ?assertEqual(#{}, roadrunner_listener:try_acceptor(Start, 6, 0, 0)),
    ?assertNotEqual(undefined, get({roadrunner_conn, warned_no_process})),
    ?assertEqual(
        #{}, roadrunner_listener:try_acceptor(fun() -> error(system_limit) end, 4, 64, 0)
    ),
    ?assert(looks_left(4) > 0).

looks_left(Number) ->
    receive
        {start_acceptor, Number, Left} -> Left
    after 5000 -> error(no_timer)
    end.

killed_acceptors_are_replaced_until_they_are_too_many_test() ->
    Trap = process_flag(trap_exit, true),
    Name = killed_acceptors,
    {ok, Listener} = roadrunner_listener:start_link(Name, #{
        port => 0, num_acceptors => 2, routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(Name),
    Kill = fun() ->
        [Pid | _] = await_acceptors_of(Name, 2),
        exit(Pid, kill)
    end,
    [
        begin
            true = Kill(),
            {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
            ok = gen_tcp:close(Sock)
        end
     || _ <- lists:seq(1, 5)
    ],
    ?assertEqual(Listener, whereis(Name)),
    true = Kill(),
    receive
        {'EXIT', Listener, Reason} -> ?assertEqual(killed, Reason)
    after 5000 -> error(still_there)
    end,
    process_flag(trap_exit, Trap).

%% However often it happens, it is no fault.
acceptors_without_a_process_do_not_stop_the_listener_test() ->
    Name = acceptors_without_a_process,
    {ok, Listener} = roadrunner_listener:start_link(Name, #{
        port => 0, num_acceptors => 7, routes => roadrunner_hello_handler
    }),
    Ended = await_acceptors_of(Name, 7),
    _ = [exit(Pid, {shutdown, {no_process, system_limit}}) || Pid <- Ended],
    New = await_acceptors_of(Name, 7),
    ?assertEqual(New, New -- Ended),
    ?assertEqual(Listener, whereis(Name)),
    ok = roadrunner_listener:stop(Name).

%% The acceptors of a listener, once there are `N`.
await_acceptors_of(Name, N) ->
    Pids = [
        Pid
     || Pid <- processes(),
        {roadrunner_acceptor, Listener, _} <- [proc_lib:get_label(Pid)],
        Listener =:= Name
    ],
    case length(Pids) of
        N ->
            Pids;
        _ ->
            timer:sleep(10),
            await_acceptors_of(Name, N)
    end.
