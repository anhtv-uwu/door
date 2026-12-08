import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../data/lock_service.dart';
import '../platform/ble.dart';
import 'theme.dart';

/// Shows [error] as a bottom sheet with a plain-language title, a
/// recovery hint and haptic feedback. Returns after dismissal.
Future<void> showErrorSheet(BuildContext context, Object error) {
  HapticFeedback.heavyImpact();
  final (title, hint) = describeError(error);
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (context) => Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.error_outline,
                color: Theme.of(context).colorScheme.error,
                size: 28,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(hint, style: Theme.of(context).textTheme.bodyLarge),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Got it'),
          ),
        ],
      ),
    ),
  );
}

void showToast(BuildContext context, String message, {bool success = false}) {
  if (success) HapticFeedback.lightImpact();
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(message),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  );
}

Future<bool> confirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
  bool destructive = false,
}) async {
  final scheme = Theme.of(context).colorScheme;
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: destructive
              ? FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                )
              : null,
          onPressed: () => Navigator.pop(context, true),
          child: Text(action),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// Single-field prompt. Returns the trimmed value or null.
Future<String?> promptText(
  BuildContext context, {
  required String title,
  String? hint,
  String? helper,
  String initial = '',
  TextInputType keyboard = TextInputType.text,
  bool obscure = false,
  int maxLines = 1,
  String action = 'OK',
  String? Function(String value)? validate,
}) async {
  final controller = TextEditingController(text: initial);
  String? error;
  final value = await showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          obscureText: obscure,
          keyboardType: keyboard,
          maxLines: obscure ? 1 : maxLines,
          decoration: InputDecoration(
            hintText: hint,
            helperText: helper,
            errorText: error,
          ),
          onSubmitted: (_) {
            final v = controller.text.trim();
            final problem = validate?.call(v);
            if (problem != null) {
              setState(() => error = problem);
            } else {
              Navigator.pop(context, v);
            }
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final v = controller.text.trim();
              final problem = validate?.call(v);
              if (problem != null) {
                setState(() => error = problem);
              } else {
                Navigator.pop(context, v);
              }
            },
            child: Text(action),
          ),
        ],
      ),
    ),
  );
  controller.dispose();
  return value;
}

String? validatePin(String value) =>
    RegExp(r'^[0-9]{4,10}$').hasMatch(value) ? null : 'PIN must be 4–10 digits';

/// Pulsing radar shown while scanning: three expanding rings + sweep.
class Radar extends StatefulWidget {
  const Radar({super.key, required this.active, this.size = 150});
  final bool active;
  final double size;

  @override
  State<Radar> createState() => _RadarState();
}

class _RadarState extends State<Radar> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
      _controller.value = 0.3;
    } else if (widget.active && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(Radar old) {
    super.didUpdateWidget(old);
    if (widget.active && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.active) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.secondary;
    return Semantics(
      liveRegion: true,
      label: widget.active ? 'Scanning for locks' : 'Not scanning',
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) => CustomPaint(
            painter: _RadarPainter(t: _controller.value, color: color),
            child: Center(
              child: Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [AppTheme.navy, AppTheme.royalBlue],
                  ),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppTheme.emeraldBright.withAlpha(
                      widget.active ? 220 : 90,
                    ),
                    width: 2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: AppTheme.navy.withAlpha(60),
                      blurRadius: 28,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.bluetooth_searching,
                  color: Colors.white,
                  size: 34,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RadarPainter extends CustomPainter {
  _RadarPainter({required this.t, required this.color});
  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final maxR = size.width / 2;
    for (var i = 0; i < 3; i++) {
      final phase = (t + i / 3) % 1.0;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = color.withAlpha((160 * (1 - phase)).round());
      canvas.drawCircle(center, maxR * phase, paint);
    }
  }

  @override
  bool shouldRepaint(_RadarPainter old) => old.t != t;
}

/// Compact 4-bar signal meter for scan rows.
class SignalMeter extends StatelessWidget {
  const SignalMeter({super.key, required this.signal});
  final double signal;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final lit = (signal * 4).ceil().clamp(0, 4);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 0; i < 4; i++)
          AnimatedContainer(
            duration: AppTheme.fast,
            width: 4,
            height: 5.0 + i * 3,
            margin: const EdgeInsets.only(left: 2),
            decoration: BoxDecoration(
              color: i < lit ? scheme.primary : scheme.outlineVariant,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    );
  }
}

/// Bluetooth problem banner with the right recovery action per state.
class BluetoothBanner extends StatelessWidget {
  const BluetoothBanner({super.key, required this.state, required this.onFix});
  final BleState state;
  final VoidCallback onFix;

  @override
  Widget build(BuildContext context) {
    final (title, action) = switch (state) {
      BleState.off => ('Bluetooth is off', 'Turn on'),
      BleState.unauthorized => ('Bluetooth permission needed', 'Allow'),
      BleState.blocked => ('Permission blocked in Settings', 'Open Settings'),
      BleState.locationOff => (
        'Location is off (needed to scan)',
        'Open Settings',
      ),
      BleState.unsupported => ('This phone has no Bluetooth LE', ''),
      _ => ('', ''),
    };
    if (title.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.errorContainer,
      child: ListTile(
        leading: Icon(Icons.bluetooth_disabled, color: scheme.onErrorContainer),
        title: Text(title),
        trailing: action.isEmpty
            ? null
            : TextButton(onPressed: onFix, child: Text(action)),
      ),
    );
  }
}
