// Post-quantum key exchange over the real crypto: `kem` rows, X-Wing wraps,
// the move to them by rotation, pairing box v3 and ratchet roots of version 3,
// with their fallbacks. The same cases as passnote-rs
// `crates/passnote-native/tests/post_quantum.rs`.
import 'package:passnote/passnote.dart';
import 'package:passnote/engine.dart';
import 'package:passnote/src/protocol/codec.dart' show decodeMessage;
import 'package:passnote/src/protocol/messages.dart' show RatchetHelloMessage;
import 'package:passnote_crypto/passnote_crypto.dart';
import 'package:test/test.dart';

class _MemKeyStore implements KeyStore {
  final _keys = <String, List<int>>{};
  @override
  Future<List<int>?> getKey(String id) async => _keys[id];
  @override
  Future<void> setKey(String id, List<int> key) async => _keys[id] = key;
  @override
  Future<void> clear(String id) async => _keys.remove(id);
}

/// An [InMemoryTransport] that records the X-Wing ciphertext length of each
/// ratchet hello it sends.
class _TappedTransport implements Transport {
  _TappedTransport(this._inner);

  final InMemoryTransport _inner;
  final List<int> helloCiphertexts = [];
  final _control = XChaChaPoly1305Cipher(_passphraseKey);

  @override
  Stream<PeerEvent> get events => _inner.events;
  @override
  Stream<InboundFrame> get inbound => _inner.inbound;
  @override
  Future<void> start({required NodeId self, required String appId}) =>
      _inner.start(self: self, appId: appId);
  @override
  Future<void> stop() => _inner.stop();

  @override
  Future<void> send(PeerId to, Frame frame) async {
    if (frame.bytes.isNotEmpty && frame.bytes.first == 0x00) {
      try {
        final msg = decodeMessage(
          await _control.decrypt(frame.bytes.sublist(1)),
        );
        if (msg is RatchetHelloMessage) {
          helloCiphertexts.add(msg.kemCiphertext.length);
        }
      } catch (_) {
        // A frame of another room or key.
      }
    }
    await _inner.send(to, frame);
  }
}

final _passphraseKey = List<int>.filled(32, 42);

final _noteCodec = JsonCodec<Map<String, dynamic>>(
  toMap: (m) => m,
  fromMap: (m) => m,
  idOf: (m) => m['id'] as String,
);

Future<void> _settle() => pumpEventQueue(times: 60);

Future<DeviceIdentity> _classicalIdentity() async =>
    DeviceIdentity.fromBlob((await DeviceIdentity.generate()).toBlob());

