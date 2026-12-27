#!/usr/bin/env bash
# Tier 1 (offline) — `augur destroy <name>...` with several names, in both modes. No runtime needed.
# What must hold: every name is checked before anything is touched; each target gets the full
# per-project teardown and nothing else does; a failed delete is never reported as a removal and does
# not stop the other targets; an interrupt does stop them, wherever it lands.
#
# Every run is a separate `bash` process, because errexit and signal traps are what is being tested.
# Container mode drives the real script with a stateful fake `container` on PATH. macOS mode drives
# the real cmd_destroy_macos through a small driver that sources augur and replaces only require_vz,
# with a fake augur-vm. HOME is a temporary directory.
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
source "$HERE/lib.sh"

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export HOME="$work/home" T="$work/t" AUGUR="$REPO/augur"
unset SWIFT_VERSION                        # it is part of the container name
here="$work/current"; mkdir -p "$HOME" "$here" "$work/bin"
AUG="$HOME/.augur"

# ── Fakes ────────────────────────────────────────────────────────────────────
# Shared by both: an existing container/VM is a file in $T/exists. A step "<verb> <name>" fails when
# $T/fail names it, and blocks when $T/block names it. A blocked step announces itself in
# $T/blocked, then waits for a signal, which either kills it ($T/on-int absent) or makes it exit
# with the ordinary status in $T/on-int, like a CLI that handles Ctrl-C itself.
cat > "$work/bin/fake-step" <<'FAKE'
step() {
  printf '%s\n' "$1" >> "$T/log"
  if [[ "$(cat "$T/block" 2>/dev/null)" == "$1" ]]; then
    if [[ -e "$T/on-int" ]]; then trap 'exit "$(cat "$T/on-int")"' INT TERM; fi
    : > "$T/blocked"
    for _ in $(seq 1 100); do [[ -e "$T/release" ]] && break; sleep 0.1; done
  fi
  if [[ "$(cat "$T/fail" 2>/dev/null)" == "$1" ]]; then echo "fake engine: refused $1" >&2; exit 1; fi
}
FAKE
cat > "$work/bin/container" <<'FAKE'
#!/usr/bin/env bash
source "${0%/*}/fake-step"
case "${1:-}" in
  system)  printf 'system %s\n' "${2:-}" >> "$T/log" ;;
  inspect) [[ -e "$T/exists/$2" ]] || exit 1; echo '[{"status":{"state":"running"}}]' ;;
  delete)  step "delete $3"; rm -f "$T/exists/$3" ;;
  network) step "network-$2 $3" ;;
esac
exit 0
FAKE
cat > "$work/bin/fake-augur-vm" <<'FAKE'
#!/usr/bin/env bash
source "${0%/*}/fake-step"
case "${1:-}" in
  list)   echo 'Source Name Disk Size State'
          for f in "$T"/exists/*; do [[ -e "$f" ]] && echo "local ${f##*/} 0 0 $(cat "$f")"; done ;;
  stop)   step "stop $2"; echo stopped > "$T/exists/$2" ;;
  delete) step "delete $2"; rm -f "$T/exists/$2" ;;
esac
exit 0
FAKE
chmod +x "$work/bin/container" "$work/bin/fake-augur-vm"
# $POWEROFF: "" = no gvproxy, so no in-guest shutdown; "hang" = the SSH request never returns;
# "works" = it powers the VM off. macos_guest_poweroff itself is always the real one.
cat > "$work/driver-macos" <<'DRIVER'
AUGUR_SOURCE_ONLY=1 source "$AUGUR"
MACOS_MODE=true
require_vz() { echo require_vz >> "$T/log"; }
if [[ -n "${POWEROFF:-}" ]]; then
  gvproxy_running() { return 0; }
  macos_ssh_port() { echo 1; }
  macos_admin_password_stdin() { :; }
  ssh_macos() {
    echo "poweroff $1" >> "$T/log"
    if [[ "$POWEROFF" == hang ]]; then : > "$T/blocked"; sleep 20; fi
    echo stopped > "$T/exists/$1"; echo AUGUR_POWEROFF_SENT
  }
