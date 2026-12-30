-module(roadrunner_stream_heap_floor_SUITE).
-moduledoc """
The heap floor of HTTP/2 stream workers (`handler_spawn.heap_floor`): a
worker that collected raises its connection's floor, up to the cap, and the
workers after it start at that size; every 16th stream starts at half the
floor and lowers it to that when it runs without collecting, and until one
found the floor to be enough the 8th after it looks closely. Over h2c, and
over HTTP/3 with the native test client (`roadrunner_quic_test_h3`), with
`roadrunner_heap_floor_handler`. A worker says what it needed as it ends, after
its response, so each case waits for a worker to end before the next
request.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([handle/1]).
-export([
    floor_rises_after_a_large_request/1,
    floor_rises_after_a_large_send_fun/1,
    floor_rises_after_short_lived_garbage/1,
    floor_rises_after_a_short_streamed_send_fun/1,
    floor_stops_at_the_cap/1,
    floor_off_under_a_max_heap_size/1,
    floor_off_follows_the_max_heap_size/1,
    spawn_follows_a_changed_default_max_heap_size/1,
    connection_survives_a_changed_default_max_heap_size/1,
    h3_connection_survives_a_changed_default_max_heap_size/1,
    floor_that_is_off_stays_off/1,
    spawn_opts_put_the_floor_in_place_of_the_listener_min_heap_size/1,
    worker_at_the_cap_drops_its_min_heap_size/1,
    long_streams_leave_the_floor/1,
    long_send_streams_leave_the_floor/1,
    relearning_holds_a_large_request_to_the_cap/1,
    floor_off/1,
    floor_starts_at_the_spawn_min_heap_size/1,
    floor_off_when_the_cap_is_under_the_spawn_min_heap_size/1,
    floor_relearns_every_16_streams/1,
    floor_rises_until_no_worker_collects/1,
    floor_holds_requests_of_every_size/1,
    floor_rises_over_minor_collections/1,
    floor_rises_before_a_long_stream/1,
    relearning_stream_lowers_the_floor_at_its_end/1,
    floor_rises_for_event_handlers/1,
    smaller_need_leaves_a_higher_floor/1,
    checking_worker_leaves_a_higher_floor/1,
    checking_worker_settles_no_higher_floor/1,
    streams_that_look_closely/1,
    few_look_closely_once_the_floor_is_enough/1,
    h3_floor_rises_after_a_large_request/1,
    h3_floor_relearns_every_16_streams/1
]).

-define(H, roadrunner_heap_floor_handler).
%% The client of `floor_holds_requests_of_every_size/1`, by name for its handler.
-define(CLIENT, roadrunner_stream_heap_floor_client).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        floor_rises_after_a_large_request,
        floor_rises_after_a_large_send_fun,
        floor_rises_after_short_lived_garbage,
        floor_rises_after_a_short_streamed_send_fun,
        floor_stops_at_the_cap,
        floor_off_under_a_max_heap_size,
        floor_off_follows_the_max_heap_size,
        spawn_follows_a_changed_default_max_heap_size,
        connection_survives_a_changed_default_max_heap_size,
        h3_connection_survives_a_changed_default_max_heap_size,
        floor_that_is_off_stays_off,
        spawn_opts_put_the_floor_in_place_of_the_listener_min_heap_size,
        worker_at_the_cap_drops_its_min_heap_size,
        long_streams_leave_the_floor,
        long_send_streams_leave_the_floor,
        relearning_holds_a_large_request_to_the_cap,
        floor_off,
        floor_starts_at_the_spawn_min_heap_size,
        floor_off_when_the_cap_is_under_the_spawn_min_heap_size,
        floor_relearns_every_16_streams,
        floor_rises_until_no_worker_collects,
        floor_holds_requests_of_every_size,
        floor_rises_over_minor_collections,
        floor_rises_before_a_long_stream,
        relearning_stream_lowers_the_floor_at_its_end,
        floor_rises_for_event_handlers,
        smaller_need_leaves_a_higher_floor,
        checking_worker_leaves_a_higher_floor,
        checking_worker_settles_no_higher_floor,
        streams_that_look_closely,
        few_look_closely_once_the_floor_is_enough,
        h3_floor_rises_after_a_large_request,
        h3_floor_relearns_every_16_streams
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(maps:merge(listener_opts(Case), protocol_opts(Case)), #{
            port => 0,
            routes => [
                {~"/alloc", ?H, {alloc, self()}},
                {~"/send_alloc", ?H, {send_alloc, self()}},
                {~"/gated", ?H, {gated, self()}},
                {~"/gated_alloc", ?H, {gated_alloc, self()}},
                {~"/garbage", ?H, {garbage, self()}},
                {~"/work/:keep/:garbage", ?H, {work, self()}},
                {~"/tuple_work/:keep/:garbage", ?H, {tuple_work, self()}},
                {~"/work_stream/:keep/:garbage", ?H, {work_stream, self()}},
                {~"/work_send_stream/:keep/:garbage", ?H, {work_send_stream, self()}},
                {~"/gated_stream", ?H, {gated_stream, self()}},
                {~"/event_work/:keep/:garbage", ?H, {ok, self()}},
                {~"/send/event_work/:keep/:garbage", ?H, {send_ok, self()}},
                {~"/heap", ?H, {heap, self()}},
                {~"/min_heap", ?H, {min_heap, self()}},
                {~"/stream_garbage", ?H, {stream_garbage, self()}},
                {~"/send_stream_garbage", ?H, {send_stream_garbage, self()}},
                {~"/send_stream_alloc", ?H, {send_stream_alloc, self()}}
            ]
        })
    ),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

protocol_opts(Case) when
    Case =:= h3_floor_rises_after_a_large_request;
    Case =:= h3_floor_relearns_every_16_streams;
    Case =:= h3_connection_survives_a_changed_default_max_heap_size
->
    {ok, _} = application:ensure_all_started(ssl),
    #{protocols => [http3], tls => roadrunner_test_certs:server_opts()};
protocol_opts(_Case) ->
    #{protocols => [http2]}.

listener_opts(floor_stops_at_the_cap) ->
    #{handler_spawn => #{heap_floor => #{max => 1000}}};
listener_opts(floor_off_under_a_max_heap_size) ->
    %% `kill => false`: the 40,000-word request outgrows the limit.
    #{
        handler_spawn => #{
            opts => [
                {fullsweep_after, 0},
                {max_heap_size, #{size => 20000, kill => false, error_logger => false}}
            ]
        }
    };
listener_opts(relearning_holds_a_large_request_to_the_cap) ->
    #{
        handler_spawn => #{heap_floor => #{max => 1000}},
        max_header_count => 1000,
        max_header_list_size => 1000000
    };
listener_opts(floor_off) ->
    #{handler_spawn => #{heap_floor => false}};
listener_opts(floor_rises_over_minor_collections) ->
    #{handler_spawn => #{opts => [{fullsweep_after, 65535}]}};
listener_opts(checking_worker_leaves_a_higher_floor) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}]}};
listener_opts(checking_worker_settles_no_higher_floor) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}]}};
listener_opts(floor_starts_at_the_spawn_min_heap_size) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}]}};
listener_opts(floor_off_when_the_cap_is_under_the_spawn_min_heap_size) ->
    #{handler_spawn => #{opts => [{min_heap_size, 2000}], heap_floor => #{max => 1000}}};
listener_opts(_Case) ->
    #{}.

%% =============================================================================
%% Cases
%% =============================================================================

floor_rises_after_a_large_request(Config) ->
    C = open(Config),
    {Base, C1} = report(C, 1),
    ?assertEqual(base(), Base),
    C2 = alloc(C1, 3),
    {Floor, _} = report(C2, 5),
    ?assert(Floor > base()),
    ?assert(Floor =< 46422).

%% A `{send, ...}` fun does the request's work after the handler returns:
%% the worker raises the floor once the fun has answered.
floor_rises_after_a_large_send_fun(Config) ->
    C = open(Config),
    {_, C1} = response(send_get(C, 3, ~"/send_alloc"), 3),
    ok = await_worker(),
    {Floor, _} = report(C1, 5),
    ?assert(Floor > base()),
    ?assert(Floor =< 46422).

%% A request that keeps little live ends with a small heap however often it
%% collected; that it collected is what raises the floor. Stream 1 relearns,
%% so it reads that from `garbage_collection_info`'s `recent_size` rather
%% than its heap's size.
floor_rises_after_short_lived_garbage(Config) ->
    C = open(Config),
    {_, C1} = response(send_get(C, 1, ~"/garbage"), 1),
    ok = await_worker(),
    {Floor, _} = report(C1, 3),
    ?assert(Floor > base()).

%% A `{send, ...}` fun whose streamed body took little work, as a gRPC
%% unary call's does, teaches the floor what it did after the body started.
floor_rises_after_a_short_streamed_send_fun(Config) ->
    C = open(Config),
    {_, C1} = response(send_get(C, 3, ~"/send_stream_alloc"), 3),
    ok = await_worker(),
    {Floor, _} = report(C1, 5),
    ?assert(Floor > rounded(5000)).

%% A worker started at the cap answers without reading its heap; the next
%% one starts at the cap too.
floor_stops_at_the_cap(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    C2 = alloc(C1, 3),
    {Floor, _} = report(C2, 5),
    ?assertEqual(rounded(1000), Floor).

%% With a `max_heap_size` the floor is off: after a large request the
%% next worker still starts at the base.
floor_off_under_a_max_heap_size(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    {Heap, C2} = report(C1, 3),
    ?assertEqual(base(), Heap),
    {Next, _} = report(C2, 5),
    ?assertEqual(base(), Next).

%% The listener's `max_heap_size`, in either form, or the emulator's
%% default turns the floor off; a size of 0 is no limit.
floor_off_follows_the_max_heap_size(_Config) ->
    Floor = fun(SpawnOpts) ->
        roadrunner_stream_worker:conn_heap_floor(
            roadrunner_test_proto_opts:new(#{
                heap_floor => 46422, handler_spawn_opts => SpawnOpts
            })
        )
    end,
    ?assertEqual(undefined, Floor([{max_heap_size, 20000}])),
    ?assertEqual(undefined, Floor([{max_heap_size, #{size => 20000}}])),
    ?assertMatch({_, _, 46422, _}, Floor([{max_heap_size, #{size => 0}}])),
    %% The spawn applies the last of repeated options, and so does the check.
    ?assertEqual(undefined, Floor([{max_heap_size, 0}, {max_heap_size, 50000}])),
    ?assertMatch({_, _, 46422, _}, Floor([{max_heap_size, 50000}, {max_heap_size, 0}])),
    ?assertMatch({_, _, 46422, _}, Floor([])),
    Default = erlang:system_flag(max_heap_size, 30000),
    try
        ?assertEqual(undefined, Floor([])),
        ?assertMatch({_, _, 46422, _}, Floor([{max_heap_size, 0}]))
    after
        erlang:system_flag(max_heap_size, Default)
    end.

%% The emulator's default `max_heap_size` can be set while a connection lives.
%% The next worker that looks closely gets no floor then, and nor does any
%% after it, whatever those say that began before. Where the listener's options
%% decide it stays as it was.
spawn_follows_a_changed_default_max_heap_size(_Config) ->
    [
        begin
            Cell = atomics:new(1, [{signed, true}]),
            ConnFloor = {Cell, base(), 46422, Decides},
            Floors = fun() ->
                lists:usort([
                    roadrunner_stream_worker:heap_floor(ConnFloor, StreamId, h2)
                 || StreamId <- lists:seq(65, 127, 2)
                ])
            end,
            ok = atomics:put(Cell, 1, -400),
            ?assertEqual([{400, base(), exact}, {400, base(), size}], Floors()),
            with_default_max_heap_size(fun() ->
                Expected =
                    case Decides of
                        default_max_heap_size -> [undefined];
                        own_max_heap_size -> [{400, base(), exact}, {400, base(), size}]
                    end,
                ?assertEqual(Expected, Floors()),
                ok = roadrunner_stream_worker:learn(ConnFloor, 200, 100),
                ok = roadrunner_stream_worker:learn(ConnFloor, 400, exact),
                ?assertEqual(Expected, Floors())
            end)
        end
     || Decides <- [default_max_heap_size, own_max_heap_size]
    ].

%% The emulator starts no process with a `min_heap_size` over that. All requests
%% are answered all the same, and in the end none starts at the floor.
connection_survives_a_changed_default_max_heap_size(Config) ->
    C = alloc(open(Config), 1),
    {46422, C1} = report(C, 3),
    with_default_max_heap_size(fun() ->
        {Heaps, _} = lists:mapfoldl(
            fun(Id, Acc) -> report(Acc, Id) end, C1, lists:seq(5, 131, 2)
        ),
        ?assert(without_a_floor(Heaps))
    end).

h3_connection_survives_a_changed_default_max_heap_size(Config) ->
    Conn = h3_connect(Config),
    ok = h3_alloc(Conn),
    46422 = h3_report(Conn),
    with_default_max_heap_size(fun() ->
        Heaps = [h3_report(Conn) || _ <- lists:seq(1, 64)],
        ?assert(without_a_floor(Heaps))
    end),
    ok = roadrunner_quic_test_h3:close(Conn).

%% Nor when a stream that relearned from before ends later. Stream 33 does, and
%% stream 65 is the next one to.
floor_that_is_off_stays_off(Config) ->
    C = send_get(alloc(open(Config), 1), 33, ~"/gated"),
    Relearning = gated(),
    Report = fun(Id, Acc) -> report(Acc, Id) end,
    with_default_max_heap_size(fun() ->
        {_, C1} = lists:mapfoldl(Report, C, lists:seq(35, 65, 2)),
        Relearning ! go,
        {_, C2} = response(C1, 33),
        ok = await_down(Relearning),
        {Heaps, _} = lists:mapfoldl(Report, C2, lists:seq(67, 97, 2)),
        ?assert(without_a_floor(Heaps))
    end).

%% A handler reads the size of its heap some time after its worker started. At the base that
%% may have collected by then and grown by a step or two. The floor was 46422, and half of
%% that is the least that a stream relearns from.
without_a_floor(Heaps) ->
    lists:max(Heaps) < 46422 div 4.

%% Nobody is killed for it.
with_default_max_heap_size(Fun) ->
    Before = erlang:system_flag(max_heap_size, #{
        size => 30000, kill => false, error_logger => false
    }),
    try
        Fun()
    after
        erlang:system_flag(max_heap_size, Before)
    end.

%% The floor takes the place of the listener's own `min_heap_size`, and a
%% listener `max_heap_size` of 0 (no limit) keeps the floor whatever the
%% emulator's default.
spawn_opts_put_the_floor_in_place_of_the_listener_min_heap_size(_Config) ->
    Listener = [{min_heap_size, 1000}, {fullsweep_after, 0}, {max_heap_size, 0}],
    ProtoOpts = proto_opts(Listener),
    ?assertEqual(
        {own_max_heap_size, [{fullsweep_after, 0}, {max_heap_size, 0}]},
        roadrunner_test_proto_opts:get(floor_spawn_opts, ProtoOpts)
    ),
    Default = erlang:system_flag(max_heap_size, 30000),
    try
        [
            ?assertEqual(
                [monitor, {min_heap_size, 40000}, {fullsweep_after, 0}, {max_heap_size, 0}],
                roadrunner_stream_worker:spawn_opts(ProtoOpts, Floor)
            )
         || Floor <- [{40000, base(), Look} || Look <- [exact, relearn, size, enough]]
        ]
    after
        erlang:system_flag(max_heap_size, Default)
    end,
    %% At the base, or with no floor, the listener's options go as they are.
    [
        ?assertEqual([monitor | Listener], roadrunner_stream_worker:spawn_opts(ProtoOpts, Floor))
     || Floor <- [exact, size, undefined]
    ].

%% Connection options with `SpawnOpts` as the listener's `handler_spawn`
%% options, made ready for a floor as the listener does.
proto_opts(SpawnOpts) ->
    roadrunner_test_proto_opts:new(#{
        handler_spawn_opts => SpawnOpts,
        floor_spawn_opts => roadrunner_stream_worker:floor_spawn_opts(SpawnOpts)
    }).

%% A worker started at the cap lowers its `min_heap_size` to the base, so
%% one that lives on does not hold the cap's heap after it collects.
worker_at_the_cap_drops_its_min_heap_size(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    {Floor, C2} = report(C1, 3),
    ?assertEqual(46422, Floor),
    {MinHeap, _} = min_heap(C2, 5),
    ?assertEqual(base(), MinHeap).

%% A streamed body collects however large the floor: only what the handler
%% did before it started teaches the floor, so 17 streams that each make
%% about 160,000 words of garbage leave it at most a step or two over the
%% base (a worker can still collect at the base before its body starts).
long_streams_leave_the_floor(Config) ->
    long_streams(Config, ~"/stream_garbage").

%% The same for a `{send, ...}` fun that streams its body.
long_send_streams_leave_the_floor(Config) ->
    long_streams(Config, ~"/send_stream_garbage").

long_streams(Config, Path) ->
    C = open(Config),
    C1 = lists:foldl(
        fun(Id, Acc) ->
            {_, Acc1} = response(send_get(Acc, Id, Path), Id),
            ok = await_worker(),
            Acc1
        end,
        C,
        lists:seq(1, 33, 2)
    ),
    {Floor, _} = report(C1, 35),
    ?assert(Floor =< 610).

%% Stream 33 relearns, at half of the cap. Spawned with a request of 180
%% headers, its worker starts above the cap; running without collecting, it
%% leaves the floor at the cap, not at that size.
relearning_holds_a_large_request_to_the_cap(Config) ->
    C0 = alloc(alloc(open(Config), 1), 3),
    {_, C} = lists:mapfoldl(fun(Id, Acc) -> report(Acc, Id) end, C0, lists:seq(5, 31, 2)),
    Extra = [
        {<<"x-header-", (integer_to_binary(N))/binary>>, binary:copy(~"v", 40)}
     || N <- lists:seq(1, 180)
    ],
    {Body, C1} = response(send_get(C, 33, ~"/heap", Extra), 33),
    ok = await_worker(),
    ?assert(binary_to_integer(Body) > rounded(1000)),
    {Floor, _} = report(C1, 35),
    ?assertEqual(rounded(1000), Floor).

floor_off(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    {_, C2} = response(send_get(C1, 3, ~"/send_stream_alloc"), 3),
    ok = await_worker(),
    {Floor, _} = report(C2, 5),
    ?assertEqual(base(), Floor).

floor_starts_at_the_spawn_min_heap_size(Config) ->
    C = open(Config),
    {Base, C1} = report(C, 1),
    ?assertEqual(rounded(2000), Base),
    C2 = alloc(C1, 3),
    {Floor, _} = report(C2, 5),
    ?assert(Floor > rounded(2000)).

floor_off_when_the_cap_is_under_the_spawn_min_heap_size(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    {Floor, _} = report(C1, 3),
    ?assertEqual(rounded(2000), Floor).

%% Stream 33 is the 17th: it starts at half the floor and, running without
%% collecting, lowers the floor to that.
floor_relearns_every_16_streams(Config) ->
    C = open(Config),
    C1 = alloc(C, 1),
    {Floors, C2} = lists:mapfoldl(fun(Id, Acc) -> report(Acc, Id) end, C1, lists:seq(3, 31, 2)),
    ?assertEqual([46422], lists:usort(Floors)),
    {Relearned, C3} = report(C2, 33),
    ?assertEqual(rounded(46422 div 2), Relearned),
    {Next, _} = report(C3, 35),
    ?assertEqual(Relearned, Next).

%% Whatever its requests need, up to the cap, a connection comes to start its
%% workers at a size that holds it, and they run without collecting. After a
%% collection the heap can have the size it started at, and whether it does
%% is a matter of a few words, so the requests here are of many sizes.
floor_rises_until_no_worker_collects(Config) ->
    ?assertEqual([], still_collecting(Config, "/work/", fun binary_to_integer/1)).

%% A worker has its request in its heap as it starts. Where that just fits into the
%% smallest one it collects before its handler runs. Those that look closely have to
%% start with as large a heap as the others, or they miss that and find the smallest
%% one enough. So the requests here go up word by word, by eight bytes of a field,
%% until they do not fit into it any more. Their handler does next to nothing: one that
%% does more has each worker collect at the end as well, and nobody misses that.
floor_holds_requests_of_every_size(_Config) ->
    true = register(?CLIENT, self()),
    {ok, _} = roadrunner_listener:start_link(every_size, #{
        port => 0, routes => ?MODULE, protocols => [http2]
    }),
    Config = [{port, roadrunner_listener:port(every_size)}],
    try
        ?assertEqual([], [Words || Words <- lists:seq(0, 160), collects_with(Words, Config)])
    after
        ok = roadrunner_listener:stop(every_size),
        true = unregister(?CLIENT)
    end.

handle(Req) ->
    ?CLIENT ! {conn, self()},
    {{200, [], ~"ok"}, Req}.

%% Whether the workers of streams 99 to 127 still collect, of which none relearns.
collects_with(Words, Config) ->
    Fields = [
        {<<"x-", (integer_to_binary(N))/binary>>, binary:copy(~"v", 8 * min(8, Words - N))}
     || N <- lists:seq(0, Words - 1, 8)
    ],
    Ask = fun(Id, C) ->
        {_, C1} = response(send_get(C, Id, ~"/", Fields), Id),
        ok = await_worker(),
        C1
    end,
    C = lists:foldl(Ask, open(Config), lists:seq(1, 97, 2)),
    _ = erlang:trace(new_processes, true, [garbage_collection]),
    #{sock := Sock} = lists:foldl(Ask, C, lists:seq(99, 127, 2)),
    _ = erlang:trace(new_processes, false, [garbage_collection]),
    ok = gen_tcp:close(Sock),
    collections() > 0.

collections() ->
    receive
        {trace, _, Start, _} when Start =:= gc_minor_start; Start =:= gc_major_start ->
            1 + collections();
        {trace, _, _End, _} ->
            collections()
    after 0 -> 0
    end.

%% Where collections are minor ones, the last of them can have moved all that
%% was live to the old heap.
floor_rises_over_minor_collections(Config) ->
    ?assertEqual([], still_collecting(Config, "/work/", fun binary_to_integer/1)),
    ?assertEqual([], still_collecting(Config, "/tuple_work/", fun binary_to_integer/1)).

%% What a handler, or a `{send, ...}` fun, does before it streams a long body:
%% only that teaches the floor, as the body starts.
floor_rises_before_a_long_stream(Config) ->
    ?assertEqual([], still_collecting(Config, "/work_stream/", fun binary_to_integer/1)),
    ?assertEqual([], still_collecting(Config, "/work_send_stream/", fun binary_to_integer/1)).

%% Stream 33 relearns at half the floor. It has not collected as its body
%% starts, but still can, so a stream that starts meanwhile gets the floor as
%% it was. Its body was short and it did not collect, so its end lowers it.
relearning_stream_lowers_the_floor_at_its_end(Config) ->
    C1 = alloc(open(Config), 1),
    {_, C2} = lists:mapfoldl(fun(Id, Acc) -> report(Acc, Id) end, C1, lists:seq(3, 31, 2)),
    C3 = send_get(C2, 33, ~"/gated_stream"),
    Gated =
        receive
            {gated, Pid} -> Pid
        after 5000 -> ct:fail(not_gated)
        end,
    {Meanwhile, C4} = report(C3, 35),
    ?assertEqual(46422, Meanwhile),
    Gated ! go,
    {_, C5} = response(C4, 33),
    ok = await_down(Gated),
    {After, _} = report(C5, 37),
    ?assertEqual(rounded(46422 div 2), After).

%% An event handler runs in the worker, so what it does as the request ends is
%% part of what the floor has to hold, for a returned response and one that a
%% fun gives.
floor_rises_for_event_handlers(Config) ->
    true = register(?H, self()),
    ok = roadrunner_event:put_handler(?H),
    Kept = fun(~"ok") ->
        receive
            {kept, Words} -> Words
        after 5000 -> ct:fail(no_event)
        end
    end,
    try
        ?assertEqual([], still_collecting(Config, "/event_work/", Kept)),
        ?assertEqual([], still_collecting(Config, "/send/event_work/", Kept))
    after
        ok = roadrunner_event:put_handler(roadrunner_event_noop),
        true = unregister(?H)
    end.

%% The requests to `Path` whose workers still collect once their connection
%% served 113 of them, as words kept live and words of garbage. `Kept` says
%% from a response what that worker's collections kept. Of the 15 streams
%% looked at, none relearns.
still_collecting(Config, Path, Kept) ->
    [
        {Keep, Garbage}
     || Keep <- [100, 400, 1000, 1200, 2500, 6000, 12000],
        Garbage <- [200, 1000, 4000, 20000],
        lists:any(
            fun(Words) -> Words > 0 end,
            lists:nthtail(113, all_kept(Config, Path, Keep, Garbage, Kept))
        )
    ].

all_kept(Config, Path, Keep, Garbage, Kept) ->
    Target = iolist_to_binary(io_lib:format("~s~b/~b", [Path, Keep, Garbage])),
    {Words, #{sock := Sock}} = lists:mapfoldl(
        fun(Id, C) ->
            {Body, C1} = response(send_get(C, Id, Target), Id),
            ok = await_worker(),
            {Kept(Body), C1}
        end,
        open(Config),
        lists:seq(1, 255, 2)
    ),
    ok = gen_tcp:close(Sock),
    Words.

%% A worker that started before a larger one raised the floor, and needed
%% less than that, leaves the higher floor in place.
smaller_need_leaves_a_higher_floor(Config) ->
    leaves_a_higher_floor(Config, ~"/gated_alloc").

%% So does one that did not collect at all: stream 1 starts at the floor
%% itself, so that only says that this floor is enough, not that a higher one
%% is too much.
checking_worker_leaves_a_higher_floor(Config) ->
    leaves_a_higher_floor(Config, ~"/gated").

leaves_a_higher_floor(Config, Path) ->
    C = open(Config),
    C1 = send_get(C, 1, Path),
    Gated = gated(),
    C2 = alloc(C1, 3),
    {Floor, C3} = report(C2, 5),
    Gated ! go,
    {_, C4} = response(C3, 1),
    ok = await_down(Gated),
    {After, _} = report(C4, 7),
    ?assertEqual(Floor, After).

%% Nor does it settle that floor: the next eighth stream looks closely again.
checking_worker_settles_no_higher_floor(Config) ->
    C = send_get(open(Config), 1, ~"/gated"),
    Checking = gated(),
    {Floor, C2} = raised(C, [
        {3, ~"/work/6000/20000"}, {7, ~"/work/5000/10000"}, {11, ~"/work/9000/40000"}
    ]),
    ?assert(Floor < 46422),
    Checking ! go,
    {_, C3} = response(C2, 1),
    ok = await_down(Checking),
    ?assertEqual(1, close_looks(fun() -> report(C3, 17) end)).

%% The floor once one of these requests has raised it. None of their workers looks closely,
%% and whether such a one ends with another heap than it had is a matter of a few words.
raised(C, [{Id, Path} | Requests]) ->
    Base = rounded(2000),
    {_, C1} = response(send_get(C, Id, Path), Id),
    ok = await_worker(),
    case report(C1, Id + 2) of
        {Base, C2} -> raised(C2, Requests);
        Raised -> Raised
    end.

%% One in eight, counted from the connection's first, until one of them found
%% the floor to be enough. Then one in 16 while it is above the base, and one in
%% 32 at the base. One in 16 starts at half the floor to relearn it, unless that is
%% less than the base. At the cap nothing is left to tell, but one in 32 looks all the
%% same, as the emulator's default `max_heap_size` may have changed.
streams_that_look_closely(_Config) ->
    Cell = atomics:new(1, [{signed, true}]),
    Closely = fun(Held, Protocol, Nth) ->
        ok = atomics:put(Cell, 1, Held),
        [
            case
                roadrunner_stream_worker:heap_floor(
                    {Cell, 400, 5000, default_max_heap_size}, Nth(N), Protocol
                )
            of
                {Start, 400, How} when How =:= exact; How =:= relearn -> {N, Start, How};
                {Start, 400, How} -> {Start, How};
                exact -> {N, 400, exact};
                How -> How
            end
         || N <- lists:seq(32, 63)
        ]
    end,
    [
        begin
            Looks = fun(Held) -> [L || {_, _, _} = L <- Closely(Held, Protocol, Nth)] end,
            Others = fun(Held) ->
                lists:usort([
                    O
                 || O <- Closely(Held, Protocol, Nth), not is_tuple(O) orelse tuple_size(O) =:= 2
                ])
            end,
            Relearn = fun(Floor) -> [{N, Floor div 2, relearn} || N <- [32, 48]] end,
            Exact = fun(Floor, Ns) -> [{N, Floor, exact} || N <- Ns] end,
            ?assertEqual(lists:sort(Relearn(1000) ++ Exact(1000, [40, 56])), Looks(1000)),
            ?assertEqual(Relearn(1000), Looks(-1000)),
            ?assertEqual(Exact(799, [32, 40, 48, 56]), Looks(799)),
            ?assertEqual(Exact(799, [32, 48]), Looks(-799)),
            ?assertEqual(Exact(400, [32, 40, 48, 56]), Looks(400)),
            ?assertEqual(Exact(400, [32]), Looks(-400)),
            ?assertEqual(Relearn(5000), Looks(5000)),
            ?assertEqual(
                [[{1000, size}], [{1000, size}], [size], [size], [{5000, enough}]],
                [Others(Held) || Held <- [1000, -1000, 400, -400, 5000]]
            ),
            ok = atomics:put(Cell, 1, 5000),
            ?assertEqual(
                [{5000, 3000, exact}, {5000, 3000, enough}],
                [
                    roadrunner_stream_worker:heap_floor(
                        {Cell, 3000, 5000, default_max_heap_size}, Nth(N), Protocol
                    )
                 || N <- [32, 48]
                ]
            )
        end
     || {Protocol, Nth} <- [{h2, fun(N) -> 2 * N + 1 end}, {h3, fun(N) -> 4 * N end}]
    ].

%% One worker in eight looks closely until the floor has proven to be enough, and
%% then one in 16 at most. So of 256 workers that all need the same it's 16, and
%% some more before the floor holds that. It would be 32 if none ever were enough.
few_look_closely_once_the_floor_is_enough(Config) ->
    Requests = fun() ->
        lists:mapfoldl(fun(Id, C) -> report(C, Id) end, open(Config), lists:seq(1, 511, 2))
    end,
    ?assert(close_looks(Requests) =< 24).

%% How many workers look closely meanwhile.
close_looks(Requests) ->
    1 = erlang:trace_pattern(
        {erlang, process_info, 2}, [{['_', garbage_collection_info], [], []}], [global]
    ),
    _ = erlang:trace(new_processes, true, [call]),
    try
        _ = Requests(),
        looks()
    after
        _ = erlang:trace(new_processes, false, [call]),
        _ = erlang:trace_pattern({erlang, process_info, 2}, false, [global])
    end.

looks() ->
    receive
        {trace, _, call, {erlang, process_info, [_, garbage_collection_info]}} -> 1 + looks()
    after 0 -> 0
    end.

%% HTTP/3 request streams count up by 4 (0, 4, 8, ...); the first one
%% relearns, from half the base floor: the base.
h3_floor_rises_after_a_large_request(Config) ->
    Conn = h3_connect(Config),
    ?assertEqual(base(), h3_report(Conn)),
    ok = h3_alloc(Conn),
    Floor = h3_report(Conn),
    ?assert(Floor > base()),
    ?assert(Floor =< 46422),
    ok = roadrunner_quic_test_h3:close(Conn).

%% Stream 64 is the 17th: it starts at half the floor.
h3_floor_relearns_every_16_streams(Config) ->
    Conn = h3_connect(Config),
    ok = h3_alloc(Conn),
    Floors = [h3_report(Conn) || _ <- lists:seq(2, 16)],
    ?assertEqual([46422], lists:usort(Floors)),
    ?assertEqual(rounded(46422 div 2), h3_report(Conn)),
    ok = roadrunner_quic_test_h3:close(Conn).

%% =============================================================================
%% Helpers
%% =============================================================================

base() ->
    element(2, erlang:system_info(min_heap_size)).

%% `Words` as the emulator stores a `min_heap_size`: rounded up to a step of
%% its heap-size ladder.
rounded(Words) ->
    Self = self(),
    _ = spawn_opt(
        fun() -> Self ! {rounded, process_info(self(), min_heap_size)} end,
        [{min_heap_size, Words}]
    ),
    receive
        {rounded, {min_heap_size, Rounded}} -> Rounded
    after 5000 -> ct:fail(no_probe)
    end.

open(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", roadrunner_http2_frame:encode({settings, 0, []})
    ]),
    #{
        sock => Sock,
        buf => <<>>,
        enc => roadrunner_http2_hpack:new_encoder(4096),
        dec => roadrunner_http2_hpack:new_decoder(4096)
    }.

alloc(C, StreamId) ->
    {_, C1} = response(send_get(C, StreamId, ~"/alloc"), StreamId),
    ok = await_worker(),
    C1.

%% The heap the stream's worker started at.
report(C, StreamId) ->
    {Body, C1} = response(send_get(C, StreamId, ~"/heap"), StreamId),
    ok = await_worker(),
    {binary_to_integer(Body), C1}.

%% The `min_heap_size` the stream's worker runs with.
min_heap(C, StreamId) ->
    {Body, C1} = response(send_get(C, StreamId, ~"/min_heap"), StreamId),
    ok = await_worker(),
    {binary_to_integer(Body), C1}.

%% The worker that waits to be told `go`.
gated() ->
    receive
        {gated, Pid} -> Pid
    after 5000 -> ct:fail(not_gated)
    end.

%% Waits for the worker that just answered to end, having set the floor.
await_worker() ->
    receive
        {conn, Worker} -> await_down(Worker)
    after 5000 -> ct:fail(no_worker)
    end.

await_down(Worker) ->
    MRef = monitor(process, Worker),
    receive
        {'DOWN', MRef, process, Worker, _} -> ok
    after 5000 -> ct:fail(worker_alive)
    end.

send_get(C, StreamId, Path) ->
    send_get(C, StreamId, Path, []).

send_get(#{sock := Sock, enc := Enc} = C, StreamId, Path, Extra) ->
    Fields = [
        {~":method", ~"GET"},
        {~":scheme", ~"http"},
        {~":authority", ~"x"},
        {~":path", Path}
        | Extra
    ],
    {Block, Enc1} = roadrunner_http2_hpack:encode(Fields, Enc),
    %% END_HEADERS | END_STREAM
    ok = gen_tcp:send(
        Sock, roadrunner_http2_frame:encode({headers, StreamId, 16#05, undefined, Block})
    ),
    C#{enc := Enc1}.

%% Stream `StreamId`'s body, read until it ends.
response(C, StreamId) ->
    response(C, StreamId, <<>>).

response(C, StreamId, Body) ->
    case next_frame(C) of
        {{headers, StreamId, Flags, _Headers}, C1} when Flags band 16#01 =:= 0 ->
            response(C1, StreamId, Body);
        {{headers, StreamId, _Flags, _Headers}, C1} ->
            {Body, C1};
        {{data, StreamId, Flags, Data, _}, C1} ->
            case Flags band 16#01 of
                0 -> response(C1, StreamId, <<Body/binary, Data/binary>>);
                _ -> {<<Body/binary, Data/binary>>, C1}
            end;
        {_Other, C1} ->
            response(C1, StreamId, Body)
    end.

next_frame(#{sock := Sock, buf := Buf, dec := Dec} = C) ->
    case roadrunner_http2_frame:parse(Buf, 16384) of
        {ok, {headers, StreamId, Flags, _Priority, Block}, Rest} ->
            {ok, Headers, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
            {{headers, StreamId, Flags, Headers}, C#{buf := Rest, dec := Dec1}};
        {ok, Frame, Rest} ->
            {Frame, C#{buf := Rest}};
        _More ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            next_frame(C#{buf := <<Buf/binary, Data/binary>>})
    end.

h3_connect(Config) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, ?config(port, Config)),
    Conn.

h3_alloc(Conn) ->
    {200, _Headers, _Body} = roadrunner_quic_test_h3:get(Conn, ~"/alloc"),
    await_worker().

%% The heap the stream's worker started at.
h3_report(Conn) ->
    {200, _Headers, Body} = roadrunner_quic_test_h3:get(Conn, ~"/heap"),
    ok = await_worker(),
    binary_to_integer(Body).
