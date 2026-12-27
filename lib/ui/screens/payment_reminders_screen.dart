import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/sale_model.dart';
import '../../services/payment_reminder_service.dart';
import '../../utils/bill_share.dart';
import '../../utils/upi.dart';
import '../theme/app_theme.dart';
import 'ledger_screen.dart' show formatLedgerAmount;

/// WhatsApp text asking [sale]'s buyer for what is still due.
String paymentReminderMessage(Sale sale) {
  final due = sale.isCredit ? sale.amountDue : sale.totalAmount;
  final name = sale.buyerName?.trim() ?? '';
  final b = StringBuffer()
    ..writeln(name.isEmpty ? 'Namaste ji,' : 'Namaste $name ji,')
    ..writeln()
    ..writeln('This is a gentle reminder from *Guru Nanak Traders*.')
    ..writeln('*${formatLedgerAmount(due)}* is pending for bill '
        '#${sale.invoiceNumber} dated '
        '${DateFormat('d MMM yyyy').format(sale.createdAt)}.');
  if (sale.isCredit && sale.amountPaid > 0) {
    b.writeln('(Bill ${formatLedgerAmount(sale.totalAmount)}, paid '
        '${formatLedgerAmount(sale.amountPaid)})');
  }
  b
    ..writeln()
    ..writeln('You can pay by UPI to *$kShopUpiId*.')
    ..write('Thank you!');
  return b.toString();
}

/// Sales put on the list to remind customers about pending amounts:
/// WhatsApp or call them, record a payment, and take them off once paid.
class PaymentRemindersScreen extends StatefulWidget {
  /// Opens the sales list's "Record Payment" for [sale].
  final Future<void> Function(Sale sale)? onRecordPayment;

  /// Opens the sale's details.
  final void Function(Sale sale)? onOpenSale;

  const PaymentRemindersScreen(
      {super.key, this.onRecordPayment, this.onOpenSale});

  @override
  State<PaymentRemindersScreen> createState() => _PaymentRemindersScreenState();
}

enum _Sort { oldest, biggestDue, leastReminded }

class _PaymentRemindersScreenState extends State<PaymentRemindersScreen> {
  final _service = PaymentReminderService();
  StreamSubscription<Map<String, PaymentReminder>>? _sub;
  Map<String, PaymentReminder> _reminders = {};
  final Map<String, Sale?> _sales = {}; // null = bill no longer exists
  bool _loading = true;
  _Sort _sort = _Sort.oldest;

