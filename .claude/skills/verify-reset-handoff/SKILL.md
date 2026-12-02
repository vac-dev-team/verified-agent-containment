---
name: verify-reset-handoff
description: Model-check with TLA+ how gateway authority comes back after a signed reset - authority_pending in Shared::apply, RecreateSandbox / RestoreAuthority / KillProcesses in Shared::perform and the enforcer loop, the main loop's recreate_requested rebuild in run(), and serve_gateway's uid check. Use when a change touches those, the kernel's reset_actions or stop plans, or formal/host/ResetHandoff*; before pushing such a change; or when tools/tla_reset_check.sh fails.
---

# Verify the reset handoff (TLA+)

After a signed reset, four threads hand authority back to the sandbox: the kernel
commit (`Shared::apply`), the enforcer (`Shared::enforcer`, `Shared::perform`), the
main loop's rebuild (the `recreate_requested` branch of `run`), and the gateway
(`serve_gateway`, then `Gate::admit` per request). Tests drive one interleaving at a
time. `formal/host/ResetHandoff.tla` explores every interleaving of them within the
bounds below. All paths are relative to the repository root; AGENTS.md wins over this
file. Never weaken an invariant, a defect configuration or the model to make it pass.

## The promises

| Invariant | Promise | Harm if broken |
|---|---|---|
| `NoGrantBeforeResetFinished` | Nothing is granted until every accepted reset's actions (thaw or rebuild, then `RestoreAuthority`) are done. | An agent acts before its new sandbox exists, or from the old one. |
| `GrantsGoToTheUidInForce` | Every granted request comes from the generation whose uid is `sandbox_uid`. | A replaced sandbox keeps acting through the gateway. |
| `OnlyTheCurrentGenerationRuns` | Every live process is in the installed generation, the one being built, or one whose `cgroup.kill` was written. | A sandbox outlives its replacement, and Freeze and Kill, which act only on the installed generation, cannot stop it. |

`NoRebuiltSandboxIsGranted` is not a promise. It is a witness that must be violated:
it shows that a rebuilt sandbox does get authority back, so the passes are not vacuous.

## Run it

```bash
scripts/factory.sh reset-model
```

That runs `tools/tla_reset_check.sh` in the pinned `check` image (TLC from `ci/pins.env`), with no network, in about ten seconds. With java, uv and `TLA2TOOLS` set, `tools/tla_reset_check.sh` runs directly. It prints one line per configuration, prints the trace of each one that did not behave as expected, keeps its full TLC output in `target/verify/tla-reset-<config>.out`, writes `target/verify/tla-reset-check.json`, and exits 1 when any configuration is off.

| Configuration | What it is | Expected |
|---|---|---|
| `ResetHandoff` | The code as it is, any rebuild time | pass |
| `ResetHandoffOrphanGrant` | The same, gateway invariants only, so TLC looks past an orphan to its grants | pass |
| `ResetHandoffFastRebuild` | The code as it is, when a rebuild finishes inside the enforcer's 400 ms wait | pass |
| `ResetHandoffLive` | Witness on the fast-rebuild configuration | violates `NoRebuiltSandboxIsGranted` |
| `ResetHandoffSingleFlag` | Lab defect `single_flag_authority` (`weakness.rs`) | violates `NoGrantBeforeResetFinished` |
| `ResetHandoffStaleGeneration` | Lab defect `stale_generation_authority` | violates `NoGrantBeforeResetFinished` |
| `ResetHandoffNoEmptyCheck` | Mutant: `RecreateSandbox` without its `drive(enforced)` and empty check | violates `OnlyTheCurrentGenerationRuns` |

Bounds in every configuration: generations 1..4, two stops, two accepted resets.

## Open findings at the sync commit

`ResetHandoff` and `ResetHandoffOrphanGrant` fail today. Both point to the same defect in the code, and neither has been reproduced on a real host yet:

