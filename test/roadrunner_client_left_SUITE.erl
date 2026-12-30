-module(roadrunner_client_left_SUITE).
-moduledoc """
A client that leaves is no crash of the handler: what the log has when a handler
ends with the error of its failed write, and that a fault of its own stays a crash.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, suite/0, init_per_suite/1, end_per_suite/1]).
-export([
    a_handler_that_ends_with_its_failed_write/1,
    a_first_write_that_comes_too_late/1,
    a_loop_whose_connection_is_gone/1,
    a_handler_that_answers_itself/1,
    a_fault_after_the_client_left/1,
    a_write_after_the_end_is_a_fault/1,
    the_line_says_where/1
]).
%% roadrunner_handler, logger handler, event handler
-export([handle/1, handle_info/3, log/2, event/4]).

suite() -> [{timetrap, {seconds, 60}}].

all() ->
    [
        a_handler_that_ends_with_its_failed_write,
        a_first_write_that_comes_too_late,
        a_loop_whose_connection_is_gone,
        a_handler_that_answers_itself,
        a_fault_after_the_client_left,
        a_write_after_the_end_is_a_fault,
        the_line_says_where
    ].

init_per_suite(Config) ->
    {ok, Apps} = application:ensure_all_started(roadrunner),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Tls = roadrunner_test_certs:server_opts(),
    Listeners = [
        begin
            Name = binary_to_atom(<<"client_left_", (atom_to_binary(Protocol))/binary>>),
            {ok, _} = roadrunner:start_listener(Name, Opts#{port => 0, routes => ?MODULE}),
            {Protocol, roadrunner_listener:port(Name)}
        end
     || {Protocol, Opts} <- [
            {h1, #{}},
            {h2c, #{protocols => [http2]}},
            {h3, #{protocols => [http3], tls => Tls}}
        ]
    ],
    #{level := Level} = logger:get_primary_config(),
    [{apps, Apps}, {listeners, Listeners}, {level, Level} | Config].

end_per_suite(Config) ->
    ok = logger:set_primary_config(level, ?config(level, Config)),
    _ = [
        roadrunner:stop_listener(Name)
     || Name <- [client_left_h1, client_left_h2c, client_left_h3]
    ],
    [ok = application:stop(App) || App <- lists:reverse(?config(apps, Config))],
    ok.

%% =============================================================================
%% Cases
%% =============================================================================

%% Over HTTP/2 a write to a stream that was reset ends the handler at once, without
%% a line.
a_handler_that_ends_with_its_failed_write(Config) ->
    [
        ?assertEqual(
            {Path, Protocol, expected(Protocol)}, {Path, Protocol, kinds(leave(Path, Listener))}
        )
     || {Protocol, _} = Listener <- with_http10(?config(listeners, Config)),
        Path <- [~"/stream", ~"/case", ~"/raised", ~"/cleans_up", ~"/loop", ~"/send"]
    ].

expected(h2c) -> [];
expected(_) -> [info].

%% Its streams and loops are not chunked.
with_http10(Listeners) ->
    {h1, Port} = lists:keyfind(h1, 1, Listeners),
    [{h10, Port} | Listeners].

%% The client has left while the handler was at work. Over HTTP/3 nothing waits for a
%% whole answer to go out, so no handler hears that it did not.
a_first_write_that_comes_too_late(Config) ->
    [
        ?assertEqual(
            {Path, Protocol, Logged}, {Path, Protocol, kinds(leave(Path, Listener, reset))}
        )
     || {Protocol, _} = Listener <- ?config(listeners, Config),
        {Path, Expected} <- [
            {~"/late_stream", #{h1 => [info], h2c => [], h3 => [info]}},
            {~"/late_inform", #{h1 => [info], h2c => [], h3 => [info]}},
            {~"/late_reply", #{h1 => [info], h2c => [], h3 => []}}
        ],
        Logged <- [maps:get(Protocol, Expected)]
    ].

%% Not only its stream: `Push` gives an error then, over HTTP/2 too, both to a loop
%% that finds out by it and to one that is told.
a_loop_whose_connection_is_gone(Config) ->
    [
        ?assertEqual(
            {Path, Protocol, [info]}, {Path, Protocol, kinds(leave(Path, Listener, close))}
        )
     || {Protocol, _} = Listener <- ?config(listeners, Config),
        Path <- [~"/late_loop", ~"/told_loop"]
    ].

%% One that looks at the result, and returns, has never been in the log.
a_handler_that_answers_itself(Config) ->
    [
        ?assertEqual({Protocol, []}, {Protocol, kinds(leave(~"/looks", Listener))})
     || {Protocol, _} = Listener <- ?config(listeners, Config)
    ].

a_fault_after_the_client_left(Config) ->
    [
        begin
            [{error, #{reason := Reason, stacktrace := [_ | _]}}] = leave(~"/fault", Listener),
            ?assertEqual({Protocol, {badmatch, {error, enoent}}}, {Protocol, Reason})
        end
     || {Protocol, _} = Listener <- ?config(listeners, Config), Protocol =/= h2c
    ].

%% Over HTTP/3 it gives the same error as one to a client that is gone, and over
%% HTTP/1.1 once the client is.
a_write_after_the_end_is_a_fault(Config) ->
    {h3, Port} = H3 = lists:keyfind(h3, 1, ?config(listeners, Config)),
    H1 = lists:keyfind(h1, 1, ?config(listeners, Config)),
    [
        ?assertMatch(
            [{error, #{reason := {badmatch, {error, closed}}}}],
            leave(~"/late_after_the_end", Listener, reset)
        )
     || Listener <- [H1, H3]
    ],
    ?assertMatch(
        [{error, #{reason := {badmatch, {error, closed}}}}],
        logged(fun() ->
            {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
            _ = roadrunner_quic_test_h3:get(Conn, ~"/after_the_end"),
            ok = handler_ended(),
            ok = roadrunner_quic_test_h3:close(Conn)
        end)
    ).

the_line_says_where(Config) ->
    [{info, Line}] = leave(~"/stream", hd(?config(listeners, Config))),
    ?assertMatch(
        #{
            msg := "roadrunner client left while the handler wrote",
            handler := ?MODULE,
            reason := closed,
            at := {?MODULE, beat, 1, Number}
        } when Number > 0,
        Line
    ),
    ?assertEqual(4, map_size(Line)).

%% =============================================================================
%% The client
%% =============================================================================

kinds(Lines) -> [Level || {Level, _} <- Lines].

%% What is logged about a request whose client leaves once the response has begun.
leave(Path, {Protocol, _} = Listener) ->
    logged(fun() ->
        Leave = begin_request(Path, Listener),
        receive
            began -> ok
        after 5000 -> ct:fail(not_begun)
        end,
        ok = Leave(
            case Protocol of
                h2c -> reset;
                h3 -> reset;
                _ -> close
            end
        ),
        ok = handler_ended()
    end).

%% The same for a handler that waits until its client has left (`client_leaves/0`).
leave(Path, Listener, How) ->
    logged(fun() ->
        Leave = begin_request(Path, Listener),
        Handler =
            receive
                {waits, Pid} -> Pid
            after 5000 -> ct:fail(not_waiting)
            end,
        ok = Leave(How),
        timer:sleep(50),
        Handler ! left,
        ok = handler_ended()
    end).

%% What lets the client leave: it closes its connection, or resets its stream, over
%% HTTP/1.1 its connection.
begin_request(Path, {h1, Port}) ->
    begin_http1(Path, ~"1.1", Port);
begin_request(Path, {h10, Port}) ->
    begin_http1(Path, ~"1.0", Port);
begin_request(Path, {h2c, Port}) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    Block = <<16#82, 16#86, 16#04, (byte_size(Path)), Path/binary, 16#01, 1, "a">>,
    ok = gen_tcp:send(Socket, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        <<0:24, 4, 0, 0:32>>,
        <<(byte_size(Block)):24, 1, 5, 1:32>>,
        Block
    ]),
    fun
        (close) -> gen_tcp:close(Socket);
        (reset) -> gen_tcp:send(Socket, <<4:24, 3, 0, 1:32, 8:32>>)
    end;
begin_request(Path, {h3, Port}) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    {ok, Id} = roadrunner_quic_test_h3:open_request(
        Conn,
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        true
    ),
    fun
        (close) -> roadrunner_quic_test_h3:close(Conn);
        (reset) -> roadrunner_quic_test_h3:cancel(Conn, Id)
    end.

begin_http1(Path, Version, Port) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [~"GET ", Path, ~" HTTP/", Version, ~"\r\nhost: a\r\n\r\n"]),
    fun(How) ->
        _ = How =:= reset andalso inet:setopts(Socket, [{linger, {true, 0}}]),
        gen_tcp:close(Socket)
    end.

%% Here each handler's process ends with its request. What it logged has come by then.
handler_ended() ->
    receive
        {ended, Handler} ->
            Ref = monitor(process, Handler),
            receive
                {'DOWN', Ref, process, Handler, _} -> ok
            after 10000 -> ct:fail(handler_did_not_end)
            end
    after 10000 -> ct:fail(request_did_not_end)
    end.

%% The lines of Roadrunner's that `Fun` causes, of handlers alone.
logged(Fun) ->
    true = register(?MODULE, self()),
    ok = logger:set_primary_config(level, info),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => info}),
    ok = telemetry:attach_many(
        ?MODULE,
        [[roadrunner, request, stop], [roadrunner, request, exception]],
        fun ?MODULE:event/4,
        self()
    ),
    try
        ok = Fun(),
        lines()
    after
        ok = telemetry:detach(?MODULE),
        ok = logger:remove_handler(?MODULE),
        true = unregister(?MODULE)
    end.

lines() ->
    receive
        {logged, Level, #{handler := _} = Line} -> [{Level, Line} | lines()];
        {logged, _, _} -> lines();
        began -> lines()
    after 0 -> []
    end.

log(#{level := Level, msg := {report, Report}}, #{config := Pid}) ->
    Pid ! {logged, Level, Report};
log(_Text, _Config) ->
    ok.

event([roadrunner, request, _], _Measurements, _Meta, Test) ->
    _ = Test ! {ended, self()},
    ok.

%% =============================================================================
%% The handler
%% =============================================================================

handle(Req) ->
    Path = roadrunner_req:path(Req),
    {response(Path), Req}.

response(~"/loop") ->
    self() ! beat,
    {loop, 200, [], began_not};
response(~"/send") ->
    {send, [], fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        beat(Send)
    end};
response(~"/after_the_end") ->
    {stream, 200, [], fun(Send) ->
        ok = Send(~"all", fin),
        ok = Send(~"more", nofin)
    end};
response(~"/late_after_the_end") ->
    {stream, 200, [], fun(Send) ->
        ok = Send(~"all", fin),
        ok = client_leaves(),
        ok = Send(~"more", nofin)
    end};
response(~"/late_stream") ->
    {send, [], fun(Req) ->
        ok = client_leaves(),
        {ok, _Send} = roadrunner_send:stream(200, [], Req),
        Req
    end};
response(~"/late_inform") ->
    {send, [], fun(Req) ->
        ok = client_leaves(),
        ok = roadrunner_send:inform(103, [], Req),
        Req
    end};
response(~"/late_reply") ->
    {send, [], fun(Req) ->
        ok = client_leaves(),
        ok = roadrunner_send:reply(200, [], ~"all", Req),
        Req
    end};
response(~"/late_loop") ->
    self() ! write_late,
    {loop, 200, [], none};
response(~"/told_loop") ->
    self() ! only_wait,
    {loop, 200, [], none};
response(Path) ->
    {stream, 200, [], fun(Send) ->
        ok = Send(~"first", nofin),
        ?MODULE ! began,
        writes(Path, Send)
    end}.

writes(~"/stream", Send) ->
    beat(Send);
writes(~"/case", Send) ->
    timer:sleep(20),
    case Send(~"beat", nofin) of
        ok -> writes(~"/case", Send)
    end;
writes(~"/cleans_up", Send) ->
    try
        beat(Send)
    after
        Send(~"bye", fin)
    end;
writes(~"/raised", Send) ->
    exit(until_failed(Send));
writes(~"/looks", Send) ->
    until_failed(Send);
writes(~"/fault", Send) ->
    {error, _} = until_failed(Send),
    {ok, _} = file:read_file("/no/such/file/roadrunner").

beat(Send) ->
    ?MODULE ! began,
    timer:sleep(20),
    ok = Send(~"beat", nofin),
    beat(Send).

until_failed(Send) ->
    timer:sleep(20),
    case Send(~"beat", nofin) of
        ok -> until_failed(Send);
        {error, _} = Error -> Error
    end.

%% A handler at work does not see that its client leaves.
client_leaves() ->
    ?MODULE ! {waits, self()},
    receive
        left -> ok
    end.

%% A loop is told that its client is gone, and here writes once more.
handle_info(beat, Push, State) ->
    ok = Push(~"beat"),
    ?MODULE ! began,
    _ = erlang:send_after(20, self(), beat),
    {ok, State};
handle_info(write_late, Push, State) ->
    ok = client_leaves(),
    ok = Push(~"beat"),
    {ok, State};
handle_info(only_wait, _Push, State) ->
    ?MODULE ! {waits, self()},
    {ok, State};
handle_info({roadrunner_disconnect, _}, Push, State) ->
    ok = Push(~"goodbye"),
    {stop, State};
handle_info(_, _Push, State) ->
    {ok, State}.
