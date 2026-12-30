-module(roadrunner_h2_unfinished_request_SUITE).
-moduledoc """
HTTP/2 requests the client leaves unfinished, with `auto` body buffering:
a body has as long to arrive as HTTP/1.1 gives one, whatever else the
client sends meanwhile, and so does a header block. A request takes its
slot of `max_concurrent_requests` before its body is read, and gives it
back exactly once, however it ends.

Drives the conn through the `{fake, Pid}` transport, as
`roadrunner_h2_send_stall_SUITE` does.
""".
-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    unfinished_body_is_answered_408/1,
    finished_body_outlives_the_deadline_check/1,
    later_body_keeps_its_own_deadline/1,
    unfinished_header_block_closes_the_connection/1,
    body_takes_its_slot_before_it_is_read/1,
    shed_request_is_answered_before_its_body/1,
    refused_request_is_not_asked_for_its_body/1,
    abandoned_body_gives_its_slot_back/1,
    connection_close_gives_the_slots_back/1,
    queued_request_takes_its_slot_once_read/1,
    rate_is_charged_before_the_slot/1,
    request_is_charged_once/1,
    unanswered_request_holds_no_slot/1,
    unanswered_request_with_its_body_gets_one_answer/1,
    connect_is_answered_at_its_headers/1
]).

