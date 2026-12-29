import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/credit_note_model.dart';

void main() {
  final now = DateTime.now();
  CreditNoteScheme scheme({
    List<CreditNoteItem> items = const [],
    double credit = 0,
    DateTime? expected,
    DateTime? received,
    double? receivedAmount,
  }) =>
      CreditNoteScheme(
        id: 'x',
        billDate: now,
        billAmount: items.fold(0, (s, i) => s + i.billTotal),
        items: items,
        creditAmount: credit,
        expectedDate: expected,
        receivedDate: received,
        receivedAmount: receivedAmount,
        createdAt: now,
      );

  test('per-item net rate gives the credit', () {
    const i = CreditNoteItem(name: 'Bucket', quantity: 10, billRate: 1000, netRate: 975);
    expect(i.credit, 250);
    expect(scheme(items: [i], credit: 250).effectiveRate(i), 975);
  });

  test('total credit is shared over items without a net rate', () {
    const a = CreditNoteItem(name: 'A', quantity: 2, billRate: 500);
    const b = CreditNoteItem(name: 'B', quantity: 1, billRate: 1000);
    final s = scheme(items: [a, b], credit: 200); // 10% of 2000
    expect(s.effectiveRate(a), closeTo(450, 0.001));
    expect(s.effectiveRate(b), closeTo(900, 0.001));
    expect(s.creditPercent, closeTo(10, 0.001));
  });

  test('status follows dates', () {
    expect(scheme(expected: now.subtract(const Duration(days: 2))).status,
        CreditNoteStatus.overdue);
    expect(scheme(expected: now.add(const Duration(days: 3))).status,
        CreditNoteStatus.dueSoon);
    expect(scheme(expected: now.add(const Duration(days: 30))).status,
        CreditNoteStatus.pending);
    expect(scheme().status, CreditNoteStatus.pending);
    final got = scheme(credit: 500, received: now, receivedAmount: 450);
    expect(got.status, CreditNoteStatus.received);
    expect(got.shortfall, 50);
  });

  test('map round trip and received/pending', () {
    const i = CreditNoteItem(productId: 'p1', name: 'Pipe', size: '1"', quantity: 5, billRate: 100, netRate: 90);
    final s = scheme(items: [i], credit: 50, expected: DateTime(2027, 2, 1));
    final back = CreditNoteScheme.fromMap('x', s.toMap());
    expect(back.items.single.netRate, 90);
    expect(back.items.single.productId, 'p1');
    expect(back.expectedDate, DateTime(2027, 2, 1));
    final r = back.markReceived(amount: 50, date: now, number: 'CN7');
    expect(r.isReceived, isTrue);
    expect(r.creditNoteNumber, 'CN7');
    expect(r.markPending().isReceived, isFalse);
    expect(creditNoteFollowUpMessage(s), contains('Pipe · 1"'));
  });
}
