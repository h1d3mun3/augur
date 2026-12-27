#!/usr/bin/env bash
# Tier 1 (offline) — `augur destroy <name>` / `augur destroy --macos <name>`. No runtime needed.
# A name shown by `augur list` must be removable from ANY directory, with the same per-project
# cleanup `destroy` does for the current directory. That works because every piece of per-project
# host state is keyed on the slug + path hash embedded in the name, so the name is parsed back
# into those two. Drives the real cmd_destroy via a shimmed `container`, and the real
# adopt_target_name / macos_project_vm by sourcing augur.
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
source "$HERE/lib.sh"
section "Tier 1 — augur destroy <name> (shimmed container, no runtime)"

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export HOME="$work/home";        mkdir -p "$HOME"
other="$work/elsewhere";         mkdir -p "$other"
export AUGUR_TEST_SHIMLOG="$work/shim"
export PATH="$HERE/shims:$PATH"
AUGUR="$REPO/augur"

# A name for a project that is NOT the current directory. The slug deliberately contains
# "-swift-" and hyphens, to prove the parse anchors on the hash rather than the first match.
slug="my-swift-app"; hash="0123456789ab"
cname="augur-${slug}-${hash}-swift-6-0"

mkdir -p "$HOME/.augur/container-state" "$HOME/.augur/claude-carryover/${slug}-${hash}"
touch "$HOME/.augur/container-state/${cname}.fingerprint"
touch "$HOME/.augur/claude-carryover/${slug}-${hash}/history.jsonl"

# ── Scenario 1: destroy <name> from an unrelated directory ─────────────────────
rm -f "$AUGUR_TEST_SHIMLOG.trace"
export AUGUR_TEST_CONTAINER_RUNNING=1
( cd "$other" && bash "$AUGUR" destroy "$cname" ) >/dev/null 2>&1; rc=$?
trace="$(cat "$AUGUR_TEST_SHIMLOG.trace" 2>/dev/null)"
eq  "0" "$rc"                                              "destroy <name>: exits 0"
has "$trace" "delete --force ${cname}"                     "destroy <name>: force-removes THAT container, not this directory's"
has "$trace" "network delete augur-${slug}-${hash}-net"    "destroy <name>: deletes the named project's egress network"
[[ ! -e "$HOME/.augur/container-state/${cname}.fingerprint" ]] \
  && ok "destroy <name>: drops the named container's reconcile fingerprint" \
  || fail "destroy <name>: fingerprint still present"
[[ ! -e "$HOME/.augur/claude-carryover/${slug}-${hash}" ]] \
  && ok "destroy <name>: drops the named project's carried-over history" \
  || fail "destroy <name>: carry-over history still present"
other_slug="$(basename "$other")"
hasnt "$trace" "augur-${other_slug}-" "destroy <name>: never touches a name derived from the current directory"

# ── Scenario 2: a name outside augur's naming scheme is refused ────────────────
# The `../` cases matter most: the parsed slug and the name become path components under
# ~/.augur (fingerprint, history dir, proxy pidfile), so they must never escape it.
for bad in "postgres" "augur-nohash-swift-latest" "augur-app-ZZZZZZZZZZZZ-swift-latest" "augur-macos-app-0123456789ab" \
           "augur-../../outside-0123456789ab-swift-latest" "augur-app-0123456789ab-swift-../x" "augur-a/b-0123456789ab-swift-latest"; do
  rm -f "$AUGUR_TEST_SHIMLOG.trace"
  out="$( cd "$other" && bash "$AUGUR" destroy "$bad" 2>&1 )"; rc=$?
  trace="$(cat "$AUGUR_TEST_SHIMLOG.trace" 2>/dev/null)"
  eq    "1" "$rc"                    "destroy '$bad': refused with exit 1"
  has   "$out" "not an augur-managed" "destroy '$bad': says why"
  hasnt "$trace" "delete"            "destroy '$bad': removes nothing"
done

