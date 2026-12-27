// Shared parsing/merge logic for anything that bulk-edits Product fields
// from free-text input — the Excel importer and the in-app table editor
// both funnel through here so a value like "12%" or "-" is interpreted the
// same way regardless of which screen it came from.

import '../models/product_model.dart';
import 'quantity.dart';

/// Result of parsing an optional percentage field (GST, discounts): `ok` is
/// false when the text isn't blank/'-' and also isn't a valid number, so the
/// caller can tell "cleared" apart from "typo".
class OptionalDoubleParse {
  final double? value;
  final bool ok;
  const OptionalDoubleParse(this.value, this.ok);
}

double? parseRequiredDouble(String raw) {
  final t = raw.trim().replaceAll(',', '');
  if (t.isEmpty) return null;
  return double.tryParse(t);
}

double? parseStock(String raw) {
  final t = raw.trim().replaceAll(',', '');
  if (t.isEmpty) return null;
  final v = double.tryParse(t);
  // Fractions are kept for items stocked by weight (e.g. 12.5 KG).
  return v == null ? null : roundQty(v);
}

OptionalDoubleParse parseOptionalPercent(String raw) {
  final t = raw.trim();
  if (t.isEmpty || t == '-' || t == '—') return const OptionalDoubleParse(null, true);
  final cleaned = t.endsWith('%') ? t.substring(0, t.length - 1).trim() : t;
  final v = double.tryParse(cleaned);
  if (v == null) return const OptionalDoubleParse(null, false);
  return OptionalDoubleParse(v, true);
}

/// Builds a new Product with only the given fields overridden — everything
/// else (image, createdAt, sales stats, ...) carries over untouched from
/// the existing product. Built directly rather than via Product.copyWith so
/// a nullable percentage field can be explicitly cleared to null, which
/// copyWith's `??` pattern can't express.
///
/// [fields] keys are: name, size, category, purchasePrice, salePrice,
/// wholesalePrice, stock, gst, discountReceived, sellingDiscount. A key that
/// isn't present leaves that field untouched.
Product mergeProductFields(Product original, Map<String, dynamic> fields) {
  final purchasePrice = fields.containsKey('purchasePrice')
      ? fields['purchasePrice'] as double
      : original.purchasePrice;
  final wholesalePrice = fields.containsKey('wholesalePrice')
      ? fields['wholesalePrice'] as double
      : original.wholesalePrice;
  // Keep the saved wholesale margin in step with a price that was set or
  // re-based on a new purchase price.
  final wholesaleTouched = fields.containsKey('wholesalePrice') ||
      fields.containsKey('purchasePrice');
  final wholesaleMargin =
      wholesaleTouched && wholesalePrice != null && purchasePrice > 0
          ? (wholesalePrice - purchasePrice) / purchasePrice * 100
          : original.wholesaleMargin;

  return Product(
    id: original.id,
    name: fields.containsKey('name') ? fields['name'] as String : original.name,
    size: fields.containsKey('size') ? fields['size'] as String : original.size,
    purchasePrice: purchasePrice,
    salePrice:
        fields.containsKey('salePrice') ? fields['salePrice'] as double : original.salePrice,
    stock: fields.containsKey('stock') ? (fields['stock'] as num).toDouble() : original.stock,
    imageBase64: original.imageBase64,
    createdAt: original.createdAt,
    category: fields.containsKey('category') ? fields['category'] as String : original.category,
    subcategory: original.subcategory,
    // '' clears it (kept as '' so the clear is saved).
    rack: fields.containsKey('rack')
        ? (fields['rack'] as String).trim()
        : original.rack,
    gst: fields.containsKey('gst') ? fields['gst'] as double? : original.gst,
    discountReceived: fields.containsKey('discountReceived')
        ? fields['discountReceived'] as double?
        : original.discountReceived,
    sellingDiscount: fields.containsKey('sellingDiscount')
        ? fields['sellingDiscount'] as double?
        : original.sellingDiscount,
    margin: original.margin,
    wholesaleMargin: wholesaleMargin,
    wholesalePrice: wholesalePrice,
    totalSold: original.totalSold,
    saleCount: original.saleCount,
    salesFrequency: original.salesFrequency,
  );
}

