-module(roadrunner_report_size_SUITE).
-moduledoc """
The report of a crash is short, whatever the error holds.

Each case puts large terms, nested or with many elements, into the errors of
every place that runs the user's code, over every protocol, and prints each
report with the format that Erlang has by default.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    http1/1,
    http2/1,
    http3/1,
    a_decoded_body/1,
    websocket/1,
    grpc/1,
    event_handler/1,
    the_size_that_was_set/1
]).
%% The handler, a middleware, gRPC methods, the WebSocket handler, the event
%% handler and the logger handler.
-export([handle/1, handle_info/3, call/3]).
-export([one/2, many/2, reads/1, talks/1]).
-export([init/1, handle_frame/2]).
-export([handle_event/2, log/2]).

-define(MAX_REPORT, 60_000).

suite() -> [{timetrap, {seconds, 120}}].

all() ->
    [http1, http2, http3, a_decoded_body, websocket, grpc, event_handler, the_size_that_was_set].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(_Case, Config) ->
    Listeners = [{Protocol, start(Protocol)} || Protocol <- [h1, h2c, h3]],
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, error),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => error}),
    %% These reports are for the test, not for the console.
    Console = [{Id, L} || #{id := Id, level := L} <- logger:get_handler_config(), Id =/= ?MODULE],
    _ = [logger:set_handler_config(Id, level, none) || {Id, _} <- Console],
    [{listeners, Listeners}, {console, Console}, {level, Level} | Config].

end_per_testcase(_Case, Config) ->
    _ = [
        logger:set_handler_config(Id, level, L)
     || {Id, L} <- proplists:get_value(console, Config)
    ],
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, proplists:get_value(level, Config)),
    ok = roadrunner_event:put_handler(roadrunner_event_noop),
    _ = [roadrunner:stop_listener(Name) || {_, {Name, _}} <- listeners(Config)],
    ok.

%% =============================================================================
%% Cases
%% =============================================================================

http1(Config) -> every_place(h1, Config).
http2(Config) -> every_place(h2c, Config).
http3(Config) -> every_place(h3, Config).

every_place(Protocol, Config) ->
    Listener = proplists:get_value(Protocol, listeners(Config)),
    [
        begin
            _ = ask(Protocol, Listener, <<"/", Place/binary, "/", Shape/binary>>, []),
            ok = small({Protocol, Place, Shape}, report())
        end
     || Place <- [
            ~"match",
            ~"clause",
            ~"built",
            ~"own_error",
            ~"throw",
            ~"exit",
            ~"return",
            ~"middleware",
            ~"stream",
            ~"stream_clause",
            ~"loop",
            ~"send"
        ],
        Shape <- shapes()
    ].

%% A body that is decoded and does not match.
a_decoded_body(Config) ->
    {_, Port} = proplists:get_value(h1, listeners(Config)),
    [
        begin
            {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
            ok = gen_tcp:send(Socket, [
                "POST /body/x HTTP/1.1\r\nhost: localhost\r\ncontent-length: ",
                [integer_to_binary(byte_size(Body)), "\r\n\r\n", Body]
            ]),
            {ok, <<"HTTP/1.1 500", _/binary>>} = gen_tcp:recv(Socket, 0, 60_000),
            ok = gen_tcp:close(Socket),
            ok = small(Kind, report())
        end
     || {Kind, Body} <- [
            {maps, around(~"{\"a\":", ~"}", 1_000_000)},
            {lists, around(~"[", ~"]", 1_000_000)},
            {rows, <<"[", (binary:copy(~"[\"a\",null],", 500_000))/binary, "1]">>}
        ]
    ].

websocket(Config) ->
    {_, Port} = proplists:get_value(h1, listeners(Config)),
    [
        begin
            {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
            ok = gen_tcp:send(Socket, [
                ["GET /", Place, "/", Shape, " HTTP/1.1\r\nhost: localhost\r\n"],
                "upgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-version: 13\r\n",
                "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
            ]),
            {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Socket, 0, 5000),
            %% A masked text frame, "x".
            ok = gen_tcp:send(Socket, <<1:1, 0:3, 1:4, 1:1, 1:7, 0:32, "x">>),
            ok = small({Place, Shape}, report()),
            ok = gen_tcp:close(Socket)
        end
     || Place <- [~"ws_match", ~"ws_return"], Shape <- shapes()
    ].

grpc(Config) ->
    [
        begin
            _ = ask(
                Protocol,
                proplists:get_value(Protocol, listeners(Config)),
                <<"/test.Size/", Method/binary>>,
                [{~"content-type", ~"application/grpc"}, {~"te", ~"trailers"}]
            ),
            ok = small({Protocol, Method}, report())
        end
     || Protocol <- [h2c, h3], Method <- [~"one", ~"many", ~"reads", ~"talks"]
    ].

event_handler(Config) ->
    [
        begin
            ok = roadrunner_event:put_handler(?MODULE),
            _ = ask(Protocol, Listener, ~"/ok/maps", []),
            ok = small(Protocol, report())
        end
     || {Protocol, Listener} <- listeners(Config)
    ].

%% A listener's own `max_crash_size`, over every protocol.
the_size_that_was_set(_Config) ->
    [
        begin
            {Name, _} = Listener = start(Protocol, sized, #{log => #{max_crash_size => Size}}),
            _ = ask(Protocol, Listener, <<"/own_error/numbers">>, []),
            Report = handler_report(),
            ?assertEqual({Protocol, Size, true}, {Protocol, Size, IsRight(Report)}),
            ok = roadrunner:stop_listener(Name),
            ?assertEqual({Protocol, Size, []}, {Protocol, Size, more_handler_reports()})
        end
     || Protocol <- [h1, h2c, h3],
        {Size, IsRight} <- [
            {5_000, fun(R) -> byte_size(R) < 7_000 andalso not whole(R) end},
            {200_000, fun(R) -> byte_size(R) > 20_000 andalso not whole(R) end},
            {infinity, fun whole/1}
        ]
    ].

whole(Report) -> binary:match(Report, ~"the_last_one") =/= nomatch.

%% =============================================================================
%% What crashes
%% =============================================================================

shapes() -> [~"maps", ~"lists", ~"rows"].

%% Far more than a report shows.
large(~"maps") -> lists:foldl(fun(_, T) -> #{~"a" => T} end, null, lists:seq(1, 100_000));
large(~"lists") -> lists:foldl(fun(_, T) -> [T] end, null, lists:seq(1, 100_000));
large(~"numbers") -> lists:seq(1_000, 40_000) ++ [the_last_one];
large(~"rows") -> [[~"a", null] || _ <- lists:seq(1, 1_000_000)].

around(Before, After, Levels) ->
    <<(binary:copy(Before, Levels))/binary, "1", (binary:copy(After, Levels))/binary>>.

handle(#{path := <<"/", Path/binary>>} = Req) ->
    [Place, Shape] = binary:split(Path, ~"/"),
    handle(Place, Shape, Req).

handle(~"ok", _Shape, Req) ->
    {{200, [], ~"ok"}, Req};
handle(~"body", _Shape, Req) ->
    {ok, Body, Req1} = roadrunner_req:read_body(Req),
    #{~"user" := _} = json:decode(iolist_to_binary(Body)),
    {{200, [], ~"ok"}, Req1};
handle(~"match", Shape, _Req) ->
    a = large(Shape);
handle(~"clause", Shape, _Req) ->
    only_a(large(Shape));
handle(~"built", Shape, _Req) ->
    <<"a", (large(Shape))/binary>>;
handle(~"own_error", Shape, _Req) ->
    error({not_valid, large(Shape)});
handle(~"throw", Shape, _Req) ->
    throw({not_valid, large(Shape)});
handle(~"exit", Shape, _Req) ->
    exit({not_valid, large(Shape)});
handle(~"return", Shape, Req) ->
    {large(Shape), Req, state};
handle(~"stream", Shape, Req) ->
    {{stream, 200, [], fun(_Send) -> a = large(Shape) end}, Req};
handle(~"stream_clause", Shape, Req) ->
    {{stream, 200, [], fun(_Send) -> only_a(large(Shape)) end}, Req};
handle(~"loop", Shape, Req) ->
    _ = self() ! go,
    {{loop, 200, [], Shape}, Req};
handle(~"send", Shape, Req) ->
    {{send, [], fun(_Req) -> {wrong, large(Shape)} end}, Req};
handle(<<"ws_", _/binary>> = Place, Shape, Req) ->
    {{websocket, ?MODULE, {Place, Shape}}, Req}.

handle_info(go, _Push, Shape) -> a = large(Shape).

only_a(a) -> ok.

call(#{path := <<"/middleware/", Shape/binary>>} = Req, Next, _State) ->
    _ = Next(Req#{path := ~"/ok/x"}),
    a = large(Shape);
call(Req, Next, _State) ->
    Next(Req).

one(_Message, _Stream) -> a = large(~"maps").
many(_Message, _Stream) -> only_a(large(~"maps")).
reads(_Stream) -> large(~"maps").
talks(_Stream) -> error({not_valid, large(~"lists")}).

init(State) -> {ok, State}.

handle_frame(_Frame, {~"ws_match", Shape}) -> a = large(Shape);
handle_frame(_Frame, {~"ws_return", Shape}) -> {wrong, large(Shape)}.

handle_event(request_start, _Req) -> a = large(~"maps");
handle_event(_Event, _Data) -> ok.

%% =============================================================================
%% Helpers
%% =============================================================================

start(Protocol) -> start(Protocol, by_default, #{}).

start(Protocol, Kind, Opts) ->
    Name = list_to_atom(lists:concat([?MODULE, "_", Kind, "_", Protocol])),
    Routes = grpc_routes(Protocol) ++ [{~"/*path", ?MODULE, undefined}],
    {ok, _} = roadrunner:start_listener(
        Name, (maps:merge(protocol_opts(Protocol), Opts))#{
            port => 0, ip => {127, 0, 0, 1}, middlewares => [?MODULE], routes => Routes
        }
    ),
    case Protocol of
        h3 -> {Name, roadrunner_listener:quic_port(Name)};
        _ -> {Name, roadrunner_listener:port(Name)}
    end.

protocol_opts(h1) ->
    #{protocols => [http1]};
protocol_opts(h2c) ->
    #{protocols => [http2], body_buffering => manual};
protocol_opts(h3) ->
    #{protocols => [http3], tls => roadrunner_test_certs:server_opts(), body_buffering => manual}.

grpc_routes(h1) ->
    [];
grpc_routes(_) ->
    Rpcs =
        #{
            atom_to_binary(Function) => #{
                function => Function, kind => Kind, input => bytes, output => bytes
            }
         || {Function, Kind} <- [
                {one, unary}, {many, server_stream}, {reads, client_stream}, {talks, bidi_stream}
            ]
        },
    roadrunner_grpc:routes(#{
        services => [#{name => ~"test.Size", module => ?MODULE, rpcs => Rpcs}]
    }).

listeners(Config) -> proplists:get_value(listeners, Config).

ask(Protocol, {_, Port}, Path, Headers) ->
    {ok, Conn} = roadrunner_bench_client:open({127, 0, 0, 1}, Port, Protocol),
    Answer = roadrunner_bench_client:request(Conn, ~"POST", Path, Headers, <<0, 0:32>>),
    ok = roadrunner_bench_client:close(Conn),
    Answer.

report() ->
    receive
        {logged, Report, _Message} -> Report
    after 60_000 -> ct:fail(nothing_logged)
    end.

%% That of a crash of this suite's handler, whatever others log meanwhile.
handler_report() ->
    receive
        {logged, Report, {report, #{handler := ?MODULE}}} -> Report
    after 60_000 -> ct:fail(nothing_logged)
    end.

more_handler_reports() ->
    receive
        {logged, Report, {report, #{handler := ?MODULE}}} -> [Report | more_handler_reports()]
    after 0 -> []
    end.

%% The report says what kind of error it was, and is no longer than it may be.
small(What, Report) ->
    ?assertNotEqual({What, 0}, {What, byte_size(Report)}),
    ?assertEqual({What, true}, {What, byte_size(Report) < ?MAX_REPORT}).

%% Logger handler, in the process that logs, with the format of the default one.
log(#{msg := Message} = Event, #{config := Test}) ->
    Text = logger_formatter:format(Event, #{legacy_header => true, single_line => false}),
    _ = Test ! {logged, unicode:characters_to_binary(Text), Message},
    ok.
