import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../models/product_model.dart';
import '../../models/estimate_model.dart';
import '../../models/sale_model.dart';
import '../../services/estimate_service.dart';
import '../../services/invoice_service.dart';
import '../../services/sales_service.dart';
import '../../services/settings_service.dart';
import '../../utils/amount_in_words.dart';
import '../../utils/gst_rounding.dart';
import '../../utils/pdf_fonts.dart';
import '../../utils/quantity.dart';
import '../../utils/upi.dart';
import '../../utils/upi_pdf.dart';
import '../../utils/bank_details.dart';
import '../../utils/thermal_print.dart';
import '../theme/app_theme.dart';
import '../widgets/thermal_offset_dialog.dart';

/// One line on the bill — a product plus the quantity/price/per-foot flag
/// for that specific line. A product can appear more than once (e.g. a
/// customer buys 5, then comes back later the same day for 3 more): each
/// addition is its own BillLineItem rather than being merged into a single
/// combined quantity, so the printed bill shows exactly what was bought and
/// when it was added to the cart.
class BillLineItem {
  final Product product;
  final double quantity;
  final double price;
  final bool isPerFoot;

  /// Effective purchase cost to record on the SaleItem: the full per-pipe
  /// cost for ordinary lines, or the per-foot cost for per-foot lines.
  final double unitCost;

  /// Whole stock units (pipes) to deduct for this line.
  final double stockUnits;

  /// Customer-facing name override for this line, used in place of
  /// [product]'s real name — only ever set on an Estimate (see
  /// RecordSaleScreen's per-line name override), never on a real
  /// Bill/Invoice, so the product's catalog name stays untouched.
  final String? displayName;

  /// The rate before the sale's discount was spread over this line; null
  /// when it wasn't discounted. [price] is the rate actually charged.
  final double? originalPrice;

  /// Shade and per-unit tint charge of a tinted paint bucket; [price]
  /// already includes the tint charge.
  final String? colorCode;
  final double? tintPrice;

  /// What the tint charge cost the shop; already included in [unitCost].
  final double? tintCost;

  /// Units of the Tint product ([tintProductId]) in each bucket.
  final double? tintUnits;
  final String? tintProductId;

  const BillLineItem({
    required this.product,
    required this.quantity,
    required this.price,
    this.originalPrice,
    this.isPerFoot = false,
    required this.unitCost,
    required this.stockUnits,
    this.displayName,
    this.colorCode,
    this.tintPrice,
    this.tintCost,
    this.tintUnits,
    this.tintProductId,
  });

  /// The name saved on the sale: the product's, with a tinted bucket's
  /// colour code — "Bucket (CODE)".
  String get productName => SaleItem.nameWithColorCode(product.name, colorCode);

  String get effectiveName => displayName ?? productName;

  bool get isDiscounted =>
      originalPrice != null && originalPrice! - price >= 0.005;
}

class BillPreviewScreen extends StatefulWidget {
  final List<BillLineItem> lineItems;
  final String paymentMethod;
  final String? notes;

  /// When true, completing from this preview records a mock sale (no stock
  /// deduction, excluded from analytics).
  final bool isMock;

  /// Recorded on the sale when it was priced at wholesale rates.
  final bool isWholesale;

  /// The shopkeeper ledger the sale goes on, if any.
  final String? partyId;
  final String? referrerId;
  final String? referrerName;
  final double? referrerIncentive;

  // Optional buyer details, recorded for future reference on the bill.
  final String? buyerName;
  final String? buyerPhone;
  final String? buyerAddress;

  /// Amount received now, used as the initial `amountPaid` when
  /// [paymentMethod] is Credit (0 means nothing received yet).
  final double initialPayment;

  /// When true, this is a print/view-only preview — no "Complete Sale"
  /// button, since [_completeSale] always creates a brand-new sale via
  /// `SalesService.createSale`. Used by EditSaleScreen, where saving must go
  /// through `SalesService.updateSale` on the existing sale instead.
  final bool readOnly;

  /// The already-assigned invoice number to display, for a preview of a
  /// sale that already exists (editing). When null (the default, used when
  /// previewing a brand-new sale not yet saved), the next-available invoice
  /// number is looked up and shown as a preview.
  final int? existingInvoiceNumber;

  /// When true, this preview is a price estimate for a customer who hasn't
  /// committed to buy yet — same layout as a real bill, but titled
  /// "Estimate" throughout and with no "Complete Sale" action, since
  /// generating one must never create a sale, deduct stock, or otherwise
  /// touch real records.
  final bool isEstimate;

  /// The flat discount (₹) entered on the cart, recorded on the sale
  /// (see [Sale.discountAmount]); it's already in the line prices.
  final double? discountAmount;

  /// For an estimate already saved (reopened from the Estimates list): its
  /// id. Its number comes in [existingInvoiceNumber]. An unsaved estimate
  /// is saved by "Save Estimate", or when it's first printed.
  final String? savedEstimateId;

  /// Called with the sale once "Complete Sale" has saved it, before this
  /// screen closes — lets Record Sale offer to send it on WhatsApp.
  final ValueChanged<Sale>? onSaleSaved;

  /// Shows "Convert to Sale" on an estimate. Called (after this screen
  /// closes) with the estimate's id once it is saved; the caller then opens
  /// the sale, which is when stock comes off.
  final ValueChanged<String?>? onConvertToSale;

  /// The saved estimate being edited: saving updates it (same id, number
  /// and date) instead of making a new one.
  final Estimate? editingEstimate;

  /// Called after the estimate is saved or updated.
  final ValueChanged<Estimate>? onEstimateSaved;

  const BillPreviewScreen({
    super.key,
    required this.lineItems,
    required this.paymentMethod,
    this.notes,
    this.isMock = false,
    this.isWholesale = false,
    this.partyId,
    this.referrerId,
    this.referrerName,
    this.referrerIncentive,
    this.buyerName,
    this.buyerPhone,
    this.buyerAddress,
    this.initialPayment = 0,
    this.readOnly = false,
    this.existingInvoiceNumber,
    this.isEstimate = false,
    this.onConvertToSale,
    this.editingEstimate,
    this.onEstimateSaved,
    this.discountAmount,
    this.savedEstimateId,
    this.onSaleSaved,
  });

