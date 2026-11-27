import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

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

String _money(int pence) => '£${(pence / 100.0).toStringAsFixed(2)}';

String _typeLabel(Invoice inv) {
  switch (inv.type) {
    case 'booking_fee':
      return 'Booking fee';
    case 'weekly_staffing':
      return 'Staffing hours';
    case 'subscription':
      return 'Membership';
    default:
      return inv.type.replaceAll('_', ' ');
  }
}

Color _statusColor(Invoice inv) {
  if (inv.isPaid) return AppColors.emerald;
  if (inv.isOverdue) return AppColors.coral;
  return AppColors.amber;
}

String _statusLabel(Invoice inv) {
  if (inv.isPaid) return 'Paid';
  if (inv.isOverdue) return 'Overdue';
  return 'Due';
}

/// Renders an invoice's line items, resolving shift ids to their titles.
class _LineItemLabels extends ConsumerWidget {
  const _LineItemLabels({required this.items});

  final List<InvoiceLineItem> items;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shiftTitles =
        ref.watch(invoiceShiftsProvider).valueOrNull ?? const <String, String>{};
    return Column(
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0)
            const Divider(height: 1, color: AppColors.outlineSubtle),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    _lineLabel(items[i], shiftTitles),
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      fontWeight: FontWeight.w500,
                      color: AppColors.oxfordDark,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  items[i].totalFormatted,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: AppColors.oxfordDark,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _InvoiceRowItem extends StatelessWidget {
  const _InvoiceRowItem({required this.label, required this.value, this.emphasis = false});
  final String label;
  final String value;
  final bool emphasis;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(
        label,
        style: TextStyle(
          fontSize: emphasis ? 15 : 13,
          fontWeight: emphasis ? FontWeight.w800 : FontWeight.w400,
          color: emphasis ? AppColors.oxfordDark : const Color(0xFF64748B),
        ),
      ),
      Text(
        value,
        style: TextStyle(
          fontWeight: emphasis ? FontWeight.w900 : FontWeight.w700,
          fontSize: emphasis ? 20 : 13,
          color: emphasis ? AppColors.oxfordDark : AppColors.oxfordDark,
        ),
      ),
    ],
  );
}

class InvoicesScreen extends ConsumerStatefulWidget {
  const InvoicesScreen({super.key});

  @override
  ConsumerState<InvoicesScreen> createState() => _InvoicesScreenState();
}

class _InvoicesScreenState extends ConsumerState<InvoicesScreen> {
  /// all | unpaid | paid
  String _filter = 'all';

