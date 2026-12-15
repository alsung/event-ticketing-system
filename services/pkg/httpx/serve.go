package httpx

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"
)

// draining flips to true once the process has been asked to stop. Ready reports
// 503 from then on, so a load balancer stops sending new requests while the
// ones already in flight finish.
var draining atomic.Bool

// Draining reports whether shutdown has begun.
func Draining() bool { return draining.Load() }

// Serve runs srv until SIGTERM or SIGINT, then shuts it down gracefully.
//
// Kubernetes sends SIGTERM on every rollout, scale-down and node drain. A plain
// ListenAndServe dies on the spot, which can cut a purchase off after the card
// was charged and before the charge was recorded. The order here is:
//
//  1. mark the process draining, so /health/ready fails and the pod leaves the
//     Service endpoints and the load balancer's targets;
//  2. wait SHUTDOWN_DRAIN_DELAY (default 0, set in the Kubernetes manifests),
//     because endpoint removal is asynchronous and requests keep arriving for
//     a few seconds after SIGTERM;
//  3. stop accepting connections and wait up to SHUTDOWN_TIMEOUT (default 20s)
//     for in-flight requests. Shutdown does not cancel request contexts, so a
//     purchase that is mid-charge runs to completion.
//
// The distroless images have no shell, so a preStop "sleep" hook is not an
// option; the delay lives in the binary instead.
//
// onStop, if non-nil, runs after the HTTP server has drained, for background
// work (such as the outbox relay) that should stop last.
func Serve(srv *http.Server, onStop func()) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() {
		log.Printf("listening on %s", srv.Addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
	}

	draining.Store(true)
	delay := envDuration("SHUTDOWN_DRAIN_DELAY", 0)
	log.Printf("shutdown requested: draining for %s", delay)
	time.Sleep(delay)

	timeout := envDuration("SHUTDOWN_TIMEOUT", 20*time.Second)
	shutdownCtx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	err := srv.Shutdown(shutdownCtx)
	if err != nil {
		log.Printf("shutdown: %v", err)
	} else {
		log.Println("shutdown: in-flight requests finished")
	}

	if onStop != nil {
		onStop()
	}
	return err
}

// NewServer returns an http.Server with timeouts set. ListenAndServe's default
// server has none, so one slow client can hold a connection open forever.
func NewServer(port string, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              ":" + port,
		Handler:           h,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
}

func envDuration(key string, fallback time.Duration) time.Duration {
	raw := os.Getenv(key)
	if raw == "" {
		return fallback
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d < 0 {
		log.Printf("%s=%q is not a duration; using %s", key, raw, fallback)
		return fallback
	}
	return d
}
