package function

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"cloud.google.com/go/firestore"
)

// Stripe invoicing.
//
// Invoices are the one place the platform moves money in *and* relies on an
// external service to say it arrived, so the design is deliberately narrow:
//
//   - Nursery charges are raised locally first (the invoice document is the
//     source of truth for what was billed and from which timesheets), then
//     mirrored into Stripe so the nursery can pay by card or bank and gets
//     Stripe's own dunning/reminders.
//   - Nothing here is fatal. Without STRIPE_SECRET_KEY the platform keeps
//     invoicing exactly as before (PDF + email, bank transfer, manual
//     reconciliation); Stripe simply stays absent.
//   - Payment confirmation comes back through the sync worker
//     (RunStripeSync / SchedulerStripeSync), which flips an invoice to paid
//     when Stripe says it is. Manual reconciliation stays available for the
//     bank-transfer case (MarkInvoicePaid).
const (
	stripeAPIBase = "https://api.stripe.com/v1"
	// stripeAPIVersion pins the response shape: Stripe changes field
	// semantics between versions, and an unpinned client silently changes
	// behaviour when the account default moves.
	stripeAPIVersion = "2024-06-20"
)

// errStripeNotConfigured is not a failure to log loudly — it is the normal
// state of a deployment that invoices by bank transfer only.
var errStripeNotConfigured = fmt.Errorf("stripe is not configured")

// invoicePaymentMethod is the rail a newly raised invoice is expected to be
// settled on. Nurseries pay by card through Stripe; the bank-transfer value is
// only truthful on a deployment where Stripe is not configured at all.
func invoicePaymentMethod() string {
	if client, _ := stripeFromEnv(); client != nil {
		return "card"
	}
	return "bank_transfer"
}

// errStripeEmptyInvoice means the invoice carried no billable lines, so it was
// voided instead of finalised. Stripe settles a zero-total invoice immediately
// and the webhook would mark the nursery's real invoice paid.
var errStripeEmptyInvoice = fmt.Errorf("stripe invoice has no billable lines")

// errStripeNoEmail means no address could be found for the nursery. Stripe
// rejects an invoice with collection_method=send_invoice for a customer with
// no email ("The customer needs a valid email when collection_method=
// send_invoice"), and that failure is what left invoices with no card link.
var errStripeNoEmail = fmt.Errorf("nursery has no billing email for stripe")

// invoiceEmailFor picks the address Stripe should bill. The billing email on
// the nursery's profile is the right answer when it is filled in, but most
// nurseries never set one — the account email they signed up with is. Without
// this fallback every stripe customer was created emailless and every invoice
// mirror failed.
func invoiceEmailFor(ctx context.Context, db *firestore.Client, nurseryID, provided string) string {
	if email := strings.TrimSpace(provided); email != "" {
		return email
	}
	for _, collection := range []string{"profiles", "users"} {
		snap, err := db.Collection(collection).Doc(nurseryID).Get(ctx)
		if err != nil {
			continue
		}
		data := snap.Data()
		if email, ok := data["email"].(string); ok && strings.TrimSpace(email) != "" {
			return strings.TrimSpace(email)
		}
		// signInEmail is written at sign-up, so most nursery accounts have an
		// address even when no billing-contact email was entered.
		if email, ok := data["signInEmail"].(string); ok && strings.TrimSpace(email) != "" {
			return strings.TrimSpace(email)
		}
	}
	// Last resort: the Firebase Auth record. The platform's own invoice email
	// already falls back here, which is why the nursery received the email but
	// Stripe could not create a payable invoice and the app showed "card link
	// being prepared" forever.
	return authEmailForUID(ctx, nurseryID)
}

// patchStripeCustomerEmail gives an existing customer the email it was created
// without. Customers made by the older code are cached on the subscription
// document, so they are never recreated — without this they would stay
// unbillable forever and every retry of their invoices would fail the same way.
func patchStripeCustomerEmail(ctx context.Context, client *stripeClient, customerID, email string) {
	var existing struct {
		Email string `json:"email"`
	}
	if err := client.call(ctx, http.MethodGet, "/customers/"+customerID, url.Values{}, &existing); err != nil {
		slog.Warn("stripe customer lookup failed", "stripeCustomerId", customerID, "error", err)
		return
	}
	if strings.TrimSpace(existing.Email) != "" {
		return
	}
	form := url.Values{}
	form.Set("email", email)
	if err := client.call(ctx, http.MethodPost, "/customers/"+customerID, form, nil); err != nil {
		slog.Warn("stripe customer email patch failed", "stripeCustomerId", customerID, "error", err)
		return
	}
	slog.Info("stripe customer email backfilled", "stripeCustomerId", customerID)
}

