import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';

import 'app/app_model.dart';
import 'ui/home_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final model = await AppModel.load();
  unawaited(model.start());
  AppLifecycleListener(
    onResume: model.checkStorageAccess,
    onExitRequested: () async {
      await model.shutdown();
      return AppExitResponse.exit;
    },
  );
  runApp(FileTransferPlusApp(model: model));
}

class FileTransferPlusApp extends StatelessWidget {
  const FileTransferPlusApp({super.key, required this.model});

  final AppModel model;

  static ThemeData _theme(Brightness brightness) => ThemeData(
    colorSchemeSeed: Colors.indigo,
    brightness: brightness,
    visualDensity: VisualDensity.compact,
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'FileTransferPlus',
    debugShowCheckedModeBanner: false,
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: HomePage(model: model),
  );
}
