import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'dart:io';
import 'dart:math';

class LlmService {
  static final LlmService _instance = LlmService._internal();
  factory LlmService() => _instance;
  LlmService._internal();

  String _ollamaEndpoint = "http://localhost:11434";
  String _selectedModel = "llama3";
  bool _recordOnly = false; // Toggle to defer transcription/LLM summarization

  String get ollamaEndpoint => _ollamaEndpoint;
  String get selectedModel => _selectedModel;
  bool get recordOnly => _recordOnly;

  set ollamaEndpoint(String val) {
    _ollamaEndpoint = val;
    _saveSettings();
  }

  set selectedModel(String val) {
    _selectedModel = val;
    _saveSettings();
  }

  set recordOnly(bool val) {
    _recordOnly = val;
    _saveSettings();
  }

  // Load settings from a local JSON file to avoid extra code generation
  Future<void> loadSettings() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/settings.json');
      if (file.existsSync()) {
        final json = jsonDecode(await file.readAsString());
        _ollamaEndpoint = json['ollamaEndpoint'] ?? "http://localhost:11434";
        _selectedModel = json['selectedModel'] ?? "llama3";
        _recordOnly = json['recordOnly'] ?? false;
      }
    } catch (e) {
      debugPrint("Error loading settings: $e");
    }
  }

  Future<void> _saveSettings() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/settings.json');
      final data = {
        'ollamaEndpoint': _ollamaEndpoint,
        'selectedModel': _selectedModel,
        'recordOnly': _recordOnly,
      };
      await file.writeAsString(jsonEncode(data));
    } catch (e) {
      debugPrint("Error saving settings: $e");
    }
  }

  // Get available models from local Ollama endpoint
  Future<List<String>> fetchAvailableModels() async {
    try {
      final response = await http.get(Uri.parse("$_ollamaEndpoint/api/tags"))
          .timeout(const Duration(seconds: 3));
      
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final List<dynamic> modelsList = data['models'] ?? [];
        return modelsList.map((m) => m['name'] as String).toList();
      }
    } catch (e) {
      debugPrint("Ollama models fetch failed: $e");
    }
    // Fallback default list
    return ["llama3", "mistral", "gemma", "phi3"];
  }

  // Check if Ollama is reachable
  Future<bool> isOllamaRunning() async {
    try {
      final response = await http.get(Uri.parse(_ollamaEndpoint))
          .timeout(const Duration(seconds: 2));
      return response.statusCode == 200 || response.statusCode == 404;
    } catch (_) {
      return false;
    }
  }

  // Summarize meeting transcript into structured notes
  Future<Map<String, dynamic>> summarizeTranscript(String transcript) async {
    if (transcript.trim().isEmpty) {
      return {
        'summary': 'No transcript was captured.',
        'actionItems': <String>[],
        'blockers': <String>[],
      };
    }

    final prompt = """
You are an expert meeting assistant. Analyze this transcript and extract key discussion points.
Generate:
1. A concise overall summary.
2. A list of actionable "Action Items" (tasks to do, and who is assigned if known).
3. A list of "Blockers" or unresolved issues.

Format your response in JSON matching this structure exactly (do not output any other text or markdown block wrappers, just the raw JSON string):
{
  "summary": "Bullet points summary...",
  "actionItems": ["Action item 1", "Action item 2"],
  "blockers": ["Blocker 1"]
}

Meeting Transcript:
$transcript
""";

    try {
      final response = await http.post(
        Uri.parse("$_ollamaEndpoint/api/generate"),
        headers: {"Content-Type": "application/semibold+json"},
        body: jsonEncode({
          "model": _selectedModel,
          "prompt": prompt,
          "stream": false,
          "format": "json" // Instructs Ollama to output valid JSON
        }),
      ).timeout(const Duration(minutes: 2));

      if (response.statusCode == 200) {
        final resJson = jsonDecode(response.body);
        final String textResponse = resJson['response'] ?? '{}';
        
        // Parse the JSON returned by the model
        final Map<String, dynamic> parsed = jsonDecode(textResponse);
        return {
          'summary': parsed['summary'] ?? 'Summary not available.',
          'actionItems': List<String>.from(parsed['actionItems'] ?? []),
          'blockers': List<String>.from(parsed['blockers'] ?? []),
        };
      } else {
        throw Exception("Ollama returned status ${response.statusCode}");
      }
    } catch (e) {
      debugPrint("LLM summarization failed: $e. Falling back to rule-based parser.");
      // Fallback: rule-based summary generation
      return {
        'summary': 'Inference failed ($e). Raw transcript: ${transcript.substring(0, min(100, transcript.length))}...',
        'actionItems': ['Review raw transcript. Summarization endpoint failed.'],
        'blockers': ['Ollama connection failure'],
      };
    }
  }
}
