import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/redmine_service.dart';
import '../../models/time_entry.dart';
import '../../state/multi_task_settings.dart';
import '../../state/providers.dart';
import '../theme.dart';
import 'entry_bits.dart';
import 'issue_picker.dart';
import 'running_start_editor.dart';

/// Running-timer hero bar (design §3.3): live red mono duration, issue chip +
/// activity, and a Stop button; an idle "Start" affordance otherwise. With
/// concurrent tracking enabled (multi_task_settings) several running timers
/// stack here, each with its own Stop, plus a "Start another task" affordance.
class TimerBar extends ConsumerWidget {
  const TimerBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final running =
        ref.watch(runningEntriesProvider).asData?.value ?? const <TimeEntry>[];
    final allowConcurrent =
        ref.watch(multiTaskSettingsProvider).allowConcurrent;
    final core = ref.read(coreServiceProvider);
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).extension<RedtickTokens>()!;

    final active = running.where((e) => e.isRunning).toList();

    final Widget child = active.isEmpty
        ? _Idle(core: core, allowConcurrent: allowConcurrent)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < active.length; i++) ...[
                if (i > 0) Divider(height: 22, thickness: 1, color: t.hairline),
                // Keyed so an open title editor stays with its timer.
                _Running(
                    key: ValueKey(active[i].guid),
                    core: core,
                    entry: active[i]),
              ],
              if (allowConcurrent) ...[
                const SizedBox(height: 10),
                _StartAnother(core: core),
              ],
            ],
          );

    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(bottom: BorderSide(color: t.hairline)),
      ),
      padding: const EdgeInsets.fromLTRB(22, 16, 22, 16),
      child: child,
    );
  }
}

class _Running extends StatelessWidget {
  const _Running({super.key, required this.core, required this.entry});
  final RedmineService core;
  final TimeEntry entry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activity = core.activityName(entry.activityId);
    return Row(
      children: [
        Container(
          width: 9,
          height: 9,
          margin: const EdgeInsets.only(right: 14),
          decoration: BoxDecoration(color: cs.primary, shape: BoxShape.circle),
        ),
        Expanded(
          child: _RunningTitle(core: core, entry: entry, activity: activity),
        ),
        const SizedBox(width: 16),
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => showRunningStartEditor(context, core, entry),
            child: Tooltip(
              message: 'Adjust start time',
              child: Text(entry.duration,
                  style: RedtickTheme.mono(
                      fontSize: 26,
                      fontWeight: FontWeight.w700,
                      color: cs.primary)),
            ),
          ),
        ),
        const SizedBox(width: 16),
        FilledButton.icon(
          onPressed: () => core.stopEntry(entry.guid),
          icon: const Icon(Icons.stop, size: 18),
          label: const Text('Stop'),
        ),
      ],
    );
  }
}

/// The running timer's description + issue row. Click the title to rename it
/// in place (design: "Running timer — edit description"): Enter or clicking
/// away saves, Esc cancels. Edit mode is ephemeral UI state; the save goes
/// through [RedmineService.updateRunningDescription].
class _RunningTitle extends StatefulWidget {
  const _RunningTitle(
      {required this.core, required this.entry, required this.activity});
  final RedmineService core;
  final TimeEntry entry;
  final String activity;

  @override
  State<_RunningTitle> createState() => _RunningTitleState();
}

class _RunningTitleState extends State<_RunningTitle> {
  final _ctl = TextEditingController();
  final _focus = FocusNode();
  bool _editing = false;
  bool _hover = false;

  @override
  void initState() {
    super.initState();
    // Clicking away saves (Esc clears _editing first, so it doesn't).
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _start() {
    _ctl.text = widget.entry.description;
    _ctl.selection =
        TextSelection(baseOffset: 0, extentOffset: _ctl.text.length);
    setState(() => _editing = true);
    _focus.requestFocus();
  }

  void _commit() {
    if (!_editing) return;
    setState(() => _editing = false);
    widget.core.updateRunningDescription(widget.entry.guid, _ctl.text.trim());
  }

  void _cancel() => setState(() => _editing = false);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).extension<RedtickTokens>()!;
    final titleStyle = Theme.of(context)
        .textTheme
        .titleMedium
        ?.copyWith(fontWeight: FontWeight.w700);
    final entry = widget.entry;

