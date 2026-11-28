import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redtick/src/data/redmine_service.dart';
import 'package:redtick/src/models/time_entry.dart';
import 'package:redtick/src/state/providers.dart';
import 'package:redtick/src/ui/screens/time_entry_editor_screen.dart';
import 'package:redtick/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A completed 09:00–10:30 entry as the list hands it to the editor.
TimeEntry _entry() {
  final start = DateTime(2026, 6, 25, 9);
  return TimeEntry(
    id: 1400,
    guid: 'g',
    description: 'work',
    durationInSeconds: 5400,
    duration: '1:30:00',
    projectLabel: 'SUMA',
    taskLabel: '#23409: Demo issue',
    clientLabel: '',
    color: '#ff0000',
    tags: '',
    billable: false,
    started: start.millisecondsSinceEpoch ~/ 1000,
    ended: start.millisecondsSinceEpoch ~/ 1000 + 5400,
    startTimeString: '09:00',
    endTimeString: '10:30',
    isHeader: false,
    dateHeader: '',
    dateDuration: '',
    unsynced: false,
    error: '',
    activityId: 6,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(WidgetTester tester) async {
    late RedmineService svc;
    await tester.runAsync(() async {
      // No login: the editor only calls the service on Save.
      svc = await RedmineService.create(
          httpClient: MockClient((_) async => http.Response('{}', 200)));
    });
    addTearDown(svc.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [coreServiceProvider.overrideWithValue(svc)],
      child: MaterialApp(
        theme: RedtickTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showEntryEditor(context, _entry()),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  String textOf(WidgetTester tester, Finder f) =>
      tester.widget<TextField>(f).controller!.text;
  final duration = find.byKey(const Key('editor-duration'));
  Finder field(String text) => find.widgetWithText(TextField, text);

  testWidgets('duration is editable and prefilled from start/end',
      (tester) async {
    await open(tester);
    expect(textOf(tester, duration), '1:30');
    expect(field('09:00'), findsOneWidget);
    expect(field('10:30'), findsOneWidget);
  });

  testWidgets('typing a duration moves End and keeps Start', (tester) async {
    await open(tester);
    await tester.enterText(duration, '2:15');
    await tester.pump();
    expect(field('09:00'), findsOneWidget); // start untouched
    expect(field('11:15'), findsOneWidget); // end = start + 2:15
    expect(field('10:30'), findsNothing);

    await tester.enterText(duration, '0.5'); // decimal hours work too
    await tester.pump();
    expect(field('09:30'), findsOneWidget);
  });

  testWidgets('a duration past midnight wraps End to the next day',
      (tester) async {
    await open(tester);
    await tester.enterText(duration, '16:30');
    await tester.pump();
    expect(field('01:30'), findsOneWidget);
    expect(textOf(tester, duration), '16:30');
  });

  testWidgets('typing Start or End updates the duration', (tester) async {
    await open(tester);
    await tester.enterText(field('10:30'), '12:00');
    await tester.pump();
    expect(textOf(tester, duration), '3:00');

    await tester.enterText(field('09:00'), '11:15');
    await tester.pump();
    expect(textOf(tester, duration), '0:45');
  });

  testWidgets('an unusable duration leaves End alone and blocks Save',
      (tester) async {
    await open(tester);
    await tester.enterText(duration, 'abc');
    await tester.pump();
    expect(field('10:30'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(find.textContaining('Enter a duration up to 24h'), findsOneWidget);
    expect(find.text('Edit time entry'), findsOneWidget); // still open
  });
}
