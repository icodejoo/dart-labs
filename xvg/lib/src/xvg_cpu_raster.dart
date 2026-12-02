import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'pixel_snap_layer.dart';
import 'raster_bytes_stub.dart'
    if (dart.library.ffi) 'raster_bytes_native.dart';
import 'rust/api/raster.dart';
import 'xvg_raster_cache.dart';

/// Scheduling configuration for native SVG prerendering. / 原生 SVG 预渲染调度配置。
abstract final class XvgCpuRaster {
  /// Temporarily restricts Android's Flutter raster thread to faster cores while a CPU raster is loading and presenting. / CPU 位图加载与呈现期间，临时将 Android Flutter 光栅线程限制到较快的核心。
  static bool pinAndroidRasterThread = true;
}

/// Allows a host regression to drive the real texture channel with fake surfaces. / 允许主机回归测试用模拟 Surface 驱动正式纹理通道。
@visibleForTesting
bool? debugXvgRasterAndroidOverride;

/// The requested image dimensions and axis policy. / 请求的图像尺寸与缩放轴策略。
typedef XvgRasterExtent = ({int width, int height, bool stretch});

/// A visible window expressed as viewport fractions with its backing resolution. / 以视口比例表示的可见窗口及其后备像素尺寸。
typedef XvgRasterPlan = ({
  XvgRasterExtent extent,
  Rect window,
  double reduction,
});

/// Holds a cached native source while clients or texture frames need it. / 在缓存、组件或纹理使用期间持有原生源。
class XvgRasterSourceLease {
  /// Takes ownership of a freshly prepared native tree. / 接管新准备的原生树。
  XvgRasterSourceLease(this.source);

  /// Underlying native tree. / 底层原生树。
  final SvgRasterSource source;

  /// Number of active clients. / 活动使用者数量。
  int _clients = 0;

  /// Whether this tree is still owned by the cache. / 树是否仍由缓存持有。
  bool _cached = true;

  /// Recently rejected output plans for this source. / 此源最近被拒绝的输出计划。
  final rejected = <SvgRasterMapping>{};

  /// Keeps the tree alive across a mounted client or a texture frame. / 在组件或纹理使用期间保留树。
  void retain() => _clients++;

  /// Releases an active client. / 释放活动使用者。
  void release() {
    _clients--;
    _disposeIfUnused();
  }

  /// Removes the cache owner after pending future listeners can acquire a lease. / 允许等待者领取租约后移除缓存所有者。
  void evict() {
    _cached = false;
    Timer.run(_disposeIfUnused);
  }

  /// Disposes the native tree once its last owner has gone. / 最后一个所有者离开后释放原生树。
  void _disposeIfUnused() {
    if (!_cached && _clients == 0 && !source.isDisposed) source.dispose();
  }

  /// Remembers a bounded number of failed mappings. / 有界记录无法使用 CPU 的映射。
  void reject(SvgRasterMapping mapping) {
    const limit = 8;
    if (rejected.length == limit) rejected.remove(rejected.first);
    rejected.add(mapping);
  }
}

/// CPU output limit shared with the native renderer. / 与原生渲染器共用的 CPU 输出上限。
const _outputBudget = 24 << 20;

/// Maximum texture axis shared with the native renderer. / 与原生渲染器共用的纹理轴上限。
const _maxSide = 8192;

/// A row range in an image, in physical pixels. / 图像中的物理像素行区间。
typedef XvgRasterBand = ({int top, int rows});

/// Upper byte size of one non-Android texture upload. / 非 Android 单次纹理上传的字节上限。
const _uploadBytes = 256 << 10;

/// Maximum height of an Android surface band. / Android Surface 条带的高度上限。
const _surfaceRows = 1536;

/// Grace period for Android's raster thread to consume posted textures. / Android 光栅线程取走已提交纹理的缓冲时间。
const _presentationGrace = Duration(milliseconds: 300);

/// Splits an image into contiguous bands, including a partial last band. / 将图像切为连续条带，最后一条可不足整带。
Iterable<XvgRasterBand> xvgRasterBands(int height, int maxRows) sync* {
  assert(maxRows > 0);
  for (var top = 0; top < height; top += maxRows) {
    yield (top: top, rows: math.min(maxRows, height - top));
  }
}

/// Returns the largest whole row count within one Flutter upload. / 返回单次 Flutter 上传能放下的最大整行数。
int xvgRasterUploadRows(int width) =>
    math.max(1, _uploadBytes ~/ (width * xvgRasterBytesPerPixel));

/// Checks whether an existing output can cover the new viewport resolution. / 判断已有输出是否能覆盖新的视口分辨率。
bool xvgCpuRasterCanReuse(XvgRasterExtent desired, XvgRasterExtent previous) =>
    desired.stretch == previous.stretch &&
    xvgRasterResolutionReusable(_density(desired), _density(previous));

/// Projects integer pixel dimensions into the shared density comparison. / 将整数像素尺寸转换为共享密度比较的参数。
Offset _density(XvgRasterExtent pixels) =>
    Offset(pixels.width.toDouble(), pixels.height.toDouble());

