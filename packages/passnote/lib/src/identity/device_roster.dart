import 'dart:convert';
import 'dart:math';

import 'package:crdt/crdt.dart' show CrdtChangeset;

import '../codec.dart';
import '../collection.dart';
import '../exceptions.dart';
import '../ports/identity.dart';

/// The reserved collection that holds a database's device roster and the group
/// key sealed to each device.
///
/// [Database.collection] refuses this name; Passnote opens and syncs it
/// internally.
const String kDeviceCollection = '__passnote_devices';

/// Where a device sits relative to its database's group key after
/// [Passnote.openDatabase].
enum DeviceState {
  /// This device holds a valid wrap and has unwrapped the group key. User
  /// collections can be opened.
  ready,

  /// This device is not yet in the roster (or has no wrap for it). It syncs the
  /// roster but cannot open user collections until it is paired.
  needsPairing,

  /// This device's roster entry is marked revoked; the group key is withheld.
  /// Cryptographic exclusion (a key rotation) is a separate step.
  revoked,
}

/// A device in a database's roster, as reported by `Database.devices()`.
class DeviceInfo {
  /// Creates a device summary.
  const DeviceInfo({
    required this.id,
    required this.label,
    required this.pairedAt,
    required this.revoked,
    required this.isThisDevice,
    this.lastSeen,
  });

  /// The device fingerprint.
  final String id;

  /// The human-readable label.
  final String label;

  /// When the device joined the roster.
  final DateTime pairedAt;

  /// Whether the device has been revoked.
  final bool revoked;

  /// Whether this record is the device asking.
  final bool isThisDevice;

  /// When the device was last seen on the transport, or `null` if not tracked
  /// yet (the handshake does not carry the device id until a later step).
  final DateTime? lastSeen;
}

/// One row of the device roster. Every row is a [DeviceRecord], a
/// [WrappedGroupKey], or a [KeyRotation].
///
/// Every row is signed by the device that wrote it ([signedBy] /
/// [signature]): the roster key admits a device to the *room*, but only a
/// signature chained back to the founding device makes a row count. Rows with
/// a missing or invalid signature are ignored by every read path, so holding
/// the roster key alone is not enough to (re)join the roster or receive a
/// rotated group key.
sealed class DeviceRosterEntry {
  const DeviceRosterEntry();

  /// The stable document id for this row inside [kDeviceCollection].
  String get documentId;

  /// The [Identity.deviceId] of the device that wrote and signed this row.
  String get signedBy;

  /// The Ed25519 signature by [signedBy] over the row's canonical payload.
  List<int> get signature;
}

/// A paired device: its public identity plus human-facing metadata.
final class DeviceRecord extends DeviceRosterEntry {
  /// Creates a roster record. [signedBy] and [signature] are written by
  /// [DeviceRoster]; a record without a valid signature is ignored by every
  /// device.
  const DeviceRecord({
    required this.deviceId,
    required this.publicKey,
    required this.label,
    required this.pairedAt,
    this.revoked = false,
    this.signedBy = '',
    this.signature = const [],
  });

  /// The device fingerprint ([Identity.deviceId]).
  final String deviceId;

  /// The device's public identity, encoded with [DevicePublicKey.toBytes].
  final List<int> publicKey;

  /// A human-readable name for the device, e.g. `"Wouter's phone"`.
  final String label;

  /// When the device joined the roster (UTC).
  final DateTime pairedAt;

  /// Whether the device has been revoked.
  final bool revoked;

  @override
  final String signedBy;

  @override
  final List<int> signature;

  /// A copy with [label] and/or [revoked] changed. The copy carries **no**
  /// signature: the writer must re-sign it.
  DeviceRecord copyWith({String? label, bool? revoked}) => DeviceRecord(
        deviceId: deviceId,
        publicKey: publicKey,
        label: label ?? this.label,
        pairedAt: pairedAt,
        revoked: revoked ?? this.revoked,
      );

  @override
  String get documentId => 'device:$deviceId';
}

/// The [WrappedGroupKey.scheme] of an X-Wing wrap.
const String kWrapSchemeXWing = 'xwing';

/// The group key, sealed to one device at one key epoch.
final class WrappedGroupKey extends DeviceRosterEntry {
  /// Creates a wrap row. [signedBy] and [signature] are written by
  /// [DeviceRoster]; a wrap without a valid signature is never unwrapped, so a
  /// key injected by a non-member (or a revoked member) is never adopted.
  const WrappedGroupKey({
    required this.deviceId,
    required this.keyEpoch,
    required this.wrappedBytes,
    this.scheme = '',
    this.signedBy = '',
    this.signature = const [],
  });

  /// `''` for an X25519 wrap (`passnote-key-wrap-v2`), [kWrapSchemeXWing] for
  /// an X-Wing wrap (`passnote-key-wrap-v3`). The signature covers it.
  final String scheme;

  /// Whether this is an X-Wing wrap.
  bool get isXWing => scheme == kWrapSchemeXWing;

  /// The device this wrap is sealed to.
  final String deviceId;

  /// The key epoch this wrap carries. Rotation bumps it.
  final int keyEpoch;

  /// The sealed key, encoded with [WrappedKey.toBytes].
  final List<int> wrappedBytes;

  @override
  final String signedBy;

  @override
  final List<int> signature;

  @override
  String get documentId => 'wrap:$deviceId:$keyEpoch';
}

/// A device's X-Wing encapsulation key, signed by the device itself. A member
/// with one gets X-Wing wraps of the group key.
final class KemRecord extends DeviceRosterEntry {
  /// Creates a `kem` row.
  const KemRecord({
    required this.deviceId,
    required this.kemKey,
    this.signature = const [],
  });

  /// The row of [identity]'s own X-Wing key, signed by it, or `null` when it
  /// has none.
  static Future<KemRecord?> ownOf(Identity identity) async {
    if (identity is! PostQuantumIdentity) return null;
    final kemKey = identity.kemPublicKey;
    if (kemKey.isEmpty) return null;
    final unsigned = KemRecord(deviceId: identity.deviceId, kemKey: kemKey);
    return KemRecord(
      deviceId: unsigned.deviceId,
      kemKey: kemKey,
      signature: await identity.sign(DeviceRoster._payload(unsigned)),
    );
  }

