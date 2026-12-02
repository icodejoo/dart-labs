import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:xvg/src/raster_bytes_native.dart';
import 'package:xvg/src/rust/api/raster.dart';
import 'package:xvg/src/rust/api/svg.dart';
import 'package:xvg/src/xvg_raster_cache.dart';
import 'package:xvg/xvg.dart';

import 'gpu_review.dart';

/// The temporary application's package id and scoped input directory. / 临时应用的包名及其专用输入目录。
const _app = String.fromEnvironment(
  'XVG_RASTER_APPLICATION_ID',
  defaultValue: 'com.example.bench_app',
);
const _root = '/data/user/0/$_app/files/xvg-cpu-raster';

/// File recording a validation failure. / 保存验证期间错误的文件。
const _errorFile = '$_root/error.txt';

/// Number of compared CPU/control pairs per sample and size. / 每个样本及尺寸的 CPU 与对照配对数。
const _pairs = 10;

/// Identical observation window for the CPU and spinner-only arms. / CPU 与纯转圈两组使用的等长观测窗口。
const _window = Duration(seconds: 3);

/// Lets Flutter flush batched timing callbacks outside the scored window. / 在计分窗口外等待 Flutter 交付成批帧时序。
const _reportDelay = Duration(milliseconds: 150);

/// Intercepts completed Surface posts in validation only. / 仅在验证应用中观察完成的 Surface 提交。
class _SurfaceObserver extends BaseHandler {
  /// Receives a timestamp just after Rust reports all Surface posts. / 接收 Rust 报告 Surface 提交完成后的时间戳。
  ValueChanged<int>? posted;

  /// Called when a production raster request has been submitted. / 正式预渲染请求提交后调用。
  VoidCallback? submitted;

  /// Most recent physical mapping submitted from the widget. / 组件最近提交的物理像素映射。
  SvgRasterMapping? mapping;

  /// Counts successful replays of cached bitmaps. / 统计成功重投的缓存位图。
  int replays = 0;

  /// Records the UI-side duration of a bridge call. / 记录桥接调用在 UI 线程的耗时。
  ValueChanged<int>? segment;

  /// Counts requests cancelled by the widget. / 统计由组件取消的原生请求。
  int cancellations = 0;

  /// Counts UI-side status reads. / 记录 UI 线程的状态读取次数。
  int polls = 0;

  /// Longest bridge call for a status read in the active window. / 当前窗口内耗时最长的状态读取桥接调用。
  int pollPeakUs = 0;

  /// Measures bridge calls and observes the native job lifecycle. / 测量桥接调用并观察原生作业生命周期。
  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final start = Timeline.now;
    final result = super.executeSync(task);
    final elapsed = Timeline.now - start;
    segment?.call(elapsed);
    switch (task.constMeta.debugName) {
      case 'SvgRasterSource_start':
        mapping = task.argMap['mapping'] as SvgRasterMapping;
        submitted?.call();
      case 'SvgRasterJob_cancel':
        cancellations++;
      case 'SvgRasterJob_poll':
        polls++;
        pollPeakUs = math.max(pollPeakUs, elapsed);
        if (result is SvgRasterDelivery && result.posted) {
          if (result.cacheHit) replays++;
          posted?.call(Timeline.now);
        }
    }
    return result;
  }

  /// Measures asynchronous bridge submissions. / 记录异步桥接任务提交耗时。
  @override
  Future<S> executeNormal<S, E extends Object>(NormalTask<S, E> task) {
    final start = Timeline.now;
    final result = super.executeNormal(task);
    segment?.call(Timeline.now - start);
    return result;
  }
}

