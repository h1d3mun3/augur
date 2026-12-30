#!/usr/bin/env bash
# Tier 0 — gvproxy/check-freshness.sh grades a patch that applies cleanly but leaves the patched
# tree failing `go vet` or `go test` as ACTION, with its own title, an issue-body line saying so and
# a bounded excerpt of the failure. Covers the one-process local run and the split CI run: the
# tokenless --run-patched-tests half (no gh needed, reports state= / sha= and the go output) and
# the trusted --use-patched-tests-result half (runs no go vet/test, accepts only a known state for
# the upstream main it resolved). No network, no real Go: the script runs from a scratch copy
# whose build.sh points REPO at a local fixture repository (fetched over file://), with `gh` and
# `go` stubs on PATH. The go stub records each call's environment and arguments.
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
source "$HERE/lib.sh"
section "Tier 0 — gvproxy freshness check: patched-tree go vet / go test"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

# --- fixture upstream: pin, a main the patch applies to, and a main it conflicts with ----------
UP="$T/upstream"
g init --quiet "$UP"
g -C "$UP" config uploadpack.allowAnySHA1InWant true
mkdir -p "$UP/cmd/gvproxy" "$UP/pkg/a" "$UP/vendor"
printf 'module example.invalid/gtv\n\ngo 1.22\n' > "$UP/go.mod"
: > "$UP/vendor/modules.txt"
printf 'package main\n\nfunc main() {}\n' > "$UP/cmd/gvproxy/main.go"
printf 'package a\n\nfunc F() int {\n\treturn 1\n}\n' > "$UP/pkg/a/a.go"
mkdir -p "$UP/pkg/tap"
printf 'package tap\n\nfunc drop(buf []byte) bool { return len(buf) < header.EthernetMinimumSize }\n' > "$UP/pkg/tap/switch.go"
g -C "$UP" add -A && g -C "$UP" commit --quiet -m pin
PIN="$(g -C "$UP" rev-parse HEAD)"

printf 'package a\n\nimport "testing"\n\nfunc TestF(t *testing.T) { F() }\n' > "$UP/pkg/a/a_test.go"
g -C "$UP" add -A && g -C "$UP" commit --quiet -m 'add a test'
MAIN_OK="$(g -C "$UP" rev-parse HEAD)"

g -C "$UP" checkout --quiet "$PIN"
printf 'package a\n\nfunc F() int {\n\treturn 3\n}\n' > "$UP/pkg/a/a.go"
g -C "$UP" commit --quiet -am 'change F'
MAIN_CONFLICT="$(g -C "$UP" rev-parse HEAD)"

g -C "$UP" checkout --quiet "$PIN"
# Still mentions EthernetMinimumSize (TrimFront), but has no length comparison.
printf 'package tap\n\nfunc drop(buf []byte) bool { return false }\n\nfunc gw(data View) { data.TrimFront(header.EthernetMinimumSize) }\n' > "$UP/pkg/tap/switch.go"
g -C "$UP" commit --quiet -am 'drop the runt-frame guard'
PIN_NOGUARD="$(g -C "$UP" rev-parse HEAD)"

# --- scratch copy of the gvproxy dir: the real script, a build.sh and a patch for the fixture --
GV="$T/gv"; mkdir -p "$GV"
cp "$REPO/gvproxy/check-freshness.sh" "$GV/"
printf 'PIN="%s"\nREPO="file://%s"\n' "$PIN" "$UP" > "$GV/build.sh"
cat > "$GV/augur-egress.patch" <<'EOF'
diff --git a/pkg/a/a.go b/pkg/a/a.go
--- a/pkg/a/a.go
+++ b/pkg/a/a.go
@@ -1,5 +1,5 @@
 package a

 func F() int {
-	return 1
+	return 2
 }
EOF

