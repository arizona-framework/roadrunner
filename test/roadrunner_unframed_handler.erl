-module(roadrunner_unframed_handler).
-moduledoc """
Test fixture: buffered responses built as plain tuples, most without a
`content-length`, keyed by path, for the HTTP/1.1 framing checks.
`/stated/<shape>/<status>/<statement>` is a response of 5 bytes whose headers
say where they end in one of the ways that `statements/0` and `codings/0` have.
""".

-behaviour(roadrunner_handler).

-export([handle/1]).
-export([statements/0, codings/0]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    case roadrunner_req:path(Req) of
        <<"/stated/", Path/binary>> ->
            [Shape, Status, Statement] = binary:split(Path, ~"/", [global]),
            #{Statement := Headers} = maps:merge(statements(), codings()),
            {stated(Shape, binary_to_integer(Status), kept() ++ Headers ++ kept()), Req};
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

stated(~"binary", Status, Headers) ->
    {Status, Headers, ~"hello"};
stated(~"list", Status, Headers) ->
    {Status, Headers, [~"hel", ~"lo"]};
stated(~"no_body", Status, Headers) ->
    {Status, Headers, ~""};
stated(~"file", Status, Headers) ->
    {sendfile, Status, Headers, {code:which(?MODULE), 0, 5}};
stated(<<"send_", Shape/binary>>, Status, Headers) ->
    {send, [], fun(Req) ->
        ok =
            case stated(Shape, Status, Headers) of
                {sendfile, Status, Headers, Spec} ->
                    roadrunner_send:file(Status, Headers, Spec, Req);
                {Status, Headers, Body} ->
                    roadrunner_send:reply(Status, Headers, Body, Req)
            end,
        Req
    end}.

%% These say nothing about it, though their names begin as those that do.
kept() ->
    [{~"content-language", ~"en"}, {~"Timing-Allow-Origin", ~"*"}, {~"te", ~"x"}].

-spec statements() -> #{binary() => roadrunner_http:headers()}.
statements() ->
    #{
        ~"none" => [],
        ~"right" => [{~"content-length", ~"5"}],
        ~"short" => [{~"content-length", ~"2"}],
        ~"zero" => [{~"content-length", ~"0"}],
        ~"long" => [{~"content-length", ~"50"}],
        ~"huge" => [{~"content-length", ~"99999999999999999999"}],
        ~"signed" => [{~"content-length", ~"+5"}],
        ~"suffixed" => [{~"content-length", ~"5x"}],
        ~"spaced" => [{~"content-length", ~" 5"}],
        ~"listed" => [{~"content-length", ~"5, 5"}],
        ~"empty" => [{~"content-length", ~""}],
        ~"twice" => [{~"content-length", ~"5"}, {~"content-length", ~"5"}],
        ~"short_and_right" => [{~"content-length", ~"2"}, {~"content-length", ~"5"}],
        ~"right_and_short" => [{~"content-length", ~"5"}, {~"Content-Length", ~"2"}],
        ~"letters" => [{~"Content-Length", ~"2"}],
        ~"space_behind_the_name" => [{~"content-length ", ~"2"}],
        ~"tab_ahead_of_the_name" => [{~"\tContent-Length", ~"2"}],
        ~"space_behind_a_coding" => [{~"transfer-encoding ", ~"chunked"}],
        ~"right_and_tab_ahead_of_a_coding" => [
            {~"content-length", ~"5"}, {~"\tTransfer-Encoding", ~"chunked"}
        ]
    }.

%% The same for a body that the handler has coded itself.
-spec codings() -> #{binary() => roadrunner_http:headers()}.
codings() ->
    #{
        ~"chunked" => [{~"transfer-encoding", ~"chunked"}],
        ~"other_letters" => [{~"Transfer-Encoding", ~"chunked"}],
        ~"another" => [{~"transfer-encoding", ~"identity"}],
        ~"with_the_length" => [{~"transfer-encoding", ~"chunked"}, {~"content-length", ~"5"}],
        ~"behind_a_length" => [{~"content-length", ~"2"}, {~"transfer-encoding", ~"chunked"}],
        ~"behind_odd_ones" => [
            {~"Content-Length ", ~"2"},
            {~"transfer-encoding\t", ~"chunked"},
            {~"transfer-encoding", ~"chunked"}
        ],
        ~"kept_alive" => [{~"transfer-encoding", ~"chunked"}, {~"connection", ~"keep-alive"}]
    }.

response(~"/tells") ->
    ?MODULE ! told,
    {200, [], ~"told"};
response(~"/binary") ->
    {200, [{~"content-type", ~"text/plain"}], ~"hello"};
response(~"/iolist") ->
    {200, [{~"content-type", ~"text/plain"}], [~"ab", [~"cd", $e]]};
response(~"/own-length") ->
    {200, [{~"content-length", ~"5"}], ~"hello"};
response(~"/own-length-iolist") ->
    {200, [{~"content-length", ~"5"}], [~"hel", ~"lo"]};
response(~"/chunked") ->
    {200, [{~"transfer-encoding", ~"chunked"}], ~"5\r\nhello\r\n0\r\n\r\n"};
response(~"/chunked-iolist") ->
    {200, [{~"transfer-encoding", ~"chunked"}], [~"5\r\nhello\r\n", ~"0\r\n\r\n"]};
response(~"/not-modified") ->
    {304, [], [~""]};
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
