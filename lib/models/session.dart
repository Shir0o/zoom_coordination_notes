import 'package:isar_community/isar.dart';

part 'session.g.dart';

@collection
class Session {
  Id id = Isar.autoIncrement;

  late String title;
  
  late DateTime createdAt;
  
  int durationSeconds = 0;
  
  String? audioPath; // Path to raw recorded PCM/WAV audio
  
  String rawTranscript = '';
  
  bool isProcessed = false; // Whether Whisper transcription is complete
  
  bool hasNotes = false; // Whether LLM notes have been generated
}
