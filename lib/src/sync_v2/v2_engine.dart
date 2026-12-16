import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../offline/catalogue_edit.dart';
import '../offline/money.dart';
import '../passes/pass_rules.dart';
import '../offline/web_rules.dart';
import '../restaurant/resto_context.dart';
import '../restaurant/resto_engine.dart';
import '../restaurant/resto_interface.dart';
import '../restaurant/resto_promotions.dart';

import '../offline/api.dart';
import '../offline/engine.dart';
import '../offline/models.dart';
import '../offline/store.dart';
import '../offline/ticket.dart';
import '../offline/x_z_report.dart';
import 'v2_backup.dart';
import '../windows/platform/receipt_logo.dart' show normalizeReceiptLogo;
import 'contract_schemas.dart';
import 'schema_validator.dart';
import 'decimal6.dart';
import 'v2_client.dart';
import 'v2_sale.dart';
import 'v2_store.dart';
import 'v2_sync.dart';
import 'v2_transport.dart';

part 'v2_restaurant.dart';

/// Caisse locale du terminal sur le protocole v2 (décision du 2026-10-29 : clients v2 seulement).
///
/// Même interface que la caisse v1 pour les écrans Android et l'hôte Windows : le catalogue de la projection v2 est
/// présenté en [Snapshot] (produits et conditionnements désignés par des identifiants entiers locaux, stables), les
/// opérations figées en [OfflineOperation]. Ventes construites et figées par [V2SaleBuilder], file et couverture du
/// stock par [V2Store], échanges par [V2Sync].
///
/// - Autorisation bornée du serveur (`/etat`) : refusée ou expirée, aucune nouvelle vente ; la file reste transmissible.
/// - Politiques effectives reçues du serveur, sans héritage local ; une politique absente vaut restriction.
/// - Paiement unique en espèces (capacité `vente.especes`) ; TVA figée depuis l'entité `boutique`.
/// - Session : celle du terminal (`session:<uuid du terminal>`), ou l'ouverture locale tant que le serveur ne l'a pas
///   intégrée ; une vente porte l'UUID de cette session.
class V2Engine extends CaisseEngine {
  V2Engine({
    required super.store,
    required this.v2,
    required this.transport,
    required this.appVersion,
    required this.platform,
    this.legacyTransport,
    super.clock,
    String Function()? newUuid,
    super.pinVerifier,
    this.declaredPayments = false,
    this.contract21 = false,
    this.announceRestaurant = false,
    this.imageDirectory,
  }) : _newUuid = newUuid ?? (() => const Uuid().v4());

  /// Annonce `restaurant.v1` (avec `contrat.2_1`) : seulement sur un client qui a l'écran de salle. Sans effet si le
  /// serveur ne l'accorde pas (drapeau `CAISSE_V2_RESTAURANT`, démo seulement au lancement).
  final bool announceRestaurant;

  /// Restaurant du point de vente, reconstruit à chaque synchronisation ; null hors `restaurant.v1`.
  RestoContext? _resto;

  /// Interface simplifiée du point de vente (`restaurant.interface:<uuid du point de vente>`), défauts sans entité.
  RestoInterface _restoInterface = RestoInterface.defaults;

  /// Lignes des paniers de règlement rendus par [restoCart] : commande et ligne de commande de chacune (par identité).
  final Map<CartLine, (String, String)> _restoCartLines = Map.identity();

  /// Adresses locales des imprimantes de poste, relues avec le restaurant.
  final Map<String, String> _restoPrinters = {};

  /// Dossier du cache d'images (fichiers nommés par empreinte) ; null : aucune image téléchargée.
  final String? imageDirectory;

  /// Annonce `contrat.2_1` : formes 2.1 des données (catégories ordonnées, marque, fournisseur, unité, plafonds de
  /// remise par opérateur, référence de paiement selon le moyen). Sans effet si le serveur ne la rend pas.
  final bool contract21;

  /// Annonce `vente.paiement_declare` : les moyens déclarés (mobile money…) publiés pour la vente locale deviennent
  /// utilisables hors connexion comme les espèces, SI le serveur rend aussi cette capacité (ouverte par A le 29/10,
  /// lot 0 de la 2.1). Activé par Android et l'hôte Windows.
  final bool declaredPayments;

  /// Transport v1, pour vider seulement la file d'une installation 1.1.5 mise à jour (routes v1 gardées par le
  /// serveur) ; aucune nouvelle opération v1. Null : pas d'ancienne file (Windows).
  final RegisterTransport? legacyTransport;

  /// Opérations v1 encore en attente (installation antérieure), comptées dans [pendingCount].
  int legacyPending = 0;

  final V2Store v2;
  final V2Transport transport;
  final String appVersion;

  /// `android` ou `windows` (appairage.json).
  final String platform;
  final String Function() _newUuid;

  CaisseV2Client? _client;
  V2Sync? _sync;
  String? _token;
  bool _syncing = false;
  Map<String, dynamic>? _state;
  Map<String, dynamic> _device = const {};
  String? _blocked;

  // Projection présentée : correspondances entiers ↔ UUID, données brutes pour figer la vente.
  Map<String, Map<String, dynamic>> _products = const {};
  Map<String, Map<String, dynamic>> _packagings = const {};
  Map<String, String> _revisions = const {};
  Map<String, int> _ids = const {};
  Map<int, String> _productUuids = const {};
  Map<int, String> _packagingUuids = const {};
  Map<int, List<String>> _rights = const {};

  /// Plafonds de remise du rôle (contrat 2.1) : pourcentage en millionièmes, montant par vente ; null = sans limite.
  Map<int, (BigInt?, int?)> _discountCaps = const {};
  String? _sessionUuid;
  V2Vat? _vat;

  /// Moteur sur la base du terminal (tables v2 du schéma 4), schémas du contrat embarqués.
  factory V2Engine.onStore(
    SqfliteOfflineStore store, {
    required V2Transport transport,
    required String appVersion,
    required String platform,
    RegisterTransport? legacyTransport,
    DateTime Function()? clock,
    String Function()? newUuid,
    Future<bool> Function(String pin, String hash)? pinVerifier,
    bool declaredPayments = false,
    bool contract21 = false,
    bool announceRestaurant = false,
    String? imageDirectory,
  }) => V2Engine(
    store: store,
    v2: V2Store(store.database, SchemaValidator((file) => contractV2Schemas[file] ?? (throw SchemaProfileError('Schéma inconnu : $file')))),
    transport: transport,
    appVersion: appVersion,
    platform: platform,
    legacyTransport: legacyTransport,
    clock: clock,
    newUuid: newUuid,
    pinVerifier: pinVerifier,
    declaredPayments: declaredPayments,
    contract21: contract21,
    announceRestaurant: announceRestaurant,
    imageDirectory: imageDirectory,
  );

  static String apiBaseFor(String origin) => '$origin/api/caisse/v2';

  @override
  bool get paired => _token != null;

  /// Terminal autorisé par le serveur à vendre localement : la caisse locale est la caisse principale.
  @override
  bool get permanentLocal => paired && _authorization?['vente_locale'] == true;

  @override
  bool get syncing => _syncing;

  @override
  bool get sessionOpen => snapshot?.sessionOpen ?? false;

  Map<String, dynamic>? get _authorization => (_state?['autorisation'] as Map?)?.cast<String, dynamic>();

  @override
  Future<String?> storedOrigin() => v2.read(V2Keys.origin);

  @override
  Future<void> load(String origin) async {
    final stored = await v2.read(V2Keys.origin);
    final queued = pendingCount > 0 || await _unsentCount() > 0;
    shopMismatch = stored != null && stored != origin && queued;
    final effective = shopMismatch ? stored! : origin;
    if (stored != null && stored != origin && !queued) {
      // Boutique changée, file vide : l'ancien appairage ne vaut plus (la projection est remplacée au prochain).
      await v2.write(V2Keys.token, null);
      await v2.write(V2Keys.cashBook, null);
    }
    apiBase = apiBaseFor(effective);
    _client = CaisseV2Client(
      apiBase: apiBase!,
      transport: transport,
      appVersion: appVersion,
      localSchema: offlineSchemaVersion,
      capabilities: [
        ...CaisseV2Client.defaultCapabilities,
        if (declaredPayments) CaisseV2Client.declaredPaymentCapability,
        if (contract21) ...[
          CaisseV2Client.contract21Capability,
          CaisseV2Client.customerReadCapability,
          CaisseV2Client.customerCreateCapability,
          CaisseV2Client.sessionCloseCapability,
          CaisseV2Client.sharedCartCapability,
          CaisseV2Client.returnCapability,
          CaisseV2Client.lotsCapability,
          CaisseV2Client.ticketModelsCapability,
          CaisseV2Client.passesCapability,
          if (announceRestaurant) CaisseV2Client.restaurantCapability,
          CaisseV2Client.zLocalCapability,
          CaisseV2Client.editablePriceCapability,
          CaisseV2Client.productCreateCapability,
          CaisseV2Client.productEditCapability,
          CaisseV2Client.saleEditCapability,
          CaisseV2Client.multipleSessionsCapability,
          CaisseV2Client.cashBookCapability,
          CaisseV2Client.interfaceCapability,
          CaisseV2Client.cashTransferCapability,
          CaisseV2Client.preSaleCapability,
          CaisseV2Client.preSaleVentilationCapability,
          CaisseV2Client.shopResetCapability,
          CaisseV2Client.shopLogoCapability,
          CaisseV2Client.referencesCapability,
        ],
      ],
    );
    _sync = V2Sync(_client!, v2, clock: () => now);
    _token = await v2.read(V2Keys.token);
    _client!.token = _token;
    revoked = _token == null && await v2.read(V2Keys.revoked) != null;
    // Clé web d'un appairage v1 antérieur : garde l'accès à la caisse web d'un terminal réservé à l'application.
    webToken = await store.read(StoreKeys.webToken);
    lastContact = DateTime.tryParse(await v2.read(V2Keys.lastContact) ?? '');
    snapshotAt = DateTime.tryParse(await v2.read(V2Keys.snapshotAt) ?? '');
    final state = await v2.read(V2Keys.serverState);
    _state = state == null ? null : Map<String, dynamic>.from(jsonDecode(state) as Map);
    // Forme des données relue ici : un redémarrage hors connexion garde les fonctions du contrat 2.1.
    final revision = await v2.read(V2Keys.contractRevision) ?? '';
    v2.contract21 = contract21 && revision.startsWith('2.1');
    v2.restaurant = v2.contract21 && announceRestaurant && revision.contains('+restaurant');
    v2.zLocal = v2.contract21 && revision.contains('+zlocal');
    await _rebuild();
    // Remise à zéro reçue mais pas appliquée (arrêt entre la lecture du journal et l'effacement) : appliquée ici.
    if (await _applyShopReset()) await _rebuild();
    shopResetNotice = await v2.read(V2Keys.resetNotice);
    _shopLogo = _decodeShopLogo(await v2.read(V2Keys.shopLogo));
    await _count();
    notifyListeners();
  }

  @override
  Future<String?> pair(String code, {required String model, required String appVersion}) async {
    final sync = _sync;
    if (sync == null) return 'Adresse de la boutique absente.';
    if (shopMismatch) {
      return 'Des ventes locales attendent encore l’ancienne boutique : reconnectez-la pour les envoyer avant d’appairer celle-ci.';
    }
    try {
      final pairing = await sync.pair(code, platform: platform, model: model, newUuid: _newUuid);
      // Clé web rendue une seule fois (2.0.2) : même rangement que celle de la v1, lue par la vue web de la caisse.
      webToken = pairing.webKey;
      await store.write(StoreKeys.webToken, webToken);
    } on V2Failure catch (e) {
      return e.code == 'reseau' ? 'Boutique injoignable : l’appairage exige une connexion.' : e.message;
    }
    _token = await v2.read(V2Keys.token);
    revoked = false;
    await v2.write(V2Keys.origin, apiBase!.substring(0, apiBase!.length - apiBaseFor('').length));
    await _contact();
    final error = await refreshSnapshot();
    notifyListeners();
    return error;
  }

  @override
  Future<(Uint8List, CaisseBackupInfo)> createBackup() =>
      serialized(() => CaisseBackup.create(v2.db, platform: platform, appVersion: appVersion, now: now));

  @override
  Future<CaisseBackupInfo> restoreBackup(List<int> bytes) async {
    final CaisseBackupInfo info;
    try {
      info = await serialized(() => CaisseBackup.restore(v2.db, bytes));
    } on CaisseBackupRefusal catch (e) {
      throw OfflineRefusal(e.message);
    }
    // Base remplacée : plus de jeton ; tout l'état en mémoire est relu de la sauvegarde.
    _token = null;
    _client?.token = null;
    snapshot = null;
    final origin = await v2.read(V2Keys.origin);
    if (origin != null) await load(origin);
    notifyListeners();
    return info;
  }

