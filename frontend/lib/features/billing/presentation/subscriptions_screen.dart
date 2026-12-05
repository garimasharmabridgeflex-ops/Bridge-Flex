import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/providers.dart';
import '../../../app/theme.dart';
import '../../../core/api/api_exception.dart';
import '../../../shared/constants/statutory_pay.dart';
import '../../../shared/widgets/shimmer_box.dart';
import '../../profile/domain/profile.dart';
import '../domain/billing_models.dart';
import 'nursery_subscription_card.dart';

class SubscriptionsScreen extends ConsumerStatefulWidget {
  const SubscriptionsScreen({super.key, this.startCardUpdate = false});

  /// Set when the nursery arrives from a "Fix card" / "Update card" button, so
  /// the billing action opens straight away instead of making them hunt for it.
  final bool startCardUpdate;

  @override
  ConsumerState<SubscriptionsScreen> createState() => _SubscriptionsScreenState();
}

class _SubscriptionsScreenState extends ConsumerState<SubscriptionsScreen>
    with WidgetsBindingObserver {
  String? _busyPlanId;
  bool _busyPortal = false;
  bool _busyCancel = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.startCardUpdate) {
      // Wait for the first frame: the sheet needs a Navigator context, and the
      // subscription has to be loaded before we know whether this account has
      // a card on file at all.
      WidgetsBinding.instance.addPostFrameCallback((_) => _openPortal());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Stripe Checkout/Portal open in an in-app browser tab. Coming back to the
  /// app is the signal that the payment may have completed, so refresh the
  /// membership — silently, since the status card keeps its last values.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ref.invalidate(nurserySubscriptionProvider);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(backgroundColor: const Color(0xFF1B2A4A), content: Text(message)),
    );
  }

  Future<void> _startCheckout(String planId) async {
    if (_busyPlanId != null) return;
    setState(() => _busyPlanId = planId);
    try {
      final result = await ref
          .read(billingRepositoryProvider)
          .createCheckoutSession(planId: planId);
      if (!mounted) return;
      if (result.url == null) {
        // Existing card subscription retuned in place — no redirect needed.
        ref.invalidate(nurserySubscriptionProvider);
        _showMessage('Your membership has been updated.');
        return;
      }
      final uri = Uri.parse(result.url!);
      var opened = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
      if (!opened) {
        opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      if (!opened) {
        _showMessage('Could not open the secure payment page.');
      }
    } on ApiException catch (e) {
      _showMessage(e.code == 'PLAN_NOT_CONFIGURED' || e.code == 'PAYMENTS_NOT_CONFIGURED'
          ? 'Card payments are being switched on — please try again shortly.'
          : e.message);
    } catch (_) {
      _showMessage('Could not start checkout. Please try again.');
    } finally {
      if (mounted) setState(() => _busyPlanId = null);
    }
  }

  /// No Stripe customer means no card has been saved yet. Say that plainly and
  /// offer to add one, instead of showing a Stripe error the nursery cannot
  /// act on.
  void _showNoCardOnFile() {
    final planId = ref.read(nurserySubscriptionProvider).valueOrNull?.subscription.planId ?? '';
    final canAddCard = planId.isNotEmpty && planId != 'payg' && planId != 'trial';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => Container(
        decoration: const BoxDecoration(
          color: Color(0xFFF8FAFC),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.credit_card_off_rounded, color: Color(0xFF1B2A4A)),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'No card on file',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Color(0xFF1B2A4A)),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              canAddCard
                  ? 'There is no card saved for this account yet. Add one now to keep your membership '
                      'active and pay staffing invoices in a single tap — card details are entered on Stripe, '
                      'never in this app.'
                  : 'Pay As You Go accounts have no saved card. Each staffing and booking-fee invoice '
                      'is paid by card when it arrives — card details are entered on Stripe, never in this app.',
              style: const TextStyle(color: Color(0xFF64748B), fontSize: 13),
            ),
            const SizedBox(height: 18),
            if (canAddCard)
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _startCheckout(planId);
                },
                icon: const Icon(Icons.credit_card_rounded, size: 18),
                label: const Text('Set up card payment'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF1B2A4A),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            if (canAddCard) const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => Navigator.of(ctx).pop(),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF1B2A4A),
                side: const BorderSide(color: Color(0xFFCBD5E1)),
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openPortal() async {
    if (_busyPortal) return;
    setState(() => _busyPortal = true);
    try {
      final url = await ref.read(billingRepositoryProvider).createBillingPortalSession();
      if (!mounted) return;
      final uri = Uri.parse(url);
      // In-app browser keeps the nursery in the app; Safari/Chrome is the
      // fallback when the in-app view is unavailable.
      var opened = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
      if (!opened) {
        opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      if (!opened) {
        _showMessage('Could not open the secure billing page. Please try again.');
        return;
      }
      // Stripe's portal is where the card is actually replaced. Refresh as soon
      // as the nursery returns, so the "Payment failed" banner clears.
      ref.invalidate(nurserySubscriptionProvider);
    } on ApiException catch (e) {
      switch (e.code) {
        case 'NO_CUSTOMER':
          _showNoCardOnFile();
        case 'PAYMENTS_NOT_CONFIGURED':
          _showMessage('Card payments are being switched on — please try again shortly.');
        case 'WRONG_ROLE':
          _showMessage('Only the nursery account owner can manage billing.');
        default:
          _showMessage(e.message);
      }
    } catch (_) {
      _showMessage('Could not open the billing portal. Please try again.');
    } finally {
      if (mounted) setState(() => _busyPortal = false);
    }
  }

  /// "Manage billing" opens Stripe's hosted portal for card-paying nurseries:
  /// update the card, download receipts, or cancel. Nothing about the card is
  /// ever handled in the app.
  Widget _manageBillingButton() {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OutlinedButton.icon(
          onPressed: _busyPortal ? null : _openPortal,
          icon: _busyPortal
              ? const SizedBox(
                  height: 14,
                  width: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.credit_card_rounded, size: 16),
          label: const Text(
            'Manage billing',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF1B2A4A),
            side: const BorderSide(color: Color(0xFFCBD5E1)),
            padding: const EdgeInsets.symmetric(vertical: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          ),
          const SizedBox(height: 6),
          const Text(
            'Opens Stripe\u2019s secure page to update the card, download receipts or cancel. No card details are stored in the app.',
            style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  /// Cancels a card membership at the end of the period already paid for. The
  /// recurring charge itself is stopped at Stripe by the backend, so the app
  /// cannot end a paid period early or leave the card being billed.
  Future<void> _cancelMembership() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel membership?'),
        content: const Text(
          'Your plan stays active until the end of the period you have already paid for, then ends. '
          'No further payment will be taken. No refund is issued for the current period.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep membership'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Cancel membership', style: TextStyle(color: Color(0xFFB91C1C))),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busyCancel = true);
    try {
      await ref.read(billingRepositoryProvider).cancelSubscription();
      ref.invalidate(nurserySubscriptionProvider);
      _showMessage('Membership cancelled — it ends at the close of the current period.');
    } on ApiException catch (e) {
      _showMessage(e.code == 'PAYMENTS_NOT_CONFIGURED'
          ? 'Card payments are being switched on — please try again shortly.'
          : e.message);
    } catch (_) {
      _showMessage('Could not cancel the membership. Please try again.');
    } finally {
      if (mounted) setState(() => _busyCancel = false);
    }
  }

  Widget _cancelMembershipButton() {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: TextButton(
        onPressed: _busyCancel ? null : _cancelMembership,
        style: TextButton.styleFrom(
          foregroundColor: const Color(0xFFB91C1C),
          padding: const EdgeInsets.symmetric(vertical: 10),
        ),
        child: _busyCancel
            ? const SizedBox(
                height: 14,
                width: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Cancel membership', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(ownProfileProvider).valueOrNull;
    final isNursery = profile?.role == UserRole.nursery;
    final plansAsync = ref.watch(availablePlansProvider);
    final subAsync = isNursery ? ref.watch(nurserySubscriptionProvider) : null;
    final currentPlanId = subAsync?.valueOrNull?.subscription.planId ?? '';

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        automaticallyImplyLeading: true,
        leading: Navigator.of(context).canPop()
            ? IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: 'Back',
                onPressed: () => context.pop(),
              )
            : null,
        backgroundColor: const Color(0xFFF8FAFC),
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0F172A)),
        title: Text(
          isNursery ? 'Membership & Subscriptions' : 'Practitioner Access',
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Color(0xFF0F172A),
          ),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Current Membership Status Banner ───────────────────────────
            if (isNursery) ...[
              subAsync?.when(skipLoadingOnRefresh: true,
                    loading: () => const _StatusCardSkeleton(),
                    // Never claim a status we could not read: the previous
                    // card asserted "Trial Active" on every failed request,
                    // even for a paid or expired account.
                    error: (e, _) => const _StatusCard(
                      title: 'Nursery Subscription',
                      subtitle: 'Current status unavailable',
                      badge: 'Not loaded',
                      badgeColor: Color(0xFF94A3B8),
                      icon: Icons.cloud_off_rounded,
                      details: 'We could not load your membership details. Check your connection and try again — your plan has not changed.',
                    ),
                    data: (data) {
                      final sub = data.subscription;
                      final trial = data.trial;
                      final isApproved = profile?.nurseryApprovalStatus == 'approved';

                      if (sub.isTrialing) {
                        if (!isApproved) {
                          return _StatusCard(
                            title: '${trial.trialDays}-Day Free Trial (Pending Approval)',
                            subtitle: 'Activates upon admin verification',
                            badge: 'Pending Verification',
                            badgeColor: const Color(0xFFF59E0B),
                            icon: Icons.hourglass_top_rounded,
                            details:
                                'Your ${trial.trialDays}-day free trial will activate automatically once your nursery account and Ofsted details are verified. All ${trial.trialDays} trial days will be preserved.',
                          );
                        }
                        return _StatusCard(
                          title: '${trial.trialDays}-Day Free Trial',
                          subtitle: trial.isExpired ? 'Trial has ended' : '${trial.daysRemaining} days remaining',
                          badge: trial.isExpired ? 'Expired' : '${trial.daysRemaining} Days Left',
                          badgeColor: trial.isExpired ? const Color(0xFFEF4444) : const Color(0xFF2563EB),
                          icon: trial.isExpired ? Icons.timer_off_outlined : Icons.timer_outlined,
                          details: trial.isExpired
                              ? 'Your free trial has concluded. Select an ongoing membership plan or choose Pay As You Go to continue posting shifts.'
                              : 'Your nursery is currently enjoying full access to the KFlex marketplace. Staffing hours worked are billed separately.',
                        );
                      }
                      if (sub.isPastDue) {
                        return Column(
                          children: [
                            const _StatusCard(
                              title: 'Payment failed',
                              subtitle: 'Your card was declined',
                              badge: 'Past due',
                              badgeColor: Color(0xFFEF4444),
                              icon: Icons.credit_card_off_rounded,
                              details:
                                  'Update your card to keep posting shifts. Stripe retries the payment automatically, and your membership stays paused until it succeeds.',
                            ),
                            _manageBillingButton(),
                          ],
                        );
                      }

                      // Pay As You Go has no renewal date and no card
                      // subscription, so it is always a healthy active row —
                      // never a payment failure to "fix".
                      if (sub.isPayAsYouGo) {
                        return _StatusCard(
                          title: sub.planName,
                          subtitle: 'Billed per booking',
                          badge: 'Active',
                          badgeColor: const Color(0xFF10B981),
                          icon: Icons.receipt_long_rounded,
                          details:
                              'No monthly subscription and no saved card. Each booking fee is invoiced separately and paid by card when the invoice is issued.',
                        );
                      }

                      if (sub.status == 'cancelled' || sub.status == 'expired') {
                        return Column(
                          children: [
                            _StatusCard(
                              title: sub.planName,
                              subtitle: 'Membership ended',
                              badge: 'Ended',
                              badgeColor: const Color(0xFF64748B),
                              icon: Icons.timer_off_outlined,
                              details:
                                  'Choose a plan below to start posting shifts again. Your invoices and completed bookings are unaffected.',
                            ),
                            if (sub.paidByCard) _manageBillingButton(),
                          ],
                        );
                      }

                      return Column(
                        children: [
                          _StatusCard(
                            title: sub.planName,
                            subtitle: sub.cancelAtPeriodEnd
                                ? 'Ends ${DateFormat('d MMMM yyyy').format(sub.currentPeriodEnd)}'
                                : 'Renews ${DateFormat('d MMMM yyyy').format(sub.currentPeriodEnd)}',
                            badge: sub.cancelAtPeriodEnd ? 'Cancelling' : 'Active',
                            badgeColor: sub.cancelAtPeriodEnd
                                ? const Color(0xFFF59E0B)
                                : const Color(0xFF10B981),
                            icon: sub.cancelAtPeriodEnd
                                ? Icons.event_busy_rounded
                                : Icons.verified_rounded,
                            details: sub.paidByCard
                                ? 'Paid by card through Stripe. Update your card or cancel any time in Manage billing.'
                                : 'Membership is active. Update your payment card any time in Manage billing.',
                          ),
                          if (sub.paidByCard) _manageBillingButton(),
                          if (sub.paidByCard && !sub.cancelAtPeriodEnd) _cancelMembershipButton(),
                        ],
                      );
                    },
                  ) ??
                  const SizedBox.shrink(),
            ] else ...[
              _StatusCard(
                title: 'Practitioner Membership',
                subtitle: 'Early years practitioner platform access',
                badge: 'Active',
                badgeColor: const Color(0xFF10B981),
                icon: Icons.check_circle_outline_rounded,
                details:
                    'Practitioners do not pay platform subscriptions on KFlex. You keep your full hourly earnings plus accrued ${StatutoryHolidayPay.label} statutory holiday pay.',
              ),
            ],
            if (isNursery) ...[
              const SizedBox(height: 24),

              // ── Section Header ─────────────────────────────────────────────
              const Text(
                'NURSERY MEMBERSHIP PLANS',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF64748B),
                  letterSpacing: 0.8,
                ),
              ),
              const SizedBox(height: 12),

              // ── Plans List ─────────────────────────────────────────────────
              plansAsync.when(skipLoadingOnRefresh: true,
                loading: () => const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: CircularProgressIndicator(strokeWidth: 2.5, color: Color(0xFF1B2A4A)),
                  ),
                ),
                error: (_, _) => _PlansUnavailable(
                  onRetry: () => ref.invalidate(availablePlansProvider),
                ),
                data: (plans) {
                  if (plans.isEmpty) {
                    return _PlansUnavailable(
                      onRetry: () => ref.invalidate(availablePlansProvider),
                    );
                  }
                  return Column(
                    children: plans.map((plan) {
                      return _PlanCard(
                        plan: plan,
                        isNursery: isNursery,
                        isCurrent: plan.id == currentPlanId,
                        busy: _busyPlanId == plan.id,
                        onSelect: () => _startCheckout(plan.id),
                      );
                    }).toList(),
                  );
                },
              ),
                          ] else ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Practitioner Access Benefits',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    const SizedBox(height: 14),
                    _PractitionerBenefitRow(
                      icon: Icons.money_off_rounded,
                      title: 'Zero Platform Commission',
                      desc: 'You keep 100% of your hourly rate with no hidden fees.',
                    ),
                    const SizedBox(height: 12),
                    _PractitionerBenefitRow(
                      icon: Icons.beach_access_rounded,
                      title: '${StatutoryHolidayPay.label} Statutory Holiday Pay',
                      desc: 'Accrued automatically on every completed shift and clearly itemized on weekly payslips.',
                    ),
                    const SizedBox(height: 12),
                    _PractitionerBenefitRow(
                      icon: Icons.school_outlined,
                      title: 'Complimentary EYFS Modules',
                      desc: 'Unlimited free access to continuous professional development modules and certificates.',
                    ),
                    const SizedBox(height: 12),
                    _PractitionerBenefitRow(
                      icon: Icons.verified_user_outlined,
                      title: 'Direct Weekly Payouts',
                      desc: 'Settled directly via bank transfer every Friday upon nursery timesheet sign-off.',
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Same footprint as a loaded status card, so arriving data does not shove
/// the plan list down the page.
class _StatusCardSkeleton extends StatelessWidget {
  const _StatusCardSkeleton();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: const [
          Row(
            children: [
              ShimmerBox(height: 36, width: 36, radius: 10),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ShimmerBox(height: 14, width: 180),
                    SizedBox(height: 6),
                    ShimmerBox(height: 11, width: 120),
                  ],
                ),
              ),
            ],
          ),
          SizedBox(height: 14),
          ShimmerBox(height: 11),
          SizedBox(height: 6),
          ShimmerBox(height: 11, width: 220),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.title,
    required this.subtitle,
    required this.badge,
    required this.badgeColor,
    required this.icon,
    required this.details,
  });

  final String title;
  final String subtitle;
  final String badge;
  final Color badgeColor;
  final IconData icon;
  final String details;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x060F172A),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: badgeColor, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF0F172A),
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: badgeColor.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            badge,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: badgeColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            details,
            style: const TextStyle(fontSize: 12.5, color: Color(0xFF475569), height: 1.45),
          ),
        ],
      ),
    ).animate().fadeIn(duration: 200.ms);
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.plan,
    required this.isNursery,
    required this.onSelect,
    this.isCurrent = false,
    this.busy = false,
  });

  final Plan plan;
  final bool isNursery;
  final VoidCallback onSelect;
  final bool isCurrent;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final isPremium = plan.id == 'premium';
    final isStandard = plan.id == 'standard';

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isPremium
              ? const Color(0xFF2563EB)
              : (isStandard ? const Color(0xFF93C5FD) : const Color(0xFFE2E8F0)),
          width: isPremium ? 2 : 1,
        ),
        boxShadow: [
          if (isPremium)
            const BoxShadow(
              color: Color(0x142563EB),
              blurRadius: 16,
              offset: Offset(0, 4),
            )
          else
            const BoxShadow(
              color: Color(0x060F172A),
              blurRadius: 8,
              offset: Offset(0, 2),
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                plan.name,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
              if (isPremium)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2563EB),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Text(
                    'MOST POPULAR',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Colors.white),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            plan.description,
            style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                plan.priceFormatted,
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF0F172A),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                plan.billingInterval == 'month'
                    ? '/ month (ex-VAT)'
                    : (plan.billingInterval == 'per_booking'
                        ? '/ booking (ex-VAT)'
                        : (plan.trialDays > 0 ? ' (${plan.trialDays}-day trial)' : '')),
                style: const TextStyle(fontSize: 12, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(color: Color(0xFFF1F5F9), height: 1),
          const SizedBox(height: 12),
          for (final benefit in plan.benefits) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  const Icon(Icons.check_circle_rounded, size: 16, color: Color(0xFF10B981)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      benefit,
                      style: const TextStyle(fontSize: 12.5, color: Color(0xFF334155), fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: !isNursery
                  ? () {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          backgroundColor: Color(0xFF1B2A4A),
                          content: Text(
                            'This plan is for nurseries. Staff practitioners enjoy 100% free lifetime access.',
                          ),
                        ),
                      );
                    }
                  : (busy || isCurrent || plan.billingInterval == 'none' ? null : onSelect),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF1B2A4A),
                foregroundColor: Colors.white,
                disabledBackgroundColor: const Color(0xFFE2E8F0),
                disabledForegroundColor: const Color(0xFF64748B),
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.pill)),
              ),
              child: busy
                  ? const SizedBox(
                      height: 16,
                      width: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : Text(
                      !isNursery
                          ? 'Learn More'
                          : isCurrent
                              ? 'Current plan'
                              : plan.billingInterval == 'none'
                                  ? 'Included with approval'
                                  : 'Continue to secure checkout',
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PlansUnavailable extends StatelessWidget {
  const _PlansUnavailable({required this.onRetry});

  final VoidCallback onRetry;

  /// Shown when live pricing cannot be loaded. Deliberately does not fall back
  /// to a bundled price list: quoting a price the administrator may have changed
  /// is worse than saying the prices are unavailable, and a nursery could not
  /// act on a checkout link for a plan that no longer exists.
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.receipt_long_outlined, size: 18, color: Color(0xFF1B2A4A)),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Live prices unavailable',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: Color(0xFF0F172A)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            'We only show the prices currently set for your account, so we will not list a plan we cannot confirm. Check your connection and try again.',
            style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('Retry'),
            style: OutlinedButton.styleFrom(
              foregroundColor: const Color(0xFF1B2A4A),
              side: const BorderSide(color: Color(0xFFCBD5E1)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ],
      ),
    );
  }
}

class _PractitionerBenefitRow extends StatelessWidget {
  const _PractitionerBenefitRow({
    required this.icon,
    required this.title,
    required this.desc,
  });

  final IconData icon;
  final String title;
  final String desc;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: const Color(0xFF10B981).withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, color: const Color(0xFF059669), size: 18),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF0F172A),
                ),
              ),
              const SizedBox(height: 2),
              Text(
                desc,
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFF64748B),
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
