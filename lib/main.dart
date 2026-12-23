import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:noise_meter/noise_meter.dart';
import 'package:permission_handler/permission_handler.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pengukur Desibel & GPS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const DecibelMapPage(),
    );
  }
}

class _NoisePin {
  final String id;
  final String deviceId;
  final LatLng point;
  final double decibel;
  final double maxDecibel;
  final DateTime timestamp;

  _NoisePin({
    required this.id,
    required this.deviceId,
    required this.point,
    required this.decibel,
    required this.maxDecibel,
    required this.timestamp,
  });

  bool isExpiredAt(DateTime serverNow) =>
      serverNow.difference(timestamp).inSeconds > 30;

  int ageSecondsAt(DateTime serverNow) =>
      max(0, serverNow.difference(timestamp).inSeconds);
}

class DecibelMapPage extends StatefulWidget {
  const DecibelMapPage({super.key});

  @override
  State<DecibelMapPage> createState() => _DecibelMapPageState();
}

class _DecibelMapPageState extends State<DecibelMapPage> {
  NoiseMeter? _noiseMeter;
  StreamSubscription<NoiseReading>? _subscription;
  StreamSubscription<Position>? _positionSub;
  final MapController _mapController = MapController();

  Timer? _uploadTimer;
  Timer? _cleanupTimer;
  Timer? _reconnectTimer;
  Timer? _streamWatchdogTimer;

  http.Client? _streamClient;
  StreamSubscription<String>? _streamSub;
  int _streamGeneration = 0;

  final Random _random = Random();
  late final String _deviceId;

  bool _isStarting = false;
  bool _isRecording = false;
  bool _isUploading = false;
  bool _isStreamConnected = false;

  int _serverOffsetMs = 0;
  double _currentDb = 0;
  double _maxDb = 0;
  Position? _currentPosition;
  String? _error;
  String? _uploadStatus;
  int? _nextUploadInSecs;
  _NoisePin? _selectedPin;

  // Keyed by device/node ID so one phone always maps to one pin
  final Map<String, Map<String, dynamic>> _rawPinsById = {};
  final Map<String, _NoisePin> _pinsById = {};

  // Verify this matches your active Firebase Realtime Database URL (no trailing .json)
  static const String _firebaseBaseUrl =
      'https://testnoisecapture12-default-rtdb.asia-southeast1.firebasedatabase.app/captures';
  static const String _firebaseJsonUrl = '$_firebaseBaseUrl.json';

  // Default center (Bandung) before GPS lock
  static const LatLng _defaultCenter = LatLng(-6.9175, 107.6191);

