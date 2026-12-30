#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noshell +S 2
%%
%% What the server's work costs, in three checks that need no quiet machine:
%%
%%   ./scripts/cost.escript growth [--runs N] [case...]
%%       Sends the same total work as many small inputs and as few large
%%       ones, and compares the server's CPU time. Work that grows in step
%%       with its input costs the large side no more than the small one; a
%%       case past ?MAX_GROWTH twice fails the run (exit 1). It sees native
%%       work too, which the counts below do not.
%%
%%   ./scripts/cost.escript count [--runs N] [--base DIR [--gate]] [case...]
%%       A fixed number of requests per case: reductions, heap words
%%       allocated, binaries allocated and garbage collections per request,
%%       and the peak of the binary and total memory. A binary over 64 bytes
%%       is not on the heap: a copied body shows in the binaries, not in the
%%       words. With `--base DIR`, another checkout built
%%       the same way, both are run in turn and the difference is printed.
%%       A count is the lowest of the runs, as other work on the machine and a
%%       collection more or less only add. The words are the highest: over
%%       HTTP/3 a run comes out too low more often than too high. They are
%%       counted in a pass of their own, in which each request ends with a
%%       collection in the process that served it. Else a process that ends
%%       without one takes its words along uncounted, and whether it comes to
%%       one changes with things that cost nothing, such as one more function
%%       in a module. `--gate` fails the run (exit 1) when a request needs
%%       more than ?MAX_MORE allows, for which three runs are meant.
%%
%%       `--since RELEASE` adds what test/cost/accepted.eterm allows against
%%       that release, for a base that is one.
%%
%%   ./scripts/cost.escript native --base DIR [--runs N] [case...]
%%       The cases of `count` by the instructions of the server's node outside
%%       the kernel, which `perf` counts: what encryption, zlib and copying
%%       cost, and what a collection does. For a machine with such counters,
%%       which most of CI's runners do not have. The base runs as two arms, and the
%%       order turns round each time, as the server that runs second can come
%%       out dearer: a change says something only if it is clearly larger
%%       than how far the two are apart.
%%
%%   ./scripts/cost.escript memory [--runs N] [--base DIR [--gate]] [case...]
%%       What a connection holds in the server's node, in KB, when it is idle
%%       after three requests or has requests that wait. The kernel's part is
%%       not in it. `--base` and `--gate` are as for `count`, and more than
%%       ?MAX_MORE_HELD fails.
%%
%%   ./scripts/cost.escript turns
%%       How often a connection of a busy server goes to the end of its
%%       scheduler's run queue for an HTTP/1.1 request or a WebSocket
%%       message: once after it sent the answer and once after it armed its
%%       socket. The emulator adds one when the connection receives a message
%%       that its heap has no room for, and that request waits half as long
%%       again. A few words of stack in the code around the receive decide
%%       it, and no other count shows it. It takes a heap that is nearly full
%%       as the request comes, so the handler leaves a few words of garbage
%%       more or less and the check goes through all fill levels. More than
%%       ?MAX_TURNS on average fails it (exit 1).
%%
%% What `count --gate` does not see:
%%   - the words that a request's own process still holds at the event of its
%%     end, or allocates after it;
%%   - one message more per request, which is lost in the spread;
%%   - a copied body that grew: binaries are counted, not their bytes;
%%   - one binary more in h3_large, which makes 2000 of them;
%%   - the counts of ?VARY;
%%   - work that comes in only some of the runs, as the lowest stands for them;
%%   - native and kernel time, waiting, memory held, and any path that no
%%     case takes.
%%
%% Neither replaces a paired A/B for a claim about speed: counts miss native
%% and kernel time, and CPU time on a busy machine only shows large factors.
%%
%% Requirements: `rebar3 as test compile`. The client is always this
%% checkout's, whatever server it drives.
-mode(compile).

