import 'package:cloud_firestore/cloud_firestore.dart';

class Plan {
  const Plan({
    required this.id,
    required this.name,
    required this.description,
    required this.pricePence,
    required this.billingInterval,
    required this.bookingAllowance,
    required this.trialDays,
    required this.active,
    this.benefits = const [],
  });

  final String id;
  final String name;
  final String description;
  final int pricePence;
  final String billingInterval;
  final int bookingAllowance;
  final int trialDays;
  final bool active;
  final List<String> benefits;

  String get priceFormatted {
    if (pricePence == 0) return 'Free';
    return '£${(pricePence / 100.0).toStringAsFixed(2)}';
  }

  factory Plan.fromJson(Map<String, dynamic> json) => Plan(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        description: json['description'] as String? ?? '',
        pricePence: (json['pricePence'] as num?)?.toInt() ?? 0,
        billingInterval: json['billingInterval'] as String? ?? 'month',
        bookingAllowance: (json['bookingAllowance'] as num?)?.toInt() ?? 0,
        trialDays: (json['trialDays'] as num?)?.toInt() ?? 0,
        active: json['active'] as bool? ?? true,
        benefits: (json['benefits'] as List?)?.map((e) => e.toString()).toList() ?? const [],
      );
}

class TrialCountdown {
  const TrialCountdown({
    required this.daysRemaining,
    required this.isExpired,
    this.trialDays = 14,
  });

  final int daysRemaining;
  final bool isExpired;

  /// The trial length configured on the trial plan, so copy says "21-day"
  /// when an admin changes it rather than always claiming 14.
  final int trialDays;

  factory TrialCountdown.fromJson(Map<String, dynamic> json) => TrialCountdown(
        daysRemaining: (json['daysRemaining'] as num?)?.toInt() ?? 0,
        isExpired: json['isExpired'] as bool? ?? false,
        trialDays: (json['trialDays'] as num?)?.toInt() ?? 14,
      );
}

class NurserySubscription {
  const NurserySubscription({
    required this.nurseryId,
    required this.planId,
    required this.planName,
    required this.status,
    this.trialStartDate,
    this.trialEndDate,
    required this.currentPeriodStart,
    required this.currentPeriodEnd,
    this.cancelAtPeriodEnd = false,
    this.paymentMethod = 'card',
    this.assignedByAdmin = false,
    this.stripeCustomerId = '',
    this.stripeSubscriptionId = '',
    this.lastPaymentAt,
  });

  final String nurseryId;
  final String planId;
  final String planName;
  final String status;
  final DateTime? trialStartDate;
  final DateTime? trialEndDate;
  final DateTime currentPeriodStart;
  final DateTime currentPeriodEnd;
  final bool cancelAtPeriodEnd;
  final String paymentMethod;
  final bool assignedByAdmin;

  /// Set only for nurseries that pay by card through Stripe. Empty means the
  /// membership is settled by BACS / admin assignment instead.
  final String stripeCustomerId;
  final String stripeSubscriptionId;
  final DateTime? lastPaymentAt;

  bool get isTrialing => status == 'trialing';
  bool get isActive => status == 'active';
  bool get isExpired => status == 'expired' || status == 'cancelled';
  bool get isPastDue => status == 'past_due';

  /// Pay As You Go is billed per booking: there is no renewal date and no card
  /// subscription, so nothing about it can be "fixed" by updating a card.
  bool get isPayAsYouGo => planId == 'payg';

  /// A live card relationship is a Stripe subscription. A PAYG row can carry a
  /// Stripe customer (from a checkout) without any subscription behind it, and
  /// treating that as a card membership produced a "Manage billing" button that
  /// could only ever fail.
  bool get paidByCard =>
      stripeSubscriptionId.isNotEmpty || (stripeCustomerId.isNotEmpty && !isPayAsYouGo);

  factory NurserySubscription.fromJson(Map<String, dynamic> json) {
    DateTime parseDate(dynamic v) {
      if (v is String) return DateTime.tryParse(v) ?? DateTime.now();
      if (v is DateTime) return v;
      return DateTime.now();
    }

    DateTime? parseDateOpt(dynamic v) {
      if (v == null) return null;
      if (v is String) return DateTime.tryParse(v);
      if (v is DateTime) return v;
      return null;
    }

    return NurserySubscription(
      nurseryId: json['nurseryId'] as String? ?? '',
      planId: json['planId'] as String? ?? 'trial',
      planName: json['planName'] as String? ?? 'Free Trial',
      status: json['status'] as String? ?? 'trialing',
      trialStartDate: parseDateOpt(json['trialStartDate']),
      trialEndDate: parseDateOpt(json['trialEndDate']),
      currentPeriodStart: parseDate(json['currentPeriodStart']),
      currentPeriodEnd: parseDate(json['currentPeriodEnd']),
      cancelAtPeriodEnd: json['cancelAtPeriodEnd'] as bool? ?? false,
      paymentMethod: json['paymentMethod'] as String? ?? 'card',
      assignedByAdmin: json['assignedByAdmin'] as bool? ?? false,
      stripeCustomerId: json['stripeCustomerId'] as String? ?? '',
      stripeSubscriptionId: json['stripeSubscriptionId'] as String? ?? '',
      lastPaymentAt: parseDateOpt(json['lastPaymentAt']),
    );
  }
}

class InvoiceLineItem {
  const InvoiceLineItem({
    required this.type,
    required this.description,
    required this.quantity,
    required this.unitPence,
    required this.totalPence,
    this.timesheetId,
    this.shiftId,
  });

