// KEY IMPROVEMENTS:
// 1. Added quantity popup when selecting a product
// 2. Cart items maintain the order they were added
// 3. Improved user experience with quick quantity entry

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:intl/intl.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../widgets/rack_dialog.dart';
import '../widgets/buy_list_button.dart';
import '../widgets/store_stock_button.dart';
import '../widgets/tinting_fields.dart';
import 'package:flutter/services.dart';

import '../../models/party_model.dart';
import '../../models/referrer_model.dart';
import '../../models/product_model.dart';
import '../../models/sale_model.dart';
import '../../services/firebase_service.dart';
import '../../services/invoice_service.dart';
import '../../services/ledger_service.dart';
import '../../models/estimate_model.dart';
import '../../services/estimate_service.dart';
import '../../services/sales_service.dart';
import '../../services/settings_service.dart';
import '../../services/sale_draft_service.dart';
import '../../services/referrer_service.dart';
import '../../utils/bill_share.dart';
import '../widgets/upi_qr_dialog.dart';
import '../../utils/cart_discount.dart';
import '../screens/add_product_screen.dart';
import '../screens/add_product_web_screen.dart';
import '../screens/bill_preview_screen.dart';
import '../screens/ledger_screen.dart';
import '../widgets/ledger_share_sheet.dart';
import '../widgets/referrer_widgets.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/sale_keyboard.dart';
import '../../utils/product_search.dart';
import '../../utils/quantity.dart';
import '../../utils/tint_cost.dart';

enum ProductSortOption { newest, lowStock, highSelling }

// Custom item class for non-inventory items
class CustomItem {
  final String id;
  final String name;
  final double amount;
  final int quantity;

  CustomItem({
    required this.id,
    required this.name,
    required this.amount,
    this.quantity = 1,
  });

  CustomItem copyWith({
    String? id,
    String? name,
    double? amount,
    int? quantity,
  }) {
    return CustomItem(
      id: id ?? this.id,
      name: name ?? this.name,
      amount: amount ?? this.amount,
      quantity: quantity ?? this.quantity,
    );
  }
}

/// A cart line just removed, kept for Undo: a product line (as
/// RecordSaleScreen's line snapshot) or a custom item, and where it was.
class _RemovedLine {
  final String label;
  final int index;
  final Map<String, dynamic>? line;
  final CustomItem? custom;

  const _RemovedLine({
    required this.label,
    required this.index,
    this.line,
    this.custom,
  });
}

/// Someone who has bought before, from past sales' buyer details.
class _KnownBuyer {
  final String name;
  final String phone;
  final String address;
  final DateTime lastDate;

  const _KnownBuyer({
    required this.name,
    required this.phone,
    required this.address,
    required this.lastDate,
  });
}

/// One resolved, independent cart line. The same product can appear as more
/// than one _CartLine (e.g. a customer buys 5, then comes back later the
/// same day for 3 more) — each addition keeps its own quantity/price/
/// per-foot flag rather than merging into a shared total.
class _CartLine {
  final String lineKey;
  final Product product;
  final double quantity;
  /// The rate actually charged — after the cart discount, if one applies.
  final double price;
  final bool isPerFoot;

  /// Customer-facing name override for this line only (estimates only —
  /// see [_lineNameOverride]); null means show the product's real name.
  final String? nameOverride;

  /// The rate before the cart discount ([_discountAmount]) was spread over
  /// this line; null when the line isn't discounted.
  final double? originalPrice;

  /// Shade and per-unit tint charge of a tinted paint bucket (see
  /// [_lineColorCode]); [price] already includes the tint charge.
  final String? colorCode;
  final double? tintPrice;

  /// What the tint charge costs the shop (see tintCostFor).
  final double? tintCost;

  /// Units of the Tint product in each bucket (see [_lineTintUnits]).
  final double? tintUnits;

  /// The line's own rate before any cart discount — what its price field
  /// edits.
  double get basePrice => originalPrice ?? price;

  /// The product's name, with the colour code of a tinted bucket.
  String get productName =>
      SaleItem.nameWithColorCode(product.name, colorCode);

  const _CartLine({
    required this.lineKey,
    required this.product,
    required this.quantity,
    required this.price,
    required this.isPerFoot,
    this.nameOverride,
    this.originalPrice,
    this.colorCode,
    this.tintPrice,
    this.tintCost,
    this.tintUnits,
  });
}

class RecordSaleScreen extends StatefulWidget {
  /// Start the sale already linked to this shopkeeper's ledger (opened from
  /// their ledger's "New Sale").
  final Party? party;

  /// Start with this saved estimate's items and buyer in the cart
  /// ("Convert to sale"); it's marked converted once the sale completes.
  final Estimate? fromEstimate;

  /// Editing [fromEstimate] rather than selling it: the Estimate button
  /// saves the changes back to the same estimate (same E-number).
  final bool editEstimate;

  const RecordSaleScreen(
      {super.key, this.party, this.fromEstimate, this.editEstimate = false});

  @override
  State<RecordSaleScreen> createState() => _RecordSaleScreenState();
}

