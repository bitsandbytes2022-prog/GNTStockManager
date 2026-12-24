import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../utils/upi.dart';
import '../theme/app_theme.dart';

/// A QR code the customer scans with any UPI app (GPay, PhonePe, Paytm…)
/// to pay [amount] to the shop. The amount can be changed, e.g. for a part
/// payment on credit.
Future<void> showUpiQrDialog(BuildContext context, double amount) =>
    showDialog(
      context: context,
      builder: (_) => _UpiQrDialog(amount: amount),
    );

class _UpiQrDialog extends StatefulWidget {
  final double amount;

  const _UpiQrDialog({required this.amount});

  @override
  State<_UpiQrDialog> createState() => _UpiQrDialogState();
}

class _UpiQrDialogState extends State<_UpiQrDialog> {
  late final TextEditingController _amountController;
  late double _amount;

  @override
  void initState() {
    super.initState();
    _amount = (widget.amount * 100).roundToDouble() / 100;
    _amountController = TextEditingController(
        text: _amount == _amount.roundToDouble()
            ? _amount.toStringAsFixed(0)
            : _amount.toStringAsFixed(2));
  }

  @override
  void dispose() {
    _amountController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Text('Pay by UPI',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.border),
                ),
                child: _amount > 0
                    ? QrImageView(
                        data: upiPayLink(_amount),
                        size: 240,
                        backgroundColor: Colors.white,
                      )
                    : const SizedBox(
                        width: 240,
                        height: 240,
                        child: Center(child: Text('Enter an amount')),
                      ),
              ),
              const SizedBox(height: 12),
              const Text(kShopUpiName,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const SelectableText(kShopUpiId,
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              const SizedBox(height: 16),
              TextField(
                controller: _amountController,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                textAlign: TextAlign.center,
                style:
                    const TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
                decoration: InputDecoration(
                  prefixText: '₹ ',
                  labelText: 'Amount',
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10)),
                ),
                onChanged: (v) =>
                    setState(() => _amount = double.tryParse(v) ?? 0),
              ),
              const SizedBox(height: 8),
              const Text(
                'Scan with GPay, PhonePe, Paytm or any UPI app',
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
