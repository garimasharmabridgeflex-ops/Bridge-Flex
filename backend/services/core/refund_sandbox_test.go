package function

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
)

// TestSandboxRefundAndCancel exercises the card-money paths against the real
// Stripe test-mode API. It is skipped unless a test key is present, and it
// refuses to run against a live key outright:
//
//	STRIPE_SECRET_KEY=sk_test_... STRIPE_PRICE_STANDARD=price_... \
//	go test . -run TestSandboxRefundAndCancel -v
//
// Nothing here touches Firestore or production data: the refund helper takes
// the invoice values it needs as arguments, and the cancel helper only speaks
// to Stripe.
func TestSandboxRefundAndCancel(t *testing.T) {
	key := strings.TrimSpace(os.Getenv("STRIPE_SECRET_KEY"))
	if key == "" {
		t.Skip("STRIPE_SECRET_KEY not set")
	}
	if !strings.HasPrefix(key, "sk_test_") {
		t.Fatal("refusing to run sandbox tests against a non-test key")
	}
	ctx := context.Background()
	client, mode := stripeFromEnv()
	if client == nil {
		t.Fatal("stripe client unavailable")
	}
	if mode != "test" {
		t.Fatalf("expected test mode, got %q", mode)
	}

	t.Run("refund is idempotent on retry and cumulative across parts", func(t *testing.T) {
		piID, amount := sandboxPaidIntent(t, ctx, client, 2500)
		invoice := map[string]any{
			"stripePaymentIntent":   piID,
			"stripeAmountPaidPence": amount,
			"nurseryId":             "sandbox-refund-nursery",
		}
		// Unique per run: the idempotency key is built from the invoice id, so
		// reusing a fixed one would replay the previous run's refund instead of
		// refunding this run's payment intent.
		docID := "inv_sandbox_" + piID

		firstID, firstStatus, err := refundInvoicePayment(ctx, client, docID, invoice, 1000, 0, "sandbox-refund-nursery", "sandbox test part 1")
		if err != nil {
			t.Fatalf("first refund: %v", err)
		}
		if !strings.HasPrefix(firstID, "re_") {
			t.Fatalf("expected a Stripe refund id, got %q", firstID)
		}
		if firstStatus != "succeeded" && firstStatus != "pending" {
			t.Fatalf("unexpected refund status %q", firstStatus)
		}

		// A retry of the same logical refund (Stripe accepted it, then the
		// request timed out) must replay the original, not refund twice.
		replayID, _, err := refundInvoicePayment(ctx, client, docID, invoice, 1000, 0, "sandbox-refund-nursery", "sandbox test part 1")
		if err != nil {
			t.Fatalf("replayed refund: %v", err)
		}
		if replayID != firstID {
			t.Fatalf("retry created a second refund: %q vs %q", replayID, firstID)
		}

		// A genuinely separate partial refund uses a different key.
		secondID, _, err := refundInvoicePayment(ctx, client, docID, invoice, 1500, 1000, "sandbox-refund-nursery", "sandbox test part 2")
		if err != nil {
			t.Fatalf("second refund: %v", err)
		}
		if secondID == firstID {
			t.Fatal("second refund reused the first refund's idempotency key")
		}

		if got := sandboxRefundedPence(t, ctx, client, piID); got != 2500 {
			t.Fatalf("refunded total = %d, want 2500 (a retry must not double refund)", got)
		}
	})

	t.Run("an invoice with no Stripe payment cannot be refunded", func(t *testing.T) {
		_, _, err := refundInvoicePayment(ctx, client, "inv_no_payment", map[string]any{}, 100, 0, "", "")
		if !errors.Is(err, errNoStripePayment) {
			t.Fatalf("expected errNoStripePayment, got %v", err)
		}
	})

	t.Run("cancel at period ends renewal but keeps the paid period", func(t *testing.T) {
		priceID := strings.TrimSpace(os.Getenv("STRIPE_PRICE_STANDARD"))
		if priceID == "" {
			t.Skip("STRIPE_PRICE_STANDARD not set")
		}
		customerID := sandboxCustomer(t, ctx, client)
		subID := sandboxSubscription(t, ctx, client, customerID, priceID)

		periodEnd, err := cancelStripeSubscriptionAtPeriodEnd(ctx, client, subID)
		if err != nil {
			t.Fatalf("cancel: %v", err)
		}
		if periodEnd.IsZero() {
			t.Fatal("expected Stripe to report the paid period end")
		}

		var fetched struct {
			CancelAtPeriodEnd bool   `json:"cancel_at_period_end"`
			Status            string `json:"status"`
		}
		if err := client.call(ctx, http.MethodGet, "/subscriptions/"+subID, url.Values{}, &fetched); err != nil {
			t.Fatalf("read back subscription: %v", err)
		}
		if !fetched.CancelAtPeriodEnd {
			t.Fatal("Stripe did not record cancel_at_period_end")
		}
		if fetched.Status != "active" {
			t.Fatalf("cancelling at period end must not end the paid period, status = %q", fetched.Status)
		}
	})
}

