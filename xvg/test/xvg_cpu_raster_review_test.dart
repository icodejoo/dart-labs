import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show BaseHandler, NormalTask, SyncTask;
import 'package:flutter_test/flutter_test.dart';
import 'package:xvg/src/pixel_snap_layer.dart';
import 'package:xvg/src/rust/api/raster.dart';
import 'package:xvg/src/rust_static_svg.dart'
    show debugStaticSvgAsyncParseThreshold, staticSvgAsyncParseThreshold;
import 'package:xvg/src/xvg_cpu_raster.dart';
import 'package:xvg/src/xvg_raster_cache.dart';
import 'package:xvg/xvg.dart';

import 'fixtures/cpu_raster_pixels.dart';

/// Intrinsic and initial reported extents. / 固有尺寸与首次报告的尺寸。
const _side = 100.0;

/// A path repeated to meet the native decision threshold. / 重复到原生分流门槛的路径。
const _rect = '<rect width="100" height="100" fill="currentColor"/>';

/// Returns a native-complex fixture. / 返回达到原生复杂度门槛的夹具。
String _art([String content = '']) =>
    '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" '
    'overflow="visible">${_rect * xvgRasterMinPaths}$content</svg>';

/// Captures real bridge dispatches without replacing their behavior. / 记录真实桥接分发且保留其行为。
class _Calls extends BaseHandler {
  /// Submitted raster mappings. / 已提交的光栅映射。
  final starts = <SvgRasterMapping>[];

  /// Results from the worker, including cached texture posts. / 线程结果，含缓存纹理重投。
  final deliveries = <SvgRasterDelivery>[];

  /// Counts individual synchronous status reads. / 记录同步状态读取次数。
  int polls = 0;

  /// Asynchronous source preparations. / 异步源准备次数。
  int preparations = 0;

  /// The most recent tree returned by the real native parser. / 真实原生解析器最近返回的树。
  SvgRasterSource? preparedSource;

  /// Bridge entry points called on this isolate. / 在当前 isolate 调用的桥接入口。
  final entries = <String>[];

  /// Keeps the next terminal result pending from the view's perspective. / 让下一个完成结果暂时不对视图可见。
  Completer<void>? pauseDelivery;

  /// Simulates the current driver's failed post for one Surface group. / 模拟某个 Surface 组提交失败。
  bool failDelivery = false;

  /// Records all synchronous job submissions. / 记录同步提交的作业。
  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    entries.add(task.constMeta.debugName);
    if (task.constMeta.debugName == 'SvgRasterSource_start') {
      starts.add(task.argMap['mapping'] as SvgRasterMapping);
    }
    final result = super.executeSync(task);
    if (result is PreparedSvg) {
      preparations++;
      preparedSource = result.source;
    }
    if (task.constMeta.debugName == 'SvgRasterJob_poll') {
      polls++;
      if (result case final SvgRasterDelivery delivery) {
        if (pauseDelivery case final pause? when !pause.isCompleted) {
          return null as S;
        }
        pauseDelivery = null;
        if (failDelivery) {
          failDelivery = false;
          throw StateError('test Surface post failure');
        }
        deliveries.add(delivery);
        if (debugXvgRasterAndroidOverride == true && delivery.ready) {
          return SvgRasterDelivery(
            ready: false,
            posted: true,
            cacheHit: delivery.cacheHit,
            failed: false,
          ) as S;
        }
      }
    }
    return result;
  }

  /// Counts actual asynchronous source preparations. / 统计实际异步解析准备次数。
  @override
  Future<S> executeNormal<S, E extends Object>(NormalTask<S, E> task) async {
    entries.add(task.constMeta.debugName);
    final result = await super.executeNormal(task);
    if (result is PreparedSvg) {
      preparations++;
      preparedSource = result.source;
    }
    return result;
  }
}

/// Builds a stable test scene without imposing the viewport's constraints on the box. / 在不强制视口约束到展示盒时构建测试场景。
Widget _mount(Widget child) => Directionality(
  textDirection: TextDirection.ltr,
  child: Center(child: child),
);

/// Waits for a visible state while advancing composition and the actual worker. / 推进合成与实际线程直至可见状态。
Future<void> _until(WidgetTester tester, bool Function() done) async {
  final timeout = Stopwatch()..start();
  while (!done() && timeout.elapsed < const Duration(seconds: 8)) {
    await tester.pump(const Duration(milliseconds: 17));
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue);
}

