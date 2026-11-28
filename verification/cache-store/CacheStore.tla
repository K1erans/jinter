------------------------------ MODULE CacheStore ------------------------------
(* Formal model of jinter's SQLite answer cache, cache/sqlite.go:
     - PutAnswers' group commit (putMu, putActive, putQueue, the lead/done
       hand-off in finishPut) feeding commitAnswers' INSERT OR IGNORE;
     - Get's read transaction followed by its separate last_used touch;
     - the daily cleanup in Open, which deletes rows unused for staleAfter;
     - Close, and calls made after it;
     - another process sharing the file (WAL), which may hold the write lock.

   Three callers each save one answer; c1 and c2 race on key k1 with
   different values (the interface promises equal values for one key, but
   the store must never mix them either way), c3 saves k2. A caller whose
   put returned may then Get its key. Time is in days:
     TouchAfter = 1   (touchAfter = 24h: last_used refreshed at most daily)
     StaleAfter = 2   (staleAfter = 30 days, scaled down; MaxDay = 3)
   Every switch constant mirrors one guard in cache/sqlite.go (anchors.tsv). *)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    QueuesWhenActive,     \* PutAnswers (cache/sqlite.go:1321): if !c.putActive, lead; else queue
    DoneAfterCommit,      \* PutAnswers (cache/sqlite.go:1340-1342): r.done <- err only after commitAnswerBatches
    FinishHandsOffQueue,  \* finishPut (cache/sqlite.go:1351): clear putActive only when the queue is empty
    InsertOrIgnore,       \* commitAnswers (cache/sqlite.go:1406): INSERT OR IGNORE keeps the stored value
    TouchesStale,         \* Get (cache/sqlite.go:628, 755-757): touch rows with last_used < now - touchAfter
    CleanupUsesStaleAfter,\* cleanupNoLock (cache/sqlite.go:496): delete last_used < now - staleAfter
    TouchErrorFailsRead,  \* Get/GetInto (cache/sqlite.go:755-757, 924-926): a failed touch returns an error
    ChecksClosed,         \* Get/commitAnswers: return an error when c.tls == nil (closed)
    CloseChecksClosed     \* Close (cache/sqlite.go:271): if c.tls == nil { return nil }

Callers == {"c1", "c2", "c3"}
Keys    == {"k1", "k2"}
KeyOf(c) == IF c = "c3" THEN "k2" ELSE "k1"
ValOf(c) == CASE c = "c1" -> 1 [] c = "c2" -> 2 [] c = "c3" -> 3
Readers == {"c1", "c3"}  \* callers that Get after their put (c2 mirrors c1; left out for size)
TouchAfter == 1
StaleAfter == 2
MaxDay     == 3

VARIABLES
    pc,            \* caller: "start","direct","queued","leading","notify","finish","returned","getting","touching","done"
    putActive,     \* c.putActive
    queue,         \* c.putQueue (sequence of callers)
    batch,         \* batch[c]: callers c commits for (itself first)
    leadMsg,       \* leadMsg[c]: batch handed to c over req.lead (empty set if none)
    doneMsg,       \* doneMsg[c]: "none", "ok" or "err" received over req.done
    result,        \* result[c]: what c's PutAnswers returned ("none","ok","err")
    commitRes,     \* commitRes[c]: outcome of the commit c led ("none","ok","err")
    dbVal,         \* answers.noul per key (0 = no row)
    dbUsed,        \* answers.last_used per key (day)
    day,           \* now(), in days
    lastCleanup,   \* meta.last_cleanup
    otherLock,     \* another process holds the write lock past busy_timeout
    lockUses,      \* how many times otherLock has changed (bound)
    closed,        \* Close has run (c.tls == nil)
    readFound,     \* readFound[c]: c's Get found its row
    getRes,        \* getRes[c]: "none","ok","err"
    recordedUse,   \* recordedUse[k]: last day a Get left k's last_used within TouchAfter (-1 never)
    overwrote,     \* ghost: a write changed a stored value
    usedAfterClose,\* ghost: a call touched the freed handle
    doubleFree,    \* ghost: Close freed the handle twice
    act

vars == <<pc, putActive, queue, batch, leadMsg, doneMsg, result, commitRes, dbVal,
          dbUsed, day, lastCleanup, otherLock, lockUses, closed, readFound, getRes,
          recordedUse, overwrote, usedAfterClose, doubleFree, act>>

Range(s) == {s[i] : i \in 1..Len(s)}

