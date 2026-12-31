import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/credit_note_model.dart';

/// Scheme bills waiting for (or done with) a company credit note. Kept in
/// one document, `settings/credit_notes`, field `items` keyed by id, so it
/// needs no new database rules.
class CreditNoteService {
  CreditNoteService._();
  static final CreditNoteService _instance = CreditNoteService._();
  factory CreditNoteService() => _instance;

  final DocumentReference<Map<String, dynamic>> _doc =
      FirebaseFirestore.instance.collection('settings').doc('credit_notes');

  /// Every scheme, live, newest bill first.
  ///
  /// Each call is its own listener (Firestore shares the connection) and
  /// starts with the current data, so a screen opened while another is
  /// already listening still gets it at once.
  Stream<List<CreditNoteScheme>> watch() => _doc
      .snapshots()
      .map((snap) {
        final items = (snap.data()?['items'] as Map?) ?? const {};
        return [
          for (final e in items.entries)
            if (e.value is Map)
              CreditNoteScheme.fromMap(
                  e.key as String, Map<String, dynamic>.from(e.value as Map)),
        ]..sort((a, b) => b.billDate.compareTo(a.billDate));
      });

  String newId() => _doc.collection('_').doc().id;

  /// Adds or replaces [scheme] whole.
  Future<void> save(CreditNoteScheme scheme) => _doc.set({
        'items': {scheme.id: scheme.toMap()},
      }, SetOptions(mergeFields: [FieldPath(['items', scheme.id])]));

  Future<void> delete(String id) =>
      _doc.update({FieldPath(['items', id]): FieldValue.delete()});
}
