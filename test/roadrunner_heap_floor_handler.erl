-module(roadrunner_heap_floor_handler).
-moduledoc """
Test fixture for `roadrunner_heap_floor_SUITE` and
`roadrunner_stream_heap_floor_SUITE`. The route state picks what it does:
`{alloc, Report}` builds a large live term before it answers (so the
heap of the process running it grows) and tells `Report` that pid;
`{send_alloc, Report}` does the same in a `{send, ...}` fun;
`{gated_alloc, Report}` tells `Report` its pid, waits for `go`, then
builds a smaller one, and `{gated, Report}` answers without that;
`{garbage, Report}` tells `Report` its pid and
makes a lot of short-lived garbage while keeping little live;
`{work, Report}` tells `Report` its pid, keeps as many words live as its
path says while it makes garbage of as many as that says, and answers
with what its collections kept, 0 if it made none; `{tuple_work, Report}`
does so with garbage of which nothing is live at a collection;
`{work_stream, Report}` and `{work_send_stream, Report}` do that work before
they stream for long, as a `stream` response and from a `{send, ...}` fun;
`{gated_stream, Report}` starts a stream from such a fun, tells `Report` its
pid and waits for `go` before it ends the stream; `{ok, Report}` and
`{send_ok, Report}` tell `Report` their pid and answer `ok`, the second from
a fun;
`{stream_garbage, Report}` and `{send_stream_garbage, Report}` tell
`Report` their pid and stream a body, making that garbage between its
chunks, as a `stream` response and from a `{send, ...}` fun;
`{send_stream_alloc, Report}` tells `Report` its pid, starts a stream
from a `{send, ...}` fun and builds a live term before it ends it;
`{min_heap, Report}` tells `Report` its pid and answers with its
`min_heap_size`; `stream_min_heap` and `send_stream_min_heap` stream
the running process's `min_heap_size` as their body, as a `stream`
response and from a `{send, ...}` fun; `{loop, Report}` tells `Report`
its pid and answers with a `loop` response that ends when the client
goes; `report` answers with the running process's
`min_heap_size`; `{heap, Report}` tells `Report` its pid and answers with
its heap's size; `{ws, Report}` (or `{ws, Report, Opts}`, with upgrade
options) upgrades, tells `Report` the session's pid and `min_heap_size`,
and takes messages: `alloc` builds a large live term, `small_alloc` a
small one, `report` tells
`Report` the session's `min_heap_size` and `hibernate` hibernates.

As an event handler it does that work when a request to a path with
`/event_work/` in it ends, and tells the process registered under this
module's name what its collections had kept by then.
""".

-behaviour(roadrunner_event_handler).
-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1]).
-export([handle_event/2]).
-export([init/1, handle_frame/2, handle_info/2, handle_info/3]).

handle(Req) ->
    handle(roadrunner_req:state(Req), Req).

handle({alloc, Report}, Req) ->
    Report ! {conn, self()},
    %% About 40,000 words kept live until the handler returns.
    Live = lists:seq(1, 20000),
    {roadrunner_resp:text(200, integer_to_binary(length(Live))), Req};
handle({send_alloc, Report}, Req) ->
    {
        {send, [], fun(R) ->
            Report ! {conn, self()},
            %% About 40,000 words kept live until the fun has answered.
            Live = lists:seq(1, 20000),
            ok = roadrunner_send:reply(200, [], integer_to_binary(length(Live)), R),
            R
        end},
        Req
    };
handle({gated_alloc, Report}, Req) ->
    Report ! {gated, self()},
    receive
        go -> ok
    end,
    Live = lists:seq(1, 2000),
    {roadrunner_resp:text(200, integer_to_binary(length(Live))), Req};
handle({gated, Report}, Req) ->
    Report ! {gated, self()},
    receive
        go -> ok
    end,
    {roadrunner_resp:text(200, ~"ok"), Req};
handle({garbage, Report}, Req) ->
    Report ! {conn, self()},
    %% About 40,000 words of garbage, at most 100 of them live at once.
    ok = garbage(400),
    {roadrunner_resp:text(200, ~"ok"), Req};
handle({work, Report}, Req) ->
    Report ! {conn, self()},
    {roadrunner_resp:text(200, integer_to_binary(work(Req))), Req};
handle({tuple_work, Report}, Req) ->
    Report ! {conn, self()},
    {roadrunner_resp:text(200, integer_to_binary(work(Req, fun tuple_garbage/1))), Req};
handle({work_stream, Report}, Req) ->
    Report ! {conn, self()},
    Kept = work(Req),
    {
        {stream, 200, [], fun(Send) ->
            ok = garbage(400),
            Send(integer_to_binary(Kept), fin)
        end},
        Req
    };
handle({gated_stream, Report}, Req) ->
    {
        {send, [], fun(R) ->
            {ok, Send} = roadrunner_send:stream(200, [], R),
            Report ! {gated, self()},
            receive
                go -> ok
            end,
            ok = Send(<<>>, fin),
            R
        end},
        Req
    };
handle({work_send_stream, Report}, Req) ->
    {
        {send, [], fun(R) ->
            Report ! {conn, self()},
            Kept = work(R),
            {ok, Send} = roadrunner_send:stream(200, [], R),
            ok = garbage(400),
            ok = Send(integer_to_binary(Kept), fin),
            R
        end},
        Req
    };
handle({ok, Report}, Req) ->
    Report ! {conn, self()},
    {roadrunner_resp:text(200, ~"ok"), Req};