# ── Scenario 3: a valid name plus an invalid one ───────────────────────────────
rm -f "$AUGUR_TEST_SHIMLOG.trace"
( cd "$other" && bash "$AUGUR" destroy "$cname" extra ) >/dev/null 2>&1; rc=$?
eq "1" "$rc" "destroy <name> <invalid>: refused with exit 1"
hasnt "$(cat "$AUGUR_TEST_SHIMLOG.trace" 2>/dev/null)" "delete" "destroy <name> <invalid>: removes nothing"

# ── Scenario 4: a name that no longer exists → notice, exit 0, state still cleaned ──
rm -f "$AUGUR_TEST_SHIMLOG.trace"
export AUGUR_TEST_CONTAINER_RUNNING=0
out="$( cd "$other" && bash "$AUGUR" destroy "$cname" 2>&1 )"; rc=$?
eq  "0" "$rc"                    "destroy <name> (absent): exits 0"
has "$out" "No container found"  "destroy <name> (absent): reports it"
hasnt "$(cat "$AUGUR_TEST_SHIMLOG.trace" 2>/dev/null)" "delete --force" "destroy <name> (absent): nothing to force-remove"

# ── Scenario 5: no argument still means "this directory" ───────────────────────
rm -f "$AUGUR_TEST_SHIMLOG.trace"
export AUGUR_TEST_CONTAINER_RUNNING=1
( cd "$other" && bash "$AUGUR" destroy ) >/dev/null 2>&1; rc=$?
trace="$(cat "$AUGUR_TEST_SHIMLOG.trace" 2>/dev/null)"
eq  "0" "$rc"                                   "destroy (no name): still exits 0"
has "$trace" "delete --force augur-${other_slug}-" "destroy (no name): still targets the current directory"

# ── macOS VM names: parse + round trip, via the real functions ─────────────────
section "Tier 1 — adopt_target_name / macos_project_vm round trip"
AUGUR_SOURCE_ONLY=1 source "$AUGUR"
set +e                                    # augur enables `set -e`; restore lib.sh assert-and-continue

vm="augur-macos-${slug}-${hash}"
adopt_target_name macos "$vm" >/dev/null 2>&1
eq "$slug" "$TARGET_SLUG" "macOS name: slug parsed (hyphens and '-swift-' kept)"
eq "$hash" "$TARGET_HASH" "macOS name: hash parsed"
MACOS_MODE=true
eq "$vm" "$(macos_project_vm)" "macOS name: macos_project_vm round-trips to the same VM name"
eq "${slug}-${hash}-macos.pid" "$(basename "$(proxy_pidfile)")" "macOS name: proxy pidfile keyed on the parsed slug+hash"

TARGET_SLUG=""; TARGET_HASH=""
adopt_target_name container "$cname" >/dev/null 2>&1
eq "$slug"  "$TARGET_SLUG"    "container name: slug parsed"
eq "$hash"  "$TARGET_HASH"    "container name: hash parsed"
eq "$cname" "$CONTAINER_NAME" "container name: CONTAINER_NAME set to the given name"
eq "augur-${slug}-${hash}-net" "$(egress_network_name)" "container name: egress network recomputed from the parsed slug+hash"

TARGET_SLUG=""; TARGET_HASH=""
adopt_target_name macos "augur-${slug}-${hash}-swift-latest" >/dev/null 2>&1; rc=$?
eq "1" "$rc" "a container name is not accepted as a macOS VM name"
adopt_target_name macos "augur-macos-../../x-${hash}" >/dev/null 2>&1; rc=$?
eq "1" "$rc" "a macOS name with a path traversal is refused"
eq "" "$TARGET_SLUG" "a refused name leaves no target slug behind"

