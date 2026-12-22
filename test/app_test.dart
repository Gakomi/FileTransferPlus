import 'dart:io';

import 'package:file_transfer_plus/app/app_model.dart';
import 'package:file_transfer_plus/app/file_source.dart';
import 'package:file_transfer_plus/main.dart';
import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/net/server.dart';
import 'package:file_transfer_plus/net/transfers.dart';
import 'package:file_transfer_plus/services/discovery_service.dart';
import 'package:file_transfer_plus/services/file_opener_service.dart';
import 'package:file_transfer_plus/services/usb_discovery_service.dart';
import 'package:file_transfer_plus/ui/external_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Drives the real UI against a real server on the loopback interface.
void main() {
  setUpAll(() => ExternalDrop.supported = false);
  late Directory temp;
  late AppModel model;
  late FileServerHandle server;
  PairingRequest? incoming;

  String path(String a, [String? b, String? c]) => p.join(temp.path, a, b, c);

  Future<void> setUpApp(WidgetTester tester, Size size) async {
    incoming = null;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('ftplus');
      File(path('local', 'docs', 'nested.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('nested');
      File(path('local', 'notes.txt')).writeAsStringSync('notes');
      File(path('shared', 'photo.jpg'))
        ..createSync(recursive: true)
        ..writeAsStringSync('photo');
      server = await FileServerHandle.start(
        ServerConfig(
          identity: const DeviceIdentity(id: 's', name: 'Server'),
          code: 'ABCD2345',
          rootPath: path('shared'),
          port: 0,
        ),
        onPairing: (request) => incoming = request,
      );
      SharedPreferences.setMockInitialValues({'name': 'Test PC'});
      model = AppModel(
        preferences: await SharedPreferences.getInstance(),
        localStart: path('local'),
        defaultShare: path('own share'),
      );
      await model.local.attach(const LocalSource(), model.localStart);
    });
    addTearDown(
      () => tester.runAsync(() async {
        await model.shutdown();
        await server.stop();
        await temp.delete(recursive: true);
      }),
    );
    await tester.pumpWidget(FileTransferPlusApp(model: model));
  }

  Future<void> until(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 500; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
      if (condition()) return;
    }
    fail('Timed out; log: ${model.logs.value.map((e) => e.message)}');
  }

  Future<void> connect(WidgetTester tester) async {
    Finder field(String label) => find.widgetWithText(TextField, label);
    await tester.tap(find.text('Enter address'));
    await tester.pumpAndSettle();
    await tester.enterText(field('Host'), '127.0.0.1');
    await tester.enterText(field('Port'), '${server.port}');
    await tester.enterText(field('Pairing code'), 'abcd2345');
    await tester.tap(find.text('Connect'));
    await until(tester, () => model.remote.items.isNotEmpty);
  }

  Future<void> doubleTap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).first);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text(text).first);
    await tester.pump();
  }

  testWidgets('connects, browses and transfers both ways', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    expect(find.text('Not connected'), findsOneWidget);
    await connect(tester);
    expect(find.text('photo.jpg'), findsOneWidget);

    await tester.tap(find.text('photo.jpg'));
    await tester.pump();
    await tester.tap(find.byTooltip('Download selected'));
    await until(tester, () => File(path('local', 'photo.jpg')).existsSync());

    await tester.tap(find.byTooltip('Expand'));
    await until(tester, () => find.text('nested.txt').evaluate().isNotEmpty);
    await tester.tap(find.text('docs'));
    await tester.pump();
    await tester.tap(find.byTooltip('Upload selected'));
    await until(
      tester,
      () => File(path('shared', 'docs', 'nested.txt')).existsSync(),
    );
    await until(tester, () => model.remote.items.length == 2);
    expect(model.transfers.tasks.map((t) => t.status).toSet(), {
      TransferStatus.completed,
    });

    await tester.tap(find.text('Disconnect'));
    await tester.pump();
    expect(find.text('Not connected'), findsOneWidget);
  });

  testWidgets('jumps to / and logs folders that cannot be opened', (
    tester,
  ) async {
    await setUpApp(tester, const Size(1280, 800));
    await tester.tap(find.byTooltip('Go to').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('/').last);
    await until(tester, () => model.local.path == '/');
    expect(model.local.items.map((i) => i.path), contains('/usr'));

    await tester.runAsync(() => model.local.open('/proc/1/fd'));
    expect(model.local.path, '/');
    expect(model.logs.value.last.message, '/proc/1/fd: Permission denied');
  }, skip: !Platform.isLinux);

  Future<void> rightClick(WidgetTester tester, Finder finder) async {
    await tester.tap(
      finder,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String entry) async {
    await tester.tap(find.widgetWithText(PopupMenuItem<VoidCallback>, entry));
    await tester.pumpAndSettle();
  }

  Future<void> drag(
    WidgetTester tester,
    Finder from,
    Offset to, {
    PointerDeviceKind kind = PointerDeviceKind.mouse,
  }) async {
    final gesture = await tester.startGesture(
      tester.getCenter(from),
      kind: kind,
    );
    if (kind == PointerDeviceKind.touch) {
      await tester.pump(const Duration(milliseconds: 600));
    }
    await gesture.moveBy(const Offset(10, 0));
    await tester.pump();
    await gesture.moveTo(to);
    await tester.pump();
    await gesture.up();
    await tester.pump();
  }

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
    testWidgets('drags between the panes by ${kind.name}', (tester) async {
      await setUpApp(tester, const Size(1280, 800));
      await connect(tester);
      await drag(
        tester,
        find.text('photo.jpg'),
        tester.getCenter(find.text('docs')),
        kind: kind,
      );
      await until(
        tester,
        () => File(path('local', 'docs', 'photo.jpg')).existsSync(),
      );
      await drag(
        tester,
        find.text('notes.txt'),
        tester.getCenter(find.text('Remote')) + const Offset(100, 200),
        kind: kind,
      );
      await until(tester, () => File(path('shared', 'notes.txt')).existsSync());
      // Within one pane, nothing happens.
      await drag(
        tester,
        find.text('notes.txt').first,
        tester.getCenter(find.text('docs')),
        kind: kind,
      );
      expect(model.transfers.tasks, hasLength(2));
      expect(find.text('Rename'), findsNothing);
      // Let the refresh after the upload finish.
      await until(
        tester,
        () =>
            model.remote.items.any((item) => item.name == 'notes.txt') &&
            !model.remote.loading &&
            !model.local.loading,
      );
    });
  }

  testWidgets('menu renames, copies and deletes on both sides', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await connect(tester);

    // Remote -> remote, on the other device itself.
    await rightClick(tester, find.text('photo.jpg'));
    await choose(tester, 'Copy');
    await rightClick(tester, find.text('photo.jpg'));
    await choose(tester, 'Paste');
    await until(
      tester,
      () => find.text('photo (copy).jpg').evaluate().isNotEmpty,
    );
    expect(model.transfers.tasks, isEmpty);

    // Remote -> local folder.
    await rightClick(tester, find.text('docs'));
    await choose(tester, 'Paste into "docs"');
    await until(
      tester,
      () => File(path('local', 'docs', 'photo.jpg')).existsSync(),
    );

    await rightClick(tester, find.text('photo (copy).jpg'));
    await choose(tester, 'Rename');
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'new.jpg',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await until(tester, () => File(path('shared', 'new.jpg')).existsSync());
    await until(
      tester,
      () => model.remote.items.any((i) => i.name == 'new.jpg'),
    );
    await tester.pumpAndSettle();

    await rightClick(tester, find.text('new.jpg'));
    await choose(tester, 'Delete');
    expect(File(path('shared', 'new.jpg')).existsSync(), isTrue);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await until(tester, () => find.text('new.jpg').evaluate().isEmpty);
    expect(File(path('shared', 'new.jpg')).existsSync(), isFalse);

    // The clipboard does not outlive the connection.
    await tester.tap(find.text('Disconnect'));
    await tester.pump();
    expect(model.clipboard, isNull);
  });

  testWidgets('double-click opens files', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    File(path('shared', 'tool.exe')).writeAsStringSync('program');
    final opener = model.opener = _FakeOpener();
    model.previews = PreviewCache(() async => temp);
    await connect(tester);

    await doubleTap(tester, 'notes.txt');
    await until(tester, () => opener.opened.isNotEmpty);
    expect(opener.opened, [path('local', 'notes.txt')]);
    expect(model.logs.value.last.message, 'Opening notes.txt...');
    expect(model.transfers.tasks, isEmpty);

    await doubleTap(tester, 'photo.jpg');
    await until(tester, () => opener.opened.length == 2);
    expect(p.basename(opener.opened.last), 'photo.jpg');
    expect(File(opener.opened.last).readAsStringSync(), 'photo');
    expect(File(path('local', 'photo.jpg')).existsSync(), isFalse);
    // Unchanged, so not downloaded again.
    await tester.pump(const Duration(seconds: 1));
    await doubleTap(tester, 'photo.jpg');
    await until(tester, () => opener.opened.length == 3);
    expect(opener.opened[2], opener.opened[1]);
    expect(model.transfers.tasks, hasLength(1));

    opener.error = const RemoteException(FileOpenerService.noAppCode, '');
    await tester.pump(const Duration(seconds: 1));
    await doubleTap(tester, 'photo.jpg');
    await until(
      tester,
      () =>
          model.logs.value.last.message == 'No default app found for photo.jpg',
    );
    opener.error = null;

    await doubleTap(tester, 'tool.exe');
    await tester.pumpAndSettle();
    expect(find.text('Open "tool.exe"?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(model.transfers.tasks, hasLength(1));

    await rightClick(tester, find.text('notes.txt').first);
    await choose(tester, 'Open');
    await until(tester, () => opener.opened.length == 4);
    await rightClick(tester, find.text('notes.txt').first);
    await choose(tester, 'Upload');
    await until(
      tester,
      () => model.remote.items.any((item) => item.name == 'notes.txt'),
    );
    expect(File(path('shared', 'notes.txt')).existsSync(), isTrue);
  });

  testWidgets('keyboard shortcuts', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    Future<void> press(LogicalKeyboardKey key, {bool shift = false}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(key);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    await tester.tap(find.text('notes.txt'));
    await tester.pump();
    await press(LogicalKeyboardKey.keyC);
    await press(LogicalKeyboardKey.keyV);
    await until(
      tester,
      () => find.text('notes (copy).txt').evaluate().isNotEmpty,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsNWidgets(2));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('Delete "notes.txt"?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await press(LogicalKeyboardKey.keyN, shift: true);
    await tester.pumpAndSettle();
    expect(find.text('New folder'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Typing in the path field must not touch files.
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final size in [const Size(360, 740), const Size(1280, 800)]) {
    testWidgets('long press opens the menu at ${size.width}', (tester) async {
      await setUpApp(tester, size);
      await tester.longPress(find.text('notes.txt'));
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      await choose(tester, 'Select more');
      await tester.tap(find.text('docs'));
      await tester.pump();
      expect(model.local.selection, hasLength(2));

      // Below the last row: the menu of the folder itself.
      await tester.longPressAt(
        tester.getCenter(find.text('notes.txt')) + const Offset(0, 90),
      );
      await tester.pumpAndSettle();
      expect(find.text('New folder'), findsOneWidget);
      expect(find.text('Select more'), findsNothing);
      expect(model.local.selection, isEmpty);
    });
  }

  testWidgets('asks before overwriting', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    File(path('shared', 'notes.txt')).writeAsStringSync('old');
    await connect(tester);
    await tester.tap(find.text('notes.txt').first);
    await tester.pump();
    await tester.tap(find.byTooltip('Upload selected'));
    await tester.pumpAndSettle();
    expect(find.text('Already exists'), findsOneWidget);
    expect(model.transfers.tasks, isEmpty);
    await tester.tap(find.text('Overwrite'));
    await until(
      tester,
      () => model.transfers.tasks.every((task) => task.isFinished),
    );
    expect(File(path('shared', 'notes.txt')).readAsStringSync(), 'notes');
  });

  testWidgets('reports a wrong code in the log', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await tester.runAsync(
      () => model.connect('127.0.0.1', server.port, 'NOPE'),
    );
    await tester.pump();
    expect(find.textContaining('Wrong pairing code'), findsOneWidget);
    expect(find.text('Disconnect'), findsNothing);
  });

  DiscoveredDevice device(
    String id,
    String name,
    ConnectionType type, [
    int? port,
  ]) => DiscoveredDevice(
    id: id,
    name: name,
    platform: 'android',
    addresses: const ['127.0.0.1'],
    port: port ?? server.port,
    connectionType: type,
  );

  /// Lists the test server in the pill bar, as if just discovered.
  Future<void> discover(WidgetTester tester, {bool usb = false}) async {
    model.discovery = _FakeDiscovery([
      device('s', 'Living room', ConnectionType.wifi),
    ]);
    if (usb) {
      model.usb = _FakeUsb([device('usb:123', 'Pixel 9', ConnectionType.usb)]);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(FileTransferPlusApp(model: model));
    await tester.pump();
  }

  testWidgets('USB and Wi-Fi share one approval', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await discover(tester, usb: true);
    expect(find.byIcon(Icons.usb), findsOneWidget);
    expect(find.byIcon(Icons.wifi), findsOneWidget);

    await tester.tap(find.text('Living room'));
    await until(tester, () => incoming != null);
    incoming!.respond(true);
    await until(tester, () => model.remote.items.isNotEmpty);
    await until(tester, () => incoming == null);
    await tester.tap(find.text('Pixel 9'));
    await tester.pump();
    await until(tester, () => model.remote.items.isNotEmpty);
    expect(model.device!.connectionType, ConnectionType.usb);
    expect(incoming, isNull);
  });

  testWidgets('a phone can be approved over USB alone', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await discover(tester, usb: true);
    await tester.tap(find.text('Pixel 9'));
    await until(tester, () => incoming != null);
    incoming!.respond(true);
    await until(tester, () => model.remote.items.isNotEmpty);
    await until(tester, () => incoming == null);
  });

  testWidgets('explains when the app is closed on the phone', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await tester.runAsync(() async {
      // adb accepts the connection, then drops it if nothing listens there.
      final closed = await ServerSocket.bind('127.0.0.1', 0);
      closed.listen((socket) => socket.destroy());
      await model.connectTo(
        device('usb:1', 'Phone', ConnectionType.usb, closed.port),
      );
      await closed.close();
    });
    await tester.pump();
    expect(find.textContaining('open FileTransferPlus'), findsOneWidget);
  });

  testWidgets('one click connects, asking the other side once', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await discover(tester);
    expect(find.byIcon(Icons.android), findsOneWidget);

    await tester.tap(find.text('Living room'));
    await until(tester, () => incoming != null);
    await until(tester, () => model.comparisonNumber != null);
    expect(incoming!.name, 'Test PC');
    expect(incoming!.number, model.comparisonNumber);
    expect(find.textContaining(incoming!.number), findsOneWidget);
    expect(model.connection, isNull);
    incoming!.respond(true);
    await until(tester, () => model.remote.items.isNotEmpty);
    expect(find.text('photo.jpg'), findsOneWidget);
    await until(tester, () => incoming == null);

    await tester.tap(find.text('Disconnect'));
    await tester.pump();
    await tester.tap(find.text('Living room'));
    await until(tester, () => model.remote.items.isNotEmpty);
    expect(incoming, isNull, reason: 'the pairing is remembered');
  });

  testWidgets('declining or cancelling grants nothing', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    await discover(tester);
    await tester.tap(find.text('Living room'));
    await until(tester, () => incoming != null);
    incoming!.respond(false);
    await until(tester, () => !model.connecting);
    expect(model.connection, isNull);
    expect(find.textContaining('declined'), findsOneWidget);
    await until(tester, () => incoming == null);

    await tester.tap(find.text('Living room'));
    await until(tester, () => incoming != null);
    await until(tester, () => model.comparisonNumber != null);
    await tester.tap(find.text('Cancel'));
    await until(tester, () => !model.connecting);
    expect(model.connection, isNull);
    await until(tester, () => incoming == null);
  });

  testWidgets('asks before letting a device in', (tester) async {
    await setUpApp(tester, const Size(360, 740));
    bool? answer;
    PairingRequest request() => PairingRequest(
      name: 'Phone',
      address: '192.168.1.9',
      number: '123 456',
      respond: (allow) => answer = allow,
    );
    model.pairingRequest.value = request();
    await tester.pumpAndSettle();
    expect(find.text('123 456'), findsOneWidget);
    model.pairingRequest.value = null;
    await tester.pumpAndSettle();
    expect(find.text('123 456'), findsNothing);
    expect(answer, isNull);

    model.pairingRequest.value = request();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Allow'));
    await tester.pumpAndSettle();
    expect(answer, isTrue);
    expect(find.text('123 456'), findsNothing);
  });

  testWidgets('fits a phone and opens every tab', (tester) async {
    await setUpApp(tester, const Size(360, 740));
    for (final tab in ['Remote', 'Queue', 'Log', 'Local']) {
      await tester.tap(find.widgetWithText(Tab, tab));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Sharing'));
    await tester.pumpAndSettle();
    expect(find.text('Let other devices connect'), findsOneWidget);
  });
}

class _FakeOpener extends FileOpenerService {
  final List<String> opened = [];
  Object? error;

  @override
  Future<void> open(String path) async {
    if (error case final error?) throw error;
    opened.add(path);
  }
}

class _FakeDiscovery extends DiscoveryService {
  _FakeDiscovery(this._devices)
    : super(
        self: const DeviceIdentity(id: 'me', name: 'me'),
        tcpPort: 0,
      );

  final List<DiscoveredDevice> _devices;

  @override
  List<DiscoveredDevice> get current => _devices;
}

class _FakeUsb extends UsbDiscoveryService {
  _FakeUsb(this._devices);

  final List<DiscoveredDevice> _devices;

  @override
  List<DiscoveredDevice> get current => _devices;

  @override
  Future<void> stop() async {}
}