  /// Whether [identity] can encapsulate to the key, and the device with
  /// [publicKey] signed the row.
  Future<bool> verifies(Identity identity, DevicePublicKey publicKey) async =>
      signature.isNotEmpty &&
      identity is PostQuantumIdentity &&
      identity.fingerprintOf(publicKey) == deviceId &&
      await identity.kemKeyIsValid(kemKey) &&
      await identity.verify(
        DeviceRoster._payload(this),
        signature: signature,
        signer: publicKey,
      );

  /// The device fingerprint.
  final String deviceId;

  /// The 1216-byte X-Wing encapsulation key.
  final List<int> kemKey;

  @override
  String get signedBy => deviceId;

  @override
  final List<int> signature;

  @override
  String get documentId => 'kem:$deviceId';
}

/// How far a database has moved to post-quantum key exchange.
class PostQuantumStatus {
  /// A status from its parts.
  const PostQuantumStatus({
    this.keyEpoch = 0,
    this.membersWithoutKemKey = const [],
    this.membersWithClassicalWrap = const [],
  });

  /// The key epoch the status describes.
  final int keyEpoch;

  /// The non-revoked members without a valid X-Wing key: devices that run an
  /// older Passnote, and recovery phrases enabled before the upgrade.
  final List<String> membersWithoutKemKey;

  /// The non-revoked members whose wrap of the current group key is an X25519
  /// wrap.
  final List<String> membersWithClassicalWrap;

  /// Whether every member has an X-Wing key and only X-Wing wraps carry the
  /// current group key.
  bool get isComplete =>
      membersWithoutKemKey.isEmpty && membersWithClassicalWrap.isEmpty;

  @override
  String toString() => 'PostQuantumStatus(epoch $keyEpoch, without key: '
      '$membersWithoutKemKey, X25519 wrap: $membersWithClassicalWrap)';
}

/// A record that the group key was rotated to [keyEpoch], excluding
/// [revokedDeviceId] (empty for the initial founding at epoch 0).
///
/// One per epoch and rotating device, so two rotations to the same epoch made
/// concurrently on two devices both survive and every device judges both;
/// [DeviceRoster.reconcile] re-rotates if a revoked device is left holding a
/// usable wrap.
final class KeyRotation extends DeviceRosterEntry {
  /// Creates a rotation row, signed by [byDeviceId].
  const KeyRotation({
    required this.keyEpoch,
    required this.byDeviceId,
    required this.revokedDeviceId,
    required this.keyDigest,
    this.signature = const [],
  });

  /// The epoch this rotation produced.
  final int keyEpoch;

  /// The device that performed the rotation (and signed this row).
  final String byDeviceId;

  /// The device excluded by this rotation (`''` for founding).
  final String revokedDeviceId;

  /// A short non-secret digest of the new key, to spot competing rotations.
  final List<int> keyDigest;

  @override
  String get signedBy => byDeviceId;

  @override
  final List<int> signature;

  @override
  String get documentId => 'rotation:$keyEpoch:$byDeviceId';
}

/// Codec for the reserved [kDeviceCollection]. Rows are discriminated by a
/// `kind` field; byte fields are base64.
final Codec<DeviceRosterEntry> deviceRosterCodec = JsonCodec<DeviceRosterEntry>(
  idOf: (e) => e.documentId,
  toMap: (e) => switch (e) {
    DeviceRecord() => {
        'id': e.documentId,
        'kind': 'device',
        'deviceId': e.deviceId,
        'publicKey': base64.encode(e.publicKey),
        'label': e.label,
        'pairedAt': e.pairedAt.toUtc().toIso8601String(),
        'revoked': e.revoked,
        'signedBy': e.signedBy,
        'signature': base64.encode(e.signature),
      },
    WrappedGroupKey() => {
        'id': e.documentId,
        'kind': 'wrap',
        'deviceId': e.deviceId,
        'keyEpoch': e.keyEpoch,
        if (e.scheme.isNotEmpty) 'scheme': e.scheme,
        'wrappedBytes': base64.encode(e.wrappedBytes),
        'signedBy': e.signedBy,
        'signature': base64.encode(e.signature),
      },
    KemRecord() => {
        'id': e.documentId,
        'kind': 'kem',
        'deviceId': e.deviceId,
        'kemKey': base64.encode(e.kemKey),
        'signature': base64.encode(e.signature),
      },
    KeyRotation() => {
        'id': e.documentId,
        'kind': 'rotation',
        'keyEpoch': e.keyEpoch,
        'byDeviceId': e.byDeviceId,
        'revokedDeviceId': e.revokedDeviceId,
        'keyDigest': base64.encode(e.keyDigest),
        'signature': base64.encode(e.signature),
      },
  },
  fromMap: (m) => switch (m['kind']) {
    'device' => DeviceRecord(
        deviceId: m['deviceId'] as String,
        publicKey: base64.decode(m['publicKey'] as String),
        label: m['label'] as String,
        pairedAt: DateTime.parse(m['pairedAt'] as String),
        revoked: (m['revoked'] as bool?) ?? false,
        signedBy: (m['signedBy'] as String?) ?? '',
        signature: base64.decode((m['signature'] as String?) ?? ''),
      ),
    'wrap' => WrappedGroupKey(
        deviceId: m['deviceId'] as String,
        keyEpoch: (m['keyEpoch'] as num).toInt(),
        wrappedBytes: base64.decode(m['wrappedBytes'] as String),
        scheme: switch (m['scheme'] as String?) {
          null || '' => '',
          kWrapSchemeXWing => kWrapSchemeXWing,
          final other => throw FormatException('unknown wrap scheme: $other'),
        },
        signedBy: (m['signedBy'] as String?) ?? '',
        signature: base64.decode((m['signature'] as String?) ?? ''),
      ),
    'kem' => KemRecord(
        deviceId: m['deviceId'] as String,
        kemKey: base64.decode(m['kemKey'] as String),
        signature: base64.decode((m['signature'] as String?) ?? ''),
      ),
    'rotation' => KeyRotation(
        keyEpoch: (m['keyEpoch'] as num).toInt(),
        byDeviceId: m['byDeviceId'] as String,
        revokedDeviceId: m['revokedDeviceId'] as String,
        keyDigest: base64.decode(m['keyDigest'] as String),
        signature: base64.decode((m['signature'] as String?) ?? ''),
      ),
    final other =>
      throw FormatException('unknown device roster row kind: $other'),
  },
);

/// The rows of the roster that passed signature validation, plus the trust
/// state they were validated against.
class _RosterView {
  _RosterView({
    required this.records,
    required this.wraps,
    required this.revoked,
    required this.kemKeys,
  });

