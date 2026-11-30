import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../offline/device_host.dart';

/// Only device identity, CryptoKeys and the counter may enter this database.
/// IDB readwrite transactions serialize counter allocation across tabs.
class DeviceKey {
  DeviceKey(DeviceHost? host);
  late web.IDBDatabase _db;
  DeviceCryptoKeyPair? _keys;
  Map<String, dynamic>? row;
  Future<JSAny?> _request(web.IDBRequest request) {
    final done = Completer<JSAny?>();
    request.onsuccess = ((web.Event _) {
      done.complete(request.result);
    }).toJS;
    request.onerror = ((web.Event _) {
      done.completeError(StateError('Device storage failed'));
    }).toJS;
    return done.future;
  }

  Future<dynamic> exclusive(Future<dynamic> Function() work) async {
    dynamic result;
    Object? failure;
    StackTrace? stack;
    Future<JSAny?> run() async {
      try {
        result = await work();
      } catch (e, s) {
        failure = e;
        stack = s;
      }
      return null;
    }

    await web.window.navigator.locks.request('mnscloud-pos-device-request', ((web.Lock? _) => run().toJS).toJS).toDart;
    if (failure != null) Error.throwWithStackTrace(failure!, stack!);
    return result;
  }

  Future<void> load() async {
    final request = web.window.indexedDB.open('mnscloud-pos-device-v1', 1);
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore('identity');
    }).toJS;
    _db = (await _request(request)) as web.IDBDatabase;
    final store = _db.transaction('identity'.toJS).objectStore('identity');
    final keys = store.get('keys'.toJS);
    final identity = store.get('device'.toJS);
    final results = await Future.wait([_request(keys), _request(identity)]);
    if (results[0] != null) _keys = results[0] as DeviceCryptoKeyPair;
    if (results[1] != null) {
      row = (jsonDecode((results[1] as JSString).toDart) as Map).cast<String, dynamic>();
    }
  }

  Future<void> _put(String key, JSAny value) async {
    final tx = _db.transaction('identity'.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = ((web.Event _) {
      done.complete();
    }).toJS;
    tx.onabort = ((web.Event _) {
      done.completeError(StateError('Device storage aborted'));
    }).toJS;
    tx.objectStore('identity').put(value, key.toJS);
    await done.future;
  }

  Future<void> generate() async {
    await exclusive(() async {
      final stored = await _request(_db.transaction('identity'.toJS).objectStore('identity').get('keys'.toJS));
      if (stored != null) {
        _keys = stored as DeviceCryptoKeyPair;
        return;
      }
      _keys =
          (await web.window.crypto.subtle
                  .generateKey(
                    {'name': 'ECDSA', 'namedCurve': 'P-256'}.jsify()!,
                    false,
                    ['sign'.toJS, 'verify'.toJS].toJS,
                  )
                  .toDart)
              as DeviceCryptoKeyPair;
      await _put('keys', _keys!);
    });
  }

  Future<String> publicKey() async {
    final data = await web.window.crypto.subtle.exportKey('spki', _keys!.publicKey).toDart;
    return base64Encode((data as JSArrayBuffer).toDart.asUint8List());
  }

  Future<String> sign(String message) async {
    final data = await web.window.crypto.subtle
        .sign(
          {'name': 'ECDSA', 'hash': 'SHA-256'}.jsify()!,
          _keys!.privateKey,
          Uint8List.fromList(utf8.encode(message)).toJS,
        )
        .toDart;
    return base64Encode((data as JSArrayBuffer).toDart.asUint8List());
  }

  Future<int> nextCounter() async {
    final tx = _db.transaction('identity'.toJS, 'readwrite');
    final store = tx.objectStore('identity');
    final done = Completer<int>();
    var next = 0;
    tx.oncomplete = ((web.Event _) {
      done.complete(next);
    }).toJS;
    tx.onabort = ((web.Event _) {
      done.completeError(StateError('Counter not persisted'));
    }).toJS;
    final request = store.get('counter'.toJS);
    request.onsuccess = ((web.Event _) {
      next = ((request.result as JSNumber?)?.toDartInt ?? 0) + 1;
      store.put(next.toJS, 'counter'.toJS);
    }).toJS;
    return done.future;
  }

  Future<void> saveRow(Map<String, dynamic> value) async {
    value = {for (final field in ['DeviceUUID', 'TerminalUUID', 'TenantUUID', 'CommerceAccountUUID', 'TerminalName']) field: value[field]};
    if (value.values.any((v) => v is! String || v.isEmpty)) throw StateError('Invalid activation identity.');
    await _put('device', jsonEncode(value).toJS);
    row = value;
  }
}

extension type DeviceCryptoKeyPair(JSObject _) implements JSObject {
  external web.CryptoKey get privateKey;
  external web.CryptoKey get publicKey;
}
