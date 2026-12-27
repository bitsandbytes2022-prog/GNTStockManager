import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/thermal_print.dart';

/// Service for managing app settings and preferences
class SettingsService {
  // Singleton pattern
  SettingsService._internal();
  static final SettingsService _instance = SettingsService._internal();
  factory SettingsService() => _instance;

  static const String _defaultCategoryKey = 'default_category';
  static const String _recentSearchesKey = 'recent_product_searches';
  static const int _maxRecentSearches = 8;
  static const String _thermalOffsetKey = 'thermal_print_offset_mm';
  static const String _thermalPageLengthKey = 'thermal_print_page_length_mm';
  static const String _showBankDetailsKey = 'show_bank_details_on_bill';
  static const String _showUpiQrKey = 'show_upi_qr_on_bill';

  // Cache the SharedPreferences instance for better performance
  static SharedPreferences? _prefsInstance;

  /// Get SharedPreferences instance with error handling
  Future<SharedPreferences?> _getPrefs() async {
    try {
      _prefsInstance ??= await SharedPreferences.getInstance();
      return _prefsInstance;
    } catch (e) {
      debugPrint('❌ Error getting SharedPreferences: $e');
      if (kIsWeb) {
        debugPrint('⚠️  Web: Make sure localStorage is enabled in your browser');
      }
      return null;
    }
  }

  /// Get the default category preference
  Future<String?> getDefaultCategory() async {
    try {
      final prefs = await _getPrefs();
      if (prefs == null) return null;

      final value = prefs.getString(_defaultCategoryKey);
      debugPrint('📖 Retrieved default category: $value');
      return value;
    } catch (e) {
      debugPrint('❌ Error getting default category: $e');
      return null;
    }
  }

  /// Set the default category preference
  Future<bool> setDefaultCategory(String category) async {
    try {
      final prefs = await _getPrefs();
      if (prefs == null) return false;

      final success = await prefs.setString(_defaultCategoryKey, category);
      if (success) {
        debugPrint('✅ Saved default category: $category');
      } else {
        debugPrint('❌ Failed to save default category');
      }
      return success;
    } catch (e) {
      debugPrint('❌ Error setting default category: $e');
      return false;
    }
  }

  /// Clear the default category preference
  Future<bool> clearDefaultCategory() async {
    try {
      final prefs = await _getPrefs();
      if (prefs == null) return false;

      final success = await prefs.remove(_defaultCategoryKey);
      if (success) {
        debugPrint('🗑️  Cleared default category');
      }
      return success;
    } catch (e) {
      debugPrint('❌ Error clearing default category: $e');
      return false;
    }
  }

  /// Recent product-search terms, most recent first, for quick-tap chips on
  /// the Record Sale screen.
  Future<List<String>> getRecentSearches() async {
    try {
      final prefs = await _getPrefs();
      if (prefs == null) return [];
      return prefs.getStringList(_recentSearchesKey) ?? [];
    } catch (e) {
      debugPrint('❌ Error getting recent searches: $e');
      return [];
    }
  }

  /// Records a committed search term, moving it to the front (LRU) and
  /// capping the list at [_maxRecentSearches].
  Future<void> addRecentSearch(String term) async {
    final value = term.trim();
    if (value.isEmpty) return;

    try {
      final prefs = await _getPrefs();
      if (prefs == null) return;

      final current = prefs.getStringList(_recentSearchesKey) ?? [];
      current.removeWhere((s) => s.toLowerCase() == value.toLowerCase());
      current.insert(0, value);

      await prefs.setStringList(
        _recentSearchesKey,
        current.take(_maxRecentSearches).toList(),
      );
    } catch (e) {
      debugPrint('❌ Error saving recent search: $e');
    }
  }

  /// Removes a single recent-search entry (e.g. the user dismissed its chip).
  Future<void> removeRecentSearch(String term) async {
    try {
      final prefs = await _getPrefs();
      if (prefs == null) return;

      final current = prefs.getStringList(_recentSearchesKey) ?? [];
      current.removeWhere((s) => s.toLowerCase() == term.toLowerCase());
      await prefs.setStringList(_recentSearchesKey, current);
    } catch (e) {
      debugPrint('❌ Error removing recent search: $e');
    }
  }

  /// Left/right nudge (mm, positive = right) for thermal receipts printed on
  /// a narrow roll centred inside a wider printer.
  Future<double> getThermalOffsetMm() async {
    try {
      final prefs = await _getPrefs();
      return prefs?.getDouble(_thermalOffsetKey) ?? 0;
    } catch (e) {
      debugPrint('❌ Error getting thermal offset: $e');
      return 0;
    }
  }

  Future<void> setThermalOffsetMm(double value) async {
    try {
      final prefs = await _getPrefs();
      await prefs?.setDouble(_thermalOffsetKey, value);
    } catch (e) {
      debugPrint('❌ Error saving thermal offset: $e');
    }
  }

  /// Length (mm) of each page of a thermal receipt — must not exceed the
  /// paper length the printer is set to, or the browser crops each page.
  Future<double> getThermalPageLengthMm() async {
    try {
      final prefs = await _getPrefs();
      return prefs?.getDouble(_thermalPageLengthKey) ??
          thermalPageLengthDefaultMm;
    } catch (e) {
      debugPrint('❌ Error getting thermal page length: $e');
      return thermalPageLengthDefaultMm;
    }
  }

  Future<void> setThermalPageLengthMm(double value) async {
    try {
      final prefs = await _getPrefs();
      await prefs?.setDouble(_thermalPageLengthKey, value);
    } catch (e) {
      debugPrint('❌ Error saving thermal page length: $e');
    }
  }

  /// Whether bills print the shop's bank details (see BankDetails). Shown
  /// by default; the last choice made on a bill is remembered.
  Future<bool> getShowBankDetails() async {
    try {
      final prefs = await _getPrefs();
      return prefs?.getBool(_showBankDetailsKey) ?? true;
    } catch (e) {
      debugPrint('❌ Error getting bank details setting: $e');
      return true;
    }
  }

  /// Whether bills and receipts print a UPI "scan to pay" QR. Shown by
  /// default; the last choice made on a bill is remembered.
  Future<bool> getShowUpiQr() async {
    try {
      final prefs = await _getPrefs();
      return prefs?.getBool(_showUpiQrKey) ?? true;
    } catch (e) {
      debugPrint('❌ Error getting UPI QR setting: $e');
      return true;
    }
  }

  Future<void> setShowUpiQr(bool value) async {
    try {
      final prefs = await _getPrefs();
      await prefs?.setBool(_showUpiQrKey, value);
    } catch (e) {
      debugPrint('❌ Error saving UPI QR setting: $e');
    }
  }

  Future<void> setShowBankDetails(bool value) async {
    try {
      final prefs = await _getPrefs();
      await prefs?.setBool(_showBankDetailsKey, value);
    } catch (e) {
      debugPrint('❌ Error saving bank details setting: $e');
    }
  }
}
