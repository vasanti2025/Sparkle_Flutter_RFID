import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../models/bulk_item.dart';
import '../services/db_service.dart';
import '../services/pref_service.dart';
import '../services/sync_isolate.dart';
import '../services/api_service.dart';
import '../utils/product_image.dart';
import '../utils/user_facing_error.dart';

class ProductViewModel extends ChangeNotifier {
  final PrefService _prefService;
  final DbService _dbService;
  final ApiService _apiService;

  ProductViewModel({
    required PrefService prefService,
    required DbService dbService,
    required ApiService apiService,
  })  : _prefService = prefService,
        _dbService = dbService,
        _apiService = apiService;

  // Sync state variables
  bool _isLoading = false;
  double _syncProgress = 0.0;
  String _syncStatusText = '';
  int _syncTotalCount = 0;
  int _syncSyncedCount = 0;
  bool _syncCompleted = false;
  List<String> _skippedItemCodes = [];
  String? _errorMessage;
  StreamSubscription<dynamic>? _syncSubscription;
  Isolate? _syncIsolate;
  ReceivePort? _syncReceivePort;
  ReceivePort? _syncExitPort;
  Completer<void>? _syncIsolateExited;
  Timer? _syncWatchdog;
  int _syncGeneration = 0;
  bool _syncGotIsolateMessage = false;
  int _syncStartRetries = 0;

  bool get isLoading => _isLoading;
  double get syncProgress => _syncProgress;
  String get syncStatusText => _syncStatusText;
  int get syncTotalCount => _syncTotalCount;
  int get syncSyncedCount => _syncSyncedCount;
  bool get syncCompleted => _syncCompleted;
  List<String> get skippedItemCodes => _skippedItemCodes;
  String? get errorMessage => _errorMessage;

  // Product List state variables (Pagination)
  final List<BulkItem> _products = [];
  bool _isListLoading = false;
  bool _hasReachedEnd = false;
  int _offset = 0;
  static const int _pageSize = 50;
  int _filteredTotalCount = 0;
  int _listLoadGeneration = 0;

  List<BulkItem> get products => _products;
  bool get isListLoading => _isListLoading;
  bool get hasReachedEnd => _hasReachedEnd;
  /// Full filtered stock count for toolbar (list still loads 50 at a time).
  int get filteredTotalCount => _filteredTotalCount;

  // Search and Filter variables
  String _searchQuery = '';
  String _selectedSku = '';
  String _selectedCategory = '';
  String _selectedProduct = '';
  String _selectedDesign = '';
  String _selectedPurity = '';

  // Filter option lists
  List<String> _skuOptions = [];
  List<String> _categoryOptions = [];
  List<String> _productOptions = [];
  List<String> _designOptions = [];
  List<String> _purityOptions = [];

  // Getters for Search & Filter
  String get searchQuery => _searchQuery;
  String get selectedSku => _selectedSku;
  String get selectedCategory => _selectedCategory;
  String get selectedProduct => _selectedProduct;
  String get selectedDesign => _selectedDesign;
  String get selectedPurity => _selectedPurity;

  // Getters for Options
  List<String> get skuOptions => _skuOptions;
  List<String> get categoryOptions => _categoryOptions;
  List<String> get productOptions => _productOptions;
  List<String> get designOptions => _designOptions;
  List<String> get purityOptions => _purityOptions;

  // Setters that trigger refresh
  void updateSearchQuery(String query) {
    if (_searchQuery == query) return;
    _searchQuery = query;
    notifyListeners();
    refreshList();
  }

  void updateFilters({
    String? sku,
    String? category,
    String? product,
    String? design,
    String? purity,
  }) {
    if (sku != null) _selectedSku = sku;
    if (category != null) _selectedCategory = category;
    if (product != null) _selectedProduct = product;
    if (design != null) _selectedDesign = design;
    if (purity != null) _selectedPurity = purity;
    notifyListeners();
    refreshList();
  }

  void resetFilters() {
    _searchQuery = '';
    _selectedSku = '';
    _selectedCategory = '';
    _selectedProduct = '';
    _selectedDesign = '';
    _selectedPurity = '';
    notifyListeners();
    refreshList();
  }

  void clearSyncCompleted() {
    _syncCompleted = false;
    notifyListeners();
  }

  void clearErrorMessage() {
    _errorMessage = null;
    notifyListeners();
  }

  /// Cancel any in-flight sync and clear sticky loading (needed after logout / stuck sync).
  Future<void> resetForLogout() async {
    await _syncSubscription?.cancel();
    _syncSubscription = null;
    _isLoading = false;
    _syncProgress = 0.0;
    _syncStatusText = '';
    _syncTotalCount = 0;
    _syncSyncedCount = 0;
    _syncCompleted = false;
    _skippedItemCodes = [];
    _errorMessage = null;
    _products.clear();
    _offset = 0;
    _hasReachedEnd = false;
    _isListLoading = false;
    _listLoadGeneration++;
    _syncGeneration++;
    resetFiltersWithoutRefresh();
    unawaited(_stopSyncIsolate(forceKill: true));
    _dbService.endStockSync();
    notifyListeners();
  }

