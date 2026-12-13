import 'dart:async';
import 'dart:convert';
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
  final LatLng point;
  final double decibel;
  final double maxDecibel;
  final DateTime timestamp;

  _NoisePin({
    required this.id,
    required this.point,
    required this.decibel,
    required this.maxDecibel,
    required this.timestamp,
  });

  bool get isExpired => DateTime.now().difference(timestamp).inSeconds > 30;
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
  final Random _random = Random();

  bool _isRecording = false;
  bool _isUploading = false;
  double _currentDb = 0;
  double _maxDb = 0;
  Position? _currentPosition;
  String? _error;
  String? _uploadStatus;
  int? _nextUploadInSecs;
  _NoisePin? _selectedPin;

  final List<_NoisePin> _pins = [];

  static const String _firebaseBaseUrl =
      'PALCEHOLDER';
  static const String _firebaseJsonUrl = '$_firebaseBaseUrl.json';

  // Default center (Bandung) before GPS lock
  static const LatLng _defaultCenter = LatLng(-6.9175, 107.6191);

  @override
  void initState() {
    super.initState();
    _fetchPinsFromFirebase();

    // Remove expired (>30s) pins from the map UI every 2 seconds
    _cleanupTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _removeExpiredLocalPins();
    });
  }

  void _removeExpiredLocalPins() {
    final hasExpired = _pins.any((pin) => pin.isExpired);
    if (!hasExpired) return;

    setState(() {
      _pins.removeWhere((pin) => pin.isExpired);
      if (_selectedPin != null && _selectedPin!.isExpired) {
        _selectedPin = null;
      }
    });
  }

  /// Fetches all pins from Firebase, deletes any older than 30s,
  /// and replaces the local list (old data removed before new data added).
  Future<void> _fetchPinsFromFirebase() async {
    try {
      final response = await http.get(Uri.parse(_firebaseJsonUrl));
      if (response.statusCode != 200) return;

      if (response.body == 'null') {
        if (mounted) {
          setState(() {
            _pins.clear();
            _selectedPin = null;
          });
        }
        return;
      }

      final Map<String, dynamic> data = jsonDecode(response.body);
      final List<_NoisePin> freshPins = [];
      final List<Future<void>> deleteRequests = [];

      data.forEach((key, value) {
        if (value is Map<String, dynamic>) {
          final lat = (value['latitude'] as num?)?.toDouble();
          final lng = (value['longitude'] as num?)?.toDouble();
          final db = (value['decibel'] as num?)?.toDouble() ?? 0.0;
          final maxDb = (value['maxDecibel'] as num?)?.toDouble() ?? 0.0;
          final rawTs = value['timestamp']?.toString() ?? '';
          final parsedTs = DateTime.tryParse(rawTs);

          if (lat != null && lng != null && parsedTs != null) {
            final pin = _NoisePin(
              id: key,
              point: LatLng(lat, lng),
              decibel: db,
              maxDecibel: maxDb,
              timestamp: parsedTs,
            );

            if (pin.isExpired) {
              deleteRequests.add(
                http.delete(Uri.parse('$_firebaseBaseUrl/$key.json')),
              );
            } else {
              freshPins.add(pin);
            }
          }
        }
      });

      if (deleteRequests.isNotEmpty) {
        await Future.wait(deleteRequests);
      }

      if (mounted) {
        setState(() {
          // Remove old local data before adding new data
          _pins
            ..clear()
            ..addAll(freshPins);
          if (_selectedPin != null &&
              !_pins.any((p) => p.id == _selectedPin!.id)) {
            _selectedPin = null;
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Gagal memuat pin dari Firebase: $e');
      }
    }
  }

  /// Deletes all Firebase entries older than 30 seconds before adding new data.
  Future<void> _deleteExpiredFromFirebase() async {
    try {
      final response = await http.get(Uri.parse(_firebaseJsonUrl));
      if (response.statusCode != 200 || response.body == 'null') return;

      final Map<String, dynamic> data = jsonDecode(response.body);
      final List<Future<void>> deleteRequests = [];

      data.forEach((key, value) {
        if (value is Map<String, dynamic>) {
          final rawTs = value['timestamp']?.toString() ?? '';
          final parsedTs = DateTime.tryParse(rawTs);
          if (parsedTs == null ||
              DateTime.now().difference(parsedTs).inSeconds > 30) {
            deleteRequests.add(
              http.delete(Uri.parse('$_firebaseBaseUrl/$key.json')),
            );
          }
        }
      });

      if (deleteRequests.isNotEmpty) {
        await Future.wait(deleteRequests);
      }
    } catch (_) {
      // Ignore cleanup errors so new upload can still proceed
    }
  }

  Future<void> _start() async {
    final statuses = await [
      Permission.microphone,
      Permission.locationWhenInUse,
    ].request();

    if (!statuses[Permission.microphone]!.isGranted) {
      setState(() => _error = 'Izin mikrofon ditolak. Aktifkan di pengaturan.');
      return;
    }

    if (!statuses[Permission.locationWhenInUse]!.isGranted) {
      setState(() => _error = 'Izin lokasi GPS ditolak. Aktifkan di pengaturan.');
      return;
    }

    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      setState(() => _error = 'GPS mati. Aktifkan layanan lokasi di HP.');
      return;
    }

    try {
      final initialPos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      setState(() => _currentPosition = initialPos);
      _moveCameraTo(initialPos);

      _positionSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 1,
        ),
      ).listen((Position pos) {
        setState(() => _currentPosition = pos);
      });

      _noiseMeter ??= NoiseMeter();
      _subscription = _noiseMeter!.noise.listen(
        _onData,
        onError: (Object e) => setState(() {
          _error = 'Terjadi kesalahan: $e';
          _isRecording = false;
        }),
      );

      setState(() {
        _isRecording = true;
        _error = null;
        _uploadStatus = null;
      });

      _scheduleNextUpload();
    } catch (e) {
      setState(() => _error = 'Gagal memulai: $e');
    }
  }

  void _moveCameraTo(Position pos) {
    _mapController.move(LatLng(pos.latitude, pos.longitude), 17);
  }

  void _onData(NoiseReading reading) {
    setState(() {
      _currentDb = reading.meanDecibel;
      if (reading.maxDecibel > _maxDb) _maxDb = reading.maxDecibel;
    });
  }

  // Schedules background uploads at a random interval between 5 and 25 seconds
  void _scheduleNextUpload() {
    _uploadTimer?.cancel();
    if (!_isRecording) return;

    final delaySeconds = 5 + _random.nextInt(21); // 5..25 seconds
    setState(() => _nextUploadInSecs = delaySeconds);

    _uploadTimer = Timer(Duration(seconds: delaySeconds), () async {
      if (!_isRecording) return;
      await _sendToFirebase();
      if (_isRecording) {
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

    setState(() {
      _isUploading = true;
      _error = null;
      _uploadStatus = 'Membersihkan data lama & mengirim...';
    });

    try {
      // 1. Remove old data (>30s) from Firebase and local list before adding new data
      await _deleteExpiredFromFirebase();
      _removeExpiredLocalPins();

      final db = double.parse(_currentDb.toStringAsFixed(2));
      final maxDb = double.parse(_maxDb.toStringAsFixed(2));
      final lat = _currentPosition!.latitude;
      final lng = _currentPosition!.longitude;
      final alt = _currentPosition!.altitude;
      final now = DateTime.now();
      final timestamp = now.toIso8601String();

      // 2. Add new data to Firebase
      final response = await http.post(
        Uri.parse(_firebaseJsonUrl),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'decibel': db,
          'maxDecibel': maxDb,
          'latitude': lat,
          'longitude': lng,
          'altitude': alt,
          'timestamp': timestamp,
        }),
      );

      if (response.statusCode == 200) {
        final resBody = jsonDecode(response.body);
        final pinId = (resBody is Map && resBody['name'] != null)
            ? resBody['name'].toString()
            : timestamp;

        if (mounted) {
          setState(() {
            _uploadStatus = 'Terkirim ke Firebase!';
            _pins.add(
              _NoisePin(
                id: pinId,
                point: LatLng(lat, lng),
                decibel: db,
                maxDecibel: maxDb,
                timestamp: now,
              ),
            );
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _uploadStatus = null;
            _error = 'Gagal kirim (${response.statusCode}): ${response.body}';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _uploadStatus = null;
          _error = 'Error jaringan: $e';
        });
      }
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
            onPressed: _fetchPinsFromFirebase,
            icon: const Icon(Icons.refresh),
            tooltip: 'Muat ulang pin',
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
              onTap: (_, __) => setState(() => _selectedPin = null),
            ),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.example.flutter_application_uraban_noise_detection',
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

                  // Decibel pins from Firebase (auto-expire after 30s)
                  ..._pins.map((pin) {
                    final pinColor = _colorFor(pin.decibel);
                    return Marker(
                      point: pin.point,
                      width: 56,
                      height: 56,
                      child: GestureDetector(
                        onTap: () => setState(() => _selectedPin = pin),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: pinColor,
                                borderRadius: BorderRadius.circular(10),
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
                    '${DateTime.now().difference(_selectedPin!.timestamp).inSeconds}d lalu',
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
                              'Maks: ${_maxDb.toStringAsFixed(1)} dB • ${_pins.length} pin',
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