import 'dart:async';
import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import '../models/bulk_item.dart';
import '../models/epc_dto.dart';
import '../models/location_item.dart';

/// One Inventory group row from SQLite. Used so 5 lakh stock never loads into RAM.
class ScanDisplayGroupRow {
  const ScanDisplayGroupRow({
    required this.label,
    required this.totalQty,
    required this.totalWt,
  });

  final String label;
  final int totalQty;
  final double totalWt;
}

class DbService {
  static Database? _database;
  static Future<Database>? _opening;
  static bool _stockSyncActive = false;
  static Completer<void>? _stockSyncDone;
  static bool _skipIndexRepairOnce = false;
  List<BulkItem>? _bulkItemsCache;
  Map<String, BulkItem>? _scanKeyIndex;
  Map<String, String>? _tidToRfidCache;
  Map<String, List<String>>? _distinctValuesCache;

  /// Hold UI SQLite opens while the sync isolate owns an exclusive lock.
  void beginStockSync() {
    final previous = _stockSyncDone;
    _stockSyncActive = true;
    _stockSyncDone = Completer<void>();
    // Wake anyone waiting on the previous sync so they can wait on this one.
    if (previous != null && !previous.isCompleted) previous.complete();
  }

  void endStockSync() {
    _stockSyncActive = false;
    final done = _stockSyncDone;
    _stockSyncDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  bool get stockSyncActive => _stockSyncActive;

  /// Successful sync already built lookup indexes. Do not rebuild 5 lakh
  /// indexes on the UI isolate, or the success popup waits and the app freezes.
  void skipIndexRepairOnNextOpen() {
    _skipIndexRepairOnce = true;
  }

  /// Wait until no other stock sync owns SQLite, then take the lock.
  Future<void> acquireStockSync() async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (_stockSyncActive) {
      final done = _stockSyncDone;
      if (done == null) break;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        endStockSync();
        break;
      }
      try {
        await done.future.timeout(remaining);
      } catch (_) {
        endStockSync();
        break;
      }
    }
    beginStockSync();
  }

  void invalidateBulkCache() {
    _bulkItemsCache = null;
    _scanKeyIndex = null;
    _tidToRfidCache = null;
    _distinctValuesCache = null;
  }

  String _normalizeScanKey(String raw) => raw.trim().toUpperCase().replaceAll(' ', '');

  void _cacheScanItem(String key, BulkItem item) {
    _scanKeyIndex ??= {};
    void put(String raw) {
      final k = _normalizeScanKey(raw);
      if (k.isEmpty) return;
      _scanKeyIndex![k] = item;
    }
    put(key);
    put(item.epc);
    put(item.tid);
    put(item.rfid);
    put(item.itemCode);
    while (_scanKeyIndex!.length > 2000) {
      _scanKeyIndex!.remove(_scanKeyIndex!.keys.first);
    }
  }

  /// Do not load 5L+ rows into RAM. Lookups use indexed SQL (see findBulkItemByScanKey).
  Future<void> warmScanKeyIndex() async {
    await database;
  }

  Future<BulkItem?> findBulkItemByScanKey(String raw) async {
    final key = _normalizeScanKey(raw);
    if (key.isEmpty) return null;
    final cached = findBulkItemByScanKeySync(raw);
    if (cached != null) return cached;
    final exact = await _queryBulkItemByScanKeyIndexed(key);
    if (exact != null) return exact;
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty && trimmed != key) {
      return _queryBulkItemByScanKeyIndexed(trimmed);
    }
    return null;
  }

  Future<BulkItem?> findBulkItemByBulkItemId(int bulkItemId) async {
    if (bulkItemId <= 0) return null;
    final db = await database;
    final maps = await db.query(
      'bulk_items',
      where: 'bulkItemId = ?',
      whereArgs: [bulkItemId],
      limit: 1,
    );
    if (maps.isEmpty) return null;
    try {
      return BulkItem.fromMap(maps.first);
    } catch (_) {
      return null;
    }
  }

  BulkItem? findBulkItemByScanKeySync(String raw) {
    final key = _normalizeScanKey(raw);
    if (key.isEmpty || _scanKeyIndex == null) return null;
    return _scanKeyIndex![key];
  }

  List<String> scanKeysForNativeMatch({int limit = 8000}) {
    // Never send a partial LRU as a native allow-list — that drops real tags.
    return const [];
  }

  /// Indexed equality on epc/tid/rfid/itemCode. Avoid UPPER() full-table scans on 5L rows.
  /// One SQLite round-trip (not four sequential queries) so single-tag add paints quickly.
  Future<BulkItem?> _queryBulkItemByScanKeyIndexed(String key) async {
    final db = await database;
    final maps = await db.rawQuery(
      '''
      SELECT * FROM bulk_items
      WHERE epc = ? OR tid = ? OR rfid = ? OR itemCode = ?
      ORDER BY CASE
        WHEN epc = ? THEN 0
        WHEN tid = ? THEN 1
        WHEN rfid = ? THEN 2
        ELSE 3
      END
      LIMIT 1
      ''',
      [key, key, key, key, key, key, key],
    );
    if (maps.isEmpty) return null;
    try {
      final item = BulkItem.fromMap(maps.first);
      _cacheScanItem(key, item);
      return item;
    } catch (_) {
      return null;
    }
  }

  Future<List<BulkItem>> searchBulkItemsByCodePrefix(
    String query, {
    int limit = 25,
    bool includeProductTitle = false,
  }) async {
    final q = query.trim().toUpperCase();
    if (q.isEmpty) return const [];
    final db = await database;
    final maps = await db.query(
      'bulk_items',
      where: includeProductTitle
          ? 'UPPER(itemCode) LIKE ? OR UPPER(rfid) LIKE ? OR UPPER(IFNULL(productTitle, \'\')) LIKE ?'
          : 'UPPER(itemCode) LIKE ? OR UPPER(rfid) LIKE ?',
      whereArgs: includeProductTitle ? ['$q%', '$q%', '%$q%'] : ['$q%', '$q%'],
      limit: limit,
    );
    return maps.map((m) => BulkItem.fromMap(m)).toList();
  }

  /// LS000729 manual entry: match a typed Product Title after RFID and item code miss.
  Future<BulkItem?> findBulkItemByProductTitle(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final upper = trimmed.toUpperCase();
    final db = await database;
    final maps = await db.rawQuery(
      '''
      SELECT * FROM bulk_items
      WHERE productTitle = ? OR productTitle = ? OR UPPER(TRIM(IFNULL(productTitle, ''))) = ?
      LIMIT 1
      ''',
      [trimmed, upper, upper],
    );
    if (maps.isEmpty) return null;
    try {
      return BulkItem.fromMap(maps.first);
    } catch (_) {
      return null;
    }
  }

  /// Loads only rows matching issue item codes (Sample In scan scope).
  /// Indexed `itemCode IN (...)` — never `UPPER(itemCode)` (full scan of 5L rows).
  Future<Map<String, BulkItem>> findBulkItemsByItemCodes(Set<String> codes) async {
    if (codes.isEmpty) return {};
    final keys = <String>{};
    for (final raw in codes) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      keys.add(t);
      keys.add(t.toUpperCase());
    }
    if (keys.isEmpty) return {};
    final db = await database;
    final result = <String, BulkItem>{};
    const chunkSize = 400;
    final list = keys.toList();
    for (var i = 0; i < list.length; i += chunkSize) {
      final end = i + chunkSize > list.length ? list.length : i + chunkSize;
      final chunk = list.sublist(i, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final maps = await db.query(
        'bulk_items',
        where: 'itemCode IN ($placeholders)',
        whereArgs: chunk,
      );
      for (final map in maps) {
        try {
          final item = BulkItem.fromMap(map);
          final code = item.itemCode.trim().toUpperCase();
          if (code.isNotEmpty) result[code] = item;
        } catch (_) {}
      }
    }
    return result;
  }

  /// Fast RFID lookup for Scan to Desktop (TidValue → BarcodeNumber).
  Future<String> lookupRfidForTid(String tid) async {
    final key = tid.trim().toUpperCase();
    if (key.isEmpty) return '';
    _tidToRfidCache ??= {};
    if (_tidToRfidCache!.containsKey(key)) return _tidToRfidCache![key]!;

    final db = await database;
    final rfidResults = await db.query(
      'rfid_tags',
      columns: ['BarcodeNumber'],
      where: 'UPPER(TidValue) = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rfidResults.isNotEmpty) {
      final rfid = rfidResults.first['BarcodeNumber']?.toString() ?? '';
      _tidToRfidCache![key] = rfid;
      return rfid;
    }

    final bulkResults = await db.query(
      'bulk_items',
      columns: ['rfid'],
      where: 'UPPER(epc) = ?',
      whereArgs: [key],
      limit: 1,
    );
    final rfid = bulkResults.isNotEmpty ? bulkResults.first['rfid']?.toString() ?? '' : '';
    _tidToRfidCache![key] = rfid;
    return rfid;
  }

  /// Collapse duplicate labelled-stock copies (same bulkItemId / itemCode / RFID)
  /// so Product List search does not show the same piece twice.
  static const String _productListIdentitySql = '''
CASE
  WHEN IFNULL(bulkItemId, 0) != 0 THEN 'b:' || bulkItemId
  WHEN TRIM(IFNULL(itemCode, '')) != '' THEN 'c:' || UPPER(TRIM(itemCode))
  WHEN TRIM(IFNULL(rfid, '')) != '' THEN 'r:' || UPPER(TRIM(rfid))
  WHEN TRIM(IFNULL(epc, '')) != '' THEN 'e:' || UPPER(TRIM(epc))
  ELSE 'i:' || id
END
''';

  static const List<String> _labelledTransferColumns = [
    'id',
    'bulkItemId',
    'productName',
    'productTitle',
    'itemCode',
    'rfid',
    'epc',
    'tid',
    'grossWeight',
    'netWeight',
    'category',
    'design',
    'counterName',
    'counterId',
    'branchName',
    'branchId',
    'boxName',
    'boxId',
    'packetName',
    'packetId',
    'categoryId',
    'productId',
    'designId',
    'mrp',
  ];

  /// Call after background sync isolate closes its DB connection.
  /// A 5 lakh query or index repair must not hold close() for minutes, or
  /// Product sync stays on "Initializing sync..." until the app is killed.
  Future<void> resetConnection() async {
    final pending = _opening;
    final existing = _database;
    _database = null;
    if (pending != null) {
      try {
        await pending.timeout(const Duration(seconds: 20));
      } catch (_) {}
    }
    final toClose = _database ?? existing;
    _database = null;
    if (toClose != null) {
      try {
        if (toClose.isOpen) {
          await toClose.close().timeout(const Duration(seconds: 20));
        }
      } catch (_) {}
    }
    invalidateBulkCache();
  }

  /// After a killed or failed sync, put WAL back and restore leftover stock.
  Future<void> recoverAfterInterruptedSync() async {
    try {
      await resetConnection();
      final db = await database;
      try {
        await db.rawQuery('PRAGMA locking_mode=NORMAL');
      } catch (_) {}
      try {
        await db.rawQuery('PRAGMA journal_mode=WAL');
      } catch (_) {}
      await _recoverAndIndexBulkItems(db);
    } catch (_) {}
  }

  Future<Database> get database async {
    while (_stockSyncActive) {
      final done = _stockSyncDone;
      if (done == null) break;
      await done.future;
    }
    while (true) {
      final existing = _database;
      if (existing != null && existing.isOpen) return existing;
      final pending = _opening;
      if (pending != null) {
        await pending;
        continue;
      }
      final job = _openLiveDatabase();
      _opening = job;
      try {
        return await job;
      } finally {
        if (identical(_opening, job)) _opening = null;
      }
    }
  }

  Future<Database> _openLiveDatabase() async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final opened = await _initDatabase();
        if (!opened.isOpen) {
          lastError = StateError('Database closed while opening');
          continue;
        }
        if (_stockSyncActive) {
          try {
            await opened.close();
          } catch (_) {}
          lastError = StateError('Stock sync owns the database');
          continue;
        }
        _database = opened;
        // Finish index repair before scan/save queries. A previous sync could
        // leave 1 lakh rows unindexed, and those full-table scans freeze the app.
        await _recoverAndIndexBulkItems(opened);
        if (_stockSyncActive) {
          _database = null;
          try {
            await opened.close();
          } catch (_) {}
          lastError = StateError('Stock sync owns the database');
          continue;
        }
        return opened;
      } catch (error) {
        lastError = error;
        _database = null;
        await Future<void>.delayed(Duration(milliseconds: 80 * (attempt + 1)));
      }
    }
    throw lastError ?? StateError('Database could not be opened');
  }

  /// A crashed sync can leave stock unindexed, or an old backup table
  /// holding the real rows. Repair that before scan/save walks the table.
  Future<void> _recoverAndIndexBulkItems(Database db) async {
    try {
      if (!db.isOpen) return;
      final bak = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='bulk_items_sync_bak'",
      );
      if (bak.isNotEmpty) {
        final saved = await db.rawQuery(
          'SELECT 1 FROM bulk_items_sync_bak LIMIT 1',
        );
        // Backup is dropped only after a successful sync. If it is still here,
        // the last sync did not finish — keep the previous 5 lakh rows.
        if (saved.isNotEmpty) {
          await db.execute('DROP TABLE IF EXISTS bulk_items');
          await db.execute('ALTER TABLE bulk_items_sync_bak RENAME TO bulk_items');
        } else {
          await db.execute('DROP TABLE IF EXISTS bulk_items_sync_bak');
        }
      }
      const indexes = <String, String>{
        'idx_bulk_items_epc': 'CREATE INDEX IF NOT EXISTS idx_bulk_items_epc ON bulk_items(epc)',
        'idx_bulk_items_bulkItemId':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_bulkItemId ON bulk_items(bulkItemId)',
        'idx_bulk_items_itemCode':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_itemCode ON bulk_items(itemCode)',
        'idx_bulk_items_rfid':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_rfid ON bulk_items(rfid)',
        'idx_bulk_items_productCode':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_productCode ON bulk_items(productCode)',
        'idx_bulk_items_productTitle':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_productTitle ON bulk_items(productTitle)',
        'idx_bulk_items_tid':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_tid ON bulk_items(tid)',
        'idx_bulk_items_category':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_category ON bulk_items(category)',
        'idx_bulk_items_productName':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_productName ON bulk_items(productName)',
        'idx_bulk_items_design':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_design ON bulk_items(design)',
        'idx_bulk_items_counterName':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_counterName ON bulk_items(counterName)',
        'idx_bulk_items_boxName':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_boxName ON bulk_items(boxName)',
        'idx_bulk_items_branchName':
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_branchName ON bulk_items(branchName)',
      };
      if (_skipIndexRepairOnce) {
        _skipIndexRepairOnce = false;
        return;
      }
      final existing = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='bulk_items'",
      );
      final have = existing.map((row) => row['name']?.toString() ?? '').toSet();
      for (final entry in indexes.entries) {
        if (have.contains(entry.key)) continue;
        await db.execute(entry.value);
      }
    } catch (_) {}
  }

  Future<Database> _initDatabase() async {
    final dbPath = await getDatabasesPath();
    final path = p.join(dbPath, 'sparkle_rfid.db');

    return await openDatabase(
      path,
      version: 12,
      onConfigure: (db) async {
        await db.rawQuery('PRAGMA busy_timeout=30000');
        await db.rawQuery('PRAGMA cache_size=-2048');
        await db.rawQuery('PRAGMA temp_store=MEMORY');
      },
      onOpen: (db) async {
        // After the version check. Changing journal mode before that can
        // close the Android connection and make an existing database look new.
        try {
          await db.rawQuery('PRAGMA journal_mode=WAL');
        } catch (_) {}
      },
      onCreate: (db, version) async {
        // IF NOT EXISTS: a database that already has tables can still report
        // version 0. Recreating bulk_items would hide every branch.
        await db.execute('''
          CREATE TABLE IF NOT EXISTS bulk_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            bulkItemId INTEGER,
            productName TEXT,
            productTitle TEXT,
            itemCode TEXT,
            rfid TEXT,
            grossWeight TEXT,
            stoneWeight TEXT,
            diamondWeight TEXT,
            netWeight TEXT,
            category TEXT,
            design TEXT,
            purity TEXT,
            makingPerGram TEXT,
            makingPercent TEXT,
            fixMaking TEXT,
            fixWastage TEXT,
            stoneAmount TEXT,
            diamondAmount TEXT,
            sku TEXT,
            epc TEXT UNIQUE,
            vendor TEXT,
            tid TEXT,
            box TEXT,
            designCode TEXT,
            productCode TEXT,
            imageUrl TEXT,
            totalQty INTEGER,
            pcs INTEGER,
            matchedPcs INTEGER,
            totalGwt REAL,
            matchGwt REAL,
            totalStoneWt REAL,
            matchStoneWt REAL,
            totalNetWt REAL,
            matchNetWt REAL,
            unmatchedQty INTEGER,
            matchedQty INTEGER,
            unmatchedGrossWt REAL,
            mrp REAL,
            counterName TEXT,
            counterId INTEGER,
            boxId INTEGER,
            boxName TEXT,
            branchId INTEGER,
            branchName TEXT,
            packetId INTEGER,
            packetName TEXT,
            scannedStatus TEXT,
            categoryId INTEGER,
            productId INTEGER,
            branchType TEXT,
            designId INTEGER,
            isScanned INTEGER,
            totalWt REAL,
            categoryWt TEXT,
            skuId INTEGER,
            purityId INTEGER,
            status TEXT,
            hallmarkAmount TEXT
          )
        ''');

        // Create indexes for faster matching and bulk sync
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_epc ON bulk_items(epc)');
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_bulk_items_bulkItemId ON bulk_items(bulkItemId)',
        );
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_counterName ON bulk_items(counterName)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_boxName ON bulk_items(boxName)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_branchName ON bulk_items(branchName)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_category ON bulk_items(category)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_productName ON bulk_items(productName)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_design ON bulk_items(design)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_rfid ON bulk_items(rfid)');
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_itemCode ON bulk_items(itemCode)');

        // Create rfid_tags table
        await db.execute('''
          CREATE TABLE IF NOT EXISTS rfid_tags (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            BarcodeNumber TEXT UNIQUE,
            TidValue TEXT,
            ClientCode TEXT,
            CreatedOn TEXT,
            LastUpdated TEXT,
            StatusType INTEGER
          )
        ''');

        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_rfid_tags_barcode ON rfid_tags(BarcodeNumber)',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_rfid_tags_tid ON rfid_tags(TidValue)',
        );
        await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_tid ON bulk_items(tid)');

        await db.execute('CREATE TABLE IF NOT EXISTS local_categories (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');
        await db.execute('CREATE TABLE IF NOT EXISTS local_products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');
        await db.execute('CREATE TABLE IF NOT EXISTS local_designs (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');

        await db.execute('''
          CREATE TABLE IF NOT EXISTS location_table (
            Id INTEGER PRIMARY KEY,
            ClientCode TEXT,
            UserId INTEGER,
            BranchId INTEGER,
            Latitude TEXT,
            Longitude TEXT,
            Address TEXT,
            CreatedOn TEXT,
            LastUpdated TEXT,
            StatusType INTEGER
          )
        ''');

        await _createOrderOfflineTables(db);
        await _createPendingCustomersTable(db);
        await _createHeldSampleStockTable(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_bulk_items_bulkItemId ON bulk_items(bulkItemId)',
          );
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_rfid_tags_barcode ON rfid_tags(BarcodeNumber)',
          );
        }
        if (oldVersion < 3) {
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_counterName ON bulk_items(counterName)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_boxName ON bulk_items(boxName)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_branchName ON bulk_items(branchName)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_category ON bulk_items(category)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_productName ON bulk_items(productName)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_design ON bulk_items(design)');
        }
        if (oldVersion < 4) {
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_rfid ON bulk_items(rfid)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_itemCode ON bulk_items(itemCode)');
        }
        if (oldVersion < 5) {
          await db.execute('CREATE TABLE IF NOT EXISTS local_categories (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');
          await db.execute('CREATE TABLE IF NOT EXISTS local_products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');
          await db.execute('CREATE TABLE IF NOT EXISTS local_designs (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)');
        }
        if (oldVersion < 6) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS location_table (
              Id INTEGER PRIMARY KEY,
              ClientCode TEXT,
              UserId INTEGER,
              BranchId INTEGER,
              Latitude TEXT,
              Longitude TEXT,
              Address TEXT,
              CreatedOn TEXT,
              LastUpdated TEXT,
              StatusType INTEGER
            )
          ''');
        }
        if (oldVersion < 7) {
          await db.execute('CREATE INDEX IF NOT EXISTS idx_rfid_tags_tid ON rfid_tags(TidValue)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_items_tid ON bulk_items(tid)');
        }
        if (oldVersion < 8) {
          await _createOrderOfflineTables(db);
        }
        if (oldVersion < 9) {
          await _createPendingCustomersTable(db);
        }
        if (oldVersion < 10) {
          await _createHeldSampleStockTable(db);
        }
        if (oldVersion < 11) {
          await db.execute(
            'ALTER TABLE bulk_items ADD COLUMN hallmarkAmount TEXT',
          );
        }
        if (oldVersion < 12) {
          try {
            await db.execute(
              'ALTER TABLE bulk_items ADD COLUMN productTitle TEXT',
            );
          } catch (_) {}
        }
      },
    );
  }

  static const List<String> _scanDisplayColumns = [
    'id',
    'bulkItemId',
    'productName',
    'productTitle',
    'itemCode',
    'rfid',
    'epc',
    'imageUrl',
    'grossWeight',
    'netWeight',
    'stoneWeight',
    'diamondWeight',
    'category',
    'design',
    'purity',
    'counterName',
    'boxName',
    'branchName',
    'branchType',
    'counterId',
    'categoryId',
    'productId',
    'designId',
    'branchId',
    'isScanned',
    'pcs',
    'mrp',
    'scannedStatus',
    'status',
    'boxId',
    'packetId',
    'packetName',
    'skuId',
    'purityId',
    'tid',
    'box',
  ];

  ({String? where, List<dynamic>? args}) _verificationFilter(
    String filterType,
    String filterValue,
  ) {
    // Inventory multi-select joins values with Unit Separator (\u001F).
    final values = filterValue
        .split('\u001F')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (values.isEmpty) return (where: null, args: null);

    final typeLower = filterType.toLowerCase();
    final placeholders = List.filled(values.length, '?').join(',');

    if (typeLower == 'counter') {
      return (
        where: values.length == 1
            ? 'counterName = ?'
            : 'counterName IN ($placeholders)',
        args: values,
      );
    }
    if (typeLower == 'box') {
      return (
        where: values.length == 1
            ? 'boxName = ?'
            : 'boxName IN ($placeholders)',
        args: values,
      );
    }
    if (typeLower == 'branch') {
      return (
        where: values.length == 1
            ? 'branchName = ?'
            : 'branchName IN ($placeholders)',
        args: values,
      );
    }
    if (typeLower == 'exhibition') {
      return (
        where: values.length == 1
            ? "branchName = ? AND LOWER(branchType) = 'exhibition'"
            : "branchName IN ($placeholders) AND LOWER(branchType) = 'exhibition'",
        args: values,
      );
    }
    return (where: null, args: null);
  }

  List<BulkItem> _mapsToBulkItems(List<Map<String, dynamic>> maps) {
    final items = <BulkItem>[];
    for (final map in maps) {
      try {
        items.add(BulkItem.fromMap(map));
      } catch (_) {
        // One bad row must not stop a large scan list from loading.
      }
    }
    return items;
  }

  /// Fast count for scan display loading progress.
  Future<int> getScanDisplayItemCount({
    String? filterType,
    String? filterValue,
  }) async {
    final db = await database;
    if (filterType != null &&
        filterType.isNotEmpty &&
        filterValue != null &&
        filterValue.isNotEmpty) {
      final filter = _verificationFilter(filterType, filterValue);
      if (filter.where != null) {
        final result = await db.rawQuery(
          'SELECT COUNT(*) FROM bulk_items WHERE ${filter.where}',
          filter.args,
        );
        return Sqflite.firstIntValue(result) ?? 0;
      }
    }
    return getTotalItemCount();
  }

  /// Paginated minimal-column load for scan display (10L+ rows).
  Future<List<BulkItem>> getScanDisplayItemsPaged(
    int limit,
    int offset, {
    String? filterType,
    String? filterValue,
    int? afterBulkItemId,
    int? afterId,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];

    if (filterType != null &&
        filterType.isNotEmpty &&
        filterValue != null &&
        filterValue.isNotEmpty) {
      final filter = _verificationFilter(filterType, filterValue);
      if (filter.where != null) {
        clauses.add(filter.where!);
        if (filter.args != null) args.addAll(filter.args!);
      }
    }

    // Keyset pages stay fast on 1 lakh rows. OFFSET walks every skipped row.
    if (afterId != null) {
      clauses.add('(bulkItemId > ? OR (bulkItemId = ? AND id > ?))');
      args.addAll([afterBulkItemId ?? 0, afterBulkItemId ?? 0, afterId]);
    }

    final maps = await db.query(
      'bulk_items',
      columns: _scanDisplayColumns,
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'bulkItemId ASC, id ASC',
      limit: limit,
      offset: afterId == null ? offset : null,
    );
    return _mapsToBulkItems(maps);
  }

  /// Exact RFID / item code / EPC / TID search — indexed, no full-table scan.
  Future<List<BulkItem>> searchItemsExact(String query) async {
    final q = query.trim();
    if (q.isEmpty) return [];
    final qu = q.toUpperCase();

    final args = q == qu ? [q] : [q, qu];
    final placeholders = List.filled(args.length, '?').join(', ');

    final db = await database;
    final maps = await db.rawQuery(
      '''
      SELECT ${_scanDisplayColumns.join(', ')}
      FROM bulk_items
      WHERE rfid IN ($placeholders)
         OR itemCode IN ($placeholders)
         OR epc IN ($placeholders)
         OR tid IN ($placeholders)
      LIMIT 50
      ''',
      [...args, ...args, ...args, ...args],
    );
    return _mapsToBulkItems(maps);
  }

  // Clear all bulk items
  Future<void> clearAllItems() async {
    final db = await database;
    await db.delete('bulk_items');
    invalidateBulkCache();
  }

  // Get all bulk items (cached in memory until DB writes)
  Future<List<BulkItem>> getAllBulkItems({bool forceRefresh = false}) async {
    if (!forceRefresh && _bulkItemsCache != null) return _bulkItemsCache!;
    final db = await database;
    final all = <BulkItem>[];
    var afterId = 0;
    const page = 800;
    while (true) {
      final maps = await db.query(
        'bulk_items',
        where: 'id > ?',
        whereArgs: [afterId],
        orderBy: 'id ASC',
        limit: page,
      );
      if (maps.isEmpty) break;
      for (final map in maps) {
        try {
          all.add(BulkItem.fromMap(map));
        } catch (_) {}
      }
      final lastId = maps.last['id'];
      afterId = lastId is int ? lastId : int.tryParse('$lastId') ?? afterId;
      await Future<void>.delayed(Duration.zero);
      if (maps.length < page) break;
    }
    // Keep the shared cache only for modest catalogs. 1 lakh full rows
    // in this cache is an out-of-memory crash on RFID handhelds.
    if (all.length <= 20000) {
      _bulkItemsCache = all;
    }
    return all;
  }

  // Clear all RFID tags
  Future<void> clearAllRFID() async {
    final db = await database;
    await db.delete('rfid_tags');
  }

  Future<void> clearAllLocalData() async {
    final db = await database;
    await db.delete('bulk_items');
    await db.delete('rfid_tags');
    await db.delete('location_table');
    invalidateBulkCache();
  }

  Future<List<LocationItem>> getAllLocations() async {
    final db = await database;
    final rows = await db.query('location_table', orderBy: 'CreatedOn DESC');
    return rows.map(LocationItem.fromMap).toList();
  }

  Future<void> replaceAllLocations(List<LocationItem> items) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('location_table');
      final batch = txn.batch();
      for (final item in items) {
        batch.insert('location_table', item.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  // Fast Bulk Insert of BulkItem using Transaction and Batch (chunked for large imports).
  Future<void> insertBulkItemsInBatch(
    List<BulkItem> items, {
    void Function(int done, int total)? onProgress,
    int? chunkSize,
  }) async {
    if (items.isEmpty) {
      invalidateBulkCache();
      return;
    }
    final db = await database;
    final total = items.length;
    
    // Dynamically scale chunk size to target ~100 progress updates, preventing UI thread
    // thrashing and excessive SQLite commits (which slow down 10L imports by 100x).
    final calculatedChunk = (total / 100).clamp(2000, 25000).toInt();
    final size = chunkSize ?? calculatedChunk;
    
    var done = 0;
    for (var i = 0; i < items.length; i += size) {
      final end = (i + size > items.length) ? items.length : i + size;
      final slice = items.sublist(i, end);
      await db.transaction((txn) async {
        final batch = txn.batch();
        for (final item in slice) {
          batch.insert(
            'bulk_items',
            item.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await batch.commit(noResult: true);
      });
      done = end;
      onProgress?.call(done, total);
      // Yield so UI progress can paint during large imports.
      await Future<void>.delayed(Duration.zero);
    }
    invalidateBulkCache();
  }

  // Fast Bulk Insert of EpcDto using Transaction and Batch
  Future<void> insertRFIDTagsInBatch(List<EpcDto> tags) async {
    final db = await database;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final tag in tags) {
        batch.insert(
          'rfid_tags',
          tag.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  // Query paginated items
  Future<List<BulkItem>> getMinimalItemsPaged(int limit, int offset) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'bulk_items',
      columns: [
        'id',
        'bulkItemId',
        'productName',
        'productTitle',
        'itemCode',
        'rfid',
        'epc',
        'imageUrl',
        'isScanned',
        'counterName',
        'branchName',
        'boxName',
        'branchType',
        'totalQty',
        'totalNetWt',
        'mrp',
        'categoryId',
        'category',
        'design',
        'pcs',
        'grossWeight',
        'netWeight',
        'purity',
        'status'
      ],
      orderBy: 'bulkItemId',
      limit: limit,
      offset: offset,
    );

    return List.generate(maps.length, (i) {
      return BulkItem.fromMap(maps[i]);
    });
  }

  // Get total count of bulk items
  Future<int> getTotalItemCount() async {
    final db = await database;
    final result = await db.rawQuery('SELECT COUNT(*) FROM bulk_items');
    return Sqflite.firstIntValue(result) ?? 0;
  }

  // Get RFID tags map for fast lookups (BarcodeNumber -> TidValue)
  Future<Map<String, String>> getRFIDTagsMap() async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'rfid_tags',
      columns: ['BarcodeNumber', 'TidValue'],
    );
    final map = <String, String>{};
    for (final row in maps) {
      final barcode = row['BarcodeNumber'] as String? ?? '';
      final tid = row['TidValue'] as String? ?? '';
      if (barcode.isNotEmpty) {
        map[barcode.toUpperCase()] = tid.toUpperCase();
      }
    }
    return map;
  }

  void _appendProductListFilters({
    required List<String> whereClauses,
    required List<dynamic> whereArgs,
    String? searchQuery,
    String? sku,
    String? category,
    String? productName,
    String? design,
    String? purity,
    bool useProductTitle = false,
  }) {
    if (searchQuery != null && searchQuery.trim().isNotEmpty) {
      final query = '%${searchQuery.trim()}%';
      if (useProductTitle) {
        whereClauses.add(
          '(itemCode LIKE ? OR productName LIKE ? OR productTitle LIKE ? OR design LIKE ? OR rfid LIKE ? OR epc LIKE ?)',
        );
        whereArgs.addAll([query, query, query, query, query, query]);
      } else {
        whereClauses.add('(itemCode LIKE ? OR productName LIKE ? OR rfid LIKE ? OR epc LIKE ?)');
        whereArgs.addAll([query, query, query, query]);
      }
    }

    if (sku != null && sku.isNotEmpty) {
      whereClauses.add('sku = ?');
      whereArgs.add(sku);
    }
    if (category != null && category.isNotEmpty) {
      whereClauses.add('category = ?');
      whereArgs.add(category);
    }
    if (productName != null && productName.isNotEmpty) {
      if (useProductTitle) {
        whereClauses.add('(design = ? OR productName = ?)');
        whereArgs.addAll([productName, productName]);
      } else {
        whereClauses.add('productName = ?');
        whereArgs.add(productName);
      }
    }
    if (design != null && design.isNotEmpty) {
      whereClauses.add('design = ?');
      whereArgs.add(design);
    }
    if (purity != null && purity.isNotEmpty) {
      whereClauses.add('purity = ?');
      whereArgs.add(purity);
    }
  }

  // Query paginated items with filtering
  Future<List<BulkItem>> getMinimalItemsPagedFiltered(
    int limit,
    int offset, {
    String? searchQuery,
    String? sku,
    String? category,
    String? productName,
    String? design,
    String? purity,
    bool useProductTitle = false,
  }) async {
    final db = await database;
    
    // Construct dynamic where clause
    List<String> whereClauses = [];
    List<dynamic> whereArgs = [];
    _appendProductListFilters(
      whereClauses: whereClauses,
      whereArgs: whereArgs,
      searchQuery: searchQuery,
      sku: sku,
      category: category,
      productName: productName,
      design: design,
      purity: purity,
      useProductTitle: useProductTitle,
    );

    final whereString = whereClauses.isNotEmpty ? whereClauses.join(' AND ') : null;

    final searching = searchQuery != null && searchQuery.trim().isNotEmpty;
    final List<Map<String, dynamic>> maps = searching
        ? await db.rawQuery(
            '''
