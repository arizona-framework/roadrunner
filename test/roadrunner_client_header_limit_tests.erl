-module(roadrunner_client_header_limit_tests).
-moduledoc """
What the HTTP/2 and HTTP/3 stream workers log about a response over the
client's own header limit: a client picks that limit, so one that
announces a small limit must not be able to fill the log, while headers
over a usual one are the handler's mistake and stay visible.
""".

-include_lib("eunit/include/eunit.hrl").

%% The logger handler callback.
-export([log/2]).

%% A usual client limit, and a value over it.
-define(USUAL, 8192).
-define(BIG, 9000).

headers_test_() ->
    [
        {spawn,
            {lists:concat([Protocol, " ", Case]), fun() ->
                ?assertEqual({Exit, Logged}, run(Protocol, Limit, buffered(Size)))
            end}}
     || Protocol <- [h2, h3],
        {Case, Limit, Size, Exit, Logged} <- [
            {"within the limit", 500, 10, normal, []},
            {"over a small limit, answered 500", 500, 1000, normal, []},
            {"over a usual limit, answered 500", ?USUAL, ?BIG, normal, [error]},
            {"limit under every answer", 0, 10, too_large(Protocol), []}
        ]
    ].

trailers_test_() ->
    %% They come after the status, so the worker ends for its stream to be
    %% reset: with a plain exit, which the emulator does not report as the
    %% crash of a process.
    [
        {spawn,
            {lists:concat([Protocol, " ", Case]), fun() ->
                ?assertEqual({Exit, Logged}, run(Protocol, Limit, streamed(Size)))
            end}}
     || Protocol <- [h2, h3],
        {Case, Limit, Size, Exit, Logged} <- [
            {"trailers within the limit", 500, 10, normal, []},
            {"trailers over a small limit", 500, 1000, too_large(Protocol), []},
            {"trailers over a usual limit", ?USUAL, ?BIG, too_large(Protocol), [error]}
        ]
    ].

too_large(h2) -> header_list_too_large;
too_large(h3) -> field_section_too_large.

buffered(Size) ->
    fun(Req) -> {{200, [{~"x-big", binary:copy(~"v", Size)}], ~"ok"}, Req} end.

streamed(Size) ->
    Trailers = [{~"x-big", binary:copy(~"v", Size)}],
    fun(Req) -> {{stream, 200, [], fun(Send) -> Send(~"body", {fin, Trailers}) end}, Req} end.

%% Run a worker answering with `Handle` for a client with this `Limit`.
%% Returns how it exited and the levels it logged at, `debug` left out as
%% the default level does. A handler runs in the process that logs, so what
%% the worker logged is here by its `'DOWN'`.
run(Protocol, Limit, Handle) ->
    #{level := Level} = logger:get_primary_config(),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
    ok = logger:set_primary_config(level, info),
    try
        {Worker, Ref} = (worker(Protocol)):start(
            self(),
            1,
            #{
                method => ~"GET",
                target => ~"/",
                path => ~"/",
                version => {2, 0},
                headers => [],
                request_id => ~"id",
                listener_name => ?MODULE,
                peer => undefined,
                scheme => https
            },
            roadrunner_test_proto_opts:new(#{
                dispatch => {handler, ?MODULE, Handle, undefined}, handler_spawn_opts => []
            }),
            Limit,
            undefined
        ),
        {serve(Worker, Ref), logged(Worker)}
    after
        ok = logger:set_primary_config(level, Level),
        ok = logger:remove_handler(?MODULE)
    end.

worker(h2) -> roadrunner_http2_stream_worker;
worker(h3) -> roadrunner_http3_stream_worker.

%% Stand in for the connection: take every write until the worker exits.
serve(Worker, Ref) ->
    receive
        {'DOWN', Ref, process, Worker, Reason} ->
            Reason;
        {h2_send_headers, Worker, Tag, _, _, _, _} ->
            Worker ! {h2_send_ack, Tag},
            serve(Worker, Ref);
        {h2_send_data, Worker, Tag, _, _, _, _} ->
            Worker ! {h2_send_ack, Tag},
            serve(Worker, Ref);
        {h2_send_trailers, Worker, Tag, _, _} ->
            Worker ! {h2_send_ack, Tag},
            serve(Worker, Ref);
        {quic_send, Worker, Tag, _, _, _} ->
            Worker ! {quic_reply, Tag, ok},
            serve(Worker, Ref)
    end.

%% Other tests' processes may log too: only the worker's own count.
logged(Worker) ->
    receive
        {logged, Worker, Level} -> [Level | logged(Worker)]
    after 0 -> []
    end.

log(#{level := Level, meta := #{pid := Pid}}, #{config := Test}) ->
    Test ! {logged, Pid, Level}.