/// Name + size folded for duplicate checks: "END CAP" / "End  Cap" and
/// "4 Inch" / "4 inch" count as the same product.
String productIdentityKey(String name, String size) {
  String fold(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  return '${fold(name)}|${fold(size)}';
}

/// Result of turning one sheet row into a brand-new product: either the
/// product or why the row can't become one.
class NewProductParse {
  final Product? product;
  final String? error;
  const NewProductParse.ok(Product this.product) : error = null;
  const NewProductParse.error(String this.error) : product = null;
}

/// Builds a new product from a sheet row's raw text, keyed like
/// [kImportableProductKeys] plus 'subcategory'. Name, Purchase Price and
/// Sale Price are needed; Category falls back to "Uncategorized", Stock to
/// 0, and the rest are optional. Margins are worked out from the prices,
/// the way the product form shows them.
NewProductParse parseNewProduct(Map<String, String> raw, {DateTime? now}) {
  String text(String key) => (raw[key] ?? '').trim();

  final name = text('name');
  if (name.isEmpty) return const NewProductParse.error('Product Name is empty');

  final purchaseRaw = text('purchasePrice');
  final saleRaw = text('salePrice');
  if (purchaseRaw.isEmpty || saleRaw.isEmpty) {
    return const NewProductParse.error(
        'A new product needs both Purchase Price and Sale Price');
  }
  final purchase = parseRequiredDouble(purchaseRaw);
  if (purchase == null || purchase < 0) {
    return NewProductParse.error('Invalid Purchase Price: "$purchaseRaw"');
  }
  final sale = parseRequiredDouble(saleRaw);
  if (sale == null || sale < 0) {
    return NewProductParse.error('Invalid Sale Price: "$saleRaw"');
  }

  double? wholesale;
  final wholesaleRaw = text('wholesalePrice');
  if (wholesaleRaw.isNotEmpty) {
    wholesale = parseRequiredDouble(wholesaleRaw);
    if (wholesale == null || wholesale < 0) {
      return NewProductParse.error('Invalid Wholesale Price: "$wholesaleRaw"');
    }
  }

  var stock = 0.0;
  final stockRaw = text('stock');
  if (stockRaw.isNotEmpty) {
    final v = parseStock(stockRaw);
    if (v == null) return NewProductParse.error('Invalid Stock: "$stockRaw"');
    stock = v;
  }

  final percents = <String, double?>{};
  for (final key in const ['gst', 'discountReceived', 'sellingDiscount']) {
    final parsed = parseOptionalPercent(text(key));
    if (!parsed.ok) {
      final label = switch (key) {
        'gst' => 'GST',
        'discountReceived' => 'Discount Received',
        _ => 'Selling Discount',
      };
      return NewProductParse.error('Invalid $label: "${text(key)}"');
    }
    percents[key] = parsed.value;
  }

  double? markup(double? price) => price != null && purchase > 0
      ? double.parse(((price - purchase) / purchase * 100).toStringAsFixed(2))
      : null;

  final category = text('category');
  final subcategory = text('subcategory');
  final rack = text('rack');
  return NewProductParse.ok(Product(
    id: '',
    name: name,
    size: text('size'),
    purchasePrice: purchase,
    salePrice: sale,
    stock: stock,
    imageBase64: null,
    createdAt: now ?? DateTime.now(),
    category: category.isEmpty ? 'Uncategorized' : category,
    subcategory: subcategory.isEmpty ? null : subcategory,
    rack: rack.isEmpty ? null : rack,
    gst: percents['gst'],
    discountReceived: percents['discountReceived'],
    sellingDiscount: percents['sellingDiscount'],
    margin: markup(sale),
    wholesalePrice: wholesale,
    wholesaleMargin: markup(wholesale),
  ));
}