  /// The X-Wing key of each member that published a valid one.
  final Map<String, List<int>> kemKeys;

  /// One validated [DeviceRecord] per known device id.
  final Map<String, DeviceRecord> records;

  /// Validated wraps (signed by a known, non-revoked device).
  final List<WrappedGroupKey> wraps;

  /// Every device id revoked by a validated rotation row or record flag.
  final Set<String> revoked;
}

/// Orchestrates the reserved roster collection: resolves this device's group-key
/// state on open, and provides the founding / admit / revoke write paths.
///
/// ## Row authentication
///
/// Every row is Ed25519-signed by its writer and validated on every read:
///
/// - The **founder** is the device named by the self-signed `rotation:0` row;
///   its identity is pinned on first sight and never re-learned.
/// - A [DeviceRecord] counts only when signed by an already-known,
///   non-revoked device (the founder is the root; admission at pairing and
///   recovery creates the edges), and only when its device id is the
///   fingerprint of its public key. A known device's public key is pinned; a
///   record that changes it is ignored.
/// - A [KeyRotation] counts only when signed by a known, non-revoked device.
///   Rotations are judged in epoch order, and the trust graph is recomputed
///   after each revocation, so nothing a revoked device signed vouches for
///   anyone any more: it cannot rotate, admit, or re-admit itself under a
///   fresh id — even though it still holds the roster key — and a device it
///   introduced keeps its standing only once a non-revoked member has
///   re-signed it (the revoking device does so as part of [revoke]).
///   Revocation is monotone: once a device id is seen revoked it stays
///   revoked.
/// - A [WrappedGroupKey] is unwrapped only when signed by a known,
///   non-revoked device, so a key injected by an outsider or a revoked member
///   is never adopted.
///
/// The pinned trust state (founder, known device keys, revoked ids) is
/// local and monotone; [Database] persists it in the [KeyStore] so it
/// survives restarts. A device that first syncs a roster it has never seen
/// necessarily trusts the snapshot it receives (the same trust-on-first-use
/// as the pairing exchange that admitted it).
///
/// Not exported. [Database] owns one when an [Identity] is configured.
class DeviceRoster {
  /// Creates the orchestrator over the reserved roster [Collection].
  ///
  /// [pinBytes] restores previously persisted trust pins; [savePins] is called
  /// with the new encoding whenever the pins grow.
  DeviceRoster(
    this._collection,
    this._identity, {
    List<int>? pinBytes,
    Future<void> Function(List<int> bytes)? savePins,
  }) : _savePins = savePins {
    if (pinBytes != null) _loadPins(pinBytes);
  }

  final Collection<DeviceRosterEntry> _collection;
  final Identity _identity;
  final Future<void> Function(List<int> bytes)? _savePins;

  List<int>? _groupKey;
  int _epoch = 0;
  DeviceState _state = DeviceState.needsPairing;

  /// Monotone local trust pins: the founder, every known device's public key,
  /// and every revoked id. See the class docs.
  String? _founderId;
  final Map<String, List<int>> _known = {};
  final Set<String> _revoked = {};

  /// Memoised signature checks, keyed by payload ‖ signature ‖ signer key.
  /// Bounded: verification of hostile input must not grow memory (failures
  /// are cached too), so the oldest entry is evicted at the cap. The
  /// legitimate roster is far smaller than the cap.
  final Map<String, bool> _verifyCache = {};

  /// Upper bound on [_verifyCache] entries.
  static const int _verifyCacheCap = 512;

  /// Memoised X-Wing key checks, keyed by the key in base64. A check runs an
  /// ML-KEM encapsulation, and [_validate] runs on every hello. Bounded like
  /// [_verifyCache].
  final Map<String, bool> _kemKeyCache = {};

  Future<bool> _kemKeyIsValid(
      PostQuantumIdentity identity, List<int> key) async {
    final cacheKey = _b64(key);
    final cached = _kemKeyCache[cacheKey];
    if (cached != null) return cached;
    final ok = await identity.kemKeyIsValid(key);
    if (_kemKeyCache.length >= _verifyCacheCap) {
      _kemKeyCache.remove(_kemKeyCache.keys.first);
    }
    _kemKeyCache[cacheKey] = ok;
    return ok;
  }

  /// Completes when the roster collection's initial load has finished.
  Future<void> get ready => _collection.ready;

  /// The unwrapped group key, or `null` unless [state] is [DeviceState.ready].
  List<int>? get groupKey => _state == DeviceState.ready ? _groupKey : null;

  /// This device's current group-key state.
  DeviceState get state => _state;

  /// The key epoch this device currently holds.
  int get keyEpoch => _epoch;

  // ---------------------------------------------------------------------------
  // Row signatures

  static String _b64(List<int> bytes) => base64.encode(bytes);

  /// The canonical byte payload a row's signature covers.
  static List<int> _payload(DeviceRosterEntry row) {
    final fields = switch (row) {
      DeviceRecord() => [
          'passnote-roster-device-v1',
          row.deviceId,
          _b64(row.publicKey),
          row.label,
          row.pairedAt.toUtc().toIso8601String(),
          row.revoked.toString(),
          row.signedBy,
        ],
      // The tag puts the scheme under the signature: a row stripped of its
      // `scheme` field fails its check.
      WrappedGroupKey() => [
          row.isXWing ? 'passnote-roster-wrap-v2' : 'passnote-roster-wrap-v1',
          row.deviceId,
          row.keyEpoch.toString(),
          _b64(row.wrappedBytes),
          row.signedBy,
        ],
      KemRecord() => [
          'passnote-roster-kem-v1',
          row.deviceId,
          _b64(row.kemKey),
        ],
      KeyRotation() => [
          'passnote-roster-rotation-v1',
          row.keyEpoch.toString(),
          row.byDeviceId,
          row.revokedDeviceId,
          _b64(row.keyDigest),
        ],
    };
    return utf8.encode(fields.join('\x1F'));
  }

  /// Whether [row]'s signature verifies against [signerKey] (a
  /// [DevicePublicKey.toBytes] encoding). Memoised.
  Future<bool> _verifyRow(DeviceRosterEntry row, List<int> signerKey) async {
    if (row.signature.isEmpty || signerKey.length != 64) return false;
    final payload = _payload(row);
    final cacheKey = '${_b64(payload)}|${_b64(row.signature)}|'
        '${_b64(signerKey)}';
    final cached = _verifyCache[cacheKey];
    if (cached != null) return cached;
    final ok = await _identity.verify(
      payload,
      signature: row.signature,
      signer: DevicePublicKey.fromBytes(signerKey),
    );
    if (_verifyCache.length >= _verifyCacheCap) {
      _verifyCache.remove(_verifyCache.keys.first);
    }
    _verifyCache[cacheKey] = ok;
    return ok;
  }

