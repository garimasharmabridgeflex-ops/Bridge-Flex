package function

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"time"

	"cloud.google.com/go/firestore"
	"github.com/GoogleCloudPlatform/functions-framework-go/functions"
	"google.golang.org/api/iterator"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"kvision.internal/shared/audit"
	"kvision.internal/shared/auth"
	"kvision.internal/shared/httpjson"
	"kvision.internal/shared/outbox"
)

const (
	topicInvoiceGenerated   = "invoice-generated"
	topicInvoicePaid        = "invoice-paid"
	topicSubscriptionUpdate = "subscription-updated"
)

func init() {
	functions.HTTP("GetPlans", getPlans)
	functions.HTTP("GetAdminPlans", authed(getAdminPlans))
	functions.HTTP("UpsertPlan", authed(upsertPlan))
	functions.HTTP("SyncPlanPrices", authed(syncPlanPrices))
	functions.HTTP("GetNurserySubscription", authed(getNurserySubscription))
	functions.HTTP("AssignNurseryPlan", authed(assignNurseryPlan))
	functions.HTTP("RequestPlanChange", authed(requestPlanChange))
	functions.HTTP("CancelSubscription", authed(cancelSubscription))
	functions.HTTP("ListSubscriptionRequests", authed(listSubscriptionRequests))
	functions.HTTP("GenerateWeeklyInvoices", authed(generateWeeklyInvoices))
	functions.HTTP("ListInvoices", authed(listInvoices))
	functions.HTTP("GetInvoice", authed(getInvoice))
	functions.HTTP("MarkInvoicePaid", authed(markInvoicePaid))
	functions.HTTP("CreateLedgerEntry", authed(createLedgerEntry))
}

func defaultPlans() []Plan {
	now := time.Now().UTC()
	return []Plan{
		{
			ID:               "trial",
			Name:             "Free Trial",
			Description:      "14-day free platform membership trial upon nursery approval",
			PricePence:       0,
			BillingInterval:  "none",
			BookingAllowance: 0,
			TrialDays:        14,
			Active:           true,
			Benefits:         []string{"Post shifts", "Explore practitioners", "Full booking dashboard"},
			CreatedAt:        now,
			UpdatedAt:        now,
		},
		{
			ID:               "standard",
			Name:             "Standard Subscription",
			Description:      "Designed for nurseries that regularly require temporary staff",
			PricePence:       19900, // £199.00 ex VAT
			BillingInterval:  "month",
			BookingAllowance: 0,
			TrialDays:        0,
			Active:           true,
			Benefits:         []string{"Unlimited bookings", "Priority notifications", "Standard staffing support"},
			PriorityRank:     1,
			CreatedAt:        now,
			UpdatedAt:        now,
		},
		{
			ID:               "premium",
			Name:             "Premium Subscription",
			Description:      "Designed for nurseries that require frequent staffing support",
			PricePence:       29900, // £299.00 ex VAT
			BillingInterval:  "month",
			BookingAllowance: 0,
			TrialDays:        0,
			Active:           true,
			Benefits:         []string{"Dedicated account manager", "Fastest matching", "Multi-branch support"},
			PriorityRank:     2,
			MultiBranch:      true,
			CreatedAt:        now,
			UpdatedAt:        now,
		},
		{
			ID:               "payg",
			Name:             "Pay As You Go",
			Description:      "No monthly subscription; £9.99 per booking fee",
			PricePence:       999, // £9.99 ex VAT
			BillingInterval:  "per_booking",
			BookingAllowance: 0,
			TrialDays:        0,
			Active:           true,
			Benefits:         []string{"Zero recurring commitment", "Pay per booking"},
			CreatedAt:        now,
			UpdatedAt:        now,
		},
	}
}

// GenerateNextInvoiceNumber generates atomic sequential invoice numbers: INV-YYYY-XXXX.
// findPlan resolves an active plan from Firestore, falling back to the seeded
// defaults when the plans collection has not been created yet. A plan id that
// exists but is inactive is treated as unavailable.
func findPlan(ctx context.Context, db *firestore.Client, planID string) (*Plan, error) {
	if db != nil {
		snap, err := db.Collection("plans").Doc(planID).Get(ctx)
		if err == nil {
			var p Plan
			if err := snap.DataTo(&p); err != nil {
				return nil, err
			}
			p.ID = snap.Ref.ID
			applyPlanTierDefaults(snap, &p)
			if !p.Active {
				return nil, nil
			}
			return &p, nil
		}
		if status.Code(err) != codes.NotFound {
			return nil, err
		}
	}
	for _, p := range defaultPlans() {
		if p.ID == planID && p.Active {
			plan := p
			return &plan, nil
		}
	}
	return nil, nil
}

// nurseryPlan resolves a nursery's subscription together with the plan that
// governs its limits. A nursery with no subscription, not yet approved, or on
// a plan that has since been deleted gets (nil, nil) and is treated as
// unlimited — the same behaviour every nursery had before tiers were enforced,
// so enabling a limit can never retroactively lock someone out.
func nurseryPlan(ctx context.Context, db *firestore.Client, nurseryID string) (*NurserySubscription, *Plan) {
	snap, err := db.Collection("subscriptions").Doc(nurseryID).Get(ctx)
	if err != nil {
		return nil, nil
	}
	var sub NurserySubscription
	if snap.DataTo(&sub) != nil {
		return nil, nil
	}
	plan, err := findPlan(ctx, db, sub.PlanID)
	if err != nil {
		return &sub, nil
	}
	return &sub, plan
}

// allowanceWindowStart is the start of the period whose bookings count against
// a plan's booking allowance: the current paid period where there is one,
// otherwise the trial, otherwise the last 30 days for legacy rows with neither.
func allowanceWindowStart(sub *NurserySubscription, now time.Time) time.Time {
	if sub != nil {
		if !sub.CurrentPeriodStart.IsZero() && sub.CurrentPeriodStart.Before(now) {
			return sub.CurrentPeriodStart
		}
		if sub.TrialStartDate != nil && sub.TrialStartDate.Before(now) {
			return *sub.TrialStartDate
		}
	}
	return now.AddDate(0, 0, -30)
}

// bookingsUsed counts the shifts a nursery has posted since window. Cancelled
// shifts still count: the allowance caps bookings made, not bookings kept.
//
// Counted in Go from a nurseryId-only query because the per-nursery set is
// small and this avoids a composite index being required before launch.
func bookingsUsed(ctx context.Context, db *firestore.Client, nurseryID string, window time.Time) int {
	docs, err := db.Collection("shifts").Where("nurseryId", "==", nurseryID).Documents(ctx).GetAll()
	if err != nil {
		return 0
	}
	used := 0
	for _, doc := range docs {
		var s Shift
		if doc.DataTo(&s) != nil {
			continue
		}
		if !s.CreatedAt.IsZero() && s.CreatedAt.Before(window) {
			continue
		}
		used++
	}
	return used
}

// bookingAllowance blocks a nursery from posting beyond its plan's allowance.
// A 0 allowance means unlimited, which is what every seeded plan ships with
// until the owner sets numbers in Settings → Plans.
func bookingAllowance(ctx context.Context, db *firestore.Client, nurseryID string) (plan *Plan, used int, limited bool) {
	sub, plan := nurseryPlan(ctx, db, nurseryID)
	if plan == nil || plan.BookingAllowance <= 0 {
		return plan, 0, false
	}
	used = bookingsUsed(ctx, db, nurseryID, allowanceWindowStart(sub, time.Now().UTC()))
	return plan, used, used >= plan.BookingAllowance
}

