-module(roadrunner_other_socket_SUITE).
-moduledoc """
Handler code runs in the connection's process on HTTP/1.1 and WebSocket, and
may open sockets of its own there. What such a socket sends is not the
client's: it is never parsed as a request, a body or a frame, and its end is
not the client's either.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    idle_connection/1,
    idle_connection_that_may_hibernate/1,
    idle_connection_reading_in_active_n/1,
    idle_connection_over_tls/1,
    body_read_leaves_it_to_the_handler/1,
    websocket_session_hands_it_to_the_handler/1,
    loop_response_hands_it_to_the_handler/1
]).
%% roadrunner_handler, for requests and for the loop response, and
%% roadrunner_ws_handler.
-export([handle/1, handle_info/3, handle_frame/2, handle_info/2]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        idle_connection,
        idle_connection_that_may_hibernate,
        idle_connection_reading_in_active_n,
        idle_connection_over_tls,
        body_read_leaves_it_to_the_handler,
        websocket_session_hands_it_to_the_handler,
        loop_response_hands_it_to_the_handler
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    true = register(?MODULE, self()),
    {ok, _} = roadrunner_listener:start_link(
        other_socket, (opts(Case))#{port => 0, routes => ?MODULE}
    ),
    Transport =
        case Case of
            idle_connection_over_tls -> ssl;
            _ -> gen_tcp
        end,
    {ok, Upstream} = Transport:listen(0, [
        binary, {active, false}, {ip, {127, 0, 0, 1}} | certs(Transport)
    ]),
    ok = persistent_term:put(?MODULE, {Transport, port(Transport, Upstream)}),
    [{transport, Transport}, {upstream, Upstream} | Config].

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase(?MODULE),
    ok = roadrunner_listener:stop(other_socket).

opts(idle_connection_that_may_hibernate) ->
    #{hibernate_after => 60000};
opts(idle_connection_reading_in_active_n) ->
    #{protocols => [{http1, #{active => 4}}]};
opts(idle_connection_over_tls) ->
    #{tls => roadrunner_test_certs:server_opts()};
opts(body_read_leaves_it_to_the_handler) ->
    #{body_buffering => manual, protocols => [{http1, #{active => 4}}]};
opts(_Case) ->
    #{}.

certs(gen_tcp) -> [];
certs(ssl) -> roadrunner_test_certs:server_opts().

port(gen_tcp, Listen) ->
    {ok, Port} = inet:port(Listen),
    Port;
port(ssl, Listen) ->
    {ok, {_, Port}} = ssl:sockname(Listen),
    Port.

idle_connection(Config) -> idle(Config).
idle_connection_that_may_hibernate(Config) -> idle(Config).
idle_connection_reading_in_active_n(Config) -> idle(Config).
idle_connection_over_tls(Config) -> idle(Config).

%% The other socket sends a request and closes while the connection waits for
%% the client's next one, which is then served like any other.
idle(Config) ->
    {Transport, Client, Other, Conn} = opened(Config, ~"/open", []),
    {ok, <<"HTTP/1.1 200", _/binary>>} = Transport:recv(Client, 0, 5000),
    ok = Transport:send(Other, ~"GET /hidden HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = until_all_taken(Conn),
    ok = Transport:close(Other),
    ok = until_all_taken(Conn),
    ok = Transport:send(Client, ~"GET /next HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, <<"HTTP/1.1 200", _/binary>>} = Transport:recv(Client, 0, 5000),
    ?assertEqual([~"/next"], all_served()).

body_read_leaves_it_to_the_handler(Config) ->
    {Transport, Client, Other, _Conn} = opened(
        Config, ~"/body", ~"Connection: close\r\nContent-Length: 5\r\n"
    ),
    ok = Transport:send(Other, ~"other"),
    receive
        other_is_in -> ok
    after 5000 -> error(no_message_of_the_other)
    end,
    ok = Transport:send(Client, ~"hello"),
    Answer = recv_all(Transport, Client),
    ?assertNotEqual(nomatch, binary:match(Answer, ~"hello other")).

websocket_session_hands_it_to_the_handler(Config) ->
    {Transport, Client, Other, _Conn} = opened(
        Config,
        ~"/ws",
        [
            ~"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n",
            ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        ]
    ),
    {ok, <<"HTTP/1.1 101", _/binary>>} = Transport:recv(Client, 0, 5000),
    %% A whole text frame, "evil!", as a client would send it.
    Frame = <<16#81, 16#85, 0, 0, 0, 0, "evil!">>,
    ok = Transport:send(Other, Frame),
    ok = got({info, Frame}),
    ok = Transport:close(Other),
    ok = got({info, closed}),
    ok = Transport:send(Client, <<16#81, 16#82, 0, 0, 0, 0, "ok">>),
    ok = got({frame, ~"ok"}).

loop_response_hands_it_to_the_handler(Config) ->
    {Transport, Client, Other, _Conn} = opened(Config, ~"/loop", []),
    ok = Transport:send(Other, ~"for the client"),
    Answer = recv_all(Transport, Client),
    ?assertNotEqual(nomatch, binary:match(Answer, ~"for the client")).

%% A request whose handler opens a socket to this process, that socket's other
%% end, and the connection's process.
opened(Config, Path, Headers) ->
    Transport = proplists:get_value(transport, Config),
    Upstream = proplists:get_value(upstream, Config),
    ClientOpts =
        case Transport of
            gen_tcp -> [];
            ssl -> [{verify, verify_none}]
        end,
    {ok, Client} = Transport:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(other_socket),
        [binary, {active, false}, {nodelay, true} | ClientOpts],
        5000
    ),
    ok = Transport:send(Client, [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n", Headers, ~"\r\n"]),
    Other = accept(Transport, Upstream),
    receive
        {opened, Conn} -> {Transport, Client, Other, Conn}
    after 5000 -> error(not_opened)
    end.

accept(gen_tcp, Upstream) ->
    {ok, Sock} = gen_tcp:accept(Upstream, 5000),
    Sock;
accept(ssl, Upstream) ->
    {ok, Pre} = ssl:transport_accept(Upstream, 5000),
    {ok, Sock} = ssl:handshake(Pre, 5000),
    Sock.

%% The connection got a message and waits again.
until_all_taken(Conn) ->
    1 = erlang:trace(Conn, true, ['receive']),
    ok = until_received(Conn),
    1 = erlang:trace(Conn, false, ['receive']),
    until_waiting(Conn).

%% One was in before the trace began, or comes now.
until_received(Conn) ->
    receive
        {trace, Conn, 'receive', _} -> ok
    after 500 -> ok
    end.

until_waiting(Conn) ->
    case process_info(Conn, [status, message_queue_len]) of
        [{status, waiting}, {message_queue_len, 0}] ->
            ok;
        undefined ->
            ok;
        _ ->
            erlang:yield(),
            until_waiting(Conn)
    end.

got(What) ->
    receive
        {session, What} -> ok
    after 5000 -> error({missing, What})
    end.

all_served() ->
    receive
        {served, Path} -> [Path | all_served()]
    after 0 -> []
    end.

recv_all(Transport, Sock) ->
    case Transport:recv(Sock, 0, 10000) of
        {ok, Data} -> <<Data/binary, (recv_all(Transport, Sock))/binary>>;
        {error, _Closed} -> ~""
    end.

%% --- handler ---

handle(#{target := ~"/open"} = Req) ->
    ok = open(),
    {{200, [], ~"ok"}, Req};
handle(#{target := ~"/body"} = Req) ->
    ok = open(),
    ok = until_in(),
    ?MODULE ! other_is_in,
    {ok, Body, Req2} = roadrunner_req:read_body(Req),
    receive
        {tcp, _, Other} -> {{200, [], iolist_to_binary([Body, ~" ", Other])}, Req2}
    after 0 -> {{500, [], ~"gone"}, Req2}
    end;
handle(#{target := ~"/ws"} = Req) ->
    ok = open(),
    {{websocket, ?MODULE, no_state}, Req};
handle(#{target := ~"/loop"} = Req) ->
    ok = open(),
    {{loop, 200, [], no_state}, Req};
handle(#{target := Path} = Req) ->
    _ = ?MODULE ! {served, Path},
    {{200, [], ~"ok"}, Req}.

open() ->
    {Transport, Port} = persistent_term:get(?MODULE),
    Opts =
        case Transport of
            gen_tcp -> [];
            ssl -> [{verify, verify_none}]
        end,
    {ok, _Sock} = Transport:connect({127, 0, 0, 1}, Port, [binary, {active, true} | Opts], 5000),
    ?MODULE ! {opened, self()},
    ok.

%% Wait until the other socket's message is in, and leave it there.
until_in() ->
    {messages, Messages} = process_info(self(), messages),
    case lists:keymember(tcp, 1, Messages) of
        true ->
            ok;
        false ->
            erlang:yield(),
            until_in()
    end.

handle_info({tcp, _, Bytes}, Push, State) ->
    _ = Push(Bytes),
    {stop, State}.

handle_frame(#{payload := Payload}, State) ->
    ?MODULE ! {session, {frame, iolist_to_binary(Payload)}},
    {ok, State}.

handle_info({tcp, _, Bytes}, State) ->
    ?MODULE ! {session, {info, Bytes}},
    {ok, State};
handle_info({tcp_closed, _}, State) ->
    ?MODULE ! {session, {info, closed}},
    {ok, State}.