    final Widget title = _editing
        ? CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): _cancel,
            },
            child: SizedBox(
              height: 36,
              child: TextField(
                controller: _ctl,
                focusNode: _focus,
                style: titleStyle,
                onSubmitted: (_) => _commit(),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'Description',
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: BorderSide(color: cs.primary, width: 1.5),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: BorderSide(color: cs.primary, width: 1.5),
                  ),
                ),
              ),
            ),
          )
        : MouseRegion(
            cursor: SystemMouseCursors.text,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              onTap: _start,
              child: Tooltip(
                message: 'Edit description',
                child: Row(
                  children: [
                    Flexible(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: _hover ? t.accentSoft : Colors.transparent,
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Text(
                          entry.description.isNotEmpty
                              ? entry.description
                              : 'Running',
                          style: titleStyle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (_hover)
                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Icon(Icons.edit_outlined,
                            size: 15, color: cs.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
            ),
          );

    final Widget meta = _editing
        ? Row(
            children: [
              _Kbd('Enter'),
              Text(' save', style: _hintStyle(cs)),
              const SizedBox(width: 10),
              _Kbd('Esc'),
              Text(' cancel', style: _hintStyle(cs)),
            ],
          )
        : Row(
            children: [
              Flexible(child: IssueChip(entry: entry)),
              if (widget.activity.isNotEmpty)
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Text('Activity: ${widget.activity}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: cs.onSurfaceVariant, fontSize: 12)),
                  ),
                ),
            ],
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Pull the title's hover padding back so the text stays aligned.
        Transform.translate(offset: const Offset(-7, 0), child: title),
        const SizedBox(height: 6),
        meta,
      ],
    );
  }

  static TextStyle _hintStyle(ColorScheme cs) => TextStyle(
      color: cs.onSurfaceVariant, fontSize: 11.5, fontWeight: FontWeight.w600);
}

class _Kbd extends StatelessWidget {
  const _Kbd(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).extension<RedtickTokens>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: t.hairline),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label,
          style: RedtickTheme.mono(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant)),
    );
  }
}

class _Idle extends StatelessWidget {
  const _Idle({required this.core, required this.allowConcurrent});
  final RedmineService core;
  final bool allowConcurrent;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).extension<RedtickTokens>()!;
    return Row(
      children: [
        Container(
          width: 9,
          height: 9,
          margin: const EdgeInsets.only(right: 14),
          decoration: BoxDecoration(color: t.faint, shape: BoxShape.circle),
        ),
        Expanded(
          child: Text('Not running',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: cs.onSurfaceVariant, fontWeight: FontWeight.w600)),
        ),
        FilledButton.icon(
          onPressed: () async {
            final issue = await showIssuePicker(context);
            if (issue == null) return;
            core.startEntryForIssue(
              issueId: issue.id,
              projectId: issue.projectId,
              subject: issue.subject,
              projectName: issue.projectName,
              description: issue.subject,
              stopOthers: !allowConcurrent,
            );
          },
          icon: const Icon(Icons.play_arrow, size: 18),
          label: const Text('Start'),
        ),
      ],
    );
  }
}

/// "Start another task" — starts an additional concurrent timer without
/// stopping the running ones (shown only when concurrent tracking is enabled).
class _StartAnother extends StatelessWidget {
  const _StartAnother({required this.core});
  final RedmineService core;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: () async {
          final issue = await showIssuePicker(context);
          if (issue == null) return;
          core.startEntryForIssue(
            issueId: issue.id,
            projectId: issue.projectId,
            subject: issue.subject,
            projectName: issue.projectName,
            description: issue.subject,
            stopOthers: false,
          );
        },
        icon: const Icon(Icons.add, size: 18),
        label: const Text('Start another task'),
      ),
    );
  }
}
