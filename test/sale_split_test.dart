import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/sale_model.dart';
import 'package:inventory_manager/utils/sale_split.dart';

void main() {
  SaleItem item(String name, double qty, double price,
          {double? original, bool perFoot = false, double? units}) =>
      SaleItem(
        productId: name,
        productName: name,
        productSize: '',
        purchasePrice: price * 0.7,
        salePrice: price,
        quantity: qty,
        originalPrice: original,
        isPerFoot: perFoot,
        stockUnits: units,
      );

  test('whole lines move, untouched lines stay', () {
    final s = splitSaleLines(
        [item('Socket', 5, 15), item('Elbow', 2, 20), item('Tap', 1, 300)],
        {1: 2, 2: 1});
    expect(s.keep.map((i) => i.productName), ['Socket']);
    expect(s.moved.map((i) => i.productName), ['Elbow', 'Tap']);
    expect(s.movedTotal, 340);
  });

  test('part of a line moves and the rest stays', () {
    final s = splitSaleLines([item('Socket', 5, 15), item('Tap', 1, 300)], {0: 2});
    expect(s.keep.map((i) => '${i.productName} ${i.quantity}'),
        ['Socket 3.0', 'Tap 1.0']);
    expect(s.moved.single.quantity, 2);
    expect(s.movedTotal, 30);
  });

  test('per-foot pipe stock is shared in whole pipes', () {
    final s = splitSaleLines(
        [item('PVC', 30, 5, perFoot: true, units: 2), item('Tap', 1, 300)],
        {0: 12});
    expect(s.moved.single.stockUnits, 1); // 0.8 rounds to 1 pipe
    expect(s.keep.first.stockUnits, 1);
  });

  test('a discount follows the lines it was spread over', () {
    final s = splitSaleLines(
        [item('Socket', 4, 9, original: 10), item('Tap', 1, 300)], {0: 4});
    expect(s.movedDiscount, 4);
    expect(s.keptDiscount, isNull);
  });
}
