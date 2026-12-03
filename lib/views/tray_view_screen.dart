import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/l10n_extension.dart';
import '../models/bulk_item.dart';
import '../services/db_service.dart';
import '../services/pref_service.dart';
import '../services/rfid_service.dart';
import '../utils/app_fonts.dart';
import '../utils/scan_key.dart';

/// Customer-facing totals for the Bluetooth tray.
/// Opens only from the drawer. Start and Stop on this screen control only
/// the scan this screen started.
class TrayViewScreen extends StatefulWidget {
  const TrayViewScreen({super.key});

  @override
  State<TrayViewScreen> createState() => _TrayViewScreenState();
}

class _TrayOnTray {
  _TrayOnTray(this.item) : lastSeenMs = DateTime.now().millisecondsSinceEpoch;

  final BulkItem item;
  int lastSeenMs;
}

class _TrayViewScreenState extends State<TrayViewScreen> {
  final RfidService _rfid = RfidService();
  final DbService _db = DbService();

  StreamSubscription<String>? _tagsSub;
  Timer? _presenceTimer;
  final Map<String, _TrayOnTray> _onTray = {};
  final Set<String> _lookupPending = {};
  final Set<String> _seenKeys = {};

  bool _weStartedScan = false;
  bool _startInFlight = false;
  bool _refreshing = false;
  bool _linkReady = false;
  bool _closed = false;
  bool _pausing = false;
  bool _stopRequested = false;
  int _lastNewKeyMs = 0;
  double _gross = 0;
  double _net = 0;
  int _pieces = 0;

