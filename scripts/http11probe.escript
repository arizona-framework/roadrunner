#!/usr/bin/env escript
%%% Http11Probe HTTP/1.1 conformance harness.
%%%
%%% Http11Probe (https://www.http-probe.com) sends malformed and ambiguous
%%% HTTP/1.1 requests and checks each answer against RFC 9110 and RFC 9112.
%%% This script fetches it at a fixed commit, builds it, starts a listener as
%%% Roadrunner's entry there has it (`src/Servers/RoadrunnerServer`, with the
%%% entry's own handler) and runs every case.
%%%
%%% Each case has to pass, but for those in `test/http11probe/known.eterm`,
%%% where each stands with its verdict and the reason. A case with another
%%% verdict runs once more, as a slow machine alone can make one fail. If it
%%% differs again, the script fails: also when it is better, so that the list
%%% never names what is fixed.
%%%
%%% Requires git and Docker, for the .NET SDK. What is fetched and built stays
%%% in `_build/http11probe`, so a second run needs no network.
%%%
%%% Usage:
%%%   rebar3 as test compile
%%%   ./scripts/http11probe.escript
%%%
%%% Exit 0: each case as expected, 1: at least one is not, 2: it did not run,
%%% as when GitHub, Docker's registry or NuGet cannot be reached, and so says
%%% nothing about Roadrunner.

-mode(compile).

-define(REPOSITORY, "https://github.com/http-arena/Http11Probe").
%% On its branch `main`; it has no releases. Renovate raises it
%% (`.github/renovate.json`).
-define(COMMIT, "3aec4fa002941f09ef474753d9300f7717a5a8a5").
%% The one file of that repository which runs outside a container, in this
%% script's own node. When it changes, somebody has to read it first.
-define(HANDLER, "src/Servers/RoadrunnerServer/src/roadrunner_probe_handler.erl").
-define(HANDLER_SHA256, "2e5a4173399b21b5dda9f7bd1fff22f63379ad30d757f971648c25080829b2c5").
%% Raised by hand, as the images of the other scripts.
-define(DOTNET,
    "mcr.microsoft.com/dotnet/sdk:10.0@sha256:20ea3ff66cb468380b277c332b64cf816a385e44179a11f43fbd9385de4b0f60"
).
-define(LISTENER, http11probe_listener).
%% How often what needs the network is tried, and how long to wait in between.
-define(TRIES, 4).
-define(PAUSE, 10_000).

main([]) ->
    ProjectDir = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    ok = setup_code_paths(ProjectDir),
    Dir = filename:join([ProjectDir, "_build", "http11probe", ?COMMIT]),
    ok = fetch(Dir),
    ok = build(Dir),
    Port = start_listener(Dir),
    {ok, Known} = file:consult(filename:join([ProjectDir, "test", "http11probe", "known.eterm"])),
    Expected = #{Id => Verdict || {Id, Verdict, _Reason} <- Known},
    Results = probe(Dir, Port, []),
    Verdicts = retry(Dir, Port, Results, Expected),
    ok = roadrunner:stop_listener(?LISTENER),
    report(Verdicts, Expected);
main(_Args) ->
    io:format("usage: http11probe.escript~n"),
    halt(2).

setup_code_paths(ProjectDir) ->
    Lib = filename:join([ProjectDir, "_build", "test", "lib"]),
    ok = code:add_pathsa(filelib:wildcard(filename:join([Lib, "*", "ebin"]))),
    case code:which(roadrunner) of
        non_existing -> stop("Roadrunner is not built, run 'rebar3 as test compile'", []);
        _Path -> ok
    end.

%% Into a folder of another name first, so that one that stopped halfway is not
%% taken for a whole one. The same in `build/1`.
fetch(Dir) ->
    Source = filename:join(Dir, "source"),
    case filelib:is_dir(Source) of
        true ->
            ok;
        false ->
            New = new_folder(Source),
            _ = run("git", ["init", "--quiet", New]),
            _ = download("Http11Probe from GitHub", "git", [
                "-C",
                New,
                "-c",
                "http.lowSpeedLimit=1000",
                "-c",
                "http.lowSpeedTime=30",
                "fetch",
                "--quiet",
                "--depth",
                "1",
                ?REPOSITORY,
                ?COMMIT
            ]),
            _ = run("git", ["-C", New, "checkout", "--quiet", "FETCH_HEAD"]),
            ok = file:rename(New, Source)
    end.

%% The build fetches a NuGet package.
build(Dir) ->
    Cli = filename:join(Dir, "cli"),
    ok = pull(),
    case filelib:is_dir(Cli) of
        true ->
            ok;
        false ->
            io:format("building Http11Probe ~s~n", [?COMMIT]),
            New = new_folder(Cli),
            Mounts = [filename:join(Dir, "source") ++ ":/source", New ++ ":/cli"],
            Args = ["publish", "/source/src/Http11Probe.Cli", "-c", "Release", "-o", "/cli"],
            _ = download("the build of Http11Probe", "docker", dotnet(Mounts, [], Args)),
            ok = file:rename(New, Cli)
    end.

pull() ->
    Script = filename:absname("pull_image.sh", filename:dirname(filename:absname(escript:script_name()))),
    case try_run(Script, [?DOTNET]) of
        {ok, _} -> ok;
        {error, Output} -> stop("could not get the .NET SDK's image:~n~ts", [Output])
    end.

new_folder(Path) ->
    New = Path ++ ".new",
    _ = file:del_dir_r(New),
    ok = filelib:ensure_path(New),
    New.

%% The listener of the entry's `roadrunner_probe_app`, on a free port.
start_listener(Dir) ->
    Module = load_handler(Dir),
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner:start_listener(?LISTENER, #{
        port => 0,
        routes => Module:routes(),
        middlewares => [roadrunner_etag]
    }),
    roadrunner_listener:port(?LISTENER).

