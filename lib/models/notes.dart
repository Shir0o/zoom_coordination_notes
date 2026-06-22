import 'package:isar_community/isar.dart';

part 'notes.g.dart';

@collection
class Notes {
  Id id = Isar.autoIncrement;

  late int sessionId; // Links to Session.id
  
  late DateTime createdAt;
  
  late String summary;
  
  List<String> actionItems = [];
  
  List<String> blockers = [];
}
