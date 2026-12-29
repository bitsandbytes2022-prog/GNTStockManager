import 'package:cloud_firestore/cloud_firestore.dart';

import '../utils/quantity.dart';
import 'product_model.dart';
import 'sale_history.dart';

enum PaymentMethod {
  cash,
  upi,
  card,
  credit,
  other,
}

extension PaymentMethodExtension on PaymentMethod {
  String get label {
    switch (this) {
      case PaymentMethod.cash:
        return 'Cash';
      case PaymentMethod.upi:
        return 'UPI';
      case PaymentMethod.card:
        return 'Card';
      case PaymentMethod.credit:
        return 'Credit';
      case PaymentMethod.other:
        return 'Other';
    }
  }

  String get value {
    return toString().split('.').last;
  }

  static PaymentMethod fromString(String value) {
    switch (value.toLowerCase()) {
      case 'cash':
        return PaymentMethod.cash;
      case 'upi':
        return PaymentMethod.upi;
      case 'card':
        return PaymentMethod.card;
      case 'credit':
        return PaymentMethod.credit;
      case 'other':
        return PaymentMethod.other;
      default:
        return PaymentMethod.cash;
    }
  }
}

class SaleItem {
  final String productId;
  final String productName;
  final String productSize;
  double salePrice;
  final double quantity;
  final double total;
  final double purchasePrice;

  /// Legacy: a copy of the product photo that older sales stored on each
  /// line. No longer written — it bloated sales until loading them ran
  /// phones out of memory. Look the photo up from the product instead.
  final String? imageBase64;

  /// True when this line was sold by length (e.g. a pipe cut to a number of
  /// feet) rather than by whole unit. [quantity] holds feet in that case.
  final bool isPerFoot;

  /// Whole stock units (e.g. pipes) this line should deduct from stock.
  /// For ordinary lines this equals [quantity]. For per-foot lines it's the
  /// number of whole pipes consumed (feet / feet-per-pipe, rounded up),
  /// computed at sale-creation time since [Product] isn't available later.
  /// Null on older records — see [effectiveStockUnits].
  final double? stockUnits;

  /// Set only when this line was brought in from a different sale via
  /// "Merge sales" — the date that sale was originally made on. Null means
  /// this line has always belonged to the sale it's on, so it takes the
  /// parent [Sale.createdAt] as its date. Lets a merged sale still show
  /// which items were bought when.
  final DateTime? addedOn;

  /// The per-unit rate before a cart discount was spread over this line
  /// (see RecordSaleScreen's discount field). [salePrice] is always the
  /// rate actually charged — and so the rate returns are refunded at —
  /// while this is kept only so bills can print both. Null when the line
  /// wasn't discounted.
  final double? originalPrice;

  /// Shade a tinted paint bucket was mixed to (see Product.isTintable).
  /// [productName] already carries it, as "Bucket (CODE)", so bills and
  /// history show it; it's kept here too so editing the sale can reload it.
  final String? colorCode;

  /// Per-unit tinting charge included in [salePrice] (the rest is the
  /// bucket's own price). Null when the line wasn't tinted.
  final double? tintPrice;

  /// What [tintPrice] cost the shop — [tintUnits] at the Tint product's
  /// purchase price — included in [purchasePrice].
  final double? tintCost;

  /// Units of the shop's Tint product ([tintProductId]) mixed into each
  /// bucket. Taken off the Tint product's stock along with the bucket.
  /// Null on lines tinted before tint was counted in units.
  final double? tintUnits;
  final String? tintProductId;

  SaleItem({
    required this.productId,
    required this.productName,
    required this.productSize,
    required this.purchasePrice,
    required this.salePrice,
    required this.quantity,
    this.imageBase64,
    this.isPerFoot = false,
    this.stockUnits,
    this.addedOn,
    this.originalPrice,
    this.colorCode,
    this.tintPrice,
    this.tintCost,
    this.tintUnits,
    this.tintProductId,
  }) : total = salePrice * quantity;

  /// [name] with a tinted line's colour code appended: "Bucket (CODE)".
  static String nameWithColorCode(String name, String? colorCode) =>
      colorCode == null || colorCode.isEmpty ? name : '$name ($colorCode)';

  /// Quantity as shown on bills and sale history: "4.6 kg", "12 ft", "3".
  String get qtyLabel =>
      Product.formatQtyWithUnit(quantity, productSize, perFoot: isPerFoot);

  /// Whether this line was sold below its [originalPrice].
  bool get isDiscounted =>
      originalPrice != null && originalPrice! - salePrice >= 0.005;

