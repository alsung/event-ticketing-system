package main

import (
	"context"
	"flag"
	"log"
	"net/http"

	"github.com/alsung/event-ticketing-system/services/pkg/database"
	"github.com/alsung/event-ticketing-system/services/pkg/httpx"
	"github.com/alsung/event-ticketing-system/services/ticket-service/internal/handlers"
	"github.com/alsung/event-ticketing-system/services/ticket-service/internal/idempotency"
	"github.com/alsung/event-ticketing-system/services/ticket-service/internal/outbox"
	"github.com/joho/godotenv"
)

const port = "8083"

func main() {
	// Run as a health probe instead of a server when asked. Docker HEALTHCHECK
	// uses this because the distroless runtime image has no shell or curl.
	healthcheck := flag.Bool("healthcheck", false, "probe local readiness and exit")
	flag.Parse()
	if *healthcheck {
		httpx.SelfCheck(port)
	}

	// .env is a local-development convenience. Under Docker Compose the
	// environment is supplied by the compose file, so a missing file is normal.
	if err := godotenv.Load(); err != nil {
		log.Println("no .env file loaded, using environment variables")
	}

	// Open the pool once at startup so a failure is visible immediately rather
	// than on the first request.
	if _, err := database.Pool(context.Background()); err != nil {
		log.Fatalf("database: %v", err)
	}
	defer database.Close()

	// The relay runs in-process alongside the server: it publishes this
	// service's own writes and shares their transaction boundary conceptually.
	// The consumer is a separate binary, because an independent consumer group
	// is a real deployment boundary.
	relayCtx, stopRelay := context.WithCancel(context.Background())
	defer stopRelay()
	if err := outbox.WaitForTopics(relayCtx); err != nil {
		log.Printf("kafka: %v; the relay will retry as it polls", err)
	}
	relayDone := make(chan struct{})
	go func() {
		defer close(relayDone)
		outbox.NewRelay().Run(relayCtx)
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/health", httpx.Live())
	mux.HandleFunc("/health/ready", httpx.Ready(map[string]httpx.Check{
		"postgres": database.Ping,
	}))

	// Only the two money-moving routes are deduplicated. A repeated GET is
	// harmless, and wrapping reads would add a database write to every one.
	mux.Handle("/tickets/purchase", idempotency.Middleware(http.HandlerFunc(handlers.PurchaseTicket)))
	mux.Handle("/tickets/cancel", idempotency.Middleware(http.HandlerFunc(handlers.CancelTicket)))
	mux.HandleFunc("/tickets/create", handlers.CreateTickets)
	mux.HandleFunc("/tickets/available", handlers.ListAvailableTickets)
	mux.HandleFunc("/tickets/mine", handlers.GetUserTickets)
	mux.HandleFunc("/tickets/receipt", handlers.GetTicketReceipt)
	// mux.HandleFunc("/tickets/purchased", handlers.ListPurchasedTickets)

	handlerWithMiddleware := httpx.Logging(mux)

	// The relay stops after the HTTP server has drained, so outbox rows written
	// by the last in-flight purchases still get a chance to publish. Anything it
	// misses stays in the outbox and the next pod publishes it.
	stopRelayAndWait := func() {
		stopRelay()
		<-relayDone
	}
	if err := httpx.Serve(httpx.NewServer(port, handlerWithMiddleware), stopRelayAndWait); err != nil {
		log.Fatal(err)
	}
}