/// Clips first and then chooses the largest proportional output that fits. / 先裁剪可见窗口，再选择预算允许的最大等比输出。
XvgRasterPlan? xvgPlanRaster(Rect viewport, Rect clip, double sx, double sy) =>
    _planRasterWindow(viewport, viewport.intersect(clip), sx, sy);

/// Plans output for an already clipped window. / 为已裁剪的窗口规划输出。
XvgRasterPlan? _planRasterWindow(
  Rect viewport,
  Rect window,
  double sx,
  double sy,
) {
  final width = window.width * sx;
  final height = window.height * sy;
  if (window.isEmpty ||
      !width.isFinite ||
      !height.isFinite ||
      width <= 0 ||
      height <= 0) {
    return null;
  }
  final pixelBudget = _outputBudget ~/ xvgRasterBytesPerPixel;
  final reduction = math.min(
    1.0,
    math.min(
      _maxSide / math.max(width, height),
      math.sqrt(pixelBudget / width / height),
    ),
  );
  final w = math.max(
    1,
    reduction == 1 ? width.round() : (width * reduction).floor(),
  );
  var h = math.max(
    1,
    reduction == 1 ? height.round() : (height * reduction).floor(),
  );
  // Independent rounding of an exactly fitting window cannot exceed the final byte cap. / 恰好贴合预算的尺寸独立取整后仍须满足字节上限。
  h = math.min(h, pixelBudget ~/ w);
  return (
    extent: (width: w, height: h, stretch: true),
    window: Rect.fromLTWH(
      (window.left - viewport.left) / viewport.width,
      (window.top - viewport.top) / viewport.height,
      window.width / viewport.width,
      window.height / viewport.height,
    ),
    reduction: reduction,
  );
}

/// Maps intrinsic SVG coordinates directly into the visible texture. / 将固有 SVG 坐标直接映射到可见纹理。
SvgRasterMapping _mapping(XvgRasterPlan plan, Size intrinsic) {
  final window = plan.window;
  final width = plan.extent.width;
  final height = plan.extent.height;
  return SvgRasterMapping(
    width: width,
    height: height,
    scaleX: width / (window.width * intrinsic.width),
    scaleY: height / (window.height * intrinsic.height),
    translateX: -window.left * width / window.width,
    translateY: -window.top * height / window.height,
  );
}

/// Checks both the available content window and the resolution ratio. / 同时检查可用内容窗口和分辨率比例。
bool _canReuse(XvgRasterPlan target, XvgRasterPlan existing) =>
    target.window == existing.window &&
    xvgCpuRasterCanReuse(target.extent, existing.extent);

/// Releases cache storage when Flutter reports memory pressure. / Flutter 报告内存紧张时回收缓存。
class _RasterMemoryObserver with WidgetsBindingObserver {
  /// Singleton per UI isolate, including periods without mounted raster widgets. / 每个 UI isolate 保留一个观察者，覆盖无挂载组件的时段。
  static final instance = _RasterMemoryObserver();

  /// Installs the pressure observer once. / 安装一次内存压力观察者。
  _RasterMemoryObserver() {
    WidgetsBinding.instance.addObserver(this);
  }

  /// Reclaims idle native bitmap storage. / 回收空闲原生位图存储。
  @override
  void didHaveMemoryPressure() => trimSvgRasterMemory();
}

/// Presents a Rust raster source in a composition-aware, fixed layout box. / 在感知合成缩放且布局固定的盒内显示 Rust 位图。
class XvgCpuRasterView extends StatefulWidget {
  /// Creates a view for the parsed source and its GPU fallback. / 为解析源及 GPU 回退创建视图。
  const XvgCpuRasterView({
    super.key,
    required this.source,
    required this.preferredSize,
    required this.intrinsicSize,
    required this.fit,
    required this.alignment,
    required this.colorFilter,
    required this.pixelSnap,
    required this.fallback,
  });

  /// Parsed native source reused for every size. / 各尺寸共同使用的原生解析源。
  final XvgRasterSourceLease source;

  /// Requested layout size before applying constraints. / 应用约束前的请求布局尺寸。
  final Size preferredSize;

  /// Intrinsic SVG viewport size. / SVG 固有视口尺寸。
  final Size intrinsicSize;

  /// SVG viewport fitting mode. / SVG 视口适配方式。
  final BoxFit fit;

  /// SVG position in the layout box. / SVG 在布局盒内的位置。
  final Alignment alignment;

  /// Composited recoloring filter. / 用于合成重着色的滤镜。
  final ColorFilter? colorFilter;

  /// Physical edge alignment policy. / 物理边缘对齐策略。
  final XvgPixelSnap pixelSnap;

  /// Supplies a vector widget if rasterization cannot present an image. / 位图无法显示时提供向量组件。
  final Widget Function(BuildContext) fallback;

  /// Creates the raster presentation state. / 创建位图呈现状态。
  @override
  State<XvgCpuRasterView> createState() => _XvgCpuRasterViewState();
}

