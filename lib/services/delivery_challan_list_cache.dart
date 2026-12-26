import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/delivery_challan.dart';

/// Sparkle-style challan cache:
/// lightweight rows for the list, one full JSON file per Id for edit/print.
class DeliveryChallanListCache {
  DeliveryChallanListCache._();
  static final DeliveryChallanListCache instance = DeliveryChallanListCache._();

  final Map<String, List<DeliveryChallanModel>> _memoryRows = {};
  Directory? _root;

  String _baseKey(String clientCode, int branchId) =>
      '${clientCode.trim().toLowerCase()}_$branchId';

  Future<Directory> _baseDir(String clientCode, int branchId) async {
    if (_root == null) {
      final docs = await getApplicationDocumentsDirectory();
      _root = Directory('${docs.path}/delivery_challan_cache');
      if (!await _root!.exists()) {
        await _root!.create(recursive: true);
      }
    }
    final dir = Directory('${_root!.path}/${_baseKey(clientCode, branchId)}');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _rowsFile(String clientCode, int branchId) async {
    final dir = await _baseDir(clientCode, branchId);
    return File('${dir.path}/rows.json');
  }

  Future<Directory> _fullDir(String clientCode, int branchId) async {
    final dir = await _baseDir(clientCode, branchId);
    final full = Directory('${dir.path}/full');
    if (!await full.exists()) {
      await full.create(recursive: true);
    }
    return full;
  }

  List<DeliveryChallanModel>? readMemoryRows(String clientCode, int branchId) =>
      _memoryRows[_baseKey(clientCode, branchId)];

  void putMemoryRows(
    String clientCode,
    int branchId,
    List<DeliveryChallanModel> rows,
  ) {
    _memoryRows[_baseKey(clientCode, branchId)] =
        List<DeliveryChallanModel>.from(rows);
  }

  /// Drop in-memory rows so the next login cannot paint the previous session.
  void clearMemory() {
    _memoryRows.clear();
  }

  Future<List<DeliveryChallanModel>> loadRows(
    String clientCode,
    int branchId,
  ) async {
    final mem = readMemoryRows(clientCode, branchId);
    if (mem != null && mem.isNotEmpty) return List<DeliveryChallanModel>.from(mem);

    try {
      final file = await _rowsFile(clientCode, branchId);
      if (!await file.exists()) return const [];
      final text = await file.readAsString();
      if (text.isEmpty) return const [];
      final rows = text.length > 20000
          ? await compute(decodeCachedChallanRows, text)
          : decodeCachedChallanRows(text);
      if (rows.isEmpty) return const [];
      _memoryRows[_baseKey(clientCode, branchId)] = rows;
      return List<DeliveryChallanModel>.from(rows);
    } catch (e) {
      debugPrint('DeliveryChallanListCache.loadRows: $e');
      return const [];
    }
  }

  Future<void> saveRows(
    String clientCode,
    int branchId,
    List<DeliveryChallanModel> rows,
  ) async {
    putMemoryRows(clientCode, branchId, rows);
    try {
      final file = await _rowsFile(clientCode, branchId);
      final path = file.path;
      final snapshot = List<DeliveryChallanModel>.from(rows);
      if (snapshot.length > 200) {
        await Isolate.run(() => writeCachedChallanRows(path, snapshot));
      } else {
        writeCachedChallanRows(path, snapshot);
      }
    } catch (e) {
      debugPrint('DeliveryChallanListCache.saveRows: $e');
    }
  }

  Future<void> saveRawJsonById(
    String clientCode,
    int branchId,
    int id,
    String rawJson,
  ) async {
    if (id == 0 || rawJson.isEmpty) return;
    try {
      final dir = await _fullDir(clientCode, branchId);
      await File('${dir.path}/$id.json').writeAsString(rawJson, flush: false);
    } catch (e) {
      debugPrint('DeliveryChallanListCache.saveRawJsonById: $e');
    }
  }

  /// Write full challan files after the list is already on screen.
  Future<void> saveRawJsonBatch(
    String clientCode,
    int branchId,
    List<({int id, String json})> raw,
  ) async {
    if (raw.isEmpty) return;
    try {
      final dir = await _fullDir(clientCode, branchId);
      final path = dir.path;
      final snapshot = List<({int id, String json})>.from(raw);
      await Isolate.run(() => writeCachedChallanFullBatch(path, snapshot));
    } catch (e) {
      debugPrint('DeliveryChallanListCache.saveRawJsonBatch: $e');
    }
  }

  Future<DeliveryChallanModel?> loadFullById(
    String clientCode,
    int branchId,
    int id,
  ) async {
    if (id == 0) return null;
    try {
      final dir = await _fullDir(clientCode, branchId);
      final file = File('${dir.path}/$id.json');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      return DeliveryChallanModel.fromJson(Map<String, dynamic>.from(decoded));
    } catch (e) {
      debugPrint('DeliveryChallanListCache.loadFullById: $e');
      return null;
    }
  }

  /// Old list cache stored every nested item in one file. Delete it unread
  /// when it is large enough to freeze the challan list.
  Future<void> discardOversizedLegacyListCache(
    String clientCode,
    int branchId,
  ) async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final safe = 'delivery_challan_${clientCode}_$branchId'
          .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final file = File('${docs.path}/list_cache/$safe.json');
      if (await file.exists() && await file.length() > 400000) {
        await file.delete();
      }
    } catch (_) {}
  }
}

List<DeliveryChallanModel> decodeCachedChallanRows(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! List) return const [];
  final rows = <DeliveryChallanModel>[];
  for (final raw in decoded) {
    if (raw is! Map) continue;
    try {
      rows.add(
        DeliveryChallanModel.fromListJson(Map<String, dynamic>.from(raw)),
      );
    } catch (_) {}
  }
  rows.sort((a, b) => b.id.compareTo(a.id));
  return rows;
}

void writeCachedChallanRows(String path, List<DeliveryChallanModel> rows) {
  final payload = <Map<String, dynamic>>[];
  for (final row in rows) {
    payload.add(row.toJson()..['ChallanDetails'] = <dynamic>[]);
  }
  File(path).writeAsStringSync(jsonEncode(payload), flush: false);
}

void writeCachedChallanFullBatch(
  String dirPath,
  List<({int id, String json})> raw,
) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  for (final item in raw) {
    if (item.id == 0 || item.json.isEmpty) continue;
    File('${dir.path}/${item.id}.json').writeAsStringSync(item.json, flush: false);
  }
}
