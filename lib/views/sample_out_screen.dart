import 'dart:async';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../l10n/l10n_extension.dart';
import '../models/delivery_challan.dart';
import '../models/bulk_item.dart';
import '../services/rfid_service.dart';
import '../services/db_service.dart';
import '../services/pref_service.dart';
import '../viewmodels/sample_out_view_model.dart';
import 'widgets/scan_bottom_bar.dart';
import 'widgets/sample_out_fields_dialog.dart';
import 'widgets/add_customer_dialog.dart';
import 'widgets/customer_suggestion_box.dart';
import 'widgets/challan_details_dialog.dart';
import '../utils/client_item_display.dart';
import '../utils/client_item_entry.dart';
import '../utils/tag_scan_batcher.dart';
import '../utils/barcode_scan_mixin.dart';
import '../utils/stretch_table_widths.dart';
import '../utils/mrp_display.dart';
import '../utils/tray_scan_auto_stop.dart';
import '../utils/user_facing_error.dart';
import 'widgets/sample_print_pdf.dart';

class SampleOutScreen extends StatefulWidget {
  const SampleOutScreen({super.key});

  @override
  State<SampleOutScreen> createState() => _SampleOutScreenState();
}

class _SampleOutScreenState extends State<SampleOutScreen> with BarcodeScanMixin {
  final RfidService _rfidService = RfidService();
  final FocusNode _focusNode = FocusNode();
  final TextEditingController _customerSearchCtrl = TextEditingController();
  final TextEditingController _itemCodeCtrl = TextEditingController();
  final FocusNode _itemCodeFocus = FocusNode();
  StreamSubscription? _rfidSubscription;
  StreamSubscription? _triggerSubscription;
  bool _showSuggestions = false;
  bool _showItemSuggestions = false;
  int _power = 30;
  bool _isSingleScan = false;
  List<BulkItem> _itemSuggestions = [];
  late final TrayGscanAutoStopController _trayAutoStop;
  late final TagScanBatcher _tagBatcher;
  Timer? _suggestTimer;

  final ScrollController _leftVScroll = ScrollController();
  final ScrollController _dataVScroll = ScrollController();
  final ScrollController _actionVScroll = ScrollController();
  final ScrollController _tableHScroll = ScrollController();
  ScrollController? _activeVScrollController;

  @override
  void initState() {
    super.initState();
    _trayAutoStop = TrayGscanAutoStopController(
      rfidService: _rfidService,
      onStop: () async {
        if (!mounted) return;
        await _stopGscan(context.read<SampleOutViewModel>());
      },
    );
    _tagBatcher = TagScanBatcher(
      onFlush: (tags) {
        if (!mounted) return;
        final vm = context.read<SampleOutViewModel>();
        final single = _isSingleScan;
        if (!single && !vm.liveScanEnabled) return;
        if (!single) {
          final db = context.read<DbService>();
          _trayAutoStop.afterBatch(
            tags,
            (tag) => db.findBulkItemByScanKeySync(tag) != null,
          );
        }
        unawaited(_handleFlushedTags(vm, tags, single: single));
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final vm = context.read<SampleOutViewModel>();
      if (vm.customers.isEmpty) {
        await vm.loadMasterData();
      }
      if (vm.selectedCustomer != null) {
        _customerSearchCtrl.text =
            '${vm.selectedCustomer!.firstName ?? ''} ${vm.selectedCustomer!.lastName ?? ''}'.trim();
      }
    });

    _rfidSubscription = _rfidService.tagsStream.listen((epc) {
      if (!_isSingleScan && !_rfidService.isScanning) return;
      _tagBatcher.add(epc);
      if (_isSingleScan) _tagBatcher.flushNow();
    });

    _triggerSubscription = _rfidService.triggerStream.listen((_) {
      if (mounted) {
        _isSingleScan = false;
        _toggleGscan(context.read<SampleOutViewModel>());
      }
    });

    bindBarcodeScanner();

    _leftVScroll.addListener(_syncLeft);
    _dataVScroll.addListener(_syncData);
    _actionVScroll.addListener(_syncAction);
  }

