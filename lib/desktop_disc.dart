import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'core.dart';
import 'desktop_disc_catalog.dart';
import 'desktop_film.dart';

const desktopRailWidth = 62.0;
const desktopTitleInset = 30.0;

// The home actions sit immediately above this floating surface.
bool stackedDesktopDock(double width) => width < 700;
double desktopDockExtent(double width) => stackedDesktopDock(width) ? 122 : 84;

/// The dock, extracted print and player observe the same rotation. A tick
/// affects only RotationTransition, never the surrounding page.
class DiscRotation extends InheritedWidget {
  const DiscRotation({super.key, required this.turns, required super.child});
  final Animation<double> turns;

  static Animation<double> of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DiscRotation>()!.turns;

  @override
  bool updateShouldNotify(DiscRotation oldWidget) => turns != oldWidget.turns;
}

// Camera-space pose. Normalising the lens and vanishing point to the
// projected disc keeps the image continuous when it changes parents.
class _View {
  const _View({
    this.yaw = 0,
    this.bank = 0,
    this.pitch = -math.pi / 6,
    this.tilt = -math.pi / 6,
    this.centerCap = 0,
    this.x = 0,
    this.y = 0,
    this.lens = .4873,
  });
  final double yaw, bank, pitch, tilt, x, y, lens, centerCap;
  // The player shows only the upper arc. Use a longer lens and a shallower
  // angle than the gallery, keeping the left edge farther from the eye.
  static const player = _View(
    pitch: -math.pi / 15,
    tilt: -math.pi / 11,
    lens: .46,
    centerCap: 1,
  );
  static const flat = _View(lens: 0, pitch: 0, tilt: 0);
  static _View mix(_View a, _View b, double t) => _View(
    yaw: ui.lerpDouble(a.yaw, b.yaw, t)!,
    pitch: ui.lerpDouble(a.pitch, b.pitch, t)!,
    tilt: ui.lerpDouble(a.tilt, b.tilt, t)!,
    centerCap: ui.lerpDouble(a.centerCap, b.centerCap, t)!,
    bank: ui.lerpDouble(a.bank, b.bank, t)!,
    x: ui.lerpDouble(a.x, b.x, t)!,
    y: ui.lerpDouble(a.y, b.y, t)!,
    lens: ui.lerpDouble(a.lens, b.lens, t)!,
  );

  Matrix4 project(double diameter, {double dx = 0, double dy = 0}) {
    // Convert the two in-plane axes from a y-up perspective camera to a
    // Flutter homography. The bottom row retains the actual perspective divide.
    final axes = Matrix4.identity()
      ..rotateX(pitch)
      ..rotateY(tilt)
      ..rotateX(dx)
      ..rotateY(yaw + dy)
      ..rotateZ(bank);
    final m = Matrix4.identity();
    final focal = lens / math.max(1.0, diameter);
    for (int j = 0; j < 2; j++) {
      final sign = j == 0 ? 1.0 : -1.0;
      final z = axes.entry(2, j);
      m
        ..setEntry(0, j, sign * (axes.entry(0, j) + x * z))
        ..setEntry(1, j, -sign * (axes.entry(1, j) + y * z))
        ..setEntry(3, j, -sign * z * focal);
    }
    if (centerCap > 0) {
      // A projected circle is an ellipse whose centre differs from its hub.
      // The midpoints of parallel ellipse chords lie along one diameter.
      // Align the chord across the upper half with the lyric centreline.
      final wx = m.entry(3, 0) * diameter;
      final wy = m.entry(3, 1) * diameter;
      final r2 = 1 / (4 - wx * wx - wy * wy);
      double center(int axis) =>
          -r2 * (m.entry(axis, 0) * wx + m.entry(axis, 1) * wy);
      final cx = center(0), cy = center(1);
      final a = m.entry(1, 0), b = m.entry(1, 1);
      final yy = r2 * (a * a + b * b) + cy * cy;
      final xy = r2 * (m.entry(0, 0) * a + m.entry(0, 1) * b) + cx * cy;
      final offset = (cx - .55 * xy / math.sqrt(yy)) * diameter * centerCap;
      return Matrix4.translationValues(-offset, 0, 0)..multiply(m);
    }
    return m;
  }
}

typedef _DiscPose = ({Offset center, double zoom, _View view, double z});

class _DiscCamera {
  // Only the available viewport sets the scale. A playlist and an expanded
  // transport use the same projection, perspective, spacing and depth order.
  _DiscCamera(this.size)
    : focal =
          math.min(size.height, size.width / 1.36) /
          (2 * math.tan(math.pi / 9));
  final Size size;
  final double focal;
  static const distance = 4.4;
  static const cos30 = .8660254037844386;
  static const scale = 1.08;
  late final double diameter = 2 * focal * scale / (distance + scale * .03);

