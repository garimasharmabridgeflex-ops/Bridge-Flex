import '../../timesheets/domain/timesheet.dart';

class PayrollProfile {
  const PayrollProfile({
    required this.uid,
    this.bankAccountName = '',
    this.bankAccountNumberMasked = '',
    this.bankSortCode = '',
    this.nationalInsuranceNumberMasked = '',
    this.eligibleForRolledUpHolidayPay = false,
  });

  final String uid;
  final String bankAccountName;
  final String bankAccountNumberMasked;
  final String bankSortCode;
  final String nationalInsuranceNumberMasked;
  final bool eligibleForRolledUpHolidayPay;

  factory PayrollProfile.fromJson(Map<String, dynamic> json) => PayrollProfile(
        uid: json['uid'] as String? ?? '',
        bankAccountName: json['bankAccountName'] as String? ?? '',
        bankAccountNumberMasked: json['bankAccountNumberMasked'] as String? ?? '',
        bankSortCode: json['bankSortCode'] as String? ?? '',
        nationalInsuranceNumberMasked: json['nationalInsuranceNumberMasked'] as String? ?? '',
        eligibleForRolledUpHolidayPay: json['eligibleForRolledUpHolidayPay'] as bool? ?? false,
      );
}

class Payslip {
  const Payslip({
    required this.id,
    required this.practitionerId,
    required this.periodId,
    required this.periodName,
    required this.storagePath,
    required this.fileName,
    required this.uploadedAt,
  });

  final String id;
  final String practitionerId;
  final String periodId;
  final String periodName;
  final String storagePath;
  final String fileName;
  final DateTime uploadedAt;

  factory Payslip.fromJson(Map<String, dynamic> json) => Payslip(
        id: json['id'] as String? ?? '',
        practitionerId: json['practitionerId'] as String? ?? '',
        periodId: json['periodId'] as String? ?? '',
        periodName: json['periodName'] as String? ?? '',
        storagePath: json['storagePath'] as String? ?? '',
        fileName: json['fileName'] as String? ?? '',
        uploadedAt: DateTime.tryParse(json['uploadedAt'] as String? ?? '') ?? DateTime.now(),
      );
}

/// One payroll run this practitioner appears on, as stored in the pay period
/// and its line. Everything shown on the earnings screen comes from here rather
/// than from a fixed date or status, so a period that has not been paid cannot
/// display as paid.
class PayPeriodSummary {
  const PayPeriodSummary({
    required this.periodId,
    required this.periodName,
    required this.startDate,
    required this.endDate,
    required this.status,
    required this.lineStatus,
    required this.grossPayPence,
    required this.basicPayPence,
    required this.holidayPayPence,
    required this.completedShifts,
    required this.totalBillableMinutes,
    this.paidAt,
  });

  final String periodId;
  final String periodName;
  final DateTime? startDate;
  final DateTime? endDate;
  final String status;
  final String lineStatus;
  final int grossPayPence;
  final int basicPayPence;
  final int holidayPayPence;
  final int completedShifts;
  final int totalBillableMinutes;
  final DateTime? paidAt;

  bool get isPaid => status == 'paid' || lineStatus == 'paid';

  /// Plain-language state of the run, using only the statuses the admin console
  /// actually sets (draft → approved → processed → paid).
  String get statusLabel {
    if (isPaid) return 'Paid';
    switch (status) {
      case 'processed':
        return 'Payment processing';
      case 'approved':
        return 'Approved';
      default:
        return 'In preparation';
    }
  }

  String get grossFormatted => _money(grossPayPence);
  String get basicFormatted => _money(basicPayPence);
  String get holidayFormatted => _money(holidayPayPence);

  String get periodLabel {
    final start = startDate;
    final end = endDate;
    if (start == null || end == null) {
      return periodName.isNotEmpty ? periodName : 'Pay period';
    }
    return '${_shortDate(start)} – ${_shortDate(end)}';
  }

  String get paidOnLabel => paidAt == null ? '' : 'Paid ${_shortDate(paidAt!)}';

  String get hoursFormatted => formatMinutes(totalBillableMinutes);

  static String _money(int pence) => '£${(pence / 100.0).toStringAsFixed(2)}';
  static String _shortDate(DateTime d) => '${d.day} ${_months[d.month - 1]}';
  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  factory PayPeriodSummary.fromJson(Map<String, dynamic> json) => PayPeriodSummary(
        periodId: json['periodId'] as String? ?? '',
        periodName: json['periodName'] as String? ?? '',
        startDate: DateTime.tryParse(json['startDate'] as String? ?? '')?.toLocal(),
        endDate: DateTime.tryParse(json['endDate'] as String? ?? '')?.toLocal(),
        status: json['status'] as String? ?? '',
        lineStatus: json['lineStatus'] as String? ?? '',
        grossPayPence: (json['grossPayPence'] as num?)?.toInt() ?? 0,
        basicPayPence: (json['basicPayPence'] as num?)?.toInt() ?? 0,
        holidayPayPence: (json['holidayPayPence'] as num?)?.toInt() ?? 0,
        completedShifts: (json['completedShifts'] as num?)?.toInt() ?? 0,
        totalBillableMinutes: (json['totalBillableMinutes'] as num?)?.toInt() ?? 0,
        paidAt: DateTime.tryParse(json['paidAt'] as String? ?? '')?.toLocal(),
      );
}

String formatMinutes(int minutes) {
  final hours = minutes ~/ 60;
  final mins = minutes % 60;
  if (mins == 0) return '${hours}h';
  return '${hours}h ${mins}m';
}

