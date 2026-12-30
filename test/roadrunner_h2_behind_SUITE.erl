-module(roadrunner_h2_behind_SUITE).
-moduledoc """
An HTTP/2 connection that is behind with its reading: its client did not read, so it
waited in a write. What the client sent in time meanwhile counts, whenever the
connection comes to it, although a timer has run out by then.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2, init_per_testcase/2, end_per_testcase/2]).
-export([
    a_body_that_came_in_time/1,
    a_body_that_the_kernel_holds/1,
    a_body_that_never_came/1,
    credit_that_came_in_time/1,
    credit_that_never_came/1,
    a_client_that_left_meanwhile/1
]).
%% Handler callback.
-export([handle/1]).

%% More than the kernel's buffers of both sides take.
-define(LARGE, 40_000_000).
-define(END_STREAM, 1).
-define(END_HEADERS, 4).

suite() ->
    [{timetrap, {seconds, 15}}].

all() ->
    [{group, tcp}, {group, tls}].

groups() ->
    Cases = [
        a_body_that_came_in_time,
        a_body_that_the_kernel_holds,
        a_body_that_never_came,
        credit_that_came_in_time,
        credit_that_never_came
    ],
    %% `ssl` ends the connection by itself once a client says that it leaves.
    [{tcp, Cases ++ [a_client_that_left_meanwhile]}, {tls, Cases}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Transport, Config) ->
    [{transport, Transport} | Config].

end_per_group(_Transport, _Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    Tls =
        case ?config(transport, Config) of
            tcp -> #{};
            tls -> #{tls => roadrunner_test_certs:server_opts()}
        end,
    {ok, _} = roadrunner:start_listener(?MODULE, Tls#{
        port => 0,
        routes => ?MODULE,
        %% The client of these cases sends many PINGs.
        protocols => [
            {http2, #{
                send_stall_timeout => 1000, ping_policy => false, control_frame_policy => false
            }}
        ],
        %% A body has one second to come.
        request_timeout => 0,
        keep_alive_timeout => 0
    }),
    Config.

end_per_testcase(_Case, _Config) ->
    ok = roadrunner:stop_listener(?MODULE).

handle(#{path := ~"/large"} = Req) ->
    {{200, [], binary:copy(~"x", ?LARGE)}, Req};
handle(#{path := ~"/hundred"} = Req) ->
    {{200, [], binary:copy(~"y", 100)}, Req};
handle(#{body := Body} = Req) ->
    {{200, [], Body}, Req}.

%% --- cases ---

a_body_that_came_in_time(Config) ->
    Client = client(Config),
    ok = send(Client, [headers(1, ?END_HEADERS, ~"POST", ~"/echo")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = not_read_any_more(Client),
    ok = send(Client, [frame(0, ?END_STREAM, 1, ~"hello")]),
    ok = timer_runs_out(unfinished_request),
    ?assertEqual({200, ~"hello"}, response(Client, 1)).

a_body_that_the_kernel_holds(Config) ->
    %% The time has run out first. What the connection was told since leaves the body unread.
    Client = client(Config),
    ok = send(Client, [headers(1, ?END_HEADERS, ~"POST", ~"/echo")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = timer_runs_out(unfinished_request),
    ok = not_read_any_more(Client),
    ok = send(Client, [frame(0, ?END_STREAM, 1, ~"hello")]),
    ?assertEqual({200, ~"hello"}, response(Client, 1)).

a_body_that_never_came(Config) ->
    Client = client(Config),
    ok = send(Client, [headers(1, ?END_HEADERS, ~"POST", ~"/echo")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = not_read_any_more(Client),
    ok = timer_runs_out(unfinished_request),
    ?assertMatch({408, _}, response(Client, 1)).

credit_that_came_in_time(Config) ->
    Client = client(Config),
    %% The stream has credit for 10 bytes of its response.
    ok = send(Client, [headers(1, ?END_HEADERS bor ?END_STREAM, ~"GET", ~"/hundred")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = not_read_any_more(Client),
    ok = send(Client, [window_update(1, 1000)]),
    ok = timer_runs_out(send_stall),
    ?assertEqual({200, binary:copy(~"y", 100)}, response(Client, 1)).

credit_that_never_came(Config) ->
    Client = client(Config),
    ok = send(Client, [headers(1, ?END_HEADERS bor ?END_STREAM, ~"GET", ~"/hundred")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = not_read_any_more(Client),
    ok = timer_runs_out(send_stall),
    ?assertEqual({reset, 8}, response(Client, 1)).

a_client_that_left_meanwhile(Config) ->
    %% It has said so, and the connection finds that out as it looks for what has come.
    Client = client(Config),
    ok = send(Client, [headers(1, ?END_HEADERS, ~"POST", ~"/echo")]),
    ok = answered(Client),
    ok = stuck_in_a_write(Client),
    ok = not_read_any_more(Client),
    Ref = monitor(process, connection()),
    ok = shutdown(Client),
    ok = timer_runs_out(unfinished_request),
    ok = until_closed(Client),
    receive
        {'DOWN', Ref, process, _Conn, Reason} -> ?assertEqual(normal, Reason)
    end.

%% --- the connection falls behind ---

%% The client asks for more than fits anywhere between the two and reads none of it. The next
%% write of the connection, the answer to a PING, waits until it does.
stuck_in_a_write(Client) ->
    Conn = connection(),
    ok = send(Client, [
        headers(3, ?END_HEADERS bor ?END_STREAM, ~"GET", ~"/large"), window_update(3, 100_000_000)
    ]),
    until(fun() -> unsent() > 1_000_000 end),
    ok = send(Client, [frame(6, 0, 0, ~"pingping")]),
    until(fun() ->
        {current_stacktrace, Stack} = process_info(Conn, current_stacktrace),
        lists:any(
            fun({Module, _, _, _}) -> lists:member(Module, [prim_inet, tls_sender, gen]) end, Stack
        )
    end).

%% Its socket gives it sixteen messages at a time. With one for each PING it is not told of
%% anything that comes behind them.
not_read_any_more(Client) ->
    Conn = connection(),
    ok = lists:foreach(
        fun(_) ->
            Before = messages(Conn),
            ok = send(Client, [frame(6, 0, 0, ~"pingping")]),
            until(fun() -> passive(Conn) orelse length(messages(Conn)) > length(Before) end)
        end,
        lists:seq(1, 20)
    ),
    true = passive(Conn),
    ok.

%% What the emulator holds for the client, whichever process has the socket.
unsent() ->
    Local = roadrunner_listener:port(?MODULE),
    lists:sum([
        Bytes
     || Port <- erlang:ports(),
        {ok, Local} =:= inet:port(Port),
        {ok, [{send_pend, Bytes}]} <- [inet:getstat(Port, [send_pend])]
    ]).

passive(Conn) ->
    lists:any(
        fun(Message) ->
            is_tuple(Message) andalso lists:member(element(1, Message), [tcp_passive, ssl_passive])
        end,
        messages(Conn)
    ).

messages(Conn) ->
    {messages, Messages} = process_info(Conn, messages),
    Messages.

timer_runs_out(Timer) ->
    Conn = connection(),
    until(fun() ->
        lists:any(
            fun
                ({timeout, _TRef, {_Loop, Which}}) -> Which =:= Timer;
                (_Other) -> false
            end,
            messages(Conn)
        )
    end).

connection() ->
    [Conn] = [
        Pid
     || Pid <- processes(), is_connection(proc_lib:get_label(Pid))
    ],
    Conn.

is_connection({roadrunner_conn_loop_http2, ?MODULE, _Peer}) -> true;
is_connection(_Label) -> false.

until(Done) ->
    case Done() of
        true ->
            ok;
        false ->
            receive
            after 5 -> until(Done)
            end
    end.

%% --- the client ---

client(Config) ->
    Port = roadrunner_listener:port(?MODULE),
    Client =
        case ?config(transport, Config) of
            tcp ->
                {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [
                    binary, {active, false}, {nodelay, true}
                ]),
                {gen_tcp, S};
            tls ->
                {ok, S} = ssl:connect({127, 0, 0, 1}, Port, [
                    binary,
                    {active, false},
                    {nodelay, true},
                    {verify, verify_none},
                    {alpn_advertised_protocols, [~"h2"]}
                ]),
                {ssl, S}
        end,
    _ = put(table, roadrunner_http2_hpack:new_decoder(4096)),
    ok = send(Client, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        frame(4, 0, 0, <<4:16, 10:32>>),
        window_update(0, 1_000_000_000)
    ]),
    Client.

send({Module, S}, Frames) -> Module:send(S, Frames).

%% It sends no more, but reads.
shutdown({Module, S}) -> Module:shutdown(S, write).

until_closed({Module, S} = Client) ->
    case Module:recv(S, 0) of
        {ok, _} -> until_closed(Client);
        {error, closed} -> ok
    end.

%% The connection has dealt with all that came before.
answered(Client) ->
    ok = send(Client, [frame(6, 0, 0, ~"answered")]),
    until_frame(Client, fun
        (6, 1, 0, ~"answered") -> true;
        (_, _, _, _) -> false
    end).

until_frame(Client, Is) ->
    {Type, Flags, Stream, Payload} = next_frame(Client),
    case Is(Type, Flags, Stream, Payload) of
        true -> ok;
        false -> until_frame(Client, Is)
    end.

%% What becomes of a stream: its status and body, or its error code.
response(Client, Stream) ->
    case get({ended, Stream}) of
        undefined ->
            _ = next_frame(Client),
            response(Client, Stream);
        {reset, _Code} = Reset ->
            Reset;
        whole ->
            {get({status, Stream}), iolist_to_binary(get({body, Stream}))}
    end.

%% Each frame counts for its stream when it comes, also while the test waits for something
%% else, and each block of headers changes how the next ones are read.
next_frame({Module, S}) ->
    {ok, <<Length:24, Type, Flags, _:1, Stream:31>>} = Module:recv(S, 9),
    Payload =
        case Length of
            0 ->
                ~"";
            _ ->
                {ok, Bytes} = Module:recv(S, Length),
                Bytes
        end,
    ok = came(Type, Stream, Payload),
    _ = Type < 2 andalso Flags band ?END_STREAM =:= 1 andalso put({ended, Stream}, whole),
    {Type, Flags, Stream, Payload}.

came(0, Stream, Data) ->
    _ = put({body, Stream}, [get({body, Stream}) | Data]),
    ok;
came(1, Stream, Block) ->
    {ok, [{~":status", Status} | _], Table} = roadrunner_http2_hpack:decode(Block, get(table)),
    _ = put(table, Table),
    _ = put({status, Stream}, binary_to_integer(Status)),
    _ = put({body, Stream}, []),
    ok;
came(3, Stream, <<Code:32>>) ->
    %% One behind a whole response asks the client to send no more.
    _ = get({ended, Stream}) =:= undefined andalso put({ended, Stream}, {reset, Code}),
    ok;
came(_Type, _Stream, _Payload) ->
    ok.

%% The method, http, the path and an authority, by names of HPACK's static table.
headers(Stream, Flags, Method, Path) ->
    Block =
        <<16#42, (byte_size(Method)), Method/binary, 16#86, 16#44, (byte_size(Path)), Path/binary,
            16#41, 1, "x">>,
    frame(1, Flags, Stream, Block).

window_update(Stream, Bytes) -> frame(8, 0, Stream, <<Bytes:32>>).

frame(Type, Flags, Stream, Payload) ->
    <<(byte_size(Payload)):24, Type, Flags, Stream:32, Payload/binary>>.
