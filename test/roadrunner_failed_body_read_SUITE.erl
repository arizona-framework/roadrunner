-module(roadrunner_failed_body_read_SUITE).
-moduledoc """
A `body_buffering => manual` request whose body read failed, answered with a
normal response all the same.

The failed read took bytes off the socket that no body reader knows of, so
the connection cannot tell where the body ends: it closes after the
response, and nothing of the body is taken for a request.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    chunk_over_the_cap_ends_the_connection/1,
    malformed_chunk_ends_the_connection/1,
    reading_again_returns_an_error/1,
    another_request_handed_back_ends_the_connection/1,
    read_that_failed_in_another_process_ends_the_connection/1,
    read_in_another_process_and_not_given_back_ends_the_connection/1,
    read_in_another_process_and_given_back_keeps_the_connection/1,
    request_without_its_reader_keeps_the_connection_in_step/1,
    unasked_body_closes_whatever_is_handed_back/1,
    crash_without_a_body_closes_at_once/1,
    late_read_takes_nothing_from_the_drain/1,
    late_read_takes_nothing_from_a_session/1,
    body_waiting_in_the_mailbox_is_not_the_next_request/1,
    held_back_body_waiting_in_the_mailbox_is_not_the_next_request/1,
    body_waiting_in_the_mailbox_over_tls_is_not_the_next_request/1,
    request_kept_unread_reads_nothing_of_the_next/1,
    request_read_again_gives_nothing/1,
    body_read_whole_keeps_the_connection/1,
    body_that_keeps_coming_ends_at_the_deadline/1
]).
-export([handle/1]).

-define(MAX, 300000).
%% What a client might put where the next request would be read from.
-define(HIDDEN, "0\r\n\r\nGET /hidden HTTP/1.1\r\nHost: x\r\n\r\n").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        chunk_over_the_cap_ends_the_connection,
        malformed_chunk_ends_the_connection,
        reading_again_returns_an_error,
        another_request_handed_back_ends_the_connection,
        read_that_failed_in_another_process_ends_the_connection,
        read_in_another_process_and_not_given_back_ends_the_connection,
        read_in_another_process_and_given_back_keeps_the_connection,
        request_without_its_reader_keeps_the_connection_in_step,
        unasked_body_closes_whatever_is_handed_back,
        crash_without_a_body_closes_at_once,
        late_read_takes_nothing_from_the_drain,
        late_read_takes_nothing_from_a_session,
        body_waiting_in_the_mailbox_is_not_the_next_request,
        held_back_body_waiting_in_the_mailbox_is_not_the_next_request,
        body_waiting_in_the_mailbox_over_tls_is_not_the_next_request,
        request_kept_unread_reads_nothing_of_the_next,
        request_read_again_gives_nothing,
        body_read_whole_keeps_the_connection,
        body_that_keeps_coming_ends_at_the_deadline
    ].

init_per_testcase(body_waiting_in_the_mailbox_over_tls_is_not_the_next_request, Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    start(#{tls => roadrunner_test_certs:server_opts()}),
    Config;
init_per_testcase(Case, Config) when
    Case =:= body_waiting_in_the_mailbox_is_not_the_next_request;
    Case =:= held_back_body_waiting_in_the_mailbox_is_not_the_next_request
->
    %% The head is the first message, the body's first bytes the second and
    %% last: they wait in the connection's mailbox, its socket passive again.
    start(#{protocols => [{http1, #{active => 2}}]}),
    Config;
init_per_testcase(body_that_keeps_coming_ends_at_the_deadline, Config) ->
    %% Only the deadline can end the read.
    start(#{request_timeout => 200, max_content_length => 1 bsl 40}),
    Config;
init_per_testcase(_Case, Config) ->
    start(#{}),
    Config.

start(Opts) ->
    true = register(?MODULE, self()),
    {ok, _} = roadrunner_listener:start_link(
        failed_body_read,
        maps:merge(
            #{
                port => 0,
                routes => ?MODULE,
                body_buffering => manual,
                max_content_length => ?MAX
            },
            Opts
        )
    ),
    ok.

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(failed_body_read).

chunk_over_the_cap_ends_the_connection(_Config) ->
    Over = integer_to_binary(?MAX + 5, 16),
    Sock = post(~"/all", ~"3\r\nabc\r\n"),
    ok = read_began(~"/all"),
    ok = gen_tcp:send(Sock, [Over, ~"\r\n"]),
    ok = failed(~"/all", content_length_too_large),
    _ = gen_tcp:send(Sock, [?HIDDEN, binary:copy(~"z", 1000)]),
    ok = one_response(Sock).

malformed_chunk_ends_the_connection(_Config) ->
    [
        begin
            Sock = post(Path, ~"11170\r\n"),
            ok = read_began(Path),
            ok = gen_tcp:send(Sock, [binary:copy(~"y", 70000), ~"XX", ?HIDDEN]),
            ok = failed(Path, bad_chunk),
            ok = one_response(Sock)
        end
     || Path <- [~"/all", ~"/chunk", ~"/length"]
    ].

reading_again_returns_an_error(_Config) ->
    Sock = post(~"/twice", ~"11170\r\n"),
    ok = read_began(~"/twice"),
    ok = gen_tcp:send(Sock, [binary:copy(~"y", 70000), ~"XX", ?HIDDEN]),
    ok = failed(~"/twice", bad_chunk),
    ok = failed(~"/twice", bad_chunk),
    ok = one_response(Sock).

another_request_handed_back_ends_the_connection(_Config) ->
    %% The handler returns the request before this one, whose body was read
    %% to its end.
    Sock = post(~"/keep", ~"3\r\nabc\r\n0\r\n\r\n"),
    ok = read_began(~"/keep"),
    ok = gen_tcp:send(Sock, [
        ~"POST /older HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n11170\r\n"
    ]),
    ok = read_began(~"/older"),
    ok = gen_tcp:send(Sock, [binary:copy(~"y", 70000), ~"XX", ?HIDDEN]),
    ok = failed(~"/older", bad_chunk),
    ?assertEqual(2, responses(recv_all(Sock))),
    receive
        {served, Path} -> error({served, Path})
    after 0 -> ok
    end.

read_that_failed_in_another_process_ends_the_connection(_Config) ->
    Sock = post(~"/task", ~"11170\r\n"),
    ok = read_began(~"/task"),
    ok = gen_tcp:send(Sock, [binary:copy(~"y", 70000), ~"XX", ?HIDDEN]),
    ok = failed(~"/task", bad_chunk),
    ok = one_response(Sock).

%% The connection cannot know what the other process took off the socket.
read_in_another_process_and_not_given_back_ends_the_connection(_Config) ->
    Sock = post(~"/task", ~"11170\r\n"),
    ok = read_began(~"/task"),
    ok = gen_tcp:send(Sock, [
        binary:copy(~"y", 70000), ~"\r\n0\r\n\r\nGET /next HTTP/1.1\r\nHost: x\r\n\r\n"
    ]),
    ok = one_response(Sock).

read_in_another_process_and_given_back_keeps_the_connection(_Config) ->
    ok = served_next(post(~"/task-back", ~"11170\r\n"), ~"/task-back").

%% The connection has the reader itself.
request_without_its_reader_keeps_the_connection_in_step(_Config) ->
    ok = served_next(post(~"/bare", ~"11170\r\n"), ~"/bare").

%% A body held back for a 100 Continue and not asked for closes the
%% connection, and the response says so, though the request given back does
%% not tell of it.
unasked_body_closes_whatever_is_handed_back(_Config) ->
    Sock = connect(
        ~"POST /bare HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n"
    ),
    ok = read_began(~"/bare"),
    Answer = recv_all(Sock),
    ?assertEqual(1, responses(Answer)),
    ?assertMatch({match, _}, re:run(Answer, "(?i)\r\nconnection: close\r\n")).

%% With no body on its way there is nothing to wait for before the close.
crash_without_a_body_closes_at_once(_Config) ->
    Sock = connect(~"GET /crash HTTP/1.1\r\nHost: x\r\n\r\n"),
    ?assertMatch(<<"HTTP/1.1 500", _/binary>>, recv_all(Sock)).

%% The handler answers at once and leaves a process that reads the body while
%% the connection drains it. Whichever takes the rest of the body, the bytes
%% after it are a request of their own: read from 20 bytes on, they would be
%% another one.
late_read_takes_nothing_from_the_drain(_Config) ->
    [
        begin
            Sock = post_length(~"/late", 45, ~"12345"),
            Late = late_reader(),
            {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
            Late ! read,
            ok = gen_tcp:send(Sock, binary:copy(~"a", 20)),
            ok = gen_tcp:send(Sock, binary:copy(~"b", 20)),
            _ = gen_tcp:send(Sock, [
                ~"GET /x HTTP/1.1\r\nX: ",
                ~"GET /hidden HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
            ]),
            _ = recv_all(Sock),
            ok = late_result(Late),
            ?assertEqual([], [Path || Path <- all_served(), Path =/= ~"/x"])
        end
     || _ <- lists:seq(1, 50)
    ].

%% The same with a WebSocket session after the body, which it would start in
%% the middle of.
late_read_takes_nothing_from_a_session(_Config) ->
    [
        begin
            Sock = upgrade_length(~"/late", 45, ~"12345"),
            Late = late_reader(),
            Late ! read,
            ok = gen_tcp:send(Sock, binary:copy(~"a", 20)),
            ok = gen_tcp:send(Sock, binary:copy(~"b", 20)),
            _ = gen_tcp:send(Sock, [frame(~"first"), <<16#88, 16#80, 0:32>>]),
            Bytes = recv_all(Sock),
            ok = late_result(Late),
            %% An echo of the first frame, or no session at all.
            case Bytes of
                <<"HTTP/1.1 101", _/binary>> ->
                    ?assertNotEqual(nomatch, binary:match(Bytes, <<16#81, 5, "first">>));
                _ ->
                    ?assertMatch(<<"HTTP/1.1 4", _/binary>>, Bytes)
            end
        end
     || _ <- lists:seq(1, 50)
    ].

%% A body is read once, however it arrived: also one that came whole with the
%% headers. The connection knows where it ended, so it stays open.
request_read_again_gives_nothing(_Config) ->
    Sock = post_length(~"/twice", 5, [
        ~"12345", ~"GET /last HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ]),
    ok = read_began(~"/twice"),
    ok = failed(~"/twice", body_already_read),
    ?assertEqual(2, responses(recv_all(Sock))),
    ?assertEqual([~"/last"], all_served()).

%% A request whose body nobody read, kept past its response: the connection
%% drained that body, so what comes now is another request's.
request_kept_unread_reads_nothing_of_the_next(_Config) ->
    Sock = post_length(~"/unread", 45, ~"12345"),
    {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
    ok = gen_tcp:send(Sock, binary:copy(~"a", 40)),
    ok = gen_tcp:send(Sock, ~"GET /kept HTTP/1.1\r\nHost: x\r\n\r\n"),
    ok = read_began(~"/kept"),
    ok = gen_tcp:send(Sock, [
        binary:copy(~"GET /next HTTP/1.1\r\nHost: x\r\n\r\n", 3),
        ~"GET /last HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ]),
    ok = failed(~"/kept", body_already_read),
    ?assertEqual(5, responses(recv_all(Sock))),
    ?assertEqual([~"/next", ~"/next", ~"/next", ~"/last"], all_served()).

%% A socket read in `{active, N}` mode leaves the body in the connection's
%% mailbox, where a read in another process does not see it: taking the
%% bytes behind it from the socket would leave the first ones to be parsed
%% as a request.
body_waiting_in_the_mailbox_is_not_the_next_request(_Config) ->
    queued_body(~"").

%% The same for a body the client was to hold back for a 100 Continue. Nor
%% is it asked for one that is not going to be read.
held_back_body_waiting_in_the_mailbox_is_not_the_next_request(_Config) ->
    queued_body(~"Expect: 100-continue\r\n").

%% TLS connections read that way by default.
body_waiting_in_the_mailbox_over_tls_is_not_the_next_request(_Config) ->
    Hidden = ~"GET /hidden HTTP/1.1\r\nHost: x\r\n\r\n",
    Length = 100000,
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(failed_body_read),
        [binary, {active, false}, {nodelay, true}, {verify, verify_none}],
        5000
    ),
    ok = ssl:send(Sock, [
        ~"POST /queued HTTP/1.1\r\nHost: x\r\nContent-Length: ",
        integer_to_binary(Length),
        ~"\r\n\r\n"
    ]),
    ok = read_began(~"/queued"),
    ok = ssl:send(Sock, Hidden),
    ok = send_until_passive(Sock),
    %% Enough for a read off the socket to end, had it been let through.
    _ = ssl:send(Sock, binary:copy(~"a", Length)),
    ?assertEqual(1, responses(ssl_recv_all(Sock))),
    ?assertEqual([], all_served()),
    ok = failed(~"/queued", not_owner).

%% A byte per record, each a message of its own, until they made the
%% connection's socket passive.
send_until_passive(Sock) ->
    receive
        {reading, ~"/queued passive"} -> ok
    after 1 ->
        ok = ssl:send(Sock, ~"a"),
        send_until_passive(Sock)
    end.

ssl_recv_all(Sock) ->
    case ssl:recv(Sock, 0, 10000) of
        {ok, Data} -> <<Data/binary, (ssl_recv_all(Sock))/binary>>;
        {error, _Closed} -> ~""
    end.

queued_body(Header) ->
    Hidden = ~"GET /hidden HTTP/1.1\r\nHost: x\r\n\r\n",
    Length = byte_size(Hidden),
    Sock = connect([
        [~"POST /queued HTTP/1.1\r\nHost: x\r\n", Header, ~"Content-Length: "],
        [integer_to_binary(Length), ~"\r\n\r\n"]
    ]),
    ok = read_began(~"/queued"),
    ok = gen_tcp:send(Sock, Hidden),
    ok = read_began(~"/queued passive"),
    ok = gen_tcp:send(Sock, [
        binary:copy(~"a", Length), ~"GET /next HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ]),
    Answer = recv_all(Sock),
    ?assertEqual(1, responses(Answer)),
    ?assertEqual(nomatch, binary:match(Answer, ~"100 Continue")),
    ?assertEqual([], all_served()),
    ok = failed(~"/queued", not_owner).

late_reader() ->
    receive
        {late, Pid} -> Pid
    after 5000 -> error(no_late_reader)
    end.

%% The late read got the whole body, having come before the drain, or none.
late_result(Late) ->
    receive
        {late_read, Late, {ok, Body}} -> ?assertEqual(45, byte_size(Body));
        {late_read, Late, {error, _}} -> ok
    after 5000 -> error(late_read_hangs)
    end.

all_served() ->
    receive
        {served, Path} -> [Path | all_served()]
    after 0 -> []
    end.

frame(Payload) ->
    <<16#81, 1:1, (byte_size(Payload)):7, 0:32, Payload/binary>>.

served_next(Sock, Path) ->
    ok = read_began(Path),
    ok = gen_tcp:send(Sock, [
        binary:copy(~"y", 70000),
        ~"\r\n0\r\n\r\nGET /next HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    ]),
    receive
        {served, ~"/next"} -> ok
    after 5000 -> error(next_not_served)
    end,
    ?assertEqual(2, responses(recv_all(Sock))),
    ok.

body_read_whole_keeps_the_connection(_Config) ->
    Sock = post(~"/all", [~"11170\r\n", binary:copy(~"y", 70000), ~"\r\n0\r\n\r\n"]),
    ok = read_began(~"/all"),
    ok = gen_tcp:send(Sock, ~"GET /next HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    receive
        {served, ~"/next"} -> ok
    after 5000 -> error(next_not_served)
    end,
    ?assertEqual(2, responses(recv_all(Sock))).

%% A request for the handler of the next one, as an application could keep it.
%% The process dictionary is cleared between two requests.
keep(Req) ->
    persistent_term:put(?MODULE, Req).

kept() ->
    Req = persistent_term:get(?MODULE),
    true = persistent_term:erase(?MODULE),
    Req.

handle(#{target := ~"/crash"}) ->
    error(crash);
handle(#{target := Path, method := ~"GET"} = Req) when Path =/= ~"/late", Path =/= ~"/kept" ->
    ?MODULE ! {served, Path},
    {{200, [], ~"ok"}, Req};
handle(#{target := ~"/keep"} = Req) ->
    ?MODULE ! {reading, ~"/keep"},
    {ok, _Body, Req2} = roadrunner_req:read_body(Req),
    ok = keep(Req2),
    {{200, [], ~"ok"}, Req2};
handle(#{target := ~"/older"} = Req) ->
    ?MODULE ! {reading, ~"/older"},
    {error, Reason} = roadrunner_req:read_body(Req),
    ?MODULE ! {failed, ~"/older", Reason},
    {{200, [], ~"ok"}, kept()};
handle(#{target := <<"/task", Back/binary>> = Path} = Req) ->
    ?MODULE ! {reading, Path},
    {_, Ref} = spawn_monitor(fun() -> exit(roadrunner_req:read_body(Req)) end),
    receive
        {'DOWN', Ref, process, _, {ok, _Body, Req2}} when Back =:= ~"-back" ->
            {{200, [], ~"ok"}, Req2};
        {'DOWN', Ref, process, _, {ok, _Body, _Req2}} ->
            {{200, [], ~"ok"}, Req};
        {'DOWN', Ref, process, _, {error, Reason}} ->
            ?MODULE ! {failed, Path, Reason},
            {{200, [], ~"ok"}, Req}
    end;
handle(#{target := ~"/queued" = Path} = Req) ->
    ?MODULE ! {reading, Path},
    ok = until_passive(),
    ?MODULE ! {reading, ~"/queued passive"},
    {_, Ref} = spawn_monitor(fun() -> exit(roadrunner_req:read_body(Req)) end),
    receive
        {'DOWN', Ref, process, _, {ok, Body, Req2}} ->
            ?MODULE ! {failed, Path, iolist_to_binary(Body)},
            {{200, [], ~"ok"}, Req2};
        {'DOWN', Ref, process, _, {error, Reason}} ->
            ?MODULE ! {failed, Path, Reason},
            {{200, [], ~"ok"}, Req}
    end;
handle(#{target := ~"/unread"} = Req) ->
    ok = keep(Req),
    {{200, [], ~"ok"}, Req};
handle(#{target := ~"/kept"} = Req) ->
    ?MODULE ! {reading, ~"/kept"},
    case roadrunner_req:read_body(kept(), #{length => 60}) of
        {error, Reason} -> ?MODULE ! {failed, ~"/kept", Reason};
        {_, Body, _} -> ?MODULE ! {failed, ~"/kept", iolist_to_binary(Body)}
    end,
    {{200, [], ~"ok"}, Req};
handle(#{target := ~"/late", method := Method} = Req) ->
    Test = whereis(?MODULE),
    Late = spawn(fun() ->
        receive
            read -> ok
        end,
        Result =
            case roadrunner_req:read_body(Req) of
                {ok, Body, _} -> {ok, iolist_to_binary(Body)};
                {error, _} = Error -> Error
            end,
        Test ! {late_read, self(), Result}
    end),
    Test ! {late, Late},
    case Method of
        ~"POST" -> {{200, [], ~"ok"}, Req};
        ~"GET" -> {{websocket, roadrunner_ws_echo_handler, no_state}, Req}
    end;
handle(#{target := ~"/bare"} = Req) ->
    ?MODULE ! {reading, ~"/bare"},
    {{200, [], ~"ok"}, maps:remove(body_reader, Req)};
handle(#{target := Path} = Req) ->
    ?MODULE ! {reading, Path},
    Reads =
        case Path of
            ~"/all" -> [fun() -> roadrunner_req:read_body(Req) end];
            ~"/chunk" -> [fun() -> read_chunks(Req) end];
            ~"/length" -> [fun() -> roadrunner_req:read_body(Req, #{length => 70001}) end];
            ~"/twice" -> lists:duplicate(2, fun() -> roadrunner_req:read_body(Req) end)
        end,
    Results = [Read() || Read <- Reads],
    [?MODULE ! {failed, Path, Reason} || {error, Reason} <- Results],
    case Results of
        [{ok, _Body, Req2}] -> {{200, [], ~"ok"}, Req2};
        _ -> {{200, [], ~"ok"}, Req}
    end.

read_chunks(Req) ->
    case roadrunner_req:read_body_chunked(Req) of
        {more, _Bytes, Req2} -> read_chunks(Req2);
        Last -> Last
    end.

body_that_keeps_coming_ends_at_the_deadline(_Config) ->
    %% The client sends 1-byte chunks for as long as it can, faster than they
    %% are read, so more of the body always waits.
    Sock = post(~"/all", ~"1\r\na\r\n"),
    Client = spawn_link(fun() -> send_until_closed(Sock, binary:copy(~"1\r\na\r\n", 10000)) end),
    ok = failed(~"/all", request_timeout),
    Ref = monitor(process, Client),
    receive
        {'DOWN', Ref, process, Client, _} -> ok
    after 5000 -> error(still_connected)
    end.

send_until_closed(Sock, Bytes) ->
    case gen_tcp:send(Sock, Bytes) of
        ok -> send_until_closed(Sock, Bytes);
        {error, _} -> ok
    end.

post(Path, Body) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(failed_body_read), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        ~"POST ", Path, ~" HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", Body
    ]),
    Sock.

%% Wait for the socket's passive message, and leave it in the mailbox.
until_passive() ->
    {messages, Messages} = process_info(self(), messages),
    case
        lists:any(
            fun(Message) -> lists:member(element(1, Message), [tcp_passive, ssl_passive]) end,
            Messages
        )
    of
        true ->
            ok;
        false ->
            erlang:yield(),
            until_passive()
    end.

post_length(Path, Length, Body) ->
    connect([
        [~"POST ", Path, ~" HTTP/1.1\r\nHost: x\r\nContent-Length: "],
        [integer_to_binary(Length), ~"\r\n\r\n", Body]
    ]).

upgrade_length(Path, Length, Body) ->
    connect([
        [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"],
        ~"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        [~"Content-Length: ", integer_to_binary(Length), ~"\r\n\r\n", Body]
    ]).

connect(Bytes) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(failed_body_read),
        [binary, {active, false}, {nodelay, true}],
        5000
    ),
    ok = gen_tcp:send(Sock, Bytes),
    Sock.

read_began(Path) ->
    receive
        {reading, Path} -> ok
    after 5000 -> error({not_read, Path})
    end.

failed(Path, Reason) ->
    receive
        {failed, Path, Got} -> ?assertEqual(Reason, Got)
    after 5000 -> error({no_failure, Path})
    end.

%% One response, then the close, and nothing else served.
one_response(Sock) ->
    Bytes = recv_all(Sock),
    ?assertEqual(1, responses(Bytes)),
    %% The client is told not to send another request.
    ?assertNotEqual(nomatch, binary:match(Bytes, ~"connection: close")),
    receive
        {served, Path} -> error({served, Path})
    after 0 -> ok
    end.

responses(Bytes) ->
    length(binary:matches(Bytes, ~"HTTP/1.1 200")).

%% What comes until the server closes, with a reset for a client still
%% sending.
recv_all(Sock) ->
    case gen_tcp:recv(Sock, 0, 10000) of
        {ok, Data} -> <<Data/binary, (recv_all(Sock))/binary>>;
        {error, Reason} when Reason =:= closed; Reason =:= econnreset -> ~""
    end.
