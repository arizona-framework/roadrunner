-module(roadrunner_spare_processes_SUITE).
-moduledoc """
A listener on a node that has no process to spare for a new connection: it stays,
serves the connections it has, and takes new ones again once there is room, on
every acceptor. Also what replaces an acceptor that ends. Over plain TCP, TLS and
HTTP/3, on a node of its own with room for 1,024 processes.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    listener_stays_and_serves_again/1,
    full_listener_refuses_and_stays/1,
    acceptor_is_replaced/1,
    acceptors_that_keep_ending_stop_the_listener/1,
    drain_ends_without_acceptors/1,
    request_that_needs_a_process_is_turned_away/1
]).
%% On the node under test.
-export([start_control/2, control/2]).

-define(ACCEPTORS, 3).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [{group, plain}, {group, tls}, {group, h3}].

groups() ->
    Tcp = [
        listener_stays_and_serves_again,
        full_listener_refuses_and_stays,
        acceptor_is_replaced,
        acceptors_that_keep_ending_stop_the_listener,
        drain_ends_without_acceptors,
        request_that_needs_a_process_is_turned_away
    ],
    [{plain, Tcp}, {tls, Tcp}, {h3, [listener_stays_and_serves_again]}].

init_per_group(Transport, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    [{transport, Transport} | Config].

end_per_group(_Transport, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io,
        args => ["+P", "1024" | lists:append([["-pa", Dir] || Dir <- code:get_path()])]
    }),
    %% A connection back to this test, so the node can be asked without a process
    %% being started there for it.
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {packet, 4}, {ip, {127, 0, 0, 1}}]),
    {ok, ControlPort} = inet:port(Listen),
    Transport = ?config(transport, Config),
    ok = peer:call(Peer, ?MODULE, start_control, [ControlPort, opts(Transport, Case)]),
    {ok, Control} = gen_tcp:accept(Listen, 5000),
    ok = gen_tcp:close(Listen),
    Config1 = [{peer, Peer}, {control, Control} | Config],
    [{port, on(Config1, fun() -> roadrunner_listener:port(?MODULE) end)} | Config1].

end_per_testcase(_Case, Config) ->
    ok = gen_tcp:close(?config(control, Config)),
    peer:stop(?config(peer, Config)).

opts(Transport, Case) ->
    MaxClients =
        case Case of
            full_listener_refuses_and_stays -> 1;
            _ -> 500
        end,
    (opts(Transport))#{
        port => 0,
        routes => [
            {~"/", roadrunner_keepalive_handler},
            #{path => ~"/fresh", handler => roadrunner_keepalive_handler, fresh_process => true}
        ],
        max_clients => MaxClients
    }.

opts(plain) ->
    #{num_acceptors => ?ACCEPTORS};
opts(tls) ->
    #{num_acceptors => ?ACCEPTORS, tls => roadrunner_test_certs:server_opts()};
opts(h3) ->
    %% A client that was killed did not close its connection, which then stays for
    %% `keep_alive_timeout`.
    #{
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        keep_alive_timeout => 10000
    }.

%% --- on the node under test ---

start_control(ControlPort, Opts) ->
    logger:set_primary_config(level, none),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    _ = spawn(?MODULE, control, [ControlPort, Opts]),
    ok.

control(ControlPort, Opts) ->
    {ok, _} = roadrunner:start_listener(?MODULE, Opts),
    {ok, Control} = gen_tcp:connect(
        {127, 0, 0, 1}, ControlPort, [binary, {active, false}, {packet, 4}]
    ),
    control(Control).

control(Control) ->
    case gen_tcp:recv(Control, 0) of
        {ok, Asked} ->
            Fun = binary_to_term(Asked),
            ok = gen_tcp:send(Control, term_to_binary(Fun())),
            control(Control);
        {error, closed} ->
            ok
    end.

%% Take every process the node has left.
fill() ->
    put(fillers, fill([])),
    ok.

fill(Pids) ->
    try
        spawn(fun() ->
            receive
                stop -> ok
            end
        end)
    of
        Pid -> fill([Pid | Pids])
    catch
        error:system_limit -> Pids
    end.

%% Again what came free since.
refill() ->
    put(fillers, fill(get(fillers))),
    ok.

free() ->
    Fillers = erase(fillers),
    _ = [Pid ! stop || Pid <- Fillers],
    ok.

acceptors() ->
    lists:sort([
        Pid
     || Pid <- processes(), {roadrunner_acceptor, _, _} <- [proc_lib:get_label(Pid)]
    ]).

%% The TCP sockets the node has open, the listen sockets and the control one among
%% them.
sockets() ->
    length([Port || Port <- erlang:ports(), {name, "tcp_inet"} =:= erlang:port_info(Port, name)]).

active() ->
    maps:get(active_clients, roadrunner_listener:info(?MODULE)).

%% --- cases ---

listener_stays_and_serves_again(Config) ->
    Before = on(Config, fun() -> {whereis(?MODULE), sockets()} end),
    Open = open(Config),
    ok = ask(Open),
    ok = on(Config, fun fill/0),
    %% More than there are acceptors, several times: each time what an ended one left
    %% free is taken away again.
    [
        begin
            attempts(Config, 5),
            ok = on(Config, fun refill/0)
        end
     || _ <- lists:seq(1, 4)
    ],
    {Listener, Sockets} = Before,
    ?assertEqual(Listener, on(Config, fun() -> whereis(?MODULE) end)),
    %% A connection from before needs no new process on HTTP/1.1.
    ok = still_served(Config, Open),
    ok = on(Config, fun free/0),
    ok = served_by_all(Config),
    ok = ask(Open),
    ok = close(Open),
    ok = until(fun() -> on(Config, fun active/0) =:= 0 end),
    ok = until(fun() -> on(Config, fun sockets/0) =:= Sockets end),
    ?assertEqual(Listener, on(Config, fun() -> whereis(?MODULE) end)).

%% At `max_clients` a TLS connection is refused, which takes a process too.
full_listener_refuses_and_stays(Config) ->
    {Listener, Sockets} = on(Config, fun() -> {whereis(?MODULE), sockets()} end),
    Open = open(Config),
    ok = ask(Open),
    ok = on(Config, fun fill/0),
    attempts(Config, 10),
    ok = ask(Open),
    ok = on(Config, fun free/0),
    ok = close(Open),
    ok = until(fun() -> on(Config, fun active/0) =:= 0 end),
    ok = served_by_all(Config),
    ok = until(fun() -> on(Config, fun active/0) =:= 0 end),
    ok = until(fun() -> on(Config, fun sockets/0) =:= Sockets end),
    ?assertEqual(Listener, on(Config, fun() -> whereis(?MODULE) end)).

acceptor_is_replaced(Config) ->
    Listener = on(Config, fun() -> whereis(?MODULE) end),
    Open = open(Config),
    %% Answered, so no acceptor still has it in hand.
    ok = ask(Open),
    [Killed | Others] = on(Config, fun acceptors/0),
    true = on(Config, fun() -> exit(hd(acceptors()), kill) end),
    ok = until(fun() ->
        Now = on(Config, fun acceptors/0),
        length(Now) =:= ?ACCEPTORS andalso Now -- Others =/= [] andalso
            not lists:member(Killed, Now)
    end),
    ok = ask(Open),
    ok = close(Open),
    ok = served_by_all(Config),
    ?assertEqual(Listener, on(Config, fun() -> whereis(?MODULE) end)).

%% Something is wrong then that a new one does not mend: the listener ends, and its
%% supervisor starts it afresh.
acceptors_that_keep_ending_stop_the_listener(Config) ->
    Listener = on(Config, fun() -> whereis(?MODULE) end),
    ok = until(fun() ->
        on(Config, fun() ->
            _ = [exit(Pid, kill) || Pid <- acceptors()],
            Now = whereis(?MODULE),
            Now =/= Listener andalso Now =/= undefined
        end)
    end),
    %% On another port, as it asks for any.
    Port = on(Config, fun() -> roadrunner_listener:port(?MODULE) end),
    ok = served_by_all(lists:keystore(port, 1, Config, {port, Port})).

%% The listener waits for no acceptor that is still to be replaced.
drain_ends_without_acceptors(Config) ->
    ok = on(Config, fun() ->
        _ = [exit(Pid, kill) || Pid <- acceptors()],
        {ok, drained} = roadrunner_listener:drain(?MODULE, 5000),
        ok
    end),
    ok = until(fun() -> on(Config, fun() -> whereis(?MODULE) =:= undefined end) end),
    %% The time of a replacement: none came.
    timer:sleep(300),
    ?assertEqual([], on(Config, fun acceptors/0)).

%% Its connection would go on in a new process (`roadrunner_fresh_process`). It stays, and
%% serves what needs none.
request_that_needs_a_process_is_turned_away(Config) ->
    {Module, Sock} = Open = open(Config),
    Fresh = fun(More) ->
        ok = Module:send(Sock, [~"POST /fresh HTTP/1.1\r\nHost: x\r\n", More]),
        {ok, Answer} = Module:recv(Sock, 0, 5000),
        Answer
    end,
    %% A process of the node can end at any time, and leaves room for one more.
    Refused = fun(More, Answered) ->
        until(fun() ->
            ok = on(Config, fun refill/0),
            case Fresh(More) of
                <<"HTTP/1.1 503 ", _/binary>> = Answer -> Answered(Answer);
                <<"HTTP/1.1 200 ", _/binary>> -> false
            end
        end)
    end,
    ok = ask(Open),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Fresh(~"\r\n")),
    ok = on(Config, fun fill/0),
    [
        begin
            ok = Refused(~"\r\n", fun(Answer) ->
                nomatch =/= re:run(Answer, ~"\r\nretry-after: 1\r\n", [caseless])
            end),
            ok = ask(Open)
        end
     || _ <- lists:seq(1, 3)
    ],
    ok = on(Config, fun free/0),
    ok = until(fun() -> on(Config, fun() -> is_pid(spawn(fun() -> ok end)) end) end),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Fresh(~"\r\n")),
    ok = on(Config, fun fill/0),
    %% With a body to come it closes, as whenever a request is refused ahead of its body.
    ok = Refused(~"Content-Length: 1\r\n\r\nx", fun(_Answer) -> true end),
    ?assertEqual({error, closed}, Module:recv(Sock, 0, 5000)),
    ok = on(Config, fun free/0),
    ok = close(Open),
    ok = until(fun() -> on(Config, fun active/0) =:= 0 end).

%% --- helpers ---

on(Config, Fun) ->
    Control = ?config(control, Config),
    ok = gen_tcp:send(Control, term_to_binary(Fun)),
    {ok, Answer} = gen_tcp:recv(Control, 0, 10000),
    binary_to_term(Answer).

%% Clients that connect and send a request; what they get does not matter.
attempts(Config, N) ->
    Refs = [
        spawn_monitor(fun() ->
            _ = timer:kill_after(500),
            _ = ask(open(Config))
        end)
     || _ <- lists:seq(1, N)
    ],
    [
        receive
            {'DOWN', Ref, process, Pid, _} -> ok
        end
     || {Pid, Ref} <- Refs
    ].

%% Every acceptor is there, and many requests, each on a connection of its own, are
%% served.
served_by_all(Config) ->
    ok = until(fun() ->
        ?config(transport, Config) =:= h3 orelse
            length(on(Config, fun acceptors/0)) =:= ?ACCEPTORS
    end),
    ok = until(fun() -> served(Config) end),
    %% Clients that gave up may still be in the queue, and a listener with room for
    %% one client refuses others while it has one of those.
    Tries =
        case on(Config, fun() -> maps:get(max_clients, roadrunner_listener:info(?MODULE)) end) of
            1 -> 200;
            _ -> 0
        end,
    [ok = until(fun() -> served(Config) end, Tries) || _ <- lists:seq(1, 12)],
    ok.

served(Config) ->
    try
        Conn = open(Config),
        ok = ask(Conn),
        ok = close(Conn),
        true
    catch
        error:{badmatch, _} -> false
    end.

still_served(Config, Open) ->
    case ?config(transport, Config) of
        h3 -> ok;
        _ -> ask(Open)
    end.

open(Config) ->
    open(?config(transport, Config), ?config(port, Config)).

open(plain, Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000),
    {gen_tcp, Sock};
open(tls, Port) ->
    Opts = [binary, {active, false}, {verify, verify_none}, {log_level, none}],
    {ok, Sock} = ssl:connect({127, 0, 0, 1}, Port, Opts, 2000),
    {ssl, Sock};
open(h3, Port) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, h3),
    {h3, Conn}.

ask({h3, Conn}) ->
    {ok, 200, _, _, _} = roadrunner_bench_client:request(Conn, ~"GET", ~"/", [], ~""),
    ok;
ask({Mod, Sock}) ->
    ok = Mod:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, <<"HTTP/1.1 200 ", _/binary>>} = Mod:recv(Sock, 0, 5000),
    ok.

close({h3, Conn}) ->
    _ = roadrunner_bench_client:close(Conn),
    ok;
close({Mod, Sock}) ->
    Mod:close(Sock).

until(Holds) ->
    until(Holds, 500).

until(Holds, Tries) ->
    case Holds() of
        true ->
            ok;
        false when Tries > 0 ->
            timer:sleep(50),
            until(Holds, Tries - 1)
    end.
