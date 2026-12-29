%% Whether a process that is about to end crashes: an exit with one of these
%% reasons is its normal end, which nothing reports. A `try` around the whole of
%% a process lets such an end pass without catching it, as every connection has
%% one.
-define(IS_CRASH(Class, Reason),
    (Class =/= exit orelse
        (Reason =/= normal andalso Reason =/= shutdown andalso
            not (is_tuple(Reason) andalso tuple_size(Reason) =:= 2 andalso
                element(1, Reason) =:= shutdown)))
).
