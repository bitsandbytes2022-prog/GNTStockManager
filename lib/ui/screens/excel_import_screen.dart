import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:excel/excel.dart' hide Border;
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../models/product_model.dart';
import '../../services/firebase_service.dart';
import '../../utils/product_excel_columns.dart';
import '../../utils/product_field_parsing.dart';
import '../../utils/quantity.dart';
import 'excel_export_web_stub.dart'
    if (dart.library.html) 'excel_export_web_helper.dart';

// newProduct: a row with no Product ID, to be added. duplicate: such a row
// whose name + size already exists (or repeats an earlier row) — shown, but
// left unticked so it isn't added twice by accident.
enum _RowStatus { changed, newProduct, duplicate, unchanged, notFound, error }

class _FieldDiff {
  final String key;
  final String label;
  final String oldText;
  final String newText;

  const _FieldDiff({
    required this.key,
    required this.label,
    required this.oldText,
    required this.newText,
  });
}

class _ImportRow {
  final int rowNumber; // 1-based, matches the row as it appears in Excel
  final String? id;
  final Product? original;
  final Product? merged;
  final List<_FieldDiff> diffs;
  final _RowStatus status;
  final String? message;

  const _ImportRow({
    required this.rowNumber,
    required this.status,
    this.id,
    this.original,
    this.merged,
    this.diffs = const [],
    this.message,
  });

  String get displayName =>
      original?.name ?? merged?.name ?? 'Row $rowNumber';
  String get displaySize => original?.size ?? merged?.size ?? '';
}

class ExcelImportScreen extends StatefulWidget {
  const ExcelImportScreen({super.key});

  @override
  State<ExcelImportScreen> createState() => _ExcelImportScreenState();
}

class _ExcelImportScreenState extends State<ExcelImportScreen> {
  final FirebaseService _firebaseService = FirebaseService();

  bool _isParsing = false;
  bool _isApplying = false;
  String? _fileName;
  String? _parseError;
  List<_ImportRow> _rows = [];
  Set<int> _selectedRowNumbers = {};

  List<_ImportRow> get _changedRows =>
      _rows.where((r) => r.status == _RowStatus.changed).toList();
  List<_ImportRow> get _unchangedRows =>
      _rows.where((r) => r.status == _RowStatus.unchanged).toList();
  List<_ImportRow> get _notFoundRows =>
      _rows.where((r) => r.status == _RowStatus.notFound).toList();
  List<_ImportRow> get _errorRows =>
      _rows.where((r) => r.status == _RowStatus.error).toList();
  List<_ImportRow> get _newRows =>
      _rows.where((r) => r.status == _RowStatus.newProduct).toList();
  List<_ImportRow> get _duplicateRows =>
      _rows.where((r) => r.status == _RowStatus.duplicate).toList();

  /// Rows that can be ticked and applied: updates and new products
  /// (duplicates too, if they really are meant as separate products).
  static bool _selectable(_ImportRow r) =>
      r.status == _RowStatus.changed ||
      r.status == _RowStatus.newProduct ||
      r.status == _RowStatus.duplicate;
  List<_ImportRow> get _selectableRows => _rows.where(_selectable).toList();

  // ── file selection & parsing ──────────────────────────────────────────

