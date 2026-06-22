import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whisper_flutter_new/whisper_flutter_new.dart';

class WhisperService {
  static final WhisperService _instance = WhisperService._internal();
  factory WhisperService() => _instance;
  WhisperService._internal();

  String? _modelDir;

  // Get the directory where Whisper models are saved
  Future<String> getModelDir() async {
    if (_modelDir != null) return _modelDir!;
    final dir = await getApplicationSupportDirectory();
    final whisperDir = Directory('${dir.path}/whisper_models');
    if (!whisperDir.existsSync()) {
      whisperDir.createSync(recursive: true);
    }
    _modelDir = whisperDir.path;
    return _modelDir!;
  }

  // Check if a specific model file exists locally
  Future<bool> isModelDownloaded(WhisperModel model) async {
    if (model == WhisperModel.none) return false;
    final dir = await getModelDir();
    final file = File(model.getPath(dir));
    return file.existsSync();
  }

  // List all local downloaded models
  Future<List<WhisperModel>> getDownloadedModels() async {
    final List<WhisperModel> downloaded = [];
    for (var model in WhisperModel.values) {
      if (model == WhisperModel.none) continue;
      if (await isModelDownloaded(model)) {
        downloaded.add(model);
      }
    }
    return downloaded;
  }

  // Delete a downloaded model to free up space
  Future<void> deleteModel(WhisperModel model) async {
    if (model == WhisperModel.none) return;
    final dir = await getModelDir();
    final file = File(model.getPath(dir));
    if (file.existsSync()) {
      await file.delete();
    }
  }

  // Custom model downloader that yields download progress (0.0 to 1.0)
  Stream<double> downloadModelWithProgress(WhisperModel model) async* {
    if (model == WhisperModel.none) return;
    final dir = await getModelDir();
    final file = File(model.getPath(dir));
    
    // We append .tmp so that interrupted downloads don't leave corrupted model files
    final tmpFile = File('${file.path}.tmp');
    if (tmpFile.existsSync()) {
      await tmpFile.delete();
    }

    final url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-${model.modelName}.bin";
    final client = http.Client();
    final request = http.Request('GET', Uri.parse(url));
    final response = await client.send(request);
    
    if (response.statusCode != 200) {
      throw Exception("Failed to download model: HTTP ${response.statusCode}");
    }
    
    final totalBytes = response.contentLength ?? 0;
    int receivedBytes = 0;
    
    final sink = tmpFile.openWrite();
    
    await for (var chunk in response.stream) {
      sink.add(chunk);
      receivedBytes += chunk.length;
      if (totalBytes > 0) {
        yield receivedBytes / totalBytes;
      }
    }
    
    await sink.close();
    client.close();

    // Rename tmp file to final destination once complete
    if (file.existsSync()) {
      await file.delete();
    }
    await tmpFile.rename(file.path);
    yield 1.0;
  }

  // Transcribe a local 16kHz mono WAV file to text
  Future<String> transcribe({
    required WhisperModel model,
    required String audioPath,
    bool isTranslate = false,
    String language = "auto",
  }) async {
    final dir = await getModelDir();
    final whisper = Whisper(
      model: model,
      modelDir: dir,
    );
    
    final response = await whisper.transcribe(
      transcribeRequest: TranscribeRequest(
        audio: audioPath,
        isTranslate: isTranslate,
        language: language,
        isNoTimestamps: true,
        threads: 4, // Optimized thread count for Apple Silicon efficiency cores
      ),
    );
    
    return response.text;
  }
}
