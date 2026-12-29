import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/product_model.dart';
import '../../services/firebase_service.dart';
import '../../utils/product_search.dart';
import '../widgets/credit_note_alert.dart';
import '../widgets/product_card.dart';
import '../widgets/rack_dialog.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/collapsing_header.dart';
import 'add_product_screen.dart';
import 'add_product_web_screen.dart';
import 'downloads_screen.dart';
import 'bulk_price_update_screen.dart';
import 'bulk_edit_table_screen.dart';
import 'excel_export_screen.dart';
import 'excel_import_screen.dart';
import 'gst_calculator_screen.dart';

enum ProductSortOption { newest, lowStock, highSelling }

class ProductListScreen extends StatefulWidget {
  const ProductListScreen({super.key});

  @override
  State<ProductListScreen> createState() => _ProductListScreenState();
}

class _ProductListScreenState extends State<ProductListScreen> {
  final FirebaseService _firebaseService = FirebaseService();
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  String _searchQuery = '';
  bool _useStreamMode = true;
  bool showPurchasePrices = false;
  ProductSortOption _currentSortOption = ProductSortOption.newest;

  // Category filtering
  List<String> _categories = [];
  String? _selectedCategory; // null means "All Categories"
  bool _isLoadingCategories = true;

  // Subcategory filtering
  Map<String, List<String>> _subcategories = {};
  String? _selectedSubcategory; // null means "All" within the category

  // Marks the "No subcategory" choice: products in the category that have
  // no subcategory set.
  static const String _noSubcategory = '\u0000none';

  // The latest product list, so the category and subcategory filters can
  // list what is really in stock (with counts), not only what Settings has.
  List<Product> _catalogProducts = const [];
  String _catalogSignature = '';

  // Whether all category chips are shown. Folded by default to save room;
  // remembered between visits.
  static const String _filtersExpandedKey = 'products_filters_expanded_v1';
  bool _filtersExpanded = false;

