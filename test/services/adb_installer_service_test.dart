import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_transfer_plus/services/adb_installer_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late HttpServer web;
  late int port;
  late List<String> logs;
  var status = 200;
  var requests = 0;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('adbtest');
    logs = [];
    status = 200;
    requests = 0;
    const script = '#!/bin/sh\necho fake adb\n';
    final zip = ZipEncoder().encode(
      Archive()..addFile(ArchiveFile.string('platform-tools/adb', script)),
    );
    web = await HttpServer.bind('127.0.0.1', 0);
    port = web.port;
    web.listen((request) {
      requests++;
      request.response
        ..statusCode = status
        ..add(zip)
        ..close();
    });
  });
  tearDown(() async {
    await web.close(force: true);
    await temp.delete(recursive: true);
  });

  Future<String?> ensure({String path = '', String os = 'linux'}) =>
      AdbInstallerService(
        supportDirectory: Directory(p.join(temp.path, 'support')),
        onLog: (entry) => logs.add(entry.message),
        source: Uri.parse('http://127.0.0.1:$port/tools.zip'),
        operatingSystem: os,
        environment: {'PATH': path},
      ).ensureAdb();

  test('downloads once, then uses the installed copy', () async {
    final adb = await ensure();
    expect(adb, p.join(temp.path, 'support', 'platform-tools', 'adb'));
    expect((await Process.run(adb!, [])).stdout, 'fake adb\n');
    expect(logs, [
      'ADB not found. Downloading Android platform-tools...',
      'ADB installed. USB detection active.',
    ]);
    expect(
      Directory(p.join(temp.path, 'support'))
          .listSync()
          .map((e) => p.basename(e.path)),
      ['platform-tools'],
    );
    expect(await ensure(), adb);
    expect(requests, 1);
  }, skip: Platform.isWindows);

  test('prefers adb from PATH over a download', () async {
    final adb = File(p.join(temp.path, 'adb'))..createSync();
    expect(await ensure(path: '/nowhere:${temp.path}'), adb.path);
    expect(requests, 0);
  }, skip: Platform.isWindows);

  test('survives server errors and being offline', () async {
    status = 404;
    expect(await ensure(), isNull);
    expect(logs.last, contains('server answered 404'));
    await web.close(force: true);
    expect(await ensure(), isNull);
    expect(logs.last, contains('no connection'));
    expect(Directory(p.join(temp.path, 'support')).listSync(), isEmpty);
  }, skip: Platform.isWindows);

  test('does nothing on Android', () async {
    expect(await ensure(os: 'android'), isNull);
    expect(logs, isEmpty);
  });
}
