<p align="left">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-0c90b4.svg" alt="License: MIT"></a>
</p>

<p align="center">
  <img src="resources/auger.png" alt="augur" width="320">
</p>

<p align="center">
  <b>Sandboxed macOS VMs with full Xcode for AI coding agents</b> — plus a lightweight Linux container mode.
</p>

augur runs Claude Code inside an isolated guest where it can build, run, and **test** Apple-platform
code, while your host stays out of reach. Only the current directory is exposed; network egress is
limited to an allowlist enforced on the host.

<p align="center">
  <img src="resources/demo.gif" alt="augur up --macos boots an egress-filtered macOS VM, then Claude Code inside it runs xcodebuild test and the suite passes" width="800">
  <br><sub><code>augur up --macos</code> → <code>augur claude --macos</code> → the agent runs <code>xcodebuild test</code> inside the VM (5× speed)</sub>
</p>

## Why augur

- **Xcode inside the sandbox — not just Linux.** macOS VM mode boots a real macOS guest on Apple's
  Virtualization.framework, with Xcode, `xcodebuild`, and the iOS Simulator preinstalled. Most agent
  sandboxes stop at Linux containers; augur gives the agent the full Apple toolchain without giving
  it your Mac.
- **`xcodebuild test` works headless, over SSH.** Tests that need `testmanagerd` normally require a
  GUI login session. The base VM is built with auto-login and a virtual display, so the agent can run
  every test type unattended. See [Running `xcodebuild test`](#running-xcodebuild-test).
- **One command, no GUI on macOS 27.** On a macOS 27+ host and guest, `augur build --macos`
  provisions the VM's account through macOS 27's `VZMacGuestProvisioningOptions`. There is no Setup
  Assistant to click through, and the admin password is randomized per build. Older pairs fall back to
  a short manual step. See [ADR-0018](docs/decisions/0018-macos27-unattended-provisioning.md).
- **Built only from Apple-signed assets.** The base VM comes from an Apple IPSW plus an Xcode XIP,
  with no third-party VM images or automation scripts. The VM backend (`augur-vm`) is a small Swift
  CLI that ships in this repo.
- **Egress allowlist, on by default, no `sudo`.** A host-side proxy lets the guest reach only the
  domains you allow, DNS included. Project-supplied domains need your approval on first sight. See
  [Egress allowlist](#egress-allowlist-augurallowlistconf).
- **Per-project isolation.** Each project gets its own thin clone of the base VM or its own
  container. It sees its workspace and only its own Claude history, not the rest of your home
  directory. Claude auth is injected through the environment, and the host's credential store is
  never mounted.
- **Honest about its limits.** Design decisions and accepted risks, such as the `.git/hooks` host
  execution risk and the exfiltration ceiling, are written down in [`docs/decisions/`](docs/decisions)
  and [`docs/security-reviews/`](docs/security-reviews). Releases are gated on a full macOS-VM E2E run.

### Quick start (macOS VM + Xcode)

```bash
git clone -b release https://github.com/h1d3mun3/augur.git && cd augur
brew install go                          # needed for macOS VM egress filtering (augur-gvproxy)
bash install && source ~/.zshrc          # installs augur + builds augur-vm / augur-proxy

# one-time base VM build from Apple-signed assets (~75 min, unattended on macOS 27+)
augur build --macos --ipsw ~/Downloads/macOS.ipsw --xcode-xip ~/Downloads/Xcode.xip

cd ~/projects/my-ios-app
augur claude --macos                     # Claude Code in an isolated, egress-filtered macOS VM
```

Don't need Xcode? `augur build && augur claude` gives you the lightweight
[Container mode](#container-mode-default) instead.

## Two modes

| | Container mode | macOS VM mode |
|---|---|---|
| **Best for** | Web, backend, scripting, anything Linux | iOS / macOS / Apple-platform apps |
| **Isolation** | Linux container (Apple Container) | Full macOS VM (Apple Virtualization.framework) |
| **Xcode / `xcodebuild` / `xcodebuild test`** | ✗ | ✓ |
| **iOS Simulator** | ✗ | ✓ (other platforms via `--platforms`) |
| **Egress allowlist** | ✓ | ✓ |
| **One-time setup** | ~5 min (image build) | ~75 min (base VM build; unattended on macOS 27+) |
| **Per-project start** | fast (container kept on `down`) | thin clone of the base VM, kept on `down` |
| **Disk usage** | ~2 GB | ~70 GB+ |
| **Requires** | Apple Container 1.0.0+ (macOS 26+) | augur-vm (bundled), IPSW, Xcode XIP |

> **Workspace rule.** augur works in any directory except one that contains augur itself.
> `augur up`/`claude`/`shell` refuse to run in `$HOME`, in `~/.augur`, or in any parent of either,
> because the workspace is shared **read-write** and those directories hold the binaries your host
> runs (see [ADR-0014](docs/decisions/0014-workspace-must-not-contain-augur.md)). Use a subdirectory
> instead.

---

## Install

Both modes share one install. `bash install` always installs the `release` branch, the gated
stable channel, whichever branch your clone is on:

```bash
git clone https://github.com/h1d3mun3/augur.git
cd augur
brew install go     # macOS VM mode only: needed for egress filtering (augur-gvproxy)
bash install
source ~/.zshrc     # or source ~/.bashrc
```

The install script first fetches `origin/release` and builds from a copy it keeps in `~/.augur/src`;
your clone is left untouched. If the fetch fails, the install fails — it never falls back to an old
copy or to your checked-out branch. It then copies `augur`, its agent definition `agents/claude.sh`, and `Dockerfile` to `~/.augur/`, refreshes the managed egress
baseline (`~/.augur/augur.conf.default`), builds the host egress proxy `augur-proxy` (needs Swift)
and, on macOS, the VM backend `augur-vm` (needs Swift) and `augur-gvproxy` (needs Go), and
configures `PATH`. Safe to re-run.

> **Stable vs. bleeding-edge.** `bash install` installs the latest release that passed the full macOS-VM E2E gate — `augur version` then reports a bare `X.Y.Z`. To install your checkout as it is (for example `main` while developing augur), run `bash install --here`; `augur version` then reports `X.Y.Z-dev+<sha>` so you can always tell the two apart. Pin an exact version with `git clone --branch vX.Y.Z` followed by `bash install --here`. See [Cutting a release](#cutting-a-release-structural-gate).

---

## Operator profile

augur **never mirrors your host `~/.claude`** — that tree is executable config (hooks, skills,
commands), it is full of host-absolute paths that break in a Linux guest, and its permission set was
written for a world with no sandbox. The full reasoning is in
[ADR-0013](docs/decisions/0013-claude-config-inheritance.md).

What you get instead is a directory you populate on purpose:

```
~/.augur/claude-profile/
├── settings.json      → copied     (Claude rewrites it at user scope)
├── CLAUDE.md          → copied     (/memory can edit it)
├── keybindings.json   → copied     (the TUI owns it)
├── commands/          → symlinked  (host edits live in Container mode — see the macOS caveat)
├── skills/            → symlinked
├── rules/             → symlinked
├── output-styles/     → symlinked
├── workflows/         → symlinked
└── themes/            → symlinked
```

- **Opt-in and inert by default.** No directory, or an empty one, and augur wires nothing. Only
  names that actually exist in the profile are ever written into the guest — ship no
  `settings.json` and augur never touches yours.
- **Host-global, read-only.** One profile for every project on the machine: personal tooling is not
  project-scoped. Read-only *because* it is shared — a guest able to write there would plant a hook
  or command for every project.
- **In Container mode the directories are live**, in two senses. Editing a file *inside* an
  already-wired directory (adding a command to `commands/` that's already there) needs no augur
  action at all — you're editing the live mount, and the next `augur claude` sees it.
  Adding/removing/replacing a whole entry (populating `commands/` for the first time, or deleting
  it) needs augur to re-run the wiring, which happens on **every** `augur claude`/`shell`/`up`, not
  just when the container happens to restart. (Claude Code itself only *scans* a top-level
  `skills/`/`commands/` directory that existed when its session started, so the very first time you
  populate one, exit and relaunch `claude` once — that part isn't augur's to fix.)
- **The three JSON/markdown files are copies**, refreshed on that same every-`claude`/`shell`/`up`
  cadence, because Claude Code writes user-scope `settings.json` and a read-only symlink would make
  that an error. The profile is their source of truth: if you ship one, guest-side edits to it do
  not survive the next wiring.
- **Your own files are never deleted.** If the guest already had a real `~/.claude/commands` or
  `~/.claude/skills` when you first populate the profile, augur moves it aside to
  `<name>.pre-profile` rather than replacing it (an empty one is simply dropped).
- **macOS VM mode reaches the profile over a virtiofs share.** The profile works there (it is shared
  read-only into the VM and wired the same way), but through a **virtiofs share** rather than a bind
  mount, on every macOS version.
- **macOS VM mode caveat on macOS 26.x — host-side edits need a VM restart.** When the host or the
  guest runs macOS 26.x, a file the guest has **already read** keeps returning the content from that
  read after the host edits it: the guest's virtiofs client holds on to the cached copy and never
  re-fetches it. The stale copy comes from the guest's own earlier read, not from anything cached
  up front at boot — but profile files are read as soon as the guest is wired and Claude Code
  starts, so in practice a profile edit made while the VM is running is not seen. Run
  `augur down --macos && augur up --macos` to pick it up. Container mode is unaffected.

  **On macOS 27.0+ (host and guest) the defect no longer reproduces**, and host-side edits show up
  in a running guest within about a second. That was confirmed on one machine (M1 Max, build
  26A428), not across hardware or 27.x point releases. See
  [ADR-0019](./docs/decisions/0019-macos27-virtiofs-staleness-resolved.md) for what was tested and
  what it does not establish.

  On macOS 26.x, three things are worth knowing, because each is the opposite of what seems
  reasonable:

  - **It is not specific to read-only shares.** The read-write workspace share behaves identically,
    so this is not only about the profile — edit a source file on the host and a running guest may
    keep reading the old bytes.
  - **There is no timeout to wait out.** One measured case stayed stale for **904.9 s** with zero
    natural refreshes; every share then went fresh together 10.3 s after a guest vnode reclaim was
    forced. Waiting is the one remedy that does not work.
  - **`down && up` works because the guest reboots with an empty vnode cache**, not because a fresh
    `vm run` rebuilds the share device — Virtualization.framework cannot rebuild a share device on a
    live VM in any case.

  On macOS 26.x this is a platform defect, and augur accepts it rather than working around it — see
  [ADR-0017](./docs/decisions/0017-accept-virtiofs-staleness.md) for the measurements, why the
  mitigation was removed, and what would bring it back.
  Issues [#124](https://github.com/h1d3mun3/augur/issues/124) and
  [#135](https://github.com/h1d3mun3/augur/issues/135) (closed by ADR-0019).

Your **repository's** own `.claude/settings.json`, `CLAUDE.md`, `.claude/commands/`,
`.claude/skills/` and `.mcp.json` already work with no setup — they arrive inside the workspace
mount. The profile is for what a repo cannot supply because it is yours, not the project's.

## Security notes

These apply to both modes.

> **The read/write workspace mount includes `.git` — treat it as attacker-controlled.** A prompt-injected agent running inside the container or VM can write `.git/hooks/pre-commit` (or `post-checkout`, `post-merge`, …) into the mounted repo. Git runs repo-local hooks with no trust prompt, so the next `git` command *you* run on the **host** in that repo executes guest-authored code at your full host-user privilege — a complete escape of both the container/VM boundary and the egress allowlist. This isn't a bug augur can close in software: it's inherent to mounting a repo read-write so an agent can edit it. Review diffs before trusting them, and treat `.git/hooks` (and anything else the host later runs unreviewed, e.g. a `Makefile` or `.envrc`) in an augur-touched repo as attacker-controlled until inspected. See `docs/security-reviews/2026-07-10-egress.md` §6 item 12.

> Claude Code's `--worktree` isn't specially supported (`augur claude --worktree ...` won't forward the flag). If you want it anyway: run `augur shell` (or `augur shell --macos`), then type `claude --worktree <name>` yourself at the prompt — the worktree's files/git state persist fine, and its conversation history survives `augur down && up` (or `augur down --macos && augur up --macos`) too. Both modes mount the guest's whole `~/.claude/projects` parent to a per-project host dir — `~/.augur/claude-projects/<project>-<path hash>` in Container mode, `~/.augur/claude-projects/<vm>` in macOS VM mode — so every cwd-keyed leaf under this project (the main checkout **and** any worktree) is stored host-side and persists (only `augur destroy`/`augur destroy --macos` plus deleting the host history dir removes it). See `docs/decisions/0004-no-special-worktree-support.md` for the full trade-offs.

---

## macOS VM mode (`--macos`)

Full macOS VM built from an Apple-signed IPSW. Supports Xcode, xcodebuild, and iOS Simulator.
The VM is isolated per project — each directory gets its own thin clone of the base VM.

### Setup

#### 1. Build the VM backend

augur ships its own VM backend (`augur-vm`), a small Swift CLI built directly on
Apple's Virtualization.framework — no third-party tools required. [Install](#install) builds it
and installs it into `~/.augur` (on the macOS host; needs the Xcode / Swift toolchain, plus Go for
`augur-gvproxy`, the macOS VM egress datapath).

#### 2. Download Apple-signed assets

- **IPSW** — macOS restore image: https://developer.apple.com/download/
- **Xcode XIP** — Xcode installer: https://developer.apple.com/download/all/

#### 3. Build the base VM (one-time, ~75 min)

```bash
augur build --macos --ipsw ~/Downloads/macOS.ipsw --xcode-xip ~/Downloads/Xcode.xip
```

This will:
1. Create a macOS VM from your IPSW (`augur-vm create --from-ipsw`)
2. Provision the account — **automatically**, with no GUI window, when both this host and the
   IPSW's guest OS are macOS 27+ (with a randomly generated password); otherwise open the VM
   window for manual Setup Assistant completion (credentials: `admin` / `admin`, Remote Login
   enabled). The automated flow also needs `augur-vm` built with Xcode 27+ (`bash install`); when
   only that is missing, the build says so and falls back to the manual flow. Pass `--manual-setup`
   to take the manual flow even on a qualifying macOS 27+ pair. Either way
   the admin password is stored inside the VM's own bundle (`~/.augur/vms/<vm>/admin-password`,
   mode 600), so each project VM cloned from the base carries the password its disk was built
   with. A VM without that file (e.g. a base built by an older augur) is refused: rebuild the
   base, then `augur destroy --macos && augur up --macos` in each project. See
   [ADR-0018](docs/decisions/0018-macos27-unattended-provisioning.md).
3. Install Xcode, Homebrew, GitHub CLI, and Claude Code
4. Download the iOS Simulator runtime (Xcode installed from a XIP does not bundle it)
5. Save the result as a reusable base VM (`augur-macos-base`)

By default only the **iOS** Simulator runtime is baked in. Use `--platforms` to bake in others —
baking them into the base VM means every project clone gets them without re-downloading:

```bash
# iOS + watchOS
augur build --macos --ipsw ... --xcode-xip ... --platforms iOS,watchOS

# every platform Xcode offers (watchOS, tvOS, visionOS, …) — many extra GB
augur build --macos --ipsw ... --xcode-xip ... --platforms all
```

> **Supply chain note:** The base VM is built entirely from Apple-signed assets (IPSW + Xcode XIP).
> No third-party automation scripts are used.

### Usage

```bash
cd ~/projects/my-app

augur up --macos        # clone base VM and start (first run clones automatically)
augur up --macos --gui  # same, but also open a VM window (display + keyboard + pointer)
augur claude --macos    # launch Claude Code  (starts VM if not running)
augur shell --macos     # open a zsh shell    (starts VM if not running)
augur setup-token --macos  # get a Claude subscription token (runs in a throwaway clone of the base VM, saves on the host)
augur down --macos      # stop the VM (keeps the clone — next up is fast)
augur destroy --macos   # stop and remove the project VM clone (or: augur destroy --macos <name>...)
augur status --macos    # show VM status, toolchain, and auth info
augur list --macos      # list all VMs and their state
augur update --macos    # update Claude Code, gh and Homebrew formulae (+ custom provisioning) in the base VM (see below)
augur version --macos   # show augur version (macOS mode)
```

`augur update --macos` works on a staging copy that replaces the base VM only if every step passes
(a failure leaves the base VM as it was). It refuses while the base VM is running (started by hand, an `install-cert` window, or left over from an interrupted run; the message gives the `augur-vm stop` command), as does `install-cert --macos`. It reinstalls Claude Code with the official installer and
runs `brew update` and `brew upgrade --formula`, which upgrades `gh` and every other installed
Homebrew formula, including the ones your manifest installed. Casks are left alone, because an
upgrade can need `sudo`. Both run over the staging VM's plain NAT, as the Homebrew and `gh` installs
of `augur build --macos` do: the staging VM is a credential-less copy of the base VM, and its network
is not egress-filtered. That includes formulae and third-party taps your manifest installed earlier
(the build installs those through the egress-filtered session instead), so their upgrades are fetched
unfiltered. A single formula that fails to upgrade fails the whole update, leaving the base VM as it
was. Your custom provisioning is then re-run over the usual egress-filtered session, and augur's own
base-VM settings are re-asserted. Xcode is not updated: rebuild the base VM with `augur build --macos`
for that.
Project VMs cloned before an update are unaffected; to pick it up, `augur destroy --macos && augur up
--macos` in each project, which discards that clone's state (DerivedData, Simulator devices, SwiftPM
caches). Container mode's `update` also leaves other projects' containers on the old image until they
are destroyed and brought up again; it removes the current project's container so the next `augur up` recreates it.

`augur install-cert --macos` is additive: each run trusts one more CA in the base VM's System
keychain, and a CA trusted earlier stays trusted. augur does not remove CAs, because it cannot tell
which ones in that keychain you put there; delete one by hand in the base VM if you need to. Container
mode's `install-cert` replaces its single custom CA instead. A full `augur build --macos` drops
every CA installed this way. Re-running it for a certificate that is already in the keychain is a
no-op: augur boots the base VM headless, finds the certificate by its SHA-256 fingerprint, prints its
subject and expiry, and stops without opening a window. It does not check the certificate's trust
setting, only that it is present, and nothing forces the window flow again; the notice it prints gives
the manual commands (`sudo security add-trusted-cert …` in the VM's Terminal, or delete the certificate
and re-run).

A VM keeps the egress mode it was started with. If it is running and you ask for the other one
(e.g. `augur up --macos --no-egress`, then a plain `augur claude --macos`), augur refuses rather than
attach, and leaves the VM running: `augur down --macos && augur up --macos` (add `--no-egress` to
start it unfiltered).

### Concurrent VM limit

> **At most two macOS VMs can run at once.** Apple's macOS license permits up to two virtualized
> macOS instances per Mac, and Virtualization.framework enforces that limit: starting a third
> running macOS guest fails. That covers every macOS guest on the host, not just augur's. Each
> project clone counts while it is running, and so do augur's short-lived VMs: the build VM during
> `augur build --macos`, the staging VM (`augur-macos-update`) during `augur update --macos`, and the
> throwaway VM (`augur-macos-_setup-token-throwaway`) during `augur setup-token --macos`.
> `setup-token --macos` checks first and refuses, naming the running VMs, when two augur VMs are
> already up (a macOS guest of another tool still surfaces as a boot failure).
> Stopped clones don't count, so you can keep as many as your disk allows.
> Run `augur down --macos` in a project you're not using (or check `augur list --macos`) to free a
> slot. Container mode runs Linux guests and isn't affected.

### Authentication

On macOS, Claude Code stores its OAuth login in the Keychain, which is unreadable over SSH and
absent from a freshly cloned VM. So macOS mode injects a credential through the environment of
each `augur claude --macos` / `augur shell --macos` session, resolved afresh every time (the same
way it does for the GitHub token), so a changed credential reaches the next session without a VM
restart. The values travel as the session's SSH environment (OpenSSH `SendEnv`, accepted by the
guest's sshd for exactly these names) and are never written to the guest's disk; `augur up --macos`
alone hands the guest no credential. A project VM cloned from a base VM built before this needs
recreating from an updated base: run `augur update --macos` (skip it if the base is already up to
date), then `augur destroy --macos && augur up --macos` in the project directory. Until then `up`,
`claude` and `shell --macos` refuse with that remedy rather than start without credentials (a VM
one of them booted for the refusal is stopped again, its clone kept). A session whose credentials do
not arrive in the guest (its sshd dropped them) is refused the same way before the agent or shell
starts:

- `CLAUDE_CODE_OAUTH_TOKEN` — subscription token; either set the env var / save it to
  `~/.claude_code_oauth_token`, or run **`augur setup-token --macos`**: it runs `claude setup-token`
  in a throwaway clone of the base VM (so you don't install Claude Code on the host), then you
  paste the token back once and augur saves it to `~/.claude_code_oauth_token`. It never starts,
  stops or uses this project's VM, so it works from any directory and whether or not a project VM
  is running. The clone gets no credentials, no workspace and no project allowlist (only the
  baseline + `~/.augur/augur.conf` domains, egress-filtered and self-tested like a normal `up`),
  `claude` must pass `codesign --verify --strict` against Anthropic's Developer ID team before it
  is attached to your terminal, and the clone is deleted when the command ends (or on the next run
  if it was interrupted). It refuses while the base VM itself is running (e.g. an `install-cert`
  window), while an `augur build --macos` or `augur update --macos` is replacing the base VM, and
  when two macOS VMs are already running (see
  [Concurrent VM limit](#concurrent-vm-limit)). `augur build --macos` and `augur update --macos` apply the same signature
  check, as their last step after any custom provisioning, and refuse to save a base VM that fails
  it. Only one of them runs at a time: a second `build`/`update --macos` refuses, naming the one in
  progress.
- `ANTHROPIC_API_KEY` — Console API key (env or `~/.anthropic_api_key`). Takes priority if both are set.

### Guest clock

The macOS guest takes its time from the host's clock, in two ways:

- **The guest's own time service** asks Apple's time servers, and augur's `gvproxy` answers in their
  place from the host's clock. This keeps the guest right across host sleep, also while a session
  stays open. Nothing is forwarded, so the guest's UDP still has no way out.
- **augur checks the clock over SSH** and corrects it if it is off, on `up --macos` (a fresh boot or
  an already-running VM) and on `claude`/`shell --macos`. A new VM's clock can be days behind for the
  first few seconds of its first boot, and a token minted on the host would look *not yet valid*
  there. If the clock cannot be set you get a warning, not a failed `up`.

With `--no-egress` the guest reaches the real time servers instead. A guest you point at another time
server gets no answer from it while egress filtering is on. See
[`docs/decisions/0024-gvproxy-local-ntp.md`](docs/decisions/0024-gvproxy-local-ntp.md).

### File access

| Path | Description |
|------|-------------|
| Current directory | exposed at `~/workspace-<project>` in the VM (read/write, virtiofs auto-mount) |
| `~/.gitconfig` | **copied** on VM start (unlike container mode, which mounts it read-only). augur does not edit the guest's copy: its GitHub credential helper (which makes HTTPS `git push` work off `GH_TOKEN`) is exported as `GIT_CONFIG_*` env vars by each `augur claude --macos` / `augur shell --macos` session, as in container mode, and resets git's helper chain first, so no helper from your file, Apple git's system `osxkeychain` or a repository's own config is asked for `github.com`. They exist only in those sessions' shells; the VM's GUI Terminal or an `ssh` you run by hand keeps git's own helpers. Without a host gh token none of this is set. Your host file is never modified. |
| `~/.config/gh/` | **not shared**, as in Container mode. `gh` works off the injected `GH_TOKEN` alone; see [API keys and authentication](#api-keys-and-authentication) for why the host's gh config stays on the host. (A share would also be inert here: it would land under `/Volumes/My Shared Files/` and nothing wires it to `~/.config/gh` inside the VM.) |
| Claude history | **only this project's** history is shared, in a per-VM isolated dir (`~/.augur/claude-projects/<vm>`), so other projects' transcripts stay invisible. History is not shared across modes, so a container session can't be resumed in the macOS VM or vice versa. |
| Claude auth | **not** shared — injected via env (the macOS Keychain is unreadable over SSH; see above) |
| Everything else | **not visible to the VM** |

> The macOS guest auto-mounts the shared directory under `/Volumes/My Shared Files/workspace-<project>`; augur
> symlinks it to `~/workspace-<project>`. The sealed system volume can't host a symlink at `/workspace`, so the
> per-project `~/workspace-<project>` path is used in the VM (container mode uses `/workspace-<project>`).

### Running `xcodebuild test`

`xcodebuild test` needs an Aqua (GUI) login session to reach `testmanagerd`; a headless SSH login
has none. Two things make that session exist at boot: the base VM is built with **auto-login**
enabled, and the VM is always run with a **virtual display device** (macOS only starts an Aqua
session when a framebuffer exists — `--no-graphics` suppresses only the host-side window, not the
display device). With both in place, `xcodebuild test` works over SSH for all test types. Recommended
invocation (SwiftData's `@Model` macro needs `-skipMacroValidation` in a headless VM):

```bash
NSUnbufferedIO=YES xcodebuild test \
  -scheme <Scheme> \
  -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO \
  -skipMacroValidation \
  -derivedDataPath ~/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

If builds are flaky from the shared mount (virtiofs is not tuned for heavy I/O — occasional
"project is damaged" errors), copy the project to local disk first: `rsync -a ~/workspace-<project>/ ~/Developer/<app>/`.

### Disk cleanup

`augur destroy --macos` removes the *current* project's VM clone. To remove a different one —
for instance a clone orphaned because its project directory was renamed or moved — pass its
name, exactly as `augur list --macos` prints it (works from any directory):

```bash
augur list --macos                 # every VM the store knows about, by name
augur destroy --macos <name>       # stop it if running, remove it, and clean up its egress state
augur destroy --macos <name> <name> ...   # several at once
```

The container-mode equivalent is `augur list` then `augur destroy <name>...`. Only names in
augur's own naming scheme are accepted, so this can't be pointed at another tool's container.
With several names, all of them are checked first and one invalid name means nothing is removed.
They are then removed one at a time; if one fails, the rest are still processed, and the command
lists the failed ones and exits 1. Ctrl-C stops before the next one. There is no confirmation prompt.
`augur-vm delete <name>` still works too, but removes only the VM bundle, not the egress
proxy/gvproxy state or pinned SSH host key that `destroy` also cleans up.

Same story for `~/.augur/claude-projects/<vm>/` — a per-clone Claude-history directory that
`destroy --macos` doesn't touch either; it's plain files, safe to `rm -rf` once you know the
clone is gone for good. Both are accepted, documented trade-offs, not oversights — see
`docs/decisions/0004-no-special-worktree-support.md` (§9, "What actually shipped") and
`docs/decisions/0005-no-prune-command.md`.

### Requirements

- macOS (Apple Silicon)
- At most two macOS VMs running at once per Mac (Apple's limit, see [Concurrent VM limit](#concurrent-vm-limit))
- Xcode / Swift toolchain (to build the bundled `augur-vm` backend via `bash install`)
- Go (`brew install go`), so `bash install` can build `augur-gvproxy`. Egress filtering is on by
  default, and `augur up --macos` fails closed without it unless you pass `--no-egress`.
- macOS IPSW (Apple-signed)
- Xcode XIP (Apple-signed, from developer.apple.com)

---

## Container mode (default)

Lightweight Linux container. Suitable for most projects that don't need Xcode.

The container is hosted by **Apple Container** (`container`, github.com/apple/container) on **macOS 26+** — native to macOS, no Docker Desktop, no licensing; each container runs in its own lightweight Linux VM. `augur status` shows the active engine.

### Setup

After [Install](#install), build the image:

```bash
augur build
```

> **Apple Container only:** `augur build`/`augur update` implicitly starts a BuildKit "builder" VM (~2 CPU/2GiB) that keeps running after the build finishes, to speed up the next one. It's a single instance shared by every `container build` on the machine — not scoped to a project — so augur deliberately never stops it for you (doing so from one project's `down`/`build` could kill another project's in-flight build). If you want to free the RAM/CPU, run `container builder stop` yourself once you're sure nothing else is building.

### Usage

```bash
cd ~/projects/my-app

augur up [--swift VERSION]      # start the container
augur claude                    # launch Claude Code
augur shell                     # open a bash shell (for debugging)
augur setup-token               # get a Claude subscription token (runs in the guest, saves on the host)
augur down                      # stop the container (kept for a fast, cache-preserving restart)
augur destroy                   # stop and remove the container entirely (+ its egress network)
augur destroy <name>...         # same, for the containers named, as shown by `augur list` (run from anywhere)
augur status                    # show status, toolchain, and auth info
augur list                      # list all augur containers across projects, with state + address
augur build [--swift VERSION]   # build the container image
augur update [--swift VERSION]  # rebuild image with latest tool versions
augur init-conf                 # scaffold ./.augur/{allowlist,resources}.conf
augur version                   # show augur version
```

### File access

| Path | Description |
|------|-------------|
| Current directory | mounted at `/workspace-<project>` (read/write), named after the directory |
| `~/.claude/projects/-workspace-<project>` | **only this project's** Claude history is shared (read/write) — not the rest of `~/.claude`, so other projects' transcripts and host auth/settings stay invisible |
| `~/.claude/agents/` | **this project's** user-level custom subagent definitions (`/agents`) are persisted (read/write), keyed per-project under `~/.augur/claude-agents/<project>` — so they survive `augur down`/`up` **and** `destroy`/recreate. Isolated per project (not the host's global `~/.claude/agents`), so a guest can't plant a subagent read by another project. Project-level `.claude/agents/` in the repo work too, via the workspace mount. |
| `~/.augur/claude-profile/` | **opt-in** operator profile, mounted **read-only** — your personal `commands/`, `skills/`, `rules/`, `output-styles/`, `workflows/`, `themes/`, `CLAUDE.md`, `settings.json` and `keybindings.json` are wired into the guest's `~/.claude/`. Absent or empty (the default) wires nothing. See [Operator profile](#operator-profile). |
| `~/.config/gh/` | **not mounted**. `gh` authenticates with the host's token, injected as `GH_TOKEN` **per session** like the Claude auth below |
| `~/.gitconfig` | mounted read-only |
| Claude auth | injected via env (`CLAUDE_CODE_OAUTH_TOKEN` / `ANTHROPIC_API_KEY`) **per session**: only into the `augur claude` / `augur shell` session, never into the container at creation. The values go through an `--env-file` pipe, so they are on no command line, not on disk, and not in the container's saved config (`container inspect` shows none). The host's credential store is never mounted |
| Everything else | **not visible to the container** — including the rest of `~/.claude` and the host's `~/.claude.json`, which augur never reads, copies, or mounts ([ADR-0013](docs/decisions/0013-claude-config-inheritance.md)) |

#### Prompt history across a recreate

augur recreates the container for its own reasons — an egress toggle, a memory change,
`augur build`/`update`/`install-cert`. That discards the writable layer, and your up-arrow
prompt history (`~/.claude/history.jsonl`) lives there rather than on a mount. So augur keeps a
small, capped snapshot of just that file under `~/.augur/claude-carryover/<project>` (mode `0600`) —
taken when you exit `augur claude`/`shell`, on `augur down`, and before `build`/`update` throw the
layer away — and restores it into the fresh container.

It carries **prompt text only**: no credentials, no tool permissions, no trust state. And
**`augur destroy` deletes it**, so the clean-guest button stays a clean-guest button. Container mode
only — the macOS clone already survives `down`.

### Disk cleanup

`augur down` **stops** the container and keeps it (like `augur down --macos` keeps its VM
clone) so the next `augur up` restarts it fast, preserving the writable layer's caches and tool
state that live outside the mounted workspace. **`augur destroy`** removes *this project's*
container and its egress network when you're done with it (or to force a clean, from-scratch
container). `augur update`/`augur install-cert` rebuild the image, self-prune the previous
generation (`container image prune`), and remove this project's container so the new image takes
effect on the next `up` — other projects on the same image tag need their own `augur destroy &&
augur up`. For anything beyond that — stopped containers from projects you're finished with, or
reclaiming the shared builder's own resources — use `augur destroy <name>...`, or Apple
Container's own commands directly. `augur list` shows every augur container across projects
(filtered to the `augur-` prefix, unlike raw `container list`), so you can spot finished ones by
their project slug first:

```bash
container prune              # remove stopped containers
container image prune --all  # remove dangling AND unused tagged base images
container builder stop       # stop the shared BuildKit builder (see note above), or:
container builder delete     # delete it outright — also clears its own build cache
                              # (~/Library/Application Support/com.apple.container/build)
```

`augur` deliberately doesn't wrap these in a command of its own — they're already one-liners
in Apple's CLI, and disk cleanup beyond the automatic self-prune is rare enough not to carry
as a maintained wrapper. `container builder delete` is machine-wide, not scoped to this
project: it aborts any build in flight anywhere else on the Mac. See
`docs/decisions/0005-no-prune-command.md`.

### Running several projects at once

Apple Container has an open bug ([apple/container#2051](https://github.com/apple/container/issues/2051))
where two networks can end up sharing one host bridge: starting a container on one network then
takes over the bridge of a container already running on the other, which silently loses all
network access (in augur: Claude Code can no longer reach the egress proxy).

augur avoids this between its own projects: right before a project's container starts, `augur up`
restarts that project's network helper so the container gets a bridge no running container uses.
That costs about a second on `up`, and if the restart is not possible augur only warns and carries
on.

It cannot protect an augur project from networks it does not manage: the `default` network used by
`augur build` / `augur update` (the BuildKit builder) and by `--no-egress` containers, or networks
you create yourself. If a running project loses its network after one of those starts, recover
with:

```bash
container system stop && container system start   # stops EVERY Apple Container container
augur up                                           # in each project you were using
```

### Requirements

- **Apple Container** (`container`) **1.0.0 or newer**, on macOS 26+. augur refuses `up` /
  `claude` / `shell` / `setup-token` on an older CLI (`down`, `destroy` and `list` still work, so
  you can clean up first).
- bash

---

## Egress allowlist (`.augur/allowlist.conf`)

Restrict the container/VM to a set of domains — everything else is blocked. Enforcement runs in a small proxy on the **host, as your user — it never needs `sudo`**. Useful for sandboxing an agent so it can only reach the services it should.

**On by default.** Filtering is always active using a **managed baseline** (`~/.augur/augur.conf.default`, shipped with sensible defaults and refreshed on every install). Add your own always-on domains to `~/.augur/augur.conf`, or per-project ones to a `./.augur/allowlist.conf` in the project root. To disable for one run, pass `--no-egress`.

```bash
cd ~/projects/my-app

# Optional: extend the baseline with project-specific domains
augur init-conf   # scaffolds ./.augur/allowlist.conf
cat >> .augur/allowlist.conf <<'EOF'
registry.example.com
api.myservice.com
EOF

augur up            # container, egress on (baseline + augur.conf + allowlist.conf if present)
augur up --macos    # macOS VM, same
augur up --no-egress  # disable egress filtering for this run
augur up --egress     # force egress filtering on (re-enables if AUGUR_EGRESS=0)
augur status        # shows: Egress on/off + the active allowlist
```

Filtering is on by default; set `AUGUR_EGRESS=0` to disable it persistently, or `AUGUR_EGRESS=1` to force it on. The `--no-egress` / `--egress` flags override that environment variable for a single run.

### `.augur/allowlist.conf` format

One pattern per line, `#` for comments:

| Pattern | Matches |
|---|---|
| `example.com` | that exact host (the apex) only |
| `*.example.com` | subdomains only (`api.example.com`, not `example.com`) |
| `.example.com` | the apex **and** all subdomains |

The effective list is three layers merged (union — a layer can only widen, never narrow):

1. **Managed baseline** (`~/.augur/augur.conf.default`) — shipped defaults for Claude Code / GitHub / Homebrew. augur owns this file and **refreshes it on every install**, so shipped domain updates reach you automatically. Don't edit it; your changes are overwritten.
2. **Your global additions** (`~/.augur/augur.conf`) — always-on domains you add. **Never overwritten** by install.
3. **Project** (`./.augur/allowlist.conf`) — per-project domains.

The merge happens on the host, so the guest can't widen its own policy by editing the mounted file. Edits take effect on the next `augur up`.

**Project domains require approval (trust-on-first-use).** Because `./.augur/allowlist.conf` ships inside a repository you may not fully trust, augur shows the domains it adds and asks you to approve them on first sight and again whenever the file changes — the same model as SSH host keys. The approval fingerprint is stored host-side under `~/.augur/project-hashes/` (never in the project tree or a mounted share), so a compromised guest that rewrites `./.augur/allowlist.conf` cannot get the change honored without a fresh host-side approval. `augur status` shows the project's domains and whether they're approved. For non-interactive / disposable runs (CI), set `AUGUR_ACCEPT_PROJECT_CONF=1` to accept automatically; without a TTY and without that variable, an unapproved/changed conf fails closed.

### How it works

| Mode | Enforcement |
|------|-------------|
| **Container** | The agent runs on a **host-only** `--internal` network (internet severed; the host reachable) with `NET_ADMIN` dropped and `--no-dns` (external DNS fails closed). The **host-side** `augur-proxy` is its only egress, reached via the host-only gateway. A boot self-test fails closed if direct egress is ever reachable. **Trade-off:** host-only also lets the agent reach other host services bound to `0.0.0.0`; closing it would need host `pf` rules (sudo), which augur avoids. |
| **macOS VM** | The guest's only NIC is a host-owned socket (`VZFileHandleNetworkDeviceAttachment`); a bundled `gvproxy` runs the guest's network on the host and funnels every connection to the proxy. Needs no special entitlement. |

In every mode the proxy decides by domain (the CONNECT host, or the TLS SNI / HTTP Host) and connects out by name.

### Requirements

`install` builds the proxy (`augur-proxy`, Swift) automatically — both container and macOS VM modes run the native host `augur-proxy`. **macOS VM egress also needs Go** (for `augur-gvproxy`) — `brew install go`, then re-run `bash install`. Without it, `augur up --macos` fails closed while egress filtering is on (the default); pass `--no-egress` to run the VM unfiltered. Container mode does not need Go.

The host ports the proxy uses are derived per-project so two egress-enabled projects can run at once; override with `AUGUR_PROXY_HTTP_PORT` / `AUGUR_PROXY_SOCKS_PORT` / `AUGUR_SSH_FWD_PORT` if needed.

> **Scope.** This guarantees *"the guest can only reach allowlisted domains."* DNS is gated on the same allowlist (a name resolves only if it's connectable; in macOS VM mode Apple's three time server names also resolve, to the VM's own gateway and without asking any DNS server), so the guest can't tunnel data out via DNS queries either. It is still **not** exfiltration-proof: an allowlisted, writable host (e.g. `github.com` with your `GH_TOKEN`) and the shared workspace are intentional channels. This is a deliberate, accepted boundary, not a gap augur intends to close — see [`docs/decisions/0008-exfiltration-ceiling-accepted.md`](docs/decisions/0008-exfiltration-ceiling-accepted.md) for why. See also `augur-proxy/README.md` and `gvproxy/README.md`.

---

## Container & VM resources (`.augur/resources.conf`)

Both modes size their guest from the same file — `MEMORY=` for container mode, `MACOS_CPU=`/`MACOS_MEMORY_MB=` for macOS VM mode — so one `.augur/resources.conf`, committed to the project, covers whichever mode(s) you use.

### Container memory

Apple Container's per-container default memory (~1 GB) is too tight for running an agent, so augur passes `--memory 4g` by default.

To change the default for a project — and have it apply consistently everywhere you clone or open that project, unlike an environment variable that only exists on the machine where you set it — commit a `.augur/resources.conf` (`augur init-conf` scaffolds one alongside the allowlist):

```bash
augur init-conf                   # or by hand: mkdir -p .augur
echo "MEMORY=8g" > .augur/resources.conf
```

Precedence: an `AUGUR_CONTAINER_MEMORY` environment variable (if set) overrides `.augur/resources.conf`, which overrides the built-in `4g` default. `augur status` shows the effective value.

### macOS VM sizing

The macOS VM defaults to 4 vCPU / 8192 MB regardless of host power. Set `MACOS_CPU=`/`MACOS_MEMORY_MB=` in the same `.augur/resources.conf`:

```bash
augur init-conf                   # or by hand: mkdir -p .augur
cat >> .augur/resources.conf <<'EOF'
MACOS_CPU=8
MACOS_MEMORY_MB=16384
EOF
```

Precedence: `AUGUR_MACOS_VM_CPU`/`AUGUR_MACOS_VM_MEMORY_MB` environment variables (if set) override `.augur/resources.conf`, which overrides the built-in 4 vCPU / 8192 MB default. Applied on every `augur up --macos` — no destroy/re-clone needed. `augur status --macos` shows the effective values.

Like `.augur/allowlist.conf`, this file is guest-writable (it lives inside the mounted workspace) — but unlike the allowlist, it carries **no approval gate**: a guest requesting more or less memory/CPU for itself isn't a containment breach the way widening egress is, so it just takes effect on the next `augur up`.

---

## API keys and authentication

Set the key you need. Add to `~/.zshrc`:

```bash
export ANTHROPIC_API_KEY="sk-ant-..."   # for Claude Code
```

Alternatively, place the key in a file (`~/.anthropic_api_key`).

**Account-based auth** (subscription, no API key needed): augur never mounts the host's
Claude credential store into the guest — auth is injected via the environment in both
modes. The easiest way to get a long-lived subscription token is **`augur setup-token`**,
which runs `claude setup-token` inside the guest (no Claude install on the host) and saves
the token for you. Or generate one yourself if you already have Claude Code on the host:

```bash
claude setup-token            # prints a token for CLAUDE_CODE_OAUTH_TOKEN
export CLAUDE_CODE_OAUTH_TOKEN="..."   # or save it to ~/.claude_code_oauth_token
```

augur reads `CLAUDE_CODE_OAUTH_TOKEN` (env or `~/.claude_code_oauth_token`) and injects it
into the container/VM. `ANTHROPIC_API_KEY` takes priority if both are set.

In Container mode, credentials are injected per session: each `augur claude` / `augur shell`
resolves them afresh, so a rotated key or token takes effect on the next session with no
container recreate. A session already running keeps the value it started with. `augur
setup-token` runs with **no** credentials injected (it exists to mint one), and neither does a
`container exec` you run by hand outside augur. macOS VM mode works the same way: each
`augur claude --macos` / `augur shell --macos` session gets them as its SSH environment, so a
rotated key or token reaches the next session with no VM restart, a session already open keeps the
values it started with, and an `ssh` into the guest outside augur gets none. Nothing writes them to
the guest's disk.

**GitHub CLI:**

```bash
brew install gh
gh auth login
```

`gh` credentials are shared automatically in both modes: the host's `gh auth token` is injected
as `GH_TOKEN` (per session, like the Claude credentials above), and a guest-only
git credential helper makes HTTPS `git push` work off it. Neither mode shares the host's
`~/.config/gh`: on a macOS host gh keeps the token in the Keychain, so a shared `hosts.yml` would
only make `gh auth status` show a second, failed login next to the working `GH_TOKEN` one, and after
`gh auth login --insecure-storage` it would hand the guest a plaintext token. The trade-off is that
your gh config (aliases, `git_protocol`, editor, GHE host entries) does not apply inside the guest.

---

## Testing & CI

augur's tests are split by what each layer can prove on a free runner, and by which bugs
each layer actually catches.

```bash
make unit           # Swift build/test + shellcheck + version smoke              (CI: macos-26)
make offline-tests  # seam + command-construction shell tiers (shimmed engine)   (CI: ubuntu)
make container-e2e  # LOCAL egress FAIL-CLOSED proof on Apple Container (macOS 26+)
make e2e            # LOCAL pre-release gate: macOS VM boot + xcodebuild test (never in CI)
```

The shell test tiers live in `tests/` and run via `tests/run.sh` (see `tests/README.md`);
each live tier self-skips when its prerequisites are absent, so the same command is safe in
CI, the Linux dev container, and on a Mac.

### Continuous integration (`.github/workflows/ci.yml`)

CI runs on **free GitHub-hosted runners only**, and **no CI job boots a VZ guest**:

| Job | Runner | What it proves |
|-----|--------|----------------|
| `build-unit` | `macos-26` | `swift build`/`swift test` the CLIs (`augur-vm` builds, `augur-proxy` builds + tests), `shellcheck`, and a side-effect-free `augur version` smoke. No engine, no VM. |
| `offline-tests` | `ubuntu-latest` | The seam + command-construction tiers: drive the real `cmd_up`/`cmd_claude` against a `container` shim and assert the built argv is byte-identical to the seam's declaration. No engine/VM needed. |

Both jobs are **secrets-zero** — the coding agent is never authenticated in CI. So
`pull_request` runs from forks are safe: there is nothing to exfiltrate.

**Why the live E2Es are *not* in CI.** GitHub's arm64 macOS runners are themselves
Virtualization.framework guests with **no nested virtualization** (confirmed by GitHub; the
request to enable it was closed as not planned). So anything that boots a VM/microVM — the
macOS VM mode or Apple Container mode — **cannot run on any GitHub-hosted runner** (standard
*or* larger). A bigger runner gives more cores/RAM, not nesting. Those heavy paths — the
Apple Container egress fail-closed proof (`make container-e2e`) and the macOS VM E2E (`make
e2e`) — are gated locally instead.

### Pre-release gate (`make e2e`, local only)

Before tagging a release, run the macOS-VM E2E on a real Mac:

```bash
# from your project directory (boots the VM; verifies mount + testmanagerd + egress fail-closed)
make -C /path/to/augur e2e
# add a real in-VM build:
AUGUR_E2E_PROJECT=/path/to/app AUGUR_E2E_SCHEME=App make -C /path/to/augur e2e
```

This boots the macOS VM, checks the **virtiofs** workspace mount and **testmanagerd**
reachability, optionally runs **`xcodebuild test`** inside the VM, and re-proves the
**egress fail-closed** guarantee for the VM datapath (the macOS-VM variant of the
`container-e2e` assertions). It's local-only for the nested-virtualization reason above, and
because it needs Apple-signed IPSW/XIP that can't live in CI.

### Cutting a release (structural gate)

The `make e2e` gate above can't run in CI, so instead of *trusting* a human to remember it,
the release is **structurally** blocked until it passes. The *rationale* for these choices
(branch model, `VERSION`-not-tags, linear history off, accepted admin-bypass) lives in
[ADR-0009](docs/decisions/0009-release-gate.md); the operator flow is below. The pieces:

- **`VERSION`** (repo root) is the single source of truth for the version number. `augur
  version` reads it; **tags are the *output* of a release, never the input.** A checkout
  whose HEAD is exactly `v<VERSION>` reports the bare number; any other checkout reports
  `<VERSION>-dev+<sha>`.
- **Branches** (model B): `main` is the everyday branch (all existing CI runs here). The
  `release` branch is gate-passage-only and protected — a commit cannot reach it without a
  green `e2e/macos-vm` status (on it, or carried over from a merged-in parent — see the note
  below the steps).
- **`scripts/release-gate.sh`** runs `make e2e` on your Mac and posts its result as the
  `e2e/macos-vm` commit status. The status is issued **only** on exit 0, so it can't be
  faked or skipped.
- **`.github/workflows/release.yml`** fires on push to `release`, reads `VERSION`, **verifies the
  `e2e/macos-vm` status on the tag-target commit** (refusing to tag otherwise), and — if no tag
  `v<VERSION>` exists yet — creates the annotated tag and a GitHub Release. Bumping nothing, or a
  follow-up commit, is a safe **no-op** (collision guard). It boots no VM.

**One-time setup (human, admin):**

```bash
# 1. Create the gate-passage branch at the current released commit, then protect it.
git push origin main:refs/heads/release
gh api -X PUT repos/h1d3mun3/augur/branches/release/protection --input - <<'JSON'
{ "required_status_checks": { "strict": true, "contexts": ["e2e/macos-vm"] },
  "enforce_admins": true, "required_pull_request_reviews": null,
  "restrictions": null, "required_linear_history": false,
  "allow_force_pushes": false, "allow_deletions": false }
JSON

# 2. Create a fine-grained PAT scoped to this repo with ONLY "Commit statuses: write",
#    then store it in the login Keychain. Pass -w with NO value so the token is typed at a
#    hidden prompt (never in shell history or `ps`); -U lets you re-run this to rotate it:
security add-generic-password -U -a "$USER" -s augur-release-gate -w
```

**Releasing:**

```bash
# 1. Bump VERSION on main via a normal PR (e.g. 0.10.0 -> 0.10.1), get it merged.
# 2. On your Mac, check out the EXACT merged commit, then prove the E2E on it — so the status
#    lands on the commit that will be tagged (not on the pre-merge bump commit):
git checkout main && git pull --ff-only
scripts/release-gate.sh                 # runs `make e2e`; posts e2e/macos-vm=success on green
# 3. Fast-forward release to that (now-green) commit:
git fetch origin && git push origin origin/main:release
# release.yml then tags v0.10.1 and cuts the GitHub Release. Done.
```

Branch protection only lets a commit onto `release` if a green `e2e/macos-vm` status is satisfied
for it, so **you can't ship something the E2E never ran against.** One subtlety: GitHub carries
that satisfaction **through merge commits** — a merge commit whose merged-in parent has the status
is accepted even though the merge commit itself has none. So if you gate the *pre-merge* bump
commit, the tagged merge commit is a *different* SHA — content-identical for a
clean merge, but not literally the tested one. So **`release.yml` re-checks the `e2e/macos-vm`
status on the tag-target commit itself and refuses to tag otherwise** — you must gate the
**post-merge `main` tip** (step 2), or the release fails loudly. (`required_linear_history` is
deliberately **off**: `main` uses merge commits, which that rule would reject on the fast-forward.)

> **⚠️ Never hand-cut tags.** `git tag vX.Y.Z && git push origin vX.Y.Z` bypasses the gate
> completely: `release.yml` only fires on push to `release` (not on tags), and branch
> protection doesn't cover tag refs — so a manual tag ships **without** the `e2e/macos-vm`
> proof. Worse, it *shadows* the automated path — the next gated release carrying that
> `VERSION` hits the collision guard and no-ops, so that version can never be cut properly.
> A tag is the gate's **output**, never something you create by hand. Always release through
> the `release` branch (the flow above). (An admin can of course still bypass any protection
> deliberately; the gate's job is to stop an *accidental* skip, not a conscious override.)
