-module(roadrunner_turns).
-moduledoc false.

%% A line of streams that take turns. One that has had its turn goes to the end, one that
%% could not use it goes back to where it was. Each stands in it once, and one that is gone
%% leaves it at once, so it never holds more than there are streams.

-export([
    new/0, is_empty/1, size/1, is_member/2, to_list/1, add/2, take/1, take/2, put_back/3, remove/2
]).

-export_type([turns/0, turn/0]).

-type id() :: non_neg_integer().
-opaque turn() :: non_neg_integer().
%% The number the next one gets, the number of each, and who has it.
-opaque turns() :: {turn(), #{id() => turn()}, gb_trees:tree(turn(), id())}.

-spec new() -> turns().
new() ->
    {0, #{}, gb_trees:empty()}.

-spec is_empty(turns()) -> boolean().
is_empty({_Next, Turns, _Line}) ->
    map_size(Turns) =:= 0.

-spec size(turns()) -> non_neg_integer().
size({_Next, Turns, _Line}) ->
    map_size(Turns).

-spec is_member(id(), turns()) -> boolean().
is_member(Id, {_Next, Turns, _Line}) ->
    is_map_key(Id, Turns).

%% The first one first.
-spec to_list(turns()) -> [id()].
to_list({_Next, _Turns, Line}) ->
    gb_trees:values(Line).

%% To the end of the line, unless it stands in it.
-spec add(id(), turns()) -> turns().
add(Id, {_Next, Turns, _Line} = All) when is_map_key(Id, Turns) ->
    All;
add(Id, {Next, Turns, Line}) ->
    {Next + 1, Turns#{Id => Next}, gb_trees:insert(Next, Id, Line)}.

%% The first one, out of a line that is not empty.
-spec take(turns()) -> {id(), turn(), turns()}.
take({Next, Turns, Line}) ->
    {Turn, Id, Line1} = gb_trees:take_smallest(Line),
    {Id, Turn, {Next, maps:remove(Id, Turns), Line1}}.

%% That one, wherever it stands.
-spec take(id(), turns()) -> {turn(), turns()} | none.
take(Id, {Next, Turns, Line}) ->
    case Turns of
        #{Id := Turn} -> {Turn, {Next, maps:remove(Id, Turns), gb_trees:delete(Turn, Line)}};
        #{} -> none
    end.

%% To where it stood when it was taken.
-spec put_back(id(), turn(), turns()) -> turns().
put_back(Id, Turn, All) ->
    {Next, Turns, Line} = remove(Id, All),
    {Next, Turns#{Id => Turn}, gb_trees:insert(Turn, Id, Line)}.

-spec remove(id(), turns()) -> turns().
remove(Id, All) ->
    case take(Id, All) of
        {_Turn, All1} -> All1;
        none -> All
    end.
