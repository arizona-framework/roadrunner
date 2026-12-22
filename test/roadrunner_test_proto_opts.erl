-module(roadrunner_test_proto_opts).

%% Build and read the connection options record (`#proto_opts{}`) in tests
%% from a map of field => value: fields left out keep the record's
%% defaults, and an unknown field fails the test.

-include("../include/roadrunner_proto_opts.hrl").

-export([new/1, set/2, get/2, to_map/1, with_slot_keeper/1]).

%% An HTTP/2 conn on a fake socket closes at once rather than lingering
%% after its GOAWAY: the fake answers no read, so each linger would run
%% out its whole `linger_timeout`. The linger is covered over real sockets.
%% Every protocol counts the requests it parses, so a conn needs the
%% listener's request counter, as it has in a real listener.
-spec new(#{atom() => term()}) -> #proto_opts{}.
new(Fields) ->
    set(Fields, #proto_opts{
        http2_linger_timeout = 0,
        linger_budget = roadrunner_conn:new_linger_budget(256),
        requests_counter = atomics:new(1, [{signed, false}])
    }).

-spec set(#{atom() => term()}, #proto_opts{}) -> #proto_opts{}.
set(Fields, ProtoOpts) ->
    maps:fold(
        fun(Field, Value, Acc) -> setelement(index(Field), Acc, Value) end, ProtoOpts, Fields
    ).

-spec get(atom(), #proto_opts{}) -> term().
get(Field, ProtoOpts) ->
    element(index(Field), ProtoOpts).

-spec to_map(#proto_opts{}) -> #{atom() => term()}.
to_map(#proto_opts{} = ProtoOpts) ->
    maps:from_list(lists:zip(record_info(fields, proto_opts), tl(tuple_to_list(ProtoOpts)))).

index(Field) ->
    index(Field, record_info(fields, proto_opts), 2).

index(Field, [Field | _], I) -> I;
index(Field, [_ | Rest], I) -> index(Field, Rest, I + 1);
index(Field, [], _I) -> error({unknown_proto_opts_field, Field}).

%% A finite ceiling comes with the listener's slot keeper and the conn's own
%% in-flight cell, as `roadrunner_listener` and `roadrunner_conn_loop:start/2`
%% set them up for a conn that a test enters directly.
-spec with_slot_keeper(#{atom() => term()}) -> #{atom() => term()}.
with_slot_keeper(#{max_concurrent_requests := Max, inflight_counter := Counter} = Fields) when
    is_integer(Max)
->
    {ok, Keeper} = roadrunner_overload_queue:start_link(Max, Counter, Max, normal),
    Fields#{
        slot_keeper => Keeper,
        slot_keeper_stopping => roadrunner_overload_queue:stopping_ref(Keeper),
        slot_cell => atomics:new(1, [])
    };
with_slot_keeper(Fields) ->
    Fields.
