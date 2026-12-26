BINARY_NAME := zr
VERSION := $(shell git describe --tags --always --dirty 2>/dev/null || echo "dev")
COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || echo "unknown")
DATE := $(shell date -u '+%Y-%m-%dT%H:%M:%SZ')
LDFLAGS := -s -w \
	-X github.com/matsuzj/zuora-cli/internal/build.Version=$(VERSION) \
	-X github.com/matsuzj/zuora-cli/internal/build.Commit=$(COMMIT) \
	-X github.com/matsuzj/zuora-cli/internal/build.Date=$(DATE)

.PHONY: build test e2e e2e-clean lint vuln cover clean fmt fmtcheck modverify check ci release-check pending-live

build:
	mkdir -p bin
	go build -ldflags "$(LDFLAGS)" -o bin/$(BINARY_NAME) ./cmd/zr/

# -coverpkg=./... counts CROSS-PACKAGE execution (a statement is covered if
# ANY test runs it), so the 24 register-only command-group parents — executed
# by root's command-tree tests — no longer read 0% and need no exemption
# list: any package at 0% is a real regression and fails the floor. (#489)
test:
	go test -race -count=1 -coverpkg=./... -coverprofile=cov.out -covermode=atomic ./...

# Per-package floor — RATCHET: 60% sits at today's lowest package
# (internal/build, 60.0%); raise it as the lows improve. The total floor
# (83%) alone hid a dozen sub-floor packages behind the average.
COVER_PKG_FLOOR := 60.0

# Enforce the same coverage floors CI uses: total (83%) + per-package ratchet.
# 83.0 re-pinned for -coverpkg semantics (measured 88.2%, was 82.8%/floor 78).
cover: test
	@total="$$(go tool cover -func=cov.out | awk '/^total:/ {sub(/%/, "", $$3); print $$3}')"; \
	echo "Total coverage: $$total%"; \
	if awk "BEGIN{exit !($$total < 83.0)}"; then \
		echo "FAIL: coverage $$total% is below the 83.0% threshold"; exit 1; \
	fi
	@awk -v floor="$(COVER_PKG_FLOOR)" '\
	NR > 1 { \
		key = $$1; if (!(key in stmts)) stmts[key] = $$2; \
		if ($$3 > 0) cov[key] = 1; \
	} \
	END { \
		for (k in stmts) { \
			colon = index(k, ":"); file = substr(k, 1, colon - 1); \
			pkg = file; sub(/\/[^\/]*$$/, "", pkg); \
			ps[pkg] += stmts[k]; if (k in cov) pc[pkg] += stmts[k]; \
		} \
		bad = 0; \
		for (p in ps) { \
			pct = 100 * pc[p] / ps[p]; \
			if (pct < floor) { printf "FAIL: %s %.1f%% < %.1f%% per-package floor\n", p, pct, floor; bad = 1 } \
		} \
		if (!bad) print "Per-package coverage floor (" floor "%): OK"; \
		exit bad; \
	}' cov.out

# Scan for known vulnerabilities in deps and the stdlib toolchain (matches CI).
# Note: ./... covers code reachable from this module's packages only — go.mod
# `tool` deps (staticcheck) are NOT scanned. Acceptable: they never ship in the
# binary and only run on developer/CI machines.
#
# PINNED to v1.11.0 (not @latest): the latest x/vuln release as of 2026-12-27,
# when it ran clean on this repo under Go 1.27.5 (exit 0, "No vulnerabilities
# found."). The pin exists because v1.4.0 once PANICKED during call-graph
# analysis under Go 1.26 ("ForEachElement called on type containing
# *types.TypeParam"). `go run …@version` uses govulncheck's OWN module graph,
# independent of the x/tools version in go.mod (kept for cmd/deadcode). Before
# raising the pin, run the candidate version on the go.mod toolchain; it is not
# Renovate-tracked, so the bump is manual.
vuln:
	go run golang.org/x/vuln/cmd/govulncheck@v1.11.0 ./...

# E2E suites hit a real Zuora tenant — requires `zr auth login` first.
# Optionally run a subset by suite name (tests/e2e-<name>.sh): make e2e ARGS="local"
e2e: build
	./tests/run-all.sh $(ARGS)

# List every LIVE-UNVERIFIED marker (doc-verified assumption awaiting a live
# probe) with exact line numbers. The generated ledger lives in
# docs/e2e-test-skips.md (drift-gated by lint); see scripts/gen-pending-live.sh.
pending-live:
	@grep -rn --include='*.go' --include='*.sh' 'LIVE-UNVERIFIED(' pkg internal tests 2>/dev/null || echo "no pending live verifications"