/// Owns the currently displayed image, replacement and native jobs. / 持有当前图像、替换图像及原生作业。
class _XvgCpuRasterViewState extends State<XvgCpuRasterView>
    with WidgetsBindingObserver {
  /// Notifies the render object of paint-only changes. / 向渲染对象通知纯重绘变动。
  final _RasterPaintState _paint = _RasterPaintState();

  /// Latest physical output requested by the compositor. / 合成器最近请求的物理输出尺寸。
  XvgRasterPlan? _observed;

  /// Resolution candidate that must stabilize before the next render. / 下次渲染前需要停稳的候选分辨率。
  XvgRasterPlan? _candidate;

  /// Quiet-window clock for an out-of-range resolution. / 越界分辨率的稳定窗口计时器。
  Timer? _settle;

  /// Whether a post-frame resize evaluation is pending. / 是否有待执行的帧后尺寸判定。
  bool _observing = false;

  /// Current queued, rendering or uploading request. / 当前排队、光栅化或上传的请求。
  _RasterWork? _work;

  /// Whether a new source is waiting for its first resolution report. / 新源是否在等待首次分辨率报告。
  bool _sourceChanged = false;

  /// Frames whose current platform Surface generation still needs pixels. / 当前平台 Surface 代次仍缺少像素的帧。
  final _replay = <_RasterFrame, int>{};

  /// Whether the document must use its vector fallback. / 当前文档是否需要使用向量回退。
  bool _useFallback = false;

  /// The Android job keeping raster affinity through first presentation. / 将绑核保持至首帧呈现的 Android 作业。
  SvgRasterJob? _presenting;

  /// Releases the presentation lease if frame callbacks stop during pause. / 暂停导致帧回调停止时归还呈现租约。
  Timer? _presentationTimer;

  /// Starts observing lifecycle and native cache pressure. / 开始观察应用生命周期及原生缓存的内存压力。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _RasterMemoryObserver.instance;
  }

  /// Requests a visible frame for pending work when the app resumes. / 应用回到前台时为待完成作业请求可见帧。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _work?.delivery != null) {
      SchedulerBinding.instance.ensureVisualUpdate();
    }
  }

  /// Starts a replacement source while preserving the displayed frame. / 启动新源并保留正在显示的帧。
  @override
  void didUpdateWidget(XvgCpuRasterView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _sourceChanged = true;
      _useFallback = false;
      _settle?.cancel();
      _candidate = null;
      _cancelReplacement();
    }
  }

  /// Releases view-owned resources on unmount. / 卸载时释放视图持有的资源。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settle?.cancel();
    _releasePresentation();
    _work?.cancel();
    _paint.close();
    super.dispose();
  }

  /// Builds a composition-aware box or the same-tree vector fallback. / 构建感知合成的显示盒或同树向量回退。
  @override
  Widget build(BuildContext context) {
    final raster = _RasterBox(
      options: widget,
      paintState: _paint,
      observe: _observe,
      dpr: View.of(context).devicePixelRatio,
    );
    return pixelSnapBoundary(
      mode: widget.pixelSnap,
      hasRisk: true,
      intrinsicSize: widget.intrinsicSize,
      fit: widget.fit,
      alignment: widget.alignment,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          raster,
          if (_useFallback) Positioned.fill(child: widget.fallback(context)),
        ],
      ),
    );
  }

  /// Accepts the latest extent without mutating widgets during composition. / 接收最新尺寸，避免在合成期间改变组件。
  void _observe(XvgRasterPlan pixels) {
    final work = _work;
    final scheduler = SchedulerBinding.instance;
    if (work != null &&
        work.delivery != null &&
        !work.pollScheduled &&
        scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks &&
        _canPoll) {
      work.pollScheduled = true;
      scheduler.addPostFrameCallback((_) => _poll(work));
    }
    if (_observed == pixels && !_sourceChanged) return;
    _observed = pixels;
    if (_observing) return;
    _observing = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _observing = false;
      if (mounted) _selectResolution(_observed!);
    });
  }

  /// Checks whether the foreground app can advance raster work. / 检查前台应用是否能推进位图作业。
  bool get _canPoll {
    final scheduler = SchedulerBinding.instance;
    final lifecycle = scheduler.lifecycleState;
    return scheduler.framesEnabled &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed);
  }

  /// Reads one status after this view participates in a frame. / 当前视图参与一帧合成后读取一次状态。
  void _poll(_RasterWork work) {
    work.pollScheduled = false;
    final delivery = work.delivery;
    if (delivery == null || !_canPoll) return;
    try {
      final job = work.job!;
      final status = job.poll();
      if (status == null) {
        SchedulerBinding.instance.ensureVisualUpdate();
        return;
      }
      if (status.failed) {
        throw StateError(job.takeError() ?? 'SVG raster job failed');
      }
      work.delivery = null;
      delivery.complete(status);
    } catch (error, stack) {
      work.delivery = null;
      delivery.completeError(error, stack);
    }
  }

  /// Displays arrivals immediately and debounces changes outside the reuse range. / 首张就绪立即显示，超出复用范围的变化等停稳再处理。
  void _selectResolution(XvgRasterPlan target) {
    if (_sourceChanged) {
      _sourceChanged = false;
      _start(target);
      return;
    }
    final current = _paint.current;
    final active = _work?.plan ?? _paint.pending?.plan;
    if (current != null &&
        current.source == widget.source &&
        _canReuse(target, current.plan)) {
      _settle?.cancel();
      _candidate = null;
      if (_work?.frame != current && active != null) _cancelReplacement();
      if (_useFallback) setState(() => _useFallback = false);
      _replayMissing();
      return;
    }
    if (active == null && current == null) {
      _start(target);
      return;
    }
    if (active != null && _canReuse(target, active)) {
      _settle?.cancel();
      _candidate = null;
      return;
    }
    final previous = _candidate;
    if (previous != null &&
        previous.window == target.window &&
        xvgRasterSameResolutionCandidate(
          _density(target.extent),
          _density(previous.extent),
        )) {
      return;
    }
    _candidate = target;
    _settle?.cancel();
    _settle = Timer(xvgRasterScaleSettle, () {
      _candidate = null;
      if (!mounted) return;
      final target = _observed!;
      final displayed = _paint.current;
      if (displayed != null &&
          displayed.source == widget.source &&
          _canReuse(target, displayed.plan)) {
        return;
      }
      final running = _work;
      if (running != null &&
          running.source == widget.source &&
          _canReuse(target, running.plan)) {
        return;
      }
      _start(target);
    });
  }

  /// Cancels obsolete replacement work while preserving the displayed bitmap. / 取消过期替换作业，并保留当前位图。
  void _cancelReplacement() {
    _work?.cancel();
    _work = null;
    _paint.setPending(null);
  }

  /// Starts an initial render, resize or Surface recreation. / 启动首次渲染、尺寸更新或 Surface 重建。
  void _start(XvgRasterPlan plan, {_RasterFrame? refresh}) {
    if (refresh == null) _cancelReplacement();
    final source = refresh?.source ?? widget.source;
    final mapping = refresh?.mapping ?? _mapping(plan, widget.intrinsicSize);
    if (refresh == null && source.rejected.contains(mapping)) {
      if (!_useFallback) setState(() => _useFallback = true);
      _replayMissing();
      return;
    }
    final work = _RasterWork(plan, source, mapping, refresh);
    _work = work;
    unawaited(_render(work));
  }

  /// Queues Rust after the early textures have been added to the scene. / 提前挂载的纹理进入场景后再提交 Rust 作业。
  Future<void> _render(_RasterWork work) async {
    final refresh = work.frame;
    final extent = work.plan.extent;
    final android = debugXvgRasterAndroidOverride ?? xvgIsAndroidRasterPlatform;
    SvgRasterJob? job;
    var keepJob = false;
    var retryExpiredLease = false;
    _RasterFrame? frame = refresh;
    int? generation;
    try {
      if (android && frame == null) {
        final rows = math.min(extent.height, _surfaceRows);
        final textures = await _TextureBatch.create(extent, rows);
        frame = _RasterFrame(
          work.plan,
          work.source,
          work.mapping,
          textures: textures,
        );
        work.frame = frame;
        final attachedFrame = frame;
        textures.onAvailable = (generation) =>
            _surfaceAvailable(attachedFrame, generation);
        if (work.cancelled) {
          frame.close();
          return;
        }
        _paint.setPending(frame);
        // Let Flutter attach the fixed texture layers before native posting. / 先让 Flutter 挂载固定纹理图层，再开始原生作业。
        await work.untilFrame();
      }
      if (work.cancelled) return;
      final textures = frame?.textures;
      generation = textures?.generation;
      job = work.source.source.start(
        mapping: work.mapping,
        surfaceBatch: textures?.id ?? 0,
        bandRows: textures?.bandRows ?? 0,
        pinRasterThread: android && XvgCpuRaster.pinAndroidRasterThread,
      );
      work.job = job;
      final completion = work.delivery = Completer<SvgRasterDelivery?>();
      if (_canPoll) SchedulerBinding.instance.ensureVisualUpdate();
      final delivery = await completion.future;
      if (delivery == null || work.cancelled) return;
      final pixels = delivery.ready ? job.claim() : null;
      if (pixels != null) {
        try {
          if (!work.cancelled) frame = await _upload(work, pixels);
        } finally {
          // FRB's native finalizer owns the Rust buffer; deterministic disposal returns the budget here. / FRB 原生终结器持有 Rust 缓冲，此处主动归还预算。
          pixels.dispose();
        }
      } else if (!delivery.posted) {
        if (delivery.ready && !work.cancelled) {
          retryExpiredLease = true;
        }
        return;
      }
      if (work.cancelled) {
        if (pixels != null) frame?.close();
        return;
      }
      if (frame == null) return;
      if (frame.textures?.generation == generation) _replay.remove(frame);
      if (refresh == null || frame == _paint.pending) {
        _paint.present(frame);
        if (_useFallback) setState(() => _useFallback = false);
      } else if (_useFallback &&
          frame.source == widget.source &&
          _observed != null &&
          _canReuse(_observed!, frame.plan)) {
        setState(() => _useFallback = false);
      }
      if (android && XvgCpuRaster.pinAndroidRasterThread) {
        keepJob = true;
        _holdPresentation(job);
      }
    } catch (_) {
      if (!work.cancelled && mounted) {
        if (frame != null && _replay[frame] == generation) {
          _replay.remove(frame);
        }
        if (refresh == null) {
          _paint.setPending(null);
          work.source.reject(work.mapping);
        }
        if (!_useFallback &&
            (refresh == null ||
                (_paint.current == frame && !_replay.containsKey(frame)))) {
          setState(() => _useFallback = true);
        }
      }
    } finally {
      if (!keepJob) job?.dispose();
      work.source.release();
      if (identical(_work, work)) {
        _work = null;
        if (retryExpiredLease && mounted) {
          _start(_observed ?? work.plan);
        } else {
          _replayMissing();
        }
      }
    }
  }

  /// Re-renders the same pixels into a recreated texture batch. / 向重建后的纹理组重新绘制同一规格的像素。
  void _surfaceAvailable(_RasterFrame frame, int generation) {
    if (!mounted || (_paint.pending != frame && _paint.current != frame)) {
      return;
    }
    _replay[frame] = generation;
    _replayMissing();
  }

  /// Reposts a surviving current or pending frame after replacement work settles. / 替换作业结束后重投仍存活的当前或待呈现帧。
  void _replayMissing() {
    if (!mounted || _work != null) return;
    final pending = _paint.pending;
    final current = _paint.current;
    _replay.removeWhere((frame, _) => frame != pending && frame != current);
    final frame = _replay.containsKey(pending)
        ? pending
        : _replay.keys.firstOrNull;
    if (frame != null) {
      _replay.remove(frame);
      _start(frame.plan, refresh: frame);
    }
  }

  /// Releases any previous pin and keeps this one through the next presented frame. / 归还之前的绑核并保留本次至下一帧呈现。
  void _holdPresentation(SvgRasterJob job) {
    _releasePresentation();
    _presenting = job;
    _presentationTimer = Timer(_presentationGrace * 2, _releasePresentation);
    unawaited(
      SchedulerBinding.instance.endOfFrame.then((_) {
        if (_presenting != job) return;
        _presentationTimer?.cancel();
        _presentationTimer = Timer(_presentationGrace, _releasePresentation);
      }),
    );
  }

  /// Restores the lease and disposes its job handle. / 恢复绑核租约并释放作业句柄。
  void _releasePresentation() {
    _presentationTimer?.cancel();
    _presentationTimer = null;
    final job = _presenting;
    _presenting = null;
    job?.presented();
    job?.dispose();
  }

  /// Uploads external RGBA in frame-paced strips and records their assembled picture. / 分帧上传外部 RGBA 条带并录制拼合后的 Picture。
  Future<_RasterFrame?> _upload(
    _RasterWork work,
    SvgRasterPixels pixels,
  ) async {
    final extent = work.plan.extent;
    final rowBytes = extent.width * xvgRasterBytesPerPixel;
    final address = pixels.address();
    final images = <ui.Image>[];
    try {
      for (final band in xvgRasterBands(
        extent.height,
        xvgRasterUploadRows(extent.width),
      )) {
        await XvgRasterUploadGate.instance.next(work);
        if (work.cancelled) return null;
        final raw = xvgRasterBytes(
          address,
          band.top * rowBytes,
          band.rows * rowBytes,
        );
        final buffer = await ui.ImmutableBuffer.fromUint8List(raw);
        try {
          if (work.cancelled) return null;
          final description = ui.ImageDescriptor.raw(
            buffer,
            width: extent.width,
            height: band.rows,
            rowBytes: rowBytes,
            pixelFormat: ui.PixelFormat.rgba8888,
          );
          try {
            final codec = await description.instantiateCodec();
            try {
              images.add((await codec.getNextFrame()).image);
            } finally {
              codec.dispose();
            }
          } finally {
            description.dispose();
          }
        } finally {
          buffer.dispose();
        }
      }
      if (work.cancelled) return null;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final paint = Paint()..filterQuality = FilterQuality.low;
      var top = 0.0;
      for (final image in images) {
        canvas.drawImage(image, Offset(0, top), paint);
        top += image.height;
      }
      return _RasterFrame(
        work.plan,
        work.source,
        work.mapping,
        picture: recorder.endRecording(),
      );
    } finally {
      XvgRasterUploadGate.instance.finish(work);
      for (final image in images) {
        image.dispose();
      }
    }
  }
}

