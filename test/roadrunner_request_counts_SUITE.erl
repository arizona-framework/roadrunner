-module(roadrunner_request_counts_SUITE).
-moduledoc """
The request counts a listener keeps: `requests_served` in
`roadrunner_listener:info/1` counts every request parsed, on HTTP/1.1,
HTTP/2 and HTTP/3, whatever answered it: a request answered by the
router (404, 405) or by a 500 for a crashed handler counts as one
answered by its handler does.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    h2_counts_every_request/1,
    h3_counts_every_request/1
]).

-define(MAX_FRAME_SIZE, 16384).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        h2_counts_every_request,
        h3_counts_every_request
    ].

init_per_suite(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(Case, listener_opts(Case)),
    [{listener, Case}, {port, roadrunner_listener:port(Case)} | Config].

end_per_testcase(_Case, Config) ->
    ok = roadrunner_listener:stop(?config(listener, Config)).

listener_opts(h2_counts_every_request) ->
    #{port => 0, protocols => [http2], routes => routes()};
listener_opts(h3_counts_every_request) ->
    #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => routes()
    }.

routes() ->
    [
        #{path => ~"/", handler => roadrunner_keepalive_handler, methods => [~"GET"]},
        {~"/crash", roadrunner_crashing_handler}
    ].

%% --- testcases ---

h2_counts_every_request(Config) ->
    C0 = h2_open(Config),
    {200, C1} = h2_request(C0, 1, ~"GET", ~"/"),
    {404, C2} = h2_request(C1, 3, ~"GET", ~"/nowhere"),
    {405, C3} = h2_request(C2, 5, ~"DELETE", ~"/"),
    {500, #{sock := Sock}} = h2_request(C3, 7, ~"GET", ~"/crash"),
    ?assertEqual(4, listener_count(Config)),
    ok = gen_tcp:close(Sock).

h3_counts_every_request(Config) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, ?config(port, Config)),
    ?assertMatch({200, _, _}, h3_request(Conn, ~"GET", ~"/")),
    ?assertMatch({404, _, _}, h3_request(Conn, ~"GET", ~"/nowhere")),
    ?assertMatch({405, _, _}, h3_request(Conn, ~"DELETE", ~"/")),
    ?assertMatch({500, _, _}, h3_request(Conn, ~"GET", ~"/crash")),
    ?assertEqual(4, listener_count(Config)),
    _ = roadrunner_quic_test_h3:close(Conn),
    ok.

%% --- helpers ---

listener_count(Config) ->
    #{requests_served := Count} = roadrunner_listener:info(?config(listener, Config)),
    Count.

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

h3_request(Conn, Method, Path) ->
    Headers = [
        {~":method", Method},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ],
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, Headers),
    roadrunner_quic_test_h3:collect(Conn, StreamId).

%% A prior-knowledge h2c connection: the preface and empty SETTINGS.
h2_open(Config) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", roadrunner_http2_frame:encode({settings, 0, []})
    ]),
    #{
        sock => Sock,
        buf => <<>>,
        enc => roadrunner_http2_hpack:new_encoder(4096),
        dec => roadrunner_http2_hpack:new_decoder(4096)
    }.

%% One request with no body on `StreamId`, and its status once the
%% response's stream ends.
h2_request(#{sock := Sock, enc := Enc} = C, StreamId, Method, Path) ->
    Fields = [
        {~":method", Method},
        {~":scheme", ~"http"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ],
    {Block, Enc1} = roadrunner_http2_hpack:encode(Fields, Enc),
    %% END_STREAM | END_HEADERS.
    Frame = {headers, StreamId, 16#05, undefined, iolist_to_binary(Block)},
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode(Frame)),
    h2_response(C#{enc := Enc1}, StreamId, undefined).

h2_response(C0, StreamId, Status) ->
    case h2_next_frame(C0) of
        {{headers, StreamId, Flags, Headers}, C1} ->
            {_, S} = lists:keyfind(~":status", 1, Headers),
            h2_until_end(C1, StreamId, Flags, binary_to_integer(S));
        {{data, StreamId, Flags, _Data, _}, C1} ->
            h2_until_end(C1, StreamId, Flags, Status);
        {_Other, C1} ->
            h2_response(C1, StreamId, Status)
    end.

h2_until_end(C, StreamId, Flags, Status) ->
    case Flags band 16#01 of
        0 -> h2_response(C, StreamId, Status);
        _ -> {Status, C}
    end.

h2_next_frame(#{sock := Sock, buf := Buf, dec := Dec} = C) ->
    case roadrunner_http2_frame:parse(Buf, ?MAX_FRAME_SIZE) of
        {ok, {headers, StreamId, Flags, _Priority, Block}, Rest} ->
            {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
            {{headers, StreamId, Flags, Headers}, C#{buf := Rest, dec := Dec1}};
        {ok, Frame, Rest} ->
            {Frame, C#{buf := Rest}};
        _More ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            h2_next_frame(C#{buf := <<Buf/binary, Data/binary>>})
    end.
