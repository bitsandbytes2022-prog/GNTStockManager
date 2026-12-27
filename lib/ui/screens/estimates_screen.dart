import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../models/estimate_model.dart';
import '../../models/product_model.dart';
import '../../models/sale_model.dart';
import '../../services/estimate_service.dart';
import '../../services/firebase_service.dart';
import '../theme/app_theme.dart';
import 'bill_preview_screen.dart';
import 'record_sale_screen.dart';

/// Saved estimates, newest first: reopen one to reprint it, turn it into a
/// sale when the customer buys, or delete it.
class EstimatesScreen extends StatefulWidget {
  const EstimatesScreen({super.key});

  @override
  State<EstimatesScreen> createState() => _EstimatesScreenState();
}

class _EstimatesScreenState extends State<EstimatesScreen> {
  late final Stream<List<Estimate>> _estimates = EstimateService().watch();
  final _money = NumberFormat.currency(locale: 'en_IN', symbol: '₹', decimalDigits: 0);
  String _search = '';
  bool _showConverted = true;

  bool _matches(Estimate e) {
    final q = _search.trim().toLowerCase();
    if (q.isEmpty) return true;
    return e.label.toLowerCase().contains(q) ||
        '${e.number}' == q ||
        (e.buyerName ?? '').toLowerCase().contains(q) ||
        (e.buyerPhone ?? '').contains(q) ||
        e.items.any((i) => i.productName.toLowerCase().contains(q));
  }

  /// The estimate's lines as bill lines, matched to today's products (for
  /// their sizes and photos); a product deleted since is stood in for from
  /// what the estimate saved.
  Future<List<BillLineItem>> _billLines(Estimate e) async {
    final products = await FirebaseService().getCachedProducts();
    final byId = {for (final p in products) p.id: p};
    return [
      for (final item in e.items)
        BillLineItem(
          product: byId[item.productId] ??
              Product(
                id: item.productId,
                name: item.productName,
                size: item.productSize,
                purchasePrice: item.purchasePrice,
                salePrice: item.salePrice,
                stock: 0,
                imageBase64: null,
                createdAt: e.createdAt,
              ),
          quantity: item.quantity,
          price: item.salePrice,
          originalPrice: item.originalPrice,
          isPerFoot: item.isPerFoot,
          unitCost: item.purchasePrice,
          stockUnits: item.effectiveStockUnits,
          // The saved name is exactly what was quoted (colour code, any
          // renamed label).
          displayName: item.productName,
          colorCode: item.colorCode,
          tintPrice: item.tintPrice,
          tintCost: item.tintCost,
          tintUnits: item.tintUnits,
          tintProductId: item.tintProductId,
        ),
    ];
  }

