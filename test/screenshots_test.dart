import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/protocol/lock_client.dart';
import 'package:ourlock/data/lock_repository.dart';
import 'package:ourlock/data/lock_service.dart';
import 'package:ourlock/platform/ble.dart';
import 'package:ourlock/platform/system.dart';
import 'package:ourlock/platform/vault.dart';
import 'package:ourlock/ui/app_state.dart';
import 'package:ourlock/ui/cards_page.dart';
import 'package:ourlock/ui/home_page.dart';
import 'package:ourlock/ui/lock_page.dart';
import 'package:ourlock/ui/pairing_page.dart';
import 'package:ourlock/ui/settings_page.dart';
import 'package:ourlock/ui/share_page.dart';
import 'package:ourlock/ui/theme.dart';

/// Golden-file screenshots for the README (docs/screenshots/).
///
/// Rendered by the widget tester at phone size with real Roboto /
/// MaterialIcons fonts from the Flutter SDK cache — no device needed.
/// They run only when explicitly requested, because pixels vary by
/// host font stack:
///
///   OURLOCK_SCREENSHOTS=1 flutter test --update-goldens test/screenshots_test.dart
final bool _enabled = Platform.environment['OURLOCK_SCREENSHOTS'] == '1';

LockRecord _record({List<String> cards = const []}) => LockRecord(
  id: LockRecord.idFor(address: 'AA:BB:CC:DD:EE:FF'),
  deviceId: 'AA:BB:CC:DD:EE:FF',
  address: 'AA:BB:CC:DD:EE:FF',
  bleName: 'DL4AB12CD',
  label: 'Front door',
  keys: LockKeys(
    adminKey: Uint8List.fromList(List.filled(16, 7)),
    password: Uint8List.fromList([1, 2, 3, 4]),
  ),
  cards: cards,
  addedAt: DateTime(2026),
);

Future<AppState> _appState({bool withLock = true}) async {
  final repository = LockRepository(MemoryVault());
  await repository.load();
  if (withLock) {
    await repository.upsert(_record(cards: const ['04a1b2c3', '04d5e6f7']));
  }
  final ble = BleService();
  return AppState(
    repository: repository,
    ble: ble,
    system: SystemService(),
    locks: LockService(ble),
  );
}

Future<void> _loadRealFonts() async {
  // Bundled app fonts (Lexend/SourceSans3) are not auto-loaded by the
  // widget tester, so register the exact files shipped in pubspec.
  final bundled = Directory('assets/fonts');
  if (bundled.existsSync()) {
    Future<ByteData> bundledBytes(String name) async => ByteData.view(
      (await File('${bundled.path}/$name').readAsBytes()).buffer,
    );
    final lexend = FontLoader('Lexend')
      ..addFont(bundledBytes('Lexend-400.ttf'))
      ..addFont(bundledBytes('Lexend-500.ttf'))
      ..addFont(bundledBytes('Lexend-600.ttf'))
      ..addFont(bundledBytes('Lexend-700.ttf'))
      ..addFont(bundledBytes('Lexend-800.ttf'));
    await lexend.load();
    final sourceSans = FontLoader('SourceSans3')
      ..addFont(bundledBytes('SourceSans3-400.ttf'))
      ..addFont(bundledBytes('SourceSans3-600.ttf'))
      ..addFont(bundledBytes('SourceSans3-700.ttf'));
    await sourceSans.load();
  }
  final roots = [
    Platform.environment['FLUTTER_ROOT'],
    '/tmp/flutter-sdk/flutter',
  ].whereType<String>();
  for (final root in roots) {
    final dir = Directory('$root/bin/cache/artifacts/material_fonts');
    if (!dir.existsSync()) continue;
    Future<ByteData> bytes(String name) async =>
        ByteData.view((await File('${dir.path}/$name').readAsBytes()).buffer);
    // FilledButton labels in this SDK resolve through brand font
    // families; register the Roboto files under those names too so
    // button text does not fall back to the blocky test font.
    for (final family in ['Roboto', 'Roboto Flex', 'Google Sans']) {
      final loader = FontLoader(family)
        ..addFont(bytes('Roboto-Regular.ttf'))
        ..addFont(bytes('Roboto-Medium.ttf'))
        ..addFont(bytes('Roboto-Bold.ttf'));
      await loader.load();
    }
    final icons = FontLoader('MaterialIcons')
      ..addFont(bytes('MaterialIcons-Regular.otf'));
    await icons.load();
    // The test engine has no 'monospace' family; stand in with Roboto
    // so fingerprint/token text renders instead of block glyphs.
    final mono = FontLoader('monospace')
      ..addFont(bytes('Roboto-Regular.ttf'))
      ..addFont(bytes('Roboto-Bold.ttf'));
    await mono.load();
    return;
  }
}

void _phoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 700));
}

void main() {
  setUpAll(() async {
    await _loadRealFonts();
    // No BLE bridge in tests: give the event channel a silent handler
    // so subscriptions in AppState do not surface MissingPlugin errors.
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
          const EventChannel('ourlock/ble/events'),
          MockStreamHandler.inline(onListen: (args, sink) {}),
        );
  });

  testWidgets('screenshot: home (empty)', (tester) async {
    _phoneSize(tester);
    final app = await _appState(withLock: false);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: HomePage(app: app),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/01-home-empty.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: home (my locks)', (tester) async {
    _phoneSize(tester);
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: HomePage(app: app),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/02-home.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: home (dark)', (tester) async {
    _phoneSize(tester);
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        themeMode: ThemeMode.dark,
        home: HomePage(app: app),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/03-home-dark.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: pairing', (tester) async {
    _phoneSize(tester);
    final app = await _appState(withLock: false);
    final device = DiscoveredLock(
      id: 'AA:BB:CC:DD:EE:FF',
      name: 'DL4AB12CD',
      rssi: -48,
      serviceUuids: const [],
      seenAt: DateTime(2026),
    );
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: PairingPage(app: app, device: device),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/04-pairing.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: lock detail', (tester) async {
    _phoneSize(tester);
    // Keep the auto status-check "connecting" forever: the hero shows
    // its working state and no error sheet appears.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('ourlock/ble'), (
          call,
        ) async {
          if (call.method == 'connect') return Completer<Object?>().future;
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('ourlock/ble'), null),
    );
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: LockPage(app: app, lockId: _record().id),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/05-lock.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: cards', (tester) async {
    _phoneSize(tester);
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: CardsPage(app: app, lockId: _record().id),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/06-cards.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: secure share', (tester) async {
    _phoneSize(tester);
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: SharePage.send(app: app, lock: _record()),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/07-share.png'),
    );
  }, skip: !_enabled);

  testWidgets('screenshot: settings', (tester) async {
    _phoneSize(tester);
    final app = await _appState();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        home: SettingsPage(app: app, lockId: _record().id),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screenshots/08-settings.png'),
    );
  }, skip: !_enabled);
}
