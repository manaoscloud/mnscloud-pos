@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;
import 'package:mnscloud_pos/src/platform/device_key_web.dart';

void main() {
  test('WebCrypto private key is non-extractable and survives IndexedDB with an atomic counter', () async {
    final first = DeviceKey(null);
    await first.load();
    await first.generate();
    final public = await first.publicKey();
    await first.saveRow({
      'DeviceUUID': 'device',
      'TerminalUUID': 'terminal',
      'TenantUUID': 'tenant',
      'CommerceAccountUUID': 'shop',
      'TerminalName': 'Caixa',
    });
    final before = await first.nextCounter();
    final second = DeviceKey(null);
    await second.load();
    expect(await second.publicKey(), public);
    expect(second.row!['DeviceUUID'], 'device');
    final counters = await Future.wait(List.generate(20, (i) => (i.isEven ? first : second).nextCounter()));
    expect(counters.toSet().length, 20);
    expect(counters.reduce((a, b) => a > b ? a : b), before + 20);
    final key = await web.window.crypto.subtle
        .importKey(
          'spki',
          Uint8List.fromList(base64Decode(public)).toJS,
          {'name': 'ECDSA', 'namedCurve': 'P-256'}.jsify()!,
          false,
          ['verify'.toJS].toJS,
        )
        .toDart;
    final signature = await second.sign('message');
    expect(base64Decode(signature).length, 64);
    final verified = await web.window.crypto.subtle
        .verify(
          {'name': 'ECDSA', 'hash': 'SHA-256'}.jsify()!,
          key,
          Uint8List.fromList(base64Decode(signature)).toJS,
          Uint8List.fromList(utf8.encode('message')).toJS,
        )
        .toDart;
    expect((verified as JSBoolean).toDart, isTrue);
    final opened = Completer<web.IDBDatabase>();
    final request = web.window.indexedDB.open('mnscloud-pos-device-v1');
    request.onsuccess = ((web.Event _) {
      opened.complete(request.result as web.IDBDatabase);
    }).toJS;
    final db = await opened.future;
    final keys = Completer<DeviceCryptoKeyPair>();
    final read = db.transaction('identity'.toJS).objectStore('identity').get('keys'.toJS);
    read.onsuccess = ((web.Event _) {
      keys.complete(read.result as DeviceCryptoKeyPair);
    }).toJS;
    final stored = await keys.future;
    expect(stored.privateKey.extractable, isFalse);
    await expectLater(web.window.crypto.subtle.exportKey('pkcs8', stored.privateKey).toDart, throwsA(anything));
    db.close();
  });
  test('Web Locks serialize the entire request across instances and preserve Dart errors', () async {
    final a = DeviceKey(null), b = DeviceKey(null);
    final order = <String>[];
    await Future.wait([
      a.exclusive(() async {
        order.add('a-start');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        order.add('a-end');
      }),
      b.exclusive(() async {
        order.add('b-start');
        order.add('b-end');
      }),
    ]);
    expect(order, ['a-start', 'a-end', 'b-start', 'b-end']);
    await expectLater(a.exclusive(() async => throw StateError('original')), throwsStateError);
  });
}
