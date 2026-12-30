import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';

import '../models/bulk_item.dart';
import '../utils/tls_error.dart';

/// Background isolate entry for large labelled-stock sync (5–8L+ rows).
///
/// Mapping / skip / EPC-uniqueness rules are unchanged vs Sparkle.
/// Speed + crash fixes for ~5 lakh rows:
/// - Stream RFID JSON (no full-body decode)
/// - Recreate bulk_items without UNIQUE during insert, add unique index after
/// - Multi-row INSERT overlapping with parse/download
/// - HashSet EPC tracking, smaller SQLite cache (avoid OOM)
/// - Insert maps directly (no BulkItem per row)
class SyncIsolate {
  static const int _batchSize = 8000;
  static const int _rfidBatchSize = 2000;
  static const int _maxSkipped = 1000;
  static const int _progressIntervalMs = 1000;
  static const int _sqlChunkRows = 240;
  static const int _sqlChunkChars = 350000;
  static const Duration _streamIdleTimeout = Duration(seconds: 120);

  static const String _createBulkItemsSql = '''
CREATE TABLE IF NOT EXISTS bulk_items (
  id INTEGER PRIMARY KEY,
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
  epc TEXT,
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
)''';

  static const String _createRfidTagsSql = '''
CREATE TABLE IF NOT EXISTS rfid_tags (
  id INTEGER PRIMARY KEY,
  BarcodeNumber TEXT,
  TidValue TEXT,
  ClientCode TEXT,
  CreatedOn TEXT,
  LastUpdated TEXT,
  StatusType INTEGER
)''';

