-module(roadrunner_small_credit_SUITE).
-moduledoc """
HTTP/2 responses larger than the client's windows, for clients that give credit
back in different ways: for each frame, in steps, only once a window is used up,
or a byte at a time. Each response arrives whole, and its frames do not get
smaller and smaller.
""".
-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    every_window_brings_the_whole_response/1,
    credit_for_each_frame_keeps_frames_large/1,
    credit_in_small_steps_is_no_flood/1,
    credit_for_each_small_message_is_no_flood/1,
    credit_with_raised_windows_is_no_flood/1,
    credit_with_nothing_held_is_no_flood/1,
    credit_only_once_the_window_is_used_up/1,
    streamed_pieces_and_credit_once_used_up/1,
    small_responses_end_beside_a_large_one/1,
    a_large_response_ends_beside_small_ones/1,
    a_window_made_smaller_holds_the_response/1,
    all_credit_is_spent_when_the_client_waits/1,
    credit_just_before_the_stall_timeout_counts/1,
    a_held_response_ends_with_its_trailers/1,
    a_drain_waits_for_a_held_response/1,
    a_byte_of_credit_at_a_time_brings_few_frames/1
]).
-export([handle/1]).

-define(WINDOW, 65535).
-define(MB, 1000000).

all() ->
    [
        every_window_brings_the_whole_response,
        credit_for_each_frame_keeps_frames_large,
        credit_in_small_steps_is_no_flood,
        credit_for_each_small_message_is_no_flood,
        credit_with_raised_windows_is_no_flood,
        credit_with_nothing_held_is_no_flood,
        credit_only_once_the_window_is_used_up,
        streamed_pieces_and_credit_once_used_up,
        small_responses_end_beside_a_large_one,
        a_large_response_ends_beside_small_ones,
        a_window_made_smaller_holds_the_response,
        all_credit_is_spent_when_the_client_waits,
        credit_just_before_the_stall_timeout_counts,
        a_held_response_ends_with_its_trailers,
        a_drain_waits_for_a_held_response,
        a_byte_of_credit_at_a_time_brings_few_frames
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    %% Not linked to this process, which ends before the first case.
    {ok, _} = roadrunner:start_listener(?MODULE, #{
        port => 0, routes => ?MODULE, protocols => [http2]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_suite(_Config) ->
    ok = roadrunner:stop_listener(?MODULE).

%% `/<bytes>`, or `/<bytes>/<bytes of each piece>` for a streamed one.
handle(#{path := ~"/paused"} = Req) ->
    Body = binary:copy(~"x", 60000),
    Stream = fun(Send) ->
        ok = Send(Body, nofin),
        timer:sleep(1500),
        Send(Body, fin)
    end,
    {{stream, 200, [], Stream}, Req};
handle(#{path := <<"/trailers/", Size/binary>>} = Req) ->
    Body = binary:copy(~"x", binary_to_integer(Size)),
    Stream = fun(Send) ->
        ok = Send(Body, nofin),
        Send(~"", {fin, [{~"x-end", ~"1"}]})
    end,
    {{stream, 200, [], Stream}, Req};
handle(#{path := <<"/", Path/binary>>} = Req) ->
    case [binary_to_integer(Part) || Part <- binary:split(Path, ~"/")] of
        [Size] ->
            {{200, [], binary:copy(~"x", Size)}, Req};
        [Size, Piece] ->
            {{stream, 200, [], fun(Send) -> pieces(Send, Size, binary:copy(~"x", Piece)) end}, Req}
    end.

pieces(Send, Left, Piece) when Left =< byte_size(Piece) ->
    Send(binary:part(Piece, 0, Left), fin);
pieces(Send, Left, Piece) ->
    ok = Send(Piece, nofin),
    pieces(Send, Left - byte_size(Piece), Piece).

%% ===========================================================================
%% Cases
%% ===========================================================================

%% The stream's window from 1 byte on. The connection's is what holds a
%% response back when the stream's is as large as can be.
every_window_brings_the_whole_response(Config) ->
    [
        begin
            #{responses := Responses} = client(Config, Window, Credit, [Size]),
            ?assertEqual({Window, Credit, [Size]}, {Window, Credit, Responses})
        end
     || {Window, Size} <- [
            {1, 10}, {100, 2000}, {1000, 50000}, {?WINDOW, ?MB}, {16#7FFFFFFF, ?MB}
        ],
        Credit <- [each_frame, half, used_up]
    ].

%% 40 streams share the connection's window. Under 4 KB no frame is worth its
%% while but the last of a response.
credit_for_each_frame_keeps_frames_large(Config) ->
    #{responses := Responses, frames := Frames} =
        client(Config, ?WINDOW, each_frame, lists:duplicate(40, ?MB)),
    ?assertEqual(lists:duplicate(40, ?MB), Responses),
    ct:pal("~b frames for 40 MB", [Frames]),
    ?assert(Frames =< 40 * (?MB div 4096 + 2)).

%% 1 KB and 100 bytes at a time, for the stream and for the connection:
%% thousands of WINDOW_UPDATE frames, each a part of what lets DATA out.
credit_in_small_steps_is_no_flood(Config) ->
    [
        begin
            #{responses := Responses} = client(Config, ?WINDOW, {step, Step}, [Size]),
            ?assertEqual({Step, [Size]}, {Step, Responses})
        end
     || {Step, Size} <- [{1024, 5 * ?MB}, {100, ?MB}, {7, 300000}, {1, 100000}]
    ].

%% As events or gRPC messages, 100,000 in a stream, each given back as it is read:
%% for the stream and for the connection.
credit_for_each_small_message_is_no_flood(Config) ->
    [
        begin
            Size = 100000 * Message,
            #{responses := Responses, frames := Frames} =
                client(Config, ?WINDOW, each_frame, [{Size, Message}]),
            ?assertEqual({Message, [Size]}, {Message, Responses}),
            ct:pal("~b frames for 100000 messages of ~b", [Frames, Message])
        end
     || Message <- [20, 1]
    ].

%% Clients open the window of the connection far beyond its start at once, and
%% some do so with that of a stream, by an update and not by SETTINGS.
credit_with_raised_windows_is_no_flood(Config) ->
    [
        begin
            #{socket := Socket} = Conn = connect(Config, ?WINDOW, []),
            ok = gen_tcp:send(Socket, frame({window_update, 0, Raise})),
            Conn1 = ask(Request, Conn),
            ok = gen_tcp:send(Socket, [frame({window_update, 1, OfStream}) || OfStream > 0]),
            #{got := #{1 := Got}} = until_ended(Conn1#{credit := Credit}),
            ?assertEqual({Raise, OfStream, Credit, Size}, {Raise, OfStream, Credit, Got}),
            ok = gen_tcp:close(Socket)
        end
     || Raise <- [15 * ?MB, 1000 * ?MB],
        OfStream <- [0, 200000],
        {Request, Size, Credit} <- [
            {10 * ?MB, 10 * ?MB, {step, 100}},
            {3 * ?MB, 3 * ?MB, {step, 20}},
            {?MB, ?MB, {step, 7}},
            {{2000000, 20}, 2000000, each_frame}
        ]
    ].

%% All that there is of a streamed response has been sent, and the client gives
%% it back 20 bytes at a time. The stream goes on after that.
credit_with_nothing_held_is_no_flood(Config) ->
    #{socket := Socket} = Conn = connect(Config, ?WINDOW, [paused]),
    #{got := #{1 := 60000}} = Conn1 = read_until(60000, Conn),
    ok = gen_tcp:send(Socket, [
        [frame({window_update, 0, 20}), frame({window_update, 1, 20})]
     || _ <- lists:seq(1, 3000)
    ]),
    #{got := #{1 := Whole}} = until_ended(Conn1),
    ?assertEqual(120000, Whole),
    ok = gen_tcp:close(Socket).

credit_only_once_the_window_is_used_up(Config) ->
    #{responses := Responses, took := Took} = client(Config, ?WINDOW, used_up, [10 * ?MB]),
    ?assertEqual([10 * ?MB], Responses),
    ct:pal("10 MB in ~b ms", [Took]).

%% Pieces that leave a part of the window over, as 16383 and 735 bytes.
streamed_pieces_and_credit_once_used_up(Config) ->
    [
        begin
            #{responses := Responses, took := Took} =
                client(Config, ?WINDOW, used_up, [{10 * ?MB, Piece}]),
            ?assertEqual([10 * ?MB], Responses),
            ct:pal("10 MB in pieces of ~b in ~b ms", [Piece, Took])
        end
     || Piece <- [16384, 8100]
    ].

%% Small responses take the credit that the large one waits to add up.
%% The large response came first and waits for the connection's window, as its stream has
%% a larger one. The small ones wait behind it and have their turn, whenever they come.
small_responses_end_beside_a_large_one(Config) ->
    #{socket := Socket} = Conn = connect(Config, 2 * ?MB, [?MB]),
    #{got := #{1 := 65535}} = Conn1 = until_got(65535, Conn),
    Conn2 = lists:foldl(fun ask/2, Conn1, [5, 5, 5]),
    #{got := #{1 := Large} = Got} = credit_until_small_ones_end(Conn2),
    ok = gen_tcp:close(Socket),
    ?assertEqual(#{3 => 5, 5 => 5, 7 => 5}, maps:remove(1, Got)),
    ?assert(Large < ?MB).

until_got(Bytes, #{got := #{1 := Got}} = Conn) when Got >= Bytes -> Conn;
until_got(Bytes, Conn) -> until_got(Bytes, read(10000, Conn)).

%% A frame's worth and the small ones at a time, for the connection alone.
credit_until_small_ones_end(#{got := #{1 := Large, 3 := 5, 5 := 5, 7 := 5}} = Conn) when
    Large < ?MB
->
    Conn;
credit_until_small_ones_end(#{got := #{1 := Large}} = Conn) when Large >= ?MB ->
    Conn;
credit_until_small_ones_end(#{socket := Socket} = Conn) ->
    ok = gen_tcp:send(Socket, frame({window_update, 0, 16384 + 15})),
    credit_until_small_ones_end(read_for(20, Conn)).

a_large_response_ends_beside_small_ones(Config) ->
    Small = lists:duplicate(2000, 700),
    #{responses := [Large | Others]} =
        client(Config, 16#7FFFFFFF, {step, 1024}, [?MB | Small]),
    ?assertEqual({?MB, Small}, {Large, Others}).

%% Credit has added up, too little to go on, when SETTINGS take the stream's
%% window below 0: nothing goes out, after a while neither.
a_window_made_smaller_holds_the_response(Config) ->
    #{socket := Socket} = Conn = connect(Config, ?WINDOW, [200000]),
    #{got := #{1 := ?WINDOW}} = Conn1 = read_until(?WINDOW, Conn),
    ok = gen_tcp:send(Socket, [
        frame({window_update, 0, ?MB}),
        frame({window_update, 1, 2000}),
        frame({settings, 0, [{4, 1000}]})
    ]),
    #{got := #{1 := Held}} = Conn2 = read_for(400, Conn1),
    ?assertEqual(?WINDOW, Held),
    ok = gen_tcp:send(Socket, frame({window_update, 1, 300000})),
    #{got := #{1 := Whole}} = until_ended(Conn2),
    ?assertEqual(200000, Whole),
    ok = gen_tcp:close(Socket).

%% 1000 bytes, too few to go on, come when the stream has stalled for nearly all
%% of the 1200 ms it may. They go out, and the time starts anew.
credit_just_before_the_stall_timeout_counts(_Config) ->
    with_listener(#{send_stall_timeout => 1200}, fun(Port) ->
        #{socket := Socket} = Conn = connect([{port, Port}], ?WINDOW, [200000]),
        Start = erlang:monotonic_time(millisecond),
        #{got := #{1 := ?WINDOW}} = Conn1 = read_until(?WINDOW, Conn),
        ok = gen_tcp:send(Socket, frame({window_update, 0, ?MB})),
        #{got := #{1 := ?WINDOW}} =
            Conn2 = read_for(950 - (erlang:monotonic_time(millisecond) - Start), Conn1),
        ok = gen_tcp:send(Socket, frame({window_update, 1, 1000})),
        %% Past the first timeout, and short of the second.
        #{got := #{1 := Got}} = Conn3 = read_for(500, Conn2),
        ?assertEqual(?WINDOW + 1000, Got),
        ok = gen_tcp:send(Socket, frame({window_update, 1, 300000})),
        #{got := #{1 := Whole}} = until_ended(Conn3),
        ?assertEqual(200000, Whole),
        ok = gen_tcp:close(Socket)
    end).

%% The trailers end the stream, behind the last of a body that had to wait.
a_held_response_ends_with_its_trailers(Config) ->
    #{responses := Responses, trailers := Trailers} =
        client(Config, 1000, {step, 100}, [{trailers, 20000}]),
    ?assertEqual({[20000], 1}, {Responses, Trailers}).

%% The connection ends once what waited for credit is out.
a_drain_waits_for_a_held_response(_Config) ->
    Client = self(),
    with_listener(#{}, fun(Port) ->
        #{socket := Socket} = Conn = connect([{port, Port}], ?WINDOW, [100000]),
        #{got := #{1 := ?WINDOW}} = Conn1 = read_until(?WINDOW, Conn),
        ok = gen_tcp:send(Socket, [
            frame({window_update, 0, ?MB}), frame({window_update, 1, 1000})
        ]),
        _ = spawn_link(fun() ->
            Client ! {drained, roadrunner_listener:drain(small_credit, 5000)}
        end),
        #{got := #{1 := Got}} = Conn2 = read_for(300, Conn1#{going => true}),
        ?assertEqual(?WINDOW + 1000, Got),
        ok = gen_tcp:send(Socket, frame({window_update, 1, 100000})),
        #{got := #{1 := Whole}} = until_ended(Conn2),
        ?assertEqual(100000, Whole),
        receive
            {drained, Result} -> ?assertEqual({ok, drained}, Result)
        after 5000 -> error(not_drained)
        end,
        ok = gen_tcp:close(Socket)
    end).

%% However little a client gives, it may wait for all of it before it gives more.
all_credit_is_spent_when_the_client_waits(Config) ->
    [
        begin
            %% The windows of the streams are used up, or that of the connection.
            {Window, Spent, Ids} =
                case Which of
                    connection -> {?MB, ?WINDOW, [0]};
                    stream -> {1000, 2000, [1, 3]}
                end,
            #{socket := Socket} = Conn = connect(Config, Window, [200000, 200000]),
            Conn1 = read_until(Spent, Conn),
            ?assertEqual(Spent, all_got(Conn1)),
            _ = lists:foldl(
                fun(_, {Given, Conn2}) ->
                    ok = gen_tcp:send(Socket, [
                        frame({window_update, Id, N})
                     || N <- Updates, Id <- Ids
                    ]),
                    Given1 = Given + length(Ids) * lists:sum(Updates),
                    Conn3 = read_until(Given1, Conn2),
                    ?assertEqual({Which, Updates, Given1}, {Which, Updates, all_got(Conn3)}),
                    {Given1, Conn3}
                end,
                {Spent, Conn1},
                lists:seq(1, 3)
            ),
            ok = gen_tcp:close(Socket)
        end
     || Which <- [connection, stream], Updates <- [[1], [100], [255], [100, 100], [1, 254, 300, 7]]
    ].

%% It takes the server 100 ms, and longer on a busy machine: what fails is a
%% byte that does not come at all.
read_until(Bytes, Conn) -> read_until(Bytes, Conn, 50).

read_until(Bytes, Conn, Times) ->
    case all_got(Conn) < Bytes andalso Times > 0 of
        true -> read_until(Bytes, read_for(100, Conn), Times - 1);
        false -> Conn
    end.

all_got(#{got := Got}) -> lists:sum(maps:values(Got)).

%% 20 streams with no window, opened by a byte at a time. The
%% server ends the connection for it: such updates count as frames that serve
%% nothing.
a_byte_of_credit_at_a_time_brings_few_frames(Config) ->
    Conn = connect(Config, 0, lists:duplicate(20, ?MB)),
    Ids = [2 * I - 1 || I <- lists:seq(1, 20)],
    Updates = [frame({window_update, Id, 1}) || Id <- Ids],
    #{frames := Before} = Conn1 = read_for(200, Conn),
    #{socket := Socket} = Conn1,
    Start = erlang:monotonic_time(millisecond),
    _ = [gen_tcp:send(Socket, Updates) || _ <- lists:seq(1, 200)],
    {goaway, After, ErrorCode} =
        try read_for(200, Conn1) of
            #{frames := N} -> {served, N, none}
        catch
            error:{ended_by_the_server, {goaway, _, Code, _}, N} -> {goaway, N, Code}
        end,
    ok = gen_tcp:close(Socket),
    ct:pal("~b frames for 4000 updates", [After - Before]),
    %% One for each stream at first, and one each 100 ms.
    Waits = (erlang:monotonic_time(millisecond) - Start) div 100 + 1,
    ?assert(After - Before =< 20 * (1 + Waits)),
    ?assertEqual(enhance_your_calm, ErrorCode).

%% Fun with the port of a listener of its own.
with_listener(Opts, Fun) ->
    {ok, _} = roadrunner:start_listener(small_credit, #{
        port => 0, routes => ?MODULE, protocols => [{http2, Opts}]
    }),
    try
        Fun(roadrunner_listener:port(small_credit))
    after
        _ = roadrunner:stop_listener(small_credit)
    end.

%% ===========================================================================
%% The client: one process, all requests at once (at most 90 at a time)
%% ===========================================================================

client(Config, Window, Credit, Requests) ->
    {Now, Later} = lists:split(min(90, length(Requests)), Requests),
    Start = erlang:monotonic_time(millisecond),
    #{socket := Socket} = Conn = connect(Config, Window, Now),
    Conn1 = until_ended(Conn#{credit => Credit, later => Later}),
    ok = gen_tcp:close(Socket),
    #{got := Got, frames := Frames, trailers := Trailers} = Conn1,
    #{
        trailers => Trailers,
        responses => [Bytes || _ := Bytes <- maps:iterator(Got, ordered)],
        frames => Frames,
        took => erlang:monotonic_time(millisecond) - Start
    }.

connect(Config, Window, Requests) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, proplists:get_value(port, Config), [
        binary, {active, false}, {nodelay, true}
    ]),
    ok = gen_tcp:send(Socket, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        frame({settings, 0, [{4, Window}]}),
        frame({settings, 1, []})
    ]),
    Conn = #{
        socket => Socket,
        window => Window,
        buffer => ~"",
        next => 1,
        open => 0,
        got => #{},
        used => #{0 => 0},
        frames => 0,
        trailers => 0,
        credit => none,
        later => []
    },
    lists:foldl(fun ask/2, Conn, Requests).

ask(Request, #{socket := Socket, next := Id, open := Open, got := Got, used := Used} = Conn) ->
    Path =
        case Request of
            paused -> ~"/paused";
            {trailers, Size} -> [~"/trailers/", integer_to_binary(Size)];
            {Size, Piece} -> [~"/", integer_to_binary(Size), ~"/", integer_to_binary(Piece)];
            Size -> [~"/", integer_to_binary(Size)]
        end,
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"http"},
            {~":authority", ~"localhost"},
            {~":path", iolist_to_binary(Path)}
        ],
        roadrunner_http2_hpack:new_encoder(0)
    ),
    ok = gen_tcp:send(Socket, frame({headers, Id, 5, undefined, Block})),
    Conn#{next := Id + 2, open := Open + 1, got := Got#{Id => 0}, used := Used#{Id => 0}}.

until_ended(#{open := 0} = Conn) ->
    Conn;
until_ended(Conn) ->
    until_ended(read(10000, Conn)).

%% Read and give no credit.
read_for(Ms, Conn) ->
    case read(Ms, Conn) of
        #{silent := true} = Conn1 -> maps:remove(silent, Conn1);
        Conn1 -> read_for(Ms, Conn1)
    end.

read(Ms, #{buffer := Buffer, socket := Socket} = Conn) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, Frame, Rest} ->
            taken(Frame, Conn#{buffer := Rest});
        {more, _} ->
            case gen_tcp:recv(Socket, 0, Ms) of
                {ok, Bytes} -> Conn#{buffer := <<Buffer/binary, Bytes/binary>>};
                {error, timeout} when Ms < 1000 -> Conn#{silent => true};
                {error, Reason} -> error({Reason, maps:with([got, used, frames], Conn)})
            end
    end.

taken({data, Id, Flags, _Data, Size}, #{got := Got, frames := Frames} = Conn) ->
    #{Id := Before} = Got,
    Conn1 = Conn#{got := Got#{Id := Before + Size}, frames := Frames + 1},
    Conn2 = give(Id, Size, Conn1),
    case Flags band 1 of
        1 -> ended(Conn2);
        0 -> Conn2
    end;
%% A head that ends the stream is its trailers.
taken({headers, _Id, Flags, _, _}, #{trailers := Trailers} = Conn) when Flags band 1 =:= 1 ->
    ended(Conn#{trailers := Trailers + 1});
%% A connection that drains asks whether the client saw it.
taken({ping, 0, Data}, #{socket := Socket} = Conn) ->
    ok = gen_tcp:send(Socket, frame({ping, 1, Data})),
    Conn;
%% A drain says so, and the response goes on.
taken({goaway, _, _, _}, #{going := true} = Conn) ->
    Conn;
taken(Frame, #{frames := Frames}) when
    element(1, Frame) =:= goaway; element(1, Frame) =:= rst_stream
->
    error({ended_by_the_server, Frame, Frames});
taken(_Frame, Conn) ->
    Conn.

ended(#{open := Open, later := [Next | Later]} = Conn) ->
    ask(Next, Conn#{open := Open - 1, later := Later});
ended(#{open := Open} = Conn) ->
    Conn#{open := Open - 1}.

%% Credit for `Size` bytes of a stream, and the same for the connection.
give(_Id, _Size, #{credit := none} = Conn) ->
    Conn;
give(Id, Size, #{credit := Credit, window := Window, socket := Socket, used := Used} = Conn) ->
    #{0 := All, Id := Its} = Used,
    {ConnBack, All1} = back(Credit, ?WINDOW, All + Size),
    {Back, Its1} = back(Credit, Window, Its + Size),
    %% A server that has closed is no reason to stop: reading tells why.
    _ = [
        gen_tcp:send(Socket, [
            [frame({window_update, 0, N}) || N <- ConnBack],
            [frame({window_update, Id, N}) || N <- Back]
        ])
     || ConnBack =/= [] orelse Back =/= []
    ],
    Conn#{used := Used#{0 := All1, Id := Its1}}.

%% The updates for `Used` bytes, and what is still to be given back.
back(each_frame, _Window, Used) -> {[Used || Used > 0], 0};
back(used_up, Window, Used) when Used >= Window -> {[Used], 0};
back(used_up, _Window, Used) -> {[], Used};
back(half, Window, Used) when 2 * Used >= Window -> {[Used], 0};
back(half, _Window, Used) -> {[], Used};
back({step, Step}, _Window, Used) -> {lists:duplicate(Used div Step, Step), Used rem Step}.

frame(Frame) -> iolist_to_binary(roadrunner_http2_frame:encode(Frame)).
