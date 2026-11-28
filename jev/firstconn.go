package jev

import (
	"net/http"
	"net/http/httptrace"
	"sync"
)

// firstConnGate holds back calls to an HTTPS origin until the first call
// has a connection, so a burst of calls shares that one HTTP/2 connection.
//
// net/http dials once per waiting call when no connection is open: search
// starts up to 128 calls at once, and each paid its own TCP and TLS
// handshake (measured: 24 concurrent first calls to api.typesafe.ai made
// 23 handshakes, each fetching the ~5 KB certificate chain). Waiting costs
// the held-back calls nothing over HTTP/2, since they would have spent the
// time on their own handshakes; an HTTP/1.1 origin delays them by one
// handshake, once.
//
// The gate re-arms whenever a call arrives with no other call to its host
// in flight, since the transport may have dropped the connection since (idle
// timeout, GOAWAY, a failed ping); with a connection still pooled, the first
// call gets it at once and lets the rest go. A first call that gets no
// connection drops its gate, and the calls it held re-enter, so one of them
// dials next instead of all of them at once. verification/conn-gate models
// this.
type firstConnGate struct {
	rt http.RoundTripper

	mu    sync.Mutex
	hosts map[string]*hostGate
}

type hostGate struct {
	ready    chan struct{} // the current first call's; closed once it has a connection or gives up; nil = not armed
	inflight int           // calls past the gate whose RoundTrip hasn't returned
}

func newFirstConnGate(rt http.RoundTripper) *firstConnGate {
	return &firstConnGate{rt: rt, hosts: map[string]*hostGate{}}
}

func isClosed(c chan struct{}) bool {
	select {
	case <-c:
		return true
	default:
		return false
	}
}

func (g *firstConnGate) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Scheme != "https" {
		return g.rt.RoundTrip(req)
	}
	host := req.URL.Host
	for {
		g.mu.Lock()
		h := g.hosts[host]
		if h == nil {
			h = &hostGate{}
			g.hosts[host] = h
		}
		switch {
		case h.ready == nil || (isClosed(h.ready) && h.inflight == 0):
			mine := make(chan struct{})
			h.ready = mine
			h.inflight++
			g.mu.Unlock()
			return g.first(req, h, mine)
		case isClosed(h.ready):
			h.inflight++
			g.mu.Unlock()
			defer g.done(h)
			return g.rt.RoundTrip(req)
		}
		ready := h.ready
		g.mu.Unlock()
		select {
		case <-ready: // go round again: the gate may have been dropped
		case <-req.Context().Done():
			if req.Body != nil {
				req.Body.Close()
			}
			return nil, req.Context().Err()
		}
	}
}

// first sends the call that goes first through h's gate, mine. It lets the
// others go once it has a connection; if it gets none, it drops the gate so
// one of them goes first next.
func (g *firstConnGate) first(req *http.Request, h *hostGate, mine chan struct{}) (*http.Response, error) {
	var once sync.Once
	open := func() { once.Do(func() { close(mine) }) }
	gotConn := false
	ctx := httptrace.WithClientTrace(req.Context(), &httptrace.ClientTrace{
		GotConn: func(httptrace.GotConnInfo) {
			g.mu.Lock()
			gotConn = true
			g.mu.Unlock()
			open()
		},
	})
	defer func() {
		g.mu.Lock()
		h.inflight--
		if !gotConn && h.ready == mine {
			h.ready = nil
		}
		g.mu.Unlock()
		open()
	}()
	return g.rt.RoundTrip(req.WithContext(ctx))
}

func (g *firstConnGate) done(h *hostGate) {
	g.mu.Lock()
	h.inflight--
	g.mu.Unlock()
}

// CloseIdleConnections closes idle connections and re-arms the gate for
// the next burst.
func (g *firstConnGate) CloseIdleConnections() {
	if c, ok := g.rt.(interface{ CloseIdleConnections() }); ok {
		c.CloseIdleConnections()
	}
	g.mu.Lock()
	for _, h := range g.hosts {
		if h.ready != nil && isClosed(h.ready) {
			h.ready = nil
		} // a first call still dialing keeps its gate
	}
	g.mu.Unlock()
}