fi
cmd_destroy_macos "$@"
DRIVER
export PATH="$work/bin:$PATH" AUGUR_VM_BIN="$work/bin/fake-augur-vm"

# ── Helpers ──────────────────────────────────────────────────────────────────
H=0123456789ab
name_of() { if [[ "$mode" == macos ]]; then echo "augur-macos-$1-$H"; else echo "augur-$1-$H-swift-6-0"; fi; }
state_of() {   # the host-side files the teardown of project $1 must remove
  if [[ "$mode" == macos ]]; then
    printf '%s\n' "$AUG/proxy/$1-$H-macos.pid" "$AUG/proxy/$1-$H.gvproxy.pid" \
                  "$AUG/proxy/$1-$H.boot-record" "$AUG/proxy/$1-$H.egress-mode" "$AUG/known_hosts/$(name_of "$1")"
  else
    printf '%s\n' "$AUG/container-state/$(name_of "$1").fingerprint" "$AUG/claude-carryover/$1-$H/history.jsonl" \
                  "$AUG/proxy/$1-$H-container.pid"
  fi
}
setup() {   # setup PROJECT… — these exist, with their host-side state; every control is cleared
  local p f
  rm -rf "$T" "$AUG"; mkdir -p "$T/exists"; : > "$T/log"
  for p in "$@"; do
    echo running > "$T/exists/$(name_of "$p")"
    while IFS= read -r f; do mkdir -p "${f%/*}"; : > "$f"; done < <(state_of "$p")
  done
}
strip() { sed $'s/\033\\[[0-9;]*m//g' "$T/out"; }
cmdline() { if [[ "$mode" == macos ]]; then CMD=(bash "$work/driver-macos"); else CMD=(bash "$AUGUR" destroy); fi; }
run() { cmdline; ( cd "$here" && "${CMD[@]}" "$@" ) > "$T/out" 2>&1 </dev/null; rc=$?; out="$(strip)"; log="$(cat "$T/log")"; }
# run_signal SIGNAL group|parent NAME… — run, wait for the blocked step, then signal the whole
# process group (what Ctrl-C does) or augur's own process only. perl gives it a process group and
# default signal handling, whatever this test inherited.
run_signal() {
  local sig="$1" whom="$2" pid i; shift 2
  cmdline
  ( cd "$here" && exec perl -e '$SIG{INT} = $SIG{TERM} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' "${CMD[@]}" "$@" ) \
    > "$T/out" 2>&1 </dev/null &
  pid=$!
  for i in $(seq 1 100); do [[ -e "$T/blocked" ]] && break; sleep 0.1; done
  [[ -e "$T/blocked" ]] || fail "$mode: the step to interrupt was never reached" "$(cat "$T/out" "$T/log")"
  if [[ "$whom" == group ]]; then kill -"$sig" -- "-$pid"; else kill -"$sig" "$pid"; sleep 0.3; : > "$T/release"; fi
  wait "$pid"; rc=$?; out="$(strip)"; log="$(cat "$T/log")"
}
gone() {
  local p="$1" f left=""
  [[ -e "$T/exists/$(name_of "$p")" ]] && left="$(name_of "$p")"
  while IFS= read -r f; do [[ -e "$f" ]] && left+=" ${f#"$AUG"/}"; done < <(state_of "$p")
  eq "" "$left" "$2: $p and its state are gone"
}
kept() {
  local p="$1" f lost=""
  [[ -e "$T/exists/$(name_of "$p")" ]] || lost="$(name_of "$p")"
  while IFS= read -r f; do [[ -e "$f" ]] || lost+=" ${f#"$AUG"/}"; done < <(state_of "$p")
  eq "" "$lost" "$2: $p and its state are untouched"
}
removed_line() { has "$out" "'$(name_of "$1")' has been removed." "$2: reports $1 as removed"; }
no_removed_line() { hasnt "$out" "'$(name_of "$1")' has been removed." "$2: does not report $1 as removed"; }

