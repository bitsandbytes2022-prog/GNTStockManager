import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'ledger_screen.dart' show formatLedgerAmount;
import 'package:inventory_manager/ui/screens/record_sale_screen.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../../models/sale_model.dart';
import '../../models/estimate_model.dart';
import '../../services/payment_reminder_service.dart';
import 'payment_reminders_screen.dart';
import '../../services/estimate_service.dart';
import '../../services/sales_service.dart';
import '../../services/settings_service.dart';
import '../../utils/upi_pdf.dart';
import '../../utils/amount_in_words.dart';
import '../../utils/bank_details.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/collapsing_header.dart';
import '../../utils/gst_rounding.dart';
import '../../utils/monthly_bill_book_pdf.dart';
import '../../utils/pdf_fonts.dart';
import '../../utils/pdf_logo.dart';
import '../../utils/thermal_print.dart';
import '../widgets/thermal_offset_dialog.dart';
import '../widgets/split_sale_dialog.dart';
import '../widgets/cash_count_dialog.dart';
import '../../services/cash_count_service.dart';
import 'package:inventory_manager/ui/screens/return_items_screen.dart';

import 'edit_sales_screen.dart';
import '../../utils/quantity.dart';
import '../../utils/sale_search.dart';
import '../../utils/bill_share.dart';
import 'credit_sales_screen.dart';

enum TimeSpan {
  today,
  yesterday,
  last7Days,
  last30Days,
  thisMonth,
  lastMonth,
  last3Months,
  last6Months,
  thisYear,
  allTime,
  custom,
}

class SalesListScreen extends StatefulWidget {
  const SalesListScreen({super.key});

  @override
  State<SalesListScreen> createState() => _SalesListScreenState();
}

class _SalesListScreenState extends State<SalesListScreen> {
  final SalesService _salesService = SalesService();
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();

  bool _useStreamMode = true;
  TimeSpan _selectedTimeSpan = TimeSpan.allTime;
  DateTime? _customStartDate;
  DateTime? _customEndDate;
  String _searchQuery = '';
  bool _creditDueOnly = false;

  // Filters sheet: payment methods (any of), retail/shopkeeper, and the
  // plumber/painter who brought the sale. Empty/null means no filter.
  Set<PaymentMethod> _methodFilter = {};
  _SaleKind? _kindFilter;
  String? _referrerFilter;

  /// Sales on the payment reminder list (sale id → reminder), live.
  Map<String, PaymentReminder> _reminders = {};
  StreamSubscription<Map<String, PaymentReminder>>? _reminderSub;

  /// Every sale last loaded, before any filter — for the day summary and
  /// the filter sheet's plumber/painter list.
  List<Sale> _allLoadedSales = [];

  int get _activeFilterCount =>
      (_methodFilter.isNotEmpty ? 1 : 0) +
      (_kindFilter != null ? 1 : 0) +
      (_referrerFilter != null ? 1 : 0);

  // Merge-sales selection mode. `_lastLoadedSales` is refreshed (without
  // setState) every time `_buildSalesContent` builds, so the merge action
  // always has the currently-visible `Sale` objects behind the selected ids
  // without needing its own separate fetch.
  bool _selectionMode = false;
  Set<String> _selectedSaleIds = {};
  List<Sale> _lastLoadedSales = [];

  static const String _shopGstin = '02FDUPK4649R1ZK';
  static const String _dealerTagline1 =
      'Authorised Dealer of Nerolac Paints & Prakash Surya PVC Pipes';
  static const String _dealerTagline2 =
      'Your One-Stop Shop for Hardware, Sanitary Ware & Hand Tools';
  // Reprinted invoices don't have an interactive rate picker (unlike the
  // new-sale bill preview), so use the same 18% default there is.
  static const double _gstRate = 18;

  /// The sale's GST breakup in whole rupees (see [roundedGstBreakup]),
  /// plus each item's rounded line keyed by the item itself — a merged
  /// sale prints its items regrouped by date, so they can't go by index.
  ({GstBreakup gst, Map<SaleItem, GstLine> lines}) _gstFor(Sale sale) {
    final gst = roundedGstBreakup(
      prices: [for (final i in sale.items) i.salePrice],
      quantities: [for (final i in sale.items) i.quantity],
      total: sale.totalAmount,
      gstRate: _gstRate,
    );
    final lines = Map<SaleItem, GstLine>.identity();
    for (var i = 0; i < sale.items.length; i++) {
      lines[sale.items[i]] = gst.lines[i];
    }
    return (gst: gst, lines: lines);
  }

  /// Each item's printed serial number (1-based), in printed order — a
  /// merged sale prints its items grouped by date, so numbering follows
  /// that order and carries on across the groups.
  Map<SaleItem, int> _serialsFor(Sale sale) {
    final serials = Map<SaleItem, int>.identity();
    for (final item in _groupItemsByDate(sale).expand((g) => g.value)) {
      serials[item] = serials.length + 1;
    }
    return serials;
  }

  /// A discounted item's original rate, GST-exclusive and rounded like the
  /// rate charged; null when the item wasn't discounted.
  double? _originalRateOf(SaleItem item) => item.isDiscounted
      ? roundedGstLine(item.originalPrice!, item.quantity, _gstRate).rate
      : null;

  /// Total discount on [sale] as the customer sees it (GST-inclusive).
  double _discountOf(Sale sale) => sale.items.fold(
      0.0,
      (s, i) => i.isDiscounted ? s + (i.originalPrice! - i.salePrice) * i.quantity : s);
  String get _halfRateLabel {
    const half = _gstRate / 2;
    return half == half.roundToDouble()
        ? half.toStringAsFixed(0)
        : half.toStringAsFixed(1);
  }

  bool get _isDesktop => MediaQuery.of(context).size.width >= 1200;
  bool get _isTablet => MediaQuery.of(context).size.width >= 768;

  // ==========================================
  // RESPONSIVE GRID CONFIGURATION
  // ==========================================

