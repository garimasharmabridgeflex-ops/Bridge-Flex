import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../app/providers.dart';
import '../../../app/theme.dart';
import '../domain/billing_models.dart';

final nurseryInvoicesProvider = StreamProvider.autoDispose<List<Invoice>>((
  ref,
) {
  // Live Firestore listener: a weekly invoice generated on the admin side
  // shows up the moment it is written instead of on the next heartbeat
  // tick. Rules already scope the query to what a nursery may read
  // (invoices are readable when nurseryId == caller).
  final uid = ref.watch(authStateProvider).valueOrNull?.uid;
  if (uid == null) return Stream<List<Invoice>>.value(const []);
  return ref.watch(billingRepositoryProvider).watchInvoices(uid);
});

/// Invoice line descriptions are written by the backend with the raw shift id
/// in them ("… (Shift cm3abc…)"), which means nothing to a nursery reader.
/// The title is resolved client-side here so invoices generated before the
/// backend started embedding the title show the shift name too.
final invoiceShiftsProvider = FutureProvider.autoDispose<Map<String, String>>((
  ref,
) async {
  try {
    final shifts = await ref.watch(shiftRepositoryProvider).fetchMyShifts();
    return {for (final s in shifts) s.id: s.title};
  } catch (_) {
    // The lookup is cosmetic — an invoice must still render if shifts fail to load.
    return const <String, String>{};
  }
});

/// Swaps `(Shift <id>)` for `(<shift title>)` when the shift is known.
String _lineLabel(InvoiceLineItem item, Map<String, String> shiftTitles) {
  final id = item.shiftId;
  final title = id == null ? null : shiftTitles[id];
  if (title == null || title.isEmpty) return item.description;
  return item.description.replaceFirst('(Shift $id)', '($title)');
}

/// Renders an invoice's line items, resolving shift ids to their titles.
class _LineItemLabels extends ConsumerWidget {
  const _LineItemLabels({required this.items});

