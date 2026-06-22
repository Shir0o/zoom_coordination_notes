import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screen_capture_kit/screen_capture_kit.dart';

class AudioCaptureService {
  static final AudioCaptureService _instance = AudioCaptureService._internal();
  factory AudioCaptureService() => _instance;
  AudioCaptureService._internal();

  final ScreenCaptureKit _kit = ScreenCaptureKit();
  CaptureStream? _captureStream;
  FilterId? _filterId;

  StreamSubscription<CapturedFrame>? _videoSub;
  StreamSubscription<CapturedAudio>? _systemAudioSub;
  StreamSubscription<CapturedAudio>? _micAudioSub;

  bool _isRecording = false;
  bool get isRecording => _isRecording;

  // Master timeline starting time
  double _startTimeSeconds = 0.0;
  
  // Mixed float samples buffer
  final List<double> _mixedBuffer = [];
  
  // Keep track of how many samples we have already transcribed/processed in real-time
  int _lastTranscribedSampleIndex = 0;

  // Broadcast streams for UI updates
  final StreamController<double> _audioLevelController = StreamController<double>.broadcast();
  Stream<double> get audioLevelStream => _audioLevelController.stream;

  // Stream of new transcript segments
  final StreamController<String> _chunkTranscriptController = StreamController<String>.broadcast();
  Stream<String> get chunkTranscriptStream => _chunkTranscriptController.stream;

  // Initialize and start capturing
  Future<void> startRecording() async {
    if (_isRecording) return;

    try {
      final content = await _kit.getShareableContent();
      if (content.displays.isEmpty) {
        throw Exception("No displays found. Please verify Screen Recording permissions in macOS System Settings.");
      }

      final display = content.displays.first;
      _filterId = await _kit.createDisplayFilter(display);

      _mixedBuffer.clear();
      _lastTranscribedSampleIndex = 0;
      _startTimeSeconds = 0.0;

      // Start stream with audio & microphone enabled
      _captureStream = _kit.startCaptureStreamWithUpdater(
        _filterId!,
        capturesAudio: true,
        captureMicrophone: true,
        excludesCurrentProcessAudio: true, // Avoid recording app sounds if any
      );

      // Subscribe to video frames (must listen to keep stream active, but we discard them)
      _videoSub = _captureStream!.stream.listen((frame) {
        // Discard video frames
      });

      bool isFirstAudio = true;

      // Subscribe to system audio output (Zoom)
      _systemAudioSub = _captureStream!.audioStream?.listen((audio) {
        if (isFirstAudio) {
          _startTimeSeconds = audio.presentationTimeSeconds ?? 0.0;
          isFirstAudio = false;
        }
        _processAudioChunk(audio);
      });

      // Subscribe to microphone audio input (Your voice)
      _micAudioSub = _captureStream!.microphoneStream?.listen((audio) {
        if (isFirstAudio) {
          _startTimeSeconds = audio.presentationTimeSeconds ?? 0.0;
          isFirstAudio = false;
        }
        _processAudioChunk(audio);
      });

      _isRecording = true;
      debugPrint("ScreenCaptureKit recording started. System + Mic audio active.");
    } catch (e) {
      debugPrint("Error starting AudioCaptureService: $e");
      await stopRecording();
      rethrow;
    }
  }

  // Stop capturing and clean up resources
  Future<void> stopRecording() async {
    _isRecording = false;

    // Cancel subscriptions
    await _videoSub?.cancel();
    await _systemAudioSub?.cancel();
    await _micAudioSub?.cancel();

    _videoSub = null;
    _systemAudioSub = null;
    _micAudioSub = null;

    // Flush any remaining native audio buffers before releasing stream
    if (_captureStream != null) {
      await _captureStream!.flushPendingAudio(
        onSystemAudio: _processAudioChunk,
        onMicrophoneAudio: _processAudioChunk,
      );
      _captureStream = null;
    }

    if (_filterId != null) {
      _kit.releaseFilter(_filterId!);
      _filterId = null;
    }

    debugPrint("ScreenCaptureKit recording stopped.");
  }

  // Get the mixed floating point buffer
  List<double> getMixedBuffer() => List.unmodifiable(_mixedBuffer);

  // Extract the latest untranscribed mixed samples
  List<double> getNewSamples() {
    if (_mixedBuffer.length <= _lastTranscribedSampleIndex) return [];
    final newSamples = _mixedBuffer.sublist(_lastTranscribedSampleIndex);
    _lastTranscribedSampleIndex = _mixedBuffer.length;
    return newSamples;
  }

  // Save the full mixed buffer as a WAV file
  Future<String> saveFullWavFile() async {
    final tempDir = await getTemporaryDirectory();
    final path = "${tempDir.path}/session_full_${DateTime.now().millisecondsSinceEpoch}.wav";
    await writeWavFile(path, _mixedBuffer);
    return path;
  }

  // Save a specific list of float samples as a WAV file
  Future<String> saveSamplesToWavFile(List<double> samples) async {
    final tempDir = await getTemporaryDirectory();
    final path = "${tempDir.path}/session_chunk_${DateTime.now().millisecondsSinceEpoch}.wav";
    await writeWavFile(path, samples);
    return path;
  }

