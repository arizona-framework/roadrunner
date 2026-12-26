-module(roadrunner_send_timeout_SUITE).
-moduledoc """
Listener `send_timeout`: a client that asks for a large response and reads
none of it has its connection closed, and its slot given back, once a send
has waited that long, whatever kind of response and protocol it is. A client
that reads gets everything, even one that reads a large write more slowly
than `send_timeout` allows for all of it.

The kernel enforces the timeout where it can, the emulator elsewhere. The
`emulator` group runs the same cases as on a system without the kernel's.
""".
-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    buffered_response_to_non_reader_closes/1,
    streamed_response_to_non_reader_closes/1,
    loop_response_to_non_reader_closes/1,
    sendfile_response_to_non_reader_closes/1,
    websocket_non_reader_closes/1,
    http2_non_reader_closes/1,
    tls_non_reader_closes/1,
    slow_steady_reader_is_not_closed/1,
    unix_socket_non_reader_closes/1,
    timeout_off_still_serves/1,
    invalid_values_refuse_to_start/1,
    socket_options_per_os/1,
    socket_backend_tells_of_a_timed_out_send/1,
    sliced_writes_arrive_whole_on_tcp/1,
    sliced_writes_arrive_whole_on_tls/1
]).

%% Far more than the kernel queues for a connection whose client has a
%% receive buffer of 4 KB: its send buffer grows to 4 MB on Linux.
-define(SIZE, 16 * 1024 * 1024).
-define(LISTENER, send_timeout_test).
-define(LISTEN_OS, {roadrunner_listener, listen_os}).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        {group, kernel},
        {group, emulator},
        unix_socket_non_reader_closes,
        timeout_off_still_serves,
        invalid_values_refuse_to_start,
        socket_options_per_os,
        socket_backend_tells_of_a_timed_out_send,
        sliced_writes_arrive_whole_on_tcp,
        sliced_writes_arrive_whole_on_tls
    ].

groups() ->
    Cases = [
        buffered_response_to_non_reader_closes,
        streamed_response_to_non_reader_closes,
        loop_response_to_non_reader_closes,
        websocket_non_reader_closes,
        http2_non_reader_closes,
        tls_non_reader_closes,
        slow_steady_reader_is_not_closed
    ],
    %% The emulator's timeout does not cover `sendfile`.
    [{kernel, [sendfile_response_to_non_reader_closes | Cases]}, {emulator, Cases}].

init_per_group(kernel, Config) ->
    case os:type() of
        {unix, linux} -> Config;
        _ -> {skip, no_tcp_user_timeout}
    end;
init_per_group(emulator, Config) ->
    ok = persistent_term:put(?LISTEN_OS, {{unix, freebsd}, {14, 0, 0}}),
    Config.

end_per_group(_Group, _Config) ->
    _ = persistent_term:erase(?LISTEN_OS),
    _ = persistent_term:erase({roadrunner_transport, slice_sends}),
    ok.

