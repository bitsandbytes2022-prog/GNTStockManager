import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';

import '../models/sale_history.dart';
import '../models/sale_model.dart';
import '../utils/quantity.dart';
import '../utils/sale_split.dart';
import 'invoice_service.dart';

/// Optimized SalesService with Singleton pattern and counter tracking
class SalesService {
  // ==========================================
  // SINGLETON PATTERN
  // ==========================================
  SalesService._internal();
  static final SalesService _instance = SalesService._internal();
  factory SalesService() => _instance;

  final FirebaseFirestore _firestore = FirebaseFirestore.instance;

  static const String _salesCollection = 'sales';
  static const String _productsCollection = 'products';
  static const String _statsCollection = 'stats'; // For aggregated stats
  static const String _returnsCollection = 'returns'; // NEW: For tracking returns

  // ==========================================
  // GLOBAL CACHE
  // ==========================================
  List<Sale>? _cachedSales;
  DateTime? _lastFetchTime;
  static const Duration _cacheValidDuration = Duration(minutes: 10);
  Stream<List<Sale>>? _salesStream;

  // Pagination support
  static const int _pageSize = 50;
  DocumentSnapshot? _lastSaleDocument;
  bool _hasMoreSales = true;

  // ==========================================
  // "FREQUENTLY BOUGHT TOGETHER" / QUANTITY RECALL CACHE
  // ==========================================
  // productId -> {coProductId: co-occurrence count across past baskets}
  Map<String, Map<String, int>>? _coOccurrenceCache;
  // productId -> quantity used in the most recent sale of that product
  Map<String, double>? _lastQuantityCache;
  // productId -> most common quantity across past sales of that product
  Map<String, double>? _modeQuantityCache;
  DateTime? _coOccurrenceComputedAt;

  // Cap the scan so this stays cheap regardless of shop volume: recent
  // sales matter far more than old ones for "what's usually bought with X".
  static const Duration _coOccurrenceWindow = Duration(days: 90);
  static const int _coOccurrenceSaleCap = 500;

