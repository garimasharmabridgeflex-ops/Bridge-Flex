package function

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"cloud.google.com/go/firestore"
)

// Stripe catalogue sync.
//
// Two things an admin can change in Settings must be the same thing Stripe
// charges for:
//
//   - a plan's price, which becomes a Stripe Price (prices are immutable, so a
//     change creates a new one and retires the old one);
//   - a discount code, which becomes a Stripe Coupon plus a Promotion Code so
//     it can be typed on Stripe's hosted checkout page.
//
// Both writes are idempotent: every create carries a deterministic
// Idempotency-Key, so a timeout followed by a retry adopts the object Stripe
// already made instead of creating a second price or code.

type stripePrice struct {
	ID         string `json:"id"`
	UnitAmount int64  `json:"unit_amount"`
	Currency   string `json:"currency"`
	Active     bool   `json:"active"`
}

func stripePriceKey(mode, planID string, pence int64, interval string) string {
	return fmt.Sprintf("kflex-plan-price-%s-%s-%d-%s", mode, planID, pence, interval)
}

// syncPlanPrice mirrors a purchasable plan into Stripe and records the ids on
// the plan. The caller persists the plan afterwards.
func syncPlanPrice(ctx context.Context, client *stripeClient, mode string, plan *Plan) error {
	// Ids minted in the other Stripe mode do not exist here.
	if plan.StripeMode != mode {
		plan.StripeProductID = ""
		plan.StripePriceID = ""
	}
	productID := plan.StripeProductID
	if productID == "" {
		form := url.Values{}
		form.Set("name", "KFlex "+plan.Name)
		form.Set("metadata[planId]", plan.ID)
		var product struct {
			ID string `json:"id"`
		}
		if err := client.callKey(ctx, http.MethodPost, "/products", form, &product,
			"kflex-plan-product-"+mode+"-"+plan.ID); err != nil {
			return fmt.Errorf("create Stripe product: %w", err)
		}
		productID = product.ID
	}

	form := url.Values{}
	form.Set("product", productID)
	form.Set("currency", "gbp")
	form.Set("unit_amount", strconv.FormatInt(plan.PricePence, 10))
	form.Set("nickname", fmt.Sprintf("%s (%s)", plan.Name, plan.BillingInterval))
	form.Set("metadata[planId]", plan.ID)
	if plan.BillingInterval == "month" {
		form.Set("recurring[interval]", "month")
	}

	var price struct {
		ID string `json:"id"`
	}
	if err := client.callKey(ctx, http.MethodPost, "/prices", form, &price,
		stripePriceKey(mode, plan.ID, plan.PricePence, plan.BillingInterval)); err != nil {
		return fmt.Errorf("create Stripe price: %w", err)
	}

	plan.StripeProductID = productID
	plan.StripePriceID = price.ID
	plan.StripeMode = mode
	now := time.Now().UTC()
	plan.StripeSyncedAt = &now
	plan.StripeSyncError = ""
	return nil
}

// retireStripePrice deactivates the price a plan used before an edit. It is
// best-effort: the new price is already live, and leaving an old price active
// only matters for hand-built checkout links, not for this app.
func retireStripePrice(ctx context.Context, client *stripeClient, priceID string) {
	if priceID == "" {
		return
	}
	form := url.Values{}
	form.Set("active", "false")
	if err := client.call(ctx, http.MethodPost, "/prices/"+priceID, form, nil); err != nil {
		slog.Warn("stripe disable old plan price failed", "priceId", priceID, "error", err)
	}
}

