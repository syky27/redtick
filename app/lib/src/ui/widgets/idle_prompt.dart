import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/time_entry.dart';
import '../../platform/idle.dart';
import '../../platform/idle_log.dart';
import '../../platform/window.dart';
import '../../state/idle_settings.dart';
import '../../state/providers.dart';
import '../theme.dart';
import 'entry_bits.dart';
import 'issue_picker.dart';

enum IdleChoice { keep, discardStop, discardContinue, addAsNew }

/// Test-only fast trigger. When `> 0`, overrides the configured idle threshold
/// (minutes × 60) so the prompt can be reproduced in seconds during a
/// `flutter run`/release diagnosis (`--dart-define=REDTICK_IDLE_THRESHOLD_SEC=15`).
/// Default `0` = no override, so the shipped 5-minute default is unchanged.
const int _idleThresholdOverrideSec =
    int.fromEnvironment('REDTICK_IDLE_THRESHOLD_SEC', defaultValue: 0);

/// While the idle prompt sits unanswered, re-raise the window (and re-notify)
/// this often. The idle event often coincides with the lid closing / the machine
/// sleeping, so the one-time raise at fire time is easily missed on return; the
/// repeat ensures the user eventually notices the interrupted timer.
const Duration _idleRenagInterval = Duration(minutes: 10);

/// Test-only fast trigger for the re-alert cadence, mirroring
/// [_idleThresholdOverrideSec]. `> 0` shrinks the 10-minute re-raise to N seconds
/// for a `flutter run` diagnosis; default 0 keeps the shipped 10 min.
const int _idleRenagOverrideSec =
    int.fromEnvironment('REDTICK_IDLE_RENAG_SEC', defaultValue: 0);

/// Outcome of evaluating one idle sample against the arming latch.
enum IdleArmingDecision { active, belowThreshold, latched, fire }

/// The "should the idle prompt fire?" latch, extracted from [IdleWatcher] so the
/// fire/re-arm lifecycle — which had a re-arm bug — is unit-testable without a
/// widget, the platform channel, or a running timer. Pure logic in the spirit of
/// `shouldRemind` (reminder_settings.dart).
class IdleArming {
  bool _armed = true;
  bool get armed => _armed;

  /// Evaluate one idle sample, updating the armed latch. Mirrors the original
  /// inline branches: active re-arm below half threshold, hold below threshold,
  /// hold while latched, else fire once.
  IdleArmingDecision evaluate(
      {required double idleSec, required int thresholdSec}) {
    if (idleSec < thresholdSec / 2) {
      _armed = true; // user is active again → re-arm
      return IdleArmingDecision.active;
    }
    if (idleSec < thresholdSec) return IdleArmingDecision.belowThreshold;
    if (!_armed) return IdleArmingDecision.latched;
    _armed = false; // consume the latch: fire once per idle episode
    return IdleArmingDecision.fire;
  }

  /// Re-arm. Call when detection is off / no timer runs, and — critically — when
  /// the prompt is dismissed: closing the modal proves the user is back at the
  /// keyboard (it only closes on a tap, which resets the OS idle clock). Without
  /// this, re-arming relied on a poll sampling idle<threshold/2 — a window
  /// narrower than the 20s poll, so the prompt could stop reappearing.
  void rearm() => _armed = true;
}

