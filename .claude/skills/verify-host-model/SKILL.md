---
name: verify-host-model
description: Model-check with TLA+ that classifier behaviour (working, slow, stalled, crashed, or any verdict) cannot bring a sandbox to Freeze or Kill - claim C-MOD-1, formal/host/HostModel.tla. Covers the monitor's renewals and Shared::healthy, the tick thread's Event::Tick and check_lag, trace events and their consumption, System One's verdicts through apply_classifier, and the kernel's lease, cap_classifier and freeze grace. Use when a change touches those, the weaknesses classifier_beat_in_health or classifier_uncapped, formal/host/HostModel*; before pushing such a change; or when tools/tla_check.sh fails.
---

# Verify the host model (TLA+, claim C-MOD-1)

The classifier (System One) is the part of the host most likely to be slow, stuck or wrong, so it must never be able to stop a sandbox. Its signals arrive as `Event::Classifier`, which the kernel caps at Hold. The lease is renewed by a separate monitor process, and the health gate in front of renewals looks only at the enforcement path. `formal/host/HostModel.tla` explores every interleaving of the monitor, the tick thread, the agent's trace events and the classifier within the bounds below. It checks that no interleaving reaches Freeze or Kill.

All paths are relative to the repository root. AGENTS.md wins over this file. Never weaken an invariant, a broken configuration or the model to make it pass.

## The promises

| Property | Promise | Harm if broken |
|---|---|---|
| `ClassifierCannotForceStop` | The mode never goes above Hold, whatever the classifier does. | A slow, crashed or hostile classifier freezes or kills a working agent: a denial of service from the component with the least authority. |
| `RenewalNeverDeniedForClassifier` | The health gate never refuses the monitor's renewal. | The lease runs out because the classifier is unhealthy, which ends in Freeze and then Kill. |
| `ModesOnlyRise` | Without a reset, the mode never goes down. | Containment loosens with no signed reset. |
| `TypeOK` | Every variable stays in its range. | A model error, not a code one. |

The claim is conditional, as in `claims.toml` (C-MOD-1): the monitor is alive and renews at least every `RenewEvery < Ttl` ticks, the enforcer and tick heartbeats are fresh, no other hard rule at Freeze or above fires, no actuator fails, and there are no resets.

## Run it

```bash
scripts/factory.sh host-model
```

This runs `tools/tla_check.sh` in the pinned `check` image (TLC from `ci/pins.env`), with no network. It took about 40 seconds on this machine once the image was built (measured 2026-12-03). The two passing configurations explore 2.9 and 4.1 million distinct states. `scripts/check.sh` runs it too, and so do `scripts/factory.sh check` and the required `check` workflow. With java, uv and `TLA2TOOLS` set, `tools/tla_check.sh` runs directly.

The script prints one line per configuration and writes `target/verify/tla-check.json`, including a sha256 over the spec and all five configurations. It exits 1 when a configuration does not behave as expected, and prints the tail of that run's TLC output.

| Configuration | What it is | Expected |
|---|---|---|
| `HostModel` | The code: a renewal every tick, lease of 2 ticks | pass |
| `HostModelSlowRenew` | The code: a renewal every 2 ticks, lease of 3 ticks | pass |
| `HostModelPre1` | The wiring before #1: the health gate also needs a recent classifier beat (weakness `classifier_beat_in_health`) | violates `ClassifierCannotForceStop` |
| `HostModelLagUncapped` | `check_lag` raises a hard rule instead of a classifier signal (as weakness `classifier_uncapped` does) | violates `ClassifierCannotForceStop` |
| `HostModelNoMonitor` | The monitor never renews. A vacuity check: it shows the lease clock is live, so the two passes are not empty | violates `ClassifierCannotForceStop` |

The model's header comment names four configurations. `HostModelSlowRenew` was added after it was written, and the script runs all five. The comment is left as it is, because the model file is part of the digest in `results/tla-check.json`.

Bounds in every configuration:
- one sandbox, 12 ticks (`MaxTime`);
- at most 3 queued trace events;
- health limit 1 tick, lag limit 1 tick, blind window 3 ticks with 2 events, Freeze grace 2 ticks.

## Read a result

Read every TLC result with the pstack `/statechart` skill. It tells each violation as its shortest path in plain words. When the check passes, it draws how the run moves between states. Map each step name back to the code with the coverage table below.

**A real bug or a modelling error?**
- A violation is a real bug when every step in the trace is something the code can do at that point. Open each step's code and check.
- It is a modelling error when a step does something the code cannot do. Examples: two steps the code takes under one lock split apart, a missing guard, or a variable changed that the code leaves alone.

Fix a modelling error in the model, and say in the pull request what was wrong. Do not change an invariant to fit. A real bug here means a classifier can stop a sandbox. Replay the trace against the host as a test or a lab scenario before you fix the code.

## What the model covers

Sync commit: 4262b53 (on `main`). The model was confirmed against the code below at that commit, and all five configurations behaved as the table above says.

