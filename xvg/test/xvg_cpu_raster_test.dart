import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show BaseHandler, SyncTask;
import 'package:flutter_test/flutter_test.dart';
import 'package:xvg/src/raster_bytes_native.dart';
import 'package:xvg/src/rust/api/raster.dart';
import 'package:xvg/src/rust/api/svg.dart';
import 'package:xvg/src/xvg_cpu_raster.dart';
import 'package:xvg/src/xvg_raster_cache.dart';
import 'package:xvg/xvg.dart';

import 'fixtures/cpu_raster_pixels.dart';

/// Width making the SVG cross a 256 KiB band. / 让图像跨过 256 KiB 条带的宽度。
const _width = 320;

/// Height making the final band partial. / 让最后条带不足整带的高度。
const _height = 256;

/// Generates a document with controlled path counts. / 生成路径数量可控的图稿。
String _svg(String content) =>
    '<svg xmlns="http://www.w3.org/2000/svg" width="$_width" height="$_height">$content</svg>';

/// Runs production selection with the shared thresholds. / 使用共用门槛执行正式分流。
PreparedSvg _prepare(String source) => prepareSvg(
  data: source,
  minPaths: xvgRasterMinPaths,
  minPoints: xvgRasterMinPoints,
);

/// Expresses a test resolution in physical pixels. / 用物理像素表示待判定的分辨率。
XvgRasterExtent _extent(int width, int height, {bool stretch = false}) =>
    (width: width, height: height, stretch: stretch);

/// Reconstructs the historical transform used to generate the VF2 references. / 重建生成 VF2 对照所用的历史变换。
SvgRasterMapping _vf2Mapping(PreparedSvg svg, int width, int height) {
  double f32(double value) => Float32List.fromList([value]).single;
  final scale = math.min(f32(width / svg.width), f32(height / svg.height));
  return SvgRasterMapping(
    width: width,
    height: height,
    scaleX: scale,
    scaleY: scale,
    translateX: f32(width - f32(svg.width * scale)) / 2,
    translateY: f32(height - f32(svg.height * scale)) / 2,
  );
}

/// Counts actual submissions while preserving the native FFI call. / 统计实际提交次数，并保留真实的原生调用。
class _RasterObserver extends BaseHandler {
  /// Number of native raster requests submitted. / 已提交的原生预渲染请求数。
  int submissions = 0;

  /// Counts submissions through the production handler. / 通过正式处理器统计真实提交。
  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    if (task.constMeta.debugName == 'SvgRasterSource_start') submissions++;
    return super.executeSync(task);
  }
}

