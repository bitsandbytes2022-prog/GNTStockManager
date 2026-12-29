import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/credit_note_model.dart';
import '../../models/product_model.dart';
import '../../services/credit_note_service.dart';
import '../../services/firebase_service.dart';
import '../../utils/bill_share.dart';
import '../../utils/quantity.dart';
import '../theme/app_theme.dart';
import 'credit_note_form_screen.dart';

enum _Filter { waiting, overdue, received, cancelled, all }

/// Scheme bills whose company credit note is still to come, so none is
/// missed: what was bought, what it really costs after the credit note,
/// and when the TSO said it will be credited.
class CreditNotesScreen extends StatefulWidget {
  const CreditNotesScreen({super.key});

  @override
  State<CreditNotesScreen> createState() => _CreditNotesScreenState();
}

class _CreditNotesScreenState extends State<CreditNotesScreen> {
  final _service = CreditNoteService();
  late final Stream<List<CreditNoteScheme>> _stream = _service.watch();
  final _search = TextEditingController();
  _Filter _filter = _Filter.waiting;
  final Set<String> _expanded = {};
  List<CreditNoteScheme> _all = const [];

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  Future<void> _openForm([CreditNoteScheme? scheme]) => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) =>
              CreditNoteFormScreen(scheme: scheme, existing: _all),
        ),
      );

  Future<void> _markReceived(CreditNoteScheme s) async {
    final result = await showDialog<CreditNoteScheme>(
      context: context,
      builder: (_) => _ReceivedDialog(scheme: s),
    );
    if (result == null) return;
    await _service.save(result);
    if (!mounted) return;
    final short = result.shortfall;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(short > 0
          ? 'Marked received — ${cnMoney(short)} less than promised'
          : 'Credit note marked received'),
    ));
  }

  Future<void> _setPending(CreditNoteScheme s) async {
    await _service.save(s.markPending().setCancelled(false));
  }

  Future<void> _cancel(CreditNoteScheme s) async {
    await _service.save(s.setCancelled(true));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('Moved to Cancelled'),
      action: SnackBarAction(
          label: 'Undo', onPressed: () => _service.save(s)),
    ));
  }

  Future<void> _delete(CreditNoteScheme s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this credit note?'),
        content: Text(
            '${_title(s)} · bill ${s.billNumber.isEmpty ? '' : '#${s.billNumber} '}'
            'of ${cnMoney(s.billAmount)}'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _service.delete(s.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('Credit note deleted'),
      action:
          SnackBarAction(label: 'Undo', onPressed: () => _service.save(s)),
    ));
  }

  Future<void> _whatsApp(CreditNoteScheme s) async {
    final uri = Uri.parse('https://wa.me/${whatsAppNumber(s.tsoPhone)}'
        '?text=${Uri.encodeComponent(creditNoteFollowUpMessage(s))}');
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open WhatsApp')));
    }
  }

  Future<void> _call(CreditNoteScheme s) async {
    final phone = s.tsoPhone.replaceAll(RegExp(r'[^\d+]'), '');
    try {
      await launchUrl(Uri.parse('tel:$phone'));
    } catch (_) {}
  }

  /// Set each linked product's purchase price to what it really costs after
  /// the credit note.
  Future<void> _useNetAsCost(CreditNoteScheme s) async {
    final products = await FirebaseService().getCachedProducts();
    final byId = {for (final p in products) p.id: p};
    final changes = <(Product, double)>[];
    for (final item in s.items) {
      final p = byId[item.productId];
      if (p == null) continue;
      final net = double.parse(s.effectiveRate(item).toStringAsFixed(2));
      if ((p.purchasePrice - net).abs() >= 0.01) changes.add((p, net));
    }
    if (!mounted) return;
    if (changes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Purchase prices already match the net rates')));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set purchase price to net rate?'),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                    'Profit on these items will then count the credit note.',
                    style: TextStyle(color: AppColors.textMuted)),
                const SizedBox(height: 10),
                for (final (p, net) in changes)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Text(
                        '${p.name}${p.size.isNotEmpty ? ' · ${p.size}' : ''}: '
                        '${cnMoney(p.purchasePrice)} → ${cnMoney(net)}'),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('Update ${changes.length}')),
        ],
      ),
    );
    if (ok != true) return;
    for (final (p, net) in changes) {
      await FirebaseService().updateProduct(p.copyWith(purchasePrice: net));
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Purchase price updated on ${changes.length} '
            'item${changes.length == 1 ? '' : 's'}')));
  }

  // ---------------------------------------------------------------------------
  // Filtering
  // ---------------------------------------------------------------------------

  String _title(CreditNoteScheme s) => [
        if (s.company.isNotEmpty) s.company,
        if (s.schemeName.isNotEmpty) s.schemeName,
      ].join(' · ').ifEmpty(s.supplier.ifEmpty('Scheme bill'));

  bool _matches(CreditNoteScheme s, String q) {
    if (q.isEmpty) return true;
    final hay = [
      s.company, s.supplier, s.tsoName, s.tsoPhone, s.schemeName,
      s.billNumber, s.creditNoteNumber, s.notes,
      for (final i in s.items) i.label,
    ].join(' ').toLowerCase();
    return q.split(RegExp(r'\s+')).every(hay.contains);
  }

  List<CreditNoteScheme> _visible(List<CreditNoteScheme> all) {
    final q = _search.text.trim().toLowerCase();
    final list = all.where((s) {
      final keep = switch (_filter) {
        _Filter.waiting => s.isOpen,
        _Filter.overdue => s.status == CreditNoteStatus.overdue,
        _Filter.received => s.isReceived && !s.cancelled,
        _Filter.cancelled => s.cancelled,
        _Filter.all => true,
      };
      return keep && _matches(s, q);
    }).toList();
    if (_filter == _Filter.waiting || _filter == _Filter.overdue) {
      // Soonest due first; no date told last.
      list.sort((a, b) {
        final da = a.expectedDate, db = b.expectedDate;
        if (da == null && db == null) return b.billDate.compareTo(a.billDate);
        if (da == null) return 1;
        if (db == null) return -1;
        return da.compareTo(db);
      });
    } else if (_filter == _Filter.received) {
      list.sort((a, b) => b.receivedDate!.compareTo(a.receivedDate!));
    }
    return list;
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.page,
      appBar: AppBar(title: const Text('Credit Notes')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add_rounded),
        label: const Text('New credit note'),
      ),
      body: StreamBuilder<List<CreditNoteScheme>>(
        stream: _stream,
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(child: Text('Could not load: ${snap.error}'));
          }
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          _all = snap.data!;
          final visible = _visible(_all);
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                children: [
                  _summary(_all),
                  const SizedBox(height: 12),
                  _filters(_all),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      hintText: 'Search company, bill no, item, TSO…',
                      prefixIcon: const Icon(Icons.search_rounded),
                      isDense: true,
                      filled: true,
                      fillColor: AppColors.card,
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide:
                              const BorderSide(color: AppColors.border)),
                      enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide:
                              const BorderSide(color: AppColors.border)),
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.close_rounded),
                              onPressed: () =>
                                  setState(() => _search.clear())),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (visible.isEmpty) _empty() else
                    for (final s in visible) _card(s),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _summary(List<CreditNoteScheme> all) {
    final open = all.where((s) => s.isOpen);
    final overdue = open.where((s) => s.status == CreditNoteStatus.overdue);
    final year = DateTime.now().year;
    final gotThisYear = all.where((s) =>
        s.isReceived && !s.cancelled && s.receivedDate!.year == year);
    final short = all.fold<double>(0, (t, s) => t + (s.cancelled ? 0 : s.shortfall));
    double sum(Iterable<CreditNoteScheme> l, double Function(CreditNoteScheme) f) =>
        l.fold(0, (t, s) => t + f(s));

    Widget tile(String label, String value, String sub, Color color,
            {VoidCallback? onTap}) =>
        Expanded(
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: const TextStyle(
                          fontSize: 12, color: AppColors.textMuted)),
                  const SizedBox(height: 4),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value,
                        style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: color)),
                  ),
                  Text(sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 11.5, color: AppColors.textMuted)),
                ],
              ),
            ),
          ),
        );

    return Column(children: [
      Row(children: [
        tile('Waiting to come', cnMoney(sum(open, (s) => s.creditAmount)),
            '${open.length} bill${open.length == 1 ? '' : 's'}', AppColors.blue,
            onTap: () => setState(() => _filter = _Filter.waiting)),
        const SizedBox(width: 10),
        tile('Overdue', cnMoney(sum(overdue, (s) => s.creditAmount)),
            '${overdue.length} past promised date',
            overdue.isEmpty ? AppColors.textMuted : AppColors.red,
            onTap: () => setState(() => _filter = _Filter.overdue)),
        const SizedBox(width: 10),
        tile('Received $year',
            cnMoney(sum(gotThisYear, (s) => s.receivedAmount ?? 0)),
            short > 0 ? '${cnMoney(short)} came short' : '${gotThisYear.length} credited',
            AppColors.green,
            onTap: () => setState(() => _filter = _Filter.received)),
      ]),
    ]);
  }

  Widget _filters(List<CreditNoteScheme> all) {
    int count(_Filter f) => switch (f) {
          _Filter.waiting => all.where((s) => s.isOpen).length,
          _Filter.overdue =>
            all.where((s) => s.status == CreditNoteStatus.overdue).length,
          _Filter.received =>
            all.where((s) => s.isReceived && !s.cancelled).length,
          _Filter.cancelled => all.where((s) => s.cancelled).length,
          _Filter.all => all.length,
        };
    const labels = {
      _Filter.waiting: 'Waiting',
      _Filter.overdue: 'Overdue',
      _Filter.received: 'Received',
      _Filter.cancelled: 'Cancelled',
      _Filter.all: 'All',
    };
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (final f in _Filter.values)
          if (f != _Filter.cancelled || count(f) > 0)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text('${labels[f]} (${count(f)})'),
                selected: _filter == f,
                onSelected: (_) => setState(() => _filter = f),
              ),
            ),
      ]),
    );
  }

  Widget _empty() {
    final none = _all.isEmpty;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
      child: Column(children: [
        Icon(Icons.local_offer_outlined,
            size: 48, color: AppColors.textMuted.withValues(alpha: 0.6)),
        const SizedBox(height: 12),
        Text(
          none
              ? 'No credit notes yet.\nWhen a TSO tells you a scheme, tap '
                  '"New credit note" and fill it in with him.'
              : 'Nothing here.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: AppColors.textMuted),
        ),
      ]),
    );
  }

  (String, Color) _statusLabel(CreditNoteScheme s) {
    final df = DateFormat('d MMM');
    final d = s.daysLeft;
    switch (s.status) {
      case CreditNoteStatus.cancelled:
        return ('Cancelled', AppColors.textMuted);
      case CreditNoteStatus.received:
        final short = s.shortfall;
        return (
          short > 0
              ? 'Received ${df.format(s.receivedDate!)} · ${cnMoney(short)} short'
              : 'Received ${df.format(s.receivedDate!)}',
          short > 0 ? AppColors.stockLow : AppColors.green,
        );
      case CreditNoteStatus.overdue:
        return ('Overdue ${-d!} day${d == -1 ? '' : 's'}', AppColors.red);
      case CreditNoteStatus.dueSoon:
        return (
          d == 0 ? 'Due today' : 'Due in $d day${d == 1 ? '' : 's'}',
          AppColors.stockLow,
        );
      case CreditNoteStatus.pending:
        return (
          s.expectedDate == null
              ? 'Date not told'
              : 'Due ${df.format(s.expectedDate!)} · in $d days',
          AppColors.blue,
        );
    }
  }

  Widget _card(CreditNoteScheme s) {
    final df = DateFormat('d MMM yyyy');
    final (status, color) = _statusLabel(s);
    final expanded = _expanded.contains(s.id);
    final hasPhone = s.tsoPhone.replaceAll(RegExp(r'\D'), '').length >= 10;
    final hasLinked = s.items.any((i) => i.productId.isNotEmpty);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        border: Border.all(
            color: s.status == CreditNoteStatus.overdue
                ? AppColors.red.withValues(alpha: 0.5)
                : AppColors.border),
        boxShadow: AppShadows.card,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadii.card),
        onTap: () => setState(() =>
            expanded ? _expanded.remove(s.id) : _expanded.add(s.id)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_title(s),
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 15)),
                      const SizedBox(height: 2),
                      Text(
                        [
                          if (s.billNumber.isNotEmpty) 'Bill #${s.billNumber}',
                          df.format(s.billDate),
                          if (s.supplier.isNotEmpty) s.supplier,
                        ].join(' · '),
                        style: const TextStyle(
                            fontSize: 12.5, color: AppColors.textMuted),
                      ),
                    ],
                  ),
                ),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text(cnMoney(s.creditAmount),
                      style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                          color: AppColors.green)),
                  Text('on ${cnMoney(s.billAmount)}',
                      style: const TextStyle(
                          fontSize: 11.5, color: AppColors.textMuted)),
                ]),
                _menu(s, hasPhone: hasPhone, hasLinked: hasLinked),
              ]),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(status,
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: color)),
                  ),
                  if (s.tsoName.isNotEmpty)
                    Text('TSO: ${s.tsoName}',
                        style: const TextStyle(
                            fontSize: 12, color: AppColors.textMuted)),
                  if (s.items.isNotEmpty && !expanded)
                    Text(
                      '${s.items.length} item${s.items.length == 1 ? '' : 's'}: '
                      '${s.items.map((i) => i.name).take(2).join(', ')}'
                      '${s.items.length > 2 ? '…' : ''}',
                      style: const TextStyle(
                          fontSize: 12, color: AppColors.textMuted),
                    ),
                ],
              ),
              if (expanded) _details(s),
              if (s.isOpen)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(spacing: 4, children: [
                    TextButton.icon(
                      onPressed: () => _markReceived(s),
                      icon: const Icon(Icons.check_circle_rounded, size: 18),
                      label: const Text('Received'),
                      style: TextButton.styleFrom(
                          foregroundColor: AppColors.green),
                    ),
                    if (hasPhone)
                      TextButton.icon(
                        onPressed: () => _whatsApp(s),
                        icon: const Icon(Icons.chat_rounded, size: 18),
                        label: const Text('Ask TSO'),
                      ),
                    if (hasPhone)
                      TextButton.icon(
                        onPressed: () => _call(s),
                        icon: const Icon(Icons.call_rounded, size: 18),
                        label: const Text('Call'),
                      ),
                  ]),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _details(CreditNoteScheme s) {
    final df = DateFormat('d MMM yyyy');
    const muted = TextStyle(fontSize: 12.5, color: AppColors.textMuted);
    return Padding(
      padding: const EdgeInsets.only(top: 10, right: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (s.items.isNotEmpty)
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.page,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(children: [
                const Row(children: [
                  Expanded(child: Text('Item', style: muted)),
                  SizedBox(width: 56, child: Text('Qty', style: muted, textAlign: TextAlign.right)),
                  SizedBox(width: 72, child: Text('Bill', style: muted, textAlign: TextAlign.right)),
                  SizedBox(width: 72, child: Text('Net', style: muted, textAlign: TextAlign.right)),
                ]),
                const Divider(height: 12),
                for (final i in s.items)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(children: [
                      Expanded(child: Text(i.label, style: const TextStyle(fontSize: 13))),
                      SizedBox(
                          width: 56,
                          child: Text(formatQty(i.quantity),
                              textAlign: TextAlign.right)),
                      SizedBox(
                          width: 72,
                          child: Text(cnMoney(i.billRate),
                              textAlign: TextAlign.right)),
                      SizedBox(
                        width: 72,
                        child: Text(
                          cnMoney(s.effectiveRate(i)),
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: i.netRate == null
                                ? AppColors.text
                                : AppColors.green,
                          ),
                        ),
                      ),
                    ]),
                  ),
                if (s.items.any((i) => i.netRate == null) && s.creditAmount > 0)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text(
                        'Net rate shared from the total credit note',
                        style: TextStyle(fontSize: 11, color: AppColors.textMuted)),
                  ),
              ]),
            ),
          const SizedBox(height: 8),
          Text(
            'Real cost ${cnMoney(s.netAmount)} '
            '(${s.creditPercent.toStringAsFixed(1)}% back)',
            style: const TextStyle(
                fontWeight: FontWeight.w700, color: AppColors.green),
          ),
          if (s.expectedDate != null)
            Text('Promised by ${df.format(s.expectedDate!)}', style: muted),
          if (s.tsoPhone.isNotEmpty)
            Text('TSO phone: ${s.tsoPhone}', style: muted),
          if (s.isReceived)
            Text(
              'Got ${cnMoney(s.receivedAmount ?? 0)} on '
              '${df.format(s.receivedDate!)}'
              '${s.creditNoteNumber.isNotEmpty ? ' · CN #${s.creditNoteNumber}' : ''}',
              style: muted,
            ),
          if (s.notes.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(s.notes, style: const TextStyle(fontSize: 13)),
            ),
        ],
      ),
    );
  }

  Widget _menu(CreditNoteScheme s,
      {required bool hasPhone, required bool hasLinked}) {
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert_rounded, size: 20),
      onSelected: (v) {
        switch (v) {
          case 'edit':
            _openForm(s);
          case 'received':
            _markReceived(s);
          case 'pending':
            _setPending(s);
          case 'whatsapp':
            _whatsApp(s);
          case 'cost':
            _useNetAsCost(s);
          case 'cancel':
            _cancel(s);
          case 'delete':
            _delete(s);
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'edit', child: Text('Edit')),
        if (s.isOpen)
          const PopupMenuItem(value: 'received', child: Text('Mark received')),
        if (s.isReceived) ...[
          const PopupMenuItem(
              value: 'received', child: Text('Edit received amount')),
          const PopupMenuItem(value: 'pending', child: Text('Mark not received')),
        ],
        if (s.cancelled)
          const PopupMenuItem(value: 'pending', child: Text('Restore')),
        if (hasPhone)
          const PopupMenuItem(value: 'whatsapp', child: Text('Ask TSO on WhatsApp')),
        if (hasLinked)
          const PopupMenuItem(
              value: 'cost', child: Text('Set net rate as purchase price')),
        if (!s.cancelled && !s.isReceived)
          const PopupMenuItem(value: 'cancel', child: Text('Scheme cancelled')),
        const PopupMenuItem(
            value: 'delete',
            child: Text('Delete', style: TextStyle(color: AppColors.red))),
      ],
    );
  }
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}

