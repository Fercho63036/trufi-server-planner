import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:trufi_core_planner/trufi_core_planner.dart';

import 'package:trufi_server_planner/state.dart';
import 'package:trufi_server_planner/middleware.dart';
import 'package:trufi_server_planner/precompress.dart';
import 'package:trufi_server_planner/web_app.dart';
import 'package:trufi_server_planner/handlers/health.dart';
import 'package:trufi_server_planner/handlers/stops.dart';
import 'package:trufi_server_planner/handlers/routes.dart';
import 'package:trufi_server_planner/handlers/plan.dart';
import 'package:trufi_server_planner/handlers/docs.dart';
import 'package:trufi_server_planner/handlers/trufibol.dart';

Future<void> main() async {
  final port = int.tryParse(Platform.environment['PORT'] ?? '8080') ?? 8080;
  final gtfsPath = Platform.environment['GTFS_FILE'] ?? 'data/gtfs.zip';

  print('=== Trufi Server Planner ===');
  print('Loading GTFS data from $gtfsPath...');

  try {
    gtfsData = await GtfsParser.parseFromFile(gtfsPath);
    spatialIndex = GtfsSpatialIndex(gtfsData.stops);
    routeIndex = GtfsRouteIndex(gtfsData);
    routingService = GtfsRoutingService(
      data: gtfsData,
      spatialIndex: spatialIndex,
      routeIndex: routeIndex,
    );

    print('✓ GTFS data loaded successfully');
    print('  - ${gtfsData.stops.length} stops');
    print('  - ${gtfsData.routes.length} routes');
    print('  - ${gtfsData.trips.length} trips');
    print('  - ${gtfsData.stopTimes.length} stop times');
  } catch (e, st) {
    print('✗ Failed to load GTFS data: $e');
    print(st);
    exit(1);
  }

  final trufiBol = TrufiBolHandler(
    apiKey: Platform.environment['TRUFIBOL_API_KEY'] ?? '',
  );

  // API routes
  final apiRouter = Router()
    ..get('/api/trufibol/departure', trufiBol.departure)
    ..get('/api/trufibol/notices', trufiBol.notices)
    ..get('/api/health', healthHandler)
    ..get('/api/stops', listStopsHandler)
    ..get('/api/stops/nearby', nearbyStopsHandler)
    ..get('/api/routes', listRoutesHandler)
    ..get('/api/routes/<id>', getRouteHandler)
    ..post('/api/plan', planHandler)
    ..get('/api/docs', swaggerUiHandler)
    ..get('/api/openapi.json', openApiSpecHandler);

  // Flutter web app: static files + SPA fallback + Cache-Control + gzip.
  // The `.gz` sidecars are (re)written here at every start, so a new build
  // copied into web/ followed by a restart is all a deploy needs; set
  // PRECOMPRESS_WEB=0 to serve whatever sidecars are there, or none.
  if (Platform.environment['PRECOMPRESS_WEB'] != '0') {
    try {
      print('Web: ${await precompressDirectory('web')}');
    } catch (e) {
      // A read-only or missing web/ (the CI mounts it :ro) means no
      // sidecars, never a server that fails to start.
      stderr.writeln('Web: precompress skipped: $e');
    }
  }
  final webHandler = createWebAppHandler('web');

  // Keep TrufiBol errors (including 404) from falling through to the SPA.
  final fallbackHandler = Cascade().add(apiRouter.call).add(webHandler).handler;
  Future<Response> routeRequest(Request request) async {
    if (request.url.path.startsWith('api/trufibol/')) {
      return apiRouter.call(request);
    }
    return fallbackHandler(request);
  }

  final handler = Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(corsMiddleware())
      .addHandler(routeRequest);

  final server = await shelf_io.serve(handler, '0.0.0.0', port);
  print('Server listening on http://${server.address.host}:${server.port}');
  print('Web app available at http://${server.address.host}:${server.port}/');
  print('API docs at http://${server.address.host}:${server.port}/api/docs');
}
