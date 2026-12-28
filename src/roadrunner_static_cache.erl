-module(roadrunner_static_cache).
-moduledoc false.

%% Owner and API for the node-global static-file cache.
%%
%% `roadrunner_static` caches each served file's metadata (size, mtime,
%% derived validators, precompressed-siblings map, expiry) opt-in via the
%% `cache_ttl_ms` route option so hot paths skip the per-request
%% `read_link_info` syscall, and with it the bytes of small files, so they
%% skip the disk. This module owns the backing store; callers never see the
%% representation.
%%
%% The store is a public named ETS table, so looking up metadata and bytes,
%% and storing metadata, run in the CALLER process (no message round-trip):
%% they stay cheap and concurrent off the request path, which a single owner
%% process serializing every one could not provide. This process does what
%% needs one place, none of it for a request whose file is cached:
%%
%% - It keeps the total of the bytes held. Every `store_content/5` and the
%%   sweep of expired bytes go through it, so parallel requests cannot pass a
%%   route's `cache_max_bytes` together.
%% - It has one of several requests that need the same file read or looked up
%%   do it (`claim/1`), while the others wait for that one.
%%
%% Bytes belong to the metadata they were read for: both carry the same
%% generation, so once a file's metadata is looked up again its old bytes are
%% never served, whether they were swept yet or not.

-behaviour(gen_server).