class _RecordSaleScreenState extends State<RecordSaleScreen>
    with SaleKeyboardMixin {
  final FirebaseService _firebaseService = FirebaseService();
  final SalesService _salesService = SalesService();
  final SettingsService _settingsService = SettingsService();
  final InvoiceService _invoiceService = InvoiceService();
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _notesController = TextEditingController();
  final TextEditingController _cartSearchController = TextEditingController();
  final TextEditingController _buyerNameController = TextEditingController();
  final TextEditingController _buyerPhoneController = TextEditingController();
  final TextEditingController _buyerAddressController = TextEditingController();
  final TextEditingController _creditPaidController = TextEditingController();
  final TextEditingController _incentiveController = TextEditingController();

  List<Product> _allProducts = [];
  List<Product> _filteredProducts = [];

  // The cart holds independent *lines*, not one slot per product — the same
  // product can be added more than once (e.g. a customer buys 5, runs short,
  // comes back for 3 more the same day) and each addition stays its own line
  // instead of silently merging into a combined quantity. Every map below is
  // keyed by a synthetic lineKey (see _newLineKey), not by productId;
  // _lineProductId resolves a lineKey back to the real product.
  Map<String, double> _selectedQuantities = {};
  Map<String, double> _customPrices = {};
  List<String> _cartItemOrder = []; // Track order of lines added to cart
  Map<String, String> _lineProductId = {}; // lineKey -> productId
  int _lineKeyCounter = 0;

  // Per-line display-name override, keyed by lineKey — lets a line be
  // relabeled for a customer-facing document without touching the real
  // Product.name in the catalog. Only ever applied to an *estimate*
  // printout (see BillLineItem.displayName / _showBillPreview); a real
  // bill/invoice always uses the product's actual name.
  Map<String, String> _lineNameOverride = {};

  // Tinted emulsion buckets (Product.isTintable), keyed by lineKey: the
  // shade's colour code and the per-unit tint charge. The line's price in
  // _customPrices is bucket + tint.
  Map<String, String> _lineColorCode = {};
  Map<String, double> _lineTintPrice = {};
  // Units of the Tint product mixed into each bucket — what the tint cost
  // and the Tint stock taken are counted from.
  Map<String, double> _lineTintUnits = {};

  // Pipe lines sold by the foot instead of by whole unit (see
  // Product.feetPerPipe) — keyed by lineKey, same as _customPrices. Stock
  // is deducted in whole pipes via _stockUnitsFor, not by the foot.
  Map<String, bool> _perFootItems = {};

  // Custom items (non-inventory items)
  Map<String, CustomItem> _customItems = {};
  List<String> _customItemOrder = []; // Track order of custom items

  String _searchQuery = '';
  String _cartSearchQuery = '';
  bool _isLoading = true;
  bool _isSaving = false;
  String _paymentMethod = 'Cash';

  // Category filtering
  List<String> _categories = [];
  String? _selectedCategory; // null means "All Categories"
  bool _isLoadingCategories = true;

  // Subcategory filtering (scoped to the selected category, same source data
  // used by the product-creation subcategory dropdown).
  Map<String, List<String>> _allSubcategories = {};
  String? _selectedSubcategory;

  // Size filtering (multi-select, ANDed with category)
  Set<String> _selectedSizes = {};

  // Quick category picker (left-side rail: PPR / CPVC / PVC / GI — the shop's
  // top sellers). Independent of the category/subcategory/search filters
  // above: picking one here takes over the product grid until cleared, so
  // it stays a fast, single-purpose path rather than interacting with the
  // general filter state. A category alone isn't enough to narrow results
  // usefully (a pipe type spans many sizes), so the grid stays empty until
  // a size is picked too.
  static const List<String> _quickCategories = ['PPR', 'CPVC', 'PVC', 'GI'];
  String? _quickCategory;
  // GI is sold as both pipe and nipple fittings, tagged via subcategory
  // (e.g. subcategory "Nipple"), sharing the same diameter sizes — so GI
  // needs an extra Pipe/Nipple split the other quick categories don't.
  String? _quickGiType;
  String? _quickSize;

  // Stock filtering
  bool _inStockOnly = false;
  bool _lowStockOnly = false;

  // Recent search terms (persisted via SettingsService), shown as quick-tap
  // chips above the search field.
  List<String> _recentSearches = [];

  // Sort option
  // Most sold first: the items people ask for come to the top.
  ProductSortOption _currentSortOption = ProductSortOption.highSelling;

  // Show purchase prices and margin
  bool showPurchasePrices = true;

  // Mock sale: records the sale for profit review but does NOT deduct stock
  // and stays out of revenue/profit analytics.
  bool _isMockSale = false;

  // Wholesale sale (to a shopkeeper): every product is priced at its
  // wholesale price instead of its retail sale price.
  bool _isWholesale = false;

  /// The shopkeeper this sale goes on the ledger of, if any.
  Party? _party;

  /// The plumber/painter who brought this sale, if any.
  Referrer? _referrer;

  // Margin & discount readout is hidden by default (it's internal-only, not
  // needed for a quick sale) — shown via a toggle when actually wanted.
  bool _showMarginSection = false;

  // Credit/buyer/mock-sale/notes card starts expanded (they're usually set
  // once per sale) — collapsible so it can be tucked away afterward.
  bool _showSaleDetails = true;

  // Blanket cart discount (0-100), applied against each item's list price
  // (product.salePrice), never printed on the bill — internal negotiating
  // tool only. The slider itself stops at breakeven (cost price) as a
  // sensible default, but manual per-item price entry has no floor at all —
  // some sales are intentionally done at a thin margin (or a loss) and
  // that's the shop owner's call, not a hardcoded rule.
  double _discountPercent = 0;

  // Flat discount (₹) given on the whole sale, entered at checkout. Unlike
  // the slider above it is printed on the bill: it's spread over the cart
  // lines as a lower per-item rate (see _cartLines), each line keeping its
  // original rate alongside, so a later return refunds the discounted rate.
  // PPR pipes are never discounted (see _isDiscountExempt).
  double _discountAmount = 0;
  final TextEditingController _discountController = TextEditingController();

  // ---- Unsaved bill & bills on hold (see SaleDraftService)
  final SaleDraftService _draftService = SaleDraftService();
  Timer? _draftTimer;

  /// False until any saved draft has been looked at on opening — saving
  /// before that would overwrite it with the still-empty cart.
  bool _draftReady = false;
  List<Map<String, dynamic>> _heldBills = [];

  /// The last line taken out of the cart, for Undo.
  _RemovedLine? _lastRemoved;

  // ---- Quick-add row: pinned products, then best sellers
  List<String> _pinnedIds = [];
  List<Product>? _quickAddCache;

  // "Goes with" strip: suggestions for the item last added to the cart.
  String? _hiddenSuggestionsFor; // anchor product id the user closed
  _CompanionIndex? _companionIndex; // built from past sales, on first use
  static const int _quickAddCount = 12;

  // ---- Past sales, for buyer suggestions, their last bill and last price
  List<Sale> _pastSales = [];
  List<_KnownBuyer> _knownBuyers = [];
  final FocusNode _buyerNameFocus = FocusNode();
  final FocusNode _buyerPhoneFocus = FocusNode();

  bool get _isDesktop => MediaQuery.of(context).size.width >= 1200;
  bool get _isTablet => MediaQuery.of(context).size.width >= 768;

  /// Every change to the screen also saves the cart as a draft (shortly
  /// after, so a burst of changes is one save).
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _scheduleDraftSave();
  }

  bool get _cartIsEmpty => _cartItemOrder.isEmpty && _customItems.isEmpty;

  void _scheduleDraftSave() {
    if (!_draftReady) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 600), _saveDraftNow);
  }

  Future<void> _saveDraftNow() {
    _draftTimer?.cancel();
    return _draftService.setDraft(_cartIsEmpty ? null : _cartSnapshot());
  }

  /// One cart line as plain data (for drafts, held bills and Undo).
  Map<String, dynamic> _lineSnapshot(String key) => {
        'productId': _lineProductId[key],
        'qty': _selectedQuantities[key],
        'price': _customPrices[key],
        'perFoot': _perFootItems[key] ?? false,
        if (_lineNameOverride[key] != null) 'name': _lineNameOverride[key],
        if (_lineColorCode[key] != null) 'colorCode': _lineColorCode[key],
        if (_lineTintPrice[key] != null) 'tintPrice': _lineTintPrice[key],
        if (_lineTintUnits[key] != null) 'tintUnits': _lineTintUnits[key],
      };

  /// Puts a line from [_lineSnapshot] back in the cart (at [at], or the
  /// end). Call inside setState. False when its product is gone.
  bool _restoreLine(Map<String, dynamic> l, {int? at}) {
    final id = l['productId'] as String?;
    final product = id == null ? null : _findProductById(id);
    final qty = (l['qty'] as num?)?.toDouble();
    final price = (l['price'] as num?)?.toDouble();
    if (product == null || qty == null || price == null) return false;
    final key = _newLineKey(product.id);
    if (at == null || at >= _cartItemOrder.length) {
      _cartItemOrder.add(key);
    } else {
      _cartItemOrder.insert(math.max(0, at), key);
    }
    _lineProductId[key] = product.id;
    _selectedQuantities[key] = qty;
    _customPrices[key] = price;
    _perFootItems[key] = l['perFoot'] == true;
    if (l['name'] is String) _lineNameOverride[key] = l['name'];
    if (l['colorCode'] is String) _lineColorCode[key] = l['colorCode'];
    final tint = (l['tintPrice'] as num?)?.toDouble();
    if (tint != null) _lineTintPrice[key] = tint;
    final units = (l['tintUnits'] as num?)?.toDouble();
    if (units != null) _lineTintUnits[key] = units;
    return true;
  }

  /// The whole bill in progress as plain data.
  Map<String, dynamic> _cartSnapshot() => {
        'savedAt': DateTime.now().toIso8601String(),
        'lines': [for (final key in _cartItemOrder) _lineSnapshot(key)],
        'custom': [
          for (final id in _customItemOrder)
            if (_customItems[id] != null)
              {
                'id': id,
                'name': _customItems[id]!.name,
                'amount': _customItems[id]!.amount,
                'qty': _customItems[id]!.quantity,
              }
        ],
        'buyerName': _buyerNameController.text,
        'buyerPhone': _buyerPhoneController.text,
        'buyerAddress': _buyerAddressController.text,
        'notes': _notesController.text,
        'payment': _paymentMethod,
        'creditPaid': _creditPaidController.text,
        'wholesale': _isWholesale,
        'mock': _isMockSale,
        'discount': _discountController.text,
        'partyId': _party?.id,
        'partyName': _party?.name,
        'referrerId': _referrer?.id,
        'incentive': _incentiveController.text,
        'total': _totalAmount,
        'count': _totalItemsInCart,
      };

  /// Empties the cart and the sale's details. Call inside setState.
  void _resetCartState() {
    _selectedQuantities.clear();
    _customPrices.clear();
    _clearDiscount();
    _perFootItems.clear();
    _lineColorCode.clear();
    _lineTintPrice.clear();
    _lineTintUnits.clear();
    _cartItemOrder.clear();
    _lineProductId.clear();
    _lineNameOverride.clear();
    _customItems.clear();
    _customItemOrder.clear();
    _notesController.clear();
    _buyerNameController.clear();
    _buyerPhoneController.clear();
    _buyerAddressController.clear();
    _creditPaidController.clear();
    _incentiveController.clear();
    _cartSearchController.clear();
    _isMockSale = false;
    _isWholesale = false;
    _party = null;
    _referrer = null;
    _discountPercent = 0;
    _paymentMethod = 'Cash';
    _lastRemoved = null;
  }

  /// Loads a bill from [_cartSnapshot] into the (emptied) cart. Returns how
  /// many of its lines were left out because their product is gone.
  Future<int> _restoreSnapshot(Map<String, dynamic> snap) async {
    var missing = 0;
    setState(() {
      _resetCartState();
      _isWholesale = snap['wholesale'] == true;
      _isMockSale = snap['mock'] == true;
      _paymentMethod = (snap['payment'] as String?) ?? 'Cash';
      for (final l in (snap['lines'] as List? ?? const [])) {
        if (!_restoreLine(Map<String, dynamic>.from(l as Map))) missing++;
      }
      for (final c in (snap['custom'] as List? ?? const [])) {
        final m = Map<String, dynamic>.from(c as Map);
        final id = (m['id'] as String?) ??
            DateTime.now().microsecondsSinceEpoch.toString();
        _customItems[id] = CustomItem(
          id: id,
          name: (m['name'] as String?) ?? 'Item',
          amount: (m['amount'] as num?)?.toDouble() ?? 0,
          quantity: (m['qty'] as num?)?.toInt() ?? 1,
        );
        _customItemOrder.add(id);
      }
      _buyerNameController.text = (snap['buyerName'] as String?) ?? '';
      _buyerPhoneController.text = (snap['buyerPhone'] as String?) ?? '';
      _buyerAddressController.text = (snap['buyerAddress'] as String?) ?? '';
      _notesController.text = (snap['notes'] as String?) ?? '';
      _creditPaidController.text = (snap['creditPaid'] as String?) ?? '';
      _incentiveController.text = (snap['incentive'] as String?) ?? '';
      final discount = (snap['discount'] as String?) ?? '';
      _discountController.text = discount;
      final d = double.tryParse(discount) ?? 0;
      _discountAmount = d < 0 ? 0 : d;
    });

    // The ledger party and plumber/painter are looked up again; not finding
    // them just leaves them off.
    final partyId = snap['partyId'] as String?;
    if (partyId != null) {
      try {
        final parties = await LedgerService().getParties(PartyType.customer);
        final party = parties.where((p) => p.id == partyId).firstOrNull;
        if (party != null && mounted) setState(() => _party = party);
      } catch (_) {}
    }
    final referrerId = snap['referrerId'] as String?;
    if (referrerId != null) {
      try {
        final all = await ReferrerService().getReferrers();
        final r = all.where((x) => x.id == referrerId).firstOrNull;
        if (r != null && mounted) setState(() => _referrer = r);
      } catch (_) {}
    }
    return missing;
  }

  /// On opening: brings back a bill left unsaved last time — or, if this
  /// screen opened with its own cart (an estimate, a shopkeeper), puts that
  /// bill on hold instead of losing it.
  Future<void> _restoreDraftOnStart() async {
    final draft = await _draftService.getDraft();
    final held = await _draftService.getHeld();
    if (!mounted) return;
    _heldBills = held;
    final hasItems = draft != null &&
        (((draft['lines'] as List?)?.isNotEmpty ?? false) ||
            ((draft['custom'] as List?)?.isNotEmpty ?? false));
    if (hasItems) {
      final openedWithCart = widget.fromEstimate != null ||
          widget.party != null ||
          !_cartIsEmpty;
      if (openedWithCart) {
        _heldBills = [..._heldBills, draft];
        await _draftService.setHeld(_heldBills);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Your unsaved bill was put on hold'),
          ));
        }
      } else {
        final missing = await _restoreSnapshot(draft);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Restored your unsaved bill'
                '${missing > 0 ? ' — $missing item${missing == 1 ? '' : 's'} no longer in your products' : ''}'),
            duration: const Duration(seconds: 6),
            action: SnackBarAction(
              label: 'Discard',
              onPressed: () => setState(_resetCartState),
            ),
          ));
        }
      }
    }
    _draftReady = true;
    if (mounted) setState(() {});
  }

  /// "Ramesh · 5 items · ₹1,240" for a held bill.
  String _heldLabel(Map<String, dynamic> snap) {
    final name = ((snap['buyerName'] as String?)?.trim().isNotEmpty ?? false)
        ? (snap['buyerName'] as String).trim()
        : ((snap['partyName'] as String?) ?? 'Customer');
    final count = (snap['count'] as num?)?.toInt() ?? 0;
    final total = (snap['total'] as num?)?.toDouble() ?? 0;
    return '$name · $count item${count == 1 ? '' : 's'} · '
        '₹${total.toStringAsFixed(0)}';
  }

  /// Parks the bill in progress and clears the cart for the next customer.
  Future<void> _holdCurrentBill() async {
    if (_cartIsEmpty) return;
    final snap = _cartSnapshot();
    setState(() {
      _heldBills = [..._heldBills, snap];
      _resetCartState();
    });
    await _draftService.setHeld(_heldBills);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('On hold: ${_heldLabel(snap)}'),
      action: SnackBarAction(label: 'Bills on hold', onPressed: _showHeldBills),
    ));
  }

  /// Brings back held bill [index]. A bill in progress takes its place on
  /// hold, so nothing is lost.
  Future<void> _resumeHeld(int index) async {
    if (index < 0 || index >= _heldBills.length) return;
    final snap = _heldBills[index];
    final rest = [..._heldBills]..removeAt(index);
    if (!_cartIsEmpty) rest.add(_cartSnapshot());
    setState(() => _heldBills = rest);
    await _draftService.setHeld(rest);
    final missing = await _restoreSnapshot(snap);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Resumed: ${_heldLabel(snap)}'
          '${missing > 0 ? ' — $missing item${missing == 1 ? '' : 's'} no longer in your products' : ''}'),
      duration: const Duration(seconds: 2),
    ));
  }

  Future<void> _showHeldBills() async {
    await showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(
                  'Bills on hold (${_heldBills.length})',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
              if (!_cartIsEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    'The bill you have open now goes on hold in its place.',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                  ),
                ),
              if (_heldBills.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('No bills on hold',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textMuted)),
                ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (var i = _heldBills.length - 1; i >= 0; i--)
                      ListTile(
                        leading: const CircleAvatar(
                          backgroundColor: AppColors.blueTint,
                          child: Icon(Icons.pause, color: AppColors.blue),
                        ),
                        title: Text(_heldLabel(_heldBills[i])),
                        subtitle: Text(() {
                          final at = DateTime.tryParse(
                              (_heldBills[i]['savedAt'] as String?) ?? '');
                          return at == null
                              ? 'On hold'
                              : 'On hold since ${DateFormat('d MMM, h:mm a').format(at)}';
                        }()),
                        trailing: IconButton(
                          tooltip: 'Delete',
                          icon: const Icon(Icons.delete_outline,
                              color: AppColors.stockOut),
                          onPressed: () async {
                            final rest = [..._heldBills]..removeAt(i);
                            setState(() => _heldBills = rest);
                            setSheet(() {});
                            await _draftService.setHeld(rest);
                            if (rest.isEmpty && sheetContext.mounted) {
                              Navigator.pop(sheetContext);
                            }
                          },
                        ),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _resumeHeld(i);
                        },
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// App-bar buttons: hold the bill in progress, and the bills on hold.
  List<Widget> _holdActions() => [
        if (!_cartIsEmpty)
          TextButton.icon(
            onPressed: _holdCurrentBill,
            icon: const Icon(Icons.pause_circle_outline, size: 20),
            label: const Text('Hold'),
          ),
        if (_heldBills.isNotEmpty)
          IconButton(
            onPressed: _showHeldBills,
            tooltip: 'Bills on hold',
            icon: Badge(
              label: Text('${_heldBills.length}'),
              child: const Icon(Icons.receipt_long_outlined),
            ),
          ),
      ];

  // ---- Undo

  /// "Removed X · Undo" strip shown above the cart lines.
  Widget _buildUndoBar({VoidCallback? afterChange}) {
    final removed = _lastRemoved;
    if (removed == null) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.only(left: 12),
      decoration: BoxDecoration(
        color: AppColors.navy,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Removed ${removed.label}',
              style: const TextStyle(color: Colors.white, fontSize: 13),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(
            onPressed: () {
              _undoRemove();
              afterChange?.call();
            },
            child: const Text('UNDO',
                style: TextStyle(
                    color: Colors.amberAccent, fontWeight: FontWeight.bold)),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 16, color: Colors.white70),
            onPressed: () {
              setState(() => _lastRemoved = null);
              afterChange?.call();
            },
          ),
        ],
      ),
    );
  }

  void _undoRemove() {
    final removed = _lastRemoved;
    if (removed == null) return;
    setState(() {
      _lastRemoved = null;
      if (removed.line != null) {
        _restoreLine(removed.line!, at: removed.index);
      } else if (removed.custom != null) {
        final c = removed.custom!;
        _customItems[c.id] = c;
        _customItemOrder.insert(
            math.min(removed.index, _customItemOrder.length), c.id);
      }
    });
  }

  // ---- Quick-add row

  /// Pinned products first, then the best sellers, [_quickAddCount] in all.
  List<Product> get _quickAddProducts {
    final cached = _quickAddCache;
    if (cached != null) return cached;
    final byId = {for (final p in _allProducts) p.id: p};
    final list = <Product>[
      for (final id in _pinnedIds)
        if (byId[id] != null) byId[id]!,
    ];
    final pinned = list.map((p) => p.id).toSet();
    final best = _allProducts
        .where((p) => !pinned.contains(p.id) && p.totalSold > 0)
        .toList()
      ..sort((a, b) => b.totalSold.compareTo(a.totalSold));
    list.addAll(best.take(math.max(0, _quickAddCount - list.length)));
    return _quickAddCache = list;
  }

  Future<void> _togglePin(Product product) async {
    final pins = [..._pinnedIds];
    final wasPinned = pins.remove(product.id);
    if (!wasPinned) pins.insert(0, product.id);
    setState(() {
      _pinnedIds = pins;
      _quickAddCache = null;
    });
    await _draftService.setPinned(pins);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(wasPinned
          ? 'Unpinned ${product.name}'
          : 'Pinned ${product.name} to the quick-add row'),
      duration: const Duration(seconds: 1),
    ));
  }

  /// One tap: one more of [product] — on its last cart line, or a new line
  /// at the usual price. Paint to tint and pipes (per foot or not) open the
  /// full dialog. Going past the stock is allowed in the cart (an estimate
  /// may need more than is in stock); a real sale checks stock when saved.
  void _quickAdd(Product product) {
    if (product.isTintable || product.feetPerPipe != null) {
      _showQuantityDialog(product);
      return;
    }
    String? lastKey;
    for (final key in _cartItemOrder.reversed) {
      if (_lineProductId[key] == product.id &&
          !(_perFootItems[key] ?? false)) {
        lastKey = key;
        break;
      }
    }
    if (lastKey == null) {
      _addToCartWithPrice(
          product, 1, _lastPriceForProduct(product.id) ?? _listPriceOf(product));
      return;
    }
    final qty = roundQty((_selectedQuantities[lastKey] ?? 0) + 1);
    setState(() => _selectedQuantities[lastKey!] = qty);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('${product.name}: ${product.qtyLabel(qty)}'),
      duration: const Duration(milliseconds: 800),
      backgroundColor: AppColors.green,
    ));
  }

  Future<void> _showProductMenu(Product product) async {
    final pinned = _pinnedIds.contains(product.id);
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
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text('${product.name} ${product.size}',
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.bold)),
            ),
            ListTile(
              leading: const Icon(Icons.edit_note),
              title: const Text('Add with quantity & price…'),
              onTap: () {
                Navigator.pop(sheetContext);
                _showQuantityDialog(product);
              },
            ),
            ListTile(
              leading: const Icon(Icons.place_outlined),
              title: Text((product.rack ?? '').isEmpty
                  ? 'Set rack'
                  : 'Rack ${product.rack} — change'),
              onTap: () async {
                Navigator.pop(sheetContext);
                final rack = await showRackDialog(context, product,
                    allProducts: _allProducts);
                if (rack == null || !mounted) return;
                // Show it straight away; the product stream catches up.
                setState(() {
                  final i = _allProducts.indexWhere((p) => p.id == product.id);
                  if (i != -1) {
                    _allProducts[i] = _allProducts[i].copyWith(rack: rack);
                  }
                });
              },
            ),
            ListTile(
              leading: Icon(pinned ? Icons.push_pin_outlined : Icons.push_pin),
              title: Text(pinned
                  ? 'Unpin from quick-add row'
                  : 'Pin to quick-add row'),
              onTap: () {
                Navigator.pop(sheetContext);
                _togglePin(product);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickAddRow() {
    final products = _quickAddProducts;
    return SizedBox(
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: products.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final p = products[i];
          final inCart = _cartQuantityForProduct(p.id);
          final pinned = _pinnedIds.contains(p.id);
          return GestureDetector(
            onLongPress: () => _showProductMenu(p),
            onSecondaryTap: () => _showProductMenu(p),
            child: ActionChip(
              avatar: Icon(
                pinned ? Icons.push_pin : Icons.bolt,
                size: 16,
                color: pinned ? AppColors.blue : const Color(0xFFD97706),
              ),
              label: Text(
                '${p.name} ${p.size}'.trim() +
                    (inCart > 0 ? ' · ${formatQty(inCart)}' : ''),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: inCart > 0 ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
              backgroundColor:
                  inCart > 0 ? AppColors.blueTint : AppColors.page,
              side: BorderSide.none,
              visualDensity: VisualDensity.compact,
              onPressed: () => _quickAdd(p),
            ),
          );
        },
      ),
    );
  }

  // ---- "Goes with" suggestions

  /// Pipe/fitting material families. Products keep these either as the
  /// category itself or as a subcategory under "Sanitary".
  static const List<String> _materialFamilies = [
    'PPR', 'CPVC', 'UPVC', 'PVC', 'SWR', 'GI',
  ];

  String _familyOf(Product p) {
    for (final f in _materialFamilies) {
      if (_matchesQuickCategory(p, f)) return f;
    }
    return p.category.trim().toLowerCase();
  }

  /// "1 inch", "1\"", "1″" and "1" all become "1"; "20 mm" → "20mm".
  static String _normSize(String size) {
    var s = size.toLowerCase().replaceAll('″', '"').replaceAll("''", '"');
    s = s.replaceAll(RegExp(r'\s*(inches|inch)\b'), '"');
    s = s.replaceAll(RegExp(r'\s+'), '');
    if (s.endsWith('"')) s = s.substring(0, s.length - 1);
    return s;
  }

  /// A pipe diameter, not a pack size like "1L" or "10 KG".
  static bool _isDiameterSize(String size) {
    final s = size.toLowerCase();
    return s.contains('"') ||
        s.contains('″') ||
        s.contains('inch') ||
        RegExp(r'\d\s*mm\b').hasMatch(s) ||
        RegExp(r'\d\s*/\s*\d').hasMatch(s);
  }

  /// Parts of a size like "1 x 3/4" (reducers, tees): ["1", "3/4"].
  static List<String> _sizeParts(String size) => _normSize(size)
      .split(RegExp(r'[x×*]'))
      .map((e) => e.replaceAll('"', ''))
      .where((e) => e.isNotEmpty)
      .toList();

  /// The product the strip suggests for: the last cart line's product.
  Product? get _suggestionAnchor {
    for (final key in _cartItemOrder.reversed) {
      final id = _lineProductId[key];
      if (id == null) continue;
      return _findProductById(id);
    }
    return null;
  }

  /// Same material and same size as [anchor] (e.g. PVC 1" pipe → PVC 1"
  /// elbow, tee, socket, and 1" x 3/4" reducers), best sellers first.
  List<Product> _sameSizeMatches(Product anchor) {
    if (anchor.size.trim().isEmpty || !_isDiameterSize(anchor.size)) {
      return const [];
    }
    final family = _familyOf(anchor);
    final size = _normSize(anchor.size).replaceAll('"', '');
    final exact = <Product>[];
    final partial = <Product>[];
    for (final p in _allProducts) {
      if (p.id == anchor.id || _familyOf(p) != family) continue;
      final ps = _normSize(p.size).replaceAll('"', '');
      if (ps == size) {
        exact.add(p);
      } else if (_sizeParts(p.size).length > 1 &&
          _sizeParts(p.size).contains(size)) {
        partial.add(p);
      }
    }
    int bySold(Product a, Product b) => b.totalSold.compareTo(a.totalSold);
    exact.sort(bySold);
    partial.sort(bySold);
    return [...exact, ...partial];
  }

  static String _nameKey(String name) => name.trim().toLowerCase();

  static String _groupKey(Product p) =>
      '${p.category.trim().toLowerCase()}|'
      '${(p.subcategory ?? '').trim().toLowerCase()}';

  /// Which product names share bills in past sales — by name, so every size
  /// and shade of an item counts together ("tarpin" with "Synthetic Black"),
  /// and by group (category + subcategory) for items with little history.
  _CompanionIndex get _companions {
    final cached = _companionIndex;
    if (cached != null) return cached;
    final byId = {for (final p in _allProducts) p.id: p};
    final index = _CompanionIndex();
    for (final sale in _pastSales) {
      final names = <String>{};
      final groups = <String>{};
      for (final item in sale.items) {
        if (item.productId.startsWith('custom_')) continue;
        final product = byId[item.productId];
        if (product == null) continue;
        names.add(_nameKey(product.name));
        groups.add(_groupKey(product));
      }
      if (names.isEmpty) continue;
      index.bills++;
      for (final n in names) {
        index.nameBills[n] = (index.nameBills[n] ?? 0) + 1;
        final co = index.nameCo.putIfAbsent(n, () => {});
        for (final other in names) {
          if (other != n) co[other] = (co[other] ?? 0) + 1;
        }
      }
      for (final g in groups) {
        index.groupBills[g] = (index.groupBills[g] ?? 0) + 1;
        final co = index.groupCo.putIfAbsent(g, () => {});
        for (final other in names) {
          co[other] = (co[other] ?? 0) + 1;
        }
      }
    }
    // Only cache once there is history to learn from.
    if (_pastSales.isNotEmpty && _allProducts.isNotEmpty) {
      _companionIndex = index;
    }
    return index;
  }

  /// Same words except the last ("synthetic black" / "synthetic brown").
  static bool _isOtherShade(String a, String b) {
    final wa = a.split(RegExp(r'\s+'));
    final wb = b.split(RegExp(r'\s+'));
    if (wa.length < 2 || wa.length != wb.length) return false;
    for (var i = 0; i < wa.length - 1; i++) {
      if (wa[i] != wb[i]) return false;
    }
    return true;
  }

  /// Items really bought with [anchor] in past sales: on at least 2 of its
  /// bills, on 15%+ of them, and at least 1.5× as often as on bills in
  /// general (so items on every bill, like nails, don't crowd in). Each
  /// comes in the anchor's size when there is one, else its best seller.
  List<Product> _boughtWith(Product anchor, Set<String> exclude) {
    final index = _companions;
    if (index.bills == 0) return const [];
    final anchorName = _nameKey(anchor.name);
    var n = index.nameBills[anchorName] ?? 0;
    var co = index.nameCo[anchorName] ?? const <String, int>{};
    if (n < 3) {
      // Little history for this item: learn from its group instead.
      final group = _groupKey(anchor);
      n = index.groupBills[group] ?? 0;
      co = index.groupCo[group] ?? const <String, int>{};
    }
    if (n < 3) return const [];

    final scored = <(String, double)>[];
    co.forEach((name, k) {
      if (name == anchorName || k < 2) return;
      final pct = k / n;
      final share = (index.nameBills[name] ?? 0) / index.bills;
      if (pct < 0.15 || (share > 0 && pct / share < 1.5)) return;
      scored.add((name, pct));
    });
    scored.sort((a, b) => b.$2.compareTo(a.$2));

    final anchorSize = _normSize(anchor.size).replaceAll('"', '');
    final anchorIsPipeSize = _isDiameterSize(anchor.size);
    final result = <Product>[];
    for (final (name, _) in scored) {
      // Another shade of the same item ("Synthetic Black" → "Synthetic
      // Brown") isn't something that goes with it.
      if (_isOtherShade(anchorName, name)) continue;
      final variants = _allProducts
          .where((p) => _nameKey(p.name) == name && !exclude.contains(p.id))
          .toList();
      if (variants.isEmpty) continue;
      Product? pick;
      if (anchorSize.isNotEmpty) {
        for (final v in variants) {
          if (_normSize(v.size).replaceAll('"', '') == anchorSize) {
            pick = v;
            break;
          }
        }
      }
      // A 2" pipe needs 2" fittings: a fitting that only comes in other
      // pipe sizes is left out rather than offered in the wrong size.
      if (pick == null &&
          anchorIsPipeSize &&
          variants.any((v) => _isDiameterSize(v.size))) {
        continue;
      }
      pick ??= variants.reduce((a, b) => b.totalSold > a.totalSold ? b : a);
      result.add(pick);
      if (result.length >= 8) break;
    }
    return result;
  }

  /// (same-size fittings, often bought together), both leaving out what is
  /// already in the cart.
  (List<Product>, List<Product>) _suggestionsFor(Product anchor) {
    final inCart = _lineProductId.values.toSet();
    final sameSize = _sameSizeMatches(anchor)
        .where((p) => !inCart.contains(p.id))
        .take(14)
        .toList();
    final boughtWith = _boughtWith(
        anchor, {...inCart, ...sameSize.map((p) => p.id)});
    return (sameSize, boughtWith);
  }

  bool get _showGoesWith {
    final anchor = _suggestionAnchor;
    if (anchor == null || _hiddenSuggestionsFor == anchor.id) return false;
    final (same, bought) = _suggestionsFor(anchor);
    return same.isNotEmpty || bought.isNotEmpty;
  }

  Widget _buildGoesWithRow() {
    final anchor = _suggestionAnchor!;
    final (same, bought) = _suggestionsFor(anchor);
    Widget chip(Product p, {required bool sameSize}) {
      return GestureDetector(
        onLongPress: () => _showProductMenu(p),
        onSecondaryTap: () => _showProductMenu(p),
        child: ActionChip(
          avatar: Icon(
            sameSize ? Icons.straighten : Icons.people_alt_outlined,
            size: 15,
            color: sameSize ? AppColors.blue : const Color(0xFF7C4DFF),
          ),
          label: Text.rich(TextSpan(children: [
            TextSpan(text: p.name),
            if (p.size.trim().isNotEmpty)
              TextSpan(
                text: '  ${p.size}',
                style: const TextStyle(
                    fontWeight: FontWeight.w700, color: AppColors.blue),
              ),
          ])),
          labelStyle: const TextStyle(fontSize: 12, color: AppColors.text),
          backgroundColor: sameSize
              ? AppColors.blueTint
              : const Color(0xFF7C4DFF).withValues(alpha: 0.08),
          side: BorderSide.none,
          visualDensity: VisualDensity.compact,
          tooltip: 'Tap: add 1 · Long-press: quantity & price',
          onPressed: () => _quickAdd(p),
        ),
      );
    }

    return Row(
      children: [
        Tooltip(
          message: 'Suggestions for ${anchor.name} ${anchor.size}',
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.navy.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('GOES WITH',
                    style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textMuted,
                        letterSpacing: 0.5)),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 110),
                  child: Text(
                    '${anchor.name} ${anchor.size}'.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: AppColors.navy),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final p in same) ...[
                  chip(p, sameSize: true),
                  const SizedBox(width: 6),
                ],
                if (same.isNotEmpty && bought.isNotEmpty)
                  const VerticalDivider(width: 14, indent: 8, endIndent: 8),
                for (final p in bought) ...[
                  chip(p, sameSize: false),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: 'Hide suggestions',
          icon: const Icon(Icons.close, size: 16),
          visualDensity: VisualDensity.compact,
          onPressed: () =>
              setState(() => _hiddenSuggestionsFor = anchor.id),
        ),
      ],
    );
  }

  // ---- Regular customers

  Future<void> _loadPastSales() async {
    try {
      final sales = await _salesService.getCachedSales();
      final real = sales.where((s) => !s.isMock).toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      final seen = <String>{};
      final buyers = <_KnownBuyer>[];
      for (final s in real) {
        final name = s.buyerName?.trim() ?? '';
        final phone = _last10(s.buyerPhone);
        if (name.isEmpty && phone.isEmpty) continue;
        final key = phone.isNotEmpty ? 'p$phone' : 'n${name.toLowerCase()}';
        if (!seen.add(key)) continue;
        buyers.add(_KnownBuyer(
          name: name,
          phone: s.buyerPhone?.trim() ?? '',
          address: s.buyerAddress?.trim() ?? '',
          lastDate: s.createdAt,
        ));
      }
      if (!mounted) return;
      setState(() {
        _pastSales = real;
        _knownBuyers = buyers;
        _companionIndex = null;
      });
    } catch (_) {
      // Suggestions are a nicety; the sale works without them.
    }
  }

  /// The last 10 digits of a phone number (Indian mobile), or ''.
  static String _last10(String? phone) {
    final d = (phone ?? '').replaceAll(RegExp(r'\D'), '');
    return d.length >= 10 ? d.substring(d.length - 10) : '';
  }

  /// Past bills (newest first) of the buyer on this bill — matched by
  /// phone, else by exact name, else by ledger party.
  List<Sale> _buyerHistory() {
    final phone = _last10(_buyerPhoneController.text);
    if (phone.isNotEmpty) {
      return _pastSales.where((s) => _last10(s.buyerPhone) == phone).toList();
    }
    final name = _buyerNameController.text.trim().toLowerCase();
    if (name.length >= 3) {
      return _pastSales
          .where((s) => (s.buyerName ?? '').trim().toLowerCase() == name)
          .toList();
    }
    final party = _party;
    if (party != null) {
      return _pastSales.where((s) => s.partyId == party.id).toList();
    }
    return const [];
  }

  /// Who [_buyerHistory] is about, for "Last sold to …".
  String get _buyerDisplayName {
    final name = _buyerNameController.text.trim();
    if (name.isNotEmpty) return name;
    return _party?.name ?? 'this customer';
  }

  /// What this buyer last paid for [productId]: the line's rate before any
  /// bill discount, without a tint charge. Null if they never bought it.
  ({double price, DateTime date, bool perFoot})? _lastBuyerPriceFor(
      String productId) {
    for (final sale in _buyerHistory()) {
      for (final item in sale.items) {
        if (item.productId != productId) continue;
        return (
          price: (item.originalPrice ?? item.salePrice) - (item.tintPrice ?? 0),
          date: item.effectiveDate(sale),
          perFoot: item.isPerFoot,
        );
      }
    }
    return null;
  }

  void _selectKnownBuyer(_KnownBuyer b) {
    _buyerNameController.text = b.name;
    _buyerPhoneController.text = b.phone;
    if (b.address.isNotEmpty) _buyerAddressController.text = b.address;
    setState(() {});
  }

  List<_KnownBuyer> _buyerOptions(String text, {required bool byPhone}) {
    final q = text.trim().toLowerCase();
    if (byPhone) {
      final d = q.replaceAll(RegExp(r'\D'), '');
      if (d.length < 3) return const [];
      return _knownBuyers
          .where((b) => b.phone.replaceAll(RegExp(r'\D'), '').contains(d))
          .take(6)
          .toList();
    }
    if (q.length < 2) return const [];
    return _knownBuyers
        .where((b) => b.name.toLowerCase().contains(q))
        .take(6)
        .toList();
  }

  Widget _buyerOptionsView(BuildContext context,
      AutocompleteOnSelected<_KnownBuyer> onSelected,
      Iterable<_KnownBuyer> options) {
    return Align(
      alignment: Alignment.topLeft,
      child: Material(
        elevation: 4,
        borderRadius: BorderRadius.circular(8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260, maxWidth: 360),
          child: ListView(
            padding: EdgeInsets.zero,
            shrinkWrap: true,
            children: [
              for (final b in options)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.person_outline, size: 20),
                  title: Text(b.name.isEmpty ? b.phone : b.name),
                  subtitle: Text([
                    if (b.name.isNotEmpty && b.phone.isNotEmpty) b.phone,
                    'last bill ${DateFormat('d MMM yyyy').format(b.lastDate)}',
                  ].join(' · ')),
                  onTap: () => onSelected(b),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBuyerField({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String label,
    required bool byPhone,
  }) {
    return RawAutocomplete<_KnownBuyer>(
      textEditingController: controller,
      focusNode: focusNode,
      displayStringForOption: (b) => byPhone ? b.phone : b.name,
      optionsBuilder: (value) => _buyerOptions(value.text, byPhone: byPhone),
      onSelected: _selectKnownBuyer,
      optionsViewBuilder: _buyerOptionsView,
      fieldViewBuilder: (context, ctrl, node, onSubmit) => TextField(
        controller: ctrl,
        focusNode: node,
        keyboardType: byPhone ? TextInputType.phone : TextInputType.name,
        textCapitalization:
            byPhone ? TextCapitalization.none : TextCapitalization.words,
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          suffixIcon: _knownBuyers.isEmpty
              ? null
              : const Icon(Icons.manage_search, size: 18),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }

  /// This buyer's last bill, with "Add same items".
  Widget _buildBuyerHistoryCard({VoidCallback? afterChange}) {
    return ListenableBuilder(
      listenable: Listenable.merge(
          [_buyerNameController, _buyerPhoneController]),
      builder: (context, _) {
        final history = _buyerHistory();
        if (history.isEmpty) return const SizedBox.shrink();
        final last = history.first;
        return Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.blueTint,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.history, size: 16, color: AppColors.blue),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Last bill #${last.invoiceNumber} · '
                      '${DateFormat('d MMM yyyy').format(last.createdAt)} · '
                      '₹${last.totalAmount.toStringAsFixed(0)} · '
                      '${last.items.length} item${last.items.length == 1 ? '' : 's'}',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              if (history.length > 1)
                Padding(
                  padding: const EdgeInsets.only(left: 22, top: 2),
                  child: Text(
                    '${history.length} bills in all',
                    style: const TextStyle(
                        fontSize: 11, color: AppColors.textMuted),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(left: 16),
                child: Text(
                  last.items.take(3).map((i) => i.productName).join(', ') +
                      (last.items.length > 3 ? '…' : ''),
                  style: const TextStyle(
                      fontSize: 11, color: AppColors.textMuted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () {
                    _repeatSale(last);
                    afterChange?.call();
                  },
                  icon: const Icon(Icons.replay, size: 16),
                  label: const Text('Add same items'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Adds [sale]'s items to the cart at today's prices (the same shade and
  /// tint units for tinted paint).
  void _repeatSale(Sale sale) {
    var added = 0, missing = 0;
    setState(() {
      for (final item in sale.items) {
        if (item.productId.startsWith('custom_')) {
          final id = '${DateTime.now().microsecondsSinceEpoch}_$added';
          _customItems[id] = CustomItem(
            id: id,
            name: item.productName,
            amount: item.salePrice,
            quantity: item.quantity.round().clamp(1, 1 << 30),
          );
          _customItemOrder.add(id);
          added++;
          continue;
        }
        final product = _findProductById(item.productId);
        if (product == null) {
          missing++;
          continue;
        }
        final tintProduct = findTintProduct(_allProducts);
        double tint = item.tintPrice ?? 0;
        if (tintProduct != null && (item.tintUnits ?? 0) > 0) {
          tint = item.tintUnits! * _listPriceOf(tintProduct);
        }
        _restoreLine({
          'productId': product.id,
          'qty': item.quantity,
          'price': _effectiveListPrice(product, item.isPerFoot) + tint,
          'perFoot': item.isPerFoot,
          if (item.colorCode != null) 'colorCode': item.colorCode,
          if (item.tintPrice != null) 'tintPrice': tint,
          if (item.tintPrice != null && item.tintUnits != null)
            'tintUnits': item.tintUnits,
        });
        added++;
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Added $added item${added == 1 ? '' : 's'} from bill '
          '#${sale.invoiceNumber} at today\'s prices'
          '${missing > 0 ? ' — $missing no longer in your products' : ''}'),
    ));
  }

  // ---- UPI

  /// Opens the shop's UPI QR for the bill total — or, on credit, for what's
  /// being received now, if entered.
  Widget _buildUpiButton({bool compact = false}) {
    void open() {
      final now = double.tryParse(_creditPaidController.text) ?? 0;
      final amount =
          _paymentMethod == 'Credit' && now > 0 ? now : _totalAmount;
      showUpiQrDialog(context, amount);
    }

    if (compact) {
      return IconButton.outlined(
        onPressed: open,
        tooltip: 'UPI QR code',
        icon: const Icon(Icons.qr_code_2),
      );
    }
    return TextButton.icon(
      onPressed: open,
      icon: const Icon(Icons.qr_code_2, size: 18),
      label: const Text('UPI QR'),
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
    );
  }

  // ---- After saving

  /// "Sale completed" with a button to send it on WhatsApp — or, for a
  /// shopkeeper's sale, to share their ledger.
  SnackBar _saleDoneSnackBar(String text, Sale? sale, Party? ledgerParty,
      {Color? color}) {
    final ledgerAction = _shareLedgerAction(ledgerParty);
    final canWhatsApp = sale != null && !sale.isMock;
    final hasPhone = _last10(sale?.buyerPhone).isNotEmpty;
    return SnackBar(
      content: Text(text),
      backgroundColor: color ?? AppColors.green,
      duration: Duration(seconds: hasPhone ? 8 : 5),
      action: ledgerAction ??
          (canWhatsApp
              ? SnackBarAction(
                  label: 'WhatsApp',
                  textColor: Colors.white,
                  onPressed: () => sendBillOnWhatsApp(context, sale),
                )
              : null),
    );
  }

  // ==========================================
  // CART LINE HELPERS
  // ==========================================
  // A fresh, unique key for each cart line so the same product can appear
  // as more than one independent line.
  String _newLineKey(String productId) => '${productId}_L${_lineKeyCounter++}';

  /// Whether [productId] has at least one line in the cart.
  bool _isProductInCart(String productId) =>
      _lineProductId.values.contains(productId);

  /// Total quantity for [productId] summed across every cart line, or 0.
  /// Used for stock guardrails and "already N in cart" context, since a
  /// product's real commitment is the sum of all its lines, not any one.
  /// Stock units the cart needs of [productId] beyond what is in stock
  /// (0 when there is enough). Loose lines count in packs/pipes.
  double _stockShortfall(String productId) {
    final product = _findProductById(productId);
    if (product == null) return 0;
    double units = 0;
    for (final key in _cartItemOrder) {
      if (_lineProductId[key] != productId) continue;
      units += _stockUnitsFor(product, _selectedQuantities[key] ?? 0,
          _perFootItems[key] ?? false);
    }
    final short = roundQty(units - product.stock);
    return short > 0 ? short : 0;
  }

  /// Products in the cart that need more than is in stock — every one at
  /// once, so the stock fix dialog can offer them together. Per-foot pipe
  /// lines are left out (their stock comes off in whole pipes later).
  List<Product> _insufficientProducts() {
    final Map<String, double> qtyByProduct = {};
    for (final line in _cartLines) {
      if (line.isPerFoot) continue;
      qtyByProduct[line.product.id] =
          (qtyByProduct[line.product.id] ?? 0) + line.quantity;
    }
    return [
      for (final entry in qtyByProduct.entries)
        if (roundQty(entry.value) > roundQty(_findProductById(entry.key)!.stock))
          _findProductById(entry.key)!,
    ];
  }

  double _cartQuantityForProduct(String productId) {
    double total = 0;
    for (final key in _cartItemOrder) {
      if (_lineProductId[key] == productId) {
        total += _selectedQuantities[key] ?? 0;
      }
    }
    return total;
  }

  /// The most recently added existing line's price for [productId], if any
  /// — used as a sensible default when adding another line for the same
  /// product (a repeat top-up usually wants the same price).
  double? _lastPriceForProduct(String productId) {
    for (final key in _cartItemOrder.reversed) {
      if (_lineProductId[key] == productId) return _customPrices[key];
    }
    return null;
  }

  /// The per-unit price a new line starts at: the wholesale price on a
  /// wholesale sale, otherwise the retail sale price.
  double _listPriceOf(Product product) =>
      _isWholesale ? product.effectiveWholesalePrice : product.salePrice;

  /// Switches the sale between retail and wholesale pricing, re-pricing
  /// every cart line to the new list price (this replaces any discount or
  /// hand-typed price on those lines).
  void _setWholesale(bool value) {
    setState(() {
      _isWholesale = value;
      _discountPercent = 0;
      final tintProduct = findTintProduct(_allProducts);
      for (final line in _cartLines) {
        // Tint counted in units goes to the new rate too.
        var tint = line.tintPrice ?? 0;
        if (tintProduct != null && (line.tintUnits ?? 0) > 0) {
          tint = line.tintUnits! * _listPriceOf(tintProduct);
          _lineTintPrice[line.lineKey] = tint;
        }
        _customPrices[line.lineKey] =
            _effectiveListPrice(line.product, line.isPerFoot) + tint;
      }
    });
  }

  /// Same idea as [_lastPriceForProduct] but for a tinted bucket's tint
  /// charge (0 when the last line wasn't tinted).
  double _lastTintForProduct(String productId) {
    for (final key in _cartItemOrder.reversed) {
      if (_lineProductId[key] == productId) return _lineTintPrice[key] ?? 0;
    }
    return 0;
  }

  /// Same idea as [_lastTintForProduct] but for the tint units (null when
  /// the last line had none).
  double? _lastTintUnitsForProduct(String productId) {
    for (final key in _cartItemOrder.reversed) {
      if (_lineProductId[key] == productId) return _lineTintUnits[key];
    }
    return null;
  }

  /// Same idea as [_lastPriceForProduct] but for the per-foot toggle.
  bool _lastPerFootForProduct(String productId) {
    for (final key in _cartItemOrder.reversed) {
      if (_lineProductId[key] == productId) return _perFootItems[key] ?? false;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    if (widget.party != null) {
      _party = widget.party;
      _fillBuyerFromParty(widget.party!);
      _isWholesale = true;
      _paymentMethod = 'Credit';
    }
    _loadProducts()
        .then((_) => _applyEstimate())
        .then((_) => _restoreDraftOnStart());
    _draftService.getPinned().then((ids) {
      if (mounted) {
        setState(() {
          _pinnedIds = ids;
          _quickAddCache = null;
        });
      }
    });
    _loadPastSales();
    for (final c in [
      _buyerNameController,
      _buyerPhoneController,
      _buyerAddressController,
      _notesController,
      _creditPaidController,
      _incentiveController,
      _discountController,
    ]) {
      c.addListener(_scheduleDraftSave);
    }
    _loadCategories();
    _loadRecentSearches();
    _searchController.addListener(_filterProducts);
    _cartSearchController.addListener(() {
      setState(() {
        _cartSearchQuery = _cartSearchController.text.toLowerCase();
      });
    });
    initSaleKeyboard();
  }

  /// The estimate being edited, when opened with "Edit" from Estimates.
  Estimate? get _editingEstimate =>
      widget.editEstimate ? widget.fromEstimate : null;

  String get _screenTitle => _editingEstimate != null
      ? 'Edit Estimate ${_editingEstimate!.label}'
      : 'Record Sale';

  /// The saved estimate this sale was started from, to mark converted
  /// once the sale goes through.
  String? _sourceEstimateId;

  /// Fills the cart from [RecordSaleScreen.fromEstimate]: its lines at the
  /// quoted rates (the discount is re-applied as one amount), wholesale
  /// mode, buyer and notes. Lines whose product has since been deleted are
  /// left out, and said so.
  Future<void> _applyEstimate() async {
    final estimate = widget.fromEstimate;
    if (estimate == null || !mounted) return;
    var missing = 0;
    _isWholesale = estimate.isWholesale;
    for (final item in estimate.items) {
      final product = _findProductById(item.productId);
      if (product == null) {
        missing++;
        continue;
      }
      _addToCartWithPrice(
        product,
        item.quantity,
        item.originalPrice ?? item.salePrice,
        isPerFoot: item.isPerFoot,
        colorCode: item.colorCode,
        tintPrice: item.tintPrice,
        tintUnits: item.tintUnits,
      );
      // A line renamed on the estimate keeps its quoted name.
      final quoted = item.productName.trim();
      if (_cartItemOrder.isNotEmpty &&
          quoted.isNotEmpty &&
          quoted != SaleItem.nameWithColorCode(product.name, item.colorCode)) {
        _lineNameOverride[_cartItemOrder.last] = quoted;
      }
    }
    _buyerNameController.text = estimate.buyerName ?? '';
    _buyerPhoneController.text = estimate.buyerPhone ?? '';
    _buyerAddressController.text = estimate.buyerAddress ?? '';
    _notesController.text = estimate.notes ?? '';
    final discount = estimate.discountAmount ?? 0;
    if (discount > 0) {
      _discountController.text = discount.toStringAsFixed(
          discount == discount.roundToDouble() ? 0 : 2);
      _setDiscountAmount(discount);
    }
    setState(() => _sourceEstimateId = estimate.id);

    if (estimate.partyId != null) {
      try {
        final parties = await LedgerService().getParties(PartyType.customer);
        final party =
            parties.where((p) => p.id == estimate.partyId).firstOrNull;
        if (party != null && mounted) setState(() => _party = party);
      } catch (_) {
        // Not linking the ledger isn't worth blocking the sale over.
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('${widget.editEstimate ? 'Editing' : 'Loaded'} estimate ${estimate.label}'
          '${missing > 0 ? ' — $missing item${missing == 1 ? '' : 's'} no longer in your products, left out' : ''}'),
    ));
  }

  /// After a real sale goes through, marks the estimate it came from as
  /// converted.
  void _markEstimateConverted({required bool wasMock}) {
    final id = _sourceEstimateId;
    if (id == null || wasMock) return;
    _sourceEstimateId = null;
    EstimateService().markConverted(id).catchError((_) {});
  }

  // Keyboard control (see SaleKeyboardMixin).
  final FocusNode _discountFocus = FocusNode(debugLabel: 'Sale discount');

  @override
  List<Product> get keyboardProducts =>
      _quickCategory != null ? _quickFilteredProducts() : _filteredProducts;

  @override
  List<String> get keyboardCartLines =>
      [for (final l in _filteredCartLines) l.lineKey];

  @override
  TextEditingController get keyboardSearchController => _searchController;

  @override
  Future<void> openProductFromKeyboard(Product product) =>
      _showQuantityDialog(product);

  @override
  Future<void> editCartLineFromKeyboard(String lineKey) =>
      _showEditLineDialog(lineKey);

  @override
  void removeCartLineFromKeyboard(String lineKey) => _removeFromCart(lineKey);

  void _focusDiscount() {
    if (_selectedQuantities.isEmpty) return;
    _discountFocus.requestFocus();
    _discountController.selection = TextSelection(
        baseOffset: 0, extentOffset: _discountController.text.length);
  }

  void _showShortcutsHelp() => showSaleShortcutsHelp(context, const [
        ...SaleKeyboardMixin.commonHelp,
        ('F3', 'Shopkeeper ledger'),
        ('F4', 'Add a custom item'),
        ('F6', 'Wholesale rates on / off'),
        ('F7', 'Discount'),
        ('F8 / Ctrl+P', 'Preview bill'),
        ('F9 / Ctrl+S', 'Complete sale'),
        ('F1', 'This list'),
      ]);

  Map<ShortcutActivator, VoidCallback> get _screenShortcuts =>
      shortcutBindings({
        ...cartLineBindings,
        [const SingleActivator(LogicalKeyboardKey.f1)]: _showShortcutsHelp,
        [const SingleActivator(LogicalKeyboardKey.f3)]: () => _pickParty(),
        [const SingleActivator(LogicalKeyboardKey.f4)]: _showAddCustomItemDialog,
        [const SingleActivator(LogicalKeyboardKey.f6)]: () =>
            _setWholesale(!_isWholesale),
        [const SingleActivator(LogicalKeyboardKey.f7)]: _focusDiscount,
        [
          const SingleActivator(LogicalKeyboardKey.f8),
          ...ctrlOrCmd(LogicalKeyboardKey.keyP),
        ]: _showPreviewChoice,
        [
          const SingleActivator(LogicalKeyboardKey.f9),
          ...ctrlOrCmd(LogicalKeyboardKey.keyS),
        ]: () {
          if (!_isSaving) _completeSale();
        },
      });

  Future<void> _loadRecentSearches() async {
    final searches = await _settingsService.getRecentSearches();
    if (!mounted) return;
    setState(() => _recentSearches = searches);
  }

  void _commitSearch(String term) {
    final value = term.trim();
    if (value.isEmpty) return;
    _settingsService.addRecentSearch(value);
    setState(() {
      _recentSearches.removeWhere((s) => s.toLowerCase() == value.toLowerCase());
      _recentSearches.insert(0, value);
      if (_recentSearches.length > 8) {
        _recentSearches = _recentSearches.take(8).toList();
      }
    });
  }

  void _applyRecentSearch(String term) {
    _searchController.text = term;
    _searchController.selection = TextSelection.fromPosition(
      TextPosition(offset: _searchController.text.length),
    );
    _filterProducts();
  }

  void _removeRecentSearch(String term) {
    _settingsService.removeRecentSearch(term);
    setState(() {
      _recentSearches.removeWhere((s) => s.toLowerCase() == term.toLowerCase());
    });
  }

  Future<void> _loadProducts() async {
    setState(() => _isLoading = true);
    try {
      _allProducts = await _firebaseService.getCachedProducts();
      _quickAddCache = null;
      _filterProducts();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error loading products: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  /// Lets a product missing from the catalog be added without losing the
  /// sale in progress — opens the normal Add Product form on top of this
  /// screen (so the cart underneath is untouched), then refreshes the
  /// catalog and immediately opens the quantity dialog for the product just
  /// created, so it can be added to the cart in one motion instead of
  /// having to find it again afterward.
  Future<void> _navigateToAddProduct() async {
    final result = await Navigator.push<Product>(
      context,
      MaterialPageRoute(
        builder: (_) => kIsWeb ? AddProductWebScreen() : AddProductScreen(),
      ),
    );
    if (result == null || !mounted) return;

    // FirebaseService.addProduct already updates its own cache optimistically,
    // so this picks the new product up without a Firestore round-trip.
    await _loadProducts();
    if (!mounted) return;
    await _showQuantityDialog(result);
  }

  Future<void> _loadCategories() async {
    setState(() => _isLoadingCategories = true);
    try {
      final categories = await _firebaseService.getCategories();
      final subcategories = await _firebaseService.getAllSubcategories();
      setState(() {
        _categories = categories;
        _allSubcategories = subcategories;
        _isLoadingCategories = false;
      });
    } catch (e) {
      setState(() => _isLoadingCategories = false);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error loading categories: $e')),
        );
      }
    }
  }

  void _filterProducts() {
    setState(() {
      final query = _searchController.text.toLowerCase();
      if (query != _searchQuery) resetHighlight();
      _searchQuery = query;
      var filtered = _allProducts;

      // Filter by category
      if (_selectedCategory != null) {
        filtered = filtered
            .where((p) => p.category.toLowerCase() == _selectedCategory!.toLowerCase())
            .toList();
      }

      // Filter by subcategory
      if (_selectedSubcategory != null) {
        filtered = filtered
            .where((p) => p.subcategory == _selectedSubcategory)
            .toList();
      }

      // Filter by size (multi-select, matches any selected size)
      if (_selectedSizes.isNotEmpty) {
        filtered = filtered.where((p) => _selectedSizes.contains(p.size)).toList();
      }

      // Filter by stock
      if (_inStockOnly) {
        filtered = filtered.where((p) => p.stock > 0).toList();
      }
      if (_lowStockOnly) {
        filtered = filtered.where((p) => p.stock > 0 && p.stock < 5).toList();
      }

      // Filter by search query
      if (_searchQuery.isNotEmpty) {
        filtered = searchProducts(filtered.toList(), _searchQuery);
      }

      // Sort products
      _filteredProducts = _sortProducts(filtered);
    });
  }

  List<Product> _sortProducts(List<Product> products) {
    final sortedList = List<Product>.from(products);

    switch (_currentSortOption) {
      case ProductSortOption.newest:
        sortedList.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        break;
      case ProductSortOption.lowStock:
        sortedList.sort((a, b) {
          final stockCompare = a.stock.compareTo(b.stock);
          if (stockCompare != 0) return stockCompare;
          return b.createdAt.compareTo(a.createdAt);
        });
        break;
      case ProductSortOption.highSelling:
        sortedList.sort((a, b) {
          final soldCompare = b.totalSold.compareTo(a.totalSold);
          if (soldCompare != 0) return soldCompare;
          final countCompare = b.saleCount.compareTo(a.saleCount);
          if (countCompare != 0) return countCompare;
          return b.salesFrequency.compareTo(a.salesFrequency);
        });
        break;
    }

    if (_searchQuery.isEmpty) return sortedList;
    // Searching: strong matches (the exact size typed, then a word in the
    // name) come first, and within each the order above — most sold, by
    // default — rather than fine match scores deciding everything.
    final q = ProductSearchQuery(_searchQuery);
    final scored = <(int, int, Product)>[];
    for (var i = 0; i < sortedList.length; i++) {
      final p = sortedList[i];
      final score = q.score(p.name, p.size,
          category: p.category, subcategory: p.subcategory);
      final inRack = matchesRack(p, _searchQuery);
      if (score == null && !inRack) continue;
      // Typing a rack ("A3") lists what is in it first.
      final tier = inRack
          ? 3
          : score! >= 100
              ? 2
              : (score >= 10 ? 1 : 0);
      scored.add((tier, i, p));
    }
    scored.sort((a, b) => a.$1 != b.$1 ? b.$1.compareTo(a.$1) : a.$2.compareTo(b.$2));
    return [for (final e in scored) e.$3];
  }

  String _getSortOptionLabel(ProductSortOption option) {
    switch (option) {
      case ProductSortOption.newest:
        return 'Newest First';
      case ProductSortOption.lowStock:
        return 'Low Stock';
      case ProductSortOption.highSelling:
        return 'Best Sellers';
    }
  }

  IconData _getSortOptionIcon(ProductSortOption option) {
    switch (option) {
      case ProductSortOption.newest:
        return Icons.schedule;
      case ProductSortOption.lowStock:
        return Icons.trending_down;
      case ProductSortOption.highSelling:
        return Icons.trending_up;
    }
  }

  Color _getCategoryColor(String category) => AppColors.category(category);


  // Feet per pipe, or kg per KG pack — see Product.looseUnitsPerUnit.
  double? _feetPerPipeFor(Product product) => product.looseUnitsPerUnit;

  // Whole stock units (pipes) a cart line should deduct: the feet requested
  // divided by feet-per-pipe, rounded up, for per-foot lines; the plain
  // quantity otherwise. Stock is allowed to go negative for per-foot sales —
  // cut-pipe remainders aren't tracked, so this never blocks the sale.
  double _stockUnitsFor(Product product, double quantity, bool isPerFoot) {
    if (!isPerFoot) return quantity;
    final feet = product.looseUnitsPerUnit;
    if (feet == null || feet <= 0) return quantity;
    // A KG pack sold loose takes its fraction of a pack off stock.
    if (product.feetPerPipe == null) return roundQty(quantity / feet);
    return (quantity / feet).ceilToDouble();
  }

  // Distinct sizes present given a category+subcategory scope, used to
  // populate the Filters sheet's size chips.
  List<String> _availableSizesFor({String? category, String? subcategory}) {
    Iterable<Product> base = _allProducts;
    if (category != null) {
      base = base.where(
          (p) => p.category.toLowerCase() == category.toLowerCase());
    }
    if (subcategory != null) {
      base = base.where((p) => p.subcategory == subcategory);
    }
    final sizes = base
        .map((p) => p.size)
        .where((s) => s.trim().isNotEmpty)
        .toSet()
        .toList();
    sizes.sort();
    return sizes;
  }

  List<String> _availableSizes() => _availableSizesFor(
        category: _selectedCategory,
        subcategory: _selectedSubcategory,
      );

  // Real product data is inconsistent about where a pipe type lives — some
  // products have it as the category directly (category "PPR"), others as
  // a subcategory under "Sanitary" (category "Sanitary", subcategory "PPR")
  // — so the quick rail matches either shape rather than assuming one.
  bool _matchesQuickCategory(Product p, String target) {
    final category = p.category.toLowerCase();
    final t = target.toLowerCase();
    if (category == t) return true;
    return category == 'sanitary' && (p.subcategory?.toLowerCase() == t);
  }

  bool _isNippleProduct(Product p) =>
      (p.subcategory ?? '').toLowerCase().contains('nipple') ||
      p.name.toLowerCase().contains('nipple');

  // Only meaningful when browsing GI: splits pipe from nipple so the two
  // don't get mixed in the same size grid despite sharing diameter sizes.
  bool _matchesQuickGiType(Product p) {
    if (_quickCategory != 'GI') return true;
    return _isNippleProduct(p) == (_quickGiType == 'Nipple');
  }

  List<String> _quickAvailableSizes() {
    if (_quickCategory == null) return [];
    final sizes = _allProducts
        .where((p) =>
            _matchesQuickCategory(p, _quickCategory!) && _matchesQuickGiType(p))
        .map((p) => p.size)
        .where((s) => s.trim().isNotEmpty)
        .toSet()
        .toList();
    sizes.sort();
    return sizes;
  }

  // With a size picked, shows that size's items; typing a search narrows
  // (or, with no size picked yet, searches the whole category directly).
  List<Product> _quickFilteredProducts() {
    if (_quickCategory == null) return [];
    if (_quickSize == null && _searchQuery.isEmpty) return [];

    var products = _allProducts.where((p) =>
        _matchesQuickCategory(p, _quickCategory!) && _matchesQuickGiType(p));

    if (_quickSize != null) {
      products = products.where((p) => p.size == _quickSize);
    }

    if (_searchQuery.isNotEmpty) {
      products = searchProducts(products.toList(), _searchQuery);
    }

    return products.toList();
  }

  // Tapping the active category again exits quick mode. Switching category
  // drops the previously-selected size — sizes are scoped per category.
  void _setQuickCategory(String category) {
    setState(() {
      if (_quickCategory == category) {
        _quickCategory = null;
        _quickGiType = null;
      } else {
        _quickCategory = category;
        _quickGiType = category == 'GI' ? 'Fitting' : null;
      }
      _quickSize = null;
    });
  }

  void _setQuickGiType(String type) {
    setState(() {
      _quickGiType = type;
      _quickSize = null;
    });
  }

  void _setQuickSize(String? size) {
    setState(() => _quickSize = size);
  }

  // Changing category can make previously-selected sizes unavailable (and
  // invisible in the chip row), so drop any that no longer apply. Subcategory
  // is scoped to a category, so it's reset too.
  void _setCategory(String? category) {
    setState(() {
      _selectedCategory = category;
      _selectedSubcategory = null;
      final available = _availableSizes().toSet();
      _selectedSizes = _selectedSizes.intersection(available);
      _filterProducts();
    });
  }

  void _toggleSize(String size) {
    setState(() {
      if (!_selectedSizes.remove(size)) {
        _selectedSizes.add(size);
      }
      _filterProducts();
    });
  }

  // Applies a full filter selection from the Filters sheet in one shot
  // (the sheet manages its own local copy while open, then reports the
  // complete new state here on every change).
  void _applyFilters({
    required String? category,
    required String? subcategory,
    required Set<String> sizes,
    required bool inStockOnly,
    required bool lowStockOnly,
  }) {
    setState(() {
      _selectedCategory = category;
      _selectedSubcategory = subcategory;
      _selectedSizes = sizes;
      _inStockOnly = inStockOnly;
      _lowStockOnly = lowStockOnly;
      _filterProducts();
    });
  }

  int get _activeFilterCount {
    return (_selectedCategory != null ? 1 : 0) +
        (_selectedSubcategory != null ? 1 : 0) +
        _selectedSizes.length +
        (_inStockOnly ? 1 : 0) +
        (_lowStockOnly ? 1 : 0);
  }

  void _showFiltersSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => _FiltersSheet(
        categories: _categories,
        allSubcategories: _allSubcategories,
        getCategoryColor: _getCategoryColor,
        initialCategory: _selectedCategory,
        initialSubcategory: _selectedSubcategory,
        initialSizes: _selectedSizes,
        initialInStockOnly: _inStockOnly,
        initialLowStockOnly: _lowStockOnly,
        getAvailableSizes: (category, subcategory) =>
            _availableSizesFor(category: category, subcategory: subcategory),
        onApply: _applyFilters,
      ),
    );
  }

  /// Tapping a product in the browse grid always adds a fresh cart line —
  /// even if the product already has lines in the cart (a customer coming
  /// back later the same day for more should show up as its own line, not
  /// silently merge into a bigger combined quantity on the earlier one).
  Future<void> _showQuantityDialog(Product product) =>
      _showAddOrEditLineDialog(product);

  /// Editing/removing one specific existing cart line, opened from the cart
  /// panel itself rather than the browse grid.
  Future<void> _showEditLineDialog(String lineKey) {
    final productId = _lineProductId[lineKey];
    final product = productId != null ? _findProductById(productId) : null;
    if (product == null) {
      // The line's product can't be resolved (deleted from the catalog) —
      // nothing sensible to edit, so just drop the orphaned line.
      _removeFromCart(lineKey, undoable: false);
      return Future.value();
    }
    return _showAddOrEditLineDialog(product, editingLineKey: lineKey);
  }

  Future<void> _showAddOrEditLineDialog(
    Product product, {
    String? editingLineKey,
  }) async {
    final double? feetPerPipe = _feetPerPipeFor(product);
    // Loose sales count feet for pipes, kg for KG packs.
    final String looseUnit = product.looseUnit;
    final bool looseKg = looseUnit == 'kg';
    final bool isEditingExisting = editingLineKey != null;

    // Quantity already committed to *other* lines of this same product —
    // excluded from stock guardrails' own line when editing, since that
    // quantity is being replaced, not added on top of.
    final double alreadyElsewhere = roundQty(_cartQuantityForProduct(product.id) -
        (isEditingExisting ? (_selectedQuantities[editingLineKey] ?? 0) : 0));
    // KG items can be sold in fractions (e.g. 4.6 kg).
    final bool byWeight = product.isSoldByWeight;
    final String unitSuffix =
        product.qtyUnit != null ? ' ${product.qtyUnit}' : '';

    double currentQuantity =
        isEditingExisting ? _selectedQuantities[editingLineKey]! : 1;
    if (!mounted) return;
    bool sellPerFoot = isEditingExisting
        ? (_perFootItems[editingLineKey] ?? false)
        : _lastPerFootForProduct(product.id);
    double currentPrice = isEditingExisting
        ? _customPrices[editingLineKey]!
        : (_lastPriceForProduct(product.id) ??
            (sellPerFoot && feetPerPipe != null
                ? _listPriceOf(product) / feetPerPipe
                : _listPriceOf(product)));

    // A tinted emulsion bucket's price field holds just the bucket's price;
    // the tint charge has its own field and is added on top.
    final bool tintable = product.isTintable;
    // What this customer paid for it last time (see _lastBuyerPriceFor).
    final lastBuyerPrice = _lastBuyerPriceFor(product.id);
    final double initialTint = isEditingExisting
        ? (_lineTintPrice[editingLineKey] ?? 0)
        : _lastTintForProduct(product.id);
    currentPrice -= initialTint;

    final TextEditingController qtyController = TextEditingController(
      text: formatQty(currentQuantity),
    );
    final TextEditingController priceController = TextEditingController(
      text: currentPrice.toStringAsFixed(2),
    );
    final TextEditingController colorCodeController = TextEditingController(
      text: isEditingExisting ? (_lineColorCode[editingLineKey] ?? '') : '',
    );
    final TextEditingController tintController = TextEditingController(
      text: initialTint > 0 ? initialTint.toStringAsFixed(2) : '',
    );

    final double? initialTintUnits = isEditingExisting
        ? _lineTintUnits[editingLineKey]
        : _lastTintUnitsForProduct(product.id);
    final TextEditingController tintUnitsController = TextEditingController(
      text: initialTintUnits != null ? formatQty(initialTintUnits) : '',
    );
    // Tint is charged at the Tint product's rate (wholesale on a wholesale
    // sale) and costs its purchase price per unit.
    final Product? tintProduct = findTintProduct(_allProducts);
    final TextEditingController nameController = TextEditingController(
      text: isEditingExisting
          ? (_lineNameOverride[editingLineKey] ?? product.name)
          : product.name,
    );

    // Keyboard: quantity starts focused and selected so typing replaces

    // it, ↑/↓ step it, Tab goes on to price, Enter adds from any field.

    void Function(int delta)? stepQty; // set once the dialog has built

    final FocusNode qtyFocusNode = FocusNode(

      onKeyEvent: (node, event) {

        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {

          return KeyEventResult.ignored;

        }

        final key = event.logicalKey;

        if (key != LogicalKeyboardKey.arrowUp &&

            key != LogicalKeyboardKey.arrowDown) {

          return KeyEventResult.ignored;

        }

        stepQty?.call(key == LogicalKeyboardKey.arrowUp ? 1 : -1);

        return KeyEventResult.handled;

      },

    );

    qtyController.selection =

        TextSelection(baseOffset: 0, extentOffset: qtyController.text.length);

    final FocusNode priceFocusNode = FocusNode();

    priceFocusNode.addListener(() {

      if (priceFocusNode.hasFocus) {

        priceController.selection = TextSelection(

            baseOffset: 0, extentOffset: priceController.text.length);

      }

    });

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            // Stock left for *this* line to use, after what other lines of
            // the same product have already committed.
            final double remainingStock = roundQty(
                (product.stock - alreadyElsewhere).clamp(0, double.infinity));

            stepQty = (delta) {

              final current = parseQty(qtyController.text) ?? 0;

              final next = current + delta;

              if (delta < 0 && current <= 1) return;


              qtyController.text = formatQty(next);

              qtyController.selection = TextSelection(

                  baseOffset: 0, extentOffset: qtyController.text.length);

            };


            Future<void> submit() async {
              final double? qty = byWeight
                  ? parseQty(qtyController.text)
                  : int.tryParse(qtyController.text)?.toDouble();
              if (qty == null || qty <= 0) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Please enter a valid quantity'),
                    duration: Duration(seconds: 1),
                  ),
                );
                return;
              }
              // Going past the stock is allowed here — an estimate can
              // quote more than is in stock. A real sale checks (and offers
              // the stock fix) when it is saved.

              double? price = double.tryParse(priceController.text);
              if (price == null || price <= 0) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Please enter a valid price'),
                    duration: Duration(seconds: 1),
                  ),
                );
                return;
              }

              double tint = 0;
              if (tintable && tintController.text.trim().isNotEmpty) {
                final parsed = double.tryParse(tintController.text);
                if (parsed == null || parsed < 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Please enter a valid tint price'),
                      duration: Duration(seconds: 1),
                    ),
                  );
                  return;
                }
                tint = parsed;
              }
              final tintUnits = tintable ? parseQty(tintUnitsController.text) : null;
              final colorCode = colorCodeController.text.trim().toUpperCase();

              Navigator.of(context).pop({
                'quantity': qty,
                'price': price + tint,
                'isPerFoot': sellPerFoot,
                'name': nameController.text.trim(),
                'colorCode': colorCode.isEmpty ? null : colorCode,
                'tintPrice': tint > 0 ? tint : null,
                'tintUnits': tintUnits != null && tintUnits > 0 ? tintUnits : null,
              });
            }

            return CallbackShortcuts(
              // Esc cancels (the dialog isn't barrier-dismissible, so it
              // wouldn't otherwise).
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () =>
                    Navigator.of(context).pop(null),
              },
              child: AlertDialog(
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isEditingExisting
                        ? 'Edit Item'
                        : (alreadyElsewhere > 0 ? 'Add More' : 'Add to Cart'),
                    style: const TextStyle(fontSize: 18),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    product.name,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    product.size,
                    style: TextStyle(
                      fontSize: 14,
                      color: AppColors.textMuted,
                      fontWeight: FontWeight.normal,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      BuyListButton(product: product),
                      StoreStockButton(product: product),
                    ],
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Stock info
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: product.stock < 5
                            ? AppColors.stockLow.withValues(alpha: 0.1)
                            : AppColors.green.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: product.stock < 5
                              ? AppColors.stockLow
                              : AppColors.green,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            size: 16,
                            color: product.stock < 5 ? AppColors.stockLow : AppColors.green,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Available Stock: ${formatQty(product.stock)}$unitSuffix',
                                  style: TextStyle(
                                    color: product.stock < 5
                                        ? const Color(0xFFD97706)
                                        : AppColors.green,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                if ((product.rack ?? '').isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: RackTag('Rack ${product.rack!}',
                                        fontSize: 12),
                                  ),
                                if (alreadyElsewhere > 0)
                                  Text(
                                    'Already ${formatQty(alreadyElsewhere)}$unitSuffix in cart from earlier',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: AppColors.textMuted,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),

                    // Custom display name — lets this line be relabeled for
                    // a customer-facing document without renaming the real
                    // product. Only takes effect on an Estimate printout;
                    // a Bill/Invoice and the product catalog are unaffected.
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameController,
                      decoration: const InputDecoration(
                        labelText: 'Item name',
                        helperText:
                            'Only affects this line on an Estimate — the '
                            'saved product name and any real Bill/Invoice '
                            'are unchanged.',
                        helperMaxLines: 2,
                        border: OutlineInputBorder(),
                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),

                    // Sell-per-foot toggle (pipe categories only)
                    if (feetPerPipe != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: sellPerFoot ? Colors.indigo.shade50 : AppColors.page,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: sellPerFoot ? Colors.indigo.shade200 : AppColors.border,
                          ),
                        ),
                        child: SwitchListTile(
                          value: sellPerFoot,
                          onChanged: (value) {
                            setDialogState(() {
                              sellPerFoot = value;
                              priceController.text = (value
                                      ? _listPriceOf(product) / feetPerPipe
                                      : _listPriceOf(product))
                                  .toStringAsFixed(2);
                            });
                          },
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            looseKg ? 'Sell Loose (per kg)' : 'Sell per Foot',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            looseKg
                                ? 'Price per kg = pack price ÷ ${formatQty(feetPerPipe)} — stock goes down by kg ÷ ${formatQty(feetPerPipe)} packs'
                                : 'Each pipe is ${formatQty(feetPerPipe)} ft — stock goes down by whole pipes',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ),
                    ],

                    const SizedBox(height: 16),

                    Text(
                      sellPerFoot
                          ? (looseKg ? 'Kg — decimals allowed' : 'Feet')
                          : byWeight
                              ? 'Quantity${product.qtyUnit != null ? ' (kg)' : ''} — decimals allowed'
                              : 'Quantity',
                      style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                    ),
                    const SizedBox(height: 4),

                    // Quantity input with buttons
                    Row(
                      children: [
                        // Decrease button
                        ExcludeFocus(child: IconButton(
                          onPressed: () {
                            final currentVal = parseQty(qtyController.text) ?? 1;
                            if (currentVal > 1) {
                              qtyController.text = formatQty(currentVal - 1);
                              qtyController.selection = TextSelection.fromPosition(
                                TextPosition(offset: qtyController.text.length),
                              );
                            }
                          },
                          icon: const Icon(Icons.remove_circle_outline),
                          iconSize: 32,
                          color: AppColors.blue,
                        )),

                        // Quantity input field
                        Expanded(
                          child: TextField(
                            controller: qtyController,
                            focusNode: qtyFocusNode,
                            autofocus: true,
                            textAlign: TextAlign.center,
                            keyboardType: qtyKeyboard(byWeight),
                            style: const TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.bold,
                            ),
                            decoration: InputDecoration(
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 12,
                              ),
                              hintText: sellPerFoot ? (looseKg ? 'kg' : 'feet') : '1',
                              suffixText: sellPerFoot
                                  ? (looseKg ? 'kg' : null)
                                  : unitSuffix.isEmpty
                                      ? null
                                      : unitSuffix.trim(),
                            ),
                            inputFormatters:
                                qtyInputFormatters(byWeight),
                            onSubmitted: (_) => submit(),
                          ),
                        ),

                        // Increase button
                        ExcludeFocus(child: IconButton(
                          onPressed: () {
                            final currentVal = parseQty(qtyController.text) ?? 0;
                            qtyController.text = formatQty(currentVal + 1);
                            qtyController.selection = TextSelection.fromPosition(
                              TextPosition(offset: qtyController.text.length),
                            );
                          },
                          icon: const Icon(Icons.add_circle_outline),
                          iconSize: 32,
                          color: AppColors.blue,
                        )),
                      ],
                    ),

                    const SizedBox(height: 8),

                    // Quick quantity buttons
                    Wrap(
                      spacing: 8,
                      children: (byWeight
                              ? const <num>[0.25, 0.5, 1, 2, 5]
                              : const <num>[1, 5, 10, 25, 50])
                          .map((qty) {
                        return ExcludeFocus(child: ActionChip(
                          label: Text(formatQty(qty)),
                          onPressed: () {
                            qtyController.text = formatQty(qty);
                            qtyController.selection = TextSelection.fromPosition(
                              TextPosition(offset: qtyController.text.length),
                            );
                          },
                        ));
                      }).toList(),
                    ),

                    // More than is in stock: allowed (an estimate may quote
                    // it), but flagged so it's clear it needs restocking.
                    if (!sellPerFoot)
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: qtyController,
                        builder: (context, value, _) {
                          final typed = parseQty(value.text) ?? 0;
                          if (typed <= remainingStock) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Row(
                              children: [
                                const Icon(Icons.warning_amber_rounded,
                                    size: 16, color: Color(0xFFD97706)),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'Only ${formatQty(remainingStock)} in stock — '
                                    'needs restock. Fine for an estimate; a sale '
                                    'will ask to fix the stock.',
                                    style: const TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFFD97706),
                                        fontWeight: FontWeight.w600),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),

                    // Price input
                    const SizedBox(height: 16),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              sellPerFoot
                                  ? (looseKg ? 'Price per kg' : 'Price per foot')
                                  : tintable
                                      ? 'Bucket price'
                                      : product.qtyUnit != null
                                          ? 'Price per kg'
                                          : 'Price per unit',
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              '${_isWholesale ? 'Wholesale' : 'Default'}: ₹${_listPriceOf(product).toStringAsFixed(2)}',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.textMuted,
                              ),
                            ),
                          ],
                        ),
                        if (lastBuyerPrice != null) ...[
                          const SizedBox(height: 6),
                          Builder(builder: (context) {
                            final usable =
                                lastBuyerPrice.perFoot == sellPerFoot;
                            final unit = lastBuyerPrice.perFoot
                                ? (looseKg ? '/kg' : '/ft')
                                : '';
                            return ExcludeFocus(
                              child: InkWell(
                                onTap: usable
                                    ? () => setDialogState(() {
                                          priceController.text = lastBuyerPrice
                                              .price
                                              .toStringAsFixed(2);
                                        })
                                    : null,
                                borderRadius: BorderRadius.circular(8),
                                child: Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: AppColors.blueTint,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.history,
                                          size: 14, color: AppColors.blue),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          'Last sold to $_buyerDisplayName: '
                                          '₹${lastBuyerPrice.price.toStringAsFixed(2)}$unit'
                                          ' · ${DateFormat('d MMM yy').format(lastBuyerPrice.date)}',
                                          style: const TextStyle(
                                              fontSize: 12,
                                              color: AppColors.blue,
                                              fontWeight: FontWeight.w600),
                                        ),
                                      ),
                                      if (usable)
                                        const Text('Use',
                                            style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.bold,
                                                color: AppColors.blue)),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }),
                        ],
                        const SizedBox(height: 8),
                        TextField(
                          controller: priceController,
                          focusNode: priceFocusNode,
                          onSubmitted: (_) => submit(),
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          onChanged: tintable ? (_) => setDialogState(() {}) : null,
                          decoration: InputDecoration(
                            prefixText: '₹',
                            hintText: _listPriceOf(product).toStringAsFixed(2),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 12,
                            ),
                          ),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Icon(
                              Icons.info_outline,
                              size: 14,
                              color: AppColors.textMuted,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'Cost: ₹${product.purchasePrice.toStringAsFixed(2)}',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    if (tintable)
                      TintingFields(
                        colorCodeController: colorCodeController,
                        unitsController: tintUnitsController,
                        tintController: tintController,
                        bucketPrice: double.tryParse(priceController.text) ?? 0,
                        onChanged: () => setDialogState(() {}),
                        ratePerUnit: tintProduct == null ? null : _listPriceOf(tintProduct),
                        costPerUnit: tintProduct?.purchasePrice,
                        tintCostOf: (t, units) => tintCostFor(t, _allProducts, units: units),
                        onSubmitted: submit,
                      ),
                  ],
                ),
              ),
              actions: [
                // Remove button — only when editing an existing line
                if (isEditingExisting)
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop({'remove': true}); // Indicates remove
                    },
                    icon: const Icon(Icons.delete_outline, color: AppColors.stockOut),
                    label: const Text(
                      'Remove',
                      style: TextStyle(color: AppColors.stockOut),
                    ),
                  ),

                // Cancel button
                TextButton(
                  onPressed: () => Navigator.of(context).pop(null),
                  child: const Text('Cancel'),
                ),

                // Add/Update button
                FilledButton.icon(
                  onPressed: submit,
                  icon: Icon(isEditingExisting ? Icons.update : Icons.add_shopping_cart),
                  label: Text(isEditingExisting ? 'Update' : 'Add to Cart'),
                ),
              ],
            ));
          },
        );
      },
    );


    // Handle the result
    if (result != null) {
      if (result['remove'] == true) {
        // Remove from cart (only reachable when editing an existing line)
        if (editingLineKey != null) _removeFromCart(editingLineKey);
      } else if (result['quantity'] != null && result['price'] != null) {
        // Add a new line, or update the line being edited
        _addToCartWithPrice(
          product,
          result['quantity'],
          result['price'],
          isPerFoot: result['isPerFoot'] == true,
          editLineKey: editingLineKey,
          nameOverride: result['name'] as String?,
          colorCode: result['colorCode'] as String?,
          tintPrice: result['tintPrice'] as double?,
          tintUnits: result['tintUnits'] as double?,
        );
      }
    }
  }

  /// Adds a new cart line for [product], or — when [editLineKey] is given —
  /// overwrites that specific existing line in place instead of creating a
  /// new one.
  void _addToCartWithPrice(
    Product product,
    double quantity,
    double price, {
    bool isPerFoot = false,
    String? editLineKey,
    String? nameOverride,
    String? colorCode,
    double? tintPrice,
    double? tintUnits,
  }) {
    setState(() {
      final lineKey = editLineKey ?? _newLineKey(product.id);
      if (colorCode != null) {
        _lineColorCode[lineKey] = colorCode;
      } else {
        _lineColorCode.remove(lineKey);
      }
      if (tintPrice != null) {
        _lineTintPrice[lineKey] = tintPrice;
      } else {
        _lineTintPrice.remove(lineKey);
      }
      if (tintPrice != null && tintUnits != null) {
        _lineTintUnits[lineKey] = tintUnits;
      } else {
        _lineTintUnits.remove(lineKey);
      }
      if (editLineKey == null) {
        _cartItemOrder.add(lineKey);
        _lineProductId[lineKey] = product.id;
      }
      _selectedQuantities[lineKey] = quantity;
      _customPrices[lineKey] = price;
      _perFootItems[lineKey] = isPerFoot;
      // Only keep an override when it actually differs from the real
      // product name — an untouched/reset field should fall back cleanly.
      if (nameOverride != null &&
          nameOverride.isNotEmpty &&
          nameOverride != product.name) {
        _lineNameOverride[lineKey] = nameOverride;
      } else {
        _lineNameOverride.remove(lineKey);
      }
    });

    // Show feedback
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          editLineKey != null
              ? 'Updated: ${product.name} (Qty: ${product.qtyLabel(quantity, perFoot: isPerFoot)}, Price: ₹${price.toStringAsFixed(2)})'
              : 'Added: ${product.name} (Qty: ${product.qtyLabel(quantity, perFoot: isPerFoot)}, Price: ₹${price.toStringAsFixed(2)})',
        ),
        duration: const Duration(seconds: 1),
        backgroundColor: AppColors.green,
      ),
    );
  }

  /// Removes one specific cart line, identified by its lineKey (not the
  /// productId — a product may have several lines).
  void _removeFromCart(String lineKey, {bool undoable = true}) {
    final productId = _lineProductId[lineKey];
    final product = productId == null ? null : _findProductById(productId);
    final index = _cartItemOrder.indexOf(lineKey);
    final removed = undoable && product != null && index >= 0
        ? _RemovedLine(
            label: product.name,
            index: index,
            line: _lineSnapshot(lineKey),
          )
        : null;
    setState(() {
      if (removed != null) _lastRemoved = removed;
      _selectedQuantities.remove(lineKey);
      _customPrices.remove(lineKey);
      _perFootItems.remove(lineKey);
      _lineColorCode.remove(lineKey);
      _lineTintPrice.remove(lineKey);
      _lineTintUnits.remove(lineKey);
      _lineProductId.remove(lineKey);
      _lineNameOverride.remove(lineKey);
      _cartItemOrder.remove(lineKey);
    });
  }

  // Show dialog to add custom item
  Future<void> _showAddCustomItemDialog() async {
    final TextEditingController nameController = TextEditingController();
    final TextEditingController amountController = TextEditingController();
    final TextEditingController quantityController = TextEditingController(text: '1');

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        void submit() {
          final name = nameController.text.trim();
          final amount = double.tryParse(amountController.text);
          final quantity = int.tryParse(quantityController.text) ?? 1;

          if (name.isEmpty) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Please enter item name'),
                duration: Duration(seconds: 1),
              ),
            );
            return;
          }

          if (amount == null || amount <= 0) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Please enter a valid amount'),
                duration: Duration(seconds: 1),
              ),
            );
            return;
          }

          if (quantity <= 0) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Please enter a valid quantity'),
                duration: Duration(seconds: 1),
              ),
            );
            return;
          }

          Navigator.of(context).pop({
            'name': name,
            'amount': amount,
            'quantity': quantity,
          });
        }

        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): () =>
                Navigator.of(context).pop(null),
          },
          child: AlertDialog(
          title: const Text('Add Custom Item'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Item Name',
                  hintText: 'Enter item name',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                textCapitalization: TextCapitalization.words,
                onSubmitted: (_) => submit(),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: quantityController,
                onSubmitted: (_) => submit(),
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: 'Quantity',
                  hintText: 'Enter quantity',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                ],
              ),
              const SizedBox(height: 16),
              TextField(
                controller: amountController,
                onSubmitted: (_) => submit(),
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Amount',
                  hintText: 'Enter amount',
                  prefixText: '₹',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(null),
              child: const Text('Cancel'),
            ),
            FilledButton.icon(
              onPressed: submit,
              icon: const Icon(Icons.add),
              label: const Text('Add'),
            ),
          ],
        ));
      },
    );

    if (result != null) {
      _addCustomItem(
        result['name'],
        result['amount'],
        result['quantity'] ?? 1,
      );
    }
  }

  void _addCustomItem(String name, double amount, int quantity) {
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final customItem = CustomItem(
      id: id,
      name: name,
      amount: amount,
      quantity: quantity,
    );

    setState(() {
      _customItems[id] = customItem;
      _customItemOrder.add(id);
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Added: $name (Qty: $quantity, Amount: ₹${amount.toStringAsFixed(2)})',
        ),
        duration: const Duration(seconds: 1),
        backgroundColor: AppColors.green,
      ),
    );
  }

  void _removeCustomItem(String customItemId) {
    final item = _customItems[customItemId];
    final index = _customItemOrder.indexOf(customItemId);
    setState(() {
      if (item != null && index >= 0) {
        _lastRemoved = _RemovedLine(label: item.name, index: index, custom: item);
      }
      _customItems.remove(customItemId);
      _customItemOrder.remove(customItemId);
    });
  }

  void _updateCustomItem(String customItemId, {int? quantity, double? amount}) {
    final existingItem = _customItems[customItemId];
    if (existingItem != null) {
      setState(() {
        _customItems[customItemId] = existingItem.copyWith(
          quantity: quantity ?? existingItem.quantity,
          amount: amount ?? existingItem.amount,
        );
      });
    }
  }

  void _updateQuantity(String lineKey, double quantity) {
    quantity = roundQty(quantity);
    if (quantity <= 0) {
      _removeFromCart(lineKey);
    } else {
      setState(() {
        _selectedQuantities[lineKey] = quantity;
      });
    }
  }

  void _updatePrice(String lineKey, double price) {
    setState(() {
      _customPrices[lineKey] = price;
    });
  }

  // Breakeven reference price (0% margin) — used only as the quick-discount
  // slider's stopping point and as an informational "Cost" hint. There is no
  // enforced minimum margin: manual price entry can go below cost entirely
  // if that's a deliberate call (clearance, loss-leader, thin-margin deal).
  static const double _minMarginFraction = 0.0;

  double _getMinimumPrice(Product product, bool isPerFoot) {
    return _effectiveUnitCost(product, isPerFoot) / (1 - _minMarginFraction);
  }

  // Per-foot lines store feet in `quantity`, so cost/price must be scaled
  // down from the per-pipe values on Product before multiplying by quantity
  // — otherwise margin math compares a per-foot price against a per-pipe
  // cost and produces nonsense (e.g. a huge apparent loss). isPerFoot is now
  // a per-*line* attribute (not per-product), so it's passed in explicitly
  // rather than looked up from a productId-keyed map.
  /// [line]'s per-unit cost: the product's, plus a tinted bucket's tint.
  double _lineUnitCost(_CartLine line) =>
      _effectiveUnitCost(line.product, line.isPerFoot) + (line.tintCost ?? 0);

  double _effectiveUnitCost(Product product, bool isPerFoot) {
    if (isPerFoot) {
      final feet = _feetPerPipeFor(product);
      if (feet != null && feet > 0) return product.purchasePrice / feet;
    }
    return product.purchasePrice;
  }

  double _effectiveListPrice(Product product, bool isPerFoot) {
    if (isPerFoot) {
      final feet = _feetPerPipeFor(product);
      if (feet != null && feet > 0) return _listPriceOf(product) / feet;
    }
    return _listPriceOf(product);
  }

  double get _totalAmount {
    double total = 0;
    // Add regular products (every cart line, including repeat lines for the
    // same product)
    for (final line in _cartLines) {
      total += line.price * line.quantity;
    }
    // Add custom items
    for (final customItem in _customItems.values) {
      total += customItem.amount * customItem.quantity;
    }
    return total;
  }

  int get _totalItemsInCart {
    return _selectedQuantities.length + _customItems.length;
  }

  /// Estimated profit for the current cart (regular products only; custom
  /// items have no known cost). Used to preview profit on a mock sale.
  double get _totalProfit {
    double profit = 0;
    for (final line in _cartLines) {
      profit += (line.price - _lineUnitCost(line)) * line.quantity;
    }
    return profit;
  }

  /// Cart revenue at *current* (possibly discounted) prices, inventory items
  /// only — the denominator for the live blended margin %.
  double get _costBearingRevenue {
    double total = 0;
    for (final line in _cartLines) {
      total += line.price * line.quantity;
    }
    return total;
  }

  /// Cart revenue/cost at *list* price (product.salePrice), before any
  /// discount — used to compute how much discount room is available.
  double get _listRevenue {
    double total = 0;
    for (final line in _cartLines) {
      total += (_effectiveListPrice(line.product, line.isPerFoot) +
              (line.tintPrice ?? 0)) *
          line.quantity;
    }
    return total;
  }

  double get _listCost {
    double total = 0;
    for (final line in _cartLines) {
      total += _lineUnitCost(line) * line.quantity;
    }
    return total;
  }

  /// Blended margin % across the cart at current prices: profit / revenue.
  double get _cartMarginPercent {
    final revenue = _costBearingRevenue;
    if (revenue <= 0) return 0;
    return (_totalProfit / revenue) * 100;
  }

  /// Highest discount % (off list price, uniformly) before the *blended*
  /// margin would reach breakeven (0%) — the slider's stopping point.
  /// Manual per-item price entry (the Add/Edit dialog, or completing a sale)
  /// has no such limit; this only bounds the quick-discount slider itself.
  double get _maxDiscountPercent {
    final revenue = _listRevenue;
    final cost = _listCost;
    if (revenue <= 0) return 0;
    final maxFraction = 1 - (cost / (revenue * (1 - _minMarginFraction)));
    return (maxFraction * 100).clamp(0, 100).toDouble();
  }

  /// Applies a uniform discount off each item's list price via the slider,
  /// stopping each item at its own breakeven (cost) price. This is just the
  /// slider's own ceiling for a sensible quick-discount UX — it does not
  /// restrict manual price entry elsewhere.
  void _applyDiscountPercent(double discountPercent) {
    setState(() {
      _discountPercent = discountPercent;
      for (final line in _cartLines) {
        // The tint charge isn't discounted — only the bucket's own price.
        final tint = line.tintPrice ?? 0;
        final floor = _getMinimumPrice(line.product, line.isPerFoot);
        final target = _effectiveListPrice(line.product, line.isPerFoot) *
            (1 - discountPercent / 100);
        _customPrices[line.lineKey] = (target < floor ? floor : target) + tint;
      }
    });
  }

  /// Toggle that marks the current sale as a mock (test) sale.
  /// [afterChange] lets a modal sheet refresh its own state too.
  /// Optional buyer contact fields (kept collapsed by default so a quick
  /// walk-in cash sale isn't slowed down) plus, when Credit is the selected
  /// payment method, an "amount received now" field for partial upfront
  /// payment. Shared between the desktop side panel and the mobile bottom
  /// sheet, same pattern as [_buildMockSaleTile].
  /// Lays cart item tiles out two-per-row. Uses a [Wrap] (not GridView) so
  /// each row's height follows its tallest tile instead of a fixed
  /// aspect-ratio guess — avoids clipping/overflow when a tile's content
  /// (e.g. the "PER FOOT" badge) makes it taller than usual.
  Widget _buildCartItemsGrid(List<Widget> tiles) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // One line per item, like a bill — two columns only when there's
        // plenty of room.
        final columns = constraints.maxWidth >= 760 ? 2 : 1;
        final itemWidth = (constraints.maxWidth - 8 * (columns - 1)) / columns;
        return Wrap(
          spacing: 8,
          runSpacing: 0,
          children: [
            for (final tile in tiles) SizedBox(width: itemWidth, child: tile),
          ],
        );
      },
    );
  }

  /// After a ledger sale, offers to send the shopkeeper their updated
  /// statement straight away.
  SnackBarAction? _shareLedgerAction(Party? party) {
    if (party == null) return null;
    return SnackBarAction(
      label: 'Share ledger',
      textColor: Colors.white,
      onPressed: () {
        if (mounted) showShareLedgerSheet(context, party);
      },
    );
  }

  void _fillBuyerFromParty(Party party) {
    _buyerNameController.text = party.name;
    _buyerPhoneController.text = party.phone ?? '';
    _buyerAddressController.text = party.address ?? '';
  }

  /// Links the sale to a shopkeeper's ledger. A ledger sale defaults to
  /// wholesale rates and Credit (it's settled through the ledger).
  Future<void> _pickParty({VoidCallback? afterChange}) async {
    final party = await showModalBottomSheet<Party>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const _PartyPickerSheet(),
    );
    if (party == null || !mounted) return;
    setState(() {
      _party = party;
      _fillBuyerFromParty(party);
      _paymentMethod = 'Credit';
    });
    if (!_isWholesale) _setWholesale(true);
    afterChange?.call();
  }

  Widget _buildPartySelector({VoidCallback? afterChange}) {
    final party = _party;
    return Container(
      decoration: BoxDecoration(
        color: party != null ? Colors.teal.shade50 : AppColors.page,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: party != null ? Colors.teal.shade200 : AppColors.border,
        ),
      ),
      child: ListTile(
        dense: true,
        leading: Icon(Icons.menu_book,
            color: party != null ? Colors.teal.shade700 : AppColors.textMuted),
        title: Text(
          party?.name ?? 'Shopkeeper ledger (optional)',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          party != null
              ? 'This sale goes on their ledger'
              : 'Tap to add this sale to a shopkeeper\'s account',
          style: const TextStyle(fontSize: 11),
        ),
        trailing: party != null
            ? IconButton(
                icon: const Icon(Icons.close, size: 18),
                tooltip: 'Remove from ledger',
                onPressed: () {
                  setState(() => _party = null);
                  afterChange?.call();
                },
              )
            : const Icon(Icons.chevron_right),
        onTap: () => _pickParty(afterChange: afterChange),
      ),
    );
  }

  Widget _buildBuyerAndCreditSection({VoidCallback? afterChange}) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildPartySelector(afterChange: afterChange),
          const SizedBox(height: 8),
          ReferrerSelector(
            name: _referrer?.name,
            incentiveController: _incentiveController,
            onTap: () async {
              final referrer = await showReferrerPicker(context);
              if (referrer == null || !mounted) return;
              setState(() => _referrer = referrer);
              afterChange?.call();
            },
            onClear: () {
              _incentiveController.clear();
              setState(() => _referrer = null);
              afterChange?.call();
            },
          ),
          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              title: const Text(
                'Buyer Details (optional)',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              subtitle: const Text(
                'For future reference on the bill',
                style: TextStyle(fontSize: 11),
              ),
              children: [
                _buildBuyerField(
                  controller: _buyerNameController,
                  focusNode: _buyerNameFocus,
                  label: 'Name',
                  byPhone: false,
                ),
                const SizedBox(height: 8),
                _buildBuyerField(
                  controller: _buyerPhoneController,
                  focusNode: _buyerPhoneFocus,
                  label: 'Phone',
                  byPhone: true,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _buyerAddressController,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: 'Address',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ],
            ),
          ),
          _buildBuyerHistoryCard(afterChange: afterChange),
          if (_paymentMethod == 'Credit') ...[
            const SizedBox(height: 8),
            TextField(
              controller: _creditPaidController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Amount received now (optional)',
                hintText: '0',
                prefixText: '₹',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Every sale is Cash unless this is checked, in which case it's Credit.
  /// Replaces the old Cash/UPI/Card/Credit/Other picker — UPI/Card/Other are
  /// no longer offered here (still supported for editing older sales).
  Widget _buildCreditCheckbox({VoidCallback? afterChange}) {
    final isCredit = _paymentMethod == 'Credit';
    return CheckboxListTile(
      value: isCredit,
      onChanged: (value) {
        setState(() => _paymentMethod = (value ?? false) ? 'Credit' : 'Cash');
        afterChange?.call();
      },
      dense: true,
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      visualDensity: VisualDensity.compact,
      title: const Text(
        'Credit sale (pay later)',
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
      subtitle: const Text(
        'Unchecked = Cash',
        style: TextStyle(fontSize: 10),
      ),
    );
  }

  /// One-line summary shown when the sale-details card is collapsed, so the
  /// current state (payment method, buyer, mock) is still visible at a
  /// glance without expanding it back open.
  String get _saleDetailsSummary {
    final parts = <String>[_paymentMethod];
    final buyerName = _buyerNameController.text.trim();
    if (buyerName.isNotEmpty) parts.add(buyerName);
    if (_referrer != null) parts.add(_referrer!.name);
    if (_isWholesale) parts.add('Wholesale');
    if (_isMockSale) parts.add('Mock');
    return parts.join(' · ');
  }

  /// Credit checkbox + buyer details + mock sale + notes, all in one card
  /// that can be collapsed once set (they're usually set once per sale and
  /// then left alone while items are added/edited).
  Widget _buildSaleDetailsCard({
    required Color backgroundColor,
    VoidCallback? afterChange,
  }) {
    if (_totalItemsInCart == 0) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: backgroundColor,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () {
              setState(() => _showSaleDetails = !_showSaleDetails);
              afterChange?.call();
            },
            borderRadius: BorderRadius.circular(8),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Sale Details',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
                if (!_showSaleDetails)
                  Flexible(
                    child: Text(
                      _saleDetailsSummary,
                      style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                    ),
                  ),
                Icon(
                  _showSaleDetails ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                  color: AppColors.textMuted,
                ),
              ],
            ),
          ),
          if (_showSaleDetails) ...[
            _buildWholesaleTile(afterChange: afterChange),
            _buildCreditCheckbox(afterChange: afterChange),
            _buildBuyerAndCreditSection(afterChange: afterChange),
            _buildMockSaleTile(afterChange: afterChange),
            const SizedBox(height: 16),
            TextField(
              controller: _notesController,
              maxLines: 2,
              decoration: InputDecoration(
                labelText: 'Notes (Optional)',
                hintText: 'Add any notes...',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildWholesaleTile({VoidCallback? afterChange}) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Tooltip(
        message: 'Price every item at its wholesale rate (for shopkeepers)',
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
          decoration: BoxDecoration(
            color: _isWholesale ? const Color(0xFFF1ECFF) : AppColors.page,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color:
                  _isWholesale ? const Color(0xFF7C4DFF) : AppColors.border,
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.storefront,
                size: 16,
                color: _isWholesale ? const Color(0xFF7C4DFF) : AppColors.textMuted,
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Wholesale rates',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              Transform.scale(
                scale: 0.75,
                child: Switch(
                  value: _isWholesale,
                  onChanged: (value) {
                    _setWholesale(value);
                    afterChange?.call();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMockSaleTile({VoidCallback? afterChange}) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Tooltip(
        message: "Don't deduct stock · kept out of analytics",
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
          decoration: BoxDecoration(
            color: _isMockSale ? AppColors.stockLow.withValues(alpha: 0.1) : AppColors.page,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color:
                  _isMockSale ? AppColors.stockLow : AppColors.border,
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.science_outlined,
                size: 16,
                color: _isMockSale ? const Color(0xFFD97706) : AppColors.textMuted,
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Mock sale',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              Transform.scale(
                scale: 0.75,
                child: Switch(
                  value: _isMockSale,
                  onChanged: (value) {
                    setState(() => _isMockSale = value);
                    afterChange?.call();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Internal-only margin readout + discount slider, shown under the total
  /// on every sale (mock or real) — never rendered on the printed bill,
  /// since bill_preview_screen only ever reads item name/size/qty/price.
  /// Collapsed by default — a compact toggle that reveals
  /// [_buildMarginDiscountSection] (margin readout + discount slider) only
  /// when tapped, so it doesn't eat space on a quick sale.
  Widget _buildMarginSectionToggle({VoidCallback? afterChange}) {
    if (_selectedQuantities.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: () {
            setState(() => _showMarginSection = !_showMarginSection);
            afterChange?.call();
          },
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Text(
                  _showMarginSection ? 'Hide Margin' : 'Show Margin',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.blue,
                  ),
                ),
                Icon(
                  _showMarginSection
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                  size: 16,
                  color: AppColors.blue,
                ),
              ],
            ),
          ),
        ),
        if (_showMarginSection) _buildMarginDiscountSection(afterChange: afterChange),
      ],
    );
  }

  Widget _buildMarginDiscountSection({VoidCallback? afterChange}) {
    if (_selectedQuantities.isEmpty) return const SizedBox.shrink();

    final marginPercent = _cartMarginPercent;
    final maxDiscount = _maxDiscountPercent;
    final sliderValue = _discountPercent.clamp(0, maxDiscount).toDouble();
    final marginColor = marginPercent < 0
        ? AppColors.stockOut
        : marginPercent >= 20
            ? AppColors.green
            : const Color(0xFFD97706);

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Your Margin',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textMuted,
                ),
              ),
              Text(
                '₹${_totalProfit.toStringAsFixed(2)} (${marginPercent.toStringAsFixed(1)}%)',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: marginColor,
                ),
              ),
            ],
          ),
          if (maxDiscount >= 0.5) ...[
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Special Discount',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
                Row(
                  children: [
                    Text(
                      '${_discountPercent.toStringAsFixed(0)}%',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.blue,
                      ),
                    ),
                    if (_discountPercent > 0)
                      IconButton(
                        onPressed: () {
                          _applyDiscountPercent(0);
                          afterChange?.call();
                        },
                        icon: const Icon(Icons.replay, size: 16),
                        tooltip: 'Reset discount',
                        constraints: const BoxConstraints(),
                        padding: const EdgeInsets.only(left: 8),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
              ],
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                overlayShape: SliderComponentShape.noOverlay,
              ),
              child: Slider(
                min: 0,
                max: maxDiscount,
                divisions: maxDiscount.round().clamp(1, 100),
                value: sliderValue,
                label: '${sliderValue.toStringAsFixed(0)}%',
                onChanged: (value) {
                  _applyDiscountPercent(value);
                  afterChange?.call();
                },
              ),
            ),
            Text(
              'Slider stops at cost price — type a price below cost manually if needed. Never shown on the bill.',
              style: TextStyle(fontSize: 10, color: AppColors.textMuted),
            ),
          ],
        ],
      ),
    );
  }

  /// One resolved cart line — a product plus the quantity/price/per-foot
  /// flag for that *specific* line (not aggregated across a product's other
  /// lines, if it has any).
  List<_CartLine> get _cartLines {
    final lines = <_CartLine>[];
    for (final key in _cartItemOrder) {
      final productId = _lineProductId[key];
      if (productId == null) continue;
      Product? product;
      try {
        product = _allProducts.firstWhere((p) => p.id == productId);
      } catch (e) {
        continue; // Product not found (deleted), skip it
      }
      final quantity = _selectedQuantities[key];
      final price = _customPrices[key];
      if (quantity == null || price == null) continue;
      lines.add(_CartLine(
        lineKey: key,
        product: product,
        quantity: quantity,
        price: price,
        isPerFoot: _perFootItems[key] ?? false,
        nameOverride: _lineNameOverride[key],
        colorCode: _lineColorCode[key],
        tintPrice: _lineTintPrice[key],
        tintUnits: _lineTintUnits[key],
        tintCost: _lineTintPrice[key] == null
            ? null
            : tintCostFor(_lineTintPrice[key]!, _allProducts,
                units: _lineTintUnits[key]),
      ));
    }
    if (_discountAmount <= 0) return lines;

    final discounted = spreadCartDiscount(
      prices: [for (final l in lines) l.price],
      quantities: [for (final l in lines) l.quantity],
      eligible: [for (final l in lines) !_isDiscountExempt(l)],
      discount: _discountAmount,
    );
    return [
      for (var i = 0; i < lines.length; i++)
        discounted[i] == lines[i].price
            ? lines[i]
            : _CartLine(
                lineKey: lines[i].lineKey,
                product: lines[i].product,
                quantity: lines[i].quantity,
                price: discounted[i],
                isPerFoot: lines[i].isPerFoot,
                nameOverride: lines[i].nameOverride,
                originalPrice: lines[i].price,
                colorCode: lines[i].colorCode,
                tintPrice: lines[i].tintPrice,
                tintCost: lines[i].tintCost,
                tintUnits: lines[i].tintUnits,
              ),
    ];
  }

  /// PPR pipes are never discounted — a PPR line sold by the foot is a pipe
  /// too, whatever its name.
  bool _isDiscountExempt(_CartLine line) {
    final p = line.product;
    if (p.isPprPipe) return true;
    final isPpr = p.category.toLowerCase().trim() == 'ppr' ||
        (p.subcategory ?? '').toLowerCase().contains('ppr');
    return isPpr && line.isPerFoot;
  }

  /// Rupees actually taken off by [_discountAmount] after rounding each
  /// rate to the paisa (and capping at the discountable lines' value).
  double get _appliedDiscount => _cartLines.fold(
      0.0,
      (s, l) => l.originalPrice == null
          ? s
          : s + (l.originalPrice! - l.price) * l.quantity);

  void _setDiscountAmount(double amount) {
    setState(() => _discountAmount = amount < 0 ? 0 : amount);
  }

  void _clearDiscount() {
    _discountAmount = 0;
    _discountController.clear();
  }

  /// Discount entry shown under the cart total: the ₹ amount, what it
  /// actually came to, and which lines it skipped.
  Widget _buildDiscountField({VoidCallback? afterChange}) {
    if (_selectedQuantities.isEmpty) return const SizedBox.shrink();
    final lines = _cartLines;
    final exempt = lines.where(_isDiscountExempt).length;
    final applied = _appliedDiscount;
    final capped = _discountAmount > 0 && applied + 0.5 < _discountAmount;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.local_offer_outlined, size: 18, color: AppColors.green),
              const SizedBox(width: 6),
              const Text('Discount', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              const Spacer(),
              SizedBox(
                width: 120,
                child: TextField(
                  controller: _discountController,
                  focusNode: _discountFocus,
                  onSubmitted: (_) => focusSearch(),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
                  ],
                  textAlign: TextAlign.right,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixText: '₹ ',
                    hintText: '0',
                    border: const OutlineInputBorder(),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                    suffixIcon: _discountAmount > 0
                        ? IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            tooltip: 'Remove discount',
                            constraints: const BoxConstraints(),
                            padding: EdgeInsets.zero,
                            onPressed: () {
                              setState(_clearDiscount);
                              afterChange?.call();
                            },
                          )
                        : null,
                  ),
                  onChanged: (v) {
                    _setDiscountAmount(double.tryParse(v) ?? 0);
                    afterChange?.call();
                  },
                ),
              ),
            ],
          ),
          if (_discountAmount > 0) ...[
            const SizedBox(height: 4),
            Text(
              'Item rates reduced by ₹${applied.toStringAsFixed(2)} — '
              'bill shows original and discounted rate.'
              '${capped ? ' Capped at the value of discountable items.' : ''}',
              style: TextStyle(fontSize: 11, color: AppColors.green),
            ),
            if (exempt > 0)
              Text(
                'No discount on PPR pipe ($exempt ${exempt == 1 ? 'line' : 'lines'}).',
                style: TextStyle(fontSize: 11, color: const Color(0xFFD97706)),
              ),
          ],
        ],
      ),
    );
  }

  List<_CartLine> get _filteredCartLines {
    if (_cartSearchQuery.isEmpty) return _cartLines;
    return rankBySearch(_cartLines, _cartSearchQuery,
        name: (l) => l.product.name, size: (l) => l.product.size);
  }

  Future<void> _completeSale() async {
    if (_selectedQuantities.isEmpty && _customItems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select at least one product or add a custom item')),
      );
      return;
    }

    // Validate quantities
    for (final entry in _selectedQuantities.entries) {
      if (entry.value <= 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Quantity must be greater than 0'),
            backgroundColor: AppColors.stockOut,
          ),
        );
        return;
      }
    }

    // Validate prices
    for (final line in _cartLines) {
      if (line.price <= 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${line.product.name}: Please enter a valid price'),
            backgroundColor: AppColors.stockOut,
          ),
        );
        return;
      }
    }

    // _cartLines resolves each cart line's product from _allProducts — if a
    // line's product can no longer be found there (deleted, or _allProducts
    // went stale), it silently drops out of saleItems below while
    // _totalAmount (computed straight from the cart maps) still includes its
    // price. That saves a sale with a total that doesn't match its item list
    // — and an empty-looking bill if it happens to every item. Fail loudly
    // instead of saving a mismatched sale.
    if (_cartLines.length != _cartItemOrder.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Some cart items could not be found (they may have been deleted). '
            'Please remove them from the cart and try again.',
          ),
          backgroundColor: AppColors.stockOut,
        ),
      );
      return;
    }

    // The cart lets quantities go past the stock (for estimates), so a
    // real sale checks here. Mock sales don't touch stock and skip it.
    if (!_isMockSale) {
      final insufficientProducts = _insufficientProducts();
      if (insufficientProducts.isNotEmpty) {
        final resolved = await _resolveInsufficientStock(insufficientProducts);
        if (!resolved || !mounted) return;
        setState(() {});
      }
    }

    setState(() => _isSaving = true);

    try {
      // Create sale items from regular products, in cart order — each cart
      // line becomes its own SaleItem, so a product bought in more than one
      // line (e.g. topped up later the same day) is saved as separate lines
      // on the invoice rather than merged into one combined quantity.
      final saleItems = _cartLines.map((line) {
        return SaleItem(
          productId: line.product.id,
          productName: line.productName,
          productSize: line.product.size,
          quantity: line.quantity,
          salePrice: line.price,
          originalPrice: line.originalPrice,
          colorCode: line.colorCode,
          tintPrice: line.tintPrice,
          tintCost: line.tintCost,
          tintUnits: line.tintUnits,
          tintProductId: line.tintUnits == null
              ? null
              : findTintProduct(_allProducts)?.id,
          purchasePrice: _lineUnitCost(line),
          // No photo copy on the sale — it made every sale ~100 KB and
          // loading the sales list ran phones out of memory. Screens look
          // the photo up from the product instead.
          isPerFoot: line.isPerFoot,
          stockUnits: _stockUnitsFor(line.product, line.quantity, line.isPerFoot),
        );
      }).toList();

      // Add custom items to sale items
      for (final customItem in _customItems.values) {
        saleItems.add(
          SaleItem(
            productId: 'custom_${customItem.id}',
            productName: customItem.name,
            productSize: 'Custom Item',
            quantity: customItem.quantity.toDouble(),
            salePrice: customItem.amount,
            purchasePrice: 0, // Custom items don't have purchase price
            imageBase64: null,
          ),
        );
      }

      // Convert payment method string to enum
      PaymentMethod paymentMethodEnum;
      switch (_paymentMethod.toLowerCase()) {
        case 'cash':
          paymentMethodEnum = PaymentMethod.cash;
          break;
        case 'upi':
          paymentMethodEnum = PaymentMethod.upi;
          break;
        case 'card':
          paymentMethodEnum = PaymentMethod.card;
          break;
        case 'credit':
          paymentMethodEnum = PaymentMethod.credit;
          break;
        default:
          paymentMethodEnum = PaymentMethod.other;
      }

      final invoiceNumber = await _invoiceService.getNextInvoiceNumber();

      final sale = Sale(
        id: '',
        invoiceNumber: invoiceNumber,
        items: saleItems,
        totalAmount: _totalAmount,
        paymentMethod: paymentMethodEnum,
        notes: _notesController.text.trim().isEmpty
            ? null
            : _notesController.text.trim(),
        isMock: _isMockSale,
        isWholesale: _isWholesale,
        partyId: _party?.id,
        referrerId: _referrer?.id,
        referrerName: _referrer?.name,
        referrerIncentive:
            _referrer == null ? null : parseIncentive(_incentiveController),
        buyerName: _buyerNameController.text.trim().isEmpty
            ? null
            : _buyerNameController.text.trim(),
        buyerPhone: _buyerPhoneController.text.trim().isEmpty
            ? null
            : _buyerPhoneController.text.trim(),
        buyerAddress: _buyerAddressController.text.trim().isEmpty
            ? null
            : _buyerAddressController.text.trim(),
        amountPaid: paymentMethodEnum == PaymentMethod.credit
            ? (double.tryParse(_creditPaidController.text) ?? 0)
            : null,
        discountAmount: _appliedDiscount > 0 ? _discountAmount : null,
      );

      await _salesService.createSale(sale);
      _markEstimateConverted(wasMock: _isMockSale);

      if (mounted) {
        final wasMock = _isMockSale;
        final ledgerParty = wasMock ? null : _party;

        // Clear form
        setState(() {
          _selectedQuantities.clear();
          _customPrices.clear();
          _clearDiscount();
          _perFootItems.clear();
        _lineColorCode.clear();
        _lineTintPrice.clear();
        _lineTintUnits.clear();
          _cartItemOrder.clear();
          _lineProductId.clear();
          _lineNameOverride.clear();
          _customItems.clear();
          _customItemOrder.clear();
          _notesController.clear();
          _buyerNameController.clear();
          _buyerPhoneController.clear();
          _buyerAddressController.clear();
          _creditPaidController.clear();
          _incentiveController.clear();
          _searchController.clear();
          _cartSearchController.clear();
          _isMockSale = false;
          _isWholesale = false;
          _party = null;
          _referrer = null;
          _discountPercent = 0;
        });

        // Refresh products to get updated stock
        await _loadProducts();

        ScaffoldMessenger.of(context).showSnackBar(
          _saleDoneSnackBar(
            wasMock
                ? 'Mock sale saved (stock unchanged, excluded from analytics)'
                : 'Sale #${sale.invoiceNumber} completed!',
            sale,
            ledgerParty,
            color: wasMock ? const Color(0xFFD97706) : AppColors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error completing sale: $e'),
            backgroundColor: AppColors.stockOut,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final Widget layout;
    if (_isDesktop) {
      layout = _buildDesktopLayout();
    } else if (_isTablet) {
      layout = _buildTabletLayout();
    } else {
      layout = _buildMobileLayout();
    }

    // Confirm before leaving if there's anything in the cart, so an
    // accidental back-press (or browser back on web) doesn't silently
    // discard an in-progress sale.
    return PopScope(
      canPop: _totalItemsInCart == 0,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final confirmed = await _confirmDiscardCart();
        if (confirmed && mounted) {
          Navigator.of(context).pop();
        }
      },
      // A FocusScope of its own so the shortcuts still work after a click
      // takes focus off a field (focus then lands on this scope).
      child: CallbackShortcuts(
        bindings: _screenShortcuts,
        child: FocusScope(child: layout),
      ),
    );
  }

  Future<bool> _confirmDiscardCart() async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Discard sale?'),
        content: Text(
          '$_totalItemsInCart item${_totalItemsInCart == 1 ? '' : 's'} in your cart '
          'will be lost if you go back now.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.stockOut),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Widget _buildDesktopLayout() {
    return Scaffold(
      backgroundColor: AppColors.page,
      appBar: AppBar(
        elevation: 0,
        title: Text(_screenTitle),
        backgroundColor: Colors.white,
        actions: [
          ..._holdActions(),
          IconButton(
            onPressed: _navigateToAddProduct,
            icon: const Icon(Icons.add_box_outlined),
            tooltip: 'Add missing product',
          ),
          if (keyboardFirst)
            IconButton(
              onPressed: _showShortcutsHelp,
              icon: const Icon(Icons.keyboard_outlined),
              tooltip: 'Keyboard shortcuts (F1)',
            ),
        ],
      ),
      body: Row(
        children: [
          // Quick category rail — fast switch between the shop's top
          // sellers (PPR / CPVC / PVC) without touching the general filters.
          _buildQuickCategoryRail(),

          // Product Grid
          Expanded(
            flex: 3,
            child: Container(
              color: Colors.white,
              child: Column(
                children: [
                  _buildSearchBar(),
                  Expanded(child: _buildProductGrid()),
                ],
              ),
            ),
          ),

          // Cart
          Container(
            width: 400,
            decoration: BoxDecoration(
              color: AppColors.page,
              border: Border(
                left: BorderSide(color: AppColors.border),
              ),
            ),
            child: _buildDesktopCart(),
          ),
        ],
      ),
    );
  }

  Widget _buildTabletLayout() {
    return Scaffold(
      backgroundColor: AppColors.page,
      appBar: AppBar(
        elevation: 0,
        title: Text(_screenTitle),
        backgroundColor: Colors.white,
        actions: [
          ..._holdActions(),
          IconButton(
            onPressed: _navigateToAddProduct,
            icon: const Icon(Icons.add_box_outlined),
            tooltip: 'Add missing product',
          ),
          if (keyboardFirst)
            IconButton(
              onPressed: _showShortcutsHelp,
              icon: const Icon(Icons.keyboard_outlined),
              tooltip: 'Keyboard shortcuts (F1)',
            ),
          IconButton(
            onPressed: () {
              showModalBottomSheet(
                context: context,
                isScrollControlled: true,
                backgroundColor: Colors.transparent,
                builder: (_) => _buildCartBottomSheet(),
              );
            },
            icon: Badge(
              label: Text(_totalItemsInCart.toString()),
              child: const Icon(Icons.shopping_cart),
            ),
          ),
        ],
      ),
      body: Row(
        children: [
          _buildQuickCategoryRail(),
          Expanded(
            child: Container(
              color: Colors.white,
              child: Column(
                children: [
                  _buildSearchBar(),
                  Expanded(child: _buildProductGrid()),
                  if (_selectedQuantities.isNotEmpty) _buildMobileBottomBar(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileLayout() {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        elevation: 0,
        title: Text(_screenTitle),
        backgroundColor: Colors.white,
        actions: [
          ..._holdActions(),
          IconButton(
            onPressed: _navigateToAddProduct,
            icon: const Icon(Icons.add_box_outlined),
            tooltip: 'Add missing product',
          ),
          if (keyboardFirst)
            IconButton(
              onPressed: _showShortcutsHelp,
              icon: const Icon(Icons.keyboard_outlined),
              tooltip: 'Keyboard shortcuts (F1)',
            ),
        ],
      ),
      body: Column(
        children: [
          _buildSearchBar(),
          _buildQuickCategoryBar(),
          Expanded(child: _buildProductGrid()),
          if (_totalItemsInCart > 0) _buildMobileBottomBar(),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    final isDesktop = MediaQuery.of(context).size.width >= 1200;

    return Container(
      padding: EdgeInsets.all(isDesktop ? 24 : 16),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_searchQuery.isEmpty && _recentSearches.isNotEmpty) ...[
            _buildRecentSearchChips(),
            const SizedBox(height: 12),
          ],
          // After something is added: what goes with it (same-size
          // fittings, often bought together). Otherwise the quick-add row.
          if (_showGoesWith) ...[
            _buildGoesWithRow(),
            const SizedBox(height: 12),
          ] else if (_searchQuery.isEmpty &&
              _quickCategory == null &&
              _quickAddProducts.isNotEmpty) ...[
            _buildQuickAddRow(),
            const SizedBox(height: 12),
          ],

          // Search and Filter Row
          Row(
            children: [
              // Search bar
              Expanded(
                child: Container(
                  constraints: BoxConstraints(
                    maxWidth: isDesktop ? 500 : double.infinity,
                  ),
                  child: CallbackShortcuts(
                    bindings: searchFieldBindings,
                    child: TextField(
                    controller: _searchController,
                    focusNode: searchFocus,
                    // Keep focus in search on Enter (wide screens), so ↑/↓
                    // and the next search work straight after.
                    onEditingComplete: keyboardFirst ? () {} : null,
                    onSubmitted: (term) {
                      _commitSearch(term);
                      // Alt+Enter edits a cart line instead (on web the
                      // field still sees that Enter).
                      if (keyboardFirst && !HardwareKeyboard.instance.isAltPressed) {
                        addHighlightedProduct();
                      }
                    },
                    decoration: InputDecoration(
                      hintText: keyboardFirst
                          ? 'Search products…  (↑↓ choose · Enter add · F1 shortcuts)'
                          : 'Search products...',
                      prefixIcon: const Icon(Icons.search, size: 22),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                        icon: const Icon(Icons.clear, size: 20),
                        onPressed: () => _searchController.clear(),
                      )
                          : null,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide.none,
                      ),
                      filled: true,
                      fillColor: AppColors.page,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                    ),
                  ),
                  ),
                ),
              ),
              const SizedBox(width: 12),

              // Filters button (category, subcategory, size, stock — all
              // live inside one sheet so this row never grows).
              IconButton(
                onPressed: _isLoadingCategories ? null : _showFiltersSheet,
                icon: Badge(
                  label: Text('$_activeFilterCount'),
                  isLabelVisible: _activeFilterCount > 0,
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _activeFilterCount > 0
                          ? Colors.blue.withValues(alpha: 0.15)
                          : AppColors.page,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: _isLoadingCategories
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            Icons.filter_list,
                            color: _activeFilterCount > 0
                                ? AppColors.blue
                                : Colors.black87,
                          ),
                  ),
                ),
              ),

              // Settings Menu
              PopupMenuButton<String>(
                icon: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.page,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(Icons.more_vert),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                onSelected: (value) {
                  if (value == 'prices') {
                    setState(() {
                      showPurchasePrices = !showPurchasePrices;
                    });
                  } else if (value.startsWith('sort_')) {
                    final sortOption = value.replaceFirst('sort_', '');
                    setState(() {
                      if (sortOption == 'newest') {
                        _currentSortOption = ProductSortOption.newest;
                      } else if (sortOption == 'lowStock') {
                        _currentSortOption = ProductSortOption.lowStock;
                      } else if (sortOption == 'highSelling') {
                        _currentSortOption = ProductSortOption.highSelling;
                      }
                      _filterProducts();
                    });
                  }
                },
                itemBuilder: (context) => [
                  // Sort options section
                  const PopupMenuItem(
                    enabled: false,
                    child: Text(
                      'SORT BY',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                  _buildSortMenuItem('newest', ProductSortOption.newest),
                  _buildSortMenuItem(
                    'lowStock',
                    ProductSortOption.lowStock,
                  ),
                  _buildSortMenuItem(
                    'highSelling',
                    ProductSortOption.highSelling,
                  ),

                  const PopupMenuDivider(),

                  // Settings section
                  const PopupMenuItem(
                    enabled: false,
                    child: Text(
                      'SETTINGS',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'prices',
                    child: Row(
                      children: [
                        Icon(
                          showPurchasePrices
                              ? Icons.visibility_off
                              : Icons.visibility,
                          size: 20,
                          color: AppColors.textMuted,
                        ),
                        const SizedBox(width: 12),
                        Text(
                          showPurchasePrices
                              ? 'Hide Purchase Prices'
                              : 'Show Purchase Prices',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),

          // Active filter chips — one compact row, same on every layout.
          // All the actual controls (category, subcategory, size, stock)
          // live in the Filters sheet so this never grows past one row.
          if (_activeFilterCount > 0) ...[
            const SizedBox(height: 12),
            _buildActiveFilterChips(),
          ],
        ],
      ),
    );
  }

  Widget _buildRecentSearchChips() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: _recentSearches.map((term) {
        return InputChip(
          avatar: const Icon(Icons.history, size: 16),
          label: Text(term),
          onPressed: () => _applyRecentSearch(term),
          onDeleted: () => _removeRecentSearch(term),
          deleteIcon: const Icon(Icons.close, size: 16),
          backgroundColor: AppColors.page,
          side: BorderSide.none,
        );
      }).toList(),
    );
  }

  // Compact, single-row summary of active filters (category, subcategory,
  // sizes, stock toggles) — each independently removable. Replaces what used
  // to be several always-visible chip rows/Wraps; the actual pickers now
  // live entirely inside the Filters sheet.
  Widget _buildActiveFilterChips() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          if (_selectedCategory != null)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Chip(
                avatar: Icon(
                  Icons.category,
                  size: 16,
                  color: _getCategoryColor(_selectedCategory!),
                ),
                label: Text(_selectedCategory!.toUpperCase()),
                onDeleted: () => _setCategory(null),
                deleteIcon: const Icon(Icons.close, size: 16),
                backgroundColor: _getCategoryColor(_selectedCategory!)
                    .withValues(alpha: 0.15),
                side: BorderSide.none,
              ),
            ),

          if (_selectedSubcategory != null)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Chip(
                avatar: const Icon(Icons.label_outline, size: 16, color: Colors.indigo),
                label: Text(_selectedSubcategory!),
                onDeleted: () {
                  setState(() {
                    _selectedSubcategory = null;
                    _filterProducts();
                  });
                },
                deleteIcon: const Icon(Icons.close, size: 16),
                backgroundColor: Colors.indigo.withValues(alpha: 0.15),
                side: BorderSide.none,
              ),
            ),

          ..._selectedSizes.map((size) => Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Chip(
                  avatar: const Icon(Icons.straighten, size: 16, color: AppColors.blue),
                  label: Text(size),
                  onDeleted: () => _toggleSize(size),
                  deleteIcon: const Icon(Icons.close, size: 16),
                  backgroundColor: Colors.blue.withValues(alpha: 0.15),
                  side: BorderSide.none,
                ),
              )),

          if (_inStockOnly)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Chip(
                avatar: const Icon(Icons.inventory_2_outlined, size: 16, color: AppColors.green),
                label: const Text('In Stock Only'),
                onDeleted: () {
                  setState(() {
                    _inStockOnly = false;
                    _filterProducts();
                  });
                },
                deleteIcon: const Icon(Icons.close, size: 16),
                backgroundColor: Colors.green.withValues(alpha: 0.15),
                side: BorderSide.none,
              ),
            ),

          if (_lowStockOnly)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Chip(
                avatar: const Icon(Icons.warning_amber_rounded, size: 16, color: AppColors.stockLow),
                label: const Text('Low Stock'),
                onDeleted: () {
                  setState(() {
                    _lowStockOnly = false;
                    _filterProducts();
                  });
                },
                deleteIcon: const Icon(Icons.close, size: 16),
                backgroundColor: Colors.orange.withValues(alpha: 0.15),
                side: BorderSide.none,
              ),
            ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _buildSortMenuItem(
      String value,
      ProductSortOption option,
      ) {
    final isSelected = _currentSortOption == option;
    return PopupMenuItem(
      value: 'sort_$value',
      child: Row(
        children: [
          Icon(
            _getSortOptionIcon(option),
            size: 20,
            color: isSelected ? AppColors.blue : AppColors.textMuted,
          ),
          const SizedBox(width: 12),
          Text(
            _getSortOptionLabel(option),
            style: TextStyle(
              color: isSelected ? AppColors.blue : null,
              fontWeight: isSelected ? FontWeight.bold : null,
            ),
          ),
        ],
      ),
    );
  }

  // Finds a product by id in the currently loaded catalog, or null if it's
  // been removed/not yet loaded.
  Product? _findProductById(String id) {
    for (final p in _allProducts) {
      if (p.id == id) return p;
    }
    return null;
  }

  // Vertical rail (desktop/tablet): a fast, always-visible way to switch
  // between the shop's top-selling pipe types without opening the general
  // Filters sheet. Tapping the active category again clears it.
  Widget _buildQuickCategoryRail() {
    return Container(
      width: 88,
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(right: BorderSide(color: AppColors.border)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 10),
      child: Column(
        children: [
          for (final category in _quickCategories) ...[
            _buildQuickCategoryButton(category),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }

  // Same categories, laid out as a horizontal bar — used on mobile where
  // there isn't room for a permanent side rail.
  Widget _buildQuickCategoryBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          for (final category in _quickCategories) ...[
            Expanded(child: _buildQuickCategoryButton(category)),
            if (category != _quickCategories.last) const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildQuickCategoryButton(String category) {
    final color = _getCategoryColor(category);
    final selected = _quickCategory == category;
    // Same tile as the Products page: white, filling with the category
    // colour when picked.
    return AnimatedContainer(
      duration: AppMotion.fast,
      curve: AppMotion.curve,
      decoration: BoxDecoration(
        color: selected ? color : Colors.white,
        borderRadius: BorderRadius.circular(AppRadii.card),
        border: Border.all(color: selected ? color : AppColors.border),
        boxShadow: selected
            ? [
                BoxShadow(
                  color: color.withValues(alpha: 0.35),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ]
            : AppShadows.card,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadii.card),
        onTap: () => _setQuickCategory(category),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.plumbing,
                  color: selected ? Colors.white : color, size: 20),
              const SizedBox(height: 4),
              Text(
                category,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: selected ? Colors.white : AppColors.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Replaces the normal grid while a quick category is active: a row of
  // sizes for that category, then matching items in compact cells once a
  // size is picked. Ordering within results is a placeholder for now.
  Widget _buildQuickGrid() {
    final sizes = _quickAvailableSizes();
    final products = _quickFilteredProducts();
    final highlighted = highlightIndexFor(products.length);
    final color = _getCategoryColor(_quickCategory!);
    final label = _quickCategory == 'GI' && _quickGiType != null
        ? '$_quickCategory $_quickGiType'
        : _quickCategory;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_quickCategory == 'GI')
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Row(
              children: [
                for (final type in const ['Fitting', 'Nipple']) ...[
                  ChoiceChip(
                    label: Text(type),
                    selected: _quickGiType == type,
                    onSelected: (_) => _setQuickGiType(type),
                    selectedColor: color.withValues(alpha: 0.2),
                    labelStyle: TextStyle(
                      color: _quickGiType == type ? color : AppColors.navy,
                      fontWeight: _quickGiType == type
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final size in sizes)
                ChoiceChip(
                  label: Text(size),
                  selected: _quickSize == size,
                  onSelected: (_) =>
                      _setQuickSize(_quickSize == size ? null : size),
                  selectedColor: color.withValues(alpha: 0.2),
                  labelStyle: TextStyle(
                    color: _quickSize == size ? color : AppColors.navy,
                    fontWeight:
                        _quickSize == size ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: (_quickSize == null && _searchQuery.isEmpty)
              ? Center(
                  child: Text(
                    'Pick a size or search to see $label items',
                    style: TextStyle(color: AppColors.textMuted),
                  ),
                )
              : products.isEmpty
                  ? Center(
                      child: Text(
                        _searchQuery.isNotEmpty
                            ? 'No $label items match "${_searchController.text}"'
                            : 'No $label items in $_quickSize',
                        style: TextStyle(color: AppColors.textMuted),
                      ),
                    )
                  : GridView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: _isDesktop ? 8 : (_isTablet ? 6 : 4),
                        childAspectRatio: 0.85,
                        crossAxisSpacing: 8,
                        mainAxisSpacing: 8,
                      ),
                      itemCount: products.length,
                      itemBuilder: (context, index) {
                        final product = products[index];
                        final on = index == highlighted;
                        return keyboardHighlight(
                          key: on ? highlightKey : null,
                          on: on,
                          radius: 10,
                          child: _QuickProductCell(
                            product: product,
                            isInCart: _isProductInCart(product.id),
                            quantity: _cartQuantityForProduct(product.id),
                            price: _listPriceOf(product),
                            onTap: () => _showQuantityDialog(product),
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  Widget _buildProductGrid() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_quickCategory != null) {
      return _buildQuickGrid();
    }

    if (_filteredProducts.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.search_off, size: 64, color: AppColors.textMuted),
            const SizedBox(height: 16),
            Text(
              'No products found',
              style: TextStyle(fontSize: 16, color: AppColors.textMuted),
            ),
            if (_searchQuery.isNotEmpty) ...[
              const SizedBox(height: 8),
              TextButton(
                onPressed: () {
                  _searchController.clear();
                },
                child: const Text('Clear search'),
              ),
            ],
          ],
        ),
      );
    }

    final highlighted = highlightIndexFor(_filteredProducts.length);
    return GridView.builder(
      padding: const EdgeInsets.all(12),
      // Compact tiles — many to a screen, name and size easy to read.
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 240,
        mainAxisExtent: 76,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
      ),
      itemCount: _filteredProducts.length,
      itemBuilder: (context, index) {
        final product = _filteredProducts[index];
        final isSelected = _isProductInCart(product.id);
        final quantity = _cartQuantityForProduct(product.id);

        final on = index == highlighted;
        return keyboardHighlight(
          key: on ? highlightKey : null,
          on: on,
          child: _ProductCard(
          product: product,
          isSelected: isSelected,
          quantity: quantity,
          isWholesale: _isWholesale,
          onTap: () => _showQuantityDialog(product),
          onLongPress: () => _showProductMenu(product),
          showPurchasePrice: showPurchasePrices,
          showSalesInfo: true,
          ),
        );
      },
    );
  }

  Widget _buildDesktopCart() {
    return Column(
      children: [
        // Cart header
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border(
              bottom: BorderSide(color: AppColors.border),
            ),
          ),
          child: Row(
            children: [
              const Icon(Icons.shopping_cart, size: 20),
              const SizedBox(width: 8),
              Text(
                'Cart ($_totalItemsInCart)',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const Spacer(),
              if (_totalItemsInCart > 0)
                TextButton(
                  onPressed: () {
                    setState(() {
                      _selectedQuantities.clear();
                      _customPrices.clear();
                      _clearDiscount();
                      _perFootItems.clear();
                      _lineColorCode.clear();
                      _lineTintPrice.clear();
                      _lineTintUnits.clear();
                      _cartItemOrder.clear();
                      _lineProductId.clear();
                      _lineNameOverride.clear();
                      _customItems.clear();
                      _customItemOrder.clear();
                      _cartSearchController.clear();
                    });
                  },
                  child: const Text(
                    'Clear All',
                    style: TextStyle(color: AppColors.stockOut),
                  ),
                ),
            ],
          ),
        ),

        _buildUndoBar(),

        // Add custom item button
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border(
              bottom: BorderSide(color: AppColors.border),
            ),
          ),
          child: SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _showAddCustomItemDialog,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('Add Custom Item'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ),
        ),

        // Cart search field
        if (_totalItemsInCart > 0)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(
                bottom: BorderSide(color: AppColors.border),
              ),
            ),
            child: TextField(
              controller: _cartSearchController,
              decoration: InputDecoration(
                hintText: 'Search in cart...',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _cartSearchController.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () => _cartSearchController.clear(),
                      )
                    : null,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
                filled: true,
                fillColor: AppColors.page,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                isDense: true,
              ),
            ),
          ),

        // Cart items (in order)
        Expanded(
          child: _totalItemsInCart == 0
              ? Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.shopping_cart_outlined,
                    size: 64,
                    color: AppColors.textMuted),
                const SizedBox(height: 16),
                Text(
                  'Cart is empty',
                  style: TextStyle(
                    fontSize: 16,
                    color: AppColors.textMuted,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Click on products or add custom items',
                  style: TextStyle(
                    fontSize: 14,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ),
          )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    _buildCartItemsGrid([
                      // Regular products — one _CartItem per cart *line*, so
                      // the same product bought in more than one line (e.g.
                      // topped up later) shows as separate cards.
                      for (int i = 0; i < _filteredCartLines.length; i++)
                        keyboardHighlight(
                          key: isCartPicked(_filteredCartLines[i].lineKey)
                              ? cartPickKey
                              : null,
                          on: isCartPicked(_filteredCartLines[i].lineKey),
                          radius: 12,
                          child: _CartItem(
                          product: _filteredCartLines[i].product,
                          quantity: _filteredCartLines[i].quantity,
                          price: _filteredCartLines[i].basePrice,
                          discountedPrice: _filteredCartLines[i].originalPrice != null
                              ? _filteredCartLines[i].price
                              : null,
                          discountExempt: _discountAmount > 0 &&
                              _isDiscountExempt(_filteredCartLines[i]),
                          onQuantityChanged: (qty) =>
                              _updateQuantity(_filteredCartLines[i].lineKey, qty),
                          onPriceChanged: (price) =>
                              _updatePrice(_filteredCartLines[i].lineKey, price),
                          onRemove: () => _removeFromCart(_filteredCartLines[i].lineKey),
                          onEdit: () => _showEditLineDialog(_filteredCartLines[i].lineKey),
                          minimumPrice: _getMinimumPrice(
                              _filteredCartLines[i].product, _filteredCartLines[i].isPerFoot),
                          isPerFoot: _filteredCartLines[i].isPerFoot,
                          itemNumber: i + 1,
                          nameOverride: _filteredCartLines[i].nameOverride,
                          colorCode: _filteredCartLines[i].colorCode,
                          stockShortBy:
                              _stockShortfall(_filteredCartLines[i].product.id),
                        ),
                        ),
                      // Custom items
                      for (int i = 0; i < _customItemOrder.length; i++)
                        if (_customItems[_customItemOrder[i]] != null)
                          _CustomCartItem(
                            customItem: _customItems[_customItemOrder[i]]!,
                            itemNumber: _filteredCartLines.length + i + 1,
                            onRemove: () => _removeCustomItem(_customItemOrder[i]),
                            onQuantityChanged: (qty) => _updateCustomItem(_customItemOrder[i], quantity: qty),
                            onAmountChanged: (amount) => _updateCustomItem(_customItemOrder[i], amount: amount),
                          ),
                    ]),
                    // Payment/buyer/mock/notes — scrolls together with the
                    // cart items instead of being pinned outside the
                    // Expanded, so an expanded margin/buyer section can't
                    // overflow past the bottom of the panel.
                    _buildSaleDetailsCard(backgroundColor: Colors.white),
                  ],
                ),
        ),

        // Total and action buttons — pinned footer, always visible
        if (_totalItemsInCart > 0) ...[
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.05),
                  blurRadius: 10,
                  offset: const Offset(0, -2),
                ),
              ],
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Total Amount',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 4),
                        _buildUpiButton(),
                      ],
                    ),
                    Text(
                      '₹${_totalAmount.toStringAsFixed(2)}',
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        color: AppColors.blue,
                      ),
                    ),
                  ],
                ),
                _buildDiscountField(),
                _buildMarginSectionToggle(),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _showPreviewChoice,
                        icon: const Icon(Icons.receipt_long),
                        label: const Text('Preview'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.all(12),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    // A quote only: saved under Estimates, stock untouched.
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _isSaving
                            ? null
                            : () => _showBillPreview(isEstimate: true),
                        icon: const Icon(Icons.request_quote_outlined),
                        label: Text(_editingEstimate != null
                            ? 'Update ${_editingEstimate!.label}'
                            : 'Estimate'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.all(12),
                          foregroundColor: const Color(0xFF7C4DFF),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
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
                            : const Icon(Icons.check),
                        label: Text(_isSaving ? 'Processing...' : 'Complete Sale'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.all(12),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCartBottomSheet() {
    return StatefulBuilder(
      builder: (BuildContext context, StateSetter setModalState) {
        return DraggableScrollableSheet(
          initialChildSize: 0.9,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          builder: (context, scrollController) {
            return Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              child: Column(
                children: [
                  // Handle bar
                  Container(
                    margin: const EdgeInsets.symmetric(vertical: 12),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.border,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),

                  // Header
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Cart ($_totalItemsInCart items)',
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),

                  const Divider(height: 1),

                  _buildUndoBar(afterChange: () => setModalState(() {})),

                  // Add custom item button
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(context);
                          _showAddCustomItemDialog();
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('Add Custom Item'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                      ),
                    ),
                  ),

                  // Cart search field
                  if (_totalItemsInCart > 0)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: TextField(
                        controller: _cartSearchController,
                        decoration: InputDecoration(
                          hintText: 'Search in cart...',
                          prefixIcon: const Icon(Icons.search, size: 20),
                          suffixIcon: _cartSearchController.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 18),
                                  onPressed: () => _cartSearchController.clear(),
                                )
                              : null,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide.none,
                          ),
                          filled: true,
                          fillColor: AppColors.page,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          isDense: true,
                        ),
                      ),
                    ),

                  // Cart items
                  Expanded(
                    child: _totalItemsInCart == 0
                        ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.shopping_cart_outlined,
                              size: 64, color: AppColors.textMuted),
                          const SizedBox(height: 16),
                          Text(
                            'Cart is empty',
                            style: TextStyle(
                                fontSize: 16, color: AppColors.textMuted),
                          ),
                        ],
                      ),
                    )
                        : ListView(
                            controller: scrollController,
                            padding: const EdgeInsets.all(16),
                            children: [
                              _buildCartItemsGrid([
                                // Regular products — one _CartItem per cart
                                // *line*, so a product bought in more than
                                // one line shows as separate cards.
                                for (int i = 0; i < _filteredCartLines.length; i++)
                                  _CartItem(
                                    product: _filteredCartLines[i].product,
                                    quantity: _filteredCartLines[i].quantity,
                                    price: _filteredCartLines[i].basePrice,
                                    discountedPrice:
                                        _filteredCartLines[i].originalPrice != null
                                            ? _filteredCartLines[i].price
                                            : null,
                                    discountExempt: _discountAmount > 0 &&
                                        _isDiscountExempt(_filteredCartLines[i]),
                                    onQuantityChanged: (qty) {
                                      setState(() =>
                                          _updateQuantity(_filteredCartLines[i].lineKey, qty));
                                      setModalState(() {});
                                    },
                                    onPriceChanged: (price) {
                                      setState(() =>
                                          _updatePrice(_filteredCartLines[i].lineKey, price));
                                      setModalState(() {});
                                    },
                                    onRemove: () {
                                      setState(() =>
                                          _removeFromCart(_filteredCartLines[i].lineKey));
                                      setModalState(() {});
                                    },
                                    onEdit: () {
                                      final lineKey = _filteredCartLines[i].lineKey;
                                      Navigator.pop(context);
                                      _showEditLineDialog(lineKey);
                                    },
                                    minimumPrice: _getMinimumPrice(_filteredCartLines[i].product,
                                        _filteredCartLines[i].isPerFoot),
                                    isPerFoot: _filteredCartLines[i].isPerFoot,
                                    itemNumber: i + 1,
                                    nameOverride: _filteredCartLines[i].nameOverride,
                                    colorCode: _filteredCartLines[i].colorCode,
                                    stockShortBy:
                                        _stockShortfall(_filteredCartLines[i].product.id),
                                  ),
                                // Custom items
                                for (int i = 0; i < _customItemOrder.length; i++)
                                  if (_customItems[_customItemOrder[i]] != null)
                                    _CustomCartItem(
                                      customItem: _customItems[_customItemOrder[i]]!,
                                      itemNumber: _filteredCartLines.length + i + 1,
                                      onRemove: () {
                                        setState(() => _removeCustomItem(_customItemOrder[i]));
                                        setModalState(() {});
                                      },
                                      onQuantityChanged: (qty) {
                                        setState(() => _updateCustomItem(_customItemOrder[i], quantity: qty));
                                        setModalState(() {});
                                      },
                                      onAmountChanged: (amount) {
                                        setState(() => _updateCustomItem(_customItemOrder[i], amount: amount));
                                        setModalState(() {});
                                      },
                                    ),
                              ]),
                              // Payment/buyer/mock/notes — scrolls with the
                              // cart items instead of being pinned outside
                              // the Expanded, so an expanded margin/buyer
                              // section can't overflow past the sheet.
                              _buildSaleDetailsCard(
                                backgroundColor: AppColors.page,
                                afterChange: () => setModalState(() {}),
                              ),
                            ],
                          ),
                  ),

                  // Total and action buttons — pinned footer, always visible
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.05),
                          blurRadius: 10,
                          offset: const Offset(0, -2),
                        ),
                      ],
                    ),
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text(
                                  'Total Amount',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                _buildUpiButton(),
                              ],
                            ),
                            Text(
                              '₹${_totalAmount.toStringAsFixed(2)}',
                              style: const TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.bold,
                                color: AppColors.blue,
                              ),
                            ),
                          ],
                        ),
                        _buildDiscountField(
                          afterChange: () => setModalState(() {}),
                        ),
                        _buildMarginSectionToggle(
                          afterChange: () => setModalState(() {}),
                        ),
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: () {
                                  Navigator.pop(context);
                                  _showPreviewChoice();
                                },
                                icon: const Icon(Icons.receipt_long),
                                label: const Text('Preview'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.all(12),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            // A quote only: saved under Estimates, stock
                            // untouched.
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _isSaving
                                    ? null
                                    : () {
                                        Navigator.pop(context);
                                        _showBillPreview(isEstimate: true);
                                      },
                                icon: const Icon(Icons.request_quote_outlined),
                                label: Text(_editingEstimate != null
                            ? 'Update ${_editingEstimate!.label}'
                            : 'Estimate'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.all(12),
                                  foregroundColor: const Color(0xFF7C4DFF),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: FilledButton.icon(
                                onPressed: _isSaving ? null : () {
                                  Navigator.pop(context);
                                  _completeSale();
                                },
                                icon: _isSaving
                                    ? const SizedBox(
                                  height: 20,
                                  width: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                                    : const Icon(Icons.check),
                                label: Text(_isSaving ? 'Processing...' : 'Complete Sale'),
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.all(12),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildMobileBottomBar() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 10,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: SafeArea(
        child: Row(
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$_totalItemsInCart items',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                  ),
                  Text(
                    '₹${_totalAmount.toStringAsFixed(2)}',
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
            _buildUpiButton(compact: true),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (_) => _buildCartBottomSheet(),
                );
              },
              child: const Text('View Cart'),
            ),
          ],
        ),
      ),
    );
  }

  /// Shown when the cart has items whose quantity exceeds the product's
  /// recorded stock (typically because the real stock was never updated
  /// after a restock). Lets the user correct each product's stock right
  /// here — writing it to Firestore and to [_allProducts] — without losing
  /// the cart, then continue with whatever action triggered the check.
  /// Returns true once every product has been fixed, false if cancelled.
  Future<bool> _resolveInsufficientStock(List<Product> insufficientProducts) async {
    final controllers = {
      for (final product in insufficientProducts)
        product.id: TextEditingController(
          // Suggest the total cart quantity for this product across every
          // line (a customer's repeat visits can add up to more than any
          // single line), not just one line's own quantity.
          text: formatQty(_cartQuantityForProduct(product.id)),
        ),
    };
    bool isSaving = false;

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: const Text('Insufficient Stock'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Update the real stock below, then continue — your cart won't be lost.",
                      style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                    ),
                    const SizedBox(height: 16),
                    for (final product in insufficientProducts) ...[
                      Text(
                        '${product.name} (${product.size})',
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                      ),
                      Text(
                        'Currently ${formatQty(product.stock)} in stock · cart needs '
                        '${formatQty(_cartQuantityForProduct(product.id))}',
                        style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                      ),
                      const SizedBox(height: 6),
                      TextField(
                        controller: controllers[product.id],
                        keyboardType: qtyKeyboard(product.isSoldByWeight),
                        inputFormatters: product.isSoldByWeight
                            ? qtyInputFormatters(true)
                            : [FilteringTextInputFormatter.digitsOnly],
                        decoration: InputDecoration(
                          labelText: 'New stock',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isSaving ? null : () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  onPressed: isSaving
                      ? null
                      : () async {
                          setDialogState(() => isSaving = true);
                          try {
                            for (final product in insufficientProducts) {
                              final newStock = parseQty(controllers[product.id]!.text);
                              if (newStock == null || newStock < 0) {
                                throw Exception('Enter a valid stock number for ${product.name}');
                              }
                              final updated = product.copyWith(stock: newStock);
                              await _firebaseService.updateProduct(updated);
                              final index = _allProducts.indexWhere((p) => p.id == product.id);
                              if (index != -1) _allProducts[index] = updated;
                            }
                            if (dialogContext.mounted) Navigator.pop(dialogContext, true);
                          } catch (e) {
                            setDialogState(() => isSaving = false);
                            if (dialogContext.mounted) {
                              ScaffoldMessenger.of(dialogContext).showSnackBar(
                                SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.stockOut),
                              );
                            }
                          }
                        },
                  icon: isSaving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.check),
                  label: Text(isSaving ? 'Saving...' : 'Save & Continue'),
                ),
              ],
            );
          },
        );
      },
    );

    for (final controller in controllers.values) {
      controller.dispose();
    }

    return result ?? false;
  }

  /// Lets the user pick between previewing a real bill (which can go on to
  /// complete the sale) and generating a price estimate for a customer who
  /// hasn't committed to buy yet — same cart, same printed format, but an
  /// estimate never records a sale or touches stock.
  Future<void> _showPreviewChoice() async {
    if (_selectedQuantities.isEmpty && _customItems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select at least one product or add a custom item')),
      );
      return;
    }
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
              ListTile(
                autofocus: true,
                leading: const Icon(Icons.receipt_long_outlined),
                title: const Text('Preview Bill'),
                subtitle: const Text('Can be completed as a sale'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showBillPreview();
                },
              ),
              ListTile(
                leading: const Icon(Icons.request_quote_outlined),
                title: const Text('Generate Estimate'),
                subtitle: const Text('Just a price quote — no sale recorded'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showBillPreview(isEstimate: true);
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showBillPreview({bool isEstimate = false}) async {
    if (_selectedQuantities.isEmpty && _customItems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select at least one product or add a custom item')),
      );
      return;
    }

    // A real bill checks stock (with the inline fix for "forgot to update
    // stock after a restock"). An estimate is only a quote, so it skips the
    // check; short items are flagged on the estimate preview instead.
    if (!isEstimate) {
      final insufficientProducts = _insufficientProducts();
      if (insufficientProducts.isNotEmpty) {
        final resolved = await _resolveInsufficientStock(insufficientProducts);
        if (!resolved || !mounted) return;
        setState(() {}); // refresh product grid with the corrected stock
      }
    }

    // Prepare data for bill preview, in cart order — each cart line becomes
    // its own BillLineItem, so a product bought in more than one line shows
    // as separate rows on the printed bill.
    final lineItems = _cartLines
        .map((line) => BillLineItem(
              product: line.product,
              quantity: line.quantity,
              price: line.price,
              originalPrice: line.originalPrice,
              isPerFoot: line.isPerFoot,
              unitCost: _lineUnitCost(line),
              stockUnits: _stockUnitsFor(line.product, line.quantity, line.isPerFoot),
              colorCode: line.colorCode,
              tintPrice: line.tintPrice,
              tintCost: line.tintCost,
              tintUnits: line.tintUnits,
              tintProductId: line.tintUnits == null
                  ? null
                  : findTintProduct(_allProducts)?.id,
              // A renamed line only ever shows on the Estimate — a real
              // Bill/Invoice always prints the product's actual name.
              displayName: isEstimate ? line.nameOverride : null,
            ))
        .toList();

    // Navigate to bill preview
    Sale? savedSale;
    String? convertFromEstimateId;
    var convertToSale = false;
    var estimateUpdated = false;
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => BillPreviewScreen(
          lineItems: lineItems,
          paymentMethod: _paymentMethod,
          notes: _notesController.text.trim().isEmpty
              ? null
              : _notesController.text.trim(),
          isMock: _isMockSale,
          isWholesale: _isWholesale,
          partyId: _party?.id,
          referrerId: _referrer?.id,
          referrerName: _referrer?.name,
          referrerIncentive:
              _referrer == null ? null : parseIncentive(_incentiveController),
          buyerName: _buyerNameController.text.trim().isEmpty
              ? null
              : _buyerNameController.text.trim(),
          buyerPhone: _buyerPhoneController.text.trim().isEmpty
              ? null
              : _buyerPhoneController.text.trim(),
          buyerAddress: _buyerAddressController.text.trim().isEmpty
              ? null
              : _buyerAddressController.text.trim(),
          initialPayment: _paymentMethod == 'Credit'
              ? (double.tryParse(_creditPaidController.text) ?? 0)
              : 0,
          discountAmount: _appliedDiscount > 0 ? _discountAmount : null,
          isEstimate: isEstimate,
          onSaleSaved: (sale) => savedSale = sale,
          editingEstimate: isEstimate ? _editingEstimate : null,
          onEstimateSaved: isEstimate && _editingEstimate != null
              ? (_) => estimateUpdated = true
              : null,
          onConvertToSale: isEstimate
              ? (estimateId) {
                  convertToSale = true;
                  convertFromEstimateId = estimateId;
                }
              : null,
        ),
      ),
    );

    // Edited estimate saved: done here — clear the cart and go back to
    // the Estimates list.
    if (estimateUpdated && !convertToSale && mounted) {
      setState(_resetCartState);
      Navigator.pop(context);
      return;
    }

    // "Convert to Sale" on the estimate: the cart still holds its items, so
    // go straight to the bill (stock is checked and taken off only when
    // that sale is completed), and mark the estimate as sold then.
    if (convertToSale && mounted) {
      if (convertFromEstimateId != null) {
        setState(() => _sourceEstimateId = convertFromEstimateId);
      }
      await _showBillPreview();
      return;
    }

    // If sale was completed successfully, clear the form
    if (result == true && mounted) {
      final ledgerParty = _isMockSale ? null : _party;
      _markEstimateConverted(wasMock: _isMockSale);
      setState(() {
        _selectedQuantities.clear();
        _customPrices.clear();
        _clearDiscount();
        _perFootItems.clear();
        _lineColorCode.clear();
        _lineTintPrice.clear();
        _lineTintUnits.clear();
        _cartItemOrder.clear();
        _lineProductId.clear();
        _lineNameOverride.clear();
        _customItems.clear();
        _customItemOrder.clear();
        _notesController.clear();
        _searchController.clear();
        _cartSearchController.clear();
        _buyerNameController.clear();
        _buyerPhoneController.clear();
        _buyerAddressController.clear();
        _creditPaidController.clear();
        _incentiveController.clear();
        _isMockSale = false;
        _isWholesale = false;
        _party = null;
        _referrer = null;
        _discountPercent = 0;
      });

      // Refresh products to get updated stock
      await _loadProducts();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          _saleDoneSnackBar(
            savedSale == null
                ? '✅ Sale completed successfully!'
                : '✅ Sale #${savedSale!.invoiceNumber} completed!',
            savedSale,
            ledgerParty,
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    // Save the bill in progress straight away — the timer won't get to.
    if (_draftReady) {
      _draftTimer?.cancel();
      _draftService.setDraft(_cartIsEmpty ? null : _cartSnapshot());
    }
    _draftTimer?.cancel();
    _buyerNameFocus.dispose();
    _buyerPhoneFocus.dispose();
    disposeSaleKeyboard();
    _discountFocus.dispose();
    _searchController.dispose();
    _discountController.dispose();
    _notesController.dispose();
    _cartSearchController.dispose();
    _buyerNameController.dispose();
    _buyerPhoneController.dispose();
    _buyerAddressController.dispose();
    _creditPaidController.dispose();
    _incentiveController.dispose();
    super.dispose();
  }
}