void main() {
  /// A node with production crypto, except the passphrase KDF. [engines]
  /// keeps its stores across a restart.
  Future<(Passnote, _TappedTransport)> openNode(
    InMemoryBus bus,
    Identity identity, {
    List<String> wireCapabilities = const [reconCapability, pqCapability],
    KeyStore? keyStore,
    Map<String, CrdtTable>? engines,
  }) async {
    final transport = _TappedTransport(InMemoryTransport(bus));
    final stores = engines ?? <String, CrdtTable>{};
    final node = await passnoteLowLevel(
      config: const PassnoteConfig(
        appId: 'pq',
        salt: 'pq:v1',
        snapshotInterval: Duration.zero,
      ),
      keyStore: keyStore ?? _MemKeyStore(),
      transport: transport,
      deriveKey: (_, __) async => _passphraseKey,
      roomTag: roomTag,
      cipher: XChaChaPoly1305Cipher.new,
      mnemonicGenerator: (n) => List.filled(n, 'abandon'),
      validateMnemonic: (_) => true,
      engine: (dbId, collection, _) => stores.putIfAbsent(
        '$dbId/$collection',
        () => MapCrdtTable(collection),
      ),
      identity: identity,
      pake: const Spake2Pake(),
      wireCapabilities: wireCapabilities,
    );
    return (node, transport);
  }

  Future<(Database, Database)> pair(Passnote a, Passnote b) async {
    await _settle();
    final dbA = await a.openDatabase('d', passphrase: 'p');
    final code = await a.startPairing('d', joinerLabel: 'B');
    final dbB = await b.pairWith('d', PairingCode.parse(code.display));
    expect(dbB.deviceState, DeviceState.ready);
    return (dbA, dbB);
  }

  Future<void> syncsBothWays(
    Passnote a,
    Passnote b,
    Database dbA,
    Database dbB,
  ) async {
    final notesA = dbA.collection<Map<String, dynamic>>('notes', _noteCodec);
    final notesB = dbB.collection<Map<String, dynamic>>('notes', _noteCodec);
    await notesA.put({'id': 'x', 'v': 'from A'});
    await notesB.put({'id': 'y', 'v': 'from B'});
    for (var i = 0; i < 20; i++) {
      await a.forceSync();
      await b.forceSync();
      await _settle();
      if ((await notesA.get('y')) != null && (await notesB.get('x')) != null) {
        break;
      }
    }
    expect((await notesB.get('x'))?['v'], 'from A');
    expect((await notesA.get('y'))?['v'], 'from B');
  }

  test(
    'paired devices use X-Wing in the roster and in their sessions',
    () async {
      final bus = InMemoryBus();
      final (a, tapA) = await openNode(bus, await DeviceIdentity.generate());
      final (b, tapB) = await openNode(bus, await DeviceIdentity.generate());
      addTearDown(() async {
        await a.close();
        await b.close();
      });
      final (dbA, dbB) = await pair(a, b);
      await syncsBothWays(a, b, dbA, dbB);
      // Pairing gave B its X-Wing wrap directly: nothing to rotate.
      expect((await dbA.postQuantumStatus()).keyEpoch, 0);
      for (final db in [dbA, dbB]) {
        final status = await db.postQuantumStatus();
        expect(status.isComplete, isTrue, reason: '$status');
      }
      for (final tap in [tapA, tapB]) {
        expect(tap.helloCiphertexts, isNotEmpty);
        expect(tap.helloCiphertexts, everyElement(xWingCiphertextLength));
      }
    },
  );

  test('a device without an X-Wing key pairs and syncs with X25519', () async {
    final bus = InMemoryBus();
    final (a, tapA) = await openNode(bus, await DeviceIdentity.generate());
    final (b, _) = await openNode(bus, await _classicalIdentity());
    addTearDown(() async {
      await a.close();
      await b.close();
    });
    final (dbA, dbB) = await pair(a, b);
    await syncsBothWays(a, b, dbA, dbB);
    final status = await dbA.postQuantumStatus();
    expect(status.membersWithoutKemKey, [b.identity.deviceId]);
    expect(status.membersWithClassicalWrap, [b.identity.deviceId]);
    expect(tapA.helloCiphertexts, isNotEmpty);
    expect(tapA.helloCiphertexts, everyElement(0));
  });

  test(
    'a peer that does not offer pq1 gets hellos without a ciphertext',
    () async {
      final bus = InMemoryBus();
      final (a, tapA) = await openNode(bus, await DeviceIdentity.generate());
      final (b, _) = await openNode(
        bus,
        await DeviceIdentity.generate(),
        wireCapabilities: const [reconCapability],
      );
      addTearDown(() async {
        await a.close();
        await b.close();
      });
      final (dbA, dbB) = await pair(a, b);
      await syncsBothWays(a, b, dbA, dbB);
      expect(tapA.helloCiphertexts, isNotEmpty);
      expect(tapA.helloCiphertexts, everyElement(0));
    },
  );

  test(
    'the elected rotator completes the move once every member has a key',
    () async {
      final bus = InMemoryBus();
      final old = await DeviceIdentity.generate();
      final blobOnly = await DeviceIdentity.fromBlob(old.toBlob());
      final (a, _) = await openNode(bus, await DeviceIdentity.generate());
      final keysB = _MemKeyStore();
      final enginesB = <String, CrdtTable>{};
      final (b, _) = await openNode(
        bus,
        blobOnly,
        keyStore: keysB,
        engines: enginesB,
      );
      addTearDown(a.close);
      final (dbA, _) = await pair(a, b);
      expect((await dbA.postQuantumStatus()).isComplete, isFalse);
      await b.close();

      // B upgrades: the same device, now with its X-Wing key.
      final upgraded = await blobOnly.withKemSeed(old.kemSeed!);
      final (b2, _) = await openNode(
        bus,
        upgraded,
        keyStore: keysB,
        engines: enginesB,
      );
      addTearDown(b2.close);
      final dbB = await b2.reopenDatabase('d');
      expect(dbB.deviceState, DeviceState.ready);
      for (
        var i = 0;
        i < 30 &&
            !((await dbA.postQuantumStatus()).isComplete &&
                (await dbB.postQuantumStatus()).isComplete &&
                (await dbA.postQuantumStatus()).keyEpoch ==
                    (await dbB.postQuantumStatus()).keyEpoch);
        i++
      ) {
        await a.forceSync();
        await b2.forceSync();
        await _settle();
        await dbA.refreshDeviceState();
        await dbB.refreshDeviceState();
      }
      expect((await dbA.postQuantumStatus()).keyEpoch, 1);
      expect((await dbB.postQuantumStatus()).keyEpoch, 1);
      expect((await dbA.postQuantumStatus()).isComplete, isTrue);
      expect((await dbB.postQuantumStatus()).isComplete, isTrue);
    },
  );

  test('an explicit rotation seals the new key with X-Wing', () async {
    final bus = InMemoryBus();
    final (a, _) = await openNode(bus, await DeviceIdentity.generate());
    final (b, _) = await openNode(bus, await DeviceIdentity.generate());
    addTearDown(() async {
      await a.close();
      await b.close();
    });
    final (dbA, dbB) = await pair(a, b);
    await dbA.rotateGroupKey();
    expect((await dbA.postQuantumStatus()).keyEpoch, 1);
    for (
      var i = 0;
      i < 20 && (await dbB.postQuantumStatus()).keyEpoch != 1;
      i++
    ) {
      await a.forceSync();
      await _settle();
      await dbB.refreshDeviceState();
    }
    expect((await dbB.postQuantumStatus()).keyEpoch, 1);
    expect((await dbA.postQuantumStatus()).isComplete, isTrue);
    await syncsBothWays(a, b, dbA, dbB);
  });
}