/// Cancellation shared by a native result and its Dart upload work. / 原生结果与 Dart 上传任务共用的取消状态。
class _RasterWork {
  /// Records the exact requested extent. / 记录本次请求的精确尺寸。
  _RasterWork(this.plan, this.source, this.mapping, this.frame) {
    source.retain();
  }

  /// Window and output size of the request. / 请求的窗口和输出尺寸。
  final XvgRasterPlan plan;

  /// Source retained while the asynchronous request is active. / 异步请求活动期间保留的源。
  final XvgRasterSourceLease source;

  /// Native mapping used for this job and for replays. / 此作业及重放使用的原生映射。
  final SvgRasterMapping mapping;

  /// Completes on cancellation even when frames have stopped. / 取消时完成，即使 Flutter 停止出帧。
  final stopped = Completer<void>();

  /// Native task after submission. / 已提交的原生作业。
  SvgRasterJob? job;

  /// Completes after a visible frame reports a result or this work is cancelled. / 可见帧收到结果或作业被取消时完成。
  Completer<SvgRasterDelivery?>? delivery;

  /// Set once a composed frame has scheduled this work's status read. / 当前合成帧已为此作业安排状态读取时置位。
  bool pollScheduled = false;

  /// Texture frame associated with this request, if available. / 此请求对应的纹理帧。
  _RasterFrame? frame;