  Future<void> _pickAndParseFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['xlsx'],
      withData: true,
    );
    if (result == null || result.files.isEmpty) return;

    final picked = result.files.single;
    Uint8List? bytes = picked.bytes;
    if (bytes == null && !kIsWeb && picked.path != null) {
      bytes = await File(picked.path!).readAsBytes();
    }
    if (bytes == null) {
      setState(() => _parseError = 'Could not read the selected file.');
      return;
    }

    setState(() {
      _isParsing = true;
      _parseError = null;
      _rows = [];
      _selectedRowNumbers = {};
      _fileName = picked.name;
    });

    try {
      final parsed = await _parseWorkbook(bytes);
      setState(() {
        _rows = parsed;
        _selectedRowNumbers = parsed
            .where((r) =>
                r.status == _RowStatus.changed ||
                r.status == _RowStatus.newProduct)
            .map((r) => r.rowNumber)
            .toSet();
      });
    } catch (e) {
      setState(() => _parseError = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isParsing = false);
    }
  }

  Future<List<_ImportRow>> _parseWorkbook(Uint8List bytes) async {
    final excel = Excel.decodeBytes(bytes);
    if (excel.tables.isEmpty) {
      throw Exception('No sheets found in this file.');
    }
    final sheet = excel.tables['Products'] ?? excel.tables.values.first;
    final rows = sheet.rows;
    if (rows.isEmpty) {
      throw Exception('That sheet is empty.');
    }

    String cellText(List<Data?> row, int idx) {
      if (idx < 0 || idx >= row.length) return '';
      return row[idx]?.value?.toString().trim() ?? '';
    }

    final header = rows[0];
    final colKeyByIndex = <int, String>{};
    int? idColIndex;
    int? subcategoryCol; // only read for new products
    for (int c = 0; c < header.length; c++) {
      final text = cellText(header, c);
      if (text.isEmpty) continue;
      final lower = text.toLowerCase();
      if (lower == kProductIdColumnLabel.toLowerCase() ||
          lower.startsWith('product id')) {
        idColIndex = c;
        continue;
      }
      if (lower == kSubcategoryColumnLabel.toLowerCase()) {
        subcategoryCol = c;
        continue;
      }
      for (final col in kProductExcelColumns) {
        if (col['label']!.toLowerCase() == lower) {
          colKeyByIndex[c] = col['key']!;
          break;
        }
      }
    }

    // Without a Product ID column every row is a new product (e.g. the
    // blank template), so the name column has to be there.
    final resolvedIdCol = idColIndex ?? -1;

    if (colKeyByIndex.isEmpty) {
      throw Exception(
        'No recognizable product columns were found in the header row. '
        'Use the template (or an export) so the column names match.',
      );
    }
    if (idColIndex == null && !colKeyByIndex.containsValue('name')) {
      throw Exception(
        'This sheet has no "Product Name" column (and no '
        '"$kProductIdColumnLabel" column to match existing products).',
      );
    }

    final products = await _firebaseService.getCachedProducts();
    final byId = {for (final p in products) p.id: p};
    final existingKeys = {
      for (final p in products) productIdentityKey(p.name, p.size),
    };
    final keysInFile = <String>{};

    final parsedRows = <_ImportRow>[];
    for (int r = 1; r < rows.length; r++) {
      final row = rows[r];
      final id = cellText(row, resolvedIdCol);
      final anyContent = id.isNotEmpty ||
          colKeyByIndex.keys.any((c) => cellText(row, c).isNotEmpty);
      if (!anyContent) continue; // trailing blank row
      // The summary line an export ends with isn't a product.
      if (cellText(row, 0).startsWith('Total Products:')) continue;

      final rowNumber = r + 1;

      // No Product ID: a product to add.
      if (id.isEmpty) {
        final raw = <String, String>{
          for (final e in colKeyByIndex.entries) e.value: cellText(row, e.key),
          if (subcategoryCol != null)
            'subcategory': cellText(row, subcategoryCol),
        };
        final parsed = parseNewProduct(raw);
        final product = parsed.product;
        if (product == null) {
          parsedRows.add(_ImportRow(
            rowNumber: rowNumber,
            status: _RowStatus.error,
            message: '${parsed.error} — row skipped',
          ));
          continue;
        }
        final key = productIdentityKey(product.name, product.size);
        final String? duplicateOf = existingKeys.contains(key)
            ? 'Already in your products'
            : keysInFile.contains(key)
                ? 'Same name and size as an earlier row'
                : null;
        keysInFile.add(key);
        parsedRows.add(_ImportRow(
          rowNumber: rowNumber,
          merged: product,
          status: duplicateOf != null
              ? _RowStatus.duplicate
              : _RowStatus.newProduct,
          message: duplicateOf != null
              ? '$duplicateOf — tick it only if it really is a separate product'
              : null,
        ));
        continue;
      }

      final product = byId[id];
      if (product == null) {
        parsedRows.add(_ImportRow(
          rowNumber: rowNumber,
          status: _RowStatus.notFound,
          id: id,
          message:
              'No product matches this ID (maybe deleted since export) — skipped',
        ));
        continue;
      }

      final fields = <String, dynamic>{};
      String? error;
      for (final entry in colKeyByIndex.entries) {
        final key = entry.value;
        if (!kImportableProductKeys.contains(key)) {
          continue; // derived/stat columns (margin, minSalePrice, totalSold, saleCount) are read-only
        }
        final raw = cellText(row, entry.key);
        switch (key) {
          case 'name':
          case 'size':
          case 'category':
            if (raw.isEmpty) {
              error = '${_labelFor(key)} can\'t be empty';
            }
            fields[key] = raw;
            break;
          case 'rack':
            fields[key] = raw; // blank clears it
            break;
          case 'purchasePrice':
          case 'salePrice':
          case 'wholesalePrice':
            final v = parseRequiredDouble(raw);
            if (v == null) error = 'Invalid ${_labelFor(key)}: "$raw"';
            fields[key] = v ?? 0.0;
            break;
          case 'stock':
            final v = parseStock(raw);
            if (v == null) error = 'Invalid Stock: "$raw"';
            fields[key] = v ?? 0;
            break;
          case 'gst':
          case 'discountReceived':
          case 'sellingDiscount':
            final parsed = parseOptionalPercent(raw);
            if (!parsed.ok) error = 'Invalid ${_labelFor(key)}: "$raw"';
            fields[key] = parsed.value;
            break;
        }
        if (error != null) break;
      }

      if (error != null) {
        parsedRows.add(_ImportRow(
          rowNumber: rowNumber,
          status: _RowStatus.error,
          id: id,
          original: product,
          message: error,
        ));
        continue;
      }

      final merged = mergeProductFields(product, fields);
      final diffs = _computeDiffs(product, merged, fields.keys);
      parsedRows.add(_ImportRow(
        rowNumber: rowNumber,
        id: id,
        original: product,
        merged: merged,
        diffs: diffs,
        status: diffs.isEmpty ? _RowStatus.unchanged : _RowStatus.changed,
      ));
    }

    return parsedRows;
  }

  // ── parsing helpers ───────────────────────────────────────────────────

  String _labelFor(String key) =>
      kProductExcelColumns.firstWhere((c) => c['key'] == key)['label']!;

  List<_FieldDiff> _computeDiffs(
      Product original, Product merged, Iterable<String> touchedKeys) {
    final diffs = <_FieldDiff>[];
    for (final key in touchedKeys) {
      if (!kImportableProductKeys.contains(key)) continue;
      final oldText = _displayValue(key, original);
      final newText = _displayValue(key, merged);
      if (oldText != newText) {
        diffs.add(_FieldDiff(
          key: key,
          label: _labelFor(key),
          oldText: oldText,
          newText: newText,
        ));
      }
    }
    return diffs;
  }

  String _displayValue(String key, Product p) {
    switch (key) {
      case 'name':
        return p.name;
      case 'size':
        return p.size;
      case 'category':
        return p.category;
      case 'rack':
        return (p.rack ?? '').isEmpty ? '—' : p.rack!;
      case 'purchasePrice':
        return '₹${p.purchasePrice.toStringAsFixed(2)}';
      case 'salePrice':
        return '₹${p.salePrice.toStringAsFixed(2)}';
      case 'wholesalePrice':
        return '₹${p.effectiveWholesalePrice.toStringAsFixed(2)}';
      case 'stock':
        return formatQty(p.stock);
      case 'gst':
        return p.gst != null ? '${p.gst!.toStringAsFixed(1)}%' : '—';
      case 'discountReceived':
        return p.discountReceived != null
            ? '${p.discountReceived!.toStringAsFixed(1)}%'
            : '—';
      case 'sellingDiscount':
        return p.sellingDiscount != null
            ? '${p.sellingDiscount!.toStringAsFixed(1)}%'
            : '—';
      default:
        return '';
    }
  }

  // ── apply ──────────────────────────────────────────────────────────────

  static String _plural(int n, String word) => '$n $word${n == 1 ? '' : 's'}';

  /// "Add 12 products & update 3" — what the apply button will do.
  String _applySummary(int adds, int updates) => [
        if (adds > 0) 'add ${_plural(adds, 'product')}',
        if (updates > 0) 'update ${_plural(updates, 'product')}',
      ].join(' & ');

  Future<void> _applyChanges() async {
    final toApply = _selectableRows
        .where((r) => _selectedRowNumbers.contains(r.rowNumber))
        .toList();
    if (toApply.isEmpty) return;
    final toUpdate =
        toApply.where((r) => r.status == _RowStatus.changed).toList();
    final toAdd =
        toApply.where((r) => r.status != _RowStatus.changed).toList();
    final summary = _applySummary(toAdd.length, toUpdate.length);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Apply import?'),
        content: Text(
          'This will $summary in your inventory right away. Make sure '
          'you\'ve reviewed the rows below.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Apply'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _isApplying = true);
    try {
      const chunkSize = 400; // stay well under Firestore's 500-write batch cap
      final updated = toUpdate.map((r) => r.merged!).toList();
      for (int i = 0; i < updated.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, updated.length);
        await _firebaseService.batchUpdateProducts(updated.sublist(i, end));
      }
      final added = toAdd.map((r) => r.merged!).toList();
      for (int i = 0; i < added.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, added.length);
        await _firebaseService.batchAddProducts(added.sublist(i, end));
      }
      _firebaseService.invalidateCache();

      if (mounted) {
        final done = [
          if (added.isNotEmpty) 'Added ${_plural(added.length, 'product')}',
          if (updated.isNotEmpty) 'updated ${_plural(updated.length, 'product')}',
        ].join(', ');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(done[0].toUpperCase() + done.substring(1)),
            backgroundColor: Colors.green,
          ),
        );
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Update failed: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isApplying = false);
    }
  }

  void _toggleRow(int rowNumber, bool? selected) {
    setState(() {
      if (selected == true) {
        _selectedRowNumbers.add(rowNumber);
      } else {
        _selectedRowNumbers.remove(rowNumber);
      }
    });
  }

  /// Ticks every update and new product (not duplicates), or clears all.
  void _toggleSelectAllChanged() {
    final usual = _rows
        .where((r) =>
            r.status == _RowStatus.changed ||
            r.status == _RowStatus.newProduct)
        .map((r) => r.rowNumber);
    setState(() {
      final allSelected =
          usual.isNotEmpty && usual.every(_selectedRowNumbers.contains);
      if (allSelected) {
        _selectedRowNumbers.clear();
      } else {
        _selectedRowNumbers.addAll(usual);
      }
    });
  }

  // ── template ───────────────────────────────────────────────────────────

  /// Columns of the blank template for adding products.
  static const List<String> _templateKeys = [
    'name',
    'size',
    'category',
    'rack',
    'purchasePrice',
    'salePrice',
    'wholesalePrice',
    'stock',
    'gst',
  ];

  Future<void> _downloadTemplate() async {
    try {
      final excel = Excel.createExcel();
      final sheet = excel['Products'];
      final help = excel['How to fill'];
      if (excel.sheets.containsKey('Sheet1')) excel.delete('Sheet1');

      final headerStyle = CellStyle(
        bold: true,
        backgroundColorHex: ExcelColor.fromHexString('#1565C0'),
        fontColorHex: ExcelColor.fromHexString('#FFFFFF'),
      );
      final headers = [
        for (final k in _templateKeys.take(3)) _labelFor(k),
        kSubcategoryColumnLabel,
        for (final k in _templateKeys.skip(3)) _labelFor(k),
      ];
      for (var c = 0; c < headers.length; c++) {
        final cell =
            sheet.cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: 0));
        cell.value = TextCellValue(headers[c]);
        cell.cellStyle = headerStyle;
        sheet.setColumnWidth(c, c == 0 ? 32 : 16);
      }

      // The example lives on its own sheet so it's never imported.
      final example = [
        'End Cap', '4 Inch', 'Sanitary', 'PVC', '45', '70', '55', '20', '18',
      ];
      final notes = [
        'Fill one row per product on the "Products" sheet, then import it.',
        'Needed: Product Name, Purchase Price, Sale Price.',
        'Optional: Size, Category (blank = Uncategorized), Subcategory, '
            'Wholesale Price, Stock (blank = 0), GST %.',
        'Each size is its own row (End Cap 3 Inch, End Cap 4 Inch...).',
        'A row with the same name and size as an existing product is '
            'flagged and not added unless you tick it.',
      ];
      for (var c = 0; c < headers.length; c++) {
        help.cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: 0))
          ..value = TextCellValue(headers[c])
          ..cellStyle = headerStyle;
        help
            .cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: 1))
            .value = TextCellValue(example[c]);
      }
      for (var i = 0; i < notes.length; i++) {
        help
            .cell(CellIndex.indexByColumnRow(columnIndex: 0, rowIndex: 3 + i))
            .value = TextCellValue(notes[i]);
      }

      final bytes = excel.encode();
      if (bytes == null) throw Exception('Failed to build the template');
      const fileName = 'new_products_template.xlsx';
      if (kIsWeb) {
        downloadExcelOnWeb(bytes, fileName);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Template downloaded')),
          );
        }
        return;
      }
      Directory dir;
      if (Platform.isAndroid &&
          await Directory('/storage/emulated/0/Download').exists()) {
        dir = Directory('/storage/emulated/0/Download');
      } else {
        dir = await getApplicationDocumentsDirectory();
      }
      final path = '${dir.path}/$fileName';
      await File(path).writeAsBytes(bytes);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Template saved to $path')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save template: $e'),
              backgroundColor: Colors.red),
        );
      }
    }
  }

  // ── UI ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.grey.shade100,
      appBar: AppBar(
        title: const Text('Import from Excel'),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: _rows.isEmpty && _parseError == null
          ? _buildIntro()
          : _buildReview(),
    );
  }

  Widget _buildIntro() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.upload_file_outlined, size: 64, color: Colors.blue.shade300),
            const SizedBox(height: 16),
            const Text(
              'Add or edit products in bulk with Excel',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.blue.shade50,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.blue.shade100),
              ),
              child: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _StepLine(number: '1', text: 'Export to Excel (with "Group by Size" off)'),
                  SizedBox(height: 8),
                  _StepLine(number: '2', text: 'Edit it in Excel, or upload it to Google Sheets and edit there'),
                  SizedBox(height: 8),
                  _StepLine(number: '3', text: 'Download it back as .xlsx and pick it below'),
                  SizedBox(height: 8),
                  _StepLine(number: '4', text: "Don't touch the \"Product ID\" column — that's what matches each row back to a product"),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.green.shade50,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.green.shade100),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Adding new products',
                      style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: Colors.green.shade900)),
                  const SizedBox(height: 6),
                  Text(
                    'Download the template, fill one row per product (name, '
                    'size, category, purchase & sale price, stock…) and pick '
                    'it below. Rows without a Product ID — in the template or '
                    'added at the bottom of an export — become new products.',
                    style:
                        TextStyle(fontSize: 12, color: Colors.green.shade900),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _downloadTemplate,
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: const Text('Download template'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            if (_parseError != null) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.red.shade200),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline, color: Colors.red.shade700, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_parseError!,
                          style: TextStyle(color: Colors.red.shade700, fontSize: 13)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
            FilledButton.icon(
              onPressed: _isParsing ? null : _pickAndParseFile,
              icon: _isParsing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.folder_open),
              label: Text(_isParsing ? 'Reading file...' : 'Choose Excel File (.xlsx)'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReview() {
    final usual = _rows.where((r) =>
        r.status == _RowStatus.changed || r.status == _RowStatus.newProduct);
    final allChangedSelected = usual.isNotEmpty &&
        usual.every((r) => _selectedRowNumbers.contains(r.rowNumber));
    final selected = _selectableRows
        .where((r) => _selectedRowNumbers.contains(r.rowNumber));
    final selectedCount = selected.length;
    final selectedUpdates =
        selected.where((r) => r.status == _RowStatus.changed).length;
    final selectedAdds = selectedCount - selectedUpdates;

    return Column(
      children: [
        Container(
          width: double.infinity,
          color: Colors.white,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.description_outlined, size: 16, color: Colors.grey[600]),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(_fileName ?? '',
                        style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                        overflow: TextOverflow.ellipsis),
                  ),
                  TextButton(
                    onPressed: _isApplying ? null : _pickAndParseFile,
                    child: const Text('Change file'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (_newRows.isNotEmpty)
                    _CountChip(
                        label: '${_newRows.length} new',
                        color: Colors.green,
                        icon: Icons.add_circle_outline),
                  if (_duplicateRows.isNotEmpty)
                    _CountChip(
                        label: '${_plural(_duplicateRows.length, 'possible duplicate')}',
                        color: Colors.amber,
                        icon: Icons.copy_all_outlined),
                  _CountChip(
                      label: '${_changedRows.length} changed',
                      color: Colors.blue,
                      icon: Icons.edit_outlined),
                  _CountChip(
                      label: '${_unchangedRows.length} unchanged',
                      color: Colors.grey,
                      icon: Icons.check_circle_outline),
                  if (_notFoundRows.isNotEmpty)
                    _CountChip(
                        label: '${_notFoundRows.length} not found',
                        color: Colors.orange,
                        icon: Icons.help_outline),
                  if (_errorRows.isNotEmpty)
                    _CountChip(
                        label: '${_errorRows.length} error${_errorRows.length == 1 ? '' : 's'}',
                        color: Colors.red,
                        icon: Icons.error_outline),
                ],
              ),
            ],
          ),
        ),
        if (_selectableRows.isNotEmpty)
          Container(
            width: double.infinity,
            color: Colors.blue.shade50,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Checkbox(
                  value: allChangedSelected,
                  onChanged: (_) => _toggleSelectAllChanged(),
                ),
                const Text('Select all new & changed',
                    style: TextStyle(fontSize: 13)),
                const Spacer(),
                Text('$selectedCount selected',
                    style: TextStyle(fontSize: 12, color: Colors.grey[600])),
              ],
            ),
          ),
        Expanded(
          child: _rows.isEmpty
              ? const Center(child: Text('No data rows found in that sheet.'))
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: _rows.length,
                  itemBuilder: (context, index) => _buildRowCard(_rows[index]),
                ),
        ),
        SafeArea(
          top: false,
          child: Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [
                BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 10, offset: const Offset(0, -2)),
              ],
            ),
            child: FilledButton.icon(
              onPressed: (selectedCount == 0 || _isApplying) ? null : _applyChanges,
              icon: _isApplying
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.cloud_upload_outlined),
              label: Text(_isApplying
                  ? 'Applying...'
                  : selectedCount == 0
                      ? 'Select rows to apply'
                      : () {
                          final s = _applySummary(selectedAdds, selectedUpdates);
                          return s[0].toUpperCase() + s.substring(1);
                        }()),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRowCard(_ImportRow row) {
    final Color accent;
    switch (row.status) {
      case _RowStatus.changed:
        accent = Colors.blue;
        break;
      case _RowStatus.newProduct:
        accent = Colors.green;
        break;
      case _RowStatus.duplicate:
        accent = Colors.amber.shade800;
        break;
      case _RowStatus.unchanged:
        accent = Colors.grey;
        break;
      case _RowStatus.notFound:
        accent = Colors.orange;
        break;
      case _RowStatus.error:
        accent = Colors.red;
        break;
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: accent.withOpacity(0.3)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_selectable(row))
              Checkbox(
                value: _selectedRowNumbers.contains(row.rowNumber),
                onChanged: (v) => _toggleRow(row.rowNumber, v),
              )
            else
              Padding(
                padding: const EdgeInsets.only(top: 10, right: 4),
                child: Icon(
                  row.status == _RowStatus.unchanged
                      ? Icons.check_circle_outline
                      : row.status == _RowStatus.notFound
                          ? Icons.help_outline
                          : Icons.error_outline,
                  size: 20,
                  color: accent,
                ),
              ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          row.displaySize.isNotEmpty
                              ? '${row.displayName} (${row.displaySize})'
                              : row.displayName,
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                        ),
                      ),
                      Text('Row ${row.rowNumber}',
                          style: TextStyle(fontSize: 10, color: Colors.grey[500])),
                    ],
                  ),
                  if (row.message != null) ...[
                    const SizedBox(height: 4),
                    Text(row.message!, style: TextStyle(fontSize: 12, color: accent)),
                  ],
                  if (row.status == _RowStatus.newProduct ||
                      row.status == _RowStatus.duplicate) ...[
                    const SizedBox(height: 6),
                    Text(
                      _newProductSummary(row.merged!),
                      style: TextStyle(fontSize: 11, color: Colors.grey[700]),
                    ),
                  ],
                  if (row.diffs.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: row.diffs.map((d) {
                        return Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.blue.shade50,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '${d.label}: ${d.oldText} → ${d.newText}',
                            style: TextStyle(fontSize: 11, color: Colors.blue.shade800),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _newProductSummary(Product p) => [
      p.subcategory == null ? p.category : '${p.category} › ${p.subcategory}',
      'Buy ₹${p.purchasePrice.toStringAsFixed(2)}',
      'Sell ₹${p.salePrice.toStringAsFixed(2)}',
      if (p.wholesalePrice != null)
        'Wholesale ₹${p.wholesalePrice!.toStringAsFixed(2)}',
      'Stock ${formatQty(p.stock)}',
      if (p.gst != null) 'GST ${p.gst!.toStringAsFixed(0)}%',
    ].join(' · ');

class _StepLine extends StatelessWidget {
  final String number;
  final String text;
  const _StepLine({required this.number, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 18,
          height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.blue.shade700,
            shape: BoxShape.circle,
          ),
          child: Text(number,
              style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: TextStyle(fontSize: 12, color: Colors.blue.shade900)),
        ),
      ],
    );
  }
}

class _CountChip extends StatelessWidget {
  final String label;
  final MaterialColor color;
  final IconData icon;
  const _CountChip({required this.label, required this.color, required this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.shade200),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color.shade700),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 11, color: color.shade700, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}