  @override
  State<BillPreviewScreen> createState() => _BillPreviewScreenState();
}

class _BillPreviewScreenState extends State<BillPreviewScreen> {
  final GlobalKey _billKey = GlobalKey();
  final InvoiceService _invoiceService = InvoiceService();
  final SalesService _salesService = SalesService();

  static const String _shopGstin = '02FDUPK4649R1ZK';
  static const String _dealerTagline1 =
      'Authorised Dealer of Nerolac Paints & Prakash Surya PVC Pipes';
  static const String _dealerTagline2 =
      'Your One-Stop Shop for Hardware, Sanitary Ware & Hand Tools';

  int? _invoiceNumber;
  late String? _estimateId = widget.savedEstimateId;
  bool _isLoading = true;
  bool _isSaving = false;
  Uint8List? _logoBytes;

  // GST breakup shown on the bill. Sale prices are treated as GST-inclusive
  // (same assumption used elsewhere in the app — see GstCalculatorScreen and
  // add_product_screen's bill-price math), so the customer's total never
  // changes: this just reverse-calculates the taxable value + CGST/SGST
  // split baked into that total, in whole rupees with a round-off line.
  bool _gstEnabled = true;

  /// Print the shop's bank details on the bill; remembered between bills.
  bool _showBankDetails = true;
  bool _showUpiQr = true;

  final TextEditingController _gstRateController =
      TextEditingController(text: '18');

  double get _gstRate => double.tryParse(_gstRateController.text) ?? 0;

  /// The rounded GST breakup of this bill, or null when GST isn't shown.
  /// Its lines line up index-for-index with [BillPreviewScreen.lineItems].
  GstBreakup? get _gst => _gstEnabled && _gstRate > 0
      ? roundedGstBreakup(
          prices: [for (final l in widget.lineItems) l.price],
          quantities: [for (final l in widget.lineItems) l.quantity],
          total: _calculateSubtotal(),
          gstRate: _gstRate,
        )
      : null;

  /// The original (pre-discount) rate of line [index], shown the same way
  /// as its charged rate — GST-exclusive and rounded when GST is on — or
  /// null when that line wasn't discounted.
  double? _originalRate(GstBreakup? gst, int index) {
    final line = widget.lineItems[index];
    if (!line.isDiscounted) return null;
    return gst != null
        ? roundedGstLine(line.originalPrice!, line.quantity, _gstRate).rate
        : line.originalPrice;
  }

  bool get _hasDiscount => widget.lineItems.any((l) => l.isDiscounted);

  /// Total discount given on the bill (GST-inclusive, as the customer sees
  /// it): original minus charged rate, over every discounted line.
  double get _totalDiscount => widget.lineItems.fold(
      0.0,
      (s, l) => l.isDiscounted
          ? s + (l.originalPrice! - l.price) * l.quantity
          : s);

  /// GST-exclusive rate and amount for line [index] (plain price × qty
  /// when GST is off).
  (double, double) _lineRateAmount(GstBreakup? gst, int index) {
    final line = widget.lineItems[index];
    final g = gst?.lines[index];
    return g != null ? (g.rate, g.amount) : (line.price, line.price * line.quantity);
  }

  /// The document heading, shown on-screen and on every printed format.
  /// An estimate is always titled "Estimate" regardless of the GST toggle —
  /// only a real bill switches between "Tax Invoice" and "Estimate" based
  /// on whether GST is shown.
  String get _docTitle {
    if (widget.isEstimate) return 'Estimate';
    return _gstEnabled && _gstRate > 0 ? 'Tax Invoice' : 'Estimate';
  }

  /// The bill's number as printed: "E-12" for an estimate.
  String get _docNumber => _invoiceNumber == null
      ? 'N/A'
      : widget.isEstimate
          ? 'E-$_invoiceNumber'
          : '$_invoiceNumber';

