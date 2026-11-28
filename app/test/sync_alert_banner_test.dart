import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:redtick/src/data/redmine_service.dart';
import 'package:redtick/src/state/providers.dart';
import 'package:redtick/src/ui/theme.dart';
import 'package:redtick/src/ui/widgets/sync_alert_banner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  test('syncAlertMessage: nothing when healthy, names each problem', () {
    expect(syncAlertMessage(const SyncHealth()), isNull);
    expect(syncAlertMessage(const SyncHealth(pendingWrites: 1)),
        contains('1 change not saved to Redmine yet'));
    final both = syncAlertMessage(SyncHealth(
        stale: true,
        staleSince: DateTime(2026, 11, 23, 8, 46),
        pendingWrites: 2))!;
    expect(both, contains('Not syncing with Redmine since 23.11. 08:46'));
    expect(both, contains('2 changes not saved'));
  });

  Future<void> pump(WidgetTester tester, SyncHealth health) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          syncHealthProvider.overrideWith((ref) => Stream.value(health)),
        ],
        child: MaterialApp(
          theme: RedtickTheme.light(),
          home: const Scaffold(body: SyncAlertBanner()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('banner is hidden while sync is healthy', (tester) async {
    await pump(tester, const SyncHealth());
    expect(find.byIcon(Icons.sync_problem), findsNothing);
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('banner shows the problem and a Retry when sync is stale',
      (tester) async {
    await pump(tester,
        SyncHealth(stale: true, staleSince: DateTime(2026, 11, 23, 8, 46)));
    expect(find.textContaining('Not syncing with Redmine'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });
}
