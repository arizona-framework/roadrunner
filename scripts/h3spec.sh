#!/usr/bin/env bash
#
# Run h3spec (https://github.com/kazu-yamamoto/h3spec) against a roadrunner
# listener.
#
# Brings up a transient h3 listener on a random UDP port, points the pinned
# h3spec release binary at it, and prints the report. h3spec tests how a
# server handles QUIC and HTTP/3 error cases: it sends a malformed or
# forbidden frame and checks the connection closes with the right code.
#
# Requirements:
#   - Linux x86_64 or macOS arm64 (h3spec ships release binaries for both)
#   - mise (or rebar3 + erl on PATH)
#   - openssl (for the throwaway test cert), curl, sha256sum or shasum
#
# Usage:
#   ./scripts/h3spec.sh                         # every case not known to fail
#   ./scripts/h3spec.sh -m "HTTP/3 servers"     # extra h3spec args pass through
#   H3SPEC_KNOWN_FAILURES=run ./scripts/h3spec.sh   # also run the known failures
#
# Exit codes:
#   0  — h3spec passed
#   1  — h3spec found failures
#   2  — setup failed (missing build, listener didn't start, bad download)

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

# renovate datasource: github-releases, depName: kazu-yamamoto/h3spec
H3SPEC_VERSION="v0.1.15"

# Cases the server fails, empty when it passes them all. Each one is a
# conformance gap, skipped so the run still gates every other case; list a
# case here only while a fix for it is pending, and delete its line in the
# PR that fixes it. Matched as substrings of h3spec's case descriptions.
KNOWN_FAILURES=()

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
        ASSET="h3spec-linux-x86_64"
        SHA256="c3c5f497153f4ba81f82023791ba7f9a4bc46d4141211e614196f141c5996830"
        ;;
    Darwin-arm64)
        ASSET="h3spec-mac-arm64"
        SHA256="a8ca5692abd82ffe09c9f8595b91b87a1700acd6900617b81d8434558006ac32"
        ;;
    *)
        echo "no h3spec release binary for $(uname -s)-$(uname -m)" >&2
        exit 2
        ;;
esac

sha256() {
    if command -v sha256sum >/dev/null; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# Download the pinned release once into _build (cleaned with the build)
# and check it against the release's published digest.
H3SPEC="_build/h3spec/$H3SPEC_VERSION/$ASSET"
if [ ! -x "$H3SPEC" ]; then
    mkdir -p "$(dirname "$H3SPEC")"
    # GitHub's release downloads answer an occasional 502/503/504;
    # curl retries those (and timeouts) with --retry.
    curl -fsSL --retry 5 --retry-delay 5 -o "$H3SPEC.part" \
        "https://github.com/kazu-yamamoto/h3spec/releases/download/$H3SPEC_VERSION/$ASSET"
    if [ "$(sha256 "$H3SPEC.part")" != "$SHA256" ]; then
        echo "h3spec download doesn't match the pinned SHA-256" >&2
        rm -f "$H3SPEC.part"
        exit 2
    fi
    chmod +x "$H3SPEC.part"
    mv "$H3SPEC.part" "$H3SPEC"
fi

PORT="${H3SPEC_PORT:-0}"   # 0 = let the kernel pick
CERT_DIR="$(mktemp -d)"
trap 'rm -rf "$CERT_DIR"; pkill -P $$ || true' EXIT

# Generate a throwaway self-signed cert for the test listener.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -keyout "$CERT_DIR/key.pem" \
    -out    "$CERT_DIR/cert.pem" \
    -subj   "/CN=localhost" \
    >/dev/null 2>&1

PORT_FILE="$CERT_DIR/port"

# Expect `_build/test/lib/*` populated (CI restores it from the
# `cache-erlang` job; locally, run `rebar3 as test compile` once).
if [ ! -d "_build/test/lib/roadrunner/ebin" ]; then
    echo "missing _build/test/lib/roadrunner/ebin — run 'rebar3 as test compile' first" >&2
    exit 2
fi

# Start the listener the same way `h2spec.sh` does: `erl -noshell` with
# explicit `-pa`, stdin from /dev/null, output to a log surfaced on failure.
SHELL_LOG="$CERT_DIR/shell.log"
PA_DIRS=()
for d in _build/test/lib/*/ebin _build/test/lib/roadrunner/test; do
    PA_DIRS+=(-pa "$d")
done

erl -noshell "${PA_DIRS[@]}" -eval "
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner:start_listener(h3spec_listener, #{
        port => $PORT,
        protocols => [http3],
        tls => [
            {certfile, \"$CERT_DIR/cert.pem\"},
            {keyfile, \"$CERT_DIR/key.pem\"}
        ],
        routes => roadrunner_hello_handler
    }),
    Port = roadrunner_listener:port(h3spec_listener),
    file:write_file(\"$PORT_FILE\", integer_to_binary(Port)),
    receive _ -> ok end.
" </dev/null >"$SHELL_LOG" 2>&1 &
SHELL_PID=$!

# Wait for the port file to appear. Up to 60 s — cold-BEAM start
# on a CI runner can take a few seconds.
for _ in $(seq 1 120); do
    [ -s "$PORT_FILE" ] && break
    sleep 0.5
done

if [ ! -s "$PORT_FILE" ]; then
    echo "roadrunner listener didn't come up — shell stdout follows:" >&2
    echo "----" >&2
    cat "$SHELL_LOG" >&2
    echo "----" >&2
    kill $SHELL_PID 2>/dev/null || true
    exit 2
fi

ACTUAL_PORT=$(cat "$PORT_FILE")
echo "roadrunner h3 listener on https://127.0.0.1:$ACTUAL_PORT (udp, pid $SHELL_PID)" >&2

SKIPS=()
if [ "${H3SPEC_KNOWN_FAILURES:-skip}" != "run" ]; then
    for c in "${KNOWN_FAILURES[@]}"; do
        SKIPS+=(-s "$c")
    done
    echo "skipping ${#KNOWN_FAILURES[@]} known failures" >&2
fi

# `-n` skips cert verification (the cert is self-signed). `|| RC=$?` keeps
# a failing run from tripping `set -e` so the listener is stopped first.
RC=0
"$H3SPEC" 127.0.0.1 "$ACTUAL_PORT" -n "${SKIPS[@]}" "$@" || RC=$?

kill $SHELL_PID 2>/dev/null || true
exit $RC
