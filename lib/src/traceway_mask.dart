// The SDK supports Flutter releases from before material_ui existed.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter/rendering.dart' show RenderEditable, RenderSliver;
import 'package:flutter/widgets.dart';

import 'traceway_mask_mode.dart';

/// Hides [child] in screen recordings, and keeps what it shows out of tap
/// records: its text, its semantics label and the keys inside it.
///
/// With [TracewayMaskMode.blur] (the default) the layout stays: a wireframe
/// shows the text as `*` and images as placeholders, a video pixelates the
/// area. With [TracewayMaskMode.blank] the subtree is recorded as a box of
/// the mode's color.
///
/// A widget keyed `ValueKey('traceway-mask')` is masked like a blur
/// [TracewayMask] without wrapping it, and one keyed
/// `ValueKey('traceway-blank')` like a blank one. Such a key is not
/// reported as the widget's id.
///
/// What a widget inside a [TracewayMask] opens as a route that takes the
/// opener's themes with it is masked the same way: the menu of a
/// `DropdownButton` or a `PopupMenuButton`, and a `showDialog` or
/// `showModalBottomSheet` called with a context inside the mask. A marker
/// key masks its own subtree only.
class TracewayMask extends StatelessWidget {
  final Widget child;
  final TracewayMaskMode mode;

  const TracewayMask({
    super.key,
    required this.child,
    this.mode = const TracewayMaskBlur(),
  });

  @override
  Widget build(BuildContext context) {
    // Nothing under a blank mask is recorded, so inside one that mode is
    // the one a route takes along, whatever this mask says.
    final around =
        context.dependOnInheritedWidgetOfExactType<_MaskCarrier>()?.mode;
    return _MaskCarrier(
      mode: around is TracewayMaskBlank ? around : mode,
      masks: false,
      child: child,
    );
  }
}

/// Takes a mask into the routes opened from inside it. Such a route is
/// built in the Navigator's overlay, outside the mask's subtree, but
/// Flutter's menus, dialogs and bottom sheets copy every [InheritedTheme]
/// around their opener (the closest of each type) around the route's
/// content, through [wrap]; the copy of this one is the route's mask.
class _MaskCarrier extends InheritedTheme {
  const _MaskCarrier({
    required this.mode,
    required this.masks,
    required super.child,
  });

  final TracewayMaskMode mode;

  /// Whether this one is a mask itself, around a route's content. The one
  /// a [TracewayMask] builds is not: that widget is the mask already.
  final bool masks;

  @override
  Widget wrap(BuildContext context, Widget child) {
    // Themes are also copied around a text field's selection handles,
    // entries that fill the whole overlay and belong to no route: a mask
    // on them would cover the screen. Only what the nearest overlay shows
    // as a route's content is masked.
    final route = ModalRoute.of(context);
    final overlay = route?.navigator?.overlay;
    if (overlay == null || !identical(overlay, Overlay.maybeOf(context))) {
      return child;
    }
    return _MaskCarrier(mode: mode, masks: true, child: child);
  }

  // Read by the masks inside this one only.
  @override
  bool updateShouldNotify(_MaskCarrier oldWidget) =>
      !identical(mode, oldWidget.mode);
}

@Deprecated('Use TracewayMask')
typedef TracewayPrivacyMask = TracewayMask;

const _maskMarker = 'traceway-mask';
const _blankMarker = 'traceway-blank';

/// How [widget] is masked: by being a [TracewayMask], the mask one put
/// around a route it opened, or by a marker key. Null when it is not a mask.
TracewayMaskMode? maskModeOf(Widget widget) {
  if (widget is TracewayMask) return widget.mode;
  if (widget is _MaskCarrier) return widget.masks ? widget.mode : null;
  final key = widget.key;
  if (key is! ValueKey) return null;
  return switch (key.value) {
    _maskMarker => const TracewayMaskBlur(),
    _blankMarker => const TracewayMaskBlank(),
    _ => null,
  };
}

bool isMask(Widget widget) => maskModeOf(widget) != null;

/// Whether [key] is `ValueKey('traceway-mask')` or `ValueKey('traceway-blank')`,
/// which say how to record a widget and are not its id.
bool isMaskMarker(Key? key) =>
    key is ValueKey && (key.value == _maskMarker || key.value == _blankMarker);

/// Whether `maskAllInputs` masks the editable at [element]: a field the
/// user types into, or a read-only one, which the app fills another way (a
/// date picker, a keypad of its own, a selection sheet) with what the user
/// entered all the same. A [SelectableText] is read-only text the app
/// shows, and stays readable.
bool isMaskedInput(Element element, RenderEditable editable) =>
    !editable.readOnly ||
    element.findAncestorWidgetOfExactType<SelectableText>() == null;

/// Where every mask under [root] is right now, in the coordinates of the
/// render box [root] paints into: [TracewayMask] widgets and widgets with a
/// marker key, obscured fields (blanked), and with [maskAllInputs] every
/// field, read-only ones too (blurred; a `SelectableText` is not a field). Read from the render tree when a frame is
/// captured, so a mask stays on its widget while that scrolls, animates or
/// is transformed: the rectangle is the bounds of the widget as it was last
/// painted, and for a mask on a sliver the part of the viewport the sliver
/// paints. Nothing under a blank mask is listed, its box already covers it.
List<MaskRegion> maskRegionsIn(BuildContext root,
    {bool maskAllInputs = false}) {
  final boundary = root.findRenderObject();
  if (boundary is! RenderBox) return const [];
  final regions = <MaskRegion>[];
  void add(RenderObject? object, TracewayMaskMode mode) {
    if (object == null || !object.attached) return;
    final Rect bounds;
    if (object is RenderBox) {
      if (!object.hasSize) return;
      bounds = Offset.zero & object.size;
    } else if (object is RenderSliver) {
      // A sliver has no size: it paints its visible extent in the viewport.
      if (!(object.geometry?.visible ?? false)) return;
      bounds = object.paintBounds;
    } else {
      return;
    }
    try {
      final transform = object.getTransformTo(boundary);
      regions.add(MaskRegion(
        rect: MatrixUtils.transformRect(transform, bounds),
        mode: mode,
      ));
    } catch (_) {
      // In another view: not part of what [boundary] paints.
    }
  }

  void visit(Element element) {
    final mode = maskModeOf(element.widget);
    if (mode != null) {
      add(element.findRenderObject(), mode);
      if (mode is TracewayMaskBlank) return;
    }
    if (element is RenderObjectElement && element.renderObject is RenderEditable) {
      final editable = element.renderObject as RenderEditable;
      if (editable.obscureText) {
        // A mobile password field can briefly paint the last typed character.
        add(editable, const TracewayMaskBlank());
      } else if (maskAllInputs && isMaskedInput(element, editable)) {
        add(editable, const TracewayMaskBlur());
      }
    }
    element.visitChildElements(visit);
  }

  root.visitChildElements(visit);
  return regions;
}
