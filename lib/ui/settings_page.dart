import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../core/hex.dart';
import '../core/secure_share.dart';
import '../data/lock_repository.dart';
import '../platform/system.dart';
import 'app_state.dart';
import 'manual_credentials_page.dart';
import 'share_page.dart';
import 'widgets.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.app, required this.lockId});
  final AppState app;
  final String lockId;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  AppInfo? _info;
  bool _busy = false;

  AppState get app => widget.app;
  LockRecord? get lock => app.repository.byId(widget.lockId);

  @override
  void initState() {
    super.initState();
    app.system.appInfo().then((info) {
      if (mounted) setState(() => _info = info);
    });
  }

  Future<bool> _gate(String reason) async {
    final result = await app.system.authenticate(
      title: 'OurLock',
      reason: reason,
    );
    if (sensitiveActionAllowed(result, isWeb: kIsWeb)) return true;
    if (mounted) {
      showToast(
        context,
        result == AuthResult.unavailable
            ? 'Set a screen lock on this phone first'
            : 'Authentication required',
      );
    }
    return false;
  }

  Future<void> _rename() async {
    final current = lock;
    if (current == null) return;
    final name = await promptText(
      context,
      title: 'Lock name',
      initial: current.label,
      hint: 'Front door',
      action: 'Save',
    );
    if (name == null) return;
    await app.repository.upsert(current.copyWith(label: name));
  }

  Future<void> _showKeys() async {
    final current = lock;
    if (current == null) return;
    if (!await _gate('Confirm to reveal the raw admin key')) return;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Admin key (sensitive)'),
        content: SelectableText(
          'fingerprint:\n${SecureShare.fingerprint(current.toShared())}\n\n'
          'admin_key:\n${hexEncode(current.keys.adminKey)}\n\n'
          'password:\n${hexEncode(current.keys.password)}\n\n'
          'Anyone with these values controls the lock. Prefer the '
          'encrypted OURLOCK2 transfer over copying raw keys.',
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _editCredentials() async {
    final current = lock;
    if (current == null) return;
    if (!await _gate('Confirm to replace the saved admin credentials')) return;
    if (!mounted) return;
    final latest = lock ?? current;
    final saved = await Navigator.push<LockRecord>(
      context,
      MaterialPageRoute(
        builder: (_) => ManualCredentialsPage(app: app, existingLock: latest),
      ),
    );
    if (saved != null && mounted) {
      showToast(context, 'Admin credentials updated', success: true);
    }
  }

  Future<void> _forget() async {
    final current = lock;
    if (current == null) return;
    final ok = await confirmDialog(
      context,
      title: 'Forget this lock on this phone?',
      message:
          'Deletes the admin key and card list from this phone\'s '
          'vault only. The lock itself is unchanged. Use after a '
          'factory reset, before pairing again.',
      action: 'Forget',
      destructive: true,
    );
    if (!ok) return;
    if (!await _gate('Confirm to delete this lock\'s key')) return;
    await app.repository.remove(current.id);
    if (!mounted) return;
    Navigator.popUntil(context, (r) => r.isFirst);
    showToast(
      context,
      'Forgotten. Scan and pair again with factory PIN 1234567890.',
    );
  }

  Future<void> _unpair() async {
    final current = lock;
    if (current == null || _busy) return;
    final ok = await confirmDialog(
      context,
      title: 'Unpair the lock?',
      message:
          'All PINs, cards and fingerprints on the lock will be '
          'erased. The Master PIN is kept. This cannot be undone.',
      action: 'Unpair',
      destructive: true,
    );
    if (!ok) return;
    if (!await _gate('Confirm to unpair the lock')) return;
    setState(() => _busy = true);
    try {
      await app.locks.unpair(current);
      await app.repository.remove(current.id);
      if (!mounted) return;
      Navigator.popUntil(context, (r) => r.isFirst);
      showToast(context, 'Lock unpaired', success: true);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showErrorSheet(context, e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app.repository,
      builder: (context, _) {
        final current = lock;
        final scheme = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(title: const Text('Lock settings')),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              Card(
                child: ListTile(
                  leading: const CircleAvatar(child: Icon(Icons.lock_outline)),
                  title: Text(
                    current?.displayName ?? 'Lock removed',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(current?.address ?? current?.bleName ?? ''),
                  trailing: IconButton(
                    tooltip: 'Rename',
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: current == null ? null : _rename,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Card(
                color: scheme.primaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.shield_outlined),
                          const SizedBox(width: 10),
                          Text(
                            'Encrypted vault',
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Admin keys are sealed in this phone\'s hardware '
                        'vault (Android Keystore / iOS Keychain), '
                        'excluded from backups'
                        '${_info == null
                            ? ''
                            : _info!.hasInternet
                            ? '.'
                            : ', and this build has no Internet permission — keys cannot leave the phone except by an encrypted transfer you start.'}',
                      ),
                      if (_info?.version != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          'OurLock ${_info!.version} (${_info!.build}) · '
                          '${_info!.platform} ${_info!.osVersion ?? ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              _actionCard(
                icon: Icons.enhanced_encryption_outlined,
                title: 'Share lock securely',
                subtitle:
                    'Encrypted OURLOCK2 transfer with a one-time code '
                    'and 15-minute expiry',
                onTap: current == null
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              SharePage.send(app: app, lock: current),
                        ),
                      ),
              ),
              _actionCard(
                icon: Icons.key_outlined,
                title: 'View raw admin key',
                subtitle: 'Biometric required. For emergency backup only',
                onTap: current == null ? null : _showKeys,
              ),
              _actionCard(
                icon: Icons.edit_note_outlined,
                title: 'Edit admin credentials',
                subtitle: 'Enter an admin key + password manually',
                onTap: current == null ? null : _editCredentials,
              ),
              const SizedBox(height: 14),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Forget on this phone',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'Removes the key from this phone only. The lock '
                        'keeps working with its PIN, cards and other '
                        'phones.',
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: current == null || _busy ? null : _forget,
                        child: const Text('Forget local key'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Unpair lock',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.error,
                            ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'Erases pairing plus all PINs, cards and '
                        'fingerprints on the lock. Master PIN is kept.',
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.error,
                          foregroundColor: scheme.onError,
                        ),
                        onPressed: current == null || _busy ? null : _unpair,
                        child: Text(_busy ? 'Unpairing…' : 'Unpair'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Card(
                color: Color(0xFFFFF7E6),
                child: Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'Lost key or pairing fails? Factory-reset: unlock, '
                    'remove the battery cover, hold R + unlock until '
                    'three descending beeps. Then forget the lock here '
                    'and pair again — without opening another lock app.',
                    style: TextStyle(color: Color(0xFF7A4D00), height: 1.5),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _actionCard({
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