  /// Indicates whether pending work should be discarded. / 是否应丢弃当前作业。
  bool get cancelled => stopped.isCompleted;

  /// Wakes Dart upload work and cancels the queued native request. / 唤醒 Dart 上传并取消排队的原生请求。
  void cancel() {
    if (cancelled) return;
    stopped.complete();
    delivery?.complete(null);
    delivery = null;
    XvgRasterUploadGate.instance.finish(this);
    job?.cancel();
  }

  /// Waits for the next scene or early cancellation. / 等待下一次合成或提前取消。
  Future<void> untilFrame() =>
      Future.any([SchedulerBinding.instance.endOfFrame, stopped.future]);
}

/// Grants only one non-Android strip upload per Flutter frame. / 每个 Flutter 帧只允许一次非 Android 条带上传。
class XvgRasterUploadGate {
  /// Creates an empty, frame-limited upload queue. / 创建按帧限速的空上传队列。
  XvgRasterUploadGate();

  /// Shared gate across mounted static SVGs in the UI isolate. / 同一 UI isolate 的静态 SVG 共用的上传闸门。
  static final instance = XvgRasterUploadGate();

  /// Fair queue of uploads waiting for a frame. / 公平排队等待帧的上传。
  final _waiting = <Object, Completer<void>>{};