  void _syncLeft() {
    if (_activeVScrollController == _leftVScroll) {
      if (_dataVScroll.hasClients) _dataVScroll.jumpTo(_leftVScroll.offset);
      if (_actionVScroll.hasClients) _actionVScroll.jumpTo(_leftVScroll.offset);
    }
  }

  void _syncData() {
    if (_activeVScrollController == _dataVScroll) {
      if (_leftVScroll.hasClients) _leftVScroll.jumpTo(_dataVScroll.offset);
      if (_actionVScroll.hasClients) _actionVScroll.jumpTo(_dataVScroll.offset);
    }
  }

  void _syncAction() {
    if (_activeVScrollController == _actionVScroll) {
      if (_leftVScroll.hasClients) _leftVScroll.jumpTo(_actionVScroll.offset);
      if (_dataVScroll.hasClients) _dataVScroll.jumpTo(_actionVScroll.offset);
    }
  }

  @override
  void onBarcodeScanned(String code) {
    _itemCodeCtrl.text = code;
    setState(() => _showItemSuggestions = false);
    unawaited(_addItemByBarcode(code));
  }

  Future<void> _addItemByBarcode(String code) async {
    final error = await context.read<SampleOutViewModel>().addProductByCodeOrRfid(code);
    if (!mounted) return;
    _handleItemCodeLookupResult(error);
  }