SELECT b.* FROM bulk_items b
INNER JOIN (
  SELECT MIN(id) AS id FROM bulk_items
  ${whereString != null ? 'WHERE $whereString' : ''}
  GROUP BY $_productListIdentitySql
) d ON b.id = d.id
ORDER BY b.bulkItemId ASC, b.id ASC
LIMIT ? OFFSET ?
''',
            [...whereArgs, limit, offset],
          )
        : await db.query(
            'bulk_items',
            where: whereString,
            whereArgs: whereArgs,
            orderBy: 'bulkItemId ASC, id ASC',
            limit: limit,
            offset: offset,
          );

    return List.generate(maps.length, (i) {
      return BulkItem.fromMap(maps[i]);
    });
  }

  // Get total count of items with filtering
  Future<int> getTotalItemCountFiltered({
    String? searchQuery,
    String? sku,
    String? category,
    String? productName,
    String? design,
    String? purity,
    bool useProductTitle = false,
  }) async {
    final db = await database;
    
    List<String> whereClauses = [];
    List<dynamic> whereArgs = [];
    _appendProductListFilters(
      whereClauses: whereClauses,
      whereArgs: whereArgs,
      searchQuery: searchQuery,
      sku: sku,
      category: category,
      productName: productName,
      design: design,
      purity: purity,
      useProductTitle: useProductTitle,
    );

    final whereString = whereClauses.isNotEmpty ? whereClauses.join(' AND ') : null;

    final searching = searchQuery != null && searchQuery.trim().isNotEmpty;
    if (searching) {
      final result = await db.rawQuery(
        '''