// Compact horizontal card used by suggestion strips (similar items,
// frequently bought together) — narrower than _ProductCard since it scrolls
// horizontally in a fixed-height row rather than sitting in the main grid.
// Compact grid cell for the quick category picker — denser than
// _ProductCard since the size is already fixed by the size-chip selection,
// so there's less to show per item.
class _QuickProductCell extends StatelessWidget {
  final Product product;
  final bool isInCart;
  final double quantity;
  final double price;
  final VoidCallback onTap;

  const _QuickProductCell({
    required this.product,
    required this.isInCart,
    required this.quantity,
    required this.price,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isOutOfStock = product.stock == 0;

    return Card(
      elevation: isInCart ? 3 : 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: isInCart ? AppColors.blue : AppColors.border,
          width: isInCart ? 2 : 1,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: _buildThumbnail()),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.name,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          isOutOfStock
                              ? 'Out of stock'
                              : '₹${price.toStringAsFixed(0)}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: isOutOfStock ? AppColors.stockOut : AppColors.green,
                          ),
                        ),
                      ),
                      if (isInCart)
                        Text(
                          '×${formatQty(quantity)}',
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: AppColors.blue,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildThumbnail() {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.page,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(10),
          topRight: Radius.circular(10),
        ),
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(10),
          topRight: Radius.circular(10),
        ),
        child: product.imageBase64 != null
            ? Image.memory(
                base64Decode(product.imageBase64!),
                fit: BoxFit.cover,
                width: double.infinity,
                errorBuilder: (context, error, stackTrace) => Center(
                  child: Icon(Icons.inventory_2_outlined,
                      size: 22, color: AppColors.textMuted),
                ),
              )
            : Center(
                child: Icon(Icons.inventory_2_outlined,
                    size: 22, color: AppColors.textMuted),
              ),
      ),
    );
  }
}