  Future<void> _openStripeInvoice(Invoice inv) async {
    final uri = Uri.tryParse(inv.stripeHostedUrl);
    if (uri == null) return;
    var opened = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
    if (!opened) {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: AppColors.oxford,
          content: Text('Could not open the secure payment page.'),
        ),
      );
    }
  }

  void _showInvoiceDetail(Invoice inv) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.75,
        minChildSize: 0.45,
        maxChildSize: 0.95,
        builder: (ctx, scrollController) => ListView(
          controller: scrollController,
          padding: EdgeInsets.fromLTRB(
            20,
            12,
            20,
            24 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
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
            const SizedBox(height: 18),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        inv.invoiceNumber,
                        style: const TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                          color: AppColors.oxfordDark,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${_typeLabel(inv)} · issued ${DateFormat('d MMM yyyy').format(inv.issueDate)}',
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: _statusColor(inv).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    _statusLabel(inv).toUpperCase(),
                    style: TextStyle(
                      color: _statusColor(inv),
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, color: Color(0xFF64748B)),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.porcelain,
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(color: AppColors.outlineSubtle),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          inv.isPaid ? 'Amount paid' : 'Amount due',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF64748B),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          inv.totalFormatted,
                          style: TextStyle(
                            fontSize: 26,
                            height: 1.1,
                            fontWeight: FontWeight.w900,
                            color: inv.isPaid ? AppColors.emerald : AppColors.oxfordDark,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        inv.isPaid && inv.paidAt != null
                            ? 'Paid ${DateFormat('d MMM yyyy').format(inv.paidAt!)}'
                            : 'Due ${DateFormat('d MMM yyyy').format(inv.dueDate)}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF334155),
                        ),
                      ),
                      if (inv.paymentReference.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          'Ref ${inv.paymentReference}',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF64748B),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            if (!inv.isPaid) ...[
              const SizedBox(height: 14),
              if (inv.canPayByCard)
                FilledButton.icon(
                  onPressed: () => _openStripeInvoice(inv),
                  icon: const Icon(Icons.lock_rounded, size: 16),
                  label: const Text('Pay securely by card'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.oxford,
                    minimumSize: const Size.fromHeight(48),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.amber.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: AppColors.amber.withValues(alpha: 0.2)),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.hourglass_top_rounded, size: 18, color: AppColors.amber),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'The secure card link is still being prepared. Pull to refresh in a moment.',
                          style: TextStyle(fontSize: 12, color: Color(0xFF64748B), height: 1.4),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 6),
              const Text(
                'Payment opens Stripe\u2019s hosted page. K Flex never stores card details.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
              ),
            ],
            const SizedBox(height: 22),
            const Text(
              'LINE ITEMS',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: Color(0xFF64748B),
                letterSpacing: 0.9,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border.all(color: AppColors.outlineSubtle),
                borderRadius: BorderRadius.circular(AppRadius.md),
              ),
              child: _LineItemLabels(items: inv.lineItems),
            ),
            const SizedBox(height: 18),
            _InvoiceRowItem(label: 'Subtotal (ex-VAT)', value: inv.subtotalFormatted),
            if (inv.vatPence > 0) ...[
              const SizedBox(height: 6),
              _InvoiceRowItem(
                label: 'VAT (${(inv.vatRate * 100).round()}%)',
                value: inv.vatFormatted,
              ),
            ],
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Divider(color: AppColors.outlineSubtle, height: 1),
            ),
            _InvoiceRowItem(label: inv.isPaid ? 'Total paid' : 'Total due', value: inv.totalFormatted, emphasis: true),
            if (inv.notes.trim().isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                inv.notes,
                style: const TextStyle(fontSize: 12, color: Color(0xFF64748B), height: 1.45),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final invoicesAsync = ref.watch(nurseryInvoicesProvider);

    return Scaffold(
      backgroundColor: AppColors.porcelain,
      appBar: AppBar(
        backgroundColor: AppColors.porcelain,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: false,
        leading: Navigator.of(context).canPop()
            ? IconButton(
                icon: const Icon(Icons.arrow_back_rounded, color: AppColors.oxford),
                onPressed: () => context.pop(),
              )
            : null,
        title: const Text(
          'Invoices',
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w800,
            color: AppColors.oxfordDark,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded, color: AppColors.oxford),
            onPressed: () => ref.invalidate(nurseryInvoicesProvider),
          ),
        ],
      ),
      body: RefreshIndicator(
        color: AppColors.oxford,
        onRefresh: () async => ref.invalidate(nurseryInvoicesProvider),
        child: invoicesAsync.when(
          skipLoadingOnRefresh: true,
          loading: () => const Center(
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: AppColors.oxford,
            ),
          ),
          error: (e, _) => ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              const SizedBox(height: 120),
              const Icon(Icons.cloud_off_rounded, size: 36, color: Color(0xFF94A3B8)),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  'Could not load your invoices. Check your connection and pull to retry.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFF64748B), height: 1.5),
                ),
              ),
            ],
          ),
          data: (invoices) {
            if (invoices.isEmpty) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: const [
                  SizedBox(height: 80),
                  _EmptyInvoices(),
                ],
              );
            }

            final unpaid = invoices.where((i) => !i.isPaid).toList();
            final paid = invoices.where((i) => i.isPaid).toList();
            final outstandingPence = unpaid.fold<int>(0, (sum, i) => sum + i.totalPence);
            final paidPence = paid.fold<int>(0, (sum, i) => sum + i.totalPence);
            final overdueCount = unpaid.where((i) => i.isOverdue).length;

            final filtered = switch (_filter) {
              'unpaid' => unpaid,
              'paid' => paid,
              _ => invoices,
            };

            return ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              children: [
                _InvoiceSummaryCard(
                  outstandingPence: outstandingPence,
                  paidPence: paidPence,
                  unpaidCount: unpaid.length,
                  overdueCount: overdueCount,
                ),
                const SizedBox(height: 18),
                _FilterBar(
                  selected: _filter,
                  allCount: invoices.length,
                  unpaidCount: unpaid.length,
                  paidCount: paid.length,
                  onChanged: (value) => setState(() => _filter = value),
                ),
                const SizedBox(height: 12),
                if (filtered.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 48),
                    child: Center(
                      child: Text(
                        'Nothing here yet.',
                        style: TextStyle(color: Color(0xFF64748B)),
                      ),
                    ),
                  )
                else
                  for (final inv in filtered) ...[
                    _InvoiceCard(
                      invoice: inv,
                      onTap: () => _showInvoiceDetail(inv),
                      onPay: inv.canPayByCard ? () => _openStripeInvoice(inv) : null,
                    ),
                    const SizedBox(height: 10),
                  ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _EmptyInvoices extends StatelessWidget {
  const _EmptyInvoices();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(22),
              decoration: BoxDecoration(
                color: AppColors.oxford.withValues(alpha: 0.06),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.receipt_long_outlined,
                size: 36,
                color: AppColors.oxford,
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              'No invoices yet',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                color: AppColors.oxfordDark,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'Your weekly staffing invoice appears here automatically once approved timesheets are billed. '
              'Booking fees are raised separately for each shift.',
              style: TextStyle(fontSize: 13, height: 1.5, color: Color(0xFF64748B)),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _InvoiceSummaryCard extends StatelessWidget {
  const _InvoiceSummaryCard({
    required this.outstandingPence,
    required this.paidPence,
    required this.unpaidCount,
    required this.overdueCount,
  });

  final int outstandingPence;
  final int paidPence;
  final int unpaidCount;
  final int overdueCount;

  @override
  Widget build(BuildContext context) {
    final clear = unpaidCount == 0;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [AppColors.oxford, AppColors.primaryLight],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: AppColors.oxford.withValues(alpha: 0.18),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.account_balance_wallet_rounded, color: Colors.white70, size: 18),
              const SizedBox(width: 8),
              Text(
                clear ? 'ALL SETTLED' : 'OUTSTANDING',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1,
                ),
              ),
              const Spacer(),
              if (overdueCount > 0)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppColors.coral,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    '$overdueCount overdue',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _money(outstandingPence),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 34,
              height: 1.05,
              fontWeight: FontWeight.w900,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            clear
                ? 'Every invoice has been paid. Thank you.'
                : '$unpaidCount invoice${unpaidCount == 1 ? '' : 's'} awaiting payment',
            style: const TextStyle(color: Colors.white70, fontSize: 12.5),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                const Icon(Icons.check_circle_outline_rounded, color: Colors.white70, size: 16),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Paid to date',
                    style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
                Text(
                  _money(paidPence),
                  style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.selected,
    required this.allCount,
    required this.unpaidCount,
    required this.paidCount,
    required this.onChanged,
  });

  final String selected;
  final int allCount;
  final int unpaidCount;
  final int paidCount;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final options = [
      ('all', 'All', allCount),
      ('unpaid', 'Unpaid', unpaidCount),
      ('paid', 'Paid', paidCount),
    ];
    return Row(
      children: [
        for (final (value, label, count) in options) ...[
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(right: value == 'paid' ? 0 : 8),
              child: GestureDetector(
                onTap: () => onChanged(value),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: selected == value ? AppColors.oxford : Colors.white,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: selected == value ? AppColors.oxford : AppColors.outlineSubtle,
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: selected == value ? Colors.white : const Color(0xFF475569),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$count',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: selected == value ? Colors.white70 : const Color(0xFF94A3B8),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _InvoiceCard extends StatelessWidget {
  const _InvoiceCard({required this.invoice, required this.onTap, this.onPay});

  final Invoice invoice;
  final VoidCallback onTap;
  final VoidCallback? onPay;

  @override
  Widget build(BuildContext context) {
    final color = _statusColor(invoice);
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: AppColors.outlineSubtle),
          ),
          child: Column(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      invoice.isPaid
                          ? Icons.check_rounded
                          : (invoice.isOverdue
                              ? Icons.priority_high_rounded
                              : Icons.receipt_long_rounded),
                      color: color,
                      size: 21,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          invoice.invoiceNumber,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: AppColors.oxfordDark,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _typeLabel(invoice),
                          style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          invoice.isPaid && invoice.paidAt != null
                              ? 'Paid ${DateFormat('d MMM yyyy').format(invoice.paidAt!)}'
                              : 'Due ${DateFormat('d MMM yyyy').format(invoice.dueDate)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: invoice.isOverdue && !invoice.isPaid
                                ? AppColors.coral
                                : const Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        invoice.totalFormatted,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          color: AppColors.oxfordDark,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: color.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Text(
                          _statusLabel(invoice),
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
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      invoice.canPayByCard
                          ? 'Card payment ready'
                          : (invoice.isPaid
                              ? (invoice.paymentReference.isNotEmpty
                                  ? 'Ref ${invoice.paymentReference}'
                                  : 'Payment received')
                              : 'Preparing secure card link'),
                      style: const TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8)),
                    ),
                  ),
                  if (onPay != null)
                    FilledButton(
                      onPressed: onPay,
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.oxford,
                        minimumSize: const Size(0, 34),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(9),
                        ),
                      ),
                      child: const Text(
                        'Pay now',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                      ),
                    )
                  else
                    const Row(
                      children: [
                        Text(
                          'View details',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: AppColors.oxford,
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, size: 18, color: AppColors.oxford),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
