# Breaking upgrades

## Lojix 0.29.9 — declared startup and store cutover

The Nexus and both clients move together. The service-manager launcher
translates `NOTIFY_SOCKET` into the Nexus's single typed startup argument.
The daemon reads no startup environment; it notifies systemd after
the startup inputs are applied and both sockets can answer. Launch
directories select the store and seed a fresh configuration; existing
desired configuration still governs the sockets. The reported store
path names the pinned Nexus's `lojix.matrix`; the separate manual reset
still names the old `lojix.memory` and is not part of startup. The installed clients
also work when invoked by a service without login variables. The launcher
and both clients share the positive in-progress frame deadline authored
in `data/config/lojix/exchange.json`. For ordinary generation queries,
use `QueryGenerations.ByNode`, `QueryGenerations.ByDeployment` or
`QueryGenerations.ByGeneration` and expect `GenerationsQueried`, not
the old `Query` and `Queried` heads.

For an authorized cutover:

1. Independently identify the stopped store's writer and, for a 0.28.3
   writer, whether it carries 0.26.20 jobs. Stop the writer before
   trial or conversion. Keep its executable and an untouched cold backup.
   Do not infer the writer from a shared Matrix identity or guess it.
2. Verify both declared tool paths on the activation targets. Declare
   the verified writer in `data/config/lojix/store-startup.json` for
   the cutover generation: `"Writer02620"`, `"Writer0283.NoRetainedJobs"`
   or `"Writer0283.Writer02620"`. The normal/current value is `null`
   (Datom `None`). Do not pass a writer to the service by hand.
3. Evaluate that generation's `services.lojix.storeStartupDatum` and
   use it unchanged as the second field of the pinned
   `lojix-inspect-store` request `TrialOpen.{ <cold-copy> <store-startup> }`.
   Check the trial report before any real activation. Do not use the
   reset unit for this upgrade. The trial applies the same typed startup
   as the launcher without running jobs or changing the original.
4. On the separately authorized activation, the new daemon upgrades on
   open and commits both target tools before outbox reconciliation, job
   resumption and readiness. Read back both tools and the carried jobs
   with the matching tools. After verification, declare the normal
   writer `null` and restart from that declared generation with the
   same tool paths. The previous executable applies only to the
   preserved cold backup, not the upgraded store.

## OpenCode testing module

Use `criomos.openCodeTesting` in place of `criomos.testing.opencode` or
`criomos.opencode-testing`.
The loopback address and port are now in
`data/config/opencode-testing/endpoint.json`; the binding and Tailscale
Serve mapping are unchanged. `node-services` is a library helper, not a
published NixOS module.

## Horizon fixed location

CriomOS reads the optional `horizon.node.fixedLocation` fact and configures
GeoClue's static source only when it is present. The four values describe the
declared fixed location: decimal latitude and longitude, then altitude and
accuracy in metres. They are not a measurement of a portable device's current
position.

Before realization, use a Horizon 0.9.0-or-newer producer and an externally
composed `horizon-definition.datom` that includes the trailing optional field
for every node. The retained legacy `proposal.datom` and pre-0.9 producers do
not carry this fact. Evaluate the materialized target first; after a successful
activation, verify GeoClue's static source and the consumer's resulting state
separately.

## Lojix 0.21.1 to 6.0.0

CriomOS pins one Lojix release for the Nexus, ordinary client, owner client,
offline migration tool, and daemon-free bootstrap. A 6.0 client cannot drive a
running 0.21.1 Nexus, so the crossing uses the bootstrap and migration tools
before the 6.0 owner client performs the live activation.

First run the pinned `lojix-bootstrap` with `BuildOnly`, an immutable CriomOS
revision, `CompleteHost`, the externally composed regular
`horizon-definition.datom`, and the target's configured remote builder. Keep
its private journal, GC root, and terminal evidence. Continue only after the
bootstrap returns `BootstrapTerminal.Succeeded`.

