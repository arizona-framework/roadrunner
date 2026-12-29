-module(roadrunner_split_cookies_SUITE).
-moduledoc """
Cookies that a client splits into fields, over HTTP/2 and HTTP/3: the handler
gets them as one, a connection keeps them as one, and the parts count for the size
limit.
""".
-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, init_per_group/2, end_per_group/2]).
-export([
    the_handler_gets_one_cookie/1,
    parts_over_the_size_limit_are_refused/1,
    a_connection_keeps_one_cookie/1
]).
-export([handle/1]).

all() -> [{group, http2}, {group, http3}].

groups() ->
    Cases = [
        the_handler_gets_one_cookie,
        parts_over_the_size_limit_are_refused,
        a_connection_keeps_one_cookie
    ],
    [{http2, [], Cases}, {http3, [], Cases}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([roadrunner, ssl]),
    Config.

end_per_suite(_Config) -> ok.

init_per_group(Protocol, Config) ->
    Opts =
        case Protocol of
            http2 -> #{protocols => [http2]};
            http3 -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}
        end,
    {ok, _} = roadrunner:start_listener(?MODULE, Opts#{port => 0, routes => ?MODULE}),
    [{protocol, Protocol} | Config].

end_per_group(_Protocol, _Config) ->
    ok = roadrunner:stop_listener(?MODULE).

handle(#{headers := Headers} = Req) ->
    {{200, [], [[Value, ~"|"] || {~"cookie", Value} <- Headers]}, Req}.

%% ===========================================================================
%% Cases
%% ===========================================================================

the_handler_gets_one_cookie(Config) ->
    Parts = [{~"cookie", ~"a=1"}, {~"x", ~"y"}, {~"cookie", ~"b=2"}, {~"cookie", ~""}],
    Asked = client(Config),
    ?assertEqual({200, ~"a=1; b=2; |"}, answer(ask(Parts, true, Asked))),
    ?assertEqual({200, ~"a=1|"}, answer(ask([hd(Parts)], true, Asked))).

%% Each part counts its name and 32 bytes: 862 empty ones fit 32 KB.
parts_over_the_size_limit_are_refused(Config) ->
    Part = {~"cookie", ~""},
    Client = client(Config),
    ?assertMatch({431, _}, answer(ask(lists:duplicate(900, Part), true, Client))),
    ?assertMatch({200, _}, answer(ask(lists:duplicate(800, Part), true, Client))).

%% What a connection keeps of its requests does not depend on how the client split
%% their cookies.
a_connection_keeps_one_cookie(Config) ->
    [One, Many] = [held_after(Parts, client(Config)) || Parts <- [1, 800]],
    ct:pal("~b bytes with one part, ~b with 800", [One, Many]),
    %% The joined cookies, and some for the measuring.
    ?assert(Many - One < 400000).

%% The memory of a connection with some requests of so many parts, whose bodies are
%% still to come.
held_after(Parts, Client) ->
    _ = [ask(lists:duplicate(Parts, {~"cookie", ~""}), false, Client) || _ <- lists:seq(1, 50)],
    %% Answered behind them, without a body, so they have all been taken.
    {200, _} = answer(ask([], true, Client)),
    Held = held(Client),
    ok = close(Client),
    Held.

%% The memory of the server's processes for this client, once its handlers are done.
held({_Kind, _Conn, _Ids, Before} = Client) ->
    Labels = [{proc_lib:get_label(Pid), Pid} || Pid <- processes() -- Before],
    Pids = [
        Pid
     || {Label, Pid} <- Labels, is_tuple(Label), lists:member(?MODULE, tuple_to_list(Label))
    ],
    ?assertNotEqual([], Pids),
    case
        [
            Pid
         || {{Worker, _StreamId}, Pid} <- Labels,
            Worker =:= roadrunner_http2_stream_worker orelse
                Worker =:= roadrunner_http3_stream_worker
        ]
    of
        [] ->
            _ = [garbage_collect(Pid) || Pid <- Pids],
            lists:sum([Bytes || Pid <- Pids, {memory, Bytes} <- [process_info(Pid, memory)]]);
        [_ | _] ->
            erlang:yield(),
            held(Client)
    end.

%% ===========================================================================
%% Clients that can leave a request open
%% ===========================================================================

client(Config) ->
    Before = processes(),
    case proplists:get_value(protocol, Config) of
        http2 ->
            {ok, Socket} = gen_tcp:connect(
                {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), [binary, {active, false}]
            ),
            ok = gen_tcp:send(Socket, [
                ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
                %% No header table, so each answer can be read by itself.
                frame({settings, 0, [{1, 0}]}),
                frame({settings, 1, []})
            ]),
            {http2, Socket, counters:new(1, []), Before};
        http3 ->
            {ok, Conn} = roadrunner_quic_test_h3:connect(
                {127, 0, 0, 1}, roadrunner_listener:quic_port(?MODULE)
            ),
            {http3, Conn, none, Before}
    end.

close({http2, Socket, _Ids, _Before}) -> gen_tcp:close(Socket);
close({http3, Conn, _Ids, _Before}) -> roadrunner_quic_test_h3:close(Conn).

ask(Fields, Ends, {http2, Socket, Ids, _Before} = Client) ->
    ok = counters:add(Ids, 1, 1),
    Id = 2 * counters:get(Ids, 1) - 1,
    {Block, _} = roadrunner_http2_hpack:encode(
        pseudo() ++ Fields, roadrunner_http2_hpack:new_encoder(0)
    ),
    Flags =
        case Ends of
            true -> 1;
            false -> 0
        end,
    ok = gen_tcp:send(Socket, blocks(Id, Flags, iolist_to_binary(Block))),
    {Client, Id};
ask(Fields, Ends, {http3, Conn, _Ids, _Before} = Client) ->
    {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, pseudo() ++ Fields, Ends),
    {Client, Id}.

%% HEADERS, and CONTINUATION for what is over a frame.
blocks(Id, Flags, Block) when byte_size(Block) =< 16384 ->
    frame({headers, Id, Flags bor 4, undefined, Block});
blocks(Id, Flags, <<First:16384/binary, Rest/binary>>) ->
    [frame({headers, Id, Flags, undefined, First}) | continuations(Id, Rest)].

continuations(Id, Block) when byte_size(Block) =< 16384 ->
    [frame({continuation, Id, 4, Block})];
continuations(Id, <<Next:16384/binary, Rest/binary>>) ->
    [frame({continuation, Id, 0, Next}) | continuations(Id, Rest)].

pseudo() ->
    [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", ~"/"}
    ].

answer({{http2, Socket, _Ids, _Before}, Id}) ->
    read(Socket, ~"", Id, undefined, ~"");
answer({{http3, Conn, _Ids, _Before}, Id}) ->
    {Status, _Headers, Body} = roadrunner_quic_test_h3:collect(Conn, Id),
    {Status, Body}.

read(Socket, Buffer, Id, Status, Body) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, {headers, Id, Flags, _, Block}, Rest} ->
            {ok, [{~":status", Is} | _], _} = roadrunner_http2_hpack:decode(
                iolist_to_binary(Block), roadrunner_http2_hpack:new_decoder(4096)
            ),
            ended(Flags, Socket, Rest, Id, binary_to_integer(Is), Body);
        {ok, {data, Id, Flags, Data, _}, Rest} ->
            ended(Flags, Socket, Rest, Id, Status, <<Body/binary, Data/binary>>);
        {ok, _Other, Rest} ->
            read(Socket, Rest, Id, Status, Body);
        {more, _} ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 5000),
            read(Socket, <<Buffer/binary, Bytes/binary>>, Id, Status, Body)
    end.

ended(Flags, _Socket, _Rest, _Id, Status, Body) when Flags band 1 =:= 1 -> {Status, Body};
ended(_Flags, Socket, Rest, Id, Status, Body) -> read(Socket, Rest, Id, Status, Body).

frame(Frame) -> iolist_to_binary(roadrunner_http2_frame:encode(Frame)).
