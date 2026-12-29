import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../l10n/l10n_extension.dart';
import '../../models/sample_in.dart';
import '../../models/sample_out.dart';
import '../../utils/client_item_display.dart';
import '../../utils/stretch_table_widths.dart';
import '../../utils/mrp_display.dart';

class SampleInTable extends StatelessWidget {
  static final _headerStyle = GoogleFonts.poppins(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold);
  static final _cellStyle = GoogleFonts.poppins(fontSize: 11, color: Colors.black87);
  static final _footerStyle = GoogleFonts.poppins(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold);
  static final _emptyStyle = GoogleFonts.poppins(color: Colors.grey, fontSize: 13);
  final List<Map<String, dynamic>> issueItems;
  final Set<String> scannedCodes;
  final bool isReturnMode;
  final Set<String> selectedReturnCodes;
  final bool Function(Map<String, dynamic>) isMatched;
  final void Function(Map<String, dynamic>) onRowTap;
  final void Function(Map<String, dynamic>, int index)? onRowLongPress;
  final void Function(String itemCode) onReturnToggle;
  final void Function(bool isReturn) onReturnModeChange;

  const SampleInTable({
    super.key,
    required this.issueItems,
    required this.scannedCodes,
    required this.isReturnMode,
    required this.selectedReturnCodes,
    required this.isMatched,
    required this.onRowTap,
    this.onRowLongPress,
    required this.onReturnToggle,
    required this.onReturnModeChange,
  });