  Future<void> _editSale(Sale sale, {int? itemIndex}) async {
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => EditSaleScreen(sale: sale, editItemIndex: itemIndex),
      ),
    );

    if (result == true) {
      _refreshSales();
    }
  }

  void _enterSelectionMode(Sale sale) {
    setState(() {
      _selectionMode = true;
      _selectedSaleIds = {sale.id};
    });
  }

  void _toggleSelection(Sale sale) {
    setState(() {
      if (_selectedSaleIds.contains(sale.id)) {
        _selectedSaleIds.remove(sale.id);
        if (_selectedSaleIds.isEmpty) _selectionMode = false;
      } else {
        _selectedSaleIds.add(sale.id);
      }
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _selectionMode = false;
      _selectedSaleIds = {};
    });
  }

  Future<void> _confirmMergeSelected() async {
    final selected = _lastLoadedSales
        .where((s) => _selectedSaleIds.contains(s.id))
        .toList();
    if (selected.length < 2) return;

    if (selected.map((s) => s.isMock).toSet().length > 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Cannot merge a mock (test) sale with a real sale'),
          backgroundColor: Colors.red,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final sorted = [...selected]
      ..sort((a, b) => a.invoiceNumber.compareTo(b.invoiceNumber));
    final survivor = sorted.first;
    final others = sorted.skip(1).toList();
    final newTotal = sorted.fold(0.0, (sum, s) => sum + s.totalAmount);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Merge Sales'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Invoice #${survivor.invoiceNumber} '
              '(${DateFormat('dd MMM yyyy').format(survivor.createdAt)}) '
              'stays as the main sale.',
            ),
            const SizedBox(height: 12),
            const Text(
              'These will be added into it, then removed:',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            for (final other in others)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '#${other.invoiceNumber} '
                  '(${DateFormat('dd MMM yyyy').format(other.createdAt)}) '
                  '— ₹${other.totalAmount.toStringAsFixed(0)}',
                ),
              ),
            const SizedBox(height: 12),
            Text(
              'New total: ₹${newTotal.toStringAsFixed(0)}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Merge'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      await _salesService.mergeSales(selected);
      if (mounted) {
        _exitSelectionMode();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Sales merged'),
            backgroundColor: Colors.green,
            behavior: SnackBarBehavior.floating,
          ),
        );
        _refreshSales();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error merging sales: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// Calculate number of columns based on screen width
  int _getCrossAxisCount(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    if (kIsWeb) {
      if (width > 1400) return 5;
      if (width > 1200) return 4;
      if (width > 900) return 3;
      if (width > 600) return 2;
      return 1;
    } else {
      return 2;
    }
  }

  /// Calculate spacing between grid items
  double _getGridSpacing(BuildContext context) {
    return kIsWeb ? 20 : 16;
  }

  /// Calculate aspect ratio for grid items
  /// Sales cards need to be taller than product cards to prevent overflow
  double _getChildAspectRatio(BuildContext context) {
    final width = MediaQuery.of(context).size.width;

    // Very conservative ratios to ensure all content fits comfortably
    // Lower ratio = Taller cards = More space for content
    if (width > 1600) return 1.4;   // Very wide desktop
    if (width > 1400) return 1.3;   // Wide desktop
    if (width > 1200) return 1.2;   // Desktop
    if (width > 900) return 1.1;    // Small desktop/tablet
    if (width > 600) return 1.0;    // Large phone
    return 0.85;                    // Phone (taller than wide)
  }

  /// Moves some of [sale]'s items onto a new bill (see SalesService.splitSale).
  Future<void> _splitSale(Sale sale) async {
    if (sale.items.length < 2 &&
        (sale.items.isEmpty || sale.items.first.quantity <= 1)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('This bill has only one item — nothing to split.')));
      return;
    }
    final moveQty = await showSplitSaleDialog(context, sale);
    if (moveQty == null || !mounted) return;
    try {
      final newSale = await _salesService.splitSale(sale, moveQty);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Split done: new bill #${newSale.invoiceNumber} '
            '(₹${newSale.totalAmount.toStringAsFixed(2)}), '
            '#${sale.invoiceNumber} keeps the rest'),
        backgroundColor: AppColors.green,
      ));
      _refreshSales();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(e.toString().replaceFirst('Exception: ', '')),
        backgroundColor: AppColors.stockOut,
      ));
    }
  }

  Future<void> _returnItems(Sale sale, {SaleItem? focusItem}) async {
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ReturnItemsScreen(sale: sale, focusItem: focusItem),
      ),
    );

    if (result == true) {
      _refreshSales();
    }
  }

  Future<void> _deleteSale(Sale sale) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Delete Sale'),
        content: const Text(
          'Are you sure you want to delete this sale? Stock will be restored.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        await _salesService.deleteSale(sale.id, sale.items);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Sale deleted successfully'),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Error deleting sale: $e'),
              backgroundColor: Colors.red,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    }
  }

  /// "Convert to Estimate" on a sale: either move it to Estimates (the
  /// sale is removed and its stock goes back — it was only a quote), or
  /// just print it as an estimate and keep the sale.
  Future<void> _convertSaleToEstimate(Sale sale) async {
    final hasPayments = sale.isCredit && sale.payments.isNotEmpty;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text('Convert bill #${sale.invoiceNumber} to estimate'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              enabled: !hasPayments,
              leading: const Icon(Icons.move_up, color: Color(0xFF7C4DFF)),
              title: const Text('Move to Estimates'),
              subtitle: Text(hasPayments
                  ? 'Not possible: payments are recorded on this credit bill.'
                  : 'Removes this sale and puts its stock back. Sell it '
                      'later with "Convert to Sale".'),
              onTap: hasPayments ? null : () => Navigator.pop(ctx, 'move'),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.print_outlined),
              title: const Text('Only print as estimate'),
              subtitle: const Text('Keeps the sale; stock stays as it is.'),
              onTap: () => Navigator.pop(ctx, 'print'),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'print') {
      await _showPrintOptions(sale, isEstimate: true);
      return;
    }
    try {
      // Estimate first, so nothing is lost if removing the sale fails.
      final estimate = await EstimateService().save(Estimate(
        id: '',
        number: 0,
        createdAt: DateTime.now(),
        items: sale.items,
        totalAmount: sale.totalAmount,
        discountAmount: sale.discountAmount,
        isWholesale: sale.isWholesale,
        partyId: sale.partyId,
        buyerName: sale.buyerName,
        buyerPhone: sale.buyerPhone,
        buyerAddress: sale.buyerAddress,
        notes: sale.notes,
      ));
      await _salesService.deleteSale(sale.id, sale.items);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Bill #${sale.invoiceNumber} moved to estimate '
            '${estimate.label} — stock put back'),
        backgroundColor: Colors.green,
        behavior: SnackBarBehavior.floating,
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not move to estimate: $e'),
        backgroundColor: Colors.red,
        behavior: SnackBarBehavior.floating,
      ));
    }
  }

  Future<void> _recordPayment(Sale sale) async {
    final amountController = TextEditingController(
      text: sale.amountDue.toStringAsFixed(2),
    );
    final noteController = TextEditingController();

    final amount = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Record Payment'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Amount due: ₹${sale.amountDue.toStringAsFixed(2)}',
              style: TextStyle(color: Colors.grey[700]),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: amountController,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Amount received',
                prefixText: '₹',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: noteController,
              decoration: InputDecoration(
                labelText: 'Note (optional)',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final value = double.tryParse(amountController.text);
              if (value == null || value <= 0) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Enter a valid amount')),
                );
                return;
              }
              Navigator.pop(context, value);
            },
            child: const Text('Record'),
          ),
        ],
      ),
    );

    if (amount == null) return;

    try {
      await _salesService.recordPayment(
        saleId: sale.id,
        amount: amount,
        note: noteController.text.trim().isEmpty ? null : noteController.text.trim(),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Payment of ₹${amount.toStringAsFixed(2)} recorded'),
            backgroundColor: Colors.green,
            behavior: SnackBarBehavior.floating,
          ),
        );
        _refreshSales();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error recording payment: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _showSaleDetails(Sale sale) async {
    // Opened from a product search, the bill starts filtered to what was
    // searched — unless it matched on the buyer, not an item.
    final match = _matchOf(sale);
    final itemQuery =
        match != null && match.items.isNotEmpty ? match.itemQuery : '';
    await showDialog(
      context: context,
      builder: (context) => _SaleDetailsDialog(
        sale: sale,
        initialQuery: itemQuery,
        onEditItem: (index) => _editSale(sale, itemIndex: index),
        onReturnItem: (item) => _returnItems(sale, focusItem: item),
        onSharePdf: () => _sharePdf(sale),
        onWhatsApp: () => _sendOnWhatsApp(sale),
      ),
    );
  }

  /// Share the A4 invoice PDF through the phone's share sheet (WhatsApp,
  /// email…); on web it downloads.
  Future<void> _sharePdf(Sale sale) async {
    try {
      final showBankDetails = await SettingsService().getShowBankDetails();
      final showUpiQr = await SettingsService().getShowUpiQr();
      final pdf = await _generateInvoicePdf(sale,
          showBankDetails: showBankDetails, showUpiQr: showUpiQr);
      await Printing.sharePdf(
        bytes: await pdf.save(),
        filename: 'Invoice-${sale.invoiceNumber}.pdf',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not share the bill: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _sendOnWhatsApp(Sale sale) => sendBillOnWhatsApp(context, sale);

  Future<void> _showShareOptions(Sale sale) async {
    await showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text('Share Bill',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ),
            ListTile(
              leading: const Icon(Icons.chat, color: Color(0xFF25D366)),
              title: const Text('Send on WhatsApp'),
              subtitle: Text(sale.buyerPhone?.isNotEmpty ?? false
                  ? 'Bill as a message to ${sale.buyerPhone}'
                  : 'Bill as a message — pick the contact in WhatsApp'),
              onTap: () {
                Navigator.pop(sheetContext);
                _sendOnWhatsApp(sale);
              },
            ),
            ListTile(
              leading: const Icon(Icons.picture_as_pdf_outlined,
                  color: AppColors.blue),
              title: const Text('Share PDF'),
              subtitle: const Text('Invoice PDF to WhatsApp, email…'),
              onTap: () {
                Navigator.pop(sheetContext);
                _sharePdf(sale);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _showDaySummary() {
    showDialog(
      context: context,
      builder: (_) => _DaySummaryDialog(sales: _allLoadedSales),
    );
  }

  Future<void> _showFiltersSheet() async {
    final referrers = {
      for (final s in _allLoadedSales)
        if (s.referrerName?.trim().isNotEmpty ?? false) s.referrerName!.trim()
    }.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheet) {
          void update(VoidCallback f) {
            setSheet(f);
            setState(() {});
          }

          Widget heading(String t) => Padding(
                padding: const EdgeInsets.only(top: 16, bottom: 8),
                child: Text(t,
                    style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textMuted)),
              );

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Text('Filters',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.bold)),
                      const Spacer(),
                      if (_activeFilterCount > 0)
                        TextButton(
                          onPressed: () => update(() {
                            _methodFilter = {};
                            _kindFilter = null;
                            _referrerFilter = null;
                          }),
                          child: const Text('Clear all'),
                        ),
                    ],
                  ),
                  heading('PAYMENT'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final m in PaymentMethod.values)
                        FilterChip(
                          label: Text(m.label),
                          selected: _methodFilter.contains(m),
                          onSelected: (on) => update(() {
                            _methodFilter = {..._methodFilter};
                            on ? _methodFilter.add(m) : _methodFilter.remove(m);
                          }),
                        ),
                    ],
                  ),
                  heading('CUSTOMER'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('All'),
                        selected: _kindFilter == null,
                        onSelected: (_) => update(() => _kindFilter = null),
                      ),
                      for (final k in _SaleKind.values)
                        ChoiceChip(
                          label: Text(k.label),
                          selected: _kindFilter == k,
                          onSelected: (_) => update(() => _kindFilter = k),
                        ),
                    ],
                  ),
                  heading('PLUMBER / PAINTER'),
                  if (referrers.isEmpty)
                    const Text('No sales with a plumber or painter yet',
                        style: TextStyle(
                            fontSize: 13, color: AppColors.textMuted))
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('Any'),
                          selected: _referrerFilter == null,
                          onSelected: (_) =>
                              update(() => _referrerFilter = null),
                        ),
                        for (final r in referrers)
                          ChoiceChip(
                            avatar: const Icon(Icons.handyman, size: 16),
                            label: Text(r),
                            selected: _referrerFilter == r,
                            onSelected: (_) =>
                                update(() => _referrerFilter = r),
                          ),
                      ],
                    ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(sheetContext),
                      child: const Text('Done'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showPrintOptions(Sale sale, {bool isEstimate = false}) async {
    var showBankDetails = await SettingsService().getShowBankDetails();
    var showUpiQr = await SettingsService().getShowUpiQr();
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  'Print As',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
              StatefulBuilder(
                builder: (context, setSheetState) => SwitchListTile(
                  secondary: const Icon(Icons.account_balance_outlined),
                  title: const Text('Show bank account details'),
                  value: showBankDetails,
                  onChanged: (value) {
                    setSheetState(() => showBankDetails = value);
                    SettingsService().setShowBankDetails(value);
                  },
                ),
              ),
              StatefulBuilder(
                builder: (context, setSheetState) => SwitchListTile(
                  secondary: const Icon(Icons.qr_code_2),
                  title: const Text('Print UPI QR (scan to pay)'),
                  subtitle: Text(_upiQrAmountFor(sale, isEstimate: isEstimate,
                              force: true) >
                          0
                      ? 'For ₹${_upiQrAmountFor(sale, isEstimate: isEstimate, force: true).toStringAsFixed(0)}'
                      : 'Nothing due on this bill'),
                  value: showUpiQr,
                  onChanged: (value) {
                    setSheetState(() => showUpiQr = value);
                    SettingsService().setShowUpiQr(value);
                  },
                ),
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('Standard (A4)'),
                subtitle: const Text('Full-page printer'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _printInvoice(sale, thermalSize: null, isEstimate: isEstimate);
                },
              ),
              for (final size in ThermalRollSize.values)
                ListTile(
                  leading: const Icon(Icons.receipt_long_outlined),
                  title: Text(size.label),
                  subtitle: Text(size.subtitle),
                  trailing: IconButton(
                    icon: const Icon(Icons.tune),
                    tooltip: 'Receipt settings',
                    onPressed: () => showThermalOffsetDialog(context,
                        showOffset: size.adjustable),
                  ),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _printInvoice(sale, thermalSize: size, isEstimate: isEstimate);
                  },
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Future<void> _printInvoice(
    Sale sale, {
    required ThermalRollSize? thermalSize,
    bool isEstimate = false,
  }) async {
    try {
      final offsetMm = await SettingsService().getThermalOffsetMm();
      final pageLengthMm = await SettingsService().getThermalPageLengthMm();
      final showBankDetails = await SettingsService().getShowBankDetails();
      final showUpiQr = await SettingsService().getShowUpiQr();
      final initialFormat = thermalSize != null
          ? thermalPageFormat(thermalSize,
              offsetMm: offsetMm, pageLengthMm: pageLengthMm)
          : PdfPageFormat.a4;
      await Printing.layoutPdf(
        format: initialFormat,
        // Ignore the negotiated `format` entirely — same reasoning as the
        // thermal branch: the OS/browser print dialog's reported paper size
        // is unreliable (e.g. it can reflect a different previously-used
        // printer's paper instead of what was actually picked in the
        // "Print As" sheet), so an A4 choice here could otherwise get
        // silently rendered at some other printer's narrow width instead
        // of true A4.
        onLayout: (PdfPageFormat format) async {
          final pdf = thermalSize != null
              ? await _generateThermalInvoicePdf(sale, thermalSize,
                  isEstimate: isEstimate,
                  showBankDetails: showBankDetails,
                  showUpiQr: showUpiQr,
                  offsetMm: offsetMm,
                  pageLengthMm: pageLengthMm)
              : await _generateInvoicePdf(sale,
                  isEstimate: isEstimate,
                  showBankDetails: showBankDetails,
                  showUpiQr: showUpiQr);
          return pdf.save();
        },
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error printing ${isEstimate ? 'estimate' : 'invoice'}: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  bool _hasBuyerInfo(Sale sale) =>
      (sale.buyerName?.isNotEmpty ?? false) ||
      (sale.buyerPhone?.isNotEmpty ?? false) ||
      (sale.buyerAddress?.isNotEmpty ?? false);

  /// True once a sale has items from more than one calendar day — i.e. it
  /// was produced by "Merge Sales" — so print/detail views know to show
  /// each item's date instead of rendering as an ordinary single-date sale.
  bool _isMergedSale(Sale sale) => sale.items
          .map((item) {
            final d = item.effectiveDate(sale);
            return DateTime(d.year, d.month, d.day);
          })
          .toSet()
          .length >
      1;

  /// Groups a sale's items by calendar day (oldest first), so a merged
  /// sale's print/detail views can show the date once per batch instead of
  /// repeating it on every line.
  List<MapEntry<DateTime, List<SaleItem>>> _groupItemsByDate(Sale sale) {
    final groups = <DateTime, List<SaleItem>>{};
    for (final item in sale.items) {
      final d = item.effectiveDate(sale);
      groups.putIfAbsent(DateTime(d.year, d.month, d.day), () => []).add(item);
    }
    final entries = groups.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return entries;
  }

  /// Amount a printed UPI QR asks for: what is still due on a credit sale,
  /// otherwise the bill total. 0 = no QR (turned off, or nothing due).
  double _upiQrAmountFor(Sale sale,
      {bool isEstimate = false, bool showUpiQr = false, bool force = false}) {
    if (!showUpiQr && !force) return 0;
    final amount =
        !isEstimate && sale.isCredit ? sale.amountDue : sale.totalAmount;
    return amount > 0 ? double.parse(amount.toStringAsFixed(2)) : 0;
  }

  Future<pw.Document> _generateInvoicePdf(
    Sale sale, {
    bool isEstimate = false,
    bool showBankDetails = false,
    bool showUpiQr = false,
  }) async {
    final upiAmount = _upiQrAmountFor(sale,
        isEstimate: isEstimate, showUpiQr: showUpiQr);
    final pdf = pw.Document(
      theme: pw.ThemeData.withFont(fontFallback: await loadUnicodeFallbackFonts()),
    );
    final logoImage = await loadShopLogo();
    final due = sale.amountDue;
    final merged = _isMergedSale(sale);
    final gst = _gstFor(sale);
    final discount = _discountOf(sale);
    final serials = _serialsFor(sale);
    final docTitle = isEstimate ? 'Estimate' : 'Tax Invoice';

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        maxPages: 50,
        build: (context) {
          return [
            pw.Center(
              child: pw.Text(
                docTitle,
                style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold),
              ),
            ),
            pw.SizedBox(height: 8),

            // Header: seller details + invoice meta. Kept as its own bordered
            // box (rather than one giant box wrapping the whole invoice) so a
            // long items table below can flow across pages on its own — a
            // Container isn't spannable, so anything nested inside one giant
            // Container silently fails to render if it doesn't fit one page.
            pw.Container(
              width: double.infinity,
              decoration: _sectionBorder(),
              child: pw.Row(
                children: [
                  pw.Expanded(
                    flex: 3,
                    child: pw.Container(
                      padding: const pw.EdgeInsets.all(8),
                      decoration: const pw.BoxDecoration(
                        border: pw.Border(
                          right: pw.BorderSide(color: PdfColors.black, width: 0.8),
                        ),
                      ),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          if (logoImage != null)
                            pw.Container(
                              width: 36,
                              height: 36,
                              margin: const pw.EdgeInsets.only(bottom: 4),
                              child: pw.Image(logoImage),
                            ),
                          pw.Text(
                            'Guru Nanak Traders',
                            style: pw.TextStyle(
                              fontSize: 15,
                              fontWeight: pw.FontWeight.bold,
                            ),
                          ),
                          pw.Text(
                            'Nandpur, Teh. Amb, Distt. Una (H.P.)',
                            style: const pw.TextStyle(fontSize: 9),
                          ),
                          pw.Text(
                            'GSTIN/UIN: $_shopGstin',
                            style: const pw.TextStyle(fontSize: 9),
                          ),
                          pw.Text(
                            'State Name: Himachal Pradesh, Code: 02',
                            style: pw.TextStyle(fontSize: 9),
                          ),
                          pw.Text(
                            'Contact: +91-7696379802',
                            style: pw.TextStyle(fontSize: 9),
                          ),
                          pw.SizedBox(height: 3),
                          pw.Text(
                            _dealerTagline1,
                            style: pw.TextStyle(fontSize: 8, fontStyle: pw.FontStyle.italic),
                          ),
                          pw.Text(
                            _dealerTagline2,
                            style: pw.TextStyle(fontSize: 8, fontStyle: pw.FontStyle.italic),
                          ),
                        ],
                      ),
                    ),
                  ),
                  pw.Expanded(
                    flex: 2,
                    child: pw.Container(
                      padding: const pw.EdgeInsets.all(8),
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          _invoiceMetaRow(
                              isEstimate ? 'Estimate No.' : 'Invoice No.',
                              '${sale.invoiceNumber}'),
                          pw.SizedBox(height: 4),
                          _invoiceMetaRow(
                              'Dated', DateFormat('dd/MM/yyyy').format(sale.createdAt)),
                          if (!isEstimate) ...[
                            pw.SizedBox(height: 4),
                            _invoiceMetaRow('Mode of Payment', sale.paymentMethod.label),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            if (_hasBuyerInfo(sale))
              pw.Container(
                width: double.infinity,
                decoration: _sectionBorder(),
                padding: const pw.EdgeInsets.all(8),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      'Buyer (Bill To)',
                      style: pw.TextStyle(
                        fontSize: 9,
                        fontWeight: pw.FontWeight.bold,
                        color: PdfColors.grey700,
                      ),
                    ),
                    pw.SizedBox(height: 2),
                    if (sale.buyerName?.isNotEmpty ?? false)
                      pw.Text(sale.buyerName!,
                          style: pw.TextStyle(
                              fontSize: 11, fontWeight: pw.FontWeight.bold)),
                    if (sale.buyerPhone?.isNotEmpty ?? false)
                      pw.Text('Contact: ${sale.buyerPhone}',
                          style: const pw.TextStyle(fontSize: 9)),
                    if (sale.buyerAddress?.isNotEmpty ?? false)
                      pw.Text(sale.buyerAddress!,
                          style: const pw.TextStyle(fontSize: 9)),
                  ],
                ),
              ),

            // Items table(s) — a plain Table can span across pages on its
            // own, unlike a Container, so a long item list no longer
            // silently fails to render when it doesn't fit on one page. A
            // merged sale gets one table per original purchase date, each
            // preceded by a date label shown once for that whole batch
            // rather than repeated on every line.
            if (merged)
              ..._groupItemsByDate(sale).expand((group) => [
                    pw.Padding(
                      padding: const pw.EdgeInsets.only(top: 8, bottom: 3),
                      child: pw.Text(
                        'Added: ${DateFormat('dd MMM yyyy').format(group.key)}',
                        style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold),
                      ),
                    ),
                    _itemsTable(group.value, gst.lines, serials, withDiscount: discount > 0),
                  ])
            else
              _itemsTable(sale.items, gst.lines, serials, withDiscount: discount > 0),

            // Totals
            pw.Container(
              width: double.infinity,
              decoration: _sectionBorder(),
              padding: const pw.EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.end,
                children: [
                  _plainTotalRow('Taxable Value', gst.gst.taxable),
                  _plainTotalRow('CGST @ $_halfRateLabel%', gst.gst.halfGst),
                  _plainTotalRow('SGST @ $_halfRateLabel%', gst.gst.halfGst),
                  if (gst.gst.hasRoundOff)
                    _plainTotalRow('Round off', gst.gst.roundOff, signed: true),
                  pw.SizedBox(height: 4),
                  pw.Container(
                    width: 260,
                    padding: const pw.EdgeInsets.only(top: 4),
                    decoration: const pw.BoxDecoration(
                      border: pw.Border(
                        top: pw.BorderSide(color: PdfColors.black, width: 0.8),
                      ),
                    ),
                    child: pw.Row(
                      mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                      children: [
                        pw.Text('Total',
                            style: pw.TextStyle(
                                fontSize: 13, fontWeight: pw.FontWeight.bold)),
                        pw.Text('INR ${sale.totalAmount.toStringAsFixed(2)}',
                            style: pw.TextStyle(
                                fontSize: 13, fontWeight: pw.FontWeight.bold)),
                      ],
                    ),
                  ),
                  if (discount > 0) ...[
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'Discount given: INR ${discount.toStringAsFixed(2)} (already in the rates above)',
                      style: const pw.TextStyle(fontSize: 9, color: PdfColors.green800),
                    ),
                  ],
                  if (!isEstimate && sale.isCredit && due > 0) ...[
                    pw.SizedBox(height: 4),
                    pw.Text(
                      'Amount Due: INR ${due.toStringAsFixed(2)}',
                      style: pw.TextStyle(
                        fontSize: 11,
                        fontWeight: pw.FontWeight.bold,
                        color: PdfColors.red700,
                      ),
                    ),
                  ],
                ],
              ),
            ),

            // Amount in words
            pw.Container(
              width: double.infinity,
              decoration: _sectionBorder(),
              padding: const pw.EdgeInsets.all(8),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(
                    'Amount Chargeable (in words)',
                    style: pw.TextStyle(fontSize: 9, fontStyle: pw.FontStyle.italic),
                  ),
                  pw.SizedBox(height: 2),
                  pw.Text(
                    amountInWords(sale.totalAmount),
                    style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
                  ),
                  if (sale.notes != null && sale.notes!.isNotEmpty) ...[
                    pw.SizedBox(height: 8),
                    pw.Text('Notes: ${sale.notes}',
                        style: const pw.TextStyle(fontSize: 9)),
                  ],
                ],
              ),
            ),

            if (showBankDetails) bankDetailsPdfSection(_sectionBorder()),
            if (upiAmount > 0)
              upiQrPdfSection(upiAmount, _sectionBorder(),
                  note: 'Bill ${sale.invoiceNumber}'),

            // Declaration + signature
            pw.Container(
              width: double.infinity,
              decoration: _sectionBorder(),
              padding: const pw.EdgeInsets.all(8),
              child: pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Expanded(
                    flex: 3,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Text(
                          'Declaration',
                          style: pw.TextStyle(
                            fontSize: 8,
                            decoration: pw.TextDecoration.underline,
                          ),
                        ),
                        pw.SizedBox(height: 2),
                        pw.Text(
                          isEstimate
                              ? 'This is a price estimate, not a tax '
                                  'invoice or a demand for payment. Prices '
                                  'are subject to change.'
                              : 'We declare that this invoice shows the '
                                  'actual price of the goods described and '
                                  'that all particulars are true and correct.',
                          style: pw.TextStyle(fontSize: 8),
                        ),
                      ],
                    ),
                  ),
                  pw.Expanded(
                    flex: 2,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.end,
                      children: [
                        pw.Text(
                          'for Guru Nanak Traders',
                          style:
                              pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
                        ),
                        pw.SizedBox(height: 28),
                        pw.Text('Authorised Signatory', style: pw.TextStyle(fontSize: 9)),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            pw.SizedBox(height: 8),
            pw.Center(
              child: pw.Text(
                isEstimate
                    ? 'This is a Computer Generated Estimate'
                    : 'This is a Computer Generated Invoice',
                style: pw.TextStyle(fontSize: 9, fontStyle: pw.FontStyle.italic),
              ),
            ),
          ];
        },
      ),
    );

    return pdf;
  }

  Future<pw.Document> _generateThermalInvoicePdf(
    Sale sale,
    ThermalRollSize thermalSize, {
    bool isEstimate = false,
    bool showBankDetails = false,
    bool showUpiQr = false,
    double offsetMm = 0,
    double pageLengthMm = thermalPageLengthDefaultMm,
  }) async {
    final upiAmount = _upiQrAmountFor(sale,
        isEstimate: isEstimate, showUpiQr: showUpiQr);
    final pdf = pw.Document(
      theme: pw.ThemeData.withFont(fontFallback: await loadUnicodeFallbackFonts()),
    );
    final logoImage = await loadShopLogo();
    final due = sale.amountDue;
    final merged = _isMergedSale(sale);
    final gst = _gstFor(sale);
    final discount = _discountOf(sale);
    final serials = _serialsFor(sale);

    pw.Widget dashedDivider() => pw.Text(
          '--------------------------------',
          style: const pw.TextStyle(fontSize: 8),
          textAlign: pw.TextAlign.center,
        );

    // Width is always the true physical printable width for the chosen
    // roll size — thermal/POS drivers often misreport it (see
    // bill_preview_screen.dart's identical branch). Height used to be one
    // single pw.Page auto-grown
    // to fit the entire invoice, however tall — that produces a complete,
    // correct PDF, but a long invoice still printed (and even *previewed*
    // in the browser's own print dialog) with items silently missing past
    // some point, and relying on the OS/driver's negotiated page height
    // didn't fix it either. Something in the browser's own PDF rendering/
    // print pipeline can't handle one extremely tall page, so this is
    // built as several fixed-height chunks via MultiPage instead — a
    // continuous-roll printer prints sequential same-width pages
    // back-to-back with no real gap, so it still reads as one unbroken
    // invoice regardless of how many chunks it takes.
    final children = [
              pw.Center(
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.center,
                  children: [
                    if (logoImage != null)
                      pw.Container(
                        width: 36,
                        height: 36,
                        margin: const pw.EdgeInsets.only(bottom: 4),
                        child: pw.Image(logoImage),
                      ),
                    pw.Text(
                      'Guru Nanak Traders',
                      textAlign: pw.TextAlign.center,
                      style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold),
                    ),
                    pw.Text(
                      'Mobile: 7696379802',
                      textAlign: pw.TextAlign.center,
                      style: const pw.TextStyle(fontSize: 8),
                    ),
                    pw.Text(
                      'Nandpur, Teh. Amb, Distt. Una (H.P.)',
                      textAlign: pw.TextAlign.center,
                      style: const pw.TextStyle(fontSize: 8),
                    ),
                    pw.Text(
                      'GSTIN: $_shopGstin',
                      textAlign: pw.TextAlign.center,
                      style: const pw.TextStyle(fontSize: 8),
                    ),
                    pw.Text(
                      _dealerTagline1,
                      textAlign: pw.TextAlign.center,
                      style: pw.TextStyle(fontSize: 7, fontStyle: pw.FontStyle.italic),
                    ),
                    pw.Text(
                      _dealerTagline2,
                      textAlign: pw.TextAlign.center,
                      style: pw.TextStyle(fontSize: 7, fontStyle: pw.FontStyle.italic),
                    ),
                  ],
                ),
              ),
              pw.SizedBox(height: 6),
              dashedDivider(),
              pw.SizedBox(height: 4),

              pw.Text(
                '${isEstimate ? 'Estimate' : 'Tax Invoice'} #: ${sale.invoiceNumber}',
                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
              ),
              pw.Text(
                isEstimate
                    ? 'Date: ${DateFormat('dd/MM/yyyy').format(sale.createdAt)}'
                    : 'Date: ${DateFormat('dd/MM/yyyy').format(sale.createdAt)}  '
                        'Time: ${DateFormat('hh:mm a').format(sale.createdAt)}',
                style: const pw.TextStyle(fontSize: 8),
              ),
              pw.SizedBox(height: 4),
              if (_hasBuyerInfo(sale)) ...[
                pw.Text(
                  'BILL TO',
                  style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                ),
                if (sale.buyerName?.isNotEmpty ?? false)
                  pw.Text(sale.buyerName!,
                      style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold)),
                if (sale.buyerPhone?.isNotEmpty ?? false)
                  pw.Text(sale.buyerPhone!, style: const pw.TextStyle(fontSize: 8)),
                if (sale.buyerAddress?.isNotEmpty ?? false)
                  pw.Text(sale.buyerAddress!, style: const pw.TextStyle(fontSize: 8)),
                pw.SizedBox(height: 4),
                dashedDivider(),
                pw.SizedBox(height: 4),
              ],

              // A merged sale shows the date once per batch, right before
              // that batch's items, rather than repeating it on every line.
              ..._groupItemsByDate(sale).expand((group) => [
                    if (merged) ...[
                      pw.Text(
                        'Added: ${DateFormat('dd MMM yyyy').format(group.key)}',
                        style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                      ),
                      pw.SizedBox(height: 2),
                    ],
                    ...group.value.map((item) {
                      final line = gst.lines[item]!;
                      final qtyLabel =
                          item.qtyLabel;
                      // Inseparable: a receipt spans several pages, and a bare Column is
                      // allowed to split across a page break — leaving an item's name on
                      // one page and its qty × rate line on the next, under the wrong name.
                      return pw.Inseparable(child: pw.Padding(
                        padding: const pw.EdgeInsets.only(bottom: 4),
                        child: pw.Column(
                          crossAxisAlignment: pw.CrossAxisAlignment.start,
                          children: [
                            pw.Text(
                              '${serials[item]}. ${item.productName} (${item.productSize})',
                              style:
                                  pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                            ),
                            pw.Row(
                              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                              children: [
                                pw.Text(
                                    _originalRateOf(item) != null
                                        ? '$qtyLabel x ${formatRate(line.rate)} '
                                            '(Rate ${formatRate(_originalRateOf(item)!)})'
                                        : '$qtyLabel x ${formatRate(line.rate)}',
                                    style: const pw.TextStyle(fontSize: 8)),
                                pw.Text('INR ${line.amount.toStringAsFixed(2)}',
                                    style: const pw.TextStyle(fontSize: 8)),
                              ],
                            ),
                          ],
                        ),
                      ));
                    }),
                  ]),

              dashedDivider(),
              pw.SizedBox(height: 4),

              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('Taxable Value', style: const pw.TextStyle(fontSize: 8)),
                  pw.Text('INR ${gst.gst.taxable.toStringAsFixed(2)}',
                      style: const pw.TextStyle(fontSize: 8)),
                ],
              ),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('CGST @ $_halfRateLabel%', style: const pw.TextStyle(fontSize: 8)),
                  pw.Text('INR ${gst.gst.halfGst.toStringAsFixed(2)}',
                      style: const pw.TextStyle(fontSize: 8)),
                ],
              ),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('SGST @ $_halfRateLabel%', style: const pw.TextStyle(fontSize: 8)),
                  pw.Text('INR ${gst.gst.halfGst.toStringAsFixed(2)}',
                      style: const pw.TextStyle(fontSize: 8)),
                ],
              ),
              if (gst.gst.hasRoundOff)
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('Round off', style: const pw.TextStyle(fontSize: 8)),
                    pw.Text('INR ${formatRoundOff(gst.gst.roundOff)}',
                        style: const pw.TextStyle(fontSize: 8)),
                  ],
                ),
              pw.SizedBox(height: 4),

              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('TOTAL',
                      style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
                  pw.Text('INR ${sale.totalAmount.toStringAsFixed(2)}',
                      style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
                ],
              ),
              if (discount > 0)
                pw.Text('Discount given: INR ${discount.toStringAsFixed(2)}',
                    style: const pw.TextStyle(fontSize: 8)),
              pw.SizedBox(height: 4),
              dashedDivider(),
              pw.SizedBox(height: 4),

              if (!isEstimate) ...[
                pw.Text(
                  'Payment: ${sale.paymentMethod.label}',
                  style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                ),
                if (sale.isCredit && due > 0) ...[
                  pw.Text(
                    'Due: INR ${due.toStringAsFixed(2)}',
                    style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                  ),
                ],
              ],

              if (sale.notes != null && sale.notes!.isNotEmpty) ...[
                pw.SizedBox(height: 2),
                pw.Text('Notes: ${sale.notes}', style: const pw.TextStyle(fontSize: 8)),
              ],

              if (showBankDetails) ...[
                pw.SizedBox(height: 4),
                dashedDivider(),
                pw.SizedBox(height: 4),
                ...bankDetailsThermalLines(),
              ],

              if (upiAmount > 0) ...[
                pw.SizedBox(height: 4),
                dashedDivider(),
                pw.SizedBox(height: 4),
                ...upiQrThermalLines(upiAmount,
                    note: 'Bill ${sale.invoiceNumber}'),
              ],

              pw.SizedBox(height: 6),
              pw.Center(
                child: pw.Text(
                  'Thank you for your business!',
                  textAlign: pw.TextAlign.center,
                  style: pw.TextStyle(fontSize: 8, fontStyle: pw.FontStyle.italic),
                ),
              ),
              pw.SizedBox(height: 10),
    ];

    pdf.addPage(
      pw.MultiPage(
        pageFormat: thermalPageFormat(thermalSize,
            offsetMm: offsetMm, pageLengthMm: pageLengthMm),
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        maxPages: 200,
        build: (context) => children,
      ),
    );

    return pdf;
  }

  pw.BoxDecoration _sectionBorder() => pw.BoxDecoration(
        border: pw.Border.all(color: PdfColors.black, width: 0.8),
      );

  pw.Widget _invoiceMetaRow(String label, String value) {
    return pw.Row(
      children: [
        pw.SizedBox(
          width: 70,
          child: pw.Text(label, style: const pw.TextStyle(fontSize: 9)),
        ),
        pw.Expanded(
          child: pw.Text(value,
              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
        ),
      ],
    );
  }

  pw.Widget _plainTotalRow(String label, double amount, {bool signed = false}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.only(bottom: 2),
      child: pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.end,
        children: [
          pw.SizedBox(
            width: 150,
            child: pw.Text(label,
                textAlign: pw.TextAlign.right, style: const pw.TextStyle(fontSize: 10)),
          ),
          pw.SizedBox(width: 12),
          pw.SizedBox(
            width: 90,
            child: pw.Text(
                'INR ${signed ? formatRoundOff(amount) : amount.toStringAsFixed(2)}',
                textAlign: pw.TextAlign.right, style: const pw.TextStyle(fontSize: 10)),
          ),
        ],
      ),
    );
  }

  /// The standard Description/Qty/Rate/Amount items table used on the A4
  /// invoice, built once per date batch for a merged sale or once for the
  /// whole sale otherwise.
  pw.Widget _itemsTable(List<SaleItem> items, Map<SaleItem, GstLine> gstLines,
      Map<SaleItem, int> serials,
      {bool withDiscount = false}) {
    return pw.Table(
      border: pw.TableBorder(
        top: const pw.BorderSide(color: PdfColors.black, width: 0.8),
        bottom: const pw.BorderSide(color: PdfColors.black, width: 0.8),
        left: const pw.BorderSide(color: PdfColors.black, width: 0.8),
        right: const pw.BorderSide(color: PdfColors.black, width: 0.8),
        horizontalInside: const pw.BorderSide(color: PdfColors.grey400, width: 0.5),
        verticalInside: const pw.BorderSide(color: PdfColors.grey400, width: 0.5),
      ),
      columnWidths: withDiscount
          ? const {
              0: pw.FlexColumnWidth(0.6),
              1: pw.FlexColumnWidth(3),
              2: pw.FlexColumnWidth(1),
              3: pw.FlexColumnWidth(1.3),
              4: pw.FlexColumnWidth(1.3),
              5: pw.FlexColumnWidth(1.5),
            }
          : const {
              0: pw.FlexColumnWidth(0.6),
              1: pw.FlexColumnWidth(3),
              2: pw.FlexColumnWidth(1),
              3: pw.FlexColumnWidth(1.5),
              4: pw.FlexColumnWidth(1.5),
            },
      children: [
        pw.TableRow(
          decoration: const pw.BoxDecoration(color: PdfColors.grey300),
          children: [
            _buildPdfTableCell('S.No', bold: true),
            _buildPdfTableCell('Description of Goods', bold: true),
            _buildPdfTableCell('Qty', bold: true),
            _buildPdfTableCell('Rate (Excl. GST)', bold: true),
            if (withDiscount) _buildPdfTableCell('Disc. Rate', bold: true),
            _buildPdfTableCell('Amount', bold: true),
          ],
        ),
        ...items.map((item) {
          // Item rows show the tax-exclusive rate/amount, so the Amount
          // column sums to the Taxable Value shown below.
          final line = gstLines[item]!;
          return pw.TableRow(
            children: [
              _buildPdfTableCell('${serials[item]}'),
              _buildPdfTableCell('${item.productName} (${item.productSize})'),
              _buildPdfTableCell(
                  item.qtyLabel),
              _buildPdfTableCell(
                  'INR ${formatRate(_originalRateOf(item) ?? line.rate)}'),
              if (withDiscount) _buildPdfTableCell('INR ${formatRate(line.rate)}'),
              _buildPdfTableCell('INR ${line.amount.toStringAsFixed(2)}'),
            ],
          );
        }),
      ],
    );
  }

  pw.Widget _buildPdfTableCell(String text, {bool bold = false}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.all(2),
      child: pw.Text(
        text,
        style: pw.TextStyle(
          fontSize: 8,
          fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
        ),
      ),
    );
  }

  Future<void> _refreshSales() async {
    _salesService.clearCache();
    setState(() {});
  }

  /// Builds one PDF with every sale of a chosen month laid out as a compact
  /// tax-invoice, one after another — a "bill book" to hand-copy into the
  /// paper books submitted to the CA each month.
  Future<void> _exportMonthlyBillBook() async {
    final config = await showDialog<_BillBookConfig>(
      context: context,
      builder: (_) => const _MonthlyBillBookDialog(),
    );
    if (config == null || !mounted) return;

    final start = DateTime(config.month.year, config.month.month, 1);
    final end = DateTime(config.month.year, config.month.month + 1, 1)
        .subtract(const Duration(seconds: 1));
    final monthLabel = DateFormat('MMMM yyyy').format(start);

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );

    List<Sale> monthSales;
    try {
      final sales =
          await _salesService.getSalesInRange(startDate: start, endDate: end);
      monthSales =
          sales.where((s) => !s.isMock && config.which.includes(s)).toList();
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // dismiss loader
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error loading sales: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    if (!mounted) return;
    Navigator.pop(context); // dismiss loader

    if (monthSales.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(config.which == _BillBookSales.all
              ? 'No sales recorded for $monthLabel'
              : 'No ${config.which.pdfLabel.toLowerCase()} for $monthLabel'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    try {
      final thermalSize = config.thermalSize;
      final offsetMm = await SettingsService().getThermalOffsetMm();
      final pageLengthMm = await SettingsService().getThermalPageLengthMm();
      await Printing.layoutPdf(
        name: 'Bill Book ${DateFormat('MMM yyyy').format(start)}'
            '${config.which == _BillBookSales.all ? '' : ' ${config.which.pdfLabel}'}',
        format: thermalSize != null
            ? thermalPageFormat(thermalSize,
                offsetMm: offsetMm, pageLengthMm: pageLengthMm)
            : PdfPageFormat.a4,
        // The negotiated format is ignored, as for single bills: print
        // dialogs misreport paper size.
        onLayout: (_) async {
          final doc = await buildMonthlyBillBookPdf(
            thermalSize: thermalSize,
            thermalOffsetMm: offsetMm,
            thermalPageLengthMm: pageLengthMm,
            sales: monthSales,
            month: start,
            showGst: config.showGst,
            gstRate: config.gstRate,
            combine: config.combine,
            maxItemsPerBill: config.maxItemsPerBill,
            separateBuyers: config.separateBuyers,
            itemWise: config.itemWise,
            salesLabel: config.which == _BillBookSales.all
                ? null
                : config.which.pdfLabel,
          );
          return doc.save();
        },
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error building bill book: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Map<String, DateTime> _getDateRange() {
    final now = DateTime.now();
    DateTime startDate;
    DateTime endDate = DateTime(now.year, now.month, now.day, 23, 59, 59);

    switch (_selectedTimeSpan) {
      case TimeSpan.today:
        startDate = DateTime(now.year, now.month, now.day);
        break;
      case TimeSpan.yesterday:
        final yesterday = now.subtract(const Duration(days: 1));
        startDate = DateTime(yesterday.year, yesterday.month, yesterday.day);
        endDate = DateTime(yesterday.year, yesterday.month, yesterday.day, 23, 59, 59);
        break;
      case TimeSpan.last7Days:
        startDate = now.subtract(const Duration(days: 7));
        break;
      case TimeSpan.last30Days:
        startDate = now.subtract(const Duration(days: 30));
        break;
      case TimeSpan.thisMonth:
        startDate = DateTime(now.year, now.month, 1);
        break;
      case TimeSpan.lastMonth:
        final lastMonth = DateTime(now.year, now.month - 1, 1);
        startDate = lastMonth;
        endDate = DateTime(now.year, now.month, 0, 23, 59, 59);
        break;
      case TimeSpan.last3Months:
        startDate = DateTime(now.year, now.month - 3, now.day);
        break;
      case TimeSpan.last6Months:
        startDate = DateTime(now.year, now.month - 6, now.day);
        break;
      case TimeSpan.thisYear:
        startDate = DateTime(now.year, 1, 1);
        break;
      case TimeSpan.custom:
        startDate = _customStartDate ?? DateTime(2000, 1, 1);
        endDate = _customEndDate ?? now;
        break;
      case TimeSpan.allTime:
        startDate = DateTime(2000, 1, 1);
        endDate = DateTime(2100, 12, 31);
        break;
    }

    return {'start': startDate, 'end': endDate};
  }

  List<Sale> _filterSalesByDateRange(List<Sale> sales) {
    if (_selectedTimeSpan == TimeSpan.allTime) return sales;

    final range = _getDateRange();
    final startDate = range['start']!;
    final endDate = range['end']!;

    return sales.where((sale) {
      return sale.createdAt.isAfter(startDate) && sale.createdAt.isBefore(endDate);
    }).toList();
  }

  /// One box for buyer and items together — see [matchSaleSearch].
  List<Sale> _filterSalesBySearch(List<Sale> sales) {
    _searchBuyerOnly = false;
    if (_searchQuery.trim().isEmpty) return sales;
    final found = searchSales(sales, _searchQuery);
    _searchBuyerOnly = found.buyerOnly;
    return [for (final r in found.results) r.$1];
  }

  /// Set by [_filterSalesBySearch]: names in the search were matched to
  /// buyers only (see [searchSales]), so cards and details must match the
  /// same way.
  bool _searchBuyerOnly = false;

  SaleSearchMatch? _matchOf(Sale sale) =>
      matchSaleSearch(sale, _searchQuery, buyerOnly: _searchBuyerOnly);

  List<Sale> _filterSalesByOptions(List<Sale> sales) {
    if (_activeFilterCount == 0) return sales;
    return sales.where((sale) {
      if (_methodFilter.isNotEmpty &&
          !_methodFilter.contains(sale.paymentMethod)) {
        return false;
      }
      if (_kindFilter == _SaleKind.retail && sale.isShopkeeperSale) return false;
      if (_kindFilter == _SaleKind.shopkeeper && !sale.isShopkeeperSale) {
        return false;
      }
      if (_referrerFilter != null &&
          sale.referrerName?.trim() != _referrerFilter) {
        return false;
      }
      return true;
    }).toList();
  }

  List<Sale> _filterSalesByCreditDue(List<Sale> sales) {
    if (!_creditDueOnly) return sales;
    return sales.where((sale) => sale.isCredit && !sale.isFullyPaid).toList();
  }

  Map<String, dynamic> _calculateDetailedStats(List<Sale> sales) {
    if (sales.isEmpty) {
      return {
        'totalSales': 0,
        'totalRevenue': 0.0,
        'totalProfit': 0.0,
        'totalCost': 0.0,
        'profitPercentage': 0.0,
        'itemsSold': 0,
        'averageSaleValue': 0.0,
        'averageProfit': 0.0,
      };
    }

    double totalRevenue = 0;
    double totalCost = 0;
    double totalProfit = 0;
    double itemsSold = 0;

    for (final sale in sales) {
      totalRevenue += sale.totalAmount;

      for (final item in sale.items) {
        final cost = item.purchasePrice * item.quantity;
        final profit = (item.salePrice - item.purchasePrice) * item.quantity;

        totalCost += cost;
        totalProfit += profit;
        itemsSold += item.quantity;
      }
    }

    final profitPercentage = totalCost > 0 ? (totalProfit / totalCost) * 100 : 0;
    final averageSaleValue = sales.isNotEmpty ? totalRevenue / sales.length : 0;
    final averageProfit = sales.isNotEmpty ? totalProfit / sales.length : 0;

    return {
      'totalSales': sales.length,
      'totalRevenue': totalRevenue,
      'totalProfit': totalProfit,
      'totalCost': totalCost,
      'profitPercentage': profitPercentage,
      'itemsSold': itemsSold,
      'averageSaleValue': averageSaleValue,
      'averageProfit': averageProfit,
    };
  }

  void _showTimeSpanPicker() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) => _TimeSpanPickerBottomSheet(
        selectedTimeSpan: _selectedTimeSpan,
        customStartDate: _customStartDate,
        customEndDate: _customEndDate,
        onTimeSpanSelected: (timeSpan, startDate, endDate) {
          setState(() {
            _selectedTimeSpan = timeSpan;
            _customStartDate = startDate;
            _customEndDate = endDate;
          });
          Navigator.pop(context);
        },
      ),
    );
  }

  String _getTimeSpanLabel() {
    switch (_selectedTimeSpan) {
      case TimeSpan.today:
        return 'Today';
      case TimeSpan.yesterday:
        return 'Yesterday';
      case TimeSpan.last7Days:
        return 'Last 7 Days';
      case TimeSpan.last30Days:
        return 'Last 30 Days';
      case TimeSpan.thisMonth:
        return 'This Month';
      case TimeSpan.lastMonth:
        return 'Last Month';
      case TimeSpan.last3Months:
        return 'Last 3 Months';
      case TimeSpan.last6Months:
        return 'Last 6 Months';
      case TimeSpan.thisYear:
        return 'This Year';
      case TimeSpan.allTime:
        return 'All Time';
      case TimeSpan.custom:
        return 'Custom Range';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.page,
      // On phones the header slides away while scrolling sales and comes
      // back on scrolling up.
      body: CollapsingHeader(
        statusBarColor: AppColors.page,
        // Header with filters — replaced by a selection toolbar while
        // picking sales to merge.
        header: _selectionMode
            ? _buildSelectionBar()
            : GradientHeader(
            title: 'Sales',
            subtitle: 'Bills, payments and returns',
            padding: EdgeInsets.fromLTRB(_isDesktop ? 24 : 16,
                _isDesktop ? 22 : 14, _isDesktop ? 24 : 16, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    // Time period selector
                    Expanded(
                      child: InkWell(
                        onTap: _showTimeSpanPicker,
                        borderRadius: BorderRadius.circular(AppRadii.control),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 14,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.calendar_month_rounded,
                                  size: 20, color: AppColors.blue),
                              const SizedBox(width: 12),
                              Text(
                                _getTimeSpanLabel(),
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const Spacer(),
                              const Icon(Icons.keyboard_arrow_down, size: 20),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),

                    // All credit sales in one list
                    Tooltip(
                      message: 'Credit sales',
                      child: InkWell(
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const CreditSalesScreen()),
                        ),
                        borderRadius: BorderRadius.circular(AppRadii.control),
                        child: Container(
                          padding: EdgeInsets.symmetric(
                              horizontal: _isDesktop || _isTablet ? 14 : 12,
                              vertical: 12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.hourglass_top_rounded,
                                  color: Color(0xFFD97706)),
                              if (_isDesktop || _isTablet) ...[
                                const SizedBox(width: 8),
                                const Text('Credit sales',
                                    style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.navy)),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),

                    // Settings menu
                    PopupMenuButton<String>(
                      icon: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Icon(Icons.more_vert,
                            color: AppColors.navy),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      onSelected: (value) {
                        if (value == 'mode') {
                          setState(() {
                            _useStreamMode = !_useStreamMode;
                          });
                        } else if (value == 'refresh') {
                          _refreshSales();
                        } else if (value == 'billbook') {
                          _exportMonthlyBillBook();
                        }
                      },
                      itemBuilder: (context) => [
                        PopupMenuItem(
                          value: 'billbook',
                          child: Row(
                            children: [
                              const Icon(Icons.menu_book_outlined, size: 20),
                              const SizedBox(width: 12),
                              const Text('Monthly bill book (PDF)'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'mode',
                          child: Row(
                            children: [
                              Icon(
                                _useStreamMode ? Icons.stream : Icons.cached,
                                size: 20,
                              ),
                              const SizedBox(width: 12),
                              Text(_useStreamMode ? 'Real-time Mode' : 'Cached Mode'),
                              const Spacer(),
                              Icon(
                                _useStreamMode ? Icons.check : null,
                                size: 16,
                                color: Colors.green,
                              ),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'refresh',
                          child: Row(
                            children: [
                              const Icon(Icons.refresh, size: 20),
                              const SizedBox(width: 12),
                              const Text('Refresh'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Search bar
                TextField(
                  controller: _searchController,
                  onChanged: (value) {
                    setState(() {
                      _searchQuery = value;
                    });
                  },
                  decoration: InputDecoration(
                    hintText: 'Search buyer and items — e.g. ramesh elbow 1',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchQuery.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {
                                _searchQuery = '';
                              });
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: Colors.white,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                  FilterChip(
                    label: const Text('Credit due'),
                    avatar: Icon(
                      Icons.schedule,
                      size: 18,
                      color: _creditDueOnly ? Colors.white : AppColors.coral,
                    ),
                    selected: _creditDueOnly,
                    showCheckmark: false,
                    backgroundColor: Colors.white,
                    selectedColor: AppColors.coral,
                    side: BorderSide.none,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    labelStyle: TextStyle(
                      color: _creditDueOnly ? Colors.white : AppColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                    onSelected: (value) {
                      setState(() => _creditDueOnly = value);
                    },
                  ),
                  FilterChip(
                    label: Text(_activeFilterCount > 0
                        ? 'Filters · $_activeFilterCount'
                        : 'Filters'),
                    avatar: Icon(
                      Icons.tune,
                      size: 18,
                      color: _activeFilterCount > 0
                          ? Colors.white
                          : AppColors.blue,
                    ),
                    selected: _activeFilterCount > 0,
                    showCheckmark: false,
                    backgroundColor: Colors.white,
                    selectedColor: AppColors.blue,
                    side: BorderSide.none,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    labelStyle: TextStyle(
                      color: _activeFilterCount > 0
                          ? Colors.white
                          : AppColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                    onSelected: (_) => _showFiltersSheet(),
                  ),
                  ActionChip(
                    label: const Text('Day summary'),
                    avatar: const Icon(Icons.point_of_sale,
                        size: 18, color: AppColors.green),
                    backgroundColor: Colors.white,
                    side: BorderSide.none,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    labelStyle: const TextStyle(
                      color: AppColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                    onPressed: _showDaySummary,
                  ),
                  ActionChip(
                    label: Text(_reminders.isEmpty
                        ? 'Reminders'
                        : 'Reminders (${_reminders.length})'),
                    avatar: Icon(Icons.notifications_active_outlined,
                        size: 18,
                        color: _reminders.isEmpty
                            ? AppColors.textMuted
                            : AppColors.stockOut),
                    backgroundColor: Colors.white,
                    side: BorderSide.none,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    labelStyle: const TextStyle(
                      color: AppColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                    onPressed: _openReminders,
                  ),
                  ],
                ),
              ],
            ),
          ),

        // Sales grid
        body: _useStreamMode ? _buildStreamView() : _buildCachedView(),
      ),
      // Phones start a sale from the bottom bar's New Sale button.
      floatingActionButton: _selectionMode ||
              MediaQuery.of(context).size.width < 768
          ? null
          : FloatingActionButton.extended(
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const RecordSaleScreen()),
          );
        },
        icon: const Icon(Icons.add),
        label: const Text('Record Sale'),
      ),
    );
  }

  Widget _buildSelectionBar() {
    final selectedCount = _selectedSaleIds.length;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: _isDesktop ? 24 : 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            IconButton(
              onPressed: _exitSelectionMode,
              icon: const Icon(Icons.close),
              tooltip: 'Cancel',
            ),
            Text(
              selectedCount == 0
                  ? 'Select sales to merge'
                  : '$selectedCount selected',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            FilledButton.icon(
              onPressed: selectedCount >= 2 ? _confirmMergeSelected : null,
              icon: const Icon(Icons.call_merge, size: 18),
              label: const Text('Merge'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStreamView() {
    return StreamBuilder<List<Sale>>(
      stream: _salesService.getSalesStream(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('Error: ${snapshot.error}'));
        }

        if (snapshot.connectionState == ConnectionState.waiting) {
          return _buildLoadingSkeleton();
        }

        _allLoadedSales = snapshot.data ?? [];
        var filteredSales = _filterSalesByDateRange(_allLoadedSales);
        filteredSales = _filterSalesBySearch(filteredSales);
        filteredSales = _filterSalesByCreditDue(filteredSales);
        filteredSales = _filterSalesByOptions(filteredSales);
        return _buildSalesContent(filteredSales);
      },
    );
  }

  Widget _buildCachedView() {
    return FutureBuilder<List<Sale>>(
      future: _salesService.getCachedSales(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('Error: ${snapshot.error}'));
        }

        if (snapshot.connectionState == ConnectionState.waiting) {
          return _buildLoadingSkeleton();
        }

        _allLoadedSales = snapshot.data ?? [];
        var filteredSales = _filterSalesByDateRange(_allLoadedSales);
        filteredSales = _filterSalesBySearch(filteredSales);
        filteredSales = _filterSalesByCreditDue(filteredSales);
        filteredSales = _filterSalesByOptions(filteredSales);
        return _buildSalesContent(filteredSales);
      },
    );
  }

  /// Shimmering placeholders for the summary and a few sale cards, shown
  /// while sales load.
  Widget _buildLoadingSkeleton() {
    final spacing = _getGridSpacing(context);
    final crossAxisCount = _getCrossAxisCount(context);
    return ListView(
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.all(spacing),
      children: [
        Row(
          children: [
            for (var i = 0; i < (crossAxisCount >= 3 ? 4 : 2); i++) ...[
              if (i > 0) SizedBox(width: spacing),
              const Expanded(child: ShimmerBox(height: 92, radius: AppRadii.card)),
            ],
          ],
        ),
        SizedBox(height: spacing * 1.5),
        const Align(
          alignment: Alignment.centerLeft,
          child: ShimmerBox(width: 140, height: 14),
        ),
        SizedBox(height: spacing),
        for (var r = 0; r < 2; r++) ...[
          Row(
            children: [
              for (var i = 0; i < crossAxisCount; i++) ...[
                if (i > 0) SizedBox(width: spacing),
                const Expanded(
                    child: ShimmerBox(height: 130, radius: AppRadii.card)),
              ],
            ],
          ),
          SizedBox(height: spacing),
        ],
      ],
    );
  }

  String _dayLabel(DateTime date) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(date.year, date.month, date.day);
    final diff = today.difference(that).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    return DateFormat('EEEE, d MMM yyyy').format(that);
  }

  /// Groups sales by calendar day. Relies on [sales] already being sorted
  /// newest-first — a plain [Map] preserves insertion order, so grouping in
  /// a single pass keeps day sections in the same newest-first order.
  Map<String, List<Sale>> _groupSalesByDay(List<Sale> sales) {
    final grouped = <String, List<Sale>>{};
    for (final sale in sales) {
      grouped.putIfAbsent(_dayLabel(sale.createdAt), () => []).add(sale);
    }
    return grouped;
  }

  Widget _buildSalesContent(List<Sale> sales) {
    _lastLoadedSales = sales;
    if (sales.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: const BoxDecoration(
                color: AppColors.blueTint,
                shape: BoxShape.circle,
              ),
              child: Icon(
                _searchQuery.isNotEmpty
                    ? Icons.search_off
                    : Icons.receipt_long_outlined,
                size: 56,
                color: AppColors.blue,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _searchQuery.isNotEmpty
                  ? 'No sales found for "$_searchQuery"'
                  : _activeFilterCount > 0 || _creditDueOnly
                      ? 'No sales match the filters'
                      : 'No sales yet',
              style: const TextStyle(
                fontSize: 18,
                color: AppColors.navy,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (_searchQuery.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                'Try searching for a different product',
                style: TextStyle(fontSize: 14, color: Colors.grey[500]),
              ),
            ] else if (_activeFilterCount > 0 || _creditDueOnly) ...[
              const SizedBox(height: 16),
              TextButton.icon(
                onPressed: () => setState(() {
                  _methodFilter = {};
                  _kindFilter = null;
                  _referrerFilter = null;
                  _creditDueOnly = false;
                }),
                icon: const Icon(Icons.filter_alt_off),
                label: const Text('Clear filters'),
              ),
            ] else if (!kIsWeb) ...[
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const RecordSaleScreen()),
                  );
                },
                icon: const Icon(Icons.add),
                label: const Text('Record First Sale'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 16,
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    }

    // Mock sales stay in the list (badged) but must not skew the summary
    // totals, so compute stats from real sales only.
    final stats =
        _calculateDetailedStats(sales.where((s) => !s.isMock).toList());
    final crossAxisCount = _getCrossAxisCount(context);
    final spacing = _getGridSpacing(context);
    final aspectRatio = _getChildAspectRatio(context);
    final groupedByDay = _groupSalesByDay(sales);

    return CustomScrollView(
      controller: _scrollController,
      slivers: [
        // Credit Due total — only while the Credit due filter is on.
        if (_creditDueOnly)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(spacing, spacing, spacing, 0),
              child: _CreditDueTotalCard(
                  sales: sales.where((s) => !s.isMock).toList()),
            ),
          ),

        // Summary Card
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(spacing),
            child: _SummaryCard(stats: stats),
          ),
        ),

        // One day-header + grid per calendar day, newest day first.
        for (final entry in groupedByDay.entries) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(spacing, 0, spacing, 8),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Text(
                    entry.key,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: AppColors.navy,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(child: Divider(color: AppColors.border)),
                  const SizedBox(width: 10),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: AppColors.blueTint,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${entry.value.length} sale${entry.value.length == 1 ? '' : 's'}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.blue,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: spacing),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                crossAxisSpacing: spacing,
                mainAxisSpacing: spacing,
                childAspectRatio: aspectRatio,
              ),
              delegate: SliverChildBuilderDelegate(
                    (context, index) {
                  final sale = entry.value[index];
                  return FadeSlideIn(
                    key: ValueKey('in_${sale.id}'),
                    delay: FadeSlideIn.stagger(index),
                    child: _SaleCard(
                    sale: sale,
                    selectionMode: _selectionMode,
                    selected: _selectedSaleIds.contains(sale.id),
                    onTap: () {
                      if (_selectionMode) {
                        _toggleSelection(sale);
                      } else {
                        _showSaleDetails(sale);
                      }
                    },
                    onLongPress: () {
                      if (_selectionMode) {
                        _toggleSelection(sale);
                      } else {
                        _enterSelectionMode(sale);
                      }
                    },
                    onEdit: () => _editSale(sale),
                    onDelete: () => _deleteSale(sale),
                    onReturn: () => _returnItems(sale),
                    onSplit: () => _splitSale(sale),
                    onPrint: () => _showPrintOptions(sale),
                    onConvertToEstimate: () => _convertSaleToEstimate(sale),
                    onRecordPayment: () => _recordPayment(sale),
                    onShare: () => _showShareOptions(sale),
                    onReminder: () => _toggleReminder(sale),
                    onReminderList: _reminders.containsKey(sale.id),
                    matchedItems: _matchOf(sale)?.items ?? const [],
                  ),
                  );
                },
                childCount: entry.value.length,
              ),
            ),
          ),
          SliverToBoxAdapter(child: SizedBox(height: spacing)),
        ],
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    _reminderSub = PaymentReminderService().watch().listen((r) {
      if (mounted) setState(() => _reminders = r);
    });
  }

  /// Adds [sale] to the payment reminder list, or takes it off.
  Future<void> _toggleReminder(Sale sale) async {
    final service = PaymentReminderService();
    final onList = _reminders.containsKey(sale.id);
    try {
      if (onList) {
        await service.remove(sale.id);
      } else {
        await service.add(sale.id);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(onList
            ? 'Bill #${sale.invoiceNumber} taken off the reminder list'
            : 'Bill #${sale.invoiceNumber} added to the reminder list'),
        action: onList
            ? null
            : SnackBarAction(label: 'Open list', onPressed: _openReminders),
        behavior: SnackBarBehavior.floating,
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not update the reminder list: $e'),
        backgroundColor: Colors.red,
      ));
    }
  }

  void _openReminders() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PaymentRemindersScreen(
          onRecordPayment: _recordPayment,
          onOpenSale: _showSaleDetails,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _reminderSub?.cancel();
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }
}

// ==========================================
// SUMMARY CARD - Single comprehensive card
// ==========================================
/// Total outstanding credit across the filtered (credit due) sales.
class _CreditDueTotalCard extends StatelessWidget {
  final List<Sale> sales;

  const _CreditDueTotalCard({required this.sales});

  @override
  Widget build(BuildContext context) {
    double totalDue = 0;
    double totalBilled = 0;
    double totalReceived = 0;
    for (final sale in sales) {
      totalDue += sale.amountDue;
      totalBilled += sale.totalAmount;
      totalReceived += sale.amountPaid;
    }
    final money = NumberFormat.currency(
        locale: 'en_IN', symbol: '₹', decimalDigits: 0);

    return FadeSlideIn(
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            colors: [AppColors.coral, Color(0xFFC61B37)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(14),
          boxShadow: [
            BoxShadow(
              color: AppColors.coral.withValues(alpha: 0.3),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(AppRadii.card),
              ),
              child: const Icon(Icons.schedule, color: Colors.white, size: 28),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Total Credit Due',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.85),
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 4),
                  CountUpText(
                    value: totalDue,
                    format: money.format,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${sales.length} bill${sales.length == 1 ? '' : 's'} · '
                    'Billed ${money.format(totalBilled)} · '
                    'Received ${money.format(totalReceived)}',
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Sales summary: four white stat tiles (Zoho dashboard style), each with a
/// tinted icon and a number that counts up.
class _SummaryCard extends StatelessWidget {
  final Map<String, dynamic> stats;

  const _SummaryCard({required this.stats});

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= 768;
    String rupees(double v) => '₹${v.toStringAsFixed(0)}';
    String count(double v) => v.round().toString();

    final tiles = [
      _StatItem(
        icon: Icons.receipt_long,
        label: 'Total Sales',
        value: (stats['totalSales'] as num).toDouble(),
        format: count,
        color: AppColors.blue,
      ),
      _StatItem(
        icon: Icons.currency_rupee,
        label: 'Revenue',
        value: (stats['totalRevenue'] as num).toDouble(),
        format: rupees,
        color: AppColors.green,
      ),
      _StatItem(
        icon: Icons.trending_up,
        label: 'Profit',
        value: (stats['totalProfit'] as num).toDouble(),
        format: rupees,
        subtitle:
            '${(stats['profitPercentage'] as num).toStringAsFixed(1)}% margin',
        color: const Color(0xFF7C4DFF),
      ),
      _StatItem(
        icon: Icons.shopping_bag,
        label: 'Items Sold',
        value: (stats['itemsSold'] as num).toDouble(),
        format: count,
        color: AppColors.coral,
      ),
    ];

    Widget tile(int i) => FadeSlideIn(
          delay: FadeSlideIn.stagger(i),
          child: tiles[i],
        );

    // IntrinsicHeight + stretch keeps every tile in a row the same height,
    // even though only Profit has a subtitle line.
    Widget row(List<int> indexes, double gap) => IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final i in indexes) ...[
                if (i != indexes.first) SizedBox(width: gap),
                Expanded(child: tile(i)),
              ],
            ],
          ),
        );

    if (isWide) return row([0, 1, 2, 3], 16);
    return Column(
      children: [
        row([0, 1], 12),
        const SizedBox(height: 12),
        row([2, 3], 12),
      ],
    );
  }
}

// Individual stat tile
class _StatItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final double value;
  final String Function(double) format;
  final String? subtitle;
  final Color color;

  const _StatItem({
    required this.icon,
    required this.label,
    required this.value,
    required this.format,
    this.subtitle,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return HoverCard(
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: color, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: CountUpText(
                    value: value,
                    format: format,
                    style: const TextStyle(
                      color: AppColors.navy,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    style: TextStyle(
                      color: color,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ==========================================
// SALE CARD - Grid item
// ==========================================
class _SaleCard extends StatefulWidget {
  final Sale sale;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onDelete;
  final VoidCallback onEdit;
  final VoidCallback onReturn;
  final VoidCallback onSplit;
  final VoidCallback onPrint;
  final VoidCallback onConvertToEstimate;
  final VoidCallback onRecordPayment;
  final VoidCallback onShare;

  /// Adds to / takes off the payment reminder list.
  final VoidCallback? onReminder;
  final bool onReminderList;

  /// Items matching the list's search, shown on the card so it's clear why
  /// this sale came up.
  final List<SaleItem> matchedItems;
  final bool selectionMode;
  final bool selected;

  const _SaleCard({
    required this.sale,
    required this.onTap,
    required this.onLongPress,
    required this.onDelete,
    required this.onReturn,
    required this.onSplit,
    required this.onEdit,
    required this.onPrint,
    required this.onConvertToEstimate,
    required this.onRecordPayment,
    required this.onShare,
    this.onReminder,
    this.onReminderList = false,
    this.matchedItems = const [],
    this.selectionMode = false,
    this.selected = false,
  });

  @override
  State<_SaleCard> createState() => _SaleCardState();
}

class _SaleCardState extends State<_SaleCard> {
  bool _hover = false;

  /// A small soft-tinted tag (MOCK, WHOLESALE, Due ₹…).
  Widget _tag(IconData? icon, String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 3),
          ],
          Text(
            text,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.3,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sale = widget.sale;
    final selected = widget.selected;
    final itemCount = sale.items.fold(0.0, (sum, item) => sum + item.quantity);
    final radius = BorderRadius.circular(AppRadii.card);

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: AppMotion.fast,
        curve: AppMotion.curve,
        transform: Matrix4.translationValues(0, _hover ? -3 : 0, 0),
        decoration: BoxDecoration(
          color: selected ? AppColors.blueTint : AppColors.card,
          borderRadius: radius,
          border: Border.all(
            color: selected
                ? AppColors.blue
                : _hover
                    ? AppColors.blue.withValues(alpha: 0.35)
                    : AppColors.border,
            width: selected ? 2 : 1,
          ),
          boxShadow: _hover ? AppShadows.raised : AppShadows.card,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            borderRadius: radius,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header with amount and actions
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '₹${sale.totalAmount.toStringAsFixed(0)}',
                                style: const TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w800,
                                  color: AppColors.navy,
                                ),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '#${sale.invoiceNumber} · '
                              '${formatQty(itemCount)} item${itemCount != 1 ? 's' : ''}',
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textMuted,
                              ),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                            if (sale.buyerName?.isNotEmpty ?? false) ...[
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  const Icon(Icons.person_outline,
                                      size: 12, color: AppColors.blue),
                                  const SizedBox(width: 3),
                                  Expanded(
                                    child: Text(
                                      sale.buyerName!,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.text,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                      maxLines: 1,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            if (sale.isMock || sale.isWholesale) ...[
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 4,
                                runSpacing: 4,
                                children: [
                                  if (sale.isMock)
                                    _tag(Icons.science_outlined, 'MOCK',
                                        const Color(0xFFD97706)),
                                  if (sale.isWholesale)
                                    _tag(Icons.storefront, 'WHOLESALE',
                                        const Color(0xFF7C4DFF)),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      // Action buttons — swapped for a selection indicator
                      // while picking sales to merge.
                      if (widget.selectionMode)
                        AnimatedSwitcher(
                          duration: AppMotion.fast,
                          child: Icon(
                            selected
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            key: ValueKey(selected),
                            color: selected
                                ? AppColors.blue
                                : AppColors.textMuted.withValues(alpha: 0.5),
                            size: 24,
                          ),
                        )
                      else
                        PopupMenuButton<String>(
                          padding: EdgeInsets.zero,
                          icon: const Icon(Icons.more_vert,
                              color: AppColors.textMuted, size: 18),
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(AppRadii.card),
                          ),
                          itemBuilder: (context) => [
                            const PopupMenuItem(
                              value: 'print',
                              child: Row(
                                children: [
                                  Icon(Icons.print,
                                      size: 18, color: AppColors.blue),
                                  SizedBox(width: 8),
                                  Text('Print Invoice',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'share',
                              child: Row(
                                children: [
                                  Icon(Icons.share,
                                      size: 18, color: Color(0xFF25D366)),
                                  SizedBox(width: 8),
                                  Text('Share Bill',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'convertToEstimate',
                              child: Row(
                                children: [
                                  Icon(Icons.request_quote_outlined,
                                      size: 18, color: Color(0xFF7C4DFF)),
                                  SizedBox(width: 8),
                                  Text('Convert to Estimate',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            if (sale.isCredit && !sale.isFullyPaid)
                              const PopupMenuItem(
                                value: 'recordPayment',
                                child: Row(
                                  children: [
                                    Icon(Icons.payments_outlined,
                                        size: 18, color: AppColors.green),
                                    SizedBox(width: 8),
                                    Text('Record Payment',
                                        style: TextStyle(fontSize: 13)),
                                  ],
                                ),
                              ),
                            if (widget.onReminder != null)
                              PopupMenuItem(
                                value: 'reminder',
                                child: Row(
                                  children: [
                                    Icon(
                                        widget.onReminderList
                                            ? Icons.notifications_off_outlined
                                            : Icons
                                                .notifications_active_outlined,
                                        size: 18,
                                        color: AppColors.stockOut),
                                    const SizedBox(width: 8),
                                    Text(
                                        widget.onReminderList
                                            ? 'Remove from reminder list'
                                            : 'Add to reminder list',
                                        style: const TextStyle(fontSize: 13)),
                                  ],
                                ),
                              ),
                            const PopupMenuItem(
                              value: 'edit',
                              child: Row(
                                children: [
                                  Icon(Icons.edit,
                                      size: 18, color: AppColors.navy),
                                  SizedBox(width: 8),
                                  Text('Edit Sales',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'split',
                              child: Row(
                                children: [
                                  Icon(Icons.call_split_rounded,
                                      size: 18, color: AppColors.navy),
                                  SizedBox(width: 8),
                                  Text('Split into another bill',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'return',
                              child: Row(
                                children: [
                                  Icon(Icons.keyboard_return,
                                      size: 18, color: AppColors.navy),
                                  SizedBox(width: 8),
                                  Text('Return Items',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'delete',
                              child: Row(
                                children: [
                                  Icon(Icons.delete_outline,
                                      size: 18, color: AppColors.stockOut),
                                  SizedBox(width: 8),
                                  Text('Delete Sale',
                                      style: TextStyle(
                                          color: AppColors.stockOut,
                                          fontSize: 13)),
                                ],
                              ),
                            ),
                          ],
                          onSelected: (value) {
                            if (value == 'print') {
                              widget.onPrint();
                            } else if (value == 'share') {
                              widget.onShare();
                            } else if (value == 'convertToEstimate') {
                              widget.onConvertToEstimate();
                            } else if (value == 'return') {
                              widget.onReturn();
                            } else if (value == 'split') {
                              widget.onSplit();
                            } else if (value == 'delete') {
                              widget.onDelete();
                            } else if (value == 'edit') {
                              widget.onEdit();
                            } else if (value == 'recordPayment') {
                              widget.onRecordPayment();
                            } else if (value == 'reminder') {
                              widget.onReminder?.call();
                            }
                          },
                        ),
                    ],
                  ),

                  if (widget.matchedItems.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        const Icon(Icons.search,
                            size: 12, color: AppColors.blue),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            () {
                              final first = widget.matchedItems.first;
                              final size = first.productSize.trim();
                              final more = widget.matchedItems.length - 1;
                              return '${first.productName}'
                                  '${size.isEmpty ? '' : ' $size'}'
                                  ' · ${first.qtyLabel}'
                                  '${more > 0 ? ' +$more' : ''}';
                            }(),
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: AppColors.blue,
                            ),
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                          ),
                        ),
                      ],
                    ),
                  ],

                  const Spacer(),

                  // Footer with date and payment
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      const Icon(Icons.access_time,
                          size: 11, color: AppColors.textMuted),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(
                          DateFormat('MMM dd, hh:mm a').format(sale.createdAt),
                          style: const TextStyle(
                            fontSize: 10,
                            color: AppColors.textMuted,
                          ),
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      _PaymentBadge(method: sale.paymentMethod.label),
                      if (sale.isCredit && !sale.isFullyPaid)
                        _tag(null, 'Due ₹${sale.amountDue.toStringAsFixed(0)}',
                            AppColors.stockOut),
                      if (widget.onReminderList)
                        _tag(Icons.notifications_active_outlined, 'REMIND',
                            const Color(0xFFD97706)),
                      if (sale.history.any((h) => h.type == 'edit'))
                        _tag(Icons.history, 'EDITED', AppColors.blue),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Payment Method Badge — soft tinted pill, one colour per method.
class _PaymentBadge extends StatelessWidget {
  final String method;

  const _PaymentBadge({required this.method});

  @override
  Widget build(BuildContext context) {
    final (IconData icon, Color color) = switch (method.toLowerCase()) {
      'cash' => (Icons.money, AppColors.green),
      'upi' => (Icons.qr_code, AppColors.blue),
      'card' => (Icons.credit_card, AppColors.navy),
      'credit' => (Icons.schedule, const Color(0xFFD97706)),
      _ => (Icons.payment, AppColors.textMuted),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            method.toUpperCase(),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }
}

// Time Span Picker Bottom Sheet
class _TimeSpanPickerBottomSheet extends StatelessWidget {
  final TimeSpan selectedTimeSpan;
  final DateTime? customStartDate;
  final DateTime? customEndDate;
  final Function(TimeSpan, DateTime?, DateTime?) onTimeSpanSelected;

  const _TimeSpanPickerBottomSheet({
    required this.selectedTimeSpan,
    required this.customStartDate,
    required this.customEndDate,
    required this.onTimeSpanSelected,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              children: [
                const Text(
                  'Select Time Period',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              shrinkWrap: true,
              children: [
                _buildTimeSpanTile(context, TimeSpan.today, 'Today'),
                _buildTimeSpanTile(context, TimeSpan.yesterday, 'Yesterday'),
                _buildTimeSpanTile(context, TimeSpan.last7Days, 'Last 7 Days'),
                _buildTimeSpanTile(context, TimeSpan.last30Days, 'Last 30 Days'),
                _buildTimeSpanTile(context, TimeSpan.thisMonth, 'This Month'),
                _buildTimeSpanTile(context, TimeSpan.lastMonth, 'Last Month'),
                _buildTimeSpanTile(context, TimeSpan.last3Months, 'Last 3 Months'),
                _buildTimeSpanTile(context, TimeSpan.thisYear, 'This Year'),
                _buildTimeSpanTile(context, TimeSpan.allTime, 'All Time'),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTimeSpanTile(BuildContext context, TimeSpan span, String label) {
    final isSelected = selectedTimeSpan == span;
    return ListTile(
      title: Text(label),
      trailing: isSelected ? const Icon(Icons.check, color: Colors.blue) : null,
      selected: isSelected,
      onTap: () => onTimeSpanSelected(span, null, null),
    );
  }
}

// Sale Details Dialog
/// The full invoice view used by the Sales list, for other screens too.
Future<void> showSaleDetailsDialog(BuildContext context, Sale sale) =>
    showDialog(
      context: context,
      builder: (_) => _SaleDetailsDialog(sale: sale),
    );

/// Retail customers vs shopkeepers (wholesale or on a ledger), for the
/// Sales list's filters.
enum _SaleKind {
  retail('Retail'),
  shopkeeper('Shopkeeper');

  final String label;
  const _SaleKind(this.label);
}

class _SaleDetailsDialog extends StatefulWidget {
  final Sale sale;

  /// Search to start with — the Sales list's product search, so the bill
  /// opens showing the items that were searched for.
  final String initialQuery;

  /// Tapping an item offers these, when given: edit that line (by its index
  /// in the sale's items) or return it. The dialog closes first.
  final void Function(int itemIndex)? onEditItem;
  final void Function(SaleItem item)? onReturnItem;

  final VoidCallback? onSharePdf;
  final VoidCallback? onWhatsApp;

  const _SaleDetailsDialog({
    required this.sale,
    this.initialQuery = '',
    this.onEditItem,
    this.onReturnItem,
    this.onSharePdf,
    this.onWhatsApp,
  });

  @override
  State<_SaleDetailsDialog> createState() => _SaleDetailsDialogState();
}

class _SaleDetailsDialogState extends State<_SaleDetailsDialog> {
  bool _showProfitDetails = false;

  /// Changes made since the bill was saved, newest first, folded away
  /// until opened.
  Widget _buildHistory(Sale sale) {
    IconData iconOf(String type) => switch (type) {
          'payment' => Icons.payments_outlined,
          'payment_removed' => Icons.money_off,
          'return' => Icons.keyboard_return,
          'split' => Icons.call_split_rounded,
          'merge' => Icons.merge_type,
          _ => Icons.edit_outlined,
        };
    Color colorOf(String type) => switch (type) {
          'payment' => AppColors.green,
          'payment_removed' || 'return' => AppColors.stockOut,
          'split' || 'merge' => const Color(0xFF7C4DFF),
          _ => AppColors.blue,
        };
    final entries = sale.history.reversed.toList();
    final df = DateFormat('d MMM yyyy, h:mm a');
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          dense: true,
          tilePadding: const EdgeInsets.symmetric(horizontal: 12),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          leading: const Icon(Icons.history, size: 20),
          title: Text(
            'HISTORY · ${entries.length} change${entries.length == 1 ? '' : 's'}',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: Colors.grey.shade700,
            ),
          ),
          subtitle: Text(
            'Last: ${entries.first.summary} · ${df.format(entries.first.at)}',
            style: const TextStyle(fontSize: 11),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          children: [
            for (final e in entries)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(iconOf(e.type), size: 16, color: colorOf(e.type)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.summary,
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600)),
                          Text(df.format(e.at),
                              style: const TextStyle(
                                  fontSize: 11, color: AppColors.textMuted)),
                          for (final c in e.changes)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text('• $c',
                                  style: const TextStyle(fontSize: 12)),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Filters the item list — handy on long bills. Uses the same size-aware
  /// matching as product search ("elbow 1" finds the 1 inch elbow).
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  /// Bills this long get a search box.
  static const int _searchFromItems = 4;

  @override
  void initState() {
    super.initState();
    _query = widget.initialQuery;
    _searchController.text = _query;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// Items matching the search, in the bill's own order.
  Set<SaleItem> _matchingItems() => _query.trim().isEmpty
      ? sale.items.toSet()
      : saleItemsMatching(sale, _query).toSet();

  bool get _hasItemActions =>
      widget.onEditItem != null || widget.onReturnItem != null;

  /// Close the dialog, then run [action] (it opens another screen).
  void _closeThen(VoidCallback action) {
    Navigator.pop(context);
    action();
  }

  Future<void> _showItemActions(SaleItem item) async {
    final index = sale.items.indexOf(item);
    await showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                '${item.productName} (${item.productSize})',
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
            ),
            Text('${item.qtyLabel} × ₹${item.salePrice.toStringAsFixed(2)}',
                style: TextStyle(fontSize: 12, color: Colors.grey[600])),
            const SizedBox(height: 8),
            if (widget.onEditItem != null && index >= 0)
              ListTile(
                leading: const Icon(Icons.edit, color: AppColors.navy),
                title: const Text('Edit this line'),
                subtitle: const Text('Change quantity or price'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _closeThen(() => widget.onEditItem!(index));
                },
              ),
            if (widget.onReturnItem != null)
              ListTile(
                leading:
                    const Icon(Icons.keyboard_return, color: AppColors.navy),
                title: const Text('Return this item'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _closeThen(() => widget.onReturnItem!(item));
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Sale get sale => widget.sale;

  double _calculateItemProfit(item) {
    return (item.salePrice - item.purchasePrice) * item.quantity;
  }

  double _calculateTotalProfit() {
    return sale.items.fold(0.0, (sum, item) {
      return sum + _calculateItemProfit(item);
    });
  }

  double _calculateTotalCost() {
    return sale.items.fold(0.0, (sum, item) {
      return sum + item.purchasePrice * item.quantity;
    });
  }

  DateTime _dayOf(SaleItem item) {
    final d = item.effectiveDate(sale);
    return DateTime(d.year, d.month, d.day);
  }

  /// True once this sale has items from more than one calendar day, i.e.
  /// it was produced by "Merge Sales" rather than a single checkout.
  bool get _isMerged =>
      sale.items.map(_dayOf).toSet().length > 1;

  /// Items grouped by day, oldest first, for a merged sale's detail view.
  List<MapEntry<DateTime, List<SaleItem>>> _groupedItems() {
    final groups = <DateTime, List<SaleItem>>{};
    final matching = _matchingItems();
    for (final item in sale.items) {
      if (!matching.contains(item)) continue;
      groups.putIfAbsent(_dayOf(item), () => []).add(item);
    }
    final entries = groups.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    final totalProfit = _calculateTotalProfit();
    final totalCost = _calculateTotalCost();

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 600, maxHeight: 700),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Fixed Header
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
              child: Row(
                children: [
                  const Text(
                    'Sale Details',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  if (widget.onWhatsApp != null)
                    IconButton(
                      onPressed: widget.onWhatsApp,
                      tooltip: 'Send on WhatsApp',
                      icon: const Icon(Icons.chat, color: Color(0xFF25D366)),
                    ),
                  if (widget.onSharePdf != null)
                    IconButton(
                      onPressed: widget.onSharePdf,
                      tooltip: 'Share PDF',
                      icon: const Icon(Icons.share, color: AppColors.blue),
                    ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),

            // Scrollable Content
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if ((sale.buyerName?.isNotEmpty ?? false) ||
                        (sale.buyerPhone?.isNotEmpty ?? false)) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.blue.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.blue.shade100),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'BUYER',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                color: Colors.blue.shade700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            if (sale.buyerName?.isNotEmpty ?? false)
                              Text(sale.buyerName!,
                                  style: const TextStyle(
                                      fontSize: 14, fontWeight: FontWeight.w600)),
                            if (sale.buyerPhone?.isNotEmpty ?? false)
                              Text(sale.buyerPhone!, style: const TextStyle(fontSize: 13)),
                            if (sale.buyerAddress?.isNotEmpty ?? false)
                              Text(sale.buyerAddress!, style: const TextStyle(fontSize: 13)),
                          ],
                        ),
                      ),
                    ],
                    if (sale.referrerName?.isNotEmpty ?? false)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.orange.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.orange.shade100),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.handyman,
                                size: 16, color: Colors.orange.shade800),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                [
                                  'Plumber / Painter: ${sale.referrerName}',
                                  if ((sale.referrerIncentive ?? 0) > 0)
                                    'Incentive paid: ${formatLedgerAmount(sale.referrerIncentive!)}',
                                ].join('\n'),
                                style: const TextStyle(
                                    fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (sale.isCredit) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: sale.isFullyPaid
                              ? Colors.green.shade50
                              : Colors.red.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: sale.isFullyPaid
                                ? Colors.green.shade100
                                : Colors.red.shade100,
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Amount Paid: ₹${sale.amountPaid.toStringAsFixed(2)}',
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            Text(
                              sale.isFullyPaid
                                  ? 'Fully Paid'
                                  : 'Due: ₹${sale.amountDue.toStringAsFixed(2)}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: sale.isFullyPaid
                                    ? Colors.green.shade700
                                    : Colors.red.shade700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (sale.notes?.isNotEmpty ?? false) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.grey.shade100,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.grey.shade300),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'NOTES',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                color: Colors.grey.shade700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(sale.notes!, style: const TextStyle(fontSize: 13)),
                          ],
                        ),
                      ),
                    ],
                    if (sale.history.isNotEmpty) _buildHistory(sale),
                    if (sale.items.length >= _searchFromItems ||
                        widget.initialQuery.isNotEmpty) ...[
                      TextField(
                        controller: _searchController,
                        decoration: InputDecoration(
                          hintText: 'Search ${sale.items.length} items',
                          prefixIcon: const Icon(Icons.search, size: 20),
                          suffixIcon: _query.isEmpty
                              ? null
                              : IconButton(
                                  icon: const Icon(Icons.clear, size: 18),
                                  tooltip: 'Clear',
                                  onPressed: () => setState(() {
                                    _searchController.clear();
                                    _query = '';
                                  }),
                                ),
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        onChanged: (v) => setState(() => _query = v),
                      ),
                      const SizedBox(height: 8),
                      if (_query.trim().isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            () {
                              final n = _matchingItems().length;
                              return n == 0
                                  ? 'No items match "${_query.trim()}"'
                                  : '$n of ${sale.items.length} items';
                            }(),
                            style: TextStyle(
                                fontSize: 12, color: Colors.grey.shade600),
                          ),
                        ),
                    ],
                    for (final group in _groupedItems()) ...[
                      if (_isMerged)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8, top: 4),
                          child: Row(
                            children: [
                              Icon(Icons.calendar_today,
                                  size: 12, color: Colors.grey.shade600),
                              const SizedBox(width: 6),
                              Text(
                                DateFormat('EEEE, d MMM yyyy').format(group.key),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.grey.shade700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ...group.value.map((item) {
                      final itemProfit = _calculateItemProfit(item);
                      final itemTotal = item.quantity * item.salePrice;

                      return Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Material(
                          color: Colors.grey[50],
                          borderRadius: BorderRadius.circular(8),
                          child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _hasItemActions
                              ? () => _showItemActions(item)
                              : null,
                          child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: Colors.grey[200]!),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '${item.productName} (${item.productSize})',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 14,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '₹${itemTotal.toStringAsFixed(0)}',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Text(
                                    '${item.qtyLabel} × ₹${item.salePrice.toStringAsFixed(0)}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey[600],
                                    ),
                                  ),
                                  if (_hasItemActions) ...[
                                    const Spacer(),
                                    Icon(Icons.more_horiz,
                                        size: 16, color: Colors.grey[500]),
                                  ],
                                ],
                              ),
                              if (_showProfitDetails) ...[
                                const SizedBox(height: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: itemProfit >= 0
                                        ? Colors.green.shade50
                                        : Colors.red.shade50,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: itemProfit >= 0
                                          ? Colors.green.shade200
                                          : Colors.red.shade200,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        itemProfit >= 0
                                            ? Icons.trending_up
                                            : Icons.trending_down,
                                        size: 12,
                                        color: itemProfit >= 0
                                            ? Colors.green.shade700
                                            : Colors.red.shade700,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        'Profit: ₹${itemProfit.toStringAsFixed(0)}',
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          color: itemProfit >= 0
                                              ? Colors.green.shade700
                                              : Colors.red.shade700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        ),
                        ),
                      );
                    }),
                    ],
                    const Divider(height: 24),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Total',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          '₹${sale.totalAmount.toStringAsFixed(0)}',
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (_showProfitDetails) ...[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              Icon(
                                totalProfit >= 0
                                    ? Icons.trending_up
                                    : Icons.trending_down,
                                size: 18,
                                color: totalProfit >= 0
                                    ? Colors.green.shade700
                                    : Colors.red.shade700,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'Total Profit',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: totalProfit >= 0
                                      ? Colors.green.shade700
                                      : Colors.red.shade700,
                                ),
                              ),
                            ],
                          ),
                          Text(
                            '₹${totalProfit.toStringAsFixed(0)} (${totalCost > 0 ? (totalProfit / totalCost * 100).toStringAsFixed(1) : '0.0'}%)',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: totalProfit >= 0
                                  ? Colors.green.shade700
                                  : Colors.red.shade700,
                            ),
                          ),
                        ],
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () =>
                              setState(() => _showProfitDetails = false),
                          icon: const Icon(Icons.visibility_off, size: 16),
                          label: const Text('Hide'),
                        ),
                      ),
                    ] else
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () =>
                              setState(() => _showProfitDetails = true),
                          icon: const Icon(Icons.expand_more, size: 18),
                          label: const Text('See More'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
/// Which sales go into the monthly bill book. Shopkeepers usually get
/// their GST bill at the time of sale, so their sales can be left out of
/// (or printed apart from) the book made up for everyone else.
enum _BillBookSales {
  all('All sales', 'All'),
  retail('Retail only', 'Retail sales'),
  wholesale('Shopkeeper / wholesale only', 'Shopkeeper sales');

  final String label;

  /// Shown after the month in the PDF's titles.
  final String pdfLabel;

  const _BillBookSales(this.label, this.pdfLabel);

  bool includes(Sale sale) => switch (this) {
        _BillBookSales.all => true,
        _BillBookSales.retail => !sale.isShopkeeperSale,
        _BillBookSales.wholesale => sale.isShopkeeperSale,
      };
}

/// Result of [_MonthlyBillBookDialog]: which month to export and how to show
/// tax on it.
class _BillBookConfig {
  final DateTime month; // first day of the chosen month
  final _BillBookSales which;
  final bool showGst;
  final double gstRate;
  final bool combine;
  final int maxItemsPerBill;
  final bool separateBuyers;
  final bool itemWise;

  /// Thermal roll to print on; null for A4.
  final ThermalRollSize? thermalSize;

  const _BillBookConfig({
    required this.month,
    required this.which,
    required this.showGst,
    required this.gstRate,
    required this.combine,
    required this.maxItemsPerBill,
    required this.separateBuyers,
    this.itemWise = false,
    this.thermalSize,
  });
}

/// Picks the month (and GST treatment) for the monthly bill-book PDF.
class _MonthlyBillBookDialog extends StatefulWidget {
  const _MonthlyBillBookDialog();

  @override
  State<_MonthlyBillBookDialog> createState() => _MonthlyBillBookDialogState();
}

class _MonthlyBillBookDialogState extends State<_MonthlyBillBookDialog> {
  late DateTime _month;
  _BillBookSales _which = _BillBookSales.all;
  bool _showGst = true;
  final TextEditingController _rateController =
      TextEditingController(text: '18');
  bool _combine = false;
  bool _separateBuyers = true;
  bool _itemWise = false;
  ThermalRollSize? _thermalSize; // null = A4
  final TextEditingController _maxItemsController =
      TextEditingController(text: '15');

  // Last 15 months, newest first — enough to cover a late CA submission.
  late final List<DateTime> _months = List.generate(15, (i) {
    final now = DateTime.now();
    return DateTime(now.year, now.month - i, 1);
  });

  @override
  void initState() {
    super.initState();
    // Default to last month — the one a CA submission is usually for.
    _month = _months.length > 1 ? _months[1] : _months.first;
  }

  @override
  void dispose() {
    _rateController.dispose();
    _maxItemsController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Text('Monthly bill book'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'One PDF with every bill of the month, laid out like a printed '
            'bill for copying into the CA books.',
            style: TextStyle(fontSize: 13, color: Colors.black54),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<DateTime>(
            initialValue: _month,
            decoration: InputDecoration(
              labelText: 'Month',
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
            items: [
              for (final m in _months)
                DropdownMenuItem(
                  value: m,
                  child: Text(DateFormat('MMMM yyyy').format(m)),
                ),
            ],
            onChanged: (value) {
              if (value != null) setState(() => _month = value);
            },
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<_BillBookSales>(
            initialValue: _which,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Which sales',
              helperText: 'Shopkeeper sales = wholesale or on a ledger',
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
            items: [
              for (final w in _BillBookSales.values)
                DropdownMenuItem(value: w, child: Text(w.label)),
            ],
            onChanged: (value) {
              if (value != null) setState(() => _which = value);
            },
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<ThermalRollSize?>(
            initialValue: _thermalSize,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Print on',
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
            items: [
              const DropdownMenuItem(
                  value: null, child: Text('Standard (A4)')),
              for (final size in ThermalRollSize.values)
                DropdownMenuItem(
                  value: size,
                  child: Text(size.label, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => setState(() => _thermalSize = value),
          ),
          if (_thermalSize != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.tune, size: 18),
                label: const Text('Receipt settings'),
                onPressed: () => showThermalOffsetDialog(context,
                    showOffset: _thermalSize!.adjustable),
              ),
            ),
          const SizedBox(height: 12),
          Row(
            children: [
              Checkbox(
                value: _showGst,
                onChanged: (v) => setState(() => _showGst = v ?? true),
              ),
              const Expanded(
                child: Text('Show GST breakup (CGST + SGST)',
                    style: TextStyle(fontSize: 13)),
              ),
              if (_showGst)
                SizedBox(
                  width: 64,
                  child: TextField(
                    controller: _rateController,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    textAlign: TextAlign.center,
                    decoration: const InputDecoration(
                      isDense: true,
                      suffixText: '%',
                      border: OutlineInputBorder(),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                    ),
                  ),
                ),
            ],
          ),
          Row(
            children: [
              Checkbox(
                value: _combine,
                onChanged: (v) => setState(() => _combine = v ?? false),
              ),
              const Expanded(
                child: Text('Combine sales into fewer bills',
                    style: TextStyle(fontSize: 13)),
              ),
              if (_combine)
                SizedBox(
                  width: 64,
                  child: TextField(
                    controller: _maxItemsController,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    decoration: const InputDecoration(
                      isDense: true,
                      helperText: 'max items',
                      helperStyle: TextStyle(fontSize: 9),
                      border: OutlineInputBorder(),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                    ),
                  ),
                ),
            ],
          ),
          if (_combine)
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Row(
                children: [
                  Checkbox(
                    value: _separateBuyers,
                    onChanged: (v) =>
                        setState(() => _separateBuyers = v ?? true),
                  ),
                  const Expanded(
                    child: Text(
                        'Keep different customers on separate bills',
                        style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          if (_combine)
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Row(
                children: [
                  Checkbox(
                    value: _itemWise,
                    onChanged: (v) => setState(() => _itemWise = v ?? false),
                  ),
                  const Expanded(
                    child: Text(
                        'One line per item for the month (fewest pages) — '
                        'e.g. sockets sold on 5 days print as one line of 5, '
                        'at the actual amounts',
                        style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: () {
            final maxItems =
                int.tryParse(_maxItemsController.text.trim()) ?? 15;
            Navigator.pop(
              context,
              _BillBookConfig(
                month: _month,
                which: _which,
                showGst: _showGst,
                gstRate: double.tryParse(_rateController.text.trim()) ?? 18,
                combine: _combine,
                maxItemsPerBill: maxItems < 1 ? 15 : maxItems,
                separateBuyers: _separateBuyers,
                itemWise: _combine && _itemWise,
                thermalSize: _thermalSize,
              ),
            );
          },
          icon: const Icon(Icons.picture_as_pdf, size: 18),
          label: const Text('Generate'),
        ),
      ],
    );
  }
}

/// End-of-day totals for checking the cash drawer: the day's sales by
/// payment method, credit given and collected, plumber/painter incentives
/// paid out and refunds — and from those, the cash that should be in hand.
class _DaySummaryDialog extends StatefulWidget {
  final List<Sale> sales;

  const _DaySummaryDialog({required this.sales});

  @override
  State<_DaySummaryDialog> createState() => _DaySummaryDialogState();
}

class _DaySummaryDialogState extends State<_DaySummaryDialog> {
  late DateTime _day;
  late Future<List<Map<String, dynamic>>> _returns;

  /// The day's saved cash count, if it was counted.
  late Future<CashCount?> _count;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _setDay(DateTime(now.year, now.month, now.day));
  }

  void _setDay(DateTime day) {
    _day = day;
    _returns = SalesService()
        .getReturnsBetween(day, day.add(const Duration(days: 1)))
        .catchError((_) => <Map<String, dynamic>>[]);
    _count = CashCountService().get(day).catchError((_) => null);
  }

  bool _isSameDay(DateTime d) =>
      d.year == _day.year && d.month == _day.month && d.day == _day.day;

  String _rs(double v) => '₹${v.toStringAsFixed(0)}';

  Future<void> _pickDay() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime(2020),
      lastDate: DateTime.now(),
    );
    if (picked != null) setState(() => _setDay(picked));
  }

  Widget _row(String label, double amount,
      {String? note, bool bold = false, Color? color, bool minus = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: TextStyle(
                        fontSize: bold ? 15 : 14,
                        fontWeight: bold ? FontWeight.bold : FontWeight.w500)),
                if (note != null)
                  Text(note,
                      style: const TextStyle(
                          fontSize: 11, color: AppColors.textMuted)),
              ],
            ),
          ),
          Text(
            '${minus && amount > 0 ? '− ' : ''}${_rs(amount)}',
            style: TextStyle(
              fontSize: bold ? 16 : 14,
              fontWeight: bold ? FontWeight.bold : FontWeight.w600,
              color: color ?? AppColors.navy,
            ),
          ),
        ],
      ),
    );
  }

  Widget _heading(String t) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 4),
        child: Text(t,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textMuted,
                letterSpacing: 0.4)),
      );

  @override
  Widget build(BuildContext context) {
    final real = widget.sales.where((s) => !s.isMock).toList();
    final day = real.where((s) => _isSameDay(s.createdAt)).toList();

    final byMethod = <PaymentMethod, double>{};
    double total = 0, creditTotal = 0, paidAtSale = 0, incentives = 0;
    for (final s in day) {
      total += s.totalAmount;
      byMethod[s.paymentMethod] = (byMethod[s.paymentMethod] ?? 0) + s.totalAmount;
      if (s.isCredit) {
        creditTotal += s.totalAmount;
        // amountPaid includes later instalments; what's left is what was
        // paid at the counter when the bill was made.
        final later = s.payments.fold(0.0, (a, p) => a + p.amount);
        paidAtSale += (s.amountPaid - later).clamp(0, s.totalAmount);
      }
      incentives += s.referrerIncentive ?? 0;
    }
    double collected = 0;
    int collections = 0;
    for (final s in real) {
      for (final p in s.payments) {
        if (_isSameDay(p.date)) {
          collected += p.amount;
          collections++;
        }
      }
    }
    final cash = byMethod[PaymentMethod.cash] ?? 0;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 720),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 0),
              child: Row(
                children: [
                  const Text('Day summary',
                      style:
                          TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Previous day',
                    icon: const Icon(Icons.chevron_left),
                    onPressed: () => setState(() =>
                        _setDay(_day.subtract(const Duration(days: 1)))),
                  ),
                  Expanded(
                    child: TextButton.icon(
                      onPressed: _pickDay,
                      icon: const Icon(Icons.calendar_today, size: 16),
                      label: Text(
                          DateFormat('EEE, d MMM yyyy').format(_day)),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next day',
                    icon: const Icon(Icons.chevron_right),
                    onPressed: _isSameDay(DateTime.now())
                        ? null
                        : () => setState(() =>
                            _setDay(_day.add(const Duration(days: 1)))),
                  ),
                ],
              ),
            ),
            Flexible(
              child: FutureBuilder<List<Map<String, dynamic>>>(
                future: _returns,
                builder: (context, snap) {
                  final returns = snap.data ?? const [];
                  double refunds = 0, cashRefunds = 0;
                  for (final r in returns) {
                    final amt = (r['refundAmount'] as num?)?.toDouble() ?? 0;
                    refunds += amt;
                    if (r['paymentMethod'] == PaymentMethod.cash.value) {
                      cashRefunds += amt;
                    }
                  }
                  final expectedCash = cash +
                      paidAtSale +
                      collected -
                      incentives -
                      cashRefunds;

                  return SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: AppColors.blueTint,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text('Total sales',
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: AppColors.textMuted)),
                                    Text(_rs(total),
                                        style: const TextStyle(
                                            fontSize: 24,
                                            fontWeight: FontWeight.w800,
                                            color: AppColors.navy)),
                                  ],
                                ),
                              ),
                              Text(
                                  '${day.length} bill${day.length == 1 ? '' : 's'}',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.blue)),
                            ],
                          ),
                        ),
                        _heading('SALES BY PAYMENT'),
                        for (final m in PaymentMethod.values)
                          if (m != PaymentMethod.credit &&
                              (byMethod[m] ?? 0) > 0)
                            _row(m.label, byMethod[m]!),
                        if (creditTotal > 0) ...[
                          _row('Credit bills', creditTotal),
                          if (paidAtSale > 0)
                            _row('   paid at the counter', paidAtSale),
                          _row('   given on credit', creditTotal - paidAtSale,
                              color: AppColors.stockOut),
                        ],
                        if (day.isEmpty)
                          const Text('No sales on this day',
                              style: TextStyle(color: AppColors.textMuted)),
                        _heading('MONEY IN / OUT'),
                        _row('Credit payments collected', collected,
                            note: collections > 0
                                ? '$collections payment${collections == 1 ? '' : 's'} against earlier bills'
                                : null,
                            color: AppColors.green),
                        _row('Plumber / painter incentives', incentives,
                            minus: true, color: AppColors.stockOut),
                        _row('Refunds (returns)', refunds,
                            minus: true,
                            note: snap.connectionState == ConnectionState.waiting
                                ? 'Loading…'
                                : refunds > cashRefunds
                                    ? '${_rs(cashRefunds)} of it on cash bills'
                                    : null,
                            color: AppColors.stockOut),
                        const Divider(height: 24),
                        _row('Cash in today (net)', expectedCash,
                            bold: true, color: AppColors.green),
                        const SizedBox(height: 4),
                        const Text(
                          'Cash sales + credit paid at the counter + credit '
                          'collected − incentives − refunds on cash bills. '
                          'Credit payments don\'t record how they were paid, '
                          'so they are counted as cash.',
                          style: TextStyle(
                              fontSize: 11, color: AppColors.textMuted),
                        ),
                        _heading('CASH COUNTER'),
                        FutureBuilder<CashCount?>(
                          future: _count,
                          builder: (context, countSnap) {
                            final count = countSnap.data;
                            final loadingCount = countSnap.connectionState ==
                                ConnectionState.waiting;
                            Future<void> openCount() async {
                              final saved = await showCashCountDialog(
                                context,
                                day: _day,
                                cashIn: expectedCash,
                              );
                              if (saved == true && mounted) {
                                setState(() => _count =
                                    CashCountService().get(_day));
                              }
                            }

                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (count != null)
                                  Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: AppColors.page,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                'Counted ${_rs(count.counted)} · '
                                                'should be ${_rs(count.expected)}',
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w600),
                                              ),
                                            ),
                                            cashDifferenceText(
                                                count.difference),
                                          ],
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          [
                                            'Left in drawer ${_rs(count.leftInDrawer)}',
                                            if (count.paidOut > 0)
                                              'paid out ${_rs(count.paidOut)}',
                                            'saved ${DateFormat('h:mm a').format(count.savedAt)}',
                                          ].join(' · '),
                                          style: const TextStyle(
                                              fontSize: 11,
                                              color: AppColors.textMuted),
                                        ),
                                        if ((count.cashIn - expectedCash)
                                                .abs() >=
                                            1)
                                          const Padding(
                                            padding: EdgeInsets.only(top: 4),
                                            child: Text(
                                              'Sales changed since this count '
                                              '— count again to update.',
                                              style: TextStyle(
                                                  fontSize: 11,
                                                  color: Color(0xFFD97706)),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: FilledButton.icon(
                                        onPressed:
                                            loadingCount ? null : openCount,
                                        icon: const Icon(Icons.calculate),
                                        label: Text(count == null
                                            ? 'Count cash in counter'
                                            : 'Count again'),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton.icon(
                                      onPressed: () =>
                                          showCashCountHistory(context),
                                      icon: const Icon(Icons.history),
                                      label: const Text('History'),
                                    ),
                                  ],
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