init_per_testcase(_Case, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    File = filename:join(?config(priv_dir, Config), "large.bin"),
    ok = file:write_file(File, binary:copy(~"y", ?SIZE)),
    [{file, File} | Config].

end_per_testcase(_Case, _Config) ->
    case whereis(?LISTENER) of
        undefined -> ok;
        _ -> roadrunner_listener:stop(?LISTENER)
    end.

%% =============================================================================
%% A client that reads nothing
%% =============================================================================

%% These requests keep the connection alive, and `keep_alive_timeout` is
%% 60 s: without the timeout the slot stays taken past the test's end.

buffered_response_to_non_reader_closes(Config) ->
    http1_non_reader_closes(Config, ~"/buffered").

streamed_response_to_non_reader_closes(Config) ->
    http1_non_reader_closes(Config, ~"/stream").

loop_response_to_non_reader_closes(Config) ->
    http1_non_reader_closes(Config, ~"/loop").

sendfile_response_to_non_reader_closes(Config) ->
    http1_non_reader_closes(Config, ~"/sendfile").

websocket_non_reader_closes(Config) ->
    Port = start(Config, #{send_timeout => 300}),
    {ok, Sock} = connect(Port, [{recbuf, 4096}]),
    ok = gen_tcp:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
    ?assertEqual(1, active()),
    %% A masked text frame, "hi" under a mask of zeros.
    ok = gen_tcp:send(Sock, <<16#81, 16#82, 0:32, "hi">>),
    ok = await_slot_back(),
    ok = gen_tcp:close(Sock).

http2_non_reader_closes(Config) ->
    %% Windows as large as they go, so only the socket holds the body back.
    Port = start(Config, #{send_timeout => 300, protocols => [http2]}),
    {ok, Sock} = connect(Port, [{recbuf, 4096}]),
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"http"},
            {~":authority", ~"x"},
            {~":path", ~"/buffered"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        roadrunner_http2_frame:encode({settings, 0, [{4, 16#7FFFFFFF}]}),
        roadrunner_http2_frame:encode({window_update, 0, 16#7FFFFFFF - 65535}),
        roadrunner_http2_frame:encode({headers, 1, 16#05, undefined, Block})
    ]),
    ok = await_taken_then_back(),
    ok = gen_tcp:close(Sock).

tls_non_reader_closes(Config) ->
    Port = start(Config, #{
        send_timeout => 300, tls => roadrunner_test_certs:server_opts(), protocols => [http1]
    }),
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        Port,
        [{verify, verify_none}, binary, {active, false}, {recbuf, 4096}],
        5000
    ),
    ok = ssl:send(Sock, ~"GET /buffered HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = await_slot_back(),
    ok = ssl:close(Sock).

unix_socket_non_reader_closes(Config) ->
    %% A Unix domain socket has no TCP options: the emulator's timeout.
    Path = filename:join("/tmp", "rr_send_timeout_" ++ os:getpid() ++ ".sock"),
    _ = file:delete(Path),
    _ = start(Config, #{send_timeout => 300, ip => {local, Path}}),
    {ok, Sock} = gen_tcp:connect({local, Path}, 0, [binary, {active, false}], 1000),
    ok = gen_tcp:send(Sock, ~"GET /buffered HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = await_taken_then_back(),
    ok = gen_tcp:close(Sock),
    _ = file:delete(Path),
    _ = persistent_term:erase({roadrunner_transport, slice_sends}),
    ok.

%% =============================================================================
%% A client that reads
%% =============================================================================

slow_steady_reader_is_not_closed(Config) ->
    %% The body takes far longer to read than `send_timeout`, but the client
    %% never stops taking bytes, so all of it comes, the last chunk too.
    Port = start(Config, #{send_timeout => 300}),
    {ok, Sock} = connect(Port, [{recbuf, 65536}]),
    ok = gen_tcp:send(Sock, ~"GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    Response = read_paced(Sock, []),
    ?assertMatch(
        {_, _},
        binary:match(Response, ~"\r\n3\r\nend\r\n0\r\n\r\n", [
            {scope, {?SIZE, byte_size(Response) - ?SIZE}}
        ])
    ),
    ok = gen_tcp:close(Sock).

timeout_off_still_serves(Config) ->
    Port = start(Config, #{send_timeout => infinity}),
    {ok, Sock} = connect(Port, []),
    ok = gen_tcp:send(Sock, ~"GET /sendfile HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    Response = read_all(Sock, []),
    [_Head, Body] = binary:split(Response, ~"\r\n\r\n"),
    ?assertEqual(?SIZE, byte_size(Body)),
    ok = gen_tcp:close(Sock).

%% =============================================================================
%% The option
%% =============================================================================

invalid_values_refuse_to_start(_Config) ->
    process_flag(trap_exit, true),
    lists:foreach(
        fun(Value) ->
            Result = roadrunner_listener:start_link(send_timeout_invalid, #{
                port => 0, send_timeout => Value, routes => roadrunner_hello_handler
            }),
            ?assertMatch({error, {{invalid_listener_opt, send_timeout, Value}, _Stack}}, Result)
        end,
        [0, 16#80000000, soon]
    ).

socket_options_per_os(_Config) ->
    Kernel = {raw, 6, 18, <<1000:32/native>>},
    Emulator = [{send_timeout, 1000}, {send_timeout_close, true}],
    Opts = #{send_timeout => 1000},
    Linux = fun(Version) -> roadrunner_listener:send_opts(Opts, {{unix, linux}, Version}) end,
    [?assertEqual([Kernel], Linux(V)) || V <- [{6, 1, 0}, {5, 11, 0}, {5, 10, 11}, {5, 4, 93}]],
    %% Kernels whose timeout does not close a client that reads nothing.
    [
        ?assertEqual([Kernel | Emulator], Linux(V))
     || V <- [{5, 10, 10}, {5, 4, 92}, {4, 19, 0}, "x"]
    ],
    ?assertEqual(Emulator, roadrunner_listener:send_opts(Opts, {{unix, darwin}, {24, 1, 0}})),
    ?assertEqual(Emulator, roadrunner_listener:send_opts(Opts, {{win32, nt}, {10, 0, 0}})),
    ?assertEqual(
        Emulator,
        roadrunner_listener:send_opts(Opts#{ip => {local, "x.sock"}}, {{unix, linux}, {6, 1, 0}})
    ),
    ?assertEqual(
        [{raw, 6, 18, <<60000:32/native>>}],
        roadrunner_listener:send_opts(#{}, {{unix, linux}, {6, 1, 0}})
    ),
    ?assertEqual(
        [], roadrunner_listener:send_opts(#{send_timeout => infinity}, {{unix, linux}, {5, 4, 0}})
    ).

socket_backend_tells_of_a_timed_out_send(_Config) ->
    %% That backend closes the socket and tells nobody, as the `inet` one
    %% before Erlang 29; a caller that ignores the result of a send waits for
    %% the message.
    {ok, L} = gen_tcp:listen(0, [
        {inet_backend, socket},
        binary,
        {active, false},
        {send_timeout, 200},
        {send_timeout_close, true}
    ]),
    {ok, Port} = inet:port(L),
    {ok, C} = connect(Port, [{recbuf, 4096}]),
    {ok, S} = gen_tcp:accept(L),
    %% Nor twice, where the socket has said so already.
    self() ! {tcp_closed, S},
    ?assertEqual(
        {error, timeout}, roadrunner_transport:send({gen_tcp, S}, binary:copy(~"x", ?SIZE))
    ),
    ok = told_once(S),
    ok = gen_tcp:close(C),
    ok = gen_tcp:close(L).

told_once(Sock) ->
    receive
        {tcp_closed, Sock} -> ok
    after 0 -> ct:fail(not_told)
    end,
    receive
        {tcp_closed, Sock} -> ct:fail(told_twice)
    after 0 -> ok
    end.

sliced_writes_arrive_whole_on_tcp(_Config) ->
    ok = roadrunner_transport:slice_sends([{send_timeout, 1000}]),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(L),
    {ok, C} = connect(Port, []),
    {ok, S} = gen_tcp:accept(L),
    lists:foreach(
        fun(Data) ->
            ok = roadrunner_transport:send({gen_tcp, S}, Data),
            Want = iolist_to_binary(Data),
            ?assertEqual({ok, Want}, gen_tcp:recv(C, byte_size(Want), 5000))
        end,
        sliced_data()
    ),
    ok = gen_tcp:close(C),
    ok = gen_tcp:close(S),
    ?assertEqual({error, closed}, roadrunner_transport:send({gen_tcp, S}, hd(sliced_data()))),
    _ = persistent_term:erase({roadrunner_transport, slice_sends}),
    ok = gen_tcp:close(L).

sliced_writes_arrive_whole_on_tls(_Config) ->
    ok = roadrunner_transport:slice_sends([{send_timeout, 1000}]),
    {ok, L} = ssl:listen(
        0, roadrunner_test_certs:server_opts() ++ [binary, {active, false}, {reuseaddr, true}]
    ),
    {ok, {_, Port}} = ssl:sockname(L),
    _ = spawn_link(fun() ->
        {ok, Pre} = ssl:transport_accept(L),
        {ok, S} = ssl:handshake(Pre),
        [ok = roadrunner_transport:send({ssl, S}, Data) || Data <- sliced_data()],
        receive
            stop -> ssl:close(S)
        end
    end),
    {ok, C} = ssl:connect(
        {127, 0, 0, 1}, Port, [{verify, verify_none}, binary, {active, false}], 5000
    ),
    Want = iolist_to_binary(sliced_data()),
    ?assertEqual({ok, Want}, ssl:recv(C, byte_size(Want), 5000)),
    _ = persistent_term:erase({roadrunner_transport, slice_sends}),
    ok = ssl:close(C),
    ok = ssl:close(L).

%% =============================================================================
%% Helpers
%% =============================================================================

%% iolists over one slice of 256 KB: binaries split across slices, bytes,
%% nested and empty lists, an improper tail, and exactly two slices.
sliced_data() ->
    [
        [1, 2, [~"ab", []], binary:copy(~"y", 300000), [[3 | ~"tail"]], binary:copy(~"z", 250000)],
        binary:copy(~"w", 2 * 262144),
        [binary:copy(~"v", 262143), 4, 5 | ~"end"]
    ].

http1_non_reader_closes(Config, Path) ->
    Port = start(Config, #{send_timeout => 300}),
    {ok, Sock} = connect(Port, [{recbuf, 4096}]),
    ok = gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
    ok = await_taken_then_back(),
    ok = gen_tcp:close(Sock).

start(Config, Extra) ->
    {ok, _} = roadrunner_listener:start_link(
        ?LISTENER,
        maps:merge(
            #{
                port => 0,
                routes => [
                    #{
                        path => ~"/:what",
                        handler => roadrunner_slow_reader_handler,
                        state => #{file => ?config(file, Config), size => ?SIZE}
                    }
                ]
            },
            Extra
        )
    ),
    case Extra of
        #{ip := {local, _}} -> 0;
        #{} -> roadrunner_listener:port(?LISTENER)
    end.

connect(Port, Opts) ->
    gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false} | Opts], 1000).

active() ->
    #{active_clients := Active} = roadrunner_listener:info(?LISTENER),
    Active.

%% The connection takes a slot, then gives it back. The suite's timetrap
%% ends the wait of a connection that stays.
await_taken_then_back() ->
    ok = await_active(1),
    await_slot_back().

await_slot_back() ->
    await_active(0).

await_active(Want) ->
    case active() of
        Want ->
            ok;
        _ ->
            receive
            after 10 -> await_active(Want)
            end
    end.

%% Everything until the server closes, with a pause of 2 ms between reads.
read_paced(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} ->
            receive
            after 2 -> ok
            end,
            read_paced(Sock, [Acc | Data]);
        {error, closed} ->
            iolist_to_binary(Acc)
    end.

read_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> read_all(Sock, [Acc | Data]);
        {error, closed} -> iolist_to_binary(Acc)
    end.
