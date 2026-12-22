import 'package:material_ui/material_ui.dart';

/// Two children separated by a draggable divider.
class SplitView extends StatefulWidget {
  const SplitView({
    super.key,
    required this.axis,
    required this.first,
    required this.second,
    this.initialFraction = 0.5,
  });

  final Axis axis;
  final Widget first;
  final Widget second;
  final double initialFraction;

  @override
  State<SplitView> createState() => _SplitViewState();
}

class _SplitViewState extends State<SplitView> {
  static const _thickness = 8.0;
  late double _fraction = widget.initialFraction;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final horizontal = widget.axis == Axis.horizontal;
      final total =
          (horizontal ? constraints.maxWidth : constraints.maxHeight) -
          _thickness;
      final extent = total * _fraction;
      void drag(DragUpdateDetails details) => setState(() {
        _fraction = (_fraction + details.primaryDelta! / total).clamp(0.1, 0.9);
      });
      return Flex(
        direction: widget.axis,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: horizontal ? extent : null,
            height: horizontal ? null : extent,
            child: widget.first,
          ),
          MouseRegion(
            cursor: horizontal
                ? SystemMouseCursors.resizeColumn
                : SystemMouseCursors.resizeRow,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: horizontal ? drag : null,
              onVerticalDragUpdate: horizontal ? null : drag,
              child: horizontal
                  ? const VerticalDivider(width: _thickness)
                  : const Divider(height: _thickness),
            ),
          ),
          Expanded(child: widget.second),
        ],
      );
    },
  );
}