  /// Retains priority for one image until its final stripe or cancellation. / 当前图像上传到最后一条带或取消前保留优先权。
  Object? _owner;

  /// Whether a post-frame grant is already scheduled. / 是否已安排一次帧后放行。
  bool _scheduled = false;

  /// Enqueues one upload permit. / 排队申请一次上传。
  Future<void> next(Object work) {
    final permit = Completer<void>();
    _waiting[work] = permit;
    if (!_scheduled) _schedule();
    return permit.future;
  }

  /// Removes pending uploads at unmount even if Flutter stopped producing frames. / 即使 Flutter 停止出帧，卸载也立即移除待上传条带。
  void finish(Object work) {
    _waiting.remove(work)?.complete();
    if (_owner == work) _owner = null;
    if (!_scheduled && _waiting.isNotEmpty) _schedule();
  }

  /// Releases exactly one permit after a scene and, if needed, requests another frame. / 每帧场景合成后只放行一次，有后续请求就安排下一帧。
  void _schedule() {
    final scheduler = SchedulerBinding.instance;
    _scheduled = true;
    scheduler.addPostFrameCallback((_) {
      _scheduled = false;
      if (_waiting.isEmpty) return;
      final owner = _owner ??= _waiting.keys.first;
      _waiting.remove(owner)?.complete();
    });
    if (scheduler.schedulerPhase == SchedulerPhase.postFrameCallbacks) {
      scheduler.scheduleFrame();
    } else {
      scheduler.ensureVisualUpdate();
    }
  }
}

/// Platform-owned textures corresponding to one Rust surface batch. / 对应一个 Rust Surface 组的平台纹理。
class _TextureBatch {
  /// Stores the native batch and its fixed texture bands. / 保存原生纹理组及其固定条带。
  _TextureBatch(this.id, this.ids, this.bandRows, this.bands, this.generation);

  /// Per-engine control channel. / 每个引擎的控制通道。
  static const _channel = MethodChannel('xvg/static_raster');

  /// Mounted batches addressable by Surface callbacks. / Surface 回调可定位的已挂载纹理组。
  static final _batches = <int, _TextureBatch>{};

  /// Installs the callback handler at the first texture allocation. / 首次分配纹理时安装回调处理器。
  static bool _listening = false;

  /// Rust resource id used in start requests. / 启动作业使用的 Rust 资源编号。
  final int id;

  /// Engine texture ids, one per band. / 每条带一个引擎纹理编号。
  final List<int> ids;

  /// Number of rows per full Surface. / 每个完整 Surface 的行数。
  final int bandRows;

  /// Fixed pixel ranges in texture order. / 按纹理顺序保存的固定像素区间。
  final List<XvgRasterBand> bands;

  /// Current Surface generation from the platform channel. / 平台通道报告的当前 Surface 代次。
  int generation;

  /// Called after a reclaimed batch becomes ready again. / 被回收的纹理组重新就绪后的回调。
  ValueChanged<int>? onAvailable;

  /// Allocates fixed-height SurfaceProducer bands and registers lifecycle notifications. / 创建固定高度的 SurfaceProducer 条带并注册生命周期通知。
  static Future<_TextureBatch> create(XvgRasterExtent extent, int rows) async {
    if (!_listening) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'available') {
          final event = call.arguments as Map;
          final batch = _batches[event['batch']];
          final generation = event['generation'] as int;
          if (batch != null && generation > batch.generation) {
            batch.generation = generation;
            batch.onAvailable?.call(generation);
          }
        }
      });
      _listening = true;
    }
    final reply = (await _channel.invokeMapMethod<String, Object?>('create', {
      'width': extent.width,
      'height': extent.height,
      'rows': rows,
    }))!;
    final batch = _TextureBatch(
      reply['batch']! as int,
      (reply['textures']! as List).cast<int>(),
      rows,
      xvgRasterBands(extent.height, rows).toList(growable: false),
      reply['generation']! as int,
    );
    _batches[batch.id] = batch;
    return batch;
  }

  /// Releases the platform producers and unregisters this Dart callback. / 释放平台纹理并注销 Dart 回调。
  void close() {
    if (_batches.remove(id) == null) return;
    onAvailable = null;
    unawaited(
      _channel.invokeMethod<void>('release', id).catchError((Object _) {}),
    );
  }
}

