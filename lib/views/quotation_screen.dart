import 'dart:async';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../l10n/l10n_extension.dart';
import '../models/order_item.dart';
import '../models/bulk_item.dart';
import '../services/rfid_service.dart';
import '../services/pref_service.dart';
import '../services/db_service.dart';
import '../viewmodels/quotation_view_model.dart';
import 'widgets/scan_bottom_bar.dart';
import 'widgets/order_details_dialog.dart';
import 'widgets/add_customer_dialog.dart';
import 'widgets/quotation_pdf.dart';
import '../utils/client_item_display.dart';
import '../utils/tag_scan_batcher.dart';
import '../utils/mrp_display.dart';
import '../utils/barcode_scan_mixin.dart';
import '../utils/tray_scan_auto_stop.dart';
import '../utils/user_facing_error.dart';
import 'widgets/order_bulk_details_dialog.dart';

const _brandGradient = LinearGradient(
  colors: [Color(0xFF5231A7), Color(0xFFD32940)],
);

class QuotationScreen extends StatefulWidget {
  const QuotationScreen({super.key});

  @override
  State<QuotationScreen> createState() => _QuotationScreenState();
}

class _QuotationScreenState extends State<QuotationScreen> with BarcodeScanMixin {
  final _customerSearchCtrl = TextEditingController();
  final _itemCodeCtrl = TextEditingController();
  final _focusNode = FocusNode();
  final _itemCodeFocus = FocusNode();

  final _rfidService = RfidService();
  StreamSubscription? _rfidSubscription;
  StreamSubscription? _triggerSubscription;

  final _tableHScroll = ScrollController();
  final _dataVScroll = ScrollController();
  final _actionVScroll = ScrollController();
  bool _syncingVScroll = false;

  bool _showSuggestions = false;
  bool _showItemSuggestions = false;
  int _power = 30;
  bool _isSingleScan = false;

  List<BulkItem> _itemSuggestions = [];
  late final TrayGscanAutoStopController _trayAutoStop;
  late final TagScanBatcher _tagBatcher;
  Timer? _suggestTimer;

  @override
  void initState() {
    super.initState();
    _trayAutoStop = TrayGscanAutoStopController(
      rfidService: _rfidService,
      onStop: () async {
        if (!mounted) return;
        await _stopGscan(context.read<QuotationViewModel>());
      },
    );
    _tagBatcher = TagScanBatcher(
      onFlush: (tags) {
        if (!mounted) return;
        final vm = context.read<QuotationViewModel>();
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
      if (mounted) {
        final vm = context.read<QuotationViewModel>();
        await vm.loadMasterData();
        if (vm.isEditMode && vm.selectedCustomer != null) {
          final c = vm.selectedCustomer!;
          setState(() {
            _customerSearchCtrl.text = '${c.firstName ?? ''} ${c.lastName ?? ''}'.trim();
          });
        }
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
        _toggleGscan(context.read<QuotationViewModel>());
      }
    });

    bindBarcodeScanner();

    _dataVScroll.addListener(() => _syncVScroll(_dataVScroll, _actionVScroll));
    _actionVScroll.addListener(() => _syncVScroll(_actionVScroll, _dataVScroll));
  }

  @override
  void onBarcodeScanned(String code) {
    _itemCodeCtrl.text = code;
    setState(() => _showItemSuggestions = false);
    unawaited(_addItemByBarcode(code));
  }