class _ReceivedDialog extends StatefulWidget {
  final CreditNoteScheme scheme;

  const _ReceivedDialog({required this.scheme});

  @override
  State<_ReceivedDialog> createState() => _ReceivedDialogState();
}

class _ReceivedDialogState extends State<_ReceivedDialog> {
  late final _amount = TextEditingController(
      text: _plain(widget.scheme.receivedAmount ?? widget.scheme.creditAmount));
  late final _number =
      TextEditingController(text: widget.scheme.creditNoteNumber);
  late DateTime _date = widget.scheme.receivedDate ?? DateTime.now();

  static String _plain(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  @override
  void dispose() {
    _amount.dispose();
    _number.dispose();
    super.dispose();
  }

  void _submit() {
    final amount = double.tryParse(_amount.text.replaceAll(',', '').trim());
    if (amount == null || amount < 0) return;
    Navigator.pop(
      context,
      widget.scheme.markReceived(
          amount: amount, date: _date, number: _number.text.trim()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final amount = double.tryParse(_amount.text.replaceAll(',', '').trim());
    final short = amount == null ? 0 : widget.scheme.creditAmount - amount;
    return AlertDialog(
      title: const Text('Credit note received'),
      content: SizedBox(
        width: 360,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('Promised ${cnMoney(widget.scheme.creditAmount)}',
              style: const TextStyle(color: AppColors.textMuted)),
          const SizedBox(height: 12),
          TextField(
            controller: _amount,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
                labelText: 'Amount credited',
                prefixText: '₹ ',
                isDense: true,
                border: OutlineInputBorder()),
            onChanged: (_) => setState(() {}),
          ),
          if (short > 0.009)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('${cnMoney(short.toDouble())} less than promised',
                    style: const TextStyle(
                        color: AppColors.stockLow,
                        fontWeight: FontWeight.w700)),
              ),
            ),
          const SizedBox(height: 10),
          TextField(
            controller: _number,
            decoration: const InputDecoration(
                labelText: 'Credit note number (optional)',
                isDense: true,
                border: OutlineInputBorder()),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 10),
          InkWell(
            onTap: () async {
              final d = await showDatePicker(
                context: context,
                initialDate: _date,
                firstDate: DateTime(2020),
                lastDate: DateTime.now().add(const Duration(days: 1)),
              );
              if (d != null) setState(() => _date = d);
            },
            child: InputDecorator(
              decoration: const InputDecoration(
                  labelText: 'Credited on',
                  isDense: true,
                  border: OutlineInputBorder(),
                  suffixIcon: Icon(Icons.calendar_today_rounded, size: 18)),
              child: Text(DateFormat('d MMM yyyy').format(_date)),
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
