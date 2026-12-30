#!/usr/bin/env bash
# Tier 1 — gvproxy socket lifecycle (runs anywhere; no container/VM host needed).
# Guards against a guest that boots with no NIC: a gvproxy start path that unlinked its vfkit
# socket BEFORE the already-running check would, on the reuse path, delete the socket path of a
# LIVE gvproxy and return 0 as if it had adopted it. The `vm run --net-vfkit=<that path>` that
# follows would then have nothing to attach to — and since an unlink does not tear down existing
# datagram connections, gvproxy stays up and reports nothing, so the symptom is a NIC-less guest
# instead of a clean error.
#
#   start_gvproxy            reached by `augur up --macos` when the VM is stopped but gvproxy is
#                            still alive (a `vm stop` issued outside augur, or a boot that died
#                            after gvproxy came up); cmd_up_macos returns early otherwise.
#   start_provision_gvproxy  reached by `augur build --macos` / `augur update --macos` via
#                            run_base_provisioning, which stops the NAT session and then hands
#                            `vm run --net-vfkit` the same socket path.
#
# The `rm -f` itself must STAY on both paths: each function ends in a `[[ -S "$sock" ]]` wait that
# a stale socket file left by a crashed gvproxy satisfies instantly. It just has to run only on
# the path that actually starts a new gvproxy. Both directions are asserted for both functions
# below, so neither moving an unlink above the check nor deleting one outright can pass.
#
# The recorded argv also pins the flags that keep guest UDP inside gvproxy.
# A gvproxy that never creates its socket is covered too: the error shows its cause, and `up`
# leaves nothing running.
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
source "$HERE/lib.sh"
AUGUR="$REPO/augur"

# Pull the real start functions out of augur without running its dispatch tail (AUGUR_SOURCE_ONLY
# seam), so this can never drift from the shipped code.
AUGUR_SOURCE_ONLY=1 source "$AUGUR"
set +e                                    # augur enables `set -e`; restore lib.sh assert-and-continue
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
AUGUR_PROXY_DIR="$TMPD"                    # keep the test off the real ~/.augur/proxy

# ── gvproxy that never creates its socket ─────────────────────────────────────────────────────────
# An augur-gvproxy older than this augur stays installed when the new one could not be built. It
# rejects a flag it does not know: one line naming it, a long usage text, exit 2. The operator must
# see that line and the remedy, and nothing that `up` started may stay behind.
cat > "$TMPD/old-gvproxy" <<'SHIM'
#!/usr/bin/env bash
{
  echo "flag provided but not defined: -local-ntp"
  printf 'Usage of \033[2Jaugur-gvproxy:\n'
  printf 'x%.0s' {1..2000}; echo
  for i in {1..60}; do echo "  -flag$i string"; done
} >&2
exit 2
SHIM
chmod +x "$TMPD/old-gvproxy"

# check_start_failure LABEL START_FN LOG — sets $out.
check_start_failure() {
  local label="$1" start_fn="$2" log="$3" rc
  section "Tier 1 — ${label}: a gvproxy that rejects a flag is reported with its cause"
  out="$(set -e; AUGUR_GVPROXY_BIN="$TMPD/old-gvproxy"; "$start_fn" 2>&1)"; rc=$?
  eq 1 "$rc" "${label}: exits 1"
  has "$out" "did not create its socket in time" "${label}: says what went wrong"
  has "$out" "$log" "${label}: names the log"
  has "$out" "| flag provided but not defined: -local-ntp" "${label}: shows gvproxy's own error"
  has "$out" "bash install" "${label}: says to re-run the install"
  has "$out" "with Go installed" "${label}: …with Go installed"
  hasnt "$out" "-flag10 " "${label}: the usage text is cut after a few lines"
  hasnt "$out" "$(printf 'x%.0s' {1..400})" "${label}: a long line is cut"
  hasnt "$out" $'\e[2J' "${label}: no raw control sequence from the log reaches the terminal"
  has "$(cat "$log" 2>/dev/null)" "flag provided but not defined" "${label}: the log it names is still there"
}

sleep 300 & proxy_pid=$!; disown            # stand-in for the proxy `up` started just before
echo "$proxy_pid" > "$(proxy_pidfile)"; : > "$(binsha_file "$(proxy_pidfile)")"
check_start_failure "start_gvproxy" start_gvproxy "$(gvproxy_log)"
left=""
for f in "$(gvproxy_pidfile)" "$(proxy_pidfile)"; do
  for g in "$f" "$(binsha_file "$f")"; do [[ -e "$g" ]] && left+="$g "; done
done
eq "" "$left" "start_gvproxy: no pidfile or launch record of gvproxy or the proxy stays behind"
tries=20; while ((tries-- > 0)) && kill -0 "$proxy_pid" 2>/dev/null; do sleep 0.1; done
if kill -0 "$proxy_pid" 2>/dev/null; then
  fail "start_gvproxy: the proxy is left running"; kill "$proxy_pid" 2>/dev/null
