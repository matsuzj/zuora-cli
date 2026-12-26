# AGENTS.md - AI Agent Guidelines for zuora-cli

Guidance for AI coding agents working in this repo. Read this first.

## Build & Run

- `task build` or `make build` — Build binary (output: `./bin/zr`, gitignored)
- `task test` or `make test` — Run tests (race + coverage profile incl. `-coverpkg=./...`; the Makefile `test` target is the source of truth for exact flags — don't hand-copy them)
- `task lint` or `make lint` — go vet + staticcheck + deadcode **plus the drift/containment gates** (destructive-list, Examples-in-Long, fixture provenance, …); the Makefile `lint` target is the authoritative list
- `task fmt` or `make fmt` — `gofmt -w .` (run before pushing)
- `task check` / `make check` — local pre-commit gate (see "Verifying changes" — it is a SUBSET of CI)
- `task e2e` or `make e2e` — run E2E suites against a LIVE authenticated tenant (`./tests/run-all.sh`)
- Requires the Go toolchain pinned in `go.mod` (**go 1.27.5**). If your shell's `go` resolves to a different/older version, invoke the matching toolchain explicitly via your version manager (e.g. an explicit `GOROOT=.../1.27.5` + `PATH`); a stale `go` will fail the build/tests in confusing ways.

## Verifying changes (match CI before you push)

CI (`.github/workflows/ci.yml`) gates merges on more than `make check` does. To avoid a red PR, run the **same** checks locally before pushing:

1. `go mod verify`
2. `gofmt -l .` — must print nothing (CI fails on any unformatted file). Run `make fmt` to auto-fix before pushing. (`make check`/`make ci` run this gate via `fmtcheck`; bare `make lint` does not.)
3. `go vet ./...`
4. `go tool staticcheck ./...` — **CI runs this; fix every finding.** The version is pinned by go.mod's `tool` directive, so local and CI always run the same staticcheck — no separate install. (Note: the codebase uses `any` throughout — write `any`, not `interface{}`, in new code. The `interface{}` → `any` editor hint is gopls "modernize", NOT staticcheck, so CI does not fail on a stray `interface{}`.)
5. `make vuln` (i.e. `go run golang.org/x/vuln/cmd/govulncheck@v1.11.0 ./...`) — **CI runs govulncheck and fails on any vulnerability finding.** (Pinned to v1.11.0, which ran clean under Go 1.27.5 on 2026-12-27; v1.4.0 once panicked under Go 1.26. See the Makefile `vuln` comment.)
6. `go test -race -count=1 ./...`
7. Coverage floor: **≥ 83.0%** total (-coverpkg: covered-by-any-test semantics) (`make cover` enforces it locally; CI enforces it too)
8. `make build` (what CI runs — produces `bin/zr` with version ldflags; a bare `go build ./...` does not exercise that linkage)
9. For changes to live API/auth/output behavior: run the **E2E suite** (`make e2e` — every `tests/e2e-*.sh` suite against the live sandbox) — it is the only thing that catches Zuora-specific behavior that mocked unit tests miss. E2E is a MANUAL pre-merge/release gate and is intentionally NOT in CI.

`main` is protected (strict): PRs serialize. After one PR merges, others go BEHIND — `gh pr update-branch <n>`, wait for CI, then merge. `--admin` is unavailable (enforce_admins); auto-merge is deliberately left disabled — under strict protection it would not skip the update-branch → CI cycle anyway.

## Go Code Standards

- `gofmt` all files; `go vet` + `go tool staticcheck` + `go tool deadcode` clean before committing.
- Exported functions need doc comments. New code needs tests (`*_test.go`).
- Use `testify` (`require` for fatal, `assert` for non-fatal).
- Command example invocations go in cobra's `Example:` field (or
  `listcmd.Spec.Example`), never embedded in `Long` — `make lint` rejects
  `Examples:` blocks inside `pkg/cmd` Go files.
- New commands are DECLARATIVE: `cmdutil.RunDetail`+`Action` (detail/write),
  `listcmd.New`+`Spec` (table lists), `output.RenderJSONOnly` (JSON-only).
  Hand-written `runE` only for the documented exceptions — see
  `docs/architecture.md`「コマンドの書き方(正準)」.
