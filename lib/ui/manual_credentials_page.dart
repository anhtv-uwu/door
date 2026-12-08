import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/hex.dart';
import '../data/lock_repository.dart';
import '../platform/ble.dart';
import 'app_state.dart';
import 'widgets.dart';

/// Enter an existing admin key + password by hand (hex, as shown by
/// "View raw admin key" on another phone). Used for a lock the user
/// just selected, or to replace the keys of [existingLock]. Pops
/// with the saved [LockRecord], or null when cancelled.
class ManualCredentialsPage extends StatefulWidget {
  const ManualCredentialsPage({
    super.key,
    required this.app,
    this.device,
    this.existingLock,
    this.initialLabel = '',
  });

  final AppState app;
  final DiscoveredLock? device;
  final LockRecord? existingLock;
  final String initialLabel;

  @override
  State<ManualCredentialsPage> createState() => _ManualCredentialsPageState();
}

class _ManualCredentialsPageState extends State<ManualCredentialsPage> {
  late final _label = TextEditingController(
    text: widget.existingLock?.label ?? widget.initialLabel,
  );
  late final _adminKey = TextEditingController(
    text: widget.existingLock == null
        ? ''
        : hexEncode(widget.existingLock!.keys.adminKey),
  );
  late final _password = TextEditingController(
    text: widget.existingLock == null
        ? ''
        : hexEncode(widget.existingLock!.keys.password),
  );
  bool _showSecrets = false;
  bool _busy = false;
  String? _adminKeyError;
  String? _passwordError;

  AppState get app => widget.app;

  @override
  void dispose() {
    _label.dispose();
    _adminKey.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    // Validate each field separately so the user sees which one is
    // wrong; parseManualCredentials then does the final check.
    String? adminKeyError;
    try {
      if (hexDecodeLenient(_adminKey.text).length != 16) {
        adminKeyError = 'Must be 32 hex characters (16 bytes).';
      }
    } on FormatException {
      adminKeyError = 'Must be valid hex.';
    }
    String? passwordError;
    try {
      if (hexDecodeLenient(_password.text).isEmpty) {
        passwordError = 'Password must not be empty.';
      }
    } on FormatException {
      passwordError = 'Must be valid hex.';
    }
    setState(() {
      _adminKeyError = adminKeyError;
      _passwordError = passwordError;
    });
    if (adminKeyError != null || passwordError != null) return;

    setState(() => _busy = true);
    try {
      final keys = parseManualCredentials(
        adminKeyHex: _adminKey.text,
        passwordHex: _password.text,
      );
      final saved = await app.repository.saveManualCredentials(
        keys: keys,
        lockId: widget.existingLock?.id,
        deviceId: widget.device?.id,
        address: widget.device?.address,
        bleName: widget.device?.name,
        label: _label.text.trim(),
      );
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      Navigator.pop(context, saved);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showErrorSheet(context, e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.existingLock != null;
    final lockName =
        widget.existingLock?.displayName ?? widget.device?.name ?? 'Lock';
    return Scaffold(
      appBar: AppBar(
        title: Text(editing ? 'Edit admin credentials' : 'Enter admin key'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          Card(
            child: ListTile(
              leading: const CircleAvatar(child: Icon(Icons.key_outlined)),
              title: Text(
                lockName,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                widget.device?.address ??
                    widget.existingLock?.address ??
                    widget.device?.id ??
                    widget.existingLock?.bleName ??
                    '',
              ),
            ),
          ),
          const SizedBox(height: 14),
          Card(
            color: Theme.of(context).colorScheme.tertiaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'Use this only with credentials from a lock you own — '
                'for example copied from “View raw admin key” on '
                'another phone. Values are hex; spaces, colons and '
                'dashes are ignored.',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onTertiaryContainer,
                  height: 1.5,
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _label,
            enabled: !_busy,
            decoration: const InputDecoration(
              labelText: 'Lock name (optional)',
              hintText: 'Front door',
              prefixIcon: Icon(Icons.home_outlined),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _adminKey,
            enabled: !_busy,
            obscureText: !_showSecrets,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontFamily: 'monospace'),
            decoration: InputDecoration(
              labelText: 'Admin key (32 hex characters)',
              hintText: '00112233…',
              errorText: _adminKeyError,
              prefixIcon: const Icon(Icons.vpn_key_outlined),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _password,
            enabled: !_busy,
            obscureText: !_showSecrets,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontFamily: 'monospace'),
            decoration: InputDecoration(
              labelText: 'Password (hex)',
              errorText: _passwordError,
              prefixIcon: const Icon(Icons.password_outlined),
              suffixIcon: IconButton(
                tooltip: _showSecrets ? 'Hide values' : 'Show values',
                icon: Icon(
                  _showSecrets
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                ),
                onPressed: _busy
                    ? null
                    : () => setState(() => _showSecrets = !_showSecrets),
              ),
            ),
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _busy ? null : _save,
            icon: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.save_outlined),
            label: Text(
              _busy
                  ? 'Saving…'
                  : editing
                  ? 'Save credentials'
                  : 'Save and open lock',
            ),
          ),
          const SizedBox(height: 10),
          const Text(
            'The values are checked against the lock the next time you '
            'connect. A wrong admin key or password will be rejected '
            'by the lock, not here.',
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
