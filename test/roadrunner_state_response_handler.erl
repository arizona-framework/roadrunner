-module(roadrunner_state_response_handler).
-moduledoc """
Test fixture: answers with its route state as the response, as it is, so a
test can hand the connection any response, including one that cannot go
on the wire.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    {roadrunner_req:state(Req), Req}.
