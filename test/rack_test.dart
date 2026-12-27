import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/product_model.dart';
import 'package:inventory_manager/utils/product_field_parsing.dart';
import 'package:inventory_manager/utils/product_search.dart';

Product _p(String id, String name, {String size = '', String? rack}) => Product(
      id: id,
      name: name,
      size: size,
      purchasePrice: 10,
      salePrice: 12,
      stock: 5,
      imageBase64: null,
      createdAt: DateTime(2026),
      rack: rack,
    );

void main() {
  test('rack is typed any way', () {
    for (final typed in ['A3', 'a3', 'a-3', 'rack a3', 'Rack A 3', 'r a3']) {
      expect(Product.rackKey(typed), 'A3', reason: typed);
    }
    expect(Product.rackKey('Rack 5'), '5');
    expect(Product.rackKey('5'), '5');
  });

  test('searching a rack lists what is in it first', () {
    final products = [
      _p('1', 'Elbow', size: '1"', rack: 'B2'),
      _p('2', 'A3 Bracket'),
      _p('3', 'Tee', size: '1"', rack: 'A3'),
      _p('4', 'Socket', rack: 'a-3'),
    ];
    final found = searchProducts(products, 'rack a3').map((p) => p.id).toList();
    expect(found.take(2).toSet(), {'3', '4'});
    expect(found, isNot(contains('1')));
  });

  test('a product saved without a rack does not wipe a stored one', () {
    expect(_p('1', 'Elbow').toMap().containsKey('rack'), isFalse);
    expect(_p('1', 'Elbow', rack: '').toMap()['rack'], '');
    expect(_p('1', 'Elbow', rack: 'A3').toMap()['rack'], 'A3');
  });

  test('bulk edits keep the rack, and can set or clear it', () {
    final original = _p('1', 'Elbow', rack: 'A3');
    expect(mergeProductFields(original, {'stock': 9}).rack, 'A3');
    expect(mergeProductFields(original, {'rack': ' B1 '}).rack, 'B1');
    expect(mergeProductFields(original, {'rack': ''}).rack, '');
  });

  test('rack reads back from Firestore, blank as none', () {
    expect(Product.fromMap({'name': 'x', 'rack': ' C4 '}, 'id').rack, 'C4');
    expect(Product.fromMap({'name': 'x', 'rack': ''}, 'id').rack, isNull);
  });
}
