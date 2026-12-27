-module(roadrunner_manual_body_handler).
-moduledoc """
Test fixture for manual body mode over HTTP/2 and HTTP/3. The route's state
picks what the handler does with the body:

- `read`: read it all and answer with its size (413 with the reason when
  the read fails)
- `reject`: answer 401 without reading it
- `{reject, Pid}`: the same, telling `Pid` where it runs, `{rejecting, _}`
- `has_body`: answer with `roadrunner_req:has_body/1`, before any read
- `pieces` / `chunks`: read it 4 bytes at a time / chunk by chunk and answer
  `Count:Total`
- `{gated, Name}`: register as `Name`, wait for `go`, then `read`
- `{report, Pid}`: read it and send `Pid` the outcome, `{read_result, _}`
- `{gated_report, Name, Pid}`: `{gated, Name}`, then `{report, Pid}`
- `{announce_report, Pid}`: send `Pid` `reading`, then `{report, Pid}`
- `{gated_pieces, Name, Pid}`: register as `Name`, wait for `go`, read
  100000 bytes and send `Pid` `first_piece`, then read the rest and answer
  with the total
- `{answer_first, Name, Pid}`: stream a complete response, then try to read
  the body and send `Pid` the outcome, `{read_after_answer, _}`, then
  register as `Name` and wait for `go`
- `stream_echo`: start a streamed answer, then read the body and stream it
  back
- `read_then_stream`: read the body, then stream it back
- `{stream_after_read, Pid}`: read the body, then start a streamed answer
  and write to it, sending `Pid` `{read_result, _}` and `{write_result, _}`
- `echo_pieces`: a `{send, ...}` fun that starts a streamed answer, then
  sends back each piece of the body as it arrives, ending with it
- `{retimed, Pid}`: give the reads no time at all, then `{report, Pid}`
- `{retimed_send, Pid}`: the same from a `{send, ...}` fun, which then
  replies `200` itself
- `answer_unread`: give the reads no deadline, then answer `400`
  without reading the body
- `{unbounded, Pid}`: give the reads no deadline, then `{report, Pid}`
- `{spawned_report, Pid}`: read the body in a process the handler spawns,
  then send `Pid` the outcome, `{read_result, _}`
- `{held_report, Pid}`: send `Pid` `{held, Self}`, wait for `go`, then
  `{report, Pid}`
- `{piece_then_held_report, Pid}`: read 10 bytes of the body, send `Pid`
  `{held, Self}`, wait for `go`, then `{report, Pid}` for the rest (its
  size counts only the rest)
- `{pieces_report, Pid}`: read the body a byte at a time, then send
  `Pid` the outcome, `{read_result, _}`
- `{held_unread, Pid}`: send `Pid` `{held, Self}`, wait for `go`, then
  answer `200` without reading the body
""".

-behaviour(roadrunner_handler).

