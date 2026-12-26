-module(roadrunner_held_handler).
-moduledoc """
Test fixture: tells the test process (the route state) which process serves
the request, waits until it is told to go on, whatever else it is sent, and
answers.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    roadrunner_req:state(Req) ! {?MODULE, self()},
    receive
        go_on -> {roadrunner_resp:text(200, ~"done"), Req}
    end.
