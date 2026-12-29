import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../models/credit_note_model.dart';
import '../../services/credit_note_service.dart';
import '../../utils/quantity.dart';
import '../theme/app_theme.dart';
import '../widgets/product_picker_dialog.dart';

double? _num(String text) =>
    double.tryParse(text.replaceAll(',', '').replaceAll('₹', '').trim());

String _plain(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

/// Form to note down a scheme bill and its credit note, filled in while the
/// TSO is at the counter.
class CreditNoteFormScreen extends StatefulWidget {
  final CreditNoteScheme? scheme;

  /// Every saved scheme, for name suggestions.
  final List<CreditNoteScheme> existing;

  const CreditNoteFormScreen({super.key, this.scheme, this.existing = const []});

  @override
  State<CreditNoteFormScreen> createState() => _CreditNoteFormScreenState();
}

class _CreditNoteFormScreenState extends State<CreditNoteFormScreen> {
  final _service = CreditNoteService();
  final _formKey = GlobalKey<FormState>();

  late final TextEditingController _company;
  late final TextEditingController _tsoName;
  late final TextEditingController _tsoPhone;
  late final TextEditingController _supplier;
  late final TextEditingController _schemeName;
  late final TextEditingController _billNumber;
  late final TextEditingController _billAmount;
  late final TextEditingController _creditAmount;
  late final TextEditingController _notes;

  late DateTime _billDate;
  DateTime? _expectedDate;
  late List<CreditNoteItem> _items;

  /// Once typed by hand, stop filling these from the items.
  bool _billEdited = false;
  bool _creditEdited = false;
  bool _saving = false;

  List<String> _supplierParties = const [];

  /// Focus nodes for the suggestion fields, kept across rebuilds.
  final Map<TextEditingController, FocusNode> _focus = {};

  bool get _isEdit => widget.scheme != null;

  @override
  void initState() {
    super.initState();
    final s = widget.scheme;
    _company = TextEditingController(text: s?.company ?? '');
    _tsoName = TextEditingController(text: s?.tsoName ?? '');
    _tsoPhone = TextEditingController(text: s?.tsoPhone ?? '');
    _supplier = TextEditingController(text: s?.supplier ?? '');
    _schemeName = TextEditingController(text: s?.schemeName ?? '');
    _billNumber = TextEditingController(text: s?.billNumber ?? '');
    _billAmount = TextEditingController(
        text: s == null || s.billAmount == 0 ? '' : _plain(s.billAmount));
    _creditAmount = TextEditingController(
        text: s == null || s.creditAmount == 0 ? '' : _plain(s.creditAmount));
    _notes = TextEditingController(text: s?.notes ?? '');
    _billDate = s?.billDate ?? DateTime.now();
    _expectedDate = s?.expectedDate;
    _items = [...?s?.items];
    if (s != null) {
      _billEdited = (s.billAmount - _itemsTotal).abs() > 0.009;
      _creditEdited = (s.creditAmount - _itemsCredit).abs() > 0.009;
    }
    _loadSuppliers();
  }

  @override
  void dispose() {
    for (final c in [
      _company, _tsoName, _tsoPhone, _supplier, _schemeName, _billNumber,
      _billAmount, _creditAmount, _notes,
    ]) {
      c.dispose();
    }
    for (final f in _focus.values) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> _loadSuppliers() async {
    try {
      final snap = await FirebaseFirestore.instance
          .collection('parties')
          .where('type', isEqualTo: 'supplier')
          .get();
      if (!mounted) return;
      setState(() => _supplierParties = [
            for (final d in snap.docs)
              if ((d.data()['name'] as String?)?.trim().isNotEmpty ?? false)
                (d.data()['name'] as String).trim(),
          ]);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Totals
  // ---------------------------------------------------------------------------

  double get _itemsTotal => _items.fold(0, (s, i) => s + i.billTotal);
  double get _itemsCredit => _items.fold(0, (s, i) => s + i.credit);
  double get _billValue => _num(_billAmount.text) ?? 0;
  double get _creditValue => _num(_creditAmount.text) ?? 0;

  void _syncTotals() {
    if (!_billEdited) {
      _billAmount.text = _items.isEmpty ? '' : _plain(_itemsTotal);
    }
    if (!_creditEdited) {
      _creditAmount.text = _itemsCredit > 0 ? _plain(_itemsCredit) : '';
    }
  }

  // ---------------------------------------------------------------------------
  // Suggestions from earlier schemes
  // ---------------------------------------------------------------------------

  List<String> _distinct(Iterable<String> values) {
    final seen = <String>{};
    final out = <String>[];
    for (final v in values) {
      final t = v.trim();
      if (t.isNotEmpty && seen.add(t.toLowerCase())) out.add(t);
    }
    return out;
  }

  List<String> get _companies =>
      _distinct(widget.existing.map((s) => s.company));
  List<String> get _suppliers => _distinct(
      [...widget.existing.map((s) => s.supplier), ..._supplierParties]);
  List<String> get _tsos => _distinct(widget.existing.map((s) => s.tsoName));

  /// Fill in the TSO and distributor last used for [company], if empty.
  void _onCompanyPicked(String company) {
    final last = widget.existing.where(
        (s) => s.company.trim().toLowerCase() == company.trim().toLowerCase());
    if (last.isEmpty) return;
    final s = last.first;
    setState(() {
      if (_tsoName.text.trim().isEmpty) _tsoName.text = s.tsoName;
      if (_tsoPhone.text.trim().isEmpty) _tsoPhone.text = s.tsoPhone;
      if (_supplier.text.trim().isEmpty) _supplier.text = s.supplier;
    });
  }

  void _onTsoPicked(String name) {
    final match = widget.existing.where((s) =>
        s.tsoName.trim().toLowerCase() == name.trim().toLowerCase() &&
        s.tsoPhone.isNotEmpty);
    if (match.isNotEmpty && _tsoPhone.text.trim().isEmpty) {
      setState(() => _tsoPhone.text = match.first.tsoPhone);
    }
  }

  // ---------------------------------------------------------------------------
  // Items
  // ---------------------------------------------------------------------------

  Future<void> _addFromProducts() async {
    final product =
        await showProductPickerDialog(context, title: 'Add item bought');
    if (product == null || !mounted) return;
    final item = await showDialog<CreditNoteItem>(
      context: context,
      builder: (_) => _ItemDialog(
        initial: CreditNoteItem(
          productId: product.id,
          name: product.name,
          size: product.size,
          quantity: 1,
          billRate: product.purchasePrice,
        ),
        fresh: true,
      ),
    );
    if (item == null) return;
    setState(() {
      _items.add(item);
      _syncTotals();
    });
  }

  Future<void> _addTyped() async {
    final item = await showDialog<CreditNoteItem>(
      context: context,
      builder: (_) => const _ItemDialog(
        initial: CreditNoteItem(name: '', quantity: 1, billRate: 0),
        fresh: true,
        nameEditable: true,
      ),
    );
    if (item == null) return;
    setState(() {
      _items.add(item);
      _syncTotals();
    });
  }

  Future<void> _editItem(int index) async {
    final item = await showDialog<CreditNoteItem>(
      context: context,
      builder: (_) => _ItemDialog(
        initial: _items[index],
        nameEditable: _items[index].productId.isEmpty,
      ),
    );
    if (item == null) return;
    setState(() {
      _items[index] = item;
      _syncTotals();
    });
  }

  /// Same credit on every item: ₹ per unit or % of the bill rate.
  Future<void> _applyToAll() async {
    final result = await showDialog<(bool, double)>(
      context: context,
      builder: (_) => const _ApplyAllDialog(),
    );
    if (result == null) return;
    final (percent, value) = result;
    setState(() {
      _items = [
        for (final i in _items)
          i.copyWith(
            netRate: (percent ? i.billRate * (1 - value / 100) : i.billRate - value)
                .clamp(0, i.billRate)
                .toDouble(),
          ),
      ];
      _creditEdited = false;
      _syncTotals();
    });
  }

  /// Copy supplier, date and items from a purchase already entered in the
  /// Ledger.
  Future<void> _fillFromPurchase() async {
    final picked = await showDialog<_Purchase>(
      context: context,
      builder: (_) => const _PurchasePickerDialog(),
    );
    if (picked == null) return;
    setState(() {
      if (picked.supplier.isNotEmpty) _supplier.text = picked.supplier;
      _billDate = picked.date;
      if (_billNumber.text.trim().isEmpty && picked.note.isNotEmpty) {
        _billNumber.text = picked.note;
      }
      _items = [...picked.items];
      _billEdited = true;
      _billAmount.text = _plain(picked.amount);
      _creditEdited = false;
      _syncTotals();
    });
  }

  // ---------------------------------------------------------------------------
  // Dates
  // ---------------------------------------------------------------------------

  Future<void> _pickBillDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: _billDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 30)),
    );
    if (d != null) setState(() => _billDate = d);
  }

  Future<void> _pickExpectedDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: _expectedDate ?? _billDate.add(const Duration(days: 30)),
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 730)),
    );
    if (d != null) setState(() => _expectedDate = d);
  }

  // ---------------------------------------------------------------------------
  // Save
  // ---------------------------------------------------------------------------

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    if (_items.isEmpty && _billValue <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Add the items bought, or at least the bill amount')));
      return;
    }
    setState(() => _saving = true);
    final old = widget.scheme;
    final scheme = CreditNoteScheme(
      id: old?.id ?? _service.newId(),
      company: _company.text.trim(),
      supplier: _supplier.text.trim(),
      tsoName: _tsoName.text.trim(),
      tsoPhone: _tsoPhone.text.trim(),
      schemeName: _schemeName.text.trim(),
      billNumber: _billNumber.text.trim(),
      billDate: _billDate,
      billAmount: _billValue,
      items: _items,
      creditAmount: _creditValue,
      expectedDate: _expectedDate,
      notes: _notes.text.trim(),
      receivedDate: old?.receivedDate,
      receivedAmount: old?.receivedAmount,
      creditNoteNumber: old?.creditNoteNumber ?? '',
      cancelled: old?.cancelled ?? false,
      createdAt: old?.createdAt ?? DateTime.now(),
    );
    try {
      await _service.save(scheme);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(_isEdit ? 'Credit note updated' : 'Credit note saved')));
      Navigator.pop(context, scheme);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not save: $e')));
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final df = DateFormat('d MMM yyyy');
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () {
          if (!_saving) _save();
        },
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () {
          if (!_saving) _save();
        },
      },
      child: Scaffold(
        backgroundColor: AppColors.page,
        appBar: AppBar(
          title: Text(_isEdit ? 'Edit credit note' : 'New credit note'),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.check_rounded),
              label: Text(_isEdit ? 'Update' : 'Save credit note'),
              style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48)),
            ),
          ),
        ),
        body: Form(
          key: _formKey,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                children: [
                  _section('Company & TSO', Icons.business_rounded, [
                    _suggestField(_company, 'Company / brand', _companies,
                        onPicked: _onCompanyPicked,
                        hint: 'e.g. Asian Paints, Supreme'),
                    _row([
                      _suggestField(_tsoName, 'TSO name', _tsos,
                          onPicked: _onTsoPicked),
                      _field(_tsoPhone, 'TSO phone',
                          keyboard: TextInputType.phone),
                    ]),
                    _suggestField(_supplier, 'Distributor / billed by', _suppliers),
                    _field(_schemeName, 'Scheme details',
                        hint: 'e.g. ₹25 back per 20 L bucket, Diwali scheme',
                        maxLines: 2),
                  ]),
                  _section('Bill', Icons.receipt_long_rounded, [
                    _row([
                      _field(_billNumber, 'Bill number'),
                      _dateTile('Bill date', df.format(_billDate), _pickBillDate),
                    ]),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: _fillFromPurchase,
                        icon: const Icon(Icons.download_rounded, size: 18),
                        label: const Text('Fill from a purchase in Ledger'),
                      ),
                    ),
                  ]),
                  _itemsSection(),
                  _amountsSection(),
                  _section('When will it be credited?', Icons.event_rounded, [
                    _expectedPicker(df),
                  ]),
                  _section('Notes', Icons.notes_rounded, [
                    _field(_notes, 'Anything else the TSO said', maxLines: 3),
                  ]),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _section(String title, IconData icon, List<Widget> children) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(icon, size: 18, color: AppColors.blue),
            const SizedBox(width: 8),
            Text(title,
                style: const TextStyle(
                    fontWeight: FontWeight.w700, color: AppColors.text)),
          ]),
          const SizedBox(height: 12),
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            children[i],
          ],
        ],
      ),
    );
  }

  Widget _row(List<Widget> children) => LayoutBuilder(
        builder: (context, c) => c.maxWidth < 420
            ? Column(children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  children[i],
                ],
              ])
            : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0) const SizedBox(width: 10),
                  Expanded(child: children[i]),
                ],
              ]),
      );

  InputDecoration _decoration(String label, {String? hint, String? prefix,
          String? helper}) =>
      InputDecoration(
        labelText: label,
        hintText: hint,
        prefixText: prefix,
        helperText: helper,
        isDense: true,
        border: const OutlineInputBorder(),
      );

  Widget _field(TextEditingController c, String label,
      {String? hint,
      TextInputType? keyboard,
      int maxLines = 1,
      String? prefix,
      String? helper,
      ValueChanged<String>? onChanged}) {
    return TextFormField(
      controller: c,
      keyboardType: keyboard,
      maxLines: maxLines,
      minLines: 1,
      textCapitalization: keyboard == null
          ? TextCapitalization.words
          : TextCapitalization.none,
      decoration:
          _decoration(label, hint: hint, prefix: prefix, helper: helper),
      onChanged: onChanged,
    );
  }

  Widget _suggestField(
      TextEditingController c, String label, List<String> options,
      {ValueChanged<String>? onPicked, String? hint}) {
    return RawAutocomplete<String>(
      textEditingController: c,
      focusNode: _focus.putIfAbsent(c, FocusNode.new),
      optionsBuilder: (value) {
        final q = value.text.trim().toLowerCase();
        if (options.isEmpty) return const [];
        return options
            .where((o) => q.isEmpty || o.toLowerCase().contains(q))
            .where((o) => o.toLowerCase() != q)
            .take(8);
      },
      onSelected: (v) => onPicked?.call(v),
      fieldViewBuilder: (context, controller, focus, onSubmit) => TextFormField(
        controller: controller,
        focusNode: focus,
        textCapitalization: TextCapitalization.words,
        decoration: _decoration(label, hint: hint),
        onFieldSubmitted: (_) => onSubmit(),
      ),
      optionsViewBuilder: (context, onSelected, opts) => Align(
        alignment: Alignment.topLeft,
        child: Material(
          elevation: 4,
          borderRadius: BorderRadius.circular(8),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240, maxWidth: 360),
            child: ListView(
              padding: EdgeInsets.zero,
              shrinkWrap: true,
              children: [
                for (final o in opts)
                  ListTile(dense: true, title: Text(o), onTap: () => onSelected(o)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _dateTile(String label, String value, VoidCallback onTap) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: InputDecorator(
          decoration: _decoration(label).copyWith(
              suffixIcon: const Icon(Icons.calendar_today_rounded, size: 18)),
          child: Text(value),
        ),
      );

  Widget _itemsSection() {
    final hasNet = _items.any((i) => i.netRate != null);
    return _section('Items bought', Icons.inventory_2_rounded, [
      if (_items.isEmpty)
        const Text('Add what came on this bill, with the price after the '
            'credit note if the TSO told it per item.',
            style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
      for (var i = 0; i < _items.length; i++) _itemTile(i),
      Wrap(spacing: 8, runSpacing: 4, children: [
        OutlinedButton.icon(
          onPressed: _addFromProducts,
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('From products'),
        ),
        OutlinedButton.icon(
          onPressed: _addTyped,
          icon: const Icon(Icons.edit_rounded, size: 16),
          label: const Text('Type an item'),
        ),
        if (_items.length > 1 || (_items.isNotEmpty && !hasNet))
          TextButton.icon(
            onPressed: _applyToAll,
            icon: const Icon(Icons.local_offer_rounded, size: 16),
            label: const Text('Same credit on all items'),
          ),
      ]),
    ]);
  }

  Widget _itemTile(int index) {
    final item = _items[index];
    return Container(
      decoration: BoxDecoration(
        color: AppColors.page,
        borderRadius: BorderRadius.circular(10),
      ),
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.only(left: 12, right: 4),
        onTap: () => _editItem(index),
        title: Text(item.label,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text.rich(TextSpan(children: [
          TextSpan(
              text: '${formatQty(item.quantity)} × ${cnMoney(item.billRate)}'
                  ' = ${cnMoney(item.billTotal)}'),
          if (item.netRate != null)
            TextSpan(
              text: '\nNet ${cnMoney(item.netRate!)} each · '
                  'credit ${cnMoney(item.credit)}',
              style: const TextStyle(
                  color: AppColors.green, fontWeight: FontWeight.w600),
            ),
        ])),
        trailing: IconButton(
          tooltip: 'Remove',
          icon: const Icon(Icons.close_rounded, size: 18),
          onPressed: () => setState(() {
            _items.removeAt(index);
            _syncTotals();
          }),
        ),
      ),
    );
  }

  Widget _amountsSection() {
    final bill = _billValue;
    final credit = _creditValue;
    final pct = bill > 0 ? credit / bill * 100 : 0;
    return _section('Amounts', Icons.currency_rupee_rounded, [
      _row([
        _field(_billAmount, 'Bill amount',
            prefix: '₹ ',
            keyboard: const TextInputType.numberWithOptions(decimal: true),
            helper: _billEdited && _items.isNotEmpty
                ? 'Items add up to ${cnMoney(_itemsTotal)}'
                : null,
            onChanged: (_) => setState(() => _billEdited = true)),
        _field(_creditAmount, 'Credit note amount',
            prefix: '₹ ',
            keyboard: const TextInputType.numberWithOptions(decimal: true),
            helper: _creditEdited && _itemsCredit > 0
                ? 'Items give ${cnMoney(_itemsCredit)}'
                : null,
            onChanged: (_) => setState(() => _creditEdited = true)),
      ]),
      if (bill > 0 && credit > 0)
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.green.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            'Real cost after credit note: ${cnMoney(bill - credit)}  '
            '(${pct.toStringAsFixed(1)}% back)',
            style: const TextStyle(
                color: AppColors.green, fontWeight: FontWeight.w700),
          ),
        ),
    ]);
  }

  Widget _expectedPicker(DateFormat df) {
    final days = _expectedDate == null
        ? null
        : DateTime(_expectedDate!.year, _expectedDate!.month, _expectedDate!.day)
            .difference(DateTime(_billDate.year, _billDate.month, _billDate.day))
            .inDays;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(spacing: 8, runSpacing: 6, children: [
          for (final d in const [30, 35, 45, 60, 90])
            ChoiceChip(
              label: Text('$d days'),
              selected: days == d,
              onSelected: (_) => setState(() =>
                  _expectedDate = _billDate.add(Duration(days: d))),
            ),
          ChoiceChip(
            label: const Text('Not told yet'),
            selected: _expectedDate == null,
            onSelected: (_) => setState(() => _expectedDate = null),
          ),
        ]),
        const SizedBox(height: 10),
        _dateTile(
          'Expected credit date',
          _expectedDate == null
              ? 'Pick a date'
              : '${df.format(_expectedDate!)}'
                  '${days != null ? '  ($days days after bill)' : ''}',
          _pickExpectedDate,
        ),
      ],
    );
  }
}

// -----------------------------------------------------------------------------
// Item dialog
// -----------------------------------------------------------------------------

class _ItemDialog extends StatefulWidget {
  final CreditNoteItem initial;
  final bool fresh;
  final bool nameEditable;

  const _ItemDialog(
      {required this.initial, this.fresh = false, this.nameEditable = false});

  @override
  State<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends State<_ItemDialog> {
  late final _name = TextEditingController(text: widget.initial.name);
  late final _size = TextEditingController(text: widget.initial.size);
  late final _qty = TextEditingController(
      text: widget.fresh ? '' : formatQty(widget.initial.quantity));
  late final _rate = TextEditingController(
      text: widget.initial.billRate > 0 ? _plain(widget.initial.billRate) : '');
  late final _net = TextEditingController(
      text: widget.initial.netRate == null ? '' : _plain(widget.initial.netRate!));
  late final _perUnit = TextEditingController(
      text: widget.initial.netRate == null
          ? ''
          : _plain(widget.initial.billRate - widget.initial.netRate!));

  @override
  void dispose() {
    for (final c in [_name, _size, _qty, _rate, _net, _perUnit]) {
      c.dispose();
    }
    super.dispose();
  }

  void _netChanged(String v) {
    final rate = _num(_rate.text), net = _num(v);
    setState(() => _perUnit.text =
        rate != null && net != null ? _plain(rate - net) : '');
  }

  void _perUnitChanged(String v) {
    final rate = _num(_rate.text), back = _num(v);
    setState(() =>
        _net.text = rate != null && back != null ? _plain(rate - back) : '');
  }

  void _rateChanged(String _) {
    final rate = _num(_rate.text), back = _num(_perUnit.text);
    if (rate != null && back != null) {
      setState(() => _net.text = _plain(rate - back));
    } else {
      setState(() {});
    }
  }

  void _submit() {
    final qty = _num(_qty.text) ?? 0;
    final rate = _num(_rate.text) ?? 0;
    final name = _name.text.trim();
    if (name.isEmpty || qty <= 0) return;
    final net = _num(_net.text);
    Navigator.pop(
      context,
      CreditNoteItem(
        productId: widget.initial.productId,
        name: name,
        size: _size.text.trim(),
        quantity: qty,
        billRate: rate,
        netRate: net == null ? null : net.clamp(0, rate > 0 ? rate : net),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final qty = _num(_qty.text) ?? 0;
    final back = _num(_perUnit.text);
    const numKb = TextInputType.numberWithOptions(decimal: true);
    InputDecoration deco(String l, {String? prefix, String? helper}) =>
        InputDecoration(
            labelText: l,
            prefixText: prefix,
            helperText: helper,
            isDense: true,
            border: const OutlineInputBorder());
    return AlertDialog(
      title: Text(widget.nameEditable
          ? (widget.fresh ? 'Add item' : 'Edit item')
          : widget.initial.label),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (widget.nameEditable) ...[
              TextField(
                  controller: _name,
                  autofocus: true,
                  textCapitalization: TextCapitalization.words,
                  decoration: deco('Item name')),
              const SizedBox(height: 10),
              TextField(controller: _size, decoration: deco('Size (optional)')),
              const SizedBox(height: 10),
            ],
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _qty,
                  autofocus: !widget.nameEditable,
                  keyboardType: numKb,
                  decoration: deco('Quantity'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _rate,
                  keyboardType: numKb,
                  decoration: deco('Bill rate', prefix: '₹ '),
                  onChanged: _rateChanged,
                ),
              ),
            ]),
            const SizedBox(height: 14),
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('After credit note (if the TSO told per item)',
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textMuted)),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _perUnit,
                  keyboardType: numKb,
                  decoration: deco('Credit per unit', prefix: '₹ '),
                  onChanged: _perUnitChanged,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _net,
                  keyboardType: numKb,
                  decoration: deco('Net rate', prefix: '₹ '),
                  onChanged: _netChanged,
                  onSubmitted: (_) => _submit(),
                ),
              ),
            ]),
            if (back != null && qty > 0) ...[
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: Text('Credit on this item: ${cnMoney(back * qty)}',
                    style: const TextStyle(
                        color: AppColors.green, fontWeight: FontWeight.w700)),
              ),
            ],
          ]),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(
            onPressed: _submit,
            child: Text(widget.fresh ? 'Add' : 'Save')),
      ],
    );
  }
}

