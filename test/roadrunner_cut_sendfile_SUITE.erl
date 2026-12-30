-module(roadrunner_cut_sendfile_SUITE).
-moduledoc """
An HTTP/1.1 file response that cannot be sent to its end.

The client was told of more bytes than it gets, so nothing can follow on
the connection: it closes and gives its slot back at once, and a request
pipelined behind the file is not served.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    short_file_ends_the_connection/1,
    short_file_ends_the_tls_connection/1,
    file_cut_in_a_send_fun_ends_the_connection/1,
    file_cut_before_the_request_body_came_ends_the_connection/1
]).
-export([handle/1]).

%% The name of the process the case runs in.
-define(CLIENT, roadrunner_cut_sendfile_client).
-define(LARGE, 60_000_000).
-define(REQUEST(Path), "GET " Path " HTTP/1.1\r\nHost: x\r\n\r\n").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        short_file_ends_the_connection,
        short_file_ends_the_tls_connection,
        file_cut_in_a_send_fun_ends_the_connection,
        file_cut_before_the_request_body_came_ends_the_connection
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    File = filename:join(?config(priv_dir, Config), "short.txt"),
    ok = file:write_file(File, short()),
    [{file, File} | Config].

end_per_suite(_Config) ->
    _ = persistent_term:erase(?MODULE),
    ok.

init_per_testcase(Case, Config) ->
    ok = persistent_term:put(?MODULE, ?config(file, Config)),
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    Opts =
        case Case of
            short_file_ends_the_tls_connection ->
                Tls;
            file_cut_before_the_request_body_came_ends_the_connection ->
                %% No minimum rate: it would end the wait for the body first.
                Tls#{
                    body_buffering => manual, request_timeout => 60000, min_bytes_per_second => 0
                };
            _ ->
                #{}
        end,
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE, Opts#{port => 0, routes => ?MODULE, keep_alive_timeout => 60000}
    ),
    true = register(?CLIENT, self()),
    Config.

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

short_file_ends_the_connection(_Config) ->
    short_file_ends_the_connection(gen_tcp, []).

short_file_ends_the_tls_connection(_Config) ->
    short_file_ends_the_connection(ssl, [{verify, verify_none}]).

short_file_ends_the_connection(Transport, Opts) ->
    [
        begin
            Sock = connect(Transport, Opts),
            ok = Transport:send(Sock, Requests),
            Conn = served(~"/short"),
            [_Head, Body] = binary:split(recv_all(Transport, Sock), ~"\r\n\r\n"),
            ?assertEqual(short(), Body),
            ok = ended(Conn)
        end
     || Requests <- [[?REQUEST("/short")], [?REQUEST("/short"), ?REQUEST("/next")]]
    ].

file_cut_in_a_send_fun_ends_the_connection(_Config) ->
    %% The client resets the connection before the fun sends its file.
    Sock = connect(gen_tcp, []),
    ok = gen_tcp:send(Sock, [?REQUEST("/send"), ?REQUEST("/next")]),
    Conn = served(~"/send"),
    ok = inet:setopts(Sock, [{linger, {true, 0}}]),
    ok = gen_tcp:close(Sock),
    Conn ! send_file,
    ok = ended(Conn).

file_cut_before_the_request_body_came_ends_the_connection(Config) ->
    %% The fun's file is far over what the sockets hold and shrinks while it
    %% is sent, with most of the request body still to come.
    File = filename:join(?config(priv_dir, Config), "large.bin"),
    ok = resize(File, ?LARGE),
    ok = persistent_term:put(?MODULE, File),
    Sock = connect(ssl, [{verify, verify_none}]),
    ok = ssl:send(Sock, ~"POST /large HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nabc"),
    Conn = served(~"/large"),
    {ok, <<"HTTP/1.1 200", _/binary>> = Start} = ssl:recv(Sock, 0, 5000),
    ok = resize(File, 0),
    ?assert(byte_size(Start) + byte_size(recv_all(ssl, Sock)) < ?LARGE),
    ok = ended(Conn).

%% Too much for one write with the head, for which the file is read first.
short() -> binary:copy(~"abcdefgh", 2_500).

resize(File, Size) ->
    {ok, Fd} = file:open(File, [read, write, raw]),
    {ok, Size} = file:position(Fd, Size),
    ok = file:truncate(Fd),
    ok = file:close(Fd).

handle(#{target := Path} = Req) ->
    File = persistent_term:get(?MODULE),
    ?CLIENT ! {served, Path, self()},
    case Path of
        ~"/short" ->
            {{sendfile, 200, [{~"content-length", ~"30000"}], {File, 0, 30_000}}, Req};
        ~"/send" ->
            Fun = fun(Req2) ->
                receive
                    send_file -> ok
                end,
                _ = roadrunner_send:file(200, [{~"content-length", ~"8"}], {File, 0, 8}, Req2),
                Req2
            end,
            {{send, [], Fun}, Req};
        ~"/large" ->
            Size = integer_to_binary(?LARGE),
            Fun = fun(Req2) ->
                _ = roadrunner_send:file(
                    200, [{~"content-length", Size}], {File, 0, ?LARGE}, Req2
                ),
                Req2
            end,
            {{send, [], Fun}, Req};
        ~"/next" ->
            {{200, [], ~"next"}, Req}
    end.

connect(Transport, Opts) ->
    {ok, Sock} = Transport:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), [binary, {active, false} | Opts], 5000
    ),
    Sock.

recv_all(Transport, Sock) ->
    case Transport:recv(Sock, 0, 5000) of
        {ok, Data} -> <<Data/binary, (recv_all(Transport, Sock))/binary>>;
        {error, closed} -> ~""
    end.

%% The connection's process, which runs the handler.
served(Path) ->
    receive
        {served, Path, Conn} -> Conn
    after 5000 -> error({not_served, Path})
    end.

%% The process is gone long before the keep-alive timeout, its slot given
%% back, and it served nothing more.
ended(Conn) ->
    Ref = monitor(process, Conn),
    receive
        {'DOWN', Ref, process, Conn, _Reason} -> ok
    after 10000 -> error(still_running)
    end,
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(?MODULE)),
    receive
        {served, Path, Conn} -> error({served, Path})
    after 0 -> ok
    end.
