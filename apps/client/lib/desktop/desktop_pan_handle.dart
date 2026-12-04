import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../storage/desktop_pan_handle_store.dart';
import '../ui/app_motion.dart';

/// Where the remote desktop's floating slide handle sits once it has been
/// moved: a fraction of the room it has (left to right, top to bottom), or
/// null for its default place. One per device, kept across restarts. Being a
/// fraction, it stays on screen after a rotation, a window resize or a
/// keyboard of another height.
class DesktopPanHandlePosition extends ChangeNotifier {
  DesktopPanHandlePosition({DesktopPanHandleStore Function()? storeFactory})
    : _storeFactory = storeFactory ?? createDesktopPanHandleStore;

  static DesktopPanHandlePosition? _instance;

  /// The device's position, shared by every remote desktop view.
  static DesktopPanHandlePosition get instance =>
      _instance ??= DesktopPanHandlePosition();

  @visibleForTesting
  static set debugInstance(DesktopPanHandlePosition? value) =>
      _instance = value;

  final DesktopPanHandleStore Function() _storeFactory;
  DesktopPanHandleStore? _store;
  Future<void>? _loading;
  Offset? _fraction;
  int _revision = 0;
  Future<void>? _writes;
  bool _disposed = false;

  Offset? get fraction => _fraction;

  /// Loads the stored place once; an unreadable one keeps the default.
  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final store = _store ??= _storeFactory();
    final revision = _revision;
    Offset? stored;
    try {
      stored = parse(await store.read());
    } on Object {
      stored = null;
    }
    // A move made while the read was in flight wins over the stored value.
    if (_disposed || revision != _revision || stored == null) return;
    _fraction = stored;
    notifyListeners();
  }

  /// The stored form, `x,y`, back to a fraction; null when malformed.
  static Offset? parse(String? value) {
    final parts = value?.split(',');
    if (parts == null || parts.length != 2) return null;
    final x = double.tryParse(parts[0]);
    final y = double.tryParse(parts[1]);
    if (x == null || y == null || !x.isFinite || !y.isFinite) return null;
    return Offset(x.clamp(0.0, 1.0), y.clamp(0.0, 1.0));
  }

  /// Applies [fraction] at once and stores it. Writes are serialized; a
  /// failed write keeps the place for this run.
  Future<void> set(Offset fraction) {
    final value = Offset(
      fraction.dx.clamp(0.0, 1.0),
      fraction.dy.clamp(0.0, 1.0),
    );
    final revision = ++_revision;
    if (value != _fraction) {
      _fraction = value;
      notifyListeners();
    }
    final store = _store ??= _storeFactory();
    final text =
        '${value.dx.toStringAsFixed(4)},${value.dy.toStringAsFixed(4)}';
    // Created per call so the chain runs in the caller's zone.
    final previous = _writes ?? Future<void>.value();
    return _writes = previous.then((_) async {
      if (_disposed || revision != _revision) return;
      try {
        await store.write(text);
      } on Object {
        // Kept for this run only.
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Places the remote desktop's floating slide handle inside [room] (the
/// top-left corners it may take, in the coordinates of this widget, which
/// fills the view) at its saved place, or at [fallback] until it has been
/// moved on this device.
///
/// A long press picks the handle up: it shrinks ([MotionPickUp]), follows
/// the finger and stays where it is let go. A plain drag still reaches the
/// handle's own gestures (sliding the remote screen).
class DesktopMovableHandle extends StatefulWidget {
  const DesktopMovableHandle({
    super.key,
    required this.room,
    required this.fallback,
    required this.builder,
    this.slotKey,
  });

  final Rect room;
  final Offset fallback;

  /// Builds the handle; `moving` is true while it is picked up.
  final Widget Function(BuildContext context, bool moving) builder;

  /// Key of the positioned slot around the handle.
  final Key? slotKey;

  @override
  State<DesktopMovableHandle> createState() => _DesktopMovableHandleState();
}

class _DesktopMovableHandleState extends State<DesktopMovableHandle> {
  late final DesktopPanHandlePosition _position;
  bool _moving = false;
  bool _moved = false;

  /// Where the finger holds the handle, from its top-left corner.
  Offset _grab = Offset.zero;

  /// The handle's top-left corner while it is moved.
  Offset? _dragged;

  @override
  void initState() {
    super.initState();
    _position = DesktopPanHandlePosition.instance
      ..addListener(_positionChanged);
    unawaited(_position.ensureLoaded());
  }

  @override
  void dispose() {
    _position.removeListener(_positionChanged);
    super.dispose();
  }

  void _positionChanged() {
    if (mounted) setState(() {});
  }

  Offset _clamp(Offset point) {
    final room = widget.room;
    return Offset(
      point.dx.clamp(room.left, math.max(room.left, room.right)),
      point.dy.clamp(room.top, math.max(room.top, room.bottom)),
    );
  }

  Offset get _placed {
    final room = widget.room;
    final saved = _position.fraction;
    return _clamp(
      _dragged ??
          (saved == null
              ? widget.fallback
              : Offset(
                  room.left + saved.dx * room.width,
                  room.top + saved.dy * room.height,
                )),
    );
  }

  void _pickUp(LongPressStartDetails details) {
    unawaited(Feedback.forLongPress(context));
    setState(() {
      _grab = details.localPosition;
      _dragged = _placed;
      _moving = true;
      _moved = false;
    });
  }

  void _move(LongPressMoveUpdateDetails details) {
    if (!_moving) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final next = _clamp(box.globalToLocal(details.globalPosition) - _grab);
    if (next == _dragged) return;
    setState(() {
      _dragged = next;
      _moved = true;
    });
  }

  void _drop() {
    if (!_moving) return;
    final placed = _placed;
    final room = widget.room;
    if (_moved) {
      final saved = _position.fraction;
      unawaited(
        _position.set(
          Offset(
            room.width > 0
                ? (placed.dx - room.left) / room.width
                : (saved?.dx ?? 1),
            room.height > 0
                ? (placed.dy - room.top) / room.height
                : (saved?.dy ?? 1),
          ),
        ),
      );
    }
    setState(() {
      _moving = false;
      _moved = false;
      _dragged = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final placed = _placed;
    return Stack(
      children: [
        Positioned(
          key: widget.slotKey,
          left: placed.dx,
          top: placed.dy,
          // A cancelled pointer never reaches onLongPressEnd.
          child: Listener(
            onPointerUp: (_) => _drop(),
            onPointerCancel: (_) => _drop(),
            child: GestureDetector(
              key: const ValueKey('desktop_keyboard_pan_mover'),
              // The handle's own semantics describe the long press.
              excludeFromSemantics: true,
              onLongPressStart: _pickUp,
              onLongPressMoveUpdate: _move,
              onLongPressEnd: (_) => _drop(),
              child: MotionPickUp(
                active: _moving,
                child: widget.builder(context, _moving),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
