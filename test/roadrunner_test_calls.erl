-module(roadrunner_test_calls).
-moduledoc false.

%% The order in which one process calls a few functions, and returns from
%% them, read from its trace: a test asserts it without having to stop the
%% process between two steps.

-export([trace/2, taken/1]).

-spec trace(pid(), [mfa()]) -> ok.
trace(Pid, MFAs) ->
    ok = lists:foreach(
        fun({M, _F, _A} = MFA) ->
            {module, M} = code:ensure_loaded(M),
            1 = erlang:trace_pattern(MFA, [{'_', [], [{return_trace}]}], [local])
        end,
        MFAs
    ),
    1 = erlang:trace(Pid, true, [call]),
    ok.

%% The calls and returns of `Pid`, which has ended, oldest first.
-spec taken(pid()) -> [{call | return, module(), atom()}].
taken(Pid) ->
    Ref = erlang:trace_delivered(all),
    receive
        {trace_delivered, all, Ref} -> ok
    end,
    received(Pid).

received(Pid) ->
    receive
        {trace, Pid, call, {M, F, _Args}} -> [{call, M, F} | received(Pid)];
        {trace, Pid, return_from, {M, F, _Arity}, _Value} -> [{return, M, F} | received(Pid)]
    after 0 ->
        []
    end.
