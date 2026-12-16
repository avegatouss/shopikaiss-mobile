import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pinenacl/ed25519.dart' as ed;
import 'package:pinenacl/x25519.dart' as x;

import 'canonical_json.dart';
import 'v2_engine.dart';
import 'v2_store.dart';
import 'v2_transport.dart';

/// Copie chiffrée du poste (contrat v2 § 13, format `sk-copie-1`, capacité `copie.chiffree`) côté téléphone :
/// toutes les opérations de l'époque, signées par l'appareil (Ed25519), scellées pour le serveur (X25519, sealed box).
/// Le poste ne détient que la clé publique du serveur : ni la caissière ni le téléphone ne peuvent relire la copie.
/// Même archive et même enveloppe que la copie Windows de C (`windows/host/encrypted_copy.dart`), en Dart pur
/// (pinenacl) : aucune bibliothèque native à compiler pour Android. La graine de signature reste dans la base privée
/// de l'application, comme le jeton de l'appareil.
class EncryptedCopy {
  EncryptedCopy(this.engine, {Uint8List Function(int length)? random}) : _random = random ?? _secureBytes;

  final V2Engine engine;
  final Uint8List Function(int length) _random;
  Future<void> _keyQueue = Future.value();

  static const format = 'sk-copie-1';

  /// Au-delà, la copie est refusée plutôt que de saturer la mémoire du téléphone.
  static const maxOperations = 200000;

  Future<(String, String)?> _scope() async {
    final raw = await engine.v2.read(V2Keys.device);
    final epoch = await engine.v2.read(V2Keys.epoch);
    if (raw == null || epoch == null) return null;
    return ('${(jsonDecode(raw) as Map)['uuid']}', epoch);
  }

  /// Bloc `copie` de GET /etat, gardé par appareil et époque pour exporter hors connexion.
  Future<void> rememberServerKey(Object? value) async {
    if (value is! Map || engine.v2.validator.validate(value, r'copie.json#/$defs/cle_serveur').isNotEmpty) return;
    final scope = await _scope();
    if (scope == null) return;
    await engine.v2.write('copie.serveur.${scope.$1}.${scope.$2}', jsonEncode(value));
  }

  /// Clé du serveur et identité de l'entreprise : celles de l'état courant, sinon les dernières reçues.
  Future<Map<String, dynamic>?> serverBlock() async {
    final scope = await _scope();
    if (scope == null) return null;
    final state = jsonDecode(await engine.v2.read(V2Keys.serverState) ?? '{}') as Map;
    final cached = await engine.v2.read('copie.serveur.${scope.$1}.${scope.$2}');
    final value = state['copie'] ?? (cached == null ? null : jsonDecode(cached));
    if (value is! Map || engine.v2.validator.validate(value, r'copie.json#/$defs/cle_serveur').isNotEmpty) return null;
    return Map<String, dynamic>.from(value);
  }