  /// Stock units to apply for this line. Falls back to [quantity] for
  /// ordinary lines and 0 for per-foot lines saved before [stockUnits]
  /// existed, matching how those older records already behaved (per-foot
  /// sales never touched stock until stockUnits was introduced).
  double get effectiveStockUnits => stockUnits ?? (isPerFoot ? 0 : quantity);

  /// A loose line whose stock is counted in whole units (pipes cut by the
  /// foot), as opposed to KG packs sold loose, whose stock goes down by
  /// fractions of a pack.
  bool get isWholeUnitLoose => isPerFoot && !Product.isWeightSize(productSize);

  /// Tint units this line takes from the Tint product: per bucket, times
  /// the buckets sold. 0 when untinted.
  double get tintStockUnits =>
      tintProductId == null ? 0 : roundQty((tintUnits ?? 0) * quantity);

  Map<String, dynamic> toMap() => {
    'productId': productId,
    'productName': productName,
    'productSize': productSize,
    'salePrice': salePrice,
    'purchasePrice': purchasePrice,
    'quantity': storeQty(quantity),
    'total': total,
    if (imageBase64 != null) 'imageBase64': imageBase64,
    'isPerFoot': isPerFoot,
    'stockUnits': stockUnits == null ? null : storeQty(stockUnits!),
    'addedOn': addedOn != null ? Timestamp.fromDate(addedOn!) : null,
    if (originalPrice != null) 'originalPrice': originalPrice,
    if (colorCode != null) 'colorCode': colorCode,
    if (tintPrice != null) 'tintPrice': tintPrice,
    if (tintCost != null) 'tintCost': tintCost,
    if (tintUnits != null) 'tintUnits': storeQty(tintUnits!),
    if (tintProductId != null) 'tintProductId': tintProductId,
  };

  factory SaleItem.fromMap(Map<String, dynamic> map) {
    return SaleItem(
      productId: map['productId'] ?? '',
      productName: map['productName'] ?? '',
      productSize: map['productSize'] ?? '',
      purchasePrice: (map['purchasePrice'] ?? 0).toDouble(),
      salePrice: (map['salePrice'] ?? 0).toDouble(),
      quantity: readQty(map['quantity']),
      imageBase64: map['imageBase64'],
      isPerFoot: map['isPerFoot'] == true,
      stockUnits: (map['stockUnits'] as num?)?.toDouble(),
      addedOn: (map['addedOn'] as Timestamp?)?.toDate(),
      originalPrice: (map['originalPrice'] as num?)?.toDouble(),
      colorCode: map['colorCode'] as String?,
      tintPrice: (map['tintPrice'] as num?)?.toDouble(),
      tintCost: (map['tintCost'] as num?)?.toDouble(),
      tintUnits: (map['tintUnits'] as num?)?.toDouble(),
      tintProductId: map['tintProductId'] as String?,
    );
  }

  /// The date this line should be shown/grouped under: the sale it was
  /// merged in from, or [sale]'s own date if it was never merged.
  DateTime effectiveDate(Sale sale) => addedOn ?? sale.createdAt;

  // Added copyWith for SaleItem
  SaleItem copyWith({
    String? productId,
    String? productName,
    String? productSize,
    double? salePrice,
    double? quantity,
    double? purchasePrice,
    String? imageBase64,
    bool? isPerFoot,
    double? stockUnits,
    DateTime? addedOn,
    double? originalPrice,
  }) {
    return SaleItem(
      colorCode: colorCode,
      tintPrice: tintPrice,
      tintCost: tintCost,
      tintUnits: tintUnits,
      tintProductId: tintProductId,
      productId: productId ?? this.productId,
      productName: productName ?? this.productName,
      productSize: productSize ?? this.productSize,
      purchasePrice: purchasePrice ?? this.purchasePrice,
      salePrice: salePrice ?? this.salePrice,
      quantity: quantity ?? this.quantity,
      imageBase64: imageBase64 ?? this.imageBase64,
      isPerFoot: isPerFoot ?? this.isPerFoot,
      stockUnits: stockUnits ?? this.stockUnits,
      addedOn: addedOn ?? this.addedOn,
      originalPrice: originalPrice ?? this.originalPrice,
    );
  }
}

/// A single payment received against a sale, used to build up [Sale.amountPaid]
/// over time for credit sales that are settled in installments.
class Payment {
  final double amount;
  final DateTime date;
  final String? note;

