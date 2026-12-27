import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/ui/widgets/single_snack_messenger.dart';

void main() {
  Widget app(void Function(BuildContext) onTap) => MaterialApp(
        builder: (context, child) => SingleSnackMessenger(child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => onTap(context),
              child: const Text('go'),
            ),
          ),
        ),
      );

  testWidgets('a new snackbar replaces the old one instead of queueing',
      (tester) async {
    await tester.pumpWidget(app((context) {
      final m = ScaffoldMessenger.of(context);
      m.showSnackBar(const SnackBar(content: Text('first')));
      m.showSnackBar(const SnackBar(content: Text('second')));
      m.showSnackBar(const SnackBar(content: Text('third')));
    }));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('third'), findsOneWidget);
    expect(find.text('first'), findsNothing);
    expect(find.text('second'), findsNothing);

    // After it times out nothing else pops up behind it.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a snackbar with a button still closes by itself',
      (tester) async {
    await tester.pumpWidget(app((context) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('saved'),
        action: SnackBarAction(label: 'UNDO', onPressed: () {}),
      ));
    }));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    expect(find.text('saved'), findsNothing);
  });
}