-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
-define(END_STREAM, 16#01).
-define(END_HEADERS, 16#04).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        unfinished_body_is_answered_408,
        finished_body_outlives_the_deadline_check,
        later_body_keeps_its_own_deadline,
        unfinished_header_block_closes_the_connection,
        body_takes_its_slot_before_it_is_read,
        shed_request_is_answered_before_its_body,
        refused_request_is_not_asked_for_its_body,
        abandoned_body_gives_its_slot_back,
        connection_close_gives_the_slots_back,
        queued_request_takes_its_slot_once_read,
        rate_is_charged_before_the_slot,
        request_is_charged_once,
        unanswered_request_holds_no_slot,
        unanswered_request_with_its_body_gets_one_answer,
        connect_is_answered_at_its_headers
    ].

init_per_testcase(_Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase({roadrunner_routes, ?MODULE}),
    ok.

%% =============================================================================
%% Cases
%% =============================================================================

unfinished_body_is_answered_408(_Config) ->
    %% Both timeouts at their least, so the body has 1 s. The client keeps
    %% the connection busy with PINGs, and its request is answered 408 and
    %% reset all the same, giving its slot back; the connection serves on.
    Inflight = counters:new(1, []),
    Conn = start_conn(#{
        request_timeout => 0,
        keep_alive_timeout => 0,
        max_concurrent_requests => 1,
        inflight_counter => Inflight
    }),
    post(Conn, 1, ~"/slow", []),
    data(Conn, 1, 0, ~"some"),
    ?assertMatch([{answer, 1, ~"408"}, {rst, 1, no_error}], ping_until_reset(Conn, 50)),
    ?assertEqual(0, counters:get(Inflight, 1)),
    %% What the client sent before it saw the reset is dropped, and its
    %% window given back.
    data(Conn, 1, ?END_STREAM, ~"rest"),
    [window_update] = answer(),
    ping_pong(Conn),
    post(Conn, 3, ~"/next", []),
    data(Conn, 3, ?END_STREAM, ~"x"),
    ~"/next" = handled(),
    stop(Conn).

finished_body_outlives_the_deadline_check(_Config) ->
    %% The check set for a body that came in time finds a handler at work
    %% and leaves it alone.
    Conn = start_conn(#{request_timeout => 0, keep_alive_timeout => 0}),
    1 = erlang:trace(Conn, true, ['receive']),
    %% In one read, so the body is whole however busy the machine is.
    serve_all(Conn, [post_frame(1, ~"/hold", []), {data, 1, ?END_STREAM, ~"x"}]),
    Worker = holding(),
    ok = check_ran(Conn),
    Worker ! release,
    [{headers, 1, ~"200"}, {data, 1}] = answer(),
    stop(Conn).

later_body_keeps_its_own_deadline(_Config) ->
    %% One check serves every stream: when it runs for the first body, a
    %% body that began later still has time left, and is refused at its own.
    Conn = start_conn(#{request_timeout => 0, keep_alive_timeout => 0}),
    post(Conn, 1, ~"/slow", []),
    spin(300),
    post(Conn, 3, ~"/slow", []),
    ?assertMatch([{answer, 1, _}, {rst, 1, _}], ping_until_reset(Conn, 50)),
    ?assertMatch([{answer, 3, _}, {rst, 3, _}], ping_until_reset(Conn, 50)),
    stop(Conn).

unfinished_header_block_closes_the_connection(_Config) ->
    %% A header block sent a byte at a time holds up the whole connection,
    %% as nothing else may come before it ends (RFC 9113 §6.10).
    Conn = start_conn(#{request_timeout => 0, keep_alive_timeout => 0}),
    Ref = monitor(process, Conn),
    serve(Conn, {headers, 1, 0, undefined, <<16#82>>}),
    ok = continue_until_closed(Conn, Ref, 50),
    {goaway, enhance_your_calm} = lists:last(sent()).

body_takes_its_slot_before_it_is_read(_Config) ->
    Inflight = counters:new(1, []),
    Conn = start_conn(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    post(Conn, 1, ~"/hold", []),
    ping_pong(Conn),
    ?assertEqual(1, counters:get(Inflight, 1)),
    post(Conn, 3, ~"/over", []),
    ?assertEqual([{rst, 3, refused_stream}], frames(1)),
    %% The handler runs on the slot its request already holds.
    data(Conn, 1, ?END_STREAM, ~"x"),
    Worker = holding(),
    ?assertEqual(1, counters:get(Inflight, 1)),
    Worker ! release,
    [{headers, 1, ~"200"}, {data, 1}] = frames(2),
    ok = wait_inflight(Inflight, 0),
    stop(Conn).

shed_request_is_answered_before_its_body(_Config) ->
    Conn = start_conn(#{
        max_concurrent_requests => 1,
        inflight_counter => counters:new(1, []),
        overload => {shed, 7}
    }),
    post(Conn, 1, ~"/slow", []),
    post(Conn, 3, ~"/over", []),
    ?assertEqual([{answer, 3, ~"503"}, {rst, 3, no_error}], [
        F
     || F <- frames(2), element(1, F) =/= data
    ]),
    stop(Conn).

refused_request_is_not_asked_for_its_body(_Config) ->
    %% `Expect: 100-continue`: the 100 goes to the request that has a slot,
    %% and one over the ceiling is refused without it.
    Conn = start_conn(#{max_concurrent_requests => 1, inflight_counter => counters:new(1, [])}),
    post(Conn, 1, ~"/slow", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{headers, 1, ~"100"}], frames(1)),
    post(Conn, 3, ~"/over", [{~"expect", ~"100-continue"}]),
    ?assertEqual([{rst, 3, refused_stream}], frames(1)),
    stop(Conn).

abandoned_body_gives_its_slot_back(_Config) ->
    %% Reset by the client, or malformed (more DATA than it declared): the
    %% slot is free again, once.
    Inflight = counters:new(1, []),
    Conn = start_conn(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    post(Conn, 1, ~"/slow", []),
    serve(Conn, {rst_stream, 1, cancel}),
    ping_pong(Conn),
    ?assertEqual(0, counters:get(Inflight, 1)),
    post(Conn, 3, ~"/slow", [{~"content-length", ~"1"}]),
    data(Conn, 3, ?END_STREAM, ~"four"),
    ?assertEqual([{rst, 3, protocol_error}], frames(1)),
    ping_pong(Conn),
    ?assertEqual(0, counters:get(Inflight, 1)),
    stop(Conn).

connection_close_gives_the_slots_back(_Config) ->
    Inflight = counters:new(1, []),
    Conn = start_conn(#{max_concurrent_requests => 2, inflight_counter => Inflight}),
    post(Conn, 1, ~"/slow", []),
    post(Conn, 3, ~"/slow", []),
    ping_pong(Conn),
    ?assertEqual(2, counters:get(Inflight, 1)),
    stop(Conn),
    ?assertEqual(0, counters:get(Inflight, 1)).

queued_request_takes_its_slot_once_read(_Config) ->
    %% In queue mode a request waits for its slot with its body in hand, so
    %% one still arriving holds none.
    Inflight = counters:new(1, []),
    Fields = roadrunner_test_proto_opts:with_slot_keeper(#{
        max_concurrent_requests => 1, inflight_counter => Inflight
    }),
    #{slot_keeper := Queue} = Fields,
    Conn = start_conn(Fields#{
        overload => {queue, Queue, roadrunner_overload_queue:waiters_ref(Queue), 5000, 1}
    }),
    post(Conn, 1, ~"/hold", []),
    ping_pong(Conn),
    ?assertEqual(0, counters:get(Inflight, 1)),
    data(Conn, 1, ?END_STREAM, ~"x"),
    Worker = holding(),
    ?assertEqual(1, counters:get(Inflight, 1)),
    Worker ! release,
    [{headers, 1, ~"200"}, {data, 1}] = frames(2),
    ok = wait_inflight(Inflight, 0),
    stop(Conn).

rate_is_charged_before_the_slot(_Config) ->
    %% One request in the bucket. The second is refused 429 at its headers
    %% and never holds a slot, and the first stays charged though the
    %% client gave it up.
    Inflight = counters:new(1, []),
    Conn = start_conn(#{
        max_concurrent_requests => 2, inflight_counter => Inflight, rate_limit => rate_limit(1)
    }),
    post(Conn, 1, ~"/slow", []),
    post(Conn, 3, ~"/slow", []),
    ?assertEqual([{answer, 3, ~"429"}, {rst, 3, no_error}], frames(2)),
    ?assertEqual(1, counters:get(Inflight, 1)),
    serve(Conn, {rst_stream, 1, cancel}),
    post(Conn, 5, ~"/slow", []),
    ?assertEqual([{answer, 5, ~"429"}, {rst, 5, no_error}], frames(2)),
    ?assertEqual(0, counters:get(Inflight, 1)),
    stop(Conn).

request_is_charged_once(_Config) ->
    %% Two in the bucket: a request with a body takes one, not another as
    %% its body ends.
    Conn = start_conn(#{rate_limit => rate_limit(2)}),
    post(Conn, 1, ~"/one", []),
    data(Conn, 1, ?END_STREAM, ~"x"),
    ~"/one" = handled(),
    [{headers, 1, ~"200"}, {data, 1}] = frames(2),
    post(Conn, 3, ~"/two", []),
    data(Conn, 3, ?END_STREAM, ~"x"),
    ~"/two" = handled(),
    [{headers, 3, ~"200"}, {data, 3}] = frames(2),
    post(Conn, 5, ~"/three", []),
    ?assertEqual([{answer, 5, ~"429"}, {rst, 5, no_error}], frames(2)),
    stop(Conn).

unanswered_request_holds_no_slot(_Config) ->
    %% No route takes it: the 404 goes out with the body still to come,
    %% which the client is told not to send.
    Inflight = counters:new(1, []),
    Conn = start_routed_conn(#{max_concurrent_requests => 1, inflight_counter => Inflight}),
    post(Conn, 1, ~"/nowhere", []),
    ?assertEqual([{answer, 1, ~"404"}, {rst, 1, no_error}], frames(2)),
    ok = wait_inflight(Inflight, 0),
    %% Sent before the reset was seen: dropped, its window given back.
    data(Conn, 1, ?END_STREAM, ~"late"),
    ?assertEqual([window_update], frames(1)),
    ping_pong(Conn),
    stop(Conn).

unanswered_request_with_its_body_gets_one_answer(_Config) ->
    %% The body, with or without trailers, comes in with the headers: it is
    %% dropped, and the stream ends with the 404 alone.
    Conn = start_routed_conn(#{
        max_concurrent_requests => 1, inflight_counter => counters:new(1, [])
    }),
    serve_all(Conn, [post_frame(1, ~"/nowhere", []), {data, 1, ?END_STREAM, ~"x"}]),
    ?assertEqual([{answer, 1, ~"404"}], frames(1)),
    ping_pong(Conn),
    {Trailers, _} = roadrunner_http2_hpack:encode(
        [{~"x-sum", ~"1"}], roadrunner_http2_hpack:new_encoder(0)
    ),
    serve_all(Conn, [
        post_frame(3, ~"/nowhere", []),
        {data, 3, 0, ~"x"},
        {headers, 3, ?END_HEADERS bor ?END_STREAM, undefined, Trailers}
    ]),
    ?assertEqual([{answer, 3, ~"404"}], frames(1)),
    ping_pong(Conn),
    stop(Conn).

connect_is_answered_at_its_headers(_Config) ->
    %% A CONNECT leaves its stream open for the tunnel: the 501 does not
    %% wait for an end that never comes.
    Conn = start_conn(#{}),
    {Block, _} = roadrunner_http2_hpack:encode(
        [{~":method", ~"CONNECT"}, {~":authority", ~"localhost:443"}],
        roadrunner_http2_hpack:new_encoder(0)
    ),
    serve(Conn, {headers, 1, ?END_HEADERS, undefined, Block}),
    ?assertEqual([{answer, 1, ~"501"}, {rst, 1, no_error}], frames(2)),
    stop(Conn).

%% =============================================================================
%% Helpers
%% =============================================================================

%% A conn past its handshake (with no HPACK table, so each response decodes
%% on its own), whose handler tells this process about each
%% request and, for `/hold`, waits to be released.
start_conn(Extra) ->
    Self = self(),
    Counter = counters:new(1, []),
    ok = counters:add(Counter, 1, 1),
    Handle = fun(#{target := Target} = Req) ->
        case Target of
            ~"/hold" ->
                Self ! {holding, self()},
                receive
                    release -> ok
                end;
            _ ->
                Self ! {handled, Target}
        end,
        {roadrunner_resp:text(200, ~"ok"), Req}
    end,
    Fields =
        case Extra of
            #{slot_keeper := _} -> Extra;
            #{} -> roadrunner_test_proto_opts:with_slot_keeper(Extra)
        end,
    ProtoOpts = roadrunner_test_proto_opts:new(
        maps:merge(
            #{
                max_concurrent_requests => infinity,
                client_counter => Counter,
                throttled_counter => atomics:new(1, [{signed, false}]),
                rate_limited_counter => atomics:new(1, [{signed, false}]),
                listener_name => ?MODULE,
                dispatch => {handler, ?MODULE, Handle, undefined},
                middlewares => [],
                handler_spawn_opts => [],
                http2_conn_window => 65535,
                http2_stream_window => 65535
            },
            Fields
        )
    ),
    Conn = spawn(fun() ->
        roadrunner_conn_loop_http2:enter(
            {fake, Self},
            ProtoOpts,
            ?MODULE,
            {{127, 0, 0, 1}, 40000},
            {erlang:monotonic_time(), ?MODULE, undefined},
            iolist_to_binary([?PREFACE, roadrunner_http2_frame:encode({settings, 0, [{1, 0}]})])
        )
    end),
    %% Our SETTINGS, then the ACK of the client's.
    [settings, settings] = frames(2),
    Conn.

%% A conn whose one route is `/known`.
start_routed_conn(Extra) ->
    Routes = roadrunner_router:compile([{~"/known", roadrunner_hello_handler}], []),
    ok = persistent_term:put({roadrunner_routes, ?MODULE}, Routes),
    start_conn(Extra#{dispatch => {router, ?MODULE}}).

%% `Burst` requests, and no more for an hour.
rate_limit(Burst) ->
    #{table => ets:new(?MODULE, [public]), rate => 1, burst => Burst, period => 3600}.

stop(Conn) ->
    Ref = monitor(process, Conn),
    Conn ! {roadrunner_fake_closed, fake},
    receive
        {'DOWN', Ref, process, Conn, Reason} -> ?assertEqual(normal, Reason)
    end.

post(Conn, StreamId, Path, Fields) ->
    serve(Conn, post_frame(StreamId, Path, Fields)).

post_frame(StreamId, Path, Fields) ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"http"},
            {~":authority", ~"localhost"},
            {~":path", Path}
            | Fields
        ],
        %% No table, so each request decodes on its own.
        roadrunner_http2_hpack:new_encoder(0)
    ),
    {headers, StreamId, ?END_HEADERS, undefined, Block}.

data(Conn, StreamId, Flags, Payload) ->
    serve(Conn, {data, StreamId, Flags, Payload}).

serve(Conn, Frame) ->
    serve_all(Conn, [Frame]).

serve_all(Conn, Frames) ->
    Bytes = iolist_to_binary([roadrunner_http2_frame:encode(Frame) || Frame <- Frames]),
    Conn ! {roadrunner_fake_data, fake, Bytes},
    ok.

%% A PING answered with its ACK: the conn has handled all sent before it,
%% and answered none of it.
ping_pong(Conn) ->
    serve(Conn, {ping, 0, <<1:64>>}),
    ?assertEqual([ping], frames(1)).

%% Keep the conn busy with a PING every 100 ms until it resets a stream.
%% Returns what it sent, the PING ACKs left out.
ping_until_reset(_Conn, 0) ->
    ct:fail(never_reset);
ping_until_reset(Conn, Left) ->
    serve(Conn, {ping, 0, <<1:64>>}),
    receive
        {roadrunner_fake_send, _, Data} ->
            case parse(iolist_to_binary(Data)) of
                [ping] ->
                    spin(100),
                    ping_until_reset(Conn, Left - 1);
                Frames ->
                    Frames ++ until_reset()
            end
    after 1000 -> ct:fail(no_answer)
    end.

until_reset() ->
    receive
        {roadrunner_fake_send, _, Data} ->
            case parse(iolist_to_binary(Data)) of
                [{rst, _, _}] = Reset -> Reset;
                [ping] -> until_reset();
                Frames -> Frames ++ until_reset()
            end
    after 1000 -> ct:fail(no_reset)
    end.

continue_until_closed(_Conn, _Ref, 0) ->
    ct:fail(never_closed);
continue_until_closed(Conn, Ref, Left) ->
    %% An indexed `:scheme: http`, one byte.
    serve(Conn, {continuation, 1, 0, <<16#86>>}),
    receive
        {'DOWN', Ref, process, Conn, normal} -> ok
    after 100 -> continue_until_closed(Conn, Ref, Left - 1)
    end.

%% The next `N` frames sent.
frames(N) when N =< 0 ->
    [];
frames(N) ->
    receive
        {roadrunner_fake_send, _, Data} ->
            Frames = parse(iolist_to_binary(Data)),
            Frames ++ frames(N - length(Frames))
    after 1000 -> ct:fail({no_send, N})
    end.

%% The next response, past the PINGs (the conn's own included).
answer() ->
    case frames(1) of
        [ping] -> answer();
        Answer -> Answer
    end.

%% Every frame sent so far.
sent() ->
    receive
        {roadrunner_fake_send, _, Data} -> parse(iolist_to_binary(Data)) ++ sent()
    after 0 -> []
    end.

parse(<<>>) ->
    [];
parse(Bin) ->
    {ok, Frame, Rest} = roadrunner_http2_frame:parse(Bin, 16384),
    [short(Frame) | parse(Rest)].

%% `answer` for headers that end their stream.
short({headers, StreamId, Flags, _, Block}) ->
    {ok, Fields, _} = roadrunner_http2_hpack:decode(
        Block, roadrunner_http2_hpack:new_decoder(4096)
    ),
    Frame =
        case Flags band ?END_STREAM of
            0 -> headers;
            _ -> answer
        end,
    {Frame, StreamId, proplists:get_value(~":status", Fields)};
short({data, StreamId, _, _, _}) ->
    {data, StreamId};
short({rst_stream, StreamId, Code}) ->
    {rst, StreamId, Code};
short({goaway, _, Code, _}) ->
    {goaway, Code};
short(Frame) ->
    element(1, Frame).

handled() ->
    receive
        {handled, Target} -> Target
    after 1000 -> ct:fail(not_handled)
    end.

holding() ->
    receive
        {holding, Worker} -> Worker
    after 1000 -> ct:fail(not_handled)
    end.

%% Wait until the conn's check for unfinished requests went off, and it
%% has handled it.
check_ran(Conn) ->
    receive
        {trace, Conn, 'receive', {timeout, _, {roadrunner_conn_loop_http2, unfinished_request}}} ->
            serve(Conn, {ping, 0, <<1:64>>}),
            ok
    after 5000 -> ct:fail(no_check)
    end.

wait_inflight(Counter, Want) ->
    wait_inflight(Counter, Want, erlang:monotonic_time(millisecond) + 1000).

wait_inflight(Counter, Want, Deadline) ->
    case counters:get(Counter, 1) of
        Want ->
            ok;
        Other ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline, {inflight, Other}),
            erlang:yield(),
            wait_inflight(Counter, Want, Deadline)
    end.

spin(Ms) ->
    Until = erlang:monotonic_time(millisecond) + Ms,
    spin_until(Until).

spin_until(Until) ->
    case erlang:monotonic_time(millisecond) >= Until of
        true ->
            ok;
        false ->
            erlang:yield(),
            spin_until(Until)
    end.