// createBookingFeeInvoice raises the pay-as-you-go booking fee against a
// nursery. It is issued as its own invoice rather than folded into the weekly
// staffing run: the owner brief requires the £9.99 booking fee to be charged
// separately from the hourly staffing charge.
func createBookingFeeInvoice(ctx context.Context, db *firestore.Client, nurseryID, nurseryName, shiftID, shiftTitle string, feePence int64) (*Invoice, error) {
	now := time.Now().UTC()

	vatPublished := false
	if compDoc, err := db.Collection("platformConfig").Doc("company").Get(ctx); err == nil {
		var comp CompanyConfig
		if compDoc.DataTo(&comp) == nil && comp.VATNumber.Published && comp.VATNumber.Value != "" {
			vatPublished = true
		}
	}

	lineItems := []InvoiceLineItem{{
		Type:        "booking_fee",
		Description: fmt.Sprintf("Booking fee (%s)", shiftTitle),
		Quantity:    1,
		UnitPence:   feePence,
		TotalPence:  feePence,
		ShiftID:     shiftID,
	}}
	subtotal, vatRate, vatPence, total := CalculateInvoiceAmounts(lineItems, vatPublished)

	invoiceNum, err := GenerateNextInvoiceNumber(ctx, db, now.Year())
	if err != nil {
		return nil, err
	}
	invID := fmt.Sprintf("inv_%s_%s", now.Format("20060102"), invoiceNum)
	inv := Invoice{
		ID:            invID,
		InvoiceNumber: invoiceNum,
		NurseryID:     nurseryID,
		NurseryName:   nurseryName,
		IssueDate:     now,
		DueDate:       now.Add(7 * 24 * time.Hour),
		Status:        InvoiceIssued,
		Type:          "booking_fee",
		LineItems:     lineItems,
		SubtotalPence: subtotal,
		VATRate:       vatRate,
		VATPence:      vatPence,
		TotalPence:    total,
		PaymentMethod: invoicePaymentMethod(),
		CreatedAt:     now,
		UpdatedAt:     now,
	}
	if _, err := db.Collection("invoices").Doc(invID).Set(ctx, inv); err != nil {
		return nil, err
	}

	_, _, _ = db.Collection("outbox").Add(ctx, outbox.Event{
		Topic:     topicInvoiceGenerated,
		Status:    "pending",
		CreatedAt: now,
		Payload: map[string]any{
			"invoiceId":     invID,
			"invoiceNumber": invoiceNum,
			"nurseryId":     nurseryID,
			"totalPence":    total,
		},
	})

	if err := pushInvoiceToStripe(ctx, db, &inv); err != nil && !errors.Is(err, errStripeNotConfigured) {
		slog.Warn("stripe booking-fee mirror failed", "invoiceId", invID, "error", err)
	}

	data := map[string]string{
		"invoiceNumber": invoiceNum,
		"total":         fmt.Sprintf("£%d.%02d", total/100, total%100),
		"dueDate":       inv.DueDate.Format("2 January 2006"),
	}
	if inv.StripeHostedURL != "" {
		data["payUrl"] = inv.StripeHostedURL
	}
	sendTransactionalEmailWithLines(ctx, db, nurseryID, "invoice_generated", data, true, invoiceEmailLines(inv))

	return &inv, nil
}

func GenerateNextInvoiceNumber(ctx context.Context, db *firestore.Client, year int) (string, error) {
	if db == nil {
		return fmt.Sprintf("INV-%d-0001", year), nil
	}
	counterRef := db.Collection("platformConfig").Doc("invoiceCounter")
	var invoiceNum string
	err := db.RunTransaction(ctx, func(ctx context.Context, tx *firestore.Transaction) error {
		snap, err := tx.Get(counterRef)
		var current int64 = 0
		if err == nil {
			if val, ok := snap.Data()["lastNumber"].(int64); ok {
				current = val
			}
		} else if status.Code(err) != codes.NotFound {
			return err
		}
		next := current + 1
		if err := tx.Set(counterRef, map[string]any{
			"lastNumber": next,
			"updatedAt":  time.Now().UTC(),
		}); err != nil {
			return err
		}
		invoiceNum = fmt.Sprintf("INV-%d-%04d", year, next)
		return nil
	})
	return invoiceNum, err
}

// CalculateInvoiceAmounts calculates subtotal, VAT (if company VAT number published, Decision 4), and total.
func CalculateInvoiceAmounts(lineItems []InvoiceLineItem, vatPublished bool) (subtotalPence int64, vatRate float64, vatPence int64, totalPence int64) {
	for _, item := range lineItems {
		subtotalPence += item.TotalPence
	}
	if vatPublished && subtotalPence > 0 {
		vatRate = 0.20 // 20% standard UK VAT
		vatPence = int64(float64(subtotalPence)*vatRate + 0.5)
	} else {
		vatRate = 0.0
		vatPence = 0
	}
	totalPence = subtotalPence + vatPence
	return subtotalPence, vatRate, vatPence, totalPence
}

// getPlans — GET /getPlans. Public / authenticated; intentionally exposes active plans only.
func getPlans(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	docs, err := db.Collection("plans").Where("active", "==", true).Documents(ctx).GetAll()
	var plans []Plan
	if err == nil && len(docs) > 0 {
		for _, doc := range docs {
			var p Plan
			if err := doc.DataTo(&p); err == nil {
				p.ID = doc.Ref.ID
				applyPlanTierDefaults(doc, &p)
				plans = append(plans, p)
			}
		}
	}

	// If no plans seeded in Firestore yet, return default seed plans
	if len(plans) == 0 {
		plans = defaultPlans()
	}

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"plans": plans})
}

// getAdminPlans — GET /getAdminPlans. Admin-only view including inactive
// plans so administrators can manage plans without making hidden plans public.
func getAdminPlans(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	if !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "NOT_ADMIN", "Admin claim required")
		return
	}
	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	docs, err := db.Collection("plans").Documents(ctx).GetAll()
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}
	plans := make([]Plan, 0, len(docs))
	for _, doc := range docs {
		var plan Plan
		if err := doc.DataTo(&plan); err != nil {
			continue
		}
		plan.ID = doc.Ref.ID
		applyPlanTierDefaults(doc, &plan)
		plans = append(plans, plan)
	}
	if len(plans) == 0 {
		plans = defaultPlans()
	}

	// Heal the catalogue on load. Plans created before price sync existed have
	// no Stripe price, and without this the owner would have to press "Sync"
	// before checkout could charge the price shown here. This is idempotent and
	// only touches plans that are actually missing their Stripe mirror.
	if client, mode := stripeFromEnv(); client != nil {
		for i := range plans {
			p := &plans[i]
			if !p.Active || p.PricePence <= 0 ||
				(p.BillingInterval != "month" && p.BillingInterval != "per_booking") {
				continue
			}
			if p.StripePriceID != "" && p.StripeMode == mode && p.StripeSyncError == "" {
				continue
			}
			previous := p.StripePriceID
			if err := syncPlanPrice(ctx, client, mode, p); err != nil {
				p.StripeSyncError = err.Error()
				slog.Warn("plan price auto-sync failed", "planId", p.ID, "error", err)
				continue
			}
			retireStripePrice(ctx, client, previous)
			if _, err := db.Collection("plans").Doc(p.ID).Set(ctx, *p); err != nil {
				slog.Warn("plan price auto-sync persist failed", "planId", p.ID, "error", err)
			}
		}
	}

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"plans": plans})
}

// upsertPlan — POST /upsertPlan. Admin only.
func upsertPlan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}

	ctx := r.Context()
	if !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Admin claim required")
		return
	}

	var req Plan
	if !httpjson.DecodeJSON(w, r, &req) {
		return
	}
	if req.ID == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "MISSING_PLAN_ID", "id is required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	now := time.Now().UTC()
	req.UpdatedAt = now
	if req.CreatedAt.IsZero() {
		req.CreatedAt = now
	}

	ref := db.Collection("plans").Doc(req.ID)
	var existing *Plan
	if snap, err := ref.Get(ctx); err == nil {
		var prev Plan
		if snap.DataTo(&prev) == nil {
			prev.ID = req.ID
			applyPlanTierDefaults(snap, &prev)
			existing = &prev
		}
	} else if status.Code(err) != codes.NotFound {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	// The editor does not send the Stripe mirror fields. Carry them forward so
	// saving a plan's copy or benefits never silently unpicks its live price.
	if existing != nil {
		if req.StripeProductID == "" {
			req.StripeProductID = existing.StripeProductID
		}
		if req.StripePriceID == "" {
			req.StripePriceID = existing.StripePriceID
		}
		if req.StripeMode == "" {
			req.StripeMode = existing.StripeMode
		}
		if req.StripeSyncedAt == nil {
			req.StripeSyncedAt = existing.StripeSyncedAt
		}
	}

	var syncErr error
	if client, mode := stripeFromEnv(); client != nil && planNeedsStripePrice(&req, existing, mode) {
		if err := syncPlanPrice(ctx, client, mode, &req); err != nil {
			syncErr = err
			req.StripePriceID = ""
			req.StripeSyncError = err.Error()
			slog.Warn("plan price stripe sync failed", "planId", req.ID, "error", err)
		} else if existing != nil {
			retireStripePrice(ctx, client, existing.StripePriceID)
		}
	}

	if _, err := ref.Set(ctx, req); err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "plan.upsert",
		ActorUID:  auth.UID(ctx),
		TargetDoc: req.ID,
		Metadata: map[string]any{
			"planId":     req.ID,
			"pricePence": req.PricePence,
		},
	})

	if syncErr != nil {
		httpjson.WriteError(w, http.StatusBadGateway, "STRIPE_SYNC_FAILED",
			"The plan was saved, but Stripe could not create the matching price, so checkout for this plan is disabled until it succeeds: "+syncErr.Error())
		return
	}

	httpjson.WriteJSON(w, http.StatusOK, req)
}