/// Checks dispatch, composed stripe pixels and native VF2 compatibility. / 检查分流、条带拼接像素及 VF2 原生兼容性。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final observer = _RasterObserver();
  setUpAll(() => RustLib.init(handler: observer));

  test('routes at the inclusive thresholds and rejects image documents', () {
    const rect = '<rect width="8" height="8"/>';
    final simple = _prepare(_svg(rect * (xvgRasterMinPaths - 1)));
    expect(simple.source, isNull);
    expect(simple.scene!.paths, hasLength(xvgRasterMinPaths - 1));
    final complex = _prepare(_svg(rect * xvgRasterMinPaths));
    expect(complex.scene, isNull);
    addTearDown(complex.source!.dispose);
    final curve = 'C8 1 8 8 1 8' * (xvgRasterMinPoints ~/ 3);
    final pointsOnly = _prepare(_svg('<path d="M1 1${curve}Z"/>'));
    expect(pointsOnly.scene, isNull);
    addTearDown(pointsOnly.source!.dispose);
    const externalImage = '<image width="1" height="1" href="missing.png"/>';
    final embedded = _prepare(
      _svg('${rect * xvgRasterMinPaths}$externalImage'),
    );
    expect(embedded.source, isNull);
    expect(embedded.scene!.paths, hasLength(xvgRasterMinPaths));
  });

  test('keeps the current bitmap inside the inclusive resolution range', () {
    final current = _extent(100, 200);
    expect(xvgCpuRasterCanReuse(_extent(80, 250), current), isTrue);
    expect(xvgCpuRasterCanReuse(_extent(79, 250), current), isFalse);
    expect(xvgCpuRasterCanReuse(_extent(80, 251), current), isFalse);
    expect(
      xvgCpuRasterCanReuse(_extent(100, 200, stretch: true), current),
      isFalse,
    );
    expect(xvgRasterScaleSettle, const Duration(milliseconds: 150));
  });

  testWidgets(
    'external stripes join and resize only after the stability window',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      observer.submissions = 0;
      final bandRows = xvgRasterUploadRows(_width);
      expect(xvgRasterBands(_height, bandRows).toList(), [
        (top: 0, rows: bandRows),
        (top: bandRows, rows: _height - bandRows),
      ]);
      final source = _svg(
        '<rect width="$_width" height="$bandRows" fill="red"/>' *
                xvgRasterMinPaths +
            '<rect y="$bandRows" width="$_width" height="${_height - bandRows}" fill="blue"/>',
      );
      final boundary = GlobalKey();

      /// Changes composition scale without replacing the static widget. / 改变合成缩放并保留静态组件。
      Widget mount(double scale) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: Transform.scale(
            scale: scale,
            child: RepaintBoundary(
              key: boundary,
              child: StaticXvg(source, pixelSnap: XvgPixelSnap.never),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(mount(1));
        final timeout = Stopwatch()..start();
        while (timeout.elapsed < const Duration(seconds: 5)) {
          await tester.pump(const Duration(milliseconds: 17));
          final render =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await render.toImage();
          try {
            final bytes = (await image.toByteData())!;
            final first = rasterPixel(bytes);
            if (first.last == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              continue;
            }
            expect(first, rasterRedPixel);
            expect(rasterPixel(bytes, (bandRows - 1) * _width), rasterRedPixel);
            expect(rasterPixel(bytes, bandRows * _width), rasterBluePixel);
            expect(rasterPixel(bytes, (_height - 1) * _width), rasterBluePixel);
            return;
          } finally {
            image.dispose();
          }
        }
        fail('StaticXvg did not present its native strips.');
      });
      expect(observer.submissions, 1);
      await tester.pumpWidget(mount(1.2));
      expect(observer.submissions, 1);
      await tester.pumpWidget(mount(1.4));
      await tester.pump(xvgRasterScaleSettle - const Duration(milliseconds: 1));
      expect(observer.submissions, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(observer.submissions, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  final corpus =
      Platform.environment['XVG_SVG_CORPUS'] ?? 'E:/workspaces/svg-corpus';
  final references = '$corpus/bench-raw/cpu-raster-spike';
  final legacy =
      Platform.environment['XVG_LEGACY_SVG'] ?? '$corpus/files/legacy-014.svg';
  final samples = [
    (
      'web-543',
      '$corpus/files/pattern__Elementary-cellular-automaton-193.svg',
      [293, 1013],
    ),
    (
      'web-544',
      '$corpus/files/pattern__Elementary-cellular-automaton-230.svg',
      [293, 1013],
    ),
    ('legacy-014', legacy, [1652, 5711]),
    (
      'web-481',
      '$corpus/files/map__Massachusetts-Route-137-Map.svg',
      [174, 600],
    ),
  ];
  for (final (id, path, heights) in samples) {
    for (final (index, dp, width) in [(0, 104, 293), (1, 360, 1013)]) {
      final image = File(path);
      final reference = File('$references/ui-$id-$dp-VF-worker.rgba.z');
      test(
        'native RGBA matches VF2 byte for byte for $id at $dp dp',
        () async {
          final prepared = await xvgPrepareLargeSvg(
            image.readAsStringSync(),
            null,
            xvgRasterMinPaths,
            xvgRasterMinPoints,
          );
          final source = prepared.source!;
          try {
            final job = source.start(
              mapping: _vf2Mapping(prepared, width, heights[index]),
              surfaceBatch: 0,
              bandRows: 0,
              pinRasterThread: false,
            );
            try {
              final wait = Stopwatch()..start();
              var delivery = job.poll();
              while (delivery == null) {
                if (wait.elapsed > const Duration(seconds: 10)) {
                  fail('Native raster did not finish');
                }
                await Future<void>.delayed(const Duration(milliseconds: 1));
                delivery = job.poll();
              }
              expect(
                delivery.ready,
                isTrue,
                reason: delivery.failed ? job.takeError() : null,
              );
              final pixels = job.claim()!;
              try {
                final expected = ZLibCodec().decode(
                  reference.readAsBytesSync(),
                );
                final length = width * heights[index] * xvgRasterBytesPerPixel;
                expect(expected.length, length);
                final actual = xvgRasterBytes(pixels.address(), 0, length);
                for (var i = 0; i < length; i++) {
                  if (actual[i] != expected[i]) {
                    fail(
                      'RGBA byte $i differs: ${actual[i]} != ${expected[i]}',
                    );
                  }
                }
              } finally {
                pixels.dispose();
              }
            } finally {
              job.dispose();
            }
          } finally {
            source.dispose();
          }
        },
        skip: image.existsSync() && reference.existsSync()
            ? false
            : 'Runtime-only SVG or VF2 reference is unavailable.',
      );
    }
  }
}