/// A completed desktop picture or fixed Android texture bands. / 已完成的桌面 Picture 或固定的 Android 纹理条带。
class _RasterFrame {
  /// Creates a frame with its native-size geometry and backing resource. / 使用原生像素尺寸与后备资源创建一帧。
  _RasterFrame(
    this.plan,
    this.source,
    this.mapping, {
    this.picture,
    this.textures,
  }) {
    source.retain();
  }

  /// Visible window and resolution for sampling. / 用于采样的可见窗口和分辨率。
  final XvgRasterPlan plan;

  /// Source retained for Surface recovery. / 为 Surface 重建保留的源。
  final XvgRasterSourceLease source;

  /// Exact native mapping used to render its bytes. / 渲染像素使用的准确原生映射。
  final SvgRasterMapping mapping;

  /// Uploaded strips assembled into one retained picture. / 已上传条带拼成的保留 Picture。
  final ui.Picture? picture;

  /// External textures uploaded by the Rust worker. / Rust 工作线程提交的外部纹理。
  final _TextureBatch? textures;

  /// Drops the backing resource. / 释放后备资源。
  void close() {
    picture?.dispose();
    textures?.close();
    source.release();
  }
}

/// Mutable image handles observed only by the render object. / 仅渲染对象观察的可变图像句柄。
class _RasterPaintState extends ChangeNotifier {
  /// Most recent complete image. / 最近完成的图像。
  _RasterFrame? current;

  /// Early-mounted textures for the pending image. / 待生成图的提前挂载纹理。
  _RasterFrame? pending;

  /// Installs textures ahead of rasterization without a widget rebuild. / 在光栅化前安装纹理，无需重建组件。
  void setPending(_RasterFrame? frame) {
    if (pending == frame) return;
    pending?.close();
    pending = frame;
    notifyListeners();
  }

  /// Switches from the old image by invalidating paint only. / 只标记重绘以替换旧图。
  void present(_RasterFrame frame) {
    if (current != frame) current?.close();
    current = frame;
    if (pending == frame) pending = null;
    notifyListeners();
  }

  /// Discards both completed and pending resources. / 释放已完成及待完成的资源。
  void close() {
    current?.close();
    pending?.close();
    current = pending = null;
    dispose();
  }
}

/// A leaf that sizes like the vector painter and observes compositor resolution. / 布局与向量画笔一致且观察合成分辨率的叶节点。
class _RasterBox extends LeafRenderObjectWidget {
  /// Provides layout and paint inputs independently. / 分别提供布局和绘制输入。
  const _RasterBox({
    required this.options,
    required this.paintState,
    required this.observe,
    required this.dpr,
  });

  /// SVG geometry and paint options. / SVG 几何与绘制选项。
  final XvgCpuRasterView options;

  /// External frame resources. / 外部帧资源。
  final _RasterPaintState paintState;

  /// Receives physical render requests. / 接收物理像素渲染请求。
  final ValueChanged<XvgRasterPlan> observe;

  /// Density used if the layer transform cannot be decomposed. / 图层变换不可分解时使用的密度。
  final double dpr;

  /// Creates a retained raster render box. / 创建保留式位图渲染盒。
  @override
  _RenderRasterBox createRenderObject(BuildContext context) =>
      _RenderRasterBox(this);

  /// Updates render options without replacing the display layer. / 更新渲染选项，不更换显示图层。
  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRasterBox renderObject,
  ) => renderObject.options = this;
}

/// Keeps layout separate from bitmap and texture handoff. / 将布局与位图、纹理交接分离。
class _RenderRasterBox extends RenderBox {
  /// Creates one retained composition layer. / 创建一个保留的合成图层。
  _RenderRasterBox(this._options);

  /// Current layout and paint inputs. / 当前布局与绘制参数。
  _RasterBox _options;

  /// Retains the layer across widget updates. / 跨组件更新保留图层。
  final _layer = LayerHandle<_RasterLayer>(_RasterLayer());

  /// Applies layout changes only for a real preferred-size change. / 只有首选尺寸实际变化时才触发布局。
  set options(_RasterBox value) {
    if (_options.options.preferredSize != value.options.preferredSize) {
      markNeedsLayout();
    }
    _options = value;
    markNeedsPaint();
  }

  /// The raster layer requires compositing even before pixels arrive. / 像素就绪前位图图层也需要合成。
  @override
  bool get alwaysNeedsCompositing => true;

