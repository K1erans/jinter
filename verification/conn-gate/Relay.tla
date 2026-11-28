------------------------------- MODULE Relay -------------------------------
(* Formal model of relayTransport.RoundTrip in jev/relay.go: calls go through
   the relay while it works and directly otherwise; the first time the relay
   can't be reached, breaks or refuses a call, the process stops using it and
   the failed call is resent direct at once.

   Two callers, each making up to two attempts (jev retries a failed call).
   The relay starts up and may change once to: dead (can't be dialed, or
   breaks mid-call), refuses (answers with its error header and a status
   other than 502, e.g. a relay from another version), or origin_down (it
   works but can't reach the origin: 502 with its error header). Requests
   always carry a body with GetBody, as jev's do (jev/http.go getBody).

   Every switch constant mirrors one guard in jev/relay.go listed in anchors.tsv. *)
EXTENDS Naturals

CONSTANTS
    ChecksDown,            \* RoundTrip (jev/relay.go:83): a call made once the relay is down goes direct
    ChecksCtxErr,          \* RoundTrip (jev/relay.go:102): a call whose own context ended returns its error
    Origin502KeepsRelay,   \* RoundTrip (jev/relay.go:93): a relay 502 is the origin's failure; report it, keep the relay
    ResendsWithGetBody,    \* RoundTrip (jev/relay.go:115-120): the direct resend gets a fresh body from GetBody
    ResendsOnce            \* RoundTrip (jev/relay.go:121): the direct resend's result is returned as is

Callers  == {"r1", "r2"}
Attempts == 2

VARIABLES
    relay,           \* "up", "dead", "refuses", "origin_down"
    changed,         \* the relay has changed state (once)
    down,            \* t.down
    pc,              \* [Callers -> {"idle","relay","direct","done"}]
    attempt,         \* [Callers -> 0..Attempts]
    cancelled,       \* [Callers -> BOOLEAN]: this attempt's context has ended
    directSends,     \* [Callers -> 0..3]: direct sends in this attempt
    bodyFresh,       \* [Callers -> BOOLEAN]: the body about to be sent hasn't been read
    relayAfterDown,  \* ghost: a call started after down still went to the relay
    downByCancel,    \* ghost: a cancelled call turned the relay off
    downBy502,       \* ghost: an origin failure seen through the relay turned it off
    staleBody,       \* ghost: a body already read by the relay attempt was resent
    act

vars == <<relay, changed, down, pc, attempt, cancelled, directSends, bodyFresh,
          relayAfterDown, downByCancel, downBy502, staleBody, act>>

Ghosts == <<relayAfterDown, downByCancel, downBy502, staleBody>>

Init ==
    /\ relay = "up" /\ changed = FALSE /\ down = FALSE
    /\ pc = [c \in Callers |-> "idle"]
    /\ attempt = [c \in Callers |-> 0]
    /\ cancelled = [c \in Callers |-> FALSE]
    /\ directSends = [c \in Callers |-> 0]
    /\ bodyFresh = [c \in Callers |-> TRUE]
    /\ relayAfterDown = FALSE /\ downByCancel = FALSE /\ downBy502 = FALSE /\ staleBody = FALSE
    /\ act = <<"init", "">>

Change ==
    /\ ~changed
    /\ \E m \in {"dead", "refuses", "origin_down"} : relay' = m
    /\ changed' = TRUE
    /\ act' = <<"RelayBecomes", relay'>>
    /\ UNCHANGED <<down, pc, attempt, cancelled, directSends, bodyFresh, Ghosts>>

\* RoundTrip starts (jev/relay.go:82-86).
Start(c) ==
    /\ pc[c] = "idle" /\ attempt[c] < Attempts
    /\ attempt' = [attempt EXCEPT ![c] = attempt[c] + 1]
    /\ cancelled' = [cancelled EXCEPT ![c] = FALSE]
    /\ directSends' = [directSends EXCEPT ![c] = 0]
    /\ bodyFresh' = [bodyFresh EXCEPT ![c] = TRUE]
    /\ IF ChecksDown /\ down
       THEN /\ pc' = [pc EXCEPT ![c] = "direct"]
            /\ UNCHANGED relayAfterDown
       ELSE /\ pc' = [pc EXCEPT ![c] = "relay"]
            /\ relayAfterDown' = (relayAfterDown \/ down)
    /\ act' = <<"Start", c>>
    /\ UNCHANGED <<relay, changed, down, downByCancel, downBy502, staleBody>>

Cancel(c) ==
    /\ pc[c] \in {"relay", "direct"} /\ ~cancelled[c]
    /\ cancelled' = [cancelled EXCEPT ![c] = TRUE]
    /\ act' = <<"Cancel", c>>
    /\ UNCHANGED <<relay, changed, down, pc, attempt, directSends, bodyFresh, Ghosts>>

\* Stop using the relay and resend direct (jev/relay.go:107-121).
FallBack(c) ==
    /\ down' = TRUE
    /\ pc' = [pc EXCEPT ![c] = "direct"]
    /\ bodyFresh' = [bodyFresh EXCEPT ![c] = ResendsWithGetBody]

\* The relay attempt ends (jev/relay.go:86-104). The relay transport has read the body.
RelayEnds(c) ==
    /\ pc[c] = "relay"
    /\ CASE relay = "up" ->
              /\ pc' = [pc EXCEPT ![c] = "done"]
              /\ UNCHANGED <<down, bodyFresh, downByCancel, downBy502>>
         [] relay = "origin_down" ->
              IF Origin502KeepsRelay
              THEN /\ pc' = [pc EXCEPT ![c] = "done"]
                   /\ UNCHANGED <<down, bodyFresh, downByCancel, downBy502>>
              ELSE /\ FallBack(c)
                   /\ downBy502' = TRUE
                   /\ UNCHANGED downByCancel
         [] relay = "refuses" ->
              /\ FallBack(c)
              /\ UNCHANGED <<downByCancel, downBy502>>
         [] relay = "dead" ->
              IF ChecksCtxErr /\ cancelled[c]
              THEN /\ pc' = [pc EXCEPT ![c] = "done"]
                   /\ UNCHANGED <<down, bodyFresh, downByCancel, downBy502>>
              ELSE /\ FallBack(c)
                   /\ downByCancel' = (downByCancel \/ cancelled[c])
                   /\ UNCHANGED downBy502
    /\ act' = <<"RelayEnds", c>>
    /\ UNCHANGED <<relay, changed, attempt, cancelled, directSends, relayAfterDown, staleBody>>

\* A direct send; it may succeed or fail.
Direct(c, ok) ==
    /\ pc[c] = "direct"
    /\ directSends' = [directSends EXCEPT ![c] = directSends[c] + 1]
    /\ staleBody' = (staleBody \/ ~bodyFresh[c])
    /\ IF ok \/ ResendsOnce
       THEN pc' = [pc EXCEPT ![c] = "done"]
       ELSE UNCHANGED pc \* mutant: try direct again within the same RoundTrip
    /\ bodyFresh' = [bodyFresh EXCEPT ![c] = FALSE]
    /\ act' = <<IF ok THEN "DirectOk" ELSE "DirectFails", c>>
    /\ UNCHANGED <<relay, changed, down, attempt, cancelled, relayAfterDown, downByCancel, downBy502>>

Again(c) ==
    /\ pc[c] = "done" /\ attempt[c] < Attempts
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ act' = <<"Again", c>>
    /\ UNCHANGED <<relay, changed, down, attempt, cancelled, directSends, bodyFresh, Ghosts>>

Next ==
    \/ Change
    \/ \E c \in Callers :
        \/ Start(c) \/ Cancel(c) \/ RelayEnds(c) \/ Again(c)
        \/ \E ok \in BOOLEAN : Direct(c, ok)

Spec == Init /\ [][Next]_vars

(* ---- Invariants ---- *)

\* 1. Once the relay is down, every call that starts goes direct.
DownIsSticky == ~relayAfterDown

\* 2. A call cancelled by its caller never turns the relay off.
CancelKeepsRelay == ~downByCancel

\* 3. An origin failure reported by a working relay doesn't turn the relay off.
OriginErrorKeepsRelay == ~downBy502

\* 4. A resent call carries its whole body, not the remains the relay attempt read.
ResendHasFreshBody == ~staleBody

\* 5. A call is sent direct at most once per RoundTrip.
OneDirectSendPerAttempt == \A c \in Callers : directSends[c] <= 1

=============================================================================
