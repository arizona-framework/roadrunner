-module(roadrunner_unframed_handler).
-moduledoc """
Test fixture: buffered responses built as plain tuples, most without a
`content-length`, keyed by path, for the HTTP/1.1 framing checks.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    case roadrunner_req:path(Req) of
        <<"/send", Path/binary>> ->
            %% The same response, sent by a `{send, ...}` fun.
            Fun = fun(SendReq) ->
                ok =
                    case response(Path) of
                        {sendfile, Status, Headers, Spec} ->
                            roadrunner_send:file(Status, Headers, Spec, SendReq);
                        {Status, Headers, Body} ->
                            roadrunner_send:reply(Status, Headers, Body, SendReq)
                    end,
                SendReq
            end,
            {{send, [], Fun}, Req};
        Path ->
            {response(Path), Req}
    end.

response(~"/binary") ->
    {200, [{~"content-type", ~"text/plain"}], ~"hello"};
response(~"/iolist") ->
    {200, [{~"content-type", ~"text/plain"}], [~"ab", [~"cd", $e]]};
response(~"/own-length") ->
    {200, [{~"content-length", ~"5"}], ~"hello"};
response(~"/own-length-iolist") ->
    {200, [{~"content-length", ~"5"}], [~"hel", ~"lo"]};
response(~"/own-length-signed") ->
    {200, [{~"content-length", ~"+5"}], [~"hel", ~"lo"]};
response(~"/own-length-suffixed") ->
    {200, [{~"content-length", ~"5x"}], [~"hel", ~"lo"]};
response(~"/own-length-huge") ->
    {200, [{~"content-length", ~"99999999999999999999"}], [~"hel", ~"lo"]};
response(~"/not-modified") ->
    {304, [], [~""]};
response(~"/chunked") ->
    {200, [{~"transfer-encoding", ~"chunked"}], ~"5\r\nhello\r\n0\r\n\r\n"};
response(~"/chunked-iolist") ->
    {200, [{~"transfer-encoding", ~"chunked"}], [~"5\r\nhello\r\n", ~"0\r\n\r\n"]};
response(~"/no-content") ->
    {204, [], ~""};
response(~"/no-content-body") ->
    {204, [{~"content-length", ~"5"}], ~"stray"};
response(~"/not-modified-body") ->
    {304, [], [~"str", ~"ay"]};
response(~"/no-content-file") ->
    {sendfile, 204, [], {code:which(?MODULE), 0, 5}};
response(~"/not-modified-file") ->
    {sendfile, 304, [], {code:which(?MODULE), 0, 5}}.
