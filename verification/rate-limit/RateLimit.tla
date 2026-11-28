------------------------------ MODULE RateLimit ------------------------------
(* Formal model of jinter's adaptive rate limiter, epoch-based waiter wakeups,
   429/529 bracket convergence, and concurrent state-file persistence in
   jev/limit.go.

   Scales are discretized onto integers preserving every branch of jev/limit.go:
     MinScale   = 1   (minScale = 1/16)
     StartScale = 4   (scale = 1, default 320 req/s & 400K tok/s)
     MaxScale   = 8   (hardCapFactor * start, or StartScale when a fixed rate
                       is configured in HTTPOptions)
     Probe(s)   = min(MaxScale, s + max(1, s \div 2))    (probeStep = 1.5)
     Half(s)    = max(MinScale, s \div 2)                (cut to max(minScale, at/2))
     CanBisect  = bad > good + 1                         (bad > good * settledGap)

   Every switch constant mirrors one guard in jev/limit.go listed in anchors.tsv. *)
EXTENDS Naturals, Integers, FiniteSets

CONSTANTS
    ChecksCutEpoch,        \* recordThrottle (jev/limit.go:279): ignore throttles with epoch < l.cutEpoch
    ChecksStatus429,       \* recordThrottle (jev/limit.go:296): only HTTP 429 updates bad/good/snapshot (not 529)
    IgnoresBigBurst429,    \* recordThrottle (jev/limit.go:296): !(epoch == 0 && l.bigBurst) skips learning on oversized initial burst
    ClearsGoodOn429,       \* recordThrottle (jev/limit.go:300): clear l.good = 0 when l.good >= at
    ClampsScaleBounds,     \* recordThrottle / recordSuccess (jev/limit.go:305, 348): clamp to [minScale, maxScale]
    SentChecksEpoch,       \* sent (jev/limit.go:258): ignore sent() from a stale epoch
    WakesWaitersOnChange,  \* change (jev/limit.go:391): call l.endEpoch() so sleeping waiters re-queue
    SaveChecksSeq,         \* save (jev/limit.go:425): skip writing if seq <= m.saved
    FixedDisablesMemory,   \* newLimits (jev/limit.go:118): fixed RequestsPerSecond/TokensPerSecond disables rateMemory
    RecallClearsBadGood    \* recall (jev/limit.go:160): clear l.good = 0 when l.bad > 0 && l.good >= l.bad

VARIABLES
    fixed,                 \* TRUE when opts.RequestsPerSecond > 0 or opts.TokensPerSecond > 0
    scale,                 \* l.scale (0..12; valid range MinScale..MaxScale)
    good,                  \* l.good (0 = unknown, or 1..12)
    bad,                   \* l.bad  (0 = unknown, or 1..12)
    epoch,                 \* l.epoch (0..MaxEpoch)
    cutEpoch,              \* l.cutEpoch (0..MaxEpoch)
    epochScale,            \* l.epochScale: [0..MaxEpoch -> 0..12]
    bigBurst,              \* l.bigBurst: epoch 0 started with scale < StartScale
    coolDown,              \* TRUE while t.Sub(l.lastCut) < adjustEvery
    windowUsed,            \* TRUE when sent() recorded traffic in the current window
    windowStale,           \* ghost: TRUE if sent() credited a stale epoch into the current window
    inFlight,              \* subset of 0..MaxEpoch: epochs with in-flight HTTP calls
    waiterEpoch,           \* -1 if no waiter sleeping in wait(), else the epoch it reserved on
    waiterWoken,           \* TRUE once change() closed l.changed for the sleeping waiter
    saveSeq,               \* l.saveSeq (0..MaxSaveSeq)
    savedSeq,              \* m.saved (0..MaxSaveSeq)
    pendSeq,               \* 0 if no delayed save() goroutine, else its seq
    pendGood,              \* delayed save() snapshot's good
    pendBad,               \* delayed save() snapshot's bad
    diskSeq,               \* ghost: seq of the most recent write to stateFile
    diskGood,              \* stateFile GoodTPS (discretized)
    diskBad,               \* stateFile BadTPS (discretized)
    badFrom529,            \* ghost: TRUE if a 529 modified good/bad or wrote a snapshot
    badFromBigBurst,       \* ghost: TRUE if an epoch-0 429 with bigBurst modified good/bad or wrote a snapshot
    staleCutHappened,      \* ghost: TRUE if a throttle with epoch < cutEpoch cut or learned
    staleSendHappened,     \* ghost: TRUE if a waiter finished sleeping across an epoch change without being woken
    diskRegressed,         \* ghost: TRUE if a save() overwrote stateFile with an older seq
    fixedWroteDisk,        \* ghost: TRUE if a fixed-ceiling client wrote to rateMemory
    act                    \* name of the last action for trace output