  // Only the fixed slots are reused. Fractional drag positions must never
  // grow a cache or snap the finger to a neighbouring slot.
  final _slots = <int, _DiscPose>{};
  _DiscPose pose(double r, double flow) {
    if (flow == 0 && r.abs() <= 5 && r == r.truncate()) {
      return _slots.putIfAbsent(r.toInt(), () => _project(r, 0));
    }
    return _project(r, flow);
  }

  bool visible(_DiscPose pose, Rect bounds) =>
      pose.z < distance - .1 &&
      Rect.fromCircle(
        center: pose.center,
        radius: diameter * pose.zoom * .62,
      ).overlaps(bounds);

  _DiscPose _project(double r, double flow) {
    final absolute = r.abs();
    final away = Curves.easeInOut.transform(absolute.clamp(0.0, 1.0));
    final lead = 1 - away;
    final dip = math.min(.09, flow.abs() * .014);
    final lean = (flow.sign * math.sqrt(flow.abs()) * .055).clamp(-.30, .30);
    final arc = .35 * r;
    final rise = .06 * lead - dip * (1 - .3 * lead);
    final x = 5.52 * math.sin(arc);
    final z = 2.4 * (1 - math.cos(arc));
    final wx = scale * (cos30 * x - .5 * z);
    final wy = scale * (.25 * x + cos30 * rise + .5 * cos30 * z);
    final wz = scale * (.5 * cos30 * x - .5 * rise + .75 * z);
    final depth = math.max(.1, distance - wz);
    final printScale = 1 - math.min(.2, absolute * .12);
    final lens = 2 * scale * printScale / depth;
    final yaw = -arc;
    return (
      center: size.center(Offset(focal * wx / depth, -focal * wy / depth)),
      zoom: focal * lens / diameter,
      z: wz,
      view: _View(
        x: wx / depth,
        y: wy / depth,
        lens: lens,
        yaw: yaw + lean * (1 + .12 * away),
        bank: -lean * .32 * (1 - .3 * lead),
      ),
    );
  }
}

/// The printed face spins underneath stationary highlights. The same matrix
/// drives the CD, the flight, pointer hit testing and the native EDR layer.
class DiscPlane extends StatelessWidget {
  const DiscPlane.playing({super.key, required this.child})
    : _view = _View.player,
      diameter = null,
      lift = null,
      dx = 0,
      dy = 0;
  const DiscPlane._(
    this._view, {
    required this.child,
    this.diameter,
    this.lift,
    this.dx = 0,
    this.dy = 0,
  });
  factory DiscPlane.flight({
    required Widget child,
    required double progress,
    required bool fromDisc,
  }) => DiscPlane._(
    _View.mix(
      fromDisc ? const _View(y: .01266) : _View.flat,
      _View.player,
      progress,
    ),
    child: child,
  );
  final Widget child;
  final _View _view;
  final double dx, dy;
  final double? diameter;
  final LayerLink? lift;

  static Matrix4 playingProjection(double d) => _View.player.project(d);
  Widget _plane(double d) => Transform(
    alignment: Alignment.center,
    transform: _view.project(d, dx: dx, dy: dy),
    child: lift == null
        ? _surface(child)
        : CompositedTransformTarget(
            link: lift!,
            child: const SizedBox.expand(),
          ),
  );

  static Widget _surface(Widget child, {bool raised = false}) => Stack(
    fit: StackFit.expand,
    clipBehavior: Clip.none,
    children: [
      const IgnorePointer(
        child: RepaintBoundary(child: CustomPaint(painter: _DiscShadow())),
      ),
      child,
      IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(painter: _DiscFinish(raised: raised)),
        ),
      ),
    ],
  );
  @override
  Widget build(BuildContext context) {
    final size = diameter;
    if (size != null) return _plane(size);
    return LayoutBuilder(builder: (_, box) => _plane(box.maxWidth));
  }
}

