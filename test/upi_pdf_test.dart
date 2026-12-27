import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_manager/utils/upi.dart';
import 'package:inventory_manager/utils/upi_pdf.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

void main() {
  test('UPI QR renders on A4 and thermal receipts', () async {
    final doc = pw.Document();
    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4,
      build: (_) => upiQrPdfSection(
          1250.5, pw.BoxDecoration(border: pw.Border.all()),
          note: 'Bill 42'),
    ));
    doc.addPage(pw.Page(
      pageFormat: const PdfPageFormat(48 * PdfPageFormat.mm, 200 * PdfPageFormat.mm),
      build: (_) => pw.Column(children: upiQrThermalLines(99, note: 'Bill 42')),
    ));
    final bytes = await doc.save();
    expect(bytes.length, greaterThan(1000));
  });

  test('UPI link carries the amount and bill note', () {
    final link = upiPayLink(1250.5, note: 'Bill 42');
    expect(link, contains('pa=$kShopUpiId'));
    expect(link, contains('am=1250.50'));
    expect(link, contains('tn=Bill%2042'));
  });
}