The old service's startup archive selects its pre-Nexus v5 store. Preserve the
archive and that source store, stop the old service, and make the 6.0 default
store path absent while retaining any previous file at that path for rollback.
Run `lojix-migrate-configuration <preserved-startup-archive> <default-store>`
from the pinned 6.0 offline tools. It copies the archive-selected source store,
adds the Nexus configuration to the copy, and validates the result; it never
modifies the source. Do not use `lojix-reset-store` for this crossing.

The 0.21.1 archive encoding may be unreadable by the 6.0 offline tool. If its
decode is rejected, preserve that archive unchanged and reconstruct an archive
with the pinned 6.0 `lojix-write-configuration`, using the exact public fields
from the installed service's `ExecStartPre` request and the preserved v5 source
store path. Migrate from that reconstructed archive. Do not guess a field or
replace the v5 source.

Start the pinned 6.0 `lojix-nexus` under the declared service identity and wait
for its `LojixNexusReady` announcement. Use the matching owner client to submit
the same immutable `CompleteHost` revision with `ActivateNow`, then use the
matching ordinary client to query that deployment until it is terminal. A
bootstrap `BootOnce` only installs and arms a boot generation; it does not make
the candidate the live system and is not the no-reboot activation witness.

When a temporary 6.0 Nexus bridges the first activation, the managed
`lojix.service` can initially fail because the bridge still owns the store and
sockets. Let the activation finish, stop only the known temporary bridge, and
wait for the managed service's configured restart to acquire them. Once the
managed service reports `LojixNexusReady`, repeat the identical immutable typed
deployment to obtain a clean terminal receipt. Preserve the first deployment's
failure receipt as evidence of the partial activation.

After a successful terminal reply, verify that the persistent system profile
and `/run/current-system` identify the produced closure, the declared
`lojix.service` runs `lojix-nexus`, both sockets answer through matching 6.0
clients, and the migrated default store is retained. Stop on any partial state
or terminal failure. This crossing neither resets a store nor reboots.

## ChatGPT Desktop vendor-boundary Home consumer

This consumer advances CriomOS-home to
`c025a681df31d55b9035364c01e2f6c8d7b59c1c`. It restores ChatGPT Desktop's
vendor-private resource tree and bundled Core, removing the Desktop-specific
crossing into the persistent `codex-remote-control` owner. The owner remains
an independent Home service for normal Codex terminal and phone control.

This successor removes the generated ChatGPT patcher bytecode left in the
prior rollback candidate; deploy no earlier rollback candidate.

First realize CriomOS's materialized
`homeConfigurations.<user>.activationPackage` through an immutable typed Lojix
user-environment request. Realization alone does not change the profile or
running services. Activation is separately authorized and must not start,
restart, or otherwise mutate a GUI application or user service by hand.

Before any activation, compare the candidate and current generated
`codex-remote-control.service` bytes and their embedded Codex store paths. If
they differ, activation may replace the persistent owner and must be deferred
until a continuity-independent operator can safely perform it with no
in-flight managed turn. If they are byte-identical, the owner has no declared
unit change from this crossing; activation remains a separate action. A fresh
Desktop launch after activation loads the vendor-private package.

## Flow identity helper Home consumer

CriomOS consumes CriomOS-home
`3e4e7a9bf96f1ab4d1cc59539aaab51ed61c2b96`, whose locked Harness input is
`d022427938c0925e55e23dfb2d7ba470bbfea3c1`. Claude parent flows now require
the explicit `flow-id claude --flows-root /absolute/flows-root --parent-session
UUID` form, accept only canonical lowercase RFC 4122 UUIDv4 or UUIDv5 parents
with RFC 4122 variant, and begin with the parent's first six literal hexadecimal
characters. Private Claude markers retain uuid-v4 or uuid-v5. The user-environment deployment
output remains this consumer's materialized
`homeConfigurations.<user>.activationPackage`; do not substitute a standalone
Home configuration. Deploy only the pushed immutable CriomOS revision through
an explicit Lojix `UserEnvironment` request, then separately witness the
profile and executable path.

## Orchestrate 0.26.0 Home consumer

