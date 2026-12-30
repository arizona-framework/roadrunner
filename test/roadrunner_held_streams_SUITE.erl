-module(roadrunner_held_streams_SUITE).
-moduledoc """
What a client's changes of its windows cost while many responses wait for it:
as much as while none does. Counted in reductions, not in time.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    small_updates_of_the_connection/1,
    larger_updates_of_the_connection/1,
    updates_of_an_open_connection_window/1,
    updates_with_many_waiting_for_the_connection/1,
    settings_that_change_no_window/1,
    settings_that_change_the_window_count_for_each_stream/1,
    settings_that_let_a_byte_out_of_each_stream_count/1,
    many_settings_bring_few_frames/1,
    windows_opened_by_settings_alone_bring_every_response/1,
    eight_larger_windows_work_at_once/1,
    settings_that_wait_are_not_forgotten/1,
    a_reset_stream_no_longer_waits_for_the_connection/1,
    credit_of_a_settings_counts_before_the_stall_timeout/1,
    one_settings_with_very_many_streams_is_no_flood/1,
    a_window_used_up_to_the_byte_keeps_the_stall_timeout/1,
    two_writers_of_a_held_stream_keep_their_order/1,
    a_write_after_a_settings_waits_for_what_is_held/1,
    pieces_of_several_writers_stay_whole/1,
    pieces_of_several_writers_stay_whole_over_http1/1,
    pieces_of_several_writers_stay_whole_over_http3/1,
    nothing_follows_the_end_over_http3/1,
    several_writers_of_a_stalled_stream_over_http3/1,
    every_writer_learns_that_its_client_is_gone/1,
    nobody_writes_to_a_response_that_is_over/1,
    a_response_left_without_its_end_is_reset/1,
    every_request_has_one_end_in_the_events/1,
    a_stream_with_several_writers_is_reset/1,
    the_end_waits_for_what_is_held/1,
    every_response_comes_whole/1
]).
-export([handle/1, handle_info/3]).

-define(MB, 1000000).
-define(WINDOW, 65535).
-define(HELD, 99).

all() ->
    [
        small_updates_of_the_connection,
        larger_updates_of_the_connection,
        updates_of_an_open_connection_window,
        updates_with_many_waiting_for_the_connection,
        settings_that_change_no_window,
        settings_that_change_the_window_count_for_each_stream,
        settings_that_let_a_byte_out_of_each_stream_count,
        many_settings_bring_few_frames,
        windows_opened_by_settings_alone_bring_every_response,
        eight_larger_windows_work_at_once,
        settings_that_wait_are_not_forgotten,
        a_reset_stream_no_longer_waits_for_the_connection,
        credit_of_a_settings_counts_before_the_stall_timeout,
        one_settings_with_very_many_streams_is_no_flood,
        a_window_used_up_to_the_byte_keeps_the_stall_timeout,
        two_writers_of_a_held_stream_keep_their_order,
        a_write_after_a_settings_waits_for_what_is_held,
        pieces_of_several_writers_stay_whole,
        pieces_of_several_writers_stay_whole_over_http1,
        pieces_of_several_writers_stay_whole_over_http3,
        nothing_follows_the_end_over_http3,
        several_writers_of_a_stalled_stream_over_http3,
        every_writer_learns_that_its_client_is_gone,
        nobody_writes_to_a_response_that_is_over,
        a_response_left_without_its_end_is_reset,
        every_request_has_one_end_in_the_events,
        a_stream_with_several_writers_is_reset,
        the_end_waits_for_what_is_held,
        every_response_comes_whole
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0, routes => ?MODULE, protocols => [http2]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_suite(_Config) ->
    ok = roadrunner:stop_listener(?MODULE).

%% `/<bytes>`. `/conn/<bytes>` tells the test first which process it is on.
handle(#{path := <<"/conn/", Size/binary>>} = Req) ->
    {parent, Conn} = process_info(self(), parent),
    roadrunner_held_streams_client ! {conn, Conn},
    {{200, [], binary:copy(~"x", binary_to_integer(Size))}, Req};
%% Two processes write to one response: 1000 bytes, and 100 once those are held.
%% The second waits for the test where it is asked to.
handle(#{path := <<"/two/", When/binary>>} = Req) ->
    Stream = fun(Send) ->
        Writer = self(),
        Second = spawn_link(fun() ->
            ok = until_it_waits(Writer, 500),
            case When of
                ~"now" ->
                    ok;
                ~"later" ->
                    roadrunner_held_streams_client ! {second, self()},
                    go()
            end,
            ok = Send(binary:copy(~"b", 100), nofin),
            Writer ! {self(), sent}
        end),
        ok = Send(binary:copy(~"a", 1000), nofin),
        receive
            {Second, sent} -> Send(~"c", fin)
        end
    end,
    {{stream, 200, [], Stream}, Req};
%% `/writers/<how many>/<which die>/<seed>`: each writes 12 pieces of its own.
handle(#{path := <<"/writers/", Args/binary>>} = Req) ->
    [Count, Dying, Seed] = [binary_to_integer(A) || A <- binary:split(Args, ~"/", [global])],
    Stream = fun(Send) ->
        Writers = [
            {N, spawn_monitor(fun() -> write_pieces(Send, N, Seed) end)}
         || N <- lists:seq(1, Count)
        ],
        receive
        after 30 -> ok
        end,
        _ = [exit(Pid, kill) || {N, {Pid, _}} <- Writers, N =< Dying],
        [
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
         || {_, {Pid, Ref}} <- Writers
        ],
        Send(~"", {fin, [{~"x-end", ~"1"}]})
    end,
    {{stream, 200, [], Stream}, Req};
%% Two processes and the handler's own each write more than the client takes, wait
%% for the test, and write again. With `late` they wait for it before the first
%% time too.
handle(#{path := <<"/gone/", When:4/binary, "/", Api/binary>>} = Req) ->
    Test = whereis(roadrunner_held_streams_client),
    {parent, Conn} = process_info(self(), parent),
    write_by(Api, Req, fun(Send) ->
        Write = fun(N) ->
            _ = [go() || When =:= ~"late"],
            First = attempt(Send),
            Test ! {first, N, First},
            go(),
            Test ! {second, N, attempt(Send)}
        end,
        Test ! {writers, Conn, [spawn(fun() -> Write(N) end) || N <- [1, 2]] ++ [self()]},
        Write(3)
    end);
%% The handler's own process writes more than the client takes and looks at
%% nothing but `ok`, or ends in another way of its own.
handle(#{path := <<"/alone/", Way/binary>>} = Req) ->
    Test = whereis(roadrunner_held_streams_client),
    {parent, Conn} = process_info(self(), parent),
    Test ! {handler, self(), Conn},
    Piece = binary:copy(~"x", 100000),
    Write = fun(Send) -> [ok = Send(Piece) || _ <- lists:seq(1, 1000)] end,
    case Way of
        ~"waits" ->
            go(),
            {{200, [], ~"done"}, Req};
        ~"informs" ->
            Sender = fun(Req1) ->
                go(),
                %% Until the connection knows that the client has left, which
                %% ends this process. A fun that returned before that without
                %% a response would be answered 500.
                inform_until_gone(Req1)
            end,
            {{send, [], Sender}, Req};
        ~"exit_normal" ->
            {{stream, 200, [], fun(_Send) -> exit(normal) end}, Req};
        ~"shutdown" ->
            {{stream, 200, [], fun(_Send) -> exit({shutdown, mine}) end}, Req};
        ~"sendfile" ->
            Spec = {code:which(erl_parse), 0, filelib:file_size(code:which(erl_parse))},
            {{sendfile, 206, [], Spec}, Req};
        ~"send_file" ->
            Spec = {code:which(erl_parse), 0, filelib:file_size(code:which(erl_parse))},
            Sender = fun(Req1) ->
                _ = roadrunner_send:file(206, [], Spec, Req1),
                Req1
            end,
            {{send, [], Sender}, Req};
        Api ->
            write_by(Api, Req, Write)
    end;
%% The handler's process ends, and not with an error, while the write of another
%% is held. Nobody has ended the response.
handle(#{path := ~"/left"} = Req) ->
    Test = whereis(roadrunner_held_streams_client),
    Stream = fun(Send) ->
        Other = spawn(fun() -> ok = Send(binary:copy(~"a", 1000), nofin) end),
        ok = until_it_waits(Other, 500),
        Test ! {handler, self()},
        go(),
        exit(normal)
    end,
    {{stream, 200, [], Stream}, Req};
%% The response ends, the process that wrote it too, and then another one writes.
handle(#{path := <<"/over/", Api/binary>>} = Req) ->
    Test = whereis(roadrunner_held_streams_client),
    Handler = self(),
    write_by(Api, Req, fun(Send) ->
        _ = spawn(fun() ->
            Ref = monitor(process, Handler),
            Test ! ready,
            receive
                {'DOWN', Ref, process, _, _} -> Test ! {over, attempt(Send)}
            end
        end),
        ok = Send(~"all")
    end);
%% Two write more than the client takes, and tell the test what they are told.
handle(#{path := ~"/answers"} = Req) ->
    Test = whereis(roadrunner_held_streams_client),
    Stream = fun(Send) ->
        Writers = [
            spawn_monitor(fun() ->
                Test ! {answer, N, Send(binary:copy(~"x", 5000), nofin)}
            end)
         || N <- [1, 2]
        ],
        [
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
         || {Pid, Ref} <- Writers
        ],
        Send(~"", fin)
    end,
    {{stream, 200, [], Stream}, Req};
%% The end comes from one process while the piece of another is held, and a third
%% writes after it.
handle(#{path := <<"/end/", How/binary>>} = Req) ->
    Stream = fun(Send) ->
        Test = whereis(roadrunner_held_streams_client),
        Main = self(),
        First = spawn(fun() -> ok = Send(binary:copy(~"a", 1000), nofin) end),
        ok = until_it_waits(First, 500),
        Late = spawn(fun() ->
            ok = until_it_waits(Main, 500),
            Result =
                try
                    Send(~"late", nofin)
                catch
                    Class:Reason -> {Class, Reason}
                end,
            Test ! {after_the_end, Result}
        end),
        Test ! {late, Late},
        case How of
            ~"trailers" -> Send(~"", {fin, [{~"x-end", ~"1"}]});
            ~"empty" -> Send(~"", fin);
            ~"data" -> Send(~"c", fin)
        end
    end,
    {{stream, 200, [], Stream}, Req};
handle(#{path := <<"/", Size/binary>>} = Req) ->
    {{200, [], binary:copy(~"x", binary_to_integer(Size))}, Req}.

-spec inform_until_gone(roadrunner_req:request()) -> no_return().
inform_until_gone(Req) ->
    ok = roadrunner_send:inform(103, [], Req),
    inform_until_gone(Req).

%% Fun gets a `Send/1`, as each of the three ways to write in parts has it.
write_by(~"send", Req, Fun) ->
    {{stream, 200, [], fun(Send) -> Fun(fun(Data) -> Send(Data, nofin) end) end}, Req};
write_by(~"push", Req, Fun) ->
    _ = self() ! write,
    {{loop, 200, [], Fun}, Req};
write_by(~"roadrunner_send", Req, Fun) ->
    Sender = fun(Req1) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req1),
        _ = Fun(fun(Data) -> Send(Data, nofin) end),
        Req1
    end,
    {{send, [], Sender}, Req}.

handle_info(write, Push, Fun) ->
    _ = Fun(Push),
    {stop, Fun};
handle_info(_Info, _Push, Fun) ->
    {stop, Fun}.

go() ->
    receive
        go -> ok
    end.

attempt(Send) ->
    try
        Send(binary:copy(~"x", 5000))
    catch
        Class:Reason -> {Class, Reason}
    end.

write_pieces(Send, Writer, Seed) ->
    _ = rand:seed(exsss, {Seed, Writer, 1}),
    lists:foreach(
        fun(N) ->
            Size = rand:uniform(3000),
            Piece = [<<Writer, N, Size:16>>, binary:copy(<<(Writer * 16 + N)>>, Size)],
            ok = Send(Piece, nofin)
        end,
        lists:seq(1, 12)
    ).

%% The window of the connection is used up, and each update brings a few bytes
%% of the one response that may go on. The others wait for their own windows.
small_updates_of_the_connection(Config) ->
    same_cost(Config, 5000, 1, ?HELD, 0).

larger_updates_of_the_connection(Config) ->
    same_cost(Config, 5000, 256, ?HELD, 0).

%% Nothing waits for the connection, whose window is far from used up.
updates_of_an_open_connection_window(Config) ->
    Update = frame({window_update, 0, 1}),
    None = cost(Config, 900, Update, 0, 0, open),
    Many = cost(Config, 900, Update, ?HELD, 0, open),
    told(900, None, Many),
    ?assert(Many < 2 * None).

%% All of them wait for the connection.
updates_with_many_waiting_for_the_connection(Config) ->
    same_cost(Config, 5000, 1, ?HELD, ?MB).

settings_that_change_no_window(Config) ->
    [
        begin
            Settings = frame({settings, 0, Params}),
            None = cost(Config, 900, Settings, 0, 0, used_up),
            Many = cost(Config, 900, Settings, ?HELD, 0, used_up),
            told(900, None, Many),
            ?assert(Many < 2 * None)
        end
     || Params <- [[], [{4, 0}], [{3, 100}]]
    ].

%% Each goes through all of them, so 2,000 frames that serve nothing are
%% reached with 20 of these and not with 2,000.
settings_that_change_the_window_count_for_each_stream(Config) ->
    Settings = [frame({settings, 0, [{4, N rem 2}]}) || N <- lists:seq(1, 21)],
    ?assertError(
        {ended_by_the_server, enhance_your_calm}, cost(Config, 1, Settings, ?HELD, 0, used_up)
    ),
    _ = cost(Config, 1, lists:sublist(Settings, 9), ?HELD, 0, used_up),
    ok.

%% The window of the connection is open, and each lets a DATA frame out of all
%% streams.
settings_that_let_a_byte_out_of_each_stream_count(Config) ->
    Settings = [frame({settings, 0, [{4, N}]}) || N <- lists:seq(1, 25)],
    ?assertError(
        {ended_by_the_server, enhance_your_calm}, cost(Config, 1, Settings, ?HELD, 0, open)
    ),
    _ = cost(Config, 1, lists:sublist(Settings, 9), ?HELD, 0, open),
    ok.

%% The updates of one stream, each just enough for a frame with windows as small
%% as these, bring DATA frames, which take the SETTINGS off the
%% count. All streams still get a frame for ten SETTINGS at once at most, and
%% for one more in 100 ms.
many_settings_bring_few_frames(Config) ->
    Socket = connect(Config, 0),
    ok = gen_tcp:send(Socket, [
        frame({window_update, 0, 100 * ?MB}),
        request(1, ~"/4000000"),
        [request(1 + 2 * N, ~"/1000") || N <- lists:seq(1, ?HELD)]
    ]),
    Buffer = until_answered(Socket, ~"", 1 + ?HELD),
    Start = erlang:monotonic_time(millisecond),
    ok = gen_tcp:send(Socket, [
        [
            [lists:duplicate(30, frame({window_update, 1, 256})), frame({settings, 0, [{4, N}]})]
         || N <- lists:seq(1, 300)
        ],
        frame({ping, 0, ~"all read"})
    ]),
    Frames = frames_of_others(Socket, Buffer, 0),
    Looks = 11 + (erlang:monotonic_time(millisecond) - Start) div 100,
    ct:pal("~b frames for 300 SETTINGS", [Frames]),
    ?assert(Frames =< Looks * ?HELD),
    ok = gen_tcp:close(Socket).

%% The DATA frames of all streams but the first, up to the answer to the PING.
frames_of_others(Socket, Buffer, Count) ->
    case next(Socket, Buffer) of
        {{ping, 1, _}, _Rest} -> Count;
        {{goaway, _, Code, _}, _Rest} -> error({ended_by_the_server, Code});
        {{data, Id, _, _, _}, Rest} when Id > 1 -> frames_of_others(Socket, Rest, Count + 1);
        {_Frame, Rest} -> frames_of_others(Socket, Rest, Count)
    end.

%% No WINDOW_UPDATE follows, so the last SETTINGS has to bring the rest.
windows_opened_by_settings_alone_bring_every_response(Config) ->
    Ids = [1 + 2 * N || N <- lists:seq(0, 39)],
    Socket = connect(Config, 0),
    ok = gen_tcp:send(Socket, [
        frame({window_update, 0, 100 * ?MB}), [request(Id, ~"/10000") || Id <- Ids]
    ]),
    Buffer = until_answered(Socket, ~"", 40),
    ok = gen_tcp:send(Socket, [frame({settings, 0, [{4, 1000 * N}]}) || N <- lists:seq(1, 10)]),
    ok = whole(Socket, Buffer, 40),
    ok = gen_tcp:close(Socket).

%% As a gRPC client does that learns how fast the network is, and once more
%% after a quiet time. What each brings is there before the answer to the PING
%% behind it.
eight_larger_windows_work_at_once(Config) ->
    Socket = connect(Config, 0),
    ok = gen_tcp:send(Socket, [frame({window_update, 0, 100 * ?MB}), request(1, ~"/20000000")]),
    Buffer = until_answered(Socket, ~"", 1),
    Grow = fun(Factor, Buffer0) ->
        lists:foldl(
            fun(N, BufferN) ->
                Window = Factor bsl N,
                ok = gen_tcp:send(Socket, [
                    frame({settings, 0, [{4, Window}]}), frame({ping, 0, ~"all read"})
                ]),
                {Body, Rest} = body_until_ping(Socket, BufferN, ~""),
                ?assertEqual({Window, Window - before(Window, Factor)}, {Window, byte_size(Body)}),
                Rest
            end,
            Buffer0,
            lists:seq(1, 8)
        )
    end,
    Buffer1 = Grow(256, Buffer),
    receive
    after 1100 -> ok
    end,
    _ = Grow(65536, Buffer1),
    ok = gen_tcp:close(Socket).

%% The window that was there before `Window`, and that is used up.
before(512, 256) -> 0;
before(Window, _Factor) -> Window div 2.

%% More of them than work at once, two times, so the last of each has to wait.
settings_that_wait_are_not_forgotten(Config) ->
    Socket = connect(Config, 0),
    ok = gen_tcp:send(Socket, [frame({window_update, 0, 100 * ?MB}), request(1, ~"/60000")]),
    Buffer = until_answered(Socket, ~"", 1),
    Many = fun(From) ->
        ok = gen_tcp:send(Socket, [
            frame({settings, 0, [{4, From + 1000 * N}]})
         || N <- lists:seq(1, 30)
        ])
    end,
    Many(0),
    {Body, Buffer1} = body_of(30000, Socket, Buffer, ~""),
    Many(30000),
    ?assertEqual(60000, byte_size(body(Socket, Buffer1, Body))),
    ok = gen_tcp:close(Socket).

body_of(Bytes, _Socket, Buffer, Body) when byte_size(Body) =:= Bytes -> {Body, Buffer};
body_of(Bytes, Socket, Buffer, Body) ->
    case next(Socket, Buffer) of
        {{data, 1, 0, Data, _}, Rest} ->
            body_of(Bytes, Socket, Rest, <<Body/binary, Data/binary>>);
        {_Frame, Rest} ->
            body_of(Bytes, Socket, Rest, Body)
    end.

%% The response has waited for as long as it may when the connection learns of
%% credit, and that by a SETTINGS that has to wait. The connection sleeps
%% meanwhile, so that it finds both in this order. A timer may not reach a
%% process that sleeps, so its message comes from here.
credit_of_a_settings_counts_before_the_stall_timeout(_Config) ->
    {ok, _} = roadrunner:start_listener(settled, #{
        port => 0, routes => ?MODULE, protocols => [{http2, #{send_stall_timeout => 1000}}]
    }),
    true = register(roadrunner_held_streams_client, self()),
    Socket = connect([{port, roadrunner_listener:port(settled)}], 100),
    ok = gen_tcp:send(Socket, request(1, ~"/conn/1000")),
    Conn =
        receive
            {conn, Pid} -> Pid
        after 5000 -> error(no_request)
        end,
    true = unregister(roadrunner_held_streams_client),
    Buffer = read(Socket, 100, ~""),
    true = erlang:suspend_process(Conn),
    %% Ten that let nothing out, and the one that does.
    ok = gen_tcp:send(Socket, [
        [frame({settings, 0, [{4, 100 - N}]}) || N <- lists:seq(1, 10)],
        frame({settings, 0, [{4, 1000}]})
    ]),
    ok = until_queued(Conn, 1, 300),
    receive
    after 1100 -> ok
    end,
    Conn ! {timeout, make_ref(), {roadrunner_conn_loop_http2, send_stall}},
    true = erlang:resume_process(Conn),
    ?assertEqual(900, byte_size(body(Socket, Buffer, ~""))),
    ok = gen_tcp:close(Socket),
    ok = roadrunner:stop_listener(settled).

%% So many messages wait for the connection.
until_queued(Conn, Count, Times) when Times > 0 ->
    case process_info(Conn, message_queue_len) of
        {message_queue_len, Len} when Len >= Count ->
            ok;
        _ ->
            receive
            after 20 -> ok
            end,
            until_queued(Conn, Count, Times - 1)
    end.

%% Streams that wait for the connection are reset, and then its window opens.
a_reset_stream_no_longer_waits_for_the_connection(Config) ->
    Ids = [3, 5, 7, 9],
    Socket = connect(Config, ?MB),
    ok = gen_tcp:send(Socket, request(1, ~"/65535")),
    Buffer = read(Socket, ?WINDOW, ~""),
    ok = gen_tcp:send(Socket, [request(Id, ~"/1000") || Id <- Ids]),
    Buffer1 = until_answered(Socket, Buffer, length(Ids)),
    ok = gen_tcp:send(Socket, [
        [frame({rst_stream, Id, cancel}) || Id <- [3, 5, 9]],
        frame({window_update, 0, ?MB}),
        frame({ping, 0, ~"all read"})
    ]),
    1000 = bytes_until_ping(Socket, Buffer1, 0),
    ok = gen_tcp:close(Socket).

bytes_until_ping(Socket, Buffer, Bytes) ->
    case next(Socket, Buffer) of
        {{ping, 1, _}, _Rest} -> Bytes;
        {{data, 7, _, _, Size}, Rest} -> bytes_until_ping(Socket, Rest, Bytes + Size);
        {_Frame, Rest} -> bytes_until_ping(Socket, Rest, Bytes)
    end.

%% The credit is just what the first of two responses takes, so nothing is held
%% back again after it. The other one still waits for no longer than it may.
a_window_used_up_to_the_byte_keeps_the_stall_timeout(_Config) ->
    {ok, _} = roadrunner:start_listener(stall, #{
        port => 0, routes => ?MODULE, protocols => [{http2, #{send_stall_timeout => 400}}]
    }),
    Config = [{port, roadrunner_listener:port(stall)}],
    [
        begin
            Socket = connect(Config, ?MB),
            ok = gen_tcp:send(Socket, request(1, ~"/65535")),
            Buffer = read(Socket, ?WINDOW, ~""),
            ok = gen_tcp:send(Socket, [request(3, ~"/100"), request(5, ~"/50000")]),
            Buffer1 = until_answered(Socket, Buffer, 2),
            ok = gen_tcp:send(Socket, frame({window_update, 0, Credit})),
            ?assertEqual({Credit, 5}, {Credit, until_reset(Socket, Buffer1)}),
            ok = gen_tcp:close(Socket)
        end
     || Credit <- [99, 100, 101]
    ],
    ok = roadrunner:stop_listener(stall).

%% The heads of `Count` responses have come, so their bodies wait.
until_answered(_Socket, Buffer, 0) ->
    Buffer;
until_answered(Socket, Buffer, Count) ->
    case next(Socket, Buffer) of
        {{headers, _, _, _, _}, Rest} -> until_answered(Socket, Rest, Count - 1);
        {_Frame, Rest} -> until_answered(Socket, Rest, Count)
    end.

%% The server resets the one that waits.
until_reset(Socket, Buffer) ->
    case next(Socket, Buffer) of
        {{rst_stream, 5, cancel}, _Rest} -> 5;
        {_Frame, Rest} -> until_reset(Socket, Rest)
    end.

one_settings_with_very_many_streams_is_no_flood(_Config) ->
    {ok, _} = roadrunner:start_listener(very_many, #{
        port => 0, routes => ?MODULE, protocols => [{http2, #{max_concurrent_streams => 5000}}]
    }),
    Config = [{port, roadrunner_listener:port(very_many)}],
    _ = cost(Config, 1, [frame({settings, 0, [{4, 1}]})], 4000, 0, used_up),
    ok = roadrunner:stop_listener(very_many).

same_cost(Config, Updates, Bytes, Held, Window) ->
    Update = frame({window_update, 0, Bytes}),
    None = cost(Config, Updates, Update, 0, Window, used_up),
    Many = cost(Config, Updates, Update, Held, Window, used_up),
    told(Updates, None, Many),
    %% An update that lets nothing out costs next to nothing, so not twice as
    %% much, but a little more.
    ?assert((Many - None) div Updates < 150).

told(Updates, None, Many) ->
    ct:pal("reductions for each update: ~b with none held, ~b with many", [
        None div Updates, Many div Updates
    ]).

%% The reductions of the connection for `Frame`, sent so many `Times`, with
%% `Held` responses that have a window of `Window` and one that has a large one.
cost(Config, Times, Frame, Held, Window, Which) ->
    true = register(roadrunner_held_streams_client, self()),
    Socket = connect(Config, Window),
    _ = [
        ok = gen_tcp:send(Socket, frame({window_update, 0, 100 * ?MB}))
     || Which =:= open
    ],
    ok = gen_tcp:send(Socket, [
        request(1, ~"/conn/4000000"),
        frame({window_update, 1, 5 * ?MB}),
        [request(1 + 2 * N, ~"/1000") || N <- lists:seq(1, Held)]
    ]),
    Conn =
        receive
            {conn, Pid} -> Pid
        after 5000 -> error(no_request)
        end,
    true = unregister(roadrunner_held_streams_client),
    First = #{open => 4 * ?MB, used_up => ?WINDOW},
    Buffer = read(Socket, maps:get(Which, First), ~""),
    all_waiting(Conn, 100),
    Before = reductions(Conn),
    ok = gen_tcp:send(Socket, [
        lists:duplicate(Times, Frame), frame({ping, 0, ~"all read"})
    ]),
    ok = until_ping(Socket, Buffer),
    After = reductions(Conn),
    ok = gen_tcp:close(Socket),
    After - Before.

reductions(Conn) ->
    {reductions, N} = process_info(Conn, reductions),
    N.

%% The handlers have ended, so all that they answered waits in the connection.
all_waiting(Conn, Times) ->
    Before = reductions(Conn),
    receive
    after 50 -> ok
    end,
    case reductions(Conn) of
        Before -> ok;
        _ when Times > 0 -> all_waiting(Conn, Times - 1)
    end.

%% More wait than one update serves, for the connection and for their own
%% windows, and all of it comes, also after a SETTINGS that closes the windows
%% of the streams for a while and a reset of one that waits.
every_response_comes_whole(Config) ->
    Ids = [1 + 2 * N || N <- lists:seq(0, 39)],
    Socket = connect(Config, 10000),
    ok = gen_tcp:send(Socket, [request(Id, ~"/20000") || Id <- Ids]),
    Buffer = read(Socket, ?WINDOW, ~""),
    ok = gen_tcp:send(Socket, [
        frame({rst_stream, 79, cancel}),
        frame({window_update, 0, 3000}),
        frame({settings, 0, [{4, 0}]}),
        frame({window_update, 0, 3000}),
        frame({settings, 0, [{4, 10000}]}),
        [frame({window_update, Id, 5000}) || Id <- Ids],
        [frame({window_update, 0, 100}) || _ <- lists:seq(1, 200)],
        frame({window_update, 0, 2 * ?MB}),
        [frame({window_update, Id, 5000}) || Id <- Ids]
    ]),
    ok = whole(Socket, Buffer, 39),
    ok = gen_tcp:close(Socket).

%% Both are held when the window opens, and not far enough for the first.
two_writers_of_a_held_stream_keep_their_order(Config) ->
    [
        begin
            Socket = connect(Config, 0),
            ok = gen_tcp:send(Socket, request(1, ~"/two/now")),
            Buffer = until_answered(Socket, ~"", 1),
            receive
            after 400 -> ok
            end,
            ok = gen_tcp:send(Socket, [frame({window_update, 1, Size}) || Size <- Steps]),
            ?assertEqual({Steps, in_order()}, {Steps, body(Socket, Buffer, ~"")}),
            ok = gen_tcp:close(Socket)
        end
     || Steps <- [[2000], [500, 1000], [1, 999, 1, 100], [1000, 101], [1050, 51]]
    ].

in_order() -> <<(binary:copy(~"a", 1000))/binary, (binary:copy(~"b", 100))/binary, "c">>.

%% The window opens by a SETTINGS that has to wait, as others came before it.
%% The second write comes in that time.
a_write_after_a_settings_waits_for_what_is_held(Config) ->
    true = register(roadrunner_held_streams_client, self()),
    Socket = connect(Config, 0),
    ok = gen_tcp:send(Socket, request(1, ~"/two/later")),
    Buffer = until_answered(Socket, ~"", 1),
    Second =
        receive
            {second, Pid} -> Pid
        after 5000 -> error(no_second)
        end,
    true = unregister(roadrunner_held_streams_client),
    ok = gen_tcp:send(Socket, [
        [frame({settings, 0, [{4, N}]}) || N <- lists:seq(1, 20)],
        frame({settings, 0, [{4, 5000}]}),
        frame({ping, 0, ~"all read"})
    ]),
    {Early, Buffer1} = body_until_ping(Socket, Buffer, ~""),
    ?assert(byte_size(Early) < 1000),
    Second ! go,
    ?assertEqual(in_order(), body(Socket, Buffer1, Early)),
    ok = gen_tcp:close(Socket).

%% Two or three processes write to one response, held by its own window or by that
%% of the connection. Credit comes in random parts, in all the ways there are.
%% Each piece arrives whole, and those of one process in its order.
pieces_of_several_writers_stay_whole(Config) ->
    [
        begin
            _ = rand:seed(exsss, {Seed, 7, 7}),
            Socket = held_by(Holder, Config),
            Args = lists:join($/, [integer_to_list(A) || A <- [Count, Dying, Seed]]),
            ok = gen_tcp:send(Socket, request(3, iolist_to_binary([~"/writers/", Args]))),
            Body = body_by_credit(Socket, ~"", ~"", 1, 80),
            ok = all_pieces({Seed, Holder, Count, Dying}, Count, Dying, Body),
            ok = gen_tcp:close(Socket)
        end
     || Seed <- lists:seq(1, 8), Holder <- [stream, connection], Count <- [2, 3], Dying <- [0, 1]
    ].

all_pieces(Case, Count, Dying, Body) ->
    Pieces = pieces(Body),
    lists:foreach(
        fun(Writer) ->
            Its = [N || {W, N} <- Pieces, W =:= Writer],
            ?assertEqual({Case, Writer, lists:seq(1, length(Its))}, {Case, Writer, Its}),
            ?assert(Writer =< Dying orelse length(Its) =:= 12)
        end,
        lists:seq(1, Count)
    ).

pieces_of_several_writers_stay_whole_over_http1(Config) ->
    {ok, _} = roadrunner:start_listener(http1, #{port => 0, routes => ?MODULE}),
    Port = roadrunner_listener:port(http1),
    [
        begin
            {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [
                binary, {active, false}, {recbuf, 4096}
            ]),
            ok = gen_tcp:send(Socket, [
                ~"GET /writers/3/0/",
                integer_to_list(Seed),
                ~" HTTP/1.1\r\nhost: x\r\n",
                ~"connection: close\r\n\r\n"
            ]),
            [_Head, Chunks] = binary:split(until_closed(Socket, ~""), ~"\r\n\r\n"),
            ok = all_pieces(Seed, 3, 0, dechunked(Chunks))
        end
     || Seed <- lists:seq(1, 5)
    ],
    _ = Config,
    ok = roadrunner:stop_listener(http1).

until_closed(Socket, Got) ->
    case gen_tcp:recv(Socket, 0, 10000) of
        {ok, Bytes} -> until_closed(Socket, <<Got/binary, Bytes/binary>>);
        {error, closed} -> Got
    end.

dechunked(Chunks) ->
    [Hex, Rest] = binary:split(Chunks, ~"\r\n"),
    case binary_to_integer(Hex, 16) of
        0 ->
            ~"";
        Size ->
            <<Chunk:Size/binary, "\r\n", More/binary>> = Rest,
            <<Chunk/binary, (dechunked(More))/binary>>
    end.

%% With room for all of it, and with none until all have written.
pieces_of_several_writers_stay_whole_over_http3(_Config) ->
    Port = start_http3(#{}),
    [
        begin
            {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{
                stream_window => Window
            }),
            Path = iolist_to_binary([~"/writers/3/0/", integer_to_list(Seed)]),
            {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, http3_request(Path)),
            receive
            after 100 -> ok
            end,
            ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, Id, ?MB),
            {200, _, Body} = roadrunner_quic_test_h3:collect(Conn, Id),
            ok = all_pieces({Window, Seed}, 3, 0, Body),
            roadrunner_quic_test_h3:close(Conn)
        end
     || Window <- [?MB, 100], Seed <- [1, 2, 3]
    ],
    ok = roadrunner:stop_listener(http3).

%% The client takes all of it, and what is written after the end is refused.
nothing_follows_the_end_over_http3(_Config) ->
    Port = start_http3(#{}),
    true = register(roadrunner_held_streams_client, self()),
    [
        begin
            {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{
                stream_window => Window
            }),
            Path = <<"/end/", How/binary>>,
            {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, http3_request(Path)),
            ok = until_late_waits(),
            ok = roadrunner_quic_test_h3:grant_stream_credit(Conn, Id, ?MB),
            {200, _, Body} = roadrunner_quic_test_h3:collect(Conn, Id),
            ?assertEqual({Window, How, Tail}, {Window, How, tail(1000, Body)}),
            receive
                {after_the_end, Result} ->
                    ?assertEqual({Window, How, {error, closed}}, {Window, How, Result})
            after 5000 -> error({Window, How, no_answer})
            end,
            roadrunner_quic_test_h3:close(Conn)
        end
     || Window <- [?MB, 100], {How, Tail} <- [{~"trailers", ~""}, {~"empty", ~""}, {~"data", ~"c"}]
    ],
    true = unregister(roadrunner_held_streams_client),
    ok = roadrunner:stop_listener(http3).

%% Both get the answer that their response was reset, and so the handler ends.
several_writers_of_a_stalled_stream_over_http3(_Config) ->
    Port = start_http3(#{send_stall_timeout => 300}),
    true = register(roadrunner_held_streams_client, self()),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{stream_window => 100}),
    {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, http3_request(~"/answers")),
    [
        receive
            {answer, Writer, Result} -> ?assertMatch({Writer, {error, _}}, {Writer, Result})
        after 5000 -> error({no_answer, Writer})
        end
     || Writer <- [1, 2]
    ],
    true = unregister(roadrunner_held_streams_client),
    ?assertMatch({error, {stream_reset, _}}, roadrunner_quic_test_h3:collect(Conn, Id)),
    roadrunner_quic_test_h3:close(Conn),
    ok = roadrunner:stop_listener(http3).

%% None waits for ever, and none is told that it wrote, however the stream or the
%% connection ends. The client goes while all of them wait for it, or before any
%% has written. The two others write once more when the handler has ended, so
%% that nothing is left of its stream.
every_writer_learns_that_its_client_is_gone(_Config) ->
    [
        client_goes({Protocol, Api, How, When})
     || Protocol <- [http2, http3],
        Api <- [~"send", ~"push", ~"roadrunner_send"],
        How <- [closes, resets, crash, drain],
        When <- [~"held", ~"late"]
    ].

client_goes({Protocol, Api, How, When} = Case) ->
    Port =
        case Protocol of
            http2 -> start_http2();
            http3 -> start_http3(#{})
        end,
    true = register(roadrunner_held_streams_client, self()),
    Client = ask_for_gone(Protocol, Port, <<"/gone/", When/binary, "/", Api/binary>>),
    {Conn, [_, _, Handler] = Writers} =
        receive
            {writers, Pid, Pids} -> {Pid, Pids}
        after 5000 -> error({Case, no_request})
        end,
    HandlerRef = monitor(process, Handler),
    ConnRef = monitor(process, Conn),
    _ = [ok = until_it_waits(Writer, 500) || Writer <- Writers, When =:= ~"held"],
    ok = goes(How, Protocol, Client, Conn),
    _ = [until_down(Case, ConnRef) || How =/= resets],
    _ = [Writer ! go || Writer <- Writers, When =:= ~"late"],
    _ = [refused(Case, first, N) || N <- [1, 2, 3]],
    Handler ! go,
    ok = refused(Case, second, 3),
    ok = until_down(Case, HandlerRef),
    _ = [Writer ! go || Writer <- Writers],
    _ = [refused(Case, second, N) || N <- [1, 2]],
    true = unregister(roadrunner_held_streams_client),
    _ = roadrunner:stop_listener(Protocol),
    ok.

refused(Case, Time, N) ->
    receive
        {Time, N, Answer} ->
            ?assertNotEqual({Case, Time, N, ok}, {Case, Time, N, Answer}),
            ok
    after 5000 -> error({Case, Time, N, no_answer})
    end.

until_down(Case, Ref) ->
    receive
        {'DOWN', Ref, process, _, _} -> ok
    after 5000 -> error({Case, still_there})
    end.

%% It has written, and waits for the connection to answer, or is done.
until_it_waits(Writer, Times) when Times > 0 ->
    case process_info(Writer, current_function) of
        {current_function, {Module, await, 2}} when
            Module =:= roadrunner_http2_worker_sync; Module =:= roadrunner_quic
        ->
            ok;
        undefined ->
            ok;
        {current_function, _} ->
            receive
            after 10 -> ok
            end,
            until_it_waits(Writer, Times - 1)
    end.

%% The client takes the whole response. Over all three protocols, and each way
%% to write in parts.
nobody_writes_to_a_response_that_is_over(_Config) ->
    true = register(roadrunner_held_streams_client, self()),
    [
        begin
            Path = <<"/over/", Api/binary>>,
            ok = whole_response(Protocol, Path),
            receive
                ready -> ok
            after 5000 -> error({Protocol, Api, not_ready})
            end,
            receive
                {over, Answer} ->
                    ?assertNotEqual({Protocol, Api, ok}, {Protocol, Api, Answer})
            after 5000 -> error({Protocol, Api, no_answer})
            end
        end
     || Protocol <- [http1, http2, http3], Api <- [~"send", ~"push", ~"roadrunner_send"]
    ],
    true = unregister(roadrunner_held_streams_client).

%% One start and one end, whatever the client or the handler does.
every_request_has_one_end_in_the_events(_Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    true = register(roadrunner_held_streams_client, Self),
    ok = telemetry:attach_many(
        ?MODULE,
        [[roadrunner, request, E] || E <- [start, stop, exception]],
        fun([_, _, E], _, Metadata, _) ->
            Self ! {event, E, maps:with([status, response_kind, reason], Metadata)}
        end,
        undefined
    ),
    Ways = [
        {~"send", stream, 200},
        {~"push", loop, 200},
        {~"roadrunner_send", stream, 200},
        {~"sendfile", sendfile, 206},
        {~"send_file", sendfile, 206}
    ],
    _ = [
        one_end({http1, Way, closes}, any)
     || {Way, _, _} <- Ways ++ [{~"exit_normal", stream, 200}, {~"shutdown", stream, 200}]
    ],
    _ = [
        one_end({Protocol, Way, How}, {Kind, Status})
     || Protocol <- [http2, http3],
        {Way, Kind, Status} <- Ways,
        How <- [closes, resets, crash, drain]
    ],
    _ = [
        one_end({Protocol, Way, stays}, {stream, 200})
     || Protocol <- [http2, http3], Way <- [~"exit_normal", ~"shutdown"]
    ],
    _ = [
        ok = no_response_begins(Protocol, Case, How)
     || {Protocol, Case} <- [
            {http2, waits_for_its_route},
            {http3, waits_for_its_route},
            %% Over HTTP/3 the call returns an error, and the fun goes on.
            {http2, informs}
        ],
        How <- [closes, resets]
    ],
    ok = short_answer_over_the_clients_limit(),
    ok = telemetry:detach(?MODULE),
    ok = roadrunner_event:put_handler(roadrunner_event_noop),
    true = unregister(roadrunner_held_streams_client).

one_end({Protocol, Way, How} = Case, Expected) ->
    Path = <<"/alone/", Way/binary>>,
    Client =
        case Protocol of
            http1 ->
                {ok, _} = roadrunner:start_listener(http1, #{port => 0, routes => ?MODULE}),
                {ok, Socket} = gen_tcp:connect(
                    {127, 0, 0, 1}, roadrunner_listener:port(http1), [
                        binary, {active, false}, {recbuf, 4096}
                    ]
                ),
                ok = gen_tcp:send(Socket, [~"GET ", Path, ~" HTTP/1.1\r\nhost: x\r\n\r\n"]),
                Socket;
            http2 ->
                ask_for_gone(http2, start_http2(), Path);
            http3 ->
                ask_for_gone(http3, start_http3(#{}), Path)
        end,
    {Handler, Conn} =
        receive
            {handler, Pid, Parent} -> {Pid, Parent}
        after 5000 -> error({Case, no_handler})
        end,
    Ref = monitor(process, Handler),
    _ = [ok = until_it_waits(Handler, 500) || Protocol =/= http1, How =/= stays],
    ok = leaves(Case, Client, Conn),
    ok = until_down(Case, Ref),
    [{start, _} | Ends] = events(),
    case Ends of
        [{exception, #{reason := Reason}}] ->
            %% Raised by the handler itself, as `Send` or `Push` returned an
            %% error. Over HTTP/2 only `Push` does.
            ?assertMatch({Case, {badmatch, {error, _}}}, {Case, Reason}),
            ?assert(Protocol =/= http2 orelse Way =:= ~"push");
        [{stop, #{response_kind := Kind, status := Status}}] ->
            ?assert(Expected =:= any orelse {Case, Expected} =:= {Case, {Kind, Status}});
        _ ->
            error({Case, Ends})
    end,
    _ = roadrunner:stop_listener(Protocol),
    ok.

%% The client leaves before any response began: its request waits for the one
%% before it, or its handler has only sent interim responses.
no_response_begins(Protocol, waits_for_its_route = Case, How) ->
    Route = #{
        path => ~"/alone/waits",
        handler => ?MODULE,
        max_concurrent_requests => 1,
        overload_mode => {queue, #{max_queued => 5}}
    },
    Port = start_with([Route], Protocol),
    _First = ask_for_gone(Protocol, Port, ~"/alone/waits"),
    {Handler, _} = its_handler(Case),
    Second = ask_for_gone(Protocol, Port, ~"/alone/waits"),
    ok = until_waiting(Protocol, 500),
    ok = goes(How, Protocol, Second, none),
    ok = left_unanswered({Protocol, Case, How}, [{start, #{}}, {start, #{}}]),
    Handler ! go,
    {stop, #{status := 200}} = event(Case),
    _ = roadrunner:stop_listener(Protocol),
    ok;
no_response_begins(Protocol, informs = Case, How) ->
    Port = start_with(?MODULE, Protocol),
    Client = ask_for_gone(Protocol, Port, ~"/alone/informs"),
    {Handler, _} = its_handler(Case),
    ok = goes(How, Protocol, Client, none),
    Handler ! go,
    ok = left_unanswered({Protocol, Case, How}, [{start, #{}}]),
    _ = roadrunner:stop_listener(Protocol),
    ok.

left_unanswered(Case, Starts) ->
    ?assertEqual({Case, Starts}, {Case, [event(Case) || _ <- Starts]}),
    ?assertEqual({Case, {stop, #{status => 499, response_kind => buffered}}}, {Case, event(Case)}),
    ok.

event(Case) ->
    receive
        {event, Event, Metadata} -> {Event, Metadata}
    after 5000 -> error({Case, no_event})
    end.

its_handler(Case) ->
    receive
        {handler, Pid, Conn} -> {Pid, Conn}
    after 5000 -> error({Case, no_handler})
    end.

%% A client that takes fewer header bytes than the 404 has.
short_answer_over_the_clients_limit() ->
    Socket = connect([{port, start_with([{~"/nothing", ?MODULE, undefined}], http2)}], 1000),
    ok = gen_tcp:send(Socket, [frame({settings, 0, [{6, 40}]}), request(1, ~"/else")]),
    {start, _} = event(short),
    {stop, #{status := 404}} = event(short),
    ok = gen_tcp:close(Socket),
    ok = roadrunner:stop_listener(http2).

start_with(Routes, Protocol) ->
    Tls = [{tls, roadrunner_test_certs:server_opts()} || Protocol =:= http3],
    {ok, _} = roadrunner:start_listener(
        Protocol,
        maps:merge(#{port => 0, routes => Routes, protocols => [Protocol]}, maps:from_list(Tls))
    ),
    roadrunner_listener:port(Protocol).

%% One request waits for its route.
until_waiting(Listener, Times) when Times > 0 ->
    #{routes := [#{queued := Queued}]} = roadrunner_listener:info(Listener),
    case Queued of
        1 ->
            ok;
        0 ->
            receive
            after 10 -> ok
            end,
            until_waiting(Listener, Times - 1)
    end.

leaves({_, _, stays}, _Client, _Conn) -> ok;
leaves({http1, _, closes}, Socket, _Conn) -> gen_tcp:close(Socket);
leaves({Protocol, _, How}, Client, Conn) -> goes(How, Protocol, Client, Conn).

events() ->
    receive
        {event, Event, Metadata} -> [{Event, Metadata} | events()]
    after 0 -> []
    end.

%% The client gets what was written, and learns that the rest is missing.
a_response_left_without_its_end_is_reset(Config) ->
    true = register(roadrunner_held_streams_client, self()),
    [
        begin
            Socket = connect(Config, 0),
            ok = gen_tcp:send(Socket, request(1, ~"/left")),
            Handler =
                receive
                    {handler, Pid} -> Pid
                after 5000 -> error(no_handler)
                end,
            Ref = monitor(process, Handler),
            Handler ! go,
            ok = until_down(left, Ref),
            ok = gen_tcp:send(Socket, [frame({window_update, 1, Size}) || Size <- Steps]),
            ?assertEqual({Steps, {1000, internal_error}}, {Steps, until_cut(Socket, ~"", 0)}),
            %% Its place is free again, and the connection goes on.
            ok = gen_tcp:send(Socket, [request(3, ~"/5"), frame({window_update, 3, 5})]),
            ok = until_ended(3, Socket, ~""),
            ok = gen_tcp:close(Socket)
        end
     || Steps <- [[1000], [400, 5000]]
    ],
    true = unregister(roadrunner_held_streams_client).

%% The bytes of stream 1, and how it was cut.
until_cut(Socket, Buffer, Bytes) ->
    case next(Socket, Buffer) of
        {{rst_stream, 1, Code}, _Rest} -> {Bytes, Code};
        {{data, 1, 0, _, Size}, Rest} -> until_cut(Socket, Rest, Bytes + Size);
        {_Frame, Rest} -> until_cut(Socket, Rest, Bytes)
    end.

whole_response(http1, Path) ->
    {ok, _} = roadrunner:start_listener(http1, #{port => 0, routes => ?MODULE}),
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, roadrunner_listener:port(http1), [
        binary, {active, false}
    ]),
    ok = gen_tcp:send(Socket, [~"GET ", Path, ~" HTTP/1.1\r\nhost: x\r\n\r\n"]),
    [_Head, Chunks] = binary:split(until_closed(Socket, ~""), ~"\r\n\r\n"),
    ~"all" = dechunked(Chunks),
    ok = gen_tcp:close(Socket),
    ok = roadrunner:stop_listener(http1);
whole_response(http2, Path) ->
    Socket = connect([{port, start_http2()}], 1000),
    ok = gen_tcp:send(Socket, request(1, Path)),
    ~"all" = body(Socket, ~"", ~""),
    %% The connection stays, as the write has to fail for its stream.
    ok = roadrunner:stop_listener(http2);
whole_response(http3, Path) ->
    Port = start_http3(#{}),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{}),
    {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, http3_request(Path)),
    {200, _, ~"all"} = roadrunner_quic_test_h3:collect(Conn, Id),
    receive
        {over, _} = Over -> self() ! Over
    after 5000 -> error({http3, Path, no_answer})
    end,
    roadrunner_quic_test_h3:close(Conn),
    ok = roadrunner:stop_listener(http3).

start_http2() ->
    {ok, _} = roadrunner:start_listener(http2, #{
        port => 0, routes => ?MODULE, protocols => [http2]
    }),
    roadrunner_listener:port(http2).

ask_for_gone(http2, Port, Path) ->
    Socket = connect([{port, Port}], 100),
    ok = gen_tcp:send(Socket, request(1, Path)),
    Socket;
ask_for_gone(http3, Port, Path) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{stream_window => 100}),
    {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, http3_request(Path)),
    {Conn, Id}.

goes(closes, http2, Socket, _Conn) ->
    gen_tcp:close(Socket);
goes(closes, http3, {Client, _Id}, _Conn) ->
    _ = roadrunner_quic_test_h3:close(Client),
    ok;
goes(resets, http2, Socket, _Conn) ->
    gen_tcp:send(Socket, frame({rst_stream, 1, cancel}));
goes(resets, http3, {Client, Id}, _Conn) ->
    _ = roadrunner_quic_test_h3:cancel(Client, Id),
    ok;
goes(crash, _Protocol, _Client, Conn) ->
    true = exit(Conn, kill),
    ok;
goes(drain, Protocol, _Client, _Conn) ->
    _ = roadrunner_listener:drain(Protocol, 200),
    ok.

start_http3(Opts) ->
    {ok, _} = roadrunner:start_listener(http3, #{
        port => 0,
        routes => ?MODULE,
        protocols => [{http3, Opts}],
        tls => roadrunner_test_certs:server_opts()
    }),
    roadrunner_listener:port(http3).

http3_request(Path) ->
    [
        {~":method", ~"GET"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ].

%% A connection on which the next response has to wait, for the one or the other.
held_by(stream, Config) ->
    Socket = connect(Config, 10),
    ok = gen_tcp:send(Socket, frame({window_update, 0, 100 * ?MB})),
    Socket;
held_by(connection, Config) ->
    Socket = connect(Config, ?MB),
    ok = gen_tcp:send(Socket, request(1, ~"/65535")),
    _ = read(Socket, ?WINDOW, ~""),
    Socket.

%% The body of stream 3, which its trailers end.
body_by_credit(Socket, Buffer, Body, Window, Times) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, {headers, 3, Flags, _, _}, _Rest} when Flags band 1 =:= 1 ->
            Body;
        {ok, {data, 3, 0, Data, _}, Rest} ->
            body_by_credit(Socket, Rest, <<Body/binary, Data/binary>>, Window, Times);
        {ok, {goaway, _, Code, _}, _Rest} ->
            error({ended_by_the_server, Code});
        {ok, _Frame, Rest} ->
            body_by_credit(Socket, Rest, Body, Window, Times);
        {more, _} ->
            case gen_tcp:recv(Socket, 0, 2) of
                {ok, Bytes} ->
                    body_by_credit(Socket, <<Buffer/binary, Bytes/binary>>, Body, Window, Times);
                {error, timeout} when Times > -500 ->
                    Window1 = give_some(Socket, Window, Times),
                    body_by_credit(Socket, Buffer, Body, Window1, Times - 1)
            end
    end.

give_some(Socket, Window, 0) ->
    ok = gen_tcp:send(Socket, [frame({window_update, Id, 10 * ?MB}) || Id <- [0, 3]]),
    Window;
give_some(_Socket, Window, Times) when Times < 0 ->
    Window;
give_some(Socket, Window, _Times) ->
    Some = rand:uniform(2500),
    case rand:uniform(4) of
        1 ->
            ok = gen_tcp:send(Socket, frame({window_update, 0, Some})),
            Window;
        2 ->
            ok = gen_tcp:send(Socket, frame({window_update, 3, Some})),
            Window;
        3 ->
            ok = gen_tcp:send(Socket, [frame({window_update, Id, Some}) || Id <- [3, 0]]),
            Window;
        4 ->
            ok = gen_tcp:send(Socket, frame({settings, 0, [{4, Window * 20}]})),
            min(Window + 1, 1000)
    end.

pieces(<<Writer, N, Size:16, Piece:Size/binary, Rest/binary>>) ->
    ?assertEqual(binary:copy(<<(Writer * 16 + N)>>, Size), Piece),
    [{Writer, N} | pieces(Rest)];
pieces(~"") ->
    [].

%% The connection goes on, and its other streams with it.
a_stream_with_several_writers_is_reset(Config) ->
    [
        begin
            Socket = held_by(Holder, Config),
            ok = gen_tcp:send(Socket, request(3, ~"/writers/3/1/5")),
            Buffer = until_answered(Socket, ~"", 1),
            receive
            after 60 -> ok
            end,
            ok = gen_tcp:send(Socket, [
                frame({window_update, 3, 700}),
                frame({window_update, 0, 700}),
                frame({rst_stream, 3, cancel}),
                frame({window_update, 0, ?MB}),
                request(5, ~"/5"),
                frame({window_update, 5, 1000})
            ]),
            ok = until_ended(5, Socket, Buffer),
            ok = gen_tcp:close(Socket)
        end
     || Holder <- [stream, connection]
    ].

until_ended(Id, Socket, Buffer) ->
    case next(Socket, Buffer) of
        {{data, Id, 1, _, _}, _Rest} -> ok;
        {_Frame, Rest} -> until_ended(Id, Socket, Rest)
    end.

%% And what comes after it is refused, not sent.
the_end_waits_for_what_is_held(Config) ->
    true = register(roadrunner_held_streams_client, self()),
    [
        begin
            Socket = connect(Config, 0),
            ok = gen_tcp:send(Socket, request(1, <<"/end/", How/binary>>)),
            Buffer = until_answered(Socket, ~"", 1),
            ok = until_late_waits(),
            ok = gen_tcp:send(Socket, [
                frame({window_update, 1, 400}), frame({window_update, 1, 10000})
            ]),
            ?assertEqual(
                {How, 1000, Tail}, {How, 1000, tail(1000, whole_stream(Socket, Buffer, ~""))}
            ),
            receive
                {after_the_end, Result} -> ?assertNotEqual(ok, Result)
            after 5000 -> error(no_answer)
            end,
            ok = gen_tcp:send(Socket, frame({ping, 0, ~"all read"})),
            ok = gen_tcp:close(Socket)
        end
     || {How, Tail} <- [{~"trailers", ~"end by trailers"}, {~"empty", ~""}, {~"data", ~"c"}]
    ],
    true = unregister(roadrunner_held_streams_client).

until_late_waits() ->
    receive
        {late, Late} -> until_it_waits(Late, 500)
    after 5000 -> error(no_late)
    end.

tail(Size, Body) ->
    <<First:Size/binary, Tail/binary>> = Body,
    ?assertEqual(binary:copy(~"a", Size), First),
    Tail.

%% The body of stream 1, and how it ended.
whole_stream(Socket, Buffer, Body) ->
    case next(Socket, Buffer) of
        {{data, 1, 1, Data, _}, _Rest} -> <<Body/binary, Data/binary>>;
        {{data, 1, 0, Data, _}, Rest} -> whole_stream(Socket, Rest, <<Body/binary, Data/binary>>);
        {{headers, 1, _, _, _}, _Rest} -> <<Body/binary, "end by trailers">>;
        {_Frame, Rest} -> whole_stream(Socket, Rest, Body)
    end.

body(Socket, Buffer, Body) ->
    case next(Socket, Buffer) of
        {{data, 1, 1, Data, _}, _Rest} -> <<Body/binary, Data/binary>>;
        {{data, 1, 0, Data, _}, Rest} -> body(Socket, Rest, <<Body/binary, Data/binary>>);
        {_Frame, Rest} -> body(Socket, Rest, Body)
    end.

body_until_ping(Socket, Buffer, Body) ->
    case next(Socket, Buffer) of
        {{ping, 1, _}, Rest} ->
            {Body, Rest};
        {{data, 1, 0, Data, _}, Rest} ->
            body_until_ping(Socket, Rest, <<Body/binary, Data/binary>>);
        {_Frame, Rest} ->
            body_until_ping(Socket, Rest, Body)
    end.

%% `Count` streams have ended, with all of their bodies.
whole(_Socket, _Buffer, 0) ->
    ok;
whole(Socket, Buffer, Count) ->
    case next(Socket, Buffer) of
        {{data, _Id, Flags, _, _}, Rest} -> whole(Socket, Rest, Count - (Flags band 1));
        {_Frame, Rest} -> whole(Socket, Rest, Count)
    end.

connect(Config, Window) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, ?config(port, Config), [
        binary, {active, false}, {nodelay, true}
    ]),
    ok = gen_tcp:send(Socket, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        frame({settings, 0, [{4, Window}]}),
        frame({settings, 1, []})
    ]),
    Socket.

request(Id, Path) ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"http"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        roadrunner_http2_hpack:new_encoder(0)
    ),
    frame({headers, Id, 5, undefined, Block}).

%% `Bytes` of DATA, and what came after them.
read(_Socket, 0, Buffer) ->
    Buffer;
read(Socket, Bytes, Buffer) ->
    case next(Socket, Buffer) of
        {{data, _Id, _Flags, _Data, Size}, Rest} -> read(Socket, Bytes - Size, Rest);
        {_Frame, Rest} -> read(Socket, Bytes, Rest)
    end.

until_ping(Socket, Buffer) ->
    case next(Socket, Buffer) of
        {{ping, 1, ~"all read"}, _Rest} -> ok;
        {{goaway, _, Code, _}, _Rest} -> error({ended_by_the_server, Code});
        {_Frame, Rest} -> until_ping(Socket, Rest)
    end.

next(Socket, Buffer) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, Frame, Rest} ->
            {Frame, Rest};
        {more, _} ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 10000),
            next(Socket, <<Buffer/binary, Bytes/binary>>)
    end.

frame(Frame) -> iolist_to_binary(roadrunner_http2_frame:encode(Frame)).