  /// Writes [record] with this instance's fields signed by [signer]
  /// (defaults to this device).
  Future<DeviceRecord> _signRecord(
    DeviceRecord record, {
    Identity? signer,
  }) async {
    final identity = signer ?? _identity;
    final unsigned = DeviceRecord(
      deviceId: record.deviceId,
      publicKey: record.publicKey,
      label: record.label,
      pairedAt: record.pairedAt,
      revoked: record.revoked,
      signedBy: identity.deviceId,
    );
    return DeviceRecord(
      deviceId: unsigned.deviceId,
      publicKey: unsigned.publicKey,
      label: unsigned.label,
      pairedAt: unsigned.pairedAt,
      revoked: unsigned.revoked,
      signedBy: unsigned.signedBy,
      signature: await identity.sign(_payload(unsigned)),
    );
  }

  Future<WrappedGroupKey> _signWrap(
    WrappedGroupKey wrap, {
    Identity? signer,
  }) async {
    final identity = signer ?? _identity;
    final unsigned = WrappedGroupKey(
      deviceId: wrap.deviceId,
      keyEpoch: wrap.keyEpoch,
      wrappedBytes: wrap.wrappedBytes,
      scheme: wrap.scheme,
      signedBy: identity.deviceId,
    );
    return WrappedGroupKey(
      deviceId: unsigned.deviceId,
      keyEpoch: unsigned.keyEpoch,
      wrappedBytes: unsigned.wrappedBytes,
      scheme: unsigned.scheme,
      signedBy: unsigned.signedBy,
      signature: await identity.sign(_payload(unsigned)),
    );
  }

  Future<KeyRotation> _signRotation(KeyRotation rotation) async {
    return KeyRotation(
      keyEpoch: rotation.keyEpoch,
      byDeviceId: rotation.byDeviceId,
      revokedDeviceId: rotation.revokedDeviceId,
      keyDigest: rotation.keyDigest,
      signature: await _identity.sign(_payload(rotation)),
    );
  }

  // ---------------------------------------------------------------------------
  // Validation

  /// Whether [record]'s device id is the fingerprint of its public key, so an
  /// id cannot be claimed for a key it does not belong to.
  bool _idMatchesKey(DeviceRecord record) {
    try {
      return _identity
              .fingerprintOf(DevicePublicKey.fromBytes(record.publicKey)) ==
          record.deviceId;
    } on ArgumentError {
      return false;
    }
  }

  /// Validates the roster against the pinned trust state and returns only the
  /// rows that count. Grows the pins (monotone) and persists them when they
  /// changed.
  Future<_RosterView> _validate() async {
    // Row by row: a row this version cannot decode is skipped, not allowed to
    // make the whole roster unreadable.
    final rows = await _collection.allDecodable();
    final records = rows.whereType<DeviceRecord>().toList();
    final rotations = rows.whereType<KeyRotation>().toList()
      ..sort((a, b) {
        final byEpoch = a.keyEpoch.compareTo(b.keyEpoch);
        return byEpoch != 0 ? byEpoch : a.byDeviceId.compareTo(b.byDeviceId);
      });
    final wraps = rows.whereType<WrappedGroupKey>().toList();
    final kems = rows.whereType<KemRecord>().toList();

    final pinSnapshot = _pinFingerprint();

    // This device always knows its own identity.
    _known[_identity.deviceId] ??= (await _identity.publicKey).toBytes();

    // Pin the founder from the self-signed founding rotation, once.
    if (_founderId == null) {
      KeyRotation? rot0;
      for (final r in rotations) {
        if (r.keyEpoch == 0 && r.revokedDeviceId.isEmpty) {
          rot0 = r;
          break;
        }
      }
      if (rot0 != null) {
        DeviceRecord? founderRecord;
        for (final r in records) {
          if (r.deviceId == rot0.byDeviceId && r.signedBy == r.deviceId) {
            founderRecord = r;
          }
        }
        if (founderRecord != null &&
            _idMatchesKey(founderRecord) &&
            await _verifyRow(founderRecord, founderRecord.publicKey) &&
            await _verifyRow(rot0, founderRecord.publicKey)) {
          _founderId = founderRecord.deviceId;
          _known[founderRecord.deviceId] ??= founderRecord.publicKey;
        }
      }
    }

    // The devices this one already validated are the base of trust; every
    // other device is known only through a chain of records signed by known,
    // non-revoked devices. Recomputed after each revocation.
    final base = Map.of(_known);
    Future<Map<String, List<int>>> chainFromBase() async {
      final known = Map.of(base);
      var grew = true;
      while (grew) {
        grew = false;
        for (final rec in records) {
          if (known.containsKey(rec.deviceId)) continue;
          // A device may not introduce itself; only the pinned founder is
          // self-signed (validated above).
          if (rec.signedBy == rec.deviceId) continue;
          final signerKey = known[rec.signedBy];
          if (signerKey == null || _revoked.contains(rec.signedBy)) continue;
          if (!_idMatchesKey(rec)) continue;
          if (await _verifyRow(rec, signerKey)) {
            known[rec.deviceId] = List<int>.unmodifiable(rec.publicKey);
            grew = true;
          }
        }
      }
      return known;
    }

    var known = await chainFromBase();

    // Revocations, judged in epoch order. Each one takes effect before the
    // next is judged, and the chain is recomputed straight away, so a device
    // introduced by a now-revoked one cannot use its standing to sign a later
    // revocation. Both sets only move one way, so this terminates.
    var changed = true;
    while (changed) {
      changed = false;

      for (final rot in rotations) {
        if (rot.revokedDeviceId.isEmpty) continue;
        if (_revoked.contains(rot.revokedDeviceId)) continue;
        final signerKey = known[rot.byDeviceId];
        if (signerKey == null || _revoked.contains(rot.byDeviceId)) continue;
        if (await _verifyRow(rot, signerKey)) {
          _revoked.add(rot.revokedDeviceId);
          known = await chainFromBase();
          changed = true;
        }
      }

      for (final rec in records) {
        if (!rec.revoked || _revoked.contains(rec.deviceId)) continue;
        final knownKey = known[rec.deviceId];
        if (knownKey == null || !_sameKey(knownKey, rec.publicKey)) continue;
        final signerKey = known[rec.signedBy];
        if (signerKey == null || _revoked.contains(rec.signedBy)) continue;
        if (await _verifyRow(rec, signerKey)) {
          _revoked.add(rec.deviceId);
          known = await chainFromBase();
          changed = true;
        }
      }
    }
    _known.addAll(known);

    // Assemble the validated view. A record counts when its signer is a known,
    // non-revoked device — or when its signer has since been revoked but this
    // device had already validated the record's device before (a membership
    // that predates the revocation is not undone by it).
    final validRecords = <String, DeviceRecord>{};
    for (final rec in records) {
      final knownKey = known[rec.deviceId];
      if (knownKey == null || !_sameKey(knownKey, rec.publicKey)) continue;
      if (!_idMatchesKey(rec)) continue;
      final signerKey = known[rec.signedBy];
      if (signerKey == null) continue;
      if (_revoked.contains(rec.signedBy) &&
          rec.signedBy != rec.deviceId &&
          !base.containsKey(rec.deviceId)) {
        continue;
      }
      if (await _verifyRow(rec, signerKey)) validRecords[rec.deviceId] = rec;
    }
    final validWraps = <WrappedGroupKey>[];
    for (final wrap in wraps) {
      final signerKey = known[wrap.signedBy];
      if (signerKey == null || _revoked.contains(wrap.signedBy)) continue;
      if (await _verifyRow(wrap, signerKey)) validWraps.add(wrap);
    }
    // An X-Wing key counts when its own device, a member in good standing,
    // signed it.
    final kemKeys = <String, List<int>>{};
    final identity = _identity;
    if (identity is PostQuantumIdentity) {
      for (final kem in kems) {
        final record = validRecords[kem.deviceId];
        if (record == null || _revoked.contains(kem.deviceId)) continue;
        if (!await _kemKeyIsValid(identity, kem.kemKey)) continue;
        if (await _verifyRow(kem, record.publicKey)) {
          kemKeys[kem.deviceId] = kem.kemKey;
        }
      }
    }

    if (_pinFingerprint() != pinSnapshot) await _persistPins();

    return _RosterView(
      records: validRecords,
      wraps: validWraps,
      revoked: Set.unmodifiable(_revoked),
      kemKeys: kemKeys,
    );
  }