%% Read after the build, which could write to it, and compiled from a copy that
%% no container sees.
load_handler(Dir) ->
    {ok, Text} = file:read_file(filename:join([Dir, "source", ?HANDLER])),
    case binary_to_list(binary:encode_hex(crypto:hash(sha256, Text), lowercase)) of
        ?HANDLER_SHA256 ->
            Copy = filename:join([Dir, "handler", filename:basename(?HANDLER)]),
            ok = filelib:ensure_dir(Copy),
            ok = file:write_file(Copy, Text),
            {ok, Module, Beam} = compile:file(Copy, [binary, report]),
            {module, Module} = code:load_binary(Module, Copy, Beam),
            Module;
        Sum ->
            stop(
                "~s changed in Http11Probe. It runs outside a container, so read it first:~n"
                "  ~s/blob/~s/~s~n"
                "Then set HANDLER_SHA256 in this script to~n  ~s",
                [filename:basename(?HANDLER), ?REPOSITORY, ?COMMIT, ?HANDLER, Sum]
            )
    end.

%% Runs the cases `Ids`, all if there are none, and gives each one's result.
probe(Dir, Port, Ids) ->
    Out = filename:join(Dir, "out"),
    Results = filename:join(Out, "results.json"),
    ok = filelib:ensure_path(Out),
    _ = file:delete(Results),
    Mounts = [filename:join(Dir, "cli") ++ ":/cli:ro", Out ++ ":/out"],
    Args = ["/cli/Http11Probe.Cli.dll", "--host", "localhost", "--port", integer_to_list(Port)],
    Tests = lists:append([["--test", binary_to_list(Id)] || Id <- Ids]),
    Output = run(
        "docker",
        dotnet(Mounts, ["--network", "host"], Args ++ ["--output", "/out/results.json" | Tests])
    ),
    case file:read_file(Results) of
        {ok, Json} ->
            #{~"results" := All} = json:decode(Json),
            #{Id => Result || #{~"id" := Id} = Result <- All};
        {error, enoent} ->
            stop("Http11Probe wrote no results:~n~ts", [Output])
    end.

retry(Dir, Port, Results, Expected) ->
    case unexpected(Results, Expected) of
        [] ->
            Results;
        Ids ->
            ok = timer:sleep(1000),
            io:format("once more: ~s~n", [lists:join(", ", Ids)]),
            %% The others are in there too, as skipped.
            maps:merge(Results, maps:with(Ids, probe(Dir, Port, Ids)))
    end.

unexpected(Results, Expected) ->
    lists:sort([Id || Id := Result <- Results, verdict(Result) =/= expected(Id, Expected)]).

expected(Id, Expected) ->
    maps:get(Id, Expected, pass).

