-module(roadrunner_stop_during_restart_SUITE).
-moduledoc """
Stopping roadrunner at the moment its supervisor restarts a listener: the
stop waits for the restart, so the restart must not wait for whoever does
the stop. Before OTP 29 that is the application controller, so only there
do `tls_listener` and `http3_listener` fail when a restart asks it, and
`tls_listener_without_ssl`, which has to ask, when it asks for ever. The
case with the stop of a node never hung: the controller answers during
that one.

The order is forced. The options of the listener come from a fun, which
holds the restart until the supervisor was told to shut down.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    plain_listener/1,
    tls_listener/1,
    http3_listener/1,
    tls_listener_without_ssl/1,
    an_answer_is_not_waited_for_ever/1,
    tls_listener_as_the_node_stops/1
]).
%% Called on the node that is stopped.
-export([stop_node_during_restart/1]).

-define(NAME, stop_during_restart).

suite() ->
    [{timetrap, {seconds, 90}}].

all() ->
    [
        plain_listener,
        tls_listener,
        http3_listener,
        tls_listener_without_ssl,
        an_answer_is_not_waited_for_ever,
        tls_listener_as_the_node_stops
    ].

init_per_testcase(_Case, Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = application:stop(roadrunner),
    ok.

plain_listener(_Config) ->
    ?assertEqual(stopped, stop_during_restart(#{})).

tls_listener(_Config) ->
    ?assertEqual(stopped, stop_during_restart(tls())).

http3_listener(_Config) ->
    ?assertEqual(stopped, stop_during_restart((tls())#{protocols => [http3]})).

tls_listener_without_ssl(_Config) ->
    ?assertEqual(stopped, stop_during_restart(tls(), fun() -> ok = application:stop(ssl) end)).

an_answer_is_not_waited_for_ever(_Config) ->
    Ask = fun roadrunner_listener:ask_within/2,
    ?assertEqual({ok, []}, Ask(fun() -> {ok, []} end, 20000)),
    ?assertEqual({error, no}, Ask(fun() -> {error, no} end, 20000)),
    ?assertEqual({error, gone}, Ask(fun() -> exit(gone) end, 20000)),
    ?assertEqual({error, timeout}, Ask(fun() -> receive
        after infinity -> ok
        end end, 0)),
    ?assertEqual({messages, []}, process_info(self(), messages)).

tls_listener_as_the_node_stops(_Config) ->
    PaArgs = lists:append([["-pa", Dir] || Dir <- code:get_path()]),
    {ok, Peer, _Node} = peer:start_link(#{connection => standard_io, args => PaArgs}),
    Monitor = monitor(process, Peer),
    %% Not a call: the node could be gone before its answer is.
    ok = peer:cast(Peer, ?MODULE, stop_node_during_restart, [tls()]),
    receive
        {'DOWN', Monitor, process, Peer, _} -> ok
    after 45000 -> error(node_does_not_stop)
    end.

stop_node_during_restart(Opts) ->
    %% `ssl` first: a node stops what it started last first, so `ssl` still
    %% runs when the listener looks for it.
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Restarting = held_restart(Opts),
    ok = init:stop(),
    release_once_told(Restarting).

%% `application:stop/1` in the middle of a restart, and whether it returned.
stop_during_restart(Opts) ->
    stop_during_restart(Opts, fun() -> ok end).

%% `Before` runs while the restart stands still.
stop_during_restart(Opts, Before) ->
    Restarting = held_restart(Opts),
    ok = Before(),
    {Stopper, Monitor} = spawn_monitor(fun() -> ok = application:stop(roadrunner) end),
    ok = release_once_told(Restarting),
    receive
        {'DOWN', Monitor, process, Stopper, Reason} ->
            ?assertEqual(normal, Reason),
            stopped
    after 20000 ->
        %% Ends the wait, so the cases after this one can run.
        Stack = process_info(Restarting, current_stacktrace),
        exit(Restarting, kill),
        {hangs, Stack}
    end.

%% A listener whose restart stands still before it looks at its options.
held_restart(Opts0) ->
    Self = self(),
    Opts = Opts0#{port => 0, routes => roadrunner_hello_handler},
    Hold = atomics:new(1, []),
    {ok, Listener} = supervisor:start_child(roadrunner_sup, #{
        id => ?NAME,
        start => {roadrunner_listener, start_link, [?NAME, fun() -> held(Hold, Self, Opts) end]}
    }),
    ok = atomics:put(Hold, 1, 1),
    exit(Listener, kill),
    receive
        {restarting, Restarting} -> Restarting
    after 20000 -> error(no_restart)
    end.

held(Hold, Test, Opts) ->
    case atomics:exchange(Hold, 1, 0) of
        0 ->
            Opts;
        1 ->
            %% Nobody would let it go on once the test is gone, and it would
            %% hold up every stop after that.
            Monitor = monitor(process, Test),
            Test ! {restarting, self()},
            receive
                go_on ->
                    true = demonitor(Monitor, [flush]),
                    Opts;
                {'DOWN', Monitor, process, Test, _} ->
                    exit(test_is_gone)
            end
    end.

%% The supervisor cannot take the order to shut down while it waits for the
%% restart, so it stands in its mailbox. Whoever does the stop waits by then.
release_once_told(Restarting) ->
    {messages, Messages} = process_info(whereis(roadrunner_sup), messages),
    case [told || {'EXIT', _, shutdown} <- Messages] of
        [_ | _] ->
            Restarting ! go_on,
            ok;
        [] ->
            receive
            after 1 -> release_once_told(Restarting)
            end
    end.

tls() ->
    #{tls => roadrunner_test_certs:server_opts()}.