Init ==
    /\ pc = [c \in Callers |-> "start"]
    /\ putActive = FALSE
    /\ queue = <<>>
    /\ batch = [c \in Callers |-> {}]
    /\ leadMsg = [c \in Callers |-> {}]
    /\ doneMsg = [c \in Callers |-> "none"]
    /\ result = [c \in Callers |-> "none"]
    /\ commitRes = [c \in Callers |-> "none"]
    /\ dbVal = [k \in Keys |-> 0]
    /\ dbUsed = [k \in Keys |-> 0]
    /\ day = 0
    /\ lastCleanup = 0
    /\ otherLock = FALSE
    /\ lockUses = 0
    /\ closed = FALSE
    /\ readFound = [c \in Callers |-> FALSE]
    /\ getRes = [c \in Callers |-> "none"]
    /\ recordedUse = [k \in Keys |-> -1]
    /\ overwrote = FALSE
    /\ usedAfterClose = FALSE
    /\ doubleFree = FALSE
    /\ act = "Open"

DbVars == <<dbVal, dbUsed, overwrote>>

\* PutAnswers: lock putMu; lead if no put is active, else join the queue.
PutStart(c) ==
    /\ pc[c] = "start"
    /\ IF ~putActive \/ ~QueuesWhenActive
       THEN /\ putActive' = TRUE
            /\ pc' = [pc EXCEPT ![c] = "direct"]
            /\ batch' = [batch EXCEPT ![c] = {c}]
            /\ UNCHANGED queue
       ELSE /\ queue' = Append(queue, c)
            /\ pc' = [pc EXCEPT ![c] = "queued"]
            /\ UNCHANGED <<putActive, batch>>
    /\ act' = "PutStart"
    /\ UNCHANGED <<leadMsg, doneMsg, result, commitRes, DbVars, day, lastCleanup, otherLock, lockUses,
                   closed, readFound, getRes, recordedUse, usedAfterClose, doubleFree>>

\* A queued caller receives its batch over req.lead and becomes the leader.
TakeLead(c) ==
    /\ pc[c] = "queued"
    /\ leadMsg[c] # {}
    /\ pc' = [pc EXCEPT ![c] = "leading"]
    /\ batch' = [batch EXCEPT ![c] = leadMsg[c]]
    /\ leadMsg' = [leadMsg EXCEPT ![c] = {}]
    /\ act' = "TakeLead"
    /\ UNCHANGED <<putActive, queue, doneMsg, result, commitRes, DbVars, day, lastCleanup,
                   otherLock, lockUses, closed, readFound, getRes, recordedUse, usedAfterClose, doubleFree>>

\* A queued caller receives its batch's outcome over req.done and returns it.
TakeDone(c) ==
    /\ pc[c] = "queued"
    /\ doneMsg[c] # "none"
    /\ pc' = [pc EXCEPT ![c] = "returned"]
    /\ result' = [result EXCEPT ![c] = doneMsg[c]]
    /\ act' = "TakeDone"
    /\ UNCHANGED <<putActive, queue, batch, leadMsg, doneMsg, commitRes, DbVars, day,
                   lastCleanup, otherLock, lockUses, closed, readFound, getRes, recordedUse,
                   usedAfterClose, doubleFree>>

\* commitAnswers under dbMu: one IMMEDIATE transaction with INSERT OR IGNORE
\* for every answer in the batch. It fails when another process holds the
\* write lock past busy_timeout, or (with ChecksClosed) when closed.
Commit(c) ==
    /\ pc[c] \in {"direct", "leading", "notify", "finish"} \* the last two only in the notify-first mutant
    /\ commitRes[c] = "none"
    /\ LET fails  == otherLock \/ (closed /\ ChecksClosed)
           keysIn == {KeyOf(m) : m \in batch[c]}
           \* first answer in key order wins within one statement (stable sort)
           pick(k) == CHOOSE m \in batch[c] : KeyOf(m) = k /\
                         \A n \in batch[c] : KeyOf(n) = k => ValOf(m) <= ValOf(n)
       IN /\ commitRes' = [commitRes EXCEPT ![c] = IF fails THEN "err" ELSE "ok"]
          /\ usedAfterClose' = (usedAfterClose \/ (closed /\ ~ChecksClosed))
          /\ IF fails
             THEN UNCHANGED DbVars
             ELSE /\ dbVal' = [k \in Keys |->
                        IF k \in keysIn /\ (dbVal[k] = 0 \/ ~InsertOrIgnore)
                        THEN ValOf(pick(k)) ELSE dbVal[k]]
                  /\ dbUsed' = [k \in Keys |->
                        IF k \in keysIn /\ (dbVal[k] = 0 \/ ~InsertOrIgnore)
                        THEN day ELSE dbUsed[k]]
                  /\ overwrote' = (overwrote \/ \E k \in keysIn :
                        dbVal[k] # 0 /\ ~InsertOrIgnore /\ ValOf(pick(k)) # dbVal[k])
    /\ pc' = [pc EXCEPT ![c] = IF pc[c] \in {"direct", "leading"} THEN "notify" ELSE pc[c]]
    /\ act' = "Commit"
    /\ UNCHANGED <<putActive, queue, batch, leadMsg, doneMsg, result, day, lastCleanup,
                   otherLock, lockUses, closed, readFound, getRes, recordedUse, doubleFree>>