  void _handleItemCodeLookupResult(String? error) {
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
    }
    final alreadyInList =
        error != null && error.toLowerCase().contains('already');
    if (error == null || alreadyInList) {
      _itemCodeCtrl.clear();
      setState(() => _showItemSuggestions = false);
      _itemCodeFocus.unfocus();
    }
  }

  void _clearItemCodeField() {
    _itemCodeCtrl.clear();
    _showItemSuggestions = false;
    _itemSuggestions = [];
  }

  @override
  void dispose() {
    unbindBarcodeScanner();
    _tagBatcher.dispose();
    _suggestTimer?.cancel();
    _rfidSubscription?.cancel();
    _triggerSubscription?.cancel();
    _rfidService.stopScanning();
    _customerSearchCtrl.dispose();
    _itemCodeCtrl.dispose();
    _itemCodeFocus.dispose();
    _focusNode.dispose();
    _leftVScroll.dispose();
    _dataVScroll.dispose();
    _actionVScroll.dispose();
    _tableHScroll.dispose();
    super.dispose();
  }

  Future<void> _handleFlushedTags(
    SampleOutViewModel vm,
    List<String> tags, {
    required bool single,
  }) async {
    final added = await vm.processScannedTags(tags, fromLiveScan: !single);
    if (!mounted) return;
    if (single && added > 0 && _isSingleScan) {
      _isSingleScan = false;
      unawaited(_stopGscan(vm, waitForHardware: false));
    }
  }

  Future<void> _stopGscan(SampleOutViewModel vm, {bool waitForHardware = true}) async {
    vm.abortLiveScan();
    _tagBatcher.discardPending();
    if (mounted) setState(() {});
    if (waitForHardware) {
      await _rfidService.stopScanning();
      if (mounted) setState(() {});
      return;
    }
    unawaited(_rfidService.stopScanning().then((_) {
      if (mounted) setState(() {});
    }));
  }

  void _toggleGscan(SampleOutViewModel vm) async {
    if (_rfidService.isScanning) {
      await _stopGscan(vm);
      return;
    }

    await _rfidService.clearSearchTags();
    await _rfidService.clearMatchEpcs();
    final started = await _rfidService.startScanning(
      power: _power,
      inventory: !_isSingleScan,
    );
    if (started && _rfidService.isScanning) {
      vm.beginLiveScan();
      _trayAutoStop.onScanStarted();
    }
    if (mounted) setState(() {});
    if (!started && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.sRead.failedToStartRfidScanner)),
      );
    }
  }

  Widget _gradientBorder({required Widget child, double radius = 10, Color fill = Colors.white}) {
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [Color(0xFF5231A7), Color(0xFFD32940)]),
        borderRadius: BorderRadius.circular(radius),
      ),
      padding: const EdgeInsets.all(1),
      child: Container(
        decoration: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(radius - 1)),
        child: child,
      ),
    );
  }

  void _showFieldsDialog(SampleOutViewModel vm) {
    showAppDialog(
      context: context,
      builder: (context) => SampleOutFieldsDialog(
        initialDate: vm.selectedDate,
        initialReturnDate: vm.returnDate,
        initialDescription: vm.description,
        title: context.sRead.sampleOutFields,
        onConfirm: (fields) {
          vm.setSampleOutFields(
            date: fields['date'] ?? '',
            returnDate: fields['returnDate'] ?? '',
            description: fields['description'] ?? '',
          );
        },
      ),
    );
  }

  void _showItemEditDialog(int index, ChallanDetailsModel item, SampleOutViewModel vm) {
    showAppDialog(
      context: context,
      builder: (context) => ChallanDetailsDialog(
        item: item,
        branches: const [],
        dailyRates: vm.dailyRates,
        title: context.sRead.sampleOutDetails,
        onSave: (updated) => vm.updateProductItemDetails(index, updated),
      ),
    );
  }

  void _showAddCustomerDialog() {
    final s = context.sRead;
    showAppDialog(
      context: context,
      builder: (context) {
        return AddCustomerDialog(
          title: s.customerProfile,
          onSave: (req) async {
            final vm = context.read<SampleOutViewModel>();
            final cc = context.read<PrefService>().getEmployee()?.clientCode ?? '';
            final payload = {
              'FirstName': req['FirstName'],
              'MiddleName': '',
              'LastName': req['LastName'],
              'Email': req['Email'],
              'CustomerLoginId': req['Email'],
              'Password': '',
              'Gender': '',
              'CustomerSlabId': 0,
              'CreditPeriodId': 0,
              'RateOfInterestId': 0,
              'Mobile': req['Mobile'],
              'OnlineStatus': 'Active',
              'DateOfBirth': '',
              'AdvanceAmount': '0',
              'BalanceAmount': '0',
              'CurrAddStreet': req['PerAddStreet'],
              'Area': '',
              'PerAddTown': '',
              'City': req['City'],
              'CurrAddState': req['CurrAddState'],
              'CurrAddPincode': '',
              'PerAddStreet': '',
              'PerAddState': '',
              'PerAddPincode': '',
              'Country': req['Country'],
              'PerAddCountry': '',
              'AadharNo': '',
              'Discount': '0',
              'CreditPeriod': '0',
              'PanNo': req['PanNo'],
              'FineGold': '0',
              'FineSilver': '0',
              'GstNo': req['GstNo'],
              'ClientCode': cc,
              'VendorId': 0,
              'Remark': '',
              'AddToVendor': false,
              'Id': 0,
            };
            final success = await vm.addCustomerProfile(payload);
            if (!mounted) return;
            if (success) {
              Navigator.pop(context);
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s.customerAddedSuccessfully)));
            } else {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(vm.errorMessage ?? s.errorAddingCustomer)));
            }
          },
        );
      },
    );
  }

  void _confirmDeleteItem(SampleOutViewModel vm, int idx) {
    final s = context.sRead;
    showAppDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.white,
        title: Text(s.deleteItem, style: GoogleFonts.poppins(fontWeight: FontWeight.bold)),
        content: Text(s.removeItemFromSampleOut, style: GoogleFonts.poppins()),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(s.cancel, style: GoogleFonts.poppins(color: Colors.grey))),
          TextButton(
            onPressed: () {
              vm.removeProductItem(idx);
              Navigator.pop(context);
            },
            child: Text(s.delete, style: GoogleFonts.poppins(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  Widget _tableCell(String text, {Color color = Colors.black54, FontWeight weight = FontWeight.normal, double width = 80}) {
    return Container(
      width: width,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.centerLeft,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: GoogleFonts.poppins(fontSize: 11, color: color, fontWeight: weight),
      ),
    );
  }

  Widget _buildCustomerInput(SampleOutViewModel vm) {
    final s = context.s;
    final query = _customerSearchCtrl.text.toLowerCase().trim();
    final visible = filterCustomersByName(vm.customers, query);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: CustomerSuggestionBox(
        show: _showSuggestions,
        customers: visible,
        detail: CustomerSuggestionDetail.mobileGst,
        onDismiss: () => setState(() => _showSuggestions = false),
        onSelected: (c) {
          vm.setSelectedCustomer(c);
          _customerSearchCtrl.text = customerDisplayName(c);
          setState(() => _showSuggestions = false);
          _focusNode.unfocus();
        },
        field: _gradientBorder(
            child: SizedBox(
              height: 35,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    const Icon(Icons.search, color: Colors.grey, size: 16),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        controller: _customerSearchCtrl,
                        focusNode: _focusNode,
                        style: GoogleFonts.poppins(fontSize: 13, color: Colors.black),
                        decoration: InputDecoration(
                          isCollapsed: true,
                          border: InputBorder.none,
                          hintText: s.enterCustomerName,
                          hintStyle: GoogleFonts.poppins(fontSize: 13, color: Colors.grey),
                        ),
                        onTap: () {
                          if (vm.customers.isEmpty) {
                            unawaited(vm.loadMasterData());
                          }
                          setState(() => _showSuggestions = true);
                        },
                        onChanged: (_) => setState(() => _showSuggestions = true),
                      ),
                    ),
                    if (_customerSearchCtrl.text.isEmpty)
                      InkWell(
                        onTap: _showAddCustomerDialog,
                        child: const Padding(padding: EdgeInsets.all(4), child: Icon(Icons.add, color: Colors.grey, size: 18)),
                      )
                    else
                      InkWell(
                        onTap: () {
                          _customerSearchCtrl.clear();
                          vm.setSelectedCustomer(null);
                          setState(() => _showSuggestions = false);
                          _focusNode.unfocus();
                        },
                        child: const Padding(padding: EdgeInsets.all(4), child: Icon(Icons.clear, color: Colors.grey, size: 18)),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ),
    );
  }

  Widget _buildItemCodeRow(SampleOutViewModel vm) {
    final s = context.s;
    final suggestions = _itemSuggestions;
    final productTitleClient = ClientItemEntry.isLs000729(context);

    Future<void> addByCode(String code) async {
      final error = await vm.addProductByCodeOrRfid(code);
      if (!mounted) return;
      _handleItemCodeLookupResult(error);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 11,
                child: _gradientBorder(
                  child: SizedBox(
                    height: 35,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _itemCodeCtrl,
                              focusNode: _itemCodeFocus,
                              style: GoogleFonts.poppins(fontSize: 13, color: Colors.black),
                              decoration: InputDecoration(
                                isCollapsed: true,
                                border: InputBorder.none,
                                hintText: productTitleClient ? s.enterRfidProductTitle : s.enterRfidItemcode,
                                hintStyle: GoogleFonts.poppins(fontSize: 12, color: Colors.grey),
                              ),
                              onChanged: (v) {
                                _suggestTimer?.cancel();
                                if (v.trim().isEmpty) {
                                  setState(() {
                                    _itemSuggestions = [];
                                    _showItemSuggestions = false;
                                  });
                                  return;
                                }
                                _suggestTimer = Timer(const Duration(milliseconds: 250), () async {
                                  final results = await context
                                      .read<DbService>()
                                      .searchBulkItemsByCodePrefix(
                                        v,
                                        limit: 100,
                                        includeProductTitle: productTitleClient,
                                      );
                                  if (!mounted) return;
                                  setState(() {
                                    _itemSuggestions = results;
                                    _showItemSuggestions = results.isNotEmpty;
                                  });
                                });
                              },
                              onSubmitted: addByCode,
                            ),
                          ),
                          InkWell(
                            onTap: () {
                              if (_itemCodeCtrl.text.isNotEmpty) {
                                _itemCodeCtrl.clear();
                                setState(() => _showItemSuggestions = false);
                              } else if (productTitleClient) {
                                unawaited(ClientItemEntry.openDeviceOrPhoneScanner(
                                  context: context,
                                  barcodeRfid: barcodeRfid,
                                  onCode: onBarcodeScanned,
                                ));
                              } else {
                                unawaited(startBarcodeFromIcon());
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(
                                _itemCodeCtrl.text.isNotEmpty ? Icons.clear : Icons.qr_code_scanner,
                                color: Colors.grey,
                                size: 18,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 8,
                child: GestureDetector(
                  onTap: () => _showFieldsDialog(vm),
                  child: _gradientBorder(
                    radius: 8,
                    child: SizedBox(
                      height: 35,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(s.sampleOutFields, style: GoogleFonts.poppins(fontSize: 12, color: Colors.grey)),
                          const SizedBox(width: 4),
                          const Icon(Icons.tune, size: 20, color: Colors.grey),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_showItemSuggestions && suggestions.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 4),
              constraints: const BoxConstraints(maxHeight: 220),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.15), blurRadius: 6, offset: const Offset(0, 3))],
              ),
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: suggestions.length,
                itemBuilder: (context, i) {
                  final b = suggestions[i];
                  final display = ClientItemEntry.suggestionLabel(
                    b,
                    productTitleClient: productTitleClient,
                  );
                  final addKey = ClientItemEntry.suggestionAddKey(
                    b,
                    productTitleClient: productTitleClient,
                  );
                  final subtitle = productTitleClient
                      ? ClientItemEntry.suggestionSubtitle(b)
                      : '';
                  return InkWell(
                    onTap: () => addByCode(addKey),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(display, style: GoogleFonts.poppins(fontSize: 13, color: Colors.black)),
                          if (subtitle.isNotEmpty)
                            Text(subtitle, style: GoogleFonts.poppins(fontSize: 11, color: Colors.grey)),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildProductTable(SampleOutViewModel vm) {
    final s = context.s;
    final items = vm.productList;

    const leftW = 45.0;
    const actionW = 75.0;
    final baseWidths = <double>[90, 60, 60, 60, 60, 60, 70, 50, 50, 70];

    double sum(String Function(ChallanDetailsModel) sel) =>
        items.fold(0.0, (s, it) => s + (double.tryParse(sel(it)) ?? 0.0));

    final totalTWt = sum((it) => it.totalWt);
    final totalGross = sum((it) => it.grossWt);
    final totalStone = sum((it) => it.totalStoneWeight.isNotEmpty ? it.totalStoneWeight : it.stoneAmt);
    final totalDiamond = sum((it) => it.diamondWt.isNotEmpty ? it.diamondWt : it.totalDiamondWeight);
    final totalNet = sum((it) => it.netWt);
    final totalFine = sum((it) => it.fineWastageWt);
    final totalQty = items.fold(0, (s, it) => s + (it.qty <= 0 ? 1 : it.qty));
    final totalPcs = items.fold(0, (s, it) => s + it.pcs);
    final totalMrp = sum((it) => it.mrp);

    return Container(
      color: Colors.white,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final available = (constraints.maxWidth - leftW - actionW).clamp(0.0, double.infinity);
          final w = stretchColumnWidths(baseWidths, available);
          final colItemcode = w[0];
          final colTWt = w[1];
          final colGwt = w[2];
          final colSwt = w[3];
          final colDwt = w[4];
          final colNwt = w[5];
          final colFwWt = w[6];
          final colQty = w[7];
          final colPcs = w[8];
          final colMrp = w[9];
          final scrollableWidth = w.fold<double>(0, (a, b) => a + b);

          return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: leftW,
            child: Column(
              children: [
                Container(
                  height: 40,
                  color: const Color(0xFF2E2E2E),
                  alignment: Alignment.center,
                  child: Text(s.headerSno, style: GoogleFonts.poppins(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
                ),
                Expanded(
                  child: items.isEmpty
                      ? const SizedBox.shrink()
                      : Listener(
                          onPointerDown: (_) => _activeVScrollController = _leftVScroll,
                          child: ListView.builder(
                            controller: _leftVScroll,
                            itemCount: items.length,
                            itemBuilder: (context, idx) => Container(
                              height: 38,
                              decoration: BoxDecoration(
                                color: idx % 2 == 0 ? const Color(0xFFF4F4F4) : Colors.white,
                                border: Border(bottom: BorderSide(color: Colors.grey[200]!)),
                              ),
                              alignment: Alignment.center,
                              child: Text('${idx + 1}', style: GoogleFonts.poppins(fontSize: 11)),
                            ),
                          ),
                        ),
                ),
                Container(
                  height: 34,
                  color: const Color(0xFF2E2E2E),
                  alignment: Alignment.center,
                  child: Text(s.total, style: GoogleFonts.poppins(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              controller: _tableHScroll,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: scrollableWidth,
                child: Column(
                  children: [
                    Container(
                      height: 40,
                      color: const Color(0xFF2E2E2E),
                      child: Row(
                        children: [
                          _tableCell(ClientItemDisplay.header(context, s.itemcode), color: Colors.white, weight: FontWeight.bold, width: colItemcode),
                          _tableCell(s.headerTWt, color: Colors.white, weight: FontWeight.bold, width: colTWt),
                          _tableCell(s.headerGwt, color: Colors.white, weight: FontWeight.bold, width: colGwt),
                          _tableCell(s.headerSwt, color: Colors.white, weight: FontWeight.bold, width: colSwt),
                          _tableCell(s.headerDwt, color: Colors.white, weight: FontWeight.bold, width: colDwt),
                          _tableCell(s.headerNwt, color: Colors.white, weight: FontWeight.bold, width: colNwt),
                          _tableCell(s.headerFwWt, color: Colors.white, weight: FontWeight.bold, width: colFwWt),
                          _tableCell(s.headerQty, color: Colors.white, weight: FontWeight.bold, width: colQty),
                          _tableCell(s.headerPcs, color: Colors.white, weight: FontWeight.bold, width: colPcs),
                          _tableCell(s.mrp, color: Colors.white, weight: FontWeight.bold, width: colMrp),
                        ],
                      ),
                    ),
                    Expanded(
                      child: items.isEmpty
                          ? Center(child: Text(s.noItemsAdded, style: GoogleFonts.poppins(color: Colors.grey, fontSize: 13)))
                          : Listener(
                              onPointerDown: (_) => _activeVScrollController = _dataVScroll,
                              child: ListView.builder(
                                controller: _dataVScroll,
                                itemCount: items.length,
                                itemBuilder: (context, idx) {
                                  final item = items[idx];
                                  return GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => _showItemEditDialog(idx, item, vm),
                                    child: Container(
                                      height: 38,
                                      decoration: BoxDecoration(
                                        color: idx % 2 == 0 ? const Color(0xFFF4F4F4) : Colors.white,
                                        border: Border(bottom: BorderSide(color: Colors.grey[200]!)),
                                      ),
                                      child: Row(
                                        children: [
                                          _tableCell(
                                            ClientItemDisplay.valueFor(
                                              context,
                                              itemCode: item.itemCode,
                                              productTitle: item.productTitle,
                                              productName: item.productName,
                                            ),
                                            width: colItemcode,
                                            weight: FontWeight.bold,
                                            color: Colors.black87,
                                          ),
                                          _tableCell(item.totalWt, width: colTWt),
                                          _tableCell(item.grossWt, width: colGwt),
                                          _tableCell(item.totalStoneWeight.isNotEmpty ? item.totalStoneWeight : item.stoneAmt, width: colSwt),
                                          _tableCell(item.diamondWt.isNotEmpty ? item.diamondWt : item.totalDiamondWeight, width: colDwt),
                                          _tableCell(item.netWt, width: colNwt),
                                          _tableCell(item.fineWastageWt, width: colFwWt),
                                          _tableCell('${item.qty <= 0 ? 1 : item.qty}', width: colQty),
                                          _tableCell('${item.pcs}', width: colPcs),
                                          _tableCell(mrpDisplay(item.mrp), width: colMrp),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                    ),
                    Container(
                      height: 34,
                      color: const Color(0xFF2E2E2E),
                      child: Row(
                        children: [
                          _tableCell('${items.length} ${s.itemsLabel}', color: Colors.white, weight: FontWeight.bold, width: colItemcode),
                          _tableCell(totalTWt.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colTWt),
                          _tableCell(totalGross.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colGwt),
                          _tableCell(totalStone.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colSwt),
                          _tableCell(totalDiamond.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colDwt),
                          _tableCell(totalNet.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colNwt),
                          _tableCell(totalFine.toStringAsFixed(3), color: Colors.white, weight: FontWeight.bold, width: colFwWt),
                          _tableCell('$totalQty', color: Colors.white, weight: FontWeight.bold, width: colQty),
                          _tableCell('$totalPcs', color: Colors.white, weight: FontWeight.bold, width: colPcs),
                          _tableCell(totalMrp > 0 ? totalMrp.toStringAsFixed(2) : '', color: Colors.white, weight: FontWeight.bold, width: colMrp),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SizedBox(
            width: actionW,
            child: Column(
              children: [
                Container(
                  height: 40,
                  color: const Color(0xFF2E2E2E),
                  alignment: Alignment.center,
                  child: Text(s.action, style: GoogleFonts.poppins(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
                ),
                Expanded(
                  child: items.isEmpty
                      ? const SizedBox.shrink()
                      : Listener(
                          onPointerDown: (_) => _activeVScrollController = _actionVScroll,
                          child: ListView.builder(
                            controller: _actionVScroll,
                            itemCount: items.length,
                            itemBuilder: (context, idx) => Container(
                              height: 38,
                              decoration: BoxDecoration(
                                color: idx % 2 == 0 ? const Color(0xFFF4F4F4) : Colors.white,
                                border: Border(bottom: BorderSide(color: Colors.grey[200]!)),
                              ),
                              child: Center(
                                child: GestureDetector(
                                  onTap: () => _confirmDeleteItem(vm, idx),
                                  child: const Icon(Icons.delete, color: Colors.red, size: 18),
                                ),
                              ),
                            ),
                          ),
                        ),
                ),
                Container(height: 34, color: const Color(0xFF2E2E2E)),
              ],
            ),
          ),
        ],
      );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<SampleOutViewModel>();
    final s = context.s;
    final isEditMode = vm.selectedSampleOut != null;

    return Scaffold(
      backgroundColor: Colors.white,
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        titleSpacing: 0,
        flexibleSpace: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(colors: [Color(0xFF5231A7), Color(0xFFD32940)]),
          ),
        ),
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () {
            vm.clearSampleOut();
            Navigator.pop(context);
          },
        ),
        title: Text(
          isEditMode ? s.editSampleOut : s.createSampleOut,
          style: GoogleFonts.poppins(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600),
        ),
        actions: [
          PopupMenuButton<int>(
            tooltip: s.rfidPower,
            color: Colors.white,
            constraints: const BoxConstraints(maxHeight: 320, minWidth: 60),
            onSelected: (val) {
              setState(() => _power = val);
              _rfidService.setPower(val);
            },
            itemBuilder: (context) => List.generate(30, (i) => i + 1)
                .map((p) => PopupMenuItem<int>(value: p, height: 36, child: Text('$p', style: GoogleFonts.poppins(fontSize: 14))))
                .toList(),
            child: Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4)),
              child: Text('$_power', style: GoogleFonts.poppins(color: Colors.red, fontSize: 14, fontWeight: FontWeight.bold)),
            ),
          ),
          const SizedBox(width: 12),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: 4),
            _buildCustomerInput(vm),
            const SizedBox(height: 4),
            _buildItemCodeRow(vm),
            const SizedBox(height: 4),
            Expanded(child: _buildProductTable(vm)),
          ],
        ),
      ),
      bottomNavigationBar: ScanBottomBar(
        isScanning: _rfidService.isScanning && _isSingleScan,
        isBulkScanning: _rfidService.isScanning && !_isSingleScan,
        isEditMode: isEditMode,
        onSave: () async {
          final sRead = context.sRead;
          try {
            final isEditMode = vm.selectedSampleOut != null;
            if (isEditMode) {
              final success = await vm.updateSampleOutRecord();
              if (!mounted) return;
              if (success) {
                final printData = vm.buildSampleOutPrintData(
                  sampleOutNo: vm.selectedSampleOut?.sampleOutNo ?? '',
                );
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(sRead.sampleOutUpdatedSuccessfully)),
                );
                await printSamplePrintPdf(context: context, data: printData);
                if (!mounted) return;
                vm.clearSampleOut();
                _customerSearchCtrl.clear();
                Navigator.pop(context);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                      content: Text(UserFacingError.fromMessage(
                    vm.errorMessage,
                    fallback: sRead.failedToUpdateSampleOut,
                    noInternetMessage: sRead.noInternetConnection,
                  ))),
                );
              }
              return;
            }

            final response = await vm.submitSampleOut();
            if (!mounted) return;
            if (response != null) {
              final sampleNo = response['SampleOutNo']?.toString() ?? '';
              final printData = vm.buildSampleOutPrintData(
                sampleOutNo: sampleNo,
                apiResponse: response,
              );
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(sRead.sampleOutSavedSuccessfully)),
              );
              await printSamplePrintPdf(context: context, data: printData);
              if (!mounted) return;
              vm.clearSampleOut();
              _customerSearchCtrl.clear();
              Navigator.pop(context);
            } else {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                    content: Text(UserFacingError.fromMessage(
                  vm.errorMessage,
                  fallback: sRead.failedToSaveSampleOut,
                  noInternetMessage: sRead.noInternetConnection,
                ))),
              );
            }
          } catch (e) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(UserFacingError.of(
              e,
              noInternetMessage: sRead.noInternetConnection,
            ))));
          }
        },
        onList: () {
          vm.clearSampleOut();
          Navigator.pop(context);
        },
        onScan: () async {
          if (_rfidService.isScanning && !_isSingleScan) {
            await _rfidService.stopScanning();
            if (mounted) setState(() {});
            _isSingleScan = true;
            _toggleGscan(vm);
            return;
          }
          if (_rfidService.isScanning) {
            _isSingleScan = false;
            _toggleGscan(vm);
          } else {
            _isSingleScan = true;
            _toggleGscan(vm);
          }
        },
        onGscan: () async {
          if (_rfidService.isScanning && _isSingleScan) {
            await _rfidService.stopScanning();
            if (mounted) setState(() {});
            _isSingleScan = false;
            _toggleGscan(vm);
            return;
          }
          _isSingleScan = false;
          _toggleGscan(vm);
        },
        onReset: () async {
          if (_rfidService.isScanning) {
            await _rfidService.stopScanning();
            if (mounted) setState(() {});
          }
          vm.clearSampleOut();
          _customerSearchCtrl.clear();
          _clearItemCodeField();
          if (mounted) setState(() {});
        },
      ),
    );
  }
}