  Future<void> _open(Estimate e) async {
    final lines = await _billLines(e);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BillPreviewScreen(
          lineItems: lines,
          paymentMethod: 'Cash',
          notes: e.notes,
          isWholesale: e.isWholesale,
          partyId: e.partyId,
          buyerName: e.buyerName,
          buyerPhone: e.buyerPhone,
          buyerAddress: e.buyerAddress,
          discountAmount: e.discountAmount,
          isEstimate: true,
          readOnly: true,
          existingInvoiceNumber: e.number,
          savedEstimateId: e.id,
          onConvertToSale: (_) => _convert(e),
        ),
      ),
    );
  }

  Future<void> _convert(Estimate e) async {
    if (e.isConverted) {
      final again = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('${e.label} was already sold'),
          content: const Text(
              'It was turned into a sale before. Start another sale from it?'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Start sale')),
          ],
        ),
      );
      if (again != true || !mounted) return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => RecordSaleScreen(fromEstimate: e)),
    );
  }

  /// Opens the estimate in the cart to change items, prices, buyer or
  /// notes; saving updates the same estimate (same E-number).
  Future<void> _edit(Estimate e) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => RecordSaleScreen(fromEstimate: e, editEstimate: true)),
    );
  }

  Future<void> _delete(Estimate e) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${e.label}?'),
        content: const Text('The estimate is removed for good. Sales made '
            'from it stay as they are.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.stockOut),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await EstimateService().delete(e.id);
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not delete: $err'),
        backgroundColor: AppColors.stockOut,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.page,
      appBar: AppBar(title: const Text('Estimates')),
      body: StreamBuilder<List<Estimate>>(
        stream: _estimates,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text('Could not load estimates: ${snapshot.error}',
                    textAlign: TextAlign.center),
              ),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final all = snapshot.data!;
          if (all.isEmpty) return const _EmptyState();
          final shown = all
              .where((e) => (_showConverted || !e.isConverted) && _matches(e))
              .toList();
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              TextField(
                decoration: const InputDecoration(
                  hintText: 'Search by number, customer or item',
                  prefixIcon: Icon(Icons.search_rounded),
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onChanged: (v) => setState(() => _search = v),
              ),
              Row(
                children: [
                  Switch(
                    value: _showConverted,
                    onChanged: (v) => setState(() => _showConverted = v),
                  ),
                  const Text('Show ones already sold'),
                  const Spacer(),
                  Text('${shown.length} of ${all.length}',
                      style: const TextStyle(color: AppColors.textMuted)),
                ],
              ),
              for (final e in shown)
                _EstimateCard(
                  estimate: e,
                  money: _money,
                  onOpen: () => _open(e),
                  onConvert: () => _convert(e),
                  onEdit: () => _edit(e),
                  onDelete: () => _delete(e),
                ),
              if (shown.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: Text('No estimates match')),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _EstimateCard extends StatelessWidget {
  final Estimate estimate;
  final NumberFormat money;
  final VoidCallback onOpen;
  final VoidCallback onConvert;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _EstimateCard({
    required this.estimate,
    required this.money,
    required this.onOpen,
    required this.onConvert,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final e = estimate;
    final who = [
      if ((e.buyerName ?? '').isNotEmpty) e.buyerName!,
      if ((e.buyerPhone ?? '').isNotEmpty) e.buyerPhone!,
    ].join(' · ');
    final itemsText = e.items.take(3).map((i) => i.productName).join(', ') +
        (e.items.length > 3 ? ' +${e.items.length - 3} more' : '');
    return Card(
      margin: const EdgeInsets.only(top: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(e.label,
                      style: const TextStyle(
                          fontWeight: FontWeight.w700, fontSize: 15)),
                  const SizedBox(width: 8),
                  if (e.isWholesale) const _Tag('WHOLESALE', AppColors.blue),
                  if (e.isConverted)
                    _Tag('SOLD ${DateFormat('d MMM').format(e.convertedAt!)}',
                        AppColors.green),
                  const Spacer(),
                  Text(money.format(e.totalAmount),
                      style: const TextStyle(
                          fontWeight: FontWeight.w700, fontSize: 15)),
                  PopupMenuButton<String>(
                    onSelected: (v) => switch (v) {
                      'delete' => onDelete(),
                      'edit' => onEdit(),
                      _ => onConvert(),
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'edit', child: Text('Edit')),
                      PopupMenuItem(value: 'convert', child: Text('Convert to sale')),
                      PopupMenuItem(value: 'delete', child: Text('Delete')),
                    ],
                  ),
                ],
              ),
              Text(
                [
                  DateFormat('d MMM yyyy, h:mm a').format(e.createdAt),
                  if (who.isNotEmpty) who,
                ].join(' · '),
                style: const TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
              const SizedBox(height: 4),
              Text(
                '${e.items.length} item${e.items.length == 1 ? '' : 's'}: $itemsText',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
              Row(
                children: [
                  TextButton.icon(
                    onPressed: onOpen,
                    icon: const Icon(Icons.print_outlined, size: 18),
                    label: const Text('View / print'),
                  ),
                  TextButton.icon(
                    onPressed: onEdit,
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: const Text('Edit'),
                  ),
                  if (!e.isConverted)
                    TextButton.icon(
                      onPressed: onConvert,
                      icon: const Icon(Icons.point_of_sale_rounded, size: 18),
                      label: const Text('Convert to sale'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  final String text;
  final Color color;
  const _Tag(this.text, this.color);

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(right: 6),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 10, fontWeight: FontWeight.w700, color: color)),
      );
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) => const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.request_quote_outlined,
                  size: 56, color: AppColors.textMuted),
              SizedBox(height: 12),
              Text('No saved estimates yet',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              SizedBox(height: 6),
              Text(
                'In Create Sale, tap Preview → Generate Estimate, then Save '
                'Estimate (printing one saves it too).',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.textMuted),
              ),
            ],
          ),
        ),
      );
}
