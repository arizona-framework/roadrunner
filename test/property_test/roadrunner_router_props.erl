-module(roadrunner_router_props).
-moduledoc """
Property-based tests for `roadrunner_router`.

Headline property: **parameter bindings round-trip.** Given a
randomly-generated route pattern (a mix of literal and `:param`
segments) and randomly-generated values for each `:param`, the
constructed path must match the route and `roadrunner_router:match/3`
must reproduce the param map verbatim.

This catches off-by-one bugs in segment parsing, encoding mismatches,
and any future regression that decodes `:param` captures (we want raw
binary segments preserved).

A second one is about access: **a middleware that matches on
`roadrunner_req:path_segments/1` sees what the router matches**, however a
path is spelled, so what it takes for another path reaches no route it
protects.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

%% A route shape: list of `{literal, Bin}` or `{param, Name}` segments.
prop_param_bindings_round_trip() ->
    ?FORALL(
        {Pattern, Values},
        pattern_with_values(),
        begin
            PathBin = build_path(Pattern, Values),
            RouteBin = build_route(Pattern),
            Compiled = roadrunner_router:compile([{RouteBin, my_handler}], []),
            case roadrunner_router:match(~"GET", PathBin, Compiled) of
                {ok, my_handler, Bindings, Pipeline, _State} when is_function(Pipeline, 1) ->
                    %% Every `:Name` in the pattern must show up in
                    %% Bindings under that exact binary name and value.
                    Expected = expected_bindings(Pattern, Values),
                    Bindings =:= Expected;
                not_found ->
                    %% Empty path / empty literal segments collapse to
                    %% the same as `/`. Tolerate by short-circuiting on
                    %% the degenerate input.
                    Pattern =:= []
            end
        end
    ).

%% A guard on `[~"admin" | _]` and the routes below `/admin` agree on every
%% path, and a wildcard binds the very segments the guard saw.
prop_path_segments_are_the_routers() ->
    Guarded = roadrunner_router:compile([{~"/admin", h}, {~"/admin/*rest", h}], []),
    All = roadrunner_router:compile([{~"/", h}, {~"/*all", h}], []),
    ?FORALL(
        Path,
        spelled_path(),
        begin
            Segments = roadrunner_req:path_segments(#{target => Path, path => Path}),
            Bound =
                case roadrunner_router:match(~"GET", Path, All) of
                    {ok, h, #{~"all" := Rest}, _, _} -> Rest;
                    {ok, h, #{}, _, _} -> []
                end,
            Reached = roadrunner_router:match(~"GET", Path, Guarded) =/= not_found,
            Seen =
                case Segments of
                    [~"admin" | _] -> true;
                    _ -> false
                end,
            Segments =:= Bound andalso Seen =:= Reached
        end
    ).

%% `roadrunner_req:path/1` is one spelling for every path the router takes for
%% the same: it has the segments of the raw one, cleaning it again changes
%% nothing, and whatever is routed to `/admin` starts with `/admin`.
prop_path_is_one_spelling() ->
    Guarded = roadrunner_router:compile([{~"/admin", h}, {~"/admin/*rest", h}], []),
    ?FORALL(
        Raw,
        spelled_path(),
        begin
            Req = #{target => Raw, path => Raw},
            Path = roadrunner_req:path(Req),
            Clean = #{target => Path, path => Path},
            Segments = roadrunner_req:path_segments(Req),
            Reached = roadrunner_router:match(~"GET", Raw, Guarded) =/= not_found,
            roadrunner_req:raw_path(Req) =:= Raw andalso
                roadrunner_req:path(Clean) =:= Path andalso
                roadrunner_req:path_segments(Clean) =:= Segments andalso
                without_slash(Path) =:= without_slash(respelled(Segments)) andalso
                (not Reached orelse starts_with(~"/admin", Path))
        end
    ).

%% The segments spelled anew, with every byte escaped that may be: another
%% spelling of the same path, so `path/1` gives the same for it.
respelled(Segments) ->
    Raw = iolist_to_binary([~"/" | lists:join(~"/", [escaped(S) || S <- Segments])]),
    roadrunner_req:path(#{target => Raw, path => Raw}).

escaped(Segment) ->
    <<<<$%, (binary:encode_hex(<<C>>, lowercase))/binary>> || <<C>> <= Segment>>.

without_slash(~"/") -> ~"/";
without_slash(Path) -> string:trim(Path, trailing, [$/]).

starts_with(Prefix, Path) ->
    binary:longest_common_prefix([Prefix, Path]) =:= byte_size(Prefix).

%% `/admin` and paths around it, spelled in every way a client may.
spelled_path() ->
    ?LET(
        Pieces,
        list(
            oneof([
                ~"/", ~"/", ~"//", ~"/./", ~"/../", ~".", ~"%2e", ~"%2F", ~"%2f", ~"%", ~"%zz",
                ~"admin", ~"/admin", ~"/%61dmin", ~"/%61%64%6D%69%6e", ~"/%2561dmin", ~"/Admin",
                ~"/admin/", ~"/x/../admin", ~"%00", ~";", ~"*", segment_token()
            ])
        ),
        <<"/", (iolist_to_binary(Pieces))/binary>>
    ).

%% Generator: a pattern + a value for each param segment.
pattern_with_values() ->
    ?LET(Pattern, pattern(), {Pattern, params_values(Pattern)}).

pattern() ->
    non_empty(list(segment_def())).

segment_def() ->
    oneof([
        {literal, segment_token()},
        {param, segment_token()}
    ]).

%% Segment tokens kept simple — letters and digits, no `/`, no `:`,
%% and not empty. Avoids percent-encoding interference.
segment_token() ->
    ?LET(
        Bin,
        non_empty(list(oneof([range($a, $z), range($A, $Z), range($0, $9)]))),
        list_to_binary(Bin)
    ).

params_values(Pattern) ->
    [
        {Name, segment_token()}
     || {param, Name} <- Pattern
    ].

build_path(Pattern, Values) ->
    Segs = [path_seg(S, Values) || S <- Pattern],
    iolist_to_binary([<<"/">>, lists:join(<<"/">>, Segs)]).

path_seg({literal, L}, _) ->
    L;
path_seg({param, Name}, Values) ->
    proplists:get_value(Name, Values).

build_route(Pattern) ->
    Segs = [route_seg(S) || S <- Pattern],
    iolist_to_binary([<<"/">>, lists:join(<<"/">>, Segs)]).

route_seg({literal, L}) ->
    L;
route_seg({param, Name}) ->
    <<":", Name/binary>>.

expected_bindings(Pattern, Values) ->
    maps:from_list([
        {Name, proplists:get_value(Name, Values)}
     || {param, Name} <- Pattern
    ]).
