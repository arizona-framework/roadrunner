-module(roadrunner_cost_loop_handler).
-moduledoc false.
%% The handlers of `scripts/cost.escript` that wait for messages, in a module of
%% their own, so that the plain ones are counted by themselves.

-export([handle/1, handle_info/3]).
%% How many bytes the answer to `/events` has.
-export([size/0]).

-define(EVENT, ~"data: an event of some forty bytes, no more\n\n").
-define(EVENTS, 20).

handle(#{path := ~"/events"} = Req) ->
    self() ! {event, ?EVENTS},
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], undefined}, Req};
%% Begins and says no more.
handle(#{path := ~"/wait"} = Req) ->
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], undefined}, Req}.

size() -> ?EVENTS * byte_size(?EVENT).

%% The events, each a message to the process that serves the request.
handle_info({event, 0}, _Push, State) ->
    {stop, State};
handle_info({event, Left}, Push, State) ->
    ok = Push(?EVENT),
    self() ! {event, Left - 1},
    {ok, State};
%% The client is gone.
handle_info({roadrunner_disconnect, _}, _Push, State) ->
    {stop, State}.
