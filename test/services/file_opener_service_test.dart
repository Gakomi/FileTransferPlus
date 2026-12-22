import 'dart:io';

import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/services/file_opener_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('Windows never puts the name on the command line', () async {
    const path = r'C:\Temp\a&calc.txt';
    late List<String> command;
    late Map<String, String> variables;
    await FileOpenerService(
      operatingSystem: 'windows',
      run: (executable, arguments, {environment}) async {
        command = [executable, ...arguments];
        variables = environment!;
        return ProcessResult(1, 0, '', '');
      },
    ).open(path);
    expect(command.join(' '), isNot(contains('calc')));
    expect(variables.values, [path]);
  });

  group('Linux', () {
    late Directory temp;
    late File file;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('opener');
      file = File(p.join(temp.path, 'a "b" \$(touch c);&.txt'))..createSync();
    });
    tearDown(() => temp.delete(recursive: true));

    test('passes the name to gio unchanged', () async {
      final seen = File(p.join(temp.path, 'seen'));
      final tool = File(p.join(temp.path, 'gio'))
        ..writeAsStringSync('#!/bin/sh\nprintf "%s|" "\$@" > "${seen.path}"\n');
      await Process.run('chmod', ['+x', tool.path]);
      await FileOpenerService(
        operatingSystem: 'linux',
        run: (executable, arguments, {environment}) => Process.run(
          '/bin/$executable',
          arguments,
          environment: {'PATH': temp.path},
        ),
      ).open(file.path);
      expect(seen.readAsStringSync(), 'open|${file.path}|');
    });

    /// Opens [file] with tools that exit with these codes; returns which ran.
    Future<List<String>> open(int gio, [int xdgOpen = 0]) async {
      final ran = <String>[];
      await FileOpenerService(
        operatingSystem: 'linux',
        run: (executable, arguments, {environment}) async {
          ran.add(arguments[3]);
          final code = arguments[3] == 'gio' ? gio : xdgOpen;
          return ProcessResult(1, code, '', '');
        },
      ).open(file.path);
      return ran;
    }

    Matcher fails(String code) =>
        throwsA(isA<RemoteException>().having((e) => e.code, 'code', code));

    test('uses the system xdg-open only without gio', () async {
      expect(await open(0), ['gio']);
      expect(await open(127), ['gio', '/usr/bin/xdg-open']);
    });

    test('tells a missing app from other errors', () async {
      await expectLater(open(2), fails(FileOpenerService.noAppCode));
      await expectLater(open(127, 3), fails(FileOpenerService.noAppCode));
      await expectLater(open(127, 127), fails('open'));
      file.deleteSync();
      await expectLater(open(0), fails('open'));
    });
  }, skip: !Platform.isLinux);

  test('recognises programs', () {
    for (final name in ['a.exe', 'A.BAT', 'photo.jpg.lnk', 'x.desktop']) {
      expect(FileOpenerService.isProgram(name), isTrue, reason: name);
    }
    for (final name in ['a.txt', 'exe', 'movie.mkv', 'a.pdf']) {
      expect(FileOpenerService.isProgram(name), isFalse, reason: name);
    }
  });

  test('cleaning removes only old previews', () async {
    final temp = await Directory.systemTemp.createTemp('previews');
    addTearDown(() => temp.delete(recursive: true));
    final cache = PreviewCache(() async => temp);
    final old = File(await cache.newPath('a.txt'))..createSync();
    final recent = File(await cache.newPath('a.txt'))..createSync();
    final other = Directory(p.join(temp.path, 'other'))..createSync();
    expect(old.path, isNot(recent.path));
    for (final folder in [old.parent, other]) {
      await Process.run('touch', ['-d', '3 days ago', folder.path]);
    }
    await cache.clean();
    expect(old.parent.existsSync(), isFalse);
    expect(recent.existsSync(), isTrue);
    expect(other.existsSync(), isTrue);
  }, skip: !Platform.isLinux);
}
