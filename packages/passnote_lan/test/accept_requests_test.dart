import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:passnote_lan/src/accept_requests.dart';
import 'package:test/test.dart';

void main() {
  test('a connection reset right after connect does not stop the server',
      () async {
    final uncaught = <Object>[];
    await runZonedGuarded(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      acceptRequests(server, (request) => request.response.close());

      for (var i = 0; i < 50; i++) {
        final probe = await Socket.connect(server.address, server.port);
        // SO_LINGER with a zero timeout makes close send a reset, not a FIN.
        probe.setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            Platform.isMacOS ? 0x80 : 13,
            Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
          ),
        );
        probe.destroy();
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.get(
        server.address.address,
        server.port,
        '/',
      );
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      await response.drain<void>();
    }, (error, _) => uncaught.add(error));

    expect(uncaught, isEmpty);
  }, skip: Platform.isWindows ? 'SO_LINGER differs on Windows' : false);
}
