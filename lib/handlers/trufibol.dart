import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

/// Proxies the passenger endpoints without exposing the TrufiBol API key.
class TrufiBolHandler {
  TrufiBolHandler({
    required this.apiKey,
    http.Client? client,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;

  final String apiKey;
  final http.Client _client;
  final DateTime Function() _now;
  final _cache = <Uri, _CachedResponse>{};
  final _inFlight = <Uri, Future<http.Response>>{};

  Future<Response> departure(Request request) => _request(
    request,
    '/departure',
    {'lat', 'lon', 'radius', 'osm', 'line_id'},
    coordinatesRequired: true,
  );

  Future<Response> notices(Request request) => _request(request, '/notices', {
    'lat',
    'lon',
    'radius_km',
    'municipio',
    'department',
  });

  Future<Response> _request(
    Request request,
    String path,
    Set<String> allowed, {
    bool coordinatesRequired = false,
  }) async {
    final parameters = request.url.queryParameters;
    if (parameters.keys.any((key) => !allowed.contains(key)) ||
        request.url.queryParametersAll.values.any(
          (values) => values.length != 1,
        )) {
      return _error(400, 'Invalid query parameters');
    }
    final lat = double.tryParse(parameters['lat'] ?? '');
    final lon = double.tryParse(parameters['lon'] ?? '');
    final hasLat = parameters.containsKey('lat');
    final hasLon = parameters.containsKey('lon');
    if ((coordinatesRequired || hasLat || hasLon) &&
        (lat == null ||
            lon == null ||
            !lat.isFinite ||
            !lon.isFinite ||
            lat.abs() > 90 ||
            lon.abs() > 180)) {
      return _error(400, 'Valid lat/lon parameters required');
    }
    for (final key in ['radius', 'osm', 'line_id', 'municipio', 'department']) {
      if (parameters.containsKey(key) &&
          int.tryParse(parameters[key]!) == null) {
        return _error(400, '$key must be an integer');
      }
    }
    if (parameters.containsKey('radius_km')) {
      final radius = double.tryParse(parameters['radius_km']!);
      if (radius == null || !radius.isFinite || radius < 1 || radius > 100) {
        return _error(400, 'radius_km must be between 1 and 100');
      }
    }
    if (apiKey.trim().isEmpty) {
      return _error(503, 'TrufiBol is not configured');
    }
    final query = <String, String>{};
    for (final key in parameters.keys.toList()..sort()) {
      query[key] = parameters[key]!;
    }
    if (query.containsKey('osm')) query.remove('line_id');
    try {
      final uri = Uri.https('api.trufibol.com', path, query);
      final result = await _fetch(uri, path);
      // Do not follow redirects with the API key or expose their destinations.
      if (result.statusCode >= 300 && result.statusCode < 400) {
        return _error(502, 'TrufiBol is unavailable');
      }
      // Never expose an upstream authentication error or its response body.
      if (result.statusCode == 401 || result.statusCode == 403) {
        return _error(502, 'TrufiBol authentication failed');
      }
      return Response(
        result.statusCode,
        body: result.bodyBytes,
        headers: {
          'Content-Type': result.headers['content-type'] ?? 'application/json',
          if (result.headers['retry-after'] case final retryAfter?)
            'Retry-After': retryAfter,
          if (result.headers['cache-control'] case final cacheControl?)
            'Cache-Control': cacheControl,
        },
      );
    } on TimeoutException {
      return _error(504, 'TrufiBol request timed out');
    } on http.ClientException {
      return _error(502, 'TrufiBol is unavailable');
    } catch (_) {
      return _error(502, 'TrufiBol is unavailable');
    }
  }

  Future<http.Response> _fetch(Uri uri, String path) async {
    final now = _now();
    _cache.removeWhere((_, entry) => !entry.expires.isAfter(now));
    final cached = _cache[uri];
    if (cached != null) return cached.response;
    final pending = _inFlight[uri];
    if (pending != null) return pending;

    final request = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['X-Api-Key'] = apiKey;
    final future = _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 10));
    _inFlight[uri] = future;
    try {
      final response = await future;
      Duration? lifetime;
      if (response.statusCode == 200) {
        lifetime = Duration(seconds: path == '/departure' ? 15 : 60);
      } else if (response.statusCode == 429) {
        final seconds = int.tryParse(response.headers['retry-after'] ?? '');
        if (seconds != null && seconds > 0) {
          lifetime = Duration(seconds: seconds);
        }
      }
      // Bound memory without evicting still-valid entries for other queries.
      if (lifetime != null && _cache.length < 512) {
        _cache[uri] = _CachedResponse(response, _now().add(lifetime));
      }
      return response;
    } finally {
      _inFlight.remove(uri);
    }
  }
}

class _CachedResponse {
  _CachedResponse(this.response, this.expires);

  final http.Response response;
  final DateTime expires;
}

Response _error(int status, String message) => Response(
  status,
  body: jsonEncode({'error': message}),
  headers: {'Content-Type': 'application/json'},
);
