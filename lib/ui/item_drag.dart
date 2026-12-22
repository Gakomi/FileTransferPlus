import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../app/file_source.dart';
import '../net/transfers.dart';

/// What is being dragged from one pane to the other.
class TransferDragPayload {
  const TransferDragPayload(this.direction, this.items);

  /// Upload when dragged out of the local pane.
  final TransferDirection direction;

  /// Read when needed, as every visible row carries a payload.
  final List<FileItem> Function() items;
}

/// Makes a row draggable: at once with a mouse, and after a long press by
/// touch so that scrolling still works. A long press released on the spot
/// calls [onHold] instead.
class DraggableItem extends StatefulWidget {
  const DraggableItem({
    super.key,
    required this.payload,
    required this.onHold,
    required this.child,
  });

  final TransferDragPayload payload;
  final void Function(Offset position) onHold;
  final Widget child;

  @override
  State<DraggableItem> createState() => _DraggableItemState();
}

class _DraggableItemState extends State<DraggableItem> {
  double _moved = 0;

  @override
  Widget build(BuildContext context) {
    final feedback = _Feedback(payload: widget.payload);
    return _MouseDraggable(
      data: widget.payload,
      feedback: feedback,
      child: _TouchDraggable(
        data: widget.payload,
        feedback: feedback,
        onDragStarted: () => _moved = 0,
        onDragUpdate: (details) => _moved += details.delta.distance,
        onDragEnd: (details) {
          if (!details.wasAccepted && _moved < kTouchSlop) {
            widget.onHold(details.offset);
          }
        },
        child: widget.child,
      ),
    );
  }
}

class _Feedback extends StatelessWidget {
  const _Feedback({required this.payload});

  final TransferDragPayload payload;

  @override
  Widget build(BuildContext context) {
    final items = payload.items();
    return Padding(
      padding: const EdgeInsets.only(left: 12, top: 12),
      child: Material(
        elevation: 4,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 240),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            items.length == 1 ? items.single.name : '${items.length} items',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

class _MouseDraggable extends Draggable<TransferDragPayload> {
  const _MouseDraggable({
    required super.data,
    required super.feedback,
    required super.child,
  }) : super(dragAnchorStrategy: pointerDragAnchorStrategy);

  @override
  MultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) => _MouseDragRecognizer()..onStart = onStart;
}

class _TouchDraggable extends LongPressDraggable<TransferDragPayload> {
  const _TouchDraggable({
    required super.data,
    required super.feedback,
    required super.child,
    super.onDragStarted,
    super.onDragUpdate,
    super.onDragEnd,
  }) : super(dragAnchorStrategy: pointerDragAnchorStrategy);

  @override
  DelayedMultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) => DelayedMultiDragGestureRecognizer(
    supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus},
  )..onStart = onStart;
}

/// Flutter's own recognizer starts after one pixel with a mouse, which turns
/// many clicks into drags.
class _MouseDragRecognizer extends MultiDragGestureRecognizer {
  _MouseDragRecognizer()
    : super(
        debugOwner: null,
        supportedDevices: const {PointerDeviceKind.mouse},
        allowedButtonsFilter: (buttons) => buttons == kPrimaryButton,
      );

  @override
  MultiDragPointerState createNewPointerState(PointerDownEvent event) =>
      _MouseDragState(event.position, event.kind, gestureSettings);

  @override
  String get debugDescription => 'mouse drag';
}

class _MouseDragState extends MultiDragPointerState {
  _MouseDragState(super.initialPosition, super.kind, super.gestureSettings);

  static const _slop = 6;

  @override
  void checkForResolutionAfterMove() {
    if (pendingDelta!.distance > _slop) resolve(GestureDisposition.accepted);
  }

  @override
  void accepted(GestureMultiDragStartCallback starter) =>
      starter(initialPosition);
}
