import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import '../models/customer.dart';
import '../models/customer_tunch.dart';
import '../models/delivery_challan.dart';
import '../models/bulk_item.dart';
import '../models/sample_out.dart';
import '../services/api_service.dart';
import '../services/db_service.dart';
import '../services/label_stock_sync_service.dart';
import '../services/list_json_cache.dart';
import '../services/pref_service.dart';
import '../views/widgets/sample_print_pdf.dart';

import '../utils/tag_scan_batcher.dart';
import '../utils/user_facing_error.dart';

class SampleOutViewModel extends ChangeNotifier with LiveScanGate {
  final PrefService _prefService;
  final DbService _dbService;
  final ApiService _apiService;

  SampleOutViewModel({
    required PrefService prefService,
    required DbService dbService,
    required ApiService apiService,
  })  : _prefService = prefService,
        _dbService = dbService,
        _apiService = apiService;

  List<SampleOutModel> _sampleOutList = [];
  List<SampleOutModel> get sampleOutList => _sampleOutList;

  List<CustomerModel> _customers = [];
  List<CustomerModel> get customers => _customers;

  List<CustomerTunchModel> _customerTunchList = [];
  List<CustomerTunchModel> get customerTunchList => _customerTunchList;

  List<dynamic> _dailyRates = [];
  List<dynamic> get dailyRates => _dailyRates;

  final List<ChallanDetailsModel> _productList = [];
  List<ChallanDetailsModel> get productList => _productList;

  /// Snapshot of every active API line (including duplicate Ids) when edit opens.
  final List<ChallanDetailsModel> _originalEditItems = [];

  /// After a successful edit, keep the saved lines even if GetAllCustomerIssue
  /// still returns leftover rows.
  final Map<int, List<Map<String, dynamic>>> _savedIssueItemsById = {};

  CustomerModel? _selectedCustomer;
  CustomerModel? get selectedCustomer => _selectedCustomer;

  SampleOutModel? _selectedSampleOut;
  SampleOutModel? get selectedSampleOut => _selectedSampleOut;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  bool _isListLoading = false;
  bool get isListLoading => _isListLoading;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  String _selectedDate = '';
  String get selectedDate => _selectedDate;

  String _returnDate = '';
  String get returnDate => _returnDate;

  String _description = '';
  String get description => _description;

  String _lastSampleOutNo = '';
  String get lastSampleOutNo => _lastSampleOutNo;

  void setSampleOutFields({
    required String date,
    required String returnDate,
    required String description,
  }) {
    _selectedDate = date;
    _returnDate = returnDate;
    _description = description;
    for (int i = 0; i < _productList.length; i++) {
      _productList[i] = _productList[i].copyWith(description: description);
    }
    notifyListeners();
  }

  Future<void> loadMasterData() async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';

      final rawCustomers = await _apiService.getAllCustomers(code);
      _customers = rawCustomers.map((c) => CustomerModel.fromJson(c as Map<String, dynamic>)).toList();
      notifyListeners();

      final rawTunch = await _apiService.getAllCustomerTunch(code);
      _customerTunchList = rawTunch.map((t) => CustomerTunchModel.fromJson(t as Map<String, dynamic>)).toList();

      _dailyRates = await _apiService.getDailyRates(code);

      await fetchAllSampleOut();
      await fetchLastSampleOutNo();

