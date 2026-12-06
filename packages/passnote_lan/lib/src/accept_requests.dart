import 'dart:async';
import 'dart:io';

/// Listens on [server] and hands each request to [onRequest], containing the
/// failures `dart:io` raises while it accepts a connection.
///
/// `dart:io` sets TCP options on every accepted socket from inside its own
/// listener, outside any callback of ours. When the peer has already reset the
/// connection, as a port probe or a dropped Wi-Fi link does, that call throws
/// on macOS and the error reaches the app's root zone, which ends it. The
/// peer is remote and untrusted, so a failed accept is dropped and the server
/// keeps serving.
StreamSubscription<HttpRequest> acceptRequests(
  HttpServer server,
  void Function(HttpRequest request) onRequest,
) =>
    runZonedGuarded(
      () => server.listen(onRequest, onError: (Object _) {}),
      (Object _, StackTrace __) {},
    )!;
