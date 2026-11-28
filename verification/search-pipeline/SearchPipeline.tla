--------------------------- MODULE SearchPipeline ---------------------------
(* Formal model of jinter's concurrent search pipeline:

   - Engine.Search (jinter.go:178-342): the cache opener goroutine and its
     buffered channel, walk failure, LoadContext handing fresh chunk layouts to
     deferredChunkStore, startChunkSave (sync.Once + pendingChunks = nil) run
     from OnAsk and again from the deferred cleanup, chunkSaveWG.Wait before
     closeStore, and cbMu serializing the caller's callbacks.
   - search.Run (search/search.go:93-291) and parallel (search/search.go:491-519):
     W workers claiming Jev calls through an atomic counter, each call's
     answers saved in one PutAnswers, OnMatch and OnCacheError under the
     callbacks mutex, the first error cancelling the rest through
     context.WithCancelCause, wg.Wait before returning context.Cause.

   Small scope: W = 2 workers, N = 3 Jev calls, each holding two chunks. A call
   answers fully ("ok"), fails outright (a Jev error or a wrong chunk count:
   nothing to save), or answers its first chunk and gets too few answers for
   the second ("short": the first chunk's answers are saved, then it fails).
   The caller can cancel ctx at any moment, and every PutAnswers, PutChunks
   and the cache-open may fail.

   Every switch constant mirrors one guard in the code listed in anchors.tsv. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    ParallelWaits,          \* parallel: wg.Wait() before return context.Cause(ctx)
    ReturnsCause,           \* parallel: return context.Cause(ctx) (not nil)
    WorkerChecksCtx,        \* parallel: if ctx.Err() != nil { return } before claiming a call
    CallbacksLocked,        \* Run: callbacks.Lock() around heard() and OnCacheError
    ReleasesOnCacheError,   \* Run: cacheError's defer callbacks.Unlock()
    SaveBeforeShortError,   \* Run ask: save() before returning "got %d answers for %d questions"
    CacheErrorReported,     \* Run ask: a failed PutAnswers calls cacheError(err)
    EngineCbMu,             \* Engine.Search: cbMu around q.OnMatch and q.OnCacheError
    ChunkSaveOnce,          \* Engine.Search: chunkSaveOnce.Do in startChunkSave
    ClearsPending,          \* Engine.Search: pendingChunks = nil once handed to the saver
    WaitsChunkSave,         \* Engine.Search defer: chunkSaveWG.Wait() before closeStore()
    DrainsOpenOnWalkError   \* Engine.Search: <-openCh and close the store when walk fails

W == 2
N == 3
Workers == 1..W
Saver == W + 1                     \* the chunk-save goroutine's id for cbMu
Calls == 0..(N - 1)

VARIABLES
    \* Engine.Search (the caller's goroutine)
    pc,             \* where Search is
    opener,         \* "running" | "sent" (result in openCh) | "taken"
    stores,         \* stores opened and not yet closed
    hadPending,     \* LoadContext handed over fresh layouts
    pendingLeft,    \* pendingChunks is non-empty
    onceDone,       \* chunkSaveOnce has run
    chunkPuts,      \* PutChunks calls started
    saver,          \* "none" | "put" | "cbWait" | "cbExit" | "done": the chunk-save goroutine
    closed,         \* closeStore() has run
    tasksExisted,   \* Run had uncached chunks to ask about
    \* search.Run and parallel
    next,           \* the atomic call counter, capped at N
    wpc,            \* worker -> its place in parallel's loop and ask
    witem,          \* worker -> the call it is on
    wshort,         \* worker -> its call ended "short"
    wkind,          \* worker -> "match" | "cacheerr": what callback it is in
    callState,      \* call -> "todo" | "inflight" | "answered" | "failed"
    got,            \* call -> chunks answered properly (0..2)
    saved,          \* call -> chunks whose answers PutAnswers stored
    reported,       \* call -> its PutAnswers failure reached OnCacheError
    cause,          \* "none" | "jev" | "cancel": context.Cause of parallel's ctx
    parentDone,     \* the caller cancelled ctx
    runLock,        \* holder of Run's callbacks mutex (0 = free)
    cbMu,           \* holder of Engine's cbMu (0 = free)
    inRunCb,        \* threads inside Run's OnMatch/OnCacheError
    inUserCb,       \* threads inside the caller's q.OnMatch/q.OnCacheError
    startedAfterCause, \* Jev calls started after the first failure
    runReturned,    \* Run has returned
    runErr,         \* Run returned an error
    \* ghosts
    cbAfterReturn,  \* a Run callback started after Run returned
    writeAfterClose,\* a cache write started after closeStore
    act

engineVars == <<pc, opener, stores, hadPending, pendingLeft, onceDone, chunkPuts,
                saver, closed, tasksExisted>>
runVars == <<next, wpc, witem, wshort, wkind, callState, got, saved, reported,
             cause, parentDone, runLock, cbMu, inRunCb, inUserCb, startedAfterCause,
             runReturned, runErr>>
ghostVars == <<cbAfterReturn, writeAfterClose>>
vars == <<engineVars, runVars, ghostVars, act>>

Init ==
    /\ pc = "walk"
    /\ opener = "running"
    /\ stores = 0
    /\ hadPending = FALSE
    /\ pendingLeft = FALSE
    /\ onceDone = FALSE
    /\ chunkPuts = 0
    /\ saver = "none"
    /\ closed = FALSE
    /\ tasksExisted = FALSE
    /\ next = 0
    /\ wpc = [w \in Workers |-> "idle"]
    /\ witem = [w \in Workers |-> 0]
    /\ wshort = [w \in Workers |-> FALSE]
    /\ wkind = [w \in Workers |-> "match"]
    /\ callState = [i \in Calls |-> "todo"]
    /\ got = [i \in Calls |-> 0]
    /\ saved = [i \in Calls |-> 0]
    /\ reported = [i \in Calls |-> FALSE]
    /\ cause = "none"
    /\ parentDone = FALSE
    /\ runLock = 0
    /\ cbMu = 0
    /\ inRunCb = {}
    /\ inUserCb = {}
    /\ startedAfterCause = 0
    /\ runReturned = FALSE
    /\ runErr = FALSE
    /\ cbAfterReturn = FALSE
    /\ writeAfterClose = FALSE
    /\ act = "Init"

(* ---- Engine.Search ---- *)

\* The opener goroutine: open(r, model), then openCh <- result (buffered, 1).
Opener ==
    /\ opener = "running"
    /\ opener' = "sent"
    /\ stores' = stores + 1
    /\ act' = "OpenCache"
    /\ UNCHANGED <<pc, hadPending, pendingLeft, onceDone, chunkPuts, saver, closed,
                   tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* walk.Walk returns.
WalkFails ==
    /\ pc = "walk"
    /\ pc' = IF DrainsOpenOnWalkError THEN "drainFail" ELSE "ret"
    /\ act' = "WalkFails"
    /\ UNCHANGED <<opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, saver,
                   closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

WalkOK ==
    /\ pc = "walk"
    /\ pc' = "waitOpen"
    /\ act' = "WalkOK"
    /\ UNCHANGED <<opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, saver,
                   closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* if res := <-openCh; res.err == nil && res.close != nil { res.close() }
DrainOnWalkError ==
    /\ pc = "drainFail"
    /\ opener = "sent"
    /\ opener' = "taken"
    /\ stores' = stores - 1
    /\ pc' = "ret"
    /\ act' = "DrainOnWalkError"
    /\ UNCHANGED <<hadPending, pendingLeft, onceDone, chunkPuts, saver, closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* res := <-openCh (the same repository: the store is kept).
TakeStore ==
    /\ pc = "waitOpen"
    /\ opener = "sent"
    /\ opener' = "taken"
    /\ pc' = "load"
    /\ act' = "TakeStore"
    /\ UNCHANGED <<stores, hadPending, pendingLeft, onceDone, chunkPuts, saver, closed,
                   tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* search.LoadContext: may hand over fresh layouts (deferredChunkStore.onPut),
\* and may fail (cancelled) after doing so: "Layouts split before then are
\* still saved".
Load(pending, fails) ==
    /\ pc = "load"
    /\ hadPending' = pending
    /\ pendingLeft' = pending
    /\ pc' = IF fails THEN "deferStart" ELSE "cached"
    /\ act' = IF fails THEN "LoadFails" ELSE "LoadOK"
    /\ UNCHANGED <<opener, stores, onceDone, chunkPuts, saver, closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* startChunkSave: chunkSaveOnce.Do(func() { if len(pendingChunks) == 0 { return };
\* layouts := pendingChunks; pendingChunks = nil; chunkSaveWG.Go(PutChunks) })
StartChunkSave ==
    IF (ChunkSaveOnce /\ onceDone) \/ ~pendingLeft
    THEN /\ onceDone' = (onceDone \/ ChunkSaveOnce)
         /\ UNCHANGED <<pendingLeft, chunkPuts, saver>>
    ELSE /\ onceDone' = ChunkSaveOnce
         /\ pendingLeft' = ~ClearsPending
         /\ chunkPuts' = chunkPuts + 1
         \* a second goroutine (only without both guards) is counted, not run
         /\ saver' = IF saver = "none" THEN "put" ELSE saver

\* search.Run, before its workers: keyAll and cache reads on the caller's
\* goroutine, then OnAsk only when some chunk is uncached.
RunCached(tasks) ==
    /\ pc = "cached"
    /\ tasksExisted' = tasks
    /\ IF tasks
       THEN /\ pc' = "parallel"
            /\ StartChunkSave           \* onAsk -> startChunkSave()
            /\ wpc' = [w \in Workers |-> "top"]
            /\ UNCHANGED <<runReturned, runErr>>
       ELSE /\ pc' = "deferStart"
            /\ runReturned' = TRUE
            /\ runErr' = FALSE
            /\ UNCHANGED <<onceDone, pendingLeft, chunkPuts, saver, wpc>>
    /\ act' = IF tasks THEN "OnAsk" ELSE "AllCached"
    /\ UNCHANGED <<opener, stores, hadPending, closed>>
    /\ UNCHANGED <<next, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, cbMu, inRunCb, inUserCb, startedAfterCause>>
    /\ UNCHANGED ghostVars

\* parallel: wg.Wait(); return context.Cause(ctx). Without the wait Run may
\* return while workers are still going.
RunReturns ==
    /\ pc = "parallel"
    /\ ParallelWaits => \A w \in Workers : wpc[w] = "exit"
    /\ pc' = "deferStart"
    /\ runReturned' = TRUE
    /\ runErr' = IF ReturnsCause THEN cause # "none" ELSE FALSE
    /\ act' = "RunReturns"
    /\ UNCHANGED <<opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, saver,
                   closed, tasksExisted>>
    /\ UNCHANGED <<next, wpc, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, cbMu, inRunCb, inUserCb, startedAfterCause>>
    /\ UNCHANGED ghostVars

\* The deferred cleanup: startChunkSave(); chunkSaveWG.Wait(); closeStore().
DeferStart ==
    /\ pc = "deferStart"
    /\ StartChunkSave
    /\ pc' = "deferWait"
    /\ act' = "DeferStartChunkSave"
    /\ UNCHANGED <<opener, stores, hadPending, closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

DeferWait ==
    /\ pc = "deferWait"
    /\ WaitsChunkSave => saver \in {"none", "done"}
    /\ pc' = "close"
    /\ act' = "ChunkSaveWait"
    /\ UNCHANGED <<opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, saver,
                   closed, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

CloseStore ==
    /\ pc = "close"
    /\ closed' = TRUE
    /\ stores' = stores - 1
    /\ pc' = "ret"
    /\ act' = "CloseStore"
    /\ UNCHANGED <<opener, hadPending, pendingLeft, onceDone, chunkPuts, saver, tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED ghostVars

\* The caller cancels ctx; parallel's ctx inherits it unless a cause is set.
Cancel ==
    /\ ~parentDone
    /\ pc # "ret"
    /\ parentDone' = TRUE
    /\ cause' = IF cause = "none" THEN "cancel" ELSE cause
    /\ act' = "Cancel"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, wpc, witem, wshort, wkind, callState, got, saved, reported,
                   runLock, cbMu, inRunCb, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

(* ---- the chunk-save goroutine (chunkSaveWG.Go) ---- *)

SaverPut(ok) ==
    /\ saver = "put"
    /\ saver' = IF ok THEN "done" ELSE "cbWait"
    /\ writeAfterClose' = (writeAfterClose \/ closed)
    /\ act' = IF ok THEN "PutChunks" ELSE "PutChunksFails"
    /\ UNCHANGED <<pc, opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, closed,
                   tasksExisted>>
    /\ UNCHANGED runVars /\ UNCHANGED cbAfterReturn

\* onCacheError: cbMu.Lock(); q.OnCacheError(err); cbMu.Unlock()
SaverCbEnter ==
    /\ saver = "cbWait"
    /\ EngineCbMu => cbMu = 0
    /\ cbMu' = IF EngineCbMu THEN Saver ELSE cbMu
    /\ inUserCb' = inUserCb \cup {Saver}
    /\ saver' = "cbExit"
    /\ act' = "SaverOnCacheError"
    /\ UNCHANGED <<pc, opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, closed,
                   tasksExisted>>
    /\ UNCHANGED <<next, wpc, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, inRunCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

SaverCbExit ==
    /\ saver = "cbExit"
    /\ cbMu' = IF cbMu = Saver THEN 0 ELSE cbMu
    /\ inUserCb' = inUserCb \ {Saver}
    /\ saver' = "done"
    /\ act' = "SaverOnCacheErrorDone"
    /\ UNCHANGED <<pc, opener, stores, hadPending, pendingLeft, onceDone, chunkPuts, closed,
                   tasksExisted>>
    /\ UNCHANGED <<next, wpc, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, inRunCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

(* ---- parallel's workers running ask ---- *)

\* for { if ctx.Err() != nil { return } ... : the check, then (a separate step,
\* so another worker can fail in between) the claim.
Check(w) ==
    /\ wpc[w] = "top"
    /\ wpc' = [wpc EXCEPT ![w] = IF WorkerChecksCtx /\ cause # "none" THEN "exit" ELSE "claim"]
    /\ act' = "CheckCtx"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, cbMu, inRunCb, inUserCb, startedAfterCause,
                   runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* i := int(next.Add(1)) - 1; if i >= len(items) { return }; fn(ctx, items[i])
Take(w) ==
    /\ wpc[w] = "claim"
    /\ IF next >= N
       THEN /\ wpc' = [wpc EXCEPT ![w] = "exit"]
            /\ UNCHANGED <<next, witem, callState, startedAfterCause>>
       ELSE /\ next' = next + 1
            /\ witem' = [witem EXCEPT ![w] = next]
            /\ callState' = [callState EXCEPT ![next] = "inflight"]
            /\ wpc' = [wpc EXCEPT ![w] = "ask"]
            /\ startedAfterCause' = startedAfterCause + (IF cause # "none" THEN 1 ELSE 0)
    /\ act' = "Claim"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<wshort, wkind, got, saved, reported, cause, parentDone, runLock, cbMu,
                   inRunCb, inUserCb, runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* client.Ask returns. "fail": a Jev error or a wrong chunk count, nothing to
\* save: cancel(err) and return.
AskFails(w) ==
    /\ wpc[w] = "ask"
    /\ callState' = [callState EXCEPT ![witem[w]] = "failed"]
    /\ cause' = IF cause = "none" THEN "jev" ELSE cause
    /\ wpc' = [wpc EXCEPT ![w] = "exit"]
    /\ act' = "AskFails"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, got, saved, reported, parentDone, runLock,
                   cbMu, inRunCb, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* "ok": both chunks answered; "short": the first chunk answered, too few
\* answers for the second. Either way the answered chunks may reach OnMatch.
AskAnswers(w, short, anyMatch) ==
    /\ wpc[w] = "ask"
    /\ got' = [got EXCEPT ![witem[w]] = IF short THEN 1 ELSE 2]
    /\ wshort' = [wshort EXCEPT ![w] = short]
    /\ wkind' = [wkind EXCEPT ![w] = "match"]
    /\ wpc' = [wpc EXCEPT ![w] = IF anyMatch THEN "cbRun" ELSE "save"]
    /\ act' = IF short THEN "AskShort" ELSE "AskOK"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, callState, saved, reported, cause, parentDone, runLock,
                   cbMu, inRunCb, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* callbacks.Lock(), then into opts.OnMatch / opts.OnCacheError.
CbRunEnter(w) ==
    /\ wpc[w] = "cbRun"
    /\ CallbacksLocked => runLock = 0
    /\ runLock' = IF CallbacksLocked THEN w ELSE runLock
    /\ inRunCb' = inRunCb \cup {w}
    /\ cbAfterReturn' = (cbAfterReturn \/ runReturned)
    /\ wpc' = [wpc EXCEPT ![w] = "cbUser"]
    /\ act' = "RunCallbackEnter"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, cbMu, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED writeAfterClose

\* Engine's wrapper: cbMu.Lock(); q.OnMatch(...) / q.OnCacheError(...)
CbUserEnter(w) ==
    /\ wpc[w] = "cbUser"
    /\ EngineCbMu => cbMu = 0
    /\ cbMu' = IF EngineCbMu THEN w ELSE cbMu
    /\ inUserCb' = inUserCb \cup {w}
    /\ wpc' = [wpc EXCEPT ![w] = "cbExit"]
    /\ act' = "UserCallbackEnter"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, callState, got, saved, reported, cause,
                   parentDone, runLock, inRunCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* Both callbacks return; cbMu.Unlock(); callbacks.Unlock() (deferred for
\* OnCacheError). After OnMatch the worker saves; after OnCacheError it goes on.
CbExit(w) ==
    /\ wpc[w] = "cbExit"
    /\ cbMu' = IF cbMu = w THEN 0 ELSE cbMu
    /\ inUserCb' = inUserCb \ {w}
    /\ inRunCb' = inRunCb \ {w}
    /\ runLock' = IF runLock = w /\ (wkind[w] = "match" \/ ReleasesOnCacheError)
                  THEN 0 ELSE runLock
    /\ reported' = IF wkind[w] = "cacheerr"
                   THEN [reported EXCEPT ![witem[w]] = TRUE] ELSE reported
    /\ wpc' = [wpc EXCEPT ![w] = IF wkind[w] = "match" THEN "save" ELSE "after"]
    /\ act' = "CallbacksReturn"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, callState, got, saved, cause, parentDone,
                   startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

\* save(): store.PutAnswers(answers); on error cacheError(err). A short call
\* saves the chunks before the short one first (when SaveBeforeShortError).
Save(w, ok) ==
    /\ wpc[w] = "save"
    /\ LET i     == witem[w]
           skip  == wshort[w] /\ ~SaveBeforeShortError
       IN IF skip
          THEN /\ wpc' = [wpc EXCEPT ![w] = "after"]
               /\ UNCHANGED <<saved, wkind, writeAfterClose>>
          ELSE /\ writeAfterClose' = (writeAfterClose \/ closed)
               /\ IF ok
                  THEN /\ saved' = [saved EXCEPT ![i] = got[i]]
                       /\ wpc' = [wpc EXCEPT ![w] = "after"]
                       /\ UNCHANGED wkind
                  ELSE /\ UNCHANGED saved
                       /\ wkind' = [wkind EXCEPT ![w] = "cacheerr"]
                       /\ wpc' = [wpc EXCEPT ![w] = IF CacheErrorReported THEN "cbRun" ELSE "after"]
    /\ act' = IF ok THEN "PutAnswers" ELSE "PutAnswersFails"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, callState, got, reported, cause, parentDone, runLock,
                   cbMu, inRunCb, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED cbAfterReturn

\* ask returns: nil after a full answer, the "short" error otherwise
\* (cancel(err) and the worker returns).
After(w) ==
    /\ wpc[w] = "after"
    /\ LET i == witem[w]
       IN IF wshort[w]
          THEN /\ callState' = [callState EXCEPT ![i] = "failed"]
               /\ cause' = IF cause = "none" THEN "jev" ELSE cause
               /\ wpc' = [wpc EXCEPT ![w] = "exit"]
          ELSE /\ callState' = [callState EXCEPT ![i] = "answered"]
               /\ UNCHANGED cause
               /\ wpc' = [wpc EXCEPT ![w] = "top"]
    /\ act' = "AskReturns"
    /\ UNCHANGED engineVars
    /\ UNCHANGED <<next, witem, wshort, wkind, got, saved, reported, parentDone, runLock,
                   cbMu, inRunCb, inUserCb, startedAfterCause, runReturned, runErr>>
    /\ UNCHANGED ghostVars

Progress ==
    \/ Opener \/ WalkFails \/ WalkOK \/ DrainOnWalkError \/ TakeStore
    \/ \E p, f \in BOOLEAN : Load(p, f)
    \/ \E t \in BOOLEAN : RunCached(t)
    \/ RunReturns \/ DeferStart \/ DeferWait \/ CloseStore
    \/ \E ok \in BOOLEAN : SaverPut(ok)
    \/ SaverCbEnter \/ SaverCbExit
    \/ \E w \in Workers :
        \/ Check(w) \/ Take(w) \/ AskFails(w)
        \/ \E s, m \in BOOLEAN : AskAnswers(w, s, m)
        \/ CbRunEnter(w) \/ CbUserEnter(w) \/ CbExit(w)
        \/ \E ok \in BOOLEAN : Save(w, ok)
        \/ After(w)

\* Once Search has returned, and every goroutine it started is done, nothing moves.
Finished ==
    /\ pc = "ret"
    /\ ~ENABLED Progress
    /\ UNCHANGED vars

Next == Progress \/ Cancel \/ Finished

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. Run's OnMatch and OnCacheError never overlap ("Calls never overlap").
RunCallbacksExclusive ==
    Cardinality(inRunCb) <= 1

\* 2. The caller's q.OnMatch and q.OnCacheError never overlap, though the
\*    chunk-save goroutine reports its errors while Run's workers report theirs.
UserCallbacksExclusive ==
    Cardinality(inUserCb) <= 1

\* 3. No Run callback starts after Run has returned.
NoCallbackAfterRunReturn ==
    ~cbAfterReturn

\* 4. Run never returns a partial result as complete: without an error, every
\*    Jev call was answered.
SuccessMeansComplete ==
    (runReturned /\ ~runErr /\ tasksExisted) => \A i \in Calls : callState[i] = "answered"

\* 5. No lost work: once Run returns, every answer Jev gave is saved, or its
\*    failed save reached OnCacheError, even when the search failed.
NoLostAnswers ==
    runReturned =>
        \A i \in Calls : got[i] > 0 => (saved[i] = got[i] \/ reported[i])

\* 6. parallel "stops at the first error": once a call fails or the caller
\*    cancels, each worker starts at most the one call it had already checked
\*    ctx for (and that call gets the cancelled ctx).
BoundedWorkAfterFailure ==
    startedAfterCause <= W

\* 7. Fresh chunk layouts are saved at most once.
ChunkLayoutsSavedOnce ==
    chunkPuts <= 1

\* 8. Fresh chunk layouts are saved before Search returns, whichever way it ends.
ChunkLayoutsSavedBeforeReturn ==
    (pc = "ret" /\ hadPending) => saver = "done"

\* 9. No cache write starts after the store is closed.
NoWriteAfterClose ==
    ~writeAfterClose

\* 10. Search never leaves a store open, even when walk fails.
NoLeakedStore ==
    (pc = "ret" /\ opener # "running") => stores = 0

\* 11. No deadlock: until Search returns something can always move, even when
\*     every worker fails at once.
NoDeadlock ==
    pc = "ret" \/ ENABLED Progress

=============================================================================