This consumer advances CriomOS-home to `0530bcd80cce53bcd876f9ecf5947ed43698a2b4`
and follows its immutable Orchestrate
`dadd537bbd2ed2ffc5260fffc5735f9f020cc774` pin. The Home unit remains the
sole declarative owner of the zero-argument `orchestrate-nexus` process and
its standard XDG state and socket paths; do not edit or restart the unit by
hand as a substitute for a Home generation activation.

The 0.26 WireContract replacement is breaking for both sockets. Follow the
Home upgrade record: stop the old Nexus only under approved activation
authority, run the candidate preflight against the same state root, proceed
only with zero legacy rows, and activate the matching clients and Nexus
together. Its Sema schema/families are unchanged, so rollback is the preceding
immutable Home generation with its matching 0.25 wrappers—not a store copy or
a mixed-client restart.

This is the canonical CriomOS procedure for breaking Lojix deployment
contracts. Producer and consumer source remains authoritative for the
contract; this file records only the crossing order, gates, and recovery
boundary. Correct this procedure from evidence before any retry after a
failure or partial activation.

## primary-99n — remove Agent Intercom node-service gates

Deploy only after the consumer chain uses Horizon
`c70915eb550f729996e0921069b34d7844c9b2e9` (0.4.0), Goldragon
`5bc563bf9507b65a8b6ab5cf537ee6413a96a4ca`, and Lojix
`33b8b6b7e5f893278a27c77130e8542072addda0`; the latter pins the new
Horizon schema. This revision pins CriomOS-home
`ed6832cf59b492601b3cdff4710751b8d1b02832`. Neither consumer provides a
compatibility path for the removed proposal values: Agent Intercom wrappers
are independent of node services, while Edge and metal retain ownership of
graphical facilities.

Evaluate the immutable source through Lojix's materialized inputs before a
realization. Stop on a producer/consumer revision mismatch; do not restore the
removed values or introduce a renamed composite. Activation remains a separate,
authorized Lojix action.

## Claude Remote Control working root

This revision consumes the CriomOS-home contract that requires every enabled
Claude Remote Control owner to declare an explicit, absolute working root
outside its home directory. CriomOS supplies the approved `/home/li/primary`
root only for li's concrete Home projection; it does not infer a root for any
other Horizon user. Before a later authorized activation, materialize the
target's user projection and stop if another local enabled owner lacks its own
explicit trusted root.

## Materialized Home deployment output

Home user-environment deployments must use CriomOS's materialized
`homeConfigurations.<user>.activationPackage` output.  It carries the
Consumer's concrete user policy, including li's approved Claude Remote Control
working root; do not substitute a standalone CriomOS-home configuration.

## UserEnvironment deployment 190 partial-activation gate

Deployment 190's `ActivateNow` failed. A failed user-environment activation
can leave the Home profile, generated user units, or the live service changed
while the Lojix ledger does not describe completed convergence. Treat this as
an unresolved partial-activation boundary, not as evidence that any one of
those surfaces did or did not change.

Before any repair, rollback, retry, or later activation, separately preserve
and compare all of the following for deployment 190:

1. The current Lojix ledger record, including deployment identity, terminal
   state, and the `Current` generation if one is recorded.
2. The resolved Home profile and generation.
3. The candidate and current generated Codex user-unit bytes, together with
   the Codex store path embedded by each unit.
4. The live unit's `ExecStart` and PID.

Any disagreement between these independent surfaces is partial activation.
On such a disagreement, do not manually repair the profile, roll back, or
submit a superseding activation. Retain actionable failure evidence before a
new decision: the deployment and substep identity, command identity, exit
status, and either redacted stderr or a retained journal reference and digest.

Rerun the candidate/current Codex unit continuity gate after collecting that
evidence. If the unit bytes differ, the activation must be performed by a
continuity-independent operator who has no in-flight managed turn. Byte-equal
units only clear this continuity gate; they do not establish profile, ledger,
or live-process convergence.

