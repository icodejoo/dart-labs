import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:xvg/src/rust/api/raster.dart';
import 'package:xvg/src/xvg_raster_cache.dart';
import 'package:xvg/xvg.dart';

/// The temporary application's package id and scoped input directory. / 临时应用的包名及其专用输入目录。
const _app = String.fromEnvironment(
  'XVG_RASTER_APPLICATION_ID',
  defaultValue: 'com.example.bench_app',
);
const _root = '/data/user/0/$_app/files/xvg-threshold';

/// File recording a fatal benchmark error; the driver aborts when it exists. / 记录致命错误的文件，出现即由驱动脚本中止。
const _errorFile = '$_root/error.txt';

/// File accumulating routing-assertion failures without aborting the run. / 累积路径断言失败的文件，不中止测试。
const _assertFile = '$_root/assert.txt';

/// Incremental results, kept across process restarts for resuming. / 增量结果，跨进程重启保留以便续跑。
const _progressFile = '$_root/progress.json';

/// Final results written once every group is complete. / 所有组完成后写入的最终结果。
const _resultsFile = '$_root/results.json';

/// Gate value that sends every source to the GPU path. / 让所有源都走 GPU 路径的门槛值。
const _gpuGate = 1 << 30;

/// Gate value that sends every supported source to the CPU prerender path; zero would mean vector-only in Rust. / 让所有受支持的源都走 CPU 预渲染的门槛值；Rust 中 0 表示仅向量，所以取 1（任意一条可见路径即达标）。
const _cpuGate = 1;

/// Arm names used in plans, results and assertions. / 计划、结果和断言中使用的臂名称。
const _gpu = 'gpu';
const _cpu = 'cpu';
const _control = 'control';
const _stagingA = 'stagingA';
const _stagingB = 'stagingB';

/// Default UTF-16 staging thresholds for the two staging arms. / 暂存实验两臂默认使用的 UTF-16 码元门槛。
const _defaultStagingA = 512 << 10;
const _defaultStagingB = 16 << 10;

/// Arm orders; the first three are rotations, the rest the mirrored ones. / 臂顺序，前三个为轮换，其余为镜像顺序。
const _orders = [
  [_gpu, _cpu, _control],
  [_cpu, _control, _gpu],
  [_control, _gpu, _cpu],
  [_gpu, _control, _cpu],
  [_cpu, _gpu, _control],
  [_control, _cpu, _gpu],
];

/// Default observation window for every arm; a plan may shorten it via `windowMs`. / 每个臂默认的等长观测窗口，plan 可用 `windowMs` 缩短。
const _defaultWindowMs = 3000;

/// Lets Flutter flush batched timing callbacks outside the scored window. / 在计分窗口外等待 Flutter 交付成批帧时序。
const _reportDelay = Duration(milliseconds: 150);

/// Main-thread limits in microseconds: one 60 Hz frame and one 90 Hz frame. / 主线程耗时界限（微秒）：60 Hz 与 90 Hz 的一帧。
const _limit60HzUs = 16667;
const _limit90HzUs = 11111;

/// Intercepts bridge calls in the benchmark only. / 仅在基准应用中拦截桥接调用。
class _Observer extends BaseHandler {
  /// Counts production raster requests submitted since the last reset. / 统计上次重置以来提交的正式预渲染请求数。
  int submitted = 0;

  /// Receives a timestamp just after Rust reports all Surface posts. / 接收 Rust 报告 Surface 提交完成后的时间戳。
  ValueChanged<int>? posted;

