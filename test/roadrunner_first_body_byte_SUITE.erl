-module(roadrunner_first_body_byte_SUITE).
-moduledoc """
How long an HTTP/1.1 client may take for the first byte of its body.

A client that sends a request's head and builds the body only then, or
pipes it from a program, has 10 seconds for the first byte, or until
`request_timeout` when that is sooner, and is answered `408` after that.
The wait does not count toward `min_bytes_per_second`, which the request's
bytes, the head's among them, must average from the body's first byte on: a
client that sends one and then nothing is closed as before.

That holds for bodies the server reads and for those a handler reads, with
a `Content-Length` and chunked, on plain TCP and TLS, read passively and
armed, after a `100 Continue` and behind the PROXY protocol.

The cases run side by side, as each waits for seconds.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    pause_before_the_body_is_served/1,
    pause_after_a_continue_is_served/1,
    pause_behind_the_proxy_protocol_is_served/1,
    small_first_piece_counts_with_the_head/1,
    first_byte_then_silence_is_closed_by_the_rate/1,
    no_body_at_all_is_answered_408/1,
    request_timeout_ends_the_wait_sooner/1
]).

-define(PAUSE, 5000).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [{group, side_by_side}].

groups() ->
    [
        {side_by_side, [parallel], [
            pause_before_the_body_is_served,
            pause_after_a_continue_is_served,
            pause_behind_the_proxy_protocol_is_served,
            small_first_piece_counts_with_the_head,
            first_byte_then_silence_is_closed_by_the_rate,
            no_body_at_all_is_answered_408,
            request_timeout_ends_the_wait_sooner
        ]}
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    Config.

end_per_testcase(_Case, _Config) ->
    ok.

%% =============================================================================
%% Cases
%% =============================================================================

pause_before_the_body_is_served(_Config) ->
    %% The body is 5 bytes: far below the minimum rate were the pause part
    %% of its average.
    side_by_side([
        fun() ->
            {Transport, Sock} = connect(Kind, Mode, #{}),
            ok = Transport:send(Sock, head(Framing)),
            ok = pause(Transport, Sock),
            ok = Transport:send(Sock, body(Framing, ~"hello")),
            ?assertEqual({200, ~"5"}, answer(Transport, Sock))
        end
     || Kind <- [plain, tls, armed], Mode <- [auto, manual], Framing <- [length, chunked]
    ]).

pause_after_a_continue_is_served(_Config) ->
    side_by_side([
        fun() ->
            {Transport, Sock} = connect(plain, Mode, #{}),
            ok = Transport:send(Sock, head(length, ~"Expect: 100-continue\r\n")),
            ?assertEqual({ok, ~"HTTP/1.1 100 Continue\r\n\r\n"}, Transport:recv(Sock, 0, 5000)),
            ok = pause(Transport, Sock),
            ok = Transport:send(Sock, body(length, ~"hello")),
            ?assertEqual({200, ~"5"}, answer(Transport, Sock))
        end
     || Mode <- [auto, manual]
    ]).

pause_behind_the_proxy_protocol_is_served(_Config) ->
    {Transport, Sock} = connect(plain, auto, #{proxy_protocol => true}),
    ok = Transport:send(Sock, [~"PROXY TCP4 192.168.0.7 10.0.0.1 5000 80\r\n", head(length)]),
    ok = pause(Transport, Sock),
    ok = Transport:send(Sock, body(length, ~"hello")),
    ?assertEqual({200, ~"5"}, answer(Transport, Sock)).

small_first_piece_counts_with_the_head(_Config) ->
    %% One byte of the body comes with a head of over 400, then a pause of
    %% 2 s: the byte alone falls below 100 bytes a second after the first.
    side_by_side([
        fun() ->
            {Transport, Sock} = connect(plain, Mode, #{}),
            Head = head(length, [~"X-Fill: ", binary:copy(~"x", 400), ~"\r\n"]),
            ok = Transport:send(Sock, [Head, ~"h"]),
            ?assertEqual({error, timeout}, Transport:recv(Sock, 0, 2000)),
            ok = Transport:send(Sock, ~"ello"),
            ?assertEqual({200, ~"5"}, answer(Transport, Sock))
        end
     || Mode <- [auto, manual]
    ]).

first_byte_then_silence_is_closed_by_the_rate(_Config) ->
    %% Whether it comes with the head or on its own, and a chunk's size line
    %% is a first byte too: nothing more is waited for than the rate allows,
    %% about 1 s, and there is no answer.
    side_by_side([
        fun() ->
            {Transport, Sock} = connect(plain, auto, #{}),
            Start = erlang:monotonic_time(millisecond),
            [ok = Transport:send(Sock, Send) || Send <- Sends],
            ?assertEqual({error, closed}, Transport:recv(Sock, 0, 8000)),
            ?assert(erlang:monotonic_time(millisecond) - Start < 8000)
        end
     || Sends <- [
            [[head(length), ~"h"]],
            [head(length), ~"h"],
            [head(chunked), ~"5\r\n"]
        ]
    ]).

no_body_at_all_is_answered_408(_Config) ->
    side_by_side([
        fun() ->
            %% Reads without a deadline wait no longer.
            {Transport, Sock} = connect(plain, Mode, #{route => {unbounded, self()}}),
            Start = erlang:monotonic_time(millisecond),
            ok = Transport:send(Sock, head(length)),
            case Mode of
                auto ->
                    ?assertMatch({408, _}, answer(Transport, Sock));
                manual ->
                    receive
                        {read_result, Result} -> ?assertEqual({error, request_timeout}, Result)
                    after 20000 -> ct:fail(no_read_result)
                    end
            end,
            Waited = erlang:monotonic_time(millisecond) - Start,
            ?assert(Waited >= 10000),
            ?assert(Waited < 20000)
        end
     || Mode <- [auto, manual]
    ]).

request_timeout_ends_the_wait_sooner(_Config) ->
    {Transport, Sock} = connect(plain, auto, #{request_timeout => 1500}),
    Start = erlang:monotonic_time(millisecond),
    ok = Transport:send(Sock, head(length)),
    ?assertMatch({408, _}, answer(Transport, Sock)),
    ?assert(erlang:monotonic_time(millisecond) - Start < 10000).

%% =============================================================================
%% Helpers
%% =============================================================================

%% Run every fun in a process of its own; one that fails fails the case.
side_by_side(Funs) ->
    Runs = [spawn_monitor(Fun) || Fun <- Funs],
    Failed = [
        Reason
     || {Pid, Ref} <- Runs,
        Reason <- [
            receive
                {'DOWN', Ref, process, Pid, R} -> R
            end
        ],
        Reason =/= normal
    ],
    ?assertEqual([], Failed).

%% A connection to a listener of its own, which goes with the calling
%% process. 60 s for a request unless the case sets it: only what the case
%% is about can end its wait.
connect(Kind, Mode, Opts0) ->
    {Route, Opts} =
        case maps:take(route, Opts0) of
            error -> {read, Opts0};
            Taken -> Taken
        end,
    Name = binary_to_atom(
        <<"first_body_byte_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>
    ),
    KindOpts =
        case Kind of
            plain -> #{};
            tls -> #{tls => roadrunner_test_certs:server_opts()};
            armed -> #{protocols => [{http1, #{active => 2}}]}
        end,
    {ok, _} = roadrunner_listener:start_link(
        Name,
        maps:merge(
            KindOpts#{
                port => 0,
                request_timeout => 60000,
                body_buffering => Mode,
                routes => [{~"/", roadrunner_manual_body_handler, Route}]
            },
            Opts
        )
    ),
    Port = roadrunner_listener:port(Name),
    case Kind of
        tls ->
            ClientOpts = [{verify, verify_none} | roadrunner_test_certs:client_opts()],
            {ok, Sock} = ssl:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false} | ClientOpts], 10000
            ),
            {ssl, Sock};
        _ ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}], 5000
            ),
            {gen_tcp, Sock}
    end.

%% The client's pause, with nothing from the server in it.
pause(Transport, Sock) ->
    ?assertEqual({error, timeout}, Transport:recv(Sock, 0, ?PAUSE)),
    ok.

head(Framing) ->
    head(Framing, ~"").

head(Framing, More) ->
    Field =
        case Framing of
            length -> ~"Content-Length: 5\r\n";
            chunked -> ~"Transfer-Encoding: chunked\r\n"
        end,
    iolist_to_binary([~"POST / HTTP/1.1\r\nHost: x\r\n", Field, More, ~"\r\n"]).

body(length, Body) -> Body;
body(chunked, Body) -> [integer_to_binary(byte_size(Body), 16), ~"\r\n", Body, ~"\r\n0\r\n\r\n"].

%% The status and body of the next response.
answer(Transport, Sock) ->
    answer(Transport, Sock, <<>>).

answer(Transport, Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [<<"HTTP/1.1 ", Status:3/binary, _/binary>> = Head, Body] ->
            {match, [Length]} = re:run(
                Head, ~"content-length: ([0-9]+)", [caseless, {capture, all_but_first, binary}]
            ),
            case byte_size(Body) >= binary_to_integer(Length) of
                true -> {binary_to_integer(Status), Body};
                false -> answer_more(Transport, Sock, Acc)
            end;
        _Partial ->
            answer_more(Transport, Sock, Acc)
    end.

answer_more(Transport, Sock, Acc) ->
    {ok, Bytes} = Transport:recv(Sock, 0, 20000),
    answer(Transport, Sock, <<Acc/binary, Bytes/binary>>).
