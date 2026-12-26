-module(roadrunner_http1_once_SUITE).
-moduledoc """
An HTTP/1.1 connection that waits for a request with `{active, once}` arms
its socket once per wait, whatever happens meanwhile: it hibernates and wakes,
or gets a message that is not from the socket. Armed again, the socket would
leave what follows the first bytes in the mailbox, where the reads of the rest,
off the socket, do not look.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    body_behind_its_head_after_hibernation/1,
    body_behind_its_head_after_a_stray_message/1,
    body_behind_its_head_after_a_stray_message_with_hibernation_set/1
]).
%% roadrunner_handler.
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        body_behind_its_head_after_hibernation,
        body_behind_its_head_after_a_stray_message,
        body_behind_its_head_after_a_stray_message_with_hibernation_set
    ].

init_per_testcase(Case, Config) ->
    true = register(?MODULE, self()),
    {ok, _} = roadrunner_listener:start_link(http1_once, (opts(Case))#{port => 0, routes => ?MODULE}),
    Config.

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(http1_once).

opts(body_behind_its_head_after_hibernation) -> #{hibernate_after => 1};
opts(body_behind_its_head_after_a_stray_message) -> #{};
opts(_Case) -> #{hibernate_after => 60000}.

body_behind_its_head_after_hibernation(_Config) ->
    ok = lists:foreach(
        fun({Wakes, Rest}) ->
            {Sock, Conn} = kept_alive(),
            ok = until(fun() -> hibernates(Conn) end),
            ok = gen_tcp:send(Sock, Wakes),
            ok = until(fun() -> not hibernates(Conn) andalso waits(Conn) end),
            ok = answers_with_the_body(Sock, Rest)
        end,
        requests()
    ).

body_behind_its_head_after_a_stray_message(_Config) ->
    ok = lists:foreach(fun stray_message/1, requests()).

body_behind_its_head_after_a_stray_message_with_hibernation_set(_Config) ->
    ok = lists:foreach(fun stray_message/1, requests()).

%% The stray message is in the mailbox before the request's first bytes are.
stray_message({First, Rest}) ->
    {Sock, Conn} = kept_alive(),
    ok = until(fun() -> waits(Conn) end),
    true = erlang:suspend_process(Conn),
    _ = Conn ! stray,
    ok = gen_tcp:send(Sock, First),
    ok = until(fun() -> process_info(Conn, message_queue_len) =:= {message_queue_len, 2} end),
    true = erlang:resume_process(Conn),
    ok = until(fun() ->
        process_info(Conn, message_queue_len) =/= {message_queue_len, 2} andalso waits(Conn)
    end),
    answers_with_the_body(Sock, Rest).

%% A request in two parts: its head and its body, and split in its head.
requests() ->
    Head = ~"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 11\r\n\r\n",
    <<Part:20/binary, HeadRest/binary>> = Head,
    [{Head, ~"hello world"}, {Part, [HeadRest, ~"hello world"]}].

%% A connection that has served a request, and its process.
kept_alive() ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        roadrunner_listener:port(http1_once),
        [binary, {active, false}, {nodelay, true}],
        5000
    ),
    ok = gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
    receive
        {served, Conn} -> {Sock, Conn}
    after 5000 -> error(not_served)
    end.

answers_with_the_body(Sock, Rest) ->
    _ = gen_tcp:send(Sock, Rest),
    Answer = recv_all(Sock),
    ?assertMatch(<<"HTTP/1.1 200", _/binary>>, Answer),
    ?assertNotEqual(nomatch, binary:match(Answer, ~"hello world")),
    ok.

recv_all(Sock) ->
    case gen_tcp:recv(Sock, 0, 10000) of
        {ok, Data} -> <<Data/binary, (recv_all(Sock))/binary>>;
        {error, _Closed} -> ~""
    end.

hibernates(Conn) ->
    process_info(Conn, current_function) =:= {current_function, {erlang, hibernate, 3}}.

%% A connection that ended waits for nothing more.
waits(Conn) ->
    lists:member(process_info(Conn, status), [{status, waiting}, undefined]).

until(Done) ->
    case Done() of
        true ->
            ok;
        false ->
            erlang:yield(),
            until(Done)
    end.

handle(#{method := ~"GET"} = Req) ->
    _ = ?MODULE ! {served, self()},
    {{200, [], ~""}, Req};
handle(#{body := Body} = Req) ->
    {{200, [], iolist_to_binary(Body)}, Req}.