  // Core processing: Resample from original rate to 16000Hz mono and align by PTS
  void _processAudioChunk(CapturedAudio audio) {
    final pcmData = audio.pcmData;
    final sampleRate = audio.sampleRate;
    final channelCount = audio.channelCount;
    final format = audio.format;
    final pts = audio.presentationTimeSeconds ?? 0.0;

    if (pcmData.isEmpty) return;

    // 1. Parse PCM bytes to Float32 range [-1.0, 1.0]
    final List<double> floatSamples = [];
    final byteData = ByteData.sublistView(pcmData);

    if (format == 'f32') {
      final count = pcmData.length ~/ 4;
      for (int i = 0; i < count; i++) {
        floatSamples.add(byteData.getFloat32(i * 4, Endian.host));
      }
    } else {
      // s16 / raw
      final count = pcmData.length ~/ 2;
      for (int i = 0; i < count; i++) {
        floatSamples.add(byteData.getInt16(i * 2, Endian.host) / 32768.0);
      }
    }

    if (floatSamples.isEmpty) return;

    // 2. Downmix to Mono (Average channels)
    final List<double> monoSamples = [];
    for (int i = 0; i < floatSamples.length; i += channelCount) {
      double sum = 0;
      int count = 0;
      for (int c = 0; c < channelCount; c++) {
        if (i + c < floatSamples.length) {
          sum += floatSamples[i + c];
          count++;
        }
      }
      monoSamples.add(count > 0 ? sum / count : 0.0);
    }

    // 3. Resample to 16000 Hz using linear interpolation
    const targetSampleRate = 16000.0;
    final ratio = sampleRate / targetSampleRate;
    final resampledLength = (monoSamples.length / ratio).floor();
    if (resampledLength <= 0) return;

    final resampledSamples = List<double>.filled(resampledLength, 0.0);
    for (int i = 0; i < resampledLength; i++) {
      final srcIndex = i * ratio;
      final indexBelow = srcIndex.floor();
      final indexAbove = indexBelow + 1;
      final weight = srcIndex - indexBelow;

      if (indexAbove >= monoSamples.length) {
        resampledSamples[i] = monoSamples[indexBelow];
      } else {
        resampledSamples[i] = monoSamples[indexBelow] * (1 - weight) + monoSamples[indexAbove] * weight;
      }
    }

    // Calculate RMS audio level of this chunk and publish
    final level = _calculateRms(resampledSamples);
    _audioLevelController.add(level);

    // 4. Mix into the master timeline buffer based on Presentation Timestamp (PTS)
    for (int i = 0; i < resampledSamples.length; i++) {
      final samplePts = pts + (i / targetSampleRate);
      final indexInTimeline = ((samplePts - _startTimeSeconds) * targetSampleRate).round();
      if (indexInTimeline >= 0) {
        // Grow the mixed buffer to fit this sample
        while (_mixedBuffer.length <= indexInTimeline) {
          _mixedBuffer.add(0.0);
        }
        // Mix by summation
        _mixedBuffer[indexInTimeline] += resampledSamples[i];
      }
    }
  }

  // Calculate audio level (RMS)
  double _calculateRms(List<double> samples) {
    if (samples.isEmpty) return 0.0;
    double sumOfSquares = 0.0;
    for (final s in samples) {
      sumOfSquares += s * s;
    }
    return sqrt(sumOfSquares / samples.length);
  }

  // Helper: Write mixed float samples to a 16kHz Mono 16-bit WAV file on disk
  static Future<void> writeWavFile(String path, List<double> samples) async {
    final file = File(path);
    final numBytes = samples.length * 2;

    final header = _buildWavHeader(numBytes, 1, 16000, 16);
    final int16Bytes = Uint8List(numBytes);
    final byteData = ByteData.sublistView(int16Bytes);

    for (int i = 0; i < samples.length; i++) {
      double sample = samples[i];
      // Clamp to prevent overflow clipping in mixed audio
      if (sample < -1.0) sample = -1.0;
      if (sample > 1.0) sample = 1.0;

      final int val = (sample * 32767).round();
      byteData.setInt16(i * 2, val, Endian.little);
    }

    final sink = file.openWrite();
    sink.add(header);
    sink.add(int16Bytes);
    await sink.close();
  }

  // WAV header generator (44 bytes RIFF/WAVE format)
  static Uint8List _buildWavHeader(int numBytes, int numChannels, int sampleRate, int bitsPerSample) {
    final header = Uint8List(44);
    final data = ByteData.sublistView(header);

    // "RIFF"
    header[0] = 0x52; header[1] = 0x49; header[2] = 0x46; header[3] = 0x46;
    
    // File size - 8
    data.setUint32(4, numBytes + 36, Endian.little);
    
    // "WAVE"
    header[8] = 0x57; header[9] = 0x41; header[10] = 0x56; header[11] = 0x45;
    
    // "fmt "
    header[12] = 0x66; header[13] = 0x6d; header[14] = 0x74; header[15] = 0x20;
    
    // Subchunk1Size (16 for PCM)
    data.setUint32(16, 16, Endian.little);
    
    // AudioFormat (1 for PCM)
    data.setUint16(20, 1, Endian.little);
    
    // NumChannels
    data.setUint16(22, numChannels, Endian.little);
    
    // SampleRate
    data.setUint32(24, sampleRate, Endian.little);
    
    // ByteRate = SampleRate * NumChannels * BitsPerSample/8
    data.setUint32(28, sampleRate * numChannels * (bitsPerSample ~/ 8), Endian.little);
    
    // BlockAlign = NumChannels * BitsPerSample/8
    data.setUint16(32, numChannels * (bitsPerSample ~/ 8), Endian.little);
    
    // BitsPerSample
    data.setUint16(34, bitsPerSample, Endian.little);
    
    // "data"
    header[36] = 0x64; header[37] = 0x61; header[38] = 0x74; header[39] = 0x61;
    
    // Subchunk2Size
    data.setUint32(40, numBytes, Endian.little);

    return header;
  }
}
