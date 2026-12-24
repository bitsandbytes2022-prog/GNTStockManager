import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/intl.dart';

/// The end-of-day count of the cash counter, one per day (doc id
/// yyyy-MM-dd in `cash_counts`).
class CashCount {
  /// yyyy-MM-dd.
  final String date;

  /// Cash in the drawer when the day started (last count's [leftInDrawer]).
  final double opening;

  /// Net cash in from the day's sales, collections, incentives and refunds
  /// (the Day summary's figure).
  final double cashIn;

  /// Cash paid out of the counter for expenses.
  final double paidOut;
  final String? paidOutNote;

  /// Notes counted: face value ("500") → how many.
  final Map<String, int> notes;

  /// Coins and anything not counted by note.
  final double loose;

  final double counted;

  /// What should be in the drawer: [opening] + [cashIn] − [paidOut].
  final double expected;

  /// Kept in the drawer for tomorrow; the rest was taken out.
  final double leftInDrawer;
  final String? note;
  final DateTime savedAt;

  const CashCount({
    required this.date,
    required this.opening,
    required this.cashIn,
    required this.paidOut,
    this.paidOutNote,
    required this.notes,
    required this.loose,
    required this.counted,
    required this.expected,
    required this.leftInDrawer,
    this.note,
    required this.savedAt,
  });

  /// Counted minus expected: below 0 is short, above 0 is extra.
  double get difference => counted - expected;
  double get takenOut => counted - leftInDrawer;

  static String keyOf(DateTime day) => DateFormat('yyyy-MM-dd').format(day);

  Map<String, dynamic> toMap() => {
        'date': date,
        'opening': opening,
        'cashIn': cashIn,
        'paidOut': paidOut,
        'paidOutNote': paidOutNote,
        'notes': notes,
        'loose': loose,
        'counted': counted,
        'expected': expected,
        'difference': difference,
        'leftInDrawer': leftInDrawer,
        'note': note,
        'savedAt': Timestamp.fromDate(savedAt),
      };

  factory CashCount.fromMap(Map<String, dynamic> m) {
    double d(String k) => (m[k] as num?)?.toDouble() ?? 0;
    return CashCount(
      date: m['date'] as String? ?? '',
      opening: d('opening'),
      cashIn: d('cashIn'),
      paidOut: d('paidOut'),
      paidOutNote: m['paidOutNote'] as String?,
      notes: {
        for (final e in ((m['notes'] as Map?) ?? const {}).entries)
          '${e.key}': (e.value as num?)?.toInt() ?? 0,
      },
      loose: d('loose'),
      counted: d('counted'),
      expected: d('expected'),
      leftInDrawer: d('leftInDrawer'),
      note: m['note'] as String?,
      savedAt: (m['savedAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

class CashCountService {
  CashCountService._internal();
  static final CashCountService _instance = CashCountService._internal();
  factory CashCountService() => _instance;

  CollectionReference<Map<String, dynamic>> get _counts =>
      FirebaseFirestore.instance.collection('cash_counts');

  Future<CashCount?> get(DateTime day) async {
    final snap = await _counts.doc(CashCount.keyOf(day)).get();
    final data = snap.data();
    return data == null ? null : CashCount.fromMap(data);
  }

  /// The latest count before [day] — its left-in-drawer is [day]'s opening.
  Future<CashCount?> lastBefore(DateTime day) async {
    final snap = await _counts
        .where('date', isLessThan: CashCount.keyOf(day))
        .orderBy('date', descending: true)
        .limit(1)
        .get();
    return snap.docs.isEmpty ? null : CashCount.fromMap(snap.docs.first.data());
  }

  Future<void> save(CashCount count) =>
      _counts.doc(count.date).set(count.toMap());

  Future<void> delete(String date) => _counts.doc(date).delete();

  Future<List<CashCount>> recent({int limit = 60}) async {
    final snap =
        await _counts.orderBy('date', descending: true).limit(limit).get();
    return [for (final d in snap.docs) CashCount.fromMap(d.data())];
  }
}