// syncPlanPrices — POST /syncPlanPrices. Admin only. Re-mirrors every active,
// purchasable plan whose local price does not match its Stripe Price. Plans
// seeded before price sync existed (and plans whose sync previously failed)
// are fixed by this, so the price in the console is the price at checkout.
func syncPlanPrices(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	if !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "NOT_ADMIN", "Admin claim required")
		return
	}
	if !requirePost(w, r) {
		return
	}
	client, mode := stripeFromEnv()
	if client == nil {
		httpjson.WriteError(w, http.StatusConflict, "STRIPE_NOT_CONFIGURED",
			"Set STRIPE_SECRET_KEY on functions-core before syncing plan prices")
		return
	}
	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	docs, err := db.Collection("plans").Documents(ctx).GetAll()
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}
	synced, skipped, failed := 0, 0, 0
	failures := map[string]string{}
	for _, doc := range docs {
		var plan Plan
		if doc.DataTo(&plan) != nil {
			continue
		}
		plan.ID = doc.Ref.ID
		applyPlanTierDefaults(doc, &plan)
		if !plan.Active || plan.PricePence <= 0 ||
			(plan.BillingInterval != "month" && plan.BillingInterval != "per_booking") {
			skipped++
			continue
		}
		// Compare against the Stripe Price itself, not just the stored id: an
		// id can point at an older amount after a failed sync.
		needsSync := plan.StripePriceID == "" || plan.StripeMode != mode
		if !needsSync {
			var remote stripePrice
			if err := client.call(ctx, http.MethodGet, "/prices/"+plan.StripePriceID, url.Values{}, &remote); err != nil {
				needsSync = true
			} else if remote.UnitAmount != plan.PricePence || remote.Currency != "gbp" {
				needsSync = true
			}
		}
		if !needsSync {
			skipped++
			continue
		}
		previous := plan.StripePriceID
		if err := syncPlanPrice(ctx, client, mode, &plan); err != nil {
			failed++
			failures[plan.ID] = err.Error()
			continue
		}
		retireStripePrice(ctx, client, previous)
		if _, err := doc.Ref.Set(ctx, plan); err != nil {
			failed++
			failures[plan.ID] = err.Error()
			continue
		}
		synced++
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:   "plans.sync_stripe",
		ActorUID: auth.UID(ctx),
		Metadata: map[string]any{"synced": synced, "skipped": skipped, "failed": failed, "mode": mode},
	})
	httpjson.WriteJSON(w, http.StatusOK, map[string]any{
		"synced": synced, "skipped": skipped, "failed": failed, "failures": failures, "mode": mode,
	})
}

// applyPlanTierDefaults fills tier fields that predate them. Plans seeded
// before priorityRank/multiBranch existed have neither key, so without this
// every plan would rank the same and Premium's multi-branch benefit would be
// advertised but not granted. An explicit value written by an admin always
// wins, including an intentional zero.
func applyPlanTierDefaults(snap *firestore.DocumentSnapshot, p *Plan) {
	data := snap.Data()
	if _, ok := data["priorityRank"]; !ok {
		switch p.ID {
		case "standard":
			p.PriorityRank = 1
		case "premium":
			p.PriorityRank = 2
		}
	}
	if _, ok := data["multiBranch"]; !ok && p.ID == "premium" {
		p.MultiBranch = true
	}
}

// nurseryApprovalSatisfied treats an empty status as approved. Every nursery
// that existed before the approval workflow was grandfathered on purpose
// (plan rule 6.1.5); only nurseries that chose the nursery role after the
// workflow shipped carry pending_approval.
func nurseryApprovalSatisfied(p Profile) bool {
	return p.NurseryApprovalStatus == "" || p.NurseryApprovalStatus == NurseryApproved
}

// defaultTrialDays is the fallback when the admin has not set a trial length
// on the trial plan. The plan's own trialDays value is authoritative.
const defaultTrialDays = 14

// trialDurationFor reads the trial length from the trial plan, so changing
// "Trial days" in Settings → Plans changes the trial a nursery actually gets.
func trialDurationFor(ctx context.Context, db *firestore.Client) time.Duration {
	days := defaultTrialDays
	if plan, err := findPlan(ctx, db, "trial"); err == nil && plan != nil && plan.TrialDays > 0 {
		days = plan.TrialDays
	}
	return time.Duration(days) * 24 * time.Hour
}

// ensureTrialSubscription returns the nursery's subscription, creating the
// single free trial only once the nursery is approved and activated. It never
// writes a trial for an unapproved nursery, and never issues a second trial
// for the same company number.
func ensureTrialSubscription(ctx context.Context, db *firestore.Client, nurseryID string) (*NurserySubscription, error) {
	pSnap, err := db.Collection("profiles").Doc(nurseryID).Get(ctx)
	if err != nil {
		return nil, err
	}
	var p Profile
	if err := pSnap.DataTo(&p); err != nil {
		return nil, err
	}
	if p.Role != RoleNursery {
		return nil, fmt.Errorf("NOT_A_NURSERY")
	}

	now := time.Now().UTC()
	subRef := db.Collection("subscriptions").Doc(nurseryID)
	if snap, err := subRef.Get(ctx); err == nil {
		var sub NurserySubscription
		if err := snap.DataTo(&sub); err != nil {
			return nil, err
		}
		return &sub, nil
	} else if status.Code(err) != codes.NotFound {
		return nil, err
	}

	if !nurseryApprovalSatisfied(p) {
		return &NurserySubscription{
			NurseryID:     nurseryID,
			CompanyNumber: p.CompanyNumber,
			PlanID:        "none",
			PlanName:      "Awaiting approval",
			Status:        SubPending,
			PaymentMethod: "none",
			UpdatedAt:     now,
		}, nil
	}

	// Grandfathered nurseries (empty approval status) may predate the
	// activationDate field. They are approved by definition (plan rule
	// 6.1.5), so stamp activation now rather than leaving them with no trial
	// and a permanently "pending" subscription.
	if p.ActivationDate == nil {
		p.ActivationDate = &now
		if _, err := db.Collection("profiles").Doc(nurseryID).Set(ctx,
			map[string]any{"activationDate": now}, firestore.MergeAll); err != nil {
			return nil, err
		}
	}

	// One trial per company number. If this company has already had a trial on
	// another nursery account, no second trial is issued.
	if p.CompanyNumber != "" {
		iter := db.Collection("subscriptions").Where("companyNumber", "==", p.CompanyNumber).Limit(1).Documents(ctx)
		_, foundErr := iter.Next()
		iter.Stop()
		if foundErr == nil {
			return &NurserySubscription{
				NurseryID:        nurseryID,
				CompanyNumber:    p.CompanyNumber,
				PlanID:           "none",
				PlanName:         "Trial already used",
				Status:           SubExpired,
				CurrentPeriodEnd: now,
				PaymentMethod:    "none",
				UpdatedAt:        now,
			}, nil
		}
	}

	start := *p.ActivationDate
	duration := trialDurationFor(ctx, db)
	end := start.Add(duration)
	sub := NurserySubscription{
		NurseryID:          nurseryID,
		CompanyNumber:      p.CompanyNumber,
		PlanID:             "trial",
		PlanName:           "Free Trial",
		Status:             SubTrialing,
		TrialStartDate:     &start,
		TrialEndDate:       &end,
		CurrentPeriodStart: start,
		CurrentPeriodEnd:   end,
		PaymentMethod:      "none",
		UpdatedAt:          now,
	}
	if _, err := subRef.Set(ctx, sub); err != nil {
		return nil, err
	}
	_ = notifyInApp(ctx, db, nurseryID, "trial_started",
		fmt.Sprintf("Your %d-day free trial has started", int(duration.Hours()/24)),
		fmt.Sprintf("Your trial runs until %s. Staffing hours are billed separately.", end.Format("2 Jan 2006")),
		map[string]any{"trialEndDate": end.Format(time.RFC3339)})
	return &sub, nil
}