  @override
  Widget build(BuildContext context) {
    const colProduct = 100.0;
    const colStatus = 45.0;
    final baseWidths = <double>[90, 60, 60, 60, 60, 60, 70, 50, 50, 70];

    final matchCount = issueItems.where(isMatched).length;
    final notMatchCount = issueItems.length - matchCount;

    double sum(String Function(Map<String, dynamic>) sel) =>
        issueItems.fold(0.0, (s, it) => s + (double.tryParse(sel(it)) ?? 0.0));

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = (constraints.maxWidth - colProduct - colStatus).clamp(0.0, double.infinity);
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
        final scrollWidth = w.fold<double>(0, (a, b) => a + b);

        return Column(
          children: [
            SizedBox(
              height: 40,
              child: Row(
                children: [
                  _header('Product Name', colProduct, alignLeft: true),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: scrollWidth,
                        child: Row(
                          children: [
                            _header(ClientItemDisplay.header(context, 'Itemcode'), colItemcode),
                            _header('T Wt', colTWt),
                            _header('G.Wt', colGwt),
                            _header('S.Wt', colSwt),
                            _header('D Wt', colDwt),
                            _header('N.Wt', colNwt),
                            _header('F+W Wt', colFwWt),
                            _header('Qty', colQty),
                            _header('Pcs', colPcs),
                            _header('MRP', colMrp),
                          ],
                        ),
                      ),
                    ),
                  ),
                  _header('Status', colStatus),
                ],
              ),
            ),
            Expanded(
              child: issueItems.isEmpty
                  ? Center(child: Text(context.s.selectSampleOutNoToLoadItems, style: _emptyStyle))
                  : ListView.builder(
                      itemCount: issueItems.length,
                      itemBuilder: (context, index) {
                        final issue = issueItems[index];
                        final matched = isMatched(issue);
                        final itemCode = issue['ItemCode']?.toString() ?? '';
                        final codeNorm = normSampleCode(itemCode);

                        return InkWell(
                          onTap: isReturnMode ? null : () => onRowTap(issue),
                          onLongPress: onRowLongPress != null ? () => onRowLongPress!(issue, index) : null,
                          child: Container(
                            height: 42,
                            color: index.isEven ? const Color(0xFFF4F4F4) : Colors.white,
                            child: Row(
                              children: [
                                _cell(
                                  () {
                                    final name = ClientItemDisplay.productNameFor(
                                      context,
                                      productName: issue['ProductName']?.toString(),
                                      productTitle: issue['ProductTitle']?.toString(),
                                      designName: issue['DesignName']?.toString(),
                                      productId: int.tryParse('${issue['ProductId'] ?? ''}'),
                                      itemCode: issue['ItemCode']?.toString(),
                                    );
                                    return name.isNotEmpty ? name : '-';
                                  }(),
                                  colProduct,
                                  alignLeft: true,
                                ),
                                Expanded(
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: SizedBox(
                                      width: scrollWidth,
                                      child: Row(
                                        children: [
                                          _cell(
                                            ClientItemDisplay.valueFor(
                                              context,
                                              itemCode: itemCode,
                                              productTitle: issue['ProductTitle']?.toString(),
                                              productName: issue['ProductName']?.toString(),
                                            ),
                                            colItemcode,
                                          ),
                                          _cell(SampleOutModel.issueTotalWt(issue), colTWt),
                                          _cell(issue['GrossWt']?.toString() ?? '', colGwt),
                                          _cell(issue['StoneWeight']?.toString() ?? '', colSwt),
                                          _cell(issue['DiamondWeight']?.toString() ?? '', colDwt),
                                          _cell(issue['NetWt']?.toString() ?? '', colNwt),
                                          _cell(issue['FineWastageWt']?.toString() ?? '', colFwWt),
                                          _cell('${issue['Quantity'] ?? 1}', colQty),
                                          _cell(issue['Pieces']?.toString() ?? '1', colPcs),
                                          _cell(mrpDisplay(issue['MRP'] ?? issue['mrp']), colMrp),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                SizedBox(
                                  width: colStatus,
                                  child: Center(
                                    child: isReturnMode
                                        ? (matched
                                            ? Checkbox(
                                                value: selectedReturnCodes.any((c) => normSampleCode(c) == codeNorm),
                                                onChanged: (_) => onReturnToggle(itemCode),
                                                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                              )
                                            : const Icon(Icons.cancel, color: Color(0xFFD32F2F), size: 18))
                                        : Icon(
                                            matched ? Icons.check_circle : Icons.cancel,
                                            color: matched ? const Color(0xFF1B8F3A) : const Color(0xFFD32F2F),
                                            size: 18,
                                          ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
            Container(
              height: 34,
              color: const Color(0xFF2E2E2E),
              child: Row(
                children: [
                  _footerCell('Total', colProduct, alignLeft: true),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: scrollWidth,
                        child: Row(
                          children: [
                            _footerCell('${issueItems.length}', colItemcode),
                            _footerCell(sum((i) => SampleOutModel.issueTotalWt(i)).toStringAsFixed(3), colTWt),
                            _footerCell(sum((i) => i['GrossWt']?.toString() ?? '0').toStringAsFixed(3), colGwt),
                            _footerCell(sum((i) => i['StoneWeight']?.toString() ?? '0').toStringAsFixed(3), colSwt),
                            _footerCell(sum((i) => i['DiamondWeight']?.toString() ?? '0').toStringAsFixed(3), colDwt),
                            _footerCell(sum((i) => i['NetWt']?.toString() ?? '0').toStringAsFixed(3), colNwt),
                            _footerCell(sum((i) => i['FineWastageWt']?.toString() ?? '0').toStringAsFixed(3), colFwWt),
                            _footerCell('${issueItems.fold<int>(0, (s, i) => s + (int.tryParse(i['Quantity']?.toString() ?? '1') ?? 1))}', colQty),
                            _footerCell('${issueItems.fold<double>(0, (s, i) => s + (double.tryParse(i['Pieces']?.toString() ?? '0') ?? 0)).toStringAsFixed(0)}', colPcs),
                            _footerCell(
                              sum((i) => (i['MRP'] ?? i['mrp'])?.toString() ?? '0') > 0
                                  ? sum((i) => (i['MRP'] ?? i['mrp'])?.toString() ?? '0').toStringAsFixed(2)
                                  : '',
                              colMrp,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: colStatus),
                ],
              ),
            ),
            if (scannedCodes.isNotEmpty) ...[
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: _countChip(
                        title: 'Return',
                        count: matchCount,
                        enabled: matchCount > 0,
                        onTap: () => onReturnModeChange(true),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _countChip(
                        title: 'Non Return',
                        count: notMatchCount,
                        enabled: notMatchCount > 0,
                        onTap: () => onReturnModeChange(false),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _header(String text, double width, {bool alignLeft = false}) {
    return Container(
      width: width,
      height: 40,
      color: const Color(0xFF2E2E2E),
      alignment: alignLeft ? Alignment.centerLeft : Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(text, style: _headerStyle, maxLines: 2, overflow: TextOverflow.ellipsis),
    );
  }

  Widget _cell(String text, double width, {bool alignLeft = false}) {
    return Container(
      width: width,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: alignLeft ? Alignment.centerLeft : Alignment.center,
      child: Text(text, style: _cellStyle, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }

  Widget _footerCell(String text, double width, {bool alignLeft = false}) {
    return Container(
      width: width,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: alignLeft ? Alignment.centerLeft : Alignment.center,
      child: Text(text, style: _footerStyle, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }

  Widget _countChip({
    required String title,
    required int count,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Material(
      color: const Color(0xFFF2F2F2),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(title, style: GoogleFonts.poppins(fontSize: 12, color: enabled ? Colors.black : Colors.grey)),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xFF7B1FA2), borderRadius: BorderRadius.circular(6)),
                child: Text('$count', style: GoogleFonts.poppins(fontSize: 12, color: Colors.white, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
