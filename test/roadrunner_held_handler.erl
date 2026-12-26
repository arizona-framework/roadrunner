-module(roadrunner_held_handler).
-moduledoc """
Test fixture: tells the test process (the route state) which process serves
the request, waits until it is told to go on, whatever else it is sent, and
answers. For `/answers-first` it streams its whole answer before it waits.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(#{target := ~"/answers-first"} = Req) ->
    Fun = fun(Send) ->
        ok = Send(~"done", fin),
        wait(Req)
    end,
    {{stream, 200, [], Fun}, Req};
handle(Req) ->
    ok = wait(Req),
    {roadrunner_resp:text(200, ~"done"), Req}.

wait(Req) ->
    roadrunner_req:state(Req) ! {?MODULE, self()},
    receive
        go_on -> ok
    end.
