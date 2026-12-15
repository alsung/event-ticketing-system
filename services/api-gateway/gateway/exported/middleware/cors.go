package middleware

import (
	"net/http"
	"os"
	"strings"
)

// CORSMiddleware handles CORS preflight requests and sets response headers.
//
// CORS_ALLOWED_ORIGINS is a comma-separated list of origins. Unset, any origin
// is allowed, which is what local development wants. In the cloud the frontend
// and the API share one origin behind the load balancer, so the list there is
// only a guard against other sites calling the API from a browser.
func CORSMiddleware(next http.Handler) http.Handler {
	allowed := parseOrigins(os.Getenv("CORS_ALLOWED_ORIGINS"))

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if allowed == nil {
			w.Header().Set("Access-Control-Allow-Origin", "*")
		} else if origin := r.Header.Get("Origin"); origin != "" {
			// The response depends on the request's Origin, so caches must key
			// on it.
			w.Header().Add("Vary", "Origin")
			if _, ok := allowed[origin]; ok {
				w.Header().Set("Access-Control-Allow-Origin", origin)
			}
		}
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
		// Idempotency-Key is not a CORS-safelisted header, so omitting it here
		// makes the browser's preflight reject every purchase and cancellation
		// from the frontend -- silently, since the request never leaves. curl
		// does not preflight, which is why this survived every API-level test.
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization, Idempotency-Key")

		// Handle preflight (OPTIONS) requests
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}

		next.ServeHTTP(w, r)
	})
}

// parseOrigins returns nil when no list is configured, meaning "allow any".
func parseOrigins(raw string) map[string]struct{} {
	raw = strings.TrimSpace(raw)
	if raw == "" || raw == "*" {
		return nil
	}
	set := make(map[string]struct{})
	for _, o := range strings.Split(raw, ",") {
		if o = strings.TrimSpace(strings.TrimSuffix(o, "/")); o != "" {
			set[o] = struct{}{}
		}
	}
	return set
}
