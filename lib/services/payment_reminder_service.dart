import 'package:cloud_firestore/cloud_firestore.dart';

/// A sale put on the "remind for payment" list.
class PaymentReminder {
  final String saleId;
  final DateTime addedAt;
  final String note;
  final DateTime? lastRemindedAt;
  final int remindCount;

  const PaymentReminder({
    required this.saleId,
    required this.addedAt,
    this.note = '',
    this.lastRemindedAt,
    this.remindCount = 0,
  });

  factory PaymentReminder.fromMap(String saleId, Map<String, dynamic> m) {
    DateTime? date(dynamic v) => v is Timestamp ? v.toDate() : null;
    return PaymentReminder(
      saleId: saleId,
      addedAt: date(m['addedAt']) ?? DateTime.now(),
      note: (m['note'] as String?) ?? '',
      lastRemindedAt: date(m['lastRemindedAt']),
      remindCount: (m['remindCount'] as num?)?.toInt() ?? 0,
    );
  }
}

/// The payment reminder list, kept in one document (`settings/
/// payment_reminders`, field `items`, keyed by sale id). It lives under
/// settings so it needs no new database rules.
class PaymentReminderService {
  PaymentReminderService._();
  static final PaymentReminderService _instance = PaymentReminderService._();
  factory PaymentReminderService() => _instance;

  final DocumentReference<Map<String, dynamic>> _doc = FirebaseFirestore
      .instance
      .collection('settings')
      .doc('payment_reminders');

  /// Sale id → reminder, live.
  ///
  /// Each call is its own listener (Firestore shares the connection) and
  /// starts with the current data, so a screen opened while another is
  /// already listening still gets it at once.
  Stream<Map<String, PaymentReminder>> watch() => _doc
      .snapshots()
      .map((snap) {
        final items = (snap.data()?['items'] as Map?) ?? const {};
        return {
          for (final e in items.entries)
            if (e.value is Map)
              e.key as String: PaymentReminder.fromMap(
                  e.key as String, Map<String, dynamic>.from(e.value as Map)),
        };
      });

  Future<void> add(String saleId, {String note = ''}) => _doc.set({
        'items': {
          saleId: {
            'addedAt': FieldValue.serverTimestamp(),
            'note': note,
            'remindCount': 0,
          },
        },
      }, SetOptions(merge: true));

  Future<void> remove(String saleId) =>
      _doc.update({'items.$saleId': FieldValue.delete()});

  Future<void> setNote(String saleId, String note) =>
      _doc.update({'items.$saleId.note': note});

  Future<void> markReminded(String saleId) => _doc.update({
        'items.$saleId.lastRemindedAt': FieldValue.serverTimestamp(),
        'items.$saleId.remindCount': FieldValue.increment(1),
      });
}