// isPayAsYouGo reports whether the membership is billed per booking rather
// than by a recurring card subscription. PAYG carries no Stripe subscription
// and no renewal date, so the clock-based "active period ended" fallback in
// getNurserySubscription must never run for it: it used to flip a healthy PAYG
// account to past_due the moment the trial's period end went by, and the app
// then showed a "Payment failed — fix card" banner that no card could clear.
func isPayAsYouGo(sub *NurserySubscription) bool {
	return sub.PlanID == "payg" || sub.PaymentMethod == "payg"
}

// getNurserySubscription — GET /getNurserySubscription?nurseryId=...
// Nursery reads own subscription; Admin can read any.
func getNurserySubscription(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	callerUID := auth.UID(ctx)
	targetNurseryID := r.URL.Query().Get("nurseryId")
	if targetNurseryID == "" {
		targetNurseryID = callerUID
	}
	if targetNurseryID != callerUID && !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Only nursery owner or admin can view subscription")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	sub, err := ensureTrialSubscription(ctx, db, targetNurseryID)
	if err != nil {
		if status.Code(err) == codes.NotFound || err.Error() == "NOT_A_NURSERY" {
			httpjson.WriteError(w, http.StatusNotFound, "SUBSCRIPTION_NOT_FOUND", "No nursery subscription for this account")
			return
		}
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	now := time.Now().UTC()
	// Persist the two lifecycle transitions the server owns. There is no
	// automatic charging at launch: an ended paid period becomes past_due for
	// an admin to reconcile, never silently cancelled.
	if sub.Status == SubTrialing && sub.TrialEndDate != nil && now.After(*sub.TrialEndDate) {
		sub.Status = SubExpired
		_, _ = db.Collection("subscriptions").Doc(targetNurseryID).Set(ctx,
			map[string]any{"status": SubExpired, "updatedAt": now}, firestore.MergeAll)
	} else if sub.Status == SubActive && sub.StripeSubscriptionID == "" && !isPayAsYouGo(sub) && !sub.CurrentPeriodEnd.IsZero() && now.After(sub.CurrentPeriodEnd) {
		// Card subscriptions are skipped here on purpose: Stripe owns their
		// status and period, and this clock-based fallback would report a
		// paid membership as past_due during webhook lag.
		if sub.CancelAtPeriodEnd {
			sub.Status = SubCancelled
		} else {
			sub.Status = SubPastDue
		}
		_, _ = db.Collection("subscriptions").Doc(targetNurseryID).Set(ctx,
			map[string]any{"status": sub.Status, "updatedAt": now}, firestore.MergeAll)
	}

	daysRemaining := 0
	isExpired := sub.Status == SubExpired
	if sub.Status == SubTrialing && sub.TrialEndDate != nil && now.Before(*sub.TrialEndDate) {
		daysRemaining = int(math.Ceil(sub.TrialEndDate.Sub(now).Hours() / 24))
	}
	if sub.Status == SubCancelled {
		isExpired = true
	}

	trialDays := defaultTrialDays
	if plan, err := findPlan(ctx, db, "trial"); err == nil && plan != nil && plan.TrialDays > 0 {
		trialDays = plan.TrialDays
	}

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{
		"subscription": sub,
		"trial": map[string]any{
			"daysRemaining": daysRemaining,
			"trialDays":     trialDays,
			"isExpired":     isExpired,
			// Lets the client mirror the server's enforcement instead of
			// hard-coding its own trial rule.
			"gate": string(GetGateMode(ctx, db, "trialExpired")),
		},
	})
}

type requestPlanChangeRequest struct {
	PlanID string `json:"planId"`
	Note   string `json:"note,omitempty"`
}

// requestPlanChange lets a nursery ask to move plan without taking any
// payment. An admin assigns the plan; until then the current plan stays.
func requestPlanChange(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}
	ctx := r.Context()
	uid := auth.UID(ctx)

	var req requestPlanChangeRequest
	if !httpjson.DecodeJSON(w, r, &req) {
		return
	}
	if req.PlanID == "" || req.PlanID == "trial" {
		httpjson.WriteError(w, http.StatusBadRequest, "INVALID_PLAN", "Choose a paid plan or Pay As You Go")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}
	if err := requireRole(ctx, db, uid, RoleNursery); err != nil {
		writeRoleError(w, err)
		return
	}

	plan, err := findPlan(ctx, db, req.PlanID)
	if err != nil || plan == nil {
		httpjson.WriteError(w, http.StatusBadRequest, "INVALID_PLAN", "That plan is not available")
		return
	}

	if _, err := ensureTrialSubscription(ctx, db, uid); err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	now := time.Now().UTC()
	if _, err := db.Collection("subscriptions").Doc(uid).Set(ctx, map[string]any{
		"requestedPlanId": req.PlanID,
		"requestedAt":     now,
		"requestNote":     req.Note,
		"updatedAt":       now,
	}, firestore.MergeAll); err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "subscription.request_plan_change",
		TargetUID: uid,
		Metadata:  map[string]any{"planId": req.PlanID},
	})
	_ = notifyInApp(ctx, db, uid, "plan_change_requested", "Plan change requested",
		"Our team will confirm your move to "+plan.Name+". No payment has been taken.",
		map[string]any{"planId": req.PlanID})

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{
		"status":          "requested",
		"requestedPlanId": req.PlanID,
	})
}

// cancelStripeSubscriptionAtPeriodEnd stops a card membership renewing without
// cutting short the period the nursery has already paid for.
//
// This has to happen at Stripe: clearing the local flags alone would leave the
// recurring charge running. It returns the period end Stripe reports so the
// local row can agree with it. Kept separate from the handler so the real
// Stripe behaviour is covered by the sandbox test.
func cancelStripeSubscriptionAtPeriodEnd(ctx context.Context, client *stripeClient, subscriptionID string) (time.Time, error) {
	form := url.Values{}
	form.Set("cancel_at_period_end", "true")
	var updated struct {
		CancelAtPeriodEnd bool  `json:"cancel_at_period_end"`
		CurrentPeriodEnd  int64 `json:"current_period_end"`
	}
	if err := client.call(ctx, http.MethodPost, "/subscriptions/"+subscriptionID, form, &updated); err != nil {
		return time.Time{}, err
	}
	if updated.CurrentPeriodEnd > 0 {
		return time.Unix(updated.CurrentPeriodEnd, 0).UTC(), nil
	}
	return time.Time{}, nil
}

