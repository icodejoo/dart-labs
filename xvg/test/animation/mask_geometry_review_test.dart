import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xvg/src/animation/animated_svg_painter.dart';
import 'package:xvg/src/animation/svg_document_parser.dart';
import 'package:xvg/src/animation/svg_theme.dart';

import 'pixel_test_utils.dart';

/// Test viewport and sample size. / 测试视口和采样尺寸。
const _side = 100;

/// Builds a painter whose timeline can advance across reused frames. / 构造能在复用帧间推进时间线的画笔。
AnimatedSvgPainter _painter(
  SvgDocument document,
  ValueNotifier<Duration> clock,
) => AnimatedSvgPainter(
  root: document.root,
  intrinsicSize: Size(document.width, document.height),
  rootViewBoxTransform: document.rootViewBoxTransform,
  clock: clock,
  theme: const XvgTheme(),
  fit: BoxFit.fill,
  alignment: Alignment.center,
  clipPaths: document.clipPaths,
  masks: document.masks,
);

/// Records a frame into a real canvas and reads its pixels. / 在真实画布录制一帧并读取像素。
Future<ByteData> _pixels(AnimatedSvgPainter painter) async {
  final recorder = ui.PictureRecorder();
  painter.paint(Canvas(recorder), const Size.square(100));
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(_side, _side);
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

/// A canvas that throws while the painter has an active luminance mask. / 在画笔持有亮度遮罩时抛错的画布。
class _ThrowingCanvas implements Canvas {
  /// Initial save depth, including caller-owned state. / 初始保存深度，包含调用方状态。
  static const initialSaves = 2;

  /// Current save depth. / 当前保存深度。
  int saves = initialSaves;

  /// Reports the save depth to the painter. / 向画笔报告保存深度。
  @override
  int getSaveCount() => saves;

  /// Records a save operation. / 记录保存操作。
  @override
  void save() => saves++;

  /// Records a save-layer operation. / 记录保存图层操作。
  @override
  void saveLayer(Rect? bounds, Paint paint) => saves++;

  /// Records removal of one saved state. / 记录一次状态恢复。
  @override
  void restore() => saves--;

  /// Restores the caller's save depth. / 恢复到调用方的保存深度。
  @override
  void restoreToCount(int count) => saves = count;

  /// Fails at the luminance-mask backdrop operation. / 在亮度遮罩的背景绘制抛错。
  @override
  void drawColor(Color color, BlendMode blendMode) =>
      throw StateError('injected mask error');

  /// Ignores operations unrelated to save state. / 忽略与保存状态无关的操作。
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Exercises mask geometry across repeated and failed frames. / 跨复用帧和失败帧验证遮罩几何。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'mask geometry reuses equal samples and follows animated child bounds',
    () async {
      final doc = parsePixelDoc('''
      <defs><mask id="m" x="0" y="0" width="1" height="1" maskContentUnits="objectBoundingBox">
        <rect width=".5" height="1" fill="#ffffff"/>
      </mask></defs>
      <g mask="url(#m)">
        <rect x="10" y="20" width="20" height="30" fill="#0000ff">
          <animate attributeName="x" from="10" to="50" dur="1s" fill="freeze"/>
        </rect>
      </g>
    ''');
      final clock = ValueNotifier(Duration.zero);
      addTearDown(clock.dispose);
      final painter = _painter(doc, clock);
      final initial = await _pixels(painter);
      expect(alphaAt(initial, 15, 30), 255);
      expect(alphaAt(initial, 25, 30), 0);
      expect(
        (await _pixels(painter)).buffer.asUint8List(),
        initial.buffer.asUint8List(),
      );
      expect(painter.debugMaskGeometryComputations, 1);
      clock.value = const Duration(milliseconds: 500);
      final moved = await _pixels(painter);
      expect(alphaAt(moved, 15, 30), 0);
      expect(alphaAt(moved, 35, 30), 255);
      expect(alphaAt(moved, 45, 30), 0);
      await _pixels(painter);
      expect(painter.debugMaskGeometryComputations, 2);
    },
  );

  test(
    'an exception inside a nested mask leaves the next frame and canvas intact',
    () async {
      final doc = parsePixelDoc('''
      <defs><mask id="m"><rect width="20" height="40" fill="#ffffff"/></mask></defs>
      <svg x="10" y="10" width="40" height="40">
        <rect width="40" height="40" fill="#0000ff" mask="url(#m)"/>
      </svg>
      <rect x="0" y="70" width="75%" height="10" fill="red"/>
    ''');
      final clock = ValueNotifier(Duration.zero);
      addTearDown(clock.dispose);
      final painter = _painter(doc, clock);
      final canvas = _ThrowingCanvas();
      expect(
        () => painter.paint(canvas, const Size.square(100)),
        throwsStateError,
      );
      expect(canvas.saves, _ThrowingCanvas.initialSaves);
      final next = await _pixels(painter);
      final fresh = await _pixels(_painter(doc, clock));
      expect(next.buffer.asUint8List(), fresh.buffer.asUint8List());
      expect(alphaAt(next, 15, 25), 255);
      expect(alphaAt(next, 40, 25), 0);
      expect(alphaAt(next, 70, 75), 255);
    },
  );
}