  /// Receives the UI-side duration of every synchronous or asynchronous bridge call. / 接收每次桥接调用在 UI 线程的耗时。
  ValueChanged<int>? segment;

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
        submitted++;
      case 'SvgRasterJob_poll':
        polls++;
        pollPeakUs = math.max(pollPeakUs, elapsed);
        if (result is SvgRasterDelivery && result.posted) {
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

/// Applies [value] to both routing thresholds. The build script replaces the marker in its bench copy, where the package's thresholds are mutable. / 把两个分流门槛都设为 [value]；构建脚本在其副本里替换标记，副本中的门槛是可写变量。
void _setGate(int value) {
  // XVG_GATE_SETTER
  if (xvgRasterMinPaths != value || xvgRasterMinPoints != value) {
    throw StateError(
      'Routing gate is not writable: build the APK with build.ps1',
    );
  }
}

/// Reads cumulative widget staging calls, first applying [threshold] when given. / 读取组件冷加载的累计暂存次数，传入 [threshold] 时先设置暂存门槛。
int _stagingCalls([int? threshold]) =>
    /* XVG_STAGING_PROBE */
    throw StateError('Build the staging APK with build.ps1');

/// Loads runtime-only inputs before starting the benchmark. / 在计时开始前读入仅运行时提供的输入。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final observer = _Observer();
  try {
    final plan = jsonDecode(
      await File('$_root/plan.json').readAsString(),
    ) as Map<String, dynamic>;
    await RustLib.init(handler: observer);
    final sources = <String, String>{
      for (final id
          in (plan['rows'] as List)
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

/// Hosts the SVG under test next to a paint-only spinner. / 在只重绘的转圈旁承载被测 SVG。
class _Bench extends StatefulWidget {
  /// Holds the plan, the bridge observer and the SVG inputs. / 保存测试计划、桥接观察器和 SVG 输入。
  const _Bench(this.plan, this.observer, this.sources);

  /// Runtime plan with the sample rows, the group count and the run id. / 运行时计划，含样本行、组数及运行编号。
  final Map<String, dynamic> plan;

  /// Observer for raster requests, polls and bridge timing. / 预渲染请求、轮询及桥接耗时的观察器。
  final _Observer observer;

  /// SVG inputs already loaded before window timing. / 窗口计时前已经读入的 SVG。
  final Map<String, String> sources;

  /// Creates the timing and presentation state. / 创建计时及呈现状态。
  @override
  State<_Bench> createState() => _BenchState();
}

/// Runs two experiment arms and a spinner-only control in rotating order. / 按轮换顺序运行并记录两条实验臂和纯转圈对照臂。
class _BenchState extends State<_Bench> with SingleTickerProviderStateMixin {
  /// Spinner phase, updated without requesting layout. / 转圈的绘制相位，更新时不请求布局。
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  /// Frame timings of the active window. / 当前窗口的帧时序。
  final _frames = <FrameTiming>[];

  /// Whether this plan varies the staging threshold. / 确定本轮计划是否切换暂存门槛。
  late final _stagingMode = switch (widget.plan['mode']) {
    null || 'gate' => false,
    'staging' => true,
    final mode => throw FormatException('Unknown benchmark mode: $mode'),
  };

  /// UTF-8 size of each source, computed outside scored windows. / 在采样窗口外为每个源计算一次 UTF-8 字节数。
  late final _sourceBytes = widget.sources.map(
    (id, source) => MapEntry(id, utf8.encode(source).length),
  );

  /// Identical observation window for every arm. / 每个臂使用的等长观测窗口。
  late final _window = Duration(
    milliseconds: widget.plan['windowMs'] as int? ?? _defaultWindowMs,
  );

  /// Spinner tick timestamps of the active window. / 当前窗口的转圈时间戳。
  final _ticks = <int>[];

  /// Finished groups, in completion order. / 按完成顺序保存的已完成组。
  final _groups = <Map<String, Object?>>[];

  /// Identifies the box that holds the SVG under test. / 标识承载被测 SVG 的盒子。
  final _boxKey = GlobalKey();

  /// Row currently mounted, or null. / 当前挂载的行，没有则为 null。
  Map<String, dynamic>? _row;

  /// Whether the mounted box also receives the SVG. / 挂载的盒子是否绘制 SVG。
  bool _showSvg = true;

  /// Whether a window is currently being scored. / 当前是否正在对窗口计分。
  bool _scoring = false;

  /// Surface post time of the CPU arm, if it happened. / CPU 臂的 Surface 提交时间，未发生则为 null。
  int? _postUs;

  /// Time of the first post-frame check that found the GPU picture painted. / 首次在帧后检查中发现 GPU 图形已绘制的时刻。
  int? _paintedUs;

  /// Longest bridge call in the active window. / 当前窗口内最长的桥接调用。
  int _bridgePeakUs = 0;

  /// Bridge calls above the 60 Hz and 90 Hz limits in the active window. / 当前窗口内超过 60 Hz 与 90 Hz 界限的桥接调用数。
  int _bridgeOver60 = 0;
  int _bridgeOver90 = 0;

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
      if (!_scoring) return;
      _bridgePeakUs = math.max(_bridgePeakUs, elapsed);
      if (elapsed > _limit60HzUs) _bridgeOver60++;
      if (elapsed > _limit90HzUs) _bridgeOver90++;
    };
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  /// Records engine build and raster timing batches. / 记录引擎成批提交的构建及光栅线程时序。
  void _capture(List<FrameTiming> timings) => _frames.addAll(timings);

  /// Runs every unfinished group, resuming from the saved progress. / 从已保存的进度续跑，运行所有未完成的组。
  Future<void> _run() async {
    try {
      final firstArm = _stagingMode ? _stagingA : _gpu;
      final secondArm = _stagingMode ? _stagingB : _cpu;
      final rows = (widget.plan['rows'] as List).cast<Map<String, dynamic>>();
      final triplets = widget.plan['triplets'] as int;
      final runId = widget.plan['runId'];
      final saved = File(_progressFile);
      if (saved.existsSync()) {
        final progress =
            jsonDecode(saved.readAsStringSync()) as Map<String, dynamic>;
        if (progress['runId'] == runId) {
          _groups.addAll((progress['groups'] as List).cast());
        }
      }
      final done = {
        for (final group in _groups)
          '${group['id']}|${group['dp']}|${group['group']}',
      };
      for (final row in rows) {
        final pending = [
          for (var group = 0; group < triplets; group++)
            if (!done.contains('${row['id']}|${row['dp']}|$group')) group,
        ];
        if (pending.isEmpty) continue;
        await _trial(row, firstArm);
        await _trial(row, secondArm);
        for (final group in pending) {
          final order = [
            for (final arm in _orders[group % _orders.length])
              switch (arm) {
                _gpu => firstArm,
                _cpu => secondArm,
                _ => _control,
              },
          ];
          final arms = <String, Object?>{};
          for (final arm in order) {
            arms[arm] = await _trial(row, arm);
          }
          _groups.add({
            'id': row['id'],
            'dp': row['dp'],
            'group': group,
            'order': order,
            'arms': arms,
          });
          _write(_progressFile, {'runId': runId, 'groups': _groups});
        }
      }
      _motion.stop();
      _write(_resultsFile, {'runId': runId, 'groups': _groups});
    } catch (error, stack) {
      File(_errorFile).writeAsStringSync('$error\n$stack');
    }
  }

  /// Finds a GPU picture in the SVG box, including vector fallback under production gates. / 在 SVG 盒内查找 GPU Picture，包括正式分流门槛下的向量回退。
  bool _pictureMounted() {
    var found = false;
    void visit(Element element) {
      if (found) return;
      final object = element.renderObject;
      if ((object is RenderCustomPaint && object.painter != null) ||
          (_stagingMode && element.widget is XvgRasterPaint)) {
        found = true;
        return;
      }
      element.visitChildren(visit);
    }

    _boxKey.currentContext?.visitChildElements(visit);
    return found;
  }

  /// Checks each drawn frame until the GPU picture or a staging CPU Surface post appears. / 逐帧判断 GPU 图形是否上屏，直到看到图形或 staging 的 CPU Surface 提交。
  void _probe() {
    if (!_scoring || (_stagingMode && _postUs != null)) return;
    if (_paintedUs == null && _pictureMounted()) _paintedUs = Timeline.now;
    if (_paintedUs == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _probe());
    }
  }

  /// Scores one window for [arm] from a cold cache and checks the route actually taken. / 从冷缓存起为 [arm] 计分一个窗口，并核对实际走的路径。
  ///
  /// First display: the CPU arm uses the first frame that builds after Rust reports the Surface post.
  /// The GPU arm has no post callback, so a post-frame probe finds the first frame after whose draw a
  /// painted CustomPaint exists under the box; the display frame is the last frame whose build started
  /// before that probe. Both are reported as that frame's rasterFinish minus the mount time.
  /// 首显判定：CPU 臂取 Rust 报告 Surface 提交后第一个开始构建的帧；GPU 臂没有提交回调，改用帧后探针找到盒内已有绘制过的 CustomPaint 的首个帧，
  /// 显示帧即在该探针之前最后一个开始构建的帧；两者都以该帧 rasterFinish 减去挂载时刻上报。
  Future<Map<String, Object?>> _trial(
    Map<String, dynamic> row,
    String arm,
  ) async {
    final threshold = switch (arm) {
      _stagingA => widget.plan['stagingABytes'] as int? ?? _defaultStagingA,
      _stagingB => widget.plan['stagingBBytes'] as int? ?? _defaultStagingB,
      _ => null,
    };
    final sourceBytes = _stagingMode ? _sourceBytes[row['id']]! : null;
    final sourceCodeUnits = _stagingMode
        ? widget.sources[row['id']]!.length
        : null;
    setState(() => _row = null);
    await SchedulerBinding.instance.endOfFrame;
    RustXvgPictureCache.instance.clear();
    trimSvgRasterMemory();
    if (!_stagingMode) {
      _setGate(arm == _cpu ? _cpuGate : _gpuGate);
    } else if (threshold != null) {
      _stagingCalls(threshold);
    }
    await Future<void>.delayed(_reportDelay);
    _frames.clear();
    _ticks.clear();
    _postUs = null;
    _paintedUs = null;
    _bridgePeakUs = 0;
    _bridgeOver60 = 0;
    _bridgeOver90 = 0;
    final submitted = widget.observer.submitted;
    final polls = widget.observer.polls;
    final stagingCalls = _stagingMode ? _stagingCalls() : 0;
    widget.observer.pollPeakUs = 0;
    if (!mounted) throw StateError('Benchmark page was unmounted');
    final refresh = View.of(context).display.refreshRate;
    final start = Timeline.now;
    _scoring = true;
    setState(() {
      _row = row;
      _showSvg = arm != _control;
    });
    if (arm == _gpu || threshold != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _probe());
    }
    await Future<void>.delayed(_window);
    final end = Timeline.now;
    _scoring = false;
    await Future<void>.delayed(_reportDelay);
    final window = _frames.where((frame) {
      final build = frame.timestampInMicroseconds(FramePhase.buildStart);
      return build >= start && build <= end;
    }).toList();
    final peak = window.fold<int>(
      0,
      (value, frame) => math.max(value, frame.buildDuration.inMicroseconds),
    );
    final step = Duration.microsecondsPerSecond / refresh;
    var gaps = 0;
    // UI work outside frame phases (async decode/record) only shows up as spinner stalls. / 帧阶段之外的 UI 工作（异步解码、录制）只体现为转圈停顿。
    var tickGapMax = 0;
    for (var i = 1; i < _ticks.length; i++) {
      final delta = _ticks[i] - _ticks[i - 1];
      tickGapMax = math.max(tickGapMax, delta);
      if (delta > step * 1.5) gaps += math.max(1, (delta / step).round() - 1);
    }
    final requests = widget.observer.submitted - submitted;
    final statusReads = widget.observer.polls - polls;
    final actual = switch ((_paintedUs, requests)) {
      (int(), _) => _gpu,
      (_, > 0) => _cpu,
      _ => null,
    };
    final display = _displayFrame(window, threshold == null ? arm : actual);
    final staged = _stagingMode && _stagingCalls() != stagingCalls;
    final shouldStage = threshold != null && sourceCodeUnits! >= threshold;
    final note = staged != shouldStage
        ? '$arm arm: sourceCodeUnits=$sourceCodeUnits threshold=$threshold staged=$staged'
        : switch (arm) {
            _cpu when requests < 1 || _postUs == null =>
              'cpu arm: requests=$requests posted=${_postUs != null}',
            _gpu when requests != 0 || statusReads != 0 || _paintedUs == null =>
              'gpu arm: requests=$requests polls=$statusReads painted=${_paintedUs != null}',
            _control when requests != 0 || statusReads != 0 =>
              'control arm: requests=$requests polls=$statusReads',
            _ => null,
          };
    if (note != null) {
      File(_assertFile).writeAsStringSync(
        '${row['id']} ${row['dp']} $note\n',
        mode: FileMode.append,
      );
    }
    return {
      'uiMaxUs': math.max(peak, _bridgePeakUs),
      'uiFramePeakUs': peak,
      'uiBridgePeakUs': _bridgePeakUs,
      'framesOver16Ms': window
          .where((f) => f.buildDuration.inMicroseconds > _limit60HzUs)
          .length,
      'framesOver11Ms': window
          .where((f) => f.buildDuration.inMicroseconds > _limit90HzUs)
          .length,
      'bridgeOver16Ms': _bridgeOver60,
      'bridgeOver11Ms': _bridgeOver90,
      'gapSlots': gaps,
      'tickGapMaxUs': tickGapMax,
      'refreshHz': refresh,
      'requests': requests,
      'polls': statusReads,
      'pathOk': note == null,
      'pathNote': note,
      'firstDisplayUs': display == null
          ? null
          : display.timestampInMicroseconds(FramePhase.rasterFinish) - start,
      if (_stagingMode) ...{
        'sourceBytes': sourceBytes,
        'sourceCodeUnits': sourceCodeUnits,
        'stagedNativeInput': staged,
        'actual': actual,
      },
    };
  }

  /// Picks the first-display frame for [route], or null when none. / 选出 [route] 对应的首显帧，没有则为 null。
  FrameTiming? _displayFrame(List<FrameTiming> window, String? route) {
    int build(FrameTiming frame) =>
        frame.timestampInMicroseconds(FramePhase.buildStart);
    if (route == _cpu) {
      final post = _postUs;
      if (post == null) return null;
      return window.where((frame) => build(frame) >= post).firstOrNull;
    }
    final painted = _paintedUs;
    if (route != _gpu || painted == null) return null;
    final before = window.where((frame) => build(frame) <= painted).toList();
    if (before.isEmpty) return null;
    return before.reduce((a, b) => build(a) >= build(b) ? a : b);
  }

  /// Saves incremental evidence in app-scoped storage. / 在应用专属目录保存增量结果。
  void _write(String path, Object payload) =>
      File(path).writeAsStringSync(jsonEncode(payload), flush: true);

  /// Releases the timing subscription and spinner. / 释放帧时序订阅及转圈。
  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_capture);
    widget.observer.posted = null;
    widget.observer.segment = null;
    _motion.dispose();
    super.dispose();
  }

  /// Keeps the spinner fixed and mounts the sample through the public API. / 保持转圈位置固定，通过公开 API 挂载样本。
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: ColoredBox(
      color: const Color(0xffeeeeee),
      child: Stack(
        children: [
          if (_row case final row?)
            OverflowBox(
              alignment: Alignment.topCenter,
              maxHeight: double.infinity,
              child: SizedBox(
                key: _boxKey,
                width: (row['dp'] as int).toDouble(),
                height: (row['height'] as num).toDouble(),
                child: _showSvg ? StaticXvg(widget.sources[row['id']]!) : null,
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
}

/// Draws the same rotating arc in each arm without rebuilding widgets. / 每个臂都绘制同样的转圈且无需重建组件。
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
