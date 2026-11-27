import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/utils/product_field_parsing.dart';

void main() {
  test('a full row becomes a product with margins worked out', () {
    final r = parseNewProduct({
      'name': ' End Cap ',
      'size': '4 Inch',
      'category': 'Sanitary',
      'subcategory': 'PVC',
      'purchasePrice': '40',
      'salePrice': '70',
      'wholesalePrice': '50',
      'stock': '20',
      'gst': '18%',
    });
    final p = r.product!;
    expect(p.name, 'End Cap');
    expect(p.subcategory, 'PVC');
    expect(p.stock, 20);
    expect(p.gst, 18);
    expect(p.margin, 75);
    expect(p.wholesaleMargin, 25);
  });

  test('only name and prices are needed', () {
    final p = parseNewProduct(
        {'name': 'Teflon Tape', 'purchasePrice': '8', 'salePrice': '15'}).product!;
    expect(p.category, 'Uncategorized');
    expect(p.size, '');
    expect(p.stock, 0);
    expect(p.wholesalePrice, isNull);
    expect(p.subcategory, isNull);
  });

  test('missing or bad values give a reason instead of a product', () {
    expect(parseNewProduct({'name': 'X', 'salePrice': '5'}).error,
        contains('Purchase Price'));
    expect(parseNewProduct({'purchasePrice': '1', 'salePrice': '2'}).error,
        contains('Product Name'));
    expect(
        parseNewProduct({'name': 'X', 'purchasePrice': 'abc', 'salePrice': '2'})
            .error,
        contains('Invalid Purchase Price'));
    expect(
        parseNewProduct({
          'name': 'X',
          'purchasePrice': '1',
          'salePrice': '2',
          'stock': 'lots',
        }).error,
        contains('Invalid Stock'));
  });

  test('duplicate check ignores case and extra spaces', () {
    expect(productIdentityKey('END  CAP', '4 inch'),
        productIdentityKey('End Cap', ' 4 Inch'));
    expect(productIdentityKey('End Cap', '3 Inch'),
        isNot(productIdentityKey('End Cap', '4 Inch')));
  });
}