SELECT COUNT(*) FROM (
  SELECT MIN(id) AS id FROM bulk_items
  ${whereString != null ? 'WHERE $whereString' : ''}
  GROUP BY $_productListIdentitySql
)
''',
        whereArgs,
      );
      return Sqflite.firstIntValue(result) ?? 0;
    }

    final result = await db.query(
      'bulk_items',
      columns: ['COUNT(*)'],
      where: whereString,
      whereArgs: whereArgs,
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  // Get ALL matching items (no pagination) for PDF Export
  Future<List<BulkItem>> getAllMinimalItemsFiltered({
    String? searchQuery,
    String? sku,
    String? category,
    String? productName,
    String? design,
    String? purity,
    bool useProductTitle = false,
  }) async {
    final db = await database;
    
    List<String> whereClauses = [];
    List<dynamic> whereArgs = [];
    _appendProductListFilters(
      whereClauses: whereClauses,
      whereArgs: whereArgs,
      searchQuery: searchQuery,
      sku: sku,
      category: category,
      productName: productName,
      design: design,
      purity: purity,
      useProductTitle: useProductTitle,
    );

    final whereString = whereClauses.isNotEmpty ? whereClauses.join(' AND ') : null;

    final searching = searchQuery != null && searchQuery.trim().isNotEmpty;
    final List<Map<String, dynamic>> maps = searching
        ? await db.rawQuery(
            '''
