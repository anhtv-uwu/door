import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../data/lock_repository.dart';
import '../platform/ble.dart';
import 'app_state.dart';
import 'lock_page.dart';
import 'manual_credentials_page.dart';
import 'pairing_page.dart';
import 'share_page.dart';
import 'theme.dart';
import 'widgets.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.app});
  final AppState app;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoScan());
  }

  Future<void> _autoScan() async {
    // Web Bluetooth pickers need a real user tap, so on web we only
    // refresh readiness here; scanning starts from the Scan button.
    if (await app.ensureBluetooth() == BleState.on && !kIsWeb) {
      await app.startScan();
    }
  }

  Future<void> _toggleScan() async {
    if (app.scanning) {
      await app.stopScan();
      return;
    }
    final state = await app.ensureBluetooth();
    if (!mounted) return;
    if (state != BleState.on) {
      await _fixBluetooth(state);
      return;
    }
    try {
      await app.startScan();
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    }
  }

  Future<void> _fixBluetooth(BleState state) async {
    switch (state) {
      case BleState.blocked:
      case BleState.unauthorized:
        await app.system.openAppSettings();
      case BleState.locationOff:
        await app.system.openLocationSettings();
      case BleState.off:
        if (!await app.ble.enable()) await app.system.openBluetoothSettings();
      default:
        break;
    }
  }

  Future<void> _openLock(LockRecord lock) async {
    await app.stopScan();
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LockPage(app: app, lockId: lock.id),
      ),
    );
  }

  Future<void> _openDevice(DiscoveredLock device) async {
    final known = app.repository.match(
      deviceId: device.id,
      address: device.address,
      bleName: device.name,
    );
    if (known != null) {
      await _openLock(known);
      return;
    }

    // Older address-only tokens cannot be matched automatically on
    // platforms that hide Bluetooth MAC addresses. Let the user bind
    // the device they deliberately picked instead of starting a new
    // pairing (which would make the imported admin key unusable).
    final candidates = app.repository.linkCandidates(
      deviceId: device.id,
      address: device.address,
      bleName: device.name,
    );
    if (candidates.isNotEmpty) {
      final choice = await _chooseImportedLock(device, candidates);
      if (!mounted) return;
      if (choice.lock != null) {
        try {
          final linked = await app.repository.linkDiscoveredLock(
            lockId: choice.lock!.id,
            deviceId: device.id,
            bleName: device.name,
            address: device.address,
          );
          if (mounted) await _openLock(linked);
        } catch (e) {
          if (mounted) await showErrorSheet(context, e);
        }
        return;
      }
      if (choice.enterManually) {
        await _enterCredentialsManually(
          device,
          existingLock: candidates.length == 1 ? candidates.single : null,
        );
        return;
      }
      if (!choice.pairAsNew) return;
    }

    await _pairDevice(device);
  }

  Future<void> _enterCredentialsManually(
    DiscoveredLock device, {
    LockRecord? existingLock,
  }) async {
    await app.stopScan();
    if (!mounted) return;
    final saved = await Navigator.push<LockRecord>(
      context,
      MaterialPageRoute(
        builder: (_) => ManualCredentialsPage(
          app: app,
          device: device,
          existingLock: existingLock,
        ),
      ),
    );
    if (saved != null && mounted) await _openLock(saved);
  }

  Future<void> _pairDevice(DiscoveredLock device) async {
    await app.stopScan();
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PairingPage(app: app, device: device),
      ),
    );
  }

  Future<({LockRecord? lock, bool pairAsNew, bool enterManually})>
  _chooseImportedLock(
    DiscoveredLock device,
    List<LockRecord> candidates,
  ) async {
    var pairAsNew = false;
    var enterManually = false;
    final selected = await showDialog<LockRecord>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.link),
        title: const Text('Link this lock?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '“${device.name}” is not linked to a saved lock yet. '
                'If it is the lock you just imported, link it to use '
                'the saved admin key instead of pairing again.',
              ),
              const SizedBox(height: 12),
              for (final candidate in candidates)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.lock_outline),
                  title: Text(candidate.displayName),
                  subtitle: Text(
                    candidate.address ?? candidate.bleName ?? candidate.id,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(dialogContext, candidate),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              enterManually = true;
              Navigator.pop(dialogContext);
            },
            child: const Text('Enter key manually'),
          ),
          TextButton(
            onPressed: () {
              pairAsNew = true;
              Navigator.pop(dialogContext);
            },
            child: const Text('Pair as new'),
          ),
        ],
      ),
    );
    return (lock: selected, pairAsNew: pairAsNew, enterManually: enterManually);
  }

  Future<void> _manualMac() async {
    final mac = await promptText(
      context,
      title: 'Connect by MAC address',
      hint: 'AA:BB:CC:DD:EE:FF',
      helper: 'Android only — iOS does not expose MAC addresses.',
      action: 'Open',
      validate: (v) =>
          RegExp(r'^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$').hasMatch(v)
          ? null
          : 'Enter a valid MAC address',
    );
    if (mac == null || !mounted) return;
    _openDevice(
      DiscoveredLock(
        id: mac.toUpperCase(),
        name: 'Smart lock',
        rssi: -60,
        serviceUuids: const [],
        seenAt: DateTime.now(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([app, app.repository]),
          builder: (context, _) {
            final myLocks = app.repository.locks;
            final nearby = app.nearby
                .where(
                  (d) =>
                      app.repository.match(
                        deviceId: d.id,
                        address: d.address,
                        bleName: d.name,
                      ) ==
                      null,
                )
                .toList();
            return CustomScrollView(
              slivers: [
                SliverAppBar.large(
                  title: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [AppTheme.navy, AppTheme.royalBlue],
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(
                          Icons.lock_outline,
                          color: Colors.white,
                          size: 21,
                        ),
                      ),
                      const SizedBox(width: 12),
                      const Text('OurLock'),
                    ],
                  ),
                  actions: [
                    IconButton(
                      tooltip: 'Receive a shared lock',
                      icon: const Icon(Icons.key_outlined),
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => SharePage.receive(app: app),
                        ),
                      ),
                    ),
                  ],
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                  sliver: SliverList.list(
                    children: [
                      BluetoothBanner(
                        state: app.bleState,
                        onFix: () => _fixBluetooth(app.bleState),
                      ),
                      const SizedBox(height: 8),
                      Center(child: Radar(active: app.scanning)),
                      const SizedBox(height: 8),
                      Text(
                        app.scanning
                            ? 'Looking for smart locks…'
                            : 'Hold your phone near the lock',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 10),
                      Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: Theme.of(
                              context,
                            ).colorScheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.shield_outlined,
                                size: 15,
                                color: Theme.of(
                                  context,
                                ).colorScheme.onTertiaryContainer,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'No account · Keys stay on this phone',
                                style: Theme.of(context).textTheme.labelMedium
                                    ?.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.onTertiaryContainer,
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _toggleScan,
                        icon: Icon(app.scanning ? Icons.stop : Icons.search),
                        label: Text(
                          app.scanning ? 'Stop scan' : 'Scan for locks',
                        ),
                      ),
                      if (myLocks.isNotEmpty) ...[
                        const SizedBox(height: 28),
                        _section(context, 'My locks'),
                        for (final (i, lock) in myLocks.indexed)
                          FadeSlideIn(
                            index: i,
                            child: Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: _MyLockCard(
                                lock: lock,
                                device: app.deviceFor(lock),
                                onTap: () => _openLock(lock),
                              ),
                            ),
                          ),
                      ],
                      const SizedBox(height: 28),
                      _section(context, 'Nearby locks'),
                      if (nearby.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            app.scanning
                                ? 'No new locks yet. After a factory reset, '
                                      'pair here before opening the '
                                      'another lock-management app.'
                                : 'Tap Scan, then wake the lock by '
                                      'touching its keypad.',
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                      for (final (i, device) in nearby.indexed)
                        FadeSlideIn(
                          index: i,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _NearbyCard(
                              device: device,
                              canLink: app.repository
                                  .linkCandidates(
                                    deviceId: device.id,
                                    address: device.address,
                                    bleName: device.name,
                                  )
                                  .isNotEmpty,
                              onTap: () => _openDevice(device),
                            ),
                          ),
                        ),
                      const SizedBox(height: 24),
                      Wrap(
                        alignment: WrapAlignment.center,
                        children: [
                          if (!kIsWeb &&
                              defaultTargetPlatform == TargetPlatform.android)
                            TextButton(
                              onPressed: _manualMac,
                              child: const Text('Enter MAC manually'),
                            ),
                          TextButton(
                            onPressed: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => SharePage.receive(app: app),
                              ),
                            ),
                            child: const Text('Import a shared lock'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _section(BuildContext context, String title) => Text(
    title.toUpperCase(),
    style: Theme.of(context).textTheme.labelLarge?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      letterSpacing: 1.1,
    ),
  );
}

class _MyLockCard extends StatelessWidget {
  const _MyLockCard({required this.lock, this.device, required this.onTap});
  final LockRecord lock;
  final DiscoveredLock? device;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final nearby = device != null;
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: Hero(
          tag: 'lock-${lock.id}',
          child: CircleAvatar(
            radius: 26,
            backgroundColor: nearby
                ? scheme.primaryContainer
                : scheme.surfaceContainerHighest,
            child: Icon(
              Icons.lock_outline,
              color: nearby ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
        title: Text(
          lock.displayName,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
        subtitle: Text(lock.address ?? lock.bleName ?? lock.id),
        trailing: nearby
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                      color: AppTheme.success,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SignalMeter(signal: device!.signal),
                  const SizedBox(width: 4),
                  const Icon(Icons.chevron_right, size: 20),
                ],
              )
            : const Chip(label: Text('Not nearby')),
        onTap: onTap,
      ),
    );
  }
}

class _NearbyCard extends StatelessWidget {
  const _NearbyCard({
    required this.device,
    required this.onTap,
    this.canLink = false,
  });
  final DiscoveredLock device;
  final VoidCallback onTap;
  final bool canLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: CircleAvatar(
          radius: 26,
          backgroundColor: scheme.secondaryContainer,
          child: const Icon(Icons.lock_open_outlined),
        ),
        title: Text(
          device.name,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
        subtitle: Text(
          device.address ??
              (canLink ? 'Tap to link imported lock' : 'Tap to pair'),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SignalMeter(signal: device.signal),
            const SizedBox(width: 8),
            Chip(label: Text(canLink ? 'Link' : 'Pair')),
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}
