package jev

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httptrace"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// h2Origin is an HTTPS, HTTP/2 fake TypeSafe, and a client that trusts it.
func h2Origin(t *testing.T, handler http.HandlerFunc) (*httptest.Server, *atomic.Int32, *HTTP) {
	t.Helper()
	var conns atomic.Int32
	srv := httptest.NewUnstartedServer(handler)
	srv.EnableHTTP2 = true
	srv.Config.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			conns.Add(1)
		}
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	c := NewHTTP("k", HTTPOptions{BaseURL: srv.URL, RequestsPerSecond: 1e9, TokensPerSecond: 1e12})
	c.http.Transport.(*firstConnGate).rt.(*http.Transport).TLSClientConfig = srv.Client().Transport.(*http.Transport).TLSClientConfig
	return srv, &conns, c
}

func TestABurstOfFirstCallsSharesOneConnection(t *testing.T) {
	var protos sync.Map
	_, conns, c := h2Origin(t, func(w http.ResponseWriter, r *http.Request) {
		protos.Store(r.Proto, true)
		io.Copy(io.Discard, r.Body)
		io.WriteString(w, relayReply)
	})
	var wg sync.WaitGroup
	for i := 0; i < 64; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := c.Ask(context.Background(), req); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if _, ok := protos.Load("HTTP/2.0"); !ok {
		t.Fatal("calls didn't use HTTP/2")
	}
	if n := conns.Load(); n != 1 {
		t.Fatalf("64 concurrent first calls opened %d connections, want 1", n)
	}
}

func TestCallsWaitingOnTheFirstConnectionCanBeCancelled(t *testing.T) {
	release := make(chan struct{})
	g := newFirstConnGate(roundTripFunc(func(r *http.Request) (*http.Response, error) {
		<-release // the first call never gets a connection
		return nil, context.Canceled
	}))
	first, _ := http.NewRequest("POST", "https://example.test/", nil)
	go g.RoundTrip(first)
	for {
		g.mu.Lock()
		_, ok := g.hosts["example.test"]
		g.mu.Unlock()
		if ok {
			break
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	second, _ := http.NewRequestWithContext(ctx, "POST", "https://example.test/", nil)
	if _, err := g.RoundTrip(second); err != context.Canceled {
		t.Fatalf("got %v, want context.Canceled", err)
	}
	close(release)
}

func TestABurstAfterTheConnectionDroppedSharesOneConnection(t *testing.T) {
	_, conns, c := h2Origin(t, func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		io.WriteString(w, relayReply)
	})
	c.http.Transport.(*firstConnGate).rt.(*http.Transport).IdleConnTimeout = 50 * time.Millisecond
	burst := func() {
		var wg sync.WaitGroup
		for range 24 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if _, err := c.Ask(context.Background(), req); err != nil {
					t.Error(err)
				}
			}()
		}
		wg.Wait()
	}
	burst()
	time.Sleep(200 * time.Millisecond) // the transport drops the idle connection
	burst()
	if n := conns.Load(); n != 2 {
		t.Fatalf("two bursts with the connection dropped between them opened %d connections, want 2", n)
	}
}

// fakePool fakes a transport with one pooled connection per host: a call takes
// it if it is there, or dials one, and the first dial fails.
type fakePool struct {
	mu                       sync.Mutex
	pooled                   bool
	dials, dialing, maxDials int
}

func (p *fakePool) RoundTrip(r *http.Request) (*http.Response, error) {
	trace := httptrace.ContextClientTrace(r.Context())
	p.mu.Lock()
	if !p.pooled {
		p.dials++
		p.dialing++
		p.maxDials = max(p.maxDials, p.dialing)
		failed := p.dials == 1
		p.mu.Unlock()
		time.Sleep(20 * time.Millisecond) // the handshake
		p.mu.Lock()
		p.dialing--
		if failed {
			p.mu.Unlock()
			return nil, errors.New("dial failed")
		}
		p.pooled = true
	}
	p.mu.Unlock()
	if trace != nil && trace.GotConn != nil {
		trace.GotConn(httptrace.GotConnInfo{})
	}
	return &http.Response{StatusCode: 200, Body: http.NoBody}, nil
}

func TestAFailedFirstCallLetsOneCallDialNext(t *testing.T) {
	p := &fakePool{}
	g := newFirstConnGate(p)
	var wg sync.WaitGroup
	for range 24 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r, _ := http.NewRequest("POST", "https://example.test/", nil)
			g.RoundTrip(r)
		}()
	}
	wg.Wait()
	if p.dials != 2 || p.maxDials != 1 {
		t.Fatalf("after a failed first dial: %d dials, up to %d at once; want 2, one at a time", p.dials, p.maxDials)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