# ── cmd_destroy_macos <name>: the whole named teardown, with a recording augur-vm ──
# Real stop_gvproxy / stop_proxy / vm_known_hosts_file run against files in the sandbox, so the
# assertions are on what actually got removed. The VM CLI is a recorder (nothing is ever cloned,
# booted or deleted for real; AUGUR_VM_BIN-style boot-proofing is the recorder itself).
section "Tier 1 — destroy --macos <name> cleans the NAMED VM's state"
TARGET_SLUG=""; TARGET_HASH=""; CONTAINER_NAME=""
MACOS_MODE=true
WORKSPACE_DIR="$other"                     # the current directory is NOT the target
mkdir -p "$AUGUR_PROXY_DIR" "$AUGUR_DIR/known_hosts"
vmlog="$work/vmcli"; : > "$vmlog"
vm_cli_rec() { printf '%s\n' "$*" >> "$vmlog"; return 0; }
VM_CLI=vm_cli_rec
require_vz() { :; }
macos_vm_exists() { [[ "$1" == "$vm" ]]; }

mk() { : > "$1"; }
target_files=(
  "$AUGUR_PROXY_DIR/${slug}-${hash}-macos.pid"
  "$AUGUR_PROXY_DIR/${slug}-${hash}.gvproxy.pid"
  "$AUGUR_PROXY_DIR/${slug:0:24}-${hash}.vfkit.sock"
  "$AUGUR_DIR/known_hosts/${vm}"
)
# A different project's state sits next to it and must survive.
here_slug="$(basename "$other")"
here_files=(
  "$AUGUR_PROXY_DIR/${here_slug}-ffffffffffff-macos.pid"
  "$AUGUR_DIR/known_hosts/augur-macos-${here_slug}-ffffffffffff"
)
for f in "${target_files[@]}" "${here_files[@]}"; do mk "$f"; done

( cmd_destroy_macos "$vm" ) >/dev/null 2>&1; rc=$?
eq "0" "$rc" "destroy --macos <name>: exits 0"
has "$(cat "$vmlog")" "stop ${vm}"   "destroy --macos <name>: stops THAT VM"
has "$(cat "$vmlog")" "delete ${vm}" "destroy --macos <name>: deletes THAT VM"
hasnt "$(cat "$vmlog")" "$here_slug" "destroy --macos <name>: never names the current directory's VM"
for f in "${target_files[@]}"; do
  [[ ! -e "$f" ]] && ok "destroy --macos <name>: removed ${f#"$AUGUR_DIR"/}" \
                  || fail "destroy --macos <name>: ${f#"$AUGUR_DIR"/} still present"
done
for f in "${here_files[@]}"; do
  [[ -e "$f" ]] && ok "destroy --macos <name>: left the other project's ${f#"$AUGUR_DIR"/}" \
                || fail "destroy --macos <name>: wrongly removed ${f#"$AUGUR_DIR"/}"
done

: > "$vmlog"
( cmd_destroy_macos "augur-macos-../../x-${hash}" ) >/dev/null 2>&1; rc=$?
eq "1" "$rc" "destroy --macos <bad name>: refused with exit 1"
eq "" "$(cat "$vmlog")" "destroy --macos <bad name>: no augur-vm call at all"

