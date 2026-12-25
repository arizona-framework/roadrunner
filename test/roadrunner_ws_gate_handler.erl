-module(roadrunner_ws_gate_handler).
-moduledoc """
Test fixture: on a `wait` text frame, tells the process in its state that it
is there, waits for `go`, then has the session hibernate. On a `flush` one it
does the same, but takes every message in its mailbox first.
""".

-behaviour(roadrunner_ws_handler).

-export([handle_frame/2]).

handle_frame(#{payload := ~"wait"}, Test) ->
    Test ! {waiting, self()},
    receive
        go -> ok
    end,
    {ok, Test, [hibernate]};
handle_frame(#{payload := ~"flush"}, Test) ->
    Test ! {waiting, self()},
    receive
        go -> ok
    end,
    ok = flush(),
    {ok, Test, [hibernate]};
handle_frame(_Frame, Test) ->
    {ok, Test}.

flush() ->
    receive
        _ -> flush()
    after 0 -> ok
    end.