  @override
  void initState() {
    super.initState();
    _rfid.addConnectionListener(_onConnection);
    _tagsSub = _rfid.tagsStream.listen(_onTag);
    _presenceTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
      _dropLeftTags();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_refreshLink());
    });
  }

  @override
  void dispose() {
    _closed = true;
    _rfid.removeConnectionListener(_onConnection);
    _tagsSub?.cancel();
    _presenceTimer?.cancel();
    if (_weStartedScan) {
      _weStartedScan = false;
      unawaited(_rfid.stopScanning());
    }
    super.dispose();
  }

  void _onConnection() {
    if (!mounted || _closed) return;
    unawaited(_refreshLink());
  }

  /// Android can already hold the tray while the reader flag is still false.
  /// That is the "Bluetooth connected, Tray View says Not connected" case.
  Future<void> _refreshLink() async {
    if (_closed || !mounted || _refreshing) return;
    _refreshing = true;
    try {
      final prefs = context.read<PrefService>();
      var status = await _rfid.getTrayStatus();
      final saved = prefs.getTrayDeviceAddress().trim();
      final modeOn = prefs.isTrayModeEnabled() ||
          status['enabled'] == true ||
          _rfid.trayModeEnabled;
      if (modeOn && saved.isNotEmpty && status['enabled'] != true) {
        await _rfid.applyTrayMode(enabled: true, address: saved);
        if (_closed || !mounted) return;
        status = await _rfid.getTrayStatus();
      }
      final ready = status['connected'] == true ||
          status['osLinked'] == true ||
          status['connecting'] == true ||
          _rfid.trayReaderActive ||
          (modeOn && saved.isNotEmpty);
      if (_closed || !mounted) return;
      if (!ready) {
        _onTray.clear();
        _seenKeys.clear();
        _recompute();
      }
      setState(() => _linkReady = ready);
      if (!ready && _weStartedScan) {
        _weStartedScan = false;
        await _rfid.stopScanning();
      }
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _onStartPressed() async {
    if (_closed || !mounted || !_linkReady || _startInFlight || _rfid.isScanning) {
      return;
    }
    _seenKeys.clear();
    _lastNewKeyMs = 0;
    _stopRequested = false;
    await _startIfTray();
  }

  Future<void> _onStopPressed() async {
    if (_closed || (!_weStartedScan && !_startInFlight)) return;
    _stopRequested = true;
    _weStartedScan = false;
    await _rfid.stopInventorySound();
    if (_rfid.isScanning) {
      await _rfid.stopScanning();
    }
    if (mounted) setState(() {});
  }

  Future<void> _startIfTray() async {
    if (_closed || !mounted || !_linkReady) return;
    if (_rfid.isScanning || _startInFlight) return;
    _startInFlight = true;
    if (mounted) setState(() {});
    try {
      final power = context.read<PrefService>().inventoryPower;
      var started = await _rfid.startInventoryScanning(
        power: power,
        skipBleProbe: true,
        trayFastSettle: true,
      );
      if (!started &&
          !_stopRequested &&
          !_closed &&
          mounted &&
          _linkReady &&
          !_rfid.isScanning) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (_stopRequested || _closed || !mounted || !_linkReady || _rfid.isScanning) {
          return;
        }
        started = await _rfid.startInventoryScanning(power: power);
      }
      if (_closed || _stopRequested) {
        if (started || _rfid.isScanning) await _rfid.stopScanning();
        _weStartedScan = false;
        return;
      }
      _weStartedScan = started;
      if (mounted) setState(() {});
    } finally {
      _startInFlight = false;
      if (mounted) setState(() {});
    }
  }

  void _onTag(String raw) {
    if (_closed || !_linkReady) return;
    final key = normalizeScanKey(raw);
    if (key.isEmpty) return;
    _noteSeen(key);
    final known = _onTray[key];
    if (known != null) {
      known.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
      return;
    }
    if (!_lookupPending.add(key)) return;
    unawaited(_resolve(key));
  }

  Future<void> _resolve(String key) async {
    try {
      final item = await _db.findBulkItemByScanKey(key);
      if (_closed || item == null || !_linkReady) return;
      final id = _itemKey(item);
      final now = DateTime.now().millisecondsSinceEpoch;
      final existing = _onTray[id];
      if (existing != null) {
        existing.lastSeenMs = now;
        _onTray[key] = existing;
        return;
      }
      final row = _TrayOnTray(item)..lastSeenMs = now;
      _onTray[id] = row;
      _onTray[key] = row;
      _recompute();
      if (mounted) setState(() {});
    } finally {
      _lookupPending.remove(key);
    }
  }

  /// A key counts as new only the first time it is read in this run.
  void _noteSeen(String key) {
    if (_seenKeys.add(key)) {
      _lastNewKeyMs = DateTime.now().millisecondsSinceEpoch;
    }
  }

  /// No new tag for a short beat means everything on the tray was read.
  void _maybeSettle() {
    if (_closed || _pausing || !_weStartedScan) return;
    if (!_rfid.isScanning || _seenKeys.isEmpty || _lastNewKeyMs == 0) return;
    final quiet = DateTime.now().millisecondsSinceEpoch - _lastNewKeyMs;
    if (quiet < 1500) return;
    unawaited(_pauseAfterSettled());
  }

  Future<void> _pauseAfterSettled() async {
    if (_closed || _pausing || !_weStartedScan || !_rfid.isScanning) return;
    _pausing = true;
    _weStartedScan = false;
    try {
      await _rfid.stopInventorySound();
      if (!_closed && _rfid.isScanning) {
        await _rfid.stopScanning();
      }
    } finally {
      _pausing = false;
    }
    if (mounted) setState(() {});
  }

  String _itemKey(BulkItem item) {
    final code = normalizeScanKey(item.itemCode);
    if (code.isNotEmpty) return 'code:$code';
    final rfid = normalizeScanKey(item.rfid);
    if (rfid.isNotEmpty) return 'rfid:$rfid';
    final epc = normalizeScanKey(item.epc);
    if (epc.isNotEmpty) return 'epc:$epc';
    return 'id:${item.bulkItemId}';
  }

  void _dropLeftTags() {
    _maybeSettle();
    if (_closed || _onTray.isEmpty || !_rfid.isScanning) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final stale = <String>[];
    final seenItems = <_TrayOnTray>{};
    for (final entry in _onTray.entries) {
      if (!seenItems.add(entry.value)) continue;
      if (now - entry.value.lastSeenMs >= 3000) stale.add(entry.key);
    }
    if (stale.isEmpty) return;
    final drop = stale.map((key) => _onTray[key]).toSet();
    final gone = _onTray.entries
        .where((entry) => drop.contains(entry.value))
        .map((entry) => entry.key)
        .toList();
    _onTray.removeWhere((_, row) => drop.contains(row));
    for (final key in gone) {
      _seenKeys.remove(key);
    }
    _recompute();
    if (mounted) setState(() {});
  }

  void _recompute() {
    final rows = <_TrayOnTray>{};
    for (final row in _onTray.values) {
      rows.add(row);
    }
    var gross = 0.0;
    var net = 0.0;
    var pieces = 0;
    for (final row in rows) {
      gross += _weight(row.item.grossWeight);
      net += _weight(row.item.netWeight);
      final pcs = row.item.pcs;
      pieces += pcs > 0 ? pcs : 1;
    }
    _gross = gross;
    _net = net;
    _pieces = pieces;
  }

  double _weight(String raw) => double.tryParse(raw.trim()) ?? 0;

  @override
  Widget build(BuildContext context) {
    final s = context.s;
    final connected = _linkReady || _rfid.trayReaderActive;
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight),
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF5231A7), Color(0xFFD32940)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            iconTheme: const IconThemeData(color: Colors.white),
            title: Text(
              s.trayView,
              style: AppFonts.poppins(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                fontSize: 18,
              ),
            ),
          ),
        ),
      ),
      body: SafeArea(
        child: connected
            ? Column(
                children: [
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        return SingleChildScrollView(
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minHeight: constraints.maxHeight,
                            ),
                            child: Center(
                              child: _Totals(
                                landscape: landscape,
                                grossLabel: s.totalGrossWt,
                                netLabel: s.totalNetWt,
                                piecesLabel: s.totalPieces,
                                gross: _gross,
                                net: _net,
                                pieces: _pieces,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      landscape ? 24 : 20,
                      0,
                      landscape ? 24 : 20,
                      landscape ? 12 : 20,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: _ScanButton(
                            label: s.start,
                            filled: true,
                            enabled: !_startInFlight &&
                                !_weStartedScan &&
                                !_rfid.isScanning,
                            onPressed: _onStartPressed,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _ScanButton(
                            label: s.stop,
                            filled: false,
                            enabled: _weStartedScan || _startInFlight,
                            onPressed: _onStopPressed,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    s.trayNotConnected,
                    textAlign: TextAlign.center,
                    style: AppFonts.poppins(
                      fontSize: 28,
                      fontWeight: FontWeight.w600,
                      color: Colors.black54,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class _Totals extends StatelessWidget {
  const _Totals({
    required this.landscape,
    required this.grossLabel,
    required this.netLabel,
    required this.piecesLabel,
    required this.gross,
    required this.net,
    required this.pieces,
  });

  final bool landscape;
  final String grossLabel;
  final String netLabel;
  final String piecesLabel;
  final double gross;
  final double net;
  final int pieces;

  @override
  Widget build(BuildContext context) {
    final figures = [
      _Figure(label: grossLabel, value: gross.toStringAsFixed(3)),
      _Figure(label: netLabel, value: net.toStringAsFixed(3)),
      _Figure(label: piecesLabel, value: '$pieces'),
    ];
    final valueSize = landscape ? 32.0 : 40.0;
    final labelSize = landscape ? 15.0 : 16.0;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: landscape ? 24 : 20,
        vertical: landscape ? 8 : 12,
      ),
      child: Material(
        elevation: 3,
        color: Colors.white,
        shadowColor: const Color(0x335231A7),
        borderRadius: BorderRadius.circular(16),
        child: Container(
          width: double.infinity,
          padding: EdgeInsets.symmetric(
            horizontal: 20,
            vertical: landscape ? 12 : 20,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE4DCF5)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < figures.length; i++) ...[
                if (i > 0) ...[
                  SizedBox(height: landscape ? 8 : 14),
                  const Divider(height: 1, color: Color(0xFFE4DCF5)),
                  SizedBox(height: landscape ? 8 : 14),
                ],
                figures[i].copyWith(
                  valueSize: valueSize,
                  labelSize: labelSize,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Figure extends StatelessWidget {
  const _Figure({
    required this.label,
    required this.value,
    this.valueSize = 48,
    this.labelSize = 18,
  });

  final String label;
  final String value;
  final double valueSize;
  final double labelSize;

  _Figure copyWith({double? valueSize, double? labelSize}) {
    return _Figure(
      label: label,
      value: value,
      valueSize: valueSize ?? this.valueSize,
      labelSize: labelSize ?? this.labelSize,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            textAlign: TextAlign.center,
            style: AppFonts.poppins(
              fontSize: valueSize,
              fontWeight: FontWeight.w700,
              color: const Color(0xFF1A1A1A),
              height: 1.05,
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppFonts.poppins(
            fontSize: labelSize,
            fontWeight: FontWeight.w600,
            color: const Color(0xFF5231A7),
          ),
        ),
      ],
    );
  }
}

class _ScanButton extends StatelessWidget {
  const _ScanButton({
    required this.label,
    required this.filled,
    required this.enabled,
    required this.onPressed,
  });

  final String label;
  final bool filled;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (filled) {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: enabled
              ? const LinearGradient(
                  colors: [Color(0xFF5231A7), Color(0xFFD32940)],
                )
              : LinearGradient(
                  colors: [Colors.grey.shade400, Colors.grey.shade500],
                ),
          borderRadius: BorderRadius.circular(10),
        ),
        child: ElevatedButton(
          onPressed: enabled ? onPressed : null,
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.transparent,
            shadowColor: Colors.transparent,
            disabledBackgroundColor: Colors.transparent,
            foregroundColor: Colors.white,
            disabledForegroundColor: Colors.white,
            minimumSize: const Size.fromHeight(48),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: Text(
            label,
            style: AppFonts.poppins(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ),
      );
    }
    return OutlinedButton(
      onPressed: enabled ? onPressed : null,
      style: OutlinedButton.styleFrom(
        foregroundColor: const Color(0xFFD32940),
        disabledForegroundColor: Colors.grey,
        minimumSize: const Size.fromHeight(48),
        side: BorderSide(
          color: enabled ? const Color(0xFFD32940) : Colors.grey.shade400,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      child: Text(
        label,
        style: AppFonts.poppins(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: enabled ? const Color(0xFFD32940) : Colors.grey,
        ),
      ),
    );
  }
}