// cancelSubscription stops future renewals. It never deletes completed
// bookings or outstanding invoices, and no refund is issued automatically.
func cancelSubscription(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}
	ctx := r.Context()
	uid := auth.UID(ctx)

	var req struct {
		Reason string `json:"reason,omitempty"`
	}
	_ = httpjson.DecodeJSON(w, r, &req)

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}
	if err := requireRole(ctx, db, uid, RoleNursery); err != nil {
		writeRoleError(w, err)
		return
	}

	sub, err := ensureTrialSubscription(ctx, db, uid)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}
	now := time.Now().UTC()

	// Nurseries pay by card, so cancellation has to happen at Stripe first.
	// Flipping the local flags alone would leave the card being charged every
	// month while the app claimed the membership had ended. cancel_at_period_end
	// keeps the plan live until the period the nursery already paid for runs
	// out; the customer.subscription.updated webhook syncs the final state.
	if sub.StripeSubscriptionID != "" {
		client, _ := stripeFromEnv()
		if client == nil {
			httpjson.WriteError(w, http.StatusServiceUnavailable, "PAYMENTS_NOT_CONFIGURED",
				"Card payments are not configured, so this membership cannot be cancelled here")
			return
		}
		periodEnd, cancelErr := cancelStripeSubscriptionAtPeriodEnd(ctx, client, sub.StripeSubscriptionID)
		if cancelErr != nil {
			httpjson.WriteError(w, http.StatusBadGateway, "STRIPE_ERROR",
				"Stripe could not cancel this membership: "+cancelErr.Error())
			return
		}
		updates := map[string]any{
			"cancelAtPeriodEnd": true,
			"cancelledAt":       now,
			"updatedAt":         now,
		}
		if !periodEnd.IsZero() {
			updates["currentPeriodEnd"] = periodEnd
		}
		if _, err := db.Collection("subscriptions").Doc(uid).Set(ctx, updates, firestore.MergeAll); err != nil {
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
		_ = audit.WriteAudit(ctx, db, audit.Entry{
			Action:    "subscription.cancel",
			TargetUID: uid,
			Metadata:  map[string]any{"reason": req.Reason, "stripeSubscriptionId": sub.StripeSubscriptionID},
		})
		_ = notifyInApp(ctx, db, uid, "subscription_cancelled", "Subscription cancellation scheduled",
			"Your membership will end at the close of the current billing period. Future renewals have been stopped and no further payment will be taken.", nil)

		httpjson.WriteJSON(w, http.StatusOK, map[string]any{
			"status":            sub.Status,
			"cancelAtPeriodEnd": true,
		})
		return
	}
	updates := map[string]any{
		"cancelAtPeriodEnd": true,
		"cancelledAt":       now,
		"updatedAt":         now,
	}
	// A trial or a pending account has nothing to renew, so cancellation is
	// effective immediately. A paid plan runs to the end of its period.
	if sub.Status != SubActive {
		updates["status"] = SubCancelled
	}
	if _, err := db.Collection("subscriptions").Doc(uid).Set(ctx, updates, firestore.MergeAll); err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "subscription.cancel",
		TargetUID: uid,
		Metadata:  map[string]any{"reason": req.Reason},
	})
	_ = notifyInApp(ctx, db, uid, "subscription_cancelled", "Subscription cancellation recorded",
		"Future renewals have been stopped. Existing bookings and invoices are unaffected.", nil)

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{
		"status":            updates["status"],
		"cancelAtPeriodEnd": true,
	})
}

// listSubscriptionRequests — admin view of nurseries waiting for a plan.
func listSubscriptionRequests(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	if !isFinanceOrSuperAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Finance or SuperAdmin claim required")
		return
	}
	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	docs, err := db.Collection("subscriptions").Documents(ctx).GetAll()
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}
	out := []map[string]any{}
	for _, doc := range docs {
		var sub NurserySubscription
		if err := doc.DataTo(&sub); err != nil || sub.RequestedPlanID == "" {
			continue
		}
		name := ""
		if pSnap, err := db.Collection("profiles").Doc(sub.NurseryID).Get(ctx); err == nil {
			name, _ = pSnap.Data()["name"].(string)
		}
		out = append(out, map[string]any{
			"nurseryId":       sub.NurseryID,
			"nurseryName":     name,
			"currentPlanId":   sub.PlanID,
			"requestedPlanId": sub.RequestedPlanID,
			"requestedAt":     sub.RequestedAt,
			"note":            sub.RequestNote,
		})
	}
	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"requests": out})
}

type assignPlanRequest struct {
	NurseryID string `json:"nurseryId"`
	PlanID    string `json:"planId"` // "standard", "premium", "payg", "trial"
}

// assignNurseryPlan — POST /assignNurseryPlan. Admin only.
// Assigning a plan records the membership state. No payment is collected and
// no card is charged: invoicing stays manual until a payment provider exists.
func assignNurseryPlan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}

	ctx := r.Context()
	if !isFinanceOrSuperAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Finance or SuperAdmin claim required")
		return
	}

	var req assignPlanRequest
	if !httpjson.DecodeJSON(w, r, &req) {
		return
	}
	if req.NurseryID == "" || req.PlanID == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "MISSING_FIELDS", "nurseryId and planId are required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	if err := requireRole(ctx, db, req.NurseryID, RoleNursery); err != nil {
		httpjson.WriteError(w, http.StatusBadRequest, "NOT_A_NURSERY", "That account is not a nursery")
		return
	}

	plan, err := findPlan(ctx, db, req.PlanID)
	if err != nil || plan == nil {
		httpjson.WriteError(w, http.StatusBadRequest, "INVALID_PLAN", "planId is not a known plan")
		return
	}

	subRef := db.Collection("subscriptions").Doc(req.NurseryID)
	var existing NurserySubscription
	hasExisting := false
	if snap, err := subRef.Get(ctx); err == nil {
		_ = snap.DataTo(&existing)
		hasExisting = true
	}

	// A nursery already paying by card is billed by Stripe, not by this
	// document. Move the Stripe subscription to the new monthly price first;
	// a plan that would leave the card charging for something the console no
	// longer shows is refused rather than silently double-billing.
	cardSubID, cardCustomerID, cardPriceID := "", "", ""
	if hasExisting {
		cardSubID = existing.StripeSubscriptionID
		cardCustomerID = existing.StripeCustomerID
		cardPriceID = existing.StripePriceID
	}
	if cardSubID != "" {
		if plan.BillingInterval != "month" {
			httpjson.WriteError(w, http.StatusConflict, "ACTIVE_CARD_SUBSCRIPTION",
				"This nursery pays by card. Cancel the card membership in the billing portal before assigning a non-monthly plan.")
			return
		}
		client, mode := stripeFromEnv()
		if client == nil {
			httpjson.WriteError(w, http.StatusServiceUnavailable, "PAYMENTS_NOT_CONFIGURED",
				"Stripe must be configured to change a card membership's plan")
			return
		}
		if plan.StripePriceID == "" || plan.StripeMode != mode {
			if err := syncPlanPrice(ctx, client, mode, plan); err != nil {
				httpjson.WriteError(w, http.StatusBadGateway, "STRIPE_SYNC_FAILED", err.Error())
				return
			}
			_, _ = db.Collection("plans").Doc(plan.ID).Set(ctx, *plan)
		}
		if err := switchStripeSubscriptionPrice(ctx, client, cardSubID, plan.StripePriceID); err != nil {
			httpjson.WriteError(w, http.StatusBadGateway, "STRIPE_SYNC_FAILED",
				"The plan was not changed because Stripe could not switch the subscription: "+err.Error())
			return
		}
		cardPriceID = plan.StripePriceID
	}

	now := time.Now().UTC()
	status := SubActive
	paymentMethod := "none"
	periodDays := 30
	if plan.BillingInterval == "per_booking" {
		paymentMethod = "payg"
	}

	sub := NurserySubscription{
		NurseryID:          req.NurseryID,
		PlanID:             plan.ID,
		PlanName:           plan.Name,
		Status:             status,
		CurrentPeriodStart: now,
		CurrentPeriodEnd:   now.AddDate(0, 0, periodDays),
		PaymentMethod:      paymentMethod,
		AssignedByAdmin:    true,
		UpdatedAt:          now,
	}
	if hasExisting {
		sub.CompanyNumber = existing.CompanyNumber
		sub.TrialStartDate = existing.TrialStartDate
		sub.TrialEndDate = existing.TrialEndDate
		// Never orphan a live card relationship: losing these ids is what made
		// "Manage billing" claim there was no card while Stripe kept charging.
		sub.StripeCustomerID = cardCustomerID
		sub.StripeSubscriptionID = cardSubID
		sub.StripePriceID = cardPriceID
		sub.LastPaymentAt = existing.LastPaymentAt
		sub.LastPaymentPence = existing.LastPaymentPence
		if cardSubID != "" {
			sub.PaymentMethod = "stripe"
		}
	}

	if plan.ID == "trial" {
		// A trial can be re-assigned only before one has ever started.
		if hasExisting && existing.TrialStartDate != nil {
			httpjson.WriteError(w, http.StatusConflict, "TRIAL_ALREADY_USED", "This nursery has already used its free trial")
			return
		}
		start := now
		end := now.Add(trialDurationFor(ctx, db))
		sub.Status = SubTrialing
		sub.TrialStartDate = &start
		sub.TrialEndDate = &end
		sub.CurrentPeriodStart = start
		sub.CurrentPeriodEnd = end
	}

	if _, err := subRef.Set(ctx, sub); err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "subscription.assign_plan",
		ActorUID:  auth.UID(ctx),
		TargetUID: req.NurseryID,
		Metadata: map[string]any{
			"planId": plan.ID,
			"status": string(sub.Status),
		},
	})
	_ = notifyInApp(ctx, db, req.NurseryID, "subscription_updated", "Membership updated",
		"Your nursery is now on "+plan.Name+". No payment has been taken in the app.",
		map[string]any{"planId": plan.ID})
	sendTransactionalEmail(ctx, db, req.NurseryID, "subscription_updated",
		map[string]string{"planName": plan.Name}, true)

	httpjson.WriteJSON(w, http.StatusOK, sub)
}

