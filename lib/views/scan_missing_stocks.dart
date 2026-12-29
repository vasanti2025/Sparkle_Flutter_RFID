import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:rfid_flutter/utils/app_fonts.dart';

import '../l10n/l10n_extension.dart';
import '../models/bulk_item.dart';
import '../models/wholesale_master.dart';
import '../services/api_service.dart';
import '../services/pref_service.dart';
import '../services/rfid_service.dart';
import '../utils/client_item_display.dart';
import '../utils/product_image.dart';
import '../utils/scan_key.dart';
import '../utils/user_facing_error.dart';
import '../viewmodels/dashboard_view_model.dart';
import '../viewmodels/product_view_model.dart';
import '../viewmodels/settings_view_model.dart';
import 'widgets/scan_bottom_bar.dart';
import 'widgets/scan_branch_counter_dialog.dart';

final Map<String, List<BulkItem>> _missingStockMemory = {};
final Map<String, Set<String>> _missingMatchedMemory = {};

String _missingItemKey(BulkItem item) {
  return (item.epc.isNotEmpty
          ? item.epc
          : (item.rfid.isNotEmpty ? item.rfid : item.itemCode))
      .trim()
      .toUpperCase();
}

bool _isMatchedStockStatus(String status) {
  switch (status.trim().toLowerCase()) {
    case 'match':
    case 'matched':
    case 'found':
    case 'scanned':
      return true;
    default:
      return false;
  }
}

/// Parsed on the caller. A background isolate copies the whole payload and
/// makes a large list slower, not faster.
List<BulkItem> parseStockTakingRows(List<dynamic> raw) {
  final out = <BulkItem>[];
  final seen = <String>{};
  for (final row in raw) {
    if (row is! Map) continue;
    final item = BulkItem.fromStockTaking(row);
    if (_isMatchedStockStatus(item.status)) continue;
    final key = _missingItemKey(item);
    if (key.isEmpty || !seen.add(key)) continue;
    out.add(item);
  }
  return out;
}

Future<File> _missingStockCacheFile(String key) async {
  final dir = await getApplicationSupportDirectory();
  final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  return File('${dir.path}/missing_stock_$safe.json');
}

Future<File> _missingMatchedCacheFile(String key) async {
  final dir = await getApplicationSupportDirectory();
  final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  return File('${dir.path}/missing_matched_$safe.json');
}

Future<Set<String>> _readMatchedKeys(String key) async {
  final memory = _missingMatchedMemory[key];
  if (memory != null) return memory;
  try {
    final file = await _missingMatchedCacheFile(key);
    if (!await file.exists()) return {};
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! List) return {};
    final keys = {for (final row in decoded) row.toString().trim().toUpperCase()};
    keys.remove('');
    _missingMatchedMemory[key] = keys;
    return keys;
  } catch (_) {
    return {};
  }
}

Future<void> _writeMatchedKeys(String key, Set<String> keys) async {
  _missingMatchedMemory[key] = keys;
  try {
    final file = await _missingMatchedCacheFile(key);
    await file.writeAsString(jsonEncode(keys.toList()));
  } catch (_) {}
}

List<BulkItem> _dropMatchedItems(List<BulkItem> items, Set<String> matched) {
  if (matched.isEmpty) {
    return [
      for (final item in items)
        if (!_isMatchedStockStatus(item.status)) item,
    ];
  }
  return [
    for (final item in items)
      if (!_isMatchedStockStatus(item.status) && !_itemWasMatched(item, matched))
        item,
  ];
}

bool _itemWasMatched(BulkItem item, Set<String> matched) {
  final identity = _missingItemKey(item);
  if (identity.isNotEmpty && matched.contains(identity)) return true;
  for (final raw in [item.epc, item.rfid, item.tid, item.itemCode]) {
    final key = normalizeScanKey(raw);
    if (key.isNotEmpty && matched.contains(key)) return true;
  }
  return false;
}

Future<List<BulkItem>?> _readMissingStockCache(String key) async {
  try {
    final file = await _missingStockCacheFile(key);
    if (!await file.exists()) return null;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! List) return null;
    final out = <BulkItem>[];
    for (var i = 0; i < decoded.length; i++) {
      final row = decoded[i];
      if (row is Map) out.add(BulkItem.fromMap(Map<String, dynamic>.from(row)));
      if (i > 0 && i % 1500 == 0) await Future<void>.delayed(Duration.zero);
    }
    return out;
  } catch (_) {
    return null;
  }
}

