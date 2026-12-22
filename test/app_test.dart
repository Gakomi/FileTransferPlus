import 'dart:io';

import 'package:file_transfer_plus/app/app_model.dart';
import 'package:file_transfer_plus/app/file_source.dart';
import 'package:file_transfer_plus/main.dart';
import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/net/server.dart';
import 'package:file_transfer_plus/net/transfers.dart';
import 'package:file_transfer_plus/services/discovery_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Drives the real UI against a real server on the loopback interface.
void main() {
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

    await doubleTap(tester, 'photo.jpg');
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

  testWidgets('asks before overwriting', (tester) async {
    await setUpApp(tester, const Size(1280, 800));
    File(path('shared', 'notes.txt')).writeAsStringSync('old');
    await connect(tester);
    await doubleTap(tester, 'notes.txt');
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

  /// Lists the test server in the pill bar, as if just discovered.
  Future<void> discover(WidgetTester tester) async {
    model.discovery = _FakeDiscovery([
      DiscoveredDevice(
        id: 's',
        name: 'Living room',
        platform: 'android',
        addresses: const ['127.0.0.1'],
        port: server.port,
      ),
    ]);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(FileTransferPlusApp(model: model));
    await tester.pump();
  }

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

class _FakeDiscovery extends DiscoveryService {
  _FakeDiscovery(this._devices)
    : super(
        self: const DeviceIdentity(id: 'me', name: 'me'),
        tcpPort: 0,
      );

  final List<DiscoveredDevice> _devices;

  @override
  Stream<List<DiscoveredDevice>> get devices => _stream;
  late final _stream = Stream.value(_devices).asBroadcastStream();
}