SELECT b.* FROM bulk_items b
INNER JOIN (
  SELECT MIN(id) AS id FROM bulk_items
  ${whereString != null ? 'WHERE $whereString' : ''}
  GROUP BY $_productListIdentitySql
) d ON b.id = d.id
ORDER BY b.bulkItemId ASC, b.id ASC
''',
            whereArgs,
          )
        : await db.query(
            'bulk_items',
            where: whereString,
            whereArgs: whereArgs,
            orderBy: 'bulkItemId ASC, id ASC',
          );

    return List.generate(maps.length, (i) {
      return BulkItem.fromMap(maps[i]);
    });
  }

  // Get distinct values from a column for filter dropdowns
  Future<List<String>> getDistinctValues(String column) async {
    _distinctValuesCache ??= {};
    if (_distinctValuesCache!.containsKey(column)) {
      return List<String>.from(_distinctValuesCache![column]!);
    }
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.rawQuery(
      'SELECT DISTINCT $column FROM bulk_items WHERE $column IS NOT NULL AND $column != "" ORDER BY $column COLLATE NOCASE ASC'
    );
    final values = maps.map((row) => row[column] as String? ?? '').where((val) => val.isNotEmpty).toList();
    _distinctValuesCache![column] = values;
    return values;
  }

  /// LS000729 Product filter lists the real product name, not the piece title.
  Future<List<String>> getDistinctProductDisplayNames() async {
    final db = await database;
    final maps = await db.rawQuery('''
