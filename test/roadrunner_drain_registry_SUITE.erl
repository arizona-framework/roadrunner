-module(roadrunner_drain_registry_SUITE).
-moduledoc """
What `roadrunner_listener:drain/2` does to a process added with
`roadrunner_listener:register_for_drain/2`: it is told, killed if it is
still alive at the deadline, and never waited on.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    registered_process_is_killed_at_the_deadline/1,
    registered_process_outlives_a_drain_that_ends_early/1
]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        registered_process_is_killed_at_the_deadline,
        registered_process_outlives_a_drain_that_ends_early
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

%% --- helpers ---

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
