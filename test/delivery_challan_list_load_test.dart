import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:rfid_flutter/services/delivery_challan_list_cache.dart';
import 'package:rfid_flutter/utils/delivery_challan_list_streamer.dart';

String _challanJson(int id) {
  return jsonEncode({
    'Id': id,
    'ChallanNo': '$id',
    'InvoiceNo': '$id',
    'CustomerName': 'Customer $id',
    'Qty': '2',
    'GrossWt': '10.000',
    'NetWt': '9.500',
    'TotalAmount': '1000.00',
    'CreatedOn': '2026-12-25T10:00:00',
    'BranchId': 1,
    'ClientCode': 'LS000001',
    'ChallanDetails': [
      {
        'ItemCode': 'ITEM$id',
        'ProductName': 'Ring',
        'GrossWt': '5.000',
        'NetWt': '4.750',
      },
      {
        'ItemCode': 'ITEM${id}B',
        'ProductName': 'Chain',
        'GrossWt': '5.000',
        'NetWt': '4.750',
      },
    ],
    'Payments': [],
    'customer': {'FirstName': 'Customer', 'LastName': '$id', 'Mobile': '9999999999'},
  });
}

void main() {
  test('5k delivery challan list rows parse and cache-decode under 1 second', () {
    final raw = '[${List.generate(5000, (i) => _challanJson(i + 1)).join(',')}]';

    final parseWatch = Stopwatch()..start();
    final parsed = DeliveryChallanListStreamer.parseListModels(raw);
    parseWatch.stop();

    expect(parsed.rows.length, 5000);
    expect(parsed.rows.first.id, 5000);
    expect(parsed.rows.first.challanDetails, isEmpty);
    expect(parsed.raw.length, 5000);

    final cacheJson = jsonEncode(
      parsed.rows.map((row) => row.toJson()..['ChallanDetails'] = <dynamic>[]).toList(),
    );
    final cacheWatch = Stopwatch()..start();
    final cached = decodeCachedChallanRows(cacheJson);
    cacheWatch.stop();

    expect(cached.length, 5000);
    expect(cached.first.customerName, 'Customer 5000');
    expect(parseWatch.elapsedMilliseconds, lessThan(1000));
    expect(cacheWatch.elapsedMilliseconds, lessThan(1000));
  });

  test('5k cached challan rows can be written from a background isolate', () async {
    final raw = '[${List.generate(5000, (i) => _challanJson(i + 1)).join(',')}]';
    final parsed = DeliveryChallanListStreamer.parseListModels(raw);
    final dir = await Directory.systemTemp.createTemp('challan_rows_');
    final path = '${dir.path}/rows.json';
    try {
      await Isolate.run(() => writeCachedChallanRows(path, parsed.rows));
      final decoded = decodeCachedChallanRows(await File(path).readAsString());
      expect(decoded.length, 5000);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
