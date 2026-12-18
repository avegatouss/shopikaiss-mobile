import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Résultat d'un ordre natif, au format du contrat n°4 : `{"ok":true}` ou `{"ok":false,"error":"…"}`.
class NativeResult {
  const NativeResult(this.data);

  final Map<String, dynamic> data;

  bool get ok => data['ok'] == true;
  String? get error => data['error'] as String?;

  static NativeResult failure(String error) => NativeResult({'ok': false, 'error': error});
}

/// Terminal détecté par le code natif (fabricant, modèle, écrans, imprimante intégrée probable).
class TerminalInfo {
  const TerminalInfo(this.raw);

  final Map<String, dynamic> raw;

  String get manufacturer => (raw['manufacturer'] ?? '') as String;
  String get model => (raw['model'] ?? '') as String;
  String get label => '$manufacturer $model'.trim();
  String get android => (raw['android'] ?? '') as String;
  bool get hasSecondaryDisplay => raw['hasSecondaryDisplay'] == true;
  List<dynamic> get displays => (raw['displays'] ?? const []) as List<dynamic>;

  /// Pilote proposé par la détection : `sunmi`, `usb`, `bluetooth`, `none`.
  String get detectedDriver => (raw['detectedDriver'] ?? 'none') as String;
  String get detectedLabel => (raw['detectedLabel'] ?? 'Aucune imprimante intégrée détectée') as String;

  /// Diagonale de l'écran principal en pouces mesurée par Android, 0 si inconnue.
  double get screenInches => (raw['screenInches'] as num?)?.toDouble() ?? 0;

  /// Largeur de papier connue du pilote (58/80), 0 si inconnue.
  int get detectedPaper => (raw['detectedPaper'] ?? 0) as int;

  /// Ce que la page reçoit par `ShopiKaissNative.getDeviceInfo()` (même forme que le pont Kotlin).
  Map<String, dynamic> toDeviceInfo(String appVersion) => {
        'bridgeVersion': 'flutter-$appVersion',
        'model': label,
        'android': android,
        'displays': displays,
        // Second écran présent : la caisse ouvre l'afficheur client d'elle-même (profil « automatique »).
        'hasSecondaryDisplay': hasSecondaryDisplay,
      };

  static const unsupported = TerminalInfo({'manufacturer': '', 'model': 'Appareil', 'detectedDriver': 'none'});
}

/// Configuration du pilote envoyée au code natif.
class PrinterConfig {
  const PrinterConfig({
    required this.driver,
    this.serialPath = '/dev/ttyS1',
    this.serialBaud = 115200,
    this.bluetoothAddress = '',
    this.usbVendorId = 0,
    this.usbProductId = 0,
    this.networkAddress = '',
  });

  /// `auto`, `sunmi`, `usb`, `bluetooth`, `serial`, `network`, `none`.
  final String driver;
  final String serialPath;
  final int serialBaud;
  final String bluetoothAddress;
  final int usbVendorId;
  final int usbProductId;

  /// Imprimante réseau : `IP[:port]` (port 9100 par défaut).
  final String networkAddress;

  Map<String, dynamic> toMap() => {
        'driver': driver,
        'serialPath': serialPath,
        'serialBaud': serialBaud,
        'bluetoothAddress': bluetoothAddress,
        'usbVendorId': usbVendorId,
        'usbProductId': usbProductId,
        'networkAddress': networkAddress,
      };
}

/// Port ESC/POS brut des imprimantes réseau (le même que dans ECAS).
const defaultNetworkPrinterPort = 9100;

/// Adresse d'imprimante réseau saisie (`192.168.1.50`, `192.168.1.50:9100`, nom d'hôte) remise en forme `hôte:port`,
/// ou null si elle est vide ou invalide. Même règle que ECAS (`thermalHostPort`) et que le pilote Android.
String? normalizePrinterAddress(String input) {
  final text = input.trim();
  if (text.isEmpty || text.contains(RegExp(r'[\s/@?#]'))) return null;
  final colon = text.lastIndexOf(':');
  final host = colon < 0 ? text : text.substring(0, colon);
  final port = colon < 0 ? defaultNetworkPrinterPort : int.tryParse(text.substring(colon + 1));
  if (host.isEmpty || host.contains(':') || port == null || port < 1 || port > 65535) return null;
  return '$host:$port';
}

/// Pont vers le code Android (`TerminalPlugin.kt`). Sur une plateforme sans implémentation (iOS pour
/// l'instant), chaque ordre répond `printer_not_configured` et l'impression passe par le système.
class TerminalChannel {
  TerminalChannel._();

  static final TerminalChannel instance = TerminalChannel._();

  static const _channel = MethodChannel('ci.khoga.shopikaiss/terminal');

  bool get supported => Platform.isAndroid;

  Future<TerminalInfo> info() async {
    if (!supported) return TerminalInfo.unsupported;
    final raw = await _channel.invokeMapMethod<String, dynamic>('info');
    return TerminalInfo(raw ?? const {});
  }

  /// Pilote réellement actif après application de [config] (`auto` est résolu côté natif).
  Future<String> configure(PrinterConfig config) async {
    if (!supported) return 'none';
    return await _channel.invokeMethod<String>('configure', config.toMap()) ?? 'none';
  }

