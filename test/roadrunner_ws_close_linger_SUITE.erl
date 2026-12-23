-module(roadrunner_ws_close_linger_SUITE).
-moduledoc """
A WebSocket session the server closes lingers as an HTTP/1.1 close does
(`roadrunner_conn:linger/3`): frames the client sent after the one that
made the handler close can still be unread, or on their way, when the
session ends, and closing over them would reset the connection, which
can wipe the close frame before the client reads it. With the linger the
client reads the close frame and then the server's FIN.

A TLS client sees the same `closed` from `ssl:recv/3` either way, so each
case also traces the session's socket reads after the close: the linger
reads passively, whatever mode the session read with, until the
client's close.

The handler (`roadrunner_ws_close_handler`) waits on `go` before it
closes, so each case puts its extra frames on the wire while the session
is not reading.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    close_reaches_client_over_unread_frames/1,
    close_reaches_client_from_active_n_session/1,
    close_reaches_client_over_tls/1,
    close_reaches_client_from_active_n_session_over_tls/1,
    linger_ends_at_its_timeout/1,
    linger_over_the_cap_closes_at_once/1
]).

-define(H, roadrunner_ws_close_handler).
%% The close frame the handler sends: 4500, "bye".
-define(CLOSE_FRAME, <<16#88, 5, 4500:16, "bye">>).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        close_reaches_client_over_unread_frames,
        close_reaches_client_from_active_n_session,
        close_reaches_client_over_tls,
        close_reaches_client_from_active_n_session_over_tls,
        linger_ends_at_its_timeout,
        linger_over_the_cap_closes_at_once
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            #{
                port => 0,
                protocols => [{http1, #{linger_timeout => linger_timeout(Case)}}],
                routes => [{~"/ws", ?H, #{report => self(), opts => upgrade_opts(Case)}}]
            },
            listener_opts(Case)
        )
    ),
    [{port, roadrunner_listener:port(?MODULE)}, {transport, transport(Case)} | Config].

end_per_testcase(_Case, _Config) ->
    _ = erlang:trace_pattern({roadrunner_transport, recv, 3}, false, [local]),
    ok = roadrunner_listener:stop(?MODULE).

linger_timeout(linger_ends_at_its_timeout) -> 200;
linger_timeout(_Case) -> 60000.

listener_opts(linger_over_the_cap_closes_at_once) ->
    #{max_lingering => 1};
listener_opts(Case) ->
    case transport(Case) of
        ssl -> #{tls => roadrunner_test_certs:server_opts()};
        gen_tcp -> #{}
    end.

transport(Case) when
    Case =:= close_reaches_client_over_tls;
    Case =:= close_reaches_client_from_active_n_session_over_tls
->
    ssl;
transport(_Case) ->
    gen_tcp.

%% `{active, 100}`: the socket takes the extra frames into the mailbox and
%% is still armed when the session ends, so nothing is unread there and no
%% reset follows; what these cases guard is the linger's switch to a
%% passive socket, as a passive read of an armed one fails at once and
%% frames still on their way would then meet a closed socket.
upgrade_opts(Case) when
    Case =:= close_reaches_client_from_active_n_session;
    Case =:= close_reaches_client_from_active_n_session_over_tls
->
    #{active => 100};
upgrade_opts(close_reaches_client_over_tls) ->
    #{active => once};
upgrade_opts(_Case) ->
    #{}.

%% =============================================================================
%% Cases
%% =============================================================================

close_reaches_client_over_unread_frames(Config) ->
    %% A plain TCP session reading `once`: the frames sent while the
    %% handler holds the close are never read.
    close_reaches_client(Config).

close_reaches_client_from_active_n_session(Config) ->
    %% The session left the socket armed with `{active, N}`; the linger
    %% reads it passively all the same (the traced reads, not a reset,
    %% tell the two apart here).
    close_reaches_client(Config).

close_reaches_client_over_tls(Config) ->
    close_reaches_client(Config).

close_reaches_client_from_active_n_session_over_tls(Config) ->
    close_reaches_client(Config).

linger_ends_at_its_timeout(Config) ->
    %% A client that reads the close and the FIN but never closes: the
    %% connection lingers and closes at the 200 ms `linger_timeout`, which
    %% starts after the handler is let go.
    Start = erlang:monotonic_time(millisecond),
    {Sock, Session} = closed_by_server(Config),
    ?assertEqual({?CLOSE_FRAME, closed}, recv_close(gen_tcp, Sock)),
    _ = session_ended(Session),
    ?assert(erlang:monotonic_time(millisecond) - Start >= 200),
    ?assertMatch(#{lingering := 0, lingers_skipped := 0}, roadrunner_listener:info(?MODULE)),
    ok = gen_tcp:close(Sock).

linger_over_the_cap_closes_at_once(Config) ->
    %% `max_lingering => 1`: a closed session lingering for a client that
    %% does not close fills the budget, so the next closed session ends at
    %% once, and the count comes back when the first client closes.
    {Held, HeldSession} = closed_by_server(Config),
    ?assertEqual({?CLOSE_FRAME, closed}, recv_close(gen_tcp, Held)),
    ?assertMatch(
        #{max_lingering := 1, lingering := 1, lingers_skipped := 0},
        roadrunner_listener:info(?MODULE)
    ),
    {Sock, Session} = closed_by_server(Config),
    _ = session_ended(Session),
    ?assertMatch(#{lingering := 1, lingers_skipped := 1}, roadrunner_listener:info(?MODULE)),
    _ = gen_tcp:close(Sock),
    ok = gen_tcp:close(Held),
    _ = session_ended(HeldSession),
    ?assertMatch(#{lingering := 0, lingers_skipped := 1}, roadrunner_listener:info(?MODULE)).

%% =============================================================================
%% Helpers
%% =============================================================================

%% The handler closes with frames the client sent after the closing one
%% still unread, then the client reads the close frame and the server's
%% FIN, not a reset, and its close ends the 60 s linger.
close_reaches_client(Config) ->
    Transport = ?config(transport, Config),
    {Sock, Session} = closed_by_server(Config, fun trace_reads/1),
    ?assertEqual({?CLOSE_FRAME, closed}, recv_close(Transport, Sock)),
    ok = Transport:close(Sock),
    Pid = session_ended(Session),
    %% Every read after the close brought frames the client had sent,
    %% until the last one saw the client's close.
    Reads = traced_reads(Pid),
    ?assertMatch([_ | _], Reads),
    ?assertEqual({error, closed}, lists:last(Reads)),
    ?assertEqual([], [R || {error, _} = R <- lists:droplast(Reads)]).

%% Trace the session's socket reads with what each returned.
trace_reads(Session) ->
    1 = erlang:trace(Session, true, [call]),
    1 = erlang:trace_pattern(
        {roadrunner_transport, recv, 3}, [{'_', [], [{return_trace}]}], [local]
    ),
    ok.

%% What the traced reads of `Pid` returned, in order, once all the trace
%% messages of the ended session are in.
traced_reads(Pid) ->
    Ref = erlang:trace_delivered(Pid),
    receive
        {trace_delivered, Pid, Ref} -> ok
    end,
    collect_reads(Pid).

collect_reads(Pid) ->
    receive
        {trace, Pid, call, {roadrunner_transport, recv, _}} ->
            collect_reads(Pid);
        {trace, Pid, return_from, {roadrunner_transport, recv, 3}, {ok, _}} ->
            [ok | collect_reads(Pid)];
        {trace, Pid, return_from, {roadrunner_transport, recv, 3}, Result} ->
            [Result | collect_reads(Pid)]
    after 0 -> []
    end.

%% Upgrade, send the frame that makes the handler close, then, while the
%% handler holds the close, frames past any read buffer, and let the
%% handler close. Returns the client socket and the monitored session.
closed_by_server(Config) ->
    closed_by_server(Config, fun(_Session) -> ok end).

%% `Before` runs on the session pid before the handler is let go.
closed_by_server(Config, Before) ->
    Transport = ?config(transport, Config),
    Sock = upgrade(Transport, Config),
    Session = receive_session(),
    ok = Transport:send(Sock, masked(16#81, ~"close")),
    receive
        {closing, Session} -> ok
    after 5000 -> ct:fail(no_closing)
    end,
    ok = Transport:send(Sock, [masked16(16#82, binary:copy(~"x", 16000)) || _ <- lists:seq(1, 4)]),
    ok = Before(Session),
    Session ! go,
    {Sock, monitor(process, Session)}.

upgrade(Transport, Config) ->
    {ok, Sock} = connect(Transport, Config),
    ok = Transport:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, recv_head(Transport, Sock, <<>>)),
    Sock.

%% `exit_on_close` off: the server's FIN ends only the client's reading.
connect(gen_tcp, Config) ->
    gen_tcp:connect(
        {127, 0, 0, 1},
        ?config(port, Config),
        [binary, {active, false}, {exit_on_close, false}, {show_econnreset, true}],
        5000
    );
connect(ssl, Config) ->
    ClientOpts = [{verify, verify_none} | roadrunner_test_certs:client_opts()],
    ssl:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false} | ClientOpts], 5000
    ).

%% The 101's head; the session sends nothing before the close.
recv_head(Transport, Sock, Acc) ->
    case binary:match(Acc, ~"\r\n\r\n") of
        nomatch ->
            {ok, Data} = Transport:recv(Sock, 0, 5000),
            recv_head(Transport, Sock, <<Acc/binary, Data/binary>>);
        {At, 4} ->
            ?assertEqual(At + 4, byte_size(Acc)),
            Acc
    end.

%% Everything the server sends after the 101, and how the stream ended:
%% `closed` for a FIN, `econnreset` for a reset.
recv_close(Transport, Sock) ->
    recv_close(Transport, Sock, <<>>).

recv_close(Transport, Sock, Acc) ->
    case Transport:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_close(Transport, Sock, <<Acc/binary, Data/binary>>);
        {error, Reason} -> {Acc, Reason}
    end.

receive_session() ->
    receive
        {session, Pid} -> Pid
    after 5000 -> ct:fail(no_session)
    end.

session_ended(Ref) ->
    receive
        {'DOWN', Ref, process, Pid, normal} -> Pid
    after 5000 -> ct:fail(session_not_ended)
    end.

masked(OpByte, Payload) ->
    Key = <<1, 2, 3, 4>>,
    <<OpByte, (16#80 bor byte_size(Payload)), Key/binary, (mask(Key, Payload))/binary>>.

%% A masked client frame with a 16-bit payload length (126 to 65535 bytes).
masked16(OpByte, Payload) ->
    Key = <<1, 2, 3, 4>>,
    <<OpByte, (16#80 bor 126), (byte_size(Payload)):16, Key/binary, (mask(Key, Payload))/binary>>.

mask(Key, Payload) ->
    <<KeySlice:(byte_size(Payload))/binary, _/binary>> =
        binary:copy(Key, (byte_size(Payload) div 4) + 1),
    crypto:exor(Payload, KeySlice).