  /// Registers the paint-only resource listener. / 注册只触发绘制的资源监听器。
  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _options.paintState.addListener(markNeedsPaint);
  }

  /// Removes the listener before detaching. / 分离前移除监听器。
  @override
  void detach() {
    _options.paintState.removeListener(markNeedsPaint);
    super.detach();
  }

  /// Releases the retained layer. / 释放保留图层。
  @override
  void dispose() {
    _layer.layer = null;
    super.dispose();
  }

  /// Fits the preferred viewport into the parent's constraints. / 将首选视口限制在父级约束之内。
  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      constraints.constrain(_options.options.preferredSize);

  /// Matches the hit-testing behavior of the vector painter. / 与向量画笔保持相同的点击命中行为。
  @override
  bool hitTestSelf(Offset position) => true;

  /// Reports the same intrinsic width as the childless vector painter. / 返回与无子节点向量画笔一致的固有宽度。
  @override
  double computeMinIntrinsicWidth(double height) {
    final width = _options.options.preferredSize.width;
    return width.isFinite ? width : 0;
  }

  /// Reports the fixed preferred width. / 返回固定的首选宽度。
  @override
  double computeMaxIntrinsicWidth(double height) =>
      computeMinIntrinsicWidth(height);

  /// Reports the same intrinsic height as the childless vector painter. / 返回与无子节点向量画笔一致的固有高度。
  @override
  double computeMinIntrinsicHeight(double width) {
    final height = _options.options.preferredSize.height;
    return height.isFinite ? height : 0;
  }

  /// Reports the fixed preferred height. / 返回固定的首选高度。
  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeMinIntrinsicHeight(width);

  /// Uses the same size for real and dry layout. / 实际布局和试算布局使用同一尺寸。
  @override
  void performLayout() => size = computeDryLayout(constraints);

  /// Installs the composition layer with the current image and box geometry. / 使用当前图像和盒几何安装合成图层。
  @override
  void paint(PaintingContext context, Offset offset) {
    final layer = _layer.layer!
      ..offset = offset
      ..size = size
      ..box = _options;
    context.addLayer(layer);
  }
}

/// Composes the frame and observes scaling under retained ancestor layers. / 合成当前帧，并观察保留祖先图层中的缩放。
class _RasterLayer extends Layer {
  /// Offset from the parent layer. / 相对于父图层的偏移量。
  Offset offset = Offset.zero;

  /// Current logical layout geometry. / 当前逻辑布局尺寸。
  Size size = Size.zero;

  /// Most recent render inputs. / 最近的渲染参数。
  late _RasterBox box;

  /// Scratch transform reset for each composition. / 每次合成前重置的临时变换矩阵。
  final _world = Matrix4.identity();

  /// Measures scale changes even under retained layers. / 在保留图层下也测量缩放变动。
  @override
  bool get alwaysNeedsAddToScene => true;

  /// Emits paint-only external textures or the retained desktop image. / 提交仅需重绘的外部纹理或保留的桌面图像。
  @override
  void addToScene(ui.SceneBuilder builder) {
    final options = box.options;
    final viewport = svgPaintViewport(
      options.intrinsicSize,
      size,
      options.fit,
      options.alignment,
    ).shift(offset);
    final clip = viewport.intersect(offset & size);
    if (!viewport.isFinite || clip.isEmpty) return;
    _world.setIdentity();
    final known =
        PixelSnapLayer.accumulateSceneTransform(parent, _world) == null;
    final sx = known ? _world.storage[0] : box.dpr;
    final sy = known ? _world.storage[5] : box.dpr;
    final plan = _planRasterWindow(viewport, clip, sx, sy);
    if (plan == null) return;
    box.observe(plan);

    final current = box.paintState.current;
    final pending = box.paintState.pending;
    if (current == null && pending == null) return;
    builder.pushClipRect(clip, clipBehavior: Clip.hardEdge);
    final filter = options.colorFilter;
    if (filter != null) builder.pushColorFilter(filter);
    if (pending != null) {
      // Keep replacement surfaces attached without letting transparent pixels overlap the old frame. / 提前挂载替换纹理，避免透明像素与旧图叠加。
      if (current != null) builder.pushOpacity(0);
      _draw(builder, viewport, pending);
      if (current != null) builder.pop();
    }
    if (current != null) {
      _draw(builder, viewport, current);
    }
    if (filter != null) builder.pop();
    builder.pop();
  }

  /// Scales the complete frame without changing its backing resolution. / 缩放完整帧，保留原有后备分辨率。
  void _draw(ui.SceneBuilder builder, Rect fitted, _RasterFrame frame) {
    final extent = frame.plan.extent;
    final window = frame.plan.window;
    final viewport = Rect.fromLTWH(
      fitted.left + fitted.width * window.left,
      fitted.top + fitted.height * window.top,
      fitted.width * window.width,
      fitted.height * window.height,
    );
    if (frame.textures case final textures?) {
      var index = 0;
      for (final band in textures.bands) {
        final top = viewport.top + viewport.height * band.top / extent.height;
        final bottom =
            viewport.top +
            viewport.height * (band.top + band.rows) / extent.height;
        builder.addTexture(
          textures.ids[index++],
          offset: Offset(viewport.left, top),
          width: viewport.width,
          height: bottom - top,
          filterQuality: FilterQuality.low,
        );
      }
    } else {
      final transform =
          Matrix4.translationValues(viewport.left, viewport.top, 0)
            ..scaleByDouble(
              viewport.width / extent.width,
              viewport.height / extent.height,
              1,
              1,
            );
      builder.pushTransform(transform.storage);
      builder.addPicture(Offset.zero, frame.picture!);
      builder.pop();
    }
  }
}
