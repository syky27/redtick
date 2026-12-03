import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'http_log.dart';
import 'network_activity.dart';

/// Thin Dart client over the Redmine REST API — the native replacement for the
/// C++ core's `RedmineClient` (`src/redmine_client.cc`).
///
/// Auth: the Redmine API key is sent as the `X-Redmine-API-Key` header (the core
/// used basic-auth username == key; both are accepted by Redmine). All reads are
/// JSON; pagination mirrors the core's `redmineGetPaged` (limit=100 + offset,
/// stopping at `total_count` or an optional `maxItems` cap).
class RedmineApiClient {
  RedmineApiClient({
    required String baseUrl,
    required this.apiKey,
    http.Client? client,
    this.logger,
    this.tracker,
  })  : _baseUrl = _normalizeBase(baseUrl),
        _client = client ?? http.Client();

  final String _baseUrl;
  final String apiKey;
  final http.Client _client;
  final HttpLogger? logger;
  final NetworkActivityTracker? tracker;

  static const int _pageSize = 100;

  /// Cap the cached issue set (a dev can have thousands of open issues); live
  /// search reaches the rest. Mirrors `kMaxCachedIssues`.
  static const int maxCachedIssues = 500;

  /// ~30-day local time-entry retention (mirrors `kTimeEntryWindowDays`).
  static const int timeEntryWindowDays = 30;

