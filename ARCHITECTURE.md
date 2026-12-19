# ARCHITECTURE — CriomOS

The host OS for the sema ecosystem. NixOS-based. Boots into a
pre-configured environment where criome, forge, and sundry
nexus daemons run as the user-space layer.

> **Scope: today, not eventually.** "criome" here is today's daemon
> (sema-ecosystem records validator) — see the criome repository's
> `ARCHITECTURE.md`. CriomOS is **named after**
> the *eventual* Criome — the universal computing paradigm in Sema
> — but CriomOS today is pre-duct-tape: a NixOS-targeted host that
> uses transitional shims (ClaviFaber for key generation, Lojix for deploy,
> etc.) where eventual Criome's substrate will later sit. Eventually the OS is
> written in Sema; ClaviFaber-shaped shims
> are obsoleted by Criome's quorum-signature multi-sig system at
> that point. See the workspace architecture's "Workspace vision and intent"
> section.

CriomOS is **the consumer of forge**, not a member of the criome
runtime. Lojix materialises CriomOS configurations.

This repo doubles as the **CriomOS-cluster meta-repo** — it
hosts the symlink farm under `repos/` that exposes lore + the
CriomOS-cluster siblings
(CriomOS-home, CriomOS-emacs, horizon-rs) and the deploy/support crates
(lojix, brightness-ctl, clavifaber). `nix
develop` / direnv entry refreshes the symlinks.

## Role

A coherent platform target: the sema-ecosystem assumes a Unix
filesystem, systemd, a working nix-store, blake3 in scope, etc.
CriomOS provides those guarantees and folds in project-specific
modules (criome service, nexus service, arca
mountpoint, …).

## What this repo defines

The host OS as nix flakes. Detailed design lives in
[`docs/`](docs/):

- `docs/GUIDELINES.md` — module authoring conventions.
- `docs/NIX_GUIDELINES.md` — nix idioms specific to this OS.
- `docs/ROADMAP.md` — feature staging.

The configuration substrate is the lojix-projected `horizon` input,
the target `system` tuple input, the deployment-shape input, and the
NixOS modules in this repo.

CriomOS consumes the Home-owned `flow-id` parent helper only through the pinned
CriomOS-home input. Claude identity derivation remains Home/Harness behavior:
it requires a canonical lowercase RFC 4122 UUIDv4 or UUIDv5 parent session
with an RFC 4122 variant and starts with its first six literal hexadecimal
characters; private markers retain the UUID version.

CriomOS is network-neutral. Cluster node names are data flowing through
Horizon, never control-flow predicates inside the Nix engine. Modules may
render a node name as a hostname, identity, path component, or diagnostic
label, but role decisions must come from Horizon capabilities such as
tailnet client/controller or large-AI provider roles.

Router nodes treat local access as the recovery path during upgrades.
The primary LAN bridge accepts USB Ethernet adapters by driver family;
missing USB devices do not hold boot or network-online, and hotplugged
USB Ethernet devices join the bridge when they appear. A
Horizon-declared backup wireless interface runs as an independent
hostapd service bound to its device unit and triggered by a udev
`SYSTEMD_WANTS` rule, so missing USB Wi-Fi leaves the primary router
online and plugging the adapter in later starts the backup AP. Router network services avoid automatic restart-on-switch so
a new generation does not casually drop the live management path; reboot
or an explicit operator restart applies changed network policy.

A large-AI node may additionally carry a sturdy backup admin network
built from attached USB devices: a USB Wi-Fi adapter serves a backup
access point and a pair of USB Ethernet adapters form a master router
interface. This backup runs at system level on plain
`systemd-networkd` with simple DHCP and forwarded DNS, deliberately
independent of the main kea / dnsmasq / hostapd stack so a switchover
cannot take it down. The backup devices stay optional: their absence
must not fail router networking, and devices plugged in after boot are
configured when they appear. The backup access point's SSID and
passphrase are secrets held through sops-nix, never in plaintext
source.

