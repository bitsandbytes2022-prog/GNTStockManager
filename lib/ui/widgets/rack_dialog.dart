import 'package:flutter/material.dart';

import '../../models/product_model.dart';
import '../../services/firebase_service.dart';
import '../theme/app_theme.dart';

/// Every rack used so far, sorted ("A1", "A2", … "B1"), for quick picking.
List<String> knownRacks(Iterable<Product> products) {
  final byKey = <String, String>{};
  for (final p in products) {
    final rack = p.rack?.trim() ?? '';
    if (rack.isEmpty) continue;
    byKey.putIfAbsent(Product.rackKey(rack), () => rack);
  }
  final racks = byKey.values.toList()
    ..sort((a, b) => _naturalCompare(Product.rackKey(a), Product.rackKey(b)));
  return racks;
}

/// "A2" before "A10".
int _naturalCompare(String a, String b) {
  final re = RegExp(r'(\d+|\D+)');
  final pa = re.allMatches(a).map((m) => m[0]!).toList();
  final pb = re.allMatches(b).map((m) => m[0]!).toList();
  for (var i = 0; i < pa.length && i < pb.length; i++) {
    final na = int.tryParse(pa[i]);
    final nb = int.tryParse(pb[i]);
    final c = na != null && nb != null ? na.compareTo(nb) : pa[i].compareTo(pb[i]);
    if (c != 0) return c;
  }
  return pa.length.compareTo(pb.length);
}

/// Small chip showing a product's rack, e.g. "📍 A3".
class RackTag extends StatelessWidget {
  final String rack;
  final double fontSize;
  const RackTag(this.rack, {super.key, this.fontSize = 10});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF0F766E).withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.place_outlined,
              size: fontSize + 1, color: const Color(0xFF0F766E)),
          const SizedBox(width: 2),
          Text(
            rack,
            style: TextStyle(
              fontSize: fontSize,
              height: 1.3,
              fontWeight: FontWeight.w700,
              color: const Color(0xFF0F766E),
            ),
          ),
        ],
      ),
    );
  }
}

/// Asks where [product] sits and saves it. Returns the new rack ('' when
/// cleared), or null when cancelled.
Future<String?> showRackDialog(
  BuildContext context,
  Product product, {
  required Iterable<Product> allProducts,
}) async {
  final controller = TextEditingController(text: product.rack ?? '');
  controller.selection =
      TextSelection(baseOffset: 0, extentOffset: controller.text.length);
  final racks = knownRacks(allProducts);
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Rack for ${product.name} ${product.size}'.trim()),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'Rack / location',
                hintText: 'e.g. A3, Rack 5, Godown top',
                prefixIcon: Icon(Icons.place_outlined),
              ),
              onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
            ),
            if (racks.isNotEmpty) ...[
              const SizedBox(height: 12),
              const Text('Used so far',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 140),
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final r in racks)
                        ActionChip(
                          label: Text(r),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.pop(ctx, r),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if ((product.rack ?? '').isNotEmpty)
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: const Text('Clear'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, controller.text.trim()),
          child: const Text('Save'),
        ),
      ],
    ),
  );
  controller.dispose();
  if (result == null) return null;
  if (result == (product.rack ?? '')) return result;
  try {
    await FirebaseService().setRack(product.id, result);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(result.isEmpty
            ? 'Rack cleared for ${product.name}'
            : '${product.name} is in rack $result'),
        duration: const Duration(seconds: 2),
      ));
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not save rack: $e'),
        backgroundColor: Colors.red,
      ));
    }
    return null;
  }
  return result;
}
