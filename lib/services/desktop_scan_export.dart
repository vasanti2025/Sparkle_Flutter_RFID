import 'dart:convert';
import 'dart:typed_data';

import 'package:excel/excel.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Word file: RFID codes only, one per line. Word opens this .doc.
Uint8List buildRfidWordFile(List<String> rfidCodes) {
  final buf = StringBuffer()
    ..write(r'{\rtf1\ansi\deff0{\fonttbl{\f0 Calibri;}}\f0\fs28 ');
  for (final code in rfidCodes) {
    buf
      ..write(_rtfEscape(code))
      ..write(r'\par ');
  }
  buf.write('}');
  return Uint8List.fromList(utf8.encode(buf.toString()));
}

String _rtfEscape(String value) {
  return value
      .replaceAll(r'\', r'\\')
      .replaceAll('{', r'\{')
      .replaceAll('}', r'\}');
}

/// Excel file: every column shared with the desktop, not RFID alone.
Uint8List? buildDesktopExcelFile({
  required String clientCode,
  required String deviceId,
  required List<Map<String, String>> items,
}) {
  final excel = Excel.createExcel();
  final defaultName = excel.getDefaultSheet() ?? 'Sheet1';
  excel.rename(defaultName, 'RFID');
  final sheet = excel['RFID'];
  sheet.appendRow([
    TextCellValue('ClientCode'),
    TextCellValue('DeviceId'),
    TextCellValue('EPC'),
    TextCellValue('RFIDCode'),
  ]);
  for (final item in items) {
    sheet.appendRow([
      TextCellValue(clientCode),
      TextCellValue(deviceId),
      TextCellValue(item['EPC'] ?? ''),
      TextCellValue(item['RFIDCode'] ?? ''),
    ]);
  }
  final encoded = excel.encode();
  if (encoded == null) return null;
  return Uint8List.fromList(encoded);
}

/// PDF of the same full rows sent to the desktop.
Future<Uint8List> buildDesktopPdfFile({
  required String clientCode,
  required String deviceId,
  required List<Map<String, String>> items,
}) async {
  final doc = pw.Document();
  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      build: (context) {
        return [
          pw.Text(
            'Sparkle RFID',
            style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 8),
          pw.Text(
            'ClientCode: $clientCode    DeviceId: $deviceId',
            style: const pw.TextStyle(fontSize: 10),
          ),
          pw.SizedBox(height: 10),
          pw.Text(
            'ClientCode | DeviceId | EPC | RFIDCode',
            style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 4),
          for (final item in items)
            pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 2),
              child: pw.Text(
                '$clientCode | $deviceId | ${item['EPC'] ?? ''} | ${item['RFIDCode'] ?? ''}',
                style: const pw.TextStyle(fontSize: 9),
              ),
            ),
        ];
      },
    ),
  );
  return doc.save();
}

