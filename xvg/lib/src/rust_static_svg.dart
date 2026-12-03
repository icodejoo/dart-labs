// Static SVGs parse through Rust (usvg), with complex native assets prerendered as bitmaps and the remaining assets replayed from cached pictures. / 静态 SVG 由 Rust（usvg）解析，原生端复杂图走位图预渲染，其余资源重放缓存的 Picture。

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';

import 'animation/svg_theme.dart';
import 'cold_mount_budget.dart';
import 'pixel_snap_layer.dart';
import 'raster_bytes_stub.dart'
    if (dart.library.ffi) 'raster_bytes_native.dart'
    show xvgPrepareLargeSvg;
import 'rust/api/raster.dart';
import 'rust/api/svg.dart';
import 'svg_affine.dart';
import 'xvg_cpu_raster.dart';
import 'xvg_raster_cache.dart';

/// 原生端大 SVG 冷未命中阈值，按 `String.length` 的 UTF-16 码元数计。
/// SM-A566B 四轮 120 Hz 实测，16 KiB 是同步解析加录制 p50 首次超过
/// 4 ms（约半帧）的档位。该档同步 p50 为 5.345 ms，异步 UI 占用为
/// 1.513 ms。详见 `benchmark/async_threshold_results.md`。
@visibleForTesting
const staticSvgAsyncParseThreshold = 16 * 1024;

/// Stage from the async threshold to move encoding and copying off the UI isolate (see “原生暂存门槛 A/B” in `benchmark/cpu_raster_spike.md`). / 从异步门槛起在后台编码和拷贝，见 `benchmark/cpu_raster_spike.md`「原生暂存门槛 A/B」。
const _nativeInputStagingThreshold = staticSvgAsyncParseThreshold;

/// Staging threshold kept while tests override the async threshold, so string-bridge paths stay measurable. / 测试覆盖异步门槛时沿用的暂存门槛，保证字符串桥接路径仍可测量。
const _overriddenStagingThreshold = 512 << 10;

/// 测试和基准可覆盖原生异步解析门槛，显式覆盖时沿用原暂存门槛以便测量字符串桥接。
@visibleForTesting
int? debugStaticSvgAsyncParseThreshold;

/// Rust 静态列表的绘制和状态边界命令编号。
const _drawPath = 0,
    _drawImage = 1,
    _pushOpacity = 2,
    _popOpacity = 3,
    _pushClip = 4,
    _popClip = 5,
    _pushEffect = 6,
    _popEffect = 7;

/// Compositing modes in Rust wire order. / 按 Rust 传输顺序排列的合成模式。
const _layerBlendModes = [
  BlendMode.srcOver,
  BlendMode.multiply,
  BlendMode.screen,
  BlendMode.overlay,
  BlendMode.darken,
  BlendMode.lighten,
  BlendMode.colorDodge,
  BlendMode.colorBurn,
  BlendMode.hardLight,
  BlendMode.softLight,
  BlendMode.difference,
  BlendMode.exclusion,
  BlendMode.hue,
  BlendMode.saturation,
  BlendMode.color,
  BlendMode.luminosity,
  BlendMode.plus,
];

/// Marks pre-stroked geometry drawn as a fill. / 标记应以填充方式绘制的描边轮廓。
const _strokeOutline = 1 << 4;

/// A resolved static widget input and its intrinsic size. / 静态组件选中的渲染输入及固有尺寸。
typedef _StaticAsset = ({
  RustSvgPictureInfo? picture,
  XvgRasterSourceLease? raster,
  Size size,
  (String, int?)? key,
});

/// Adapts a cached Picture to the widget's resolved input. / 将缓存 Picture 转为静态组件输入。
_StaticAsset _vectorAsset(RustSvgPictureInfo info) =>
    (picture: info, raster: null, size: info.size, key: null);

/// Whether this widget should attempt native raster admission. / 静态组件是否应检查原生预渲染准入。
bool get _canUseCpuRaster => !kIsWeb && xvgRasterCacheOverride == null;

/// Routes dashed markup off the UI isolate before geometry can expand. / 在虚线几何展开前将虚线源码交给后台。
final _dashPattern = RegExp('stroke-dasharray', caseSensitive: false);

/// Uses the native staging buffer for large widget and image-provider sources. / 大组件源与 ImageProvider 共用原生暂存输入。
bool _stagesNativeInput(String source) =>
    !kIsWeb &&
    source.length >=
        (debugStaticSvgAsyncParseThreshold == null
            ? _nativeInputStagingThreshold
            : _overriddenStagingThreshold);

/// Web demo 的 wasm 构建不使用共享内存，无法依赖 FRB 的异步 worker。
bool _shouldParseAsync(String source) =>
    !kIsWeb &&
    source.length >=
        (debugStaticSvgAsyncParseThreshold ?? staticSvgAsyncParseThreshold);

/// A recorded static SVG picture plus its intrinsic (viewport) size.
///
/// 录制好的静态 SVG picture，附带其固有（viewport）尺寸。
class RustSvgPictureInfo {
  /// Bundles a recorded [picture] with its intrinsic [size].
  ///
  /// 把录制好的 [picture] 与固有 [size] 打包。
  const RustSvgPictureInfo(
    this.picture,
    this.size, {
    this.hasPixelSnapRisk = false,
    this.contentBounds,
    this.pathCount = 0,
    this.pointCount = 0,
  });

  /// Conservative paint bounds in picture coordinates. / Picture 坐标中的保守绘制边界。
  final Rect? contentBounds;

  /// Number of paths in the parsed scene. / 解析场景的路径数。
  final int pathCount;

  /// Number of coordinate pairs, including curve controls. / 坐标点数，含曲线控制点。
  final int pointCount;

  /// Parsed mask/clip risk, retained with the picture. / 与 picture 一起缓存的解析风险。
  final bool hasPixelSnapRisk;

  /// The recorded display list. / 录制好的显示列表。
  final ui.Picture picture;

  /// Intrinsic width/height from the SVG's `width`/`height`/viewBox.
  ///
  /// 来自 SVG `width`/`height`/viewBox 的固有宽高。
  final Size size;
}

/// Process-wide LRU cache of Rust-parsed static SVG pictures, keyed by the
/// raw SVG source string.
///
/// 进程级 LRU 缓存，缓存 Rust 解析出的静态 SVG picture，键为原始 SVG 源串。
class RustXvgPictureCache {
  RustXvgPictureCache._();

  /// Shared instance. / 共享单例。
  static final RustXvgPictureCache instance = RustXvgPictureCache._();

  final LinkedHashMap<(String, int?), RustSvgPictureInfo> _entries =
      LinkedHashMap<(String, int?), RustSvgPictureInfo>();

  /// Max cached pictures before least-recently-used ones are dropped.
  ///
  /// 缓存上限，超出后淘汰最久未用的条目。
  int maximumSize = 200;

  /// Optional hook invoked with the wall-clock time spent on a cache-miss
  /// parse+record. No-op by default (zero overhead); benchmarks/tests may
  /// set this to collect a parse-time distribution.
  ///
  /// 可选钩子：缓存未命中时的解析+录制耗时会回调给它。默认不设置（零开销）；
  /// 基准测试/单测可以设置它来采集解析耗时分布。
  void Function(Duration elapsed)? onParseMiss;

  /// Optional hook wrapping the [Canvas] used to record a scene into a
  /// [ui.Picture]. No-op by default (zero overhead); the bench app's
  /// `LIB=cmdcount` mode sets this to a counting wrapper to measure how many
  /// primitive draw ops one `getOrRender` call records, without needing a
  /// real widget tree or GPU rasterization.
  ///
  /// 可选钩子：包装用于把场景录制进 [ui.Picture] 的 [Canvas]。默认不设置
  /// （零开销）；基准应用的 `LIB=cmdcount` 模式会设置它为计数包装器，从而在
  /// 不需要真实控件树或 GPU 光栅化的情况下，测出一次 `getOrRender` 调用录制了
  /// 多少条原始绘制指令。
  @visibleForTesting
  static Canvas Function(Canvas canvas)? debugWrapRecordingCanvas;

  /// Rasterized pattern tiles already built during the [_recordScene] call in
  /// progress, keyed by `id@pxWxpxH` — set up and torn down around that one
  /// call (see there), never held between renders. Multiple shapes in the
  /// same document referencing the same `<pattern>` at the same resolution
  /// share one rasterization instead of repeating it per reference; a
  /// different resolution (a different caller scale) still gets its own tile,
  /// since [_buildPatternShader]'s per-reference transform matrix is baked
  /// into a separate, cheap [ui.ImageShader] wrapper every time regardless.
  ///
  /// 正在进行的 [_recordScene] 调用中已构建的贴片光栅化结果，键为
  /// `id@pxWxpxH`——围绕那一次调用建立与拆除（见那里），从不跨渲染保留。
  /// 同一文档里多个形状引用同一个 `<pattern>` 且分辨率相同时，共用一次光栅化
  /// 而非按引用次数重复；分辨率不同（调用方缩放不同）仍各自光栅化一份，因为
  /// [_buildPatternShader] 每次引用各自的变换矩阵，始终包进一个独立、廉价的
  /// [ui.ImageShader] 包装层。
  Map<String, ui.Image>? _patternTileCache;

  /// Returns a cached picture for [source], parsing + recording on a miss.
  ///
  /// [currentColorArgb] (0xAARRGGBB) substitutes for `currentColor` in the
  /// source and is part of the cache key, so the same source recolored
  /// differently doesn't collide in the cache.
  ///
  /// Throws whatever the Rust parser / recorder throws on invalid SVG; callers
  /// should catch and fall back to an error widget.
  ///
  /// 返回 [source] 对应的缓存 picture，未命中则解析并录制。
  ///
  /// [currentColorArgb]（0xAARRGGBB）用于替换源中的 `currentColor`，且是缓存键
  /// 的一部分，所以同一源串用不同颜色渲染不会在缓存里互相冲突。
  ///
  /// SVG 非法时会抛出 Rust 解析器/录制过程的异常；调用方应捕获并回退到错误组件。
  RustSvgPictureInfo getOrRender(String source, {int? currentColorArgb}) {
    final key = (source, currentColorArgb);
    final hit = _touch(key);
    if (hit != null) return hit;
    final stopwatch = _startParseMissStopwatch();
    final info = _render(source, currentColorArgb);
    _reportParseMiss(stopwatch);
    _store(key, info);
    return info;
  }

