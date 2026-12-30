-module(roadrunner_waiting_handler).
-moduledoc """
**TEST FIXTURE.** Handlers that wait for messages, for
`roadrunner_fresh_process_SUITE`: a `{loop, ...}`, so this module exports
`handle_info/3`, and a WebSocket session. Each tells the suite when it waits, and
at `the_end` everything that reached it.
""".

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1, handle_info/3]).
-export([init/1, handle_frame/2, handle_info/2, handle_drain/2]).
-export([waits/0, got/1]).

handle(#{path := ~"/plain_beside_a_loop"} = Req) ->
    {{200, [], pid_to_list(self())}, Req};
handle(#{path := ~"/look"} = Req) ->
    {{200, [], base64:encode(term_to_binary(#{pid => self()}))}, Req};
handle(Req) ->
    ok = waits(),
    {{loop, 200, [], []}, Req}.

handle_info(the_end, Push, Got) ->
    ok = got(Got),
    ok = Push(~"the end"),
    {stop, Got};
handle_info(Message, _Push, Got) ->
    {ok, [Message | Got]}.

%% The session. Its `State` is what reached it so far.
init(Got) ->
    ok = waits(),
    {ok, Got}.

handle_frame(#{opcode := text, payload := Payload}, Got) ->
    {reply, [{text, Payload}], Got}.

handle_info(the_end, Got) ->
    ok = got(Got),
    {close, 1000, ~"", Got};
handle_info(Message, Got) ->
    {ok, [Message | Got]}.

%% As a loop gets it.
handle_drain(Deadline, Got) ->
    {ok, [{roadrunner_drain, Deadline} | Got]}.

%% The calling process waits for messages from now on. An exit is one too.
waits() ->
    _ = process_flag(trap_exit, true),
    roadrunner_fresh_process_test ! {waits, self()},
    ok.

got(Got) ->
    roadrunner_fresh_process_test ! {got, self(), lists:reverse(Got)},
    ok.
