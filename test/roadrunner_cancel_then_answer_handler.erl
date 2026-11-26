-module(roadrunner_cancel_then_answer_handler).
-moduledoc """
Test fixture: sets a deadline of the route's state in milliseconds on its
stream (`roadrunner_send_writer:cancel_after/2`), then answers at once, so
the connection resets the stream at the deadline if flow control still
holds the response back then.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    Ms = roadrunner_req:state(Req),
    {
        {send, [], fun(R) ->
            {ok, _TRef} = roadrunner_send_writer:cancel_after(Ms, R),
            ok = roadrunner_send:reply(200, [], ~"ok", R),
            R
        end},
        Req
    }.
