import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:xvg/src/xvg_raster_cache.dart';
import 'package:xvg/xvg.dart';

import 'mdi_icons_1000.dart';

/// Sample size and spacing inside the screen crop. / 屏幕采样区中的样本尺寸和间距。
const _edge = 112.0;

/// The effect reference covers overlapping shapes at one shared clip edge. / 效果样本在同一裁剪边缘叠画多个形状。
const _effect = '''
<svg xmlns="http://www.w3.org/2000/svg" width="56" height="56">
  <defs>
    <clipPath id="c"><circle cx="28" cy="28" r="22.3"/></clipPath>
    <mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="56" height="56">
      <rect width="56" height="56" fill="white"/>
    </mask>
  </defs>
  <g clip-path="url(#c)" mask="url(#m)">
    <rect width="56" height="56" fill="#e1312b"/>
    <rect width="56" height="56" fill="#307fde"/>
  </g>
</svg>
''';

/// Runs the shared profile workload in the temporary validation app. / 在临时验证 App 中运行前后共用的 profile 负载。
void runGpuReview(String root) => runApp(_GpuReview(root));

/// Hosts one visible GPU sample at a time. / 每次展示一个可见的 GPU 样本。
class _GpuReview extends StatefulWidget {
  /// Uses app-scoped storage for the capture handoff. / 使用应用范围存储交接截图。
  const _GpuReview(this.root);

  /// Directory used by the ADB runner. / ADB 脚本使用的目录。
  final String root;

  /// Creates the frame observer. / 创建帧观察器。
  @override
  State<_GpuReview> createState() => _GpuReviewState();
}

/// Collects screen frames and reports the crop matching the mounted sample. / 采集屏幕帧并报告对应样本的截图范围。
class _GpuReviewState extends State<_GpuReview>
    with SingleTickerProviderStateMixin {
  /// Corpus indices and one synthetic effect case. / 语料序号及一个合成效果用例。
  static const _indexes = [0, 11, 41];

  /// Number of timed vsyncs per sample. / 每个样本计时的垂直同步次数。
  static const _frames = 120;

  /// Timing records from the profile engine. / profile 引擎交付的时序。
  final _timings = <FrameTiming>[];

  /// Local box used to compute the physical screenshot crop. / 计算物理截图裁切区域的布局盒。
  final _box = GlobalKey();

  /// Drives retained composition during the timing window. / 在计时窗口驱动保留合成。
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  /// Active case selected by the on-device runner. / 真机脚本选择的当前用例。
  late final int _index = int.parse(
    File('${widget.root}/gpu-case.txt').readAsStringSync(),
  );

  /// Starts measuring after the sample has been mounted. / 样本挂载后开始采样。
  @override
  void initState() {
    super.initState();
    debugXvgRasterCacheOverride = _index < _indexes.length
        ? XvgRasterCacheOverride.automaticGpu
        : XvgRasterCacheOverride.enabled;
    SchedulerBinding.instance.addTimingsCallback(_collect);
    SchedulerBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  /// Collects actual build and raster durations. / 采集实际构建及光栅耗时。
  void _collect(List<FrameTiming> samples) => _timings.addAll(samples);

  /// Saves a crop and timings after allowing the last frame to reach the screen. / 等最后一帧到达屏幕后保存裁切范围和时序。
  Future<void> _run() async {
    try {
      _motion.repeat();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      _timings.clear();
      final refresh = View.of(context).display.refreshRate;
      await Future<void>.delayed(
        Duration(milliseconds: (_frames * 1000 / refresh).ceil()),
      );
      _motion.stop();
      _motion.value = 0;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      final render = _box.currentContext!.findRenderObject()! as RenderBox;
      final start = render.localToGlobal(Offset.zero);
      final dpr = View.of(context).devicePixelRatio;
      final result = {
        'index': _index,
        'crop': [
          (start.dx * dpr).round(),
          (start.dy * dpr).round(),
          (_edge * dpr).round(),
        ],
        'tiles': XvgRasterCache.tileCount,
        'frames': [
          for (final frame in _timings)
            [
              frame.buildDuration.inMicroseconds,
              frame.rasterDuration.inMicroseconds,
            ],
        ],
      };
      File('${widget.root}/gpu-result.json')
          .writeAsStringSync(jsonEncode(result), flush: true);
    } catch (error, stack) {
      File('${widget.root}/error.txt').writeAsStringSync('$error\n$stack');
    }
  }

  /// Releases the observer and the animation clock. / 释放观察器和动画时钟。
  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_collect);
    _motion.dispose();
    super.dispose();
  }

  /// Presents the artwork on a stable, solid background. / 在稳定的实色背景上展示插画。
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: ColoredBox(
      color: const Color(0xfffafafa),
      child: Center(
        child: SizedBox.square(
          key: _box,
          dimension: _edge,
          child: AnimatedBuilder(
            animation: _motion,
            child: StaticXvg(
              _index < _indexes.length
                  ? mdiIcons1000[_indexes[_index]]
                  : _effect,
              pixelSnap: XvgPixelSnap.never,
              theme: const XvgTheme(currentColor: Color(0xff4060c0)),
            ),
            builder: (context, child) => Transform.translate(
              offset: Offset(math.sin(_motion.value * 2 * math.pi) / 2, 0),
              child: child,
            ),
          ),
        ),
      ),
    ),
  );
}
