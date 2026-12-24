import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/sale_model.dart';
import 'package:inventory_manager/utils/sale_search.dart';

SaleItem _item(String name, String size) => SaleItem(
      productId: name,
      productName: name,
      productSize: size,
      purchasePrice: 1,
      salePrice: 2,
      quantity: 1,
    );

Sale _sale(int no, String? buyer, List<SaleItem> items,
        {String? phone, String? plumber}) =>
    Sale(
      id: '$no',
      invoiceNumber: no,
      items: items,
      totalAmount: 10,
      buyerName: buyer,
      buyerPhone: phone,
      referrerName: plumber,
    );

void main() {
  final ramesh = _sale(
    101,
    'Ramesh Kumar',
    [_item('Elbow', '1 Inch'), _item('Elbow', '3/4 Inch'), _item('Tee', '1 Inch')],
    phone: '98765 43210',
    plumber: 'Sonu',
  );
  final other = _sale(102, 'Suresh', [_item('Elbow', '1 Inch')]);

  test('buyer name alone', () {
    expect(matchSaleSearch(ramesh, 'rames')?.byPerson, isTrue);
    expect(matchSaleSearch(other, 'rames'), isNull);
  });

  test('buyer and item together', () {
    final m = matchSaleSearch(ramesh, 'ramesh elbow 1');
    expect(m, isNotNull);
    expect(m!.byPerson, isTrue);
    expect(m.itemQuery, 'elbow 1');
    expect(m.items.map((i) => i.productSize), ['1 Inch']);
    // Suresh's bill has the elbow but isn't Ramesh's.
    expect(matchSaleSearch(other, 'ramesh elbow 1'), isNull);
  });

  test('item first, then name, in any order', () {
    expect(matchSaleSearch(ramesh, 'tee kumar')?.items.length, 1);
  });

  test('item alone', () {
    expect(matchSaleSearch(ramesh, 'elbow')?.items.length, 2);
    expect(matchSaleSearch(other, 'elbow')?.items.length, 1);
    expect(matchSaleSearch(ramesh, 'coupler'), isNull);
  });

  test('plumber name and item', () {
    expect(matchSaleSearch(ramesh, 'sonu tee')?.items.length, 1);
  });

  test('bill number and phone', () {
    expect(matchSaleSearch(ramesh, '101')?.byPerson, isTrue);
    expect(matchSaleSearch(ramesh, '#101 tee')?.items.length, 1);
    expect(matchSaleSearch(ramesh, '43210'), isNotNull);
    expect(matchSaleSearch(ramesh, '9876543210 elbow')?.items.length, 2);
  });

  test('a buyer name beats a painter of the same name', () {
    final manohar = _sale(201, 'Manohar', [_item('Roller', '9 Inch')]);
    final viaPainter =
        _sale(202, 'Raju', [_item('Roller', '9 Inch')], plumber: 'Manohar');
    final plain = _sale(203, null, [_item('Roller', '4 Inch')]);
    final found = searchSales([manohar, viaPainter, plain], 'manohar roller');
    expect(found.results.map((r) => r.$1.invoiceNumber), [201]);
    // No buyer called Sonu: the plumber is searched instead.
    final sonu = searchSales([ramesh, other], 'sonu tee');
    expect(sonu.results.map((r) => r.$1.invoiceNumber), [101]);
  });
}