  String get _halfRateLabel {
    final half = _gstRate / 2;
    return half == half.roundToDouble()
        ? half.toStringAsFixed(0)
        : half.toStringAsFixed(1);
  }

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _gstRateController.dispose();
    super.dispose();
  }

  Future<void> _initialize() async {
    setState(() => _isLoading = true);
    try {
      // An existing sale (editing) already has a real invoice number —
      // don't look up/preview the next one, which would show the wrong
      // number on the bill.
      // An estimate shows its own E- number, not the next invoice number.
      final previewNumber = widget.existingInvoiceNumber ??
          widget.editingEstimate?.number ??
          (widget.isEstimate
              ? await EstimateService().peekNextNumber()
              : (await _invoiceService.getCurrentInvoiceNumber()) + 1);

      // Load logo from assets
      try {
        final ByteData data = await rootBundle.load('assets/icons/ic_logo.png');
        _logoBytes = data.buffer.asUint8List();
      } catch (e) {
        debugPrint('Logo not found: $e');
      }

      final showBankDetails = await SettingsService().getShowBankDetails();
      final showUpiQr = await SettingsService().getShowUpiQr();

      setState(() {
        _invoiceNumber = previewNumber;
        _showBankDetails = showBankDetails;
        _showUpiQr = showUpiQr;
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('Error initializing: $e');
      setState(() => _isLoading = false);
    }
  }

  double _calculateSubtotal() {
    return widget.lineItems.fold(
        0.0, (sum, line) => sum + (line.quantity * line.price));
  }

  double _calculateTotalProfit() {
    return widget.lineItems.fold(0.0, (sum, line) {
      final profit = (line.price - line.unitCost) * line.quantity;
      return sum + profit;
    });
  }

  /// One sale line per bill line, so a product bought in more than one
  /// line is saved as separate lines. An estimate keeps a line's renamed
  /// label, since that's what was quoted.
  List<SaleItem> _saleItems() => [
        for (final line in widget.lineItems)
          SaleItem(
            productId: line.product.id,
            productName: widget.isEstimate ? line.effectiveName : line.productName,
            productSize: line.product.size,
            quantity: line.quantity,
            salePrice: line.price,
            originalPrice: line.isDiscounted ? line.originalPrice : null,
            colorCode: line.colorCode,
            tintPrice: line.tintPrice,
            tintCost: line.tintCost,
            tintUnits: line.tintUnits,
            tintProductId: line.tintProductId,
            purchasePrice: line.unitCost,
            isPerFoot: line.isPerFoot,
            stockUnits: line.stockUnits,
          ),
      ];

  /// Saves this estimate (once) so it can be found, reprinted or turned
  /// into a sale later. Returns false if saving failed.
  /// Keeps the estimate (so it is marked sold once the sale is made), then
  /// hands over to the caller to open it as a sale.
  Future<void> _convertToSale() async {
    if (!widget.readOnly && !await _saveEstimate(quiet: true)) return;
    if (!mounted) return;
    final id = _estimateId;
    Navigator.pop(context);
    widget.onConvertToSale?.call(id);
  }

  Future<bool> _saveEstimate({bool quiet = false}) async {
    if (_estimateId != null) return true;
    setState(() => _isSaving = true);
    try {
      final editing = widget.editingEstimate;
      final draft = Estimate(
        id: '',
        number: 0,
        createdAt: DateTime.now(),
        items: _saleItems(),
        totalAmount: _calculateSubtotal(),
        discountAmount: widget.discountAmount,
        isWholesale: widget.isWholesale,
        partyId: widget.partyId,
        buyerName: widget.buyerName,
        buyerPhone: widget.buyerPhone,
        buyerAddress: widget.buyerAddress,
        notes: widget.notes,
      );
      final Estimate saved;
      if (editing != null) {
        saved = Estimate(
          id: editing.id,
          number: editing.number,
          createdAt: editing.createdAt,
          items: draft.items,
          totalAmount: draft.totalAmount,
          discountAmount: draft.discountAmount,
          isWholesale: draft.isWholesale,
          partyId: draft.partyId,
          buyerName: draft.buyerName,
          buyerPhone: draft.buyerPhone,
          buyerAddress: draft.buyerAddress,
          notes: draft.notes,
          convertedAt: editing.convertedAt,
        );
        await EstimateService().update(saved);
      } else {
        saved = await EstimateService().save(draft);
      }
      widget.onEstimateSaved?.call(saved);
      if (!mounted) return true;
      setState(() {
        _estimateId = saved.id;
        _invoiceNumber = saved.number;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(editing != null
            ? 'Estimate ${saved.label} updated'
            : quiet
                ? 'Estimate ${saved.label} saved — find it under More → Estimates'
                : 'Estimate ${saved.label} saved'),
        backgroundColor: Colors.green,
      ));
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Could not save estimate: $e'),
          backgroundColor: Colors.red,
        ));
      }
      return false;
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _completeSale() async {
    setState(() => _isSaving = true);

    try {
      // Get the actual next invoice number (this will increment the counter)
      final invoiceNumber = await _invoiceService.getNextInvoiceNumber();

      final paymentMethodEnum = PaymentMethod.values.firstWhere(
        (e) => e.label == widget.paymentMethod,
        orElse: () => PaymentMethod.cash,
      );

      final saleItems = _saleItems();

      // Create sale with invoice number
      final sale = Sale(
        id: '',
        items: saleItems,
        totalAmount: _calculateSubtotal(),
        createdAt: DateTime.now(),
        paymentMethod: paymentMethodEnum,
        notes: widget.notes,
        invoiceNumber: invoiceNumber, // Add invoice number to sale
        isMock: widget.isMock,
        isWholesale: widget.isWholesale,
        partyId: widget.partyId,
        referrerId: widget.referrerId,
        referrerName: widget.referrerName,
        referrerIncentive: widget.referrerIncentive,
        buyerName: widget.buyerName,
        buyerPhone: widget.buyerPhone,
        buyerAddress: widget.buyerAddress,
        amountPaid: paymentMethodEnum == PaymentMethod.credit
            ? widget.initialPayment
            : null,
        discountAmount: widget.discountAmount,
      );

      // Save to Firebase
      await _salesService.createSale(sale);
      widget.onSaleSaved?.call(sale);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Sale completed! Invoice #$invoiceNumber'),
            backgroundColor: Colors.green,
          ),
        );
        Navigator.of(context).pop(true); // Return true to indicate success
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _showPrintOptions() async {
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
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('Standard (A4)'),
                subtitle: const Text('Full-page printer'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _printBill(thermalSize: null);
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
                    _printBill(thermalSize: size);
                  },
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Future<void> _printBill({required ThermalRollSize? thermalSize}) async {
    // A printed estimate is kept, so it can be found again — and it prints
    // with the number it was saved under.
    if (widget.isEstimate && !await _saveEstimate(quiet: true)) return;
    try {
      final offsetMm = await SettingsService().getThermalOffsetMm();
      final pageLengthMm = await SettingsService().getThermalPageLengthMm();
      final initialFormat = thermalSize != null
          ? thermalPageFormat(thermalSize,
              offsetMm: offsetMm, pageLengthMm: pageLengthMm)
          : PdfPageFormat.a4;
      await Printing.layoutPdf(
        format: initialFormat,
        // Ignore the negotiated `format` entirely — same reasoning as the
        // thermal branch below: the OS/browser print dialog's reported
        // paper size is unreliable (e.g. it can reflect a different
        // previously-used printer's paper instead of what was actually
        // picked in the "Print As" sheet), so an A4 choice here could
        // otherwise get silently rendered at some other printer's narrow
        // width instead of true A4.
        onLayout: (PdfPageFormat format) async {
          final pdf = await _generatePdf(
            thermalSize: thermalSize,
            thermalOffsetMm: offsetMm,
            thermalPageLengthMm: pageLengthMm,
          );
          return pdf.save();
        },
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error printing: $e')),
        );
      }
    }
  }

  Future<pw.Document> _generatePdf({
    ThermalRollSize? thermalSize,
    double thermalOffsetMm = 0,
    double thermalPageLengthMm = thermalPageLengthDefaultMm,
  }) async {
    final pdf = pw.Document(
      theme: pw.ThemeData.withFont(fontFallback: await loadUnicodeFallbackFonts()),
    );

    pw.ImageProvider? logoImage;
    if (_logoBytes != null) {
      try {
        logoImage = pw.MemoryImage(_logoBytes!);
      } catch (e) {
        debugPrint('Error loading logo for PDF: $e');
      }
    }

    if (thermalSize != null) {
      // Width is always the true physical printable width for the chosen
      // roll size (narrower than its nominal roll width) — thermal/POS
      // printer drivers are unreliable about reporting the actual paper
      // size via the OS print dialog (often falling back to a much wider
      // standard paper size), so trusting the negotiated `format` for
      // width causes right-side content to be laid out past what the
      // printer can actually print and get cut off.
      //
      // Height used to be one single pw.Page auto-grown to fit the entire
      // receipt, however tall that ended up being. That produces a
      // complete, correct PDF — but a long item list still printed (and
      // even *previewed* in the browser's own print dialog) with items
      // silently missing past some point. That rules out a driver-side
      // paper-length limit specifically: relying on the OS/driver to
      // report a trustworthy finite page height back through `format`
      // didn't fix it either (confirmed by testing — the single giant
      // page still got clipped even when nothing about paper length
      // should have mattered for on-screen preview), so something in the
      // browser's own PDF rendering/print pipeline can't handle one
      // extremely tall page. Splitting into fixed-height chunks via
      // MultiPage avoids that entirely: a continuous-roll printer prints
      // sequential same-width pages back-to-back with no real gap, so
      // this reads as one unbroken receipt regardless of how many chunks
      // it takes.
      pdf.addPage(
        pw.MultiPage(
          pageFormat: thermalPageFormat(thermalSize,
              offsetMm: thermalOffsetMm, pageLengthMm: thermalPageLengthMm),
          crossAxisAlignment: pw.CrossAxisAlignment.stretch,
          maxPages: 200,
          build: (context) => _buildThermalContentChildren(logoImage),
        ),
      );
      return pdf;
    }

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        maxPages: 50,
        build: (context) {
          final subtotal = _calculateSubtotal();
          final gst = _gst;
          final showGst = gst != null;
          final due = subtotal - widget.initialPayment;

          return [
            pw.Center(
              child: pw.Text(
                _docTitle,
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
                          if (showGst)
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
                              widget.isEstimate ? 'Estimate No.' : 'Invoice No.',
                              '$_docNumber'),
                          pw.SizedBox(height: 4),
                          _invoiceMetaRow(
                              'Dated', DateFormat('dd/MM/yyyy').format(DateTime.now())),
                          if (!widget.isEstimate) ...[
                            pw.SizedBox(height: 4),
                            _invoiceMetaRow('Mode of Payment', widget.paymentMethod),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            if (_hasBuyerInfo)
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
                    if (widget.buyerName?.isNotEmpty ?? false)
                      pw.Text(widget.buyerName!,
                          style: pw.TextStyle(
                              fontSize: 11, fontWeight: pw.FontWeight.bold)),
                    if (widget.buyerPhone?.isNotEmpty ?? false)
                      pw.Text('Contact: ${widget.buyerPhone}',
                          style: const pw.TextStyle(fontSize: 9)),
                    if (widget.buyerAddress?.isNotEmpty ?? false)
                      pw.Text(widget.buyerAddress!,
                          style: const pw.TextStyle(fontSize: 9)),
                  ],
                ),
              ),

            // Items table — a plain Table can span across pages on its own,
            // unlike a Container, so a long item list no longer silently
            // fails to render when it doesn't fit on one page.
            pw.Table(
              border: pw.TableBorder(
                top: const pw.BorderSide(color: PdfColors.black, width: 0.8),
                bottom: const pw.BorderSide(color: PdfColors.black, width: 0.8),
                left: const pw.BorderSide(color: PdfColors.black, width: 0.8),
                right: const pw.BorderSide(color: PdfColors.black, width: 0.8),
                horizontalInside:
                    const pw.BorderSide(color: PdfColors.grey400, width: 0.5),
                verticalInside:
                    const pw.BorderSide(color: PdfColors.grey400, width: 0.5),
              ),
              columnWidths: _hasDiscount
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
                    _buildTableCell('S.No', bold: true),
                    _buildTableCell('Description of Goods', bold: true),
                    _buildTableCell('Qty', bold: true),
                    _buildTableCell(showGst ? 'Rate (Excl. GST)' : 'Rate', bold: true),
                    if (_hasDiscount)
                      _buildTableCell('Disc. Rate', bold: true),
                    _buildTableCell('Amount', bold: true),
                  ],
                ),
                ...widget.lineItems.asMap().entries.map((e) {
                  final line = e.value;
                  final product = line.product;
                  final qty = line.quantity;
                  // Item rows show the tax-exclusive rate/amount, so the
                  // Amount column sums to the Taxable Value shown below.
                  final (displayPrice, amount) = _lineRateAmount(gst, e.key);
                  final isPerFoot = line.isPerFoot;

                  return pw.TableRow(
                    children: [
                      _buildTableCell('${e.key + 1}'),
                      _buildTableCell('${line.effectiveName} (${product.size})'),
                      _buildTableCell(product.qtyLabel(qty, perFoot: isPerFoot)),
                      _buildTableCell(
                          'INR ${formatRate(_originalRate(gst, e.key) ?? displayPrice)}'),
                      if (_hasDiscount)
                        _buildTableCell('INR ${formatRate(displayPrice)}'),
                      _buildTableCell('INR ${amount.toStringAsFixed(2)}'),
                    ],
                  );
                }),
              ],
            ),

            // Totals
            pw.Container(
              width: double.infinity,
              decoration: _sectionBorder(),
              padding: const pw.EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.end,
                children: [
                  if (gst != null) ...[
                    _plainTotalRow('Taxable Value', gst.taxable),
                    _plainTotalRow('CGST @ $_halfRateLabel%', gst.halfGst),
                    _plainTotalRow('SGST @ $_halfRateLabel%', gst.halfGst),
                    if (gst.hasRoundOff)
                      _plainTotalRow('Round off', gst.roundOff, signed: true),
                    pw.SizedBox(height: 4),
                  ],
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
                        pw.Text('INR ${subtotal.toStringAsFixed(2)}',
                            style: pw.TextStyle(
                                fontSize: 13, fontWeight: pw.FontWeight.bold)),
                      ],
                    ),
                  ),
                  if (_hasDiscount) ...[
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'Discount given: INR ${_totalDiscount.toStringAsFixed(2)} (already in the rates above)',
                      style: const pw.TextStyle(fontSize: 9, color: PdfColors.green800),
                    ),
                  ],
                  if (!widget.isEstimate && widget.paymentMethod == 'Credit' && due > 0) ...[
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
                    amountInWords(subtotal),
                    style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
                  ),
                  if (widget.notes != null && widget.notes!.isNotEmpty) ...[
                    pw.SizedBox(height: 8),
                    pw.Text('Notes: ${widget.notes}',
                        style: const pw.TextStyle(fontSize: 9)),
                  ],
                ],
              ),
            ),

            if (_showBankDetails) bankDetailsPdfSection(_sectionBorder()),
            if (_upiQrAmount > 0)
              upiQrPdfSection(_upiQrAmount, _sectionBorder(),
                  note: _upiNote),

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
                          widget.isEstimate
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
                widget.isEstimate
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

  /// The thermal receipt's content as a flat list of top-level blocks
  /// (rather than one pw.Widget tree) so it can feed either a single
  /// auto-sized pw.Page or a pw.MultiPage that spans multiple physical
  /// pages — see the pageFormat selection in _generatePdf.
  List<pw.Widget> _buildThermalContentChildren(pw.ImageProvider? logoImage) {
    final subtotal = _calculateSubtotal();
    final gst = _gst;
    pw.Widget dashedDivider() => pw.Text(
          '--------------------------------',
          style: const pw.TextStyle(fontSize: 8),
          textAlign: pw.TextAlign.center,
        );

    return [
        // Header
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
                style: pw.TextStyle(
                  fontSize: 12,
                  fontWeight: pw.FontWeight.bold,
                ),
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
              if (_gstEnabled)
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

        // Invoice details
        pw.Text(
          '$_docTitle #: $_docNumber',
          style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
        ),
        pw.Text(
          widget.isEstimate
              ? 'Date: ${DateFormat('dd/MM/yyyy').format(DateTime.now())}'
              : 'Date: ${DateFormat('dd/MM/yyyy').format(DateTime.now())}  Time: ${DateFormat('hh:mm a').format(DateTime.now())}',
          style: const pw.TextStyle(fontSize: 8),
        ),
        pw.SizedBox(height: 4),
        if (_hasBuyerInfo) ...[
          pw.Text(
            'BILL TO',
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
          if (widget.buyerName?.isNotEmpty ?? false)
            pw.Text(widget.buyerName!,
                style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold)),
          if (widget.buyerPhone?.isNotEmpty ?? false)
            pw.Text(widget.buyerPhone!, style: const pw.TextStyle(fontSize: 8)),
          if (widget.buyerAddress?.isNotEmpty ?? false)
            pw.Text(widget.buyerAddress!, style: const pw.TextStyle(fontSize: 8)),
          pw.SizedBox(height: 4),
          dashedDivider(),
          pw.SizedBox(height: 4),
        ],

        // Items
        ...widget.lineItems.asMap().entries.map((e) {
          final line = e.value;
          final product = line.product;
          final qty = line.quantity;
          // Item rows show the tax-exclusive rate/amount, so the sum
          // matches the Taxable Value shown below; GST is added once at
          // the end rather than embedded in each line.
          final (displayPrice, amount) = _lineRateAmount(gst, e.key);
          final isPerFoot = line.isPerFoot;
          final qtyLabel = product.qtyLabel(qty, perFoot: isPerFoot);

          // Inseparable: a receipt spans several pages, and a bare Column is
          // allowed to split across a page break — leaving an item's name on
          // one page and its qty × rate line on the next, under the wrong name.
          return pw.Inseparable(child: pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(
                  '${e.key + 1}. ${line.effectiveName} (${product.size})',
                  style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                ),
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      _originalRate(gst, e.key) != null
                          ? '$qtyLabel x ${formatRate(displayPrice)} '
                              '(Rate ${formatRate(_originalRate(gst, e.key)!)})'
                          : '$qtyLabel x ${formatRate(displayPrice)}',
                      style: const pw.TextStyle(fontSize: 8),
                    ),
                    pw.Text(
                      'INR ${amount.toStringAsFixed(2)}',
                      style: const pw.TextStyle(fontSize: 8),
                    ),
                  ],
                ),
              ],
            ),
          ));
        }),

        dashedDivider(),
        pw.SizedBox(height: 4),

        if (gst != null) ...[
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text('Taxable Value', style: const pw.TextStyle(fontSize: 8)),
              pw.Text('INR ${gst.taxable.toStringAsFixed(2)}',
                  style: const pw.TextStyle(fontSize: 8)),
            ],
          ),
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text('CGST @ $_halfRateLabel%',
                  style: const pw.TextStyle(fontSize: 8)),
              pw.Text('INR ${gst.halfGst.toStringAsFixed(2)}',
                  style: const pw.TextStyle(fontSize: 8)),
            ],
          ),
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text('SGST @ $_halfRateLabel%',
                  style: const pw.TextStyle(fontSize: 8)),
              pw.Text('INR ${gst.halfGst.toStringAsFixed(2)}',
                  style: const pw.TextStyle(fontSize: 8)),
            ],
          ),
          if (gst.hasRoundOff)
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text('Round off', style: const pw.TextStyle(fontSize: 8)),
                pw.Text('INR ${formatRoundOff(gst.roundOff)}',
                    style: const pw.TextStyle(fontSize: 8)),
              ],
            ),
          pw.SizedBox(height: 4),
        ],

        // Total
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Text(
              'TOTAL',
              style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
            ),
            pw.Text(
              'INR ${subtotal.toStringAsFixed(2)}',
              style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
            ),
          ],
        ),
        if (_hasDiscount)
          pw.Text(
            'Discount given: INR ${_totalDiscount.toStringAsFixed(2)}',
            style: const pw.TextStyle(fontSize: 8),
          ),
        if (!widget.isEstimate) ...[
          pw.SizedBox(height: 4),
          dashedDivider(),
          pw.SizedBox(height: 4),

          pw.Text(
            'Payment: ${widget.paymentMethod}',
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
          if (widget.paymentMethod == 'Credit' &&
              (subtotal - widget.initialPayment) > 0) ...[
            pw.Text(
              'Due: INR ${(subtotal - widget.initialPayment).toStringAsFixed(2)}',
              style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
            ),
          ],
        ],

        if (widget.notes != null && widget.notes!.isNotEmpty) ...[
          pw.SizedBox(height: 2),
          pw.Text('Notes: ${widget.notes}', style: const pw.TextStyle(fontSize: 8)),
        ],

        if (_showBankDetails) ...[
          pw.SizedBox(height: 4),
          dashedDivider(),
          pw.SizedBox(height: 4),
          ...bankDetailsThermalLines(),
        ],

        if (_upiQrAmount > 0) ...[
          pw.SizedBox(height: 4),
          dashedDivider(),
          pw.SizedBox(height: 4),
          ...upiQrThermalLines(_upiQrAmount, note: _upiNote),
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
  }

  pw.Widget _buildTableCell(String text, {bool bold = false}) {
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
                textAlign: pw.TextAlign.right,
                style: const pw.TextStyle(fontSize: 10)),
          ),
          pw.SizedBox(width: 12),
          pw.SizedBox(
            width: 90,
            child: pw.Text(
                'INR ${signed ? formatRoundOff(amount) : amount.toStringAsFixed(2)}',
                textAlign: pw.TextAlign.right,
                style: const pw.TextStyle(fontSize: 10)),
          ),
        ],
      ),
    );
  }

  String _formatQuantity(double qty) {
    if (qty == qty.toInt()) {
      return qty.toInt().toString();
    }
    return qty.toStringAsFixed(1);
  }

  @override
  Widget build(BuildContext context) {
    final appBarTitle = widget.isEstimate ? 'Estimate Preview' : 'Bill Preview';

    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: Text(appBarTitle)),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    final subtotal = _calculateSubtotal();
    final profit = _calculateTotalProfit();

    return Scaffold(
      appBar: AppBar(
        title: Text(appBarTitle),
        elevation: 0,
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.isEstimate) _buildRestockWarning(),
                  RepaintBoundary(
                    key: _billKey,
                    child: _buildBillContent(subtotal, profit),
                  ),
                ],
              ),
            ),
          ),
          _buildBottomActions(),
        ],
      ),
    );
  }

  /// Products on this estimate that need more than is in stock, as
  /// (product, units needed). Only for the shop's eyes — it is shown above
  /// the estimate on screen and never printed or shared.
  List<(Product, double)> get _restockNeeded {
    final needed = <String, double>{};
    final products = <String, Product>{};
    for (final line in widget.lineItems) {
      final id = line.product.id;
      if (id.startsWith('custom_')) continue;
      needed[id] = (needed[id] ?? 0) + line.stockUnits;
      products[id] = line.product;
    }
    return [
      for (final entry in needed.entries)
        if (roundQty(entry.value) > roundQty(products[entry.key]!.stock))
          (products[entry.key]!, entry.value),
    ];
  }

  Widget _buildRestockWarning() {
    final short = _restockNeeded;
    if (short.isEmpty) return const SizedBox.shrink();
    const amber = Color(0xFFB45309);
    return Container(
      constraints: const BoxConstraints(maxWidth: 600),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF7E6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFF5C26B)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.inventory_outlined, size: 18, color: amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  short.length == 1
                      ? '1 item needs to be restocked'
                      : '${short.length} items need to be restocked',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, color: amber),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final (product, need) in short)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                '• ${product.name}'
                '${product.size.trim().isEmpty ? '' : ' ${product.size}'}'
                ' — needs ${formatQty(need)}, in stock '
                '${formatQty(product.stock < 0 ? 0 : product.stock)}'
                ' (order ${formatQty(roundQty(need - (product.stock < 0 ? 0 : product.stock)))})',
                style: const TextStyle(fontSize: 12.5, color: amber),
              ),
            ),
          const SizedBox(height: 6),
          const Text(
            'Only shown to you — not printed on the estimate.',
            style: TextStyle(fontSize: 11, color: Colors.black54),
          ),
        ],
      ),
    );
  }

  Widget _buildBillContent(double subtotal, double profit) {
    final gst = _gst;
    return Container(
      constraints: const BoxConstraints(maxWidth: 600),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.1),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          _buildHeader(),
          const Divider(height: 1, thickness: 2),
          _buildBuyerInfo(),

          // Items
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'ITEMS',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: Colors.grey,
                  ),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < widget.lineItems.length; i++)
                  _buildItemRow(i, gst),
              ],
            ),
          ),

          const Divider(height: 1),

          _buildGstControl(),

          // Totals
          _buildTotals(subtotal, profit, gst),

          // Payment method — not applicable to an estimate, since no
          // payment has actually been taken yet.
          if (!widget.isEstimate) _buildPaymentInfo(),

          _buildBankDetailsControl(),
          if (_showBankDetails) _buildBankDetails(),
          if (_upiQrAmount > 0) _buildUpiQrPreview(),

          // Footer
          _buildFooter(),
        ],
      ),
    );
  }

  bool get _hasBuyerInfo =>
      (widget.buyerName?.isNotEmpty ?? false) ||
      (widget.buyerPhone?.isNotEmpty ?? false) ||
      (widget.buyerAddress?.isNotEmpty ?? false);

  Widget _buildBuyerInfo() {
    if (!_hasBuyerInfo) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'BILL TO',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: Colors.grey[600],
            ),
          ),
          const SizedBox(height: 4),
          if (widget.buyerName?.isNotEmpty ?? false)
            Text(widget.buyerName!,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          if (widget.buyerPhone?.isNotEmpty ?? false)
            Text(widget.buyerPhone!, style: const TextStyle(fontSize: 13)),
          if (widget.buyerAddress?.isNotEmpty ?? false)
            Text(widget.buyerAddress!, style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Colors.blue.shade700, Colors.blue.shade500],
        ),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(12),
          topRight: Radius.circular(12),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Logo placeholder
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
            ),
            child: _logoBytes != null
                ? ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.memory(
                _logoBytes!,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) {
                  return const Icon(Icons.store, size: 30, color: Colors.blue);
                },
              ),
            )
                : const Icon(Icons.store, size: 30, color: Colors.blue),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Guru Nanak Traders',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Mobile: 7696379802',
                  style: TextStyle(fontSize: 12, color: Colors.white),
                ),
                const Text(
                  'Nandpur, Teh. Amb, Distt. Una (H.P.)',
                  style: TextStyle(fontSize: 12, color: Colors.white),
                ),
                if (_gstEnabled)
                  const Text(
                    'GSTIN: $_shopGstin',
                    style: TextStyle(fontSize: 12, color: Colors.white),
                  ),
                const SizedBox(height: 4),
                Text(
                  _dealerTagline1,
                  style: TextStyle(
                    fontSize: 10,
                    color: Colors.white.withOpacity(0.9),
                    fontStyle: FontStyle.italic,
                  ),
                ),
                Text(
                  _dealerTagline2,
                  style: TextStyle(
                    fontSize: 10,
                    color: Colors.white.withOpacity(0.9),
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _docTitle.toUpperCase(),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              Text(
                '#: $_docNumber',
                style: TextStyle(
                  fontSize: 14,
                  color: Colors.white,
                ),
              ),
              Text(
                'Date: ${DateFormat('dd/MM/yyyy').format(DateTime.now())}',
                style: TextStyle(fontSize: 13, color: Colors.white),
              ),
              if (!widget.isEstimate)
                Text(
                  'Time: ${DateFormat('hh:mm a').format(DateTime.now())}',
                  style: TextStyle(fontSize: 13, color: Colors.white),
                ),
            ],
          ),)
        ],
      ),
    );
  }

  Widget _buildInvoiceDetails() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            'ESTIMATE #: $_docNumber',
            style: TextStyle(
              fontSize: 14,
              color: Colors.grey[700],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                'Date: ${DateFormat('dd/MM/yyyy').format(DateTime.now())}',
                style: TextStyle(fontSize: 13, color: Colors.grey[700]),
              ),
              Text(
                'Time: ${DateFormat('hh:mm a').format(DateTime.now())}',
                style: TextStyle(fontSize: 13, color: Colors.grey[700]),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildItemRow(int index, GstBreakup? gst) {
    final line = widget.lineItems[index];
    final product = line.product;
    final qty = line.quantity;
    final (displayPrice, amount) = _lineRateAmount(gst, index);
    final isPerFoot = line.isPerFoot;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.grey[50],
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.grey[200]!),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${index + 1}. ${line.effectiveName}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                ),
                Text(
                  product.size,
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey[600],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Text(
              product.qtyLabel(qty, perFoot: isPerFoot),
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13),
            ),
          ),
          Expanded(
            flex: 2,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (_originalRate(gst, index) != null)
                  Text(
                    'INR ${formatRate(_originalRate(gst, index)!)}',
                    style: TextStyle(
                      fontSize: 11,
                      color: Colors.grey[500],
                      decoration: TextDecoration.lineThrough,
                    ),
                  ),
                Text(
                  'INR ${formatRate(displayPrice)}',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 13,
                    color: _originalRate(gst, index) != null
                        ? Colors.green.shade800
                        : null,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              'INR ${amount.toStringAsFixed(2)}',
              textAlign: TextAlign.right,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGstControl() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.blue.shade100),
        ),
        child: Row(
          children: [
            Checkbox(
              value: _gstEnabled,
              onChanged: (v) => setState(() => _gstEnabled = v ?? true),
            ),
            const Text(
              'Show GST (CGST + SGST)',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            if (_gstEnabled) ...[
              const Text('Rate:', style: TextStyle(fontSize: 12)),
              const SizedBox(width: 6),
              SizedBox(
                width: 56,
                child: TextField(
                  controller: _gstRateController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  textAlign: TextAlign.center,
                  decoration: const InputDecoration(
                    isDense: true,
                    suffixText: '%',
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Amount the printed UPI QR asks for: what is still due on a credit
  /// sale, otherwise the bill total. 0 = no QR (turned off, or nothing due).
  double get _upiQrAmount {
    if (!_showUpiQr) return 0;
    final total = _calculateSubtotal();
    final amount = !widget.isEstimate && widget.paymentMethod == 'Credit'
        ? total - widget.initialPayment
        : total;
    return amount > 0 ? double.parse(amount.toStringAsFixed(2)) : 0;
  }

  String? get _upiNote {
    if (_invoiceNumber == null) return null;
    return '${widget.isEstimate ? 'Estimate' : 'Bill'} $_docNumber';
  }

  Widget _buildUpiQrPreview() {
    final amount = _upiQrAmount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Row(
        children: [
          QrImageView(
            data: upiPayLink(amount, note: _upiNote),
            size: 96,
            padding: EdgeInsets.zero,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Scan to pay with any UPI app',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                Text('Amount: ₹${amount.toStringAsFixed(2)}',
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.bold)),
                const SizedBox(height: 2),
                const Text('UPI ID: $kShopUpiId',
                    style: TextStyle(fontSize: 12, color: Colors.black54)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBankDetailsControl() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.blue.shade100),
        ),
        child: Row(
          children: [
            Checkbox(
              value: _showBankDetails,
              onChanged: (v) {
                final value = v ?? true;
                setState(() => _showBankDetails = value);
                SettingsService().setShowBankDetails(value);
              },
            ),
            const Flexible(
              child: Text(
                'Show bank account details',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 12),
            Checkbox(
              value: _showUpiQr,
              onChanged: (v) {
                final value = v ?? true;
                setState(() => _showUpiQr = value);
                SettingsService().setShowUpiQr(value);
              },
            ),
            const Flexible(
              child: Text(
                'Print UPI QR',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBankDetails() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'BANK DETAILS',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: Colors.grey,
            ),
          ),
          const SizedBox(height: 8),
          for (final (label, value) in BankDetails.rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                children: [
                  SizedBox(
                    width: 80,
                    child: Text(label, style: const TextStyle(fontSize: 13)),
                  ),
                  Expanded(
                    child: Text(
                      value,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTotals(double subtotal, double profit, GstBreakup? gst) {
    final showGst = gst != null;
    final taxable = gst?.taxable ?? subtotal;
    final cgst = gst?.halfGst ?? 0;
    final sgst = cgst;

    return Container(
      padding: const EdgeInsets.all(16),
      color: Colors.grey[50],
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(showGst ? 'Taxable Value:' : 'Subtotal:',
                  style: const TextStyle(fontSize: 14)),
              Text(
                'INR ${taxable.toStringAsFixed(2)}',
                style: const TextStyle(fontSize: 14),
              ),
            ],
          ),
          if (showGst) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('CGST @ $_halfRateLabel%:',
                    style: TextStyle(fontSize: 13, color: Colors.grey[700])),
                Text('INR ${cgst.toStringAsFixed(2)}',
                    style: TextStyle(fontSize: 13, color: Colors.grey[700])),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('SGST @ $_halfRateLabel%:',
                    style: TextStyle(fontSize: 13, color: Colors.grey[700])),
                Text('INR ${sgst.toStringAsFixed(2)}',
                    style: TextStyle(fontSize: 13, color: Colors.grey[700])),
              ],
            ),
            if (gst.hasRoundOff) ...[
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Round off:',
                      style: TextStyle(fontSize: 13, color: Colors.grey[700])),
                  Text('INR ${formatRoundOff(gst.roundOff)}',
                      style: TextStyle(fontSize: 13, color: Colors.grey[700])),
                ],
              ),
            ],
          ],
          const Divider(height: 20),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'TOTAL:',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                'INR ${subtotal.toStringAsFixed(2)}',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.green,
                ),
              ),
            ],
          ),
          if (_hasDiscount) ...[
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('Discount given:',
                    style: TextStyle(fontSize: 13, color: Colors.green.shade800)),
                Text('INR ${_totalDiscount.toStringAsFixed(2)}',
                    style: TextStyle(fontSize: 13, color: Colors.green.shade800)),
              ],
            ),
          ],
          // const SizedBox(height: 8),
          // Row(
          //   mainAxisAlignment: MainAxisAlignment.spaceBetween,
          //   children: [
          //     Text(
          //       'Profit:',
          //       style: TextStyle(
          //         fontSize: 13,
          //         color: Colors.grey[600],
          //       ),
          //     ),
          //     Text(
          //       'INR ${profit.toStringAsFixed(2)}',
          //       style: TextStyle(
          //         fontSize: 13,
          //         color: Colors.green[700],
          //         fontWeight: FontWeight.w600,
          //       ),
          //     ),
          //   ],
          // ),
        ],
      ),
    );
  }

  Widget _buildPaymentInfo() {
    final isCredit = widget.paymentMethod == 'Credit';
    final due = _calculateSubtotal() - widget.initialPayment;
    return Container(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                widget.paymentMethod == 'Cash'
                    ? Icons.money
                    : widget.paymentMethod == 'Card'
                    ? Icons.credit_card
                    : isCredit
                    ? Icons.schedule
                    : Icons.account_balance,
                size: 20,
                color: Colors.grey[600],
              ),
              const SizedBox(width: 8),
              Text(
                'Payment Method: ${widget.paymentMethod}',
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
            ],
          ),
          if (isCredit && due > 0) ...[
            const SizedBox(height: 6),
            Text(
              'Due: ₹${due.toStringAsFixed(2)}',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 14,
                color: Colors.red.shade700,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFooter() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: const BorderRadius.only(
          bottomLeft: Radius.circular(12),
          bottomRight: Radius.circular(12),
        ),
      ),
      child: const Center(
        child: Text(
          'Thank you for your business!',
          style: TextStyle(
            fontSize: 14,
            fontStyle: FontStyle.italic,
            color: Colors.blue,
          ),
        ),
      ),
    );
  }

  Widget _buildBottomActions() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 10,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _isSaving ? null : _showPrintOptions,
              icon: const Icon(Icons.print),
              label: Text(widget.isEstimate ? 'Print Estimate' : 'Print Bill'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
            ),
          ),
          if (widget.isEstimate && widget.onConvertToSale != null) ...[
            const SizedBox(width: 12),
            Expanded(
              flex: 2,
              child: ElevatedButton.icon(
                onPressed: _isSaving ? null : _convertToSale,
                icon: const Icon(Icons.point_of_sale),
                label: const Text('Convert to Sale'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: AppColors.green,
                  foregroundColor: Colors.white,
                ),
              ),
            ),
          ],
          if (widget.isEstimate) ...[
            const SizedBox(width: 12),
            Expanded(
              flex: 2,
              child: ElevatedButton.icon(
                onPressed:
                    _isSaving || _estimateId != null ? null : _saveEstimate,
                icon: Icon(_estimateId != null
                    ? Icons.check_circle
                    : Icons.bookmark_add_outlined),
                label: Text(_estimateId != null
                    ? 'Saved as $_docNumber'
                    : _isSaving
                        ? 'Saving...'
                        : widget.editingEstimate != null
                            ? 'Update $_docNumber'
                            : 'Save Estimate'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: AppColors.blue,
                  foregroundColor: Colors.white,
                ),
              ),
            ),
          ],
          if (!widget.readOnly && !widget.isEstimate) ...[
            const SizedBox(width: 12),
            Expanded(
              flex: 2,
              child: ElevatedButton.icon(
                onPressed: _isSaving ? null : _completeSale,
                icon: _isSaving
                    ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
                    : const Icon(Icons.check_circle),
                label: Text(_isSaving ? 'Processing...' : 'Complete Sale'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: Colors.green,
                  foregroundColor: Colors.white,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}