  /// Clé publique Ed25519 de l'appareil (base64), créée au premier appel pour cette époque ; null avant l'appairage.
  /// Verrou propre : l'appel vient du transport, parfois pendant une synchronisation déjà en cours.
  Future<String?> publicKey() {
    final run = _keyQueue.then((_) async {
      final seed = await _seed(create: true);
      return seed == null ? null : base64Encode(ed.SigningKey.fromSeed(seed).verifyKey.asTypedList);
    });
    _keyQueue = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  Future<Uint8List?> _seed({required bool create}) async {
    final scope = await _scope();
    if (scope == null) return null;
    final name = 'copie.cle.${scope.$1}.${scope.$2}';
    final stored = await engine.v2.read(name);
    if (stored != null) return base64Decode(stored);
    if (!create) return null;
    final seed = _random(ed.SigningKey.seedSize);
    await engine.v2.write(name, base64Encode(seed));
    return seed;
  }

  /// Fichier `.skc` prêt à écrire : nom, contenu JSON de l'enveloppe, et ce qu'il contient.
  Future<CopyFile> build() async {
    final copy = await serverBlock();
    if (copy == null) {
      throw const CopyFailure('Connectez ce téléphone une première fois pour recevoir la clé de copie de la boutique.');
    }
    if (copy['entreprise_uuid'] == null) {
      throw const CopyFailure('La boutique n’a pas encore transmis son identité : mettez le serveur à jour, rien n’est perdu.');
    }
    final serverKey = base64Decode(copy['cle_publique'] as String);
    if (serverKey.length != 32 || sha256.convert(serverKey).toString().substring(0, 16) != copy['cle_id']) {
      throw const CopyFailure('Clé de copie de la boutique invalide.');
    }
    final seed = await _seed(create: false);
    if (seed == null) throw const CopyFailure('Clé de signature absente : synchronisez le téléphone une fois.');

    final (archive, count, unsent) = await engine.serialized(() async {
      final device = jsonDecode(await engine.v2.read(V2Keys.device) ?? '{}') as Map;
      final epoch = int.parse((await engine.v2.read(V2Keys.epoch))!);
      final rows = await engine.v2.db.query('v2_operations', where: 'epoque = ?', whereArgs: [epoch], orderBy: 'sequence');
      if (rows.length > maxOperations) throw const CopyFailure('Copie trop volumineuse : contactez le responsable.');
      final stats = await engine.v2.queueStats();
      final sent = await engine.v2.db.rawQuery(
        'SELECT MAX(envoyee_le) AS le FROM v2_operations WHERE etat NOT IN (?, ?, ?)',
        [V2OperationState.toSend, V2OperationState.sendUnknown, V2OperationState.rejected],
      );
      final errorRaw = await engine.v2.read('v2.derniere_erreur_sync');
      final error = errorRaw == null ? null : '${(jsonDecode(errorRaw) as Map)['message']}';
      final lastSent = sent.first['le'] == null ? null : DateTime.parse(sent.first['le'] as String).toUtc();
      final archive = <String, dynamic>{
        'format': format,
        'boutique_uuid': device['boutique_uuid'],
        'terminal_uuid': device['terminal_uuid'],
        'appareil': {'uuid': device['uuid'], 'epoque': epoch},
        'cree_le': _second(engine.now),
        'sequences': {'de': 1, 'a': int.parse(await engine.v2.read(V2Keys.nextSequence) ?? '1') - 1},
        'operations': [for (final row in rows) jsonDecode(row['operation'] as String)],
        'etat_local': {
          'file': stats,
          'sessions_ouvertes': [for (final s in await engine.localSessions()) if (!s.closed) s.uuid],
          'dernier_envoi_le': lastSent == null ? null : _second(lastSent),
          'derniere_erreur': error?.substring(0, error.length.clamp(0, 500)),
        },
      };
      return (archive, rows.length, stats['non_envoyees'] as int);
    });
    archive['signature'] = signCopyArchive(archive, seed);
    if (engine.v2.validator.validate(archive, r'copie.json#/$defs/archive').isNotEmpty) {
      throw const CopyFailure('La copie locale est incomplète : aucun fichier n’a été écrit.');
    }
    final envelope = <String, dynamic>{
      'format': format,
      'entreprise_uuid': copy['entreprise_uuid'],
      'boutique_uuid': archive['boutique_uuid'],
      'terminal_uuid': archive['terminal_uuid'],
      'appareil_uuid': (archive['appareil'] as Map)['uuid'],
      'cree_le': archive['cree_le'],
      'cle_serveur': copy['cle_id'],
      'chiffre': base64Encode(sealCopyArchive(archive, serverKey)),
    };
    if (engine.v2.validator.validate(envelope, r'copie.json#/$defs/enveloppe').isNotEmpty) {
      throw const CopyFailure('Identité du téléphone incomplète : aucun fichier n’a été écrit.');
    }
    final stamp = engine.now.toUtc().toIso8601String().replaceAll(RegExp('[^0-9]'), '').substring(0, 12);
    return CopyFile('ShopiKaiss-${envelope['terminal_uuid']}-$stamp.skc', jsonEncode(envelope), operations: count, unsent: unsent);
  }

  static String _second(DateTime at) => '${at.toUtc().toIso8601String().substring(0, 19)}Z';

  static Uint8List _secureBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);
  }
}

/// Signature Ed25519 de l'appareil (base64) sur le SHA-256 de l'archive sans `signature`, en SK-JCS-1.
String signCopyArchive(Map<String, dynamic> archive, Uint8List seed) {
  final digest = sha256.convert(utf8.encode(CanonicalJson.encode({...archive}..remove('signature')))).bytes;
  return base64Encode(ed.SigningKey.fromSeed(seed).sign(Uint8List.fromList(digest)).signature.asTypedList);
}

/// `crypto_box_seal(gzip(archive JSON), clé publique X25519 du serveur)`.
Uint8List sealCopyArchive(Map<String, dynamic> archive, Uint8List serverKey) =>
    x.SealedBox(x.PublicKey(serverKey)).encrypt(Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(archive)))));

class CopyFile {
  const CopyFile(this.name, this.content, {required this.operations, required this.unsent});

  final String name;
  final String content;
  final int operations;
  final int unsent;

  Uint8List get bytes => Uint8List.fromList(utf8.encode(content));
}

class CopyFailure implements Exception {
  const CopyFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Négociation de la copie sur GET /etat : annonce `copie.chiffree` et la clé publique de signature, puis garde le
/// bloc `copie` rendu. Ne touche ni aux opérations ni aux reprises ; un échec de clé n'empêche jamais l'appel.
class CopyTransport implements V2Transport {
  CopyTransport(this.inner);

  final V2Transport inner;
  Future<String?> Function()? signatureKey;
  Future<void> Function(Object?)? remember;

  @override
  Future<V2Response> send(String method, String apiBase, String path,
      {Map<String, String> headers = const {}, Object? body, Duration? timeout}) async {
    if (method == 'GET' && path == '/etat' && signatureKey != null) {
      try {
        final key = await signatureKey!();
        if (key != null) {
          final announced = headers['X-Caisse-Capacites'];
          headers = {
            ...headers,
            'X-Caisse-Capacites': announced == null || announced.isEmpty ? 'copie.chiffree' : '$announced,copie.chiffree',
            'X-Caisse-Cle-Signature': key,
          };
        }
      } catch (_) {
        // Clé indisponible : l'état est demandé sans la copie.
      }
    }
    final response = await inner.send(method, apiBase, path, headers: headers, body: body, timeout: timeout);
    if (path == '/etat' && response.ok && response.body is Map) {
      try {
        await remember?.call((response.body as Map)['copie']);
      } catch (_) {
        // Le bloc sera repris au prochain état.
      }
    }
    return response;
  }

  @override
  Future<V2Response> fetchBytes(String apiBase, String path, {Map<String, String> headers = const {}, Duration? timeout}) =>
      inner.fetchBytes(apiBase, path, headers: headers, timeout: timeout);
}