  static void run(Map<String, dynamic> params) async {
    final RootIsolateToken? rootToken = params['token'];
    final SendPort sendPort = params['sendPort'];
    final String baseUrl = params['baseUrl'];
    final String clientCode = params['clientCode'];
    final int roleId = params['roleId'];
    final List<int> branchIds = List<int>.from(params['branchIds']);
    final String token = params['tokenStr'];
    final String dbPath = params['dbPath'];
    final String tagTypeRaw =
        (params['tagType'] as String? ?? 'webreusable').trim().toLowerCase();
    final String tagType = tagTypeRaw.replaceAll(RegExp(r'[\s_-]+'), '');
    final bool isWebReusable =
        tagType == 'webreusable' || tagType.contains('reusable');
    final bool allowSingleAndWebReusable =
        params['allowSingleAndWebReusable'] as bool? ?? true;
    final usedEpcSet = HashSet<String>();

    try {
      if (rootToken != null) {
        BackgroundIsolateBinaryMessenger.ensureInitialized(rootToken);
      }
    } catch (e) {
      sendPort.send({
        'status': 'error',
        'message': 'Failed to start sync: $e',
      });
      return;
    }

    Database? db;
    HttpClient? httpClient;
    File? stockFile;
    Timer? heartbeat;
    Map<String, Object?> lastBeat = {
      'status': 'init',
      'message': 'Syncing...',
    };

    void emit(Map<String, Object?> message) {
      lastBeat = message;
      sendPort.send(message);
    }

    void sendProgress({
      required String status,
      required int processed,
      required int synced,
      required int total,
      String? message,
    }) {
      emit({
        'status': status,
        'processed': processed,
        'synced': synced,
        'total': total,
        'message': ?message,
      });
    }

    try {
      emit({'status': 'init', 'message': 'Syncing...'});
      // SQLite index builds and slow server headers block without UI messages.
      // A heartbeat keeps the app from treating a live sync as stuck.
      heartbeat = Timer.periodic(const Duration(seconds: 5), (_) {
        sendPort.send(lastBeat);
      });
      db = await _openSyncDatabase(dbPath, wal: true);
      await _prepareDatabaseForSync(db);
      db = await _ensureSyncDatabaseOpen(db, dbPath);
      await _configureBulkInsertPragmas(db);
      db = await _ensureSyncDatabaseOpen(db, dbPath);

      Map<String, String> rfidByBarcode = {};
      Object? lastConnectError;
      final stockFilePath = '$dbPath.stock_sync.json';
      for (var attempt = 0; attempt < 4; attempt++) {
        Future<File>? spoolFuture;
        try {
          httpClient?.close(force: true);
          httpClient = _createSyncHttpClient();
          await _deleteFile(stockFilePath);

          // Read the stock body while RFID is still downloading. Waiting until
          // RFID finished left the big response unread, so the socket stalled.
          final stockResponseFuture = _postStockSearch(
            httpClient: httpClient,
            baseUrl: baseUrl,
            clientCode: clientCode,
            roleId: roleId,
            branchIds: branchIds,
            token: token,
          );
          spoolFuture = () async {
            final response = await stockResponseFuture;
            if (response.statusCode != 200) {
              throw Exception(
                'Stock API returned status: ${response.statusCode}',
              );
            }
            return _spoolResponseToFile(response, stockFilePath);
          }();

          emit({'status': 'rfid', 'message': 'Syncing...'});
          rfidByBarcode = await _syncRfidTagsFromServer(
            httpClient: httpClient,
            baseUrl: baseUrl,
            clientCode: clientCode,
            token: token,
            db: db,
          );

          emit({
            'status': 'downloading',
            'message': 'Syncing...',
          });

          stockFile = await spoolFuture;
          lastConnectError = null;
          break;
        } catch (e) {
          lastConnectError = e;
          stockFile = null;
          if (spoolFuture != null) {
            try {
              await spoolFuture;
            } catch (_) {}
          }
          await _deleteFile(stockFilePath);
          if (!TlsError.isRetryable(e) || attempt == 3) rethrow;
          emit({
            'status': 'init',
            'message': 'Secure connection retry ${attempt + 1}...',
          });
          await Future<void>.delayed(Duration(milliseconds: 900 * (attempt + 1)));
        }
      }
      if (stockFile == null) {
        throw lastConnectError ?? Exception('Stock API connection failed');
      }

      emit({'status': 'rfid', 'message': 'Syncing...'});
      // Keep the current stock until the new download is fully saved.
      await _backupBulkItemsTable(db);

      int totalCount = 0;
      int processedCount = 0;
      int syncedCount = 0;
      var fillQueue = <List<Object?>>[];
      final List<String> skippedItemCodes = [];
      int lastProgressMs = 0;
      Future<void>? inflightInsert;
      final jsonView = _JsonView();

      void maybeSendProgress({bool force = false}) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (!force && now - lastProgressMs < _progressIntervalMs) return;
        lastProgressMs = now;
        sendProgress(
          status: 'syncing',
          processed: processedCount,
          synced: syncedCount,
          total: totalCount,
          message: totalCount > 0
              ? 'Processing $syncedCount of $totalCount'
              : 'Processing $syncedCount items...',
        );
      }

      Future<void> kickInsert({bool force = false}) async {
        if (fillQueue.isEmpty) return;
        if (!force && fillQueue.length < _batchSize) return;
        if (inflightInsert != null) {
          await inflightInsert;
          inflightInsert = null;
        }
        final toInsert = fillQueue;
        fillQueue = <List<Object?>>[];
        inflightInsert = _insertBulkBatch(db!, toInsert);
        maybeSendProgress();
      }

      final parser = _StreamingJsonParser(
        onTotalCountFound: (total) {
          totalCount = total;
          maybeSendProgress(force: true);
        },
        onItemFound: (itemJson) {
          processedCount++;
          try {
            jsonView.reset(itemJson);
            final mapped = _mapServerItemToRow(
              view: jsonView,
              rfidByBarcode: rfidByBarcode,
              isWebReusable: isWebReusable,
              allowSingleAndWebReusable: allowSingleAndWebReusable,
              usedEpcSet: usedEpcSet,
              skippedItemCodes: skippedItemCodes,
            );
            if (mapped != null) {
              fillQueue.add(mapped);
              syncedCount++;
            }
          } catch (_) {
            final code = _apiString(itemJson, const ['ItemCode', 'itemCode']);
            if (skippedItemCodes.length < _maxSkipped) {
              skippedItemCodes.add('$code - Mapping failed');
            }
          }
        },
        shouldFlush: () => fillQueue.length >= _batchSize,
        flush: kickInsert,
      );

      try {
        await for (final chunk in stockFile.openRead().transform(utf8.decoder)) {
          await parser.addChunk(chunk);
        }
      } finally {
        await _deleteFile(stockFile.path);
        stockFile = null;
      }

      await kickInsert(force: true);
      if (inflightInsert != null) {
        await inflightInsert;
      }

      sendProgress(
        status: 'syncing',
        processed: processedCount,
        synced: syncedCount,
        total: totalCount == 0 ? processedCount : totalCount,
        message: totalCount > 0
            ? 'Processing $syncedCount of $totalCount'
            : 'Processing $syncedCount items...',
      );
      // Keep journal OFF, exclusive lock, and a large memory cache while
      // 5 lakh lookup indexes are built. Switching to WAL first rewrites the file
      // and makes every CREATE INDEX spill to disk.
      db = await _prepareDatabaseForIndexBuild(db, dbPath);
      // Drop the backup first. Its indexes still own names like
      // idx_bulk_items_epc, so creating indexes before the drop is a no-op
      // and the live table is left unindexed (full scans freeze the app).
      await _dropBulkItemsBackup(db);
      final indexTotal = totalCount == 0 ? processedCount : totalCount;
      await _createBulkSecondaryIndexes(
        db,
        onIndex: (done, count) {
          sendProgress(
            status: 'syncing',
            processed: processedCount,
            synced: syncedCount,
            total: indexTotal,
            message: indexTotal > 0
                ? 'Processing $syncedCount of $indexTotal'
                : 'Saving stock indexes $done of $count',
          );
        },
      );
      await db.execute(_createRfidTagsSql);
      await _createRfidIndexes(db);
      db = await _finalizeSyncDatabase(db, dbPath);

      heartbeat.cancel();
      heartbeat = null;
      sendPort.send({
        'status': 'completed',
        'processed': processedCount,
        'synced': syncedCount,
        'total': totalCount == 0 ? processedCount : totalCount,
        'skipped': skippedItemCodes,
      });
    } catch (e) {
      if (db != null) {
        try {
          db = await _prepareDatabaseForIndexBuild(db, dbPath);
          await _restoreBulkItemsBackup(db);
          await db.execute(_createBulkItemsSql);
          try {
            await _createBulkSecondaryIndexes(db);
          } catch (_) {}
          await db.execute(_createRfidTagsSql);
          await _createRfidIndexes(db);
          db = await _finalizeSyncDatabase(db, dbPath);
        } catch (_) {}
      }
      heartbeat?.cancel();
      heartbeat = null;
      sendPort.send({
        'status': 'error',
        'message': _friendlySyncError(e),
      });
    } finally {
      heartbeat?.cancel();
      httpClient?.close(force: true);
      if (stockFile != null) {
        await _deleteFile(stockFile.path);
      }
      if (db != null) {
        try {
          await db.close();
        } catch (_) {}
      }
    }
  }

  static Future<File> _spoolResponseToFile(
    HttpClientResponse response,
    String path,
  ) async {
    final file = File(path);
    final sink = file.openWrite();
    try {
      await for (final chunk in response.timeout(_streamIdleTimeout)) {
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    return file;
  }

  static Future<void> _deleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static String _friendlySyncError(Object error) {
    final text = error.toString().toLowerCase();
    if (text.contains('database') ||
        text.contains('sqlite') ||
        text.contains('locked') ||
        text.contains('already-closed') ||
        text.contains('disk i/o')) {
      return 'Sync could not save stock. Please tap Sync Data again.';
    }
    return TlsError.friendly(error);
  }

  /// Clear a leftover exclusive lock / unfinished backup before a new 5 lakh sync.
  static Future<void> _prepareDatabaseForSync(Database db) async {
    try {
      await db.rawQuery('PRAGMA locking_mode=NORMAL');
    } catch (_) {}
    try {
      await db.rawQuery('PRAGMA journal_mode=WAL');
    } catch (_) {}
    await _restoreInterruptedBackup(db);
  }

  static Future<void> _restoreInterruptedBackup(Database db) async {
    try {
      final bak = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='bulk_items_sync_bak'",
      );
      if (bak.isEmpty) return;
      final saved = await db.rawQuery(
        'SELECT 1 FROM bulk_items_sync_bak LIMIT 1',
      );
      if (saved.isNotEmpty) {
        await db.execute('DROP TABLE IF EXISTS bulk_items');
        await db.execute('ALTER TABLE bulk_items_sync_bak RENAME TO bulk_items');
      } else {
        await db.execute('DROP TABLE IF EXISTS bulk_items_sync_bak');
      }
    } catch (_) {}
  }

  static Future<void> _configureBulkInsertPragmas(Database db) async {
    await db.rawQuery('PRAGMA synchronous = OFF');
    await db.rawQuery('PRAGMA temp_store = MEMORY');
    // 64MB cache — 200MB was a crash source on 5L rows + RFID maps.
    await db.rawQuery('PRAGMA cache_size = -65536');
    await db.rawQuery('PRAGMA locking_mode = EXCLUSIVE');
    try {
      await db.rawQuery('PRAGMA journal_mode = OFF');
    } catch (_) {}
    try {
      await db.rawQuery('PRAGMA mmap_size = 67108864');
    } catch (_) {}
  }

  /// Journal-mode changes can close the Android handle. Reopen in bulk mode
  /// so 5 lakh insert/index work does not fall back to slow WAL writes.
  static Future<Database> _ensureSyncDatabaseOpen(Database db, String dbPath) async {
    try {
      if (db.isOpen) {
        await db.rawQuery('SELECT 1');
        return db;
      }
    } catch (_) {}
    try {
      if (db.isOpen) await db.close();
    } catch (_) {}
    var reopened = await _openSyncDatabase(dbPath);
    try {
      await _configureBulkInsertPragmas(reopened);
    } catch (_) {}
    try {
      if (reopened.isOpen) {
        await reopened.rawQuery('SELECT 1');
        return reopened;
      }
    } catch (_) {}
    try {
      if (reopened.isOpen) await reopened.close();
    } catch (_) {}
    reopened = await _openSyncDatabase(dbPath);
    try {
      await reopened.rawQuery('PRAGMA locking_mode = EXCLUSIVE');
      await reopened.rawQuery('PRAGMA synchronous = OFF');
      await reopened.rawQuery('PRAGMA temp_store = MEMORY');
      await reopened.rawQuery('PRAGMA cache_size = -65536');
    } catch (_) {}
    return reopened;
  }

  /// Exclusive mode plus a journal change makes Android close the native
  /// database. The next statement then throws "attempt to re-open an
  /// already-closed object". Close our handle and open a fresh one in WAL.
  static Future<Database> _reopenAfterBulkInsert(Database db, String dbPath) async {
    try {
      if (db.isOpen) await db.rawQuery('PRAGMA locking_mode = NORMAL');
    } catch (_) {}
    try {
      if (db.isOpen) await db.close();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 80));
    return _openSyncDatabase(dbPath, wal: true);
  }

  static Future<void> _applyBulkIndexPragmas(Database db) async {
    await db.rawQuery('PRAGMA synchronous = OFF');
    await db.rawQuery('PRAGMA temp_store = MEMORY');
    await db.rawQuery('PRAGMA cache_size = -65536');
    await db.rawQuery('PRAGMA locking_mode = EXCLUSIVE');
    try {
      await db.rawQuery('PRAGMA mmap_size = 67108864');
    } catch (_) {}
    try {
      await db.rawQuery('PRAGMA journal_mode = OFF');
    } catch (_) {}
  }

  /// Stay in bulk-insert mode so 5 lakh CREATE INDEX sorts stay in RAM.
  static Future<Database> _prepareDatabaseForIndexBuild(
    Database db,
    String dbPath,
  ) async {
    var live = db;
    try {
      if (live.isOpen) {
        await live.rawQuery('SELECT 1');
      } else {
        live = await _openSyncDatabase(dbPath);
      }
    } catch (_) {
      try {
        if (live.isOpen) await live.close();
      } catch (_) {}
      live = await _openSyncDatabase(dbPath);
    }
    try {
      await _applyBulkIndexPragmas(live);
    } catch (_) {}
    try {
      if (live.isOpen) {
        await live.rawQuery('SELECT 1');
        return live;
      }
    } catch (_) {}
    try {
      if (live.isOpen) await live.close();
    } catch (_) {}
    live = await _openSyncDatabase(dbPath);
    try {
      await _applyBulkIndexPragmas(live);
    } catch (_) {}
    try {
      if (live.isOpen) await live.rawQuery('SELECT 1');
      return live;
    } catch (_) {}
    live = await _openSyncDatabase(dbPath);
    try {
      await live.rawQuery('PRAGMA synchronous = OFF');
      await live.rawQuery('PRAGMA temp_store = MEMORY');
      await live.rawQuery('PRAGMA cache_size = -65536');
      await live.rawQuery('PRAGMA locking_mode = EXCLUSIVE');
    } catch (_) {}
    return live;
  }

  /// Hand SQLite back in WAL so Inventory / scan can open it immediately.
  static Future<Database> _finalizeSyncDatabase(Database db, String dbPath) async {
    var live = db;
    try {
      if (!live.isOpen) {
        live = await _openSyncDatabase(dbPath, wal: true);
      }
    } catch (_) {
      live = await _openSyncDatabase(dbPath, wal: true);
    }
    try {
      if (live.isOpen) await live.rawQuery('PRAGMA locking_mode = NORMAL');
    } catch (_) {}
    try {
      if (live.isOpen) await live.rawQuery('PRAGMA journal_mode = WAL');
    } catch (_) {}
    try {
      if (live.isOpen) await live.rawQuery('PRAGMA synchronous = NORMAL');
    } catch (_) {}
    try {
      if (live.isOpen) {
        await live.rawQuery('SELECT 1');
        return live;
      }
    } catch (_) {}
    return _reopenAfterBulkInsert(live, dbPath);
  }

  static Future<Database> _openSyncDatabase(String dbPath, {bool wal = false}) async {
    Object? lastError;
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        final opened = await openDatabase(
          dbPath,
          singleInstance: false,
          onConfigure: (database) async {
            await database.rawQuery('PRAGMA busy_timeout=5000;');
            if (wal) {
              await database.rawQuery('PRAGMA journal_mode=WAL;');
              await database.rawQuery('PRAGMA synchronous=NORMAL;');
            }
          },
        ).timeout(const Duration(seconds: 8));
        if (opened.isOpen) return opened;
        lastError = StateError('Database closed while opening');
      } catch (error) {
        lastError = error;
      }
      await Future<void>.delayed(Duration(milliseconds: 100 * (attempt + 1)));
    }
    throw lastError ?? StateError('Sync database could not be opened');
  }

  static HttpClient _createSyncHttpClient() {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 25);
    client.idleTimeout = const Duration(minutes: 20);
    client.autoUncompress = true;
    client.maxConnectionsPerHost = 8;
    return client;
  }

  static Future<HttpClientResponse> _postStockSearch({
    required HttpClient httpClient,
    required String baseUrl,
    required String clientCode,
    required int roleId,
    required List<int> branchIds,
    required String token,
  }) async {
    final stockUrl = Uri.parse(
      '${baseUrl}api/ProductMaster/branch-labelled-stocks/search',
    );
    final stockRequest = await httpClient.postUrl(stockUrl);
    stockRequest.headers.contentType = ContentType.json;
    if (token.isNotEmpty) {
      stockRequest.headers.set('Authorization', 'Bearer $token');
    }
    stockRequest.write(
      jsonEncode({
        'ClientCode': clientCode,
        'RoleId': roleId,
        'ReturnAll': true,
        if (roleId != 1) 'branchIds': branchIds,
      }),
    );
    // Large catalogues can take minutes before the first response byte.
    return stockRequest.close().timeout(const Duration(minutes: 5));
  }

  static Future<void> _backupBulkItemsTable(Database db) async {
    await db.execute('DROP TABLE IF EXISTS bulk_items_sync_bak');
    // Keep the old indexes on the backup table. Dropping 5 lakh indexes here
    // stalls the overlay on Syncing. Index names are freed when backup is dropped.
    try {
      await db.execute('ALTER TABLE bulk_items RENAME TO bulk_items_sync_bak');
    } catch (_) {}
    await db.execute(_createBulkItemsSql);
  }

  static Future<void> _dropBulkItemsBackup(Database db) async {
    try {
      await db.execute('DROP TABLE IF EXISTS bulk_items_sync_bak');
    } catch (_) {}
  }

  static Future<void> _restoreBulkItemsBackup(Database db) async {
    await _restoreInterruptedBackup(db);
  }

  static Future<void> _resetRfidTagsTable(Database db) async {
    await db.execute('DROP TABLE IF EXISTS rfid_tags');
    await db.execute(_createRfidTagsSql);
  }

  static Future<void> _createBulkSecondaryIndexes(
    Database db, {
    void Function(int done, int total)? onIndex,
  }) async {
    const stmts = [
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_bulk_items_epc ON bulk_items(epc)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_bulkItemId ON bulk_items(bulkItemId)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_counterName ON bulk_items(counterName)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_boxName ON bulk_items(boxName)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_branchName ON bulk_items(branchName)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_category ON bulk_items(category)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_productName ON bulk_items(productName)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_design ON bulk_items(design)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_rfid ON bulk_items(rfid)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_itemCode ON bulk_items(itemCode)',
      'CREATE INDEX IF NOT EXISTS idx_bulk_items_tid ON bulk_items(tid)',
    ];
    for (var i = 0; i < stmts.length; i++) {
      onIndex?.call(i + 1, stmts.length);
      try {
        await db.execute(stmts[i]);
      } catch (_) {
        if (i == 0) {
          try {
            await db.execute(
              'CREATE INDEX IF NOT EXISTS idx_bulk_items_epc ON bulk_items(epc)',
            );
          } catch (_) {}
        }
      }
    }
  }

  static Future<void> _createRfidIndexes(Database db) async {
    try {
      await db.execute(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_rfid_tags_barcode ON rfid_tags(BarcodeNumber)',
      );
    } catch (_) {
      try {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_rfid_tags_barcode ON rfid_tags(BarcodeNumber)',
        );
      } catch (_) {}
    }
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rfid_tags_tid ON rfid_tags(TidValue)',
      );
    } catch (_) {}
  }

  static String _sqlLiteral(Object? v) {
    if (v == null) return 'NULL';
    if (v is int) return v.toString();
    if (v is double) {
      if (v.isNaN || v.isInfinite) return '0';
      return v.toString();
    }
    return "'${v.toString().replaceAll("'", "''")}'";
  }

  /// Multi-row INSERT via SQL literals: stays under Android Binder ~1MB limit
  /// (sqflite batch of thousands of maps can crash) and avoids SQLITE 999-bind cap.
  static Future<void> _insertBulkBatch(
    Database db,
    List<List<Object?>> items,
  ) async {
    if (items.isEmpty) return;
    const prefix =
        'INSERT INTO bulk_items (bulkItemId,productName,productTitle,itemCode,rfid,grossWeight,stoneWeight,diamondWeight,netWeight,category,design,purity,makingPerGram,makingPercent,fixMaking,fixWastage,stoneAmount,diamondAmount,sku,epc,vendor,tid,box,designCode,productCode,imageUrl,totalQty,pcs,matchedPcs,totalGwt,matchGwt,totalStoneWt,matchStoneWt,totalNetWt,matchNetWt,unmatchedQty,matchedQty,unmatchedGrossWt,mrp,counterName,counterId,boxId,boxName,branchId,branchName,packetId,packetName,scannedStatus,categoryId,productId,branchType,designId,isScanned,totalWt,categoryWt,skuId,purityId,status,hallmarkAmount) VALUES ';
    await db.transaction((txn) async {
      final buf = StringBuffer();
      var rowsInStmt = 0;

      Future<void> flush() async {
        if (rowsInStmt == 0) return;
        await txn.execute(buf.toString());
        buf.clear();
        rowsInStmt = 0;
      }

      for (final row in items) {
        if (rowsInStmt == 0) {
          buf.write(prefix);
        } else {
          buf.write(',');
        }
        buf.write('(');
        for (var c = 0; c < row.length; c++) {
          if (c > 0) buf.write(',');
          buf.write(_sqlLiteral(row[c]));
        }
        buf.write(')');
        rowsInStmt++;
        if (rowsInStmt >= _sqlChunkRows || buf.length >= _sqlChunkChars) {
          await flush();
        }
      }
      await flush();
    });
  }

  static Future<void> _insertRfidBatch(
    Database db,
    List<List<Object?>> rows,
  ) async {
    if (rows.isEmpty) return;
    const prefix =
        'INSERT INTO rfid_tags (BarcodeNumber,TidValue,ClientCode,CreatedOn,LastUpdated,StatusType) VALUES ';
    await db.transaction((txn) async {
      final buf = StringBuffer();
      var rowsInStmt = 0;

      Future<void> flush() async {
        if (rowsInStmt == 0) return;
        await txn.execute(buf.toString());
        buf.clear();
        rowsInStmt = 0;
      }

      for (final row in rows) {
        if (rowsInStmt == 0) {
          buf.write(prefix);
        } else {
          buf.write(',');
        }
        buf.write('(');
        for (var c = 0; c < row.length; c++) {
          if (c > 0) buf.write(',');
          buf.write(_sqlLiteral(row[c]));
        }
        buf.write(')');
        rowsInStmt++;
        if (rowsInStmt >= _sqlChunkRows || buf.length >= _sqlChunkChars) {
          await flush();
        }
      }
      await flush();
    });
  }

  /// Streams GetAllRFID, builds barcode→TID map, persists tags. Best-effort.
  static Future<Map<String, String>> _syncRfidTagsFromServer({
    required HttpClient httpClient,
    required String baseUrl,
    required String clientCode,
    required String token,
    required Database db,
  }) async {
    final map = HashMap<String, String>();
    if (clientCode.trim().isEmpty) return map;

    try {
      final url = Uri.parse('${baseUrl}api/ProductMaster/GetAllRFID');
      final request = await httpClient.postUrl(url);
      request.headers.contentType = ContentType.json;
      if (token.isNotEmpty) {
        request.headers.set('Authorization', 'Bearer $token');
      }
      request.write(jsonEncode({'ClientCode': clientCode}));
      final response = await request.close().timeout(const Duration(minutes: 3));
      if (response.statusCode != 200) return map;

      var tableReady = false;
      var fill = <List<Object?>>[];
      Future<void>? inflight;
      final view = _JsonView();

      Future<void> kick({bool force = false}) async {
        if (fill.isEmpty) return;
        if (!force && fill.length < _rfidBatchSize) return;
        if (inflight != null) {
          await inflight;
          inflight = null;
        }
        final toInsert = fill;
        fill = <List<Object?>>[];
        inflight = _insertRfidBatch(db, toInsert);
      }

      final parser = _StreamingJsonParser(
        topLevelArray: true,
        onArrayStarted: () async {
          if (!tableReady) {
            await _resetRfidTagsTable(db);
            tableReady = true;
          }
        },
        onItemFound: (raw) {
          view.reset(raw);
          final barcode = view.str(const [
            'BarcodeNumber',
            'barcodeNumber',
            'RFIDCode',
          ]);
          if (barcode.isEmpty) return;
          final tid = view.str(const [
            'TidValue',
            'TIDNumber',
            'TidNumber',
            'EPC',
          ]);
          map[barcode.toUpperCase()] = tid.toUpperCase();
          fill.add([
            barcode,
            tid,
            view.str(const ['ClientCode']),
            view.str(const ['CreatedOn']),
            view.str(const ['LastUpdated']),
            (raw['StatusType'] == true || raw['StatusType'] == 1) ? 1 : 0,
          ]);
        },
        shouldFlush: () => fill.length >= _rfidBatchSize,
        flush: kick,
      );

      await for (final chunk
          in response.transform(utf8.decoder).timeout(_streamIdleTimeout)) {
        if (parser.rejectedNonArray) break;
        await parser.addChunk(chunk);
      }

      if (!tableReady) return map;

      await kick(force: true);
      if (inflight != null) await inflight;
      // Indexes created after labelled-stock insert so RFID unique-index
      // build does not block the main 5L stock download.
    } catch (_) {
      try {
        await db.execute(_createRfidTagsSql);
      } catch (_) {}
    }
    return map;
  }

  /// Per-item dual mapping (unchanged rules):
  /// 1) API RFIDCode present → keep RFID, EPC from TIDNumber or rfid lookup
  /// 2) API RFIDCode null → EPC/TID = convertToHex(itemCode), RFID blank
  static List<Object?>? _mapServerItemToRow({
    required _JsonView view,
    required Map<String, String> rfidByBarcode,
    required bool isWebReusable,
    required bool allowSingleAndWebReusable,
    required Set<String> usedEpcSet,
    required List<String> skippedItemCodes,
  }) {
    // Tag-type flags kept for isolate API; mapping is per-item so both flows
    // work in the same sync (RFID present vs RFID null→hex).
    // ignore: unnecessary_statements
    (isWebReusable, allowSingleAndWebReusable);

    final status = view.str(const ['Status', 'status']);
    final itemCode = view.str(const ['ItemCode', 'itemCode']);
    final categoryId = view.asInt(const ['CategoryId', 'categoryId']);
    final categoryName = view.str(const ['CategoryName', 'categoryName']);
    final productId = view.asInt(const ['ProductId', 'productId']);
    final productName = view.str(const ['ProductName', 'productName']);

    void addSkipped(String reason) {
      if (skippedItemCodes.length < _maxSkipped) {
        skippedItemCodes.add('$itemCode - $reason');
      }
    }

    if (status != 'ApiActive' && status != 'Active') {
      addSkipped('Inactive status: $status');
      return null;
    }
    if (itemCode.isEmpty) {
      addSkipped('ItemCode is null or blank');
      return null;
    }
    if (categoryId == null || categoryName.isEmpty) {
      addSkipped('Category is null');
      return null;
    }
    if (productId == null || productName.isEmpty) {
      addSkipped('Product is null');
      return null;
    }

    final apiRfid = view.str(const [
      'RFIDCode',
      'RfidCode',
      'rfidCode',
      'RFID',
      'rfid',
      'RfidBarcode',
      'rfidBarcode',
    ]).trim();
    final apiTid = view.str(const [
      'TIDNumber',
      'TidNumber',
      'tidNumber',
      'TidValue',
      'tidValue',
      'TID',
      'tid',
      'EPC',
      'Epc',
      'epc',
      'EpcValue',
      'epcValue',
    ]).trim();

    late final String epcOut;
    late final String tidOut;

    if (apiRfid.isNotEmpty) {
      var tid = apiTid;
      var epc = apiTid;
      if (epc.isEmpty) {
        final lookupEpc = rfidByBarcode[apiRfid.toUpperCase()];
        if (lookupEpc != null && lookupEpc.isNotEmpty) {
          epc = lookupEpc;
          tid = lookupEpc;
        } else {
          epc = apiRfid;
        }
      }

      if (epc.trim().isEmpty) {
        epcOut = '';
        tidOut = tid;
      } else {
        final epcKey = epc.trim().toUpperCase();
        if (usedEpcSet.contains(epcKey)) {
          epcOut = '';
          tidOut = tid;
        } else {
          usedEpcSet.add(epcKey);
          epcOut = epc;
          tidOut = tid.isEmpty ? epc : tid;
        }
      }
    } else {
      final hex = _convertToHex(itemCode);
      final epcKey = hex.toUpperCase();
      if (usedEpcSet.contains(epcKey)) {
        epcOut = '';
        tidOut = '';
      } else {
        usedEpcSet.add(epcKey);
        epcOut = hex;
        tidOut = hex;
      }
    }

    final epcTrim = epcOut.trim();
    final tidTrim = tidOut.trim();

    return [
      view.rawInt('Id', 'id'),
      productName,
      view.str(const ['ProductTitle', 'productTitle']),
      itemCode,
      apiRfid,
      view.str(const ['GrossWt', 'grossWt']),
      view.str(const ['TotalStoneWeight', 'totalStoneWeight']),
      view.str(const ['TotalDiamondWeight', 'totalDiamondWeight']),
      view.str(const ['NetWt', 'netWt']),
      categoryName,
      view.str(const ['DesignName', 'designName']),
      view.str(const ['PurityName', 'purityName']),
      view.str(const ['MakingPerGram', 'makingPerGram']),
      view.str(const ['MakingPercentage', 'makingPercentage']),
      view.str(const ['MakingFixedAmt', 'makingFixedAmt']),
      view.str(const ['MakingFixedWastage', 'makingFixedWastage']),
      view.str(const ['TotalStoneAmount', 'totalStoneAmount']),
      view.str(const ['TotalDiamondAmount', 'totalDiamondAmount']),
      view.str(const ['SKU', 'sku']),
      epcTrim.isEmpty ? null : epcTrim,
      view.str(const ['VendorName', 'vendorName']),
      tidTrim.isEmpty ? null : tidTrim,
      '',
      '',
      view.str(const ['ProductCode', 'productCode']),
      view.str(const ['Images', 'image', 'Image', 'images']),
      view.rawInt('Quantity'),
      view.rawInt('Pieces'),
      0,
      0.0,
      0.0,
      view.rawDouble('TotalStoneWeight'),
      0.0,
      view.rawDouble('NetWt'),
      0.0,
      0,
      0,
      0.0,
      view.rawDouble('MRP'),
      view.str(const ['CounterName', 'counterName']),
      view.rawInt('CounterId'),
      view.rawInt('BoxId'),
      view.str(const ['BoxName', 'boxName']),
      view.rawInt('BranchId'),
      view.str(const ['BranchName', 'branchName']),
      view.rawInt('PacketId'),
      view.str(const ['PacketName', 'packetName']),
      '',
      view.rawInt('CategoryId'),
      view.rawInt('ProductId'),
      view.str(const ['BranchType', 'branchType']),
      view.rawInt('DesignId'),
      0,
      _totalWtForLocalDb(view),
      view.str(const ['WeightCategory', 'weightCategory']),
      view.rawInt('SKUId'),
      view.rawInt('PurityId'),
      status,
      BulkItem.readHallmarkAmount(view.raw),
    ];
  }

  /// Local DB only. Valid API TotalWt is kept; blank/null uses GrossWt.
  static double _totalWtForLocalDb(_JsonView view) {
    final total = view.str(const ['TotalWt', 'TotalWeight', 'totalWt', 'totalWeight']);
    if (total.isNotEmpty) {
      return double.tryParse(total) ?? 0.0;
    }
    final gross = view.str(const ['GrossWt', 'grossWt']);
    if (gross.isNotEmpty) {
      return double.tryParse(gross) ?? 0.0;
    }
    return 0.0;
  }

  static String _apiString(Map<String, dynamic> json, List<String> keys) {
    final view = _JsonView()..reset(json);
    return view.str(keys);
  }

  static final List<String> _hexByte = List<String>.generate(
    256,
    (i) => i.toRadixString(16).padLeft(2, '0').toUpperCase(),
  );

  /// Matches Sparkle [BulkViewModel.convertToHex] exactly:
  /// each char → 2-digit hex, then prepend "00" until length % 4 == 0.
  static String _convertToHex(String input) {
    final buf = StringBuffer();
    for (final unit in input.trim().codeUnits) {
      if (unit <= 255) {
        buf.write(_hexByte[unit]);
      } else {
        buf.write(unit.toRadixString(16).padLeft(2, '0').toUpperCase());
      }
    }
    var hex = buf.toString();
    while (hex.length % 4 != 0) {
      hex = '00$hex';
    }
    return hex;
  }
}