Current limitation: this upgrade record does not contain deployment 190's
ledger values, resolved profile/generation, generated-unit bytes and embedded
paths, live `ExecStart`/PID observation, or retained failure payload. It
therefore makes no claim about which surface changed and does not authorize a
repair, rollback, or activation.

## Immutable source chain

- [Lojix 0.19.0](https://github.com/LiGoldragon/lojix/tree/0105f8d8f18dd91291e0a0fbe828e84ceda65714)
  is producer revision `0105f8d8f18dd91291e0a0fbe828e84ceda65714`.
- [CriomOS main](https://github.com/LiGoldragon/CriomOS/tree/02ac43b193efd7ee542ab1a4d0594c76292edc53)
  is consumer revision `02ac43b193efd7ee542ab1a4d0594c76292edc53`; its
  `flake.lock` pins that producer.
- The required predecessor crossing is [Lojix
  0.18.0](https://github.com/LiGoldragon/lojix/tree/edbb53aab003a071ffbb0f6643e8d29c0bf9b691)
  at `edbb53aab003a071ffbb0f6643e8d29c0bf9b691`, consumed by [CriomOS
  `a4322cd`](https://github.com/LiGoldragon/CriomOS/tree/a4322cd144821119936283339b1bc5926b97a738).

Use only pushed immutable revisions. The deployment proposal, target
transport, builder, selector, backend, and caller authority come from the
configured deployment interface; they are not inferred from a host, cluster,
or user name.

## Typed Lojix stages

Use the owner-only typed `meta-lojix Deploy.Host` interface and observe with
ordinary `lojix`; admission is not completion. The exact positional request
is defined by the [Lojix contract](https://github.com/LiGoldragon/Curriculum/blob/main/skills/lojix.md).

| Host action | Meaning | Durable effect |
| --- | --- | --- |
| `Evaluate` | Evaluate the selected output. | No copy or activation. |
| `Realize` | Realize the selected closure. | No copy or activation. |
| `SetBootProfile` | Copy, set the system profile, and run `boot`. | Persistent boot profile; 0.19 clears EFI default and one-shot overrides. |
| `ActivateNow` | Copy, set the system profile, and run `switch`. | Live/profile convergence; 0.19 clears EFI default and one-shot overrides. |
| `TestActivation` | Copy and run `test` without setting the system profile. | A live test effect; never use for a self-hosted controller crossing. |
| `ScheduleBootOnce` | Use the target-owned transient boot-once path. | `loader.conf` supplies the actual candidate entry; the current entry remains the persistent fallback and the candidate is one-shot. |

User-environment actions (`Realize`, `SetProfile`, `ActivateNow`) are a
separate typed surface and do not establish host-system convergence. For every
accepted request, query by deployment or event log until a terminal
`Succeeded`, `Rejected`, or `Failed` record exists.

## 0.17.5 to 0.18.0 startup crossing

This crossing is part of the controller upgrade path. The writer changed from
ten positional fields to nine: `effect_timeout_seconds` was removed, and
production remains `NoTestDefaults`. The candidate system must run its new
writer before starting its daemon; do not reuse an old startup archive. The
existing Lojix store schema is compatible for this crossing, but a schema
mismatch is a stop condition, not a reset invitation.

For a self-hosted controller, use one owner `Deploy.Host` `ActivateNow` under
the old daemon's PID-1-owned transient unit. `TestActivation` is unsafe here:
it runs a foreground test, can stop the old daemon cgroup, and has no detached
self-switch recovery or durable terminal adoption.

## 0.18.0 to 0.19.0 boot-authority crossing

Lojix 0.19 makes generated `loader.conf` the sole persistent boot authority.
Normal `SetBootProfile` and `ActivateNow` clear both EFI default and one-shot
overrides. `ScheduleBootOnce` and bootstrap preserve the actual current entry
as the persistent fallback and obtain the candidate from generated
`loader.conf`; they do not derive an entry from a generation number.

Cross the self-hosted controller as follows:

1. Read-only preflight: verify the exact immutable producer and consumer
   revisions, the configured proposal and transport, the typed selector and
   backend, store compatibility, daemon health, and absence of unrelated
   nonterminal work. Evaluate and realize the exact source before activation.
   Stop on any mismatch or missing authority.
2. Submit the first `ActivateNow` for that same immutable source through the
   old 0.18 supervisor. It must be a self-targeted host action so its
   PID-1-owned transient survives the daemon restart. Do not use
   `TestActivation`, `ScheduleBootOnce`, a script, or a manual boot command.
3. The practiced bridge may live-switch the target to 0.19 and then
   terminally fail only at the old supervisor's legacy guard for its
   synthesized `nixos-generation-N.conf`. Stop immediately. Do not retry or
   infer success from the new daemon being alive.
4. Verify the exact partial state independently: (a) the durable Lojix
   deployment and terminal failure stage/reason, (b) the realized closure and
   persistent system profile, (c) `/run/current-system` and the active 0.19
   daemon/startup archive, and (d) `loader.conf`, the actual hash-named BLS
   entry, EFI default, and EFI one-shot state. Preserve the transient journal.
   The bridge is eligible for continuation only when 0.19 is healthy and the
   failure is exactly that legacy synthesized-entry guard. Any other failure,
   mismatch, or unknown state stops the crossing.
5. Only after that exact gate, submit one new `ActivateNow` through the healthy
   0.19 supervisor, reusing the same immutable source. Observe it to terminal
   success. The 0.19 activation clears EFI default and one-shot overrides so
   `loader.conf` is again the sole authority; no reboot is implied.

Completion requires independent postconditions:

- Live: the active daemon is 0.19 and `/run/current-system` resolves to the
  exact selected closure.
- Profile: the persistent system profile resolves to that same closure.
- Boot: the selected hash-named entry is the `loader.conf` default, exists in
  the BLS directory, and both EFI default and one-shot overrides are clear.
- Ledger: the second deployment has a terminal success/`Current` record; the
  first bridge record remains retained as failed evidence.

These are separate witnesses. A healthy process, profile, or boot listing does
not establish the Lojix ledger result. No rollback, retry, reset, garbage
collection, reboot, or emergency runtime mutation is inferred after a partial
activation; obtain the required authority first.

## Practice corrections

- The earlier long closure copy exhausted the old effect timeout and was
  reported as `BuilderUnreachable`. Treat a copy failure as a terminal stage:
  inspect exact target closure validity and transport evidence, and never
  assume incomplete transfer residue is reusable.
- A self-host `TestActivation` can kill the supervisor's foreground cgroup
  without a recoverable terminal record. It may also have applied part of the
  candidate's live effect while leaving the persistent profile and boot
  selection unchanged. Stop; preserve its journal; then inspect the Lojix
  record, `/run/current-system`, the persistent profile, affected units, and
  systemd-boot's `loader.conf`/EFI default/one-shot state separately. Do not
  retry `test`, manually activate a subset, reset state, or apply a runtime
  hot fix. The self crossing is `ActivateNow` in a PID-1-owned transient unit.
- A ClaviFaber producer/consumer request-shape mismatch failed after a live
  switch. Verify the immutable producer pins and decoder shape in the complete
  closure before activation; after any activation failure, inspect live,
  profile, boot, and ledger state separately.
- BLS entries are hash-named and discovered from generated `loader.conf`.
  Never synthesize or search for `nixos-generation-N.conf` during the 0.19
  procedure.

## Repository facts

- [CriomOS deployment ownership](AGENTS.md)
- [CriomOS convergence invariants](ARCHITECTURE.md#deployment-convergence-witnesses)
- [CriomOS 0.19 pin](flake.lock)
- [Lojix 0.19 boot contract](https://github.com/LiGoldragon/lojix/blob/0105f8d8f18dd91291e0a0fbe828e84ceda65714/src/schema_runtime.rs)
- [Lojix 0.18 bridge implementation](https://github.com/LiGoldragon/lojix/blob/edbb53aab003a071ffbb0f6643e8d29c0bf9b691/src/schema_runtime.rs)