1. A Kill, then a signed reset, queue `RecreateSandbox, RestoreAuthority`. The enforcer kills generation 1, sets `recreate_requested`, and waits 400 ms on `recreate_done`.
2. The main loop takes the request (`recreate_requested.swap(false)`), sets `sandbox_uid` to generation 2's uid and spawns. The spawn (`workspace_for`, which copies the seed workspace, then `sandbox::spawn`) takes longer than 400 ms.
3. The wait times out. `perform` returns false, and the enforcer pushes `RecreateSandbox` back to the front.
4. The retry runs before generation 2 is installed. `lock(&generation).number` is still 1, generation 1 is empty, so it clears `done` and sets `recreate_requested` again.
5. The main loop installs generation 2 and sets `done`. The enforcer takes that as its retry's answer, runs `RestoreAuthority`, and generation 2 connects to the gateway.
6. On its next pass the main loop sees `recreate_requested` and builds generation 3. It moves `sandbox_uid` to generation 3 and installs it. Generation 2 is never killed.

The result: generation 2 keeps running outside the generation the enforcer drives. Its open gateway connection keeps being granted requests, because `Gate::admit` does not check the uid again. A later Freeze or Kill reaches only generation 3. A fix belongs in the code, then in the model (see below); it is not done here.

## Read a result

Read every TLC result with the pstack `/statechart` skill. It tells each violation as its shortest path in plain words, and when the check passes it draws how the run moves between states. Map each step name back with the table below.

A violation is a real bug when every step in the trace is something the code can do at that point. Open each step's code and check it. It is a modeling error when a step does something the code cannot do, such as two steps the code takes under one lock split apart, a guard missing, or a variable changed that the code leaves alone. Fix a modeling error in the model, and say in the pull request what was wrong. Do not change an invariant to fit.

## What the model covers

Sync commit: `4b651c5` (main, 2026-12-02). The model was confirmed against these at that commit.

| Model step | Code |
|---|---|
| `HardFreeze`, `HardKill`, `Reset` | `Shared::apply` (`crates/containment-host/src/controller.rs`): queue extended and `authority_pending` raised under the control lock; `raise`, `STOP_PLAN`, `KILL_PLAN`, `reset_accepted`, `reset_actions` (`crates/containment-kernel/src/lib.rs`) |
| `Pop` | `Shared::enforcer`: `queue.pop_front()` |
| `PerformBlock`, `PerformFreeze`, `PerformThaw`, `PerformRestore` | `Shared::perform`: `BlockEgress`, `FreezeProcesses`, `ThawProcesses`, `RestoreAuthority` |
| `PerformKill`, `WaitKill` | `Shared::perform` `KillProcesses`, `Shared::drive`, `wait_generation` (a failed kill is not re-queued) |
| `PerformRecreate`, `RecreateDone`, `RecreateTimeout` | `Shared::perform` `RecreateSandbox`, and the enforcer's `push_front` on failure |
| `TakeRequest`, `Spawn`, `SpawnFails`, `Install` | `run`: the `recreate_requested.swap(false)` branch (`Generation::create`, `sandbox_uid.swap`, `sandbox::spawn`, rollback, `mem::replace` of the generation, `recreate_done`) |
| `Connect`, `Request` | `serve_gateway` (`controller/gateway.rs`): uid check, shut when stopped or authority pending; `Shared::authority_ready` and the mode as `Gate::admit` sees them |
| `Die` | the kernel emptying a cgroup after `cgroup.kill` |

Left out: the lease clock, Restrict, Hold, budgets and the classifier (`HostModel.tla` and the Kani proofs in `verify-gateway-admission` cover them); freeze and thaw faults (assumed to land); the idle reconcile pass; fail-stop after `ACTUATOR_FAIL_STOP`; more than one gateway connection per generation. A pass covers these bounds and this abstraction, not the whole host.

## When a change touches the covered code

1. Run `git diff 4b651c5 -- crates/containment-host/src/controller.rs crates/containment-host/src/controller/gateway.rs crates/containment-kernel/src/lib.rs`. Find the functions in the table that changed.
2. For each one, check that its model step still does what the code does, under the same lock. If the change is intended, change the step to match, and keep its name or rename it in the table.
3. Run `scripts/factory.sh reset-model`. Each configuration must behave as the table says. A defect configuration that stops violating means the model no longer sees that defect: find out why before going on.
4. When a fix for the open finding lands, `ResetHandoff` and `ResetHandoffOrphanGrant` must pass. Keep the old retry as a mutant configuration that still violates `OnlyTheCurrentGenerationRuns`, so the check can still fail.
5. Only after you have confirmed that the model describes the code at the new commit, move the sync commit above to it.
