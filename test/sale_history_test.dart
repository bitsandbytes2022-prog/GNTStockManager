import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/sale_history.dart';
import 'package:inventory_manager/models/sale_model.dart';

SaleItem item(String id, String name, double qty, double price,
        {String size = '1"'}) =>
    SaleItem(
      productId: id,
      productName: name,
      productSize: size,
      purchasePrice: price * 0.8,
      salePrice: price,
      quantity: qty,
    );

Sale sale(List<SaleItem> items,
        {PaymentMethod method = PaymentMethod.cash,
        String? buyer,
        String? notes}) =>
    Sale(
      id: 's1',
      invoiceNumber: 42,
      items: items,
      totalAmount: items.fold(0.0, (t, i) => t + i.salePrice * i.quantity),
      createdAt: DateTime(2026, 12, 20, 10),
      paymentMethod: method,
      buyerName: buyer,
      notes: notes,
    );

void main() {
  test('nothing changed → no lines', () {
    final a = sale([item('e', 'Elbow', 10, 12)]);
    final b = sale([item('e', 'Elbow', 10, 12)]);
    expect(describeSaleChanges(a, b), isEmpty);
  });

  test('qty, price, added, removed and total are described', () {
    final before = sale([
      item('e', 'Elbow', 10, 12),
      item('t', 'Tee', 5, 18, size: '3/4"'),
      item('p', 'Plug', 2, 5),
    ]);
    final after = sale([
      item('e', 'Elbow', 12, 12),
      item('t', 'Tee', 5, 16, size: '3/4"'),
      item('s', 'Socket', 4, 9),
    ]);
    final lines = describeSaleChanges(before, after);
    expect(lines, contains('Elbow 1": qty 10 → 12'));
    expect(lines, contains('Tee 3/4": price ₹18 → ₹16'));
    expect(lines, contains('Added Socket 1" × 4 @ ₹9'));
    expect(lines, contains('Removed Plug 1" × 2'));
    expect(lines, contains('Total: ₹220 → ₹260'));
  });

  test('a line split into two of the same product is not a change', () {
    final before = sale([item('e', 'Elbow', 10, 12)]);
    final after = sale([item('e', 'Elbow', 6, 12), item('e', 'Elbow', 4, 12)]);
    expect(describeSaleChanges(before, after), isEmpty);
  });

  test('payment method, customer and notes are described', () {
    final before = sale([item('e', 'Elbow', 1, 12)], buyer: 'Ramesh');
    final after = sale([item('e', 'Elbow', 1, 12)],
        method: PaymentMethod.upi, buyer: 'Ramesh Kumar', notes: 'Deliver');
    final lines = describeSaleChanges(before, after);
    expect(lines, contains('Payment: Cash → UPI'));
    expect(lines, contains('Customer: Ramesh → Ramesh Kumar'));
    expect(lines, contains('Notes: — → Deliver'));
  });

  test('history round-trips and is never written by toFirestore', () {
    final entry = SaleHistoryEntry.fromMap(
        SaleHistoryEntry.now('payment', 'Payment ₹500', ['Due ₹900 → ₹400']));
    expect(entry.type, 'payment');
    expect(entry.changes, ['Due ₹900 → ₹400']);
    expect(sale([item('e', 'Elbow', 1, 12)]).toFirestore().containsKey('history'),
        isFalse);
  });
}
