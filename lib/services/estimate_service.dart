import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/estimate_model.dart';

/// Saved estimates, in their own `estimates` collection, numbered from a
/// counter of their own (`counters/estimates`) so they never use up
/// invoice numbers.
class EstimateService {
  EstimateService._internal();
  static final EstimateService _instance = EstimateService._internal();
  factory EstimateService() => _instance;

  final FirebaseFirestore _db = FirebaseFirestore.instance;

  CollectionReference<Map<String, dynamic>> get _estimates =>
      _db.collection('estimates');
  DocumentReference<Map<String, dynamic>> get _counter =>
      _db.collection('counters').doc('estimates');

  /// The number the next saved estimate will get, for showing on an
  /// estimate that hasn't been saved yet.
  Future<int> peekNextNumber() async {
    final snap = await _counter.get();
    return (snap.data()?['next'] as num?)?.toInt() ?? 1;
  }

  /// Saves [estimate] (its id and number are ignored) and returns it with
  /// the id and number it was given.
  Future<Estimate> save(Estimate estimate) {
    return _db.runTransaction((tx) async {
      final counter = await tx.get(_counter);
      final number = (counter.data()?['next'] as num?)?.toInt() ?? 1;
      final ref = _estimates.doc();
      final saved = Estimate(
        id: ref.id,
        number: number,
        createdAt: estimate.createdAt,
        items: estimate.items,
        totalAmount: estimate.totalAmount,
        discountAmount: estimate.discountAmount,
        isWholesale: estimate.isWholesale,
        partyId: estimate.partyId,
        buyerName: estimate.buyerName,
        buyerPhone: estimate.buyerPhone,
        buyerAddress: estimate.buyerAddress,
        notes: estimate.notes,
      );
      tx.set(_counter, {'next': number + 1}, SetOptions(merge: true));
      tx.set(ref, saved.toFirestore());
      return saved;
    });
  }

  /// Newest first. Hold on to the stream rather than calling this in build.
  Stream<List<Estimate>> watch({int limit = 300}) => _estimates
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots()
      .map((s) => [for (final d in s.docs) Estimate.fromFirestore(d)]);

  /// Saves changes to an existing estimate, keeping its id, number and
  /// date (and whether it was already sold).
  Future<void> update(Estimate estimate) =>
      _estimates.doc(estimate.id).set(estimate.toFirestore());

  Future<void> markConverted(String id) =>
      _estimates.doc(id).update({'convertedAt': Timestamp.now()});

  Future<void> delete(String id) => _estimates.doc(id).delete();
}