  // ==========================================
  // CREATE SALE WITH COUNTER UPDATES
  // ==========================================
  /// Creates a sale and updates product stock + global stats counters
  /// This reduces the need to read all sales for analytics
  Future<String> createSale(Sale sale) async {
    final batch = _firestore.batch();

    // 1. Add sale document
    final saleRef = _firestore.collection(_salesCollection).doc();
    batch.set(saleRef, sale.toFirestore());

    // Mock sales are saved for review only: they do NOT deduct stock, do NOT
    // touch product sold-counts, and are kept out of the revenue/profit
    // counters that feed the dashboard.
    if (!sale.isMock) {
      // 2. Update stock and sales tracking for each product. Custom items
      // (added via "Add Custom Item") have no real product doc, so they're
      // skipped here — a batch update on a nonexistent doc would fail the
      // whole commit. Per-foot lines (pipes cut to length) deduct whole
      // pipes via effectiveStockUnits rather than the feet in `quantity`.
      //
      // On a wholesale sale, the rate each item went at is saved back as the
      // product's wholesale price, so the next shopkeeper sale starts at the
      // last price given. The rate before a bill discount was spread over
      // the line is used, and per-foot lines are skipped (their rate is per
      // foot, not per pipe). If a product is on more than one line, the
      // last line wins. The wholesale margin is kept in step with it, as the
      // product form does when a wholesale price is typed in.
      final wholesaleUpdates = <String, Map<String, double>>{};
      if (sale.isWholesale) {
        for (final item in sale.items) {
          if (item.productId.startsWith('custom_') || item.isPerFoot) continue;
          // A tinted bucket's rate includes its tint charge, which isn't
          // part of the bucket's own price.
          final rate =
              (item.originalPrice ?? item.salePrice) - (item.tintPrice ?? 0);
          final cost = item.purchasePrice - (item.tintCost ?? 0);
          wholesaleUpdates[item.productId] = {
            'wholesalePrice': rate,
            if (cost > 0) 'wholesaleMargin': (rate - cost) / cost * 100,
          };
        }
      }

      for (final item in sale.items) {
        if (item.productId.startsWith('custom_')) continue;

        final productRef = _firestore
            .collection(_productsCollection)
            .doc(item.productId);

        batch.update(productRef, {
          'stock': FieldValue.increment(storeQty(-item.effectiveStockUnits)),
          'totalSold': FieldValue.increment(storeQty(item.quantity)),
          'saleCount': FieldValue.increment(1),
          'lastSoldAt': FieldValue.serverTimestamp(),
          ...?wholesaleUpdates[item.productId],
        });

        // A tinted bucket also uses up units of the Tint product.
        if (item.tintStockUnits > 0) {
          batch.update(
            _firestore.collection(_productsCollection).doc(item.tintProductId),
            {
              'stock': FieldValue.increment(storeQty(-item.tintStockUnits)),
              'totalSold': FieldValue.increment(storeQty(item.tintStockUnits)),
              'lastSoldAt': FieldValue.serverTimestamp(),
            },
          );
        }
      }

      // 3. Update global revenue counter (for analytics optimization)
      final statsRef = _firestore.collection(_statsCollection).doc('revenue');
      batch.set(
        statsRef,
        {
          'totalRevenue': FieldValue.increment(sale.totalAmount),
          'totalSales': FieldValue.increment(1),
          'lastSaleDate': FieldValue.serverTimestamp(),
          // Add payment method tracking
          'paymentMethods.${sale.paymentMethod.value}': FieldValue.increment(sale.totalAmount),
        },
        SetOptions(merge: true),
      );

      // Calculate total profit for this sale
      double totalProfit = 0;
      double totalCost = 0;
      for (final item in sale.items) {
        final itemCost = item.purchasePrice * item.quantity;
        final itemProfit =
            (item.salePrice - item.purchasePrice) * item.quantity;
        totalCost += itemCost;
        totalProfit += itemProfit;
      }

      // 4. Update profit counter
      final profitStatsRef =
          _firestore.collection(_statsCollection).doc('profit');
      batch.set(
        profitStatsRef,
        {
          'totalProfit': FieldValue.increment(totalProfit),
          'totalCost': FieldValue.increment(totalCost),
          'lastUpdated': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
    }

    await batch.commit();

    // Update cache optimistically
    if (_cachedSales != null) {
      final newSale = sale.copyWith(id: saleRef.id);
      _cachedSales!.insert(0, newSale);
      debugPrint('⚡ Sale added to cache');
    }

    // Bump the co-occurrence/quantity cache incrementally instead of
    // invalidating it, so the next "frequently bought together" lookup
    // doesn't pay for a full recompute. Mock sales are excluded, matching
    // how they're excluded from every other analytics counter above.
    if (!sale.isMock && _coOccurrenceCache != null) {
      for (final item in sale.items) {
        final map = _coOccurrenceCache!.putIfAbsent(item.productId, () => {});
        for (final other in sale.items) {
          if (other.productId == item.productId) continue;
          map[other.productId] = (map[other.productId] ?? 0) + 1;
        }
        _lastQuantityCache?[item.productId] = item.quantity;
      }
    }

    debugPrint(
        '✅ Sale created: ${saleRef.id}${sale.isMock ? ' (MOCK)' : ''}, Revenue: ₹${sale.totalAmount}');
    return saleRef.id;
  }

  // ==========================================
  // PROCESS RETURN - Update sale and restore stock
  // ==========================================
  /// Process item returns from a sale
  /// - Updates sale record with returned items
  /// - Restores stock quantities
  /// - Updates revenue/profit counters
  /// - Creates return record for tracking
  Future<void> processReturn({
    required String saleId,
    required Map<String, double> returnQuantities, // productId -> quantity to return
    String? reason,
  }) async {
    // Remove items with 0 returns
    returnQuantities.removeWhere((key, value) => value == 0);

    if (returnQuantities.isEmpty) {
      throw Exception('No items selected for return');
    }

    // Get the original sale
    final saleDoc = await _firestore.collection(_salesCollection).doc(saleId).get();
    if (!saleDoc.exists) {
      throw Exception('Sale not found');
    }

    final sale = Sale.fromFirestore(saleDoc);
    final batch = _firestore.batch();

    // Calculate refund amounts and new sale items
    double refundAmount = 0;
    double refundedCost = 0;
    double refundedProfit = 0;
    final List<SaleItem> updatedItems = [];
    final List<Map<String, dynamic>> returnedItems = [];

    for (final item in sale.items) {
      final returnQty = returnQuantities[item.productId] ?? 0;

      if (returnQty > 0) {
        if (returnQty > item.quantity) {
          throw Exception('Cannot return more than purchased quantity for ${item.productName}');
        }

        // Calculate refund for this item
        final itemRefund = item.salePrice * returnQty;
        final itemCost = item.purchasePrice * returnQty;
        final itemProfit = (item.salePrice - item.purchasePrice) * returnQty;

        refundAmount += itemRefund;
        refundedCost += itemCost;
        refundedProfit += itemProfit;

        // Track returned item
        returnedItems.add({
          'productId': item.productId,
          'productName': item.productName,
          'productSize': item.productSize,
          'quantity': storeQty(returnQty),
          'salePrice': item.salePrice,
          'purchasePrice': item.purchasePrice,
          'refundAmount': itemRefund,
        });

        // Update product stock and counters — skipped for custom items
        // (no real product doc). Stock is restored proportionally to the
        // fraction of the line being returned, using effectiveStockUnits
        // rather than returnQty directly so per-foot lines restore whole
        // pipes instead of feet (this also reduces to exactly returnQty
        // for ordinary lines, where effectiveStockUnits == quantity).
        if (!item.productId.startsWith('custom_')) {
          // Per-foot lines restore whole pipes; others (including
          // fractional KG lines) restore exactly what came back.
          final double restoreUnits = item.quantity <= 0
              ? 0
              : item.isWholeUnitLoose
                  ? (item.effectiveStockUnits * returnQty / item.quantity)
                      .roundToDouble()
                  : roundQty(item.effectiveStockUnits * returnQty / item.quantity);
          final productRef = _firestore.collection(_productsCollection).doc(item.productId);
          // Skip products deleted since the sale — updating a missing doc
          // would fail the whole return.
          if ((await productRef.get()).exists) {
            batch.update(productRef, {
              'stock': FieldValue.increment(storeQty(restoreUnits)), // Restore stock
              'totalSold': FieldValue.increment(storeQty(-returnQty)), // Decrease sold count
            });
          }
          // Returned tinted buckets give their share of tint back.
          final tintBack = item.quantity <= 0
              ? 0.0
              : roundQty(item.tintStockUnits * returnQty / item.quantity);
          if (tintBack > 0) {
            final tintRef = _firestore
                .collection(_productsCollection)
                .doc(item.tintProductId);
            if ((await tintRef.get()).exists) {
              batch.update(tintRef, {
                'stock': FieldValue.increment(storeQty(tintBack)),
                'totalSold': FieldValue.increment(storeQty(-tintBack)),
              });
            }
          }
        }

        // If not all quantity is returned, keep the item with reduced quantity
        final remainingQty = roundQty(item.quantity - returnQty);
        if (remainingQty > 0) {
          updatedItems.add(item.copyWith(quantity: remainingQty));
        }
      } else {
        // Keep item as is
        updatedItems.add(item);
      }
    }

    // Update the sale record
    final newTotalAmount = sale.totalAmount - refundAmount;

    final saleRef = _firestore.collection(_salesCollection).doc(saleId);
    final returnLines = <String>[
      for (final item in sale.items)
        if ((returnQuantities[item.productId] ?? 0) > 0)
          'Returned ${historyItemName(item)} × '
              '${formatQty(returnQuantities[item.productId]!)}',
      if (reason != null && reason.trim().isNotEmpty) 'Reason: ${reason.trim()}',
    ];
    batch.update(saleRef, {
      'items': updatedItems.map((item) => item.toMap()).toList(),
      'totalAmount': newTotalAmount,
      'returnedAmount': FieldValue.increment(refundAmount),
      'hasReturns': true,
      'lastReturnedAt': FieldValue.serverTimestamp(),
      'history': FieldValue.arrayUnion([
        SaleHistoryEntry.now(
            'return',
            'Return · refund ${historyMoney(refundAmount)} · total '
                '${historyMoney(sale.totalAmount)} → ${historyMoney(newTotalAmount)}',
            returnLines),
      ]),
    });

    // Update global revenue counter
    final statsRef = _firestore.collection(_statsCollection).doc('revenue');
    batch.set(
      statsRef,
      {
        'totalRevenue': FieldValue.increment(-refundAmount),
        'totalReturns': FieldValue.increment(refundAmount),
        'paymentMethods.${sale.paymentMethod.value}': FieldValue.increment(-refundAmount),
      },
      SetOptions(merge: true),
    );

    // Update profit counter
    final profitStatsRef = _firestore.collection(_statsCollection).doc('profit');
    batch.set(
      profitStatsRef,
      {
        'totalProfit': FieldValue.increment(-refundedProfit),
        'totalCost': FieldValue.increment(-refundedCost),
      },
      SetOptions(merge: true),
    );

    // Create return record for audit trail
    final returnRef = _firestore.collection(_returnsCollection).doc();
    batch.set(returnRef, {
      'returnId': returnRef.id,
      'saleId': saleId,
      'originalSaleDate': Timestamp.fromDate(sale.createdAt),
      'returnDate': FieldValue.serverTimestamp(),
      'returnedItems': returnedItems,
      'refundAmount': refundAmount,
      'reason': reason ?? 'No reason provided',
      'paymentMethod': sale.paymentMethod.value,
    });

    // Commit all changes
    await batch.commit();

    // Clear cache to force refresh
    invalidateCache();

    debugPrint('✅ Return processed: $saleId');
    debugPrint('   Refund: ₹$refundAmount');
    debugPrint('   Items returned: ${returnedItems.length}');
  }

  // ==========================================
  // GET RETURN HISTORY
  // ==========================================
  Future<List<Map<String, dynamic>>> getReturnHistory({int limit = 50}) async {
    final snapshot = await _firestore
        .collection(_returnsCollection)
        .orderBy('returnDate', descending: true)
        .limit(limit)
        .get();

    return snapshot.docs.map((doc) => doc.data()).toList();
  }

  /// Returns processed from [start] (inclusive) to [end] (exclusive), for
  /// the day-end summary's refunds.
  Future<List<Map<String, dynamic>>> getReturnsBetween(
      DateTime start, DateTime end) async {
    final snapshot = await _firestore
        .collection(_returnsCollection)
        .where('returnDate', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('returnDate', isLessThan: Timestamp.fromDate(end))
        .get();
    return snapshot.docs.map((doc) => doc.data()).toList();
  }

  // ==========================================
  // STREAM WITH AUTO-CACHING
  // ==========================================
  Stream<List<Sale>> getSalesStream() {
    _salesStream ??= _firestore
        .collection(_salesCollection)
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map((snapshot) {
      final sales = snapshot.docs
          .map((doc) => Sale.fromFirestore(doc))
          .toList();

      // Auto-update cache
      _cachedSales = sales;
      _lastFetchTime = DateTime.now();

      debugPrint('📡 Sales stream updated - ${sales.length} sales');
      return sales;
    });

    return _salesStream!;
  }

  // ==========================================
  // CACHED READ
  // ==========================================
  Future<List<Sale>> getCachedSales() async {
    if (_cachedSales != null &&
        _lastFetchTime != null &&
        DateTime.now().difference(_lastFetchTime!) < _cacheValidDuration) {
      debugPrint('✅ CACHE HIT - ${_cachedSales!.length} cached sales');
      return _cachedSales!;
    }

    debugPrint('❌ CACHE MISS - Fetching sales from Firebase');
    final snapshot = await _firestore
        .collection(_salesCollection)
        .orderBy('createdAt', descending: true)
        .get();

    _cachedSales = snapshot.docs.map((doc) => Sale.fromFirestore(doc)).toList();
    _lastFetchTime = DateTime.now();

    return _cachedSales!;
  }

  /// Like [getCachedSales] but excludes mock (test) sales, so analytics never
  /// count profit/revenue from sales that were only used to check numbers.
  Future<List<Sale>> getCachedRealSales() async {
    final sales = await getCachedSales();
    return sales.where((s) => !s.isMock).toList();
  }

  // ==========================================
  // "FREQUENTLY BOUGHT TOGETHER" / QUANTITY RECALL
  // ==========================================
  /// Recent real sales used to build the co-occurrence/quantity caches,
  /// capped to [_coOccurrenceWindow]/[_coOccurrenceSaleCap] so this stays
  /// cheap no matter how much sales history a shop has accumulated.
  Future<List<Sale>> _getSalesForCoOccurrence() async {
    final now = DateTime.now();
    final sales = await getSalesInRange(
      startDate: now.subtract(_coOccurrenceWindow),
      endDate: now,
    );
    final real = sales.where((s) => !s.isMock).toList();
    return real.length <= _coOccurrenceSaleCap
        ? real
        : real.take(_coOccurrenceSaleCap).toList();
  }

  /// Computes co-occurrence counts and per-product quantity history in one
  /// pass over recent sales, then caches the result for [_cacheValidDuration]
  /// (matching [getCachedSales]'s TTL) so opening the sale screen repeatedly
  /// doesn't re-scan sales history each time.
  Future<void> _ensureCoOccurrenceComputed({bool force = false}) async {
    if (!force &&
        _coOccurrenceCache != null &&
        _coOccurrenceComputedAt != null &&
        DateTime.now().difference(_coOccurrenceComputedAt!) < _cacheValidDuration) {
      return;
    }

    final sales = await _getSalesForCoOccurrence();
    final coOccurrence = <String, Map<String, int>>{};
    final lastQuantity = <String, double>{};
    final quantityFrequency = <String, Map<double, int>>{};

    for (final sale in sales) {
      // Sales are ordered most-recent-first, so the first time we see a
      // product sets its "last used quantity".
      for (final item in sale.items) {
        lastQuantity.putIfAbsent(item.productId, () => item.quantity);
        final freq = quantityFrequency.putIfAbsent(item.productId, () => {});
        freq[item.quantity] = (freq[item.quantity] ?? 0) + 1;
      }

      for (final item in sale.items) {
        final map = coOccurrence.putIfAbsent(item.productId, () => {});
        for (final other in sale.items) {
          if (other.productId == item.productId) continue;
          map[other.productId] = (map[other.productId] ?? 0) + 1;
        }
      }
    }

    final modeQuantity = <String, double>{};
    for (final entry in quantityFrequency.entries) {
      double bestQty = 1;
      int bestCount = -1;
      for (final qEntry in entry.value.entries) {
        if (qEntry.value > bestCount) {
          bestCount = qEntry.value;
          bestQty = qEntry.key;
        }
      }
      modeQuantity[entry.key] = bestQty;
    }

    _coOccurrenceCache = coOccurrence;
    _lastQuantityCache = lastQuantity;
    _modeQuantityCache = modeQuantity;
    _coOccurrenceComputedAt = DateTime.now();
    debugPrint('🔗 Co-occurrence computed from ${sales.length} recent sales');
  }

  /// productId -> {coProductId: count}, built from up to [_coOccurrenceSaleCap]
  /// sales within the last [_coOccurrenceWindow].
  Future<Map<String, Map<String, int>>> getCoOccurrenceMap() async {
    await _ensureCoOccurrenceComputed();
    return _coOccurrenceCache!;
  }

  // ==========================================
  // PAGINATED FETCH
  // ==========================================
  Future<List<Sale>> getSalesPaginated({bool refresh = false}) async {
    if (refresh) {
      _lastSaleDocument = null;
      _hasMoreSales = true;
    }

    if (!_hasMoreSales) return [];

    Query query = _firestore
        .collection(_salesCollection)
        .orderBy('createdAt', descending: true)
        .limit(_pageSize);

    if (_lastSaleDocument != null) {
      query = query.startAfterDocument(_lastSaleDocument!);
    }

    final snapshot = await query.get();

    if (snapshot.docs.isEmpty) {
      _hasMoreSales = false;
      return [];
    }

    _lastSaleDocument = snapshot.docs.last;
    _hasMoreSales = snapshot.docs.length == _pageSize;

    return snapshot.docs.map((doc) => Sale.fromFirestore(doc)).toList();
  }

  Future<void> updateSale(
      Sale oldSale,
      Sale newSale,
      Map<String, double> originalQuantities,
      ) async {
    try {
      final batch = _firestore.batch();

      // Calculate stock adjustments — skip entirely for mock sales, which
      // never affect stock.
      final bool skipStock = oldSale.isMock || newSale.isMock;

      // Sum effectiveStockUnits per product across every line — a product
      // can appear as more than one independent line (see the multi-line
      // cart in record/edit sale screens), so matching old-vs-new by a
      // single "first" item per productId would silently mis-adjust stock
      // whenever a product spans more than one line on either side of the
      // edit (e.g. splitting one line into two of the same product would
      // wrongly look like a reduction and restore stock that was never
      // actually freed). Custom items have no real product doc and are
      // skipped — a batch update on a nonexistent doc would fail the whole
      // commit.
      Map<String, double> unitsByProduct(List<SaleItem> items) {
        final totals = <String, double>{};
        for (final item in items) {
          if (item.productId.startsWith('custom_')) continue;
          totals[item.productId] =
              (totals[item.productId] ?? 0) + item.effectiveStockUnits;
          if (item.tintStockUnits > 0) {
            totals[item.tintProductId!] =
                (totals[item.tintProductId!] ?? 0) + item.tintStockUnits;
          }
        }
        return totals;
      }

      final Map<String, double> stockAdjustments = {};
      if (!skipStock) {
        final oldUnitsByProduct = unitsByProduct(oldSale.items);
        final newUnitsByProduct = unitsByProduct(newSale.items);
        final productIds = {...oldUnitsByProduct.keys, ...newUnitsByProduct.keys};

        for (final productId in productIds) {
          final difference = roundQty(
              (oldUnitsByProduct[productId] ?? 0) - (newUnitsByProduct[productId] ?? 0));
          if (difference != 0) {
            stockAdjustments[productId] = difference;
          }
        }
      }

      // Apply stock adjustments. A product deleted from the catalog since
      // the sale has no doc to update — batch.update on it would fail the
      // whole commit and block the edit — so it has no stock to adjust.
      for (final entry in stockAdjustments.entries) {
        final productId = entry.key;
        final adjustment = entry.value;

        if (adjustment != 0) {
          final productRef = _firestore.collection('products').doc(productId);
          if (!(await productRef.get()).exists) continue;
          batch.update(productRef, {
            'stock': FieldValue.increment(storeQty(adjustment)),
          });
        }
      }

      // Update the sale document
      final saleRef = _firestore.collection('sales').doc(newSale.id);
      final changes = describeSaleChanges(oldSale, newSale);
      batch.update(saleRef, {
        ...newSale.toFirestore(),
        if (changes.isNotEmpty)
          'history': FieldValue.arrayUnion(
              [SaleHistoryEntry.now('edit', 'Edited', changes)]),
      });

      // Commit all changes
      await batch.commit();

      // Clear cache to force refresh
      clearCache();
    } catch (e) {
      throw Exception('Failed to update sale: $e');
    }
  }

  // ==========================================
  // MERGE SALES
  // ==========================================
  /// Merges 2+ sales into one, for when a customer adds to an existing sale
  /// after some days rather than starting a fresh one. All items land on
  /// the sale with the lowest invoice number (the "survivor" — treated as
  /// the original/main sale); items pulled in from the other sale(s) are
  /// tagged with that sale's original date via [SaleItem.addedOn], so the
  /// merged sale/receipt can still show what was bought when. The other
  /// sale documents are deleted, and a note recording which invoice
  /// numbers were folded in is appended to the survivor for audit purposes.
  ///
  /// Both sales already applied their own stock deduction and
  /// revenue/profit/sold-count effects when they were originally created —
  /// merging only consolidates the records after the fact, it isn't a new
  /// sale and isn't undoing one, so none of those counters are touched here.
  static double? _sumIncentives(List<Sale> sales) {
    final total =
        sales.fold<double>(0, (sum, s) => sum + (s.referrerIncentive ?? 0));
    return total > 0 ? total : null;
  }

  Future<Sale> mergeSales(List<Sale> sales) async {
    if (sales.length < 2) {
      throw Exception('Select at least 2 sales to merge');
    }
    if (sales.map((s) => s.isMock).toSet().length > 1) {
      throw Exception('Cannot merge a mock (test) sale with a real sale');
    }

    final sorted = [...sales]
      ..sort((a, b) => a.invoiceNumber.compareTo(b.invoiceNumber));
    final survivor = sorted.first;
    final others = sorted.skip(1).toList();

    final mergedItems = [
      ...survivor.items,
      for (final other in others)
        ...other.items.map(
          (item) => item.copyWith(addedOn: item.addedOn ?? other.createdAt),
        ),
    ];

    final mergedNotes = [
      if (survivor.notes?.isNotEmpty ?? false) survivor.notes!,
      for (final other in others)
        'Merged sale #${other.invoiceNumber} '
            '(${DateFormat('dd/MM/yyyy').format(other.createdAt)})',
    ].join('\n');

    // Keep the survivor's plumber/painter, or else the first one tagged on
    // a merged-in sale.
    final referred = sorted.where((s) => s.referrerId != null).firstOrNull;

    final mergedSale = survivor.copyWith(
      referrerId: referred?.referrerId,
      referrerName: referred?.referrerName,
      referrerIncentive: _sumIncentives(sorted),
      items: mergedItems,
      totalAmount: sorted.fold<double>(0.0, (sum, s) => sum + s.totalAmount),
      amountPaid: sorted.fold<double>(0.0, (sum, s) => sum + s.amountPaid),
      payments: [for (final s in sorted) ...s.payments],
      notes: mergedNotes,
    );

    final batch = _firestore.batch();
    batch.update(
      _firestore.collection(_salesCollection).doc(survivor.id),
      {
        ...mergedSale.toFirestore(),
        'history': FieldValue.arrayUnion([
          SaleHistoryEntry.now(
              'merge',
              'Merged in ${others.map((o) => '#${o.invoiceNumber}').join(', ')}'
                  ' · total ${historyMoney(survivor.totalAmount)} → '
                  '${historyMoney(mergedSale.totalAmount)}',
              [
                for (final o in others)
                  'Bill #${o.invoiceNumber} '
                      '(${DateFormat('d MMM yyyy').format(o.createdAt)}): '
                      '${o.items.length} item${o.items.length == 1 ? '' : 's'}, '
                      '${historyMoney(o.totalAmount)}',
              ]),
        ]),
      },
    );
    for (final other in others) {
      batch.delete(_firestore.collection(_salesCollection).doc(other.id));
    }
    await batch.commit();

    clearCache();
    debugPrint(
        '✅ Merged ${others.length + 1} sales into #${survivor.invoiceNumber}');
    return mergedSale;
  }

  // ==========================================
  // RECORD PAYMENT (Credit sales)
  // ==========================================
  /// Records a payment against a Credit sale's outstanding balance. Used to
  /// settle credit sales gradually across multiple visits.
  Future<void> recordPayment({
    required String saleId,
    required double amount,
    String? note,
  }) async {
    if (amount <= 0) {
      throw Exception('Payment amount must be greater than 0');
    }

    final saleRef = _firestore.collection(_salesCollection).doc(saleId);
    final saleDoc = await saleRef.get();
    if (!saleDoc.exists) {
      throw Exception('Sale not found');
    }

    final sale = Sale.fromFirestore(saleDoc);
    if (amount > sale.amountDue + 0.001) {
      throw Exception(
          'Payment (₹${amount.toStringAsFixed(2)}) exceeds amount due (₹${sale.amountDue.toStringAsFixed(2)})');
    }

    final payment = Payment(amount: amount, note: note);
    await saleRef.update({
      'amountPaid': FieldValue.increment(amount),
      'payments': FieldValue.arrayUnion([payment.toMap()]),
      'history': FieldValue.arrayUnion([
        SaleHistoryEntry.now('payment', 'Payment ${historyMoney(amount)}', [
          'Due ${historyMoney(sale.amountDue)} → '
              '${historyMoney((sale.amountDue - amount).clamp(0, double.infinity))}',
          if (note != null && note.trim().isNotEmpty) 'Note: ${note.trim()}',
        ]),
      ]),
    });

    // Clear cache to force refresh
    clearCache();

    debugPrint('✅ Payment recorded: ₹$amount for sale $saleId');
  }



  bool get hasMoreSales => _hasMoreSales;

  // ==========================================
  // TIME-FILTERED SALES (Cached)
  // ==========================================
  /// Get sales for a specific date range without fetching everything
  Future<List<Sale>> getSalesInRange({
    required DateTime startDate,
    required DateTime endDate,
  }) async {
    debugPrint('📅 Fetching sales from ${startDate.toLocal()} to ${endDate.toLocal()}');

    final snapshot = await _firestore
        .collection(_salesCollection)
        .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(startDate))
        .where('createdAt', isLessThanOrEqualTo: Timestamp.fromDate(endDate))
        .orderBy('createdAt', descending: true)
        .get();

    debugPrint('✅ Found ${snapshot.docs.length} sales in range');
    return snapshot.docs.map((doc) => Sale.fromFirestore(doc)).toList();
  }

  // ==========================================
  // DELETE SALE WITH COUNTER UPDATES
  // ==========================================
  /// Moves part of [sale] onto a new bill: [moveQty] maps a line's index
  /// to how much of it to move. The new sale gets the next invoice number
  /// and keeps the original's date, customer, payment method and ledger
  /// party. Stock isn't touched — the goods were already sold — so this
  /// only re-divides the paperwork.
  ///
  /// Money: a paid sale stays paid on both bills. A credit sale keeps its
  /// payments on the original bill and the new bill starts unpaid, so it's
  /// refused when more has been paid than the original would be left
  /// owing. A sale with returns splits what's left on it (returned items
  /// were already taken off); its return history stays with the original
  /// bill. Returns the new sale.
  Future<Sale> splitSale(Sale sale, Map<int, double> moveQty) async {
    final saleRef = _firestore.collection(_salesCollection).doc(sale.id);
    final split = splitSaleLines(sale.items, moveQty);
    if (split.moved.isEmpty) throw Exception('Pick at least one item to move.');
    if (split.keep.isEmpty) {
      throw Exception('Leave at least one item on the original bill.');
    }

    final movedTotal = split.movedTotal;
    final keptTotal = sale.totalAmount - movedTotal;
    final paidInFull = !sale.isCredit;
    if (!paidInFull && sale.amountPaid > keptTotal + 0.01) {
      throw Exception(
          '₹${sale.amountPaid.toStringAsFixed(0)} has already been paid on this '
          'bill — more than ₹${keptTotal.toStringAsFixed(0)} would be left on it. '
          'Move fewer items.');
    }

    final invoiceNumber = await InvoiceService().getNextInvoiceNumber();
    final newRef = _firestore.collection(_salesCollection).doc();
    final note = 'Split from invoice #${sale.invoiceNumber}';
    final newSale = Sale(
      id: newRef.id,
      invoiceNumber: invoiceNumber,
      items: split.moved,
      totalAmount: movedTotal,
      createdAt: sale.createdAt,
      notes: note,
      paymentMethod: sale.paymentMethod,
      isMock: sale.isMock,
      isWholesale: sale.isWholesale,
      partyId: sale.partyId,
      buyerName: sale.buyerName,
      buyerPhone: sale.buyerPhone,
      buyerAddress: sale.buyerAddress,
      // Paid sales stay paid; a credit bill's new half starts unpaid.
      amountPaid: paidInFull ? movedTotal : 0,
      discountAmount: split.movedDiscount,
      // The plumber/painter still brought these items; any incentive paid
      // stays recorded on the original bill.
      referrerId: sale.referrerId,
      referrerName: sale.referrerName,
    );

    final batch = _firestore.batch();
    final movedLines = [
      for (final i in split.moved)
        'Moved ${historyItemName(i)} × ${formatQty(i.quantity)}',
    ];
    batch.update(saleRef, {
      'items': [for (final i in split.keep) i.toMap()],
      'totalAmount': keptTotal,
      if (paidInFull) 'amountPaid': keptTotal,
      'discountAmount': split.keptDiscount,
      'history': FieldValue.arrayUnion([
        SaleHistoryEntry.now(
            'split',
            'Split · ${historyMoney(movedTotal)} moved to bill #$invoiceNumber '
                '· total ${historyMoney(sale.totalAmount)} → ${historyMoney(keptTotal)}',
            movedLines),
      ]),
    });
    batch.set(newRef, {
      ...newSale.toFirestore(),
      'history': [
        SaleHistoryEntry.now('split',
            'Split from bill #${sale.invoiceNumber}', movedLines),
      ],
    });
    if (!sale.isMock) {
      batch.set(
        _firestore.collection(_statsCollection).doc('revenue'),
        {'totalSales': FieldValue.increment(1)},
        SetOptions(merge: true),
      );
    }
    await batch.commit();
    clearCache();
    return newSale;
  }

  Future<void> deleteSale(String saleId, List<SaleItem> items) async {
    final batch = _firestore.batch();

    // Get the sale to restore counters
    final saleDoc = await _firestore.collection(_salesCollection).doc(saleId).get();
    final sale = Sale.fromFirestore(saleDoc);

    // 1. Delete sale document
    final saleRef = _firestore.collection(_salesCollection).doc(saleId);
    batch.delete(saleRef);

    // A mock sale never applied any stock/stat changes, so deleting it must
    // not restore stock or adjust the counters either.
    if (!sale.isMock) {
      // 2. Restore stock and adjust sales tracking — skipped for custom
      // items (no real product doc). Uses effectiveStockUnits so per-foot
      // lines restore whole pipes rather than feet.
      for (final item in items) {
        if (item.productId.startsWith('custom_')) continue;

        final productRef = _firestore
            .collection(_productsCollection)
            .doc(item.productId);
        // Skip products deleted since the sale — updating a missing doc
        // would fail the whole delete.
        if (!(await productRef.get()).exists) continue;

        batch.update(productRef, {
          'stock': FieldValue.increment(storeQty(item.effectiveStockUnits)),
          'totalSold': FieldValue.increment(storeQty(-item.quantity)),
          'saleCount': FieldValue.increment(-1),
        });
      }

      // Give back the tint used by tinted buckets.
      for (final item in items) {
        if (item.tintStockUnits <= 0) continue;
        final tintRef =
            _firestore.collection(_productsCollection).doc(item.tintProductId);
        if (!(await tintRef.get()).exists) continue;
        batch.update(tintRef, {
          'stock': FieldValue.increment(storeQty(item.tintStockUnits)),
          'totalSold': FieldValue.increment(storeQty(-item.tintStockUnits)),
        });
      }

      // 3. Update global revenue counter (subtract)
      final statsRef = _firestore.collection(_statsCollection).doc('revenue');
      batch.set(
        statsRef,
        {
          'totalRevenue': FieldValue.increment(-sale.totalAmount),
          'totalSales': FieldValue.increment(-1),
          'paymentMethods.${sale.paymentMethod.value}': FieldValue.increment(-sale.totalAmount),
        },
        SetOptions(merge: true),
      );

      // 4. Update profit counter
      double totalProfit = 0;
      double totalCost = 0;
      for (final item in items) {
        final itemCost = item.purchasePrice * item.quantity;
        final itemProfit =
            (item.salePrice - item.purchasePrice) * item.quantity;
        totalCost += itemCost;
        totalProfit += itemProfit;
      }

      final profitStatsRef =
          _firestore.collection(_statsCollection).doc('profit');
      batch.set(
        profitStatsRef,
        {
          'totalProfit': FieldValue.increment(-totalProfit),
          'totalCost': FieldValue.increment(-totalCost),
        },
        SetOptions(merge: true),
      );
    }

    await batch.commit();

    // Update cache
    if (_cachedSales != null) {
      _cachedSales!.removeWhere((s) => s.id == saleId);
    }

    debugPrint('✅ Sale deleted: $saleId');
  }

  // ==========================================
  // OPTIMIZED STATISTICS - Use counters instead of reading all documents
  // ==========================================
  /// Get statistics from counter documents (no need to read all sales!)
  Future<Map<String, dynamic>> getQuickStats() async {
    debugPrint('⚡ Fetching quick stats from counters');

    final revenueDoc = await _firestore.collection(_statsCollection).doc('revenue').get();
    final profitDoc = await _firestore.collection(_statsCollection).doc('profit').get();

    final revenueData = revenueDoc.data() ?? {};
    final profitData = profitDoc.data() ?? {};

    return {
      'totalSales': revenueData['totalSales'] ?? 0,
      'totalRevenue': revenueData['totalRevenue'] ?? 0.0,
      'totalReturns': revenueData['totalReturns'] ?? 0.0,
      'totalProfit': profitData['totalProfit'] ?? 0.0,
      'totalCost': profitData['totalCost'] ?? 0.0,
      'lastUpdated': revenueData['lastSaleDate'],
      'paymentMethods': revenueData['paymentMethods'] ?? {},
    };
  }

  // ==========================================
  // LEGACY METHOD - Still works but slower
  // ==========================================
  Future<Map<String, dynamic>> getSalesStatistics() async {
    debugPrint('⚠️ Using legacy statistics method (reads all sales)');
    final sales = await getCachedSales();

    if (sales.isEmpty) {
      return {'totalSales': 0, 'totalRevenue': 0.0, 'totalItems': 0};
    }

    final totalRevenue = sales.fold<double>(
      0,
          (sum, sale) => sum + sale.totalAmount,
    );

    final totalItems = sales.fold<double>(
      0,
          (sum, sale) =>
      sum +
          sale.items.fold<double>(0, (itemSum, item) => itemSum + item.quantity),
    );

    return {
      'totalSales': sales.length,
      'totalRevenue': totalRevenue,
      'totalItems': totalItems,
    };
  }

  // ==========================================
  // TOP SELLING PRODUCTS - Optimized query
  // ==========================================
  Future<List<Map<String, dynamic>>> getTopSellingProducts({int limit = 10}) async {
    debugPrint('🔥 Fetching top $limit selling products');

    final snapshot = await _firestore
        .collection(_productsCollection)
        .orderBy('totalSold', descending: true)
        .limit(limit)
        .get();

    return snapshot.docs.map((doc) {
      final data = doc.data();
      return {
        'id': doc.id,
        'name': data['name'] ?? '',
        'size': data['size'] ?? '',
        'totalSold': data['totalSold'] ?? 0,
        'saleCount': data['saleCount'] ?? 0,
        'imageBase64': data['imageBase64'],
      };
    }).toList();
  }

  // ==========================================
  // CACHE MANAGEMENT
  // ==========================================
  void clearCache() {
    _cachedSales = null;
    _lastFetchTime = null;
    _coOccurrenceCache = null;
    _lastQuantityCache = null;
    _modeQuantityCache = null;
    _coOccurrenceComputedAt = null;
    debugPrint('🗑️ Sales cache cleared');
  }

  void invalidateCache() {
    _lastFetchTime = null;
    _coOccurrenceComputedAt = null;
    debugPrint('⚠️ Sales cache invalidated');
  }

  Map<String, dynamic> getCacheStats() {
    return {
      'cached_sales': _cachedSales?.length ?? 0,
      'cache_age_minutes': _lastFetchTime != null
          ? DateTime.now().difference(_lastFetchTime!).inMinutes
          : null,
    };
  }

  void dispose() {
    _salesStream = null;
    clearCache();
    debugPrint('🧹 SalesService disposed');
  }
}