/// Empty when MRP is missing or zero, so screens can hide the value.
String mrpDisplay(Object? value) {
  if (value == null) return '';
  if (value is num) {
    return value > 0 ? _trimNumber(value) : '';
  }
  final raw = value.toString().trim();
  if (raw.isEmpty) return '';
  final parsed = double.tryParse(raw.replaceAll(',', '')) ?? 0;
  return parsed > 0 ? raw : '';
}

String _trimNumber(num value) {
  if (value == value.roundToDouble()) return value.toInt().toString();
  return value.toString();
}