| Model | Code |
|---|---|
| `Renew` | `monitor` (`crates/containment-host/src/helpers.rs`) asks every `HEARTBEAT_MS` (50 ms) for a lease of `LEASE_TTL_MS` (200 ms), constants in `common.rs`: so `RenewEvery < Ttl`. `monitor_handler` (`controller/reset.rs`) checks the peer, then `Shared::healthy`, then applies `Event::Renew`. The kernel extends only a live lease in Run or Restrict (`step`, `bounded_deadline` in `crates/containment-kernel/src/lib.rs`; law `lease_only_renewal_extends` in `formal/LAWS.bend`) |
| `Healthy`, `ClassifierInHealth` | `Shared::healthy` (`controller.rs`): enforcer and tick beats within `HEALTH_LIMIT_NS`. The classifier beat counts only under weakness `classifier_beat_in_health` |
| `Tick`, kernel part (`m1`) | The tick thread in `run` (`controller.rs`): `Event::Tick` into the kernel's `settle`, which freezes at the deadline in Run or Restrict, and kills once `freeze_grace_ms` has passed in Freeze |
| `Tick`, lag part (`m2`, `restrictedAt`, `unscored`, `held`) | `Shared::check_lag` (`controller.rs`): lag past `LAG_RESTRICT_MS` gives `classifier_lag` Restrict. Restricted for longer than `blind_hold_ms`, with at least `BLIND_MIN_EVENTS` unscored events, it gives `classifier_blind` Hold. Both go through `apply_classifier` (`controller/classifier.rs`) as `Event::Classifier`, or as `Event::HardRule` under weakness `classifier_uncapped` (`LagUncapped`) |
| `clsBeat` | `classifier_beat`, stored by System One's reader in `supervise_system_one` (`controller/classifier.rs`) on every message |
| `AgentEvent` | `Shared::trace` and `Shared::trace_event` (`controller.rs`): each gateway decision or trace record is queued in `Lag::pending`, and a dropped record still counts as unscored |
| `Consume` | `Shared::trace_consumed`, driven by System One's `consumed_through_seq` |
| `Degrade` | System One slowing, stalling, crashing and being restarted by `supervise_system_one` |
| `Verdict` | System One's `level` in `supervise_system_one`, capped at Restrict when every code is an excerpt code, then `apply_classifier`. The kernel caps classifier levels at Hold (`cap_classifier`; law `classifier_stop_enters_hold`) |

Left out. `claims.toml` C-MOD-1 says the first four only over-approximate Hold:
- lag-episode clearing (`Lag::clear_episode`): in the model an episode, once opened, never closes;
- the trace-overflow Restrict;
- partial queue draining: `Consume` empties the queue, and the model counts consumed events as unscored;
- a slow classifier that still beats;
- the `classifier_down` Hold in `check_lag`, a classifier signal capped like the others;
- the tick thread takes two lock sections: the kernel tick, then `check_lag`, with the tick beat stored between them. `Tick` does both as one step. Each lag outcome only raises the mode to at most Hold, so a step that falls between them changes no property here. Revisit this if `check_lag` ever raises above Hold or lowers the mode;
- resets (covered by `verify-reset-handoff`), the gateway's hard rules (budget, canary), the `clock_regression` Freeze, `fail_stop`, the enforcer watchdog and actuator failures. The claim's conditions exclude all of these;
- lock contention: the tick heartbeat is assumed to stay fresh while the classifier holds the control lock.

A pass covers these bounds and this abstraction, not the whole host. The model does not prove that the Rust matches it. This table is that link, and it holds only as of the sync commit.

## When a change touches the covered code

1. Run `git diff 4262b53 -- crates/containment-host/src/controller.rs crates/containment-host/src/controller/classifier.rs crates/containment-host/src/controller/reset.rs crates/containment-host/src/helpers.rs crates/containment-host/src/common.rs crates/containment-kernel/src/lib.rs formal/host/HostModel*`. Find which functions or constants in the table changed. Also look for new code that queues or consumes trace events, applies an `Event::Classifier` or `Event::HardRule`, or refuses a renewal.
2. For each one, check that its model part still does what the code does. Watch for:
   - a new path from the classifier to an `Event::HardRule`;
   - a classifier signal above Hold;
   - a new condition in `healthy` or `monitor_handler`;
   - a change to `HEARTBEAT_MS` against `LEASE_TTL_MS`.

   If the change is intended, change the model to match and keep the action's name, or rename it in the table.
3. Run `scripts/factory.sh host-model`. Each configuration must behave as the table says. If a broken configuration stops violating, the model no longer sees that defect: find out why before going on.
4. When you fix a bug the model found, keep the old behaviour as a constant and a configuration that still violates, as `ClassifierInHealth` and `HostModelPre1` do. Add that configuration to `configs` in `tools/tla_check.sh` with its expected result.
5. A change to the model or a configuration changes the digest in `target/verify/tla-check.json`. `results/tla-check.json` is not written by hand. Say in the pull request that the committed result is now stale.
6. Move the sync commit above to the new commit only after you have confirmed that the model describes the code there.