  String _pinFingerprint() =>
      '${_founderId ?? ''}|${_known.keys.toList()..sort()}|'
      '${_revoked.toList()..sort()}';

  Future<void> _persistPins() async {
    final save = _savePins;
    if (save == null) return;
    await save(_encodePins());
  }

  List<int> _encodePins() => utf8.encode(jsonEncode({
        'founder': _founderId,
        'known': {for (final e in _known.entries) e.key: _b64(e.value)},
        'revoked': _revoked.toList()..sort(),
      }));

  /// The trust pins, validated against the current roster first, in the
  /// encoding [DeviceRoster.new] restores. A sponsor hands them to the device
  /// it admits so that device starts from the sponsor's trust state.
  Future<List<int>> exportPins() async {
    await _validate();
    return _encodePins();
  }

  /// Restores persisted pins. Throws [RosterPinsCorruptException] when they
  /// cannot be read: falling back to trust-on-first-use would let whoever
  /// syncs next rewrite this device's view of the membership.
  void _loadPins(List<int> bytes) {
    try {
      final map = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final founder = map['founder'] as String?;
      final known = {
        for (final e in (map['known'] as Map<String, dynamic>).entries)
          e.key: base64.decode(e.value as String),
      };
      final revoked = (map['revoked'] as List).cast<String>().toSet();
      _founderId = founder;
      _known.addAll(known);
      _revoked.addAll(revoked);
    } catch (_) {
      throw const RosterPinsCorruptException();
    }
  }

  // ---------------------------------------------------------------------------
  // Reads

  /// The roster's validated device records, oldest first.
  Future<List<DeviceRecord>> listDevices() async {
    final view = await _validate();
    return view.records.values.toList()
      ..sort((a, b) => a.pairedAt.compareTo(b.pairedAt));
  }

  /// The validated roster as [DeviceInfo], oldest first, with revocation
  /// resolved from both rotation records and record flags.
  Future<List<DeviceInfo>> devices() async {
    final view = await _validate();
    final myId = _identity.deviceId;
    return [
      for (final d
          in view.records.values.toList()
            ..sort((a, b) => a.pairedAt.compareTo(b.pairedAt)))
        DeviceInfo(
          id: d.deviceId,
          label: d.label,
          pairedAt: d.pairedAt,
          revoked: d.revoked || view.revoked.contains(d.deviceId),
          isThisDevice: d.deviceId == myId,
        ),
    ];
  }

  /// The public identity of [deviceId] when it is a validated, non-revoked
  /// roster member, else `null`. Sessions are only ever opened with devices
  /// this returns a key for.
  Future<DevicePublicKey?> memberKey(String deviceId) async {
    final view = await _validate();
    if (view.revoked.contains(deviceId)) return null;
    final record = view.records[deviceId];
    if (record == null) return null;
    return DevicePublicKey.fromBytes(record.publicKey);
  }

  /// The group keys of epochs before the current one that this device holds
  /// a wrap for, newest first. A store that was not open during a rotation is
  /// still under one of them.
  Future<List<List<int>>> earlierGroupKeys() async {
    final view = await _validate();
    final myId = _identity.deviceId;
    final mine = view.wraps
        .where((w) => w.deviceId == myId && w.keyEpoch < _epoch)
        .toList()
      ..sort((a, b) => b.keyEpoch.compareTo(a.keyEpoch));
    final keys = <List<int>>[];
    for (final wrap in mine) {
      try {
        keys.add(await _open(_identity, wrap));
      } catch (_) {
        // A wrap this device cannot open helps nothing here.
      }
    }
    return keys;
  }

  /// The X-Wing key of [deviceId] when it is a validated, non-revoked member
  /// that published a valid one.
  Future<List<int>?> memberKemKey(String deviceId) async =>
      (await _validate()).kemKeys[deviceId];

  /// How far this database has moved to post-quantum key exchange.
  Future<PostQuantumStatus> postQuantumStatus() async =>
      _statusOf(await _validate());