class DiscFace extends StatelessWidget {
  const DiscFace(
    this.track, {
    super.key,
    this.artwork,
    this.resolution = gallerySize,
  });
  // Keep the shuttle on the same image-cache key as the departing face.
  static const gallerySize = 896;
  static const rackSize = 640;
  final Track track;
  final Widget? artwork;
  final int resolution;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: ExcludeSemantics(
      child: ClipPath(
        clipper: const _DiscPrint(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            artwork ??
                Image(
                  image: ResizeImage.resizeIfNeeded(
                    resolution,
                    null,
                    coverProvider(track.cover),
                  ),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => Image.asset(
                    defaultCover,
                    cacheWidth: resolution,
                    fit: BoxFit.cover,
                  ),
                ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x52000000),
                    Color(0x05000000),
                    Color(0x00000000),
                    Color(0x70000000),
                  ],
                  stops: [0, .29, .64, 1],
                ),
              ),
            ),
            // Print at a fixed metric size. Moving a wheel changes its plane,
            // never the text layout or the decoded image.
            FittedBox(
              fit: BoxFit.fill,
              child: SizedBox.square(
                dimension: 400,
                child: DefaultTextStyle(
                  style: const TextStyle(
                    color: Color(0xfff7f6f2),
                    fontFamily: 'InterDisplay',
                    height: 1.1,
                    fontWeight: FontWeight.w700,
                    shadows: [Shadow(color: Color(0x90000000), blurRadius: 5)],
                  ),
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: MediaQuery.withNoTextScaling(
                    child: Column(
                      children: [
                        const SizedBox(height: 42),
                        SizedBox(
                          width: 224,
                          height: 34,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 350),
                              child: Text(
                                track.title.toUpperCase(),
                                style: discSerif.copyWith(
                                  fontSize: 29,
                                  fontWeight: FontWeight.w600,
                                  color: const Color(0xfff9f9f8),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        SizedBox(
                          width: 218,
                          child: Text(
                            track.artist.toUpperCase(),
                            style: const TextStyle(
                              fontSize: 13,
                              letterSpacing: 1.5,
                            ),
                          ),
                        ),
                        const SizedBox(height: 9),
                        if (track.album.isNotEmpty &&
                            track.album != track.title)
                          SizedBox(
                            width: 175,
                            child: Text(
                              track.album,
                              style: const TextStyle(
                                fontSize: 9.5,
                                letterSpacing: .5,
                              ),
                            ),
                          ),
                        const SizedBox(height: 39),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const IgnorePointer(child: CustomPaint(painter: FilmGrain())),
          ],
        ),
      ),
    ),
  );
}

class _DiscPrint extends CustomClipper<Path> {
  const _DiscPrint();
  @override
  Path getClip(Size size) {
    final center = size.center(Offset.zero);
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: center, radius: size.width * .491))
      ..addOval(Rect.fromCircle(center: center, radius: size.width * .117));
  }

  @override
  bool shouldReclip(_DiscPrint oldClipper) => false;
}

class _DiscShadow extends CustomPainter {
  const _DiscShadow();
  @override
  void paint(Canvas canvas, Size size) {
    final circle = size.center(Offset.zero);
    final ring = Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: circle, radius: size.width * .498))
      ..addOval(Rect.fromCircle(center: circle, radius: size.width * .102));
    canvas.drawShadow(ring, const Color(0x4904070d), 2.2, true);
    canvas.drawCircle(
      circle + Offset(size.width * .0032, size.width * .004),
      size.width * .496,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = size.width * .008
        ..color = const Color(0xff55545c),
    );
  }

  @override
  bool shouldRepaint(_DiscShadow oldDelegate) => false;
}

class _DiscFinish extends CustomPainter {
  const _DiscFinish({required this.raised});
  final bool raised;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final d = size.width;
    // The light stays on the plane while the artwork turns underneath it.
    canvas.drawPath(
      const _DiscPrint().getClip(size),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(.08 * d, .19 * d),
          Offset(.93 * d, .78 * d),
          const [
            Color(0x39070c19),
            Color(0x00070c19),
            Color(0x00ffffff),
            Color(0x18edf4ff),
          ],
          const [0, .37, .74, 1],
        ),
    );
    final shine = ui.Gradient.sweep(
      center,
      const [
        Color(0xff78797a),
        Color(0xffeff3ff),
        Color(0xffaeaaad),
        Color(0xffebe9e1),
        Color(0xff989baf),
        Color(0xffefeff2),
        Color(0xff78797a),
      ],
      const [0, .14, .32, .49, .67, .84, 1],
    );
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..shader = shine;
    canvas.drawCircle(center, d * .495, p..strokeWidth = d * .009);
    canvas.drawCircle(center, d * .112, p..strokeWidth = d * .012);
    p.shader = null;
    void band(double r, double width, Color color) {
      p
        ..color = color
        ..strokeWidth = d * width;
      canvas.drawCircle(center, d * r, p);
    }

    band(.490, .002, const Color(0x78242834));
    band(
      .499,
      raised ? .0032 : .0017,
      raised ? const Color(0xfff9efdc) : const Color(0x9c54565c),
    );
    band(.102, .013, const Color(0xe190939b));
    band(.093, .009, const Color(0xe56d717c));
    band(.079, .021, const Color(0x94c3c7cd));
    band(.087, .003, const Color(0x99797d86));
    band(.068, .003, const Color(0x93656871));
    band(.066, .002, const Color(0xaaffffff));
    band(.117, .0019, const Color(0xafffffff));
  }

  @override
  bool shouldRepaint(_DiscFinish oldDelegate) => raised != oldDelegate.raised;
}

/// During a menu the moving plane stays on the shelf as a compositing
/// anchor. The print, metallic rim and completed lines move above the scrim.
class DiscMenuLayer extends ValueNotifier<String?> {
  DiscMenuLayer(this.context, {this.queue = false}) : super(null);
  final BuildContext context;
  final bool queue;
  final _link = LayerLink();

