import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/secure_share.dart';
import '../core/share_token.dart';
import '../data/lock_repository.dart';
import '../platform/system.dart';
import 'app_state.dart';
import 'lock_page.dart';
import 'theme.dart';
import 'widgets.dart';

/// Whether an imported record still has to be discovered/selected
/// once before it can be opened. Web Bluetooth device objects do not
/// survive a page reload; iOS cannot connect by MAC address.
bool importNeedsDiscoveryBeforeOpen({
  required LockRecord record,
  required bool isWeb,
  required TargetPlatform platform,
  required bool hasDiscoveredDevice,
}) {
  if (isWeb) return !hasDiscoveredDevice;
  if (platform != TargetPlatform.iOS) return false;
  final id = record.deviceId;
  return id == null ||
      id.isEmpty ||
      RegExp(r'^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$').hasMatch(id);
}

/// Secure machine-to-machine transfer.
///
/// Send: encrypts the keys into a short-lived `OURLOCK2:` token
/// (scrypt + AES-256-GCM) protected by a one-time transfer code shown
/// only on this phone. The token alone is useless without the code,
/// so the two can travel on different channels, and the receiver
/// compares the key fingerprint with the sender.
///
/// Receive: accepts `OURLOCK2:` (code required) and, with a loud warning,
/// older plaintext version-1/JSON tokens for migration.
class SharePage extends StatefulWidget {
  const SharePage.send({super.key, required this.app, required this.lock})
    : receiveOnly = false;

  const SharePage.receive({super.key, required this.app})
    : lock = null,
      receiveOnly = true;

  final AppState app;
  final LockRecord? lock;
  final bool receiveOnly;

  @override
  State<SharePage> createState() => _SharePageState();
}

class _SharePageState extends State<SharePage> {
  String? _token;
  String? _code;
  DateTime? _expiresAt;
  final _importText = TextEditingController();
  bool _busy = false;

  AppState get app => widget.app;

  @override
  void dispose() {
    _importText.dispose();
    super.dispose();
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

  Future<void> _createTransfer() async {
    final lock = widget.lock;
    if (lock == null || _busy) return;
    if (!await _gate('Confirm to export this lock\'s admin key')) return;
    setState(() => _busy = true);
    try {
      // scrypt is deliberately slow; keep it off the tap handler's frame.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final code = SecureShare.generatePassphrase();
      final token = SecureShare.encode(
        lock.toShared(),
        passphrase: code,
        ttl: const Duration(minutes: 15),
      );
      if (!mounted) return;
      setState(() {
        _code = code;
        _token = token;
        _expiresAt = DateTime.now().add(const Duration(minutes: 15));
        _busy = false;
      });
      HapticFeedback.mediumImpact();
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showErrorSheet(context, e);
      }
    }
  }

