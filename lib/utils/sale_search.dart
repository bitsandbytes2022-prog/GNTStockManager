import '../models/sale_model.dart';
import 'product_search.dart';

/// How a sale matched the Sales list search.
class SaleSearchMatch {
  /// Part of the search was the buyer, plumber/painter, phone or bill no.
  final bool byPerson;

  /// The words that were searched in the items ('' when none were).
  final String itemQuery;

  /// The sale's items matching [itemQuery], in bill order.
  final List<SaleItem> items;

  const SaleSearchMatch({
    required this.byPerson,
    required this.itemQuery,
    required this.items,
  });
}

/// [sale]'s items matching a search on name or size, in bill order. Uses
/// the size-aware product search ("elbow 1" is the 1 inch elbow), plus a
/// plain text match. Empty for an empty query.
List<SaleItem> saleItemsMatching(Sale sale, String query) {
  final q = query.trim();
  if (q.isEmpty) return const [];
  final lower = q.toLowerCase();
  final ranked = rankBySearch<SaleItem>(
    sale.items,
    q,
    name: (i) => i.productName,
    size: (i) => i.productSize,
  ).toSet();
  return [
    for (final i in sale.items)
      if (ranked.contains(i) ||
          i.productName.toLowerCase().contains(lower) ||
          i.productSize.toLowerCase().contains(lower))
        i,
  ];
}

String _digits(String? s) => (s ?? '').replaceAll(RegExp(r'\D'), '');

/// One search box for people and items together. "ramesh elbow 1" finds
/// Ramesh's bills that have the 1 inch elbow: words that start a word of
/// the buyer's or plumber's name (or are their phone number, or "#bill
/// no.") pick the person, and the rest are searched in the items. Null
/// when [sale] doesn't match. With [buyerOnly], names are matched against
/// the buyer only, not the plumber/painter — see [searchSales].
SaleSearchMatch? matchSaleSearch(Sale sale, String query,
    {bool buyerOnly = false}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) {
    return const SaleSearchMatch(byPerson: false, itemQuery: '', items: []);
  }
  const person = SaleSearchMatch(byPerson: true, itemQuery: '', items: []);
  final phone = _digits(sale.buyerPhone);

  // The whole search as a bill number, or as (part of) a phone number.
  if (RegExp(r'^#?\d+$').hasMatch(q) &&
      int.tryParse(q.replaceAll('#', '')) == sale.invoiceNumber) {
    return person;
  }
  final qDigits = _digits(q);
  if (RegExp(r'^[\d\s+\-]+$').hasMatch(q) &&
      qDigits.length >= 4 &&
      phone.contains(qDigits)) {
    return person;
  }

  final names = (buyerOnly
          ? (sale.buyerName ?? '')
          : '${sale.buyerName ?? ''} ${sale.referrerName ?? ''}')
      .toLowerCase();
  final nameWords = names
      .split(RegExp(r'[^a-z0-9ऀ-ॿ]+'))
      .where((w) => w.isNotEmpty)
      .toList();

  bool isPersonToken(String t) {
    if (t.startsWith('#')) {
      return int.tryParse(t.substring(1)) == sale.invoiceNumber;
    }
    if (RegExp(r'^\d+$').hasMatch(t)) {
      return t.length >= 6 && phone.contains(t);
    }
    return t.length >= 2 && nameWords.any((w) => w.startsWith(t));
  }

  final tokens = q.split(RegExp(r'\s+'));
  final personTokens = tokens.where(isPersonToken).toList();
  final rest = tokens.where((t) => !personTokens.contains(t)).join(' ');

  if (personTokens.isNotEmpty && rest.isEmpty) return person;

  final items = saleItemsMatching(sale, rest);
  if (items.isNotEmpty) {
    return SaleSearchMatch(
      byPerson: personTokens.isNotEmpty,
      itemQuery: rest,
      items: items,
    );
  }

  // A word taken as a name might really be part of the item ("sharma"
  // shop selling "sharp…"): try the whole search on the items too.
  if (personTokens.isNotEmpty) {
    final all = saleItemsMatching(sale, q);
    if (all.isNotEmpty) {
      return SaleSearchMatch(byPerson: false, itemQuery: q, items: all);
    }
  }
  // The full name typed with spaces or partly ("ram kumar").
  if (names.contains(q)) return person;
  return null;
}

/// The search over a whole list of sales. When a name in the search is a
/// buyer's, only that buyer's bills are found — not every bill a plumber
/// or painter of the same name brought. The plumber/painter is searched
/// only when no buyer goes by that name. Returns each match, in [sales]'
/// order, and whether names were taken as buyers only.
({List<(Sale, SaleSearchMatch)> results, bool buyerOnly}) searchSales(
    List<Sale> sales, String query) {
  if (query.trim().isEmpty) {
    return (
      results: [
        for (final s in sales)
          (s, const SaleSearchMatch(byPerson: false, itemQuery: '', items: []))
      ],
      buyerOnly: false,
    );
  }
  List<(Sale, SaleSearchMatch)> run(bool buyerOnly) => [
        for (final s in sales)
          if (matchSaleSearch(s, query, buyerOnly: buyerOnly) case final m?)
            (s, m)
      ];
  final byBuyer = run(true);
  if (byBuyer.any((r) => r.$2.byPerson)) {
    return (results: byBuyer, buyerOnly: true);
  }
  return (results: run(false), buyerOnly: false);
}
