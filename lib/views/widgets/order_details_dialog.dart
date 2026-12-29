import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../../models/order_item.dart';
import '../../l10n/l10n_extension.dart';
import '../../services/db_service.dart';
import '../../utils/app_dropdown.dart';
import '../../utils/client_item_display.dart';
import '../../utils/product_image.dart';

class OrderDetailsDialog extends StatefulWidget {
  final OrderItem item;
  final List<dynamic> branches;
  final List<dynamic> dailyRates;
  /// Purity master rows (GetAllPurity). Empty falls back to [dailyRates].
  final List<dynamic> purities;
  final Function(OrderItem) onSave;
  /// Dialog header title. Defaults to Custom Order Fields.
  final String? title;
  /// Days added to today when item has no deliver date. Order uses 7; quotation uses 0.
  final int defaultDeliverOffsetDays;
  /// When false, Order Date / Delivery Date rows are hidden (quotation).
  final bool showDates;

  const OrderDetailsDialog({
    super.key,
    required this.item,
    required this.branches,
    required this.dailyRates,
    this.purities = const [],
    required this.onSave,
    this.title,
    this.defaultDeliverOffsetDays = 7,
    this.showDates = true,
  });

  @override
  State<OrderDetailsDialog> createState() => _OrderDetailsDialogState();
}

class _OrderDetailsDialogState extends State<OrderDetailsDialog> {
  // Text Controllers
  late TextEditingController _totalWtCtrl;
  late TextEditingController _packingWtCtrl;
  late TextEditingController _grossWtCtrl;
  late TextEditingController _stoneWtCtrl;
  late TextEditingController _dimondWtCtrl;
  late TextEditingController _ratePerGramCtrl;
  late TextEditingController _stoneAmtCtrl;
  late TextEditingController _diamondAmtCtrl;
  late TextEditingController _exhibitionCtrl;
  late TextEditingController _remarkCtrl;
  late TextEditingController _sizeCtrl;
  late TextEditingController _lengthCtrl;
  late TextEditingController _finePerCtrl;
  late TextEditingController _wastageCtrl;
  late TextEditingController _qtyCtrl;
  late TextEditingController _hallmarkAmtCtrl;
  late TextEditingController _mrpCtrl;

  // Dropdown States
  late String _purity;
  late int _purityId;
  late String _branchId;
  late String _branchName;
  late String _typeOfColor;
  late String _screwType;
  late String _polishType;
  late String _orderDate;
  late String _deliverDate;

  // Calculated Displays
  String _netWt = '0.000';
  String _finePlusWt = '0.000';
  String _itemAmt = '0.00';
  bool _grossHasFocus = false;
  bool _suppressGrossListener = false;

  /// Read-only product image from item / local DB (not editable).
  String _imageUrl = '';

  final FocusNode _grossFocusNode = FocusNode();
  final FocusNode _packingFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();

    final item = widget.item;
    _imageUrl = item.image.trim();

    // Initialize text values
    _totalWtCtrl = TextEditingController(text: item.totalWt);
    _packingWtCtrl = TextEditingController(text: _packingOrZero(item.packingWt));
    _grossWtCtrl = TextEditingController(text: item.grWt ?? '0.000');
    _stoneWtCtrl = TextEditingController(text: item.stoneWt);
    _dimondWtCtrl = TextEditingController(text: item.dimondWt);
    _ratePerGramCtrl = TextEditingController(text: item.todaysRate);
    _stoneAmtCtrl = TextEditingController(text: item.stoneAmt ?? '0.00');
    _diamondAmtCtrl = TextEditingController(text: item.diamondAmt);
    _exhibitionCtrl = TextEditingController(text: item.exhibition);
    _remarkCtrl = TextEditingController(text: item.remark);
    _sizeCtrl = TextEditingController(text: item.size);
    _lengthCtrl = TextEditingController(text: item.length);
    _finePerCtrl = TextEditingController(text: item.finePer);
    _wastageCtrl = TextEditingController(text: item.makingPercentage.isNotEmpty ? item.makingPercentage : item.wastage);
    _qtyCtrl = TextEditingController(text: item.qty.isEmpty || item.qty == '0' ? '1' : item.qty);
    _hallmarkAmtCtrl = TextEditingController(text: item.hallmarkAmt);
    _mrpCtrl = TextEditingController(text: item.mrp);

