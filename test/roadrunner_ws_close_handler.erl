-module(roadrunner_ws_close_handler).
-moduledoc """
Test fixture for `roadrunner_ws_close_linger_SUITE`: upgrades with the
route state's `opts` as the upgrade options and tells the state's
`report` pid its session pid (`{session, Pid}`). A text frame `close`
reports `{closing, Pid}` and waits for `go` before it closes the session
with 4500, so the test can put more frames on the wire first; every other
frame is dropped.
""".

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1]).
-export([init/1, handle_frame/2]).

handle(Req) ->
    #{report := Report, opts := Opts} = roadrunner_req:state(Req),
    {{websocket, ?MODULE, Report, Opts}, Req}.

init(Report) ->
    Report ! {session, self()},
    {ok, Report}.

handle_frame(#{opcode := text, payload := ~"close"}, Report) ->
    Report ! {closing, self()},
    receive
        go -> {close, 4500, ~"bye", Report}
    end;
handle_frame(_Frame, Report) ->
    {ok, Report}.
