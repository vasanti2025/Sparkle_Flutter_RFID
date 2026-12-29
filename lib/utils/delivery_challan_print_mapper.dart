import '../models/delivery_challan.dart';

/// Print-row mapping copied from Sparkle Delivery Challan PDF / Bluetooth.
class DeliveryChallanPrintItem {
  final String itemName;
  final String purity;
  final int pcs;
  final String grossWt;
  final String stoneWt;
  final String netWt;
  final String stoneAmt;
  final String ratePerGram;
  final String wastage;
  final String itemAmount;

  const DeliveryChallanPrintItem({
    required this.itemName,
    required this.purity,
    required this.pcs,
    required this.grossWt,
    required this.stoneWt,
    required this.netWt,
    required this.stoneAmt,
    required this.ratePerGram,
    required this.wastage,
    required this.itemAmount,
  });

  Map<String, dynamic> toBluetoothMap() {
    return {
      'itemName': itemName,
      'purity': purity,
      'pcs': pcs,
      'grossWt': grossWt,
      'stoneWt': stoneWt,
      'netWt': netWt,
      'stoneAmt': stoneAmt,
      'ratePerGram': ratePerGram,
      'wastage': wastage,
      'itemAmount': itemAmount,
    };
  }
}

String _firstNonBlank(List<String?> values, [String fallback = '']) {
  for (final value in values) {
    final text = value?.trim() ?? '';
    if (text.isNotEmpty) return text;
  }
  return fallback;
}

/// Sparkle print item name is DesignName.
String challanPrintItemName(ChallanDetailsModel detail) {
  return _firstNonBlank([detail.designName, detail.productName]);
}

/// Print Pieces, not Qty. Qty is the line count and stays off the receipt/PDF.
int challanPrintPcs(ChallanDetailsModel detail) {
  final pieces = int.tryParse(detail.pieces.trim());
  if (pieces != null) return pieces;
  if (detail.pcs != 0) return detail.pcs;
  return 0;
}

DeliveryChallanPrintItem mapChallanDetailForPrint(ChallanDetailsModel detail) {
  return DeliveryChallanPrintItem(
    itemName: challanPrintItemName(detail),
    purity: detail.purity,
    pcs: challanPrintPcs(detail),
    grossWt: _firstNonBlank([detail.grossWt], '0.000 gm'),
    stoneWt: _firstNonBlank([detail.totalStoneWeight], '0 gm'),
    netWt: _firstNonBlank([detail.netWt], '0.000 gm'),
    stoneAmt: _firstNonBlank(
      [detail.stoneAmt, detail.stoneAmount, detail.totalStoneAmount],
      '0.00',
    ),
    ratePerGram: _firstNonBlank([detail.metalRate, detail.ratePerGram], '0'),
    wastage: _firstNonBlank([detail.fineWastageWt], '0%'),
    itemAmount: _firstNonBlank([detail.itemAmount, detail.totalItemAmount, detail.amount], '0.00'),
  );
}

List<DeliveryChallanPrintItem> mapChallanItemsForPrint(
  List<ChallanDetailsModel> details,
) {
  return details.map(mapChallanDetailForPrint).toList();
}

double parsePrintNumber(String? value) {
  if (value == null || value.trim().isEmpty) return 0.0;
  final clean = value.trim().replaceAll(RegExp(r'[^0-9.\-]'), '');
  return double.tryParse(clean) ?? 0.0;
}

/// Sparkle DecimalFormat("0.###")
String formatPrintWeight(double value) {
  var text = value.toStringAsFixed(3);
  if (text.contains('.')) {
    text = text.replaceFirst(RegExp(r'0+$'), '');
    text = text.replaceFirst(RegExp(r'\.$'), '');
  }
  return text;
}

/// Sparkle DecimalFormat("0.0")
String formatPrintAmount(double value) => value.toStringAsFixed(1);

String challanPrintDateOnly(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return '';
  if (text.contains('T')) return text.split('T').first;
  if (text.contains(' ')) return text.split(' ').first;
  return text;
}