  /// Moves [key]'s entry to most-recently-used and returns it, or null if
  /// [key] isn't cached. / 把 [key] 对应的条目标记为最近使用并返回；未缓存
  /// 则返回 null。
  RustSvgPictureInfo? _touch((String, int?) key) {
    final hit = _entries.remove(key);
    if (hit == null) return null;
    _entries[key] = hit;
    return hit;
  }

  /// Starts a parse-miss timer only when [onParseMiss] is wired up, so a
  /// caller with no listener skips the `Stopwatch` allocation entirely.
  /// [onParseMiss] 没有监听者时跳过 `Stopwatch` 分配。
  Stopwatch? _startParseMissStopwatch() =>
      onParseMiss == null ? null : (Stopwatch()..start());

  /// Reports [stopwatch]'s elapsed time to [onParseMiss], a no-op when
  /// [stopwatch] is null (mirrors [_startParseMissStopwatch]).
  /// 把 [stopwatch] 的耗时上报给 [onParseMiss]；[stopwatch] 为 null 时不做
  /// 任何事（与 [_startParseMissStopwatch] 对应）。
  void _reportParseMiss(Stopwatch? stopwatch) {
    // `?.` rather than `!`: on the worker-parse path the callback can be
    // cleared while the parse is awaited. / 用 `?.` 而非 `!`：worker 解析路径上，
    // 回调可能在等待解析期间被清空。
    if (stopwatch != null) onParseMiss?.call(stopwatch.elapsed);
  }

  /// Returns the already-cached picture for [source]/[currentColorArgb], or
  /// null when it isn't cached — never parses and never records.
  ///
  /// Exists so a widget's `build` can take the warm path without first having
  /// to decide *how* to render on a miss: [StaticXvg] sniffs the source for
  /// `<image>` (to choose the sync vs async render) only after this returns
  /// null, so a cached icon pays a hash lookup instead of a full regex scan on
  /// every rebuild.
  ///
  /// 返回 [source]/[currentColorArgb] 已缓存的 picture；未缓存时返回 null——
  /// 不解析、不录制。
  ///
  /// 存在的意义是让控件 `build` 走热路径时不必先判断"未命中该怎么渲染"：
  /// [StaticXvg] 只在本方法返回 null 之后才去嗅探源里的 `<image>`（决定走同步
  /// 还是异步渲染），于是已缓存的图标每次重建只付一次哈希查找，而不是一整趟
  /// 正则扫描。
  ///
  /// Example:
  /// ```dart
  /// final info = RustXvgPictureCache.instance.peek(source);
  /// if (info != null) { /* warm path */ }
  /// ```
  RustSvgPictureInfo? peek(String source, {int? currentColorArgb}) =>
      _touch((source, currentColorArgb));

  /// Async counterpart of [getOrRender], for two kinds of source: those whose
  /// parsed scene contains embedded `<image>` bitmaps — decoding those
  /// requires `ui.instantiateImageCodec`, which is async — and, on native
  /// platforms, sources at or above the large-source threshold, which are
  /// parsed on an FRB worker so usvg stays off the UI thread. Small
  /// image-free sources degrade to the same sync work as [getOrRender]
  /// wrapped in a synchronously-resolved [Future].
  ///
  /// [getOrRender] 的异步版本，供两类源使用：解析出的场景含内嵌 `<image>`
  /// 位图的源——解码位图需要 `ui.instantiateImageCodec`，是异步的；以及原生端
  /// 长度达到大源阈值的源——交给 FRB worker 解析，让 usvg 不占 UI 线程。
  /// 无图片的小源会退化为与 [getOrRender] 相同的同步工作，包在一个同步
  /// resolve 的 [Future] 里。
  Future<RustSvgPictureInfo> getOrRenderAsync(
    String source, {
    int? currentColorArgb,
  }) {
    final key = (source, currentColorArgb);
    final hit = _entries.remove(key);
    if (hit != null) {
      _entries[key] = hit;
      return Future<RustSvgPictureInfo>.value(hit);
    }
    // Concurrent callers for the same key join the render already running
    // instead of starting their own. [StaticXvg] reaches this from `build`
    // via a `FutureBuilder`, and a widget can rebuild many times while a
    // bitmap decode is in flight — each of those rebuilds used to kick off a
    // full parse + decode + record whose picture and decoded `ui.Image` were
    // then overwritten in the cache and orphaned undisposed. Rendering is
    // deterministic in the key, so sharing the one in-flight future is not
    // just cheaper, it is the same answer.
    //
    // 同一个键的并发调用会加入已在进行的渲染，而不是各自再起一次。
    // [StaticXvg] 是在 `build` 里经 `FutureBuilder` 走到这儿的，而位图解码期间
    // 控件可能重建很多次——过去每一次重建都会重新发起一整趟解析 + 解码 + 录制，
    // 其 picture 与解码出的 `ui.Image` 随后在缓存里被覆盖、成为没人 dispose 的
    // 孤儿。渲染结果由键唯一决定，所以共用同一个在途 future 不只是更省，
    // 答案本来就是同一个。
    final pending = _inFlight[key];
    if (pending != null) return pending;
    final future = _renderAsync(key, source, currentColorArgb);
    _inFlight[key] = future;
    // Deregistration is hung off the future rather than written into
    // `_renderAsync`'s `finally`: a small image-free source has no `await` at
    // all, so that `finally` would run *before* the line above and leave the
    // entry (and, through the key, the whole source string) stranded in the
    // map forever. `then` always defers to a microtask, which is after
    // this synchronous block and before any other caller can get in.
    //
    // 摘除动作挂在 future 上，而不是写进 `_renderAsync` 的 `finally`：无图片的
    // 小源整条路径上没有任何 `await`，那个 `finally` 会在上面这行**之前**执行，
    // 于是条目（连同键里那整个源串）会永远卡在表里。`then` 一定推迟到
    // 一个 microtask，那已经在本同步块之后、且早于任何其它调用方进来。
    void cleanup() {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    }

    future.then(
      (_) => cleanup(),
      onError: (Object _, StackTrace _) => cleanup(),
    );
    return future;
  }

  /// In-flight async renders, keyed the same way as [_entries].
  /// 正在进行中的异步渲染，键与 [_entries] 一致。
  final Map<(String, int?), Future<RustSvgPictureInfo>> _inFlight =
      <(String, int?), Future<RustSvgPictureInfo>>{};

  /// Body of [getOrRenderAsync]'s cache-miss path.
  ///
  /// [getOrRenderAsync] 未命中分支的主体。
  Future<RustSvgPictureInfo> _renderAsync(
    (String, int?) key,
    String source,
    int? currentColorArgb,
  ) async {
    final stopwatch = _startParseMissStopwatch();
    final scene = _stagesNativeInput(source)
        ? (await xvgPrepareLargeSvg(source, currentColorArgb, 0, 0)).scene!
        : _shouldParseAsync(source) ||
              (!kIsWeb && _dashPattern.hasMatch(source))
        ? await parseSvgAsync(data: source, currentColor: currentColorArgb)
        : parseSvg(data: source, currentColor: currentColorArgb);
    final info = scene.images.isEmpty
        ? _recordScene(scene, const [])
        : await _recordDecodedScene(scene);
    _reportParseMiss(stopwatch);
    return _publish(key, info);
  }

  /// Decodes each embedded bitmap and records the original GPU display list. / 解码内嵌位图并录制原有 GPU 显示列表。
  Future<RustSvgPictureInfo> _recordDecodedScene(SvgScene scene) async {
    final RustSvgPictureInfo info;
    if (scene.images.isEmpty) {
      info = _recordScene(scene, const []);
    } else {
      // 每张独立解码，坏图留空；录制异常也必须释放所有成功的句柄。
      final decoded = await Future.wait(
        scene.images.map((image) async {
          try {
            return await _decodeImage(image);
          } catch (error, stackTrace) {
            FlutterError.reportError(
              FlutterErrorDetails(
                exception: error,
                stack: stackTrace,
                library: 'xvg',
                context: ErrorDescription(
                  'while decoding an embedded SVG image '
                  '(${image.data.length} bytes); skipping this image',
                ),
              ),
            );
            return null;
          }
        }),
      );
      try {
        info = _recordScene(scene, decoded);
      } finally {
        for (final image in decoded) {
          image?.dispose();
        }
      }
    }
    return info;
  }

  /// Publishes a newly recorded Picture or uses the winner of a concurrent load. / 发布新录制的 Picture，或复用并发加载先发布的结果。
  RustSvgPictureInfo _publish((String, int?) key, RustSvgPictureInfo info) {
    // A synchronous render can publish while this task awaits. / 此任务等待期间，同步渲染可能已写入缓存。
    final hit = _touch(key);
    if (hit != null) {
      info.picture.dispose();
      return hit;
    }
    _store(key, info);
    return info;
  }

  /// Marks GPU pictures whose source already went through native admission. / 标记已检查原生预渲染准入的 GPU Picture。
  final _gpuRouted = Expando<bool>();

  /// Shares an ongoing widget load without retaining completed native trees in the Picture cache. / 共用在途加载，完成的原生树不留在 Picture 缓存中。
  final _widgetLoads = <(String, int?), Future<_StaticAsset>>{};

  /// Maximum number of parsed CPU sources retained for scrolling and repeated mounts. / 滚动回访及重复挂载可保留的 CPU 解析源数量上限。
  static const _rasterCapacity = 8;

  /// CPU tree LRU with explicit ownership separate from GPU pictures. / 显式持有的 CPU 树 LRU，与 GPU Picture 独立。
  final _rasterSources = <(String, int?), _StaticAsset>{};

  /// Concurrent requests for a same-tree GPU fallback. / 同一解析树 GPU 回退的并发请求。
  final _fallbackLoads = <(String, int?), Future<RustSvgPictureInfo>>{};

