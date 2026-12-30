-module(roadrunner_leftovers_SUITE).
-moduledoc """
What one request leaves for the next on an HTTP/1.1 connection, whose requests
all run in one process: nothing of its process dictionary. Every case checks
that both requests did run in the same process, as it shows nothing otherwise.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).
-behaviour(roadrunner_middleware).
-behaviour(roadrunner_event_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0]).
-export([init_per_suite/1, end_per_suite/1, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    nothing_of_a_request_reaches_the_next/1,
    pipelined_requests_do_not_share_either/1,
    a_body_that_is_not_read_is_still_skipped/1,
    every_kind_of_answer_is_followed_by_a_clean_start/1,
    middlewares_share_with_their_handler_only/1,
    a_route_slot_stays_with_the_connection/1,
    what_an_event_handler_put_at_the_accept_stays/1,
    a_handler_that_clears_itself_does_no_harm/1,
    a_session_goes_on_with_what_its_handler_left/1,
    late_messages_do_not_reach_the_next_handler/1,
    nor_when_they_come_behind_the_next_request/1
]).
-export([handle/1, call/3, handle_event/2]).

-define(HOST, " HTTP/1.1\r\nHost: x\r\n").

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [{group, auto}, {group, manual}, {group, tls}, what_an_event_handler_put_at_the_accept_stays].

groups() ->
    Cases = [
        nothing_of_a_request_reaches_the_next,
        pipelined_requests_do_not_share_either,
        a_body_that_is_not_read_is_still_skipped,
        every_kind_of_answer_is_followed_by_a_clean_start,
        middlewares_share_with_their_handler_only,
        a_route_slot_stays_with_the_connection,
        a_handler_that_clears_itself_does_no_harm,
        a_session_goes_on_with_what_its_handler_left,
        late_messages_do_not_reach_the_next_handler
    ],
    [
        {auto, [], Cases},
        {manual, [], Cases},
        {tls, [], [nor_when_they_come_behind_the_next_request | Cases]}
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(auto, Config) ->
    [{opts, #{}} | Config];
init_per_group(manual, Config) ->
    [{opts, #{body_buffering => manual}} | Config];
init_per_group(tls, Config) ->
    [{opts, #{tls => roadrunner_test_certs:server_opts()}} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(what_an_event_handler_put_at_the_accept_stays, Config) ->
    ok = roadrunner_event:put_handler(?MODULE),
    listen(#{}, Config);
init_per_testcase(_Case, Config) ->
    listen(?config(opts, Config), Config).

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_event:put_handler(roadrunner_event_noop),
    ok = roadrunner_listener:stop(?MODULE).

listen(Opts, Config) ->
    File = filename:join(?config(priv_dir, Config), "file.txt"),
    ok = file:write_file(File, ~"a file"),
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{
        port => 0,
        protocols => [http1],
        routes => [
            #{path => ~"/marked", handler => ?MODULE, middlewares => [?MODULE]},
            #{path => ~"/capped", handler => ?MODULE, max_concurrent_requests => 1},
            #{path => ~"/file", handler => ?MODULE, state => File},
            #{path => ~"/*path", handler => ?MODULE}
        ]
    }),
    [{client, connect(Opts, roadrunner_listener:port(?MODULE))} | Config].

%% =============================================================================
%% Cases
%% =============================================================================

nothing_of_a_request_reaches_the_next(Config) ->
    First = ask(Config, ~"/look"),
    #{user := alice, {a, tuple} := alice, rand_seed := _, '$process_label' := alice} =
        ask(Config, ~"/leave"),
    ?assertEqual(settled(First), settled(ask(Config, ~"/look"))),
    %% Also what was taken out is back.
    #{} = ask(Config, ~"/erase"),
    ?assertEqual(settled(First), settled(ask(Config, ~"/look"))).

pipelined_requests_do_not_share_either(Config) ->
    First = ask(Config, ~"/look"),
    ok = send(Config, [request(~"/leave"), request(~"/look")]),
    #{user := alice} = answer(Config),
    ?assertEqual(settled(First), settled(answer(Config))).

%% In manual mode the connection remembers a body the handler did not read, and
%% skips it after the handler, before the next request.
a_body_that_is_not_read_is_still_skipped(Config) ->
    Body = binary:copy(~"b", 20000),
    Post = [~"POST /leave", ?HOST, ~"Content-Length: 20000\r\n\r\n", Body],
    ok = send(Config, [Post, request(~"/look")]),
    #{user := alice, pid := Pid} = answer(Config),
    ?assertMatch(#{pid := Pid}, clean(answer(Config))).

every_kind_of_answer_is_followed_by_a_clean_start(Config) ->
    #{pid := Pid} = ask(Config, ~"/look"),
    [
        begin
            ok = send(Config, request(Path)),
            ?assertEqual(Answer, body(Config)),
            ?assertMatch(#{pid := Pid}, clean(ask(Config, ~"/look")))
        end
     || {Path, Answer} <- [{~"/file", ~"a file"}, {~"/send", ~"sent"}]
    ].

middlewares_share_with_their_handler_only(Config) ->
    #{pid := Pid, mark := from_middleware} = ask(Config, ~"/marked"),
    #{pid := Pid} = Next = clean(ask(Config, ~"/look")),
    ?assertNot(is_map_key(mark, Next)),
    %% An answer of the middleware itself, whose handler never runs.
    ok = send(Config, request(~"/marked?stop")),
    ?assertEqual(~"stopped", body(Config)),
    ?assertEqual(settled(Next), settled(ask(Config, ~"/look"))).

%% The key an HTTP/1.1 connection keeps for a route with a ceiling spares it a
%% question to the route's keeper on each request.
a_route_slot_stays_with_the_connection(Config) ->
    #{pid := Pid} = First = ask(Config, ~"/capped"),
    [Key] = [Key || {roadrunner_route_keeper, _} = Key := _ <- First],
    #{pid := Pid, Key := Slot} = First,
    ?assertMatch(#{pid := Pid, Key := Slot}, ask(Config, ~"/look")),
    ?assertMatch(#{pid := Pid, Key := Slot}, ask(Config, ~"/capped")).

%% With the value it had then, whatever a request made of it. The handler here
%% uses `rand` at the accept, too, which must not keep the seed of a request.
what_an_event_handler_put_at_the_accept_stays(Config) ->
    #{pid := Pid, accepted := request, 1 := one} = ask(Config, ~"/leave"),
    ?assertMatch(#{pid := Pid, accepted := request, 1 := one}, clean(ask(Config, ~"/look"))),
    %% Also when a request took it out, or put a key there that is only equal.
    ?assertNot(is_map_key(accepted, ask(Config, ~"/take"))),
    #{accepted := request, 1 := one} = Next = ask(Config, ~"/look"),
    ?assertNot(is_map_key(1.0, Next)),
    #{} = ask(Config, ~"/leave"),
    receive_events(),
    ok = send(Config, ~"no request\r\n\r\n"),
    {match, _} = re:run(head(Config), ~"^HTTP/1.1 400 "),
    %% Nor does a request that is refused tell of the one before.
    ?assertEqual({request_rejected, connection, undefined}, next_event()),
    ?assertEqual({listener_conn_close, connection, undefined}, next_event()).

%% As adapters do that remember the dictionary before the application runs.
a_handler_that_clears_itself_does_no_harm(Config) ->
    First = ask(Config, ~"/look"),
    #{user := alice} = ask(Config, ~"/leave_and_clear"),
    ?assertEqual(settled(First), settled(ask(Config, ~"/look"))).

%% In the process of its handler, which is a new one (`roadrunner_fresh_process_SUITE`).
a_session_goes_on_with_what_its_handler_left(Config) ->
    receive_events(),
    #{} = ask(Config, ~"/leave"),
    ok = send(Config, [
        ~"GET /upgrade",
        ?HOST,
        ~"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ]),
    {match, _} = re:run(head(Config), ~"^HTTP/1.1 101 "),
    Pid = next_event(),
    ?assertEqual(bob, element(2, process_info(Pid, {dictionary, user}))),
    ?assertEqual(undefined, element(2, process_info(Pid, {dictionary, {a, tuple}}))).

late_messages_do_not_reach_the_next_handler(Config) ->
    #{pid := Pid} = ask(Config, ~"/late"),
    ?assertMatch(#{pid := Pid, messages := []}, ask(Config, ~"/mailbox")),
    ok = send(Config, [request(~"/late"), request(~"/mailbox")]),
    #{pid := Pid} = answer(Config),
    ?assertMatch(#{pid := Pid, messages := []}, answer(Config)).

%% Over TLS the socket sends its bytes as messages by itself, so the next request
%% is in the mailbox before the message that is late.
nor_when_they_come_behind_the_next_request(Config) ->
    true = register(roadrunner_leftovers_events, self()),
    ok = send(Config, request(~"/late_behind")),
    running = next_event(),
    ok = send(Config, request(~"/mailbox")),
    #{pid := Pid} = answer(Config),
    ?assertMatch(#{pid := Pid, messages := []}, answer(Config)).

%% =============================================================================
%% The server's side
%% =============================================================================

handle(#{path := ~"/leave"} = Req) ->
    {dictionary(leave()), Req};
handle(#{path := ~"/leave_and_clear"} = Req) ->
    Before = get(),
    Response = dictionary(leave()),
    _ = [erase(Key) || {Key, _} <- get(), not lists:keymember(Key, 1, Before)],
    _ = [put(Key, Value) || {Key, Value} <- Before],
    {Response, Req};
handle(#{path := ~"/erase"} = Req) ->
    _ = put('$initial_call', wrong),
    _ = put('$ancestors', wrong),
    {dictionary(ok), Req};
handle(#{path := ~"/take"} = Req) ->
    _ = erase(accepted),
    _ = put(1.0, other),
    {dictionary(ok), Req};
handle(#{path := ~"/file"} = Req) ->
    ok = leave(),
    File = roadrunner_req:state(Req),
    {{sendfile, 200, [{~"content-length", ~"6"}], {File, 0, 6}}, Req};
handle(#{path := ~"/send"} = Req) ->
    ok = leave(),
    Send = fun(Req1) ->
        _ = put(from_send, alice),
        ok = roadrunner_send:reply(200, [], ~"sent", Req1),
        _ = put(after_send, alice),
        Req1
    end,
    {{send, [], Send}, Req};
handle(#{path := ~"/late"} = Req) ->
    _ = [self() ! Message || Message <- [late, {late}, {late, alice}, [late], {late, alice, 1}]],
    {dictionary(ok), Req};
handle(#{path := ~"/late_behind"} = Req) ->
    roadrunner_leftovers_events ! {event, running},
    ok = until_the_socket_sent(),
    self() ! {late, alice},
    {dictionary(ok), Req};
handle(#{path := ~"/mailbox"} = Req) ->
    {messages, Messages} = process_info(self(), messages),
    _ = put(messages, [Message || Message <- Messages, is_late(Message)]),
    {dictionary(ok), Req};
handle(#{path := ~"/upgrade"} = Req) ->
    _ = put(user, bob),
    roadrunner_leftovers_events ! {event, self()},
    {{websocket, roadrunner_ws_echo_handler, undefined}, Req};
handle(Req) ->
    {dictionary(ok), Req}.

call(Req, Next, _State) ->
    _ = put(mark, from_middleware),
    case roadrunner_req:qs(Req) of
        ~"stop" ->
            {{200, [], ~"stopped"}, Req};
        ~"" ->
            Answered = Next(Req),
            from_middleware = get(mark),
            Answered
    end.

handle_event(listener_accept, _) ->
    _ = put(accepted, connection),
    _ = put(1, one),
    _ = rand:uniform(2),
    ok = logger:set_process_metadata(#{accepted => true}),
    span;
handle_event(request_start, _) ->
    connection = put(accepted, request),
    span;
handle_event(Event, _) when Event =:= request_rejected; Event =:= listener_conn_close ->
    roadrunner_leftovers_events ! {event, {Event, get(accepted), logger:get_process_metadata()}},
    ok;
handle_event(_Event, _) ->
    ok.

next_event() ->
    receive
        {event, Event} -> Event
    end.

receive_events() ->
    true = register(roadrunner_leftovers_events, self()).

until_the_socket_sent() ->
    {messages, Messages} = process_info(self(), messages),
    case [sent || {ssl, _, _} <- Messages] of
        [] ->
            _ = erlang:yield(),
            until_the_socket_sent();
        [_ | _] ->
            ok
    end.

is_late(late) -> true;
is_late([late]) -> true;
is_late(Message) -> is_tuple(Message) andalso element(1, Message) =:= late.

leave() ->
    _ = put(user, alice),
    _ = put({a, tuple}, alice),
    _ = rand:seed(exsss, 1),
    ok = proc_lib:set_label(alice).

dictionary(ok) ->
    {200, [], base64:encode(term_to_binary((maps:from_list(get()))#{pid => self()}))}.

%% =============================================================================
%% The client's side
%% =============================================================================

%% What a request sees that has nothing to do with the one before.
settled(Seen) ->
    maps:without(
        ['$logger_metadata$', {roadrunner_http1, date_line}, {roadrunner_conn, body_reader}], Seen
    ).

clean(Seen) ->
    [
        ?assertNot(is_map_key(Key, Seen))
     || Key <- [user, {a, tuple}, rand_seed, from_send, after_send]
    ],
    ?assertMatch(#{'$process_label' := {roadrunner_conn, ?MODULE, _}}, Seen),
    Seen.

connect(#{tls := _}, Port) ->
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}, {verify, verify_none}], 5000
    ),
    {ssl, Sock};
connect(#{}, Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    {gen_tcp, Sock}.

request(Path) ->
    [~"GET ", Path, ?HOST, ~"\r\n"].

send(Config, Bytes) ->
    {Module, Sock} = ?config(client, Config),
    Module:send(Sock, Bytes).

ask(Config, Path) ->
    ok = send(Config, request(Path)),
    answer(Config).

answer(Config) ->
    binary_to_term(base64:decode(body(Config))).

body(Config) ->
    {match, [Length]} = re:run(
        head(Config), ~"content-length: ([0-9]+)", [caseless, {capture, all_but_first, binary}]
    ),
    recv(Config, binary_to_integer(Length)).

%% Byte by byte, so what follows stays in the socket.
head(Config) ->
    head(Config, ~"").

head(Config, Head) ->
    case binary:longest_common_suffix([Head, ~"\r\n\r\n"]) of
        4 -> Head;
        _ -> head(Config, <<Head/binary, (recv(Config, 1))/binary>>)
    end.

recv(Config, Length) ->
    {Module, Sock} = ?config(client, Config),
    {ok, Bytes} = Module:recv(Sock, Length, 5000),
    Bytes.
