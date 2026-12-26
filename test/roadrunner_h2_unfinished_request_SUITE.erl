-module(roadrunner_h2_unfinished_request_SUITE).
-moduledoc """
HTTP/2 requests the client leaves unfinished: a body the connection buffers
has as long to arrive as HTTP/1.1 gives one, and so does a header block,
whatever else the client sends meanwhile. The opening of the connection has
one deadline for all of its reads. Over real connections.
""".
-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, end_per_testcase/2]).
-export([
    unfinished_body_is_answered_408/1,
    later_body_keeps_its_own_deadline/1,
    finished_body_outlives_the_deadline/1,
    unfinished_header_block_ends_the_connection/1,
    unfinished_trailers_end_the_connection/1,
    slow_opening_shares_one_deadline/1
]).

-define(LISTENER, h2_unfinished_test).
-define(HANDLER, roadrunner_held_handler).
-define(END_STREAM, 16#01).
-define(END_HEADERS, 16#04).

suite() ->
    [{timetrap, {seconds, 20}}].

all() ->
    [
        unfinished_body_is_answered_408,
        later_body_keeps_its_own_deadline,
        finished_body_outlives_the_deadline,
        unfinished_header_block_ends_the_connection,
        unfinished_trailers_end_the_connection,
        slow_opening_shares_one_deadline
    ].

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase({roadrunner_conn_loop_http2, handshake_timeout}),
    ok = roadrunner_listener:stop(?LISTENER).

%% Both timeouts are at their least in these cases, so a request has 1 s.

unfinished_body_is_answered_408(_Config) ->
    %% PINGs and a byte of the body now and then keep the connection busy;
    %% the request is refused all the same, and the next one is served.
    Conn = connect(start()),
    ok = send(Conn, post(1)),
    ?assertEqual(
        [{headers, 1}, {data, 1, ~"Request Timeout"}, {rst_stream, 1, no_error}],
        busy_until_reset(Conn, fun() -> data(1, 0, ~"x") end)
    ),
    ok = served(Conn, 3).

later_body_keeps_its_own_deadline(_Config) ->
    %% One timer checks every stream: a body that began later is not refused
    %% with the first, but at its own time.
    Conn = connect(start()),
    ok = send(Conn, post(1)),
    Began = now_ms(),
    ok = wait(300),
    ok = send(Conn, post(3)),
    [{headers, 1}, {data, 1, _}, {rst_stream, 1, no_error}] = busy_until_reset(Conn, fun ping/0),
    [{headers, 3}, {data, 3, _}, {rst_stream, 3, no_error}] = busy_until_reset(Conn, fun ping/0),
    ?assert(now_ms() - Began >= 1300).

finished_body_outlives_the_deadline(_Config) ->
    %% The body came in time; its handler takes longer than the deadline.
    Conn = connect(start()),
    ok = send(Conn, [post(1), data(1, ?END_STREAM, ~"x")]),
    Worker = started(),
    ok = wait(1200),
    Worker ! go_on,
    ?assertEqual([{headers, 1}, {data, 1, ~"done"}], frames(Conn, 2)).

unfinished_header_block_ends_the_connection(_Config) ->
    %% One byte of the block at a time: nothing else may come before its end
    %% (RFC 9113 §6.10).
    Conn = connect(start()),
    ok = send(Conn, frame({headers, 1, ?END_STREAM, undefined, <<16#82>>})),
    ?assertEqual({goaway, enhance_your_calm}, drip_until_goaway(Conn, 1)).

unfinished_trailers_end_the_connection(_Config) ->
    %% The block after a body is timed as well.
    Conn = connect(start()),
    ok = send(Conn, [
        post(1), data(1, 0, ~"x"), frame({headers, 1, ?END_STREAM, undefined, <<16#82>>})
    ]),
    ?assertEqual({goaway, enhance_your_calm}, drip_until_goaway(Conn, 1)).

slow_opening_shares_one_deadline(_Config) ->
    %% Each byte of the preface comes well inside the timeout; all of them
    %% together do not.
    ok = persistent_term:put({roadrunner_conn_loop_http2, handshake_timeout}, 500),
    {ok, Conn} = tcp(start()),
    ?assertMatch(
        {closed, Left} when Left > 0, trickle(Conn, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", 100)
    ).

%% --- helpers ---

start() ->
    {ok, _} = roadrunner_listener:start_link(?LISTENER, #{
        port => 0,
        protocols => [http2],
        request_timeout => 0,
        keep_alive_timeout => 0,
        routes => [#{path => ~"/", handler => ?HANDLER, state => self()}]
    }),
    roadrunner_listener:port(?LISTENER).

tcp(Port) ->
    gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}]).

connect(Port) ->
    {ok, Conn} = tcp(Port),
    ok = send(Conn, [~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", frame({settings, 0, []})]),
    ok = await_settings_ack(Conn),
    Conn.

await_settings_ack(Conn) ->
    case next_frame(Conn) of
        {settings, 1, _} -> ok;
        _ -> await_settings_ack(Conn)
    end.

send(Conn, Data) ->
    gen_tcp:send(Conn, Data).

%% The headers of a POST whose body is still to come.
post(StreamId) ->
    frame({headers, StreamId, ?END_HEADERS, undefined, <<16#83, 16#84, 16#86, 16#41, 1, "x">>}).

data(StreamId, Flags, Bytes) ->
    frame({data, StreamId, Flags, Bytes}).

ping() ->
    frame({ping, 0, <<1:64>>}).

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

%% The next `N` frames of answers.
frames(_Conn, 0) ->
    [];
frames(Conn, N) ->
    case brief(next_frame(Conn)) of
        other -> frames(Conn, N);
        Frame -> [Frame | frames(Conn, N - 1)]
    end.

brief({headers, StreamId, _, _, _}) -> {headers, StreamId};
brief({data, StreamId, _, Bytes, _}) -> {data, StreamId, Bytes};
%% DATA that crossed a stream's reset on its way.
brief({rst_stream, _, stream_closed}) -> other;
brief({rst_stream, StreamId, Code}) -> {rst_stream, StreamId, Code};
brief({goaway, _, Code, _}) -> {goaway, Code};
brief(_) -> other.

%% The answers up to a stream's reset, the client sending what `More` gives
%% and a PING every 50 ms, and reading up to the PING's answer.
busy_until_reset(Conn, More) ->
    ok = send(Conn, [More(), ping()]),
    case until_pong(Conn) of
        [] ->
            ok = wait(50),
            busy_until_reset(Conn, More);
        Frames ->
            Frames
    end.

until_pong(Conn) ->
    case next_frame(Conn) of
        {ping, 1, _} ->
            [];
        Frame ->
            case brief(Frame) of
                other -> until_pong(Conn);
                Brief -> [Brief | until_pong(Conn)]
            end
    end.

%% One more byte of the block every 50 ms, a valid one, until the GOAWAY.
drip_until_goaway(Conn, StreamId) ->
    case gen_tcp:recv(Conn, 9, 50) of
        {error, timeout} ->
            _ = send(Conn, frame({continuation, StreamId, 0, <<16#84>>})),
            drip_until_goaway(Conn, StreamId);
        {ok, <<Size:24, _/binary>> = Head} ->
            {ok, Payload} = gen_tcp:recv(Conn, Size, 5000),
            {ok, Frame, <<>>} =
                roadrunner_http2_frame:parse(<<Head/binary, Payload/binary>>, 16384),
            case brief(Frame) of
                other -> drip_until_goaway(Conn, StreamId);
                Brief -> Brief
            end
    end.

served(Conn, StreamId) ->
    ok = send(Conn, [post(StreamId), data(StreamId, ?END_STREAM, ~"x")]),
    started() ! go_on,
    ?assertEqual([{headers, StreamId}, {data, StreamId, ~"done"}], frames(Conn, 2)).

started() ->
    receive
        {?HANDLER, Worker} -> Worker
    end.

%% Send `Bytes` one at a time, `Gap` ms apart, until the server closes the
%% connection (`{closed, BytesNotSent}`) or every byte is out.
trickle(_Conn, <<>>, _Gap) ->
    all_sent;
trickle(Conn, <<Byte, Rest/binary>>, Gap) ->
    case send(Conn, <<Byte>>) of
        ok ->
            ok = wait(Gap),
            trickle(Conn, Rest, Gap);
        {error, _Closed} ->
            {closed, byte_size(Rest) + 1}
    end.

wait(Ms) ->
    receive
    after Ms -> ok
    end.

now_ms() ->
    erlang:monotonic_time(millisecond).
