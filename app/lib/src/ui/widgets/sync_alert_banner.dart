import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/redmine_service.dart';
import '../../state/providers.dart';

/// What to tell the user about [h] (null when everything is fine). Shared by
/// the banner and the OS notification.
String? syncAlertMessage(SyncHealth h) {
  if (h.ok) return null;
  final n = h.pendingWrites;
  final pending = n == 0
      ? null
      : '$n change${n == 1 ? '' : 's'} not saved to Redmine yet';
  if (!h.stale) return '$pending — will retry when Redmine is reachable.';
  final t = h.staleSince;
  String two(int v) => v.toString().padLeft(2, '0');
  final since = t == null
      ? ''
      : ' since ${t.day}.${t.month}. ${two(t.hour)}:${two(t.minute)}';
  return 'Not syncing with Redmine$since'
      '${pending == null ? '' : ' · $pending'}.';
}

/// A persistent top-of-shell alert shown while syncing is broken: pulls have
/// been failing and/or writes are still only on this device. Stays until the
/// problem clears. Mirrors the chrome of [ReminderBanner].
class SyncAlertBanner extends ConsumerWidget {
  const SyncAlertBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final health = ref.watch(syncHealthProvider).asData?.value;
    final message = health == null ? null : syncAlertMessage(health);
    if (message == null) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.errorContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          child: Row(
            children: [
              Icon(Icons.sync_problem, size: 18, color: cs.onErrorContainer),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: cs.onErrorContainer,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => ref.read(coreServiceProvider).refresh(),
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