  /// Promotes a parsed CPU hit to the most recently used entry. / 将命中的 CPU 解析树提升为最近使用项。
  _StaticAsset? _peekRaster((String, int?) key) {
    if (!_canUseCpuRaster) return null;
    final asset = _rasterSources.remove(key);
    if (asset != null) _rasterSources[key] = asset;
    return asset;
  }

  /// Reuses pictures compatible with the widget's current routing mode. / 复用与组件当前分流模式兼容的 Picture。
  RustSvgPictureInfo? _peekForWidget(String source, int? color) {
    final info = peek(source, currentColorArgb: color);
    if (info == null ||
        !_canUseCpuRaster ||
        _gpuRouted[info] == true ||
        !xvgReachesRasterThreshold(info.pathCount, info.pointCount)) {
      return info;
    }
    return null;
  }

  /// Prepares a small image-free source within the cold-mount budget. / 在冷挂载预算内准备小型无图像源。
  _StaticAsset _prepareWidgetSync(String source, int? color) {
    final raster = _peekRaster((source, color));
    if (raster != null) return raster;
    final cached = _peekForWidget(source, color);
    if (cached != null) return _vectorAsset(cached);
    if (!_canUseCpuRaster) {
      return _vectorAsset(getOrRender(source, currentColorArgb: color));
    }
    final watch = _startParseMissStopwatch();
    final prepared = prepareSvg(
      data: source,
      currentColor: color,
      minPaths: xvgRasterMinPaths,
      minPoints: xvgRasterMinPoints,
    );
    final asset =
        _rasterAsset((source, color), prepared) ??
        _vectorAsset(
          _publishWidgetPicture((
            source,
            color,
          ), _recordScene(prepared.scene!, const [])),
        );
    _reportParseMiss(watch);
    return asset;
  }

  /// Shares the native routing result among simultaneous widget mounts. / 同时挂载的组件共用原生分流结果。
  Future<_StaticAsset> _prepareWidgetAsync(String source, int? color) {
    if (!_canUseCpuRaster) {
      return getOrRenderAsync(
        source,
        currentColorArgb: color,
      ).then(_vectorAsset);
    }
    final key = (source, color);
    final existing = _widgetLoads[key];
    if (existing != null) return existing;
    final task = _loadWidget(source, color);
    _widgetLoads[key] = task;
    task.then<void>(
      (_) {
        _widgetLoads.remove(key);
      },
      onError: (Object _, StackTrace _) {
        _widgetLoads.remove(key);
      },
    );
    return task;
  }

  /// Parses large sources off-isolate and records only the selected GPU scenes. / 在后台解析大源，仅录制选中的 GPU 场景。
  Future<_StaticAsset> _loadWidget(String source, int? color) async {
    final raster = _peekRaster((source, color));
    if (raster != null) return raster;
    final cached = _peekForWidget(source, color);
    if (cached != null) return _vectorAsset(cached);
    final watch = _startParseMissStopwatch();
    final PreparedSvg prepared;
    if (_stagesNativeInput(source)) {
      prepared = await xvgPrepareLargeSvg(
        source,
        color,
        xvgRasterMinPaths,
        xvgRasterMinPoints,
      );
    } else if (_shouldParseAsync(source) || _dashPattern.hasMatch(source)) {
      prepared = await prepareSvgAsync(
        data: source,
        currentColor: color,
        minPaths: xvgRasterMinPaths,
        minPoints: xvgRasterMinPoints,
      );
    } else {
      prepared = prepareSvg(
        data: source,
        currentColor: color,
        minPaths: xvgRasterMinPaths,
        minPoints: xvgRasterMinPoints,
      );
    }
    final asset =
        _rasterAsset((source, color), prepared) ??
        _vectorAsset(
          _publishWidgetPicture((
            source,
            color,
          ), await _recordDecodedScene(prepared.scene!)),
        );
    _reportParseMiss(watch);
    return asset;
  }

  /// Publishes a parsed CPU source and releases the least recently used cache owner. / 发布 CPU 解析源并释放最久未用的缓存所有者。
  _StaticAsset? _rasterAsset((String, int?) key, PreparedSvg prepared) {
    final source = prepared.source;
    if (source == null) return null;
    final hit = _peekRaster(key);
    if (hit != null) {
      source.dispose();
      return hit;
    }
    final _StaticAsset asset = (
      picture: null,
      raster: XvgRasterSourceLease(source),
      size: Size(prepared.width, prepared.height),
      key: key,
    );
    _rasterSources[key] = asset;
    if (_rasterSources.length > _rasterCapacity) {
      _rasterSources.remove(_rasterSources.keys.first)!.raster!.evict();
    }
    return asset;
  }

  /// Records that a cached GPU picture was selected by the native router. / 标记缓存的 GPU Picture 已通过原生分流判定。
  RustSvgPictureInfo _publishWidgetPicture(
    (String, int?) key,
    RustSvgPictureInfo info,
  ) {
    final result = _publish(key, info);
    _gpuRouted[result] = true;
    return result;
  }

  /// Reuses or publishes the async vector fallback for a rejected CPU size. / 复用或发布 CPU 尺寸被拒后的异步向量回退。
  Future<RustSvgPictureInfo> _recoverVector(_StaticAsset asset) {
    final key = asset.key!;
    final cached = _touch(key);
    if (cached != null) return Future.value(cached);
    return _fallbackLoads.putIfAbsent(key, () async {
      final tree = asset.raster!..retain();
      try {
        final scene = await tree.source.vector();
        return _publish(key, await _recordDecodedScene(scene));
      } finally {
        tree.release();
        _fallbackLoads.remove(key);
      }
    });
  }

  /// 仅测试使用：构造单张解码失败与录制异常的资源释放场景。
  @visibleForTesting
  Future<ui.Image> Function(SvgImage)? debugDecodeImage;

  /// Decodes one [SvgImage]'s raw bytes into a [ui.Image].
  /// 把 [SvgImage] 的原始字节解码为 [ui.Image]。
  Future<ui.Image> _decodeImage(SvgImage image) async {
    final override = debugDecodeImage;
    if (override != null) return override(image);
    final codec = await ui.instantiateImageCodec(
      Uint8List.fromList(image.data),
    );
    // Disposed as soon as the single frame is out: the codec keeps its own
    // native decode buffers, separate from the returned image, and only one
    // frame is ever requested. Left undisposed they survive until the GC gets
    // round to the finalizer — a cost that shows up in RSS, not in the Dart
    // heap.
    //
    // 取到唯一那一帧后立即 dispose：codec 持有自己的原生解码缓冲，与返回的
    // image 相互独立，而这里只会取一帧。不 dispose 的话它们要等到 GC 处理
    // finalizer 才释放——这笔成本体现在 RSS 上，而不是 Dart heap 上。
    try {
      final frame = await codec.getNextFrame();
      return frame.image;
    } finally {
      codec.dispose();
    }
  }

  /// Inserts [info] under [key], evicting the least-recently-used entry past
  /// [maximumSize]. Shared by the sync and async render paths.
  ///
  /// 把 [info] 存入 [key]，超出 [maximumSize] 时淘汰最久未用条目。
  /// 同步/异步渲染路径共用。
  void _store((String, int?) key, RustSvgPictureInfo info) {
    _entries[key] = info;
    while (_entries.isNotEmpty && _entries.length > maximumSize) {
      _entries.remove(_entries.keys.first);
    }
  }

  /// Clears the cache (used by tests / low-memory handlers).
  ///
  /// 清空缓存（供测试 / 低内存处理调用）。
  void clear() {
    _entries.clear();
    for (final asset in _rasterSources.values) {
      asset.raster!.evict();
    }
    _rasterSources.clear();
  }

  /// Number of pictures currently held. / 当前缓存的 picture 数量。
  ///
  /// Example:
  /// ```dart
  /// print(RustXvgPictureCache.instance.length);
  /// ```
  int get length => _entries.length;

  /// Approximate native (display-list) bytes held by the cached pictures.
  ///
  /// Sums each [ui.Picture.approximateBytesUsed]. Useful for sizing
  /// [maximumSize] against a real icon set instead of guessing: an entry count
  /// says nothing about cost, since one complex illustration can outweigh
  /// hundreds of icons.
  ///
  /// 缓存中 picture 占用的近似原生（显示列表）字节数。
  ///
  /// 累加各 [ui.Picture.approximateBytesUsed]。用途是拿真实图标集去标定
  /// [maximumSize] 而不是靠猜：条目数说明不了成本，一张复杂插画可能顶几百个图标。
  ///
  /// Example:
  /// ```dart
  /// final mb = RustXvgPictureCache.instance.approximateBytesUsed / 1e6;
  /// ```
  int get approximateBytesUsed {
    var total = 0;
    for (final info in _entries.values) {
      total += info.picture.approximateBytesUsed;
    }
    return total;
  }

  /// Parses [source] via Rust and records the display list into a picture.
  ///
  /// Respects each path's [SvgPath.strokeFirst]: paints stroke before fill
  /// when set (`paint-order="stroke fill"`), otherwise the SVG default of
  /// fill before stroke.
  ///
  /// 用 Rust 解析 [source]，并把显示列表录制成 picture。
  ///
  /// 遵循每个路径的 [SvgPath.strokeFirst]：为 true 时先描边后填充
  /// （`paint-order="stroke fill"`），否则按 SVG 默认的先填充后描边。
  RustSvgPictureInfo _render(String source, int? currentColorArgb) {
    final scene = parseSvg(data: source, currentColor: currentColorArgb);
    // scene.images is expected empty on this sync path — callers that know a
    // source may embed <image> should use getOrRenderAsync instead. If it's
    // non-empty anyway (sync path hit unexpectedly), images are simply
    // skipped here rather than throwing — no silent geometry corruption, and
    // the caller already chose the sync API.
    //
    // 这条同步路径预期 scene.images 为空——已知源可能含 <image> 的调用方应改用
    // getOrRenderAsync。若意外非空（同步路径被误用），这里直接跳过图片而非
    // 抛错——不破坏几何绘制，调用方本就选择了同步 API。
    return _recordScene(scene, const []);
  }

