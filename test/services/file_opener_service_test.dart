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

  test('Linux passes the name to xdg-open unchanged', () async {
    final temp = await Directory.systemTemp.createTemp('opener');
    addTearDown(() => temp.delete(recursive: true));
    final seen = File(p.join(temp.path, 'seen'));
    final tool = File(p.join(temp.path, 'xdg-open'))
      ..writeAsStringSync(
        '#!/bin/sh\nprintf %s "\$1" > "${seen.path}"\nexit \$CODE\n',
      );
    await Process.run('chmod', ['+x', tool.path]);
    FileOpenerService opener(String path, int code) => FileOpenerService(
      operatingSystem: 'linux',
      run: (executable, arguments, {environment}) => Process.run(
        '/bin/$executable',
        arguments,
        environment: {'PATH': path, 'CODE': '$code'},
      ),
    );
    const name = '/x/a "b" \$(touch c);&.txt';
    await opener(temp.path, 0).open(name);
    expect(seen.readAsStringSync(), name);
    Matcher fails(String text) =>
        throwsA(isA<RemoteException>().having((e) => e.message, '', text));
    await expectLater(
      opener(temp.path, 3).open(name),
      fails('no app can open this file'),
    );
    await expectLater(
      opener('/nowhere', 0).open(name),
      fails('xdg-open is not installed'),
    );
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