  Future<void> _import() async {
    final text = _importText.text.trim();
    if (text.isEmpty || _busy) return;
    try {
      final SharedLock shared;
      if (SecureShare.isSecureToken(text)) {
        final code = await promptText(
          context,
          title: 'Transfer code',
          hint: 'XXXX-XXXX-XXXX-XXXX',
          helper: 'Shown on the sending phone. Never sent with the token.',
          action: 'Decrypt',
          validate: (v) => v.trim().length < SecureShare.minPassphraseLength
              ? 'Enter the full transfer code'
              : null,
        );
        if (code == null || !mounted) return;
        setState(() => _busy = true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        shared = SecureShare.decode(
          text,
          passphrase: code.trim().toUpperCase(),
        );
      } else {
        final ok = await confirmDialog(
          context,
          title: 'Legacy unprotected token',
          message:
              'This OURLOCK1/JSON token carries the admin key in '
              'plaintext — anyone who saw it controls the lock. '
              'Import only if you trust how it reached you, and '
              're-export with OURLOCK2 afterwards.',
          action: 'Import anyway',
          destructive: true,
        );
        if (!ok || !mounted) return;
        shared = ShareToken.decode(text);
      }
      if (!mounted) return;
      final conflict = app.repository.conflictingImport(shared);
      if (conflict != null) {
        final overwrite = await confirmDialog(
          context,
          title: 'Replace saved credentials?',
          message:
              'This token matches “${conflict.displayName}” but contains '
              'different credentials.\n\n'
              'Saved fingerprint: ${SecureShare.fingerprint(conflict.toShared())}\n'
              'Token fingerprint: ${SecureShare.fingerprint(shared)}\n\n'
              'Replacing the saved admin key/password could make this '
              'device unable to open the lock.',
          action: 'Replace credentials',
          destructive: true,
        );
        if (!overwrite || !mounted) {
          setState(() => _busy = false);
          return;
        }
        if (!await _gate('Confirm to replace saved lock credentials')) {
          if (mounted) setState(() => _busy = false);
          return;
        }
        if (!mounted) return;
      }
      final record = await app.repository.importShared(shared);
      if (!mounted) return;
      setState(() => _busy = false);
      HapticFeedback.mediumImpact();
      final needsLink = importNeedsDiscoveryBeforeOpen(
        record: record,
        isWeb: kIsWeb,
        platform: defaultTargetPlatform,
        hasDiscoveredDevice: app.deviceFor(record) != null,
      );
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.verified, color: AppTheme.success, size: 40),
          title: const Text('Lock imported'),
          content: Text(
            'Compare this fingerprint with the sending phone before '
            'using the lock:\n\n${SecureShare.fingerprint(shared)}\n\n'
            'Keys are now sealed in this phone\'s encrypted vault.'
            '${needsLink ? '\n\nNext, go back, tap Scan, and choose this lock once so this browser/phone can connect to it in this session.' : ''}',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(needsLink ? 'Find and link lock' : 'They match'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (needsLink) {
        Navigator.popUntil(context, (route) => route.isFirst);
        return;
      }
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => LockPage(app: app, lockId: record.id),
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showErrorSheet(context, e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lock = widget.lock;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.receiveOnly ? 'Receive a lock' : 'Share lock securely',
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          if (!widget.receiveOnly && lock != null) ...[
            _sendSection(context, lock),
            const SizedBox(height: 28),
            const Divider(),
            const SizedBox(height: 20),
          ],
          _receiveSection(context),
        ],
      ),
    );
  }

  Widget _sendSection(BuildContext context, LockRecord lock) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Encrypted transfer (OURLOCK2)',
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        const Text(
          'The admin key is encrypted with scrypt + AES-256-GCM. Send '
          'the token any way you like, but give the transfer code '
          'separately (in person or by voice). The token expires in '
          '15 minutes.',
        ),
        const SizedBox(height: 12),
        Card(
          child: ListTile(
            leading: const Icon(Icons.fingerprint),
            title: const Text('Key fingerprint'),
            subtitle: Text(
              SecureShare.fingerprint(lock.toShared()),
              style: const TextStyle(fontFamily: 'monospace'),
            ),
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: _busy ? null : _createTransfer,
          icon: const Icon(Icons.lock),
          label: Text(_busy ? 'Encrypting…' : 'Create encrypted transfer'),
        ),
        if (_token != null && _code != null) ...[
          const SizedBox(height: 18),
          FadeSlideIn(
            child: Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '1 · Transfer code — show only to the receiver',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    SelectableText(
                      _code!,
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1.5,
                          ),
                    ),
                    Text(
                      'Expires ${_expiresAt!.hour.toString().padLeft(2, '0')}:'
                      '${_expiresAt!.minute.toString().padLeft(2, '0')}',
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      '2 · Encrypted token — safe to message',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    SelectableText(
                      _token!,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      children: [
                        FilledButton.icon(
                          onPressed: () async {
                            final ok = await app.system.share(
                              _token!,
                              subject: 'OurLock lock transfer (encrypted)',
                            );
                            if (!ok && context.mounted) {
                              await Clipboard.setData(
                                ClipboardData(text: _token!),
                              );
                              if (context.mounted) {
                                showToast(
                                  context,
                                  'Token copied',
                                  success: true,
                                );
                              }
                            }
                          },
                          icon: const Icon(Icons.share),
                          label: const Text('Send token'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: _token!),
                            );
                            if (context.mounted) {
                              showToast(context, 'Token copied', success: true);
                            }
                          },
                          icon: const Icon(Icons.copy),
                          label: const Text('Copy'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Never send the code and the token in the same message.',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _receiveSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Receive a lock',
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        const Text(
          'Paste an OURLOCK2 encrypted token, then enter the transfer code '
          'from the sending phone.',
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _importText,
          minLines: 4,
          maxLines: 8,
          decoration: const InputDecoration(
            hintText:
                'OURLOCK2:…  (older version-1 tokens and JSON also accepted)',
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) _importText.text = data!.text!;
                },
                icon: const Icon(Icons.paste),
                label: const Text('Paste'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                onPressed: _busy ? null : _import,
                icon: const Icon(Icons.key),
                label: Text(_busy ? 'Decrypting…' : 'Import'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
