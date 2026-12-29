import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/intl.dart';

import 'sale_model.dart';

/// One change made to a bill after it was saved: an edit, a payment, a
/// return, a split or a merge. Stored on the sale itself (field `history`)
/// as plain text lines, so it reads the same however the app changes.
class SaleHistoryEntry {
  final DateTime at;

  /// edit, payment, payment_removed, return, split, merge.
  final String type;

  /// One-line headline, e.g. "Edited" or "Payment ₹500".
  final String summary;

  /// What changed, one line each: "Elbow 1": qty 10 → 12".
  final List<String> changes;

  const SaleHistoryEntry({
    required this.at,
    required this.type,
    required this.summary,
    this.changes = const [],
  });

  Map<String, dynamic> toMap() => {
        'at': Timestamp.fromDate(at),
        'type': type,
        'summary': summary,
        'changes': changes,
      };

  factory SaleHistoryEntry.fromMap(Map<String, dynamic> m) => SaleHistoryEntry(
        at: m['at'] is Timestamp
            ? (m['at'] as Timestamp).toDate()
            : DateTime.fromMillisecondsSinceEpoch(0),
        type: (m['type'] as String?) ?? 'edit',
        summary: (m['summary'] as String?) ?? '',
        changes: [
          for (final c in (m['changes'] as List?) ?? const []) c.toString(),
        ],
      );

  /// A new entry stamped now, as a Firestore map ready for arrayUnion.
  static Map<String, dynamic> now(String type, String summary,
          [List<String> changes = const []]) =>
      SaleHistoryEntry(
        at: DateTime.now(),
        type: type,
        summary: summary,
        changes: changes,
      ).toMap();
}

/// "₹1,240" / "₹12.50".
String historyMoney(double v) {
  final whole = (v - v.roundToDouble()).abs() < 0.005;
  return '₹${NumberFormat(whole ? '#,##,##0' : '#,##,##0.00', 'en_IN').format(v)}';
}

/// "Elbow 1"" — name with size, as on the bill.
String historyItemName(SaleItem item) {
  final size = item.productSize.trim();
  return size.isEmpty || size == 'Custom Item'
      ? item.productName
      : '${item.productName} $size';
}

String _fmtQty(double q) =>
    q == q.roundToDouble() ? q.toStringAsFixed(0) : q.toStringAsFixed(2);

/// The changes between [before] and [after], one readable line each.
/// Empty when nothing a person would care about changed.
List<String> describeSaleChanges(Sale before, Sale after) {
  final lines = <String>[];

  // Items, grouped by product (and loose / colour), so a re-ordered cart
  // or a line split into two isn't reported as a change.
  String keyOf(SaleItem i) =>
      '${i.productId}|${i.isPerFoot}|${i.colorCode ?? ''}';
  Map<String, List<SaleItem>> group(List<SaleItem> items) {
    final m = <String, List<SaleItem>>{};
    for (final i in items) {
      m.putIfAbsent(keyOf(i), () => []).add(i);
    }
    return m;
  }

  final a = group(before.items);
  final b = group(after.items);
  double qty(List<SaleItem> l) => l.fold(0.0, (s, i) => s + i.quantity);
  List<double> prices(List<SaleItem> l) =>
      (l.map((i) => i.salePrice).toSet().toList()..sort());
  String unitOf(SaleItem i) {
    final label = i.qtyLabel; // "4.6 kg", "12 ft", "3"
    final parts = label.split(' ');
    return parts.length > 1 ? ' ${parts.sublist(1).join(' ')}' : '';
  }

  for (final key in b.keys) {
    final now = b[key]!;
    final was = a[key];
    final name = historyItemName(now.first);
    final unit = unitOf(now.first);
    if (was == null) {
      lines.add('Added $name × ${_fmtQty(qty(now))}$unit '
          '@ ${prices(now).map(historyMoney).join('/')}');
      continue;
    }
    final q0 = qty(was), q1 = qty(now);
    if ((q0 - q1).abs() > 0.0001) {
      lines.add('$name: qty ${_fmtQty(q0)} → ${_fmtQty(q1)}$unit');
    }
    final p0 = prices(was), p1 = prices(now);
    if (p0.length != p1.length ||
        [for (var i = 0; i < p0.length; i++) (p0[i] - p1[i]).abs() > 0.005]
            .any((x) => x)) {
      lines.add('$name: price ${p0.map(historyMoney).join('/')} → '
          '${p1.map(historyMoney).join('/')}');
    }
  }
  for (final key in a.keys) {
    if (b.containsKey(key)) continue;
    final was = a[key]!;
    lines.add('Removed ${historyItemName(was.first)} × '
        '${_fmtQty(qty(was))}${unitOf(was.first)}');
  }

  void field(String label, Object? x, Object? y, [String Function(Object?)? f]) {
    String show(Object? v) {
      if (f != null) return f(v);
      final s = v?.toString().trim() ?? '';
      return s.isEmpty ? '—' : s;
    }

    if (show(x) != show(y)) lines.add('$label: ${show(x)} → ${show(y)}');
  }

  String money(Object? v) =>
      v == null || (v as num) == 0 ? '—' : historyMoney(v.toDouble());

  field('Total', before.totalAmount, after.totalAmount, money);
  field('Discount', before.discountAmount, after.discountAmount, money);
  field('Payment', before.paymentMethod.label, after.paymentMethod.label);
  if (after.isCredit) {
    field('Paid', before.amountPaid, after.amountPaid, money);
  }
  field('Customer', before.buyerName, after.buyerName);
  field('Phone', before.buyerPhone, after.buyerPhone);
  field('Address', before.buyerAddress, after.buyerAddress);
  field('Notes', before.notes, after.notes);
  field('Plumber/painter', before.referrerName, after.referrerName);
  field('Incentive', before.referrerIncentive, after.referrerIncentive, money);
  field('Wholesale', before.isWholesale ? 'Yes' : 'No',
      after.isWholesale ? 'Yes' : 'No');
  field('Mock sale', before.isMock ? 'Yes' : 'No', after.isMock ? 'Yes' : 'No');
  final df = DateFormat('d MMM yyyy, h:mm a');
  if (before.createdAt.difference(after.createdAt).inMinutes.abs() >= 1) {
    lines.add('Date: ${df.format(before.createdAt)} → ${df.format(after.createdAt)}');
  }
  return lines;
}
