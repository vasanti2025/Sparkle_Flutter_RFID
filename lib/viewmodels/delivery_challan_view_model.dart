import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import '../models/bulk_item.dart';
import '../models/customer.dart';
import '../models/delivery_challan.dart';
import '../models/customer_tunch.dart';
import '../services/api_service.dart';
import '../services/db_service.dart';
import '../services/delivery_challan_list_cache.dart';
import '../services/label_stock_sync_service.dart';
import '../services/pref_service.dart';
import '../utils/delivery_challan_list_streamer.dart';

import '../utils/tag_scan_batcher.dart';
import '../utils/user_facing_error.dart';

class DeliveryChallanViewModel extends ChangeNotifier with LiveScanGate {
  final PrefService _prefService;
  final DbService _dbService;
  final ApiService _apiService;

  DeliveryChallanViewModel({
    required PrefService prefService,
    required DbService dbService,
    required ApiService apiService,
  })  : _prefService = prefService,
        _dbService = dbService,
        _apiService = apiService;

  String get baseUrl => _apiService.baseUrl;

  // Master Data States
  List<DeliveryChallanModel> _challans = [];
  List<DeliveryChallanModel> get challans => _challans;
  DateTime? _lastChallanListFetchAt;
  String? _listIdentity;
  String? _listFetchIdentity;
  int _listGeneration = 0;

  List<CustomerModel> _customers = [];
  List<CustomerModel> get customers => _customers;

  List<CustomerTunchModel> _customerTunchList = [];
  List<CustomerTunchModel> get customerTunchList => _customerTunchList;

  List<dynamic> _dailyRates = [];
  List<dynamic> get dailyRates => _dailyRates;

  List<dynamic> _branches = [];
  List<dynamic> get branches => _branches;

  // Active Challan State
  final List<ChallanDetailsModel> _productList = [];
  List<ChallanDetailsModel> get productList => _productList;

  CustomerModel? _selectedCustomer;
  CustomerModel? get selectedCustomer => _selectedCustomer;

  bool _isGstChecked = true;
  bool get isGstChecked => _isGstChecked;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  bool _isSaving = false;
  bool get isSaving => _isSaving;

  bool _isListLoading = false;
  bool get isListLoading => _isListLoading;

  Future<void>? _listFetchFuture;
  Future<void>? _fullCacheWrite;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  int _lastChallanNo = 0;
  int get lastChallanNo => _lastChallanNo;

  DeliveryChallanModel? _selectedChallan;
  DeliveryChallanModel? get selectedChallan => _selectedChallan;

  // Challan Header Fields
  String _selectedBranchId = '';
  String get selectedBranchId => _selectedBranchId;

  String _selectedBranchName = '';
  String get selectedBranchName => _selectedBranchName;

  String _selectedDate = '';
  String get selectedDate => _selectedDate;

  String _selectedSalesmanName = '';
  String get selectedSalesmanName => _selectedSalesmanName;

  void setChallanFields({
    required String branchName,
    required String branchId,
    required String date,
    required String salesmanName,
  }) {
    _selectedBranchName = branchName;
    _selectedBranchId = branchId;
    _selectedDate = date;
    _selectedSalesmanName = salesmanName;

    // Bulk update all active items in the productList
    for (int i = 0; i < _productList.length; i++) {
      _productList[i] = _productList[i].copyWith(
        branchId: int.tryParse(branchId),
      );
    }
    notifyListeners();
  }

  // Load master data on startup/screen mount
  Future<void> loadMasterData() async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';

      // Customers first so add-screen name suggestions work even if rates fail.
      final rawCustomers = await _apiService.getAllCustomers(code);
      _customers = rawCustomers.map((c) => CustomerModel.fromJson(c as Map<String, dynamic>)).toList();
      notifyListeners();

      // Daily rates so RFID add can fill Rate / Making / Amount immediately.
      _dailyRates = await _apiService.getDailyRates(code);
      _refreshItemRates();
      notifyListeners();

      // 2. Load customer tunch settings
      final rawTunch = await _apiService.getAllCustomerTunch(code);
      _customerTunchList = rawTunch.map((t) => CustomerTunchModel.fromJson(t as Map<String, dynamic>)).toList();

      // 3. Load branches
      _branches = await _apiService.getAllBranches(code);

      // List screen loads challans. Fetching the full nested list here
      // crashed create/edit on large challan data.
      // 5. Fetch last challan number
      await fetchLastChallanNo();

      // Initialize challan header defaults
      final emp = _prefService.getEmployee();
      _selectedDate = DateFormat('yyyy-MM-dd').format(DateTime.now());
      _selectedSalesmanName = emp?.username ?? '';
      _selectedBranchId = (emp?.defaultBranchId ?? 0).toString();
      final defaultBranch = _branches.firstWhere((b) => (b['Id'] ?? 0).toString() == _selectedBranchId, orElse: () => null);
      if (defaultBranch != null) {
        _selectedBranchName = defaultBranch['BranchName']?.toString() ?? '';
      }
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  int _listBranchId() {
    return _prefService.getEmployee()?.branchNo ??
        _prefService.getEmployee()?.defaultBranchId ??
        _prefService.getBranchId();
  }

  String _currentListIdentity() {
    final emp = _prefService.getEmployee();
    return '${emp?.clientCode ?? ''}|${_listBranchId()}|${emp?.id ?? 0}';
  }

  void _bindListIdentity() {
    final identity = _currentListIdentity();
    if (_listIdentity == identity) return;
    final hadRows = _challans.isNotEmpty;
    _listIdentity = identity;
    _challans = [];
    _lastChallanListFetchAt = null;
    _errorMessage = null;
    _listGeneration++;
    if (hadRows) notifyListeners();
  }