/// Wraps the app shell and, while a timer runs, polls desktop idle time. When
/// the user has been idle past the threshold it shows the idle prompt once
/// (re-arming when they become active again). Design §3.9.
class IdleWatcher extends ConsumerStatefulWidget {
  const IdleWatcher({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<IdleWatcher> createState() => _IdleWatcherState();
}

class _IdleWatcherState extends ConsumerState<IdleWatcher> {
  Timer? _timer;

  /// Repeats [AppWindow.foreground] + a notification every [_idleRenagInterval]
  /// while the prompt is open. Non-null only between fire and dismissal.
  Timer? _renagTimer;
  final IdleArming _arming = IdleArming();
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    if (IdleDetector.supported) {
      // Request OS notification permission up front so the re-alert can surface
      // as a system notification (idempotent; the reminder watcher also inits,
      // but don't depend on sibling widget ordering).
      ref.read(notificationPresenterProvider).init();
      _timer = Timer.periodic(const Duration(seconds: 20), (_) => _check());
      idleLog('watcher.init supported=true pollEvery=20s '
          'thresholdOverrideSec=$_idleThresholdOverrideSec');
    } else {
      idleLog('watcher.init NOT supported -> timer not started');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    if (_renagTimer != null) {
      // Torn down (e.g. logout) with the prompt still open: unpin so we don't
      // leave the window stuck above everything.
      _renagTimer!.cancel();
      unawaited(AppWindow.setAlwaysOnTop(false));
    }
    super.dispose();
  }

  /// Fired on the [_renagTimer] cadence while the prompt is open: re-raise the
  /// window and re-notify so a user returning to the machine (e.g. after the lid
  /// was closed at idle time) reliably notices the pending prompt.
  void _renag() {
    if (!mounted) return;
    idleLog('renag: idle prompt still open -> re-foreground + notify');
    // Re-assert the pin (defensive: a WM could have dropped it) and try again to
    // grab focus / flash the taskbar, plus a fresh notification.
    unawaited(AppWindow.setAlwaysOnTop(true));
    unawaited(AppWindow.foreground());
    unawaited(ref.read(notificationPresenterProvider).show(
        'Redtick', "You've been idle — decide about your running timer."));
  }

  Future<void> _check() async {
    if (_showing || !mounted) {
      idleLog('check skip: showing=$_showing mounted=$mounted');
      return;
    }
    final settings = ref.read(idleSettingsProvider);
    if (!settings.enabled) {
      _arming.rearm(); // detection off → nothing to do (re-arm for when re-enabled)
      idleLog('check stop: detection disabled (re-armed)');
      return;
    }
    final thresholdSec = _idleThresholdOverrideSec > 0
        ? _idleThresholdOverrideSec
        : settings.minutes * 60;
    // Read the synchronous snapshot, NOT timerStateProvider: that StreamProvider
    // is never watched, so a cold ref.read returns AsyncLoading (null) even while
    // a timer runs — the original reason the prompt never fired.
    final running = ref.read(coreServiceProvider).currentTimer;
    if (running == null || !running.isRunning) {
      _arming.rearm();
      idleLog('check stop: timer not running '
          '(running=${running == null ? "null" : running.isRunning})');
      return;
    }
    final idle = await IdleDetector.seconds();
    idleLog('check idle=${idle}s threshold=${thresholdSec}s armed=${_arming.armed}');
    final decision = _arming.evaluate(idleSec: idle, thresholdSec: thresholdSec);
    if (decision == IdleArmingDecision.active) {
      idleLog('check re-arm: idle ${idle}s < half ${thresholdSec / 2}s');
      return;
    }
    if (decision != IdleArmingDecision.fire || !mounted) {
      idleLog('check stop: belowThreshold=${idle < thresholdSec} '
          'armed=${_arming.armed} mounted=$mounted');
      return;
    }

    _showing = true;
    final idleStart = DateTime.now().subtract(Duration(seconds: idle.round()));
    idleLog('check FIRE: showing prompt, idle=${idle.round()}s '
        'idleStart=$idleStart');
    // Bring our window to the front so the user notices the prompt on return.
    // Fire-and-forget: foreground() swallows its own errors, and the prompt is
    // modal so it shows regardless of whether the raise succeeds.
    unawaited(AppWindow.foreground());
    // Pin above other apps while the prompt is unanswered: foreground() alone is
    // unreliable on macOS 14+ (cooperative activate() won't pull us over the
    // frontmost app), so the prompt could stay hidden behind another window.
    // Released in the finally below (and in dispose).
    unawaited(AppWindow.setAlwaysOnTop(true));
    // Keep re-raising + re-notifying every interval until the prompt is answered:
    // the initial raise above lands at fire time, which the user may miss if the
    // machine was asleep. Timer.periodic first fires after one full interval, so
    // no double raise at t=0. Cancelled in the finally below (and in dispose).
    final renagEvery = _idleRenagOverrideSec > 0
        ? Duration(seconds: _idleRenagOverrideSec)
        : _idleRenagInterval;
    _renagTimer = Timer.periodic(renagEvery, (_) => _renag());
    // try/finally guarantees _showing resets even if the dialog, issue picker,
    // or a core call throws — otherwise _showing stuck true permanently killed
    // detection.
    try {
      // Every timer already running when the idle began: the chosen action
      // applies to exactly these (not to ones started/adopted later).
      final idleStartSec = idleStart.millisecondsSinceEpoch ~/ 1000;
      final shown = ref
          .read(coreServiceProvider)
          .currentRunningEntries
          .where((e) => e.isRunning && e.started < idleStartSec)
          .toList();
      if (shown.isEmpty) shown.add(running);
      final guids = {for (final e in shown) e.guid};
      final choice =
          await _showIdlePrompt(context, shown, idleStart, idle.round() ~/ 60);
      idleLog('check prompt closed: choice=$choice');
      if (mounted && choice != null) {
        final core = ref.read(coreServiceProvider);
        switch (choice) {
          case IdleChoice.keep:
            break;
          case IdleChoice.discardStop:
            core.stopRunningAt(idleStart, guids: guids);
          case IdleChoice.discardContinue:
            core.discardIdleAndContinue(idleStart, guids: guids);
          case IdleChoice.addAsNew:
            final issue = await showIssuePicker(context);
            if (issue != null) {
              core.logIdleAsNewEntry(
                idleStart,
                issueId: issue.id,
                projectId: issue.projectId,
                subject: issue.subject,
                projectName: issue.projectName,
                guids: guids,
              );
            }
        }
      }
    } catch (e, st) {
      idleLog('check prompt error: $e\n$st');
    } finally {
      // Prompt answered (or threw): stop the re-raise/notify nag and drop the
      // window back to normal stacking (unpin) immediately.
      _renagTimer?.cancel();
      _renagTimer = null;
      unawaited(AppWindow.setAlwaysOnTop(false));
      _showing = false;
      // Dismissal == the user is back (the modal only closes on a tap, which
      // resets the OS idle clock). Re-arm so the next idle episode prompts again,
      // instead of waiting for a poll to catch idle<threshold/2 — a window the
      // 20s poll routinely misses, which left the prompt stuck after dismissal.
      _arming.rearm();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

Future<IdleChoice?> _showIdlePrompt(
  BuildContext context,
  List<TimeEntry> running,
  DateTime idleStart,
  int idleMinutes,
) {
  final n = running.length;
  String hhmm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  return showDialog<IdleChoice>(
    context: context,
    barrierDismissible: false,
    // Read theme values live from the builder context (not captured before
    // showDialog): the default themeMode is system, so a macOS Light↔Dark switch
    // can flip the app theme while this modal is open, and a captured color would
    // freeze — leaving text dark-on-dark. Reading via ctx re-themes on the flip.
    builder: (ctx) => Dialog(
      backgroundColor: Theme.of(ctx).colorScheme.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text("You've been idle",
                  style: Theme.of(ctx)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text('Idle since ${hhmm(idleStart)} · $idleMinutes minutes',
                  style: TextStyle(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      fontSize: 13)),
              const SizedBox(height: 14),
              // Scrolls when many timers run, keeping the actions on screen.
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final entry in running)
                        Container(
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Theme.of(ctx).extension<RedtickTokens>()!.accentSoft,
                            borderRadius: BorderRadius.circular(10),
                            border: Border(
                                left: BorderSide(
                                    color: Theme.of(ctx).colorScheme.primary, width: 3)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                entry.description.isNotEmpty
                                    ? entry.description
                                    : 'Running',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 4),
                              IssueChip(entry: entry),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              _Action(
                icon: Icons.check_circle_outline,
                title: 'Keep idle time',
                subtitle: n > 1
                    ? 'The idle minutes count toward all $n timers.'
                    : 'The idle minutes count toward this entry.',
                primary: true,
                onTap: () => Navigator.of(ctx).pop(IdleChoice.keep),
              ),
              _Action(
                icon: Icons.content_cut,
                title: 'Discard idle & stop',
                subtitle: n > 1
                    ? 'Trim all $n timers back to ${hhmm(idleStart)} and stop them.'
                    : 'Trim back to ${hhmm(idleStart)} and stop.',
                onTap: () => Navigator.of(ctx).pop(IdleChoice.discardStop),
              ),
              _Action(
                icon: Icons.play_circle_outline,
                title: 'Discard idle & continue',
                subtitle: n > 1
                    ? 'Trim all $n timers to ${hhmm(idleStart)}, then restart them now.'
                    : 'Trim to ${hhmm(idleStart)}, then start fresh now.',
                onTap: () => Navigator.of(ctx).pop(IdleChoice.discardContinue),
              ),
              _Action(
                icon: Icons.note_add_outlined,
                title: 'Add idle as a new entry',
                subtitle: n > 1
                    ? 'Stop all $n timers at ${hhmm(idleStart)}; log the idle on an issue you pick.'
                    : 'Log the idle on another Redmine issue you pick.',
                onTap: () => Navigator.of(ctx).pop(IdleChoice.addAsNew),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _Action extends StatelessWidget {
  const _Action({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.primary = false,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).extension<RedtickTokens>()!;
    final color = primary ? cs.primary : cs.onSurface;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: primary ? t.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              children: [
                Icon(icon, size: 20, color: color),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                              color: color)),
                      Text(subtitle,
                          style: TextStyle(
                              color: cs.onSurfaceVariant, fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