/// Loads runtime-only inputs before starting the benchmark. / 在计时开始前读入仅运行时提供的输入。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final observer = _SurfaceObserver();
  try {
    final plan = jsonDecode(
      await File('$_root/plan.json').readAsString(),
    ) as Map<String, dynamic>;
    await RustLib.init(handler: observer);
    if (plan['gpu'] == true) {
      runGpuReview(_root);
      return;
    }
    final sources = <String, String>{
      for (final id
          in (plan['cases'] as List)
              .cast<Map<String, dynamic>>()
              .map((row) => row['id'] as String)
              .toSet())
        id: await File('$_root/$id.svg').readAsString(),
    };
    runApp(_Bench(plan, observer, sources));
  } catch (error, stack) {
    File(_errorFile).writeAsStringSync('$error\n$stack');
    rethrow;
  }
}

/// Runs the production widget alongside a paint-only spinner. / 在只重绘的转圈旁运行正式组件。
class _Bench extends StatefulWidget {
  /// Holds plan entries, the optional Surface observer and input sources. / 保存测试计划、Surface 观察器和图稿源。
  const _Bench(this.plan, this.observer, this.sources);

  /// Runtime plan containing sample ids, sizes, and optional RGBA reference geometry. / 运行时计划，包含样本编号、尺寸及可选参考 RGBA 几何。
  final Map<String, dynamic> plan;

  /// Observer for the production surface completion event. / 正式 Surface 提交完成事件的观察器。
  final _SurfaceObserver observer;

  /// SVG inputs already loaded before window timing. / 窗口计时前已经读入的 SVG。
  final Map<String, String> sources;

  /// Creates the timing and presentation state. / 创建计时及呈现状态。
  @override
  State<_Bench> createState() => _BenchState();
}

/// Collects matched timing windows and verifies raw worker RGBA. / 采集配对计时窗口并核对原生 RGBA。
class _BenchState extends State<_Bench> with SingleTickerProviderStateMixin {
  /// Spinner phase, updated without requesting layout. / 转圈的绘制相位，更新时不请求布局。
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  /// Frame times and spinner tick timestamps for the active window. / 当前窗口的帧时序及转圈时间戳。
  final _frames = <FrameTiming>[];
  final _ticks = <int>[];

  /// Scored rows accumulated as pairs complete. / 按配对完成顺序累计的计分记录。
  final _results = <Map<String, Object?>>[];

  /// Currently mounted sample and its pending Surface post time. / 当前挂载的样本及其 Surface 提交时间。
  Map<String, dynamic>? _art;
  int? _postUs;

  /// Whether the mounted geometry also receives its SVG. / 挂载的同尺寸盒是否绘制 SVG。
  bool _showSvg = true;

  /// Whether the benchmark is currently scoring a window. / 当前是否正在对窗口计分。
  bool _scoring = false;

  /// Tracks taps delivered by the normal Flutter gesture recognizer. / 记录普通 Flutter 手势识别器收到的点击。
  int _taps = 0;

  /// Scrolls the review fixture out of the lazy viewport and back. / 将终审夹具滚出惰性视口后再滚回。
  final _reviewScroll = ScrollController();

  /// Longest UI-side bridge call in the current scoring window. / 当前计分窗口内最长的 UI 线程桥接调用。
  int _uiBridgePeak = 0;