  /// Drop previous-login list/draft so the next user never sees old challans.
  void resetForLogout() {
    _listGeneration++;
    _listIdentity = null;
    _listFetchIdentity = null;
    _challans = [];
    _customers = [];
    _customerTunchList = [];
    _dailyRates = [];
    _branches = [];
    _productList.clear();
    _selectedCustomer = null;
    _selectedChallan = null;
    _lastChallanListFetchAt = null;
    _lastChallanNo = 0;
    _errorMessage = null;
    _isLoading = false;
    _isSaving = false;
    _isListLoading = false;
    DeliveryChallanListCache.instance.clearMemory();
    notifyListeners();
  }

  /// Warm the list cache after login so Delivery Challan can open from disk.
  Future<void> prefetchChallanList() async {
    await loadChallanList();
    final inFlight = _listFetchFuture;
    if (inFlight != null) await inFlight;
  }

  Future<void> loadChallanList({bool forceNetwork = false}) async {
    _bindListIdentity();
    final identity = _listIdentity ?? _currentListIdentity();
    final code = _prefService.getEmployee()?.clientCode ?? '';
    final branchId = _listBranchId();

    // Paint memory/disk rows first so the list is visible before the network round-trip.
    if (_challans.isEmpty) {
      final memory = DeliveryChallanListCache.instance.readMemoryRows(code, branchId);
      if (memory != null && memory.isNotEmpty) {
        _challans = List<DeliveryChallanModel>.from(memory);
        notifyListeners();
      }
    }
    if (_challans.isEmpty) {
      final cached = await DeliveryChallanListCache.instance.loadRows(code, branchId);
      if (identity != _currentListIdentity()) return;
      if (cached.isNotEmpty) {
        _challans = cached;
        notifyListeners();
      }
    }

    unawaited(
      DeliveryChallanListCache.instance.discardOversizedLegacyListCache(
        code,
        branchId,
      ),
    );

    if (!forceNetwork &&
        _challans.isNotEmpty &&
        _lastChallanListFetchAt != null &&
        DateTime.now().difference(_lastChallanListFetchAt!) <
            const Duration(minutes: 2)) {
      return;
    }

    final hasCached = _challans.isNotEmpty;
    if (!hasCached) {
      _isListLoading = true;
      notifyListeners();
    }

    try {
      if (hasCached && !forceNetwork) {
        unawaited(fetchAllChallans());
        return;
      }
      await fetchAllChallans();
      if (identity == _currentListIdentity()) {
        _lastChallanListFetchAt = DateTime.now();
      }
    } finally {
      if (!hasCached || forceNetwork) {
        _isListLoading = false;
        notifyListeners();
      }
    }
  }

  // Reload challans only. Parse one object at a time and keep list rows light.
  Future<void> fetchAllChallans({String? cacheKey}) {
    final identity = _currentListIdentity();
    final inFlight = _listFetchFuture;
    if (inFlight != null && _listFetchIdentity == identity) return inFlight;
    final future = _fetchAllChallansImpl();
    _listFetchIdentity = identity;
    _listFetchFuture = future.whenComplete(() {
      if (identical(_listFetchFuture, future)) {
        _listFetchFuture = null;
        _listFetchIdentity = null;
      }
    });
    return _listFetchFuture!;
  }

