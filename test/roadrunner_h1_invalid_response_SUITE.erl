-module(roadrunner_h1_invalid_response_SUITE).
-moduledoc """
An HTTP/1.1 response that cannot go on the wire: a header name or value
with CR, LF or NUL in it, or a value that is not a binary. It is a handler
bug, answered as a handler crash is, before any of the response is sent:
a 500 that closes the connection, after the responses queued ahead of it,
with `request_exception` and the handler-crash log, and its request slot
given back. The handler is `roadrunner_state_response_handler`, which
answers with its route state.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
%% The logger handler `reports_a_crash` adds.
-export([log/2]).
-export([
    name_with_cr/1,
    name_with_lf/1,
    name_with_nul/1,
    value_with_cr/1,
    value_with_lf/1,
    value_with_nul/1,
    value_not_a_binary/1,
    head_request/1,
    stream_response/1,
    stream_response_owes_a_100/1,
    loop_response/1,
    sendfile_response/1,
    after_a_pipelined_request/1,
    sendfile_after_a_pipelined_request/1,
    reports_a_crash/1,
    frees_its_slot/1
]).

-define(H, roadrunner_state_response_handler).
-define(BAD_VALUE, ~"a\r\nb").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        name_with_cr,
        name_with_lf,
        name_with_nul,
        value_with_cr,
        value_with_lf,
        value_with_nul,
        value_not_a_binary,
        head_request,
        stream_response,
        stream_response_owes_a_100,
        loop_response,
        sendfile_response,
        after_a_pipelined_request,
        sendfile_after_a_pipelined_request,
        reports_a_crash,
        frees_its_slot
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(listener_slots(Case), #{
            port => 0,
            routes => [
                {~"/ok", roadrunner_keepalive_handler, undefined}
                | [{Path, ?H, Response} || {Path, Response} <- responses()]
            ]
        })
    ),
    [{port, roadrunner_listener:port(?MODULE)} | watch(Case, Config)].

end_per_testcase(Case, Config) ->
    ok = unwatch(Case, Config),
    ok = roadrunner_listener:stop(?MODULE).

%% Each route's response.
responses() ->
    [
        {~"/name-cr", {200, [{~"x-a\r", ~"v"}], ~"body"}},
        {~"/name-lf", {200, [{~"x-a\n", ~"v"}], ~"body"}},
        {~"/name-nul", {200, [{~"x-a\0", ~"v"}], ~"body"}},
        {~"/value-cr", {200, [{~"x-a", ~"a\rb"}], ~"body"}},
        {~"/value-lf", {200, [{~"x-a", ~"a\nb"}], ~"body"}},
        {~"/value-nul", {200, [{~"x-a", ~"a\0b"}], ~"body"}},
        {~"/value-integer", {200, [{~"x-a", 42}], ~"body"}},
        {~"/crlf", {200, [{~"x-a", ?BAD_VALUE}], ~"body"}},
        {~"/stream", {stream, 200, [{~"x-a", ?BAD_VALUE}], fun(Send) -> Send(~"x", fin) end}},
        {~"/loop", {loop, 200, [{~"x-a", ?BAD_VALUE}], undefined}},
        {~"/sendfile", {sendfile, 200, [{~"x-a", ?BAD_VALUE}], {"/nonexistent", 0, 1}}}
    ].

%% The crash case watches the listener's request events and the
%% handler-crash log, which the test config's `critical` level would drop.
watch(reports_a_crash = Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    ok = telemetry:attach_many(
        Case,
        [
            [roadrunner, request, start],
            [roadrunner, request, stop],
            [roadrunner, request, exception]
        ],
        fun
            (Event, _Measurements, #{listener_name := ?MODULE} = Metadata, _) ->
                Self ! {telemetry_event, Event, Metadata};
            (_Event, _Measurements, _OtherListener, _) ->
                ok
        end,
        []
    ),
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, error),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{report => Self}}),
    [{logger_level, Level} | Config];
watch(_Case, Config) ->
    Config.

unwatch(reports_a_crash = Case, Config) ->
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, ?config(logger_level, Config)),
    telemetry:detach(Case);
unwatch(_Case, _Config) ->
    ok.

%% A handler-crash report goes to the test, with the peer of the request
%% it was logged for; anything else logged is dropped.
log(
    #{msg := {report, #{msg := "roadrunner handler crashed"} = Report}, meta := #{peer := Peer}},
    #{config := #{report := Pid}}
) ->
    Pid ! {crash_log, Peer, Report},
    ok;
log(_Event, _Config) ->
    ok.

%% One request at a time, the next one refused while it lasts, and no
%% reaper to give back a slot a crashed connection kept.
listener_slots(frees_its_slot) ->
    #{
        max_concurrent_requests => 1,
        overload_mode => {shed, #{}},
        slot_reconciliation => disabled
    };
listener_slots(stream_response_owes_a_100) ->
    %% The 100 goes out only when the response asks for the body.
    #{body_buffering => manual};
listener_slots(_Case) ->
    #{}.

%% =============================================================================
%% Unsafe headers
%% =============================================================================

name_with_cr(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/name-cr")])).

name_with_lf(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/name-lf")])).

name_with_nul(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/name-nul")])).

value_with_cr(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/value-cr")])).

value_with_lf(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/value-lf")])).

value_with_nul(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/value-nul")])).

value_not_a_binary(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/value-integer")])).

head_request(Config) ->
    %% A HEAD's response goes out without its body, from the same headers.
    ?assertEqual(
        [{500, ~"close"}],
        answers(Config, [~"HEAD /crlf HTTP/1.1\r\nHost: x\r\n\r\n"])
    ).

%% =============================================================================
%% Other response shapes
%% =============================================================================

stream_response(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/stream")])).

stream_response_owes_a_100(Config) ->
    %% A stream sends the 100 its client still waits for ahead of its
    %% head. The head is refused before either goes out: no 100, only the
    %% 500, and the client never sends the body.
    ?assertEqual(
        [{500, ~"close"}],
        answers(Config, [
            ~"POST /stream HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\n",
            ~"Content-Length: 5\r\n\r\n"
        ])
    ).

loop_response(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/loop")])).

sendfile_response(Config) ->
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/sendfile")])).

%% =============================================================================
%% Pipelining
%% =============================================================================

after_a_pipelined_request(Config) ->
    %% The response to the request pipelined ahead goes out once, then the
    %% 500; the request behind it is never answered.
    ?assertEqual(
        [{200, undefined}, {500, ~"close"}],
        answers(Config, [request(~"/ok"), request(~"/crlf"), request(~"/ok")])
    ).

sendfile_after_a_pipelined_request(Config) ->
    ?assertEqual(
        [{200, undefined}, {500, ~"close"}],
        answers(Config, [request(~"/ok"), request(~"/sendfile"), request(~"/ok")])
    ).

%% =============================================================================
%% Reporting and the request slot
%% =============================================================================

reports_a_crash(Config) ->
    %% Reported as a handler crash: `request_exception`, no `request_stop`,
    %% and the handler-crash log, all before the connection closes.
    Sock = connect(Config),
    {ok, {_, Port}} = inet:sockname(Sock),
    ok = gen_tcp:send(Sock, request(~"/crlf")),
    _ = recv_all(Sock, <<>>),
    Reason = {header_injection, value, ?BAD_VALUE},
    ?assertMatch({[roadrunner, request, start], _}, request_event(Port)),
    ?assertMatch(
        {[roadrunner, request, exception], #{kind := error, reason := Reason}},
        request_event(Port)
    ),
    %% The log leaves out the value, which can be a part of the request.
    ?assertMatch(
        #{handler := ?H, class := error, reason := {header_injection, value, redacted}},
        crash_log(Port)
    ),
    %% Each of them fired before the close the client read.
    receive
        {telemetry_event, Event, #{peer := {_, Port}}} -> ct:fail({unexpected, Event})
    after 0 -> ok
    end.

frees_its_slot(Config) ->
    %% The request slot is back once its connection closes: the next
    %% connection's request is served, not shed.
    ?assertEqual([{500, ~"close"}], answers(Config, [request(~"/crlf")])),
    ?assertMatch(
        [{200, _}],
        answers(Config, [~"GET /ok HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"])
    ).

%% =============================================================================
%% Helpers
%% =============================================================================

request(Path) ->
    [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"].

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

%% The responses to `Requests`, sent at once on a new connection, read
%% until the server closes it.
answers(Config, Requests) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, Requests),
    responses(recv_all(Sock, <<>>)).

%% Everything the server sends until it closes.
recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

%% Each response in `Bytes`, in order: its status and its `connection`
%% header (`undefined` without one).
responses(<<>>) ->
    [];
responses(Bytes) ->
    [Head, Rest] = binary:split(Bytes, ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Code:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    Fields = [list_to_tuple(binary:split(Line, ~": ")) || Line <- Lines],
    Length = binary_to_integer(proplists:get_value(~"content-length", Fields, ~"0")),
    <<_Body:Length/binary, Next/binary>> = Rest,
    [{binary_to_integer(Code), proplists:get_value(~"connection", Fields)} | responses(Next)].

%% The next request event of the connection from the client's `Port`.
request_event(Port) ->
    receive
        {telemetry_event, Event, #{peer := {_, Port}} = Metadata} -> {Event, Metadata}
    after 5000 -> ct:fail(no_request_event)
    end.

%% The handler-crash report logged for the connection from `Port`.
crash_log(Port) ->
    receive
        {crash_log, {_, Port}, Report} -> Report
    after 5000 -> ct:fail(no_crash_log)
    end.