      if (_selectedSampleOut == null) {
        _selectedDate = DateFormat('yyyy-MM-dd').format(DateTime.now());
        _returnDate = _selectedDate;
        _description = '';
      }
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> loadSampleOutList() async {
    final code = _prefService.getEmployee()?.clientCode ?? '';
    final cacheKey = 'sample_out_$code';

    if (_sampleOutList.isEmpty) {
      final mem = ListJsonCache.instance.readMemory(cacheKey);
      if (mem != null && mem.isNotEmpty) {
        _sampleOutList = mem
            .whereType<Map>()
            .map((c) => _withSavedIssueItems(
                  SampleOutModel.fromJson(Map<String, dynamic>.from(c)),
                ))
            .toList();
        notifyListeners();
      } else {
        final cached = await ListJsonCache.instance.load(cacheKey);
        if (cached.isNotEmpty) {
          _sampleOutList = cached
              .whereType<Map>()
              .map((c) => _withSavedIssueItems(
                    SampleOutModel.fromJson(Map<String, dynamic>.from(c)),
                  ))
              .toList();
          notifyListeners();
        }
      }
    }

    final hasCached = _sampleOutList.isNotEmpty;
    if (!hasCached) {
      _isListLoading = true;
      notifyListeners();
    }

    try {
      await fetchAllSampleOut(cacheKey: cacheKey);
    } finally {
      _isListLoading = false;
      notifyListeners();
    }
  }