// generateWeeklyInvoices — POST /generateWeeklyInvoices. Admin / Finance only.
// Gathers un-invoiced approved timesheets, creates sequential invoices with
// separate staffing lines, emails the nursery and mirrors each invoice into
// Stripe when Stripe is configured.
func generateWeeklyInvoices(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}

	ctx := r.Context()
	if !isFinanceOrSuperAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Finance or SuperAdmin claim required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	created, err := createStaffingInvoices(ctx, db, true)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:   "invoices.generate_weekly",
		ActorUID: auth.UID(ctx),
		Metadata: map[string]any{
			"invoicesCreated": len(created),
			"trigger":         "manual",
		},
	})

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"invoices": created})
}

// createStaffingInvoices raises one invoice per nursery from every approved
// timesheet that has not been invoiced yet, marks those timesheets invoiced,
// emails the nursery (when sendEmail is true) and — when STRIPE_SECRET_KEY is
// set — mirrors the invoice into Stripe so it can be paid by card.
//
// One implementation behind every trigger: the console button, the nightly or
// weekly worker, and the finance "run now" twin. Stripe and email failures are
// logged but never unwind the invoice: the billing record must survive a
// flaky third party.
func createStaffingInvoices(ctx context.Context, db *firestore.Client, sendEmail bool) ([]Invoice, error) {
	// Check if VAT number is published in company config (Decision 4)
	vatPublished := false
	compDoc, err := db.Collection("platformConfig").Doc("company").Get(ctx)
	if err == nil {
		var comp CompanyConfig
		if compDoc.DataTo(&comp) == nil {
			if comp.VATNumber.Published && comp.VATNumber.Value != "" {
				vatPublished = true
			}
		}
	}

	// Query approved timesheets without an invoice
	tsDocs, err := db.Collection("timesheets").
		Where("status", "in", []string{string(TimesheetApproved), string(TimesheetAdminApproved)}).
		Documents(ctx).GetAll()
	if err != nil {
		return nil, err
	}

	// Filter un-invoiced and group by nursery
	nurseryTimesheets := make(map[string][]Timesheet)
	for _, doc := range tsDocs {
		var ts Timesheet
		if err := doc.DataTo(&ts); err != nil {
			continue
		}
		ts.ID = doc.Ref.ID
		// Skip if already invoiced
		if doc.Data()["invoiceId"] != nil && doc.Data()["invoiceId"] != "" {
			continue
		}
		nurseryTimesheets[ts.NurseryID] = append(nurseryTimesheets[ts.NurseryID], ts)
	}

	now := time.Now().UTC()
	createdInvoices := []Invoice{}

	for nurseryID, timesheets := range nurseryTimesheets {
		// Fetch nursery billing profile
		var nurseryName = "Nursery " + nurseryID[:min(6, len(nurseryID))]
		var billingAddr, billingEmail, companyNum string

		pDoc, err := db.Collection("profiles").Doc(nurseryID).Get(ctx)
		if err == nil {
			data := pDoc.Data()
			if n, ok := data["displayName"].(string); ok && n != "" {
				nurseryName = n
			} else if fn, ok := data["name"].(string); ok && fn != "" {
				nurseryName = fn
			}
			if addr, ok := data["billingAddress"].(string); ok {
				billingAddr = addr
			}
			if em, ok := data["billingEmail"].(string); ok {
				billingEmail = em
			}
			if cnum, ok := data["companyNumber"].(string); ok {
				companyNum = cnum
			}
		}

		invoiceNum, err := GenerateNextInvoiceNumber(ctx, db, now.Year())
		if err != nil {
			slog.Error("createStaffingInvoices: invoice counter error", "error", err)
			continue
		}

		var lineItems []InvoiceLineItem
		var tsIDs []string
		shiftTitles := map[string]string{}

		for _, ts := range timesheets {
			tsIDs = append(tsIDs, ts.ID)
			hours := float64(ts.BillableMinutes) / 60.0
			ratePence := ts.NurseryHourlyRatePence
			// Nursery-readable line: use the shift's title rather than its raw
			// doc id (which means nothing to a nursery reading the invoice);
			// fall back to the id only when the shift doc is gone.
			label, ok := shiftTitles[ts.ShiftID]
			if !ok {
				if sDoc, sErr := db.Collection("shifts").Doc(ts.ShiftID).Get(ctx); sErr == nil {
					label, _ = sDoc.Data()["title"].(string)
				}
				shiftTitles[ts.ShiftID] = label
			}
			if label == "" {
				label = "Shift " + ts.ShiftID
			}
			lineItems = append(lineItems, InvoiceLineItem{
				Type:        "staffing",
				Description: fmt.Sprintf("Staffing: %.1f hrs @ £%.2f/hr (%s)", hours, float64(ratePence)/100.0, label),
				Quantity:    hours,
				UnitPence:   ratePence,
				TotalPence:  ts.TotalNurseryChargePence,
				TimesheetID: ts.ID,
				ShiftID:     ts.ShiftID,
			})
		}

		subtotal, vatRate, vatPence, total := CalculateInvoiceAmounts(lineItems, vatPublished)

		invID := fmt.Sprintf("inv_%s_%s", now.Format("20060102"), invoiceNum)
		inv := Invoice{
			ID:             invID,
			InvoiceNumber:  invoiceNum,
			NurseryID:      nurseryID,
			NurseryName:    nurseryName,
			BillingAddress: billingAddr,
			BillingEmail:   billingEmail,
			CompanyNumber:  companyNum,
			IssueDate:      now,
			DueDate:        now.Add(7 * 24 * time.Hour), // 7-day payment terms
			Status:         InvoiceIssued,
			Type:           "weekly_staffing",
			LineItems:      lineItems,
			SubtotalPence:  subtotal,
			VATRate:        vatRate,
			VATPence:       vatPence,
			TotalPence:     total,
			PaymentMethod:  invoicePaymentMethod(),
			CreatedAt:      now,
			UpdatedAt:      now,
		}

		batch := db.Batch()
		batch.Set(db.Collection("invoices").Doc(invID), inv)

		// Mark each timesheet as invoiced
		for _, tsID := range tsIDs {
			batch.Update(db.Collection("timesheets").Doc(tsID), []firestore.Update{
				{Path: "invoiceId", Value: invID},
				{Path: "updatedAt", Value: now},
			})
		}

		if _, err := batch.Commit(ctx); err != nil {
			slog.Error("createStaffingInvoices: commit failed", "invoiceId", invID, "error", err)
			continue
		}

		createdInvoices = append(createdInvoices, inv)

		// Outbox record for the invoice-generated event. Written directly
		// rather than through outbox.WriteTx: there is no surrounding
		// transaction here, and a nil transaction would panic mid-request
		// after the invoice had already been committed.
		_, _, _ = db.Collection("outbox").Add(ctx, outbox.Event{
			Topic:     topicInvoiceGenerated,
			Status:    "pending",
			CreatedAt: now,
			Payload: map[string]any{
				"invoiceId":     invID,
				"invoiceNumber": invoiceNum,
				"nurseryId":     nurseryID,
				"totalPence":    total,
			},
		})

		// Mirror into Stripe first, so the email below can link straight to the
		// card payment page rather than telling a nursery to make a bank
		// transfer for an invoice Stripe will also chase.
		if err := pushInvoiceToStripe(ctx, db, &inv); err != nil && !errors.Is(err, errStripeNotConfigured) {
			slog.Warn("stripe invoice mirror failed", "invoiceId", invID, "error", err)
		}

		// Essential mail (owner brief §12 "invoice generated"): a nursery
		// must not find out about money it owes only by opening the app.
		if sendEmail {
			data := map[string]string{
				"invoiceNumber": invoiceNum,
				"total":         fmt.Sprintf("£%d.%02d", total/100, total%100),
				"dueDate":       inv.DueDate.Format("2 January 2006"),
			}
			if inv.StripeHostedURL != "" {
				data["payUrl"] = inv.StripeHostedURL
			}
			// The breakdown the nursery actually wants: what each shift cost and
			// what the total is, in the email itself rather than only in the PDF.
			sendTransactionalEmailWithLines(ctx, db, nurseryID, "invoice_generated", data, true, invoiceEmailLines(inv))
		}
	}

	return createdInvoices, nil
}