  bool get presenting => value != null;
  void lower() {
    if (context.mounted && presenting) value = null;
  }

  ({Path edge, double diameter})? measure() => DiscFan._menuRim(context);

  Widget foreground(Track track, double diameter, Animation<double> animation) {
    final print = DiscFace(
      track,
      resolution: queue ? DiscFace.rackSize : DiscFace.gallerySize,
    );
    return Positioned(
      left: 0,
      top: 0,
      width: diameter,
      height: diameter,
      child: IgnorePointer(
        child: CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor: Alignment.center,
          followerAnchor: Alignment.center,
          child: AnimatedBuilder(
            animation: animation,
            // The hover has traced the outline already. Keep both paths
            // complete, even for keyboard access or an immediate right click.
            child: RepaintBoundary(
              child: CustomPaint(
                foregroundPainter: const _PencilRing(1, highlighted: true),
                child: DiscPlane._surface(print, raised: true),
              ),
            ),
            builder: (_, surface) {
              final t = animation.value;
              return Transform.scale(
                scale: 1 + .032 * Curves.easeOutCubic.transform(t),
                child: surface,
              );
            },
          ),
        ),
      ),
    );
  }
}

/// The same finite fan is used in a playlist and the expanded transport.
/// [position] is measured in tracks so resizing cannot change the selection.
class DiscFan extends StatefulWidget {
  // Project the edge through the same camera as the focused record. Only a
  // menu opening or a resize needs this path. Pointer sway remains independent.
  static ({Path edge, double diameter})? _menuRim(BuildContext context) {
    if (!context.mounted) return null;
    final box = context.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        box.size.isEmpty) {
      return null;
    }
    final camera = _DiscCamera(box.size);
    final pose = camera.pose(0, 0);
    final transform = box.getTransformTo(null)
      ..multiply(Matrix4.translationValues(pose.center.dx, pose.center.dy, 0))
      ..multiply(Matrix4.diagonal3Values(pose.zoom, pose.zoom, 1))
      ..multiply(pose.view.project(camera.diameter));
    final edge = Path()
      ..addPolygon([
        for (var i = 0; i < 120; i++)
          MatrixUtils.transformPoint(
            transform,
            Offset.fromDirection(
              -1.45 + i * math.pi / 60,
              camera.diameter * .516,
            ),
          ),
      ], true);
    return (edge: edge, diameter: camera.diameter);
  }

  static TickerFuture centerOn(AnimationController position, int index) {
    final distance = (index - position.value).abs();
    return position.animateTo(
      index.toDouble(),
      duration: Duration(
        milliseconds: (190 + math.min(5, distance) * 58).round(),
      ),
      curve: const Cubic(.2, .76, .22, 1),
    );
  }

  const DiscFan({
    super.key,
    required this.tracks,
    required this.position,
    required this.menu,
    required this.onTap,
    required this.onSettle,
    this.onMore,
    this.busy = false,
    this.focusKey,
    this.departure,
    this.arrival,
    this.extraction,
    this.caseRect,
    this.pendingCount = 0,
    this.loading,
  });
  final List<Track> tracks;
  final DiscMenuLayer menu;
  final AnimationController position;
  final ValueChanged<int> onTap, onSettle;
  final ValueChanged<int>? onMore;
  final bool busy;
  final GlobalKey? focusKey;
  final ValueListenable<String?>? departure;
  final Animation<double>? arrival, loading, extraction;
  final Rect? caseRect;
  final int pendingCount;

  @override
  State<DiscFan> createState() => _DiscFanState();
}

class _DiscFanState extends State<DiscFan> {
  static const _orbitEnd = .56;
  Timer? _wheelEnd;
  double _wheelTarget = 0;
  bool _dragging = false;
  bool get _locked =>
      widget.busy ||
      widget.extraction?.isCompleted == false ||
      widget.arrival?.isCompleted == false;
  double get _flow => _position.isAnimating ? _position.velocity : 0;
  AnimationController get _position => widget.position;
  int get _last => widget.tracks.length - 1;

  void _options(int index) {
    if (_locked || _dragging) return;
    _wheelEnd?.cancel();
    widget.onMore?.call(index);
  }