  @override
  Future<CaisseBackupInfo?> restoredBackup() async {
    final raw = await v2.read(V2Keys.restoredFrom);
    if (raw == null) return null;
    try {
      return CaisseBackupInfo.fromJson(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> unpair() async {
    _token = null;
    _client?.token = null;
    await v2.write(V2Keys.token, null);
    await v2.write(V2Keys.cashBook, null);
    snapshot = null;
    notifyListeners();
  }

  @override
  Future<bool> probe() async {
    final client = _client;
    if (client == null || !paired) return false;
    lastSyncAttempt = now;
    var ok = false;
    try {
      _state = await client.state();
      await v2.write(V2Keys.serverState, jsonEncode(_state));
      await _contact();
      ok = true;
      lastUnreachable = false;
    } on V2Failure catch (e) {
      await _failed(e);
    }
    if (reachable != ok) {
      reachable = ok;
      notifyListeners();
    }
    return ok;
  }

  @override
  Future<String?> refreshSnapshot() async {
    if (!paired) return 'Application non appairée.';
    final report = await sync();
    return report.message;
  }

  @override
  Future<SyncReport> sync() async {
    final engine = _sync;
    if (engine == null || !paired || _syncing) return const SyncReport(reachable: false);
    _syncing = true;
    lastSyncAttempt = now;
    notifyListeners();
    try {
      await _drainLegacy();
      // États des bons en attente : un lot au plus toutes les 10 s, avant l'envoi de la file.
      await _restoFlush();
      final report = await engine.run();
      final failure = report.failure;
      if (failure == null && _heldCart != null) {
        await _client!.takeCart(_heldCart!.$1, '${_heldCart!.$2}').then<void>((_) {}, onError: (Object _) => _heldCart = null);
      }
      if (failure != null) {
        await _failed(failure);
      } else {
        lastUnreachable = false;
        reachable = true;
        await v2.write('v2.derniere_erreur_sync', null);
        lastSyncError = null;
        await _contact();
        snapshotAt = now;
        await v2.write(V2Keys.snapshotAt, snapshotAt!.toUtc().toIso8601String());
      }
      final state = await v2.read(V2Keys.serverState);
      if (state != null) _state = Map<String, dynamic>.from(jsonDecode(state) as Map);
      await _rebuild();
      // Lot 17 : remise à zéro publiée par la boutique (règle reçue par le journal ou l'instantané de cette synchro).
      if (await _applyShopReset()) await _rebuild();
      // Logo publié : téléchargé quand son uuid change (jamais à l'impression).
      if (failure == null) await _refreshShopLogo();
      return SyncReport(
        sent: report.sent,
        integrated: report.integrated,
        pending: report.arbitration,
        refused: report.rejected,
        reachable: failure == null || failure.code != 'reseau',
        message: failure?.message ?? (report.blockedBy == null ? null : V2Incompatible(report.blockedBy!).toString()),
      );
    } finally {
      _syncing = false;
      await _count();
      if (pendingCount == 0) offlineSince = null;
      notifyListeners();
    }
  }

  /// Envoie la file v1 laissée par une installation antérieure, avec son propre appairage v1 (jeton conservé), sans
  /// rien y ajouter. Sans appairage v1 valide, la file reste sur le terminal et reste comptée.
  Future<void> _drainLegacy() async {
    final transport = legacyTransport;
    if (transport == null || (await store.counts()).pending == 0) return;
    final origin = await OfflineEngine(store: store, transport: transport).storedOrigin();
    if (origin == null) return;
    final legacy = OfflineEngine(store: store, transport: transport);
    await legacy.load(origin);
    if (legacy.paired) await legacy.sync();
  }

  Future<void> _failed(V2Failure failure) async {
    await v2.write('v2.derniere_erreur_sync', jsonEncode({'code': failure.code, 'message': failure.message, 'le': now.toUtc().toIso8601String(), 'reseau': failure.code == 'reseau'}));
    lastUnreachable = failure.code == 'reseau';
    reachable = false;
    lastSyncError = lastUnreachable ? null : failure.message;
    if (lastUnreachable) offlineSince ??= now;
    if (failure.kind == V2FailureKind.unauthorized) {
      revoked = true;
      _token = null;
      _client?.token = null;
      await v2.write(V2Keys.token, null);
      await v2.write(V2Keys.revoked, failure.code);
      await v2.write(V2Keys.cashBook, null);
    }
  }

  @override
  String? get blockReason {
    final s = snapshot;
    if (!paired) {
      return revoked
          ? 'Application révoquée par la boutique : appairez-la de nouveau (Réglages).'
          : 'Application non appairée à un terminal (Réglages › Caisse hors ligne).';
    }
    if (shopMismatch) return 'Ventes en attente pour l’ancienne boutique ($apiBase) : elles doivent être envoyées avant de vendre ici.';
    if (_blocked != null) return 'Donnée du serveur non prise en charge (« $_blocked ») : mettez l’application à jour.';
    if (s == null) return 'Aucun catalogue reçu : connectez le terminal une première fois.';
    final authorization = _authorization;
    if (authorization == null || authorization['vente_locale'] != true) {
      final reason = (authorization?['raison'] as Map?)?['message'] as String?;
      return 'La vente locale n’est pas autorisée sur ce terminal${reason == null ? '' : ' : $reason'}.';
    }
    final expires = DateTime.tryParse('${authorization['expire_le'] ?? ''}');
    if (expires != null && now.isAfter(expires)) return 'Autorisation de vente locale expirée : reconnectez le terminal.';
    if (_vat == null) return 'TVA de la boutique non reçue : le serveur doit être mis à jour (contrat 2.0.1).';
    if (s.methods.isEmpty) return 'Aucun moyen de paiement autorisé localement.';
    final contact = lastContact ?? snapshotAt;
    if (contact != null && now.difference(contact) > Duration(hours: s.rules.maxHours)) {
      return 'Durée hors ligne dépassée (${s.rules.maxHours} h depuis le dernier contact) : reconnectez le terminal.';
    }
    if (pendingSales >= s.rules.maxSales) return 'Nombre maximal de ventes non transmises atteint (${s.rules.maxSales}) : reconnectez le terminal.';
    return null;
  }

  Snapshot _requireSelling({bool allowWithoutSession = false}) {
    final reason = blockReason;
    if (reason != null) throw OfflineRefusal(reason);
    if (!allowWithoutSession && !sessionOpen) throw const OfflineRefusal('Aucune session de caisse ouverte sur ce terminal : ouvrez-la d’abord.');
    return snapshot!;
  }

  void _requireRight(Operator operator, String right, String label) {
    if (!hasRight(operator, right)) throw OfflineRefusal('${operator.name} n’a pas le droit de $label.');
  }

  /// Droits publiés par le serveur pour l'opérateur (`vente`, `ouverture_session`, `remise`) ; absent = refusé.
  @override
  bool hasRight(Operator operator, String right) => (_rights[operator.id] ?? const []).contains(right);

  @override
  int maxLineDiscountFor(Operator operator, int base) => _withRoleCap(operator, base, super.maxLineDiscountFor(operator, base));

  @override
  int maxGlobalDiscountFor(Operator operator, int subtotal) => _withRoleCap(operator, subtotal, super.maxGlobalDiscountFor(operator, subtotal));

  /// Plafond du rôle (`remise_max_pourcent`) appliqué en plus de celui de la boutique : le plus petit des deux.
  int _withRoleCap(Operator operator, int base, int shop) {
    final percent = _discountCaps[operator.id]?.$1;
    if (percent == null) return shop;
    final role = (BigInt.from(base) * percent ~/ BigInt.from(100000000)).toInt();
    return role < shop ? role : shop;
  }

  @override
  int? maxSaleDiscountFor(Operator operator) => _discountCaps[operator.id]?.$2;

  /// Montant d'une remise saisie sur [base], par la règle du web (pourcentage arrondi selon la boutique).
  int _entered(DiscountEntry entry, int base) {
    try {
      return enteredDiscount(type: entry.type, value: entry.value, base: base, rounding: percentRounding);
    } on WebRuleRefusal catch (e) {
      throw OfflineRefusal(e.message);
    }
  }

  @override
  Future<OfflineOperation> openSession(int float, Operator operator) => serialized(() async {
    final s = _requireSelling(allowWithoutSession: true);
    if (!s.rules.sessionOpening) throw const OfflineRefusal('L’ouverture de session locale n’est pas autorisée : ouvrez-la en ligne.');
    if (sessionOpen) throw const OfflineRefusal('Une session est déjà ouverte sur ce terminal.');
    if (float < 0) throw const OfflineRefusal('Fond de caisse invalide.');
    if (await sessionOpeningBlocker() case final refusal?) throw OfflineRefusal(refusal);
    _requireRight(operator, 'ouverture_session', 'ouvrir une session');
    final uuid = _newUuid();
    final operation = await _record(uuid, 'ouverture_session', operator, (_) => {'fond': float});
    await v2.write(V2Keys.localSession, uuid);
    await _rebuild();
    await _afterWrite();
    return operation;
  });

  @override
  WholesaleRules? get wholesaleRules {
    final rules = (_shopRules?['gros'] as Map?)?.cast<String, dynamic>();
    return saleExtrasSupported && rules?['actif'] == true ? WholesaleRules(rules!) : null;
  }

  // ---------------------------------------------------------------- restaurant (v2_restaurant.dart)

  @override
  RestoContext? get restaurant => _resto;

  @override
  RestoInterface get restaurantInterface => _restoInterface;

  @override
  String? restaurantBlocker(Operator operator) => _restaurantBlocker(operator);

  @override
  Future<List<RestoOrderView>> restaurantOrders({bool all = false}) => _restaurantOrders(all: all);

  @override
  Future<RestoOrderView> restoOpen(Operator operator, String tableUuid, {int? covers, Customer? customer}) => _restoOpen(operator, tableUuid, covers: covers, customer: customer);

  @override
  Future<RestoOrderView> restoEditLines(
    Operator operator,
    String orderUuid, {
    List<(CartLine, String?)> added = const [],
    Map<String, int> quantities = const {},
    Map<String, String?> comments = const {},
    Set<String> removed = const {},
  }) {
    // Lu au catalogue AVANT la file : un article retiré refuse la validation entière, rien n'est enregistré.
    final items = [for (final (line, comment) in added) _restoNewLine(line, comment)];
    return _restoAct(operator, orderUuid, (engine, order) => engine.editLines(order, added: items, quantities: quantities, comments: comments, removed: removed));
  }

  @override
  Future<RestoOrderView> restoPrebill(Operator operator, String orderUuid) => _restoAct(operator, orderUuid, (engine, order) => engine.prebill(order));

  @override
  Future<RestoOrderView> restoTransfer(Operator operator, String orderUuid, String tableUuid) {
    final ctx = _resto;
    if (ctx == null || ctx.table(tableUuid) == null) throw const OfflineRefusal('Table inconnue de ce point de vente.');
    return _restoAct(operator, orderUuid, (engine, order) => engine.transfer(order, tableUuid));
  }

  @override
  Future<RestoOrderView> restoCancel(Operator operator, String orderUuid, String? reason, {RestoApproval? approval}) =>
      _restoCancel(operator, orderUuid, reason, approval: approval);

  @override
  Future<RestoOrderView> restoSend(Operator operator, String orderUuid) => _restoSend(operator, orderUuid);

  @override
  Future<RestoOrderView> restoCancelLine(Operator operator, String orderUuid, String lineUuid, int quantity, String reason, {RestoApproval? approval}) =>
      _restoCancelLine(operator, orderUuid, lineUuid, quantity, reason, approval: approval);

  @override
  bool restoApprovalRequired(Operator operator) => _restoApprovalRequired(operator);

  @override
  Future<List<Operator>> restoApprovers(Operator cashier, int amount, {String type = 'resto_modifier_envoye', int? percent, String? refund}) =>
      _restoApprovers(cashier, amount, type: type, percent: percent, refund: refund);

  @override
  Future<RestoApproval> restoAuthorize({
    required Operator cashier,
    required Operator approver,
    required String code,
    required String reason,
    required int amount,
    String type = 'resto_modifier_envoye',
    int? percent,
    String? refund,
  }) => _restoAuthorize(cashier: cashier, approver: approver, code: code, reason: reason, amount: amount, type: type, percent: percent, refund: refund);

  @override
  Future<int> restoStaffDiscount(String orderUuid, int staffId, List<(CartLine, String?)> added) => _restoStaffDiscount(orderUuid, staffId, added);

  @override
  Future<RestoOrderView> restoStaffLines(Operator operator, String orderUuid, int staffId, List<(CartLine, String?)> added, {required String reason, RestoApproval? approval}) =>
      _restoStaffLines(operator, orderUuid, staffId, added, reason: reason, approval: approval);

  @override
  Future<List<RestoSettledSale>> restoSettledSales() => _restoSettledSales();

  @override
  String? restoRefundBlocker(Operator operator) => _restoRefundBlocker(operator);

  @override
  bool restoRefundNeedsApproval(Operator operator, String type) => _restoRefundNeedsApproval(operator, type);

  @override
  Future<int> restoRefundAmount(String saleUuid, String type, Map<String, int> quantities) => _restoRefundAmount(saleUuid, type, quantities);

  @override
  Future<OfflineOperation> restoRefund(Operator operator, String saleUuid, String type, Map<String, int> quantities, String reason, {RestoApproval? approval, String? operationUuid}) =>
      _restoRefund(operator, saleUuid, type, quantities, reason, approval: approval, operationUuid: operationUuid);

  @override
  bool restoNeedsApproval(Operator operator, String type) => _restoNeedsApproval(operator, type);

  @override
  Future<RestoOrderView> restoOffer(Operator operator, String orderUuid, String lineUuid, String reason, {RestoApproval? approval}) =>
      _restoOffer(operator, orderUuid, lineUuid, reason, approval: approval);

  @override
  Future<RestoOrderView> restoDiscountLine(Operator operator, String orderUuid, String lineUuid, {required bool percent, required int value, required String reason, RestoApproval? approval}) =>
      _restoDiscountLine(operator, orderUuid, lineUuid, percent: percent, value: value, reason: reason, approval: approval);

  @override
  Future<RestoOrderView> restoDiscountOrder(Operator operator, String orderUuid, int amount, {String? reason, RestoApproval? approval}) =>
      _restoDiscountOrder(operator, orderUuid, amount, reason: reason, approval: approval);

  @override
  int restoOrderDiscountCeiling(RestoOrder order) => _restoOrderDiscountCeiling(order);

  @override
  Future<RestoOrderView> restoMoveLines(Operator operator, String orderUuid, String targetUuid, Set<String> lineUuids) =>
      _restoMoveOrMerge(operator, orderUuid, targetUuid, lines: lineUuids);

  @override
  Future<RestoOrderView> restoMerge(Operator operator, String orderUuid, String targetUuid, {String? reason}) =>
      _restoMoveOrMerge(operator, orderUuid, targetUuid, reason: reason);

  @override
  Future<RestoOrderView> restoCoversAndServer(Operator operator, String orderUuid, {int? covers, String? serverId}) =>
      _restoAct(operator, orderUuid, (engine, order) => engine.coversAndServer(order, covers: covers, serverId: serverId));

  @override
  Future<RestoOrderView> restoValidateCustomer(Operator operator, String orderUuid) =>
      _restoAct(operator, orderUuid, (engine, order) => engine.validateCustomer(order));

  @override
  Future<List<RestoTicketView>> restoTickets({String? orderUuid}) => _restoTicketViews(orderUuid: orderUuid);

  @override
  Future<void> restoVerifyTicket(Operator operator, String ticketUuid, {required bool printed}) => _restoVerify(operator, ticketUuid, printed: printed);

  @override
  Future<RestoTicketView> restoTicketStatus(String ticketUuid, String to, {required String source, Operator? operator}) =>
      _restoTicketStatus(ticketUuid, to, source: source, operator: operator);

  @override
  Future<RestoOutcome?> restoDuplicateTicket(Operator operator, String ticketUuid, String reason) => _restoDuplicate(operator, ticketUuid, reason);

  @override
  Future<void> restoDeferredOutcome(Operator operator, RestoDeferredPrint job, RestoOutcome outcome, {Set<RestoTarget> inFlight = const {}}) =>
      _restoDeferredOutcome(operator, job, outcome, inFlight: inFlight);

  @override
  Map<String, String> get restoPrinterAddresses => Map.unmodifiable(_restoPrinters);

  @override
  Future<void> setRestoPrinterAddress(String stationUuid, String? address) => _restoSetPrinter(stationUuid, address);

  @override
  Future<List<CartLine>> restoCart(String orderUuid) => _restoCart(orderUuid);

  @override
  Future<OfflineOperation> restoSettle(
    Operator operator,
    String orderUuid,
    List<CartLine> lines,
    List<CartPayment> payments, {
    String? draftUuid,
    List<RestoShare>? shares,
    String? operationUuid,
  }) => _restoSettle(operator, orderUuid, lines, payments, draftUuid: draftUuid, shares: shares, operationUuid: operationUuid);

  @override
  Future<RestoOrderView> restoOpenOnChannel(Operator operator, String channelCode, {String? tableUuid, String? reference, String? customerName, int? covers, String? customerUuid}) =>
      _restoOpenOnChannel(operator, channelCode, tableUuid: tableUuid, reference: reference, customerName: customerName, covers: covers, customerUuid: customerUuid);

  @override
  Future<List<CartLine>> restoCartItems(String orderUuid, Map<String, int> quantities) => _restoCart(orderUuid, quantities: quantities);

  @override
  Future<RestoRegisterView?> restoRegister() => _restoRegisterCurrent();

  @override
  String? restoRegisterBlocker(Operator operator) => _restoRegisterBlocker(operator);

  @override
  Future<RestoRegisterView> restoRegisterOpen(Operator operator, {String? note}) => _restoRegisterOpen(operator, note: note);

  @override
  Future<RestoRegisterView> restoRegisterClose(Operator operator, {String? note}) => _restoRegisterClose(operator, note: note);

  @override
  Future<RestoOrderView> restoClose(Operator operator, String orderUuid) => _restoCloseNow(operator, orderUuid);

  /// Prix saisis (2.1 lot 9) : mêmes conditions que la caisse web (`EditablePrice`) ; jamais sur une commande restaurant.
  void _checkEnteredPrices(Operator operator, List<CartLine> lines, SaleExtras extras) {
    for (final l in lines) {
      final price = l.enteredPrice;
      if (price == null) continue;
      if (extras.order != null) throw const OfflineRefusal('Prix saisi refusé sur une commande restaurant.');
      final blocker = enteredPriceBlocker(operator, l);
      if (blocker != null) throw OfflineRefusal(blocker);
      if (price < 0 || price > CaisseEngine.maxEnteredPrice) throw OfflineRefusal('Prix saisi sur « ${l.label} » invalide (0 à 1 000 000 000 F).');
    }
  }

  /// Contrôles de la caisse web sur le tarif gros (`SaleService`, `HeldCartService`).
  void _checkWholesale(Operator operator, List<CartLine> lines, SaleExtras extras) {
    final rules = wholesaleRules;
    if (extras.wholesale) {
      if (rules == null || (!rules.manual && extras.sharedCart == null)) throw const OfflineRefusal('La bascule « Tarif gros » du panier n’est pas activée dans cette boutique.');
      if (!hasRight(operator, rules.right)) throw OfflineRefusal('${operator.name} n’a pas le droit d’appliquer le tarif gros.');
    }
    if ((extras.wholesale || lines.any((l) => l.wholesale)) && rules?.cumulates != true && (extras.globalDiscount > 0 || lines.any((l) => l.discount > 0))) {
      throw const OfflineRefusal('Le tarif gros ne se cumule pas avec une remise dans cette boutique : retirez les remises ou revenez au tarif de détail.');
    }
  }

  /// Règles commerciales de la boutique (forme 2.1, `boutique.regles`), ou null.
  Map<String, dynamic>? _shopRules;

  @override
  bool get saleExtrasSupported => v2.contract21 && _shopRules != null;

  @override
  String get percentRounding => (_shopRules?['remise_pourcentage_arrondi'] as String?) ?? 'down';

  /// Arrondi de caisse : appliqué seulement en vente 2.1 (le serveur ne l'applique que si la vente le déclare).
  @override
  ({int step, String mode})? get cashRounding {
    final rounding = _shopRules?['arrondi_especes'] as Map?;
    if (!v2.contract21 || rounding == null) return null;
    return (step: rounding['pas'] as int, mode: rounding['mode'] as String);
  }

  @override
  String? get deliveryRight => _shopRules?['livraison_droit'] as String?;

  /// Politiques des retours, publiées avec la capacité.
  ({String mode, int max, int days}) _returnRules = (mode: 'en_ligne', max: 0, days: 0);

  @override
  String? returnBlocker(Operator operator) {
    if (!saleExtrasSupported || !_serverOffers(CaisseV2Client.returnCapability)) return 'La boutique ne propose pas les retours hors ligne à ce terminal.';
    if (_returnRules.mode != 'especes') return 'Les retours hors ligne en espèces ne sont pas activés dans les réglages de la boutique.';
    if ((_state?['fonctions_restreintes'] as List?)?.any((f) => (f as Map)['fonction'] == 'retour') ?? true) return 'Les retours sont suspendus sur ce terminal par la boutique.';
    if (!hasRight(operator, 'retour_creer')) return '${operator.name} n’a pas le droit de créer un retour.';
    if (!hasRight(operator, 'retour_rembourser_especes')) return '${operator.name} n’a pas le droit de rembourser en espèces.';
    return null;
  }

  @override
  void checkSaleRules(Operator operator, List<CartLine> lines, SaleExtras extras) => _checkWholesale(operator, lines, extras);

  /// Vente du terminal, parts archivées par ligne, quantités déjà retournées et total déjà rendu. Si la boutique change de
  /// règle entre deux retours d'une vente, le serveur garde la première : écart, donc arbitrage.
  Future<({Map content, Map<String, int> shares, Map<String, int> before, int refunded})> _returnBasis(String saleUuid) async {
    final row = await v2.operation(saleUuid);
    final operation = row?['operation'] as Map?;
    if (operation == null || operation['type'] != 'vente') throw const OfflineRefusal('Seules les ventes de ce terminal se retournent hors ligne.');
    if (row!['etat'] == V2OperationState.rejected || row['etat'] == V2OperationState.arbitration) {
      throw const OfflineRefusal('Cette vente attend un traitement de la boutique : retour impossible pour l’instant.');
    }
    final created = DateTime.parse(operation['cree_le'] as String).toLocal();
    final today = DateTime(now.year, now.month, now.day);
    final age = (today.difference(DateTime(created.year, created.month, created.day)).inHours / 24).round();
    if (age > _returnRules.days) throw OfflineRefusal('Vente trop ancienne pour un retour hors ligne (${_returnRules.days} jour(s) au plus).');
    final content = operation['contenu'] as Map;
    final lines = (content['lignes'] as List).cast<Map>();
    final parts = archivedShares(_saleNet(content), [for (final l in lines) l['total'] as int], _shopRules?['retour_residuel'] as String?);
    if (parts == null) throw const OfflineRefusal('Le montant de ce retour dépend d’une règle d’arrondi de la boutique : faites-le en ligne.');
    final shares = {for (final (i, l) in lines.indexed) l['ligne_uuid'] as String: parts[i]};
    final before = <String, int>{};
    var refunded = 0;
    for (final other in await v2.operationRows()) {
      final past = other['operation'] as Map;
      if (past['type'] != 'retour' || other['etat'] == V2OperationState.rejected) continue;
      final pastContent = past['contenu'] as Map;
      if ((pastContent['vente_ref'] as Map)['operation_uuid'] != saleUuid) continue;
      refunded += pastContent['montant'] as int;
      for (final l in (pastContent['lignes'] as List).cast<Map>()) {
        before.update(l['ligne_uuid'] as String, (v) => v + Decimal6.parse(l['quantite'] as String), ifAbsent: () => Decimal6.parse(l['quantite'] as String));
      }
    }
    return (content: content, shares: shares, before: before, refunded: refunded);
  }

  /// Net archivé : à payer, livraison exclue.
  static int _saleNet(Map content) => ((content['totaux'] as Map)['a_payer'] as int) - (content['livraison'] as int? ?? 0);

  @override
  Future<List<ReturnableLine>> returnableLines(String saleUuid) async {
    final basis = await _returnBasis(saleUuid);
    return [
      for (final l in (basis.content['lignes'] as List).cast<Map>())
        if (Decimal6.parse(l['quantite_base'] as String) - (basis.before[l['ligne_uuid']] ?? 0) case final remaining when remaining > 0)
          ReturnableLine(lineUuid: l['ligne_uuid'] as String, label: l['libelle'] as String, remaining: remaining),
    ];
  }

  int _amountOf(({Map content, Map<String, int> shares, Map<String, int> before, int refunded}) basis, Map<String, int> quantities) {
    final lines = (basis.content['lignes'] as List).cast<Map>();
    var amount = 0;
    for (final e in quantities.entries) {
      final line = lines.where((l) => l['ligne_uuid'] == e.key).firstOrNull ?? (throw const OfflineRefusal('Cette ligne n’appartient pas à la vente.'));
      final sold = Decimal6.parse(line['quantite_base'] as String);
      final before = basis.before[e.key] ?? 0;
      if (e.value <= 0) throw const OfflineRefusal('Quantité invalide.');
      if (before + e.value > sold) throw const OfflineRefusal('La quantité retournée dépasse la quantité vendue restante.');
      amount += returnedAmount(basis.shares[e.key]!, before, e.value, sold);
    }
    return amount;
  }

  @override
  Future<int> returnAmount(String saleUuid, Map<String, int> quantities) async => _amountOf(await _returnBasis(saleUuid), quantities);

  @override
  Future<OfflineOperation> recordReturn(Operator operator, String saleUuid, Map<String, int> quantities, String reason, {String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) return _view(existing);
    }
    if (!returnsOpen(operator)) throw const OfflineRefusal('Retour hors ligne non autorisé sur ce terminal.');
    if (!sessionOpen) throw const OfflineRefusal('Aucune session de caisse ouverte sur ce terminal : ouvrez-la d’abord.');
    final motive = reason.trim();
    if (motive.isEmpty || motive.length > 500) throw const OfflineRefusal('Indiquez le motif du retour (500 caractères au plus).');
    if (quantities.isEmpty) throw const OfflineRefusal('Choisissez au moins une quantité à retourner.');
    final basis = await _returnBasis(saleUuid);
    final amount = _amountOf(basis, quantities);
    if (amount <= 0) throw const OfflineRefusal('Rien à rembourser pour ces quantités.');
    if (amount > _returnRules.max) throw OfflineRefusal('Retour hors ligne limité à ${formatFcfa(_returnRules.max)} : faites-le en ligne.');
    final content = basis.content;
    if (basis.refunded + amount > ((content['totaux'] as Map)['a_payer'] as int)) throw const OfflineRefusal('Le montant cumulé restitué dépasse le montant reçu sur la vente.');
    final lines = (content['lignes'] as List).cast<Map>();
    final stocked = {for (final m in (content['mouvements'] as List).cast<Map>()) m['produit_uuid']};
    final movements = [
      for (final e in quantities.entries)
        if (lines.firstWhere((l) => l['ligne_uuid'] == e.key) case final line when stocked.contains(line['produit_uuid']))
          {'mouvement_uuid': _newUuid(), 'produit_uuid': line['produit_uuid'], 'lot_uuid': line['lot_uuid'], 'variation': Decimal6.format(e.value)},
    ];
    final operation = await _record(operationUuid ?? _newUuid(), 'retour', operator, (_) => {
      'vente_ref': {'operation_uuid': saleUuid},
      'lignes': [for (final e in quantities.entries) {'ligne_uuid': e.key, 'quantite': Decimal6.format(e.value)}],
      'montant': amount,
      'remboursement': 'especes',
      'motif': motive,
      'mouvements': movements,
    });
    await _rebuild();
    await _afterWrite();
    return operation;
  });

  /// Panier repris en ce moment (uuid, opérateur) : sa reprise de 30 minutes est renouvelée à chaque synchronisation.
  (String, int)? _heldCart;

  @override
  bool get sharedCartsSupported => saleExtrasSupported && _serverOffers(CaisseV2Client.sharedCartCapability);

  @override
  Future<List<SharedCart>> sharedCarts() async {
    if (!sharedCartsSupported) return const [];
    final me = _device['terminal_uuid'];
    final carts = <SharedCart>[];
    final deleted = await v2.deletedCarts();
    for (final e in (await v2.entities('panier')).entries) {
      if (!(e.value['terminaux'] as List).contains(me) || deleted.contains(e.key)) continue;
      final taken = e.value['repris_par'] as Map?;
      carts.add(SharedCart(
        uuid: e.key,
        label: e.value['libelle'] as String,
        linesCount: ((e.value['contenu'] as Map)['lignes'] as List).length,
        takenElsewhere: taken != null && taken['terminal_uuid'] != me,
        modifiedAt: e.value['modifie_le'] as String,
      ));
    }
    return carts..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
  }

  /// Attente d'une écriture intégrée par le journal : le serveur publie par balayage, au cycle suivant.
  static const _publicationDelay = Duration(minutes: 10);

  @override
  Future<String> sharedCartState(String uuid) async {
    if ((await v2.entities('panier')).containsKey(uuid)) return 'publie';
    final row = await v2.operation(uuid);
    if (row?['etat'] != V2OperationState.integrated) return 'local';
    if (await v2.entityDeleted('panier', uuid)) return 'disparu';
    // Intégré, pas encore revenu par le journal : observé sur la démo juste après l'envoi. Passé ce délai, sans suppression
    // reçue (instantané intermédiaire), il a été vendu ou supprimé ailleurs.
    final integrated = DateTime.tryParse('${row!['maj_le']}');
    return integrated != null && now.difference(integrated) < _publicationDelay ? 'local' : 'disparu';
  }

  @override
  Future<SharedCartRef> suspendShared(Operator operator, List<CartLine> lines, SaleExtras extras, {SharedCartRef? previous, String? label}) => serialized(() async {
    if (!sharedCartsSupported) throw const OfflineRefusal('Paniers partagés non disponibles sur ce terminal.');
    if (lines.isEmpty || lines.length > 100) throw const OfflineRefusal('Entre 1 et 100 lignes par panier.');
    if ((lines.any((l) => l.discount > 0) || extras.globalDiscount > 0) && !hasRight(operator, 'remise')) {
      throw OfflineRefusal('${operator.name} n’a pas le droit d’accorder une remise : retirez-la avant de partager ce panier.');
    }
    _checkWholesale(operator, lines, extras);
    // Le panier partagé ne porte pas de prix saisi (`panier_suspendre`) : il ne se partage pas avec les autres caisses.
    for (final l in lines) {
      if (l.enteredPrice != null) {
        throw OfflineRefusal('Prix saisi sur « ${l.label} » : ce panier ne se partage pas avec les autres caisses. Encaissez-le ici ou retirez le prix saisi.');
      }
    }
    final name = (label ?? '').trim().isEmpty ? 'Panier ${now.toIso8601String().substring(0, 16).replaceFirst('T', ' ')}' : label!.trim();
    if (name.length > 150) throw const OfflineRefusal('Nom du panier trop long (150 caractères au plus).');
    final content = {
      'lignes': [
        for (final l in lines)
          {
            'produit_uuid': _productUuids[l.product.id] ?? (throw OfflineRefusal('« ${l.product.name} » n’est plus au catalogue local.')),
            'conditionnement_uuid': l.packaging == null ? null : (_packagingUuids[l.packaging!.id] ?? (throw OfflineRefusal('Conditionnement de « ${l.label} » retiré.'))),
            'quantite': Decimal6.format(l.quantity.toInt()),
            'remise': l.discount,
          },
      ],
      'client_uuid': extras.customer?.uuid,
      'remise_globale': extras.globalDiscount,
      'livraison': extras.delivery,
      'note': extras.note,
      'tarif': extras.wholesale ? 'gros' : 'detail',
    };
    // Sans reprise, le serveur ne retire pas l'ancien panier de lui-même : suppression explicite, avant, dans l'ordre.
    if (previous != null && !previous.claimed) {
      await _record(_newUuid(), 'panier_supprimer', operator, (_) => {'panier_uuid': previous.uuid, 'motif': 'Remplacé sur le terminal'});
    }
    final uuid = _newUuid();
    await _record(uuid, 'panier_suspendre', operator, (_) => {
      'panier_uuid': uuid,
      'libelle': name,
      'remplace_uuid': previous?.claimed == true ? previous!.uuid : null,
      'contenu': content,
    });
    if (previous?.uuid == _heldCart?.$1) _heldCart = null;
    await _afterWrite();
    return SharedCartRef(uuid);
  });

  @override
  Future<TakenCart> takeSharedCart(Operator operator, String uuid) async {
    final client = _client;
    if (client == null || !sharedCartsSupported) throw const OfflineRefusal('Paniers partagés non disponibles sur ce terminal.');
    final Map<String, dynamic> taken;
    try {
      taken = await client.takeCart(uuid, '${operator.id}');
    } on V2Failure catch (failure) {
      throw OfflineRefusal(switch (failure) {
        V2Failure(code: 'panier_deja_repris') => 'Ce panier est déjà repris sur une autre caisse.',
        V2Failure(status: 404) => 'Ce panier a été vendu ou supprimé.',
        V2Failure(kind: V2FailureKind.unavailable) => 'Reprise impossible sans réseau : ce panier est partagé.',
        _ => failure.message,
      });
    }
    final content = taken['contenu'] as Map;
    final raw = (content['lignes'] as List).cast<Map>();
    final ids = await v2.localIds([for (final l in raw) ...[l['produit_uuid'] as String, if (l['conditionnement_uuid'] != null) l['conditionnement_uuid'] as String]]);
    final lines = <CartLine>[];
    for (final l in raw) {
      final product = snapshot?.byId(ids[l['produit_uuid']] ?? -1);
      final packaging = l['conditionnement_uuid'] == null ? null : product?.packaging(ids[l['conditionnement_uuid']]);
      if (product == null || (l['conditionnement_uuid'] != null && packaging == null)) {
        await client.releaseCart(uuid, '${operator.id}').then<void>((_) {}, onError: (Object _) {});
        throw OfflineRefusal('Ce panier contient « ${l['libelle']} », indisponible sur ce terminal : reprenez-le en ligne.');
      }
      lines.add(CartLine(
        product: product,
        packaging: packaging,
        quantity: parseMicros(l['quantite'] as String),
        discount: l['remise'] as int,
        fixedPrice: l['prix_unitaire'] as int,
      ));
    }
    _heldCart = (uuid, operator.id);
    return TakenCart(
      ref: SharedCartRef(uuid, claimed: true),
      lines: lines,
      globalDiscount: content['remise_globale'] as int,
      delivery: content['livraison'] as int,
      note: content['note'] as String?,
      customer: content['client_uuid'] == null ? null : Customer(uuid: content['client_uuid'] as String, name: content['client_nom'] as String? ?? 'Client'),
      wholesale: content['tarif'] == 'gros',
    );
  }

  @override
  Future<void> releaseSharedCart(Operator operator, String uuid) async {
    if (_heldCart?.$1 == uuid) _heldCart = null;
    await _client?.releaseCart(uuid, '${operator.id}').then<void>((_) {}, onError: (Object _) {});
  }

  @override
  Future<void> deleteSharedCart(Operator operator, String uuid, {String reason = 'Supprimé sur le terminal'}) => serialized(() async {
    if (_heldCart?.$1 == uuid) _heldCart = null;
    await _record(_newUuid(), 'panier_supprimer', operator, (_) => {'panier_uuid': uuid, 'motif': reason});
    await _afterWrite();
  });

  @override
  bool canCloseSession(Operator operator) =>
      saleExtrasSupported && sessionOpen && _serverOffers(CaisseV2Client.sessionCloseCapability) && hasRight(operator, 'caisse_cloturer');

  /// Attendu de la session d'après les opérations du terminal, par moyen de paiement ; null si son ouverture n'y figure pas.
  /// [partial] : session ouverte en ligne (aucune ouverture dans la file) : les montants des moyens autres que les
  /// espèces restent justes (ils partent de 0) ; utilisé par le transfert vers les espèces (lot 16).
  Future<Map<String, int>?> _expectedCounts({bool partial = false}) async {
    final expected = <String, int>{};
    final cash = (await v2.entities('moyen_paiement')).values.where((m) => m['especes'] == true).map((m) => m['code'] as String).firstOrNull ?? 'especes';
    for (final row in await v2.operationRows()) {
      if (row['etat'] == V2OperationState.rejected) continue;
      final operation = row['operation'] as Map;
      final content = operation['contenu'] as Map;
      switch (operation['type']) {
        case 'prevente_creer':
          if ((content['acompte'] as int) > 0 && content['acompte_moyen'] is String) {
            expected.update(content['acompte_moyen'] as String, (v) => v + (content['acompte'] as int), ifAbsent: () => content['acompte'] as int);
          }
        case 'prevente_annuler':
          if (content['remboursement'] case final Map refund) {
            expected.update(refund['moyen'] as String, (v) => v - (refund['montant'] as int), ifAbsent: () => -(refund['montant'] as int));
          }
        case 'vente':
          for (final p in (content['paiements'] as List).cast<Map>()) {
            if (p['moyen'] == preSaleDepositMethod) continue; // acompte déjà compté à sa réception
            final amount = (p['montant'] as int) + (p['ecart_arrondi'] as int? ?? 0);
            expected.update(p['moyen'] as String, (v) => v + amount, ifAbsent: () => amount);
          }
        case 'vente_modification':
          final settlement = content['reglement'] as Map;
          if (settlement['moyen'] case final String method) {
            final amount = settlement['sens'] == 'remboursement' ? -(settlement['montant'] as int) : settlement['montant'] as int;
            expected.update(method, (v) => v + amount, ifAbsent: () => amount);
          }
        case 'retour':
          expected.update(cash, (v) => v - (content['montant'] as int), ifAbsent: () => -(content['montant'] as int));
        case 'resto_remboursement':
          // Lot R-5 : un retour sort des espèces ; une annulation rend chaque paiement de la vente sur son moyen.
          final sale = content['type'] == 'annulation' ? ((await v2.operation((content['vente_ref'] as Map)['operation_uuid'] as String))?['operation'] as Map?) : null;
          final back = sale == null
              ? {cash: content['montant'] as int}
              : {for (final p in ((sale['contenu'] as Map)['paiements'] as List).cast<Map>()) p['moyen'] as String: 0};
          for (final p in sale == null ? const <Map>[] : ((sale['contenu'] as Map)['paiements'] as List).cast<Map>()) {
            back[p['moyen'] as String] = back[p['moyen'] as String]! + (p['montant'] as int);
          }
          back.forEach((method, amount) => expected.update(method, (v) => v - amount, ifAbsent: () => -amount));
        case 'transfert_especes':
          for (final l in (content['lignes'] as List).cast<Map>()) {
            final amount = l['montant'] as int;
            expected.update(l['moyen'] as String, (v) => v - amount, ifAbsent: () => -amount);
            expected.update(cash, (v) => v + amount, ifAbsent: () => amount);
          }
        case 'ouverture_session':
          expected.update(cash, (v) => v + (content['fond'] as int), ifAbsent: () => content['fond'] as int);
          return expected;
        case 'cloture_session':
          return partial ? expected : null;
      }
    }
    return partial ? expected : null;
  }

  @override
  Future<ClosingGaps> closingGaps(int cash, List<SessionCount> others) async {
    final expected = await _expectedCounts();
    if (expected == null) return const ClosingGaps();
    final cashCodes = {for (final m in snapshot?.methods ?? const <PaymentMethodInfo>[]) if (m.isCash) m.code};
    final cashExpected = expected.entries.where((e) => cashCodes.contains(e.key)).fold<int>(0, (sum, e) => sum + e.value);
    return ClosingGaps(cash: cash != cashExpected, methods: {for (final c in others) if (c.amount != (expected[c.method] ?? 0)) c.method});
  }

  @override
  Future<OfflineOperation> closeSession(Operator operator, {required int cash, String? comment, List<SessionCount> others = const [], String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) return _view(existing);
    }
    if (!sessionOpen || _sessionUuid == null) throw const OfflineRefusal('Aucune session de caisse ouverte sur ce terminal.');
    if (_resto != null) await _restoFlushLocked(force: true);
    if (!_serverOffers(CaisseV2Client.sessionCloseCapability) || !saleExtrasSupported) throw const OfflineRefusal('Clôture non disponible sur ce terminal : clôturez en ligne.');
    _requireRight(operator, 'caisse_cloturer', 'clôturer la session');
    // Lot R-5 : un remboursement restaurant à arbitrer porte de l'argent : il bloque la clôture (le serveur la refuserait).
    if ((await v2.operationsOfType('resto_remboursement')).any((r) => r['etat'] == V2OperationState.arbitration)) {
      throw const OfflineRefusal('Un remboursement restaurant attend l’arbitrage de la boutique : faites-le traiter avant de clôturer la session.');
    }
    if (cash < 0 || others.any((c) => c.amount < 0)) throw const OfflineRefusal('Montant compté invalide.');
    final remark = comment?.trim() ?? '';
    if (remark.length > 500) throw const OfflineRefusal('Commentaire trop long (500 caractères au plus).');
    final known = {for (final m in snapshot!.methods) if (!m.isCash) m.code};
    for (final c in others) {
      if (!known.contains(c.method)) throw OfflineRefusal('Moyen « ${c.method} » non compté sur ce terminal.');
      if ((c.justification?.length ?? 0) > 500) throw const OfflineRefusal('Justification trop longue (500 caractères au plus).');
    }
    final gaps = await closingGaps(cash, others);
    if (gaps.cash && remark.isEmpty) throw const OfflineRefusal('Écart constaté : indiquez un commentaire.');
    for (final c in others) {
      if (gaps.methods.contains(c.method) && (c.justification ?? '').trim().isEmpty) throw OfflineRefusal('Écart constaté sur « ${c.method} » : indiquez une justification.');
    }
    final session = _sessionUuid!;
    final uuid = operationUuid ?? _newUuid();
    // Lot Z local : le bloc de détail du Z de session, figé ici et imprimé tel quel (README §12.5).
    final detail = zLocalSupported ? await _closingDetail() : null;
    final operation = await _record(uuid, 'cloture_session', operator, (_) => {
      'session_uuid': session,
      'compte': cash,
      'comptage': others.isEmpty ? null : [for (final c in others) c.toJson()],
      'commentaire': remark.isEmpty ? null : remark,
      'detail': ?detail,
    });
    await v2.write(V2Keys.closingOperation, uuid);
    await v2.write(V2Keys.localSession, null);
    await _rebuild();
    await _afterWrite();
    return operation;
  });

  // ------------------------------------------------------------------ Sessions locales séparées (2.1 lot 12)

  int _awaitingSessions = 0;
  bool _closureSinceDay = false;

  /// Ouverture locale → session serveur (`details.session_serveur`), relue à chaque reconstruction.
  Map<String, String> _serverSessions = const {};

  bool _sameSession(String? a, String? b) => a != null && b != null && (a == b || _serverSessions[a] == b || _serverSessions[b] == a);

  @override
  bool get multipleSessionsSupported => v2.contract21 && _serverOffers(CaisseV2Client.multipleSessionsCapability);

  @override
  int get localSessionsMax => ((_shopRules?['sessions_locales'] as Map?)?['max'] as int?) ?? 20;

  @override
  int get syncIntervalSeconds => ((_state?['delais'] as Map?)?['changements_secondes'] as int?) ?? 60;

  @override
  String dayOf(DateTime date) => PassDay.of(date, _shopRules?['fuseau'] as String?);

  // ------------------------------------------------------------------ Livre de caisse (2.1 lot 14)

  RegisterInterface _interface = RegisterInterface.defaults;

  @override
  RegisterInterface get publishedInterface => _interface;

  /// Uuid du terminal appairé (lu avant la reconstruction de [_device]).
  String? get _deviceTerminal => _device['terminal_uuid'] as String?;

  // ------------------------------------------------------------------ Prévente / réservations (lot 15)

  @override
  bool get preSaleSupported => v2.contract21 && _serverOffers(CaisseV2Client.preSaleCapability) && (_shopRules?['prevente'] as Map?)?['actif'] == true;

  @override
  String? preSaleBlocker(Operator? operator) {
    if (!preSaleSupported) return 'Prévente non disponible sur ce terminal.';
    if (operator == null) return 'Identifiez le caissier.';
    if (!hasRight(operator, 'prevente')) return '${operator.name} n’a pas le droit de faire une prévente.';
    return null;
  }

  @override
  Future<List<PreSale>> preSales({String query = '', bool openOnly = false}) => serialized(() => _preSalesLocked(query: query, openOnly: openOnly));

  /// Préventes du poste depuis sa file (création, modification, retrait, désistement), puis celles publiées par la
  /// boutique qu'il ne connaît pas (web, autres postes). Une prévente du poste intégrée puis retirée de la
  /// publication a été retirée ou annulée ailleurs : elle n'est plus ouverte.
  Future<List<PreSale>> _preSalesLocked({String query = '', bool openOnly = false}) async {
    final own = <String, PreSale>{};
    final created = <String, Map>{};
    for (final row in (await v2.operationRows()).reversed) {
      if (row['etat'] == V2OperationState.rejected) continue;
      final operation = row['operation'] as Map;
      final c = operation['contenu'] as Map;
      switch (operation['type']) {
        case 'prevente_creer':
          final client = c['client'] as Map;
          own[c['prevente_uuid'] as String] = PreSale(
            uuid: c['prevente_uuid'] as String,
            code: c['code'] as String,
            customerName: client['nom'] as String,
            customerPhone: client['telephone'] as String?,
            customerUuid: client['client_uuid'] as String?,
            pickupAt: DateTime.tryParse('${c['retrait_prevu']}'),
            lines: [for (final l in (c['lignes'] as List).cast<Map>()) PreSaleLine.fromJson(l)],
            total: c['total'] as int,
            deposit: c['acompte'] as int,
            depositMethod: c['acompte_moyen'] as String?,
            note: c['note'] as String?,
            createdAt: DateTime.tryParse('${operation['cree_le']}'),
            serverState: row['etat'] as String,
            serverMessage: (row['raison'] as Map?)?['message'] as String?,
          );
          created[c['prevente_uuid'] as String] = row;
        case 'prevente_modifier':
          final p = own[c['prevente_uuid']];
          if (p == null) continue;
          final client = c['client'] as Map;
          p
            ..customerName = client['nom'] as String
            ..customerPhone = client['telephone'] as String?
            ..customerUuid = client['client_uuid'] as String?
            ..pickupAt = DateTime.tryParse('${c['retrait_prevu']}')
            ..lines = [for (final l in (c['lignes'] as List).cast<Map>()) PreSaleLine.fromJson(l)]
            ..total = c['total'] as int
            ..note = c['note'] as String?;
        case 'prevente_convertir':
          own[c['prevente_uuid']]?.status = 'retiree';
        case 'prevente_annuler':
          final p = own[c['prevente_uuid']];
          if (p == null) continue;
          p.status = 'desistee';
          if (c['remboursement'] case final Map refund) {
            p.refunded += refund['montant'] as int;
            p.deposit -= refund['montant'] as int;
          }
      }
    }
    final published = await v2.entities('prevente');
    final list = <PreSale>[];
    for (final p in own.values) {
      // Retirée ou annulée ailleurs : la boutique ne la publie plus (après la fenêtre de publication).
      final row = created[p.uuid]!;
      final integratedAt = row['etat'] == V2OperationState.integrated ? DateTime.tryParse('${row['maj_le']}') : null;
      if (p.open && !published.containsKey(p.uuid) && integratedAt != null && now.difference(integratedAt) > _publicationDelay) p.status = 'close_ailleurs';
      list.add(p);
    }
    for (final e in published.entries) {
      if (own.containsKey(e.key) || e.value['statut'] != 'ouverte') continue;
      final d = e.value;
      final client = d['client'] as Map;
      list.add(PreSale(
        uuid: e.key,
        code: d['code'] as String,
        customerName: client['nom'] as String,
        customerPhone: client['telephone'] as String?,
        customerUuid: client['client_uuid'] as String?,
        pickupAt: DateTime.tryParse('${d['retrait_prevu']}'),
        lines: [for (final l in (d['lignes'] as List).cast<Map>()) PreSaleLine.fromJson(l)],
        total: d['total'] as int,
        deposit: d['acompte'] as int,
        depositMethod: d['acompte_moyen'] as String?,
        note: d['note'] as String?,
        createdAt: DateTime.tryParse('${d['cree_le']}'),
        local: false,
      ));
    }
    // Retirées ici mais encore publiées (conversion pas encore intégrée) : déjà fermées localement.
    final q = query.trim().toLowerCase();
    final digits = q.replaceAll(RegExp(r'\D'), '');
    final out = [
      for (final p in list)
        if ((!openOnly || p.open) &&
            (q.isEmpty || p.code.toLowerCase().contains(q) || p.customerName.toLowerCase().contains(q) || (digits.length >= 3 && (p.customerPhone ?? '').replaceAll(RegExp(r'\D'), '').contains(digits))))
          p,
    ]..sort((a, b) => (b.createdAt ?? DateTime(2000)).compareTo(a.createdAt ?? DateTime(2000)));
    return out;
  }

  @override
  List<CartLine> preSaleCart(PreSale preSale) {
    final s = snapshot;
    if (s == null) return const [];
    final ids = {for (final e in _productUuids.entries) e.value: e.key};
    final packs = {for (final e in _packagingUuids.entries) e.value: e.key};
    return [
      for (final l in preSale.lines)
        if (ids[l.productUuid] case final id? when s.byId(id) != null)
          CartLine(
            product: s.byId(id)!,
            packaging: l.packagingUuid == null ? null : s.byId(id)!.packaging(packs[l.packagingUuid] ?? -1),
            quantity: BigInt.from(Decimal6.parse(l.quantity)),
          ),
    ];
  }

  @override
  Future<PreSale> createPreSale(
    Operator operator, {
    required String customerName,
    String? customerPhone,
    String? customerUuid,
    DateTime? pickupAt,
    required List<CartLine> lines,
    int deposit = 0,
    PaymentMethodInfo? depositMethod,
    int? received,
    String? reference,
    String? note,
    String? operationUuid,
  }) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        final uuid = ((existing['operation'] as Map)['contenu'] as Map)['prevente_uuid'];
        return (await _preSalesLocked()).firstWhere((p) => p.uuid == uuid);
      }
    }
    if (preSaleBlocker(operator) case final refusal?) throw OfflineRefusal(refusal);
    final name = customerName.trim();
    if (name.isEmpty || name.length > 160) throw const OfflineRefusal('Indiquez le nom du client (160 caractères au plus).');
    final phone = customerPhone?.trim();
    if ((phone?.length ?? 0) > 40) throw const OfflineRefusal('Téléphone trop long.');
    if (lines.isEmpty) throw const OfflineRefusal('Ajoutez au moins un article à la prévente.');
    if (lines.length > 100) throw const OfflineRefusal('Au plus 100 articles par prévente.');
    final remark = note?.trim() ?? '';
    if (remark.length > 500) throw const OfflineRefusal('Note trop longue (500 caractères au plus).');
    final items = <Map<String, dynamic>>[];
    for (final l in lines) {
      final product = _productUuids[l.product.id] ?? (throw OfflineRefusal('« ${l.product.name} » n’est plus au catalogue local.'));
      final pack = l.packaging == null ? null : (_packagingUuids[l.packaging!.id] ?? (throw OfflineRefusal('Conditionnement de « ${l.label} » retiré.')));
      items.add({
        'ligne_uuid': _newUuid(),
        'produit_uuid': product,
        'conditionnement_uuid': pack,
        'libelle': l.label.length > 200 ? l.label.substring(0, 200) : l.label,
        'quantite': Decimal6.format(l.quantity.toInt()),
        'prix_unitaire': l.unitPrice,
        'remise': l.discount,
        'total': l.base - l.discount,
      });
    }
    final total = items.fold<int>(0, (s, l) => s + (l['total'] as int));
    if (deposit < 0 || deposit > total) throw OfflineRefusal('L’acompte va de 0 à ${formatFcfa(total)}.');
    if (deposit > 0) {
      if (depositMethod == null) throw const OfflineRefusal('Choisissez le moyen de l’acompte.');
      if (!(snapshot?.methods.any((m) => m.code == depositMethod.code) ?? false)) throw OfflineRefusal('« ${depositMethod.name} » n’est pas un moyen de cette caisse.');
      if (!sessionOpen || _sessionUuid == null) throw const OfflineRefusal('Ouvrez la session de caisse pour encaisser un acompte.');
      if (depositMethod.isCash && (received ?? deposit) < deposit) throw const OfflineRefusal('Le montant reçu est inférieur à l’acompte.');
      if (depositMethod.referenceMode == 'obligatoire' && (reference ?? '').trim().isEmpty) throw OfflineRefusal('Référence obligatoire pour « ${depositMethod.name} ».');
    }
    final known = {for (final p in await _preSalesLocked()) p.code};
    final code = newPreSaleCode(preSalePrefix('${_device['uuid']}'), known);
    final uuid = _newUuid();
    await _record(operationUuid ?? _newUuid(), 'prevente_creer', operator, (_) => {
      'prevente_uuid': uuid,
      'code': code,
      'client': {'nom': name, 'telephone': phone == null || phone.isEmpty ? null : phone, 'client_uuid': customerUuid},
      'retrait_prevu': pickupAt == null ? null : '${pickupAt.toUtc().toIso8601String().substring(0, 19)}Z',
      'lignes': items,
      'total': total,
      'acompte': deposit,
      'acompte_moyen': deposit > 0 ? depositMethod!.code : null,
      'acompte_recu': deposit > 0 && depositMethod!.isCash ? (received ?? deposit) : null,
      'acompte_reference': deposit > 0 && !depositMethod!.isCash && (reference ?? '').trim().isNotEmpty ? reference!.trim() : null,
      'session_uuid': deposit > 0 ? _sessionUuid : null,
      'note': remark.isEmpty ? null : remark,
    });
    await _afterWrite();
    return (await _preSalesLocked()).firstWhere((p) => p.uuid == uuid);
  });

  @override
  Future<PreSale> cancelPreSale(Operator operator, String uuid, {required String reason, PaymentMethodInfo? refundMethod, int refund = 0, String? reference, String? operationUuid}) =>
      serialized(() async {
        if (operationUuid != null) {
          if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
          if (await v2.operation(operationUuid) != null) return (await _preSalesLocked()).firstWhere((p) => p.uuid == uuid);
        }
        if (preSaleBlocker(operator) case final refusal?) throw OfflineRefusal(refusal);
        final p = (await _preSalesLocked()).where((x) => x.uuid == uuid).firstOrNull ?? (throw const OfflineRefusal('Prévente introuvable sur ce poste.'));
        if (!p.open) throw OfflineRefusal(p.status == 'retiree' ? 'Prévente ${p.code} déjà retirée.' : 'Prévente ${p.code} déjà fermée.');
        final motive = reason.trim();
        if (motive.isEmpty || motive.length > 500) throw const OfflineRefusal('Indiquez le motif du désistement (500 caractères au plus).');
        if (refund < 0 || refund > p.deposit) throw OfflineRefusal('Le remboursement va de 0 à ${formatFcfa(p.deposit)}.');
        if (refund > 0) {
          if (refundMethod == null) throw const OfflineRefusal('Choisissez le moyen du remboursement.');
          if (!sessionOpen || _sessionUuid == null) throw const OfflineRefusal('Ouvrez la session de caisse pour rembourser.');
        }
        await _record(operationUuid ?? _newUuid(), 'prevente_annuler', operator, (_) => {
          'prevente_uuid': uuid,
          'motif': motive,
          'remboursement': refund > 0 ? {'moyen': refundMethod!.code, 'montant': refund, 'reference': (reference ?? '').trim().isEmpty ? null : reference!.trim()} : null,
          'session_uuid': refund > 0 ? _sessionUuid : null,
        });
        await _afterWrite();
        return (await _preSalesLocked()).firstWhere((x) => x.uuid == uuid);
      });

  // ------------------------------------------------------------------ Mobile money → espèces (lot 16)

  Map? get _transferRule => _shopRules?['transfert_especes'] as Map?;

  @override
  bool get cashTransferSupported => v2.contract21 && _serverOffers(CaisseV2Client.cashTransferCapability) && _transferRule?['actif'] == true;

  @override
  Future<List<(String, int)>> cashTransferPreview() async {
    if (!cashTransferSupported || !sessionOpen) return const [];
    final cashCodes = {for (final m in snapshot?.methods ?? const <PaymentMethodInfo>[]) if (m.isCash) m.code};
    final expected = await _expectedCounts(partial: true) ?? const <String, int>{};
    return [
      for (final code in ((_transferRule?['moyens'] as List?) ?? const []).cast<String>())
        if (!cashCodes.contains(code) && (expected[code] ?? 0) > 0) (code, expected[code]!),
    ];
  }

  @override
  Future<String?> cashTransferBlocker(Operator? operator) async {
    if (!cashTransferSupported) return 'Transfert vers les espèces non disponible sur ce terminal.';
    if (operator == null) return 'Identifiez le caissier.';
    if (!hasRight(operator, 'transfert_especes')) return '${operator.name} n’a pas le droit de transférer vers les espèces.';
    if (!sessionOpen || _sessionUuid == null) return 'Aucune session de caisse ouverte sur ce terminal.';
    if ((await cashTransferPreview()).isEmpty) return 'Aucun solde mobile money à transférer.';
    return null;
  }

  @override
  Future<OfflineOperation> recordCashTransfer(Operator operator, {String? reason, String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) return _view(existing);
    }
    if (await cashTransferBlocker(operator) case final refusal?) throw OfflineRefusal(refusal);
    final remark = reason?.trim() ?? '';
    if (remark.length > 500) throw const OfflineRefusal('Motif trop long (500 caractères au plus).');
    final lines = await cashTransferPreview();
    final operation = await _record(operationUuid ?? _newUuid(), 'transfert_especes', operator, (_) => {
      'session_uuid': _sessionUuid!,
      'lignes': [for (final (code, amount) in lines) {'moyen': code, 'montant': amount}],
      'motif': remark.isEmpty ? null : remark,
    });
    await _rebuild();
    await _afterWrite();
    return operation;
  });

  @override
  bool get onlineCashBookSupported => v2.contract21 && _serverOffers(CaisseV2Client.cashBookCapability);

  /// Au plus 10 pages (une page = des journées entières, coupée vers 1000 mouvements) : au-delà, réponse incomplète.
  static const _cashBookMaxPages = 10;

  @override
  Future<CashBook> fetchCashBook(Operator operator, {required String from, required String to}) async {
    final client = _client;
    if (!onlineCashBookSupported || client == null || !paired) throw const OfflineRefusal('Livre de caisse en ligne non disponible sur ce terminal.');
    if (!hasRight(operator, 'livre_caisse_voir')) throw const OfflineRefusal('Livre en ligne réservé aux gérants.');
    if (cashBookPeriodError(from, to, today, online: true) case final error?) throw OfflineRefusal(error);
    final pages = <Map<String, dynamic>>[];
    String? next;
    try {
      do {
        final page = await client.cashBook(from: from, to: to, operatorId: '${operator.id}', next: next);
        pages.add(page);
        next = (page['page'] as Map)['suite'] as String?;
      } while (next != null && pages.length < _cashBookMaxPages);
    } on V2Failure catch (e) {
      if (e.kind == V2FailureKind.unauthorized) await _failed(e);
      final motif = e.details is Map ? (e.details as Map)['motif'] : null;
      throw OfflineRefusal(switch ((e.kind, motif)) {
        (V2FailureKind.policy, 'droit_absent') => 'Livre en ligne réservé aux gérants (droit « Voir les rapports »).',
        (V2FailureKind.policy, _) => 'Le serveur de la boutique ne propose pas le livre de caisse en ligne.',
        (V2FailureKind.invalid, _) => e.message,
        (V2FailureKind.throttled, _) => 'Trop de demandes : réessayez dans un instant.',
        (V2FailureKind.unauthorized, _) => 'Terminal révoqué par la boutique : appairez-le de nouveau.',
        _ => 'Boutique injoignable : le livre local et la dernière copie en ligne restent consultables.',
      });
    }
    if (next != null) throw const OfflineRefusal('Période trop chargée : choisissez une période plus courte.');
    final first = pages.first;
    final merged = <String, dynamic>{
      ...first,
      'page': {'du': from, 'au': to, 'suite': null},
      'sessions': [for (final p in pages) ...(p['sessions'] as List)],
      'mouvements': [for (final p in pages) ...(p['mouvements'] as List)],
      'totaux_page': {
        for (final k in const ['entree_especes', 'sortie_especes', 'autres']) k: pages.fold<int>(0, (s, p) => s + ((p['totaux_page'] as Map)[k] as int)),
      },
    };
    await v2.write(V2Keys.cashBook, jsonEncode({'operateur_id': '${operator.id}', 'reponse': merged}));
    return CashBook.fromOnline(merged);
  }

  @override
  Future<CashBook?> cachedCashBook(Operator operator) async {
    final raw = await v2.read(V2Keys.cashBook);
    if (raw == null) return null;
    final Map stored;
    try {
      stored = jsonDecode(raw) as Map;
    } on FormatException {
      await v2.write(V2Keys.cashBook, null);
      return null;
    }
    final book = CashBook.fromOnline(stored['reponse'] as Map);
    final at = book.generatedAt;
    // Copie de plus de 30 jours : effacée (note A §5).
    if (at == null || now.difference(at) > const Duration(days: 30)) {
      await v2.write(V2Keys.cashBook, null);
      return null;
    }
    return canReadOnlineCashBook(operator) ? book : null;
  }

  /// La session serveur [serverSession] a-t-elle une clôture de ce terminal pas encore reflétée ou non intégrée ?
  /// Une clôture désigne sa session par l'uuid local de l'ouverture ou par celui du serveur.
  Future<bool> _closedLocallyMultiple(String serverSession) async {
    for (final row in await v2.operationsOfType('cloture_session')) {
      final state = row['etat'] as String;
      if (state == V2OperationState.rejected || state == V2OperationState.resolved) continue;
      final session = ((row['operation'] as Map)['contenu'] as Map)['session_uuid'] as String?;
      if (session == null) continue;
      if (_sameSession(session, serverSession)) return true;
      // Ouverture intégrée avant que le serveur ne rende sa correspondance : prudence, la session est close ici.
      if (state != V2OperationState.integrated && !_serverSessions.containsKey(session) && (await v2.operation(session))?['etat'] == V2OperationState.integrated) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<List<LocalSession>> localSessions() async {
    if (!paired) return const [];
    final list = <LocalSession>[];
    LocalSession? find(String? uuid) => list.where((s) => s.matches(uuid)).lastOrNull;
    String? reason(Map row) {
      final raison = row['raison'] as Map?;
      return waitingReasonLabel(raison?['code'] as String?) ?? raison?['message'] as String?;
    }

    for (final row in (await v2.operationRows()).reversed) {
      final operation = row['operation'] as Map;
      final content = operation['contenu'] as Map;
      final state = row['etat'] as String;
      switch (operation['type']) {
        case 'ouverture_session':
          final uuid = operation['uuid'] as String;
          list.add(LocalSession(
            uuid: uuid,
            serverUuid: _serverSessions[uuid],
            openedAt: DateTime.tryParse('${operation['cree_le']}')?.toLocal(),
            openerId: int.tryParse('${operation['operateur_id']}'),
            openingState: state,
            openingReason: reason(row),
          ));
        case 'cloture_session':
          final session = content['session_uuid'] as String;
          final target = find(session) ?? LocalSession(uuid: session);
          if (!list.contains(target)) list.add(target);
          target
            ..closingUuid = operation['uuid'] as String
            ..closingSessionUuid = session
            ..closedAt = DateTime.tryParse('${operation['cree_le']}')?.toLocal()
            ..closingState = state
            ..closingReason = reason(row);
        case 'cloture_journee':
          if (state == V2OperationState.rejected) continue;
          for (final uuid in (content['sessions'] as List).cast<String>()) {
            find(uuid)
              ?..dayClosureUuid = operation['uuid'] as String
              ..day = content['jour'] as String;
          }
      }
    }
    return list;
  }

  @override
  Future<String?> sessionOpeningBlocker() async {
    if (!multipleSessionsSupported) {
      // Sans la capacité, le serveur fusionnerait la nouvelle session dans celle restée ouverte : refus maintenu.
      final closing = await v2.read(V2Keys.closingOperation);
      if (closing != null && (await v2.operation(closing))?['etat'] == V2OperationState.arbitration) {
        return 'La clôture précédente attend un arbitrage de la boutique : faites-la traiter avant d’ouvrir une session.';
      }
      return null;
    }
    final waiting = _awaitingSessions;
    if (waiting >= localSessionsMax) return 'Connectez le poste pour synchroniser : $waiting sessions attendent la boutique.';
    return null;
  }

  @override
  Future<String> businessDay() async {
    final today = this.today;
    final last = (await v2.operationsOfType('cloture_journee'))
        .where((r) => r['etat'] != V2OperationState.rejected)
        .map((r) => ((r['operation'] as Map)['contenu'] as Map)['jour'] as String)
        .fold<String?>(null, (max, d) => max == null || d.compareTo(max) > 0 ? d : max);
    return last != null && last.compareTo(today) >= 0 ? nextDay(last) : today;
  }

  @override
  Future<String?> dayClosureBlocker(Operator? operator) async {
    if (!multipleSessionsSupported) return 'Clôture de journée non disponible sur ce terminal : clôturez la journée en ligne.';
    if (operator == null) return 'Identifiez le caissier.';
    if (!hasRight(operator, 'caisse_cloturer')) return '${operator.name} n’a pas le droit de clôturer.';
    if (sessionOpen) return 'Clôturez d’abord la session en cours.';
    if (!_closureSinceDay) return 'Aucune session clôturée depuis le dernier Z de journée.';
    return null;
  }

  @override
  Future<OfflineOperation> closeDay(Operator operator, {String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) return _view(existing);
    }
    if (await dayClosureBlocker(operator) case final refusal?) throw OfflineRefusal(refusal);
    final facts = (await closureFacts())!;
    if (facts.sessionsWithoutDay.isEmpty) throw const OfflineRefusal('Aucune session clôturée depuis le dernier Z de journée.');
    final context = ZContext.of(snapshot!, publishedCashCodes: await publishedCashCodes(), preSaleOrigins: await preSaleOrigins());
    final sessions = facts.sessionsWithoutDay;
    final detail = terminalDayDetail(facts, context, sessions);
    final summary = detail['summary'] as Map;
    final contract = zLocalSupported ? detailToContract(detail) : null;
    final day = await businessDay();
    final operation = await _record(operationUuid ?? _newUuid(), 'cloture_journee', operator, (_) => {
      'jour': day,
      'sessions': {for (final s in sessions) '${(s.closure!['contenu'] as Map)['session_uuid']}'}.toList(),
      'totaux': terminalDayTotals(sessions, context),
      'tickets': summary['tickets'] as int,
      'chiffre_affaires': summary['revenue'] as int,
      'detail': contract != null && v2.validator.validate(contract, r'donnees-z-local-1.json#/$defs/detail_cloture').isEmpty ? contract : null,
    });
    await _rebuild();
    await _afterWrite();
    return operation;
  });

  /// Lot Z local accordé par le serveur et reçu dans la projection (`z.local` avec `contrat.2_1`).
  bool get zLocalSupported => v2.zLocal && _serverOffers(CaisseV2Client.zLocalCapability);

  @override
  bool get editablePriceSupported => v2.contract21 && _serverOffers(CaisseV2Client.editablePriceCapability);

  // ------------------------------------------------------------------ Modifier un ticket (2.1 lot 11)

  @override
  bool get saleEditSupported =>
      v2.contract21 && _serverOffers(CaisseV2Client.saleEditCapability) && (_shopRules?['modification_ticket'] as Map?)?['actif'] == true;

  @override
  String? get saleEditUnavailable {
    if (!v2.contract21 || !_serverOffers(CaisseV2Client.saleEditCapability)) return 'Le serveur de la boutique ne propose pas encore cette fonction.';
    if ((_shopRules?['modification_ticket'] as Map?)?['actif'] != true) {
      return 'Option désactivée : Paramètres › Règles de gestion › Correction d’une vente.';
    }
    return null;
  }

  @override
  Future<OfflineOperation?> saleReplacement(String operationUuid) async {
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (operation['type'] != 'vente_modification' || row['etat'] == V2OperationState.rejected) continue;
      if (((operation['contenu'] as Map)['vente_ref'] as Map)['operation_uuid'] == operationUuid) return saleStatus(operation['uuid'] as String);
    }
    return null;
  }

  List<Operator> _editApprovers = const [];

  @override
  List<Operator> get editApprovers => _editApprovers;

  /// Vente (ou ticket de remplacement) déjà remplacée par une modification de ce terminal.
  Future<bool> _alreadyEdited(String operationUuid) async {
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (operation['type'] != 'vente_modification' || row['etat'] == V2OperationState.rejected) continue;
      if (((operation['contenu'] as Map)['vente_ref'] as Map)['operation_uuid'] == operationUuid) return true;
    }
    return false;
  }

  /// Retour hors ligne déjà fait sur cette vente.
  Future<bool> _returned(String operationUuid) async {
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (operation['type'] != 'retour' || row['etat'] == V2OperationState.rejected) continue;
      if (jsonEncode(operation['contenu']).contains(operationUuid)) return true;
    }
    return false;
  }

  @override
  String? saleEditBlocker(Operator? operator, OfflineOperation sale) {
    final unavailable = saleEditUnavailable;
    if (unavailable != null) return unavailable;
    if (operator == null) return 'Identifiez le caissier.';
    if (!hasRight(operator, 'vente')) return '${operator.name} n’a pas le droit de vendre.';
    if (!sale.isSale) return 'Seul un ticket de vente se modifie.';
    if (sale.status == OperationStatus.refused) return 'Ce ticket a été refusé par le serveur : il ne se modifie pas.';
    final content = sale.content;
    if (!_sameSession(content['session_uuid'] as String?, _sessionUuid) || !sessionOpen) return 'Seul un ticket de la session ouverte se modifie.';
    final window = (_shopRules?['modification_ticket'] as Map?)?['fenetre'] ?? 'same_day';
    final fuseau = _shopRules?['fuseau'] as String?;
    if (window == 'same_day' && PassDay.of(sale.date, fuseau) != PassDay.of(now, fuseau)) return 'Seul un ticket du jour se modifie.';
    if (content['par_pass'] == true) return 'Un ticket réglé par pass ne se modifie pas.';
    if (content['commande_restaurant'] == true) return 'Un ticket du restaurant ne se modifie pas ici.';
    return null;
  }

  @override
  Future<String?> saleEditCheck(Operator? operator, OfflineOperation sale) async {
    final blocker = saleEditBlocker(operator, sale);
    if (blocker != null) return blocker;
    if (await _alreadyEdited(sale.uuid)) return 'Ce ticket a déjà été modifié : modifiez le nouveau ticket.';
    if (await _returned(sale.uuid)) return 'Ce ticket a un retour : il ne se modifie plus.';
    return null;
  }

  /// Paiements effectifs d'une vente ou d'un ticket de remplacement : ceux de la vente d'origine, plus ou moins les
  /// différences réglées par les modifications successives.
  Future<List<({String code, int amount})>> _paymentsOf(Map operation) async {
    final content = operation['contenu'] as Map;
    if (operation['type'] == 'vente') {
      final byMethod = <String, int>{};
      for (final p in (content['paiements'] as List).cast<Map>()) {
        byMethod.update(p['moyen'] as String, (v) => v + (p['montant'] as int), ifAbsent: () => p['montant'] as int);
      }
      return [for (final e in byMethod.entries) (code: e.key, amount: e.value)];
    }
    final origin = await v2.operation(((content['vente_ref'] as Map)['operation_uuid'] as String?) ?? '');
    final base = origin == null ? <({String code, int amount})>[] : await _paymentsOf(origin['operation'] as Map);
    final settlement = content['reglement'] as Map;
    final method = settlement['moyen'] as String?;
    if (method == null) return base;
    final delta = settlement['sens'] == 'remboursement' ? -(settlement['montant'] as int) : settlement['montant'] as int;
    final out = [for (final p in base) p.code == method ? (code: p.code, amount: p.amount + delta) : p];
    if (!base.any((p) => p.code == method)) out.add((code: method, amount: delta));
    return [for (final p in out) if (p.amount != 0) p];
  }

  int _editPayable(List<CartLine> lines, int globalDiscount, int delivery) {
    try {
      return webTotals(
        lineBases: [for (final l in lines) l.base],
        lineDiscounts: [for (final l in lines) l.discount],
        globalDiscount: globalDiscount,
        vatRate: _vat?.rate ?? '0',
        vatIncluded: _vat?.included ?? true,
        delivery: delivery,
      ).payable;
    } on WebRuleRefusal catch (e) {
      throw OfflineRefusal(e.message);
    }
  }

  @override
  SaleEditPreview previewSaleEdit(OfflineOperation sale, List<CartLine> lines) {
    final content = sale.content;
    if (content['totaux'] is! Map) throw const OfflineRefusal('Ticket introuvable sur ce terminal.');
    final methods = [
      for (final p in (sale.content['paiements'] as List? ?? const []).cast<Map>()) (code: p['moyen'] as String, amount: (p['montant'] as num).toInt()),
    ];
    return SaleEditPreview(
      originalTotal: ((content['totaux'] as Map)['a_payer'] as num).toInt(),
      newTotal: lines.isEmpty ? 0 : _editPayable(lines, (content['remise_globale'] as int?) ?? 0, (content['livraison'] as int?) ?? 0),
      methods: methods,
    );
  }

  @override
  Future<OfflineOperation> recordSaleEdit(
    Operator cashier,
    OfflineOperation sale,
    List<CartLine> lines, {
    required Operator approver,
    String? method,
    String? reason,
    String? operationUuid,
  }) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        if ((existing['operation'] as Map)['type'] != 'vente_modification') throw const OfflineRefusal('Identifiant d’opération déjà utilisé.');
        return _view(existing);
      }
    }
    final s = _requireSelling();
    final blocker = saleEditBlocker(cashier, sale);
    if (blocker != null) throw OfflineRefusal(blocker);
    if (await _alreadyEdited(sale.uuid)) throw const OfflineRefusal('Ce ticket a déjà été modifié : modifiez le nouveau ticket.');
    if (await _returned(sale.uuid)) throw const OfflineRefusal('Ce ticket a un retour : il ne se modifie plus.');
    if (!_editApprovers.any((a) => a.id == approver.id)) throw const OfflineRefusal('Ce responsable ne peut pas autoriser une modification de ticket.');
    if (lines.isEmpty) throw const OfflineRefusal('Le nouveau ticket doit garder au moins un article.');
    final motif = reason?.trim();
    if ((motif?.length ?? 0) > 500) throw const OfflineRefusal('Motif trop long (500 caractères au plus).');
    final origin = ((await v2.operation(sale.uuid))?['operation'] as Map?)?['contenu'] as Map? ?? (throw const OfflineRefusal('Ticket introuvable sur ce terminal.'));
    final preview = previewSaleEdit(sale, lines);
    if (preview.newTotal <= 0) throw const OfflineRefusal('Le nouveau ticket ne peut pas être à 0.');
    String? settlementMethod;
    if (preview.difference != 0) {
      final codes = [for (final m in preview.methods) m.code];
      settlementMethod = method ?? (codes.length == 1 ? codes.single : null);
      if (settlementMethod == null || !codes.contains(settlementMethod)) {
        throw const OfflineRefusal('Choisissez le moyen de paiement de la vente d’origine pour régler la différence.');
      }
      if (preview.difference < 0 && (preview.methods.firstWhere((m) => m.code == settlementMethod).amount) < -preview.difference) {
        throw const OfflineRefusal('Le remboursement dépasse ce qui a été payé avec ce moyen : choisissez-en un autre.');
      }
    }
    _requireRight(cashier, 'vente', 'vendre');
    _checkEnteredPrices(cashier, lines, const SaleExtras());
    if (lines.any((l) => l.discount > 0)) _requireRight(cashier, 'remise', 'accorder une remise');
    for (final l in lines) {
      if (l.discount > enterableLineDiscount(cashier, l.base)) throw OfflineRefusal('Remise sur « ${l.label} » au-delà du plafond de ${cashier.name}.');
    }
    final allocation = allocateLots(s, lines);
    final cart = [for (final l in lines) ..._cartLines(l, allocation[l])];
    final builder = V2SaleBuilder(products: _products, packagings: _packagings, revisions: _revisions, newUuid: _newUuid);
    final extras = SaleExtras(globalDiscount: (origin['remise_globale'] as int?) ?? 0, delivery: (origin['livraison'] as int?) ?? 0);
    final uuid = operationUuid ?? _newUuid();
    final epoch = _device['epoque'];
    await rememberTicketModel(uuid);
    final operation = await _record(uuid, 'vente_modification', cashier, (sequence) {
      final built = builder.content(
        numberLocal: _localSaleNumber(epoch, sequence),
        draftUuid: _newUuid(),
        sessionUuid: origin['session_uuid'] as String,
        cart: cart,
        payments: [V2Payment(method: settlementMethod ?? preview.methods.first.code, amount: preview.newTotal)],
        vat: _vat!,
        extras: extras,
        revision21: v2.contract21,
      );
      // Variations nettes : ce qui revient en stock (lignes d'origine) moins ce qui part (nouveau ticket).
      final net = <String, int>{};
      final keys = <String, (String, String?)>{};
      void add(Map m, int sign) {
        final key = '${m['produit_uuid']}|${m['lot_uuid']}';
        keys[key] = (m['produit_uuid'] as String, m['lot_uuid'] as String?);
        final variation = m['variation'] as String;
        net[key] = (net[key] ?? 0) + sign * (variation.startsWith('-') ? -Decimal6.parse(variation.substring(1)) : Decimal6.parse(variation));
      }
      for (final m in (origin['mouvements'] as List).cast<Map>()) {
        add(m, -1);
      }
      for (final m in (built['mouvements'] as List).cast<Map>()) {
        add(m, 1);
      }
      return {
        'vente_ref': {'operation_uuid': sale.uuid, 'vente_uuid': null, 'numero': sale.number},
        'numero_local': built['numero_local'],
        'session_uuid': built['session_uuid'],
        'tva': built['tva'],
        'lignes': built['lignes'],
        'remise_globale': built['remise_globale'],
        'livraison': built['livraison'],
        'totaux': built['totaux'],
        'a_payer_origine': preview.originalTotal,
        'difference': preview.difference,
        'reglement': {'moyen': settlementMethod, 'sens': preview.direction, 'montant': preview.difference.abs(), 'reference': null},
        'motif': motif == null || motif.isEmpty ? null : motif,
        'autorisation': {'approbateur_id': '${approver.id}', 'preuve': 'code_local|${now.toUtc().toIso8601String().substring(0, 19)}Z'},
        'mouvements': [
          for (final e in net.entries)
            if (e.value != 0) {'mouvement_uuid': _newUuid(), 'produit_uuid': keys[e.key]!.$1, 'lot_uuid': keys[e.key]!.$2, 'variation': Decimal6.format(e.value)},
        ],
      };
    }, calculation: v2.contract21 ? '2' : '1');
    if (allocation.isNotEmpty) await _rebuild();
    await _afterWrite();
    return operation;
  });

  // ------------------------------------------------------------------ Catalogue hors connexion (2.1 lot 10)

  @override
  bool get productCreationSupported => v2.contract21 && _serverOffers(CaisseV2Client.productCreateCapability);

  @override
  bool get productEditSupported => v2.contract21 && _serverOffers(CaisseV2Client.productEditCapability);

  /// État local par uuid de produit (`cree_local`, `modifie_local`, `conflit`), calculé à la reconstruction.
  Map<String, String> _localStates = const {};
  List<({String uuid, String name})> _categoryChoices = const [];

  @override
  List<({String uuid, String name})> get productCategories => _categoryChoices;

  static const _productOperations = {'creation_produit', 'modification_produit'};

  /// Arbitrages qui sont des conflits à trancher (note A §6) ; les autres `produit.*` sont des refus.
  static const _conflictCodes = {'produit.correspondance', 'produit.conflit_champs'};

  /// Uuid local d'une création rattachée → produit existant (note A §7), gardés sans limite.
  Map<String, String> _productAliases = const {};

  static String _arbitrationState(Map? reason) => _conflictCodes.contains(reason?['code']) ? 'conflit' : 'refuse';

  Future<Map<String, dynamic>?> _productResult(String operationUuid) async {
    final raw = await v2.read('${V2Keys.productResultPrefix}$operationUuid');
    return raw == null ? null : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  /// Superpose au catalogue reçu les créations et modifications de ce terminal qui ne sont pas encore publiées :
  /// création en attente ou à arbitrer (vendable ici), modification en attente (valeurs `apres` affichées). Une création
  /// rattachée à un autre produit disparaît : le produit du serveur la remplace, les ventes déjà faites restent telles.
  Future<Map<String, String>> _catalogueOverlay(Map<String, Map<String, dynamic>> products, Map<String, Map<String, dynamic>> barcodes) async {
    final states = <String, String>{};
    final aliases = <String, String>{};
    final rows = (await v2.operationRows()).reversed.where((r) => _productOperations.contains((r['operation'] as Map)['type']));
    for (final row in rows) {
      if ((row['operation'] as Map)['type'] == 'creation_produit' && row['etat'] == V2OperationState.integrated) {
        final local = ((row['operation'] as Map)['contenu'] as Map)['produit_uuid'] as String;
        final canonical = (await _productResult((row['operation'] as Map)['uuid'] as String))?['produit_uuid_canonique'] as String?;
        if (canonical != null && canonical != local) aliases[local] = canonical;
      }
      final operation = row['operation'] as Map;
      final content = operation['contenu'] as Map;
      final uuid = content['produit_uuid'] as String;
      final state = row['etat'] as String;
      if (state == V2OperationState.rejected || state == V2OperationState.resolved) continue;
      final pending = V2OperationState.unsent.contains(state) || state == V2OperationState.received;
      final integratedAt = state == V2OperationState.integrated ? DateTime.tryParse('${row['maj_le']}') : null;
      // Intégrée depuis peu : le journal n'a peut-être pas encore publié la fiche ; la version locale reste affichée.
      final fresh = integratedAt != null && now.difference(integratedAt) < _publicationDelay;
      if (operation['type'] == 'creation_produit') {
        if (products.containsKey(uuid)) continue;
        if (!pending && state != V2OperationState.arbitration && !fresh) continue;
        if (fresh && ((await _productResult(operation['uuid'] as String))?['produit_uuid_canonique'] ?? uuid) != uuid) continue;
        products[uuid] = {
          'nom': content['nom'],
          'reference': content['reference'],
          'categorie': null,
          'categorie_uuid': content['categorie_uuid'],
          'prix': content['prix'],
          'prix_gros': content['prix_gros'],
          'gros_quantite_min': content['gros_quantite_min'],
          'stock_illimite': content['stock_illimite'],
          'actif': true,
          'vente_locale': true,
          'marque': null,
          'fournisseur': null,
          'fournisseur_uuid': content['fournisseur_uuid'],
          'unite': null,
          'favori': false,
          'promotions': const <Map<String, dynamic>>[],
          'image': null,
          'seuil_alerte': null,
          'cree_le': operation['cree_le'],
        };
        for (final code in (content['codes_barres'] as List).cast<String>()) {
          barcodes['local:$uuid:$code'] = {'code': code, 'produit_uuid': uuid, 'conditionnement_uuid': null};
        }
        states[uuid] = state == V2OperationState.arbitration ? _arbitrationState(row['raison'] as Map?) : 'cree_local';
      } else {
        final target = products[uuid];
        if (target == null) continue;
        if (state == V2OperationState.arbitration) {
          states[uuid] = _arbitrationState(row['raison'] as Map?);
          continue;
        }
        if (!pending && !fresh) continue;
        products[uuid] = {
          ...target,
          for (final f in (content['champs'] as Map).entries) f.key as String: (f.value as Map)['apres'],
        };
        states.putIfAbsent(uuid, () => 'modifie_local');
      }
    }
    _productAliases = aliases;
    return states;
  }

  // ------------------------------------------------------------------ Référentiels sur le poste (2.1 lot 18)

  static const _referenceOperations = {'creation_categorie': 'categorie_uuid', 'creation_fournisseur': 'fournisseur_uuid'};

  /// Uuid local d'une catégorie ou d'un fournisseur créé ici → uuid du serveur (`details.*_uuid_canonique`).
  Map<String, String> _referenceAliases = const {};

  /// Fournisseurs proposés (actifs publiés + créations locales pas encore reconnues).
  List<ReferenceChoice> _supplierChoices = const [];
  List<ReferenceChoice> _localCategories = const [];

  @override
  bool get referencesSupported => v2.contract21 && _serverOffers(CaisseV2Client.referencesCapability);

  @override
  List<ReferenceChoice> get categoryChoices => [
    for (final c in _categoryChoices) _localCategories.where((l) => l.uuid == c.uuid).firstOrNull ?? ReferenceChoice(uuid: c.uuid, name: c.name),
  ];

  @override
  List<ReferenceChoice> get supplierChoices => referencesSupported ? _supplierChoices : const [];

  /// Uuid d'un référentiel tel que le serveur le connaît (alias local résolu).
  String? _reference(String? uuid) => uuid == null ? null : (_referenceAliases[uuid] ?? uuid);

  /// Superpose aux catégories et fournisseurs publiés les créations de ce poste : en attente ou à arbitrer, la fiche locale
  /// est proposée sous son uuid ; intégrée, son uuid devient un alias de celui du serveur (la fiche du serveur, peut-être
  /// écrite autrement s'il l'a rattachée, est affichée dès qu'elle est publiée).
  Future<void> _referenceOverlay(Map<String, Map<String, dynamic>> categories, Map<String, Map<String, dynamic>> suppliers) async {
    final aliases = <String, String>{};
    final localCategories = <ReferenceChoice>[];
    final localSuppliers = <ReferenceChoice>[];
    for (final row in (await v2.operationRows()).reversed) {
      final operation = row['operation'] as Map;
      final key = _referenceOperations[operation['type']];
      if (key == null) continue;
      final content = operation['contenu'] as Map;
      final uuid = content[key] as String;
      final state = row['etat'] as String;
      final supplier = key == 'fournisseur_uuid';
      final target = supplier ? suppliers : categories;
      final result = await _productResult(operation['uuid'] as String);
      final canonical = result?[supplier ? 'fournisseur_uuid_canonique' : 'categorie_uuid_canonique'] as String?;
      if (state == V2OperationState.integrated && canonical != null) {
        if (canonical != uuid) aliases[uuid] = canonical;
        if (target.containsKey(canonical)) continue;
        // Intégrée, pas encore publiée : la fiche locale tient lieu de celle du serveur, sous l'uuid canonique.
        target[canonical] = {'nom': content['nom'], 'telephone': content['telephone'], 'actif': true, 'ordre': 1 << 30};
        continue;
      }
      if (state == V2OperationState.rejected || state == V2OperationState.resolved || target.containsKey(uuid)) continue;
      final local = state == V2OperationState.arbitration ? 'a_verifier' : 'a_synchroniser';
      target[uuid] = {'nom': content['nom'], 'telephone': content['telephone'], 'actif': true, 'ordre': 1 << 30};
      final choice = ReferenceChoice(uuid: uuid, name: content['nom'] as String, phone: content['telephone'] as String?, local: local);
      (supplier ? localSuppliers : localCategories).add(choice);
    }
    _referenceAliases = aliases;
    _localCategories = localCategories;
    _supplierChoices = [
      for (final e in suppliers.entries.where((s) => s.value['actif'] == true).toList()
        ..sort((a, b) => '${a.value['nom']}'.toLowerCase().compareTo('${b.value['nom']}'.toLowerCase())))
        localSuppliers.where((l) => l.uuid == e.key).firstOrNull ?? ReferenceChoice(uuid: e.key, name: e.value['nom'] as String, phone: e.value['telephone'] as String?),
    ];
  }

  @override
  Future<ReferenceChoice> createCategory(Operator operator, String name, {String? operationUuid}) =>
      _createReference(operator, 'creation_categorie', name, null, operationUuid, categoryCreateBlocker(operator), () => categoryChoices);

  @override
  Future<ReferenceChoice> createSupplier(Operator operator, String name, {String? phone, String? operationUuid}) =>
      _createReference(operator, 'creation_fournisseur', name, phone, operationUuid, supplierCreateBlocker(operator), () => _supplierChoices);

  Future<ReferenceChoice> _createReference(Operator operator, String type, String rawName, String? rawPhone, String? operationUuid, String? blocker,
      List<ReferenceChoice> Function() choices) => serialized(() async {
    final key = _referenceOperations[type]!;
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        final operation = existing['operation'] as Map;
        if (operation['type'] != type) throw const OfflineRefusal('Identifiant d’opération déjà utilisé.');
        final uuid = _reference((operation['contenu'] as Map)[key] as String)!;
        return choices().where((c) => c.uuid == uuid).firstOrNull ??
            ReferenceChoice(uuid: uuid, name: (operation['contenu'] as Map)['nom'] as String, phone: (operation['contenu'] as Map)['telephone'] as String?);
      }
    }
    _requireCatalogue(blocker);
    final name = CatalogueValidation.referenceName(rawName, type == 'creation_categorie' ? 'de la catégorie' : 'du fournisseur');
    final phone = type == 'creation_fournisseur' ? CatalogueValidation.phone(rawPhone) : null;
    // Même nom déjà proposé (sans casse) : on le reprend, comme le serveur le rattacherait.
    final same = choices().where((c) => c.name.trim().toLowerCase() == name.toLowerCase()).firstOrNull;
    if (same != null) return same;
    final uuid = _newUuid();
    await _record(operationUuid ?? _newUuid(), type, operator, (_) => {
      key: uuid,
      'nom': name,
      if (type == 'creation_fournisseur') 'telephone': phone,
    });
    await _rebuild();
    await _afterWrite();
    return choices().firstWhere((c) => c.uuid == uuid);
  });

  @override
  ProductFields? productFields(int productId) {
    final uuid = _productUuids[productId];
    final p = uuid == null ? null : _products[uuid];
    if (uuid == null || p == null) return null;
    return ProductFields(
      productId: productId,
      uuid: uuid,
      name: p['nom'] as String,
      reference: p['reference'] as String?,
      barcodes: [for (final c in snapshot?.products.where((x) => x.id == productId).firstOrNull?.codes ?? const <ProductCode>[]) if (c.packagingId == null) c.code],
      categoryUuid: _reference(p['categorie_uuid'] as String?),
      supplierUuid: _reference(p['fournisseur_uuid'] as String?),
      price: (p['prix'] as num).toInt(),
      wholesalePrice: (p['prix_gros'] as num?)?.toInt(),
      wholesaleMin: p['gros_quantite_min'] as String?,
      unlimitedStock: p['stock_illimite'] == true,
      localState: _localStates[uuid],
    );
  }

  void _requireCatalogue(String? blocker) {
    _requireSelling(allowWithoutSession: true);
    if (blocker != null) throw OfflineRefusal(blocker);
  }

  Future<Product> _productAfterWrite(String uuid) async {
    await _rebuild();
    await _afterWrite();
    final id = _ids[uuid];
    return snapshot!.products.firstWhere((p) => p.id == id);
  }

  @override
  Future<Product> createProduct(Operator operator, NewProduct product, {String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        final operation = existing['operation'] as Map;
        if (operation['type'] != 'creation_produit') throw const OfflineRefusal('Identifiant d’opération déjà utilisé.');
        final id = _ids[(operation['contenu'] as Map)['produit_uuid']];
        final found = snapshot?.products.where((p) => p.id == id).firstOrNull;
        if (found != null) return found;
        throw const OfflineRefusal('Produit déjà enregistré, plus au catalogue local.');
      }
    }
    _requireCatalogue(productCreateBlocker(operator));
    final name = CatalogueValidation.name(product.name);
    final reference = CatalogueValidation.reference(product.reference);
    final codes = CatalogueValidation.barcodes(product.barcodes);
    final price = CatalogueValidation.amount(product.price, 'Prix de vente');
    final purchase = CatalogueValidation.optionalAmount(product.purchasePrice, 'Prix d’achat');
    final wholesale = CatalogueValidation.optionalAmount(product.wholesalePrice, 'Prix de gros');
    final minimum = CatalogueValidation.quantity(product.wholesaleMin);
    if (wholesale != null && wholesale > price) throw const OfflineRefusal('Le prix de gros ne peut pas dépasser le prix de vente.');
    final category = _reference(product.categoryUuid);
    if (category != null && !_categoryChoices.any((c) => c.uuid == category)) throw const OfflineRefusal('Catégorie inconnue sur ce terminal.');
    final supplier = _reference(product.supplierUuid);
    if (supplier != null && !referencesSupported) throw const OfflineRefusal('Fournisseur non disponible sur ce terminal (serveur sans référentiels).');
    if (supplier != null && !_supplierChoices.any((s) => s.uuid == supplier)) throw const OfflineRefusal('Fournisseur inconnu sur ce terminal.');
    for (final code in codes) {
      final used = snapshot?.byCode(code);
      if (used != null) throw OfflineRefusal('Code-barres « $code » déjà utilisé par « ${used.$1.name} ».', code: CatalogueValidation.codeUsed);
    }
    final uuid = _newUuid();
    await _record(operationUuid ?? _newUuid(), 'creation_produit', operator, (_) => {
      'produit_uuid': uuid,
      'nom': name,
      'reference': reference,
      'codes_barres': codes,
      'categorie_uuid': category,
      'fournisseur_uuid': ?supplier,
      'prix': price,
      'prix_achat': purchase,
      'prix_gros': wholesale,
      'gros_quantite_min': minimum,
      // Produit créé sur le poste : toujours en stock illimité (décision du responsable, 22/11 ; le serveur l'impose).
      'stock_illimite': true,
    });
    return _productAfterWrite(uuid);
  });

  /// Champs modifiables ; `fournisseur_uuid` s'y ajoute avec la capacité `referentiels.creation` (lot 18).
  static const _editableFields = {'nom', 'reference', 'categorie_uuid', 'prix', 'prix_gros', 'gros_quantite_min'};

  @override
  Future<Product> updateProduct(Operator operator, int productId, Map<String, Object?> changes, {String? operationUuid, Map<String, Object?>? expected}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        if ((existing['operation'] as Map)['type'] != 'modification_produit') throw const OfflineRefusal('Identifiant d’opération déjà utilisé.');
        final found = snapshot?.products.where((p) => p.id == productId).firstOrNull;
        if (found != null) return found;
        throw const OfflineRefusal('Produit inconnu sur ce terminal.', code: CatalogueValidation.unknownProduct);
      }
    }
    _requireCatalogue(productEditBlocker(operator));
    final uuid = _productUuids[productId];
    final current = uuid == null ? null : _products[uuid];
    if (uuid == null || current == null) throw const OfflineRefusal('Produit inconnu sur ce terminal.', code: CatalogueValidation.unknownProduct);
    final unknown = changes.keys.where((k) => !_editableFields.contains(k) && !(k == 'fournisseur_uuid' && referencesSupported));
    Object? seen(String key) => key == 'categorie_uuid' || key == 'fournisseur_uuid' ? _reference(current[key] as String?) : current[key];
    if (expected != null && changes.keys.any((key) => !expected.containsKey(key) || (seen(key) != expected[key] && current[key] != expected[key]))) {
      throw const OfflineRefusal('La fiche a changé depuis son ouverture. Fermez puis rouvrez-la avant de modifier.', code: 'produit_modifie_depuis_lecture');
    }
    if (unknown.isNotEmpty) throw OfflineRefusal('Champ non modifiable : ${unknown.join(', ')}.');
    final next = <String, Object?>{};
    for (final e in changes.entries) {
      next[e.key] = switch (e.key) {
        'nom' => CatalogueValidation.name('${e.value ?? ''}'),
        'reference' => CatalogueValidation.reference(e.value as String?),
        'categorie_uuid' => switch (_reference(e.value as String?)) {
            final c? when !_categoryChoices.any((x) => x.uuid == c) && c != _reference(current['categorie_uuid'] as String?) => throw const OfflineRefusal('Catégorie inconnue sur ce terminal.'),
            final c => c,
          },
        // Fournisseur (lot 18) : actif ou créé ici ; un fournisseur inactif déjà lié reste accepté.
        'fournisseur_uuid' => switch (_reference(e.value as String?)) {
            final s? when !_supplierChoices.any((x) => x.uuid == s) && s != _reference(current['fournisseur_uuid'] as String?) => throw const OfflineRefusal('Fournisseur inconnu sur ce terminal.'),
            final s => s,
          },
        'prix' => CatalogueValidation.amount(e.value as int?, 'Prix de vente'),
        'prix_gros' => CatalogueValidation.optionalAmount(e.value as int?, 'Prix de gros'),
        _ => CatalogueValidation.quantity(e.value as String?),
      };
    }
    final wholesale = next.containsKey('prix_gros') ? next['prix_gros'] as int? : (current['prix_gros'] as num?)?.toInt();
    final price = next.containsKey('prix') ? next['prix'] as int : (current['prix'] as num).toInt();
    if (wholesale != null && wholesale > price) throw const OfflineRefusal('Le prix de gros ne peut pas dépasser le prix de vente.');
    // Valeur connue du terminal : uuid local d'une catégorie ou d'un fournisseur remplacé par l'uuid du serveur (lot 18).
    Object? known(String key) => key == 'categorie_uuid' || key == 'fournisseur_uuid' ? _reference(current[key] as String?) : current[key];
    final fields = {
      for (final e in next.entries)
        if (known(e.key) != e.value) e.key: {'avant': known(e.key), 'apres': e.value},
    };
    if (fields.isEmpty) throw const OfflineRefusal('Aucun changement à enregistrer.', code: CatalogueValidation.noChange);
    final revision = (await v2.revisions('produit'))[uuid];
    await _record(operationUuid ?? _newUuid(), 'modification_produit', operator, (_) => {
      'produit_uuid': uuid,
      'revision_base': revision,
      'champs': fields,
    });
    return _productAfterWrite(uuid);
  });

  @override
  Future<List<CatalogueChange>> catalogueChanges() async {
    final changes = <CatalogueChange>[];
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (!_productOperations.contains(operation['type'])) continue;
      final content = operation['contenu'] as Map;
      final uuid = content['produit_uuid'] as String;
      final result = await _productResult(operation['uuid'] as String);
      final state = row['etat'] as String;
      final reason = row['raison'] as Map?;
      final creation = operation['type'] == 'creation_produit';
      final canonical = result?['produit_uuid_canonique'] as String?;
      final id = _ids[canonical ?? uuid] ?? _ids[uuid];
      changes.add(CatalogueChange(
        operationUuid: operation['uuid'] as String,
        kind: creation ? 'creation' : 'modification',
        productUuid: uuid,
        productId: id != null && (snapshot?.products.any((p) => p.id == id) ?? false) ? id : null,
        name: creation
            ? content['nom'] as String
            : ((content['champs'] as Map)['nom'] as Map?)?['apres'] as String? ?? (_products[uuid]?['nom'] as String? ?? 'Produit'),
        state: switch (state) {
          V2OperationState.toSend || V2OperationState.sendUnknown || V2OperationState.received => 'a_synchroniser',
          V2OperationState.arbitration => _arbitrationState(reason),
          V2OperationState.rejected || V2OperationState.resolved => 'refuse',
          _ => creation && canonical != null && canonical != uuid ? 'rattache' : 'integre',
        },
        reason: reason?['message'] as String?,
        canonicalUuid: canonical,
        decision: (result?['produit_resolution'] as Map?)?['decision'] as String?,
        createdAt: DateTime.tryParse('${operation['cree_le']}'),
      ));
    }
    return changes;
  }

  @override
  Future<Set<String>> publishedCashCodes() async => {
    for (final m in (await v2.entities('moyen_paiement')).values) if (m['especes'] == true && m['code'] is String) m['code'] as String,
  };

  /// Règle `regles.prevente.z_acompte = "moyen_origine"` publiée (seulement si ce poste annonce `prevente.ventilation`).
  bool get preSaleVentilation =>
      preSaleSupported && _serverOffers(CaisseV2Client.preSaleVentilationCapability) && (_shopRules?['prevente'] as Map?)?['z_acompte'] == 'moyen_origine';

  /// Origine des acomptes : preuve locale de création (moins les remboursements locaux), sinon `acompte_moyen` de la
  /// prévente publiée. Une prévente sans origine connue n'y figure pas : son acompte reste « Acompte prévente ».
  @override
  Future<Map<String, Map<String, int>>?> preSaleOrigins() async {
    if (!preSaleVentilation) return null;
    final origins = <String, Map<String, int>>{};
    for (final e in (await v2.entities('prevente')).entries) {
      final method = e.value['acompte_moyen'];
      final amount = e.value['acompte'];
      if (method is String && amount is int && amount > 0) origins[e.key] = {method: amount};
    }
    for (final row in await v2.operationsOfType('prevente_creer')) {
      final c = (row['operation'] as Map)['contenu'] as Map;
      final method = c['acompte_moyen'];
      final amount = c['acompte'];
      if (method is String && amount is int && amount > 0) origins[c['prevente_uuid'] as String] = {method: amount};
    }
    for (final row in await v2.operationsOfType('prevente_annuler')) {
      final c = (row['operation'] as Map)['contenu'] as Map;
      final refund = c['remboursement'];
      final own = origins[c['prevente_uuid']];
      if (refund is! Map || own == null) continue;
      final method = '${refund['moyen']}';
      own[method] = (own[method] ?? 0) - ((refund['montant'] as num?)?.toInt() ?? 0);
    }
    return origins;
  }

  /// Bloc de détail de la session ouverte, au format du contrat, tel que le Z de session l'imprimera ; null s'il ne
  /// peut être calculé ou n'est pas conforme (la clôture part alors sans détail : le serveur calcule le sien).
  Future<Map<String, dynamic>?> _closingDetail() async {
    final facts = await closureFacts();
    final s = snapshot;
    final open = facts?.openSession;
    if (facts == null || s == null || open == null) return null;
    final detail = detailToContract(sessionDetail(facts, open, ZContext.of(s, publishedCashCodes: await publishedCashCodes())));
    return v2.validator.validate(detail, r'donnees-z-local-1.json#/$defs/detail_cloture').isEmpty ? detail : null;
  }

  /// Audit d'une édition provisoire (`edition_pre_x`, `edition_pre_z`) : seulement avec `z.local`, jamais bloquant.
  @override
  Future<void> recordEdition(Operator operator, ClosureDocument document, {String? operationUuid}) async {
    final type = document.editionType;
    final content = document.edition;
    if (type == null || content == null || !paired || !zLocalSupported) return;
    try {
      await serialized(() async {
        // UUID imposé déjà présent dans la file : édition déjà journalisée (rejeu après redémarrage), rien de plus.
        if (operationUuid != null && await v2.operation(operationUuid) != null) return;
        await _record(operationUuid ?? _newUuid(), type, operator, (_) => content);
      });
      await _afterWrite();
    } on OfflineRefusal {
      // Audit seulement : une édition non conforme n'empêche ni l'impression ni la clôture.
    }
  }

  @override
  Future<OfflineOperation?> lastClosure() async {
    final uuid = await v2.read(V2Keys.closingOperation);
    final row = uuid == null ? null : await v2.operation(uuid);
    return row == null ? null : _view(row);
  }

  @override
  Future<ClosureFacts?> closureFacts() async {
    if (!paired) return null;
    // Ordre chronologique, opérations rejetées exclues (comme l'attendu de la clôture).
    final rows = (await v2.operationRows()).reversed.toList();
    final operations = [
      for (final row in rows)
        if (row['etat'] != V2OperationState.rejected) row['operation'] as Map,
    ];
    final states = {for (final row in rows) if ((row['operation'] as Map)['type'] == 'cloture_session') '${(row['operation'] as Map)['uuid']}': row['etat'] as String};
    final session = snapshot?.session;
    final server = session == null ? null : (await v2.entities('session'))['session:${_device['terminal_uuid']}'];
    final open = session == null ? null : {'session_uuid': session['session_uuid'], 'operateur_id': session['operateur_id'], 'ouverte_le': server?['session_uuid'] == session['session_uuid'] ? server!['ouverte_le'] : null};
    final categories = <String, String>{};
    final names = <String, String>{};
    for (final e in _products.entries) {
      final product = snapshot?.byId(_ids[e.key] ?? -1);
      if (product?.category case final String c when c.isNotEmpty) categories[e.key] = c;
      names[e.key] = product?.name ?? '${e.value['nom'] ?? ''}';
    }
    final aliases = {for (final e in _serverSessions.entries) e.value: e.key};
    final sessions = sessionsFromOperations(operations, openSession: open, aliases: aliases);
    for (final s in sessions) {
      if (s.closure != null) s.closureState = states['${s.closure!['uuid']}'];
    }
    // Lot Z local : fond et retours en ligne de la session (z.session), journée du point de vente (z.journee).
    final terminal = _device['terminal_uuid'] as String?;
    Map? day;
    if (zLocalSupported) {
      final publishedSession = (await v2.entities('z.session'))['z_session:$terminal'];
      applyZSession(sessions, publishedSession == null ? null : {
        ...publishedSession,
        'session_uuid': aliases[publishedSession['session_uuid']] ?? publishedSession['session_uuid'],
      });
      day = (await v2.entities('z.journee')).values.where((d) => ((d['terminaux'] as List?) ?? const []).contains(terminal)).firstOrNull;
    }
    return ClosureFacts(
      sessions: sessions,
      openSessionUuid: sessionOpen ? (aliases[_sessionUuid] ?? _sessionUuid) : null,
      categories: categories,
      productNames: names,
      zDay: day,
      terminalUuid: terminal,
      journalStale: await _journalStale(),
      dayClosures: [for (final o in operations) if (o['type'] == 'cloture_journee') o],
    );
  }

  /// Dernière lecture du journal échouée, absente ou plus vieille que trois fois `delais.changements_secondes`.
  Future<bool> _journalStale() async {
    if (await v2.read(V2Keys.journalFailed) != null) return true;
    final at = DateTime.tryParse(await v2.read(V2Keys.journalAt) ?? '');
    if (at == null) return true;
    final seconds = ((_state?['delais'] as Map?)?['changements_secondes'] as int?) ?? 60;
    return now.difference(at) > Duration(seconds: 3 * seconds);
  }

  bool _serverOffers(String capability) => (_state?['capacites_serveur'] as List?)?.contains(capability) ?? false;

  @override
  bool get customersSupported => saleExtrasSupported && _serverOffers(CaisseV2Client.customerReadCapability);

  @override
  bool canCreateCustomer(Operator operator) =>
      customersSupported && _serverOffers(CaisseV2Client.customerCreateCapability) && hasRight(operator, 'clients_creer');

  /// Clients publiés et créations en cours ; rechargés après chaque synchronisation.
  List<Customer>? _customers;

  /// Uuid créés sur ce terminal, encore valables après une fusion : le serveur les garde en alias, sans limite.
  Set<String> _ownCustomers = const {};

  Future<List<Customer>> _loadCustomers() async {
    if (_customers != null) return _customers!;
    final customers = [
      for (final e in (await v2.entities('client')).entries)
        if (e.value['actif'] == true && e.value['type'] != 'passage') Customer(uuid: e.key, name: e.value['nom'] as String, phone: e.value['telephone'] as String?),
    ];
    final published = {for (final c in customers) c.uuid};
    final phones = {for (final c in customers) normalizePhone(c.phone)};
    final own = <String>{};
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (operation['type'] != 'creation_client' || row['etat'] == V2OperationState.rejected) continue;
      final content = operation['contenu'] as Map;
      own.add(content['client_uuid'] as String);
      if (published.contains(content['client_uuid'])) continue;
      // Intégrée : la fiche arrive par le journal, sous cet uuid ou sous celui de la fiche fusionnée (même téléphone).
      if (row['etat'] == V2OperationState.integrated || row['etat'] == V2OperationState.resolved) {
        final integrated = DateTime.tryParse('${row['maj_le']}');
        final phone = normalizePhone(content['telephone'] as String?);
        if (integrated == null || now.difference(integrated) >= _publicationDelay || (phone != null && phones.contains(phone))) continue;
      }
      customers.add(Customer(uuid: content['client_uuid'] as String, name: content['nom'] as String, phone: content['telephone'] as String?, pending: true));
    }
    customers.sort((a, b) => fold(a.name).compareTo(fold(b.name)));
    _ownCustomers = own;
    return _customers = customers;
  }

  @override
  Future<List<Customer>> searchCustomers(String query, {int limit = 30}) async {
    if (!customersSupported) return const [];
    final text = fold(query.trim());
    final digits = query.replaceAll(RegExp(r'\D'), '');
    final hits = (await _loadCustomers()).where(
      (c) => text.isEmpty || fold(c.name).contains(text) || (digits.isNotEmpty && (c.phone ?? '').replaceAll(RegExp(r'\D'), '').contains(digits)),
    );
    return hits.take(limit).toList();
  }

  @override
  Future<Customer> createCustomer(Operator operator, {required String name, String? phone, String? operationUuid}) => serialized(() async {
    if (operationUuid != null) {
      if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant d’opération invalide (UUID en minuscules attendu).');
      final existing = await v2.operation(operationUuid);
      if (existing != null) {
        final content = (existing['operation'] as Map)['contenu'] as Map;
        return Customer(uuid: content['client_uuid'] as String, name: content['nom'] as String, phone: content['telephone'] as String?, pending: true);
      }
    }
    _requireSelling(allowWithoutSession: true);
    if (!customersSupported || !_serverOffers(CaisseV2Client.customerCreateCapability)) throw const OfflineRefusal('Création de client non disponible sur ce terminal.');
    _requireRight(operator, 'clients_creer', 'créer un client');
    final nom = name.trim();
    if (nom.isEmpty || nom.length > 160) throw const OfflineRefusal('Indiquez le nom du client (160 caractères au plus).');
    final entered = phone?.trim() ?? '';
    final normalized = normalizePhone(entered);
    if (entered.isNotEmpty && (normalized == null || entered.length > 40)) throw const OfflineRefusal('Numéro de téléphone illisible.');
    if (normalized != null) {
      final same = (await _loadCustomers()).where((c) => normalizePhone(c.phone) == normalized).firstOrNull;
      if (same != null) return same;
    }
    final uuid = _newUuid();
    await _record(operationUuid ?? _newUuid(), 'creation_client', operator, (_) => {
      'client_uuid': uuid,
      'nom': nom,
      'telephone': entered.isEmpty ? null : entered,
      'type': 'particulier',
    });
    _customers = null;
    await _afterWrite();
    return Customer(uuid: uuid, name: nom, phone: entered.isEmpty ? null : entered, pending: true);
  });

  static const _imagesPerPass = 30;
  DateTime? _imagesPausedUntil;
  ({String start, String end})? _imageWindow;

  @override
  bool get imagesSupported => imageDirectory != null;

  @override
  ({String start, String end})? get imageWindow => _imageWindow;

  @override
  Future<void> setImageWindow(({String start, String end})? window) async {
    await v2.write(V2Keys.imageWindow, window == null ? null : '${window.start}-${window.end}');
    _imageWindow = window;
  }

  @override
  ({int cached, int total}) imageCounts() {
    final hashes = {for (final x in snapshot?.products ?? const <Product>[]) ?x.image?.hash};
    return (cached: imageDirectory == null ? 0 : hashes.where((h) => _imageFile(h).existsSync()).length, total: hashes.length);
  }

  bool get _imageWindowOpen {
    final window = _imageWindow;
    if (window == null) return true;
    int minutes(String time) => int.parse(time.substring(0, 2)) * 60 + int.parse(time.substring(3));
    final local = now.toLocal();
    final current = local.hour * 60 + local.minute;
    final start = minutes(window.start);
    final end = minutes(window.end);
    return start < end ? current >= start && current < end : current >= start || current < end;
  }

  File _imageFile(String hash) => File(p.join(imageDirectory!, '$hash.jpg'));

  @override
  String? imagePath(ProductImage image) {
    if (imageDirectory == null) return null;
    final file = _imageFile(image.hash);
    return file.existsSync() ? file.path : null;
  }

  /// Le journal sert de manifeste : une nouvelle empreinte = nouveau fichier. S'arrête sur 429 (Retry-After respecté) ou
  /// sans réseau ; un contenu dont l'empreinte diffère n'est jamais gardé ; les fichiers qui ne servent plus sont retirés.
  @override
  Future<int> downloadImages({bool Function()? interrupted}) async {
    final directory = imageDirectory;
    final client = _client;
    final s = snapshot;
    if (directory == null || client == null || s == null || !paired) return 0;
    final paused = _imagesPausedUntil;
    if (paused != null && now.isBefore(paused)) return 0;
    if (!_imageWindowOpen) return 0;
    Directory(directory).createSync(recursive: true);
    final wanted = {for (final x in s.products) ?x.image?.hash: ?x.image};
    var added = 0;
    for (final image in wanted.values.where((i) => !_imageFile(i.hash).existsSync()).take(_imagesPerPass)) {
      if (interrupted?.call() == true || !_imageWindowOpen) return added;
      final response = await client.image(image.uuid);
      if (response.status == 429) {
        _imagesPausedUntil = now.add(Duration(seconds: response.retryAfter ?? 60));
        break;
      }
      if (response.status == 0) break;
      final bytes = response.bytes;
      if (!response.ok || bytes == null || sha256.convert(bytes).toString() != image.hash) continue;
      final temporary = File('${_imageFile(image.hash).path}.tmp');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(_imageFile(image.hash).path);
      added++;
    }
    for (final file in Directory(directory).listSync().whereType<File>()) {
      if (p.extension(file.path) == '.jpg' && !wanted.containsKey(p.basenameWithoutExtension(file.path))) file.deleteSync();
    }
    return added;
  }

  @override
  String? get oversellPolicy => _shopRules?['survente'] as String?;

  /// Badge « Nouveau » : produit créé depuis N jours au plus (`regles.nouveau_jours`), null = désactivé.
  @override
  int? get newBadgeDays => _shopRules?['nouveau_jours'] as int?;

  // ---------------------------------------------------------------- passes événement (2.1 lot 8)

  /// Réglages `pass_reglages` de la boutique, relus à chaque reconstruction.
  PassSettings? _passSettings;

  @override
  PassSettings? get passSettings =>
      saleExtrasSupported && _serverOffers(CaisseV2Client.passesCapability) && (_passSettings?.active ?? false) ? _passSettings : null;

  @override
  bool canPayByPass(Operator operator) => passSettings != null && hasRight(operator, 'pass_encaisser');

  /// Jour civil du passage, dans le fuseau publié de la boutique.
  String get _passDay => PassDay.of(now, _shopRules?['fuseau'] as String?);

  static final _passMethod = PaymentMethodInfo({'code': PassRules.method, 'nom': 'Pass événement', 'especes': false, 'reference': 'aucune'});

  int _payableOf(Snapshot s, List<CartLine> lines, SaleExtras extras) {
    try {
      return webTotals(
        lineBases: [for (final l in lines) l.base],
        lineDiscounts: [for (final l in lines) l.discount],
        globalDiscount: extras.globalDiscount,
        vatRate: s.store.vatRate,
        vatIncluded: s.store.vatIncluded,
        delivery: extras.delivery,
      ).payable;
    } on WebRuleRefusal catch (e) {
      throw OfflineRefusal(e.message);
    }
  }

  /// Passages de ce terminal pour [passUuid] que le serveur ne compte pas encore (absents de `compteurs.passages`),
  /// sur la même fenêtre de 7 jours : (aujourd'hui, au total). Une vente rejetée ne compte pas.
  Future<(int, int)> _uncountedPassages(String passUuid, Set<String> counted, String day) async {
    final from = DateTime.utc(int.parse(day.substring(0, 4)), int.parse(day.substring(5, 7)), int.parse(day.substring(8, 10)))
        .subtract(const Duration(days: 6))
        .toIso8601String()
        .substring(0, 10);
    var today = 0;
    var total = 0;
    for (final row in await v2.operationRows()) {
      final operation = row['operation'] as Map;
      if (operation['type'] != 'vente' || row['etat'] == V2OperationState.rejected) continue;
      for (final passage in ((operation['contenu'] as Map)['passages'] as List? ?? const []).cast<Map>()) {
        final jour = passage['jour'] as String;
        if (passage['pass_uuid'] != passUuid || counted.contains(passage['uuid']) || jour.compareTo(from) < 0) continue;
        total++;
        if (jour == day) today++;
      }
    }
    return (today, total);
  }

  /// Décision locale d'ECAS sur les compteurs du serveur et les passages locaux non encore comptés.
  Future<PassDecision> _decideLocally(String passUuid, Map pass, Map event, String day, int amount) async {
    final counters = pass['compteurs'] as Map;
    final (localToday, localTotal) = await _uncountedPassages(passUuid, {...(counters['passages'] as List).cast<String>()}, day);
    final serverToday = (counters['jours'] as List).cast<Map>().where((j) => j['jour'] == day).map((j) => j['passages'] as int).firstOrNull ?? 0;
    final definition = PassDefinition(
      revoked: pass['statut'] != 'actif',
      start: pass['debut'] as String?,
      end: pass['fin'] as String?,
      maxTotal: pass['max_total'] as int?,
      rules: [for (final r in (pass['regles'] as List).cast<Map>()) PassDayRule.fromJson(r)],
      capPerPassage: pass['plafond_par_passage'] as int?,
      eventActive: event['actif'] == true,
      eventStart: event['debut'] as String?,
      eventEnd: event['fin'] as String?,
    );
    return PassRules.decide(definition, day, serverToday + localToday, (counters['total'] as int) + localTotal, amount);
  }

  String? _basketRefusal(Map pass, Map event, List<CartLine> lines) => PassRules.basketRefusal(
    [for (final l in lines) (_productUuids[l.product.id] ?? '', l.label)],
    allProducts: event['tous_produits'] == true,
    eventProducts: {...(event['produits'] as List).cast<String>()},
    menuProducts: pass['menus_produits'] == null ? null : {...(pass['menus_produits'] as List).cast<String>()},
  );

  @override
  Future<PassCheck> verifyPass(Operator operator, String code, List<CartLine> lines, SaleExtras extras, {List<PassCheck> already = const []}) async {
    final settings = passSettings;
    if (settings == null) throw const OfflineRefusal('Les passes événement sont désactivés (Réglages › Passes événement).');
    if (!hasRight(operator, 'pass_encaisser')) throw const OfflineRefusal('Permission refusée : encaisser par pass.');
    final normalized = PassRules.normalize(code);
    if (normalized.isEmpty) throw const OfflineRefusal('Scannez ou saisissez le code du pass.');
    if (already.isNotEmpty && !settings.severalPerSale) throw const OfflineRefusal('Un seul pass par vente : retirez le premier pour en scanner un autre.');
    final s = _requireSelling();
    if (lines.isEmpty) throw const OfflineRefusal('Le panier est vide.');
    final amount = PassRules.split(_payableOf(s, lines, extras), already.length + 1).last;
    final day = _passDay;
    final client = _client;
    if (client == null) return _verifyPassOffline(normalized, lines, already, day, amount);
    final Map<String, dynamic> verdict;
    try {
      verdict = await client.verifyPass({
        'code': normalized.length > 120 ? normalized.substring(0, 120) : normalized,
        'jour': day,
        'lignes': [
          for (final l in lines) {'produit_uuid': _productUuids[l.product.id], 'quantite': Decimal6.format(l.quantity.toInt()), 'montant': l.base - l.discount},
        ],
        'montant': amount,
        'point_passage': null,
        'table_uuid': null,
      });
    } on V2Failure catch (failure) {
      if (failure.kind != V2FailureKind.unavailable) {
        throw OfflineRefusal(failure.status == 429 ? 'Trop de vérifications de pass : réessayez dans un instant.' : failure.message);
      }
      return _verifyPassOffline(normalized, lines, already, day, amount);
    }
    final passUuid = verdict['pass_uuid'] as String?;
    if (passUuid != null && already.any((p) => p.passUuid == passUuid)) throw const OfflineRefusal('Ce pass est déjà sur la vente.');
    if (verdict['verdict'] != 'autorise' || passUuid == null) throw OfflineRefusal(verdict['motif'] as String? ?? 'Pass refusé.');
    return PassCheck(
      passUuid: passUuid,
      holder: verdict['porteur'] as String?,
      leftToday: verdict['restant_jour'] as int?,
      leftTotal: verdict['restant_total'] as int?,
      online: true,
      amount: amount,
    );
  }

  /// Sans réseau : seulement si l'événement l'autorise (`hors_ligne`), par les règles d'ECAS sur les données publiées.
  Future<PassCheck> _verifyPassOffline(String normalized, List<CartLine> lines, List<PassCheck> already, String day, int amount) async {
    final fingerprint = PassRules.fingerprint(normalized);
    final entry = (await v2.entities('pass')).entries.where((e) => e.value['code_empreinte'] == fingerprint).firstOrNull;
    if (entry == null) throw OfflineRefusal("Code inconnu : $normalized. Ce n'est pas un pass enregistré.");
    if (already.any((p) => p.passUuid == entry.key)) throw const OfflineRefusal('Ce pass est déjà sur la vente.');
    final event = (await v2.entities('pass_evenement'))[entry.value['evenement_uuid']];
    if (event == null) throw const OfflineRefusal('Événement du pass introuvable.');
    if (event['hors_ligne'] != 'autoriser') throw const OfflineRefusal('Vérification impossible sans connexion pour cet événement.');
    final decision = await _decideLocally(entry.key, entry.value, event, day, amount);
    if (!decision.allowed) throw OfflineRefusal(decision.refusal!);
    final basket = _basketRefusal(entry.value, event, lines);
    if (basket != null) throw OfflineRefusal(basket);
    return PassCheck(
      passUuid: entry.key,
      holder: entry.value['porteur'] as String?,
      leftToday: decision.leftToday,
      leftTotal: decision.leftTotal,
      online: false,
      amount: amount,
    );
  }

  /// Paiements et passages d'une vente payée par pass, revérifiés sur le panier final (il a pu changer depuis le
  /// scan) : service et menus pour tous, règles complètes pour une décision prise hors connexion.
  Future<(List<CartPayment>, List<Map<String, dynamic>>)> _passPayment(Snapshot s, Operator operator, List<CartLine> lines, SaleExtras extras) async {
    final settings = passSettings;
    if (settings == null) throw const OfflineRefusal('Les passes événement sont désactivés (Réglages › Passes événement).');
    if (!hasRight(operator, 'pass_encaisser')) throw const OfflineRefusal('Permission refusée : encaisser par pass.');
    final uuids = [for (final p in extras.passes) p.passUuid];
    if (uuids.toSet().length != uuids.length) throw const OfflineRefusal('Le même pass est scanné deux fois sur cette vente.');
    if (uuids.length > 1 && !settings.severalPerSale) throw const OfflineRefusal('Un seul pass par vente (réglage « plusieurs passes par vente » éteint).');
    final parts = PassRules.split(_payableOf(s, lines, extras), uuids.length);
    final passes = await v2.entities('pass');
    final events = await v2.entities('pass_evenement');
    final day = _passDay;
    for (var i = 0; i < uuids.length; i++) {
      final pass = passes[uuids[i]];
      final event = pass == null ? null : events[pass['evenement_uuid']];
      if (pass == null || event == null) {
        // Pas encore reçu par ce terminal : le serveur, qui l'a autorisé en ligne, tranche à l'intégration.
        if (extras.passes[i].online) continue;
        throw const OfflineRefusal('Pass introuvable sur ce terminal : scannez-le de nouveau.');
      }
      final basket = _basketRefusal(pass, event, lines);
      if (basket != null) throw OfflineRefusal(basket);
      if (!extras.passes[i].online) {
        final decision = await _decideLocally(uuids[i], pass, event, day, parts[i]);
        if (!decision.allowed) throw OfflineRefusal(decision.refusal!);
      }
    }
    return (
      [for (final part in parts) if (part > 0) CartPayment(method: _passMethod, amount: part)],
      [
        for (var i = 0; i < uuids.length; i++)
          {
            'uuid': _newUuid(),
            'pass_uuid': uuids[i],
            'jour': day,
            'montant': parts[i],
            'point_passage': '',
            'point_consommation': null,
            'table_uuid': null,
            'verifie_en_ligne': extras.passes[i].online,
          },
      ],
    );
  }

  @override
  Future<OfflineOperation> recordSale(
    List<CartLine> lines,
    List<CartPayment> payments,
    Operator operator, {
    String? draftUuid,
    String? operationUuid,
    SaleExtras extras = const SaleExtras(),
  }) => serialized(() async {
        if (operationUuid != null) {
          if (!CaisseEngine.uuidPattern.hasMatch(operationUuid)) throw const OfflineRefusal('Identifiant de vente invalide (UUID en minuscules attendu).');
          final existing = await v2.operation(operationUuid);
          if (existing != null) return sameSale(await _view(existing));
        }
        final s = _requireSelling();
        if (!extras.isEmpty && !saleExtrasSupported) throw const OfflineRefusal('Remise globale, livraison et note : disponibles avec le contrat 2.1.');
        // Prévente retirée (lot 15) : ouverte ici, acompte restant déduit par le paiement technique `acompte_prevente`.
        final preSale = extras.preSale;
        if (preSale != null) {
          if (!preSaleSupported) throw const OfflineRefusal('Prévente non disponible sur ce terminal.');
          final current = (await _preSalesLocked()).where((p) => p.uuid == preSale.uuid).firstOrNull;
          if (current == null) throw const OfflineRefusal('Prévente introuvable sur ce poste : synchronisez puis réessayez.');
          if (!current.open) throw OfflineRefusal(current.status == 'retiree' ? 'Prévente ${current.code} déjà retirée.' : 'Prévente ${current.code} annulée : elle ne se retire plus.');
          if (current.deposit != preSale.deposit) throw const OfflineRefusal('Acompte de la prévente modifié : rechargez-la.');
          payments = [
            if (preSale.deposit > 0 && !payments.any((p) => p.method.code == preSaleDepositMethod))
              CartPayment(method: PaymentMethodInfo({'code': preSaleDepositMethod, 'nom': 'Acompte prévente', 'especes': false, 'reference': 'aucune'}), amount: preSale.deposit),
            ...payments,
          ];
        }
        var passages = const <Map<String, dynamic>>[];
        if (extras.passes.isNotEmpty) {
          if (payments.isNotEmpty) throw const OfflineRefusal('Une vente payée par pass ne prend aucun autre moyen de paiement.');
          (payments, passages) = await _passPayment(s, operator, lines, extras);
        }
        if (extras.customer != null) {
          final uuid = extras.customer!.uuid;
          final known = customersSupported && ((await _loadCustomers()).any((c) => c.uuid == uuid) || _ownCustomers.contains(uuid));
          if (!known) throw OfflineRefusal('Le client « ${extras.customer!.name} » n’est plus disponible : choisissez-en un autre.');
        }
        checkSale(s, lines, payments, extras);
        _requireRight(operator, 'vente', 'vendre');
        _checkEnteredPrices(operator, lines, extras);
        // Règlement d'une commande restaurant (R-4) : remises de confiance, déjà autorisées et auditées sur la commande.
        final trusted = extras.order?.trusts(lines, extras.globalDiscount) ?? false;
        if (!trusted && (lines.any((l) => l.discount > 0) || extras.globalDiscount > 0)) _requireRight(operator, 'remise', 'accorder une remise');
        for (final l in lines) {
          if (!trusted && l.discount > enterableLineDiscount(operator, l.base)) throw OfflineRefusal('Remise sur « ${l.label} » au-delà du plafond de ${operator.name}.');
          final entry = l.discountEntry;
          if (entry != null && _entered(entry, l.base) != l.discount) throw OfflineRefusal('Remise sur « ${l.label} » différente de sa saisie.');
        }
        final subtotal = lines.fold<int>(0, (sum, l) => sum + l.base - l.discount);
        if (!trusted && extras.globalDiscount > enterableGlobalDiscount(operator, subtotal)) {
          throw OfflineRefusal('Remise globale au-delà du maximum autorisé hors ligne pour ${operator.name}.');
        }
        if (extras.globalEntry != null && _entered(extras.globalEntry!, subtotal) != extras.globalDiscount) {
          throw const OfflineRefusal('Remise globale différente de sa saisie.');
        }
        if (extras.delivery > 0 && deliveryRight != null) _requireRight(operator, deliveryRight!, 'ajouter une livraison');
        final saleCap = enterableSaleDiscount(operator);
        if (!trusted && saleCap != null && lines.fold<int>(0, (sum, l) => sum + l.discount) + extras.globalDiscount > saleCap) {
          throw OfflineRefusal('Remises au-delà du plafond de ${operator.name} par vente (${formatFcfa(saleCap)}).');
        }
        // Une autorisation ne figure dans la vente que si les remises dépassent le seuil du caissier.
        final overLimit = !trusted && !withinDiscountLimits(operator, lines, extras.globalDiscount);
        if (overLimit) {
          final approval = extras.approval;
          if (approval == null) throw OfflineRefusal('Remise au-delà du seuil de ${operator.name} : autorisation d’un responsable requise.');
          final approvers = approversFor(operator, lines, extras.globalDiscount);
          if (!approvers.any((o) => o.id == approval.approverId)) throw const OfflineRefusal('Ce responsable ne peut pas autoriser cette remise.');
        }
        for (final p in payments) {
          if (p.method.referenceMode == 'obligatoire' && (p.reference == null || p.reference!.trim().isEmpty)) {
            throw OfflineRefusal('Référence obligatoire pour « ${p.method.name} ».');
          }
        }
        // Moyens admis : ceux du catalogue local (politique paiements.moyens_locaux et capacités du serveur), vérifiés
        // par checkSale ; une seule ligne d'espèces (la monnaie se rend sur elle).
        if (payments.where((p) => p.method.isCash).length > 1) throw const OfflineRefusal('Une seule ligne d’espèces par vente.');
        _checkWholesale(operator, lines, extras);
        final allocation = allocateLots(s, lines);
        final order = extras.order;
        final cart = [
          for (final l in lines) ..._cartLines(l, allocation[l], orderLineUuid: order?.lineOf[l]),
        ];
        final revision21 = v2.contract21;
        final builder = V2SaleBuilder(products: _products, packagings: _packagings, revisions: _revisions, newUuid: _newUuid);
        final uuid = operationUuid ?? _newUuid();
        // Le contrat exige un UUID de brouillon ; un identifiant d'écran d'une autre forme en donne un, toujours le même
        // (le second encaissement du même panier reste refusé).
        final draft = draftUuid == null ? null : (CaisseEngine.uuidPattern.hasMatch(draftUuid) ? draftUuid : const Uuid().v5(Namespace.url.value, 'brouillon:$draftUuid'));
        final epoch = _device['epoque'];
        await rememberTicketModel(uuid);
        final operation = await _record(
          uuid,
          'vente',
          operator,
          (sequence) => builder.content(
            numberLocal: _localSaleNumber(epoch, sequence),
            draftUuid: draft ?? _newUuid(),
            sessionUuid: _sessionUuid!,
            cart: cart,
            payments: [
              for (final p in payments)
                V2Payment(
                  method: p.method.code,
                  amount: p.amount,
                  received: p.method.isCash ? (p.received ?? p.amount) : null,
                  reference: p.method.isCash || p.method.referenceMode == 'aucune' || p.reference == null || p.reference!.isEmpty ? null : p.reference,
                ),
            ],
            vat: _vat!,
            extras: extras,
            cashRounding: cashRounding,
            revision21: revision21,
            approval: overLimit ? extras.approval : null,
            passages: passages,
            order: order == null ? null : (orderUuid: order.orderUuid, settlementUuid: order.settlementUuid),
            orderType: order?.type ?? 'full',
            orderParts: order?.shares,
            orderLabel: order?.label,
          ),
          draftUuid: draft,
          calculation: revision21 ? '2' : '1',
          // Conversion émise juste après la vente (note A §3), dans la même transaction : une panne entre les deux ne
          // laisse jamais une vente avec sa prévente encore ouverte (acompte réutilisable).
          followUps: [
            if (preSale != null)
              (uuid: _newUuid(), type: 'prevente_convertir', content: (_) => {
                'prevente_uuid': preSale.uuid,
                'vente_operation_uuid': uuid,
                'acompte_impute': preSale.deposit,
              }),
          ],
        );
        if (extras.sharedCart == _heldCart?.$1) _heldCart = null;
        // Reste par lot : la vente suivante ne doit pas puiser dans ce qui vient de partir.
        if (allocation.isNotEmpty) await _rebuild();
        await _afterWrite();
        return operation;
      });

  Future<OfflineOperation> _record(
    String uuid,
    String type,
    Operator operator,
    Map<String, dynamic> Function(int sequence) content, {
    String? draftUuid,
    String calculation = '1',
    List<({String uuid, String type, Map<String, dynamic> Function(int sequence) content})> followUps = const [],
  }) async {
    final epoch = int.parse(await v2.read(V2Keys.epoch) ?? (throw const OfflineRefusal('Terminal non appairé.')));
    final policies = await v2.read(V2Keys.policiesVersion) ?? '0';
    final cursor = await v2.read(V2Keys.cursor);
    final createdAt = now;
    final evidence = const ['edition_pre_x', 'edition_pre_z', 'cloture_session'].contains(type) ? await synchronizationEvidence() : <String, dynamic>{};
    Map<String, dynamic> Function(int) build(String uuid, String type, Map<String, dynamic> Function(int) content, String calculation) =>
        (sequence) => v2Operation(
              uuid: uuid,
              type: type,
              deviceUuid: _device['uuid'] as String,
              epoch: epoch,
              sequence: sequence,
              createdAt: createdAt,
              operatorId: '${operator.id}',
              policiesVersion: policies,
              catalogueCursor: cursor,
              content: {...evidence, ...content(sequence)},
              calculation: calculation,
            );
    try {
      final operation = await v2.recordOperation(
        build(uuid, type, content, calculation),
        draftUuid: draftUuid,
        followUps: [for (final f in followUps) build(f.uuid, f.type, f.content, '1')],
      );
      return await _view({'operation': operation, 'etat': V2OperationState.toSend, 'numero_serveur': null, 'raison': null, 'maj_le': null});
    } on V2SaleInvalid catch (e) {
      throw OfflineRefusal(e.message);
    } on V2SaleRefused catch (e) {
      throw OfflineRefusal(e.message);
    }
  }

  Future<void> _afterWrite() async {
    offlineSince ??= now;
    await _count();
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> synchronizationEvidence() async {
    // Téléphone : toujours (le papier doit dire ce qui n'est pas parti). Windows : réglage local du responsable.
    if (platform == 'windows' && await v2.read('windows.synchronisation_renforcee') != 'true') return {};
    final epoch = int.tryParse(await v2.read(V2Keys.epoch) ?? '');
    final rows = await v2.db.query('v2_operations', where: 'epoque = ?', whereArgs: [epoch], orderBy: 'sequence DESC', limit: 1);
    return {'sequence_derniere': rows.isEmpty ? 0 : rows.first['sequence'],
      'empreinte_derniere': rows.isEmpty ? null : (jsonDecode(rows.first['operation'] as String) as Map)['empreinte'],
      'non_envoyees': (await v2.queueStats())['non_envoyees']};
  }

  @override
  Future<List<String>> synchronizationFooter() async {
    if (!paired) return const [];
    final epoch = int.tryParse(await v2.read(V2Keys.epoch) ?? '');
    if (epoch == null) return const [];
    final bounds = await v2.db.rawQuery('SELECT MIN(sequence) AS de, MAX(sequence) AS a FROM v2_operations WHERE epoque = ?', [epoch]);
    final first = bounds.first['de'] as int?;
    final last = bounds.first['a'] as int?;
    final unsent = (await v2.queueStats())['non_envoyees'] as int;
    final sent = await v2.db.rawQuery(
      'SELECT MAX(envoyee_le) AS le FROM v2_operations WHERE etat NOT IN (?, ?)',
      [V2OperationState.toSend, V2OperationState.sendUnknown],
    );
    final at = DateTime.tryParse('${sent.first['le'] ?? ''}')?.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    final when = at == null
        ? 'aucun envoi'
        : 'dernier envoi ${_sameDay(at, now.toLocal()) ? '' : '${two(at.day)}/${two(at.month)} '}${two(at.hour)}:${two(at.minute)}';
    String grouped(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ' ');
    final lines = <String>[
      unsent == 0 ? 'Synchronisation : tout est envoyé ($when)' : 'Synchronisation : $unsent opération${unsent > 1 ? 's' : ''} non envoyée${unsent > 1 ? 's' : ''} ($when)',
    ];
    if (first != null && last != null) {
      final rows = await v2.db.query('v2_operations', columns: ['operation'], where: 'epoque = ? AND sequence = ?', whereArgs: [epoch, last]);
      final print = rows.isEmpty ? null : (jsonDecode(rows.first['operation'] as String) as Map)['empreinte'];
      final control = print is String && print.length >= 8 ? ' · Contrôle ${print.substring(0, 4).toUpperCase()}-${print.substring(4, 8).toUpperCase()}' : '';
      lines.add('Opérations n° ${grouped(first)} à ${grouped(last)}$control');
    }
    return lines;
  }

  static bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

  @override
  Future<OfflineOperation?> saleStatus(String operationUuid) => serialized(() async {
    final row = await v2.operation(operationUuid);
    return row == null ? null : _view(row);
  });

  @override
  Future<Map<int, BigInt>> soldSinceSnapshot() async {
    final sold = <int, BigInt>{};
    for (final e in (await v2.uncoveredStock()).entries) {
      final key = e.key.split(':').first;
      final id = _ids[_productAliases[key] ?? key];
      if (id != null) sold[id] = (sold[id] ?? BigInt.zero) - BigInt.from(e.value);
    }
    return sold;
  }

  Future<bool> _draftConsumed(String uuid) async {
    final key = CaisseEngine.uuidPattern.hasMatch(uuid) ? uuid : const Uuid().v5(Namespace.url.value, 'brouillon:$uuid');
    return (await v2.db.query('v2_paniers_consommes', columns: ['brouillon_uuid'], where: 'brouillon_uuid = ?', whereArgs: [key], limit: 1)).isNotEmpty;
  }

  @override
  Future<bool> saveDraft(String uuid, int revision, Map<String, dynamic> content) => serialized(() async {
    if (await _draftConsumed(uuid)) return false;
    return store.saveDraft(uuid, revision, content);
  });

  @override
  Future<List<StoredDraft>> openDrafts() => serialized(() async {
    final drafts = await store.openDrafts();
    final open = <StoredDraft>[];
    for (final draft in drafts) {
      if (!await _draftConsumed(draft.uuid)) open.add(draft);
    }
    return open;
  });

  @override
  Future<List<OfflineOperation>> history() async {
    final rows = await v2.operationRows();
    return [for (final r in rows.reversed) await _view(r)];
  }

  // ---------------------------------------------------------------- présentation

  /// Opération v2 vue comme une opération de la caisse locale (contenu au format des écrans et du ticket).
  Future<OfflineOperation> _view(Map<String, dynamic> row) async {
    final op = Map<String, dynamic>.from(row['operation'] as Map);
    final content = Map<String, dynamic>.from(op['contenu'] as Map);
    final state = row['etat'] as String;
    final isSale = op['type'] == 'vente' || op['type'] == 'vente_modification';
    final edit = op['type'] == 'vente_modification';
    final ids = isSale
        ? await _idsFor([
            for (final l in (content['lignes'] as List).cast<Map>()) ...[l['produit_uuid'] as String, if (l['conditionnement_uuid'] != null) l['conditionnement_uuid'] as String],
          ])
        : const <String, int>{};
    final view = isSale
        ? {
            'lignes': [
              for (final l in (content['lignes'] as List).cast<Map>())
                {
                  'produit_id': ids[l['produit_uuid']],
                  'conditionnement_id': l['conditionnement_uuid'] == null ? null : ids[l['conditionnement_uuid']],
                  'libelle': l['libelle'],
                  'quantite': l['quantite'],
                  'prix_unitaire': l['prix_unitaire'],
                  'remise': l['remise'],
                },
            ],
            'paiements': edit
                ? [for (final p in await _paymentsOf(op)) {'moyen': p.code, 'montant': p.amount, 'recu': null, 'reference': null}]
                : [
              for (final p in (content['paiements'] as List).cast<Map>()) {
                'moyen': p['moyen'], 'montant': p['montant'], 'recu': p['recu'], 'reference': p['reference'],
                if (p.containsKey('monnaie')) 'monnaie': p['monnaie'],
                if (p.containsKey('ecart_arrondi')) 'ecart_arrondi': p['ecart_arrondi'],
              },
            ],
            'total': (content['totaux'] as Map)['a_payer'],
            // Totaux figés à l'encaissement : le ticket et son duplicata les impriment tels quels.
            'totaux': content['totaux'],
            'tva': content['tva'],
            'remise_globale': content['remise_globale'] ?? 0,
            'livraison': content['livraison'] ?? 0,
            if (content['note'] != null) 'note': content['note'],
            if (content['client_nom'] != null) 'client_nom': content['client_nom'],
            if (content['tarif'] != null) 'tarif': content['tarif'],
            'session_uuid': content['session_uuid'],
            if (((content['passages'] as List?) ?? const []).isNotEmpty) 'par_pass': true,
            if (content['commande'] != null) 'commande_restaurant': true,
            // Ticket de remplacement (2.1 lot 11) : numéro remplacé, imprimé en tête, et règlement de la différence.
            if (edit) 'remplace': (content['vente_ref'] as Map)['numero'],
            if (edit)
              'modification': {
                'a_payer_origine': content['a_payer_origine'],
                'difference': content['difference'],
                'reglement': content['reglement'],
                'motif': content['motif'],
                'approbateur_id': (content['autorisation'] as Map)['approbateur_id'],
              },
          }
        : {
            ...content,
            if (await v2.read('${V2Keys.zPrefix}${op['uuid']}') case final z?) 'z': jsonDecode(z),
            if (await v2.read('${V2Keys.zRestaurantPrefix}${op['uuid']}') case final z?) 'z_restaurant': jsonDecode(z),
          };
    final finalState = state == V2OperationState.integrated || state == V2OperationState.resolved;
    return OfflineOperation(
      uuid: op['uuid'] as String,
      sequence: op['sequence'] as int,
      type: op['type'] as String,
      number: isSale ? content['numero_local'] as String : null,
      date: DateTime.parse(op['cree_le'] as String).toLocal(),
      operatorId: int.tryParse('${op['operateur_id']}') ?? 0,
      content: view,
      status: V2OperationState.unsent.contains(state)
          ? OperationStatus.pending
          : (state == V2OperationState.rejected ? OperationStatus.refused : OperationStatus.sent),
      serverStatus: V2OperationState.unsent.contains(state) ? null : state,
      serverNumber: row['numero_serveur'] as String?,
      message: (row['raison'] as Map?)?['message'] as String?,
      resolvedAt: finalState ? DateTime.tryParse('${row['maj_le'] ?? ''}') : null,
    );
  }

  Future<Map<String, int>> _idsFor(List<String> uuids) async {
    if (uuids.every(_ids.containsKey)) return _ids;
    _ids = await v2.localIds(uuids);
    return _ids;
  }

  /// Catalogue présenté, reconstruit depuis la projection (après chaque synchronisation et au chargement).
  Future<void> _rebuild() async {
    _customers = null;
    final base = (await v2.read(V2Keys.resetBase))?.split(':');
    _numberBase = base == null || base.length != 2 ? null : (int.tryParse(base.first), int.tryParse(base.last) ?? 0);
    _serverSessions = Map<String, String>.from(jsonDecode(await v2.read(V2Keys.serverSessions) ?? '{}') as Map);
    _blocked = await v2.read(V2Keys.blocked);
    final window = (await v2.read(V2Keys.imageWindow))?.split('-');
    _imageWindow = window == null ? null : (start: window.first, end: window.last);
    final device = await v2.read(V2Keys.device);
    _device = device == null ? const {} : {...Map<String, dynamic>.from(jsonDecode(device) as Map), 'epoque': int.tryParse(await v2.read(V2Keys.epoch) ?? '')};
    deviceName = device == null ? null : '${_device['nom'] ?? ''} — ${_device['terminal_nom'] ?? ''}';
    // Lot 13 : seule l'entité de ce terminal compte (le serveur publie celle de chaque terminal de la boutique).
    final ui = _serverOffers(CaisseV2Client.interfaceCapability) ? (await v2.entities('interface_caisse'))[_deviceTerminal] : null;
    _interface = ui == null ? RegisterInterface.defaults : RegisterInterface.fromJson(ui);
    final cursor = await v2.read(V2Keys.cursor);
    if (cursor == null || device == null) {
      snapshot = null;
      return;
    }
    final products = await v2.entities('produit');
    final packagings = await v2.entities('conditionnement');
    final barcodes = await v2.entities('code_barre');
    final categories = await v2.entities('categorie');
    final suppliers = await v2.entities('fournisseur');
    await _referenceOverlay(categories, suppliers);
    final localStates = await _catalogueOverlay(products, barcodes);
    // Nom du fournisseur des fiches qui citent un fournisseur par uuid (créé ici, ou changé par une modification locale).
    for (final entry in products.entries) {
      final supplier = suppliers[_reference(entry.value['fournisseur_uuid'] as String?)];
      if (supplier != null && supplier['nom'] != entry.value['fournisseur']) products[entry.key] = {...entry.value, 'fournisseur': supplier['nom']};
    }
    final stock = await v2.entities('stock.projection');
    final policies = {for (final p in (await v2.entities('politique')).values) p['cle_politique'] as String: p['valeur']};
    _returnRules = (
      mode: policies['retours.mode'] as String? ?? 'en_ligne',
      max: policies['retours.max_montant'] as int? ?? 0,
      days: policies['retours.delai_jours'] as int? ?? 0,
    );
    final ids = await v2.localIds([...products.keys, ...packagings.keys, ..._productAliases.keys]);
    _vat = await v2.shopVat();
    final shop = (await v2.entities('boutique'))[_device['boutique_uuid']];
    _shopRules = (shop?['regles'] as Map?)?.cast<String, dynamic>();
    _shopTicket = (shop?['ticket'] as Map?)?.cast<String, dynamic>();
    final passSettings = (await v2.entities('pass_reglages'))[_device['boutique_uuid']];
    _passSettings = passSettings == null ? null : PassSettings(passSettings);
    _resto = await _loadRestaurant();
    final pointOfSale = _resto?.pointOfSaleUuid;
    _restoInterface = RestoInterface.fromJson(pointOfSale == null ? null : (await v2.entities('restaurant.interface'))['interface:$pointOfSale']);
    _categoryChoices = [
      for (final c in (categories.entries.where((c) => c.value['actif'] == true).toList()
        ..sort((a, b) => ((a.value['ordre'] as int?) ?? 0).compareTo((b.value['ordre'] as int?) ?? 0))))
        (uuid: c.key, name: c.value['nom'] as String),
    ];
    String? categoryOf(Map<String, dynamic> product) {
      final category = categories[_reference(product['categorie_uuid'] as String?)];
      return category != null && category['actif'] == true ? category['nom'] as String : product['categorie'] as String?;
    }

    // Onglets du web : catégories portant un produit actif de la boutique (une catégorie partagée peut n'en porter qu'ailleurs).
    final used = {for (final p in products.values) if (p['actif'] == true) _reference(p['categorie_uuid'] as String?)};
    final orderedCategories = categories.entries.where((c) => c.value['actif'] == true && used.contains(c.key)).map((c) => c.value).toList()
      ..sort((a, b) => (a['ordre'] as int).compareTo(b['ordre'] as int));
    final localMethods = (policies['paiements.moyens_locaux'] as List?)?.cast<String>() ?? const <String>[];
    // Espèces, et moyens déclarés quand les deux côtés ont la capacité ; toujours dans la politique de la boutique.
    final declared = declaredPayments && ((_state?['capacites_serveur'] as List?)?.contains(CaisseV2Client.declaredPaymentCapability) ?? false);
    final methods = [
      for (final m in (await v2.entities('moyen_paiement')).values)
        if (m['local'] == true && (m['especes'] == true || declared) && localMethods.contains(m['code']))
          {'code': m['code'], 'nom': m['nom'], 'especes': m['especes'] == true, 'reference': m['reference']},
    ]..sort((a, b) => localMethods.indexOf(a['code'] as String).compareTo(localMethods.indexOf(b['code'] as String)));
    // Moyen proposé par défaut = premier de l'ordre de la boutique (paiements.moyens_locaux), jamais l'ordre de stockage.
    final rights = <int, List<String>>{};
    final caps = <int, (BigInt?, int?)>{};
    final editApprovers = <Operator>[];
    final operators = <Map<String, dynamic>>[];
    for (final o in (await v2.entities('operateur')).values) {
      final id = int.tryParse('${o['operateur_id']}');
      if (id == null) continue;
      rights[id] = (o['droits'] as List).cast<String>();
      if (o['approbateur_modification'] == true && (o['code_autorisation_empreinte'] as String?)?.isNotEmpty == true) {
        editApprovers.add(Operator({'id': id, 'nom': o['nom'], 'code_autorisation': o['code_autorisation_empreinte']}));
      }
      if (o['remise_max_pourcent'] != null || o['remise_max_montant'] != null) {
        caps[id] = (o['remise_max_pourcent'] == null ? null : parseMicros(o['remise_max_pourcent'] as String), o['remise_max_montant'] as int?);
      }
      // Restaurant (R-3) : le serveur de salle (`caisse_table` sans `vente`) prend des commandes sans encaisser.
      if (rights[id]!.contains('vente') || (v2.restaurant && rights[id]!.contains('caisse_table'))) {
        operators.add({
          'id': id,
          'nom': o['nom'],
          'pin': o['pin_empreinte'],
          'approbateur': o['approbateur_remise'],
          'code_autorisation': o['code_autorisation_empreinte'],
          'approbateur_restaurant': o['approbateur_restaurant'],
        });
      }
    }
    // Index par produit : la reconstruction a lieu à chaque synchronisation et gèle la file des commandes.
    final packagingsOf = <Object?, List<MapEntry<String, Map<String, dynamic>>>>{};
    for (final k in packagings.entries) {
      (packagingsOf[k.value['produit_uuid']] ??= []).add(k);
    }
    final barcodesOf = <Object?, List<Map<String, dynamic>>>{};
    for (final c in barcodes.values) {
      (barcodesOf[c['produit_uuid']] ??= []).add(c);
    }
    final lotsOf = <Object?, List<MapEntry<String, Map<String, dynamic>>>>{};
    for (final l in (await v2.entities('lot')).entries) {
      (lotsOf[l.value['produit_uuid']] ??= []).add(l);
    }
    final estimated = lotsOf.isEmpty ? const <String, int>{} : await v2.estimatedStock();
    final session = await _ownSession();
    final changesSeconds = ((_state?['delais'] as Map?)?['changements_secondes'] as int?) ?? 60;
    final raw = <String, dynamic>{
      'disponible': true,
      'boutique': {
        'uuid': _device['boutique_uuid'],
        'nom': shop?['nom'] ?? _device['boutique_nom'] ?? '',
        'raison_sociale': (shop?['ticket'] as Map?)?['raison_sociale'] ?? shop?['nom'] ?? _device['boutique_nom'] ?? '',
        'adresse': (shop?['ticket'] as Map?)?['adresse'],
        'telephone': (shop?['ticket'] as Map?)?['telephone'],
        'identifiant_fiscal': (shop?['ticket'] as Map?)?['ncc'],
        'entete': (shop?['ticket'] as Map?)?['entete'],
        'pied': (shop?['ticket'] as Map?)?['pied'],
        'devise': shop?['devise'] ?? 'FCFA', 'tva_taux': _vat?.rate ?? '0', 'tva_incluse': _vat?.included ?? true,
      },
      'terminal': {'id': 0, 'nom': _device['terminal_nom'] ?? '', 'prefixe_tickets': 'HL2-${_device['epoque']}'},
      'reglages': {
        'duree_max_heures': policies['autonomie.duree_max_heures'] ?? 72,
        'ventes_max': policies['autonomie.ventes_max_non_recues'] ?? 500,
        'montant_max_vente': policies['autonomie.montant_max_vente'],
        'remise_ligne_max_pourcent': policies['remises.ligne_max_pourcent'] ?? 0,
        'remise_globale_max_pourcent': policies['remises.globale_max_pourcent'] ?? 0,
        'ouverture_session': policies['session.ouverture_locale'] == true,
        'mode_caissier': policies['droits.identification'] ?? 'pin',
        'rafraichissement_minutes': (changesSeconds / 60).ceil().clamp(1, 60),
        'vente_locale_permanente': _authorization?['vente_locale'] == true,
      },
      'session': session,
      'genere_le': snapshotAt?.toUtc().toIso8601String(),
      'empreinte': cursor,
      'moyens': methods,
      'caissiers': operators,
      'categories': [for (final c in orderedCategories) c['nom']],
      // Créations rattachées (2.1 lot 10) : l'identifiant local d'un panier en attente mène au produit existant.
      'alias_produits': {
        for (final a in _productAliases.entries)
          if (ids[a.value] != null) '${ids[a.key]}': ids[a.value],
      },
      // Modèle résolu par le serveur pour ce terminal (capacité ticket.modeles) ; null : disposition d'origine.
      'modele_ticket': (await v2.entities('modele_ticket'))[(await v2.entities('ticket_terminal'))[_device['terminal_uuid']]?['modele_uuid']],
      'produits': [
        for (final e in products.entries)
          if (e.value['actif'] == true && e.value['vente_locale'] == true)
            {
              'id': ids[e.key],
              'nom': e.value['nom'],
              'reference': e.value['reference'],
              'categorie': categoryOf(e.value),
              'marque': e.value['marque'],
              'fournisseur': e.value['fournisseur'],
              'unite': (e.value['unite'] as Map?)?['nom'],
              'favori': e.value['favori'] == true,
              'promotions': e.value['promotions'],
              'image': e.value['image'],
              'cree_le': e.value['cree_le'],
              'seuil_alerte': e.value['seuil_alerte'],
              'prix': e.value['prix'],
              'prix_gros': e.value['prix_gros'],
              'gros_quantite_min': e.value['gros_quantite_min'],
              'stock_illimite': e.value['stock_illimite'],
              'stock': (stock[e.key]?['quantite'] as String?) ?? '0',
              if (e.value['prix_modifiable'] == true) 'prix_modifiable': true,
              'etat_local': ?localStates[e.key],
              if (e.value['gere_par_lots'] == true) ..._lotView(e.key, e.value, lotsOf[e.key] ?? const [], stock, estimated),
              'conditionnements': [
                for (final k in packagingsOf[e.key] ?? const <MapEntry<String, Map<String, dynamic>>>[])
                  if (k.value['actif'] == true)
                    {'id': ids[k.key], 'nom': k.value['nom'], 'coefficient': k.value['coefficient'], 'prix': k.value['prix'], 'prix_gros': k.value['prix_gros'], 'defaut': k.value['defaut']},
              ],
              'codes': [
                for (final c in barcodesOf[e.key] ?? const <Map<String, dynamic>>[]) {'code': c['code'], 'conditionnement_id': c['conditionnement_uuid'] == null ? null : ids[c['conditionnement_uuid']]},
              ],
            },
      ],
    };
    final productRevisions = await v2.revisions('produit');
    final packagingRevisions = await v2.revisions('conditionnement');
    _products = products;
    _packagings = packagings;
    _revisions = {...productRevisions, ...packagingRevisions};
    _ids = ids;
    _productUuids = {for (final e in products.keys) ids[e]!: e};
    _localStates = localStates;
    _editApprovers = editApprovers;
    _packagingUuids = {for (final e in packagings.keys) ids[e]!: e};
    _rights = rights;
    _discountCaps = caps;
    _sessionUuid = session?['session_uuid'] as String?;
    snapshot = Snapshot(raw);
  }

  /// Ligne(s) de vente d'une ligne du panier : une par lot pour un produit à lots, remise répartie au prorata.
  List<V2CartLine> _cartLines(CartLine l, List<LotSegment>? segments, {String? orderLineUuid}) {
    final productUuid = _productUuids[l.product.id] ?? (throw OfflineRefusal('« ${l.product.name} » n’est plus au catalogue local.'));
    final packagingUuid = l.packaging == null ? null : (_packagingUuids[l.packaging!.id] ?? (throw OfflineRefusal('Conditionnement de « ${l.label} » retiré.')));
    if (segments == null || segments.length == 1) {
      return [
        V2CartLine(
          productUuid: productUuid,
          packagingUuid: packagingUuid,
          quantityMicros: l.quantity.toInt(),
          discount: l.discount,
          discountEntry: l.discountEntry,
          fixedPrice: segments != null || l.wholesale || l.enteredPrice != null ? l.unitPrice : l.fixedPrice,
          lotUuid: segments?.single.lot.uuid,
          wholesale: l.wholesale,
          orderLineUuid: orderLineUuid,
        ),
      ];
    }
    const refusal = OfflineRefusal('Quantité à cheval sur plusieurs lots : choisissez un lot ou réduisez la quantité.');
    final million = BigInt.from(Decimal6.scale);
    final coefficient = l.packaging == null ? million : parseMicros(l.packaging!.coefficient) ?? million;
    final total = segments.fold(BigInt.zero, (sum, x) => sum + x.base);
    final out = <V2CartLine>[];
    var discounted = 0;
    var bases = 0;
    for (final (i, x) in segments.indexed) {
      if ((x.base * million).remainder(coefficient) != BigInt.zero) throw refusal;
      final quantity = x.base * million ~/ coefficient;
      final discount = i == segments.length - 1 ? l.discount - discounted : (BigInt.from(l.discount) * x.base ~/ total).toInt();
      discounted += discount;
      bases += lineBase(l.unitPrice, quantity);
      out.add(V2CartLine(
        productUuid: productUuid,
        packagingUuid: packagingUuid,
        quantityMicros: quantity.toInt(),
        discount: discount,
        discountEntry: discount == 0 ? null : DiscountEntry('montant', '$discount'),
        fixedPrice: l.unitPrice,
        lotUuid: x.lot.uuid,
        wholesale: l.wholesale,
        orderLineUuid: orderLineUuid,
      ));
    }
    if (bases != l.base) throw refusal;
    return out;
  }

  /// Vue d'un produit à lots : lots vendables dans l'ordre du mode de la boutique, stock et prix d'après eux.
  ///
  /// Le mode `prix_bas` du web trie sur le prix d'achat, non publié au terminal : ici sur le prix de vente.
  Map<String, dynamic> _lotView(String product, Map<String, dynamic> data, List<MapEntry<String, Map<String, dynamic>>> lots, Map<String, Map<String, dynamic>> stock, Map<String, int> estimated) {
    final mode = (_shopRules?['lots_mode'] ?? 'fifo') as String;
    int entered(MapEntry<String, Map<String, dynamic>> a, MapEntry<String, Map<String, dynamic>> b) {
      final date = (a.value['entree'] as String).compareTo(b.value['entree'] as String);
      return date != 0 ? date : a.key.compareTo(b.key);
    }

    int compare(MapEntry<String, Map<String, dynamic>> a, MapEntry<String, Map<String, dynamic>> b) {
      final order = switch (mode) {
        'dernier_achat' => entered(b, a),
        'prix_bas' => (a.value['prix_vente'] as int).compareTo(b.value['prix_vente'] as int),
        'fefo' => ((a.value['peremption'] ?? '9999-12-31') as String).compareTo((b.value['peremption'] ?? '9999-12-31') as String),
        _ => 0,
      };
      return order != 0 ? order : entered(a, b);
    }

    final ordered = lots.where((e) => e.value['actif'] == true).toList()..sort(compare);
    int price(Map<String, dynamic> lot) => mode == 'prix_unique' ? data['prix'] as int : lot['prix_vente'] as int;
    var total = 0;
    Object? firstPrice;
    final views = <Map<String, dynamic>>[];
    for (final e in ordered) {
      final key = '$product:${e.key}';
      total += Decimal6.parseSigned((stock[key]?['quantite'] ?? '0.000000') as String);
      final left = estimated[key] ?? 0;
      if (left > 0) firstPrice ??= price(e.value);
      views.add({'uuid': e.key, 'reference': e.value['reference'], 'entree': e.value['entree'], 'peremption': e.value['peremption'], 'prix': price(e.value), 'reste': Decimal6.format(left < 0 ? 0 : left)});
    }
    return {'gere_par_lots': true, 'lots_mode': mode, 'lots': views, 'stock': Decimal6.format(total < 0 ? 0 : total), 'prix': firstPrice ?? data['prix'], 'prix_catalogue': data['prix']};
  }

  /// Session du terminal : celle du serveur si elle est ouverte ; sinon l'ouverture locale tant que le serveur ne l'a
  /// pas intégrée (une fois intégrée ou résolue, le serveur fait foi, y compris pour sa clôture).
  Future<Map<String, dynamic>?> _ownSession() async {
    final server = (await v2.entities('session'))['session:${_device['terminal_uuid']}'];
    if (server?['ouverte'] == true && !await _closedLocally(server!['session_uuid'] as String)) {
      return {'session_uuid': server['session_uuid'], 'operateur_id': server['operateur_id']};
    }
    final local = await v2.read(V2Keys.localSession);
    if (local == null) return null;
    final opening = await v2.operation(local);
    final state = opening?['etat'] as String?;
    // Intégrée, pas encore revenue par le journal : reste ouverte ici, sinon la vente suivante serait refusée.
    final integrated = state == V2OperationState.integrated ? DateTime.tryParse('${opening!['maj_le']}') : null;
    final awaited = integrated != null && server?['session_uuid'] != local && now.difference(integrated) < _publicationDelay;
    if (!awaited && (opening == null || state == V2OperationState.integrated || state == V2OperationState.resolved || state == V2OperationState.rejected)) {
      await v2.write(V2Keys.localSession, null);
      return null;
    }
    return {'session_uuid': local, 'locale': true};
  }

  /// Clôture émise par ce terminal que le serveur n'a pas encore reflétée : la session ne se rouvre pas d'elle-même.
  Future<bool> _closedLocally(String serverSession) async {
    if (multipleSessionsSupported) return _closedLocallyMultiple(serverSession);
    final uuid = await v2.read(V2Keys.closingOperation);
    final row = uuid == null ? null : await v2.operation(uuid);
    final state = row?['etat'] as String?;
    if (state == null || state == V2OperationState.rejected || state == V2OperationState.resolved) return false;
    return state != V2OperationState.integrated || ((row!['operation'] as Map)['contenu'] as Map)['session_uuid'] == serverSession;
  }

  Future<int> _unsentCount() async {
    final counts = await v2.stateCounts();
    return counts.entries.where((e) => V2OperationState.unsent.contains(e.key.$2)).fold<int>(0, (sum, e) => sum + e.value);
  }

  Future<void> _count() async {
    final counts = await v2.stateCounts();
    int sum(bool Function(String type, String state) test) =>
        counts.entries.where((e) => test(e.key.$1, e.key.$2)).fold<int>(0, (total, e) => total + e.value);
    legacyPending = legacyTransport == null ? 0 : (await store.counts()).pending;
    pendingCount = sum((_, s) => V2OperationState.unsent.contains(s)) + legacyPending;
    pendingSales = sum((t, s) => t == 'vente' && V2OperationState.unsent.contains(s));
    refusedCount = sum((_, s) => s == V2OperationState.rejected);
    localArbitrationCount = sum((_, s) => s == V2OperationState.arbitration);
    waitingCount = await v2.waitingCount();
    // Lot 12 : sessions clôturées ici dont la clôture n'est pas réglée avec la boutique (plafond), et clôture
    // postérieure au dernier Z de journée (Z de journée possible). Comptés ici, une fois par écriture ou synchro.
    _awaitingSessions = sum((t, s) => t == 'cloture_session' && s != V2OperationState.integrated && s != V2OperationState.resolved && s != V2OperationState.rejected);
    final lastClosure = await v2.lastOf('cloture_session');
    final lastDay = await v2.lastOf('cloture_journee');
    _closureSinceDay = lastClosure != null && (lastDay == null || lastClosure.$1 > lastDay.$1 || (lastClosure.$1 == lastDay.$1 && lastClosure.$2 > lastDay.$2));
  }

  // ------------------------------------------------------------------ Logo de la boutique (capacité boutique.logo)

  /// `boutique.ticket` publié (logo, entête, pied…).
  Map<String, dynamic>? _shopTicket;

  /// Dernier logo téléchargé, PNG normalisé pour l'impression.
  ({String uuid, Uint8List png})? _shopLogo;

  /// Échec du dernier téléchargement du logo (affiché dans les réglages), null sinon.
  @override
  String? shopLogoError;

  @override
  bool get shopLogoPublished => _serverOffers(CaisseV2Client.shopLogoCapability) && (_shopTicket?.containsKey('logo') ?? false);

  Map? get _publishedLogo => shopLogoPublished ? _shopTicket!['logo'] as Map? : null;

  @override
  String? get shopLogoUuid => _shopLogo?.uuid;

  /// Logo à imprimer : celui de la boutique quand elle le publie (null publié : aucun logo ; pas encore téléchargé : le
  /// dernier téléchargé, sinon [local]) ; sans la capacité, la copie locale importée sur le poste.
  @override
  Uint8List? receiptLogo(Uint8List? local) {
    if (!shopLogoPublished) return local;
    if (_publishedLogo == null) return null;
    return _shopLogo?.png ?? local;
  }

  static ({String uuid, Uint8List png})? _decodeShopLogo(String? raw) {
    if (raw == null) return null;
    try {
      final m = jsonDecode(raw) as Map;
      return (uuid: m['uuid'] as String, png: base64Decode(m['png'] as String));
    } catch (_) {
      return null;
    }
  }

  /// Télécharge le logo publié quand son uuid change : taille et SHA-256 vérifiés, PNG normalisé gardé dans la base.
  /// Échec (réseau, empreinte, image illisible) : le logo précédent reste, nouvel essai à la synchronisation suivante.
  Future<void> _refreshShopLogo() async {
    final client = _client;
    if (client == null || !shopLogoPublished) return;
    final logo = _publishedLogo;
    if (logo == null) {
      if (_shopLogo != null) {
        _shopLogo = null;
        await v2.write(V2Keys.shopLogo, null);
      }
      shopLogoError = null;
      return;
    }
    final uuid = logo['uuid'] as String;
    if (_shopLogo?.uuid == uuid) return;
    final response = await client.logo(uuid);
    final bytes = response.bytes;
    if (!response.ok || bytes == null) {
      shopLogoError = response.status == 0 ? null : 'Logo de la boutique non reçu (${response.status}) : nouvel essai à la prochaine synchronisation.';
      return;
    }
    if (bytes.length != logo['octets'] || sha256.convert(bytes).toString() != logo['empreinte']) {
      shopLogoError = 'Logo de la boutique reçu incomplet ou altéré : ignoré, nouvel essai à la prochaine synchronisation.';
      return;
    }
    final Uint8List png;
    try {
      png = normalizeReceiptLogo(Uint8List.fromList(bytes));
    } catch (_) {
      shopLogoError = 'Logo de la boutique illisible : remplacez-le au web (JPEG ou PNG).';
      return;
    }
    _shopLogo = (uuid: uuid, png: png);
    shopLogoError = null;
    await v2.write(V2Keys.shopLogo, jsonEncode({'uuid': uuid, 'empreinte': logo['empreinte'], 'png': base64Encode(png)}));
  }

  // ------------------------------------------------------------------ Remise à zéro (2.1 lot 17)

  /// Base des numéros locaux de vente posée par la dernière remise : (époque, dernière séquence avant la remise).
  (int?, int)? _numberBase;

  @override
  String? shopResetNotice;

  @override
  bool get shopResetSupported => _serverOffers(CaisseV2Client.shopResetCapability);

  /// Numéro local d'une vente : `HL2-époque-n`, n compté depuis la dernière remise à zéro de cette époque (1 d'abord).
  String _localSaleNumber(Object? epoch, int sequence) {
    final base = _numberBase;
    final n = base != null && base.$1 == epoch && sequence > base.$2 ? sequence - base.$2 : sequence;
    return 'HL2-$epoch-${n.toString().padLeft(6, '0')}';
  }

  /// Remise à zéro de la boutique : quand `boutique.regles.remise_a_zero.uuid` diffère du dernier appliqué, les pièces
  /// locales d'avant la remise sont effacées (V2Store.resetShop), les opérations non envoyées archivées d'abord, les
  /// paniers conservés d'avant la remise oubliés, et un avis préparé. Vrai si un effacement a eu lieu.
  Future<bool> _applyShopReset() async {
    final rule = _shopRules?['remise_a_zero'];
    if (rule is! Map) return false;
    final uuid = rule['uuid'];
    final at = DateTime.tryParse('${rule['le']}')?.toUtc();
    if (uuid is! String || at == null || uuid == await v2.read(V2Keys.resetUuid)) return false;
    // Copie des opérations jamais intégrées (non envoyées, refusées) AVANT l'effacement : une coupure entre les deux laisse la copie et la file.
    final pending = [
      for (final row in await v2.operationRows())
        if ((V2OperationState.unsent.contains(row['etat']) || row['etat'] == V2OperationState.rejected) && (DateTime.tryParse('${(row['operation'] as Map)['cree_le']}')?.isBefore(at) ?? true)) row['operation'],
    ];
    if (pending.isNotEmpty) await _archiveReset(uuid, at, pending);
    final result = await v2.resetShop(uuid, at);
    var drafts = 0;
    for (final d in await store.openDrafts()) {
      if (d.updatedAt.toUtc().isBefore(at)) {
        await store.deleteDraft(d.uuid);
        drafts++;
      }
    }
    // Terminal appairé après la remise : rien d'effacé, pas d'avis.
    if (result.erased == 0 && drafts == 0) return true;
    final l = at.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    final when = '${two(l.day)}/${two(l.month)}/${l.year} à ${two(l.hour)}:${two(l.minute)}';
    final n = result.unsent.length;
    shopResetNotice = n == 0
        ? 'Caisse remise à zéro par la boutique le $when : ventes, sessions et Z d’essai effacés de ce terminal. Catalogue, opérateurs et réglages sont gardés.'
        : 'Caisse remise à zéro par la boutique le $when : $n opération${n > 1 ? 's' : ''} d’essai non intégrée${n > 1 ? 's' : ''} écartée${n > 1 ? 's' : ''} '
            '(copie gardée sur le terminal), ventes, sessions et Z d’essai effacés. Catalogue, opérateurs et réglages sont gardés.';
    await v2.write(V2Keys.resetNotice, shopResetNotice);
    return true;
  }

  /// Copie horodatée des opérations non envoyées écartées par une remise : fichier à côté de la base (preuve en cas de
  /// doute), sinon dans la base elle-même.
  Future<void> _archiveReset(String uuid, DateTime at, List<Object?> operations) async {
    final stamp = DateTime.now().toUtc();
    final text = jsonEncode({'remise_uuid': uuid, 'remise_le': at.toIso8601String(), 'archive_le': stamp.toIso8601String(), 'operations': operations});
    final path = v2.db.path;
    if (p.isAbsolute(path)) {
      try {
        final name = 'remise-a-zero-${stamp.toIso8601String().substring(0, 19).replaceAll(RegExp('[^0-9]'), '')}-${uuid.substring(0, 8)}.json';
        await File(p.join(p.dirname(path), name)).writeAsString(text, flush: true);
        return;
      } on FileSystemException {
        // Dossier non inscriptible : copie dans la base.
      }
    }
    await v2.write(V2Keys.resetArchive, text);
  }

  @override
  Future<ShopResetInfo?> lastShopReset() async {
    final raw = await v2.read(V2Keys.resetDetails);
    if (raw == null) return null;
    try {
      return ShopResetInfo.fromJson(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> acknowledgeShopReset() async {
    shopResetNotice = null;
    await v2.write(V2Keys.resetNotice, null);
    notifyListeners();
  }

  Future<void> _contact() async {
    lastContact = now;
    await v2.write(V2Keys.lastContact, lastContact!.toUtc().toIso8601String());
  }
}