  // Quick category rail — same fast PPR/CPVC/PVC/GI narrowing used on the
  // record sale screen, for browsing without touching the general filters.
  static const List<String> _quickCategories = ['PPR', 'CPVC', 'PVC', 'GI'];
  String? _quickCategory;
  String? _quickGiType; // 'Fitting' or 'Nipple', only meaningful for GI
  String? _quickSize;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(() {
      setState(() {
        _searchQuery = _searchController.text.toLowerCase();
      });
    });
    _loadCategories();
    SharedPreferences.getInstance().then((prefs) {
      final expanded = prefs.getBool(_filtersExpandedKey) ?? false;
      if (mounted && expanded != _filtersExpanded) {
        setState(() => _filtersExpanded = expanded);
      }
    });
  }

  void _toggleFiltersExpanded() {
    setState(() => _filtersExpanded = !_filtersExpanded);
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setBool(_filtersExpandedKey, _filtersExpanded));
  }

  Future<void> _loadCategories() async {
    setState(() => _isLoadingCategories = true);
    try {
      final categories = await _firebaseService.getCategories();
      final subcategories = await _firebaseService.getAllSubcategories();
      setState(() {
        _categories = categories;
        _subcategories = subcategories;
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

  // Responsive grid columns
  int _getCrossAxisCount(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    if (kIsWeb) {
      if (width > 1400) return 6;
      if (width > 1200) return 5;
      if (width > 900) return 4;
      if (width > 600) return 3;
      return 2;
    } else {
      return width > 600 ? 3 : 2;
    }
  }

  double _getGridSpacing(BuildContext context) {
    return kIsWeb ? 20 : 16;
  }

  /// Keeps [_catalogProducts] in step with the products on screen, and
  /// rebuilds the header only when the categories or counts really change.
  void _syncCatalog(List<Product> products) {
    if (identical(products, _catalogProducts)) return;
    _catalogProducts = products;
    final counts = <String, int>{};
    for (final p in products) {
      final key = '${p.category.trim().toLowerCase()}|'
          '${(p.subcategory ?? '').trim().toLowerCase()}';
      counts[key] = (counts[key] ?? 0) + 1;
    }
    final keys = counts.keys.toList()..sort();
    final signature = keys.map((k) => '$k=${counts[k]}').join(',');
    if (signature == _catalogSignature) return;
    _catalogSignature = signature;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  /// Categories to filter by, with how many products each has: the ones
  /// from Settings first (in their order), then any other category that
  /// products use. Empty categories are left out once products have loaded.
  List<MapEntry<String, int>> _categoryCounts() {
    final counts = <String, int>{};
    final names = <String, String>{};
    for (final p in _catalogProducts) {
      final name = p.category.trim();
      if (name.isEmpty) continue;
      final key = name.toLowerCase();
      counts[key] = (counts[key] ?? 0) + 1;
      names.putIfAbsent(key, () => name);
    }
    final loaded = _catalogProducts.isNotEmpty;
    final seen = <String>{};
    final result = <MapEntry<String, int>>[];
    for (final c in _categories) {
      final key = c.trim().toLowerCase();
      if (key.isEmpty || !seen.add(key)) continue;
      final n = counts[key] ?? 0;
      if (loaded && n == 0) continue;
      result.add(MapEntry(c, n));
    }
    final extras = counts.keys.where((k) => !seen.contains(k)).toList()
      ..sort();
    for (final k in extras) {
      result.add(MapEntry(names[k]!, counts[k]!));
    }
    return result;
  }

  /// Subcategories inside [category], with product counts: Settings ones
  /// first, then any others products use, then "No subcategory" when some
  /// products in the category have none (only if there are real ones too).
  List<MapEntry<String, int>> _subcategoryCounts(String category) {
    final catKey = category.trim().toLowerCase();
    final counts = <String, int>{};
    final names = <String, String>{};
    var none = 0;
    for (final p in _catalogProducts) {
      if (p.category.trim().toLowerCase() != catKey) continue;
      final sub = (p.subcategory ?? '').trim();
      if (sub.isEmpty) {
        none++;
        continue;
      }
      final key = sub.toLowerCase();
      counts[key] = (counts[key] ?? 0) + 1;
      names.putIfAbsent(key, () => sub);
    }
    final settingsSubs = <String>[
      for (final e in _subcategories.entries)
        if (e.key.trim().toLowerCase() == catKey) ...e.value,
    ];
    final loaded = _catalogProducts.isNotEmpty;
    final seen = <String>{};
    final result = <MapEntry<String, int>>[];
    for (final sub in settingsSubs) {
      final key = sub.trim().toLowerCase();
      if (key.isEmpty || !seen.add(key)) continue;
      final n = counts[key] ?? 0;
      if (loaded && n == 0) continue;
      result.add(MapEntry(sub, n));
    }
    final extras = counts.keys.where((k) => !seen.contains(k)).toList()
      ..sort();
    for (final k in extras) {
      result.add(MapEntry(names[k]!, counts[k]!));
    }
    if (result.isNotEmpty && none > 0) {
      result.add(MapEntry(_noSubcategory, none));
    }
    return result;
  }

  String _subcategoryLabel(String sub) =>
      sub == _noSubcategory ? 'No subcategory' : sub;

  /// Picks a category (null = all). Leaves the PPR/CPVC/PVC/GI quick mode,
  /// which would otherwise hide the filtered list.
  void _selectCategory(String? category, {String? subcategory}) {
    setState(() {
      _selectedCategory = category;
      _selectedSubcategory = category == null ? null : subcategory;
      _quickCategory = null;
      _quickGiType = null;
      _quickSize = null;
    });
  }

  void _selectSubcategory(String? subcategory) {
    setState(() {
      _selectedSubcategory = subcategory;
      _quickCategory = null;
      _quickGiType = null;
      _quickSize = null;
    });
  }

  List<Product> _filterProducts(List<Product> products) {
    var filtered = products;

    // Filter by category
    if (_selectedCategory != null) {
      filtered = filtered
          .where((p) => p.category.toLowerCase() == _selectedCategory!.toLowerCase())
          .toList();
    }

    // Filter by subcategory (only meaningful within a selected category)
    if (_selectedSubcategory == _noSubcategory) {
      filtered = filtered
          .where((p) => (p.subcategory ?? '').trim().isEmpty)
          .toList();
    } else if (_selectedSubcategory != null) {
      filtered = filtered
          .where((p) =>
              (p.subcategory ?? '').trim().toLowerCase() ==
              _selectedSubcategory!.trim().toLowerCase())
          .toList();
    }

    // Filter by search query
    if (_searchQuery.isNotEmpty) {
      filtered = searchProducts(filtered.toList(), _searchQuery);
    }

    return filtered;
  }

  // Some products have PPR/CPVC/PVC/GI as the category directly, others as
  // a subcategory under "Sanitary" — so the quick rail matches either shape.
  bool _matchesQuickCategory(Product p, String target) {
    final category = p.category.toLowerCase();
    final t = target.toLowerCase();
    if (category == t) return true;
    return category == 'sanitary' && (p.subcategory?.toLowerCase() == t);
  }

  bool _isNippleProduct(Product p) =>
      (p.subcategory ?? '').toLowerCase().contains('nipple') ||
      p.name.toLowerCase().contains('nipple');

  // Only meaningful when browsing GI: splits fittings from nipples so the
  // two don't get mixed in the same size grid despite sharing diameter sizes.
  bool _matchesQuickGiType(Product p) {
    if (_quickCategory != 'GI') return true;
    return _isNippleProduct(p) == (_quickGiType == 'Nipple');
  }

  List<String> _quickAvailableSizes(List<Product> products) {
    if (_quickCategory == null) return [];
    final sizes = products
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
  List<Product> _quickFilteredProducts(List<Product> products) {
    if (_quickCategory == null) return [];
    if (_quickSize == null && _searchQuery.isEmpty) return [];

    var filtered = products.where((p) =>
        _matchesQuickCategory(p, _quickCategory!) && _matchesQuickGiType(p));

    if (_quickSize != null) {
      filtered = filtered.where((p) => p.size == _quickSize);
    }

    if (_searchQuery.isNotEmpty) {
      filtered = searchProducts(filtered.toList(), _searchQuery);
    }

    return filtered.toList();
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
        _selectedCategory = null;
        _selectedSubcategory = null;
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

    // A search ranks best matches first; the sort above breaks ties.
    return _searchQuery.isEmpty
        ? sortedList
        : searchProducts(sortedList, _searchQuery);
  }

  Future<void> _navigateToAddProduct() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => kIsWeb ? AddProductWebScreen() : AddProductScreen(),
      ),
    );
  }

  Future<void> _deleteProduct(Product product) async {
    try {
      await _firebaseService.deleteProduct(product.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Product deleted successfully')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Error deleting product: $e')));
      }
    }
  }

  Future<void> _refreshProducts() async {
    _firebaseService.clearCache();
    await _loadCategories();
    setState(() {});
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


  void _showCategoryFilterSheet() {
    if (MediaQuery.of(context).size.width >= 600) {
      showDialog(
        context: context,
        builder: (dialogContext) => Dialog(
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20)),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 460,
              maxHeight: MediaQuery.of(dialogContext).size.height * 0.8,
            ),
            child: SizedBox(
              width: 460,
              height: 620,
              child: _categoryFilterSheet(dialogContext, inDialog: true),
            ),
          ),
        ),
      );
      return;
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => _categoryFilterSheet(sheetContext),
    );
  }

  Widget _categoryFilterSheet(BuildContext sheetContext,
      {bool inDialog = false}) {
    return _CategoryFilterSheet(
        inDialog: inDialog,
        categories: _categoryCounts(),
        subcategoriesFor: _subcategoryCounts,
        subcategoryLabel: _subcategoryLabel,
        totalCount: _catalogProducts.length,
        selectedCategory: _selectedCategory,
        selectedSubcategory: _selectedSubcategory,
        getCategoryColor: _getCategoryColor,
        onSelected: (category, subcategory) {
          _selectCategory(category, subcategory: subcategory);
          Navigator.pop(sheetContext);
        },
      );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = MediaQuery.of(context).size.width >= 1200;
    final isTablet = MediaQuery.of(context).size.width >= 600 &&
        MediaQuery.of(context).size.width < 1200;

    return Scaffold(
      backgroundColor: AppColors.page,
      // On phones the header and category bar slide away while scrolling
      // products and come back on scrolling up.
      body: CollapsingHeader(
        statusBarColor: AppColors.page,
        header: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
          // Gradient header with search and filters
          GradientHeader(
            title: 'Products',
            subtitle: 'Your stock at a glance',
            padding: EdgeInsets.fromLTRB(
                isDesktop ? 24 : 16, isDesktop ? 22 : 14, isDesktop ? 24 : 16, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Search and Filter Row
                Row(
                  children: [
                    // Search bar
                    Expanded(
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: isDesktop ? 500 : double.infinity,
                        ),
                        child: TextField(
                          controller: _searchController,
                          decoration: InputDecoration(
                            hintText: 'Search products...',
                            prefixIcon: const Icon(Icons.search, size: 22),
                            suffixIcon: _searchController.text.isNotEmpty
                                ? IconButton(
                              icon: const Icon(Icons.clear, size: 20),
                              onPressed: () => _searchController.clear(),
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
                      ),
                    ),
                    const SizedBox(width: 12),

                    // Category filter: bottom sheet on phones, dialog on
                    // wider screens.
                    IconButton(
                        tooltip: 'Filter by category',
                        onPressed: _showCategoryFilterSheet,
                        icon: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                            border: _selectedCategory != null
                                ? Border.all(
                                    color: _getCategoryColor(_selectedCategory!),
                                    width: 2,
                                  )
                                : null,
                          ),
                          child: Icon(
                            Icons.filter_list,
                            color: _selectedCategory != null
                                ? _getCategoryColor(_selectedCategory!)
                                : AppColors.navy,
                          ),
                        ),
                      ),

                    // Settings Menu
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
                          _refreshProducts();
                        } else if (value == 'prices') {
                          setState(() {
                            showPurchasePrices = !showPurchasePrices;
                          });
                        } else if (value == 'print_list') {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const PrintPriceListScreen(),
                            ),
                          );
                        } else if (value == 'bulk_update') {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const BulkPriceUpdateScreen(),
                            ),
                          );
                        } else if (value == 'edit_table') {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const BulkEditTableScreen(),
                            ),
                          ).then((_) => _refreshProducts());
                        } else if (value == 'excel_export') {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const ExcelExportScreen(),
                            ),
                          );
                        } else if (value == 'excel_import') {
                          Navigator.push<bool>(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const ExcelImportScreen(),
                            ),
                          ).then((imported) {
                            if (imported == true) _refreshProducts();
                          });
                        } else if (value == 'gst_calculator') {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const GstCalculatorScreen(),
                            ),
                          );
                        } else if (value.startsWith('sort_')) {
                          final sortOption = value.replaceFirst('sort_', '');
                          setState(() {
                            if (sortOption == 'newest') {
                              _currentSortOption = ProductSortOption.newest;
                            } else if (sortOption == 'lowStock') {
                              _currentSortOption = ProductSortOption.lowStock;
                            } else if (sortOption == 'highSelling') {
                              _currentSortOption =
                                  ProductSortOption.highSelling;
                            }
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
                              color: Colors.grey,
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
                              color: Colors.grey,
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
                                color: Colors.grey[600],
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
                        PopupMenuItem(
                          value: 'mode',
                          child: Row(
                            children: [
                              Icon(
                                _useStreamMode
                                    ? Icons.refresh
                                    : Icons.cloud_off,
                                size: 20,
                                color: Colors.grey[600],
                              ),
                              const SizedBox(width: 12),
                              Text(
                                _useStreamMode
                                    ? 'Use Cached Data'
                                    : 'Use Real-time Data',
                              ),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'refresh',
                          child: Row(
                            children: [
                              Icon(
                                Icons.refresh,
                                size: 20,
                                color: Colors.grey[600],
                              ),
                              const SizedBox(width: 12),
                              const Text('Refresh Products'),
                            ],
                          ),
                        ),

                        const PopupMenuDivider(),

                        // Tools section
                        const PopupMenuItem(
                          enabled: false,
                          child: Text(
                            'TOOLS',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: Colors.grey,
                            ),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'print_list',
                          child: Row(
                            children: [
                              Icon(
                                Icons.print,
                                size: 20,
                                color: Colors.grey[600],
                              ),
                              const SizedBox(width: 12),
                              const Text('Print Price List'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'edit_table',
                          child: Row(
                            children: [
                              Icon(
                                Icons.grid_on_outlined,
                                size: 20,
                                color: Colors.indigo[600],
                              ),
                              const SizedBox(width: 12),
                              const Text('Edit as Table'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'bulk_update',
                          child: Row(
                            children: [
                              Icon(
                                Icons.edit_note,
                                size: 20,
                                color: Colors.grey[600],
                              ),
                              const SizedBox(width: 12),
                              const Text('Bulk Price Update'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'gst_calculator',
                          child: Row(
                            children: [
                              Icon(
                                Icons.calculate_outlined,
                                size: 20,
                                color: Colors.grey[600],
                              ),
                              const SizedBox(width: 12),
                              const Text('GST Calculator'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'excel_export',
                          child: Row(
                            children: [
                              Icon(
                                Icons.table_chart,
                                size: 20,
                                color: Colors.green[700],
                              ),
                              const SizedBox(width: 12),
                              const Text('Export to Excel'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'excel_import',
                          child: Row(
                            children: [
                              Icon(
                                Icons.upload_file_outlined,
                                size: 20,
                                color: Colors.blue[700],
                              ),
                              const SizedBox(width: 12),
                              const Text('Import from Excel'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),

                // Category filter bar: one slim line showing the current
                // pick with a show/hide toggle. Expanded, it lists every
                // category (wrapped on wide screens, one scrolling line on
                // phones). Subcategories of the picked category stay as one
                // scrolling line even when folded.
                const SizedBox(height: 12),
                _buildFilterSummaryLine(),
                if (_filtersExpanded) ...[
                  const SizedBox(height: 10),
                  _buildCategoryChipsRow(scroll: !isDesktop && !isTablet),
                ],
                if (_subcategoryChipsVisible) ...[
                  const SizedBox(height: 10),
                  _buildSubcategoryChipsRow(
                      scroll: !_filtersExpanded || (!isDesktop && !isTablet)),
                ],

                // Active filters row (Mobile)
                if (!isDesktop && !isTablet) ...[
                  const SizedBox(height: 12),
                  _buildActiveFiltersRow(),
                ],
              ],
            ),
          ),

          // Overdue / due-soon company credit notes.
          const CreditNoteAlert(),

          // Quick category bar (Mobile) — rail sits beside the grid instead
          // on wider layouts, see below.
          if (!isDesktop && !isTablet) _buildQuickCategoryBar(),
          ],
        ),

          // Product grid
        body: Row(
              children: [
                if (isDesktop || isTablet) _buildQuickCategoryRail(),
                Expanded(
                  child: RefreshIndicator(
                    onRefresh: _refreshProducts,
                    child:
                        _useStreamMode ? _buildStreamView() : _buildCachedView(),
                  ),
                ),
              ],
            ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _navigateToAddProduct,
        icon: const Icon(Icons.add),
        label: const Text('Add Product'),
      ),
    );
  }

  bool get _subcategoryChipsVisible {
    final cat = _selectedCategory;
    if (cat == null) return false;
    return _subcategoryCounts(cat).isNotEmpty;
  }

  /// The folded filter bar: current category (tap to open the picker, ✕ to
  /// clear) and a Show all / Hide toggle for the full chip list.
  Widget _buildFilterSummaryLine() {
    final category = _selectedCategory;
    final color =
        category == null ? AppColors.blue : _getCategoryColor(category);
    final label = category == null
        ? 'All categories'
        : _selectedSubcategory == null
            ? category.toUpperCase()
            : '${category.toUpperCase()} › '
                '${_subcategoryLabel(_selectedSubcategory!)}';
    return Row(
      children: [
        Flexible(
          child: Material(
            color: category == null
                ? Colors.white
                : Color.alphaBlend(
                    color.withValues(alpha: 0.12), Colors.white),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                  color: category == null ? AppColors.border : color),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: _showCategoryFilterSheet,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.category_outlined, size: 16, color: color),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: category == null ? AppColors.text : color,
                        ),
                      ),
                    ),
                    if (category != null)
                      InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => _selectCategory(null),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Icon(Icons.close, size: 16, color: color),
                        ),
                      )
                    else
                      const Icon(Icons.arrow_drop_down,
                          size: 20, color: AppColors.textMuted),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Material(
          color: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: AppColors.border),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: _toggleFiltersExpanded,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _filtersExpanded ? 'Hide' : 'Show all',
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppColors.blue),
                  ),
                  Icon(
                    _filtersExpanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    size: 18,
                    color: AppColors.blue,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Chips in one line that scrolls sideways (phones), or wrapped.
  Widget _chipLine(List<Widget> chips, {required bool scroll}) {
    if (!scroll) {
      return Wrap(spacing: 8, runSpacing: 8, children: chips);
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final chip in chips) ...[chip, const SizedBox(width: 8)],
        ],
      ),
    );
  }

  /// One filter chip in the shared style: white with a hairline border,
  /// tinted in [color] with a matching border when selected.
  Widget _filterChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
    Color color = AppColors.blue,
    IconData? icon,
    int? count,
  }) {
    return AnimatedContainer(
      duration: AppMotion.fast,
      curve: AppMotion.curve,
      decoration: BoxDecoration(
        color: selected ? color.withValues(alpha: 0.12) : Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: selected ? color : AppColors.border,
          width: selected ? 1.4 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 15, color: selected ? color : AppColors.textMuted),
                const SizedBox(width: 6),
              ] else ...[
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  color: selected ? color : AppColors.text,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              if (count != null) ...[
                const SizedBox(width: 5),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11,
                    color: selected ? color : AppColors.textMuted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSubcategoryChipsRow({bool scroll = false}) {
    final category = _selectedCategory!;
    final subs = _subcategoryCounts(category);
    final total = subs.fold<int>(0, (sum, e) => sum + e.value);
    final color = _getCategoryColor(category);

    return _chipLine(
      [
        _filterChip(
          label: 'All ${category.toUpperCase()}',
          icon: Icons.subdirectory_arrow_right,
          color: color,
          count: _catalogProducts.isEmpty ? null : total,
          selected: _selectedSubcategory == null,
          onTap: () => _selectSubcategory(null),
        ),
        for (final sub in subs)
          _filterChip(
            label: _subcategoryLabel(sub.key),
            icon: sub.key == _noSubcategory
                ? Icons.remove_circle_outline
                : Icons.account_tree_outlined,
            color: color,
            count: _catalogProducts.isEmpty ? null : sub.value,
            selected: _selectedSubcategory?.toLowerCase() ==
                sub.key.toLowerCase(),
            onTap: () => _selectSubcategory(
                _selectedSubcategory?.toLowerCase() == sub.key.toLowerCase()
                    ? null
                    : sub.key),
          ),
      ],
      scroll: scroll,
    );
  }

  Widget _buildCategoryChipsRow({bool scroll = false}) {
    if (_isLoadingCategories) {
      return _chipLine(
        [
          for (var i = 0; i < 6; i++)
            const ShimmerBox(width: 84, height: 32, radius: 20),
        ],
        scroll: scroll,
      );
    }

    final loaded = _catalogProducts.isNotEmpty;
    return _chipLine(
      [
        _filterChip(
          label: 'All',
          icon: Icons.grid_view,
          count: loaded ? _catalogProducts.length : null,
          selected: _selectedCategory == null,
          onTap: () => _selectCategory(null),
        ),
        for (final entry in _categoryCounts())
          _filterChip(
            label: entry.key.toUpperCase(),
            color: _getCategoryColor(entry.key),
            count: loaded ? entry.value : null,
            selected:
                _selectedCategory?.toLowerCase() == entry.key.toLowerCase(),
            onTap: () => _selectCategory(
                _selectedCategory?.toLowerCase() == entry.key.toLowerCase()
                    ? null
                    : entry.key),
          ),
      ],
      scroll: scroll,
    );
  }

  Widget _buildActiveFiltersRow() {
    final hasFilters = showPurchasePrices ||
        _currentSortOption != ProductSortOption.newest;

    if (!hasFilters) {
      return const SizedBox.shrink();
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          // Sort indicator
          Chip(
            avatar: Icon(
              _getSortOptionIcon(_currentSortOption),
              size: 16,
              color: AppColors.blue,
            ),
            label: Text(
              _getSortOptionLabel(_currentSortOption),
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: Colors.white,
            side: BorderSide.none,
          ),

          // Purchase prices indicator
          if (showPurchasePrices) ...[
            const SizedBox(width: 8),
            Chip(
              avatar: const Icon(
                Icons.currency_rupee,
                size: 16,
                color: Colors.green,
              ),
              label: const Text(
                'Purchase Prices',
                style: TextStyle(fontSize: 12),
              ),
              backgroundColor: Colors.white,
              side: BorderSide.none,
            ),
          ],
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
            color: isSelected ? Colors.blue : Colors.grey[600],
          ),
          const SizedBox(width: 12),
          Text(
            _getSortOptionLabel(option),
            style: TextStyle(
              color: isSelected ? Colors.blue : null,
              fontWeight: isSelected ? FontWeight.bold : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStreamView() {
    return StreamBuilder<List<Product>>(
      stream: _firebaseService.getProductsStream(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('Error: ${snapshot.error}'));
        }

        if (snapshot.connectionState == ConnectionState.waiting) {
          return _buildLoadingGrid();
        }

        final products = snapshot.data ?? [];
        _syncCatalog(products);
        if (_quickCategory != null) {
          return _buildQuickGrid(products);
        }
        final filteredProducts = _filterProducts(products);
        final sortedProducts = _sortProducts(filteredProducts);
        return _buildProductGrid(sortedProducts);
      },
    );
  }

  Widget _buildCachedView() {
    return FutureBuilder<List<Product>>(
      future: _firebaseService.getCachedProducts(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('Error: ${snapshot.error}'));
        }

        if (snapshot.connectionState == ConnectionState.waiting) {
          return _buildLoadingGrid();
        }

        final products = snapshot.data ?? [];
        _syncCatalog(products);
        if (_quickCategory != null) {
          return _buildQuickGrid(products);
        }
        final filteredProducts = _filterProducts(products);
        final sortedProducts = _sortProducts(filteredProducts);
        return _buildProductGrid(sortedProducts);
      },
    );
  }

  // Replaces the normal grid while a quick category is active: a row of
  // sizes for that category, then matching items once a size is picked.
  Widget _buildQuickGrid(List<Product> products) {
    final sizes = _quickAvailableSizes(products);
    final quickProducts = _quickFilteredProducts(products);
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
                  _filterChip(
                    label: type,
                    color: color,
                    selected: _quickGiType == type,
                    onTap: () => _setQuickGiType(type),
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
                _filterChip(
                  label: size,
                  color: color,
                  icon: Icons.straighten,
                  selected: _quickSize == size,
                  onTap: () =>
                      _setQuickSize(_quickSize == size ? null : size),
                ),
            ],
          ),
        ),
        Expanded(
          child: (_quickSize == null && _searchQuery.isEmpty)
              ? Center(
                  child: Text(
                    'Pick a size or search to see $label items',
                    style: const TextStyle(color: AppColors.textMuted),
                  ),
                )
              : quickProducts.isEmpty
                  ? Center(
                      child: Text(
                        _searchQuery.isNotEmpty
                            ? 'No $label items match "${_searchController.text}"'
                            : 'No $label items in $_quickSize',
                        style: const TextStyle(color: AppColors.textMuted),
                      ),
                    )
                  : _buildProductGrid(_sortProducts(quickProducts)),
        ),
      ],
    );
  }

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
            const SizedBox(height: 10),
          ],
        ],
      ),
    );
  }

  // Same categories, laid out as a horizontal bar — used on mobile where
  // there isn't room for a permanent side rail.
  Widget _buildQuickCategoryBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: const BoxDecoration(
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

  /// Shimmering placeholder cards shown while products load.
  Widget _buildLoadingGrid() {
    final crossAxisCount = _getCrossAxisCount(context);
    final spacing = _getGridSpacing(context);
    return GridView.builder(
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.all(spacing),
      itemCount: crossAxisCount * 2,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: crossAxisCount,
        crossAxisSpacing: spacing,
        mainAxisSpacing: spacing,
        childAspectRatio: _calculatePreciseAspectRatio(context),
      ),
      itemBuilder: (context, _) => Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(AppRadii.card),
          border: Border.all(color: AppColors.border),
        ),
        padding: const EdgeInsets.all(10),
        child: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: ShimmerBox(height: double.infinity)),
            SizedBox(height: 12),
            ShimmerBox(height: 12),
            SizedBox(height: 8),
            ShimmerBox(width: 70, height: 10),
            SizedBox(height: 14),
            ShimmerBox(height: 14),
          ],
        ),
      ),
    );
  }

  Widget _buildProductGrid(List<Product> products) {
    if (products.isEmpty) {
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
              child: const Icon(Icons.inventory_2_outlined,
                  size: 56, color: AppColors.blue),
            ),
            const SizedBox(height: 16),
            Text(
              _selectedCategory != null
                  ? 'No products in ${_selectedCategory!.toUpperCase()}'
                      '${_selectedSubcategory != null ? ' › ${_subcategoryLabel(_selectedSubcategory!)}' : ''}'
                  : _searchQuery.isEmpty
                  ? 'No products yet'
                  : 'No products found',
              style: const TextStyle(
                fontSize: 18,
                color: AppColors.navy,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (_selectedCategory != null || _searchQuery.isNotEmpty) ...[
              const SizedBox(height: 12),
              TextButton.icon(
                onPressed: () {
                  setState(() {
                    _selectedCategory = null;
                    _selectedSubcategory = null;
                    _searchController.clear();
                  });
                },
                icon: const Icon(Icons.clear_all),
                label: const Text('Clear Filters'),
              ),
            ],
            if (!kIsWeb && _searchQuery.isEmpty && _selectedCategory == null) ...[
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: _navigateToAddProduct,
                icon: const Icon(Icons.add),
                label: const Text('Add Your First Product'),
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

    final crossAxisCount = _getCrossAxisCount(context);
    final spacing = _getGridSpacing(context);

    return GridView.builder(
      controller: _scrollController,
      padding: EdgeInsets.all(spacing),
      itemCount: products.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: crossAxisCount,
        crossAxisSpacing: spacing,
        mainAxisSpacing: spacing,
        childAspectRatio: _calculatePreciseAspectRatio(context),
      ),
      itemBuilder: (context, index) {
        final product = products[index];
        return Dismissible(
          key: ValueKey(product.id),
          direction: DismissDirection.startToEnd,
          background: Container(
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            decoration: BoxDecoration(
              color: AppColors.stockOut,
              borderRadius: BorderRadius.circular(AppRadii.card),
            ),
            child: const Icon(Icons.delete, color: Colors.white),
          ),
          confirmDismiss: (direction) async {
            return await showDialog<bool>(
              context: context,
              builder: (BuildContext context) {
                return AlertDialog(
                  title: const Text('Delete Product'),
                  content: Text(
                    'Are you sure you want to delete ${product.name}?',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Cancel'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      style: TextButton.styleFrom(foregroundColor: Colors.red),
                      child: const Text('Delete'),
                    ),
                  ],
                );
              },
            );
          },
          onDismissed: (direction) {
            _deleteProduct(product);
          },
          child: FadeSlideIn(
            key: ValueKey('in_${product.id}'),
            delay: FadeSlideIn.stagger(index),
            child: ProductCard(
            product: product,
            onSetRack: () => showRackDialog(context, product,
                allProducts: _catalogProducts),
            onDelete: () => _deleteProduct(product),
            showPurchasePrice: showPurchasePrices,
            showSalesInfo: _currentSortOption == ProductSortOption.highSelling,
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => kIsWeb
                    ? AddProductWebScreen(
                        product: product,
                        products: products,
                        index: index,
                      )
                    : AddProductScreen(
                        product: product,
                        products: products,
                        index: index,
                      ),
              ),
            ),
          ),
          ),
        );
      },
    );
  }

  /// Calculates precise aspect ratio for grid items based on visible content
  double _calculatePreciseAspectRatio(BuildContext context) {
    const double imageHeight = 180.0;
    const double baseInfoHeight = 120.0;
    const double cardPadding = 8.0;

    double additionalHeight = 0;

    if (showPurchasePrices) {
      additionalHeight += 120.0;
    }

    if (_currentSortOption == ProductSortOption.highSelling) {
      additionalHeight += 20.0;
    }

    final totalHeight =
        imageHeight + baseInfoHeight + additionalHeight + cardPadding;

    final screenWidth = MediaQuery.of(context).size.width;
    final crossAxisCount = _getCrossAxisCount(context);
    final spacing = _getGridSpacing(context);

    final horizontalPadding = spacing * 2;
    final totalSpacing = spacing * (crossAxisCount - 1);
    final availableWidth = screenWidth - horizontalPadding - totalSpacing;
    final cardWidth = availableWidth / crossAxisCount;

    final aspectRatio = cardWidth / totalHeight;

    return aspectRatio;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }
}