Deploying to a large-AI node (Horizon role `large-ai-node`,
`NodeService::LargeAi`) must preserve that node's network
connectivity. A live `Switch` restarts hostapd and dnsmasq and drops
the management connection, so until console or out-of-band access and
operator sign-off exist, use the safe `BootOnce` / boot-mode
activation path rather than `Switch`, and avoid staging an unverified
generation for an unintended reboot. A full-OS deploy updates the
production CriomOS flake lock before deploying the node. Role
decisions name the role, not the host: references that should be
role-level are stated against `large-ai-node` rather than a concrete
node name.

Large-AI provider nodes serve the shared model catalog through
llama.cpp's router mode. The deployed llama.cpp package is part of the
model compatibility contract: listing a model in the catalog is not
enough unless the serving binary can read that model's GGUF architecture
and chat template. Gemma 4 entries require a llama.cpp generation with
`gemma4` architecture support, currently carried by the Strix Halo
package override at b9404 or newer.

Large-AI model identifiers include quantization when multiple variants of
the same base model are deployed. The shared catalog may keep legacy
aliases, but new variants use names such as `gemma-4-26b-a4b-bf16`,
`gemma-4-26b-a4b-ud-q4-k-xl`, and `gemma-4-26b-a4b-ud-q8-k-xl` so
clients can choose the quality / speed / residency trade-off explicitly.
The large-AI model inventory carries the multimodal Gemma family — the
dense maximum-quality model and the MoE fast model — at `bf16` with an
`f16` vision projector, and exposes several quantization variants as
separate selectable models in the llama-server router, each named by
quant in its model id and sharing one vision projector per base model
so a client picks quality versus speed. Local Pi and agent sessions
select these as a local provider. The catalog prefers one curated
best-and-latest model per capability over near-duplicates, even though
candidate models may be prefetched freely and need not run
simultaneously. Video speech-to-text is tiered: the best path runs on
the large-AI node, with a smaller local model for weaker machines.

Heavy node work runs where the data already lives. Model prefetch,
fixed-output hash discovery, large builds, and evaluations run on the
node that holds the model files — the large-AI node itself — never on
an operator workstation or a coordinating machine. Node NixOS
configurations build and realize on the target node (or its configured
remote builder); coordinating machines evaluate only, because realizing
a model-bearing closure elsewhere would drag tens of gigabytes of model
data onto the wrong store. Large fixed-output model downloads and hash
discovery run on the node over its wired LAN as durable, target-side
systemd work with a target-side periodic monitor, surviving SSH drops.
Quantized variants install through the large-AI model inventory deploy
path; disruptive promotions launch as durable transient systemd units.

### Node feature: VM-based testing

CriomOS carries a node feature for VM-based testing, and the choice of
the best Linux VM technology for it is owned by CriomOS. The feature
provides a real display / GPU / DRM-capable VM rather than a headless
one — headless wlroots lacks `wlr-gamma-control`, so it cannot exercise
the visual surfaces under test. The VM is Nix-native, CI-automatable,
and interactively viewable, so a test can launch the real application,
run the component, and observe the actual visual effect — theme,
warmth, brightness — while watching for freezes and errors. `chroma`
is the first target; the test sandboxes run via systemd on a node such
as the AI node.

The VM-testing feature carries a per-node GPU-passthrough option (VFIO
GPU passthrough, used for the gamma visual test). Passthrough is
disabled on an AI node, whose powerful GPU must not be monopolized by a
`vfio-pci` passthrough: the AI node runs the non-gamma harness and the
routed test VM, while the gamma passthrough test runs on a node where
passthrough is acceptable.

### Node feature: website hosting

CriomOS provides a website-hosting node service so a source can be
rendered and served from a node. The service supports multiple renderer
variants; the standard default is a markdown-based static site in the
Jekyll mould. The implementation is held to the most reliable and
secure approach. This is the first concrete role for a low-trust cloud
node such as `doris`.

### Node secrets, auth, and privileged access

Node secrets live in declarative secret stores, never in plaintext
source or logs. A randomly generated, human-readable backup Wi-Fi
password is stored through sops-nix. An AI node enforces its API auth
with a gopass-fed token: the node's API-key file and the client
wrappers read from the same gopass entry, and a mint tool generates the
token and writes it to that gopass path.

