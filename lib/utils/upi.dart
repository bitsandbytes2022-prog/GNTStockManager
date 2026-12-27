/// The shop's UPI ID, shown as a QR code at checkout.
const String kShopUpiId = 'paytm.s1umvvh@pty';
const String kShopUpiName = 'Guru Nanak Traders';

/// A UPI payment link for [amount] — any UPI app scanning its QR opens with
/// the shop and amount filled in. [note] shows in the payer's app.
String upiPayLink(double amount, {String? note}) {
  final params = <String, String>{
    'pa': kShopUpiId,
    'pn': kShopUpiName,
    'am': amount.toStringAsFixed(2),
    'cu': 'INR',
    if (note != null && note.isNotEmpty) 'tn': note,
  };
  final query = params.entries
      // Keep "@" as is: some UPI apps don't decode "%40" in the UPI ID.
      .map((e) =>
          '${e.key}=${Uri.encodeComponent(e.value).replaceAll('%40', '@')}')
      .join('&');
  return 'upi://pay?$query';
}
