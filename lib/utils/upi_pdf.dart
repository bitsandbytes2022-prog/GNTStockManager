import 'package:pdf/widgets.dart' as pw;

import 'upi.dart';

/// UPI "scan to pay" QR for printed bills. Any UPI app that scans it opens
/// with the shop and [amount] filled in.

/// A4 bill: QR on the left, amount and UPI ID beside it.
pw.Widget upiQrPdfSection(double amount, pw.BoxDecoration decoration,
    {String? note}) {
  return pw.Container(
    width: double.infinity,
    decoration: decoration,
    padding: const pw.EdgeInsets.all(8),
    child: pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.BarcodeWidget(
          barcode: pw.Barcode.qrCode(),
          data: upiPayLink(amount, note: note),
          width: 72,
          height: 72,
        ),
        pw.SizedBox(width: 12),
        pw.Expanded(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text('Scan to pay with any UPI app',
                  style: pw.TextStyle(
                      fontSize: 10, fontWeight: pw.FontWeight.bold)),
              pw.SizedBox(height: 3),
              pw.Text('Amount: INR ${amount.toStringAsFixed(2)}',
                  style: pw.TextStyle(
                      fontSize: 11, fontWeight: pw.FontWeight.bold)),
              pw.SizedBox(height: 3),
              pw.Text('UPI ID: $kShopUpiId',
                  style: const pw.TextStyle(fontSize: 9)),
              pw.Text(kShopUpiName, style: const pw.TextStyle(fontSize: 9)),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Thermal receipt: a centred QR with the amount and UPI ID under it.
List<pw.Widget> upiQrThermalLines(double amount, {String? note}) {
  return [
    pw.Center(
      child: pw.Text('Scan to pay (UPI)',
          style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
    ),
    pw.SizedBox(height: 3),
    pw.Center(
      child: pw.BarcodeWidget(
        barcode: pw.Barcode.qrCode(),
        data: upiPayLink(amount, note: note),
        width: 90,
        height: 90,
      ),
    ),
    pw.SizedBox(height: 3),
    pw.Center(
      child: pw.Text('INR ${amount.toStringAsFixed(2)}',
          style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold)),
    ),
    pw.Center(
      child: pw.Text(kShopUpiId, style: const pw.TextStyle(fontSize: 8)),
    ),
  ];
}