Deployment transport is owned by each Lojix request. The request supplies and
Lojix validates the exact SSH destination; `root@…` is permitted only when it
is explicitly supplied, never selected as a platform default. Authentication
material is separately configured for the service when needed and is not a
cluster- or user-derived module constant.

### Battery care and bare-metal gating

A laptop-class node keeps ThinkPad battery-care charge thresholds
enabled for ordinary use, preferring a 75–80 percent conservation
window over routine full charging. Synthetic bare-metal firmware-gating
work stays generic, avoids unrelated unfree firmware, and is verified
with constrained Nix checks.

### Deployment convergence witnesses

The source revision, evaluation result, realized build closure, selected
profile, running system, and persistent boot entry are separate convergence
realities. A terminal witness for one does not establish any of the others;
deployment completion requires independent terminal evidence for every
applicable surface and explicit reporting of mismatches.

### Deployment-agnostic OS layer

CriomOS is deployment-agnostic. Deployment specifics — which host, which user,
whether a service runs at system or user level, and how a remote deploy
authenticates — do not belong hard-wired in the OS layer; hard-wiring such a
specific into a CriomOS module is a defect. This generalizes the network-neutral
rule above from node names to every deployment fact: cluster, node, user, and
deployment identity enter as projected data (Horizon and the per-deploy flake
inputs), and modules render that data rather than baking an operator name, a
cluster-proposal source, a trust mode, or a credential path as a literal.

The Lojix service is explicitly configured when enabled: its service account,
socket paths and modes, state directory, exact store path, startup archive
path, daemon identity, and optional SSH-agent socket
are all supplied by `services.lojix`. The module has no default account,
socket, store, credential socket, target, or transport route. It exports the
two configured client socket paths through `LOJIX_ORDINARY_SOCKET` and
`LOJIX_OWNER_SOCKET`; clients have no runtime fallback location.

The Nexus is `Type=notify`: it says READY once both sockets are bound. The
paths of `loginctl`, `systemd-run` and `bash` on the activation target are the
options `services.lojix.targetTools.{loginctl,systemdRun,bash}`, which have no
default; their values are data in `data/config/lojix/target-tools.json`, read
where the service is declared for hosts. The oneshot `lojix-target-tools.service`,
ordered after the Nexus and restarted with it, sends each value through the
owner socket (`lojix-meta SetTargetTool`), once each, and requires each answer
to be `TargetToolSet`. It then reads them back (`ReadTargetTools`), which writes
nothing, and requires the readback to equal the last answer, compared whole and
never searched. A failure fails the oneshot, not the Nexus. These tools are
for effects on a target. The daemon still gets its own launcher tools on
PATH from the Lojix package; the host continues to declare its service PATH.

Deploy requests, not the OS module, own the exact Nix-store URI, SSH
destination, input mode, output selector, activation backend, and optional
builder specification. The selected Lojix backend is the only place that may
contain platform activation command details.

A production node's lojix daemon likewise carries no baked test-op fixture. The
`lojix-daemon` module emits `NoTestDefaults` for the daemon's startup
`ConfigurationWriteRequest`, so `test_defaults` lowers to `None`: a bare
`(Check …)`/`(Run …)` against an on-host daemon is rejected with
`NoTestDefaults` rather than silently building a per-node baked test cluster. A
test fixture — the `test_flake` and its cluster, host, and mode — is supplied
only by the test invocation that runs the op, never per-node in this module.
This instances the deployment-independence discipline (the `micro-components`
skill: test clusters and fixtures are the sole exception and live only in test
code), and uses the versioned Lojix startup configuration shape.

### Stopped-daemon Lojix v4 store reset

Lojix v4 deliberately refuses older stores. There is no migration or
legacy-resume path, and daemon startup never deletes data. The separately
started `lojix-reset-store` systemd service conflicts with `lojix-daemon` and
passes only inline `(ResetStore)`. The service supplies the generated startup
archive as `LOJIX_CONFIGURATION`, and the binary obtains the configured store
only from that archive; neither component derives a basename from the state
directory or accepts a caller-provided store path.

