-module(roadrunner_crash_log_tests).

-include_lib("eunit/include/eunit.hrl").

%% logger handler
-export([log/2]).

%% What a handler raises when it ends with the error of its failed write.
a_failed_write_is_no_crash_test_() ->
    Failed = {error, closed},
    [
        {
            lists:flatten(io_lib:format("~0p", [Reason])),
            ?_assertMatch({info, #{reason := closed}}, reported(Failed, Reason, stack()))
        }
     || Reason <- [
            Failed,
            {badmatch, Failed},
            {case_clause, Failed},
            {try_clause, Failed},
            {else_clause, Failed}
        ]
    ].

%% A handler that writes once more as it ends still ends with the first error.
an_earlier_failed_write_is_no_crash_test_() ->
    Failed = [{error, closed}, {error, enotconn}, {error, enotconn}],
    [
        ?_assertMatch(
            {info, #{reason := Reason}}, reported(Failed, {badmatch, {error, Reason}}, stack())
        )
     || Reason <- [closed, enotconn]
    ].

any_other_error_is_a_crash_test_() ->
    [
        ?_assertMatch({error, #{reason := Reason}}, reported(Failed, Reason, stack()))
     || {Failed, Reason} <- [
            {{error, closed}, {badmatch, {error, enoent}}},
            {{error, closed}, closed},
            {{error, closed}, badarg},
            {{error, timeout}, {badmatch, {error, closed}}},
            {ok, {badmatch, {error, closed}}},
            {[], {badmatch, {error, closed}}}
        ]
    ].

the_place_test_() ->
    At = fun(Stack) ->
        {info, #{at := Place}} = reported({error, closed}, {error, closed}, Stack),
        Place
    end,
    [
        ?_assertEqual({m, f, 2, 7}, At([{m, f, 2, [{file, "m.erl"}, {line, 7}]}])),
        ?_assertEqual({m, f, 1, 7}, At([{m, f, [~"an argument"], [{line, 7}]}])),
        ?_assertEqual({m, f, 0, 0}, At([{m, f, [], []}])),
        ?_assertEqual(unknown, At([]))
    ].

stack() ->
    [{m, f, 0, [{file, "m.erl"}, {line, 1}]}].

%% In a process of its own, as the errors of its writes are kept in it.
reported(Wrote, Reason, Stack) when not is_list(Wrote) ->
    reported([Wrote], Reason, Stack);
reported(Wrote, Reason, Stack) ->
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, info),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => info}),
    try
        {Pid, Ref} = spawn_monitor(fun() ->
            Wrote = [roadrunner_crash_log:wrote(Result) || Result <- Wrote],
            ok = roadrunner_crash_log:report("crashed", ?MODULE, no_listener, error, Reason, Stack)
        end),
        receive
            {'DOWN', Ref, process, Pid, normal} -> ok
        end,
        receive
            {logged, Logged, #{handler := ?MODULE} = Report} -> {Logged, Report}
        after 1000 -> nothing
        end
    after
        ok = logger:remove_handler(?MODULE),
        ok = logger:set_primary_config(level, Level)
    end.

log(#{level := Level, msg := {report, Report}}, #{config := Pid}) ->
    Pid ! {logged, Level, Report};
log(_Text, _Config) ->
    ok.