/// Case-insensitive API reader; builds the lower-key map at most once per item.
class _JsonView {
  _JsonView();
  Map<String, dynamic> raw = const {};
  Map<String, dynamic>? _lower;

  void reset(Map<String, dynamic> json) {
    raw = json;
    _lower = null;
  }

  Map<String, dynamic> get lower => _lower ??= {
        for (final e in raw.entries) e.key.toLowerCase(): e.value,
      };

  static String? _pick(dynamic v) {
    if (v == null) return null;
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty || s.toLowerCase() == 'null') return null;
      return s;
    }
    final s = v.toString().trim();
    if (s.isEmpty || s.toLowerCase() == 'null') return null;
    return s;
  }

  String str(List<String> keys) {
    for (final key in keys) {
      final s = _pick(raw[key]);
      if (s != null) return s;
    }
    for (final key in keys) {
      final s = _pick(lower[key.toLowerCase()]);
      if (s != null) return s;
    }
    return '';
  }

  int? asInt(List<String> keys) {
    for (final key in keys) {
      final rawVal = raw[key];
      if (rawVal == null) continue;
      if (rawVal is int) return rawVal;
      final v = int.tryParse(rawVal.toString());
      if (v != null) return v;
    }
    for (final key in keys) {
      final v = int.tryParse(lower[key.toLowerCase()]?.toString() ?? '');
      if (v != null) return v;
    }
    return null;
  }

  int rawInt(String key, [String? key2]) {
    final v = raw[key] ?? (key2 != null ? raw[key2] : null);
    if (v is int) return v;
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  double rawDouble(String key) {
    final v = raw[key];
    if (v is double) return v;
    if (v is int) return v.toDouble();
    return double.tryParse(v?.toString() ?? '') ?? 0.0;
  }
}