SELECT DISTINCT CASE
  WHEN TRIM(IFNULL(productTitle, '')) != ''
   AND TRIM(IFNULL(productName, '')) = TRIM(productTitle)
   AND TRIM(IFNULL(design, '')) != ''
    THEN design
  ELSE productName
END AS name
FROM bulk_items
WHERE TRIM(IFNULL(
  CASE
    WHEN TRIM(IFNULL(productTitle, '')) != ''
     AND TRIM(IFNULL(productName, '')) = TRIM(productTitle)
     AND TRIM(IFNULL(design, '')) != ''
      THEN design
    ELSE productName
  END, '')) != ''
ORDER BY name COLLATE NOCASE ASC
''');
    return maps
        .map((row) => row['name']?.toString() ?? '')
        .where((val) => val.isNotEmpty)
        .toList();
  }

  // Get distinct exhibitions (where branchType = 'Exhibition')
  Future<List<String>> getDistinctExhibitions() async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.rawQuery(
      "SELECT DISTINCT branchName FROM bulk_items WHERE branchName IS NOT NULL AND branchName != '' AND LOWER(branchType) = 'exhibition' ORDER BY branchName COLLATE NOCASE ASC"
    );
    return maps.map((row) => row['branchName'] as String? ?? '').where((val) => val.isNotEmpty).toList();
  }

  Future<List<String>> getDistinctPacketNames() async => getDistinctValues('packetName');

  Future<int?> getEntityIdByName(String type, String name) async {
    if (name.trim().isEmpty) return null;
    final db = await database;
    final t = type.toLowerCase();
    String column;
    String idColumn;
    switch (t) {
      case 'counter':
        column = 'counterName';
        idColumn = 'counterId';
      case 'branch':
        column = 'branchName';
        idColumn = 'branchId';
      case 'box':
        column = 'boxName';
        idColumn = 'boxId';
      case 'packet':
        column = 'packetName';
        idColumn = 'packetId';
      default:
        return null;
    }
    final rows = await db.query(
      'bulk_items',
      columns: [idColumn],
      where: 'LOWER(TRIM($column)) = LOWER(TRIM(?)) AND IFNULL($idColumn, 0) != 0',
      whereArgs: [name],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first[idColumn] as num?)?.toInt();
  }

  Future<Map<int, String>> getEntityNamesByIds(String type, Iterable<int> ids) async {
    final unique = ids.where((id) => id > 0).toSet().toList();
    if (unique.isEmpty) return {};
    final t = type.toLowerCase();
    late final String column;
    late final String idColumn;
    switch (t) {
      case 'counter':
        column = 'counterName';
        idColumn = 'counterId';
      case 'branch':
        column = 'branchName';
        idColumn = 'branchId';
      case 'box':
        column = 'boxName';
        idColumn = 'boxId';
      case 'packet':
        column = 'packetName';
        idColumn = 'packetId';
      default:
        return {};
    }
    final db = await database;
    final placeholders = List.filled(unique.length, '?').join(',');
    final rows = await db.query(
      'bulk_items',
      columns: [idColumn, column],
      where: '$idColumn IN ($placeholders) AND TRIM(IFNULL($column, "")) != ""',
      whereArgs: unique,
    );
    final map = <int, String>{};
    for (final row in rows) {
      final id = (row[idColumn] as num?)?.toInt() ?? 0;
      final name = row[column]?.toString().trim() ?? '';
      if (id > 0 && name.isNotEmpty) map[id] = name;
    }
    return map;
  }

  Future<Map<String, String>> getStockLocationNames(int bulkItemId) async {
    if (bulkItemId <= 0) return const {};
    final db = await database;
    final rows = await db.query(
      'bulk_items',
      columns: ['counterName', 'boxName', 'branchName', 'packetName'],
      where: 'bulkItemId = ?',
      whereArgs: [bulkItemId],
      limit: 1,
    );
    if (rows.isEmpty) return const {};
    final row = rows.first;
    String pick(String key) => row[key]?.toString().trim() ?? '';
    return {
      'counter': pick('counterName'),
      'box': pick('boxName'),
      'branch': pick('branchName'),
      'packet': pick('packetName'),
    };
  }

  Future<List<BulkItem>> getLabelledBulkItems() async {
    final db = await database;
    final maps = await db.query(
      'bulk_items',
      columns: _labelledTransferColumns,
      where: "TRIM(itemCode) != ''",
    );
    return maps.map((m) => BulkItem.fromMap(m)).toList();
  }

  Future<List<BulkItem>> getLabelledBulkItemsPaged(int limit, int offset) async {
    final db = await database;
    final maps = await db.query(
      'bulk_items',
      columns: _labelledTransferColumns,
      where: "TRIM(itemCode) != ''",
      limit: limit,
      offset: offset,
    );
    return maps.map((m) => BulkItem.fromMap(m)).toList();
  }

  Future<List<BulkItem>> getLabelledBulkItemsFiltered({
    required String fromType,
    required String fromValue,
  }) async {
    final db = await database;
    String where = "TRIM(itemCode) != ''";
    final args = <Object?>[];
    final value = fromValue.trim();

    switch (fromType) {
      case 'counter':
        where += ' AND LOWER(TRIM(counterName)) = LOWER(?)';
        args.add(value);
        break;
      case 'branch':
        where += ' AND LOWER(TRIM(branchName)) = LOWER(?)';
        args.add(value);
        break;
      case 'box':
        where += ' AND LOWER(TRIM(boxName)) = LOWER(?)';
        args.add(value);
        break;
      case 'packet':
        where += ' AND LOWER(TRIM(packetName)) = LOWER(?)';
        args.add(value);
        break;
      case 'display':
        where += ' AND (counterId = 0 OR TRIM(counterName) = \'\')';
        break;
    }

    final maps = await db.query(
      'bulk_items',
      columns: _labelledTransferColumns,
      where: where,
      whereArgs: args.isEmpty ? null : args,
    );
    return maps.map((m) => BulkItem.fromMap(m)).toList();
  }

  // Delete an item locally by its bulkItemId
  Future<int> deleteItemLocally(int bulkItemId) async {
    final db = await database;
    final count = await db.delete(
      'bulk_items',
      where: 'bulkItemId = ?',
      whereArgs: [bulkItemId],
    );
    if (count > 0) invalidateBulkCache();
    return count;
  }

  /// After a stock transfer, move labelled rows to the destination location.
  Future<void> updateStockTransferLocations({
    required List<BulkItem> items,
    int? branchId,
    String? branchName,
    int? counterId,
    String? counterName,
    int? boxId,
    String? boxName,
    int? packetId,
    String? packetName,
  }) async {
    if (items.isEmpty) return;
    final values = <String, Object?>{};
    if (branchId != null) values['branchId'] = branchId;
    if (branchName != null) values['branchName'] = branchName;
    if (counterId != null) values['counterId'] = counterId;
    if (counterName != null) values['counterName'] = counterName;
    if (boxId != null) values['boxId'] = boxId;
    if (boxName != null) {
      values['boxName'] = boxName;
      values['box'] = boxName;
    }
    if (packetId != null) values['packetId'] = packetId;
    if (packetName != null) values['packetName'] = packetName;
    if (values.isEmpty) return;

    final db = await database;
    await db.transaction((txn) async {
      for (final item in items) {
        var updated = 0;
        // Prefer the labelled-stock row, then RFID/EPC. ItemCode last — the
        // same SKU can exist at both source and dest; a code-wide update
        // would move the wrong pieces (or none of the unique tags).
        if (item.bulkItemId > 0) {
          updated = await txn.update(
            'bulk_items',
            values,
            where: 'bulkItemId = ?',
            whereArgs: [item.bulkItemId],
          );
        }
        if (updated == 0) {
          final rfid = item.rfid.trim();
          if (rfid.isNotEmpty) {
            updated = await txn.update(
              'bulk_items',
              values,
              where: 'LOWER(TRIM(rfid)) = LOWER(?)',
              whereArgs: [rfid],
            );
          }
        }
        if (updated == 0) {
          final epc = item.epc.trim();
          if (epc.isNotEmpty) {
            updated = await txn.update(
              'bulk_items',
              values,
              where: 'LOWER(TRIM(epc)) = LOWER(?)',
              whereArgs: [epc],
            );
          }
        }
        if (updated == 0) {
          final code = item.itemCode.trim();
          if (code.isNotEmpty) {
            await txn.update(
              'bulk_items',
              values,
              where: 'LOWER(TRIM(itemCode)) = LOWER(?)',
              whereArgs: [code],
            );
          }
        }
      }
    });
    invalidateBulkCache();
  }

  String _normStockKey(String raw) =>
      raw.trim().toUpperCase().replaceAll(' ', '').replaceAll('-', '');

  List<String> _uniqueNormKeys(Iterable<String> raw) {
    final out = <String>{};
    for (final v in raw) {
      final n = _normStockKey(v);
      if (n.isNotEmpty) out.add(n);
    }
    return out.toList();
  }

  /// Snapshot matching labelled-stock rows, then remove them from [bulk_items]
  /// so Product List count drops immediately after Sample Out / Delivery Challan.
  Future<int> holdAndRemoveStock({
    Iterable<int> labelledStockIds = const [],
    Iterable<String> itemCodes = const [],
    Iterable<String> rfids = const [],
    Iterable<String> tids = const [],
  }) async {
    final ids = labelledStockIds.where((id) => id > 0).toSet().toList();
    final codes = _uniqueNormKeys(itemCodes);
    final rfidKeys = _uniqueNormKeys(rfids);
    final tidKeys = _uniqueNormKeys(tids);
    if (ids.isEmpty && codes.isEmpty && rfidKeys.isEmpty && tidKeys.isEmpty) {
      return 0;
    }

    final db = await database;
    await _createHeldSampleStockTable(db);

    final clauses = <String>[];
    final args = <Object?>[];
    if (ids.isNotEmpty) {
      clauses.add(
        'bulkItemId IN (${List.filled(ids.length, '?').join(',')})',
      );
      args.addAll(ids);
    }
    if (codes.isNotEmpty) {
      clauses.add(
        'UPPER(REPLACE(REPLACE(TRIM(itemCode), \' \', \'\'), \'-\', \'\')) IN (${List.filled(codes.length, '?').join(',')})',
      );
      args.addAll(codes);
    }
    if (rfidKeys.isNotEmpty) {
      clauses.add(
        'UPPER(REPLACE(REPLACE(TRIM(rfid), \' \', \'\'), \'-\', \'\')) IN (${List.filled(rfidKeys.length, '?').join(',')})',
      );
      args.addAll(rfidKeys);
    }
    if (tidKeys.isNotEmpty) {
      clauses.add(
        'UPPER(REPLACE(REPLACE(TRIM(IFNULL(tid, \'\')), \' \', \'\'), \'-\', \'\')) IN (${List.filled(tidKeys.length, '?').join(',')})',
      );
      args.addAll(tidKeys);
    }

    final rows = await db.query(
      'bulk_items',
      where: clauses.join(' OR '),
      whereArgs: args,
    );
    if (rows.isEmpty) return 0;

    await db.transaction((txn) async {
      for (final row in rows) {
        final bulkId = (row['bulkItemId'] as num?)?.toInt() ?? 0;
        await txn.insert(
          'held_sample_stock',
          {
            'bulkItemId': bulkId,
            'itemCode': (row['itemCode'] ?? '').toString(),
            'rfid': (row['rfid'] ?? '').toString(),
            'tid': (row['tid'] ?? '').toString(),
            'payload': jsonEncode(row),
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        if (bulkId > 0) {
          await txn.delete(
            'bulk_items',
            where: 'bulkItemId = ?',
            whereArgs: [bulkId],
          );
        } else {
          await txn.delete(
            'bulk_items',
            where: 'id = ?',
            whereArgs: [row['id']],
          );
        }
      }
    });
    invalidateBulkCache();
    return rows.length;
  }

  /// Put Sample In (returned) items back into [bulk_items] so Product List count
  /// matches stock again.
  Future<int> restoreHeldStock({
    Iterable<int> labelledStockIds = const [],
    Iterable<String> itemCodes = const [],
  }) async {
    final ids = labelledStockIds.where((id) => id > 0).toSet().toList();
    final codes = _uniqueNormKeys(itemCodes);
    if (ids.isEmpty && codes.isEmpty) return 0;

    final db = await database;
    await _createHeldSampleStockTable(db);

    final clauses = <String>[];
    final args = <Object?>[];
    if (ids.isNotEmpty) {
      clauses.add(
        'bulkItemId IN (${List.filled(ids.length, '?').join(',')})',
      );
      args.addAll(ids);
    }
    if (codes.isNotEmpty) {
      clauses.add(
        'UPPER(REPLACE(REPLACE(TRIM(itemCode), \' \', \'\'), \'-\', \'\')) IN (${List.filled(codes.length, '?').join(',')})',
      );
      args.addAll(codes);
    }

    final held = await db.query(
      'held_sample_stock',
      where: clauses.join(' OR '),
      whereArgs: args,
    );
    if (held.isEmpty) return 0;

    var restored = 0;
    await db.transaction((txn) async {
      for (final h in held) {
        Map<String, dynamic> payload;
        try {
          payload = Map<String, dynamic>.from(
            jsonDecode(h['payload'] as String) as Map,
          );
        } catch (_) {
          continue;
        }
        payload.remove('id');
        final bulkId = (payload['bulkItemId'] as num?)?.toInt() ??
            (h['bulkItemId'] as num?)?.toInt() ??
            0;
        if (bulkId > 0) {
          await txn.delete(
            'bulk_items',
            where: 'bulkItemId = ?',
            whereArgs: [bulkId],
          );
        }
        try {
          await txn.insert(
            'bulk_items',
            payload,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {
          payload['epc'] = null;
          await txn.insert(
            'bulk_items',
            payload,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await txn.delete(
          'held_sample_stock',
          where: 'bulkItemId = ?',
          whereArgs: [h['bulkItemId']],
        );
        restored++;
      }
    });
    if (restored > 0) invalidateBulkCache();
    return restored;
  }

  // Update an item locally
  Future<int> updateItemLocally(BulkItem item) async {
    final db = await database;
    final count = await db.update(
      'bulk_items',
      item.toMap(),
      where: 'bulkItemId = ?',
      whereArgs: [item.bulkItemId],
    );
    if (count > 0) invalidateBulkCache();
    return count;
  }

  // Bulk update scan status (chunked for 2–5L inventories).
  Future<void> saveScanResultsLocally(List<BulkItem> items) async {
    if (items.isEmpty) return;
    await saveScanStatusLocally([
      for (final item in items)
        {
          'bulkItemId': item.bulkItemId,
          'isScanned': item.isScanned,
          'scannedStatus': item.scannedStatus,
        },
    ]);
  }

  /// Fast scan-status write: two IN updates instead of one UPDATE per row.
  Future<void> saveScanStatusLocally(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    final matched = <int>[];
    final unmatched = <int>[];
    for (final row in rows) {
      final rawId = row['bulkItemId'];
      final bulkItemId = rawId is int ? rawId : int.tryParse('$rawId') ?? 0;
      if (bulkItemId <= 0) continue;
      final scanned = row['isScanned'] == 1 || row['isScanned'] == true;
      if (scanned) {
        matched.add(bulkItemId);
      } else {
        unmatched.add(bulkItemId);
      }
    }
    if (matched.isEmpty && unmatched.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      await _updateScanStatusIds(txn, matched, 1, 'Matched');
      await _updateScanStatusIds(txn, unmatched, 0, 'Unmatched');
    });
    await Future<void>.delayed(Duration.zero);
    invalidateBulkCache();
  }

  /// Same local save as [saveScanStatusLocally], without 1 lakh status maps.
  Future<void> saveScanStatusIds({
    required List<int> matched,
    required List<int> unmatched,
  }) async {
    if (matched.isEmpty && unmatched.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      await _updateScanStatusIds(txn, matched, 1, 'Matched');
      await _updateScanStatusIds(txn, unmatched, 0, 'Unmatched');
    });
    await Future<void>.delayed(Duration.zero);
    invalidateBulkCache();
  }

  Future<void> _updateScanStatusIds(
    DatabaseExecutor db,
    List<int> ids,
    int isScanned,
    String status,
  ) async {
    const chunk = 400;
    for (var i = 0; i < ids.length; i += chunk) {
      final end = i + chunk < ids.length ? i + chunk : ids.length;
      final slice = ids.sublist(i, end);
      final placeholders = List.filled(slice.length, '?').join(',');
      await db.rawUpdate(
        'UPDATE bulk_items SET isScanned = ?, scannedStatus = ? '
        'WHERE bulkItemId IN ($placeholders)',
        [isScanned, status, ...slice],
      );
      if (i > 0 && i % 2000 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
  }

  // Get items scoped for verification (minimal columns for speed)
  Future<List<BulkItem>> getItemsForVerification({
    required String filterType,
    required String filterValue,
  }) async {
    final db = await database;
    final filter = _verificationFilter(filterType, filterValue);
    if (filter.where == null) return [];

    final maps = await db.query(
      'bulk_items',
      columns: _scanDisplayColumns,
      where: filter.where,
      whereArgs: filter.args,
      orderBy: 'bulkItemId',
    );
    return _mapsToBulkItems(maps);
  }

  Future<void> _ensureLocalDropdownTables(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS local_categories (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS local_products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS local_designs (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE)',
    );
  }

  Future<({List<String> categories, List<String> products, List<String> designs})>
      getLocalDropdownData() async {
    final db = await database;
    await _ensureLocalDropdownTables(db);
    final results = await Future.wait([
      db.query('local_categories', orderBy: 'name'),
      db.query('local_products', orderBy: 'name'),
      db.query('local_designs', orderBy: 'name'),
    ]);
    return (
      categories: results[0].map((r) => r['name'] as String).toList(),
      products: results[1].map((r) => r['name'] as String).toList(),
      designs: results[2].map((r) => r['name'] as String).toList(),
    );
  }

  Future<List<String>> getLocalCategories() async {
    final db = await database;
    await _ensureLocalDropdownTables(db);
    final rows = await db.query('local_categories', orderBy: 'name');
    return rows.map((r) => r['name'] as String).toList();
  }

  Future<List<String>> getLocalProducts() async {
    final db = await database;
    await _ensureLocalDropdownTables(db);
    final rows = await db.query('local_products', orderBy: 'name');
    return rows.map((r) => r['name'] as String).toList();
  }

  Future<List<String>> getLocalDesigns() async {
    final db = await database;
    await _ensureLocalDropdownTables(db);
    final rows = await db.query('local_designs', orderBy: 'name');
    return rows.map((r) => r['name'] as String).toList();
  }

  Future<void> insertLocalCategory(String name) async {
    if (name.trim().isEmpty) return;
    final db = await database;
    await _ensureLocalDropdownTables(db);
    await db.insert('local_categories', {'name': name.trim()}, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  Future<void> insertLocalProduct(String name) async {
    if (name.trim().isEmpty) return;
    final db = await database;
    await _ensureLocalDropdownTables(db);
    await db.insert('local_products', {'name': name.trim()}, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  Future<void> insertLocalDesign(String name) async {
    if (name.trim().isEmpty) return;
    final db = await database;
    await _ensureLocalDropdownTables(db);
    await db.insert('local_designs', {'name': name.trim()}, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  // ---- Order offline tables (v8) -------------------------------------------

  static Future<void> _createOrderOfflineTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS order_master_cache (
        client_code TEXT PRIMARY KEY,
        customers_json TEXT NOT NULL,
        daily_rates_json TEXT NOT NULL,
        branches_json TEXT NOT NULL,
        last_order_no INTEGER DEFAULT 0,
        cached_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_orders (
        local_id TEXT PRIMARY KEY,
        client_code TEXT NOT NULL,
        custom_order_id INTEGER DEFAULT 0,
        order_no TEXT,
        operation TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        sync_status TEXT DEFAULT 'pending',
        created_at TEXT NOT NULL,
        synced_at TEXT,
        last_error TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS orders_history_cache (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        client_code TEXT NOT NULL,
        custom_order_id INTEGER,
        order_json TEXT NOT NULL,
        cached_at TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_pending_orders_client ON pending_orders(client_code, sync_status)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_orders_history_client ON orders_history_cache(client_code)',
    );
  }

  static Future<void> _createPendingCustomersTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_customers (
        local_id TEXT PRIMARY KEY,
        client_code TEXT NOT NULL,
        temp_customer_id INTEGER NOT NULL,
        payload_json TEXT NOT NULL,
        sync_status TEXT DEFAULT 'pending',
        created_at TEXT NOT NULL,
        synced_at TEXT,
        last_error TEXT,
        server_customer_id INTEGER
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_pending_customers_client ON pending_customers(client_code, sync_status)',
    );
  }

  static Future<void> _createHeldSampleStockTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS held_sample_stock (
        bulkItemId INTEGER PRIMARY KEY,
        itemCode TEXT,
        rfid TEXT,
        tid TEXT,
        payload TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_held_sample_itemCode ON held_sample_stock(itemCode)',
    );
  }

  Future<void> saveOrderMasterCache({
    required String clientCode,
    required String customersJson,
    required String dailyRatesJson,
    required String branchesJson,
    required int lastOrderNo,
  }) async {
    final db = await database;
    await db.insert(
      'order_master_cache',
      {
        'client_code': clientCode,
        'customers_json': customersJson,
        'daily_rates_json': dailyRatesJson,
        'branches_json': branchesJson,
        'last_order_no': lastOrderNo,
        'cached_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Map<String, dynamic>?> loadOrderMasterCache(String clientCode) async {
    final db = await database;
    final rows = await db.query(
      'order_master_cache',
      where: 'client_code = ?',
      whereArgs: [clientCode],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first;
  }

  Future<void> updateCachedLastOrderNo(String clientCode, int lastOrderNo) async {
    final db = await database;
    await db.update(
      'order_master_cache',
      {'last_order_no': lastOrderNo, 'cached_at': DateTime.now().toIso8601String()},
      where: 'client_code = ?',
      whereArgs: [clientCode],
    );
  }

  Future<void> insertPendingOrder({
    required String localId,
    required String clientCode,
    required int customOrderId,
    required String orderNo,
    required String operation,
    required String payloadJson,
  }) async {
    final db = await database;
    await db.insert(
      'pending_orders',
      {
        'local_id': localId,
        'client_code': clientCode,
        'custom_order_id': customOrderId,
        'order_no': orderNo,
        'operation': operation,
        'payload_json': payloadJson,
        'sync_status': 'pending',
        'created_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getPendingOrders(String clientCode) async {
    final db = await database;
    // Prefer exact client match; if empty (legacy rows), also load blank client_code.
    var rows = await db.query(
      'pending_orders',
      where: "sync_status = 'pending' AND (client_code = ? OR client_code = '' OR client_code IS NULL)",
      whereArgs: [clientCode],
      orderBy: 'created_at ASC',
    );
    // Legacy / wrong client_code: still surface pending so sync + * work.
    if (rows.isEmpty) {
      rows = await db.query(
        'pending_orders',
        where: "sync_status = 'pending'",
        orderBy: 'created_at ASC',
      );
    }
    return rows;
  }

  /// All pending orders for any client (used when remapping / diagnostics).
  Future<List<Map<String, dynamic>>> getAllPendingOrders() async {
    final db = await database;
    return db.query(
      'pending_orders',
      where: "sync_status = 'pending'",
      orderBy: 'created_at ASC',
    );
  }

  Future<int> countPendingOrders(String clientCode) async {
    final db = await database;
    final r = await db.rawQuery(
      "SELECT COUNT(*) as c FROM pending_orders WHERE sync_status = 'pending' "
      "AND (client_code = ? OR client_code = '' OR client_code IS NULL)",
      [clientCode],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> markPendingOrderSynced(String localId, {int? customOrderId}) async {
    final db = await database;
    final data = <String, Object?>{
      'sync_status': 'synced',
      'synced_at': DateTime.now().toIso8601String(),
      'last_error': null,
    };
    if (customOrderId != null && customOrderId > 0) {
      data['custom_order_id'] = customOrderId;
    }
    await db.update(
      'pending_orders',
      data,
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  /// Re-queue create/update orders marked synced locally but never got a server id.
  Future<int> requeueUnconfirmedOrderUploads(String clientCode) async {
    final db = await database;
    return db.rawUpdate(
      "UPDATE pending_orders SET sync_status = 'pending', last_error = NULL "
      "WHERE client_code = ? AND sync_status = 'synced' AND operation = 'update' "
      "AND (custom_order_id IS NULL OR custom_order_id <= 0)",
      [clientCode],
    );
  }

  /// Remove create rows marked synced without a server id (already uploaded; re-upload
  /// would duplicate OrderNo on the server).
  Future<int> purgeUnconfirmedSyncedCreates(String clientCode) async {
    final db = await database;
    return db.delete(
      'pending_orders',
      where: "client_code = ? AND sync_status = 'synced' AND "
          "(operation = 'create' OR operation IS NULL OR operation = '') AND "
          "(custom_order_id IS NULL OR custom_order_id <= 0)",
      whereArgs: [clientCode],
    );
  }

  Future<void> markPendingOrderFailed(String localId, String error) async {
    final db = await database;
    await db.update(
      'pending_orders',
      {'last_error': error},
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  Future<bool> deletePendingOrder(String localId) async {
    final db = await database;
    final n = await db.delete(
      'pending_orders',
      where: 'local_id = ?',
      whereArgs: [localId],
    );
    return n > 0;
  }

  Future<bool> deletePendingByCustomOrderId(int customOrderId) async {
    final db = await database;
    final n = await db.delete(
      'pending_orders',
      where: 'custom_order_id = ?',
      whereArgs: [customOrderId],
    );
    return n > 0;
  }

  Future<void> replaceOrdersHistoryCache(String clientCode, List<dynamic> orders) async {
    final db = await database;
    final batch = db.batch();
    batch.delete('orders_history_cache', where: 'client_code = ?', whereArgs: [clientCode]);
    final now = DateTime.now().toIso8601String();
    for (final o in orders) {
      if (o is! Map) continue;
      batch.insert('orders_history_cache', {
        'client_code': clientCode,
        'custom_order_id': o['CustomOrderId'] as int? ?? 0,
        'order_json': jsonEncode(o),
        'cached_at': now,
      });
    }
    await batch.commit(noResult: true);
  }

  Future<List<dynamic>> loadOrdersHistoryCache(String clientCode) async {
    final db = await database;
    final rows = await db.query(
      'orders_history_cache',
      where: 'client_code = ?',
      whereArgs: [clientCode],
      orderBy: 'custom_order_id DESC',
    );
    return rows.map((r) => jsonDecode(r['order_json'] as String)).toList();
  }

  Future<void> replaceCustomersInMasterCache(String clientCode, String customersJson) async {
    final row = await loadOrderMasterCache(clientCode);
    if (row == null) return;
    await saveOrderMasterCache(
      clientCode: clientCode,
      customersJson: customersJson,
      dailyRatesJson: row['daily_rates_json'] as String? ?? '[]',
      branchesJson: row['branches_json'] as String? ?? '[]',
      lastOrderNo: row['last_order_no'] as int? ?? 0,
    );
  }

  Future<void> insertPendingCustomer({
    required String localId,
    required String clientCode,
    required int tempCustomerId,
    required String payloadJson,
  }) async {
    final db = await database;
    await db.insert(
      'pending_customers',
      {
        'local_id': localId,
        'client_code': clientCode,
        'temp_customer_id': tempCustomerId,
        'payload_json': payloadJson,
        'sync_status': 'pending',
        'created_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getPendingCustomers(String clientCode) async {
    final db = await database;
    var rows = await db.query(
      'pending_customers',
      where: "client_code = ? AND sync_status = 'pending'",
      whereArgs: [clientCode],
      orderBy: 'created_at ASC',
    );
    if (rows.isEmpty) {
      rows = await db.query(
        'pending_customers',
        where: "sync_status = 'pending'",
        orderBy: 'created_at ASC',
      );
    }
    return rows;
  }

  Future<List<Map<String, dynamic>>> getAllPendingCustomers() async {
    final db = await database;
    return db.query(
      'pending_customers',
      where: "sync_status = 'pending'",
      orderBy: 'created_at ASC',
    );
  }

  Future<int> countPendingCustomers(String clientCode) async {
    final db = await database;
    final r = await db.rawQuery(
      "SELECT COUNT(*) as c FROM pending_customers WHERE client_code = ? AND sync_status = 'pending'",
      [clientCode],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> markPendingCustomerSynced(String localId, int serverCustomerId) async {
    final db = await database;
    await db.update(
      'pending_customers',
      {
        'sync_status': 'synced',
        'synced_at': DateTime.now().toIso8601String(),
        'server_customer_id': serverCustomerId,
        'last_error': null,
      },
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  Future<void> markPendingCustomerFailed(String localId, String error) async {
    final db = await database;
    await db.update(
      'pending_customers',
      {'last_error': error},
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  Future<void> updatePendingOrderPayload(String localId, String payloadJson, {String? orderNo}) async {
    final db = await database;
    final data = <String, Object?>{
      'payload_json': payloadJson,
      'sync_status': 'pending',
      'last_error': null,
    };
    if (orderNo != null) data['order_no'] = orderNo;
    await db.update(
      'pending_orders',
      data,
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  String _sqlTrimOrUnknown(String column) {
    return "CASE WHEN TRIM(IFNULL($column, '')) = '' THEN 'Unknown' ELSE TRIM($column) END";
  }

  String _sqlProductDisplayExpr(bool useProductTitleNames) {
    if (!useProductTitleNames) return _sqlTrimOrUnknown('productName');
    return '''
