import 'dart:io';

import 'package:flutter/material.dart';
import '../widgets/buy_list_button.dart';
import '../widgets/store_stock_button.dart';
import 'package:flutter/services.dart';

import '../../models/product_model.dart';
import '../../models/size_units.dart';
import '../../services/firebase_service.dart';
import '../../services/settings_service.dart';
import '../widgets/product_picker_dialog.dart';
import '../widgets/size_input_dialog.dart';
import '../../utils/quantity.dart';

class AddProductWebScreen extends StatefulWidget {
  final Product? product;

  /// Optional list of products + the current index, to enable Next/Previous
  /// navigation between products while editing.
  final List<Product>? products;
  final int? index;

  /// Add mode only: pre-fill the form from this product so a new variant
  /// (e.g. another stainer colour) only needs a different name.
  final Product? cloneFrom;

  const AddProductWebScreen({
    super.key,
    this.product,
    this.products,
    this.index,
    this.cloneFrom,
  });

  @override
  State<AddProductWebScreen> createState() => _AddProductWebScreenState();
}

class _AddProductWebScreenState extends State<AddProductWebScreen> {
  final _formKey = GlobalKey<FormState>();
  final FirebaseService _firebaseService = FirebaseService();
  final SettingsService _settingsService = SettingsService();

  final _nameController = TextEditingController();
  final _nameFocusNode = FocusNode();
  final _billPriceController = TextEditingController();
  final _discountReceivedController = TextEditingController();
  final _sellingDiscountController = TextEditingController();
  final _marginController = TextEditingController(text: '20'); // Default 20% margin
  final _purchasePriceController = TextEditingController();
  final _priceWithoutGstController = TextEditingController(); // Base price (GST removed)
  final _salePriceController = TextEditingController();
  final _wholesaleMarginController = TextEditingController(
      text: _fmtPercent(Product.defaultWholesaleMargin));
  final _wholesalePriceController = TextEditingController();
  final _stockController = TextEditingController();
  final _rackController = TextEditingController();
  final _gstController = TextEditingController(text: '18'); // Default 18%

  File? _selectedImage;
  bool _isLoading = false;

  // Category management - Hardware as default
  String? _selectedCategory;
  List<String> _categories = ['Hardware', 'PPR', 'CPVC', 'PVC', 'Paints'];

  // Subcategory management (optional, depends on selected category)
  String? _selectedSubcategory;
  Map<String, List<String>> _subcategories = {};

  // Size management (optional, unified — combined from category + subcategory)
  String? _selectedSize;
  String? _selectedSizeUnit = sizeUnits.first;
  List<String> _globalSizes = [];
  List<String> _units = List<String>.from(sizeUnits);

  // Sentinel value for the "Add unit" entry in the unit dropdown.
  static const String _kAddUnit = '__add_unit__';

  // Discount and Margin management
  bool _hasDiscount = false;

  // When true, the price the user types already includes GST, so we back out
  // the base (without-GST) price instead of adding GST on top.
  bool _priceIncludesGst = false;

  // Guards against the auto-calculation and the manual Purchase Price edit
  // listener overwriting each other (they both write to the price fields).
  bool _updatingProgrammatically = false;

  bool get isEditing => widget.product != null;

  /// The product this new one was cloned from (add mode only). Used to stop
  /// saving an exact copy by accident, and to carry over its image.
  Product? _cloneSource;

  /// Whether Next/Previous navigation is available.
  bool get _hasNav =>
      widget.products != null &&
      widget.index != null &&
      widget.products!.length > 1;

