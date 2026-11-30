import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnscloud_pos/src/offline/sqlite_store.dart';
import 'package:mnscloud_pos/src/offline/session_vault.dart';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('the bundled SQLite encrypts, and a clear store of an older release is encrypted in place', () {
    expect(SqliteOfflineStore.encryptionAvailable, isTrue, reason: 'hooks.user_defines.sqlite3.source: sqlite3mc');
    final dir = Directory.systemTemp.createTempSync('pos-enc');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/mnscloud-pos.db';
    final plain = SqliteOfflineStore.open(path);
    plain.setMeta('marker', 'VENDA-EM-CLARO-123');
    plain.close();
    File('$path.backup-v1').writeAsBytesSync(File(path).readAsBytesSync());
    expect(latin1.decode(File(path).readAsBytesSync()), contains('VENDA-EM-CLARO-123'));

    final keyHex = 'ab' * 32;
    final encrypted = SqliteOfflineStore.open(path, key: keyHex);
    expect(encrypted.meta('marker'), 'VENDA-EM-CLARO-123');
    encrypted.close();

    final bytes = File(path).readAsBytesSync();
    expect(latin1.decode(bytes), isNot(contains('VENDA-EM-CLARO-123')));
    expect(latin1.decode(bytes.sublist(0, 15)), isNot('SQLite format 3'));
    expect(SqliteOfflineStore.isPlain(path), isFalse);
    expect(File('$path.backup-v1').existsSync(), isFalse, reason: 'clear backups of older releases go too');
    expect(File('$path.encrypting').existsSync(), isFalse);
    expect(() => SqliteOfflineStore.open(path, key: 'cd' * 32), throwsA(anything));
    final reopened = SqliteOfflineStore.open(path, key: keyHex);
    expect(reopened.meta('marker'), 'VENDA-EM-CLARO-123');
    reopened.close();
  });

  test('one sync lease across the app and the background task, and an expired one is taken over', () {
    var now = DateTime.utc(2026, 11, 1, 12);
    final store = SqliteOfflineStore.open(':memory:');
    final vault = SessionVault(store, clock: () => now);
    expect(vault.acquire('app'), isTrue);
    expect(vault.acquire('background'), isFalse);
    vault.release('background');
    expect(vault.acquire('background'), isFalse, reason: 'only the holder releases');
    now = now.add(const Duration(minutes: 3));
    expect(vault.acquire('background'), isTrue, reason: 'a crashed holder blocks for at most the ttl');
    vault.release('background');
    expect(vault.acquire('app'), isTrue);
  });

}