# ── destroy --macos <name> of a RUNNING VM: the in-guest shutdown goes to THAT VM's forward ──
# The current directory's own forward port (AUGUR_SSH_FWD_PORT, derived from the cwd) belongs to
# another project's VM, which must never receive the shutdown. The port must come from the named
# VM's running gvproxy. `ssh` is a PATH shim that records its argv and "powers the VM off".
section "Tier 1 — destroy --macos <name> of a running VM SSHes to that VM's own forward"
shimbin="$work/bin"; mkdir -p "$shimbin"
sshlog="$work/ssh.argv"; offflag="$work/vm-off"
cat > "$shimbin/ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$sshlog"
: > "$offflag"
exit 0
EOF
chmod +x "$shimbin/ssh"
PATH="$shimbin:$PATH"
running_rec() {   # augur-vm stand-in: the VM is listed running until ssh "powers it off" or stop runs
    printf '%s\n' "$*" >> "$vmlog"
    case "$1" in
        list) printf 'NAME VM STATE\n- %s %s\n' "$vm" "$([[ -e "$offflag" ]] && echo stopped || echo running)" ;;
        stop) : > "$offflag" ;;
    esac
    return 0
}
VM_CLI=running_rec
mkdir -p "$AUGUR_DIR/vms/$vm"; printf 'admin' > "$AUGUR_DIR/vms/$vm/admin-password"
printf 'sleep 60\n' > "$work/fake-gvproxy"
gv_pids=()
fake_target_gvproxy() {   # fake_target_gvproxy [--ssh-port N]: the named VM's live gvproxy
    bash "$work/fake-gvproxy" --listen-vfkit "unixgram://$AUGUR_PROXY_DIR/${slug}-${hash}.vfkit.sock" "$@" >/dev/null 2>&1 &
    gv_pids+=("$!"); echo "$!" > "$AUGUR_PROXY_DIR/${slug}-${hash}.gvproxy.pid"
}

TARGET_SLUG=""; TARGET_HASH=""; CONTAINER_NAME=""
AUGUR_SSH_FWD_PORT=20111                   # the current directory's forward port
: > "$vmlog"; : > "$sshlog"; rm -f "$offflag"
fake_target_gvproxy --ssh-port 20777
( cmd_destroy_macos "$vm" ) >/dev/null 2>&1; rc=$?
eq "0" "$rc" "running VM: destroy --macos <name> exits 0"
has   "$(cat "$sshlog")" "-p 20777" "running VM: the in-guest shutdown uses the named VM's forward (20777)"
hasnt "$(cat "$sshlog")" "20111"    "running VM: never the current directory's forward port (20111)"
has   "$(cat "$sshlog")" "shutdown -h now" "running VM: the SSH call is the in-guest shutdown"
has   "$(cat "$vmlog")" "delete ${vm}" "running VM: then deletes THAT VM"

# A live gvproxy whose forward port cannot be read back: no SSH at all, straight to augur-vm stop.
TARGET_SLUG=""; TARGET_HASH=""; CONTAINER_NAME=""
: > "$vmlog"; : > "$sshlog"; rm -f "$offflag"
fake_target_gvproxy
out="$( cmd_destroy_macos "$vm" 2>&1 )"; rc=$?
eq "0" "$rc" "unreadable forward port: destroy --macos <name> exits 0"
eq "" "$(cat "$sshlog")" "unreadable forward port: no SSH call at all (never a guessed port)"
has "$out" "without an in-guest shutdown" "unreadable forward port: says the shutdown is skipped"
has "$(cat "$vmlog")" "stop ${vm}"   "unreadable forward port: falls through to augur-vm stop"
has "$(cat "$vmlog")" "delete ${vm}" "unreadable forward port: and deletes THAT VM"

# A live pid with --ssh-port whose socket path is another VM's: same refusal, no SSH.
TARGET_SLUG=""; TARGET_HASH=""; CONTAINER_NAME=""
: > "$vmlog"; : > "$sshlog"; rm -f "$offflag"
bash "$work/fake-gvproxy" --listen-vfkit "unixgram://$AUGUR_PROXY_DIR/other-ffffffffffff.vfkit.sock" --ssh-port 20888 >/dev/null 2>&1 &
gv_pids+=("$!"); echo "$!" > "$AUGUR_PROXY_DIR/${slug}-${hash}.gvproxy.pid"
out="$( cmd_destroy_macos "$vm" 2>&1 )"; rc=$?
eq "0" "$rc" "foreign socket path: destroy --macos <name> exits 0"
eq "" "$(cat "$sshlog")" "foreign socket path: no SSH call (the reused pid's port is never trusted)"
has "$(cat "$vmlog")" "stop ${vm}" "foreign socket path: falls through to augur-vm stop"
for p in "${gv_pids[@]}"; do kill "$p" 2>/dev/null; done

finish
