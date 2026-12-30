-module(roadrunner_http1).
-moduledoc false.

%% HTTP/1.1 wire codec — pure binary parsers and encoders.
%%
%% All functions are pure and incremental: parsers accept partial inputs
%% and return `{more, _}` until a complete unit can be decoded. They never
%% raise on hostile input — malformed bytes from the wire become
%% tagged `{error, _}` results, leaving the caller in control of the
%% response (`400`, `414`, `431`, etc.).

-export([
    parse_request_line/1,
    parse_headers/1,
    parse_request/1,
    parse_request/2,
    parse_head_again/2,
    parse_chunk/1,
    parse_chunk/2,
    parse_chunk/3,
    parse_chunk_part/4,
    response/3,
    response/4,
    compute_cached_decisions/1,
    framing/1,
    expectation/1,
    connection_lower/1
]).

-on_load(init_patterns/0).

-define(MAX_REQUEST_LINE, 8192).
-define(MAX_HEADER_LINE, 8192).
-define(MAX_HEADER_BLOCK, 10240).
-define(MAX_HEADER_COUNT, 100).
%% How much of an incomplete head may come before it is parsed again
%% (`parse_head_again/2`).
-define(HEAD_STEP, 1024).
%% The largest chunk `parse_chunk_part/4` waits to have whole; a larger one
%% comes in parts as it arrives.
-define(WHOLE_CHUNK, 65536).
-define(MAX_CHUNK_HEADER, 8192).

-include("roadrunner_swar.hrl").
-include("roadrunner_length.hrl").

%% `binary:match/2` accepts a pre-compiled pattern (`binary:cp()`), and
%% the compile cost is non-trivial. Microbench (OTP 29.0, single-byte
%% LF in a 56-byte header block, 200k iterations):
%%   raw `<<$\n>>`         : 32 ms
%%   compiled              : 16 ms  (50% faster)
%%   re:run with compiled  : 57 ms  (78% slower than raw — don't switch)
%% We compile the patterns the parser uses repeatedly and stash them in
%% `persistent_term` so each call reads a constant — `persistent_term:get/1`
%% measured at the same speed as a bound variable.
-define(LF_KEY, {?MODULE, lf_cp}).
-define(HEAD_END_KEY, {?MODULE, head_end}).

%% RFC 9110 §5.6.2 tchar as a guard: ALPHA, DIGIT and the marks
%% `!#$%&'*+-.^_`|~`.
-define(IS_TOKEN_CHAR(C),
    ((C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $! orelse C =:= $# orelse C =:= $$ orelse
        C =:= $% orelse C =:= $& orelse C =:= $' orelse C =:= $* orelse C =:= $+ orelse
        C =:= $- orelse C =:= $. orelse C =:= $^ orelse C =:= $_ orelse C =:= $` orelse
        C =:= $| orelse C =:= $~)
).
-define(SPACE_KEY, {?MODULE, space_cp}).
-define(DATE_LINE_KEY, {?MODULE, date_line}).

%% Module-local aliases for the shared HTTP primitives so this
%% module's specs stay readable. The canonical, exported type lives
%% at `roadrunner_http:<name>/0` — that's where cross-module callers
%% should reference it from.
-type version() :: roadrunner_http:version().
-type headers() :: roadrunner_http:headers().
%% `{MaxBlock, MaxCount}`: the header block's byte and line caps.
-type header_limits() :: {pos_integer(), pos_integer()}.
-type headers_result() ::
    {ok, headers(), binary()}
    | {more, undefined}
    | {error, bad_header | header_too_long | header_block_too_long | too_many_headers}.
-type status() :: roadrunner_http:status().

%% What the conn layer needs from the request's case-insensitive
%% headers, worked out once in `compute_cached_decisions/1`'s header
%% walk. `has_host` and `has_content_type` only feed `parse_request/2`'s
%% checks; the rest is read through `framing/1`, `expectation/1` and
%% `connection_lower/1`.
%% How a well-framed request body is delimited.
-type body_framing() :: none | chunked | {content_length, non_neg_integer()}.

%% A request body's framing, as `framing/1` reports it.
-type framing() ::
    body_framing()
    | {error, bad_content_length | bad_transfer_encoding | unsupported_transfer_coding}.

%% The request's Transfer-Encoding list so far: absent, `chunked` alone,
%% only other codings, other codings then a final `chunked`, or spoiled
%% (chunked not last, chunked twice, or a line with no coding).
-type te_state() :: none | chunked | other | coded_chunked | bad.

-record(cached_decisions, {
    framing :: framing(),
    expectation :: none | continue | unsupported,
    connection_lower :: binary(),
    has_host :: boolean() | multiple | invalid | empty,
    has_content_type :: boolean() | multiple
}).
-opaque cached_decisions() :: #cached_decisions{}.
-export_type([cached_decisions/0, framing/0, body_framing/0]).

-doc """
Parse the HTTP/1.1 request line.

On success returns the method, request-target, version, and the bytes
that follow the terminating CRLF (the start of the header block).

The request line is capped at 8192 bytes per OTP hardening guidance;
oversized lines are rejected with `request_line_too_long` so the
connection layer can answer `414 URI Too Long`.

Bare LF terminators are rejected as `bad_request_line` per RFC 9112 §2.2.
So are a target with bytes outside US-ASCII, an asterisk-form (`*`)
target on any method but OPTIONS, an authority-form (`host:port`)
target, and an absolute-form target that isn't an `http` or `https` URI
with a valid host (RFC 9112 §3.2). An accepted absolute-form target is
returned as sent; `parse_request/2` turns it into its origin-form and
takes the Host from it. A CONNECT request returns `not_implemented`:
roadrunner doesn't open tunnels, so the connection layer answers
`501 Not Implemented`.
""".
%% The {more, undefined} return is a deliberate narrowing of the broader
%% {more, undefined | pos_integer()} shape used elsewhere — we do not yet
%% hint at how many more bytes the caller should read. Widen if/when needed.
-spec parse_request_line(binary()) ->
    {ok, Method :: binary(), Target :: binary(), version(), Rest :: binary()}
    | {more, undefined}
    | {error, bad_request_line | bad_version | request_line_too_long | not_implemented}.
%% RFC 9112 §2.2 robustness allowance: a server SHOULD ignore at least
%% one empty line received prior to the request-line. We strip one
%% optional leading `\r\n` and then parse normally. Two consecutive
%% leading CRLFs still fail (the second one becomes a malformed
%% request-line) so this doesn't open a slowloris-style padding vector.
parse_request_line(Bin) ->
    parse_request_line(Bin, ?MAX_REQUEST_LINE).

%% Internal — `MaxReqLine` caps the request-line length. `parse_request/2`
%% threads the listener's configured limit; the public `parse_request_line/1`
%% above passes the `?MAX_REQUEST_LINE` default.
-spec parse_request_line(binary(), pos_integer()) ->
    {ok, Method :: binary(), Target :: binary(), version(), Rest :: binary()}
    | {more, undefined}
    | {error, bad_request_line | bad_version | request_line_too_long | not_implemented}.
parse_request_line(Bin, MaxReqLine) ->
    %% The internal variant also returns `Path` (the target with any `?query`
    %% sliced off, captured for free during target validation). The public
    %% contract is the documented 5-tuple, so drop it here; `parse_request/2`
    %% calls the path-carrying variant directly and stores `Path`.
    case parse_request_line_p(Bin, MaxReqLine) of
        {ok, Method, Target, _Path, Version, Rest} -> {ok, Method, Target, Version, Rest};
        Other -> Other
    end.

%% Path-carrying variant of `parse_request_line/2`: same logic, but the success
%% tuple also returns the `?`-free path captured during target validation.
-spec parse_request_line_p(binary(), pos_integer()) ->
    {ok, Method :: binary(), Target :: binary(), Path :: binary(), version(), Rest :: binary()}
    | {more, undefined}
    | {error, bad_request_line | bad_version | request_line_too_long | not_implemented}.
parse_request_line_p(<<"\r\n", Rest/binary>>, MaxReqLine) ->
    request_line(Rest, MaxReqLine);
parse_request_line_p(Bin, MaxReqLine) when is_binary(Bin) ->
    request_line(Bin, MaxReqLine).

%% One pass over the request line: a standard method and its space
%% matched as a literal (an extension method walked as uppercase letters
%% to its space), the target scanned 7 bytes at a time up to the space
%% (splitting the path at `?`), then `HTTP/1.x\r\n` matched directly.
%% That replaces the LF search, the `binary:split/3` on spaces and the
%% separate method/target/version checks (a 1-header GET parses in about
%% half the time). Anything else (a partial line, any error, a line over
%% the limit) returns `slow` and takes `do_parse_request_line/4`, which
%% only tells those apart.
-spec request_line(binary(), pos_integer()) ->
    {ok, Method :: binary(), Target :: binary(), Path :: binary(), version(), Rest :: binary()}
    | {more, undefined}
    | {error, bad_request_line | bad_version | request_line_too_long | not_implemented}.
request_line(Bin, MaxReqLine) ->
    case fast_request_line(Bin, MaxReqLine) of
        slow ->
            do_parse_request_line(
                Bin, persistent_term:get(?LF_KEY), persistent_term:get(?SPACE_KEY), MaxReqLine
            );
        {ok, Method, Target, _Path, _Version, _Rest} = Parsed ->
            case target_form(Method, Target) of
                ok -> Parsed;
                {error, _} = Error -> Error
            end
    end.

%% RFC 9112 §3.2: which request-target form goes with which method. The
%% origin-form (`/path`) is what nearly every request carries. The
%% absolute-form (`http://host/path`) MUST be accepted too (§3.2.2), for
%% an `http` or `https` URI whose authority is a valid host
%% (`absolute_target/1`); `parse_request/2` then routes on its path. The
%% asterisk-form is only for a server-wide OPTIONS (§3.2.4), so `GET *`
%% is a bad request line. CONNECT asks for a tunnel, which roadrunner
%% doesn't open, so it is not implemented (RFC 9110 §9.3.6, §15.6.2)
%% whatever its target; and the authority-form (`host:port`) belongs to
%% CONNECT alone (§3.2.3), so with any other method it is a bad request
%% line too.
-spec target_form(binary(), binary()) -> ok | {error, bad_request_line | not_implemented}.
target_form(~"CONNECT", _Target) ->
    {error, not_implemented};
