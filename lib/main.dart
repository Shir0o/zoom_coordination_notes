import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:window_manager/window_manager.dart';
import 'package:whisper_flutter_new/whisper_flutter_new.dart';

import 'models/session.dart';
import 'models/notes.dart';
import 'services/db_service.dart';
import 'services/whisper_service.dart';
import 'services/audio_capture_service.dart';
import 'services/llm_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  
  // Initialize WindowManager for floating desktop window
  await windowManager.ensureInitialized();
  
  WindowOptions windowOptions = const WindowOptions(
    size: Size(380, 620),
    minimumSize: Size(320, 500),
    center: true,
    title: "Zoom Coordination Notes",
    titleBarStyle: TitleBarStyle.normal,
    backgroundColor: Colors.transparent,
  );
  
  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.show();
    await windowManager.focus();
  });

  // Initialize Services
  await DbService().init();
  await LlmService().loadSettings();

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Zoom Notes',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0F0F1A),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF6C63FF),
          secondary: Color(0xFF00D2FF),
          surface: Color(0xFF16162A),
          error: Color(0xFFFF5252),
        ),
        textTheme: GoogleFonts.outfitTextTheme(ThemeData.dark().textTheme),
      ),
      home: const MainDashboard(),
    );
  }
}

class MainDashboard extends StatefulWidget {
  const MainDashboard({super.key});

  @override
  State<MainDashboard> createState() => _MainDashboardState();
}

class _MainDashboardState extends State<MainDashboard> {
  int _activeTab = 0;
  bool _isAlwaysOnTop = false;

  @override
  void initState() {
    super.initState();
    _checkAlwaysOnTop();
  }

  Future<void> _checkAlwaysOnTop() async {
    final val = await windowManager.isAlwaysOnTop();
    setState(() {
      _isAlwaysOnTop = val;
    });
  }

