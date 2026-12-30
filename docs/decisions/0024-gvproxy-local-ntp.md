# ADR-0024 — gvproxy answers the macOS guest's NTP itself, from the host's clock

- **Status:** Accepted. Amends [`0015`](./0015-guest-clock-from-host.md): its account of where the
  guest's wrong clock comes from, and its reliance on the ssh correction alone. 0015's refusal to
  open a UDP path out of the guest stands unchanged.
- **Date:** 2026-12-30.
- **Applies to:** macOS VM mode with egress filtering on (the default).

## Decision

**augur starts the project VM's gvproxy with `--local-ntp`.** gvproxy then answers NTP on the
gateway address itself, from the host's clock, and its DNS server answers `time.apple.com`,
`time.asia.apple.com` and `time.euro.apple.com` with the gateway's address. The guest's own time
service, `timed`, gets the reference it needs to repair itself. Nothing is forwarded.

`sync_macos_guest_clock` (0015) stays, at the same call sites. It is the correction that does not
wait for `timed`: `up`, `claude` and `shell` need the clock right at that moment.

## Root cause

0015 treated the wrong clock as a constant inherited from the base VM's saved state. It is not. The
guest's `timed` re-applies a wrong calibration of its own. From the guest's `timed` log and the
measurements below:

1. A clone's first boot has a new host UUID, so `timed` drops its cached calibration ("Host UUID has
   changed. Cache Invalid").
2. It gets no answer over NTP. The time servers' names are not on the allowlist, and gvproxy gives
   guest UDP no way out in any case.
3. It falls back to "FilesystemTimestamp", the last time recorded in the base VM's filesystem, and
   derives an offset from that.
4. It re-applies that same offset at later boots and when the host wakes from sleep.

augur's `date` over ssh fixes the clock but not `timed`'s calibration, so the correction did not
last. `destroy` and a new clone repeat the sequence from step 1.

So **offset = (last write to the base VM) − (first `up` of that clone)**. It is constant for one
clone and different for each.

| Clone | Base VM last updated (JST) | First boot (JST) | Expected | Measured |
|---|---|---|---|---|
| augur project | 12-24 21:34:49 | 12-27 14:41:31 | -234,402 s | -234,402.85 s in `timed`'s log; -234,400 / -234,401 s at boot; -234,402 s after a 130 s host sleep |
| another project | from file dates | from file dates | about -336,900 s, predicted before measuring | -336,912 s, reported by the next `up` |
| fresh test clone | 12-24 21:34:49 | 12-30 19:16:49 | -510,120 s | -510,120.8 s in `timed`'s log |

Host sleep has two cases, both measured without local NTP:

- **Automatic time on** (the default): the clock jumps back by the whole offset.
- **Automatic time off:** no jump, but the clock loses the length of the sleep (a 229 s sleep took
  it from -5 s to -235 s).

### Before and after

| | Without local NTP | With `--local-ntp` |
|---|---|---|
| augur project's existing clone, `up` | "Guest clock is -2344xx s off" at every boot | no correction needed |
| same clone, after a host sleep | -234,402 s (130 s sleep) | 0 s at the first sample (108 s sleep) |
| offset `timed` re-applies in that clone | -234,402,849,823,356 ns | -25,273 ns |
| a clone's first boot | keeps the FilesystemTimestamp offset (the clones above) | -510,120.8 s applied, then "Received time ... from NTP" 5 s later and -438,690 ns (0.4 ms) |
| fresh test clone, after a host sleep | not measured on this clone | 0 s at the first sample (268 s asleep in 4 pieces, longest 121 s); `timed` re-applied only -438,690 ns |

The 108 s run was too short for the check script's 120 s minimum, so its formal verdict was
inconclusive although its samples were right; the 268 s run passed all 6 checks. That run's "right
again 29s after the wake" is how long the script needed to see three good samples in a row across
several short wakes. No wrong clock was seen after the wake.

In both runs a public NTP server and `1.1.1.1` still did not answer the guest.

### Proven and inferred

Proven by the logs and measurements above: the dropped cache, the FilesystemTimestamp fallback, the
offset formula, the re-applied offset, and that one NTP answer replaces it.

Inferred, not proven:

- Where `timed` stores its calibration. `/var/db/timed/com.apple.timed.plist` is a candidate; it was
  not inspected.
- That a given log line belongs to a given wake. The match is by time only.
- That without local NTP, `timed` also undid augur's correction about a minute into a clone's
  *first* boot, perhaps because the timezone changed. If so, the clock could be wrong with no sleep
  at all. With local NTP the timezone change did not bring the offset back.