    // Initial dropdown setups
    _purity = item.purity;
    _purityId = item.purityid;
    _branchId = item.branchId;
    _branchName = item.branchName;
    _typeOfColor = item.typeOfColor.isEmpty ? 'Yellow Gold' : item.typeOfColor;
    _screwType = item.screwType.isEmpty ? 'Type 1' : item.screwType;
    _polishType = item.polishType.isEmpty ? 'High Polish' : item.polishType;

    // Dates setup. Add Order starts on today's local date.
    final today = _localToday();
    final existingOrderDate = _localDateOnly(item.orderDate);
    _orderDate = existingOrderDate.isEmpty ? today : existingOrderDate;
    _deliverDate = item.deliverDate.isEmpty
        ? DateFormat('yyyy-MM-dd').format(
            DateTime.now().add(Duration(days: widget.defaultDeliverOffsetDays)),
          )
        : item.deliverDate;

    // Add recalculation listeners
    _totalWtCtrl.addListener(_onFieldChanged);
    _packingWtCtrl.addListener(_onFieldChanged);
    _grossWtCtrl.addListener(() {
      if (_suppressGrossListener) return;
      _onFieldChanged();
    });
    _stoneWtCtrl.addListener(_onFieldChanged);
    _dimondWtCtrl.addListener(_onFieldChanged);
    _ratePerGramCtrl.addListener(_onFieldChanged);
    _stoneAmtCtrl.addListener(_onFieldChanged);
    _diamondAmtCtrl.addListener(_onFieldChanged);
    _finePerCtrl.addListener(_onFieldChanged);
    _wastageCtrl.addListener(_onFieldChanged);
    _hallmarkAmtCtrl.addListener(_onFieldChanged);
    _mrpCtrl.addListener(_onFieldChanged);

    _packingFocusNode.addListener(() {
      if (_packingFocusNode.hasFocus) return;
      final text = _packingWtCtrl.text.trim();
      if (text.isEmpty || double.tryParse(text) == null) {
        if (_packingWtCtrl.text != '0.0') {
          _packingWtCtrl.text = '0.0';
        }
      }
      recalcAll();
    });

    _grossFocusNode.addListener(() {
      _grossHasFocus = _grossFocusNode.hasFocus;
      if (!_grossHasFocus) {
        final parsed = double.tryParse(_grossWtCtrl.text) ?? 0.0;
        final formatted = parsed.toStringAsFixed(3);
        if (_grossWtCtrl.text != formatted) {
          _suppressGrossListener = true;
          _grossWtCtrl.text = formatted;
          _suppressGrossListener = false;
        }
        recalcAll();
      } else if (mounted) {
        setState(() {});
      }
    });

    // Run initial recalc
    recalcAll();