verdict(#{~"verdict" := ~"Pass"}) -> pass;
verdict(#{~"verdict" := ~"Warn"}) -> warn;
verdict(#{~"verdict" := ~"Fail"}) -> fail;
verdict(#{~"verdict" := Other}) -> Other.

report(Results, Expected) ->
    ok = check_baseline(Results),
    Unexpected = unexpected(Results, Expected),
    Unknown = lists:sort(maps:keys(maps:without(maps:keys(Results), Expected))),
    _ = [print(maps:get(Id, Results), expected(Id, Expected)) || Id <- Unexpected],
    _ = [io:format("~s is in known.eterm, but Http11Probe has no such case~n", [Id]) || Id <- Unknown],
    Verdicts = [verdict(Result) || _Id := Result <- Results],
    Count = fun(Verdict) -> length([V || V <- Verdicts, V =:= Verdict]) end,
    io:format("~B cases: ~B pass, ~B warn, ~B fail; ~B not as expected~n", [
        length(Verdicts), Count(pass), Count(warn), Count(fail), length(Unexpected ++ Unknown)
    ]),
    case Unexpected ++ Unknown of
        [] ->
            halt(0);
        _ ->
            io:format("test/http11probe/known.eterm lists what does not pass; CONTRIBUTING.md says when to change it~n"),
            halt(1)
    end.

%% An answer to a plain request says that the listener was there at all.
check_baseline(#{~"COMP-BASELINE" := #{~"verdict" := ~"Pass"}}) -> ok;
check_baseline(_Results) -> stop("no good answer to a plain GET, so the other cases say nothing", []).

print(#{~"id" := Id, ~"description" := Description} = Result, Expected) ->
    io:format("~n~ts: ~p, expected ~p~n  ~ts~n  wanted: ~ts~n  request:~n~ts  answer:~n~ts~n", [
        Id,
        verdict(Result),
        Expected,
        Description,
        maps:get(~"expected", Result, ~""),
        message(maps:get(~"rawRequest", Result, ~"none")),
        message(maps:get(~"rawResponse", Result, ~"none"))
    ]).

%% One line each, with its CR and what else cannot be seen as an escape.
message(null) ->
    message(~"none");
message(Text) ->
    Lines = string:split(Text, "\n", all),
    [["    ", [visible(Char) || Char <- unicode:characters_to_list(Line)], "\n"] || Line <- Lines].

visible($\r) -> "\\r";
visible($\t) -> "\\t";
visible(Char) when Char < 32; Char =:= 127 -> io_lib:format("\\x~2.16.0B", [Char]);
visible(Char) -> Char.

%% The arguments for `docker` to run `dotnet`: as the user who runs this script,
%% so that `_build` stays theirs, and with only the folders it needs.
dotnet(Mounts, Options, Args) ->
    User = string:trim(run("id", ["-u"])) ++ ":" ++ string:trim(run("id", ["-g"])),
    ["run", "--rm", "--user", User, "--cap-drop", "ALL", "--security-opt", "no-new-privileges"] ++
        ["--env", "HOME=/tmp", "--env", "DOTNET_CLI_TELEMETRY_OPTOUT=1", "--env", "DOTNET_NOLOGO=1"] ++
        lists:append([["--volume", Mount] || Mount <- Mounts]) ++
        Options ++ [?DOTNET, "dotnet" | Args].

%% What needs the network, tried a few times.
download(What, Program, Args) ->
    download(What, Program, Args, ?TRIES).

download(What, Program, Args, Left) ->
    case try_run(Program, Args) of
        {ok, Output} ->
            Output;
        {error, Output} when Left > 1 ->
            io:format("could not get ~s, trying again:~n~ts~n", [What, Output]),
            ok = timer:sleep(?PAUSE),
            download(What, Program, Args, Left - 1);
        {error, Output} ->
            stop("could not get ~s, tried ~B times:~n~ts", [What, ?TRIES, Output])
    end.

run(Program, Args) ->
    case try_run(Program, Args) of
        {ok, Output} -> Output;
        {error, Output} -> stop("~s failed:~n~ts", [Program, Output])
    end.

try_run(Program, Args) ->
    case os:find_executable(Program) of
        false ->
            stop("~s is not installed", [Program]);
        Path ->
            Port = open_port({spawn_executable, Path}, [
                {args, Args}, binary, exit_status, stderr_to_stdout, hide
            ]),
            output(Port, [])
    end.

output(Port, Acc) ->
    receive
        {Port, {data, Data}} -> output(Port, [Acc | Data]);
        {Port, {exit_status, 0}} -> {ok, unicode:characters_to_list(iolist_to_binary(Acc))};
        {Port, {exit_status, _}} -> {error, iolist_to_binary(Acc)}
    end.

stop(Format, Args) ->
    io:format(standard_error, "error: " ++ Format ++ "~n", Args),
    io:format(standard_error, "Http11Probe did not run, which says nothing about Roadrunner's answers.~n", []),
    halt(2).
