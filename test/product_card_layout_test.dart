import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/models/product_model.dart';
import 'package:inventory_manager/ui/widgets/product_card.dart';
import 'package:inventory_manager/ui/theme/app_theme.dart';
import 'dart:io';
import 'package:flutter/services.dart';

Future<void> _loadFonts() async {
  ByteData bytes(String path) =>
      ByteData.view(File(path).readAsBytesSync().buffer);
  final inter = FontLoader('Inter');
  for (final w in [400, 500, 600, 700]) {
    inter.addFont(Future.value(bytes('assets/fonts/Inter-$w.ttf')));
  }
  await inter.load();
  final icons = FontLoader('MaterialIcons')
    ..addFont(Future.value(bytes(
        '/Users/amitkumar/Documents/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf')));
  await icons.load();
}

Product _p({String? rack, String? sub, String name = 'Asian Paints Apcolite Premium Gloss Enamel Brilliant White'}) =>
    Product(
      id: '1',
      name: name,
      size: '20 L',
      purchasePrice: 1000,
      salePrice: 1200,
      stock: 5,
      category: 'Paint',
      subcategory: sub,
      rack: rack,
      createdAt: DateTime(2026),
      imageBase64: null,
    );

void main() {
  setUpAll(_loadFonts);
  // Card sizes from the overflow log: info area 144.3 × 67.1 and 145.3 × 67.5.
  for (final (w, h) in [(168.3, 227.75), (169.3, 228.75)]) {
    for (final p in [
      _p(),
      _p(rack: 'A12'),
      _p(sub: 'Enamel'),
      _p(rack: 'B3', sub: 'Synthetic enamel long name'),
      _p(name: 'Pipe', rack: 'C1'),
    ]) {
      for (final purchase in [false]) {
        testWidgets('fits ${w}x$h rack=${p.rack} sub=${p.subcategory} cost=$purchase',
            (tester) async {
          await tester.pumpWidget(MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: w,
                  height: h,
                  child: ProductCard(
                    product: p,
                    onDelete: () {},
                    onTap: () {},
                    showPurchasePrice: purchase,
                  ),
                ),
              ),
            ),
          ));
          expect(tester.takeException(), isNull);
        });
      }
    }
  }
}
