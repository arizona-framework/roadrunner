# Contributing to Roadrunner

How to report a bug, request a feature and submit your changes is in the
[contributing guide of arizona-framework](https://github.com/arizona-framework/.github/blob/main/CONTRIBUTING.md).
This page has what is special here.

## Setup

See `.tool-versions` for the required Erlang/OTP and rebar3 versions
(install via [mise](https://mise.jdx.dev/) or
[asdf](https://asdf-vm.com/)).

```bash
git clone https://github.com/arizona-framework/roadrunner.git
cd roadrunner
make compile
```

## Workflow

One command covers day-to-day development:

- **`make test`** (or `make precommit`, or `rebar3 precommit`) — run
  before every commit and before pushing. Formats-check Erlang via
  `erlfmt`, compiles, runs xref + hank + dialyzer, runs the eunit +
  Common Test (incl. PropEr) suites with cover, fails if line
  coverage drops below 100 %, and builds the docs. CI runs the same
  command.

`make help` lists every target. Common ones:

- `make compile` / `make doc` / `make fmt`
- `make eunit` / `make ct` / `make dialyzer` / `make xref` / `make hank` (individual stages)
- `make bench-quick` / `make wrk2-quick` / `make h2spec` / `make h3spec` / `make h3interop` / `make http11probe` / `make autobahn`
- `make clean` / `make distclean`

You can also invoke `rebar3 <task>` directly (the Makefile is just a
thin wrapper over the same targets). See `rebar.config` for the full
alias list.

Diagnostic / conformance scripts under `scripts/` (`bench.escript`,
`h2spec.sh`, `h3spec.sh`, `h3interop.sh`, `http11probe.escript`, `autobahn.escript`, `redbot.escript`, `wrk2_bench.sh`)
are run directly; each script's header documents its requirements.

### A fix for an older version

A version that still gets fixes has a branch, such as `0.18.x`. The fix goes into `main` first,
then onto that branch:

```bash
git switch -c fix/empty-host-0.18.x origin/0.18.x
git cherry-pick -x COMMIT_ON_MAIN
```

Open the pull request against `0.18.x`, and keep the number from `main` in its title, such as
"Ignore an empty Host (#770)": it is all that the merge keeps. A breaking change is not carried over.

### Test surface

**PropEr properties** via `ct_property_test` cover the surfaces where
input-shape coverage matters: `roadrunner_uri` (percent round-trip +
encode shape), `roadrunner_qs` (round-trip), `roadrunner_cookie`
(adversarial robustness), `roadrunner_http1` (parsers never-crash +
incremental-feed equivalence), `roadrunner_conn_loop` (random recv /
drain / stray inputs, clean exit + slot release), and `request_id`
consistency between `request_start` / `request_stop` telemetry.

**Malformed-input corpus:** `roadrunner_http1_corpus_tests` exercises
HTTP/1.1 patterns lifted from the
[llhttp](https://github.com/nodejs/llhttp) test corpus and the
canonical request-smuggling vectors documented by
[PortSwigger](https://portswigger.net/web-security/request-smuggling).

**Conformance harnesses** (run on-demand, not part of `make precommit`):

- `scripts/h2spec.sh` — HTTP/2 (RFC 9113 + RFC 7541). Strict 100 % pass.
- `scripts/autobahn.escript` — WebSocket (RFC 6455 + RFC 7692). Strict
  100 % across the full
  [Autobahn|Testsuite](https://github.com/crossbario/autobahn-testsuite)
  fuzzingclient matrix, no exclusions.
- `scripts/http11probe.escript` — HTTP/1.1 (RFC 9110 + RFC 9112), malformed and
  ambiguous requests of [Http11Probe](https://www.http-probe.com). The cases that
  do not pass are listed with their reasons in `test/http11probe/known.eterm`.
  When one passes after your change, delete its line there. When a case gets
  worse, fix the cause; a line with the reason goes in only if the RFC allows
  the answer. When Renovate raises the commit of Http11Probe, the script may ask
  for a new `HANDLER_SHA256`: read the file it names first, as it runs outside a
  container.
- `scripts/redbot.escript` — HTTP/1.1 response hygiene via
  [REDbot](https://redbot.org).

### Benchmarking notes

Two complementary load drivers ship in this repo:

- **`scripts/bench.escript`** — closed-loop. Each worker sends a
  request, waits for the response, sends the next. Reports
  throughput + p50/p99 from per-request timing. Easy to set up,
  no external dependency, but tail latency under load is
  deflated by Coordinated Omission. `scripts/bench_matrix.sh`
  drives it across the headline scenarios and writes the table to
  `/tmp/bench_results.md`.
- **`scripts/wrk2_bench.sh`** — open-loop, via
  [wrk2](https://github.com/giltene/wrk2) running in Docker
  (`cylab/wrk2`). Issues requests at a fixed rate
  regardless of server response and reports
  Coordinated-Omission-corrected HdrHistogram percentiles.
  Output: `/tmp/wrk2_results.md` (override with `--out`). Needs
  `docker` on PATH and `rebar3 as test compile` already done;
  the script pulls the image automatically.

Run a quick wrk2 sanity check:

```bash
./scripts/wrk2_bench.sh --quick --scenarios hello
```

The full matrix takes ~2 hours at `--runs 1 --duration 30s` and
~10 hours at the canonical `--runs 3 --duration 60s`. Run on a
quiet machine — system noise inflates tail percentiles.

Both drivers' internals (worker model, latency aggregation,
loader-as-bottleneck conditions) are documented in
[`docs/bench_internals.md`](docs/bench_internals.md).

**`scripts/cost.escript`** needs no quiet machine and checks three things about
the server's work:

- `cost.escript growth` sends the same total work as many small inputs and as
  few large ones, and fails when the large ones cost the server more than
  twice the CPU time. Add a case when you add a path whose input a client
  can make large. CI runs it.
- `cost.escript turns` counts how often a busy HTTP/1.1 connection goes to the
  end of its scheduler's run queue for a request, and fails when it is more
  than the two times it needs. CI runs it. When it fails, a connection most
  likely receives a message that its heap has no room for: look at what
  changed around the `receive` in `roadrunner_conn_loop`.
- `cost.escript count` reports the reductions, heap words, binaries and
  garbage collections per request, and the peak memory. `--base DIR` compares
  with another checkout built the same way, and `--gate` fails when a request
  needs clearly more work than there. CI does that for every pull request,
  against the commit of the base branch it is merged with. When a change costs
  more on purpose, say why in the pull request; a maintainer then sets the
  label "costs more" and re-runs the job. The script's header says what this
  check cannot see: a claim about speed still needs a paired A/B.

All need `rebar3 as test compile`; `make cost` does it all.

**`scripts/attacks.escript`** sends known attacks to a server with little
memory and checks that it survives them, answers others meanwhile, and gives
all connection places and memory back. CI runs it. When you add an attack, see
it succeed once: on a release from before the fix (`--server DIR`), with the
protection off (`--weak`), or on a copy with the check taken out. When one
succeeds on `main`, report it as [`SECURITY.md`](SECURITY.md) says, not in an
issue or a pull request.
