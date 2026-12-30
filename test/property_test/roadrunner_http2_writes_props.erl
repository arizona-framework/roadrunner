-module(roadrunner_http2_writes_props).
-moduledoc """
Property-based tests for how an HTTP/2 connection writes what its stream
workers send.

A few streams get responses of every shape: a whole one, or a head and pieces
whose end comes with the last of them, on its own or as trailers, and at times
another process writes behind that end. Their client opens windows now and then.
The same script is played twice: once every message is dealt with before the next
one comes, and once those of a group wait in the mailbox together, where the
connection writes for several workers at once. Either way each stream gets the
same, never more than its window, and each writer the same answer. Where no window
holds anything back, a group never takes more writes than its messages one by one.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
-define(WIDE, 1_000_000).

size() ->
    frequency([{6, integer(1, 40)}, {2, integer(100, 5_000)}, {1, oneof([16_384, 16_385, 40_000])}]).

shape() ->
    oneof([
        {whole, oneof([0, size()]), oneof([[], [{~"x-end", ~"1"}]])},
        {pieces, list(size()), oneof([last, empty, trailers, open])},
        {late, non_empty(list(size())), oneof([last, empty, trailers])}
    ]).

%% The shapes of the streams, their first window, whose turn it is each time, how many
%% messages wait together each time, and what the client opens in between.
script() ->
    {
        resize(5, non_empty(list(shape()))),
        oneof([0, 1, 50, 20_000, ?WIDE]),
        list(integer(1, 5)),
        non_empty(list(integer(1, 8))),
        resize(6, list({integer(1, 5), integer(1, 30_000)}))
    }.

prop_together_as_one_by_one() ->
    ?FORALL(
        {Shapes, Window, Turns, Groups, Openings},
        script(),
        begin
            Ids = [2 * N - 1 || N <- lists:seq(1, length(Shapes))],
            Streams = [messages(Id, Shape) || {Id, Shape} <- lists:zip(Ids, Shapes)],
            Messages = with_openings(Openings, Ids, in_turn(Turns, Streams)),
            Alone = play(Ids, Window, [[Message] || Message <- Messages]),
            Together = play(Ids, Window, in_groups(Groups, Messages)),
            same(Alone, Together) andalso as_sent(Alone) andalso
                (Window < ?WIDE orelse writes(Together) =< writes(Alone))
        end
    ).

same({Streams, Answers, _}, {Streams, Answers, _}) -> true;
same(_, _) -> false.

writes({_Streams, _Answers, Writes}) -> Writes.

%% Whether the header blocks say what their workers did.
as_sent({Streams, _Answers, _Writes}) ->
    maps:fold(
        fun(Id, [{head, Head} | Rest], Acc) ->
            Acc andalso
                Head =:= [{~":status", ~"200"}, {~"x-id", integer_to_binary(Id)}] andalso
                [Trailers || {head, Trailers} <- Rest, Trailers =/= [{~"x-end", ~"1"}]] =:= []
        end,
        true,
        Streams
    ).

%% What the workers of a stream send, each message with a name for its answer. The data
%% says which piece of which stream it is of.
messages(Id, {whole, Size, Trailers}) ->
    [{h2_send_response, Id, 200, [{~"x-id", integer_to_binary(Id)}], data(Id, 0, Size), Size, Trailers}];
messages(Id, {late, Sizes, End}) ->
    messages(Id, {pieces, Sizes, End}) ++
        [{h2_send_data, me, {Id, late}, Id, ~"late", 4, false}];
messages(Id, {pieces, Sizes, End}) ->
    Head = {h2_send_headers, me, {Id, head}, Id, 200, [{~"x-id", integer_to_binary(Id)}], false},
    Last = length(Sizes),
    Pieces = [
        {h2_send_data, me, {Id, N}, Id, data(Id, N, Size), Size, End =:= last andalso N =:= Last}
     || {N, Size} <- lists:enumerate(Sizes)
    ],
    [Head | Pieces] ++
        case End of
            empty -> [{h2_send_data, me, {Id, 'end'}, Id, ~"", 0, true}];
            trailers -> [{h2_send_trailers, me, {Id, 'end'}, Id, [{~"x-end", ~"1"}]}];
            _ -> []
        end.

data(Id, N, Size) ->
    [binary:copy(<<Id, N>>, Size div 2), binary:part(<<Id, N>>, 0, Size rem 2)].

%% The messages of all streams, each time the next one of the stream whose turn it is.
in_turn(_Turns, []) ->
    [];
in_turn([], Streams) ->
    lists:append(Streams);
in_turn([Turn | Turns], Streams) ->
    {Before, [[Message | Rest] | After]} = lists:split((Turn - 1) rem length(Streams), Streams),
    [Message | in_turn(Turns, Before ++ [Rest || Rest =/= []] ++ After)].

with_openings([], _Ids, Messages) ->
    Messages;
with_openings([{N, More} | Openings], Ids, Messages) ->
    Opening = {open, lists:nth((N - 1) rem length(Ids) + 1, Ids), More},
    {Now, Later} = lists:split(min(2 * N, length(Messages)), Messages),
    Now ++ [Opening | with_openings(Openings, Ids, Later)].

in_groups(_Groups, []) ->
    [];
in_groups([Count | Counts], Messages) ->
    {Group, Rest} = lists:split(min(Count, length(Messages)), Messages),
    [Group | in_groups(Counts ++ [Count], Rest)].

%% What each stream got and each writer was told, and how many writes it took. In a
%% process of its own, as the connection talks to the one that plays its client.
play(Ids, Window, Groups) ->
    {Player, Monitor} = spawn_monitor(fun() -> exit({played, script(Ids, Window, Groups)}) end),
    receive
        {'DOWN', Monitor, process, Player, {played, Result}} -> Result;
        {'DOWN', Monitor, process, Player, Crash} -> error(Crash)
    end.

script(Ids, Window, Groups) ->
    Conn = start(),
    _ = until_answered(Conn, [
        ?PREFACE,
        frame({settings, 0, [{4, Window}]}),
        frame({window_update, 0, 1 bsl 30}),
        [frame({headers, Id, 16#05, undefined, request()}) || Id <- Ids]
    ]),
    Seen = groups(Conn, Groups, #{Id => Window || Id <- Ids}),
    Last = until_answered(Conn, [frame({window_update, Id, 1 bsl 30}) || Id <- Ids]),
    exit(Conn, kill),
    sort_out(Seen ++ Last, roadrunner_http2_hpack:new_decoder(4096), {#{}, #{}, 0}).

%% `Left` is what each stream may still get of its window.
groups(_Conn, [], _Left) ->
    [];
groups(Conn, [Group | Groups], Left0) ->
    true = erlang:suspend_process(Conn),
    _ = [Conn ! message(Message) || Message <- Group],
    true = erlang:resume_process(Conn),
    Seen = until_answered(Conn, []),
    Opened = lists:foldl(
        fun
            ({open, Id, More}, Left) -> maps:update_with(Id, fun(N) -> N + More end, Left);
            (_Write, Left) -> Left
        end,
        Left0,
        Group
    ),
    Left = lists:foldl(
        fun({Id, Size}, Before) -> maps:update_with(Id, fun(N) -> N - Size end, Before) end,
        Opened,
        [{Id, byte_size(Data)} || {write, Frames} <- Seen, {data, Id, Data, _} <- Frames]
    ),
    true = lists:all(fun(N) -> N >= 0 end, maps:values(Left)),
    Seen ++ groups(Conn, Groups, Left).

message({open, Id, More}) ->
    {roadrunner_fake_data, fake, iolist_to_binary(frame({window_update, Id, More}))};
message(Write) when element(1, Write) =:= h2_send_response ->
    Write;
message(Write) ->
    setelement(2, Write, self()).

frame(Frame) -> roadrunner_http2_frame:encode(Frame).

request() ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    iolist_to_binary(Block).

%% The worker of each stream is there and waits: what it would send comes from the script.
start() ->
    Player = self(),
    Wait = fun(_Req) ->
        Monitor = monitor(process, Player),
        receive
            {'DOWN', Monitor, process, Player, _} -> exit(normal)
        end
    end,
    Opts = roadrunner_test_proto_opts:new(
        roadrunner_test_proto_opts:with_slot_keeper(#{
            max_concurrent_requests => infinity,
            client_counter => counters:new(1, []),
            listener_name => http2_writes,
            dispatch => {handler, roadrunner_hello_handler, Wait, undefined},
            middlewares => [],
            protocols => [http2]
        })
    ),
    spawn(fun() ->
        roadrunner_conn_loop_http2:enter(
            {fake, Player},
            Opts,
            http2_writes,
            undefined,
            {erlang:monotonic_time(), http2_writes, undefined},
            <<>>
        )
    end).

%% All that the connection says until it has answered a PING behind `Input`.
until_answered(Conn, Input) ->
    Conn ! {roadrunner_fake_data, fake, iolist_to_binary([Input, frame({ping, 0, <<7:64>>})])},
    said().

said() ->
    receive
        {roadrunner_fake_send, _Conn, Data} ->
            Frames = frames(iolist_to_binary(Data)),
            case lists:member({ping, 7}, Frames) of
                true -> [];
                false -> [{write, Frames} | said()]
            end;
        {h2_send_ack, Name} ->
            [{answer, Name, ack} | said()];
        {h2_send_reset, Name, _Id, _Why} ->
            [{answer, Name, reset} | said()]
    after 5_000 -> error(no_answer)
    end.

frames(<<>>) ->
    [];
frames(<<Len:24, Type, Flags, _:1, Id:31, Payload:Len/binary, Rest/binary>>) ->
    Frame =
        case Type of
            0 -> {data, Id, Payload, Flags band 1};
            1 -> {head, Id, Payload, Flags band 1};
            3 -> {reset, Id, Payload, 0};
            6 -> {ping, binary:decode_unsigned(Payload)};
            _ -> {other, Type}
        end,
    [Frame | frames(Rest)].

%% By stream what came on it, DATA joined, as windows cut it in other places.
sort_out([], _Dec, {Streams, Answers, Writes}) ->
    {maps:map(fun(_Id, Got) -> lists:reverse(Got) end, Streams), Answers, Writes};
sort_out([{answer, Name, Answer} | Rest], Dec, {Streams, Answers, Writes}) ->
    %% One answer for each write.
    false = is_map_key(Name, Answers),
    sort_out(Rest, Dec, {Streams, Answers#{Name => Answer}, Writes});
sort_out([{write, Frames} | Rest], Dec0, {Streams0, Answers, Writes}) ->
    {Streams, Dec} = lists:foldl(fun got/2, {Streams0, Dec0}, Frames),
    sort_out(Rest, Dec, {Streams, Answers, Writes + 1}).

got({other, _Type}, Acc) ->
    Acc;
got({head, Id, Block, End}, {Streams, Dec}) ->
    {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
    Fields = [Field || {Name, _} = Field <- Headers, Name =/= ~"date"],
    {on_stream(Id, [{head, Fields}], End, Streams), Dec1};
got({data, Id, Data, End}, {Streams, Dec}) ->
    {on_stream(Id, [{data, Data} || Data =/= <<>>], End, Streams), Dec};
got({reset, Id, Code, _}, {Streams, Dec}) ->
    {Streams#{Id => [{reset, Code} | maps:get(Id, Streams, [])]}, Dec}.

on_stream(Id, New, End, Streams) ->
    Before = maps:get(Id, Streams, []),
    %% Nothing comes behind the end of a stream.
    false = lists:member('end', Before),
    Got =
        case {New, Before} of
            {[{data, More}], [{data, Data} | Older]} -> [{data, <<Data/binary, More/binary>>} | Older];
            {_, _} -> New ++ Before
        end,
    Streams#{Id => ['end' || End =:= 1] ++ Got}.
