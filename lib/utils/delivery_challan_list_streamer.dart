import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/delivery_challan.dart';

/// Parses GetAllDeliveryChallan one object at a time.
/// Nested item graphs are skipped so a large list can paint without freezing.
class DeliveryChallanListStreamer {
  static const _skipKeys = {
    'ChallanDetails',
    'Payments',
    'customer',
    'Customer',
  };

  static List<String> splitTopLevelObjects(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const [];

    var start = 0;
    while (start < text.length && text.codeUnitAt(start) <= 0x20) {
      start++;
    }
    if (start >= text.length) return const [];

    // Accept a raw array, or a wrapped payload whose first array is the list.
    if (text.codeUnitAt(start) != 0x5B) {
      final arrayStart = text.indexOf('[', start);
      if (arrayStart < 0) {
        if (text.codeUnitAt(start) == 0x7B) {
          return [text.substring(start)];
        }
        return const [];
      }
      start = arrayStart;
    }

    final objects = <String>[];
    var depth = 0;
    var inString = false;
    var escape = false;
    var objectStart = -1;

    for (var i = start; i < text.length; i++) {
      final ch = text.codeUnitAt(i);
      if (inString) {
        if (escape) {
          escape = false;
        } else if (ch == 0x5C) {
          escape = true;
        } else if (ch == 0x22) {
          inString = false;
        }
        continue;
      }
      if (ch == 0x22) {
        inString = true;
        continue;
      }
      if (ch == 0x7B) {
        if (depth == 0) objectStart = i;
        depth++;
        continue;
      }
      if (ch == 0x7D) {
        depth--;
        if (depth == 0 && objectStart >= 0) {
          objects.add(text.substring(objectStart, i + 1));
          objectStart = -1;
        }
      }
      if (ch == 0x5D && depth == 0) break;
    }
    return objects;
  }

  /// Read only list columns. Nested details/payments/customer are skipped.
  static Map<String, dynamic>? extractListFields(String objectJson) {
    final text = objectJson;
    var i = 0;
    while (i < text.length && text.codeUnitAt(i) <= 0x20) {
      i++;
    }
    if (i >= text.length || text.codeUnitAt(i) != 0x7B) return null;
    i++;

    final map = <String, dynamic>{};
    while (i < text.length) {
      while (i < text.length &&
          (text.codeUnitAt(i) <= 0x20 || text.codeUnitAt(i) == 0x2C)) {
        i++;
      }
      if (i >= text.length) break;
      if (text.codeUnitAt(i) == 0x7D) break;
      if (text.codeUnitAt(i) != 0x22) return null;

      final keyEnd = _skipJsonString(text, i);
      if (keyEnd <= i + 1) return null;
      final key = jsonDecode(text.substring(i, keyEnd)) as String;
      i = keyEnd;
      while (i < text.length && text.codeUnitAt(i) <= 0x20) {
        i++;
      }
      if (i >= text.length || text.codeUnitAt(i) != 0x3A) return null;
      i++;
      while (i < text.length && text.codeUnitAt(i) <= 0x20) {
        i++;
      }
      if (i >= text.length) return null;

      if (_skipKeys.contains(key)) {
        i = _skipJsonValue(text, i);
        continue;
      }

      final valueStart = i;
      i = _skipJsonValue(text, i);
      final valueText = text.substring(valueStart, i).trim();
      if (valueText.isEmpty) continue;
      try {
        map[key] = jsonDecode(valueText);
      } catch (_) {
        map[key] = valueText;
      }
    }
    return map;
  }

  static int _skipJsonString(String text, int start) {
    var escape = false;
    for (var i = start + 1; i < text.length; i++) {
      final ch = text.codeUnitAt(i);
      if (escape) {
        escape = false;
      } else if (ch == 0x5C) {
        escape = true;
      } else if (ch == 0x22) {
        return i + 1;
      }
    }
    return text.length;
  }

  static int _skipJsonValue(String text, int start) {
    if (start >= text.length) return start;
    final first = text.codeUnitAt(start);
    if (first == 0x22) return _skipJsonString(text, start);
    if (first == 0x7B || first == 0x5B) {
      var depth = 0;
      var inString = false;
      var escape = false;
      for (var i = start; i < text.length; i++) {
        final ch = text.codeUnitAt(i);
        if (inString) {
          if (escape) {
            escape = false;
          } else if (ch == 0x5C) {
            escape = true;
          } else if (ch == 0x22) {
            inString = false;
          }
          continue;
        }
        if (ch == 0x22) {
          inString = true;
          continue;
        }
        if (ch == 0x7B || ch == 0x5B) depth++;
        if (ch == 0x7D || ch == 0x5D) {
          depth--;
          if (depth == 0) return i + 1;
        }
      }
      return text.length;
    }
    var i = start;
    while (i < text.length) {
      final ch = text.codeUnitAt(i);
      if (ch == 0x2C || ch == 0x7D || ch == 0x5D) break;
      i++;
    }
    return i;
  }

  static ({List<Map<String, dynamic>> rows, List<({int id, String json})> raw})
      parseListMaps(String raw) {
    final objects = splitTopLevelObjects(raw);
    final rows = <Map<String, dynamic>>[];
    final pendingRaw = <({int id, String json})>[];
    final seen = <int>{};

    for (final objectJson in objects) {
      try {
        final map = extractListFields(objectJson);
        if (map == null) continue;
        final id = _asInt(map['Id']);
        final challanNo = (map['ChallanNo'] ?? map['InvoiceNo'] ?? '').toString().trim();
        if (id == 0 && challanNo.isEmpty) continue;
        if (id != 0 && !seen.add(id)) continue;
        rows.add(map);
        if (id != 0) {
          pendingRaw.add((id: id, json: objectJson));
        }
      } catch (_) {}
    }

    rows.sort((a, b) => _asInt(b['Id']).compareTo(_asInt(a['Id'])));
    return (rows: rows, raw: pendingRaw);
  }

  static int _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static ({List<DeliveryChallanModel> rows, List<({int id, String json})> raw})
      parseListModels(String raw) {
    final parsed = parseListMaps(raw);
    final rows = <DeliveryChallanModel>[];
    for (final map in parsed.rows) {
      try {
        rows.add(DeliveryChallanModel.fromListJson(map));
      } catch (_) {}
    }
    return (rows: rows, raw: parsed.raw);
  }

  static Future<({List<DeliveryChallanModel> rows, List<({int id, String json})> raw})>
      parseListRows(String raw) async {
    if (raw.length > 20000) {
      return compute(parseListModels, raw);
    }
    return parseListModels(raw);
  }
}