type stripeClient struct {
	secretKey string
	http      *http.Client
}

// stripeFromEnv returns a client when STRIPE_SECRET_KEY is set. The key lives
// in the function's environment (Secret Manager / Cloud Run env vars), never
// in Firestore: an admin console field would let a stolen admin session read
// a live secret key back out.
func stripeFromEnv() (*stripeClient, string) {
	key := strings.TrimSpace(os.Getenv("STRIPE_SECRET_KEY"))
	if key == "" {
		return nil, ""
	}
	mode := "live"
	if strings.HasPrefix(key, "sk_test_") {
		mode = "test"
	}
	return &stripeClient{secretKey: key, http: &http.Client{Timeout: 20 * time.Second}}, mode
}

// call performs one form-encoded Stripe request and decodes the JSON reply.
// Stripe reports business errors in the body ({"error":{"message":...}}) with
// a 4xx status, so that message is surfaced verbatim — "No such customer" is
// far more useful to an admin than "request failed".
func (c *stripeClient) call(ctx context.Context, method, path string, form url.Values, out any) error {
	return c.callKey(ctx, method, path, form, out, "")
}

// callKey is call with an idempotency key. Stripe stores the first result for
// 24 hours, so a retried create (after a timeout, a 500 or a crash between
// Stripe and Firestore) returns the original object instead of creating a
// duplicate invoice, customer, price or promotion code. POSTs without a key
// are never retried: a blind retry is exactly how duplicate charges are born.
func (c *stripeClient) callKey(ctx context.Context, method, path string, form url.Values, out any, idempotencyKey string) error {
	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		retryable, err := c.callOnce(ctx, method, path, form, out, idempotencyKey)
		if err == nil {
			return nil
		}
		lastErr = err
		if !retryable || (method == http.MethodPost && idempotencyKey == "") {
			return err
		}
		backoff := time.Duration(250*(1<<attempt)) * time.Millisecond
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
	}
	return lastErr
}

func (c *stripeClient) callOnce(ctx context.Context, method, path string, form url.Values, out any, idempotencyKey string) (retryable bool, err error) {
	req, err := http.NewRequestWithContext(ctx, method, stripeAPIBase+path, strings.NewReader(form.Encode()))
	if err != nil {
		return false, err
	}
	req.Header.Set("Authorization", "Bearer "+c.secretKey)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Stripe-Version", stripeAPIVersion)
	if idempotencyKey != "" {
		req.Header.Set("Idempotency-Key", idempotencyKey)
	}

	res, err := c.http.Do(req)
	if err != nil {
		// Connection reset / timeout / DNS: the request may or may not have
		// reached Stripe. Only a keyed POST is safe to try again.
		return true, fmt.Errorf("stripe request: %w", err)
	}
	defer res.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if res.StatusCode >= 400 {
		var errPayload struct {
			Error struct {
				Message string `json:"message"`
				Type    string `json:"type"`
			} `json:"error"`
		}
		if json.Unmarshal(body, &errPayload) == nil && errPayload.Error.Message != "" {
			return res.StatusCode == http.StatusTooManyRequests || res.StatusCode >= 500,
				fmt.Errorf("stripe: %s", errPayload.Error.Message)
		}
		return res.StatusCode == http.StatusTooManyRequests || res.StatusCode >= 500,
			fmt.Errorf("stripe: HTTP %d", res.StatusCode)
	}
	if out == nil {
		return false, nil
	}
	if err := json.Unmarshal(body, out); err != nil {
		return false, fmt.Errorf("stripe decode: %w", err)
	}
	return false, nil
}