/// Streams JSON objects from `{ TotalCount, Items: [...] }` or a top-level
/// array without loading the full response into memory.
class _StreamingJsonParser {
  final void Function(int)? onTotalCountFound;
  final void Function(Map<String, dynamic>) onItemFound;
  final Future<void> Function()? onArrayStarted;
  final bool Function()? shouldFlush;
  final Future<void> Function()? flush;
  final bool topLevelArray;

  _StreamingJsonParser({
    required this.onItemFound,
    this.onTotalCountFound,
    this.onArrayStarted,
    this.shouldFlush,
    this.flush,
    this.topLevelArray = false,
  });

  bool _inItemsArray = false;
  bool _totalCountEmitted = false;
  bool _arrayStartedNotified = false;
  bool rejectedNonArray = false;
  int _braceCount = 0;
  bool _inString = false;
  bool _escape = false;
  final StringBuffer _carry = StringBuffer();
  final StringBuffer _headerBuffer = StringBuffer();

  Future<void> addChunk(String chunk) async {
    if (rejectedNonArray) return;

    if (!_inItemsArray) {
      if (topLevelArray) {
        await _enterTopLevelArray(chunk);
        return;
      }

      _headerBuffer.write(chunk);
      var header = _headerBuffer.toString();
      if (header.length > 65536) {
        header = header.substring(header.length - 32768);
        _headerBuffer
          ..clear()
          ..write(header);
      }

      if (!_totalCountEmitted && header.contains('TotalCount')) {
        final match = RegExp(r'"TotalCount"\s*:\s*(\d+)').firstMatch(header);
        if (match != null) {
          final total = int.tryParse(match.group(1) ?? '');
          if (total != null) {
            _totalCountEmitted = true;
            onTotalCountFound?.call(total);
          }
        }
      }

      var itemsIndex = header.indexOf('"Items"');
      if (itemsIndex < 0) itemsIndex = header.indexOf('"items"');
      if (itemsIndex >= 0) {
        final bracket = header.indexOf('[', itemsIndex);
        if (bracket >= 0) {
          _inItemsArray = true;
          final remainingChunk = header.substring(bracket + 1);
          _headerBuffer.clear();
          await _notifyArrayStarted();
          await _processItemsContent(remainingChunk);
        }
      }
    } else {
      await _processItemsContent(chunk);
    }
  }

