-module(roadrunner_crash_reports_SUITE).
-moduledoc """
No request shows in the log when a handler returns something wrong or crashes,
wherever its code runs, over every protocol.

Each case sends one request with a cookie and a query and follows it to the end
of its process. All that was logged of it, with nothing filtered or cut, is
searched for the two. The client has to get the right answer or a reset, and
the request has to be reported as ended exactly once.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    finds_a_request_that_is_there/1,
    wrong_returns_are_answered/1,
    crashes_in_the_handler_are_answered/1,
    crashes_after_the_head_end_the_stream/1,
    crashes_of_send_funs/1,
    exits_end_the_stream/1,
    grpc_methods/1,
    websocket_callbacks/1,
    values_when_asked_for/1,
    event_handler/1,
    connection_processes/1,
    normal_ends_are_not_cleaned/1,
    hibernated_connection_processes/1,
    connection_woken_between_requests/1
]).
%% The handler, gRPC methods, the WebSocket handler, the logger handler and the
%% event handler.
-export([handle/1, handle_info/3]).
-export([returns/2, raises/2, streams/2, reads/1, talks/1]).
-export([init/1, handle_frame/2]).
-export([log/2, event/4]).
-export([handle_event/2]).

-define(COOKIE, "crumb-7319").
-define(QUERY, "token-4823").
%% A request over HTTP/1.1, and a half one.
-define(SERVED, "GET /ok?" ?QUERY " HTTP/1.1\r\nhost: localhost\r\n\r\n").
-define(HALF, "GET /?" ?QUERY " HTTP/1.1\r\ncookie: " ?COOKIE "\r\n").

all() ->
    [
        finds_a_request_that_is_there,
        wrong_returns_are_answered,
        crashes_in_the_handler_are_answered,
        crashes_after_the_head_end_the_stream,
        crashes_of_send_funs,
        exits_end_the_stream,
        grpc_methods,
        websocket_callbacks,
        values_when_asked_for,
        event_handler,
        connection_processes,
        normal_ends_are_not_cleaned,
        hibernated_connection_processes,
        connection_woken_between_requests
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, telemetry, roadrunner]),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    ok = telemetry:attach_many(
        ?MODULE,
        [[roadrunner, request, Event] || Event <- [start, stop, exception]],
        fun ?MODULE:event/4,
        self()
    ),
    #{level := Level} = logger:get_primary_config(),
    Listeners = [{Protocol, start(Case, Protocol)} || Protocol <- [h1, h2c, h3]],
    ok = logger:set_primary_config(level, all),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => all}),
    [{listeners, Listeners}, {level, Level} | Config].

end_per_testcase(_Case, Config) ->
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, proplists:get_value(level, Config)),
    ok = telemetry:detach(?MODULE),
    ok = roadrunner_event:put_handler(roadrunner_event_noop),
    _ = [roadrunner:stop_listener(Name) || {_, {Name, _}} <- listeners(Config)],
    ok.

%% =============================================================================
%% Cases
%% =============================================================================

%% The search itself: an error of the application's own that holds the request
%% is logged as it is, and has to be found.
finds_a_request_that_is_there(Config) ->
    [
        begin
            {500, [exception], Reports} = follow(Listener, ~"/own_error"),
            ?assertEqual([cookie, query], found(Reports))
        end
     || Listener <- listeners(Config)
    ],
    %% In the mailbox of a process, or as bytes.
    logger:error("~w", [{tcp, <<?COOKIE ?QUERY>>}]),
    ?assertEqual([cookie, query], found(reports())).

%% Nothing is sent yet, so the client is told.
wrong_returns_are_answered(Config) ->
    crashes(Config, 500, [
        ~"/cowboy_return",
        ~"/no_response",
        ~"/request_as_headers",
        ~"/request_as_body",
        ~"/no_fun"
    ]).

crashes_in_the_handler_are_answered(Config) ->
    crashes(Config, 500, [
        ~"/no_clause",
        ~"/no_match",
        ~"/thrown",
        ~"/bad_cookie",
        ~"/erpc",
        ~"/call",
        ~"/json",
        ~"/elixir_key",
        ~"/elixir_exception",
        ~"/elixir_plug",
        ~"/gleam_let_assert",
        ~"/gleam_assert"
    ]).

%% The client has the head already, and is told that the rest is missing.
crashes_after_the_head_end_the_stream(Config) ->
    crashes(Config, cut, [~"/stream", ~"/stream_call", ~"/trailers", ~"/bad_trailer", ~"/loop"]).

crashes_of_send_funs(Config) ->
    crashes(Config, 500, [~"/send", ~"/send_return"]),
    crashes(Config, cut, [~"/send_stream", ~"/send_caught"]),
    %% The fun came to its end, so its body is whole. Only what it returned is wrong.
    crashes(Config, 200, [~"/send_stream_return"]).

crashes(Config, Answer, Paths) ->
    [
        begin
            {Got, Events, Reports} = follow(Listener, Path),
            ?assertEqual(
                {Path, Protocol, expected(Answer, Protocol), [exception], []},
                {Path, Protocol, Got, Events, found(Reports)}
            ),
            ?assertMatch({_, [_]}, {{Path, Protocol}, Reports})
        end
     || {Protocol, _} = Listener <- listeners(Config), Path <- Paths
    ].

expected(cut, h2c) -> {stream_reset, internal_error};
%% H3_INTERNAL_ERROR.
expected(cut, h3) -> {stream_reset, 16#102};
expected(Answer, _Protocol) -> Answer.

%% An exit on purpose is no crash to report: over HTTP/2 and HTTP/3 it ends the
%% stream, and the request stops.
exits_end_the_stream(Config) ->
    [
        ?assertEqual(
            {Protocol, {expected(cut, Protocol), [stop], []}},
            {Protocol, follow(Listener, ~"/exit")}
        )
     || {Protocol, _} = Listener <- listeners(Config), Protocol =/= h1
    ].

%% The call ends with its status, so the request ends well.
grpc_methods(Config) ->
    [
        begin
            {200, [stop], Reports} = follow(Listener, <<"/test.Crashes/", Method/binary>>, [
                {~"content-type", ~"application/grpc"}, {~"te", ~"trailers"}
            ]),
            ?assertMatch({_, [_]}, {{Method, Protocol}, Reports}),
            ?assertEqual({Method, Protocol, []}, {Method, Protocol, found(Reports)})
        end
     || {Protocol, _} = Listener <- listeners(Config),
        Protocol =/= h1,
        Method <- [~"returns", ~"raises", ~"streams", ~"reads", ~"talks"]
    ].

websocket_callbacks(Config) ->
    {_, Listener} = lists:keyfind(h1, 1, listeners(Config)),
    [
        ?assertEqual({Path, []}, {Path, found(websocket_reports(Listener, Path))})
     || Path <- [~"/ws_return", ~"/ws_no_clause"]
    ].

websocket_reports({_, Port}, Path) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [
        ["GET ", Path, "?" ?QUERY " HTTP/1.1\r\nhost: localhost\r\ncookie: " ?COOKIE "\r\n"],
        "upgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-version: 13\r\n",
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Socket, 0, 5000),
    %% A masked text frame, "x".
    ok = gen_tcp:send(Socket, <<1:1, 0:3, 1:4, 1:1, 1:7, 0:32, "x">>),
    ok = ended(started()),
    Reports = reports(),
    ?assertMatch({_, [_]}, {Path, Reports}),
    _ = events(),
    ok = gen_tcp:close(Socket),
    Reports.

%% `log => #{redact => false}` logs the values, with every size.
values_when_asked_for(_Config) ->
    Paths = [
        ~"/no_match", ~"/no_clause", ~"/elixir_key", ~"/gleam_let_assert", ~"/stream", ~"/send"
    ],
    [
        begin
            {Name, _} =
                Address = start(
                    values_shown, Protocol, #{log => #{redact => false, max_crash_size => Size}}
                ),
            Listener = {Protocol, Address},
            [
                begin
                    {_, [exception], [_] = Reports} = follow(Listener, Path),
                    ?assertEqual(
                        {Protocol, Path, [cookie, query]}, {Protocol, Path, found(Reports)}
                    )
                end
             || Path <- Paths
            ],
            _ = [grpc_values(Listener) || Protocol =/= h1],
            _ = [
                ?assertEqual(
                    {Path, [cookie, query]}, {Path, found(websocket_reports(Address, Path))}
                )
             || Protocol =:= h1, Path <- [~"/ws_return", ~"/ws_no_clause"]
            ],
            ok = roadrunner:stop_listener(Name)
        end
     || Protocol <- [h1, h2c, h3], Size <- [50_000, infinity]
    ].

grpc_values({Protocol, _} = Listener) ->
    {200, [stop], [_] = Reports} = follow(Listener, ~"/test.Crashes/returns", [
        {~"content-type", ~"application/grpc"}, {~"te", ~"trailers"}
    ]),
    ?assertMatch({Protocol, [cookie | _]}, {Protocol, found(Reports)}).

%% The user's own event handler, which is given each request. Its crash and
%% the handler's are two reports.
event_handler(Config) ->
    [
        begin
            ok = roadrunner_event:put_handler(?MODULE),
            _ = ask(Listener, ~"/no_response"),
            Reports = [report(), report()],
            ?assertNotEqual(nomatch, binary:match(hd(Reports), ~"event handler crashed")),
            ?assertEqual({Protocol, []}, {Protocol, found(Reports)})
        end
     || {Protocol, _} = Listener <- listeners(Config)
    ].

%% A fault in Roadrunner itself, with a request in the connection's hands.
connection_processes(Config) ->
    crash_connections(Config, false).

%% A request, and a connection that ends after it, never come to the cleaning.
normal_ends_are_not_cleaned(Config) ->
    _ = erlang:trace_pattern({roadrunner_redact, '_', '_'}, true, [local]),
    _ = erlang:trace(new_processes, true, [call]),
    [
        begin
            {ok, Conn} = roadrunner_bench_client:open({127, 0, 0, 1}, Port, Protocol),
            ok = until(fun() -> connections(Listener) =/= [] end),
            [Pid] = connections(Listener),
            {ok, 200, _, _, Conn1} =
                roadrunner_bench_client:request(Conn, ~"GET", ~"/ok", [], <<>>),
            ok = roadrunner_bench_client:close(Conn1),
            ok = ended(Pid)
        end
     || {Protocol, {_, Port}} = Listener <- listeners(Config)
    ],
    _ = erlang:trace(new_processes, false, [call]),
    Delivered = erlang:trace_delivered(all),
    receive
        {trace_delivered, all, Delivered} -> ok
    end,
    _ = erlang:trace_pattern({roadrunner_redact, '_', '_'}, false, [local]),
    ?assertEqual([], cleanings()).

cleanings() ->
    receive
        %% It opens a secret for a call, and cleans only an error.
        {trace, _Pid, call, {roadrunner_redact, with_secret, _Args}} -> cleanings();
        {trace, _Pid, call, {roadrunner_redact, Function, _Args}} -> [Function | cleanings()]
    after 0 -> []
    end.

%% The process has slept before the request came. HTTP/2's stays awake while it
%% has a request; the others sleep again, and wake on what makes them crash.
hibernated_connection_processes(Config) ->
    crash_connections(Config, true).

crash_connections(Config, Hibernated) ->
    [
        begin
            Client = connect(Listener),
            ok = until(fun() -> connections(Listener) =/= [] end),
            [Pid] = connections(Listener),
            Mon = monitor(process, Pid),
            _ = Hibernated andalso until(fun() -> rests(Pid, true) end),
            ok = begin_request(Client),
            Asleep = Hibernated andalso Protocol =/= h2c,
            ok = until(fun() -> received(Pid) andalso rests(Pid, Asleep) end),
            Broken = broken(Protocol, Pid),
            ok = send(Pid, Broken, Asleep),
            receive
                {'DOWN', Mon, process, Pid, {_Reason, [_ | _] = Stack}} ->
                    %% Cleaned already, as cleaning it changes nothing.
                    ?assertEqual(
                        {Protocol, roadrunner_event:without_args(Stack)}, {Protocol, Stack}
                    )
            after 5000 -> ct:fail({not_crashed, Protocol})
            end,
            ?assertEqual({Protocol, []}, {Protocol, found([report()])}),
            ok = close(Client)
        end
     || {Protocol, _} = Listener <- listeners(Config)
    ].

%% An HTTP/1.1 connection that slept after a request, and crashes with what
%% wakes it among the arguments of a call.
connection_woken_between_requests(Config) ->
    [Listener] = [Listener || {h1, _} = Listener <- listeners(Config)],
    Client = connect(Listener),
    [Pid] = connections(Listener),
    ok = until(fun() -> rests(Pid, true) end),
    {links, Links} = process_info(Pid, links),
    [Socket] = [Port || Port <- Links, is_port(Port)],
    Mon = monitor(process, Pid),
    Pid ! {tcp, Socket, {no_binary, <<?COOKIE ?QUERY>>}},
    receive
        {'DOWN', Mon, process, Pid, {_Reason, [_ | _] = Stack}} ->
            ?assertEqual(roadrunner_event:without_args(Stack), Stack)
    after 5000 -> ct:fail(not_crashed)
    end,
    ?assertEqual([], found([report()])),
    ok = close(Client).

%% With another message that the process has not taken when it crashes. A
%% process that hibernates does not always wake after `resume_process/1`, so
%% there the other one comes first; HTTP/3's loop leaves it in the mailbox.
send(Pid, Broken, true) ->
    Pid ! {unread, <<?COOKIE ?QUERY>>},
    Pid ! Broken,
    ok;
send(Pid, Broken, false) ->
    true = erlang:suspend_process(Pid),
    Pid ! Broken,
    Pid ! {unread, <<?COOKIE ?QUERY>>},
    true = erlang:resume_process(Pid),
    ok.

connect({h1, {_, Port}}) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    %% One request is served, which leaves its logger metadata.
    ok = gen_tcp:send(Socket, ?SERVED),
    {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Socket, 0, 5000),
    {socket, Socket};
connect({Protocol, {_, Port}}) ->
    Test = self(),
    Client = spawn(fun() ->
        {ok, Conn} = roadrunner_bench_client:open({127, 0, 0, 1}, Port, Protocol),
        Test ! {connected, self()},
        receive
            begin_request -> request(Conn, ~"/wait", [])
        end
    end),
    receive
        {connected, Client} -> {process, Client}
    after 5000 -> ct:fail({not_connected, Protocol})
    end.

%% Half a request over HTTP/1.1, whose connection process runs the handler
%% itself; over the others a request that is not answered to its end.
begin_request({socket, Socket}) ->
    gen_tcp:send(Socket, ?HALF);
begin_request({process, Client}) ->
    true = register(?MODULE, self()),
    Client ! begin_request,
    receive
        request_under_way -> ok
    after 5000 -> ct:fail(no_request)
    end,
    true = unregister(?MODULE),
    ok.

close({socket, Socket}) ->
    gen_tcp:close(Socket);
close({process, Client}) ->
    true = exit(Client, kill),
    ok.

%% The processes of connections by the label they have once a client is there.
connections({h1, _}) -> labelled(roadrunner_conn);
connections({h2c, _}) -> labelled(roadrunner_conn_loop_http2);
connections({h3, _}) -> labelled(roadrunner_conn_loop_http3).

labelled(Kind) ->
    [
        P
     || P <- processes(),
        Label <- [proc_lib:get_label(P)],
        is_tuple(Label),
        element(1, Label) =:= Kind
    ].

%% Whether the process has dealt with all that came and waits, asleep or not.
rests(Pid, Hibernated) ->
    [{status, Status}, {message_queue_len, Queued}, {current_function, Function}] =
        process_info(Pid, [status, message_queue_len, current_function]),
    Status =:= waiting andalso Queued =:= 0 andalso
        (Function =:= {erlang, hibernate, 3}) =:= Hibernated.

%% Over TCP, whether what the client sent has arrived.
received(Pid) ->
    {links, Links} = process_info(Pid, links),
    lists:all(
        fun(Socket) ->
            {ok, [{recv_oct, Bytes}]} = inet:getstat(Socket, [recv_oct]),
            Bytes >= iolist_size([?SERVED, ?HALF])
        end,
        [Port || Port <- Links, is_port(Port)]
    ).

until(Done) ->
    until(Done, erlang:monotonic_time(millisecond) + 5000).

until(Done, Deadline) ->
    case Done() of
        true ->
            ok;
        false ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            until(Done, Deadline)
    end.

%% What no process of ours sends, for a call that gets the state too.
broken(h1, Pid) ->
    {links, Links} = process_info(Pid, links),
    [Socket] = [Port || Port <- Links, is_port(Port)],
    {tcp, Socket, no_binary};
broken(h2c, _Pid) ->
    {timeout, make_ref(), {roadrunner_conn_loop_http2, no_timer}};
broken(h3, Pid) ->
    {roadrunner_conn_loop_http3, _Name, Conn} = proc_lib:get_label(Pid),
    {quic, Conn, {stream_data, 4, no_binary, false}}.

%% =============================================================================
%% What crashes
%% =============================================================================

handle(#{path := ~"/own_error"} = Req) ->
    error({my_error, Req});
handle(#{path := ~"/cowboy_return"} = Req) ->
    {ok, Req, state};
handle(#{path := ~"/no_response"} = Req) ->
    {ok, Req};
handle(#{path := ~"/request_as_headers"} = Req) ->
    {{200, Req, ~"x"}, Req};
handle(#{path := ~"/request_as_body"} = Req) ->
    {{200, [], Req}, Req};
handle(#{path := ~"/ok"} = Req) ->
    {{200, [], ~"ok"}, Req};
handle(#{path := ~"/no_fun"} = Req) ->
    {{stream, 200, [], Req}, Req};
handle(#{path := ~"/bad_cookie"} = Req) ->
    {{200, [{~"set-cookie", roadrunner_cookie:serialize(~"a", secrets(Req), #{})}], ~""}, Req};
handle(#{path := ~"/erpc"} = Req) ->
    erpc:call(node(), fun() -> a = hidden(Req) end);
handle(#{path := ~"/call"} = Req) ->
    gen_server:call(nobody_has_this_name, {find, Req});
handle(#{path := ~"/stream_call"} = Req) ->
    Fun = fun(Send) ->
        _ = Send(~"some", nofin),
        gen_server:call(nobody_has_this_name, {find, Req})
    end,
    {{stream, 200, [], Fun}, Req};
handle(#{path := ~"/json"} = Req) ->
    {{200, [], json:encode({ok, Req})}, Req};
%% `req.user` in Elixir, and exceptions as Elixir raises them.
handle(#{path := ~"/elixir_key"} = Req) ->
    error({badkey, user, Req});
handle(#{path := ~"/elixir_exception"} = Req) ->
    error(exception('Elixir.KeyError', #{key => user, term => Req, message => nil}));
handle(#{path := ~"/elixir_plug"} = Req) ->
    Cause = exception('Elixir.Jason.DecodeError', #{data => secrets(Req), position => 0}),
    error(
        exception('Elixir.Plug.Conn.WrapperError', #{
            conn => Req, kind => error, reason => Cause, stack => []
        })
    );
%% `let assert` and `assert` in Gleam.
handle(#{path := ~"/gleam_let_assert"} = Req) ->
    error(#{
        gleam_error => let_assert,
        message => ~"Pattern match failed, no pattern matched the value.",
        file => ~"src/app.gleam",
        module => ~"app",
        function => ~"handle",
        line => 7,
        value => Req
    });
handle(#{path := ~"/gleam_assert"} = Req) ->
    error(#{
        gleam_error => assert,
        message => ~"Assertion failed.",
        file => ~"src/app.gleam",
        module => ~"app",
        function => ~"handle",
        line => 7,
        kind => binary_operator,
        operator => '==',
        left => #{kind => expression, value => Req, start => 1, 'end' => 2},
        right => #{kind => literal, value => secrets(Req), start => 3, 'end' => 4}
    });
handle(#{path := ~"/bad_trailer"} = Req) ->
    {{stream, 200, [], fun(Send) -> Send(~"some", {fin, [{~"x-a", secrets(Req)}]}) end}, Req};
handle(#{path := ~"/send_caught"} = Req) ->
    %% The crash of the response's writer, with a body that is none.
    Fun = fun(Req1) ->
        try
            roadrunner_send:reply(200, [], Req1, Req1)
        catch
            error:_ -> Req1
        end
    end,
    {{send, [], Fun}, Req};
handle(#{path := ~"/send_stream"} = Req) ->
    {{send, [], fun(Req1) -> only_a({begun(Req1), Req1}) end}, Req};
handle(#{path := ~"/send_stream_return"} = Req) ->
    {{send, [], fun(Req1) -> {begun(Req1), Req1} end}, Req};
handle(#{path := ~"/no_clause"} = Req) ->
    only_a(Req);
handle(#{path := ~"/no_match"} = Req) ->
    a = hidden(Req);
handle(#{path := ~"/thrown"} = Req) ->
    throw({nocatch, Req});
handle(#{path := ~"/stream"} = Req) ->
    {{stream, 200, [], fun(Send) -> only_a({Req, Send(~"some", nofin)}) end}, Req};
handle(#{path := ~"/trailers"} = Req) ->
    {{stream, 200, [], fun(Send) -> Send(~"some", {fin, Req}) end}, Req};
handle(#{path := ~"/exit"} = Req) ->
    Fun = fun(Send) ->
        _ = Send(~"some", nofin),
        exit({shutdown, Req})
    end,
    {{stream, 200, [], Fun}, Req};
handle(#{path := ~"/loop"} = Req) ->
    _ = self() ! go,
    {{loop, 200, [], Req}, Req};
handle(#{path := ~"/send"} = Req) ->
    {{send, [], fun only_a/1}, Req};
handle(#{path := ~"/send_return"} = Req) ->
    {{send, [], fun(Req1) -> {wrong, Req1} end}, Req};
handle(#{path := ~"/wait"} = Req) ->
    ?MODULE ! request_under_way,
    {{loop, 200, [], Req}, Req};
handle(#{path := <<"/ws", _/binary>> = Path} = Req) ->
    {{websocket, ?MODULE, {Path, Req}}, Req}.

handle_info(go, _Push, Req) -> only_a(Req);
handle_info({roadrunner_disconnect, _Reason}, _Push, Req) -> {stop, Req}.

only_a(a) -> ok.

exception(Module, Fields) -> Fields#{'__struct__' => Module, '__exception__' => true}.

%% The start of a streamed response.
begun(Req) ->
    {ok, Send} = roadrunner_send:stream(200, [], Req),
    Send(~"some", nofin).

%% What came with the request, with a line break that no header may have.
secrets(#{headers := Headers} = Req) ->
    {_, Cookie} = lists:keyfind(~"cookie", 1, Headers),
    <<Cookie/binary, (roadrunner_req:qs(Req))/binary, "\r\n">>.

hidden(Term) -> binary_to_term(term_to_binary(Term)).

returns(_Message, Stream) -> {wrong, Stream}.
raises(_Message, Stream) -> only_a(Stream).
streams(_Message, Stream) -> {wrong, Stream}.
reads(Stream) -> {wrong, Stream}.
talks(Stream) -> {wrong, Stream}.

handle_event(request_start, Req) -> a = hidden(Req);
handle_event(_Event, _Data) -> ok.

init(State) -> {ok, State}.

handle_frame(_Frame, {~"/ws_return", _Req} = State) -> {wrong, State};
handle_frame(_Frame, State) -> only_a(State).

%% =============================================================================
%% Helpers
%% =============================================================================

start(Case, Protocol) -> start(Case, Protocol, #{}).

start(Case, Protocol, Opts) ->
    Name = list_to_atom(lists:concat([Case, "_", Protocol])),
    {ok, _} = roadrunner:start_listener(
        Name,
        (maps:merge(protocol_opts(Protocol), Opts))#{
            port => 0,
            ip => {127, 0, 0, 1},
            hibernate_after => hibernate_after(Case),
            %% Half a request may stay one.
            min_bytes_per_second => 0,
            routes => routes(Protocol)
        }
    ),
    Port =
        case Protocol of
            h3 -> roadrunner_listener:quic_port(Name);
            _ -> roadrunner_listener:port(Name)
        end,
    {Name, Port}.

hibernate_after(hibernated_connection_processes) -> 10;
hibernate_after(connection_woken_between_requests) -> 10;
hibernate_after(_Case) -> infinity.

protocol_opts(h1) ->
    #{protocols => [{http1, #{active => 16}}]};
protocol_opts(h2c) ->
    #{protocols => [http2], body_buffering => manual};
protocol_opts(h3) ->
    #{protocols => [http3], tls => roadrunner_test_certs:server_opts(), body_buffering => manual}.

routes(h1) ->
    [{~"/*path", ?MODULE, undefined}];
routes(_) ->
    Rpcs =
        #{
            atom_to_binary(Function) => #{
                function => Function, kind => Kind, input => bytes, output => bytes
            }
         || {Function, Kind} <- [
                {returns, unary},
                {raises, unary},
                {streams, server_stream},
                {reads, client_stream},
                {talks, bidi_stream}
            ]
        },
    roadrunner_grpc:routes(#{
        services => [#{name => ~"test.Crashes", module => ?MODULE, rpcs => Rpcs}]
    }) ++ routes(h1).

listeners(Config) -> proplists:get_value(listeners, Config).

%% The answer to a request, how it was reported to have ended, and all that was
%% logged until its process was gone.
follow(Listener, Path) -> follow(Listener, Path, []).

follow(Listener, Path, Headers) ->
    Answer = ask(Listener, Path, Headers),
    ok = ended(started()),
    {Answer, events(), reports()}.

started() ->
    receive
        {event, start, Pid} -> Pid
    after 5000 -> ct:fail(no_request)
    end.

%% What a process sent is here before its end is.
ended(Pid) ->
    Mon = monitor(process, Pid),
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    after 5000 -> ct:fail({still_there, Pid})
    end.

events() ->
    receive
        {event, Event, _Pid} -> [Event | events()]
    after 0 -> []
    end.

reports() ->
    receive
        {logged, Report} -> [Report | reports()]
    after 0 -> []
    end.

%% The status, or for a response that did not end as it should the stream's reset,
%% and `cut` over HTTP/1.1.
ask(Listener, Path) -> ask(Listener, Path, []).

ask({h1, {_, Port}}, Path, []) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [
        ["GET ", Path, "?" ?QUERY " HTTP/1.1\r\nhost: localhost\r\n"],
        "cookie: " ?COOKIE "\r\nconnection: close\r\n\r\n"
    ]),
    Answer = until_closed(Socket),
    ok = gen_tcp:close(Socket),
    case Answer of
        <<"HTTP/1.1 500", _/binary>> ->
            500;
        _ ->
            %% A chunked body that ended has its last chunk.
            case binary:match(Answer, ~"\r\n0\r\n") of
                nomatch ->
                    cut;
                _ ->
                    <<"HTTP/1.1 ", Status:3/binary, _/binary>> = Answer,
                    binary_to_integer(Status)
            end
    end;
ask({Protocol, {_, Port}}, Path, Headers) ->
    {ok, Conn} = roadrunner_bench_client:open({127, 0, 0, 1}, Port, Protocol),
    Answer = request(Conn, Path, Headers),
    ok = roadrunner_bench_client:close(Conn),
    case Answer of
        {ok, Status, _, _, _} -> Status;
        {error, Reason} -> Reason
    end.

request(Conn, Path, Headers) ->
    roadrunner_bench_client:request(
        Conn,
        ~"POST",
        <<Path/binary, "?" ?QUERY>>,
        [{~"cookie", <<?COOKIE>>} | Headers],
        <<0, 0:32>>
    ).

until_closed(Socket) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, Bytes} -> <<Bytes/binary, (until_closed(Socket))/binary>>;
        {error, closed} -> <<>>
    end.

%% The next report of an error.
report() ->
    receive
        {logged, Report} -> Report
    after 5000 -> ct:fail(nothing_logged)
    end.

%% Whether the secrets are there, as text or as numbers.
found(Reports) ->
    Clean = re:replace(Reports, "\\s", "", [global, {return, binary}]),
    lists:usort([
        Name
     || {Name, Secret} <- [{cookie, <<?COOKIE>>}, {query, <<?QUERY>>}],
        Way <- [Secret, lists:join($,, [integer_to_binary(Byte) || <<Byte>> <= Secret])],
        binary:match(Clean, iolist_to_binary(Way)) =/= nomatch
    ]).

%% Logger handler. Runs in the process that logs.
log(#{level := error, msg := Message, meta := Meta} = Event, #{config := Test}) ->
    Text = logger_formatter:format(Event, #{
        depth => unlimited, chars_limit => unlimited, single_line => false
    }),
    All = [Text, io_lib:format("~0p ~w", [{Message, Meta}, {Message, Meta}])],
    _ = Test ! {logged, unicode:characters_to_binary(All)},
    ok;
log(_Event, _Config) ->
    ok.

%% Telemetry handler. Runs in the process of the request.
event([roadrunner, request, Event], _Measurements, _Meta, Test) ->
    _ = Test ! {event, Event, self()},
    ok.