  Future<void> _stopSyncIsolate({bool forceKill = false}) async {
    _syncWatchdog?.cancel();
    _syncWatchdog = null;
    final isolate = _syncIsolate;
    if (isolate != null && !forceKill) {
      await _waitForSyncIsolateExit(const Duration(seconds: 4));
    }
    await _syncSubscription?.cancel();
    _syncSubscription = null;
    try {
      _syncReceivePort?.close();
    } catch (_) {}
    _syncReceivePort = null;
    try {
      _syncExitPort?.close();
    } catch (_) {}
    _syncExitPort = null;
    _syncIsolate = null;
    if (isolate != null && forceKill) {
      try {
        isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    final exited = _syncIsolateExited;
    _syncIsolateExited = null;
    if (exited != null && !exited.isCompleted) exited.complete();
  }

  Future<void> _waitForSyncIsolateExit(Duration timeout) async {
    final exited = _syncIsolateExited;
    if (exited == null) return;
    try {
      await exited.future.timeout(timeout);
    } catch (_) {}
  }

  void _armSyncWatchdog(int generation) {
    _syncWatchdog?.cancel();
    _syncWatchdog = Timer(const Duration(seconds: 25), () {
      if (generation != _syncGeneration || !_isLoading) return;
      if (_syncGotIsolateMessage) return;
      unawaited(_retryOrFailStuckSync(generation));
    });
  }

  /// Restart only when the isolate goes silent. A slow download or index
  /// build still sends heartbeats, so a live sync is not killed at 0%.
  void _armSyncStallWatchdog(int generation) {
    _syncWatchdog?.cancel();
    _syncWatchdog = Timer(const Duration(seconds: 90), () {
      if (generation != _syncGeneration || !_isLoading) return;
      unawaited(_retryOrFailStuckSync(generation));
    });
  }

  Future<void> _retryOrFailStuckSync(int generation) async {
    if (generation != _syncGeneration || !_isLoading) return;
    await _stopSyncIsolate(forceKill: true);
    _dbService.endStockSync();
    try {
      await _dbService.recoverAfterInterruptedSync();
    } catch (_) {}
    if (_syncStartRetries < 1) {
      _syncStartRetries++;
      _isLoading = false;
      await syncProducts(force: true);
      return;
    }
    _isLoading = false;
    _syncStatusText = 'Sync failed';
    _errorMessage = 'Sync stopped. Please tap Sync Data again.';
    notifyListeners();
  }

  void resetFiltersWithoutRefresh() {
    _searchQuery = '';
    _selectedSku = '';
    _selectedCategory = '';
    _selectedProduct = '';
    _selectedDesign = '';
    _selectedPurity = '';
    _skuOptions = [];
    _categoryOptions = [];
    _productOptions = [];
    _designOptions = [];
    _purityOptions = [];
  }

  /// Drop in-memory Product List so the next open reloads from SQLite.
  void invalidateStockList() {
    _listLoadGeneration++;
    _products.clear();
    _offset = 0;
    _hasReachedEnd = false;
    _isListLoading = false;
    _filteredTotalCount = 0;
    notifyListeners();
  }

  /// Force-start sync even if a previous attempt left `_isLoading` stuck.
  Future<void> syncProducts({bool force = false}) async {
    if (_isLoading && !force) return;
    if (_isLoading && force) {
      await _stopSyncIsolate(forceKill: true);
      _isLoading = false;
      // Release the stock lock before recovery. Recovery opens SQLite, and
      // that open waits forever while the previous sync still owns the lock.
      _dbService.endStockSync();
      try {
        await _dbService.recoverAfterInterruptedSync();
      } catch (_) {}
    }

    await _stopSyncIsolate();

    final generation = ++_syncGeneration;
    if (!force) _syncStartRetries = 0;
    _syncGotIsolateMessage = false;
    _isLoading = true;
    _syncProgress = 0.0;
    _syncStatusText = 'Syncing...';
    _syncTotalCount = 0;
    _syncSyncedCount = 0;
    _syncCompleted = false;
    _skippedItemCodes = [];
    _errorMessage = null;
    notifyListeners();
    _armSyncWatchdog(generation);

    final employee = _prefService.getEmployee();
    if (employee == null) {
      _syncWatchdog?.cancel();
      _isLoading = false;
      _errorMessage = 'Unable to load user. Please try again.';
      notifyListeners();
      return;
    }

    final tokenStr = _prefService.getToken() ?? '';
    final clientCode = employee.clientCode ?? '';
    final roleId = employee.roleId ?? 0;
    final branchIds = _prefService.getBranchIds();
    final baseUrl = _prefService.getEffectiveApiBaseUrl();
    final tagType = _prefService.getRfidType();
    final allowSingleAndWebReusable = _prefService.isWebReusableTagEnabled();

    final dbPath = p.join(await getDatabasesPath(), 'sparkle_rfid.db');
    if (generation != _syncGeneration) return;
    final rootToken = RootIsolateToken.instance;

    if (rootToken == null) {
      _syncWatchdog?.cancel();
      _isLoading = false;
      _errorMessage = 'Failed to fetch RootIsolateToken';
      notifyListeners();
      return;
    }

    final receivePort = ReceivePort();
    final exitPort = ReceivePort();
    _syncReceivePort = receivePort;
    _syncExitPort = exitPort;
    _syncIsolateExited = Completer<void>();
    int lastUiUpdateMs = 0;

    final params = {
      'token': rootToken,
      'sendPort': receivePort.sendPort,
      'baseUrl': baseUrl,
      'clientCode': clientCode,
      'roleId': roleId,
      'branchIds': branchIds,
      'tokenStr': tokenStr,
      'dbPath': dbPath,
      'tagType': tagType,
      'allowSingleAndWebReusable': allowSingleAndWebReusable,
    };

    _syncSubscription = receivePort.listen((message) {
      if (generation != _syncGeneration) return;
      if (message is! Map) return;
      _syncGotIsolateMessage = true;
      final String status = message['status']?.toString() ?? '';
      if (status == 'completed' || status == 'error') {
        _syncWatchdog?.cancel();
      } else {
        _armSyncStallWatchdog(generation);
      }

      switch (status) {
        case 'init':
        case 'rfid':
        case 'downloading':
          _syncStatusText = _visibleSyncStatus(message['message']?.toString());
          notifyListeners();
          break;
        case 'syncing':
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastUiUpdateMs < 700) return;
          lastUiUpdateMs = now;

          final total = message['total'] as int? ?? 0;
          final processed = message['processed'] as int? ?? 0;
          _syncProgress = total > 0 ? processed / total : 0.0;
          _syncSyncedCount = message['synced'] ?? 0;
          _syncTotalCount = total;
          _syncStatusText = _visibleSyncStatus(message['message']?.toString());
          notifyListeners();
          break;
        case 'completed':
          _isLoading = false;
          _syncCompleted = true;
          _syncSyncedCount = message['synced'] ?? 0;
          _syncTotalCount = message['total'] ?? 0;
          _syncProgress = 1.0;
          _syncStatusText = 'Sync completed successfully';
          _skippedItemCodes = List<String>.from(message['skipped'] ?? []);
          notifyListeners();
          unawaited(_finishSyncAfterIsolate(success: true, generation: generation));
          break;
        case 'error':
          _isLoading = false;
          _errorMessage = _friendlySyncMessage(message['message']?.toString());
          _syncStatusText = 'Sync failed';
          notifyListeners();
          unawaited(_finishSyncAfterIsolate(success: false, generation: generation));
          break;
      }
    });

    exitPort.listen((_) {
      final exited = _syncIsolateExited;
      if (exited != null && !exited.isCompleted) exited.complete();
      unawaited(() async {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (generation != _syncGeneration || !_isLoading) return;
        await _retryOrFailStuckSync(generation);
      }());
    });

    try {
      // Let the sync isolate take exclusive SQLite access (faster bulk insert).
      // UI queries wait instead of opening a second connection and freezing.
      await _dbService.acquireStockSync().timeout(const Duration(seconds: 8));
      if (generation != _syncGeneration) return;
      await _dbService.resetConnection();
      if (generation != _syncGeneration) return;
      _syncIsolate = await Isolate.spawn(
        SyncIsolate.run,
        params,
        debugName: 'productSync',
        onExit: exitPort.sendPort,
      );
      if (_syncGotIsolateMessage) {
        _armSyncStallWatchdog(generation);
      } else {
        _armSyncWatchdog(generation);
      }
    } catch (e) {
      if (generation != _syncGeneration) return;
      _syncWatchdog?.cancel();
      _isLoading = false;
      _errorMessage = UserFacingError.fromMessage(
        'Failed to start sync: $e',
        fallback: 'Failed to start sync',
      );
      _syncStatusText = 'Sync failed';
      await _stopSyncIsolate(forceKill: true);
      _dbService.endStockSync();
      try {
        await _dbService.recoverAfterInterruptedSync();
      } catch (_) {}
      notifyListeners();
    }
  }

  String _visibleSyncStatus(String? message) {
    final text = (message ?? '').trim();
    if (text.isEmpty) return 'Syncing...';
    final lower = text.toLowerCase();
    if (lower.startsWith('processing ')) return text;
    if (_syncTotalCount > 0 &&
        (lower.contains('index') ||
            lower.contains('database') ||
            lower.contains('sqlite'))) {
      return 'Processing $_syncSyncedCount of $_syncTotalCount';
    }
    return 'Syncing...';
  }

  String _friendlySyncMessage(String? message) {
    final text = (message ?? '').toLowerCase();
    if (text.contains('database') ||
        text.contains('sqlite') ||
        text.contains('locked') ||
        text.contains('already-closed') ||
        text.contains('disk i/o')) {
      return 'Sync could not save stock. Please tap Sync Data again.';
    }
    return UserFacingError.fromMessage(
      message,
      fallback: 'Unknown error occurred during sync',
    );
  }

  Future<void> _finishSyncAfterIsolate({
    required bool success,
    required int generation,
  }) async {
    // Closing a 5 lakh exclusive connection can take longer than 8s.
    // Killing it after a completed save made the next open rebuild indexes
    // and look like sync never finished.
    await _waitForSyncIsolateExit(
      Duration(seconds: success ? 20 : 8),
    );
    if (generation != _syncGeneration) return;
    final stillRunning = _syncIsolate != null &&
        !(_syncIsolateExited?.isCompleted ?? true);
    await _stopSyncIsolate(forceKill: stillRunning);
    if (stillRunning && !success) {
      _dbService.endStockSync();
      try {
        await _dbService.recoverAfterInterruptedSync();
      } catch (_) {}
    }
    await _finishSyncConnection(success: success);
  }

  Future<void> _finishSyncConnection({required bool success}) async {
    _syncWatchdog?.cancel();
    try {
      await _dbService.resetConnection();
      if (success) _dbService.skipIndexRepairOnNextOpen();
      _dbService.endStockSync();
      await _dbService.database;
    } catch (e) {
      _dbService.endStockSync();
      if (!success) {
        _errorMessage ??= _friendlySyncMessage(e.toString());
      }
    }
    if (success) invalidateStockList();
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_stopSyncIsolate(forceKill: true));
    super.dispose();
  }