The reset binary accepts exactly one pathless inline reset object, never a raw
path, file, or flag. Its archive and configured target must be regular,
non-symlinked, and safe; only recognised pre-v4 Lojix schemas are removed and
recreated. A v4 store returns `AlreadyCurrent` without deletion. Protocol
sidecars are mechanically derived only after the pre-v4 proof. It never
names, follows, or modifies a Spirit database. Repeating a reset of a v4 store
is safe; it produces another empty v4 store. This operation is manual and is
not part of normal service startup.

### Direction: the LojixOS split

A planned rename-and-configuration split moves the generic OS substrate
into `LojixOS`, leaving CriomOS as a per-deploy configuration crate
holding a thin NOTA data tree that lojix precompiles into binary
config. Per-node configuration is declared in the Horizon cluster data.
Cloud-node OS images live in CriomOS as a minimal cloud-node profile,
built declaratively with an image builder — not by snapshotting a
converted running droplet — and content-sized to boot fast on the
smallest sensible droplet. CriomOS owns the image definition and the
provider-format build; the cloud daemon owns snapshot-id selection and
provisioning, referencing the image by id and never holding the image
definition itself.

## Boundary with CriomOS-home

Agent Intercom is local-only and does not consume a Horizon node service. Its
distinct wrapper commands are available independently of node capability data;
ordinary `codex` and `claude` remain owned by their matching user profiles.
Edge owns portals and accessibility; the existing Edge and metal machinery owns
graphical input capability and device setup. A non-Edge node receives none of
that graphical substrate. Agent Intercom declares no listener, forwarding rule,
system socket, identity, authorization record, ownership transport, credential,
OAuth, pairing, or private input. `broker.sock` remains user-local in the
matching Home profile.

CriomOS-home owns the user broker, Pi/Codex/Claude/OpenCode adapters, core and
orchestrator packaging, MCP/plugin registration, normal wakeable launchers, and
all command-family behavior. `codex` is the pinned upstream CLI, with the
native Home approval and full-access sandbox defaults; callers may set explicit
Codex flags when they need a different policy. `codex-remote` explicitly
attaches to the persistent local app-server and preserves upstream remote
working-directory behavior unless the caller passes `--cd`. `coi` and
`cci --dangerously-skip-permissions` remain Agent Intercom commands. `codex-raw`
and `direct-codex` are not published; Claude's separate recovery commands are
unchanged.

ChatGPT Desktop is a vendor-private Home package on eligible graphical
profiles. Its packaged vendor resource tree, including its bundled Core, is
not wired to `CODEX_CLI_PATH`, the canonical Codex package, or
`codex-remote-control`. Desktop therefore does not own, configure, or attach to
the persistent Codex owner.

`codex-remote-control` is independently the Home-managed persistent owner for
the normal Codex terminal and phone-control path. Its lifecycle and control
socket are not a Desktop integration contract. CriomOS supplies declarative
packages but does not claim that ChatGPT Desktop, Computer Use, or Mobile
Control is activated or wakeable.

NixOS-level capabilities live here. Home Manager profile selection, user
packages, and desktop-owned configuration live in CriomOS-home. Cluster, node,
user, and deployment identity all enter through lojix-projected inputs; CriomOS
modules render those projected facts and never branch on concrete cluster or node
names. Swap and compressed-swap policy for a node is authored as cluster data,
projected through Horizon, and rendered here into NixOS swap / zram options.

## What this repo does not define

- Sema, signal, or any application-layer record kind.
- The criome daemon, forge daemon, or any sema-ecosystem
  binary.
- The deploy orchestrator — that's `github:LiGoldragon/lojix`.

## Status

CANON. Active host platform.

## Cross-cutting context

- Workspace contract: lore's `AGENTS.md` (symlinked at `repos/lore/`).
- Project-wide architecture: criome's `ARCHITECTURE.md`.
- CriomOS membership in the broader workspace:
  workspace's `docs/workspace-manifest.md`.