  @override
  void didUpdateWidget(DiscFan oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.busy || widget.tracks.length != oldWidget.tracks.length) {
      _wheelEnd?.cancel();
      _dragging = false;
    }
  }

  @override
  void dispose() {
    _wheelEnd?.cancel();
    super.dispose();
  }

  void _turn(double delta, double step) {
    if (_locked || _dragging || delta == 0 || _last <= 0) return;
    if (_wheelEnd?.isActive != true) _wheelTarget = _position.value;
    _wheelEnd?.cancel();
    _wheelTarget = (_wheelTarget + delta / step).clamp(0.0, _last.toDouble());
    if (delta.abs() < step * .24 || MediaQuery.disableAnimationsOf(context)) {
      _position.value = _wheelTarget;
    } else {
      _position.animateTo(
        _wheelTarget,
        curve: Curves.easeOutCubic,
        duration: const Duration(milliseconds: 125),
      );
    }
    _wheelEnd = Timer(const Duration(milliseconds: 110), () {
      if (mounted && !_locked) widget.onSettle(_wheelTarget.round());
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      if (_last < 0 || box.biggest.isEmpty) return const SizedBox.shrink();
      final size = box.biggest;
      final camera = _DiscCamera(size);
      // During the numeric orbit only the counter moves. This cache lives
      // for a single layout, so a resize or newly loaded track replaces it.
      Widget? stillStack;
      final step = math.max(
        1.0,
        math.min(size.width / 5.7, camera.diameter * .6),
      );
      double wheelAxis(Offset delta) =>
          delta.dy.abs() > delta.dx.abs() ? delta.dy : delta.dx;
      double dragAxis(Offset delta) => delta.dx - .31 * delta.dy;
      return Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent && !_locked) {
            final d = wheelAxis(event.scrollDelta);
            if (d != 0) {
              GestureBinding.instance.pointerSignalResolver.register(
                event,
                (_) => _turn(d, step),
              );
            }
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (_) {
            if (_locked) return;
            _wheelEnd?.cancel();
            _position.stop();
            _dragging = true;
          },
          onPanUpdate: (event) {
            if (!_dragging) return;
            final delta = dragAxis(event.delta);
            _position.value = (_position.value - delta / step).clamp(
              0.0,
              _last.toDouble(),
            );
          },
          onPanEnd: (event) {
            if (!_dragging) return;
            _dragging = false;
            final speed = dragAxis(event.velocity.pixelsPerSecond);
            final travel = MediaQuery.disableAnimationsOf(context)
                ? 0.0
                : (speed * .12 / step).clamp(-4.0, 4.0);
            widget.onSettle((_position.value - travel).round().clamp(0, _last));
          },
          onPanCancel: () {
            if (_dragging) {
              widget.onSettle(_position.value.round().clamp(0, _last));
            }
            _dragging = false;
          },
          child: ClipRect(
            // The catalogue shares its edges with the window. Its outer
            // discs continue under the glass and title bar just like the
            // cover. Only the embedded queue has a separate viewport.
            clipBehavior: widget.focusKey != null ? Clip.hardEdge : Clip.none,
            child: Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.none,
              children: [
                ExcludeSemantics(
                  child: AnimatedBuilder(
                    animation: Listenable.merge([
                      _position,
                      widget.arrival,
                      widget.extraction,
                      widget.departure,
                    ]),
                    builder: (context, _) {
                      if (widget.extraction?.isCompleted == true &&
                          (widget.arrival?.value ?? 1) <= _orbitEnd) {
                        return stillStack ??= _frame(camera);
                      }
                      return _frame(camera);
                    },
                  ),
                ),
                if (widget.arrival != null || widget.loading != null)
                  IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: _OrbitDigits(
                          camera.diameter,
                          widget.arrival,
                          widget.extraction,
                          widget.loading,
                        ),
                      ),
                    ),
                  ),
                if (!_locked) ..._accessibleDiscs(camera),
              ],
            ),
          ),
        ),
      );
    },
  );

  // The moving prints exchange depth during a fling. Give VoiceOver stable
  // slots in reading order instead of reparenting nodes on every z-sort.
  Iterable<Widget> _accessibleDiscs(_DiscCamera camera) sync* {
    final focus = _position.value.round().clamp(0, _last);
    final bounds = Offset.zero & camera.size;
    for (var delta = -5; delta <= 5; delta++) {
      final index = focus + delta;
      if (index < 0 || index > _last) continue;
      final pose = camera.pose(delta.toDouble(), 0);
      final rect = Rect.fromCircle(
        center: pose.center,
        radius: camera.diameter * pose.zoom * .49,
      ).intersect(bounds);
      if (rect.isEmpty) continue;
      final track = widget.tracks[index];
      yield Positioned.fromRect(
        key: ValueKey(delta),
        rect: rect,
        child: Semantics(
          container: true,
          button: true,
          selected: delta == 0,
          label: [
            track.title,
            track.artist,
          ].where((s) => s.isNotEmpty).join('，'),
          onTap: () {
            _wheelEnd?.cancel();
            widget.onTap(index);
          },
          onLongPress: widget.onMore == null ? null : () => _options(index),
          child: const SizedBox.expand(),
        ),
      );
    }
  }

  Widget _frame(_DiscCamera camera) {
    final size = camera.size;
    final diameter = camera.diameter;
    final position = _position.value.clamp(0.0, _last.toDouble());
    final focus = position.round();
    final arrive = widget.arrival?.value ?? 1;
    final extraction = widget.extraction?.value ?? 1;
    final returning = widget.extraction?.status == AnimationStatus.reverse;
    // The numeric orbit owns the first part of the timeline. Nothing in
    // the stack fans out until the final number has left the screen.
    final spread =
        ((arrive - _orbitEnd) / (1 - _orbitEnd)).clamp(0.0, 1.0) *
        (returning ? const Interval(.60, 1).transform(extraction) : 1.0);
    final stacked = spread < 1;
    final box = widget.caseRect;
    final lead = stacked ? camera.pose(0, 0) : null;
    final hub = lead?.center ?? size.center(Offset.zero);
    final from = box?.center ?? hub;
    final d = math.min(diameter, (box?.height ?? diameter) * .92);
    final slide = stacked
        ? const Interval(0, .56, curve: Curves.easeInOut).transform(extraction)
        : 1.0;
    final settle = stacked
        ? const Interval(.56, 1, curve: Curves.easeInOut).transform(extraction)
        : 1.0;
    final stackCenter = Offset.lerp(
      from + Offset(slide * (box?.width ?? 0) * .32, 0),
      hub,
      settle,
    )!;
    final stackSize = ui.lerpDouble(d, diameter, settle)!;
    final frames = <({double z, Widget disc})>[];
    final origin = size.center(Offset.zero);
    final inMotion =
        _locked ||
        _position.isAnimating ||
        _dragging ||
        (_wheelEnd?.isActive ?? false);
    final bounds = widget.focusKey != null
        ? Offset.zero & size
        : -const Offset(desktopRailWidth, desktopTitleInset) &
              MediaQuery.sizeOf(context);
    final flow = _flow;
    // A bounded arc prevents the far side of the ring from wrapping back
    // into view, and keeps the decoded set independent of playlist length.
    final start = math.max(0, focus - 5);
    // If a catalogue is still in flight, use its own cover for the edges
    // under the front print. These never acquire a Hero, label or handler.
    var end = stacked && widget.pendingCount > 1
        ? 1
        : math.min(_last, focus + 5);
    // A distant slot outside the viewport must not sweep through the window
    // on its way out. Reveal only the next sleeve behind the last settled CD.
    final ordered = stacked && position == 0;
    var frontier = 0.0;
    if (ordered) {
      var lastVisible = 0;
      while (lastVisible < end &&
          camera.visible(camera.pose(lastVisible + 1.0, 0), bounds)) {
        lastVisible++;
      }
      frontier = spread * lastVisible;
      end = math.min(lastVisible, frontier.floor() + 1);
    }
    for (var i = start; i <= end; i++) {
      final active = i == focus;
      if (active && widget.departure?.value != null) continue;
      final r = i - position;
      final pose = camera.pose(r, flow);
      if (pose.z >= _DiscCamera.distance - .1) continue;
      var scale = pose.zoom;
      var center = pose.center;
      var view = pose.view;
      var z = pose.z;
      if (ordered) {
        if (active) {
          center = stackCenter;
          scale = stackSize / diameter;
          view = lead!.view;
        } else if (i > frontier) {
          final previous = camera.pose(i - 1.0, 0);
          final t = Curves.easeInOut.transform(
            (frontier - i + 1).clamp(0.0, 1.0),
          );
          final moving = camera.pose(i - 1.0 + t, 0);
          final edge = i == 1
              ? stackCenter - hub + const Offset(.028, -.023) * stackSize
              : Offset.zero;
          center = moving.center + edge * (1 - t);
          scale = moving.zoom * (i == 1 ? stackSize / diameter : 1);
          view = moving.view;
          z = previous.z - .001;
        }
      } else if (stacked) {
        // Closing from a browsed position also gathers the discs on the left.
        if (!active && !camera.visible(pose, bounds)) continue;
        final depth = r.abs().clamp(0.0, 4.0);
        final lag = (depth - 1).clamp(0.0, 3.0) * .155;
        final t = active
            ? 0.0
            : Curves.easeInOut.transform(
                ((spread - lag) / .535).clamp(0.0, 1.0),
              );
        final layer = stackCenter + Offset(.028, -.023) * (depth * stackSize);
        center = Offset.lerp(layer, center, t)!;
        scale = ui.lerpDouble(stackSize / diameter, scale, t)!;
        view = t == 0 ? lead!.view : _View.mix(lead!.view, view, t);
        // Keep the top print in front until the other discs clear its edge.
        if (t < .8) z = -depth - 6;
        if (active) z = 0;
      }
      final frame = Rect.fromCircle(
        center: center,
        radius: diameter * scale * .62,
      );
      if (!frame.overlaps(bounds)) continue;
      final pendingEdge = i > _last;
      final track = widget.tracks[pendingEdge ? 0 : i];
      final face = pendingEdge
          ? IgnorePointer(
              child: DiscPlane._(
                view,
                diameter: diameter,
                child: DiscFace(track),
              ),
            )
          : _RackDisc(
              menu: active ? widget.menu : null,
              diameter: diameter,
              view: view,
              track: track,
              active: active,
              queue: widget.focusKey != null,
              onActivate: () {
                _wheelEnd?.cancel();
                widget.onTap(i);
              },
              onMore: widget.onMore == null ? null : () => _options(i),
              busy: inMotion,
            );
      // All visible prints have invariant layout bounds. Translation and
      // projection are composited so a scroll never lays out the stack just
      // to move a record or swap its selected state.
      frames.add((
        z: z,
        disc: Positioned(
          key: ValueKey((i, track.key)),
          left: origin.dx - diameter / 2,
          top: origin.dy - diameter / 2,
          width: diameter,
          height: diameter,
          child: Transform(
            alignment: Alignment.center,
            transform: Matrix4.diagonal3Values(scale, scale, 1)
              ..setTranslationRaw(
                center.dx - origin.dx,
                center.dy - origin.dy,
                0,
              ),
            child: widget.focusKey == null
                ? face
                : Stack(
                    fit: StackFit.expand,
                    clipBehavior: Clip.none,
                    children: [
                      face,
                      if (active)
                        IgnorePointer(
                          child: SizedBox.expand(key: widget.focusKey),
                        ),
                    ],
                  ),
          ),
        ),
      ));
    }
    frames.sort((a, b) => a.z.compareTo(b.z));
    return IgnorePointer(
      ignoring: stacked,
      child: Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [for (final frame in frames) frame.disc],
      ),
    );
  }
}