  /// Records [scene]'s images (already-decoded [decodedImages], matched by
  /// index to [SvgScene.images]) then paths into a picture. Images are drawn
  /// before paths — a simplifying z-order assumption, no interleaving with
  /// document order unless opacity commands retain that order.
  ///
  /// 把 [scene] 的图片（[decodedImages] 已解码，按下标对应 [SvgScene.images]）
  /// 再加路径录制进一张 picture，有透明度层时按文档顺序绘制。
  RustSvgPictureInfo _recordScene(
    SvgScene scene,
    List<ui.Image?> decodedImages,
  ) {
    _patternTileCache = <String, ui.Image>{};
    try {
      final recorder = ui.PictureRecorder();
      final canvas =
          debugWrapRecordingCanvas?.call(Canvas(recorder)) ?? Canvas(recorder);
      final displayList = scene.displayList;
      final commands = displayList?.commands ?? const <SvgCommand>[];
      final clips = displayList?.clips ?? const <SvgClip>[];
      final groupEffects = displayList?.groupEffects ?? const <SvgEffects>[];
      final imagesFirst =
          decodedImages.isNotEmpty && _needsImagesFirst(commands);
      if (imagesFirst) {
        _paintCommands(
          canvas,
          const [],
          commands,
          clips: clips,
          images: scene.images,
          decodedImages: decodedImages,
        );
      }
      _paintCommands(
        canvas,
        scene.paths,
        commands,
        clips: clips,
        groupEffects: groupEffects,
        images: scene.images,
        decodedImages: imagesFirst ? const [] : decodedImages,
      );
      final picture = recorder.endRecording();
      final bounds = scene.contentBounds;
      var pointCount = 0;
      var hasPixelSnapRisk =
          clips.isNotEmpty || groupEffects.any((effect) => effect.mask != null);
      // Same as autoR2Features in raster_cache_auto_r2_features.dart: every
      // x/y pair in scene.paths counts, including curve control points.
      // 沿用第二轮基准口径，主路径列表每个 x/y 坐标对计一点，包含曲线控制点。
      for (final path in scene.paths) {
        pointCount += path.points.length ~/ 2;
        hasPixelSnapRisk |= path.effects?.mask != null;
      }
      return RustSvgPictureInfo(
        picture,
        Size(scene.width, scene.height),
        contentBounds: bounds == null
            ? null
            : Rect.fromLTRB(
                bounds.left,
                bounds.top,
                bounds.right,
                bounds.bottom,
              ),
        hasPixelSnapRisk: hasPixelSnapRisk,
        pathCount: scene.paths.length,
        pointCount: pointCount,
      );
    } finally {
      // Each cached tile image was recorded into an `ImageShader`, which the
      // path(s) painted with it baked into `picture`'s own native display
      // list — an independent (refcounted) reference, same reasoning as
      // `_paintImage`/`_decodeImage` disposing their one-shot images right
      // after recording. Once `_recordScene` is done, nothing else will ever
      // read these Dart-side handles again, so leaving them undisposed would
      // just leak native texture memory until the GC gets round to the
      // finalizer.
      //
      // 每张缓存的贴片 image 都被录制进了一个 `ImageShader`，用它填充的路径把这
      // 个 shader 烘焙进了 `picture` 自身的原生显示列表——一份独立的（引用计数）
      // 引用，与 `_paintImage`/`_decodeImage` 在录制完立刻 dispose 一次性 image
      // 是同一个道理。`_recordScene` 结束后不会再有任何人读取这些 Dart 侧句柄，
      // 不 dispose 就只是让原生纹理内存一直占着，直到 GC 处理到 finalizer 才释放。
      for (final image in _patternTileCache!.values) {
        image.dispose();
      }
      _patternTileCache = null;
    }
  }

  /// 无透明度层时延续既有图片优先顺序，仅在文档顺序需要重排时分两次重放。
  bool _needsImagesFirst(List<SvgCommand> commands) {
    var sawPath = false;
    var needsReorder = false;
    for (final command in commands) {
      if (command.kind == _pushOpacity || command.kind == _pushEffect) {
        return false;
      }
      if (command.kind == _drawPath) sawPath = true;
      if (command.kind == _drawImage && sawPath) needsReorder = true;
    }
    return needsReorder;
  }

  /// 重放绘制及状态边界，子显示列表沿用其自身的透明度命令。
  void _paintCommands(
    Canvas canvas,
    List<SvgPath> paths,
    List<SvgCommand> commands, {
    List<SvgClip> clips = const [],
    List<SvgEffects> groupEffects = const [],
    List<SvgImage> images = const [],
    List<ui.Image?> decodedImages = const [],
    bool nested = false,
  }) {
    if (commands.isEmpty) {
      for (var i = 0; i < decodedImages.length; i++) {
        final image = decodedImages[i];
        if (image != null) _paintImage(canvas, images[i], image);
      }
      for (final path in paths) {
        _paintPath(canvas, path, nested: nested);
      }
      return;
    }
    final initialSaveCount = canvas.getSaveCount();
    final scopes = <SvgCommand>[];

    try {
      for (final command in commands) {
        final index = command.index;
        switch (command.kind) {
          case _drawPath:
            if (index >= 0 && index < paths.length) {
              _paintPath(canvas, paths[index], nested: nested);
            }
          case _drawImage:
            if (index >= 0 &&
                index < decodedImages.length &&
                index < images.length) {
              final image = decodedImages[index];
              if (image != null) _paintImage(canvas, images[index], image);
            }
          case _pushOpacity:
            canvas.saveLayer(
              null,
              Paint()
                ..color = Color.fromRGBO(0, 0, 0, command.opacity)
                ..blendMode =
                    _layerBlendModes.elementAtOrNull(index) ??
                    BlendMode.srcOver,
            );
            scopes.add(command);
          case _pushClip:
            canvas.save();
            scopes.add(command);
            if (index >= 0 && index < clips.length) {
              canvas.clipPath(_toUiClipPath(clips[index]));
            }
          case _pushEffect:
            final effect = groupEffects.elementAtOrNull(index);
            if (effect != null) {
              _beginEffects(canvas, effect.mask, effect.blur);
              scopes.add(command);
            }
          case _popEffect:
            final scope = scopes.lastOrNull;
            if (scope?.kind == _pushEffect && scope!.index == index) {
              scopes.removeLast();
              final effect = groupEffects[index];
              _endEffects(canvas, effect.mask, effect.blur);
            }
          case _popOpacity:
            if (scopes.lastOrNull?.kind == _pushOpacity) {
              scopes.removeLast();
              canvas.restore();
            }
          case _popClip:
            final scope = scopes.lastOrNull;
            if (scope != null &&
                scope.kind == _pushClip &&
                scope.index == index) {
              scopes.removeLast();
              canvas.restore();
            }
        }
      }
    } finally {
      // 畸形命令或几何重放异常时，归还本列表使用的所有保存层。
      while (canvas.getSaveCount() > initialSaveCount) {
        canvas.restore();
      }
    }
  }

  /// 绘制已解码的图片，使用完整仿射变换，并依次应用模糊和遮罩。
  void _paintImage(Canvas canvas, SvgImage image, ui.Image decoded) {
    _beginEffects(canvas, image.mask, image.blur);
    canvas.save();
    canvas.transform(affineToMatrix4(image.matrix));
    canvas.drawImageRect(
      decoded,
      Rect.fromLTWH(0, 0, decoded.width.toDouble(), decoded.height.toDouble()),
      Rect.fromLTWH(image.x, image.y, image.width, image.height),
      Paint(),
    );
    canvas.restore();
    _endEffects(canvas, image.mask, image.blur);
  }

  /// Opens a compositing scope for the owned mask and filter. / 为所属遮罩和滤镜打开合成边界。
  void _beginEffects(Canvas canvas, SvgMask? mask, SvgBlur? blur) {
    if (blur == null && mask == null) return;
    canvas.save();
    if (mask != null) {
      final maskRect = Rect.fromLTWH(mask.x, mask.y, mask.width, mask.height);
      canvas
        ..clipRect(maskRect)
        ..saveLayer(maskRect, Paint());
    }
    if (blur != null) _beginBlur(canvas, blur);
  }

  /// Applies group coverage to the completed drawing and closes the scope. / 对已合成内容应用遮罩并关闭边界。
  void _endEffects(Canvas canvas, SvgMask? mask, SvgBlur? blur) {
    if (blur == null && mask == null) return;
    if (blur != null) _endBlur(canvas, blur);
    if (mask != null) {
      final maskRect = Rect.fromLTWH(mask.x, mask.y, mask.width, mask.height);
      canvas.saveLayer(maskRect, _maskCoveragePaint(mask.kind));
      // The black backdrop includes source alpha in luminance coverage. / 黑底让亮度覆盖度同时包含内容透明度。
      if (mask.kind == 0) {
        canvas.drawColor(const Color(0xff000000), BlendMode.src);
      }
      _paintCommands(canvas, mask.paths, mask.commands, nested: true);
      canvas
        ..restore()
        ..restore();
    }
    canvas.restore();
  }

  /// Luminance coefficients used to turn a `<mask>`'s rendered content into
  /// coverage, per SVG's `luminanceToAlpha`.
  ///
  /// Matrix layout and the `dstIn` + [ColorFilter.matrix] technique below are
  /// adapted from `full_svg_flutter` (MIT), file
  /// `benchmark/baseline_f/full_svg_flutter_lib/src/animation/animated_svg_painter_mask_luminance.dart`,
  /// function `_createLuminanceMaskPaint`. That implementation uses the sRGB
  /// coefficients (0.2126/0.7152/0.0722); the values here are SVG 1.1's
  /// `feColorMatrix type="luminanceToAlpha"` constants — the difference is
  /// below one 8-bit level and either is defensible.
  ///
  /// 把 `<mask>` 渲染内容转成覆盖度所用的亮度系数，对应 SVG 的
  /// `luminanceToAlpha`。
  ///
  /// 下面矩阵的排布以及 `dstIn` + [ColorFilter.matrix] 的做法改编自
  /// `full_svg_flutter`（MIT），文件
  /// `benchmark/baseline_f/full_svg_flutter_lib/src/animation/animated_svg_painter_mask_luminance.dart`
  /// 的 `_createLuminanceMaskPaint` 函数。该实现用的是 sRGB 系数
  /// （0.2126/0.7152/0.0722）；这里用的是 SVG 1.1 `feColorMatrix
  /// type="luminanceToAlpha"` 的常量——两者差异小于 8 位色阶的 1，均可接受。
  static const double _luminanceR = 0.2125;
  static const double _luminanceG = 0.7154;
  static const double _luminanceB = 0.0721;

