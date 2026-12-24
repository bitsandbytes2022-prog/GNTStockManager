import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../services/cash_count_service.dart';
import '../theme/app_theme.dart';

String _rs(double v) =>
    '₹${NumberFormat.decimalPattern('en_IN').format(v.round())}';

/// Matched / short / extra, coloured.
Widget cashDifferenceText(double diff, {double fontSize = 14}) {
  final matched = diff.abs() < 1;
  return Text(
    matched
        ? 'Matched ✓'
        : diff < 0
            ? 'Short ${_rs(-diff)}'
            : 'Extra ${_rs(diff)}',
    style: TextStyle(
      fontSize: fontSize,
      fontWeight: FontWeight.bold,
      color: matched
          ? AppColors.green
          : diff < 0
              ? AppColors.stockOut
              : const Color(0xFFD97706),
    ),
  );
}

/// Counting the cash counter at day end: opening cash, the day's cash in,
/// expenses paid out, the count itself (by note, or one total), and what
/// stays in the drawer for tomorrow. Saved per day; true once saved.
Future<bool?> showCashCountDialog(
  BuildContext context, {
  required DateTime day,
  required double cashIn,
}) =>
    showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _CashCountDialog(day: day, cashIn: cashIn),
    );

class _CashCountDialog extends StatefulWidget {
  final DateTime day;
  final double cashIn;

  const _CashCountDialog({required this.day, required this.cashIn});

  @override
  State<_CashCountDialog> createState() => _CashCountDialogState();
}

class _CashCountDialogState extends State<_CashCountDialog> {
  static const _noteValues = [500, 200, 100, 50, 20, 10];

  final _opening = TextEditingController();
  final _paidOut = TextEditingController();
  final _paidOutNote = TextEditingController();
  final _loose = TextEditingController();
  final _total = TextEditingController();
  final _left = TextEditingController();
  final _note = TextEditingController();
  final Map<int, TextEditingController> _notes = {
    for (final v in _noteValues) v: TextEditingController(),
  };

  bool _loading = true;
  bool _saving = false;

  /// Counting by note; off means the total is typed in one go.
  bool _byNotes = true;