# --- stubs ----------------------------------------------------------------------------------------
BIN="$T/bin"; NOGO="$T/nogo"; mkdir -p "$BIN" "$NOGO"
cat > "$NOGO/gh" <<'EOF'
#!/usr/bin/env bash
# Answers the four `gh api` queries check-freshness.sh makes; logs a GOOS it can see, and
# each call's arguments to GH_LOG.
if [ -n "${GOOS:-}" ] && [ -n "${GO_LOG:-}" ]; then echo "gh sees GOOS=$GOOS" >> "$GO_LOG"; fi
if [ -n "${GH_LOG:-}" ]; then echo "gh $*" >> "$GH_LOG"; fi
case "$*" in
  *commits/main*)           echo "$FAKE_MAIN 2026-11-01" ;;
  *commits/*)               echo "2026-10-01" ;;
  *ahead_by*)               echo 1 ;;
  *files*)                  echo "pkg/a/a_test.go" ;;
  *commits*)                printf '%s\t%s\t%s\n' "${FAKE_MAIN:0:8}" 2026-11-01 "add a test" ;;
esac
EOF
cat > "$BIN/go" <<'EOF'
#!/usr/bin/env bash
# Records "[patched|unpatched] GOOS GOARCH CGO_ENABLED GOFLAGS GOTOOLCHAIN :: args" per call, and
# "secret" lines naming any token or workflow-file variable it can see. FAKE_GO_FAIL lists the
# subcommands (version, vet, test) that fail on the patched tree, printing FAKE_GO_OUT first;
# FAKE_GO_FAIL_UNPATCHED lists those that fail on the unpatched tree.
tree=unpatched; grep -q 'return 2' pkg/a/a.go 2>/dev/null && tree=patched
echo "[$tree] ${GOOS:--} ${GOARCH:--} ${CGO_ENABLED:--} ${GOFLAGS:--} ${GOTOOLCHAIN:--} :: $*" >> "$GO_LOG"
for v in GH_TOKEN GITHUB_TOKEN GITHUB_OUTPUT GITHUB_ENV GITHUB_PATH GITHUB_STEP_SUMMARY; do
  if [ -n "${!v:-}" ]; then echo "secret $v visible to go $1" >> "$GO_LOG"; fi
done
for v in GOARM GOARM64 GO386 GOAMD64 GOEXPERIMENT; do
  if [ -n "${!v:-}" ]; then echo "target $v=${!v} visible to go $1" >> "$GO_LOG"; fi
done
if [ "${GOWORK:-}" != off ]; then echo "target GOWORK=${GOWORK:-} visible to go $1" >> "$GO_LOG"; fi
if [ "$tree" = patched ]; then fails=" ${FAKE_GO_FAIL:-} "; else fails=" ${FAKE_GO_FAIL_UNPATCHED:-} "; fi
if [ "${fails#* $1 }" != "$fails" ]; then
  [ -n "${FAKE_GO_OUT:-}" ] && cat "$FAKE_GO_OUT"
  exit 1
fi
case "$1" in
  version) echo "go version go1.24.0 linux/arm64" ;;
  test)    echo "ok  	example.invalid/gtv/pkg/a	0.01s" ;;
esac
exit 0
EOF
cp "$NOGO/gh" "$BIN/gh"
chmod +x "$BIN/go" "$BIN/gh" "$NOGO/gh"

# run_check MAIN_SHA PATHDIR [OPTION] — run the script in a fresh directory ($rundir); sets rc,
# out, body, ghout, golog, ghlog. PATCHED_TESTS_STATE / PATCHED_TESTS_SHA / PATCHED_TESTS_LOG pass through when exported.
# The go variables are unset first; RUN_ENV (an array of NAME=value) sets some again.
run_check() {
  rundir="$T/run.$RANDOM"; mkdir -p "$rundir"; : > "$rundir/go.log"; : > "$rundir/gh.log"; : > "$rundir/ghout"
  out="$(cd "$rundir" && env -u GOOS -u GOARCH -u CGO_ENABLED -u GOFLAGS -u GOTOOLCHAIN ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
           PATH="$2:/usr/bin:/bin" FAKE_MAIN="$1" GO_LOG="$rundir/go.log" GH_LOG="$rundir/gh.log" \
           BODY_FILE="$rundir/body.md" GITHUB_OUTPUT="$rundir/ghout" GH_TOKEN=tok GITHUB_TOKEN=tok \
           GITHUB_ENV="$rundir/env" GITHUB_PATH="$rundir/path" GITHUB_STEP_SUMMARY="$rundir/summary" \
           bash "$GV/check-freshness.sh" ${3+"$3"} 2>&1)"
  rc=$?
  body="$(cat "$rundir/body.md" 2>/dev/null)"; ghout="$(cat "$rundir/ghout")"; golog="$(cat "$rundir/go.log")"; ghlog="$(cat "$rundir/gh.log")"
}

# --- patched tree passes --------------------------------------------------------------------------
section "clean patch, patched tree passes vet and test"
unset FAKE_GO_FAIL FAKE_GO_OUT
run_check "$MAIN_OK" "$BIN"
eq 0 "$rc" "exit 0 (test-only drift is NOISE)"
has "$out" "tests  : pass" "summary reports tests: pass"
has "$ghout" "severity=NOISE" "workflow severity NOISE"
has "$ghout" "tests=pass" "workflow gets tests=pass"
has "$body" 'the patched tree passes `go vet` (darwin/arm64) and `go test`' "body says the patched tree passes"
has "$golog" "darwin arm64 0 -mod=vendor auto :: vet ./pkg/a" "vet: darwin/arm64, cgo off, vendored, GOTOOLCHAIN=auto, on the patched package"
has "$golog" "- - - -mod=vendor auto :: test -count=1 -timeout 10m ./pkg/a" "test: native, vendored, GOTOOLCHAIN=auto, with a timeout"
has "$body" "\`GOTOOLCHAIN=auto GOFLAGS=-mod=vendor GOWORK=off GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go vet ./pkg/a\`" "runbook gives the exact vet command the check runs"
has "$body" "\`GOTOOLCHAIN=auto GOFLAGS=-mod=vendor GOWORK=off go test -count=1 -timeout 10m ./pkg/a\`, with none of \`GOOS GOARCH GOARM GOARM64 GO386 GOAMD64 CGO_ENABLED GOEXPERIMENT\` set" "runbook gives the exact test command the check runs"
eq "" "$(printf "%s\n" "$golog" | grep -E "visible to go (vet|test)")" "go vet/test see no token or workflow-file variable"
hasnt "$golog" "[unpatched]" "no baseline run when the patched tree passes"
has "$body" "or applies but the patched tree fails" "runbook's rebase step covers a failing patched tree"

# --- caller-exported target variables --------------------------------------------------------------
section "GOOS/GOARCH and friends exported by the caller do not leak into vet or test"
unset FAKE_GO_FAIL FAKE_GO_OUT
RUN_ENV=(GOOS=plan9 GOARCH=mips GOARM=5 GOARM64=v9.9 GO386=sse2 GOAMD64=v4 CGO_ENABLED=1 GOEXPERIMENT=bogus GOWORK=/nonexistent/go.work GOTOOLCHAIN=local GOFLAGS=-mod=mod)
run_check "$MAIN_OK" "$BIN"
unset RUN_ENV
has "$out" "tests  : pass" "still a native pass"
has "$golog" "[patched] darwin arm64 0 -mod=vendor auto :: vet ./pkg/a" "vet: darwin/arm64 and its own GOFLAGS/GOTOOLCHAIN"
has "$golog" "[patched] - - - -mod=vendor auto :: test -count=1 -timeout 10m ./pkg/a" "test: GOOS/GOARCH/CGO_ENABLED unset, its own GOFLAGS/GOTOOLCHAIN"
eq "" "$(printf "%s\n" "$golog" | grep "^target ")" "no go call (vet, test, version, list) sees GOARM, GOARM64, GO386, GOAMD64, GOEXPERIMENT or a GOWORK other than off"
has "$golog" "gh sees GOOS=plan9" "the caller's values do reach the script (the case exercises inheritance)"
has "$golog" "[patched] - - - -mod=vendor auto :: version" "the version probe: GOOS/GOARCH unset too"
has "$golog" "[patched] darwin arm64 1 -mod=vendor auto :: list" "go list: darwin/arm64 with cgo"

# --- vet fails --------------------------------------------------------------------------------------
section "clean patch, patched tree fails go vet"
printf '# example.invalid/gtv/pkg/a\nvet: pkg/a/a_test.go:5:28: not enough arguments in call to F\n' > "$T/vet.out"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out"
run_check "$MAIN_OK" "$BIN"
eq 1 "$rc" "exit 1"
has "$out" "SEVERITY: ACTION" "severity ACTION"
has "$out" "tests  : fail-vet" "summary reports tests: fail-vet"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$ghout" "title=gvproxy: patch applies but the patched tree fails go vet/test (action required)" "distinct issue title"
has "$body" "applies cleanly" "body still says the patch applies"
has "$body" 'patched tree FAILS `go vet`' "body says the patched tree fails vet"
has "$body" "not enough arguments in call to F" "body carries the vet error"
hasnt "$golog" ":: test" "go test is not run after vet fails"

# --- test fails -------------------------------------------------------------------------------------
section "clean patch, patched tree fails go test"
printf -- '--- FAIL: TestF (0.00s)\nFAIL\texample.invalid/gtv/pkg/a\t0.01s\n' > "$T/test.out"
export FAKE_GO_FAIL=test FAKE_GO_OUT="$T/test.out"
run_check "$MAIN_OK" "$BIN"
eq 1 "$rc" "exit 1"
has "$out" "tests  : fail-test" "summary reports tests: fail-test"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$body" 'patched tree FAILS `go test`' "body says the patched tree fails test"
has "$body" "--- FAIL: TestF" "body carries the test failure"
has "$golog" "[unpatched] - - - -mod=vendor auto :: test -count=1 -timeout 10m ./pkg/a" "the failing step re-runs on unpatched main"
eq "" "$(printf "%s\n" "$golog" | grep -E "visible to go (vet|test)")" "go vet/test see no token or workflow-file variable (baseline included)"

# --- unpatched main fails the same way: not the patch's failure ------------------------------------
section "patched tree fails go vet, unpatched main fails it too"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out" FAKE_GO_FAIL_UNPATCHED=vet
run_check "$MAIN_OK" "$BIN"
unset FAKE_GO_FAIL_UNPATCHED
eq 0 "$rc" "exit 0 (not ACTION)"
has "$out" "tests  : upstream-vet" "summary reports tests: upstream-vet"
hasnt "$ghout" "severity=ACTION" "workflow severity is not ACTION"
has "$body" 'but so does unpatched main' "body says unpatched main fails too"
has "$body" "not enough arguments in call to F" "body still carries the excerpt"

section "vet fails on both trees, test fails on the patched tree only"
export FAKE_GO_FAIL="vet test" FAKE_GO_OUT="$T/vet.out" FAKE_GO_FAIL_UNPATCHED=vet
run_check "$MAIN_OK" "$BIN"
unset FAKE_GO_FAIL_UNPATCHED
has "$out" "tests  : fail-test" "go test still runs and its patch-only failure wins"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$ghout" "tests=fail-test" "workflow gets tests=fail-test"

# A git that fails one subcommand ($FAKE_GIT_FAIL), for the comparison and ls-remote failures.
GITFAIL="$T/gitfail"; mkdir -p "$GITFAIL"
REALGIT="$(command -v git)"
printf '#!/usr/bin/env bash\ncase " $* " in *" $FAKE_GIT_FAIL "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$REALGIT" > "$GITFAIL/git"
chmod +x "$GITFAIL/git"

section "a failed step whose unpatched comparison cannot run"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out" FAKE_GIT_FAIL=worktree
run_check "$MAIN_OK" "$GITFAIL:$BIN"
unset FAKE_GIT_FAIL
has "$out" "tests  : no-baseline" "summary reports tests: no-baseline"
hasnt "$ghout" "severity=ACTION" "not blamed on the patch"
has "$ghout" "tests=no-baseline" "workflow gets tests=no-baseline (the run goes red)"
has "$body" "the unpatched comparison could not run" "body says why"

# --- excerpt is bounded and cannot break its code block ---------------------------------------------
section "failure excerpt is bounded"
xs="$(printf 'x%.0s' $(seq 1 300))"
{ for i in $(seq 1 2000); do printf 'line%03d ````` %s\n' "$i" "$xs"; done; } > "$T/long.out"   # ~600 KB: past any pipe buffer
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/long.out"
run_check "$MAIN_OK" "$BIN"
excerpt="$(printf '%s\n' "$body" | awk '/^\*\*Patched-tree failure/ { f = 1; next } f && /^```$/ { if (++n == 2) exit; next } f && n == 1')"
eq 40 "$(printf '%s\n' "$excerpt" | grep -c .)" "at most 40 lines"
eq 0 "$(printf '%s\n' "$excerpt" | awk 'length > 200' | grep -c .)" "no line longer than 200 characters"
eq 2 "$(printf '%s\n' "$body" | grep -c '```')" "only the two fences carry triple backticks"
hasnt "$body" "line041" "lines past the bound are dropped"
has "$ghout" "severity=ACTION" "a log far past the pipe buffer still reaches the workflow as ACTION"
has "$out" "SEVERITY: ACTION" "and the summary is printed"

# --- go cannot run: never ACTION on its own ------------------------------------------------------
section "go present but the toolchain cannot run in the tree"
export FAKE_GO_FAIL=version; unset FAKE_GO_OUT
run_check "$MAIN_OK" "$BIN"
has "$out" "tests  : unavailable" "summary reports tests: unavailable"
hasnt "$ghout" "severity=ACTION" "a broken toolchain is not ACTION"
has "$body" 'could not run (no working go)' "body says vet/test did not run"
hasnt "$golog" ":: vet" "vet is not attempted"

section "no go on PATH"
unset FAKE_GO_FAIL
if PATH="$NOGO:/usr/bin:/bin" command -v go >/dev/null; then
  skip "no-go run" "a go sits in /usr/bin or /bin here"
else
  run_check "$MAIN_OK" "$NOGO"
  has "$out" "tests  : unavailable" "summary reports tests: unavailable"
  hasnt "$ghout" "severity=ACTION" "missing go is not ACTION"
  has "$body" 'could not run (no working go)' "body says vet/test did not run"
fi

# --- conflict keeps its own title and skips vet/test -----------------------------------------------
section "patch conflicts"
run_check "$MAIN_CONFLICT" "$BIN"
eq 1 "$rc" "exit 1"
has "$ghout" "title=gvproxy: patch no longer applies to upstream main (action required)" "conflict title unchanged"
has "$out" "tests  : skipped" "summary reports tests: skipped"
hasnt "$golog" ":: vet" "vet is not run on an unpatched tree"
hasnt "$body" "Patched-tree failure" "no failure excerpt"

# --- split mode, tokenless half: --run-patched-tests ------------------------------------------------
# Resolves upstream main itself (git ls-remote of the fixture's refs/heads/main), with no gh on
# PATH at all, and reports state= / sha= plus the go output in PATCHED_TESTS_LOG.
GOONLY="$T/goonly"; mkdir -p "$GOONLY"; cp "$BIN/go" "$GOONLY/go"
unset PATCHED_TESTS_STATE PATCHED_TESTS_SHA PATCHED_TESTS_LOG FAKE_GO_FAIL FAKE_GO_OUT

section "--run-patched-tests: patched tree passes"
g -C "$UP" update-ref refs/heads/main "$MAIN_OK"
run_check "" "$GOONLY" --run-patched-tests
eq 0 "$rc" "exit 0"
has "$ghout" "state=pass" "emits state=pass"
has "$ghout" "sha=$MAIN_OK" "emits the upstream main commit it tested"
has "$golog" "[patched] darwin arm64 0 -mod=vendor auto :: vet ./pkg/a" "runs go vet on the patched tree"
has "$golog" ":: test -count=1 -timeout 10m ./pkg/a" "runs go test"
hasnt "$golog" ":: list" "runs no go list (no drift check in this mode)"
[[ -e "$rundir/body.md" ]] && fail "writes no issue body" || ok "writes no issue body"
hasnt "$ghout" "severity=" "emits no severity"

section "--run-patched-tests: patched tree fails go vet"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out" PATCHED_TESTS_LOG="$T/split-vet.log"
run_check "" "$GOONLY" --run-patched-tests
unset PATCHED_TESTS_LOG
eq 0 "$rc" "exit 0 (the state is the result)"
has "$ghout" "state=fail-vet" "emits state=fail-vet"
has "$(cat "$T/split-vet.log")" "not enough arguments in call to F" "go output lands in PATCHED_TESTS_LOG"

section "--run-patched-tests: git ls-remote fails"
export FAKE_GIT_FAIL=ls-remote
run_check "" "$GITFAIL:$GOONLY" --run-patched-tests
unset FAKE_GIT_FAIL
eq 0 "$rc" "still exits 0"
has "$ghout" "state=unavailable" "emits state=unavailable"
has "$ghout" "sha=" "emits an empty sha="

section "--run-patched-tests: patch conflicts"
unset FAKE_GO_FAIL FAKE_GO_OUT
g -C "$UP" update-ref refs/heads/main "$MAIN_CONFLICT"
run_check "" "$GOONLY" --run-patched-tests
has "$ghout" "state=skipped" "emits state=skipped"
has "$ghout" "sha=$MAIN_CONFLICT" "still names the commit"
hasnt "$golog" ":: vet" "runs no vet on a tree the patch does not apply to"

# --- split mode, trusted half: --use-patched-tests-result -------------------------------------------
# The go stub stays on PATH for the drift check's go list; vet, test and the version probe must
# never run, whatever the result says.
no_tests_run() {
  eq "" "$(printf '%s\n' "$golog" | grep -E ':: (vet|test|version)')" "runs no go vet, go test or go version"
}

section "--use-patched-tests-result: a valid failing result is honored"
printf '# example.invalid/gtv/pkg/a\nvet: from the test job: bad `call`\n' > "$T/job.log"
export PATCHED_TESTS_STATE=fail-vet PATCHED_TESTS_SHA="$MAIN_OK" PATCHED_TESTS_LOG="$T/job.log"
run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
eq 1 "$rc" "exit 1"
has "$ghout" "severity=ACTION" "severity ACTION"
has "$ghout" "title=gvproxy: patch applies but the patched tree fails go vet/test (action required)" "distinct title"
has "$body" "from the test job: bad 'call'" "excerpt comes from PATCHED_TESTS_LOG, backticks defused here"
no_tests_run

section "--use-patched-tests-result: a valid passing result is honored"
export PATCHED_TESTS_STATE=pass
run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
eq 0 "$rc" "exit 0"
has "$out" "tests  : pass" "summary reports tests: pass"
no_tests_run

section "--use-patched-tests-result: no-baseline is honored and passed on"
export PATCHED_TESTS_STATE=no-baseline
run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
has "$ghout" "tests=no-baseline" "workflow gets tests=no-baseline"
hasnt "$ghout" "severity=ACTION" "not ACTION"
no_tests_run

for bad in "" bogus skipped "pass
severity=ACTION" "fail-vet "; do
  section "--use-patched-tests-result: state [$bad] is not a known state"
  export PATCHED_TESTS_STATE="$bad"
  run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
  has "$out" "tests  : unavailable" "becomes unavailable"
  hasnt "$ghout" "severity=ACTION" "is not ACTION"
  has "$body" "the test job's result is missing or not a known state" "body says why"
  no_tests_run
done

section "--use-patched-tests-result: result for another upstream commit"
export PATCHED_TESTS_STATE=fail-vet PATCHED_TESTS_SHA="$MAIN_CONFLICT"
run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
has "$out" "tests  : unavailable" "becomes unavailable"
hasnt "$ghout" "severity=ACTION" "is not ACTION"
has "$body" "the test job tested upstream \`${MAIN_CONFLICT:0:8}\`, not \`${MAIN_OK:0:8}\`" "body names both commits"
no_tests_run

section "--use-patched-tests-result: no or malformed commit"
for badsha in "" "not-a-sha \`x\`"; do
  export PATCHED_TESTS_SHA="$badsha"
  run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
  has "$out" "tests  : unavailable" "[$badsha] becomes unavailable"
  has "$body" "the test job did not report a valid upstream commit" "[$badsha] body says why"
  hasnt "$body" "not-a-sha" "[$badsha] the bad value is not echoed"
done

section "--use-patched-tests-result: a symlinked log is not read"
printf 'SECRET-FILE-CONTENT\n' > "$T/secret"; ln -s "$T/secret" "$T/link.log"
export PATCHED_TESTS_STATE=fail-vet PATCHED_TESTS_SHA="$MAIN_OK" PATCHED_TESTS_LOG="$T/link.log"
run_check "$MAIN_OK" "$BIN" --use-patched-tests-result
has "$ghout" "severity=ACTION" "still ACTION"
hasnt "$body" "SECRET-FILE-CONTENT" "the symlink's target is not quoted"

section "--use-patched-tests-result: a conflicting patch ignores the result"
export PATCHED_TESTS_STATE=pass PATCHED_TESTS_SHA="$MAIN_CONFLICT"
run_check "$MAIN_CONFLICT" "$BIN" --use-patched-tests-result
has "$ghout" "title=gvproxy: patch no longer applies to upstream main (action required)" "conflict title"
has "$out" "tests  : skipped" "tests: skipped"
no_tests_run
unset PATCHED_TESTS_STATE PATCHED_TESTS_SHA PATCHED_TESTS_LOG

# --- pin at upstream main (CURRENT): the patch and its tests are still checked ------------------------
# FAKE_MAIN is the pin itself. No drift is compared (no compare query, no go list), but the patch is
# applied at the pin and the patched-tree result is still graded and reported as tests=.
no_drift_compared() {
  has "$ghlog" "commits/main" "resolves upstream main with gh (the gh log is live)"
  hasnt "$ghlog" "compare" "makes no compare query"
  hasnt "$golog" ":: list" "runs no go list (no build graph to compare)"
}

section "CURRENT, local run: patched tree passes"
unset FAKE_GO_FAIL FAKE_GO_OUT
run_check "$PIN" "$BIN"
eq 0 "$rc" "exit 0"
eq "SEVERITY: CURRENT — gvproxy pin ${PIN:0:8} is at upstream main (2026-11-01); patched tests: pass" "$out" "a one-line summary with the tests state"
has "$ghout" "severity=CURRENT" "workflow severity CURRENT"
has "$ghout" "tests=pass" "workflow gets tests=pass"
has "$golog" "[patched] darwin arm64 0 -mod=vendor auto :: vet ./pkg/a" "go vet runs on the patched pin"
has "$golog" "[patched] - - - -mod=vendor auto :: test -count=1 -timeout 10m ./pkg/a" "go test runs on the patched pin"
no_drift_compared

section "CURRENT, local run: patched tree fails go vet"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out"
run_check "$PIN" "$BIN"
eq 1 "$rc" "exit 1"
has "$out" "SEVERITY: ACTION" "severity ACTION"
has "$out" "tests  : fail-vet" "summary reports tests: fail-vet"
has "$out" "graph  : skipped" "summary says the graph comparison was skipped"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$ghout" "title=gvproxy: patch applies but the patched tree fails go vet/test (action required)" "the patched-tree failure title"
has "$ghout" "tests=fail-vet" "workflow gets tests=fail-vet"
has "$body" "the pin **is** upstream \`main\` (0 commits ahead)" "body says the pin is upstream main"
hasnt "$body" "**0** commits ahead" "no zero-drift count line"
has "$body" 'patched tree FAILS `go vet`** (darwin/arm64, test files included) — the patch needs a manual rebase onto the pin' "body says the patch is broken at the pin"
has "$body" "not enough arguments in call to F" "body carries the excerpt"
has "$body" "is already upstream main (\`$PIN\`); keep it." "runbook does not ask to bump PIN"
hasnt "$body" "Bump \`PIN\`" "no bump step"
has "$body" "In a clone of upstream at the pin with" "runbook's vet/test step names the pin"
hasnt "$body" "5. If the patch conflicted" "no rebase-against-main step"
no_drift_compared

section "CURRENT, local run: patched tree fails go test"
export FAKE_GO_FAIL=test FAKE_GO_OUT="$T/test.out"
run_check "$PIN" "$BIN"
eq 1 "$rc" "exit 1"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$ghout" "title=gvproxy: patch applies but the patched tree fails go vet/test (action required)" "the patched-tree failure title"
has "$ghout" "tests=fail-test" "workflow gets tests=fail-test"
has "$body" 'patched tree FAILS `go test`** — the patch needs a manual rebase onto the pin' "body says the patch is broken at the pin"
has "$body" "--- FAIL: TestF" "body carries the test failure"
hasnt "$body" "Bump \`PIN\`" "no bump step"
no_drift_compared

section "CURRENT, local run: upstream main cannot be fetched"
unset FAKE_GO_FAIL FAKE_GO_OUT
export FAKE_GIT_FAIL=fetch
run_check "$PIN" "$GITFAIL:$BIN"
unset FAKE_GIT_FAIL
eq 0 "$rc" "exit 0"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=unavailable" "workflow gets tests=unavailable (the run goes red), not skipped"
has "$out" "; patched tests: unavailable (upstream main could not be fetched)" "summary line says why"
has "$body" "patch apply-check could not run (clone failed)" "body says the clone failed"
hasnt "$golog" ":: vet" "runs no vet"

section "CURRENT, local run: go cannot run in the tree"
export FAKE_GO_FAIL=version; unset FAKE_GO_OUT
run_check "$PIN" "$BIN"
eq 0 "$rc" "exit 0"
has "$out" "SEVERITY: CURRENT" "severity CURRENT"
has "$out" "; patched tests: unavailable (no working go)" "summary line says why"
has "$ghout" "tests=unavailable" "workflow gets tests=unavailable (the run goes red)"
has "$body" 'could not run (no working go)' "body says why"

section "CURRENT, local run: a failed step whose unpatched comparison cannot run"
export FAKE_GO_FAIL=vet FAKE_GO_OUT="$T/vet.out" FAKE_GIT_FAIL=worktree
run_check "$PIN" "$GITFAIL:$BIN"
unset FAKE_GIT_FAIL
eq 0 "$rc" "exit 0"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=no-baseline" "workflow gets tests=no-baseline (the run goes red)"
has "$out" "; patched tests: no-baseline (a step failed and the unpatched comparison could not run)" "summary line says why"
unset FAKE_GO_FAIL FAKE_GO_OUT

section "CURRENT, --use-patched-tests-result: a passing result for the pin"
export PATCHED_TESTS_STATE=pass PATCHED_TESTS_SHA="$PIN" PATCHED_TESTS_LOG="$T/job.log"
run_check "$PIN" "$BIN" --use-patched-tests-result
eq 0 "$rc" "exit 0"
has "$out" "; patched tests: pass" "summary line carries the tests state"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=pass" "workflow gets tests=pass"
no_tests_run
no_drift_compared

section "CURRENT, --use-patched-tests-result: a failing result for the pin"
export PATCHED_TESTS_STATE=fail-vet
run_check "$PIN" "$BIN" --use-patched-tests-result
eq 1 "$rc" "exit 1"
has "$ghout" "severity=ACTION" "severity ACTION"
has "$ghout" "title=gvproxy: patch applies but the patched tree fails go vet/test (action required)" "the patched-tree failure title"
has "$body" "from the test job: bad 'call'" "excerpt comes from PATCHED_TESTS_LOG"
no_tests_run

section "CURRENT, --use-patched-tests-result: the test job could not run go"
export PATCHED_TESTS_STATE=unavailable
run_check "$PIN" "$BIN" --use-patched-tests-result
eq 0 "$rc" "exit 0"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=unavailable" "workflow gets tests=unavailable"
has "$out" "; patched tests: unavailable (no working go in the test job)" "summary line says why"
no_tests_run

section "CURRENT, --use-patched-tests-result: result for another upstream commit"
export PATCHED_TESTS_STATE=pass PATCHED_TESTS_SHA="$MAIN_OK"
run_check "$PIN" "$BIN" --use-patched-tests-result
eq 0 "$rc" "exit 0"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=unavailable" "a pass for another commit becomes tests=unavailable"
has "$out" "the test job tested upstream \`${MAIN_OK:0:8}\`, not \`${PIN:0:8}\`" "summary line names both commits"
no_tests_run

section "CURRENT, --use-patched-tests-result: an unknown state"
export PATCHED_TESTS_STATE=bogus PATCHED_TESTS_SHA="$PIN"
run_check "$PIN" "$BIN" --use-patched-tests-result
eq 0 "$rc" "exit 0"
has "$ghout" "severity=CURRENT" "severity CURRENT"
has "$ghout" "tests=unavailable" "becomes tests=unavailable"
has "$out" "; patched tests: unavailable (the test job's result is missing or not a known state)" "summary line says why"
no_tests_run

section "CURRENT, --use-patched-tests-result: upstream main cannot be fetched"
export PATCHED_TESTS_STATE=pass PATCHED_TESTS_SHA="$PIN" FAKE_GIT_FAIL=fetch
run_check "$PIN" "$GITFAIL:$BIN" --use-patched-tests-result
unset FAKE_GIT_FAIL
has "$ghout" "tests=unavailable" "a pass that cannot be checked against a patched tree becomes tests=unavailable"
has "$ghout" "severity=CURRENT" "severity CURRENT"
no_tests_run
unset PATCHED_TESTS_STATE PATCHED_TESTS_SHA PATCHED_TESTS_LOG

section "behind upstream: upstream main cannot be fetched"
export FAKE_GIT_FAIL=fetch
run_check "$MAIN_OK" "$GITFAIL:$BIN"
unset FAKE_GIT_FAIL
has "$ghout" "tests=unavailable" "workflow gets tests=unavailable (the run goes red), not skipped"
has "$out" "tests  : unavailable (upstream main could not be fetched)" "summary says why"

# The patch does not apply at its own pin: build.sh pins the commit the patch conflicts with.
printf 'PIN="%s"\nREPO="file://%s"\n' "$MAIN_CONFLICT" "$UP" > "$GV/build.sh"
section "CURRENT, local run: the patch does not apply at the pin"
run_check "$MAIN_CONFLICT" "$BIN"
eq 1 "$rc" "exit 1"
has "$ghout" "severity=ACTION" "severity ACTION"
has "$ghout" "title=gvproxy: patch no longer applies to upstream main (action required)" "the conflict title"
has "$ghout" "tests=skipped" "workflow gets tests=skipped"
has "$body" "**NO LONGER APPLIES** to main — the patch needs a manual rebase onto the pin" "body says the patch is broken at the pin"
hasnt "$golog" ":: vet" "runs no vet on a tree the patch does not apply to"
no_drift_compared

section "CURRENT, --use-patched-tests-result: the patch does not apply at the pin"
export PATCHED_TESTS_STATE=pass PATCHED_TESTS_SHA="$MAIN_CONFLICT"
run_check "$MAIN_CONFLICT" "$BIN" --use-patched-tests-result
eq 1 "$rc" "exit 1"
has "$ghout" "title=gvproxy: patch no longer applies to upstream main (action required)" "the conflict title, whatever the result says"
no_tests_run
unset PATCHED_TESTS_STATE PATCHED_TESTS_SHA
printf 'PIN="%s"\nREPO="file://%s"\n' "$PIN" "$UP" > "$GV/build.sh"

section "an unknown option is refused"
run_check "$MAIN_OK" "$BIN" --bogus
eq 2 "$rc" "exit 2"
eq "" "$golog" "runs nothing"

# --- runt-frame guard in the pinned tree ----------------------------------------------------------
# The patch does not carry the guard; the pinned upstream tree must.
section "pinned tree has the runt-frame guard: no extra finding"
unset FAKE_GO_FAIL FAKE_GO_OUT
run_check "$MAIN_OK" "$BIN"
eq 0 "$rc" "exit 0"
has "$out" "rx guard : present" "summary reports the guard present"
hasnt "$body" "NO runt-frame guard" "no guard finding in the body"
hasnt "$ghout" "runt-frame" "no guard title"

section "pinned tree lacks the runt-frame guard: ACTION"
printf 'PIN="%s"\nREPO="file://%s"\n' "$PIN_NOGUARD" "$UP" > "$GV/build.sh"
run_check "$MAIN_OK" "$BIN"
eq 1 "$rc" "exit 1"
has "$out" "SEVERITY: ACTION" "severity ACTION"
has "$out" "rx guard : missing" "summary reports the guard missing"
has "$ghout" "severity=ACTION" "workflow severity ACTION"
has "$ghout" "title=gvproxy: pinned tree lost the runt-frame guard (action required)" "the guard title"
has "$body" "has **NO runt-frame guard** (\`EthernetMinimumSize\`)" "body names the missing guard"
has "$body" "take down the VM's network datapath" "body says why it matters"

section "pin at upstream main lacks the runt-frame guard: ACTION"
run_check "$PIN_NOGUARD" "$BIN"
eq 1 "$rc" "exit 1"
has "$out" "rx guard : missing" "the main tree is the pinned tree"
has "$ghout" "title=gvproxy: pinned tree lost the runt-frame guard (action required)" "the guard title"
printf 'PIN="%s"\nREPO="file://%s"\n' "$PIN" "$UP" > "$GV/build.sh"

# --- package list derived from the real patch------------------------------------------------------
section "patched packages come from the real augur-egress.patch"
pkgs="$(PATCH="$REPO/gvproxy/augur-egress.patch" bash -c \
  "$(sed -n '/^patched_pkgs() {/,/^}/p' "$REPO/gvproxy/check-freshness.sh"); patched_pkgs" | tr '\n' ' ')"
eq "./cmd/gvproxy ./pkg/services/dns ./pkg/services/forwarder ./pkg/services/ntp ./pkg/types ./pkg/virtualnetwork " \
  "$pkgs" "every directory with a patched .go file, test-only ones included"

finish
