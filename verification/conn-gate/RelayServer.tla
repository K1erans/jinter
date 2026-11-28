---------------------------- MODULE RelayServer ----------------------------
(* Formal model of ServeRelay in jev/relay.go: the relay ends once no call has
   been in flight for its idle timeout, and keeps one connection pool per API
   key (by the Authorization header's hash).

   Two calls, q1 with key k1 and q2 with key k2. A call's request first
   arrives on a connection ("arriving": bytes read, header not complete),
   then is served by ServeHTTP ("active", counted in r.active) and finishes.
   The watcher ticks; once the relay is idle it calls srv.Shutdown, which
   closes the listener, closes connections with no request being served, and
   waits up to 5 s for the handlers still running.

   Every switch constant mirrors one guard in jev/relay.go listed in
   anchors.tsv. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    IdleChecksActive,      \* idleFor (jev/relay.go:240): r.active.Load() == 0
    PerKeyPools,           \* transport (jev/relay.go:266-269): pools keyed by sha256(Authorization)
    CountsArrivingCalls    \* idleFor / connState (jev/relay.go:240, 244): a connection whose request has begun to arrive also keeps the relay up

Calls == {"q1", "q2"}
KeyOf(q) == IF q = "q1" THEN "k1" ELSE "k2"
PoolOf(q) == IF PerKeyPools THEN KeyOf(q) ELSE "k1"

VARIABLES
    phase,       \* [Calls -> {"none","arriving","active","done","dropped","refused"}]
    elapsed,     \* the idle timeout has passed since r.lastUsed
    server,      \* "serving", "stopping" (Shutdown running), "returned" (ServeRelay returned)
    poolKey,     \* [{"k1","k2"} -> {"", "k1", "k2"}]: the key whose calls opened each pool
    crossKey,         \* ghost: a call used a pool opened by another key's call
    stoppedBusy,      \* ghost: the watcher stopped the relay while a call was in ServeHTTP
    droppedCall,      \* ghost: a call whose request had begun to arrive was dropped
    returnedBusy,     \* ghost: ServeRelay returned while a call was still being served
    act

vars == <<phase, elapsed, server, poolKey, crossKey, stoppedBusy, droppedCall, returnedBusy, act>>
Ghosts == <<crossKey, stoppedBusy, droppedCall, returnedBusy>>

Active   == {q \in Calls : phase[q] = "active"}
Arriving == {q \in Calls : phase[q] = "arriving"}

Init ==
    /\ phase = [q \in Calls |-> "none"]
    /\ elapsed = FALSE
    /\ server = "serving"
    /\ poolKey = [k \in {"k1", "k2"} |-> ""]
    /\ crossKey = FALSE /\ stoppedBusy = FALSE /\ droppedCall = FALSE /\ returnedBusy = FALSE
    /\ act = <<"init", "">>

\* A connection is accepted and the request's first bytes are read.
Arrive(q) ==
    /\ server = "serving" /\ phase[q] = "none"
    /\ phase' = [phase EXCEPT ![q] = "arriving"]
    /\ act' = <<"Arrive", q>>
    /\ UNCHANGED <<elapsed, server, poolKey, Ghosts>>

\* After Shutdown closed the listener, a new call can't connect; the client
\* goes direct (relayDialError), which is safe: nothing was sent.
Refused(q) ==
    /\ server # "serving" /\ phase[q] = "none"
    /\ phase' = [phase EXCEPT ![q] = "refused"]
    /\ act' = <<"Refused", q>>
    /\ UNCHANGED <<elapsed, server, poolKey, Ghosts>>

\* The header is complete: ServeHTTP runs (jev/relay.go:293-299) and picks
\* its key's pool (jev/relay.go:334).
Serve(q) ==
    /\ phase[q] = "arriving"
    /\ phase' = [phase EXCEPT ![q] = "active"]
    /\ elapsed' = FALSE \* r.touch()
    /\ LET p == PoolOf(q) IN
       /\ poolKey' = IF poolKey[p] = "" THEN [poolKey EXCEPT ![p] = KeyOf(q)] ELSE poolKey
       /\ crossKey' = (crossKey \/ (poolKey[p] # "" /\ poolKey[p] # KeyOf(q)))
    /\ act' = <<"Serve", q>>
    /\ UNCHANGED <<server, stoppedBusy, droppedCall, returnedBusy>>

Finish(q) ==
    /\ phase[q] = "active"
    /\ phase' = [phase EXCEPT ![q] = "done"]
    /\ elapsed' = FALSE \* deferred r.touch()
    /\ act' = <<"Finish", q>>
    /\ UNCHANGED <<server, poolKey, Ghosts>>

\* Wall-clock time passes the idle timeout since lastUsed.
Tick ==
    /\ ~elapsed /\ server = "serving"
    /\ elapsed' = TRUE
    /\ act' = <<"Tick", "">>
    /\ UNCHANGED <<phase, server, poolKey, Ghosts>>

\* watch sees idleFor(now) and returns; ServeRelay calls srv.Shutdown (jev/relay.go:211, 239-241).
Stop ==
    /\ server = "serving" /\ elapsed
    /\ IdleChecksActive => Active = {}
    /\ CountsArrivingCalls => Arriving = {}
    /\ server' = "stopping"
    /\ stoppedBusy' = (stoppedBusy \/ Active # {})
    /\ act' = <<"Stop", "">>
    /\ UNCHANGED <<phase, elapsed, poolKey, crossKey, droppedCall, returnedBusy>>

\* Shutdown closes a connection that has no request being served, even one
\* whose request has begun to arrive (seen in a Go repro: ServeRelay returned
\* nil and the call never reached the origin).
DropArriving(q) ==
    /\ server # "serving" /\ phase[q] = "arriving"
    /\ phase' = [phase EXCEPT ![q] = "dropped"]
    /\ droppedCall' = TRUE
    /\ act' = <<"DropArriving", q>>
    /\ UNCHANGED <<elapsed, server, poolKey, crossKey, stoppedBusy, returnedBusy>>

\* Shutdown returns: when no handler is left, or after its 5 s timeout
\* (jev/relay.go:181-183).
Return(timedOut) ==
    /\ server = "stopping"
    /\ Arriving = {}
    /\ IF timedOut THEN Active # {} ELSE Active = {}
    /\ server' = "returned"
    /\ returnedBusy' = (returnedBusy \/ Active # {})
    /\ act' = <<IF timedOut THEN "ReturnAfterTimeout" ELSE "Return", "">>
    /\ UNCHANGED <<phase, elapsed, poolKey, crossKey, stoppedBusy, droppedCall>>

Next ==
    \/ \E q \in Calls : Arrive(q) \/ Refused(q) \/ Serve(q) \/ Finish(q) \/ DropArriving(q)
    \/ Tick \/ Stop
    \/ \E t \in BOOLEAN : Return(t)

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. Calls with different keys never share a pool (so never a connection).
KeysSeparate == ~crossKey

\* 2. The idle timeout never stops the relay while ServeHTTP is running.
IdleOnlyWhenNoneActive == ~stoppedBusy

\* 3. A call whose request has reached the relay is served, never dropped by
\*    the idle shutdown.
NoArrivingCallDropped == ~droppedCall

\* 4. ServeRelay returns only once every call it took has been served.
ReturnsOnlyWhenDrained == ~returnedBusy

=============================================================================
