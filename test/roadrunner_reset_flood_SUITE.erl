-module(roadrunner_reset_flood_SUITE).
-moduledoc """
A handler whose HTTP/2 stream is reset runs on, and counts toward
`max_concurrent_streams` and `max_concurrent_requests` until it ends. So a
client that opens and resets streams in a loop (the rapid reset attack,
CVE-2023-44487), or drops its connection and opens another, cannot run more
handlers at once than those limits, while one that cancels a few requests is
served on.
""".
-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, end_per_testcase/2]).
-export([
    resets_run_no_more_handlers_than_the_stream_limit/1,
    resets_far_past_the_limit_end_the_connection/1,
    resets_run_no_more_handlers_than_the_request_limit/1,
    reconnecting_runs_no_more_handlers_than_the_request_limit/1,
    a_client_that_cancels_a_few_is_served_on/1,
    reset_after_the_answer_takes_no_place/1
]).

-define(LISTENER, reset_flood_test).
-define(HANDLER, roadrunner_held_handler).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        resets_run_no_more_handlers_than_the_stream_limit,
        resets_far_past_the_limit_end_the_connection,
        resets_run_no_more_handlers_than_the_request_limit,
        reconnecting_runs_no_more_handlers_than_the_request_limit,
        a_client_that_cancels_a_few_is_served_on,
        reset_after_the_answer_takes_no_place
    ].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?LISTENER).