// Product Card Widget
class _ProductCard extends StatelessWidget {
  final Product product;
  final bool isSelected;
  final double quantity;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool showPurchasePrice;
  final bool showSalesInfo;
  final bool isWholesale;

  const _ProductCard({
    required this.product,
    required this.isSelected,
    required this.quantity,
    required this.onTap,
    this.onLongPress,
    this.isWholesale = false,
    this.showPurchasePrice = false,
    this.showSalesInfo = false,
  });

  /// Get category color based on category name
  Color getCategoryColor(String category) => AppColors.category(category);


  /// Get text color for category chip
  Color getCategoryTextColor(String category) => Colors.white;


  @override
  Widget build(BuildContext context) {
    final isOutOfStock = product.stock <= 0;
    final isLowStock = !isOutOfStock && product.stock < 5;
    final price =
        isWholesale ? product.effectiveWholesalePrice : product.salePrice;
    final codes = product.discountReceived != null &&
            product.sellingDiscount != null
        ? '${product.discountReceived}/${product.sellingDiscount}'
        : (product.margin?.toString() ?? '');

    return HoverCard(
      padding: EdgeInsets.zero,
      clip: true,
      borderWidth: isSelected ? 2 : 1,
      borderColor: isSelected
          ? AppColors.blue
          : isOutOfStock
              ? AppColors.stockOut.withValues(alpha: 0.45)
              : null,
      color: isSelected ? AppColors.blueTint : null,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          // Tapping while out of stock still opens the quantity dialog —
          // it routes into the insufficient-stock fix flow instead of a dead tap.
          onTap: onTap,
          // Long-press (right-click on desktop): pin to the quick-add row.
          onLongPress: onLongPress,
          onSecondaryTap: onLongPress,
          borderRadius: BorderRadius.circular(AppRadii.card),
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Row(
              children: [
                // Thumbnail, with the quantity in the cart on it.
                SizedBox(
                  width: 44,
                  height: 44,
                  child: Stack(
                    children: [
                      Positioned.fill(child: _buildImage()),
                      if (isSelected && quantity > 0)
                        Positioned(
                          right: 0,
                          top: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 1),
                            decoration: BoxDecoration(
                              color: AppColors.blue,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '×${formatQty(quantity)}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        product.name,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                          height: 1.15,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              product.size,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: AppColors.navy,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if ((product.rack ?? '').isNotEmpty) ...[
                            const SizedBox(width: 4),
                            RackTag(product.rack!, fontSize: 9),
                          ],
                          const SizedBox(width: 6),
                          Text(
                            isOutOfStock
                                ? 'Out'
                                : isLowStock
                                    ? 'Low ${formatQty(product.stock)}'
                                    : formatQty(product.stock),
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: isOutOfStock || isLowStock
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                              color: isOutOfStock
                                  ? AppColors.stockOut
                                  : isLowStock
                                      ? AppColors.stockLow
                                      : AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      '₹${price.toStringAsFixed(0)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: isWholesale
                            ? const Color(0xFF7C4DFF)
                            : AppColors.blue,
                      ),
                    ),
                    if (showPurchasePrice)
                      Text(
                        (product.purchasePrice / 9).toStringAsFixed(0),
                        style: const TextStyle(
                            fontSize: 10, color: AppColors.textMuted),
                      ),
                    if (codes.isNotEmpty)
                      Text(
                        codes,
                        style: const TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF7C4DFF)),
                      ),
                    if (showSalesInfo && product.totalSold > 0)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.local_fire_department,
                              size: 10, color: Color(0xFFD97706)),
                          Text(
                            formatQty(product.totalSold),
                            style: const TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFD97706)),
                          ),
                        ],
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildImage() {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.page,
        borderRadius: BorderRadius.circular(8),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: product.imageBase64 != null
            ? Image.memory(
          base64Decode(product.imageBase64!),
          fit: BoxFit.cover,
          width: double.infinity,
          // Shown tiny — decode it tiny too.
          cacheWidth: 120,
          errorBuilder: (context, error, stackTrace) {
            return _buildPlaceholder();
          },
        )
            : _buildPlaceholder(),
      ),
    );
  }

  Widget _buildPlaceholder() {
    return Center(
      child: Icon(
        Icons.inventory_2_outlined,
        size: 20,
        color: AppColors.textMuted,
      ),
    );
  }

}

