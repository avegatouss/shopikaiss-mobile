import 'package:flutter_test/flutter_test.dart';
import 'package:shopikaiss_terminal/src/terminal/terminal_channel.dart';

void main() {
  test('adresse d’imprimante réseau : port 9100 par défaut, même règle que ECAS', () {
    expect(normalizePrinterAddress('192.168.1.50'), '192.168.1.50:9100');
    expect(normalizePrinterAddress(' 192.168.1.50:9101 '), '192.168.1.50:9101');
    expect(normalizePrinterAddress('imprimante-cuisine.local'), 'imprimante-cuisine.local:9100');
    for (final bad in ['', '  ', '192.168.1.50:', '192.168.1.50:0', '192.168.1.50:70000', '192.168.1.50:abc',
      'http://192.168.1.50', '192.168.1.50/x', 'a b', ':9100', 'fe80::1']) {
      expect(normalizePrinterAddress(bad), isNull, reason: bad);
    }
  });

  test('le pilote réseau part au natif avec son adresse', () {
    const config = PrinterConfig(driver: 'network', networkAddress: '192.168.1.50:9100');
    expect(config.toMap(), containsPair('networkAddress', '192.168.1.50:9100'));
    expect(config.toMap(), containsPair('driver', 'network'));
  });
}