target_form(_Method, <<$/, _/binary>>) ->
    ok;
target_form(~"OPTIONS", ~"*") ->
    ok;
target_form(_Method, Target) ->
    case absolute_target(Target) of
        {ok, _Authority, _Origin} -> ok;
        error -> {error, bad_request_line}
    end.

%% An absolute-form target `http://authority[/path][?query]` (or `https`,
%% the scheme case-insensitive, RFC 3986 §3.1), split into its authority
%% and its origin-form: the path and query with an empty path read as
%% `/` (RFC 9110 §4.2.3). The authority must pass `valid_host/1`, which
%% also refuses the userinfo an http URI no longer carries (RFC 9110
%% §4.2.4) and an empty host (§4.2.1). Any other scheme names nothing an
%% origin server can serve.
-spec absolute_target(binary()) -> {ok, binary(), binary()} | error.
absolute_target(<<H, T1, T2, P, "://", Rest/binary>>) when
    H bor 16#20 =:= $h, T1 bor 16#20 =:= $t, T2 bor 16#20 =:= $t, P bor 16#20 =:= $p
->
    authority(Rest, 0);
absolute_target(<<H, T1, T2, P, S, "://", Rest/binary>>) when
    H bor 16#20 =:= $h,
    T1 bor 16#20 =:= $t,
    T2 bor 16#20 =:= $t,
    P bor 16#20 =:= $p,
    S bor 16#20 =:= $s
->
    authority(Rest, 0);
absolute_target(_Target) ->
    error.

%% The authority runs to the first `/` or `?`.
-spec authority(binary(), non_neg_integer()) -> {ok, binary(), binary()} | error.
authority(Rest, Len) ->
    case Rest of
        <<Authority:Len/binary, $/, _/binary>> -> checked_authority(Rest, Authority, Len);
        <<Authority:Len/binary, $?, _/binary>> -> checked_authority(Rest, Authority, Len);
        <<Authority:Len/binary>> -> checked_authority(Rest, Authority, Len);
        _ -> authority(Rest, Len + 1)
    end.

-spec checked_authority(binary(), binary(), non_neg_integer()) ->
    {ok, binary(), binary()} | error.
checked_authority(Rest, Authority, Len) ->
    case roadrunner_http:valid_host(Authority) of
        true ->
            <<_:Len/binary, Origin/binary>> = Rest,
            {ok, Authority, origin(Origin)};
        false ->
            error
    end.

-spec origin(binary()) -> binary().
origin(<<$/, _/binary>> = Origin) -> Origin;
origin(Origin) -> <<$/, Origin/binary>>.