// switchStripeSubscriptionPrice moves an existing card subscription onto a
// different price, prorating the difference. An admin changing a nursery's
// plan must change what Stripe bills, otherwise the console and the invoice
// disagree every month.
func switchStripeSubscriptionPrice(ctx context.Context, client *stripeClient, subscriptionID, priceID string) error {
	var current struct {
		Items struct {
			Data []struct {
				ID string `json:"id"`
			} `json:"data"`
		} `json:"items"`
	}
	if err := client.call(ctx, http.MethodGet, "/subscriptions/"+subscriptionID, url.Values{}, &current); err != nil {
		return fmt.Errorf("read Stripe subscription: %w", err)
	}
	if len(current.Items.Data) == 0 {
		return fmt.Errorf("Stripe subscription has no items to switch")
	}
	form := url.Values{}
	form.Set("items[0][id]", current.Items.Data[0].ID)
	form.Set("items[0][price]", priceID)
	form.Set("proration_behavior", "create_prorations")
	form.Set("cancel_at_period_end", "false")
	if err := client.callKey(ctx, http.MethodPost, "/subscriptions/"+subscriptionID, form, nil,
		"kflex-plan-switch-"+subscriptionID+"-"+priceID); err != nil {
		return fmt.Errorf("switch Stripe subscription price: %w", err)
	}
	return nil
}

// planNeedsStripePrice reports whether the plan is purchasable and its local
// price differs from the price Stripe has on file.
func planNeedsStripePrice(plan, existing *Plan, mode string) bool {
	if plan == nil || !plan.Active || plan.PricePence <= 0 {
		return false
	}
	if plan.BillingInterval != "month" && plan.BillingInterval != "per_booking" {
		return false
	}
	if existing == nil || existing.StripePriceID == "" || existing.StripeMode != mode {
		return true
	}
	return existing.PricePence != plan.PricePence || existing.BillingInterval != plan.BillingInterval
}

// syncDiscountCodeToStripe creates (or refreshes) the Stripe Coupon and
// Promotion Code behind an admin discount code. The code is created with
// duration=once: a promotion discounts the first payment, not every renewal,
// which is the usual meaning of a launch code and keeps the platform from
// giving away a month of membership forever by accident.
func syncDiscountCodeToStripe(ctx context.Context, client *stripeClient, mode string, dc *DiscountCode) error {
	if dc == nil || dc.Code == "" {
		return fmt.Errorf("discount code is empty")
	}
	// A promotion code id from the other Stripe mode cannot be updated here.
	if dc.StripeMode != mode {
		dc.StripeCouponID = ""
		dc.StripePromotionCodeID = ""
	}

	if dc.StripeCouponID == "" {
		form := url.Values{}
		form.Set("name", "KFlex "+dc.Code)
		form.Set("duration", "once")
		form.Set("metadata[discountCode]", dc.Code)
		if dc.PercentOff > 0 {
			form.Set("percent_off", strconv.FormatFloat(dc.PercentOff, 'f', -1, 64))
		} else {
			form.Set("amount_off", strconv.FormatInt(dc.AmountOffPence, 10))
			form.Set("currency", "gbp")
		}
		if dc.ExpiresAt != nil {
			form.Set("redeem_by", strconv.FormatInt(dc.ExpiresAt.Unix(), 10))
		}
		var coupon struct {
			ID string `json:"id"`
		}
		if err := client.callKey(ctx, http.MethodPost, "/coupons", form, &coupon,
			"kflex-discount-coupon-"+mode+"-"+dc.Code); err != nil {
			return fmt.Errorf("create Stripe coupon: %w", err)
		}
		dc.StripeCouponID = coupon.ID
	}

	if dc.StripePromotionCodeID == "" {
		form := url.Values{}
		form.Set("coupon", dc.StripeCouponID)
		form.Set("code", dc.Code)
		form.Set("active", strconv.FormatBool(dc.Active))
		if dc.MaxRedemptions > 0 {
			form.Set("max_redemptions", strconv.Itoa(dc.MaxRedemptions))
		}
		if dc.ExpiresAt != nil {
			form.Set("expires_at", strconv.FormatInt(dc.ExpiresAt.Unix(), 10))
		}
		var promo struct {
			ID string `json:"id"`
		}
		if err := client.callKey(ctx, http.MethodPost, "/promotion_codes", form, &promo,
			"kflex-discount-promo-"+mode+"-"+dc.Code); err != nil {
			return fmt.Errorf("create Stripe promotion code: %w", err)
		}
		dc.StripePromotionCodeID = promo.ID
	} else if err := setStripePromotionActive(ctx, client, dc.StripePromotionCodeID, dc.Active); err != nil {
		return err
	}

	dc.StripeMode = mode
	now := time.Now().UTC()
	dc.StripeSyncedAt = &now
	dc.StripeSyncError = ""
	return nil
}

