-module(roadrunner_request_counts_SUITE).
-moduledoc """
The request counts a listener keeps: `requests_served` in
`roadrunner_listener:info/1` counts every request parsed, on HTTP/1.1,
HTTP/2 and HTTP/3, and the `RequestsServed` an HTTP/1.1 connection
reports in `listener_conn_close` counts the same requests, whatever their
handler did: a request answered by the router (404, 405) or by a 500
for a crashed handler counts as one answered by its handler does.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([forward/4]).
-export([
    h1_counts_a_crashed_handler/1,
    h1_counts_router_answers/1,
    h1_counts_agree_over_keep_alive/1,
    h2_counts_every_request/1,
    h3_counts_every_request/1
]).

-define(MAX_FRAME_SIZE, 16384).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        h1_counts_a_crashed_handler,
        h1_counts_router_answers,
        h1_counts_agree_over_keep_alive,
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
    ok = telemetry:attach(
        {?MODULE, Case}, [roadrunner, listener, conn_close], fun ?MODULE:forward/4, self()
    ),
    [{listener, Case}, {port, roadrunner_listener:port(Case)} | Config].

end_per_testcase(Case, Config) ->
    ok = telemetry:detach({?MODULE, Case}),
    ok = roadrunner_listener:stop(?config(listener, Config)).

forward(Event, _Measurements, Metadata, Pid) ->
    Pid ! {Event, Metadata}.

listener_opts(h2_counts_every_request) ->
    #{port => 0, protocols => [http2], routes => routes()};
listener_opts(h3_counts_every_request) ->
    #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => routes()
    };
listener_opts(_H1) ->
    #{port => 0, routes => routes()}.

routes() ->
    [
        #{path => ~"/", handler => roadrunner_keepalive_handler, methods => [~"GET"]},
        {~"/crash", roadrunner_crashing_handler}
    ].

%% --- testcases ---

h1_counts_a_crashed_handler(Config) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, request(~"GET", ~"/")),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, recv_response(Sock)),
    ok = gen_tcp:send(Sock, request(~"GET", ~"/crash")),
    ?assertMatch(<<"HTTP/1.1 500", _/binary>>, recv_response(Sock)),
    ?assertMatch(#{requests_served := 2}, conn_close(Config)),
    ?assertEqual(2, listener_count(Config)),
    ok = gen_tcp:close(Sock).

h1_counts_router_answers(Config) ->
    %% A 404 and a 405 each end their connection.
    Sock1 = connect(Config),
    ok = gen_tcp:send(Sock1, request(~"GET", ~"/nowhere")),
    ?assertMatch(<<"HTTP/1.1 404", _/binary>>, recv_response(Sock1)),
    ?assertMatch(#{requests_served := 1}, conn_close(Config)),
    ok = gen_tcp:close(Sock1),
    Sock2 = connect(Config),
    ok = gen_tcp:send(Sock2, request(~"DELETE", ~"/")),
    ?assertMatch(<<"HTTP/1.1 405", _/binary>>, recv_response(Sock2)),
    ?assertMatch(#{requests_served := 1}, conn_close(Config)),
    ok = gen_tcp:close(Sock2),
    ?assertEqual(2, listener_count(Config)).

h1_counts_agree_over_keep_alive(Config) ->
    %% The connection's count and the listener's move together, request by
    %% request, up to a last one the router answers.
    Sock = connect(Config),
    lists:foreach(
        fun(N) ->
            ok = gen_tcp:send(Sock, request(~"GET", ~"/")),
            ?assertMatch(<<"HTTP/1.1 200", _/binary>>, recv_response(Sock)),
            ?assertEqual(N, listener_count(Config))
        end,
        lists:seq(1, 3)
    ),
    ok = gen_tcp:send(Sock, request(~"GET", ~"/nowhere")),
    ?assertMatch(<<"HTTP/1.1 404", _/binary>>, recv_response(Sock)),
    ?assertMatch(#{requests_served := 4}, conn_close(Config)),
    ?assertEqual(4, listener_count(Config)),
    ok = gen_tcp:close(Sock).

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

%% Waits for this testcase's listener only: a connection from an earlier
%% testcase can still fire its close event after the next one starts.
conn_close(Config) ->
    Listener = ?config(listener, Config),
    receive
        {[roadrunner, listener, conn_close], #{listener_name := Listener} = Metadata} -> Metadata
    after 5000 -> ct:fail(no_conn_close)
    end.

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

request(Method, Path) ->
    [Method, ~" ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"].

%% One response: its head, then the body its `content-length` gives.
recv_response(Sock) ->
    recv_response(Sock, <<>>).

recv_response(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Body] ->
            Length = content_length(Head),
            case byte_size(Body) of
                Length ->
                    Acc;
                Have when Have < Length ->
                    {ok, More} = gen_tcp:recv(Sock, Length - Have, 5000),
                    <<Acc/binary, More/binary>>
            end;
        [_Partial] ->
            {ok, More} = gen_tcp:recv(Sock, 0, 5000),
            recv_response(Sock, <<Acc/binary, More/binary>>)
    end.

content_length(Head) ->
    case re:run(Head, ~"(?i)\r\ncontent-length: *([0-9]+)", [{capture, [1], binary}]) of
        {match, [Length]} -> binary_to_integer(Length);
        nomatch -> 0
    end.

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