  /// Highest pattern tile resolution, in device pixels per axis. Caps the
  /// `toImageSync` allocation for pathological `<pattern>` tile sizes.
  ///
  /// 图案贴片的最大分辨率（每轴设备像素）。为异常大的 `<pattern>` 贴片尺寸
  /// 兜住 `toImageSync` 的内存分配。
  static const int _maxPatternTilePx = 1024;

  /// Clips the composited blur to its filter region. / 将合成后的模糊输出裁到滤镜区域。
  void _beginBlur(Canvas canvas, SvgBlur blur) {
    final region = blur.region;
    if (region != null) {
      canvas.save();
      if (region.length == 4) {
        canvas.clipRect(
          Rect.fromLTRB(region[0], region[1], region[2], region[3]),
        );
      } else {
        canvas.clipPath(
          ui.Path()
            ..moveTo(region[0], region[1])
            ..lineTo(region[2], region[3])
            ..lineTo(region[4], region[5])
            ..lineTo(region[6], region[7])
            ..close(),
        );
      }
    }
    canvas.saveLayer(
      null,
      Paint()
        ..imageFilter = ui.ImageFilter.blur(
          sigmaX: blur.stdDevX,
          sigmaY: blur.stdDevY,
        ),
    );
  }

  /// Composites the filtered content and restores its region clip. / 合成滤镜内容并还原区域裁剪。
  void _endBlur(Canvas canvas, SvgBlur blur) {
    canvas.restore();
    if (blur.region != null) canvas.restore();
  }

  /// Paints one [SvgPath], honoring its inherited mask and Gaussian blur.
  ///
  /// [nested] is set when painting mask content or pattern-tile content: those
  /// sub-display-lists are drawn plainly (no further clip/mask/blur/pattern
  /// recursion) — see xvg CLAUDE.md for the documented limitation.
  ///
  /// 绘制单个 [SvgPath]，并应用其继承的遮罩与高斯模糊。
  ///
  /// 绘制遮罩内容或图案贴片内容时置 [nested]：这些子显示列表按朴素方式绘制
  /// （不再递归处理裁剪/遮罩/模糊/图案）——限制说明见 xvg CLAUDE.md。
  void _paintPath(Canvas canvas, SvgPath path, {bool nested = false}) {
    final uiPath = _toUiPath(path);
    uiPath.fillType = path.evenOdd
        ? ui.PathFillType.evenOdd
        : ui.PathFillType.nonZero;

    final effects = path.effects;
    final blur = nested ? null : effects?.blur;
    final mask = nested ? null : effects?.mask;
    final needsSave = blur != null || mask != null;

    if (needsSave) canvas.save();
    // Layer nesting follows SVG's filter -> mask pipeline: the mask
    // destination layer opens FIRST (outer) and the blur layer opens SECOND
    // (inner, nested inside it), so closing the blur layer composites
    // blurred content into the mask-destination layer, and the mask is then
    // applied to that already-blurred result — i.e. `Mask(Blur(content))`,
    // not `Blur(Mask(content))`.
    //
    // 图层嵌套遵循 SVG 的 filter -> mask 管线：遮罩目标图层*先*开（外层），
    // 模糊图层*后*开（内层，嵌套其中）——这样关闭模糊图层时，模糊后的内容
    // 会合成进遮罩目标图层，遮罩随后作用于这个已经模糊过的结果，即
    // `Mask(Blur(content))`，而非 `Blur(Mask(content))`。
    final Rect? maskRect = mask == null
        ? null
        : Rect.fromLTWH(mask.x, mask.y, mask.width, mask.height);
    if (mask != null) {
      canvas
        ..clipRect(maskRect!)
        ..saveLayer(maskRect, Paint());
    }
    if (blur != null) _beginBlur(canvas, blur);

    final stroke = path.strokeStyle;
    final pathMatrix = stroke?.matrix;
    if (pathMatrix != null) {
      canvas.save();
      canvas.transform(affineToMatrix4(pathMatrix));
    }

    void paintFill() {
      if (!path.hasFill) return;
      final shader = _fillShader(path);
      canvas.drawPath(
        uiPath,
        shader != null
            ? (Paint()
                ..style = PaintingStyle.fill
                ..shader = shader)
            : (Paint()
                ..style = PaintingStyle.fill
                ..color = Color(path.fillArgb)),
      );
    }

    void paintStroke() {
      if (!path.hasStroke) return;
      final shader = _strokeShader(path);
      final flags = stroke?.flags ?? 0;
      final paint = Paint();
      if (shader != null) {
        paint.shader = shader;
      } else {
        paint.color = Color(path.strokeArgb);
      }
      if (flags & _strokeOutline == 0) {
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = path.strokeWidth;
        if (stroke != null) {
          paint
            ..strokeCap = StrokeCap.values[flags & 3]
            ..strokeJoin = StrokeJoin.values[(flags >> 2) & 3]
            ..strokeMiterLimit = stroke.miterLimit;
        }
      }
      final geometry = stroke?.geometry;
      final strokePath = geometry == null
          ? uiPath
          : _replay(geometry.verbs, geometry.points);
      canvas.drawPath(strokePath, paint);
    }

    if (path.strokeFirst) {
      paintStroke();
      paintFill();
    } else {
      paintFill();
      paintStroke();
    }
    if (pathMatrix != null) canvas.restore();

    // Closing the blur layer first composites the blurred content into the
    // mask-destination layer beneath it (or straight onto the canvas when
    // there's no mask) — see the layer-nesting comment above.
    //
    // 先关闭模糊图层，会把模糊后的内容合成进下方的遮罩目标图层（无遮罩时
    // 则直接合成到画布上）——见上方图层嵌套的注释。
    if (blur != null) _endBlur(canvas, blur);
    if (mask != null) {
      // Composite the mask's own content as coverage: its luminance (or alpha)
      // becomes the destination layer's alpha via BlendMode.dstIn.
      // 把遮罩自身内容作为覆盖度合成：经 BlendMode.dstIn，其亮度（或 alpha）
      // 成为目标图层的 alpha。
      canvas.saveLayer(maskRect, _maskCoveragePaint(mask.kind));
      // 黑底让非预乘 RGB 包含内容 alpha，供亮度矩阵取覆盖度。
      if (mask.kind == 0) {
        canvas.drawColor(const Color(0xff000000), BlendMode.src);
      }
      _paintCommands(canvas, mask.paths, mask.commands, nested: true);
      canvas
        ..restore()
        ..restore();
    }
    if (needsSave) canvas.restore();
  }

  /// Paint that turns the layer it wraps into coverage for the layer beneath:
  /// luminance ([kind] 0) or plain alpha ([kind] 1).
  ///
  /// 把所包裹图层转成下层覆盖度的 Paint：亮度（[kind] 为 0）或直接取 alpha
  /// （[kind] 为 1）。
  Paint _maskCoveragePaint(int kind) {
    final paint = Paint()..blendMode = BlendMode.dstIn;
    if (kind == 0) {
      paint.colorFilter = const ColorFilter.matrix(<double>[
        0, 0, 0, 0, 0, //
        0, 0, 0, 0, 0, //
        0, 0, 0, 0, 0, //
        _luminanceR, _luminanceG, _luminanceB, 0, 0,
      ]);
    }
    return paint;
  }

  /// Shader for a pattern/gradient pair: pattern wins when present, else the
  /// gradient, else null (flat color). Shared by [_fillShader]/[_strokeShader]
  /// since fill and stroke resolve identically once each has picked out its
  /// own pattern/gradient. / 图案/渐变二元组对应的 shader：有图案则优先图案，
  /// 否则用渐变，都没有则返回 null（纯色）。填充与描边一旦各自取出了自己的
  /// 图案/渐变，解析方式完全相同，故由 [_fillShader]/[_strokeShader] 共用。
  ui.Shader? _paintShader(
    SvgPattern? pattern,
    SvgGradient? gradient,
    List<double>? pathMatrix,
  ) {
    if (pattern != null) return _buildPatternShader(pattern, pathMatrix);
    return gradient == null ? null : _buildGradientShader(gradient);
  }

  /// Shader for [path]'s fill: its pattern if it has one, else its gradient,
  /// else null (flat color). / [path] 填充所用的 shader：优先图案，其次渐变，
  /// 都没有则返回 null（纯色）。
  ui.Shader? _fillShader(SvgPath path) => _paintShader(
    path.effects?.fillPattern,
    path.fillGradient,
    path.strokeStyle?.matrix,
  );

  /// Shader for [path]'s stroke. / [path] 描边所用的 shader。
  ui.Shader? _strokeShader(SvgPath path) => _paintShader(
    path.effects?.strokePattern,
    path.strokeGradient,
    path.strokeStyle?.matrix,
  );