  /// Starts timing after the spinner has mounted. / 转圈挂载后开始计时。
  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_capture);
    _motion
      ..addListener(() {
        if (_scoring) _ticks.add(Timeline.now);
      })
      ..repeat();
    widget.observer.posted = (time) => _postUs ??= time;
    widget.observer.segment = (elapsed) {
      if (_scoring) _uiBridgePeak = math.max(_uiBridgePeak, elapsed);
    };
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  /// Records engine build and raster timing batches. / 记录引擎成批提交的构建及光栅线程时序。
  void _capture(List<FrameTiming> timings) => _frames.addAll(timings);

  /// Measures each matched pair, then performs worker-pixel comparison. / 采集每对样本，然后核对工作线程像素。
  Future<void> _run() async {
    try {
      final cases = (widget.plan['cases'] as List).cast<Map<String, dynamic>>();
      if (widget.plan['checks'] == true) {
        await _exerciseReviewChecks(cases.first);
        return;
      }
      if (widget.plan['lifecycle'] == true) {
        await _exerciseLifecycle(cases.first);
        return;
      }
      for (final row in cases) {
        await _trial(row, true);
        for (var pair = 0; pair < _pairs; pair++) {
          final first = pair.isEven;
          final a = await _trial(row, first);
          final b = await _trial(row, !first);
          _results.add({
            'id': row['id'],
            'dp': row['dp'],
            'pair': pair + 1,
            'cpu': first ? a : b,
            'control': first ? b : a,
          });
          _write('progress.json', _results);
        }
      }
      final pixels = <Map<String, Object?>>[];
      for (final row in cases) {
        pixels.add(await _verifyPixels(row));
      }
      _motion.stop();
      final idle = {
        'svg': await _idle(cases.first, true),
        'control': await _idle(cases.first, false),
      };
      _write('results.json', {
        'pairs': _results,
        'pixels': pixels,
        'idle': idle,
      });
    } catch (error, stack) {
      File(_errorFile).writeAsStringSync('$error\n$stack');
    }
  }

  /// Counts idle frames and polls in a settled scene with or without SVG. / 统计稳定场景有图或空白时的空闲帧与轮询次数。
  Future<Map<String, int>> _idle(Map<String, dynamic> row, bool showSvg) async {
    final posted = Completer<void>();
    final previous = widget.observer.posted;
    widget.observer.posted = (_) {
      if (!posted.isCompleted) posted.complete();
    };
    try {
      setState(() {
        _art = row;
        _showSvg = showSvg;
      });
      if (showSvg) await posted.future.timeout(_window);
      await SchedulerBinding.instance.endOfFrame;
      await Future<void>.delayed(_reportDelay);
      _frames.clear();
      final start = Timeline.now;
      final polls = widget.observer.polls;
      await Future<void>.delayed(_window + _reportDelay);
      final end = start + _window.inMicroseconds;
      return {
        'frames': _frames.where((frame) {
          final build = frame.timestampInMicroseconds(FramePhase.buildStart);
          return build >= start && build < end;
        }).length,
        'polls': widget.observer.polls - polls,
      };
    } finally {
      widget.observer.posted = previous;
    }
  }

  /// Exercises cancellation on unmount and leaves a ready texture mounted for ADB lifecycle checks. / 验证卸载取消，再保留已就绪纹理供 ADB 测试生命周期。
  Future<void> _exerciseLifecycle(Map<String, dynamic> row) async {
    final submitted = Completer<void>();
    widget.observer.submitted = submitted.complete;
    setState(() => _art = row);
    await submitted.future.timeout(_window);
    widget.observer.submitted = null;
    setState(() => _art = null);
    await Future<void>.delayed(_reportDelay);
    var posts = 0;
    widget.observer.posted = (_) => _write('lifecycle.json', {
      'posted': ++posts,
      'cancellations': widget.observer.cancellations,
    });
    setState(() => _art = row);
  }

  /// Mounts, scrolls away and revisits the same source with a real gesture target. / 挂载、滚出并回访同一源，同时提供真实手势目标。
  Future<void> _exerciseReviewChecks(Map<String, dynamic> row) async {
    setState(() => _art = row);
    await SchedulerBinding.instance.endOfFrame;
    for (var visit = 0; visit < 2; visit++) {
      final frame = Completer<void>();
      widget.observer.posted = (_) {
        if (!frame.isCompleted) frame.complete();
      };
      await frame.future.timeout(_window);
      if (visit == 0) {
        if (widget.plan['scroll'] == true) {
          _reviewScroll.jumpTo(_reviewScroll.position.maxScrollExtent);
          await SchedulerBinding.instance.endOfFrame;
          _reviewScroll.jumpTo(0);
        } else {
          setState(() => _art = null);
          await SchedulerBinding.instance.endOfFrame;
          setState(() => _art = row);
        }
        await SchedulerBinding.instance.endOfFrame;
      }
    }
    final mapping = widget.observer.mapping!;
    _write('review-checks.json', {
      'replays': widget.observer.replays,
      'width': mapping.width,
      'height': mapping.height,
      'bytes': mapping.width * mapping.height * xvgRasterBytesPerPixel,
      'densityScale':
          mapping.width /
          ((row['dp'] as int) * View.of(context).devicePixelRatio),
    });
  }

  /// Scores an interval while mounting the sample or an equal-size blank. / 在挂载样本或同尺寸空白盒时为等长窗口计分。
  Future<Map<String, Object?>> _trial(
    Map<String, dynamic> row,
    bool cpu,
  ) async {
    setState(() => _art = null);
    RustXvgPictureCache.instance.clear();
    trimSvgRasterMemory();
    await Future<void>.delayed(_reportDelay);
    _frames.clear();
    _ticks.clear();
    _postUs = null;
    _uiBridgePeak = 0;
    final pollsBefore = widget.observer.polls;
    widget.observer.pollPeakUs = 0;
    final refresh = View.of(context).display.refreshRate;
    final start = Timeline.now;
    _scoring = true;
    setState(() {
      _art = row;
      _showSvg = cpu;
    });
    await Future<void>.delayed(_window);
    final end = Timeline.now;
    _scoring = false;
    await Future<void>.delayed(_reportDelay);
    final window = _frames.where((frame) {
      final build = frame.timestampInMicroseconds(FramePhase.buildStart);
      return build >= start && build <= end;
    });
    final peak = window.fold<int>(
      0,
      (value, frame) => math.max(value, frame.buildDuration.inMicroseconds),
    );
    final step = Duration.microsecondsPerSecond / refresh;
    var gaps = 0;
    for (var i = 1; i < _ticks.length; i++) {
      final delta = _ticks[i] - _ticks[i - 1];
      if (delta > step * 1.5) gaps += math.max(1, (delta / step).round() - 1);
    }
    final postUs = _postUs;
    final firstFrame = postUs == null
        ? null
        : window
              .where(
                (frame) =>
                    frame.timestampInMicroseconds(FramePhase.buildStart) >=
                    postUs,
              )
              .firstOrNull;
    return {
      'uiMaxUs': math.max(peak, _uiBridgePeak),
      'uiFramePeakUs': peak,
      'uiBridgePeakUs': _uiBridgePeak,
      'polls': widget.observer.polls - pollsBefore,
      'pollPeakUs': widget.observer.pollPeakUs,
      'gapSlots': gaps,
      'refreshHz': refresh,
      'firstFrameAfterPostUs': firstFrame == null
          ? null
          : firstFrame.timestampInMicroseconds(FramePhase.rasterFinish) - start,
    };
  }

  /// Compares Rust's full output with the VF2 worker artifact outside timing windows. / 在计时窗口之外比对 Rust 完整输出与 VF2 工作线程存档。
  Future<Map<String, Object?>> _verifyPixels(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    final dp = row['dp'] as int;
    final expected = ZLibCodec().decode(
      File('$_root/$id-$dp.rgba.z').readAsBytesSync(),
    );
    final width = row['referenceWidth'] as int;
    final height = row['referenceHeight'] as int;
    final length = width * height * xvgRasterBytesPerPixel;
    final prepared = await prepareSvgAsync(
      data: widget.sources[id]!,
      minPaths: xvgRasterMinPaths,
      minPoints: xvgRasterMinPoints,
    );
    final source = prepared.source!;
    try {
      final job = source.start(
        mapping: _vf2Mapping(prepared, width, height),
        surfaceBatch: 0,
        bandRows: 0,
        pinRasterThread: false,
      );
      try {
        final wait = Stopwatch()..start();
        var delivery = job.poll();
        while (delivery == null) {
          if (wait.elapsed > _window) {
            throw StateError('Reference raster did not finish');
          }
          await Future<void>.delayed(_reportDelay);
          delivery = job.poll();
        }
        if (!delivery.ready) {
          throw StateError('Reference raster was not ready');
        }
        final pixels = job.claim()!;
        try {
          final bytes = xvgRasterBytes(pixels.address(), 0, length);
          var unequal = 0;
          if (length == expected.length) {
            for (var index = 0; index < length; index++) {
              if (bytes[index] != expected[index]) unequal++;
            }
          }
          return {
            'id': id,
            'dp': dp,
            'bytes': length,
            'expectedBytes': expected.length,
            'differentBytes': unequal,
          };
        } finally {
          pixels.dispose();
        }
      } finally {
        job.dispose();
      }
    } finally {
      source.dispose();
    }
  }

  /// Saves incremental evidence in app-scoped storage. / 在应用专属目录保存增量结果。
  void _write(String name, Object payload) =>
      File('$_root/$name').writeAsStringSync(jsonEncode(payload), flush: true);

  /// Releases the timing subscription and spinner. / 释放帧时序订阅及转圈。
  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_capture);
    widget.observer.posted = null;
    widget.observer.segment = null;
    widget.observer.submitted = null;
    _reviewScroll.dispose();
    _motion.dispose();
    super.dispose();
  }

  /// Maintains a fixed spinner and mounts each sample through the public API. / 保持转圈位置固定，通过公开 API 挂载各样本。
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: ColoredBox(
      color: const Color(0xffeeeeee),
      child: Stack(
        children: [
          if (_art case final row?)
            if (widget.plan['scroll'] == true)
              ListView.builder(
                controller: _reviewScroll,
                itemCount: 18,
                itemExtent: (row['height'] as num).toDouble(),
                itemBuilder: (context, index) => index == 0
                    ? Center(
                        child: SizedBox(
                          width: (row['dp'] as int).toDouble(),
                          child: _sampleWidget(row),
                        ),
                      )
                    : const SizedBox.expand(),
              )
            else
              OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: SizedBox(
                  width: (row['dp'] as int).toDouble(),
                  height: (row['height'] as num).toDouble(),
                  child: _showSvg ? _sampleWidget(row) : null,
                ),
              ),
          Align(
            alignment: Alignment.bottomRight,
            child: RepaintBoundary(
              child: CustomPaint(
                size: const Size.square(32),
                painter: _Spinner(_motion),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  /// Builds the gesture target and its public SVG widget. / 构建手势目标及其公开 SVG 组件。
  Widget _sampleWidget(Map<String, dynamic> row) => GestureDetector(
    onTap: widget.plan['checks'] == true
        ? () => _write('taps.json', ++_taps)
        : null,
    child: StaticXvg(
      widget.sources[row['id']]!,
      errorBuilder: (_, error, stack) {
        File(_errorFile).writeAsStringSync('$error\n$stack');
        return const SizedBox.shrink();
      },
    ),
  );
}

/// Reconstructs the historical float32 transform for byte-for-byte comparison. / 重建历史 float32 变换作逐字节对照。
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

/// Draws the same rotating arc in each arm without rebuilding widgets. / 两个对照组都绘制同样的转圈且无需重建组件。
class _Spinner extends CustomPainter {
  /// Repaints directly from the animation phase. / 动画相位变化时直接重绘。
  _Spinner(this.phase) : super(repaint: phase);

  /// Current phase in one full rotation. / 一整圈内的当前相位。
  final Animation<double> phase;

  /// Draws one contrasting arc. / 绘制高对比度圆弧。
  @override
  void paint(Canvas canvas, Size size) => canvas.drawArc(
    (Offset.zero & size).deflate(3),
    phase.value * math.pi * 2,
    math.pi * 1.25,
    false,
    Paint()
      ..color = const Color(0xff202020)
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke,
  );

  /// Reuses the animation listener when the parent rebuilds. / 父组件重建时复用动画监听。
  @override
  bool shouldRepaint(_Spinner oldDelegate) => phase != oldDelegate.phase;
}
