-module(roadrunner_restarts_SUITE).
-moduledoc """
What ends with what: a listener comes back whatever ended it, and takes no
client before all of it has started.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    a_listener_comes_back_when_its_quic_pool_gives_up/1,
    a_listener_that_is_told_to_shut_down_stays_down/1,
    no_client_is_served_by_a_listener_that_fails_to_start/1
]).
%% Handler callback.
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        a_listener_comes_back_when_its_quic_pool_gives_up,
        a_listener_that_is_told_to_shut_down_stays_down,
        no_client_is_served_by_a_listener_that_fails_to_start
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(roadrunner).

end_per_testcase(_Case, _Config) ->
    _ = roadrunner:stop_listener(?MODULE),
    ok.

handle(Req) ->
    {{200, [], ~"served"}, Req}.

a_listener_comes_back_when_its_quic_pool_gives_up(_Config) ->
    %% A supervisor that has restarted its children too often ends with `shutdown`, which
    %% the supervisor of the listener takes for an end that was wanted.
    {ok, Listener} = start(0, #{}),
    Gone = monitor(process, Listener),
    [Pool] = pools(Listener),
    ok = kill_children(Pool, 11),
    comes_back(Listener, Gone, {quic_pool_ended, shutdown}),
    ?assertMatch([_], pools(whereis(?MODULE))).

a_listener_that_is_told_to_shut_down_stays_down(_Config) ->
    %% By any process: that says that it is to end, also with HTTP/3.
    {ok, Listener} = start(0, #{}),
    Gone = monitor(process, Listener),
    true = exit(Listener, shutdown),
    receive
        {'DOWN', Gone, process, Listener, Reason} -> ?assertEqual(shutdown, Reason)
    after 10000 -> error(still_there)
    end,
    %% The supervisor may hear of it later than this process, and does all that it does
    %% about it in one step.
    Child = fun() -> [Pid || {?MODULE, Pid, _, _} <- supervisor:which_children(roadrunner_sup)] end,
    ok = until(fun() -> Child() =/= [Listener] end),
    ?assertEqual([], [Pid || Pid <- Child(), is_pid(Pid)]).

no_client_is_served_by_a_listener_that_fails_to_start(_Config) ->
    %% Its TCP port is free and its UDP port is not, so its start fails at HTTP/3, and a
    %% client that is there from the first moment on must not get an answer before that.
    {ok, Taken} = gen_udp:open(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Taken),
    Client = self(),
    Asks = spawn_link(fun() -> Client ! {self(), ask(Port)} end),
    ?assertMatch({error, _}, start(Port, #{ip => {127, 0, 0, 1}})),
    Asks ! stop,
    receive
        {Asks, Answers} -> ?assertEqual([], Answers)
    end,
    ok = gen_udp:close(Taken).

%% --- helpers ---

start(Port, Opts) ->
    roadrunner:start_listener(?MODULE, Opts#{
        port => Port,
        routes => ?MODULE,
        protocols => [http1, http3],
        tls => roadrunner_test_certs:server_opts()
    }).

pools(Listener) ->
    {links, Links} = process_info(Listener, links),
    [
        Pid
     || Pid <- Links,
        is_pid(Pid),
        proc_lib:translate_initial_call(Pid) =:= {supervisor, roadrunner_quic_listener_sup, 1}
    ].

comes_back(Listener, Gone, Expected) ->
    receive
        {'DOWN', Gone, process, Listener, Reason} -> ?assertEqual(Expected, Reason)
    after 10000 -> error(still_there)
    end,
    ok = until(fun() -> lists:member(?MODULE, roadrunner:listeners()) end),
    ok = until(fun() -> is_pid(whereis(?MODULE)) end),
    %% It has its name before it has started, and answers after that.
    _ = roadrunner_listener:info(?MODULE),
    ok.

kill_children(_Pool, 0) ->
    ok;
kill_children(Pool, N) ->
    try roadrunner_quic_listener_sup:get_listeners(Pool) of
        [Child | _] ->
            Ref = monitor(process, Child),
            true = exit(Child, kill),
            receive
                {'DOWN', Ref, process, Child, _} -> kill_children(Pool, N - 1)
            end;
        [] ->
            kill_children(Pool, N)
    catch
        exit:_ -> ok
    end.

until(Holds) ->
    case Holds() of
        true ->
            ok;
        false ->
            receive
            after 20 -> until(Holds)
            end
    end.

%% Asks again and again, and gives back each answer.
ask(Port) ->
    receive
        stop -> []
    after 0 ->
        case
            ssl:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {verify, verify_none}], 500)
        of
            {ok, Sock} ->
                _ = ssl:send(Sock, ~"GET / HTTP/1.1\r\nhost: x\r\n\r\n"),
                Answer = ssl:recv(Sock, 0, 500),
                _ = ssl:close(Sock),
                case Answer of
                    {ok, Data} -> [Data | ask(Port)];
                    {error, _} -> ask(Port)
                end;
            {error, _} ->
                ask(Port)
        end
    end.
