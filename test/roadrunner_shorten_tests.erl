-module(roadrunner_shorten_tests).
-moduledoc "Unit tests for what `roadrunner_shorten` leaves of a term in a report.".

-include_lib("eunit/include/eunit.hrl").

%% What fits is reported as it is.
as_it_is_test_() ->
    [
        ?_assertEqual(Term, roadrunner_shorten:term(Term))
     || Term <- [
            boom,
            1.5,
            -7,
            1 bsl 1000,
            [],
            {},
            #{},
            <<>>,
            ~"a text",
            "a text",
            <<1:3>>,
            [a | b],
            [1, 2 | c],
            [$a, "b", ~"c"],
            {badmatch, {error, {pgsql, #{code => ~"23505", detail => [a, {b, "c"}]}}}},
            binary:copy(~"a", 4096),
            lists:duplicate(4096, $a),
            lists:duplicate(1000, a),
            nested(20, fun(T) -> [T] end),
            self(),
            fun as_it_is_test_/0
        ]
    ].

cut_test_() ->
    Text = lists:duplicate(4097, $a),
    [
        ?_assertEqual(Shown, roadrunner_shorten:term(Term))
     || {Shown, Term} <- [
            {<<(binary:copy(~"a", 4096))/binary, "...">>, binary:copy(~"a", 4097)},
            {<<(binary:copy(~"a", 4096))/binary, "...">>, <<(binary:copy(~"a", 4096))/binary, 1:3>>},
            {lists:droplast(Text) ++ "...", Text},
            {lists:duplicate(1000, a) ++ '...', lists:duplicate(1001, a)},
            {list_to_tuple(lists:duplicate(1000, a) ++ ['...']), erlang:make_tuple(1001, a)},
            {'...', 1 bsl 1024},
            {'...', -(1 bsl 1024)},
            {nested(20, fun(T) -> [T] end, '...'), nested(21, fun(T) -> [T] end)},
            {nested(20, fun(T) -> {T} end, '...'), nested(21, fun(T) -> {T} end)},
            {nested(20, fun(T) -> #{a => T} end, '...'), nested(21, fun(T) -> #{a => T} end)}
        ]
    ] ++
        [
            ?_assertEqual(
                1001, map_size(roadrunner_shorten:term(maps:from_keys(lists:seq(1, 2000), a)))
            ),
            %% The texts share the room with the rest.
            ?_assertMatch(
                Size when Size < 60_000,
                erlang:external_size(
                    roadrunner_shorten:term([binary:copy(~"a", 4096) || _ <- lists:seq(1, 1000)])
                )
            )
        ].

stack_test_() ->
    Long = lists:duplicate(2000, a),
    Rest = [{m, g, 0, []}],
    [
        ?_assertEqual([], roadrunner_shorten:stack([])),
        ?_assertEqual(
            [{m, f, [a, ~"b"], [{line, 1}]} | Rest],
            roadrunner_shorten:stack([{m, f, [a, ~"b"], [{line, 1}]} | Rest])
        ),
        ?_assertEqual(
            [{m, f, roadrunner_shorten:term([Long]), [{line, 1}]} | Rest],
            roadrunner_shorten:stack([{m, f, [Long], [{line, 1}]} | Rest])
        ),
        ?_assertEqual(
            [{m, f, 1, roadrunner_shorten:term([{error_info, #{cause => Long}}])} | Rest],
            roadrunner_shorten:stack([{m, f, 1, [{error_info, #{cause => Long}}]} | Rest])
        )
    ].

%% However large a term is.
large_test_() ->
    Levels = lists:seq(1, 1_000_000),
    Terms =
        [
            nested(1_000_000, Around)
         || Around <- [
                fun(T) -> [T] end,
                fun(T) -> [a, T] end,
                fun(T) -> [~"a" | T] end,
                fun(T) -> {a, T} end,
                fun(T) -> #{~"a" => T} end,
                fun(T) -> #{T => a} end
            ]
        ] ++
            [
                [[~"a", null] || _ <- Levels],
                [#{~"a" => [null]} || _ <- Levels],
                Levels,
                list_to_tuple(Levels),
                #{N => N || N <- Levels},
                binary:copy(~"a", 10_000_000)
            ],
    [
        {timeout, 60, fun() ->
            {reductions, Before} = process_info(self(), reductions),
            Shown = roadrunner_shorten:term({badmatch, Term}),
            {reductions, After} = process_info(self(), reductions),
            ?assert(After - Before < 200_000),
            ?assert(erlang:external_size(Shown) < 100_000)
        end}
     || Term <- Terms
    ].

nested(Levels, Around) -> nested(Levels, Around, null).

nested(Levels, Around, Term) ->
    lists:foldl(fun(_, T) -> Around(T) end, Term, lists:seq(1, Levels)).