// sandboxPaidIntent creates and confirms a test-mode card payment, which is
// what an invoice paid by card looks like to the refund code.
func sandboxPaidIntent(t *testing.T, ctx context.Context, client *stripeClient, amount int64) (string, int64) {
	t.Helper()
	form := url.Values{}
	form.Set("amount", strconv.FormatInt(amount, 10))
	form.Set("currency", "gbp")
	form.Set("payment_method", "pm_card_visa")
	form.Set("confirm", "true")
	form.Set("payment_method_types[0]", "card")
	var intent struct {
		ID     string `json:"id"`
		Status string `json:"status"`
		Amount int64  `json:"amount"`
	}
	if err := client.call(ctx, http.MethodPost, "/payment_intents", form, &intent); err != nil {
		t.Fatalf("create payment intent: %v", err)
	}
	if intent.Status != "succeeded" {
		t.Fatalf("test payment intent status = %q, want succeeded", intent.Status)
	}
	return intent.ID, intent.Amount
}

func sandboxRefundedPence(t *testing.T, ctx context.Context, client *stripeClient, paymentIntentID string) int64 {
	t.Helper()
	var list struct {
		Data []struct {
			Amount int64 `json:"amount"`
		} `json:"data"`
	}
	if err := client.call(ctx, http.MethodGet, "/refunds?payment_intent="+url.QueryEscape(paymentIntentID), url.Values{}, &list); err != nil {
		t.Fatalf("list refunds: %v", err)
	}
	var total int64
	for _, r := range list.Data {
		total += r.Amount
	}
	return total
}

func sandboxCustomer(t *testing.T, ctx context.Context, client *stripeClient) string {
	t.Helper()
	form := url.Values{}
	form.Set("description", "KFlex sandbox cancel test")
	// Stripe refuses to start a subscription for a customer with no payment
	// source, so the test card is attached and made the default up front.
	form.Set("payment_method", "pm_card_visa")
	form.Set("invoice_settings[default_payment_method]", "pm_card_visa")
	var c struct {
		ID string `json:"id"`
	}
	if err := client.call(ctx, http.MethodPost, "/customers", form, &c); err != nil {
		t.Fatalf("create customer: %v", err)
	}
	return c.ID
}

func sandboxSubscription(t *testing.T, ctx context.Context, client *stripeClient, customerID, priceID string) string {
	t.Helper()
	form := url.Values{}
	form.Set("customer", customerID)
	form.Set("items[0][price]", priceID)
	var s struct {
		ID string `json:"id"`
	}
	if err := client.call(ctx, http.MethodPost, "/subscriptions", form, &s); err != nil {
		t.Fatalf("create subscription: %v", err)
	}
	return s.ID
}