/// Rupees for a cart field: "45", or "45.50" when there are paise.
String _moneyText(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

/// A small boxed number field for a cart line (quantity or price).
class _LineField extends StatelessWidget {
  final TextEditingController controller;
  final double width;
  final String? prefix;
  final String? suffix;
  final TextInputType keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final ValueChanged<String> onChanged;

  const _LineField({
    required this.controller,
    required this.width,
    required this.onChanged,
    this.prefix,
    this.suffix,
    this.keyboardType = const TextInputType.numberWithOptions(decimal: true),
    this.inputFormatters,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: 32,
      child: TextField(
        controller: controller,
        keyboardType: keyboardType,
        inputFormatters: inputFormatters,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        onTap: () => controller.selection = TextSelection(
            baseOffset: 0, extentOffset: controller.text.length),
        decoration: InputDecoration(
          prefixText: prefix,
          suffixText: suffix,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        ),
        onChanged: onChanged,
      ),
    );
  }
}

/// − / + button for a cart line.
class _StepButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;

  const _StepButton(this.icon, this.onPressed);

  @override
  Widget build(BuildContext context) {
    return ExcludeFocus(
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        padding: EdgeInsets.zero,
      ),
    );
  }
}

/// Number circle at the start of a cart line.
Widget _lineNumber(int n, {Color color = AppColors.blue, Color? background}) =>
    Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: background ?? AppColors.blueTint,
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text('$n',
          style: TextStyle(
              fontSize: 10, fontWeight: FontWeight.bold, color: color)),
    );

