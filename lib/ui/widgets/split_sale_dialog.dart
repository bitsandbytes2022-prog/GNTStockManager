import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/sale_model.dart';
import '../../utils/quantity.dart';
import '../../utils/sale_split.dart';
import '../theme/app_theme.dart';

/// Picks which items of [sale] move to a new bill, and how many of each.
/// Returns line index → quantity to move, or null when cancelled.
Future<Map<int, double>?> showSplitSaleDialog(BuildContext context, Sale sale) =>
    showDialog<Map<int, double>>(
      context: context,
      builder: (_) => _SplitSaleDialog(sale: sale),
    );

class _SplitSaleDialog extends StatefulWidget {
  final Sale sale;
  const _SplitSaleDialog({required this.sale});

  @override
  State<_SplitSaleDialog> createState() => _SplitSaleDialogState();
}

class _SplitSaleDialogState extends State<_SplitSaleDialog> {
  /// Line index → quantity to move; absent means it stays.
  final Map<int, double> _move = {};
  late final List<TextEditingController> _qty = [
    for (final i in widget.sale.items)
      TextEditingController(text: formatQty(i.quantity)),
  ];

  @override
  void dispose() {
    for (final c in _qty) {
      c.dispose();
    }
    super.dispose();
  }

  void _toggle(int i, bool on) {
    setState(() {
      if (on) {
        _move[i] = parseQty(_qty[i].text) ?? widget.sale.items[i].quantity;
      } else {
        _move.remove(i);
      }
    });
  }

  void _setQty(int i, String text) {
    final item = widget.sale.items[i];
    final q = parseQty(text);
    setState(() {
      if (q == null || q <= 0) {
        _move.remove(i);
      } else {
        _move[i] = q > item.quantity ? item.quantity : q;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final sale = widget.sale;
    final split = splitSaleLines(sale.items, _move);
    final movedTotal = split.movedTotal;
    final keptTotal = sale.totalAmount - movedTotal;
    final canSplit = split.moved.isNotEmpty && split.keep.isNotEmpty;
    String money(double v) => '₹${v.toStringAsFixed(2)}';

    return AlertDialog(
      title: Text('Split invoice #${sale.invoiceNumber}'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Tick the items to move to a new bill. For an item with more '
              'than one, you can move just some of them. Stock is not '
              'changed.',
              style: TextStyle(fontSize: 13, color: AppColors.textMuted),
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: sale.items.length,
                itemBuilder: (context, i) {
                  final item = sale.items[i];
                  final on = _move.containsKey(i);
                  final canPart = item.quantity > 1 || item.quantity % 1 != 0;
                  return CheckboxListTile(
                    value: on,
                    onChanged: (v) => _toggle(i, v ?? false),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(
                      item.productSize.isEmpty
                          ? item.productName
                          : '${item.productName} (${item.productSize})',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                        '${item.qtyLabel} × ${money(item.salePrice)} = ${money(item.total)}'),
                    secondary: on && canPart
                        ? SizedBox(
                            width: 76,
                            child: TextField(
                              controller: _qty[i],
                              textAlign: TextAlign.center,
                              keyboardType:
                                  const TextInputType.numberWithOptions(decimal: true),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(
                                    RegExp(r'^\d{0,5}([.,]\d{0,3})?')),
                              ],
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: 'Move',
                                helperText: 'of ${formatQty(item.quantity)}',
                                border: const OutlineInputBorder(),
                              ),
                              onChanged: (t) => _setQty(i, t),
                            ),
                          )
                        : null,
                  );
                },
              ),
            ),
            const Divider(),
            _TotalRow('Stays on #${sale.invoiceNumber}', money(keptTotal)),
            _TotalRow('New bill', money(movedTotal), bold: true),
            if (sale.isCredit)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Credit sale: payments already received stay on the original '
                  'bill; the new bill starts unpaid.',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: canSplit ? () => Navigator.pop(context, Map.of(_move)) : null,
          icon: const Icon(Icons.call_split_rounded, size: 18),
          label: Text(split.moved.isEmpty
              ? 'Pick items to move'
              : split.keep.isEmpty
                  ? 'Leave something on this bill'
                  : 'Split into new bill'),
        ),
      ],
    );
  }
}

class _TotalRow extends StatelessWidget {
  final String label;
  final String value;
  final bool bold;
  const _TotalRow(this.label, this.value, {this.bold = false});

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
        fontSize: 14, fontWeight: bold ? FontWeight.w700 : FontWeight.normal);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [Text(label, style: style), Text(value, style: style)],
      ),
    );
  }
}
