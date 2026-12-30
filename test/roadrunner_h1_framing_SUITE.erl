-module(roadrunner_h1_framing_SUITE).
-moduledoc """
HTTP/1.1 framing of buffered responses and files built as plain tuples: the
`content-length` is that of what goes out, whatever their headers say, so a
kept-alive connection can find where it ends.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    binary_body_gets_content_length/1,
    iolist_body_gets_its_size/1,
    head_gets_the_get_length/1,
    own_content_length_is_kept/1,
    the_length_is_that_of_the_body/1,
    without_a_body_one_plain_number_is_kept/1,
    the_connection_ends_with_a_body_the_handler_coded/1,
    a_coding_stays_where_no_body_goes_out/1,
    chunks_of_the_handler_are_left_alone/1,
    not_modified_gets_no_content_length/1,
    no_content_gets_no_content_length/1,
    statuses_without_content_drop_a_body/1
]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        binary_body_gets_content_length,
        iolist_body_gets_its_size,
        head_gets_the_get_length,
        own_content_length_is_kept,
        the_length_is_that_of_the_body,
        without_a_body_one_plain_number_is_kept,
        the_connection_ends_with_a_body_the_handler_coded,
        a_coding_stays_where_no_body_goes_out,
        chunks_of_the_handler_are_left_alone,
        not_modified_gets_no_content_length,
        no_content_gets_no_content_length,
        statuses_without_content_drop_a_body
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(roadrunner).

init_per_testcase(_Case, Config) ->
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0, routes => roadrunner_unframed_handler
    }),
    [{sock, connect()} | Config].

end_per_testcase(_Case, Config) ->
    ok = gen_tcp:close(?config(sock, Config)),
    ok = roadrunner:stop_listener(?MODULE).

binary_body_gets_content_length(Config) ->
    %% Two requests on one connection: the first response's length must
    %% let the second one be read.
    Sock = ?config(sock, Config),
    ?assertMatch({200, #{~"content-length" := [~"5"]}, ~"hello"}, get(Sock, ~"/binary")),
    ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary")).

iolist_body_gets_its_size(Config) ->
    Sock = ?config(sock, Config),
    ?assertMatch({200, #{~"content-length" := [~"5"]}, ~"abcde"}, get(Sock, ~"/iolist")),
    ?assertMatch({200, _, ~"abcde"}, get(Sock, ~"/iolist")).

head_gets_the_get_length(Config) ->
    %% HEAD sends no body but reports the length a GET would send.
    Sock = ?config(sock, Config),
    ok = gen_tcp:send(Sock, ~"HEAD /binary HTTP/1.1\r\nHost: x\r\n\r\n"),
    {200, Headers, <<>>} = recv_head(Sock),
    ?assertMatch(#{~"content-length" := [~"5"]}, Headers),
    ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary")).

own_content_length_is_kept(Config) ->
    Sock = ?config(sock, Config),
    ?assertMatch({200, #{~"content-length" := [~"5"]}, ~"hello"}, get(Sock, ~"/own-length")),
    ?assertMatch(
        {200, #{~"content-length" := [~"5"]}, ~"hello"}, get(Sock, ~"/own-length-iolist")
    ).

the_length_is_that_of_the_body(Config) ->
    %% Whatever the handler's headers say, and the next request is answered in its place.
    Sock = ?config(sock, Config),
    [
        begin
            At = {Method, Shape, Status, Statement},
            {Status, Headers, Rest} = stated(Sock, Method, Shape, Status, Statement),
            {Length, Content} = expected(Status, Shape),
            ok = framed(Headers, Length, none, At),
            Sent = iolist_to_binary([Content || Method =/= ~"HEAD"]),
            ?assertEqual(Sent, recv_rest(Sock, Rest, byte_size(Sent)), At),
            ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary"), At)
        end
     || Method <- [~"GET", ~"HEAD"],
        Shape <- shapes(),
        Status <- [200, 206, 404, 204, 205],
        Statement <- statements(Status)
    ].

shapes() ->
    [~"binary", ~"list", ~"file", ~"send_binary", ~"send_list", ~"send_file"].

%% A 204 and a 205 have no coding either.
statements(Status) when Status =:= 204; Status =:= 205 ->
    maps:keys(roadrunner_unframed_handler:codings()) ++ statements(200);
statements(_Status) ->
    maps:keys(roadrunner_unframed_handler:statements()).

expected(204, _Shape) -> {none, ~""};
expected(205, _Shape) -> {[~"0"], ~""};
expected(_Status, Shape) when Shape =:= ~"file"; Shape =:= ~"send_file" -> {[~"5"], file()};
expected(_Status, _Shape) -> {[~"5"], ~"hello"}.

file() ->
    {ok, <<Start:5/binary, _/binary>>} = file:read_file(code:which(roadrunner_unframed_handler)),
    Start.

without_a_body_one_plain_number_is_kept(Config) ->
    %% In a 304 it is that of the 200, and in a response to HEAD whose body the handler
    %% left out that of the GET (RFC 9110 §8.6). Nothing else is kept.
    Sock = ?config(sock, Config),
    [
        begin
            At = {Method, Shape, Status, Statement},
            {Status, Headers, <<>>} = stated(Sock, Method, Shape, Status, Statement),
            ok = framed(Headers, kept(Statement, Status), none, At),
            ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary"), At)
        end
     || {Method, Status, Shapes} <- [
            {~"HEAD", 200, [~"no_body", ~"send_no_body"]},
            {~"GET", 304, [~"no_body", ~"list", ~"file", ~"send_list", ~"send_file"]},
            {~"HEAD", 304, [~"no_body", ~"binary", ~"file", ~"send_no_body"]}
        ],
        Shape <- Shapes,
        Statement <- maps:keys(roadrunner_unframed_handler:statements())
    ].

kept(~"right", _Status) -> [~"5"];
kept(~"short", _Status) -> [~"2"];
kept(~"zero", _Status) -> [~"0"];
kept(~"long", _Status) -> [~"50"];
kept(~"none", 200) -> [~"0"];
kept(_Statement, _Status) -> none.

the_connection_ends_with_a_body_the_handler_coded(Config) ->
    %% Only the handler knows where it ends. So no length stands beside the coding (RFC
    %% 9112 §6.2), and a request that came along is neither answered nor handled.
    true = register(roadrunner_unframed_handler, self()),
    [
        begin
            At = {Shape, Status, Coding},
            Sock = connect(),
            ok = gen_tcp:send(Sock, [
                request(~"GET", stated_path(Shape, Status, Coding)), request(~"GET", ~"/tells")
            ]),
            {Status, Headers, Rest} = recv_head(Sock),
            ok = framed(Headers, none, coding(Coding), At),
            ?assertEqual(~"close", lists:last(maps:get(~"connection", Headers)), At),
            {_, Content} = expected(Status, Shape),
            ?assertEqual(Content, recv_to_close(Sock, Rest), At),
            ok = gen_tcp:close(Sock)
        end
     || Shape <- shapes(),
        Status <- [200, 206, 404],
        Coding <- maps:keys(roadrunner_unframed_handler:codings())
    ],
    %% One on another connection is, so the count is that of this one alone.
    ?assertMatch({200, _, ~"told"}, get(?config(sock, Config), ~"/tells")),
    receive
        told -> ok
    after 5000 -> ct:fail(no_request)
    end,
    receive
        told -> ct:fail(handled)
    after 0 -> ok
    end.

coding(~"another") -> [~"identity"];
coding(_Coding) -> [~"chunked"].

a_coding_stays_where_no_body_goes_out(Config) ->
    %% As a GET would get it, or the 200 (RFC 9112 §6.1). The connection stays open.
    Sock = ?config(sock, Config),
    [
        begin
            At = {Method, Shape, Status, Coding},
            {Status, Headers, <<>>} = stated(Sock, Method, Shape, Status, Coding),
            ok = framed(Headers, none, coding(Coding), At),
            ?assertNotEqual([~"close"], maps:get(~"connection", Headers, none), At),
            ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary"), At)
        end
     || {Method, Status} <- [{~"HEAD", 200}, {~"HEAD", 304}, {~"GET", 304}],
        Shape <- [~"no_body", ~"send_no_body" | shapes()],
        Coding <- maps:keys(roadrunner_unframed_handler:codings())
    ].

chunks_of_the_handler_are_left_alone(_Config) ->
    [
        begin
            Sock = connect(),
            ok = gen_tcp:send(Sock, request(~"GET", Path)),
            {200, Headers, Rest} = recv_head(Sock),
            ?assertMatch(#{~"connection" := [~"close"]}, Headers),
            ?assertEqual([~"chunked"], maps:get(~"transfer-encoding", Headers)),
            ?assertNot(is_map_key(~"content-length", Headers)),
            ?assertEqual(~"5\r\nhello\r\n0\r\n\r\n", recv_to_close(Sock, Rest)),
            ok = gen_tcp:close(Sock)
        end
     || Path <- [~"/chunked", ~"/chunked-iolist", ~"/send/chunked", ~"/send/chunked-iolist"]
    ].

not_modified_gets_no_content_length(Config) ->
    Sock = ?config(sock, Config),
    ok = gen_tcp:send(Sock, ~"GET /not-modified HTTP/1.1\r\nHost: x\r\n\r\n"),
    {304, Headers, <<>>} = recv_head(Sock),
    ?assertNot(is_map_key(~"content-length", Headers)),
    ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary")).

no_content_gets_no_content_length(Config) ->
    %% RFC 9110 §8.6: no `content-length` on a 204.
    Sock = ?config(sock, Config),
    ok = gen_tcp:send(Sock, ~"GET /no-content HTTP/1.1\r\nHost: x\r\n\r\n"),
    {204, Headers, <<>>} = recv_head(Sock),
    ?assertNot(is_map_key(~"content-length", Headers)),
    ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary")).

statuses_without_content_drop_a_body(Config) ->
    %% RFC 9110 §6.4.1: a 204 and a 304 have no content, so a client reads
    %% whatever follows their head as the next response.
    Sock = ?config(sock, Config),
    [
        begin
            ok = gen_tcp:send(Sock, [~"GET ", Prefix, Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
            {Status, Headers, <<>>} = recv_head(Sock),
            ?assertNot(is_map_key(~"content-length", Headers)),
            ?assertMatch({200, _, ~"hello"}, get(Sock, ~"/binary"))
        end
     || Prefix <- [~"", ~"/send"],
        {Path, Status} <- [
            {~"/no-content-body", 204},
            {~"/not-modified-body", 304},
            {~"/no-content-file", 204},
            {~"/not-modified-file", 304}
        ]
    ].

%% --- helpers ---

connect() ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), [binary, {active, false}]
    ),
    Sock.

request(Method, Path) ->
    [Method, ~" ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"].

stated_path(Shape, Status, Statement) ->
    [~"/stated/", Shape, ~"/", integer_to_binary(Status), ~"/", Statement].

stated(Sock, Method, Shape, Status, Statement) ->
    ok = gen_tcp:send(Sock, request(Method, stated_path(Shape, Status, Statement))),
    recv_head(Sock).

%% What a response of the handler's `/stated` says about where its content ends. Its
%% other headers are all there.
framed(Headers, Length, Coding, At) ->
    ?assertEqual(Length, maps:get(~"content-length", Headers, none), At),
    ?assertEqual(Coding, maps:get(~"transfer-encoding", Headers, none), At),
    ?assertMatch(
        #{
            ~"content-language" := [~"en", ~"en"],
            ~"timing-allow-origin" := [~"*", ~"*"],
            ~"te" := [~"x", ~"x"]
        },
        Headers,
        At
    ),
    ok.

%% One GET on the kept-alive connection: reads exactly `content-length`
%% bytes of body, so a missing or wrong length shows up as a stuck or
%% garbled next response rather than being hidden by a read to close.
get(Sock, Path) ->
    ok = gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nHost: x\r\n\r\n"]),
    {Status, Headers, Rest} = recv_head(Sock),
    #{~"content-length" := [Length]} = Headers,
    {Status, Headers, recv_rest(Sock, Rest, binary_to_integer(Length))}.

%% The status, headers (name to list of values), and any body bytes
%% already read past the head.
recv_head(Sock) ->
    recv_head(Sock, <<>>).

recv_head(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Rest] ->
            [<<"HTTP/1.1 ", Code:3/binary, _/binary>> | Lines] = binary:split(
                Head, ~"\r\n", [global]
            ),
            {binary_to_integer(Code), headers(Lines), Rest};
        [_] ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            recv_head(Sock, <<Acc/binary, Data/binary>>)
    end.

headers(Lines) ->
    lists:foldl(
        fun(Line, Acc) ->
            [Name, Value] = binary:split(Line, ~": "),
            nomatch = binary:match(Name, [~" ", ~"\t"]),
            Key = string:lowercase(Name),
            maps:update_with(Key, fun(Vs) -> [Value | Vs] end, [Value], Acc)
        end,
        #{},
        Lines
    ).

recv_to_close(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_to_close(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

recv_rest(_Sock, Rest, Length) when byte_size(Rest) =:= Length ->
    Rest;
recv_rest(Sock, Rest, Length) ->
    {ok, More} = gen_tcp:recv(Sock, Length - byte_size(Rest), 5000),
    <<Rest/binary, More/binary>>.