Future<void> _writeMissingStockCache(String key, List<BulkItem> items) async {
  try {
    final file = await _missingStockCacheFile(key);
    final sink = file.openWrite();
    try {
      sink.write('[');
      for (var i = 0; i < items.length; i++) {
        if (i > 0) sink.write(',');
        sink.write(jsonEncode(items[i].toMap()));
        if (i > 0 && i % 1000 == 0) {
          await sink.flush();
          await Future<void>.delayed(Duration.zero);
        }
      }
      sink.write(']');
    } finally {
      await sink.close();
    }
  } catch (_) {}
}

Future<List<BulkItem>> parseStockTakingRowsAsync(List<dynamic> raw) async {
  final out = <BulkItem>[];
  final seen = <String>{};
  for (var i = 0; i < raw.length; i++) {
    final row = raw[i];
    if (row is Map) {
      final item = BulkItem.fromStockTaking(row);
      if (!_isMatchedStockStatus(item.status)) {
        final key = _missingItemKey(item);
        if (key.isNotEmpty && seen.add(key)) out.add(item);
      }
    }
    if (i > 0 && i % 1500 == 0) await Future<void>.delayed(Duration.zero);
  }
  return out;
}

class _MissingRow {
  _MissingRow(this.item);
  final BulkItem item;
  bool matched = false;
  List<String>? _keys;
  double? _gross;

  List<String> get keys {
    if (_keys != null) return _keys!;
    final out = <String>{};
    void add(String raw) => addScanKeyVariants(raw, out.add);
    add(item.epc);
    add(item.rfid);
    add(item.tid);
    add(item.itemCode);
    _keys = out.toList();
    return _keys!;
  }

  double get grossWt => _gross ??= double.tryParse(item.grossWeight) ?? 0.0;
}

class ScanMissingStocksScreen extends StatefulWidget {
  const ScanMissingStocksScreen({super.key});

  @override
  State<ScanMissingStocksScreen> createState() => _ScanMissingStocksScreenState();
}

class _ScanMissingStocksScreenState extends State<ScanMissingStocksScreen> {
  final RfidService _rfid = RfidService();
  StreamSubscription? _tagsSub;
  StreamSubscription? _triggerSub;

  final List<_MissingRow> _rows = [];
  final List<_MissingRow> _visibleRows = [];
  final Map<String, int> _keyToIndex = {};
  final Set<String> _matchedKeys = {};
  int _lookupGen = 0;
  bool _lookupReady = false;

  bool _loading = true;
  bool _saving = false;
  bool _scanning = false;
  bool _scanStartInProgress = false;
  String? _error;
  String _branchName = '';
  int _branchId = 0;
  List<String> _selectedBranches = const [];
  int _counterId = 0;
  String _counterName = '';
  RfidDeviceAssignment? _scanLocation;
  bool _locationPromptOpen = false;
  int _power = 30;
  int _lastTriggerMs = 0;
  int _lastUiMs = 0;
  int _loadReq = 0;
  String _cacheKey = '';
  Timer? _persistTimer;
  late DateTime _stockDate;