  Future<void> _toggleAlwaysOnTop() async {
    final next = !_isAlwaysOnTop;
    await windowManager.setAlwaysOnTop(next);
    setState(() {
      _isAlwaysOnTop = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF16162A),
        elevation: 0,
        title: Text(
          'Zoom Notes',
          style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        actions: [
          IconButton(
            icon: Icon(
              _isAlwaysOnTop ? Icons.push_pin : Icons.push_pin_outlined,
              color: _isAlwaysOnTop ? const Color(0xFF00D2FF) : Colors.white60,
            ),
            tooltip: _isAlwaysOnTop ? 'Disable Float' : 'Float on Top',
            onPressed: _toggleAlwaysOnTop,
          ),
        ],
      ),
      body: IndexedStack(
        index: _activeTab,
        children: const [
          RecordTab(),
          HistoryTab(),
          SettingsTab(),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _activeTab,
        backgroundColor: const Color(0xFF16162A),
        selectedItemColor: const Color(0xFF6C63FF),
        unselectedItemColor: Colors.white54,
        showSelectedLabels: true,
        showUnselectedLabels: true,
        onTap: (index) {
          setState(() {
            _activeTab = index;
          });
        },
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.mic),
            label: 'Record',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.history),
            label: 'History',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------
// TAB 1: RECORDING CONTROLS & LIVE TRANSCRIPTION
// ----------------------------------------------------
class RecordTab extends StatefulWidget {
  const RecordTab({super.key});

  @override
  State<RecordTab> createState() => _RecordTabState();
}

class _RecordTabState extends State<RecordTab> {
  final AudioCaptureService _audioService = AudioCaptureService();
  final WhisperService _whisperService = WhisperService();
  final DbService _dbService = DbService();
  final LlmService _llmService = LlmService();

  final List<double> _liveLevels = [];
  StreamSubscription<double>? _levelSub;
  
  Session? _currentSession;
  String _liveText = '';
  
  // Real-time chunking variables
  Timer? _chunkTimer;
  bool _isTranscribingChunk = false;
  final List<double> _accumulatedSamples = [];
  WhisperModel _selectedWhisperModel = WhisperModel.base;

  @override
  void initState() {
    super.initState();
    _loadWhisperSettings();
  }

  Future<void> _loadWhisperSettings() async {
    final downloaded = await _whisperService.getDownloadedModels();
    if (downloaded.isNotEmpty) {
      setState(() {
        _selectedWhisperModel = downloaded.first;
      });
    } else {
      setState(() {
        _selectedWhisperModel = WhisperModel.tiny;
      });
    }
  }

  @override
  void dispose() {
    _levelSub?.cancel();
    _chunkTimer?.cancel();
    super.dispose();
  }

  Future<void> _startRecording() async {
    // 1. Verify selected model is downloaded
    final isDownloaded = await _whisperService.isModelDownloaded(_selectedWhisperModel);
    if (!isDownloaded && !_llmService.recordOnly) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Model ${_selectedWhisperModel.modelName} not downloaded! Go to settings to download it, or enable 'Record Only' mode."),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }

    try {
      // 2. Start audio engine
      await _audioService.startRecording();
      
      // Create session in database
      final session = Session()
        ..title = "Meeting ${DateTime.now().toLocal().toString().substring(0, 16)}"
        ..createdAt = DateTime.now()
        ..isProcessed = false
        ..hasNotes = false;
      
      final id = await _dbService.saveSession(session);
      session.id = id;

      setState(() {
        _currentSession = session;
        _liveText = '';
        _liveLevels.clear();
        _accumulatedSamples.clear();
      });

      // 3. Listen to RMS levels for live waveform
      _levelSub = _audioService.audioLevelStream.listen((level) {
        if (mounted) {
          setState(() {
            _liveLevels.add(level);
            if (_liveLevels.length > 40) {
              _liveLevels.removeAt(0);
            }
          });
        }
      });

      // 4. Start periodic chunking timer (every 8 seconds) if NOT recordOnly
      if (!_llmService.recordOnly) {
        _chunkTimer = Timer.periodic(const Duration(seconds: 8), (_) => _processRealtimeChunk());
      }

    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Error: $e")),
        );
      }
    }
  }

  Future<void> _stopRecording() async {
    await _audioService.stopRecording();
    _chunkTimer?.cancel();
    _levelSub?.cancel();

    if (_currentSession != null) {
      final finalMixed = _audioService.getMixedBuffer();
      _currentSession!.durationSeconds = (finalMixed.length / 16000).round();

      if (_llmService.recordOnly) {
        // Save raw audio path
        final wavPath = await _audioService.saveFullWavFile();
        _currentSession!.audioPath = wavPath;
        _currentSession!.rawTranscript = "[Audio Recorded - Awaiting Post-Processing]";
        _currentSession!.isProcessed = false;
        await _dbService.saveSession(_currentSession!);
        
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text("Recording complete. Saved to history for post-processing."),
              backgroundColor: Colors.green,
            ),
          );
        }
      } else {
        // Transcribe any remaining samples
        await _processRealtimeChunk();
        _currentSession!.rawTranscript = _liveText;
        _currentSession!.isProcessed = true;
        await _dbService.saveSession(_currentSession!);

        // Prompt LLM for notes
        _generateNotes(_currentSession!);
      }
    }

    setState(() {
      _currentSession = null;
    });
  }

  // Retrieve new samples, write to WAV, and run Whisper transcription
  Future<void> _processRealtimeChunk() async {
    if (_isTranscribingChunk || _currentSession == null) return;

    final newSamples = _audioService.getNewSamples();
    _accumulatedSamples.addAll(newSamples);

    // Only run if we have accumulated at least 2 seconds of audio (32,000 samples)
    if (_accumulatedSamples.length < 32000) return;

    setState(() {
      _isTranscribingChunk = true;
    });

    try {
      final path = await _audioService.saveSamplesToWavFile(_accumulatedSamples);
      _accumulatedSamples.clear();

      final text = await _whisperService.transcribe(
        model: _selectedWhisperModel,
        audioPath: path,
      );

      // Clean up temp file
      try {
        await File(path).delete();
      } catch (_) {}

      if (text.trim().isNotEmpty && mounted) {
        setState(() {
          _liveText += " $text";
        });
        
        // Update session text periodically in background
        _currentSession!.rawTranscript = _liveText;
        await _dbService.saveSession(_currentSession!);
      }
    } catch (e) {
      debugPrint("Real-time transcription chunk failed: $e");
    } finally {
      setState(() {
        _isTranscribingChunk = false;
      });
    }
  }

  // Call Ollama to generate meeting notes
  Future<void> _generateNotes(Session session) async {
    if (session.rawTranscript.isEmpty) return;

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Analyzing meeting transcript with local LLM..."), duration: Duration(seconds: 4)),
      );
    }

    final results = await _llmService.summarizeTranscript(session.rawTranscript);

    final notes = Notes()
      ..sessionId = session.id
      ..createdAt = DateTime.now()
      ..summary = results['summary']
      ..actionItems = results['actionItems']
      ..blockers = results['blockers'];

    await _dbService.saveNotes(notes);

    session.hasNotes = true;
    await _dbService.saveSession(session);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Meeting notes generated locally!"), backgroundColor: Colors.green),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final recording = _audioService.isRecording;
    
    return Container(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          // Waveform visualizer card
          Container(
            height: 120,
            width: double.infinity,
            decoration: BoxDecoration(
              color: const Color(0xFF16162A),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.white10),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.2),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                )
              ]
            ),
            child: recording
                ? CustomPaint(
                    painter: WaveformPainter(_liveLevels, const Color(0xFF00D2FF)),
                  )
                : Center(
                    child: Text(
                      'Ready to Record',
                      style: GoogleFonts.outfit(color: Colors.white30, fontSize: 16),
                    ),
                  ),
          ),
          const SizedBox(height: 24),
          
          // Big circular pulse record button
          GestureDetector(
            onTap: recording ? _stopRecording : _startRecording,
            child: Container(
              height: 100,
              width: 100,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: recording
                      ? [const Color(0xFFFF5252), const Color(0xFFFF7E7E)]
                      : [const Color(0xFF6C63FF), const Color(0xFF8E88FF)],
                ),
                boxShadow: [
                  BoxShadow(
                    color: (recording ? const Color(0xFFFF5252) : const Color(0xFF6C63FF)).withOpacity(0.4),
                    blurRadius: 20,
                    spreadRadius: 2,
                  )
                ]
              ),
              child: Icon(
                recording ? Icons.stop : Icons.mic,
                size: 40,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            recording ? 'Recording (Click to Stop)' : 'Start Session',
            style: GoogleFonts.outfit(fontSize: 14, color: Colors.white70),
          ),
          const SizedBox(height: 24),

          // Live Transcription Screen
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF121224),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Live Transcript',
                        style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 14, color: Colors.white60),
                      ),
                      if (_isTranscribingChunk)
                        const SizedBox(
                          height: 12,
                          width: 12,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00D2FF)),
                        ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 20),
                  Expanded(
                    child: SingleChildScrollView(
                      reverse: true,
                      child: Text(
                        _liveText.isEmpty
                            ? (recording
                                ? (_llmService.recordOnly
                                    ? "Recording active in background-saving mode. Processing will occur after stopping."
                                    : "Listening for speech...")
                                : "Start a session to capture system audio and microphone output.")
                            : _liveText,
                        style: GoogleFonts.outfit(fontSize: 15, height: 1.5, color: Colors.white70),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ----------------------------------------------------
// TAB 2: HISTORICAL SESSIONS & LLM NOTES
// ----------------------------------------------------
class HistoryTab extends StatefulWidget {
  const HistoryTab({super.key});

  @override
  State<HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends State<HistoryTab> {
  final DbService _dbService = DbService();
  final WhisperService _whisperService = WhisperService();
  final LlmService _llmService = LlmService();
  List<Session> _sessions = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _fetchSessions();
  }

  Future<void> _fetchSessions() async {
    setState(() => _isLoading = true);
    final list = await _dbService.getAllSessions();
    setState(() {
      _sessions = list;
      _isLoading = false;
    });
  }

  Future<void> _deleteSession(int id) async {
    await _dbService.deleteSession(id);
    _fetchSessions();
  }

  // Post-process a record-only session (Transcribe + Summarize)
  Future<void> _postProcessSession(Session session) async {
    if (session.audioPath == null) return;
    final file = File(session.audioPath!);
    if (!file.existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Audio file not found on disk!"), backgroundColor: Colors.redAccent),
      );
      return;
    }

    setState(() => _isLoading = true);

    try {
      // Find downloaded models
      final downloaded = await _whisperService.getDownloadedModels();
      if (downloaded.isEmpty) {
        throw Exception("No Whisper models downloaded! Please go to settings and download a model first.");
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Transcribing session with ${downloaded.first.modelName}..."), duration: const Duration(seconds: 5)),
      );

      // Transcribe
      final text = await _whisperService.transcribe(
        model: downloaded.first,
        audioPath: session.audioPath!,
      );

      session.rawTranscript = text;
      session.isProcessed = true;
      await _dbService.saveSession(session);

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Analyzing transcript with local LLM..."), duration: Duration(seconds: 4)),
      );

      // Summarize
      final results = await _llmService.summarizeTranscript(text);
      final notes = Notes()
        ..sessionId = session.id
        ..createdAt = DateTime.now()
        ..summary = results['summary']
        ..actionItems = results['actionItems']
        ..blockers = results['blockers'];

      await _dbService.saveNotes(notes);

      session.hasNotes = true;
      await _dbService.saveSession(session);

      // Delete audio file to save disk space
      try {
        await file.delete();
        session.audioPath = null;
        await _dbService.saveSession(session);
      } catch (_) {}

    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Post-processing error: $e"), backgroundColor: Colors.redAccent),
      );
    } finally {
      _fetchSessions();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator(color: Color(0xFF6C63FF)));
    }

    if (_sessions.isEmpty) {
      return Center(
        child: Text(
          'No sessions recorded yet.',
          style: GoogleFonts.outfit(color: Colors.white30),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _sessions.length,
      itemBuilder: (context, index) {
        final session = _sessions[index];
        final durMin = (session.durationSeconds / 60).floor();
        final durSec = session.durationSeconds % 60;
        
        return Card(
          color: const Color(0xFF16162A),
          margin: const EdgeInsets.only(bottom: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: const BorderSide(color: Colors.white10),
          ),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            title: Text(
              session.title,
              style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4.0),
              child: Text(
                'Duration: ${durMin}m ${durSec}s  •  ${session.createdAt.toString().substring(0, 16)}',
                style: GoogleFonts.outfit(color: Colors.white54, fontSize: 12),
              ),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!session.isProcessed && session.audioPath != null)
                  IconButton(
                    icon: const Icon(Icons.sync, color: Color(0xFF00D2FF)),
                    tooltip: 'Post-Process Audio',
                    onPressed: () => _postProcessSession(session),
                  ),
                IconButton(
                  icon: const Icon(Icons.arrow_forward_ios, size: 16, color: Colors.white30),
                  onPressed: () => _showSessionDetails(session),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showSessionDetails(Session session) async {
    final notes = await _dbService.getNotesForSession(session.id);
    
    if (mounted) {
      showDialog(
        context: context,
        builder: (context) {
          return Dialog.fullscreen(
            child: Scaffold(
              appBar: AppBar(
                backgroundColor: const Color(0xFF16162A),
                title: Text(session.title, style: GoogleFonts.outfit(fontWeight: FontWeight.bold)),
                actions: [
                  IconButton(
                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                    onPressed: () {
                      _deleteSession(session.id);
                      Navigator.pop(context);
                    },
                  )
                ],
              ),
              body: Padding(
                padding: const EdgeInsets.all(20),
                child: ListView(
                  children: [
                    if (!session.isProcessed)
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.amber.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.amber.withOpacity(0.3)),
                        ),
                        child: Text(
                          "This session is a raw recording and has not been transcribed yet. Click the sync icon in the history list to transcribe and process.",
                          style: GoogleFonts.outfit(color: Colors.amberAccent, fontSize: 14),
                        ),
                      ),
                    
                    if (notes != null) ...[
                      Text('Summary', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 18, color: const Color(0xFF00D2FF))),
                      const SizedBox(height: 8),
                      Text(notes.summary, style: GoogleFonts.outfit(fontSize: 15, height: 1.5, color: Colors.white70)),
                      const SizedBox(height: 24),
                      
                      Text('Action Items', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 18, color: const Color(0xFF6C63FF))),
                      const SizedBox(height: 8),
                      if (notes.actionItems.isEmpty)
                        Text('None', style: GoogleFonts.outfit(color: Colors.white30))
                      else
                        ...notes.actionItems.map((item) => CheckboxListTile(
                          value: false,
                          onChanged: (_) {},
                          title: Text(item, style: GoogleFonts.outfit(fontSize: 14)),
                          controlAffinity: ListTileControlAffinity.leading,
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                        )),
                      const SizedBox(height: 24),
                      
                      Text('Blockers', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 18, color: Colors.redAccent)),
                      const SizedBox(height: 8),
                      if (notes.blockers.isEmpty)
                        Text('None', style: GoogleFonts.outfit(color: Colors.white30))
                      else
                        ...notes.blockers.map((item) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4.0),
                          child: Row(
                            children: [
                              const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 18),
                              const SizedBox(width: 8),
                              Expanded(child: Text(item, style: GoogleFonts.outfit(fontSize: 14, color: Colors.white70))),
                            ],
                          ),
                        )),
                    ],
                    
                    const Divider(height: 40, color: Colors.white12),
                    Text('Raw Transcript', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 16, color: Colors.white30)),
                    const SizedBox(height: 8),
                    Text(session.rawTranscript, style: GoogleFonts.outfit(fontSize: 13, color: Colors.white54, height: 1.4)),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }
  }
}

// ----------------------------------------------------
// TAB 3: OLLAMA CONFIGURATION & MODEL MANAGER
// ----------------------------------------------------
class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  final WhisperService _whisperService = WhisperService();
  final LlmService _llmService = LlmService();

  final TextEditingController _endpointController = TextEditingController();
  List<String> _ollamaModels = [];
  bool _ollamaRunning = false;
  bool _isCheckingOllama = false;

  // Whisper model download states
  final Map<WhisperModel, double> _downloadProgress = {};
  final Map<WhisperModel, bool> _isDownloading = {};
  final Map<WhisperModel, bool> _isDownloaded = {};

  @override
  void initState() {
    super.initState();
    _endpointController.text = _llmService.ollamaEndpoint;
    _checkOllama();
    _refreshModelList();
  }

  Future<void> _checkOllama() async {
    setState(() => _isCheckingOllama = true);
    final running = await _llmService.isOllamaRunning();
    List<String> models = [];
    if (running) {
      models = await _llmService.fetchAvailableModels();
    }
    setState(() {
      _ollamaRunning = running;
      _ollamaModels = models;
      _isCheckingOllama = false;
    });
  }

  Future<void> _refreshModelList() async {
    for (var model in WhisperModel.values) {
      if (model == WhisperModel.none) continue;
      final down = await _whisperService.isModelDownloaded(model);
      setState(() {
        _isDownloaded[model] = down;
      });
    }
  }

  Future<void> _downloadModel(WhisperModel model) async {
    setState(() {
      _isDownloading[model] = true;
      _downloadProgress[model] = 0.0;
    });

    try {
      await for (final progress in _whisperService.downloadModelWithProgress(model)) {
        setState(() {
          _downloadProgress[model] = progress;
        });
      }
      setState(() {
        _isDownloaded[model] = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Downloaded ${model.modelName} successfully!"), backgroundColor: Colors.green),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Download failed: $e"), backgroundColor: Colors.redAccent),
      );
    } finally {
      setState(() {
        _isDownloading[model] = false;
      });
    }
  }

  Future<void> _deleteModel(WhisperModel model) async {
    await _whisperService.deleteModel(model);
    _refreshModelList();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      child: ListView(
        children: [
          Text('Local Summarization Settings', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 16, color: const Color(0xFF6C63FF))),
          const SizedBox(height: 12),
          
          // Ollama Endpoint
          TextField(
            controller: _endpointController,
            decoration: const InputDecoration(
              labelText: 'Ollama Endpoint',
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            ),
            onChanged: (val) {
              _llmService.ollamaEndpoint = val;
            },
          ),
          const SizedBox(height: 12),
          
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(
                    _ollamaRunning ? Icons.check_circle : Icons.error_outline,
                    color: _ollamaRunning ? Colors.green : Colors.amberAccent,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _ollamaRunning ? 'Ollama running' : 'Ollama disconnected',
                    style: GoogleFonts.outfit(fontSize: 14, color: Colors.white70),
                  ),
                ],
              ),
              ElevatedButton(
                onPressed: _isCheckingOllama ? null : _checkOllama,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF16162A),
                  side: const BorderSide(color: Colors.white24),
                ),
                child: _isCheckingOllama
                    ? const SizedBox(height: 14, width: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Check Connection', style: TextStyle(color: Colors.white70)),
              )
            ],
          ),
          const SizedBox(height: 16),

          // Ollama model selection dropdown
          DropdownButtonFormField<String>(
            value: _ollamaModels.contains(_llmService.selectedModel)
                ? _llmService.selectedModel
                : (_ollamaModels.isNotEmpty ? _ollamaModels.first : null),
            decoration: const InputDecoration(
              labelText: 'Selected LLM Model',
              border: OutlineInputBorder(),
            ),
            items: _ollamaModels.map((model) => DropdownMenuItem(
              value: model,
              child: Text(model),
            )).toList(),
            onChanged: (val) {
              if (val != null) {
                setState(() {
                  _llmService.selectedModel = val;
                });
              }
            },
          ),
          const SizedBox(height: 24),

          // Defer summarization toggle
          SwitchListTile(
            title: Text('Record Only (Defer transcription)', style: GoogleFonts.outfit(fontSize: 15)),
            subtitle: const Text('Lowers CPU/GPU usage. Transcription and notes will be generated later in history.'),
            value: _llmService.recordOnly,
            contentPadding: EdgeInsets.zero,
            onChanged: (val) {
              setState(() {
                _llmService.recordOnly = val;
              });
            },
          ),

          const Divider(height: 40, color: Colors.white12),
          Text('Whisper Models Manager', style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 16, color: const Color(0xFF00D2FF))),
          const SizedBox(height: 12),

          ...WhisperModel.values.where((m) => m != WhisperModel.none).map((model) {
            final downloaded = _isDownloaded[model] ?? false;
            final downloading = _isDownloading[model] ?? false;
            final progress = _downloadProgress[model] ?? 0.0;
            
            return Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF16162A),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          model.modelName.toUpperCase(),
                          style: GoogleFonts.outfit(fontWeight: FontWeight.bold, fontSize: 14),
                        ),
                        if (downloading) ...[
                          const SizedBox(height: 8),
                          LinearProgressIndicator(value: progress, color: const Color(0xFF00D2FF)),
                          const SizedBox(height: 4),
                          Text('${(progress * 100).round()}% downloaded', style: const TextStyle(fontSize: 10, color: Colors.white54)),
                        ]
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  if (downloaded)
                    IconButton(
                      icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                      onPressed: () => _deleteModel(model),
                      tooltip: 'Delete Model',
                    )
                  else if (!downloading)
                    ElevatedButton(
                      onPressed: () => _downloadModel(model),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF6C63FF),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                      ),
                      child: const Text('Download'),
                    )
                  else
                    const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00D2FF)),
                    )
                ],
              ),
            );
          }),
        ],
      ),
    );
  }
}

// ----------------------------------------------------
// CUSTOM PAINTER FOR REAL-TIME SYMMETRIC WAVEFORM
// ----------------------------------------------------
class WaveformPainter extends CustomPainter {
  final List<double> levels;
  final Color color;

  WaveformPainter(this.levels, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round;

    final double width = size.width;
    final double height = size.height;
    final int count = levels.length;
    
    if (count == 0) return;
    
    final double spacing = width / count;
    
    for (int i = 0; i < count; i++) {
      final double x = i * spacing;
      // Convert level (typically 0 to 0.5) to a height
      final double levelHeight = levels[i] * height * 2.0; 
      final double clampedHeight = levelHeight.clamp(6.0, height - 12.0);
      
      final double startY = (height - clampedHeight) / 2;
      final double endY = (height + clampedHeight) / 2;
      
      canvas.drawLine(Offset(x, startY), Offset(x, endY), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => true;
}
