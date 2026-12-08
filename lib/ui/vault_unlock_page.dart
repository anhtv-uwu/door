import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../platform/vault.dart';
import 'theme.dart';

/// First screen of the web build: create or open the encrypted
/// browser vault with a passkey or a passphrase. Mobile builds
/// never show this — their OS keystore needs no unlock step.
class VaultUnlockPage extends StatefulWidget {
  const VaultUnlockPage({
    super.key,
    required this.vault,
    required this.onUnlocked,
  });

  final UnlockableVaultStore vault;
  final Future<void> Function() onUnlocked;

  @override
  State<VaultUnlockPage> createState() => _VaultUnlockPageState();
}

class _VaultUnlockPageState extends State<VaultUnlockPage> {
  final _passphrase = TextEditingController();
  final _confirm = TextEditingController();
  VaultSetup? _setup;
  bool _passkeyAvailable = false;
  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _passphrase.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final setup = await widget.vault.setup();
    final passkey = await widget.vault.passkeyAvailable();
    if (mounted) {
      setState(() {
        _setup = setup;
        _passkeyAvailable = passkey;
      });
    }
  }

  Future<void> _run(Future<bool> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      if (!await action()) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = 'Could not open the vault. Check and try again.';
          });
        }
        return;
      }
      HapticFeedback.mediumImpact();
      await widget.onUnlocked();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _createWithPassphrase() async {
    final value = _passphrase.text;
    if (value.length < 8) {
      setState(() => _error = 'Use at least 8 characters.');
      return;
    }
    if (value != _confirm.text) {
      setState(() => _error = 'The two passphrases do not match.');
      return;
    }
    await _run(() async {
      await widget.vault.initializeWithPassphrase(value);
      return true;
    });
  }

  Future<void> _resetVault() async {
    if (_busy || _setup == VaultSetup.uninitialized) return;
    final confirmController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final ready =
                confirmController.text.trim().toUpperCase() == 'RESET';
            final scheme = Theme.of(context).colorScheme;
            return AlertDialog(
              icon: Icon(Icons.warning_amber_outlined, color: scheme.error),
              title: const Text('Erase this web vault?'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Every lock key saved in this browser will be '
                    'permanently deleted. The physical locks are not '
                    'changed, but this browser will no longer be able '
                    'to open them unless you pair again or import a '
                    'backup. This cannot be undone.',
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: confirmController,
                    autocorrect: false,
                    textCapitalization: TextCapitalization.characters,
                    decoration: const InputDecoration(
                      labelText: 'Type RESET to confirm',
                      prefixIcon: Icon(Icons.delete_forever_outlined),
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  onPressed: ready
                      ? () => Navigator.pop(dialogContext, true)
                      : null,
                  child: const Text('Erase everything'),
                ),
              ],
            );
          },
        );
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      confirmController.dispose();
    });
    if (confirmed != true || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await widget.vault.reset();
      _passphrase.clear();
      _confirm.clear();
      final passkey = await widget.vault.passkeyAvailable();
      if (!mounted) return;
      setState(() {
        _setup = VaultSetup.uninitialized;
        _passkeyAvailable = passkey;
        _busy = false;
        _notice = 'Vault erased. Create a new vault to continue.';
      });
      HapticFeedback.mediumImpact();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Could not erase the vault: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final setup = _setup;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 40),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [AppTheme.navy, AppTheme.royalBlue],
                        ),
                        borderRadius: BorderRadius.circular(22),
                      ),
                      child: const Icon(
                        Icons.lock_outline,
                        color: Colors.white,
                        size: 34,
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'OurLock',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    setup == VaultSetup.uninitialized
                        ? 'Create the encrypted vault for this browser. '
                              'Lock keys are sealed on this device only.'
                        : 'Unlock the vault to use your locks in this '
                              'browser.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (setup == null)
                    const Center(child: CircularProgressIndicator())
                  else if (setup == VaultSetup.passkey)
                    FilledButton.icon(
                      onPressed: _busy
                          ? null
                          : () => _run(widget.vault.unlockWithPasskey),
                      icon: const Icon(Icons.fingerprint),
                      label: Text(_busy ? 'Opening…' : 'Unlock with passkey'),
                    )
                  else ...[
                    if (setup == VaultSetup.uninitialized &&
                        _passkeyAvailable) ...[
                      FilledButton.icon(
                        onPressed: _busy
                            ? null
                            : () => _run(widget.vault.initializeWithPasskey),
                        icon: const Icon(Icons.fingerprint),
                        label: Text(
                          _busy ? 'Creating…' : 'Create with passkey',
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Row(
                        children: [
                          Expanded(child: Divider()),
                          Padding(
                            padding: EdgeInsets.symmetric(horizontal: 12),
                            child: Text('or use a passphrase'),
                          ),
                          Expanded(child: Divider()),
                        ],
                      ),
                      const SizedBox(height: 16),
                    ],
                    TextField(
                      controller: _passphrase,
                      obscureText: true,
                      enabled: !_busy,
                      decoration: InputDecoration(
                        labelText: setup == VaultSetup.uninitialized
                            ? 'New vault passphrase (8+ characters)'
                            : 'Vault passphrase',
                        prefixIcon: const Icon(Icons.key_outlined),
                      ),
                      onSubmitted: (_) => setup == VaultSetup.uninitialized
                          ? _createWithPassphrase()
                          : _run(
                              () => widget.vault.unlockWithPassphrase(
                                _passphrase.text,
                              ),
                            ),
                    ),
                    if (setup == VaultSetup.uninitialized) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _confirm,
                        obscureText: true,
                        enabled: !_busy,
                        decoration: const InputDecoration(
                          labelText: 'Repeat passphrase',
                          prefixIcon: Icon(Icons.key_outlined),
                        ),
                        onSubmitted: (_) => _createWithPassphrase(),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _busy
                          ? null
                          : () => setup == VaultSetup.uninitialized
                                ? _createWithPassphrase()
                                : _run(
                                    () => widget.vault.unlockWithPassphrase(
                                      _passphrase.text,
                                    ),
                                  ),
                      child: Text(
                        _busy
                            ? 'Opening…'
                            : setup == VaultSetup.uninitialized
                            ? 'Create vault'
                            : 'Unlock',
                      ),
                    ),
                  ],
                  if (setup != null && setup != VaultSetup.uninitialized) ...[
                    const SizedBox(height: 12),
                    TextButton.icon(
                      onPressed: _busy ? null : _resetVault,
                      icon: const Icon(Icons.delete_forever_outlined),
                      label: Text(
                        setup == VaultSetup.passkey
                            ? 'Can\'t use your passkey? Reset vault'
                            : 'Forgot passphrase? Reset vault',
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  if (_notice != null) ...[
                    const SizedBox(height: 14),
                    Text(
                      _notice!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: AppTheme.success,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 22),
                  Card(
                    color: Theme.of(context).colorScheme.tertiaryContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        'Browser storage can be cleared by the browser or '
                        'the system. Keep an OURLOCK2 secure transfer as '
                        'a backup of every lock, stored somewhere safe.',
                        style: TextStyle(
                          color: Theme.of(
                            context,
                          ).colorScheme.onTertiaryContainer,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