// refreshStripeRedemptions folds Stripe's times_redeemed into the local count.
// Redemptions made on Stripe's checkout page never pass through the admin
// ledger, so without this the console's "Used" column only counts manual
// discounts and a code can look unused while customers have already used it.
func refreshStripeRedemptions(ctx context.Context, client *stripeClient, dc *DiscountCode) {
	if dc == nil || dc.StripePromotionCodeID == "" {
		return
	}
	var promo struct {
		TimesRedeemed int `json:"times_redeemed"`
	}
	if err := client.call(ctx, http.MethodGet, "/promotion_codes/"+dc.StripePromotionCodeID, url.Values{}, &promo); err != nil {
		slog.Warn("stripe promotion code lookup failed", "promotionCodeId", dc.StripePromotionCodeID, "error", err)
		return
	}
	if promo.TimesRedeemed > dc.RedeemedCount {
		dc.RedeemedCount = promo.TimesRedeemed
	}
}

func setStripePromotionActive(ctx context.Context, client *stripeClient, promotionID string, active bool) error {
	form := url.Values{}
	form.Set("active", strconv.FormatBool(active))
	if err := client.call(ctx, http.MethodPost, "/promotion_codes/"+promotionID, form, nil); err != nil {
		return fmt.Errorf("update Stripe promotion code: %w", err)
	}
	return nil
}

// persistDiscountStripeState writes only the Stripe fields, so a failed sync
// can be recorded without overwriting a concurrent redemption count.
func persistDiscountStripeState(ctx context.Context, db *firestore.Client, dc *DiscountCode) {
	if db == nil || dc == nil || dc.Code == "" {
		return
	}
	updates := []firestore.Update{
		{Path: "stripeCouponId", Value: dc.StripeCouponID},
		{Path: "stripePromotionCodeId", Value: dc.StripePromotionCodeID},
		{Path: "stripeMode", Value: dc.StripeMode},
		{Path: "stripeSyncError", Value: dc.StripeSyncError},
	}
	if dc.StripeSyncedAt != nil {
		updates = append(updates, firestore.Update{Path: "stripeSyncedAt", Value: *dc.StripeSyncedAt})
	}
	if _, err := db.Collection("discountCodes").Doc(dc.Code).Update(ctx, updates); err != nil {
		slog.Warn("could not persist discount stripe state", "code", dc.Code, "error", err)
	}

	// Redemptions can happen in Stripe and in the admin ledger at the same
	// time; never let the sync move the counter backwards.
	if dc.RedeemedCount > 0 {
		ref := db.Collection("discountCodes").Doc(dc.Code)
		_ = db.RunTransaction(ctx, func(_ context.Context, tx *firestore.Transaction) error {
			snap, err := tx.Get(ref)
			if err != nil {
				return err
			}
			current, _ := snap.Data()["redeemedCount"].(int64)
			if int64(dc.RedeemedCount) <= current {
				return nil
			}
			return tx.Update(ref, []firestore.Update{{Path: "redeemedCount", Value: dc.RedeemedCount}})
		})
	}
}

// stripeDiscountSyncEnabled reports the mode string ("test"/"live") so callers
// can distinguish "Stripe is not configured" from a real failure.
func stripeDiscountSyncEnabled() (*stripeClient, string) {
	client, mode := stripeFromEnv()
	if strings.TrimSpace(mode) == "" {
		return nil, ""
	}
	return client, mode
}
