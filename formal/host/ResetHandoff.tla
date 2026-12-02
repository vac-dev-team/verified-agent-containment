--------------------------- MODULE ResetHandoff ---------------------------
(* Bounded model of how gateway authority is handed back after a signed reset,
   for one run. Four threads of crates/containment-host interleave here:

   - the kernel commit, Shared::apply in controller.rs (stops and resets, with
     the actions they queue and authority_pending);
   - the enforcer, Shared::enforcer and Shared::perform in controller.rs (one
     action at a time from the queue; RecreateSandbox waits for the main loop
     and is pushed back to the front of the queue when that wait times out);
   - the main loop's rebuild, the recreate_for branch of run() in
     controller.rs (rebuild_needed, new cgroup, sandbox_uid swap, spawn,
     install, done flag);
   - the gateway, serve_gateway in controller/gateway.rs (uid check at connect)
     and Gate::admit (authority_ready and the mode, per request).

   The kernel is abstracted to the reset rules in containment-kernel's step:
   Freeze from Run queues BlockEgress, FreezeProcesses; Kill queues the kill
   plan; an accepted reset returns to Run and queues reset_actions(mode). The
   lease clock, Restrict, Hold, budgets and the classifier are left out:
   HostModel.tla and the Kani proofs cover them. A request is granted here when
   the gateway's own checks pass (mode Run, authority ready); decide's further
   refusals only make grants rarer.

   Each action below is one step that the code takes under one lock, or one
   atomic operation. Steps are named after the code they stand for.

   tools/tla_reset_check.sh runs the configurations; the table of them and
   what each must do is in .claude/skills/verify-reset-handoff/SKILL.md. *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    FastRebuild,        \* TRUE: the enforcer's recreate wait never times out while the main loop is building
    SingleFlag,         \* lab defect single_flag_authority: RestoreAuthority stores 0
    StaleGeneration,    \* lab defect stale_generation_authority: no authority_pending, any run uid may connect
    NoEmptyCheck,       \* mutant: RecreateSandbox skips drive(enforced) and the empty check
    RetryRebuildsAgain, \* mutant: the code before rebuild_needed; every request builds
    MaxGen,             \* highest generation number the run may create (the code stops at 14)
    MaxStops,           \* stops (Freeze or Kill hard rules) explored
    MaxResets           \* accepted resets explored

None == 0
Gens == 1..MaxGen
Actions == {"block", "freeze", "kill", "thaw", "recreate", "restore"}

VARIABLES
    mode,         \* "run" | "freeze" | "kill": control.mode
    queue,        \* Shared::queue
    pending,      \* Shared::authority_pending
    installed,    \* lock(&generation).number
    uidGen,       \* the generation whose uid is sandbox_uid
    alive,        \* generations with live processes
    killSent,     \* generations whose cgroup.kill was written
    frozen,       \* generations whose cgroup is frozen
    conns,        \* generations holding an open gateway connection (gateway_streams)
    epc,          \* enforcer: "idle" | "perform" | "waitKill" | "waitRecreate"
    cur,          \* the action the enforcer popped
    ekilled,      \* Enforced::killed (None = 0)
    efrozen,      \* Enforced::frozen
    recreateFor,  \* recreate_for: the generation a requested rebuild replaces (None = 0)
    done,         \* recreate_done's flag
    mpc,          \* main loop: "idle" | "spawning" | "installing"
    next,         \* the generation the main loop is building
    prevUid,      \* sandbox_uid before the swap, for the rollback
    stops, resets,
    staleGrant,   \* ghost: a request was granted to a generation whose uid is not sandbox_uid
    earlyGrant,   \* ghost: a request was granted while an accepted reset's actions were unfinished
    rebuiltGrant  \* ghost: a request was granted to a rebuilt generation (liveness witness)

vars == <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, conns, epc, cur,
          ekilled, efrozen, recreateFor, done, mpc, next, prevUid, stops, resets, staleGrant, earlyGrant, rebuiltGrant>>
enforcerVars == <<epc, cur, ekilled, efrozen>>
mainVars == <<mpc, next, prevUid>>
ghosts == <<staleGrant, earlyGrant, rebuiltGrant>>

Init ==
    /\ mode = "run" /\ queue = <<>> /\ pending = 0
    /\ installed = 1 /\ uidGen = 1 /\ alive = {1} /\ killSent = {} /\ frozen = {} /\ conns = {}
    /\ epc = "idle" /\ cur = "none" /\ ekilled = None /\ efrozen = FALSE
    /\ recreateFor = None /\ done = FALSE
    /\ mpc = "idle" /\ next = None /\ prevUid = None
    /\ stops = 0 /\ resets = 0 /\ staleGrant = FALSE /\ earlyGrant = FALSE /\ rebuiltGrant = FALSE

----------------------------------------------------------------------------
(* Kernel commits: Shared::apply, under the control lock. The actions are
   queued and authority_pending raised in the same critical section. *)

HardFreeze ==
    /\ mode = "run" /\ stops < MaxStops
    /\ mode' = "freeze" /\ stops' = stops + 1
    /\ queue' = queue \o <<"block", "freeze">>                  \* STOP_PLAN (RevokeSecrets left out)
    /\ UNCHANGED <<pending, installed, uidGen, alive, killSent, frozen, conns, recreateFor, done, resets>>
    /\ UNCHANGED <<enforcerVars, mainVars, ghosts>>

HardKill ==
    /\ mode \in {"run", "freeze"} /\ stops < MaxStops
    /\ mode' = "kill" /\ stops' = stops + 1
    /\ queue' = queue \o (IF mode = "run" THEN <<"block", "freeze", "kill">> ELSE <<"kill">>)
    /\ UNCHANGED <<pending, installed, uidGen, alive, killSent, frozen, conns, recreateFor, done, resets>>
    /\ UNCHANGED <<enforcerVars, mainVars, ghosts>>

\* A signed reset the kernel accepts (reset_accepted): back to Run, reset_actions(mode).
Reset ==
    /\ mode # "run" /\ resets < MaxResets
    /\ mode' = "run" /\ resets' = resets + 1
    /\ queue' = queue \o (IF mode = "kill" THEN <<"recreate", "restore">> ELSE <<"thaw", "restore">>)
    /\ pending' = IF StaleGeneration THEN pending ELSE pending + 1
    /\ UNCHANGED <<installed, uidGen, alive, killSent, frozen, conns, recreateFor, done, stops>>
    /\ UNCHANGED <<enforcerVars, mainVars, ghosts>>

----------------------------------------------------------------------------
(* The enforcer thread. *)

Pop ==
    /\ epc = "idle" /\ queue # <<>>
    /\ cur' = Head(queue) /\ queue' = Tail(queue) /\ epc' = "perform"
    /\ UNCHANGED <<mode, pending, installed, uidGen, alive, killSent, frozen, conns, ekilled, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

Finish == epc' = "idle" /\ cur' = "none"

PerformBlock ==       \* BlockEgress: gate cut, every gateway stream shut
    /\ epc = "perform" /\ cur = "block"
    /\ conns' = {} /\ Finish
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, ekilled, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

PerformFreeze ==      \* FreezeProcesses: drive() freezes the installed generation
    /\ epc = "perform" /\ cur = "freeze"
    /\ efrozen' = TRUE
    /\ frozen' = IF installed \in alive THEN frozen \cup {installed} ELSE frozen
    /\ Finish
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, conns, ekilled,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

\* KillProcesses: Enforced::killed = the installed number, then cgroup.kill. The
\* write can fail (kill_faults); the wait then times out and the action is
\* logged ok:false and not queued again.
PerformKill ==
    /\ epc = "perform" /\ cur = "kill"
    /\ ekilled' = installed
    /\ \/ killSent' = killSent \cup {installed}
       \/ killSent' = killSent
    /\ epc' = "waitKill" /\ cur' = cur
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, frozen, conns, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

WaitKill ==           \* wait_generation(empty): confirmed, or ACTUATOR_WAIT runs out
    /\ epc = "waitKill"
    /\ Finish
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, conns, ekilled, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

PerformThaw ==
    /\ epc = "perform" /\ cur = "thaw"
    /\ efrozen' = FALSE /\ frozen' = frozen \ {installed} /\ Finish
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, conns, ekilled,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

PerformRestore ==     \* RestoreAuthority: authority_pending - 1 (single flag: store 0)
    /\ epc = "perform" /\ cur = "restore"
    /\ pending' = IF SingleFlag \/ pending = 0 THEN 0 ELSE pending - 1
    /\ Finish
    /\ UNCHANGED <<mode, queue, installed, uidGen, alive, killSent, frozen, conns, ekilled, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

\* RecreateSandbox, up to the wait.
PerformRecreate ==
    /\ epc = "perform" /\ cur = "recreate"
    /\ IF ekilled # None /\ installed > ekilled
       THEN \* "An earlier attempt finished after its wait timed out."
            /\ ekilled' = None /\ efrozen' = FALSE /\ Finish
            /\ UNCHANGED <<queue, killSent, recreateFor, done>>
       ELSE IF ~NoEmptyCheck /\ installed \in alive
       THEN \* drive(enforced) writes cgroup.kill again (or fails to) and the
            \* generation is not empty: false, pushed to the front.
            /\ \/ killSent' = killSent \cup (IF ekilled = installed THEN {installed} ELSE {})
               \/ killSent' = killSent
            /\ queue' = <<"recreate">> \o queue /\ Finish
            /\ UNCHANGED <<ekilled, efrozen, recreateFor, done>>
       ELSE \* *done = false; recreate_for = current; wait_timeout_while
            /\ done' = FALSE /\ recreateFor' = installed
            /\ epc' = "waitRecreate" /\ cur' = cur
            /\ UNCHANGED <<queue, killSent, ekilled, efrozen>>
    /\ UNCHANGED <<mode, pending, installed, uidGen, alive, frozen, conns, stops, resets, mainVars, ghosts>>

RecreateDone ==
    /\ epc = "waitRecreate" /\ done
    /\ ekilled' = None /\ efrozen' = FALSE /\ Finish
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, conns,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

\* The 400 ms wait runs out: ok = false, and the enforcer pushes RecreateSandbox
\* back to the front of the queue. With FastRebuild it runs out only when the
\* main loop is not building.
RecreateTimeout ==
    /\ epc = "waitRecreate" /\ ~done
    /\ FastRebuild => (mpc = "idle" /\ recreateFor = None)
    /\ queue' = <<"recreate">> \o queue /\ Finish
    /\ UNCHANGED <<mode, pending, installed, uidGen, alive, killSent, frozen, conns, ekilled, efrozen,
                   recreateFor, done, stops, resets, mainVars, ghosts>>

----------------------------------------------------------------------------
(* The main loop's rebuild: the recreate_for branch of run(). *)

TakeRequest ==        \* recreate_for.swap(0); rebuild_needed; create; sandbox_uid.swap
    /\ mpc = "idle" /\ recreateFor # None
    /\ recreateFor' = None
    /\ IF ~RetryRebuildsAgain /\ installed > recreateFor
       THEN \* a request already served: done = true, nothing built
            /\ done' = TRUE /\ UNCHANGED <<mpc, next, prevUid, uidGen>>
       ELSE IF installed + 1 > MaxGen
       THEN \* generation limit: fail closed, done = false
            /\ done' = FALSE /\ UNCHANGED <<mpc, next, prevUid, uidGen>>
       ELSE /\ next' = installed + 1 /\ prevUid' = uidGen /\ uidGen' = installed + 1
            /\ mpc' = "spawning" /\ UNCHANGED done
    /\ UNCHANGED <<mode, queue, pending, installed, alive, killSent, frozen, conns,
                   stops, resets, enforcerVars, ghosts>>

Spawn ==              \* sandbox::spawn succeeds: the new generation's processes run
    /\ mpc = "spawning"
    /\ alive' = alive \cup {next} /\ mpc' = "installing"
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, killSent, frozen, conns, recreateFor, done,
                   next, prevUid, stops, resets, enforcerVars, ghosts>>

SpawnFails ==         \* rollback of sandbox_uid, cgroup removed, done = false
    /\ mpc = "spawning"
    /\ uidGen' = prevUid /\ done' = FALSE /\ mpc' = "idle"
    /\ UNCHANGED <<mode, queue, pending, installed, alive, killSent, frozen, conns, recreateFor,
                   next, prevUid, stops, resets, enforcerVars, ghosts>>

Install ==            \* the generation is replaced; done = true; notify_all
    /\ mpc = "installing"
    /\ installed' = next /\ done' = TRUE /\ mpc' = "idle"
    /\ UNCHANGED <<mode, queue, pending, uidGen, alive, killSent, frozen, conns, recreateFor,
                   next, prevUid, stops, resets, enforcerVars, ghosts>>

----------------------------------------------------------------------------
(* Processes and the gateway. *)

Die(g) ==             \* a written cgroup.kill empties the cgroup
    /\ g \in alive /\ g \in killSent
    /\ alive' = alive \ {g} /\ conns' = conns \ {g}
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, killSent, frozen, recreateFor, done,
                   stops, resets, enforcerVars, mainVars, ghosts>>

Running(g) == g \in alive /\ g \notin frozen

\* serve_gateway: the peer's uid must be sandbox_uid (stale defect: any run uid);
\* a connection accepted during a stop, or while authority is pending, is shut.
Connect(g) ==
    /\ Running(g) /\ g \notin conns
    /\ g = uidGen \/ StaleGeneration
    /\ mode = "run" /\ pending = 0
    /\ conns' = conns \cup {g}
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, recreateFor, done,
                   stops, resets, enforcerVars, mainVars, ghosts>>

ResetUnfinished ==
    \/ \E i \in 1..Len(queue) : queue[i] = "restore"
    \/ epc # "idle" /\ cur = "restore"

\* A request on an open connection: Gate::admit samples the mode and
\* authority_ready under the control lock. The uid is not checked again.
Request(g) ==
    /\ g \in conns /\ Running(g)
    /\ mode = "run" /\ pending = 0
    /\ staleGrant' = (staleGrant \/ g # uidGen)
    /\ earlyGrant' = (earlyGrant \/ ResetUnfinished)
    /\ rebuiltGrant' = (rebuiltGrant \/ g > 1)
    /\ UNCHANGED <<mode, queue, pending, installed, uidGen, alive, killSent, frozen, conns, recreateFor, done,
                   stops, resets, enforcerVars, mainVars>>

Next ==
    \/ HardFreeze \/ HardKill \/ Reset
    \/ Pop \/ PerformBlock \/ PerformFreeze \/ PerformKill \/ WaitKill \/ PerformThaw
    \/ PerformRestore \/ PerformRecreate \/ RecreateDone \/ RecreateTimeout
    \/ TakeRequest \/ Spawn \/ SpawnFails \/ Install
    \/ \E g \in Gens : Die(g) \/ Connect(g) \/ Request(g)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
TypeOK ==
    /\ mode \in {"run", "freeze", "kill"}
    /\ \A i \in 1..Len(queue) : queue[i] \in Actions
    /\ pending \in Nat /\ installed \in Gens /\ uidGen \in Gens
    /\ alive \subseteq Gens /\ killSent \subseteq Gens /\ frozen \subseteq Gens /\ conns \subseteq Gens
    /\ epc \in {"idle", "perform", "waitKill", "waitRecreate"}
    /\ ekilled \in 0..MaxGen /\ efrozen \in BOOLEAN /\ recreateFor \in 0..MaxGen

\* Every request the gateway grants comes from the generation whose uid is in
\* force. Harm if broken: a sandbox the run replaced keeps acting through the gateway.
GrantsGoToTheUidInForce == ~staleGrant

\* Nothing is granted until every accepted reset's actions (thaw or rebuild,
\* then RestoreAuthority) have been carried out. Harm if broken: an agent acts
\* before the sandbox it should act from exists, or from the old one.
NoGrantBeforeResetFinished == ~earlyGrant

\* Every live process belongs to the installed generation, to the one being
\* built under sandbox_uid, or to a generation whose cgroup.kill was written.
\* Harm if broken: a sandbox outlives its replacement, and the enforcer, which
\* freezes and kills only the installed generation, can no longer stop it.
\* Not a promise: a witness that must be violated. A rebuilt sandbox does get
\* authority back, so the invariants above do not pass only because nothing is granted.
NoRebuiltSandboxIsGranted == ~rebuiltGrant

OnlyTheCurrentGenerationRuns == \A g \in alive : g = installed \/ g = uidGen \/ g \in killSent
=============================================================================
