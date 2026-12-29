-module(roadrunner_accept_steps_SUITE).
-moduledoc """
A `high` acceptor takes a burst of connections whose clients already sent
far more than an ordinary first request in steps. The listener counts
what the new connections' sockets hold beyond 8 KB: the acceptor checks
one socket in eight, and every socket after one that held more, and a
connection taken before its client's bytes came in counts them itself
when its first request outgrows its first read or is refused. Every 2 MB
counted, the acceptor yields at normal priority before it takes more. A
connection whose socket counted when it was taken reads what its client
sent at once, without waiting to be told the bytes are there. Ordinary
connections, and every connection a `normal` acceptor takes, are started
as before.

A burst of ordinary connections is taken in turns too: after every 128
connections a `high` acceptor looks at its queue, and yields when 64 or
more wait there, but not before it had half as long for itself as its last
turn took.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2, init_per_testcase/2, end_per_testcase/2]).
-export([turn_given/0]).
-export([
    give_turn_lets_started_processes_run/1,
    held_counts_what_the_client_sent/1,
    held_of_a_closed_socket_is_zero/1,
    full_connections_are_taken_in_steps/1,
    ordinary_connections_are_checked_one_in_eight/1,
    late_bytes_count_toward_turns/1,
    refused_bytes_count_toward_turns/1,
    a_backlog_past_16_bits_keeps_a_queue/1,
    queued_counts_the_waiting_connections/1,
    info_tells_how_many_clients_wait/1,
    info_tells_it_on_tls_too/1,
    info_adds_up_all_listen_sockets/1,
    info_counts_the_clients_a_full_queue_dropped/1,
    nobody_waits_once_a_drain_began/1,
    a_burst_is_taken_in_turns/1,
    a_long_turn_gives_the_acceptor_time/1,
    large_requests_put_the_look_off/1,
    a_turn_for_large_requests_counts_for_a_burst/1,
    sixty_four_waiting_make_a_burst/1,
    sixty_three_waiting_do_not/1,
    a_burst_turned_away_gets_no_turn/1,
    normal_acceptor_takes_no_turns/1,
    normal_acceptor_takes_a_burst_whole/1,
    full_head_is_read_at_once/1,
    full_head_with_a_large_idle_buffer_is_read_as_is/1,
    full_conn_behind_a_proxy_header_answers_what_it_has/1,
    full_conn_behind_a_proxy_header_counts_once/1,
    a_first_head_counts_its_socket_once/1,
    a_later_request_counts_nothing/1,
    full_head_refused_in_its_first_read/1,
    full_head_read_before_active_n/1,
    full_head_on_a_port_shared_with_http2/1,
    full_http2_preface_goes_to_http2/1,
    full_client_gone_ends_the_conn/1,
    full_client_with_nothing_there_waits/1,
    plain_shoot_waits_for_its_bytes/1
]).

%% What a full client sends: well over the 8 KB allowance, well under the
%% initial receive window, so the server's kernel takes all of it before
%% the connection is accepted.
-define(SENT, 40960).
%% Clients queued at once: enough for one turn (2 MB counted) and not two.
-define(CLIENTS, 70).
%% Clients that send only once their connection was taken: their counts
%% (what their sockets still hold after a 4 KB first read) make one turn
%% and not two.
-define(LATE, 80).
-define(GET, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n").
%% How long a case holds the acceptor in its turn: half of it is far more
%% than 128 connections take.
-define(HOLD_MS, 400).
-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
%% Linux's `IPPROTO_TCP` level and its `TCP_INFO` option.
-define(IPPROTO_TCP, 6).
-define(TCP_INFO, 11).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [{group, turn}, {group, acceptor}, {group, first_read}].

groups() ->
    [
        {turn, [], [give_turn_lets_started_processes_run]},
        {acceptor, [], [
            held_counts_what_the_client_sent,
            held_of_a_closed_socket_is_zero,
            full_connections_are_taken_in_steps,
            ordinary_connections_are_checked_one_in_eight,
            late_bytes_count_toward_turns,
            refused_bytes_count_toward_turns,
            a_backlog_past_16_bits_keeps_a_queue,
            queued_counts_the_waiting_connections,
            info_tells_how_many_clients_wait,
            info_tells_it_on_tls_too,
            info_adds_up_all_listen_sockets,
            info_counts_the_clients_a_full_queue_dropped,
            nobody_waits_once_a_drain_began,
            normal_acceptor_takes_no_turns,
            {group, burst}
        ]},
        {burst, [], [
            a_burst_is_taken_in_turns,
            a_long_turn_gives_the_acceptor_time,
            large_requests_put_the_look_off,
            a_turn_for_large_requests_counts_for_a_burst,
            sixty_four_waiting_make_a_burst,
            sixty_three_waiting_do_not,
            a_burst_turned_away_gets_no_turn,
            normal_acceptor_takes_a_burst_whole
        ]},
        {first_read, [], [
            full_head_is_read_at_once,
            full_head_with_a_large_idle_buffer_is_read_as_is,
            full_conn_behind_a_proxy_header_answers_what_it_has,
            full_conn_behind_a_proxy_header_counts_once,
            a_first_head_counts_its_socket_once,
            a_later_request_counts_nothing,
            full_head_refused_in_its_first_read,
            full_head_read_before_active_n,
            full_head_on_a_port_shared_with_http2,
            full_http2_preface_goes_to_http2,
            full_client_gone_ends_the_conn,
            full_client_with_nothing_there_waits,
            plain_shoot_waits_for_its_bytes
        ]}
    ].

init_per_suite(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

%% Only Linux tells how much a socket holds (`SO_MEMINFO`), and the clients
%% here wait on Linux's `TCP_INFO` for the server to have their bytes.
init_per_group(acceptor, Config) ->
    case os:type() of
        {unix, linux} -> Config;
        _ -> {skip, linux_only}
    end;
%% These queue up to 330 clients in one listen socket. Linux before 5.4 lets
%% it hold 128.
init_per_group(burst, Config) ->
    case somaxconn() of
        Most when Most >= 330 -> Config;
        Most -> {skip, {somaxconn, Most}}
    end;
init_per_group(_Group, Config) ->
    Config.

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config0) ->
    %% One case takes schedulers offline. They are put back after every case,
    %% so also when that one is killed.
    Config = [{schedulers_online, erlang:system_info(schedulers_online)} | Config0],
    case listener_opts(Case) of
        none ->
            Config;
        Opts ->
            {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{
                port => 0, num_acceptors => 1, routes => roadrunner_keepalive_handler
            }),
            [{port, roadrunner_listener:port(?MODULE)} | Config]
    end.

end_per_testcase(Case, Config) ->
    _ = erlang:system_flag(schedulers_online, ?config(schedulers_online, Config)),
    case listener_opts(Case) of
        none -> ok;
        _ -> ok = roadrunner_listener:stop(?MODULE)
    end.

listener_opts(full_connections_are_taken_in_steps) -> #{};
listener_opts(ordinary_connections_are_checked_one_in_eight) -> #{};
listener_opts(late_bytes_count_toward_turns) -> #{};
listener_opts(refused_bytes_count_toward_turns) -> #{};
listener_opts(a_backlog_past_16_bits_keeps_a_queue) -> #{socket_backlog => 65536};
listener_opts(info_tells_how_many_clients_wait) -> #{};
listener_opts(a_burst_is_taken_in_turns) -> #{};
listener_opts(a_long_turn_gives_the_acceptor_time) -> #{};
listener_opts(large_requests_put_the_look_off) -> #{};
listener_opts(a_turn_for_large_requests_counts_for_a_burst) -> #{};
listener_opts(sixty_four_waiting_make_a_burst) -> #{};
listener_opts(sixty_three_waiting_do_not) -> #{};
listener_opts(a_burst_turned_away_gets_no_turn) -> #{max_clients => 1};
listener_opts(normal_acceptor_takes_no_turns) -> #{accept_priority => normal};
listener_opts(normal_acceptor_takes_a_burst_whole) -> #{accept_priority => normal};
listener_opts(_Case) -> none.

%% --- the turn ---

give_turn_lets_started_processes_run(_Config) ->
    %% On a node with one scheduler, a `high` process that made a `normal`
    %% one runnable gives the turn, and the `normal` one runs before the
    %% turn is over. With several schedulers another one could run it at
    %% any time, which would prove nothing.
    PaArgs = lists:append([["-pa", Dir] || Dir <- code:get_path()]),
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io, args => ["+S", "1:1" | PaArgs]
    }),
    try
        %% Loaded first: a first call that loads a module waits on the code
        %% server, and the `normal` process could run then whatever the
        %% turn does.
        {module, roadrunner_acceptor} =
            peer:call(Peer, code, ensure_loaded, [roadrunner_acceptor]),
        {module, ?MODULE} = peer:call(Peer, code, ensure_loaded, [?MODULE]),
        ?assertEqual(
            lists:duplicate(10, true),
            [peer:call(Peer, ?MODULE, turn_given, []) || _ <- lists:seq(1, 10)]
        )
    after
        peer:stop(Peer)
    end.

%% Run on the one-scheduler peer: whether a `normal` process that a `high`
%% one made runnable ran by the time the `high` one's turn was over.
turn_given() ->
    {Pid, Ref} = spawn_monitor(fun() ->
        _ = process_flag(priority, high),
        Me = self(),
        _ = spawn(fun() -> Me ! ran end),
        ok = roadrunner_acceptor:give_turn(),
        Ran =
            receive
                ran -> true
            after 0 -> false
            end,
        exit({ran, Ran})
    end),
    receive
        {'DOWN', Ref, process, Pid, {ran, Ran}} -> Ran
    end.

%% --- acceptor ---

held_counts_what_the_client_sent(_Config) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(Listen),
    Full = sent_client(Port, full_head()),
    {ok, Taken} = gen_tcp:accept(Listen, 5000),
    ?assert(roadrunner_acceptor:held({gen_tcp, Taken}, {unix, linux}) >= ?SENT),
    Ordinary = sent_client(Port, ?GET),
    {ok, TakenOrdinary} = gen_tcp:accept(Listen, 5000),
    ?assert(roadrunner_acceptor:held({gen_tcp, TakenOrdinary}, {unix, linux}) =< 8192),
    [ok = gen_tcp:close(S) || S <- [Full, Taken, Ordinary, TakenOrdinary, Listen]],
    ok.

held_of_a_closed_socket_is_zero(_Config) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(Listen),
    Client = sent_client(Port, full_head()),
    {ok, Taken} = gen_tcp:accept(Listen, 5000),
    ok = gen_tcp:close(Taken),
    ?assertEqual(0, roadrunner_acceptor:held({gen_tcp, Taken}, {unix, linux})),
    [ok = gen_tcp:close(S) || S <- [Client, Listen]],
    ok.

full_connections_are_taken_in_steps(Config) ->
    %% Seventy clients that each sent 40 KB, queued at once. The first
    %% socket checked held more than 8 KB, so the acceptor checks each one,
    %% and each connection is told to read at once. Each counts its 40 KB
    %% less the allowance, about 32 KB: 2 MB is reached between the 57th
    %% and the 64th, whatever few bytes the kernel adds to each, and the
    %% acceptor gives its turn there, once. Each client still gets its
    %% answer, a 431 for a header line over `max_header_line`.
    {Clients, Steps} = taken_together(Config, full_head(), ?CLIENTS),
    {Before, [turn, {lasted, _, _} | After]} =
        lists:splitwith(fun(Step) -> Step =/= turn end, Steps),
    Taken = length(Before) div 2,
    ?assert(Taken >= 57 andalso Taken =< 64, Taken),
    ?assertEqual(lists:append(lists:duplicate(Taken, [check, read_now])), Before),
    ?assertEqual(lists:append(lists:duplicate(?CLIENTS - Taken, [check, read_now])), After),
    ?assertMatch(#{accept_turns := 1}, roadrunner_listener:info(?MODULE)),
    [?assertMatch({ok, <<"HTTP/1.1 431 ", _/binary>>}, gen_tcp:recv(C, 0, 5000)) || C <- Clients],
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

ordinary_connections_are_checked_one_in_eight(Config) ->
    %% Seventy ordinary requests queued at once: the acceptor checks the
    %% first socket and then one in eight, none counts, and none is read at
    %% once or makes a turn.
    {Clients, Steps} = taken_together(Config, ?GET, ?CLIENTS),
    ?assertEqual(
        lists:append([
            case I rem 8 of
                1 -> [check, shoot];
                _ -> [shoot]
            end
         || I <- lists:seq(1, ?CLIENTS)
        ]),
        Steps
    ),
    ?assertMatch(#{accept_turns := 0}, roadrunner_listener:info(?MODULE)),
    [?assertMatch({ok, <<"HTTP/1.1 200 ", _/binary>>}, gen_tcp:recv(C, 0, 5000)) || C <- Clients],
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

late_bytes_count_toward_turns(Config) ->
    %% Clients that send their 40 KB only once their connection was taken:
    %% each socket held nothing then, so each connection counts what is
    %% left after its 4 KB first read, when its head outgrows that read.
    counted_later(Config, full_head()).

refused_bytes_count_toward_turns(Config) ->
    %% The same with a head refused within its first read, past
    %% `max_header_count`: the connection counts what is left as it closes.
    counted_later(Config, refused_head()).

a_backlog_past_16_bits_keeps_a_queue(_Config) ->
    %% Asked of the kernel, which clamps it at `net.core.somaxconn`.
    [{gen_tcp, LSock}] = roadrunner_secret:reveal(element(2, sys:get_state(?MODULE))),
    {ok, [{raw, ?IPPROTO_TCP, ?TCP_INFO, <<_:28/binary, Most:32/native>>}]} =
        inet:getopts(LSock, [{raw, ?IPPROTO_TCP, ?TCP_INFO, 32}]),
    {ok, Clamp} = file:read_file("/proc/sys/net/core/somaxconn"),
    ?assert(Most >= min(65535, binary_to_integer(string:trim(Clamp)))).

queued_counts_the_waiting_connections(_Config) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {backlog, 100}]),
    {ok, Port} = inet:port(Listen),
    Queued = fun() -> roadrunner_acceptor:queued({gen_tcp, Listen}, {unix, linux}) end,
    ?assertEqual(0, Queued()),
    Clients = [sent_client(Port, ?GET) || _ <- lists:seq(1, 3)],
    ?assertEqual(3, Queued()),
    {ok, Taken} = gen_tcp:accept(Listen, 5000),
    ?assertEqual(2, Queued()),
    ok = gen_tcp:close(Listen),
    ?assertEqual(0, Queued()),
    [ok = gen_tcp:close(S) || S <- [Taken | Clients]],
    ok.

info_tells_how_many_clients_wait(Config) ->
    ?assertMatch(#{waiting_clients := 0}, roadrunner_listener:info(?MODULE)),
    [Acceptor] = acceptor_pids(?MODULE),
    true = erlang:suspend_process(Acceptor),
    Clients = [sent_client(?config(port, Config), ?GET) || _ <- lists:seq(1, 5)],
    #{waiting_clients := Waiting, max_waiting_clients := Most} = roadrunner_listener:info(?MODULE),
    %% One of the five can be out of the queue: the accept call the acceptor
    %% was suspended in takes it on the default backend.
    ?assert(lists:member(Waiting, [4, 5])),
    ?assertEqual(min(1024, somaxconn()), Most),
    true = erlang:resume_process(Acceptor),
    answered_and_closed(Clients),
    ?assertMatch(#{waiting_clients := 0}, roadrunner_listener:info(?MODULE)).

info_tells_it_on_tls_too(_Config) ->
    {ok, _} = roadrunner_listener:start_link(accept_steps_tls, #{
        port => 0, tls => roadrunner_test_certs:server_opts(), routes => roadrunner_hello_handler
    }),
    Most = min(1024, somaxconn()),
    ?assertMatch(
        #{waiting_clients := 0, max_waiting_clients := Most, dropped_clients := 0},
        roadrunner_listener:info(accept_steps_tls)
    ),
    ok = roadrunner_listener:stop(accept_steps_tls).

info_adds_up_all_listen_sockets(_Config) ->
    %% Three sockets share the port, and each client waits in the queue of one
    %% of them.
    Name = accept_steps_three,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        num_acceptors => 3,
        num_listen_sockets => 3,
        routes => roadrunner_keepalive_handler
    }),
    Acceptors = acceptor_pids(Name),
    ?assertEqual(3, length(Acceptors)),
    [true = erlang:suspend_process(Pid) || Pid <- Acceptors],
    Port = roadrunner_listener:port(Name),
    Clients = [sent_client(Port, ?GET) || _ <- lists:seq(1, 30)],
    #{waiting_clients := Waiting, max_waiting_clients := Most} = roadrunner_listener:info(Name),
    %% Each acceptor's own call can have one in hand.
    ?assert(Waiting >= 27 andalso Waiting =< 30, Waiting),
    ?assertEqual(3 * min(1024, somaxconn()), Most),
    [true = erlang:resume_process(Pid) || Pid <- Acceptors],
    answered_and_closed(Clients),
    ok = roadrunner_listener:stop(Name).

info_counts_the_clients_a_full_queue_dropped(_Config) ->
    %% Two sockets with room for one client each (the kernel lets one more in),
    %% and nobody who accepts. Whoever finds both full does not get in.
    Name = accept_steps_full,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        num_acceptors => 2,
        num_listen_sockets => 2,
        socket_backlog => 1,
        routes => roadrunner_hello_handler
    }),
    ?assertMatch(#{dropped_clients := 0}, roadrunner_listener:info(Name)),
    [true = erlang:suspend_process(Pid) || Pid <- acceptor_pids(Name)],
    Port = roadrunner_listener:port(Name),
    Self = self(),
    Clients = [
        spawn_link(fun() ->
            Tried = gen_tcp:connect({127, 0, 0, 1}, Port, [], 300),
            Self ! {self(), element(1, Tried)}
        end)
     || _ <- lists:seq(1, 30)
    ],
    Results = [
        receive
            {Client, Result} -> Result
        end
     || Client <- Clients
    ],
    Refused = length([error || error <- Results]),
    #{dropped_clients := Dropped} = roadrunner_listener:info(Name),
    ?assert(Refused > 0),
    ?assert(Dropped >= Refused, {Dropped, Refused}),
    ok = roadrunner_listener:stop(Name).

nobody_waits_once_a_drain_began(_Config) ->
    %% A handler that ignores the drain holds it to its deadline. The listen
    %% sockets, and their queues with them, are gone by then.
    Name = accept_steps_drain,
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0, routes => [{~"/sleep", roadrunner_drain_ignore_handler, #{}}]
    }),
    Port = roadrunner_listener:port(Name),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET /sleep HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, _Started} = gen_tcp:recv(Sock, 0, 2000),
    {Pid, Mon} = spawn_monitor(fun() -> exit(roadrunner_listener:drain(Name, 1000)) end),
    ok = draining(Name),
    ?assertMatch(
        #{
            waiting_clients := 0,
            max_waiting_clients := 0,
            dropped_clients := 0,
            active_clients := 1
        },
        roadrunner_listener:info(Name)
    ),
    receive
        {'DOWN', Mon, process, Pid, Result} -> ?assertEqual({timeout, 1}, Result)
    end,
    ok = gen_tcp:close(Sock).

draining(Name) ->
    case roadrunner_listener:status(Name) of
        draining -> ok;
        accepting -> draining(Name)
    end.

a_burst_is_taken_in_turns(Config) ->
    %% Ordinary clients queued at once: 202 still wait after the 128th, so
    %% the acceptor gives a turn there, and 74 after the 256th, where it
    %% gives one unless the first took so long that it still has time of its
    %% own. No socket held more than the allowance, so the turns are not
    %% among `accept_turns`.
    {Clients, Steps} = taken_together(Config, ?GET, 330),
    ?assertMatch([{128, _} | _], burst_turns(Steps)),
    ?assertEqual(2, length([Now || {allowed, Now, _Next} <- Steps])),
    ?assertMatch(#{accept_turns := 0}, roadrunner_listener:info(?MODULE)),
    answered_and_closed(Clients).

a_long_turn_gives_the_acceptor_time(Config) ->
    %% The acceptor is held in the turn after the 128th connection, so that
    %% one takes long, and the next waits for half as long: a full server
    %% still takes clients in. `burst_turns/1` checks that. On one scheduler,
    %% at the priority the acceptor gives up for a turn, this process runs
    %% before the turn can end.
    _ = erlang:system_flag(schedulers_online, 1),
    normal = process_flag(priority, high),
    {Clients, Steps} = taken_together_with(Config, lists:duplicate(330, ?GET), fun hold/1),
    high = process_flag(priority, normal),
    [{128, Took} | _] = burst_turns(Steps),
    ?assert(Took >= ?HOLD_MS * 1000),
    ?assertEqual(2, length([Now || {allowed, Now, _Next} <- Steps])),
    answered_and_closed(Clients).

large_requests_put_the_look_off(Config) ->
    %% Each of these counts 32 KB, so a turn for counted bytes comes before
    %% every 128th connection. It serves a burst just as well, so it starts
    %% the count to the next look over: no second turn right behind it.
    {Clients, Steps} = taken_together(Config, full_head(), 140),
    ?assertMatch([_ | _], taken_at_turns(Steps)),
    ?assertNot(lists:member(look, Steps)),
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

a_turn_for_large_requests_counts_for_a_burst(Config) ->
    %% The large requests in front bring a turn for counted bytes. It gives
    %% the acceptor time of its own as well, so the look at the ordinary
    %% clients waiting behind them goes by it: `burst_turns/1` checks that.
    Sent = lists:duplicate(66, full_head()) ++ lists:duplicate(264, ?GET),
    {Clients, Steps} = taken_together(Config, Sent),
    _ = burst_turns(Steps),
    ?assertMatch([_ | _], [Now || {allowed, Now, _Next} <- Steps]),
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

sixty_four_waiting_make_a_burst(Config) ->
    {Clients, Steps} = taken_together(Config, ?GET, 128 + 64),
    ?assertMatch([{128, _}], burst_turns(Steps)),
    answered_and_closed(Clients).

sixty_three_waiting_do_not(Config) ->
    %% Fewer are taken in a moment, so there is nothing to step back from.
    %% The look starts the count over, so the 63 bring no other.
    {Clients, Steps} = taken_together(Config, ?GET, 128 + 63),
    ?assertEqual([], burst_turns(Steps)),
    ?assertEqual([look], [Step || Step <- Steps, Step =:= look]),
    answered_and_closed(Clients).

a_burst_turned_away_gets_no_turn(Config) ->
    %% At `max_clients` the acceptor turns clients away at `normal`. A turn
    %% would leave it at `high`, ahead of the connections being served.
    Port = ?config(port, Config),
    Served = sent_client(Port, ?GET),
    ?assertMatch({ok, <<"HTTP/1.1 200 ", _/binary>>}, gen_tcp:recv(Served, 0, 5000)),
    [Acceptor] = acceptor_pids(?MODULE),
    true = erlang:suspend_process(Acceptor),
    Refused = [sent_client(Port, ?GET) || _ <- lists:seq(1, 330)],
    true = erlang:resume_process(Acceptor),
    [?assertMatch({error, _}, gen_tcp:recv(C, 0, 5000)) || C <- Refused],
    ?assertEqual({priority, normal}, process_info(Acceptor, priority)),
    [ok = gen_tcp:close(C) || C <- [Served | Refused]],
    ok.

%% A guard, not a regression test: code without the steps passes it too.
%% It pins that a `normal` acceptor checks no socket and gives no turn.
normal_acceptor_takes_no_turns(Config) ->
    {Clients, Steps} = taken_together(Config, full_head(), ?CLIENTS),
    ?assertEqual(lists:duplicate(?CLIENTS, shoot), Steps),
    ?assertMatch(#{accept_turns := 0}, roadrunner_listener:info(?MODULE)),
    [?assertMatch({ok, <<"HTTP/1.1 431 ", _/binary>>}, gen_tcp:recv(C, 0, 5000)) || C <- Clients],
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

%% A guard too: a `normal` acceptor takes turns with the connections
%% anyway, so it does not look at its queue.
normal_acceptor_takes_a_burst_whole(Config) ->
    {Clients, Steps} = taken_together(Config, ?GET, 330),
    ?assertEqual(lists:duplicate(330, shoot), Steps),
    answered_and_closed(Clients).

%% --- the connection's first read, over the test transport ---

full_head_is_read_at_once(_Config) ->
    %% Told to read at once, the connection grows its buffer to the size
    %% heads are read with, takes what is there in one read without arming
    %% the socket, and answers.
    Conn = start({shoot, read_now}, [{ok, ?GET}], #{grow_recv_buffer => {4096, 65536}}),
    ?assertEqual({setopts, [{buffer, 16384}]}, next_op()),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_head_with_a_large_idle_buffer_is_read_as_is(_Config) ->
    %% A socket that starts with a buffer larger than heads are read with
    %% keeps it: the read comes with no setopts before it.
    Conn = start({shoot, read_now}, [{ok, ?GET}], #{grow_recv_buffer => {32768, 65536}}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_conn_behind_a_proxy_header_answers_what_it_has(_Config) ->
    %% Bytes that came in behind a PROXY header are parsed first: a whole
    %% request whose client then closed its side gets its answer, where a
    %% read at once would find only the close (queued here as the answer
    %% to a passive read) and end the connection first.
    Conn = start(
        {shoot, read_now},
        [{data, <<"PROXY TCP4 10.0.0.1 10.0.0.2 1234 80\r\n", ?GET/binary>>}, {error, closed}],
        #{proxy_protocol => true}
    ),
    ?assertEqual({setopts, [{active, once}]}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_conn_behind_a_proxy_header_counts_once(_Config) ->
    %% Its acceptor counted this connection (`read_now`): with bytes in hand
    %% behind a PROXY header it reads nothing at once, but its buffer grows
    %% all the same, so the head that outgrows the idle buffer does not
    %% count its socket a second time.
    Head = large_head(),
    <<Start:5000/binary, Rest/binary>> = Head,
    Conn = start_counting(
        {shoot, read_now},
        [{data, <<"PROXY TCP4 10.0.0.1 10.0.0.2 1234 80\r\n", Start/binary>>}],
        #{proxy_protocol => true, grow_recv_buffer => {4096, 65536}, http1_active => 4}
    ),
    ?assertEqual({setopts, [{active, once}]}, next_op()),
    ?assertEqual({setopts, [{buffer, 16384}]}, next_op()),
    ?assertEqual({setopts, [{active, 4}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, Rest},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, next_sent()),
    ok = exited(Conn),
    ?assertEqual(0, counts_of(Conn)).

a_first_head_counts_its_socket_once(_Config) ->
    %% A first head that takes three reads counts its socket once: when it
    %% outgrows the idle buffer, not again when it outgrows the 16 KB the
    %% buffer grew to.
    <<First:5000/binary, Second:13000/binary, Rest/binary>> = large_head(),
    Conn = start_counting(shoot, [], #{grow_recv_buffer => {4096, 65536}, http1_active => 4}),
    ?assertEqual({setopts, [{active, 4}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, First},
    ?assertEqual({setopts, [{buffer, 16384}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, Second},
    Conn ! {roadrunner_fake_data, fake, Rest},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, next_sent()),
    ok = exited(Conn),
    ?assertEqual(1, counts_of(Conn)).

a_later_request_counts_nothing(_Config) ->
    %% The same large head on the second request of a kept-alive connection
    %% grows the buffer and counts nothing: only a connection's first
    %% request counts.
    <<First:5000/binary, Rest/binary>> = large_head(),
    Conn = start_counting(shoot, [], #{
        grow_recv_buffer => {4096, 65536},
        http1_active => 4,
        dispatch =>
            {handler, roadrunner_keepalive_handler, fun roadrunner_keepalive_handler:handle/1,
                undefined}
    }),
    ?assertEqual({setopts, [{active, 4}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, ?GET},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, next_sent()),
    Conn ! {roadrunner_fake_data, fake, First},
    ?assertEqual({setopts, [{buffer, 16384}]}, next_setopts()),
    Conn ! {roadrunner_fake_data, fake, Rest},
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, next_sent()),
    ok = stopped(Conn),
    ?assertEqual(0, counts_of(Conn)).

full_head_refused_in_its_first_read(_Config) ->
    %% A head over `max_header_count` is refused from that one read.
    Conn = start({shoot, read_now}, [{ok, many_headers(150)}], #{http1_linger_timeout => 0}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 431 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_head_read_before_active_n(_Config) ->
    %% With `{active, N}`, the one passive read comes before the socket is
    %% armed.
    Conn = start({shoot, read_now}, [{ok, ?GET}], #{http1_active => 4}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertEqual({setopts, [{active, 4}]}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_head_on_a_port_shared_with_http2(_Config) ->
    %% On a port shared with HTTP/2, the bytes read at once tell the
    %% protocol: an HTTP/1.1 request is answered from them.
    Conn = start({shoot, read_now}, [{ok, ?GET}], #{protocols => [http1, http2]}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

full_http2_preface_goes_to_http2(_Config) ->
    %% A prior-knowledge HTTP/2 preface read at once goes to the HTTP/2
    %% loop, which answers it with its SETTINGS.
    Conn = start({shoot, read_now}, [{ok, ?PREFACE}], #{protocols => [http1, http2]}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertMatch(<<_:24, 4, _/binary>>, next_sent()),
    ok = stopped(Conn).

full_client_gone_ends_the_conn(_Config) ->
    %% A client already gone ends the connection at that read, as a read
    %% that waited would: no answer, no arm, and `listener_conn_close`
    %% names the reason.
    [
        gone(Answer, Reason)
     || {Answer, Reason} <- [
            {{error, closed}, peer_closed},
            {{error, econnreset}, {transport, econnreset}}
        ]
    ],
    ok.

full_client_with_nothing_there_waits(_Config) ->
    %% Nothing there after all: the connection arms the socket and waits,
    %% as any other does.
    Conn = start({shoot, read_now}, [{error, timeout}], #{}),
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertEqual({setopts, [{active, once}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, ?GET},
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

%% A guard, not a regression test: code without the steps passes it too.
plain_shoot_waits_for_its_bytes(_Config) ->
    Conn = start(shoot, [], #{grow_recv_buffer => {4096, 65536}}),
    ?assertEqual({setopts, [{active, once}]}, next_op()),
    Conn ! {roadrunner_fake_data, fake, ?GET},
    ?assertMatch({sent, <<"HTTP/1.1 200 ", _/binary>>}, next_op()),
    ok = exited(Conn).

%% --- helpers ---

%% A request head whose one header line runs far past `max_header_line`.
full_head() ->
    [~"GET / HTTP/1.1\r\nHost: x\r\nX-Big: ", binary:copy(~"a", ?SENT)].

%% A valid request head of about 18 KB in 1 KB header lines: past the 4 KB
%% idle buffer and the 16 KB heads grow to, within `max_header_block` as
%% `start_counting/3` raises it.
large_head() ->
    iolist_to_binary([
        ~"GET / HTTP/1.1\r\nHost: x\r\n",
        [
            [~"X-Pad-", integer_to_binary(I), ~": ", binary:copy(~"a", 1000), ~"\r\n"]
         || I <- lists:seq(1, 18)
        ],
        ~"\r\n"
    ]).

%% 40 KB that start with a head past `max_header_count`, refused within the
%% first 4 KB read.
refused_head() ->
    Head = many_headers(150),
    [Head, binary:copy(~"a", ?SENT - byte_size(Head))].

many_headers(N) ->
    iolist_to_binary([
        ~"GET / HTTP/1.1\r\nHost: x\r\n",
        [[~"X-", integer_to_binary(I), ~": a\r\n"] || I <- lists:seq(1, N)],
        ~"\r\n"
    ]).

%% Connect a client and send `Data`, then wait until the server's kernel
%% has acknowledged all of it: the bytes are then queued on the server
%% side, whether or not anything took the connection yet.
sent_client(Port, Data) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, Data),
    ok = acked(Sock, iolist_size(Data), erlang:monotonic_time(millisecond) + 5000),
    Sock.

acked(Sock, Size, Deadline) ->
    {ok, [{raw, ?IPPROTO_TCP, ?TCP_INFO, <<_:120/binary, Acked:64/native, _/binary>>}]} =
        inet:getopts(Sock, [{raw, ?IPPROTO_TCP, ?TCP_INFO, 136}]),
    case Acked >= Size of
        true ->
            ok;
        false ->
            erlang:monotonic_time(millisecond) < Deadline orelse ct:fail(never_acked),
            erlang:yield(),
            acked(Sock, Size, Deadline)
    end.

%% The most waiting connections the kernel lets a listen socket hold.
somaxconn() ->
    {ok, Most} = file:read_file("/proc/sys/net/core/somaxconn"),
    binary_to_integer(string:trim(Most)).

%% Queue a client for each of `Sent`, what it sends, while the listener's one
%% acceptor is suspended, then let it take them all at once, and return the
%% clients with what the acceptor did, in order: each socket it checked
%% (`check`), the `shoot` it sent each connection (`shoot` or `read_now`),
%% each look at its queue (`look`), each time it asked whether a turn for a
%% burst is allowed (`{allowed, Now, Next}`), each turn it gave (`turn`) and
%% when one for a burst began and ended (`{lasted, Start, End}`).
taken_together(Config, Sent) when is_list(Sent) ->
    taken_together_with(Config, Sent, fun(_Acceptor) -> ok end).

taken_together(Config, Data, N) ->
    taken_together(Config, lists:duplicate(N, Data)).

%% The same, with `InTurn` called at each turn the acceptor gives.
taken_together_with(Config, Sent, InTurn) ->
    [Acceptor] = acceptor_pids(?MODULE),
    true = erlang:suspend_process(Acceptor),
    Clients = [sent_client(?config(port, Config), Data) || Data <- Sent],
    N = length(Sent),
    Patterns = [
        {roadrunner_acceptor, give_turn, 0},
        {roadrunner_acceptor, held, 2},
        {roadrunner_acceptor, queued, 2},
        {roadrunner_acceptor, turn_allowed, 2},
        {roadrunner_acceptor, next_turn, 2}
    ],
    [1 = erlang:trace_pattern(MFA, true, [local]) || MFA <- Patterns],
    1 = erlang:trace(Acceptor, true, [call, send]),
    true = erlang:resume_process(Acceptor),
    Steps = steps(Acceptor, N, InTurn),
    1 = erlang:trace(Acceptor, false, [call, send]),
    [_ = erlang:trace_pattern(MFA, false, [local]) || MFA <- Patterns],
    %% Nothing more came after the last connection's `shoot`.
    ok = delivered(Acceptor),
    {Clients, Steps ++ steps(Acceptor, 0, InTurn)}.

%% The turns given for a burst: how many connections the acceptor had taken
%% at each, and how many microseconds it lasted. A look at a burst brings a
%% turn if the acceptor has no time of its own left, half of what the last
%% turn took, one for counted bytes among them, and none if it has: anything
%% else has no clause here. The times are the acceptor's own, so this holds
%% on any machine.
burst_turns(Steps) ->
    burst_turns(Steps, 0, none).

burst_turns([{allowed, Now, Next}, turn, {lasted, Start, End} | Steps], Taken, Last) when
    Now >= Next, Start >= Now, (Last =:= none orelse Last =:= Next)
->
    [{Taken, End - Start} | burst_turns(Steps, Taken, End + (End - Start) div 2)];
burst_turns([{allowed, Now, Next}], _Taken, Next) when Now < Next ->
    [];
burst_turns([{allowed, Now, Next}, Step | Steps], Taken, Next) when Now < Next, Step =/= turn ->
    burst_turns([Step | Steps], Taken, Next);
burst_turns([turn, {lasted, Start, End} | Steps], Taken, _Last) ->
    burst_turns(Steps, Taken, End + (End - Start) div 2);
burst_turns([Shoot | Steps], Taken, Last) when Shoot =:= shoot; Shoot =:= read_now ->
    burst_turns(Steps, Taken + 1, Last);
burst_turns([Step | Steps], Taken, Last) when Step =:= check; Step =:= look ->
    burst_turns(Steps, Taken, Last);
burst_turns([], _Taken, _Last) ->
    [].

%% Hold the acceptor in the turn it just began.
hold(Acceptor) ->
    true = erlang:suspend_process(Acceptor),
    receive
    after ?HOLD_MS -> ok
    end,
    true = erlang:resume_process(Acceptor),
    ok.

%% How many connections the acceptor had taken at each turn it gave.
taken_at_turns(Steps) ->
    taken_at_turns(Steps, 0).

taken_at_turns([turn | Steps], Taken) -> [Taken | taken_at_turns(Steps, Taken)];
taken_at_turns([shoot | Steps], Taken) -> taken_at_turns(Steps, Taken + 1);
taken_at_turns([_Other | Steps], Taken) -> taken_at_turns(Steps, Taken);
taken_at_turns([], _Taken) -> [].

answered_and_closed(Clients) ->
    [?assertMatch({ok, <<"HTTP/1.1 200 ", _/binary>>}, gen_tcp:recv(C, 0, 5000)) || C <- Clients],
    [ok = gen_tcp:close(C) || C <- Clients],
    ok.

%% The acceptor's steps until it has sent `N` more `shoot`s; with `N` 0,
%% those already delivered.
steps(Acceptor, N, InTurn) ->
    receive
        {trace, Acceptor, send, shoot, _Conn} ->
            [shoot | steps(Acceptor, N - 1, InTurn)];
        {trace, Acceptor, send, {shoot, read_now}, _Conn} ->
            [read_now | steps(Acceptor, N - 1, InTurn)];
        {trace, Acceptor, call, {roadrunner_acceptor, give_turn, []}} ->
            ok = InTurn(Acceptor),
            [turn | steps(Acceptor, N, InTurn)];
        {trace, Acceptor, call, {roadrunner_acceptor, held, [_Socket, _OsType]}} ->
            [check | steps(Acceptor, N, InTurn)];
        {trace, Acceptor, call, {roadrunner_acceptor, queued, [_LSocket, _OsType]}} ->
            [look | steps(Acceptor, N, InTurn)];
        {trace, Acceptor, call, {roadrunner_acceptor, turn_allowed, [Now, Next]}} ->
            [{allowed, Now, Next} | steps(Acceptor, N, InTurn)];
        {trace, Acceptor, call, {roadrunner_acceptor, next_turn, [Start, End]}} ->
            [{lasted, Start, End} | steps(Acceptor, N, InTurn)];
        {trace, Acceptor, send, _Other, _To} ->
            steps(Acceptor, N, InTurn)
    after timeout(N) ->
        []
    end.

delivered(Pid) ->
    Ref = erlang:trace_delivered(Pid),
    receive
        {trace_delivered, Pid, Ref} -> ok
    end.

%% `?LATE` clients, each taken before it sends `Data`: the acceptor's
%% `shoot` to its connection is traced before the client sends. Every
%% connection counts once, then one more client is taken, by which time a
%% turn is due: the listener reports one turn, given at that accept or
%% at an earlier one once enough had counted.
counted_later(Config, Data) ->
    [Acceptor] = acceptor_pids(?MODULE),
    Port = ?config(port, Config),
    Count = {roadrunner_acceptor, count_held, 2},
    Turn = {roadrunner_acceptor, give_turn, 0},
    1 = erlang:trace_pattern(Count, [{'_', [], [{return_trace}]}], [local]),
    1 = erlang:trace_pattern(Turn, true, [local]),
    1 = erlang:trace(Acceptor, true, [call, send, set_on_spawn]),
    Clients = [taken_then_sent(Acceptor, Port, Data) || _ <- lists:seq(1, ?LATE)],
    ok = counts(?LATE),
    Last = taken_then_sent(Acceptor, Port, ?GET),
    1 = erlang:trace(Acceptor, false, [call, send, set_on_spawn]),
    ok = delivered(Acceptor),
    _ = erlang:trace_pattern(Count, false, [local]),
    _ = erlang:trace_pattern(Turn, false, [local]),
    ?assertMatch(#{accept_turns := 1}, roadrunner_listener:info(?MODULE)),
    [?assertMatch({ok, <<"HTTP/1.1 431 ", _/binary>>}, gen_tcp:recv(C, 0, 5000)) || C <- Clients],
    ?assertMatch({ok, <<"HTTP/1.1 200 ", _/binary>>}, gen_tcp:recv(Last, 0, 5000)),
    [ok = gen_tcp:close(C) || C <- [Last | Clients]],
    ok.

%% Connect a client, wait until the acceptor started its connection, then
%% send `Data`.
taken_then_sent(Acceptor, Port, Data) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = shot(Acceptor),
    ok = gen_tcp:send(Sock, Data),
    Sock.

shot(Acceptor) ->
    receive
        {trace, Acceptor, send, shoot, _Conn} -> ok;
        {trace, Acceptor, send, {shoot, read_now}, _Conn} -> ct:fail(counted_at_accept)
    after 5000 -> ct:fail(not_taken)
    end.

%% `N` connections finished counting what their sockets held.
counts(0) ->
    ok;
counts(N) ->
    receive
        {trace, _Conn, return_from, {roadrunner_acceptor, count_held, 2}, ok} -> counts(N - 1)
    after 5000 -> ct:fail({counts_missing, N})
    end.

timeout(0) -> 0;
timeout(_N) -> 10000.

%% The acceptors are the listener's links labelled `roadrunner_acceptor`.
acceptor_pids(Name) ->
    {links, Links} = process_info(whereis(Name), links),
    [
        P
     || P <- Links,
        is_pid(P),
        L <- [proc_lib:get_label(P)],
        is_tuple(L),
        element(1, L) =:= roadrunner_acceptor
    ].

%% Start a connection on the test transport, its `shoot` and what its
%% socket brings queued while it is suspended, so it finds them all as it
%% starts: `{data, Bytes}` for an armed read, anything else as the answer
%% to a passive one. Its socket calls come back as `next_op/0`.
start(Shoot, Answers, Fields) ->
    Self = self(),
    Sink = spawn_link(fun() -> sink(Self) end),
    {ok, Conn} = roadrunner_conn_loop:start({fake, Sink}, proto_opts(Fields)),
    _ = monitor(process, Conn),
    true = erlang:suspend_process(Conn),
    Conn ! Shoot,
    [Conn ! socket_message(Answer) || Answer <- Answers],
    true = erlang:resume_process(Conn),
    Conn.

socket_message({data, Bytes}) -> {roadrunner_fake_data, fake, Bytes};
socket_message(Answer) -> {roadrunner_fake_recv_reply, Answer}.

%% `start/3` with the connection's calls to
%% `roadrunner_acceptor:count_held/2` traced from before it runs
%% (`counts_of/1`), and a `max_header_block` that lets `large_head/0` in.
start_counting(Shoot, Answers, Fields) ->
    Count = {roadrunner_acceptor, count_held, 2},
    1 = erlang:trace_pattern(Count, true, [local]),
    Self = self(),
    Sink = spawn_link(fun() -> sink(Self) end),
    {ok, Conn} = roadrunner_conn_loop:start(
        {fake, Sink}, proto_opts(maps:merge(#{http1_max_header_block => 65536}, Fields))
    ),
    _ = monitor(process, Conn),
    true = erlang:suspend_process(Conn),
    1 = erlang:trace(Conn, true, [call]),
    Conn ! Shoot,
    [Conn ! socket_message(Answer) || Answer <- Answers],
    true = erlang:resume_process(Conn),
    Conn.

%% How many times `Conn` counted what its socket held, once every trace
%% message it made has arrived.
counts_of(Conn) ->
    ok = delivered(Conn),
    _ = erlang:trace_pattern({roadrunner_acceptor, count_held, 2}, false, [local]),
    count_calls(Conn).

count_calls(Conn) ->
    receive
        {trace, Conn, call, {roadrunner_acceptor, count_held, [_Socket, _ProtoOpts]}} ->
            1 + count_calls(Conn)
    after 0 -> 0
    end.

next_setopts() ->
    case next_op() of
        {setopts, [{buffer, _}]} = Op -> Op;
        _Other -> next_setopts()
    end.

%% The far end of the test transport: every read, arm, send, shutdown and
%% close the connection makes, reported in order.
sink(Test) ->
    receive
        {roadrunner_fake_recv, _Conn, Len, Timeout} ->
            Test ! {op, {recv, Len, Timeout}},
            sink(Test);
        {roadrunner_fake_setopts, _Conn, Opts} ->
            Test ! {op, {setopts, Opts}},
            sink(Test);
        {roadrunner_fake_send, _Conn, Data} ->
            Test ! {op, {sent, iolist_to_binary(Data)}},
            sink(Test);
        {roadrunner_fake_shutdown, _Conn, How} ->
            Test ! {op, {shutdown, How}},
            sink(Test);
        {roadrunner_fake_close, _Conn} ->
            Test ! {op, close},
            sink(Test);
        _Other ->
            sink(Test)
    end.

next_op() ->
    receive
        {op, Op} -> Op
    after 5000 -> ct:fail(no_socket_call)
    end.

next_sent() ->
    case next_op() of
        {sent, Data} -> Data;
        _Other -> next_sent()
    end.

exited(Conn) ->
    receive
        {'DOWN', _, process, Conn, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(conn_did_not_exit)
    end.

%% An HTTP/2 connection on the test transport waits for frames nobody
%% sends; it is killed, as the HTTP/2 loop's own tests end theirs, and gone
%% before the case returns.
stopped(Conn) ->
    exit(Conn, kill),
    receive
        {'DOWN', _, process, Conn, killed} -> ok
    end.

gone(Answer, Reason) ->
    HandlerId = {?MODULE, make_ref()},
    Self = self(),
    %% The handler runs in the closing connection, so it names it: a close
    %% from another case's connection is not taken for this one's.
    ok = telemetry:attach(
        HandlerId,
        [roadrunner, listener, conn_close],
        fun(_Event, _Measurements, Metadata, _) -> Self ! {conn_close, self(), Metadata} end,
        undefined
    ),
    Conn = start({shoot, read_now}, [Answer], #{}),
    %% No answer and no arm: the close follows the read.
    ?assertEqual({recv, 0, 0}, next_op()),
    ?assertEqual(close, next_op()),
    ok = exited(Conn),
    receive
        {conn_close, Conn, Metadata} -> ?assertMatch(#{reason := Reason}, Metadata)
    after 5000 -> ct:fail(no_conn_close)
    end,
    ok = telemetry:detach(HandlerId).

proto_opts(Fields) ->
    roadrunner_test_proto_opts:new(
        maps:merge(
            #{
                dispatch =>
                    {handler, roadrunner_hello_handler, fun roadrunner_hello_handler:handle/1,
                        undefined},
                middlewares => [],
                max_content_length => 10485760,
                request_timeout => 5000,
                keep_alive_timeout => 5000,
                max_keep_alive_requests => 100,
                max_clients => 10,
                max_concurrent_requests => infinity,
                client_counter => counters:new(1, [write_concurrency]),
                requests_counter => atomics:new(1, [{signed, false}]),
                rejected_counter => atomics:new(1, [{signed, false}]),
                min_bytes_per_second => 0,
                body_buffering => auto,
                proxy_protocol => false,
                listener_name => ?MODULE,
                handler_spawn_opts => [],
                tls_handshake_timeout => 5000
            },
            Fields
        )
    ).
