// The same JSON key-value service as examples/http_event_server, written the
// way a Go service usually is: the standard library's net/http (one goroutine
// per connection on the runtime's netpoller), a sync.Mutex around a map,
// sync/atomic counters and encoding/json.
//
//	http_service --port <p> --workers <w> [--max-reqs <n>] [--port-file <path>]
//
// --workers sets GOMAXPROCS (the threads running Go code), the counterpart of
// the Pion server's event-loop threads. With --port 0 the kernel picks the
// port; it is written to --port-file (which may be a FIFO) once the listener is
// up. With --max-reqs <n> the server stops after the n-th request has been
// answered and prints the final /stats JSON.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type service struct {
	mu          sync.Mutex
	store       map[string]string
	totalReqs   atomic.Int64
	hits        atomic.Int64
	misses      atomic.Int64
	puts        atomic.Int64
	badRequests atomic.Int64
	accepted    atomic.Int64
	maxReqs     int64
	done        chan struct{}
	doneOnce    sync.Once
}

type statsResp struct {
	TotalReqs   int64 `json:"total_reqs"`
	Keys        int   `json:"keys"`
	Hits        int64 `json:"hits"`
	Misses      int64 `json:"misses"`
	Puts        int64 `json:"puts"`
	BadRequests int64 `json:"bad_requests"`
	Accepted    int64 `json:"accepted"`
}

type putReq struct {
	Value *string `json:"value"`
}

type itemResp struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

type okResp struct {
	OK  bool   `json:"ok"`
	Key string `json:"key"`
}

type errResp struct {
	Error string `json:"error"`
}

func (s *service) stats() statsResp {
	s.mu.Lock()
	keys := len(s.store)
	s.mu.Unlock()
	return statsResp{
		TotalReqs:   s.totalReqs.Load(),
		Keys:        keys,
		Hits:        s.hits.Load(),
		Misses:      s.misses.Load(),
		Puts:        s.puts.Load(),
		BadRequests: s.badRequests.Load(),
		Accepted:    s.accepted.Load(),
	}
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	body, _ := json.Marshal(v)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(body)
}

func (s *service) badRequest(w http.ResponseWriter, msg string) {
	s.badRequests.Add(1)
	writeJSON(w, http.StatusBadRequest, errResp{msg})
}

func (s *service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if n := s.totalReqs.Add(1); s.maxReqs > 0 && n >= s.maxReqs {
		defer s.doneOnce.Do(func() { close(s.done) })
	}
	path := r.URL.Path
	switch {
	case path == "/health":
		if r.Method != http.MethodGet {
			writeJSON(w, http.StatusMethodNotAllowed, errResp{"method not allowed"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "service": "go-net-http-kv"})
	case path == "/stats":
		if r.Method != http.MethodGet {
			writeJSON(w, http.StatusMethodNotAllowed, errResp{"method not allowed"})
			return
		}
		writeJSON(w, http.StatusOK, s.stats())
	case strings.HasPrefix(path, "/kv/"):
		key := path[len("/kv/"):]
		if key == "" || strings.Contains(key, "/") {
			s.badRequest(w, "invalid key")
			return
		}
		switch r.Method {
		case http.MethodPut:
			var req putReq
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				s.badRequest(w, "invalid json: "+err.Error())
				return
			}
			if req.Value == nil {
				s.badRequest(w, "missing field `value`")
				return
			}
			s.mu.Lock()
			s.store[key] = *req.Value
			s.mu.Unlock()
			s.puts.Add(1)
			writeJSON(w, http.StatusOK, okResp{true, key})
		case http.MethodGet:
			s.mu.Lock()
			v, ok := s.store[key]
			s.mu.Unlock()
			if !ok {
				s.misses.Add(1)
				writeJSON(w, http.StatusNotFound, errResp{"not found"})
				return
			}
			s.hits.Add(1)
			writeJSON(w, http.StatusOK, itemResp{key, v})
		default:
			writeJSON(w, http.StatusMethodNotAllowed, errResp{"method not allowed"})
		}
	default:
		writeJSON(w, http.StatusNotFound, errResp{"no route for " + path})
	}
}

func main() {
	port := flag.Int("port", 0, "TCP port on 127.0.0.1 (0 = ephemeral)")
	workers := flag.Int("workers", 4, "GOMAXPROCS")
	maxReqs := flag.Int64("max-reqs", 0, "stop after this many requests (0 = serve forever)")
	portFile := flag.String("port-file", "", "write the bound port here once listening")
	flag.Parse()
	if *workers < 1 || *workers > 64 || *port < 0 || *port > 65535 {
		fmt.Fprintln(os.Stderr, "error: need --workers 1..64 and --port 0..65535")
		os.Exit(2)
	}
	runtime.GOMAXPROCS(*workers)

	svc := &service{store: make(map[string]string), maxReqs: *maxReqs, done: make(chan struct{})}
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", *port))
	if err != nil {
		fmt.Fprintln(os.Stderr, "listen:", err)
		os.Exit(1)
	}
	bound := ln.Addr().(*net.TCPAddr).Port
	srv := &http.Server{
		Handler: svc,
		ConnState: func(_ net.Conn, st http.ConnState) {
			if st == http.StateNew {
				svc.accepted.Add(1)
			}
		},
	}
	fmt.Fprintf(os.Stderr, "go-net-http-kv listening on 127.0.0.1:%d workers=%d\n", bound, *workers)
	if *portFile != "" {
		if err := os.WriteFile(*portFile, []byte(fmt.Sprintf("%d\n", bound)), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, "write port file:", err)
		}
	}

	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.Serve(ln) }()
	select {
	case err := <-serveErr:
		fmt.Fprintln(os.Stderr, "serve:", err)
		os.Exit(1)
	case <-svc.done:
	}
	// Shutdown waits for the last response to be written before closing.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		fmt.Fprintln(os.Stderr, "shutdown:", err)
		os.Exit(1)
	}
	out, _ := json.Marshal(svc.stats())
	fmt.Println(string(out))
}