/// Small tag on a cart line ("PER FOOT", "LOOSE KG").
Widget _lineTag(String text, Color color) => Container(
      margin: const EdgeInsets.only(left: 4),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text,
          style: TextStyle(
              fontSize: 8, fontWeight: FontWeight.bold, color: color)),
    );

// Cart Item Widget with improved controls
class _CartItem extends StatefulWidget {
  final Product product;
  final double quantity;
  final double price;
  final Function(double) onQuantityChanged;
  final Function(double) onPriceChanged;
  final VoidCallback onRemove;
  final VoidCallback onEdit;
  final double minimumPrice;
  final bool isPerFoot;
  final int itemNumber;

  /// The rate after the cart discount, when this line is discounted —
  /// [price] stays the editable pre-discount rate.
  final double? discountedPrice;

  /// A cart discount is on but skips this line (PPR pipe).
  final bool discountExempt;

  /// Custom name set for this line — see [_lineNameOverride]. Only shown
  /// here as a hint that this line will print differently on an Estimate;
  /// the real product name below it is unaffected.
  final String? nameOverride;

  /// Shade of a tinted paint bucket, shown after its name.
  final String? colorCode;

  /// Stock units the cart needs beyond what is in stock for this product
  /// (0 = enough). Shown as a "needs restock" warning on the line.
  final double stockShortBy;