type stripeInvoice struct {
	ID               string `json:"id"`
	Status           string `json:"status"`
	HostedInvoiceURL string `json:"hosted_invoice_url"`
	InvoicePDF       string `json:"invoice_pdf"`
	Total            int64  `json:"total"`
	AmountDue        int64  `json:"amount_due"`
	AmountPaid       int64  `json:"amount_paid"`
	Currency         string `json:"currency"`
}

// ensureStripeCustomer returns the nursery's Stripe customer id, creating one
// on first use and caching it on the subscription document so repeat invoices
// do not create a new customer each week.
func ensureStripeCustomer(ctx context.Context, db *firestore.Client, nurseryID, nurseryName, email string) (string, error) {
	client, _ := stripeFromEnv()
	if client == nil {
		return "", errStripeNotConfigured
	}

	subRef := db.Collection("subscriptions").Doc(nurseryID)
	if snap, err := subRef.Get(ctx); err == nil {
		if id, ok := snap.Data()["stripeCustomerId"].(string); ok && id != "" {
			// Cached, but possibly created before we knew an address.
			if email != "" {
				patchStripeCustomerEmail(ctx, client, id, email)
			}
			return id, nil
		}
	}

	form := url.Values{}
	form.Set("name", nurseryName)
	if email != "" {
		form.Set("email", email)
	}
	// No `currency` here: Stripe removed it as a customer parameter, so
	// sending it fails the whole call with "Received unknown parameter:
	// currency" and the invoice never mirrors. Currency is set on the invoice
	// itself in pushInvoiceToStripe, which is what Stripe actually uses.
	form.Set("description", "K Flex nursery account")
	form.Set("metadata[nurseryId]", nurseryID)

	var customer struct {
		ID string `json:"id"`
	}
	// Keyed on the nursery: if Stripe created the customer but the Firestore
	// write failed, the retry adopts the same customer instead of leaving an
	// orphan behind and creating another.
	if err := client.callKey(ctx, http.MethodPost, "/customers", form, &customer,
		"kflex-invoice-customer-"+nurseryID); err != nil {
		return "", err
	}
	_, _ = subRef.Set(ctx, map[string]any{
		"stripeCustomerId": customer.ID,
		"updatedAt":        time.Now().UTC(),
	}, firestore.MergeAll)
	return customer.ID, nil
}