class _RackDisc extends StatefulWidget {
  const _RackDisc({
    required this.menu,
    required this.diameter,
    required this.view,
    required this.track,
    required this.active,
    required this.queue,
    required this.busy,
    required this.onActivate,
    required this.onMore,
  });
  final Track track;
  final DiscMenuLayer? menu;
  final bool active, queue, busy;
  final double diameter;
  final _View view;
  final VoidCallback onActivate;
  final VoidCallback? onMore;

  @override
  State<_RackDisc> createState() => _RackDiscState();
}

class _RackDiscState extends State<_RackDisc>
    with SingleTickerProviderStateMixin {
  late DiscFace _face = _print();
  DiscFace _print() => DiscFace(
    widget.track,
    resolution: widget.queue ? DiscFace.rackSize : DiscFace.gallerySize,
  );
  late final _sway = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3650),
  );
  bool _hover = false;
  Offset _pointer = Offset.zero;
  bool _reduce = false;

  void _sync() {
    if (widget.active && !_reduce && !widget.busy) {
      if (!_sway.isAnimating) _sway.repeat();
    } else if (_sway.isAnimating) {
      _sway.stop();
    }
    if (widget.busy) {
      _hover = false;
      _pointer = Offset.zero;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduce = MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(_RackDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track != widget.track || oldWidget.queue != widget.queue) {
      _face = _print();
    }
    _sync();
  }

  @override
  void dispose() {
    _sway.dispose();
    super.dispose();
  }

  void _mark(PointerEvent event) {
    if (widget.busy || event.buttons != 0) return;
    final pointer = _reduce
        ? Offset.zero
        : (event.localPosition / widget.diameter - const Offset(.5, .5)) * .21;
    if (!_hover || (pointer - _pointer).distanceSquared > .000004) {
      setState(() {
        _hover = true;
        _pointer = pointer;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final diameter = widget.diameter;
    final menu = widget.menu;
    final visual = AnimatedBuilder(
      animation: menu == null ? _sway : Listenable.merge([_sway, menu]),
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: _hover ? 1 : 0),
        curve: Curves.easeOut,
        duration: _reduce ? Duration.zero : const Duration(milliseconds: 330),
        child: _face,
        builder: (_, amount, disc) => CustomPaint(
          foregroundPainter: amount > 0 ? _PencilRing(amount) : null,
          child: disc,
        ),
      ),
      builder: (_, disc) {
        final phase = widget.active && !_reduce && !widget.busy
            ? _sway.value * math.pi * 2
            : 0;
        return DiscPlane._(
          widget.view,
          diameter: diameter,
          lift: menu?.value == track.key ? menu!._link : null,
          dx: math.sin(phase) * .022 + _pointer.dy,
          dy: math.sin(phase * 2) * .014 + _pointer.dx,
          child: disc!,
        );
      },
    );
    final face = Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        IgnorePointer(child: visual),
        // Hover and taps share the disc's base projection so the rim stays
        // stable as the artwork tilts under the pointer.
        Transform(
          alignment: Alignment.center,
          transform: widget.view.project(diameter),
          child: ClipOval(
            clipBehavior: Clip.none,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: _mark,
              onHover: _mark,
              onExit: (_) {
                if (_hover) {
                  setState(() {
                    _hover = false;
                    _pointer = Offset.zero;
                  });
                }
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onActivate,
                onSecondaryTap: widget.onMore,
                onLongPress: widget.onMore,
              ),
            ),
          ),
        ),
      ],
    );
    if (widget.queue) return face;
    return HeroMode(
      enabled: widget.active,
      child: Hero(
        tag: 'cover:${track.key}',
        createRectTween: (a, b) => RectTween(begin: a, end: b),
        child: face,
      ),
    );
  }
}

