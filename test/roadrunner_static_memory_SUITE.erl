-module(roadrunner_static_memory_SUITE).
-moduledoc """
Small files `roadrunner_static` holds in memory (`cache_ttl_ms`,
`cache_max_bytes`, `cache_max_file_size`): the answers are those from the
disk, a changed file is seen, the limits hold with many requests at once, and
a file many clients ask for is read once.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("kernel/include/file.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    answers_are_those_from_the_disk/1,
    a_changed_file_is_seen_when_its_time_is_over/1,
    a_file_changed_since_its_lookup_is_not_held/1,
    a_file_gone_since_its_lookup_is_not_held/1,
    a_file_that_just_changed_is_not_held/1,
    only_whole_files_that_are_asked_for_are_read/1,
    the_limits_hold/1,
    the_limit_holds_with_many_requests_at_once/1,
    a_file_is_read_once_for_many_requests/1,
    an_expired_file_is_looked_up_once_for_many_requests/1,
    a_request_uses_the_lookup_it_waited_for/1,
    a_reader_that_dies_passes_its_turn_on/1,
    a_claim_from_before_a_restart_does_no_harm/1,
    the_total_can_be_asked_for_while_all_is_dropped/1,
    expired_files_give_their_memory_back/1,
    bytes_of_an_older_lookup_are_not_held/1,
    other_spellings_of_a_path_hold_nothing_more/1,
    files_behind_symlinks_are_not_held/1,
    a_held_file_is_not_compressed_again/1,
    a_send_fun_sends_a_held_file/1
]).
-export([handle/1]).

-define(CACHE, roadrunner_static_cache).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        answers_are_those_from_the_disk,
        a_changed_file_is_seen_when_its_time_is_over,
        a_file_changed_since_its_lookup_is_not_held,
        a_file_gone_since_its_lookup_is_not_held,
        a_file_that_just_changed_is_not_held,
        only_whole_files_that_are_asked_for_are_read,
        the_limits_hold,
        the_limit_holds_with_many_requests_at_once,
        a_file_is_read_once_for_many_requests,
        an_expired_file_is_looked_up_once_for_many_requests,
        a_request_uses_the_lookup_it_waited_for,
        a_reader_that_dies_passes_its_turn_on,
        a_claim_from_before_a_restart_does_no_harm,
        the_total_can_be_asked_for_while_all_is_dropped,
        expired_files_give_their_memory_back,
        bytes_of_an_older_lookup_are_not_held,
        other_spellings_of_a_path_hold_nothing_more,
        files_behind_symlinks_are_not_held,
        a_held_file_is_not_compressed_again,
        a_send_fun_sends_a_held_file
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    ok = roadrunner_static:cache_clear(),
    Dir = filename:join(?config(priv_dir, Config), Case),
    ok = filelib:ensure_path(Dir),
    [{dir, list_to_binary(Dir)} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_static:cache_clear(),
    case whereis(?MODULE) of
        undefined -> ok;
        _Pid -> ok = roadrunner_listener:stop(?MODULE)
    end.

%% =============================================================================
%% Cases
%% =============================================================================

%% Every kind of request, over every protocol: the same status, headers and
%% body from the disk, from the request that reads the file into memory, and
%% from memory.
answers_are_those_from_the_disk(Config) ->
    Dir = ?config(dir, Config),
    Files = [
        {~"small.txt", 10},
        {~"middle.css", 20_000},
        {~"most.js", 65_536},
        {~"over.js", 65_537},
        {~"none.txt", 0}
    ],
    [write(Dir, Name, bytes(Size)) || {Name, Size} <- Files],
    [
        write(Dir, <<"middle.css", Ext/binary>>, bytes(Size))
     || {Ext, Size} <- [{~".br", 70}, {~".gz", 90}]
    ],
    Date = ~"Wed, 01 Jan 2020 00:00:00 GMT",
    {200, Known, _} = direct(Dir, #{}, ~"middle.css", ~"GET", []),
    Requests = [
        {~"GET", []},
        {~"HEAD", []},
        {~"GET", [{~"accept-encoding", ~"br, gzip"}]},
        {~"GET", [{~"accept-encoding", ~"gzip"}]},
        {~"GET", [{~"range", ~"bytes=0-3"}]},
        {~"GET", [{~"range", ~"bytes=5-"}]},
        {~"GET", [{~"range", ~"bytes=-4"}]},
        {~"GET", [{~"range", ~"bytes=70000-"}]},
        {~"GET", [{~"range", ~"bytes=2-5"}, {~"accept-encoding", ~"br"}]},
        {~"GET", [{~"if-none-match", proplists:get_value(~"etag", Known)}]},
        {~"GET", [{~"if-modified-since", Date}]},
        {~"HEAD", [{~"range", ~"bytes=0-3"}]}
    ],
    [
        begin
            Port = start(
                [
                    {~"/disk/*path", roadrunner_static, #{dir => Dir}},
                    {~"/memory/*path", roadrunner_static, #{dir => Dir, cache_ttl_ms => infinity}}
                ],
                Opts
            ),
            ok = roadrunner_static:cache_clear(),
            [
                begin
                    Disk = get_over(Protocol, Port, Method, <<"/disk/", Name/binary>>, Headers),
                    [
                        ?assertEqual(
                            {Protocol, Name, Method, Headers, Time, Disk},
                            {Protocol, Name, Method, Headers, Time,
                                get_over(
                                    Protocol, Port, Method, <<"/memory/", Name/binary>>, Headers
                                )}
                        )
                     || Time <- [first, second]
                    ]
                end
             || {Name, _} <- Files, {Method, Headers} <- Requests
            ],
            %% All but the one that is too large, with the siblings.
            ?assertEqual(10 + 20_000 + 65_536 + 70 + 90, ?CACHE:held()),
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Protocol, Opts} <- protocols()
    ].

%% New bytes of the same length, and even the same mtime, are seen once
%% `cache_ttl_ms` is over.
a_changed_file_is_seen_when_its_time_is_over(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", ~"old bytes"),
    Opts = #{cache_ttl_ms => 50},
    ?assertMatch({200, _, ~"old bytes"}, direct(Dir, Opts, ~"a.txt")),
    ?assertEqual(9, ?CACHE:held()),
    ok = write(Dir, ~"a.txt", ~"new bytes"),
    ok = until(fun() ->
        {200, _, Bytes} = direct(Dir, Opts, ~"a.txt"),
        ?assert(lists:member(Bytes, [~"old bytes", ~"new bytes"])),
        Bytes =:= ~"new bytes"
    end),
    ?assertEqual(9, ?CACHE:held()).

%% The ETag comes from the metadata, so bytes of another version are not
%% kept under it.
a_file_changed_since_its_lookup_is_not_held(Config) ->
    Dir = ?config(dir, Config),
    Opts = #{cache_ttl_ms => infinity},
    ok = write(Dir, ~"a.txt", ~"old bytes"),
    {200, Old, _} = direct(Dir, Opts, ~"a.txt", ~"HEAD", []),
    ok = write(Dir, ~"a.txt", ~"longer new bytes"),
    {200, _, _} = direct(Dir, Opts, ~"a.txt"),
    ?assertEqual(0, ?CACHE:held()),
    %% Found changed, it was looked up again for the next request.
    {200, New, Bytes} = direct(Dir, Opts, ~"a.txt"),
    ?assertEqual(~"longer new bytes", Bytes),
    ?assertNotEqual(proplists:get_value(~"etag", Old), proplists:get_value(~"etag", New)),
    ?assertEqual(16, ?CACHE:held()).

a_file_gone_since_its_lookup_is_not_held(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", ~"bytes"),
    Forever = #{cache_ttl_ms => infinity},
    {200, _, _} = direct(Dir, Forever, ~"a.txt", ~"HEAD", []),
    ok = file:delete(filename:join(Dir, ~"a.txt")),
    ?assertMatch({200, _, {error, enoent}}, direct(Dir, Forever, ~"a.txt")),
    ?assertMatch({404, _, _}, direct(Dir, Forever, ~"a.txt")),
    %% And one that goes while it is held: found out when its time is over.
    ok = write(Dir, ~"b.txt", ~"bytes"),
    Short = #{cache_ttl_ms => 50},
    {200, _, ~"bytes"} = direct(Dir, Short, ~"b.txt"),
    ok = file:delete(filename:join(Dir, ~"b.txt")),
    ok = until(fun() -> element(1, direct(Dir, Short, ~"b.txt")) =:= 404 end),
    ?assertEqual(miss, ?CACHE:lookup(key(Dir, ~"b.txt"))).

%% A second change within the same second, to the same size, does not show in
%% size and mtime, so such a file is served from the disk for now.
a_file_that_just_changed_is_not_held(Config) ->
    Dir = ?config(dir, Config),
    Path = filename:join(Dir, ~"a.txt"),
    ok = file:write_file(Path, ~"bytes"),
    ok = file:change_time(Path, calendar:local_time()),
    ?assertMatch({200, _, ~"bytes"}, direct(Dir, #{cache_ttl_ms => infinity}, ~"a.txt")),
    ?assertEqual(0, ?CACHE:held()).

only_whole_files_that_are_asked_for_are_read(Config) ->
    Dir = ?config(dir, Config),
    Opts = #{cache_ttl_ms => infinity},
    ok = write(Dir, ~"a.txt", ~"0123456789"),
    {200, Headers, _} = direct(Dir, Opts, ~"a.txt", ~"HEAD", []),
    ETag = proplists:get_value(~"etag", Headers),
    ?assertMatch({304, _, _}, direct(Dir, Opts, ~"a.txt", ~"GET", [{~"if-none-match", ETag}])),
    Range = [{~"range", ~"bytes=2-4"}],
    ?assertMatch({206, _, ~"234"}, direct(Dir, Opts, ~"a.txt", ~"GET", Range)),
    ?assertEqual(0, ?CACHE:held()),
    ?assertMatch({200, _, ~"0123456789"}, direct(Dir, Opts, ~"a.txt")),
    ?assertEqual(10, ?CACHE:held()),
    ok = file:delete(filename:join(Dir, ~"a.txt")),
    %% A range of a file that is held needs no disk.
    ?assertMatch({206, _, ~"234"}, direct(Dir, Opts, ~"a.txt", ~"GET", Range)).

the_limits_hold(Config) ->
    Dir = ?config(dir, Config),
    Names = [~"a", ~"b", ~"c"],
    [ok = write(Dir, Name, bytes(4_000)) || Name <- Names],
    Held = fun(Opts) ->
        ok = roadrunner_static:cache_clear(),
        [
            ?assertMatch({200, _, <<_:4_000/binary>>}, direct(Dir, Opts, Name))
         || Name <- Names ++ Names
        ],
        ?CACHE:held()
    end,
    Forever = #{cache_ttl_ms => infinity},
    ?assertEqual(12_000, Held(Forever)),
    ?assertEqual(8_000, Held(Forever#{cache_max_bytes => 11_999})),
    ?assertEqual(12_000, Held(Forever#{cache_max_file_size => 4_000})),
    ?assertEqual(0, Held(Forever#{cache_max_file_size => 3_999})),
    ?assertEqual(0, Held(Forever#{cache_max_bytes => 0})),
    ?assertEqual(0, Held(#{})),
    ?assertEqual(0, Held(#{cache_ttl_ms => 0})).

%% The cache's process decides, so requests that all saw room do not pass the
%% limit together.
the_limit_holds_with_many_requests_at_once(Config) ->
    Dir = ?config(dir, Config),
    Names = [integer_to_binary(N) || N <- lists:seq(1, 200)],
    [ok = write(Dir, Name, bytes(1_000)) || Name <- Names],
    Opts = #{cache_ttl_ms => infinity, cache_max_bytes => 10_500},
    Answers = at_once([fun() -> direct(Dir, Opts, Name) end || Name <- Names]),
    ?assertEqual([], [Other || {Status, _, _} = Other <- Answers, Status =/= 200]),
    ?assertEqual(10_000, ?CACHE:held()).

a_file_is_read_once_for_many_requests(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", bytes(5_000)),
    Opts = #{cache_ttl_ms => infinity},
    {200, _, _} = direct(Dir, Opts, ~"a.txt", ~"HEAD", []),
    {Answers, Calls} = calls_of(read_unchanged, 3, fun() ->
        at_once(lists:duplicate(300, fun() -> direct(Dir, Opts, ~"a.txt") end))
    end),
    Bytes = bytes(5_000),
    ?assertEqual([Bytes], lists:usort([Body || {200, _, Body} <- Answers])),
    ?assertEqual({300, 1}, {length(Answers), Calls}).

an_expired_file_is_looked_up_once_for_many_requests(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", bytes(5_000)),
    {200, _, _} = direct(Dir, #{cache_ttl_ms => 1}, ~"a.txt"),
    ok = until(fun() -> ?CACHE:lookup(key(Dir, ~"a.txt")) =:= expired end),
    {Answers, Calls} = calls_of(fresh_lookup, 3, fun() ->
        at_once(
            lists:duplicate(300, fun() -> direct(Dir, #{cache_ttl_ms => infinity}, ~"a.txt") end)
        )
    end),
    ?assertEqual([200], lists:usort([Status || {Status, _, _} <- Answers])),
    ?assertEqual({300, 1}, {length(Answers), Calls}).

%% The case above has it only when a request asks while another one is at it,
%% which is chance. Here this process is the other one.
a_request_uses_the_lookup_it_waited_for(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", bytes(5_000)),
    Key = key(Dir, ~"a.txt"),
    {200, _, _} = direct(Dir, #{cache_ttl_ms => 1}, ~"a.txt"),
    ok = until(fun() -> ?CACHE:lookup(Key) =:= expired end),
    granted = ?CACHE:claim(Key),
    {Answer, Calls} = calls_of(fresh_lookup, 3, fun() ->
        {Pid, Ref} = spawn_monitor(fun() ->
            exit(direct(Dir, #{cache_ttl_ms => infinity}, ~"a.txt"))
        end),
        ok = until(fun() ->
            #{Key := {_, Froms}} = element(3, sys:get_state(?CACHE)),
            length(Froms) =:= 1
        end),
        %% Looked up for it meanwhile, with an ETag to tell it by.
        {ok, #file_info{size = Size, mtime = Mtime}} =
            file:read_file_info(filename:join(Dir, ~"a.txt"), [raw, {time, posix}]),
        _ = ?CACHE:store(Key, Size, Mtime, ~"\"waited\"", ~"then", #{}, infinity),
        ok = ?CACHE:done(Key),
        receive
            {'DOWN', Ref, process, Pid, Result} -> Result
        end
    end),
    {200, Headers, Body} = Answer,
    ?assertEqual({~"\"waited\"", bytes(5_000)}, {proplists:get_value(~"etag", Headers), Body}),
    ?assertEqual(0, Calls).

a_reader_that_dies_passes_its_turn_on(_Config) ->
    Self = self(),
    Reader = spawn(fun() ->
        Self ! ?CACHE:claim(what),
        receive
            stop -> ok
        end
    end),
    granted =
        receive
            First -> First
        end,
    Waiting = [spawn_link(fun() -> Self ! {self(), ?CACHE:claim(what)} end) || _ <- [1, 2]],
    ok = until(fun() ->
        [{_Ref, Froms}] = maps:values(element(3, sys:get_state(?CACHE))),
        length(Froms) =:= 2
    end),
    true = exit(Reader, kill),
    [
        receive
            {Pid, Turn} -> ?assertEqual(ready, Turn)
        end
     || Pid <- Waiting
    ],
    %% Nobody holds it any more.
    ?assertEqual(granted, ?CACHE:claim(what)),
    ok = ?CACHE:done(what),
    ?assertEqual(#{}, element(3, sys:get_state(?CACHE))).

a_claim_from_before_a_restart_does_no_harm(_Config) ->
    granted = ?CACHE:claim(what),
    Before = whereis(?CACHE),
    Ref = monitor(process, Before),
    true = exit(Before, kill),
    receive
        {'DOWN', Ref, process, Before, killed} -> ok
    end,
    ok = until(fun() -> not lists:member(whereis(?CACHE), [undefined, Before]) end),
    After = whereis(?CACHE),
    ok = ?CACHE:done(what),
    ?assertEqual(granted, ?CACHE:claim(what)),
    ok = ?CACHE:done(what),
    ?assertEqual(#{}, element(3, sys:get_state(?CACHE))),
    ?assertEqual(After, whereis(?CACHE)).

%% As a request finds the table between the two steps of `clear/0`.
the_total_can_be_asked_for_while_all_is_dropped(_Config) ->
    true = ets:delete(roadrunner_static_meta, held),
    ?assertEqual(0, ?CACHE:held()).

expired_files_give_their_memory_back(Config) ->
    Dir = ?config(dir, Config),
    [ok = write(Dir, Name, bytes(1_000)) || Name <- [~"a", ~"b", ~"c"]],
    {200, _, _} = direct(Dir, #{cache_ttl_ms => 1}, ~"a"),
    {200, _, _} = direct(Dir, #{cache_ttl_ms => 60_000}, ~"b"),
    {200, _, _} = direct(Dir, #{cache_ttl_ms => infinity}, ~"c"),
    ok = until(fun() -> ?CACHE:lookup(key(Dir, ~"a")) =:= expired end),
    ?assertEqual(3_000, ?CACHE:held()),
    ok = sweep(),
    ?assertEqual(2_000, ?CACHE:held()),
    %% `b` still expires one day, so the next sweep is set.
    ?assert(is_reference(element(4, sys:get_state(?CACHE)))),
    ok = roadrunner_static:cache_clear(),
    ?assertEqual(0, ?CACHE:held()),
    ok = sweep(),
    ?assertEqual(undefined, element(4, sys:get_state(?CACHE))).

bytes_of_an_older_lookup_are_not_held(_Config) ->
    Key = key(~"/dir", ~"a"),
    Store = fun() -> ?CACHE:store(Key, 3, 0, ~"etag", ~"date", #{}, infinity) end,
    Old = Store(),
    ok = ?CACHE:store_content(Key, file, Old, ~"old", 10),
    ?assertEqual({ok, ~"old"}, ?CACHE:content(Key, file, Old)),
    New = Store(),
    ?assertEqual(miss, ?CACHE:content(Key, file, New)),
    ?assertEqual(outdated, ?CACHE:store_content(Key, file, Old, ~"old", 10)),
    %% The new ones take the place of the old.
    ok = ?CACHE:store_content(Key, file, New, ~"new!", 4),
    ?assertEqual(4, ?CACHE:held()),
    ?assertEqual(full, ?CACHE:store_content(Key, br, New, ~"more", 7)),
    ok = ?CACHE:forget(Key),
    ?assertEqual(outdated, ?CACHE:store_content(Key, file, New, ~"new!", 10)).

other_spellings_of_a_path_hold_nothing_more(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a b.txt", bytes(1_000)),
    Port = start(
        [{~"/f/*path", roadrunner_static, #{dir => Dir, cache_ttl_ms => infinity}}], #{}
    ),
    Spellings = [~"/f/a%20b.txt", ~"/f/%61%20b.txt", ~"/f/./a%20b.txt", ~"/f/a%20b.txt?x=1"],
    [
        ?assertMatch({200, _, <<_:1_000/binary>>}, get_over(h1, Port, ~"GET", Path, []))
     || Path <- Spellings
    ],
    ?assertEqual(1_000, ?CACHE:held()).

%% As for the metadata: the policy looks at the path for each request.
files_behind_symlinks_are_not_held(Config) ->
    Dir = ?config(dir, Config),
    ok = filelib:ensure_path(filename:join(Dir, ~"real")),
    ok = write(Dir, ~"real/a.txt", ~"bytes"),
    ok = file:make_symlink("real/a.txt", filename:join(Dir, ~"file.txt")),
    ok = file:make_symlink("real", filename:join(Dir, ~"folder")),
    Opts = #{cache_ttl_ms => infinity},
    [
        ?assertMatch({200, _, ~"bytes"}, direct(Dir, Opts, Segments))
     || Segments <- [[~"file.txt"], [~"folder", ~"a.txt"]], _ <- [first, second]
    ],
    ?assertEqual(0, ?CACHE:held()),
    Refuse = Opts#{symlink_policy => refuse},
    ?assertMatch({200, _, ~"bytes"}, direct(Dir, Refuse, [~"real", ~"a.txt"])),
    ?assertMatch({404, _, _}, direct(Dir, Refuse, [~"folder", ~"a.txt"])),
    %% A linked sibling of a file that is none is served, and not held either.
    ok = roadrunner_static:cache_clear(),
    ok = write(Dir, ~"b.txt", ~"original"),
    ok = write(Dir, ~"real/b.gz", ~"packed"),
    ok = file:make_symlink("real/b.gz", filename:join(Dir, ~"b.txt.gz")),
    Gzip = [{~"accept-encoding", ~"gzip"}],
    [
        ?assertMatch({200, _, ~"packed"}, direct(Dir, Opts, ~"b.txt", ~"GET", Gzip))
     || _ <- [first, second]
    ],
    ?assertEqual(0, ?CACHE:held()),
    ?assertMatch({200, _, ~"original"}, direct(Dir, Opts, ~"b.txt")),
    ?assertEqual(8, ?CACHE:held()).

%% `roadrunner_compress` leaves files alone, held or not.
a_held_file_is_not_compressed_again(Config) ->
    Dir = ?config(dir, Config),
    Bytes = binary:copy(~"compress me ", 500),
    ok = write(Dir, ~"a.txt", Bytes),
    Port = start(
        [
            #{
                path => ~"/f/*path",
                handler => roadrunner_static,
                state => #{dir => Dir, cache_ttl_ms => infinity},
                middlewares => [roadrunner_compress]
            }
        ],
        #{}
    ),
    [
        begin
            {200, Headers, Body} = get_over(h1, Port, ~"GET", ~"/f/a.txt", [
                {~"accept-encoding", ~"gzip"}
            ]),
            ?assertEqual({Bytes, false}, {Body, lists:keymember(~"content-encoding", 1, Headers)})
        end
     || _ <- [first, second]
    ],
    ?assertEqual(byte_size(Bytes), ?CACHE:held()).

%% A file response a `{send, ...}` fun hands on.
a_send_fun_sends_a_held_file(Config) ->
    Dir = ?config(dir, Config),
    ok = write(Dir, ~"a.txt", bytes(5_000)),
    ok = persistent_term:put(?MODULE, Dir),
    [
        begin
            Port = start([{~"/", ?MODULE, undefined}], Opts),
            ?assertEqual(
                {Protocol, 200, bytes(5_000)},
                begin
                    {Status, _, Body} = get_over(Protocol, Port, ~"GET", ~"/", []),
                    {Protocol, Status, Body}
                end
            ),
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Protocol, Opts} <- protocols()
    ],
    true = persistent_term:erase(?MODULE),
    ok.

handle(Req) ->
    Dir = persistent_term:get(?MODULE),
    {{sendfile, 200, Headers, Spec}, _} = answer(
        Dir, #{cache_ttl_ms => infinity}, [~"a.txt"], ~"GET", []
    ),
    {{cached, _, _}, 0, 5_000} = Spec,
    {{send, [], fun(Req2) -> sent(roadrunner_send:file(200, Headers, Spec, Req2)) end}, Req}.

sent({ok, Req}) -> Req.

%% =============================================================================
%% Helpers
%% =============================================================================

%% A file whose last change is long ago, so its bytes may be held.
write(Dir, Name, Bytes) ->
    Path = filename:join(Dir, Name),
    ok = file:write_file(Path, Bytes),
    ok = file:change_time(Path, {{2020, 1, 1}, {12, 0, 0}}).

bytes(Size) ->
    binary:part(<<<<N:32>> || N <- lists:seq(1, Size div 4 + 1)>>, 0, Size).

key(Dir, Name) ->
    {filename:join(Dir, Name), <<Dir/binary, "/">>, refuse_escapes}.

%% The handler's answer in this process, with the bytes as the connection
%% would read them.
direct(Dir, Opts, Path) ->
    direct(Dir, Opts, Path, ~"GET", []).

direct(Dir, Opts, Name, Method, Headers) when is_binary(Name) ->
    direct(Dir, Opts, [Name], Method, Headers);
direct(Dir, Opts, Segments, Method, Headers) ->
    case answer(Dir, Opts, Segments, Method, Headers) of
        {{sendfile, Status, Sent, _}, _} when Method =:= ~"HEAD" ->
            {Status, Sent, ~""};
        {{sendfile, Status, Sent, {Source, Offset, Length}}, _} ->
            case roadrunner_transport:small_part(Source, Offset, Length) of
                {ok, Bytes} -> {Status, Sent, Bytes};
                Other -> {Status, Sent, Other}
            end;
        {{Status, Sent, Body}, _} ->
            {Status, Sent, iolist_to_binary(Body)}
    end.

answer(Dir, Opts, Segments, Method, Headers) ->
    roadrunner_static:handle(#{
        method => Method,
        headers => Headers,
        bindings => #{~"path" => Segments},
        state => roadrunner_static:init_route(Opts#{dir => Dir})
    }).

%% The results of `Funs`, each in a process of its own, started together.
at_once(Funs) ->
    Self = self(),
    Go = make_ref(),
    Pids = [
        spawn_link(fun() ->
            receive
                Go -> Self ! {self(), Fun()}
            end
        end)
     || Fun <- Funs
    ],
    _ = [Pid ! Go || Pid <- Pids],
    [
        receive
            {Pid, Result} -> Result
        end
     || Pid <- Pids
    ].

%% What `Fun` returns, and how often it called `roadrunner_static:Name/Arity`
%% in processes it started.
calls_of(Name, Arity, Fun) ->
    MFA = {roadrunner_static, Name, Arity},
    1 = erlang:trace_pattern(MFA, true, [call_count]),
    Result = Fun(),
    {call_count, Count} = erlang:trace_info(MFA, call_count),
    1 = erlang:trace_pattern(MFA, false, [call_count]),
    {Result, Count}.

%% Have the cache's process do the sweep it has set.
sweep() ->
    case element(4, sys:get_state(?CACHE)) of
        undefined ->
            ok;
        Timer ->
            ?CACHE ! {timeout, Timer, sweep},
            _ = sys:get_state(?CACHE),
            ok
    end.

until(Fun) ->
    case Fun() of
        true ->
            ok;
        false ->
            receive
            after 5 -> until(Fun)
            end
    end.

start(Routes, Opts) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{port => 0, routes => Routes}),
    roadrunner_listener:port(?MODULE).

protocols() ->
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    [
        {h1, #{}},
        {h1_tls, Tls},
        {h2c, #{protocols => [http2]}},
        {h2, Tls#{protocols => [http2]}},
        {h3, Tls#{protocols => [http3]}}
    ].

%% One request on a connection of its own: status, headers without the date,
%% body.
get_over(Protocol, Port, Method, Path, Headers) ->
    {Status, Sent, Body} = exchange(Protocol, Port, Method, Path, Headers),
    {Status, lists:sort([Header || {Name, _} = Header <- Sent, Name =/= ~"date"]), Body}.

exchange(Protocol, Port, Method, Path, Headers) when Protocol =:= h1; Protocol =:= h1_tls ->
    {Transport, Opts} =
        case Protocol of
            h1 -> {gen_tcp, []};
            h1_tls -> {ssl, [{verify, verify_none}]}
        end,
    {ok, Sock} = Transport:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false} | Opts], 5000
    ),
    ok = Transport:send(Sock, [
        [Method, ~" ", Path, ~" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"],
        [[Name, ~": ", Value, ~"\r\n"] || {Name, Value} <- Headers],
        ~"\r\n"
    ]),
    [Head, Body] = binary:split(recv_all(Transport, Sock, <<>>), ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Status:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    Sent = [list_to_tuple(binary:split(Line, ~": ")) || Line <- Lines],
    {binary_to_integer(Status), Sent, Body};
exchange(h3, Port, Method, Path, Headers) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect("127.0.0.1", Port),
    {ok, Id} = roadrunner_quic_test_h3:open_request(
        Conn,
        [
            {~":method", Method},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", Path}
            | Headers
        ],
        true
    ),
    Answer = roadrunner_quic_test_h3:collect(Conn, Id),
    _ = roadrunner_quic_test_h3:close(Conn),
    Answer;
exchange(Protocol, Port, Method, Path, Headers) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Protocol),
    {ok, Status, Sent, Body, Conn1} = roadrunner_bench_client:request(
        Conn, Method, Path, Headers, ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    {Status, Sent, Body}.

recv_all(Transport, Sock, Acc) ->
    case Transport:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_all(Transport, Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.
