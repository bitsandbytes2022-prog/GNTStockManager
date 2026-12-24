import '../models/sale_model.dart';
import 'quantity.dart';

/// A sale's lines divided between the bill that stays and a new bill.
class SaleSplit {
  final List<SaleItem> keep;
  final List<SaleItem> moved;

  const SaleSplit(this.keep, this.moved);

  static double _total(List<SaleItem> items) =>
      items.fold(0, (s, i) => s + i.total);

  /// The flat discount spread over [items] (their rate before the discount
  /// minus the rate charged), or null when none.
  static double? _discount(List<SaleItem> items) {
    final d = items.fold<double>(
        0,
        (s, i) => i.originalPrice == null
            ? s
            : s + (i.originalPrice! - i.salePrice) * i.quantity);
    return d > 0.005 ? double.parse(d.toStringAsFixed(2)) : null;
  }

  double get movedTotal => _total(moved);
  double? get keptDiscount => _discount(keep);
  double? get movedDiscount => _discount(moved);
}

/// Splits [items], moving [moveQty] (line index → quantity) of each line to
/// a new bill. Moving a line's whole quantity moves the line; moving part
/// of it leaves the rest behind as its own line. Stock units (whole pipes
/// for per-foot lines) are shared in proportion, whole pipes staying whole.
SaleSplit splitSaleLines(List<SaleItem> items, Map<int, double> moveQty) {
  final keep = <SaleItem>[];
  final moved = <SaleItem>[];
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    final q = roundQty((moveQty[i] ?? 0).clamp(0, item.quantity));
    if (q <= 0) {
      keep.add(item);
    } else if (q >= item.quantity) {
      moved.add(item);
    } else {
      double? share(double qty) {
        final units = item.stockUnits;
        if (units == null) return null;
        final part = units * qty / item.quantity;
        return item.isWholeUnitLoose ? part.roundToDouble() : roundQty(part);
      }

      final movedUnits = share(q);
      moved.add(item.copyWith(quantity: q, stockUnits: movedUnits));
      keep.add(item.copyWith(
        quantity: roundQty(item.quantity - q),
        stockUnits: item.stockUnits == null
            ? null
            : roundQty(item.stockUnits! - movedUnits!),
      ));
    }
  }
  return SaleSplit(keep, moved);
}
