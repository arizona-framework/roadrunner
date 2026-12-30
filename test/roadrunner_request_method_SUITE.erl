-module(roadrunner_request_method_SUITE).
-moduledoc """
A middleware may give the handler another method than the client sent. What goes out is
framed by the client's own.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    head_that_the_handler_takes_for_get/1,
    get_that_the_handler_takes_for_head/1,
    stream_goes_by_the_method_too/1
]).
%% Handler callback.
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        head_that_the_handler_takes_for_get,
        get_that_the_handler_takes_for_head,
        stream_goes_by_the_method_too
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Small = filename:join(?config(priv_dir, Config), "small.txt"),
    Large = filename:join(?config(priv_dir, Config), "large.txt"),
    ok = file:write_file(Small, content(~"small")),
    ok = file:write_file(Large, content(~"large")),
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0,
        routes => [
            {<<"/", Seen/binary, "/:shape">>, ?MODULE, {Seen, #{small => Small, large => Large}}}
         || Seen <- [~"GET", ~"HEAD", ~"same"]
        ],
        middlewares => [{fun seen_as/3, ~"same"}]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_suite(_Config) ->
    ok = roadrunner:stop_listener(?MODULE).

%% The first part of the path is the method that the handler gets, or `Same`.
seen_as(#{path := Path} = Req, Next, Same) ->
    case binary:split(Path, ~"/", [global]) of
        [_, Same, _Shape] -> Next(Req);
        [_, Seen, _Shape] -> Next(Req#{method := Seen})
    end.

handle(Req) ->
    #{~"shape" := Shape} = roadrunner_req:bindings(Req),
    {Seen, Files} = roadrunner_req:state(Req),
    true = Seen =:= ~"same" orelse roadrunner_req:method(Req) =:= Seen,
    {response(Shape, Files), Req}.

response(~"whole", _Files) ->
    {200, [], content(~"whole")};
response(~"small", #{small := File}) ->
    file(File);
response(~"large", #{large := File}) ->
    file(File);
response(~"stream", _Files) ->
    {stream, 200, [{~"content-length", ~"5"}], fun(Send) -> ok = Send(~"whole", fin) end};
response(~"sent_whole", _Files) ->
    {send, [], fun(Req) ->
        ok = roadrunner_send:reply(200, [], content(~"sent_whole"), Req),
        Req
    end};
response(~"sent_large", #{large := File}) ->
    {send, [], fun(Req) ->
        {sendfile, 200, Headers, Spec} = file(File),
        ok = roadrunner_send:file(200, Headers, Spec, Req),
        Req
    end};
response(~"sent_stream", _Files) ->
    {send, [], fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [{~"content-length", ~"5"}], Req),
        ok = Send(~"whole", fin),
        Req
    end}.

file(File) ->
    Size = filelib:file_size(File),
    {sendfile, 200, [{~"content-length", integer_to_binary(Size)}], {File, 0, Size}}.

%% A small file goes out in one write with its head, a large one on its own.
content(Shape) when Shape =:= ~"large"; Shape =:= ~"sent_large" -> binary:copy(~"l", 100_000);
content(Shape) -> Shape.

shapes() ->
    [~"whole", ~"small", ~"large", ~"sent_whole", ~"sent_large"].

%% --- cases ---

head_that_the_handler_takes_for_get(Config) ->
    %% The length is that of the content.
    _ = [
        begin
            Requests = [request(~"HEAD", ~"/GET/", Shape), request(~"GET", ~"/same/", ~"whole")],
            Sock = asked(Config, Requests, Way),
            {Head, Rest} = head(Sock, <<>>),
            ?assertEqual(byte_size(content(Shape)), Head, {Shape, Way}),
            ?assertEqual({~"whole", <<>>}, body(Sock, head(Sock, Rest)), {Shape, Way}),
            ok = gen_tcp:close(Sock)
        end
     || Shape <- shapes(), Way <- [one_by_one, together]
    ],
    ok.

get_that_the_handler_takes_for_head(Config) ->
    _ = [
        begin
            Requests = [request(~"GET", ~"/HEAD/", Shape), request(~"GET", ~"/same/", ~"whole")],
            Sock = asked(Config, Requests, Way),
            {Body, Rest} = body(Sock, head(Sock, <<>>)),
            ?assertEqual(content(Shape), Body, {Shape, Way}),
            ?assertEqual({~"whole", <<>>}, body(Sock, head(Sock, Rest)), {Shape, Way}),
            ok = gen_tcp:close(Sock)
        end
     || Shape <- shapes(), Way <- [one_by_one, together]
    ],
    ok.

stream_goes_by_the_method_too(Config) ->
    %% The connection closes after it. In a response to HEAD the length is that of the
    %% content a GET gets, which has none beside its chunks.
    _ = [
        begin
            Sock = asked(Config, [request(Method, Path, Shape)], one_by_one),
            {Length, _Rest} = head(Sock, <<>>),
            ?assertEqual(Expected, Length, {Method, Shape}),
            ok = gen_tcp:close(Sock)
        end
     || {Method, Path, Expected} <- [{~"HEAD", ~"/GET/", 5}, {~"GET", ~"/HEAD/", undefined}],
        Shape <- [~"stream", ~"sent_stream"]
    ],
    ok.

%% --- helpers ---

request(Method, Path, Shape) ->
    [Method, ~" ", Path, Shape, ~" HTTP/1.1\r\nhost: x\r\n\r\n"].

%% `one_by_one`, the next request leaves once the server had time to answer the one before.
asked(Config, Requests, Way) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}, {nodelay, true}], 5000
    ),
    ok =
        case Way of
            together -> gen_tcp:send(Sock, Requests);
            one_by_one -> lists:foreach(fun(Request) -> ok = sent(Sock, Request) end, Requests)
        end,
    Sock.

sent(Sock, Request) ->
    ok = gen_tcp:send(Sock, Request),
    receive
    after 20 -> ok
    end.

%% The content-length of the next response, and what came after its head.
head(Sock, Bytes) ->
    case binary:split(Bytes, ~"\r\n\r\n") of
        [<<"HTTP/1.1 200 OK\r\n", Lines/binary>>, Rest] ->
            Headers = [
                list_to_tuple(binary:split(Line, ~": "))
             || Line <- binary:split(Lines, ~"\r\n", [global])
            ],
            case proplists:get_value(~"content-length", Headers) of
                undefined -> {undefined, Rest};
                Length -> {binary_to_integer(Length), Rest}
            end;
        [_Part] ->
            head(Sock, more(Sock, Bytes))
    end.

body(_Sock, {Length, Bytes}) when byte_size(Bytes) >= Length ->
    split_binary(Bytes, Length);
body(Sock, {Length, Bytes}) ->
    body(Sock, {Length, more(Sock, Bytes)}).

more(Sock, Bytes) ->
    {ok, More} = gen_tcp:recv(Sock, 0, 5000),
    <<Bytes/binary, More/binary>>.
