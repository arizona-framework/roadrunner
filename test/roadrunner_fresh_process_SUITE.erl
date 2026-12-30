-module(roadrunner_fresh_process_SUITE).
-moduledoc """
An HTTP/1.1 connection goes on in a new process before a handler that waits for
messages (`roadrunner_fresh_process`). The handler gets the messages of its own
request, and the timers, subscriptions, links, monitors, flags, names and tables of
the process before end with that.

The handler tells all it got while it waited. The cases that stop the move between
two of its steps (`roadrunner_route_pause`) run a drain, or end one of the two
processes, there.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).
-behaviour(roadrunner_event_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0]).
-export([init_per_suite/1, end_per_suite/1, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    a_handler_that_waits_gets_its_own_messages/1,
    a_route_can_do_without/1,
    flags_names_and_tables_end_with_the_old_process/1,
    only_a_handler_that_waits_gets_a_new_process/1,
    what_was_read_ahead_goes_along/1,
    a_body_still_on_its_way_is_read_there/1,
    a_body_in_pieces_keeps_its_order/1,
    a_client_that_left_is_served_all_the_same/1,
    a_node_without_a_process_to_spare_turns_the_request_away/1,
    a_session_reads_what_came_behind_its_request/1,
    a_slot_of_the_route_is_taken_anew/1,
    the_connection_keeps_its_place/1,
    the_connection_is_opened_and_closed_once/1,
    a_drain_is_heard_once_at_any_step/1,
    a_drain_waits_for_the_move/1,
    a_drain_waits_for_the_handler_in_its_new_process/1,
    the_deadline_of_a_drain_ends_the_connection_at_any_step/1,
    a_place_is_given_back_once_when_a_process_is_killed/1,
    a_listener_that_ends_meanwhile_serves_no_more/1,
    routes_can_change_meanwhile/1,
    a_crash_in_the_new_process_prints_no_request/1,
    a_listener_can_have_one_handler/1,
    a_listener_that_tells_nobody_of_a_drain/1
]).
-export([handle/1, handle_event/2, log/2]).

-define(HOST, " HTTP/1.1\r\nHost: x\r\n").
-define(SUITE_PROCESS, roadrunner_fresh_process_test).
-define(SUBSCRIBERS, roadrunner_fresh_process_subscribers).
%% Where the old process can be stopped, in this order: before it starts the new one, and
%% then with that beside it.
-define(ALL_STEPS, [starting | ?STEPS]).
-define(STEPS, [started, socket_handed_over, row_handed_over, row_gone, told]).

suite() ->
    [{timetrap, {seconds, 120}}].

all() ->
    [
        {group, Group}
     || Group <- [
            tcp,
            tcp_manual,
            tcp_active,
            tcp_hibernating,
            tls,
            tls_once,
            tls_manual,
            steps,
            steps_tls,
            others
        ]
    ].

groups() ->
    Cases = [
        a_handler_that_waits_gets_its_own_messages,
        a_route_can_do_without,
        flags_names_and_tables_end_with_the_old_process,
        only_a_handler_that_waits_gets_a_new_process,
        what_was_read_ahead_goes_along,
        a_body_still_on_its_way_is_read_there,
        a_body_in_pieces_keeps_its_order,
        a_client_that_left_is_served_all_the_same,
        a_node_without_a_process_to_spare_turns_the_request_away,
        a_session_reads_what_came_behind_its_request,
        a_slot_of_the_route_is_taken_anew,
        the_connection_keeps_its_place,
        the_connection_is_opened_and_closed_once
    ],
    Steps = [
        a_drain_is_heard_once_at_any_step,
        a_drain_waits_for_the_move,
        a_drain_waits_for_the_handler_in_its_new_process,
        the_deadline_of_a_drain_ends_the_connection_at_any_step,
        a_place_is_given_back_once_when_a_process_is_killed,
        a_listener_that_ends_meanwhile_serves_no_more,
        routes_can_change_meanwhile,
        a_crash_in_the_new_process_prints_no_request
    ],
    [
        {Group, [], Cases}
     || Group <- [tcp, tcp_manual, tcp_active, tcp_hibernating, tls, tls_once, tls_manual]
    ] ++
        [
            {steps, [], Steps},
            {steps_tls, [], Steps},
            {others, [], [a_listener_can_have_one_handler, a_listener_that_tells_nobody_of_a_drain]}
        ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Group, Config) ->
    [{opts, opts(Group)} | Config].

end_per_group(_Group, _Config) ->
    ok.

opts(tcp) -> #{};
opts(steps) -> #{};
opts(others) -> #{};
opts(tcp_manual) -> #{body_buffering => manual};
opts(tcp_active) -> #{body_buffering => manual, protocols => [{http1, #{active => 3}}]};
opts(tcp_hibernating) -> #{hibernate_after => 20};
opts(tls) -> #{tls => roadrunner_test_certs:server_opts()};
opts(steps_tls) -> opts(tls);
opts(tls_once) -> (opts(tls))#{protocols => [{http1, #{active => once}}]};
opts(tls_manual) -> (opts(tls))#{body_buffering => manual, protocols => [{http1, #{active => 1}}]}.

init_per_testcase(_Case, Config) ->
    true = register(?SUITE_PROCESS, self()),
    {ok, _} = pg:start_link(?SUBSCRIBERS),
    ok = roadrunner_event:put_handler(?MODULE),
    Opts = ?config(opts, Config),
    ok = listen(Opts),
    [{client, connect(Opts)} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_event:put_handler(roadrunner_event_noop),
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> roadrunner_listener:stop(?MODULE)
    end.

listen(Opts) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE, maps:merge(#{port => 0, protocols => [http1], routes => routes()}, Opts)
    ),
    ok.

routes() ->
    Waiting = roadrunner_waiting_handler,
    [
        {~"/loop", Waiting},
        {~"/plain_beside_a_loop", Waiting},
        #{path => ~"/loop_in_the_same", handler => Waiting, fresh_process => false},
        {~"/session", ?MODULE},
        #{path => ~"/session_all_the_same", handler => ?MODULE, fresh_process => false},
        #{
            path => ~"/capped",
            handler => ?MODULE,
            fresh_process => true,
            max_concurrent_requests => 1
        },
        #{path => ~"/fresh/*path", handler => ?MODULE, fresh_process => true},
        {~"/*path", ?MODULE}
    ].

%% =============================================================================
%% Cases
%% =============================================================================

a_handler_that_waits_gets_its_own_messages(Config) ->
    [
        begin
            Client = connect(?config(opts, Config)),
            {Old, GoOff} = set_up(Client, Kind),
            New = wait_for_messages(Client, Reader),
            ?assertNotEqual({Reader, Old}, {Reader, New}),
            ?assertNot(is_process_alive(Old)),
            ok = GoOff(),
            ?assertEqual({Reader, Kind, []}, {Reader, Kind, all_it_got(New)}),
            ok = close(Client)
        end
     || Reader <- [
            ~"/loop",
            ~"/session",
            ~"/session_all_the_same",
            ~"/fresh/stream",
            ~"/fresh/send",
            ~"/fresh/receive"
        ],
        Kind <- [timer, subscription, answer, link, monitor]
    ],
    ok.

%% By the word of its route a loop waits in the connection's process.
a_route_can_do_without(Config) ->
    [
        begin
            Client = connect(?config(opts, Config)),
            {Same, GoOff} = set_up(Client, Kind),
            Same = wait_for_messages(Client, ~"/loop_in_the_same"),
            ok = GoOff(),
            ?assertEqual([{goes_off, Kind}], all_it_got(Same)),
            ok = close(Client)
        end
     || Kind <- [timer, subscription, answer]
    ],
    ok.

flags_names_and_tables_end_with_the_old_process(Config) ->
    Client = ?config(client, Config),
    #{pid := First, flags := Flags, ancestors := Ancestors, label := Label} =
        ask(Client, ~"/look"),
    #{pid := First, flags := Changed} = ask(Client, ~"/set_up/flags"),
    ?assertNotEqual(Flags, Changed),
    %% Each finds none of it, then takes the same name and makes the same table.
    lists:foldl(
        fun(_, Old) ->
            ?assertEqual(Old, whereis(roadrunner_fresh_process_name)),
            #{pid := New} = Seen = ask(Client, ~"/fresh/take"),
            ?assertNotEqual(Old, New),
            ?assertMatch(#{flags := Flags, ancestors := Ancestors, label := Label}, Seen),
            New
        end,
        First,
        lists:seq(1, 20)
    ).

only_a_handler_that_waits_gets_a_new_process(Config) ->
    Client = ?config(client, Config),
    %% The first request of a connection has the process for itself.
    #{pid := Connection, accepted := Connection} = ask(Client, ~"/fresh/look"),
    #{pid := Second} = ask(Client, ~"/fresh/look"),
    ?assertNotEqual(Connection, Second),
    ?assertMatch(#{pid := Second}, ask(Client, ~"/look")),
    ?assertMatch(#{pid := Second}, ask(Client, ~"/look")),
    %% A handler that can answer with a loop gets one also when it does not.
    ok = send(Client, request(~"/plain_beside_a_loop")),
    Third = list_to_pid(binary_to_list(body(Client))),
    ?assertNotEqual(Second, Third),
    ?assertMatch(#{pid := Third}, ask(Client, ~"/look")),
    %% Some proxies say `upgrade` with every request, and some clients ask for HTTP/2.
    [
        begin
            ok = send(Client, [~"GET /look", ?HOST, Headers, ~"\r\n"]),
            ?assertMatch({Headers, #{pid := Third}}, {Headers, answer(Client)})
        end
     || Headers <- [
            ~"Connection: upgrade\r\n",
            ~"Connection: keep-alive, Upgrade\r\n",
            ~"Connection: x-hop\r\nUpgrade: websocket\r\n",
            ~"Upgrade: websocket\r\n",
            ~"Connection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAAQAAP__\r\n"
        ]
    ],
    %% However it is written, a request for a WebSocket gets one, whatever its handler
    %% then makes of it.
    lists:foldl(
        fun(Headers, Last) ->
            ok = send(Client, [~"GET /look", ?HOST, Headers, ~"\r\n"]),
            #{pid := New} = answer(Client),
            ?assertNotEqual({Headers, Last}, {Headers, New}),
            New
        end,
        Third,
        [
            ~"Connection: Upgrade\r\nUpgrade: websocket\r\n",
            ~"Connection: keep-alive, UPGRADE\r\nUpgrade: WebSocket\r\n",
            ~"Upgrade: h2c, websocket\r\nConnection: x-hop\r\nConnection: upgrade\r\n"
        ]
    ),
    ?assertMatch([_], connections()).

what_was_read_ahead_goes_along(Config) ->
    Client = ?config(client, Config),
    Paths = [~"/look", ~"/fresh/look", ~"/fresh/look", ~"/look", ~"/look", ~"/fresh/look"],
    Numbered = lists:enumerate(lists:append(lists:duplicate(5, Paths))),
    ok = send(Client, [request([Path, ~"?", integer_to_list(N)]) || {N, Path} <- Numbered]),
    Pids = [
        begin
            Number = integer_to_binary(N),
            #{qs := Number, pid := Pid} = answer(Client),
            Pid
        end
     || {N, _Path} <- Numbered
    ],
    %% The answer to one goes out before the next, which may take its time.
    ok = send(Client, [request(~"/look?first"), request(~"/fresh/receive")]),
    Waits = waiting(),
    ?assertMatch(#{qs := ~"first"}, answer(Client)),
    ?assertEqual([], all_it_got(Waits)),
    ?assertEqual(~"the end", body(Client)),
    %% Each request to a route that asks for it is in a process that none before had.
    lists:foldl(
        fun
            ({Pid, {_N, ~"/look"}}, [Last | _] = Before) ->
                ?assertEqual(Last, Pid),
                Before;
            ({Pid, {_N, _Fresh}}, Before) ->
                ?assertNot(lists:member(Pid, Before)),
                [Pid | Before]
        end,
        [hd(Pids)],
        lists:zip(Pids, Numbered)
    ).

a_body_still_on_its_way_is_read_there(Config) ->
    Client = ?config(client, Config),
    #{pid := First} = ask(Client, ~"/look"),
    Half = binary:copy(~"half ", 6000),
    [
        begin
            ok = send(Client, [
                ~"POST /fresh/body", ?HOST, ~"Content-Length: 60000\r\n", Expect, ~"\r\n"
            ]),
            ok = Continue(),
            ok = send(Client, Half),
            timer:sleep(30),
            %% The next request comes with the end of the body.
            ok = send(Client, [Half, request(~"/look")]),
            #{pid := Pid, body := Body} = answer(Client),
            ?assertEqual(<<Half/binary, Half/binary>>, Body),
            ?assertNotEqual(First, Pid),
            ?assertMatch(#{pid := Pid}, answer(Client))
        end
     || {Expect, Continue} <- [
            {~"", fun() -> ok end},
            {~"Expect: 100-continue\r\n", fun() ->
                ?assertEqual(~"HTTP/1.1 100 Continue\r\n\r\n", head(Client)),
                ok
            end}
        ]
    ],
    %% One that the handler does not read is skipped, and the next request is found.
    ok = send(Client, [
        ~"POST /fresh/look", ?HOST, ~"Content-Length: 30000\r\n\r\n", Half, request(~"/look?next")
    ]),
    #{pid := Last} = answer(Client),
    ?assertMatch(#{pid := Last, qs := ~"next"}, answer(Client)).

%% Some of its pieces come while the old process still has the socket, some between that
%% and the end of the old process, and the last with the next request behind them.
a_body_in_pieces_keeps_its_order(Config) ->
    Client = ?config(client, Config),
    #{pid := Old} = ask(Client, ~"/look"),
    Pieces = [binary:copy(<<Letter>>, 1000) || Letter <- lists:seq($a, $l)],
    {[First | Before], [Early, Then | After]} = lists:split(4, Pieces),
    ok = roadrunner_route_pause:arm(started, Old),
    ok = send(Client, [~"POST /fresh/body", ?HOST, ~"Content-Length: 12000\r\n\r\n", First]),
    Old = roadrunner_route_pause:await(started),
    ok = one_by_one(Client, Before),
    ok = sent_to(Old, Config),
    ok = roadrunner_route_pause:arm(socket_handed_over, Old),
    ok = roadrunner_route_pause:resume(Old, started),
    Old = roadrunner_route_pause:await(socket_handed_over),
    ok = one_by_one(Client, [Early, Then]),
    ok = roadrunner_route_pause:resume(Old, socket_handed_over),
    ok = one_by_one(Client, lists:droplast(After)),
    ok = send(Client, [lists:last(After), request(~"/look")]),
    #{pid := New, body := Body} = answer(Client),
    ?assertNotEqual(Old, New),
    ?assertEqual(iolist_to_binary(Pieces), Body),
    ?assertMatch(#{pid := New}, answer(Client)),
    ?assertMatch(#{pid := New}, ask(Client, ~"/look")).

%% The socket has sent the old process some of it, unless it is read one message at a time:
%% all three pieces over TLS, the first and that the socket is passive with `3`, only that
%% with `1`, each time after the two requests.
sent_to(Old, Config) ->
    Sent = fun() ->
        {messages, Messages} = process_info(Old, messages),
        {
            lists:sum([
                byte_size(Data)
             || {Tag, _, Data} <- Messages, Tag =:= tcp orelse Tag =:= ssl
            ]),
            [Tag || {Tag, _} <- Messages]
        }
    end,
    Expected =
        case ?config(opts, Config) of
            #{protocols := [{http1, #{active := 3}}]} -> {1000, [tcp_passive]};
            #{protocols := [{http1, #{active := 1}}]} -> {0, [ssl_passive]};
            #{protocols := [{http1, #{active := once}}]} -> {0, []};
            #{tls := _} -> {3000, []};
            #{} -> {0, []}
        end,
    until(fun() -> Sent() =:= Expected end).

%% Each comes in a read of its own.
one_by_one(Client, Pieces) ->
    lists:foreach(
        fun(Piece) ->
            ok = send(Client, Piece),
            timer:sleep(10)
        end,
        Pieces
    ).

%% Right after its request, or while the connection changes its process, also when its TLS
%% process is gone without a word. The connection ends then, long before it is idle for too
%% long.
a_client_that_left_is_served_all_the_same(Config) ->
    ok = nobody_here(Config),
    [
        begin
            Client = connect(?config(opts, Config)),
            #{pid := Old} = ask(Client, ~"/look"),
            Gone = watch(Old),
            Leave(Client, Old),
            receive
                {told, New} -> ?assertNotEqual(Old, New)
            end,
            receive
                {'DOWN', Gone, process, Old, Reason} -> ?assertEqual(normal, Reason)
            end,
            ok = until(fun() -> connections() =:= [] andalso places() =:= 0 end)
        end
     || Leave <- [
            fun(Client, _Old) ->
                ok = send(Client, request(~"/fresh/tell")),
                ok = close(Client)
            end,
            leaves_at(started, fun(Client, _Owner) -> close(Client) end),
            leaves_at(started, fun end_tls/2),
            leaves_at(socket_handed_over, fun(Client, _Owner) -> close(Client) end)
            %% An armed socket whose TLS process is killed says nothing to its owner, in
            %% whatever process. A passive one is found closed as it is read or armed.
            | [leaves_at(socket_handed_over, fun end_tls/2) || is_passive(?config(opts, Config))]
        ]
    ],
    ok.

%% After each read.
is_passive(#{tls := _, protocols := [{http1, #{active := Active}}]}) ->
    Active =:= 1 orelse Active =:= once;
is_passive(#{}) ->
    false.

%% By then the socket is the old process's still, or the new one's.
leaves_at(Step, Leave) ->
    fun(Client, Old) ->
        ok = roadrunner_route_pause:arm(Step, Old),
        ok = send(Client, request(~"/fresh/tell")),
        Old = roadrunner_route_pause:await(Step),
        New = new_beside(Old),
        ok = Leave(Client, maps:get(Step, #{started => Old, socket_handed_over => New})),
        timer:sleep(20),
        roadrunner_route_pause:resume(Old, Step)
    end.

%% The processes of `ssl` watch the one whose socket it is.
end_tls({gen_tcp, _} = Client, _Owner) ->
    close(Client);
end_tls({ssl, _} = Client, Owner) ->
    {monitored_by, Watching} = process_info(Owner, monitored_by),
    Label = proc_lib:get_label(Owner),
    Tls = [Pid || Pid <- Watching, Pid =/= self(), proc_lib:get_label(Pid) =/= Label],
    ?assertNotEqual([], Tls),
    _ = [end_it(Pid, kill) || Pid <- Tls],
    close(Client).

%% `roadrunner_spare_processes_SUITE` has a node that is really full. The connection stays,
%% unless a body is still to come, as whenever a request is refused ahead of its body.
a_node_without_a_process_to_spare_turns_the_request_away(Config) ->
    Client = ?config(client, Config),
    #{pid := Same} = ask(Client, ~"/look"),
    TurnedAway = fun(Request) ->
        ok = roadrunner_route_pause:arm(starting, Same),
        ok = send(Client, Request),
        Same = roadrunner_route_pause:await(starting),
        ok = roadrunner_route_pause:fail(Same, starting, system_limit),
        {match, _} = re:run(head(Client), ~"^HTTP/1.1 503 .*retry-after: 1\r\n", [caseless, dotall])
    end,
    TurnedAway(request(~"/fresh/look")),
    ?assertMatch(#{pid := Same}, ask(Client, ~"/look")),
    TurnedAway([~"POST /fresh/body", ?HOST, ~"Content-Length: 4\r\n\r\nbody"]),
    ?assertEqual({error, closed}, all_of(Client)).

a_session_reads_what_came_behind_its_request(Config) ->
    Client = ?config(client, Config),
    #{pid := Old} = ask(Client, ~"/look"),
    ok = send(Client, [upgrade(~"/session"), text(~"at once")]),
    {match, _} = re:run(head(Client), ~"^HTTP/1.1 101 "),
    ?assertEqual(<<16#81, 7, "at once">>, recv(Client, 9)),
    ok = send(Client, text(~"later")),
    ?assertEqual(<<16#81, 5, "later">>, recv(Client, 7)),
    ?assertNotEqual(Old, waiting()).

%% The keeper of the route knows the key of a connection by its process.
a_slot_of_the_route_is_taken_anew(Config) ->
    Client = ?config(client, Config),
    Pids = [
        begin
            #{pid := Pid} = ask(Client, ~"/capped"),
            Pid
        end
     || _ <- lists:seq(1, 10)
    ],
    ?assertEqual(10, length(lists:usort(Pids))),
    %% The one slot is held while a request runs, and free after it, also when its
    %% process is killed.
    ok = send(Client, request(~"/capped?waits")),
    Pid = waiting(),
    Other = connect(?config(opts, Config)),
    ok = send(Other, request(~"/capped")),
    {match, _} = re:run(answered(Other), ~"^HTTP/1.1 503 "),
    exit(Pid, kill),
    ok = until(fun() ->
        ok = send(Other, request(~"/capped")),
        re:run(answered(Other), ~"^HTTP/1.1 200 ") =/= nomatch
    end),
    ok = close(Other).

the_connection_keeps_its_place(Config) ->
    Client = ?config(client, Config),
    #{} = ask(Client, ~"/look"),
    [
        begin
            #{pid := Pid} = ask(Client, ~"/fresh/look"),
            ?assertEqual({1, [Pid]}, {places(), connections()})
        end
     || _ <- lists:seq(1, 10)
    ],
    ok = close(Client),
    ok = until(fun() -> connections() =:= [] andalso places() =:= 0 end),
    ?MODULE ! reconcile_slots,
    ?assertEqual(0, places()).

the_connection_is_opened_and_closed_once(Config) ->
    ok = nobody_here(Config),
    ok = forget_events(),
    Client = connect(?config(opts, Config)),
    %% What the event handler put into the process at the accept, and as the request
    %% began, is there for the handler, and the logger's metadata is the request's.
    Seen = [ask(Client, Path) || Path <- [~"/look", ~"/fresh/look", ~"/fresh/look"]],
    #{pid := Accepted} = hd(Seen),
    ok = close(Client),
    ok = until(fun() -> places() =:= 0 end),
    [
        ?assertMatch(
            #{accepted := Accepted, started_in := Pid, request_id := Id, logged_id := Id}, S
        )
     || #{pid := Pid} = S <- Seen
    ],
    ?assertEqual(
        [listener_accept, request_start, request_start, request_start, listener_conn_close],
        forget_events([])
    ).

%% =============================================================================
%% Step by step
%% =============================================================================

%% Whoever of the two is in the registry as the listener tells: the handler hears of
%% the drain, and once.
a_drain_is_heard_once_at_any_step(Config) ->
    [
        begin
            Client = connect(?config(opts, Config)),
            Old = stopped_at(Step, Client, Reader),
            Deadline = erlang:monotonic_time(millisecond) + 60000,
            ok = roadrunner_listener:notify_drain(?MODULE, Deadline),
            ok = roadrunner_route_pause:resume(Old, Step),
            New = waiting(),
            ?assertNotEqual(Old, New),
            ?assertEqual(
                {Step, Reader, [{roadrunner_drain, Deadline}]}, {Step, Reader, all_it_got(New)}
            ),
            ok = close(Client)
        end
     || Step <- ?ALL_STEPS, Reader <- [request(~"/loop"), upgrade(~"/session")]
    ],
    %% What the listener notes of its drains does not trouble it as it looks for the dead.
    ?MODULE ! reconcile_slots,
    ok = close(?config(client, Config)),
    until(fun() -> places() =:= 0 end).

%% The old one waits before its first step, and the new one before the handler, while
%% the listener tells its connections.
a_drain_waits_for_the_move(Config) ->
    [
        begin
            Client = connect(?config(opts, Config)),
            Deadline = erlang:monotonic_time(millisecond) + 60000,
            Listener = whereis(?MODULE),
            ok = roadrunner_route_pause:arm(telling, Listener),
            Tell = fun() -> roadrunner_listener:notify_drain(?MODULE, Deadline) end,
            Test = self(),
            case When of
                before ->
                    #{pid := _} = ask(Client, ~"/look"),
                    _ = spawn_link(fun() -> Test ! {has_told, Tell()} end),
                    Listener = roadrunner_route_pause:await(telling),
                    ok = send(Client, request(~"/loop"));
                {at, Step} ->
                    Old = stopped_at(Step, Client),
                    _ = spawn_link(fun() -> Test ! {has_told, Tell()} end),
                    Listener = roadrunner_route_pause:await(telling),
                    ok = roadrunner_route_pause:resume(Old, Step)
            end,
            receive
                {waits, Early} -> ct:fail({did_not_wait, When, Early})
            after 100 -> ok
            end,
            ok = roadrunner_route_pause:resume(Listener, telling),
            receive
                {has_told, ok} -> ok
            end,
            ?assertEqual({When, [{roadrunner_drain, Deadline}]}, {When, all_it_got(waiting())}),
            ok = close(Client)
        end
     || When <- [before | [{at, Step} || Step <- ?ALL_STEPS]]
    ],
    ok.

%% Until it is done, or to the deadline, which ends it also when it traps exits.
a_drain_waits_for_the_handler_in_its_new_process(Config) ->
    ok = nobody_here(Config),
    [
        begin
            Client = connect(?config(opts, Config)),
            #{pid := Old} = ask(Client, ~"/look"),
            New = wait_for_messages(Client, Reader),
            ?assertNotEqual(Old, New),
            ?assertEqual({trap_exit, true}, process_info(New, trap_exit)),
            Test = self(),
            Started = erlang:monotonic_time(millisecond),
            _ = spawn_link(fun() -> Test ! {drained, roadrunner_listener:drain(?MODULE, Ms)} end),
            Ends =:= in_time andalso
                begin
                    timer:sleep(100),
                    [{roadrunner_drain, _}] = all_it_got(New)
                end,
            Result =
                receive
                    {drained, Drained} -> Drained
                end,
            Took = erlang:monotonic_time(millisecond) - Started,
            case Ends of
                in_time ->
                    ?assertEqual({Reader, {ok, drained}}, {Reader, Result}),
                    ?assert(Took >= 100);
                late ->
                    ?assertEqual({Reader, {timeout, 1}}, {Reader, Result}),
                    ?assert(Took >= Ms)
            end,
            ?assertNot(is_process_alive(New)),
            ok = close(Client),
            ok = forget_messages(),
            ok = listen(?config(opts, Config))
        end
     || Reader <- [~"/loop", ~"/session"],
        {Ends, Ms} <- [{in_time, 60000}, {late, 200}]
    ],
    ok.

the_deadline_of_a_drain_ends_the_connection_at_any_step(Config) ->
    ok = nobody_here(Config),
    [
        begin
            {Client, Old, New} = moving(Step, Config),
            ok = roadrunner_route_pause:arm(killing, whereis(?MODULE)),
            Test = self(),
            _ = spawn_link(fun() -> Test ! {drained, roadrunner_listener:drain(?MODULE, 0)} end),
            %% The listener has read who is there, and the move goes on before it kills.
            Listener = roadrunner_route_pause:await(killing),
            ok = roadrunner_route_pause:resume(Old, Step),
            timer:sleep(20),
            ok = roadrunner_route_pause:resume(Listener, killing),
            receive
                {drained, Result} -> ?assertEqual({Step, {timeout, 1}}, {Step, Result})
            end,
            ok = until(fun() -> not lists:any(fun is_process_alive/1, [Old, New]) end),
            ?assertEqual({error, closed}, all_of(Client)),
            ok = forget_messages(),
            ok = listen(?config(opts, Config))
        end
     || Step <- ?STEPS
    ],
    ok.

a_place_is_given_back_once_when_a_process_is_killed(Config) ->
    ok = nobody_here(Config),
    %% A second connection, so that a place too many would show.
    Beside = connect(?config(opts, Config)),
    #{} = ask(Beside, ~"/look"),
    [
        begin
            {Client, Old, New} = moving(Step, Config),
            ?assertEqual(2, places()),
            exit(maps:get(Who, #{old => Old, new => New}), kill),
            ok = roadrunner_route_pause:resume(Old, Step),
            ok = until(fun() -> not lists:any(fun is_process_alive/1, [Old, New]) end),
            ?assertEqual({Step, Who, {error, closed}}, {Step, Who, all_of(Client)}),
            ?MODULE ! reconcile_slots,
            ?assertEqual({Step, Who, 1}, {Step, Who, places()}),
            ?assertEqual({Step, Who, 1}, {Step, Who, length(connections())}),
            ok = forget_messages()
        end
     || Step <- ?STEPS,
        Who <- [old, new],
        %% By then the old one has nothing left to do: see below.
        {Step, Who} =/= {told, old}
    ],
    {Client, Old, New} = moving(told, Config),
    exit(Old, kill),
    ?assertEqual(New, waiting()),
    ?assertEqual([], all_it_got(New)),
    ok = close(Client),
    ok = until(fun() -> places() =:= 1 end),
    #{} = ask(Beside, ~"/look"),
    ok = close(Beside).

%% Its registry is gone with it. As it stops, its routes go too, and the request is turned
%% away. Else the handler is served, and hears of the end, once: nobody else would tell the
%% connection.
a_listener_that_ends_meanwhile_serves_no_more(Config) ->
    Stop = fun() -> roadrunner_listener:stop(?MODULE) end,
    Kill = fun kill_listener/0,
    Same = ?config(opts, Config),
    OneHandler = Same#{routes => roadrunner_waiting_handler},
    [
        begin
            ok = roadrunner_listener:stop(?MODULE),
            ok = listen(Opts),
            Client = connect(Opts),
            Old = stopped_at(Step, Client),
            ok = End(),
            ok = roadrunner_route_pause:resume(Old, Step),
            case Then of
                turned_away ->
                    {match, _} = re:run(head(Client), ~"^HTTP/1.1 503 ");
                told ->
                    ?assertMatch({Step, [{roadrunner_drain, _}]}, {Step, all_it_got(waiting())})
            end,
            ?assertEqual({error, closed}, all_of(Client)),
            ok = listen(?config(opts, Config))
        end
     || Step <- ?ALL_STEPS,
        {Opts, End, Then} <- [
            {Same, Stop, turned_away},
            {Same, Kill, told},
            {OneHandler, Stop, told},
            {OneHandler, Kill, told}
        ]
    ],
    ok.

%% The new process routes the request again, by the routes as they are then.
routes_can_change_meanwhile(Config) ->
    [
        begin
            Client = connect(?config(opts, Config)),
            Old = stopped_at(Step, Client),
            ok = roadrunner_listener:reload_routes(?MODULE, [{~"/loop", ?MODULE}]),
            ok = roadrunner_route_pause:resume(Old, Step),
            #{pid := New} = answer(Client),
            ?assertNotEqual({Step, Old}, {Step, New}),
            ok = roadrunner_listener:reload_routes(?MODULE, routes()),
            New = stopped_at(Step, Client),
            ok = roadrunner_listener:reload_routes(?MODULE, [{~"/other", ?MODULE}]),
            ok = roadrunner_route_pause:resume(New, Step),
            {match, _} = re:run(head(Client), ~"^HTTP/1.1 404 "),
            ok = roadrunner_listener:reload_routes(?MODULE, routes()),
            ok = close(Client)
        end
     || Step <- ?ALL_STEPS
    ],
    ok.

%% Nor does one in the old process (`roadrunner_redact`). The new one is told to go on
%% with what are no bytes.
a_crash_in_the_new_process_prints_no_request(Config) ->
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, error),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
    Client = ?config(client, Config),
    Old = stopped_at(started, Client, [
        ~"GET /fresh/look?S3CRET", ?HOST, ~"Authorization: S3CRET\r\n\r\n"
    ]),
    New = new_beside(Old),
    Down = monitor(process, New),
    New ! {roadrunner_fresh_process, Old, {no_bytes, armed}, none, []},
    ok = roadrunner_route_pause:resume(Old, started),
    Reason =
        receive
            {'DOWN', Down, process, New, Why} -> Why
        end,
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, Level),
    ?assertMatch({badarg, [_ | _]}, Reason),
    Logged = logged(),
    ?assertNotEqual([], Logged),
    ?assertEqual(
        nomatch,
        binary:match(iolist_to_binary(io_lib:format("~p", [{Reason, Logged}])), ~"S3CRET")
    ).

log(Event, #{config := Test}) ->
    Test ! {logged, Event},
    ok.

logged() ->
    receive
        {logged, Event} -> [Event | logged()]
    after 0 -> []
    end.

kill_listener() ->
    Listener = whereis(?MODULE),
    true = unlink(Listener),
    end_it(Listener, kill).

%% =============================================================================
%% Other listeners
%% =============================================================================

%% It has no routes, and its map takes the word that a route does.
a_listener_can_have_one_handler(_Config) ->
    ok = roadrunner_listener:stop(?MODULE),
    Loops = roadrunner_waiting_handler,
    [
        begin
            ok = listen(#{routes => Routes}),
            Client = connect(#{}),
            Pids = [
                begin
                    ok = send(Client, request(~"/plain_beside_a_loop")),
                    body(Client)
                end
             || _ <- lists:seq(1, 3)
            ],
            ?assertEqual({Routes, Processes}, {Routes, length(lists:usort(Pids))}),
            ok = close(Client),
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Routes, Processes} <- [
            {Loops, 3},
            {{Loops, state}, 3},
            {#{handler => Loops}, 3},
            {#{handler => Loops, fresh_process => false}, 1},
            {#{handler => ?MODULE, fresh_process => true}, 3},
            {?MODULE, 1}
        ]
    ],
    process_flag(trap_exit, true),
    ?assertMatch(
        {error, {{invalid_route_fresh_process, yes}, _}},
        roadrunner_listener:start_link(?MODULE, #{
            port => 0, routes => #{handler => ?MODULE, fresh_process => yes}
        })
    ).

%% With `graceful_drain => false` a connection is in no table, before and after.
a_listener_that_tells_nobody_of_a_drain(_Config) ->
    ok = roadrunner_listener:stop(?MODULE),
    ok = listen(#{graceful_drain => false}),
    Client = connect(#{}),
    #{pid := Old} = ask(Client, ~"/look"),
    New = wait_for_messages(Client, ~"/loop"),
    ?assertNotEqual(Old, New),
    ?assertEqual([], connections()),
    ok = roadrunner_listener:notify_drain(?MODULE, 0),
    ?assertEqual([], all_it_got(New)),
    ok = close(Client),
    ok = until(fun() -> places() =:= 0 end).

%% A connection whose old process is stopped at `Step` of its move to a loop, or to
%% another handler that waits.
stopped_at(Step, Client) ->
    stopped_at(Step, Client, request(~"/loop")).

stopped_at(Step, Client, Request) ->
    #{pid := Old} = ask(Client, ~"/look"),
    ok = roadrunner_route_pause:arm(Step, Old),
    ok = send(Client, Request),
    Old = roadrunner_route_pause:await(Step),
    Old.

%% The same, with the new process.
moving(Step, Config) ->
    Client = connect(?config(opts, Config)),
    Old = stopped_at(Step, Client),
    {Client, Old, new_beside(Old)}.

%% The process has taken note of the monitor when this returns, so that its end is told with
%% the reason. The emulator holds a monitor back until the caller waits, or sends the process
%% something else, and `is_process_alive/1` is not such a thing. It is answered after all that
%% was sent before.
watch(Pid) ->
    Monitor = monitor(process, Pid),
    true = erlang:yield(),
    true = is_process_alive(Pid),
    Monitor.

%% The new process watches the old one, as the processes of `ssl` do, and has taken over
%% its label.
new_beside(Old) ->
    Found = fun() ->
        [
            Pid
         || Pid <- processes(),
            {monitors, Monitors} <- [process_info(Pid, monitors)],
            lists:member({process, Old}, Monitors),
            proc_lib:get_label(Pid) =:= proc_lib:get_label(Old)
        ]
    end,
    ok = until(fun() -> Found() =/= [] end),
    [New] = Found(),
    New.

%% =============================================================================
%% The server's side
%% =============================================================================

handle(#{path := <<"/set_up/", What/binary>>} = Req) ->
    ok = sets_up(What),
    {seen(Req), Req};
handle(#{path := ~"/fresh/take"} = Req) ->
    Seen = seen(Req),
    ok = sets_up(~"flags"),
    {Seen, Req};
handle(#{path := ~"/fresh/body"} = Req) ->
    {ok, Body, Req1} = roadrunner_req:read_body(Req),
    {seen(Req1#{body => iolist_to_binary(Body)}), Req1};
handle(#{path := ~"/fresh/tell"} = Req) ->
    ?SUITE_PROCESS ! {told, self()},
    {seen(Req), Req};
handle(#{path := ~"/fresh/stream"} = Req) ->
    Stream = fun(Send) ->
        ok = wait(),
        Send(~"the end", fin)
    end,
    {{stream, 200, [], Stream}, Req};
handle(#{path := ~"/fresh/send"} = Req) ->
    Send = fun(Req1) ->
        ok = wait(),
        ok = roadrunner_send:reply(200, [], ~"the end", Req1),
        Req1
    end,
    {{send, [], Send}, Req};
handle(#{path := ~"/fresh/receive"} = Req) ->
    ok = wait(),
    {{200, [], ~"the end"}, Req};
handle(#{path := <<"/session", _/binary>>} = Req) ->
    {{websocket, roadrunner_waiting_handler, []}, Req};
handle(#{path := ~"/plain_beside_a_loop"} = Req) ->
    {{200, [], pid_to_list(self())}, Req};
handle(#{path := ~"/capped"} = Req) ->
    ok =
        case roadrunner_req:qs(Req) of
            ~"waits" -> wait();
            ~"" -> ok
        end,
    {seen(Req), Req};
handle(Req) ->
    {seen(Req), Req}.

%% Waits for messages, as a handler of an app does, and tells what it got.
wait() ->
    ok = roadrunner_waiting_handler:waits(),
    roadrunner_waiting_handler:got(lists:reverse(until_the_end())).

until_the_end() ->
    receive
        the_end -> [];
        Message -> [Message | until_the_end()]
    end.

%% What a request sets up in its process. It goes off when the test calls the
%% fun that it gets.
sets_up(~"timer") ->
    Timer = erlang:send_after(300, self(), {goes_off, timer}),
    is_set_up(fun() -> until(fun() -> erlang:read_timer(Timer) =:= false end) end);
sets_up(~"subscription") ->
    ok = pg:join(?SUBSCRIBERS, all, self()),
    is_set_up(fun() ->
        _ = [Pid ! {goes_off, subscription} || Pid <- pg:get_members(?SUBSCRIBERS, all)],
        ok
    end);
sets_up(~"answer") ->
    Self = self(),
    is_set_up(fun() ->
        Self ! {goes_off, answer},
        ok
    end);
sets_up(~"link") ->
    Linked = spawn_link(fun() -> receive
        after infinity -> ok
        end end),
    is_set_up(fun() -> end_it(Linked) end);
sets_up(~"monitor") ->
    Watched = spawn(fun() -> receive
        after infinity -> ok
        end end),
    _ = monitor(process, Watched),
    is_set_up(fun() -> end_it(Watched) end);
sets_up(~"flags") ->
    true = register(roadrunner_fresh_process_name, self()),
    ?MODULE = ets:new(?MODULE, [named_table]),
    _ = process_flag(trap_exit, true),
    _ = process_flag(priority, high),
    _ = process_flag(message_queue_data, off_heap),
    true = group_leader(whereis(init), self()),
    ok.

end_it(Pid) ->
    end_it(Pid, ended).

is_set_up(GoOff) ->
    ?SUITE_PROCESS ! {set_up, self(), GoOff},
    ok.

end_it(Pid, Signal) ->
    Down = monitor(process, Pid),
    exit(Pid, Signal),
    receive
        {'DOWN', Down, process, Pid, _Reason} -> ok
    end.

seen(Req) ->
    Flags = process_info(self(), [
        trap_exit, priority, message_queue_data, group_leader, registered_name, monitors
    ]),
    {links, Links} = process_info(self(), links),
    #{request_id := LoggedId} = logger:get_process_metadata(),
    Seen = #{
        pid => self(),
        qs => roadrunner_req:qs(Req),
        body => maps:get(body, Req, undefined),
        request_id => roadrunner_req:request_id(Req),
        logged_id => LoggedId,
        accepted => get(accepted),
        started_in => get(started_in),
        ancestors => get('$ancestors'),
        label => proc_lib:get_label(self()),
        flags => [{links, [Pid || Pid <- Links, is_pid(Pid)]} | Flags]
    },
    {200, [], base64:encode(term_to_binary(Seen))}.

handle_event(listener_accept, _) ->
    _ = put(accepted, self()),
    event(listener_accept);
handle_event(request_start, _) ->
    _ = put(started_in, self()),
    event(request_start);
handle_event(listener_conn_close, _) ->
    event(listener_conn_close);
handle_event(_Event, _) ->
    ok.

event(Event) ->
    case whereis(?SUITE_PROCESS) of
        undefined -> ok;
        Test -> Test ! {event, Event}
    end,
    span.

%% =============================================================================
%% The client's side
%% =============================================================================

set_up(Client, What) ->
    #{pid := Old} = ask(Client, <<"/set_up/", (atom_to_binary(What))/binary>>),
    receive
        {set_up, Old, GoOff} -> {Old, GoOff}
    end.

%% The process of the handler that waits, once it does.
wait_for_messages(Client, <<"/session", _/binary>> = Path) ->
    ok = send(Client, upgrade(Path)),
    waiting();
wait_for_messages(Client, Path) ->
    ok = send(Client, request(Path)),
    waiting().

waiting() ->
    receive
        {waits, Pid} -> Pid
    after 5000 -> ct:fail(nobody_waits)
    end.

all_it_got(Pid) ->
    Down = monitor(process, Pid),
    Pid ! the_end,
    receive
        {got, Pid, Got} -> Got;
        {'DOWN', Down, process, Pid, Reason} -> {ended, Reason}
    after 5000 -> ct:fail({says_nothing, Pid})
    end.

forget_events() ->
    _ = forget_events([]),
    ok.

forget_events(Events) ->
    receive
        {event, Event} -> forget_events([Event | Events])
    after 50 -> lists:reverse(Events)
    end.

%% End the connection that each case starts with.
nobody_here(Config) ->
    #{} = ask(?config(client, Config), ~"/look"),
    ok = close(?config(client, Config)),
    until(fun() -> places() =:= 0 end).

forget_messages() ->
    receive
        _ -> forget_messages()
    after 0 -> ok
    end.

%% The connections in the listener's registry, and the places it has given out.
connections() ->
    ProtoOpts = element(4, sys:get_state(?MODULE)),
    Table = roadrunner_test_proto_opts:get(drain_table, ProtoOpts),
    [Pid || {Pid, _Cell} <- ets:tab2list(Table)].

places() ->
    #{active_clients := Places} = roadrunner_listener:info(?MODULE),
    Places.

%% Far shorter than an idle connection stays, 60 s.
until(Fun) ->
    until(Fun, erlang:monotonic_time(millisecond) + 10000).

until(Fun, Deadline) ->
    case Fun() of
        true ->
            ok;
        false ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            timer:sleep(5),
            until(Fun, Deadline)
    end.

connect(#{tls := _}) ->
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(?MODULE),
        [binary, {active, false}, {verify, verify_none}, {nodelay, true}],
        5000
    ),
    {ssl, Sock};
connect(#{}) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(?MODULE),
        [binary, {active, false}, {nodelay, true}],
        5000
    ),
    {gen_tcp, Sock}.

request(Path) ->
    [~"GET ", Path, ?HOST, ~"\r\n"].

upgrade(Path) ->
    [
        ~"GET ",
        Path,
        ?HOST,
        ~"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ].

%% A frame of a client, its mask all zero.
text(Text) ->
    [<<16#81, 1:1, (byte_size(Text)):7, 0:32>>, Text].

send({Module, Sock}, Bytes) ->
    Module:send(Sock, Bytes).

close({Module, Sock}) ->
    _ = Module:close(Sock),
    ok.

ask(Client, Path) ->
    ok = send(Client, request(Path)),
    answer(Client).

answer(Client) ->
    binary_to_term(base64:decode(body(Client))).

body(Client) ->
    {_Head, Body} = head_and_body(Client),
    Body.

answered(Client) ->
    {Head, _Body} = head_and_body(Client),
    Head.

head_and_body(Client) ->
    Head = head(Client),
    {match, [Length]} = re:run(
        Head, ~"content-length: ([0-9]+)", [caseless, {capture, all_but_first, binary}]
    ),
    case binary_to_integer(Length) of
        0 -> {Head, ~""};
        N -> {Head, recv(Client, N)}
    end.

%% Byte by byte, so what follows stays in the socket.
head(Client) ->
    head(Client, ~"").

head(Client, Head) ->
    case binary:longest_common_suffix([Head, ~"\r\n\r\n"]) of
        4 -> Head;
        _ -> head(Client, <<Head/binary, (recv(Client, 1))/binary>>)
    end.

recv({Module, Sock}, Length) ->
    {ok, Bytes} = Module:recv(Sock, Length, 5000),
    Bytes.

%% All that still comes, to the end.
all_of({Module, Sock} = Client) ->
    case Module:recv(Sock, 0, 5000) of
        {ok, _} -> all_of(Client);
        {error, _} = Error -> Error
    end.
