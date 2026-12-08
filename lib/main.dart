import 'dart:async';
import 'dart:convert'; // [ADDED] For jsonEncode() when formatting data for Firebase

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart'; // [ADDED] For GPS coordinates
import 'package:http/http.dart' as http; // [ADDED] For sending HTTP POST requests to Firebase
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
      home: const DecibelPage(),
    );
  }
}

class DecibelPage extends StatefulWidget {
  const DecibelPage({super.key});

  @override
  State<DecibelPage> createState() => _DecibelPageState();
}

class _DecibelPageState extends State<DecibelPage> {
  NoiseMeter? _noiseMeter;
  StreamSubscription<NoiseReading>? _subscription;
  StreamSubscription<Position>? _positionSub; // [ADDED] Listens to live GPS updates while recording

  bool _isRecording = false;
  bool _isUploading = false; // [ADDED] Tracks whether Firebase upload is in progress
  double _currentDb = 0;
  double _maxDb = 0;
  Position? _currentPosition; // [ADDED] Stores the latest GPS latitude, longitude, and altitude
  String? _error;
  String? _uploadStatus; // [ADDED] Displays Firebase upload feedback message

  // Target endpoint for Firebase Realtime Database
  static const String _firebaseUrl =
      'PLACEHOLDER';

  Future<void> _start() async {
    // Microphone Permission & Authroization
    final micStatus = await Permission.microphone.request();
    if (!micStatus.isGranted) {
      if (micStatus.isPermanentlyDenied) {
        await openAppSettings();
      }
      setState(() => _error = 'Izin mikrofon ditolak. Aktifkan di pengaturan.');
      return;
    }

    if (!statuses[Permission.microphone]!.isGranted) {
      setState(() => _error = 'Izin mikrofon ditolak. Aktifkan di pengaturan.');
      return;
    }

    // [ADDED] Stops startup if user denies GPS permission
    if (!statuses[Permission.locationWhenInUse]!.isGranted) {
      setState(() => _error = 'Izin lokasi GPS ditolak. Aktifkan di pengaturan.');
      return;
    }

    // [ADDED] Checks if the phone's GPS hardware toggle is turned on
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      setState(() => _error = 'GPS mati. Aktifkan layanan lokasi di HP.');
      return;
    }

    try {
      // [ADDED] Fetches initial GPS lock and starts streaming location updates
      final initialPos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      setState(() => _currentPosition = initialPos);

      _positionSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 1,
        ),
      ).listen((Position pos) {
        setState(() => _currentPosition = pos);
      });
      // [END ADDED]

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
        _uploadStatus = null; // [ADDED] Clears previous upload status message
      });
    } catch (e) {
      setState(() => _error = 'Gagal memulai: $e');
    }
  }

  void _onData(NoiseReading reading) {
    setState(() {
      _currentDb = reading.meanDecibel;
      if (reading.maxDecibel > _maxDb) _maxDb = reading.maxDecibel;
    });
  }

  // [MODIFIED] Made async to cancel GPS stream and trigger Firebase upload on stop
  Future<void> _stop() async {
    _subscription?.cancel();
    _subscription = null;
    _positionSub?.cancel(); // [ADDED] Stops GPS tracking when recording stops
    _positionSub = null; // [ADDED]
    setState(() => _isRecording = false);

    await _sendToFirebase(); // [ADDED] Automatically sends recorded dB + GPS to Firebase
  }

  // [ADDED] Entire function below encodes decibel + GPS into JSON and sends it to Firebase
  Future<void> _sendToFirebase() async {
    if (_currentPosition == null) {
      setState(() => _error = 'Koordinat GPS belum terkunci.');
      return;
    }

    setState(() {
      _isUploading = true;
      _error = null;
      _uploadStatus = 'Mengirim ke Firebase...';
    });

    try {
      final response = await http.post(
        Uri.parse(_firebaseUrl),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'decibel': double.parse(_currentDb.toStringAsFixed(2)),
          'maxDecibel': double.parse(_maxDb.toStringAsFixed(2)),
          'latitude': _currentPosition!.latitude,
          'longitude': _currentPosition!.longitude,
          'altitude': _currentPosition!.altitude,
          'timestamp': DateTime.now().toIso8601String(),
        }),
      );

      if (response.statusCode == 200) {
        setState(() => _uploadStatus = 'Terkirim ke Firebase!');
      } else {
        setState(() {
          _uploadStatus = null;
          _error = 'Gagal kirim (${response.statusCode}): ${response.body}';
        });
      }
    } catch (e) {
      setState(() {
        _uploadStatus = null;
        _error = 'Error jaringan: $e';
      });
    } finally {
      setState(() => _isUploading = false);
    }
  }
  // [END ADDED]

  void _reset() => setState(() {
        _currentDb = 0;
        _maxDb = 0;
        _uploadStatus = null; // [ADDED] Resets upload message
        _error = null; // [ADDED] Resets error message
      });

  @override
  void dispose() {
    _subscription?.cancel();
    _positionSub?.cancel(); // [ADDED] Cleans up GPS stream when screen closes
    super.dispose();
  }

  String get _label {
    if (_currentDb < 50) return 'Tenang';
    if (_currentDb < 70) return 'Normal';
    if (_currentDb < 85) return 'Keras';
    return 'Berbahaya';
  }

  Color get _color {
    if (_currentDb < 50) return Colors.green;
    if (_currentDb < 70) return Colors.teal;
    if (_currentDb < 85) return Colors.orange;
    return Colors.red;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pengukur Desibel')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              _currentDb.toStringAsFixed(1),
              style: TextStyle(
                fontSize: 80,
                fontWeight: FontWeight.bold,
                color: _color,
              ),
            ),
            const Text('dB', style: TextStyle(fontSize: 24)),
            const SizedBox(height: 12),
            Chip(
              label: Text(_label),
              backgroundColor: _color.withValues(alpha: 0.15),
              side: BorderSide(color: _color),
            ),
            const SizedBox(height: 24),
            LinearProgressIndicator(
              value: (_currentDb / 120).clamp(0.0, 1.0),
              minHeight: 12,
              color: _color,
              borderRadius: BorderRadius.circular(6),
            ),
            const SizedBox(height: 16),
            Text('Maksimum: ${_maxDb.toStringAsFixed(1)} dB'),

            // [ADDED] Displays live latitude & longitude below the max dB text
            const SizedBox(height: 8),
            Text(
              _currentPosition != null
                  ? 'GPS: ${_currentPosition!.latitude.toStringAsFixed(6)}, ${_currentPosition!.longitude.toStringAsFixed(6)}'
                  : 'GPS: Menunggu koordinat...',
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),

            // [ADDED] Displays green confirmation text when Firebase receives the data
            if (_uploadStatus != null) ...[
              const SizedBox(height: 12),
              Text(
                _uploadStatus!,
                style: const TextStyle(
                  color: Colors.green,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
            // [END ADDED]

            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.red),
              ),
            ],
            const SizedBox(height: 32),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: _isRecording ? _stop : _start,
                  icon: Icon(_isRecording ? Icons.stop : Icons.mic),
                  label: Text(_isRecording ? 'Berhenti' : 'Mulai'),
                ),
                const SizedBox(width: 12),
                OutlinedButton(onPressed: _reset, child: const Text('Reset')),
              ],
            ),

            // [ADDED] Manual upload button to resend current reading to Firebase anytime
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: (_isUploading || _currentPosition == null)
                  ? null
                  : _sendToFirebase,
              icon: const Icon(Icons.cloud_upload),
              label: const Text('Kirim ke Firebase'),
            ),
            // [END ADDED]
          ],
        ),
      ),
    );
  }
}