\* The leader sends the outcome to the rest of its batch (r.done <- err).
\* With ~DoneAfterCommit the mutant tells them "ok" before committing.
Notify(c) ==
    /\ pc[c] \in IF DoneAfterCommit THEN {"notify"} ELSE {"notify", "leading"}
    /\ (DoneAfterCommit => commitRes[c] # "none")
    /\ \A m \in batch[c] \ {c} : doneMsg[m] = "none"
    /\ LET out == IF commitRes[c] = "none" THEN "ok" ELSE commitRes[c]
       IN doneMsg' = [m \in Callers |-> IF m \in batch[c] \ {c} THEN out ELSE doneMsg[m]]
    /\ pc' = [pc EXCEPT ![c] = "finish"]
    /\ act' = "Notify"
    /\ UNCHANGED <<putActive, queue, batch, leadMsg, result, commitRes, DbVars, day,
                   lastCleanup, otherLock, lockUses, closed, readFound, getRes, recordedUse,
                   usedAfterClose, doubleFree>>

\* finishPut: under putMu, clear putActive if nothing queued, else hand the
\* whole queue to its first caller as the next batch. The leader then
\* returns its own commit outcome.
Finish(c) ==
    /\ pc[c] = "finish"
    /\ commitRes[c] # "none"
    /\ IF queue = <<>> \/ ~FinishHandsOffQueue
       THEN /\ putActive' = FALSE
            /\ UNCHANGED <<queue, leadMsg>>
       ELSE /\ leadMsg' = [leadMsg EXCEPT ![Head(queue)] = Range(queue)]
            /\ queue' = <<>>
            /\ UNCHANGED putActive
    /\ pc' = [pc EXCEPT ![c] = "returned"]
    /\ result' = [result EXCEPT ![c] = commitRes[c]]
    /\ act' = "Finish"
    /\ UNCHANGED <<batch, doneMsg, commitRes, DbVars, day, lastCleanup, otherLock, lockUses, closed,
                   readFound, getRes, recordedUse, usedAfterClose, doubleFree>>

\* Get: read transaction under dbMu, then (rolled back) a separate write
\* transaction touching rows with last_used < now - touchAfter.
GetRead(c) ==
    /\ pc[c] = "returned"
    /\ c \in Readers
    /\ LET k == KeyOf(c)
           found == dbVal[k] # 0 /\ ~(closed /\ ChecksClosed)
           needTouch == found /\ TouchesStale /\ dbUsed[k] < day - TouchAfter
       IN /\ readFound' = [readFound EXCEPT ![c] = found]
          /\ usedAfterClose' = (usedAfterClose \/ (closed /\ ~ChecksClosed))
          /\ IF needTouch
             THEN /\ pc' = [pc EXCEPT ![c] = "touching"]
                  /\ UNCHANGED <<getRes, recordedUse>>
             ELSE /\ pc' = [pc EXCEPT ![c] = "done"]
                  /\ getRes' = [getRes EXCEPT ![c] =
                                  IF closed /\ ChecksClosed THEN "err" ELSE "ok"]
                  /\ recordedUse' = IF found THEN [recordedUse EXCEPT ![k] = day] ELSE recordedUse
    /\ act' = "GetRead"
    /\ UNCHANGED <<putActive, queue, batch, leadMsg, doneMsg, result, commitRes, DbVars, day,
                   lastCleanup, otherLock, lockUses, closed, doubleFree>>

GetTouch(c) ==
    /\ pc[c] = "touching"
    /\ LET k == KeyOf(c)
           fails == otherLock \/ (closed /\ ChecksClosed)
       IN /\ IF fails
             THEN /\ getRes' = [getRes EXCEPT ![c] = IF TouchErrorFailsRead THEN "err" ELSE "ok"]
                  /\ UNCHANGED <<dbUsed, recordedUse>>
             ELSE /\ getRes' = [getRes EXCEPT ![c] = "ok"]
                  /\ dbUsed' = IF dbVal[k] # 0 THEN [dbUsed EXCEPT ![k] = day] ELSE dbUsed
                  /\ recordedUse' = IF dbVal[k] # 0 THEN [recordedUse EXCEPT ![k] = day]
                                    ELSE recordedUse
          /\ usedAfterClose' = (usedAfterClose \/ (closed /\ ~ChecksClosed))
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ act' = "GetTouch"
    /\ UNCHANGED <<putActive, queue, batch, leadMsg, doneMsg, result, commitRes, dbVal,
                   overwrote, day, lastCleanup, otherLock, lockUses, closed, readFound, doubleFree>>

