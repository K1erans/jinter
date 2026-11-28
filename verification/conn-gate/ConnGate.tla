------------------------------ MODULE ConnGate ------------------------------
(* Formal model of jev/firstconn.go: firstConnGate holds back calls to an HTTPS
   origin until the first call has a connection, so a burst shares one HTTP/2
   connection instead of each call paying its own TCP and TLS handshake.

   Three callers: c1 and c2 call host A, c3 calls host B. c1 and c2 may call
   twice (Rounds), so a second burst after the pool emptied is covered. The
   transport is HTTP/2: one connection per host serves every call (pool).

   Every switch constant mirrors one guard in jev/firstconn.go listed in
   anchors.tsv. In-flight here lasts until the call finishes; in the code
   (hostGate.inflight) it ends when RoundTrip returns, while the response body
   still holds the connection, so the pool can't expire it either way. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    OpensOnReturn,               \* first (jev/firstconn.go:104-112): the deferred open() releases waiters however the first call ends
    GatesPerHost,                \* RoundTrip (jev/firstconn.go:56-59): gates are keyed by req.URL.Host
    ClosesBodyOnCancel,          \* RoundTrip (jev/firstconn.go:81-85): a cancelled waiter closes req.Body
    KeepsDialingGate,            \* CloseIdleConnections (jev/firstconn.go:131-133): an unopened gate is kept
    ReArmsWhenIdle,              \* RoundTrip (jev/firstconn.go:65): a call arriving with nothing in flight to its host goes first again
    RetriesGateAfterFailedFirst  \* first (jev/firstconn.go:108-110) and RoundTrip (jev/firstconn.go:80): a first call that got no connection drops its gate; its waiters re-enter the gate

Callers == {"c1", "c2", "c3"}
Hosts   == {"A", "B"}
\* c1 and c2 call twice, so a second burst after the pool emptied is covered;
\* c3 calls once, which is all host isolation needs.
Rounds(c) == IF c = "c3" THEN 1 ELSE 2
HostOf(c) == IF c = "c3" THEN "B" ELSE "A"
\* The gate a caller uses: per host, or one shared gate in the mutant.
GateOf(c) == IF GatesPerHost THEN HostOf(c) ELSE "A"

VARIABLES
    gate,        \* [Hosts -> Nat]: generation of the chan in g.hosts[host], 0 = no entry
    nextGen,     \* the generation the next make(chan struct{}) gets
    closed,      \* set of generations whose chan has been closed
    owner,       \* [Hosts -> Callers \cup {"none"}]: the first call of the chan in g.hosts
    pool,        \* [Hosts -> {"empty","conn"}]: the transport's HTTP/2 connection to the host
    pc,          \* [Callers -> {"idle","waiting","rt","dialing","using","done"}]
    isFirst,     \* [Callers -> BOOLEAN]
    waitGen,     \* [Callers -> Nat]: the chan a waiter selects on, or a first call's own chan
    round,       \* [Callers -> 0..2]: calls made so far
    dialFailed,  \* ghost: some dial has failed
    bodyLeak,    \* ghost: a cancelled waiter returned without closing req.Body
    crossHost,   \* ghost: a caller waited on another host's first call
    act

vars == <<gate, nextGen, closed, owner, pool, pc, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost, act>>

InFlight(h) == {c \in Callers : HostOf(c) = h /\ pc[c] \in {"rt", "dialing", "using"}}
Closed(g) == g \in closed
Armed(h) == gate[h] # 0 /\ ~Closed(gate[h])
Opened(h) == gate[h] # 0 /\ Closed(gate[h])

Init ==
    /\ gate = [h \in Hosts |-> 0]
    /\ nextGen = 1
    /\ closed = {}
    /\ owner = [h \in Hosts |-> "none"]
    /\ pool = [h \in Hosts |-> "empty"]
    /\ pc = [c \in Callers |-> "idle"]
    /\ isFirst = [c \in Callers |-> FALSE]
    /\ waitGen = [c \in Callers |-> 0]
    /\ round = [c \in Callers |-> 0]
    /\ dialFailed = FALSE
    /\ bodyLeak = FALSE
    /\ crossHost = FALSE
    /\ act = <<"init", "">>

\* The gate decision in RoundTrip (jev/firstconn.go:57-87) for caller c.
Enter(c) ==
    LET g == GateOf(c)
        reArm == ReArmsWhenIdle /\ Opened(g) /\ InFlight(g) = {}
    IN IF gate[g] = 0 \/ reArm
       THEN /\ gate' = [gate EXCEPT ![g] = nextGen]
            /\ nextGen' = nextGen + 1
            /\ owner' = [owner EXCEPT ![g] = c]
            /\ pc' = [pc EXCEPT ![c] = "rt"]
            /\ isFirst' = [isFirst EXCEPT ![c] = TRUE]
            /\ waitGen' = [waitGen EXCEPT ![c] = nextGen]
            /\ UNCHANGED crossHost
       ELSE IF Armed(g)
       THEN /\ pc' = [pc EXCEPT ![c] = "waiting"]
            /\ waitGen' = [waitGen EXCEPT ![c] = gate[g]]
            /\ crossHost' = (crossHost \/ HostOf(owner[g]) # HostOf(c))
            /\ isFirst' = [isFirst EXCEPT ![c] = FALSE]
            /\ UNCHANGED <<gate, nextGen, owner>>
       ELSE /\ pc' = [pc EXCEPT ![c] = "rt"]
            /\ isFirst' = [isFirst EXCEPT ![c] = FALSE]
            /\ UNCHANGED <<gate, nextGen, owner, waitGen, crossHost>>

Arrive(c) ==
    /\ pc[c] = "idle" /\ round[c] < Rounds(c)
    /\ round' = [round EXCEPT ![c] = round[c] + 1]
    /\ Enter(c)
    /\ act' = <<"Arrive", c>>
    /\ UNCHANGED <<closed, pool, dialFailed, bodyLeak>>

\* <-ready fires (jev/firstconn.go:80): the waiter re-enters the gate (it may
\* become the new first call); with RetriesGateAfterFailedFirst off it goes
\* straight on to the transport, as the code once did.
Wake(c) ==
    /\ pc[c] = "waiting"
    /\ Closed(waitGen[c])
    /\ IF RetriesGateAfterFailedFirst
       THEN Enter(c)
       ELSE /\ pc' = [pc EXCEPT ![c] = "rt"]
            /\ UNCHANGED <<gate, nextGen, owner, isFirst, waitGen, crossHost>>
    /\ act' = <<"Wake", c>>
    /\ UNCHANGED <<closed, pool, round, dialFailed, bodyLeak>>

\* <-req.Context().Done() fires for a waiter (jev/firstconn.go:81-85).
CancelWaiter(c) ==
    /\ pc[c] = "waiting"
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ bodyLeak' = (bodyLeak \/ ~ClosesBodyOnCancel)
    /\ act' = <<"CancelWaiter", c>>
    /\ UNCHANGED <<gate, nextGen, closed, owner, pool, isFirst, waitGen, round, dialFailed, crossHost>>

\* The first call's GotConn or its return: open() closes its own chan once
\* (jev/firstconn.go:93-115). A first call that got no connection also
\* drops its gate (h.ready = nil) so a waiter can go first.
OpenGate(c, gotConn) ==
    LET g == GateOf(c)
        mine == waitGen[c]
        closeIt == isFirst[c] /\ ~Closed(mine) /\ (gotConn \/ OpensOnReturn)
        drop == closeIt /\ ~gotConn /\ RetriesGateAfterFailedFirst /\ gate[g] = mine
    IN /\ closed' = IF closeIt THEN closed \cup {mine} ELSE closed
       /\ gate' = IF drop THEN [gate EXCEPT ![g] = 0] ELSE gate
       /\ owner' = IF drop THEN [owner EXCEPT ![g] = "none"] ELSE owner

\* The transport finds the host's connection in its pool: GotConn.
Reuse(c) ==
    /\ pc[c] = "rt" /\ pool[HostOf(c)] = "conn"
    /\ pc' = [pc EXCEPT ![c] = "using"]
    /\ OpenGate(c, TRUE)
    /\ act' = <<"Reuse", c>>
    /\ UNCHANGED <<nextGen, pool, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

\* No connection: the transport dials one for this call.
StartDial(c) ==
    /\ pc[c] = "rt" /\ pool[HostOf(c)] = "empty"
    /\ pc' = [pc EXCEPT ![c] = "dialing"]
    /\ act' = <<"StartDial", c>>
    /\ UNCHANGED <<gate, nextGen, closed, owner, pool, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

DialOk(c) ==
    /\ pc[c] = "dialing"
    /\ pool' = [pool EXCEPT ![HostOf(c)] = "conn"]
    /\ pc' = [pc EXCEPT ![c] = "using"]
    /\ OpenGate(c, TRUE)
    /\ act' = <<"DialOk", c>>
    /\ UNCHANGED <<nextGen, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

\* The dial fails, or the caller's context ends before a connection: RoundTrip returns an error.
DialFail(c) ==
    /\ pc[c] \in {"rt", "dialing"}
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ dialFailed' = TRUE
    /\ OpenGate(c, FALSE)
    /\ act' = <<"DialFail", c>>
    /\ UNCHANGED <<nextGen, pool, isFirst, waitGen, round, bodyLeak, crossHost>>

Finish(c) ==
    /\ pc[c] = "using"
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ act' = <<"Finish", c>>
    /\ UNCHANGED <<gate, nextGen, closed, owner, pool, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

Again(c) ==
    /\ pc[c] = "done" /\ round[c] < Rounds(c)
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ act' = <<"Again", c>>
    /\ UNCHANGED <<gate, nextGen, closed, owner, pool, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

\* The transport closes an idle connection by itself: IdleConnTimeout, a
\* server GOAWAY, or a failed HTTP/2 ping. The gate is not told.
\* Assumption: this happens only while no call to the host is in flight. A
\* call past the gate takes the pooled connection within microseconds, so an
\* idle timeout can't land in between; a GOAWAY in that window could, and
\* would cost one extra dial, which the model leaves out.
PoolExpire(h) ==
    /\ pool[h] = "conn"
    /\ InFlight(h) = {}
    /\ pool' = [pool EXCEPT ![h] = "empty"]
    /\ act' = <<"PoolExpire", h>>
    /\ UNCHANGED <<gate, nextGen, closed, owner, pc, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

\* CloseIdleConnections (jev/firstconn.go:125-136): closes idle connections and
\* drops opened gates; a gate whose first call is still dialing is kept. The
\* connection is closed only with nothing in flight to its host, under the
\* same assumption as PoolExpire.
CloseIdle ==
    /\ pool' = [h \in Hosts |-> IF InFlight(h) = {} THEN "empty" ELSE pool[h]]
    /\ gate' = [h \in Hosts |-> IF Opened(h) \/ (Armed(h) /\ ~KeepsDialingGate) THEN 0 ELSE gate[h]]
    /\ owner' = [h \in Hosts |-> IF gate'[h] = 0 THEN "none" ELSE owner[h]]
    /\ act' = <<"CloseIdle", "">>
    /\ UNCHANGED <<nextGen, closed, pc, isFirst, waitGen, round, dialFailed, bodyLeak, crossHost>>