  /// Rasterizes a [SvgPattern]'s tile into a [ui.Image] and wraps it in a
  /// repeating [ui.ImageShader].
  ///
  /// The tile is recorded at a resolution derived from the pattern→absolute
  /// matrix's scale (capped at [_maxPatternTilePx]) so it stays crisp under
  /// the display list's own scaling, then the shader matrix maps image pixels
  /// back into absolute space.
  ///
  /// 把 [SvgPattern] 的贴片光栅化为 [ui.Image]，包成重复平铺的
  /// [ui.ImageShader]。
  ///
  /// 贴片按图案→绝对空间矩阵的缩放量决定分辨率（上限 [_maxPatternTilePx]），
  /// 以便在显示列表自身缩放下保持清晰；shader 矩阵再把图像像素映射回绝对空间。
  ui.Shader _buildPatternShader(SvgPattern pattern, List<double>? pathMatrix) {
    final m = pattern.matrix;
    final absolute = pathMatrix == null ? m : concatAffine(pathMatrix, m);
    final scaleX = _hypot(absolute[0], absolute[1]);
    final scaleY = _hypot(absolute[2], absolute[3]);
    final pxW = (pattern.width * scaleX).ceil().clamp(1, _maxPatternTilePx);
    final pxH = (pattern.height * scaleY).ceil().clamp(1, _maxPatternTilePx);

    final tileKey = '${pattern.id}@${pxW}x$pxH';
    var image = _patternTileCache?[tileKey];
    if (image == null) {
      final recorder = ui.PictureRecorder();
      final tileCanvas = Canvas(recorder)
        ..scale(pxW / pattern.width, pxH / pattern.height);
      _paintCommands(tileCanvas, pattern.paths, pattern.commands, nested: true);
      // The tile's display list exists only to be rasterized into `image`,
      // and nothing keeps it afterwards — but a dropped `ui.Picture` still
      // holds its native display list until the GC finalizes it. With a
      // `_maxPatternTilePx` tile this pairs with a rasterization of up to
      // 1024x1024x4 bytes, so the recorder is closed out explicitly instead
      // of being left on the finalizer queue.
      //
      // 贴片的显示列表只是为了光栅化成 `image`，之后没人再用——但被丢弃的
      // `ui.Picture` 在 GC 回收 finalizer 之前仍占着原生显示列表。在
      // `_maxPatternTilePx` 上限下它对应一次最大 1024x1024x4 字节的光栅化，
      // 所以这里显式收尾，而不是把它扔进 finalizer 队列。
      final tilePicture = recorder.endRecording();
      try {
        image = tilePicture.toImageSync(pxW, pxH);
      } finally {
        tilePicture.dispose();
      }
      _patternTileCache?[tileKey] = image;
    }

    // Placement applies only when mapping tile pixels back to the path.
    // 贴片的位置只在图像像素映射回路径时应用。
    final full = concatAffine(m, <double>[
      pattern.width / pxW,
      0,
      0,
      pattern.height / pxH,
      pattern.x,
      pattern.y,
    ]);
    return ui.ImageShader(
      image,
      TileMode.repeated,
      TileMode.repeated,
      affineToMatrix4(full),
    );
  }

  /// `sqrt(a² + b²)`, the magnitude of one affine basis vector.
  /// `sqrt(a² + b²)`，仿射变换某个基向量的模长。
  double _hypot(double a, double b) => math.sqrt(a * a + b * b);

  /// Replays an [SvgClip]'s verbs/points into a [ui.Path] usable with
  /// [Canvas.clipPath]. / 把 [SvgClip] 的动词/坐标重放为可供
  /// [Canvas.clipPath] 使用的 [ui.Path]。
  ui.Path _toUiClipPath(SvgClip clip) {
    final path = _replay(clip.verbs, clip.points);
    path.fillType = clip.evenOdd
        ? ui.PathFillType.evenOdd
        : ui.PathFillType.nonZero;
    return path;
  }

  /// Builds a [ui.Shader] from a resolved [SvgGradient] (linear or radial).
  ///
  /// This was a real gap fixed 2026-08-25: `parse_svg` (`rust/src/api/svg.rs`)
  /// already resolves `<linearGradient>`/`<radialGradient>` fills/strokes into
  /// [SvgPath.fillGradient]/[SvgPath.strokeGradient] with full stop lists, but
  /// this Dart recorder never read those fields — it always painted with
  /// [SvgPath.fillArgb]/[SvgPath.strokeArgb], which `paint_argb` (Rust side)
  /// only ever fills with the gradient's *first* stop color as a fallback.
  /// The result: every gradient fill rendered as a flat single color instead
  /// of a real gradient, even though the Rust side had already done the hard
  /// geometry work.
  ///
  /// Linear: [SvgGradient.x1]/[y1]/[x2]/[y2] are already baked into absolute
  /// space by the Rust side, so they map directly to [ui.Gradient.linear]'s
  /// `from`/`to`. Radial: [x1]/[y1] is the local-space focal point,
  /// [x2]/[y2] the local-space center, [radius] the local-space radius, and
  /// [SvgGradient.matrix] (`[a, b, c, d, e, f]`) is the local→absolute affine
  /// that must be supplied as `matrix4` — see the field docs on
  /// [SvgGradient] (`lib/src/rust/api/svg.dart`) for why radial can't bake
  /// the transform into its endpoints the way linear does.
  ///
  /// 从已解析的 [SvgGradient]（线性或径向）构建 [ui.Shader]。
  ///
  /// 这是 2026-08-25 修复的一个真实缺口：`parse_svg`
  /// （`rust/src/api/svg.rs`）已经把 `<linearGradient>`/`<radialGradient>`
  /// 的填充/描边解析进 [SvgPath.fillGradient]/[SvgPath.strokeGradient]（带完整
  /// 色标列表），但这个 Dart 录制器从未读取过这些字段——一直用
  /// [SvgPath.fillArgb]/[SvgPath.strokeArgb] 绘制，而 Rust 侧的 `paint_argb`
  /// 对渐变只回退取*首个*色标颜色。结果：所有渐变填充都渲染成单一纯色，
  /// 尽管 Rust 侧已经做完了几何解析的硬活。
  ui.Shader _buildGradientShader(SvgGradient gradient) {
    final tileMode = switch (gradient.spread) {
      1 => TileMode.mirror,
      2 => TileMode.repeated,
      _ => TileMode.clamp,
    };
    var colors = gradient.stops.map((s) => Color(s.colorArgb)).toList();
    final stops = gradient.stops.map((s) => s.offset).toList();
    // ui.Gradient requires at least 2 colors; a single-stop gradient (SVG
    // allows this, degenerate as it is) is rendered as that stop's flat
    // color by duplicating it, rather than crashing.
    //
    // ui.Gradient 至少需要 2 个颜色；单色标渐变（SVG 语法允许，虽属退化用法）
    // 通过复制该色标渲染为该颜色的纯色，而非直接崩溃。
    if (colors.length < 2) {
      colors = colors.isEmpty
          ? const [Color(0xFF000000), Color(0xFF000000)]
          : [colors[0], colors[0]];
    }
    final matrix = gradient.matrix;
    final matrix4 = matrix.isEmpty ? null : affineToMatrix4(matrix);
    if (gradient.kind == 1) {
      return ui.Gradient.radial(
        Offset(gradient.x2, gradient.y2),
        gradient.radius,
        colors,
        stops.length >= 2 ? stops : null,
        tileMode,
        matrix4,
        Offset(gradient.x1, gradient.y1),
      );
    }
    return ui.Gradient.linear(
      Offset(gradient.x1, gradient.y1),
      Offset(gradient.x2, gradient.y2),
      colors,
      stops.length >= 2 ? stops : null,
      tileMode,
      matrix4,
    );
  }

  /// Replays a flattened [SvgPath]'s verbs/points into a [ui.Path].
  ///
  /// Points are already in absolute space (baked in by Rust via
  /// `abs_transform`), so no additional transform is applied here.
  ///
  /// 把扁平化的 [SvgPath] 动词/坐标重放为 [ui.Path]。点已在绝对空间
  /// （Rust 侧已用 `abs_transform` 烘焙），此处无需再做变换。
  ui.Path _toUiPath(SvgPath path) => _replay(path.verbs, path.points);

  /// Replays a verb/point stream (the encoding shared by [SvgPath] and
  /// [SvgClip]) into a [ui.Path].
  ///
  /// Typed as [Uint8List]/[Float32List] rather than `List<int>`/`List<double>`
  /// on purpose — that is what the FFI bridge actually produces, and reading
  /// through the `List` interface instead makes every element access an
  /// interface call returning a boxed value. An indexed loop is used over
  /// `for (final verb in verbs)` for the same reason: no iterator allocation.
  ///
  /// 刻意声明为 [Uint8List]/[Float32List] 而非 `List<int>`/`List<double>`——
  /// FFI 桥产出的本来就是这两种类型，而经由 `List` 接口读取会让每次元素访问都变成
  /// 一次返回装箱值的接口调用。用带下标的循环而不是 `for (final verb in verbs)`
  /// 也是同一个理由：不分配迭代器。
  ui.Path _replay(Uint8List verbs, Float32List points) {
    final uiPath = ui.Path();
    var i = 0;
    for (var v = 0; v < verbs.length; v++) {
      final verb = verbs[v];
      switch (verb) {
        case 0: // move
          uiPath.moveTo(points[i], points[i + 1]);
          i += 2;
        case 1: // line
          uiPath.lineTo(points[i], points[i + 1]);
          i += 2;
        case 2: // quad
          uiPath.quadraticBezierTo(
            points[i],
            points[i + 1],
            points[i + 2],
            points[i + 3],
          );
          i += 4;
        case 3: // cubic
          uiPath.cubicTo(
            points[i],
            points[i + 1],
            points[i + 2],
            points[i + 3],
            points[i + 4],
            points[i + 5],
          );
          i += 6;
        case 4: // close
          uiPath.close();
        default:
          break;
      }
    }
    return uiPath;
  }
}

/// Renders a static SVG (no animation) through the Rust `usvg` parser.
///
/// Parses [source] via FFI. Eligible native SVGs use a background CPU raster;
/// the remaining documents use a cached [ui.Picture]. Use [Xvg] to detect
/// animated documents and dispatch to the animated renderer.
///
/// 通过 Rust `usvg` 解析器渲染静态（无动画）SVG。符合条件的原生图稿在后台 CPU
/// 预渲染，其余使用缓存的 [ui.Picture]。用 [Xvg] 自动识别并分发动画图稿。
///
/// This explicit Rust path skips `<text>`; use Xvg or AnimatedXvg for text.
/// 此显式 Rust 路径跳过 `<text>`；含文字的源请用 Xvg 或 AnimatedXvg。
///
/// Example:
/// ```dart
/// StaticXvg('<svg ...>...</svg>', width: 48, height: 48)
/// ```
class StaticXvg extends StatefulWidget {
  /// Creates the Rust-backed static SVG renderer. / 创建 Rust 静态 SVG 渲染器。
  const StaticXvg(
    this.source, {
    super.key,
    this.pixelSnap = XvgPixelSnap.auto,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
    this.alignment = Alignment.center,
    this.colorFilter,
    this.theme,
    this.errorBuilder,
  });

