-module(roadrunner_stream_framing_SUITE).
-moduledoc """
How the body of a `{stream, ...}`, a `{loop, ...}` and the `stream/3` of a
`{send, ...}` fun is framed over HTTP/1.1 and for an HTTP/1.0 client.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    the_chunks_say_where_a_body_ends/1,
    an_http10_client_gets_no_chunks/1,
    a_response_without_content_keeps_its_length/1
]).
%% Handler callbacks.
-export([handle/1, handle_info/3]).

-define(HEADERS, [{~"content-type", ~"text/plain"}, {~"content-length", ~"9"}]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        the_chunks_say_where_a_body_ends,
        an_http10_client_gets_no_chunks,
        a_response_without_content_keeps_its_length
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0, routes => [{~"/:shape/:status", ?MODULE, undefined}]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_suite(_Config) ->
    ok = roadrunner:stop_listener(?MODULE).

%% --- handler ---

handle(Req) ->
    #{~"shape" := Shape, ~"status" := Status} = roadrunner_req:bindings(Req),
    {response(Shape, binary_to_integer(Status)), Req}.

response(~"stream", Status) ->
    {stream, Status, ?HEADERS, fun written/1};
response(~"coded", Status) ->
    %% As in headers that are passed on from another server.
    {stream, Status, [{~"transfer-encoding", ~"chunked"} | ?HEADERS], fun written/1};
response(~"over", Status) ->
    %% More than its headers say.
    {stream, Status, ?HEADERS, fun(Send) ->
        ok = Send(~"onetwoend", nofin),
        ok = Send(~"more", fin)
    end};
response(~"unended", Status) ->
    {stream, Status, ?HEADERS, fun(Send) -> ok = Send(~"onetwoend", nofin) end};
response(~"trailers", Status) ->
    {stream, Status, ?HEADERS, fun(Send) ->
        ok = Send(~"onetwo", nofin),
        ok = Send(~"end", {fin, [{~"x-sum", ~"1"}]})
    end};
response(~"send", Status) ->
    {send, [], fun(Req) ->
        {ok, Send} = roadrunner_send:stream(Status, ?HEADERS, Req),
        ok = written(Send),
        Req
    end};
response(~"loop", Status) ->
    self() ! [~"one", ~"", ~"two", ~"end"],
    {loop, Status, ?HEADERS, undefined}.

handle_info(Pieces, Push, State) ->
    _ = [ok = Push(Piece) || Piece <- Pieces],
    {stop, State}.

written(Send) ->
    ok = Send(~"one", nofin),
    ok = Send(~"", nofin),
    ok = Send(~"two", nofin),
    ok = Send(~"end", fin).

%% --- cases ---

the_chunks_say_where_a_body_ends(Config) ->
    %% A length of the handler's must not stand beside them (RFC 9112 §6.2), nor may a
    %% coding that it gave stand there twice. So the body is whole also when the length
    %% is wrong.
    _ = [
        begin
            {Status, Headers, Body} = ask(Config, ~"GET", [Shape, ~"/200"], ~"1.1"),
            ?assertEqual({~"200", [], [~"chunked"]}, {Status, lengths(Headers), codings(Headers)}),
            ?assertEqual({Shape, Content}, {Shape, unchunk(Body)})
        end
     || {Shape, Content} <- [{~"trailers", {~"onetwoend", ~"x-sum: 1\r\n"}} | shapes(~"")]
    ],
    ok.

an_http10_client_gets_no_chunks(Config) ->
    %% RFC 9112 §6.1. The body ends with the connection, and trailers have no place.
    _ = [
        begin
            {Status, Headers, Body} = ask(Config, ~"GET", [Shape, ~"/200"], ~"1.0"),
            ?assertEqual({~"200", [], []}, {Status, lengths(Headers), codings(Headers)}),
            ?assertEqual({Shape, Content}, {Shape, Body})
        end
     || {Shape, {Content, _}} <- [{~"trailers", {~"onetwoend", ~""}} | shapes(~"")]
    ],
    ok.

a_response_without_content_keeps_its_length(Config) ->
    %% It is that of the content a GET, or a 200, would have (RFC 9110 §8.6).
    _ = [
        begin
            {Status, Headers, _} = ask(Config, Method, [Shape, ~"/", Status], Version),
            ?assertEqual({Shape, [~"9"]}, {Shape, lengths(Headers)})
        end
     || {Method, Status} <- [{~"HEAD", ~"200"}, {~"GET", ~"304"}],
        Version <- [~"1.1", ~"1.0"],
        Shape <- [~"stream", ~"send", ~"loop"]
    ],
    ok.

%% --- helpers ---

shapes(Trailers) ->
    [{~"over", {~"onetwoendmore", Trailers}}] ++
        [
            {Shape, {~"onetwoend", Trailers}}
         || Shape <- [~"stream", ~"unended", ~"send", ~"loop", ~"coded"]
        ].

ask(Config, Method, Path, Version) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [Method, ~" /", Path, ~" HTTP/", Version, ~"\r\nhost: x\r\n\r\n"]),
    [Head, Body] = binary:split(read(Sock), ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Status:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    {Status, [list_to_tuple(binary:split(Line, ~": ")) || Line <- Lines], Body}.

read(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> <<Data/binary, (read(Sock))/binary>>;
        {error, closed} -> <<>>
    end.

lengths(Headers) -> proplists:get_all_values(~"content-length", Headers).

codings(Headers) -> proplists:get_all_values(~"transfer-encoding", Headers).

%% The body, and the trailers after its last chunk.
unchunk(<<"0\r\n", End/binary>>) ->
    Size = byte_size(End) - 2,
    <<Trailers:Size/binary, "\r\n">> = End,
    {~"", Trailers};
unchunk(Chunks) ->
    [Hex, Rest] = binary:split(Chunks, ~"\r\n"),
    Size = binary_to_integer(Hex, 16),
    <<Data:Size/binary, "\r\n", More/binary>> = Rest,
    {Body, Trailers} = unchunk(More),
    {<<Data/binary, Body/binary>>, Trailers}.