%% The large side may cost this many times the small one.
-define(MAX_GROWTH, 2.0).
-define(WARM_UP, 128).
%% The turns a request may take on average. It needs two.
-define(MAX_TURNS, 2.0004).
%% The connections of `turns`: so many that one finds its next request there
%% when its turn to arm the socket comes.
-define(BUSY_CONNS, 96).
%% The words of garbage of its requests, and how many requests a connection
%% sends with each: what a connection does only now and then, it does every
%% 16th or 32nd time.
-define(GARBAGE, [0 | lists:seq(2, 64)]).
-define(EACH, 32).
%% What a request may need more than on the base, in percent plus a fixed
%% number. With three runs of the same build a side, ten times on CI's runners,
%% the reductions of a case were up to 1.2% apart, and 0.8% without HTTP/3; the
%% words up to 1.7%. The cases of ?WIDER came to 2.6% in reductions. A case that
%% is past a limit is measured again, and fails if it is past the same one twice.
-define(MAX_MORE, [{reductions, 2.0, 0}, {words, 3.0, 0}, {binaries, 2.0, 0.5}]).
-define(WIDER, #{{h3_large_and_small, reductions} => 4.0, {h3_events, reductions} => 4.0}).
%% What a connection may hold more than on the base, in percent and KB. A few
%% words more can take a heap to the emulator's next size, from 609 to 987 words,
%% which is 3 KB.
-define(MAX_MORE_HELD, 5.0).
-define(MAX_KB_MORE, 3.0).
%% The connections that `memory` opens for each case.
-define(HELD_CONNS, 200).
%% Counts that do not gate, as they differ in the same build: the first by 4.5%, the
%% words by 11%. What a request still holds at its end is not counted, and whether a
%% streamed response over HTTP/1.1 holds something then depends on when a
%% collection comes.
-define(VARY, [{h1_json, reductions}, {h1_pieces, words}, {h1_events, words}]).

main(["growth" | Args]) ->
    #{runs := Runs, names := Names} = opts(Args, #{runs => 3, names => []}),
    ok = setup(),
    Cases = pick(Names, growth_cases()),
    Grown = [Case || Case <- Cases, growth(Case, Runs) > ?MAX_GROWTH],
    %% Some sides take only milliseconds, where chance can make a factor of
    %% two. Work that does grow does so again.
    Grown =:= [] orelse io:format("~npast the limit, measured again:~n"),
    case [element(1, Case) || Case <- Grown, growth(Case, Runs) > ?MAX_GROWTH] of
        [] ->
            io:format("~nno cost grows faster than its input~n");
        Failed ->
            io:format("~ncost grows faster than its input: ~s~n", [names(Failed)]),
            halt(1)
    end;
main(["turns"]) ->
    ok = setup(),
    io:format("turns per request at all fill levels of the heap, at most ~.4f:~n", [?MAX_TURNS]),
    Turns = [{Kind, turns(Kind)} || Kind <- [http1, websocket]],
    case [Kind || {Kind, More} <- Turns, More > ?MAX_TURNS] of
        [] ->
            ok;
        Failed ->
            io:format("~ntakes more turns than it needs: ~s~n", [names(Failed)]),
            halt(1)
    end;
main(["count" | Args]) ->
    #{runs := Runs, names := Names} = Opts = opts(Args, #{runs => 1, names => []}),
    ok = setup(),
    Arms = arms(Opts),
    Cases = pick(Names, count_cases()),
    %% Read in any case, so that a wrong line fails the pull request it comes with.
    Accepted = accepted(maps:get(since, Opts, none)),
    io:format("~-19s ~-6s ~s~n", [
        'case',
        arm,
        [
            io_lib:format(" ~12s", [Column])
         || Column <- ["reductions", "words", "binaries", "gcs", "peak bin MB", "peak all MB"]
        ]
    ]),
    Results = lists:append([count(Case, Arms, Runs) || Case <- Cases]),
    {Lost, More} = lists:partition(fun(Result) -> element(1, Result) =:= not_compared end, Results),
    Lost =:= [] orelse
        io:format("~n~B of ~B cases not compared, as the base cannot run them: ~s~n", [
            length(Lost), length(Cases), lists:join(", ", [atom_to_list(Name) || {_, Name} <- Lost])
        ]),
    case Opts of
        #{gate := true} when More =/= [] ->
            io:format("~npast a limit, measured again:~n"),
            Again = lists:append([
                count(Case, Arms, Runs)
             || Case <- Cases, lists:keymember(element(1, Case), 1, More)
            ]),
            %% What could be measured before has to be now.
            case [Name || {not_compared, Name} <- Again] of
                [] ->
                    ok;
                Failed ->
                    io:format("~nran the first time only: ~s~n", [names(Failed)]),
                    halt(2)
            end,
            gate([
                Result
             || {Name, Count, A, B} = Result <- Again,
                B > A * (1 + maps:get({Name, Count}, Accepted, 0) / 100),
                [] =/= [twice || {Before, Same, _, _} <- More, Before =:= Name, Same =:= Count]
            ]);
        #{gate := true} ->
            gate(More);
        #{} ->
            ok
    end;
main(["native" | Args]) ->
    case opts(Args, #{runs => 3, names => []}) of
        #{runs := Runs, names := Names, base := Base} ->
            ok = setup(),
            os:find_executable("perf") =:= false andalso
                begin
                    io:format("no perf found~n"),
                    halt(2)
                end,
            io:format("~-19s ~14s ~10s ~10s~n", ['case', "instructions", "change", "base twice"]),
            lists:foreach(fun(Case) -> ok = native(Case, Base, Runs) end, pick(Names, count_cases()));
        #{} ->
            main([])
    end;
main(["memory" | Args]) ->
    #{runs := Runs, names := Names} = Opts = opts(Args, #{runs => 3, names => []}),
    ok = setup(),
    Arms = arms(Opts),
    Cases = pick(Names, memory_cases()),
    case [Case || Case <- Cases, holds_more(Case, Arms, Runs)] of
        More when More =/= [], is_map_key(gate, Opts) ->
            io:format("~npast the limit, measured again:~n"),
            case [element(1, Case) || Case <- More, holds_more(Case, Arms, Runs)] of
                [] ->
                    ok;
                Failed ->
                    io:format("~na connection holds more than on the base: ~s~n", [names(Failed)]),
                    halt(1)
            end;
        _ ->
            ok
    end;
main(_) ->
    io:format(
        "usage: cost.escript growth|count|memory [--runs N] [--base DIR [--gate [--since RELEASE]]] [case...]~n"
        "       cost.escript native --base DIR [--runs N] [case...]~n"
        "       cost.escript turns~n"
    ),
    halt(2).

opts(["--runs", N | Rest], Opts) -> opts(Rest, Opts#{runs := list_to_integer(N)});
opts(["--base", Dir | Rest], Opts) -> opts(Rest, Opts#{base => filename:absname(Dir)});
opts(["--since", Release | Rest], #{base := _} = Opts) -> opts(Rest, Opts#{since => Release});
opts(["--gate" | Rest], #{base := _} = Opts) -> opts(Rest, Opts#{gate => true});
opts(["--" ++ _ | _], _Opts) -> main([]);
opts(Names, Opts) -> Opts#{names := [list_to_atom(Name) || Name <- Names]}.

%% The checkouts to run, the base first if there is one.
arms(Opts) ->
    Arms = [{base, Dir} || #{base := Dir} <- [Opts]] ++ [{this, project_dir()}],
    case [Dir || {base, Dir} <- Arms, ebins(Dir) =:= []] of
        [] ->
            Arms;
        [NoBuild] ->
            io:format("no build found in ~s~n", [NoBuild]),
            halt(2)
    end.

pick([], Cases) ->
    Cases;
pick(Names, Cases) ->
    case Names -- [element(1, Case) || Case <- Cases] of
        [] ->
            [Case || Case <- Cases, lists:member(element(1, Case), Names)];
        Unknown ->
            io:format("unknown case: ~s~n", [names(Unknown)]),
            halt(2)
    end.

names(Names) -> lists:join(", ", [atom_to_list(Name) || Name <- Names]).

%% ===========================================================================
%% Growth: {Name, Protocol, ListenerOpts, Small, Large}, each side
%% {Label, Work}, both the same total work.
%% ===========================================================================

growth_cases() ->
    MB = 1048576,
    [
        {h1_body, h1, #{}, {"4096 bodies of 64 KB", h1_bodies(4096, 65536)},
            {"64 bodies of 4 MB", h1_bodies(64, 4 * MB)}},
        {h1_header_count, h1, #{}, {"8000 requests of 10 fields", h1_fields(8000, 10)},
            {"1000 requests of 80 fields", h1_fields(1000, 80)}},
        {h1_head_in_pieces, h1, #{}, {"400 heads of 20 pieces", h1_dripped(400, 20)},
            {"100 heads of 80 pieces", h1_dripped(100, 80)}},
        {h1_large_head, h1, #{}, {"4 x 1000 single bytes after 30", h1_long_head(4, 1, 0)},
            {"the same after 17 KB", h1_long_head(4, 8000, 98)}},
        {h1_pipelined, h1, #{}, {"2500 batches of 8", h1_pipelined(2500, 8)},
            {"40 batches of 500", h1_pipelined(40, 500)}},
        {h2_body, h2c, #{}, {"2048 bodies of 64 KB", h2_bodies(2048, 65536)},
            {"64 bodies of 2 MB", h2_bodies(64, 2 * MB)}},
        {h2_shared_window, h2c, #{},
            {"400 answers of 256 KB, 2 at once", h2_large(400, 2)},
            {"the same, 40 at once", h2_large(400, 40)}},
        {static_depth, h1, static(), {"4000 files 2 levels down", static_gets(4000, 2)},
            {"500 files 16 levels down", static_gets(500, 16)}},
        {h1_large_chunk, h1, #{}, {"512 chunks of 64 KB", h1_chunked(512, 65536)},
            {"8 chunks of 4 MB", h1_chunked(8, 4 * MB)}},
        {ws_large_frame, h1, #{ws => #{max_frame_size => 8 * MB, max_message_size => 8 * MB}},
            {"800 frames of 10 KB", ws_frames(800, 10000)},
            {"1 frame of 8 MB", ws_frames(1, 8000000)}},
        {h3_large_frame, h3, #{}, {"4 x 5000 single bytes after 1 KB", h3_frames(4, 1000)},
            {"the same after 200 KB", h3_frames(4, 200000)}},
        {h3_header_table, h3, #{}, {"10 values of 1000 bytes, short names", h3_inserts(10, 10)},
            {"the same, names of 3000 bytes", h3_inserts(10, 3000)}},
        {quic_hello, h3, #{}, {"8000 single bytes after 1 KB", quic_hellos(5, 1000)},
            {"8000 single bytes after 50 KB", quic_hellos(5, 50000)}}
    ].

%% The lowest CPU time of the runs: other work on the machine only adds.
growth({Name, Proto, Opts, {SmallLabel, Small}, {LargeLabel, Large}}, Runs) ->
    {Server, Port} = start(project_dir(), Proto, Opts),
    ok = Small(Port),
    ok = Large(Port),
    Pairs = [{cpu(Server, Port, Small), cpu(Server, Port, Large)} || _ <- lists:seq(1, Runs)],
    ok = peer:stop(Server),
    {Smalls, Larges} = lists:unzip(Pairs),
    Growth = lists:min(Larges) / max(1, lists:min(Smalls)),
    io:format("~-18s ~4w ms  ~-30s ~5w ms  ~-30s x~.1f~s~n", [
        Name,
        lists:min(Smalls),
        SmallLabel,
        lists:min(Larges),
        LargeLabel,
        Growth,
        [" GROWS" || Growth > ?MAX_GROWTH]
    ]),
    Growth.

cpu(Server, Port, Work) ->
    {Before, _} = peer:call(Server, erlang, statistics, [runtime]),
    ok = Work(Port),
    {After, _} = peer:call(Server, erlang, statistics, [runtime]),
    After - Before.

%% ===========================================================================
%% Count: {Name, Protocol, ListenerOpts, Requests, Work(Port, Requests)}
%% ===========================================================================

count_cases() ->
    Unary = <<0, 64:32, (x(64))/binary>>,
    Grpc = [{~"content-type", ~"application/grpc"}, {~"te", ~"trailers"}],
    [
        {h1_hello, h1, #{}, 5000, h1_gets(~"/", 1)},
        {h1_pipelined, h1, #{}, 40000, h1_gets(~"/", 16)},
        {h1_large, h1, #{}, 1000, h1_gets(~"/large", 1)},
        {h1_upload_4k, h1, #{}, 5000, fun(Port, N) -> (h1_bodies(N, 4096))(Port) end},
        {h1_chunked_4k, h1, #{}, 5000, fun(Port, N) -> (h1_chunked(N, 4096))(Port) end},
        {h1_close, h1, #{}, 3000, fun h1_close/2},
        {h1_json, h1, #{}, 5000, h1_gets(~"/encode", 1)},
        {h1_gzip, h1, #{middlewares => [roadrunner_compress]}, 5000,
            h1_gets(~"/json", 1, ~"accept-encoding: gzip\r\n")},
        {h1_tls_hello, h2, #{}, 5000, fun h1_tls_gets/2},
        {static_4_deep, h1, static(), 5000, fun(Port, N) -> (static_gets(N, 4))(Port) end},
        {ws_echo, h1, #{}, 5000, fun ws_echo/2},
        {h2c_hello, h2c, #{}, 5000, requests(h2c, ~"GET", ~"/", [], ~"")},
        {h2c_32_streams, h2c, #{}, 16000, fun h2_streams/2},
        {h2c_upload_4k, h2c, #{}, 5000, requests(h2c, ~"POST", ~"/upload", [], x(4096))},
        {h2c_1k, h2c, #{}, 5000, requests(h2c, ~"GET", ~"/json", [], ~"")},
        {h2c_json, h2c, #{}, 5000, requests(h2c, ~"GET", ~"/encode", [], ~"")},
        {h2c_static, h2c, static(), 5000, requests(h2c, ~"GET", ~"/files/d/f.txt", [], ~"")},
        {h2_tls_hello, h2, #{}, 5000, requests(h2, ~"GET", ~"/", [], ~"")},
        {h1_pieces, h1, #{}, 2000, h1_streams(~"/pieces")},
        {h1_events, h1, #{}, 2000, h1_streams(~"/events")},
        %% Several at once, by a client that gives its credit back as one
        %% does that reads what it gets.
        {h2c_large_and_small, h2c, #{}, 3200, h2_mix(65535, half, [~"/large" | many(31, ~"/")])},
        {h2c_many_large, h2c, #{}, 400, h2_mix(65535, each_frame, many(20, ~"/large"))},
        {h2c_small_windows, h2c, #{}, 1600, h2_mix(1000, used_up, many(16, ~"/json"))},
        {h2c_pieces, h2c, #{}, 1600, h2_mix(65535, half, many(16, ~"/pieces"))},
        %% A page among small answers, as an app has them. One worker in ten needs a
        %% large heap, so the connection has to find out how large the next ones
        %% start (`roadrunner_stream_worker`), and at some sizes it finds a worse one.
        {h2c_page_4k, h2c, #{}, 9000, h2_mix(65535, half, pages(~"/page/105"))},
        {h2c_page_8k, h2c, #{}, 9000, h2_mix(65535, half, pages(~"/page/210"))},
        {h2c_page_16k, h2c, #{}, 9000, h2_mix(65535, half, pages(~"/page/420"))},
        {h2c_events, h2c, #{}, 1600, h2_mix(65535, half, many(16, ~"/events"))},
        {h3_large_and_small, h3, #{}, 640, h3_mix([~"/large" | many(31, ~"/")])},
        {h3_pieces, h3, #{}, 800, h3_mix(many(16, ~"/pieces"))},
        {h3_events, h3, #{}, 800, h3_mix(many(16, ~"/events"))},
        {h3_hello, h3, #{}, 4000, requests(h3, ~"GET", ~"/", [], ~"")},
        {h3_1k, h3, #{}, 4000, requests(h3, ~"GET", ~"/json", [], ~"")},
        {h3_large, h3, #{}, 50, requests(h3, ~"GET", ~"/large", [], ~"")},
        {h3_upload_4k, h3, #{}, 3000, requests(h3, ~"POST", ~"/upload", [], x(4096))},
        {h3_static, h3, static(), 3000, requests(h3, ~"GET", ~"/files/d/f.txt", [], ~"")},
        {grpc_unary, h2c, grpc(), 4000, requests(h2c, ~"POST", ~"/cost.Echo/Unary", Grpc, Unary)},
        {grpc_10_messages, h2c, grpc(), 2000,
            requests(h2c, ~"POST", ~"/cost.Echo/Stream", Grpc, Unary)}
    ].

%% Prints the counts of a case and returns what it needs more of than allowed.
%% A case of something new, which the base cannot run, is only counted here: one
%% that the base's own script does not have. Any other that fails runs once
%% more, and a second failure ends the script: a case that is left out must not
%% look like one that is fine.
count({Name, _, _, _, _} = Case, [{base, _} = Base, This], Runs) ->
    try
        compare(Case, [Base, This], Runs)
    catch
        Class:Reason ->
            io:format("~-19s FAILED, looking whether the base can run it: ~0tp~n", [
                Name, {Class, Reason}
            ]),
            case has_case(Name, Base) orelse can_run(Case, Base) of
                true ->
                    once_more(Case, [Base, This], Runs);
                {false, Met} ->
                    [] = compare(Case, [This], Runs),
                    io:format("~-19s not compared, the base cannot run it: ~0tp~n", [Name, Met]),
                    [{not_compared, Name}]
            end
    end;
count(Case, Arms, Runs) ->
    compare(Case, Arms, Runs).

compare({Name, Proto, Opts, N, Work}, Arms, Runs) ->
    %% Both sides at once: each server has a node of its own, and no time is
    %% measured.
    Rows = lists:append([
        side_by_side([{Arm, fun() -> counts(Dir, Proto, Opts, N, Work) end} || {Arm, Dir} <- Arms])
     || _ <- lists:seq(1, Runs)
    ]),
    Counts = [
        {Arm, of_the_runs(transpose([Row || {RowArm, Row} <- Rows, RowArm =:= Arm]))}
     || {Arm, _Dir} <- Arms
    ],
    _ = [print_counts(Name, Arm, Values) || {Arm, Values} <- Counts],
    case Counts of
        [{base, Base}, {this, This}] ->
            Changes = [(B - A) / max(A, 0.001) * 100 || {A, B} <- lists:zip(Base, This)],
            io:format("~-19s ~-6s ~s~n", [
                Name, change, [io_lib:format(" ~12s", [percent(C)]) || C <- Changes]
            ]),
            more(Name, Base, This);
        _ ->
            []
    end.

side_by_side(Funs) ->
    Workers = [{Arm, spawn_monitor(fun() -> exit({done, Fun()}) end)} || {Arm, Fun} <- Funs],
    Ends = [
        receive
            {'DOWN', Ref, process, Pid, End} -> {Arm, End}
        end
     || {Arm, {Pid, Ref}} <- Workers
    ],
    [
        case End of
            {done, Result} -> {Arm, Result};
            Reason -> error({Arm, Reason})
        end
     || {Arm, End} <- Ends
    ].

once_more({Name, _, _, _, _} = Case, Arms, Runs) ->
    try
        compare(Case, Arms, Runs)
    catch
        Class:Reason ->
            io:format("~-19s FAILED again: ~0tp~n", [Name, {Class, Reason}]),
            halt(2)
    end.

has_case(Name, {base, Dir}) ->
    {ok, Script} = file:read_file(filename:join([Dir, "scripts", "cost.escript"])),
    binary:match(Script, <<"{", (atom_to_binary(Name))/binary, ", ">>) =/= nomatch.

can_run(Case, Arm) ->
    try compare(Case, [Arm], 1) of
        [] -> true
    catch
        Class:Reason -> {false, {Class, Reason}}
    end.

%% What stands for all runs of a count: the lowest, and of the words the highest.
of_the_runs([Reductions, Words | Others]) ->
    [lists:min(Reductions), lists:max(Words) | [lists:min(Values) || Values <- Others]].

%% What may cost more than in the release that is the base, in percent in all.
accepted(Release) ->
    {ok, Lines} = file:consult(filename:join([project_dir(), "test", "cost", "accepted.eterm"])),
    Known = [element(1, Case) || Case <- count_cases()],
    maps:from_list(lists:append([accepted(Line, Release, Known) || Line <- Lines])).

%% A line of another form, or without a pull request and a reason, ends the script.
accepted({Of, Case, Count, Percent, PullRequest, [_ | _]} = Line, Release, Known) when
    is_number(Percent), is_integer(PullRequest)
->
    lists:member(Case, Known) andalso lists:keymember(Count, 1, ?MAX_MORE) orelse
        accepted({wrong, Line}, Release, Known),
    case Of of
        Release -> [{{Case, Count}, Percent}];
        _ when Release =:= none -> [];
        _ -> left_over(Of, Case)
    end;
accepted(Line, _Release, _Known) ->
    io:format("test/cost/accepted.eterm: this line is wrong: ~0tp~n", [Line]),
    halt(2).

left_over(Release, Case) ->
    io:format("take out of test/cost/accepted.eterm: ~s, as it is about ~s~n", [Case, Release]),
    [].

%% The counts come in the order of ?MAX_MORE, then those that do not gate.
more(Name, Base, This) ->
    Gated = lists:zip3(
        ?MAX_MORE, lists:sublist(Base, length(?MAX_MORE)), lists:sublist(This, length(?MAX_MORE))
    ),
    [
        {Name, Count, A, B}
     || {{Count, Percent, Fixed}, A, B} <- Gated,
        B > A * (1 + maps:get({Name, Count}, ?WIDER, Percent) / 100) + Fixed,
        not lists:member({Name, Count}, ?VARY)
    ].

gate([]) ->
    io:format("~nno request needs more work than on the base~n");
gate(More) ->
    io:format("~na request needs more work than on the base:~n"),
    _ = [
        begin
            {Count, Percent, _} = lists:keyfind(Count, 1, ?MAX_MORE),
            io:format("  ~s: ~.2f ~s, ~.2f on the base: ~s, where ~s is allowed~n", [
                Name,
                B,
                Count,
                A,
                percent((B / max(A, 0.001) - 1) * 100),
                percent(maps:get({Name, Count}, ?WIDER, Percent))
            ])
        end
     || {Name, Count, A, B} <- More
    ],
    io:format(
        "~nTo see it on your machine, with the base built in DIR:~n"
        "  ./scripts/cost.escript count --runs 3 --base DIR ~s~n",
        [lists:join(" ", lists:usort([atom_to_list(Name) || {Name, _, _, _} <- More]))]
    ),
    halt(1).

print_counts(Name, Arm, Values) ->
    io:format("~-19s ~-6s ~s~n", [Name, Arm, [io_lib:format(" ~12.2f", [V]) || V <- Values]]).

percent(Change) when Change >= 0 -> io_lib:format("+~.1f%", [Change]);
percent(Change) -> io_lib:format("~.1f%", [Change]).

transpose([[] | _]) -> [];
transpose(Rows) -> [[hd(Row) || Row <- Rows] | transpose([tl(Row) || Row <- Rows])].

counts(Dir, Proto, Opts, N, Work) ->
    {Server, Port} = start(Dir, Proto, Opts),
    ok = Work(Port, min(N, max(?WARM_UP, N div 10))),
    {Gcs0, _, _} = peer:call(Server, erlang, statistics, [garbage_collection]),
    Binaries0 = binaries(Server),
    {Reds0, _} = peer:call(Server, erlang, statistics, [exact_reductions]),
    ok = Work(Port, N),
    {Reds1, _} = peer:call(Server, erlang, statistics, [exact_reductions]),
    Binaries1 = binaries(Server),
    {Gcs1, _, _} = peer:call(Server, erlang, statistics, [garbage_collection]),
    %% The words in a pass of their own: its collections would count above.
    ok = peer:call(Server, roadrunner_event, put_handler, [roadrunner_cost_handler]),
    ok = Work(Port, min(N, ?WARM_UP)),
    {_, Words0, _} = peer:call(Server, erlang, statistics, [garbage_collection]),
    ok = Work(Port, N),
    {_, Words1, _} = peer:call(Server, erlang, statistics, [garbage_collection]),
    %% An event handler that crashes is taken out, and the words would be too few.
    true = peer:call(Server, roadrunner_event, enabled, []),
    ok = peer:call(Server, roadrunner_event, put_handler, [roadrunner_event_noop]),
    %% The memory in a pass of its own as well: so would the sampler's work.
    %% The code server may still hold the files of modules it has loaded, up to 0.8 MB.
    true = peer:call(Server, erlang, garbage_collect, [peer:call(Server, erlang, whereis, [code_server])]),
    Sampler = peer:call(Server, roadrunner_cost_handler, start_sampler, []),
    ok = Work(Port, min(N, max(?WARM_UP, N div 4))),
    {Binary, Total} = peer:call(Server, roadrunner_cost_handler, stop_sampler, [Sampler]),
    ok = peer:stop(Server),
    [
        (Reds1 - Reds0) / N,
        (Words1 - Words0) / N,
        (Binaries1 - Binaries0) / N,
        (Gcs1 - Gcs0) / N,
        Binary / 1.0e6,
        Total / 1.0e6
    ].

%% How many binaries the node has allocated or grown since it started.
binaries(Server) ->
    Instances = peer:call(Server, erlang, system_info, [{allocator, binary_alloc}]),
    lists:sum([
        Giga * 1000000000 + Calls
     || {instance, _, Info} <- Instances,
        {Call, Giga, Calls} <- proplists:get_value(calls, Info),
        Call =:= binary_alloc orelse Call =:= binary_realloc
    ]).

%% ===========================================================================
%% Native: instructions outside the kernel, by `perf`.
%% ===========================================================================

native({Name, Proto, Opts, N, Work}, Base, Runs) ->
    Arms = [{base, Base}, {this, project_dir()}, {twice, Base}],
    Counted = [
        {Arm, instructions(Dir, Proto, Opts, N, Work)}
     || Run <- lists:seq(1, Runs), {Arm, Dir} <- turned(Run, Arms)
    ],
    [A, B, C] = [median([Count || {Of, Count} <- Counted, Of =:= Arm]) || {Arm, _} <- Arms],
    io:format("~-19s ~14.1f ~10s ~10s~n", [
        Name, B, percent((B / ((A + C) / 2) - 1) * 100), percent((C / A - 1) * 100)
    ]).

turned(Run, Arms) when Run rem 2 =:= 0 -> lists:reverse(Arms);
turned(_Run, Arms) -> Arms.

median(Values) -> lists:nth((length(Values) + 1) div 2, lists:sort(Values)).

%% In thousands for each request.
instructions(Dir, Proto, Opts, N, Work) ->
    {Server, Port} = start(Dir, Proto, Opts),
    ok = Work(Port, min(N, max(?WARM_UP, N div 10))),
    Counts = filename:join(work_dir(), "perf." ++ os:getpid()),
    Perf = open_port({spawn_executable, os:find_executable("perf")}, [
        exit_status,
        {args, [
            "stat", "-x,", "-e", "instructions:u", "-o", Counts, "-p", peer:call(Server, os, getpid, [])
        ]}
    ]),
    {os_pid, Pid} = erlang:port_info(Perf, os_pid),
    ok = timer:sleep(300),
    ok = Work(Port, N),
    _ = os:cmd("kill -INT " ++ integer_to_list(Pid)),
    receive
        {Perf, {exit_status, _}} -> ok
    after 10000 -> error(perf)
    end,
    ok = peer:stop(Server),
    {ok, Text} = file:read_file(Counts),
    ok = file:delete(Counts),
    %% A line for each kind of core, of which one may have counted nothing.
    Counted = [
        binary_to_integer(Count)
     || Line <- binary:split(Text, ~"\n", [global]),
        [<<Digit, _/binary>> = Count, _, Event | _] <- [binary:split(Line, ~",", [global])],
        Digit >= $0,
        Digit =< $9,
        binary:match(Event, ~"instructions") =/= nomatch
    ],
    Counted =:= [] andalso
        begin
            io:format("perf cannot count the instructions here:~n~ts", [Text]),
            halt(2)
        end,
    lists:sum(Counted) / N / 1000.

%% ===========================================================================
%% Memory: {Name, Protocol, ListenerOpts, Open(Port)}, where Open returns a
%% function that closes the connection.
%% ===========================================================================

memory_cases() ->
    [
        {h1_idle, h1, #{}, h1_open(~"/", 3)},
        {h1_tls_idle, h2, #{}, fun h1_tls_open/1},
        {h1_waiting, h1, not_learned(), h1_open(~"/wait", 1)},
        {h1_half_a_body, h1, #{}, fun h1_half_a_body/1},
        {ws_idle, h1, not_learned(), fun ws_idle/1},
        {h2c_idle, h2c, #{}, h2_open(~"/", 3)},
        {h2c_8_waiting, h2c, #{}, h2_open(~"/wait", 8)},
        {h3_idle, h3, #{}, h3_open(~"/", 3)},
        {h3_8_waiting, h3, #{}, h3_open(~"/wait", 8)}
    ].

%% Without the heaps that a listener and a WebSocket session learn from what they
%% did before: in these cases they come out as one size or another by chance.
not_learned() ->
    #{handler_spawn => #{heap_floor => false}, ws => #{heap_floor => false}}.

%% As for a count, only a case of something new may be left out.
holds_more({Name, _, _, _} = Case, Arms, Runs) ->
    try
        compare_held(Case, Arms, Runs)
    catch
        error:{Arm, Reason} when Arm =:= base; Arm =:= this ->
            io:format("~-19s ~-6s FAILED: ~0tp~n", [Name, Arm, Reason]),
            case Arm =:= base andalso not has_case(Name, hd(Arms)) of
                true ->
                    false = compare_held(Case, tl(Arms), Runs),
                    io:format("~-19s not compared, the base cannot run it~n", [Name]),
                    false;
                false ->
                    halt(2)
            end
    end.

compare_held({Name, Proto, Opts, Open}, Arms, Runs) ->
    %% All at once, as most of it is waiting and no time is measured.
    Rows = side_by_side([
        {Arm, fun() -> held(Dir, Proto, Opts, Open) end}
     || _ <- lists:seq(1, Runs), {Arm, Dir} <- Arms
    ]),
    Held = [{Arm, lists:min([KB || {Of, KB} <- Rows, Of =:= Arm])} || {Arm, _} <- Arms],
    _ = [io:format("~-19s ~-6s ~8.2f KB~n", [Name, Arm, KB]) || {Arm, KB} <- Held],
    case Held of
        [{base, Base}, {this, This}] ->
            Change = (This - Base) / Base * 100,
            io:format("~-19s ~-6s ~8s~n", [Name, change, percent(Change)]),
            This > Base * (1 + ?MAX_MORE_HELD / 100) + ?MAX_KB_MORE;
        _ ->
            false
    end.

%% The KB a connection holds, once all are open and the server is done.
held(Dir, Proto, Opts, Open) ->
    {Server, Port} = start(Dir, Proto, Opts),
    %% What the first ones bring in, such as code, is not theirs.
    _ = [(Open(Port))() || _ <- lists:seq(1, 10)],
    ok = timer:sleep(300),
    Before = peer:call(Server, erlang, memory, [total]),
    Close = [Open(Port) || _ <- lists:seq(1, ?HELD_CONNS)],
    %% An HTTP/3 connection gives up its large heap after about a second.
    ok = timer:sleep(1500),
    After = peer:call(Server, erlang, memory, [total]),
    %% All still there, or what is measured is what they left behind.
    #{active_clients := ?HELD_CONNS} = peer:call(Server, roadrunner_listener, info, [cost]),
    _ = [Closed() || Closed <- Close],
    ok = peer:stop(Server),
    (After - Before) / ?HELD_CONNS / 1024.

h1_open(Path, N) ->
    Request = [~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\n\r\n"],
    fun(Port) ->
        Socket = tcp(Port),
        repeat(N, fun() ->
            ok = gen_tcp:send(Socket, Request),
            {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Socket, 0, 30000)
        end),
        fun() -> gen_tcp:close(Socket) end
    end.

h1_half_a_body(Port) ->
    Socket = tcp(Port),
    ok = gen_tcp:send(Socket, [
        ~"POST /upload HTTP/1.1\r\nhost: localhost\r\ncontent-length: 65536\r\n\r\n", x(32768)
    ]),
    fun() -> gen_tcp:close(Socket) end.

h1_tls_open(Port) ->
    {ok, Socket} = ssl:connect({127, 0, 0, 1}, Port, [
        binary, {active, false}, {verify, verify_none}, {alpn_advertised_protocols, [~"http/1.1"]}
    ]),
    repeat(3, fun() ->
        ok = ssl:send(Socket, ~"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n"),
        {ok, <<"HTTP/1.1 200", _/binary>>} = ssl:recv(Socket, 0, 30000)
    end),
    fun() -> ssl:close(Socket) end.

%% After some messages: what the upgrade left on the heap is a matter of chance.
ws_idle(Port) ->
    Socket = ws_open(Port),
    ok = ws_echoes(Socket, 40),
    fun() -> gen_tcp:close(Socket) end.

h2_open(Path, N) ->
    fun(Port) ->
        Socket = tcp(Port),
        {Blocks, _} = lists:mapfoldl(
            fun(One, Encoder) -> roadrunner_http2_hpack:encode(h2_get(One), Encoder) end,
            roadrunner_http2_hpack:new_encoder(0),
            many(N, Path)
        ),
        ok = gen_tcp:send(Socket, [
            ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
            h2_frame({settings, 0, []}),
            h2_frame({settings, 1, []}),
            [
                h2_frame({headers, 2 * I - 1, 5, undefined, Block})
             || {I, Block} <- lists:enumerate(Blocks)
            ]
        ]),
        ok = h2_heads(Socket, <<>>, N),
        fun() -> gen_tcp:close(Socket) end
    end.

%% Until N responses have begun.
h2_heads(_Socket, _Buffer, 0) ->
    ok;
h2_heads(Socket, Buffer, N) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, {headers, _, _, _, _}, Rest} ->
            h2_heads(Socket, Rest, N - 1);
        {ok, _, Rest} ->
            h2_heads(Socket, Rest, N);
        {more, _} ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 30000),
            h2_heads(Socket, <<Buffer/binary, Bytes/binary>>, N)
    end.

h3_open(Path, N) ->
    fun(Port) ->
        {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
        Ids = [element(2, roadrunner_quic_test_h3:open_request(Conn, h3_get(Path))) || _ <- many(N, Path)],
        ok = lists:foreach(
            fun(Id) ->
                receive
                    {quic_test_stream, Conn, Id, _, _} -> ok
                after 30000 -> error(timeout)
                end
            end,
            Ids
        ),
        fun() -> roadrunner_quic_test_h3:close(Conn) end
    end.

%% ===========================================================================
%% Turns: process switches of the server's node per request.
%% ===========================================================================

%% The switches are read while all is quiet, before and after, so none of the
%% load's are missed.
turns(Kind) ->
    {Server, Port} = start(project_dir(), h1, #{}),
    Clients = [
        spawn_link(fun() -> busy_client(Kind, Port, ?BUSY_CONNS div 4) end)
     || _ <- lists:seq(1, 4)
    ],
    PerConn = length(?GARBAGE) * ?EACH,
    ok = ask(Clients, ?WARM_UP),
    Before = switches(Server),
    ok = ask(Clients, PerConn),
    After = switches(Server),
    _ = [Client ! stop || Client <- Clients],
    ok = peer:stop(Server),
    Turns = (After - Before) / (?BUSY_CONNS * PerConn),
    io:format("~-10s ~.4f~n", [Kind, Turns]),
    Turns.

switches(Server) ->
    ok = timer:sleep(100),
    {Switches, _} = peer:call(Server, erlang, statistics, [context_switches]),
    Switches.

ask(Clients, PerConn) ->
    _ = [Client ! {ask, self(), PerConn} || Client <- Clients],
    lists:foreach(
        fun(Client) ->
            receive
                {answered, Client} -> ok
            after 120000 -> error(timeout)
            end
        end,
        Clients
    ).

busy_client(Kind, Port, Conns) ->
    {Open, Request, Answer} = busy_kind(Kind),
    Sockets = [Open(Port) || _ <- lists:seq(1, Conns)],
    ok = lists:foreach(fun(Socket) -> ok = inet:setopts(Socket, [{active, true}]) end, Sockets),
    Requests = list_to_tuple([
        Request(<<"/garbage/", (integer_to_binary(Words))/binary>>)
     || Words <- ?GARBAGE
    ]),
    busy_loop(Sockets, Requests, Answer).

%% How to connect, what to send for a path, and how its answer begins.
busy_kind(http1) ->
    Request = fun(Path) -> <<"GET ", Path/binary, " HTTP/1.1\r\nhost: localhost\r\n\r\n">> end,
    {fun tcp/1, Request, ~"HTTP/1.1 200"};
busy_kind(websocket) ->
    %% A final text frame; a mask of zeros leaves it as it is.
    Request = fun(Path) -> <<16#81, 1:1, (byte_size(Path)):7, 0:32, Path/binary>> end,
    {fun ws_open/1, Request, <<16#81, 5, "hello">>}.

busy_loop(Sockets, Requests, Answer) ->
    receive
        {ask, From, PerConn} ->
            ok = lists:foreach(fun(Socket) -> ok = ask_one(Socket, PerConn, Requests) end, Sockets),
            ok = keep_busy(maps:from_keys(Sockets, PerConn), Requests, Answer),
            From ! {answered, self()},
            busy_loop(Sockets, Requests, Answer);
        stop ->
            lists:foreach(fun gen_tcp:close/1, Sockets)
    end.

%% The garbage changes after every ?EACH requests of a connection.
ask_one(Socket, Left, Requests) ->
    gen_tcp:send(Socket, element((Left - 1) div ?EACH rem tuple_size(Requests) + 1, Requests)).

%% Each connection asks again as soon as it is answered, until it was as
%% often as `Left` says.
keep_busy(Left, _Requests, _Answer) when map_size(Left) =:= 0 ->
    ok;
keep_busy(Left, Requests, Answer) ->
    Size = byte_size(Answer),
    receive
        {tcp, Socket, <<Answer:Size/binary, _/binary>>} ->
            case Left of
                #{Socket := 1} ->
                    keep_busy(maps:remove(Socket, Left), Requests, Answer);
                #{Socket := N} ->
                    ok = ask_one(Socket, N - 1, Requests),
                    keep_busy(Left#{Socket := N - 1}, Requests, Answer)
            end
    after 30000 -> error(not_answered)
    end.

%% ===========================================================================
%% Server: a node of its own, on the code of the checkout in Dir.
%% ===========================================================================

start(Dir, Proto, Opts) ->
    %% The handler comes from this checkout: another one may not have it.
    Paths = lists:append([["-pa", Path] || Path <- ebins(Dir)]) ++ ["-pz", test_dir()],
    {ok, Server, _Node} = peer:start_link(#{
        name => peer:random_name(cost),
        connection => standard_io,
        wait_boot => 20000,
        args => ["+S", "1", "+sbwt", "none", "+sbwtdcpu", "none", "+sbwtdio", "none" | Paths]
    }),
    {ok, _} = peer:call(Server, application, ensure_all_started, [ssl]),
    {ok, _} = peer:call(Server, application, ensure_all_started, [roadrunner]),
    Routes = #{
        port => 0,
        max_clients => 100000,
        routes => [
            {~"/events", roadrunner_cost_loop_handler, undefined},
            {~"/wait", roadrunner_cost_loop_handler, undefined},
            {~"/*path", roadrunner_cost_handler, undefined}
        ]
    },
    Listener = maps:merge(maps:merge(Routes, protocol(Proto)), Opts),
    {ok, _} = peer:call(Server, roadrunner, start_listener, [cost, Listener]),
    {Server, peer:call(Server, roadrunner_listener, port, [cost])}.

protocol(h1) -> #{};
protocol(h2c) -> #{protocols => [http2]};
protocol(h2) -> #{protocols => [http1, http2], tls => tls()};
protocol(h3) -> #{protocols => [http3], tls => tls()}.

tls() ->
    Dir = work_dir(),
    [{certfile, filename:join(Dir, "cert.pem")}, {keyfile, filename:join(Dir, "key.pem")}].

static() ->
    #{routes => [{~"/files/*path", roadrunner_static, #{dir => list_to_binary(docroot())}}]}.

grpc() ->
    Unary = #{function => unary, kind => unary, input => bytes, output => bytes},
    Stream = Unary#{function := stream, kind := server_stream},
    Service = #{
        name => ~"cost.Echo",
        module => roadrunner_cost_handler,
        rpcs => #{~"Unary" => Unary, ~"Stream" => Stream}
    },
    #{body_buffering => manual, routes => roadrunner_grpc:routes(#{services => [Service]})}.

%% ===========================================================================
%% Client: one connection, a request at a time unless the case says otherwise,
%% so the same build does nearly the same work on every run.
%% ===========================================================================

h1_gets(Path, Depth) -> h1_gets(Path, Depth, ~"").

h1_gets(Path, Depth, Fields) ->
    Request = [~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\n", Fields, ~"\r\n"],
    fun(Port, N) -> h1_batches(Port, N div Depth, Depth, Request) end.

static_gets(N, Depth) ->
    Path = [~"/files/", lists:duplicate(Depth, ~"d/"), ~"f.txt"],
    fun(Port) -> (h1_gets(Path, 1))(Port, N) end.

h1_bodies(N, Size) ->
    Head = [
        ~"POST /upload HTTP/1.1\r\nhost: localhost\r\ncontent-length: ", integer_to_binary(Size)
    ],
    fun(Port) -> h1_batches(Port, N, 1, [Head, ~"\r\n\r\n", x(Size)]) end.

h1_pipelined(Batches, Depth) ->
    fun(Port) -> (h1_gets(~"/", Depth))(Port, Batches * Depth) end.

h1_fields(N, Count) ->
    fun(Port) -> (h1_gets(~"/", 1, [field(I) || I <- lists:seq(1, Count)]))(Port, N) end.

field(I) -> [~"x-field-", integer_to_binary(I), ~": ", x(40), ~"\r\n"].

h1_batches(Port, Batches, Depth, Request) ->
    One = iolist_to_binary(Request),
    Batch = binary:copy(One, Depth),
    Socket = tcp(Port),
    ok = gen_tcp:send(Socket, One),
    Size = response_size(Socket, <<>>),
    repeat(Batches, fun() ->
        ok = gen_tcp:send(Socket, Batch),
        {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Socket, Size * Depth, 30000)
    end),
    gen_tcp:close(Socket).

%% Read one response and return its size, which every later one has too.
response_size(Socket, Read) ->
    {ok, Bytes} = gen_tcp:recv(Socket, 0, 30000),
    Buffer = <<Read/binary, Bytes/binary>>,
    case binary:split(Buffer, ~"\r\n\r\n") of
        [<<"HTTP/1.1 200", _/binary>> = Head, Body] ->
            {match, [Length]} = re:run(Head, "content-length: *([0-9]+)", [
                caseless, {capture, [1], list}
            ]),
            case list_to_integer(Length) - byte_size(Body) of
                0 -> ok;
                Left -> {ok, _} = gen_tcp:recv(Socket, Left, 30000)
            end,
            byte_size(Head) + 4 + list_to_integer(Length);
        [_Partial] ->
            response_size(Socket, Buffer)
    end.

%% N requests with a target of Target bytes and Fields fields of 80, all of it
%% in one go, then a last field that comes a byte at a time.
h1_long_head(N, Target, Fields) ->
    Start = iolist_to_binary([
        [~"GET /", x(Target), ~" HTTP/1.1\r\nhost: localhost\r\n"],
        [[~"x-", integer_to_binary(100 + I), ~": ", x(80), ~"\r\n"] || I <- lists:seq(1, Fields)],
        ~"x-last: "
    ]),
    fun(Port) ->
        Socket = tcp(Port),
        repeat(N, fun() ->
            ok = gen_tcp:send(Socket, Start),
            repeat(1000, fun() ->
                ok = pause(100),
                ok = gen_tcp:send(Socket, ~"x")
            end),
            ok = gen_tcp:send(Socket, ~"\r\n\r\n"),
            response_size(Socket, <<>>)
        end),
        gen_tcp:close(Socket)
    end.

%% Request heads of Pieces fields, each field sent on its own.
h1_dripped(N, Pieces) ->
    fun(Port) ->
        Socket = tcp(Port),
        repeat(N, fun() ->
            ok = gen_tcp:send(Socket, ~"GET / HTTP/1.1\r\nhost: localhost\r\n"),
            [
                begin
                    ok = pause(100),
                    ok = gen_tcp:send(Socket, field(I))
                end
             || I <- lists:seq(1, Pieces)
            ],
            ok = gen_tcp:send(Socket, ~"\r\n"),
            _ = response_size(Socket, <<>>)
        end),
        gen_tcp:close(Socket)
    end.

%% Wait Us microseconds: `timer:sleep/1` cannot wait less than 1 ms.
pause(Us) ->
    pause_until(erlang:monotonic_time(microsecond) + Us).

pause_until(End) ->
    case erlang:monotonic_time(microsecond) >= End of
        true -> ok;
        false -> pause_until(End)
    end.

h1_close(Port, N) ->
    repeat(N, fun() ->
        Socket = tcp(Port),
        ok = gen_tcp:send(
            Socket, ~"GET / HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
        ),
        _ = response_size(Socket, <<>>),
        {error, closed} = gen_tcp:recv(Socket, 0, 30000),
        gen_tcp:close(Socket)
    end).

h1_tls_gets(Port, N) ->
    {ok, Socket} = ssl:connect({127, 0, 0, 1}, Port, [
        binary,
        {active, false},
        {nodelay, true},
        {verify, verify_none},
        {alpn_advertised_protocols, [~"http/1.1"]}
    ]),
    Request = ~"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n",
    ok = ssl:send(Socket, Request),
    {ok, <<"HTTP/1.1 200", _/binary>> = First} = ssl:recv(Socket, 0, 30000),
    repeat(N, fun() ->
        ok = ssl:send(Socket, Request),
        {ok, <<"HTTP/1.1 200", _/binary>>} = ssl:recv(Socket, byte_size(First), 30000)
    end),
    ssl:close(Socket).

ws_open(Port) ->
    Socket = tcp(Port),
    ok = gen_tcp:send(Socket, [
        ~"GET /ws HTTP/1.1\r\nhost: localhost\r\nupgrade: websocket\r\n",
        ~"connection: upgrade\r\nsec-websocket-version: 13\r\n",
        ~"sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Socket, 0, 30000),
    Socket.

ws_echo(Port, N) ->
    Socket = ws_open(Port),
    ok = ws_echoes(Socket, N),
    gen_tcp:close(Socket).

ws_echoes(Socket, N) ->
    %% A final text frame of 64 bytes; a mask of zeros leaves it as it is.
    Frame = <<16#81, 1:1, 64:7, 0:32, (x(64))/binary>>,
    repeat(N, fun() ->
        ok = gen_tcp:send(Socket, Frame),
        {ok, <<16#81, 2, "64">>} = gen_tcp:recv(Socket, 4, 30000)
    end).

h2_bodies(N, Size) ->
    fun(Port) -> (requests(h2c, ~"POST", ~"/upload", [], x(Size)))(Port, N) end.

requests(Proto, Method, Path, Headers, Body) ->
    fun(Port, N) ->
        {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Proto),
        Last = fold(N, Conn, fun(Conn0) ->
            {ok, 200, Fields, Answer, Conn1} =
                roadrunner_bench_client:request(Conn0, Method, Path, Headers, Body),
            ok = answered(Path, Body, Fields, Answer),
            Conn1
        end),
        roadrunner_bench_client:close(Last)
    end.

%% An error can come with status 200 too, and would be counted as the request.
answered(~"/upload", Body, _Fields, Answer) ->
    true = Answer =:= integer_to_binary(byte_size(Body)),
    ok;
answered(<<"/cost.Echo/", _/binary>>, _Body, Fields, _Answer) ->
    {_, ~"0"} = lists:keyfind(~"grpc-status", 1, Fields),
    ok;
answered(_Path, _Body, _Fields, _Answer) ->
    ok.

%% 32 requests at once.
h2_streams(Port, N) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, h2c),
    Last = fold(N div 32, Conn, fun(Conn0) ->
        {ok, Conn1} = roadrunner_bench_client:request_many(Conn0, 32),
        Conn1
    end),
    roadrunner_bench_client:close(Last).

h2_large(N, AtOnce) ->
    fun(Port) -> (h2_mix(65535, each_frame, many(AtOnce, ~"/large")))(Port, N) end.

many(N, Path) -> lists:duplicate(N, Path).

pages(Path) -> lists:append(many(3, [Path | many(9, ~"/")])).

%% Requests that are answered in chunks, after which the server closes.
h1_streams(Path) ->
    Request = [~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\n\r\n"],
    fun(Port, N) ->
        repeat(N, fun() ->
            Socket = tcp(Port),
            ok = gen_tcp:send(Socket, Request),
            <<"HTTP/1.1 200", _/binary>> = Answer = until_last_chunk(Socket, <<>>),
            true = byte_size(Answer) > roadrunner_cost_handler:size(Path),
            gen_tcp:close(Socket)
        end)
    end.

until_last_chunk(Socket, Read) ->
    {ok, Bytes} = gen_tcp:recv(Socket, 0, 30000),
    All = <<Read/binary, Bytes/binary>>,
    case byte_size(All) >= 5 andalso binary:part(All, byte_size(All), -5) of
        ~"0\r\n\r\n" -> All;
        _ -> until_last_chunk(Socket, All)
    end.

%% N requests over HTTP/2, all of `Paths` at once and again when they are
%% answered. The client's windows are `Window` bytes for a stream and 65535 for
%% the connection, and `Credit` says when it gives back what it read.
h2_mix(Window, Credit, Paths) ->
    {Blocks, _} = lists:mapfoldl(
        fun(Path, Encoder) ->
            roadrunner_http2_hpack:encode(h2_get(Path), Encoder)
        end,
        roadrunner_http2_hpack:new_encoder(0),
        Paths
    ),
    Round = length(Paths),
    Sizes = [roadrunner_cost_handler:size(Path) || Path <- Paths],
    fun(Port, N) ->
        Socket = tcp(Port),
        ok = gen_tcp:send(Socket, [
            ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
            h2_frame({settings, 0, [{4, Window}]}),
            h2_frame({settings, 1, []})
        ]),
        Conn = #{socket => Socket, window => Window, credit => Credit, buffer => <<>>, read => 0},
        _ = fold(max(1, N div Round), {1, Conn}, fun({Id, Conn0}) ->
            Ids = lists:seq(Id, Id + 2 * (Round - 1), 2),
            ok = gen_tcp:send(Socket, [
                h2_frame({headers, Stream, 5, undefined, Block})
             || {Stream, Block} <- lists:zip(Ids, Blocks)
            ]),
            {Id + 2 * Round, h2_answers(#{Stream => {0, Size} || {Stream, Size} <- lists:zip(Ids, Sizes)}, Conn0)}
        end),
        gen_tcp:close(Socket)
    end.

%% Reads until every stream of `Open` has ended. The map holds what each has
%% read and not given back, and what is still to come of its answer.
h2_answers(Open, Conn) when map_size(Open) =:= 0 -> Conn;
h2_answers(Open, #{socket := Socket, buffer := Buffer} = Conn) ->
    case roadrunner_http2_frame:parse(Buffer, 16384) of
        {ok, {data, Id, Flags, _Data, Size}, Rest} ->
            #{Id := {Read, Left}} = Open,
            Conn1 = h2_credit(0, Size, Conn#{buffer := Rest}),
            case Flags band 1 of
                %% Shorter or longer than the answer to its path is another one.
                1 when Size =:= Left ->
                    h2_answers(maps:remove(Id, Open), Conn1);
                0 ->
                    Unread = h2_given(Id, Read + Size, Conn1),
                    h2_answers(Open#{Id := {Unread, Left - Size}}, Conn1)
            end;
        {ok, {headers, _Id, Flags, _, _}, Rest} when Flags band 1 =:= 0 ->
            h2_answers(Open, Conn#{buffer := Rest});
        {ok, Frame, Rest} when
            element(1, Frame) =:= settings; element(1, Frame) =:= window_update
        ->
            h2_answers(Open, Conn#{buffer := Rest});
        {more, _} ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 30000),
            h2_answers(Open, Conn#{buffer := <<Buffer/binary, Bytes/binary>>})
    end.

h2_credit(0, Size, #{read := Read, window := Window} = Conn) ->
    Conn#{read := h2_given(0, Read + Size, Conn#{window := max(Window, 65535)})}.

%% Gives back `Read` bytes if the client does so now, and returns what is left.
h2_given(_Id, 0, _Conn) ->
    0;
h2_given(Id, Read, #{socket := Socket, credit := Credit, window := Window}) ->
    Due =
        case Credit of
            each_frame -> 1;
            half -> Window div 2;
            used_up -> Window
        end,
    case Read >= Due of
        true ->
            ok = gen_tcp:send(Socket, h2_frame({window_update, Id, Read})),
            0;
        false ->
            Read
    end.

h2_get(Path) -> request_fields(~"http", Path).

h3_get(Path) -> request_fields(~"https", Path).

request_fields(Scheme, Path) ->
    [
        {~":method", ~"GET"},
        {~":scheme", Scheme},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ].

h2_frame(Frame) -> roadrunner_http2_frame:encode(Frame).

%% The same over HTTP/3, where the test client gives its credit.
h3_mix(Paths) ->
    Round = length(Paths),
    fun(Port, N) ->
        {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
        repeat(max(1, N div Round), fun() ->
            Ids = [
                begin
                    {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, h3_get(Path)),
                    Id
                end
             || Path <- Paths
            ],
            [
                begin
                    {200, _, Answer} = roadrunner_quic_test_h3:collect(Conn, Id),
                    true = byte_size(Answer) =:= roadrunner_cost_handler:size(Path)
                end
             || {Id, Path} <- lists:zip(Ids, Paths)
            ]
        end),
        roadrunner_quic_test_h3:close(Conn)
    end.

tcp(Port) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [
        binary, {active, false}, {nodelay, true}
    ]),
    Socket.

x(Size) -> binary:copy(~"x", Size).

%% N uploads of one chunk of Size bytes each.
h1_chunked(N, Size) ->
    Head = ~"POST /upload HTTP/1.1\r\nhost: localhost\r\ntransfer-encoding: chunked\r\n\r\n",
    Body = [integer_to_binary(Size, 16), ~"\r\n", x(Size), ~"\r\n0\r\n\r\n"],
    fun(Port) -> h1_batches(Port, N, 1, [Head, Body]) end.

%% N WebSocket text frames of Size bytes each, unmasked in effect by a mask of
%% zeros. They go out 4000 bytes at a time, a moment apart, so the server reads
%% a large frame in many pieces.
ws_frames(N, Size) ->
    Length =
        case Size of
            _ when Size < 65536 -> <<126:7, Size:16>>;
            _ -> <<127:7, Size:64>>
        end,
    Frame = <<16#81, 1:1, Length/bitstring, 0:32, (x(Size))/binary>>,
    Answer = integer_to_binary(Size),
    AnswerSize = byte_size(Answer),
    fun(Port) ->
        Socket = ws_open(Port),
        repeat(N, fun() ->
            ok = send_pieces(Socket, Frame, 4000),
            {ok, <<16#81, AnswerSize, Answer/binary>>} =
                gen_tcp:recv(Socket, 2 + AnswerSize, 30000)
        end),
        gen_tcp:close(Socket)
    end.

send_pieces(Socket, Bytes, Size) when byte_size(Bytes) > Size ->
    <<Piece:Size/binary, Rest/binary>> = Bytes,
    ok = gen_tcp:send(Socket, Piece),
    ok = pause(400),
    send_pieces(Socket, Rest, Size);
send_pieces(Socket, Bytes, _Size) ->
    gen_tcp:send(Socket, Bytes).

%% N uploads of one DATA frame each: Held bytes of it at once, then 5000 more
%% in STREAM frames of one byte, 100 to a packet and a moment apart.
h3_frames(N, Held) ->
    Fields = [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", ~"/upload"}
    ],
    HeadersSize = iolist_size(
        roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(Fields))
    ),
    Size = Held + 5000,
    Frame = iolist_to_binary(roadrunner_quic_h3_frame:encode_data(x(Size))),
    <<Start:(byte_size(Frame) - 5000)/binary, _Rest/binary>> = Frame,
    Offset = HeadersSize + byte_size(Start),
    fun(Port) ->
        {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
        repeat(N, fun() ->
            {ok, Id} = roadrunner_quic_test_h3:open_request(Conn, Fields, false),
            ok = roadrunner_quic_test_conn:send(Conn, Id, Start, false),
            [
                begin
                    ok = roadrunner_quic_test_conn:send_frames(Conn, [
                        {stream, Id, Offset + I, ~"x", I =:= 4999}
                     || I <- lists:seq(First, First + 99)
                    ]),
                    ok = pause(600)
                end
             || First <- lists:seq(0, 4900, 100)
            ],
            Answer = integer_to_binary(Size),
            {200, _, Answer} = roadrunner_quic_test_h3:collect(Conn, Id)
        end),
        roadrunner_quic_test_h3:close(Conn)
    end.

%% N entries for the server's table of header fields (RFC 9204 §4.3.3), each a
%% Huffman-coded name of NameSize bytes and a value of 1000, which comes in
%% STREAM frames of one byte, 100 to a packet and a moment apart.
h3_inserts(N, NameSize) ->
    Name = iolist_to_binary(
        roadrunner_http2_hpack_huffman:encode(binary:copy(~"a", NameSize))
    ),
    Insert = iolist_to_binary([
        %% 01 for a literal name, H for its coding, the length in 5 bits.
        roadrunner_http2_hpack:encode_integer(5, 2#01100000, byte_size(Name)),
        Name,
        roadrunner_http2_hpack:encode_integer(7, 0, 1000)
    ]),
    %% The stream's type, then the table's capacity, 4096.
    Open = <<2, 16#3F, 16#E1, 16#1F>>,
    fun(Port) ->
        {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
        Id = roadrunner_quic_test_conn:open_uni(Conn),
        ok = roadrunner_quic_test_conn:send(Conn, Id, Open, false),
        _ = fold(N, byte_size(Open) + byte_size(Insert), fun(Offset) ->
            ok = roadrunner_quic_test_conn:send(Conn, Id, Insert, false),
            ok = single_bytes(Conn, Id, Offset, 1000),
            Offset + 1000 + byte_size(Insert)
        end),
        {200, _, _} = roadrunner_quic_test_h3:get(Conn, ~"/"),
        roadrunner_quic_test_h3:close(Conn)
    end.

%% `Count` bytes of a stream from `Offset` on, each in a STREAM frame.
single_bytes(Conn, Id, Offset, Count) ->
    lists:foreach(
        fun(First) ->
            ok = roadrunner_quic_test_conn:send_frames(Conn, [
                {stream, Id, First + I, ~"x", false}
             || I <- lists:seq(0, 99)
            ]),
            ok = pause(600)
        end,
        lists:seq(Offset, Offset + Count - 1, 100)
    ).

%% N connections that each send the first bytes of a ClientHello, Held of them
%% in packets of 1000 and then 8000 more as CRYPTO frames of one byte, 120 to a
%% packet, and never finish it. Nothing answers, so the packets are spaced out
%% and the last ones given time.
quic_hellos(N, Held) ->
    Hello = <<1, 60000:24, (x(Held + 8000 - 4))/binary>>,
    Start = [
        [{crypto, Offset, binary:part(Hello, Offset, 1000)}]
     || Offset <- lists:seq(0, Held - 1, 1000)
    ],
    Rest = [
        [{crypto, Offset + I, ~"x"} || I <- lists:seq(0, 119), Offset + I < Held + 8000]
     || Offset <- lists:seq(Held, Held + 7999, 120)
    ],
    Packets = lists:enumerate(0, Start ++ Rest),
    fun(Port) ->
        {ok, Socket} = gen_udp:open(0, [binary]),
        repeat(N, fun() ->
            Dcid = crypto:strong_rand_bytes(8),
            Scid = crypto:strong_rand_bytes(8),
            Keys = roadrunner_quic_keys:initial_client(Dcid),
            [
                begin
                    Packet = roadrunner_quic_test_client:seal(
                        initial, Pn, Keys, Frames, Dcid, Scid
                    ),
                    ok = gen_udp:send(Socket, {127, 0, 0, 1}, Port, Packet),
                    ok = pause(500)
                end
             || {Pn, Frames} <- Packets
            ]
        end),
        timer:sleep(100),
        gen_udp:close(Socket)
    end.

repeat(0, _Fun) ->
    ok;
repeat(N, Fun) ->
    _ = Fun(),
    repeat(N - 1, Fun).

fold(0, Acc, _Fun) -> Acc;
fold(N, Acc, Fun) -> fold(N - 1, Fun(Acc), Fun).

%% ===========================================================================
%% Set-up
%% ===========================================================================

setup() ->
    case ebins(project_dir()) of
        [] ->
            io:format("no build found; run 'rebar3 as test compile' first~n"),
            halt(2);
        Ebins ->
            ok = code:add_pathsz([test_dir() | Ebins])
    end,
    {ok, _} = application:ensure_all_started(ssl),
    ok = write_files(static_dir(16)),
    ok = make_cert(tls()).

%% The files under test, one at every depth.
write_files(Deepest) ->
    ok = filelib:ensure_path(Deepest),
    lists:foreach(
        fun(Depth) -> ok = file:write_file(filename:join(static_dir(Depth), "f.txt"), x(2048)) end,
        lists:seq(0, 16)
    ).

static_dir(Depth) -> filename:join([docroot() | lists:duplicate(Depth, "d")]).

make_cert([{certfile, Cert}, {keyfile, Key}]) ->
    _ = [
        os:cmd(
            "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 "
            "-subj /CN=localhost -keyout '" ++ Key ++ "' -out '" ++ Cert ++ "'"
        )
     || not filelib:is_regular(Cert)
    ],
    true = filelib:is_regular(Cert),
    ok.

ebins(Dir) ->
    filelib:wildcard(filename:join([Dir, "_build", "test", "lib", "*", "ebin"])).

test_dir() ->
    filename:join([project_dir(), "_build", "test", "lib", "roadrunner", "test"]).

docroot() -> filename:join(work_dir(), "files").

%% Of this run alone: another one beside it writes a certificate too.
work_dir() -> filename:join([project_dir(), "_build", "cost", os:getpid()]).

project_dir() ->
    filename:dirname(filename:dirname(filename:absname(escript:script_name()))).
