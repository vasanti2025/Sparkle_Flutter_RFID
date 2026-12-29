class BulkItem {
  final int? id;
  final int bulkItemId;
  final String productName;
  /// Labelled-stock ProductTitle. LS000729 shows this where other clients show Item Code.
  final String productTitle;
  final String itemCode;
  final String rfid;
  final String grossWeight;
  final String stoneWeight;
  final String diamondWeight;
  final String netWeight;
  final String category;
  final String design;
  final String purity;
  final String makingPerGram;
  final String makingPercent;
  final String fixMaking;
  final String fixWastage;
  final String stoneAmount;
  final String diamondAmount;
  final String sku;
  String epc;
  final String vendor;
  String tid;
  final String box;
  final String designCode;
  final String productCode;
  String imageUrl;
  final int totalQty;
  final int pcs;
  final int matchedPcs;
  final double totalGwt;
  final double matchGwt;
  final double totalStoneWt;
  final double matchStoneWt;
  final double totalNetWt;
  final double matchNetWt;
  final int unmatchedQty;
  final int matchedQty;
  final double unmatchedGrossWt;
  final double mrp;
  final String counterName;
  final int counterId;
  final int boxId;
  final String boxName;
  final int branchId;
  final String branchName;
  final int packetId;
  final String packetName;
  final String scannedStatus;
  final int categoryId;
  final int productId;
  final String branchType;
  final int designId;
  int isScanned; // 0 = false, 1 = true (SQLite handles booleans as integers)
  final double totalWt;
  final String categoryWt;

  /// Stored ProductTitle only. Product Name stays on [productName].
  String get displayProductTitle => productTitle.trim();

  /// Existing labelled Total Wt for Add-screen fields after RFID/barcode add.
  /// Uses stored [totalWt] when present; otherwise the item's [grossWeight].
  String get labelledTotalWt {
    if (totalWt > 0) return totalWt.toString();
    final gw = grossWeight.trim();
    if (gw.isNotEmpty) return gw;
    if (totalGwt > 0) return totalGwt.toString();
    return totalWt.toString();
  }
  final int skuId;
  final int purityId;
  final String status;
  /// Labelled-stock hallmark charge. Customer-order PDF prints this as PT.
  final String hallmarkAmount;

  BulkItem({
    this.id,
    required this.bulkItemId,
    required this.productName,
    this.productTitle = '',
    required this.itemCode,
    required this.rfid,
    required this.grossWeight,
    required this.stoneWeight,
    required this.diamondWeight,
    required this.netWeight,
    required this.category,
    required this.design,
    required this.purity,
    required this.makingPerGram,
    required this.makingPercent,
    required this.fixMaking,
    required this.fixWastage,
    required this.stoneAmount,
    required this.diamondAmount,
    required this.sku,
    required this.epc,
    required this.vendor,
    required this.tid,
    required this.box,
    required this.designCode,
    required this.productCode,
    required this.imageUrl,
    required this.totalQty,
    required this.pcs,
    required this.matchedPcs,
    required this.totalGwt,
    required this.matchGwt,
    required this.totalStoneWt,
    required this.matchStoneWt,
    required this.totalNetWt,
    required this.matchNetWt,
    required this.unmatchedQty,
    required this.matchedQty,
    required this.unmatchedGrossWt,
    required this.mrp,
    required this.counterName,
    required this.counterId,
    required this.boxId,
    required this.boxName,
    required this.branchId,
    required this.branchName,
    required this.packetId,
    required this.packetName,
    required this.scannedStatus,
    required this.categoryId,
    required this.productId,
    required this.branchType,
    required this.designId,
    required this.isScanned,
    required this.totalWt,
    required this.categoryWt,
    required this.skuId,
    required this.purityId,
    required this.status,
    this.hallmarkAmount = '',
  });

  /// Non-zero hallmark charge. Blank when the stock row has no hallmark.
  String get usableHallmarkAmount => positiveHallmarkText(hallmarkAmount);

  /// First non-zero hallmark charge on a stock or order map.
  /// A placeholder 0 does not hide a real charge stored under another key.
  static String readHallmarkAmount(Map<dynamic, dynamic>? json) {
    if (json == null || json.isEmpty) return '';
    const keys = [
      'HallmarkAmount',
      'HallmarkAmt',
      'HallMarkAmount',
      'HallmarkCharges',
      'HallmarkCharge',
      'HallmarkingAmount',
      'HallmarkingCharges',
      'TotalHallmarkAmount',
    ];
    final direct = _firstPositive(json, keys);
    if (direct.isNotEmpty) return direct;

    for (final entry in json.entries) {
      final key = entry.key.toString().toLowerCase();
      final looksLikeCharge = key.contains('hallmark') || key.contains('hallmarking');
      if (!looksLikeCharge) continue;
      if (key.contains('huid') ||
          key.contains('code') ||
          key.contains('date') ||
          key.endsWith('no')) {
        continue;
      }
      final hit = positiveHallmarkText(entry.value);
      if (hit.isNotEmpty) return hit;
      if (entry.value is Map) {
        final nested = _firstPositive(entry.value as Map, keys);
        if (nested.isNotEmpty) return nested;
      }
    }
    return '';
  }

  static String _firstPositive(Map<dynamic, dynamic> json, List<String> keys) {
    for (final key in keys) {
      if (json.containsKey(key)) {
        final hit = positiveHallmarkText(json[key]);
        if (hit.isNotEmpty) return hit;
      }
    }
    final lower = <String, dynamic>{
      for (final e in json.entries) e.key.toString().toLowerCase(): e.value,
    };
    for (final key in keys) {
      final hit = positiveHallmarkText(lower[key.toLowerCase()]);
      if (hit.isNotEmpty) return hit;
    }
    return '';
  }

  static String positiveHallmarkText(dynamic raw) {
    if (raw == null) return '';
    final text = raw.toString().trim();
    if (text.isEmpty || text.toLowerCase() == 'null') return '';
    var numeric = text.replaceAll(',', '');
    if (numeric.toUpperCase().endsWith('PT')) {
      numeric = numeric.substring(0, numeric.length - 2).trim();
    }
    final n = double.tryParse(numeric);
    if (n != null && n == 0) return '';
    return text;
  }

  // Map representation to store in SQLite
  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'bulkItemId': bulkItemId,
      'productName': productName,
      'productTitle': productTitle,
      'itemCode': itemCode,
      'rfid': rfid,
      'grossWeight': grossWeight,
      'stoneWeight': stoneWeight,
      'diamondWeight': diamondWeight,
      'netWeight': netWeight,
      'category': category,
      'design': design,
      'purity': purity,
      'makingPerGram': makingPerGram,
      'makingPercent': makingPercent,
      'fixMaking': fixMaking,
      'fixWastage': fixWastage,
      'stoneAmount': stoneAmount,
      'diamondAmount': diamondAmount,
      'sku': sku,
      // Empty string breaks UNIQUE(epc) — only one '' row can insert; use NULL like Room.
      'epc': epc.trim().isEmpty ? null : epc.trim(),
      'vendor': vendor,
      'tid': tid.trim().isEmpty ? null : tid.trim(),
      'box': box,
      'designCode': designCode,
      'productCode': productCode,
      'imageUrl': imageUrl,
      'totalQty': totalQty,
      'pcs': pcs,
      'matchedPcs': matchedPcs,
      'totalGwt': totalGwt,
      'matchGwt': matchGwt,
      'totalStoneWt': totalStoneWt,
      'matchStoneWt': matchStoneWt,
      'totalNetWt': totalNetWt,
      'matchNetWt': matchNetWt,
      'unmatchedQty': unmatchedQty,
      'matchedQty': matchedQty,
      'unmatchedGrossWt': unmatchedGrossWt,
      'mrp': mrp,
      'counterName': counterName,
      'counterId': counterId,
      'boxId': boxId,
      'boxName': boxName,
      'branchId': branchId,
      'branchName': branchName,
      'packetId': packetId,
      'packetName': packetName,
      'scannedStatus': scannedStatus,
      'categoryId': categoryId,
      'productId': productId,
      'branchType': branchType,
      'designId': designId,
      'isScanned': isScanned,
      'totalWt': totalWt,
      'categoryWt': categoryWt,
      'skuId': skuId,
      'purityId': purityId,
      'status': status,
      'hallmarkAmount': hallmarkAmount,
    };
  }

  static String _mapStr(dynamic v) {
    if (v == null) return '';
    final s = v.toString().trim();
    if (s.isEmpty || s.toLowerCase() == 'null') return '';
    return s;
  }

  static int _mapInt(dynamic v) {
    if (v == null) return 0;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString().trim()) ?? 0;
  }

  static double _mapDouble(dynamic v) {
    if (v == null) return 0;
    if (v is double) return v;
    if (v is int) return v.toDouble();
    if (v is num) return v.toDouble();
    final s = v.toString().trim().replaceAll(',', '');
    if (s.isEmpty || s.toLowerCase() == 'null') return 0;
    return double.tryParse(s) ?? 0;
  }

  // Load from SQLite Map. Weights/qty may arrive as String or num — cast
  // must not throw or the tray / order match drops the row.
  factory BulkItem.fromMap(Map<String, dynamic> map) {
    return BulkItem(
      id: map['id'] == null ? null : _mapInt(map['id']),
      bulkItemId: _mapInt(map['bulkItemId']),
      productName: _mapStr(map['productName']),
      productTitle: _mapStr(map['productTitle']),
      itemCode: _mapStr(map['itemCode']),
      rfid: _mapStr(map['rfid']),
      grossWeight: _mapStr(map['grossWeight']),
      stoneWeight: _mapStr(map['stoneWeight']),
      diamondWeight: _mapStr(map['diamondWeight']),
      netWeight: _mapStr(map['netWeight']),
      category: _mapStr(map['category']),
      design: _mapStr(map['design']),
      purity: _mapStr(map['purity']),
      makingPerGram: _mapStr(map['makingPerGram']),
      makingPercent: _mapStr(map['makingPercent']),
      fixMaking: _mapStr(map['fixMaking']),
      fixWastage: _mapStr(map['fixWastage']),
      stoneAmount: _mapStr(map['stoneAmount']),
      diamondAmount: _mapStr(map['diamondAmount']),
      sku: _mapStr(map['sku']),
      epc: _mapStr(map['epc']),
      vendor: _mapStr(map['vendor']),
      tid: _mapStr(map['tid']),
      box: _mapStr(map['box']),
      designCode: _mapStr(map['designCode']),
      productCode: _mapStr(map['productCode']),
      imageUrl: _mapStr(map['imageUrl']),
      totalQty: _mapInt(map['totalQty']),
      pcs: _mapInt(map['pcs']),
      matchedPcs: _mapInt(map['matchedPcs']),
      totalGwt: _mapDouble(map['totalGwt']),
      matchGwt: _mapDouble(map['matchGwt']),
      totalStoneWt: _mapDouble(map['totalStoneWt']),
      matchStoneWt: _mapDouble(map['matchStoneWt']),
      totalNetWt: _mapDouble(map['totalNetWt']),
      matchNetWt: _mapDouble(map['matchNetWt']),
      unmatchedQty: _mapInt(map['unmatchedQty']),
      matchedQty: _mapInt(map['matchedQty']),
      unmatchedGrossWt: _mapDouble(map['unmatchedGrossWt']),
      mrp: _mapDouble(map['mrp']),
      counterName: _mapStr(map['counterName']),
      counterId: _mapInt(map['counterId']),
      boxId: _mapInt(map['boxId']),
      boxName: _mapStr(map['boxName']),
      branchId: _mapInt(map['branchId']),
      branchName: _mapStr(map['branchName']),
      packetId: _mapInt(map['packetId']),
      packetName: _mapStr(map['packetName']),
      scannedStatus: _mapStr(map['scannedStatus']),
      categoryId: _mapInt(map['categoryId']),
      productId: _mapInt(map['productId']),
      branchType: _mapStr(map['branchType']),
      designId: _mapInt(map['designId']),
      isScanned: _mapInt(map['isScanned']),
      totalWt: _mapDouble(map['totalWt']),
      categoryWt: _mapStr(map['categoryWt']),
      skuId: _mapInt(map['skuId']),
      purityId: _mapInt(map['purityId']),
      status: _mapStr(map['status']),
      hallmarkAmount: _mapStr(map['hallmarkAmount']),
    );
  }

  /// Safe API string read — case-insensitive keys, non-string values OK
  /// (ASP.NET may send PascalCase or camelCase; Gson SerializedName is exact).
  static String apiString(Map<String, dynamic> json, List<String> keys) {
    String? pick(dynamic v) {
      if (v == null) return null;
      final s = v.toString().trim();
      if (s.isEmpty || s.toLowerCase() == 'null') return null;
      return s;
    }

    for (final key in keys) {
      if (!json.containsKey(key)) continue;
      final s = pick(json[key]);
      if (s != null) return s;
    }

    // Case-insensitive fallback (e.g. rfidCode / tidNumber / RFIDCODE).
    final lower = <String, dynamic>{
      for (final e in json.entries) e.key.toLowerCase(): e.value,
    };
    for (final key in keys) {
      final s = pick(lower[key.toLowerCase()]);
      if (s != null) return s;
    }
    return '';
  }

  // Map API Response item to BulkItem model
  // Mirrors Sparkle [LabelItemsMapper.toBulkItem].
  factory BulkItem.fromApi(Map<String, dynamic> json) {
    final itemCode = apiString(json, ['ItemCode', 'itemCode']);
    // Exact RFID from API (never invent / never blank when server sent it).
    final rfidCode = apiString(json, [
      'RFIDCode',
      'RfidCode',
      'rfidCode',
      'RFID',
      'rfid',
      'RfidBarcode',
      'rfidBarcode',
    ]);
    // TID/EPC from API only — do NOT copy RFID into epc (causes UNIQUE collisions at 10k scale).
    final tidNumber = apiString(json, [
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
    ]);
    final epc = tidNumber;

    return BulkItem(
      bulkItemId: int.tryParse(json['Id']?.toString() ?? json['id']?.toString() ?? '') ?? 0,
      productName: apiString(json, ['ProductName', 'productName']),
      productTitle: apiString(json, ['ProductTitle', 'productTitle']),
      itemCode: itemCode,
      rfid: rfidCode,
      grossWeight: apiString(json, ['GrossWt', 'grossWt', 'GrossWeight', 'grossWeight']),
      stoneWeight: apiString(json, ['TotalStoneWeight', 'totalStoneWeight']),
      diamondWeight: apiString(json, ['TotalDiamondWeight', 'totalDiamondWeight']),
      netWeight: apiString(json, ['NetWt', 'netWt', 'NetWeight', 'netWeight']),
      category: apiString(json, ['CategoryName', 'categoryName']),
      design: apiString(json, ['DesignName', 'designName']),
      purity: apiString(json, ['PurityName', 'purityName']),
      makingPerGram: apiString(json, ['MakingPerGram', 'makingPerGram']),
      makingPercent: apiString(json, ['MakingPercentage', 'makingPercentage']),
      fixMaking: apiString(json, ['MakingFixedAmt', 'makingFixedAmt']),
      fixWastage: apiString(json, ['MakingFixedWastage', 'makingFixedWastage']),
      stoneAmount: apiString(json, ['TotalStoneAmount', 'totalStoneAmount']),
      diamondAmount: apiString(json, ['TotalDiamondAmount', 'totalDiamondAmount']),
      sku: apiString(json, ['SKU', 'sku']),
      epc: epc,
      vendor: apiString(json, ['VendorName', 'vendorName']),
      tid: tidNumber,
      box: '',
      designCode: '',
      productCode: apiString(json, ['ProductCode', 'productCode']),
      imageUrl: apiString(json, ['Images', 'image', 'Image', 'images']),
      totalQty: int.tryParse(json['Quantity']?.toString() ?? '') ?? 0,
      pcs: int.tryParse(json['Pieces']?.toString() ?? '') ?? 0,
      matchedPcs: 0,
      totalGwt: 0.0,
      matchGwt: 0.0,
      totalStoneWt: double.tryParse(json['TotalStoneWeight']?.toString() ?? '') ?? 0.0,
      matchStoneWt: 0.0,
      totalNetWt: double.tryParse(json['NetWt']?.toString() ?? '') ?? 0.0,
      matchNetWt: 0.0,
      unmatchedQty: 0,
      matchedQty: 0,
      unmatchedGrossWt: 0.0,
      mrp: double.tryParse(json['MRP']?.toString() ?? '') ?? 0.0,
      counterName: apiString(json, ['CounterName', 'counterName']),
      counterId: int.tryParse(json['CounterId']?.toString() ?? '') ?? 0,
      boxId: int.tryParse(json['BoxId']?.toString() ?? '') ?? 0,
      boxName: apiString(json, ['BoxName', 'boxName']),
      branchId: int.tryParse(json['BranchId']?.toString() ?? '') ?? 0,
      branchName: apiString(json, ['BranchName', 'branchName']),
      packetId: int.tryParse(json['PacketId']?.toString() ?? '') ?? 0,
      packetName: apiString(json, ['PacketName', 'packetName']),
      scannedStatus: '',
      categoryId: int.tryParse(json['CategoryId']?.toString() ?? '') ?? 0,
      productId: int.tryParse(json['ProductId']?.toString() ?? '') ?? 0,
      branchType: apiString(json, ['BranchType', 'branchType']),
      designId: int.tryParse(json['DesignId']?.toString() ?? '') ?? 0,
      isScanned: 0,
      totalWt: double.tryParse(json['TotalWeight']?.toString() ?? '') ?? 0.0,
      categoryWt: apiString(json, ['WeightCategory', 'weightCategory']),
      skuId: int.tryParse(json['SKUId']?.toString() ?? '') ?? 0,
      purityId: int.tryParse(json['PurityId']?.toString() ?? '') ?? 0,
      status: apiString(json, ['Status', 'status']),
      hallmarkAmount: readHallmarkAmount(json),
    );
  }

  /// Direct-key parse for stock-taking lists. Skips the case-insensitive
  /// lookup used by [fromApi], which is too slow on 1k+ rows.
  factory BulkItem.fromStockTaking(Map<dynamic, dynamic> json) {
    String text(String key) {
      final value = json[key];
      if (value == null) return '';
      final s = value.toString().trim();
      if (s.isEmpty || s.toLowerCase() == 'null') return '';
      return s;
    }

    String first(List<String> keys) {
      for (final key in keys) {
        final s = text(key);
        if (s.isNotEmpty) return s;
      }
      return '';
    }

    int number(String key) => int.tryParse(first([key, key.toLowerCase()])) ?? 0;

    final itemCode = first(const ['ItemCode', 'itemCode']);
    final rfidCode = first(const [
      'RFIDCode',
      'RfidCode',
      'rfidCode',
      'RFID',
      'rfid',
      'RFIDTag',
    ]);
    final tidNumber = first(const [
      'TIDNumber',
      'TidNumber',
      'tidNumber',
      'TID',
      'tid',
      'EPC',
      'Epc',
      'epc',
    ]);
    return BulkItem(
      bulkItemId: int.tryParse(first(const ['Id', 'id'])) ?? 0,
      productName: first(const ['ProductName', 'productName']),
      productTitle: first(const ['ProductTitle', 'productTitle']),
      itemCode: itemCode,
      rfid: rfidCode,
      grossWeight: first(const ['GrossWt', 'GrossWeight', 'grossWt', 'grossWeight']),
      stoneWeight: first(const ['TotalStoneWeight', 'totalStoneWeight']),
      diamondWeight: first(const ['TotalDiamondWeight', 'totalDiamondWeight']),
      netWeight: first(const ['NetWt', 'NetWeight', 'netWt', 'netWeight']),
      category: first(const ['CategoryName', 'categoryName']),
      design: first(const ['DesignName', 'designName']),
      purity: first(const ['PurityName', 'purityName']),
      makingPerGram: '',
      makingPercent: '',
      fixMaking: '',
      fixWastage: '',
      stoneAmount: '',
      diamondAmount: '',
      sku: first(const ['SKU', 'sku']),
      epc: tidNumber,
      vendor: '',
      tid: tidNumber,
      box: '',
      designCode: '',
      productCode: '',
      imageUrl: first(const ['Images', 'Image', 'images']),
      totalQty: int.tryParse(first(const ['Quantity', 'quantity'])) ?? 0,
      pcs: 0,
      matchedPcs: 0,
      totalGwt: 0,
      matchGwt: 0,
      totalStoneWt: 0,
      matchStoneWt: 0,
      totalNetWt: 0,
      matchNetWt: 0,
      unmatchedQty: 0,
      matchedQty: 0,
      unmatchedGrossWt: 0,
      mrp: double.tryParse(first(const ['MRP', 'mrp'])) ?? 0,
      counterName: first(const ['CounterName', 'counterName']),
      counterId: int.tryParse(first(const ['CounterId', 'counterId'])) ?? 0,
      boxId: int.tryParse(first(const ['BoxId', 'boxId'])) ?? 0,
      boxName: first(const ['BoxName', 'boxName']),
      branchId: int.tryParse(first(const ['BranchId', 'branchId'])) ?? 0,
      branchName: first(const ['BranchName', 'branchName']),
      packetId: 0,
      packetName: '',
      scannedStatus: '',
      categoryId: int.tryParse(first(const ['CategoryId', 'categoryId'])) ?? 0,
      productId: int.tryParse(first(const ['ProductId', 'productId'])) ?? 0,
      branchType: '',
      designId: int.tryParse(first(const ['DesignId', 'designId'])) ?? 0,
      isScanned: 0,
      totalWt: 0,
      categoryWt: '',
      skuId: 0,
      purityId: int.tryParse(first(const ['PurityId', 'purityId'])) ?? 0,
      status: first(const ['Status', 'status']),
      hallmarkAmount: readHallmarkAmount(json),
    );
  }

  /// Local-only row for bulk add / excel import (matches Kotlin defaults).
  factory BulkItem.local({
    required String category,
    required String productName,
    required String design,
    required String itemCode,
    String rfid = '',
    String epc = '',
    String tid = '',
    String grossWeight = '',
    String stoneWeight = '',
    String diamondWeight = '',
    String netWeight = '',
    String purity = '',
    String makingPerGram = '',
    String makingPercent = '',
    String fixMaking = '',
    String fixWastage = '',
    String stoneAmount = '',
    String diamondAmount = '',
    String sku = '',
    String vendor = '',
    String counterName = '',
    String branchName = '',
    String boxName = '',
    double mrp = 0.0,
  }) {
    final normalizedEpc = epc.trim().isNotEmpty ? epc.trim() : (rfid.trim().isNotEmpty ? rfid.trim() : tid.trim());
    return BulkItem(
      bulkItemId: 0,
      productName: productName,
      productTitle: '',
      itemCode: itemCode,
      rfid: rfid,
      grossWeight: grossWeight,
      stoneWeight: stoneWeight,
      diamondWeight: diamondWeight,
      netWeight: netWeight,
      category: category,
      design: design,
      purity: purity,
      makingPerGram: makingPerGram,
      makingPercent: makingPercent,
      fixMaking: fixMaking,
      fixWastage: fixWastage,
      stoneAmount: stoneAmount,
      diamondAmount: diamondAmount,
      sku: sku,
      epc: normalizedEpc,
      vendor: vendor,
      tid: tid.isNotEmpty ? tid : normalizedEpc,
      box: '',
      designCode: '',
      productCode: '',
      imageUrl: '',
      totalQty: 0,
      pcs: 0,
      matchedPcs: 0,
      totalGwt: 0.0,
      matchGwt: 0.0,
      totalStoneWt: 0.0,
      matchStoneWt: 0.0,
      totalNetWt: 0.0,
      matchNetWt: 0.0,
      unmatchedQty: 0,
      matchedQty: 0,
      unmatchedGrossWt: 0.0,
      mrp: mrp,
      counterName: counterName,
      counterId: 0,
      boxId: 0,
      boxName: boxName,
      branchId: 0,
      branchName: branchName,
      packetId: 0,
      packetName: '',
      scannedStatus: '',
      categoryId: 0,
      productId: 0,
      branchType: '',
      designId: 0,
      isScanned: 0,
      totalWt: 0.0,
      categoryWt: '',
      skuId: 0,
      purityId: 0,
      status: '',
    );
  }
}
