import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../models/bulk_item.dart';
import '../models/product_master.dart';
import '../services/db_service.dart';
import '../services/pref_service.dart';

/// LS000729 shows Product Title wherever other clients show Item Code.
/// Product Name stays the real product name for this client.
class ClientItemDisplay {
  static const String productTitleClientCode = 'LS000729';
  static const String productTitleHeader = 'Product Title';

  static final Map<int, String> _masterNamesById = {};
  static final Map<String, String> _stockNamesByItemCode = {};

  static bool usesProductTitle(String? clientCode) {
    return (clientCode ?? '').trim().toUpperCase() == productTitleClientCode;
  }

  static bool usesProductTitleFor(BuildContext context) {
    try {
      return context.read<PrefService>().showsProductTitleInsteadOfItemCode();
    } catch (_) {
      return false;
    }
  }

  static String header(BuildContext context, String itemCodeHeader) {
    return usesProductTitleFor(context) ? productTitleHeader : itemCodeHeader;
  }

  static String headerForClient(String? clientCode, String itemCodeHeader) {
    return usesProductTitle(clientCode) ? productTitleHeader : itemCodeHeader;
  }

  static String value({
    required bool useProductTitle,
    required String itemCode,
    String? productTitle,
    String? productName,
  }) {
    if (!useProductTitle) return itemCode;
    final title = (productTitle ?? '').trim();
    if (title.isNotEmpty) return title;
    return itemCode;
  }

  static void clearProductNameCache() {
    _masterNamesById.clear();
    _stockNamesByItemCode.clear();
  }

  static void rememberMasterProducts(Iterable<ProductMasterModel> products) {
    for (final product in products) {
      rememberMasterName(product.id, product.name);
    }
  }

  static void rememberMasterJson(Iterable<dynamic> rows) {
    for (final row in rows) {
      if (row is! Map) continue;
      final id = int.tryParse('${row['Id'] ?? row['id'] ?? ''}') ?? 0;
      final name = (row['ProductName'] ?? row['productName'] ?? '').toString();
      rememberMasterName(id, name);
    }
  }

  static void rememberMasterName(int productId, String? name) {
    final trimmed = (name ?? '').trim();
    if (productId <= 0 || trimmed.isEmpty) return;
    _masterNamesById[productId] = trimmed;
  }

  static void rememberBulkItems(Iterable<BulkItem> items) {
    for (final item in items) {
      rememberStockItem(
        itemCode: item.itemCode,
        productName: item.productName,
        productTitle: item.productTitle,
        designName: item.design,
        productId: item.productId,
      );
    }
  }

  static void rememberStockItem({
    required String itemCode,
    String? productName,
    String? productTitle,
    String? designName,
    int? productId,
  }) {
    final resolved = productNameValue(
      useProductTitle: true,
      productName: productName,
      productTitle: productTitle,
      designName: designName,
      productId: productId,
    );
    final code = itemCode.trim().toUpperCase();
    if (code.isNotEmpty && resolved.isNotEmpty) {
      _stockNamesByItemCode[code] = resolved;
    }
    final design = (designName ?? '').trim();
    final id = productId ?? 0;
    if (id > 0 && design.isNotEmpty && !_masterNamesById.containsKey(id)) {
      _masterNamesById[id] = design;
    }
  }

  /// Looks up only the requested item codes. Never loads the full stock table.
  static Future<void> rememberItemCodes(
    DbService db,
    Iterable<String> itemCodes,
  ) async {
    final codes = itemCodes
        .map((code) => code.trim())
        .where((code) => code.isNotEmpty)
        .toSet();
    if (codes.isEmpty) return;
    try {
      final local = await db.findBulkItemsByItemCodes(codes);
      rememberBulkItems(local.values);
    } catch (_) {}
  }

  /// Product Name stays Product Name. LS000729 never substitutes Product Title here.
  static String productNameValue({
    required bool useProductTitle,
    required String? productName,
    String? productTitle,
    String? designName,
    int? productId,
    String? itemCode,
    bool titleFirstForOtherClients = false,
  }) {
    final name = (productName ?? '').trim();
    if (!useProductTitle) {
      if (titleFirstForOtherClients) {
        final title = (productTitle ?? '').trim();
        if (title.isNotEmpty) return title;
      }
      return name;
    }

    final master = _masterNamesById[productId ?? 0]?.trim() ?? '';
    if (master.isNotEmpty) return master;

    final title = (productTitle ?? '').trim();
    final design = (designName ?? '').trim();
    final titleLeakedIntoName = name.isEmpty ||
        (title.isNotEmpty && name.toUpperCase() == title.toUpperCase());
    if (design.isNotEmpty && titleLeakedIntoName) return design;

    final cached = _stockNamesByItemCode[(itemCode ?? '').trim().toUpperCase()] ?? '';
    if (cached.isNotEmpty) return cached;

    if (design.isNotEmpty && name.isEmpty) return design;
    return name;
  }

  static String productNameFor(
    BuildContext context, {
    required String? productName,
    String? productTitle,
    String? designName,
    int? productId,
    String? itemCode,
    bool titleFirstForOtherClients = false,
  }) {
    return productNameValue(
      useProductTitle: usesProductTitleFor(context),
      productName: productName,
      productTitle: productTitle,
      designName: designName,
      productId: productId,
      itemCode: itemCode,
      titleFirstForOtherClients: titleFirstForOtherClients,
    );
  }

  static String productNameForBulk(
    BuildContext context,
    BulkItem item, {
    bool titleFirstForOtherClients = false,
  }) {
    return productNameFor(
      context,
      productName: item.productName,
      productTitle: item.productTitle,
      designName: item.design,
      productId: item.productId,
      itemCode: item.itemCode,
      titleFirstForOtherClients: titleFirstForOtherClients,
    );
  }

  static String valueFor(
    BuildContext context, {
    required String itemCode,
    String? productTitle,
    String? productName,
  }) {
    return value(
      useProductTitle: usesProductTitleFor(context),
      itemCode: itemCode,
      productTitle: productTitle,
      productName: productName,
    );
  }
}