-spec fast_request_line(binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_request_line(<<"GET ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"GET", Bin, Max);
fast_request_line(<<"POST ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"POST", Bin, Max);
fast_request_line(<<"PUT ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"PUT", Bin, Max);
fast_request_line(<<"DELETE ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"DELETE", Bin, Max);
fast_request_line(<<"PATCH ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"PATCH", Bin, Max);
fast_request_line(<<"HEAD ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"HEAD", Bin, Max);
fast_request_line(<<"OPTIONS ", T/binary>> = Bin, Max) -> fast_path(T, T, ~"OPTIONS", Bin, Max);
fast_request_line(Bin, Max) -> fast_method(Bin, Bin, Max).

%% An extension method: uppercase ASCII letters up to the space (see
%% `validate_method/1` for why not the full token grammar).
-spec fast_method(binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_method(<<C, R/binary>>, Bin, Max) when C >= $A, C =< $Z ->
    fast_method(R, Bin, Max);
fast_method(<<$\s, T/binary>>, Bin, Max) ->
    case byte_size(Bin) - byte_size(T) - 1 of
        0 ->
            slow;
        Len ->
            <<Method:Len/binary, _/binary>> = Bin,
            fast_path(T, T, Method, Bin, Max)
    end;
fast_method(_Cur, _Bin, _Max) ->
    slow.

%% The target's path, 7 bytes per step while a word holds no byte <= 0x20,
%% no byte >= 0x7F, no `#` or `\\` and no `?` (the target bytes of
%% `roadrunner_http:valid_target_bytes/1`); `T` is the target's start,
%% `Bin` the line's.
-spec fast_path(binary(), binary(), binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_path(<<X:56, R/binary>> = Cur, T, Method, Bin, Max) ->
    Del = X bxor ?SWAR_BYTES(16#7F),
    Qm = X bxor ?SWAR_BYTES($?),
    Hash = X bxor ?SWAR_BYTES($#),
    Bsl = X bxor ?SWAR_BYTES($\\),
    case
        ?SWAR_HIGH(
            X bor ?SWAR_BELOW(X, 16#21) bor ?SWAR_ZERO(Del) bor ?SWAR_ZERO(Qm) bor
                ?SWAR_ZERO(Hash) bor ?SWAR_ZERO(Bsl)
        )
    of
        0 -> fast_path(R, T, Method, Bin, Max);
        _ -> fast_path_byte(Cur, T, Method, Bin, Max)
    end;
fast_path(Cur, T, Method, Bin, Max) ->
    fast_path_byte(Cur, T, Method, Bin, Max).

-spec fast_path_byte(binary(), binary(), binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_path_byte(<<$\s, R/binary>>, T, Method, Bin, Max) ->
    case byte_size(T) - byte_size(R) - 1 of
        0 ->
            slow;
        Len ->
            <<Target:Len/binary, _/binary>> = T,
            fast_version(R, Method, Target, Target, Bin, Max)
    end;
fast_path_byte(<<$?, R/binary>>, T, Method, Bin, Max) ->
    fast_query(R, T, byte_size(T) - byte_size(R) - 1, Method, Bin, Max);
fast_path_byte(<<C, R/binary>>, T, Method, Bin, Max) when
    C > 16#20, C < 16#7F, C =/= $#, C =/= $\\
->
    fast_path_byte(R, T, Method, Bin, Max);
fast_path_byte(_Cur, _T, _Method, _Bin, _Max) ->
    slow.

%% The query after the first `?` (later `?`s are query bytes), up to the
%% space; `PathLen` is where the path ended.
-spec fast_query(binary(), binary(), non_neg_integer(), binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_query(<<X:56, R/binary>> = Cur, T, PathLen, Method, Bin, Max) ->
    Del = X bxor ?SWAR_BYTES(16#7F),
    Hash = X bxor ?SWAR_BYTES($#),
    Bsl = X bxor ?SWAR_BYTES($\\),
    case
        ?SWAR_HIGH(
            X bor ?SWAR_BELOW(X, 16#21) bor ?SWAR_ZERO(Del) bor ?SWAR_ZERO(Hash) bor
                ?SWAR_ZERO(Bsl)
        )
    of
        0 -> fast_query(R, T, PathLen, Method, Bin, Max);
        _ -> fast_query_byte(Cur, T, PathLen, Method, Bin, Max)
    end;
fast_query(Cur, T, PathLen, Method, Bin, Max) ->
    fast_query_byte(Cur, T, PathLen, Method, Bin, Max).

-spec fast_query_byte(binary(), binary(), non_neg_integer(), binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_query_byte(<<$\s, R/binary>>, T, PathLen, Method, Bin, Max) ->
    TargetLen = byte_size(T) - byte_size(R) - 1,
    <<Target:TargetLen/binary, _/binary>> = T,
    <<Path:PathLen/binary, _/binary>> = Target,
    fast_version(R, Method, Target, Path, Bin, Max);
fast_query_byte(<<C, R/binary>>, T, PathLen, Method, Bin, Max) when
    C > 16#20, C < 16#7F, C =/= $#, C =/= $\\
->
    fast_query_byte(R, T, PathLen, Method, Bin, Max);
fast_query_byte(_Cur, _T, _PathLen, _Method, _Bin, _Max) ->
    slow.

%% The version and the CRLF, with the line (without its CRLF) inside
%% the limit. A higher HTTP/1 minor version (`HTTP/1.2` to `HTTP/1.9`) is
%% served as HTTP/1.1, the highest minor version roadrunner implements, as
%% RFC 9112 §2.3 asks of a recipient; HTTP-version is `DIGIT "." DIGIT`, so
%% a longer minor stays a bad version.
-spec fast_version(binary(), binary(), binary(), binary(), binary(), pos_integer()) ->
    {ok, binary(), binary(), binary(), version(), binary()} | slow.
fast_version(<<"HTTP/1.1\r\n", Rest/binary>>, Method, Target, Path, Bin, Max) when
    byte_size(Bin) - byte_size(Rest) - 2 =< Max
->
    {ok, Method, Target, Path, {1, 1}, Rest};
fast_version(<<"HTTP/1.0\r\n", Rest/binary>>, Method, Target, Path, Bin, Max) when
    byte_size(Bin) - byte_size(Rest) - 2 =< Max
->
    {ok, Method, Target, Path, {1, 0}, Rest};
fast_version(<<"HTTP/1.", Minor, "\r\n", Rest/binary>>, Method, Target, Path, Bin, Max) when
    Minor >= $2, Minor =< $9, byte_size(Bin) - byte_size(Rest) - 2 =< Max
->
    {ok, Method, Target, Path, {1, 1}, Rest};
fast_version(_Cur, _Method, _Target, _Path, _Bin, _Max) ->
    slow.

%% Every complete request line within `MaxReqLine` that is valid takes
%% `fast_request_line/2`, so what reaches here is a line that is still
%% incomplete, over the limit, or invalid; this only tells them apart.
-spec do_parse_request_line(binary(), binary:cp(), binary:cp(), pos_integer()) ->
    {more, undefined}
    | {error, bad_request_line | bad_version | request_line_too_long | not_implemented}.
do_parse_request_line(Bin, LfCp, SpaceCp, MaxReqLine) ->
    case binary:match(Bin, LfCp) of
        nomatch when byte_size(Bin) > MaxReqLine ->
            {error, too_long(Bin, SpaceCp, MaxReqLine)};
        nomatch ->
            {more, undefined};
        {0, 1} ->
            {error, bad_request_line};
        {LfPos, 1} ->
            LineLen = LfPos - 1,
            case Bin of
                <<Line:LineLen/binary, "\r\n", _/binary>> when LineLen =< MaxReqLine ->
                    {error, line_error(Line, SpaceCp)};
                <<_:LineLen/binary, "\r\n", _/binary>> ->
                    {error, too_long(Bin, SpaceCp, MaxReqLine)};
                _ ->
                    {error, bad_request_line}
            end
    end.

%% A request line over the limit. With a space inside the limit, the
%% method ended and the target is what ran long: 414 (RFC 9112 §3). With
%% none, the method alone outgrew the limit, and RFC 9112 §3 answers a
%% method longer than any the server implements with 501; bytes no
%% method may hold make it a bad request line instead.
-spec too_long(binary(), binary:cp(), pos_integer()) ->
    request_line_too_long | not_implemented | bad_request_line.
too_long(Bin, SpaceCp, MaxReqLine) ->
    case binary:match(Bin, SpaceCp, [{scope, {0, MaxReqLine}}]) of
        nomatch ->
            <<Method:MaxReqLine/binary, _/binary>> = Bin,
            case validate_method(Method) of
                ok -> not_implemented;
                error -> bad_request_line
            end;
        _ ->
            request_line_too_long
    end.

%% A complete, invalid request line. With a valid method and target the
%% fast path would have taken it, had the version been `HTTP/1.1` or
%% `HTTP/1.0`, so the version is what is wrong.
-spec line_error(binary(), binary:cp()) -> bad_request_line | bad_version.
line_error(Line, SpaceCp) ->
    case binary:split(Line, SpaceCp, [global]) of
        [Method, Target, _Version] ->
            case validate_method(Method) =:= ok andalso valid_target(Target) of
                true -> bad_version;
                false -> bad_request_line
            end;
        _ ->
            bad_request_line
    end.

%% Custom methods are uppercase ASCII letters only; full RFC 9110 §5.6.2
%% token grammar (digits, lowercase, `-`, etc.) is intentionally not
%% accepted — extension methods like WebDAV's MKCOL or UPnP's M-SEARCH
%% would need it.
-spec validate_method(binary()) -> ok | error.
validate_method(<<>>) -> error;
validate_method(M) -> validate_method_chars(M).

-spec validate_method_chars(binary()) -> ok | error.
validate_method_chars(<<>>) ->
    ok;
validate_method_chars(<<C, Rest/binary>>) when C >= $A, C =< $Z ->
    validate_method_chars(Rest);
validate_method_chars(_) ->
    error.

%% A request-target is valid when non-empty, US-ASCII (RFC 3986 §2; raw
%% UTF-8 or other high bytes must be percent-encoded) and free of CTL, SP
%% and DEL; path and query share that byte class.
-spec valid_target(binary()) -> boolean().
valid_target(<<>>) -> false;
valid_target(Target) -> roadrunner_http:valid_target_bytes(Target).

%% One pass over the usual header line: the name walked to its colon,
%% the value scanned 7 bytes at a time to its CRLF, OWS trimmed, and the
%% line length checked, instead of an LF search, a `binary:split/2` on
%% the colon, a name walk and a value walk (a 13-header browser request
%% parses in about 40% less time). Anything else (a partial line, any
%% error, a line over the limit, obs-fold) takes `parse_header_slow/2` for
%% that line, which decides it exactly as before. A parsed line goes
%% straight on to the next (`header_lines/6`), with the count, consumed
%% bytes and headers so far as arguments: handing each header back in a
%% tuple for a loop to unpack cost about 20 ns per header. Names, values
%% and the request line's parts are sliced with bit-syntax matches, which
%% compile to inline match instructions, rather than `binary:part/3` calls:
%% 6-30% less CPU per parsed request.
%%
%% Interned canonical request-header names, matched with their colon.
%% Each clause head compiles to a `bs_match_string`, and the compiler
%% folds the whole set into a shared-prefix decision tree, so a hit costs
%% one comparison instead of the name walk and the lowercase copy, and
%% yields a shared literal rather than a fresh binary. A miss walks the
%% name below. Only Title-Case names are listed: an already-lowercase
%% name comes back from the walk as a sub-binary without allocating, so
%% interning one would buy nothing. Deliberately no first-byte uppercase
%% gate in front of the table: the decision tree already discriminates
%% from byte 0, and a gate cost every hit a redundant test.
%% `roadrunner_http1_tests` drives each entry, so a clause added here
%% without a test drops coverage below the 100% the precommit gate
%% requires.
-spec fast_header(
    binary(), pos_integer(), non_neg_integer(), non_neg_integer(), headers(), header_limits()
) -> headers_result().
fast_header(<<"\r\n", Rest/binary>>, _Max, _Count, _Consumed, Acc, _Limits) ->
    {ok, lists:reverse(Acc), Rest};
fast_header(<<"Accept:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"accept", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Accept-Charset:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"accept-charset", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Accept-Encoding:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"accept-encoding", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Accept-Language:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"accept-language", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(
    <<"Access-Control-Request-Headers:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits
) ->
    fast_value(~"access-control-request-headers", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(
    <<"Access-Control-Request-Method:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits
) ->
    fast_value(~"access-control-request-method", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Authorization:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"authorization", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Cache-Control:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"cache-control", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Connection:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"connection", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Content-Disposition:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"content-disposition", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Content-Encoding:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"content-encoding", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Content-Language:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"content-language", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Content-Length:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"content-length", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Content-Type:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"content-type", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Cookie:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"cookie", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Date:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"date", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"DNT:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"dnt", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Expect:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"expect", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Forwarded:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"forwarded", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"From:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"from", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Host:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"host", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"If-Match:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"if-match", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"If-Modified-Since:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"if-modified-since", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"If-None-Match:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"if-none-match", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"If-Range:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"if-range", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"If-Unmodified-Since:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"if-unmodified-since", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Max-Forwards:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"max-forwards", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Origin:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"origin", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Pragma:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"pragma", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Proxy-Authorization:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"proxy-authorization", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Range:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"range", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Referer:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"referer", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-Fetch-Dest:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-fetch-dest", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-Fetch-Mode:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-fetch-mode", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-Fetch-Site:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-fetch-site", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-Fetch-User:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-fetch-user", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-WebSocket-Extensions:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-websocket-extensions", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-WebSocket-Key:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-websocket-key", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-WebSocket-Protocol:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-websocket-protocol", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Sec-WebSocket-Version:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"sec-websocket-version", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"TE:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"te", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Trailer:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"trailer", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Transfer-Encoding:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"transfer-encoding", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Upgrade:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"upgrade", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Upgrade-Insecure-Requests:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"upgrade-insecure-requests", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"User-Agent:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"user-agent", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"Via:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"via", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"X-Forwarded-For:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"x-forwarded-for", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"X-Forwarded-Host:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"x-forwarded-host", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"X-Forwarded-Proto:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"x-forwarded-proto", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"X-Real-IP:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"x-real-ip", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(<<"X-Requested-With:", V/binary>> = Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_value(~"x-requested-with", V, Bin, Max, Count, Consumed, Acc, Limits);
fast_header(Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_name_lower(Bin, Bin, Max, Count, Consumed, Acc, Limits).

%% Walk the name to its colon while every byte is a lowercase tchar; on
%% uppercase switch to `fast_name_upper/3`, which lowercases the name.
-spec fast_name_lower(
    binary(),
    binary(),
    pos_integer(),
    non_neg_integer(),
    non_neg_integer(),
    headers(),
    header_limits()
) -> headers_result().
fast_name_lower(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $a, C =< $z ->
    fast_name_lower(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_lower(<<$-, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_name_lower(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_lower(<<$:, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    case byte_size(Bin) - byte_size(R) - 1 of
        0 ->
            parse_header_slow(Bin, Max);
        Len ->
            <<Name:Len/binary, _/binary>> = Bin,
            fast_value(Name, R, Bin, Max, Count, Consumed, Acc, Limits)
    end;
fast_name_lower(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $0, C =< $9 ->
    fast_name_lower(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_lower(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $A, C =< $Z ->
    fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_lower(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    case is_tchar(C) of
        true -> fast_name_lower(R, Bin, Max, Count, Consumed, Acc, Limits);
        false -> parse_header_slow(Bin, Max)
    end;
fast_name_lower(<<>>, Bin, Max, _Count, _Consumed, _Acc, _Limits) ->
    parse_header_slow(Bin, Max).

-spec fast_name_upper(
    binary(),
    binary(),
    pos_integer(),
    non_neg_integer(),
    non_neg_integer(),
    headers(),
    header_limits()
) -> headers_result().
fast_name_upper(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $a, C =< $z ->
    fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_upper(<<$-, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_upper(<<$:, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    Len = byte_size(Bin) - byte_size(R) - 1,
    <<Name:Len/binary, _/binary>> = Bin,
    fast_value(roadrunner_bin:ascii_lowercase(Name), R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_upper(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $0, C =< $9 ->
    fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_upper(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when C >= $A, C =< $Z ->
    fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
fast_name_upper(<<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) ->
    case is_tchar(C) of
        true -> fast_name_upper(R, Bin, Max, Count, Consumed, Acc, Limits);
        false -> parse_header_slow(Bin, Max)
    end;
fast_name_upper(<<>>, Bin, Max, _Count, _Consumed, _Acc, _Limits) ->
    parse_header_slow(Bin, Max).

%% RFC 9110 §5.6.2 tchar mark fallback. The fast name walkers above
%% handle ALPHA / DIGIT / `-` inline; this only sees the remaining
%% punctuation marks plus invalid bytes, so the alpha/digit/dash
%% branches are pruned vs the spec's full tchar grammar.
-spec is_tchar(byte()) -> boolean().
is_tchar(C) when
    C =:= $!;
    C =:= $#;
    C =:= $$;
    C =:= $%;
    C =:= $&;
    C =:= $';
    C =:= $*;
    C =:= $+;
    C =:= $-;
    C =:= $.;
    C =:= $^;
    C =:= $_;
    C =:= $`;
    C =:= $|;
    C =:= $~
->
    true;
is_tchar(_) ->
    false.

%% Skip leading OWS, scan the value to its CRLF, check the line length
%% (without the CRLF) against the limit, and trim trailing OWS; then go on
%% to the next line.
-spec fast_value(
    binary(),
    binary(),
    binary(),
    pos_integer(),
    non_neg_integer(),
    non_neg_integer(),
    headers(),
    header_limits()
) -> headers_result().
fast_value(Name, <<C, R/binary>>, Bin, Max, Count, Consumed, Acc, Limits) when
    C =:= $\s; C =:= $\t
->
    fast_value(Name, R, Bin, Max, Count, Consumed, Acc, Limits);
fast_value(Name, Value, Bin, Max, Count, Consumed, Acc, Limits) ->
    case scan_value(Value) of
        slow ->
            parse_header_slow(Bin, Max);
        Rest when byte_size(Bin) - byte_size(Rest) - 2 =< Max ->
            RawLen = byte_size(Value) - byte_size(Rest) - 2,
            <<Raw:RawLen/binary, _/binary>> = Value,
            header_lines(
                Rest,
                Count + 1,
                Consumed + byte_size(Bin) - byte_size(Rest),
                Max,
                Limits,
                [{Name, trim_trailing_ows(Raw)} | Acc]
            );
        _Rest ->
            parse_header_slow(Bin, Max)
    end.

%% Scan a header value to its CRLF, rejecting CR, LF, NUL and the other
%% CTL bytes (HTAB allowed; bytes >= 0x80 accepted leniently, same as
%% cowboy). SWAR, 7 bytes per step (see `roadrunner_swar.hrl`): a word
%% flags on a byte below 0x20 or a 0x7F. The byte loop finishes from the
%% first word that flags (a tab, the CRLF, or a bad byte). Returns the
%% bytes after the CRLF, or `slow`.
-spec scan_value(binary()) -> binary() | slow.
scan_value(<<X:56, R/binary>> = Bin) ->
    Y = X bxor ?SWAR_BYTES(16#7F),
    case ?SWAR_HIGH(?SWAR_BELOW(X, 16#20) bor ?SWAR_ZERO(Y)) of
        0 -> scan_value(R);
        _ -> scan_value_byte(Bin)
    end;
scan_value(Bin) ->
    scan_value_byte(Bin).

-spec scan_value_byte(binary()) -> binary() | slow.
scan_value_byte(<<"\r\n", R/binary>>) ->
    R;
scan_value_byte(<<C, R/binary>>) when
    C =:= 16#09;
    C >= 16#20, C =< 16#7E;
    C >= 16#80
->
    scan_value_byte(R);
scan_value_byte(_) ->
    slow.

-spec trim_trailing_ows(binary()) -> binary().
trim_trailing_ows(<<>>) ->
    <<>>;
trim_trailing_ows(Value) ->
    Len = byte_size(Value) - 1,
    case Value of
        <<Trimmed:Len/binary, C>> when C =:= $\s; C =:= $\t -> trim_trailing_ows(Trimmed);
        _ -> Value
    end.

%% Every complete header line within `MaxLine` that is valid takes
%% `fast_header/6`, so what reaches here is a line that is still
%% incomplete, over the limit, or invalid; this only tells them apart.
-spec parse_header_slow(binary(), pos_integer()) ->
    {more, undefined} | {error, bad_header | header_too_long}.
parse_header_slow(Bin, MaxLine) ->
    case binary:match(Bin, persistent_term:get(?LF_KEY)) of
        nomatch when byte_size(Bin) > MaxLine ->
            {error, header_too_long};
        nomatch ->
            {more, undefined};
        {0, 1} ->
            {error, bad_header};
        {LfPos, 1} ->
            LineLen = LfPos - 1,
            case Bin of
                <<_:LineLen/binary, "\r\n", _/binary>> when LineLen > MaxLine ->
                    {error, header_too_long};
                _ ->
                    {error, bad_header}
            end
    end.

-doc """
Parse the full HTTP/1.1 header block.

Parses header lines until the empty line that ends the block,
returning the accumulated headers in wire order (repeated headers
preserved as separate entries — important for `Set-Cookie`).

Enforces three hardening limits per OTP PR #11073:
- `max_header_count` = 100
- `max_header_block` = 10240 bytes (cumulative)
- HTTP request smuggling: rejects any block that mixes
  `Transfer-Encoding` with `Content-Length`, or that contains
  multiple `Content-Length` headers with differing values.
""".
-spec parse_headers(binary()) ->
    {ok, headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing}.
parse_headers(Bin) ->
    parse_headers(Bin, {?MAX_HEADER_LINE, ?MAX_HEADER_BLOCK, ?MAX_HEADER_COUNT}).

%% Internal — `Limits` is `{MaxLine, MaxBlock, MaxCount}`, bundled into
%% one tuple so the per-header loop carries a single extra arg rather than
%% three. `parse_request/2` threads the listener's configured limits;
%% `parse_headers/1` above passes the macro defaults.
-spec parse_headers(binary(), {pos_integer(), pos_integer(), pos_integer()}) ->
    {ok, headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing}.
parse_headers(Bin, {MaxLine, MaxBlock, MaxCount}) when is_binary(Bin) ->
    case header_lines(Bin, 0, 0, MaxLine, {MaxBlock, MaxCount}, []) of
        {ok, Headers, Rest} ->
            case check_framing(Headers) of
                ok -> {ok, Headers, Rest};
                error -> {error, conflicting_framing}
            end;
        Other ->
            Other
    end.

%% Tail-recursive over the header lines: the count, consumed-byte tally
%% and the parsed pairs thread forward as arguments (pairs consed in
%% reverse, flipped once at the terminating blank line), through the fast
%% path (`fast_header/6`). A line it doesn't take ends the walk in
%% `parse_header_slow/2`, which tells an incomplete line from a bad one.
-spec header_lines(
    binary(), non_neg_integer(), non_neg_integer(), pos_integer(), header_limits(), headers()
) -> headers_result().
header_lines(_Bin, Count, _Consumed, _MaxLine, {_MaxBlock, MaxCount}, _Acc) when
    Count > MaxCount
->
    {error, too_many_headers};
header_lines(_Bin, _Count, Consumed, _MaxLine, {MaxBlock, _MaxCount}, _Acc) when
    Consumed > MaxBlock
->
    {error, header_block_too_long};
header_lines(Bin, Count, Consumed, MaxLine, Limits, Acc) ->
    fast_header(Bin, MaxLine, Count, Consumed, Acc, Limits).

%% Reject the two classic smuggling shapes:
%% 1. Transfer-Encoding present alongside any Content-Length.
%% 2. Multiple Content-Length headers with differing values.
%% One pass over the header list collects the TE-present flag and every
%% Content-Length value; `decide_framing/2` then drives the verdict from
%% those two summaries.
-spec check_framing(headers()) -> ok | error.
check_framing(Headers) ->
    scan_framing(Headers, false, []).

-spec scan_framing(headers(), boolean(), [binary()]) -> ok | error.
scan_framing([], HasTE, Cls) ->
    decide_framing(HasTE, Cls);
scan_framing([{~"transfer-encoding", _} | Rest], _HasTE, Cls) ->
    scan_framing(Rest, true, Cls);
scan_framing([{~"content-length", V} | Rest], HasTE, Cls) ->
    scan_framing(Rest, HasTE, [V | Cls]);
scan_framing([_ | Rest], HasTE, Cls) ->
    scan_framing(Rest, HasTE, Cls).

%% `Cls` order is irrelevant — `check_cls_consistent/2` does a pairwise
%% pivot-vs-rest compare, so the reversed-by-cons accumulator is fine.
-spec decide_framing(boolean(), [binary()]) -> ok | error.
decide_framing(true, []) -> ok;
decide_framing(false, []) -> ok;
decide_framing(false, [V | Rest]) -> check_cls_consistent(V, Rest);
decide_framing(true, [_ | _]) -> error.

-spec check_cls_consistent(binary(), [binary()]) -> ok | error.
check_cls_consistent(_, []) -> ok;
check_cls_consistent(V, [V | Rest]) -> check_cls_consistent(V, Rest);
check_cls_consistent(_, _) -> error.

%% Walk a parsed header list once and return pre-computed decisions
%% for the case-insensitive headers that the connection layer reads
%% on every request.
%%
%% Internal hot-path helper — not part of the public handler API. The
%% result is stashed on the request map's `cached_decisions` field
%% for `roadrunner_conn` to read through `framing/1`, `expectation/1`
%% and `connection_lower/1`; handlers should ignore it.
%%
%% Header names are already lowercased by `parse_headers/1`; this pass
%% also lowercases the value of `Connection` (whose tokens are
%% case-insensitive per RFC 9110) and computes booleans for
%% `Transfer-Encoding: chunked` and what `Expect` asks for.
%%
%% Reusing the cached values avoids ~3 lowercase scans per request on
%% the hot path measured via `scripts/stress.escript --profile`.
-doc false.
-spec compute_cached_decisions(headers()) -> cached_decisions().
compute_cached_decisions(Headers) ->
    compute_cached_decisions_loop(Headers, none, none, ~"", none, false, false).

%% The decisions travel as arguments and become the record once, at the
%% end: updating a 7-key map per relevant header copied it each time, which
%% cost a POST with Host, Content-Type, Content-Length and Connection about
%% 50 ns more.
-spec compute_cached_decisions_loop(
    headers(),
    TransferEncoding :: te_state(),
    Expectation :: none | continue | unsupported,
    ConnectionLower :: binary(),
    ContentLength :: none | {ok, non_neg_integer()} | {error, bad_content_length},
    HasHost :: boolean() | multiple | invalid | empty,
    HasContentType :: boolean() | multiple
) -> cached_decisions().
compute_cached_decisions_loop([], TE, Expect, Conn, CL, Host, CT) ->
    #cached_decisions{
        framing = framing(TE, CL),
        expectation = Expect,
        connection_lower = Conn,
        has_host = Host,
        has_content_type = CT
    };
%% Each field's canonical lowercase value gets a literal clause ahead
%% of that field's general clause. The literal is its own lowercase, so
%% `ascii_lowercase/1` would walk it only to hand back the same term;
%% matching the clause head compares it once instead.
%%
%% Transfer-Encoding lines combine into one list (RFC 9110 §5.3), walked
%% coding by coding across lines (`te_codings/3`). Only a list that is
%% `chunked` alone frames the body. Chunked must be the final coding and
%% appear once (RFC 9112 §6.1, §6.3), so a list where it is not last, or
%% twice, frames as `{error, bad_transfer_encoding}` (400 and close). A list
%% that ends in a single chunked after codings roadrunner doesn't implement
%% (`gzip, chunked`) has a known length but a body it can't decode: that is
%% `{error, unsupported_transfer_coding}`, answered 501 and close (RFC 9112
%% §6.1: a server SHOULD answer a transfer coding it does not understand
%% with 501). The common single `chunked` line takes the literal clause.
compute_cached_decisions_loop(
    [{~"transfer-encoding", ~"chunked"} | Rest], none, Expect, Conn, CL, Host, CT
) ->
    compute_cached_decisions_loop(Rest, chunked, Expect, Conn, CL, Host, CT);
compute_cached_decisions_loop(
    [{~"transfer-encoding", V} | Rest], TE, Expect, Conn, CL, Host, CT
) ->
    compute_cached_decisions_loop(
        Rest, te_codings(roadrunner_bin:ascii_lowercase(V), TE, false), Expect, Conn, CL, Host, CT
    );
compute_cached_decisions_loop([{~"expect", V} | Rest], TE, Was, Conn, CL, Host, CT) ->
    %% Every `Expect` line counts: one unsupported member anywhere makes
    %% the whole request's expectation unsupported.
    Expect =
        case {Was, roadrunner_http:expectation(V)} of
            {unsupported, _} -> unsupported;
            {continue, none} -> continue;
            {_, This} -> This
        end,
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, Host, CT);
compute_cached_decisions_loop(
    [{~"connection", ~"keep-alive"} | Rest], TE, Expect, ~"", CL, Host, CT
) ->
    compute_cached_decisions_loop(Rest, TE, Expect, ~"keep-alive", CL, Host, CT);
compute_cached_decisions_loop(
    [{~"connection", ~"close"} | Rest], TE, Expect, ~"", CL, Host, CT
) ->
    compute_cached_decisions_loop(Rest, TE, Expect, ~"close", CL, Host, CT);
compute_cached_decisions_loop(
    [{~"connection", V} | Rest], TE, Expect, ~"", CL, Host, CT
) ->
    compute_cached_decisions_loop(
        Rest, TE, Expect, roadrunner_bin:ascii_lowercase(V), CL, Host, CT
    );
compute_cached_decisions_loop(
    [{~"connection", V} | Rest], TE, Expect, Conn, CL, Host, CT
) ->
    %% Repeated `Connection` lines are one list (RFC 9110 §5.3).
    Lower = roadrunner_bin:ascii_lowercase(V),
    compute_cached_decisions_loop(
        Rest, TE, Expect, <<Conn/binary, ", ", Lower/binary>>, CL, Host, CT
    );
compute_cached_decisions_loop(
    [{~"content-length", V} | Rest], TE, Expect, Conn, _CL, Host, CT
) ->
    compute_cached_decisions_loop(
        Rest, TE, Expect, Conn, parse_content_length(V), Host, CT
    );
compute_cached_decisions_loop(
    [{~"content-type", _} | Rest], TE, Expect, Conn, CL, Host, false
) ->
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, Host, true);
compute_cached_decisions_loop(
    [{~"content-type", _} | Rest], TE, Expect, Conn, CL, Host, _CT
) ->
    %% Content-Type is a singleton field (RFC 9110 §5.3, §8.3): a second
    %% line leaves the body's media type ambiguous.
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, Host, multiple);
compute_cached_decisions_loop([{~"host", V} | Rest], TE, Expect, Conn, CL, false, CT) ->
    Host =
        case roadrunner_http:valid_host(V) of
            true -> true;
            false when V =:= <<>> -> empty;
            false -> invalid
        end,
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, Host, CT);
compute_cached_decisions_loop([{~"host", _} | Rest], TE, Expect, Conn, CL, _Host, CT) ->
    %% RFC 9112 §3.2: more than one Host field line is a 400.
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, multiple, CT);
compute_cached_decisions_loop([_ | Rest], TE, Expect, Conn, CL, Host, CT) ->
    compute_cached_decisions_loop(Rest, TE, Expect, Conn, CL, Host, CT).

%% One lowercased Transfer-Encoding line's codings folded into the state
%% of the list so far. Empty list elements and the whitespace around them
%% are skipped (RFC 9110 §5.6.1), so `, chunked` and `chunked ,` are
%% `chunked`; a line with no coding at all spoils the list. A coding runs to
%% the next comma, parameters included, and anything but a bare `chunked` is
%% a coding roadrunner doesn't implement.
-spec te_codings(binary(), te_state(), boolean()) -> te_state().
te_codings(<<>>, State, true) ->
    State;
te_codings(<<>>, _State, false) ->
    bad;
te_codings(<<C, Rest/binary>>, State, Seen) when C =:= $,; C =:= $\s; C =:= $\t ->
    te_codings(Rest, State, Seen);
te_codings(<<"chunked">>, State, _Seen) ->
    te_chunked(State);
te_codings(<<"chunked", C, Rest/binary>>, State, _Seen) when
    C =:= $,; C =:= $\s; C =:= $\t
->
    te_codings(Rest, te_chunked(State), true);
te_codings(Bin, State, _Seen) ->
    te_codings(skip_coding(Bin), te_other(State), true).

-spec skip_coding(binary()) -> binary().
skip_coding(<<$,, _/binary>> = Bin) -> Bin;
skip_coding(<<_, Rest/binary>>) -> skip_coding(Rest);
skip_coding(<<>>) -> <<>>.

%% `chunked` after the list so far: it may only come once, last.
-spec te_chunked(te_state()) -> te_state().
te_chunked(none) -> chunked;
te_chunked(other) -> coded_chunked;
te_chunked(_State) -> bad.

%% Another coding after the list so far: never after chunked.
-spec te_other(te_state()) -> te_state().
te_other(none) -> other;
te_other(other) -> other;
te_other(_State) -> bad.

%% The body's framing. With no Transfer-Encoding the Content-Length
%% decides; `parse_headers/2`'s `check_framing/1` has already rejected
%% TE+CL combos and inconsistent repeated Content-Length lines. Otherwise
%% only `chunked` alone frames the body (see `compute_cached_decisions_loop`).
-spec framing(te_state(), none | {ok, non_neg_integer()} | {error, bad_content_length}) ->
    framing().
framing(none, none) -> none;
framing(none, {ok, N}) -> {content_length, N};
framing(none, {error, _} = Err) -> Err;
framing(chunked, _CL) -> chunked;
framing(coded_chunked, _CL) -> {error, unsupported_transfer_coding};
framing(_TE, _CL) -> {error, bad_transfer_encoding}.

-doc false.
-spec framing(cached_decisions()) -> framing().
framing(#cached_decisions{framing = Framing}) -> Framing.

-doc false.
-spec expectation(cached_decisions()) -> none | continue | unsupported.
expectation(#cached_decisions{expectation = Expectation}) -> Expectation.

%% The request's `Connection` value, lowercased (empty when absent).
-doc false.
-spec connection_lower(cached_decisions()) -> binary().
connection_lower(#cached_decisions{connection_lower = ConnectionLower}) -> ConnectionLower.

-spec parse_content_length(binary()) ->
    {ok, non_neg_integer()} | {error, bad_content_length}.
parse_content_length(V) ->
    case roadrunner_bin:digits_to_integer(V) of
        {ok, _} = Ok -> Ok;
        error -> {error, bad_content_length}
    end.

-doc """
Parse a complete HTTP/1.1 request (request line + header block).

Returns `{ok, Request, Rest}` where `Request` is a map with `method`,
`target`, `version`, and `headers` keys, and `Rest` is the remaining
buffer (the start of the body, not yet framed).

Body framing (Content-Length / chunked) is the next layer's job —
this function stops cleanly at the empty line that terminates the
header block.

Spec deviates from the original plan: the result is a map rather than
a record, so callers don't need to include a header file.
""".
-spec parse_request(binary()) ->
    {ok, roadrunner_req:request(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_request_line
        | bad_version
        | request_line_too_long
        | not_implemented
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing
        | missing_host
        | duplicate_host
        | bad_host
        | duplicate_content_type
        | unsupported_expectation}.
parse_request(Bin) ->
    parse_request(
        Bin, {?MAX_REQUEST_LINE, ?MAX_HEADER_LINE, ?MAX_HEADER_BLOCK, ?MAX_HEADER_COUNT}
    ).

-doc """
Like `parse_request/1`, but with caller-supplied size limits as a
`{MaxRequestLine, MaxHeaderLine, MaxHeaderBlock, MaxHeaderCount}` tuple.
The conn loop passes the listener's configured `http1_*` limits;
`parse_request/1` passes the `?MAX_*` defaults.
""".
-spec parse_request(
    binary(), {pos_integer(), pos_integer(), pos_integer(), pos_integer()}
) ->
    {ok, roadrunner_req:request(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_request_line
        | bad_version
        | request_line_too_long
        | not_implemented
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing
        | missing_host
        | duplicate_host
        | bad_host
        | duplicate_content_type
        | unsupported_expectation}.
parse_request(Bin, {MaxReqLine, MaxHdrLine, MaxHdrBlock, MaxHdrCount}) when is_binary(Bin) ->
    maybe
        {ok, Method, RawTarget, RawPath, Version, Rest} ?= parse_request_line_p(Bin, MaxReqLine),
        {ok, RawHeaders, Rest2} ?= parse_headers(Rest, {MaxHdrLine, MaxHdrBlock, MaxHdrCount}),
        Decisions = compute_cached_decisions(RawHeaders),
        ok ?= validate_host(Version, Decisions, RawTarget),
        ok ?= validate_content_type(Decisions),
        ok ?= validate_expectation(Decisions),
        {Target, Path, Headers} = origin_form(RawTarget, RawPath, RawHeaders),
        Req = #{
            method => Method,
            target => Target,
            path => Path,
            version => Version,
            headers => Headers,
            cached_decisions => Decisions
        },
        #cached_decisions{connection_lower = Connection} = Decisions,
        case Connection of
            _ when Connection =:= ~""; Connection =:= ~"keep-alive"; Connection =:= ~"close" ->
                {ok, Req, Rest2};
            _ ->
                {ok, asking_for_websocket(Connection, Req), Rest2}
        end
    end.

%% A client that asks for a WebSocket names it in `Upgrade` and says so in `Connection`
%% (RFC 9110 §7.8). Some proxies say `Connection: upgrade` with every request, and some
%% clients ask for `h2c`. A longer word that has one of these in it counts too, as the
%% mark is there to miss none (`roadrunner_conn_loop:route/4`).
-spec asking_for_websocket(binary(), roadrunner_req:request()) -> roadrunner_req:request().
asking_for_websocket(Connection, #{headers := Headers} = Req) ->
    maybe
        {_, Protocol} ?= lists:keyfind(~"upgrade", 1, Headers),
        {_, _} ?= binary:match(roadrunner_bin:ascii_lowercase(Protocol), ~"websocket"),
        {_, _} ?= binary:match(Connection, ~"upgrade"),
        Req#{asks_for_websocket => true}
    else
        _ -> Req
    end.

-doc """
Whether to parse a request head again that was incomplete before the last
`New` bytes of `Buf` came: when they end it (its empty line, `\\r\\n\\r\\n`,
may have begun before them), or bring it past another KB. Between those a
parse would say `{more, _}` once more, having read all of the head again, so
a head that comes in small pieces would cost its size once per piece. The
steps of a KB are for what a parse finds before the end: a size limit
passed, or bytes no request has.
""".
-spec parse_head_again(binary(), pos_integer()) -> boolean().
parse_head_again(Buf, New) ->
    Size = byte_size(Buf),
    Before = Size - New,
    Before div ?HEAD_STEP =/= Size div ?HEAD_STEP orelse
        begin
            From = max(0, Before - 3),
            binary:match(Buf, persistent_term:get(?HEAD_END_KEY), [{scope, {From, Size - From}}]) =/=
                nomatch
        end.

%% The request as the router and the handler see it. An origin-form or
%% asterisk-form target is kept as sent. An absolute-form one (already
%% checked by `target_form/2`) is replaced by its origin-form, so the
%% route and `roadrunner_req:qs/1` see `/path?query`, and its authority
%% becomes the Host: RFC 9112 §3.2.2 has the server ignore the received
%% Host for the target's own host (added when an HTTP/1.0 request sent
%% none).
-spec origin_form(binary(), binary(), headers()) -> {binary(), binary(), headers()}.
origin_form(<<$/, _/binary>> = Target, Path, Headers) ->
    {Target, Path, Headers};
origin_form(~"*" = Target, Path, Headers) ->
    {Target, Path, Headers};
origin_form(Target, _Path, Headers) ->
    {ok, Authority, Origin} = absolute_target(Target),
    {Origin, roadrunner_req:target_path(Origin),
        lists:keystore(~"host", 1, Headers, {~"host", Authority})}.

%% More than one Content-Type field line is a 400: the field is a
%% singleton (RFC 9110 §5.3, §8.3), and two values, equal or not, leave
%% the body's media type to whichever line a reader picks.
-spec validate_content_type(cached_decisions()) ->
    ok | {error, duplicate_content_type}.
validate_content_type(#cached_decisions{has_content_type = multiple}) ->
    {error, duplicate_content_type};
validate_content_type(_Decisions) ->
    ok.

%% An `Expect` asking for anything but `100-continue` is a 417 (RFC 9110
%% §10.1.1): the server can't meet it, and going on would leave the client
%% thinking it was met.
-spec validate_expectation(cached_decisions()) ->
    ok | {error, unsupported_expectation}.
validate_expectation(#cached_decisions{expectation = unsupported}) ->
    {error, unsupported_expectation};
validate_expectation(_Decisions) ->
    ok.

%% RFC 9112 §3.2 / 7230 §5.4: HTTP/1.1 requests MUST include a Host
%% header. Absence is a 400 Bad Request, also a request-smuggling
%% mitigation when proxies forward to backends that disagree on the
%% target host. HTTP/1.0 didn't require it. Whatever the version, a Host
%% that is present must be a valid `uri-host [":" port]` with a non-empty
%% host (`roadrunner_http:valid_host/1`, the check HTTP/2 and HTTP/3 apply
%% to the authority): RFC 9112 §3.2 answers an invalid one with 400 too.
%%
%% An empty Host is a 400 with an origin-form target, as an `http` URI needs a
%% host (RFC 9110 §4.2.1). With an absolute-form one it is ignored, as any other
%% valid Host is there, and the target's authority takes its place
%% (`origin_form/3`, RFC 9112 §3.2.2). That lets nothing through that a Host
%% which names another host does not: a proxy that decides by Host and passes the
%% target on unread is misled by that one already. What stays a 400 beside an
%% absolute-form target is what §3.2 asks for whatever the target: no Host,
%% two of them, equal or not, and one that is no host.
-spec validate_host(version(), cached_decisions(), binary()) ->
    ok | {error, missing_host | duplicate_host | bad_host}.
validate_host(_Version, #cached_decisions{has_host = multiple}, _Target) ->
    {error, duplicate_host};
validate_host(_Version, #cached_decisions{has_host = invalid}, _Target) ->
    {error, bad_host};
validate_host(_Version, #cached_decisions{has_host = empty}, <<$/, _/binary>>) ->
    {error, bad_host};
validate_host(_Version, #cached_decisions{has_host = empty}, ~"*") ->
    {error, bad_host};
validate_host({1, 1}, #cached_decisions{has_host = false}, _Target) ->
    {error, missing_host};
validate_host(_Version, _Decisions, _Target) ->
    ok.

-doc """
Parse a single chunk from a chunked transfer-encoded body.

Returns one of:
- `{ok, Data, Rest}` for a regular chunk — `Data` is the chunk payload,
  `Rest` is the buffer starting at the next chunk header.
- `{ok, last, Trailers, Rest}` when the size-0 last chunk is reached —
  `Trailers` is the (possibly empty) trailer header block, `Rest` is
  whatever follows the empty line that closes it (typically the start
  of the next pipelined message).
- `{more, undefined}` when more bytes are needed.
- `{error, bad_chunk_size}` when the size line doesn't match its
  grammar (bad or missing hex, whitespace not followed by `;`, a
  malformed chunk extension).
- `{error, bad_chunk}` for any other structural failure (oversized
  chunk header, missing CRLF after data).

Chunk extensions are checked against the RFC 9112 §7.1.1 grammar and
then discarded. The chunk header line is capped at 8192 bytes.
""".
-spec parse_chunk(binary()) ->
    {ok, Data :: binary(), Rest :: binary()}
    | {ok, last, Trailers :: headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_chunk_size
        | bad_chunk
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing}.
parse_chunk(Bin) ->
    parse_chunk(Bin, {?MAX_HEADER_LINE, ?MAX_HEADER_BLOCK, ?MAX_HEADER_COUNT}).

-doc """
Like `parse_chunk/1`, but with caller-supplied trailer-header limits as a
`{MaxHeaderLine, MaxHeaderBlock, MaxHeaderCount}` tuple (the same shape
`parse_headers/2` takes; there is no request-line in a trailer block). The
conn loop passes the listener's configured `http1_*` header limits so a
chunked request's trailer headers obey the same caps as its request
headers; `parse_chunk/1` passes the `?MAX_*` defaults.
""".
-spec parse_chunk(binary(), {pos_integer(), pos_integer(), pos_integer()}) ->
    {ok, Data :: binary(), Rest :: binary()}
    | {ok, last, Trailers :: headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_chunk_size
        | bad_chunk
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing}.
parse_chunk(Bin, Limits) ->
    parse_chunk(Bin, Limits, infinity).

-doc """
Like `parse_chunk/2`, but caps the *declared* chunk size against `Budget`
(the caller's remaining `max_content_length` allowance) so an oversized
chunk is rejected on its size line, before its data is buffered.

`Budget` is a `non_neg_integer()` (the cap) or `infinity` (no cap, the
`parse_chunk/1,2` behaviour). A declared size over `Budget` returns
`{error, content_length_too_large}` without waiting for or buffering the
chunk body, so a `7fffffff\r\n` size line can't drive the connection's
heap up before the cap fires.
""".
-spec parse_chunk(
    binary(),
    {pos_integer(), pos_integer(), pos_integer()},
    roadrunner_router:body_limit()
) ->
    {ok, Data :: binary(), Rest :: binary()}
    | {ok, last, Trailers :: headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_chunk_size
        | bad_chunk
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing
        | content_length_too_large}.
parse_chunk(Bin, Limits, Budget) when is_binary(Bin) ->
    case parse_chunk_size_line(Bin) of
        {ok, Size, AfterSize} -> parse_sized_chunk(Size, AfterSize, Limits, Budget);
        {extension, _Length, Size, AfterSize} -> parse_sized_chunk(Size, AfterSize, Limits, Budget);
        Other -> Other
    end.

-spec parse_sized_chunk(
    non_neg_integer(),
    binary(),
    {pos_integer(), pos_integer(), pos_integer()},
    roadrunner_router:body_limit()
) ->
    {ok, binary(), binary()}
    | {ok, last, headers(), binary()}
    | {more, undefined}
    | {error, atom()}.
parse_sized_chunk(0, AfterSize, Limits, _Budget) ->
    parse_last_chunk(AfterSize, Limits);
parse_sized_chunk(Size, _AfterSize, _Limits, Budget) when is_integer(Budget), Size > Budget ->
    {error, content_length_too_large};
parse_sized_chunk(Size, AfterSize, _Limits, _Budget) ->
    parse_chunk_data(Size, AfterSize).

-doc """
Like `parse_chunk/3`, but hands back the data of a chunk over 64 KB as it
arrives instead of waiting for the whole chunk, so a reader holds no more
of a large chunk than the bytes it has received, whatever size the chunk
declares. A chunk up to 64 KB comes whole, as from `parse_chunk/3`. `Left`
is what the chunk an earlier call started handing back in parts still
lacks (`0` between chunks): with `Left > 0`, `Bin` goes on with that
chunk's data.

Returns `{part, Data, Left1}` for a large chunk not yet whole: `Data` is
all of `Bin` that belongs to it (possibly empty, a size line with no data
yet), `Left1` what it still lacks, and nothing of `Bin` is left over. A
chunk whole in `Bin`, the last chunk, `more` and errors are as
`parse_chunk/3` returns them; `more` here means a size line, trailers, a
small chunk's data or a chunk's closing CRLF still to come.

A size line with an extension comes back alone, as `{extension, Length,
Left1, Rest}`: `Length` is the line's, `Left1` bytes of data follow in
`Rest`. The line counts against `Budget`, and the caller takes `Length`
off the next one: a server ought to limit the total length of a body's
extensions (RFC 9112 §7.1.1).
""".
-spec parse_chunk_part(
    binary(),
    {pos_integer(), pos_integer(), pos_integer()},
    roadrunner_router:body_limit(),
    non_neg_integer()
) ->
    {ok, Data :: binary(), Rest :: binary()}
    | {part, Data :: binary(), Left :: pos_integer()}
    | {extension, Length :: pos_integer(), Left :: pos_integer(), Rest :: binary()}
    | {ok, last, Trailers :: headers(), Rest :: binary()}
    | {more, undefined}
    | {error,
        bad_chunk_size
        | bad_chunk
        | bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing
        | content_length_too_large}.
parse_chunk_part(Bin, _Limits, _Budget, Left) when is_binary(Bin), Left > 0 ->
    chunk_data_part(Left, Bin);
parse_chunk_part(Bin, Limits, Budget, 0) when is_binary(Bin) ->
    case parse_chunk_size_line(Bin) of
        {ok, 0, AfterSize} ->
            parse_last_chunk(AfterSize, Limits);
        {ok, Size, _AfterSize} when is_integer(Budget), Size > Budget ->
            {error, content_length_too_large};
        {ok, Size, AfterSize} when Size > ?WHOLE_CHUNK ->
            chunk_data_part(Size, AfterSize);
        {ok, Size, AfterSize} ->
            parse_chunk_data(Size, AfterSize);
        {extension, _Length, 0, AfterSize} ->
            parse_last_chunk(AfterSize, Limits);
        {extension, Length, Size, _AfterSize} when is_integer(Budget), Length + Size > Budget ->
            {error, content_length_too_large};
        Other ->
            Other
    end.

%% A large chunk's data with `Size` bytes of it still to come: part of it
%% when `Bin` holds less, else the whole rest and its CRLF.
-spec chunk_data_part(pos_integer(), binary()) ->
    {ok, binary(), binary()}
    | {part, binary(), pos_integer()}
    | {more, undefined}
    | {error, bad_chunk}.
chunk_data_part(Size, Bin) when byte_size(Bin) < Size ->
    {part, Bin, Size - byte_size(Bin)};
chunk_data_part(Size, Bin) ->
    parse_chunk_data(Size, Bin).

-spec parse_last_chunk(binary(), {pos_integer(), pos_integer(), pos_integer()}) ->
    {ok, last, headers(), binary()}
    | {more, undefined}
    | {error,
        bad_header
        | header_too_long
        | header_block_too_long
        | too_many_headers
        | conflicting_framing}.
parse_last_chunk(AfterSize, Limits) ->
    case parse_headers(AfterSize, Limits) of
        {ok, Trailers, Rest} -> {ok, last, Trailers, Rest};
        {more, _} = More -> More;
        {error, _} = Err -> Err
    end.

-spec parse_chunk_data(pos_integer(), binary()) ->
    {ok, binary(), binary()} | {more, undefined} | {error, bad_chunk}.
parse_chunk_data(Size, AfterSize) ->
    case AfterSize of
        <<Data:Size/binary, "\r\n", Rest/binary>> ->
            {ok, Data, Rest};
        _ when byte_size(AfterSize) < Size + 2 ->
            {more, undefined};
        _ ->
            {error, bad_chunk}
    end.

%% `{extension, _, _, _}` is a line that is not a plain size, with its
%% length: one with an extension, or a size with blanks or needless zeros.
-spec parse_chunk_size_line(binary()) ->
    {ok, non_neg_integer(), binary()}
    | {extension, pos_integer(), non_neg_integer(), binary()}
    | {more, undefined}
    | {error, bad_chunk_size | bad_chunk}.
parse_chunk_size_line(Bin) ->
    case chunk_size_fast(Bin, 0, 0) of
        {ok, _Size, _Rest} = Ok -> Ok;
        slow -> parse_chunk_size_line_slow(Bin)
    end.

%% The usual size line is bare hex digits then CRLF (`400\r\n`): read it
%% straight off the buffer, 187 ns -> 43 ns per chunk. Up to 15 digits
%% (60 bits) keeps the size a small integer; anything else (an extension,
%% whitespace, a partial line, more digits, a bad byte) takes the general
%% path below, which decides it exactly as before.
-spec chunk_size_fast(binary(), non_neg_integer(), 0..15) ->
    {ok, non_neg_integer(), binary()} | slow.
chunk_size_fast(<<C, Rest/binary>>, Size, Digits) when Digits < 15, C >= $0, C =< $9 ->
    chunk_size_fast(Rest, Size * 16 + (C - $0), Digits + 1);
chunk_size_fast(<<C, Rest/binary>>, Size, Digits) when Digits < 15, C >= $a, C =< $f ->
    chunk_size_fast(Rest, Size * 16 + (C - $a + 10), Digits + 1);
chunk_size_fast(<<C, Rest/binary>>, Size, Digits) when Digits < 15, C >= $A, C =< $F ->
    chunk_size_fast(Rest, Size * 16 + (C - $A + 10), Digits + 1);
chunk_size_fast(<<"\r\n", Rest/binary>>, Size, Digits) when Digits > 0 ->
    {ok, Size, Rest};
chunk_size_fast(_Bin, _Size, _Digits) ->
    slow.

-spec parse_chunk_size_line_slow(binary()) ->
    {extension, pos_integer(), non_neg_integer(), binary()}
    | {more, undefined}
    | {error, bad_chunk_size | bad_chunk}.
parse_chunk_size_line_slow(Bin) ->
    case chunk_size(Bin, 0, false) of
        {ok, Size, Rest} ->
            case byte_size(Bin) - byte_size(Rest) - 2 of
                Length when Length > ?MAX_CHUNK_HEADER -> {error, bad_chunk};
                Length -> {extension, Length, Size, Rest}
            end;
        more when byte_size(Bin) > ?MAX_CHUNK_HEADER ->
            {error, bad_chunk};
        more ->
            {more, undefined};
        error ->
            {error, bad_chunk_size}
    end.

%% RFC 9112 §7.1: `chunk-size [ chunk-ext ] CRLF`, with chunk-size =
%% 1*HEXDIG, read in one pass that ends at the CRLF: the digits, then the
%% extensions, checked against their grammar and discarded. Whitespace is
%% allowed only as the BWS in front of a `;`, so ` 5` and a bare `5 ` are
%% malformed while `5 ;ext` is fine. A CR, LF, NUL or other byte the
%% grammar has no place for makes the line invalid (RFC 9112 §2.2 says a
%% bare CR MUST be), so two parsers can't disagree on where the size line
%% ends. Running out of bytes before the CRLF is `more`; the caller caps
%% the line's length either way.
-spec chunk_size(binary(), non_neg_integer(), boolean()) ->
    {ok, non_neg_integer(), binary()} | more | error.
chunk_size(_Bin, Acc, _Any) when Acc > ?MAX_DECLARED_LENGTH ->
    %% No chunk can be that large: malformed (400), not over the cap (413).
    error;
chunk_size(<<C, R/binary>>, Acc, _Any) when C >= $0, C =< $9 ->
    chunk_size(R, Acc * 16 + (C - $0), true);
chunk_size(<<C, R/binary>>, Acc, _Any) when C >= $a, C =< $f ->
    chunk_size(R, Acc * 16 + (C - $a + 10), true);
chunk_size(<<C, R/binary>>, Acc, _Any) when C >= $A, C =< $F ->
    chunk_size(R, Acc * 16 + (C - $A + 10), true);
chunk_size(<<>>, _Acc, _Any) ->
    more;
chunk_size(_Ext, _Acc, false) ->
    error;
chunk_size(Ext, Acc, true) ->
    case chunk_ext(Ext) of
        {ok, Rest} -> {ok, Acc, Rest};
        Other -> Other
    end.

%% `chunk-ext = *( BWS ";" BWS chunk-ext-name [ BWS "=" BWS chunk-ext-val ] )`
%% (RFC 9112 §7.1.1), up to the CRLF; returns what follows it.
-spec chunk_ext(binary()) -> {ok, binary()} | more | error.
chunk_ext(<<"\r\n", Rest/binary>>) ->
    {ok, Rest};
chunk_ext(<<"\r">>) ->
    more;
chunk_ext(Bin) ->
    case skip_bws(Bin) of
        <<$;, R/binary>> -> chunk_ext_name(skip_bws(R));
        <<>> -> more;
        _ -> error
    end.

%% chunk-ext-name = token (1*tchar, RFC 9110 §5.6.2), then an optional
%% `BWS "=" BWS chunk-ext-val`. Each token byte is one clause match on
%% `?IS_TOKEN_CHAR/1`, with no call or tuple per byte.
-spec chunk_ext_name(binary()) -> {ok, binary()} | more | error.
chunk_ext_name(<<C, R/binary>>) when ?IS_TOKEN_CHAR(C) -> chunk_ext_name_rest(R);
chunk_ext_name(<<>>) -> more;
chunk_ext_name(_Bin) -> error.

-spec chunk_ext_name_rest(binary()) -> {ok, binary()} | more | error.
chunk_ext_name_rest(<<C, R/binary>>) when ?IS_TOKEN_CHAR(C) -> chunk_ext_name_rest(R);
chunk_ext_name_rest(R) -> chunk_ext_value(R, skip_bws(R)).

%% `R` is what follows the name; `Bws` is `R` with its BWS skipped. With
%% no `=`, the next extension (or the CRLF) starts at `R`, so its own BWS
%% check sees any whitespace there. Whitespace up to the end of the bytes
%% so far could still turn out to precede a `=`, so it asks for more.
-spec chunk_ext_value(binary(), binary()) -> {ok, binary()} | more | error.
chunk_ext_value(_R, <<$=, V/binary>>) ->
    chunk_ext_val(skip_bws(V));
chunk_ext_value(_R, <<>>) ->
    more;
chunk_ext_value(R, _Bws) ->
    chunk_ext(R).

%% chunk-ext-val = token / quoted-string.
-spec chunk_ext_val(binary()) -> {ok, binary()} | more | error.
chunk_ext_val(<<$", Q/binary>>) -> quoted_string(Q);
chunk_ext_val(<<C, R/binary>>) when ?IS_TOKEN_CHAR(C) -> chunk_ext_val_rest(R);
chunk_ext_val(<<>>) -> more;
chunk_ext_val(_Bin) -> error.

-spec chunk_ext_val_rest(binary()) -> {ok, binary()} | more | error.
chunk_ext_val_rest(<<C, R/binary>>) when ?IS_TOKEN_CHAR(C) -> chunk_ext_val_rest(R);
chunk_ext_val_rest(R) -> chunk_ext(R).

%% The body of a quoted-string after its opening DQUOTE (RFC 9110
%% §5.6.4): qdtext or a quoted-pair up to the closing DQUOTE, then the
%% rest of the extension list.
-spec quoted_string(binary()) -> {ok, binary()} | more | error.
quoted_string(<<$", R/binary>>) ->
    chunk_ext(R);
quoted_string(<<$\\, C, R/binary>>) when C =:= $\t; C >= 16#20, C =/= 16#7F ->
    quoted_string(R);
quoted_string(<<C, R/binary>>) when
    C =:= $\t; C =:= $\s; C =:= 16#21; C >= 16#23, C =< 16#5B; C >= 16#5D, C =/= 16#7F
->
    quoted_string(R);
quoted_string(<<>>) ->
    more;
quoted_string(<<$\\>>) ->
    more;
quoted_string(_) ->
    error.

-spec skip_bws(binary()) -> binary().
skip_bws(<<C, R/binary>>) when C =:= $\s; C =:= $\t -> skip_bws(R);
skip_bws(Bin) -> Bin.

-doc """
Build a complete HTTP/1.1 response message.

Returns iodata — caller is free to write directly to a socket without a
flatten step. The caller is responsible for content framing: this
function does **not** auto-inject `Content-Length` or `Transfer-Encoding`
headers, nor a `Server` token (a higher-level builder will do that).

Status reason phrases are looked up for the common HTTP codes; unknown
codes get an empty reason (RFC 9112 §4 makes the phrase optional).
""".
-spec response(StatusCode :: status(), headers(), iodata()) -> iodata().
response(Status, Headers, Body) when is_integer(Status), Status >= 100, Status =< 599 ->
    [status_line(Status), encode_headers(Headers), ~"\r\n", Body].

%% `response/3` with the framework's automatic headers in front, in the
%% order `roadrunner_http:auto_headers/2` prepends them: `Alt-Svc` when
%% the listener co-serves h3 (`AltSvc`, `undefined` otherwise), then
%% `Date` unless the handler set one. The wire bytes match `response/3`
%% over `auto_headers/2`'s list. Both values are server-built (the
%% listener's port, the cached clock), so their lines skip the CR/LF/NUL
%% check handler headers take, and the `Date` line is encoded once a
%% second instead of per response. The conn loop's keep-alive responses
%% (buffered, HEAD, the sendfile head) go through here.
-doc false.
-spec response(status(), headers(), iodata(), binary() | undefined) -> iodata().
response(Status, Headers, Body, AltSvc) when is_integer(Status), Status >= 100, Status =< 599 ->
    [status_line(Status), auto_lines(Headers, AltSvc), encode_headers(Headers), ~"\r\n", Body].

-spec auto_lines(headers(), binary() | undefined) -> iodata().
auto_lines(Headers, undefined) ->
    date_line(Headers);
auto_lines(Headers, AltSvc) ->
    [~"alt-svc: ", AltSvc, ~"\r\n", date_line(Headers)].

-spec date_line(headers()) -> iodata().
date_line(Headers) ->
    case lists:keymember(~"date", 1, Headers) of
        true -> [];
        false -> cached_date_line()
    end.

%% The encoded `date: <IMF-fixdate>\r\n` line, cached per process and
%% keyed by the clock's date stamp (`roadrunner_clock:stamp/0`): an
%% HTTP/1 connection rebuilds it at most once a second, and a hit costs
%% a `persistent_term` read and a dictionary lookup.
-spec cached_date_line() -> binary().
cached_date_line() ->
    case roadrunner_clock:stamp() of
        undefined ->
            Now = erlang:system_time(second),
            <<"date: ", (roadrunner_clock:format(Now))/binary, "\r\n">>;
        Stamp ->
            case get(?DATE_LINE_KEY) of
                {Stamp, Line} ->
                    Line;
                _ ->
                    Line = <<"date: ", (roadrunner_clock:stamp_to_date(Stamp))/binary, "\r\n">>,
                    _ = put(?DATE_LINE_KEY, {Stamp, Line}),
                    Line
            end
    end.

%% Common status codes, and the ones roadrunner sends on its own (range
%% responses, refused requests and the WebSocket upgrade included), get
%% a precomputed `HTTP/1.1 NNN Reason\r\n` binary with the registered
%% reason phrase (RFC 9110 §15, and RFC 6585 for 429 and 431). Other
%% codes fall through to the empty-phrase line below.
-spec status_line(status()) -> binary() | iodata().
status_line(101) -> ~"HTTP/1.1 101 Switching Protocols\r\n";
status_line(200) -> ~"HTTP/1.1 200 OK\r\n";
status_line(201) -> ~"HTTP/1.1 201 Created\r\n";
status_line(202) -> ~"HTTP/1.1 202 Accepted\r\n";
status_line(204) -> ~"HTTP/1.1 204 No Content\r\n";
status_line(206) -> ~"HTTP/1.1 206 Partial Content\r\n";
status_line(301) -> ~"HTTP/1.1 301 Moved Permanently\r\n";
status_line(302) -> ~"HTTP/1.1 302 Found\r\n";
status_line(303) -> ~"HTTP/1.1 303 See Other\r\n";
status_line(304) -> ~"HTTP/1.1 304 Not Modified\r\n";
status_line(307) -> ~"HTTP/1.1 307 Temporary Redirect\r\n";
status_line(308) -> ~"HTTP/1.1 308 Permanent Redirect\r\n";
status_line(400) -> ~"HTTP/1.1 400 Bad Request\r\n";
status_line(401) -> ~"HTTP/1.1 401 Unauthorized\r\n";
status_line(403) -> ~"HTTP/1.1 403 Forbidden\r\n";
status_line(404) -> ~"HTTP/1.1 404 Not Found\r\n";
status_line(405) -> ~"HTTP/1.1 405 Method Not Allowed\r\n";
status_line(408) -> ~"HTTP/1.1 408 Request Timeout\r\n";
status_line(409) -> ~"HTTP/1.1 409 Conflict\r\n";
status_line(410) -> ~"HTTP/1.1 410 Gone\r\n";
status_line(413) -> ~"HTTP/1.1 413 Content Too Large\r\n";
status_line(414) -> ~"HTTP/1.1 414 URI Too Long\r\n";
status_line(415) -> ~"HTTP/1.1 415 Unsupported Media Type\r\n";
status_line(416) -> ~"HTTP/1.1 416 Range Not Satisfiable\r\n";
status_line(417) -> ~"HTTP/1.1 417 Expectation Failed\r\n";
status_line(422) -> ~"HTTP/1.1 422 Unprocessable Content\r\n";
status_line(426) -> ~"HTTP/1.1 426 Upgrade Required\r\n";
status_line(429) -> ~"HTTP/1.1 429 Too Many Requests\r\n";
status_line(431) -> ~"HTTP/1.1 431 Request Header Fields Too Large\r\n";
status_line(500) -> ~"HTTP/1.1 500 Internal Server Error\r\n";
status_line(501) -> ~"HTTP/1.1 501 Not Implemented\r\n";
status_line(502) -> ~"HTTP/1.1 502 Bad Gateway\r\n";
status_line(503) -> ~"HTTP/1.1 503 Service Unavailable\r\n";
status_line(504) -> ~"HTTP/1.1 504 Gateway Timeout\r\n";
status_line(505) -> ~"HTTP/1.1 505 HTTP Version Not Supported\r\n";
%% Uncommon status codes — emit `HTTP/1.1 NNN \r\n` with an empty
%% reason phrase. RFC 9112 §4 explicitly allows the phrase to be
%% absent.
status_line(Status) -> [~"HTTP/1.1 ", integer_to_binary(Status), ~" \r\n"].

-spec encode_headers(headers()) -> iodata().
encode_headers([]) ->
    [];
encode_headers([{Name, Value} | Rest]) ->
    %% Reject CR/LF/NUL in a value, and a name that is no token: either would
    %% let an attacker who controls part of it inject a new header or terminate
    %% the block early. Crash hard so a handler echoing unvalidated user input
    %% into a header turns into a 500, not a wire-level vulnerability.
    ok = roadrunner_http:check_header_safe(Name, name),
    ok = roadrunner_http:check_header_safe(Value, value),
    [Name, ~": ", Value, ~"\r\n" | encode_headers(Rest)].

%% `-on_load` callback. Returns `ok` so module load succeeds; if the
%% compile fails (it shouldn't — the pattern is a literal), the module
%% won't load and we'll see it loudly.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?LF_KEY, binary:compile_pattern(~"\n")),
    persistent_term:put(?HEAD_END_KEY, binary:compile_pattern(~"\r\n\r\n")),
    persistent_term:put(?SPACE_KEY, binary:compile_pattern(~" ")),
    ok.
