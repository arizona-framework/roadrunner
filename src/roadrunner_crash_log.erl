-module(roadrunner_crash_log).
-moduledoc false.

%% What the log of a crash of the user's code shows of its reason and its stack
%% trace, by `redact` and `max_crash_size` of the listener's option `log`.
%%
%% They are looked up when something crashes, by the listener's name, so a
%% request that does not crash pays nothing for them. Only what is not the
%% default is kept.
%%
%% A client that leaves is no crash. A handler that wrote `ok = Send(...)` ends with
%% the error of that write, which is logged in short and at level `info`.

-export([set/3, forget/1, shown/3, wrote/1, report/6]).

-define(DEFAULT, {true, roadrunner_shorten:default_size()}).
-define(KEY(ListenerName), {roadrunner_crash_log, ListenerName}).
%% Where a process keeps the errors of its writes to a client that is gone.
-define(FAILED_KEY, '$roadrunner_failed_writes').

-spec set(atom(), boolean(), roadrunner_shorten:size()) -> ok.
set(ListenerName, Redact, Size) ->
    case {Redact, Size} =:= ?DEFAULT of
        true -> forget(ListenerName);
        false -> persistent_term:put(?KEY(ListenerName), {Redact, Size})
    end.

-spec forget(atom()) -> ok.
forget(ListenerName) ->
    _ = persistent_term:erase(?KEY(ListenerName)),
    ok.

%% A crash without a listener has the default.
-spec shown(atom(), term(), erlang:stacktrace()) -> {term(), erlang:stacktrace()}.
shown(ListenerName, Reason, Stack) ->
    case persistent_term:get(?KEY(ListenerName), ?DEFAULT) of
        {true, Size} ->
            {
                roadrunner_shorten:term(roadrunner_redact:handler_reason(Reason), Size),
                roadrunner_shorten:stack(roadrunner_event:without_args(Stack), Size)
            };
        {false, Size} ->
            {roadrunner_shorten:term(Reason, Size), roadrunner_shorten:stack(Stack, Size)}
    end.

%% What a write of the handler's gave, on its way to the handler. Not for a write
%% after the response's end: that one fails by the handler's own fault. Each error is
%% kept: a handler that writes once more as it ends gets another one, `enotconn` after
%% `closed`, and still ends with the first.
-spec wrote(Result) -> Result when Result :: ok | {error, term()}.
wrote(ok) ->
    ok;
wrote({error, _} = Failed) ->
    Known = failed_writes(),
    _ = lists:member(Failed, Known) orelse put(?FAILED_KEY, [Failed | Known]),
    Failed.

-spec failed_writes() -> [{error, term()}].
failed_writes() ->
    case get(?FAILED_KEY) of
        undefined -> [];
        Failed -> Failed
    end.

%% Log the end of a handler that raised.
-spec report(
    string(), module(), atom(), error | exit | throw, term(), erlang:stacktrace()
) -> ok.
report(Message, Handler, ListenerName, Class, Reason, Stack) ->
    case failed_write(Reason) of
        {error, Failed} ->
            logger:info(#{
                msg => "roadrunner client left while the handler wrote",
                handler => Handler,
                reason => Failed,
                at => place(Stack)
            });
        none ->
            {Shown, ShownStack} = shown(ListenerName, Reason, Stack),
            logger:error(#{
                msg => Message,
                handler => Handler,
                class => Class,
                reason => Shown,
                stacktrace => ShownStack
            })
    end.

%% The error of a failed write, if the handler raised just that: as it is, or as
%% what did not match. Any other error is a fault, also after its client has left.
-spec failed_write(term()) -> {error, term()} | none.
failed_write(Reason) ->
    Raised = raised(Reason),
    case lists:member(Raised, failed_writes()) of
        true -> Raised;
        false -> none
    end.

-spec raised(term()) -> term().
raised({badmatch, Value}) -> Value;
raised({case_clause, Value}) -> Value;
raised({try_clause, Value}) -> Value;
raised({else_clause, Value}) -> Value;
raised(Reason) -> Reason.

-spec place(erlang:stacktrace()) ->
    {module(), atom(), arity(), Line :: non_neg_integer()} | unknown.
place([{Module, Function, Args, Location} | _]) ->
    Arity =
        case Args of
            [_ | _] -> length(Args);
            [] -> 0;
            _ -> Args
        end,
    {Module, Function, Arity, proplists:get_value(line, Location, 0)};
place(_NoStack) ->
    unknown.