handle({send_ok, Report}, Req) ->
    {
        {send, [], fun(R) ->
            Report ! {conn, self()},
            ok = roadrunner_send:reply(200, [], ~"ok", R),
            R
        end},
        Req
    };
handle({stream_garbage, Report}, Req) ->
    Report ! {conn, self()},
    {{stream, 200, [], fun stream_garbage/1}, Req};
handle({send_stream_garbage, Report}, Req) ->
    {
        {send, [], fun(R) ->
            Report ! {conn, self()},
            {ok, Send} = roadrunner_send:stream(200, [], R),
            ok = stream_garbage(Send),
            R
        end},
        Req
    };
handle({send_stream_alloc, Report}, Req) ->
    {
        {send, [], fun(R) ->
            Report ! {conn, self()},
            {ok, Send} = roadrunner_send:stream(200, [], R),
            %% About 5,000 words kept live until the stream ends, in a few
            %% reductions (collecting a much larger heap would itself take
            %% more than the short body the floor learns from).
            Live = erlang:make_tuple(5000, 0),
            ok = Send(integer_to_binary(tuple_size(Live)), fin),
            R
        end},
        Req
    };
handle({min_heap, Report}, Req) ->
    Report ! {conn, self()},
    {roadrunner_resp:text(200, integer_to_binary(min_heap_size())), Req};
handle({heap, Report}, Req) ->
    Report ! {conn, self()},
    {heap_size, Words} = process_info(self(), heap_size),
    {roadrunner_resp:text(200, integer_to_binary(Words)), Req};
handle(stream_min_heap, Req) ->
    {{stream, 200, [], fun(Send) -> Send(integer_to_binary(min_heap_size()), fin) end}, Req};
handle(send_stream_min_heap, Req) ->
    {
        {send, [], fun(R) ->
            {ok, Send} = roadrunner_send:stream(200, [], R),
            ok = Send(integer_to_binary(min_heap_size()), fin),
            R
        end},
        Req
    };
handle({loop, Report}, Req) ->
    Report ! {conn, self()},
    {{loop, 200, [], Report}, Req};
handle(report, Req) ->
    {roadrunner_resp:text(200, integer_to_binary(min_heap_size())), Req};
handle({ws, Report}, Req) ->
    {{websocket, ?MODULE, Report}, Req};
handle({ws, Report, Opts}, Req) ->
    {{websocket, ?MODULE, Report, Opts}, Req}.

init(Report) ->
    Report ! {ws_session, self()},
    Report ! {ws_min_heap_size, min_heap_size()},
    {ok, Report}.

handle_frame(_Frame, Report) ->
    {ok, Report}.

handle_info(alloc, Report) ->
    %% About 40,000 words kept live until the callback returns.
    Live = lists:seq(1, 20000),
    Report ! {ws_alloc, length(Live)},
    {ok, Report};
handle_info(small_alloc, Report) ->
    %% About 1,000 words: under the default `ws.heap_floor` `min`.
    Live = lists:seq(1, 500),
    Report ! {ws_alloc, length(Live)},
    {ok, Report};
handle_info(report, Report) ->
    Report ! {ws_min_heap_size, min_heap_size()},
    {ok, Report};
handle_info(hibernate, Report) ->
    Report ! ws_hibernating,
    {ok, Report, [hibernate]}.

%% The `loop` response: it only waits for the client to go.
handle_info({roadrunner_disconnect, _Reason}, _Push, Report) ->
    {stop, Report}.

%% Four chunks with about 40,000 words of garbage before each.
stream_garbage(Send) ->
    ok = lists:foreach(
        fun(_) ->
            ok = garbage(400),
            ok = Send(~"chunk", nofin)
        end,
        lists:seq(1, 4)
    ),
    Send(<<>>, fin).

handle_event(request_start, Req) ->
    roadrunner_req:path(Req);
handle_event(request_stop, {Path, _Status, _Kind}) ->
    case binary:split(Path, ~"/event_work/") of
        [_, Sizes] ->
            [Keep, Garbage] = binary:split(Sizes, ~"/"),
            ?MODULE ! {kept, work(Keep, Garbage, fun garbage/1)};
        [_] ->
            ok
    end;
handle_event(_Event, _Args) ->
    ok.

work(Req) ->
    work(Req, fun garbage/1).

work(Req, MakeGarbage) ->
    #{~"keep" := Keep, ~"garbage" := Garbage} = roadrunner_req:bindings(Req),
    work(Keep, Garbage, MakeGarbage).

%% What this process's collections have kept, on its heap or an old one, once
%% it has made `Garbage` words of garbage with `Keep` words live.
work(Keep, Garbage, MakeGarbage) ->
    Size = binary_to_integer(Keep) div 2,
    Live = lists:seq(1, Size),
    ok = MakeGarbage(binary_to_integer(Garbage) div 100),
    {garbage_collection_info, Info} = process_info(self(), garbage_collection_info),
    Size = length(Live),
    proplists:get_value(recent_size, Info) + proplists:get_value(old_heap_block_size, Info).

%% As much garbage as `garbage/1` makes, in small results that are looked at and
%% dropped, so nothing new is live when the process collects.
tuple_garbage(Hundreds) ->
    triples(25 * Hundreds).

triples(0) ->
    ok;
triples(N) ->
    {N, _, _} = triple(N),
    triples(N - 1).

triple(N) ->
    {N, N, N}.

garbage(0) ->
    ok;
garbage(N) ->
    50 = length(lists:seq(1, 50)),
    garbage(N - 1).

min_heap_size() ->
    {min_heap_size, Words} = process_info(self(), min_heap_size),
    Words.