resets_run_no_more_handlers_than_the_stream_limit(_Config) ->
    %% Ten streams, four more than the limit, each reset at once: the first six
    %% run, and the others are refused while those do.
    Conn = connect(start(#{max_concurrent_streams => 6}, #{})),
    Ids = [1, 3, 5, 7, 9, 11, 13, 15, 17, 19],
    ok = send(Conn, [[request(Id), reset(Id)] || Id <- Ids]),
    Workers = started(6),
    ?assertEqual([13, 15, 17, 19], refused(Conn, 4)),
    ok = none_started(Conn),
    %% Each that ends lets one more in.
    [First | Rest] = Workers,
    ok = finish(First),
    ok = send_until_started(Conn, 21),
    [ok = finish(Worker) || Worker <- Rest].

resets_far_past_the_limit_end_the_connection(_Config) ->
    %% The limit's worth of handlers, as many refusals, and one more:
    %% GOAWAY(ENHANCE_YOUR_CALM).
    Conn = connect(start(#{max_concurrent_streams => 3}, #{})),
    ok = send(Conn, [[request(Id), reset(Id)] || Id <- [1, 3, 5, 7, 9, 11, 13]]),
    Workers = started(3),
    ?assertEqual([7, 9, 11], refused(Conn, 3)),
    {goaway, _LastId, enhance_your_calm, _Debug} = next_frame(Conn),
    ?assertEqual({error, closed}, gen_tcp:recv(Conn, 0, 5000)),
    [ok = finish(Worker) || Worker <- Workers].

resets_run_no_more_handlers_than_the_request_limit(_Config) ->
    Conn = connect(start(#{}, #{max_concurrent_requests => 3})),
    ok = send(Conn, [[request(Id), reset(Id)] || Id <- [1, 3, 5, 7, 9]]),
    Workers = started(3),
    ?assertEqual([7, 9], refused(Conn, 2)),
    ok = none_started(Conn),
    [ok = finish(Worker) || Worker <- Workers],
    ok = send_until_started(Conn, 11).

reconnecting_runs_no_more_handlers_than_the_request_limit(_Config) ->
    %% The handlers of a connection that is gone keep their slots.
    Port = start(#{}, #{max_concurrent_requests => 2}),
    Conn1 = connect(Port),
    ok = send(Conn1, [request(1), request(3)]),
    [Worker1, Worker2] = started(2),
    ok = gen_tcp:close(Conn1),
    ok = await_active(0),
    Conn2 = connect(Port),
    ok = send(Conn2, [request(1), request(3)]),
    ?assertEqual([1, 3], refused(Conn2, 2)),
    ok = none_started(Conn2),
    %% The second one ends first: each slot comes back with its own worker.
    ok = finish(Worker2),
    ok = send_until_started(Conn2, 5),
    ok = finish(Worker1).

a_client_that_cancels_a_few_is_served_on(_Config) ->
    %% Two of four cancelled while their handlers run: the other two are
    %% answered, the cancelled ones' places are free once their handlers
    %% end, and the connection goes on.
    Conn = connect(start(#{max_concurrent_streams => 4}, #{})),
    ok = send(Conn, [request(Id) || Id <- [1, 3, 5, 7]]),
    Workers = started(4),
    ok = send(Conn, [reset(1), reset(3)]),
    %% The server has seen both before their handlers end.
    ok = none_started(Conn),
    [ok = finish(Worker) || Worker <- Workers],
    ?assertEqual([5, 7], answered(Conn, 2)),
    ok = send(Conn, [request(Id) || Id <- [9, 11, 13, 15]]),
    [ok = finish(Worker) || Worker <- started(4)],
    ?assertEqual([9, 11, 13, 15], answered(Conn, 4)).

reset_after_the_answer_takes_no_place(_Config) ->
    %% The answer is out and the stream over, though its handler works on: a
    %% late reset changes nothing, and the one place is free for the next.
    Conn = connect(start(#{max_concurrent_streams => 1}, #{})),
    ok = send(Conn, answers_first(1)),
    [First] = started(1),
    ?assertEqual([1], answered(Conn, 1)),
    ok = send(Conn, reset(1)),
    ok = none_started(Conn),
    ok = send(Conn, request(3)),
    [Second] = started(1),
    ok = finish(First),
    ok = none_started(Conn),
    ok = finish(Second),
    ?assertEqual([3], answered(Conn, 1)).

%% --- helpers ---

start(Http2, Extra) ->
    {ok, _} = roadrunner_listener:start_link(?LISTENER, Extra#{
        port => 0,
        protocols => [{http2, Http2}],
        routes => [
            #{path => Path, handler => ?HANDLER, state => self()}
         || Path <- [~"/", ~"/answers-first"]
        ]
    }),
    roadrunner_listener:port(?LISTENER).

%% A connection past its handshake: the server's SETTINGS is acknowledged,
%% and the acknowledgement of ours read.
connect(Port) ->
    {ok, Conn} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}]),
    ok = send(Conn, [~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", frame({settings, 0, []})]),
    ok = await_settings_ack(Conn),
    Conn.

await_settings_ack(Conn) ->
    case next_frame(Conn) of
        {settings, 1, _} ->
            ok;
        {settings, 0, _} ->
            ok = send(Conn, frame({settings, 1, []})),
            await_settings_ack(Conn);
        {window_update, 0, _} ->
            await_settings_ack(Conn)
    end.

send(Conn, Data) ->
    gen_tcp:send(Conn, Data).

%% Static table fields only, so every request is the same bytes.
request(StreamId) ->
    frame({headers, StreamId, 16#05, undefined, <<16#82, 16#84, 16#86, 16#41, 1, "x">>}).

%% The path as a literal without indexing: `:path` is entry 4.
answers_first(StreamId) ->
    Path = ~"/answers-first",
    Block = <<16#82, 16#04, (byte_size(Path)), Path/binary, 16#86, 16#41, 1, "x">>,
    frame({headers, StreamId, 16#05, undefined, Block}).

reset(StreamId) ->
    frame({rst_stream, StreamId, cancel}).

frame(Frame) ->
    roadrunner_http2_frame:encode(Frame).

next_frame(Conn) ->
    {ok, <<Size:24, _/binary>> = Head} = gen_tcp:recv(Conn, 9, 5000),
    Payload =
        case Size of
            0 -> <<>>;
            _ -> element(2, {ok, _} = gen_tcp:recv(Conn, Size, 5000))
        end,
    {ok, Frame, <<>>} = roadrunner_http2_frame:parse(<<Head/binary, Payload/binary>>, 16384),
    Frame.

refused(_Conn, 0) ->
    [];
refused(Conn, N) ->
    {rst_stream, StreamId, refused_stream} = next_frame(Conn),
    [StreamId | refused(Conn, N - 1)].

%% The streams of the next `N` whole answers, in id order.
answered(Conn, N) ->
    lists:sort(answers(Conn, N)).

answers(_Conn, 0) ->
    [];
answers(Conn, N) ->
    case next_frame(Conn) of
        {data, StreamId, 1, ~"done", _} -> [StreamId | answers(Conn, N - 1)];
        {headers, _, _, _, _} -> answers(Conn, N)
    end.

%% The processes of `N` handlers that run.
started(0) ->
    [];
started(N) ->
    receive
        {?HANDLER, Worker} -> [Worker | started(N - 1)]
    end.

%% The connection has dealt with everything sent before, and no other
%% handler runs. Frames of answers are not expected here.
none_started(Conn) ->
    ok = send(Conn, frame({ping, 0, <<1:64>>})),
    {ping, 1, _} = next_frame(Conn),
    receive
        {?HANDLER, _Worker} -> ct:fail(one_more_started)
    after 100 -> ok
    end.

finish(Worker) ->
    Ref = monitor(process, Worker),
    Worker ! go_on,
    receive
        {'DOWN', Ref, process, Worker, _Reason} -> ok
    end.

%% The place of a handler that ended is free once the server has seen it
%% end, so a request refused before then is sent again.
send_until_started(Conn, StreamId) ->
    ok = send(Conn, request(StreamId)),
    receive
        {?HANDLER, Worker} ->
            finish(Worker)
    after 50 ->
        send_until_started(Conn, StreamId + 2)
    end.

await_active(Want) ->
    case roadrunner_listener:info(?LISTENER) of
        #{active_clients := Want} ->
            ok;
        #{} ->
            receive
            after 10 -> await_active(Want)
            end
    end.