# Files allowed to write directly to IOStreams.Out, bypassing the pkg/output
# funnel (#453/#518 gate below). Every entry carries a reason. Tripwire scope:
# the gate greps the `Fprint*(…IOStreams.Out` spelling only — io.Copy /
# Out.Write / json.NewEncoder(Out) are not caught, nor are writes through a
# local alias (`out := f.IOStreams.Out`). auth/status.go, config/list.go and
# alias/list.go use one for the human fallback after output.FromCmd dispatch
# (the compliant pattern), so they need no entry here.
#   version/version.go — human fallback AFTER output.FromCmd dispatch (the compliant pattern)
#   config/get.go      — same compliant pattern: bare-scalar human fallback after FromCmd (#519)
#   auth/token.go      — prints the raw token to stdout for piping (deliberate exception, #519)
OUT_WRITE_ALLOWLIST := \
	pkg/cmd/version/version.go \
	pkg/cmd/config/get.go \
	pkg/cmd/auth/token.go

# staticcheck/deadcode run via go.mod's `tool` directive, so local and CI
# always use the same pinned version (Renovate bumps it) — no separate
# install needed. deadcode -test must stay EMPTY: code reachable from neither
# the binary nor any test is deleted, not kept (P4-3 gate).
lint:
	go vet ./...
	go tool staticcheck ./...
	@dead="$$(go tool deadcode -test ./...)" || { echo "deadcode failed to run"; exit 1; }; \
	if [ -n "$$dead" ]; then \
		echo "deadcode found unreachable code (delete it or wire it):"; \
		echo "$$dead"; exit 1; \
	fi
	@bad="$$(grep -rln 'Examples:' pkg/cmd --include='*.go' --exclude='*_test.go' || true)"; \
	if [ -n "$$bad" ]; then \
		echo "example invocations belong in the cobra Example: field, not embedded in Long (P5-3):"; \
		echo "$$bad"; exit 1; \
	fi
	@gen="$$(scripts/gen-destructive-list.sh)"; \
	cur="$$(sed -n '/destructive-list:begin/,/destructive-list:end/p' README.md | sed '1d;$$d')"; \
	if [ "$$gen" != "$$cur" ]; then \
		echo "README destructive-command list drifted from the RequireConfirm ground truth;"; \
		echo "refresh the block between the markers with: scripts/gen-destructive-list.sh"; \
		exit 1; \
	fi
	@gen="$$(scripts/gen-pending-live.sh)"; \
	cur="$$(sed -n '/pending-live:begin/,/pending-live:end/p' docs/e2e-test-skips.md | sed '1d;$$d')"; \
	if [ "$$gen" != "$$cur" ]; then \
		echo "docs/e2e-test-skips.md pending-live ledger drifted from the LIVE-UNVERIFIED markers (#521);"; \
		echo "refresh the block between the markers with: scripts/gen-pending-live.sh"; \
		exit 1; \
	fi
	@gen="$$(go run ./cmd/gen-readonly-doc)"; \
	cur="$$(sed -n '/readonly-allowlist:begin/,/readonly-allowlist:end/p' docs/read-only.md | sed '1d;$$d')"; \
	if [ "$$gen" != "$$cur" ]; then \
		echo "docs/read-only.md allowlist drifted from internal/api's read-only gate (#526);"; \
		echo "refresh the block between the markers with: go run ./cmd/gen-readonly-doc"; \
		exit 1; \
	fi
	@bad=""; \
	for f in $$(grep -rl 'cmdutil\.RequireConfirm' pkg/cmd --include='*.go' | grep -v _test); do \
		ex="$$(awk '/^[[:space:]]*Example: `/{f=1} f{print; if (/`,[[:space:]]*$$/) exit}' "$$f")"; \
		case "$$ex" in (*--confirm*) ;; (*) bad="$$bad $$f";; esac; \
	done; \
	if [ -n "$$bad" ]; then \
		echo "destructive commands (cmdutil.RequireConfirm) whose cobra Example block lacks --confirm —"; \
		echo "a user copy-pasting the example would hit the guard error (#429):"; \
		for f in $$bad; do echo "  $$f"; done; exit 1; \
	fi
	@bad="$$(grep -rln 'WithoutCheckSuccess' pkg/cmd --include='*.go' | grep -v '^pkg/cmd/api/' || true)"; \
	if [ -n "$$bad" ]; then \
		echo "WithoutCheckSuccess is for the raw 'zr api' GET/HEAD passthrough only — typed"; \
		echo "commands must keep the default success-flag check (AGENTS.md, Response handling):"; \
		echo "$$bad"; exit 1; \
	fi
	@bad=""; \
	for f in $$(grep -rl 'Fprint[a-z]*(.*IOStreams\.Out' pkg/cmd --include='*.go' --exclude='*_test.go' | sort); do \
		case " $(OUT_WRITE_ALLOWLIST) " in (*" $$f "*) ;; (*) bad="$$bad $$f";; esac; \
	done; \
	if [ -n "$$bad" ]; then \
		echo "direct Fprint* to IOStreams.Out in pkg/cmd bypasses the pkg/output funnel, so"; \
		echo "--json/--jq/--template/--csv get silently ignored (#453/#518). Route through"; \
		echo "pkg/output, or add the file to OUT_WRITE_ALLOWLIST (with a reason) in the Makefile:"; \
		for f in $$bad; do echo "  $$f"; done; exit 1; \
	fi
	@bad=""; \
	for f in docs/plans/*.md; do \
		case "$$f" in (docs/plans/README.md) continue;; esac; \
		grep -qE '^Status: (active|shipped \(.+\))$$' "$$f" || bad="$$bad $$f"; \
	done; \
	if [ -n "$$bad" ]; then \
		echo "plan files need a lifecycle 'Status: active' or 'Status: shipped (PR #n)' line (#520);"; \
		echo "(archiving = move under docs/plans/archive/ with the historical banner);"; \
		echo "template & contract: docs/plans/README.md:"; \
		for f in $$bad; do echo "  $$f"; done; exit 1; \
	fi
	@for fx in pkg/cmdtest/fixtures/*.json; do \
		base="$$(basename "$$fx")"; \
		if ! grep -q "$$base" pkg/cmdtest/fixtures/PROVENANCE.md; then \
			echo "golden fixture $$base has no provenance row in pkg/cmdtest/fixtures/PROVENANCE.md (F-37):"; \
			echo "record its real-response source so the shape stays re-verifiable"; exit 1; \
		fi; \
	done

clean:
	rm -rf bin/

# Prune old E2E logs. tests/logs/ is gitignored but accumulates a timestamped
# log per suite run. Kept SEPARATE from `clean` so a routine `make clean` never
# silently destroys logs a developer may still want to inspect. The 2>/dev/null
# || true keeps it a no-op (exit 0) on a fresh checkout with no tests/logs/.
e2e-clean:
	@find tests/logs -name '*.log' -mtime +30 -delete 2>/dev/null || true
	@echo "Pruned E2E logs older than 30 days (tests/logs/)."

fmt:
	gofmt -w .

# Fail if any Go file is not gofmt-formatted (matches the CI Gofmt step).
fmtcheck:
	@unformatted="$$(gofmt -l .)"; \
	if [ -n "$$unformatted" ]; then \
		echo "These files are not gofmt-formatted (run 'make fmt'):"; \
		echo "$$unformatted"; exit 1; \
	fi

# Verify module dependencies (matches the CI "Verify dependencies" step).
modverify:
	go mod verify

# Quick local pre-commit gate: a SUBSET of `ci` (no mod-verify/vuln/build).
check: fmtcheck lint cover

# Full local mirror of the CI gate (.github/workflows/ci.yml): run before
# pushing to catch everything CI checks. (E2E is a separate manual gate — `make e2e`.)
ci: modverify fmtcheck lint vuln cover build
	@echo "ci: all checks passed (matches .github/workflows/ci.yml)"


# release-check codifies the pre-tag gate (P7-era tribal knowledge): the full
# CI mirror, the live E2E suites, and goreleaser config validity. Run this on
# the exact commit you intend to tag. goreleaser's known `brews:` deprecation
# is tolerated (the formula deliberately stays for Linux Homebrew, cf. #46).
# The E2E-receipt assertion (#527) requires a clean, full-run receipt for the
# exact HEAD — an honest-mistake guard (wrong commit, partial run, dirty tree),
# NOT a fraud gate: the receipt shares the writer's trust root.
release-check: ci e2e
	@sha="$$(git rev-parse HEAD)"; \
	latest="$$(ls -t tests/logs/summary-$$sha-*.json 2>/dev/null | head -1)"; \
	if [ -z "$$latest" ]; then \
		echo "release-check: no E2E receipt for HEAD ($$sha) — the e2e step must produce one"; exit 1; \
	fi; \
	if grep -q '"dirty": true' "$$latest"; then \
		echo "release-check: E2E receipt $$latest was produced from a DIRTY tree — commit first, then re-run"; exit 1; \
	fi; \
	if grep -q '"partial": true' "$$latest"; then \
		echo "release-check: E2E receipt $$latest is a partial run — the release gate needs the full suite"; exit 1; \
	fi; \
	if ! grep -q '"failed": \[\]' "$$latest"; then \
		echo "release-check: E2E receipt $$latest records failed suites"; exit 1; \
	fi; \
	echo "release-check: E2E receipt OK ($$latest)"
	@if command -v goreleaser >/dev/null 2>&1; then \
		out="$$(goreleaser check 2>&1)"; rc=$$?; \
		if [ $$rc -ne 0 ]; then \
			dep_other="$$(echo "$$out" | grep "DEPRECATED:" | grep -vi "brews")"; \
			err_other="$$(echo "$$out" | grep -i "error=" \
				| grep -vE "error=configuration is valid, but uses deprecated properties[[:space:]]*$$" \
				| grep -vE "error=[0-9]+ out of [0-9]+ configuration file\(s\) have issues[[:space:]]*$$")"; \
			if [ -n "$$dep_other" ] || [ -n "$$err_other" ]; then \
				echo "$$out"; exit 1; \
			fi; \
		fi; \
		echo "goreleaser config OK (known brews deprecation tolerated)"; \
	else \
		echo "FAIL: goreleaser is not installed — the pre-tag gate must validate"; \
		echo ".goreleaser.yml (install: brew install goreleaser)"; \
		exit 1; \
	fi
	@echo "release gate green — tag with: git tag -a vX.Y.Z && git push origin vX.Y.Z"