// listInvoices — GET /listInvoices?nurseryId=...&status=...
func listInvoices(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	callerUID := auth.UID(ctx)
	targetNurseryID := r.URL.Query().Get("nurseryId")

	if targetNurseryID != "" && targetNurseryID != callerUID && !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Cannot view other nurseries' invoices")
		return
	}
	if targetNurseryID == "" && !isAdmin(ctx) {
		targetNurseryID = callerUID
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	q := db.Collection("invoices").Query
	if targetNurseryID != "" {
		q = q.Where("nurseryId", "==", targetNurseryID)
	}
	if st := r.URL.Query().Get("status"); st != "" {
		q = q.Where("status", "==", st)
	}
	// The console needs a wider window than a nursery's own billing page: it
	// reconciles across every account. Still bounded, so one page load cannot
	// pull an unbounded collection.
	limit := 50
	if l := r.URL.Query().Get("limit"); l != "" {
		if parsed, convErr := strconv.Atoi(l); convErr == nil && parsed > 0 && parsed <= 500 {
			limit = parsed
		}
	}
	q = q.Limit(limit)

	iter := q.Documents(ctx)
	var invoices []Invoice
	for {
		doc, err := iter.Next()
		if err == iterator.Done {
			break
		}
		if err != nil {
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
		var inv Invoice
		if err := doc.DataTo(&inv); err == nil {
			inv.ID = doc.Ref.ID
			invoices = append(invoices, inv)
		}
	}

	if invoices == nil {
		invoices = []Invoice{}
	}
	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"invoices": invoices})
}

// getInvoice — GET /getInvoice?invoiceId=...
func getInvoice(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	callerUID := auth.UID(ctx)
	invoiceID := r.URL.Query().Get("invoiceId")
	if invoiceID == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "MISSING_INVOICE_ID", "invoiceId is required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	doc, err := db.Collection("invoices").Doc(invoiceID).Get(ctx)
	if err != nil {
		if status.Code(err) == codes.NotFound {
			httpjson.WriteError(w, http.StatusNotFound, "NOT_FOUND", "Invoice not found")
			return
		}
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	var inv Invoice
	_ = doc.DataTo(&inv)
	inv.ID = doc.Ref.ID

	if inv.NurseryID != callerUID && !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Not authorized to view this invoice")
		return
	}

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"invoice": inv})
}

type markInvoicePaidRequest struct {
	InvoiceID        string `json:"invoiceId"`
	PaymentReference string `json:"paymentReference"`
	Notes            string `json:"notes,omitempty"`
}

// markInvoicePaid — POST /markInvoicePaid. Admin only (bank transfer reconciliation).
func markInvoicePaid(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}

	ctx := r.Context()
	if !isAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Admin claim required")
		return
	}

	var req markInvoicePaidRequest
	if !httpjson.DecodeJSON(w, r, &req) {
		return
	}
	if req.InvoiceID == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "MISSING_INVOICE_ID", "invoiceId is required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	now := time.Now().UTC()
	invRef := db.Collection("invoices").Doc(req.InvoiceID)

	_, err = invRef.Update(ctx, []firestore.Update{
		{Path: "status", Value: InvoicePaid},
		{Path: "paidAt", Value: now},
		{Path: "paymentReference", Value: req.PaymentReference},
		{Path: "notes", Value: req.Notes},
		{Path: "updatedAt", Value: now},
	})
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
		return
	}

	_ = outbox.WriteTx(nil, db, outbox.Event{
		Topic: topicInvoicePaid,
		Payload: map[string]any{
			"invoiceId":        req.InvoiceID,
			"paymentReference": req.PaymentReference,
			"paidAt":           now,
		},
	})

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "invoice.mark_paid",
		ActorUID:  auth.UID(ctx),
		TargetDoc: req.InvoiceID,
		Metadata: map[string]any{
			"invoiceId":        req.InvoiceID,
			"paymentReference": req.PaymentReference,
		},
	})

	httpjson.WriteJSON(w, http.StatusOK, map[string]any{"status": "paid", "paidAt": now})
}

// ledgerInt64 reads a whole-pence amount Firestore stored as a Go int64. The
// numeric fields on a document come back as int64, but a value written as a
// float by an older client still has to be read rather than ignored.
func ledgerInt64(data map[string]any, field string) int64 {
	switch v := data[field].(type) {
	case int64:
		return v
	case int:
		return int64(v)
	case float64:
		return int64(v)
	}
	return 0
}

// recordedAdjustments sums the refunds and credits already booked against an
// invoice, so a second refund cannot push the total past what was collected.
func recordedAdjustments(ctx context.Context, db *firestore.Client, invoiceID string) (int64, error) {
	docs, err := db.Collection("ledger").Where("invoiceId", "==", invoiceID).Documents(ctx).GetAll()
	if err != nil {
		return 0, err
	}
	var total int64
	for _, doc := range docs {
		data := doc.Data()
		kind, _ := data["type"].(string)
		if kind == "refund" || kind == "credit" {
			total += ledgerInt64(data, "amountPence")
		}
	}
	return total, nil
}

var errNoStripePayment = errors.New("invoice has no stripe payment to refund")

// refundInvoicePayment returns part of an invoice's card payment to the
// nursery through Stripe and reports the refund id and status.
//
// The refund is created before the ledger entry, and keyed on the invoice, the
// amount and the total already refunded, so a retry after a timeout or a crash
// replays the original refund rather than issuing a second one — the
// double-refund risk that makes a blind POST unsafe.
func refundInvoicePayment(ctx context.Context, client *stripeClient, invoiceDocID string, invoice map[string]any, amountPence, alreadyPence int64, nurseryID, reason string) (string, string, error) {
	stripeInvoiceID, _ := invoice["stripeInvoiceId"].(string)
	paymentIntent, _ := invoice["stripePaymentIntent"].(string)
	charge, _ := invoice["stripeChargeId"].(string)

	// Staffing invoices are mirrored into Stripe as invoices, and the payment
	// intent lives on the Stripe invoice rather than on our copy of it.
	if paymentIntent == "" && charge == "" && stripeInvoiceID != "" {
		var stripeInvoice struct {
			PaymentIntent string `json:"payment_intent"`
			Charge        string `json:"charge"`
		}
		if err := client.call(ctx, http.MethodGet, "/invoices/"+stripeInvoiceID, url.Values{}, &stripeInvoice); err != nil {
			return "", "", err
		}
		paymentIntent = stripeInvoice.PaymentIntent
		charge = stripeInvoice.Charge
	}
	if paymentIntent == "" && charge == "" {
		return "", "", errNoStripePayment
	}

	form := url.Values{}
	form.Set("amount", strconv.FormatInt(amountPence, 10))
	if paymentIntent != "" {
		form.Set("payment_intent", paymentIntent)
	} else {
		form.Set("charge", charge)
	}
	if stripeInvoiceID != "" {
		form.Set("metadata[stripeInvoiceId]", stripeInvoiceID)
	}
	form.Set("metadata[invoiceId]", invoiceDocID)
	if nurseryID != "" {
		form.Set("metadata[nurseryId]", nurseryID)
	}
	if reason != "" {
		form.Set("metadata[reason]", reason)
	}

	var refund struct {
		ID     string `json:"id"`
		Status string `json:"status"`
	}
	key := fmt.Sprintf("kflex-refund-%s-%d-%d", invoiceDocID, alreadyPence, amountPence)
	if err := client.callKey(ctx, http.MethodPost, "/refunds", form, &refund, key); err != nil {
		return "", "", err
	}
	return refund.ID, refund.Status, nil
}

