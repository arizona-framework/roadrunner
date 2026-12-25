-module(roadrunner_ws_gate_handler).
-moduledoc """
Test fixture: on a `wait` text frame, tells the process in its state that it
is there, waits for `go`, then has the session hibernate.
""".

-behaviour(roadrunner_ws_handler).

-export([handle_frame/2]).

handle_frame(#{payload := ~"wait"}, Test) ->
    Test ! {waiting, self()},
    receive
        go -> ok
    end,
    {ok, Test, [hibernate]};
handle_frame(_Frame, Test) ->
    {ok, Test}.