// pushInvoiceToStripe mirrors a locally-created invoice into Stripe, finalises
// it and has Stripe email it to the nursery's billing contact. The returned
// values are stored on the invoice document so the console can link straight
// to Stripe and the sync worker knows which Stripe invoice to poll.
//
// Best-effort: the local invoice exists and is emailed regardless. A Stripe
// outage must not mean the nursery is never billed.
func pushInvoiceToStripe(ctx context.Context, db *firestore.Client, inv *Invoice) error {
	client, _ := stripeFromEnv()
	if client == nil {
		return errStripeNotConfigured
	}

	email := invoiceEmailFor(ctx, db, inv.NurseryID, inv.BillingEmail)
	if email == "" {
		return errStripeNoEmail
	}
	if inv.BillingEmail == "" {
		inv.BillingEmail = email
	}

	customerID, err := ensureStripeCustomer(ctx, db, inv.NurseryID, inv.NurseryName, email)
	if err != nil {
		return err
	}

	// The invoice is created first, as a draft, so every line can be attached
	// to it explicitly. Two things bit us here (invoice INV-2026-0008 came out
	// of Stripe already "paid" within three seconds):
	//
	//   - currency must be set to gbp. The line items are GBP, and on an
	//     invoice defaulted to the account currency Stripe drops them rather
	//     than failing, leaving a zero total.
	//   - pending invoice items are not reliably swept into a manually created
	//     invoice, so each item is passed "invoice=<draft id>" instead of
	//     hoping it gets picked up.
	//
	// A zero-total invoice is settled by Stripe the instant it is finalised,
	// which fires invoice.paid and made the platform believe the nursery had
	// paid. The total guard below refuses to finalise one.
	form := url.Values{}
	form.Set("customer", customerID)
	form.Set("currency", "gbp")
	form.Set("collection_method", "send_invoice")
	form.Set("days_until_due", "7")
	form.Set("description", "K Flex invoice "+inv.InvoiceNumber)
	form.Set("metadata[invoiceId]", inv.ID)
	form.Set("metadata[nurseryId]", inv.NurseryID)
	form.Set("metadata[invoiceNumber]", inv.InvoiceNumber)
	form.Set("auto_advance", "false")

	var created stripeInvoice
	// Keyed on the local invoice: every retry of this mirror (sync worker,
	// admin "Retry Stripe", a timeout after Stripe accepted the create) returns
	// the same draft rather than littering the account with duplicate drafts.
	if err := client.callKey(ctx, http.MethodPost, "/invoices", form, &created,
		"kflex-invoice-"+inv.ID); err != nil {
		return err
	}

	// One invoice item per local line, so the nursery's Stripe invoice reads the
	// same as the PDF rather than one opaque total.
	addLine := func(index int, amountPence int64, description, timesheetID string) error {
		lineForm := url.Values{}
		lineForm.Set("customer", customerID)
		lineForm.Set("currency", "gbp")
		lineForm.Set("invoice", created.ID)
		lineForm.Set("amount", fmt.Sprintf("%d", amountPence))
		lineForm.Set("description", description)
		if timesheetID != "" {
			lineForm.Set("metadata[timesheetId]", timesheetID)
		}
		return client.callKey(ctx, http.MethodPost, "/invoiceitems", lineForm, nil,
			fmt.Sprintf("kflex-invoice-%s-item-%d", inv.ID, index))
	}

	for i, line := range inv.LineItems {
		if err := addLine(i, line.TotalPence, line.Description, line.TimesheetID); err != nil {
			return err
		}
	}

	// VAT (when the company VAT number is published) is added as its own line
	// so the Stripe total matches the local total exactly.
	if inv.VATPence > 0 {
		if err := addLine(len(inv.LineItems), inv.VATPence, fmt.Sprintf("VAT at %.0f%%", inv.VATRate*100), ""); err != nil {
			return err
		}
	}

	if err := client.callKey(ctx, http.MethodPost, "/invoices/"+created.ID+"/finalize", url.Values{}, &created,
		"kflex-invoice-"+inv.ID+"-finalize"); err != nil {
		return err
	}

	// Nothing billable made it onto the invoice. Void it so the Stripe
	// dashboard does not keep a paid-looking £0 invoice, and hand the failure
	// back so the local invoice stays "issued" and can be regenerated.
	if created.Total <= 0 {
		if err := client.call(ctx, http.MethodPost, "/invoices/"+created.ID+"/void", url.Values{}, nil); err != nil {
			slog.Warn("stripe void of empty invoice failed", "stripeInvoiceId", created.ID, "error", err)
		}
		return errStripeEmptyInvoice
	}
	// Stripe's own email is a bonus, not a dependency: the platform sends its
	// branded invoice email too. If the nursery has no Stripe email yet this
	// call 400s, and that must not unwind the invoice.
	if err := client.call(ctx, http.MethodPost, "/invoices/"+created.ID+"/send", url.Values{}, &created); err != nil {
		slog.Warn("stripe invoice send failed", "invoiceId", inv.ID, "error", err)
	}

	_, err = db.Collection("invoices").Doc(inv.ID).Set(ctx, map[string]any{
		"stripeInvoiceId":     created.ID,
		"stripeInvoiceStatus": created.Status,
		"stripeHostedUrl":     created.HostedInvoiceURL,
		"stripePdfUrl":        created.InvoicePDF,
		"updatedAt":           time.Now().UTC(),
	}, firestore.MergeAll)

	// Mirror the result onto the caller's struct so the invoice email written
	// immediately afterwards can carry the payment link.
	inv.StripeInvoiceID = created.ID
	inv.StripeInvoiceStatus = created.Status
	inv.StripeHostedURL = created.HostedInvoiceURL
	inv.StripePDFURL = created.InvoicePDF
	return err
}

// fetchStripeInvoice reads the current state of one Stripe invoice.
func fetchStripeInvoice(ctx context.Context, stripeID string) (*stripeInvoice, error) {
	client, _ := stripeFromEnv()
	if client == nil {
		return nil, errStripeNotConfigured
	}
	var out stripeInvoice
	if err := client.call(ctx, http.MethodGet, "/invoices/"+stripeID, url.Values{}, &out); err != nil {
		return nil, err
	}
	return &out, nil
}