  final String type;
  final String description;
  final double quantity;
  final int unitPence;
  final int totalPence;
  final String? timesheetId;
  final String? shiftId;

  String get totalFormatted => '£${(totalPence / 100.0).toStringAsFixed(2)}';

  factory InvoiceLineItem.fromJson(Map<String, dynamic> json) => InvoiceLineItem(
        type: json['type'] as String? ?? 'staffing',
        description: json['description'] as String? ?? '',
        quantity: (json['quantity'] as num?)?.toDouble() ?? 1.0,
        unitPence: (json['unitPence'] as num?)?.toInt() ?? 0,
        totalPence: (json['totalPence'] as num?)?.toInt() ?? 0,
        timesheetId: json['timesheetId'] as String?,
        shiftId: json['shiftId'] as String?,
      );
}

class Invoice {
  const Invoice({
    required this.id,
    required this.invoiceNumber,
    required this.nurseryId,
    required this.nurseryName,
    this.billingAddress = '',
    this.billingEmail = '',
    this.companyNumber = '',
    required this.issueDate,
    required this.dueDate,
    required this.status,
    required this.type,
    this.lineItems = const [],
    this.subtotalPence = 0,
    this.vatRate = 0.0,
    this.vatPence = 0,
    this.totalPence = 0,
    this.paymentMethod = 'card',
    this.paidAt,
    this.paymentReference = '',
    this.notes = '',
    this.stripeHostedUrl = '',
  });

  final String id;
  final String invoiceNumber;
  final String nurseryId;
  final String nurseryName;
  final String billingAddress;
  final String billingEmail;
  final String companyNumber;
  final DateTime issueDate;
  final DateTime dueDate;
  final String status;
  final String type;
  final List<InvoiceLineItem> lineItems;
  final int subtotalPence;
  final double vatRate;
  final int vatPence;
  final int totalPence;
  final String paymentMethod;
  final DateTime? paidAt;
  final String paymentReference;
  final String notes;

  /// Stripe's hosted invoice page, present once the charge has been mirrored
  /// there. This is the only place a nursery can pay an issued invoice, so the
  /// detail card links straight to it instead of printing standing bank
  /// details that may not even belong to the invoice.
  final String stripeHostedUrl;

  bool get canPayByCard => !isPaid && stripeHostedUrl.isNotEmpty;

  bool get isPaid => status == 'paid';
  bool get isIssued => status == 'issued';
  bool get isOverdue => status == 'overdue' || (!isPaid && DateTime.now().isAfter(dueDate));

  String get subtotalFormatted => '£${(subtotalPence / 100.0).toStringAsFixed(2)}';
  String get vatFormatted => '£${(vatPence / 100.0).toStringAsFixed(2)}';
  String get totalFormatted => '£${(totalPence / 100.0).toStringAsFixed(2)}';

  /// Firestore stores dates as [Timestamp] (Go `time.Time`) and keeps the id
  /// only in the document name (`firestore:"-"` on the Go struct), so snapshot
  /// data is normalized here before reusing the JSON parser.
  factory Invoice.fromFirestore(Map<String, dynamic> data, String id) {
    final json = <String, dynamic>{...data, 'id': id};
    json['lineItems'] = ((data['lineItems'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    return Invoice.fromJson(json);
  }

  factory Invoice.fromJson(Map<String, dynamic> json) {
    DateTime parseDate(dynamic v) {
      if (v is String) return DateTime.tryParse(v) ?? DateTime.now();
      if (v is Timestamp) return v.toDate();
      if (v is DateTime) return v;
      return DateTime.now();
    }

    DateTime? parseDateOpt(dynamic v) {
      if (v == null) return null;
      if (v is String) return DateTime.tryParse(v);
      if (v is Timestamp) return v.toDate();
      if (v is DateTime) return v;
      return null;
    }

    final rawLines = (json['lineItems'] as List?) ?? const [];
    final items = rawLines
        .cast<Map<String, dynamic>>()
        .map((e) => InvoiceLineItem.fromJson(e))
        .toList();

    return Invoice(
      id: json['id'] as String? ?? '',
      invoiceNumber: json['invoiceNumber'] as String? ?? '',
      nurseryId: json['nurseryId'] as String? ?? '',
      nurseryName: json['nurseryName'] as String? ?? '',
      billingAddress: json['billingAddress'] as String? ?? '',
      billingEmail: json['billingEmail'] as String? ?? '',
      companyNumber: json['companyNumber'] as String? ?? '',
      issueDate: parseDate(json['issueDate']),
      dueDate: parseDate(json['dueDate']),
      status: json['status'] as String? ?? 'issued',
      type: json['type'] as String? ?? 'weekly_staffing',
      lineItems: items,
      subtotalPence: (json['subtotalPence'] as num?)?.toInt() ?? 0,
      vatRate: (json['vatRate'] as num?)?.toDouble() ?? 0.0,
      vatPence: (json['vatPence'] as num?)?.toInt() ?? 0,
      totalPence: (json['totalPence'] as num?)?.toInt() ?? 0,
      paymentMethod: json['paymentMethod'] as String? ?? 'card',
      paidAt: parseDateOpt(json['paidAt']),
      paymentReference: json['paymentReference'] as String? ?? '',
      notes: json['notes'] as String? ?? '',
      stripeHostedUrl: json['stripeHostedUrl'] as String? ?? '',
    );
  }
}
