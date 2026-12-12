import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:trufi_server_planner/handlers/trufibol.dart';

void main() {
  Request request(String path) =>
      Request('GET', Uri.parse('http://localhost$path'));

  test(
    'forwards supported departure parameters and keeps the key in a header',
    () async {
      final handler = TrufiBolHandler(
        apiKey: 'test-key',
        client: MockClient((upstream) async {
          expect(upstream.url.host, 'api.trufibol.com');
          expect(upstream.url.path, '/departure');
          expect(upstream.url.queryParameters, {
            'lat': '-17',
            'lon': '-66',
            'osm': '123',
          });
          expect(upstream.headers['X-Api-Key'], 'test-key');
          return http.Response(
            '{"departures":[]}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      final response = await handler.departure(
        request('/api/trufibol/departure?lat=-17&lon=-66&osm=123&line_id=4'),
      );
      expect(response.statusCode, 200);
      expect(jsonDecode(await response.readAsString()), {'departures': []});
    },
  );

  test(
    'coalesces simultaneous requests and caches successful departures',
    () async {
      var now = DateTime.utc(2026);
      var calls = 0;
      final result = Completer<http.Response>();
      final handler = TrufiBolHandler(
        apiKey: 'key',
        now: () => now,
        client: MockClient((_) {
          calls++;
          if (calls == 1) return result.future;
          return Future.value(http.Response('{"lines":[]}', 200));
        }),
      );
      final first = handler.departure(request('/?lat=1&lon=2'));
      final second = handler.departure(request('/?lon=2&lat=1'));
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      result.complete(http.Response('{"lines":[]}', 200));
      expect((await first).statusCode, 200);
      expect(await (await second).readAsString(), '{"lines":[]}');
      now = now.add(const Duration(seconds: 14));
      await handler.departure(request('/?lat=1&lon=2'));
      expect(calls, 1);
      now = now.add(const Duration(seconds: 1));
      await handler.departure(request('/?lat=1&lon=2'));
      expect(calls, 2);
    },
  );

  test(
    'caches notices and respects numeric retry-after for the same query',
    () async {
      var now = DateTime.utc(2026);
      var calls = 0;
      final handler = TrufiBolHandler(
        apiKey: 'key',
        now: () => now,
        client: MockClient((upstream) async {
          calls++;
          if (upstream.url.path == '/departure') {
            return http.Response(
              'limited',
              429,
              headers: {'retry-after': '20'},
            );
          }
          return http.Response('{"notices":[]}', 200);
        }),
      );
      await handler.notices(request('/?municipio=1'));
      now = now.add(const Duration(seconds: 59));
      await handler.notices(request('/?municipio=1'));
      expect(calls, 1);
      now = now.add(const Duration(seconds: 1));
      await handler.notices(request('/?municipio=1'));
      expect(calls, 2);
      final limited = await handler.departure(request('/?lat=1&lon=2'));
      expect(limited.headers['retry-after'], '20');
      now = now.add(const Duration(seconds: 19));
      expect(
        (await handler.departure(request('/?lat=1&lon=2'))).statusCode,
        429,
      );
      expect(calls, 3);
      now = now.add(const Duration(seconds: 1));
      await handler.departure(request('/?lat=1&lon=2'));
      expect(calls, 4);
    },
  );

  test(
    'validates coordinates and rejects unknown or repeated parameters',
    () async {
      final handler = TrufiBolHandler(
        apiKey: 'key',
        client: MockClient((_) async => throw StateError('unexpected request')),
      );
      for (final query in [
        'lat=NaN&lon=1',
        'lat=1',
        'lat=91&lon=1',
        'lat=1&lon=1&key=secret',
        'lat=1&lat=2&lon=1',
      ]) {
        expect(
          (await handler.departure(
            request('/api/trufibol/departure?$query'),
          )).statusCode,
          400,
        );
      }
    },
  );

  test('forwards notices filters and rate limit headers', () async {
    final handler = TrufiBolHandler(
      apiKey: 'key',
      client: MockClient((upstream) async {
        expect(upstream.url.path, '/notices');
        expect(upstream.url.queryParameters['municipio'], '1');
        return http.Response(
          '{"error":"too many requests"}',
          429,
          headers: {'retry-after': '15'},
        );
      }),
    );
    final response = await handler.notices(
      request('/api/trufibol/notices?municipio=1'),
    );
    expect(response.statusCode, 429);
    expect(response.headers['retry-after'], '15');
  });

  test('preserves upstream 404 and hides authentication errors', () async {
    var status = 404;
    final handler = TrufiBolHandler(
      apiKey: 'secret',
      client: MockClient((_) async => http.Response('secret', status)),
    );
    expect((await handler.departure(request('/?lat=1&lon=1'))).statusCode, 404);
    status = 401;
    final response = await handler.departure(request('/?lat=1&lon=1'));
    expect(response.statusCode, 502);
    expect(await response.readAsString(), isNot(contains('secret')));
  });

  test('does not follow upstream redirects with the API key', () async {
    final handler = TrufiBolHandler(
      apiKey: 'secret',
      client: MockClient((request) async {
        expect(request.followRedirects, isFalse);
        return http.Response(
          '',
          302,
          headers: {'location': 'https://example.com'},
        );
      }),
    );
    final response = await handler.departure(request('/?lat=1&lon=2'));
    expect(response.statusCode, 502);
    expect(response.headers, isNot(contains('location')));
  });

  test(
    'reports missing configuration and upstream connection errors',
    () async {
      expect(
        (await TrufiBolHandler(apiKey: '').notices(request('/'))).statusCode,
        503,
      );
      final handler = TrufiBolHandler(
        apiKey: 'key',
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      expect((await handler.notices(request('/'))).statusCode, 502);
    },
  );
}
