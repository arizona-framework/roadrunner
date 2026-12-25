-module(roadrunner_ws_upgrade_body_SUITE).
-moduledoc """
An upgrade request with a body: the session starts after the body, read by
the handler or not, so none of its bytes are taken for WebSocket frames
(RFC 9110 §7.8: the new protocol begins once the request is complete).
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([handle/1]).
-export([
    unread_body_is_no_frame/1,
    unread_chunked_body_is_no_frame/1,
    long_unread_body_is_no_frame/1,
    body_the_handler_read_is_no_frame/1,
    expected_body_is_asked_for_first/1,
    malformed_body_is_refused/1,
    body_after_a_failed_read_is_refused/1,
    oversized_body_is_refused_as_one/1,
    body_that_never_comes_times_out/1,
    refused_handshake_does_not_wait_for_the_body/1,
    refused_handshake_does_not_ask_for_the_body/1,
    handler_without_a_session_does_not_wait_for_the_body/1,
    session_does_not_keep_the_body/1
]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, returned}, {group, send}].

groups() ->
    Cases = [
        unread_body_is_no_frame,
        unread_chunked_body_is_no_frame,
        long_unread_body_is_no_frame,
        body_the_handler_read_is_no_frame,
        expected_body_is_asked_for_first,
        malformed_body_is_refused,
        body_after_a_failed_read_is_refused,
        oversized_body_is_refused_as_one,
        body_that_never_comes_times_out,
        refused_handshake_does_not_wait_for_the_body,
        refused_handshake_does_not_ask_for_the_body,
        handler_without_a_session_does_not_wait_for_the_body,
        session_does_not_keep_the_body
    ],
    [{returned, [], Cases}, {send, [], Cases}].

init_per_group(Group, Config) ->
    [{shape, Group} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    Timeout =
        case Case of
            body_that_never_comes_times_out -> 500;
            _ -> 30000
        end,
    {ok, _} = roadrunner_listener:start_link(Case, #{
        port => 0,
        request_timeout => Timeout,
        body_buffering => manual,
        routes => [{~"/*path", ?MODULE, ?config(shape, Config)}]
    }),
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(Case), [binary, {active, false}]
    ),
    [{listener, Case}, {sock, Sock} | Config].

end_per_testcase(_Case, Config) ->
    ok = gen_tcp:close(?config(sock, Config)),
    ok = roadrunner_listener:stop(?config(listener, Config)).

%% Upgrade to an echo session, at `/read` with the body read first, or at
%% `/nosession` to this module, which has no `handle_frame/2`.
handle(Req) ->
    Req1 =
        case roadrunner_req:path(Req) of
            ~"/read" ->
                case roadrunner_req:read_body(Req) of
                    {ok, _Body, Read} -> Read;
                    {error, _} -> Req
                end;
            _ ->
                Req
        end,
    Mod =
        case roadrunner_req:path(Req) of
            ~"/nosession" -> ?MODULE;
            _ -> roadrunner_ws_echo_handler
        end,
    case roadrunner_req:state(Req1) of
        returned ->
            {{websocket, Mod, no_state}, Req1};
        send ->
            {{send, [], fun(Req2) -> send_upgrade(Mod, Req2) end}, Req1}
    end.

send_upgrade(Mod, Req) ->
    _ = roadrunner_send:websocket(Mod, no_state, #{}, Req),
    Req.

%% Every body here is a whole frame, which an echo session would answer.

unread_body_is_no_frame(Config) ->
    Body = frame(~"body"),
    ok = send(Config, ~"/", [length_of(Body), ~"\r\n\r\n", Body, frame(~"first")]),
    ~"101" = status(Config),
    ?assertEqual(~"first", echoed(Config)).

unread_chunked_body_is_no_frame(Config) ->
    Body = frame(~"body"),
    ok = send(Config, ~"/", [
        ~"transfer-encoding: chunked\r\n\r\n",
        integer_to_binary(byte_size(Body), 16),
        ~"\r\n",
        Body,
        ~"\r\n0\r\n\r\n",
        frame(~"first")
    ]),
    ~"101" = status(Config),
    ?assertEqual(~"first", echoed(Config)).

%% Longer than the server takes in one read.
long_unread_body_is_no_frame(Config) ->
    Body = binary:copy(frame(~"body"), 20000),
    ok = send(Config, ~"/", [length_of(Body), ~"\r\n\r\n", Body, frame(~"first")]),
    ~"101" = status(Config),
    ?assertEqual(~"first", echoed(Config)).

body_the_handler_read_is_no_frame(Config) ->
    Body = frame(~"body"),
    ok = send(Config, ~"/read", [length_of(Body), ~"\r\n\r\n", Body, frame(~"first")]),
    ~"101" = status(Config),
    ?assertEqual(~"first", echoed(Config)).

%% RFC 9110 §7.8: a server that gets both `Upgrade` and
%% `Expect: 100-continue` sends the 100 before the 101.
expected_body_is_asked_for_first(Config) ->
    Body = frame(~"body"),
    ok = send(Config, ~"/", [length_of(Body), ~"\r\nexpect: 100-continue\r\n\r\n"]),
    ~"100" = status(Config),
    ok = gen_tcp:send(?config(sock, Config), [Body, frame(~"first")]),
    ~"101" = status(Config),
    ?assertEqual(~"first", echoed(Config)).

%% Where the body ends is unknown, so no session can start after it.
malformed_body_is_refused(Config) ->
    ok = send(Config, ~"/", ~"transfer-encoding: chunked\r\n\r\nzz\r\n"),
    ?assertEqual(~"400", status(Config)).

body_after_a_failed_read_is_refused(Config) ->
    ok = send(Config, ~"/read", ~"transfer-encoding: chunked\r\n\r\nzz\r\n"),
    ?assertEqual(~"400", status(Config)).

%% As in `auto` mode.
oversized_body_is_refused_as_one(Config) ->
    ok = send(Config, ~"/", ~"content-length: 20000000\r\n\r\n"),
    ?assertEqual(~"413", status(Config)).

body_that_never_comes_times_out(Config) ->
    ok = send(Config, ~"/", ~"content-length: 5\r\n\r\n"),
    ?assertEqual(~"408", status(Config)).

%% The body never comes: the answer does not need it.
refused_handshake_does_not_wait_for_the_body(Config) ->
    ok = send(Config, ~"/", ~"12", ~"content-length: 5\r\n\r\n"),
    ?assertEqual(~"426", status(Config)).

refused_handshake_does_not_ask_for_the_body(Config) ->
    ok = send(Config, ~"/", ~"12", ~"content-length: 5\r\nexpect: 100-continue\r\n\r\n"),
    ?assertEqual(~"426", status(Config)).

handler_without_a_session_does_not_wait_for_the_body(Config) ->
    ok = send(Config, ~"/nosession", ~"content-length: 5\r\n\r\n"),
    ?assertEqual(~"500", status(Config)).

%% The session runs in the connection's process, for as long as it lives,
%% and the body's reader holds the bytes last read off the socket.
session_does_not_keep_the_body(Config) ->
    Body = frame(~"body"),
    ok = send(Config, ~"/", [length_of(Body), ~"\r\n\r\n", Body, frame(~"first")]),
    ~"101" = status(Config),
    ~"first" = echoed(Config),
    [Session] = [
        Pid
     || Pid <- processes(),
        proc_lib:get_label(Pid) =:= {roadrunner_ws_session, ?config(listener, Config)}
    ],
    {dictionary, Dictionary} = process_info(Session, dictionary),
    ?assertNot(lists:keymember({roadrunner_conn, body_reader}, 1, Dictionary)).

%% --- helpers ---

length_of(Body) ->
    [~"content-length: ", integer_to_binary(byte_size(Body))].

send(Config, Path, Rest) ->
    send(Config, Path, ~"13", Rest).

send(Config, Path, Version, Rest) ->
    gen_tcp:send(?config(sock, Config), [
        [~"GET ", Path, ~" HTTP/1.1\r\nhost: x\r\n"],
        ~"upgrade: websocket\r\nconnection: upgrade\r\n",
        [~"sec-websocket-version: ", Version, ~"\r\n"],
        ~"sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        Rest
    ]).

%% A masked text frame, key 0.
frame(Payload) ->
    <<16#81, 1:1, (byte_size(Payload)):7, 0:32, Payload/binary>>.

%% The next response's status; its head is read a byte at a time, so what
%% follows stays on the socket.
status(Config) ->
    <<"HTTP/1.1 ", Status:3/binary, _/binary>> = head(?config(sock, Config), <<>>),
    Status.

head(Sock, Acc) ->
    case binary:longest_common_suffix([Acc, ~"\r\n\r\n"]) of
        4 ->
            Acc;
        _ ->
            {ok, Byte} = gen_tcp:recv(Sock, 1, 5000),
            head(Sock, <<Acc/binary, Byte/binary>>)
    end.

echoed(Config) ->
    {ok, <<16#81, Len>>} = gen_tcp:recv(?config(sock, Config), 2, 5000),
    {ok, Payload} = gen_tcp:recv(?config(sock, Config), Len, 5000),
    Payload.
