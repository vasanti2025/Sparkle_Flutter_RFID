import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/l10n_extension.dart';
import '../models/bulk_item.dart';
import '../services/pref_service.dart';
import '../services/rfid_service.dart';
import '../views/mobile_code_scanner_screen.dart';
import 'camera_permission_util.dart';

/// LS000729 add-item helpers: Product Title suggestions and device-aware QR scan.
class ClientItemEntry {
  static bool isLs000729(BuildContext context) {
    try {
      return context.read<PrefService>().isLs000729Client();
    } catch (_) {
      return false;
    }
  }

  /// Other clients keep showing item code. LS000729 dropdown shows Product Title.
  static String suggestionLabel(BulkItem item, {required bool productTitleClient}) {
    if (!productTitleClient) {
      return item.itemCode.isNotEmpty
          ? item.itemCode
          : (item.rfid.isNotEmpty ? item.rfid : item.itemCode);
    }
    final productTitle = item.productTitle.trim();
    if (productTitle.isNotEmpty) return productTitle;
    if (item.rfid.trim().isNotEmpty) return item.rfid.trim();
    return item.itemCode;
  }

  /// LS000729 suggestion row: Product Title, plus RFID when that is what matched.
  static String suggestionSubtitle(BulkItem item) {
    final rfid = item.rfid.trim();
    final productTitle = item.productTitle.trim();
    if (rfid.isEmpty) return '';
    if (productTitle.isEmpty) return '';
    return rfid;
  }

  /// Unique piece key so tapping a Product Title row adds that labelled item.
  static String suggestionAddKey(BulkItem item, {required bool productTitleClient}) {
    if (!productTitleClient) {
      return suggestionLabel(item, productTitleClient: false);
    }
    if (item.itemCode.trim().isNotEmpty) return item.itemCode.trim();
    if (item.rfid.trim().isNotEmpty) return item.rfid.trim();
    if (item.epc.trim().isNotEmpty) return item.epc.trim();
    return item.productTitle.trim();
  }

  /// RFID handheld: hardware barcode engine. Phone: camera QR / barcode scanner.
  static Future<void> openDeviceOrPhoneScanner({
    required BuildContext context,
    required RfidService barcodeRfid,
    required void Function(String code) onCode,
  }) async {
    final rfidDevice = await barcodeRfid.hasRfidBarcodeHardware();
    if (rfidDevice) {
      await barcodeRfid.startBarcodeScan();
      return;
    }
    if (!context.mounted) return;

    final allowed = await ensureCameraPermission();
    if (!context.mounted) return;
    if (!allowed) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.sRead.cameraPermissionRequired)),
      );
      return;
    }

    final code = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const MobileCodeScannerScreen()),
    );
    if (!context.mounted || code == null || code.trim().isEmpty) return;
    onCode(code);
  }
}