  /// Replace this screen with the edit form for the adjacent product.
  void _navigateTo(int delta) {
    final list = widget.products!;
    final next = (widget.index ?? 0) + delta;
    if (next < 0 || next >= list.length) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => AddProductWebScreen(
          product: list[next],
          products: list,
          index: next,
        ),
      ),
    );
  }

  Future<void> _deleteProduct() async {
    final product = widget.product;
    if (product == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Product'),
        content: Text('Are you sure you want to delete "${product.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _isLoading = true);
    try {
      await _firebaseService.deleteProduct(product.id);
      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Product deleted')),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error deleting product: $e')),
        );
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _loadCategories();
    if (widget.cloneFrom != null && widget.product == null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _focusNameForNewVariant());
    }

    final source = widget.product ?? widget.cloneFrom;
    if (source != null) _applyProduct(source, asClone: !isEditing);

    _billPriceController.addListener(_calculatePrices);
    _discountReceivedController.addListener(_calculatePrices);
    _sellingDiscountController.addListener(_calculatePrices);
    _marginController.addListener(_calculatePrices);
    _gstController.addListener(_calculatePrices);
    _purchasePriceController.addListener(_onPurchasePriceEdited);
    _wholesaleMarginController.addListener(_onWholesaleMarginEdited);
    _wholesalePriceController.addListener(_onWholesalePriceEdited);
  }

  /// Fill the form from [p]. With [asClone], it's the template for a new
  /// variant: every detail is copied except stock, and the name is kept but
  /// selected so typing replaces it.
  void _applyProduct(Product p, {required bool asClone}) {
    _updatingProgrammatically = true;
    try {
      _cloneSource = asClone ? p : null;
      _nameController.text = p.name;
      _stockController.text = asClone ? '' : formatQty(p.stock);
      // Variants usually sit together, so a clone keeps the rack too.
      _rackController.text = p.rack ?? '';
      _selectedSize = p.size.isEmpty ? null : p.size;
      if (_selectedSize != null) {
        _selectedSizeUnit = unitOf(_selectedSize!) ?? sizeUnits.first;
      }

      // Set category - default to 'CPVC' if not set or empty
      _selectedCategory =
          (p.category.isEmpty || p.category == 'Uncategorized')
              ? 'CPVC'
              : p.category;
      _selectedSubcategory = p.subcategory;

      _gstController.text = p.gst?.toString() ?? '18';

      // Discount mode is on if the product has either discount.
      _hasDiscount = (p.discountReceived ?? 0) > 0 || (p.sellingDiscount ?? 0) > 0;
      _discountReceivedController.text =
          (p.discountReceived ?? 0) > 0 ? p.discountReceived.toString() : '';
      _sellingDiscountController.text =
          (p.sellingDiscount ?? 0) > 0 ? p.sellingDiscount.toString() : '';
      _marginController.text =
          (p.margin ?? 0) > 0 ? p.margin.toString() : '20';

      // Populate prices - these will be editable
      _purchasePriceController.text = p.purchasePrice.toString();
      _salePriceController.text = p.salePrice.toString();
      _wholesaleMarginController.text =
          _fmtPercent(p.wholesaleMargin ?? Product.defaultWholesaleMargin);
      _wholesalePriceController.text =
          p.effectiveWholesalePrice.toStringAsFixed(2);

      // The Bill Price field holds the base price (the GST-inclusive toggle
      // resets to off), so reverse it out of the purchase price.
      _priceIncludesGst = false;
      if (p.gst != null && p.gst! > 0) {
        final gstRate = p.gst! / 100;
        if (_hasDiscount && p.discountReceived != null) {
          // Reverse: Bill = (Purchase / (1 + GST)) / (1 - Discount%)
          final basePrice = p.purchasePrice / (1 + gstRate);
          final billPrice = basePrice / (1 - (p.discountReceived! / 100));
          _billPriceController.text = billPrice.toStringAsFixed(2);
        } else {
          // Simple reverse: Bill = Purchase / (1 + GST)
          final billPrice = p.purchasePrice / (1 + gstRate);
          _billPriceController.text = billPrice.toStringAsFixed(2);
        }
      } else {
        // If no GST, bill price = purchase price
        _billPriceController.text = p.purchasePrice.toString();
      }
    } finally {
      _updatingProgrammatically = false;
    }
  }

  /// Add mode: pick an existing product and copy its details into the form.
  Future<void> _copyFromExisting() async {
    final picked = await showProductPickerDialog(context);
    if (picked == null || !mounted) return;
    setState(() => _applyProduct(picked, asClone: true));
    _focusNameForNewVariant();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied from "${picked.name}" — change the name')),
    );
  }

  /// Edit mode: open a new Add Product form pre-filled from this product.
  void _duplicateAsVariant() {
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => AddProductWebScreen(cloneFrom: widget.product),
      ),
    );
  }

  /// Focus the name field with its text selected, so the user can type the
  /// new variant's name straight over it (or click to edit just part of it).
  void _focusNameForNewVariant() {
    _nameFocusNode.requestFocus();
    _nameController.selection = TextSelection(
        baseOffset: 0, extentOffset: _nameController.text.length);
  }

  Future<void> _loadCategories() async {
    try {
      final categories = await _firebaseService.getCategories();
      final subcategories = await _firebaseService.getAllSubcategories();
      final globalSizes = await _firebaseService.getGlobalSizes();
      final units = await _firebaseService.getUnits();

      // Load default category if adding a new product (not editing)
      String? defaultCategory;
      if (!isEditing) {
        defaultCategory = await _settingsService.getDefaultCategory();
      }

      setState(() {
        _categories = categories;
        _subcategories = subcategories;
        _globalSizes = globalSizes;
        _units = units;
        if (_selectedSize != null) {
          _selectedSizeUnit = unitOf(_selectedSize!) ?? _selectedSizeUnit;
        }
        // Ensure CPVC is in the list
        if (!_categories.contains('CPVC')) {
          _categories.insert(2, 'CPVC');
        }

        // Set default category only when adding a new product from scratch
        if (!isEditing &&
            _cloneSource == null &&
            defaultCategory != null && categories.contains(defaultCategory)) {
          _selectedCategory = defaultCategory;
        }
      });
    } catch (e) {
      // Use default categories if loading fails
      setState(() {
        _categories = ['Hardware', 'PPR', 'CPVC', 'PVC', 'Paints'];
      });
    }
  }

  /// Subcategory options for the currently selected category, including any
  /// legacy value already on the product so it stays selectable.
  List<String> get _currentSubcategories {
    final base = List<String>.from(_subcategories[_selectedCategory] ?? const []);
    final current = _selectedSubcategory;
    if (current != null && current.isNotEmpty && !base.contains(current)) {
      base.add(current);
    }
    return base;
  }

  Future<void> _showAddSubcategoryDialog() async {
    final category = _selectedCategory;
    if (category == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select a category first')),
      );
      return;
    }

    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Add Subcategory'),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: 'Subcategory of "$category"',
            hintText: 'e.g., Enamel',
            border: const OutlineInputBorder(),
          ),
          textCapitalization: TextCapitalization.words,
          autofocus: true,
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Add'),
          ),
        ],
      ),
    );

    if (result == null || result.isEmpty) return;

    try {
      await _firebaseService.addSubcategory(category, result);
      setState(() {
        _subcategories.putIfAbsent(category, () => <String>[]).add(result);
        _selectedSubcategory = result;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Subcategory "$result" added')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))),
        );
      }
    }
  }

  /// Sizes in the global pool that match the currently selected unit, plus the
  /// product's current size if it matches (so legacy values stay selectable).
  List<String> get _sizesForSelectedUnit {
    final unit = _selectedSizeUnit;
    final result =
        _globalSizes.where((s) => unitOf(s) == unit).toSet().toList();
    // Always keep the currently-selected size in the list so the dropdown's
    // value is valid — even legacy values whose unit doesn't parse.
    final current = _selectedSize;
    if (current != null && current.isNotEmpty && !result.contains(current)) {
      result.add(current);
    }
    return result;
  }

  Future<void> _showAddSizeDialog() async {
    final result = await showSizeInputDialog(context);
    if (result == null || result.isEmpty) return;

    try {
      await _firebaseService.addGlobalSize(result);
      _globalSizes.add(result);
      setState(() {
        _selectedSize = result;
        _selectedSizeUnit = unitOf(result) ?? _selectedSizeUnit;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Size "$result" added')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))),
        );
      }
    }
  }

  Future<void> _showAddUnitDialog() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Add Unit'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(
            labelText: 'Unit name',
            hintText: 'e.g., Dozen, Box, Meter',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Add'),
          ),
        ],
      ),
    );

    if (result == null || result.isEmpty) return;

    try {
      await _firebaseService.addUnit(result);
      setState(() {
        if (!_units.contains(result)) _units.add(result);
        _selectedSizeUnit = result;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Unit "$result" added')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))),
        );
      }
    }
  }

  void _calculatePrices() {
    if (_updatingProgrammatically) return;
    _updatingProgrammatically = true;
    try {
      final entered = double.tryParse(_billPriceController.text) ?? 0.0;
      final gstRate =
          (double.tryParse(_gstController.text) ?? 18.0) /
              100; // Convert % to decimal

      if (entered <= 0) {
        _purchasePriceController.text = '';
        _priceWithoutGstController.text = '';
        _salePriceController.text = '';
        _wholesalePriceController.text = '';
        return;
      }

      // If the entered price already includes GST, back out the base price;
      // otherwise the entered value IS the base (without-GST) price.
      final billPrice = _priceIncludesGst ? entered / (1 + gstRate) : entered;
      _priceWithoutGstController.text = billPrice.toStringAsFixed(2);

      if (_hasDiscount) {
        // DISCOUNT MODE: Use discount percentages
        final discountReceived =
            double.tryParse(_discountReceivedController.text) ?? 0.0;
        final sellingDiscount =
            double.tryParse(_sellingDiscountController.text) ?? 0.0;

        // Calculate Purchase Price: (Bill Price - Discount Received%) + GST
        final priceAfterDiscount =
            billPrice - (billPrice * discountReceived / 100);
        final purchasePrice =
            priceAfterDiscount + (priceAfterDiscount * gstRate);
        _purchasePriceController.text = purchasePrice.toStringAsFixed(2);

        // Calculate Sale Price: (Bill Price - Selling Discount%) + GST
        final priceAfterSellingDiscount =
            billPrice - (billPrice * sellingDiscount / 100);
        final salePrice =
            priceAfterSellingDiscount + (priceAfterSellingDiscount * gstRate);
        _salePriceController.text = salePrice.toStringAsFixed(2);
      } else {
        // MARGIN MODE: Use margin percentage
        final margin = double.tryParse(_marginController.text) ?? 20.0;

        // Purchase Price = Bill Price + GST
        final purchasePrice = billPrice + (billPrice * gstRate);
        _purchasePriceController.text = purchasePrice.toStringAsFixed(2);

        // Sale Price = Purchase Price + Margin%
        final salePrice = purchasePrice + (purchasePrice * margin / 100);
        _salePriceController.text = salePrice.toStringAsFixed(2);
      }
      _recalcWholesalePrice();
    } finally {
      _updatingProgrammatically = false;
    }
  }

  /// Called when the user types directly into the Purchase Price field.
  /// Reverse-calculates the Bill Price (and the other derived fields) from the
  /// manually-entered purchase price.
  void _onPurchasePriceEdited() {
    if (_updatingProgrammatically) return;
    final purchase = double.tryParse(_purchasePriceController.text) ?? 0.0;
    if (purchase <= 0) return;
    final gstRate = (double.tryParse(_gstController.text) ?? 18.0) / 100;

    _updatingProgrammatically = true;
    try {
      // Base price without GST (before any received discount).
      double billBase;
      if (_hasDiscount) {
        final discountReceived =
            double.tryParse(_discountReceivedController.text) ?? 0.0;
        final divisor = (1 - discountReceived / 100) * (1 + gstRate);
        billBase = divisor > 0 ? purchase / divisor : purchase / (1 + gstRate);
      } else {
        billBase = purchase / (1 + gstRate);
      }

      // Fill the Bill Price field so it reverses correctly. If the entered
      // price already includes GST, the Bill Price field holds the inclusive
      // amount; otherwise it holds the base.
      final billFieldValue =
          _priceIncludesGst ? billBase * (1 + gstRate) : billBase;
      _billPriceController.text = billFieldValue.toStringAsFixed(2);

      // Price without GST = purchase price with GST removed.
      _priceWithoutGstController.text =
          (purchase / (1 + gstRate)).toStringAsFixed(2);

      // In margin mode the sale price follows the purchase price. In discount
      // mode the sale price is driven separately, so leave it untouched.
      if (!_hasDiscount) {
        final margin = double.tryParse(_marginController.text) ?? 20.0;
        _salePriceController.text =
            (purchase + (purchase * margin / 100)).toStringAsFixed(2);
      }
      _recalcWholesalePrice();
    } finally {
      _updatingProgrammatically = false;
    }
  }

  static String _fmtPercent(double v) =>
      v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  /// Wholesale Price = Purchase Price + Wholesale Margin%. Callers must hold
  /// [_updatingProgrammatically].
  void _recalcWholesalePrice() {
    final purchase = double.tryParse(_purchasePriceController.text) ?? 0.0;
    if (purchase <= 0) return;
    final margin = double.tryParse(_wholesaleMarginController.text) ??
        Product.defaultWholesaleMargin;
    _wholesalePriceController.text =
        (purchase + (purchase * margin / 100)).toStringAsFixed(2);
  }

  void _onWholesaleMarginEdited() {
    if (_updatingProgrammatically) return;
    _updatingProgrammatically = true;
    try {
      _recalcWholesalePrice();
    } finally {
      _updatingProgrammatically = false;
    }
  }

  /// Typing a wholesale price directly back-calculates its margin, so the
  /// margin stays in step if the purchase price changes later.
  void _onWholesalePriceEdited() {
    if (_updatingProgrammatically) return;
    final purchase = double.tryParse(_purchasePriceController.text) ?? 0.0;
    final wholesale = double.tryParse(_wholesalePriceController.text);
    if (purchase <= 0 || wholesale == null) return;
    _updatingProgrammatically = true;
    try {
      _wholesaleMarginController.text =
          _fmtPercent((wholesale - purchase) / purchase * 100);
    } finally {
      _updatingProgrammatically = false;
    }
  }

  Future<void> _showAddCategoryDialog() async {
    final TextEditingController categoryController = TextEditingController();

    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Add New Category'),
        content: TextField(
          controller: categoryController,
          decoration: const InputDecoration(
            labelText: 'Category Name',
            hintText: 'e.g., Adhesives',
            border: OutlineInputBorder(),
          ),
          textCapitalization: TextCapitalization.words,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (categoryController.text.trim().isNotEmpty) {
                Navigator.pop(context, categoryController.text.trim());
              }
            },
            child: const Text('Add'),
          ),
        ],
      ),
    );

    if (result != null && result.isNotEmpty) {
      try {
        await _firebaseService.addCategory(result);
        setState(() {
          _categories.add(result);
          _selectedCategory = result;
        });

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Category "$result" added successfully')),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Error adding category: $e')));
        }
      }
    }
  }

  Future<void> _saveProduct({bool addAnotherVariant = false}) async {
    if (!_formKey.currentState!.validate()) return;

    final source = _cloneSource;
    if (source != null &&
        _nameController.text.trim().toLowerCase() ==
            source.name.trim().toLowerCase() &&
        (_selectedSize ?? '').trim() == source.size.trim()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Same name and size as the product you copied — change the name or size'),
        ),
      );
      _focusNameForNewVariant();
      return;
    }

    // Set default category to Hardware if none selected
    final categoryToSave = _selectedCategory ?? 'CPVC';

    setState(() => _isLoading = true);

    try {
      final gstValue = double.tryParse(_gstController.text);
      final discountReceivedValue = double.tryParse(_discountReceivedController.text);
      final sellingDiscountValue = double.tryParse(_sellingDiscountController.text);
      final marginValue = double.tryParse(_marginController.text);
      final wholesalePriceValue =
          double.tryParse(_wholesalePriceController.text);
      final wholesaleMarginValue =
          double.tryParse(_wholesaleMarginController.text);

      final product = Product(
        id: isEditing ? widget.product!.id : '',
        name: _nameController.text.trim(),
        size: (_selectedSize ?? '').trim(),
        purchasePrice: double.parse(_purchasePriceController.text),
        salePrice: double.parse(_salePriceController.text),
        stock: parseQty(_stockController.text) ?? 0,
        imageBase64: isEditing
            ? widget.product?.imageBase64
            : (_cloneSource?.imageBase64 ?? ''),
        createdAt: isEditing ? widget.product!.createdAt : DateTime.now(),
        category: categoryToSave,
        subcategory: _selectedSubcategory,
        // Editing: '' clears a rack that was set. New: blank means none.
        rack: _rackController.text.trim().isNotEmpty
            ? _rackController.text.trim()
            : (isEditing && (widget.product!.rack ?? '').isNotEmpty
                ? ''
                : null),
        gst: gstValue,
        discountReceived: discountReceivedValue,
        sellingDiscount: sellingDiscountValue,
        margin: marginValue,
        wholesaleMargin: wholesaleMarginValue,
        wholesalePrice: wholesalePriceValue,
        totalSold: isEditing ? widget.product!.totalSold : 0,
        saleCount: isEditing ? widget.product!.saleCount : 0,
        salesFrequency: isEditing ? widget.product!.salesFrequency : 0.0,
      );

      Product savedProduct = product;
      if (isEditing) {
        await _firebaseService.updateProduct(product);
      } else {
        final newId = await _firebaseService.addProduct(product);
        savedProduct = product.copyWith(id: newId);
      }
      if (product.size.isNotEmpty) {
        await _firebaseService.markSizeUsed(product.size);
      }

      if (mounted && addAnotherVariant) {
        // Keep every field and use the saved product as the template for the
        // next variant — only the name needs changing.
        setState(() => _applyProduct(savedProduct, asClone: true));
        _focusNameForNewVariant();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                '"${savedProduct.name}" added — enter the next variant name'),
          ),
        );
        return;
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              isEditing
                  ? 'Product updated successfully'
                  : 'Product added successfully',
            ),
          ),
        );
        // After updating, move to the next product if there is one;
        // otherwise return to the list — with the saved product (its real
        // ID, for a freshly added one), so a caller that needs it right
        // away (e.g. Record Sale's "Add Product" shortcut) doesn't have to
        // search the catalog for it.
        if (_hasNav && widget.index! < widget.products!.length - 1) {
          _navigateTo(1);
        } else {
          Navigator.pop(context, savedProduct);
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Error saving product: $e')));
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _hasNav
              ? 'Edit Product (${widget.index! + 1}/${widget.products!.length})'
              : (isEditing ? 'Edit Product' : 'Add Product'),
        ),
        actions: [
          if (!isEditing)
            IconButton(
              icon: const Icon(Icons.copy_all_outlined),
              tooltip: 'Copy from existing product',
              onPressed: _isLoading ? null : _copyFromExisting,
            ),
          if (isEditing)
            IconButton(
              icon: const Icon(Icons.copy_all_outlined),
              tooltip: 'Duplicate as new variant',
              onPressed: _isLoading ? null : _duplicateAsVariant,
            ),
          if (isEditing)
            StoreStockButton(
              key: ValueKey('store-${widget.product!.id}'),
              product: widget.product!,
              iconOnly: true,
            ),
          if (isEditing)
            BuyListButton(
              key: ValueKey(widget.product!.id),
              product: widget.product!,
              iconOnly: true,
            ),
          if (isEditing)
            IconButton(
              icon: const Icon(Icons.delete_outline, color: Colors.red),
              tooltip: 'Delete product',
              onPressed: _isLoading ? null : _deleteProduct,
            ),
          if (_hasNav) ...[
            IconButton(
              icon: const Icon(Icons.chevron_left),
              tooltip: 'Previous product',
              onPressed: widget.index! > 0 ? () => _navigateTo(-1) : null,
            ),
            IconButton(
              icon: const Icon(Icons.chevron_right),
              tooltip: 'Next product',
              onPressed: widget.index! < widget.products!.length - 1
                  ? () => _navigateTo(1)
                  : null,
            ),
            const SizedBox(width: 4),
          ],
        ],
        elevation: 0,
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Product Name
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextFormField(
                    controller: _nameController,
                    focusNode: _nameFocusNode,
                    decoration: const InputDecoration(
                      labelText: 'Product Name',
                      prefixIcon: Icon(Icons.inventory_2),
                    ),
                    validator: (value) =>
                    value?.isEmpty ?? true ? 'Required' : null,
                  ),
                ),
                SizedBox(width: 16),
                Expanded(
                  flex: 3,
                  child: Row(
                    children: [
                      // 1) Unit picker (with an inline "Add unit" option)
                      Expanded(
                        flex: 2,
                        child: DropdownButtonFormField<String>(
                          value: _selectedSizeUnit,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Unit',
                            prefixIcon: Icon(Icons.straighten),
                          ),
                          items: [
                            ...{
                              ..._units,
                              if (_selectedSizeUnit != null) _selectedSizeUnit!
                            }.map((u) =>
                                DropdownMenuItem(value: u, child: Text(u))),
                            const DropdownMenuItem(
                              value: _kAddUnit,
                              child: Row(
                                children: [
                                  Icon(Icons.add, size: 18, color: Colors.blue),
                                  SizedBox(width: 6),
                                  Text('Add unit',
                                      style: TextStyle(color: Colors.blue)),
                                ],
                              ),
                            ),
                          ],
                          onChanged: (unit) {
                            if (unit == _kAddUnit) {
                              _showAddUnitDialog();
                              return;
                            }
                            setState(() {
                              _selectedSizeUnit = unit;
                              if (_selectedSize != null &&
                                  unitOf(_selectedSize!) != unit) {
                                _selectedSize = null;
                              }
                            });
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 2) Value picker (filtered by the chosen unit)
                      Expanded(
                        flex: 3,
                        child: DropdownButtonFormField<String?>(
                          value: _selectedSize,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Size (Optional)',
                          ),
                          items: [
                            const DropdownMenuItem<String?>(
                              value: null,
                              child: Text('None'),
                            ),
                            ..._sizesForSelectedUnit.map((size) {
                              return DropdownMenuItem<String?>(
                                value: size,
                                child: Text(valueOf(size)),
                              );
                            }),
                          ],
                          onChanged: (value) {
                            setState(() => _selectedSize = value);
                          },
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton.outlined(
                        onPressed: _showAddSizeDialog,
                        icon: const Icon(Icons.add),
                        tooltip: 'Add New Size',
                        style: IconButton.styleFrom(
                          foregroundColor: Colors.blue,
                          side: const BorderSide(color: Colors.blue),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(width: 16),
                Expanded(
                  flex: 1,
                  child: TextFormField(
                    controller: _stockController,
                    decoration: const InputDecoration(
                      labelText: 'Stock Quantity (Optional)',
                      prefixIcon: Icon(Icons.inventory),
                    ),
                    // Decimals allowed for items sold by weight (e.g. 12.5 KG).
                    keyboardType: qtyKeyboard(true),
                    inputFormatters: qtyInputFormatters(true),
                  ),
                ),
                const SizedBox(width: 16),
                // Rack / location — where it sits in the shop.
                Expanded(
                  flex: 1,
                  child: TextFormField(
                    controller: _rackController,
                    textCapitalization: TextCapitalization.characters,
                    decoration: const InputDecoration(
                      labelText: 'Rack / Location (Optional)',
                      hintText: 'e.g. A3, Rack 5',
                      prefixIcon: Icon(Icons.place_outlined),
                    ),
                  ),
                ),
              ],
            ),
            SizedBox(height: 24),
            // Category Selection
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          value: _selectedCategory,
                          decoration: InputDecoration(
                            labelText: 'Category',
                            prefixIcon: const Icon(Icons.category),
                            border: const OutlineInputBorder(),
                            helperText: 'Default: CPVC',
                            helperStyle: TextStyle(color: Colors.grey.shade600),
                          ),
                          items: _categories.map((category) {
                            return DropdownMenuItem(
                              value: category,
                              child: Text(category),
                            );
                          }).toList(),
                          onChanged: (value) {
                            setState(() {
                              _selectedCategory = value;
                              _selectedSubcategory = null;
                            });
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.outlined(
                        onPressed: _showAddCategoryDialog,
                        icon: const Icon(Icons.add),
                        tooltip: 'Add New Category',
                        style: IconButton.styleFrom(
                          foregroundColor: Colors.blue,
                          side: const BorderSide(color: Colors.blue),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
                // Subcategory Selection (optional)
                Expanded(
                  flex: 2,
                  child: _selectedCategory == null
                      ? const SizedBox.shrink()
                      : Row(
                          children: [
                            Expanded(
                              child: DropdownButtonFormField<String?>(
                                value: _selectedSubcategory,
                                isExpanded: true,
                                decoration: const InputDecoration(
                                  labelText: 'Subcategory (Optional)',
                                  prefixIcon: Icon(Icons.account_tree_outlined),
                                  border: OutlineInputBorder(),
                                ),
                                items: [
                                  const DropdownMenuItem<String?>(
                                    value: null,
                                    child: Text('None'),
                                  ),
                                  ..._currentSubcategories.map((sub) {
                                    return DropdownMenuItem<String?>(
                                      value: sub,
                                      child: Text(sub),
                                    );
                                  }),
                                ],
                                onChanged: (value) {
                                  setState(() => _selectedSubcategory = value);
                                },
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton.outlined(
                              onPressed: _showAddSubcategoryDialog,
                              icon: const Icon(Icons.add),
                              tooltip: 'Add New Subcategory',
                              style: IconButton.styleFrom(
                                foregroundColor: Colors.blue,
                                side: const BorderSide(color: Colors.blue),
                              ),
                            ),
                          ],
                        ),
                ),
                Expanded(flex: 1, child: Container()),
              ],
            ),

            SizedBox(height: 24),
            // Pricing Section Header

            // ========================================
            // BOTH MODES: Same UI for adding and editing
            // ========================================
            // Discount/Margin Toggle Checkbox
            CheckboxListTile(
              value: _hasDiscount,
              onChanged: (value) {
                setState(() {
                  _hasDiscount = value ?? false;
                  // Recalculate prices when mode changes
                  _calculatePrices();
                });
              },
              title: const Text('Product has discount?'),
              subtitle: Text(
                _hasDiscount
                    ? 'Using discount percentages for pricing'
                    : 'Using margin percentage for pricing',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
            ),
            const SizedBox(height: 16),

            // Bill Price
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Pricing Details',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _billPriceController,
                        decoration: InputDecoration(
                          labelText: _priceIncludesGst
                              ? 'Purchase Price (incl. GST)'
                              : 'Bill Price (Base Price)',
                          prefixIcon: const Icon(Icons.receipt_long),
                          prefixText: '₹ ',
                          helperText: _priceIncludesGst
                              ? 'Enter the price with GST included'
                              : 'Enter the base price without GST',
                          helperStyle: TextStyle(
                            color: isEditing ? Colors.orange.shade700 : null,
                            fontWeight: isEditing ? FontWeight.w500 : null,
                          ),
                        ),
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp(r'^\d*\.?\d{0,2}'),
                          ),
                        ],
                        validator: (value) {
                          if (value?.isEmpty ?? true) return 'Required';
                          if (double.tryParse(value!) == null)
                            return 'Invalid number';
                          return null;
                        },
                      ),
                      const SizedBox(height: 8),

                      // Toggle: does the entered price already include GST?
                      CheckboxListTile(
                        value: _priceIncludesGst,
                        onChanged: (value) {
                          setState(() {
                            _priceIncludesGst = value ?? false;
                            _calculatePrices();
                          });
                        },
                        title: const Text('Entered price includes GST?'),
                        subtitle: Text(
                          _priceIncludesGst
                              ? 'Price without GST is auto-calculated'
                              : 'Price is treated as base (GST added on top)',
                          style: TextStyle(
                              fontSize: 12, color: Colors.grey.shade600),
                        ),
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        dense: true,
                      ),
                      const SizedBox(height: 16),

                      // GST Field (Optional)
                      TextFormField(
                        controller: _gstController,
                        decoration: InputDecoration(
                          labelText: 'GST (%)',
                          prefixIcon: const Icon(Icons.receipt),
                          suffixText: '%',
                          helperText: 'GST percentage (default: 18%)',
                          filled: true,
                          fillColor: Colors.blue.shade50,
                        ),
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp(r'^\d*\.?\d{0,2}'),
                          ),
                        ],
                        validator: (value) {
                          if (value?.isEmpty ?? true) return null; // Optional
                          final number = double.tryParse(value!);
                          if (number == null) return 'Invalid number';
                          if (number < 0 || number > 100)
                            return 'Must be 0-100%';
                          return null;
                        },
                      ),
                      const SizedBox(height: 16),

                      // Price without GST (auto-calculated) — only when
                      // entering an inclusive price.
                      if (_priceIncludesGst) ...[
                        TextFormField(
                          controller: _priceWithoutGstController,
                          decoration: InputDecoration(
                            labelText: 'Price without GST',
                            prefixIcon: const Icon(Icons.money_off),
                            prefixText: '₹ ',
                            helperText: 'Base price (GST removed)',
                            filled: true,
                            fillColor: Colors.grey.shade100,
                          ),
                          readOnly: true,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.orange.shade800,
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Conditional: Discount Received OR show nothing (margin on right side)
                      if (_hasDiscount) ...[
                        // Discount Received
                        TextFormField(
                          controller: _discountReceivedController,
                          decoration: const InputDecoration(
                            labelText: 'Discount Received (%)',
                            prefixIcon: Icon(Icons.local_offer),
                            suffixText: '%',
                            helperText: 'Discount received from supplier',
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'^\d*\.?\d{0,2}'),
                            ),
                          ],
                          validator: (value) {
                            if (value?.isEmpty ?? true) return null; // Optional
                            final number = double.tryParse(value!);
                            if (number == null) return 'Invalid number';
                            if (number < 0 || number > 100)
                              return 'Must be 0-100%';
                            return null;
                          },
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Purchase Price (Auto-calculated, but editable to override)
                      TextFormField(
                        controller: _purchasePriceController,
                        decoration: InputDecoration(
                          labelText: 'Purchase Price',
                          prefixIcon: const Icon(Icons.shopping_cart),
                          prefixText: '₹ ',
                          helperText: _hasDiscount
                              ? 'Auto: Bill - Discount + GST · click to edit'
                              : 'Auto: Bill + GST · click to edit',
                        ),
                        keyboardType:
                            const TextInputType.numberWithOptions(decimal: true),
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp(r'^\d*\.?\d{0,2}'),
                          ),
                        ],
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.green.shade700,
                        ),
                        validator: (value) {
                          if (value?.isEmpty ?? true) return 'Required';
                          if (double.tryParse(value!) == null)
                            return 'Invalid number';
                          return null;
                        },
                      ),
                      const SizedBox(height: 24),
                    ],
                  ),
                ),
                SizedBox(width: 24),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Selling Section
                      Text(
                        'Selling Details',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 16),

                      // Conditional: Selling Discount OR Margin
                      if (_hasDiscount) ...[
                        // Selling Discount
                        TextFormField(
                          controller: _sellingDiscountController,
                          decoration: const InputDecoration(
                            labelText: 'Selling Discount (%)',
                            prefixIcon: Icon(Icons.discount),
                            suffixText: '%',
                            helperText: 'Discount offered to customers',
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'^\d*\.?\d{0,2}'),
                            ),
                          ],
                          validator: (value) {
                            if (value?.isEmpty ?? true) return null; // Optional
                            final number = double.tryParse(value!);
                            if (number == null) return 'Invalid number';
                            if (number < 0 || number > 100)
                              return 'Must be 0-100%';
                            return null;
                          },
                        ),
                        const SizedBox(height: 16),
                      ] else ...[
                        // Margin Percentage
                        TextFormField(
                          controller: _marginController,
                          decoration: InputDecoration(
                            labelText: 'Profit Margin (%)',
                            prefixIcon: const Icon(Icons.trending_up),
                            suffixText: '%',
                            helperText: 'Profit margin on purchase price (default: 20%)',
                            filled: true,
                            fillColor: Colors.green.shade50,
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                              RegExp(r'^\d*\.?\d{0,2}'),
                            ),
                          ],
                          validator: (value) {
                            if (value?.isEmpty ?? true) return null; // Optional
                            final number = double.tryParse(value!);
                            if (number == null) return 'Invalid number';
                            if (number < 0) return 'Cannot be negative';
                            return null;
                          },
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Sale Price (Auto-calculated)
                      TextFormField(
                        controller: _salePriceController,
                        decoration: InputDecoration(
                          labelText: 'Sale Price (Auto-calculated)',
                          prefixIcon: const Icon(Icons.currency_rupee),
                          prefixText: '₹ ',
                          helperText: _hasDiscount
                              ? 'Bill Price - Selling Discount + GST'
                              : 'Purchase Price + Margin%',
                          filled: true,
                          fillColor: Colors.grey.shade100,
                        ),
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.blue.shade700,
                        ),
                      ),
                      const SizedBox(height: 16),

                      // Wholesale pricing — a lower-margin price for
                      // shopkeeper buyers.
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _wholesaleMarginController,
                              decoration: InputDecoration(
                                labelText: 'Wholesale Margin (%)',
                                prefixIcon: const Icon(Icons.storefront),
                                suffixText: '%',
                                helperText:
                                    'For shopkeepers (default: ${_fmtPercent(Product.defaultWholesaleMargin)}%)',
                                filled: true,
                                fillColor: Colors.purple.shade50,
                              ),
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                      decimal: true, signed: true),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(
                                  RegExp(r'^-?\d*\.?\d{0,2}'),
                                ),
                              ],
                              validator: (value) {
                                if (value?.isEmpty ?? true) return null;
                                if (double.tryParse(value!) == null) {
                                  return 'Invalid number';
                                }
                                return null;
                              },
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: TextFormField(
                              controller: _wholesalePriceController,
                              decoration: const InputDecoration(
                                labelText: 'Wholesale Price',
                                prefixIcon: Icon(Icons.currency_rupee),
                                prefixText: '₹ ',
                                helperText:
                                    'Purchase Price + Wholesale% · editable',
                              ),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(
                                  RegExp(r'^\d*\.?\d{0,2}'),
                                ),
                              ],
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.purple.shade700,
                              ),
                              validator: (value) {
                                if (value?.isEmpty ?? true) return null;
                                if (double.tryParse(value!) == null) {
                                  return 'Invalid number';
                                }
                                return null;
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),
                    ],
                  ),
                ),
              ],
            ),

            // Stock (Common for both modes)

            // Save Button
            FilledButton.icon(
              onPressed: _isLoading ? null : _saveProduct,
              icon: _isLoading
                  ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
                  : const Icon(Icons.save),
              label: Text(
                _isLoading
                    ? 'Saving...'
                    : isEditing
                    ? 'Update Product'
                    : 'Save Product',
              ),
              style: FilledButton.styleFrom(padding: const EdgeInsets.all(16)),
            ),
            if (!isEditing) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _isLoading
                    ? null
                    : () => _saveProduct(addAnotherVariant: true),
                icon: const Icon(Icons.library_add_outlined),
                label: const Text('Save & Add Another Variant'),
                style:
                    OutlinedButton.styleFrom(padding: const EdgeInsets.all(16)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _nameController.dispose();
    _nameFocusNode.dispose();
    _billPriceController.dispose();
    _discountReceivedController.dispose();
    _sellingDiscountController.dispose();
    _marginController.dispose();
    _purchasePriceController.dispose();
    _priceWithoutGstController.dispose();
    _salePriceController.dispose();
    _wholesaleMarginController.dispose();
    _wholesalePriceController.dispose();
    _stockController.dispose();
    _rackController.dispose();
    _gstController.dispose();
    super.dispose();
  }
}