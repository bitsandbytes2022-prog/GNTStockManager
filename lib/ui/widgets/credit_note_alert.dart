import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/credit_note_model.dart';
import '../../services/credit_note_service.dart';
import '../screens/credit_notes_screen.dart';
import '../theme/app_theme.dart';

/// Slim strip on the home screen when company credit notes are overdue or
/// due within 3 days. Can be hidden until tomorrow.
class CreditNoteAlert extends StatefulWidget {
  const CreditNoteAlert({super.key});

  @override
  State<CreditNoteAlert> createState() => _CreditNoteAlertState();
}

class _CreditNoteAlertState extends State<CreditNoteAlert> {
  static const _prefKey = 'credit_note_alert_hidden_on';
  late final Stream<List<CreditNoteScheme>> _stream =
      CreditNoteService().watch();
  bool _hiddenToday = true;

  String get _today {
    final n = DateTime.now();
    return '${n.year}-${n.month}-${n.day}';
  }

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (mounted) {
        setState(() => _hiddenToday = p.getString(_prefKey) == _today);
      }
    });
  }

  Future<void> _hide() async {
    setState(() => _hiddenToday = true);
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefKey, _today);
  }

  @override
  Widget build(BuildContext context) {
    if (_hiddenToday) return const SizedBox.shrink();
    return StreamBuilder<List<CreditNoteScheme>>(
      stream: _stream,
      builder: (context, snap) {
        final list = snap.data ?? const [];
        final overdue =
            list.where((s) => s.status == CreditNoteStatus.overdue).toList();
        final soon = list
            .where((s) =>
                s.isOpen && s.daysLeft != null && s.daysLeft! >= 0 && s.daysLeft! <= 3)
            .toList();
        if (overdue.isEmpty && soon.isEmpty) return const SizedBox.shrink();
        double sum(List<CreditNoteScheme> l) =>
            l.fold(0, (t, s) => t + s.creditAmount);
        final color = overdue.isNotEmpty ? AppColors.red : AppColors.stockLow;
        final text = [
          if (overdue.isNotEmpty)
            '${overdue.length} credit note${overdue.length == 1 ? '' : 's'} '
                'overdue (${cnMoney(sum(overdue))})',
          if (soon.isNotEmpty)
            '${soon.length} due in 3 days (${cnMoney(sum(soon))})',
        ].join(' · ');
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Material(
            color: color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const CreditNotesScreen()),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                child: Row(children: [
                  Icon(Icons.local_offer_rounded, size: 18, color: color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(text,
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: color)),
                  ),
                  Text('Open',
                      style: TextStyle(
                          fontWeight: FontWeight.w700, color: color)),
                  IconButton(
                    tooltip: 'Hide until tomorrow',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.close_rounded, size: 18, color: color),
                    onPressed: _hide,
                  ),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }
}
