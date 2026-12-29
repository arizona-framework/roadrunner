-module(roadrunner_http2_worker_sync).
-moduledoc false.

%% Worker -> conn synchronous frame round-trip, shared by the h2 stream /
%% loop response emitters (a buffered response goes one way, see
%% `roadrunner_http2_stream_worker:send_buffered/5`).
%% `sync/2` sends a frame request to the conn (via `SendFun`, handed the
%% write's `Ref`) and blocks for the conn's answer to that write, given
%% once on every path while the conn lives: `{h2_send_ack, Ref}` once it
%% is on the wire, or `{h2_send_reset, Ref, StreamId, Why}` when the
%% stream is reset first (or was already gone). The reset the conn tells
%% the worker itself (`{h2_stream_reset, _, Why}`) ends the wait too. A
%% reset exits the worker with `stream_reset`, the reset put back in the
%% mailbox as `{h2_stream_reset, StreamId, Why}` for the code the exit
%% unwinds to learn why (`roadrunner_grpc` reports a call the server cut).
%%
%% The ack never arrives once the conn is gone, and no one links a writer
%% to it, so a `sync/2` also ends when the conn does, with `conn_down`.
%% The worker watches the conn once for all its writes: the stream / loop
%% emitters call `monitor_conn/1` before their first sync (a buffered
%% response never waits on the conn, so it skips that). Another process that
%% the handler lets write watches it for each write.

-export([monitor_conn/1, sync/2, send_headers/5, send_data/5]).

%% The conn that the calling process watches, in its process dictionary.
-define(WATCHED, {?MODULE, watched}).

-doc false.
-spec monitor_conn(pid()) -> reference().
monitor_conn(ConnPid) ->
    _ = put(?WATCHED, ConnPid),
    monitor(process, ConnPid).

-doc false.
-spec sync(pid(), fun((reference()) -> ok)) -> ok.
sync(ConnPid, SendFun) ->
    case get(?WATCHED) of
        ConnPid ->
            await(ConnPid, SendFun);
        _ ->
            Mon = monitor(process, ConnPid),
            try
                await(ConnPid, SendFun)
            after
                demonitor(Mon, [flush])
            end
    end.

-spec await(pid(), fun((reference()) -> ok)) -> ok.
await(ConnPid, SendFun) ->
    Ref = make_ref(),
    ok = SendFun(Ref),
    receive
        {h2_send_ack, Ref} ->
            ok;
        {h2_send_reset, Ref, StreamId, Why} ->
            _ = (self() ! {h2_stream_reset, StreamId, Why}),
            exit(stream_reset);
        {h2_stream_reset, _StreamId, _Why} = Reset ->
            _ = (self() ! Reset),
            exit(stream_reset);
        {'DOWN', _MonRef, process, ConnPid, _Reason} ->
            %% Told only once: a handler that catches this and writes again
            %% has to watch again.
            _ = erase(?WATCHED),
            exit(conn_down)
    end.

%% Send a HEADERS frame for `StreamId` and wait for the conn's ack.
-doc false.
-spec send_headers(
    pid(), pos_integer(), roadrunner_http:status(), roadrunner_http:headers(), boolean()
) -> ok.
send_headers(ConnPid, StreamId, Status, Headers, EndStream) ->
    sync(ConnPid, fun(Ref) ->
        _ = (ConnPid ! {h2_send_headers, self(), Ref, StreamId, Status, Headers, EndStream}),
        ok
    end).

%% Send DATA for `StreamId` and wait for the conn's ack. `Size` is
%% `iolist_size(Data)`, taken by the caller in this worker: a handler's
%% non-iodata `Data` crashes the worker there, so the conn resets just
%% this stream instead of crashing on it with every stream it carries,
%% and the conn reads the size instead of walking the data again.
-doc false.
-spec send_data(pid(), pos_integer(), iodata(), non_neg_integer(), boolean()) -> ok.
send_data(ConnPid, StreamId, Data, Size, EndStream) ->
    sync(ConnPid, fun(Ref) ->
        _ = (ConnPid ! {h2_send_data, self(), Ref, StreamId, Data, Size, EndStream}),
        ok
    end).
