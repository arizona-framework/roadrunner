-module(roadrunner_announce_close_SUITE).
-moduledoc """
An HTTP/1.1 answer after which the connection closes says `connection: close`
(RFC 9112 §9.6), once, whoever asked for the close: the client, the handler, or
the server itself. One after which it stays open has no `connection` header.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    client_asks_for_the_close/1,
    client_asks_in_a_list/1,
    http10_client/1,
    http10_client_that_keeps_the_connection/1,
    kept_connection_says_nothing/1,
    handler_with_its_own_header/1,
    servers_own_answers/1,
    upgrade_says_nothing/1
]).
%% Handler callback.
-export([handle/1]).

-define(CLOSE, [~"close"]).
-define(ANSWERS, [~"/buffered", ~"/file", ~"/stream", ~"/no-content", ~"/send", ~"/send-file"]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, auto}, {group, manual}].

groups() ->
    Cases = [
        client_asks_for_the_close,
        client_asks_in_a_list,
        http10_client,
        http10_client_that_keeps_the_connection,
        kept_connection_says_nothing,
        handler_with_its_own_header,
        servers_own_answers,
        upgrade_says_nothing
    ],
    [{auto, Cases}, {manual, Cases}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Buffering, Config) ->
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0,
        body_buffering => Buffering,
        routes => [
            {~"/ws", roadrunner_ws_upgrade_handler, undefined},
            #{path => ~"/:answer", handler => ?MODULE, methods => [~"GET", ~"HEAD"]}
        ]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_group(_Buffering, _Config) ->
    ok = roadrunner:stop_listener(?MODULE).

handle(Req) ->
    {answer(roadrunner_req:path(Req)), Req}.

answer(~"/buffered") ->
    {200, [], ~"hello"};
answer(~"/file") ->
    {sendfile, 200, [{~"content-length", ~"5"}], {code:which(?MODULE), 0, 5}};
answer(~"/stream") ->
    {stream, 200, [], fun(Send) -> Send(~"hello", fin) end};
answer(~"/no-content") ->
    {204, [], ~""};
answer(~"/send") ->
    {send, [], fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"hello", Req),
        Req
    end};
answer(~"/send-file") ->
    {send, [], fun(Req) ->
        ok = roadrunner_send:file(
            200, [{~"content-length", ~"5"}], {code:which(?MODULE), 0, 5}, Req
        ),
        Req
    end};
answer(~"/own-close") ->
    {200, [{~"connection", ~"close"}], ~"hello"};
answer(~"/own-close-in-capitals") ->
    {200, [{~"connection", ~"Close"}], ~"hello"};
answer(~"/own-close-in-a-list") ->
    {200, [{~"connection", ~"x-hop, close"}], ~"hello"};
answer(~"/own-keep-alive") ->
    {200, [{~"connection", ~"keep-alive"}], ~"hello"}.

%% --- cases ---

client_asks_for_the_close(Config) ->
    [
        ?assertEqual(
            {Method, Path, ?CLOSE}, {Method, Path, closing(Config, Method, Path, ~"close")}
        )
     || Method <- [~"GET", ~"HEAD"], Path <- ?ANSWERS
    ].

client_asks_in_a_list(Config) ->
    ?assertEqual(?CLOSE, closing(Config, ~"GET", ~"/buffered", ~"TE, Close")),
    ?assertEqual(?CLOSE, closing(Config, ~"GET", ~"/buffered", ~"close, keep-alive")).

http10_client(Config) ->
    %% The answer says HTTP/1.1, where a connection stays open unless told.
    [
        ?assertEqual(
            {Path, ?CLOSE},
            {Path, until_closed(Config, [~"GET ", Path, ~" HTTP/1.0\r\nHost: x\r\n\r\n"])}
        )
     || Path <- ?ANSWERS
    ].

http10_client_that_keeps_the_connection(Config) ->
    kept(Config, ~"GET /buffered HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n").

kept_connection_says_nothing(Config) ->
    [
        kept(Config, [~"GET /buffered HTTP/1.1\r\nHost: x\r\n", Connection, ~"\r\n"])
     || Connection <- [~"", ~"Connection: keep-alive\r\n", ~"Connection: x-closed\r\n"]
    ].

handler_with_its_own_header(Config) ->
    [
        begin
            ?assertEqual({Path, Own}, {Path, closing(Config, ~"GET", Path, ~"close")}),
            %% The handler's own wish closes without the client's.
            ?assertEqual({Path, Own}, {Path, closing(Config, ~"GET", Path, ~"keep-alive")})
        end
     || {Path, Own} <- [
            {~"/own-close", [~"close"]},
            {~"/own-close-in-capitals", [~"Close"]},
            {~"/own-close-in-a-list", [~"x-hop, close"]}
        ]
    ],
    %% The connection closes all the same, so `close` goes first.
    ?assertEqual(
        [~"close", ~"keep-alive"], closing(Config, ~"GET", ~"/own-keep-alive", ~"close")
    ).

servers_own_answers(Config) ->
    [
        ?assertEqual(
            {Request, ?CLOSE},
            {Request, until_closed(Config, [Request, ~"Host: x\r\nConnection: close\r\n\r\n"])}
        )
     || Request <- [
            ~"GET /not/found HTTP/1.1\r\n",
            ~"DELETE /buffered HTTP/1.1\r\n",
            ~"GET /buffered HTTP/1.1\r\nExpect: more\r\n",
            ~"GET /buffered HTTP/1.1\r\nHost: y\r\n",
            %% A crash of the handler.
            ~"GET /unknown HTTP/1.1\r\n"
        ]
    ].

upgrade_says_nothing(Config) ->
    [
        begin
            Sock = connect(Config),
            ok = gen_tcp:send(Sock, [
                ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: ",
                Connection,
                ~"\r\nSec-WebSocket-Version: 13\r\n",
                ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
            ]),
            {ok, <<"HTTP/1.1 101 ", _/binary>> = Reply} = gen_tcp:recv(Sock, 0, 5000),
            ?assertEqual([~"upgrade"], connection(Reply)),
            ok = gen_tcp:close(Sock)
        end
     || Connection <- [~"Upgrade", ~"Upgrade, close"]
    ].

%% --- helpers ---

closing(Config, Method, Path, Connection) ->
    until_closed(Config, [
        [Method, ~" ", Path, ~" HTTP/1.1\r\nHost: x\r\nConnection: ", Connection, ~"\r\n\r\n"]
    ]).

%% The `connection` values of an answer the server closes after.
until_closed(Config, Request) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, Request),
    Reply = read_all(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    connection(Reply).

%% Two answers on one connection, neither with a `connection` header.
kept(Config, Request) ->
    Sock = connect(Config),
    [
        begin
            ok = gen_tcp:send(Sock, Request),
            Reply = read_hello(Sock, <<>>),
            ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Reply),
            ?assertEqual([], connection(Reply))
        end
     || _ <- [1, 2]
    ],
    ok = gen_tcp:close(Sock).

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

connection(Reply) ->
    [Head, _Body] = binary:split(Reply, ~"\r\n\r\n"),
    [
        Value
     || Line <- binary:split(Head, ~"\r\n", [global]),
        [Name, Value] <- [binary:split(Line, ~": ")],
        string:lowercase(Name) =:= ~"connection"
    ].

read_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> read_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

read_hello(Sock, Acc) ->
    case binary:match(Acc, ~"\r\n\r\nhello") of
        nomatch ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            read_hello(Sock, <<Acc/binary, Data/binary>>);
        _ ->
            Acc
    end.
