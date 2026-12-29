import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:intl/intl.dart';
import '../../l10n/l10n_extension.dart';
import '../../models/delivery_challan.dart';
import '../../utils/delivery_challan_print_mapper.dart';
import '../../utils/pdf_open_util.dart';

/// Delivery Challan PDF — same data and layout as Sparkle generateDeliveryChallanPdf.
Future<void> printDeliveryChallanPdf({
  required BuildContext context,
  required DeliveryChallanModel challan,
  required String orgName,
  List<ChallanDetailsModel>? itemsOverride,
  String? phone,
}) async {
  // orgName kept for existing call sites; Sparkle challan PDF header uses customer data.
  try {
    final pdf = pw.Document();
    final details = (itemsOverride != null && itemsOverride.isNotEmpty)
        ? itemsOverride
        : challan.challanDetails;
    final items = mapChallanItemsForPrint(details);

    final custName = (challan.customerName ?? '').trim();
    final phoneText = (phone ?? challan.customerMobile ?? '').trim();

    String formattedDate = '';
    if (challan.createdOn != null && challan.createdOn!.trim().isNotEmpty) {
      try {
        formattedDate = DateFormat('dd-MM-yyyy').format(DateTime.parse(challan.createdOn!));
      } catch (_) {
        formattedDate = challanPrintDateOnly(challan.createdOn);
      }
    } else {
      formattedDate = DateFormat('dd-MM-yyyy').format(DateTime.now());
    }

    final grouped = <String, List<DeliveryChallanPrintItem>>{};
    for (final item in items) {
      grouped.putIfAbsent(item.itemName, () => []).add(item);
    }

    final headerStyle = pw.TextStyle(font: pw.Font.courier(), fontSize: 10);
    final cellStyle = pw.TextStyle(font: pw.Font.courier(), fontSize: 9);
    final cellBold = pw.TextStyle(
      font: pw.Font.courierBold(),
      fontSize: 9,
      fontWeight: pw.FontWeight.bold,
    );

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(28),
        build: (pw.Context pContext) {
          return [
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(custName, style: headerStyle),
                    pw.SizedBox(height: 6),
                    pw.Text('Phone : $phoneText', style: headerStyle),
                  ],
                ),
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text('Date: $formattedDate', style: headerStyle),
                    pw.SizedBox(height: 6),
                    pw.Text('Status: Order Summary', style: headerStyle),
                  ],
                ),
              ],
            ),
            pw.SizedBox(height: 16),
            pw.Table(
              border: pw.TableBorder.all(color: PdfColors.black, width: 1),
              columnWidths: {
                0: const pw.FlexColumnWidth(0.08),
                1: const pw.FlexColumnWidth(0.30),
                2: const pw.FlexColumnWidth(0.08),
                3: const pw.FlexColumnWidth(0.14),
                4: const pw.FlexColumnWidth(0.14),
                5: const pw.FlexColumnWidth(0.14),
                6: const pw.FlexColumnWidth(0.12),
              },
              children: [
                pw.TableRow(
                  decoration: const pw.BoxDecoration(color: PdfColor.fromInt(0xFFF2F2F2)),
                  children: [
                    _pdfCell('S.No', style: cellBold),
                    _pdfCell('Item Name', style: cellBold, alignLeft: true),
                    _pdfCell('Pieces', style: cellBold),
                    _pdfCell('Gross Wt', style: cellBold),
                    _pdfCell('Stone Wt', style: cellBold),
                    _pdfCell('Net Wt', style: cellBold),
                    _pdfCell('Amount', style: cellBold),
                  ],
                ),
                ...List.generate(items.length, (index) {
                  final item = items[index];
                  return pw.TableRow(
                    children: [
                      _pdfCell('${index + 1}', style: cellStyle),
                      _pdfCell(item.itemName, style: cellStyle, alignLeft: true),
                      _pdfCell('${item.pcs}', style: cellStyle),
                      _pdfCell(formatPrintWeight(parsePrintNumber(item.grossWt)), style: cellStyle),
                      _pdfCell(formatPrintWeight(parsePrintNumber(item.stoneWt)), style: cellStyle),
                      _pdfCell(formatPrintWeight(parsePrintNumber(item.netWt)), style: cellStyle),
                      _pdfCell(formatPrintAmount(parsePrintNumber(item.itemAmount)), style: cellStyle),
                    ],
                  );
                }),
              ],
            ),
            pw.SizedBox(height: 18),
            pw.Table(
              border: pw.TableBorder.all(color: PdfColors.black, width: 1),
              columnWidths: {
                0: const pw.FlexColumnWidth(0.35),
                1: const pw.FlexColumnWidth(0.20),
                2: const pw.FlexColumnWidth(0.23),
                3: const pw.FlexColumnWidth(0.22),
              },
              children: [
                pw.TableRow(
                  decoration: const pw.BoxDecoration(color: PdfColor.fromInt(0xFFF2F2F2)),
                  children: [
                    _pdfCell('Item Name', style: cellBold, alignLeft: true),
                    _pdfCell('Total Pieces', style: cellBold),
                    _pdfCell('Total Gross Wt', style: cellBold),
                    _pdfCell('Total Net Wt', style: cellBold),
                  ],
                ),
                ...grouped.entries.map((entry) {
                  final list = entry.value;
                  final totalPcs = list.fold<int>(0, (sum, x) => sum + x.pcs);
                  final totalGross = list.fold<double>(
                    0.0,
                    (sum, x) => sum + parsePrintNumber(x.grossWt),
                  );
                  final totalNet = list.fold<double>(
                    0.0,
                    (sum, x) => sum + parsePrintNumber(x.netWt),
                  );
                  return pw.TableRow(
                    children: [
                      _pdfCell(entry.key, style: cellStyle, alignLeft: true),
                      _pdfCell('$totalPcs', style: cellStyle),
                      _pdfCell(formatPrintWeight(totalGross), style: cellStyle),
                      _pdfCell(formatPrintWeight(totalNet), style: cellStyle),
                    ],
                  );
                }),
              ],
            ),
          ];
        },
      ),
    );

    final ok = await PdfOpenUtil.openPdfBytes(
      bytes: await pdf.save(),
      fileName: 'Delivery_Challan_${challan.challanNo ?? challan.invoiceNo ?? challan.id}.pdf',
    );
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.sRead.noPdfViewerInstalled)),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.sRead.failedToPrintPdfMessage('$e'))),
      );
    }
  }
}

pw.Widget _pdfCell(String text, {required pw.TextStyle style, bool alignLeft = false}) {
  return pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 5),
    child: pw.Text(
      text,
      textAlign: alignLeft ? pw.TextAlign.left : pw.TextAlign.center,
      style: style,
    ),
  );
}