  /// Set when this payment is part of a lump-sum ledger payment that was
  /// spread across the party's unpaid bills (the ledger shows that payment
  /// once, as its own entry, rather than per bill).
  final String? ledgerEntryId;

  Payment({required this.amount, DateTime? date, this.note, this.ledgerEntryId})
      : date = date ?? DateTime.now();

  Map<String, dynamic> toMap() => {
    'amount': amount,
    'date': Timestamp.fromDate(date),
    'note': note,
    if (ledgerEntryId != null) 'ledgerEntryId': ledgerEntryId,
  };

  factory Payment.fromMap(Map<String, dynamic> map) {
    return Payment(
      amount: (map['amount'] ?? 0).toDouble(),
      date: (map['date'] as Timestamp?)?.toDate() ?? DateTime.now(),
      note: map['note'],
      ledgerEntryId: map['ledgerEntryId'],
    );
  }
}

class Sale {
  final String id;
  final int invoiceNumber;
  final List<SaleItem> items;
  final double totalAmount;
  final DateTime createdAt;
  final String? notes;
  final PaymentMethod paymentMethod;

  /// A mock (test) sale: stock is NOT deducted and it is kept out of all
  /// revenue/profit analytics. Used to check profit on a hypothetical sale.
  final bool isMock;

  /// Sold to a shopkeeper at wholesale rates (each product's wholesale
  /// price instead of its retail sale price).
  final bool isWholesale;

  /// The shopkeeper (ledger party) this sale was made to, if any — the sale
  /// then appears in that party's ledger.
  final String? partyId;

  // Optional buyer details, recorded for future reference on the bill.
  final String? buyerName;
  final String? buyerPhone;
  final String? buyerAddress;

  /// How much of [totalAmount] has actually been received so far. Defaults
  /// to the full amount for every payment method except Credit, where it
  /// defaults to 0 (nothing received yet) unless an initial amount is given.
  final double amountPaid;

  /// History of payments recorded against this sale (used for Credit sales
  /// settled across multiple visits).
  final List<Payment> payments;

  /// The flat discount (₹) entered for this sale, already spread over its
  /// items as lower rates (see [SaleItem.originalPrice]) — kept so editing
  /// the sale can re-spread exactly the same amount. Null when none.
  final double? discountAmount;

  /// The plumber/painter who brought this sale, if any (see [Referrer]).
  /// [referrerName] is a copy of their name so the sale still reads right
  /// without loading the referrer.
  final String? referrerId;
  final String? referrerName;

  /// Cash incentive handed to the referrer on the spot for this sale. Kept
  /// for their business report only — it isn't taken out of the shop's
  /// revenue/profit counters. Null when none was paid.
  final double? referrerIncentive;

  /// Changes made after the bill was saved, oldest first (see
  /// [SaleHistoryEntry]). Read-only here: [toFirestore] never writes it, so
  /// saving a sale can't wipe it; entries are appended by SalesService.
  final List<SaleHistoryEntry> history;

  Sale({
    required this.id,
    required this.invoiceNumber,
    required this.items,
    required this.totalAmount,
    DateTime? createdAt,
    this.notes,
    this.paymentMethod = PaymentMethod.cash,
    this.isMock = false,
    this.isWholesale = false,
    this.partyId,
    this.buyerName,
    this.buyerPhone,
    this.buyerAddress,
    double? amountPaid,
    List<Payment>? payments,
    this.discountAmount,
    this.referrerId,
    this.referrerName,
    this.referrerIncentive,
    this.history = const [],
  })  : createdAt = createdAt ?? DateTime.now(),
        amountPaid =
            amountPaid ?? (paymentMethod == PaymentMethod.credit ? 0 : totalAmount),
        payments = payments ?? const [];

  double get amountDue => (totalAmount - amountPaid).clamp(0, double.infinity);
  bool get isFullyPaid => amountDue <= 0.001;
  bool get isCredit => paymentMethod == PaymentMethod.credit;

  /// A sale to a shopkeeper: at wholesale rates, or put on a shopkeeper's
  /// ledger. Everything else is a retail sale to an ordinary customer.
  bool get isShopkeeperSale => isWholesale || partyId != null;