  const _CartItem({
    this.stockShortBy = 0,
    required this.product,
    required this.quantity,
    required this.price,
    required this.onQuantityChanged,
    required this.onPriceChanged,
    required this.onRemove,
    required this.onEdit,
    required this.minimumPrice,
    this.isPerFoot = false,
    required this.itemNumber,
    this.nameOverride,
    this.colorCode,
    this.discountedPrice,
    this.discountExempt = false,
  });

  @override
  State<_CartItem> createState() => _CartItemState();
}

class _CartItemState extends State<_CartItem> {
  late final TextEditingController _priceController;
  late final TextEditingController _qtyController;

  @override
  void initState() {
    super.initState();
    _priceController = TextEditingController(text: _moneyText(widget.price));
    _qtyController = TextEditingController(text: formatQty(widget.quantity));
  }

  @override
  void didUpdateWidget(_CartItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Only rewrite a field when its value really changed elsewhere, so
    // typing "12." isn't cut back to "12" mid-way.
    if (double.tryParse(_priceController.text) != widget.price) {
      _priceController.text = _moneyText(widget.price);
    }
    if (parseQty(_qtyController.text) != widget.quantity) {
      _qtyController.text = formatQty(widget.quantity);
    }
  }

  @override
  void dispose() {
    _priceController.dispose();
    _qtyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final discounted = widget.discountedPrice;
    final subtotal = widget.price * widget.quantity;
    final total = (discounted ?? widget.price) * widget.quantity;
    final fractional = widget.product.isSoldByWeight;
    final unit = widget.isPerFoot
        ? widget.product.looseUnit
        : widget.product.qtyUnit;

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Line 1: number, name and size (tap for the full editor), delete.
          Row(
            children: [
              _lineNumber(widget.itemNumber),
              const SizedBox(width: 6),
              Expanded(
                child: InkWell(
                  onTap: widget.onEdit,
                  borderRadius: BorderRadius.circular(4),
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(
                        text: widget.nameOverride ??
                            SaleItem.nameWithColorCode(
                                widget.product.name, widget.colorCode),
                        style: const TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 13),
                      ),
                      if (widget.product.size.trim().isNotEmpty)
                        TextSpan(
                          text: '  ${widget.product.size}',
                          style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: AppColors.blue),
                        ),
                    ]),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              if (widget.isPerFoot)
                _lineTag(widget.product.looseUnit == 'kg' ? 'LOOSE' : 'PER FT',
                    Colors.indigo),
              if ((widget.product.rack ?? '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: RackTag(widget.product.rack!),
                ),
              if (widget.nameOverride != null)
                _lineTag('RENAMED', const Color(0xFF7C4DFF)),
              ExcludeFocus(
                child: IconButton(
                  onPressed: widget.onRemove,
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close, size: 16),
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                      foregroundColor: AppColors.stockOut),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // Line 2: quantity × price = amount, all typed in place.
          Row(
            children: [
              const SizedBox(width: 22),
              _StepButton(
                Icons.remove,
                widget.quantity > 1
                    ? () => widget.onQuantityChanged(widget.quantity - 1)
                    : null,
              ),
              _LineField(
                controller: _qtyController,
                width: unit == null ? 44 : 60,
                suffix: unit,
                keyboardType: qtyKeyboard(fractional),
                inputFormatters: qtyInputFormatters(fractional),
                onChanged: (v) {
                  final q = parseQty(v);
                  if (q != null && q > 0) widget.onQuantityChanged(q);
                },
              ),
              // Past-stock quantities are allowed (flagged below).
              _StepButton(
                Icons.add,
                () => widget.onQuantityChanged(widget.quantity + 1),
              ),
              const Text(' × ',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
              _LineField(
                controller: _priceController,
                width: 76,
                prefix: '₹',
                onChanged: (v) {
                  final price = double.tryParse(v);
                  if (price != null && price > 0) widget.onPriceChanged(price);
                },
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (discounted != null)
                      Text(
                        '₹${subtotal.toStringAsFixed(0)}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: AppColors.textMuted,
                          decoration: TextDecoration.lineThrough,
                        ),
                      ),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '₹${total.toStringAsFixed(total == total.roundToDouble() ? 0 : 2)}',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: discounted != null
                              ? AppColors.green
                              : AppColors.navy,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
            ],
          ),
          if (widget.discountExempt)
            const Padding(
              padding: EdgeInsets.only(left: 26, top: 2),
              child: Text('PPR pipe — no discount',
                  style: TextStyle(fontSize: 10, color: Color(0xFFD97706))),
            ),
          if (widget.stockShortBy > 0)
            Padding(
              padding: const EdgeInsets.only(left: 26, top: 2),
              child: Row(
                children: [
                  const Icon(Icons.warning_amber_rounded,
                      size: 13, color: Color(0xFFD97706)),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      'Only ${formatQty(widget.product.stock)} in stock — '
                      'needs restock (${formatQty(widget.stockShortBy)} short)',
                      style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFD97706)),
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

/// Mobile Category Filter Sheet with Grid Layout and Search
// Consolidated Filters sheet: category, subcategory, size, and stock all in
// one place, so the main screen only ever shows a single "Filters" trigger
// plus one row of active-filter chips instead of several stacked rows. Every
// change here is applied to the parent immediately via [onApply] — the sheet
// keeps its own local copy purely so its own UI (this modal route) rebuilds
// live, since a parent setState doesn't automatically rebuild a pushed route.
class _FiltersSheet extends StatefulWidget {
  final List<String> categories;
  final Map<String, List<String>> allSubcategories;
  final Color Function(String) getCategoryColor;
  final String? initialCategory;
  final String? initialSubcategory;
  final Set<String> initialSizes;
  final bool initialInStockOnly;
  final bool initialLowStockOnly;
  final List<String> Function(String? category, String? subcategory)
      getAvailableSizes;
  final void Function({
    required String? category,
    required String? subcategory,
    required Set<String> sizes,
    required bool inStockOnly,
    required bool lowStockOnly,
  }) onApply;

  const _FiltersSheet({
    required this.categories,
    required this.allSubcategories,
    required this.getCategoryColor,
    required this.initialCategory,
    required this.initialSubcategory,
    required this.initialSizes,
    required this.initialInStockOnly,
    required this.initialLowStockOnly,
    required this.getAvailableSizes,
    required this.onApply,
  });

  @override
  State<_FiltersSheet> createState() => _FiltersSheetState();
}

class _FiltersSheetState extends State<_FiltersSheet> {
  final TextEditingController _categorySearchController =
      TextEditingController();
  List<String> _filteredCategories = [];

  late String? _category;
  late String? _subcategory;
  late Set<String> _sizes;
  late bool _inStockOnly;
  late bool _lowStockOnly;

  @override
  void initState() {
    super.initState();
    _category = widget.initialCategory;
    _subcategory = widget.initialSubcategory;
    _sizes = Set.of(widget.initialSizes);
    _inStockOnly = widget.initialInStockOnly;
    _lowStockOnly = widget.initialLowStockOnly;
    _filteredCategories = widget.categories;
    _categorySearchController.addListener(_filterCategories);
  }

  void _filterCategories() {
    final query = _categorySearchController.text.toLowerCase();
    setState(() {
      _filteredCategories = query.isEmpty
          ? widget.categories
          : widget.categories
              .where((cat) => cat.toLowerCase().contains(query))
              .toList();
    });
  }

  @override
  void dispose() {
    _categorySearchController.dispose();
    super.dispose();
  }

  void _notifyParent() {
    widget.onApply(
      category: _category,
      subcategory: _subcategory,
      sizes: _sizes,
      inStockOnly: _inStockOnly,
      lowStockOnly: _lowStockOnly,
    );
  }

  void _selectCategory(String? category) {
    final available =
        widget.getAvailableSizes(category, null).toSet();
    setState(() {
      _category = category;
      _subcategory = null;
      _sizes = _sizes.intersection(available);
    });
    _notifyParent();
  }

  void _selectSubcategory(String sub) {
    setState(() => _subcategory = _subcategory == sub ? null : sub);
    _notifyParent();
  }

  void _toggleSize(String size) {
    setState(() {
      if (!_sizes.remove(size)) _sizes.add(size);
    });
    _notifyParent();
  }

  void _toggleInStock() {
    setState(() => _inStockOnly = !_inStockOnly);
    _notifyParent();
  }

  void _toggleLowStock() {
    setState(() => _lowStockOnly = !_lowStockOnly);
    _notifyParent();
  }

  void _clearAll() {
    setState(() {
      _category = null;
      _subcategory = null;
      _sizes = {};
      _inStockOnly = false;
      _lowStockOnly = false;
    });
    _notifyParent();
  }

  @override
  Widget build(BuildContext context) {
    final sizes = widget.getAvailableSizes(_category, _subcategory);
    final subcategories =
        _category != null ? (widget.allSubcategories[_category] ?? []) : const <String>[];
    final hasActiveFilters = _category != null ||
        _subcategory != null ||
        _sizes.isNotEmpty ||
        _inStockOnly ||
        _lowStockOnly;

    return DraggableScrollableSheet(
      initialChildSize: 0.75,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        return Container(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Filters',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  Row(
                    children: [
                      if (hasActiveFilters)
                        TextButton(
                          onPressed: _clearAll,
                          child: const Text('Clear All'),
                        ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 8),

              Expanded(
                child: ListView(
                  controller: scrollController,
                  children: [
                    const Text(
                      'CATEGORY',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _categorySearchController,
                      decoration: InputDecoration(
                        hintText: 'Search categories...',
                        prefixIcon: const Icon(Icons.search, size: 20),
                        suffixIcon: _categorySearchController.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 20),
                                onPressed: () =>
                                    _categorySearchController.clear(),
                              )
                            : null,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                        filled: true,
                        fillColor: AppColors.page,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3,
                        crossAxisSpacing: 12,
                        mainAxisSpacing: 12,
                        // Slightly taller than square: some category names
                        // (e.g. "Sanitary General") wrap to 2 lines and would
                        // overflow a perfectly square cell once the selected
                        // checkmark is also shown.
                        childAspectRatio: 0.85,
                      ),
                      itemCount: _filteredCategories.length + 1, // +1 for "All"
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return _buildCategoryCard(
                            label: 'All',
                            icon: Icons.grid_view,
                            color: AppColors.textMuted,
                            isSelected: _category == null,
                            onTap: () => _selectCategory(null),
                          );
                        }

                        final category = _filteredCategories[index - 1];
                        final isSelected =
                            _category?.toLowerCase() == category.toLowerCase();
                        final color = widget.getCategoryColor(category);

                        return _buildCategoryCard(
                          label: category,
                          icon: Icons.category,
                          color: color,
                          isSelected: isSelected,
                          onTap: () => _selectCategory(category),
                        );
                      },
                    ),

                    if (subcategories.isNotEmpty) ...[
                      const SizedBox(height: 24),
                      const Text(
                        'SUBCATEGORY',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: AppColors.textMuted,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: subcategories.map((sub) {
                          final isSelected = _subcategory == sub;
                          return FilterChip(
                            selected: isSelected,
                            label: Text(sub),
                            avatar: Icon(
                              Icons.label_outline,
                              size: 16,
                              color: isSelected ? Colors.indigo : AppColors.textMuted,
                            ),
                            onSelected: (_) => _selectSubcategory(sub),
                            backgroundColor: AppColors.page,
                            selectedColor: Colors.indigo.withValues(alpha: 0.2),
                            checkmarkColor: Colors.indigo,
                            labelStyle: TextStyle(
                              color: isSelected ? Colors.indigo : Colors.black87,
                              fontWeight:
                                  isSelected ? FontWeight.bold : FontWeight.normal,
                            ),
                          );
                        }).toList(),
                      ),
                    ],

                    if (sizes.isNotEmpty) ...[
                      const SizedBox(height: 24),
                      const Text(
                        'SIZE',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: AppColors.textMuted,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: sizes.map((size) {
                          final isSelected = _sizes.contains(size);
                          return FilterChip(
                            selected: isSelected,
                            label: Text(size),
                            avatar: Icon(
                              Icons.straighten,
                              size: 16,
                              color: isSelected ? AppColors.blue : AppColors.textMuted,
                            ),
                            onSelected: (_) => _toggleSize(size),
                            backgroundColor: AppColors.page,
                            selectedColor: Colors.blue.withValues(alpha: 0.2),
                            checkmarkColor: AppColors.blue,
                            labelStyle: TextStyle(
                              color: isSelected ? AppColors.blue : Colors.black87,
                              fontWeight:
                                  isSelected ? FontWeight.bold : FontWeight.normal,
                            ),
                          );
                        }).toList(),
                      ),
                    ],

                    const SizedBox(height: 24),
                    const Text(
                      'STOCK',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilterChip(
                          selected: _inStockOnly,
                          label: const Text('In Stock Only'),
                          avatar: Icon(
                            Icons.inventory_2_outlined,
                            size: 16,
                            color: _inStockOnly ? AppColors.green : AppColors.textMuted,
                          ),
                          onSelected: (_) => _toggleInStock(),
                          backgroundColor: AppColors.page,
                          selectedColor: Colors.green.withValues(alpha: 0.2),
                          checkmarkColor: AppColors.green,
                          labelStyle: TextStyle(
                            color: _inStockOnly ? AppColors.green : Colors.black87,
                            fontWeight:
                                _inStockOnly ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        FilterChip(
                          selected: _lowStockOnly,
                          label: const Text('Low Stock'),
                          avatar: Icon(
                            Icons.warning_amber_rounded,
                            size: 16,
                            color: _lowStockOnly ? AppColors.stockLow : AppColors.textMuted,
                          ),
                          onSelected: (_) => _toggleLowStock(),
                          backgroundColor: AppColors.page,
                          selectedColor: Colors.orange.withValues(alpha: 0.2),
                          checkmarkColor: AppColors.stockLow,
                          labelStyle: TextStyle(
                            color: _lowStockOnly ? AppColors.stockLow : Colors.black87,
                            fontWeight:
                                _lowStockOnly ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCategoryCard({
    required String label,
    required IconData icon,
    required Color color,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        decoration: BoxDecoration(
          color: isSelected ? color.withValues(alpha: 0.2) : AppColors.page,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected ? color : AppColors.border,
            width: isSelected ? 2.5 : 1,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isSelected ? color.withValues(alpha: 0.3) : color.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: Icon(
                icon,
                color: color,
                size: 28,
              ),
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                label.toUpperCase(),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                  color: isSelected ? color : Colors.black87,
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isSelected)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Icon(
                  Icons.check_circle,
                  color: color,
                  size: 16,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// Custom Cart Item Widget for non-inventory items
class _CustomCartItem extends StatefulWidget {
  final CustomItem customItem;
  final int itemNumber;
  final VoidCallback onRemove;
  final Function(int) onQuantityChanged;
  final Function(double) onAmountChanged;

  const _CustomCartItem({
    required this.customItem,
    required this.itemNumber,
    required this.onRemove,
    required this.onQuantityChanged,
    required this.onAmountChanged,
  });

  @override
  State<_CustomCartItem> createState() => _CustomCartItemState();
}

class _CustomCartItemState extends State<_CustomCartItem> {
  late final TextEditingController _amountController;
  late final TextEditingController _qtyController;

  @override
  void initState() {
    super.initState();
    _amountController =
        TextEditingController(text: _moneyText(widget.customItem.amount));
    _qtyController =
        TextEditingController(text: '${widget.customItem.quantity}');
  }

  @override
  void didUpdateWidget(_CustomCartItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (double.tryParse(_amountController.text) != widget.customItem.amount) {
      _amountController.text = _moneyText(widget.customItem.amount);
    }
    if (int.tryParse(_qtyController.text) != widget.customItem.quantity) {
      _qtyController.text = '${widget.customItem.quantity}';
    }
  }

  @override
  void dispose() {
    _amountController.dispose();
    _qtyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.customItem;
    final total = item.amount * item.quantity;
    const amber = Color(0xFFD97706);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.stockLow, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _lineNumber(widget.itemNumber,
                  color: amber,
                  background: AppColors.stockLow.withValues(alpha: 0.12)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  item.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ),
              _lineTag('CUSTOM', amber),
              ExcludeFocus(
                child: IconButton(
                  onPressed: widget.onRemove,
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close, size: 16),
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                      foregroundColor: AppColors.stockOut),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              const SizedBox(width: 22),
              _StepButton(
                Icons.remove,
                item.quantity > 1
                    ? () => widget.onQuantityChanged(item.quantity - 1)
                    : null,
              ),
              _LineField(
                controller: _qtyController,
                width: 44,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: (v) {
                  final q = int.tryParse(v);
                  if (q != null && q > 0) widget.onQuantityChanged(q);
                },
              ),
              _StepButton(
                Icons.add,
                () => widget.onQuantityChanged(item.quantity + 1),
              ),
              const Text(' × ',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
              _LineField(
                controller: _amountController,
                width: 76,
                prefix: '₹',
                onChanged: (v) {
                  final amount = double.tryParse(v);
                  if (amount != null && amount > 0) {
                    widget.onAmountChanged(amount);
                  }
                },
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '₹${total.toStringAsFixed(total == total.roundToDouble() ? 0 : 2)}',
                      style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: AppColors.navy),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
          ),
        ],
      ),
    );
  }
}

class _PartyPickerSheet extends StatefulWidget {
  const _PartyPickerSheet();

  @override
  State<_PartyPickerSheet> createState() => _PartyPickerSheetState();
}

class _PartyPickerSheetState extends State<_PartyPickerSheet> {
  late final Future<List<Party>> _parties =
      LedgerService().getParties(PartyType.customer);
  String _query = '';

  /// The list as last shown, so Enter can pick its first entry.
  List<Party> _shown = const [];

  Future<void> _addNew() async {
    final party = await showPartyFormDialog(context,
        type: PartyType.customer, initialName: _query.trim());
    if (party != null && mounted) Navigator.pop(context, party);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.6,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: 'Search shopkeeper',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _query = v),
                  onSubmitted: (_) {
                    if (_shown.isNotEmpty) Navigator.pop(context, _shown.first);
                  },
                ),
              ),
              ListTile(
                leading: const Icon(Icons.person_add, color: Colors.teal),
                title: const Text('Add new shopkeeper'),
                onTap: _addNew,
              ),
              const Divider(height: 1),
              Expanded(
                child: FutureBuilder<List<Party>>(
                  future: _parties,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return Center(child: Text('Error: ${snapshot.error}'));
                    }
                    if (!snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    final q = _query.toLowerCase().trim();
                    final parties = snapshot.data!
                        .where((p) =>
                            q.isEmpty ||
                            p.name.toLowerCase().contains(q) ||
                            (p.phone ?? '').contains(q))
                        .toList();
                    _shown = parties;
                    if (parties.isEmpty) {
                      return const Center(child: Text('No shopkeepers found'));
                    }
                    return ListView.builder(
                      itemCount: parties.length,
                      itemBuilder: (context, i) => ListTile(
                        leading: const Icon(Icons.storefront),
                        title: Text(parties[i].name),
                        subtitle: parties[i].phone?.isNotEmpty ?? false
                            ? Text(parties[i].phone!)
                            : null,
                        onTap: () => Navigator.pop(context, parties[i]),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Counts of which product names share bills, for the "Goes with" strip.
class _CompanionIndex {
  int bills = 0;
  final Map<String, int> nameBills = {};
  final Map<String, Map<String, int>> nameCo = {};
  final Map<String, int> groupBills = {};
  final Map<String, Map<String, int>> groupCo = {};
}
