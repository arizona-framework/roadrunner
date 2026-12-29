-module(roadrunner_crash_log).
-moduledoc false.

%% What the log of a crash of the user's code shows of its reason and its stack
%% trace, by `redact` and `max_crash_size` of the listener's option `log`.
%%
%% They are looked up when something crashes, by the listener's name, so a
%% request that does not crash pays nothing for them. Only what is not the
%% default is kept.

-export([set/3, forget/1, shown/3]).

-define(DEFAULT, {true, roadrunner_shorten:default_size()}).
-define(KEY(ListenerName), {roadrunner_crash_log, ListenerName}).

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