  Future<void> _fetchAllChallansImpl() async {
    final generation = _listGeneration;
    final identity = _currentListIdentity();
    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final branchId = _listBranchId();
      final localBeforeFetch = List<DeliveryChallanModel>.from(_challans);
      final raw = await _apiService.getAllDeliveryChallansRaw(code, branchId);
      if (generation != _listGeneration || identity != _currentListIdentity()) {
        return;
      }
      final parsed = await DeliveryChallanListStreamer.parseListRows(raw);
      if (generation != _listGeneration || identity != _currentListIdentity()) {
        return;
      }
      if (parsed.rows.isEmpty &&
          raw.trim().isNotEmpty &&
          raw.trim() != '[]' &&
          raw.trim() != '{}') {
        if (_challans.isEmpty) {
          _errorMessage = 'Failed to load delivery challans';
        }
        notifyListeners();
        return;
      }
      final fetchedIds = parsed.rows.map((row) => row.id).toSet();
      var maxFetchedId = 0;
      for (final row in parsed.rows) {
        if (row.id > maxFetchedId) maxFetchedId = row.id;
      }
      final merged = List<DeliveryChallanModel>.from(parsed.rows);
      for (final local in localBeforeFetch) {
        if (local.id > maxFetchedId && !fetchedIds.contains(local.id)) {
          merged.add(local);
        }
      }
      merged.sort((a, b) => b.id.compareTo(a.id));
      _challans = merged;
      _lastChallanListFetchAt = DateTime.now();
      _isListLoading = false;
      notifyListeners();
      unawaited(DeliveryChallanListCache.instance.saveRows(code, branchId, merged));
      _fullCacheWrite = DeliveryChallanListCache.instance.saveRawJsonBatch(
        code,
        branchId,
        parsed.raw,
      );
      final write = _fullCacheWrite;
      if (write != null) unawaited(write);
    } catch (e) {
      if (generation != _listGeneration || identity != _currentListIdentity()) {
        return;
      }
      if (_challans.isEmpty) {
        _errorMessage = UserFacingError.of(e);
      }
    }
    if (generation == _listGeneration && identity == _currentListIdentity()) {
      _isListLoading = false;
      notifyListeners();
    }
  }

  /// Full challan for edit / PDF / Bluetooth. List rows do not keep item details.
  Future<DeliveryChallanModel> ensureFullChallan(DeliveryChallanModel challan) async {
    if (challan.challanDetails.isNotEmpty) return challan;
    final code = _prefService.getEmployee()?.clientCode ?? challan.clientCode;
    final branchId = _listBranchId();
    final pendingWrite = _fullCacheWrite;
    if (pendingWrite != null) {
      await pendingWrite;
    }
    var full = await DeliveryChallanListCache.instance.loadFullById(
      code,
      branchId,
      challan.id,
    );
    if (full != null && full.challanDetails.isNotEmpty) return full;
    await fetchAllChallans();
    final writeAfterFetch = _fullCacheWrite;
    if (writeAfterFetch != null) {
      await writeAfterFetch;
    }
    full = await DeliveryChallanListCache.instance.loadFullById(
      code,
      branchId,
      challan.id,
    );
    return full ?? challan;
  }

  int _maxChallanNoFromList() {
    var maxNo = _lastChallanNo;
    for (final challan in _challans) {
      final raw = (challan.challanNo ?? challan.invoiceNo ?? '').trim();
      final digits = raw.replaceAll(RegExp(r'[^0-9]'), '');
      final n = int.tryParse(digits) ?? 0;
      if (n > maxNo) maxNo = n;
    }
    return maxNo;
  }

  Map<String, dynamic> _unwrapSaveMap(Map response) {
    if (response['Id'] != null ||
        response['ChallanNo'] != null ||
        response['InvoiceNo'] != null) {
      return Map<String, dynamic>.from(response);
    }
    for (final key in ['Data', 'data', 'Result', 'result', 'Challan']) {
      final inner = response[key];
      if (inner is Map) return Map<String, dynamic>.from(inner);
    }
    return Map<String, dynamic>.from(response);
  }

  Future<void> _applySavedChallanLocally(Map<String, dynamic> response) async {
    _bindListIdentity();
    final map = _unwrapSaveMap(response);
    DeliveryChallanModel row;
    try {
      row = DeliveryChallanModel.fromListJson(map);
    } catch (_) {
      row = DeliveryChallanModel(
        id: int.tryParse(map['Id']?.toString() ?? '') ?? 0,
        customerId: _selectedCustomer?.id ?? 0,
        vendorId: 0,
        branchId: int.tryParse(_selectedBranchId) ?? _listBranchId(),
        clientCode: _prefService.getEmployee()?.clientCode ?? '',
        challanDetails: const [],
        payments: const [],
        challanNo: map['ChallanNo']?.toString() ?? map['InvoiceNo']?.toString(),
        invoiceNo: map['InvoiceNo']?.toString(),
        customerName:
            '${_selectedCustomer?.firstName ?? ''} ${_selectedCustomer?.lastName ?? ''}'
                .trim(),
        qty: _productList.length.toString(),
        createdOn: DateTime.now().toIso8601String(),
      );
    }
    if ((row.customerName ?? '').trim().isEmpty ||
        (row.challanNo ?? '').trim().isEmpty) {
      row = DeliveryChallanModel(
        id: row.id,
        createdOn: row.createdOn ?? DateTime.now().toIso8601String(),
        lastUpdated: row.lastUpdated,
        statusType: row.statusType,
        customerId: row.customerId == 0 ? (_selectedCustomer?.id ?? 0) : row.customerId,
        vendorId: row.vendorId,
        branchId: row.branchId == 0
            ? (int.tryParse(_selectedBranchId) ?? _listBranchId())
            : row.branchId,
        totalAmount: row.totalAmount,
        paymentMode: row.paymentMode,
        qty: row.qty ?? _productList.length.toString(),
        gst: row.gst,
        grossWt: row.grossWt,
        netWt: row.netWt,
        stoneWt: row.stoneWt,
        totalNetAmount: row.totalNetAmount,
        totalGSTAmount: row.totalGSTAmount,
        totalFineMetal: row.totalFineMetal,
        totalStoneWeight: row.totalStoneWeight,
        totalDiamondWeight: row.totalDiamondWeight,
        clientCode: row.clientCode.isNotEmpty
            ? row.clientCode
            : (_prefService.getEmployee()?.clientCode ?? ''),
        challanNo: (row.challanNo ?? '').trim().isNotEmpty
            ? row.challanNo
            : (row.invoiceNo ?? _lastChallanNo.toString()),
        invoiceNo: row.invoiceNo,
        challanDetails: const [],
        payments: const [],
        customerName: (row.customerName ?? '').trim().isNotEmpty
            ? row.customerName
            : '${_selectedCustomer?.firstName ?? ''} ${_selectedCustomer?.lastName ?? ''}'
                .trim(),
        customerMobile: row.customerMobile,
      );
    }

    final next = <DeliveryChallanModel>[row];
    for (final existing in _challans) {
      if (row.id != 0 && existing.id == row.id) continue;
      next.add(existing);
    }
    next.sort((a, b) => b.id.compareTo(a.id));
    _challans = next;

    final code = _prefService.getEmployee()?.clientCode ?? '';
    final branchId = _listBranchId();
    DeliveryChallanListCache.instance.putMemoryRows(code, branchId, _challans);
    unawaited(DeliveryChallanListCache.instance.saveRows(code, branchId, _challans));
    if (row.id != 0) {
      final fullMap = Map<String, dynamic>.from(map);
      if (fullMap['ChallanDetails'] is! List ||
          (fullMap['ChallanDetails'] as List).isEmpty) {
        fullMap['ChallanDetails'] =
            _productList.map((item) => item.toJson()).toList();
      }
      unawaited(
        DeliveryChallanListCache.instance.saveRawJsonById(
          code,
          branchId,
          row.id,
          jsonEncode(fullMap),
        ),
      );
    }
  }

  // Fetch last challan number
  Future<bool> fetchLastChallanNo() async {
    var fetched = false;
    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final branchId = _listBranchId();
      final res = await _apiService.getLastChallanNo(code, branchId);
      if (res != null) {
        final rawNo = res['LastChallanNo'];
        _lastChallanNo = rawNo is int
            ? rawNo
            : int.tryParse(rawNo?.toString() ?? '') ?? _lastChallanNo;
        fetched = true;
      }
    } catch (_) {
      // Keep the previous number. Resetting to 0 reused InvoiceNo 1.
    }
    if (_lastChallanNo <= 0) {
      final fromList = _maxChallanNoFromList();
      if (fromList > 0) _lastChallanNo = fromList;
    }
    notifyListeners();
    return fetched;
  }

  // Set selected customer
  void setSelectedCustomer(CustomerModel? customer) {
    _selectedCustomer = customer;
    notifyListeners();
  }

  // Set selected challan for editing
  Future<void> setSelectedChallan(DeliveryChallanModel? challan) async {
    final selected =
        challan == null ? null : await ensureFullChallan(challan);
    _selectedChallan = selected;
    if (selected != null) {
      _productList.clear();
      _productList.addAll(selected.challanDetails);
      // Try to find customer
      _selectedCustomer = _customers.firstWhere(
        (c) => c.id == selected.customerId,
        orElse: () => CustomerModel(
          id: selected.customerId,
          firstName: selected.customerName ?? '',
          lastName: '',
          clientCode: selected.clientCode,
        ),
      );
      _isGstChecked = selected.gstApplied?.toUpperCase() == 'TRUE';
    } else {
      clearChallan();
    }
    notifyListeners();
  }

  // Toggle GST checked state
  void setGstChecked(bool value) {
    _isGstChecked = value;
    notifyListeners();
  }

  // Add customer profile
  Future<bool> addCustomerProfile(Map<String, dynamic> req) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final result = await _apiService.addCustomer(req);
      if (result != null) {
        final code = _prefService.getEmployee()?.clientCode ?? '';
        final rawCustomers = await _apiService.getAllCustomers(code);
        _customers = rawCustomers.map((c) => CustomerModel.fromJson(c as Map<String, dynamic>)).toList();
        _isLoading = false;
        notifyListeners();
        return true;
      }
      _isLoading = false;
      notifyListeners();
      return false;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  double _parseMoney(String? raw) {
    if (raw == null || raw.isEmpty) return 0.0;
    final cleaned = raw.replaceAll('₹', '').replaceAll(',', '').replaceAll(' ', '').trim();
    return double.tryParse(cleaned) ?? 0.0;
  }

  bool _sameScanKey(String a, String b) {
    final x = a.trim().toUpperCase().replaceAll(' ', '');
    final y = b.trim().toUpperCase().replaceAll(' ', '');
    return x.isNotEmpty && y.isNotEmpty && x == y;
  }

  /// Unique labelled piece only. Empty TID/RFID must not match — that
  /// collapsed later RFID scans that share an item-code and under-counted
  /// Total Pcs and Total Amount.
  bool _isAlreadyAdded(BulkItem matched, {String scannedKey = ''}) {
    final scan = scannedKey.trim().toUpperCase().replaceAll(' ', '');
    final scannedTag = scan.isNotEmpty &&
        (_sameScanKey(matched.rfid, scan) ||
            _sameScanKey(matched.epc, scan) ||
            _sameScanKey(matched.tid, scan));

    return _productList.any((x) {
      if (scan.isNotEmpty &&
          (_sameScanKey(x.rfidCode, scan) ||
              _sameScanKey(x.tid, scan) ||
              _sameScanKey(x.tidNumber, scan))) {
        return true;
      }
      if (_sameScanKey(x.rfidCode, matched.rfid) ||
          _sameScanKey(x.rfidCode, matched.epc) ||
          _sameScanKey(x.tid, matched.tid) ||
          _sameScanKey(x.tidNumber, matched.tid)) {
        return true;
      }
      if (!scannedTag &&
          scan.isNotEmpty &&
          _sameScanKey(x.itemCode, scan) &&
          _sameScanKey(x.itemCode, matched.itemCode)) {
        return true;
      }
      return false;
    });
  }

  int linePcs(ChallanDetailsModel item) {
    final fromQty = int.tryParse(item.quantity.trim()) ?? 0;
    if (fromQty > 0) return fromQty;
    if (item.pcs > 0) return item.pcs;
    if (item.qty > 0) return item.qty;
    return 1;
  }

  double lineRate(ChallanDetailsModel item) {
    for (final v in [item.metalRate, item.ratePerGram, item.totayRate]) {
      final n = _parseMoney(v);
      if (n > 0) return n;
    }
    return 0.0;
  }

  double lineMaking(ChallanDetailsModel item) {
    for (final v in [item.makingCharg, item.makingFixedAmt, item.fixMaking]) {
      final n = _parseMoney(v);
      if (n > 0) return n;
    }
    return 0.0;
  }

  double lineAmount(ChallanDetailsModel item) {
    for (final v in [item.amount, item.itemAmount, item.totalItemAmount, item.mrp]) {
      final n = _parseMoney(v);
      if (n > 0) return n;
    }
    return 0.0;
  }

  int get totalPcs => _productList.fold(0, (sum, item) => sum + linePcs(item));

  double get totalRate => _productList.fold(0.0, (sum, item) => sum + lineRate(item));

  double get totalMaking => _productList.fold(0.0, (sum, item) => sum + lineMaking(item));

  // Pricing helper
  double _getRateForPurity(String purity, {int purityId = 0}) {
    if (_dailyRates.isEmpty) return 0.0;
    final want = purity.trim().toUpperCase();

    for (final raw in _dailyRates) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      if (purityId > 0) {
        final id = int.tryParse(map['PurityId']?.toString() ?? map['purityId']?.toString() ?? '') ?? 0;
        if (id == purityId) {
          return double.tryParse(map['Rate']?.toString() ?? map['rate']?.toString() ?? '') ?? 0.0;
        }
      }
    }

    for (final raw in _dailyRates) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final name = (map['PurityName'] ?? map['purityName'] ?? map['Purity'] ?? '')
          .toString()
          .trim()
          .toUpperCase();
      if (name.isNotEmpty && name == want) {
        return double.tryParse(map['Rate']?.toString() ?? map['rate']?.toString() ?? '') ?? 0.0;
      }
    }
    return 0.0;
  }

  void _refreshItemRates() {
    if (_dailyRates.isEmpty || _productList.isEmpty) return;
    for (int i = 0; i < _productList.length; i++) {
      final item = _productList[i];
      if (lineRate(item) > 0) continue;
      final rate = _getRateForPurity(item.purity, purityId: item.purityId);
      if (rate <= 0) continue;
      final metalAmt = _parseMoney(item.netWt) * rate;
      final calculated = _parseMoney(item.stoneAmount) +
          _parseMoney(item.totalDiamondAmount) +
          metalAmt +
          lineMaking(item);
      final mrp = _parseMoney(item.mrp);
      final itemAmt = mrp > 0 ? mrp : calculated;
      final rateStr = rate.toStringAsFixed(2);
      _productList[i] = item.copyWith(
        metalRate: rateStr,
        ratePerGram: rateStr,
        totayRate: rateStr,
        metalAmount: metalAmt.toStringAsFixed(2),
        amount: itemAmt.toStringAsFixed(2),
        itemAmount: itemAmt.toStringAsFixed(2),
        totalItemAmount: itemAmt.toStringAsFixed(2),
        netAmount: itemAmt.toStringAsFixed(2),
        totalAmount: itemAmt.toStringAsFixed(2),
      );
    }
  }

  // Manual/RFID scanned search implementation
  Future<String?> addProductByCodeOrRfid(String codeQuery, {bool notify = true}) async {
    final query = codeQuery.trim().toUpperCase();
    if (query.isEmpty) return 'Please enter item code or RFID';

    // 1. Fetch matching item in local SQLite inventory
    var foundItem = _dbService.findBulkItemByScanKeySync(codeQuery) ??
        await _dbService.findBulkItemByScanKey(codeQuery);
    if (foundItem == null && _prefService.isLs000729Client()) {
      foundItem = await _dbService.findBulkItemByProductTitle(codeQuery);
    }

    if (foundItem == null) {
      return 'No item found with code/RFID: $codeQuery';
    }
    final matchedItem = foundItem;

    if (_isAlreadyAdded(matchedItem, scannedKey: codeQuery)) {
      return 'Item already added';
    }

    // 2. Resolve Customer Tunch matches
    final customerId = _selectedCustomer?.id ?? 0;
    final selectedSku = matchedItem.sku;
    CustomerTunchModel? touchMatch;
    
    if (customerId > 0 && selectedSku.isNotEmpty) {
      for (final t in _customerTunchList) {
        if (t.customerId == customerId && t.stockKeepingUnit?.toUpperCase() == selectedSku.toUpperCase()) {
          touchMatch = t;
          break;
        }
      }
    }

    // Overrides
    var makingPercentStr = touchMatch?.makingPercentage ?? matchedItem.makingPercent;
    var makingFixedWastageStr = touchMatch?.makingFixedWastage ?? matchedItem.fixWastage;
    var makingFixedAmtStr = touchMatch?.makingFixedAmt ?? matchedItem.fixMaking;
    var makingPerGramStr = touchMatch?.makingPerGram ?? matchedItem.makingPerGram;
    var finePercentStr = touchMatch != null ? touchMatch.finePercentage.toString() : matchedItem.makingPercent;

    final double makingPercent = double.tryParse(makingPercentStr) ?? 0.0;
    final double makingFixedWastage = double.tryParse(makingFixedWastageStr) ?? 0.0;
    final double makingFixedAmt = double.tryParse(makingFixedAmtStr) ?? 0.0;
    final double makingPerGram = double.tryParse(makingPerGramStr) ?? 0.0;
    final double finePercent = double.tryParse(finePercentStr) ?? 0.0;

    final double netWt = double.tryParse(matchedItem.netWeight) ?? 0.0;
    final double rate = _getRateForPurity(matchedItem.purity, purityId: matchedItem.purityId);
    final double metalAmt = netWt * rate;
    final double stoneAmt = double.tryParse(matchedItem.stoneAmount) ?? 0.0;
    final double diamondAmt = double.tryParse(matchedItem.diamondAmount) ?? 0.0;

    // Making Amt = makingPerGram + makingFixedAmt + ((makingPercent / 100.0) * netWt) + makingFixedWastage
    final double makingAmt = makingPerGram + makingFixedAmt + ((makingPercent / 100.0) * netWt) + makingFixedWastage;

    final double calculatedAmt = stoneAmt + diamondAmt + metalAmt + makingAmt;
    final double itemAmt = matchedItem.mrp > 0 ? matchedItem.mrp : calculatedAmt;
    final rateStr = rate.toStringAsFixed(2);
    final tagCode = matchedItem.rfid.trim().isNotEmpty
        ? matchedItem.rfid
        : (matchedItem.epc.trim().isNotEmpty ? matchedItem.epc : matchedItem.itemCode);

    // Fine weight
    final double fineWt = netWt * (makingFixedWastage / 100.0);

    final employee = _prefService.getEmployee();

    final challanItem = ChallanDetailsModel(
      challanId: _selectedChallan?.id ?? 0,
      mrp: matchedItem.mrp.toString(),
      categoryName: matchedItem.category,
      challanStatus: _selectedChallan != null ? 'Sold' : 'Pending',
      productName: matchedItem.productName,
      productTitle: matchedItem.productTitle,
      quantity: '1',
      hsnCode: '',
      itemCode: matchedItem.itemCode,
      grossWt: matchedItem.grossWeight,
      netWt: matchedItem.netWeight,
      productId: matchedItem.productId,
      customerId: customerId,
      metalRate: rateStr,
      makingCharg: makingAmt.toStringAsFixed(2),
      price: matchedItem.mrp.toString(),
      huidCode: '',
      productCode: matchedItem.productCode,
      productNo: '',
      size: '1',
      stoneAmount: matchedItem.stoneAmount,
      totalWt: matchedItem.labelledTotalWt,
      packingWeight: '0.0',
      metalAmount: metalAmt.toStringAsFixed(2),
      oldGoldPurchase: false,
      ratePerGram: rateStr,
      amount: itemAmt.toStringAsFixed(2),
      challanType: 'Delivery',
      finePercentage: finePercent.toString(),
      purchaseInvoiceNo: '',
      hallmarkAmount: '0.0',
      hallmarkNo: '',
      makingFixedAmt: makingFixedAmt.toString(),
      makingFixedWastage: makingFixedWastage.toString(),
      makingPerGram: makingPerGram.toString(),
      makingPercentage: makingPercent.toString(),
      description: '',
      cuttingGrossWt: matchedItem.grossWeight,
      cuttingNetWt: matchedItem.netWeight,
      baseCurrency: 'INR',
      categoryId: matchedItem.categoryId,
      purityId: matchedItem.purityId,
      totalStoneWeight: matchedItem.stoneWeight,
      totalStoneAmount: matchedItem.stoneAmount,
      totalStonePieces: '0',
      totalDiamondWeight: matchedItem.diamondWeight,
      totalDiamondPieces: '0',
      totalDiamondAmount: matchedItem.diamondAmount,
      skuId: matchedItem.skuId,
      sku: matchedItem.sku,
      fineWastageWt: fineWt.toStringAsFixed(3),
      totalItemAmount: itemAmt.toStringAsFixed(2),
      itemAmount: itemAmt.toStringAsFixed(2),
      itemGSTAmount: '0.0',
      clientCode: employee?.clientCode ?? '',
      diamondSize: '',
      diamondWeight: '0.0',
      diamondPurchaseRate: '0.0',
      diamondSellRate: '0.0',
      diamondClarity: '',
      diamondColour: '',
      diamondShape: '',
      diamondCut: '',
      diamondName: '',
      diamondSettingType: '',
      diamondCertificate: '',
      diamondPieces: '0',
      diamondPurchaseAmount: '0.0',
      diamondSellAmount: '0.0',
      diamondDescription: '',
      metalName: '',
      netAmount: itemAmt.toStringAsFixed(2),
      gstAmount: '0.0',
      totalAmount: itemAmt.toStringAsFixed(2),
      purity: matchedItem.purity,
      designName: matchedItem.design,
      companyId: 0,
      branchId: matchedItem.branchId != 0 ? matchedItem.branchId : (employee?.branchNo ?? 1),
      counterId: matchedItem.counterId,
      employeeId: employee?.id ?? 0,
      labelledStockId: matchedItem.bulkItemId,
      fineSilver: '0.0',
      fineGold: '0.0',
      debitSilver: '0.0',
      debitGold: '0.0',
      balanceSilver: '0.0',
      balanceGold: '0.0',
      convertAmt: '0.0',
      pieces: matchedItem.pcs.toString(),
      stoneLessPercent: '0.0',
      designId: matchedItem.designId,
      packetId: matchedItem.packetId,
      rfidCode: tagCode,
      image: matchedItem.imageUrl,
      diamondWt: matchedItem.diamondWeight,
      stoneAmt: matchedItem.stoneAmount,
      diamondAmt: matchedItem.diamondAmount,
      finePer: finePercent.toString(),
      fineWt: fineWt.toStringAsFixed(3),
      qty: 1,
      tid: matchedItem.tid,
      totayRate: rateStr,
      makingPercent: makingPercent.toString(),
      fixMaking: makingFixedAmt.toString(),
      fixWastage: makingFixedWastage.toString(),
      tidNumber: matchedItem.tid,
      customerName: _selectedCustomer != null ? '${_selectedCustomer!.firstName} ${_selectedCustomer!.lastName}'.trim() : '',
      pcs: matchedItem.pcs,
    );

    _productList.add(challanItem);
    if (notify) notifyListeners();
    return null;
  }

  // Remove item from active list
  void removeProductItem(int index) {
    if (index >= 0 && index < _productList.length) {
      _productList.removeAt(index);
      notifyListeners();
    }
  }

  // Update item details manually (netweight, charges overrides)
  void updateProductItemDetails(int index, ChallanDetailsModel updated) {
    if (index >= 0 && index < _productList.length) {
      _productList[index] = updated;
      notifyListeners();
    }
  }

  // Process a list of scanned tags (rfid scan)
  Future<int> processScannedTags(List<String> tags, {bool fromLiveScan = true}) async {
    if (tags.isEmpty) return 0;
    if (!acceptLiveScan(fromLiveScan)) return 0;
    var changed = false;
    var lastNotifyMs = 0;
    for (final epc in tags) {
      if (!acceptLiveScan(fromLiveScan)) break;
      final err = await addProductByCodeOrRfid(epc, notify: false);
      if (!acceptLiveScan(fromLiveScan)) break;
      if (err == null) {
        changed = true;
        if (!fromLiveScan) {
          notifyListeners();
        } else {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastNotifyMs >= 80) {
            notifyListeners();
            lastNotifyMs = now;
          }
        }
      }
    }
    if (changed && acceptLiveScan(fromLiveScan)) notifyListeners();
    return changed ? 1 : 0;
  }

  // Aggregates
  double getBaseTotal() {
    return _productList.fold(0.0, (sum, item) => sum + lineAmount(item));
  }

  double getGstAmount() {
    if (!_isGstChecked) return 0.0;
    return getBaseTotal() * 0.03; // GST 3.00%
  }

  double getFinalTotal() {
    return getBaseTotal() + getGstAmount();
  }

  // Clear current active state
  void clearChallan() {
    _productList.clear();
    _selectedCustomer = null;
    _selectedChallan = null;
    _errorMessage = null;
    notifyListeners();
  }

  // Save new delivery challan
  Future<Map<String, dynamic>?> submitDeliveryChallan() async {
    if (_isSaving) return null;
    if (_selectedCustomer == null) {
      _errorMessage = 'Please select a customer';
      notifyListeners();
      return null;
    }
    if (_productList.isEmpty) {
      _errorMessage = 'Please add at least one item';
      notifyListeners();
      return null;
    }

    _isSaving = true;
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final employee = _prefService.getEmployee();
      final branchId = employee?.branchNo ?? 1;

      // 1. Fetch latest lastChallanNo to avoid conflicts
      final fetchedLastNo = await fetchLastChallanNo();
      if (!fetchedLastNo && _lastChallanNo <= 0 && _challans.isEmpty) {
        _errorMessage = 'Failed to fetch last challan number';
        return null;
      }
      if (_lastChallanNo <= 0) {
        _lastChallanNo = _maxChallanNoFromList();
      }
      final nextChallanNo = _lastChallanNo + 1;

      final double baseTotal = getBaseTotal();
      final double gstVal = getGstAmount();
      final double finalTotal = getFinalTotal();

      final List<Map<String, dynamic>> itemsJson = _productList.map((item) {
        final map = item.toJson();
        map['CustomerId'] = _selectedCustomer!.id ?? 0;
        map['ClientCode'] = code;
        map['EmployeeId'] = employee?.id ?? 0;
        map['CustomerName'] = '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim();
        return map;
      }).toList();

      final payload = {
        'BranchId': int.tryParse(_selectedBranchId) ?? branchId,
        'TransactionAmtType': 'CREDIT',
        'TransactionMetalType': 'GOLD',
        'MetalType': 'GOLD',
        'TransactionDetails': 'Delivery Challan Created',
        'UrdWt': '0.0',
        'UrdAmt': '0.0',
        'UrdQuantity': '0',
        'UrdGrossWt': '0.0',
        'UrdNetWt': '0.0',
        'UrdStoneWt': '0.0',
        'URDNo': '',
        'ClientCode': code,
        'CustomerId': (_selectedCustomer!.id ?? 0).toString(),
        'Billedby': _selectedSalesmanName.isNotEmpty ? _selectedSalesmanName : (employee?.username ?? ''),
        'SaleType': 'Challan',
        'Soldby': _selectedSalesmanName.isNotEmpty ? _selectedSalesmanName : (employee?.username ?? ''),
        'PaymentMode': 'Credit',
        'UrdPurchaseAmt': '0.0',
        'GST': _isGstChecked ? '3.00' : '0.00',
        'gstDiscout': '0.0',
        'TDS': '0.0',
        'ReceivedAmount': '0.0',
        'ChallanStatus': 'Sold',
        'Visibility': 'True',
        'Offer': '0.0',
        'CourierCharge': '0.0',
        'TotalAmount': finalTotal.toStringAsFixed(2),
        'BillType': 'Challan',
        'InvoiceDate': _selectedDate.isNotEmpty ? _selectedDate : DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'InvoiceNo': nextChallanNo.toString(),
        'BalanceAmt': finalTotal.toStringAsFixed(2),
        'CreditAmount': '0.0',
        'CreditGold': '0.0',
        'CreditSilver': '0.0',
        'GrossWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.grossWt) ?? 0.0)).toStringAsFixed(3),
        'NetWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.netWt) ?? 0.0)).toStringAsFixed(3),
        'StoneWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.stoneAmount) ?? 0.0)).toStringAsFixed(3),
        'StonePieces': '0',
        'Qty': _productList.length.toString(),
        'TotalDiamondAmount': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalDiamondAmount) ?? 0.0)).toStringAsFixed(2),
        'TotalDiamondPieces': '0',
        'DiamondPieces': '0',
        'TotalDiamondWeight': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalDiamondWeight) ?? 0.0)).toStringAsFixed(3),
        'DiamondWt': '0.0',
        'TotalSaleGold': '0.0',
        'TotalSaleSilver': '0.0',
        'TotalSaleUrdGold': '0.0',
        'TotalSaleUrdSilver': '0.0',
        'TotalStoneAmount': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalStoneAmount) ?? 0.0)).toStringAsFixed(2),
        'TotalStonePieces': '0',
        'TotalStoneWeight': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalStoneWeight) ?? 0.0)).toStringAsFixed(3),
        'BalanceGold': '0.0',
        'BalanceSilver': '0.0',
        'OrderType': 'Normal',
        'ChallanDetails': itemsJson,
        'Payments': [],
        'TotalPaidMetal': '0.0',
        'TotalPaidAmount': '0.0',
        'TotalAdvanceAmount': '0.0',
        'TotalAdvancePaid': '0.0',
        'TotalNetAmount': baseTotal.toStringAsFixed(2),
        'TotalFineMetal': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.fineWastageWt) ?? 0.0)).toStringAsFixed(3),
        'TotalBalanceMetal': '0.0',
        'GSTApplied': _isGstChecked ? 'True' : 'False',
        'gstCheckboxConfirm': 'False',
        'AdditionTaxApplied': 'False',
        'TotalGSTAmount': gstVal.toStringAsFixed(2),
        'CustomerName': '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim(),
      };

      final response = await _apiService.addDeliveryChallan(payload);
      if (response != null) {
        try {
          await LabelStockSyncService.afterStockOut(
            prefService: _prefService,
            dbService: _dbService,
            labelledStockIds: _productList.map((e) => e.labelledStockId),
            itemCodes: _productList.map((e) => e.itemCode),
            rfids: _productList.map((e) => e.rfidCode),
            tids: _productList.map((e) => e.tid),
          );
        } catch (e) {
          debugPrint('Delivery challan stock sync after save: $e');
        }
        await _applySavedChallanLocally(response);
        _lastChallanNo = nextChallanNo;
        unawaited(fetchAllChallans());
        return response;
      }
      return null;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      return null;
    } finally {
      _isSaving = false;
      _isLoading = false;
      notifyListeners();
    }
  }

  // Update existing delivery challan
  Future<bool> updateDeliveryChallan() async {
    if (_isSaving) return false;
    if (_selectedChallan == null) {
      _errorMessage = 'No active challan to update';
      notifyListeners();
      return false;
    }
    if (_selectedCustomer == null) {
      _errorMessage = 'Please select a customer';
      notifyListeners();
      return false;
    }
    if (_productList.isEmpty) {
      _errorMessage = 'Please add at least one item';
      notifyListeners();
      return false;
    }

    _isSaving = true;
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final employee = _prefService.getEmployee();
      final branchId = employee?.branchNo ?? 1;

      final double baseTotal = getBaseTotal();
      final double gstVal = getGstAmount();
      final double finalTotal = getFinalTotal();

      final List<Map<String, dynamic>> itemsJson = _productList.map((item) {
        final map = item.toJson();
        map['CustomerId'] = _selectedCustomer!.id ?? 0;
        map['ClientCode'] = code;
        map['EmployeeId'] = employee?.id ?? 0;
        map['ChallanId'] = _selectedChallan!.id;
        map['CustomerName'] = '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim();
        return map;
      }).toList();

      final payload = {
        'Id': _selectedChallan!.id,
        'StatusType': _selectedChallan!.statusType ?? true,
        'CustomerId': _selectedCustomer!.id ?? 0,
        'CustomerName': '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim(),
        'VendorId': _selectedChallan!.vendorId,
        'BranchId': _selectedChallan!.branchId != 0 ? _selectedChallan!.branchId : branchId,
        'TotalAmount': finalTotal.toStringAsFixed(2),
        'PaymentMode': _selectedChallan!.paymentMode ?? 'Credit',
        'Offer': _selectedChallan!.offer ?? '0.0',
        'Qty': _productList.length.toString(),
        'GST': _isGstChecked ? '3.00' : '0.00',
        'ReceivedAmount': _selectedChallan!.receivedAmount ?? '0.0',
        'ChallanStatus': _selectedChallan!.challanStatus ?? 'Sold',
        'Visibility': _selectedChallan!.visibility ?? 'True',
        'MRP': _selectedChallan!.mrp ?? '0.0',
        'GrossWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.grossWt) ?? 0.0)).toStringAsFixed(3),
        'NetWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.netWt) ?? 0.0)).toStringAsFixed(3),
        'StoneWt': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.stoneAmount) ?? 0.0)).toStringAsFixed(3),
        'TotalNetAmount': baseTotal.toStringAsFixed(2),
        'TotalGSTAmount': gstVal.toStringAsFixed(2),
        'TotalPurchaseAmount': _selectedChallan!.totalPurchaseAmount ?? '0.0',
        'PurchaseStatus': _selectedChallan!.purchaseStatus,
        'GSTApplied': _isGstChecked ? 'True' : 'False',
        'Discount': _selectedChallan!.discount ?? '0.0',
        'TotalBalanceMetal': _selectedChallan!.totalBalanceMetal ?? '0.0',
        'BalanceAmount': finalTotal.toStringAsFixed(2),
        'TotalFineMetal': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.fineWastageWt) ?? 0.0)).toStringAsFixed(3),
        'CourierCharge': _selectedChallan!.courierCharge ?? '0.0',
        'TDS': _selectedChallan!.tds ?? '0.0',
        'URDNo': _selectedChallan!.urdNo ?? '',
        'gstCheckboxConfirm': 'False',
        'AdditionTaxApplied': 'False',
        'CategoryId': _selectedChallan!.categoryId ?? 0,
        'InvoiceNo': _selectedChallan!.invoiceNo ?? '',
        'DeliveryAddress': _selectedChallan!.deliveryAddress,
        'BillType': _selectedChallan!.billType ?? 'Challan',
        'UrdPurchaseAmt': _selectedChallan!.urdPurchaseAmt ?? '0.0',
        'BilledBy': employee?.username ?? '',
        'TotalAdvanceAmount': _selectedChallan!.totalAdvanceAmount ?? '0.0',
        'TotalAdvancePaid': _selectedChallan!.totalAdvancePaid ?? '0.0',
        'CreditSilver': _selectedChallan!.creditSilver ?? '0.0',
        'CreditGold': _selectedChallan!.creditGold ?? '0.0',
        'CreditAmount': _selectedChallan!.creditAmount ?? '0.0',
        'BalanceAmt': finalTotal.toStringAsFixed(2),
        'BalanceSilver': _selectedChallan!.balanceSilver ?? '0.0',
        'BalanceGold': _selectedChallan!.balanceGold ?? '0.0',
        'TotalSaleGold': _selectedChallan!.totalSaleGold ?? '0.0',
        'TotalSaleSilver': _selectedChallan!.totalSaleSilver ?? '0.0',
        'TotalSaleUrdGold': _selectedChallan!.totalSaleUrdGold ?? '0.0',
        'TotalSaleUrdSilver': _selectedChallan!.totalSaleUrdSilver ?? '0.0',
        'SaleType': _selectedChallan!.saleType ?? 'Challan',
        'FinancialYear': _selectedChallan!.financialYear,
        'BaseCurrency': _selectedChallan!.baseCurrency ?? 'INR',
        'TotalStoneWeight': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalStoneWeight) ?? 0.0)).toStringAsFixed(3),
        'TotalStoneAmount': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalStoneAmount) ?? 0.0)).toStringAsFixed(2),
        'TotalStonePieces': '0',
        'TotalDiamondWeight': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalDiamondWeight) ?? 0.0)).toStringAsFixed(3),
        'TotalDiamondPieces': '0',
        'TotalDiamondAmount': _productList.fold<double>(0.0, (val, element) => val + (double.tryParse(element.totalDiamondAmount) ?? 0.0)).toStringAsFixed(2),
        'ClientCode': code,
        'ChallanNo': _selectedChallan!.challanNo,
        'InvoiceCount': _selectedChallan!.invoiceCount ?? '1',
        'FineSilver': _selectedChallan!.fineSilver ?? '0.0',
        'FineGold': _selectedChallan!.fineGold ?? '0.0',
        'DebitSilver': _selectedChallan!.debitSilver ?? '0.0',
        'DebitGold': _selectedChallan!.debitGold ?? '0.0',
        'TotalPaidMetal': '0.0',
        'TotalPaidAmount': '0.0',
        'UrdWt': '0.0',
        'UrdAmt': '0.0',
        'TransactionAmtType': 'CREDIT',
        'TransactionMetalType': 'GOLD',
        'Description': 'Updated from mobile app',
        'MetalType': 'GOLD',
        'ChallanDetails': itemsJson,
        'Payments': [],
      };

      final response = await _apiService.updateDeliveryChallan(payload);
      if (response != null) {
        await _applySavedChallanLocally(response);
        unawaited(fetchAllChallans());
        return true;
      }
      return false;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      return false;
    } finally {
      _isSaving = false;
      _isLoading = false;
      notifyListeners();
    }
  }
}