-export([handle/1]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    behave(roadrunner_req:state(Req), Req).

behave(read, Req) ->
    case roadrunner_req:read_body(Req) of
        {ok, Body, Req2} -> {roadrunner_resp:text(200, integer_to_binary(iolist_size(Body))), Req2};
        {error, Reason} -> {roadrunner_resp:text(413, atom_to_binary(Reason)), Req}
    end;
behave(has_body, Req) ->
    {roadrunner_resp:text(200, atom_to_binary(roadrunner_req:has_body(Req))), Req};
behave(reject, Req) ->
    {roadrunner_resp:text(401, ~"no"), Req};
behave({reject, Pid}, Req) ->
    Pid ! {rejecting, self()},
    behave(reject, Req);
behave(stream_echo, Req) ->
    Fun = fun(Send) ->
        {ok, Body, _} = roadrunner_req:read_body(Req),
        _ = Send(Body, fin),
        ok
    end,
    {{stream, 200, [{~"content-type", ~"text/plain"}], Fun}, Req};
behave(echo_pieces, Req) ->
    Fun = fun(Req0) ->
        {ok, Send} = roadrunner_send:stream(200, [{~"content-type", ~"text/plain"}], Req0),
        echo(Send, Req0)
    end,
    {{send, [], Fun}, Req};
behave({retimed_send, Pid}, Req) ->
    Fun = fun(Req0) ->
        Result = roadrunner_req:read_body(roadrunner_req:set_body_timeout(0, Req0)),
        Pid ! {read_result, Result},
        ok = roadrunner_send:reply(200, [], ~"ok", Req0),
        Req0
    end,
    {{send, [], Fun}, Req};
behave({retimed, Pid}, Req) ->
    behave({report, Pid}, roadrunner_req:set_body_timeout(0, Req));
behave({spawned_report, Pid}, Req) ->
    Self = self(),
    Reader = spawn_link(fun() ->
        Result =
            case roadrunner_req:read_body(Req) of
                {ok, Body, _} -> {ok, iolist_size(Body)};
                {error, _} = E -> E
            end,
        Self ! {self(), Result}
    end),
    Result =
        receive
            {Reader, R} -> R
        end,
    Pid ! {read_result, Result},
    {roadrunner_resp:text(200, ~"ok"), Req};
behave({unbounded, Pid}, Req) ->
    behave({report, Pid}, roadrunner_req:set_body_timeout(infinity, Req));
behave(answer_unread, Req) ->
    {roadrunner_resp:text(400, ~"no"), roadrunner_req:set_body_timeout(infinity, Req)};
behave({stream_after_read, Pid}, Req) ->
    Fun = fun(Req0) ->
        Read =
            case roadrunner_req:read_body(Req0) of
                {ok, Body, _} -> {ok, iolist_size(Body)};
                {error, _} = E -> E
            end,
        Pid ! {read_result, Read},
        Write =
            case roadrunner_send:stream(200, [], Req0) of
                {ok, Send} -> Send(~"late", nofin);
                {error, _} = Refused -> Refused
            end,
        Pid ! {write_result, Write},
        Req0
    end,
    {{send, [], Fun}, Req};
behave(read_then_stream, Req) ->
    {ok, Body, _} = roadrunner_req:read_body(Req),
    Fun = fun(Send) ->
        _ = Send(Body, fin),
        ok
    end,
    {{stream, 200, [{~"content-type", ~"text/plain"}], Fun}, Req};
behave(pieces, Req) ->
    count(Req, fun(R) -> roadrunner_req:read_body(R, #{length => 4}) end, 0, 0);
behave(chunks, Req) ->
    count(Req, fun roadrunner_req:read_body_chunked/1, 0, 0);
behave({gated, Name}, Req) ->
    true = register(Name, self()),
    receive
        go -> ok
    end,
    behave(read, Req);
behave({report, Pid}, Req) ->
    Result =
        case roadrunner_req:read_body(Req) of
            {ok, Body, _} -> {ok, iolist_size(Body)};
            {error, _} = E -> E
        end,
    Pid ! {read_result, Result},
    {roadrunner_resp:text(200, ~"ok"), Req};
behave({announce_report, Pid}, Req) ->
    Pid ! reading,
    behave({report, Pid}, Req);
behave({held_report, Pid}, Req) ->
    ok = hold(Pid),
    behave({report, Pid}, Req);
behave({piece_then_held_report, Pid}, Req) ->
    {more, _Piece, Req1} = roadrunner_req:read_body(Req, #{length => 10}),
    ok = hold(Pid),
    behave({report, Pid}, Req1);
behave({pieces_report, Pid}, Req) ->
    Pid ! {read_result, bytewise(Req, 0)},
    {roadrunner_resp:text(200, ~"ok"), Req};
behave({held_unread, Pid}, Req) ->
    ok = hold(Pid),
    {roadrunner_resp:text(200, ~"ok"), Req};
behave({gated_report, Name, Pid}, Req) ->
    true = register(Name, self()),
    receive
        go -> ok
    end,
    behave({report, Pid}, Req);
behave({gated_pieces, Name, Pid}, Req) ->
    true = register(Name, self()),
    receive
        go -> ok
    end,
    {more, First, Req1} = roadrunner_req:read_body(Req, #{length => 100000}),
    Pid ! first_piece,
    {ok, Rest, Req2} = roadrunner_req:read_body(Req1),
    Total = iolist_size(First) + iolist_size(Rest),
    {roadrunner_resp:text(200, integer_to_binary(Total)), Req2};
behave({answer_first, Name, Pid}, Req) ->
    Fun = fun(Send) ->
        _ = Send(~"done", fin),
        Pid ! {read_after_answer, roadrunner_req:read_body(Req)},
        true = register(Name, self()),
        receive
            go -> ok
        end
    end,
    {{stream, 200, [{~"content-type", ~"text/plain"}], Fun}, Req}.

bytewise(Req, Total) ->
    case roadrunner_req:read_body(Req, #{length => 1}) of
        {more, Byte, Req1} -> bytewise(Req1, Total + iolist_size(Byte));
        {ok, Byte, _} -> {ok, Total + iolist_size(Byte)};
        {error, _} = E -> E
    end.

hold(Pid) ->
    Pid ! {held, self()},
    receive
        go -> ok
    end.

count(Req, Read, Count, Total) ->
    case Read(Req) of
        {more, Bytes, Req2} ->
            count(Req2, Read, Count + 1, Total + iolist_size(Bytes));
        {ok, Bytes, Req2} ->
            Size = iolist_size(Bytes),
            Out = [integer_to_binary(Count + 1), ~":", integer_to_binary(Total + Size)],
            {roadrunner_resp:text(200, Out), Req2}
    end.

%% Send back each piece of the body as it arrives, the last one ending the
%% answer.
echo(Send, Req) ->
    case roadrunner_req:read_body_chunked(Req) of
        {more, Piece, Req1} ->
            ok = Send(Piece, nofin),
            echo(Send, Req1);
        {ok, Last, Req1} ->
            ok = Send(Last, fin),
            Req1
    end.