  static String _normalizeBase(String url) {
    var u = url.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  String get baseUrl => _baseUrl;

  void dispose() => _client.close();

  // --- low-level ---

  /// Route one request through the activity tracker (no-op without one).
  Future<T> _tracked<T>(Future<T> Function() op) {
    final t = tracker;
    return t == null ? op() : t.track(op);
  }

  /// One whole exchange under a single deadline. The body read must be inside
  /// it: a connection that dies mid-body never completes on its own, which once
  /// left a refresh (and with it all syncing) stuck for days.
  Future<http.Response> _exchange(http.BaseRequest req) => _client
      .send(req)
      .then(http.Response.fromStream)
      .timeout(const Duration(seconds: 20));

  Future<Map<String, dynamic>> _getJson(String relativeUrl) =>
      _tracked(() => _getJsonImpl(relativeUrl));

  Future<Map<String, dynamic>> _getJsonImpl(String relativeUrl) async {
    final uri = Uri.parse('$_baseUrl$relativeUrl');
    final reqHeaders = <String, String>{
      'X-Redmine-API-Key': apiKey,
      'Accept': 'application/json',
    };
    final sw = Stopwatch()..start();
    final http.Response resp;
    try {
      // followRedirects=false: surface a 3xx as an error (don't silently follow
      // to a different host and leak the API key) — the host must be exact.
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll(reqHeaders);
      resp = await _exchange(req);
    } on SocketException catch (e) {
      _log('GET', uri, reqHeaders, elapsed: sw.elapsed, error: e);
      throw RedmineException.network('Cannot reach ${uri.host}: ${e.message}');
    } on TimeoutException catch (e) {
      _log('GET', uri, reqHeaders, elapsed: sw.elapsed, error: e);
      throw RedmineException.network('Timed out reaching ${uri.host}.');
    } on HttpException catch (e) {
      _log('GET', uri, reqHeaders, elapsed: sw.elapsed, error: e);
      throw RedmineException.network('Network error: ${e.message}');
    } on http.ClientException catch (e) {
      _log('GET', uri, reqHeaders, elapsed: sw.elapsed, error: e);
      throw RedmineException.network('Network error: ${e.message}');
    } on FormatException catch (e) {
      _log('GET', uri, reqHeaders, elapsed: sw.elapsed, error: e);
      throw RedmineException('Bad URL: ${e.message}');
    }

    _log('GET', uri, reqHeaders, resp: resp, elapsed: sw.elapsed);

    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw RedmineException.auth(
          'Unauthorized (${resp.statusCode}) — check the API key.');
    }
    if (resp.statusCode >= 300 && resp.statusCode < 400) {
      throw RedmineException(
          'Host redirected (${resp.statusCode}) — use the exact Redmine URL '
          '(no redirect).');
    }
    if (resp.statusCode == 404) {
      throw RedmineException.notFound('Not found: $relativeUrl');
    }
    if (resp.statusCode >= 400) {
      throw RedmineException(
          'Redmine HTTP ${resp.statusCode} for $relativeUrl: '
          '${_snippet(resp.body)}');
    }
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map<String, dynamic>) return decoded;
      throw RedmineException('Unexpected JSON shape for $relativeUrl');
    } on FormatException {
      throw RedmineException('Failed to parse response for $relativeUrl');
    }
  }

  /// GET every page of a Redmine collection, concatenating each page's
  /// [arrayKey] array. [query] is the extra query string (without limit/offset).
  Future<List<Map<String, dynamic>>> _getPaged(
    String path,
    String query,
    String arrayKey, {
    int maxItems = 0,
  }) async {
    final out = <Map<String, dynamic>>[];
    var offset = 0;
    while (true) {
      var pageLimit = _pageSize;
      if (maxItems > 0) {
        final remaining = maxItems - out.length;
        pageLimit = remaining < _pageSize ? remaining : _pageSize;
        if (pageLimit < 1) break;
      }
      final parts = <String>[
        if (query.isNotEmpty) query,
        'limit=$pageLimit',
        'offset=$offset',
      ];
      final root = await _getJson('$path?${parts.join('&')}');
      final arr = (root[arrayKey] as List?) ?? const [];
      for (final item in arr) {
        if (item is Map<String, dynamic>) out.add(item);
      }
      final total = (root['total_count'] as num?)?.toInt() ?? arr.length;
      offset += arr.length;
      if (maxItems > 0 && out.length >= maxItems) {
        if (out.length > maxItems) out.length = maxItems;
        break;
      }
      if (arr.isEmpty || offset >= total) break;
    }
    return out;
  }

  // --- account-load reads (mirror FetchAccountJSON) ---

  /// `GET /users/current.json` → the `user` object. Validates the key.
  Future<Map<String, dynamic>> currentUser() async {
    final root = await _getJson('/users/current.json');
    final user = root['user'];
    if (user is! Map<String, dynamic> || (user['id'] as num?) == null) {
      throw RedmineException('Redmine: /users/current returned no user id');
    }
    return user;
  }

  /// All projects (unbounded, paged).
  Future<List<Map<String, dynamic>>> projects() =>
      _getPaged('/projects.json', '', 'projects');

  /// My open issues, most-recently-updated first, capped at [maxCachedIssues].
  Future<List<Map<String, dynamic>>> myOpenIssues() => _getPaged(
        '/issues.json',
        'assigned_to_id=me&status_id=open&sort=updated_on:desc',
        'issues',
        maxItems: maxCachedIssues,
      );

  /// `GET /time_entries/{id}.json` → the `time_entry` object, or `null` when it
  /// no longer exists (404 — e.g. deleted on another device). Used by the
  /// running-timer poll to cheaply detect a remote stop/delete.
  Future<Map<String, dynamic>?> timeEntry(int id) async {
    try {
      final root = await _getJson('/time_entries/$id.json');
      final te = root['time_entry'];
      return te is Map<String, dynamic> ? te : null;
    } on RedmineException catch (e) {
      if (e.kind == RedmineErrorKind.notFound) return null;
      rethrow;
    }
  }

  /// My time entries within the retention window.
  Future<List<Map<String, dynamic>>> recentTimeEntries() {
    final from = DateTime.now().subtract(
        const Duration(days: timeEntryWindowDays));
    final fromStr =
        '${from.year.toString().padLeft(4, '0')}-${_two(from.month)}-${_two(from.day)}';
    return _getPaged(
        '/time_entries.json', 'user_id=me&from=$fromStr', 'time_entries');
  }

  /// The instance's activity enumeration (`time_entry_activities`).
  Future<List<Map<String, dynamic>>> activities() async {
    final root = await _getJson('/enumerations/time_entry_activities.json');
    return ((root['time_entry_activities'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  /// Custom-field definitions (admin-only on some instances → returns null on
  /// 401/403 so the caller falls back to learning ids from the user's entries).
  Future<List<Map<String, dynamic>>?> customFieldDefs() async {
    try {
      final root = await _getJson('/custom_fields.json');
      return ((root['custom_fields'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();
    } on RedmineException catch (e) {
      if (e.kind == RedmineErrorKind.auth) return null;
      rethrow;
    }
  }

  /// Find issues for the picker. [query] (all-digits → `issue_id`, else
  /// `subject=~`) is combined with a [scope] filter (e.g.
  /// `assigned_to_id=me&status_id=open` or `status_id=*`). Mirrors the C core's
  /// `SearchIssuesJSON` but with a configurable scope.
  Future<List<Map<String, dynamic>>> findIssues({
    String query = '',
    required String scope,
    int maxItems = 50,
  }) {
    final parts = <String>[];
    final q = query.trim();
    if (q.isNotEmpty) {
      // URL-encode the free-text value so '#', '&', '+', spaces, accents etc.
      // don't corrupt the query (the C core's SearchIssuesJSON encoded too).
      parts.add(RegExp(r'^\d+$').hasMatch(q)
          ? 'issue_id=$q'
          : 'subject=~${Uri.encodeQueryComponent(q)}');
    }
    parts.add(scope);
    return _getPaged('/issues.json', parts.join('&'), 'issues',
        maxItems: maxItems);
  }

  /// `GET /projects/{id}/versions.json` → the project's versions, including
  /// ones shared from other projects (not paginated by Redmine).
  Future<List<Map<String, dynamic>>> versions(int projectId) async {
    final root = await _getJson('/projects/$projectId/versions.json');
    return ((root['versions'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  // --- writes (issues) ---

  /// `POST /issues.json` → the new issue id. Tracker and status are left to
  /// the project's defaults; [versionId] sets the target version.
  Future<int> createIssue({
    required int projectId,
    required String subject,
    int? versionId,
  }) async {
    final root = await _send('POST', '/issues.json', {
      'issue': {
        'project_id': projectId,
        'subject': subject,
        'fixed_version_id': ?versionId,
      }
    });
    final id = ((root?['issue'] as Map?)?['id'] as num?)?.toInt();
    if (id == null) throw RedmineException('Redmine returned no issue id.');
    return id;
  }

  // --- writes (time entries) ---

  /// `POST /time_entries.json`. Returns the new Redmine time-entry id.
  /// Pass [togglStop] = null/'' for a *running* entry (open `toggl_stop`).
  Future<int> createTimeEntry({
    required int issueId,
    required int projectId,
    required double hours,
    required DateTime spentOn,
    required String comments,
    required int activityId,
    required String togglStart,
    required String togglStop,
    required String togglGuid,
    required int cfStart,
    required int cfStop,
    required int cfGuid,
  }) async {
    // Each custom field is sent only when its id > 0 — passing 0 (simple mode /
    // sending disabled) omits the array entirely, so the entry posts as plain
    // hours. Mirrors updateTimeEntry's per-field conditionals.
    final cfs = <Map<String, dynamic>>[
      if (cfStart > 0) {'id': cfStart, 'value': togglStart},
      if (cfStop > 0) {'id': cfStop, 'value': togglStop},
      if (cfGuid > 0) {'id': cfGuid, 'value': togglGuid},
    ];
    final body = <String, dynamic>{
      'time_entry': {
        if (issueId > 0) 'issue_id': issueId,
        if (issueId <= 0 && projectId > 0) 'project_id': projectId,
        'hours': hours,
        'spent_on': _date(spentOn),
        'comments': comments,
        'activity_id': activityId,
        if (cfs.isNotEmpty) 'custom_fields': cfs,
      },
    };
    final root = await _send('POST', '/time_entries.json', body);
    final te = root?['time_entry'];
    final id = (te is Map ? te['id'] as num? : null)?.toInt();
    if (id == null) {
      throw RedmineException('Create time entry: no id in response');
    }
    return id;
  }

  /// `PUT /time_entries/{id}.json` — finalize hours + set the toggl_stop CF.
  Future<void> updateTimeEntry({
    required int id,
    double? hours,
    String? comments,
    int? activityId,
    int? issueId,
    DateTime? spentOn,
    String? togglStart,
    String? togglStop,
    int cfStart = 0,
    int cfStop = 0,
  }) async {
    final cfs = <Map<String, dynamic>>[
      if (togglStart != null && cfStart > 0)
        {'id': cfStart, 'value': togglStart},
      if (togglStop != null && cfStop > 0) {'id': cfStop, 'value': togglStop},
    ];
    final te = <String, dynamic>{};
    if (hours != null) te['hours'] = hours;
    if (comments != null) te['comments'] = comments;
    if (activityId != null) te['activity_id'] = activityId;
    if (issueId != null) te['issue_id'] = issueId;
    if (spentOn != null) te['spent_on'] = _date(spentOn);
    if (cfs.isNotEmpty) te['custom_fields'] = cfs;
    await _send('PUT', '/time_entries/$id.json', {'time_entry': te});
  }

  /// `DELETE /time_entries/{id}.json`.
  Future<void> deleteTimeEntry(int id) async {
    await _send('DELETE', '/time_entries/$id.json', null);
  }

  /// Send a write request; returns the parsed JSON body (or null for an empty
  /// 204 response, which Redmine returns for PUT/DELETE).
  Future<Map<String, dynamic>?> _send(
          String method, String relativeUrl, Map<String, dynamic>? body) =>
      _tracked(() => _sendImpl(method, relativeUrl, body));

  Future<Map<String, dynamic>?> _sendImpl(
      String method, String relativeUrl, Map<String, dynamic>? body) async {
    final uri = Uri.parse('$_baseUrl$relativeUrl');
    final reqHeaders = <String, String>{
      'X-Redmine-API-Key': apiKey,
      'Accept': 'application/json',
    };
    final req = http.Request(method, uri)
      ..followRedirects = false
      ..headers.addAll(reqHeaders);
    String? reqBody;
    if (body != null) {
      reqBody = jsonEncode(body);
      reqHeaders['Content-Type'] = 'application/json';
      req.headers['Content-Type'] = 'application/json';
      req.body = reqBody;
    }
    final sw = Stopwatch()..start();
    final http.Response resp;
    try {
      resp = await _exchange(req);
    } on SocketException catch (e) {
      _log(method, uri, reqHeaders, reqBody: reqBody, elapsed: sw.elapsed,
          error: e);
      throw RedmineException.network('Cannot reach ${uri.host}: ${e.message}');
    } on TimeoutException catch (e) {
      _log(method, uri, reqHeaders, reqBody: reqBody, elapsed: sw.elapsed,
          error: e);
      throw RedmineException.network('Timed out reaching ${uri.host}.');
    } on http.ClientException catch (e) {
      _log(method, uri, reqHeaders, reqBody: reqBody, elapsed: sw.elapsed,
          error: e);
      throw RedmineException.network('Network error: ${e.message}');
    }
    _log(method, uri, reqHeaders, reqBody: reqBody, resp: resp,
        elapsed: sw.elapsed);
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw RedmineException.auth('Unauthorized (${resp.statusCode}).');
    }
    if (resp.statusCode >= 300 && resp.statusCode < 400) {
      throw RedmineException(
          'Host redirected (${resp.statusCode}) — use the exact Redmine URL.');
    }
    if (resp.statusCode == 422) {
      throw RedmineException('Redmine rejected the entry: ${resp.body}');
    }
    if (resp.statusCode >= 400) {
      throw RedmineException(
          'Redmine HTTP ${resp.statusCode} for $method $relativeUrl');
    }
    if (resp.body.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(resp.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  /// Forward one exchange to the HTTP logger (no-op when disabled). The guard
  /// avoids any work — including reading the response body — when off.
  void _log(
    String method,
    Uri uri,
    Map<String, String> reqHeaders, {
    String? reqBody,
    http.Response? resp,
    required Duration elapsed,
    Object? error,
  }) {
    final lg = logger;
    if (lg == null || !lg.enabled) return;
    lg.record(
      method: method,
      url: uri.toString(),
      requestHeaders: reqHeaders,
      requestBody: reqBody,
      statusCode: resp?.statusCode,
      responseHeaders: resp?.headers,
      responseBody: resp?.body,
      elapsed: elapsed,
      error: error,
    );
  }

  /// A short, single-line excerpt of an error response body for the exception
  /// message (the full body is in the HTTP log).
  static String _snippet(String body) {
    final s = body.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (s.isEmpty) return '(empty body)';
    return s.length <= 300 ? s : '${s.substring(0, 300)}…';
  }

  static String _date(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${_two(t.month)}-${_two(t.day)}';

  static String _two(int n) => n.toString().padLeft(2, '0');
}

enum RedmineErrorKind { generic, auth, network, notFound }

/// A Redmine API failure, carrying a kind so the service can map it to the
/// right `onlineState` / inline error.
class RedmineException implements Exception {
  RedmineException(this.message, [this.kind = RedmineErrorKind.generic]);
  RedmineException.auth(this.message) : kind = RedmineErrorKind.auth;
  RedmineException.network(this.message) : kind = RedmineErrorKind.network;
  RedmineException.notFound(this.message) : kind = RedmineErrorKind.notFound;

  final String message;
  final RedmineErrorKind kind;

  @override
  String toString() => message;
}
