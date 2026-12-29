-module(roadrunner_listener_lifecycle_SUITE).
-moduledoc """
How a listener under `roadrunner_sup` ends: stopped, drained, failing to
start, or taken down by a linked process. Each way leaves nothing published
behind, an abnormal exit of a linked process still restarts the listener,
and a drained listener stays down until started again.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    stop_listener_erases_published_terms/1,
    failed_start_erases_published_terms/1,
    acceptors_that_keep_crashing_restart_the_listener/1,
    normal_exit_of_a_linked_process_is_ignored/1,
    drained_listener_stays_down/1,
    drained_listener_starts_again/1,
    draining_listener_answers_calls/1,
    stopped_listener_tells_its_registry/1,
    drained_listener_tells_its_registry_once/1,
    stop_erases_routes_before_the_quic_pool_goes/1
]).
%% Started by the QUIC pool in `stop_erases_routes_before_the_quic_pool_goes`.
-export([start_order_probe/2, order_probe/3]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        stop_listener_erases_published_terms,
        failed_start_erases_published_terms,
        acceptors_that_keep_crashing_restart_the_listener,
        normal_exit_of_a_linked_process_is_ignored,
        drained_listener_stays_down,
        drained_listener_starts_again,
        draining_listener_answers_calls,
        stopped_listener_tells_its_registry,
        drained_listener_tells_its_registry_once,
        stop_erases_routes_before_the_quic_pool_goes
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(roadrunner).

stop_listener_erases_published_terms(_Config) ->
    {ok, _} = roadrunner:start_listener(lifecycle_stop, opts(0)),
    ?assertEqual(2, length(published(lifecycle_stop))),
    ok = roadrunner:stop_listener(lifecycle_stop),
    ?assertEqual([], published(lifecycle_stop)).

failed_start_erases_published_terms(_Config) ->
    %% The port is taken, so the listen fails after the routes went out.
    {ok, Taken} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(Taken),
    try
        ?assertMatch({error, _}, roadrunner:start_listener(lifecycle_taken, opts(Port))),
        ?assertEqual([], published(lifecycle_taken))
    after
        ok = gen_tcp:close(Taken)
    end.

acceptors_that_keep_crashing_restart_the_listener(_Config) ->
    %% One that crashes is replaced. When they keep crashing the listener shares
    %% their fate: it goes down, through its cleanup, and its supervisor starts it
    %% again.
    {ok, Pid} = roadrunner:start_listener(lifecycle_crash, (opts(0))#{num_acceptors => 6}),
    Mon = monitor(process, Pid),
    _ = [Pid ! {'EXIT', acceptor(Pid), crash} || _ <- lists:seq(1, 5)],
    ?assertEqual(Pid, whereis(lifecycle_crash)),
    exit(acceptor(Pid), crash),
    receive
        {'DOWN', Mon, process, Pid, Reason} -> ?assertEqual(crash, Reason)
    end,
    [Restarted] = [P || {lifecycle_crash, P, _, _} <- supervisor:which_children(roadrunner_sup)],
    ?assertNotEqual(Pid, Restarted),
    ?assertEqual(2, length(published(lifecycle_crash))),
    ok = roadrunner:stop_listener(lifecycle_crash).

normal_exit_of_a_linked_process_is_ignored(_Config) ->
    %% Any but an acceptor: one that ends takes the listener down
    %% (`roadrunner_drain_registry_SUITE`).
    {ok, Pid} = roadrunner:start_listener(lifecycle_normal, opts(0)),
    Pid ! {'EXIT', spawn(fun() -> ok end), normal},
    ?assertEqual(Pid, whereis(lifecycle_normal)),
    ?assert(is_integer(roadrunner_listener:port(lifecycle_normal))),
    ok = roadrunner:stop_listener(lifecycle_normal).

drained_listener_stays_down(_Config) ->
    %% Drain ends the listener normally, so its supervisor leaves it down.
    {ok, Pid} = roadrunner:start_listener(lifecycle_drain, opts(0)),
    Mon = monitor(process, Pid),
    ?assertEqual({ok, drained}, roadrunner_listener:drain(lifecycle_drain, 1000)),
    receive
        {'DOWN', Mon, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    end,
    ?assertMatch(
        [undefined], [P || {lifecycle_drain, P, _, _} <- supervisor:which_children(roadrunner_sup)]
    ),
    ?assertEqual(undefined, whereis(lifecycle_drain)),
    ?assertNot(lists:member(lifecycle_drain, roadrunner:listeners())),
    ?assertEqual([], published(lifecycle_drain)),
    ok = roadrunner:stop_listener(lifecycle_drain),
    ?assertEqual({error, not_found}, roadrunner:stop_listener(lifecycle_drain)).

drained_listener_starts_again(_Config) ->
    %% `drain/2` returns once the listener is gone, so restarting it right
    %% away needs no wait.
    {ok, Pid} = roadrunner:start_listener(lifecycle_redrain, opts(0)),
    ?assertEqual({ok, drained}, roadrunner_listener:drain(lifecycle_redrain, 1000)),
    ?assertNot(is_process_alive(Pid)),
    {ok, Again} = roadrunner:start_listener(lifecycle_redrain, opts(0)),
    ?assertNotEqual(Pid, Again),
    ?assertEqual(Again, whereis(lifecycle_redrain)),
    ?assert(lists:member(lifecycle_redrain, roadrunner:listeners())),
    ok = roadrunner:stop_listener(lifecycle_redrain).

draining_listener_answers_calls(_Config) ->
    %% A connection that ignores the drain holds it to its deadline. Until
    %% then the listener reports itself draining, counts the connection,
    %% and a second drain gets the same result as the first.
    {ok, _} = roadrunner:start_listener(lifecycle_draining, #{
        port => 0, routes => [{~"/sleep", roadrunner_drain_ignore_handler, #{}}]
    }),
    Port = roadrunner_listener:port(lifecycle_draining),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET /sleep HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, _Started} = gen_tcp:recv(Sock, 0, 2000),
    Self = self(),
    Drain = fun() -> Self ! {drained, roadrunner_listener:drain(lifecycle_draining, 1000)} end,
    _ = spawn(Drain),
    ok = wait_for_draining(lifecycle_draining),
    ?assertMatch(#{active_clients := 1}, roadrunner_listener:info(lifecycle_draining)),
    _ = spawn(Drain),
    [
        receive
            {drained, Result} -> ?assertEqual({timeout, 1}, Result)
        end
     || _ <- [first, second]
    ],
    ?assertEqual(undefined, whereis(lifecycle_draining)),
    ok = gen_tcp:close(Sock).

stopped_listener_tells_its_registry(_Config) ->
    %% A process in the drain registry hears of a stop as of a drain, the
    %% stop's moment as the deadline: no one waits for it.
    {ok, _} = roadrunner:start_listener(lifecycle_told, opts(0)),
    ok = roadrunner_listener:register_for_drain(lifecycle_told, self()),
    Before = erlang:monotonic_time(millisecond),
    ok = roadrunner:stop_listener(lifecycle_told),
    receive
        {roadrunner_drain, Deadline} ->
            ?assert(Deadline >= Before),
            ?assert(Deadline =< erlang:monotonic_time(millisecond))
    after 0 -> ct:fail(not_told)
    end.

drained_listener_tells_its_registry_once(_Config) ->
    %% A drain tells the registry as it begins; the listener's exit at its
    %% end tells no one again.
    {ok, _} = roadrunner:start_listener(lifecycle_once, opts(0)),
    ok = roadrunner_listener:register_for_drain(lifecycle_once, self()),
    ?assertEqual({ok, drained}, roadrunner_listener:drain(lifecycle_once, 1000)),
    receive
        {roadrunner_drain, _} -> ok
    after 0 -> ct:fail(not_told)
    end,
    receive
        {roadrunner_drain, _} = Again -> ct:fail({told_again, Again})
    after 0 -> ok
    end,
    ok = roadrunner:stop_listener(lifecycle_once).

stop_erases_routes_before_the_quic_pool_goes(_Config) ->
    %% The published terms go before the QUIC pool: should the pool hold the
    %% stop past the listener's shutdown timeout under `roadrunner_sup`,
    %% nothing is left published. A child added to the pool reports what is
    %% published as the pool stops it.
    {ok, _} = application:ensure_all_started(ssl),
    {ok, Pid} = roadrunner:start_listener(lifecycle_order, #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => [
            #{path => ~"/", handler => roadrunner_h3_test_handler, rate_limit => #{rate => 1000}}
        ]
    }),
    ?assertEqual(2, length(published(lifecycle_order))),
    {ok, _} = supervisor:start_child(quic_pool(Pid), #{
        id => order_probe,
        start => {?MODULE, start_order_probe, [self(), lifecycle_order]},
        restart => temporary,
        shutdown => 1000
    }),
    ok = roadrunner:stop_listener(lifecycle_order),
    receive
        {published_as_the_pool_stops, Published} -> ?assertEqual([], Published)
    after 0 -> ct:fail(no_report)
    end.

%% --- helpers ---

wait_for_draining(Name) ->
    case roadrunner_listener:status(Name) of
        draining -> ok;
        accepting -> wait_for_draining(Name)
    end.

%% A route with its own `rate_limit`, so the listener publishes both its
%% routes and its route bucket store.
opts(Port) ->
    #{
        port => Port,
        routes => [
            #{path => ~"/", handler => roadrunner_hello_handler, rate_limit => #{rate => 1}}
        ]
    }.

published(Name) ->
    [K || {{_, N} = K, _} <- persistent_term:get(), N =:= Name].

%% One of the listener's acceptors, from the last field of its state: by its
%% label it is only found once it has run.
acceptor(ListenerPid) ->
    State = sys:get_state(ListenerPid),
    hd(maps:keys(element(tuple_size(State), State))).

%% The QUIC pool a listener links to.
quic_pool(ListenerPid) ->
    {links, Links} = process_info(ListenerPid, links),
    [Pool] = [
        P
     || P <- Links,
        is_pid(P),
        proc_lib:translate_initial_call(P) =:= {supervisor, roadrunner_quic_listener_sup, 1}
    ],
    Pool.

%% A child of the QUIC pool that tells `Case` what of `Name` is still
%% published when the pool stops it.
start_order_probe(Case, Name) ->
    proc_lib:start_link(?MODULE, order_probe, [self(), Case, Name]).

order_probe(Parent, Case, Name) ->
    _ = process_flag(trap_exit, true),
    ok = proc_lib:init_ack(Parent, {ok, self()}),
    receive
        {'EXIT', Parent, _Reason} ->
            Case ! {published_as_the_pool_stops, published(Name)}
    end.
