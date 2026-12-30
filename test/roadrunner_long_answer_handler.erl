-module(roadrunner_long_answer_handler).
-moduledoc """
Test fixture for `roadrunner_long_answer_SUITE`: answers that last, each after a large
request body or with a large first state. The route state is `{What, Report}`; `Report`
is told the pid of the process that runs the answer once it has begun, and the size of
the request's body. Both wait for `stop`.
""".

-behaviour(roadrunner_handler).

-export([handle/1, handle_info/3]).

handle(Req) ->
    handle(roadrunner_req:state(Req), Req).

handle({loop, Report}, Req) ->
    self() ! {begun, Report, body_size(Req)},
    {{loop, 200, [], binary:copy(~"s", 1000000)}, Req};
handle({stream, Report}, Req) ->
    Size = body_size(Req),
    {{stream, 200, [], fun(Send) -> until_stop(Send, Report, Size) end}, Req}.

handle_info({begun, Report, Size}, Push, _Large) ->
    _ = Push(~"begun"),
    Report ! {begun, self(), Size},
    {ok, small};
handle_info(stop, _Push, State) ->
    {stop, State};
handle_info(_Other, _Push, State) ->
    {ok, State}.

until_stop(Send, Report, Size) ->
    ok = Send(~"begun", nofin),
    Report ! {begun, self(), Size},
    receive
        stop -> Send(~"done", fin)
    end.

body_size(Req) ->
    {ok, Body, _} = roadrunner_req:read_body(Req),
    iolist_size(Body).