  // Load paginated list of products from SQLite with filtering
  Future<void> loadNextPage() async {
    if (_isListLoading || _hasReachedEnd) return;

    _isListLoading = true;
    notifyListeners();
    final generation = _listLoadGeneration;

    try {
      if (_offset == 0) {
        await _refreshFilteredTotalCount();
        if (generation != _listLoadGeneration) return;
      }

      final items = await _dbService.getMinimalItemsPagedFiltered(
        _pageSize,
        _offset,
        searchQuery: _searchQuery,
        sku: _selectedSku,
        category: _selectedCategory,
        productName: _selectedProduct,
        design: _selectedDesign,
        purity: _selectedPurity,
        useProductTitle: _prefService.showsProductTitleInsteadOfItemCode(),
      );
      if (generation != _listLoadGeneration) return;

      if (items.length < _pageSize) {
        _hasReachedEnd = true;
      }

      final uniqueItems = _uniqueProductsToAppend(items);
      _products.addAll(uniqueItems);
      _offset += items.length;
      // Begin image download/decode BEFORE UI rebuild so thumbs arrive with rows.
      ProductImage.warmUrls(uniqueItems.map((e) => e.imageUrl));
    } catch (e) {
      if (generation == _listLoadGeneration) {
        _errorMessage = UserFacingError.isNetwork(e)
            ? UserFacingError.noInternet
            : 'Failed to load products: ${UserFacingError.of(e)}';
      }
    } finally {
      if (generation == _listLoadGeneration) {
        _isListLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> _refreshFilteredTotalCount() async {
    try {
      _filteredTotalCount = await _dbService.getTotalItemCountFiltered(
        searchQuery: _searchQuery,
        sku: _selectedSku,
        category: _selectedCategory,
        productName: _selectedProduct,
        design: _selectedDesign,
        purity: _selectedPurity,
        useProductTitle: _prefService.showsProductTitleInsteadOfItemCode(),
      );
    } catch (_) {
      _filteredTotalCount = _products.length;
    }
  }

  // Clear list and restart pagination
  Future<void> refreshList() async {
    _listLoadGeneration++;
    _products.clear();
    _offset = 0;
    _hasReachedEnd = false;
    _isListLoading = false;
    _filteredTotalCount = 0;
    notifyListeners();
    await loadNextPage();
  }

  String _stableRowKey(BulkItem item) {
    if (item.id != null && item.id! > 0) return 'id:${item.id}';
    if (item.bulkItemId > 0) return 'bid:${item.bulkItemId}';
    return 'row:${item.itemCode}|${item.epc}|${item.rfid}|${item.tid}';
  }

  Iterable<String> _searchCollapseKeys(BulkItem item) sync* {
    if (item.bulkItemId > 0) yield 'bid:${item.bulkItemId}';
    final code = item.itemCode.trim().toUpperCase();
    if (code.isNotEmpty) yield 'code:$code';
    final rfid = item.rfid.trim().toUpperCase();
    if (rfid.isNotEmpty) yield 'rfid:$rfid';
    final epc = item.epc.trim().toUpperCase();
    if (epc.isNotEmpty) yield 'epc:$epc';
    final tid = item.tid.trim().toUpperCase();
    if (tid.isNotEmpty) yield 'tid:$tid';
  }

  List<BulkItem> _uniqueProductsToAppend(List<BulkItem> items) {
    if (items.isEmpty) return const [];
    final searching = _searchQuery.trim().isNotEmpty;
    final seen = <String>{};
    for (final existing in _products) {
      seen.add(_stableRowKey(existing));
      if (searching) seen.addAll(_searchCollapseKeys(existing));
    }
    final unique = <BulkItem>[];
    for (final item in items) {
      final rowKey = _stableRowKey(item);
      if (seen.contains(rowKey)) continue;
      if (searching && _searchCollapseKeys(item).any(seen.contains)) continue;
      seen.add(rowKey);
      if (searching) seen.addAll(_searchCollapseKeys(item));
      unique.add(item);
    }
    return unique;
  }

  // Fetch distinct options for filter dropdowns from SQLite database
  Future<void> loadFilterOptions() async {
    try {
      _skuOptions = await _dbService.getDistinctValues('sku');
      _categoryOptions = await _dbService.getDistinctValues('category');
      if (_prefService.showsProductTitleInsteadOfItemCode()) {
        _productOptions = await _dbService.getDistinctProductDisplayNames();
      } else {
        _productOptions = await _dbService.getDistinctValues('productName');
      }
      _designOptions = await _dbService.getDistinctValues('design');
      _purityOptions = await _dbService.getDistinctValues('purity');
      notifyListeners();
    } catch (e) {
      debugPrint('Error loading filter options: $e');
    }
  }

  // Get ALL matching items (no pagination) for PDF Export
  Future<List<BulkItem>> getFilteredProductsForExport() async {
    return await _dbService.getAllMinimalItemsFiltered(
      searchQuery: _searchQuery,
      sku: _selectedSku,
      category: _selectedCategory,
      productName: _selectedProduct,
      design: _selectedDesign,
      useProductTitle: _prefService.showsProductTitleInsteadOfItemCode(),
      purity: _selectedPurity,
    );
  }

  // Delete product: calls remote API and deletes locally on success
  Future<bool> deleteProductItem(int bulkItemId) async {
    final employee = _prefService.getEmployee();
    if (employee == null) {
      _errorMessage = 'Unable to load user. Please try again.';
      notifyListeners();
      return false;
    }

    _isListLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final success = await _apiService.deleteProduct(bulkItemId, employee.clientCode ?? '');
      if (success) {
        // Delete locally in SQLite
        await _dbService.deleteItemLocally(bulkItemId);
        
        // Remove from memory list and notify
        _products.removeWhere((item) => item.bulkItemId == bulkItemId);
        if (_filteredTotalCount > 0) _filteredTotalCount--;
        notifyListeners();
        return true;
      } else {
        _errorMessage = 'Delete failed on server.';
        notifyListeners();
        return false;
      }
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      notifyListeners();
      return false;
    } finally {
      _isListLoading = false;
      notifyListeners();
    }
  }

  // Update product: updates metadata, uploads image if selected, updates local database
  Future<bool> updateProductItem(BulkItem updatedItem, String? localImagePath) async {
    final employee = _prefService.getEmployee();
    if (employee == null) {
      _errorMessage = 'Unable to load user. Please try again.';
      notifyListeners();
      return false;
    }

    _isListLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      // 1. Upload new image if chosen
      if (localImagePath != null && localImagePath.isNotEmpty) {
        final remoteImagePath = await _apiService.uploadProductImage(
          employee.clientCode ?? '',
          updatedItem.itemCode,
          localImagePath,
        );
        if (remoteImagePath != null && remoteImagePath.isNotEmpty) {
          updatedItem.imageUrl = remoteImagePath;
        }
      }

      // 2. Call remote update API
      final editRequestMap = {
        'Id': updatedItem.bulkItemId,
        'ProductTitle': updatedItem.productName,
        'ClipWeight': '0.000',
        'ClipQuantity': '0',
        'ItemCode': updatedItem.itemCode,
        'HSNCode': '',
        'Description': '',
        'ProductCode': updatedItem.productCode,
        'MetalName': '',
        'CategoryId': updatedItem.categoryId,
        'ProductId': updatedItem.productId,
        'DesignId': updatedItem.designId,
        'PurityId': updatedItem.purityId,
        'Colour': '',
        'Size': '',
        'WeightCategory': null,
        'GrossWt': updatedItem.grossWeight,
        'NetWt': updatedItem.netWeight,
        'CollectionName': '',
        'OccassionName': '',
        'Gender': '',
        'MakingFixedAmt': updatedItem.fixMaking,
        'MakingPerGram': updatedItem.makingPerGram,
        'MakingFixedWastage': updatedItem.fixWastage,
        'MakingPercentage': updatedItem.makingPercent,
        'TotalStoneWeight': updatedItem.stoneWeight,
        'TotalStoneAmount': updatedItem.stoneAmount,
        'TotalStonePieces': '0',
        'TotalDiamondWeight': updatedItem.diamondWeight,
        'TotalDiamondPieces': '0',
        'TotalDiamondAmount': updatedItem.diamondAmount,
        'Featured': '',
        'Pieces': updatedItem.pcs.toString(),
        'HallmarkAmount': updatedItem.hallmarkAmount,
        'HUIDCode': '',
        'MRP': updatedItem.mrp.toString(),
        'VendorId': 1,
        'FirmName': '',
        'BoxId': updatedItem.boxId,
        'TIDNumber': updatedItem.epc,
        'RFIDCode': updatedItem.rfid,
        'FinePercent': '',
        'WastagePercent': '',
        'Images': updatedItem.imageUrl,
        'BlackBeads': '',
        'Height': '',
        'Width': '',
        'OrderedItemId': '',
        'OrderNo': '',
        'UrdNo': '',
        'UrdId': null,
        'CuttingGrossWt': '',
        'CuttingNetWt': '',
        'MetalRate': '',
        'LotNumber': '',
        'DeptId': 0,
        'PurchaseCost': '',
        'Margin': '',
        'BranchName': updatedItem.branchName,
        'BranchType': updatedItem.branchType,
        'BoxName': updatedItem.boxName,
        'EstimatedDays': '',
        'OfferPrice': '',
        'Rating': '',
        'Ranking': '',
        'CompanyId': 0,
        'BranchId': updatedItem.branchId,
        'EmployeeId': employee.employeeId,
        'Status': updatedItem.status,
        'ClientCode': employee.clientCode,
        'UpdatedFrom': null,
        'count': 0,
        'SalesmanId': null,
        'TotalCount': 0,
        'MetalId': 1,
        'WarehouseId': 0,
        'CreatedOn': DateTime.now().toIso8601String().split('T').first,
        'LastUpdated': DateTime.now().toIso8601String().split('T').first,
        'TaxId': 0,
        'TaxPercentage': '',
        'OtherWeight': '0.000',
        'PouchWeight': '',
        'CategoryName': updatedItem.category,
        'PurityName': updatedItem.purity,
        'TodaysRate': '',
        'ProductName': updatedItem.productName,
        'DesignName': updatedItem.design,
        'DiamondSize': '',
        'DiamondWeight': updatedItem.diamondWeight,
        'DiamondPurchaseRate': '',
        'DiamondSellRate': '',
        'DiamondClarity': '',
        'DiamondColour': '',
        'DiamondShape': '',
        'DiamondCut': '',
        'DiamondSettingType': '',
        'DiamondCertificate': '',
        'DiamondPieces': '0',
        'DiamondPurchaseAmount': updatedItem.diamondAmount,
        'DiamondSellAmount': updatedItem.diamondAmount,
        'DiamondDescription': '',
        'TagWeight': '',
        'FindingWeight': '',
        'LanyardWeight': '',
        'PacketId': 0,
        'PacketName': '',
        'CollectionId': 0,
        'CollectionNameSKU': updatedItem.sku,
        'PackingWeight': 0.0,
        'TotalWeight': updatedItem.totalGwt,
        'StoneColour': '',
        'StoneShape': '',
        'StoneSize': '',
        'StoneRatePerPiece': '',
        'StoneWeightType': '',
        'StoneCertificate': '',
        'StoneSettingType': '',
        'StoneCategory': '',
        'DiamondCategory': '',
        'FromDate': DateTime.now().toIso8601String().split('T').first,
        'ToDate': DateTime.now().toIso8601String().split('T').first,
        'DiamondSleveName': '',
        'DiamondSizeName': '',
        'DiamondRate': '',
        'DiamondAmount': updatedItem.diamondAmount,
        'DiamondBoxName': '',
        'DiamondPacketName': '',
        'HexCode': '',
        'DiamondDeduct': '',
        'SoldDate': DateTime.now().toIso8601String().split('T').first,
        'OldItemCode': false,
        'Stones': const [],
        'Diamonds': const [],
        'InvoiceDetails': const [],
        'Counter': '',
        'Branch': {
          'label': updatedItem.branchName,
          'value': updatedItem.branchId,
        },
        'StonePieces': '0',
        'Quantity': 1,
        'StoneWeight': updatedItem.stoneWeight,
        'epc': updatedItem.epc,
        'SKUId': 1,
        'UserId': employee.userId,
      };

      final apiSuccess = await _apiService.updateProduct(editRequestMap);
      if (apiSuccess) {
        // 3. Update locally in SQLite
        await _dbService.updateItemLocally(updatedItem);

        // 4. Update in memory and notify
        final idx = _products.indexWhere((item) => item.bulkItemId == updatedItem.bulkItemId);
        if (idx != -1) {
          _products[idx] = updatedItem;
        }
        notifyListeners();
        return true;
      } else {
        _errorMessage = 'Update failed on server.';
        notifyListeners();
        return false;
      }
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      notifyListeners();
      return false;
    } finally {
      _isListLoading = false;
      notifyListeners();
    }
  }

  // Get distinct counters from SQLite
  Future<List<String>> getCounters() async {
    try {
      return await _dbService.getDistinctValues('counterName');
    } catch (e) {
      debugPrint('Error getting counters: $e');
      return [];
    }
  }

  // Get distinct boxes from SQLite
  Future<List<String>> getBoxes() async {
    try {
      return await _dbService.getDistinctValues('boxName');
    } catch (e) {
      debugPrint('Error getting boxes: $e');
      return [];
    }
  }

  // Get distinct branches from SQLite
  Future<List<String>> getBranches() async {
    try {
      return await _dbService.getDistinctValues('branchName');
    } catch (e) {
      debugPrint('Error getting branches: $e');
      return [];
    }
  }

  // Get distinct exhibitions from SQLite
  Future<List<String>> getExhibitions() async {
    try {
      return await _dbService.getDistinctExhibitions();
    } catch (e) {
      debugPrint('Error getting exhibitions: $e');
      return [];
    }
  }

  // Get scoped verification items
  Future<List<BulkItem>> getItemsForVerification({
    required String filterType,
    required String filterValue,
  }) async {
    return _dbService.getItemsForVerification(
      filterType: filterType,
      filterValue: filterValue,
    );
  }

  Future<int> getScanDisplayItemCount({
    String? filterType,
    String? filterValue,
  }) {
    return _dbService.getScanDisplayItemCount(
      filterType: filterType,
      filterValue: filterValue,
    );
  }

  /// Paginated load for scan display — yields to UI between pages to avoid hangs.
  /// Catalogs above 8,000 rows use SQL groups on Inventory instead of this path.
  Future<List<BulkItem>> loadScanDisplayItems({
    String? filterType,
    String? filterValue,
    void Function(int loaded, int total)? onProgress,
  }) async {
    const pageSize = 800;
    // Small catalogues stay in memory. Larger stock is opened from SQLite.
    const maxItems = 8000;

    final total = await _dbService.getScanDisplayItemCount(
      filterType: filterType,
      filterValue: filterValue,
    );
    if (total == 0) {
      onProgress?.call(0, 0);
      return [];
    }

    final target = total > maxItems ? maxItems : total;
    final all = <BulkItem>[];
    int? afterBulkItemId;
    int? afterId;
    while (all.length < target) {
      final batch = await _dbService.getScanDisplayItemsPaged(
        pageSize,
        0,
        filterType: filterType,
        filterValue: filterValue,
        afterBulkItemId: afterBulkItemId,
        afterId: afterId,
      );
      if (batch.isEmpty) break;
      final room = target - all.length;
      if (batch.length > room) {
        all.addAll(batch.take(room));
      } else {
        all.addAll(batch);
      }
      final last = batch.last;
      afterBulkItemId = last.bulkItemId;
      afterId = last.id ?? 0;
      onProgress?.call(all.length, target);
      // Let the UI breathe — prevents ANR / "system hanging".
      await Future<void>.delayed(Duration.zero);
      if (batch.length < pageSize) break;
    }
    if (total > maxItems) {
      debugPrint(
        'ScanDisplay: capped load at $maxItems of $total items (device RAM safety)',
      );
    }
    return all;
  }

  // Save scan results locally
  Future<void> saveScanResults(List<BulkItem> items) async {
    try {
      await _dbService.saveScanResultsLocally(items);
    } catch (e) {
      debugPrint('Error saving scan results: $e');
    }
  }

  Future<void> saveScanStatusResults(List<Map<String, dynamic>> rows) async {
    try {
      await _dbService.saveScanStatusLocally(rows);
    } catch (e) {
      debugPrint('Error saving scan status: $e');
    }
  }

  Future<void> saveScanStatusIds({
    required List<int> matched,
    required List<int> unmatched,
  }) async {
    try {
      await _dbService.saveScanStatusIds(
        matched: matched,
        unmatched: unmatched,
      );
    } catch (e) {
      debugPrint('Error saving scan status: $e');
    }
  }

  /// Upload stock verification — Sparkle Scan Display path:
  /// stream JSON to a temp file + `AddStockVerificationWithBatchFile` (one call).
  /// This sends the FULL item list (not capped at 2000). Falls back to chunked
  /// session POSTs only if the file API fails.
  Future<bool> uploadVerification({
    required String clientCode,
    required List<Map<String, dynamic>> items,
    int? counterId,
    String? counterName,
    int? branchId,
    String? branchName,
    String? deviceCode,
  }) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      if (items.isEmpty) {
        throw Exception('Item list is empty');
      }

      debugPrint(
        'uploadVerification start items=${items.length} '
        'wholesale=${_prefService.isWholesaleLoginUser()}',
      );

      // Primary: one file upload with ALL items (matches Sparkle / dashboard totals).
      try {
        final jsonWatch = Stopwatch()..start();
        final file = await _writeStockVerificationJsonFile(clientCode, items);
        debugPrint(
          'SAVEPERF json ${jsonWatch.elapsedMilliseconds}ms '
          'items=${items.length} bytes=${await file.length()}',
        );
        try {
          final uploadWatch = Stopwatch()..start();
          var ok = false;
          final firstUpload = Stopwatch()..start();
          try {
            ok = await _apiService.uploadStockVerificationFile(
              clientCode,
              file.path,
              deviceCode: deviceCode,
              counterId: counterId,
              counterName: counterName,
              branchId: branchId,
              branchName: branchName,
            );
          } catch (_) {
            ok = false;
          }
          // A long failed upload already spent the wait. Retry only a quick miss
          // so Save does not sit through the same large file twice.
          if (!ok && firstUpload.elapsed < const Duration(seconds: 20)) {
            ok = await _apiService.uploadStockVerificationFile(
              clientCode,
              file.path,
              deviceCode: deviceCode,
              counterId: counterId,
              counterName: counterName,
              branchId: branchId,
              branchName: branchName,
            );
          }
          if (ok) {
            debugPrint(
              'uploadVerification file OK items=${items.length} '
              'upload=${uploadWatch.elapsedMilliseconds}ms',
            );
            return true;
          }
          // Large saves must stay on the file API. The 2k session fallback is
          // what stretches a 50k save into 2–3 minutes.
          if (items.length > 2000) {
            throw Exception('File upload failed');
          }
        } finally {
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
        }
      } catch (e) {
        debugPrint(
          'Stock verification file upload failed, falling back to batches: $e',
        );
        if (items.length > 2000) rethrow;
      }

      // Fallback: parallel 2k batches (AddStockVerificationBySession).
      // Note: some servers only keep the last session — file path is preferred.
      const int batchSize = 2000;
      const int parallel = 3;
      final batches = <List<Map<String, dynamic>>>[];
      for (var i = 0; i < items.length; i += batchSize) {
        final end =
            (i + batchSize < items.length) ? i + batchSize : items.length;
        batches.add(items.sublist(i, end));
      }
      for (var i = 0; i < batches.length; i += parallel) {
        final group = batches.sublist(
          i,
          (i + parallel < batches.length) ? i + parallel : batches.length,
        );
        final results = await Future.wait(
          group.map(
            (batch) => _apiService.uploadStockVerification(clientCode, batch),
          ),
        );
        if (results.any((ok) => !ok)) {
          throw Exception('One or more verification batches failed');
        }
      }
      debugPrint(
        'uploadVerification batches OK batches=${batches.length} items=${items.length}',
      );
      return true;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      notifyListeners();
      return false;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Upload a verification JSON file already written to disk.
  /// Same API as [uploadVerification], without holding the item list in RAM.
  Future<bool> uploadVerificationFile({
    required String clientCode,
    required String filePath,
    int? counterId,
    String? counterName,
    int? branchId,
    String? branchName,
    String? deviceCode,
  }) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();
    try {
      var ok = false;
      final firstUpload = Stopwatch()..start();
      try {
        ok = await _apiService.uploadStockVerificationFile(
          clientCode,
          filePath,
          deviceCode: deviceCode,
          counterId: counterId,
          counterName: counterName,
          branchId: branchId,
          branchName: branchName,
        );
      } catch (_) {
        ok = false;
      }
      if (!ok && firstUpload.elapsed < const Duration(seconds: 20)) {
        ok = await _apiService.uploadStockVerificationFile(
          clientCode,
          filePath,
          deviceCode: deviceCode,
          counterId: counterId,
          counterName: counterName,
          branchId: branchId,
          branchName: branchName,
        );
      }
      if (!ok) throw Exception('File upload failed');
      return true;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      notifyListeners();
      return false;
    } finally {
      _isLoading = false;
      notifyListeners();
      try {
        final file = File(filePath);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  /// Stream JSON to disk (avoids one huge String for 20k–5L items).
  Future<File> _writeStockVerificationJsonFile(
    String clientCode,
    List<Map<String, dynamic>> items,
  ) async {
    final dir = await getTemporaryDirectory();
    final file = File(
      p.join(
        dir.path,
        'stock_items_${DateTime.now().millisecondsSinceEpoch}.json',
      ),
    );
    // Write on this isolate. Copying 50k maps into compute() doubles RAM and
    // can kill the RFID handheld while Save is running.
    final sink = file.openWrite(encoding: utf8);
    try {
      sink.write('{"ClientCode":');
      sink.write(jsonEncode(clientCode));
      sink.write(',"Items":[');
      final buf = StringBuffer();
      for (var i = 0; i < items.length; i++) {
        if (i > 0) buf.write(',');
        _writeVerificationItem(buf, items[i]);
        if (i > 0 && i % 2500 == 0) {
          sink.write(buf.toString());
          buf.clear();
          await sink.flush();
          await Future<void>.delayed(Duration.zero);
        }
      }
      if (buf.isNotEmpty) sink.write(buf.toString());
      sink.write(']}');
    } finally {
      await sink.close();
    }
    return file;
  }
}

/// Writes verification JSON one row at a time so a 1 lakh save does not
/// keep a second full copy of the catalog in memory.
class StockVerificationJsonWriter {
  IOSink? _sink;
  File? _file;
  int _count = 0;
  final StringBuffer _buf = StringBuffer();

  int get count => _count;

  Future<void> open(String clientCode) async {
    final dir = await getTemporaryDirectory();
    _file = File(
      p.join(dir.path, 'stock_items_${DateTime.now().millisecondsSinceEpoch}.json'),
    );
    _sink = _file!.openWrite(encoding: utf8);
    _sink!.write('{"ClientCode":');
    _sink!.write(jsonEncode(clientCode));
    _sink!.write(',"Items":[');
  }

  Future<void> add(Map<String, dynamic> item) async {
    final sink = _sink;
    if (sink == null) return;
    if (_count > 0) _buf.write(',');
    _writeVerificationItem(_buf, item);
    _count++;
    if (_count % 2500 == 0) {
      sink.write(_buf.toString());
      _buf.clear();
      await sink.flush();
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<String?> close() async {
    final sink = _sink;
    final file = _file;
    if (sink == null || file == null) return null;
    if (_buf.isNotEmpty) sink.write(_buf.toString());
    sink.write(']}');
    await sink.close();
    _sink = null;
    return file.path;
  }
}

void _writeVerificationItem(StringBuffer out, Map<String, dynamic> item) {
  out.write('{"ItemCode":');
  out.write(jsonEncode('${item['ItemCode'] ?? ''}'));
  out.write(',"Status":');
  out.write(jsonEncode('${item['Status'] ?? 'unmatch'}'));
  out.write(',"GrossWeight":');
  out.write('${item['GrossWeight'] ?? 0}');
  out.write(',"NetWeight":');
  out.write('${item['NetWeight'] ?? 0}');
  out.write(',"Quantity":');
  out.write('${item['Quantity'] ?? 1}');
  out.write(',"CounterName":');
  out.write(jsonEncode('${item['CounterName'] ?? ''}'));
  out.write(',"CategoryName":');
  out.write(jsonEncode('${item['CategoryName'] ?? ''}'));
  out.write(',"ProductName":');
  out.write(jsonEncode('${item['ProductName'] ?? ''}'));
  out.write(',"DesignName":');
  out.write(jsonEncode('${item['DesignName'] ?? ''}'));
  out.write(',"PurityName":');
  out.write(jsonEncode('${item['PurityName'] ?? ''}'));
  out.write(',"CompanyName":');
  out.write(jsonEncode('${item['CompanyName'] ?? ''}'));
  out.write(',"BranchName":');
  out.write(jsonEncode('${item['BranchName'] ?? ''}'));
  out.write(',"CounterId":');
  out.write('${item['CounterId'] ?? 0}');
  out.write(',"CategoryId":');
  out.write('${item['CategoryId'] ?? 0}');
  out.write(',"ProductId":');
  out.write('${item['ProductId'] ?? 0}');
  out.write(',"DesignId":');
  out.write('${item['DesignId'] ?? 0}');
  out.write(',"PurityId":');
  out.write('${item['PurityId'] ?? 0}');
  out.write(',"CompanyId":');
  out.write('${item['CompanyId'] ?? 0}');
  out.write(',"BranchId":');
  out.write('${item['BranchId'] ?? 0}');
  out.write('}');
}

