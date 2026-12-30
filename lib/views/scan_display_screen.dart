import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:rfid_flutter/utils/app_fonts.dart';
import 'package:provider/provider.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../l10n/app_strings.dart';
import '../l10n/l10n_extension.dart';
import '../models/bulk_item.dart';
import '../viewmodels/product_view_model.dart';
import '../viewmodels/dashboard_view_model.dart';
import '../viewmodels/settings_view_model.dart';
import '../services/api_service.dart';
import '../services/db_service.dart';
import '../services/pref_service.dart';
import '../services/rfid_service.dart';
import '../services/email_service.dart';
import '../utils/client_item_display.dart';
import '../utils/product_image.dart';
import '../utils/scan_key.dart';
import '../utils/tray_scan_auto_stop.dart';
import '../utils/user_facing_error.dart';
import '../models/user_permission.dart';
import 'search_screen.dart';
import 'widgets/scan_bottom_bar.dart';
import 'widgets/scan_display_list_menu.dart';
import 'widgets/scan_branch_counter_dialog.dart';
import 'widgets/inventory_scan_report_pdf.dart';
import '../models/wholesale_master.dart';

String _normalizeInventoryScanKey(String raw) => normalizeScanKey(raw);

int _alphaCompare(String a, String b) =>
    a.toLowerCase().trim().compareTo(b.toLowerCase().trim());

/// Same as Sparkle `it.design ?: "Unknown"` so blank category/product/design
/// still group and stay visible in the Design list.
const String _kUnknownGroup = 'Unknown';

String _inventoryGroupLabel(String raw) {
  final t = raw.trim();
  return t.isEmpty ? _kUnknownGroup : t;
}

int _compareInventoryItems(ScannedBulkItem a, ScannedBulkItem b) {
  final byName = _alphaCompare(a.productName, b.productName);
  if (byName != 0) return byName;
  final byCode = _alphaCompare(a.itemCode, b.itemCode);
  if (byCode != 0) return byCode;
  return _alphaCompare(a.rfid, b.rfid);
}

class _GroupBucket {
  _GroupBucket(this.label);
  final String label;
  final List<ScannedBulkItem> items = [];
  int totalQty = 0;
  int matchedQty = 0;
  double totalWt = 0;
  double matchedWt = 0;

  int get qty => items.isNotEmpty ? items.length : totalQty;
}

/// In-memory Scan Display catalog, kept so a date filter can be cleared
/// without reloading or dropping an unsaved live scan.
class _ScanCatalogSnapshot {
  _ScanCatalogSnapshot({
    required this.items,
    required this.matchedKeys,
    required this.unlabelled,
    required this.selectedMenu,
    required this.currentLevel,
    required this.categories,
    required this.products,
    required this.designs,
    required this.category,
    required this.product,
    required this.design,
    required this.showResume,
  });

  final List<ScannedBulkItem> items;
  final Set<String> matchedKeys;
  final List<String> unlabelled;
  final String selectedMenu;
  final String currentLevel;
  final List<String> categories;
  final List<String> products;
  final List<String> designs;
  final String? category;
  final String? product;
  final String? design;
  final bool showResume;
}

class ScannedBulkItem {
  final BulkItem originalBulkItem;
  String currentScannedStatus; // 'Matched' or 'Unmatched'
  List<String>? _matchKeys;
  double? _parsedGrossWt;

  ScannedBulkItem(this.originalBulkItem, [this.currentScannedStatus = 'Unmatched']);

  String get category => originalBulkItem.category;
  String get productName => originalBulkItem.productName;
  String get design => originalBulkItem.design;
  String get epc => originalBulkItem.epc;
  String get rfid => originalBulkItem.rfid;
  String get itemCode => originalBulkItem.itemCode;
  String get productTitle => originalBulkItem.productTitle;
  String get grossWeight => originalBulkItem.grossWeight;
  String get netWeight => originalBulkItem.netWeight;
  String get counterName => originalBulkItem.counterName;
  String get boxName => originalBulkItem.boxName;
  String get branchName => originalBulkItem.branchName;
  String get branchType => originalBulkItem.branchType;
  String get purity => originalBulkItem.purity;
  int get counterId => originalBulkItem.counterId;
  int get boxId => originalBulkItem.boxId;
  int get categoryId => originalBulkItem.categoryId;
  int get productId => originalBulkItem.productId;
  int get designId => originalBulkItem.designId;
  int get branchId => originalBulkItem.branchId;

  List<String> get matchKeys => _matchKeys ??= _computeMatchKeys();
  double get parsedGrossWt =>
      _parsedGrossWt ??= double.tryParse(grossWeight) ?? 0.0;

  List<String> _computeMatchKeys() {
    final keys = <String>{};
    void addKey(String raw) {
      addScanKeyVariants(raw, (v) {
        keys.add(v);
        final hash = v.indexOf('#');
        if (hash > 0) keys.add(v.substring(0, hash));
      });
    }

    addKey(epc);
    addKey(rfid);
    addKey(originalBulkItem.tid);
    addKey(itemCode);
    return keys.toList(growable: false);
  }

  static ScannedBulkItem unlabelled(String epc) {
    return ScannedBulkItem(
      BulkItem(
        bulkItemId: 0,
        productName: 'Unlabelled Item',
        itemCode: '',
        rfid: epc,
        grossWeight: '0.000',
        stoneWeight: '0.000',
        diamondWeight: '0.000',
        netWeight: '0.000',
        category: 'Unlabelled',
        design: 'Unlabelled',
        purity: '',
        makingPerGram: '',
        makingPercent: '',
        fixMaking: '',
        fixWastage: '',
        stoneAmount: '',
        diamondAmount: '',
        sku: '',
        epc: epc,
        vendor: '',
        tid: '',
        box: '',
        designCode: '',
        productCode: '',
        imageUrl: '',
        totalQty: 1,
        pcs: 1,
        matchedPcs: 1,
        totalGwt: 0.0,
        matchGwt: 0.0,
        totalStoneWt: 0.0,
        matchStoneWt: 0.0,
        totalNetWt: 0.0,
        matchNetWt: 0.0,
        unmatchedQty: 0,
        matchedQty: 1,
        unmatchedGrossWt: 0.0,
        mrp: 0.0,
        counterName: '',
        counterId: 0,
        boxId: 0,
        boxName: '',
        branchId: 0,
        branchName: '',
        packetId: 0,
        packetName: '',
        scannedStatus: 'Matched',
        categoryId: 0,
        productId: 0,
        branchType: '',
        designId: 0,
        isScanned: 1,
        totalWt: 0.0,
        categoryWt: '',
        skuId: 0,
        purityId: 0,
        status: '',
      ),
      'Matched',
    );
  }
}

class _ItemSummaryAcc {
  _ItemSummaryAcc(this.counter, this.category, this.product);
  final String counter;
  final String category;
  final String product;
  int totalQty = 0;
  int matchQty = 0;
  double totalGwt = 0;
  double matchGwt = 0;
  double totalNwt = 0;
  double matchNwt = 0;
  double totalSwt = 0;
  double matchSwt = 0;
  double totalMrp = 0;
  double matchMrp = 0;
}

class ScanDisplayScreen extends StatefulWidget {
  const ScanDisplayScreen({super.key});

  @override
  State<ScanDisplayScreen> createState() => _ScanDisplayScreenState();
}

class _ScanDisplayScreenState extends State<ScanDisplayScreen> {
  String _filterType = '';
  String _filterValue = '';
  bool get _isMissingStocksMode => _filterType == 'Scan missing Stocks';
  bool get _isFullStockCatalog =>
      _filterType == 'Scan Display' || _isMissingStocksMode;
  bool get _isScanDisplayHome => _filterType == 'Scan Display';
  bool get _isScanCounter => _filterType == 'Counter';
  bool get _isScanBox => _filterType == 'Box';
  bool get _isScanBranch => _filterType == 'Branch';
  bool get _isExhibition => _filterType == 'Exhibition';
  bool get _showsStockTakingFilter {
    if (_isScanBranch || _isScanCounter || _isScanBox) return true;
    if (!_isScanDisplayHome) return false;
    final pref = context.read<PrefService>();
    if (pref.isWholesaleLoginUser()) return false;
    return _assignedPermissionBranchCount(pref) == 1;
  }
  DateTime? _stockTakingDate;
  int? _filterBranchId;
  int _stockTakingReq = 0;
  bool _dateListActive = false;
  bool _dateShowMatched = false;
  bool _dateShowUnmatched = false;
  List<ScannedBulkItem> _cachedDateMatched = const [];
  List<ScannedBulkItem> _cachedDateUnmatched = const [];
  final Set<String> _dateBaselineMatchedKeys = {};
  _ScanCatalogSnapshot? _catalogSnapshot;
  bool _isInit = false;
  bool _isLoadingItems = false;
  bool _isSaving = false;
  /// One frame after save, so the spinner can leave before the list rebuilds.
  bool _releaseSaveSpinner = false;
  bool _isPrinting = false;

  List<ScannedBulkItem> _scannedItems = [];

  /// 5 lakh stock stays in SQLite. Groups and scan lookups never load every row.
  static const int _sqlCatalogThreshold = 8000;
  static const int _sqlItemPageSize = 400;
  static const int _sqlItemMemoryCap = 4000;
  bool _sqlCatalog = false;
  int _catalogCount = 0;
  final Map<int, ScannedBulkItem> _sqlMatchedById = {};
  final Set<String> _sqlLookupQueued = {};
  final List<String> _sqlLookupQueue = [];
  bool _sqlLookupRunning = false;
  bool _sqlHasMoreItems = false;
  bool _sqlLoadingMoreItems = false;
  int? _sqlAfterBulkItemId;
  int? _sqlAfterId;
  int _sqlItemEpoch = 0;
  bool _restoreSqlAfterDate = false;

  bool _useProductTitle = false;

  String _shownProductName(ScannedBulkItem item) {
    return ClientItemDisplay.productNameValue(
      useProductTitle: _useProductTitle,
      productName: item.productName,
      productTitle: item.productTitle,
      designName: item.design,
      productId: item.productId,
      itemCode: item.itemCode,
    );
  }
  
  // Drill-down states
  String _currentLevel = 'Category'; // 'Category', 'Product', 'Design', 'DesignItems'
  String? _selectedCategory;
  String? _selectedProduct;
  String? _selectedDesign;
  final List<String> _selectedCategories = [];
  final List<String> _selectedProducts = [];
  final List<String> _selectedDesigns = [];

  // Selected tab menu
  String _selectedMenu = 'ALL'; // 'ALL', 'MATCHED', 'UNMATCHED', 'UNLABELLED'

  // RFID scan states
  final RfidService _rfidService = RfidService();
  StreamSubscription? _tagsSubscription;
  StreamSubscription? _triggerSubscription;
  bool _isScanning = false;
  /// Blocks re-entrant start while 10k EPC prep / hardware handoff is in flight.
  bool _scanStartInProgress = false;
  /// In-flight hardware stop. Next Scan waits for this, not for Reset UI work.
  Future<void>? _stopInFlight;
  /// Bumped when a new scan session claims the reader so a late Stop cannot turn it off.
  int _scanEpoch = 0;
  /// After user taps Stop with unmatched items left — bottom button shows Resume.
  bool _showResumeOnScanButton = false;
  int _selectedPower = 30; // Default power level
  /// Scope size / matched count for O(1) auto-stop on large catalogs.
  int _scanScopeItemCount = 0;
  int _scanMatchedItemCount = 0;
  RfidDeviceAssignment? _sessionLocation;
  bool _locationPromptOpen = false;

  // Drawer / overlay menu and unlabelled items
  bool _showMenu = false;
  final List<String> _unlabelledEpcs = [];
  final Set<String> _unlabelledEpcSet = {};
  final Map<String, ScannedBulkItem> _unlabelledItemCache = {};

  // Search filter
  bool _showSearchInput = false;
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  Timer? _screenScopeTimer;

  // Fast scan lookup — mirrors Kotlin filteredDbEpcSet + matchedEpcSet
  final Map<String, int> _epcToMasterIndex = {};
  final Set<String> _matchedEpcSet = {};
  /// Matches made on this Scan Display visit (Counter, Box, Branch, scan).
  /// Loaded or resumed results from earlier in the day stay out of this set.
  final Set<String> _sessionMatchedKeys = {};
  /// Copy of [_sessionMatchedKeys] taken when Unmatched Search opens.
  /// Reads after that stay out of the search save.
  final Set<String> _searchEntrySessionKeys = {};
  /// Unmatched Search is on top. Inventory must not match those reads.
  bool _unmatchedSearchActive = false;
  Set<String> _filteredDbEpcSet = {};
  bool _lookupMapsReady = false;
  /// First reports while maps are still building — replay so a tag is not
  /// lost until the reader speaks again (can be ~1 min on session inventory).
  final List<String> _pendingWarmTags = [];
  int _lastScanUiUpdateMs = 0;
  int _lastTriggerMs = 0;
  int _lastBeepMs = 0;
  int _scopeUnmatchedRemaining = 0;
  int _allUnmatchedCount = 0;
  bool _needsAutoStopCheck = false;
  Timer? _scanUiFlushTimer;
  final TrayInventoryScanSession _trayScanSession = TrayInventoryScanSession();

  List<ScannedBulkItem>? _cachedFilteredItems;
  List<_GroupBucket>? _cachedGroupedBuckets;
  int _cachedViewHash = 0;
  int _cachedStructureHash = 0;
  bool _displayCacheRefreshing = false;
  bool _displayCacheRefreshQueued = false;
  int _displayCacheEpoch = 0;

  bool get _largeCatalog => _sqlCatalog || _scannedItems.length > 4000;
  bool get _hasCatalog => _sqlCatalog ? _catalogCount > 0 : _scannedItems.isNotEmpty;
  String? get _sqlFilterType => _isFullStockCatalog ? null : _filterType;
  String? get _sqlFilterValue => _isFullStockCatalog ? null : _filterValue;
  bool get _sqlItemRows =>
      _currentLevel == 'DesignItems' || _selectedMenu == 'UNLABELLED';

  bool get _hasNavFilters =>
      _searchQuery.isNotEmpty ||
      _selectedCategories.isNotEmpty ||
      _selectedProducts.isNotEmpty ||
      _selectedDesigns.isNotEmpty;
  int _cachedMatchedCount = 0;
  int _cachedTotalCount = 0;
  double _cachedTotalGrossWt = 0;
  double _cachedTotalMatchedWt = 0;
  int _visibleTotalCount = 0;
  int _visibleMatchedCount = 0;
  double _visibleGrossWt = 0;
  double _visibleMatchedWt = 0;

  int _matchedCount = 0;
  double _totalGrossWt = 0.0;
  double _totalMatchedWt = 0.0;
  int _lastListRefreshMs = 0;