for mode in container macos; do
  kind=container; [[ "$mode" == macos ]] && kind="macOS VM"
  A="$(name_of app-a)"; B="$(name_of app-b)"; C="$(name_of app-c)"

  section "Tier 1 — $mode: several names"
  setup app-a app-b app-c
  run "$A" "$B"
  eq 0 "$rc" "$mode, two names: exits 0"
  gone app-a "$mode, two names"; gone app-b "$mode, two names"; kept app-c "$mode, two names"
  removed_line app-a "$mode, two names"; removed_line app-b "$mode, two names"
  if [[ "$mode" == container ]]; then
    has "$log" "network-delete augur-app-a-$H-net" "$mode, two names: deletes the first one's egress network"
    has "$log" "network-delete augur-app-b-$H-net" "$mode, two names: deletes the second one's egress network"
    hasnt "$log" "app-c" "$mode, two names: no engine call names the third project"
  else
    eq 1 "$(grep -c require_vz <<<"$log")" "$mode, two names: the host check runs once"
  fi
  hasnt "$log" "current" "$mode, two names: no engine call names the current directory's project"

  setup app-a app-b
  run "$A" "$B" "$A"
  eq 0 "$rc" "$mode, a name given twice: exits 0"
  eq 1 "$(grep -c "^delete $A\$" <<<"$log")" "$mode, a name given twice: deleted once"
  hasnt "$out" "No $([[ "$mode" == macos ]] && echo VM || echo container) found" "$mode, a name given twice: not looked for again"
  gone app-b "$mode, a name given twice"

  setup app-b
  run "$A" "$B"
  eq 0 "$rc" "$mode, one name absent: exits 0"
  has "$out" "found with the name $A." "$mode, one name absent: the notice is about the name"
  hasnt "$out" "this directory" "$mode, one name absent: the notice does not mention this directory"
  gone app-b "$mode, one name absent"

  setup
  run
  eq 0 "$rc" "$mode, no name, nothing there: exits 0"
  has "$out" "found for this directory (augur-" "$mode, no name, nothing there: the notice is about this directory"

  section "Tier 1 — $mode: every name is checked before anything runs"
  setup app-a app-b
  run "$A" bad-one "$B" "../x" ""
  eq 1 "$rc" "$mode, invalid among valid: exits 1"
  for bad in bad-one ../x ""; do
    has "$out" "'$bad' is not an augur-managed $kind name." "$mode, invalid among valid: reports '$bad'"
  done
  hasnt "$out" "'$A' is not" "$mode, invalid among valid: does not report a valid name"
  eq "" "$log" "$mode, invalid among valid: no engine call at all"
  kept app-a "$mode, invalid among valid"; kept app-b "$mode, invalid among valid"

  run ""
  eq 1 "$rc" "$mode, empty name: exits 1"
  has "$out" "'' is not an augur-managed $kind name." "$mode, empty name: says why"
  eq "" "$log" "$mode, empty name: nothing is run"

  mode_saved="$mode"; [[ "$mode" == macos ]] && mode=container || mode=macos
  other_kind_name="$(name_of app-a)"; mode="$mode_saved"
  run "$A" "$other_kind_name"
  eq 1 "$rc" "$mode, a name of the other kind: refused"
  kept app-a "$mode, a name of the other kind"

  section "Tier 1 — $mode: a failed delete"
  setup app-a app-b app-c
  echo "delete $B" > "$T/fail"
  run "$A" "$B" "$C"
  eq 1 "$rc" "$mode, middle one fails: exits 1"
  gone app-a "$mode, middle one fails"; gone app-c "$mode, middle one fails"
  no_removed_line app-b "$mode, middle one fails"
  removed_line app-c "$mode, middle one fails"
  has "$out" "'$B' was not removed" "$mode, middle one fails: says so"
  has "$out" "fake engine: refused delete $B" "$mode, middle one fails: shows the engine's own message"
  eq "Destroy did not complete for: $B" "$(grep -o 'Destroy did not complete for: .*' <<<"$out")" "$mode, middle one fails: the summary names only that one"
  kept app-b "$mode, middle one fails"

  setup app-b
  echo "delete $B" > "$T/fail"
  run "$B"
  eq 1 "$rc" "$mode, a single name fails: exits 1"
  no_removed_line app-b "$mode, a single name fails"

  # The current directory's own container/VM, with no name on the command line.
  setup
  if [[ "$mode" == macos ]]; then own="$(cd "$here" && AUGUR_SOURCE_ONLY=1 bash -c 'source "$AUGUR"; macos_project_vm')"
  else own="$(cd "$here" && AUGUR_SOURCE_ONLY=1 bash -c 'source "$AUGUR"; SWIFT_IMAGE_TAG=latest; make_container_name')"; fi
  echo running > "$T/exists/$own"
  echo "delete $own" > "$T/fail"
  run
  eq 1 "$rc" "$mode, no name, delete fails: exits 1"
  hasnt "$out" "has been removed" "$mode, no name, delete fails: no success line"
  has "$out" "Destroy did not complete for: this directory's $kind" "$mode, no name, delete fails: the summary says which"
  rm -f "$T/fail"
  run
  eq 0 "$rc" "$mode, no name: exits 0"
  has "$out" "'$own' has been removed." "$mode, no name: removes this directory's"

  section "Tier 1 — $mode: an interrupt stops the loop"
  # interrupted LABEL STATUS — the common assertions: A in progress, B and C not reached.
  interrupted() {
    eq "$2" "$rc" "$mode, $1: exits $2"
    has "$out" "Not processed: $B $C" "$mode, $1: names what was not processed"
    kept app-b "$mode, $1"; kept app-c "$mode, $1"
  }
  setup app-a app-b app-c; echo "delete $A" > "$T/block"
  run_signal INT group "$A" "$B" "$C"
  interrupted "Ctrl-C kills the delete" 130
  no_removed_line app-a "$mode, Ctrl-C kills the delete"
  has "$out" "Interrupted while removing $A" "$mode, Ctrl-C kills the delete: names the one in progress"

  for st in 0 1; do
    setup app-a app-b app-c; echo "delete $A" > "$T/block"; echo "$st" > "$T/on-int"
    run_signal INT group "$A" "$B" "$C"
    interrupted "the delete handles Ctrl-C and exits $st" 130
  done

  # A step whose failure is ignored: the network removal, or `augur-vm stop` ahead of the delete.
  if [[ "$mode" == macos ]]; then ignored="stop $A"; else ignored="network-delete augur-app-a-$H-net"; fi
  setup app-a app-b app-c; echo "$ignored" > "$T/block"; echo 0 > "$T/on-int"
  run_signal INT group "$A" "$B" "$C"
  interrupted "Ctrl-C in a step whose status is ignored" 130
  [[ "$mode" == macos ]] && hasnt "$log" "delete $A" "$mode, Ctrl-C in a step whose status is ignored: the VM is not deleted either"

  setup app-a app-b app-c; echo "delete $A" > "$T/block"
  run_signal TERM group "$A" "$B" "$C"
  interrupted "SIGTERM to the group" 143

  # The signal reaches augur's main process only: the target in progress finishes, the next never starts.
  setup app-a app-b app-c; echo "delete $A" > "$T/block"
  run_signal INT parent "$A" "$B" "$C"
  interrupted "SIGINT to the main process only" 130
  gone app-a "$mode, SIGINT to the main process only"

  # The delete itself went through but the interrupt came before the rest of the teardown: what is left
  # is cleaned by running destroy again with the same name, although the container/VM is gone.
  setup app-a app-b app-c; echo "delete $A" > "$T/block"; echo 0 > "$T/on-int"
  run_signal INT group "$A" "$B" "$C"
  [[ -n "$(state_of app-a | while IFS= read -r f; do [[ -e "$f" ]] && echo "$f"; done)" ]] \
    && ok "$mode, interrupt past the delete: leaves state behind (control)" || fail "$mode, interrupt past the delete: nothing left to clean, the re-run proves nothing"
  rm -rf "$T/exists/$A" "$T/block"
  run "$A"
  eq 0 "$rc" "$mode, re-run after an interrupt past the delete: exits 0"
  while IFS= read -r f; do
    # The pinned host key stays: `up --macos` drops it when it makes a new clone.
    [[ "$f" == */known_hosts/* ]] && continue
    [[ ! -e "$f" ]] && ok "$mode, re-run after an interrupt past the delete: removed ${f#"$AUG"/}" || fail "$mode, re-run after an interrupt past the delete: ${f#"$AUG"/} still there"
  done < <(state_of app-a)

  # After an earlier failure, the interrupt's report still names the failed one.
  setup app-a app-b app-c; echo "delete $A" > "$T/fail"; echo "delete $B" > "$T/block"
  run_signal INT group "$A" "$B" "$C"
  eq 130 "$rc" "$mode, a failure, then Ctrl-C: exits 130"
  has "$out" "Destroy did not complete for: $A" "$mode, a failure, then Ctrl-C: still names the failed one"
  has "$out" "Not processed: $C" "$mode, a failure, then Ctrl-C: names the one not reached"
  kept app-c "$mode, a failure, then Ctrl-C"
done

section "Tier 1 — macos: the VM is deleted, but a leftover file cannot be"
# A directory in the file's place is what `rm -f` refuses, on any host and as any user.
for leftover in "boot record:$AUG/proxy/app-a-$H.boot-record" "pinned SSH host key:$AUG/known_hosts/$A"; do
  what="${leftover%%:*}"; f="${leftover#*:}"
  setup app-a app-b; rm -f "$f"; mkdir -p "$f"
  run "$A" "$B"
  eq 1 "$rc" "macos, $what not removable: exits 1"
  has "$out" "'$A' was removed, but its $what was not." "macos, $what not removable: says what is left"
  hasnt "$out" "'$A' was not removed" "macos, $what not removable: does not claim the VM is still there"
  no_removed_line app-a "macos, $what not removable"
  has "$out" "Destroy did not complete for: $A" "macos, $what not removable: named in the summary"
  gone app-b "macos, $what not removable"
done

section "Tier 1 — macos: an interrupt around the in-guest shutdown"
export POWEROFF=hang
setup app-a app-b app-c
run_signal INT group "$A" "$B" "$C"
interrupted "Ctrl-C during the in-guest shutdown" 130
hasnt "$log" "delete" "macos, Ctrl-C during the in-guest shutdown: nothing is deleted"

# macos_guest_poweroff clears INT/TERM traps when it returns; the ones that stop the target must be back.
export POWEROFF=works
setup app-a app-b app-c; echo "stop $A" > "$T/block"; echo 0 > "$T/on-int"
run_signal INT group "$A" "$B" "$C"
has "$log" "poweroff $A" "macos, Ctrl-C after a completed in-guest shutdown: the shutdown ran (control)"
interrupted "Ctrl-C after a completed in-guest shutdown" 130
hasnt "$log" "delete" "macos, Ctrl-C after a completed in-guest shutdown: nothing is deleted"
unset POWEROFF

section "Tier 1 — a target that a signal ended, with no signal seen by the loop itself"
out="$( AUGUR_SOURCE_ONLY=1 bash -c 'source "$AUGUR"; t() { echo "ran $CONTAINER_NAME"; exit 130; }; destroy_each container t "$@"' _ \
        "augur-x-$H-swift-1" "augur-y-$H-swift-1" 2>&1 )"; rc=$?
eq 130 "$rc" "status 130 from a target: the loop exits 130"
hasnt "$out" "ran augur-y-" "status 130 from a target: the next one is not started"

finish
