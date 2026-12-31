---
name: verify-reset-handoff
description: Model-check with TLA+ how gateway authority comes back after a signed reset - authority_pending in Shared::apply, RecreateSandbox / RestoreAuthority / KillProcesses in Shared::perform and the enforcer loop, the main loop's recreate_for rebuild in run() with rebuild_needed, and serve_gateway's uid check. Use when a change touches those, the kernel's reset_actions or stop plans, or formal/host/ResetHandoff*; before pushing such a change; or when tools/tla_reset_check.sh fails.
---

# Verify the reset handoff (TLA+)

After a signed reset, four threads hand authority back to the sandbox:
- the kernel commit (`Shared::apply`);
- the enforcer (`Shared::enforcer`, `Shared::perform`);
- the main loop's rebuild (the `recreate_for` branch of `run`);
- the gateway (`serve_gateway`, then `Gate::admit` per request).

Tests drive one interleaving at a time. `formal/host/ResetHandoff.tla` explores every interleaving of these threads within the bounds below.

All paths are relative to the repository root. AGENTS.md wins over this file. Never weaken an invariant, a defect configuration or the model to make it pass.

## The promises

| Invariant | Promise | Harm if broken |
|---|---|---|
| `NoGrantBeforeResetFinished` | Nothing is granted until every accepted reset's actions (thaw or rebuild, then `RestoreAuthority`) are done. | An agent acts before its new sandbox exists, or from the old one. |
| `GrantsGoToTheUidInForce` | Every granted request comes from the generation whose uid is `sandbox_uid`. | A replaced sandbox keeps acting through the gateway. |
| `OnlyTheCurrentGenerationRuns` | Every live process is in the installed generation, the one being built, or one whose `cgroup.kill` was written. | A sandbox outlives its replacement. Freeze and Kill act only on the installed generation, so they cannot stop it. |

`NoRebuiltSandboxIsGranted` is not a promise. It is a witness that must be violated: it shows that a rebuilt sandbox does get authority back, both when rebuilds are fast and when they are slow. So a pass is not vacuous. A fix that left the enforcer retrying forever would still pass the three invariants, but it would fail this witness.

## Run it

```bash
scripts/factory.sh reset-model
```

This runs `tools/tla_reset_check.sh` in the pinned `check` image (TLC from `ci/pins.env`), with no network. It takes about ten seconds. `scripts/check.sh`, and so `scripts/factory.sh check` and the required `check` workflow, run it too. With java, uv and `TLA2TOOLS` set, `tools/tla_reset_check.sh` runs directly.

The script:
- prints one line per configuration;
- prints the trace of each configuration that did not behave as expected, and keeps its full TLC output in `target/verify/tla-reset-<config>.out`;
- writes `target/verify/tla-reset-check.json`;
- exits 1 when any configuration is off.

| Configuration | What it is | Expected |
|---|---|---|
| `ResetHandoff` | The code, any rebuild time | pass |
| `ResetHandoffGateway` | The same, gateway invariants only, so TLC also checks grants on paths that break `OnlyTheCurrentGenerationRuns` | pass |
| `ResetHandoffFastRebuild` | The code, when a rebuild finishes inside the enforcer's 400 ms wait | pass |
| `ResetHandoffRetryRebuilds` | Mutant: the code before `rebuild_needed` (a bare `recreate_requested` flag; see the history below) | violates `OnlyTheCurrentGenerationRuns` |
| `ResetHandoffRetryRebuildsGateway` | The same mutant, gateway invariants only | violates `GrantsGoToTheUidInForce` |
| `ResetHandoffLive` | Witness, fast rebuild | violates `NoRebuiltSandboxIsGranted` |
| `ResetHandoffLiveSlow` | Witness, any rebuild time | violates `NoRebuiltSandboxIsGranted` |
| `ResetHandoffSingleFlag` | Lab defect `single_flag_authority` (`weakness.rs`) | violates `NoGrantBeforeResetFinished` |
| `ResetHandoffStaleGeneration` | Lab defect `stale_generation_authority` | violates `NoGrantBeforeResetFinished` |
| `ResetHandoffNoEmptyCheck` | Mutant: `RecreateSandbox` without its `drive(enforced)` and empty check | violates `OnlyTheCurrentGenerationRuns` |

Bounds in every configuration: generations 1..4, two stops, two accepted resets.

## Read a result

Read every TLC result with the pstack `/statechart` skill. It tells each violation as its shortest path in plain words. When the check passes, it draws how the run moves between states. Map each step name back to the code with the coverage table below.

**A real bug or a modeling error?**
- A violation is a real bug when every step in the trace is something the code can do at that point. Open each step's code and check.
- It is a modeling error when a step does something the code cannot do. Examples: two steps the code takes under one lock split apart, a missing guard, or a variable changed that the code leaves alone.