CASE
  WHEN TRIM(IFNULL(productTitle, '')) != ''
   AND TRIM(IFNULL(productName, '')) = TRIM(productTitle)
   AND TRIM(IFNULL(design, '')) != ''
    THEN TRIM(design)
  WHEN TRIM(IFNULL(productName, '')) = '' THEN
    CASE WHEN TRIM(IFNULL(design, '')) = '' THEN 'Unknown' ELSE TRIM(design) END
  ELSE TRIM(productName)
END''';
  }

  String _sqlGroupExpr(String level, bool useProductTitleNames) {
    if (level == 'Product') return _sqlProductDisplayExpr(useProductTitleNames);
    if (level == 'Design') return _sqlTrimOrUnknown('design');
    return _sqlTrimOrUnknown('category');
  }

  void _addScanDisplayScope({
    required List<String> clauses,
    required List<dynamic> args,
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
    bool previouslyScannedOnly = false,
  }) {
    if (filterType != null &&
        filterType.isNotEmpty &&
        filterValue != null &&
        filterValue.isNotEmpty) {
      final filter = _verificationFilter(filterType, filterValue);
      if (filter.where != null) {
        clauses.add(filter.where!);
        if (filter.args != null) args.addAll(filter.args!);
      }
    }
    void addLabels(String expr, List<String> labels) {
      if (labels.isEmpty) return;
      final parts = <String>[];
      for (final label in labels) {
        parts.add('$expr = ?');
        args.add(label);
      }
      clauses.add('(${parts.join(' OR ')})');
    }

    addLabels(_sqlTrimOrUnknown('category'), categories);
    addLabels(_sqlProductDisplayExpr(useProductTitleNames), products);
    addLabels(_sqlTrimOrUnknown('design'), designs);

    final q = searchQuery.trim();
    if (q.isNotEmpty) {
      final like = '%${q.toLowerCase()}%';
      clauses.add('''(
        LOWER(IFNULL(productName, '')) LIKE ?
        OR LOWER(IFNULL(productTitle, '')) LIKE ?
        OR LOWER(IFNULL(itemCode, '')) LIKE ?
        OR LOWER(IFNULL(epc, '')) LIKE ?
        OR LOWER(IFNULL(rfid, '')) LIKE ?
        OR LOWER(IFNULL(design, '')) LIKE ?
      )''');
      args.addAll([like, like, like, like, like, like]);
    }
    if (previouslyScannedOnly) {
      clauses.add('IFNULL(isScanned, 0) = 1');
    }
  }

  /// Category / Product / Design totals for Inventory. Never loads item rows.
  Future<List<ScanDisplayGroupRow>> getScanDisplayGroups({
    required String level,
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];
    _addScanDisplayScope(
      clauses: clauses,
      args: args,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      designs: designs,
      searchQuery: searchQuery,
      useProductTitleNames: useProductTitleNames,
    );
    final expr = _sqlGroupExpr(level, useProductTitleNames);
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final maps = await db.rawQuery(
      '''
      SELECT $expr AS label,
             COUNT(*) AS qty,
             SUM(CAST(IFNULL(NULLIF(TRIM(grossWeight), ''), '0') AS REAL)) AS wt
      FROM bulk_items
      $where
      GROUP BY label
      ORDER BY label COLLATE NOCASE ASC
      ''',
      args,
    );
    return [
      for (final row in maps)
        ScanDisplayGroupRow(
          label: (row['label']?.toString().trim().isNotEmpty ?? false)
              ? row['label'].toString()
              : 'Unknown',
          totalQty: (row['qty'] as num?)?.toInt() ?? 0,
          totalWt: (row['wt'] as num?)?.toDouble() ?? 0,
        ),
    ];
  }

  Future<int> getScanDisplayScopedCount({
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
    bool previouslyScannedOnly = false,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];
    _addScanDisplayScope(
      clauses: clauses,
      args: args,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      designs: designs,
      searchQuery: searchQuery,
      useProductTitleNames: useProductTitleNames,
      previouslyScannedOnly: previouslyScannedOnly,
    );
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final result = await db.rawQuery(
      'SELECT COUNT(*) FROM bulk_items $where',
      args,
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<double> getScanDisplayScopedWeight({
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];
    _addScanDisplayScope(
      clauses: clauses,
      args: args,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      designs: designs,
      searchQuery: searchQuery,
      useProductTitleNames: useProductTitleNames,
    );
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final maps = await db.rawQuery(
      '''
      SELECT SUM(CAST(IFNULL(NULLIF(TRIM(grossWeight), ''), '0') AS REAL)) AS wt
      FROM bulk_items
      $where
      ''',
      args,
    );
    return (maps.first['wt'] as num?)?.toDouble() ?? 0;
  }

  /// Keyset page of Inventory rows for the current drill-down / tab.
  Future<List<BulkItem>> getScanDisplayScopedItemsPaged({
    required int limit,
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
    bool previouslyScannedOnly = false,
    int? afterBulkItemId,
    int? afterId,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];
    _addScanDisplayScope(
      clauses: clauses,
      args: args,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      designs: designs,
      searchQuery: searchQuery,
      useProductTitleNames: useProductTitleNames,
      previouslyScannedOnly: previouslyScannedOnly,
    );
    if (afterId != null) {
      clauses.add('(bulkItemId > ? OR (bulkItemId = ? AND id > ?))');
      args.addAll([afterBulkItemId ?? 0, afterBulkItemId ?? 0, afterId]);
    }
    final maps = await db.query(
      'bulk_items',
      columns: _scanDisplayColumns,
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'bulkItemId ASC, id ASC',
      limit: limit,
    );
    return _mapsToBulkItems(maps);
  }

  Future<List<String>> getScanDisplayDistinctLabels({
    required String level,
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    bool useProductTitleNames = false,
  }) async {
    final groups = await getScanDisplayGroups(
      level: level,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      useProductTitleNames: useProductTitleNames,
    );
    return [for (final group in groups) group.label];
  }

  /// Full-catalog save: stamp every scoped row unmatched, then mark matches.
  Future<void> markScanScopeUnmatched({
    String? filterType,
    String? filterValue,
    List<String> categories = const [],
    List<String> products = const [],
    List<String> designs = const [],
    String searchQuery = '',
    bool useProductTitleNames = false,
  }) async {
    final db = await database;
    final clauses = <String>[];
    final args = <dynamic>[];
    _addScanDisplayScope(
      clauses: clauses,
      args: args,
      filterType: filterType,
      filterValue: filterValue,
      categories: categories,
      products: products,
      designs: designs,
      searchQuery: searchQuery,
      useProductTitleNames: useProductTitleNames,
    );
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    await db.rawUpdate(
      "UPDATE bulk_items SET isScanned = 0, scannedStatus = 'Unmatched' $where",
      args,
    );
    invalidateBulkCache();
  }
}