// -----------------------------------------------------------------------------
// Same credit on all items
// -----------------------------------------------------------------------------

class _ApplyAllDialog extends StatefulWidget {
  const _ApplyAllDialog();

  @override
  State<_ApplyAllDialog> createState() => _ApplyAllDialogState();
}

class _ApplyAllDialogState extends State<_ApplyAllDialog> {
  bool _percent = false;
  final _value = TextEditingController();

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _num(_value.text);
    if (v == null || v < 0) return;
    Navigator.pop(context, (_percent, v));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Same credit on all items'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('₹ per unit')),
            ButtonSegment(value: true, label: Text('% of rate')),
          ],
          selected: {_percent},
          onSelectionChanged: (s) => setState(() => _percent = s.first),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _value,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: _percent ? 'Credit %' : 'Credit per unit',
            prefixText: _percent ? null : '₹ ',
            suffixText: _percent ? '%' : null,
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => _submit(),
        ),
      ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Apply')),
      ],
    );
  }
}

// -----------------------------------------------------------------------------
// Pick a purchase entered in the Ledger
// -----------------------------------------------------------------------------

class _Purchase {
  final String supplier;
  final DateTime date;
  final double amount;
  final String note;
  final List<CreditNoteItem> items;

  _Purchase(this.supplier, this.date, this.amount, this.note, this.items);
}

