package main

import (
	"context"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

var quiet = slog.New(slog.NewJSONHandler(io.Discard, nil))

func TestLoadConfig(t *testing.T) {
	cfg, err := loadConfig(func(string) string { return "" })
	if err != nil || cfg.port != "8080" || cfg.version != "dev" || cfg.failHealth {
		t.Fatalf("defaults: got %+v, %v", cfg, err)
	}
	for _, port := range []string{"abc", "0", "70000"} {
		if _, err := loadConfig(func(string) string { return port }); err == nil {
			t.Errorf("PORT=%q: expected error", port)
		}
	}
}

func TestEndpoints(t *testing.T) {
	healthy := newHandler(config{version: "abc123"}, quiet)
	broken := newHandler(config{failHealth: true}, quiet)
	for _, c := range []struct {
		h            http.Handler
		method, path string
		code         int
		body         string
	}{
		{healthy, "GET", "/healthz", 200, "ok"},
		{broken, "GET", "/healthz", 500, "unhealthy"},
		{healthy, "GET", "/version", 200, `{"version":"abc123"}`},
		{healthy, "POST", "/healthz", 405, ""},
		{healthy, "GET", "/nope", 404, ""},
	} {
		rec := httptest.NewRecorder()
		c.h.ServeHTTP(rec, httptest.NewRequest(c.method, c.path, nil))
		if rec.Code != c.code || !strings.Contains(rec.Body.String(), c.body) || rec.Header().Get("X-Request-Id") == "" {
			t.Errorf("%s %s: got %d %q, id %q", c.method, c.path, rec.Code, rec.Body.String(), rec.Header().Get("X-Request-Id"))
		}
	}
}

func TestRunShutsDownOnCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(100*time.Millisecond, cancel)
	if err := run(ctx, config{port: "18080"}, quiet); err != nil {
		t.Fatalf("clean shutdown returned %v", err)
	}
}

func TestRunFailsWhenPortTaken(t *testing.T) {
	l, err := net.Listen("tcp", ":18081")
	if err != nil {
		t.Skip("port unavailable for test")
	}
	defer l.Close()
	if run(context.Background(), config{port: "18081"}, quiet) == nil {
		t.Fatal("expected bind error")
	}
}
