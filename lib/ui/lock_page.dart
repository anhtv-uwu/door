import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/protocol/lock_client.dart' hide LogsPage;
import '../data/lock_repository.dart';
import 'app_state.dart';
import 'cards_page.dart';
import 'logs_page.dart';
import 'settings_page.dart';
import 'theme.dart';
import 'widgets.dart';

enum _Job { idle, checking, unlocking, locking, pin, firmware }

class LockPage extends StatefulWidget {
  const LockPage({super.key, required this.app, required this.lockId});
  final AppState app;
  final String lockId;

  @override
  State<LockPage> createState() => _LockPageState();
}

class _LockPageState extends State<LockPage>
    with SingleTickerProviderStateMixin {
  _Job _job = _Job.idle;
  LinkPhase? _phase;
  LockStatus? _status;
  String? _note;
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  AppState get app => widget.app;
  LockRecord? get lock => app.repository.byId(widget.lockId);
  bool get _busy => _job != _Job.idle;

  @override
  void initState() {
    super.initState();
    _pulse.repeat(reverse: true);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshStatus());
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _run(
    _Job job,
    Future<void> Function(PhaseCallback onPhase) body, {
    bool refreshStatus = true,
  }) async {
    final current = lock;
    if (current == null || _busy) return;
    setState(() {
      _job = job;
      _phase = LinkPhase.connecting;
    });
    try {
      await body((p) {
        if (mounted) setState(() => _phase = p);
      });
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
      if (mounted) {
        setState(() {
          _job = _Job.idle;
          _phase = null;
        });
      }
      return;
    }
    // The action itself succeeded. A lock that just actuated often
    // sleeps and drops BLE, so the confirming status check can fail
    // even though the door moved — that must never be reported as
    // the action failing. Keep the actuated state and say so softly.
    try {
      if (refreshStatus) {
        final status = await app.locks.status(current);
        if (mounted) setState(() => _status = status);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          if (job == _Job.unlocking || job == _Job.locking) {
            _status = LockStatus(
              unlocked: job == _Job.unlocking,
              doorState: _status?.doorState,
              raw: _status?.raw ?? const {},
            );
          }
        });
        showToast(
          context,
          'Done. The lock is asleep, so status was not refreshed.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _job = _Job.idle;
          _phase = null;
        });
      }
    }
  }

  Future<void> _refreshStatus() async {
    final current = lock;
    if (current == null || _busy) return;
    setState(() {
      _job = _Job.checking;
      _phase = LinkPhase.connecting;
    });
    try {
      final status = await app.locks.status(
        current,
        onPhase: (p) {
          if (mounted) setState(() => _phase = p);
        },
      );
      if (mounted) setState(() => _status = status);
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    } finally {
      if (mounted) {
        setState(() {
          _job = _Job.idle;
          _phase = null;
        });
      }
    }
  }

  Future<void> _changePin() async {
    final current = lock;
    if (current == null) return;
    final pin = await promptText(
      context,
      title: 'Change Master PIN',
      hint: 'New PIN, 4–10 digits',
      obscure: true,
      keyboard: TextInputType.number,
      action: 'Change',
      validate: validatePin,
    );
    if (pin == null || !mounted) return;
    await _run(_Job.pin, (_) => app.locks.setMasterPin(current, pin));
    if (mounted && !_busy) {
      showToast(
        context,
        'PIN sent. Press any key on the lock keypad to confirm.',
        success: true,
      );
    }
  }

  Future<void> _showFirmwareVersion() async {
    final current = lock;
    if (current == null || _busy) return;
    setState(() {
      _job = _Job.firmware;
      _note = 'Reading firmware from the lock…';
    });
    try {
      final currentVersion = await app.locks.firmwareVersion(current);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Firmware'),
          content: Text(
            'Firmware version reported by the lock:\n\n'
            '${currentVersion.isEmpty ? 'Unknown' : currentVersion}\n\n'
            'This experimental app only reads the version. It does not '
            'download or install firmware.',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    } finally {
      if (mounted) {
        setState(() {
          _job = _Job.idle;
          _note = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app.repository,
      builder: (context, _) {
        final current = lock;
        if (current == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('Lock')),
            body: const Center(child: Text('This lock was removed.')),
          );
        }
        return Scaffold(
          appBar: AppBar(
            title: Text(current.displayName),
            actions: [
              IconButton(
                tooltip: 'Refresh status',
                onPressed: _busy ? null : _refreshStatus,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              Text(
                current.address ?? current.bleName ?? current.id,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              _hero(context, current),
              const SizedBox(height: 18),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(62),
                  textStyle: const TextStyle(
                    fontFamily: 'Lexend',
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                onPressed: _busy
                    ? null
                    : () {
                        HapticFeedback.selectionClick();
                        _run(
                          _Job.unlocking,
                          (p) => app.locks.unlock(current, onPhase: p),
                        );
                      },
                icon: _job == _Job.unlocking
                    ? const _Spinner()
                    : const Icon(Icons.lock_open),
                label: Text(_job == _Job.unlocking ? 'Unlocking…' : 'Unlock'),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy
                          ? null
                          : () => _run(
                              _Job.locking,
                              (p) => app.locks.lockDoor(current, onPhase: p),
                            ),
                      icon: const Icon(Icons.lock_outline),
                      label: const Text('Lock'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : _refreshStatus,
                      icon: const Icon(Icons.sensors),
                      label: const Text('Check status'),
                    ),
                  ),
                ],
              ),
              if (_busy && _phase != null) ...[
                const SizedBox(height: 14),
                const LinearProgressIndicator(),
                const SizedBox(height: 6),
                Text(
                  switch (_phase!) {
                    LinkPhase.connecting => 'Connecting…',
                    LinkPhase.authenticating => 'Authenticating as admin…',
                    LinkPhase.working => 'Talking to the lock…',
                  },
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 26),
              Text(
                'MANAGE',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  letterSpacing: 1.1,
                ),
              ),
              const SizedBox(height: 10),
              _menuCard(
                icon: Icons.pin_outlined,
                title: 'Master PIN',
                subtitle: 'Change the keypad code',
                onTap: _busy ? null : _changePin,
              ),
              _menuCard(
                icon: Icons.contactless_outlined,
                title: 'RFID cards',
                subtitle: '${current.cards.length} card(s) added by this phone',
                onTap: _busy
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              CardsPage(app: app, lockId: current.id),
                        ),
                      ),
              ),
              _menuCard(
                icon: Icons.history,
                title: 'Activity logs',
                subtitle: 'Access timeline decoded locally',
                onTap: _busy
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              LogsPage(app: app, lockId: current.id),
                        ),
                      ),
              ),
              _menuCard(
                icon: Icons.system_update_outlined,
                title: 'Firmware',
                subtitle: _note ?? 'Read the version stored on the lock',
                onTap: _busy ? null : _showFirmwareVersion,
              ),
              _menuCard(
                icon: Icons.settings_outlined,
                title: 'Lock settings',
                subtitle: 'Share securely, backup, forget, unpair',
                onTap: _busy
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              SettingsPage(app: app, lockId: current.id),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _hero(BuildContext context, LockRecord current) {
    final scheme = Theme.of(context).colorScheme;
    final unlocked = _status?.unlocked;
    final door = switch (_status?.doorOpen) {
      true => 'Door open',
      false => 'Door closed',
      null => 'Door sensor unknown',
    };
    final (icon, stateText, gradient) = switch (unlocked) {
      true => (
        Icons.lock_open,
        'Unlocked',
        const [Color(0xFF027A48), Color(0xFF12B76A)],
      ),
      false => (
        Icons.lock,
        'Locked',
        const [AppTheme.navy, AppTheme.royalBlue],
      ),
      null => (
        Icons.lock_outline,
        _busy ? 'Checking…' : 'Ready',
        const [AppTheme.navy, AppTheme.royalBlue],
      ),
    };
    final medallion = Container(
      padding: const EdgeInsets.all(7),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: _busy ? scheme.tertiary : scheme.outlineVariant,
          width: 2,
        ),
      ),
      child: Container(
        width: 116,
        height: 116,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: gradient,
          ),
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: gradient.last.withAlpha(70),
              blurRadius: 30,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: AnimatedSwitcher(
          duration: AppTheme.medium,
          transitionBuilder: (child, anim) => ScaleTransition(
            scale: anim,
            child: FadeTransition(opacity: anim, child: child),
          ),
          child: Icon(icon, key: ValueKey(icon), size: 54, color: Colors.white),
        ),
      ),
    );
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
        child: Column(
          children: [
            Hero(
              tag: 'lock-${current.id}',
              child: reduceMotion
                  ? medallion
                  : ScaleTransition(
                      scale: Tween(
                        begin: 1.0,
                        end: _busy ? 1.05 : 1.0,
                      ).animate(_pulse),
                      child: medallion,
                    ),
            ),
            const SizedBox(height: 12),
            AnimatedSwitcher(
              duration: AppTheme.fast,
              child: Text(
                stateText,
                key: ValueKey(stateText),
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _status == null ? 'Tap Check status' : '$door · Admin verified',
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _menuCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback? onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        child: ListTile(
          leading: Icon(icon),
          title: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(subtitle),
          trailing: const Icon(Icons.chevron_right),
          onTap: onTap,
        ),
      ),
    );
  }
}

class _Spinner extends StatelessWidget {
  const _Spinner();
  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 20,
    height: 20,
    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
  );
}