  Map<String, dynamic> toFirestore() => {
    'invoiceNumber': invoiceNumber,
    'items': items.map((item) => item.toMap()).toList(),
    'totalAmount': totalAmount,
    'createdAt': Timestamp.fromDate(createdAt),
    'notes': notes,
    'paymentMethod': paymentMethod.value,
    'isMock': isMock,
    'isWholesale': isWholesale,
    'partyId': partyId,
    'buyerName': buyerName,
    'buyerPhone': buyerPhone,
    'buyerAddress': buyerAddress,
    'amountPaid': amountPaid,
    'payments': payments.map((p) => p.toMap()).toList(),
    if (discountAmount != null) 'discountAmount': discountAmount,
    'referrerId': referrerId,
    'referrerName': referrerName,
    'referrerIncentive': referrerIncentive,
  };

  factory Sale.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    final totalAmount = (data['totalAmount'] ?? 0).toDouble();
    return Sale(
      id: doc.id,
      invoiceNumber: data['invoiceNumber']??0,
      items: (data['items'] as List?)
          ?.map((item) => SaleItem.fromMap(item as Map<String, dynamic>))
          .toList() ??
          [],
      totalAmount: totalAmount,
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      notes: data['notes'],
      paymentMethod: data['paymentMethod'] != null
          ? PaymentMethodExtension.fromString(data['paymentMethod'])
          : PaymentMethod.cash,
      isMock: data['isMock'] == true,
      isWholesale: data['isWholesale'] == true,
      partyId: data['partyId'],
      buyerName: data['buyerName'],
      buyerPhone: data['buyerPhone'],
      buyerAddress: data['buyerAddress'],
      // Older records predate amountPaid — they were always paid in full.
      amountPaid: data['amountPaid'] != null
          ? (data['amountPaid'] as num).toDouble()
          : totalAmount,
      payments: (data['payments'] as List?)
          ?.map((p) => Payment.fromMap(p as Map<String, dynamic>))
          .toList() ??
          const [],
      discountAmount: (data['discountAmount'] as num?)?.toDouble(),
      referrerId: data['referrerId'],
      referrerName: data['referrerName'],
      referrerIncentive: (data['referrerIncentive'] as num?)?.toDouble(),
      history: [
        for (final h in (data['history'] as List?) ?? const [])
          if (h is Map) SaleHistoryEntry.fromMap(Map<String, dynamic>.from(h)),
      ]..sort((a, b) => a.at.compareTo(b.at)),
    );
  }

  // Added copyWith method for Sale
  Sale copyWith({
    String? id,
    int? invoiceNumber,
    List<SaleItem>? items,
    double? totalAmount,
    DateTime? createdAt,
    String? notes,
    PaymentMethod? paymentMethod,
    bool? isMock,
    bool? isWholesale,
    String? partyId,
    String? buyerName,
    String? buyerPhone,
    String? buyerAddress,
    double? amountPaid,
    List<Payment>? payments,
    double? discountAmount,
    String? referrerId,
    String? referrerName,
    double? referrerIncentive,
  }) {
    return Sale(
      id: id ?? this.id,
      invoiceNumber: invoiceNumber ?? this.invoiceNumber,
      items: items ?? this.items,
      totalAmount: totalAmount ?? this.totalAmount,
      createdAt: createdAt ?? this.createdAt,
      notes: notes ?? this.notes,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      isMock: isMock ?? this.isMock,
      isWholesale: isWholesale ?? this.isWholesale,
      partyId: partyId ?? this.partyId,
      buyerName: buyerName ?? this.buyerName,
      buyerPhone: buyerPhone ?? this.buyerPhone,
      buyerAddress: buyerAddress ?? this.buyerAddress,
      amountPaid: amountPaid ?? this.amountPaid,
      payments: payments ?? this.payments,
      discountAmount: discountAmount ?? this.discountAmount,
      referrerId: referrerId ?? this.referrerId,
      referrerName: referrerName ?? this.referrerName,
      referrerIncentive: referrerIncentive ?? this.referrerIncentive,
      history: history,
    );
  }
}

// Add this extension to your sale_model.dart file

extension SaleItemExtension on SaleItem {
  /// Create a copy of this SaleItem with some fields replaced
  SaleItem copyWith({
    String? productId,
    String? productName,
    String? productSize,
    double? quantity,
    double? salePrice,
    double? purchasePrice,
    String? imageBase64,
  }) {
    return SaleItem(
      productId: productId ?? this.productId,
      productName: productName ?? this.productName,
      productSize: productSize ?? this.productSize,
      quantity: quantity ?? this.quantity,
      salePrice: salePrice ?? this.salePrice,
      purchasePrice: purchasePrice ?? this.purchasePrice,
      imageBase64: imageBase64 ?? this.imageBase64,
    );
  }
}