/// Mobile Category Filter Sheet with Grid Layout and Search
class _CategoryFilterSheet extends StatefulWidget {
  final List<MapEntry<String, int>> categories;
  final List<MapEntry<String, int>> Function(String category) subcategoriesFor;
  final String Function(String sub) subcategoryLabel;
  final int totalCount;
  final String? selectedCategory;
  final String? selectedSubcategory;
  final Color Function(String) getCategoryColor;
  final void Function(String? category, String? subcategory) onSelected;

  /// Shown in a dialog (wide screens) instead of a draggable bottom sheet.
  final bool inDialog;

  const _CategoryFilterSheet({
    this.inDialog = false,
    required this.categories,
    required this.subcategoriesFor,
    required this.subcategoryLabel,
    required this.totalCount,
    required this.selectedCategory,
    required this.selectedSubcategory,
    required this.getCategoryColor,
    required this.onSelected,
  });

  @override
  State<_CategoryFilterSheet> createState() => _CategoryFilterSheetState();
}

class _CategoryFilterSheetState extends State<_CategoryFilterSheet> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  /// The category whose subcategories are open, or null for the list of
  /// categories. Opens on the selected category when it has subcategories.
  String? _openCategory;

  @override
  void initState() {
    super.initState();
    final selected = widget.selectedCategory;
    if (selected != null && widget.subcategoriesFor(selected).isNotEmpty) {
      _openCategory = selected;
    }
    _searchController.addListener(() {
      setState(() => _query = _searchController.text.trim().toLowerCase());
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _same(String? a, String? b) =>
      a != null && b != null && a.toLowerCase() == b.toLowerCase();

  void _tapCategory(String category) {
    if (widget.subcategoriesFor(category).isEmpty) {
      widget.onSelected(category, null);
      return;
    }
    _searchController.clear();
    setState(() => _openCategory = category);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.inDialog) return _content(context, null);
    return DraggableScrollableSheet(
      initialChildSize: 0.7,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      expand: false,
      builder: _content,
    );
  }

  Widget _content(BuildContext context, ScrollController? scrollController) {
    final open = _openCategory;
    return Builder(
      builder: (context) {
        return Padding(
          padding: EdgeInsets.fromLTRB(16, 12, 16, widget.inDialog ? 12 : 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (open != null)
                    IconButton(
                      icon: const Icon(Icons.arrow_back),
                      tooltip: 'All categories',
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _openCategory = null);
                      },
                    ),
                  Expanded(
                    child: Text(
                      open == null ? 'Filter by category' : open.toUpperCase(),
                      style: const TextStyle(
                          fontSize: 19, fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  hintText: open == null
                      ? 'Search category or subcategory...'
                      : 'Search subcategories...',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _query.isNotEmpty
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
                  fillColor: Colors.grey[100],
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 12),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  children: open == null
                      ? _categoryRows()
                      : _subcategoryRows(open),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _categoryRows() {
    final rows = <Widget>[];
    if (_query.isEmpty) {
      rows.add(_row(
        label: 'All products',
        count: widget.totalCount,
        color: Colors.grey,
        icon: Icons.grid_view,
        selected: widget.selectedCategory == null,
        onTap: () => widget.onSelected(null, null),
      ));
    }
    final subMatches = <Widget>[];
    for (final entry in widget.categories) {
      final category = entry.key;
      final color = widget.getCategoryColor(category);
      final subs = widget.subcategoriesFor(category);
      if (_query.isEmpty || category.toLowerCase().contains(_query)) {
        rows.add(_row(
          label: category.toUpperCase(),
          count: entry.value,
          color: color,
          icon: Icons.category,
          selected: _same(widget.selectedCategory, category),
          subtitle: subs.isEmpty ? null : '${subs.length} subcategories',
          trailingArrow: subs.isNotEmpty,
          onTap: () => _tapCategory(category),
        ));
      }
      // While searching, subcategories that match are listed too, so
      // "elbow" finds "Sanitary › Elbow" in one step.
      if (_query.isNotEmpty) {
        for (final sub in subs) {
          final label = widget.subcategoryLabel(sub.key);
          if (!label.toLowerCase().contains(_query)) continue;
          subMatches.add(_row(
            label: label,
            subtitle: category.toUpperCase(),
            count: sub.value,
            color: color,
            icon: Icons.account_tree_outlined,
            selected: _same(widget.selectedCategory, category) &&
                _same(widget.selectedSubcategory, sub.key),
            onTap: () => widget.onSelected(category, sub.key),
          ));
        }
      }
    }
    rows.addAll(subMatches);
    if (rows.isEmpty) {
      rows.add(const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: Text('Nothing matches')),
      ));
    }
    return rows;
  }

  List<Widget> _subcategoryRows(String category) {
    final color = widget.getCategoryColor(category);
    final subs = widget.subcategoriesFor(category);
    final total = widget.categories
        .firstWhere((e) => _same(e.key, category),
            orElse: () => MapEntry(category, 0))
        .value;
    final inCategory = _same(widget.selectedCategory, category);
    return [
      if (_query.isEmpty)
        _row(
          label: 'All ${category.toUpperCase()}',
          count: total,
          color: color,
          icon: Icons.grid_view,
          selected: inCategory && widget.selectedSubcategory == null,
          onTap: () => widget.onSelected(category, null),
        ),
      for (final sub in subs)
        if (_query.isEmpty ||
            widget.subcategoryLabel(sub.key).toLowerCase().contains(_query))
          _row(
            label: widget.subcategoryLabel(sub.key),
            count: sub.value,
            color: color,
            icon: Icons.account_tree_outlined,
            selected: inCategory && _same(widget.selectedSubcategory, sub.key),
            onTap: () => widget.onSelected(category, sub.key),
          ),
    ];
  }

  Widget _row({
    required String label,
    required int count,
    required Color color,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
    String? subtitle,
    bool trailingArrow = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: selected ? color.withValues(alpha: 0.12) : Colors.grey[50],
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: selected ? color : Colors.grey.shade300,
            width: selected ? 1.6 : 1,
          ),
        ),
        child: ListTile(
          dense: true,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12)),
          onTap: onTap,
          leading: CircleAvatar(
            radius: 16,
            backgroundColor: color.withValues(alpha: 0.15),
            child: Icon(icon, size: 17, color: color),
          ),
          title: Text(
            label,
            style: TextStyle(
              fontSize: 14,
              fontWeight: selected ? FontWeight.bold : FontWeight.w600,
              color: selected ? color : Colors.black87,
            ),
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: subtitle == null
              ? null
              : Text(subtitle, style: const TextStyle(fontSize: 11)),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.grey[700],
                ),
              ),
              if (selected) ...[
                const SizedBox(width: 6),
                Icon(Icons.check_circle, size: 18, color: color),
              ],
              if (trailingArrow) ...[
                const SizedBox(width: 4),
                const Icon(Icons.chevron_right, size: 20),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