  /// Raw static SVG markup (no `<animate>`). / 原始静态 SVG 源（无 `<animate>`）。
  final String source;

  /// Composition alignment; auto enables it for mask/clip risk or bitmap rendering. Only positive
  /// axis-aligned scaling and translation apply; visual edges move <1 physical
  /// pixel. Layout, hit tests and semantics retain their original positions.
  /// See [XvgPixelSnap] for an example.
  /// 合成对齐默认 auto，有遮罩/裁剪风险或使用位图渲染时开启；仅平移及轴对齐正缩放生效，边缘
  /// 视觉修正 <1 物理像素；布局、点击及语义保留原位置，示例见 [XvgPixelSnap]。
  final XvgPixelSnap pixelSnap;

  /// Target width; null uses the SVG's intrinsic width. / 目标宽度，null 用固有宽。
  final double? width;

  /// Target height; null uses the SVG's intrinsic height. / 目标高度，null 用固有高。
  final double? height;

  /// How the picture is inscribed into the box. / picture 如何适配到盒子。
  final BoxFit fit;

  /// Alignment within the box. / 在盒子内的对齐方式。
  final AlignmentGeometry alignment;

  /// Optional recolor filter. / 可选的重着色滤镜。
  final ColorFilter? colorFilter;

  /// Theme controlling `currentColor`; defaults to opaque black. Mirrors
  /// [AnimatedXvg]'s `theme` param for API consistency across the animated
  /// and static paths.
  ///
  /// 控制 `currentColor` 的主题；默认不透明黑色。与 [AnimatedXvg] 的 `theme`
  /// 参数保持一致的 API 形状，覆盖动画与静态两条路径。
  final XvgTheme? theme;

  /// Builder shown when parsing/recording throws (bad SVG, FFI error, etc.).
  ///
  /// 解析/录制抛错时（非法 SVG、FFI 错误等）展示的兜底构建器。
  final Widget Function(BuildContext, Object, StackTrace)? errorBuilder;

  // Cheap syntactic sniff (mirrors AnimationDetector's approach) so the
  // overwhelmingly common no-image case stays on the fully-sync build path
  // with zero added cost — only sources that might embed a bitmap (or that
  // are large enough to parse on a worker) pay for the async branch below.
  //
  // 廉价语法级嗅探（思路同 AnimationDetector），让绝大多数无图片的场景保持
  // 全同步 build 路径、零额外开销——只有可能内嵌位图的源（或大到要交给
  // worker 解析的源）才走下面的异步分支。
  static final RegExp _imagePattern = RegExp(
    r'<image[\s>]',
    caseSensitive: false,
  );

  /// Retains a parsed raster source for the lifetime of the widget. / 在组件生命周期内保留预渲染解析源。
  @override
  State<StaticXvg> createState() => _StaticXvgState();
}

/// Coordinates the static mount and keeps raster scenes out of the Picture cache. / 协调静态挂载，并使预渲染源独立于 Picture 缓存。
class _StaticXvgState extends State<StaticXvg> {
  /// The native tree of the mounted SVG, if admitted for CPU rendering. / 已挂载并获准 CPU 渲染的原生解析树。
  _StaticAsset? _raster;

  /// Pending source resolution, reused across parent rebuilds. / 待完成的源解析，跨父组件重建复用。
  Future<_StaticAsset>? _pending;

  /// Retains a completed future's asset until its widget is built. / 保留已完成 Future 的资源直到组件构建。
  XvgRasterSourceLease? _awaited;

  /// Preserves the CPU presenter across loading wrappers and theme changes. / 跨加载包装层和主题切换保留 CPU 呈现组件。
  GlobalKey? _presenter;

  /// The same-tree vector fallback, allocated only if needed. / 仅在需要时生成的同树向量回退。
  Future<RustSvgPictureInfo>? _fallback;

  /// Invalidates the retained renderer input on a source or currentColor change. / 源或 currentColor 变化时使保留的渲染输入失效。
  @override
  void didUpdateWidget(StaticXvg oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.theme?.currentColor != widget.theme?.currentColor) {
      _pending = null;
      _awaited?.release();
      _awaited = null;
      _fallback = null;
    }
  }

  /// Releases mounted and completed-but-unbuilt leases. / 释放已挂载及已完成但尚未构建的租约。
  @override
  void dispose() {
    _raster?.raster?.release();
    _awaited?.release();
    super.dispose();
  }

  /// Attaches a lease before a completed result waits for the next Flutter frame. / 结果等待 Flutter 下一帧前先领取租约。
  Future<_StaticAsset> _track(Future<_StaticAsset> task) {
    late final Future<_StaticAsset> future;
    future = task.then((asset) {
      if (mounted && identical(_pending, future)) {
        _awaited = asset.raster?..retain();
      }
      return asset;
    });
    return _pending = future;
  }

  /// Resolves the native path while preserving the cold-mount budget for small SVGs. / 解析原生渲染路径，同时保留小 SVG 的冷挂载预算。
  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final currentColorArgb = widget.theme?.currentColor.toARGB32();
    final key = (source, currentColorArgb);
    if (_raster case final raster?) {
      if (raster.key == key) {
        final pending = _pending;
        return pending == null
            ? _buildFromAsset(context, raster)
            : _buildAsync(context, pending);
      }
    }
    final cache = RustXvgPictureCache.instance;
    // "Cheap" is relative: a regex that finds no match has to scan the whole
    // source, and during a scroll every visible icon rebuilds repeatedly while
    // its picture is already cached. So the cache lookup goes first and the
    // sniff only runs on a genuine miss (measured with `LIB=micro`: the sniff
    // costs 0.287us per icon, the lookup it replaces 0.079us).
    //
    // "廉价"是相对的：匹配不到的正则必须扫完整个源，而滚动过程中每个可见图标
    // 会在 picture 已缓存的情况下反复重建。因此先查缓存，只有真正未命中才做
    // 嗅探（`LIB=micro` 实测：嗅探单图标 0.287us，取代它的查找 0.079us）。
    if (_pending case final pending?) return _buildAsync(context, pending);
    final cpu = cache._peekRaster(key);
    if (cpu != null) return _buildFromAsset(context, cpu);
    final cached = cache._peekForWidget(source, currentColorArgb);
    if (cached != null) return _buildFromAsset(context, _vectorAsset(cached));
    if (_shouldParseAsync(source) ||
        StaticXvg._imagePattern.hasMatch(source) ||
        (!kIsWeb && _dashPattern.hasMatch(source))) {
      return _buildAsync(
        context,
        _track(cache._prepareWidgetAsync(source, currentColorArgb)),
      );
    }
    // A genuine cold miss with no embedded image: normally fully synchronous,
    // but only while this frame's ColdMountFrameBudget still has room — see
    // its class doc. The overwhelming common case (a handful of misses, or
    // none) never touches the budget-exhausted branch at all.
    //
    // 真正的冷未命中且不含内嵌图片：正常情况下全同步，但仅限本帧的
    // ColdMountFrameBudget 还有余量时——见其类文档。绝大多数寻常情况（少量
    // 未命中甚至没有）根本不会碰到预算耗尽这个分支。
    final budget = ColdMountFrameBudget.instance;
    if (budget.hasRoom) {
      return _buildSync(context, currentColorArgb, budget);
    }
    return _buildAsync(
      context,
      _track(
        budget.runDeferred(
          () => cache._prepareWidgetSync(source, currentColorArgb),
          key: (source, currentColorArgb),
          owner: context,
          isActive: () => context.mounted,
        ),
      ),
    );
  }

  /// Fully-synchronous build path for sources with no `<image>` tag, run
  /// through [budget] so its wall-clock cost counts against this frame's
  /// time budget.
  ///
  /// 无 `<image>` 标签源的全同步 build 路径，经 [budget] 执行，使其耗时计入
  /// 本帧的时间预算。
  Widget _buildSync(
    BuildContext context,
    int? currentColorArgb,
    ColdMountFrameBudget budget,
  ) {
    final _StaticAsset asset;
    try {
      asset = budget.runNow(
        () => RustXvgPictureCache.instance._prepareWidgetSync(
          widget.source,
          currentColorArgb,
        ),
      );
    } catch (error, stackTrace) {
      return _buildError(context, error, stackTrace);
    }
    return _buildFromAsset(context, asset);
  }

  /// Shared async build path: waits on [future] behind a [FutureBuilder],
  /// showing a blank placeholder while pending and [errorBuilder] (or the
  /// same placeholder) on failure. Used by the large-source worker parse, the
  /// `<image>`-embedding decode path and [budget]-deferred cold renders —
  /// same waiting shape, different reason for waiting.
  ///
  /// 共用的异步 build 路径：在 [FutureBuilder] 之后等待 [future]，等待期间
  /// 显示空白占位符，失败时用 [errorBuilder]（或同一占位符）。大源 worker
  /// 解析、`<image>` 内嵌解码路径与 [budget] 推迟的冷渲染都用它——等待的
  /// 形状相同，等待的原因不同。
  Widget _buildAsync(BuildContext context, Future<_StaticAsset> future) {
    return FutureBuilder<_StaticAsset>(
      future: future,
      builder: (context, snapshot) {
        final done = snapshot.connectionState == ConnectionState.done;
        if (snapshot.hasError && (done || kIsWeb)) {
          return _buildError(
            context,
            snapshot.error!,
            snapshot.stackTrace ?? StackTrace.empty,
          );
        }
        final asset = snapshot.data;
        if (asset == null || (!done && asset.raster != null)) {
          final previous = _raster;
          if (previous != null) return _buildFromAsset(context, previous);
          return _placeholder();
        }
        final child = _buildFromAsset(context, asset);
        if (done) {
          _awaited?.release();
          _awaited = null;
          if (asset.raster == null) _pending = null;
        }
        return child;
      },
    );
  }

  /// Returns the loading space using the caller's requested dimensions. / 用调用方请求的尺寸保留加载空间。
  Widget _placeholder() => SizedBox(
    width: widget.width ?? _raster?.size.width,
    height: widget.height ?? _raster?.size.height,
  );

  /// Preserves StaticXvg's error callback and default empty box. / 保持 StaticXvg 的错误回调和默认空盒。
  Widget _buildError(BuildContext context, Object error, StackTrace stack) =>
      widget.errorBuilder?.call(context, error, stack) ?? _placeholder();

  /// Displays the chosen asset and keeps its native source for resizes. / 显示选中的渲染输入，并保留原生源以供尺寸更新。
  Widget _buildFromAsset(BuildContext context, _StaticAsset asset) {
    if (asset.picture case final picture?) {
      _raster?.raster?.release();
      _raster = null;
      return _buildFromInfo(context, picture);
    }
    final source = asset.raster!;
    if (!identical(_raster?.raster, source)) {
      source.retain();
      _raster?.raster?.release();
      _raster = asset;
      _fallback = null;
    }
    return XvgCpuRasterView(
      key: _presenter ??= GlobalKey(),
      source: source,
      preferredSize: Size(
        widget.width ?? asset.size.width,
        widget.height ?? asset.size.height,
      ),
      intrinsicSize: asset.size,
      fit: widget.fit,
      alignment: widget.alignment.resolve(Directionality.maybeOf(context)),
      colorFilter: widget.colorFilter,
      pixelSnap: widget.pixelSnap,
      fallback: (context) => FutureBuilder<RustSvgPictureInfo>(
        future: _fallback ??= RustXvgPictureCache.instance._recoverVector(
          asset,
        ),
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return _buildError(
              context,
              snapshot.error!,
              snapshot.stackTrace ?? StackTrace.empty,
            );
          }
          if (snapshot.data case final info?) {
            return _buildFromInfo(context, info);
          }
          return SizedBox(
            width: widget.width ?? asset.size.width,
            height: widget.height ?? asset.size.height,
          );
        },
      ),
    );
  }

  /// Shared layout/paint wiring once a [RustSvgPictureInfo] is in hand,
  /// whether it arrived synchronously or via one of the async paths.
  ///
  /// 拿到 [RustSvgPictureInfo] 之后共用的布局/绘制逻辑，无论它是同步拿到的
  /// 还是走某条异步路径拿到的。
  Widget _buildFromInfo(BuildContext context, RustSvgPictureInfo info) {
    final resolved = widget.alignment.resolve(Directionality.maybeOf(context));
    final fit = widget.fit;
    final preferredSize = Size(
      widget.width ?? info.size.width,
      widget.height ?? info.size.height,
    );

    final painter = _RustPicturePainter(
      picture: info.picture,
      pictureSize: info.size,
      contentBounds: info.contentBounds,
      fit: fit,
      alignment: resolved,
    );
    // No `SizedBox` wrapper: a childless `CustomPaint` already sizes itself to
    // `size` via `RenderCustomPaint.computeSizeForNoChild` ->
    // `constraints.constrain(preferredSize)`, which is what a
    // `SizedBox` with the same dimensions produced — identically under
    // tight, loose and parent-tighter-than-icon constraints alike. It was a
    // `RenderConstrainedBox` per icon that could not change a pixel, inflated,
    // attached, laid out and walked once per cell per appearance in a scrolling
    // grid. Same removal, same reasoning as the animated path — see
    // `animation/animated_svg_widget.dart`, whose
    // `test/animation/widget_tree_depth_test.dart` pins the size equivalence
    // across every constraint regime.
    //
    // 不套 `SizedBox`：无 child 的 `CustomPaint` 本就通过
    // `RenderCustomPaint.computeSizeForNoChild` -> `constraints.constrain(
    // preferredSize)` 把自己撑到 `size`，与用相同尺寸套 `SizedBox` 的结果
    // 完全相同——紧约束、松约束、父级比图标更紧三种情形都一致。
    // 它此前只是每个图标一个不可能改变任何像素的 `RenderConstrainedBox`，而在滚动
    // 网格里每格每次出现都要 inflate、attach、布局、遍历一遍。与动画路径是同一处
    // 移除、同一套理由——见 `animation/animated_svg_widget.dart`，其
    // `test/animation/widget_tree_depth_test.dart` 钉住了各约束状态下的尺寸等价性。
    final policy = xvgRasterCacheOverride;
    final candidate =
        policy != XvgRasterCacheOverride.disabled &&
        (policy == XvgRasterCacheOverride.enabled ||
            xvgReachesRasterThreshold(info.pathCount, info.pointCount));
    final filter = widget.colorFilter;
    // A filter can color transparent pixels anywhere in the clipped viewport.
    // 滤镜可能给裁剪后视口内的任意透明像素着色。
    final Widget child;
    if (candidate) {
      child = XvgRasterPaint(
        preferredSize: preferredSize,
        intrinsicSize: info.size,
        contentBounds: info.contentBounds,
        colorFilter: filter,
        fit: fit,
        alignment: resolved,
        painter: painter,
      );
    } else {
      final paint = CustomPaint(size: preferredSize, painter: painter);
      child = filter == null
          ? paint
          : svgViewportColorFiltered(
              child: paint,
              filter: filter,
              intrinsicSize: info.size,
              fit: fit,
              alignment: resolved,
            );
    }
    return pixelSnapBoundary(
      child: child,
      mode: widget.pixelSnap,
      hasRisk: info.hasPixelSnapRisk,
      intrinsicSize: info.size,
      fit: fit,
      alignment: resolved,
    );
  }
}