  @override
  void initState() {
    super.initState();
    _deviceId =
        'dev_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${_random.nextInt(1 << 20).toRadixString(36)}';

    _connectFirebaseStream();

    // Hide expired (>30s) pins locally every 2s without firing cross-device DELETEs
    _cleanupTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _removeExpiredLocalPins();
    });
  }

  DateTime _serverNow() => DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch + _serverOffsetMs,
        isUtc: true,
      );

  void _removeExpiredLocalPins() {
    if (!mounted) return;
    final serverNow = _serverNow();
    final expiredKeys = _pinsById.entries
        .where((e) => e.value.isExpiredAt(serverNow))
        .map((e) => e.key)
        .toList();

    if (expiredKeys.isEmpty) return;

    setState(() {
      for (final key in expiredKeys) {
        _pinsById.remove(key);
        _rawPinsById.remove(key);
      }
      if (_selectedPin != null && expiredKeys.contains(_selectedPin!.id)) {
        _selectedPin = null;
      }
    });
  }

  void _closeStream() {
    _streamGeneration++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _streamWatchdogTimer?.cancel();
    _streamWatchdogTimer = null;
    _streamSub?.cancel();
    _streamSub = null;
    _streamClient?.close();
    _streamClient = null;
  }

  void _resetStreamWatchdog(int gen) {
    _streamWatchdogTimer?.cancel();
    // Firebase sends keep-alive every ~30s; reconnect if silent for 50s
    _streamWatchdogTimer = Timer(const Duration(seconds: 50), () {
      if (!mounted || gen != _streamGeneration) return;
      _connectFirebaseStream();
    });
  }

  void _scheduleReconnect(int gen) {
    if (!mounted || gen != _streamGeneration) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || gen != _streamGeneration) return;
      _connectFirebaseStream();
    });
  }

  /// Opens a real-time Server-Sent Events (SSE) stream to Firebase Realtime Database.
  Future<void> _connectFirebaseStream() async {
    _closeStream();
    final int gen = _streamGeneration;
    final client = http.Client();
    _streamClient = client;

    try {
      final request = http.Request('GET', Uri.parse(_firebaseJsonUrl))
        ..headers['Accept'] = 'text/event-stream'
        ..headers['Cache-Control'] = 'no-cache';

      final response =
          await client.send(request).timeout(const Duration(seconds: 15));

      if (!mounted || gen != _streamGeneration) {
        client.close();
        return;
      }

      if (response.statusCode != 200) {
        client.close();
        final isAuthError =
            response.statusCode == 401 || response.statusCode == 403;
        setState(() {
          _isStreamConnected = false;
          _error = isAuthError
              ? 'Akses Firebase ditolak (${response.statusCode}). Cek Rules database.'
              : 'Gagal menyambung ke Firebase (${response.statusCode}).';
        });
        if (!isAuthError) {
          _scheduleReconnect(gen);
        }
        return;
      }

      // Estimate server clock offset from HTTP Date header to avoid clock skew
      final dateHeader = response.headers['date'];
      if (dateHeader != null) {
        try {
          final serverTime = HttpDate.parse(dateHeader);
          _serverOffsetMs = serverTime.millisecondsSinceEpoch -
              DateTime.now().millisecondsSinceEpoch;
        } catch (_) {}
      }

      setState(() {
        _isStreamConnected = true;
        if (_error != null &&
            (_error!.startsWith('Koneksi') ||
                _error!.startsWith('Gagal menyambung'))) {
          _error = null;
        }
      });

      _resetStreamWatchdog(gen);

      String currentEvent = '';
      final List<String> dataLines = [];

      _streamSub = response.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
        (line) {
          if (!mounted || gen != _streamGeneration) return;
          _resetStreamWatchdog(gen);

          if (line.isEmpty) {
            if (currentEvent.isNotEmpty) {
              _handleSseEvent(currentEvent, dataLines.join('\n'), gen);
              currentEvent = '';
              dataLines.clear();
            }
            return;
          }

          if (line.startsWith('event:')) {
            final val = line.substring(6);
            currentEvent = val.startsWith(' ') ? val.substring(1) : val;
          } else if (line.startsWith('data:')) {
            final val = line.substring(5);
            dataLines.add(val.startsWith(' ') ? val.substring(1) : val);
          }
        },
        onError: (Object _) {
          if (!mounted || gen != _streamGeneration) return;
          setState(() {
            _isStreamConnected = false;
            _error = 'Koneksi real-time terputus. Menyambungkan ulang...';
          });
          _scheduleReconnect(gen);
        },
        onDone: () {
          if (!mounted || gen != _streamGeneration) return;
          setState(() => _isStreamConnected = false);
          _scheduleReconnect(gen);
        },
        cancelOnError: true,
      );
    } on TimeoutException {
      if (!mounted || gen != _streamGeneration) {
        client.close();
        return;
      }
      client.close();
      setState(() {
        _isStreamConnected = false;
        _error = 'Koneksi ke Firebase timeout. Mencoba ulang...';
      });
      _scheduleReconnect(gen);
    } catch (e) {
      if (!mounted || gen != _streamGeneration) {
        client.close();
        return;
      }
      client.close();
      setState(() {
        _isStreamConnected = false;
        _error = 'Gagal menyambung ke Firebase: $e';
      });
      _scheduleReconnect(gen);
    }
  }

  void _handleSseEvent(String event, String rawData, int gen) {
    if (!mounted || gen != _streamGeneration) return;
    if (event == 'keep-alive') return;

    if (event == 'cancel' || event == 'auth_revoked') {
      _closeStream();
      setState(() {
        _isStreamConnected = false;
        _error = 'Akses Firebase ditolak atau dicabut ($event). Cek Rules.';
      });
      return;
    }

    if (event != 'put' && event != 'patch') return;

    dynamic decoded;
    try {
      decoded = jsonDecode(rawData);
    } catch (_) {
      return;
    }

    if (decoded is! Map) return;
    final path = decoded['path']?.toString() ?? '/';
    final data = decoded['data'];
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    final serverNow = _serverNow();

    setState(() {
      if (segments.isEmpty) {
        if (event == 'put') {
          _rawPinsById.clear();
          _pinsById.clear();
          if (data is Map) {
            data.forEach((k, v) {
              if (v is Map) {
                final key = k.toString();
                final map = Map<String, dynamic>.from(v);
                _rawPinsById[key] = map;
                _syncParsedPin(key, map, serverNow);
              }
            });
          }
        } else {
          // patch at root replaces or deletes each listed child key
          if (data is Map) {
            data.forEach((k, v) {
              final key = k.toString();
              if (v == null) {
                _rawPinsById.remove(key);
                _pinsById.remove(key);
              } else if (v is Map) {
                final map = Map<String, dynamic>.from(v);
                _rawPinsById[key] = map;
                _syncParsedPin(key, map, serverNow);
              }
            });
          }
        }
      } else if (segments.length == 1) {
        final key = segments[0];
        if (data == null) {
          _rawPinsById.remove(key);
          _pinsById.remove(key);
        } else if (data is Map) {
          if (event == 'put') {
            final map = Map<String, dynamic>.from(data);
            _rawPinsById[key] = map;
            _syncParsedPin(key, map, serverNow);
          } else {
            final existing = _rawPinsById[key] ?? <String, dynamic>{};
            data.forEach((k, v) {
              if (v == null) {
                existing.remove(k.toString());
              } else {
                existing[k.toString()] = v;
              }
            });
            _rawPinsById[key] = existing;
            _syncParsedPin(key, existing, serverNow);
          }
        }
      } else if (segments.length == 2 && event == 'put') {
        final key = segments[0];
        final field = segments[1];
        final existing = _rawPinsById[key];
        if (existing != null) {
          if (data == null) {
            existing.remove(field);
          } else {
            existing[field] = data;
          }
          _syncParsedPin(key, existing, serverNow);
        }
      }

      if (_selectedPin != null) {
        _selectedPin = _pinsById[_selectedPin!.id];
      }
    });
  }

  void _syncParsedPin(
    String key,
    Map<String, dynamic> rawMap,
    DateTime serverNow,
  ) {
    final pin = _parsePin(key, rawMap);
    if (pin == null || pin.isExpiredAt(serverNow)) {
      _pinsById.remove(key);
      _rawPinsById.remove(key);
      return;
    }
    _pinsById[key] = pin;
  }

  _NoisePin? _parsePin(String key, Map<String, dynamic> value) {
    final lat = (value['latitude'] as num?)?.toDouble();
    final lng = (value['longitude'] as num?)?.toDouble();
    final db = (value['decibel'] as num?)?.toDouble() ?? 0.0;
    final maxDb = (value['maxDecibel'] as num?)?.toDouble() ?? 0.0;
    final deviceId = value['deviceId']?.toString() ?? key;
    final rawTs = value['timestamp'];

    DateTime? parsedTs;
    if (rawTs is num && rawTs.isFinite) {
      parsedTs = DateTime.fromMillisecondsSinceEpoch(
        rawTs.toInt(),
        isUtc: true,
      );
    } else if (rawTs is String) {
      parsedTs = DateTime.tryParse(rawTs)?.toUtc();
    }

    if (lat == null ||
        lng == null ||
        parsedTs == null ||
        !lat.isFinite ||
        !lng.isFinite ||
        !db.isFinite ||
        !maxDb.isFinite) {
      return null;
    }

    return _NoisePin(
      id: key,
      deviceId: deviceId,
      point: LatLng(lat, lng),
      decibel: db.clamp(0.0, 160.0),
      maxDecibel: maxDb.clamp(0.0, 160.0),
      timestamp: parsedTs,
    );
  }

  Future<void> _start() async {
    if (_isStarting || _isRecording) return;
    _isStarting = true;

    try {
      // 1. Microphone permission
      final micStatus = await Permission.microphone.request();
      if (!mounted) return;
      if (!micStatus.isGranted) {
        if (micStatus.isPermanentlyDenied) {
          await openAppSettings();
        }
        if (!mounted) return;
        setState(
          () => _error = 'Izin mikrofon ditolak. Aktifkan di pengaturan.',
        );
        return;
      }

      // 2. GPS hardware toggle
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!mounted) return;
      if (!serviceEnabled) {
        setState(() => _error = 'GPS mati. Aktifkan layanan lokasi di HP.');
        return;
      }

      // 3. Location permission via Geolocator
      LocationPermission locPermission = await Geolocator.checkPermission();
      if (locPermission == LocationPermission.denied) {
        locPermission = await Geolocator.requestPermission();
      }
      if (!mounted) return;
      if (locPermission == LocationPermission.deniedForever) {
        await Geolocator.openAppSettings();
        if (!mounted) return;
        setState(
          () => _error = 'Izin lokasi diblokir. Aktifkan di pengaturan.',
        );
        return;
      }
      if (locPermission == LocationPermission.denied) {
        setState(() => _error = 'Izin lokasi GPS ditolak.');
        return;
      }

      // 4. Initial GPS lock & position stream
      final initialPos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      ).timeout(const Duration(seconds: 20));
      if (!mounted) return;

      setState(() => _currentPosition = initialPos);
      _moveCameraTo(initialPos);

      _positionSub?.cancel();
      _positionSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 1,
        ),
      ).listen(
        (Position pos) {
          if (!mounted) return;
          setState(() => _currentPosition = pos);
        },
        onError: (Object e) {
          if (!mounted) return;
          setState(() => _error = 'Error GPS: $e');
        },
      );

      // 5. Microphone decibel stream
      _subscription?.cancel();
      _noiseMeter ??= NoiseMeter();
      _subscription = _noiseMeter!.noise.listen(
        _onData,
        onError: (Object e) {
          if (!mounted) return;
          setState(() {
            _error = 'Terjadi kesalahan: $e';
            _isRecording = false;
          });
        },
      );

      setState(() {
        _isRecording = true;
        _error = null;
        _uploadStatus = null;
      });

      _scheduleNextUpload();
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _error = 'GPS timeout. Coba di area terbuka.');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Gagal memulai: $e');
    } finally {
      _isStarting = false;
    }
  }

  void _moveCameraTo(Position pos) {
    _mapController.move(LatLng(pos.latitude, pos.longitude), 17);
  }

  void _onData(NoiseReading reading) {
    if (!mounted) return;
    final mean = reading.meanDecibel;
    final peak = reading.maxDecibel;
    if (!mean.isFinite && !peak.isFinite) return;

    setState(() {
      if (mean.isFinite) _currentDb = mean.clamp(0.0, 160.0);
      if (peak.isFinite && peak > _maxDb) _maxDb = peak.clamp(0.0, 160.0);
    });
  }

  // Schedules background uploads at a random interval between 5 and 25 seconds
  void _scheduleNextUpload() {
    _uploadTimer?.cancel();
    if (!_isRecording) return;

    final delaySeconds = 5 + _random.nextInt(21); // 5..25 seconds
    setState(() => _nextUploadInSecs = delaySeconds);

    _uploadTimer = Timer(Duration(seconds: delaySeconds), () async {
      if (!mounted || !_isRecording) return;
      await _sendToFirebase();
      if (mounted && _isRecording) {
        _scheduleNextUpload();
      }
    });
  }

  void _stop() {
    _uploadTimer?.cancel();
    _uploadTimer = null;
    _subscription?.cancel();
    _subscription = null;
    _positionSub?.cancel();
    _positionSub = null;

    setState(() {
      _isRecording = false;
      _nextUploadInSecs = null;
    });
  }

  Future<void> _sendToFirebase() async {
    if (_isUploading || _currentPosition == null) return;

    final pos = _currentPosition!;
    if (!pos.latitude.isFinite || !pos.longitude.isFinite) return;

    setState(() {
      _isUploading = true;
      _error = null;
      _uploadStatus = 'Mengirim ke Firebase...';
    });

    try {
      final db = (_currentDb.isFinite ? _currentDb : 0.0).clamp(0.0, 160.0);
      final maxDb = (_maxDb.isFinite ? _maxDb : 0.0).clamp(0.0, 160.0);
      final alt = pos.altitude.isFinite ? pos.altitude : 0.0;

      // PUT overwrites this device's single entry so pins never overlap
      final response = await http
          .put(
            Uri.parse('$_firebaseBaseUrl/$_deviceId.json'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'deviceId': _deviceId,
              'decibel': double.parse(db.toStringAsFixed(2)),
              'maxDecibel': double.parse(maxDb.toStringAsFixed(2)),
              'latitude': pos.latitude,
              'longitude': pos.longitude,
              'altitude': alt,
              'timestamp': {'.sv': 'timestamp'},
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (!mounted) return;

      if (response.statusCode == 200) {
        setState(() => _uploadStatus = 'Terkirim ke Firebase!');
        // Active SSE stream updates the map automatically for all devices
      } else {
        setState(() {
          _uploadStatus = null;
          _error = 'Gagal kirim (${response.statusCode}): ${response.body}';
        });
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _uploadStatus = null;
        _error = 'Koneksi timeout saat mengirim ke Firebase.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadStatus = null;
        _error = 'Error jaringan: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _isUploading = false);
      }
    }
  }

  void _reset() => setState(() {
        _currentDb = 0;
        _maxDb = 0;
        _uploadStatus = null;
        _error = null;
      });

  @override
  void dispose() {
    _closeStream();
    _uploadTimer?.cancel();
    _cleanupTimer?.cancel();
    _subscription?.cancel();
    _positionSub?.cancel();
    _mapController.dispose();
    super.dispose();
  }

  String _labelFor(double db) {
    if (db < 50) return 'Tenang';
    if (db < 70) return 'Normal';
    if (db < 85) return 'Keras';
    return 'Berbahaya';
  }

  Color _colorFor(double db) {
    if (db < 50) return Colors.green;
    if (db < 70) return Colors.teal;
    if (db < 85) return Colors.orange;
    return Colors.red;
  }

  @override
  Widget build(BuildContext context) {
    final currentColor = _colorFor(_currentDb);
    final currentLabel = _labelFor(_currentDb);
    final serverNow = _serverNow();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Peta Desibel'),
        actions: [
          if (_currentPosition != null)
            IconButton(
              onPressed: () => _moveCameraTo(_currentPosition!),
              icon: const Icon(Icons.my_location),
              tooltip: 'Pusatkan ke lokasi saya',
            ),
          IconButton(
            onPressed: _connectFirebaseStream,
            icon: Icon(
              _isStreamConnected ? Icons.sync : Icons.sync_problem,
              color: _isStreamConnected ? Colors.teal : Colors.orange,
            ),
            tooltip: _isStreamConnected
                ? 'Terhubung real-time (ketuk untuk sambung ulang)'
                : 'Menyambungkan ulang ke Firebase...',
          ),
        ],
      ),
      body: Stack(
        children: [
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCenter: _currentPosition != null
                  ? LatLng(
                      _currentPosition!.latitude,
                      _currentPosition!.longitude,
                    )
                  : _defaultCenter,
              initialZoom: 15,
              onTap: (tapPosition, point) =>
                  setState(() => _selectedPin = null),
            ),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName:
                    'com.example.flutter_application_uraban_noise_detection',
              ),
              MarkerLayer(
                markers: [
                  // Current user GPS dot
                  if (_currentPosition != null)
                    Marker(
                      point: LatLng(
                        _currentPosition!.latitude,
                        _currentPosition!.longitude,
                      ),
                      width: 22,
                      height: 22,
                      child: Container(
                        decoration: BoxDecoration(
                          color: Colors.blue,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 3),
                          boxShadow: const [
                            BoxShadow(color: Colors.black26, blurRadius: 4),
                          ],
                        ),
                      ),
                    ),

                  // Real-time decibel pins from Firebase (1 live pin per device)
                  ..._pinsById.values.map((pin) {
                    final pinColor = _colorFor(pin.decibel);
                    final isMine = pin.deviceId == _deviceId;
                    return Marker(
                      point: pin.point,
                      width: 68,
                      height: 56,
                      alignment: Alignment.topCenter,
                      child: GestureDetector(
                        onTap: () => setState(() => _selectedPin = pin),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: pinColor,
                                borderRadius: BorderRadius.circular(10),
                                border: isMine
                                    ? Border.all(color: Colors.white, width: 2)
                                    : null,
                                boxShadow: const [
                                  BoxShadow(
                                    color: Colors.black26,
                                    blurRadius: 3,
                                  ),
                                ],
                              ),
                              child: Text(
                                '${pin.decibel.toStringAsFixed(0)} dB',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            Icon(Icons.location_on, color: pinColor, size: 28),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ],
          ),

          // Popup card when a pin is tapped
          if (_selectedPin != null)
            Positioned(
              top: 12,
              left: 16,
              right: 16,
              child: Card(
                elevation: 4,
                child: ListTile(
                  leading: CircleAvatar(
                    backgroundColor: _colorFor(_selectedPin!.decibel),
                    child: const Icon(Icons.graphic_eq, color: Colors.white),
                  ),
                  title: Text(
                    '${_selectedPin!.decibel.toStringAsFixed(1)} dB (${_labelFor(_selectedPin!.decibel)})',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: Text(
                    'Maks: ${_selectedPin!.maxDecibel.toStringAsFixed(1)} dB • '
                    '${_selectedPin!.deviceId == _deviceId ? "Saya" : "Pengguna lain"} • '
                    '${_selectedPin!.ageSecondsAt(serverNow)}d lalu',
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(() => _selectedPin = null),
                  ),
                ),
              ),
            ),

          // Bottom floating HUD
          Positioned(
            left: 16,
            right: 16,
            bottom: 16,
            child: Card(
              elevation: 6,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Text(
                              _currentDb.toStringAsFixed(1),
                              style: TextStyle(
                                fontSize: 36,
                                fontWeight: FontWeight.bold,
                                color: currentColor,
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Text('dB', style: TextStyle(fontSize: 16)),
                          ],
                        ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Chip(
                              label: Text(currentLabel),
                              backgroundColor:
                                  currentColor.withValues(alpha: 0.15),
                              side: BorderSide(color: currentColor),
                              visualDensity: VisualDensity.compact,
                            ),
                            Text(
                              'Maks: ${_maxDb.toStringAsFixed(1)} dB • ${_pinsById.length} pin',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Colors.grey,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: (_currentDb / 120).clamp(0.0, 1.0),
                      minHeight: 8,
                      color: currentColor,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    if (_isRecording && _nextUploadInSecs != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Kirim otomatis berikutnya dalam $_nextUploadInSecs detik',
                        style: const TextStyle(fontSize: 12, color: Colors.teal),
                      ),
                    ],
                    if (_uploadStatus != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        _uploadStatus!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.green,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 12, color: Colors.red),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        FilledButton.icon(
                          onPressed: _isRecording ? _stop : _start,
                          icon: Icon(_isRecording ? Icons.stop : Icons.mic),
                          label: Text(_isRecording ? 'Berhenti' : 'Mulai'),
                        ),
                        const SizedBox(width: 12),
                        OutlinedButton(
                          onPressed: _reset,
                          child: const Text('Reset'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}