vars == <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
          coolDown, windowUsed, windowStale, inFlight, waiterEpoch, waiterWoken,
          saveSeq, savedSeq, pendSeq, pendGood, pendBad, diskSeq, diskGood, diskBad,
          badFrom529, badFromBigBurst, staleCutHappened, staleSendHappened,
          diskRegressed, fixedWroteDisk, act>>

MinScale   == 1
StartScale == 4
MaxEpoch   == 3
MaxSaveSeq == 2

Min(a, b) == IF a <= b THEN a ELSE b
Max(a, b) == IF a >= b THEN a ELSE b

MaxScale(isFixed) == IF isFixed THEN StartScale ELSE 8

\* Cut scale helper: jev/limit.go:305 max(minScale, at/2)
CutScale(at) ==
    IF ClampsScaleBounds THEN Max(MinScale, at \div 2) ELSE at \div 2

\* Probe scale helper: jev/limit.go:344, 348 min(scale * probeStep, maxScale)
ProbeScale(s, isFixed) ==
    LET raw == s + Max(1, s \div 2)
    IN IF ClampsScaleBounds THEN Min(MaxScale(isFixed), raw) ELSE Min(12, raw)

\* Bisect midpoint helper: jev/limit.go:345-348
CanBisect(g, b) == b > g + 1
BisectScale(g, b, isFixed) ==
    LET mid == (g + b) \div 2
    IN IF ClampsScaleBounds THEN Min(MaxScale(isFixed), mid) ELSE mid

\* Can this client persist to rateMemory? (jev/limit.go:118)
HasMemory(isFixed) == IF FixedDisablesMemory THEN ~isFixed ELSE TRUE

