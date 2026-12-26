-module(roadrunner_slow_reader_handler).
-moduledoc """
Test fixture: tells the test process (the route state) which process
serves the request, then answers with a large body, buffered at
`/buffered`, through `sendfile` at `/sendfile` (the state's file), and
streamed at `/stream` as the body in one chunk and a short last chunk, and
at `/loop` as one push of a loop response that then goes on.
""".

-behaviour(roadrunner_handler).

-export([handle/1, handle_info/3]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    #{test := Test, file := File, size := Size} = roadrunner_req:state(Req),
    Test ! {?MODULE, self()},
    Headers = [{~"content-type", ~"application/octet-stream"}],
    case roadrunner_req:path(Req) of
        ~"/buffered" -> {{200, Headers, binary:copy(~"x", Size)}, Req};
        ~"/sendfile" -> {{sendfile, 200, Headers, {File, 0, Size}}, Req};
        ~"/stream" -> {{stream, 200, Headers, stream(Size)}, Req};
        ~"/loop" -> {{loop, 200, Headers, loop(Size)}, Req}
    end.

loop(Size) ->
    _ = self() ! push,
    Size.

handle_info(push, Push, Size) ->
    _ = Push(binary:copy(~"x", Size)),
    {ok, Size};
handle_info({roadrunner_disconnect, closed}, _Push, Size) ->
    {ok, Size}.

stream(Size) ->
    fun(Send) ->
        ok = Send(binary:copy(~"x", Size), nofin),
        ok = Send(~"end", fin)
    end.
