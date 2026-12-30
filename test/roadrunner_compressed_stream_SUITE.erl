-module(roadrunner_compressed_stream_SUITE).
-moduledoc """
A compressed `{stream, ...}` response can be unpacked over each protocol, also
when its fun returns without a `fin`, for which the stream is ended.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([ended_by_the_fun/1, ended_for_the_fun/1, nothing_written/1]).
%% Handler callback.
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, Protocol} || Protocol <- [h1, h2c, h3]].

groups() ->
    Cases = [ended_by_the_fun, ended_for_the_fun, nothing_written],
    [{Protocol, Cases} || {group, Protocol} <- all()].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Protocol, Config) ->
    {ok, _} = roadrunner:start_listener(?MODULE, (opts(Protocol))#{
        port => 0, routes => ?MODULE, middlewares => [roadrunner_compress]
    }),
    [{protocol, Protocol}, {port, roadrunner_listener:port(?MODULE)} | Config].

end_per_group(_Protocol, _Config) ->
    ok = roadrunner:stop_listener(?MODULE).

opts(h1) -> #{};
opts(h2c) -> #{protocols => [http2]};
opts(h3) -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

handle(Req) ->
    Fun =
        case roadrunner_req:path(Req) of
            ~"/fin" ->
                fun(Send) ->
                    ok = Send(~"hello ", nofin),
                    ok = Send(~"world", fin)
                end;
            ~"/none" ->
                fun(Send) ->
                    ok = Send(~"hello ", nofin),
                    ok = Send(~"world", nofin)
                end;
            ~"/nothing" ->
                fun(_Send) -> ok end
        end,
    {{stream, 200, [], Fun}, Req}.

%% --- cases ---

ended_by_the_fun(Config) ->
    unpacks(Config, ~"/fin", ~"hello world").

ended_for_the_fun(Config) ->
    unpacks(Config, ~"/none", ~"hello world").

nothing_written(Config) ->
    unpacks(Config, ~"/nothing", ~"").

%% --- helpers ---

unpacks(Config, Path, Text) ->
    Port = ?config(port, Config),
    [
        ?assertEqual(Text, Unpack(get(?config(protocol, Config), Port, Path, Encoding)))
     || {Encoding, Unpack} <- [{~"gzip", fun zlib:gunzip/1}, {~"deflate", fun zlib:uncompress/1}]
    ].

get(h1, Port, Path, Encoding) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, [
        [~"GET ", Path, ~" HTTP/1.1\r\nhost: x\r\naccept-encoding: ", Encoding, ~"\r\n\r\n"]
    ]),
    [Head, Chunks] = binary:split(read(Sock), ~"\r\n\r\n"),
    ?assertNotEqual(nomatch, binary:match(Head, <<"content-encoding: ", Encoding/binary>>)),
    unchunk(Chunks);
get(Protocol, Port, Path, Encoding) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Protocol),
    {ok, 200, Headers, Body, Conn1} = roadrunner_bench_client:request(
        Conn, ~"GET", Path, [{~"accept-encoding", Encoding}], ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    ?assertEqual({~"content-encoding", Encoding}, lists:keyfind(~"content-encoding", 1, Headers)),
    Body.

read(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> <<Data/binary, (read(Sock))/binary>>;
        {error, closed} -> <<>>
    end.

%% The last chunk is empty and nothing follows it.
unchunk(~"0\r\n\r\n") ->
    <<>>;
unchunk(Chunks) ->
    [Hex, Rest] = binary:split(Chunks, ~"\r\n"),
    Size = binary_to_integer(Hex, 16),
    <<Data:Size/binary, "\r\n", More/binary>> = Rest,
    <<Data/binary, (unchunk(More))/binary>>.
