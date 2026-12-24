import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A cart from Record Sale, saved on this device: the bill being made right
/// now (so it survives the app closing) and bills put on hold while serving
/// someone else. Each is a plain JSON map built by RecordSaleScreen.
class SaleDraftService {
  static const _draftKey = 'sale_draft_v1';
  static const _heldKey = 'held_sales_v1';
  static const _pinnedKey = 'pinned_products_v1';

  Future<SharedPreferences?> _prefs() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (e) {
      debugPrint('SaleDraftService: no prefs: $e');
      return null;
    }
  }

  // ---- The bill in progress

  Future<Map<String, dynamic>?> getDraft() async {
    final raw = (await _prefs())?.getString(_draftKey);
    if (raw == null) return null;
    try {
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  /// Saves [draft], or clears it when null.
  Future<void> setDraft(Map<String, dynamic>? draft) async {
    final prefs = await _prefs();
    if (prefs == null) return;
    if (draft == null) {
      await prefs.remove(_draftKey);
    } else {
      await prefs.setString(_draftKey, jsonEncode(draft));
    }
  }

  // ---- Bills on hold, oldest first

  Future<List<Map<String, dynamic>>> getHeld() async {
    final raw = (await _prefs())?.getString(_heldKey);
    if (raw == null) return [];
    try {
      return [
        for (final e in jsonDecode(raw) as List)
          Map<String, dynamic>.from(e as Map)
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> setHeld(List<Map<String, dynamic>> held) async {
    final prefs = await _prefs();
    if (prefs == null) return;
    if (held.isEmpty) {
      await prefs.remove(_heldKey);
    } else {
      await prefs.setString(_heldKey, jsonEncode(held));
    }
  }

  // ---- Products pinned to Record Sale's quick-add row

  Future<List<String>> getPinned() async =>
      (await _prefs())?.getStringList(_pinnedKey) ?? [];

  Future<void> setPinned(List<String> ids) async =>
      (await _prefs())?.setStringList(_pinnedKey, ids);
}
