-module(roadrunner_drain_registry_SUITE).
-moduledoc """
Who `roadrunner_listener:drain/2` tells. A process added with
`roadrunner_listener:register_for_drain/2` is told, killed if it is still
alive at the deadline, and never waited on. A connection that an acceptor
had in hand as the drain began is told like the others, and one that died is
not waited for.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    registered_process_is_killed_at_the_deadline/1,
    registered_process_outlives_a_drain_that_ends_early/1,
    a_drain_does_not_wait_for_the_dead/1,
    a_drain_waits_for_its_acceptors/1,
    a_drain_without_time_waits_for_them_too/1,
    a_stop_waits_for_its_acceptors/1,
    a_stop_during_a_drain_waits_for_them_too/1,
    a_connection_without_a_registry_is_told_to_end/1,
    an_acceptor_that_dies_in_a_drain_does_no_harm/1,
    a_stuck_acceptor_holds_no_drain_up/1,
    a_stuck_acceptor_holds_no_stop_up/1,
    a_listen_socket_closed_from_outside_ends_the_listener/1,
    a_listener_ends_quietly_as_the_node_stops/1
]).
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        registered_process_is_killed_at_the_deadline,
        registered_process_outlives_a_drain_that_ends_early,
        a_drain_does_not_wait_for_the_dead,
        a_drain_waits_for_its_acceptors,
        a_drain_without_time_waits_for_them_too,
        a_stop_waits_for_its_acceptors,
        a_stop_during_a_drain_waits_for_them_too,
        a_connection_without_a_registry_is_told_to_end,
        an_acceptor_that_dies_in_a_drain_does_no_harm,
        a_stuck_acceptor_holds_no_drain_up,
        a_stuck_acceptor_holds_no_stop_up,
        a_listen_socket_closed_from_outside_ends_the_listener,
        a_listener_ends_quietly_as_the_node_stops
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(roadrunner).

registered_process_is_killed_at_the_deadline(_Config) ->
    %% A conn that ignores the drain holds it to its deadline, where the
    %% registered process is killed with it, though it traps exits.
    Name = drain_registry_killed,
    {ok, _} = roadrunner:start_listener(Name, #{
        port => 0, routes => [{~"/sleep", roadrunner_drain_ignore_handler, #{}}]
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET /sleep HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, _Started} = gen_tcp:recv(Sock, 0, 2000),
    {Pid, Mon} = spawn_monitor(fun() ->
        _ = process_flag(trap_exit, true),
        receive
            stop -> ok
        end
    end),
    ok = roadrunner_listener:register_for_drain(Name, Pid),
    ?assertEqual({timeout, 1}, roadrunner_listener:drain(Name, 100)),
    receive
        {'DOWN', Mon, process, Pid, Reason} -> ?assertEqual(killed, Reason)
    end,
    ok = gen_tcp:close(Sock).

registered_process_outlives_a_drain_that_ends_early(_Config) ->
    %% With no conn open the drain ends at once: the registered process is
    %% told, but neither waited on nor killed.
    Name = drain_registry_early,
    {ok, _} = roadrunner:start_listener(Name, #{port => 0, routes => roadrunner_hello_handler}),
    Self = self(),
    {Pid, Mon} = spawn_monitor(fun() -> told(Self) end),
    ok = roadrunner_listener:register_for_drain(Name, Pid),
    ?assertEqual({ok, drained}, roadrunner_listener:drain(Name, 30_000)),
    ?assertMatch({roadrunner_drain, _}, told_with(Pid)),
    ?assert(is_process_alive(Pid)),
    Pid ! stop,
    receive
        {'DOWN', Mon, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    end.

a_drain_does_not_wait_for_the_dead(_Config) ->
    %% A connection killed by a signal gives its slot back only when the listener looks for
    %% it, which it does by itself once a minute, and here never. One dies before the drain
    %% and one in it.
    Name = drain_registry_dead,
    true = register(drain_registry_test, self()),
    {ok, _} = roadrunner:start_listener(Name, #{
        port => 0, routes => ?MODULE, slot_reconciliation => disabled
    }),
    {_, Before} = open_request(Name),
    {_, During} = open_request(Name),
    ok = kill(Before),
    Drain = in_background(fun() -> roadrunner_listener:drain(Name, 600_000) end),
    ok = draining(Name),
    ok = kill(During),
    ?assertEqual({ok, drained}, result(Drain)),
    true = unregister(drain_registry_test).

%% Says which process serves it, and never answers.
handle(_Req) ->
    drain_registry_test ! {serves, self()},
    receive
    after infinity -> ok
    end.

open_request(Name) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(Name), [binary, {active, false}], 1000
    ),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    receive
        {serves, Pid} -> {Sock, Pid}
    end.

kill(Pid) ->
    Mon = monitor(process, Pid),
    true = exit(Pid, kill),
    receive
        {'DOWN', Mon, process, Pid, killed} -> ok
    end.

a_drain_waits_for_its_acceptors(_Config) ->
    %% An acceptor can have a connection in hand when the listen socket
    %% closes, and registers it only after that. So the listener tells the
    %% connections once its acceptors have ended, and answers calls until
    %% then.
    with_held_acceptor(drain_registry_wait, fun(Name, Listener, Acceptor) ->
        Drain = in_background(fun() -> roadrunner_listener:drain(Name, 5000) end),
        ok = draining(Name),
        Acceptor ! go,
        ?assertEqual(acceptor_ended, first_of(Listener, Acceptor)),
        ?assertEqual({ok, drained}, result(Drain))
    end).

a_drain_without_time_waits_for_them_too(_Config) ->
    %% Or the listener would end with a connection still in hand, which then
    %% nobody tells.
    with_held_acceptor(drain_registry_zero, fun(Name, Listener, Acceptor) ->
        Drain = in_background(fun() -> roadrunner_listener:drain(Name, 0) end),
        ok = draining(Name),
        %% The timer of a drain that did not wait would have run out by now.
        receive
            {trace, Listener, send, {roadrunner_drain, _}, _Conn} -> error(told_too_early)
        after 100 -> ok
        end,
        Acceptor ! go,
        ?assertEqual(acceptor_ended, first_of(Listener, Acceptor)),
        ?assertMatch({_, _}, result(Drain))
    end).

a_stop_during_a_drain_waits_for_them_too(_Config) ->
    process_flag(trap_exit, true),
    with_held_acceptor(drain_registry_both, fun(Name, Listener, Acceptor) ->
        {_Drainer, _Mon} = in_background(fun() -> roadrunner_listener:drain(Name, 5000) end),
        ok = draining(Name),
        Stop = in_background(fun() -> roadrunner_listener:stop(Name) end),
        receive
            {trace, Listener, 'receive', {system, _From, {terminate, _Reason}}} -> ok
        end,
        Acceptor ! go,
        ?assertEqual(acceptor_ended, first_of(Listener, Acceptor)),
        ?assertEqual(ok, result(Stop))
    end).

a_connection_without_a_registry_is_told_to_end(_Config) ->
    %% An acceptor can be so late that the listener is gone, and its registry
    %% with it, when it starts the connection it had in hand.
    Table = ets:new(?MODULE, [public]),
    Opts = roadrunner_test_proto_opts:new(#{drain_table => Table, graceful_drain => true}),
    ok = roadrunner_conn:register_for_drain(self(), Opts),
    ?assertMatch([{Pid, _}] when Pid =:= self(), ets:tab2list(Table)),
    true = ets:delete(Table),
    ok = roadrunner_conn:register_for_drain(self(), Opts),
    Told =
        receive
            {roadrunner_drain, _Deadline} -> true
        after 0 -> false
        end,
    ?assert(Told).

a_stop_waits_for_its_acceptors(_Config) ->
    with_held_acceptor(drain_registry_stop, fun(Name, Listener, Acceptor) ->
        Stop = in_background(fun() -> roadrunner_listener:stop(Name) end),
        receive
            {trace, Listener, 'receive', {system, _From, {terminate, _Reason}}} -> ok
        end,
        Acceptor ! go,
        ?assertEqual(acceptor_ended, first_of(Listener, Acceptor)),
        ?assertEqual(ok, result(Stop))
    end).

an_acceptor_that_dies_in_a_drain_does_no_harm(_Config) ->
    %% It was to end anyway. Taking the listener down with it would end the
    %% connections the drain still waits for.
    with_held_acceptor(drain_registry_dies, fun(Name, Listener, Acceptor) ->
        Drain = in_background(fun() -> roadrunner_listener:drain(Name, 5000) end),
        ok = draining(Name),
        true = exit(Acceptor, kill),
        ?assertEqual(acceptor_ended, first_of(Listener, Acceptor)),
        ?assertEqual({ok, drained}, result(Drain))
    end).

a_stuck_acceptor_holds_no_drain_up(_Config) ->
    %% The connections are told after a second though the acceptor is still
    %% held. It ends later, which the listener has no use for.
    with_held_acceptor(drain_registry_stuck, fun(Name, Listener, Acceptor) ->
        Drain = in_background(fun() -> roadrunner_listener:drain(Name, 5000) end),
        ?assertEqual(connections_told, first_of(Listener, Acceptor)),
        ?assertEqual({ok, drained}, result(Drain)),
        Acceptor ! go
    end).

a_stuck_acceptor_holds_no_stop_up(_Config) ->
    Stuck = spawn_link(fun() ->
        receive
            stop -> ok
        end
    end),
    ?assertEqual(ok, roadrunner_listener:await_ends([Stuck], 0)),
    ?assertEqual({monitors, []}, process_info(self(), monitors)),
    Stuck ! stop,
    ok.

a_listen_socket_closed_from_outside_ends_the_listener(_Config) ->
    %% Its acceptors end then, and nobody would take a client any more. It
    %% goes down, so its supervisor starts it afresh.
    process_flag(trap_exit, true),
    {ok, Listener} = roadrunner_listener:start_link(drain_registry_closed, #{
        port => 0, num_acceptors => 1, routes => roadrunner_hello_handler
    }),
    [LSocket] = roadrunner_secret:reveal(element(2, sys:get_state(Listener))),
    ok = roadrunner_transport:close(LSocket),
    receive
        {'EXIT', Listener, Reason} -> ?assertEqual(listen_socket_closed, Reason)
    end.

a_listener_ends_quietly_as_the_node_stops(Config) ->
    %% `ssl` stops first there, and closes nothing: the next client finds the
    %% listen socket of no use. Nobody did anything wrong.
    ?assertEqual(shutdown, roadrunner_listener:closed_from_outside({stopping, started})),
    ?assertEqual(
        listen_socket_closed, roadrunner_listener:closed_from_outside(init:get_status())
    ),
    Dir = ?config(priv_dir, Config),
    PaArgs = lists:append([["-pa", Path] || Path <- code:get_path()]),
    {ok, Peer, _Node} = peer:start_link(#{connection => standard_io, args => PaArgs}),
    Monitor = monitor(process, Peer),
    %% Not a call: the node could be gone before its answer is.
    ok = peer:cast(Peer, roadrunner_test_node_stop, stop_node, [
        Dir, #{tls => roadrunner_test_certs:server_opts()}
    ]),
    receive
        {'DOWN', Monitor, process, Peer, _} -> ok
    end,
    ?assertEqual({ok, [{shutdown, undefined}]}, file:consult(filename:join(Dir, "ended.term"))),
    ?assertEqual({ok, <<>>}, file:read_file(filename:join(Dir, "errors.log"))).

%% --- helpers ---

%% Run `Fun` with a listener that serves one idle client and whose one
%% acceptor is held, in the event of a second client it refuses, until it is
%% told `go`. The messages the listener gets and sends are traced.
with_held_acceptor(Name, Fun) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    {ok, Listener} = roadrunner:start_listener(Name, #{
        port => 0, num_acceptors => 1, max_clients => 1, routes => roadrunner_keepalive_handler
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Served} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Served, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    ?assertMatch({ok, <<"HTTP/1.1 200 ", _/binary>>}, gen_tcp:recv(Served, 0, 2000)),
    Self = self(),
    HandlerId = {?MODULE, make_ref()},
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, listener, conn_rejected],
        fun(_Event, _Measure, #{listener_name := Of}, _Cfg) ->
            Of =:= Name andalso held(Self)
        end,
        undefined
    ),
    try
        {ok, Refused} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
        Acceptor =
            receive
                {held, Pid} -> Pid
            end,
        1 = erlang:trace(Listener, true, [send, 'receive']),
        _ = Fun(Name, Listener, Acceptor),
        [ok = gen_tcp:close(S) || S <- [Served, Refused]],
        ok
    after
        ok = telemetry:detach(HandlerId)
    end.

held(Test) ->
    Test ! {held, self()},
    receive
        go -> ok
    end.

%% What a traced listener does first: hear that its acceptor ended, or tell
%% a connection of the drain.
first_of(Listener, Acceptor) ->
    receive
        {trace, Listener, 'receive', {'EXIT', Acceptor, _}} -> acceptor_ended;
        {trace, Listener, 'receive', {'DOWN', _, process, Acceptor, _}} -> acceptor_ended;
        {trace, Listener, send, {roadrunner_drain, _}, _Conn} -> connections_told
    end.

draining(Name) ->
    case roadrunner_listener:status(Name) of
        draining -> ok;
        accepting -> draining(Name)
    end.

in_background(Fun) ->
    spawn_monitor(fun() -> exit({result, Fun()}) end).

result({Pid, Mon}) ->
    receive
        {'DOWN', Mon, process, Pid, {result, Result}} -> Result
    end.

%% Pass on each message but `stop` to `To`, tagged with this process.
told(To) ->
    receive
        stop ->
            ok;
        Msg ->
            To ! {told, self(), Msg},
            told(To)
    end.

told_with(Pid) ->
    receive
        {told, Pid, Msg} -> Msg
    after 5000 -> ct:fail(not_told)
    end.