\* A day passes.
Tick ==
    /\ day < MaxDay
    /\ day' = day + 1
    /\ act' = "Tick"
    /\ UNCHANGED <<pc, putActive, queue, batch, leadMsg, doneMsg, result, commitRes, DbVars,
                   lastCleanup, otherLock, lockUses, closed, readFound, getRes, recordedUse,
                   usedAfterClose, doubleFree>>

\* Some process's Open runs the daily cleanup (shared meta.last_cleanup).
Cleanup ==
    /\ day - lastCleanup >= 1
    /\ ~otherLock
    /\ LET limit == IF CleanupUsesStaleAfter THEN StaleAfter ELSE TouchAfter
           gone(k) == dbVal[k] # 0 /\ dbUsed[k] < day - limit
       IN /\ dbVal' = [k \in Keys |-> IF gone(k) THEN 0 ELSE dbVal[k]]
          /\ dbUsed' = [k \in Keys |-> IF gone(k) THEN 0 ELSE dbUsed[k]]
    /\ lastCleanup' = day
    /\ act' = "Cleanup"
    /\ UNCHANGED <<pc, putActive, queue, batch, leadMsg, doneMsg, result, commitRes, overwrote,
                   day, otherLock, lockUses, closed, readFound, getRes, recordedUse, usedAfterClose,
                   doubleFree>>

\* Another process takes the write lock for longer than busy_timeout, once,
\* and later lets it go (bounded to keep the state space small).
OtherLock ==
    /\ lockUses < 2
    /\ lockUses' = lockUses + 1
    /\ otherLock' = ~otherLock
    /\ act' = IF otherLock THEN "OtherUnlock" ELSE "OtherLock"
    /\ UNCHANGED <<pc, putActive, queue, batch, leadMsg, doneMsg, result, commitRes, DbVars,
                   day, lastCleanup, closed, readFound, getRes, recordedUse,
                   usedAfterClose, doubleFree>>

\* Close: frees the handle; a second Close returns nil (c.tls == nil).
Close ==
    /\ ~doubleFree
    /\ doubleFree' = (doubleFree \/ (closed /\ ~CloseChecksClosed))
    /\ closed' = TRUE
    /\ act' = "Close"
    /\ UNCHANGED <<pc, putActive, queue, batch, leadMsg, doneMsg, result, commitRes, DbVars,
                   day, lastCleanup, otherLock, lockUses, readFound, getRes, recordedUse,
                   usedAfterClose>>

Next ==
    \/ \E c \in Callers : PutStart(c) \/ TakeLead(c) \/ TakeDone(c) \/ Commit(c)
                          \/ Notify(c) \/ Finish(c) \/ GetRead(c) \/ GetTouch(c)
    \/ Tick \/ Cleanup \/ OtherLock \/ Close

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. A put that returned nil has its key stored (a value is never acknowledged
\*    before it is committed), until cleanup ages the row out.
AckedPutDurable ==
    \A c \in Callers : (result[c] = "ok" /\ day <= StaleAfter) => dbVal[KeyOf(c)] # 0

\* 2. The group-commit queue is never left without a leader to drain it.
QueueNeverOrphaned ==
    queue # <<>> => putActive

\* 3. At most one PutAnswers call leads a commit at a time.
AtMostOneLeader ==
    Cardinality({c \in Callers : pc[c] \in {"direct", "leading", "notify", "finish"}}) <= 1

\* 4. A stored answer is never replaced, and every stored value is one a
\*    caller wrote for that key (never another key's).
StoredValueStable ==
    /\ ~overwrote
    /\ \A k \in Keys : dbVal[k] \in {0} \cup {ValOf(c) : c \in {m \in Callers : KeyOf(m) = k}}

\* 5. A row a Get used is kept for at least StaleAfter - TouchAfter days: its
\*    last_used was within TouchAfter, or the touch brought it up to date. (A
\*    touch that failed doesn't count as a use: the row may then age out early.)
RecordedUseKept ==
    \A k \in Keys : (recordedUse[k] >= 0 /\ day - recordedUse[k] <= StaleAfter - TouchAfter)
                    => dbVal[k] # 0

\* 6. A Get that read its row never fails because the last_used touch failed.
\*    (Fixed: Get/GetInto/GetChunks ignore a failed touch; TouchErrorFailsRead = FALSE.)
ReadNotLostToTouch ==
    \A c \in Callers : (readFound[c] /\ getRes[c] # "none") => getRes[c] = "ok"

\* 7. No call touches the handle after Close.
\*    (Fixed: every call checks c.tls == nil under dbMu and returns ErrClosed.)
NoUseAfterClose ==
    ~usedAfterClose

\* 8. Close is idempotent.
CloseIdempotent ==
    ~doubleFree

=============================================================================
