-module(roadrunner_ws_unfinished_handler).
-moduledoc """
Test fixture for `roadrunner_ws_unfinished_SUITE`: upgrades with the route
state's `opts` when it has them, tells its `report` pid its session pid
(`{session, Pid}`) and why it ended (`{terminated, Reason}`), echoes each
message, hibernates on a ping carrying `hibernate`, and on a message from
the test closes (`close`) or raises (`crash`).
""".

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1]).
-export([init/1, handle_frame/2, handle_control/2, handle_info/2, terminate/2]).

handle(Req) ->
    case roadrunner_req:state(Req) of
        #{report := Report, opts := Opts} -> {{websocket, ?MODULE, Report, Opts}, Req};
        #{report := Report} -> {{websocket, ?MODULE, Report}, Req}
    end.

init(Report) ->
    Report ! {session, self()},
    {ok, Report}.

handle_frame(#{opcode := Opcode, payload := Payload}, Report) ->
    {reply, [{Opcode, Payload}], Report}.

handle_control(#{opcode := ping, payload := ~"hibernate"}, Report) ->
    {ok, Report, [hibernate]};
handle_control(_Frame, Report) ->
    {ok, Report}.

handle_info(close, Report) ->
    {close, Report};
handle_info(crash, _Report) ->
    error(crash).

terminate(Reason, Report) ->
    Report ! {terminated, Reason}.