class PractitionerEarningsSummary {
  const PractitionerEarningsSummary({
    required this.totalCompletedShifts,
    required this.totalBillableMinutes,
    required this.totalGrossPayPence,
    required this.totalBasicPayPence,
    required this.totalHolidayPayPence,
    required this.eligibleForRolledUpHolidayPay,
    required this.recentTimesheets,
    required this.payslips,
    this.currentPayPeriod,
    this.lastPaidPeriod,
    this.pendingApprovedShifts = 0,
    this.pendingApprovedPence = 0,
    this.paidToDatePence = 0,
  });

  final int totalCompletedShifts;
  final int totalBillableMinutes;
  final int totalGrossPayPence;
  final int totalBasicPayPence;
  final int totalHolidayPayPence;
  final bool eligibleForRolledUpHolidayPay;
  final List<Timesheet> recentTimesheets;
  final List<Payslip> payslips;

  /// The payroll run this practitioner is next to be paid for, if any.
  final PayPeriodSummary? currentPayPeriod;

  /// The most recent run that has actually been marked paid.
  final PayPeriodSummary? lastPaidPeriod;

  /// Approved timesheets that no payroll run has picked up yet.
  final int pendingApprovedShifts;
  final int pendingApprovedPence;
  final int paidToDatePence;

  /// What the header card describes: the open run, else the last paid one.
  PayPeriodSummary? get headlinePeriod => currentPayPeriod ?? lastPaidPeriod;

  // Header values fall back to lifetime totals only when no payroll run exists
  // for this practitioner yet, in which case the label says so explicitly.
  String get headlineLabel {
    if (currentPayPeriod != null) return 'THIS PAY PERIOD';
    if (lastPaidPeriod != null) return 'LAST PAY PERIOD';
    return 'TOTAL GROSS EARNINGS';
  }

  String get headlineAmount => headlinePeriod?.grossFormatted ?? grossPayFormatted;
  String get headlineBasic => headlinePeriod?.basicFormatted ?? basicPayFormatted;
  String get headlineHoliday => headlinePeriod?.holidayFormatted ?? holidayPayFormatted;
  String get headlineHours => headlinePeriod?.hoursFormatted ?? billableHoursFormatted;
  String get headlineStatus => headlinePeriod?.statusLabel ?? 'Bank transfer';
  String get headlinePeriodText => headlinePeriod?.periodLabel ?? 'No payroll run yet';
  String get headlineCaption {
    final period = headlinePeriod;
    if (period == null) {
      return 'All approved work to date';
    }
    if (period.isPaid) {
      return period.paidOnLabel.isNotEmpty ? period.paidOnLabel : 'Paid by bank transfer';
    }
    return 'Paid by bank transfer once the run is approved';
  }

  /// Lifetime context under the hero, so a period view doesn't hide the total.
  String get lifetimeCaption =>
      '$grossPayFormatted earned across $totalCompletedShifts ${totalCompletedShifts == 1 ? 'shift' : 'shifts'}';

  String get grossPayFormatted => '£${(totalGrossPayPence / 100.0).toStringAsFixed(2)}';
  String get basicPayFormatted => '£${(totalBasicPayPence / 100.0).toStringAsFixed(2)}';
  String get holidayPayFormatted => '£${(totalHolidayPayPence / 100.0).toStringAsFixed(2)}';
  String get pendingFormatted => '£${(pendingApprovedPence / 100.0).toStringAsFixed(2)}';

  String get billableHoursFormatted => formatMinutes(totalBillableMinutes);

  factory PractitionerEarningsSummary.fromJson(Map<String, dynamic> json) {
    final rawTs = (json['recentTimesheets'] as List?) ?? const [];
    final timesheets = rawTs
        .cast<Map<String, dynamic>>()
        .map((e) => Timesheet.fromJson(e))
        .toList();

    final rawPs = (json['payslips'] as List?) ?? const [];
    final payslips = rawPs
        .cast<Map<String, dynamic>>()
        .map((e) => Payslip.fromJson(e))
        .toList();

    final current = json['currentPayPeriod'];
    final lastPaid = json['lastPaidPeriod'];

    return PractitionerEarningsSummary(
      totalCompletedShifts: (json['totalCompletedShifts'] as num?)?.toInt() ?? 0,
      totalBillableMinutes: (json['totalBillableMinutes'] as num?)?.toInt() ?? 0,
      totalGrossPayPence: (json['totalGrossPayPence'] as num?)?.toInt() ?? 0,
      totalBasicPayPence: (json['totalBasicPayPence'] as num?)?.toInt() ?? 0,
      totalHolidayPayPence: (json['totalHolidayPayPence'] as num?)?.toInt() ?? 0,
      eligibleForRolledUpHolidayPay: json['eligibleForRolledUpHolidayPay'] as bool? ?? false,
      recentTimesheets: timesheets,
      payslips: payslips,
      currentPayPeriod: current is Map<String, dynamic> ? PayPeriodSummary.fromJson(current) : null,
      lastPaidPeriod: lastPaid is Map<String, dynamic> ? PayPeriodSummary.fromJson(lastPaid) : null,
      pendingApprovedShifts: (json['pendingApprovedShifts'] as num?)?.toInt() ?? 0,
      pendingApprovedPence: (json['pendingApprovedPence'] as num?)?.toInt() ?? 0,
      paidToDatePence: (json['paidToDatePence'] as num?)?.toInt() ?? 0,
    );
  }
}
