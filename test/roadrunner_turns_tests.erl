-module(roadrunner_turns_tests).

-include_lib("eunit/include/eunit.hrl").

%% The line against a plain list, over random steps. A turn that was taken is put back at
%% once or never, as a stream has its turn before the next one does.
line_is_a_list_test() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    [steps(200, roadrunner_turns:new(), []) || _ <- lists:seq(1, 200)].

steps(0, _Turns, _List) ->
    ok;
steps(N, Turns, List) ->
    {Turns1, List1} = step(rand:uniform(5), rand:uniform(12), Turns, List),
    ?assertEqual(List1, roadrunner_turns:to_list(Turns1)),
    ?assertEqual(length(List1), roadrunner_turns:size(Turns1)),
    ?assertEqual(List1 =:= [], roadrunner_turns:is_empty(Turns1)),
    [
        ?assertEqual(lists:member(Id, List1), roadrunner_turns:is_member(Id, Turns1))
     || Id <- lists:seq(1, 12)
    ],
    steps(N - 1, Turns1, List1).

step(1, Id, Turns, List) ->
    {roadrunner_turns:remove(Id, Turns), lists:delete(Id, List)};
step(2, _Id, Turns, [First | Others]) ->
    {First, _Turn, Turns1} = roadrunner_turns:take(Turns),
    {Turns1, Others};
%% It waits again, and has its old place or the last.
step(3, _Id, Turns, [First | _] = List) ->
    {First, Turn, Turns1} = roadrunner_turns:take(Turns),
    {roadrunner_turns:put_back(First, Turn, roadrunner_turns:add(First, Turns1)), List};
step(4, Id, Turns, List) ->
    case roadrunner_turns:take(Id, Turns) of
        none ->
            ?assertNot(lists:member(Id, List)),
            {Turns, List};
        {_Turn, Turns1} ->
            {roadrunner_turns:add(Id, Turns1), lists:delete(Id, List) ++ [Id]}
    end;
step(_Add, Id, Turns, List) ->
    case lists:member(Id, List) of
        true -> {roadrunner_turns:add(Id, Turns), List};
        false -> {roadrunner_turns:add(Id, Turns), List ++ [Id]}
    end.
