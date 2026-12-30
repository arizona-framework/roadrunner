# Roadrunner Makefile — thin wrapper over the common rebar3 targets.

SHELL := /bin/bash

.PHONY: all help compile test precommit doc fmt fmt-check \
	xref hank dialyzer check-scripts eunit ct cover lint \
	bench bench-quick cost attacks wrk2 wrk2-quick h2spec h3spec h3interop http11probe autobahn redbot \
	clean clean-doc clean-build distclean

all: precommit

help:
	@echo "Roadrunner — common make targets"
	@echo ""
	@echo "  compile       rebar3 compile"
	@echo "  test          rebar3 precommit (fmt-check, xref, hank, dialyzer, eunit, ct, 100% cover)"
	@echo "  precommit     alias for 'test'"
	@echo "  doc           rebar3 ex_doc (writes ./doc/)"
	@echo "  fmt           rebar3 fmt (writes)"
	@echo "  fmt-check     rebar3 fmt --check (CI / pre-push)"
	@echo "  lint          fmt-check + xref + hank + check-scripts + doc (CI Lint job)"
	@echo "  check-scripts the escripts compile, without a warning"
	@echo "  xref / hank / dialyzer / eunit / ct / cover  individual rebar3 stages"
	@echo ""
	@echo "  bench         scripts/bench_matrix.sh (full closed-loop matrix)"
	@echo "  bench-quick   scripts/bench.escript --scenarios hello --duration 5 (smoke)"
	@echo "  cost          scripts/cost.escript growth + turns + count (what the server's work costs)"
	@echo "  attacks       scripts/attacks.escript (known attacks on a server with little memory)"
	@echo "  wrk2          scripts/wrk2_bench.sh (open-loop matrix, ~2-10h)"
	@echo "  wrk2-quick    scripts/wrk2_bench.sh --quick --scenarios hello"
	@echo "  h2spec        scripts/h2spec.sh"
	@echo "  h3spec        scripts/h3spec.sh"
	@echo "  h3interop     scripts/h3interop.sh"
	@echo "  http11probe   scripts/http11probe.escript"
	@echo "  autobahn      scripts/autobahn.escript"
	@echo "  redbot        scripts/redbot.escript"
	@echo ""
	@echo "  clean         rebar3 clean"
	@echo "  clean-doc     rm -rf ./doc"
	@echo "  clean-build   rm -rf ./_build"
	@echo "  distclean     clean-build + clean-doc + remove erl_crash.dump etc"

compile:
	rebar3 compile

test precommit:
	rebar3 precommit

doc:
	rebar3 ex_doc

fmt:
	rebar3 fmt

fmt-check:
	rebar3 fmt --check

xref:
	rebar3 xref

hank:
	rebar3 hank

dialyzer:
	rebar3 dialyzer

# rebar3 compiles no script, and `escript -s` ends well with a warning.
check-scripts:
	@files=$$(find scripts -name '*.escript'); \
	[ -n "$$files" ] || { echo "no escript found"; exit 1; }; \
	out=$$(for f in $$files; do \
	    escript -s "$$f" 2>&1 || echo "$$f doesn't compile"; done); \
	[ -z "$$out" ] || { echo "$$out"; exit 1; }

eunit:
	rebar3 eunit --cover

ct:
	rebar3 ct --cover

cover:
	rebar3 cover --verbose --min_coverage=100

# The fast static checks, grouped for the split CI `Lint` job (erlang.yml).
# `make precommit` stays the single local pre-push gate; CI runs `lint`,
# `dialyzer`, and the eunit/ct/cover trio as separate parallel jobs.
lint: fmt-check xref hank check-scripts doc

bench:
	./scripts/bench_matrix.sh

bench-quick:
	./scripts/bench.escript --scenarios hello --duration 5 --warmup 1

cost:
	rebar3 as test compile
	./scripts/cost.escript growth
	./scripts/cost.escript turns
	./scripts/cost.escript count

attacks:
	rebar3 as test compile
	./scripts/attacks.escript

wrk2:
	./scripts/wrk2_bench.sh

wrk2-quick:
	./scripts/wrk2_bench.sh --quick --scenarios hello

h2spec:
	./scripts/h2spec.sh

h3spec:
	./scripts/h3spec.sh

h3interop:
	./scripts/h3interop.sh

http11probe:
	rebar3 as test compile
	./scripts/http11probe.escript

autobahn:
	./scripts/autobahn.escript

redbot:
	./scripts/redbot.escript

clean:
	rebar3 clean

clean-doc:
	rm -rf ./doc

clean-build:
	rm -rf ./_build

distclean: clean-build clean-doc
	rm -f erl_crash.dump rebar3.crashdump