  int get _matchedCount => _rows.where((r) => r.matched).length;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _stockDate = DateTime(now.year, now.month, now.day);
    _power = context.read<PrefService>().inventoryPower.clamp(1, 30);
    _rfid.clearSearchTags();
    _tagsSub = _rfid.tagsStream.listen(_onTag);
    _triggerSub = _rfid.triggerStream.listen((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      _toggleScan();
    });
  }

  bool _bootstrapped = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bootstrapped) return;
    _bootstrapped = true;
    final args = ModalRoute.of(context)?.settings.arguments;
    if (args is Map) {
      final raw = args['branches'];
      if (raw is List) {
        _selectedBranches = [
          for (final item in raw)
            if ('$item'.trim().isNotEmpty) '$item'.trim(),
        ];
        if (_selectedBranches.isNotEmpty) {
          _branchName = _selectedBranches.join(', ');
        }
      }
    }
    _showMemoryCacheIfAny();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_loadMissingStocks());
    });
  }

  @override
  void dispose() {
    _persistTimer?.cancel();
    _persistRemainingMissing(flushDisk: true);
    _tagsSub?.cancel();
    _triggerSub?.cancel();
    _rfid.stopScanning();
    super.dispose();
  }

  /// Next open must show only what this scan left unmatched.
  void _persistRemainingMissing({bool flushDisk = false}) {
    if (_cacheKey.isEmpty || _rows.isEmpty) return;
    final matched = _missingMatchedMemory.putIfAbsent(_cacheKey, () => <String>{});
    final remaining = <BulkItem>[];
    for (final row in _rows) {
      final key = _missingItemKey(row.item);
      if (row.matched) {
        if (key.isNotEmpty) matched.add(key);
        for (final scanKey in row.keys) {
          matched.add(scanKey);
        }
      } else if (!_isMatchedStockStatus(row.item.status)) {
        remaining.add(row.item);
      }
    }
    _missingStockMemory[_cacheKey] = remaining;
    if (!flushDisk) {
      _persistTimer?.cancel();
      _persistTimer = Timer(const Duration(milliseconds: 400), () {
        unawaited(_writeMissingStockCache(_cacheKey, remaining));
        unawaited(_writeMatchedKeys(_cacheKey, Set<String>.from(matched)));
      });
      return;
    }
    _persistTimer?.cancel();
    unawaited(_writeMissingStockCache(_cacheKey, remaining));
    unawaited(_writeMatchedKeys(_cacheKey, Set<String>.from(matched)));
  }

  void _applyLocation(RfidDeviceAssignment loc) {
    _branchId = loc.branchId;
    _branchName =
        loc.branchName.trim().isNotEmpty ? loc.branchName.trim() : '${loc.branchId}';
    _counterId = loc.counterId;
    _counterName = loc.counterName.trim();
  }

  Future<bool> _ensureWholesaleBranch({bool promptIfMissing = true}) async {
    final pref = context.read<PrefService>();
    final settings = context.read<SettingsViewModel>();

    if (!pref.isWholesaleLoginUser()) {
      final emp = context.read<DashboardViewModel>().employee;
      _branchId = pref.getBranchId();
      if (_branchId <= 0) _branchId = emp?.defaultBranchId ?? 0;
      _branchName = (emp?.branchName ?? '').trim();
      if (_branchName.isEmpty && _branchId > 0) _branchName = '$_branchId';
      if (_branchId <= 0) {
        if (promptIfMissing) await _alertAssignBranchFromSettings();
        return false;
      }
      return true;
    }

    await settings.ensureDeviceId();
    await settings.loadWholesaleMasters();
    if (!mounted) return false;

    final assigned = settings.assignedBranchesForDevice;
    if (!settings.hasDeviceAssignments || assigned.isEmpty) {
      if (promptIfMissing) await _alertAssignBranchFromSettings();
      _branchId = 0;
      _branchName = '';
      return false;
    }

    final lastId = settings.lastSelectedWholesaleBranchId;
    final lastName = settings.lastSelectedWholesaleBranchName.trim();
    WholesaleBranch? match;
    for (final b in assigned) {
      if (lastId > 0 && b.id == lastId) {
        match = b;
        break;
      }
      if (lastName.isNotEmpty &&
          b.name.trim().toLowerCase() == lastName.toLowerCase()) {
        match = b;
        break;
      }
    }

    match ??= assigned.first;

    _branchId = match.id;
    _branchName = match.name.trim().isNotEmpty ? match.name.trim() : '${match.id}';
    _counterId = pref.getWholesaleCounterId();
    _counterName = pref.getWholesaleCounterName().trim();
    if (_counterId <= 0 && _counterName.isEmpty) {
      final counters =
          settings.scanPopupCountersFor(match.id, branchName: match.name);
      if (counters.length == 1) {
        _counterId = counters.first.id;
        _counterName = counters.first.name;
      }
    }
    return true;
  }

  Future<void> _alertAssignBranchFromSettings() async {
    if (!mounted) return;
    final s = context.sRead;
    await showAppDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.selectBranch, style: AppFonts.poppins(fontWeight: FontWeight.bold)),
        content: Text(
          s.pleaseAssignBranchFromSettings,
          style: AppFonts.poppins(fontSize: 14),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(s.ok)),
        ],
      ),
    );
  }

  void _applySavedBranch() {
    if (_branchId > 0 || _branchName.isNotEmpty) return;
    final pref = context.read<PrefService>();
    if (pref.isWholesaleLoginUser()) {
      final id = pref.getWholesaleBranchId();
      final name = pref.getWholesaleBranchName().trim();
      if (id <= 0 && name.isEmpty) return;
      _branchId = id;
      _branchName = name.isNotEmpty ? name : '$id';
      _counterId = pref.getWholesaleCounterId();
      _counterName = pref.getWholesaleCounterName().trim();
      return;
    }
    final emp = context.read<DashboardViewModel>().employee;
    _branchId = pref.getBranchId();
    if (_branchId <= 0) _branchId = emp?.defaultBranchId ?? 0;
    _branchName = (emp?.defaultBranch ?? emp?.branchName ?? '').trim();
    if (_branchName.isEmpty && _branchId > 0) _branchName = '$_branchId';
  }

  String _cacheKeyFor(String clientCode, List<String> selected) {
    final date = DateFormat('yyyy-MM-dd').format(_stockDate);
    if (selected.isEmpty) {
      return '$clientCode|$_branchId|${_branchName.trim().toLowerCase()}|$date';
    }
    return '$clientCode|${selected.map((name) => name.toLowerCase()).join(',')}|$date';
  }

  void _showMemoryCacheIfAny() {
    final selected = List<String>.from(_selectedBranches);
    if (selected.isEmpty) _applySavedBranch();
    final clientCode =
        context.read<DashboardViewModel>().employee?.clientCode ?? '';
    if (clientCode.isEmpty) return;
    final cacheKey = _cacheKeyFor(clientCode, selected);
    final memory = _missingStockMemory[cacheKey];
    if (memory == null) return;
    _cacheKey = cacheKey;
    final matched = _missingMatchedMemory[cacheKey] ?? <String>{};
    // Rows can paint immediately. Scan stays off until saved match keys are applied.
    _publishRows(_dropMatchedItems(memory, matched), keepLoading: true);
  }

  void _publishRows(List<BulkItem> items, {bool keepLoading = false}) {
    final previouslyMatched = <String>{..._matchedKeys};
    final next = <_MissingRow>[for (final item in items) _MissingRow(item)];
    if (previouslyMatched.isNotEmpty) {
      for (final row in next) {
        if (row.keys.any(previouslyMatched.contains) ||
            previouslyMatched.contains(_missingItemKey(row.item))) {
          row.matched = true;
        }
      }
    }
    final lookupGen = ++_lookupGen;
    _lookupReady = false;
    if (!mounted) return;
    setState(() {
      _rows
        ..clear()
        ..addAll(next);
      _visibleRows
        ..clear()
        ..addAll([
          for (final row in next)
            if (!row.matched) row,
        ]);
      _matchedKeys
        ..clear()
        ..addAll([
          for (final row in next)
            if (row.matched) ...row.keys,
        ]);
      _loading = true;
      _error = null;
    });
    unawaited(_finishLookup(next, lookupGen, keepLoading: keepLoading));
  }

  Future<void> _finishLookup(
    List<_MissingRow> rows,
    int lookupGen, {
    required bool keepLoading,
  }) async {
    _keyToIndex.clear();
    for (var i = 0; i < rows.length; i++) {
      for (final key in rows[i].keys) {
        _keyToIndex.putIfAbsent(key, () => i);
      }
      if (i > 0 && i % 1200 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!mounted || lookupGen != _lookupGen) return;
      }
    }
    if (!mounted || lookupGen != _lookupGen) return;
    setState(() {
      _lookupReady = true;
      if (!keepLoading) _loading = false;
    });
  }

  Future<List<dynamic>?> _missingRowsForBranch({
    required ApiService api,
    required String clientCode,
    required String date,
    required int branchId,
    required String branchName,
  }) async {
    final branchAddress = await api.resolveStockTakingBranchAddress(
      clientCode: clientCode,
      branchId: branchId,
      branchName: branchName,
    );
    if (branchAddress.isEmpty) return null;
    return api.getStockTakingUnmatchedList(
      clientCode: clientCode,
      branchAddress: branchAddress,
      stockTakingDate: date,
      debugTag: 'MissingStock',
    );
  }

  /// One request per branch. The API treats an address array as one joined name.
  Future<List<dynamic>?> _missingRowsForBranches({
    required ApiService api,
    required String clientCode,
    required String date,
    required List<String> branchNames,
    void Function(List<dynamic> soFar)? onPartial,
  }) async {
    final resolved = await Future.wait(
      branchNames.map(
        (name) => api.resolveStockTakingBranchAddress(
          clientCode: clientCode,
          branchName: name,
        ),
      ),
    );
    final addresses = <String>[];
    final seen = <String>{};
    for (final address in resolved) {
      final trimmed = address.trim();
      if (trimmed.isEmpty) continue;
      if (seen.add(trimmed.toLowerCase())) addresses.add(trimmed);
    }
    if (addresses.isEmpty) return null;
    final results = addresses.map((address) async {
      try {
        final rows = await api.getStockTakingUnmatchedList(
          clientCode: clientCode,
          branchAddress: address,
          stockTakingDate: date,
          debugTag: 'MissingStock',
        );
        return (rows: rows, error: null as Object?);
      } catch (e) {
        return (rows: const <dynamic>[], error: e);
      }
    });
    final merged = <dynamic>[];
    Object? lastError;
    var loaded = 0;
    await for (final result in Stream.fromFutures(results)) {
      if (result.error != null) {
        lastError = result.error;
        continue;
      }
      loaded++;
      merged.addAll(result.rows);
      if (onPartial != null && merged.isNotEmpty) {
        onPartial(List<dynamic>.from(merged));
      }
    }
    if (loaded == 0 && lastError != null) throw lastError;
    return merged;
  }

  Future<void> _loadMissingStocks({bool skipBranchPrompt = false}) async {
    final req = ++_loadReq;
    final selected = List<String>.from(_selectedBranches);
    if (selected.isNotEmpty) {
      _branchName = selected.join(', ');
    } else {
      _applySavedBranch();
    }
    final needBranch = selected.isEmpty && _branchId <= 0 && _branchName.isEmpty;
    if (needBranch) {
      setState(() {
        _loading = true;
        _error = null;
      });
      final ok = await _ensureWholesaleBranch(promptIfMissing: !skipBranchPrompt);
      if (!mounted || req != _loadReq) return;
      if (!ok) {
        setState(() {
          _loading = false;
          _rows.clear();
          _visibleRows.clear();
          _error = context.sRead.pleaseAssignBranchFromSettings;
        });
        return;
      }
    }

    final emp = context.read<DashboardViewModel>().employee;
    final clientCode = emp?.clientCode ?? '';
    if (clientCode.isEmpty) {
      setState(() {
        _loading = false;
        _error = context.sRead.errorSessionExpired;
        _rows.clear();
        _visibleRows.clear();
      });
      return;
    }

    final date = DateFormat('yyyy-MM-dd').format(_stockDate);
    final cacheKey = _cacheKeyFor(clientCode, selected);
    _cacheKey = cacheKey;
    final memory = _missingStockMemory[cacheKey];
    if (memory != null && _rows.isEmpty) {
      final matched = _missingMatchedMemory[cacheKey] ?? <String>{};
      _publishRows(_dropMatchedItems(memory, matched), keepLoading: true);
    }
    final matchedFuture = _readMatchedKeys(cacheKey);
    final diskFuture = memory == null ? _readMissingStockCache(cacheKey) : null;
    final alreadyMatched = await matchedFuture;
    if (!mounted || req != _loadReq) return;
    if (memory != null) {
      if (!_scanning) _publishRows(_dropMatchedItems(memory, alreadyMatched));
    } else {
      final disk = await diskFuture;
      if (!mounted || req != _loadReq) return;
      if (disk != null) {
        final missing = _dropMatchedItems(disk, alreadyMatched);
        _missingStockMemory[cacheKey] = missing;
        if (!_scanning) _publishRows(missing);
      } else if (_rows.isEmpty) {
        setState(() {
          _loading = true;
          _error = null;
        });
      }
    }

    try {
      final api = context.read<ApiService>();
      final raw = selected.isEmpty
          ? await _missingRowsForBranch(
              api: api,
              clientCode: clientCode,
              date: date,
              branchId: _branchId,
              branchName: _branchName,
            )
          : await _missingRowsForBranches(
              api: api,
              clientCode: clientCode,
              date: date,
              branchNames: selected,
              onPartial: (soFar) {
                if (!mounted || req != _loadReq || _scanning || !_loading) {
                  return;
                }
                unawaited(() async {
                  final partial = _dropMatchedItems(
                    await parseStockTakingRowsAsync(soFar),
                    alreadyMatched,
                  );
                  if (!mounted || req != _loadReq || _scanning || !_loading) {
                    return;
                  }
                  if (partial.isEmpty) return;
                  _publishRows(partial, keepLoading: true);
                }());
              },
            );
      if (raw == null) {
        if (!mounted || req != _loadReq) return;
        if (_rows.isNotEmpty) {
          _clearMissingSpinner(req);
          return;
        }
        setState(() {
          _loading = false;
          _rows.clear();
          _visibleRows.clear();
          _error = context.sRead.pleaseAssignBranchFromSettings;
        });
        await _alertAssignBranchFromSettings();
        return;
      }
      if (!mounted || req != _loadReq) return;
      if (_scanning) {
        _clearMissingSpinner(req);
        return;
      }
      final already = await _readMatchedKeys(cacheKey);
      if (!mounted || req != _loadReq) return;
      if (_scanning) {
        _clearMissingSpinner(req);
        return;
      }
      final items = _dropMatchedItems(await parseStockTakingRowsAsync(raw), already);
      _missingStockMemory[cacheKey] = items;
      unawaited(_writeMissingStockCache(cacheKey, items));
      _publishRows(items);
    } catch (e) {
      if (!mounted || req != _loadReq) return;
      if (_rows.isNotEmpty) {
        _clearMissingSpinner(req);
        return;
      }
      setState(() {
        _rows.clear();
        _visibleRows.clear();
        _matchedKeys.clear();
        _loading = false;
        _error = UserFacingError.of(e);
      });
    }
  }

  void _onTag(String tag) {
    if (!_scanning || !mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    final scanned = normalizeScanKey(tag);
    if (scanned.isEmpty) return;
    if (_matchedKeys.contains(scanned)) return;

    int? index = _keyToIndex[scanned];
    if (index == null) {
      final stripped = stripScanKey00(scanned);
      index = _keyToIndex[stripped];
      if (index == null && stripped != scanned) {
        index = _keyToIndex['00$stripped'];
      }
    }
    if (index == null || index >= _rows.length) return;

    final row = _rows[index];
    if (row.matched) return;
    row.matched = true;
    _visibleRows.remove(row);
    for (final key in row.keys) {
      _matchedKeys.add(key);
    }
    _persistRemainingMissing();

    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastUiMs >= 80) {
      _lastUiMs = now;
      setState(() {});
    } else {
      setState(() {});
    }
  }

  void _toggleScan() {
    if (_saving) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastTriggerMs < 300) return;
    _lastTriggerMs = now;
    if (_scanStartInProgress) return;
    if (_scanning) {
      unawaited(_stopScan());
    } else {
      unawaited(_startScanAfterCounter());
    }
  }

  /// Same branch/counter popup as Scan Display, then start inventory on that counter.
  Future<void> _startScanAfterCounter() async {
    if (!await _ensureCounterForScan()) return;
    if (!mounted || _scanning) return;
    await _startScan();
  }

  Future<bool> _ensureCounterForScan() async {
    final pref = context.read<PrefService>();
    if (!pref.isWholesaleLoginUser()) return true;
    final existing = _scanLocation;
    if (existing != null && existing.isValid) return true;
    if (_locationPromptOpen) return false;
    _locationPromptOpen = true;
    try {
      final picked = await showScanBranchCounterDialog(
        context: context,
        showStart: true,
        initial: existing ??
            ((_branchId > 0 || _branchName.isNotEmpty)
                ? RfidDeviceAssignment(
                    branchId: _branchId,
                    branchName: _branchName,
                    counterId: _counterId,
                    counterName: _counterName,
                  )
                : null),
      );
      if (picked == null || !picked.isValid || !mounted) return false;
      final branchChanged = picked.branchId != _branchId ||
          picked.branchName.trim().toLowerCase() != _branchName.trim().toLowerCase();
      _applyLocation(picked);
      _scanLocation = picked;
      if (branchChanged || _rows.isEmpty) {
        await _loadMissingStocks(skipBranchPrompt: true);
        if (!mounted) return false;
      }
      return true;
    } finally {
      _locationPromptOpen = false;
    }
  }

  Future<void> _startScan() async {
    if (_loading || !_lookupReady) {
      _toast(context.sRead.pleaseWaitItemsLoading);
      return;
    }
    if (_rows.isEmpty) {
      _toast(context.sRead.noMissingStocks);
      return;
    }
    if (_scanning || _scanStartInProgress) return;
    _scanStartInProgress = true;
    if (mounted) setState(() => _scanning = true);
    try {
      final started = await _rfid.startInventoryScanning(power: _power);
      if (!mounted) return;
      if (!started) {
        setState(() => _scanning = false);
        await _rfid.stopInventorySound();
        await _rfid.haltScan();
        _toast(context.sRead.failedToStartRfidScanner);
      }
    } finally {
      _scanStartInProgress = false;
    }
  }

  Future<void> _stopScan() async {
    await _rfid.stopScanning();
    await _rfid.stopInventorySound();
    if (mounted) setState(() => _scanning = false);
  }

  Future<void> _save() async {
    if (_saving) return;
    if (_branchId <= 0 && _branchName.isEmpty) {
      final ok = await _ensureWholesaleBranch(promptIfMissing: true);
      if (!ok || !mounted) return;
    }
    if (_rows.isEmpty) {
      _toast(context.sRead.noMissingStocks);
      return;
    }
    await _stopScan();
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final s = context.sRead;
    setState(() => _saving = true);

    final viewModel = context.read<ProductViewModel>();
    final emp = context.read<DashboardViewModel>().employee;
    final clientCode = emp?.clientCode ?? '';
    if (clientCode.isEmpty) {
      setState(() => _saving = false);
      _showSaveResult(messenger, s.errorSessionExpired);
      return;
    }

    var savedOk = false;
    String? toast;
    try {
      final payload = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (var i = 0; i < _rows.length; i++) {
        final row = _rows[i];
        final code = row.item.itemCode.trim();
        if (code.isEmpty) continue;
        final dedupe = (row.item.epc.trim().isNotEmpty ? row.item.epc : code)
            .trim()
            .toUpperCase();
        if (dedupe.isEmpty || !seen.add(dedupe)) continue;
        if (i > 0 && i % 2000 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted) return;
        }
        payload.add({
          'ItemCode': code,
          'Status': row.matched ? 'match' : 'unmatch',
          'GrossWeight': row.grossWt,
          'NetWeight': double.tryParse(row.item.netWeight) ?? 0.0,
          'Quantity': 1,
          'CounterName': row.item.counterName,
          'CategoryName': row.item.category,
          'ProductName': row.item.productName,
          'DesignName': row.item.design,
          'PurityName': row.item.purity,
          'CompanyName': '',
          'BranchName': row.item.branchName.isNotEmpty ? row.item.branchName : _branchName,
          'CounterId': row.item.counterId,
          'CategoryId': row.item.categoryId,
          'ProductId': row.item.productId,
          'DesignId': row.item.designId,
          'PurityId': row.item.purityId,
          'CompanyId': 0,
          'BranchId': row.item.branchId > 0 ? row.item.branchId : _branchId,
        });
      }

      final settings = context.read<SettingsViewModel>();
      String? deviceCode;
      if (context.read<PrefService>().isWholesaleLoginUser()) {
        deviceCode = (await settings.ensureDeviceId()).trim();
      }
      final success = await viewModel.uploadVerification(
        clientCode: clientCode,
        items: payload,
        counterId: _counterId > 0 ? _counterId : null,
        counterName: _counterName.isNotEmpty ? _counterName : null,
        branchId: _branchId > 0 ? _branchId : null,
        branchName: _branchName.isNotEmpty ? _branchName : null,
        deviceCode: deviceCode,
      );
      if (!mounted) return;
      savedOk = success;
      toast = success
          ? s.stockVerificationUploaded
          : (UserFacingError.isNetwork(viewModel.errorMessage ?? '')
              ? s.noInternetConnection
              : s.verificationUploadFailed(viewModel.errorMessage ?? ''));
    } catch (e) {
      toast = UserFacingError.isNetwork(e)
          ? s.noInternetConnection
          : s.verificationUploadFailed(UserFacingError.of(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    _showSaveResult(messenger, toast);
    if (savedOk && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadMissingStocks());
      });
    }
  }

  void _showSaveResult(ScaffoldMessengerState messenger, String message) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!messenger.mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(message, style: AppFonts.poppins()),
            duration: const Duration(seconds: 5),
            behavior: SnackBarBehavior.floating,
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          ),
        );
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg, style: AppFonts.poppins()), duration: const Duration(seconds: 2)),
    );
  }

  void _clearMissingSpinner(int req) {
    if (!mounted || req != _loadReq || !_loading) return;
    setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final s = context.s;
    final totalWt = _rows.fold<double>(0, (sum, r) => sum + r.grossWt);
    final matchedWt = _rows.where((r) => r.matched).fold<double>(0, (sum, r) => sum + r.grossWt);

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight),
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF5231A7), Color(0xFFD32940)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () async {
                if (_scanning) await _stopScan();
                if (context.mounted) Navigator.pop(context);
              },
            ),
            title: Text(
              s.scanMissingStocks,
              overflow: TextOverflow.ellipsis,
              style: AppFonts.poppins(color: Colors.white, fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: const Color(0xFFF5F3F3),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(
              _branchName.isNotEmpty
                  ? '${s.branch}: $_branchName'
                  : s.pleaseSelectBranch,
              style: AppFonts.poppins(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: const Color(0xFF3B363E),
              ),
            ),
          ),
          _headerRow(s),
          Expanded(child: _buildList(s)),
          _summaryRow(
            total: _rows.length,
            matched: _matchedCount,
            totalWt: totalWt,
            matchedWt: matchedWt,
            s: s,
          ),
        ],
      ),
      bottomNavigationBar: ScanBottomBarMissingStocks(
        onSave: _save,
        onScan: _toggleScan,
        isScanning: _scanning,
        scanEnabled: !_saving && !_loading && _lookupReady,
        saveEnabled: !_saving && !_loading && _rows.isNotEmpty,
      ),
    );
  }

  Widget _headerRow(dynamic s) {
    return Container(
      color: const Color(0xFF3B363E),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Row(
        children: [
          _hCell(s.fieldDesign, 28),
          _hCell(s.rfidNo, 18),
          _hCell(ClientItemDisplay.header(context, s.itemcode), 17),
          _hCell(s.colGrossWt, 17),
          _hCell(s.status, 10, center: true),
        ],
      ),
    );
  }

  Widget _hCell(String text, int flex, {bool center = false}) {
    return Expanded(
      flex: flex,
      child: Text(
        text,
        textAlign: center ? TextAlign.center : TextAlign.left,
        style: AppFonts.poppins(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildList(dynamic s) {
    if (_loading && _rows.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: Color(0xFF5231A7)));
    }
    if (_error != null && _rows.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center, style: AppFonts.poppins(color: Colors.grey[700])),
        ),
      );
    }
    final unmatched = _visibleRows;
    if (unmatched.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.playlist_remove, size: 60, color: Colors.grey[400]),
            const SizedBox(height: 12),
            Text(s.noMissingStocks, style: AppFonts.poppins(fontSize: 14, color: Colors.grey[600])),
          ],
        ),
      );
    }

    return Stack(
      children: [
        ListView.builder(
          itemCount: unmatched.length,
          itemBuilder: (context, i) => _itemRow(unmatched[i]),
        ),
        if (_saving)
          const Positioned.fill(
            child: ColoredBox(
              color: Color(0x8AFFFFFF),
              child: Center(child: CircularProgressIndicator(color: Color(0xFF5231A7))),
            ),
          ),
      ],
    );
  }

  Widget _itemRow(_MissingRow row) {
    final item = row.item;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: row.matched ? const Color(0xFFE8F5E9) : Colors.white,
        border: Border(bottom: BorderSide(color: Colors.grey[200]!)),
      ),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: 36,
              height: 36,
              child: ColoredBox(
                color: Colors.grey.shade100,
                child: ProductImage.fromBulkItem(item, iconSize: 18),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 28,
            child: Text(
              item.design.isNotEmpty ? item.design : (item.productName.isNotEmpty ? item.productName : '-'),
              style: AppFonts.poppins(fontSize: 10.5, color: Colors.black87),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            flex: 18,
            child: Text(
              item.rfid.isNotEmpty ? item.rfid : '-',
              style: AppFonts.poppins(fontSize: 10.5, color: Colors.grey[700]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            flex: 17,
            child: Text(
              () {
                final shown = ClientItemDisplay.valueFor(
                  context,
                  itemCode: item.itemCode,
                  productTitle: item.productTitle,
                  productName: item.productName,
                );
                return shown.isNotEmpty ? shown : '-';
              }(),
              style: AppFonts.poppins(fontSize: 10.5, color: Colors.grey[700]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            flex: 17,
            child: Text(
              item.mrp > 0
                  ? '${row.grossWt.toStringAsFixed(3)}\nMRP ${item.mrp}'
                  : row.grossWt.toStringAsFixed(3),
              style: AppFonts.poppins(fontSize: 10.5, color: Colors.grey[700]),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            flex: 10,
            child: Center(
              child: Icon(
                row.matched ? Icons.check_circle : Icons.cancel,
                color: row.matched ? Colors.green : Colors.red,
                size: 18,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryRow({
    required int total,
    required int matched,
    required double totalWt,
    required double matchedWt,
    required dynamic s,
  }) {
    return Container(
      color: const Color(0xFF3B363E),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Expanded(
            flex: 28,
            child: Text(s.total, style: AppFonts.poppins(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          ),
          Expanded(
            flex: 18,
            child: Text('$total', textAlign: TextAlign.center, style: AppFonts.poppins(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          ),
          Expanded(
            flex: 17,
            child: Text(totalWt.toStringAsFixed(3), style: AppFonts.poppins(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          ),
          Expanded(
            flex: 17,
            child: Text('$matched', textAlign: TextAlign.center, style: AppFonts.poppins(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          ),
          Expanded(
            flex: 10,
            child: Text(matchedWt.toStringAsFixed(3), style: AppFonts.poppins(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }
}