  /// Left in drawer follows the count until it's typed in.
  bool _leftEdited = false;
  String? _openingSource;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final service = CashCountService();
    try {
      final existing = await service.get(widget.day);
      if (existing != null) {
        _opening.text = _num(existing.opening);
        _paidOut.text = existing.paidOut > 0 ? _num(existing.paidOut) : '';
        _paidOutNote.text = existing.paidOutNote ?? '';
        _note.text = existing.note ?? '';
        if (existing.notes.isEmpty) {
          _byNotes = false;
          _total.text = _num(existing.counted);
        } else {
          for (final v in _noteValues) {
            final n = existing.notes['$v'] ?? 0;
            _notes[v]!.text = n > 0 ? '$n' : '';
          }
          _loose.text = existing.loose > 0 ? _num(existing.loose) : '';
        }
        _left.text = _num(existing.leftInDrawer);
        _leftEdited = true;
        _openingSource = 'as saved';
      } else {
        final last = await service.lastBefore(widget.day);
        if (last != null) {
          _opening.text = _num(last.leftInDrawer);
          _openingSource =
              'left in drawer on ${DateFormat('d MMM').format(DateTime.parse(last.date))}';
        }
      }
    } catch (_) {
      // Still countable without the history.
    }
    if (mounted) setState(() => _loading = false);
  }

  static String _num(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  double _val(TextEditingController c) => double.tryParse(c.text.trim()) ?? 0;

  double get _counted {
    if (!_byNotes) return _val(_total);
    var sum = _val(_loose);
    for (final v in _noteValues) {
      sum += v * (int.tryParse(_notes[v]!.text.trim()) ?? 0);
    }
    return sum;
  }

  double get _expected => _val(_opening) + widget.cashIn - _val(_paidOut);

  void _changed() {
    if (!_leftEdited) _left.text = _num(_counted);
    setState(() {});
  }

  @override
  void dispose() {
    for (final c in [
      _opening, _paidOut, _paidOutNote, _loose, _total, _left, _note,
      ..._notes.values,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final counted = _counted;
    final count = CashCount(
      date: CashCount.keyOf(widget.day),
      opening: _val(_opening),
      cashIn: widget.cashIn,
      paidOut: _val(_paidOut),
      paidOutNote:
          _paidOutNote.text.trim().isEmpty ? null : _paidOutNote.text.trim(),
      notes: _byNotes
          ? {
              for (final v in _noteValues)
                if ((int.tryParse(_notes[v]!.text.trim()) ?? 0) > 0)
                  '$v': int.parse(_notes[v]!.text.trim()),
            }
          : const {},
      loose: _byNotes ? _val(_loose) : 0,
      counted: counted,
      expected: _expected,
      leftInDrawer: _left.text.trim().isEmpty ? counted : _val(_left),
      note: _note.text.trim().isEmpty ? null : _note.text.trim(),
      savedAt: DateTime.now(),
    );
    try {
      await CashCountService().save(count);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not save the count: $e'),
        backgroundColor: AppColors.stockOut,
      ));
    }
  }

  Widget _money(TextEditingController c, String label,
      {String? helper, bool autofocus = false}) {
    return TextField(
      controller: c,
      autofocus: autofocus,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
      decoration: InputDecoration(
        labelText: label,
        helperText: helper,
        prefixText: '₹ ',
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      ),
      onChanged: (_) => _changed(),
    );
  }

  Widget _line(String label, String value, {bool bold = false, Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(label,
                style: TextStyle(
                    fontSize: bold ? 14 : 13,
                    fontWeight: bold ? FontWeight.bold : FontWeight.w500)),
          ),
          Text(value,
              style: TextStyle(
                  fontSize: bold ? 15 : 13,
                  fontWeight: bold ? FontWeight.bold : FontWeight.w600,
                  color: color ?? AppColors.navy)),
        ],
      ),
    );
  }

  Widget _heading(String t) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 8),
        child: Text(t,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textMuted,
                letterSpacing: 0.4)),
      );

  @override
  Widget build(BuildContext context) {
    final counted = _counted;
    final expected = _expected;
    final left = _left.text.trim().isEmpty ? counted : _val(_left);

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 760),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Count cash in counter',
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.bold)),
                        Text(DateFormat('EEE, d MMM yyyy').format(widget.day),
                            style: const TextStyle(
                                fontSize: 12, color: AppColors.textMuted)),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context, false),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: CircularProgressIndicator(),
              )
            else
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _heading('WHAT SHOULD BE IN THE DRAWER'),
                      _money(_opening, 'Opening cash (start of day)',
                          helper: _openingSource == null
                              ? 'Cash that was in the drawer this morning'
                              : 'From $_openingSource'),
                      const SizedBox(height: 10),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                              child: _money(_paidOut, 'Paid out (expenses)')),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: _paidOutNote,
                              decoration: InputDecoration(
                                labelText: 'For what',
                                hintText: 'tea, freight…',
                                isDense: true,
                                border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8)),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _line('Opening cash', _rs(_val(_opening))),
                      _line('+ Cash in today (Day summary)', _rs(widget.cashIn)),
                      if (_val(_paidOut) > 0)
                        _line('− Paid out', _rs(_val(_paidOut)),
                            color: AppColors.stockOut),
                      _line('Should be in drawer', _rs(expected), bold: true),

                      Row(
                        children: [
                          Expanded(child: _heading('COUNTED')),
                          SegmentedButton<bool>(
                            style: const ButtonStyle(
                                visualDensity: VisualDensity.compact),
                            segments: const [
                              ButtonSegment(value: true, label: Text('By note')),
                              ButtonSegment(value: false, label: Text('Total')),
                            ],
                            selected: {_byNotes},
                            onSelectionChanged: (v) {
                              _byNotes = v.first;
                              _changed();
                            },
                          ),
                        ],
                      ),
                      if (_byNotes) ...[
                        for (final v in _noteValues)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 56,
                                  child: Text('₹$v',
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w700)),
                                ),
                                const Text('×  ',
                                    style:
                                        TextStyle(color: AppColors.textMuted)),
                                SizedBox(
                                  width: 80,
                                  height: 36,
                                  child: TextField(
                                    controller: _notes[v],
                                    keyboardType: TextInputType.number,
                                    inputFormatters: [
                                      FilteringTextInputFormatter.digitsOnly
                                    ],
                                    textAlign: TextAlign.center,
                                    decoration: InputDecoration(
                                      hintText: '0',
                                      isDense: true,
                                      contentPadding: const EdgeInsets.symmetric(
                                          vertical: 8),
                                      border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(8)),
                                    ),
                                    onChanged: (_) => _changed(),
                                  ),
                                ),
                                const Spacer(),
                                Text(
                                  _rs(v *
                                      (int.tryParse(_notes[v]!.text.trim()) ??
                                              0)
                                          .toDouble()),
                                  style: const TextStyle(
                                      color: AppColors.textMuted),
                                ),
                              ],
                            ),
                          ),
                        _money(_loose, 'Coins & other'),
                      ] else
                        _money(_total, 'Cash counted', autofocus: true),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.blueTint,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          children: [
                            _line('Counted', _rs(counted), bold: true),
                            _line('Should be', _rs(expected)),
                            const SizedBox(height: 4),
                            Align(
                              alignment: Alignment.centerRight,
                              child: cashDifferenceText(counted - expected,
                                  fontSize: 18),
                            ),
                          ],
                        ),
                      ),

                      _heading('CLOSING'),
                      TextField(
                        controller: _left,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: InputDecoration(
                          labelText: 'Left in drawer for tomorrow',
                          helperText: counted - left > 0.5
                              ? '${_rs(counted - left)} taken out (bank / home)'
                              : 'Tomorrow\'s opening cash',
                          prefixText: '₹ ',
                          isDense: true,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                        onChanged: (_) {
                          _leftEdited = true;
                          setState(() {});
                        },
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: _note,
                        decoration: InputDecoration(
                          labelText: 'Note (optional)',
                          hintText: 'Why short / extra…',
                          isDense: true,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _loading || _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.check),
                  label: const Text('Save count'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Past days' counts, newest first.
Future<void> showCashCountHistory(BuildContext context) => showDialog(
      context: context,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 640),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 8, 4),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text('Cash count history',
                          style: TextStyle(
                              fontSize: 18, fontWeight: FontWeight.bold)),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: FutureBuilder<List<CashCount>>(
                  future: CashCountService().recent(),
                  builder: (context, snap) {
                    if (snap.connectionState == ConnectionState.waiting) {
                      return const Padding(
                        padding: EdgeInsets.all(40),
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    if (snap.hasError) {
                      return Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text('Could not load: ${snap.error}'),
                      );
                    }
                    final counts = snap.data ?? const [];
                    if (counts.isEmpty) {
                      return const Padding(
                        padding: EdgeInsets.all(32),
                        child: Text('No cash counts saved yet',
                            style: TextStyle(color: AppColors.textMuted)),
                      );
                    }
                    final short = counts
                        .where((c) => c.difference < -0.5)
                        .fold(0.0, (a, c) => a + c.difference);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (short < 0)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            child: Text(
                              'Total short over these days: ${_rs(-short)}',
                              style: const TextStyle(
                                  fontSize: 12, color: AppColors.stockOut),
                            ),
                          ),
                        Flexible(
                          child: ListView.separated(
                            shrinkWrap: true,
                            padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                            itemCount: counts.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (context, i) {
                              final c = counts[i];
                              return ListTile(
                                dense: true,
                                title: Text(
                                  DateFormat('EEE, d MMM yyyy')
                                      .format(DateTime.parse(c.date)),
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600),
                                ),
                                subtitle: Text(
                                  'Counted ${_rs(c.counted)} · should be ${_rs(c.expected)}'
                                  '${c.paidOut > 0 ? ' · paid out ${_rs(c.paidOut)}' : ''}'
                                  '${c.takenOut > 0.5 ? ' · taken out ${_rs(c.takenOut)}' : ''}'
                                  '${c.note != null ? '\n${c.note}' : ''}',
                                ),
                                trailing: cashDifferenceText(c.difference,
                                    fontSize: 13),
                              );
                            },
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
