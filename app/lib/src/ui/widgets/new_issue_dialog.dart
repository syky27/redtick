import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/redmine_api_client.dart' show RedmineException;
import '../../data/redmine_service.dart';
import '../../state/providers.dart';
import 'entry_bits.dart';

/// New Redmine issue form (design: "New Redmine issue — create & start
/// tracking"). Returns the created issue — the caller starts the timer on it
/// exactly as for a picked issue — or null when cancelled.
Future<IssueResult?> showNewIssueDialog(BuildContext context,
        {String subject = ''}) =>
    showDialog<IssueResult>(
      context: context,
      builder: (_) => _NewIssueDialog(subject: subject),
    );

class _NewIssueDialog extends ConsumerStatefulWidget {
  const _NewIssueDialog({required this.subject});
  final String subject;

  @override
  ConsumerState<_NewIssueDialog> createState() => _NewIssueDialogState();
}

class _NewIssueDialogState extends ConsumerState<_NewIssueDialog> {
  late final TextEditingController _subject =
      TextEditingController(text: widget.subject);
  late final RedmineService _core = ref.read(coreServiceProvider);
  late final List<ProjectOption> _projects = _core.openProjects;
  int? _projectId;
  List<VersionOption> _versions = const [];
  int _versionId = 0; // 0 = no version
  bool _loadingVersions = false;
  bool _saving = false;
  String? _error;
  int _versionReq = 0;

  @override
  void initState() {
    super.initState();
    _projectId = _core.lastUsedProjectId;
    _loadVersions();
  }

  @override
  void dispose() {
    _subject.dispose();
    super.dispose();
  }

  String get _projectName =>
      _projects.where((p) => p.id == _projectId).firstOrNull?.name ?? '';

  Future<void> _loadVersions() async {
    final pid = _projectId;
    if (pid == null) return;
    final req = ++_versionReq; // a newer project pick wins
    setState(() {
      _loadingVersions = true;
      _versions = const [];
      _versionId = 0;
    });
    final v = await _core.openVersions(pid);
    if (!mounted || req != _versionReq) return;
    setState(() {
      _versions = v;
      _loadingVersions = false;
    });
  }

  bool get _canSave =>
      !_saving && _projectId != null && _subject.text.trim().isNotEmpty;

  Future<void> _save() async {
    if (!_canSave) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final issue = await _core.createIssue(
        projectId: _projectId!,
        subject: _subject.text.trim(),
        versionId: _versionId == 0 ? null : _versionId,
      );
      if (mounted) Navigator.of(context).pop(issue);
    } on RedmineException catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = TextStyle(
        color: cs.onSurfaceVariant, fontSize: 12, fontWeight: FontWeight.w600);

    final versionHelp = _projectId == null
        ? 'Pick a project first'
        : _loadingVersions
            ? 'Loading versions…'
            : _versions.isEmpty
                ? 'No open versions in $_projectName'
                : 'Open versions of $_projectName';

    return Dialog(
      backgroundColor: cs.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('New Redmine issue',
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800)),
                        const SizedBox(height: 3),
                        Text('Creates the issue, then starts your timer on it.',
                            style: muted),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              _label(cs, 'Subject'),
              TextField(
                controller: _subject,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _save(),
                decoration: const InputDecoration(hintText: 'What is the issue?'),
              ),
              const SizedBox(height: 15),
              _label(cs, 'Project'),
              DropdownMenu<int>(
                expandedInsets: EdgeInsets.zero,
                enableFilter: true,
                requestFocusOnTap: true,
                menuHeight: 300,
                initialSelection: _projectId,
                hintText: 'Search projects',
                leadingIcon: _projectId == null
                    ? const Icon(Icons.search, size: 18)
                    : _Dot(projectColorForId(_projectId)),
                dropdownMenuEntries: [
                  for (final p in _projects)
                    DropdownMenuEntry(
                      value: p.id,
                      label: p.name,
                      leadingIcon: _Dot(projectColorForId(p.id)),
                    ),
                ],
                onSelected: (id) {
                  if (id == null || id == _projectId) return;
                  setState(() => _projectId = id);
                  _loadVersions();
                },
              ),
              const SizedBox(height: 15),
              Row(children: [
                _label(cs, 'Version'),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(' · optional',
                      style: TextStyle(
                          color: cs.onSurfaceVariant, fontSize: 12)),
                ),
              ]),
              DropdownMenu<int>(
                // Rebuilt per project/load so the selection resets to "No version".
                key: ValueKey('$_projectId/${_versions.length}'),
                expandedInsets: EdgeInsets.zero,
                enabled: _projectId != null && !_loadingVersions,
                initialSelection: 0,
                leadingIcon: const Icon(Icons.flag_outlined, size: 18),
                dropdownMenuEntries: [
                  const DropdownMenuEntry(value: 0, label: 'No version'),
                  for (final v in _versions)
                    DropdownMenuEntry(
                      value: v.id,
                      label: v.name,
                      trailingIcon: v.dueDate.isEmpty
                          ? null
                          : Text('due ${_fmtDue(v.dueDate)}', style: muted),
                    ),
                ],
                onSelected: (id) => setState(() => _versionId = id ?? 0),
              ),
              const SizedBox(height: 6),
              Text(versionHelp, style: muted),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!,
                    style: TextStyle(
                        color: cs.error,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600)),
              ],
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text('Tracker & status: project defaults',
                        style: muted.copyWith(fontSize: 11.5)),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _canSave ? _save : null,
                    icon: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                                strokeWidth: 2, color: Colors.white))
                        : const Icon(Icons.play_arrow, size: 18),
                    label: const Text('Create & start timer'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _label(ColorScheme cs, String s) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(s,
            style: TextStyle(
                color: cs.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w600)),
      );

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  /// `2026-12-12` → `Dec 12` (unparseable dates pass through).
  static String _fmtDue(String ymd) {
    final d = DateTime.tryParse(ymd);
    return d == null ? ymd : '${_months[d.month - 1]} ${d.day}';
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
      );
}
