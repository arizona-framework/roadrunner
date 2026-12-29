-module(roadrunner_late_turn_SUITE).
-moduledoc """
A server with so much to do that the process of a connection gets its turn late.

Processes of the highest priority keep all schedulers busy for longer than a client may
be silent within a request, while the sockets go on working. What a client sent meanwhile
came in time, however late the server reads it, so it is served: over plain TCP and TLS,
and with every way to read. One that sent nothing, or less than `min_bytes_per_second`,
is closed as soon as the connection has its turn, and on a calm server as ever.

A machine that gives the connections a turn in between makes this easier for the server,
and no other answer right.

Two groups of cases need no busy server: they hold one process still, the connection's or
the one that `ssl` runs it in, and let it go on in a given order.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2, forward/4]).
-export([
    a_request_in_pieces_is_served/1,
    a_silent_client_is_closed/1,
    a_slow_client_is_closed/1,
    a_client_that_drips_is_closed/1,
    a_request_before_the_idle_time_is_up_is_served/1,
    a_request_before_its_deadline_is_served/1,
    a_client_that_leaves_is_not_a_slow_one/1,
    a_proxy_header_in_pieces_is_read/1,
    a_tls_process_that_is_late_is_asked_when_the_client_seems_slow/1,
    a_tls_process_that_is_late_is_asked_when_the_time_is_up/1,
    one_more_read_after_the_deadline/1,
    one_more_read_after_the_deadline_of_an_armed_socket/1
]).

%% How long a client may be silent within a request, in milliseconds.
-define(GRACE, 1000).
%% When an idle connection or a request runs out of time, in the cases about that.
-define(UP_AFTER, 2000).

%% A machine that is too slow for a case tries it again.
suite() ->
    [{timetrap, {minutes, 5}}].

all() ->
    [
        a_request_in_pieces_is_served,
        a_silent_client_is_closed,
        a_slow_client_is_closed,
        a_client_that_drips_is_closed,
        a_request_before_the_idle_time_is_up_is_served,
        a_request_before_its_deadline_is_served,
        a_client_that_leaves_is_not_a_slow_one,
        a_proxy_header_in_pieces_is_read,
        a_tls_process_that_is_late_is_asked_when_the_client_seems_slow,
        a_tls_process_that_is_late_is_asked_when_the_time_is_up,
        one_more_read_after_the_deadline,
        one_more_read_after_the_deadline_of_an_armed_socket
    ].

init_per_suite(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    Ports = #{Way => start(Way, maps:merge(opts(Case), Opts)) || Way := Opts <- ways(Case)},
    ok = telemetry:attach(
        ?MODULE, [roadrunner, listener, conn_close], fun ?MODULE:forward/4, self()
    ),
    [{ports, Ports} | Config].

end_per_testcase(Case, _Config) ->
    ok = telemetry:detach(?MODULE),
    _ = [ok = roadrunner_listener:stop(Way) || Way := _ <- ways(Case)],
    ok.

forward(_Event, _Measurements, #{reason := Reason}, Pid) ->
    Pid ! {conn_close, Reason}.

start(Way, Opts) ->
    {ok, Pid} = roadrunner_listener:start_link(
        Way, maps:merge(#{port => 0, routes => roadrunner_keepalive_handler}, Opts)
    ),
    true = unlink(Pid),
    roadrunner_listener:port(Way).

ways(a_proxy_header_in_pieces_is_read) ->
    #{behind_a_proxy => #{proxy_protocol => true}};
ways(a_tls_process_that_is_late_is_asked_when_the_client_seems_slow) ->
    maps:with([tls, tls_asleep], ways());
ways(a_tls_process_that_is_late_is_asked_when_the_time_is_up) ->
    maps:with([tls, tls_asleep], ways());
ways(one_more_read_after_the_deadline) ->
    maps:with([passive], ways());
ways(one_more_read_after_the_deadline_of_an_armed_socket) ->
    %% It would sleep after ten seconds, and has an armed socket until then.
    #{passive => #{hibernate_after => 10_000}};
ways(_Case) ->
    ways().

%% The ways in which a connection reads: with a call for each read, with an armed socket,
%% asleep between two reads, and the body when the handler asks for it.
ways() ->
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    #{
        passive => #{},
        by_the_handler => #{
            body_buffering => manual,
            routes => [{~"/", roadrunner_manual_body_handler, read}]
        },
        beside_http2 => #{protocols => [http1, http2]},
        armed => #{protocols => [{http1, #{active => 2}}]},
        asleep => #{hibernate_after => 50},
        tls => Tls,
        tls_passive => Tls#{protocols => [{http1, #{active => once}}]},
        tls_asleep => Tls#{hibernate_after => 50}
    }.

%% Only the case's own limit ends a request in time.
opts(a_request_before_the_idle_time_is_up_is_served) ->
    #{keep_alive_timeout => ?UP_AFTER};
opts(a_request_before_its_deadline_is_served) ->
    #{request_timeout => ?UP_AFTER, min_bytes_per_second => 0};
opts(a_tls_process_that_is_late_is_asked_when_the_time_is_up) ->
    #{request_timeout => ?UP_AFTER, keep_alive_timeout => ?UP_AFTER, min_bytes_per_second => 0};
opts(one_more_read_after_the_deadline) ->
    #{request_timeout => ?UP_AFTER, min_bytes_per_second => 0};
opts(one_more_read_after_the_deadline_of_an_armed_socket) ->
    #{request_timeout => ?UP_AFTER, min_bytes_per_second => 1000};
opts(a_client_that_drips_is_closed) ->
    #{request_timeout => 60_000, min_bytes_per_second => 100};
opts(_Case) ->
    #{request_timeout => 60_000, min_bytes_per_second => 1000}.

%% =============================================================================
%% Cases
%% =============================================================================

a_request_in_pieces_is_served(Config) ->
    Head = ~"GET / HTTP/1.1\r\nHo",
    Body = [post(6), ~"ab"],
    %% Each piece comes so many milliseconds after no connection had a turn any more. One
    %% within the first 100 ends the read that is under way.
    served_if_sent_within(?GRACE, begun, Config, #{
        head_in_two => {Head, [{150, ~"st: x\r\n\r\n"}]},
        head_in_four => {Head, [{30, ~"st:"}, {150, ~" x\r\n"}, {250, ~"\r\n"}]},
        body_after_its_head => {post(6), [{150, ~"abcd"}, {250, ~"ef"}]},
        body_in_two => {Body, [{150, ~"cdef"}]},
        body_in_four => {Body, [{30, ~"c"}, {150, ~"d"}, {250, ~"ef"}]}
    }).

a_silent_client_is_closed(Config) ->
    {_Start, Clients} = begin_unfinished(Config),
    ok = without_a_turn(fun() -> pause(1200) end),
    ?assertEqual([], [{Who, Got} || {Who, C} <- Clients, Got <- [answer(C)], Got =/= closed]),
    [?assertEqual(slow_client, closed_for()) || _ <- Clients].

%% It sends a byte now and then, also while nobody reads, and goes on with that.
a_slow_client_is_closed(Config) ->
    {_Start, Clients} = begin_unfinished(Config),
    ok = without_a_turn(fun() ->
        lists:foreach(
            fun(_) ->
                ok = pause(200),
                _ = [send(C, ~"a") || {_Who, C} <- Clients]
            end,
            lists:seq(1, 6)
        )
    end),
    ?assertEqual([], still_open(Clients, 100)),
    [?assertEqual(slow_client, closed_for()) || _ <- Clients].

%% On a calm server, with a byte each so many milliseconds. None goes on for ten seconds:
%% after the first one it is too slow.
a_client_that_drips_is_closed(Config) ->
    Drips = [
        {
            {Way, What, Ms},
            10_000 div Ms,
            spawn_monitor(fun() ->
                C = connect(Way, Config),
                ok = send(C, First),
                exit({sent, drip(C, Ms, 10_000 div Ms, 0)})
            end)
        }
     || Way := _ <- ways(), What := First <- unfinished(), Ms <- [90, 50, 20]
    ],
    Sent = [
        receive
            {'DOWN', Monitor, process, Pid, {sent, Bytes}} -> {Who, Bytes, Most}
        end
     || {Who, Most, {Pid, Monitor}} <- Drips
    ],
    ?assertEqual([], [Who || {Who, Bytes, Most} <- Sent, Bytes =:= Most]).

a_request_before_the_idle_time_is_up_is_served(Config) ->
    Get = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    Clients = [{Way, connect(Way, Config)} || Way := _ <- ways()],
    Start = now_ms(),
    _ = [send(C, Get) || {_Way, C} <- Clients],
    ?assertEqual([], not_served(Clients)),
    Sent = send_without_a_turn([{300, C, Get} || {_Way, C} <- Clients], ?UP_AFTER),
    case Sent - Start < ?UP_AFTER of
        true -> ?assertEqual([], not_served(Clients));
        false -> a_request_before_the_idle_time_is_up_is_served(Config)
    end.

a_request_before_its_deadline_is_served(Config) ->
    served_if_sent_within(?UP_AFTER, connected, Config, #{
        nothing_before => {~"", [{300, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"}]},
        head => {~"GET / HTTP/1.1\r\nHo", [{300, ~"st: x\r\n\r\n"}]},
        body => {[post(6), ~"ab"], [{300, ~"cdef"}]}
    }).

%% Where a connection asks its socket it hears that.
a_client_that_leaves_is_not_a_slow_one(Config) ->
    ?assertEqual(peer_closed, closed_for_leaving(Config, ~"GET / HTTP/1.1\r\nHo")),
    ?assertEqual(rejected, closed_for_leaving(Config, [post(6), ~"ab"])).

closed_for_leaving(Config, First) ->
    {Start, [{_Who, C}]} = begin_all(Config, [{{passive, one}, First}]),
    Left = without_a_turn(fun() ->
        ok = pause(300),
        ok = close(C),
        Left = now_ms(),
        ok = pause(?GRACE),
        Left
    end),
    Reason = closed_for(),
    case Left - Start < ?GRACE of
        true -> Reason;
        false -> closed_for_leaving(Config, First)
    end.

%% What a load balancer says before the request, for each connection.
a_proxy_header_in_pieces_is_read(Config) ->
    served_if_sent_within(?GRACE, begun, Config, #{
        proxy_header =>
            {~"PROXY TCP4 192.168.0.7 10.0", [
                {300, ~".0.1 5000 80\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n"}
            ]}
    }).

%% The connection has its turn in time, and the process that has the client's bytes has
%% not. So the connection asks that one before it closes.
a_tls_process_that_is_late_is_asked_when_the_client_seems_slow(Config) ->
    {Start, Clients} = begin_all(Config, [
        {{Way, Rest}, First}
     || Way := _ <- ?config(ports, Config),
        {First, Rest} <- [
            {~"GET / HTTP/1.1\r\nHo", ~"st: x\r\n\r\n"}, {[post(6), ~"ab"], ~"cdef"}
        ]
    ]),
    case served_by_a_late_tls_process(Start + ?GRACE, Clients) of
        too_late -> a_tls_process_that_is_late_is_asked_when_the_client_seems_slow(Config);
        Statuses -> ?assertEqual([~"200"], lists:usort(Statuses))
    end.

%% The same at the deadline of a request, and when an idle connection's time is up.
a_tls_process_that_is_late_is_asked_when_the_time_is_up(Config) ->
    Ways = maps:keys(?config(ports, Config)),
    Get = ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
    End = now_ms() + ?UP_AFTER,
    {_, Clients} = begin_all(Config, [{{Way, ~"cdef"}, [post(6), ~"ab"]} || Way <- Ways]),
    case served_by_a_late_tls_process(End, Clients) of
        too_late ->
            a_tls_process_that_is_late_is_asked_when_the_time_is_up(Config);
        Statuses ->
            ?assertEqual([~"200"], lists:usort(Statuses)),
            %% None had its answer before the time of its request was up, so its idle time
            %% began after that.
            Idle = [{{Way, Get}, C} || {{Way, _Rest}, C} <- Clients],
            case served_by_a_late_tls_process(End + ?UP_AFTER, Idle) of
                too_late -> a_tls_process_that_is_late_is_asked_when_the_time_is_up(Config);
                Next -> ?assertEqual([~"200"], lists:usort(Next))
            end
    end.

%% Each client sends the rest while its TLS process stands still, until the connection asks
%% that one.
served_by_a_late_tls_process(End, Clients) ->
    case held(End, Clients) of
        too_late ->
            too_late;
        Held ->
            [ok = send(C, Rest) || {{_Way, Rest}, C} <- Clients],
            [ok = until(fun() -> is_asked(Pid) end) || Pid <- Held],
            [true = erlang:resume_process(Pid) || Pid <- Held],
            [answer(C) || {_Who, C} <- Clients]
    end.

is_asked(Pid) ->
    {messages, Messages} = erlang:process_info(Pid, messages),
    lists:keymember('$gen_call', 1, Messages).

%% What came by the deadline is taken with one read. If that is not all of the request, no
%% other follows, however much more is there by then.
one_more_read_after_the_deadline(Config) ->
    End = now_ms() + ?UP_AFTER,
    {_, Clients} = begin_all(Config, [
        {{passive, Rest}, ~"GET / HTTP/1.1\r\nHo"}
     || Rest <- [~"st: x\r\n\r\n", ~"st: x\r\n"]
    ]),
    case held(End, Clients) of
        too_late ->
            one_more_read_after_the_deadline(Config);
        Held ->
            ok = pause(?UP_AFTER),
            [ok = send(C, Rest) || {{_Way, Rest}, C} <- Clients],
            [true = erlang:resume_process(Pid) || Pid <- Held],
            ?assertEqual([~"200", ~"408"], [answer(C) || {_Who, C} <- Clients])
    end.

%% There the first piece comes as a message, and the read takes the next.
one_more_read_after_the_deadline_of_an_armed_socket(Config) ->
    {Start, Clients} = begin_all(Config, [
        {{passive, Rest}, ~"GET / HTTP/1.1\r\n"}
     || Rest <- [~"st: x\r\n\r\n", ~"st: x\r\n"]
    ]),
    case held(Start + ?GRACE, Clients) of
        too_late ->
            one_more_read_after_the_deadline_of_an_armed_socket(Config);
        Held ->
            ok = pause(?UP_AFTER),
            [ok = send(C, ~"Ho") || {_Who, C} <- Clients],
            [ok = until(fun() -> has_a_message(Pid) end) || Pid <- Held],
            [ok = send(C, Rest) || {{_Way, Rest}, C} <- Clients],
            [true = erlang:resume_process(Pid) || Pid <- Held],
            ?assertEqual([~"200", ~"408"], [answer(C) || {_Who, C} <- Clients])
    end.

%% Hold the processes that have the server's ends still before the time of the clients is
%% up. A machine may be too slow for that.
held(End, Clients) ->
    Held = [Pid || {_Who, C} <- Clients, Pid <- server_process(C), stands_still(Pid)],
    case length(Held) =:= length(Clients) andalso now_ms() < End of
        true ->
            Held;
        false ->
            [true = erlang:resume_process(Pid) || Pid <- Held],
            too_late
    end.

stands_still(Pid) ->
    try
        erlang:suspend_process(Pid)
    catch
        error:badarg -> false
    end.

has_a_message(Pid) ->
    erlang:process_info(Pid, message_queue_len) =/= {message_queue_len, 0}.

%% =============================================================================
%% Requests
%% =============================================================================

%% Each request over one way after the other: the first piece before, the rest while no
%% connection has a turn, until the time of all is up. That is `Ms` after the first client
%% had connected, or begun. A machine that was too slow for that tries it again.
served_if_sent_within(Ms, Since, Config, Requests) ->
    lists:foreach(
        fun(Way) -> served_if_sent_within(Ms, Since, Config, Requests, Way) end,
        maps:keys(?config(ports, Config))
    ).

served_if_sent_within(Ms, Since, Config, Requests, Way) ->
    Connected = now_ms(),
    {Begun, Clients} = begin_all(Config, [
        {{Way, What}, First}
     || What := {First, _Later} <- Requests
    ]),
    Pieces = [
        {At, C, Piece}
     || {{_Way, What}, C} <- Clients, {At, Piece} <- element(2, map_get(What, Requests))
    ],
    Sent = send_without_a_turn(Pieces, Ms),
    Start = map_get(Since, #{connected => Connected, begun => Begun}),
    case Sent - Start < Ms of
        true -> ?assertEqual([], not_served(Clients));
        false -> served_if_sent_within(Ms, Since, Config, Requests, Way)
    end.

%% Send each piece at its time from now on, and give no connection a turn before `Ms` more.
%% Tells when the last piece was out. A client that is closed already shows by its answer.
send_without_a_turn(Pieces, Ms) ->
    without_a_turn(fun() ->
        _ = lists:foldl(
            fun({At, C, Piece}, Before) ->
                ok = pause(At - Before),
                _ = send(C, Piece),
                At
            end,
            0,
            lists:sort(Pieces)
        ),
        Sent = now_ms(),
        ok = pause(Ms),
        Sent
    end).

%% Clients that never send the rest. A handler that reads such a body itself hears of it,
%% and answers what it likes.
begin_unfinished(Config) ->
    begin_all(Config, [
        {{Way, What}, First}
     || Way := _ <- ways(), What := First <- unfinished(), {Way, What} =/= {by_the_handler, body}
    ]).

unfinished() ->
    #{head => ~"GET / HTTP/1.1\r\nHost: ", body => [post(100_000), ~"a"]}.

post(Length) ->
    [~"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: ", integer_to_binary(Length), ~"\r\n\r\n"].

not_served(Clients) ->
    [{Who, Got} || {Who, C} <- Clients, Got <- [answer(C)], Got =/= ~"200"].

%% The clients that can go on for so many bytes more, one each 50 ms.
still_open([], _Bytes) ->
    [];
still_open(Clients, 0) ->
    [Who || {Who, _C} <- Clients];
still_open(Clients, Bytes) ->
    ok = pause(50),
    Open = [
        Client
     || {_Who, C} = Client <- Clients, send(C, ~"a") =:= ok, recv(C, 0) =:= {error, timeout}
    ],
    still_open(Open, Bytes - 1).

%% How many bytes a client gets rid of, one each `Ms` and `Most` at most, before the server
%% ends that.
drip(_C, _Ms, Most, Most) ->
    Most;
drip(C, Ms, Most, Sent) ->
    case send(C, ~"a") =:= ok andalso recv(C, Ms) of
        {error, timeout} -> drip(C, Ms, Most, Sent + 1);
        _ClosedOrAnswered -> Sent
    end.

%% The next connection that closed says why.
closed_for() ->
    receive
        {conn_close, Reason} -> Reason
    end.

%% =============================================================================
%% A busy server
%% =============================================================================

%% Do something while no process but this one gets a turn. The clients' TLS processes have
%% its priority too.
without_a_turn(Fun) ->
    normal = process_flag(priority, max),
    Over = atomics:new(1, []),
    Busy = [
        spawn_opt(fun() -> spin(Over) end, [monitor, {priority, max}])
     || _ <- lists:seq(1, 2 * erlang:system_info(schedulers_online))
    ],
    try
        Fun()
    after
        ok = atomics:put(Over, 1, 1),
        [
            receive
                {'DOWN', Monitor, process, Pid, normal} -> ok
            end
         || {Pid, Monitor} <- Busy
        ],
        max = process_flag(priority, normal)
    end.

spin(Over) ->
    case atomics:get(Over, 1) of
        0 -> spin(Over);
        1 -> ok
    end.

now_ms() ->
    erlang:monotonic_time(millisecond).

pause(Ms) ->
    receive
    after Ms -> ok
    end.

%% =============================================================================
%% Clients
%% =============================================================================

%% Connect all, and then have the server take the first piece of each, unless it has closed
%% one by then. With the time when the first of them went out.
begin_all(Config, Firsts) ->
    Clients = [{Who, connect(Way, Config), First} || {{Way, _What} = Who, First} <- Firsts],
    Start = now_ms(),
    _ = [send(C, First) || {_Who, C, First} <- Clients],
    _ = [until(fun() -> is_taken(C) end) || {_Who, C, _First} <- Clients],
    {Start, [{Who, C} || {Who, C, _First} <- Clients]}.

connect(Way, Config) ->
    #{Way := Port} = ?config(ports, Config),
    case ways() of
        #{Way := #{tls := _}} -> connect_tls(Port);
        #{} -> connect_tcp(Port)
    end.

connect_tcp(Port) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}], 5000
    ),
    {gen_tcp, Sock}.

connect_tls(Port) ->
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        Port,
        [
            binary,
            {active, false},
            {nodelay, true},
            {verify, verify_none},
            {receiver_spawn_opts, [{priority, max}]},
            {sender_spawn_opts, [{priority, max}]}
        ],
        5000
    ),
    {ssl, Sock}.

send({Transport, Sock}, Data) ->
    Transport:send(Sock, Data).

recv({Transport, Sock}, Timeout) ->
    Transport:recv(Sock, 0, Timeout).

close({Transport, Sock}) ->
    Transport:close(Sock).

%% The status of the response, or that there is none. A connection that has its turn needs
%% no time, but a machine that stands still may.
answer(C) ->
    case recv(C, 20_000) of
        {ok, <<"HTTP/1.1 ", Status:3/binary, _/binary>>} -> Status;
        {error, timeout} -> nothing;
        {error, _Closed} -> closed
    end.

%% Whether the server's end has read all that this client sent, and its process waits for
%% more, or it is gone.
is_taken(C) ->
    case {sent(C), sockname(C)} of
        {{ok, [{send_oct, Bytes}]}, {ok, Address}} ->
            Ends = [Port || Port <- erlang:ports(), inet:peername(Port) =:= {ok, Address}],
            lists:all(
                fun(End) ->
                    inet:getstat(End, [recv_oct]) =:= {ok, [{recv_oct, Bytes}]} andalso
                        waits(erlang:port_info(End, connected))
                end,
                Ends
            );
        _Closed ->
            true
    end.

%% The process that has the server's end, unless that is gone: the connection's, or over TLS
%% the one of `ssl`.
server_process(C) ->
    {ok, Address} = sockname(C),
    [
        Pid
     || Port <- erlang:ports(),
        inet:peername(Port) =:= {ok, Address},
        {connected, Pid} <- [erlang:port_info(Port, connected)]
    ].

waits({connected, Pid}) ->
    erlang:process_info(Pid, [status, message_queue_len]) =:=
        [{status, waiting}, {message_queue_len, 0}];
waits(undefined) ->
    true.

sent({gen_tcp, Sock}) -> inet:getstat(Sock, [send_oct]);
sent({ssl, Sock}) -> ssl:getstat(Sock, [send_oct]).

sockname({gen_tcp, Sock}) -> inet:sockname(Sock);
sockname({ssl, Sock}) -> ssl:sockname(Sock).

until(True) ->
    case True() of
        true ->
            ok;
        false ->
            ok = pause(5),
            until(True)
    end.
