import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/intl.dart';

import '../utils/quantity.dart';

/// One item bought on a scheme bill.
class CreditNoteItem {
  /// Product in the app, if it was picked from the list (empty for an item
  /// typed by hand).
  final String productId;
  final String name;
  final String size;
  final double quantity;

  /// Rate per unit printed on the bill.
  final double billRate;

  /// What one unit really costs once the credit note comes, as the TSO told
  /// it. Null when only a total credit note amount was given.
  final double? netRate;

  const CreditNoteItem({
    this.productId = '',
    required this.name,
    this.size = '',
    required this.quantity,
    required this.billRate,
    this.netRate,
  });

  double get billTotal => billRate * quantity;

  /// Credit note earned on this line from its net rate (0 without one).
  double get credit =>
      netRate == null ? 0 : ((billRate - netRate!) * quantity).clamp(0, 1e12);

  String get label => size.isEmpty ? name : '$name · $size';

  Map<String, dynamic> toMap() => {
        if (productId.isNotEmpty) 'productId': productId,
        'name': name,
        if (size.isNotEmpty) 'size': size,
        'quantity': storeQty(quantity),
        'billRate': billRate,
        if (netRate != null) 'netRate': netRate,
      };

  factory CreditNoteItem.fromMap(Map<String, dynamic> m) => CreditNoteItem(
        productId: (m['productId'] as String?) ?? '',
        name: (m['name'] as String?) ?? '',
        size: (m['size'] as String?) ?? '',
        quantity: readQty(m['quantity']),
        billRate: (m['billRate'] as num?)?.toDouble() ?? 0,
        netRate: (m['netRate'] as num?)?.toDouble(),
      );

  CreditNoteItem copyWith({double? quantity, double? billRate, double? netRate,
      bool clearNet = false}) =>
      CreditNoteItem(
        productId: productId,
        name: name,
        size: size,
        quantity: quantity ?? this.quantity,
        billRate: billRate ?? this.billRate,
        netRate: clearNet ? null : (netRate ?? this.netRate),
      );
}

/// Where a scheme's credit note stands.
enum CreditNoteStatus { pending, overdue, dueSoon, received, cancelled }

/// A purchase bill bought on a company scheme (told by the TSO), whose
/// credit note is to come to the shop's account later.
class CreditNoteScheme {
  final String id;
  final String company;
  final String supplier;
  final String tsoName;
  final String tsoPhone;

  /// The scheme as the TSO described it.
  final String schemeName;
  final String billNumber;
  final DateTime billDate;
  final double billAmount;
  final List<CreditNoteItem> items;

  /// Credit note promised for this bill.
  final double creditAmount;

  /// When the TSO said it will be credited. Null if not told yet.
  final DateTime? expectedDate;
  final String notes;

  /// Set once the credit note has come.
  final DateTime? receivedDate;
  final double? receivedAmount;
  final String creditNoteNumber;

  final bool cancelled;
  final DateTime createdAt;

  const CreditNoteScheme({
    required this.id,
    this.company = '',
    this.supplier = '',
    this.tsoName = '',
    this.tsoPhone = '',
    this.schemeName = '',
    this.billNumber = '',
    required this.billDate,
    required this.billAmount,
    this.items = const [],
    required this.creditAmount,
    this.expectedDate,
    this.notes = '',
    this.receivedDate,
    this.receivedAmount,
    this.creditNoteNumber = '',
    this.cancelled = false,
    required this.createdAt,
  });

  bool get isReceived => receivedDate != null;

  /// Days from today to [expectedDate] (negative once it has passed).
  int? get daysLeft {
    if (expectedDate == null) return null;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final due = DateTime(
        expectedDate!.year, expectedDate!.month, expectedDate!.day);
    return due.difference(today).inDays;
  }

  CreditNoteStatus get status {
    if (cancelled) return CreditNoteStatus.cancelled;
    if (isReceived) return CreditNoteStatus.received;
    final d = daysLeft;
    if (d != null && d < 0) return CreditNoteStatus.overdue;
    if (d != null && d <= 7) return CreditNoteStatus.dueSoon;
    return CreditNoteStatus.pending;
  }

  /// Still waiting for it (pending, due soon or overdue).
  bool get isOpen => !cancelled && !isReceived;

  /// How much less came than was promised (0 if none, or not received).
  double get shortfall => isReceived
      ? (creditAmount - (receivedAmount ?? 0)).clamp(0, 1e12).toDouble()
      : 0;

  /// What the whole bill really costs after the credit note.
  double get netAmount => billAmount - creditAmount;

  /// Credit note as a share of the bill, in %.
  double get creditPercent =>
      billAmount > 0 ? creditAmount / billAmount * 100 : 0;

  /// Effective cost per unit of [item] after the credit note: its own net
  /// rate if the TSO gave one, otherwise the bill rate less the credit note
  /// shared over the bill in proportion.
  double effectiveRate(CreditNoteItem item) {
    if (item.netRate != null) return item.netRate!;
    final withoutNet = items.where((i) => i.netRate == null);
    final base = withoutNet.fold<double>(0, (s, i) => s + i.billTotal);
    final perLineCredit = items.fold<double>(0, (s, i) => s + i.credit);
    final rest = (creditAmount - perLineCredit).clamp(0, 1e12);
    if (base <= 0) return item.billRate;
    return item.billRate * (1 - rest / base);
  }

