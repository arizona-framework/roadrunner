-module(roadrunner_json_props).

%% `roadrunner_json:encode/1` against `json:encode/1`: for any term the same bytes, or
%% the same error. Most terms here are lists of objects with the same keys, as those take
%% another way, with something else in between at times.

-export([prop_writes_what_json_writes/0]).

-include_lib("common_test/include/ct_property_test.hrl").

prop_writes_what_json_writes() ->
    ?FORALL(
        {Term, {Bad1, Where1}, {Bad2, Where2}},
        {?SIZED(Size, term(6 * Size)), fault(), fault()},
        begin
            Once = put_in(Bad1, Where1, Term),
            %% Which of two mistakes is reported is the same as well.
            Twice = put_in(Bad2, Where2, Once),
            agree(
                [outcome(json, T) || T <- [Term, Once, Twice]],
                [outcome(roadrunner_json, T) || T <- [Term, Once, Twice]]
            )
        end
    ).

fault() ->
    {bad(), non_neg_integer()}.

agree(Same, Same) ->
    true;
agree(Json, Ours) ->
    io:format("json: ~p~nroadrunner_json: ~p~n", [Json, Ours]),
    false.

outcome(Module, Term) ->
    try
        {ok, iolist_to_binary(Module:encode(Term))}
    catch
        Class:Reason -> {Class, Reason}
    end.

%% Of about `Most` values: those in a list or an object share them. Without that a term
%% in a term in a term may take gigabytes.
term(Most) when Most < 2 ->
    leaf();
term(Most) ->
    frequency([{2, leaf()}, {2, a_list(Most)}, {3, object(Most)}, {4, alike(Most)}]).

a_list(Most) ->
    ?LET(Many, choose(0, Most), vector(Many, term(Most div max(1, Many)))).

leaf() ->
    oneof([
        integer(),
        float(),
        boolean(),
        oneof([null, undefined, 'an "atom"', 'str\x{e4}ng', '']),
        text(),
        ~"plain text",
        <<"\"q\\ \n\t/", 1, 127>>
    ]).

text() ->
    ?LET(Chars, list(choose(1, 16#D7FF)), unicode:characters_to_binary(Chars)).

%% One key may be there as an atom, a binary and a number, which is written twice then.
key() ->
    oneof([~"id", ~"name", ~"k\"y", id, name, 'k"y', 7, ~"7", '7', 2.5, 0.0, -0.0, text()]).

object(Most) ->
    ?LET(
        Many,
        choose(0, Most),
        ?LET(Pairs, vector(Many, {key(), term(Most div max(1, Many))}), maps:from_list(Pairs))
    ).

%% A list of objects with the same keys, with something else among them now and then. A
%% long one with as many keys as fit into a small map, or one more.
alike(Most) when Most < 100 ->
    ?LET(Keys, ?LET(Many, choose(1, 6), vector(Many, key())), alike(Keys, Most));
alike(Most) ->
    oneof([alike(99), alike(numbered(32), Most), alike(numbered(33), Most)]).

alike(Keys, Most) ->
    ?LET(
        Many,
        choose(2, 9),
        begin
            Value = term(Most div (Many * length(Keys))),
            Like = ?LET(Values, [Value || _ <- Keys], maps:from_list(lists:zip(Keys, Values))),
            vector(Many, frequency([{15, Like}, {1, leaf()}, {1, object(4)}]))
        end
    ).

numbered(N) ->
    [integer_to_binary(I) || I <- lists:seq(1, N)].

%% What JSON does not have, or what cannot be written.
bad() ->
    oneof([
        {a, tuple},
        self(),
        fun() -> ok end,
        [1 | 2],
        <<255, "x">>,
        <<"cut", 16#E2, 16#82>>,
        <<1:3>>,
        #{{k} => 1},
        #{<<200>> => 1}
    ]).

%% In place of some part of the term, or of a key in it.
put_in(Bad, _Where, []) ->
    [Bad];
put_in(Bad, Where, List) when length(List) > 0 ->
    {Before, [Element | After]} = lists:split(Where rem length(List), List),
    Before ++ [put_in(Bad, Where div length(List), Element) | After];
put_in(Bad, Where, Map) when map_size(Map) > 0 ->
    Key = lists:nth(Where rem map_size(Map) + 1, maps:keys(Map)),
    case Where div map_size(Map) of
        Next when Next rem 4 =:= 3 -> (maps:remove(Key, Map))#{{bad, key} => 1};
        Next -> Map#{Key := put_in(Bad, Next, maps:get(Key, Map))}
    end;
put_in(Bad, _Where, _Leaf) ->
    Bad.