    // Always resolve display image from local DB for this RFID / item code.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadImageFromDatabase();
    });
  }

  Future<void> _loadImageFromDatabase() async {
    try {
      final db = context.read<DbService>();
      final keys = <String>[
        widget.item.rfidCode.trim(),
        widget.item.itemCode.trim(),
      ].where((k) => k.isNotEmpty).toList();

      String url = _imageUrl;
      for (final key in keys) {
        final found = await db.findBulkItemByScanKey(key);
        final fromDb = found?.imageUrl.trim() ?? '';
        if (fromDb.isNotEmpty) {
          url = fromDb;
          break;
        }
      }

      if (!mounted) return;
      if (url != _imageUrl) {
        setState(() => _imageUrl = url);
      }
    } catch (_) {}
  }

  Widget _buildItemImage() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: double.infinity,
        height: 140,
        color: const Color(0xFFF5F5F5),
        alignment: Alignment.center,
        // Display only — no picker / edit controls.
        child: _imageUrl.isEmpty
            ? const Icon(Icons.image_outlined, size: 48, color: Colors.grey)
            : ProductImage.fromUrl(
                _imageUrl,
                iconSize: 48,
                cacheWidth: 480,
                cacheHeight: 320,
              ),
      ),
    );
  }

  void _onFieldChanged() {
    recalcAll();
  }

  @override
  void dispose() {
    _totalWtCtrl.dispose();
    _packingWtCtrl.dispose();
    _grossWtCtrl.dispose();
    _stoneWtCtrl.dispose();
    _dimondWtCtrl.dispose();
    _ratePerGramCtrl.dispose();
    _stoneAmtCtrl.dispose();
    _diamondAmtCtrl.dispose();
    _exhibitionCtrl.dispose();
    _remarkCtrl.dispose();
    _sizeCtrl.dispose();
    _lengthCtrl.dispose();
    _finePerCtrl.dispose();
    _wastageCtrl.dispose();
    _qtyCtrl.dispose();
    _hallmarkAmtCtrl.dispose();
    _mrpCtrl.dispose();
    _grossFocusNode.dispose();
    _packingFocusNode.dispose();
    super.dispose();
  }

  /// Empty packing is 0.0. A real packing weight is kept as entered.
  String _packingOrZero(String raw) {
    final text = raw.trim();
    if (text.isEmpty || text.toLowerCase() == 'null') return '0.0';
    final value = double.tryParse(text);
    if (value == null || value == 0) return '0.0';
    return text;
  }

  void recalcAll() {
    final totalText = _totalWtCtrl.text.trim();
    final packingText = _packingWtCtrl.text.trim();
    final double? totalParsed = double.tryParse(totalText);
    final double? packingParsed = double.tryParse(packingText);
    final double grossInput = double.tryParse(_grossWtCtrl.text.trim()) ?? 0.0;

    // No packing means 0.0, so gross = total − 0.0. A typed packing is subtracted.
    final bool autoGross = totalParsed != null &&
        totalParsed > 0.0 &&
        !_grossHasFocus;
    final double packing = packingParsed ?? 0.0;
    final double gross = autoGross
        ? (totalParsed - packing).clamp(0.0, double.infinity)
        : grossInput.clamp(0.0, double.infinity);

    if (autoGross) {
      final newGrossStr = gross.toStringAsFixed(3);
      if (_grossWtCtrl.text != newGrossStr) {
        _suppressGrossListener = true;
        _grossWtCtrl.text = newGrossStr;
        _suppressGrossListener = false;
      }
    }

    final double stone = double.tryParse(_stoneWtCtrl.text.trim()) ?? 0.0;
    final double diamond = double.tryParse(_dimondWtCtrl.text.trim()) ?? 0.0;
    final double net = (gross - stone - diamond).clamp(0.0, double.infinity);
    
    // Updates
    _netWt = net.toStringAsFixed(3);

    final double fineP = double.tryParse(_finePerCtrl.text.trim()) ?? 0.0;
    final double wastP = double.tryParse(_wastageCtrl.text.trim()) ?? 0.0;
    _finePlusWt = (net * ((fineP + wastP) / 100.0)).clamp(0.0, double.infinity).toStringAsFixed(3);

    final double rate = double.tryParse(_ratePerGramCtrl.text.trim()) ?? 0.0;
    final double hallmark = double.tryParse(_hallmarkAmtCtrl.text.trim()) ?? 0.0;
    final double stoneAmount = double.tryParse(_stoneAmtCtrl.text.trim()) ?? 0.0;
    final double diamondAmount = double.tryParse(_diamondAmtCtrl.text.trim()) ?? 0.0;

    final double baseAmt = (net * rate) + hallmark + stoneAmount + diamondAmount;
    final double mrpVal = double.tryParse(_mrpCtrl.text.trim()) ?? 0.0;

    // Quotation: a new rate per gram updates the item total. Wastage and the
    // other percentages stay on fine weight and are not recalculated here.
    String itemAmt;
    if (!widget.showDates) {
      final originalRate = double.tryParse(widget.item.todaysRate.trim()) ?? 0.0;
      final originalAmt = double.tryParse(widget.item.itemAmt ?? '') ?? 0.0;
      if ((rate - originalRate).abs() < 0.0000001) {
        itemAmt = originalAmt.toStringAsFixed(2);
      } else {
        final originalNet = double.tryParse(widget.item.nWt ?? '') ?? net;
        final amount = originalAmt - (originalNet * originalRate) + (net * rate);
        itemAmt = (amount < 0 ? 0.0 : amount).toStringAsFixed(2);
      }
    } else {
      itemAmt = mrpVal > 0.0 ? mrpVal.toStringAsFixed(2) : baseAmt.toStringAsFixed(2);
    }

    if (mounted) {
      setState(() {
        _itemAmt = itemAmt;
      });
    }
  }

  String _localToday() {
    final now = DateTime.now();
    return DateFormat('yyyy-MM-dd').format(DateTime(now.year, now.month, now.day));
  }

  /// Calendar day in local time. A date-only value stays as written.
  String _localDateOnly(String value) {
    final raw = value.trim();
    if (raw.isEmpty || raw.toLowerCase() == 'null') return '';
    if (!raw.contains('T')) {
      final written = RegExp(r'^(\d{4}-\d{2}-\d{2})').firstMatch(raw);
      if (written != null) return written.group(1)!;
    }
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return '';
    final local = parsed.toLocal();
    return DateFormat('yyyy-MM-dd').format(DateTime(local.year, local.month, local.day));
  }

  Future<void> _selectDate(BuildContext context, bool isOrderDate) async {
    final parsed = _localDateOnly(isOrderDate ? _orderDate : _deliverDate);
    final parts = parsed.split('-');
    final initialDate = parts.length == 3
        ? DateTime(
            int.tryParse(parts[0]) ?? DateTime.now().year,
            int.tryParse(parts[1]) ?? DateTime.now().month,
            int.tryParse(parts[2]) ?? DateTime.now().day,
          )
        : DateTime.now();
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (picked != null) {
      setState(() {
        final formatted = DateFormat('yyyy-MM-dd').format(picked);
        if (isOrderDate) {
          _orderDate = formatted;
        } else {
          _deliverDate = formatted;
        }
      });
    }
  }

  void _onPurityChanged(String newPurity) {
    final picked = _findPurityRow(newPurity);
    setState(() {
      _purity = newPurity;
      final id = int.tryParse('${picked?['Id'] ?? picked?['PurityId'] ?? ''}');
      if (id != null && id > 0) _purityId = id;
    });

    // Check rate in dailyRates list
    Map? match;
    for (final raw in widget.dailyRates) {
      if (raw is! Map) continue;
      final name = (raw['PurityName'] ?? raw['purityName'] ?? '').toString().trim();
      if (name.toUpperCase() == newPurity.trim().toUpperCase()) {
        match = raw;
        break;
      }
    }
    if (match != null) {
      final rateStr = match['Rate']?.toString() ?? '0.0';
      _ratePerGramCtrl.text = rateStr;
      recalcAll();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.s;
    final purityNames = _purityOptionNames();

    // Dropdown constants
    final colorsList = ["Yellow Gold", "White Gold", "Rose Gold", "Green Gold", "Black Gold", "Blue Gold", "Purple Gold"];
    final screwList = ["Type 1", "Type 2", "Type 3"];
    final polishList = ["High Polish", "Matte Finish", "Satin Finish", "Hammered"];

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Header Bar
            Container(
              height: 52,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  colors: [Color(0xFF5231A7), Color(0xFFD32940)],
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.edit_note, color: Colors.white),
                  const SizedBox(width: 8),
                  Text(
                    widget.title ?? s.customOrderFields,
                    style: GoogleFonts.poppins(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),

            // Dialog Content
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    // Read-only product image from database (top of edit dialog).
                    _buildItemImage(),
                    const SizedBox(height: 12),

                    // Branch Dropdown
                    _buildDropdownRow(
                      label: s.branchName,
                      options: widget.branches,
                      selectedValue: _branchName,
                      getOptionLabel: (b) => b['BranchName']?.toString() ?? '',
                      onSelected: (selectedName) {
                        final b = widget.branches.firstWhere((x) => x['BranchName'] == selectedName);
                        setState(() {
                          _branchName = selectedName;
                          _branchId = (b['Id'] ?? 0).toString();
                        });
                      },
                    ),

                    _buildDisplayRow(
                      s.productName,
                      ClientItemDisplay.productNameFor(
                        context,
                        productName: widget.item.productName,
                        productTitle: widget.item.productTitle,
                        designName: widget.item.designName,
                        productId: widget.item.productId,
                        itemCode: widget.item.itemCode,
                      ),
                    ),
                    _buildDisplayRow(
                      ClientItemDisplay.header(context, s.itemCode),
                      ClientItemDisplay.valueFor(
                        context,
                        itemCode: widget.item.itemCode,
                        productTitle: widget.item.productTitle,
                        productName: widget.item.productName,
                      ),
                    ),

                    _buildFieldRow(s.totalWeight, _totalWtCtrl),
                    _buildFieldRow(s.packingWt, _packingWtCtrl, focusNode: _packingFocusNode),
                    _buildFieldRow(s.colGrossWt, _grossWtCtrl, focusNode: _grossFocusNode),
                    _buildFieldRow(s.colStoneWt, _stoneWtCtrl),
                    _buildFieldRow(s.colDiamondWt, _dimondWtCtrl),

                    _buildDisplayRow(s.fieldNetWeight, _netWt),

                    _buildFieldRow(s.ratePerGram, _ratePerGramCtrl),
                    _buildFieldRow(s.colStoneAmt, _stoneAmtCtrl),
                    _buildFieldRow(s.colDiamondAmt, _diamondAmtCtrl),
                    _buildFieldRow(s.exhibition, _exhibitionCtrl, keyboardType: TextInputType.text),
                    _buildFieldRow(s.remark, _remarkCtrl, keyboardType: TextInputType.text),

                    _buildDisplayRow(s.skuCode, widget.item.sku),

                    _buildPurityPicker(s.purity, purityNames),

                    _buildFieldRow(s.size, _sizeCtrl, keyboardType: TextInputType.text),
                    _buildFieldRow(s.length, _lengthCtrl, keyboardType: TextInputType.text),

                    // Colors dropdown
                    _buildDropdownRow(
                      label: s.colors,
                      options: colorsList,
                      selectedValue: _typeOfColor,
                      getOptionLabel: (c) => c,
                      onSelected: (val) => setState(() => _typeOfColor = val),
                    ),

                    // Screw Type
                    _buildDropdownRow(
                      label: s.screwType,
                      options: screwList,
                      selectedValue: _screwType,
                      getOptionLabel: (s) => s,
                      onSelected: (val) => setState(() => _screwType = val),
                    ),

                    // Polish Type
                    _buildDropdownRow(
                      label: s.polishType,
                      options: polishList,
                      selectedValue: _polishType,
                      getOptionLabel: (p) => p,
                      onSelected: (val) => setState(() => _polishType = val),
                    ),

                    _buildFieldRow(s.finePercent, _finePerCtrl),
                    _buildFieldRow(s.wastagePercent, _wastageCtrl),

                    // Dates Pickers (hidden for quotation)
                    if (widget.showDates) ...[
                      _buildDateRow(s.orderDate, _orderDate, () => _selectDate(context, true)),
                      _buildDateRow(s.deliveryDate, _deliverDate, () => _selectDate(context, false)),
                    ],

                    _buildFieldRow(s.qty, _qtyCtrl),
                    _buildFieldRow(s.hallmarkAmt, _hallmarkAmtCtrl),
                    _buildFieldRow(s.mrp, _mrpCtrl),

                    _buildDisplayRow(s.finePlusWt, _finePlusWt),
                    _buildDisplayRow(s.itemAmt, '₹$_itemAmt'),
                  ],
                ),
              ),
            ),

            // Bottom Actions
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: Color(0xFFEEEEEE))),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(
                        s.cancel,
                        style: GoogleFonts.poppins(color: Colors.grey[700], fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF5231A7), Color(0xFFD32940)],
                        ),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: ElevatedButton(
                        onPressed: () {
                          // Final recalc before saving
                          recalcAll();

                          final updated = widget.item.copyWith(
                            branchId: _branchId,
                            branchName: _branchName,
                            exhibition: _exhibitionCtrl.text.trim(),
                            remark: _remarkCtrl.text.trim(),
                            purity: _purity,
                            purityid: _purityId,
                            size: _sizeCtrl.text.trim(),
                            length: _lengthCtrl.text.trim(),
                            typeOfColor: _typeOfColor,
                            screwType: _screwType,
                            polishType: _polishType,
                            finePer: _finePerCtrl.text.trim(),
                            wastage: _wastageCtrl.text.trim(),
                            makingPercentage: _wastageCtrl.text.trim(),
                            orderDate: _orderDate,
                            deliverDate: _deliverDate,
                            totalWt: _totalWtCtrl.text.trim(),
                            packingWt: _packingWtCtrl.text.trim(),
                            grWt: _grossWtCtrl.text.trim(),
                            stoneWt: _stoneWtCtrl.text.trim(),
                            dimondWt: _dimondWtCtrl.text.trim(),
                            nWt: _netWt,
                            todaysRate: _ratePerGramCtrl.text.trim(),
                            stoneAmt: _stoneAmtCtrl.text.trim(),
                            diamondAmt: _diamondAmtCtrl.text.trim(),
                            hallmarkAmt: _hallmarkAmtCtrl.text.trim(),
                            mrp: _mrpCtrl.text.trim(),
                            qty: _qtyCtrl.text.trim(),
                            finePlusWt: _finePlusWt,
                            itemAmt: _itemAmt,
                            netAmt: _itemAmt,
                            // Keep DB image on the item (display-only; never edited here).
                            image: _imageUrl.isNotEmpty ? _imageUrl : widget.item.image,
                          );

                          widget.onSave(updated);
                          Navigator.pop(context);
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.transparent,
                          shadowColor: Colors.transparent,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        child: Text(
                          s.save,
                          style: GoogleFonts.poppins(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFieldRow(String label, TextEditingController controller, {bool enabled = true, FocusNode? focusNode, TextInputType keyboardType = const TextInputType.numberWithOptions(decimal: true)}) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: GoogleFonts.poppins(fontSize: 12, color: Colors.black87, fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            flex: 3,
            child: TextField(
              controller: controller,
              enabled: enabled,
              focusNode: focusNode,
              keyboardType: keyboardType,
              style: GoogleFonts.poppins(fontSize: 13, color: Colors.black),
              decoration: const InputDecoration(
                border: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDisplayRow(String label, String value) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: GoogleFonts.poppins(fontSize: 12, color: Colors.black87, fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              value,
              style: GoogleFonts.poppins(fontSize: 13, color: Colors.black54, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  String _textOf(dynamic raw, List<String> keys) {
    if (raw is! Map) return '';
    for (final key in keys) {
      final value = raw[key]?.toString().trim() ?? '';
      if (value.isNotEmpty && value.toLowerCase() != 'null') return value;
    }
    return '';
  }

  int _categoryOf(dynamic raw) {
    if (raw is! Map) return 0;
    return int.tryParse('${raw['CategoryId'] ?? raw['categoryId'] ?? 0}') ?? 0;
  }

  Map? _findPurityRow(String name) {
    final target = name.trim().toLowerCase();
    if (target.isEmpty) return null;
    final categoryId = widget.item.categoryId ?? 0;
    Map? any;
    for (final raw in widget.purities) {
      if (raw is! Map) continue;
      if (_textOf(raw, const ['PurityName', 'purityName']).toLowerCase() != target) continue;
      any ??= raw;
      if (categoryId > 0 && _categoryOf(raw) == categoryId) return raw;
    }
    return any;
  }

  /// Purity names for this item's category, then the full master, then daily rates.
  List<String> _purityOptionNames() {
    final names = <String>[];
    void addName(String raw) {
      final name = raw.trim();
      if (name.isEmpty) return;
      if (names.any((e) => e.toLowerCase() == name.toLowerCase())) return;
      names.add(name);
    }

    final categoryId = widget.item.categoryId ?? 0;
    if (categoryId > 0) {
      for (final raw in widget.purities) {
        if (_categoryOf(raw) == categoryId) {
          addName(_textOf(raw, const ['PurityName', 'purityName']));
        }
      }
    }
    if (names.isEmpty) {
      final source = widget.purities.isNotEmpty ? widget.purities : widget.dailyRates;
      for (final raw in source) {
        addName(_textOf(raw, const ['PurityName', 'purityName', 'Purity']));
      }
    }
    addName(_purity);
    addName(widget.item.purity);
    return names;
  }

  Widget _buildPurityPicker(String label, List<String> options) {
    final hasValue = _purity.trim().isNotEmpty;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: InkWell(
        onTap: options.isEmpty
            ? null
            : () async {
                final picked = await showScrollableOptionSheet<String>(
                  context: context,
                  options: options,
                  labelOf: (name) => name,
                  title: label,
                  useRootNavigator: true,
                );
                if (!mounted || picked == null || picked.isEmpty) return;
                _onPurityChanged(picked);
              },
        child: Row(
          children: [
            Expanded(
              flex: 2,
              child: Text(
                label,
                style: GoogleFonts.poppins(fontSize: 12, color: Colors.black87, fontWeight: FontWeight.w500),
              ),
            ),
            Expanded(
              flex: 3,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      hasValue ? _purity : context.s.selectOption(label),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.poppins(
                        fontSize: 13,
                        color: hasValue ? Colors.black : Colors.black54,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down, color: Colors.black87),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDropdownRow<T>({
    required String label,
    required List<T> options,
    required String selectedValue,
    required String Function(T) getOptionLabel,
    required Function(String) onSelected,
    bool enabled = true,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: GoogleFonts.poppins(fontSize: 12, color: Colors.black87, fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            flex: 3,
            child: enabled
                ? DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: selectedValue.isEmpty || !options.map((o) => getOptionLabel(o)).contains(selectedValue)
                          ? null
                          : selectedValue,
                      isExpanded: true,
                      menuMaxHeight: kDropdownMenuMaxHeight,
                      hint: Text(context.s.selectOption(label), style: GoogleFonts.poppins(fontSize: 13)),
                      icon: const Icon(Icons.arrow_drop_down),
                      style: GoogleFonts.poppins(fontSize: 13, color: Colors.black),
                      items: options.map((T option) {
                        final labelVal = getOptionLabel(option);
                        return DropdownMenuItem<String>(
                          value: labelVal,
                          child: Text(labelVal),
                        );
                      }).toList(),
                      onChanged: (String? newValue) {
                        if (newValue != null) {
                          onSelected(newValue);
                        }
                      },
                    ),
                  )
                : Text(
                    selectedValue,
                    style: GoogleFonts.poppins(fontSize: 13, color: Colors.black54, fontWeight: FontWeight.w600),
                  ),
          ),
        ],
      ),
    );
  }

  String _shortDate(String value) => _localDateOnly(value);

  Widget _buildDateRow(String label, String value, VoidCallback onPick) {
    final display = _shortDate(value);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.poppins(fontSize: 12, color: Colors.black87, fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            flex: 3,
            child: GestureDetector(
              onTap: onPick,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      display.isEmpty ? 'Select Date' : display,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.poppins(fontSize: 13, color: Colors.black, fontWeight: FontWeight.w500),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Icon(Icons.calendar_today, size: 16, color: Colors.black54),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
