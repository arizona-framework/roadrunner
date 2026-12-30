-module(roadrunner_heap_floor_SUITE).
-moduledoc """
The HTTP/1.1 connection's heap floor (`handler_spawn.heap_floor`): after a
request it keeps the heap that request needed as its `min_heap_size`, up
to the cap and never under a least floor once it has served a request,
and drops back to the base before it hibernates, runs a WebSocket
session or starts a stream or loop response. The handler is `roadrunner_heap_floor_handler`.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    floor_rises_after_a_large_request/1,
    floor_rises_to_the_least_after_a_small_request/1,
    floor_stops_at_the_cap/1,
    floor_off/1,
    floor_starts_at_the_spawn_min_heap_size/1,
    floor_off_when_the_cap_is_under_the_spawn_min_heap_size/1,
    floor_off_under_a_max_heap_size/1,
    floor_off_under_a_max_heap_size_map/1,
    floor_off_under_the_default_max_heap_size/1,
    floor_kept_when_the_default_max_heap_size_changes_later/1,
    floor_relearns_every_16_requests/1,
    floor_resets_before_hibernating/1,
    floor_resets_for_a_websocket_session/1,
    floor_resets_for_a_stream_response/1,
    floor_resets_for_a_send_stream/1,
    floor_resets_for_a_loop_response/1,
    floor_goes_along_to_a_new_process/1
]).

-define(H, roadrunner_heap_floor_handler).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        floor_rises_after_a_large_request,
        floor_rises_to_the_least_after_a_small_request,
        floor_stops_at_the_cap,
        floor_off,
        floor_starts_at_the_spawn_min_heap_size,
        floor_off_when_the_cap_is_under_the_spawn_min_heap_size,
        floor_off_under_a_max_heap_size,
        floor_off_under_a_max_heap_size_map,
        floor_off_under_the_default_max_heap_size,
        floor_kept_when_the_default_max_heap_size_changes_later,
        floor_relearns_every_16_requests,
        floor_resets_before_hibernating,
        floor_resets_for_a_websocket_session,
        floor_resets_for_a_stream_response,
        floor_resets_for_a_send_stream,
        floor_resets_for_a_loop_response,
        floor_goes_along_to_a_new_process
    ].

init_per_testcase(Case, Config) ->
    %% The handler can answer with a loop, so each request but a connection's first would
    %% have a process of its own (`roadrunner_fresh_process`).
    Same = fun(Path, State) ->
        #{path => Path, handler => ?H, state => State, fresh_process => false}
    end,
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(listener_opts(Case), #{
            port => 0,
            routes => [
                Same(~"/alloc", {alloc, self()}),
                Same(~"/report", report),
                Same(~"/ws", {ws, self()}),
                Same(~"/stream", stream_min_heap),
                Same(~"/send_stream", send_stream_min_heap),
                Same(~"/loop", {loop, self()}),
                {~"/new/report", ?H, report},
                {~"/new/loop", ?H, {loop, self()}}
            ]
        })
    ),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

listener_opts(floor_stops_at_the_cap) ->
    #{handler_spawn => #{heap_floor => #{max => 1000}}};
listener_opts(floor_off) ->
    #{handler_spawn => #{heap_floor => false}};
listener_opts(floor_starts_at_the_spawn_min_heap_size) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}]}};
listener_opts(floor_off_when_the_cap_is_under_the_spawn_min_heap_size) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}], heap_floor => #{max => 1000}}};
listener_opts(floor_off_under_a_max_heap_size) ->
    #{handler_spawn => #{opts => [{fullsweep_after, 0}, {max_heap_size, 40000}]}};
listener_opts(floor_off_under_a_max_heap_size_map) ->
    #{handler_spawn => #{opts => [{fullsweep_after, 0}, {max_heap_size, #{size => 40000}}]}};
listener_opts(floor_resets_before_hibernating) ->
    #{hibernate_after => 200};
listener_opts(_Case) ->
    #{}.

%% =============================================================================
%% Cases
%% =============================================================================

floor_rises_after_a_large_request(Config) ->
    Sock = connect(Config),
    ?assertEqual(base(), report(Sock)),
    ok = alloc(Sock),
    Floor = report(Sock),
    ?assert(Floor > base()),
    ?assert(Floor =< 46422).

%% A request that needs less than the least floor still raises the floor
%% to it, and relearning keeps it there.
floor_rises_to_the_least_after_a_small_request(Config) ->
    Sock = connect(Config),
    ?assertEqual(base(), report(Sock)),
    Floors = [report(Sock) || _ <- lists:seq(2, 20)],
    ?assertEqual(lists:duplicate(19, least()), Floors).

%% The emulator rounds a `min_heap_size` up to a step of its heap-size
%% ladder, so the cap reads back as that step.
floor_stops_at_the_cap(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    ?assertEqual(rounded(1000), report(Sock)).

floor_off(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    ?assertEqual(base(), report(Sock)).

floor_starts_at_the_spawn_min_heap_size(Config) ->
    Sock = connect(Config),
    ?assertEqual(rounded(2000), report(Sock)),
    ok = alloc(Sock),
    ?assert(report(Sock) > rounded(2000)).

%% A cap no higher than the heap the connection starts with leaves it
%% there.
floor_off_when_the_cap_is_under_the_spawn_min_heap_size(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    ?assertEqual(rounded(2000), report(Sock)).

%% With a `max_heap_size` the floor is off, the least one included: the
%% connection stays at its base.
floor_off_under_a_max_heap_size(Config) ->
    stays_at_the_base(connect(Config)).

floor_off_under_a_max_heap_size_map(Config) ->
    stays_at_the_base(connect(Config)).

%% The emulator's default `max_heap_size` when the connection starts
%% turns its floor off too, for as long as it lives.
floor_off_under_the_default_max_heap_size(Config) ->
    Default = erlang:system_flag(max_heap_size, 40000),
    Sock =
        try
            Started = connect(Config),
            ?assertEqual(base(), report(Started)),
            Started
        after
            erlang:system_flag(max_heap_size, Default)
        end,
    stays_at_the_base(Sock).

%% A default set after the connection started does not reach it: the
%% connection was spawned without a limit and keeps its floor.
floor_kept_when_the_default_max_heap_size_changes_later(Config) ->
    Sock = connect(Config),
    ?assertEqual(base(), report(Sock)),
    Default = erlang:system_flag(max_heap_size, 40000),
    try
        ?assertEqual(least(), report(Sock))
    after
        erlang:system_flag(max_heap_size, Default)
    end.

stays_at_the_base(Sock) ->
    Floors = [report(Sock) || _ <- lists:seq(1, 20)],
    ?assertEqual(lists:duplicate(20, base()), Floors).

%% Every 16th request drops the floor, so the 17th starts at the least
%% floor: a connection whose requests got smaller can give the heap back.
%% Each report reads the floor before its own request is counted.
floor_relearns_every_16_requests(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    Floors = [report(Sock) || _ <- lists:seq(2, 16)],
    ?assert(lists:all(fun(Floor) -> Floor > least() end, Floors)),
    ?assertEqual(least(), report(Sock)),
    ok = alloc(Sock),
    ?assert(report(Sock) > least()).

%% The floor drops back before the connection hibernates, so it sleeps and
%% wakes small, and the next requests raise it again.
floor_resets_before_hibernating(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    Conn = conn_pid(),
    1 = erlang:trace(Conn, true, [running]),
    receive
        {trace, Conn, out, {erlang, hibernate, 3}} -> ok
    after 5000 -> ct:fail(not_hibernated)
    end,
    _ = erlang:trace(Conn, false, [running]),
    ?assertEqual({min_heap_size, base()}, process_info(Conn, min_heap_size)),
    ?assertEqual(base(), report(Sock)).

%% A WebSocket session sizes its own heap: the upgrade drops the floor the
%% requests before it raised.
floor_resets_for_a_websocket_session(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    ?assert(report(Sock) > base()),
    ok = gen_tcp:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    receive
        {ws_min_heap_size, Words} -> ?assertEqual(base(), Words)
    after 5000 -> ct:fail(no_session)
    end.

%% A stream can run for long, so it drops the floor the requests before
%% it raised rather than hold that heap for its whole life.
floor_resets_for_a_stream_response(Config) ->
    stream_resets_the_floor(Config, ~"/stream").

%% The same for a stream a `{send, ...}` fun starts.
floor_resets_for_a_send_stream(Config) ->
    stream_resets_the_floor(Config, ~"/send_stream").

stream_resets_the_floor(Config, Path) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    ?assert(report(Sock) > base()),
    ?assertEqual(base(), chunked_body(Sock, Path)).

%% So does a loop response, which lives as long as its handler keeps it.
floor_resets_for_a_loop_response(Config) ->
    {Before, Conn} = loop_after_alloc(Config, ~"/loop"),
    ?assertEqual(Before, Conn),
    ?assertEqual({min_heap_size, base()}, process_info(Conn, min_heap_size)).

%% The connection keeps what it has learned, and drops it for a loop there too.
floor_goes_along_to_a_new_process(Config) ->
    Sock = connect(Config),
    ok = alloc(Sock),
    Floor = report(Sock),
    ?assert(Floor > least()),
    ?assertEqual(Floor, binary_to_integer(get(Sock, ~"/new/report"))),
    ok = gen_tcp:close(Sock),
    {Before, Conn} = loop_after_alloc(Config, ~"/new/loop"),
    ?assertNotEqual(Before, Conn),
    ?assertEqual({min_heap_size, base()}, process_info(Conn, min_heap_size)).

loop_after_alloc(Config, Loop) ->
    ok = forget_conn_pids(),
    Sock = connect(Config),
    ok = alloc(Sock),
    Before = conn_pid(),
    ?assert(report(Sock) > base()),
    ok = gen_tcp:send(Sock, [~"GET ", Loop, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
    Conn = conn_pid(),
    ok = read_head(Sock, <<>>),
    {Before, Conn}.

%% =============================================================================
%% Helpers
%% =============================================================================

base() ->
    element(2, erlang:system_info(min_heap_size)).

%% The least floor of a connection that has served a request.
least() ->
    rounded(2586).

%% `Words` as the emulator stores a `min_heap_size`: rounded up to a step of
%% its heap-size ladder.
rounded(Words) ->
    Self = self(),
    _ = spawn_opt(
        fun() -> Self ! {rounded, process_info(self(), min_heap_size)} end,
        [{min_heap_size, Words}]
    ),
    receive
        {rounded, {min_heap_size, Rounded}} -> Rounded
    end.

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

alloc(Sock) ->
    ~"20000" = get(Sock, ~"/alloc"),
    ok.

report(Sock) ->
    binary_to_integer(get(Sock, ~"/report")).

forget_conn_pids() ->
    receive
        {conn, _} -> forget_conn_pids()
    after 0 -> ok
    end.

conn_pid() ->
    receive
        {conn, Pid} -> Pid
    after 5000 -> ct:fail(no_conn_pid)
    end.

%% The body of a chunked response to a GET, one integer.
chunked_body(Sock, Path) ->
    ok = gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
    read_chunked(Sock, <<>>).

read_chunked(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [_Head, Rest] ->
            case binary:split(Rest, ~"\r\n0\r\n\r\n") of
                [Chunk, _] ->
                    [_Size, Body] = binary:split(Chunk, ~"\r\n"),
                    binary_to_integer(Body);
                [_] ->
                    read_more_chunked(Sock, Acc)
            end;
        [_] ->
            read_more_chunked(Sock, Acc)
    end.

read_more_chunked(Sock, Acc) ->
    {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
    read_chunked(Sock, <<Acc/binary, Data/binary>>).

%% Read a response's head and nothing more.
read_head(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [_Head, _Rest] ->
            ok;
        [_] ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            read_head(Sock, <<Acc/binary, Data/binary>>)
    end.

%% One keep-alive GET on the socket; returns the body.
get(Sock, Path) ->
    ok = gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
    read_response(Sock, <<>>).

read_response(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Rest] ->
            read_body(Sock, Rest, content_length(Head));
        [_] ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            read_response(Sock, <<Acc/binary, Data/binary>>)
    end.

content_length(Head) ->
    {match, [Len]} = re:run(Head, ~"(?i)content-length: (\\d+)", [{capture, all_but_first, binary}]),
    binary_to_integer(Len).

read_body(_Sock, Body, Len) when byte_size(Body) >= Len ->
    <<Exact:Len/binary, _/binary>> = Body,
    Exact;
read_body(Sock, Body, Len) ->
    {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
    read_body(Sock, <<Body/binary, Data/binary>>, Len).
