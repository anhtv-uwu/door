import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/hex.dart';
import '../core/protocol/lock_client.dart';
import '../data/lock_repository.dart';
import '../platform/system.dart';
import 'app_state.dart';
import 'theme.dart';
import 'widgets.dart';

/// RFID card management. The lock has no "list cards" command, so the
/// list shown here is what this phone added (kept in the vault record).
class CardsPage extends StatefulWidget {
  const CardsPage({super.key, required this.app, required this.lockId});
  final AppState app;
  final String lockId;

  @override
  State<CardsPage> createState() => _CardsPageState();
}

class _CardsPageState extends State<CardsPage> {
  StreamSubscription<CardEvent>? _modeSub;
  Timer? _ticker;
  String? _status;
  int _secondsLeft = 0;
  bool get _inMode => _modeSub != null;

  AppState get app => widget.app;
  LockRecord? get lock => app.repository.byId(widget.lockId);

  @override
  void dispose() {
    _ticker?.cancel();
    _modeSub?.cancel();
    super.dispose();
  }

  void _startMode({required bool add}) {
    final current = lock;
    if (current == null || _inMode) return;
    setState(() => _status = 'Connecting to the lock…');
    final stream = add
        ? app.locks.addCardsByTap(current)
        : app.locks.removeCardsByTap(current);
    _modeSub = stream.listen(
      (event) async {
        switch (event) {
          case CardModeReady(:final window):
            _secondsLeft = window.inSeconds;
            _ticker?.cancel();
            _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
              if (mounted) {
                setState(() => _secondsLeft = (_secondsLeft - 1).clamp(0, 999));
              }
            });
            if (mounted) {
              setState(
                () => _status = add
                    ? 'Tap each card on the lock reader to add it.'
                    : 'Tap each card on the lock reader to remove it.',
              );
            }
          case CardDetected(:final uidHex):
            HapticFeedback.mediumImpact();
            final latest = lock;
            if (latest != null) {
              final cards = List<String>.from(latest.cards);
              if (event.added) {
                if (!cards.contains(uidHex)) cards.add(uidHex);
              } else {
                cards.remove(uidHex);
              }
              await app.repository.upsert(latest.copyWith(cards: cards));
            }
            if (mounted) {
              setState(
                () => _status = event.added
                    ? 'Added card $uidHex'
                    : 'Removed card $uidHex',
              );
            }
        }
      },
      onError: (Object e) async {
        _endMode();
        if (mounted) await showErrorSheet(context, e);
      },
      onDone: () {
        if (mounted) {
          setState(() => _status = 'Card window finished.');
        }
        _endMode();
      },
    );
  }

  void _endMode() {
    _ticker?.cancel();
    _modeSub?.cancel();
    _modeSub = null;
    if (mounted) setState(() => _secondsLeft = 0);
  }

  Future<void> _addByUid() async {
    final current = lock;
    if (current == null) return;
    var uidText = await _readUidWithPhone();
    if (!mounted) return;
    uidText ??= await promptText(
      context,
      title: 'Add card by UID',
      hint: 'e.g. 04a1b2c3',
      helper: '4–10 bytes in hex. Separators are ignored.',
      action: 'Add',
      validate: (v) =>
          parseCardUid(v) == null ? 'Enter a valid 4–10 byte hex UID' : null,
    );
    if (uidText == null || !mounted) return;
    final uid = parseCardUid(uidText);
    if (uid == null) return;
    setState(() => _status = 'Adding UID over Bluetooth…');
    try {
      await app.locks.addCardByUid(current, uid);
      final hex = hexEncode(uid);
      final latest = lock;
      if (latest != null && !latest.cards.contains(hex)) {
        await app.repository.upsert(
          latest.copyWith(cards: [...latest.cards, hex]),
        );
      }
      if (mounted) {
        setState(() => _status = 'Added card $hex');
        showToast(context, 'Card added', success: true);
      }
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    }
  }

  Future<String?> _readUidWithPhone() async {
    final state = await app.system.nfcState();
    if (state != NfcState.on || !mounted) return null;
    final usePhone = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Read card with this phone?'),
        content: const Text(
          'Hold the card against the phone to read its UID, then it '
          'will be added to the lock over Bluetooth.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Type UID instead'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Scan card'),
          ),
        ],
      ),
    );
    if (usePhone != true) return null;
    return app.system.nfcReadUid();
  }

  Future<void> _removeByUid(String uidHex) async {
    final current = lock;
    if (current == null) return;
    final ok = await confirmDialog(
      context,
      title: 'Remove this card?',
      message: 'Card $uidHex will no longer open the lock.',
      action: 'Remove',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      final uid = parseCardUid(uidHex);
      if (uid == null) throw const FormatException('stored UID is invalid');
      await app.locks.removeCardByUid(current, uid);
      final latest = lock;
      if (latest != null) {
        await app.repository.upsert(
          latest.copyWith(
            cards: latest.cards.where((c) => c != uidHex).toList(),
          ),
        );
      }
      if (mounted) showToast(context, 'Card removed', success: true);
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app.repository,
      builder: (context, _) {
        final current = lock;
        return Scaffold(
          appBar: AppBar(title: const Text('RFID cards')),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              Text(
                'Cards live permanently on the lock. This phone keeps '
                'its own list of the cards it added.',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (current == null || current.cards.isEmpty)
                const Card(
                  child: Padding(
                    padding: EdgeInsets.all(20),
                    child: Text('No cards added by this phone yet.'),
                  ),
                ),
              if (current != null)
                for (final (i, uid) in current.cards.indexed)
                  FadeSlideIn(
                    index: i,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Card(
                        child: ListTile(
                          leading: const Icon(Icons.contactless),
                          title: Text(
                            uid.toUpperCase(),
                            style: const TextStyle(fontFamily: 'monospace'),
                          ),
                          trailing: IconButton(
                            tooltip: 'Remove from lock',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: _inMode ? null : () => _removeByUid(uid),
                          ),
                        ),
                      ),
                    ),
                  ),
              const SizedBox(height: 12),
              if (_status != null) ...[
                AnimatedSwitcher(
                  duration: AppTheme.fast,
                  child: Text(
                    _inMode && _secondsLeft > 0
                        ? '$_status (${_secondsLeft}s left)'
                        : _status!,
                    key: ValueKey('$_status$_secondsLeft'),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_inMode) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _endMode,
                  icon: const Icon(Icons.stop),
                  label: const Text('Stop'),
                ),
              ] else ...[
                FilledButton.icon(
                  onPressed: () => _startMode(add: true),
                  icon: const Icon(Icons.add),
                  label: const Text('Add by tapping the lock (45s)'),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: _addByUid,
                  icon: const Icon(Icons.nfc),
                  label: const Text('Add by UID (phone NFC or typing)'),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () => _startMode(add: false),
                  icon: const Icon(Icons.remove_circle_outline),
                  label: const Text('Remove by tapping the lock (45s)'),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
