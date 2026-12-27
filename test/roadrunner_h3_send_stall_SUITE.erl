-module(roadrunner_h3_send_stall_SUITE).
-moduledoc """
HTTP/3 `send_stall_timeout` over a real connection: a response that waits
for the client's flow-control credit, with nothing sent for the whole
timeout, is reset with `H3_REQUEST_CANCELLED`, while a client that grants
credit in time gets all of it. Also `send_timeout` on HTTP/3: a client that
acknowledges nothing is dropped. The rules of both clocks, with their time
given, are in `roadrunner_quic_conn_state_tests`.

The test client grants a stream no credit past the window it starts with,
unless a case does (`grant_stream_credit/3`).
""".
-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    stalled_response_is_reset/1,
    every_stalled_response_is_reset/1,
    stalled_handler_is_told_and_frees_its_slot/1,
    credit_in_time_completes_the_response/1,
    client_that_acknowledges_nothing_is_dropped/1
]).
-export([handle/1]).

%% RFC 9114 §8.1.
-define(H3_REQUEST_REJECTED, 16#010B).
-define(H3_REQUEST_CANCELLED, 16#010C).
%% The name of the test process a handler answers to.
-define(TEST_NAME, h3_send_stall_test).
%% The client's window on each stream, and a body well past it.
-define(WINDOW, 10_000).
-define(BODY, 100_000).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        stalled_response_is_reset,
        every_stalled_response_is_reset,
        stalled_handler_is_told_and_frees_its_slot,
        credit_in_time_completes_the_response,
        client_that_acknowledges_nothing_is_dropped
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

end_per_testcase(_Case, _Config) ->
    %% A failing case takes its linked listener with it.
    try
        roadrunner_listener:stop(?MODULE)
    catch
        _:_ -> ok
    end.

%% `/stream` writes more than the client's window and tells the test how that
%% went, then stays until it is let go.
-spec handle(roadrunner_req:request()) ->
    {roadrunner_handler:response(), roadrunner_req:request()}.
handle(#{target := ~"/big"} = Req) ->
    {{200, [], binary:copy(~"x", ?BODY)}, Req};
handle(#{target := ~"/stream"} = Req) ->
    Respond = fun(Send) ->
        ?TEST_NAME ! {wrote, self(), Send(binary:copy(~"x", ?BODY), nofin)},
        receive
            go -> ok
        end
    end,
    {{stream, 200, [], Respond}, Req};
handle(Req) ->
    {{200, [], ~"ok"}, Req}.

%% =============================================================================
%% Cases
%% =============================================================================

stalled_response_is_reset(_Config) ->
    %% The handler is long done: the connection holds the rest of its body.
    Conn = connect(#{send_stall_timeout => 200}, #{}),
    StreamId = request(Conn, ~"/big"),
    ?assertEqual({error, {stream_reset, ?H3_REQUEST_CANCELLED}}, collect(Conn, StreamId)),
    ?assertMatch({200, _, ~"ok"}, ask(Conn)).

every_stalled_response_is_reset(_Config) ->
    %% 30 of them, where the client may have 10 streams open at once: each
    %% one reset gives its place back.
    Conn = connect(#{send_stall_timeout => 200, max_streams_bidi => 10}, #{}),
    Max = stall(Conn, 0, 30, 10),
    _ = places(Conn, 30, Max),
    ?assertMatch({200, _, ~"ok"}, ask(Conn)).

stalled_handler_is_told_and_frees_its_slot(_Config) ->
    %% Its write fails as on a client's reset. It holds the one slot there is
    %% until it ends.
    true = register(?TEST_NAME, self()),
    Conn = connect(#{send_stall_timeout => 200}, #{max_concurrent_requests => 1}),
    StreamId = request(Conn, ~"/stream"),
    ?assertEqual({error, {stream_reset, ?H3_REQUEST_CANCELLED}}, collect(Conn, StreamId)),
    Worker =
        receive
            {wrote, Pid, Result} ->
                ?assertEqual({error, closed}, Result),
                Pid
        after 5000 -> ct:fail(write_not_answered)
        end,
    ?assertEqual({error, {stream_reset, ?H3_REQUEST_REJECTED}}, ask(Conn)),
    Ref = monitor(process, Worker),
    Worker ! go,
    receive
        {'DOWN', Ref, process, Worker, _Reason} -> ok
    after 5000 -> ct:fail(handler_never_ended)
    end,
    ok = served_again(Conn, erlang:monotonic_time(millisecond) + 5000).

credit_in_time_completes_the_response(_Config) ->
    Conn = connect(#{send_stall_timeout => 30_000}, #{}),
    StreamId = request(Conn, ~"/big"),
    ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, StreamId, 2 * ?BODY),
    {200, _, Body} = collect(Conn, StreamId),
    ?assertEqual(?BODY, byte_size(Body)).

client_that_acknowledges_nothing_is_dropped(_Config) ->
    %% The credit it grants is plenty, and its PINGs keep the idle timeout
    %% away: what holds the response back is the congestion window, which only
    %% an acknowledgment opens. With no word from it to tell how far away it
    %% is, three probe timeouts take 3 s.
    true = register(?TEST_NAME, self()),
    Conn = connect(#{}, #{send_timeout => 500}, #{acks => false}),
    Pinger = spawn_link(fun() -> ping(Conn) end),
    _ = request(Conn, ~"/stream"),
    receive
        {wrote, Worker, Result} ->
            ?assertEqual({error, closed}, Result),
            Worker ! go
    after 15000 -> ct:fail(response_still_held)
    end,
    receive
        {quic_test_closed, Conn, Code} -> ?assertEqual(0, Code)
    after 5000 -> ct:fail(connection_still_open)
    end,
    Pinger ! stop,
    ok.

%% =============================================================================
%% Helpers
%% =============================================================================

%% A PING every 50 ms.
ping(Conn) ->
    _ = roadrunner_quic_test_conn:send_frames(Conn, [ping]),
    receive
        stop -> ok
    after 50 -> ping(Conn)
    end.

connect(Http3Opts, Opts) ->
    connect(Http3Opts, Opts, #{stream_window => ?WINDOW, max_streams_events => true}).

connect(Http3Opts, Opts, ClientOpts) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            #{
                port => 0,
                protocols => [{http3, Http3Opts}],
                tls => roadrunner_test_certs:server_opts(),
                routes => ?MODULE
            },
            Opts
        )
    ),
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), ClientOpts
    ),
    Conn.

request(Conn, Path) ->
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, [
        {~":method", ~"GET"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ]),
    StreamId.

collect(Conn, StreamId) ->
    roadrunner_quic_test_h3:collect(Conn, StreamId).

ask(Conn) ->
    roadrunner_quic_test_h3:get(Conn, ~"/").

%% Have `Total` responses stall, `Opened` of them so far, as many at once as
%% the server lets the client open.
stall(_Conn, Total, Total, Max) ->
    Max;
stall(Conn, Opened, Total, Max0) ->
    Max = places(Conn, Opened, Max0),
    StreamIds = [request(Conn, ~"/big") || _ <- lists:seq(Opened + 1, min(Max, Total))],
    [
        ?assertEqual({error, {stream_reset, ?H3_REQUEST_CANCELLED}}, collect(Conn, StreamId))
     || StreamId <- StreamIds
    ],
    stall(Conn, Opened + length(StreamIds), Total, Max).

%% How many request streams the server lets the client open in all by now, at
%% least one more than `Opened`.
places(Conn, Opened, Max) ->
    Wait =
        case Max > Opened of
            true -> 0;
            false -> 5000
        end,
    receive
        {quic_test_max_streams, Conn, bidi, NewMax} -> places(Conn, Opened, max(Max, NewMax))
    after Wait ->
        ?assert(Max > Opened, {no_place_after, Opened}),
        Max
    end.

%% The slot comes back as the connection hears that the handler ended.
served_again(Conn, Deadline) ->
    case ask(Conn) of
        {200, _, ~"ok"} ->
            ok;
        {error, {stream_reset, ?H3_REQUEST_REJECTED}} ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            served_again(Conn, Deadline)
    end.