  Map<String, dynamic> toMap() => {
        'company': company,
        'supplier': supplier,
        'tsoName': tsoName,
        'tsoPhone': tsoPhone,
        'schemeName': schemeName,
        'billNumber': billNumber,
        'billDate': Timestamp.fromDate(billDate),
        'billAmount': billAmount,
        'items': items.map((i) => i.toMap()).toList(),
        'creditAmount': creditAmount,
        'expectedDate':
            expectedDate == null ? null : Timestamp.fromDate(expectedDate!),
        'notes': notes,
        'receivedDate':
            receivedDate == null ? null : Timestamp.fromDate(receivedDate!),
        'receivedAmount': receivedAmount,
        'creditNoteNumber': creditNoteNumber,
        'cancelled': cancelled,
        'createdAt': Timestamp.fromDate(createdAt),
      };

  factory CreditNoteScheme.fromMap(String id, Map<String, dynamic> m) {
    DateTime? date(dynamic v) => v is Timestamp ? v.toDate() : null;
    return CreditNoteScheme(
      id: id,
      company: (m['company'] as String?) ?? '',
      supplier: (m['supplier'] as String?) ?? '',
      tsoName: (m['tsoName'] as String?) ?? '',
      tsoPhone: (m['tsoPhone'] as String?) ?? '',
      schemeName: (m['schemeName'] as String?) ?? '',
      billNumber: (m['billNumber'] as String?) ?? '',
      billDate: date(m['billDate']) ?? DateTime.now(),
      billAmount: (m['billAmount'] as num?)?.toDouble() ?? 0,
      items: [
        for (final i in (m['items'] as List?) ?? const [])
          if (i is Map) CreditNoteItem.fromMap(Map<String, dynamic>.from(i)),
      ],
      creditAmount: (m['creditAmount'] as num?)?.toDouble() ?? 0,
      expectedDate: date(m['expectedDate']),
      notes: (m['notes'] as String?) ?? '',
      receivedDate: date(m['receivedDate']),
      receivedAmount: (m['receivedAmount'] as num?)?.toDouble(),
      creditNoteNumber: (m['creditNoteNumber'] as String?) ?? '',
      cancelled: m['cancelled'] == true,
      createdAt: date(m['createdAt']) ?? DateTime.now(),
    );
  }

  CreditNoteScheme markReceived(
          {required double amount, required DateTime date, String number = ''}) =>
      _copy(receivedAmount: amount, receivedDate: date, number: number);

  CreditNoteScheme markPending() => _copy(clearReceived: true);

  CreditNoteScheme setCancelled(bool value) => _copy(cancelled: value);

  CreditNoteScheme _copy({
    double? receivedAmount,
    DateTime? receivedDate,
    String? number,
    bool clearReceived = false,
    bool? cancelled,
  }) =>
      CreditNoteScheme(
        id: id,
        company: company,
        supplier: supplier,
        tsoName: tsoName,
        tsoPhone: tsoPhone,
        schemeName: schemeName,
        billNumber: billNumber,
        billDate: billDate,
        billAmount: billAmount,
        items: items,
        creditAmount: creditAmount,
        expectedDate: expectedDate,
        notes: notes,
        receivedDate:
            clearReceived ? null : (receivedDate ?? this.receivedDate),
        receivedAmount:
            clearReceived ? null : (receivedAmount ?? this.receivedAmount),
        creditNoteNumber:
            clearReceived ? '' : (number ?? creditNoteNumber),
        cancelled: cancelled ?? this.cancelled,
        createdAt: createdAt,
      );
}

/// ₹ amount the Indian way, without paise when whole.
String cnMoney(double v) {
  final whole = (v - v.roundToDouble()).abs() < 0.005;
  return '₹${NumberFormat(whole ? '#,##,##0' : '#,##,##0.00', 'en_IN').format(v)}';
}

/// Follow-up message to send the TSO about a credit note.
String creditNoteFollowUpMessage(CreditNoteScheme s) {
  final df = DateFormat('d MMM yyyy');
  final b = StringBuffer();
  b.writeln('Namaste${s.tsoName.isNotEmpty ? ' ${s.tsoName}' : ''} ji,');
  b.writeln();
  b.writeln('Credit note pending for this bill:');
  if (s.company.isNotEmpty) b.writeln('Company: ${s.company}');
  if (s.schemeName.isNotEmpty) b.writeln('Scheme: ${s.schemeName}');
  if (s.supplier.isNotEmpty) b.writeln('Distributor: ${s.supplier}');
  b.writeln('Bill: ${s.billNumber.isNotEmpty ? '#${s.billNumber} · ' : ''}'
      '${df.format(s.billDate)} · ${cnMoney(s.billAmount)}');
  for (final i in s.items) {
    b.writeln('- ${i.label} × ${formatQty(i.quantity)}');
  }
  b.writeln('Credit note: ${cnMoney(s.creditAmount)}');
  if (s.expectedDate != null) {
    b.writeln('Promised by: ${df.format(s.expectedDate!)}');
  }
  b.writeln();
  b.writeln('Please confirm when it will be credited.');
  return b.toString().trim();
}
