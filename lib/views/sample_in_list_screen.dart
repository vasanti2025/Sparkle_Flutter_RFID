import 'package:flutter/material.dart';
import 'package:rfid_flutter/utils/app_fonts.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../l10n/l10n_extension.dart';
import '../models/sample_in.dart';
import '../services/pref_service.dart';
import '../utils/client_item_display.dart';
import '../utils/nav_perf.dart';
import '../viewmodels/sample_in_view_model.dart';
import 'widgets/list_action_icon.dart';
import 'widgets/sample_print_pdf.dart';
import 'widgets/spreadsheet_list_view.dart';

class SampleInListScreen extends StatefulWidget {
  const SampleInListScreen({super.key});

  @override
  State<SampleInListScreen> createState() => _SampleInListScreenState();
}

class _SampleInListScreenState extends State<SampleInListScreen> {
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      runAfterRouteSettled(context, () {
        if (!mounted) return;
        context.read<SampleInViewModel>().loadSampleInList();
      });
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _formatDate(String raw) {
    if (raw.isEmpty) return '';
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return raw;
    return DateFormat('dd/MM/yyyy').format(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<SampleInViewModel>();
    final s = context.s;
    final query = _searchController.text.trim().toLowerCase();

    final filtered = vm.sampleInList.where((item) {
      if (query.isEmpty) return true;
      return item.sampleOutNo.toLowerCase().contains(query) ||
          item.customerName.toLowerCase().contains(query) ||
          ClientItemDisplay.productNameFor(
            context,
            productName: item.productName,
            productTitle: item.productTitle,
            designName: item.designName,
            itemCode: item.itemCode,
          ).toLowerCase().contains(query) ||
          item.productName.toLowerCase().contains(query) ||
          item.itemCode.toLowerCase().contains(query) ||
          item.rfidCode.toLowerCase().contains(query);
    }).toList()
      ..sort((a, b) => b.id.compareTo(a.id));

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight),
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(colors: [Color(0xFF5231A7), Color(0xFFD32940)]),
          ),
          child: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () => Navigator.pop(context),
            ),
            title: Text(s.sampleInList, style: AppFonts.poppins(color: Colors.white, fontWeight: FontWeight.w600)),
            actions: [
              IconButton(
                icon: const Icon(Icons.add, color: Colors.white),
                onPressed: () {
                  vm.clearSampleIn();
                  Navigator.pushNamed(context, '/sample_in');
                },
              ),
              IconButton(
                icon: const Icon(Icons.refresh, color: Colors.white),
                onPressed: () => vm.fetchAllSampleIn(),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              color: Colors.white,
              child: TextField(
                controller: _searchController,
                onChanged: (_) => setState(() {}),
                style: AppFonts.poppins(fontSize: 13),
                decoration: InputDecoration(
                  hintText: s.searchSoNoCustomerProduct,
                  hintStyle: AppFonts.poppins(fontSize: 13, color: Colors.grey[400]),
                  prefixIcon: const Icon(Icons.search, size: 20),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: Colors.grey[300]!),
                  ),
                ),
              ),
            ),
            const Divider(height: 1),
            if (vm.isListLoading && filtered.isNotEmpty)
              const LinearProgressIndicator(minHeight: 2, color: Color(0xFF5231A7)),
            Expanded(
              child: vm.isListLoading && filtered.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : filtered.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.login, size: 80, color: Colors.grey[300]),
                              const SizedBox(height: 16),
                              Text(s.noSampleInRecordsFound, style: AppFonts.poppins(fontSize: 16, color: Colors.grey[600], fontWeight: FontWeight.w500)),
                            ],
                          ),
                        )
                      : _buildSpreadsheet(filtered),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSpreadsheet(List<SampleInModel> list) {
    final s = context.s;
    return SpreadsheetListView(
      rowCount: list.length,
      actionWidth: 70,
      columns: [
        SpreadsheetColumnDef(header: s.headerSoNo, width: 70, valueBuilder: (i) => list[i].sampleOutNo),
        SpreadsheetColumnDef(header: s.headerCustName, width: 110, alignLeft: true, maxLines: 2, valueBuilder: (i) => list[i].customerName),
        SpreadsheetColumnDef(header: s.date, width: 90, valueBuilder: (i) => _formatDate(list[i].createdOn)),
        SpreadsheetColumnDef(header: s.headerRDate, width: 90, valueBuilder: (i) => _formatDate(list[i].sampleInDate)),
        SpreadsheetColumnDef(header: s.description, width: 100, alignLeft: true, maxLines: 2, valueBuilder: (i) => list[i].description),
        SpreadsheetColumnDef(header: s.headerPName, width: 130, alignLeft: true, maxLines: 2, valueBuilder: (i) => ClientItemDisplay.productNameFor(
          context,
          productName: list[i].productName,
          productTitle: list[i].productTitle,
          designName: list[i].designName,
          itemCode: list[i].itemCode,
        )),
        SpreadsheetColumnDef(
          header: ClientItemDisplay.header(context, s.itemcode),
          width: 90,
          alignLeft: true,
          valueBuilder: (i) => ClientItemDisplay.valueFor(
            context,
            itemCode: list[i].itemCode,
            productTitle: list[i].productTitle,
            productName: list[i].productName,
          ),
        ),
        SpreadsheetColumnDef(header: s.headerRfid, width: 110, alignLeft: true, valueBuilder: (i) => list[i].rfidCode),
        SpreadsheetColumnDef(header: s.headerTWt, width: 70, valueBuilder: (i) => list[i].totalWt),
        SpreadsheetColumnDef(header: s.headerGwt, width: 70, valueBuilder: (i) => list[i].grossWt),
        SpreadsheetColumnDef(header: s.headerSwt, width: 70, valueBuilder: (i) => list[i].stoneWeight),
        SpreadsheetColumnDef(header: s.headerDwt, width: 70, valueBuilder: (i) => list[i].diamondWeight),
        SpreadsheetColumnDef(header: s.headerQty, width: 50, valueBuilder: (i) => '${list[i].quantity}'),
      ],
      actionBuilder: (context, index) {
        final item = list[index];
        return listActionIcon(
          icon: Icons.print,
          onTap: () async {
            final prefs = await PrefService.init();
            if (!context.mounted) return;
            final dateFmt = DateFormat('dd/MM/yyyy');
            String fmtDate(String raw) {
              final p = DateTime.tryParse(raw);
              return p == null ? raw : dateFmt.format(p);
            }
            await printSamplePrintPdf(
              context: context,
              data: SamplePrintData(
                companyName: prefs.getOrganisationName() ?? '',
                customerName: item.customerName,
                addressCity: '',
                contactNo: '',
                sampleOutNo: item.sampleOutNo,
                date: fmtDate(item.createdOn),
                returnDate: fmtDate(item.sampleInDate),
                isSampleIn: true,
                items: [
                  SamplePrintItem(
                    itemDetails: () {
                      final name = ClientItemDisplay.productNameFor(
                        context,
                        productName: item.productName,
                        productTitle: item.productTitle,
                        designName: item.designName,
                        itemCode: item.itemCode,
                      );
                      return name.isNotEmpty ? name : item.itemCode;
                    }(),
                    grossWt: item.grossWt,
                    stoneWt: item.stoneWeight,
                    diamondWt: item.diamondWeight,
                    netWt: item.totalWt,
                    pieces: '${item.quantity}',
                    status: item.sampleStatus,
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}