- That 0015's older -5733 s has this cause. It fits (one value across two boots of one clone), but
  that clone's dates were not checked.

## How it works

- **NTP.** With `--local-ntp`, gvproxy opens UDP 123 on the gateway address inside its virtual
  network (`pkg/services/ntp`, `startNTPServer` in `pkg/virtualnetwork/services.go`). It answers
  version 3 and 4 client requests with a 48-byte packet built from the host's clock and drops
  everything else.
- **DNS.** gvproxy's DNS server answers an A query for the three exact names with the gateway's
  address, and any other type with an empty answer, whatever the allowlist says
  (`pkg/services/dns/time_servers.go`). Every other name takes the normal path through the
  allowlist.
- **augur.** `start_gvproxy` passes the flag. That covers project VMs and the throwaway
  `setup-token --macos` VM.

## Why this is not an egress path

0015 refused to open UDP/123 because a UDP hole is an allowlist-free way out. This opens no hole:

- `--deny-direct` is unchanged. The UDP and ICMP forwarders are still never registered, so a guest
  datagram to any address other than the gateway goes nowhere, port 123 included.
- The NTP server lives in the virtual network. It opens no host socket, has no upstream, and only
  ever sends a reply to the guest that asked.
- The three names are answered without asking upstream, so a query for them carries nothing out. The
  match is exact: `x.time.apple.com` gets the same refusal as any other name off the allowlist.
  I5's rule in `INVARIANTS.md` was amended on 2026-12-30 to state this exception; adding a name to it
  is a contract change.
- The guest learns only the host's time, which it can already read from the modification times on
  the virtiofs share.

The gateway already ran two such local services for the guest, DHCP and DNS. The added attack
surface is one small parser of untrusted guest packets, which reads a fixed-size header.

The Go tests carried in `gvproxy/augur-egress.patch` hold this in place:
`TestLocalNTPIsTheOnlyUDPTimeSource` (no other UDP leaves, with `TestUDPForwarderReachesTheOutsideSocket`
as its control), `TestNoNTPWithoutTheFlag`, `TestTimeServersAnsweredLocally`,
`TestOtherNamesStillGoToTheAllowlist` and `TestReplyDropsEverythingElse`.
`tests/33_gvproxy_socket_order.sh` pins `--deny-direct` beside `--local-ntp` on the command line, and
the boot self-test still tears the VM down if a direct UDP or ICMP probe is answered.

## Consequences

- A new `augur` needs the new `augur-gvproxy`: an older one does not know the flag. `bash install`
  builds both. A running VM needs `down --macos` and `up --macos` to pick it up.
- An existing clone repairs itself at its next `up`; no rebuild or re-clone is needed.
- **A clone's first boot still starts with a wrong clock for a few seconds**, until `timed` asks (5 s
  in the measured boot). `sync_macos_guest_clock` covers the steps that cannot wait.
- `--no-egress` VMs have no gvproxy. They are on NAT and reach the real time servers.
- The build and update VMs are on NAT too. Only their optional provisioning step runs behind a
  gvproxy, and that one does not get the flag.
- It relies on the guest asking for one of Apple's three names. A guest set to another time server
  gets no answer, and only the ssh correction is left.
- It relies on the host's clock being right, as 0015 already did. A wrong host clock is passed on.

## Alternatives considered

- **Correct the clock periodically over ssh from a host daemon.** It would treat the symptom, but it
  needs a daemon to run and supervise, sends the admin password every cycle, leaves the clock wrong
  between cycles, and never repairs `timed`'s calibration.
- **Turn the guest's automatic time off.** Measured: the clock then loses the length of every host
  sleep instead.
- **Allowlist `time.apple.com`.** Does nothing useful. The name would resolve, but NTP is UDP and the
  allowlist lets out only TCP, through the SOCKS proxy.
- **Register the UDP forwarder for port 123.** Still rejected, for 0015's reason: it is an
  allowlist-free way out.
- **A root daemon in the guest, fed over vsock.** One more privileged component to install, update
  and guard, for something the guest's own `timed` does once it has a reference.
- **Recreate the VM.** The new clone starts again from step 1 and gets an offset of its own.

## Related

- [`0015-guest-clock-from-host.md`](./0015-guest-clock-from-host.md) — the ssh correction this
  complements.
- [`../security-reviews/INVARIANTS.md`](../security-reviews/INVARIANTS.md) — I5 (DNS) and I9 (guest
  network isolation), reviewed in
  [`2026-12-30-egress.md`](../security-reviews/2026-12-30-egress.md).
- [`../../gvproxy/README.md`](../../gvproxy/README.md) — the fork and its flags.
