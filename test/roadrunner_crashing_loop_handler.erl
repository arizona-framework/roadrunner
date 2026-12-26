-module(roadrunner_crashing_loop_handler).
-moduledoc """
Test fixture: a loop response whose `handle_info/3` crashes on `boom`.
""".

-behaviour(roadrunner_handler).

-export([handle/1, handle_info/3]).

-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    {{loop, 200, [], undefined}, Req}.

-spec handle_info(term(), roadrunner_handler:push_fun(), term()) -> no_return().
handle_info(boom, _Push, _State) ->
    error(boom).
