#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noshell
%%
%% Which lines did no test reach? `make cover` runs this after the coverage
%% gate, on what `make eunit ct` left in _build/test/cover:
%%
%%   ./scripts/missed_lines.escript
%%
%% Prints the coverage in one line and below it each missed line, with its
%% source. On GitHub it also marks each on its file and line, and writes both
%% to the page of the run. It always exits with 0: the gate decides.
-mode(compile).

%% The most lines on the page of a run. Without some tests it is thousands.
-define(MOST, 100).

main([]) ->
    %% Cover says on standard output where each number comes from, on the one it
    %% had when it started.
    Out = group_leader(),
    Null = spawn_link(fun ignore/0),
    true = group_leader(Null, self()),
    {ok, _} = cover:start(),
    [ok = cover:import(File) || File <- filelib:wildcard("_build/test/cover/*.coverdata")],
    Lines = lists:append([lines(Module) || Module <- lists:sort(cover:imported_modules())]),
    true = group_leader(Out, self()),
    report(Lines, [{Module, Line} || {Module, Line, 0} <- Lines]).

%% {Module, Line, Calls} for each line that can run. Should one have several
%% counts, the least stands, as a zero is what the gate fails for.
lines(Module) ->
    {ok, Counts} = cover:analyse(Module, calls, line),
    ByLine = maps:groups_from_list(
        fun({{_, Line}, _}) -> Line end, fun({_, Calls}) -> Calls end, Counts
    ),
    [{Module, Line, lists:min(Calls)} || Line := Calls <- maps:iterator(ByLine, ordered), Line > 0].

report([], []) ->
    io:format("No coverage data: run `make eunit ct` first~n");
report(Lines, Missed) ->
    All = length(Lines),
    Reached = All - length(Missed),
    Total = io_lib:format("Coverage: ~.3f%, ~b of ~b lines", [Reached / All * 100, Reached, All]),
    io:format("~s~n", [Total]),
    Sources = [{Module, Line, source(Module, Line)} || {Module, Line} <- Missed],
    _ = [io:format("  ~s:~b: ~ts~n", [M, Line, Text]) || {M, Line, Text} <- Sources],
    _ = os:getenv("GITHUB_ACTIONS") =:= "true" andalso [annotate(Source) || Source <- Sources],
    case os:getenv("GITHUB_STEP_SUMMARY") of
        false -> ok;
        File -> ok = file:write_file(File, summary(Total, Sources), [append])
    end.

source(Module, Line) ->
    case file:read_file(path(Module)) of
        {ok, Text} -> string:trim(lists:nth(Line, binary:split(Text, ~"\n", [global])));
        {error, _} -> ~""
    end.

path(Module) -> "src/" ++ atom_to_list(Module) ++ ".erl".

%% https://docs.github.com/actions/reference/workflow-commands-for-github-actions
annotate({Module, Line, Text}) ->
    io:format("::error file=~s,line=~b,title=No test reaches this line::~ts~n", [
        path(Module), Line, string:replace(Text, "%", "%25", all)
    ]).

summary(Total, []) ->
    [Total, "\n"];
summary(Total, Sources) ->
    [
        [Total, "\n\n| Module | Line | No test reaches |\n|---|---|---|\n"],
        [
            io_lib:format("| ~s | ~b | `` ~ts `` |~n", [
                Module, Line, string:replace(Text, "|", "\\|", all)
            ])
         || {Module, Line, Text} <- lists:sublist(Sources, ?MOST)
        ],
        [["\nand ", integer_to_list(length(Sources) - ?MOST), " more\n"] || length(Sources) > ?MOST]
    ].

%% An output device that drops all it gets.
ignore() ->
    receive
        {io_request, From, As, _} -> From ! {io_reply, As, ok}
    end,
    ignore().
