-module(roadrunner_ws_push_handler).
-moduledoc """
Test fixture — a WebSocket session that tells the test (its route state)
its pid and sends what it is told to `{push, Payload}`.
""".

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1, init/1, handle_frame/2, handle_info/2]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    {{websocket, ?MODULE, roadrunner_req:state(Req)}, Req}.

-spec init(pid()) -> {ok, pid()}.
init(Test) ->
    Test ! {?MODULE, self()},
    {ok, Test}.

-spec handle_frame(roadrunner_ws:frame(), pid()) -> roadrunner_ws_handler:result().
handle_frame(_Frame, Test) ->
    {ok, Test}.

-spec handle_info(term(), pid()) -> roadrunner_ws_handler:result().
handle_info({push, Payload}, Test) ->
    {reply, [{binary, Payload}], Test}.