  Future<void> _addItemByBarcode(String code) async {
    final error = await context.read<QuotationViewModel>().addProductByCodeOrRfid(code);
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

  void _syncVScroll(ScrollController from, ScrollController to) {
    if (_syncingVScroll) return;
    if (!to.hasClients) return;
    if (to.offset == from.offset) return;
    _syncingVScroll = true;
    to.jumpTo(from.offset.clamp(to.position.minScrollExtent, to.position.maxScrollExtent));
    _syncingVScroll = false;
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
    _focusNode.dispose();
    _itemCodeFocus.dispose();
    _tableHScroll.dispose();
    _dataVScroll.dispose();
    _actionVScroll.dispose();
    super.dispose();
  }

  void _showAddCustomerDialog() {
    final s = context.sRead;
    showAppDialog(
      context: context,
      builder: (context) {
        return AddCustomerDialog(
          title: s.customerProfile,
          onSave: (req) async {
            final vm = context.read<QuotationViewModel>();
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
              'Id': 0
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

  void _showItemEditDialog(OrderItem item, int index) {
    final vm = context.read<QuotationViewModel>();
    showAppDialog(
      context: context,
      builder: (context) => OrderDetailsDialog(
        item: item,
        branches: vm.branches,
        dailyRates: vm.dailyRates,
        title: context.sRead.quotationDetails,
        showDates: false,
        onSave: (updated) => vm.updateItem(index, updated),
      ),
    );
  }

  void _showBulkEditDialog() {
    final vm = context.read<QuotationViewModel>();
    final s = context.sRead;
    if (vm.productList.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(s.addAtLeastOneQuotationItem)));
      return;
    }
    showAppDialog(
      context: context,
      builder: (context) {
        return OrderBulkDetailsDialog(
          branches: vm.branches,
          dailyRates: vm.dailyRates,
          title: s.quotationDetails,
          showDates: false,
          onConfirm: (fields) {
            vm.updateAllItemsDetails(
              branchId: fields['branchId'],
              branchName: fields['branchName'],
              exhibition: fields['exhibition'],
              remark: fields['remark'],
              purity: fields['purity'],
              size: fields['size'],
              length: fields['length'],
              color: fields['color'],
              screw: fields['screw'],
              polish: fields['polish'],
              wastage: fields['wastage'],
              orderDate: fields['orderDate'] ?? '',
              deliverDate: fields['deliverDate'] ?? '',
            );
          },
        );
      },
    );
  }

  Future<void> _handleFlushedTags(
    QuotationViewModel vm,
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

  Future<void> _stopGscan(QuotationViewModel vm, {bool waitForHardware = true}) async {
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

  void _toggleGscan(QuotationViewModel vm) async {
    if (_rfidService.isScanning) {
      await _stopGscan(vm);
      return;
    }

    if (!mounted) return;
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
      decoration: BoxDecoration(gradient: _brandGradient, borderRadius: BorderRadius.circular(radius)),
      padding: const EdgeInsets.all(1),
      child: Container(
        decoration: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(radius - 1)),
        child: child,
      ),
    );
  }

  PreferredSizeWidget _buildGradientTopBar() {
    return AppBar(
      automaticallyImplyLeading: false,
      titleSpacing: 0,
      flexibleSpace: Container(decoration: const BoxDecoration(gradient: _brandGradient)),
      backgroundColor: Colors.transparent,
      elevation: 0,
      leading: IconButton(
        icon: const Icon(Icons.arrow_back, color: Colors.white),
        onPressed: () {
          context.read<QuotationViewModel>().clearEditMode();
          Navigator.pop(context);
        },
      ),
      title: Text(
        context.s.quotations,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: GoogleFonts.poppins(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600),
      ),
      actions: [
        PopupMenuButton<int>(
          tooltip: context.s.rfidPower,
          color: Colors.white,
          constraints: const BoxConstraints(maxHeight: 320, minWidth: 60),
          onSelected: (val) {
            setState(() => _power = val);
            _rfidService.setPower(val);
          },
          itemBuilder: (context) => List.generate(30, (i) => i + 1)
              .map((p) => PopupMenuItem<int>(
                    value: p,
                    height: 36,
                    child: Text('$p', style: GoogleFonts.poppins(fontSize: 14)),
                  ))
              .toList(),
          child: Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4)),
            child: Text('$_power',
                style: GoogleFonts.poppins(color: Colors.red, fontSize: 14, fontWeight: FontWeight.bold)),
          ),
        ),
        const SizedBox(width: 12),
      ],
    );
  }

  Widget _buildCustomerInput(QuotationViewModel vm) {
    final s = context.s;
    final query = _customerSearchCtrl.text.toLowerCase().trim();
    final visible = vm.customers.where((c) {
      final fullName = '${c.firstName ?? ''} ${c.lastName ?? ''}'.toLowerCase();
      return query.isEmpty || fullName.contains(query);
    }).toList();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _gradientBorder(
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
                        onChanged: (v) => setState(() => _showSuggestions = true),
                      ),
                    ),
                    if (_customerSearchCtrl.text.isEmpty)
                      InkWell(
                        onTap: _showAddCustomerDialog,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(Icons.add, color: Colors.grey, size: 18),
                        ),
                      )
                    else
                      InkWell(
                        onTap: () {
                          _customerSearchCtrl.clear();
                          vm.setSelectedCustomer(null);
                          setState(() => _showSuggestions = false);
                          _focusNode.unfocus();
                        },
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(Icons.clear, color: Colors.grey, size: 18),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (_showSuggestions)
            Container(
              margin: const EdgeInsets.only(top: 6),
              constraints: const BoxConstraints(minHeight: 0, maxHeight: 260),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(color: Colors.black.withOpacity(0.15), blurRadius: 6, offset: const Offset(0, 3)),
                ],
              ),
              child: visible.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(s.noItemsFound, style: GoogleFonts.poppins(color: Colors.grey, fontSize: 13)),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      itemCount: visible.length,
                      separatorBuilder: (_, _) => const Divider(height: 1, color: Color(0xFFEAEAEA)),
                      itemBuilder: (context, i) {
                        final c = visible[i];
                        final fullName = '${c.firstName ?? ''} ${c.lastName ?? ''}'.trim();
                        return InkWell(
                          onTap: () {
                            vm.setSelectedCustomer(c);
                            _customerSearchCtrl.text = fullName;
                            setState(() => _showSuggestions = false);
                            _focusNode.unfocus();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            child: Text(fullName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.poppins(fontSize: 13, color: Colors.black)),
                          ),
                        );
                      },
                    ),
            ),
        ],
      ),
    );
  }

  Widget _buildItemCodeRow(QuotationViewModel vm) {
    final s = context.s;
    final suggestions = _itemSuggestions;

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
                                hintText: s.enterRfidItemcode,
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
                                      .searchBulkItemsByCodePrefix(v, limit: 100);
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
                  onTap: _showBulkEditDialog,
                  child: _gradientBorder(
                    radius: 8,
                    child: SizedBox(
                      height: 35,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Flexible(
                              child: Text(
                                s.quotationDetails,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.poppins(fontSize: 13, color: Colors.grey),
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Icon(Icons.tune, size: 20, color: Colors.grey),
                          ],
                        ),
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
                boxShadow: [
                  BoxShadow(color: Colors.black.withOpacity(0.15), blurRadius: 6, offset: const Offset(0, 3)),
                ],
              ),
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: suggestions.length,
                itemBuilder: (context, i) {
                  final b = suggestions[i];
                  final display = b.itemCode.isNotEmpty ? b.itemCode : (b.rfid.isNotEmpty ? b.rfid : b.itemCode);
                  return InkWell(
                    onTap: () => addByCode(display),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Text(display, style: GoogleFonts.poppins(fontSize: 13, color: Colors.black)),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  static const double _cellWidth = 70;
  static const double _actionWidth = 48;
  static const double _rowHeight = 34;
  static const double _headerHeight = 30;
  static const double _footerHeight = 34;
  static const int _dataColCount = 10;

  Widget _tableCell(String text,
      {Color color = Colors.black54, FontWeight weight = FontWeight.normal, double width = _cellWidth}) {
    return SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Text(text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: GoogleFonts.poppins(fontSize: 11, color: color, fontWeight: weight)),
      ),
    );
  }

  Widget _buildProductTable(QuotationViewModel vm) {
    final items = vm.productList;
    final s = context.s;
    final headers = [s.headerPName, ClientItemDisplay.header(context, s.itemcode), s.headerGwt, s.headerNwt, s.headerFwWt, s.colStoneAmt, s.colDiamondAmt, s.mrp, s.itemAmt, s.fieldRfidCode];

    double sum(String? Function(OrderItem) sel) =>
        items.fold(0.0, (s, it) => s + (double.tryParse(sel(it) ?? '') ?? 0.0));
    final totalGross = sum((it) => it.grWt);
    final totalNet = sum((it) => it.nWt);
    final totalFine = sum((it) => it.makingFixedWastage);
    final totalStone = sum((it) => it.stoneAmt);
    final totalDiamond = sum((it) => it.diamondAmt);
    final totalAmt = sum((it) => it.itemAmt);
    final totalMrp = sum((it) => it.mrp);
    final totals = [
      s.total,
      '${items.length}',
      totalGross.toStringAsFixed(3),
      totalNet.toStringAsFixed(3),
      totalFine.toStringAsFixed(3),
      totalStone.toStringAsFixed(2),
      totalDiamond.toStringAsFixed(2),
      totalMrp > 0 ? totalMrp.toStringAsFixed(2) : '',
      totalAmt.toStringAsFixed(2),
      '',
    ];

    return Container(
      color: Colors.white,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Fill tablet width so Action sits flush after RFID (no white gap).
          // On narrow phones keep min width + horizontal scroll.
          final availableForData = (constraints.maxWidth - _actionWidth).clamp(0.0, double.infinity);
          final minDataWidth = _cellWidth * _dataColCount;
          final dataWidth = availableForData > minDataWidth ? availableForData : minDataWidth;
          final cellW = dataWidth / _dataColCount;

          Widget cell(String text, {Color color = Colors.black54, FontWeight weight = FontWeight.normal}) =>
              _tableCell(text, color: color, weight: weight, width: cellW);

          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  controller: _tableHScroll,
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: dataWidth,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          height: _headerHeight,
                          color: const Color(0xFF2E2E2E),
                          child: Row(
                            children: headers
                                .map((h) => cell(h, color: Colors.white, weight: FontWeight.w600))
                                .toList(),
                          ),
                        ),
                        Expanded(
                          child: items.isEmpty
                              ? Center(
                                  child: Text(s.noItemsAdded,
                                      style: GoogleFonts.poppins(color: Colors.grey, fontSize: 13)))
                              : ListView.builder(
                                  controller: _dataVScroll,
                                  padding: EdgeInsets.zero,
                                  itemCount: items.length,
                                  itemBuilder: (context, idx) {
                                    final item = items[idx];
                                    return InkWell(
                                      onTap: () => _showItemEditDialog(item, idx),
                                      child: Container(
                                        height: _rowHeight,
                                        color: idx % 2 == 0 ? const Color(0xFFF4F4F4) : Colors.white,
                                        alignment: Alignment.centerLeft,
                                        child: Row(
                                          children: [
                                            cell(ClientItemDisplay.productNameFor(
                                              context,
                                              productName: item.productName,
                                              productTitle: item.productTitle,
                                              designName: item.designName,
                                              productId: item.productId,
                                              itemCode: item.itemCode,
                                            )),
                                            cell(ClientItemDisplay.valueFor(
                                              context,
                                              itemCode: item.itemCode,
                                              productTitle: item.productTitle,
                                              productName: item.productName,
                                            )),
                                            cell(item.grWt ?? ''),
                                            cell(item.nWt ?? ''),
                                            cell(item.finePlusWt ?? ''),
                                            cell(item.stoneAmt ?? ''),
                                            cell(item.diamondAmt),
                                            cell(mrpDisplay(item.mrp)),
                                            cell(item.itemAmt ?? ''),
                                            cell(item.rfidCode),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                ),
                        ),
                        Container(
                          height: _footerHeight,
                          color: const Color(0xFF2E2E2E),
                          child: Row(
                            children: totals
                                .map((t) => cell(t, color: Colors.white, weight: FontWeight.bold))
                                .toList(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: _actionWidth,
                child: Column(
                  children: [
                    Container(
                      height: _headerHeight,
                      width: _actionWidth,
                      color: const Color(0xFF2E2E2E),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        s.action,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: GoogleFonts.poppins(
                          fontSize: 11,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Expanded(
                      child: items.isEmpty
                          ? const SizedBox.shrink()
                          : ListView.builder(
                              controller: _actionVScroll,
                              padding: EdgeInsets.zero,
                              itemCount: items.length,
                              itemBuilder: (context, idx) {
                                return Container(
                                  height: _rowHeight,
                                  color: idx % 2 == 0 ? const Color(0xFFF4F4F4) : Colors.white,
                                  alignment: Alignment.center,
                                  child: InkWell(
                                    onTap: () => _confirmDelete(vm, idx),
                                    child: const Icon(Icons.delete, color: Colors.red, size: 18),
                                  ),
                                );
                              },
                            ),
                    ),
                    Container(height: _footerHeight, color: const Color(0xFF2E2E2E)),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  void _confirmDelete(QuotationViewModel vm, int idx) {
    final s = context.sRead;
    showAppDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.white,
          title: Text(s.deleteItem, style: GoogleFonts.poppins(fontWeight: FontWeight.bold)),
          content: Text(s.confirmDeleteItem, style: GoogleFonts.poppins()),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(s.cancel, style: GoogleFonts.poppins(color: Colors.grey)),
            ),
            TextButton(
              onPressed: () {
                vm.deleteItem(idx);
                Navigator.pop(context);
              },
              child: Text(s.delete, style: GoogleFonts.poppins(color: Colors.red)),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSummaryRow(QuotationViewModel vm) {
    final s = context.s;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: const BoxDecoration(
        color: Color(0xFFF5F5F5),
        borderRadius: BorderRadius.only(topLeft: Radius.circular(6), topRight: Radius.circular(6)),
      ),
      child: Row(
        children: [
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: Checkbox(
                      value: vm.isGstChecked,
                      activeColor: const Color(0xFF1565C0),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      onChanged: (val) {
                        if (val != null) vm.setGstChecked(val);
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      s.gstLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.poppins(fontSize: 13, fontWeight: FontWeight.w500, color: Colors.black),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              s.totalAmount,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: GoogleFonts.poppins(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.black),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Align(
              alignment: Alignment.centerRight,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6)),
                child: Text(
                  '₹ ${vm.getFinalTotal().toStringAsFixed(2)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.poppins(
                    fontSize: 13,
                    color: const Color(0xFF1565C0),
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<QuotationViewModel>();

    return WillPopScope(
      onWillPop: () async {
        vm.clearEditMode();
        return true;
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        resizeToAvoidBottomInset: false,
        appBar: _buildGradientTopBar(),
        body: SafeArea(
          child: Column(
            children: [
              const SizedBox(height: 4),
              _buildCustomerInput(vm),
              const SizedBox(height: 4),
              _buildItemCodeRow(vm),
              const SizedBox(height: 4),
              Expanded(child: _buildProductTable(vm)),
              _buildSummaryRow(vm),
            ],
          ),
        ),
        bottomNavigationBar: ScanBottomBar(
          isScanning: _rfidService.isScanning && _isSingleScan,
          isBulkScanning: _rfidService.isScanning && !_isSingleScan,
          isEditMode: vm.isEditMode,
          onSave: () async {
            final s = context.sRead;
            try {
              final res = await vm.submitQuotation();
              if (!mounted) return;
              if (res != null) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text(vm.isEditMode ? s.quotationUpdatedSuccessfully : s.quotationSavedSuccessfully)));
                final prefs = await PrefService.init();
                if (!mounted) return;
                await printQuotationPdf(
                  context: context,
                  quotation: res,
                  orgName: prefs.getOrganisationName() ?? '',
                );
                if (!mounted) return;
                vm.clearQuotation();
                vm.clearEditMode();
                _customerSearchCtrl.clear();
                Navigator.pop(context);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text(UserFacingError.fromMessage(
                  vm.errorMessage,
                  fallback: s.failedToSaveQuotation,
                  noInternetMessage: s.noInternetConnection,
                ))));
              }
            } catch (e) {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text(UserFacingError.of(
                  e,
                  noInternetMessage: s.noInternetConnection,
                ))));
              }
            }
          },
          onList: () => Navigator.pushNamed(context, '/quotation_list'),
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
            vm.clearQuotation();
            _customerSearchCtrl.clear();
            _clearItemCodeField();
            if (mounted) setState(() {});
          },
        ),
      ),
    );
  }
}