- **Every command honors the global format flags** (`--json`/`--jq`/`--template`/`--csv`),
  including local, non-API ones (`auth status`, `alias list`, `config list`).
  Never hand-roll output that ignores them — silently emitting text when
  `--json` was asked for is a bug (#453). Route through `pkg/output`; for
  non-API data, synthesize a JSON body and call `output.RenderDetail`/`Render`
  (see `version.go`). `make lint` enforces containment: a direct `Fprint*` to
  `IOStreams.Out` in `pkg/cmd` fails unless the file is allowlisted, with a
  reason, in the Makefile's `OUT_WRITE_ALLOWLIST` (#518).
- A write command that renders a JSON response body plus a stderr success line
  uses `output.RenderJSONWithMessage` — do not re-inline the
  `jq/template → PrintJSON → Fprintf` tail (it was deduped in #453). Bodyless
  writes use `output.RenderSuccess`.
- `output.Render` prints `No results found.` to stderr for a zero-row human
  table (stdout stays empty; `--json`/`--csv` are unaffected). Don't hand-roll
  empty-state checks in a command.
- Command options live in an options struct (`opts := &xxxOptions{Factory: f}`).
- Flag vocabulary: `--account-key` (ID or number, path param) /
  `--account-number` (`accountNumber` query) / `--account-id` (`accountId`
  query). Pick by what the ENDPOINT accepts; never reuse `--account`.
- The README destructive-command list is GENERATED: after adding/removing a
  `RequireConfirm` call, run `scripts/gen-destructive-list.sh` and refresh the
  block between the README's destructive-list markers (`make lint` fails on
  drift).

## Planning

- Implementation plans live in `docs/plans/` — the template, the lifecycle
  (`Status: active|shipped (PR #n)`, drift-gated by `make lint`; archiving = move
  to `docs/plans/archive/` with the historical banner), and
  the multi-pass review protocol are defined in `docs/plans/README.md`. Read it
  before writing or reviewing a plan; flip Status + append the implementation
  memo (deviations) in the PR that ships the plan.

## Design decisions (settled — do not re-propose)

From the 2026-07 command-design audit. These were evaluated and deliberately kept; don't reopen them without a new reason:

- **Command layout stays `pkg/cmd/<resource>/<action>/`** (gh-CLI style). Do not move commands under a top-level `cmd/` tree — it is pure import churn with no behavior gain.
- **No Viper.** The custom `cobra`+`pflag`+`internal/config` mechanism already gives a single source of truth and documented `flag > env > config` precedence, and it does what `viper.BindPFlag` cannot: `ZR_READ_ONLY` fails **closed** while `ZR_READ_ONLY_ALLOW_DATA_QUERY` fails **restrictive** (asymmetric env parsing). Adopting Viper would regress that.
- **Output flags stay boolean** (`--json`/`--jq`/`--template`/`--csv`), not a single `--output` enum: it matches gh, and a global `--output` would collide with `data-query run`'s existing `--output` (result-file path).
- **Env vars stay `ZR_*`.** There is no `ZUORA_*` legacy to support, so renaming would only break existing users.

## Command naming & renames

Settled by the 2026-07 command-design audit (#457):

- **Action verbs come from the established set** — `get`, `list`, `create`,
  `update`, `delete`, `cancel`, `preview`, plus domain verbs already in use
  (`activate`, `revert`, `post`, `reverse`, `writeoff`, `upload`, …). Reuse
  before inventing.
- **Query-key variants are scope FLAGS, not `-by-X` commands** (#454):
  `order list --subscription/--subscription-owner/--invoice-owner`,
  `ramp metrics --order/--subscription`, `subscription changelog
  --order/--version`. Validate mutually-exclusive scopes before the API call.
- **Noun subresources** are allowed only when they map 1:1 to an independent
  Zuora endpoint (`account summary`, `invoice items`, `commitment balance`).
  Otherwise model the variation as a flag on the parent action.
- **Range/date flags follow the endpoint's parameters**, same principle as the
  account-key vocabulary above: `meter audit --from/--to` (ISO timestamps →
  `queryFromTime`/`queryToTime`) and `commitment periods
  --start-date/--end-date` differ because their APIs do. Do not "unify" flag
  names across commands whose endpoints differ (#456).
- **Renames keep back-compat**: the old command name stays as a cobra alias
  with `Deprecated:` set (for listcmd-based commands set `cmd.Deprecated`
  after `listcmd.New` — Spec has no field). Old flag names stay registered
  and get `MarkDeprecated`.
- **Rename companion checklist** — a rename is not done until each is checked:
  1. `cmd/zr/expand.go` alias expansion (and its tests) still resolves;
  2. `completions/zr.*` regenerated;
  3. `scripts/gen-destructive-list.sh` → README marker block refreshed when a
     destructive command is involved (`make lint` gates drift);
  4. the Makefile register-only parent invariant is unaffected;
  5. `tests/e2e-*.sh` updated — deliberate old-name checks carry the
     `ALIAS-TRIPWIRE` marker (#490), so an eventual alias removal is a single
     `grep -rn ALIAS-TRIPWIRE tests/` sweep (the #512/#513 wave, shipped in
     v0.9.0, used exactly this; `usage post` deliberately survives it).

## Testing

- `iostreams.Test()` for command output; `httptest.NewServer` for HTTP mocking; `factory.NewTestFactory(ios, cfg, baseURL, token)` to wire a command to a mock server.
- **Build fixtures from REAL response shapes, not from memory.** A hand-written fixture that encodes the same key the command reads will pass even when both are wrong — this "fixture masking" has caused repeated silent-empty-field bugs (e.g. wrong/nested response keys). When fixing a response-mapping bug, **prove the test bites**: revert the production fix and confirm the test now FAILS, then restore.
- **A Detail-command `_Success` test must assert at least one rendered field value that is sourced from a NESTED response key** (e.g. `order.status`, `basicInfo.accountNumber`) — not merely `require.NoError` or the top-level `success:true`. Detail handlers commonly unwrap a nested object with a nil-fallback to the raw map (`order/get`, `ramp/get`, `fulfillment/get`, `account/get`); a fixture built with the wrong flat key then renders EMPTY in production yet still passes a test that only checks `NoError`. Asserting a nested value by name is what makes the bite-proof above actually bite. This rule is enforced in **review**, not by a lint: `cmdutil.RunDetail` backs both read-detail **and write** commands, and a write command's `_Success` test correctly asserts the **stderr** success message (and the request body) rather than a stdout field — so an automated "must assert a stdout field" check would false-positive on every write command, and heuristically separating the two is fragile. (See #308.)
- Zuora responses often NEST (e.g. under `basicInfo`/`ramp`/`fulfillment`) or return BULK arrays (`fulfillments[]`); do not assume flat top-level keys. Verify the real shape against the Zuora API reference and/or a live probe (`zr api <path>`).
- **Probe contract (#524)**: read probes run `zr api` with `--read-only`; a probe that WRITES to the tenant (e.g. creating a Draft order to probe a response shape) must first pass `scripts/require-sandbox.sh` — the same fail-closed tenant gate the E2E suites use (#267), runnable standalone.
- **Before auditing response shapes, read `docs/audits/verified-non-issues.md`** — live-probed ground truth and confirmed false positives (do not re-flag them); new confirmed non-issues get appended there with the probe method and date (#525).
- A doc-verified-but-not-live-verified assumption gets a `LIVE-UNVERIFIED(<what>; since YYYY-MM-DD; trigger: <what unblocks it>)` comment at the assumption site. `make pending-live` is the registry (generated into `docs/e2e-test-skips.md`, drift-gated by lint). **A PR-body deferral must reference an open issue or such a marker — prose alone evaporates into merged PRs (#521).** Resolve by live-probing, replacing the marker with a dated `live-verified against <tenant> (<date>)` comment, and regenerating.
- E2E: some checks legitimately skip on the sandbox (unprovisioned features); see `docs/e2e-test-skips.md`.
- E2E suite quality bar (merged from the retired review checklist): suites CREATE their own test data (never depend on pre-existing tenant state); include validation checks (missing required flags/args); include `--json`/`--jq` output-format checks; and skips are status-specific pass/skip decisions per tenant constraint — never blanket skips.

## Response handling & safety conventions

When adding/maintaining a command that calls the API:

- The Zuora success-flag check is **ON BY DEFAULT** in the API client: HTTP 200 with `{"success":false}` (or Object-CRUD `{"Success":false}`) becomes a non-zero exit, and it is a no-op for bodies without the flag. Do NOT pass `api.WithoutCheckSuccess()` in typed commands — it exists solely for the raw `zr api` GET/HEAD passthrough, which must deliver bodies uninterpreted. (This used to be an opt-in, `WithCheckSuccess()`, and missing call sites were a recurring bug class — the default flip made that structurally impossible.)
- Destructive/irreversible commands must gate on `cmdutil.RequireConfirm(confirm)` behind a `--confirm` flag (returns the canonical "this action is irreversible…" error). Do not inline the guard string — call the helper.
- Render response fields via `cmdutil.GetString` (plain) / `cmdutil.GetMoney` (monetary — fixed two decimals, the display contract) / `cmdutil.GetDecimal` (non-monetary numerics, avoids scientific notation) / `cmdutil.GetBool`/`GetInt`, descending into nested objects/array elements as the real response requires. Register `--body`/`--confirm` via `cmdutil.AddBodyFlag`/`AddConfirmFlag`, never hand-rolled.
- Zuora rejects **PUT requests carrying an `Idempotency-Key`** — the client adds the key to POST/PATCH only; do not change that.

## Git hygiene

- **Never `git add -A` / `git add .`** — the harness can drop stray files (e.g. `.claude/scheduled_tasks.lock`) into the worktree, and they get committed. Stage **explicit paths**.
- Branch naming: `feat/` `fix/` `docs/` `chore/` `refactor/` `test/` `perf/` `sec/`.
- Conventional Commits: `feat:` `fix:` `docs:` `chore:` `test:` `refactor:` `perf:` `ci:`.

## Autonomous pipeline & PR contract

- **`ai-implement` issues**: autonomous implementation does NOT close the
  tracking issue by itself — the shipping PR must carry `Closes #N.` as its
  own sentence, ONE issue per sentence (the comma-joined multi-issue form has
  already failed to auto-close: #444 → #438 needed manual cleanup).
- **Before implementing any open issue**, run `scripts/preflight-issue.sh <n>`:
  issues may already be done on main (#403 requested what PR #319 had merged
  3 days earlier) and stale topic branches may pre-exist. Implement in an
  isolated worktree off `origin/main`, never in the user's checkout.
- **Derive live state, never snapshot it**: open work → `gh issue list` /
  `gh pr list`; releases → `git tag -l`; pending live probes →
  `make pending-live`. Copied-out status rots within hours at this repo's
  merge velocity — store the query, not its output.
- **PR body skeleton**: Summary / Deviations & deliberately-not-done (every
  deferral references an open issue or a `LIVE-UNVERIFIED` marker) / Review
  gates (make ci; Codex passes found→fixed→clean; live E2E N/M or an explicit
  skip justification) / `Closes #N.` sentences.
- **Never hand-copy volatile facts** (counts, version anchors, Makefile
  recipes) into prose — use globs and pointers to the owning artifact, or
  generate the copy with a lint drift-gate (destructive-list / pending-live /
  read-only-doc are the precedents).
- **De-scope ladder**: a convention-invoked script that breaks twice or sits
  unused for a quarter gets demoted to scoped prose here and deleted;
  review for disuse quarterly. (Process only — this file never carries
  credentials or tenant identifiers; the repo is public.)

## Reviewing a branch with sub-agents / tools

- Inspect a pushed branch READ-ONLY via `git diff main...origin/<branch>` and `git show origin/<branch>:<path>`. **Do NOT `git checkout` the branch in a shared worktree from a sub-agent/tool** — a stray `git checkout main` silently switches the whole tree and discards in-flight work. (Commit + push before any review tooling so a clobber is one `git checkout <branch>` away from recovery, and verify the branch/HEAD afterward — `git status` clean does not prove the tree is intact.)
- Second-opinion review with Codex: `scripts/codex-review.sh diff [base]` for branch diffs, `scripts/codex-review.sh doc <file> [lens]` for plans/documents. The invocation flags live ONLY in that script (#529 — it resolved the old "freeform hangs" claim: the 2026-06-06 hang no longer reproduces, and doc mode uses the read-only sandbox form). Codex is non-deterministic — follow the multi-pass convergence protocol in `docs/plans/README.md` (vary the lens each pass; two consecutive clean passes).

## Architecture

- See `docs/architecture.md` for the current structure (gh CLI patterns). Commands in `pkg/cmd/<resource>/<action>/` use the declarative runners (`cmdutil.RunDetail` / `listcmd.Spec` — hand-written runE only for documented exceptions); infra in `internal/{api,auth,config}`; shared helpers in `pkg/cmdutil` and `pkg/output`. Use the Factory for DI; keep `cmd/zr/main.go` minimal.

## Release process

- Releases are cut by pushing a `vX.Y.Z` git tag → `.github/workflows/release.yml` runs GoReleaser (`release --clean`, pinned `~> v2`) → publishes a GitHub release (darwin/linux × amd64/arm64 + checksums) and updates the Homebrew tap.
- The tap ships a **formula** (`brews:`), NOT a cask — keeping macOS **and** Linux `brew install matsuzj/tap/zr` working. (A cask is macOS-only; do not migrate.)
- Releasing is an irreversible outward action — get explicit human sign-off first, and run the E2E gate on the exact release commit. `make release-check` now asserts a clean, full-run E2E **receipt** (`tests/logs/summary-<sha>-*.json`, written by every `run-all.sh` run) for the exact HEAD (#527) — an honest-mistake guard, not a fraud gate.
- The structural sign-off is the tag push itself: `git push` of a `v*` tag is NOT in any permission allowlist, so the harness prompt is the human gate (the standing goreleaser allowance covers `check`/`--snapshot` only).