type createLedgerEntryRequest struct {
	NurseryID    string `json:"nurseryId"`
	Type         string `json:"type"` // "discount", "refund", "credit"
	AmountPence  int64  `json:"amountPence"`
	Reason       string `json:"reason"`
	InvoiceID    string `json:"invoiceId,omitempty"`
	DiscountCode string `json:"discountCode,omitempty"` // optional, validated when type is "discount"
}

// createLedgerEntry — POST /createLedgerEntry. Finance or SuperAdmin only.
// A refund is issued at Stripe against the invoice's card payment; credits and
// discounts are ledger adjustments only.
func createLedgerEntry(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpjson.WriteError(w, http.StatusMethodNotAllowed, "METHOD_NOT_ALLOWED", "POST required")
		return
	}

	ctx := r.Context()
	// Finance records refunds and credits as well as admins; the ledger is the
	// bookkeeping record both roles reconcile against.
	if !isFinanceOrSuperAdmin(ctx) {
		httpjson.WriteError(w, http.StatusForbidden, "FORBIDDEN", "Finance or SuperAdmin claim required")
		return
	}

	var req createLedgerEntryRequest
	if !httpjson.DecodeJSON(w, r, &req) {
		return
	}
	if req.NurseryID == "" || req.AmountPence <= 0 || req.Reason == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "INVALID_FIELDS", "nurseryId, positive amountPence and reason are required")
		return
	}

	db, err := fsDB(ctx)
	if err != nil {
		httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", "firestore client unavailable")
		return
	}

	callerUID := auth.UID(ctx)
	now := time.Now().UTC()

	switch req.Type {
	case "discount", "refund", "credit":
	default:
		httpjson.WriteError(w, http.StatusBadRequest, "INVALID_TYPE", "type must be discount, refund or credit")
		return
	}

	// A refund moves money, so it must name the invoice it comes out of and can
	// never return more than Stripe actually collected. Without this an admin
	// could book back more than the nursery ever paid, and the only record of
	// the discrepancy would be a ledger total nothing reconciles against.
	var (
		invoiceData  map[string]any
		alreadyPence int64
	)
	if req.Type == "refund" && req.InvoiceID == "" {
		httpjson.WriteError(w, http.StatusBadRequest, "INVOICE_REQUIRED",
			"A refund must be booked against the invoice it refunds")
		return
	}
	if req.InvoiceID != "" && (req.Type == "refund" || req.Type == "credit") {
		snap, err := db.Collection("invoices").Doc(req.InvoiceID).Get(ctx)
		if err != nil {
			if status.Code(err) == codes.NotFound {
				httpjson.WriteError(w, http.StatusNotFound, "INVOICE_NOT_FOUND", "No invoice with that id")
				return
			}
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
		invoiceData = snap.Data()
		if owner, _ := invoiceData["nurseryId"].(string); owner != "" && owner != req.NurseryID {
			httpjson.WriteError(w, http.StatusBadRequest, "INVOICE_MISMATCH", "That invoice belongs to a different nursery")
			return
		}
		// stripeAmountPaidPence is what the webhook recorded as actually
		// settled; a promo or partial payment makes it lower than the total.
		collected := ledgerInt64(invoiceData, "stripeAmountPaidPence")
		if collected <= 0 {
			collected = ledgerInt64(invoiceData, "totalPence")
		}
		alreadyPence, err = recordedAdjustments(ctx, db, req.InvoiceID)
		if err != nil {
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
		if alreadyPence+req.AmountPence > collected {
			remaining := collected - alreadyPence
			if remaining < 0 {
				remaining = 0
			}
			httpjson.WriteError(w, http.StatusBadRequest, "REFUND_EXCEEDS_PAID",
				fmt.Sprintf("Only £%.2f remains refundable on this invoice", float64(remaining)/100))
			return
		}
	}

	entry := LedgerEntry{
		NurseryID:   req.NurseryID,
		Type:        req.Type,
		AmountPence: req.AmountPence,
		Reason:      req.Reason,
		InvoiceID:   req.InvoiceID,
		ActorUID:    callerUID,
		CreatedAt:   now,
	}

	// A refund is returned to the nursery's card at Stripe before anything is
	// written, so a rejected refund leaves no ledger entry claiming money went
	// back. The call is idempotent (see refundInvoicePayment), so a retry after a
	// timeout replays the same refund instead of issuing a second one.
	if req.Type == "refund" {
		client, _ := stripeFromEnv()
		if client == nil {
			httpjson.WriteError(w, http.StatusServiceUnavailable, "PAYMENTS_NOT_CONFIGURED",
				"Stripe is not configured, so a card refund cannot be issued")
			return
		}
		refundID, refundStatus, refundErr := refundInvoicePayment(ctx, client, req.InvoiceID, invoiceData,
			req.AmountPence, alreadyPence, req.NurseryID, req.Reason)
		if refundErr != nil {
			if errors.Is(refundErr, errNoStripePayment) {
				httpjson.WriteError(w, http.StatusBadRequest, "NO_STRIPE_PAYMENT",
					"This invoice has no card payment recorded at Stripe, so there is nothing to refund")
				return
			}
			httpjson.WriteError(w, http.StatusBadGateway, "STRIPE_ERROR",
				"Stripe rejected the refund: "+refundErr.Error())
			return
		}
		entry.StripeRefundID = refundID
		entry.StripeRefundStatus = refundStatus
	}

	// A discount with a code behind it is redeemed in the same transaction as
	// the ledger write, so a code can never be counted twice or redeemed after
	// it expired or hit its cap.
	if req.DiscountCode != "" {
		if req.Type != "discount" {
			httpjson.WriteError(w, http.StatusBadRequest, "INVALID_DISCOUNT", "discountCode is only valid when type is \"discount\"")
			return
		}
		err = db.RunTransaction(ctx, func(ctx context.Context, tx *firestore.Transaction) error {
			dc, err := redeemDiscount(ctx, tx, db, req.DiscountCode)
			if err != nil {
				return err
			}
			entry.DiscountCode = dc.Code
			ref := db.Collection("ledger").NewDoc()
			if err := tx.Set(ref, entry); err != nil {
				return err
			}
			entry.ID = ref.ID
			return nil
		})
		if err != nil {
			if errors.Is(err, errDiscountCodeNotFound) || errors.Is(err, errDiscountCodeInactive) ||
				errors.Is(err, errDiscountCodeExpired) || errors.Is(err, errDiscountCodeExhausted) {
				httpjson.WriteError(w, http.StatusBadRequest, err.Error(), "Discount code could not be applied")
				return
			}
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
	} else {
		docRef, _, err := db.Collection("ledger").Add(ctx, entry)
		if err != nil {
			httpjson.WriteError(w, http.StatusInternalServerError, "INTERNAL", err.Error())
			return
		}
		entry.ID = docRef.ID
	}

	// Keep the invoice's own refund total current so the console shows what has
	// been returned without summing the ledger.
	if entry.StripeRefundID != "" && req.InvoiceID != "" {
		_, _ = db.Collection("invoices").Doc(req.InvoiceID).Set(ctx, map[string]any{
			"refundedPence":  alreadyPence + req.AmountPence,
			"lastRefundedAt": now,
			"updatedAt":      now,
		}, firestore.MergeAll)
	}

	_ = audit.WriteAudit(ctx, db, audit.Entry{
		Action:    "ledger.create_entry",
		ActorUID:  callerUID,
		TargetUID: req.NurseryID,
		Metadata: map[string]any{
			"type":           entry.Type,
			"amountPence":    req.AmountPence,
			"reason":         req.Reason,
			"discountCode":   entry.DiscountCode,
			"stripeRefundId": entry.StripeRefundID,
		},
	})

	httpjson.WriteJSON(w, http.StatusOK, entry)
}