/// Page the laptop opens from the gun. It writes each scan into D:\Sparklerfid.
const String sparkleDesktopPageHtml = r'''<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8"/>
<title>Sparkle RFID</title>
<style>
  body { font-family: Calibri, Segoe UI, sans-serif; margin: 28px; color: #1a1a1a; }
  button { background: #5231A7; color: #fff; border: 0; border-radius: 8px; padding: 12px 18px; font-size: 16px; cursor: pointer; }
  p { font-size: 15px; line-height: 1.4; }
  #status { margin-top: 16px; font-size: 14px; }
</style>
</head>
<body>
<h2>Sparkle RFID</h2>
<p>Choose the D: drive once. Each scan is saved in <b>D:\Sparklerfid</b> as the next Word, Excel, and PDF file.</p>
<button id="pick" type="button">Choose D: drive</button>
<div id="status">Waiting for the handheld.</div>
<script>
(function () {
  var statusEl = document.getElementById('status');
  var rootHandle = null;
  var queue = [];
  var dbPromise = null;

  function setStatus(text) { statusEl.textContent = text; }

  function openDb() {
    if (dbPromise) return dbPromise;
    dbPromise = new Promise(function (resolve, reject) {
      var req = indexedDB.open('sparklerfid', 1);
      req.onupgradeneeded = function () { req.result.createObjectStore('kv'); };
      req.onsuccess = function () { resolve(req.result); };
      req.onerror = function () { reject(req.error); };
    });
    return dbPromise;
  }

  function loadHandle() {
    return openDb().then(function (db) {
      return new Promise(function (resolve) {
        var tx = db.transaction('kv', 'readonly');
        var req = tx.objectStore('kv').get('root');
        req.onsuccess = function () { resolve(req.result || null); };
        req.onerror = function () { resolve(null); };
      });
    }).catch(function () { return null; });
  }

  function storeHandle(handle) {
    return openDb().then(function (db) {
      return new Promise(function (resolve) {
        var tx = db.transaction('kv', 'readwrite');
        tx.objectStore('kv').put(handle, 'root');
        tx.oncomplete = function () { resolve(); };
        tx.onerror = function () { resolve(); };
      });
    }).catch(function () {});
  }

  function b64ToBytes(b64) {
    var bin = atob(b64);
    var out = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }

  function folderGranted() {
    if (!rootHandle || !rootHandle.queryPermission) return Promise.resolve(false);
    return rootHandle.queryPermission({ mode: 'readwrite' }).then(function (q) {
      return q === 'granted';
    }).catch(function () { return false; });
  }

  function writeOne(msg) {
    var folderName = msg.folder || 'Sparklerfid';
    return rootHandle.getDirectoryHandle(folderName, { create: true }).then(function (dir) {
      return dir.getFileHandle(msg.fileName, { create: true }).then(function (file) {
        return file.createWritable().then(function (writer) {
          return writer.write(b64ToBytes(msg.dataBase64)).then(function () {
            return writer.close();
          });
        });
      });
    });
  }

  function flushQueue(socket) {
    var pending = queue.slice();
    queue = [];
    var chain = Promise.resolve();
    pending.forEach(function (msg) {
      chain = chain.then(function () {
        return writeOne(msg).then(function () {
          setStatus('Saved D:\\Sparklerfid\\' + msg.fileName);
          try { socket.send(JSON.stringify({ type: 'save-ack', fileName: msg.fileName, ok: true })); } catch (e) {}
        });
      });
    });
    return chain.catch(function (err) {
      setStatus('Could not save: ' + err);
    });
  }

  loadHandle().then(function (handle) {
    rootHandle = handle;
    return folderGranted();
  }).then(function (ok) {
    if (ok) setStatus('D:\\Sparklerfid is ready.');
  });

  document.getElementById('pick').onclick = function () {
    if (!window.showDirectoryPicker) {
      setStatus('Open this page in Chrome or Edge on the laptop.');
      return;
    }
    var pick = rootHandle
      ? rootHandle.requestPermission({ mode: 'readwrite' }).then(function (q) {
          if (q === 'granted') return rootHandle;
          return window.showDirectoryPicker({ mode: 'readwrite' });
        })
      : window.showDirectoryPicker({ mode: 'readwrite' });
    pick.then(function (handle) {
      rootHandle = handle;
      return storeHandle(handle);
    }).then(function () {
      setStatus('D: selected. Files go in Sparklerfid.');
      if (window._sparkleSocket) return flushQueue(window._sparkleSocket);
    }).catch(function (err) {
      setStatus('Choose the D: drive to save files. ' + err);
    });
  };

  var proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
  var socket = new WebSocket(proto + location.host + '/sparkle-save-ws');
  window._sparkleSocket = socket;
  socket.onopen = function () { setStatus(rootHandle ? 'Connected. D:\\Sparklerfid is ready.' : 'Connected. Choose the D: drive.'); };
  socket.onclose = function () { setStatus('Desktop link closed. Refresh this page.'); };
  socket.onmessage = function (ev) {
    var msg;
    try { msg = JSON.parse(ev.data); } catch (e) { return; }
    if (!msg || msg.type !== 'save-file' || !msg.fileName || !msg.dataBase64) return;
    folderGranted().then(function (ok) {
      if (!ok) {
        queue.push(msg);
        setStatus('Choose the D: drive to save ' + msg.fileName);
        try { socket.send(JSON.stringify({ type: 'save-ack', fileName: msg.fileName, ok: false, reason: 'need-folder' })); } catch (e) {}
        return;
      }
      return writeOne(msg).then(function () {
        setStatus('Saved D:\\Sparklerfid\\' + msg.fileName);
        try { socket.send(JSON.stringify({ type: 'save-ack', fileName: msg.fileName, ok: true })); } catch (e) {}
      }).catch(function (err) {
        setStatus('Could not save ' + msg.fileName);
        try { socket.send(JSON.stringify({ type: 'save-ack', fileName: msg.fileName, ok: false, reason: String(err) })); } catch (e) {}
      });
    });
  };
})();
</script>
</body>
</html>
''';