/// Paints a recorded [ui.Picture], scaling from [pictureSize] to the paint
/// box per [fit]/[alignment].
///
/// 绘制录制好的 [ui.Picture]，按 [fit]/[alignment] 从 [pictureSize] 缩放到绘制盒。
class _RustPicturePainter extends CustomPainter {
  /// Precomputes whether the picture is confined to its intrinsic viewport. / 预先判断内容是否位于固有视口内。
  _RustPicturePainter({
    required this.picture,
    required this.pictureSize,
    required Rect? contentBounds,
    required this.fit,
    required this.alignment,
  }) : _withinViewport =
           contentBounds != null &&
           contentBounds.isFinite &&
           svgRectEncloses(Offset.zero & pictureSize, contentBounds);

  /// Recorded SVG vector. / 录制好的 SVG 向量。
  final ui.Picture picture;

  /// Intrinsic viewport size. / 固有视口尺寸。
  final Size pictureSize;

  /// Widget fit. / 组件适配方式。
  final BoxFit fit;

  /// Placement of the fitted viewport. / 适配后视口的位置。
  final Alignment alignment;

  /// Whether Rust bounds prove containment at the intrinsic size. / Rust 边界是否证明内容在固有视口内。
  final bool _withinViewport;

  /// Replays the picture inside the fitted viewport and layout box. / 在适配视口与布局盒的交集内重放。
  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || pictureSize.isEmpty) return;
    final viewport = svgPaintViewport(pictureSize, size, fit, alignment);
    final sx = viewport.width / pictureSize.width;
    final sy = viewport.height / pictureSize.height;
    canvas.save();
    final box = Offset.zero & size;
    if (!_withinViewport || !svgRectEncloses(box, viewport)) {
      canvas.clipRect(viewport.intersect(box), doAntiAlias: false);
    }
    canvas
      ..translate(viewport.left, viewport.top)
      ..scale(sx, sy)
      ..drawPicture(picture)
      ..restore();
  }

  /// Compares replay inputs including the viewport proof. / 比较重放参数与视口包含判定。
  @override
  bool shouldRepaint(_RustPicturePainter old) =>
      old.picture != picture ||
      old.pictureSize != pictureSize ||
      old._withinViewport != _withinViewport ||
      old.fit != fit ||
      old.alignment != alignment;
}

/// Rasterizes [info]'s picture into a [width]x[height] [ui.Image], applying
/// [colorFilter] first if given — the pixel-producing counterpart to
/// [_RustPicturePainter]'s `CustomPainter.paint`, for a caller (
/// `SvgImageProvider`) that needs a raw [ui.Image] rather than something to
/// hand a [CustomPaint].
///
/// Uses the async [ui.Picture.toImage], not `toImageSync` — the async variant
/// hands back an already GPU-resident image via an IO-thread hop instead of
/// materializing host-side pixel data that then has to be re-uploaded, which
/// matters here because a caller doing this every animation frame (as
/// `SvgImageProvider`'s animated path does) would otherwise pay that
/// re-upload cost 24-30 times a second. See
/// https://github.com/flutter/flutter/issues/13498.
///
/// 把 [info] 的 picture 光栅化成一张 [width]x[height] 的 [ui.Image]，若给了
/// [colorFilter] 先应用它——是 [_RustPicturePainter] 的 `CustomPainter.paint`
/// 对应的"产出像素"版本，供需要原始 [ui.Image]（而非交给 [CustomPaint]）的调用方
/// （`SvgImageProvider`）使用。
///
/// 用异步的 [ui.Picture.toImage]，不用 `toImageSync`——异步版本经由 IO 线程跳转
/// 直接拿到已驻留 GPU 的图像，而不是先在宿主侧生成像素数据再重新上传；这里之所以
/// 要紧，是因为像 `SvgImageProvider` 的动画路径那样每个动画帧都调一次的调用方，
/// 否则就要每秒付 24~30 次这笔重新上传的成本。见
/// https://github.com/flutter/flutter/issues/13498。
Future<ui.Image> rasterizeSvgPicture(
  RustSvgPictureInfo info, {
  required int width,
  required int height,
  BoxFit fit = BoxFit.contain,
  Alignment alignment = Alignment.center,
  ColorFilter? colorFilter,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final w = width.toDouble();
  final h = height.toDouble();
  final size = Size(w, h);
  if (colorFilter != null) {
    final clip = svgPaintViewport(
      info.size,
      size,
      fit,
      alignment,
    ).intersect(Offset.zero & size);
    canvas
      ..clipRect(clip, doAntiAlias: false)
      ..saveLayer(clip, Paint()..colorFilter = colorFilter);
  }
  _RustPicturePainter(
    picture: info.picture,
    pictureSize: info.size,
    contentBounds: info.contentBounds,
    fit: fit,
    alignment: alignment,
  ).paint(canvas, size);
  if (colorFilter != null) canvas.restore();
  final framePicture = recorder.endRecording();
  try {
    return await framePicture.toImage(width, height);
  } finally {
    framePicture.dispose();
  }
}