Next ==
    \/ \E c \in Callers :
        \/ Arrive(c) \/ Wake(c) \/ CancelWaiter(c) \/ Reuse(c) \/ StartDial(c)
        \/ DialOk(c) \/ DialFail(c) \/ Finish(c) \/ Again(c)
    \/ \E h \in Hosts : PoolExpire(h)
    \/ CloseIdle

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. A waiter is never left on a chan nobody will close: while its chan is
\*    open, the first call that owns it is still in the transport.
NoStuckWaiter ==
    \A c \in Callers :
        (pc[c] = "waiting" /\ ~Closed(waitGen[c]))
            => \E d \in Callers : isFirst[d] /\ waitGen[d] = waitGen[c] /\ pc[d] \in {"rt", "dialing"}

\* 2. A caller only ever waits on its own host's first call.
HostsIsolated ==
    ~crossHost

\* 3. A waiter that gives up closes the request body, as a RoundTripper must.
CancelledWaiterClosesBody ==
    ~bodyLeak

\* 4. While every dial succeeds, at most one call per host is dialing: every
\*    burst, including one after the transport dropped the connection, shares
\*    one handshake.
OneDialPerBurst ==
    ~dialFailed => \A h \in Hosts : Cardinality({c \in Callers : HostOf(c) = h /\ pc[c] = "dialing"}) <= 1

\* 5. Even after a dial fails, at most one call per host is dialing.
OneDialAfterFailedFirst ==
    \A h \in Hosts : Cardinality({c \in Callers : HostOf(c) = h /\ pc[c] = "dialing"}) <= 1

=============================================================================