  @override
  void initState() {
    super.initState();
    _sub = _service.watch().listen((r) {
      _reminders = r;
      _loadSales();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _loadSales({bool all = false}) async {
    final ids = _reminders.keys
        .where((id) => all || !_sales.containsKey(id))
        .toList();
    final docs = await Future.wait(ids.map((id) =>
        FirebaseFirestore.instance.collection('sales').doc(id).get()));
    for (final d in docs) {
      _sales[d.id] = d.exists ? Sale.fromFirestore(d) : null;
    }
    if (mounted) setState(() => _loading = false);
  }

  double _dueOf(Sale s) => s.isCredit ? s.amountDue : 0;

  bool _isPaid(Sale? s) => s != null && s.isCredit && s.isFullyPaid;

  Future<void> _whatsApp(Sale sale) async {
    final uri = Uri.parse('https://wa.me/${whatsAppNumber(sale.buyerPhone)}'
        '?text=${Uri.encodeComponent(paymentReminderMessage(sale))}');
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (opened) {
      await _service.markReminded(sale.id);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open WhatsApp')));
    }
  }

  Future<void> _call(Sale sale) async {
    final phone = (sale.buyerPhone ?? '').replaceAll(RegExp(r'[^\d+]'), '');
    if (phone.isEmpty) return;
    final ok = await launchUrl(Uri.parse('tel:$phone'));
    if (ok) await _service.markReminded(sale.id);
  }

  Future<void> _editNote(PaymentReminder r) async {
    final controller = TextEditingController(text: r.note);
    final note = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Note'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(
              hintText: 'e.g. Said he will pay on Saturday'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: const Text('Save')),
        ],
      ),
    );
    controller.dispose();
    if (note != null) await _service.setNote(r.saleId, note);
  }

  Future<void> _recordPayment(Sale sale) async {
    await widget.onRecordPayment?.call(sale);
    _sales.remove(sale.id);
    await _loadSales();
    final updated = _sales[sale.id];
    if (!mounted || !_isPaid(updated)) return;
    // Fully paid now: offer to take it off the list.
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Bill #${sale.invoiceNumber} is fully paid'),
      action: SnackBarAction(
          label: 'Remove from list', onPressed: () => _service.remove(sale.id)),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final entries = [
      for (final r in _reminders.values) (r, _sales[r.saleId]),
    ];
    int order((PaymentReminder, Sale?) a, (PaymentReminder, Sale?) b) {
      // Paid / deleted bills go last.
      final da = a.$2 == null || _isPaid(a.$2) ? 1 : 0;
      final db = b.$2 == null || _isPaid(b.$2) ? 1 : 0;
      if (da != db) return da - db;
      final sa = a.$2, sb = b.$2;
      if (sa == null || sb == null) return 0;
      switch (_sort) {
        case _Sort.oldest:
          return sa.createdAt.compareTo(sb.createdAt);
        case _Sort.biggestDue:
          return _dueOf(sb).compareTo(_dueOf(sa));
        case _Sort.leastReminded:
          final la = a.$1.lastRemindedAt ?? DateTime(2000);
          final lb = b.$1.lastRemindedAt ?? DateTime(2000);
          return la.compareTo(lb);
      }
    }

    entries.sort(order);
    final pending = entries.where((e) => e.$2 != null && !_isPaid(e.$2));
    final totalDue =
        pending.fold<double>(0, (sum, e) => sum + _dueOf(e.$2!));

    return Scaffold(
      backgroundColor: AppColors.page,
      appBar: AppBar(
        title: const Text('Payment reminders'),
        actions: [
          PopupMenuButton<_Sort>(
            icon: const Icon(Icons.sort),
            tooltip: 'Sort',
            initialValue: _sort,
            onSelected: (s) => setState(() => _sort = s),
            itemBuilder: (_) => const [
              PopupMenuItem(value: _Sort.oldest, child: Text('Oldest bill first')),
              PopupMenuItem(
                  value: _Sort.biggestDue, child: Text('Biggest amount first')),
              PopupMenuItem(
                  value: _Sort.leastReminded,
                  child: Text('Not reminded for longest')),
            ],
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: () => _loadSales(all: true),
          ),
        ],
      ),
      body: _loading && _reminders.isNotEmpty
          ? const Center(child: CircularProgressIndicator())
          : entries.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text(
                      'No one to remind.\n\nIn Sales, open a bill\'s ⋮ menu and '
                      'choose "Add to reminder list".',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textMuted),
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                  children: [
                    Card(
                      color: const Color(0xFFFFF1F2),
                      child: ListTile(
                        leading: const Icon(Icons.notifications_active,
                            color: AppColors.stockOut),
                        title: Text(
                          '${formatLedgerAmount(totalDue)} pending',
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 18),
                        ),
                        subtitle: Text(
                            '${pending.length} bill${pending.length == 1 ? '' : 's'} to remind'),
                      ),
                    ),
                    for (final (r, sale) in entries) _card(r, sale),
                  ],
                ),
    );
  }

  Widget _card(PaymentReminder r, Sale? sale) {
    if (sale == null) {
      return Card(
        child: ListTile(
          leading: const Icon(Icons.help_outline),
          title: const Text('Bill no longer exists'),
          subtitle: const Text('It was deleted or moved to estimates.'),
          trailing: TextButton(
              onPressed: () => _service.remove(r.saleId),
              child: const Text('Remove')),
        ),
      );
    }
    final paid = _isPaid(sale);
    final due = sale.isCredit ? sale.amountDue : sale.totalAmount;
    final days = DateTime.now().difference(sale.createdAt).inDays;
    final hasPhone = (sale.buyerPhone ?? '').trim().isNotEmpty;
    final who = (sale.buyerName ?? '').trim().isNotEmpty
        ? sale.buyerName!.trim()
        : 'No name';
    final reminded = r.lastRemindedAt == null
        ? 'Not reminded yet'
        : 'Reminded ${_ago(r.lastRemindedAt!)}'
            '${r.remindCount > 1 ? ' · ${r.remindCount} times' : ''}';

    return Card(
      margin: const EdgeInsets.only(top: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: widget.onOpenSale == null ? null : () => widget.onOpenSale!(sale),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 6, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(who,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 15),
                        overflow: TextOverflow.ellipsis),
                  ),
                  if (paid)
                    const Chip(
                      label: Text('Paid ✓'),
                      backgroundColor: Color(0xFFDCFCE7),
                      side: BorderSide.none,
                      visualDensity: VisualDensity.compact,
                    )
                  else
                    Text(formatLedgerAmount(due),
                        style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                            color: AppColors.stockOut)),
                  PopupMenuButton<String>(
                    onSelected: (v) {
                      if (v == 'note') _editNote(r);
                      if (v == 'remove') _service.remove(r.saleId);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'note', child: Text('Add / edit note')),
                      PopupMenuItem(
                          value: 'remove', child: Text('Remove from list')),
                    ],
                  ),
                ],
              ),
              Text(
                [
                  'Bill #${sale.invoiceNumber}',
                  DateFormat('d MMM yyyy').format(sale.createdAt),
                  days == 0 ? 'today' : '$days day${days == 1 ? '' : 's'} ago',
                  if (hasPhone) sale.buyerPhone!.trim(),
                ].join(' · '),
                style: const TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
              if (sale.isCredit && sale.amountPaid > 0 && !paid)
                Text(
                  'Bill ${formatLedgerAmount(sale.totalAmount)} · paid '
                  '${formatLedgerAmount(sale.amountPaid)}',
                  style: const TextStyle(fontSize: 12),
                ),
              const SizedBox(height: 2),
              Text(reminded,
                  style: TextStyle(
                      fontSize: 12,
                      color: r.lastRemindedAt == null
                          ? const Color(0xFFD97706)
                          : AppColors.textMuted)),
              if (r.note.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('📝 ${r.note}',
                      style: const TextStyle(fontSize: 13)),
                ),
              Wrap(
                spacing: 4,
                children: [
                  if (paid)
                    TextButton.icon(
                      onPressed: () => _service.remove(r.saleId),
                      icon: const Icon(Icons.done_all, size: 18),
                      label: const Text('Remove from list'),
                    )
                  else ...[
                    TextButton.icon(
                      onPressed: () => _whatsApp(sale),
                      icon: const Icon(Icons.chat, size: 18),
                      label: const Text('WhatsApp'),
                      style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFF16A34A)),
                    ),
                    if (hasPhone)
                      TextButton.icon(
                        onPressed: () => _call(sale),
                        icon: const Icon(Icons.call, size: 18),
                        label: const Text('Call'),
                      ),
                    if (sale.isCredit && widget.onRecordPayment != null)
                      TextButton.icon(
                        onPressed: () => _recordPayment(sale),
                        icon: const Icon(Icons.payments_outlined, size: 18),
                        label: const Text('Record payment'),
                      ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 60) return 'just now';
    if (d.inHours < 24) return '${d.inHours}h ago';
    if (d.inDays == 1) return 'yesterday';
    return '${d.inDays} days ago';
  }
}