else
  ok "start_gvproxy: the proxy is stopped"
fi
# setup-token's EXIT trap stops both once more.
again="$(set -e; stop_gvproxy 2>&1; stop_proxy 2>&1)"; rc=$?
eq "0:" "$rc:$again" "start_gvproxy: stopping both a second time is silent and succeeds"

check_start_failure "start_provision_gvproxy" start_provision_gvproxy "$(provision_gvproxy_log)"
rm -f "$(provision_gvproxy_pidfile)" "$(binsha_file "$(provision_gvproxy_pidfile)")"

# Fake gvproxy: records the argv it was launched with. It never binds a real unixgram socket.
LAUNCHED="$TMPD/launched"
cat > "$TMPD/augur-gvproxy" <<SHIM
#!/usr/bin/env bash
echo "\$*" >> "$LAUNCHED"
SHIM
chmod +x "$TMPD/augur-gvproxy"

# Stubs go in AFTER the source: bash resolves function calls at call time, so these win over the
# definitions in augur. One $ALIVE flag drives both running-checks — only one start function is
# under test at a time.
resolve_gvproxy() { echo "$TMPD/augur-gvproxy"; }
ALIVE=true                                 # `true`/`false` are commands, so $ALIVE is the check
gvproxy_running()           { $ALIVE; }
provision_gvproxy_running() { $ALIVE; }

# check_unlink_order LABEL START_FN SOCK PIDFILE
# Both start paths have the same shape (the provisioning one's own header says "Mirrors
# start_gvproxy") and the same -S wait, so both get the same two-direction proof.
#
# The fake gvproxy never binds a socket, so on the start path that -S wait times out and the
# function ends in `exit 1` — hence the subshell, which contains the exit while still letting the
# filesystem effect under test (the unlink) be observed out here.
check_unlink_order() {
  local label="$1" start_fn="$2" sock="$3" pidfile="$4" rc

  section "Tier 1 — ${label}: reusing a live gvproxy must not unlink its socket"
  : > "$LAUNCHED"
  : > "$sock"                              # stand-in for the live gvproxy's bound socket path
  echo 4242 > "$pidfile"                   # ...and its pidfile
  # ...launched from the installed binary: start_gvproxy reuses only a fresh gvproxy (one whose
  # launch record matches the binary) and replaces any other — see tests/43 for that path.
  file_sha256 "$TMPD/augur-gvproxy" > "$(binsha_file "$pidfile")"
  ALIVE=true
  ( "$start_fn" ) >/dev/null 2>&1; rc=$?

  eq 0 "$rc" "${label}: returns 0 when gvproxy is already running"
  if [[ -e "$sock" ]]; then
    ok "${label}: the live gvproxy's socket survives (--net-vfkit still has something to attach to)"
  else
    fail "${label}: unlinked a LIVE gvproxy's socket" "the rm -f ran before the already-running early return"
  fi
  eq "" "$(cat "$LAUNCHED")" "${label}: no second gvproxy is launched onto the same socket"
  eq 4242 "$(cat "$pidfile")" "${label}: the live gvproxy's pidfile is left untouched"

  section "Tier 1 — ${label}: a stale socket from a crashed gvproxy is still cleared"
  rm -f "$pidfile"                         # no live gvproxy...
  : > "$LAUNCHED"
  : > "$sock"                              # ...but its socket file is still lying around
  ALIVE=false
  ( "$start_fn" ) >/dev/null 2>&1

  if [[ -e "$sock" ]]; then
    fail "${label}: the stale socket file was not removed" "the -S startup wait would pass instantly against it"
  else
    ok "${label}: the stale socket file is removed on the path that starts a new gvproxy"
  fi
  has "$(cat "$LAUNCHED")" "--listen-vfkit" "${label}: a new gvproxy is launched when none is running"
}

# `up --macos` datapath.
check_unlink_order "start_gvproxy" start_gvproxy \
  "$(gvproxy_socket)" "$(gvproxy_pidfile)"
has " $(cat "$LAUNCHED") " " --deny-direct " "start_gvproxy: guest UDP and ICMP have no way out (--deny-direct)"
has " $(cat "$LAUNCHED") " " --local-ntp " "start_gvproxy: gvproxy answers the guest's NTP itself (--local-ntp), alongside --deny-direct"
# `build --macos` / `update --macos` provisioning datapath.
check_unlink_order "start_provision_gvproxy" start_provision_gvproxy \
  "$(provision_gvproxy_socket)" "$(provision_gvproxy_pidfile)"
has " $(cat "$LAUNCHED") " " --deny-direct " "start_provision_gvproxy: guest UDP and ICMP have no way out (--deny-direct)"

finish