\* Initial state: newLimits (jev/limit.go:111-138).
\* Models both default adaptive mode and fixed-ceiling mode, with either an empty
\* state file or a pre-existing state file (including a stale good=bad=4 entry to
\* exercise recall's sanitization).
Init ==
    /\ fixed \in BOOLEAN
    /\ scale = StartScale
    /\ good = 0
    /\ bad = 0
    /\ epoch = 0
    /\ cutEpoch = 0
    /\ epochScale = [e \in 0..MaxEpoch |-> StartScale]
    /\ bigBurst = FALSE
    /\ coolDown = FALSE
    /\ windowUsed = FALSE
    /\ windowStale = FALSE
    /\ inFlight = {}
    /\ waiterEpoch = -1
    /\ waiterWoken = FALSE
    /\ saveSeq = 0
    /\ savedSeq = 0
    /\ pendSeq = 0 /\ pendGood = 0 /\ pendBad = 0
    /\ diskSeq = 0
    /\ ((diskGood = 0 /\ diskBad = 0) \/ (diskGood = 4 /\ diskBad = 4))
    /\ badFrom529 = FALSE
    /\ badFromBigBurst = FALSE
    /\ staleCutHappened = FALSE
    /\ staleSendHappened = FALSE
    /\ diskRegressed = FALSE
    /\ fixedWroteDisk = FALSE
    /\ act = "NewLimits"

\* Fast-path wait() with delay == 0 (jev/limit.go:227-230): calls sent(epoch, tokens, false)
\* and launches an in-flight request stamped with the current epoch.
SendFast ==
    /\ Cardinality(inFlight) < 2
    /\ windowUsed' = TRUE
    /\ inFlight' = inFlight \cup {epoch}
    /\ act' = "SendFast"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, windowStale, waiterEpoch, waiterWoken,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* Slow-path wait() with delay > 0 (jev/limit.go:203-237): records epoch and sleeps.
WaiterReserve ==
    /\ waiterEpoch = -1
    /\ waiterEpoch' = epoch
    /\ waiterWoken' = FALSE
    /\ act' = "WaiterReserve"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, windowUsed, windowStale, inFlight,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* Sleeping waiter is woken by changed (l.endEpoch) and loops to re-queue (jev/limit.go:248-250).
WaiterRetry ==
    /\ waiterEpoch # -1
    /\ waiterWoken
    /\ waiterEpoch' = -1
    /\ waiterWoken' = FALSE
    /\ act' = "WaiterRetry"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, windowUsed, windowStale, inFlight,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* Sleeping waiter's timer finishes while NOT woken (jev/limit.go:240-242).
\* If epoch changed without waking the waiter, the caller sends on the old rate's schedule.
WaiterFinishUnwoken ==
    /\ waiterEpoch # -1
    /\ ~waiterWoken
    /\ Cardinality(inFlight) < 2
    /\ LET stale == waiterEpoch # epoch
       IN /\ staleSendHappened' = (staleSendHappened \/ stale)
          /\ IF stale /\ SentChecksEpoch
             THEN /\ UNCHANGED <<windowUsed, windowStale>>
             ELSE /\ windowUsed' = TRUE
                  /\ windowStale' = (windowStale \/ stale)
          /\ inFlight' = inFlight \cup {waiterEpoch}
    /\ waiterEpoch' = -1
    /\ waiterWoken' = FALSE
    /\ act' = "WaiterFinishUnwoken"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, diskRegressed, fixedWroteDisk>>

\* Race at jev/limit.go:240-241: sleep timer finishes right as changed closes, so
\* sent(waiterEpoch) runs after epoch already advanced. SentChecksEpoch discards it.
WaiterTimerWonRace ==
    /\ waiterEpoch # -1
    /\ waiterWoken
    /\ LET stale == waiterEpoch # epoch
       IN IF stale /\ SentChecksEpoch
          THEN UNCHANGED <<windowUsed, windowStale>>
          ELSE /\ windowUsed' = TRUE
               /\ windowStale' = (windowStale \/ stale)
    /\ waiterEpoch' = -1
    /\ waiterWoken' = FALSE
    /\ act' = "WaiterTimerWonRace"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, inFlight, saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* Time advances by adjustEvery (1 s), ending the cut cooldown (jev/limit.go:279).
TickCooldown ==
    /\ coolDown
    /\ coolDown' = FALSE
    /\ act' = "TickCooldown"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   windowUsed, windowStale, inFlight, waiterEpoch, waiterWoken,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* Apply a snapshot save immediately or defer it into the pending slot to model
\* unlocking l.mu before acquiring m.mu (jev/limit.go:306-308, 352-354, 418-430).
CommitOrDeferSave(wantSave, newGood, newBad, deferSlot) ==
    IF ~wantSave \/ ~HasMemory(fixed) \/ saveSeq >= MaxSaveSeq
    THEN UNCHANGED <<saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                     diskSeq, diskGood, diskBad, diskRegressed, fixedWroteDisk>>
    ELSE LET seq == saveSeq + 1
         IN /\ saveSeq' = seq
            /\ IF deferSlot /\ pendSeq = 0
               THEN /\ pendSeq' = seq
                    /\ pendGood' = newGood
                    /\ pendBad' = newBad
                    /\ UNCHANGED <<savedSeq, diskSeq, diskGood, diskBad, diskRegressed, fixedWroteDisk>>
               ELSE /\ IF SaveChecksSeq /\ seq <= savedSeq
                       THEN UNCHANGED <<savedSeq, diskSeq, diskGood, diskBad, diskRegressed, fixedWroteDisk>>
                       ELSE /\ savedSeq' = seq
                            /\ diskSeq' = seq
                            /\ diskGood' = newGood
                            /\ diskBad' = newBad
                            /\ diskRegressed' = (diskRegressed \/ (seq < diskSeq))
                            /\ fixedWroteDisk' = (fixedWroteDisk \/ fixed)
                    /\ UNCHANGED <<pendSeq, pendGood, pendBad>>

\* Delayed save(pendSeq, e) acquires m.mu after another goroutine may have saved (jev/limit.go:423-430).
FlushPendingSave ==
    /\ pendSeq > 0
    /\ IF SaveChecksSeq /\ pendSeq <= savedSeq
       THEN UNCHANGED <<savedSeq, diskSeq, diskGood, diskBad, diskRegressed, fixedWroteDisk>>
       ELSE /\ savedSeq' = pendSeq
            /\ diskSeq' = pendSeq
            /\ diskGood' = pendGood
            /\ diskBad' = pendBad
            /\ diskRegressed' = (diskRegressed \/ (pendSeq < diskSeq))
            /\ fixedWroteDisk' = (fixedWroteDisk \/ fixed)
    /\ pendSeq' = 0 /\ pendGood' = 0 /\ pendBad' = 0
    /\ act' = "FlushPendingSave"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, windowUsed, windowStale, inFlight, waiterEpoch, waiterWoken,
                   saveSeq, badFrom529, badFromBigBurst, staleCutHappened, staleSendHappened>>

\* recordThrottle(status, retryAfter, e) (jev/limit.go:274-309).
\* status is 429 or 529; e is the epoch of an in-flight request.
RecordThrottle(e, status, deferSave) ==
    /\ e \in inFlight
    /\ epoch < MaxEpoch
    /\ ~coolDown \* jev/limit.go:279 t.Sub(l.lastCut) < adjustEvery
    /\ (ChecksCutEpoch => e >= cutEpoch) \* jev/limit.go:279 epoch < l.cutEpoch
    /\ LET stale   == e < cutEpoch
           at      == epochScale[e]
           is429   == status = 429
           big0    == (e = 0) /\ bigBurst
           learn   == (IF ChecksStatus429 THEN is429 ELSE TRUE)
                      /\ (IF IgnoresBigBurst429 THEN ~big0 ELSE TRUE)
           newBad  == IF learn /\ (bad = 0 \/ at < bad) THEN at ELSE bad
           newGood == IF learn /\ ClearsGoodOn429 /\ good >= at THEN 0 ELSE good
           newSc   == CutScale(at)
           newEp   == epoch + 1
       IN /\ scale' = newSc
          /\ good' = newGood
          /\ bad' = newBad
          /\ epoch' = newEp
          /\ cutEpoch' = newEp \* jev/limit.go:362 l.cutEpoch = l.epoch
          /\ epochScale' = [epochScale EXCEPT ![newEp] = newSc]
          /\ coolDown' = TRUE
          /\ windowUsed' = FALSE
          /\ windowStale' = FALSE
          /\ waiterWoken' = IF WakesWaitersOnChange THEN (waiterEpoch # -1) ELSE waiterWoken
          /\ staleCutHappened' = (staleCutHappened \/ stale)
          /\ badFrom529' = (badFrom529 \/ (~is429 /\ learn))
          /\ badFromBigBurst' = (badFromBigBurst \/ (is429 /\ big0 /\ learn))
          /\ CommitOrDeferSave(learn, newGood, newBad, deferSave)
    /\ inFlight' = inFlight \ {e}
    /\ act' = IF status = 429 THEN "Throttle429" ELSE "Throttle529"
    /\ UNCHANGED <<fixed, bigBurst, waiterEpoch, staleSendHappened>>

\* recordSuccess() when scale < good: restore scale back to good (jev/limit.go:334-335).
RecordSuccessRestore ==
    /\ scale < good
    /\ epoch < MaxEpoch
    /\ LET newEp == epoch + 1
       IN /\ scale' = good
          /\ epoch' = newEp
          /\ epochScale' = [epochScale EXCEPT ![newEp] = good]
          /\ windowUsed' = FALSE
          /\ windowStale' = FALSE
          /\ waiterWoken' = IF WakesWaitersOnChange THEN (waiterEpoch # -1) ELSE waiterWoken
    /\ act' = "RecordSuccessRestore"
    /\ UNCHANGED <<fixed, good, bad, cutEpoch, bigBurst, coolDown, inFlight, waiterEpoch,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

\* recordSuccess() when scale >= good and the window was busy (jev/limit.go:336-351).
RecordSuccessBusy(deferSave) ==
    /\ scale >= good
    /\ windowUsed
    /\ LET raiseGood == scale > good \* jev/limit.go:337
           newGood   == IF raiseGood THEN scale ELSE good
           nextRaw   == IF bad = 0
                        THEN ProbeScale(scale, fixed)
                        ELSE IF CanBisect(newGood, bad)
                        THEN BisectScale(newGood, bad, fixed)
                        ELSE scale
           changes   == nextRaw # scale
       IN /\ (changes => epoch < MaxEpoch)
          /\ good' = newGood
          /\ IF changes
             THEN LET newEp == epoch + 1
                  IN /\ scale' = nextRaw
                     /\ epoch' = newEp
                     /\ epochScale' = [epochScale EXCEPT ![newEp] = nextRaw]
                     /\ waiterWoken' = IF WakesWaitersOnChange THEN (waiterEpoch # -1) ELSE waiterWoken
             ELSE UNCHANGED <<scale, epoch, epochScale, waiterWoken>>
          /\ windowUsed' = FALSE
          /\ windowStale' = FALSE
          /\ CommitOrDeferSave(raiseGood, newGood, bad, deferSave)
    /\ act' = "RecordSuccessBusy"
    /\ UNCHANGED <<fixed, bad, cutEpoch, bigBurst, coolDown, inFlight, waiterEpoch,
                   badFrom529, badFromBigBurst, staleCutHappened, staleSendHappened>>

\* New client process starts up and calls newLimits -> recall(e, now) (jev/limit.go:118-169).
\* badExpired models now.Sub(e.BadAt) >= badTTL.
RestartFromDisk(badExpired) ==
    /\ ~fixed
    /\ pendSeq = 0
    /\ (diskGood > 0 \/ diskBad > 0)
    /\ LET g1    == diskGood
           b1    == IF badExpired THEN 0 ELSE diskBad
           g2    == IF RecallClearsBadGood /\ b1 > 0 /\ g1 >= b1 THEN 0 ELSE g1
           newSc == IF g2 > 0 THEN g2
                    ELSE IF b1 > 0 THEN CutScale(Min(StartScale * 2, b1)) \* max(minScale, min(1, bad/2))
                    ELSE StartScale
       IN /\ scale' = newSc
          /\ good' = g2
          /\ bad' = b1
          /\ epoch' = 0
          /\ cutEpoch' = 0
          /\ epochScale' = [e \in 0..MaxEpoch |-> newSc]
          /\ bigBurst' = (newSc < StartScale) \* jev/limit.go:134 l.bigBurst = l.scale < 1
          /\ coolDown' = FALSE
          /\ windowUsed' = FALSE
          /\ windowStale' = FALSE
          /\ inFlight' = {}
          /\ waiterEpoch' = -1
          /\ waiterWoken' = FALSE
          /\ saveSeq' = 0
          /\ savedSeq' = 0
          /\ diskSeq' = 0
    /\ act' = IF badExpired THEN "RestartExpiredBad" ELSE "RestartFreshBad"
    /\ UNCHANGED <<fixed, pendSeq, pendGood, pendBad, diskGood, diskBad,
                   badFrom529, badFromBigBurst, staleCutHappened, staleSendHappened,
                   diskRegressed, fixedWroteDisk>>

\* An in-flight HTTP call finishes normally (HTTP 200) and leaves inFlight.
CompleteInFlight(e) ==
    /\ e \in inFlight
    /\ inFlight' = inFlight \ {e}
    /\ act' = "CompleteInFlight"
    /\ UNCHANGED <<fixed, scale, good, bad, epoch, cutEpoch, epochScale, bigBurst,
                   coolDown, windowUsed, windowStale, waiterEpoch, waiterWoken,
                   saveSeq, savedSeq, pendSeq, pendGood, pendBad,
                   diskSeq, diskGood, diskBad, badFrom529, badFromBigBurst,
                   staleCutHappened, staleSendHappened, diskRegressed, fixedWroteDisk>>

Next ==
    \/ SendFast
    \/ \E e \in 0..MaxEpoch : CompleteInFlight(e)
    \/ WaiterReserve
    \/ WaiterRetry
    \/ WaiterFinishUnwoken
    \/ WaiterTimerWonRace
    \/ TickCooldown
    \/ FlushPendingSave
    \/ \E e \in 0..MaxEpoch, st \in {429, 529}, df \in BOOLEAN : RecordThrottle(e, st, df)
    \/ RecordSuccessRestore
    \/ \E df \in BOOLEAN : RecordSuccessBusy(df)
    \/ \E exp \in BOOLEAN : RestartFromDisk(exp)

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. Scale, good, and bad always stay within [MinScale, MaxScale] (0 for unknown).
ScaleInBounds ==
    /\ scale >= MinScale /\ scale <= MaxScale(fixed)
    /\ (good = 0 \/ (good >= MinScale /\ good <= MaxScale(fixed)))
    /\ (bad  = 0 \/ (bad  >= MinScale /\ bad  <= MaxScale(fixed)))

\* 2. Whenever bad is above the minScale floor, good is strictly below bad.
BracketOrderedAboveFloor ==
    (bad > MinScale) => (good < bad)

\* 3. Strict bracket ordering: whenever bad > 0, good < bad.
\*    KNOWN FINDING: at the minScale floor, a 429 at minScale clamps scale to
\*    minScale and sets bad = minScale; a subsequent busy recordSuccess then sets
\*    good = scale = minScale, producing good == bad == minScale.
BracketOrderedStrict ==
    (bad > 0) => (good < bad)

\* 4. Throttles from epochs before cutEpoch never cut scale or update bad.
NoStaleThrottleCut ==
    ~staleCutHappened

\* 5. HTTP 529 (server overload) never updates good/bad or triggers a snapshot.
Overload529TeachesNothing ==
    ~badFrom529

\* 6. A 429 on epoch 0 while bigBurst is active cuts scale but teaches nothing.
BigBurst429TeachesNothing ==
    ~badFromBigBurst

\* 7. sent() never credits a stale-epoch request to the current epoch's window.
BusyWindowEpochExact ==
    ~windowStale

\* 8. A waiter sleeping on an older epoch is woken on epoch change and never
\*    proceeds on an outdated epoch's schedule.
WaitersWokenOnEpochChange ==
    ~staleSendHappened

\* 9. Concurrent save(seq, e) calls never overwrite a newer persisted snapshot.
SavedSnapshotMonotonic ==
    ~diskRegressed

\* 10. Fixed-ceiling clients stay <= StartScale and never write to rateMemory.
FixedCeilingIsolated ==
    fixed => (scale <= StartScale /\ ~fixedWroteDisk)

=============================================================================