  PostQuantumStatus _statusOf(_RosterView view) {
    final without = <String>[];
    final classical = <String>[];
    for (final id in view.records.keys) {
      if (view.revoked.contains(id)) continue;
      if (!view.kemKeys.containsKey(id)) without.add(id);
      if (view.wraps
          .any((w) => w.deviceId == id && w.keyEpoch == _epoch && !w.isXWing)) {
        classical.add(id);
      }
    }
    return PostQuantumStatus(
      keyEpoch: _epoch,
      membersWithoutKemKey: without,
      membersWithClassicalWrap: classical,
    );
  }

  /// Opens [wrap] with [identity], by its scheme.
  static Future<List<int>> _open(Identity identity, WrappedGroupKey wrap) {
    if (!wrap.isXWing) {
      return identity.unwrap(WrappedKey.fromBytes(wrap.wrappedBytes));
    }
    if (identity is! PostQuantumIdentity) {
      throw StateError('an X-Wing wrap needs an identity with an X-Wing key');
    }
    return identity.unwrapKem(wrap.wrappedBytes);
  }

  /// `true` while no device has founded the group key yet (no validated wrap
  /// exists).
  Future<bool> get isUnfounded async {
    final view = await _validate();
    return view.wraps.isEmpty;
  }

  /// Filters an inbound roster [changeset] down to the rows this device will
  /// accept, so junk written by a non-member is never persisted or merged.
  /// A revoked device still holds the roster key and can send frames; without
  /// this gate its rows would occupy disk on every peer forever, since roster
  /// rows are live records that compaction never reclaims.
  ///
  /// Admission is per document (a document's existence register and value
  /// record always travel in the same frame):
  ///
  /// - Tombstones are dropped. No roster row is ever legitimately deleted
  ///   (rename and revocation overwrite rows), and accepting a deletion would
  ///   let any roster-key holder erase membership state.
  /// - A row is admitted when its writer is a known, non-revoked member and
  ///   its signature verifies — the same rule reads apply. A [DeviceRecord]
  ///   admitted this way makes its device known for the rest of the
  ///   changeset, so a sponsor's admission and the new device's first rows
  ///   can share a frame.
  /// - Until this device has pinned a founder (its own first sight of a
  ///   roster), everything is admitted: the trust-on-first-use window that
  ///   pairing already implies. Read-time validation still governs what is
  ///   acted on.
  ///
  /// A dropped row whose signer this device merely has not learned yet is not
  /// lost: range reconciliation re-offers it until its chain has arrived.
  Future<CrdtChangeset> vetInbound(CrdtChangeset changeset) async {
    if (_founderId == null) return _decodableOnly(changeset);

    final out = <String, List<Map<String, Object?>>>{};
    for (final entry in changeset.entries) {
      // Group records by document id; keys are `docId` (existence register)
      // and `docId\x1F` (the whole-document value record).
      final byDoc = <String, List<Map<String, Object?>>>{};
      for (final record in entry.value) {
        final key = record['key'] as String;
        final sep = key.indexOf('\x1F');
        final docId = sep < 0 ? key : key.substring(0, sep);
        (byDoc[docId] ??= []).add(record);
      }

      // Rows admitted so far this changeset can vouch for later ones (the
      // sponsor's DeviceRecord for a new device arrives alongside rows that
      // device signed). Retry only the groups waiting on a newly known
      // signer, so hostile input costs one verification per row.
      final known = {..._known};
      final admitted = <List<Map<String, Object?>>>[];
      final waiting = <String, List<(String, DeviceRosterEntry)>>{};

      Future<void> admitChain(String signerId) async {
        final queue = [signerId];
        while (queue.isNotEmpty) {
          final retries = waiting.remove(queue.removeLast()) ?? const [];
          for (final (docId, row) in retries) {
            final signerKey = known[row.signedBy];
            if (signerKey == null || _revoked.contains(row.signedBy)) continue;
            if (row is DeviceRecord && !_idMatchesKey(row)) continue;
            if (!await _verifyRow(row, signerKey)) continue;
            admitted.add(byDoc[docId]!);
            if (row is DeviceRecord && !known.containsKey(row.deviceId)) {
              known[row.deviceId] = row.publicKey;
              queue.add(row.deviceId);
            }
          }
        }
      }

      for (final group in byDoc.entries) {
        // Tombstones and rows without a decodable value record are refused.
        if (group.value.any((r) => r['is_deleted'] == true)) continue;
        Map<String, Object?>? valueRecord;
        for (final r in group.value) {
          if ((r['key'] as String).contains('\x1F')) valueRecord = r;
        }
        if (valueRecord == null) continue;
        final DeviceRosterEntry row;
        try {
          row = deviceRosterCodec.fromMap(
            (valueRecord['value'] as Map).cast<String, dynamic>(),
          );
        } catch (_) {
          continue;
        }
        if (row.signature.isEmpty) continue;
        final signerKey = known[row.signedBy];
        if (signerKey == null) {
          // The signer may become known later in this changeset.
          (waiting[row.signedBy] ??= []).add((group.key, row));
          continue;
        }
        if (_revoked.contains(row.signedBy)) continue;
        if (row is DeviceRecord && !_idMatchesKey(row)) continue;
        if (!await _verifyRow(row, signerKey)) continue;
        admitted.add(group.value);
        if (row is DeviceRecord && !known.containsKey(row.deviceId)) {
          known[row.deviceId] = row.publicKey;
          await admitChain(row.deviceId);
        }
      }

      out[entry.key] = [for (final group in admitted) ...group];
    }
    return out;
  }

  /// [changeset] without documents whose value record does not decode as a
  /// roster row: before a founder is pinned nothing else is checked, and an
  /// undecodable row has no business in storage either way.
  static CrdtChangeset _decodableOnly(CrdtChangeset changeset) => {
        for (final entry in changeset.entries)
          entry.key: () {
            final byDoc = <String, List<Map<String, Object?>>>{};
            for (final record in entry.value) {
              final key = record['key'] as String;
              final sep = key.indexOf('\x1F');
              (byDoc[sep < 0 ? key : key.substring(0, sep)] ??= []).add(record);
            }
            return [
              for (final group in byDoc.values)
                if (group
                        .every((r) => !(r['key'] as String).contains('\x1F')) ||
                    group.any((r) =>
                        (r['key'] as String).contains('\x1F') &&
                        r['is_deleted'] != true &&
                        _decodes(r['value'])))
                  ...group,
            ];
          }(),
      };

