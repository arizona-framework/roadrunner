-module(roadrunner_secret).
-moduledoc false.

%% A secret as a fun that returns it: a private key, a password, the key that
%% tokens are made with. A fun prints as `#Fun<...>`, so no crash report,
%% supervisor report or returned error can show what it holds, wherever it
%% stands in a state, in start arguments or among the arguments of a crash.
%% So a secret is wrapped where it comes in (`new/1`) and taken out only in
%% the call that needs it (`reveal/1`).
%%
%% Leave this module as it is. A running listener keeps its funs, and one from
%% before the last two loads of its module can no longer be called: a change
%% here would break the listeners of a system that is upgraded twice while it
%% runs.

-export([new/1, reveal/1]).
-export_type([t/1]).

-type t(Secret) :: fun(() -> Secret).

-spec new(Secret) -> t(Secret).
new(Secret) ->
    fun() -> Secret end.

-spec reveal(t(Secret)) -> Secret.
reveal(Wrapped) when is_function(Wrapped, 0) ->
    Wrapped();
reveal(_) ->
    %% Not wrapped, so an error that showed it would show the secret.
    error(not_a_secret).
