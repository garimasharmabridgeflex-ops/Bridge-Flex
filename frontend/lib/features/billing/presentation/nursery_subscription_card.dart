import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../app/providers.dart';
import '../../../core/constants/app_colors.dart';
import '../../../core/live/live_refresh.dart';
import '../domain/billing_models.dart';

final nurserySubscriptionProvider = FutureProvider.autoDispose<({NurserySubscription subscription, TrialCountdown trial})>((ref) {
  // A plan change, a paid invoice or a Stripe webhook all rewrite
  // `subscriptions/{uid}`, so this refetches exactly when that document
  // changes. The subscription card and the plan list therefore stay current
  // without being pulled back into a loading state every 15 seconds.
  final uid = ref.watch(authStateProvider).valueOrNull?.uid;
  if (uid != null) refetchOnDocumentChange(ref, 'subscriptions/$uid');
  // Also refetch when the app comes back to the foreground: updating a card or
  // paying an invoice happens in an external browser, which changes nothing in
  // Firestore until Stripe's webhook lands. Without this the banner could sit
  // on "Payment failed" after the card had already been fixed.
  ref.watch(liveTickProvider);
  return ref.watch(billingRepositoryProvider).getNurserySubscription();
});

final availablePlansProvider = FutureProvider.autoDispose<List<Plan>>((ref) {
  // Plans are edited rarely and never by the user; a change in the `plans`
  // collection is the only reason to re-read them.
  refetchOnCollectionChange(ref, 'plans');
  return ref.watch(billingRepositoryProvider).getPlans();
});

/// The membership banner shown at the top of the nursery dashboard and on the
/// profile.
///
/// It is deliberately compact and height-stable: it sits above the shift list,
/// so a growing card (or a spinner swapping in for its content) pushed the
/// page around every time the data refreshed. Loading now shows the same
/// shape as the loaded card, and every text line is bounded.
class NurserySubscriptionCard extends ConsumerWidget {
  const NurserySubscriptionCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subAsync = ref.watch(nurserySubscriptionProvider);

    return subAsync.when(skipLoadingOnRefresh: true,
      loading: () => const _BannerSkeleton(),
      error: (_, _) => _BannerShell(
        child: InkWell(
          onTap: () => context.push('/billing/subscriptions'),
          borderRadius: BorderRadius.circular(14),
          child: Row(
            children: [
              const Icon(Icons.card_membership_rounded, color: Color(0xFF2563EB), size: 20),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Membership',
                      style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: Color(0xFF0F172A)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Could not load your plan — tap to open plans & pricing',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              const Icon(Icons.chevron_right_rounded, size: 20, color: Color(0xFF94A3B8)),
            ],
          ),
        ),
      ),
      data: (data) {
        final sub = data.subscription;
        final trial = data.trial;
        final profile = ref.watch(ownProfileProvider).valueOrNull;
        final isApproved = profile?.nurseryApprovalStatus == 'approved';

        if (sub.isTrialing) {
          final isExpired = isApproved && trial.isExpired;
          final color = isExpired ? AppColors.coral : AppColors.teal;

          return _BannerShell(
            accent: color,
            tint: color,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      !isApproved
                          ? Icons.hourglass_top_rounded
                          : (isExpired ? Icons.timer_off_outlined : Icons.timer_outlined),
                      color: color,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        !isApproved
                            ? '${trial.trialDays}-Day Free Trial'
                            : (isExpired ? 'Free Trial Expired' : '${trial.trialDays}-Day Free Trial'),
                        style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: color),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        !isApproved
                            ? 'Pending Approval'
                            : (isExpired ? 'Expired' : '${trial.daysRemaining} days left'),
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: color),
                        maxLines: 1,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  !isApproved
                      ? 'Your trial activates once your nursery account is verified. All ${trial.trialDays} days are preserved.'
                      : (isExpired
                          ? 'Your trial has ended. Choose a plan or Pay As You Go to keep posting shifts.'
                          : 'Full access to practitioners and shift posting. Staffing hours are billed separately.'),
                  style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B), height: 1.35),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (isApproved && !isExpired && sub.trialEndDate != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    'Trial ends ${DateFormat('d MMM yyyy').format(sub.trialEndDate!)}',
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF334155)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: () => context.push('/billing/subscriptions'),
                        style: FilledButton.styleFrom(
                          backgroundColor: color,
                          minimumSize: const Size.fromHeight(36),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        child: const Text(
                          'Plans & upgrade',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () => context.push('/billing/invoices'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      child: const Text('Invoices', style: TextStyle(fontSize: 12), maxLines: 1),
                    ),
                  ],
                ),
              ],
            ),
          );
        }

        // Pay As You Go is billed per booking: there is no renewal date and no
        // card subscription to fix, so it never shows the past-due banner. The
        // old card fell through to "Payment failed — update your card" and a
        // Fix card button that could only answer "no card on file".
        if (sub.isPayAsYouGo) {
          return _BannerShell(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        sub.planName,
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: Color(0xFF0F172A)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      const Text(
                        'Billed per booking — no monthly charge',
                        style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => context.push('/billing/invoices'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  child: const Text('Invoices', style: TextStyle(fontSize: 12), maxLines: 1),
                ),
              ],
            ),
          );
        }

        // Active subscription.
        final pastDue = sub.isPastDue;
        return _BannerShell(
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      sub.planName,
                      style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: Color(0xFF0F172A)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      pastDue
                          ? 'Payment failed — update your card to continue'
                          : sub.cancelAtPeriodEnd
                              ? 'Ends ${DateFormat('d MMM yyyy').format(sub.currentPeriodEnd)} · Not renewing'
                              : 'Active · Renews ${DateFormat('d MMM yyyy').format(sub.currentPeriodEnd)}',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: pastDue ? AppColors.coral : const Color(0xFF64748B),
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                // 'Fix card' lands on the billing screen with the card flow
                // already open, rather than dropping the nursery on a plan
                // comparison and leaving them to find the button.
                onPressed: () => context.push(
                  pastDue ? '/billing/subscriptions?updateCard=1' : '/billing/invoices',
                ),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                child: Text(pastDue ? 'Fix card' : 'Invoices', style: const TextStyle(fontSize: 12), maxLines: 1),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The loading state uses the real card's outline at the real card's height,
/// so the dashboard below it does not jump when the data arrives.
class _BannerSkeleton extends StatelessWidget {
  const _BannerSkeleton();

  @override
  Widget build(BuildContext context) {
    return _BannerShell(
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(9),
            ),
            child: const Center(
              child: SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 1.8, color: Color(0xFF94A3B8)),
              ),
            ),
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Membership',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Color(0xFF334155)),
                  maxLines: 1,
                ),
                SizedBox(height: 3),
                Text(
                  'Loading your plan…',
                  style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                  maxLines: 1,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BannerShell extends StatelessWidget {
  const _BannerShell({required this.child, this.accent, this.tint});

  final Widget child;
  final Color? accent;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tint == null ? Colors.white : tint!.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: accent == null
              ? const Color(0xFFE2E8F0)
              : accent!.withValues(alpha: 0.3),
        ),
      ),
      child: child,
    );
  }
}
