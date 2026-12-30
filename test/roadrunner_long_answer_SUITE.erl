-module(roadrunner_long_answer_SUITE).
-moduledoc """
What the process that answers keeps alive while an answer lasts, over each protocol:
neither the request's body nor the first state of a loop or of a WebSocket session. The
process is made to collect, so what it still holds then is alive. The handler is
`roadrunner_long_answer_handler`.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    all/0,
    groups/0,
    init_per_group/2,
    end_per_group/2,
    init_per_testcase/2,
    end_per_testcase/2
]).
-export([
    loop_keeps_neither_the_request_nor_its_first_state/1,
    stream_does_not_keep_the_request/1,
    websocket_session_does_not_keep_its_first_state/1
]).

-define(H, roadrunner_long_answer_handler).
%% Under the flow control windows a client has at first.
-define(BODY, 60000).
-define(LARGE, 20000).

all() ->
    [{group, http1}, {group, http2}, {group, http3}].

groups() ->
    Each = [
        loop_keeps_neither_the_request_nor_its_first_state,
        stream_does_not_keep_the_request
    ],
    [
        {http1, [], [websocket_session_does_not_keep_its_first_state | Each]},
        {http2, [], Each},
        {http3, [], Each}
    ].

init_per_group(Protocol, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    [{protocol, Protocol} | Config].

end_per_group(_Protocol, _Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    Protocol = ?config(protocol, Config),
    Opts =
        case Protocol of
            http3 -> #{tls => roadrunner_test_certs:server_opts()};
            _ -> #{}
        end,
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{
        port => 0,
        protocols => [Protocol],
        routes => [
            {~"/loop", ?H, {loop, self()}},
            {~"/stream", ?H, {stream, self()}},
            {~"/ws", ?H, {ws, self()}}
        ]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

loop_keeps_neither_the_request_nor_its_first_state(Config) ->
    keeps_little(Config, ~"/loop").

stream_does_not_keep_the_request(Config) ->
    keeps_little(Config, ~"/stream").

websocket_session_does_not_keep_its_first_state(Config) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
    ?assert(held(begun()) < ?LARGE).

%% =============================================================================
%% Helpers
%% =============================================================================

keeps_little(Config, Path) ->
    Client = post(?config(protocol, Config), Config, Path),
    {Pid, ?BODY} = begun(),
    Ref = monitor(process, Pid),
    ?assert(held(Pid) < ?LARGE),
    Pid ! stop,
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(does_not_end)
    end,
    ok = close(Client).

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

%% One request with a body.
post(http1, Config, Path) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"POST ", Path, ~" HTTP/1.1\r\nHost: x\r\nContent-Length: 60000\r\n\r\n", body()
    ]),
    Sock;
post(http2, Config, Path) ->
    Sock = connect(Config),
    {Block, _} = roadrunner_http2_hpack:encode(
        fields(Path), roadrunner_http2_hpack:new_encoder(0)
    ),
    <<One:16000/binary, Two:16000/binary, Three:16000/binary, Four/binary>> = body(),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        roadrunner_http2_frame:encode({settings, 0, []}),
        roadrunner_http2_frame:encode_field_block(1, 4, iolist_to_binary(Block)),
        [data_frame(0, Part) || Part <- [One, Two, Three]],
        data_frame(1, Four)
    ]),
    Sock;
post(http3, Config, Path) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, ?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, fields(Path), false),
    ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, body(), true),
    {http3, Conn}.

close({http3, Conn}) ->
    _ = roadrunner_quic_test_h3:close(Conn),
    ok;
close(Sock) ->
    gen_tcp:close(Sock).

body() ->
    binary:copy(~"b", ?BODY).

fields(Path) ->
    [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":path", Path},
        {~":authority", ~"x"}
    ].

data_frame(Flags, Data) ->
    [<<(byte_size(Data)):24, 0, Flags, 1:32>>, Data].

begun() ->
    receive
        {begun, Pid} -> Pid;
        {begun, Pid, Size} -> {Pid, Size}
    after 5000 -> ct:fail(not_begun)
    end.

%% How many bytes of binaries are alive in a process.
held(Pid) ->
    %% Until it waits: what a call under way still holds is no matter.
    ok = waits(Pid, 100),
    true = erlang:garbage_collect(Pid),
    {binary, Held} = process_info(Pid, binary),
    lists:sum([Size || {_, Size, _} <- lists:usort(Held)]).

waits(_Pid, 0) ->
    ct:fail(never_waits);
waits(Pid, Tries) ->
    timer:sleep(20),
    case process_info(Pid, status) of
        {status, waiting} -> ok;
        _ -> waits(Pid, Tries - 1)
    end.