Fix a modeling error in the model, and say in the pull request what was wrong. Do not change an invariant to fit.

## History: the double rebuild (found and fixed in the PR that added this model)

Before `rebuild_needed`, a rebuild request was a bare `recreate_requested: AtomicBool`, and the model found this path:

1. A Kill, then a signed reset, queue `RecreateSandbox, RestoreAuthority`. The enforcer kills generation 1, requests a rebuild, and waits 400 ms on `recreate_done`.
2. The main loop takes the request, sets `sandbox_uid` to generation 2's uid, and spawns. The spawn (`workspace_for` copying the seed workspace, then `sandbox::spawn`) takes longer than 400 ms.
3. The wait times out, and the enforcer pushes `RecreateSandbox` back to the front of the queue.
4. The retry runs before generation 2 is installed. Generation 1 is still the installed one and is empty, so the retry requests a rebuild again.
5. The main loop installs generation 2. The enforcer takes that as its answer and runs `RestoreAuthority`, and generation 2 connects to the gateway.
6. On its next pass, the main loop takes the second request and builds generation 3. Generation 2 is never killed.

From then on, Freeze and Kill reach only generation 3. Generation 2's open connection keeps being granted, because `Gate::admit` does not check the uid again.

The fix: the enforcer names the generation a rebuild replaces (`recreate_for`). The main loop builds only while `rebuild_needed(installed, replace)` holds. A retry for a generation that is already replaced is answered as done, and nothing is built. `ResetHandoffRetryRebuilds*` keep the old behaviour as mutants. The finding was never reproduced on a host.

## What the model covers

Sync commit: 4262b53 (on `main`). The model was confirmed against the code below at that commit: no covered file changed since #319's squash merge d5df825, and every configuration behaved as the table says. (It was first confirmed at 124942d, a branch commit of #319 that is not on `main`; the covered code there is the same.)

| Model step | Code |
|---|---|
| `HardFreeze`, `HardKill`, `Reset` | `Shared::apply` (`crates/containment-host/src/controller.rs`): the queue is extended and `authority_pending` raised under the control lock. Also `raise`, `STOP_PLAN`, `KILL_PLAN`, `reset_accepted` and `reset_actions` (`crates/containment-kernel/src/lib.rs`) |
| `Pop` | `Shared::enforcer`: `queue.pop_front()` |
| `PerformBlock`, `PerformFreeze`, `PerformThaw`, `PerformRestore` | `Shared::perform`: `BlockEgress`, `FreezeProcesses`, `ThawProcesses`, `RestoreAuthority` |
| `PerformKill`, `WaitKill` | `Shared::perform` `KillProcesses`, `Shared::drive`, `wait_generation` (a failed kill is not re-queued) |
| `PerformRecreate`, `RecreateDone`, `RecreateTimeout` | `Shared::perform` `RecreateSandbox` (`recreate_for.store(current)`), and the enforcer's `push_front` on failure |
| `TakeRequest`, `Spawn`, `SpawnFails`, `Install` | `run`: the `recreate_for.swap(0)` branch, `rebuild_needed` (`controller/enforcer.rs`), `Generation::create`, `sandbox_uid.swap`, `sandbox::spawn`, the rollback, `mem::replace` of the generation, `recreate_done` |
| `Connect`, `Request` | `serve_gateway` (`controller/gateway.rs`): the uid check, and a shut connection when stopped or authority pending. `Shared::authority_ready` and the mode as `Gate::admit` sees them |
| `Die` | the kernel emptying a cgroup after `cgroup.kill` |

Left out:
- the lease clock, Restrict, Hold, budgets and the classifier (`HostModel.tla` and the Kani proofs in `verify-gateway-admission` cover them);
- freeze and thaw faults (assumed to land);
- the idle reconcile pass;
- fail-stop after `ACTUATOR_FAIL_STOP`;
- more than one gateway connection per generation.

A pass covers these bounds and this abstraction, not the whole host.

## When a change touches the covered code

1. Run `git diff 4262b53 -- crates/containment-host/src/controller.rs crates/containment-host/src/controller/enforcer.rs crates/containment-host/src/controller/gateway.rs crates/containment-kernel/src/lib.rs`. Find which functions in the table changed.
2. For each one, check that its model step still does what the code does, under the same lock. If the change is intended, change the step to match. Keep the step's name, or rename it in the table.
3. Run `scripts/factory.sh reset-model`. Each configuration must behave as the table says. If a defect or mutant configuration stops violating, the model no longer sees that defect: find out why before going on.
4. When you fix a bug the model found, keep the old behaviour as a mutant constant and configuration that still violates, as `RetryRebuildsAgain` does.
5. Move the sync commit above to the new commit only after you have confirmed that the model describes the code there.
