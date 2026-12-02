import 'package:cloud_firestore/cloud_firestore.dart';

import 'sale_model.dart';

/// A saved price estimate (quotation). Never touches stock, sales or
/// reports; it can be reprinted, or turned into a real sale when the
/// customer buys.
class Estimate {
  final String id;

  /// Shown as "E-12" — its own series, apart from invoice numbers.
  final int number;
  final DateTime createdAt;

  /// The lines as quoted. Prices are what was quoted (after any discount,
  /// with [SaleItem.originalPrice] holding the rate before it).
  final List<SaleItem> items;
  final double totalAmount;
  final double? discountAmount;
  final bool isWholesale;
  final String? partyId;
  final String? buyerName;
  final String? buyerPhone;
  final String? buyerAddress;
  final String? notes;

  /// When it was turned into a sale; null while still open.
  final DateTime? convertedAt;

  const Estimate({
    required this.id,
    required this.number,
    required this.createdAt,
    required this.items,
    required this.totalAmount,
    this.discountAmount,
    this.isWholesale = false,
    this.partyId,
    this.buyerName,
    this.buyerPhone,
    this.buyerAddress,
    this.notes,
    this.convertedAt,
  });

  String get label => 'E-$number';

  bool get isConverted => convertedAt != null;

  Map<String, dynamic> toFirestore() => {
        'number': number,
        'createdAt': Timestamp.fromDate(createdAt),
        'items': [for (final i in items) i.toMap()],
        'totalAmount': totalAmount,
        'discountAmount': discountAmount,
        'isWholesale': isWholesale,
        'partyId': partyId,
        'buyerName': buyerName,
        'buyerPhone': buyerPhone,
        'buyerAddress': buyerAddress,
        'notes': notes,
        'convertedAt':
            convertedAt == null ? null : Timestamp.fromDate(convertedAt!),
      };

  factory Estimate.fromFirestore(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    DateTime? date(dynamic v) => v is Timestamp ? v.toDate() : null;
    return Estimate(
      id: doc.id,
      number: (d['number'] as num?)?.toInt() ?? 0,
      createdAt: date(d['createdAt']) ?? DateTime.now(),
      items: [
        for (final i in (d['items'] as List?) ?? const [])
          SaleItem.fromMap(Map<String, dynamic>.from(i as Map)),
      ],
      totalAmount: (d['totalAmount'] as num?)?.toDouble() ?? 0,
      discountAmount: (d['discountAmount'] as num?)?.toDouble(),
      isWholesale: d['isWholesale'] == true,
      partyId: d['partyId'] as String?,
      buyerName: d['buyerName'] as String?,
      buyerPhone: d['buyerPhone'] as String?,
      buyerAddress: d['buyerAddress'] as String?,
      notes: d['notes'] as String?,
      convertedAt: date(d['convertedAt']),
    );
  }
}