  Future<void> fetchAllSampleOut({String? cacheKey}) async {
    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final key = cacheKey ?? 'sample_out_$code';
      final raw = await _apiService.getAllSampleOut(code);
      _sampleOutList = raw
          .whereType<Map>()
          .map((c) => _withSavedIssueItems(
                SampleOutModel.fromJson(Map<String, dynamic>.from(c)),
              ))
          .toList();
      await ListJsonCache.instance.save(key, _cacheRawWithSavedItems(raw));
    } catch (e) {
      if (_sampleOutList.isEmpty) {
        _errorMessage = UserFacingError.of(e);
      }
    }
    notifyListeners();
  }

  Future<void> fetchLastSampleOutNo() async {
    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final branchId = _prefService.getEmployee()?.branchNo ?? 0;
      final res = await _apiService.getLastSampleOutNo(code, branchId);
      _lastSampleOutNo = res ?? '';
    } catch (e) {
      _lastSampleOutNo = '';
    }
    notifyListeners();
  }

  void setSelectedCustomer(CustomerModel? customer) {
    _selectedCustomer = customer;
    notifyListeners();
  }

  void setSelectedSampleOut(SampleOutModel? sampleOut) {
    _selectedSampleOut = sampleOut;
    if (sampleOut != null) {
      _productList.clear();
      for (final item in sampleOut.issueItems) {
        _productList.add(SampleOutModel.issueItemToDetails(item));
      }
      final originals = sampleOut.allActiveIssueItems.isNotEmpty
          ? sampleOut.allActiveIssueItems
          : sampleOut.issueItems;
      _originalEditItems
        ..clear()
        ..addAll(originals.map(SampleOutModel.issueItemToDetails));
      _selectedDate = sampleOut.date.isNotEmpty
          ? sampleOut.date
          : DateFormat('yyyy-MM-dd').format(DateTime.now());
      _returnDate = sampleOut.returnDate.isNotEmpty ? sampleOut.returnDate : _selectedDate;
      _description = sampleOut.description;

      _selectedCustomer = _customers.firstWhere(
        (c) => c.id == sampleOut.customerId,
        orElse: () => CustomerModel(
          id: sampleOut.customerId,
          firstName: sampleOut.customerName,
          lastName: '',
          clientCode: sampleOut.clientCode,
        ),
      );
    } else {
      clearSampleOut();
    }
    notifyListeners();
  }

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

  double _getRateForPurity(String purity) {
    if (_dailyRates.isEmpty) return 0.0;
    final match = _dailyRates.firstWhere(
      (r) => r['PurityName'].toString().trim().toUpperCase() == purity.trim().toUpperCase(),
      orElse: () => null,
    );
    if (match != null) {
      return double.tryParse(match['Rate'].toString()) ?? 0.0;
    }
    return 0.0;
  }

  bool _isSameSampleOutLine(ChallanDetailsModel a, ChallanDetailsModel b) {
    if (a.challanId > 0 && b.challanId > 0) return a.challanId == b.challanId;
    if (a.labelledStockId > 0 && b.labelledStockId > 0) {
      return a.labelledStockId == b.labelledStockId;
    }

    bool same(String x, String y) {
      final aa = x.trim().toUpperCase();
      final bb = y.trim().toUpperCase();
      return aa.isNotEmpty && bb.isNotEmpty && aa == bb;
    }

    final aTid = a.tid.isNotEmpty ? a.tid : a.tidNumber;
    final bTid = b.tid.isNotEmpty ? b.tid : b.tidNumber;
    return same(a.itemCode, b.itemCode) ||
        same(a.rfidCode, b.rfidCode) ||
        same(aTid, bTid);
  }

  /// True only when this labelled piece is already on the Sample Out list.
  /// Empty RFID/TID/item-code must not count as a match — that blocked every
  /// new item after the first (especially after editing a line).
  bool _isSameSampleOutItem(ChallanDetailsModel existing, BulkItem matched) {
    final existingId = existing.labelledStockId;
    final matchedId = matched.bulkItemId;
    if (existingId > 0 && matchedId > 0) {
      return existingId == matchedId;
    }

    bool same(String a, String b) {
      final x = a.trim().toUpperCase();
      final y = b.trim().toUpperCase();
      return x.isNotEmpty && y.isNotEmpty && x == y;
    }

    return same(existing.rfidCode, matched.rfid) ||
        same(existing.rfidCode, matched.epc) ||
        same(existing.tid, matched.tid) ||
        same(existing.tidNumber, matched.tid) ||
        same(existing.tid, matched.epc) ||
        same(existing.tidNumber, matched.epc) ||
        same(existing.itemCode, matched.itemCode);
  }

  Future<String?> addProductByCodeOrRfid(String codeQuery, {bool notify = true}) async {
    final query = codeQuery.trim().toUpperCase();
    if (query.isEmpty) return 'Please enter item code or RFID';

    var foundItem = _dbService.findBulkItemByScanKeySync(codeQuery) ??
        await _dbService.findBulkItemByScanKey(codeQuery);
    if (foundItem == null && _prefService.isLs000729Client()) {
      foundItem = await _dbService.findBulkItemByProductTitle(codeQuery);
    }

    if (foundItem == null) {
      return 'No item found with code/RFID: $codeQuery';
    }
    final matchedItem = foundItem;

    final exists = _productList.any((x) => _isSameSampleOutItem(x, matchedItem));

    if (exists) {
      return 'Item already added';
    }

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
    final double rate = _getRateForPurity(matchedItem.purity);
    final double metalAmt = netWt * rate;
    final double stoneAmt = double.tryParse(matchedItem.stoneAmount) ?? 0.0;
    final double diamondAmt = double.tryParse(matchedItem.diamondAmount) ?? 0.0;
    final double makingAmt = makingPerGram + makingFixedAmt + ((makingPercent / 100.0) * netWt) + makingFixedWastage;
    final double itemAmt = stoneAmt + diamondAmt + metalAmt + makingAmt;
    final double fineWt = netWt * (makingFixedWastage / 100.0);

    final employee = _prefService.getEmployee();
    final customerName = _selectedCustomer != null
        ? '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim()
        : '';

    final lineItem = ChallanDetailsModel(
      challanId: 0,
      mrp: matchedItem.mrp.toString(),
      categoryName: matchedItem.category,
      challanStatus: 'SampleOut',
      productName: matchedItem.productName,
      productTitle: matchedItem.productTitle,
      quantity: (matchedItem.totalQty > 0 ? matchedItem.totalQty : matchedItem.pcs > 0 ? matchedItem.pcs : 1).toString(),
      hsnCode: '',
      itemCode: matchedItem.itemCode,
      grossWt: matchedItem.grossWeight,
      netWt: matchedItem.netWeight,
      productId: matchedItem.productId,
      customerId: customerId,
      metalRate: rate.toString(),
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
      ratePerGram: rate.toString(),
      amount: itemAmt.toStringAsFixed(2),
      challanType: 'SampleOut',
      finePercentage: finePercent.toString(),
      purchaseInvoiceNo: '',
      hallmarkAmount: '0.0',
      hallmarkNo: '',
      makingFixedAmt: makingFixedAmt.toString(),
      makingFixedWastage: makingFixedWastage.toString(),
      makingPerGram: makingPerGram.toString(),
      makingPercentage: makingPercent.toString(),
      description: _description,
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
      diamondWeight: matchedItem.diamondWeight,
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
      diamondSellAmount: matchedItem.diamondAmount,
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
      pieces: '1',
      stoneLessPercent: makingFixedWastage.toString(),
      designId: matchedItem.designId,
      packetId: matchedItem.packetId,
      rfidCode: matchedItem.rfid.isNotEmpty ? matchedItem.rfid : matchedItem.itemCode,
      image: matchedItem.imageUrl,
      diamondWt: matchedItem.diamondWeight,
      stoneAmt: matchedItem.stoneAmount,
      diamondAmt: matchedItem.diamondAmount,
      finePer: finePercent.toString(),
      fineWt: fineWt.toStringAsFixed(3),
      qty: 1,
      tid: matchedItem.tid,
      totayRate: rate.toString(),
      makingPercent: makingPercent.toString(),
      fixMaking: makingFixedAmt.toString(),
      fixWastage: makingFixedWastage.toString(),
      tidNumber: matchedItem.tid,
      customerName: customerName,
      pcs: 1,
    );

    _productList.add(lineItem);
    if (notify) notifyListeners();
    return null;
  }

  void removeProductItem(int index) {
    if (index >= 0 && index < _productList.length) {
      _productList.removeAt(index);
      notifyListeners();
    }
  }

  void updateProductItemDetails(int index, ChallanDetailsModel updated) {
    if (index >= 0 && index < _productList.length) {
      _productList[index] = updated;
      notifyListeners();
    }
  }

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

  double _sumDouble(String Function(ChallanDetailsModel) sel) {
    return _productList.fold(0.0, (s, it) => s + (double.tryParse(sel(it)) ?? 0.0));
  }

  void clearSampleOut() {
    _productList.clear();
    _originalEditItems.clear();
    _selectedCustomer = null;
    _selectedSampleOut = null;
    _errorMessage = null;
    _selectedDate = DateFormat('yyyy-MM-dd').format(DateTime.now());
    _returnDate = _selectedDate;
    _description = '';
    notifyListeners();
  }

  Map<String, dynamic> _toIssueItemPayload(
    ChallanDetailsModel item, {
    required String sampleOutNo,
    required String clientCode,
    required int branchId,
    required String customerName,
    required String sampleInDate,
    required bool statusType,
  }) {
    return SampleOutModel.detailsToIssueItem(
      item: item,
      sampleOutNo: sampleOutNo,
      customerId: _selectedCustomer?.id ?? 0,
      clientCode: clientCode,
      branchId: branchId,
      customerName: customerName,
      sampleInDate: sampleInDate,
      statusType: statusType,
    );
  }

  Map<String, dynamic> _buildIssueItemsPayload(
    String sampleOutNo,
    String clientCode,
    int branchId,
    String customerName,
    String sampleInDate, {
    bool markRemovedOriginalsInactive = false,
  }) {
    final items = _productList
        .map((item) => _toIssueItemPayload(
              item,
              sampleOutNo: sampleOutNo,
              clientCode: clientCode,
              branchId: branchId,
              customerName: customerName,
              sampleInDate: sampleInDate,
              statusType: true,
            ))
        .toList();

    if (markRemovedOriginalsInactive) {
      final remainingIds = _productList.map((e) => e.challanId).where((id) => id > 0).toSet();
      final consumed = <int>{};
      for (final original in _originalEditItems) {
        var stillPresent = false;
        if (original.challanId > 0) {
          stillPresent = remainingIds.contains(original.challanId);
        } else {
          for (var i = 0; i < _productList.length; i++) {
            if (consumed.contains(i)) continue;
            if (_isSameSampleOutLine(_productList[i], original)) {
              consumed.add(i);
              stillPresent = true;
              break;
            }
          }
        }
        if (!stillPresent) {
          items.add(_toIssueItemPayload(
            original,
            sampleOutNo: sampleOutNo,
            clientCode: clientCode,
            branchId: branchId,
            customerName: customerName,
            sampleInDate: sampleInDate,
            statusType: false,
          ));
        }
      }
    }

    return {'IssueItems': items};
  }

  Future<Map<String, dynamic>?> submitSampleOut() async {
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

    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final employee = _prefService.getEmployee();
      final branchId = employee?.branchNo ?? 1;
      final customerName = '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim();

      await fetchLastSampleOutNo();
      final nextNo = getNextSampleOutNo(_lastSampleOutNo);
      final sampleInDate = DateFormat('yyyy-MM-dd').format(DateTime.now());

      final payload = {
        'ClientCode': code,
        'BranchId': branchId,
        'CustomerId': _selectedCustomer!.id ?? 0,
        'SampleOutNo': nextNo,
        'ReturnDate': _returnDate.isNotEmpty ? _returnDate : _selectedDate,
        'Description': _description,
        'Date': _selectedDate.isNotEmpty ? _selectedDate : sampleInDate,
        'SampleStatus': 'SampleOut',
        'Quantity': _productList.length,
        'TotalDiamondWeight': _sumDouble((it) => it.diamondWt.isNotEmpty ? it.diamondWt : it.totalDiamondWeight).toString(),
        'TotalGrossWt': _sumDouble((it) => it.grossWt).toString(),
        'TotalNetWt': _sumDouble((it) => it.netWt).toString(),
        'TotalStoneWeight': _sumDouble((it) => it.stoneAmt.isNotEmpty ? it.stoneAmt : it.stoneAmount).toString(),
        'TotalWt': _sumDouble((it) => it.totalWt).toString(),
        ..._buildIssueItemsPayload(nextNo, code, branchId, customerName, sampleInDate),
      };

      final response = await _apiService.addSampleOut(payload);
      if (response != null) {
        await LabelStockSyncService.afterStockOut(
          prefService: _prefService,
          dbService: _dbService,
          labelledStockIds: _productList.map((e) => e.labelledStockId),
          itemCodes: _productList.map((e) => e.itemCode),
          rfids: _productList.map((e) => e.rfidCode),
          tids: _productList.map((e) => e.tid.isNotEmpty ? e.tid : e.tidNumber),
        );
        await fetchAllSampleOut();
        _isLoading = false;
        notifyListeners();
        return {
          ...response,
          'SampleOutNo': response['SampleOutNo']?.toString() ?? nextNo,
        };
      }
      _errorMessage = 'Failed to save sample out';
      _isLoading = false;
      notifyListeners();
      return null;
    } catch (e) {
      _errorMessage = UserFacingError.of(e);
      _isLoading = false;
      notifyListeners();
      return null;
    }
  }

  Future<bool> updateSampleOutRecord() async {
    if (_selectedSampleOut == null) {
      _errorMessage = 'No active sample out to update';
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

    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final code = _prefService.getEmployee()?.clientCode ?? '';
      final employee = _prefService.getEmployee();
      final branchId = employee?.branchNo ?? 1;
      final customerName = '${_selectedCustomer!.firstName ?? ''} ${_selectedCustomer!.lastName ?? ''}'.trim();
      final sampleNo = _selectedSampleOut!.sampleOutNo;
      final sampleInDate = DateTime.now().toUtc().toIso8601String();

      final payload = {
        'Id': _selectedSampleOut!.id,
        'ClientCode': code,
        'BranchId': branchId,
        'CustomerId': _selectedCustomer!.id ?? 0,
        'SampleOutNo': sampleNo,
        'ReturnDate': _returnDate.isNotEmpty ? _returnDate : _selectedSampleOut!.returnDate,
        'Description': _description,
        'Date': _selectedDate.isNotEmpty ? _selectedDate : _selectedSampleOut!.date,
        'SampleStatus': 'SampleOut',
        'Quantity': _productList.length,
        'TotalDiamondWeight': _sumDouble((it) => it.diamondWt.isNotEmpty ? it.diamondWt : it.totalDiamondWeight).toString(),
        'TotalGrossWt': _sumDouble((it) => it.grossWt).toString(),
        'TotalNetWt': _sumDouble((it) => it.netWt).toString(),
        'TotalStoneWeight': _sumDouble((it) => it.stoneAmt.isNotEmpty ? it.stoneAmt : it.stoneAmount).toString(),
        'TotalWt': _sumDouble((it) => it.totalWt).toString(),
        'StatusType': true,
        'SampleInDate': sampleInDate,
        ..._buildIssueItemsPayload(
          sampleNo,
          code,
          branchId,
          customerName,
          sampleInDate,
          markRemovedOriginalsInactive: true,
        ),
      };

      final response = await _apiService.updateSampleOut(payload);
      if (response != null) {
        final previousIds = _selectedSampleOut!.issueItems
            .map((e) => (e['LabelledStockId'] as num?)?.toInt() ??
                int.tryParse('${e['LabelledStockId'] ?? ''}') ??
                0)
            .where((id) => id > 0)
            .toSet();
        final previousCodes = _selectedSampleOut!.issueItems
            .map((e) => e['ItemCode']?.toString() ?? '')
            .where((c) => c.trim().isNotEmpty)
            .toSet();
        final currentIds = _productList.map((e) => e.labelledStockId).where((id) => id > 0).toSet();
        final currentCodes = _productList.map((e) => e.itemCode).where((c) => c.trim().isNotEmpty).toSet();
        final addedIds = currentIds.difference(previousIds);
        final addedCodes = currentCodes.difference(previousCodes);
        final restoredIds = previousIds.difference(currentIds);
        final restoredCodes = previousCodes.difference(currentCodes);
        if (addedIds.isNotEmpty || addedCodes.isNotEmpty) {
          await LabelStockSyncService.afterStockOut(
            prefService: _prefService,
            dbService: _dbService,
            labelledStockIds: addedIds,
            itemCodes: addedCodes,
            rfids: _productList
                .where((e) => addedIds.contains(e.labelledStockId) || addedCodes.contains(e.itemCode))
                .map((e) => e.rfidCode),
            tids: _productList
                .where((e) => addedIds.contains(e.labelledStockId) || addedCodes.contains(e.itemCode))
                .map((e) => e.tid.isNotEmpty ? e.tid : e.tidNumber),
          );
        }
        if (restoredIds.isNotEmpty || restoredCodes.isNotEmpty) {
          await LabelStockSyncService.afterStockIn(
            prefService: _prefService,
            dbService: _dbService,
            labelledStockIds: restoredIds,
            itemCodes: restoredCodes,
          );
        }
        await fetchAllSampleOut();
        await _syncLocalSampleOutAfterEdit(
          sampleOutNo: sampleNo,
          clientCode: code,
          branchId: branchId,
          customerName: customerName,
          sampleInDate: sampleInDate,
        );
        _isLoading = false;
        notifyListeners();
        return true;
      }
      _errorMessage = 'Failed to update sample out';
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

  int _asJsonInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  SampleOutModel _withSavedIssueItems(SampleOutModel model) {
    final saved = _savedIssueItemsById[model.id];
    if (saved == null) return model;
    return model.copyWith(
      quantity: saved.length,
      issueItems: saved,
      allActiveIssueItems: saved,
    );
  }

  List<dynamic> _cacheRawWithSavedItems(List<dynamic> raw) {
    if (_savedIssueItemsById.isEmpty) return raw;
    return raw.map((e) {
      if (e is! Map) return e;
      final map = Map<String, dynamic>.from(e);
      final saved = _savedIssueItemsById[_asJsonInt(map['Id'])];
      if (saved == null) return e;
      map['IssueItems'] = saved;
      map['Quantity'] = saved.length;
      return map;
    }).toList();
  }

  /// After update, keep only the lines that were saved so list qty and edit match.
  Future<void> _syncLocalSampleOutAfterEdit({
    required String sampleOutNo,
    required String clientCode,
    required int branchId,
    required String customerName,
    required String sampleInDate,
  }) async {
    final selected = _selectedSampleOut;
    if (selected == null) return;

    final remaining = _productList
        .map((product) => _toIssueItemPayload(
              product,
              sampleOutNo: sampleOutNo,
              clientCode: clientCode,
              branchId: branchId,
              customerName: customerName,
              sampleInDate: sampleInDate,
              statusType: true,
            ))
        .toList();
    _savedIssueItemsById[selected.id] = remaining;

    final idx = _sampleOutList.indexWhere((e) => e.id == selected.id);
    final source = idx >= 0 ? _sampleOutList[idx] : selected;
    final patched = source.copyWith(
      quantity: remaining.length,
      issueItems: remaining,
      allActiveIssueItems: remaining,
      description: _description,
      returnDate: _returnDate.isNotEmpty ? _returnDate : source.returnDate,
      date: _selectedDate.isNotEmpty ? _selectedDate : source.date,
      totalWt: _sumDouble((it) => it.totalWt).toString(),
      totalGrossWt: _sumDouble((it) => it.grossWt).toString(),
      totalNetWt: _sumDouble((it) => it.netWt).toString(),
      totalStoneWeight: _sumDouble((it) => it.stoneAmt.isNotEmpty ? it.stoneAmt : it.stoneAmount).toString(),
      totalDiamondWeight: _sumDouble((it) => it.diamondWt.isNotEmpty ? it.diamondWt : it.totalDiamondWeight).toString(),
    );
    if (idx >= 0) {
      _sampleOutList[idx] = patched;
    }
    _selectedSampleOut = patched;

    final key = 'sample_out_$clientCode';
    final mem = ListJsonCache.instance.readMemory(key);
    if (mem == null || mem.isEmpty) return;
    await ListJsonCache.instance.save(key, _cacheRawWithSavedItems(mem));
  }

  SamplePrintData buildSampleOutPrintData({
    required String sampleOutNo,
    Map<String, dynamic>? apiResponse,
  }) {
    final customer = _selectedCustomer;
    final custFromApi = apiResponse?['Customer'] as Map<String, dynamic>?;
    final customerName = custFromApi != null
        ? '${custFromApi['FirstName'] ?? ''} ${custFromApi['LastName'] ?? ''}'.trim()
        : '${customer?.firstName ?? ''} ${customer?.lastName ?? ''}'.trim();
    final addressCity = custFromApi?['CurrAddTown']?.toString() ??
        customer?.currAddTown ??
        customer?.city ??
        '';
    final contactNo = custFromApi?['Mobile']?.toString() ?? customer?.mobile ?? '';

    final items = _productList.map((it) {
      final details = [
        it.categoryName,
        it.productName,
        it.designName,
        it.purity,
      ].where((e) => e.trim().isNotEmpty).join(' - ');
      return SamplePrintItem(
        itemDetails: details,
        grossWt: it.grossWt,
        stoneWt: it.totalStoneWeight.isNotEmpty ? it.totalStoneWeight : it.stoneAmount,
        diamondWt: it.diamondWt.isNotEmpty ? it.diamondWt : it.totalDiamondWeight,
        netWt: it.netWt,
        pieces: it.pieces,
        status: 'Sample Out',
      );
    }).toList();

    return SamplePrintData(
      companyName: 'SPARKLE RFID',
      customerName: customerName,
      addressCity: addressCity,
      contactNo: contactNo,
      sampleOutNo: sampleOutNo,
      date: _selectedDate.isNotEmpty ? _selectedDate : DateFormat('yyyy-MM-dd').format(DateTime.now()),
      returnDate: _returnDate.isNotEmpty ? _returnDate : _selectedDate,
      items: items,
      isSampleIn: false,
    );
  }
}