  @override
  void initState() {
    super.initState();
    _selectedPower = context.read<PrefService>().inventoryPower.clamp(1, 30);
    _useProductTitle =
        context.read<PrefService>().showsProductTitleInsteadOfItemCode();
    _rfidService.clearSearchTags();
    _tagsSubscription = _rfidService.tagsStream.listen(_onTagScanned);
    // Subscribe to physical trigger key presses
    _triggerSubscription = _rfidService.triggerStream.listen((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      _toggleScanning();
    });
    _bindUnmatchedSearchActions();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_isInit) {
      final args = ModalRoute.of(context)?.settings.arguments as Map<String, dynamic>?;
      if (args != null) {
        _filterType = args['filterType'] as String? ?? '';
        _filterValue = args['filterValue'] as String? ?? '';
        if (_isMissingStocksMode) {
          _selectedMenu = 'UNMATCHED';
        }
      }
      _isInit = true;
      _isLoadingItems = true;
      // Paint full screen shell first, then load data (matches Jetpack).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadItems();
      });
    }
  }

  @override
  void dispose() {
    UnmatchedSearchCatalog.instance.clearActions();
    _tagsSubscription?.cancel();
    _triggerSubscription?.cancel();
    _scanUiFlushTimer?.cancel();
    _screenScopeTimer?.cancel();
    _rfidService.stopScanning();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadItems() async {
    setState(() => _isLoadingItems = true);

    final viewModel = Provider.of<ProductViewModel>(context, listen: false);
    final String? filterType =
        _isFullStockCatalog ? null : _filterType;
    final String? filterValue =
        _isFullStockCatalog ? null : _filterValue;

    try {
    final total = await viewModel.getScanDisplayItemCount(
      filterType: filterType,
      filterValue: filterValue,
    );
    if (!mounted) return;
    if (total > _sqlCatalogThreshold) {
      await _loadSqlCatalog(total);
      return;
    }

    final list = await viewModel.loadScanDisplayItems(
      filterType: filterType,
      filterValue: filterValue,
      onProgress: (loaded, total) {
        // Keep splash/spinner responsive while large catalogs load.
        if (!mounted || total <= 0) return;
        if (loaded == total || loaded % 4000 == 0) {
          // Avoid setState every page — only tick occasionally.
        }
      },
    );

    if (!mounted) return;

    // Build scanned wrappers in chunks so we don't freeze on huge lists.
    final scanned = <ScannedBulkItem>[];
    const chunk = 1200;
    for (var i = 0; i < list.length; i += chunk) {
      final end = (i + chunk < list.length) ? i + chunk : list.length;
      for (var j = i; j < end; j++) {
        scanned.add(ScannedBulkItem(list[j], 'Unmatched'));
      }
      await Future<void>.delayed(Duration.zero);
      if (!mounted) return;
    }

    // Group 1 lakh rows off the first paint so Scan Display does not freeze.
    final canUseCategoryCache =
        _selectedMenu == 'ALL' && _currentLevel == 'Category' && !_dateListActive;
    final grouped = canUseCategoryCache
        ? await _buildGroupedBucketsChunked(scanned)
        : null;
    if (!mounted) return;

    setState(() {
      _sqlCatalog = false;
      _catalogCount = scanned.length;
      _sqlMatchedById.clear();
      _matchedEpcSet.clear();
      _unlabelledEpcs.clear();
      _unlabelledEpcSet.clear();
      _unlabelledItemCache.clear();
      _epcToMasterIndex.clear();
      _filteredDbEpcSet = {};
      _pendingWarmTags.clear();
      _scannedItems = scanned;
      _isLoadingItems = grouped == null;
      _lookupMapsReady = false;
      _allUnmatchedCount = scanned.length;
      if (grouped == null) {
        _matchedCount = 0;
        _totalMatchedWt = 0;
        _recalculateScopeCounts();
      } else {
        var totalWt = 0.0;
        for (final bucket in grouped) {
          totalWt += bucket.totalWt;
        }
        _matchedCount = 0;
        _totalGrossWt = totalWt;
        _totalMatchedWt = 0;
        _cachedTotalCount = scanned.length;
        _scopeUnmatchedRemaining = scanned.length;
      }
      if (grouped != null) {
        _cachedFilteredItems = scanned;
        _cachedGroupedBuckets = grouped;
        _cachedDateMatched = const [];
        _cachedDateUnmatched = const [];
        _cachedViewHash = _viewStateHash();
        _cachedStructureHash = _structureHash();
        final visible = _totalsForVisibleRows(scanned, grouped);
        _visibleTotalCount = visible.total;
        _visibleMatchedCount = visible.matched;
        _visibleGrossWt = visible.gross;
        _visibleMatchedWt = visible.matchedWt;
        _cachedMatchedCount = _matchedCount;
        _cachedTotalGrossWt = _totalGrossWt;
        _cachedTotalMatchedWt = _totalMatchedWt;
      }
    });
    if (grouped == null) {
      await _rebuildDisplayCacheChunked();
      if (!mounted) return;
      setState(() => _isLoadingItems = false);
    }
    } catch (e) {
      debugPrint('Scan Display load failed: $e');
      if (!mounted) return;
      setState(() => _isLoadingItems = false);
      return;
    }

    scheduleMicrotask(() async {
      if (!mounted) return;
      await _buildLookupMapsChunked();
      if (!mounted) return;
      await _setFilteredItemsForScanChunked();
      if (!mounted) return;
      _replayPendingWarmTags();
      // Warm UART while user reviews the list — first Scan tap starts faster.
      unawaited(_rfidService.prepareForScan());
    });
  }

  Future<void> _loadSqlCatalog(int total) async {
    _catalogCount = total;
    _scannedItems = [];
    _sqlMatchedById.clear();
    _matchedEpcSet.clear();
    _unlabelledEpcs.clear();
    _unlabelledEpcSet.clear();
    _unlabelledItemCache.clear();
    _epcToMasterIndex.clear();
    _filteredDbEpcSet = {};
    _pendingWarmTags.clear();
    _lookupMapsReady = true;
    _sqlLookupQueue.clear();
    _sqlLookupQueued.clear();
    await _rebuildSqlDisplayCache();
    if (!mounted) return;
    setState(() {
      _sqlCatalog = true;
      _isLoadingItems = false;
      _allUnmatchedCount = total - _sqlMatchedById.length;
      _scopeUnmatchedRemaining = _allUnmatchedCount;
    });
    unawaited(_rfidService.prepareForScan());
  }

  DbService get _db => context.read<DbService>();

  Future<void> _rebuildSqlDisplayCache() async {
    final epoch = ++_displayCacheEpoch;
    if (_selectedMenu == 'UNLABELLED') {
      final items = _getFilteredScopeItems();
      if (!mounted || epoch != _displayCacheEpoch) return;
      _cachedFilteredItems = items;
      _cachedGroupedBuckets = const [];
      _applySqlVisibleTotals(items, const []);
      return;
    }

    if (_sqlItemRows || _dateListActive) {
      final items = await _loadSqlItemRows(reset: true);
      if (!mounted || epoch != _displayCacheEpoch) return;
      _cachedFilteredItems = items;
      _cachedGroupedBuckets = const [];
      _applySqlVisibleTotals(items, const []);
      await _refreshSqlScopeCounts();
      return;
    }

    final groups = await _db.getScanDisplayGroups(
      level: _currentLevel,
      filterType: _sqlFilterType,
      filterValue: _sqlFilterValue,
      categories: List<String>.from(_selectedCategories),
      products: List<String>.from(_selectedProducts),
      designs: List<String>.from(_selectedDesigns),
      searchQuery: _searchQuery,
      useProductTitleNames: _useProductTitle,
    );
    if (!mounted || epoch != _displayCacheEpoch) return;

    final buckets = <_GroupBucket>[];
    for (final group in groups) {
      final bucket = _GroupBucket(group.label)
        ..totalQty = group.totalQty
        ..totalWt = group.totalWt;
      buckets.add(bucket);
    }
    _applySqlMatchedCountsToBuckets(buckets);
    if (_isMissingStocksMode) {
      for (final bucket in buckets) {
        final unmatchedQty = (bucket.totalQty - bucket.matchedQty).clamp(0, bucket.totalQty).toInt();
        final unmatchedWt = (bucket.totalWt - bucket.matchedWt);
        bucket.totalQty = unmatchedQty;
        bucket.totalWt = unmatchedWt < 0 ? 0 : unmatchedWt;
      }
      buckets.removeWhere((bucket) => bucket.totalQty <= 0);
    }
    buckets.sort((a, b) => _alphaCompare(a.label, b.label));
    _cachedFilteredItems = const [];
    _cachedGroupedBuckets = buckets;
    _cachedDateMatched = const [];
    _cachedDateUnmatched = const [];
    _applySqlVisibleTotals(const [], buckets);
    await _refreshSqlScopeCounts();
    _cachedViewHash = _viewStateHash();
    _cachedStructureHash = _structureHash();
    _cachedMatchedCount = _matchedCount;
    _cachedTotalGrossWt = _totalGrossWt;
    _cachedTotalMatchedWt = _totalMatchedWt;
  }

  void _applySqlMatchedCountsToBuckets(List<_GroupBucket> buckets) {
    if (_sqlMatchedById.isEmpty) return;
    final byLabel = {for (final bucket in buckets) bucket.label: bucket};
    for (final item in _sqlMatchedById.values) {
      if (!_sqlItemInNavScope(item)) continue;
      final label = _currentLevel == 'Product'
          ? _inventoryGroupLabel(_shownProductName(item))
          : (_currentLevel == 'Design'
              ? _inventoryGroupLabel(item.design)
              : _inventoryGroupLabel(item.category));
      final bucket = byLabel[label];
      if (bucket == null) continue;
      bucket.matchedQty++;
      bucket.matchedWt += item.parsedGrossWt;
    }
  }

  void _applySqlVisibleTotals(
    List<ScannedBulkItem> items,
    List<_GroupBucket> buckets,
  ) {
    final visible = _totalsForVisibleRows(items, buckets);
    _visibleTotalCount = visible.total;
    _visibleMatchedCount = visible.matched;
    _visibleGrossWt = visible.gross;
    _visibleMatchedWt = visible.matchedWt;
  }

  Future<void> _refreshSqlScopeCounts() async {
    final total = await _db.getScanDisplayScopedCount(
      filterType: _sqlFilterType,
      filterValue: _sqlFilterValue,
      categories: List<String>.from(_selectedCategories),
      products: List<String>.from(_selectedProducts),
      designs: List<String>.from(_selectedDesigns),
      searchQuery: _searchQuery,
      useProductTitleNames: _useProductTitle,
    );
    final gross = await _db.getScanDisplayScopedWeight(
      filterType: _sqlFilterType,
      filterValue: _sqlFilterValue,
      categories: List<String>.from(_selectedCategories),
      products: List<String>.from(_selectedProducts),
      designs: List<String>.from(_selectedDesigns),
      searchQuery: _searchQuery,
      useProductTitleNames: _useProductTitle,
    );
    if (!mounted) return;
    var matched = 0;
    var matchedWt = 0.0;
    for (final item in _sqlMatchedById.values) {
      if (!_sqlItemInNavScope(item)) continue;
      matched++;
      matchedWt += item.parsedGrossWt;
    }
    _cachedTotalCount = total;
    _matchedCount = matched;
    _totalGrossWt = gross;
    _totalMatchedWt = matchedWt;
    _allUnmatchedCount = (_catalogCount - _sqlMatchedById.length).clamp(0, _catalogCount).toInt();
    if (_selectedMenu != 'UNLABELLED') {
      _scopeUnmatchedRemaining = (total - matched).clamp(0, total).toInt();
    }
  }

  bool _sqlItemInNavScope(ScannedBulkItem item) {
    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      final hit = _shownProductName(item).toLowerCase().contains(q) ||
          item.productName.toLowerCase().contains(q) ||
          item.productTitle.toLowerCase().contains(q) ||
          item.itemCode.toLowerCase().contains(q) ||
          item.epc.toLowerCase().contains(q) ||
          item.rfid.toLowerCase().contains(q) ||
          item.design.toLowerCase().contains(q);
      if (!hit) return false;
    }
    if (_selectedCategories.isNotEmpty &&
        !_selectedCategories.contains(_inventoryGroupLabel(item.category))) {
      return false;
    }
    if (_selectedProducts.isNotEmpty &&
        !_selectedProducts.contains(_inventoryGroupLabel(_shownProductName(item)))) {
      return false;
    }
    if (_selectedDesigns.isNotEmpty &&
        !_selectedDesigns.contains(_inventoryGroupLabel(item.design))) {
      return false;
    }
    return true;
  }

  Future<List<ScannedBulkItem>> _loadSqlItemRows({required bool reset}) async {
    if (reset) {
      _sqlItemEpoch++;
      _sqlAfterBulkItemId = null;
      _sqlAfterId = null;
      _sqlHasMoreItems = false;
    }
    final epoch = _sqlItemEpoch;
    final previouslyScannedOnly = false;
    final out = reset ? <ScannedBulkItem>[] : List<ScannedBulkItem>.from(_cachedFilteredItems ?? const []);

    if (_selectedMenu == 'MATCHED') {
      for (final item in _sqlMatchedById.values) {
        if (!_sqlItemInNavScope(item)) continue;
        item.currentScannedStatus = 'Matched';
        out.add(item);
      }
      out.sort(_compareInventoryItems);
      _sqlHasMoreItems = false;
      return out;
    }

    while (out.length < _sqlItemMemoryCap) {
      final page = await _db.getScanDisplayScopedItemsPaged(
        limit: _sqlItemPageSize,
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        categories: List<String>.from(_selectedCategories),
        products: List<String>.from(_selectedProducts),
        designs: List<String>.from(_selectedDesigns),
        searchQuery: _searchQuery,
        useProductTitleNames: _useProductTitle,
        previouslyScannedOnly: previouslyScannedOnly,
        afterBulkItemId: _sqlAfterBulkItemId,
        afterId: _sqlAfterId,
      );
      if (!mounted || epoch != _sqlItemEpoch) return out;
      if (page.isEmpty) {
        _sqlHasMoreItems = false;
        break;
      }
      for (final bulk in page) {
        final wrapped = _sqlWrapItem(bulk);
        if (_selectedMenu == 'UNMATCHED' &&
            wrapped.currentScannedStatus != 'Unmatched') {
          continue;
        }
        out.add(wrapped);
      }
      final last = page.last;
      _sqlAfterBulkItemId = last.bulkItemId;
      _sqlAfterId = last.id ?? 0;
      _sqlHasMoreItems = page.length >= _sqlItemPageSize;
      if (!_sqlHasMoreItems) break;
      await Future<void>.delayed(Duration.zero);
    }
    if (out.length < _sqlItemMemoryCap) _sqlHasMoreItems = false;
    return out;
  }

  ScannedBulkItem _sqlWrapItem(BulkItem bulk) {
    final id = bulk.bulkItemId;
    final existing = id > 0 ? _sqlMatchedById[id] : null;
    if (existing != null) {
      existing.currentScannedStatus = 'Matched';
      return existing;
    }
    final item = ScannedBulkItem(bulk, 'Unmatched');
    item.currentScannedStatus = _statusForItem(item);
    if (item.currentScannedStatus == 'Matched' && id > 0) {
      _sqlMatchedById[id] = item;
    }
    return item;
  }

  Future<void> _loadMoreSqlItems() async {
    if (!_sqlCatalog || !_sqlHasMoreItems || _sqlLoadingMoreItems) return;
    if (!_sqlItemRows) return;
    _sqlLoadingMoreItems = true;
    try {
      final items = await _loadSqlItemRows(reset: false);
      if (!mounted) return;
      setState(() {
        _cachedFilteredItems = items;
        _applySqlVisibleTotals(items, const []);
      });
    } finally {
      _sqlLoadingMoreItems = false;
    }
  }

  Future<BulkItem?> _findSqlItemByScanKey(String raw) async {
    final keys = <String>[];
    addScanKeyVariants(raw, keys.add);
    final db = _db;
    for (final key in keys) {
      final found = await db.findBulkItemByScanKey(key);
      if (found != null) return found;
    }
    return db.findBulkItemByScanKey(raw);
  }

  void _enqueueSqlLookup(String tag) {
    if (!_sqlLookupQueued.add(tag)) return;
    _sqlLookupQueue.add(tag);
    unawaited(_drainSqlLookups());
  }

  Future<void> _drainSqlLookups() async {
    if (_sqlLookupRunning) return;
    _sqlLookupRunning = true;
    try {
      while (_sqlLookupQueue.isNotEmpty && mounted) {
        final tag = _sqlLookupQueue.removeAt(0);
        _sqlLookupQueued.remove(tag);
        await _resolveSqlTag(tag);
      }
    } finally {
      _sqlLookupRunning = false;
    }
  }

  Future<void> _resolveSqlTag(String scannedEpc) async {
    if (!_isScanning || !mounted) return;
    if (_matchedEpcSet.contains(scannedEpc)) return;
    final stripped = stripScanKey00(scannedEpc);
    if (stripped.isNotEmpty && _matchedEpcSet.contains(stripped)) return;

    final bulk = await _findSqlItemByScanKey(scannedEpc);
    if (!mounted || !_isScanning) return;
    if (bulk == null) {
      if (_unlabelledEpcSet.length >= 20000) return;
      if (_unlabelledEpcSet.add(scannedEpc)) {
        _unlabelledEpcs.add(scannedEpc);
        _scheduleScanUiUpdate();
      }
      return;
    }

    final item = _sqlWrapItem(bulk);
    if (_selectedMenu != 'UNLABELLED' && !_sqlItemInNavScope(item)) {
      return;
    }
    if (_rfidService.trayReaderActive) {
      _trayScanSession.recordInScope(scannedEpc, {scannedEpc});
    }
    if (item.originalBulkItem.bulkItemId > 0) {
      _sqlMatchedById[item.originalBulkItem.bulkItemId] = item;
    }
    _registerMatchForItem(item, scannedEpc);
    final cached = _cachedFilteredItems;
    if (cached != null) {
      for (final row in cached) {
        if (row.originalBulkItem.bulkItemId == item.originalBulkItem.bulkItemId) {
          row.currentScannedStatus = 'Matched';
          break;
        }
      }
    }
    _scheduleScanUiUpdate();
  }

  Future<void> _forEachSqlScopedItem(
    Future<void> Function(ScannedBulkItem item) onItem, {
    int pageSize = 800,
    int yieldEvery = 800,
  }) async {
    int? afterBulkItemId;
    int? afterId;
    var n = 0;
    while (true) {
      final page = await _db.getScanDisplayScopedItemsPaged(
        limit: pageSize,
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        categories: List<String>.from(_selectedCategories),
        products: List<String>.from(_selectedProducts),
        designs: List<String>.from(_selectedDesigns),
        searchQuery: _searchQuery,
        useProductTitleNames: _useProductTitle,
        afterBulkItemId: afterBulkItemId,
        afterId: afterId,
      );
      if (page.isEmpty) break;
      for (final bulk in page) {
        await onItem(_sqlWrapItem(bulk));
        n++;
        if (n % yieldEvery == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted) return;
        }
      }
      final last = page.last;
      afterBulkItemId = last.bulkItemId;
      afterId = last.id ?? 0;
      if (page.length < pageSize) break;
    }
  }

  List<String> _matchKeysForItem(ScannedBulkItem item) => item.matchKeys;

  String _statusForItem(ScannedBulkItem item) {
    for (final key in _matchKeysForItem(item)) {
      if (_matchedEpcSet.contains(key)) return 'Matched';
    }
    return 'Unmatched';
  }

  void _registerMatchForItem(ScannedBulkItem item, String scannedTag) {
    final wasMatched = item.currentScannedStatus == 'Matched';
    _matchedEpcSet.add(_normalizeInventoryScanKey(scannedTag));
    final stripped = stripScanKey00(_normalizeInventoryScanKey(scannedTag));
    if (stripped.isNotEmpty) _matchedEpcSet.add(stripped);
    for (final key in item.matchKeys) {
      _matchedEpcSet.add(key);
      _sessionMatchedKeys.add(key);
    }
    if (!wasMatched) {
      item.currentScannedStatus = 'Matched';
      _matchedCount++;
      _totalMatchedWt += item.parsedGrossWt;
      _noteLiveMatch(item);
      if (_scopeUnmatchedRemaining > 0) _scopeUnmatchedRemaining--;
      if (_allUnmatchedCount > 0) _allUnmatchedCount--;
      _needsAutoStopCheck = true;
      // RFID handheld: cut loop sound the instant the last visible/filtered scope item matches.
      // One catalog walk only when the running count says nothing is left.
      // Walking every item on each tag stops the UART session.
      if (_isUartRfidHandheld &&
          _scopeUnmatchedRemaining <= 0 &&
          _allCatalogItemsMatched()) {
        _silenceScanAudio();
        _checkAutoStopScan();
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastBeepMs >= 40) {
        _lastBeepMs = now;
        unawaited(_rfidService.playBeep());
      }
    }
  }

  void _syncItemStatusesFromMatchedSet() {
    for (final item in _scannedItems) {
      item.currentScannedStatus = _statusForItem(item);
    }
  }

  Future<void> _syncItemStatusesFromMatchedSetChunked() async {
    for (var i = 0; i < _scannedItems.length; i++) {
      _scannedItems[i].currentScannedStatus = _statusForItem(_scannedItems[i]);
      if (i > 0 && i % 2000 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return;
      }
    }
  }

  void _buildLookupMaps() {
    _epcToMasterIndex.clear();
    for (int i = 0; i < _scannedItems.length; i++) {
      for (final key in _matchKeysForItem(_scannedItems[i])) {
        _epcToMasterIndex[key] = i;
      }
    }
    _lookupMapsReady = true;
  }

  Future<void> _buildLookupMapsChunked() async {
    _epcToMasterIndex.clear();
    const chunk = 400;
    for (int i = 0; i < _scannedItems.length; i++) {
      for (final key in _matchKeysForItem(_scannedItems[i])) {
        _epcToMasterIndex[key] = i;
      }
      if (i > 0 && i % chunk == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
    _lookupMapsReady = true;
    _replayPendingWarmTags();
  }

  void _replayPendingWarmTags() {
    if (_pendingWarmTags.isEmpty) return;
    if (!_isScanning) {
      _pendingWarmTags.clear();
      return;
    }
    final pending = List<String>.from(_pendingWarmTags);
    _pendingWarmTags.clear();
    for (final tag in pending) {
      _onTagScanned(tag);
    }
  }

  /// Same as Kotlin setFilteredItems(displayItems) — scope tag keys for matching.
  void _setFilteredItemsForScan([List<ScannedBulkItem>? scopeItems]) {
    _filteredDbEpcSet = {};
    final scope = scopeItems ?? _getDisplayScopeItems();
    for (final item in scope) {
      for (final key in _matchKeysForItem(item)) {
        _filteredDbEpcSet.add(key);
      }
    }
  }

  Future<void> _setFilteredItemsForScanChunked([List<ScannedBulkItem>? scopeItems]) async {
    // Build into a new set, then swap — never clear the live set first
    // (that raced with scan start and briefly emptied match keys).
    final next = <String>{};
    final scope = scopeItems ?? _getDisplayScopeItems();
    const chunk = 400;
    for (var i = 0; i < scope.length; i++) {
      for (final key in _matchKeysForItem(scope[i])) {
        next.add(key);
      }
      if (i > 0 && i % chunk == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
    _filteredDbEpcSet = next;
    _replayPendingWarmTags();
  }

  /// Reader scope follows the open Category / Product / Design / search list.
  void _applyCurrentScreenScanScope() {
    _screenScopeTimer?.cancel();
    if (_selectedMenu == 'UNLABELLED') {
      _filteredDbEpcSet = {};
      return;
    }
    if (_sqlCatalog) {
      _filteredDbEpcSet = {};
      if (_largeCatalog) {
        _scheduleLargeDisplayRefresh();
      }
      return;
    }
    final scope = _getDisplayScopeItems();
    if (scope.length <= 2500) {
      _setFilteredItemsForScan(scope);
      return;
    }
    unawaited(_setFilteredItemsForScanChunked(scope));
  }

  void _scheduleCurrentScreenScanScope() {
    _screenScopeTimer?.cancel();
    _screenScopeTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      _applyCurrentScreenScanScope();
    });
  }

  int _structureHash() {
    return Object.hash(
      _currentLevel,
      _selectedMenu,
      _searchQuery,
      _selectedCategory,
      _selectedProduct,
      _selectedDesign,
      _selectedCategories.length,
      _selectedProducts.length,
      _selectedDesigns.length,
      _stockTakingDate?.millisecondsSinceEpoch ?? 0,
      _dateShowMatched,
      _dateShowUnmatched,
    );
  }

  int _viewStateHash() {
    return Object.hash(
      _structureHash(),
      _matchedEpcSet.length,
      _sqlCatalog ? _catalogCount : _scannedItems.length,
      _sqlMatchedById.length,
    );
  }

  void _recountScopeUnmatched() {
    if (_sqlCatalog) {
      _scopeUnmatchedRemaining = (_cachedTotalCount - _matchedCount).clamp(0, _cachedTotalCount).toInt();
      return;
    }
    if (_largeCatalog && !_hasNavFilters && _selectedMenu != 'UNLABELLED') {
      _scopeUnmatchedRemaining = _allUnmatchedCount;
      return;
    }
    final scope = _getDisplayScopeItems();
    var n = 0;
    for (final item in scope) {
      if (item.currentScannedStatus != 'Matched') n++;
    }
    _scopeUnmatchedRemaining = n;
  }

  void _recalculateScopeCounts() {
    // Unfiltered ALL already keeps running totals. Walking 1 lakh rows here
    // is what made Stop / Save / rebuild show "isn't responding".
    if (_sqlCatalog) {
      unawaited(_refreshSqlScopeCounts());
      return;
    }
    if (_largeCatalog &&
        !_hasNavFilters &&
        _selectedMenu == 'ALL' &&
        !_dateListActive) {
      _cachedTotalCount = _scannedItems.length;
      _scopeUnmatchedRemaining = _allUnmatchedCount;
      return;
    }
    if (_largeCatalog) {
      unawaited(_recalculateScopeCountsChunked());
      return;
    }
    final scope = _selectedMenu == 'UNLABELLED' ? _getFilteredScopeItems() : _getNavScopeItems();

    int matched = 0;
    double totalWt = 0.0;
    double matchedWt = 0.0;

    for (final item in scope) {
      final gw = item.parsedGrossWt;
      totalWt += gw;
      if (item.currentScannedStatus == 'Matched') {
        matched++;
        matchedWt += gw;
      }
    }

    _matchedCount = matched;
    _totalGrossWt = totalWt;
    _totalMatchedWt = matchedWt;
    _cachedTotalCount = scope.length;
    if (_selectedMenu != 'UNLABELLED') {
      _scopeUnmatchedRemaining = scope.length - matched;
    }
  }

  void _refreshDisplayCache({bool forceListRefresh = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = now - _lastListRefreshMs;
    final n = _scannedItems.length;
    final detailTab = _selectedMenu == 'UNMATCHED' ||
        _selectedMenu == 'MATCHED' ||
        _selectedMenu == 'UNLABELLED' ||
        _currentLevel == 'DesignItems';
    final listInterval = !_isScanning
        ? 0
        : (detailTab ? (n > 20000 ? 450 : 350) : (n > 20000 ? 1200 : 1000));
    final needListRefresh = forceListRefresh ||
        !_isScanning ||
        elapsed >= listInterval ||
        _cachedFilteredItems == null;

    if (needListRefresh) {
      if (_largeCatalog) {
        _scheduleLargeDisplayRefresh();
        _cachedMatchedCount = _matchedCount;
        _cachedTotalGrossWt = _totalGrossWt;
        _cachedTotalMatchedWt = _totalMatchedWt;
        return;
      }
      _lastListRefreshMs = now;
      if (_dateListActive) {
        final filteredItems = _getFilteredScopeItems();
        _cachedFilteredItems = filteredItems;
        if (_dateShowMatched && _dateShowUnmatched) {
          final matched = <ScannedBulkItem>[];
          final unmatched = <ScannedBulkItem>[];
          for (final item in filteredItems) {
            if (item.currentScannedStatus == 'Matched') {
              matched.add(item);
            } else {
              unmatched.add(item);
            }
          }
          _cachedDateMatched = matched;
          _cachedDateUnmatched = unmatched;
        } else {
          _cachedDateMatched = const [];
          _cachedDateUnmatched = const [];
        }
        _cachedGroupedBuckets = const [];
      } else {
        // Copy + sort for display only. Never sort `_scannedItems` in place —
        // RFID match lookup maps are built from those indices.
        final filteredItems = List<ScannedBulkItem>.from(_getFilteredScopeItems());
        // Category / Product / Design rows are grouped. Sorting 50k items on
        // open is what stalls and can kill the RFID handheld.
        final showItemRows = _currentLevel == 'DesignItems' ||
            _selectedMenu == 'UNLABELLED' ||
            _selectedMenu == 'MATCHED' ||
            _selectedMenu == 'UNMATCHED';
        if (showItemRows) filteredItems.sort(_compareInventoryItems);
        _cachedFilteredItems = filteredItems;
        _cachedGroupedBuckets = _getGroupedBuckets(filteredItems);
        _cachedDateMatched = const [];
        _cachedDateUnmatched = const [];
      }
      _cachedViewHash = _viewStateHash();
      _cachedStructureHash = _structureHash();
      final visible = _totalsForVisibleRows(
        _cachedFilteredItems ?? const <ScannedBulkItem>[],
        _cachedGroupedBuckets ?? const <_GroupBucket>[],
      );
      _visibleTotalCount = visible.total;
      _visibleMatchedCount = visible.matched;
      _visibleGrossWt = visible.gross;
      _visibleMatchedWt = visible.matchedWt;
    }

    _cachedMatchedCount = _matchedCount;
    _cachedTotalGrossWt = _totalGrossWt;
    _cachedTotalMatchedWt = _totalMatchedWt;
  }

  void _scheduleLargeDisplayRefresh() {
    if (_displayCacheRefreshing) {
      _displayCacheRefreshQueued = true;
      return;
    }
    _displayCacheRefreshing = true;
    unawaited(() async {
      try {
        do {
          _displayCacheRefreshQueued = false;
          await _rebuildDisplayCacheChunked();
          if (!mounted) return;
          setState(() {});
        } while (_displayCacheRefreshQueued && mounted);
      } finally {
        _displayCacheRefreshing = false;
      }
    }());
  }

  Future<List<ScannedBulkItem>> _getFilteredScopeItemsChunked() async {
    if (_selectedMenu == 'UNLABELLED') return _getFilteredScopeItems();
    final q = _searchQuery.toLowerCase();
    final out = <ScannedBulkItem>[];
    for (var i = 0; i < _scannedItems.length; i++) {
      final item = _scannedItems[i];
      if (_searchQuery.isNotEmpty) {
        final hit = _shownProductName(item).toLowerCase().contains(q) ||
            item.productName.toLowerCase().contains(q) ||
            item.productTitle.toLowerCase().contains(q) ||
            item.itemCode.toLowerCase().contains(q) ||
            item.epc.toLowerCase().contains(q) ||
            item.rfid.toLowerCase().contains(q);
        if (!hit) {
          if (i > 0 && i % 800 == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
            if (!mounted) return out;
          }
          continue;
        }
      }
      if (_selectedCategories.isNotEmpty &&
          !_selectedCategories.contains(_inventoryGroupLabel(item.category))) {
        continue;
      }
      if (_selectedProducts.isNotEmpty &&
          !_selectedProducts.contains(_inventoryGroupLabel(_shownProductName(item)))) {
        continue;
      }
      if (_selectedDesigns.isNotEmpty &&
          !_selectedDesigns.contains(_inventoryGroupLabel(item.design))) {
        continue;
      }
      if (_selectedMenu == 'MATCHED' && item.currentScannedStatus != 'Matched') {
        continue;
      }
      if (_selectedMenu == 'UNMATCHED' &&
          item.currentScannedStatus != 'Unmatched') {
        continue;
      }
      out.add(item);
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return out;
      }
    }
    return out;
  }

  Future<void> _recalculateScopeCountsChunked() async {
    final scope = _selectedMenu == 'UNLABELLED'
        ? _getFilteredScopeItems()
        : await _getNavScopeItemsChunked();
    if (!mounted) return;
    var matched = 0;
    var totalWt = 0.0;
    var matchedWt = 0.0;
    for (var i = 0; i < scope.length; i++) {
      final gw = scope[i].parsedGrossWt;
      totalWt += gw;
      if (scope[i].currentScannedStatus == 'Matched') {
        matched++;
        matchedWt += gw;
      }
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
    _matchedCount = matched;
    _totalGrossWt = totalWt;
    _totalMatchedWt = matchedWt;
    _cachedTotalCount = scope.length;
    if (_selectedMenu != 'UNLABELLED') {
      _scopeUnmatchedRemaining = scope.length - matched;
    }
  }

  Future<List<ScannedBulkItem>> _getNavScopeItemsChunked() async {
    if (!_hasNavFilters) return _scannedItems;
    final q = _searchQuery.toLowerCase();
    final out = <ScannedBulkItem>[];
    for (var i = 0; i < _scannedItems.length; i++) {
      final item = _scannedItems[i];
      if (_searchQuery.isNotEmpty) {
        final hit = _shownProductName(item).toLowerCase().contains(q) ||
            item.productName.toLowerCase().contains(q) ||
            item.productTitle.toLowerCase().contains(q) ||
            item.itemCode.toLowerCase().contains(q) ||
            item.epc.toLowerCase().contains(q) ||
            item.rfid.toLowerCase().contains(q);
        if (!hit) continue;
      }
      if (_selectedCategories.isNotEmpty &&
          !_selectedCategories.contains(_inventoryGroupLabel(item.category))) {
        continue;
      }
      if (_selectedProducts.isNotEmpty &&
          !_selectedProducts.contains(_inventoryGroupLabel(_shownProductName(item)))) {
        continue;
      }
      if (_selectedDesigns.isNotEmpty &&
          !_selectedDesigns.contains(_inventoryGroupLabel(item.design))) {
        continue;
      }
      out.add(item);
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return out;
      }
    }
    return out;
  }

  Future<void> _rebuildDisplayCacheChunked() async {
    if (_sqlCatalog) {
      await _rebuildSqlDisplayCache();
      return;
    }
    final epoch = ++_displayCacheEpoch;
    final filteredItems = await _getFilteredScopeItemsChunked();
    if (!mounted || epoch != _displayCacheEpoch) return;

    var matchedDate = const <ScannedBulkItem>[];
    var unmatchedDate = const <ScannedBulkItem>[];
    var grouped = const <_GroupBucket>[];

    if (_dateListActive) {
      if (_dateShowMatched && _dateShowUnmatched) {
        final matched = <ScannedBulkItem>[];
        final unmatched = <ScannedBulkItem>[];
        for (var i = 0; i < filteredItems.length; i++) {
          if (filteredItems[i].currentScannedStatus == 'Matched') {
            matched.add(filteredItems[i]);
          } else {
            unmatched.add(filteredItems[i]);
          }
          if (i > 0 && i % 800 == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
            if (!mounted || epoch != _displayCacheEpoch) return;
          }
        }
        matchedDate = matched;
        unmatchedDate = unmatched;
      }
    } else {
      final showItemRows = _currentLevel == 'DesignItems' ||
          _selectedMenu == 'UNLABELLED' ||
          _selectedMenu == 'MATCHED' ||
          _selectedMenu == 'UNMATCHED';
      if (showItemRows) {
        filteredItems.sort(_compareInventoryItems);
      } else {
        grouped = await _buildGroupedBucketsChunked(filteredItems);
        if (!mounted || epoch != _displayCacheEpoch) return;
      }
    }

    await _recalculateScopeCountsChunked();
    if (!mounted || epoch != _displayCacheEpoch) return;

    _lastListRefreshMs = DateTime.now().millisecondsSinceEpoch;
    _cachedFilteredItems = filteredItems;
    _cachedGroupedBuckets = grouped;
    _cachedDateMatched = matchedDate;
    _cachedDateUnmatched = unmatchedDate;
    _cachedViewHash = _viewStateHash();
    _cachedStructureHash = _structureHash();
    final visible = _totalsForVisibleRows(filteredItems, grouped);
    _visibleTotalCount = visible.total;
    _visibleMatchedCount = visible.matched;
    _visibleGrossWt = visible.gross;
    _visibleMatchedWt = visible.matchedWt;
    _cachedMatchedCount = _matchedCount;
    _cachedTotalGrossWt = _totalGrossWt;
    _cachedTotalMatchedWt = _totalMatchedWt;
  }

  void _ensureDisplayCache() {
    if (_cachedFilteredItems == null || _cachedGroupedBuckets == null) {
      _cachedFilteredItems ??= const [];
      _cachedGroupedBuckets ??= const [];
      if (_sqlCatalog || _largeCatalog) {
        _scheduleLargeDisplayRefresh();
        return;
      }
      _recalculateScopeCounts();
      _refreshDisplayCache(forceListRefresh: true);
      return;
    }
    // Saving already walked the list once. Rebuilding it again here keeps
    // the spinner on screen and makes Save feel slow.
    if (_isSaving || _releaseSaveSpinner) return;
    final structureChanged = _structureHash() != _cachedStructureHash;
    final viewChanged = _viewStateHash() != _cachedViewHash;
    // Each new tag changes the match count. Rebuilding the whole catalog
    // inside build stalls the reader, so the scan timer owns that refresh.
    if (_isScanning) {
      if (structureChanged) {
        if (_largeCatalog) {
          _scheduleLargeDisplayRefresh();
        } else {
          _recalculateScopeCounts();
          _refreshDisplayCache(forceListRefresh: true);
        }
      }
      return;
    }
    if (structureChanged || viewChanged) {
      if (_largeCatalog) {
        if (!structureChanged) {
          // Live match already updated counts and grouped buckets.
          _cachedViewHash = _viewStateHash();
          _cachedMatchedCount = _matchedCount;
          _cachedTotalGrossWt = _totalGrossWt;
          _cachedTotalMatchedWt = _totalMatchedWt;
          return;
        }
        _scheduleLargeDisplayRefresh();
        return;
      }
      _recalculateScopeCounts();
      _refreshDisplayCache(forceListRefresh: true);
    }
  }

  /// Paint the matched count from the tag that just matched.
  /// Rebuilding the whole catalog on this path is what held the count
  /// for a long time after only one or two tags were read.
  void _noteLiveMatch(ScannedBulkItem item) {
    final weight = item.parsedGrossWt;
    _visibleMatchedCount++;
    _visibleMatchedWt += weight;
    _cachedMatchedCount = _matchedCount;
    _cachedTotalMatchedWt = _totalMatchedWt;
    if (_dateListActive ||
        _currentLevel == 'DesignItems' ||
        _selectedMenu == 'UNLABELLED' ||
        _selectedMenu == 'MATCHED' ||
        _selectedMenu == 'UNMATCHED') {
      return;
    }
    final buckets = _cachedGroupedBuckets;
    if (buckets == null) return;
    final label = _currentLevel == 'Category'
        ? _inventoryGroupLabel(item.category)
        : (_currentLevel == 'Product'
            ? _inventoryGroupLabel(_shownProductName(item))
            : _inventoryGroupLabel(item.design));
    for (final bucket in buckets) {
      if (bucket.label != label) continue;
      bucket.matchedQty++;
      bucket.matchedWt += weight;
      break;
    }
  }

  void _scheduleScanUiUpdate() {
    final now = DateTime.now().millisecondsSinceEpoch;
    const minInterval = 40;
    void paint() {
      _scanUiFlushTimer = null;
      _lastScanUiUpdateMs = DateTime.now().millisecondsSinceEpoch;
      final detail = _currentLevel == 'DesignItems' ||
          _selectedMenu == 'MATCHED' ||
          _selectedMenu == 'UNMATCHED' ||
          _selectedMenu == 'UNLABELLED' ||
          _dateListActive;
      if (detail && !_largeCatalog) {
        _refreshDisplayCache();
      }
      if (mounted) setState(() {});
      _checkAutoStopScan();
    }

    if (now - _lastScanUiUpdateMs >= minInterval) {
      _scanUiFlushTimer?.cancel();
      _scanUiFlushTimer = null;
      paint();
    } else {
      _scanUiFlushTimer ??= Timer(
        Duration(milliseconds: (minInterval - (now - _lastScanUiUpdateMs)).clamp(1, minInterval)),
        paint,
      );
    }
  }

  bool get _isUartRfidHandheld => _rfidService.uartRfidHandheldActive;

  void _silenceScanAudio() {
    unawaited(_rfidService.stopInventorySound());
    unawaited(_rfidService.stopSound());
  }

  /// Active visible/filtered catalog for this screen (Display / Counter / Branch / Box / Exhibition / Filter).
  bool _allCatalogItemsMatched() {
    if (!_hasCatalog || _selectedMenu == 'UNLABELLED') return false;
    if (!_hasNavFilters && _selectedMenu == 'ALL' && !_dateListActive) {
      return _allUnmatchedCount <= 0;
    }
    if (_scopeUnmatchedRemaining > 0) return false;
    if (_sqlCatalog) return _cachedTotalCount > 0;
    final scope = _getDisplayScopeItems();
    if (scope.isEmpty) return false;
    for (final item in scope) {
      if (item.currentScannedStatus != 'Matched') return false;
    }
    return true;
  }

  void _checkAutoStopScan() {
    if (!_isScanning) return;
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    // Tray: stop once every tag physically on the tray is matched (not full list).
    if (_rfidService.trayReaderActive) {
      if (_trayScanSession.shouldStop(_matchedEpcSet)) {
        _stopScanning();
      }
      return;
    }

    // R6: keep existing scope-complete auto-stop + message.
    if (_rfidService.r6ReaderActive) {
      if (!_needsAutoStopCheck) return;
      if (_scopeUnmatchedRemaining > 0) {
        _needsAutoStopCheck = false;
        return;
      }
      _needsAutoStopCheck = false;
      if (!_hasCatalog) return;
      _stopScanning();
      _showToast(context.sRead.allItemsMatchedScanStopped);
      return;
    }

    // RFID handheld: stop + message only when every catalog item is matched.
    if (!_needsAutoStopCheck) return;
    if (!_allCatalogItemsMatched()) {
      _needsAutoStopCheck = false;
      return;
    }
    _needsAutoStopCheck = false;
    _silenceScanAudio();
    unawaited(_stopScanning());
    _showToast(context.sRead.allItemsMatchedScanStopped);
  }

  // Handle drill-down back press
  Future<bool> _handleBackPress() async {
    if (_showMenu) {
      setState(() {
        _showMenu = false;
      });
      return false;
    }
    if (_showSearchInput) {
      setState(() {
        _showSearchInput = false;
        _searchQuery = '';
        _searchController.clear();
      });
      _applyCurrentScreenScanScope();
      return false;
    }
    if (_currentLevel == 'DesignItems') {
      setState(() {
        _currentLevel = 'Design';
        _selectedDesign = null;
        _selectedDesigns.clear();
      });
      _applyCurrentScreenScanScope();
      return false;
    } else if (_currentLevel == 'Design') {
      setState(() {
        _currentLevel = 'Product';
        _selectedProduct = null;
        _selectedProducts.clear();
      });
      _applyCurrentScreenScanScope();
      return false;
    } else if (_currentLevel == 'Product') {
      setState(() {
        _currentLevel = 'Category';
        _selectedCategory = null;
        _selectedCategories.clear();
      });
      _applyCurrentScreenScanScope();
      return false;
    }

    if (_selectedMenu != 'ALL') {
      setState(() {
        _selectedMenu = 'ALL';
        _currentLevel = 'Category';
        _selectedCategory = null;
        _selectedProduct = null;
        _selectedDesign = null;
      });
      _applyCurrentScreenScanScope();
      return false;
    }

    _stopScanning();
    return true;
  }

  void _onTagScanned(String tag) {
    try {
      // Search owns the reader while Unmatched Search is open.
      if (_unmatchedSearchActive) return;
      // Only handle tags while this screen owns the scan session.
      if (!_isScanning) return;
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;

      final scannedEpc = _normalizeInventoryScanKey(tag);
      if (scannedEpc.isEmpty) return;
      final strippedEpc = stripScanKey00(scannedEpc);
      final altEpc = strippedEpc != scannedEpc ? strippedEpc : null;

      bool hitSet(Set<String> set) =>
          set.contains(scannedEpc) || (altEpc != null && set.contains(altEpc));

      if (hitSet(_matchedEpcSet)) {
        if (_rfidService.trayReaderActive && hitSet(_filteredDbEpcSet)) {
          _trayScanSession.recordInScope(scannedEpc, _filteredDbEpcSet);
          _scheduleScanUiUpdate();
        } else if (_isUartRfidHandheld &&
            _scopeUnmatchedRemaining <= 0 &&
            _allUnmatchedCount <= 0) {
          // Repeat reads of an already matched tag must not walk 1 lakh rows.
          _silenceScanAudio();
          _needsAutoStopCheck = true;
          _checkAutoStopScan();
        } else if (!_isUartRfidHandheld &&
            _scopeUnmatchedRemaining <= 0 &&
            _hasCatalog &&
            _selectedMenu != 'UNLABELLED') {
          _needsAutoStopCheck = true;
          _checkAutoStopScan();
        }
        return;
      }

      final mapsWarming = !_lookupMapsReady ||
          (_filteredDbEpcSet.isEmpty &&
              _scannedItems.isNotEmpty &&
              _selectedMenu != 'UNLABELLED');
      final inScope = hitSet(_filteredDbEpcSet);
      if (_sqlCatalog) {
        _enqueueSqlLookup(scannedEpc);
        return;
      }

      final masterIndex = _epcToMasterIndex[scannedEpc] ??
          (altEpc != null ? _epcToMasterIndex[altEpc] : null);

      // Known stock that is not on this screen must not match or become unlabelled.
      if (_filteredDbEpcSet.isNotEmpty &&
          _selectedMenu != 'UNLABELLED' &&
          masterIndex != null &&
          !inScope) {
        return;
      }

      // Filter not ready yet: hold the read. Do not match the whole catalog.
      if (mapsWarming) {
        if (_pendingWarmTags.length < 4000) {
          _pendingWarmTags.add(scannedEpc);
        }
        return;
      }

      if (inScope) {
        if (_rfidService.trayReaderActive) {
          _trayScanSession.recordInScope(scannedEpc, _filteredDbEpcSet);
        }
        if (masterIndex != null && masterIndex < _scannedItems.length) {
          _registerMatchForItem(_scannedItems[masterIndex], scannedEpc);
        } else {
          _matchedEpcSet.add(scannedEpc);
          _sessionMatchedKeys.add(scannedEpc);
          if (altEpc != null) {
            _matchedEpcSet.add(altEpc);
            _sessionMatchedKeys.add(altEpc);
          }
        }
        _scheduleScanUiUpdate();
        return;
      }

      if (_unlabelledEpcSet.length >= 20000) return;
      if (_unlabelledEpcSet.add(scannedEpc)) {
        _unlabelledEpcs.add(scannedEpc);
        if (_scopeUnmatchedRemaining <= 0 && _scannedItems.isNotEmpty) {
          _needsAutoStopCheck = true;
        }
        _scheduleScanUiUpdate();
      }
    } catch (e, st) {
      debugPrint('Inventory tag handler: $e\n$st');
    }
  }

  void _toggleScanning() {
    if (_isSaving) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final debounceMs = _scanStartInProgress ? 800 : 300;
    if (now - _lastTriggerMs < debounceMs) return;
    _lastTriggerMs = now;

    if (_scanStartInProgress) return;
    if (_isScanning) {
      unawaited(_stopScanning(fromUser: true));
    } else {
      unawaited(_startScanningAfterLocation());
    }
  }

  Future<void> _startScanningAfterLocation() async {
    if (!await _ensureBranchCounterForWholesale()) return;
    _startScanning();
  }

  Future<bool> _ensureBranchCounterForWholesale() async {
    final pref = context.read<PrefService>();
    if (!pref.isWholesaleLoginUser()) return true;
    final existing = _sessionLocation;
    if (existing != null && existing.isValid) return true;
    if (_locationPromptOpen) return false;
    _locationPromptOpen = true;
    try {
      // DeviceCode fetch fills branches/counters inside the dialog.
      // Do not seed from stale prefs — that overwrote API names (e.g. 1007 → Main Branch).
      final picked = await showScanBranchCounterDialog(
        context: context,
        showStart: true,
        initial: existing,
      );
      if (picked == null) return false;
      _sessionLocation = picked;
      return true;
    } finally {
      _locationPromptOpen = false;
    }
  }

  /// Sparkle-style inventory start: claim UI + start UART immediately.
  /// Never walk/rebuild ~10k rows on the tap path (that caused start failures).
  void _startScanning() async {
    if (_isSaving) return;
    if (_isScanning || _scanStartInProgress) return;
    if (_isLoadingItems) {
      _showToast(context.sRead.pleaseWaitItemsLoading);
      return;
    }
    if (!_hasCatalog && _selectedMenu != 'UNLABELLED') {
      _showToast(context.sRead.noItemsInCurrentScope);
      return;
    }
    // RFID handheld only — Tray / R6 keep their existing start path.
    // Use the count already kept while loading. Do not walk the catalog
    // before the radio starts; that walk was stopping the reader.
    if (_isUartRfidHandheld &&
        _cachedFilteredItems != null &&
        _hasCatalog &&
        _selectedMenu != 'UNLABELLED' &&
        _scopeUnmatchedRemaining <= 0) {
      _showToast(context.sRead.allItemsMatchedScanStopped);
      return;
    }

    _scanStartInProgress = true;
    // Claim session immediately so trigger cannot double-start.
    if (mounted) setState(() => _isScanning = true);
    _trayScanSession.reset();
    _needsAutoStopCheck = false;

    try {
      final pendingStop = _stopInFlight;
      if (pendingStop != null) {
        await pendingStop;
        if (!mounted) return;
      }
      _scanEpoch++;
      if (mounted && !_isScanning) {
        setState(() => _isScanning = true);
      }

      if (_selectedMenu == 'UNLABELLED') {
        _filteredDbEpcSet = {};
      } else if (_filteredDbEpcSet.isEmpty && !_sqlCatalog) {
        // Warm keys in background — do not block UART start.
        unawaited(_setFilteredItemsForScanChunked());
      }

      // Lean inventory start (retries inside service). No error toast on failure.
      final started = await _rfidService.startInventoryScanning(
        power: _selectedPower,
      );

      if (!mounted) return;
      if (!started) {
        setState(() => _isScanning = false);
        await _rfidService.stopInventorySound();
        await _rfidService.haltScan();
      } else if (!_isScanning) {
        setState(() => _isScanning = true);
      }
    } finally {
      _scanStartInProgress = false;
    }
  }

  Future<void> _stopScanning({bool fromUser = false}) async {
    final pending = _stopInFlight;
    if (pending != null) {
      await pending;
      return;
    }
    if (!_isScanning && !_scanStartInProgress) return;

    final epoch = _scanEpoch;
    final done = Completer<void>();
    _stopInFlight = done.future;
    try {
      if (mounted) {
        setState(() {
          _isScanning = false;
        });
      } else {
        _isScanning = false;
      }
      _scanStartInProgress = false;
      _trayScanSession.reset();
      _pendingWarmTags.clear();
      await _rfidService.stopInventorySound();
      await _rfidService.stopSound();
      await _rfidService.stopScanning();
      await _rfidService.haltScan();
      _scanUiFlushTimer?.cancel();
      _scanUiFlushTimer = null;
    } finally {
      // Reader is idle. Next Scan must not wait for the O(n) status walk.
      if (!done.isCompleted) done.complete();
      if (identical(_stopInFlight, done.future)) _stopInFlight = null;
    }

    final fromSave = _isSaving;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _finishStoppedScanUi(epoch, fromUser, fromSave: fromSave);
    });
  }

  /// Catalog refresh after the reader stops. A save already refreshes once
  /// after the spinner paints, so this must not walk the catalog again.
  void _finishStoppedScanUi(int epoch, bool fromUser, {bool fromSave = false}) {
    if (!mounted || epoch != _scanEpoch) return;
    if (fromSave) return;
    // Large catalogs: release the reader immediately. Walking every row
    // inside this callback is what made Stop show "isn't responding".
    if (_sqlCatalog || _scannedItems.length > 4000) {
      final incomplete = fromUser && _hasCatalog && _allUnmatchedCount > 0;
      setState(() {
        _isScanning = false;
        _showResumeOnScanButton = incomplete;
      });
      unawaited(_refreshStoppedLargeCatalog(epoch));
      return;
    }
    _syncItemStatusesFromMatchedSet();
    var unmatchedLeft = 0;
    for (final item in _scannedItems) {
      if (item.currentScannedStatus != 'Matched') unmatchedLeft++;
    }
    _allUnmatchedCount = unmatchedLeft;
    _recountScopeUnmatched();
    final incomplete = fromUser && _scannedItems.isNotEmpty && unmatchedLeft > 0;
    if (!mounted || epoch != _scanEpoch) return;
    setState(() {
      _isScanning = false;
      _showResumeOnScanButton = incomplete;
      _recalculateScopeCounts();
      _refreshDisplayCache(forceListRefresh: true);
    });
  }

  Future<void> _refreshStoppedLargeCatalog(int epoch) async {
    if (!mounted || epoch != _scanEpoch) return;
    if (_sqlCatalog) {
      await _rebuildSqlDisplayCache();
      if (!mounted || epoch != _scanEpoch) return;
      setState(() {});
      return;
    }
    var unmatchedLeft = 0;
    for (var i = 0; i < _scannedItems.length; i++) {
      if (_scannedItems[i].currentScannedStatus != 'Matched') unmatchedLeft++;
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted || epoch != _scanEpoch) return;
      }
    }
    if (!mounted || epoch != _scanEpoch) return;
    _allUnmatchedCount = unmatchedLeft;
    _recountScopeUnmatched();
    if (!mounted) return;
    final canKeepCategoryCache = _cachedGroupedBuckets != null &&
        _selectedMenu == 'ALL' &&
        _currentLevel == 'Category' &&
        !_dateListActive &&
        !_hasNavFilters;
    if (canKeepCategoryCache) {
      setState(() {
        _recalculateScopeCounts();
        _cachedViewHash = _viewStateHash();
        _cachedStructureHash = _structureHash();
        _cachedMatchedCount = _matchedCount;
        _cachedTotalGrossWt = _totalGrossWt;
        _cachedTotalMatchedWt = _totalMatchedWt;
      });
      return;
    }
    await _rebuildDisplayCacheChunked();
    if (!mounted || epoch != _scanEpoch) return;
    setState(() {});
  }

  void _resetScanning() {
    // Sparkle resetForDisplay: clear UI now, stop hardware in the background.
    // Extra halt/prepare/delay here made the next Scan retry and feel slow.
    if (_isScanning || _scanStartInProgress) {
      unawaited(_stopScanning());
    }
    final dateMode = _stockTakingDate != null;
    final largeCatalog = _sqlCatalog || _scannedItems.length > 4000;
    setState(() {
      _showResumeOnScanButton = false;
      _sessionMatchedKeys.clear();
      _searchEntrySessionKeys.clear();
      if (dateMode) {
        _matchedEpcSet
          ..clear()
          ..addAll(_dateBaselineMatchedKeys);
        if (!largeCatalog) {
          for (final item in _scannedItems) {
            item.currentScannedStatus = _statusForItem(item);
          }
        }
      } else {
        _matchedEpcSet.clear();
        if (!largeCatalog) {
          for (var item in _scannedItems) {
            item.currentScannedStatus = 'Unmatched';
          }
        }
      }
      _unlabelledEpcs.clear();
      _unlabelledEpcSet.clear();
      _unlabelledItemCache.clear();
      _allUnmatchedCount = dateMode && !largeCatalog
          ? _scannedItems
              .where((item) => item.currentScannedStatus != 'Matched')
              .length
          : (dateMode
              ? _allUnmatchedCount
              : (_sqlCatalog ? _catalogCount : _scannedItems.length));
      _selectedCategories.clear();
      _selectedProducts.clear();
      _selectedDesigns.clear();
      if (dateMode) {
        _applyDateViewMode();
      } else {
        _selectedMenu = _isMissingStocksMode ? 'UNMATCHED' : 'ALL';
        _currentLevel = 'Category';
      }
      _selectedCategory = null;
      _selectedProduct = null;
      _selectedDesign = null;
      _searchQuery = '';
      _showSearchInput = false;
      _searchController.clear();
    });
    // Maps are unchanged; after reset the scope is all items.
    if (_lookupMapsReady && _epcToMasterIndex.isNotEmpty) {
      _filteredDbEpcSet = Set<String>.from(_epcToMasterIndex.keys);
    } else {
      _setFilteredItemsForScan();
    }
    if (largeCatalog) {
      unawaited(_finishLargeReset(dateMode));
    } else {
      _recalculateScopeCounts();
      _refreshDisplayCache(forceListRefresh: true);
    }
    _showToast(context.sRead.scanResetSuccessful);
  }

  Future<void> _finishLargeReset(bool dateMode) async {
    if (_sqlCatalog) {
      if (!dateMode) {
        _sqlMatchedById.clear();
      } else {
        _sqlMatchedById.removeWhere((_, item) => _statusForItem(item) != 'Matched');
      }
      await _rebuildSqlDisplayCache();
      if (!mounted) return;
      setState(() {
        _allUnmatchedCount = dateMode
            ? _allUnmatchedCount
            : _catalogCount;
      });
      return;
    }
    var unmatched = 0;
    for (var i = 0; i < _scannedItems.length; i++) {
      final status = dateMode ? _statusForItem(_scannedItems[i]) : 'Unmatched';
      _scannedItems[i].currentScannedStatus = status;
      if (status != 'Matched') unmatched++;
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
    if (!mounted) return;
    final grouped = (!_dateListActive &&
            _selectedMenu == 'ALL' &&
            _currentLevel == 'Category')
        ? await _buildGroupedBucketsChunked(_scannedItems)
        : null;
    if (!mounted) return;
    if (grouped != null) {
      var totalWt = 0.0;
      for (final bucket in grouped) {
        totalWt += bucket.totalWt;
      }
      setState(() {
        _allUnmatchedCount = unmatched;
        _matchedCount = 0;
        _totalGrossWt = totalWt;
        _totalMatchedWt = 0;
        _cachedTotalCount = _scannedItems.length;
        _scopeUnmatchedRemaining = unmatched;
        _cachedFilteredItems = _scannedItems;
        _cachedGroupedBuckets = grouped;
        _cachedViewHash = _viewStateHash();
        _cachedStructureHash = _structureHash();
        final visible = _totalsForVisibleRows(_scannedItems, grouped);
        _visibleTotalCount = visible.total;
        _visibleMatchedCount = visible.matched;
        _visibleGrossWt = visible.gross;
        _visibleMatchedWt = visible.matchedWt;
        _cachedMatchedCount = 0;
        _cachedTotalGrossWt = totalWt;
        _cachedTotalMatchedWt = 0;
      });
      return;
    }
    await _rebuildDisplayCacheChunked();
    if (!mounted) return;
    setState(() {
      _allUnmatchedCount = unmatched;
    });
  }

  void _resumeScan() {
    if (_largeCatalog) {
      unawaited(_resumeLargeScan());
      return;
    }
    setState(() {
      if (_stockTakingDate != null) {
        _matchedEpcSet
          ..clear()
          ..addAll(_dateBaselineMatchedKeys);
      } else {
        _matchedEpcSet.clear();
        for (var item in _scannedItems) {
          if (item.originalBulkItem.isScanned == 1) {
            for (final key in _matchKeysForItem(item)) {
              _matchedEpcSet.add(key);
            }
          }
        }
      }
      _syncItemStatusesFromMatchedSet();
      var unmatched = 0;
      for (final item in _scannedItems) {
        if (item.currentScannedStatus != 'Matched') unmatched++;
      }
      _allUnmatchedCount = unmatched;
      if (_stockTakingDate != null) {
        _applyDateViewMode();
      } else {
        _selectedMenu = _isMissingStocksMode ? 'UNMATCHED' : 'ALL';
        _currentLevel = 'Category';
      }
      _selectedCategory = null;
      _selectedProduct = null;
      _selectedDesign = null;
    });
    _recalculateScopeCounts();
    _refreshDisplayCache(forceListRefresh: true);
    _showToast(context.sRead.previousScanRestored);
  }

  Future<void> _resumeLargeScan() async {
    if (_sqlCatalog) {
      await _resumeSqlScan();
      return;
    }
    if (_stockTakingDate != null) {
      _matchedEpcSet
        ..clear()
        ..addAll(_dateBaselineMatchedKeys);
    } else {
      _matchedEpcSet.clear();
      for (var i = 0; i < _scannedItems.length; i++) {
        final item = _scannedItems[i];
        if (item.originalBulkItem.isScanned == 1) {
          for (final key in _matchKeysForItem(item)) {
            _matchedEpcSet.add(key);
          }
        }
        if (i > 0 && i % 800 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
          if (!mounted) return;
        }
      }
    }
    var unmatched = 0;
    for (var i = 0; i < _scannedItems.length; i++) {
      _scannedItems[i].currentScannedStatus = _statusForItem(_scannedItems[i]);
      if (_scannedItems[i].currentScannedStatus != 'Matched') unmatched++;
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
    if (!mounted) return;
    setState(() {
      _allUnmatchedCount = unmatched;
      if (_stockTakingDate != null) {
        _applyDateViewMode();
      } else {
        _selectedMenu = _isMissingStocksMode ? 'UNMATCHED' : 'ALL';
        _currentLevel = 'Category';
      }
      _selectedCategory = null;
      _selectedProduct = null;
      _selectedDesign = null;
    });
    await _rebuildDisplayCacheChunked();
    if (!mounted) return;
    setState(() {});
    _showToast(context.sRead.previousScanRestored);
  }

  Future<void> _resumeSqlScan() async {
    _matchedEpcSet.clear();
    _sqlMatchedById.clear();
    int? afterBulkItemId;
    int? afterId;
    while (true) {
      final page = await _db.getScanDisplayScopedItemsPaged(
        limit: 800,
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        previouslyScannedOnly: true,
        afterBulkItemId: afterBulkItemId,
        afterId: afterId,
      );
      if (page.isEmpty) break;
      for (final bulk in page) {
        final item = ScannedBulkItem(bulk, 'Matched');
        if (bulk.bulkItemId > 0) _sqlMatchedById[bulk.bulkItemId] = item;
        for (final key in item.matchKeys) {
          _matchedEpcSet.add(key);
        }
      }
      final last = page.last;
      afterBulkItemId = last.bulkItemId;
      afterId = last.id ?? 0;
      await Future<void>.delayed(const Duration(milliseconds: 1));
      if (!mounted) return;
      if (page.length < 800) break;
    }
    if (!mounted) return;
    setState(() {
      _selectedMenu = _isMissingStocksMode ? 'UNMATCHED' : 'ALL';
      _currentLevel = 'Category';
      _selectedCategory = null;
      _selectedProduct = null;
      _selectedDesign = null;
    });
    await _rebuildSqlDisplayCache();
    if (!mounted) return;
    setState(() {});
    _showToast(context.sRead.previousScanRestored);
  }

  /*void _saveScanResults() async {
    _stopScanning();
    _syncItemStatusesFromMatchedSet();
    setState(() => _isSaving = true);

    final viewModel = Provider.of<ProductViewModel>(context, listen: false);
    final dashboardViewModel = Provider.of<DashboardViewModel>(context, listen: false);
    final employee = dashboardViewModel.employee;

    if (employee == null || employee.clientCode == null) {
      setState(() => _isSaving = false);
      _showToast(context.sRead.errorSessionExpired);
      unawaited(SessionLifecycle.instance.forceLogoutToLogin());
      return;
    }

    try {
      // Single pass: local DB rows + API payload (Sparkle buildItemsForUpload).
      final finalItems = <BulkItem>[];
      final uploadItemsPayload = <Map<String, dynamic>>[];
      final seenKeys = <String>{};

      for (var i = 0; i < _scannedItems.length; i++) {
        final item = _scannedItems[i];
        final isMatched = _matchKeysForItem(item)
            .any((key) => _matchedEpcSet.contains(key));

        final map = item.originalBulkItem.toMap();
        map['isScanned'] = isMatched ? 1 : 0;
        map['scannedStatus'] = isMatched ? 'Matched' : 'Unmatched';
        finalItems.add(BulkItem.fromMap(map));

        final code = item.itemCode.trim();
        if (code.isEmpty) continue;
        final dedupeKey = (item.epc.trim().isNotEmpty
                ? item.epc
                : code)
            .trim()
            .toUpperCase();
        if (dedupeKey.isEmpty || !seenKeys.add(dedupeKey)) continue;

        final grossWt = double.tryParse(item.grossWeight) ?? 0.0;
        final netWt = double.tryParse(item.netWeight) ?? 0.0;
        uploadItemsPayload.add({
          'ItemCode': code,
          'Status': isMatched ? 'match' : 'unmatch',
          'GrossWeight': grossWt,
          'NetWeight': netWt,
          'Quantity': 1,
          'CounterName': item.counterName,
          'CategoryName': item.category,
          'ProductName': item.productName,
          'DesignName': item.design,
          'PurityName': item.purity,
          'CompanyName': '',
          'BranchName': item.branchName,
          'CounterId': item.counterId,
          'CategoryId': item.categoryId,
          'ProductId': item.productId,
          'DesignId': item.designId,
          'PurityId': 0,
          'CompanyId': 0,
          'BranchId': item.branchId,
        });

        // Keep UI responsive while building large payloads (2–5L).
        if (i > 0 && i % 4000 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted) return;
        }
      }

      // Local SQLite + file/API upload in parallel (same end result as Sparkle).
      final uploadFuture = viewModel.uploadVerification(
        clientCode: employee.clientCode!,
        items: uploadItemsPayload,
      );
      unawaited(viewModel.saveScanResults(finalItems));
      final success = await uploadFuture;
    // 4. Call stock verification API
    String? deviceCode;
    if (pref.isWholesaleLoginUser()) {
      deviceCode = (await settingsVm.ensureDeviceId()).trim();
      if (!mounted) return;
      if (_sessionLocation == null || !_sessionLocation!.isValid) {
        if (!await _ensureBranchCounterForWholesale()) {
          if (mounted) setState(() => _isSaving = false);
          return;
        }
      }
    }
    if (!mounted) return;
    final location = _sessionLocation;
    final success = await viewModel.uploadVerification(
      clientCode: employee.clientCode!,
      items: uploadItemsPayload,
      counterId: location?.counterId,
      counterName: location?.counterName,
      branchId: location?.branchId,
      branchName: location?.branchName,
      deviceCode: deviceCode,
    );

      if (!mounted) return;
      setState(() => _isSaving = false);
    if (!mounted) return;
    setState(() => _isSaving = false);

      if (success) {
        _showResumeOnScanButton = false;
        _showToast(context.sRead.stockVerificationUploaded);
      } else {
        _showToast(
          UserFacingError.fromMessage(
            viewModel.errorMessage,
            fallback: context.sRead.verificationUploadFailed(''),
            noInternetMessage: context.sRead.noInternetConnection,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _isSaving = false);
      _showToast(UserFacingError.isNetwork(e)
          ? context.sRead.noInternetConnection
          : context.sRead.verificationUploadFailed(UserFacingError.of(e)));
    }
  }*/


  void _saveScanResults() async {
    if (_isSaving) return;
    final messenger = ScaffoldMessenger.of(context);
    final s = context.sRead;
    setState(() => _isSaving = true);
    String? toast;
    var savedOk = false;
    try {
    // Do not wait on the reader stop. Waiting walked the whole catalog and
    // blocked the next Scan from starting.
    unawaited(_stopScanning());
    // Apply Unmatched Search ticks first, then take the session rows.
    // Previously matched Inventory items are not in the search list.
    _syncMatchedFromUnmatchedSearch();
    final sqlSearchKeys = UnmatchedSearchCatalog.instance.screenKeys;
    final saveItems = _sqlCatalog
        ? const <ScannedBulkItem>[]
        : await _itemsForCurrentSaveChunked();
    if (!mounted) return;
    UnmatchedSearchCatalog.instance.screenKeys = null;
    if (!_sqlCatalog) {
      await _syncItemStatusesFromMatchedSetChunked();
      if (!mounted) return;
    }

    final viewModel = Provider.of<ProductViewModel>(context, listen: false);
    final dashboardViewModel = Provider.of<DashboardViewModel>(context, listen: false);
    final pref = context.read<PrefService>();
    final settingsVm = context.read<SettingsViewModel>();
    final employee = dashboardViewModel.employee;

    if (employee == null || employee.clientCode == null) {
      toast = s.errorSessionExpired;
      _showSaveResult(messenger, toast);
      return;
    }

    try {
      // Wholesale location gate before building large payloads.
      String? deviceCode;
      if (pref.isWholesaleLoginUser()) {
        deviceCode = (await settingsVm.ensureDeviceId()).trim();
        if (!mounted) return;
        if (_sessionLocation == null || !_sessionLocation!.isValid) {
          if (!await _ensureBranchCounterForWholesale()) {
            return;
          }
        }
      }
      if (!mounted) return;
      final isWholesale = pref.isWholesaleLoginUser();
      final location = _sessionLocation;
      final assigned = _readPersistedAssignedBranches(pref);
      var sendBranchId = 0;
      var sendBranchName = '';
      if (!isWholesale) {
        if (_isScanBranch) {
          sendBranchId = _branchIdFromScanBranchOperation(assigned);
          if (sendBranchId <= 0) {
            sendBranchId = await _resolveScanBranchIdFromMaster();
            if (!mounted) return;
          }
          if (sendBranchId <= 0) {
            toast = s.pleaseSelectBranch;
            _showSaveResult(messenger, toast);
            return;
          }
          sendBranchName = _branchNameForId(assigned, sendBranchId);
        } else {
          sendBranchId = _loginBranchId();
          sendBranchName = _loginBranchName();
        }
      }

      // Single pass: local status ids + streamed API JSON (no 2000 cap).
      // Writing JSON as we go avoids a second 1 lakh copy in RAM.
      final matchedIds = <int>[];
      final unmatchedIds = <int>[];
      final seenKeys = <String>{};
      var matchedUpload = 0;
      var unmatchedUpload = 0;
      var localRows = 0;
      final payloadWatch = Stopwatch()..start();
      final jsonWriter = StockVerificationJsonWriter();
      await jsonWriter.open(employee.clientCode!);
      String? jsonPath;
      try {
      Future<void> writeSaveItem(ScannedBulkItem item) async {
        // Statuses were synced once above. Rebuilding match keys for every
        // row is what made a 50k Save sit on the spinner.
        final isMatched = item.currentScannedStatus == 'Matched';
        final bulkItemId = item.originalBulkItem.bulkItemId;
        if (bulkItemId > 0) {
          localRows++;
          if (isMatched) {
            matchedIds.add(bulkItemId);
          } else if (!_sqlCatalog) {
            unmatchedIds.add(bulkItemId);
          }
        }

        final code = item.itemCode.trim();
        if (code.isEmpty) return;
        final dedupeKey = (item.epc.trim().isNotEmpty ? item.epc : code)
            .trim()
            .toUpperCase();
        if (dedupeKey.isEmpty || !seenKeys.add(dedupeKey)) return;

        if (isMatched) {
          matchedUpload++;
        } else {
          unmatchedUpload++;
        }
        await jsonWriter.add({
          'ItemCode': code,
          'Status': isMatched ? 'match' : 'unmatch',
          'GrossWeight': double.tryParse(item.grossWeight) ?? 0.0,
          'NetWeight': double.tryParse(item.netWeight) ?? 0.0,
          'Quantity': 1,
          'CounterName': item.counterName,
          'CategoryName': item.category,
          'ProductName': item.productName,
          'DesignName': item.design,
          'PurityName': item.purity,
          'CompanyName': '',
          'BranchName': isWholesale ? item.branchName : sendBranchName,
          'CounterId': item.counterId,
          'CategoryId': item.categoryId,
          'ProductId': item.productId,
          'DesignId': item.designId,
          'PurityId': 0,
          'CompanyId': 0,
          'BranchId': isWholesale ? item.branchId : sendBranchId,
        });
      }

      if (_sqlCatalog) {
        final include = <String>{};
        if (sqlSearchKeys != null) {
          include.addAll(_searchEntrySessionKeys);
          for (final key in sqlSearchKeys) {
            final norm = _normalizeInventoryScanKey(key);
            if (norm.isNotEmpty) include.add(norm);
            final stripped = stripScanKey00(norm);
            if (stripped.isNotEmpty) include.add(stripped);
          }
        }
        await _forEachSqlScopedItem(
          (item) async {
            if (sqlSearchKeys != null &&
                !item.matchKeys.any(include.contains)) {
              return;
            }
            await writeSaveItem(item);
          },
          pageSize: 2500,
          yieldEvery: 2500,
        );
      } else {
        for (var i = 0; i < saveItems.length; i++) {
          await writeSaveItem(saveItems[i]);
          if (i > 0 && i % 2500 == 0) {
            await Future<void>.delayed(Duration.zero);
            if (!mounted) return;
          }
        }
      }

      jsonPath = await jsonWriter.close();
      } finally {
        if (jsonPath == null) {
          try {
            await jsonWriter.close();
          } catch (_) {}
        }
      }
      if (jsonPath == null || jsonWriter.count == 0) {
        toast = s.verificationUploadFailed('');
        return;
      }

      debugPrint(
        'Scan save upload payload total=${jsonWriter.count} '
        'matched=$matchedUpload unmatched=$unmatchedUpload '
        'localRows=$localRows '
        'build=${payloadWatch.elapsedMilliseconds}ms',
      );

      // Local SQLite + full-file verification upload in parallel (fast path).
      // A date filter list can contain API rows with no local id. Those were
      // already skipped above so a zero id does not stamp unsaved local rows.
      final uploadFuture = viewModel.uploadVerificationFile(
        clientCode: employee.clientCode!,
        filePath: jsonPath,
        counterId: isWholesale ? location?.counterId : null,
        counterName: isWholesale ? location?.counterName : null,
        branchId: isWholesale
            ? location?.branchId
            : (sendBranchId > 0 ? sendBranchId : null),
        branchName: isWholesale
            ? location?.branchName
            : (sendBranchName.isNotEmpty ? sendBranchName : null),
        deviceCode: deviceCode,
      );
      if (_sqlCatalog && sqlSearchKeys == null) {
        unawaited(() async {
          await _db.markScanScopeUnmatched(
            filterType: _sqlFilterType,
            filterValue: _sqlFilterValue,
            categories: List<String>.from(_selectedCategories),
            products: List<String>.from(_selectedProducts),
            designs: List<String>.from(_selectedDesigns),
            searchQuery: _searchQuery,
            useProductTitleNames: _useProductTitle,
          );
          if (matchedIds.isNotEmpty) {
            await viewModel.saveScanStatusIds(
              matched: matchedIds,
              unmatched: const [],
            );
          }
        }());
      } else if (matchedIds.isNotEmpty || unmatchedIds.isNotEmpty) {
        unawaited(viewModel.saveScanStatusIds(
          matched: matchedIds,
          unmatched: unmatchedIds,
        ));
      }
      final success = await uploadFuture;

      if (!mounted) return;
      savedOk = success;
      toast = success
          ? s.stockVerificationUploaded
          : UserFacingError.fromMessage(
              viewModel.errorMessage,
              fallback: s.verificationUploadFailed(''),
              noInternetMessage: s.noInternetConnection,
            );
    } catch (e) {
      toast = UserFacingError.isNetwork(e)
          ? s.noInternetConnection
          : s.verificationUploadFailed(UserFacingError.of(e));
    }
    } catch (e) {
      toast = UserFacingError.isNetwork(e)
          ? s.noInternetConnection
          : s.verificationUploadFailed(UserFacingError.of(e));
    } finally {
      if (mounted) {
        setState(() {
          _isSaving = false;
          _releaseSaveSpinner = true;
          if (savedOk) _showResumeOnScanButton = false;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          // The list is already showing the scanned rows. Do not walk the
          // whole catalog here — that froze the screen and left the loader up.
          _releaseSaveSpinner = false;
          _cachedViewHash = _viewStateHash();
          _cachedStructureHash = _structureHash();
        });
      }
    }
    _showSaveResult(messenger, toast);
  }

  void _bindUnmatchedSearchActions() {
    final catalog = UnmatchedSearchCatalog.instance;
    catalog.onSave = () {
      if (!mounted) return;
      _syncMatchedFromUnmatchedSearch();
      _saveScanResults();
    };
    catalog.onEmail = (dialogContext) {
      if (!mounted) return;
      _openEmailReport(dialogContext, 'UNMATCHED');
    };
    catalog.onSelectMenu = (menu) {
      if (!mounted) return;
      setState(() {
        _selectedMenu = menu;
        _currentLevel = 'DesignItems';
        _showMenu = false;
      });
    };
    catalog.onResumeScan = () {
      if (!mounted) return;
      _resumeScan();
    };
    catalog.matchedCountOf = () => _cachedMatchedCount;
    catalog.unmatchedCountOf = () => _cachedTotalCount - _cachedMatchedCount;
    catalog.unlabelledCountOf = () => _unlabelledEpcs.length;
  }

  void _showToast(String message, {BuildContext? messengerContext}) {
    final ctx = messengerContext ?? context;
    if (!ctx.mounted) return;
    ScaffoldMessenger.of(ctx).showSnackBar(
      SnackBar(
        content: Text(message, style: AppFonts.poppins()),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// Shown after the save spinner is gone, so the result is not covered by it.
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

  bool get _canPrintInventoryReport =>
      _selectedMenu == 'MATCHED' || _selectedMenu == 'UNMATCHED';

  Future<void> _printInventoryReport() async {
    if (_isPrinting) return;
    final s = context.sRead;
    final unmatched = _selectedMenu == 'UNMATCHED';
    final useProductTitle = ClientItemDisplay.usesProductTitleFor(context);

    setState(() => _isPrinting = true);
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;
    try {
      final scopeLabel = _isFullStockCatalog
          ? (_isMissingStocksMode ? s.scanMissingStocks : s.scanDisplay)
          : (_filterValue.isNotEmpty
              ? _filterValue.replaceAll('\u001F', ', ')
              : s.inventory);
      await printInventoryScanItemReport(
        context: context,
        unmatched: unmatched,
        scopeLabel: scopeLabel,
        writeRows: (emit) async {
          var n = 0;
          Future<void> emitItem(ScannedBulkItem item) async {
            final isUnmatched = item.currentScannedStatus == 'Unmatched';
            if (unmatched ? !isUnmatched : isUnmatched) return;
            await emit([
              item.counterName,
              item.category,
              _shownProductName(item),
              item.purity,
              item.rfid.isNotEmpty ? item.rfid : item.epc,
              ClientItemDisplay.value(
                useProductTitle: useProductTitle,
                itemCode: item.itemCode,
                productTitle: item.productTitle,
                productName: item.productName,
              ),
              '${item.originalBulkItem.pcs <= 0 ? 1 : item.originalBulkItem.pcs}',
              item.grossWeight,
              item.originalBulkItem.stoneWeight,
              item.netWeight,
              item.originalBulkItem.mrp.toString(),
              unmatched ? 'Not Found' : 'Found',
            ]);
            n++;
            if (n % 400 == 0) {
              await Future<void>.delayed(Duration.zero);
              if (!mounted) return;
            }
          }

          if (_sqlCatalog) {
            await _forEachSqlScopedItem(emitItem);
          } else {
            for (final item in _getNavScopeItems()) {
              await emitItem(item);
            }
          }
        },
      );
    } catch (e) {
      if (mounted) {
        _showToast(s.errorGeneratingPdf(e.toString()));
      }
    } finally {
      if (mounted) setState(() => _isPrinting = false);
    }
  }

  Future<void> _openSearchUnmatched() async {
    setState(() => _showMenu = false);
    final navigator = Navigator.of(context);
    // Freeze this visit's scans before search reads can add anything.
    _unmatchedSearchActive = true;
    _searchEntrySessionKeys
      ..clear()
      ..addAll(_sessionMatchedKeys);
    if (_isScanning) {
      _scanEpoch++;
      await _rfidService.stopScanning();
      await _rfidService.stopInventorySound();
      if (mounted) setState(() => _isScanning = false);
    }
    // Same drill-down as unmatchedCount (category/product/design),
    // not the full stock list — otherwise other categories leak in.
    final catalog = UnmatchedSearchCatalog.instance;
    catalog.clear();
    final seenIds = <String>{};
    Future<void> addUnmatched(ScannedBulkItem item) async {
      if (item.currentScannedStatus != 'Unmatched') return;
      if (!_claimUnmatchedIdentity(seenIds, item)) return;
      catalog.items.add(SearchItem(
        epc: item.epc,
        itemCode: item.itemCode,
        productName: _shownProductName(item),
        productTitle: item.productTitle,
        rfid: item.rfid,
        tid: item.originalBulkItem.tid,
        hex: item.originalBulkItem.box,
      ));
    }

    if (_sqlCatalog) {
      await _forEachSqlScopedItem(addUnmatched);
    } else {
      final scope = _getNavScopeItems();
      for (var i = 0; i < scope.length; i++) {
        await addUnmatched(scope[i]);
        if (i > 0 && i % 600 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted) return;
        }
      }
    }
    if (!mounted) {
      _unmatchedSearchActive = false;
      return;
    }
    await navigator.pushNamed('/search', arguments: {
      'listKey': 'unmatchedItems',
    });
    _unmatchedSearchActive = false;
    // Ticks stay on the search screen until its Save button. Back and the
    // menu must not copy them into the inventory match list.
    if (mounted) setState(() {});
  }

  /// One row per chip. The same RFID/EPC/TID must not be searched again as a new line.
  bool _claimUnmatchedIdentity(Set<String> seen, ScannedBulkItem item) {
    final keys = <String>[];
    void add(String raw) {
      final key = _normalizeInventoryScanKey(raw);
      if (key.isEmpty) return;
      keys.add(key);
      final stripped = stripScanKey00(key);
      if (stripped.isNotEmpty && stripped != key) keys.add(stripped);
    }

    add(item.rfid);
    add(item.epc);
    add(item.originalBulkItem.tid);
    if (keys.isEmpty) {
      final code = _normalizeInventoryScanKey(item.itemCode);
      if (code.isEmpty) return true;
      return seen.add('code:$code');
    }
    for (final key in keys) {
      if (seen.contains(key)) return false;
    }
    seen.addAll(keys);
    return true;
  }

  bool _itemInScreenKeys(ScannedBulkItem item, Set<String> keys) {
    for (final key in item.matchKeys) {
      if (keys.contains(key)) return true;
    }
    return false;
  }

  /// Unmatched Search save: this visit's matches, plus the unmatched list
  /// opened on that screen. Unticked rows stay unmatch, so Total Qty and
  /// Unmatch Qty stay the list totals. Other Inventory saves use the screen list.
  List<ScannedBulkItem> _itemsForCurrentSave() {
    final keys = UnmatchedSearchCatalog.instance.screenKeys;
    if (keys == null) return _getNavScopeItems();

    final include = <String>{..._searchEntrySessionKeys};
    void addRaw(String raw) {
      if (raw.trim().isEmpty) return;
      final norm = _normalizeInventoryScanKey(raw);
      if (norm.isNotEmpty) include.add(norm);
      final stripped = stripScanKey00(norm);
      if (stripped.isNotEmpty) include.add(stripped);
    }

    final catalog = UnmatchedSearchCatalog.instance;
    if (catalog.items.isNotEmpty) {
      for (final searchItem in catalog.items) {
        addRaw(searchItem.epc);
        addRaw(searchItem.rfid);
        addRaw(searchItem.itemCode);
        addRaw(searchItem.tid);
        addRaw(searchItem.hex);
      }
    } else {
      include.addAll(keys);
    }

    final out = <ScannedBulkItem>[];
    final seen = <String>{};
    void add(ScannedBulkItem item) {
      final id = (item.epc.trim().isNotEmpty
              ? item.epc
              : (item.rfid.trim().isNotEmpty ? item.rfid : item.itemCode))
          .trim()
          .toUpperCase();
      if (id.isNotEmpty && !seen.add(id)) return;
      out.add(item);
    }

    for (final item in _scannedItems) {
      if (item.matchKeys.any(include.contains)) add(item);
    }
    return out;
  }

  Future<List<ScannedBulkItem>> _itemsForCurrentSaveChunked() async {
    final keys = UnmatchedSearchCatalog.instance.screenKeys;
    if (keys == null) {
      if (!_hasNavFilters) return _scannedItems;
      return _getNavScopeItemsChunked();
    }
    if (!_largeCatalog) return _itemsForCurrentSave();

    final include = <String>{..._searchEntrySessionKeys};
    void addRaw(String raw) {
      if (raw.trim().isEmpty) return;
      final norm = _normalizeInventoryScanKey(raw);
      if (norm.isNotEmpty) include.add(norm);
      final stripped = stripScanKey00(norm);
      if (stripped.isNotEmpty) include.add(stripped);
    }

    final catalog = UnmatchedSearchCatalog.instance;
    if (catalog.items.isNotEmpty) {
      for (final searchItem in catalog.items) {
        addRaw(searchItem.epc);
        addRaw(searchItem.rfid);
        addRaw(searchItem.itemCode);
        addRaw(searchItem.tid);
        addRaw(searchItem.hex);
      }
    } else {
      include.addAll(keys);
    }

    final out = <ScannedBulkItem>[];
    final seen = <String>{};
    for (var i = 0; i < _scannedItems.length; i++) {
      final item = _scannedItems[i];
      if (item.matchKeys.any(include.contains)) {
        final id = (item.epc.trim().isNotEmpty
                ? item.epc
                : (item.rfid.trim().isNotEmpty ? item.rfid : item.itemCode))
            .trim()
            .toUpperCase();
        if (id.isEmpty || seen.add(id)) out.add(item);
      }
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return out;
      }
    }
    return out;
  }

  void _syncMatchedFromUnmatchedSearch() {
    final catalog = UnmatchedSearchCatalog.instance;
    if (catalog.items.isEmpty) return;
    bool anyAdded = false;
    for (final searchItem in catalog.items) {
      if (searchItem.rangeTicked ||
          (searchItem.manuallyMatched && searchItem.proximityPercent > 0)) {
        for (final rawKey in [
          searchItem.epc,
          searchItem.rfid,
          searchItem.itemCode,
          searchItem.tid,
          searchItem.hex
        ]) {
          if (rawKey.trim().isEmpty) continue;
          final norm = _normalizeInventoryScanKey(rawKey);
          if (norm.isNotEmpty) {
            _sessionMatchedKeys.add(norm);
            if (_matchedEpcSet.add(norm)) anyAdded = true;
          }
          final stripped = stripScanKey00(norm);
          if (stripped.isNotEmpty) {
            _sessionMatchedKeys.add(stripped);
            if (_matchedEpcSet.add(stripped)) anyAdded = true;
          }
        }
      }
    }
    if (anyAdded && !_isSaving) {
      if (_largeCatalog) {
        unawaited(() async {
          await _syncItemStatusesFromMatchedSetChunked();
          if (!mounted) return;
          await _rebuildDisplayCacheChunked();
          if (!mounted) return;
          setState(() {});
        }());
      } else {
        _syncItemStatusesFromMatchedSet();
        _recalculateScopeCounts();
        _refreshDisplayCache(forceListRefresh: true);
      }
    }
  }



  // Navigation scope (drill-down + search) — mirrors Kotlin navFilteredItems / scannedItemsSequence base.
  List<ScannedBulkItem> _getNavScopeItems() {
    // Do NOT sync all item statuses here — with ~10k rows that blocks the UI
    // isolate and makes startScanning fail ("Failed to start RFID scanner").
    // Statuses are kept current by _scheduleScanUiUpdate / stop / save paths.
    var list = _scannedItems;

    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      list = list.where((i) {
        return _shownProductName(i).toLowerCase().contains(q) ||
            i.productName.toLowerCase().contains(q) ||
            i.productTitle.toLowerCase().contains(q) ||
            i.itemCode.toLowerCase().contains(q) ||
            i.epc.toLowerCase().contains(q) ||
            i.rfid.toLowerCase().contains(q);
      }).toList();
    }

    if (_selectedCategories.isNotEmpty) {
      list = list
          .where((i) => _selectedCategories.contains(_inventoryGroupLabel(i.category)))
          .toList();
    }
    if (_selectedProducts.isNotEmpty) {
      list = list
          .where((i) => _selectedProducts.contains(_inventoryGroupLabel(_shownProductName(i))))
          .toList();
    }
    if (_selectedDesigns.isNotEmpty) {
      list = list
          .where((i) => _selectedDesigns.contains(_inventoryGroupLabel(i.design)))
          .toList();
    }

    return list;
  }

  /// Mail unmatched rows follow the Category / Product / Design chosen on screen.
  /// With no selection, every unmatched item is included, same as before.
  bool _itemInSelectedMailScope(ScannedBulkItem item) {
    if (_selectedCategories.isNotEmpty &&
        !_selectedCategories.contains(_inventoryGroupLabel(item.category))) {
      return false;
    }
    if (_selectedProducts.isNotEmpty &&
        !_selectedProducts.contains(_inventoryGroupLabel(_shownProductName(item)))) {
      return false;
    }
    if (_selectedDesigns.isNotEmpty &&
        !_selectedDesigns.contains(_inventoryGroupLabel(item.design))) {
      return false;
    }
    return true;
  }

  /// Current visible list before tab filter — used when starting scan (Kotlin displayItems on ALL).
  List<ScannedBulkItem> _getDisplayScopeItems() => _getNavScopeItems();

  // Get active items taking tab, drill-down, and search query filters into account
  List<ScannedBulkItem> _getFilteredScopeItems() {
    if (_selectedMenu == 'UNLABELLED') {
      var list = _unlabelledEpcs
          .map((epc) => _unlabelledItemCache.putIfAbsent(
                epc,
                () => ScannedBulkItem.unlabelled(epc),
              ))
          .toList();

      if (_searchQuery.isNotEmpty) {
        final q = _searchQuery.toLowerCase();
        list = list.where((i) => i.epc.toLowerCase().contains(q)).toList();
      }
      return list;
    }

    var list = _getNavScopeItems();

    // Apply Tab Filter
    if (_selectedMenu == 'MATCHED') {
      list = list.where((i) => i.currentScannedStatus == 'Matched').toList();
    } else if (_selectedMenu == 'UNMATCHED') {
      list = list.where((i) => i.currentScannedStatus == 'Unmatched').toList();
    }

    return list;
  }

  // Helpers to get grouped rows at category, product or design levels
  List<_GroupBucket> _getGroupedBuckets(List<ScannedBulkItem> items) {
    final grouped = <String, _GroupBucket>{};
    for (final item in items) {
      String key = '';
      if (_currentLevel == 'Category') {
        key = _inventoryGroupLabel(item.category);
      } else if (_currentLevel == 'Product') {
        key = _inventoryGroupLabel(_shownProductName(item));
      } else if (_currentLevel == 'Design') {
        key = _inventoryGroupLabel(item.design);
      }

      final bucket = grouped.putIfAbsent(key, () => _GroupBucket(key));
      bucket.items.add(item);
      final gw = item.parsedGrossWt;
      bucket.totalWt += gw;
      if (item.currentScannedStatus == 'Matched') {
        bucket.matchedQty++;
        bucket.matchedWt += gw;
      }
    }
    final buckets = grouped.values.toList();
    buckets.sort((a, b) => _alphaCompare(a.label, b.label));
    return buckets;
  }

  Future<List<_GroupBucket>> _buildGroupedBucketsChunked(
    List<ScannedBulkItem> items,
  ) async {
    final grouped = <String, _GroupBucket>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final key = _currentLevel == 'Product'
          ? _inventoryGroupLabel(_shownProductName(item))
          : (_currentLevel == 'Design'
              ? _inventoryGroupLabel(item.design)
              : _inventoryGroupLabel(item.category));
      final bucket = grouped.putIfAbsent(key, () => _GroupBucket(key));
      bucket.items.add(item);
      final gw = item.parsedGrossWt;
      bucket.totalWt += gw;
      if (item.currentScannedStatus == 'Matched') {
        bucket.matchedQty++;
        bucket.matchedWt += gw;
      }
      if (i > 0 && i % 1500 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return grouped.values.toList();
      }
    }
    final buckets = grouped.values.toList();
    buckets.sort((a, b) => _alphaCompare(a.label, b.label));
    return buckets;
  }

  /// Total row follows the rows on screen, so Qty is the sum of the visible
  /// category, product, or design counts after a counter or list filter.
  ({int total, int matched, double gross, double matchedWt}) _totalsForVisibleRows(
    List<ScannedBulkItem> filteredItems,
    List<_GroupBucket> groupedBuckets,
  ) {
    final itemRows = _currentLevel == 'DesignItems' ||
        _selectedMenu == 'UNLABELLED' ||
        _dateListActive;
    if (!itemRows) {
      var total = 0;
      var matched = 0;
      var gross = 0.0;
      var matchedWt = 0.0;
      for (final bucket in groupedBuckets) {
        total += bucket.qty;
        matched += bucket.matchedQty;
        gross += bucket.totalWt;
        matchedWt += bucket.matchedWt;
      }
      return (total: total, matched: matched, gross: gross, matchedWt: matchedWt);
    }

    var matched = 0;
    var gross = 0.0;
    var matchedWt = 0.0;
    for (final item in filteredItems) {
      final weight = item.parsedGrossWt;
      gross += weight;
      if (item.currentScannedStatus == 'Matched') {
        matched++;
        matchedWt += weight;
      }
    }
    return (
      total: filteredItems.length,
      matched: matched,
      gross: gross,
      matchedWt: matchedWt,
    );
  }


  void _showDetailsDialog(BulkItem item) {
    // Kick off decode before dialog builds (inventory list has no row thumbs).
    ProductImage.warmUrls([item.imageUrl]);
    final s = context.sRead;
    showAppDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                s.itemDetails,
                style: AppFonts.poppins(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Container(
                    width: 150,
                    height: 150,
                    color: Colors.grey[100],
                    child: ProductImage.fromBulkItem(
                      item,
                      iconSize: 48,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                _buildInfoRow(s.productName, ClientItemDisplay.productNameForBulk(context, item)),
                _buildInfoRow(
                  ClientItemDisplay.header(context, s.itemCode),
                  ClientItemDisplay.valueFor(
                    context,
                    itemCode: item.itemCode,
                    productTitle: item.productTitle,
                    productName: item.productName,
                  ),
                ),
                _buildInfoRow(s.fieldRfidCode, item.rfid),
                _buildInfoRow(
                  s.colEpc,
                  item.tid.trim().isNotEmpty ? item.tid.trim() : item.epc,
                ),
                _buildInfoRow(s.lblGrossWt, item.grossWeight),
                _buildInfoRow(s.lblNetWt, item.netWeight),
                if (item.mrp > 0) _buildInfoRow(s.mrp, item.mrp.toString()),
                _buildInfoRow(s.fieldCategory, item.category),
                _buildInfoRow(s.fieldDesign, item.design),
                _buildInfoRow(s.fieldPurity, item.purity),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 2,
            child: Text(
              '$label:',
              style: AppFonts.poppins(fontWeight: FontWeight.w600, fontSize: 13, color: Colors.grey[700]),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              value.isNotEmpty ? value : '-',
              style: AppFonts.poppins(fontSize: 13, color: Colors.black87),
            ),
          ),
        ],
      ),
    );
  }

  double _csvWeight(String raw) => double.tryParse(raw.trim()) ?? 0.0;

  double _csvMrp(double raw) => raw.isFinite ? raw : 0.0;

  Future<String> _generateCsvString({String? listFilter}) async {
    final codeHeader = ClientItemDisplay.header(context, 'Item Code');
    final useProductTitle = ClientItemDisplay.usesProductTitleFor(context);
    final buffer = StringBuffer();
    final filter = (listFilter ?? _selectedMenu).trim().toUpperCase();
    final includeMatched = filter != 'UNMATCHED';
    final includeUnmatched = filter != 'MATCHED';
    final includeSummary = includeMatched && includeUnmatched;
    
    void writeRow(List<dynamic> values) {
      final line = values.map((v) {
        final valStr = v?.toString() ?? '-';
        final clean = valStr.replaceAll('"', '""');
        return '"$clean"';
      }).join(',');
      buffer.writeln(line);
    }

    // 1. ALL ITEMS SUMMARY — main scan list only
    if (includeSummary) {
    writeRow(["All Items Summary"]);
    writeRow([
      "Counter Name", "Category", "Product",
      "Total Qty", "Match Qty", "Unmatch Qty",
      "Total G.Wt", "Match G.Wt", "Unmatch G.Wt",
      "Total N.Wt", "Match N.Wt", "Unmatch N.Wt",
      "Total S.Wt", "Match S.Wt", "Unmatch S.Wt",
      "Total MRP", "Match MRP", "Unmatch MRP",
    ]);

    final groups = <String, _ItemSummaryAcc>{};
    Future<void> addSummary(ScannedBulkItem item) async {
      final shownName = _shownProductName(item);
      final key = '${item.counterName}_${item.category}_$shownName';
      final g = groups.putIfAbsent(
        key,
        () => _ItemSummaryAcc(item.counterName, item.category, shownName),
      );
      final gwt = _csvWeight(item.grossWeight);
      final nwt = _csvWeight(item.netWeight);
      final swt = _csvWeight(item.originalBulkItem.stoneWeight);
      final mrp = _csvMrp(item.originalBulkItem.mrp);
      g.totalQty++;
      g.totalGwt += gwt;
      g.totalNwt += nwt;
      g.totalSwt += swt;
      g.totalMrp += mrp;
      if (item.currentScannedStatus == 'Matched') {
        g.matchQty++;
        g.matchGwt += gwt;
        g.matchNwt += nwt;
        g.matchSwt += swt;
        g.matchMrp += mrp;
      }
    }

    if (_sqlCatalog) {
      await _forEachSqlScopedItem(addSummary);
    } else {
      for (var i = 0; i < _scannedItems.length; i++) {
        await addSummary(_scannedItems[i]);
        if (i > 0 && i % 800 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
    }

    var grandTotalQty = 0;
    var grandMatchQty = 0;
    var grandUnmatchQty = 0;
    var grandTotalGwt = 0.0;
    var grandMatchGwt = 0.0;
    var grandUnmatchGwt = 0.0;
    var grandTotalNwt = 0.0;
    var grandMatchNwt = 0.0;
    var grandUnmatchNwt = 0.0;
    var grandTotalSwt = 0.0;
    var grandMatchSwt = 0.0;
    var grandUnmatchSwt = 0.0;
    var grandTotalMrp = 0.0;
    var grandMatchMrp = 0.0;
    var grandUnmatchMrp = 0.0;

    for (final g in groups.values) {
      final uQty = g.totalQty - g.matchQty;
      final uGwt = g.totalGwt - g.matchGwt;
      final uNwt = g.totalNwt - g.matchNwt;
      final uSwt = g.totalSwt - g.matchSwt;
      final uMrp = g.totalMrp - g.matchMrp;

      writeRow([
        g.counter, g.category, g.product,
        g.totalQty, g.matchQty, uQty,
        g.totalGwt.toStringAsFixed(3),
        g.matchGwt.toStringAsFixed(3),
        uGwt.toStringAsFixed(3),
        g.totalNwt.toStringAsFixed(3),
        g.matchNwt.toStringAsFixed(3),
        uNwt.toStringAsFixed(3),
        g.totalSwt.toStringAsFixed(3),
        g.matchSwt.toStringAsFixed(3),
        uSwt.toStringAsFixed(3),
        g.totalMrp.toStringAsFixed(2),
        g.matchMrp.toStringAsFixed(2),
        uMrp.toStringAsFixed(2),
      ]);

      grandTotalQty += g.totalQty;
      grandMatchQty += g.matchQty;
      grandUnmatchQty += uQty;
      grandTotalGwt += g.totalGwt;
      grandMatchGwt += g.matchGwt;
      grandUnmatchGwt += uGwt;
      grandTotalNwt += g.totalNwt;
      grandMatchNwt += g.matchNwt;
      grandUnmatchNwt += uNwt;
      grandTotalSwt += g.totalSwt;
      grandMatchSwt += g.matchSwt;
      grandUnmatchSwt += uSwt;
      grandTotalMrp += g.totalMrp;
      grandMatchMrp += g.matchMrp;
      grandUnmatchMrp += uMrp;
    }

    writeRow([
      "TOTAL", "", "",
      grandTotalQty, grandMatchQty, grandUnmatchQty,
      grandTotalGwt.toStringAsFixed(3),
      grandMatchGwt.toStringAsFixed(3),
      grandUnmatchGwt.toStringAsFixed(3),
      grandTotalNwt.toStringAsFixed(3),
      grandMatchNwt.toStringAsFixed(3),
      grandUnmatchNwt.toStringAsFixed(3),
      grandTotalSwt.toStringAsFixed(3),
      grandMatchSwt.toStringAsFixed(3),
      grandUnmatchSwt.toStringAsFixed(3),
      grandTotalMrp.toStringAsFixed(2),
      grandMatchMrp.toStringAsFixed(2),
      grandUnmatchMrp.toStringAsFixed(2),
    ]);

    buffer.writeln();
    }

    // 2. UNMATCHED ITEMS — unmatched list, or the main scan list
    if (includeUnmatched) {
    writeRow(["Unmatched Items"]);
    writeRow([
      "Counter Name", "Category", "Product", "Purity",
      "Barcode No", codeHeader, "Pieces",
      "Gross Wt", "Stone Wt", "Net Wt", "MRP", "Status"
    ]);

    var csvRows = 0;
    Future<void> addUnmatchedCsv(ScannedBulkItem item) async {
      if (item.currentScannedStatus != 'Unmatched' ||
          !_itemInSelectedMailScope(item)) {
        return;
      }
      writeRow([
        item.counterName, item.category, _shownProductName(item), item.purity,
        item.rfid,
        ClientItemDisplay.value(
          useProductTitle: useProductTitle,
          itemCode: item.itemCode,
          productTitle: item.productTitle,
          productName: item.productName,
        ),
        item.originalBulkItem.pcs,
        item.grossWeight, item.originalBulkItem.stoneWeight, item.netWeight,
        item.originalBulkItem.mrp, "Not Found"
      ]);
      csvRows++;
      if (csvRows % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    if (_sqlCatalog) {
      await _forEachSqlScopedItem(addUnmatchedCsv);
    } else {
      for (final item in _scannedItems) {
        await addUnmatchedCsv(item);
      }
    }

    buffer.writeln();
    }

    // 3. MATCHED ITEMS — matched list, or the main scan list
    if (includeMatched) {
    writeRow(["Matched Items"]);
    writeRow([
      "Counter Name", "Category", "Product", "Purity",
      "Barcode No", codeHeader, "Pieces",
      "Gross Wt", "Stone Wt", "Net Wt", "MRP", "Status"
    ]);

    var csvRows = 0;
    Future<void> addMatchedCsv(ScannedBulkItem item) async {
      if (item.currentScannedStatus != 'Matched') return;
      writeRow([
        item.counterName, item.category, _shownProductName(item), item.purity,
        item.rfid,
        ClientItemDisplay.value(
          useProductTitle: useProductTitle,
          itemCode: item.itemCode,
          productTitle: item.productTitle,
          productName: item.productName,
        ),
        item.originalBulkItem.pcs,
        item.grossWeight, item.originalBulkItem.stoneWeight, item.netWeight,
        item.originalBulkItem.mrp, "Found"
      ]);
      csvRows++;
      if (csvRows % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    if (_sqlCatalog) {
      await _forEachSqlScopedItem(addMatchedCsv);
    } else {
      for (final item in _scannedItems) {
        await addMatchedCsv(item);
      }
    }
    }

    return buffer.toString();
  }

  void _openEmailReport([BuildContext? dialogContext, String? listFilter]) {
    if (_showMenu && mounted) {
      setState(() => _showMenu = false);
    }
    unawaited(_showEmailReportDialog(dialogContext, listFilter: listFilter));
  }

  Future<void> _showEmailReportDialog(
    BuildContext? dialogContext, {
    String? listFilter,
  }) async {
    if (!mounted) return;
    final host = (dialogContext != null && dialogContext.mounted)
        ? dialogContext
        : context;
    if (!host.mounted) return;

    SharedPreferences? prefs;
    List<String> savedEmails = const [];
    try {
      prefs = await SharedPreferences.getInstance();
      savedEmails = prefs.getStringList('saved_emails') ?? [];
    } catch (e) {
      debugPrint('Email prefs load failed: $e');
    }
    if (!mounted || !host.mounted) return;

    String? selectedEmail;
    String newEmail = '';
    bool isSending = false;
    final emailController = TextEditingController();
    final s = context.sRead;

    try {
    await showAppDialog(
      context: host,
      barrierDismissible: false,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Text(
                s.sendReport,
                style: AppFonts.poppins(fontWeight: FontWeight.bold, fontSize: 18),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (savedEmails.isNotEmpty) ...[
                      Text(
                        s.savedEmails,
                        style: AppFonts.poppins(fontWeight: FontWeight.w600, fontSize: 13, color: Colors.grey[700]),
                      ),
                      const SizedBox(height: 6),
                      // Column, not a shrink-wrapped ListView: AlertDialog
                      // measures intrinsic size, and a viewport cannot.
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final email in savedEmails)
                            InkWell(
                              onTap: isSending
                                  ? null
                                  : () {
                                      setDialogState(() {
                                        selectedEmail = email;
                                        newEmail = email;
                                        emailController.value = TextEditingValue(
                                          text: email,
                                          selection: TextSelection.collapsed(
                                            offset: email.length,
                                          ),
                                        );
                                      });
                                    },
                              child: Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
                                color: selectedEmail == email
                                    ? Colors.grey[200]
                                    : Colors.transparent,
                                child: Text(
                                  email,
                                  style: AppFonts.poppins(fontSize: 13),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                    TextField(
                      controller: emailController,
                      enabled: !isSending,
                      decoration: InputDecoration(
                        labelText: s.enterEmailAddress,
                        labelStyle: AppFonts.poppins(fontSize: 13),
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (val) {
                        newEmail = val;
                      },
                      style: AppFonts.poppins(fontSize: 13),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isSending
                      ? null
                      : () {
                          Navigator.pop(context);
                        },
                  child: Text(s.cancel, style: AppFonts.poppins(color: Colors.grey[600])),
                ),
                ElevatedButton(
                  onPressed: isSending
                      ? null
                      : () async {
                          final typedEmail = emailController.text.trim();
                          final emailToSend = typedEmail.isNotEmpty ? typedEmail : (selectedEmail ?? '').trim();
                          if (emailToSend.isEmpty) {
                            _showToast(s.pleaseEnterOrSelectEmail, messengerContext: host);
                            return;
                          }
                          
                          // Simple regex validation
                          final emailRegex = RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$');
                          if (!emailRegex.hasMatch(emailToSend)) {
                            _showToast(s.pleaseEnterValidEmail, messengerContext: host);
                            return;
                          }

                          final navigator = Navigator.of(context);
                          setDialogState(() {
                            isSending = true;
                          });

                          try {
                            // 1. Save email if new
                            if (newEmail.trim().isNotEmpty &&
                                !savedEmails.contains(newEmail.trim())) {
                              savedEmails = [...savedEmails, newEmail.trim()];
                              final store = prefs ?? await SharedPreferences.getInstance();
                              await store.setStringList('saved_emails', savedEmails);
                            }

                            // Let the sending spinner paint before CSV work.
                            await Future<void>.delayed(Duration.zero);
                            final csvString = await _generateCsvString(
                              listFilter: listFilter,
                            );
                            final reportFilter =
                                (listFilter ?? _selectedMenu).trim().toUpperCase();
                            final reportName = reportFilter == 'MATCHED'
                                ? 'match_scan_report.csv'
                                : reportFilter == 'UNMATCHED'
                                    ? 'unmatch_scan_report.csv'
                                    : 'all_scan_report.csv';
                            final tempDir = await getTemporaryDirectory();
                            final file = File('${tempDir.path}/$reportName');
                            await file.writeAsString(csvString);

                            // 3. Send email via Hostinger
                            final success = await EmailService.sendEmailWithAttachment(
                              toEmails: [emailToSend],
                              subject: s.inventoryScanReportSubject,
                              bodyHtml: s.reportEmailBody,
                              attachments: {reportName: file},
                            );

                            if (success) {
                              _showToast(s.reportSentTo(emailToSend), messengerContext: host);
                            } else {
                              _showToast(s.failedToSendEmail, messengerContext: host);
                            }
                            navigator.pop();
                          } catch (e) {
                            _showToast(
                              UserFacingError.isNetwork(e)
                                  ? s.noInternetConnection
                                  : s.failedWithMessage(UserFacingError.of(e)),
                              messengerContext: host,
                            );
                            setDialogState(() {
                              isSending = false;
                            });
                          }
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF5231A7),
                  ),
                  child: isSending
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                        )
                      : Text(s.send, style: AppFonts.poppins(color: Colors.white)),
                ),
              ],
            );
          },
        );
      },
    );
    } catch (e) {
      debugPrint('Email dialog failed: $e');
      if (mounted) {
        _showToast(UserFacingError.isNetwork(e)
            ? s.noInternetConnection
            : s.failedWithMessage(UserFacingError.of(e)));
      }
    } finally {
      emailController.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.s;
    _ensureDisplayCache();
    final filteredItems = _cachedFilteredItems!;
    final groupedBuckets = _cachedGroupedBuckets!;

    final menuMatchedCount = _cachedMatchedCount;
    final menuUnmatchedCount = _cachedTotalCount - menuMatchedCount;
    final totalCount = _visibleTotalCount;
    final matchedCount = _visibleMatchedCount;
    final unmatchedCount = totalCount - matchedCount;
    final totalGrossWt = _visibleGrossWt;
    final totalMatchedWt = _visibleMatchedWt;
    final totalUnmatchedWt = totalGrossWt - totalMatchedWt;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        final shouldPop = await _handleBackPress();
        if (shouldPop) {
          navigator.pop();
        }
      },
      child: Scaffold(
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
                  final navigator = Navigator.of(context);
                  if (await _handleBackPress()) {
                    navigator.pop();
                  }
                },
              ),
              title: _showSearchInput
                  ? TextField(
                      controller: _searchController,
                      style: AppFonts.poppins(color: Colors.white, fontSize: 16),
                      decoration: InputDecoration(
                        hintText: s.searchProductRfidEpc,
                        hintStyle: AppFonts.poppins(color: Colors.white60),
                        border: InputBorder.none,
                      ),
                      onChanged: (val) {
                        setState(() {
                          _searchQuery = val;
                        });
                        _scheduleCurrentScreenScanScope();
                      },
                      autofocus: true,
                    )
                  : Text(
                      _isFullStockCatalog
                          ? (_isMissingStocksMode ? s.scanMissingStocks : s.scanDisplay)
                          : (_filterValue.isNotEmpty
                              ? _filterValue.replaceAll('\u001F', ', ')
                              : s.inventory),
                      style: AppFonts.poppins(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
              actions: [
                if (_showSearchInput)
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () {
                      setState(() {
                        _showSearchInput = false;
                        _searchQuery = '';
                        _searchController.clear();
                      });
                      _applyCurrentScreenScanScope();
                    },
                  )
                else ...[
                  if (_canPrintInventoryReport)
                    IconButton(
                      tooltip: s.printReport,
                      icon: _isPrinting
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.print, color: Colors.white),
                      onPressed: _isPrinting ? null : _printInventoryReport,
                    ),
                  // White counter box showing selected power (1-30), same as Delivery Challan.
                  PopupMenuButton<int>(
                    tooltip: s.rfidPower,
                    color: Colors.white,
                    constraints: const BoxConstraints(maxHeight: 320, minWidth: 60),
                    onSelected: (val) {
                      setState(() => _selectedPower = val);
                      _rfidService.setPower(val);
                      context.read<PrefService>().savePower(PrefService.keyInventoryCount, val);
                    },
                    itemBuilder: (context) => List.generate(30, (i) => i + 1)
                        .map((p) => PopupMenuItem<int>(
                              value: p,
                              height: 36,
                              child: Text('$p', style: AppFonts.poppins(fontSize: 14)),
                            ))
                        .toList(),
                    child: Container(
                      width: 32,
                      height: 32,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        '$_selectedPower',
                        style: AppFonts.poppins(
                          color: Colors.red,
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                  if (_showsStockTakingFilter)
                    IconButton(
                      tooltip: s.filter,
                      icon: Icon(
                        _stockTakingDate != null
                            ? Icons.filter_alt
                            : Icons.filter_alt_outlined,
                        color: Colors.white,
                      ),
                      onPressed: () => unawaited(_showStockTakingFilterPopup()),
                    ),
                  const SizedBox(width: 4),
                ]
              ],
            ),
          ),
        ),
        body: Stack(
          children: [
            Column(
              children: [
                // Horizontal category dropdown filters (Category, Product, Design)
                _buildLevelFilters(),
                _buildStockTakingTitle(),

                // Table Header row matching Compose dark grey
                _buildTableHeader(),

                // Scrollable group or details list
                Expanded(
                  child: _buildMainList(filteredItems, groupedBuckets),
                ),

                // Scanned summary info row matching compose
                _buildSummaryRow(
                  totalCount: totalCount,
                  matchedCount: matchedCount,
                  unmatchedCount: unmatchedCount,
                  totalGrossWt: totalGrossWt,
                  totalMatchedWt: totalMatchedWt,
                  totalUnmatchedWt: totalUnmatchedWt,
                ),

                // Bottom actions buttons matching ScanBottomBarInventory
                _buildBottomBar(),
              ],
            ),

            if (_showMenu)
              ScanDisplayListMenuOverlay(
                matchedCount: menuMatchedCount,
                unmatchedCount: menuUnmatchedCount,
                unlabelledCount: 0,
                unlabelledEnabled: false,
                onDismiss: () => setState(() => _showMenu = false),
                onMatched: () {
                  setState(() {
                    if (_dateListActive) {
                      _dateShowMatched = true;
                      _dateShowUnmatched = false;
                    }
                    _selectedMenu = 'MATCHED';
                    _currentLevel = 'DesignItems';
                    _showMenu = false;
                  });
                },
                onUnmatched: () {
                  setState(() {
                    if (_dateListActive) {
                      _dateShowMatched = false;
                      _dateShowUnmatched = true;
                    }
                    _selectedMenu = 'UNMATCHED';
                    _currentLevel = 'DesignItems';
                    _showMenu = false;
                  });
                },
                onUnlabelled: () {
                  setState(() {
                    _selectedMenu = 'UNLABELLED';
                    _currentLevel = 'DesignItems';
                    _showMenu = false;
                  });
                },
                onResumeScan: () {
                  setState(() => _showMenu = false);
                  _resumeScan();
                },
                onSearchUnmatched: () {
                  unawaited(_openSearchUnmatched());
                },
                showUploadedList:
                    context.read<PrefService>().isUploadedListLoginUser(),
                onUploadedList: () {
                  setState(() => _showMenu = false);
                  Navigator.pushNamed(
                    context,
                    '/search',
                    arguments: {'listKey': 'uploadedList'},
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildMainList(
    List<ScannedBulkItem> filteredItems,
    List<_GroupBucket> groupedBuckets,
  ) {
    if (_isLoadingItems && !_hasCatalog) {
      return const Center(
        child: CircularProgressIndicator(color: Color(0xFF5231A7)),
      );
    }

    if (!_hasCatalog &&
        _unlabelledEpcs.isEmpty &&
        !_isLoadingItems) {
      return _buildEmptyState();
    }

    final showLoaderOverlay =
        (_isLoadingItems || _isSaving) && _hasCatalog;
    if (_showBothDateLists &&
        (_currentLevel == 'DesignItems' || _selectedMenu != 'UNLABELLED')) {
      return _buildBothDateLists(filteredItems, showLoaderOverlay);
    }

    return Stack(
      children: [
        ListView.builder(
          itemCount: _currentLevel == 'DesignItems' || _selectedMenu == 'UNLABELLED'
              ? filteredItems.length
              : groupedBuckets.length,
          itemBuilder: (context, index) {
            if (_sqlCatalog &&
                (_currentLevel == 'DesignItems' || _selectedMenu == 'UNLABELLED') &&
                index >= filteredItems.length - 12) {
              unawaited(_loadMoreSqlItems());
            }
            if (_currentLevel == 'DesignItems' || _selectedMenu == 'UNLABELLED') {
              final item = filteredItems[index];
              return _buildDesignItemRow(item);
            } else {
              return _buildGroupRow(groupedBuckets[index]);
            }
          },
        ),
        if (showLoaderOverlay)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.white.withValues(alpha: 0.55),
                child: const Center(
                  child: CircularProgressIndicator(color: Color(0xFF5231A7)),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildBothDateLists(
    List<ScannedBulkItem> items,
    bool showLoaderOverlay,
  ) {
    final date = _stockTakingDate;
    final matched =
        _cachedDateMatched.isEmpty && _cachedDateUnmatched.isEmpty
            ? items.where((i) => i.currentScannedStatus == 'Matched').toList()
            : _cachedDateMatched;
    final unmatched =
        _cachedDateMatched.isEmpty && _cachedDateUnmatched.isEmpty
            ? items.where((i) => i.currentScannedStatus != 'Matched').toList()
            : _cachedDateUnmatched;
    final matchedBody = matched.isEmpty ? 1 : matched.length;
    final unmatchedBody = unmatched.isEmpty ? 1 : unmatched.length;
    final itemCount = 2 + matchedBody + unmatchedBody;
    return Stack(
      children: [
        ListView.builder(
          itemCount: itemCount,
          itemBuilder: (context, index) {
            if (index == 0) {
              return date == null
                  ? const SizedBox.shrink()
                  : _dateTitleBar(context.s.match, date);
            }
            var i = index - 1;
            if (matched.isEmpty) {
              if (i == 0) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  child: Text(
                    context.s.noItems,
                    style: AppFonts.poppins(fontSize: 13, color: Colors.grey[600]),
                  ),
                );
              }
              i -= 1;
            } else if (i < matched.length) {
              return _buildDesignItemRow(matched[i]);
            } else {
              i -= matched.length;
            }
            if (i == 0) {
              return date == null
                  ? const SizedBox.shrink()
                  : _dateTitleBar(context.s.unmatch, date);
            }
            i -= 1;
            if (unmatched.isEmpty) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Text(
                  context.s.noItems,
                  style: AppFonts.poppins(fontSize: 13, color: Colors.grey[600]),
                ),
              );
            }
            return _buildDesignItemRow(unmatched[i]);
          },
        ),
        if (showLoaderOverlay)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.white.withValues(alpha: 0.55),
                child: const Center(
                  child: CircularProgressIndicator(color: Color(0xFF5231A7)),
                ),
              ),
            ),
          ),
      ],
    );
  }

  bool get _showBothDateLists =>
      _dateListActive && _dateShowMatched && _dateShowUnmatched;

  void _applyDateViewMode() {
    if (_dateShowMatched && _dateShowUnmatched) {
      _selectedMenu = 'ALL';
    } else if (_dateShowUnmatched) {
      _selectedMenu = 'UNMATCHED';
    } else {
      _selectedMenu = 'MATCHED';
    }
    _currentLevel = 'DesignItems';
    _showMenu = false;
  }

  Widget _buildStockTakingTitle() {
    final date = _stockTakingDate;
    if (!_showsStockTakingFilter || date == null || _showBothDateLists) {
      return const SizedBox.shrink();
    }
    final s = context.s;
    final status = _dateShowUnmatched ? s.unmatch : s.match;
    return _dateTitleBar(status, date);
  }

  Widget _dateTitleBar(String status, DateTime date) {
    final dateLabel = DateFormat('dd-MM-yyyy').format(date);
    return Container(
      width: double.infinity,
      color: const Color(0xFFF4F0FA),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Text(
        '$status  •  $dateLabel',
        style: AppFonts.poppins(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: const Color(0xFF5231A7),
        ),
      ),
    );
  }

  Future<void> _showStockTakingFilterPopup() async {
    final s = context.sRead;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    var showMatch = _stockTakingDate != null ? _dateShowMatched : true;
    var showUnmatch = _stockTakingDate != null ? _dateShowUnmatched : true;
    var date = _stockTakingDate ?? today;
    final canClear = _stockTakingDate != null;

    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      useRootNavigator: true,
      barrierColor: const Color(0x8A000000),
      transitionDuration: Duration.zero,
      pageBuilder: (ctx, _, __) {
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            final dateLabel = DateFormat('dd-MM-yyyy').format(date);
            return Center(
              child: AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              title: Text(
                s.filter,
                style: AppFonts.poppins(fontWeight: FontWeight.w600, fontSize: 16),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CheckboxListTile(
                    value: showMatch,
                    activeColor: const Color(0xFF5231A7),
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(s.match, style: AppFonts.poppins(fontSize: 14)),
                    onChanged: (value) => setLocal(() => showMatch = value ?? false),
                  ),
                  CheckboxListTile(
                    value: showUnmatch,
                    activeColor: const Color(0xFF5231A7),
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(s.unmatch, style: AppFonts.poppins(fontSize: 14)),
                    onChanged: (value) => setLocal(() => showUnmatch = value ?? false),
                  ),
                  const SizedBox(height: 4),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.calendar_today, color: Color(0xFF5231A7)),
                    title: Text(s.date, style: AppFonts.poppins(fontSize: 13)),
                    subtitle: Text(
                      dateLabel,
                      style: AppFonts.poppins(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                    onTap: () async {
                      final picked = await showDatePicker(
                        context: ctx,
                        initialDate: date.isAfter(today) ? today : date,
                        firstDate: DateTime(2020),
                        lastDate: today,
                      );
                      if (picked == null) return;
                      setLocal(() {
                        date = DateTime(picked.year, picked.month, picked.day);
                      });
                    },
                  ),
                ],
              ),
              actions: [
                if (canClear)
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, 'clear'),
                    child: Text(s.clearBtn, style: AppFonts.poppins(color: Colors.grey[700])),
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(s.cancel, style: AppFonts.poppins(color: Colors.grey[700])),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF5231A7),
                  ),
                  onPressed: (!showMatch && !showUnmatch)
                      ? null
                      : () => Navigator.pop(ctx, 'filter'),
                  child: Text(s.filter, style: AppFonts.poppins(color: Colors.white)),
                ),
              ],
            ),
            );
          },
        );
      },
    );
    if (!mounted || action == null) return;
    if (action == 'clear') {
      await _clearStockTakingDate();
      return;
    }
    final pref = context.read<PrefService>();
    int? branchId;
    int? counterId;
    int? boxId;
    if (!pref.isWholesaleLoginUser()) {
      if (_isScanBranch) {
        final assigned = _readPersistedAssignedBranches(pref);
        var opId = _branchIdFromScanBranchOperation(assigned);
        if (opId <= 0) {
          opId = await _resolveScanBranchIdFromMaster();
        }
        if (!mounted) return;
        if (opId <= 0) {
          _showToast(s.pleaseSelectBranch);
          return;
        }
        _filterBranchId = opId;
        branchId = opId;
      } else if (_isScanCounter) {
        counterId = await _resolveSelectedCounterId();
        if (!mounted) return;
        if (counterId <= 0) {
          _showToast(s.pleaseSelectCounter);
          return;
        }
      } else if (_isScanBox) {
        boxId = await _resolveSelectedBoxId();
        if (!mounted) return;
        if (boxId <= 0) {
          _showToast(s.pleaseSelectBox);
          return;
        }
      } else if (_isScanDisplayHome) {
        final loginId = _loginBranchId();
        if (loginId <= 0) {
          _showToast(s.pleaseSelectBranch);
          return;
        }
        branchId = loginId;
      }
    }
    await _loadStockTakingDate(
      date,
      showMatched: showMatch,
      showUnmatched: showUnmatch,
      branchId: branchId,
      counterId: counterId,
      boxId: boxId,
    );
  }

  String _branchFilterLabel(
    List<BranchSelection> assigned,
    int id,
    AppStrings s,
  ) {
    for (final b in assigned) {
      if (b.id == id) {
        final n = b.name.trim();
        return n.isNotEmpty ? n : '$id';
      }
    }
    return s.pleaseSelectBranch;
  }

  List<BranchSelection> _uniqueAssignedBranches(List<BranchSelection> list) {
    final seen = <int>{};
    final out = <BranchSelection>[];
    for (final b in list) {
      if (b.id <= 0 || !seen.add(b.id)) continue;
      out.add(b);
    }
    return out;
  }

  int _assignedPermissionBranchCount(PrefService pref) {
    final named = parseBranchSelectionJson(pref.getAssignedBranchesJson());
    if (named.isEmpty) return 0;
    return _uniqueAssignedBranches(named).length;
  }

  List<BranchSelection> _readPersistedAssignedBranches(PrefService pref) {
    final named = parseBranchSelectionJson(pref.getAssignedBranchesJson());
    if (named.isNotEmpty) return _uniqueAssignedBranches(named);
    return [
      for (final id in pref.getBranchIds())
        if (id > 0) BranchSelection(id: id, name: ''),
    ];
  }

  Future<List<BranchSelection>> _loadAssignedFilterBranches() async {
    final pref = context.read<PrefService>();
    var assigned = await _fetchAssignedBranchesFromPermission();
    if (!mounted) return assigned;
    if (assigned.isEmpty) {
      assigned = _readPersistedAssignedBranches(pref);
    }
    if (assigned.isEmpty) {
      final loginId = _loginBranchId();
      if (loginId > 0) {
        final emp = context.read<DashboardViewModel>().employee;
        assigned = [
          BranchSelection(
            id: loginId,
            name: (emp?.defaultBranch ?? emp?.branchName ?? '').trim(),
          ),
        ];
      }
    }
    if (assigned.any((b) => b.name.trim().isEmpty)) {
      assigned = await _fillAssignedBranchNames(assigned);
    }
    if (assigned.isNotEmpty) {
      unawaited(pref.saveBranchIds(assigned.map((b) => b.id).toList()));
      unawaited(
        pref.saveAssignedBranchesJson(encodeBranchSelectionList(assigned)),
      );
    }
    return assigned;
  }

  Future<List<BranchSelection>> _fetchAssignedBranchesFromPermission() async {
    try {
      final emp = context.read<DashboardViewModel>().employee;
      final clientCode = emp?.clientCode ?? '';
      if (emp == null || clientCode.isEmpty) return [];
      final permissions =
          await context.read<ApiService>().getAllUserPermissionsAll(clientCode);
      if (!mounted) return [];
      UserPermission? current;
      for (final p in permissions) {
        if (p.userId == emp.id ||
            p.employeeId == (emp.employeeId ?? -1)) {
          current = p;
          break;
        }
      }
      return _uniqueAssignedBranches(
        parseBranchSelectionJson(current?.branchSelectionJson)
            .where((b) => b.id > 0)
            .toList(),
      );
    } catch (e) {
      debugPrint('Filter permission branches: $e');
      return [];
    }
  }

  Future<List<BranchSelection>> _fillAssignedBranchNames(
    List<BranchSelection> assigned,
  ) async {
    if (assigned.isEmpty) return assigned;
    final names = <int, String>{
      for (final b in assigned)
        if (b.name.trim().isNotEmpty) b.id: b.name.trim(),
    };
    for (final row in _scannedItems) {
      final id = row.branchId;
      if (id <= 0 || names.containsKey(id)) continue;
      final n = row.branchName.trim();
      if (n.isNotEmpty) names[id] = n;
    }
    try {
      final clientCode =
          context.read<DashboardViewModel>().employee?.clientCode ?? '';
      if (clientCode.isNotEmpty) {
        final rows = await context.read<ApiService>().getAllBranches(clientCode);
        if (!mounted) return assigned;
        for (final row in rows) {
          if (row is! Map) continue;
          final map = Map<String, dynamic>.from(row);
          final id = int.tryParse(
                '${map['Id'] ?? map['BranchId'] ?? map['id'] ?? ''}',
              ) ??
              0;
          if (id <= 0 || names.containsKey(id)) continue;
          final n = (map['BranchName'] ?? map['Name'] ?? map['branchName'] ?? '')
              .toString()
              .trim();
          if (n.isNotEmpty) names[id] = n;
        }
      }
    } catch (e) {
      debugPrint('Assigned branch names: $e');
    }
    return [
      for (final b in assigned)
        BranchSelection(id: b.id, name: names[b.id] ?? b.name),
    ];
  }

  Set<String> _scanFilterValueNames() {
    return _filterValue
        .split('\u001F')
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
  }

  int _firstItemIdForNames({
    required int Function(ScannedBulkItem row) idOf,
    required String Function(ScannedBulkItem row) nameOf,
  }) {
    final names = _scanFilterValueNames();
    for (final row in _scannedItems) {
      final id = idOf(row);
      if (id <= 0) continue;
      if (names.isEmpty || names.contains(nameOf(row).trim().toLowerCase())) {
        return id;
      }
    }
    return 0;
  }

  Future<int> _resolveSelectedCounterId() async {
    final fromItems = _firstItemIdForNames(
      idOf: (row) => row.counterId,
      nameOf: (row) => row.counterName,
    );
    if (fromItems > 0) return fromItems;
    return _resolveEntityIdFromDb('counter');
  }

  Future<int> _resolveSelectedBoxId() async {
    final fromItems = _firstItemIdForNames(
      idOf: (row) => row.boxId,
      nameOf: (row) => row.boxName,
    );
    if (fromItems > 0) return fromItems;
    return _resolveEntityIdFromDb('box');
  }

  Future<int> _resolveEntityIdFromDb(String type) async {
    final names = _filterValue
        .split('\u001F')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty);
    if (names.isEmpty) return 0;
    final db = context.read<DbService>();
    for (final name in names) {
      final id = await db.getEntityIdByName(type, name);
      if (id != null && id > 0) return id;
    }
    return 0;
  }

  int _branchIdFromScanBranchOperation(List<BranchSelection> assigned) {
    if (!_isScanBranch) return 0;
    if (_filterBranchId != null && _filterBranchId! > 0) return _filterBranchId!;
    final names = _scanFilterValueNames();
    if (names.isNotEmpty) {
      for (final b in assigned) {
        if (b.id > 0 && names.contains(b.name.trim().toLowerCase())) {
          return b.id;
        }
      }
    }
    for (final row in _scannedItems) {
      final id = row.branchId;
      if (id <= 0) continue;
      if (names.isEmpty || names.contains(row.branchName.trim().toLowerCase())) {
        return id;
      }
    }
    return 0;
  }

  Future<int> _resolveScanBranchIdFromMaster() async {
    final names = _scanFilterValueNames();
    if (names.isEmpty) return 0;
    try {
      final clientCode =
          context.read<DashboardViewModel>().employee?.clientCode ?? '';
      if (clientCode.isEmpty) return 0;
      final rows = await context.read<ApiService>().getAllBranches(clientCode);
      if (!mounted) return 0;
      final matched = <int>{};
      for (final row in rows) {
        if (row is! Map) continue;
        final map = Map<String, dynamic>.from(row);
        final n = (map['BranchName'] ?? map['Name'] ?? map['branchName'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        if (!names.contains(n)) continue;
        final id = int.tryParse(
              '${map['Id'] ?? map['BranchId'] ?? map['id'] ?? ''}',
            ) ??
            0;
        if (id > 0) matched.add(id);
      }
      if (matched.length == 1) return matched.first;
      if (matched.isNotEmpty) return matched.first;
    } catch (e) {
      debugPrint('Scan Branch id resolve: $e');
    }
    return 0;
  }

  int _defaultFilterBranchId(List<BranchSelection> assigned) {
    if (_filterBranchId != null &&
        assigned.any((b) => b.id == _filterBranchId)) {
      return _filterBranchId!;
    }
    if (_isScanBranch) {
      final fromOp = _branchIdFromScanBranchOperation(assigned);
      if (fromOp > 0) return fromOp;
    }
    final loginId = _loginBranchId();
    if (assigned.any((b) => b.id == loginId)) return loginId;
    if (assigned.length == 1) return assigned.first.id;
    return 0;
  }

  int _branchIdForStockTaking(
    List<BranchSelection> assigned, [
    int? selectedInDialog,
  ]) {
    if (selectedInDialog != null && selectedInDialog > 0) {
      return selectedInDialog;
    }
    if (_filterBranchId != null && _filterBranchId! > 0) {
      return _filterBranchId!;
    }
    if (_isScanBranch) {
      return _branchIdFromScanBranchOperation(assigned);
    }
    if (assigned.length == 1) return assigned.first.id;
    return _loginBranchId();
  }

  String _branchNameForId(List<BranchSelection> assigned, int id) {
    for (final b in assigned) {
      if (b.id == id && b.name.trim().isNotEmpty) return b.name.trim();
    }
    if (_isScanBranch) {
      final names = _filterValue
          .split('\u001F')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (names.length == 1) return names.first;
    }
    final emp = context.read<DashboardViewModel>().employee;
    return (emp?.defaultBranch ?? emp?.branchName ?? '').trim();
  }

  /// Branch id saved at login (`DefaultBranchId`).
  int _loginBranchId() {
    final pref = context.read<PrefService>();
    final saved = pref.getBranchId();
    if (saved > 0) return saved;
    return context.read<DashboardViewModel>().employee?.defaultBranchId ?? 0;
  }

  String _loginBranchName() {
    final emp = context.read<DashboardViewModel>().employee;
    return (emp?.defaultBranch ?? emp?.branchName ?? '').trim();
  }

  Future<String?> _resolveStockTakingBranchAddress({int? branchId}) async {
    final pref = context.read<PrefService>();
    final api = context.read<ApiService>();
    final clientCode =
        context.read<DashboardViewModel>().employee?.clientCode ?? '';
    var resolvedId = 0;
    var branchName = '';
    if (pref.isWholesaleLoginUser()) {
      if (branchId != null && branchId > 0) {
        final assigned = _readPersistedAssignedBranches(pref);
        resolvedId = branchId;
        branchName = _branchNameForId(assigned, resolvedId);
      } else {
        if (!await _ensureBranchCounterForWholesale()) return null;
        if (!mounted) return null;
        final loc = _sessionLocation;
        if (loc == null) return null;
        resolvedId = loc.branchId;
        branchName = loc.branchName.trim();
      }
    } else {
      final assigned = _readPersistedAssignedBranches(pref);
      resolvedId = _branchIdForStockTaking(assigned, branchId);
      if (resolvedId <= 0) {
        final emp = context.read<DashboardViewModel>().employee;
        resolvedId = pref.getBranchId();
        if (resolvedId <= 0) resolvedId = emp?.defaultBranchId ?? 0;
      }
      branchName = _branchNameForId(assigned, resolvedId);
    }
    final address = await api.resolveStockTakingBranchAddress(
      clientCode: clientCode,
      branchId: resolvedId,
      branchName: branchName,
    );
    if (!mounted) return null;
    if (address.isEmpty) {
      _showToast(context.sRead.pleaseSelectBranch);
      return null;
    }
    return address;
  }

  void _captureCatalogIfNeeded() {
    if (_catalogSnapshot != null) return;
    _catalogSnapshot = _ScanCatalogSnapshot(
      items: _scannedItems,
      matchedKeys: Set<String>.from(_matchedEpcSet),
      unlabelled: List<String>.from(_unlabelledEpcs),
      selectedMenu: _selectedMenu,
      currentLevel: _currentLevel,
      categories: List<String>.from(_selectedCategories),
      products: List<String>.from(_selectedProducts),
      designs: List<String>.from(_selectedDesigns),
      category: _selectedCategory,
      product: _selectedProduct,
      design: _selectedDesign,
      showResume: _showResumeOnScanButton,
    );
  }

  List<ScannedBulkItem> _rowsToScanned(
    List<dynamic> raw,
    String status,
    Set<String> seen,
  ) {
    final out = <ScannedBulkItem>[];
    for (final row in raw) {
      if (row is! Map) continue;
      final item = BulkItem.fromStockTaking(row);
      final identity = (item.epc.trim().isNotEmpty
              ? item.epc
              : (item.rfid.trim().isNotEmpty ? item.rfid : item.itemCode))
          .trim()
          .toUpperCase();
      if (identity.isEmpty || !seen.add(identity)) continue;
      out.add(ScannedBulkItem(item, status));
    }
    return out;
  }

  Future<List<ScannedBulkItem>> _rowsToScannedChunked(
    List<dynamic> raw,
    String status,
    Set<String> seen,
  ) async {
    final out = <ScannedBulkItem>[];
    const chunk = 2500;
    for (var i = 0; i < raw.length; i++) {
      final row = raw[i];
      if (row is Map) {
        final item = BulkItem.fromStockTaking(row);
        final identity = (item.epc.trim().isNotEmpty
                ? item.epc
                : (item.rfid.trim().isNotEmpty ? item.rfid : item.itemCode))
            .trim()
            .toUpperCase();
        if (identity.isNotEmpty && seen.add(identity)) {
          out.add(ScannedBulkItem(item, status));
        }
      }
      if (i > 0 && i % chunk == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return out;
      }
    }
    return out;
  }

  Future<void> _seedDateMatchesChunked(List<ScannedBulkItem> items) async {
    _matchedEpcSet.clear();
    _dateBaselineMatchedKeys.clear();
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item.currentScannedStatus == 'Matched') {
        for (final key in item.matchKeys) {
          _matchedEpcSet.add(key);
          _dateBaselineMatchedKeys.add(key);
        }
      }
      if (i > 0 && i % 800 == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!mounted) return;
      }
    }
  }

  void _installDateItems(
    List<ScannedBulkItem> scanned, {
    required bool showMatched,
    required bool showUnmatched,
  }) {
    var unmatched = 0;
    for (final item in scanned) {
      if (item.currentScannedStatus != 'Matched') unmatched++;
    }
    _epcToMasterIndex.clear();
    _filteredDbEpcSet = {};
    _dateListActive = true;
    setState(() {
      _scannedItems = scanned;
      _isLoadingItems = _largeCatalog;
      _lookupMapsReady = false;
      _unlabelledEpcs.clear();
      _unlabelledEpcSet.clear();
      _unlabelledItemCache.clear();
      _allUnmatchedCount = unmatched;
      _showResumeOnScanButton = false;
      _dateShowMatched = showMatched;
      _dateShowUnmatched = showUnmatched;
      _applyDateViewMode();
      _selectedCategories.clear();
      _selectedProducts.clear();
      _selectedDesigns.clear();
      _selectedCategory = null;
      _selectedProduct = null;
      _selectedDesign = null;
      if (!_largeCatalog) {
        _recalculateScopeCounts();
        _refreshDisplayCache(forceListRefresh: true);
      }
    });
    if (_largeCatalog) {
      unawaited(() async {
        await _rebuildDisplayCacheChunked();
        if (!mounted || _stockTakingDate == null) return;
        setState(() => _isLoadingItems = false);
      }());
    }
    scheduleMicrotask(() async {
      if (!mounted || _stockTakingDate == null) return;
      await _seedDateMatchesChunked(scanned);
      if (!mounted || _stockTakingDate == null) return;
      await _buildLookupMapsChunked();
      if (!mounted || _stockTakingDate == null) return;
      await _setFilteredItemsForScanChunked();
    });
  }

  Future<void> _loadStockTakingDate(
    DateTime day, {
    required bool showMatched,
    required bool showUnmatched,
    int? branchId,
    int? counterId,
    int? boxId,
  }) async {
    if (_isScanning || _scanStartInProgress) {
      await _stopScanning();
      if (!mounted) return;
      _scanEpoch++;
    }

    final clientCode =
        context.read<DashboardViewModel>().employee?.clientCode ?? '';
    if (clientCode.isEmpty) {
      _showToast(context.sRead.errorSessionExpired);
      return;
    }
    final keepLegacyBranch = PrefService.isWholesaleClientCode(clientCode);

    var stockBranchId = branchId ?? 0;
    var stockCounterId = counterId ?? 0;
    var stockBoxId = boxId ?? 0;
    if (!keepLegacyBranch) {
      if (_isScanCounter) {
        if (stockCounterId <= 0) {
          stockCounterId = await _resolveSelectedCounterId();
          if (!mounted) return;
        }
        if (stockCounterId <= 0) {
          _showToast(context.sRead.pleaseSelectCounter);
          return;
        }
      } else if (_isScanBox) {
        if (stockBoxId <= 0) {
          stockBoxId = await _resolveSelectedBoxId();
          if (!mounted) return;
        }
        if (stockBoxId <= 0) {
          _showToast(context.sRead.pleaseSelectBox);
          return;
        }
      } else if (_isScanDisplayHome) {
        if (stockBranchId <= 0) {
          stockBranchId = _loginBranchId();
        }
        if (stockBranchId <= 0) {
          _showToast(context.sRead.pleaseSelectBranch);
          return;
        }
      } else {
        if (stockBranchId <= 0) {
          final assigned =
              _readPersistedAssignedBranches(context.read<PrefService>());
          stockBranchId = _branchIdForStockTaking(assigned, branchId);
        }
        if (_isScanBranch && stockBranchId <= 0) {
          stockBranchId = await _resolveScanBranchIdFromMaster();
          if (!mounted) return;
        }
        if (stockBranchId <= 0) {
          _showToast(context.sRead.pleaseSelectBranch);
          return;
        }
      }
    }

    var branchAddress = '';
    if (keepLegacyBranch) {
      final address = await _resolveStockTakingBranchAddress(
        branchId: stockBranchId,
      );
      if (!mounted || address == null) return;
      branchAddress = address;
    }

    final req = ++_stockTakingReq;
    final previousDate = _stockTakingDate;
    setState(() {
      _stockTakingDate = day;
      _isLoadingItems = true;
    });

    try {
      final api = context.read<ApiService>();
      final dateStr = DateFormat('yyyy-MM-dd').format(day);
      List<dynamic> matchedRaw = const [];
      List<dynamic> unmatchedRaw = const [];
      if (keepLegacyBranch) {
        if (showMatched && showUnmatched) {
          final lists = await Future.wait([
            api.getStockTakingMatchedList(
              clientCode: clientCode,
              branchAddress: branchAddress,
              stockTakingDate: dateStr,
            ),
            api.getStockTakingUnmatchedList(
              clientCode: clientCode,
              branchAddress: branchAddress,
              stockTakingDate: dateStr,
            ),
          ]);
          matchedRaw = lists[0];
          unmatchedRaw = lists[1];
        } else if (showMatched) {
          matchedRaw = await api.getStockTakingMatchedList(
            clientCode: clientCode,
            branchAddress: branchAddress,
            stockTakingDate: dateStr,
          );
        } else {
          unmatchedRaw = await api.getStockTakingUnmatchedList(
            clientCode: clientCode,
            branchAddress: branchAddress,
            stockTakingDate: dateStr,
          );
        }
      } else {
        final scopeBranchId =
            (_isScanBranch || _isScanDisplayHome) ? stockBranchId : null;
        final scopeCounterId = _isScanCounter ? stockCounterId : null;
        final scopeBoxId = _isScanBox ? stockBoxId : null;
        if (showMatched && showUnmatched) {
          final lists = await Future.wait([
            api.getStockTakingMatchedListByBranchId(
              clientCode: clientCode,
              stockTakingDate: dateStr,
              branchId: scopeBranchId,
              counterId: scopeCounterId,
              boxId: scopeBoxId,
            ),
            api.getStockTakingUnmatchedListByBranchId(
              clientCode: clientCode,
              stockTakingDate: dateStr,
              branchId: scopeBranchId,
              counterId: scopeCounterId,
              boxId: scopeBoxId,
            ),
          ]);
          matchedRaw = lists[0];
          unmatchedRaw = lists[1];
        } else if (showMatched) {
          matchedRaw = await api.getStockTakingMatchedListByBranchId(
            clientCode: clientCode,
            stockTakingDate: dateStr,
            branchId: scopeBranchId,
            counterId: scopeCounterId,
            boxId: scopeBoxId,
          );
        } else {
          unmatchedRaw = await api.getStockTakingUnmatchedListByBranchId(
            clientCode: clientCode,
            stockTakingDate: dateStr,
            branchId: scopeBranchId,
            counterId: scopeCounterId,
            boxId: scopeBoxId,
          );
        }
      }
      if (!mounted || req != _stockTakingReq) return;

      final seen = <String>{};
      final scanned = <ScannedBulkItem>[
        ...await _rowsToScannedChunked(matchedRaw, 'Matched', seen),
      ];
      if (!mounted || req != _stockTakingReq) return;
      scanned.addAll(
        await _rowsToScannedChunked(unmatchedRaw, 'Unmatched', seen),
      );
      if (!mounted || req != _stockTakingReq) return;
      debugPrint(
        'Stock taking $dateStr matched=${matchedRaw.length} '
        'unmatched=${unmatchedRaw.length} shown=${scanned.length}',
      );
      _captureCatalogIfNeeded();
      _restoreSqlAfterDate = _sqlCatalog;
      _sqlCatalog = false;
      _installDateItems(
        scanned,
        showMatched: showMatched,
        showUnmatched: showUnmatched,
      );
    } catch (e) {
      if (!mounted || req != _stockTakingReq) return;
      debugPrint('Stock taking load failed: $e');
      setState(() {
        _stockTakingDate = previousDate;
        _isLoadingItems = false;
      });
      _showToast(context.sRead.errorLoadingData);
    }
  }

  Future<void> _clearStockTakingDate() async {
    if (_stockTakingDate == null && _catalogSnapshot == null) return;
    _stockTakingReq++;
    if (_isScanning || _scanStartInProgress) {
      await _stopScanning();
      if (!mounted) return;
      _scanEpoch++;
    }

    final snap = _catalogSnapshot;
    _catalogSnapshot = null;
    _stockTakingDate = null;
    _dateShowMatched = false;
    _dateShowUnmatched = false;
    _cachedDateMatched = const [];
    _cachedDateUnmatched = const [];
    _dateBaselineMatchedKeys.clear();

    if (!_dateListActive) {
      _dateListActive = false;
      if (mounted) {
        setState(() => _isLoadingItems = false);
      }
      return;
    }
    _dateListActive = false;

    if (snap == null) {
      _matchedEpcSet.clear();
      await _loadItems();
      return;
    }

    if (_restoreSqlAfterDate || (_catalogCount > _sqlCatalogThreshold && snap.items.isEmpty)) {
      _restoreSqlAfterDate = false;
      final restoredKeys = Set<String>.from(snap.matchedKeys);
      final restoredMatched = Map<int, ScannedBulkItem>.from(_sqlMatchedById);
      await _loadSqlCatalog(_catalogCount);
      if (!mounted) return;
      _matchedEpcSet
        ..clear()
        ..addAll(restoredKeys);
      _sqlMatchedById
        ..clear()
        ..addAll(restoredMatched);
      setState(() {
        _selectedMenu = snap.selectedMenu;
        _currentLevel = snap.currentLevel;
        _showResumeOnScanButton = snap.showResume;
      });
      await _rebuildSqlDisplayCache();
      if (!mounted) return;
      setState(() {});
      return;
    }

    _matchedEpcSet
      ..clear()
      ..addAll(snap.matchedKeys);
    _epcToMasterIndex.clear();
    _filteredDbEpcSet = {};
    if (!mounted) return;
    setState(() {
      _scannedItems = snap.items;
      _unlabelledEpcs
        ..clear()
        ..addAll(snap.unlabelled);
      _unlabelledEpcSet
        ..clear()
        ..addAll(snap.unlabelled);
      _unlabelledItemCache.clear();
      _selectedMenu = snap.selectedMenu;
      _currentLevel = snap.currentLevel;
      _selectedCategories
        ..clear()
        ..addAll(snap.categories);
      _selectedProducts
        ..clear()
        ..addAll(snap.products);
      _selectedDesigns
        ..clear()
        ..addAll(snap.designs);
      _selectedCategory = snap.category;
      _selectedProduct = snap.product;
      _selectedDesign = snap.design;
      _showResumeOnScanButton = snap.showResume;
      _lookupMapsReady = false;
      _isLoadingItems = _largeCatalog;
      if (!_largeCatalog) {
        _syncItemStatusesFromMatchedSet();
        var unmatched = 0;
        for (final item in _scannedItems) {
          if (item.currentScannedStatus != 'Matched') unmatched++;
        }
        _allUnmatchedCount = unmatched;
        _recalculateScopeCounts();
        _refreshDisplayCache(forceListRefresh: true);
      }
    });
    scheduleMicrotask(() async {
      if (!mounted || _stockTakingDate != null) return;
      if (_largeCatalog) {
        await _syncItemStatusesFromMatchedSetChunked();
        if (!mounted || _stockTakingDate != null) return;
        var unmatched = 0;
        for (var i = 0; i < _scannedItems.length; i++) {
          if (_scannedItems[i].currentScannedStatus != 'Matched') unmatched++;
          if (i > 0 && i % 800 == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
            if (!mounted) return;
          }
        }
        _allUnmatchedCount = unmatched;
        await _rebuildDisplayCacheChunked();
        if (!mounted || _stockTakingDate != null) return;
        setState(() => _isLoadingItems = false);
      }
      await _buildLookupMapsChunked();
      if (!mounted || _stockTakingDate != null) return;
      await _setFilteredItemsForScanChunked();
    });
  }

  Widget _buildLevelFilters() {
    final s = context.s;
    final catLabel = _selectedCategories.isEmpty ? s.fieldCategory : _selectedCategories.join(', ');
    final prodLabel = _selectedProducts.isEmpty ? s.fieldProduct : _selectedProducts.join(', ');
    final designLabel = _selectedDesigns.isEmpty ? s.fieldDesign : _selectedDesigns.join(', ');

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _buildFilterButton(
            label: catLabel,
            onTap: () => unawaited(_openFilterSelectionDialog('Category')),
          ),
          _buildFilterButton(
            label: prodLabel,
            onTap: () => unawaited(_openFilterSelectionDialog('Product')),
          ),
          _buildFilterButton(
            label: designLabel,
            onTap: () => unawaited(_openFilterSelectionDialog('Design')),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterButton({required String label, required VoidCallback onTap}) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4.0),
        child: Container(
          height: 38,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF3053F0), Color(0xFFE82E5A)],
            ),
            borderRadius: BorderRadius.circular(6),
          ),
          padding: const EdgeInsets.all(1), // Border width
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(5),
            ),
            child: TextButton(
              onPressed: onTap,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppFonts.poppins(
                  fontSize: 12,
                  color: Colors.grey[800],
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openFilterSelectionDialog(String filterType) async {
    final s = context.sRead;
    List<String> items = [];
    List<String> selected = [];

    late final List<String> allCategories;
    late final List<String> allProducts;
    late final List<String> allDesigns;
    if (_sqlCatalog) {
      allCategories = await _db.getScanDisplayDistinctLabels(
        level: 'Category',
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        useProductTitleNames: _useProductTitle,
      );
      allProducts = await _db.getScanDisplayDistinctLabels(
        level: 'Product',
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        categories: List<String>.from(_selectedCategories),
        useProductTitleNames: _useProductTitle,
      );
      allDesigns = await _db.getScanDisplayDistinctLabels(
        level: 'Design',
        filterType: _sqlFilterType,
        filterValue: _sqlFilterValue,
        categories: List<String>.from(_selectedCategories),
        products: List<String>.from(_selectedProducts),
        useProductTitleNames: _useProductTitle,
      );
      if (!mounted) return;
    } else {
      allCategories = _scannedItems
          .map((i) => _inventoryGroupLabel(i.category))
          .toSet()
          .toList();

      allProducts = _scannedItems
          .where((i) =>
              _selectedCategories.isEmpty ||
              _selectedCategories.contains(_inventoryGroupLabel(i.category)))
          .map((i) => _inventoryGroupLabel(_shownProductName(i)))
          .toSet()
          .toList();

      allDesigns = _scannedItems
          .where((i) =>
              _selectedCategories.isEmpty ||
              _selectedCategories.contains(_inventoryGroupLabel(i.category)))
          .where((i) =>
              _selectedProducts.isEmpty ||
              _selectedProducts.contains(_inventoryGroupLabel(_shownProductName(i))))
          .map((i) => _inventoryGroupLabel(i.design))
          .toSet()
          .toList();
    }

    if (filterType == 'Category') {
      items = allCategories;
      selected = List.from(_selectedCategories);
    } else if (filterType == 'Product') {
      items = allProducts;
      selected = List.from(_selectedProducts);
    } else if (filterType == 'Design') {
      items = allDesigns;
      selected = List.from(_selectedDesigns);
    }
    items.sort(_alphaCompare);

    final filterTypeLocal = filterType == 'Category'
        ? s.fieldCategory
        : (filterType == 'Product' ? s.fieldProduct : s.fieldDesign);

    showAppDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final allSelected =
                items.isNotEmpty && selected.length == items.length;

            void toggleSelectAll(bool? checked) {
              setDialogState(() {
                if (checked == true) {
                  selected
                    ..clear()
                    ..addAll(items);
                } else {
                  selected.clear();
                }
              });
            }

            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              title: Text(
                s.selectFilterType(filterTypeLocal),
                style: AppFonts.poppins(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: Colors.black87,
                ),
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Select All — same idea as Inventory Counter/Box multi-select.
                    InkWell(
                      onTap: () => toggleSelectAll(!allSelected),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6.0),
                        child: Row(
                          children: [
                            SizedBox(
                              height: 24,
                              width: 24,
                              child: Checkbox(
                                activeColor: const Color(0xFF3053F0),
                                value: allSelected,
                                onChanged: toggleSelectAll,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                s.selectAll,
                                style: AppFonts.poppins(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.grey[800],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Divider(height: 1),
                    Container(
                      constraints: const BoxConstraints(maxHeight: 200),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: items.length,
                        itemBuilder: (context, idx) {
                          final item = items[idx];
                          final isChecked = selected.contains(item);
                          return InkWell(
                            onTap: () {
                              setDialogState(() {
                                if (isChecked) {
                                  selected.remove(item);
                                } else {
                                  selected.add(item);
                                }
                              });
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6.0),
                              child: Row(
                                children: [
                                  SizedBox(
                                    height: 24,
                                    width: 24,
                                    child: Checkbox(
                                      activeColor: const Color(0xFF3053F0),
                                      value: isChecked,
                                      onChanged: (val) {
                                        setDialogState(() {
                                          if (val == true) {
                                            if (!selected.contains(item)) {
                                              selected.add(item);
                                            }
                                          } else {
                                            selected.remove(item);
                                          }
                                        });
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      item,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppFonts.poppins(
                                        fontSize: 13,
                                        color: Colors.grey[800],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(
                            s.cancel.toUpperCase(),
                            style: AppFonts.poppins(
                              color: const Color(0xFFE82E5A),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        ElevatedButton(
                          onPressed: () {
                            setState(() {
                              if (filterType == 'Category') {
                                _selectedCategories
                                  ..clear()
                                  ..addAll(selected);
                                _selectedProducts.clear();
                                _selectedDesigns.clear();
                                _selectedProduct = null;
                                _selectedDesign = null;
                                _currentLevel = 'Product';
                                _selectedCategory = _selectedCategories.isNotEmpty
                                    ? _selectedCategories.first
                                    : null;
                              } else if (filterType == 'Product') {
                                _selectedProducts
                                  ..clear()
                                  ..addAll(selected);
                                _selectedDesigns.clear();
                                _selectedDesign = null;
                                _currentLevel = 'Design';
                                _selectedProduct = _selectedProducts.isNotEmpty
                                    ? _selectedProducts.first
                                    : null;
                              } else if (filterType == 'Design') {
                                _selectedDesigns
                                  ..clear()
                                  ..addAll(selected);
                                _currentLevel = 'DesignItems';
                                _selectedDesign = _selectedDesigns.isNotEmpty
                                    ? _selectedDesigns.first
                                    : null;
                              }
                            });
                            if (_largeCatalog) {
                              _applyCurrentScreenScanScope();
                              _scheduleLargeDisplayRefresh();
                            } else {
                              _recalculateScopeCounts();
                              _setFilteredItemsForScan();
                              _refreshDisplayCache(forceListRefresh: true);
                            }
                            Navigator.pop(context);
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF3053F0),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          child: Text(
                            s.ok,
                            style: AppFonts.poppins(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Pixel-stable Scan Display columns so header, rows, and Total stay aligned
  /// on the gun. Category flexes; Qty / Gross Wt / M Qty / M Wt / Status are fixed.
  static const Map<int, TableColumnWidth> _groupColumnWidths = {
    0: FlexColumnWidth(1.2),
    1: FixedColumnWidth(34),
    2: FixedColumnWidth(60),
    3: FixedColumnWidth(42),
    4: FixedColumnWidth(46),
    5: FixedColumnWidth(52),
  };
  static const EdgeInsets _groupCellPad = EdgeInsets.symmetric(horizontal: 1, vertical: 6);

  Widget _groupTable(List<Widget> cells) {
    return Table(
      columnWidths: _groupColumnWidths,
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [TableRow(children: cells)],
    );
  }

  Widget _groupTextCell(
    String text, {
    required TextAlign align,
    required TextStyle style,
    bool fitHeader = false,
  }) {
    final alignment = align == TextAlign.center
        ? Alignment.center
        : (align == TextAlign.right ? Alignment.centerRight : Alignment.centerLeft);
    final label = Text(
      text,
      textAlign: align,
      maxLines: 1,
      overflow: fitHeader ? TextOverflow.visible : TextOverflow.ellipsis,
      softWrap: false,
      style: style,
    );
    return Padding(
      padding: _groupCellPad,
      child: fitHeader
          ? FittedBox(
              fit: BoxFit.scaleDown,
              alignment: alignment,
              child: label,
            )
          : label,
    );
  }

  Widget _groupIconCell(Widget child) {
    return Padding(
      padding: _groupCellPad,
      child: Center(child: child),
    );
  }

  TextStyle get _groupHeaderStyle => AppFonts.poppins(
        color: Colors.white,
        fontSize: 8.5,
        fontWeight: FontWeight.w600,
      );

  TextStyle get _groupBodyStyle => AppFonts.poppins(
        fontSize: 10.5,
        color: Colors.grey[800],
      );

  TextStyle get _groupNameStyle => AppFonts.poppins(
        fontSize: 10.5,
        color: Colors.black87,
      );

  TextStyle get _scanSummaryTextStyle => AppFonts.poppins(
        color: Colors.white,
        fontSize: 9.5,
        fontWeight: FontWeight.w600,
      );

  Widget _buildTableHeader() {
    final s = context.s;
    return Container(
      color: const Color(0xFF3B363E),
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 2),
      child: (_currentLevel == 'DesignItems' || _selectedMenu == 'UNLABELLED')
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  _buildHeaderCell(s.fieldDesign, 2.8),
                  _buildHeaderCell(s.rfidNo, 1.8),
                  _buildHeaderCell(ClientItemDisplay.header(context, s.itemcode), 1.7),
                  _buildHeaderCell(s.colGrossWt, 1.7),
                  _buildHeaderCell(s.status, 1.0, isCenter: true),
                ],
              ),
            )
          : _groupTable([
              _groupTextCell(
                _currentLevel == 'Category'
                    ? s.fieldCategory
                    : (_currentLevel == 'Product'
                        ? s.fieldProduct
                        : (_currentLevel == 'Design' ? s.fieldDesign : _currentLevel)),
                align: TextAlign.left,
                style: _groupHeaderStyle,
                fitHeader: true,
              ),
              _groupTextCell(s.qty, align: TextAlign.center, style: _groupHeaderStyle, fitHeader: true),
              _groupTextCell(s.colGrossWt, align: TextAlign.center, style: _groupHeaderStyle, fitHeader: true),
              _groupTextCell(s.mQty, align: TextAlign.center, style: _groupHeaderStyle, fitHeader: true),
              _groupTextCell(s.mWt, align: TextAlign.center, style: _groupHeaderStyle, fitHeader: true),
              _groupTextCell(s.status, align: TextAlign.center, style: _groupHeaderStyle, fitHeader: true),
            ]),
    );
  }

  Widget _buildHeaderCell(String text, double flex, {bool isCenter = false}) {
    return Expanded(
      flex: (flex * 10).toInt(),
      child: Text(
        text,
        style: AppFonts.poppins(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
        textAlign: isCenter ? TextAlign.center : TextAlign.start,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildGroupRow(_GroupBucket bucket) {
    final label = bucket.label;
    final qty = bucket.qty;
    final grossWt = bucket.totalWt;
    final mQty = bucket.matchedQty;
    final mWt = bucket.matchedWt;

    final isMatched = qty > 0 && mQty == qty;

    return InkWell(
      onTap: () {
        setState(() {
          if (_currentLevel == 'Category') {
            _selectedCategory = label;
            _selectedCategories
              ..clear()
              ..add(label);
            _selectedProducts.clear();
            _selectedDesigns.clear();
            _selectedProduct = null;
            _selectedDesign = null;
            _currentLevel = 'Product';
          } else if (_currentLevel == 'Product') {
            _selectedProduct = label;
            if (!_selectedProducts.contains(label)) {
              _selectedProducts.add(label);
            }
            _selectedDesigns.clear();
            _selectedDesign = null;
            _currentLevel = 'Design';
          } else if (_currentLevel == 'Design') {
            _selectedDesign = label;
            if (!_selectedDesigns.contains(label)) {
              _selectedDesigns.add(label);
            }
            _currentLevel = 'DesignItems';
          }
        });
        _applyCurrentScreenScanScope();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: Colors.grey[200]!)),
        ),
        child: _groupTable([
          _groupTextCell(label, align: TextAlign.left, style: _groupNameStyle),
          _groupTextCell('$qty', align: TextAlign.center, style: _groupBodyStyle),
          _groupTextCell(grossWt.toStringAsFixed(3), align: TextAlign.center, style: _groupBodyStyle),
          _groupTextCell('$mQty', align: TextAlign.center, style: _groupBodyStyle),
          _groupTextCell(mWt.toStringAsFixed(3), align: TextAlign.center, style: _groupBodyStyle),
          _groupIconCell(
            Icon(
              isMatched ? Icons.check_circle : Icons.cancel,
              color: isMatched ? Colors.green : Colors.red,
              size: 16,
            ),
          ),
        ]),
      ),
    );
  }

  Widget _buildDesignItemRow(ScannedBulkItem item) {
    final double grossWt = item.parsedGrossWt;
    final isMatched = item.currentScannedStatus == 'Matched';

    return InkWell(
      onTap: () => _showDetailsDialog(item.originalBulkItem),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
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
                  child: ProductImage.fromBulkItem(
                    item.originalBulkItem,
                    iconSize: 18,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 28,
              child: Text(
                item.design.isNotEmpty ? item.design : '-',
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
                item.originalBulkItem.mrp > 0
                    ? '${grossWt.toStringAsFixed(3)}\nMRP ${item.originalBulkItem.mrp}'
                    : grossWt.toStringAsFixed(3),
                style: AppFonts.poppins(fontSize: 10.5, color: Colors.grey[700]),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Expanded(
              flex: 10,
              child: Center(
                child: Icon(
                  isMatched ? Icons.check_circle : Icons.cancel,
                  color: isMatched ? Colors.green : Colors.red,
                  size: 18,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryRow({
    required int totalCount,
    required int matchedCount,
    required int unmatchedCount,
    required double totalGrossWt,
    required double totalMatchedWt,
    required double totalUnmatchedWt,
  }) {
    final s = context.s;
    final showDesignSummary = _currentLevel == 'DesignItems' ||
                              _selectedMenu == 'UNLABELLED' ||
                              _selectedMenu == 'MATCHED' ||
                              _selectedMenu == 'UNMATCHED';

    return Container(
      color: const Color(0xFF3B363E),
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 2),
      child: showDesignSummary
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _buildSummaryCell(s.total, 2),
                _buildSummaryCell('$totalCount', 2),
                Expanded(
                  flex: 20,
                  child: Container(
                    padding: const EdgeInsets.only(left: 10, top: 3, bottom: 3),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '${s.matchedItems[0]}:$matchedCount\n${s.unmatchedItems[0]}:$unmatchedCount',
                      style: AppFonts.poppins(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 10,
                        height: 1.1,
                      ),
                      maxLines: 2,
                    ),
                  ),
                ),
                _buildSummaryCell(totalGrossWt.toStringAsFixed(3), 2),
                _buildSummaryCell('', 1),
              ],
            )
          : _groupTable([
              _groupTextCell(s.total, align: TextAlign.left, style: _scanSummaryTextStyle),
              _groupTextCell('$totalCount', align: TextAlign.center, style: _scanSummaryTextStyle),
              _groupTextCell(totalGrossWt.toStringAsFixed(3), align: TextAlign.center, style: _scanSummaryTextStyle),
              _groupTextCell('$matchedCount', align: TextAlign.center, style: _scanSummaryTextStyle),
              _groupTextCell(totalMatchedWt.toStringAsFixed(3), align: TextAlign.center, style: _scanSummaryTextStyle),
              _groupIconCell(const SizedBox.shrink()),
            ]),
    );
  }

  Widget _buildSummaryCell(String text, double flex, {bool isCenter = false}) {
    return Expanded(
      flex: (flex * 10).toInt(),
      child: Container(
        padding: const EdgeInsets.only(left: 10, top: 3, bottom: 3),
        alignment: isCenter ? Alignment.center : Alignment.centerLeft,
        child: Text(
          text,
          style: AppFonts.poppins(
            color: Colors.white,
            fontSize: 10,
            fontWeight: FontWeight.bold,
          ),
          maxLines: 1,
          overflow: TextOverflow.clip,
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    return ScanBottomBarInventory(
      onSave: _saveScanResults,
      onList: () {
        setState(() {
          _showMenu = !_showMenu;
        });
      },
      onScan: _toggleScanning,
      onEmail: _openEmailReport,
      onReset: _resetScanning,
      isScanning: _isScanning,
      showResume: _showResumeOnScanButton,
      scanEnabled: !_isSaving,
    );
  }

  Widget _buildEmptyState() {
    final s = context.s;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.qr_code_scanner, size: 60, color: Colors.grey[400]),
          const SizedBox(height: 12),
          Text(
            s.noItemsFoundUnderScope,
            style: AppFonts.poppins(fontSize: 14, color: Colors.grey[600]),
          ),
        ],
      ),
    );
  }
}
