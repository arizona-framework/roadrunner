-module(roadrunner_not_modified_SUITE).
-moduledoc """
A `304` made by Roadrunner names no `content-length`, over each protocol: one
is only allowed with the length of the `200` it stands for (RFC 9110 §8.6), and
a cache that takes over a `0` has an empty body for a page that has one. The
answers beside it keep theirs.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    static_file/1,
    static_file_in_memory/1,
    etag_middleware/1,
    empty_status/1,
    range_answers_keep_theirs/1
]).
%% Handler callback.
-export([handle/1]).

%% index.html is "<h1>Index</h1>", 14 bytes, and index.html.br 12.
-define(PAGE, ~"<h1>Index</h1>").
-define(BROTLI, ~"brotli-index").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, Protocol} || Protocol <- [h1, h1_tls, h2c, h2, h3]].

groups() ->
    Cases = [
        static_file,
        static_file_in_memory,
        etag_middleware,
        empty_status,
        range_answers_keep_theirs
    ],
    [{Protocol, Cases} || {group, Protocol} <- all()].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    File = filename:join(?config(priv_dir, Config), "index.html"),
    ok = file:write_file(File, ?PAGE),
    ok = file:write_file(File ++ ".br", ?BROTLI),
    %% A file is only held in memory when its last change is a while ago.
    [
        ok = file:change_time(Path, {{2026, 1, 1}, {0, 0, 0}})
     || Path <- [File, File ++ ".br"]
    ],
    [{file, File} | Config].

end_per_suite(_Config) ->
    ok.

init_per_group(Protocol, Config) ->
    File = ?config(file, Config),
    ok = roadrunner_static:cache_clear(),
    {ok, _} = roadrunner:start_listener(?MODULE, (opts(Protocol))#{
        port => 0,
        routes => [
            {~"/file", roadrunner_static, #{file => File}},
            {~"/held", roadrunner_static, #{file => File, cache_ttl_ms => infinity}},
            #{path => ~"/etag", handler => ?MODULE, middlewares => [roadrunner_etag]},
            {~"/status", ?MODULE, undefined}
        ]
    }),
    [{protocol, Protocol}, {port, roadrunner_listener:port(?MODULE)} | Config].

end_per_group(_Protocol, _Config) ->
    ok = roadrunner:stop_listener(?MODULE),
    ok = roadrunner_static:cache_clear().

opts(h1) -> #{};
opts(h2c) -> #{protocols => [http2]};
opts(h1_tls) -> #{tls => roadrunner_test_certs:server_opts()};
opts(h2) -> #{protocols => [http2], tls => roadrunner_test_certs:server_opts()};
opts(h3) -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

handle(Req) ->
    case roadrunner_req:path(Req) of
        ~"/etag" -> {roadrunner_resp:html(200, ?PAGE), Req};
        ~"/status" -> {roadrunner_resp:status(304, [{~"etag", ~"\"v1\""}]), Req}
    end.

%% --- cases ---

static_file(Config) ->
    revalidates(Config, ~"/file", []),
    %% A client that has the precompressed sibling.
    revalidates(Config, ~"/file", [{~"accept-encoding", ~"br"}]).

static_file_in_memory(Config) ->
    ?assertMatch({200, _, ?PAGE}, request(Config, ~"GET", ~"/held", [])),
    ?assertMatch(
        {200, _, ?BROTLI}, request(Config, ~"GET", ~"/held", [{~"accept-encoding", ~"br"}])
    ),
    ?assertEqual(byte_size(?PAGE) + byte_size(?BROTLI), roadrunner_static_cache:held()),
    revalidates(Config, ~"/held", []),
    revalidates(Config, ~"/held", [{~"accept-encoding", ~"br"}]).

etag_middleware(Config) ->
    revalidates(Config, ~"/etag", []).

empty_status(Config) ->
    [not_modified(request(Config, Method, ~"/status", [])) || Method <- [~"GET", ~"HEAD"]].

range_answers_keep_theirs(Config) ->
    [
        begin
            {206, Part, ~"<h1>"} = request(Config, ~"GET", Path, [{~"range", ~"bytes=0-3"}]),
            ?assertEqual(~"4", header(~"content-length", Part)),
            {416, None, ~""} = request(Config, ~"GET", Path, [{~"range", ~"bytes=99-"}]),
            ?assertEqual(~"0", header(~"content-length", None))
        end
     || Path <- [~"/file", ~"/held"]
    ].

%% --- helpers ---

%% A `200` with its length, for GET and HEAD, then the `304` for its tag.
revalidates(Config, Path, Headers) ->
    {200, Got, Body} = request(Config, ~"GET", Path, Headers),
    Length = integer_to_binary(byte_size(Body)),
    ?assertEqual(Length, header(~"content-length", Got)),
    {200, Head, ~""} = request(Config, ~"HEAD", Path, Headers),
    ?assertEqual(Length, header(~"content-length", Head)),
    ETag = header(~"etag", Got),
    [
        begin
            Answer = request(Config, Method, Path, [{~"if-none-match", ETag} | Headers]),
            not_modified(Answer),
            {304, NotModified, _} = Answer,
            %% What a 200 to the same request had (RFC 9110 §15.4.5).
            [
                ?assertEqual({Name, header(Name, Got)}, {Name, header(Name, NotModified)})
             || Name <- [~"etag", ~"vary"]
            ]
        end
     || Method <- [~"GET", ~"HEAD"]
    ].

not_modified({Status, Headers, Body}) ->
    ?assertEqual({304, undefined, ~""}, {Status, header(~"content-length", Headers), Body}).

header(Name, Headers) ->
    proplists:get_value(Name, Headers).

request(Config, Method, Path, Headers) ->
    request(?config(protocol, Config), ?config(port, Config), Method, Path, Headers).

%% HTTP/1.1 is read to the close, so a body that should not be there shows.
request(h1, Port, Method, Path, Headers) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, http1(Method, Path, Headers)),
    parse(read(fun() -> gen_tcp:recv(Sock, 0, 5000) end, <<>>));
request(h1_tls, Port, Method, Path, Headers) ->
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}, {verify, verify_none}], 5000
    ),
    ok = ssl:send(Sock, http1(Method, Path, Headers)),
    parse(read(fun() -> ssl:recv(Sock, 0, 5000) end, <<>>));
request(Protocol, Port, Method, Path, Headers) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Protocol),
    {ok, Status, Got, Body, Conn1} = roadrunner_bench_client:request(
        Conn, Method, Path, Headers, ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    {Status, Got, Body}.

http1(Method, Path, Headers) ->
    [
        [Method, ~" ", Path, ~" HTTP/1.1\r\nhost: x\r\nconnection: close\r\n"],
        [[Name, ~": ", Value, ~"\r\n"] || {Name, Value} <- Headers],
        ~"\r\n"
    ].

read(Recv, Acc) ->
    case Recv() of
        {ok, Data} -> read(Recv, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

parse(Reply) ->
    [Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Status:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    Headers = [
        begin
            [Name, Value] = binary:split(Line, ~": "),
            {Name, Value}
        end
     || Line <- Lines
    ],
    {binary_to_integer(Status), Headers, Body}.