-export_type([key/0, variant/0, generation/0, claim/0]).
-export([start_link/0, lookup/1, store/7, forget/1, forget_expired/1, clear/0]).
-export([content/3, store_content/5, held/0]).
-export([claim/1, done/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TABLE, roadrunner_static_meta).
%% How often expired bytes are looked for while there are any that expire.
-define(SWEEP_MS, 10_000).

%% A file's path, with the docroot and symlink policy of the route it was
%% found through (`roadrunner_static`).
-type key() :: {
    FilePath :: binary(), Root :: binary() | undefined, Policy :: follow | refuse | refuse_escapes
}.

%% Which bytes: the file's own, or those of a precompressed sibling.
-type variant() :: file | br | gz.

%% One lookup of a file's metadata.
-type generation() :: integer().

-type claim() :: key() | {key(), variant()}.

%% `claims`: who reads or looks up what, by its monitor, and who waits for it.
-record(state, {
    held = 0 :: non_neg_integer(),
    claims = #{} :: #{claim() => {reference(), [gen_server:from()]}},
    sweep = undefined :: reference() | undefined
}).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Read the cached metadata for Key if it is still within its TTL, or say that
%% it is `expired`, so that one request looks it up again (`claim/1`). An
%% infinity entry is always a hit. The cached value carries the derived ETag +
%% Last-Modified strings and the precompressed-siblings map, so a hit skips
%% recomputing them and skips the per-request `.br` / `.gz` sibling stats.
-spec lookup(key()) ->
    {ok, non_neg_integer(), integer(), binary(), binary(), roadrunner_static:siblings(),
        generation()}
    | expired
    | miss.
lookup(Key) ->
    case ets:lookup(?TABLE, Key) of
        [] ->
            miss;
        [{_, {Size, Mtime, ETag, LastMod, Siblings, Gen, ExpiresAt}}] ->
            case ExpiresAt =:= infinity orelse now_ms() =< ExpiresAt of
                true -> {ok, Size, Mtime, ETag, LastMod, Siblings, Gen};
                false -> expired
            end
    end.

%% Store the size, mtime, derived ETag + Last-Modified strings, and the
%% precompressed-siblings map (the size and mtime of each `<file>.br` /
%% `<file>.gz` sibling on disk, keyed by encoding) for Key with a TTL of TtlMs
%% ms from now, or forever when TtlMs is infinity. Concurrent stores for the
%% same key are last-writer-wins (each insert is atomic per key).
-spec store(
    key(),
    non_neg_integer(),
    integer(),
    binary(),
    binary(),
    roadrunner_static:siblings(),
    pos_integer() | infinity
) -> generation().
store(Key, Size, Mtime, ETag, LastMod, Siblings, TtlMs) ->
    Gen = erlang:unique_integer(),
    ExpiresAt =
        case TtlMs of
            infinity -> infinity;
            _ -> now_ms() + TtlMs
        end,
    true = ets:insert(?TABLE, {Key, {Size, Mtime, ETag, LastMod, Siblings, Gen, ExpiresAt}}),
    Gen.

%% Drop the metadata of a file found changed, so the next request looks it up.
-spec forget(key()) -> ok.
forget(Key) ->
    true = ets:delete(?TABLE, Key),
    ok.

%% Drop metadata that expired and was not replaced: the file is gone, or its
%% path goes through a symlink now, which is not cached.
-spec forget_expired(key()) -> ok.
forget_expired(Key) ->
    case lookup(Key) of
        expired -> forget(Key);
        _ -> ok
    end.

%% Drop every cached entry in one call.
-spec clear() -> ok.
clear() ->
    gen_server:call(?MODULE, clear, infinity).

%% The bytes held for a file, if they were read for this lookup of it. They
%% are not copied: a binary over 64 bytes is shared by all who hold it.
-spec content(key(), variant(), generation()) -> {ok, binary()} | miss.
content(Key, Variant, Gen) ->
    case ets:lookup(?TABLE, {content, Key, Variant}) of
        [{_, Gen, _ExpiresAt, _Size, Bytes}] -> {ok, Bytes};
        _ -> miss
    end.

%% Hold a file's bytes for as long as its metadata, unless that would bring
%% the node over `Max` bytes, or the metadata is no longer the one they were
%% read for.
-spec store_content(key(), variant(), generation(), binary(), pos_integer()) ->
    ok | full | outdated.
store_content(Key, Variant, Gen, Bytes, Max) ->
    gen_server:call(?MODULE, {store, Key, Variant, Gen, Bytes, Max}, infinity).

%% The bytes held for all files. There is no such row for a moment while the
%% table is cleared.
-spec held() -> non_neg_integer().
held() ->
    ets:lookup_element(?TABLE, held, 2, 0).

%% Ask to be the one that reads or looks up `What`. `granted` to the first,
%% which calls `done/1` when it is through; the others wait and get `ready`
%% then, or when the first one died, and look for what it left.
-spec claim(claim()) -> granted | ready.
claim(What) ->
    gen_server:call(?MODULE, {claim, What}, infinity).

-spec done(claim()) -> ok.
done(What) ->
    gen_server:cast(?MODULE, {done, What}).

-spec init([]) -> {ok, #state{}}.
init([]) ->
    _ = ets:new(?TABLE, [
        named_table, public, set, {read_concurrency, true}, {write_concurrency, true}
    ]),
    {ok, held(0, #state{})}.

-spec handle_call(term(), gen_server:from(), #state{}) ->
    {reply, term(), #state{}} | {noreply, #state{}}.
handle_call({claim, What}, {Pid, _} = From, #state{claims = Claims} = State) ->
    case Claims of
        #{What := {Ref, Waiting}} ->
            {noreply, State#state{claims = Claims#{What := {Ref, [From | Waiting]}}}};
        #{} ->
            Ref = monitor(process, Pid, [{tag, {claimant_down, What}}]),
            {reply, granted, State#state{claims = Claims#{What => {Ref, []}}}}
    end;
handle_call({store, Key, Variant, Gen, Bytes, Max}, _From, #state{held = Held} = State) ->
    Row = {content, Key, Variant},
    Size = byte_size(Bytes),
    Now = Held - ets:lookup_element(?TABLE, Row, 4, 0) + Size,
    case ets:lookup(?TABLE, Key) of
        [{_, {_, _, _, _, _, Gen, ExpiresAt}}] when Now =< Max ->
            true = ets:insert(?TABLE, {Row, Gen, ExpiresAt, Size, Bytes}),
            {reply, ok, sweep_later(ExpiresAt, held(Now, State))};
        [{_, {_, _, _, _, _, Gen, _ExpiresAt}}] ->
            {reply, full, State};
        _ ->
            {reply, outdated, State}
    end;
handle_call(clear, _From, State) ->
    true = ets:delete_all_objects(?TABLE),
    {reply, ok, held(0, State)};
handle_call(_Request, _From, State) ->
    {reply, ok, State}.

-spec handle_cast(term(), #state{}) -> {noreply, #state{}}.
handle_cast({done, What}, State) ->
    {noreply, release(What, State)};
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), #state{}) -> {noreply, #state{}}.
handle_info({{claimant_down, What}, _Ref, process, _Pid, _Reason}, State) ->
    {noreply, release(What, State)};
handle_info({timeout, Timer, sweep}, #state{sweep = Timer} = State) ->
    {noreply, sweep(State#state{sweep = undefined})};
handle_info(_Msg, State) ->
    {noreply, State}.

%% A claim is not known here when this process restarted since it was granted.
-spec release(claim(), #state{}) -> #state{}.
release(What, #state{claims = Claims} = State) ->
    case maps:take(What, Claims) of
        {{Ref, Waiting}, Rest} ->
            true = demonitor(Ref, [flush]),
            _ = [gen_server:reply(From, ready) || From <- Waiting],
            State#state{claims = Rest};
        error ->
            State
    end.

-spec held(non_neg_integer(), #state{}) -> #state{}.
held(Held, State) ->
    true = ets:insert(?TABLE, {held, Held}),
    State#state{held = Held}.

-spec sweep_later(integer() | infinity, #state{}) -> #state{}.
sweep_later(ExpiresAt, #state{sweep = undefined} = State) when is_integer(ExpiresAt) ->
    State#state{sweep = erlang:start_timer(?SWEEP_MS, self(), sweep)};
sweep_later(_ExpiresAt, State) ->
    State.

%% Give back the bytes that expired. Only this process writes rows with bytes,
%% so none changes between the sum and the delete.
-spec sweep(#state{}) -> #state{}.
sweep(#state{held = Held} = State) ->
    Now = now_ms(),
    Row = {{content, '_', '_'}, '_', '$1', '$2', '_'},
    Expired = [{is_integer, '$1'}, {'<', '$1', Now}],
    Sizes = ets:select(?TABLE, [{Row, Expired, ['$2']}]),
    _ = ets:select_delete(?TABLE, [{Row, Expired, [true]}]),
    Left = held(Held - lists:sum(Sizes), State),
    case ets:select_count(?TABLE, [{Row, [{is_integer, '$1'}], [true]}]) of
        0 -> Left;
        _ -> sweep_later(Now, Left)
    end.

-spec now_ms() -> integer().
now_ms() ->
    erlang:monotonic_time(millisecond).
