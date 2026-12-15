package handlers

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/alsung/event-ticketing-system/services/pkg/auth"
	"github.com/alsung/event-ticketing-system/services/pkg/database"
	"github.com/alsung/event-ticketing-system/services/ticket-service/internal/outbox"
	"github.com/alsung/event-ticketing-system/services/ticket-service/internal/payments"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Integration tests for the purchase path. Like the store tests they skip
// unless TEST_DATABASE_URL points at a migrated database:
//
//	TEST_DATABASE_URL=postgres://admin:password@localhost:5433/event_ticketing?sslmode=disable go test ./internal/handlers/
const testJWTSecret = "handler-test-secret"

func setup(t *testing.T) (*pgxpool.Pool, *payments.FakeProvider) {
	t.Helper()
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping database integration tests")
	}
	// The handlers read their dependencies from process-wide defaults, so the
	// environment has to be in place before the first one is built.
	t.Setenv("DATABASE_URL", dsn)
	t.Setenv("JWT_SECRET", testJWTSecret)

	pool, err := database.Pool(context.Background())
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	fake := payments.NewFakeProvider()
	payments.SetDefault(fake)
	return pool, fake
}

// fixture creates a buyer, an event and one available ticket.
func fixture(t *testing.T, pool *pgxpool.Pool) (userID, eventID, ticketID uuid.UUID) {
	t.Helper()
	ctx := context.Background()

	if err := pool.QueryRow(ctx,
		`INSERT INTO users (email, password_hash, full_name) VALUES ($1, '', 'Purchase Test') RETURNING id`,
		"purchase-test-"+uuid.NewString()+"@example.com").Scan(&userID); err != nil {
		t.Fatalf("insert user: %v", err)
	}
	if err := pool.QueryRow(ctx, `
		INSERT INTO events (name, description, location, start_time, end_time, organizer_id)
		VALUES ('Purchase Test', '', '', NOW() + interval '1 day', NOW() + interval '1 day 2 hours', $1)
		RETURNING id`, userID).Scan(&eventID); err != nil {
		t.Fatalf("insert event: %v", err)
	}
	if err := pool.QueryRow(ctx,
		`INSERT INTO tickets (event_id, price, status) VALUES ($1, 25.00, 'available') RETURNING id`,
		eventID).Scan(&ticketID); err != nil {
		t.Fatalf("insert ticket: %v", err)
	}

	t.Cleanup(func() {
		_, _ = pool.Exec(ctx, `DELETE FROM outbox WHERE aggregate_id = $1`, ticketID)
		_, _ = pool.Exec(ctx, `DELETE FROM payments WHERE ticket_id = $1`, ticketID)
		_, _ = pool.Exec(ctx, `DELETE FROM tickets WHERE id = $1`, ticketID)
		_, _ = pool.Exec(ctx, `DELETE FROM events WHERE id = $1`, eventID)
		_, _ = pool.Exec(ctx, `DELETE FROM users WHERE id = $1`, userID)
	})
	return userID, eventID, ticketID
}

func purchase(t *testing.T, userID, eventID uuid.UUID) *httptest.ResponseRecorder {
	t.Helper()
	token, err := auth.NewSigner(testJWTSecret, time.Hour).Sign(userID, "buyer@example.com")
	if err != nil {
		t.Fatalf("sign: %v", err)
	}
	body, _ := json.Marshal(map[string]string{"event_id": eventID.String()})
	req := httptest.NewRequest(http.MethodPost, "/tickets/purchase", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	PurchaseTicket(rec, req)
	return rec
}

func purchasedEvents(t *testing.T, pool *pgxpool.Pool, ticketID uuid.UUID) int {
	t.Helper()
	var n int
	if err := pool.QueryRow(context.Background(),
		`SELECT count(*) FROM outbox WHERE aggregate_id = $1 AND topic = $2`,
		ticketID, outbox.TopicTicketPurchased).Scan(&n); err != nil {
		t.Fatalf("count outbox: %v", err)
	}
	return n
}

// A declined card must not produce a ticket.purchased event. It used to: the
// event was written in the claim transaction, which commits before the charge,
// so the worker sent a confirmation for a purchase that never happened.
func TestDeclinedChargeWritesNoPurchaseEvent(t *testing.T) {
	pool, fake := setup(t)
	userID, eventID, ticketID := fixture(t, pool)

	fake.ChargeErr = payments.ErrCardDeclined
	t.Cleanup(func() { fake.ChargeErr = nil })

	rec := purchase(t, userID, eventID)
	if rec.Code != http.StatusPaymentRequired {
		t.Fatalf("status = %d, want 402; body %s", rec.Code, rec.Body.String())
	}

	if n := purchasedEvents(t, pool, ticketID); n != 0 {
		t.Errorf("outbox holds %d ticket.purchased event(s) after a declined card, want 0", n)
	}

	var status string
	if err := pool.QueryRow(context.Background(),
		`SELECT status FROM tickets WHERE id = $1`, ticketID).Scan(&status); err != nil {
		t.Fatalf("read ticket: %v", err)
	}
	if status != "available" {
		t.Errorf("ticket status = %q after a declined card, want available", status)
	}
}

// A successful charge writes exactly one event, together with the settled
// payment.
func TestSuccessfulChargeWritesOnePurchaseEvent(t *testing.T) {
	pool, _ := setup(t)
	userID, eventID, ticketID := fixture(t, pool)

	rec := purchase(t, userID, eventID)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200; body %s", rec.Code, rec.Body.String())
	}

	if n := purchasedEvents(t, pool, ticketID); n != 1 {
		t.Errorf("outbox holds %d ticket.purchased event(s), want 1", n)
	}

	var status string
	if err := pool.QueryRow(context.Background(),
		`SELECT status FROM payments WHERE ticket_id = $1`, ticketID).Scan(&status); err != nil {
		t.Fatalf("read payment: %v", err)
	}
	if status != "succeeded" {
		t.Errorf("payment status = %q, want succeeded", status)
	}
}
