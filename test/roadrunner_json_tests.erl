-module(roadrunner_json_tests).

-include_lib("eunit/include/eunit.hrl").

%% Every term as `json` writes it, or fails to. The property
%% (`roadrunner_json_props`) has random ones.
same_test_() ->
    [
        {Name, ?_assertEqual(outcome(json, Term), outcome(roadrunner_json, Term))}
     || {Name, Term} <- terms()
    ].

terms() ->
    Row = #{~"id" => 1, name => ~"a \"name\"", 7 => 1.5, 2.5 => null, ~"tags" => [~"x", b]},
    Rows = lists:duplicate(5, Row),
    [
        {"a string", ~"text"},
        {"an integer", 1 bsl 70},
        {"a float", 0.1},
        {"an atom", 'an "atom"'},
        {"true", true},
        {"false", false},
        {"null", null},
        {"an empty list", []},
        {"an empty object", #{}},
        {"an object", Row},
        {"too few objects for a shape", [Row, Row, Row]},
        {"objects with the same keys", Rows},
        {"one with a key less", Rows ++ [maps:remove(~"id", Row)]},
        {"one with a key more", Rows ++ [Row#{~"more" => 1}]},
        {"one whose key is an atom", Rows ++ [(maps:remove(~"id", Row))#{id => 1}]},
        {"one whose key is a float", Rows ++ [(maps:remove(7, Row))#{7.0 => 1}]},
        {"something else among them", Rows ++ [7, [], #{}, ~"text" | Rows]},
        {"something else at first", [7 | Rows]},
        {"an empty one at first", [#{} | Rows]},
        {"objects in objects", [Row#{~"in" => Row#{~"in" => Row}} || _ <- Rows]},
        {"other objects in objects", [
            Row#{~"in" => In}
         || In <- [Row, Row, #{~"a" => 1}, 7, #{}, Row, Rows]
        ]},
        {"lists of objects in objects", [Row#{~"in" => Rows} || _ <- Rows]},
        {"32 keys", lists:duplicate(4, numbered(32))},
        {"33 keys", lists:duplicate(4, numbered(33))},
        {"33 keys in each of them", [Row#{~"in" => numbered(33)} || _ <- Rows]},
        {"no JSON", {a, tuple}},
        {"no JSON among objects", Rows ++ [{a, tuple}]},
        {"no JSON in an object", Rows ++ [Row#{~"id" := self()}]},
        {"an improper list", [Row, Row, Row, Row | Row]},
        {"a short improper list", [Row | Row]},
        {"a bad string", Rows ++ [Row#{~"id" := <<255>>}]},
        {"a cut string", Rows ++ [Row#{~"id" := <<16#E2, 16#82>>}]},
        {"a bad key", [Row#{<<255>> => 1} || _ <- Rows]},
        {"a key that is none", [Row#{{k} => 1} || _ <- Rows]},
        {"a key that is none after a bad value", [Row#{~"id" := {v}, ["k"] => 1} || _ <- Rows]},
        {"a key that is none in an object in them", [Row#{~"in" => #{{k} => 1}} || _ <- Rows]}
    ].

numbered(N) ->
    #{integer_to_binary(I) => I || I <- lists:seq(1, N)}.

outcome(Module, Term) ->
    try
        {ok, iolist_to_binary(Module:encode(Term))}
    catch
        Class:Reason -> {Class, Reason}
    end.