  static bool _decodes(Object? value) {
    if (value is! Map) return false;
    try {
      deviceRosterCodec.fromMap(value.cast<String, dynamic>());
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Re-reads the roster and recomputes [state] / [groupKey]. Returns the new
  /// state. Call after sync has delivered roster rows from a peer.
  Future<DeviceState> resolve() async {
    await _collection.ready;
    final view = await _validate();
    final myId = _identity.deviceId;

    if (view.revoked.contains(myId)) {
      _groupKey = null;
      return _state = DeviceState.revoked;
    }

    final myWraps = view.wraps.where((w) => w.deviceId == myId).toList()
      ..sort((a, b) => a.keyEpoch.compareTo(b.keyEpoch));
    if (myWraps.isEmpty) {
      _groupKey = null;
      return _state = DeviceState.needsPairing;
    }

    final latest = myWraps.last;
    _groupKey = await _open(_identity, latest);
    _epoch = latest.keyEpoch;
    return _state = DeviceState.ready;
  }

  /// After a roster merge, adopt a newer group key this device now has a wrap
  /// for, and — if a revoked device still holds a usable wrap at the live epoch
  /// (which happens when two revocations raced) — perform one more rotation to
  /// close that gap. Only the lowest-id non-revoked device re-rotates, so the
  /// process is deterministic and terminates. The elected rotator also
  /// rotates once every member has an X-Wing key but an X25519 wrap still
  /// carries the live key, which completes the move to post-quantum key
  /// exchange.
  ///
  /// Returns the new group key when it changed, else `null`.
  Future<List<int>?> reconcile() async {
    if (_state == DeviceState.revoked) return null;
    final before = _groupKey;
    await resolve();
    if (_state != DeviceState.ready) {
      return _sameKey(before, _groupKey) ? null : _groupKey;
    }

    final view = await _validate();
    final leakers = view.wraps
        .where((w) => w.keyEpoch == _epoch && view.revoked.contains(w.deviceId))
        .map((w) => w.deviceId)
        .toSet();
    final status = _statusOf(view);
    final upgrade = status.membersWithoutKemKey.isEmpty &&
        status.membersWithClassicalWrap.isNotEmpty &&
        await KemRecord.ownOf(_identity) != null;
    if ((leakers.isNotEmpty || upgrade) && _isElectedRotator(view)) {
      await _rotateExcluding(view);
    }
    return _sameKey(before, _groupKey) ? null : _groupKey;
  }

  // ---------------------------------------------------------------------------
  // Writes

  /// Generates the group key for a brand-new database and seals it to this
  /// device at epoch 0, writing the self-signed founding rotation row that
  /// roots the roster's trust chain. Throws [StateError] if the roster already
  /// carries a wrap (another device founded it — pair instead).
  Future<void> found({required String label}) async {
    if (!await isUnfounded) {
      throw StateError(
        'This database already has a group key. Pair this device instead of '
        'founding a new group.',
      );
    }
    final me = await _identity.publicKey;
    final groupKey = _randomKey();
    await _collection.put(await _signRotation(KeyRotation(
      keyEpoch: 0,
      byDeviceId: _identity.deviceId,
      revokedDeviceId: '',
      keyDigest: _digest8(groupKey),
    )));
    final myKem = await KemRecord.ownOf(_identity);
    if (myKem != null) await _collection.put(myKem);
    await _writeWrap(
      publicKey: me,
      kemKey: myKem?.kemKey,
      deviceId: _identity.deviceId,
      label: label,
      groupKey: groupKey,
      epoch: 0,
    );
    _founderId ??= _identity.deviceId;
    _known[_identity.deviceId] ??= me.toBytes();
    await _persistPins();
    _groupKey = groupKey;
    _epoch = 0;
    _state = DeviceState.ready;
  }

  /// Adds [peer] to the roster and seals the current group key to it. Callable
  /// only from [DeviceState.ready]. Used by the pairing flow once a new device
  /// has been authenticated.
  ///
  /// With [kem], the peer's X-Wing key signed by the peer, the roster gets the
  /// peer's `kem` row and the wrap is an X-Wing wrap. A [kem] that does not
  /// verify is left out.
  Future<void> admit(
    DevicePublicKey peer, {
    required String label,
    KemRecord? kem,
  }) async {
    final key = groupKey;
    if (key == null) {
      throw StateError('This device does not hold the group key.');
    }
    final deviceId = _identity.fingerprintOf(peer);
    List<int>? kemKey;
    if (kem != null && await kem.verifies(_identity, peer)) {
      await _collection.put(kem);
      kemKey = kem.kemKey;
    } else {
      kemKey = (await _validate()).kemKeys[deviceId];
    }
    await _writeWrap(
      publicKey: peer,
      kemKey: kemKey,
      deviceId: deviceId,
      label: label,
      groupKey: key,
      epoch: _epoch,
    );
  }

  /// Recovers membership through [recovery], a virtual device derived from a
  /// recovery phrase: unwraps the latest group-key wrap sealed to it, adopts
  /// the key, and admits this physical device to the roster as [label]. The
  /// new device's rows are signed by [recovery], which is a roster member, so
  /// peers accept them.
  ///
  /// Returns `false` when the roster holds no wrap for [recovery] yet (rows
  /// may still be syncing in — retry after more sync). Throws [StateError]
  /// when [recovery]'s roster entry has been revoked: a withdrawn phrase must
  /// not regain access.
  Future<bool> adoptVia(Identity recovery, {required String label}) async {
    final view = await _validate();
    final recoveryId = recovery.deviceId;
    if (view.revoked.contains(recoveryId)) {
      throw StateError(
        'This recovery phrase has been revoked and can no longer restore '
        'access.',
      );
    }
    final wraps = view.wraps.where((w) => w.deviceId == recoveryId).toList()
      ..sort((a, b) => a.keyEpoch.compareTo(b.keyEpoch));
    if (wraps.isEmpty) return false;

    final latest = wraps.last;
    final groupKey = await _open(recovery, latest);
    _groupKey = groupKey;
    _epoch = latest.keyEpoch;
    _state = DeviceState.ready;

    final myKem = await KemRecord.ownOf(_identity);
    if (myKem != null) await _collection.put(myKem);
    await _writeWrap(
      publicKey: await _identity.publicKey,
      kemKey: myKem?.kemKey,
      deviceId: _identity.deviceId,
      label: label,
      groupKey: groupKey,
      epoch: latest.keyEpoch,
      signer: recovery,
    );
    return true;
  }

  /// Revokes [deviceId]: rotates the group key to the next epoch, seals it to
  /// every non-revoked device except [deviceId], and marks [deviceId] revoked.
  /// Returns the new group key.
  ///
  /// Callable only from [DeviceState.ready].
  Future<List<int>> revoke(String deviceId) async {
    if (_state != DeviceState.ready) {
      throw StateError('This device does not hold the group key.');
    }
    final view = await _validate();
    if (!view.records.containsKey(deviceId)) {
      throw StateError('No device "$deviceId" in the roster.');
    }
    _revoked.add(deviceId);
    await _persistPins();
    await _rotateExcluding(view, newlyRevoked: deviceId);
    return _groupKey!;
  }

  /// Writes this device's `kem` row when the roster lacks it or holds another
  /// key, and this device is a member in good standing. Returns whether it
  /// wrote.
  Future<bool> publishKemKey() async {
    if (_state != DeviceState.ready) return false;
    final record = await KemRecord.ownOf(_identity);
    if (record == null) return false;
    final view = await _validate();
    if (!view.records.containsKey(record.deviceId)) return false;
    final current = view.kemKeys[record.deviceId];
    if (current != null && _sameKey(current, record.kemKey)) return false;
    await _collection.put(record);
    return true;
  }

  /// Rotates the group key to the next epoch without a revocation, and seals
  /// it to every member, with X-Wing where the member has a key. Returns the
  /// new key.
  Future<List<int>> rotate() async {
    if (_state != DeviceState.ready) {
      throw StateError('This device does not hold the group key.');
    }
    await _rotateExcluding(await _validate());
    return _groupKey!;
  }

  /// Changes the label on [deviceId]'s roster record, re-signing it as this
  /// device.
  Future<void> rename(String deviceId, String label) async {
    final view = await _validate();
    final record = view.records[deviceId];
    if (record == null) {
      throw StateError('No device "$deviceId" in the roster.');
    }
    await _collection.put(await _signRecord(record.copyWith(label: label)));
  }

  /// True when this device should be the one to re-rotate: the lowest device id
  /// among the non-revoked devices.
  bool _isElectedRotator(_RosterView view) {
    final active = view.records.keys
        .where((id) => !view.revoked.contains(id))
        .toList()
      ..sort();
    return active.isNotEmpty && active.first == _identity.deviceId;
  }

  /// Rotates to `_epoch + 1`: fresh key, one wrap per validated non-revoked
  /// device, one [KeyRotation] record, and the [DeviceRecord] flag for
  /// [newlyRevoked]. Only records that passed signature validation receive a
  /// wrap, so a forged roster entry never obtains a rotated key.
  Future<void> _rotateExcluding(
    _RosterView view, {
    String? newlyRevoked,
  }) async {
    final nextEpoch = _epoch + 1;
    final newKey = _randomKey();

    for (final device in view.records.values) {
      if (view.revoked.contains(device.deviceId)) continue;
      if (device.deviceId == newlyRevoked) continue;
      await _collection.put(await _sealedWrap(
        publicKey: DevicePublicKey.fromBytes(device.publicKey),
        kemKey: view.kemKeys[device.deviceId],
        deviceId: device.deviceId,
        groupKey: newKey,
        epoch: nextEpoch,
      ));
    }
    await _collection.put(await _signRotation(KeyRotation(
      keyEpoch: nextEpoch,
      byDeviceId: _identity.deviceId,
      revokedDeviceId: newlyRevoked ?? '',
      keyDigest: _digest8(newKey),
    )));
    if (newlyRevoked != null) {
      final record = view.records[newlyRevoked];
      if (record != null) {
        await _collection.put(
          await _signRecord(record.copyWith(revoked: true)),
        );
      }
      // Whatever the revoked device signed stops vouching for anyone. Re-sign
      // the records it last wrote for devices still in good standing, so
      // their membership rests on this device instead.
      for (final other in view.records.values) {
        if (other.signedBy != newlyRevoked) continue;
        if (other.deviceId == newlyRevoked) continue;
        if (view.revoked.contains(other.deviceId)) continue;
        await _collection.put(await _signRecord(other));
      }
    }

    _groupKey = newKey;
    _epoch = nextEpoch;
    _state = DeviceState.ready;
  }

  static bool _sameKey(List<int>? a, List<int>? b) {
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static List<int> _digest8(List<int> key) {
    var h = 0x811c9dc5;
    for (final b in key) {
      h = ((h ^ b) * 0x01000193) & 0xffffffff;
    }
    return [
      for (var i = 0; i < 8; i++) (h >> ((i % 4) * 8)) & 0xff,
    ];
  }

  /// The signed wrap row of [groupKey] for one device: an X-Wing wrap with
  /// [kemKey], else an X25519 wrap.
  Future<WrappedGroupKey> _sealedWrap({
    required DevicePublicKey publicKey,
    required List<int>? kemKey,
    required String deviceId,
    required List<int> groupKey,
    required int epoch,
    Identity? signer,
  }) async {
    final sealing = signer ?? _identity;
    final WrappedGroupKey wrap;
    if (kemKey != null) {
      if (sealing is! PostQuantumIdentity) {
        throw StateError('an X-Wing wrap needs an identity with an X-Wing key');
      }
      wrap = WrappedGroupKey(
        deviceId: deviceId,
        keyEpoch: epoch,
        wrappedBytes: await sealing.wrapForKem(publicKey, kemKey, groupKey),
        scheme: kWrapSchemeXWing,
      );
    } else {
      wrap = WrappedGroupKey(
        deviceId: deviceId,
        keyEpoch: epoch,
        wrappedBytes: (await sealing.wrapFor(publicKey, groupKey)).toBytes(),
      );
    }
    return _signWrap(wrap, signer: signer);
  }

  Future<void> _writeWrap({
    required DevicePublicKey publicKey,
    required List<int>? kemKey,
    required String deviceId,
    required String label,
    required List<int> groupKey,
    required int epoch,
    Identity? signer,
  }) async {
    await _collection.put(await _sealedWrap(
      publicKey: publicKey,
      kemKey: kemKey,
      deviceId: deviceId,
      groupKey: groupKey,
      epoch: epoch,
      signer: signer,
    ));
    await _collection.put(
      await _signRecord(
        DeviceRecord(
          deviceId: deviceId,
          publicKey: publicKey.toBytes(),
          label: label,
          pairedAt: DateTime.now().toUtc(),
        ),
        signer: signer,
      ),
    );
  }

  static List<int> _randomKey() {
    final rng = Random.secure();
    return List<int>.generate(32, (_) => rng.nextInt(256));
  }
}
