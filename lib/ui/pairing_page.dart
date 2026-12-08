import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/protocol/lock_client.dart';
import '../data/lock_repository.dart';
import '../platform/ble.dart';
import 'app_state.dart';
import 'lock_page.dart';
import 'manual_credentials_page.dart';
import 'theme.dart';
import 'widgets.dart';

/// Guided first-time pairing for a factory-reset lock, with a live
/// checklist driven by [PairStage].
class PairingPage extends StatefulWidget {
  const PairingPage({super.key, required this.app, required this.device});
  final AppState app;
  final DiscoveredLock device;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final _newPin = TextEditingController();
  final _label = TextEditingController();
  PairStage? _stage;
  bool _busy = false;

  AppState get app => widget.app;

  @override
  void dispose() {
    _newPin.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    final pin = _newPin.text.trim();
    final problem = validatePin(pin);
    if (problem != null) {
      showToast(context, problem);
      return;
    }
    setState(() {
      _busy = true;
      _stage = PairStage.connecting;
    });
    LockRecord? saved;
    try {
      await app.locks.pair(
        device: widget.device,
        newPin: pin,
        onKeys: (keys) async {
          saved = LockRecord(
            id: LockRecord.idFor(
              address: widget.device.address,
              bleName: widget.device.name,
              deviceId: widget.device.id,
            ),
            deviceId: widget.device.id,
            address: widget.device.address,
            bleName: widget.device.name,
            label: _label.text.trim(),
            keys: keys,
            addedAt: DateTime.now(),
          );
          await app.repository.upsert(saved!);
        },
        onStage: (stage) {
          if (mounted) setState(() => _stage = stage);
        },
      );
      HapticFeedback.mediumImpact();
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          var keypadConfirmed = false;
          return StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              icon: const Icon(
                Icons.check_circle,
                color: AppTheme.success,
                size: 40,
              ),
              title: const Text('Paired'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Admin key saved in this phone\'s encrypted vault.\n\n'
                    'Before opening the lock screen, press any key on '
                    'the physical keypad to confirm the new Master PIN '
                    'and let the lock finish its post-pairing state. '
                    'Then tick the box below.\n\n'
                    'Deleting this app deletes the only copy of the '
                    'key — export a secure backup from lock settings.',
                  ),
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: keypadConfirmed,
                    onChanged: (value) =>
                        setDialogState(() => keypadConfirmed = value ?? false),
                    title: const Text('I pressed a key on the lock'),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Done'),
                ),
                FilledButton(
                  onPressed: keypadConfirmed
                      ? () => Navigator.pop(dialogContext, true)
                      : null,
                  child: const Text('Open lock'),
                ),
              ],
            ),
          );
        },
      );
      if (!mounted) return;
      if (go == true && saved != null) {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => LockPage(app: app, lockId: saved!.id),
          ),
        );
      } else {
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showErrorSheet(context, e);
      }
    }
  }

  Future<void> _enterManually() async {
    if (_busy) return;
    final saved = await Navigator.push<LockRecord>(
      context,
      MaterialPageRoute(
        builder: (_) => ManualCredentialsPage(
          app: app,
          device: widget.device,
          initialLabel: _label.text.trim(),
        ),
      ),
    );
    if (saved == null || !mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => LockPage(app: app, lockId: saved.id),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Pair lock')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          FadeSlideIn(
            child: Card(
              child: ListTile(
                leading: const CircleAvatar(
                  child: Icon(Icons.lock_clock_outlined),
                ),
                title: Text(
                  widget.device.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(widget.device.address ?? widget.device.id),
                trailing: SignalMeter(signal: widget.device.signal),
              ),
            ),
          ),
          const SizedBox(height: 14),
          FadeSlideIn(
            index: 1,
            child: Card(
              color: const Color(0xFFFFF7E6),
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Before you pair',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: const Color(0xFF7A4D00),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '1. Factory-reset the lock: unlock it, remove the '
                      'battery cover, hold R + unlock until you hear '
                      'three descending beeps.\n'
                      '2. Do not open another lock-management app after '
                      'the reset.\n'
                      '3. Pair here right away, phone close to the lock.',
                      style: TextStyle(color: Color(0xFF7A4D00), height: 1.5),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          FadeSlideIn(
            index: 2,
            child: TextField(
              controller: _label,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Lock name (optional)',
                hintText: 'Front door',
                prefixIcon: Icon(Icons.home_outlined),
              ),
            ),
          ),
          const SizedBox(height: 12),
          FadeSlideIn(
            index: 3,
            child: TextField(
              controller: _newPin,
              enabled: !_busy,
              obscureText: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: 'New Master PIN (4–10 digits)',
                helperText: 'Replaces the factory PIN 1234567890.',
                prefixIcon: Icon(Icons.pin_outlined),
              ),
            ),
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _busy ? null : _pair,
            icon: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.link),
            label: Text(_busy ? 'Pairing…' : 'Pair and set PIN'),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _busy ? null : _enterManually,
            icon: const Icon(Icons.key_outlined),
            label: const Text('Use existing admin key'),
          ),
          if (_busy || _stage != null) ...[
            const SizedBox(height: 24),
            for (final stage in PairStage.values)
              _StageRow(stage: stage, current: _stage, color: scheme.primary),
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
        ],
      ),
    );
  }
}

class _StageRow extends StatelessWidget {
  const _StageRow({
    required this.stage,
    required this.current,
    required this.color,
  });
  final PairStage stage;
  final PairStage? current;
  final Color color;

  static const _labels = {
    PairStage.connecting: 'Connecting to the lock',
    PairStage.exchangingKeys: 'Exchanging keys securely (ECDH)',
    PairStage.confirming: 'Confirming with the lock',
    PairStage.saving: 'Saving key to the encrypted vault',
    PairStage.done: 'Done',
  };

  @override
  Widget build(BuildContext context) {
    final active = current != null && stage.index <= current!.index;
    final isCurrent = stage == current;
    return AnimatedOpacity(
      duration: AppTheme.fast,
      opacity: active ? 1 : 0.35,
      child: ListTile(
        dense: true,
        leading: isCurrent && stage != PairStage.done
            ? SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2, color: color),
              )
            : Icon(
                active ? Icons.check_circle : Icons.circle_outlined,
                color: active ? AppTheme.success : null,
                size: 22,
              ),
        title: Text(_labels[stage]!),
      ),
    );
  }
}
