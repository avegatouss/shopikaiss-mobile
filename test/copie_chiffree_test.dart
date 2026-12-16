import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pinenacl/ed25519.dart' as ed;
import 'package:pinenacl/x25519.dart' as x;
import 'package:shopikaiss_terminal/src/offline/models.dart';
import 'package:shopikaiss_terminal/src/offline/store.dart';
import 'package:shopikaiss_terminal/src/sync_v2/encrypted_copy.dart';
import 'package:shopikaiss_terminal/src/sync_v2/v2_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_v2_server.dart';
import 'sync_v2_engine_test.dart' show serve21;

/// Copie chiffrée du téléphone (contrat v2 § 13, `sk-copie-1`) : vecteur de A reproduit (signature à l'octet,
/// enveloppe de test ouverte par la clé du serveur), puis copie d'un téléphone appairé, ouverte comme le fera l'import.
void main() {
  final vector = jsonDecode(File('test/fixtures/contrat-v2/fixtures/copie/vecteur-sk-copie-1.json').readAsStringSync()) as Map;
  final serverSecret = base64Decode(vector['serveur_test']['cle_secrete_x25519'] as String);
  final serverPublic = base64Decode(vector['serveur_test']['cle_publique_x25519'] as String);
  final deviceSeed = base64Decode(vector['appareil_test']['graine_ed25519'] as String);

  Map<String, dynamic> open(String sealed) =>
      jsonDecode(utf8.decode(gzip.decode(x.SealedBox(x.PrivateKey(serverSecret)).decrypt(base64Decode(sealed))))) as Map<String, dynamic>;

  test('vecteur sk-copie-1 : signature Ed25519 identique à l’octet, enveloppe de A ouverte par la clé du serveur', () {
    final archive = Map<String, dynamic>.from(vector['archive'] as Map);
    expect(signCopyArchive(archive, deviceSeed), vector['signature']);
    expect(base64Encode(ed.SigningKey.fromSeed(deviceSeed).verifyKey.asTypedList), vector['appareil_test']['cle_publique_ed25519']);
    expect(open((vector['enveloppe'] as Map)['chiffre'] as String), archive);
    // Scellé par le téléphone, rouvert par le serveur.
    expect(open(base64Encode(sealCopyArchive(archive, serverPublic))), archive);
  });

  group('téléphone appairé', () {
    sqfliteFfiInit();
    late Directory dir;
    late SqfliteOfflineStore base;
    late FakeV2Server server;
    var uuids = 0;
    String newUuid() => 'abcdef00-0000-4000-8000-${(++uuids).toString().padLeft(12, '0')}';

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('copie_');
      base = await SqfliteOfflineStore.open(name: p.join(dir.path, 'caisse.db'), factory: databaseFactoryFfi);
      server = FakeV2Server.sellable();
      serve21(server);
    });
    tearDown(() async {
      await base.close();
      dir.deleteSync(recursive: true);
    });

    Future<(V2Engine, EncryptedCopy)> paired() async {
      final transport = CopyTransport(server);
      final e = V2Engine.onStore(base, transport: transport, appVersion: 'essai', platform: 'android', newUuid: newUuid,
          pinVerifier: FakeV2Server.pinVerifier, contract21: true, clock: () => DateTime.utc(2026, 12, 16, 9, 30));
      final copy = EncryptedCopy(e, random: (n) => Uint8List.fromList(deviceSeed.sublist(0, n)));
      transport
        ..signatureKey = copy.publicKey
        ..remember = copy.rememberServerKey;
      await e.load('https://boutique.exemple.ci');
      expect(await e.pair('ABCD-EFGH', model: 'Téléphone', appVersion: 'essai'), isNull);
      return (e, copy);
    }

    test('annonce copie.chiffree avec la clé publique, puis copie complète, signée et lisible par le serveur seul', () async {
      server.copy = Map<String, dynamic>.from(vector['bloc_copie_etat'] as Map);
      final (e, copy) = await paired();
      await e.sync();
      final etat = server.requests.lastWhere((r) => r.path == '/etat');
      expect(etat.headers['X-Caisse-Capacites'], contains('copie.chiffree'));
      expect(etat.headers['X-Caisse-Cle-Signature'], vector['appareil_test']['cle_publique_ed25519']);

      // Une vente envoyée, puis une hors réseau : la copie porte les deux.
      final awa = e.snapshot!.operators.single;
      final method = e.snapshot!.methods.single;
      final soap = CartLine(product: e.snapshot!.byCode('6190000000011')!.$1, quantity: BigInt.from(1000000));
      await e.recordSale([soap], [CartPayment(method: method, amount: 500, received: 500)], awa);
      await e.sync();
      await e.recordSale([soap], [CartPayment(method: method, amount: 500, received: 500)], awa);

      final file = await copy.build();
      expect(file.name, matches(RegExp(r'^ShopiKaiss-[0-9a-f-]{36}-202612160930\.skc$')));
      expect((file.operations, file.unsent), (2, 1));
      final envelope = jsonDecode(file.content) as Map<String, dynamic>;
      expect(e.v2.validator.validate(envelope, r'copie.json#/$defs/enveloppe'), isEmpty);
      expect(envelope, containsPair('entreprise_uuid', (vector['bloc_copie_etat'] as Map)['entreprise_uuid']));
      expect(envelope['cle_serveur'], (vector['serveur_test'] as Map)['cle_id']);

      final archive = open(envelope['chiffre'] as String);
      expect(e.v2.validator.validate(archive, r'copie.json#/$defs/archive'), isEmpty);
      expect([for (final o in archive['operations'] as List) (o as Map)['type']], ['vente', 'vente']);
      expect((archive['etat_local'] as Map)['file'], containsPair('non_envoyees', 1));
      final signature = base64Decode(archive['signature'] as String);
      final digest = signCopyArchive(archive, deviceSeed);
      expect(archive['signature'], digest, reason: 'signée par la clé annoncée au serveur');
      expect(signature, hasLength(64));
    });

    test('sans bloc copie du serveur : refus clair, aucun fichier', () async {
      final (e, copy) = await paired();
      await e.sync();
      await expectLater(copy.build(), throwsA(isA<CopyFailure>().having((f) => f.message, 'message', contains('première fois'))));
    });

    test('hors connexion : le dernier bloc reçu sert encore', () async {
      server.copy = Map<String, dynamic>.from(vector['bloc_copie_etat'] as Map);
      final (e, copy) = await paired();
      await e.sync();
      server.copy = null;
      await e.sync();
      expect((await copy.build()).operations, greaterThanOrEqualTo(0));
    });
  });
}