class _PurchasePickerDialog extends StatefulWidget {
  const _PurchasePickerDialog();

  @override
  State<_PurchasePickerDialog> createState() => _PurchasePickerDialogState();
}

class _PurchasePickerDialogState extends State<_PurchasePickerDialog> {
  late final Future<List<_Purchase>> _future = _load();

  Future<List<_Purchase>> _load() async {
    final db = FirebaseFirestore.instance;
    final results = await Future.wait([
      db.collection('ledger_entries').where('kind', isEqualTo: 'bill').get(),
      db.collection('parties').where('type', isEqualTo: 'supplier').get(),
    ]);
    final names = {
      for (final d in results[1].docs) d.id: (d.data()['name'] as String?) ?? '',
    };
    final out = <_Purchase>[];
    for (final d in results[0].docs) {
      final m = d.data();
      final partyId = m['partyId'] as String? ?? '';
      if (!names.containsKey(partyId)) continue; // supplier bills only
      final items = [
        for (final i in (m['items'] as List?) ?? const [])
          if (i is Map)
            CreditNoteItem(
              productId: (i['productId'] as String?) ?? '',
              name: (i['name'] as String?) ?? '',
              size: (i['size'] as String?) ?? '',
              quantity: readQty(i['quantity']),
              billRate: (i['rate'] as num?)?.toDouble() ?? 0,
            ),
      ];
      if (items.isEmpty) continue;
      out.add(_Purchase(
        names[partyId]!,
        (m['date'] as Timestamp?)?.toDate() ?? DateTime.now(),
        (m['amount'] as num?)?.toDouble() ?? 0,
        ((m['note'] as String?) ?? '').trim(),
        items,
      ));
    }
    out.sort((a, b) => b.date.compareTo(a.date));
    return out.take(60).toList();
  }

  @override
  Widget build(BuildContext context) {
    final df = DateFormat('d MMM yyyy');
    return AlertDialog(
      title: const Text('Pick the purchase'),
      contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
      content: SizedBox(
        width: 440,
        height: 420,
        child: FutureBuilder<List<_Purchase>>(
          future: _future,
          builder: (context, snap) {
            if (snap.hasError) {
              return Center(child: Text('Could not load: ${snap.error}'));
            }
            if (!snap.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final list = snap.data!;
            if (list.isEmpty) {
              return const Center(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'No supplier purchases with items in the Ledger yet.',
                    textAlign: TextAlign.center,
                  ),
                ),
              );
            }
            return ListView.separated(
              itemCount: list.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final p = list[i];
                return ListTile(
                  title: Text('${p.supplier} · ${cnMoney(p.amount)}'),
                  subtitle: Text(
                    '${df.format(p.date)} · ${p.items.length} item'
                    '${p.items.length == 1 ? '' : 's'}: '
                    '${p.items.map((e) => e.name).take(3).join(', ')}'
                    '${p.items.length > 3 ? '…' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => Navigator.pop(context, p),
                );
              },
            );
          },
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
      ],
    );
  }
}
