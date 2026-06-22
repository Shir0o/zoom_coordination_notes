// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_coordination_notes/main.dart';

void main() {
  testWidgets('App smoke test', (WidgetTester tester) async {
    // Verify widget builds without error
    await tester.pumpWidget(const MyApp());
    expect(find.byType(MainDashboard), findsOneWidget);
  });
}
