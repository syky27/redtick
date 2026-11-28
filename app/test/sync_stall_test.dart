@TestOn('vm')
library;

// Regression: a response whose body never finished left refresh() hung forever
// (the timeout only covered the headers), silently stopping all syncing.

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:redtick/src/data/redmine_api_client.dart';

/// Answers with headers, then a body stream that stalls or breaks.
class _BrokenBodyClient extends http.BaseClient {
  _BrokenBodyClient({this.error});
  final Object? error;
  final _bodies = <StreamController<List<int>>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = StreamController<List<int>>();
    _bodies.add(body);
    body.add('{"projects":['.codeUnits);
    if (error != null) body.addError(error!);
    return http.StreamedResponse(body.stream, 200);
  }
}

void main() {
  RedmineException failureOf(Future<Object?> Function(RedmineApiClient) call,
      {Object? bodyError}) {
    Object? thrown;
    fakeAsync((async) {
      final api = RedmineApiClient(
          baseUrl: 'https://x',
          apiKey: 'k',
          client: _BrokenBodyClient(error: bodyError));
      call(api).then<void>((_) {}, onError: (Object e) => thrown = e);
      async.elapse(const Duration(seconds: 19));
      if (bodyError == null) expect(thrown, isNull); // still within deadline
      async.elapse(const Duration(seconds: 2));
    });
    expect(thrown, isA<RedmineException>());
    return thrown as RedmineException;
  }

  test('GET whose body stalls times out as a network error', () {
    final e = failureOf((api) => api.projects());
    expect(e.kind, RedmineErrorKind.network);
  });

  test('write whose body stalls times out as a network error', () {
    final e = failureOf((api) => api.deleteTimeEntry(5));
    expect(e.kind, RedmineErrorKind.network);
  });

  test('connection dropped mid-body is a network error (GET and write)', () {
    final drop = http.ClientException('Connection closed while receiving data');
    expect(failureOf((api) => api.projects(), bodyError: drop).kind,
        RedmineErrorKind.network);
    expect(failureOf((api) => api.deleteTimeEntry(5), bodyError: drop).kind,
        RedmineErrorKind.network);
  });
}