/// Reads a pixel proving texture composition rather than just delivery. / 读取像素以证明纹理实际合成。
Future<List<int>> _sample(GlobalKey key) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  if (boundary.size.isEmpty) return const [];
  final image = await boundary.toImage();
  try {
    final bytes = (await image.toByteData())!;
    return rasterPixel(bytes).toList();
  } finally {
    image.dispose();
  }
}

/// Waits for decoded stripes to reach the scene, then checks the composed pixel. / 等待已解码条带合成后核对画面像素。
Future<void> _awaitSample(
  WidgetTester tester,
  GlobalKey key,
  List<int> expected,
) async {
  final budget = Stopwatch()..start();
  var actual = <int>[];
  do {
    await tester.pump(const Duration(milliseconds: 17));
    actual = await _sample(key);
    if (listEquals(actual, expected)) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  } while (budget.elapsed < const Duration(seconds: 8));
  expect(actual, expected);
}

/// Verifies renderer fixes through the public widget and real native bridge. / 通过公开组件和真实原生桥接验证渲染器修复。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = _Calls();
  setUpAll(() => RustLib.init(handler: calls));
  setUp(() {
    RustXvgPictureCache.instance.clear();
    calls.starts.clear();
    calls.deliveries.clear();
    calls.polls = 0;
    calls.preparations = 0;
    calls.preparedSource = null;
    calls.entries.clear();
    calls.pauseDelivery = null;
    calls.failDelivery = false;
  });

  testWidgets(
    'large filter fallback is recorded once and a smaller size retries CPU',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      const filter =
          '<defs><filter id="blur" x="-200%" y="-200%" width="500%" height="500%">'
          '<feGaussianBlur stdDeviation="1"/></filter></defs>'
          '<rect width="100" height="100" filter="url(#blur)" fill="red"/>';
      final source = _art(filter);
      final cache = RustXvgPictureCache.instance;
      Widget mount(double size) =>
          _mount(StaticXvg(source, width: size, height: size));
      await tester.runAsync(() async {
        await tester.pumpWidget(mount(500));
        await _until(tester, () => cache.peek(source) != null);
        final outlined = cache.peek(source);
        expect(calls.deliveries, isEmpty);
        expect(calls.starts, hasLength(1));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(mount(500));
        await _until(
          tester,
          () => find.byType(XvgRasterPaint).evaluate().isNotEmpty,
        );
        expect(cache.peek(source), same(outlined));
        expect(calls.starts, hasLength(1));
        await tester.pumpWidget(mount(40));
        await _until(tester, () => calls.deliveries.length == 1);
        expect(calls.deliveries.single.ready, isTrue);
        expect(calls.starts, hasLength(2));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  test('clips first and downscales proportionally into the output budget', () {
    const tall = Rect.fromLTWH(0, -8000, 1900, 18000);
    const clip = Rect.fromLTWH(100, 0, 1400, 1800);
    final cropped = xvgPlanRaster(tall, clip, 1, 1)!;
    expect(cropped.extent, (width: 1400, height: 1800, stretch: true));
    expect(cropped.window.top, closeTo(8000 / 18000, 1e-10));
    expect(cropped.window.left, closeTo(100 / 1900, 1e-10));
    expect(cropped.reduction, 1);
    final reduced = xvgPlanRaster(tall, clip, 4, 4)!;
    expect(reduced.reduction, lessThan(1));
    final pixels = reduced.extent;
    expect(pixels.width / pixels.height, closeTo(1400 / 1800, .001));
    expect(
      pixels.width * pixels.height * 4,
      inInclusiveRange(25000000, 24 << 20),
    );
    expect(
      xvgPlanRaster(tall, const Rect.fromLTWH(-20, 0, 2, 2), 1, 1),
      isNull,
    );
  });

  testWidgets(
    'cover submits only the central visible window with independent axes',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      final source = _art().replaceFirst('width="100"', 'width="200"');
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _mount(
            Transform.scale(
              scaleX: 2,
              scaleY: 1,
              child: StaticXvg(
                source,
                width: 100,
                height: 100,
                fit: BoxFit.cover,
              ),
            ),
          ),
        );
        await _until(tester, () => calls.starts.isNotEmpty);
        final mapping = calls.starts.single;
        expect((mapping.width, mapping.height), (200, 100));
        expect((mapping.scaleX, mapping.scaleY), (2, 1));
        expect((mapping.translateX, mapping.translateY), (-100, 0));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  testWidgets(
    'an infinite preference contributes zero intrinsic width and height',
    (tester) async {
      final key = GlobalKey();
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _mount(
            IntrinsicWidth(
              child: IntrinsicHeight(
                child: StaticXvg(
                  _art(),
                  key: key,
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
            ),
          ),
        );
        await _until(
          tester,
          () => find.byType(XvgCpuRasterView).evaluate().isNotEmpty,
        );
        expect(tester.getSize(find.byKey(key)), Size.zero);
        expect(calls.starts, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  testWidgets(
    'complex transparent layout contributes intrinsic size and receives taps',
    (tester) async {
      var taps = 0;
      final art = find.byType(StaticXvg);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _mount(
            IntrinsicWidth(
              child: IntrinsicHeight(
                child: GestureDetector(
                  onTap: () => taps++,
                  child: StaticXvg(_art()),
                ),
              ),
            ),
          ),
        );
        await _until(
          tester,
          () => find.byType(XvgCpuRasterView).evaluate().isNotEmpty,
        );
        expect(tester.getSize(art), const Size.square(_side));
        await tester.tap(art);
        expect(taps, 1);
        await tester.pumpWidget(
          _mount(
            GestureDetector(
              onTap: () => taps++,
              child: StaticXvg(
                _art().replaceFirst(_rect * xvgRasterMinPaths, _rect),
              ),
            ),
          ),
        );
        await tester.tap(art);
        expect(taps, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  group('native input staging', () {
    const threshold = 16 << 10;
    const art =
        '<svg xmlns="http://www.w3.org/2000/svg" '
        'width="$_side" height="$_side">'
        '<rect width="$_side" height="$_side" fill="red"/></svg>';
    const stagedPrepare = 'SvgRasterInput_prepare';
    const workerParse = 'parse_svg_async(dart_style=parseSvgAsync)';
    const lengths = {
      threshold - 1: 'just below 16 KiB',
      threshold: 'at 16 KiB',
    };
    final cache = RustXvgPictureCache.instance;

    for (final MapEntry(key: length, value: label) in lengths.entries) {
      final source = art.padRight(length);
      final stages = length == threshold;

      testWidgets('widget cold load $label', (tester) async {
        final key = GlobalKey();
        await tester.runAsync(() async {
          await tester.pumpWidget(
            _mount(RepaintBoundary(key: key, child: StaticXvg(source))),
          );
          await _awaitSample(tester, key, rasterRedPixel);
          expect(calls.entries.contains(stagedPrepare), stages);
          expect(
            calls.entries,
            isNot(contains('prepare_svg_async(dart_style=prepareSvgAsync)')),
          );
          await tester.pumpWidget(const SizedBox.shrink());
        });
      });

      test('getOrRenderAsync $label', () async {
        final result = await cache.getOrRenderAsync(source);
        expect(result.size, const Size.square(_side));
        expect(result.pathCount, 1);
        expect(calls.entries.contains(stagedPrepare), stages);
        expect(calls.entries, isNot(contains(workerParse)));
      });
    }

    test('async threshold override keeps the string worker path', () async {
      debugStaticSvgAsyncParseThreshold = 0;
      addTearDown(() => debugStaticSvgAsyncParseThreshold = null);
      final result = await cache.getOrRenderAsync(art.padRight(threshold));
      expect(result.pathCount, 1);
      expect(calls.entries, contains(workerParse));
      expect(calls.entries, isNot(contains(stagedPrepare)));
    });

    test('large direct cache access sends a staged handle and produces a real picture', () async {
      final source = _art().padRight(513 << 10);
      final result = await cache.getOrRenderAsync(source);
      expect(result.pathCount, xvgRasterMinPaths);
      expect(result.contentBounds, const Rect.fromLTWH(0, 0, 100, 100));
      expect(calls.entries, contains(stagedPrepare));
      expect(calls.entries, isNot(contains(workerParse)));
    });
  });

  testWidgets('a short dense dash goes through asynchronous native selection', (
    tester,
  ) async {
    const dash =
        '<path d="M0 25H90" fill="none" stroke="black" stroke-dasharray=".001 .001"/>';
    final source = _art().replaceFirst(_rect * xvgRasterMinPaths, dash);
    await tester.runAsync(() async {
      await tester.pumpWidget(_mount(StaticXvg(source)));
      await _until(
        tester,
        () => find.byType(XvgCpuRasterView).evaluate().isNotEmpty,
      );
      expect(
        calls.entries.any((name) => name.startsWith('prepare_svg_async')),
        isTrue,
      );
      expect(
        calls.entries.any((name) => name.startsWith('prepare_svg(')),
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('auto snaps a half-pixel CPU origin and never preserves it', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = _art();
    const halfPixel = Offset(.5, .5);
    Widget mount(XvgPixelSnap mode) => _mount(
      Transform.translate(
        offset: halfPixel,
        child: StaticXvg(source, pixelSnap: mode),
      ),
    );
    await tester.runAsync(() async {
      await tester.pumpWidget(mount(XvgPixelSnap.auto));
      await _until(
        tester,
        () => find.byType(PixelSnapBoundary).evaluate().isNotEmpty,
      );
      final render = tester.renderObject<RenderPixelSnapBoundary>(
        find.byType(PixelSnapBoundary),
      );
      final layer = render.debugLayer! as PixelSnapLayer;
      expect(layer.debugDidSnap, isTrue);
      expect(
        layer.debugCorrection.getTranslation().x.abs(),
        closeTo(.5, 1e-10),
      );
      await tester.pumpWidget(mount(XvgPixelSnap.never));
      expect(find.byType(PixelSnapBoundary), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets(
    'a whole stripe sequence retains priority and grants one permit per frame',
    (tester) async {
      final queue = XvgRasterUploadGate();
      final first = Object();
      final next = Object();
      final order = <String>[];
      queue.next(first).then((_) => order.add('one'));
      queue.next(next).then((_) => order.add('three'));
      await tester.pump();
      expect(order, ['one']);
      queue.next(first).then((_) => order.add('two'));
      await tester.pump();
      expect(order, ['one', 'two']);
      queue.finish(first);
      await tester.pump();
      queue.finish(next);
      expect(order, ['one', 'two', 'three']);
    },
  );

  testWidgets('a later mount reuses both the prepared tree and raster pixels', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = _art().padRight(staticSvgAsyncParseThreshold);
    final key = GlobalKey();
    await tester.runAsync(() async {
      await tester.pumpWidget(
        _mount(
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              RepaintBoundary(key: key, child: StaticXvg(source)),
              StaticXvg(source),
            ],
          ),
        ),
      );
      await _until(tester, () => calls.deliveries.length >= 2);
      expect(calls.preparations, 1);
      expect(
        calls.deliveries.map((result) => result.cacheHit),
        unorderedEquals([false, true]),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _mount(RepaintBoundary(key: key, child: StaticXvg(source))),
      );
      await _until(tester, () => calls.deliveries.length == 3);
      expect(calls.preparations, 1);
      expect(calls.deliveries.last.cacheHit, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('eviction keeps a mounted tree until its last client releases', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(_mount(StaticXvg(_art())));
      await _until(tester, () => calls.deliveries.length == 1);
      final source = calls.preparedSource!;
      RustXvgPictureCache.instance.clear();
      await Future<void>.delayed(Duration.zero);
      expect(source.isDisposed, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await _until(tester, () => source.isDisposed);
    });
  });

  testWidgets(
    'currentColor keeps the prior CPU pixels while the replacement is pending',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      final source = _art().padRight(staticSvgAsyncParseThreshold);
      final key = GlobalKey();
      const red = ui.Color(0xffff0000);
      const blue = ui.Color(0xff0000ff);
      Widget art(ui.Color color) => _mount(
        RepaintBoundary(
          key: key,
          child: StaticXvg(source, theme: XvgTheme(currentColor: color)),
        ),
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(art(red));
        await _awaitSample(tester, key, rasterRedPixel);
        final replacement = Completer<void>();
        calls.pauseDelivery = replacement;
        await tester.pumpWidget(art(blue));
        expect(await _sample(key), rasterRedPixel);
        await _until(tester, () => calls.starts.length == 2);
        expect(await _sample(key), rasterRedPixel);
        replacement.complete();
        await _awaitSample(tester, key, rasterBluePixel);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  testWidgets(
    'in-flight jitter keeps its job and failed resize replays the surviving Surface',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      debugXvgRasterAndroidOverride = true;
      addTearDown(() => debugXvgRasterAndroidOverride = null);
      const channel = MethodChannel('xvg/static_raster');
      final messages =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final removals = <int>[];
      var created = 0;
      messages.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'create':
            created++;
            return {
              'batch': created,
              'textures': [42 + created],
              'generation': 1,
            };
          case 'release':
            removals.add(call.arguments as int);
        }
        return null;
      });
      addTearDown(() => messages.setMockMethodCallHandler(channel, null));
      await tester.runAsync(() async {
        final source = _art();
        Widget mount(double size) =>
            _mount(StaticXvg(source, width: size, height: size));
        final first = Completer<void>();
        calls.pauseDelivery = first;
        await tester.pumpWidget(mount(100));
        await _until(tester, () => calls.starts.length == 1);
        await tester.pumpWidget(mount(101));
        await Future<void>.delayed(xvgRasterScaleSettle);
        await tester.pump(xvgRasterScaleSettle);
        expect(calls.starts, hasLength(1));
        first.complete();
        await _until(tester, () => calls.deliveries.length == 1);
        expect(created, 1);
        expect(removals, isEmpty);
        final replacement = Completer<void>();
        calls.pauseDelivery = replacement;
        calls.failDelivery = true;
        await tester.pumpWidget(mount(150));
        await tester.pump(xvgRasterScaleSettle);
        await _until(tester, () => calls.starts.length == 2);
        await messages.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('available', {'batch': 1, 'generation': 2}),
          ),
          (_) {},
        );
        expect(calls.starts, hasLength(2));
        replacement.complete();
        await _until(tester, () => calls.deliveries.length == 2);
        expect(calls.starts, hasLength(3));
        expect(calls.deliveries.last.cacheHit, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(removals, [2, 1]);
      });
    },
  );

  testWidgets('a pending raster polls only on composed foreground frames', (
    tester,
  ) async {
    final pause = Completer<void>();
    calls.pauseDelivery = pause;
    final source = _art();
    Widget scene({required bool offstage}) =>
        _mount(Offstage(offstage: offstage, child: StaticXvg(source)));
    final binding = tester.binding;
    const frame = Duration(milliseconds: 16);
    addTearDown(() {
      binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.resumed);
    });
    await tester.runAsync(() async {
      await tester.pumpWidget(scene(offstage: false));
      await _until(tester, () => calls.polls > 0);

      final pollCount = calls.polls;
      await tester.pumpWidget(scene(offstage: true));
      await tester.pump(frame);
      expect(calls.polls, pollCount);
      expect(binding.hasScheduledFrame, isFalse);

      binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.paused);
      await tester.pumpWidget(scene(offstage: false));
      await tester.pump(frame);
      expect(calls.polls, pollCount);

      pause.complete();
      binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.resumed);
      await _until(tester, () => calls.deliveries.isNotEmpty);
      expect(calls.deliveries.single.ready, isTrue);
      expect(calls.starts, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets(
    'an expired pixel lease retries the latest size without vector fallback',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      final source = _art();
      final key = GlobalKey();
      final paused = Completer<void>();
      calls.pauseDelivery = paused;
      Widget mount(double side) => _mount(
        RepaintBoundary(
          key: key,
          child: StaticXvg(
            source,
            width: side,
            height: side,
            theme: const XvgTheme(currentColor: ui.Color(0xffff0000)),
          ),
        ),
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(mount(100));
        await _until(tester, () => calls.starts.length == 1);
        await tester.pumpWidget(mount(101));
        await Future<void>.delayed(const Duration(milliseconds: 5300));
        paused.complete();
        await _awaitSample(tester, key, rasterRedPixel);
        expect(calls.starts.map((mapping) => mapping.width), [100, 101]);
        expect(calls.deliveries.last.ready, isTrue);
        expect(calls.entries, isNot(contains('SvgRasterSource_vector')));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );
}