  final List<InvoiceLineItem> items;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shiftTitles =
        ref.watch(invoiceShiftsProvider).valueOrNull ??
        const <String, String>{};
    return Column(
      children: [
        for (final item in items)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _lineLabel(item, shiftTitles),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                ),
                Text(
                  item.totalFormatted,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF0F172A),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class InvoicesScreen extends ConsumerWidget {
  const InvoicesScreen({super.key});

  void _showInvoiceDetail(BuildContext context, Invoice inv) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          16,
          20,
          20 + MediaQuery.of(ctx).viewInsets.bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFCBD5E1),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Text(
                    inv.invoiceNumber,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(
                    Icons.close_rounded,
                    color: Color(0xFF64748B),
                  ),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
            Text(
              'Issued: ${DateFormat('d MMM yyyy').format(inv.issueDate)} · Due: ${DateFormat('d MMM yyyy').format(inv.dueDate)}',
              style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
            ),
            if (!inv.isPaid) ...[
              const SizedBox(height: 16),
              // Payment sits directly under the header, before the line items:
              // it is the one action a nursery opens an unpaid invoice for.
              // Showing it at the very bottom meant scrolling past the whole
              // breakdown (and, on a phone, past the fold) to find it.
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Due ${DateFormat('d MMM yyyy').format(inv.dueDate)} · ${inv.invoiceNumber}',
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      inv.canPayByCard
                          ? 'Pay securely by card — this opens Stripe\'s hosted invoice page. No card details are stored in the app.'
                          : 'The card payment link is still being prepared. Pull to refresh in a moment.',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF64748B),
                        height: 1.5,
                      ),
                    ),
                    if (inv.canPayByCard) ...[
                      const SizedBox(height: 10),
                      FilledButton.icon(
                        onPressed: () => _openStripeInvoice(context, inv),
                        icon: const Icon(Icons.credit_card_rounded, size: 16),
                        label: const Text(
                          'Pay by card',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF1B2A4A),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 20),
            const Text(
              'LINE ITEMS',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: Color(0xFF64748B),
                letterSpacing: 0.8,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                border: Border.all(color: const Color(0xFFE2E8F0)),
                borderRadius: BorderRadius.circular(12),
              ),
              child: _LineItemLabels(items: inv.lineItems),
            ),
            const SizedBox(height: 16),
            _InvoiceRowItem(
              label: 'Subtotal (ex-VAT)',
              value: inv.subtotalFormatted,
            ),
            if (inv.vatPence > 0) ...[
              const SizedBox(height: 4),
              _InvoiceRowItem(
                label: 'VAT (${(inv.vatRate * 100).round()}%)',
                value: inv.vatFormatted,
              ),
            ],
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Divider(color: Color(0xFFE2E8F0), height: 1),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Total Due',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0F172A),
                  ),
                ),
                Text(
                  inv.totalFormatted,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF059669),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            if (inv.isPaid) ...[
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFF059669).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: const Color(0xFF059669).withValues(alpha: 0.2),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.check_circle_rounded,
                      color: Color(0xFF059669),
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${inv.paidAt != null ? 'Paid ${DateFormat('d MMM yyyy').format(inv.paidAt!)}' : 'Paid'}${inv.paymentReference.isNotEmpty ? ' · Ref: ${inv.paymentReference}' : ''}',
                        style: const TextStyle(
                          color: Color(0xFF059669),
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Future<void> _openStripeInvoice(BuildContext context, Invoice inv) async {
    final uri = Uri.tryParse(inv.stripeHostedUrl);
    if (uri == null) return;
    var opened = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
    if (!opened) {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Color(0xFF1B2A4A),
          content: Text('Could not open the secure payment page.'),
        ),
      );
    }
  }

  Color _statusColor(Invoice inv) {
    if (inv.isPaid) return const Color(0xFF059669);
    if (inv.isOverdue) return const Color(0xFFDC2626);
    return const Color(0xFFD97706);
  }

  String _statusLabel(Invoice inv) {
    if (inv.isPaid) return 'PAID';
    if (inv.isOverdue) return 'OVERDUE';
    return 'PENDING';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final invoicesAsync = ref.watch(nurseryInvoicesProvider);

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF8FAFC),
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: false,
        leading: Navigator.of(context).canPop()
            ? IconButton(
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: Color(0xFF1B2A4A),
                ),
                onPressed: () => context.pop(),
              )
            : null,
        title: const Text(
          'Invoices & Billing',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Color(0xFF0F172A),
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh_rounded, color: Color(0xFF1B2A4A)),
            onPressed: () => ref.invalidate(nurseryInvoicesProvider),
          ),
        ],
      ),
      body: RefreshIndicator(
        color: const Color(0xFF1B2A4A),
        onRefresh: () async => ref.invalidate(nurseryInvoicesProvider),
        child: invoicesAsync.when(
          skipLoadingOnRefresh: true,
          loading: () => const Center(
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: Color(0xFF1B2A4A),
            ),
          ),
          error: (e, _) => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(
                'Could not load invoices: $e',
                style: const TextStyle(color: Color(0xFF64748B)),
                textAlign: TextAlign.center,
              ),
            ),
          ),
          data: (invoices) {
            if (invoices.isEmpty) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  const SizedBox(height: 100),
                  Center(
                    child: Column(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(22),
                          decoration: BoxDecoration(
                            color: const Color(
                              0xFF1B2A4A,
                            ).withValues(alpha: 0.07),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.receipt_long_outlined,
                            size: 36,
                            color: Color(0xFF1B2A4A),
                          ),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'No invoices yet',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 48),
                          child: Text(
                            'Weekly invoices are generated automatically for approved staffing hours.',
                            style: TextStyle(
                              fontSize: 13,
                              color: Color(0xFF64748B),
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            }

            return ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),
              itemCount: invoices.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (ctx, idx) {
                final inv = invoices[idx];
                final color = _statusColor(inv);
                final label = _statusLabel(inv);

                return GestureDetector(
                  onTap: () => _showInvoiceDetail(context, inv),
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x060F172A),
                          blurRadius: 10,
                          offset: Offset(0, 3),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            Icons.receipt_long_rounded,
                            color: color,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                inv.invoiceNumber,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14,
                                  color: Color(0xFF0F172A),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Issued ${DateFormat('d MMM yyyy').format(inv.issueDate)}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF64748B),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              inv.totalFormatted,
                              style: const TextStyle(
                                fontWeight: FontWeight.w900,
                                fontSize: 15,
                                color: Color(0xFF0F172A),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: color.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.pill,
                                ),
                              ),
                              child: Text(
                                label,
                                style: TextStyle(
                                  color: color,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.4,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 8),
                        // Pay from the list, not just inside the detail sheet:
                        // an unpaid invoice is opened to be paid, and hunting
                        // for the link in an email is not a payment flow.
                        if (inv.canPayByCard)
                          FilledButton(
                            onPressed: () => _openStripeInvoice(context, inv),
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF1B2A4A),
                              minimumSize: const Size(0, 34),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            child: const Text(
                              'Pay',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          )
                        else
                          const Icon(
                            Icons.chevron_right_rounded,
                            color: Color(0xFFCBD5E1),
                            size: 20,
                          ),
                      ],
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

class _InvoiceRowItem extends StatelessWidget {
  const _InvoiceRowItem({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(
        label,
        style: const TextStyle(fontSize: 13, color: Color(0xFF64748B)),
      ),
      Text(
        value,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 13,
          color: Color(0xFF0F172A),
        ),
      ),
    ],
  );
}