  Future<NativeResult> printRaw(Uint8List bytes) => _call('printRaw', {'bytes': bytes});

  Future<NativeResult> openDrawer() => _call('openDrawer');

  Future<NativeResult> status() => _call('status');

  Future<NativeResult> beep(int ms) => _call('beep', {'ms': ms});

  Future<NativeResult> showCustomerDisplay(String url, String allowedOrigin) =>
      _call('showCustomerDisplay', {'url': url, 'allowedOrigin': allowedOrigin});

  Future<NativeResult> hideCustomerDisplay() => _call('hideCustomerDisplay');

  /// Caisse hors ligne : [script] remet l'état du panier à `ShopiKaissDisplay.push` de la page affichée sur le second
  /// écran, sans réseau ; si aucune page d'afficheur n'y est chargée, le natif ouvre d'abord la page locale [html].
  Future<NativeResult> pushCustomerDisplay(String script, String html) => _call('pushCustomerDisplay', {'script': script, 'html': html});

  /// Recharge l'afficheur client (URL courante, jeton renouvelé), sinon rouvre la dernière URL demandée.
  Future<NativeResult> reloadCustomerDisplay() => _call('reloadCustomerDisplay');

  /// Erreur HTTP de la page de l'afficheur client (404 : lien expiré ou révoqué), signalée par le natif.
  void onCustomerDisplayError(void Function(int status) handler) {
    if (!supported) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'customerDisplayError') handler(((call.arguments as Map?)?['status'] as num?)?.toInt() ?? 0);
      return null;
    });
  }

  /// Blocage Android du clavier de l'écran : refermé dès qu'il s'ouvre (filet de `inputmode="none"`).
  Future<NativeResult> setSoftKeyboardBlocked(bool blocked) => _call('setSoftKeyboardBlocked', {'blocked': blocked});

  /// Imprimantes Bluetooth appairées : `[{name, address}]`.
  Future<List<Map<String, dynamic>>> bluetoothDevices() => _list('bluetoothDevices');

  /// Appareils USB branchés : `[{vendorId, productId, name, printer}]`.
  Future<List<Map<String, dynamic>>> usbDevices() => _list('usbDevices');

  /// Dernière panne native (texte écrit par CrashLog avant l'arrêt de l'application), ou null.
  Future<String?> lastCrash() async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<String>('lastCrash');
    } on PlatformException {
      return null;
    }
  }

  Future<void> clearCrash() => _call('clearCrash');

  /// Image choisie dans le sélecteur du système (logo des tickets), ou null (annulé, illisible, plateforme sans canal).
  Future<Uint8List?> pickImage() async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<Uint8List>('pickImage');
    } on PlatformException {
      return null;
    }
  }

  /// Batterie : niveau (0 à 100, -1 inconnu) et branchement ; null sans canal natif.
  Future<({int level, bool plugged})?> battery() async {
    if (!supported) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('battery');
      if (raw == null) return null;
      return (level: (raw['level'] as num?)?.toInt() ?? -1, plugged: raw['plugged'] == true);
    } on PlatformException {
      return null;
    }
  }

  /// Service de premier plan de la caisse maîtresse (lot R-6) : processus, processeur et Wi-Fi gardés actifs.
  Future<NativeResult> startMasterService(String text) => _call('startMasterService', {'text': text});

  Future<NativeResult> stopMasterService() => _call('stopMasterService');

  /// Écrit [bytes] dans Téléchargements/[folder] sans question (Android 10 et plus) ; `data['path']` : chemin
  /// affichable. Erreur `unsupported` avant Android 10.
  Future<NativeResult> saveDownload(String name, Uint8List bytes, {String folder = 'ShopiKaiss'}) =>
      _call('saveDownload', {'name': name, 'bytes': bytes, 'folder': folder});

  /// Enregistre [bytes] là où le gérant le choisit (sélecteur de documents du système).
  Future<NativeResult> saveDocument(String name, Uint8List bytes) => _call('saveDocument', {'name': name, 'bytes': bytes});

  /// Fichier choisi par le gérant dans le sélecteur de documents, ou null (annulé, illisible, trop gros).
  Future<Uint8List?> openDocument() async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<Uint8List>('openDocument');
    } on PlatformException {
      return null;
    }
  }

  /// Imprimantes réseau qui répondent sur le Wi-Fi (passerelle d'abord : l'imprimante qui diffuse son propre Wi-Fi),
  /// ports 9100, 8899, 9101, 9102 : `[{address: 'IP:port', gateway}]`. Quelques secondes.
  Future<List<Map<String, dynamic>>> networkPrinters() => _list('networkPrinters');

  /// Nœuds `/dev/tty*` candidats : `[{path, writable}]`.
  Future<List<Map<String, dynamic>>> serialPorts() => _list('serialPorts');

  Future<NativeResult> _call(String method, [Map<String, dynamic>? args]) async {
    if (!supported) return NativeResult.failure('printer_not_configured');
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(method, args);
      return NativeResult(raw ?? const {'ok': true});
    } on PlatformException catch (e) {
      return NativeResult.failure(e.message ?? e.code);
    }
  }

  Future<List<Map<String, dynamic>>> _list(String method) async {
    if (!supported) return const [];
    final raw = await _channel.invokeListMethod<dynamic>(method) ?? const [];
    return raw.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }
}
