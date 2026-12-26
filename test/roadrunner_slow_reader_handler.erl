-module(roadrunner_slow_reader_handler).
-moduledoc """
Test fixture: answers with a large body, as the path asks: `/buffered`,
`/sendfile` (the route state's file), `/stream` (the body in one chunk and a
short last chunk), `/loop` (the body as one push, then the loop goes on) and
`/ws`, a WebSocket session that answers any message with it.
""".

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1, handle_info/3, handle_frame/2]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    #{file := File, size := Size} = roadrunner_req:state(Req),
    Headers = [{~"content-type", ~"application/octet-stream"}],
    case roadrunner_req:path(Req) of
        ~"/buffered" ->
            {{200, Headers, body(Size)}, Req};
        ~"/sendfile" ->
            {{sendfile, 200, Headers, {File, 0, Size}}, Req};
        ~"/stream" ->
            {{stream, 200, Headers, stream(Size)}, Req};
        ~"/loop" ->
            _ = self() ! push,
            {{loop, 200, Headers, Size}, Req};
        ~"/ws" ->
            {{websocket, ?MODULE, Size}, Req}
    end.

handle_info(push, Push, Size) ->
    _ = Push(body(Size)),
    {ok, Size};
handle_info({roadrunner_disconnect, closed}, _Push, Size) ->
    {ok, Size}.

handle_frame(_Frame, Size) ->
    {reply, [{binary, body(Size)}], Size}.

stream(Size) ->
    fun(Send) ->
        _ = Send(body(Size), nofin),
        Send(~"end", fin)
    end.

body(Size) ->
    binary:copy(~"x", Size).