class _PencilRing extends CustomPainter {
  const _PencilRing(this.progress, {this.highlighted = false});
  final double progress;
  final bool highlighted;

  @override
  void paint(Canvas canvas, Size size) {
    final d = size.width;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.translate(d / 2, d / 2);
    if (highlighted) {
      final radius = Offset(d / 2, d / 2);
      paint.shader = ui.Gradient.linear(
        -radius,
        radius,
        const [
          Color(0xffffd48b),
          Color(0xfffcf7dd),
          Color(0xffb9e5ff),
          Color(0xffffe0b6),
        ],
        const [0.0, .33, .68, 1.0],
      );
    }
    for (var stroke = 0; stroke < 2; stroke++) {
      final path = Path();
      final span = math.pi * (stroke == 0 ? 2.03 : 1.68) * progress;
      final steps = (116 * progress).ceil().clamp(1, 116);
      for (var i = 0; i <= steps; i++) {
        final a = span * i / steps + (stroke == 0 ? -1.8 : -.68);
        final r =
            d *
            (.522 +
                stroke * .012 +
                .006 * math.sin(4 * a + stroke) +
                .003 * math.sin(9 * a - stroke));
        final x = math.cos(a) * r, y = math.sin(a) * r;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      paint
        ..color = highlighted
            ? Colors.white.withValues(alpha: stroke == 0 ? 1 : .84)
            : discInk.withValues(alpha: (stroke == 0 ? .86 : .55) * progress)
        ..strokeWidth = (d * (stroke == 0 ? .004 : .0026)).clamp(.9, 2.4);
      if (highlighted) paint.strokeWidth *= stroke == 0 ? 1.25 : 1.12;
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(_PencilRing oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.highlighted != highlighted;
}

/// The number is the progress of the transition. Only its final segment is
/// released when the corresponding catalogue / playback request completes.
class _OrbitDigits extends CustomPainter {
  _OrbitDigits(this.diameter, this.reveal, this.extraction, this.loading)
    : super(repaint: Listenable.merge([reveal, extraction, loading]));
  final double diameter;
  final Animation<double>? reveal, extraction, loading;
  @override
  void paint(Canvas canvas, Size size) {
    final orbit = (reveal?.value ?? 1) / _DiscFanState._orbitEnd;
    final arrival =
        orbit < 1 &&
        (extraction?.value ?? 1) == 1 &&
        extraction?.status != AnimationStatus.reverse;
    final progress = arrival ? orbit : loading?.value ?? 1;
    if (progress >= 1) return;
    final t = (progress / (arrival ? .84 : .92)).clamp(0.0, 1.0);
    final number = t * 100;
    // Leave each count legible for most of its travel. Only the tail of
    // each interval rolls into the next number.
    final v = number.floor() + ((number % 1 - .76) / .24).clamp(0.0, 1.0);
    final angle = (.5 + t) * math.pi;
    final em = (diameter * .144).clamp(22.0, 76.0);
    final radius = diameter * (arrival ? .575 : .60);
    final point = size.center(
      Offset(
        math.cos(angle) * math.min(radius, size.width * .5 - em),
        math.sin(angle) * math.min(radius, size.height * .5 - em * .57),
      ),
    );
    final alpha = ((1 - progress) / (arrival ? .09 : .045)).clamp(0.0, 1.0);
    final style = TextStyle(
      fontFamily: 'Baskerville',
      fontSize: em,
      height: 1.04,
      letterSpacing: -em * .048,
      color: discInk.withValues(alpha: alpha),
      fontFeatures: const [ui.FontFeature.tabularFigures()],
    );
    canvas.save();
    canvas.translate(point.dx, point.dy);
    canvas.clipRect(
      Rect.fromCenter(center: Offset.zero, width: em * 2.3, height: em * 1.04),
    );
    for (int n = v.floor(); n <= math.min(100, v.ceil()); n++) {
      final distance = n - v;
      final text = TextPainter(
        text: TextSpan(
          text: n.toString().padLeft(2, '0'),
          style: style.copyWith(
            color: discInk.withValues(alpha: alpha * (1 - distance.abs())),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(
        canvas,
        Offset(-text.width * .5, -text.height * .5 + distance * em * .73),
      );
      text.dispose();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OrbitDigits oldDelegate) =>
      reveal != oldDelegate.reveal ||
      extraction != oldDelegate.extraction ||
      diameter != oldDelegate.diameter ||
      loading != oldDelegate.loading;
}