  Future<void> _enterTopLevelArray(String chunk) async {
    for (var i = 0; i < chunk.length; i++) {
      final code = chunk.codeUnitAt(i);
      if (code == 32 || code == 9 || code == 10 || code == 13) continue;
      if (code == 91) {
        _inItemsArray = true;
        await _notifyArrayStarted();
        await _processItemsContent(chunk.substring(i + 1));
        return;
      }
      rejectedNonArray = true;
      return;
    }
  }

  Future<void> _notifyArrayStarted() async {
    if (_arrayStartedNotified) return;
    _arrayStartedNotified = true;
    await onArrayStarted?.call();
  }

  Future<void> _processItemsContent(String chunk) async {
    final n = chunk.length;
    var copyStart = _braceCount >= 1 ? 0 : -1;

    for (var i = 0; i < n; i++) {
      final code = chunk.codeUnitAt(i);

      if (_escape) {
        _escape = false;
        continue;
      }

      if (code == 92) {
        _escape = true;
        continue;
      }

      if (code == 34) {
        _inString = !_inString;
        continue;
      }

      if (_inString) continue;

      if (code == 123) {
        if (_braceCount == 0) {
          copyStart = i;
          _carry.clear();
        }
        _braceCount++;
      } else if (code == 125) {
        if (_braceCount <= 0) continue;
        _braceCount--;
        if (_braceCount == 0 && copyStart >= 0) {
          final slice = chunk.substring(copyStart, i + 1);
          final itemStr =
              _carry.isEmpty ? slice : '${_carry.toString()}$slice';
          _carry.clear();
          copyStart = -1;
          await _emitItem(itemStr);
        }
      } else if (code == 93 && _braceCount == 0) {
        _inItemsArray = false;
        return;
      }
    }

    if (_braceCount >= 1 && copyStart >= 0) {
      _carry.write(chunk.substring(copyStart));
    }
  }

  Future<void> _emitItem(String itemStr) async {
    try {
      final jsonMap = jsonDecode(itemStr);
      if (jsonMap is Map<String, dynamic>) {
        onItemFound(jsonMap);
      } else if (jsonMap is Map) {
        onItemFound(Map<String, dynamic>.from(jsonMap));
      } else {
        return;
      }
      if (shouldFlush?.call() == true) {
        await flush?.call();
      }
    } catch (_) {}
  }
}
