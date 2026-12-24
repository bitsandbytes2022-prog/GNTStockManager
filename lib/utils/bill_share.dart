import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/sale_model.dart';
import '../ui/screens/ledger_screen.dart' show formatLedgerAmount;

/// [sale] as a WhatsApp message: items, total, and what's still due.
String billWhatsAppMessage(Sale sale) {
  String rs(double v) => formatLedgerAmount(v);
  const maxLines = 40;
  final b = StringBuffer()
    ..writeln('*Guru Nanak Traders*')
    ..writeln('Bill #${sale.invoiceNumber} · '
        '${DateFormat('d MMM yyyy').format(sale.createdAt)}');
  if (sale.buyerName?.isNotEmpty ?? false) b.writeln(sale.buyerName);
  b.writeln();
  for (var i = 0; i < sale.items.length && i < maxLines; i++) {
    final item = sale.items[i];
    final size = item.productSize.trim().isEmpty ||
            item.productSize == 'Custom Item'
        ? ''
        : ' (${item.productSize})';
    b.writeln('${i + 1}. ${item.productName}$size — '
        '${item.qtyLabel} × ${rs(item.salePrice)} = '
        '${rs(item.salePrice * item.quantity)}');
  }
  if (sale.items.length > maxLines) {
    b.writeln('…and ${sale.items.length - maxLines} more items');
  }
  b
    ..writeln()
    ..writeln('*Total: ${rs(sale.totalAmount)}*');
  if (sale.isCredit && !sale.isFullyPaid) {
    if (sale.amountPaid > 0) b.writeln('Paid: ${rs(sale.amountPaid)}');
    b.writeln('*Due: ${rs(sale.amountDue)}*');
  }
  b.write('Thank you!');
  return b.toString();
}

/// [phone] as WhatsApp wants it: digits only, with India's 91 in front of
/// a 10-digit number. Empty when there's no number.
String whatsAppNumber(String? phone) {
  var digits = (phone ?? '').replaceAll(RegExp(r'\D'), '');
  if (digits.length == 11 && digits.startsWith('0')) digits = digits.substring(1);
  if (digits.length == 10) digits = '91$digits';
  return digits;
}

/// Open WhatsApp with [sale] typed out, to the buyer's number when the sale
/// has one (otherwise WhatsApp asks who to send it to).
Future<void> sendBillOnWhatsApp(BuildContext context, Sale sale) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final uri = Uri.parse('https://wa.me/${whatsAppNumber(sale.buyerPhone)}'
      '?text=${Uri.encodeComponent(billWhatsAppMessage(sale))}');
  bool opened = false;
  try {
    opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {}
  if (!opened) {
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('Could not open WhatsApp'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }
}
