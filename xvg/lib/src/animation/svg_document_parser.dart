// Parses raw SVG source into the [SvgNode] tree using `package:xml` (a
// normal pubspec dependency, not vendored code — see xvg CLAUDE.md). Also
// computes the animated document's total timeline duration. Original
// implementation.
//
// This file is the ONLY place `package:xml` (or any other parsing-technology
// detail) is allowed to leak into: [parseAnimatedSvgDocument] is the single
// String-in / plain-data-out boundary between "how the SVG source gets
// turned into a timeline" and "how the timeline gets sampled + painted"
// (`smil_animation.dart`, `animated_svg_painter.dart`, `animated_svg_widget.dart`,
// and the `Xvg` dispatch in `xvg_widget.dart` only ever see [SvgDocument]/
// [SvgNode]/[SmilAnimation] — plain data classes, no xml types). Per
// CLAUDE.md's architecture notes, parsing + timeline-building may move to
// Rust/FFI later if profiling calls for it; that would only mean swapping
// this function's implementation, not touching the sampling/painting layers.
// This is intentionally just a function + a plain model — no interface,
// registry, or plugin scaffolding for a swap that hasn't been decided yet.
//
// 本文件是唯一允许出现 `package:xml`（或任何解析技术细节）的地方：
// [parseAnimatedSvgDocument] 是"SVG 源串如何变成时间线"与"时间线如何被采样
// 和绘制"（`smil_animation.dart`、`animated_svg_painter.dart`、
// `animated_svg_widget.dart`，以及 `xvg_widget.dart` 里的 `Xvg` 分发）之间
// 唯一的、字符串进/纯数据出的边界——下游只认 [SvgDocument]/[SvgNode]/
// [SmilAnimation] 这些纯数据类，不认识任何 xml 类型。按 CLAUDE.md 的架构
// 决策，解析 + 建时间线未来可能下沉到 Rust/FFI；届时只需替换本函数的实现，
// 采样/绘制层不用动。这里刻意只做"一个函数 + 一份纯数据模型"，不为一个还没
// 定下来的替换需求搭接口/注册表/插件脚手架。

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:xml/xml.dart';

import 'css_cascade.dart';
import 'css_keyframes_compiler.dart';
import 'css_stylesheet.dart';
import 'css_values.dart';
import 'native_svg_values.dart';
import 'smil_animation.dart';
import 'svg_dom.dart';
import 'svg_gradient.dart';
import 'svg_lengths.dart';
import 'svg_path_data.dart';
import 'svg_path_morph.dart';
import 'svg_style.dart';
import 'svg_theme.dart';
import 'xvg_animation_info.dart';

/// [element]'s attributes as a `local-name -> value` map, dropping any
/// namespace prefix.
///
/// [element] 的属性表，键为去掉命名空间前缀的本地名。
Map<String, String> _attributesOf(XmlElement element) => <String, String>{
  for (final a in element.attributes) a.name.local: a.value,
};

/// The result of parsing an animated SVG document: the element tree plus its
/// intrinsic size and total animation duration.
///
/// 解析动画 SVG 文档的结果：元素树，及其固有尺寸与动画总时长。
class SvgDocument {
  /// Creates a parsed document. / 创建一个已解析文档。
  const SvgDocument({
    required this.root,
    required this.width,
    required this.height,
    required this.totalDuration,
    required this.hasIndefiniteLoop,
    required this.info,
    this.timelines = const [],
    this.gradients = const {},
    this.cssKeyframes = const {},
    this.clipPaths = const {},
    this.masks = const {},
    this.usesOffscreenLayers = false,
    this.useExpansionTruncated = false,
    this.backgroundColor,
    this.rootViewBoxTransform,
  });

  /// Duration information for this document.
  ///
  /// 本文档的时长信息。
  final XvgAnimationInfo info;

  /// All animation timelines, with identified timelines in document order,
  /// including clip, mask, and gradient definitions.
  ///
  /// 全部动画时间线；有 id 的时间线按文档顺序排列，包含裁剪、遮罩和渐变定义。
  final List<SmilTimeline> timelines;

  /// Whether painting this document requires at least one `canvas.saveLayer`
  /// offscreen render target — true when any element carries a `mask`
  /// reference or a Gaussian-blur `filter`.
  ///
  /// This is a *rasterization cost* signal, not a feature flag: an offscreen
  /// layer means the GPU allocates a render target, switches to it, replays
  /// the subtree into it, and composites the result back — on a mid-range
  /// GLES device that is measurably the most expensive thing this engine can
  /// ask for per frame (see `doc/performance-benchmarks.md`). It is used to
  /// let the frame-rate degradation in `XvgAnimationQuality` treat these
  /// documents more aggressively than cheap ones.
  ///
  /// 绘制本文档是否至少需要一个 `canvas.saveLayer` 离屏渲染目标——任何元素带
  /// `mask` 引用或高斯模糊 `filter` 时为 true。
  ///
  /// 这是一个*光栅化成本*信号，不是功能开关：一个离屏图层意味着 GPU 要分配
  /// 渲染目标、切换过去、把子树重放进去、再把结果合成回来——在中端 GLES 设备上
  /// 实测这是本引擎每帧能提出的最贵请求（见 `doc/performance-benchmarks.md`）。
  /// 它的用途是让 `XvgAnimationQuality` 里的帧率降级对这类文档比对廉价文档
  /// 更激进。
  final bool usesOffscreenLayers;

  /// 是否有整个 `<use>` 实例因累计展开节点预算不足而被跳过。
  final bool useExpansionTruncated;

  /// Root background fills the fitted SVG viewport. / 根背景覆盖适配后的 SVG 视口。
  final Color? backgroundColor;

  /// Root user-to-viewport affine `[a,b,c,d,e,f]`; null means identity.
  /// 根用户坐标到视口的纯数值仿射矩阵；null 表示恒等映射。
  final List<double>? rootViewBoxTransform;

  /// `<clipPath>` definitions by id, as parsed [SvgNode] subtrees (their own
  /// `<animate>`/`<animateTransform>` children intact) — referenced by
  /// [SvgNode.clipPathId]. See `animated_svg_painter.dart` for how a
  /// referenced subtree is turned into a clip path at paint time, sampled at
  /// the current frame.
  ///
  /// 按 id 索引的 `<clipPath>` 定义，以已解析的 [SvgNode] 子树形式保存（自身的
  /// `<animate>`/`<animateTransform>` 子元素原样保留）——由
  /// [SvgNode.clipPathId] 引用。绘制时如何把被引用的子树变成裁剪路径（在当前帧
  /// 采样）见 `animated_svg_painter.dart`。
  final Map<String, SvgNode> clipPaths;

  /// `<mask>` definitions by id, same shape as [clipPaths] — referenced by
  /// [SvgNode.maskId].
  ///
  /// 按 id 索引的 `<mask>` 定义，形态与 [clipPaths] 相同——由 [SvgNode.maskId]
  /// 引用。
  final Map<String, SvgNode> masks;

  /// Constant-time mask/clip risk from parsed registries; never scans source.
  /// 从解析注册表以 O(1) 读取遮罩/裁剪风险，不扫描源文本。
  bool get hasPixelSnapRisk => masks.isNotEmpty || clipPaths.isNotEmpty;

  /// `<linearGradient>`/`<radialGradient>` definitions by id, for elements
  /// painted with `fill="url(#id)"` / `stroke="url(#id)"`. Static only — see
  /// `svg_gradient.dart`.
  ///
  /// 按 id 索引的 `<linearGradient>`/`<radialGradient>` 定义，供
  /// `fill="url(#id)"`/`stroke="url(#id)"` 的元素使用。仅静态渐变——见
  /// `svg_gradient.dart`。
  final Map<String, SvgGradientDef> gradients;

  /// The root `<svg>` node. / 根 `<svg>` 节点。
  final SvgNode root;

  /// 合并所有有效样式块后的具名关键帧。
  final Map<String, CssKeyframes> cssKeyframes;

  /// Intrinsic viewport width. / 视口的固有宽度。
  final double width;

  /// Intrinsic viewport height. / 视口的固有高度。
  final double height;

  /// The latest `begin + dur * repeatCount` across every finite-repeat
  /// `<animate>`/`<animateTransform>` in the document — the point at which
  /// the whole document has settled into its final state. Meaningless (but
  /// still computed from the finite animations) when [hasIndefiniteLoop] is
  /// true, since the document then never settles.
  ///
  /// 文档内所有有限重复的 `<animate>`/`<animateTransform>` 中最晚的
  /// `begin + dur * repeatCount`——整份文档进入最终状态的时间点。当
  /// [hasIndefiniteLoop] 为 true 时此值无实际意义（仍按有限动画计算），
  /// 因为文档届时永不会安定下来。
  final Duration totalDuration;

  /// Whether any animation in the document has `repeatCount="indefinite"`,
  /// meaning the document must keep animating forever (see
  /// `animated_svg_widget.dart`'s ticker).
  ///
  /// 文档内是否存在 `repeatCount="indefinite"` 的动画，意味着必须持续播放
  /// 动画（见 `animated_svg_widget.dart` 的 ticker）。
  final bool hasIndefiniteLoop;
}

/// Parses [source] (a raw SVG string) into a [SvgDocument].
///
/// Recognizes `<svg>`, `<g>`, `<path>`, `<circle>`, `<rect>`, `<ellipse>`,
/// `<line>`, `<polyline>`, `<polygon>`, `<image>`, `<use>` and their
/// `<animate>`/`<animateTransform>`/`<animateMotion>` children, plus
/// `<linearGradient>`/`<radialGradient>` definitions — see [SvgNodeKind],
/// [SmilAnimation], [SmilTransformAnimation], [SmilMotionAnimation] and
/// [SvgGradientDef] for the exact supported subset. Unrecognized
/// elements are skipped (their children are not visited), which keeps
/// unsupported constructs invisible rather than mis-rendered.
///
/// 把 [source]（原始 SVG 字符串）解析为 [SvgDocument]。
///
/// 识别 `<svg>`、`<g>`、`<path>`、`<circle>`、`<rect>`、`<ellipse>`、
/// `<line>`、`<polyline>`、`<polygon>` 及其 `<animate>`/`<animateTransform>`
/// 子元素——具体支持范围见 [SvgNodeKind]、[SmilAnimation] 与
/// [SmilTransformAnimation]。无法识别的元素会被跳过（不遍历其子节点），使
/// 不支持的结构表现为"不可见"而非"渲染错误"。
SvgDocument parseAnimatedSvgDocument(String source, {String? languageKey}) {
  final document = XmlDocument.parse(source);
  final svgElement = document.rootElement;

  final elementsById = <String, XmlElement>{};
  List<String>? styleBlocks;
  for (final element in document.descendants.whereType<XmlElement>()) {
    final id = element.getAttribute('id');
    if (id != null) elementsById.putIfAbsent(id, () => element);
    if (element.name.local != _styleAttribute) continue;
    final type = element.getAttribute('type')?.trim().toLowerCase();
    final media = element.getAttribute('media')?.trim().toLowerCase();
    if (type != null && type.isNotEmpty && type != 'text/css') continue;
    if (media != null &&
        media.isNotEmpty &&
        media != 'all' &&
        media != 'screen') {
      continue;
    }
    (styleBlocks ??= []).add(element.innerText);
  }
  final sheet = styleBlocks == null
      ? null
      : parseCssStylesheet(styleBlocks.join('\n'));
  final context = _ParseContext(
    elementsById: elementsById,
    languages: (languageKey ?? animatedSvgLanguageKey()).split(','),
    cssKeyframes: sheet?.keyframes ?? const {},
    cssIndex: sheet == null || sheet.rules.isEmpty ? null : CssRuleIndex(sheet),
  );
  final root = _parseElement(svgElement, SvgNodeKind.root, context);
  final viewBox = root.viewportBox;
  final fontSize = ResolvedStyle.initial
      .inherit(root.attributes, const XvgTheme())
      .fontSize;
  final width = _rootViewportLength(
    root.attributes['width'],
    viewBox?[2] ?? svgDefaultWidth,
    fontSize,
  );
  final height = _rootViewportLength(
    root.attributes['height'],
    viewBox?[3] ?? svgDefaultHeight,
    fontSize,
  );
  final clipPaths = _parseDefsByTag('clipPath', context);
  final masks = _parseDefsByTag('mask', context);
  final gradients = _parseGradients(context);

  // Syncbase `begin` values ("other.end+0.2s") can only be turned into absolute
  // times once every animation in the document is known — including ones on
  // <clipPath>/<mask>/gradient <stop> content parsed just above — so this
  // timing attributes and dependency graphs are resolved here after every
  // subtree is built. Cyclic begin lists extend instances on demand at sampling.
  //
  // 同步基准 `begin`（"other.end+0.2s"）只有在文档内所有动画都已知后才能变成
  // 绝对时间——包括刚才解析的 <clipPath>/<mask>/渐变 <stop> 内容上的动画——因此
  // 在所有子树都构建完成后在此解析属性并建图。列表循环运行期按需扩展实例，
  // 不重新解析 XML 或属性。 / List cycles extend instances without reparsing XML.
  resolveSmilBeginTimes(context.animations);

  var maxEnd = Duration.zero;
  var hasIndefiniteLoop = false;
  for (final animation in context.animations) {
    if (animation is SmilTimeline && animation.hasPendingInstances) {
      hasIndefiniteLoop = true;
      continue;
    }
    if (animation.begin == kSmilNeverBegins) continue; // disabled: never fires
    if (animation is SmilTimeline && animation.intervals != null) {
      final end =
          animation.duration == Duration.zero &&
              animation.intervalEnd == kSmilNeverBegins
          ? animation.intervals!.last.begin
          : animation.intervalEnd;
      if (end == kSmilNeverBegins) {
        hasIndefiniteLoop = true;
      } else if (end != null && end > maxEnd) {
        maxEnd = end;
      }
      continue;
    }
    if (animation.repeatCount.indefinite) {
      hasIndefiniteLoop = true;
      continue;
    }
    final end = addSmilTime(
      animation.begin,
      smilActiveDuration(animation.duration, animation.repeatCount),
    );
    if (end > maxEnd) maxEnd = end;
  }

  final timelines = context.animations.whereType<SmilTimeline>().toList();
  // Definitions are parsed separately; restore source order for named events.
  // 定义单独解析，因此在这里恢复具名事件的源文档顺序；相同 id 保持登记顺序。
  final sourceOrder = <String, int>{};
  for (final id in elementsById.keys) {
    sourceOrder[id] = sourceOrder.length;
  }
  final registrationOrder = <SmilTimeline, int>{
    for (var i = 0; i < timelines.length; i++) timelines[i]: i,
  };
  timelines.sort((a, b) {
    final order = (sourceOrder[a.elementId] ?? sourceOrder.length).compareTo(
      sourceOrder[b.elementId] ?? sourceOrder.length,
    );
    return order != 0
        ? order
        : registrationOrder[a]!.compareTo(registrationOrder[b]!);
  });

  return SvgDocument(
    root: root,
    cssKeyframes: sheet?.keyframes ?? const {},
    width: width,
    height: height,
    rootViewBoxTransform: svgViewportTransform(
      viewBox,
      width,
      height,
      root.attributes['preserveAspectRatio'],
    ),
    totalDuration: maxEnd,
    hasIndefiniteLoop: hasIndefiniteLoop,
    info: _animationInfo(timelines, hasIndefiniteLoop),
    timelines: List.unmodifiable(timelines),
    gradients: gradients,
    clipPaths: clipPaths,
    masks: masks,
    usesOffscreenLayers: context.sawOffscreenLayer,
    useExpansionTruncated: context.useExpansionTruncated,
    backgroundColor: _parseRootBackground(root.attributes),
  );
}

/// Resolves an intrinsic axis with the viewBox or default object size as fallback. / 以 viewBox 或默认对象尺寸补足固有尺寸。
double _rootViewportLength(String? raw, double fallback, double fontSize) {
  final value = resolveSvgLength(raw, fontSize: fontSize);
  return value == null || value == 0 ? fallback : value;
}

/// Maximum accepted loop period, checked before integer multiplication.
///
/// 可接受的最大循环周期，整数乘法之前先检查上限。
const _maxLoopPeriod = Duration(seconds: 60);

/// Iterations in a complete alternating cycle.
///
/// 一个完整交替循环包含的迭代数。
const _alternatingCycleLength = 2;

/// Computes new duration metadata without changing legacy duration accounting.
///
/// 计算新增时长信息，不改变原有时长统计。
XvgAnimationInfo _animationInfo(List<SmilTimeline> timelines, bool loops) {
  var settleTime = Duration.zero;
  int? period;
  var unknownPeriod = false;
  for (final timeline in timelines) {
    if (timeline.begin == kSmilNeverBegins) continue;
    final intervals = timeline.intervals;
    final intervalEnd = timeline.intervalEnd;
    final zeroDurationList =
        timeline.duration == Duration.zero && intervalEnd == kSmilNeverBegins;
    final infinite =
        timeline.hasPendingInstances ||
        (intervals != null
            ? intervalEnd == kSmilNeverBegins && !zeroDurationList
            : timeline.repeatCount.indefinite);
    final end = infinite
        ? timeline.begin
        : intervals != null
        ? (zeroDurationList ? intervals.last.begin : intervalEnd)
        : timeline.begin +
              smilActiveDuration(timeline.duration, timeline.repeatCount);
    if (end != null && end > settleTime) settleTime = end;
    if (!infinite || unknownPeriod) continue;
    if (intervals != null || timeline.beginSpec.entries != null) {
      unknownPeriod = true;
      continue;
    }
    var micros = timeline.duration.inMicroseconds;
    final alternating =
        timeline.direction == SmilDirection.alternate ||
        timeline.direction == SmilDirection.alternateReverse;
    final limit = _maxLoopPeriod.inMicroseconds;
    if (micros <= 0 ||
        micros > limit ~/ (alternating ? _alternatingCycleLength : 1)) {
      unknownPeriod = true;
      continue;
    }
    if (alternating) micros *= _alternatingCycleLength;
    final factor = period == null ? 1 : period ~/ period.gcd(micros);
    // Dividing before multiplying bounds both the result and intermediates.
    // 先除后乘，保证结果和中间值均不会溢出或超过上限。
    if (factor > limit ~/ micros) {
      unknownPeriod = true;
    } else {
      period = factor * micros;
    }
  }
  return XvgAnimationInfo(
    settleTime: settleTime,
    loops: loops,
    loopPeriod: loops && !unknownPeriod && period != null
        ? Duration(microseconds: period)
        : null,
  );
}

/// Parses every top-level `<clipPath>`/`<mask>` element (identified by
/// [tag]) that carries an id into an [SvgNode] subtree, the same way the main
/// document tree is built — so their content's own `<animate>`/
/// `<animateTransform>` timelines are registered on [context] like any other,
/// and can themselves be sampled per-frame at paint time.
///
/// 把每个带 id 的顶层 `<clipPath>`/`<mask>` 元素（由 [tag] 指定）解析为
/// [SvgNode] 子树，方式与主文档树的构建完全相同——因此其内容自身的
/// `<animate>`/`<animateTransform>` 时间线会像其它动画一样注册到 [context]
/// 上，绘制时也能逐帧被采样。
Map<String, SvgNode> _parseDefsByTag(String tag, _ParseContext context) {
  final defs = <String, SvgNode>{};
  for (final entry in context.elementsById.entries) {
    if (entry.value.name.local != tag) continue;
    defs[entry.key] = _parseElement(entry.value, SvgNodeKind.group, context);
  }
  return defs;
}

const _gradientTags = {'linearGradient', 'radialGradient'};

/// Builds the document's gradient table from every `<linearGradient>`/
/// `<radialGradient>` that carries an id, wherever it sits in the document.
///
/// 从文档中任意位置、带 id 的每个 `<linearGradient>`/`<radialGradient>` 构建
/// 文档的渐变表。
Map<String, SvgGradientDef> _parseGradients(_ParseContext context) {
  final defs = <String, SvgGradientDef>{};
  for (final entry in context.elementsById.entries) {
    if (!_gradientTags.contains(entry.value.name.local)) continue;
    final def = _buildGradient(entry.value, context, <String>{});
    if (def != null) defs[entry.key] = def;
  }
  return defs;
}

/// Resolves one gradient element, following its `href`/`xlink:href`
/// inheritance chain for any attribute (or the stop list) it doesn't declare
/// itself.
///
/// [visiting] carries the ids already on the current chain so a cyclic
/// `href` (`a` → `b` → `a`) stops instead of recursing forever; a cycle simply
/// ends the inheritance walk, leaving whatever was resolved so far.
///
/// 解析单个渐变元素，对其自身未声明的属性（或色标列表）沿
/// `href`/`xlink:href` 继承链向上查找。
///
/// [visiting] 记录当前链上已访问的 id，使 `href` 成环（`a` → `b` → `a`）时停止
/// 而不是无限递归；成环只是结束继承查找，保留此前已解析到的内容。
SvgGradientDef? _buildGradient(
  XmlElement element,
  _ParseContext context,
  Set<String> visiting,
) {
  final elementsById = context.elementsById;
  final id = element.getAttribute('id');
  if (id != null && !visiting.add(id)) return null; // href cycle

  final attributes = _attributesOf(element);
  final css = _cascadeAttributes(element, context, attributes);
  if (css.attributes.isNotEmpty) _normalizeColorAttributes(attributes);
  final parsedStops = _parseStopsAndNodes(element, context);
  var stops = parsedStops.stops;
  var stopNodes = parsedStops.nodes;

  // Walks the full href chain (not just the immediate parent) merging each
  // ancestor's own attributes, so a geometry attribute (x1/y1/.../fy) missing
  // on both this element AND its immediate parent still resolves from a
  // grandparent (a → b → c where only `c` declares it). `chainVisited` bounds
  // the walk against a cyclic href the same way [visiting] bounds the
  // recursive stop-list resolution below.
  //
  // 遍历完整的 href 链（而非只查直接父级），合并每一级祖先自身的属性——使得
  // 某个几何属性（x1/y1/…/fy）在本元素与其直接父级上都缺失时，仍能从祖父级
  // 解析出来（a → b → c，只有 `c` 声明了该属性）。`chainVisited` 约束遍历，
  // 防止 href 成环，与下方 [visiting] 约束递归解析色标列表同理。
  final immediateHref = attributes['href']?.trim();
  final chainVisited = <String>{?id};
  var current = element;
  while (true) {
    final h = _attributesOf(current)['href']?.trim();
    if (h == null || !h.startsWith('#')) break;
    final parentId = h.substring(1);
    if (!chainVisited.add(parentId)) break; // href cycle
    final parent = elementsById[parentId];
    if (parent == null || !_gradientTags.contains(parent.name.local)) break;
    final parentAttributes = _attributesOf(parent);
    final parentCss = _cascadeAttributes(parent, context, parentAttributes);
    if (parentCss.attributes.isNotEmpty) {
      _normalizeColorAttributes(parentAttributes);
    }
    for (final entry in parentAttributes.entries) {
      attributes.putIfAbsent(entry.key, () => entry.value);
    }
    current = parent;
  }
  if (immediateHref != null && immediateHref.startsWith('#') && stops.isEmpty) {
    final parent = elementsById[immediateHref.substring(1)];
    if (parent != null && _gradientTags.contains(parent.name.local)) {
      final parentDef = _buildGradient(parent, context, visiting);
      stops = parentDef?.stops ?? const [];
      stopNodes = parentDef?.stopNodes ?? const [];
    }
  }
  if (id != null) visiting.remove(id);
  if (stops.isEmpty) return null;

  final animatedNode = _parseGradientAttributeAnimations(
    element,
    context,
    attributes,
  );

  final radial = element.name.local == 'radialGradient';
  final rawTransform = attributes['gradientTransform'];
  double number(String key, double fallback) {
    final raw = attributes[key];
    if (raw == null) return fallback;
    final trimmed = raw.trim();
    // Percentages are the only unit that shows up on gradient coordinates in
    // practice; anything else parses as a plain number.
    //
    // 实际会出现在渐变坐标上的单位只有百分比；其余一律按普通数字解析。
    if (trimmed.endsWith('%')) {
      final n = double.tryParse(trimmed.substring(0, trimmed.length - 1));
      return n == null ? fallback : n / 100;
    }
    return double.tryParse(trimmed) ?? fallback;
  }

  return SvgGradientDef(
    radial: radial,
    stops: stops,
    objectBoundingBox: attributes['gradientUnits'] != 'userSpaceOnUse',
    tileMode: switch (attributes['spreadMethod']) {
      'reflect' => TileMode.mirror,
      'repeat' => TileMode.repeated,
      _ => TileMode.clamp,
    },
    x1: number('x1', 0),
    y1: number('y1', 0),
    x2: number('x2', 1),
    y2: number('y2', 0),
    cx: number('cx', 0.5),
    cy: number('cy', 0.5),
    r: number('r', 0.5),
    fx: attributes.containsKey('fx') ? number('fx', 0.5) : null,
    fy: attributes.containsKey('fy') ? number('fy', 0.5) : null,
    gradientTransform: rawTransform == null
        ? null
        : parseTransformMatrix(rawTransform),
    stopNodes: stopNodes,
    animatedNode: animatedNode,
  );
}

/// Numeric attributes an `<animate>` may target directly on a
/// `<linearGradient>`/`<radialGradient>` element (as opposed to on one of its
/// `<stop>` children) — see [_parseGradientAttributeAnimations].
///
/// `<animate>` 可直接作用在 `<linearGradient>`/`<radialGradient>` 元素本身
/// （而非其 `<stop>` 子元素）上的数值属性——见 [_parseGradientAttributeAnimations]。
const _gradientNumericAttributes = {
  'x1',
  'y1',
  'x2',
  'y2',
  'cx',
  'cy',
  'r',
  'fx',
  'fy',
};

/// Builds the [SvgNode] carrying a gradient element's own `<animate>`
/// children targeting `x1`/`y1`/`x2`/`y2`/`cx`/`cy`/`r`/`fx`/`fy` — resampled
/// every frame by `svg_gradient.dart`'s `resampleGradientAtTime`, overriding
/// [SvgGradientDef]'s static geometry. Its attribute map mirrors the
/// element's own so a resample without any matching animation just reproduces
/// the original values (see `_stopFromAttributes`-style fallback pattern in
/// the resampler).
///
/// 构建承载渐变元素自身 `<animate>` 子元素（作用于
/// `x1`/`y1`/`x2`/`y2`/`cx`/`cy`/`r`/`fx`/`fy`）的 [SvgNode]——由
/// `svg_gradient.dart` 的 `resampleGradientAtTime` 逐帧重采样，覆盖
/// [SvgGradientDef] 的静态几何。其属性表镜像元素自身的属性，因此没有匹配动画
/// 时重采样只会原样复现原始值（重采样器中与 `_stopFromAttributes` 相同的回退
/// 模式）。
SvgNode _parseGradientAttributeAnimations(
  XmlElement element,
  _ParseContext context,
  Map<String, String> underlyingAttributes,
) {
  final attributes = _attributesOf(element);
  final css = _cascadeAttributes(element, context, attributes);
  if (css.attributes.isNotEmpty) _normalizeColorAttributes(attributes);
  final animations = <SmilAnimation>[];
  for (final child in element.childElements) {
    if (child.name.local != 'animate') continue;
    final attributeName = child.getAttribute('attributeName');
    if (attributeName == null ||
        !_gradientNumericAttributes.contains(attributeName)) {
      continue;
    }
    final anim = _parseAnimate(
      child,
      context,
      underlyingAttributes: underlyingAttributes,
    );
    if (anim != null) {
      animations.add(anim);
      context.animations.add(anim);
    }
  }
  return SvgNode(
    kind: SvgNodeKind.group,
    attributes: attributes,
    cssAnimations: css.animations,
    cssProperties: css.properties,
    animations: animations,
  );
}

/// Builds one [SvgNode] per `<stop>` child, parallel to (and in the same
/// order as) [_parseStopsAndNodes]' output, carrying each stop's own `<animate>`
/// children — numeric ones (`stop-opacity`/`offset`) via [SvgNode.animations],
/// `stop-color` via [SvgNode.colorAnimations] (see [_parseAnimateColor]).
/// Resampled every frame by `svg_gradient.dart`'s `resampleGradientAtTime`.
///
/// 为每个 `<stop>` 子元素构建一个 [SvgNode]，与 [_parseStopsAndNodes] 的输出并行对应
/// （顺序一致），携带该色标自身的 `<animate>` 子元素——数值型
/// （`stop-opacity`/`offset`）经 [SvgNode.animations]，`stop-color` 经
/// [SvgNode.colorAnimations]（见 [_parseAnimateColor]）。由 `svg_gradient.dart`
/// 的 `resampleGradientAtTime` 逐帧重采样。
({List<SvgGradientStop> stops, List<SvgNode> nodes}) _parseStopsAndNodes(
  XmlElement element,
  _ParseContext context,
) {
  final nodes = <SvgNode>[];
  final stops = <SvgGradientStop>[];
  var previous = 0.0;
  for (final child in element.childElements) {
    if (child.name.local != 'stop') continue;
    final attributes = _attributesOf(child);
    final css = _cascadeAttributes(child, context, attributes);
    _normalizeColorAttributes(attributes);
    final stop = stopFromAttributes(attributes);
    if (stop == null) continue;
    previous = math.max(previous, stop.offset);
    stops.add(SvgGradientStop(previous, stop.color));
    attributes['offset'] = previous.toString();
    final numericAnimations = <SmilAnimation>[];
    final colorAnimations = <SmilColorAnimation>[];
    for (final grandchild in child.childElements) {
      if (grandchild.name.local != 'animate') continue;
      final attributeName = grandchild.getAttribute('attributeName');
      if (attributeName == 'stop-color') {
        final anim = _parseAnimateColor(grandchild, context);
        if (anim != null) {
          colorAnimations.add(anim);
          context.animations.add(anim);
        }
      } else {
        final anim = _parseAnimate(grandchild, context);
        if (anim != null) {
          numericAnimations.add(anim);
          context.animations.add(anim);
        }
      }
    }
    final compiled = _compileNodeCss(css, attributes, context);
    numericAnimations.addAll(compiled.numeric);
    colorAnimations.addAll(compiled.color);
    context.animations
      ..addAll(compiled.numeric)
      ..addAll(compiled.color);
    nodes.add(
      SvgNode(
        kind: SvgNodeKind.group,
        attributes: attributes,
        cssAnimations: css.animations,
        cssProperties: css.properties,
        animations: numericAnimations,
        colorAnimations: colorAnimations,
      ),
    );
  }
  return (stops: stops, nodes: nodes);
}

SmilBeginSpec _parseElementBegin(XmlElement element) => configureSmilBegin(
  parseSmilBeginSpec(element.getAttribute('begin')),
  restart: element.getAttribute('restart'),
  end: element.getAttribute('end'),
  min: element.getAttribute('min'),
  max: element.getAttribute('max'),
);

/// Resolves repeatDur and repeatCount to a common repeat limit. / 将 repeatDur 和 repeatCount 合并为重复上限。
SmilRepeatCount _repeatLimit(XmlElement element, Duration duration) {
  final rawCount = element.getAttribute('repeatCount');
  final count = parseSmilRepeatCount(rawCount);
  final rawDuration = element.getAttribute('repeatDur')?.trim();
  if (rawDuration == 'indefinite') {
    return rawCount == null ? const SmilRepeatCount.indefinite() : count;
  }
  final limit = parseSmilDuration(rawDuration);
  if (limit <= Duration.zero || duration <= Duration.zero) return count;
  final iterations = limit.inMicroseconds / duration.inMicroseconds;
  return SmilRepeatCount.finite(
    rawCount == null || count.indefinite
        ? iterations
        : math.min(count.count, iterations),
  );
}

/// Matches an empty entry before or between timing values. / 匹配时间列表开头或中间的空项。
final _emptyTimingEntry = RegExp(r'^\s*;|;\s*;');

/// Validates authored SMIL timing lists before creating a track. / 创建时间线之前校验 SMIL 的时间列表。
({SmilCalcMode mode, List<double>? times, List<CubicBezier>? splines})?
_interpolation(
  XmlElement element,
  int count, {
  SmilCalcMode defaultMode = SmilCalcMode.linear,
}) {
  final calcMode = element.getAttribute('calcMode');
  final mode = calcMode == null ? defaultMode : parseSmilCalcMode(calcMode);
  if (mode == SmilCalcMode.paced) {
    return (mode: mode, times: null, splines: null);
  }
  final raw = element.getAttribute('keyTimes');
  final times = parseSmilKeyTimes(raw);
  if (raw != null) {
    if (_emptyTimingEntry.hasMatch(raw) ||
        times == null ||
        times.length != count ||
        times.first != 0 ||
        (mode != SmilCalcMode.discrete && times.last != 1)) {
      return null;
    }
    for (var i = 1; i < times.length; i++) {
      if (times[i] < times[i - 1] || times[i] > 1) return null;
    }
  }
  final rawSplines = element.getAttribute('keySplines');
  final splines =
      mode == SmilCalcMode.spline &&
          rawSplines != null &&
          !_emptyTimingEntry.hasMatch(rawSplines)
      ? parseSmilKeySplines(rawSplines)
      : null;
  if (mode == SmilCalcMode.spline &&
      (splines == null || splines.length != count - 1)) {
    return null;
  }
  return (mode: mode, times: times, splines: splines);
}

/// Parses an `<animate attributeName="stop-color">` timeline: each keyframe
/// token is a colour (any form `_normalizeColorAttributes` accepts) resolved
/// to hex once, here, then packed into [SmilColorAnimation]'s `0xAARRGGBB`
/// ints.
///
/// 解析 `<animate attributeName="stop-color">` 时间线：每个关键帧词元是一个
/// 颜色（`_normalizeColorAttributes` 接受的任意形式），在此一次性解析为十六进制，
/// 再打包为 [SmilColorAnimation] 的 `0xAARRGGBB` 整数。
SmilColorAnimation? _parseAnimateColor(
  XmlElement element,
  _ParseContext context,
) {
  // 普通动画仅接受有效正时长；零时长语义留给 <set>。
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  final valuesRaw = element.getAttribute('values');
  final from =
      element.getAttribute('from') ??
      (_isToAnimation(element) ? _smilUnderlyingValue(element, context) : null);
  final to = element.getAttribute('to');
  final raw = (valuesRaw != null && valuesRaw.trim().isNotEmpty)
      ? valuesRaw
      : (from != null && to != null ? '$from;$to' : null);
  if (raw == null) return null;

  final tokens = raw
      .split(';')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  if (tokens.length < 2) return null;

  final packed = <int>[];
  for (final token in tokens) {
    final hex = token.startsWith('#')
        ? token
        : (resolveColorToHex(token) ?? token);
    final color = parseSvgHexColor(hex);
    if (color == null) return null;
    packed.add(color.toARGB32());
  }

  final interpolation = _interpolation(element, packed.length);
  if (interpolation == null) return null;
  final beginSpec = _parseElementBegin(element);
  return SmilColorAnimation(
    values: packed,
    attributeName: element.getAttribute('attributeName') ?? 'stop-color',
    duration: duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset, // provisional, see _parseAnimate
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    calcMode: interpolation.mode,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
  );
}

/// Whether [document] has any `<image>` node awaiting decode — lets callers
/// skip the async `resolveImageNodes` await entirely for the common
/// no-image case.
///
/// [document] 中是否存在待解码的 `<image>` 节点——让调用方在无图片的常见场景
/// 完全跳过异步 `resolveImageNodes` 的 await。
bool documentHasImages(SvgDocument document) => _hasImageNode(document.root);

bool _hasImageNode(SvgNode node) =>
    node.kind == SvgNodeKind.image || node.children.any(_hasImageNode);

/// Walks [document]'s tree decoding every `<image>` node's base64 `href` into
/// [SvgNode.resolvedImage], in place.
///
/// `href` is expected in `data:<mime>;base64,<payload>` form (the only form
/// SMIL icon assets use in practice); a node whose `href` is missing, isn't a
/// `data:` URI, or fails to decode is left with `resolvedImage == null` and
/// silently skipped by the painter — no throw, matching this engine's
/// "unsupported construct renders as invisible" convention.
///
/// 遍历 [document] 的树，把每个 `<image>` 节点的 base64 `href` 解码进
/// [SvgNode.resolvedImage]（原地修改）。
///
/// `href` 期望是 `data:<mime>;base64,<payload>` 形式（SMIL 图标资产实际唯一
/// 会用到的形式）；`href` 缺失、非 `data:` URI 或解码失败的节点会保持
/// `resolvedImage == null`，绘制时被静默跳过——不抛错，符合本引擎"不支持的
/// 结构表现为不可见"的一贯约定。
Future<void> resolveImageNodes(SvgDocument document) async {
  await _resolveNode(document.root);
}

Future<void> _resolveNode(SvgNode node) async {
  if (node.kind == SvgNodeKind.image) {
    node.resolvedImage = await _decodeDataUriImage(node.attributes['href']);
  }
  for (final child in node.children) {
    await _resolveNode(child);
  }
}

Future<ui.Image?> _decodeDataUriImage(String? href) async {
  if (href == null) return null;
  final commaIndex = href.indexOf(',');
  if (!href.startsWith('data:') || commaIndex == -1) return null;
  final meta = href.substring(5, commaIndex); // between "data:" and ","
  if (!meta.contains('base64')) return null;
  try {
    final bytes = base64Decode(href.substring(commaIndex + 1));
    final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
    // The codec owns decoder-side native buffers that are independent of the
    // frame it hands out, and only one frame is ever pulled here (no animated
    // GIF/APNG playback). Dropping the reference without disposing leaves
    // those buffers to the GC's finalizer queue — invisible in the Dart heap,
    // visible in RSS.
    //
    // codec 持有与它交出的帧相互独立的解码器侧原生缓冲，而这里只会取一帧
    // （不做 GIF/APNG 动图播放）。只丢引用不 dispose，那些缓冲就留给 GC 的
    // finalizer 队列——在 Dart heap 里看不见，在 RSS 里看得见。
    try {
      final frame = await codec.getNextFrame();
      return frame.image;
    } finally {
      codec.dispose();
    }
  } catch (_) {
    return null;
  }
}

const _tagToKind = {
  'g': SvgNodeKind.group,
  'a': SvgNodeKind.group,
  'switch': SvgNodeKind.group,
  _svgTag: SvgNodeKind.group,
  _tspanTag: SvgNodeKind.text,
  'path': SvgNodeKind.path,
  'circle': SvgNodeKind.circle,
  'rect': SvgNodeKind.rect,
  'ellipse': SvgNodeKind.ellipse,
  'line': SvgNodeKind.line,
  'polyline': SvgNodeKind.polyline,
  'polygon': SvgNodeKind.polygon,
  'image': SvgNodeKind.image,
  'text': SvgNodeKind.text,
};

/// Maximum `<use>` reference depth before resolution gives up, guarding
/// against pathological (but non-cyclic) reference chains.
///
/// Value borrowed with attribution from `full_svg_flutter`'s
/// `lib/src/animation/svg_use_references.dart` (`maxSvgUseRecursionDepth`,
/// MIT licensed) — see `benchmark/baseline_f/full_svg_flutter_lib/src/
/// animation/svg_use_references.dart` in this repo.
///
/// `<use>` 引用解析放弃前的最大深度，防御病态（但无环）的引用链。
///
/// 取值带署名地借自 `full_svg_flutter` 的
/// `lib/src/animation/svg_use_references.dart`（`maxSvgUseRecursionDepth`，
/// MIT 许可）——见本仓库 `benchmark/baseline_f/full_svg_flutter_lib/src/
/// animation/svg_use_references.dart`。
const _maxUseDepth = 10;

/// Per-parse state threaded through [_parseElement]: every animation found so
/// far (for the one-shot syncbase `begin` resolution and the document-duration
/// tally), plus everything `<use>` resolution needs (a document-wide id →
/// element index, so forward references work regardless of document order, and
/// an in-progress target set that stops reference cycles).
///
/// 单次解析过程中传递给 [_parseElement] 的状态：迄今发现的所有动画（供一次性
/// 的同步基准 `begin` 解析与文档总时长统计使用），加上 `<use>` 解析所需的一切
/// （文档级 id → 元素索引，使前向引用不受文档顺序影响；以及记录解析中目标的
/// 集合，用于阻断引用环）。
class _ParseContext {
  /// 创建单次解析上下文。
  _ParseContext({
    required this.elementsById,
    required this.languages,
    required this.cssKeyframes,
    this.cssIndex,
  });

  /// 与文档共享的具名关键帧表。
  final Map<String, CssKeyframes> cssKeyframes;

  /// 有效规则索引，无样式规则时不构建。
  final CssRuleIndex? cssIndex;

  /// 仅使用 CSS 时才创建的 XML 适配缓存。
  Map<XmlElement, _XmlCssElement>? cssElements;

  /// 按需复用元素适配器，缓存只在解析期存活。
  _XmlCssElement cssElement(XmlElement element) =>
      (cssElements ??= {})[element] ??= _XmlCssElement(element, this);

  /// Normalized language preferences for conditional processing. / 条件处理使用的归一化语言偏好。
  final List<String> languages;

  final Map<String, XmlElement> elementsById;
  final List<SmilTimed> animations = <SmilTimed>[];

  /// Static instance ancestry, including expanded `<use>` wrappers.
  /// 静态实例祖先链，包含展开后的 `<use>` 包装节点。
  final List<Map<String, String>> smilBaseStack = [];
  final Set<String> resolvingUseTargets = <String>{};
  int useDepth = 0;

  // 所有 <use> 分支共用累计实例节点预算，单靠深度上限无法防止指数展开。
  // Global instantiated-node budget, shared across all <use> branches.
  // A depth limit alone cannot bound exponentially branching references.
  int instantiatedNodes = 0;

  // 动画、不支持的元素和未生成包装节点的 use 也有遍历成本。
  // 单独计费，保留 SvgNode 计数；两者合计使用同一个预算上限。
  int instantiatedExtraUnits = 0;

  /// 累计实例节点上限，包含包装分组与被引用子树。
  static const maxInstantiatedNodes = 100000;

  /// 是否曾因剩余预算不足跳过整个实例。
  bool useExpansionTruncated = false;

  /// Set true as soon as any parsed element carries a `mask` reference or a
  /// blur `filter` — i.e. something `AnimatedSvgPainter` can only draw by
  /// opening a `canvas.saveLayer` offscreen render target. Collected here,
  /// during the walk the parser already does, so nothing has to re-walk the
  /// tree later to answer "is this document expensive to rasterize?".
  ///
  /// 只要有任何被解析的元素带 `mask` 引用或模糊 `filter`，就置为 true——也就是
  /// `AnimatedSvgPainter` 只能靠 `canvas.saveLayer` 开离屏渲染目标才能画出来的
  /// 情形。在解析器本来就要做的这趟遍历里顺手收集，因此后续无需再遍历一次树来
  /// 回答"这份文档光栅化贵不贵"。
  bool sawOffscreenLayer = false;
}

/// Parses a renderable element and its timelines. / 解析可绘制元素及其时间线。
SvgNode _parseElement(
  XmlElement element,
  SvgNodeKind kind,
  _ParseContext context, {
  Map<String, String>? useViewport,
}) {
  if (context.useDepth > 0) context.instantiatedNodes++;
  final attributes = _attributesOf(element);
  final css = _cascadeAttributes(element, context, attributes);
  final tag = element.name.local;
  final establishesViewport =
      kind != SvgNodeKind.root && (tag == _svgTag || tag == _symbolTag);
  if (establishesViewport && useViewport != null) {
    for (final axis in const ['width', 'height']) {
      final override = useViewport[axis];
      if (override != null && override != 'auto') attributes[axis] = override;
    }
  }
  _normalizeColorAttributes(attributes);
  context.smilBaseStack.add(attributes);

  // Mark this element's own id as "being parsed" for the duration of its
  // subtree, so a <use> inside it that points back at an ancestor is caught by
  // the same cycle guard as any other reference cycle.
  //
  // 在解析本元素子树期间，把它自身的 id 标记为"解析中"，使其内部指回祖先的
  // <use> 与其它引用环走同一套环检测。
  final selfId = attributes['id'];
  final markedSelfId =
      selfId != null && context.resolvingUseTargets.add(selfId);

  final animations = <SmilAnimation>[];
  final transformAnimations = <SmilTransformAnimation>[];
  final motionAnimations = <SmilMotionAnimation>[];
  final pathAnimations = <SmilPathAnimation>[];
  final colorAnimations = <SmilColorAnimation>[];
  final listAnimations = <SmilListAnimation>[];
  final children = <SvgNode>[];
  final hasSpans = kind == SvgNodeKind.text && _hasTextSpans(element);
  var selectedBranch = false;
  for (final content in element.children) {
    if (content is! XmlElement) {
      if (hasSpans && (content is XmlText || content is XmlCDATA)) {
        children.add(
          SvgNode(
            kind: SvgNodeKind.text,
            attributes: const {},
            textContent: _collapseText(content.value ?? ''),
          ),
        );
        if (context.useDepth > 0) context.instantiatedExtraUnits++;
      }
      continue;
    }
    final child = content;
    final localName = child.name.local;
    final renderable =
        localName == _useTag || _tagToKind.containsKey(localName);
    if (renderable &&
        (selectedBranch ||
            !_matchesConditionalProcessing(child, context.languages))) {
      continue;
    }
    if (renderable && tag == 'switch') selectedBranch = true;
    if (context.useDepth > 0 &&
        localName != _useTag &&
        !_tagToKind.containsKey(localName)) {
      context.instantiatedExtraUnits += _extraElementUnits(child);
    }
    if (localName == 'animate' || localName == 'set') {
      final isSet = localName == 'set';
      final attribute = child.getAttribute('attributeName');
      final isPath = attribute == _pathAttribute;
      if (!isSet &&
          _colorAttributes.contains(child.getAttribute('attributeName'))) {
        final anim = _parseAnimateColor(child, context);
        if (anim != null) {
          colorAnimations.add(anim);
          context.animations.add(anim);
        }
      } else if (!isSet &&
          (attribute == _pointsAttribute || attribute == _dasharrayAttribute)) {
        final animation = _parseAnimateList(child, attribute!, attributes);
        if (animation != null) {
          listAnimations.add(animation);
          context.animations.add(animation);
        }
      } else if (isPath) {
        final anim = isSet ? _parseSetPath(child) : _parseAnimatePath(child);
        if (anim != null) {
          pathAnimations.add(anim);
          context.animations.add(anim);
        }
      } else {
        final anim = isSet
            ? _parseSetNumeric(child)
            : _parseAnimate(child, context);
        if (anim != null) {
          animations.add(anim);
          context.animations.add(anim);
        }
      }
      continue;
    }
    if (localName == 'animateTransform') {
      final anim = _parseAnimateTransform(child);
      if (anim != null) {
        transformAnimations.add(anim);
        context.animations.add(anim);
      }
      continue;
    }
    if (localName == 'animateMotion') {
      final anim = _parseAnimateMotion(child, context);
      if (anim != null) {
        motionAnimations.add(anim);
        context.animations.add(anim);
      }
      continue;
    }
    if (localName == _useTag) {
      final resolved = _resolveUse(child, context);
      if (resolved != null) children.add(resolved);
      if (resolved == null && context.useDepth > 0) {
        context.instantiatedExtraUnits++;
      }
      continue;
    }
    final childKind = _tagToKind[localName];
    if (childKind == null) continue; // unsupported element: skip subtree
    children.add(_parseElement(child, childKind, context));
  }

  // 按节点编译，不依赖 id；CSS 变换槽位先于 SMIL 变换。
  final compiled = _compileNodeCss(css, attributes, context);
  animations.addAll(compiled.numeric);
  transformAnimations.insertAll(0, compiled.transforms);
  motionAnimations.addAll(compiled.motion);
  pathAnimations.addAll(compiled.paths);
  colorAnimations.addAll(compiled.color);
  listAnimations.addAll(compiled.lists);
  context.animations
    ..addAll(compiled.numeric)
    ..addAll(compiled.transforms)
    ..addAll(compiled.motion)
    ..addAll(compiled.paths)
    ..addAll(compiled.color)
    ..addAll(compiled.lists);

  if (markedSelfId) context.resolvingUseTargets.remove(selfId);
  context.smilBaseStack.removeLast();

  final rawTransform = attributes['transform'];
  final maskId = parseUrlId(attributes['mask']);
  final blurSigma = _parseBlurSigma(attributes['filter'], context);
  if (maskId != null || (blurSigma != null && blurSigma > 0)) {
    context.sawOffscreenLayer = true;
  }

  return SvgNode(
    kind: kind,
    attributes: attributes,
    cssAnimations: css.animations,
    cssProperties: css.properties,
    children: children,
    animations: animations,
    transformAnimations: transformAnimations,
    motionAnimations: motionAnimations,
    pathAnimations: pathAnimations,
    colorAnimations: colorAnimations,
    listAnimations: listAnimations,
    transform: rawTransform == null ? null : parseTransformMatrix(rawTransform),
    clipPathId: parseUrlId(attributes['clip-path']),
    maskId: maskId,
    blurSigma: blurSigma,
    isViewport: establishesViewport,
    viewportBox: establishesViewport || kind == SvgNodeKind.root
        ? parseSvgViewBox(attributes['viewBox'])
        : null,
    textContent: kind != SvgNodeKind.text || hasSpans
        ? null
        : tag == _tspanTag
        ? _collapseText(element.innerText)
        : _collapseText(element.innerText).trim(),
  );
}

/// The inline text span tag. / 行内文本分段标签。
const _tspanTag = 'tspan';

/// Checks whether this text element needs multiple styled runs. / 判断文字元素是否需要多个带样式的分段。
bool _hasTextSpans(XmlElement element) =>
    element.childElements.any((child) => child.name.local == _tspanTag);

/// XML whitespace collapsed by default SVG text layout. / SVG 默认文本布局折叠的 XML 空白。
final _textWhitespace = RegExp(r'[\t\n\r ]+');

/// Collapses whitespace within a text run. / 折叠文本段内部的空白。
String _collapseText(String value) => value.replaceAll(_textWhitespace, ' ');

/// SVG image conditional extension supported by Edge. / Edge 在 SVG 图片中支持的条件扩展。
const _xhtmlExtension = 'http://www.w3.org/1999/xhtml';

/// Snapshots the caller's language preferences for parsing and caching. / 为解析和缓存获取调用方的语言偏好快照。
String animatedSvgLanguageKey() {
  final locales = ui.PlatformDispatcher.instance.locales;
  return locales.isEmpty
      ? 'en'
      : locales.map((locale) => locale.toLanguageTag().toLowerCase()).join(',');
}

/// Evaluates the SVG image conditional processing attributes. / 求值 SVG 图片的条件处理属性。
bool _matchesConditionalProcessing(XmlElement element, List<String> languages) {
  final extensions = element.getAttribute('requiredExtensions');
  if (extensions != null && extensions.trim() != _xhtmlExtension) return false;
  final raw = element.getAttribute('systemLanguage');
  if (raw == null) return true;
  return raw
      .toLowerCase()
      .split(',')
      .map((value) => value.trim())
      .any(
        (value) => languages.any(
          (language) => language == value || language.startsWith('$value-'),
        ),
      );
}

final _cssBlurPattern = RegExp(r'^blur\(\s*([\d.]+)(px)?\s*\)$');

/// Parses `filter="blur(Npx)"` (CSS `filter` shorthand syntax, as emitted by
/// some SVG tools) or `filter="url(#id)"` pointing at a top-level
/// `<filter id="..."><feGaussianBlur stdDeviation="N"/></filter>` into a
/// Gaussian blur sigma. Returns null for no `filter` attribute, an
/// unsupported filter (except a single blur or transparent Figma prefix), or
/// a dangling/malformed reference — matching this engine's silent-degradation
/// convention rather than throwing.
///
/// 把 `filter="blur(Npx)"`（部分 SVG 工具产出的 CSS `filter` 简写语法）或指向
/// 顶层 `<filter id="..."><feGaussianBlur stdDeviation="N"/></filter>` 的
/// `filter="url(#id)"` 解析为高斯模糊 sigma。无 `filter` 属性、不支持的滤镜
/// （除单个模糊或 Figma 透明前缀之外的组合）、或悬空/格式错误的引用均返回
/// null——与本引擎"静默降级"的一贯约定一致，不抛错。
double? _parseBlurSigma(String? raw, _ParseContext context) {
  if (raw == null) return null;
  final value = raw.trim();
  final cssMatch = _cssBlurPattern.firstMatch(value);
  if (cssMatch != null) return double.tryParse(cssMatch.group(1)!);

  final id = parseUrlId(value);
  if (id == null) return null;
  final filterElement = context.elementsById[id];
  if (filterElement == null || filterElement.name.local != 'filter') {
    return null;
  }
  final primitives = filterElement.childElements.toList();
  XmlElement child;
  String expectedInput;
  if (primitives.length == 1) {
    child = primitives.single;
    expectedInput = _sourceGraphicInput;
  } else if (primitives.length == 3) {
    // Figma 图层模糊：透明 flood 与 SourceGraphic 正常混合仍等于本体。
    final flood = primitives[0];
    final blend = primitives[1];
    if (flood.name.local != 'feFlood' ||
        blend.name.local != 'feBlend' ||
        blend.getAttribute('mode')?.trim() != 'normal' ||
        blend.getAttribute('in')?.trim() != _sourceGraphicInput) {
      return null;
    }
    final opacity = double.tryParse(
      flood.getAttribute('flood-opacity')?.trim() ?? '1',
    );
    final rawColor = flood.getAttribute('flood-color')?.trim();
    // Resolve transparent/hex/rgb in Dart first, so the accepted transparent
    // Figma prefix does not depend on native color parsing being available.
    // 优先用 Dart 解析 transparent/hex/rgb，避免已支持的 Figma 透明前缀
    // 在原生颜色解析不可用时被错误拒绝；其它具名颜色仍回退到 Rust。
    final argb = rawColor == null
        ? null
        : parseCssColor(rawColor) ??
              parseCssColor(resolveColorToHex(rawColor) ?? '');
    if (opacity != 0 && (argb == null || argb >> 24 != 0)) return null;
    // 显式 in2 必须指向该透明 flood，避免误认其它输入的投影链。
    final in2 = blend.getAttribute('in2')?.trim();
    final floodResult = flood.getAttribute('result')?.trim();
    if (in2 != null &&
        in2.isNotEmpty &&
        (floodResult == null || floodResult.isEmpty || in2 != floodResult)) {
      return null;
    }
    child = primitives[2];
    expectedInput = blend.getAttribute('result')?.trim() ?? '';
  } else {
    return null;
  }
  if (child.name.local != 'feGaussianBlur') return null;
  final input = child.getAttribute('in')?.trim();
  if (input != null && input.isNotEmpty && input != expectedInput) return null;
  return _parseStdDeviation(child.getAttribute('stdDeviation'));
}

/// 解析 `feGaussianBlur` 的 `stdDeviation`：单个数值，或 `x,y` / `x y` 两个数值
/// （SVGator 等工具一律写成两值，如 `"40,40"`）。引擎只支持各向同性的 σ：两值相等
/// 时与单值一致，不等时取平均作近似；无法解析时返回 null。
double? _parseStdDeviation(String? raw) {
  if (raw == null) return null;
  final parts = raw.trim().split(_stdDeviationSeparator);
  if (parts.length > 2) return null;
  final x = double.tryParse(parts[0]);
  if (x == null || parts.length == 1) return x;
  final y = double.tryParse(parts[1]);
  return y == null ? null : (x + y) / 2;
}

/// `stdDeviation` 两个数值之间的分隔：逗号和/或空白。
final _stdDeviationSeparator = RegExp(r'[\s,]+');

/// Extracts the `#id` out of a `url(#id)` (or `url('#id')`/`url("#id")`)
/// paint/effect reference, or null when [raw] isn't one — used for
/// `clip-path`/`mask` (see [_parseElement]); mirrors the equivalent
/// per-frame helper in `svg_style.dart`'s `ResolvedStyle.inherit`, but this
/// one runs once at parse time since `clip-path`/`mask` targets aren't
/// themselves animated (only their *content* can be — see xvg CLAUDE.md
/// task notes).
///
/// How many arc-length samples an `<animateMotion>` path is reduced to at
/// parse time. Dense enough that per-frame linear interpolation between
/// neighbouring samples is visually exact for icon-sized motion, and cheap
/// enough (a few hundred doubles) to build once per animation.
///
/// 解析阶段把 `<animateMotion>` 路径规约成多少个弧长采样点。足够密，使逐帧在
/// 相邻采样点间线性插值对图标尺度的运动而言视觉上无误差；也足够便宜（几百个
/// double），可为每条动画构建一次。
const _motionSampleCount = 128;

/// 编译 [css] 里的动画配置；没有动画或文档没有 `@keyframes` 时返回空结果。
CssCompileResult _compileNodeCss(
  CssComputed css,
  Map<String, String> attributes,
  _ParseContext context,
) => css.animations.isEmpty || context.cssKeyframes.isEmpty
    ? CssCompileResult.empty
    : compileCssAnimations(
        animations: css.animations,
        keyframes: context.cssKeyframes,
        attributes: attributes,
        cssProperties: css.properties,
        hooks: cssCompileHooks,
      );

/// 从根元素属性取背景色：`background-color` 优先，其次 `background` 里的纯色。
///
/// 只认 [parseCssColor] 支持的写法（十六进制、`rgb()`、`transparent`），其余返回空。
Color? _parseRootBackground(Map<String, String> attributes) {
  final raw = attributes['background-color'] ?? attributes['background'];
  final argb = raw == null ? null : parseCssColor(raw);
  return argb == null ? null : Color(argb);
}

/// CSS 运动路径自适应采样的段长（像素）与段数上下限。
const _cssMotionSegmentLength = 4.0;
const _cssMotionMinSamples = 128;
const _cssMotionMaxSamples = 2048;

/// 注入编译器的能力：CSS 运动路径按长度自适应采样，路径变形复用现有构建。
/// 解析器内部使用，测试里重编译时也用它以保持一致。
final CssCompileHooks cssCompileHooks = CssCompileHooks(
  resolveColorToHex: resolveColorToHex,
  sampleMotionPath: (pathData, rotate) {
    final path = parseSvgPathData(pathData);
    var length = 0.0;
    for (final metric in path.computeMetrics()) {
      length += metric.length;
    }
    final count = (length / _cssMotionSegmentLength).ceil().clamp(
      _cssMotionMinSamples,
      _cssMotionMaxSamples,
    );
    return _sampleMotionPath(path, rotate, count);
  },
  buildPathMorph: buildPathMorphData,
);

/// Parses `<animateMotion>` — its own `path="..."`, or an `<mpath href="#id">`
/// child pointing at a `<path>` element's `d`.
///
/// The path is turned into an arc-length lookup table right here, using
/// `dart:ui`'s `Path.computeMetrics()` / `PathMetric.getTangentForOffset()`
/// (which do proper arc-length parameterization, including across multiple
/// subpaths), so nothing curve-related happens per frame. `rotate` supports
/// `auto`, `auto-reverse` and a fixed number of degrees.
///
/// Returns null (the animation simply doesn't exist) when there's no usable
/// path, matching this engine's silent-degradation convention.
///
/// 解析 `<animateMotion>`——其自身的 `path="..."`，或指向某个 `<path>` 元素 `d`
/// 的 `<mpath href="#id">` 子元素。
///
/// 路径在此处就被转成弧长查找表，用的是 `dart:ui` 的
/// `Path.computeMetrics()`/`PathMetric.getTangentForOffset()`（它们已正确实现
/// 弧长参数化，且能跨多个子路径），因此逐帧不做任何与曲线相关的计算。`rotate`
/// 支持 `auto`、`auto-reverse` 以及固定角度数值。
///
/// 没有可用路径时返回 null（该动画等同于不存在），符合本引擎静默降级的约定。
SmilMotionAnimation? _parseAnimateMotion(
  XmlElement element,
  _ParseContext context,
) {
  // 普通动画仅接受有效正时长；零时长语义留给 <set>。
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  var pathData = element.getAttribute('path');
  if (pathData == null) {
    for (final child in element.childElements) {
      if (child.name.local != 'mpath') continue;
      final href = _attributesOf(child)['href']?.trim();
      if (href == null || !href.startsWith('#')) continue;
      pathData = context.elementsById[href.substring(1)]?.getAttribute('d');
      break;
    }
  }
  if (pathData == null || pathData.trim().isEmpty) return null;

  final samples = _sampleMotionPath(
    parseSvgPathData(pathData),
    element.getAttribute('rotate'),
  );
  if (samples == null) return null;

  final rawPoints = element.getAttribute('keyPoints');
  final points = _parseKeyPoints(rawPoints);
  if (rawPoints != null &&
      (points == null || points.any((point) => point < 0 || point > 1))) {
    return null;
  }
  final interpolation = _interpolation(
    element,
    points?.length ?? 2,
    defaultMode: points == null ? SmilCalcMode.paced : SmilCalcMode.linear,
  );
  if (interpolation == null) return null;
  final beginSpec = _parseElementBegin(element);
  return SmilMotionAnimation(
    samples: samples,
    duration: duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset, // provisional, see _parseAnimate
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    keyPoints: points,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
    calcMode: interpolation.mode,
  );
}

/// Parses `<animateMotion keyPoints="0;0.25;1">` into an arc-length-fraction
/// list, or null if absent/malformed (any entry that doesn't parse, or fewer
/// than two entries, invalidates the whole list — same tolerance as
/// [parseSmilKeyTimes]).
///
/// 解析 `<animateMotion keyPoints="0;0.25;1">` 为弧长比例列表；缺失/格式错误
/// （任一项无法解析，或少于两项）时返回 null——容错策略与 [parseSmilKeyTimes]
/// 一致。
List<double>? _parseKeyPoints(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final parts = raw
      .split(';')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .map(double.tryParse)
      .toList();
  if (parts.any((v) => v == null || !v.isFinite) || parts.length < 2) {
    return null;
  }
  return parts.cast<double>();
}

/// Walks [path] with `dart:ui`'s path metrics, producing
/// [_motionSampleCount] + 1 samples evenly spaced by arc length across all of
/// its subpaths, with the tangent angle baked in per [rotate].
///
/// 用 `dart:ui` 的 path metrics 遍历 [path]，在其所有子路径上按弧长等距产出
/// [_motionSampleCount] + 1 个采样点，并按 [rotate] 预先烘焙好切线角度。
List<SmilMotionSample>? _sampleMotionPath(
  ui.Path path,
  String? rotate, [
  int sampleCount = _motionSampleCount,
]) {
  final metrics = path.computeMetrics().toList();
  final totalLength = metrics.fold<double>(0, (sum, m) => sum + m.length);
  if (metrics.isEmpty || totalLength <= 0) return null;

  final autoRotate = rotate == 'auto' || rotate == 'auto-reverse';
  final reverse = rotate == 'auto-reverse';
  final parsedAngle = double.tryParse(rotate ?? '');
  final fixedAngle = !autoRotate && parsedAngle != null && parsedAngle.isFinite
      ? parsedAngle
      : 0.0;

  final samples = <SmilMotionSample>[];
  for (var i = 0; i <= sampleCount; i++) {
    var distance = totalLength * i / sampleCount;
    var metric = metrics.first;
    for (final candidate in metrics) {
      if (distance <= candidate.length || candidate == metrics.last) {
        metric = candidate;
        break;
      }
      distance -= candidate.length;
    }
    final tangent = metric.getTangentForOffset(
      distance.clamp(0.0, metric.length),
    );
    if (tangent == null) return null;
    // ui.Tangent.angle is measured counter-clockwise-negative (it is
    // `-atan2(dy, dx)`), while Canvas.rotate takes the plain atan2 sense —
    // hence the negation.
    //
    // ui.Tangent.angle 是按逆时针取负度量的（其定义为 `-atan2(dy, dx)`），而
    // Canvas.rotate 用的是普通 atan2 方向——故此处取负。
    final angle = autoRotate
        ? -tangent.angle * 180 / math.pi + (reverse ? 180 : 0)
        : fixedAngle;
    samples.add(
      SmilMotionSample(tangent.position.dx, tangent.position.dy, angle),
    );
  }
  return samples;
}

/// Colour attributes normalized once, at parse time, from any CSS3/SVG colour
/// syntax (`red`, `cornflowerblue`, `rgb(...)`, `hsl(...)`) into `#RRGGBBAA`
/// hex — the one form the per-frame style resolver (`svg_style.dart`) parses.
///
/// 解析阶段一次性归一化的颜色属性：把任意 CSS3/SVG 颜色写法（`red`、
/// `cornflowerblue`、`rgb(...)`、`hsl(...)`）转成 `#RRGGBBAA` 十六进制——
/// 逐帧样式解析器（`svg_style.dart`）唯一需要认识的形式。
const _colorAttributes = ['fill', 'stroke', 'stop-color', 'color'];

/// Normalizes presentation paint before frame sampling. / 在逐帧采样前归一化表现属性中的涂料。
void _normalizeColorAttributes(Map<String, String> attributes) {
  for (final key in _colorAttributes) {
    final raw = attributes[key];
    if (raw == null) continue;
    final value = _normalizePaintDeclaration(key, raw);
    if (value == null) {
      attributes.remove(key);
    } else {
      attributes[key] = value;
    }
  }
}

/// Parses and validates a paint declaration with its optional fallback. / 验证涂料声明及其可选回退色。
String? _normalizePaintDeclaration(String property, String raw) {
  if (!_colorAttributes.contains(property)) return raw;
  final value = raw.trim();
  final paint = property == _smilFill || property == _smilStroke;
  final reference = paint ? svgPaintReference(value) : null;
  if (reference == null) {
    return _normalizePaintColor(value, allowNone: paint, allowInherit: true);
  }
  if (reference.fallback.isEmpty) return reference.url;
  final fallback = _normalizePaintColor(
    reference.fallback,
    allowNone: true,
    allowInherit: false,
  );
  return fallback == null ? null : '${reference.url} $fallback';
}

/// Normalizes a color token to a keyword or hex. / 将颜色词元归一化成关键字或十六进制色。
String? _normalizePaintColor(
  String value, {
  required bool allowNone,
  required bool allowInherit,
}) {
  final keyword = value.toLowerCase();
  if (keyword == 'currentcolor' ||
      (allowInherit && keyword == 'inherit') ||
      (allowNone && keyword == 'none')) {
    return value;
  }
  if (value.startsWith('#')) {
    return parseSvgHexColor(value) == null ? null : value;
  }
  final argb = parseCssColor(value);
  if (argb != null) {
    final rgba = ((argb & 0xffffff) << 8) | (argb >>> 24);
    return '#${rgba.toRadixString(16).padLeft(8, '0')}';
  }
  return resolveColorToHex(value);
}

/// Attributes that belong to the `<use>` element's own placement, not to the
/// instance it produces — they must not leak onto the wrapper group as
/// presentation attributes.
///
/// 属于 `<use>` 元素自身摆放方式、而非其产出实例的属性——不应作为表现属性
/// 泄漏到包装分组上。
const _usePlacementAttributes = {
  'href',
  'x',
  'y',
  'width',
  'height',
  'transform',
  'id',
};

const _sourceGraphicInput = 'SourceGraphic';
const _symbolTag = 'symbol';
const _svgTag = 'svg';

/// SVG `<use>` 元素的标签名。 / Tag name of the SVG `<use>` element.
const _useTag = 'use';

/// Shares target tag rules between budgeting and expansion. / 预估与实际展开共享目标标签规则。
SvgNodeKind? _useTargetKind(XmlElement target) {
  final tag = target.name.local;
  return tag == _symbolTag || tag == _svgTag || tag == _useTag
      ? SvgNodeKind.group
      : _tagToKind[tag];
}

/// 非 SvgNode 元素本身，以及 animateMotion 查找 mpath 时访问的子元素。
/// 与实际遍历采用相同计费，避免动画内容成为展开预算的盲区。
int _extraElementUnits(XmlElement element) {
  var units = 1;
  if (element.name.local == 'animateMotion' &&
      parseSmilDuration(element.getAttribute('dur')) > Duration.zero &&
      element.getAttribute('path') == null) {
    for (final child in element.childElements) {
      units++;
      if (child.name.local == 'mpath') {
        final href = _attributesOf(child)['href']?.trim();
        if (href != null && href.startsWith('#')) break;
      }
    }
  }
  return units;
}

/// 饱和估算整个实例的节点数；一旦超出剩余预算就停止，无需展开指数子树。
/// 环检测、可渲染标签和引用深度与实际解析一致，且不产生动画/样式副作用。
int _estimateUseNodes(
  XmlElement use,
  _ParseContext context,
  int depth,
  Set<String> resolving,
  int limit,
) {
  if (limit < 1 || depth >= _maxUseDepth) return 1;
  final href = _attributesOf(use)['href'];
  final value = href?.trim();
  if (value == null || !value.startsWith('#')) return 1;
  final id = value.substring(1);
  if (id.isEmpty || resolving.contains(id)) return 1;
  final target = context.elementsById[id];
  if (target == null || _useTargetKind(target) == null) return 1;
  resolving.add(id);
  final count =
      1 +
      _estimateElementNodes(target, context, depth + 1, resolving, limit - 1);
  resolving.remove(id);
  return count;
}

/// SvgNode 与额外遍历元素合计计费，超限即停止；不改变实际节点数量。
int _estimateElementNodes(
  XmlElement element,
  _ParseContext context,
  int depth,
  Set<String> resolving,
  int limit,
) {
  if (element.name.local == _useTag) {
    return _estimateUseNodes(element, context, depth, resolving, limit);
  }
  var count = 1;
  if (_tagToKind[element.name.local] == SvgNodeKind.text &&
      _hasTextSpans(element)) {
    for (final child in element.children) {
      if (child is XmlText || child is XmlCDATA) count++;
      if (count > limit) return count;
    }
  }
  if (count > limit) return count;
  final id = _attributesOf(element)['id'];
  final marked = id != null && resolving.add(id);
  for (final child in element.childElements) {
    if (child.name.local == _useTag) {
      count += _estimateUseNodes(
        child,
        context,
        depth,
        resolving,
        limit - count,
      );
    } else if (_tagToKind.containsKey(child.name.local)) {
      count += _estimateElementNodes(
        child,
        context,
        depth,
        resolving,
        limit - count,
      );
    } else {
      count += _extraElementUnits(child);
    }
    if (count > limit) break;
  }
  if (marked) resolving.remove(id);
  return count;
}

/// Resolves `<use href="#id">` into a real subtree.
///
/// The referenced element is parsed **again** from the source XML (rather than
/// the already-built node tree being copied), which makes forward references
/// work for free: the id → element index is built over the whole document
/// before any node is created, so a `<use>` may precede its target's `<defs>`.
///
/// Semantics chosen (SVG2 "shadow tree" reading): the instance is a full
/// re-parse including the target's own `<animate>`/`<animateTransform>`
/// children, so an animated target animates in both places, and ids are left
/// as-is on the instance (this engine binds animations structurally, never by
/// id lookup, so duplicate ids can't mis-target anything).
///
/// Returns null — i.e. the `<use>` renders nothing, no throw — when the href
/// is missing/not a local `#id`, the target doesn't exist, the target's tag
/// isn't a renderable one, the reference forms a cycle, or nesting exceeds
/// [_maxUseDepth].
///
/// 把 `<use href="#id">` 解析成真实子树。
///
/// 被引用元素是从源 XML **重新解析**一遍（而不是拷贝已构建的节点树），这让
/// 前向引用天然可用：id → 元素索引在创建任何节点之前就已对整份文档建好，因此
/// `<use>` 可以出现在其目标 `<defs>` 之前。
///
/// 语义选择（按 SVG2 的"影子树"解读）：实例是包含目标自身
/// `<animate>`/`<animateTransform>` 子元素在内的完整重新解析，因此带动画的
/// 目标在两处都会播放动画；实例上的 id 原样保留（本引擎按结构挂载动画，从不
/// 按 id 查找，重复 id 不会导致误绑定）。
///
/// 以下情况返回 null（即该 `<use>` 不渲染任何内容，且不抛错）：href 缺失或
/// 不是本地 `#id`、目标不存在、目标标签不可渲染、引用成环，或嵌套超过
/// [_maxUseDepth]。
SvgNode? _resolveUse(XmlElement useElement, _ParseContext context) {
  final attributes = _attributesOf(useElement);
  final css = _cascadeAttributes(useElement, context, attributes);
  final href = attributes['href']?.trim(); // covers xlink:href (local name)
  if (href == null || !href.startsWith('#')) return null;
  final id = href.substring(1);
  if (id.isEmpty) return null;
  if (context.resolvingUseTargets.contains(id)) return null; // reference cycle
  if (context.useDepth >= _maxUseDepth) return null;
  // 只在最外层实例预检全部后代；内层无需重复估算，也不会画出半个 symbol。
  if (context.useDepth == 0) {
    final remaining =
        _ParseContext.maxInstantiatedNodes -
        context.instantiatedNodes -
        context.instantiatedExtraUnits;
    final needed = _estimateUseNodes(
      useElement,
      context,
      0,
      Set.of(context.resolvingUseTargets),
      remaining,
    );
    if (needed > remaining) {
      context.useExpansionTruncated = true;
      return null;
    }
  }

  final target = context.elementsById[id];
  if (target == null) return null; // dangling reference: render nothing
  final targetKind = _useTargetKind(target);
  if (targetKind == null ||
      !_matchesConditionalProcessing(target, context.languages)) {
    return null;
  }
  final targetTag = target.name.local;
  final dynamicPlacement = ['x', 'y'].any((axis) {
    final value = attributes[axis];
    return value != null && double.tryParse(value) == null;
  });

  // 包装分组与被引用目标都计入预算。
  // Reserve the <use> wrapper as well as its target.
  context.instantiatedNodes++;
  context.resolvingUseTargets.add(id);
  context.useDepth++;
  _normalizeColorAttributes(attributes);
  context.smilBaseStack.add(attributes);
  final instance = target.name.local == _useTag
      ? _resolveUse(target, context)
      : _parseElement(
          target,
          targetKind,
          context,
          useViewport: targetTag == _svgTag || targetTag == _symbolTag
              ? attributes
              : null,
        );
  if (instance == null) context.instantiatedExtraUnits++;
  context.smilBaseStack.removeLast();
  context.useDepth--;
  context.resolvingUseTargets.remove(id);

  final rawTransform = attributes['transform'];
  return SvgNode(
    kind: SvgNodeKind.group,
    attributes: {
      for (final entry in attributes.entries)
        if (!_usePlacementAttributes.contains(entry.key) ||
            (dynamicPlacement && (entry.key == 'x' || entry.key == 'y')))
          entry.key: entry.value,
    },
    children: [?instance],
    cssAnimations: css.animations,
    cssProperties: css.properties,
    transform: dynamicPlacement
        ? (rawTransform == null ? null : parseTransformMatrix(rawTransform))
        : _usePlacementTransform(attributes),
    dynamicUsePlacement: dynamicPlacement,
    clipPathId: parseUrlId(attributes['clip-path']),
    maskId: parseUrlId(attributes['mask']),
  );
}

/// Builds the instance's placement matrix from the `<use>` element's own
/// `transform` and `x`/`y` (SVG: `transform` first, then `translate(x, y)`).
///
/// The pure `x`/`y` case is computed directly in Dart so it works even where
/// the native library isn't loaded; only a real `transform` string needs the
/// Rust grammar parser.
///
/// 由 `<use>` 元素自身的 `transform` 与 `x`/`y` 构建实例的摆放矩阵（SVG 语义：
/// 先 `transform`，再 `translate(x, y)`）。
///
/// 纯 `x`/`y` 的情况直接在 Dart 里算出，因此原生库未加载时同样有效；只有真正
/// 带 `transform` 字符串时才需要 Rust 的语法解析器。
List<double>? _usePlacementTransform(Map<String, String> attributes) {
  final x = double.tryParse(attributes['x'] ?? '') ?? 0;
  final y = double.tryParse(attributes['y'] ?? '') ?? 0;
  final raw = attributes['transform'];
  if (raw == null) {
    if (x == 0 && y == 0) return null;
    return [1, 0, 0, 1, x, y];
  }
  return parseTransformMatrix(x == 0 && y == 0 ? raw : '$raw translate($x,$y)');
}

const _smilFill = 'fill';
const _smilStroke = 'stroke';
const _smilOpacity = 'opacity';
const _smilFillOpacity = 'fill-opacity';
const _smilStrokeOpacity = 'stroke-opacity';
const _smilStrokeWidth = 'stroke-width';
const _smilDashoffset = 'stroke-dashoffset';
const _smilRx = 'rx';
const _smilRy = 'ry';
const _smilCx = 'cx';
const _smilCy = 'cy';
const _smilFx = 'fx';
const _smilFy = 'fy';
const _smilOffset = 'offset';
const _smilR = 'r';
const _smilX2 = 'x2';
const _smilInitialColor = '#000000';

/// Initial numeric values already consumed by the geometry/stop/text painters.
/// 几何、色标与文本绘制器已有的数值初始值，不增加新的绘制通道。
const _smilInitialNumbers = {
  _smilR: 0.0,
  _smilCx: 0.0,
  _smilCy: 0.0,
  'x': 0.0,
  'y': 0.0,
  'x1': 0.0,
  _smilX2: 0.0,
  'y1': 0.0,
  'y2': 0.0,
  'width': 0.0,
  'height': 0.0,
  _smilRx: 0.0,
  _smilRy: 0.0,
  _smilOffset: 0.0,
  'stop-opacity': 1.0,
  'font-size': 16.0,
};

/// `values` and explicit `from` always retain precedence over a base value.
/// `values` 与显式 `from` 始终优先于基础值。
bool _isToAnimation(XmlElement element) =>
    element.getAttribute('from') == null &&
    element.getAttribute('to') != null &&
    (element.getAttribute('values')?.trim().isEmpty ?? true);

/// Resolve static attributes/CSS through the renderer's own inheritance rules.
/// Other animations' current values are deliberately excluded: this is a
/// parse-time approximation of SMIL's underlying animated value. Unresolved
/// paints (none/currentColor/URLs) cannot seed a literal colour timeline.
/// 按渲染器的继承规则解析静态属性与 CSS；不包含其它动画的当前值，作为 SMIL
/// underlying animated value 的解析期近似。none/currentColor/URL 等无法解析
/// 的涂料不能作为字面颜色时间线的起点。
String? _smilUnderlyingValue(
  XmlElement animation,
  _ParseContext context, {
  Map<String, String>? underlyingAttributes,
}) {
  final target = animation.parent;
  if (target is! XmlElement) return null;
  final name = animation.getAttribute('attributeName');
  if (name == null) return null;
  final chain = context.smilBaseStack.isNotEmpty
      ? context.smilBaseStack
      : <Map<String, String>>[];
  if (chain.isEmpty) {
    final ancestors = <XmlElement>[];
    for (XmlNode? node = target; node is XmlElement; node = node.parent) {
      ancestors.add(node);
    }
    for (final element in ancestors.reversed) {
      final attributes = _attributesOf(element);
      _cascadeAttributes(element, context, attributes);
      _normalizeColorAttributes(attributes);
      chain.add(attributes);
    }
  }
  final own = underlyingAttributes ?? chain.last;
  if (_colorAttributes.contains(name)) {
    if (name == _smilFill || name == _smilStroke) {
      for (final attributes in chain.reversed) {
        if (attributes.containsKey(name)) return attributes[name];
      }
      return name == _smilFill ? _smilInitialColor : null;
    }
    return own[name] ?? _smilInitialColor;
  }

  var style = ResolvedStyle.initial;
  for (final attributes in chain) {
    style = style.inherit(attributes, const XvgTheme());
  }
  final styled = switch (name) {
    _smilDashoffset => style.strokeDashoffset,
    _smilStrokeWidth => style.strokeWidth,
    _smilFillOpacity => style.fillOpacity,
    _smilStrokeOpacity => style.strokeOpacity,
    _smilOpacity => style.opacity,
    _ => null,
  };
  if (styled != null) return styled.toString();

  var raw = own[name];
  var initial = _smilInitialNumbers[name];
  final gradient = _gradientTags.contains(target.name.local);
  if (gradient && _gradientNumericAttributes.contains(name)) {
    initial = switch (name) {
      _smilX2 => 1,
      _smilCx || _smilCy || _smilR || _smilFx || _smilFy => 0.5,
      _ => 0,
    };
    if (name == _smilFx) raw ??= own[_smilCx];
    if (name == _smilFy) raw ??= own[_smilCy];
  } else if (target.name.local == 'rect') {
    if (name == _smilRx) raw ??= own[_smilRy];
    if (name == _smilRy) raw ??= own[_smilRx];
  }
  final text = raw?.trim();
  final percent =
      (gradient || name == _smilOffset) && text != null && text.endsWith('%');
  final number = text == null
      ? null
      : double.tryParse(percent ? text.substring(0, text.length - 1) : text);
  final base = number == null || !number.isFinite
      ? initial
      : (percent ? number / 100 : number);
  return base?.toString();
}

/// Parses numeric timelines; invalid duration/keyframes are ignored.
/// 解析数值动画；缺少正时长或有效关键帧时忽略。
/// Tests whether from-by or a declared sum adds to an underlying value. / 判断动画是否叠加在底值上。
bool _isAdditive(XmlElement element) {
  if (_isToAnimation(element)) return false;
  return element.getAttribute('additive') == 'sum' ||
      (element.getAttribute('by') != null &&
          element.getAttribute('from') == null &&
          element.getAttribute('to') == null &&
          element.getAttribute('values') == null);
}

SmilAnimation? _parseAnimate(
  XmlElement element,
  _ParseContext context, {
  Map<String, String>? underlyingAttributes,
}) {
  // 普通动画仅接受有效正时长；零时长语义留给 <set>。
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  final attributeName = element.getAttribute('attributeName');
  if (attributeName == null) return null;
  final values = parseSmilValues(
    values: element.getAttribute('values'),
    from: element.getAttribute('from'),
    to: element.getAttribute('to'),
    by: element.getAttribute('by'),
    underlying: _isToAnimation(element)
        ? _smilUnderlyingValue(
            element,
            context,
            underlyingAttributes: underlyingAttributes,
          )
        : null,
  );
  if (values == null) return null;

  final interpolation = _interpolation(element, values.length);
  if (interpolation == null) return null;
  final beginSpec = _parseElementBegin(element);
  return SmilAnimation(
    attributeName: attributeName,
    values: values,
    additiveBase: _isAdditive(element)
        ? double.tryParse(
                _smilUnderlyingValue(
                      element,
                      context,
                      underlyingAttributes: underlyingAttributes,
                    ) ??
                    '',
              ) ??
              0
        : null,
    accumulate:
        !_isToAnimation(element) && element.getAttribute('accumulate') == 'sum',
    duration: duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    // Provisional: overwritten by resolveSmilBeginTimes for syncbase refs.
    // 暂定值：同步基准引用会被 resolveSmilBeginTimes 覆盖。
    begin: beginSpec.offset,
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    calcMode: interpolation.mode,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
  );
}

/// SMIL list targets backed by geometry or style. / 由几何或样式消费的 SMIL 列表目标。
const _pointsAttribute = 'points', _dasharrayAttribute = 'stroke-dasharray';

/// Separators allowed between list components. / 列表分量间允许的分隔符。
final _listSeparator = RegExp(r'[\s,]+');

/// Parses a list track, using discrete transitions between incompatible lists. / 解析列表时间线，不兼容列表之间用离散过渡。
SmilListAnimation? _parseAnimateList(
  XmlElement element,
  String attribute,
  Map<String, String> underlying,
) {
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  final to = element.getAttribute('to');
  final from = element.getAttribute('from') ?? underlying[attribute];
  final raw =
      element.getAttribute('values') ??
      (to != null && from != null ? '$from;$to' : null);
  if (raw == null) return null;
  final sourceFrames = raw.split(';').map((frame) => frame.trim()).toList();
  if (sourceFrames.length < 2) return null;
  final points = attribute == _pointsAttribute;
  final frames = <List<double>>[];
  final units = <List<String>>[];
  for (final frame in sourceFrames) {
    if (!points && frame == 'none') {
      frames.add(const []);
      units.add(const []);
      continue;
    }
    final numbers = <double>[];
    final suffixes = <String>[];
    for (final token in frame.split(_listSeparator)) {
      final lower = token.toLowerCase();
      final suffix = points
          ? ''
          : lower.endsWith('%')
          ? '%'
          : lower.endsWith('em') || lower.endsWith('ex')
          ? lower.substring(lower.length - 2)
          : '';
      final number = points
          ? double.tryParse(token)
          : suffix.isEmpty
          ? resolveSvgLength(token)
          : double.tryParse(token.substring(0, token.length - suffix.length));
      if (number == null || !number.isFinite || (!points && number < 0)) {
        return null;
      }
      numbers.add(number);
      suffixes.add(suffix);
    }
    if (points && (numbers.length < 2 || numbers.length.isOdd)) return null;
    frames.add(numbers);
    units.add(suffixes);
  }
  final width = frames.first.length;
  final sameWidth = frames.every((frame) => frame.length == width);
  var sameUnits = true;
  if (sameWidth) {
    for (final frameUnits in units.skip(1)) {
      for (var i = 0; i < width; i++) {
        if (frameUnits[i] != units.first[i]) sameUnits = false;
      }
    }
  }
  final compatible = width > 0 && sameWidth && sameUnits;
  final interpolation = _interpolation(element, frames.length);
  if (interpolation == null) return null;
  final beginSpec = _parseElementBegin(element);
  return SmilListAnimation(
    attributeName: attribute,
    values: compatible
        ? frames
        : [
            for (var i = 0; i < frames.length; i++) [i.toDouble()],
          ],
    unitSuffixes: compatible && units.first.any((suffix) => suffix.isNotEmpty)
        ? units.first
        : null,
    serializedFrames: compatible ? null : sourceFrames,
    duration: duration,
    begin: beginSpec.offset,
    beginSpec: beginSpec,
    elementId: element.getAttribute('id'),
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    calcMode: interpolation.mode,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
  );
}

/// 路径几何属性名；作用于它的 `<animate>`/`<set>` 走路径通道。
const String _pathAttribute = 'd';

/// Parse path morphs, using the target's own `d` for a to-animation.
/// 解析路径变形；to-animation 使用目标自身的 `d`，形状不兼容时离散。
SmilPathAnimation? _parseAnimatePath(XmlElement element) {
  // 普通动画仅接受有效正时长；零时长语义留给 <set>。
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  final frames = parseSmilPathValues(
    values: element.getAttribute('values'),
    from: element.getAttribute('from'),
    to: element.getAttribute('to'),
    underlying: (element.parent as XmlElement?)?.getAttribute(_pathAttribute),
  );
  if (frames == null) return null;
  final interpolation = _interpolation(element, frames.length);
  if (interpolation == null) return null;
  final beginSpec = _parseElementBegin(element);
  return SmilPathAnimation(
    frames: frames,
    morph: buildPathMorphData(frames),
    duration: duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset,
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    calcMode: interpolation.mode,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
  );
}

/// 解析作用于 `d` 的 `<set>`：单值离散动画。无 `dur` 时活动期无限（从 begin
/// 起一直保持）；有 `dur` 且无 `fill="freeze"` 时结束后撤销覆盖。缺 `to` 时
/// 返回 null。
SmilPathAnimation? _parseSetPath(XmlElement element) {
  final to = element.getAttribute('to')?.trim();
  if (to == null || to.isEmpty) return null;
  final beginSpec = _parseElementBegin(element);
  final duration = parseSmilDuration(element.getAttribute('dur'));
  return SmilPathAnimation(
    frames: [to],
    duration: duration.isNegative ? Duration.zero : duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset,
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _setRepeatCount(element, duration),
    calcMode: SmilCalcMode.discrete,
  );
}

/// 解析作用于数值属性的 `<set>`（`opacity`、`fill-opacity` 等）：复用数值通道，
/// 用两个相同关键帧的离散 [SmilAnimation] 表达。`to` 不是纯数字时返回 null。
SmilAnimation? _parseSetNumeric(XmlElement element) {
  final attributeName = element.getAttribute('attributeName');
  final to = double.tryParse(element.getAttribute('to')?.trim() ?? '');
  if (attributeName == null || to == null || !to.isFinite) return null;
  final beginSpec = _parseElementBegin(element);
  final duration = parseSmilDuration(element.getAttribute('dur'));
  return SmilAnimation(
    attributeName: attributeName,
    values: [to, to],
    duration: duration.isNegative ? Duration.zero : duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset,
    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _setRepeatCount(element, duration),
    calcMode: SmilCalcMode.discrete,
  );
}

/// `<set>` 的重复次数：没有正时长（恒定的 set 语义）时忽略 `repeatCount`，
/// 避免一个恒定不变的 `<set>` 被算成无限循环而让 Ticker 停不下来。
SmilRepeatCount _setRepeatCount(XmlElement element, Duration duration) =>
    duration <= Duration.zero
    ? SmilRepeatCount.once
    : _repeatLimit(element, duration);

const _transformTypes = {
  'translate': SmilTransformType.translate,
  'scale': SmilTransformType.scale,
  'rotate': SmilTransformType.rotate,
  'skewX': SmilTransformType.skewX,
  'skewY': SmilTransformType.skewY,
};

/// 解析变换动画；仅保留正时长及受支持的变换类型。
SmilTransformAnimation? _parseAnimateTransform(XmlElement element) {
  // 普通动画仅接受有效正时长；零时长语义留给 <set>。
  final duration = parseSmilDuration(element.getAttribute('dur'));
  if (duration <= Duration.zero) return null;
  final type = _transformTypes[element.getAttribute('type')];
  if (type == null) return null; // unknown type: skip, render as no transform
  final rawFrames = parseSmilTransformKeyframes(
    values: element.getAttribute('values'),
    // Approximate underlying transform with the per-type identity.
    // 用各类型恒等值近似 underlying transform，不分解静态变换。
    from:
        element.getAttribute('from') ??
        (_isToAnimation(element)
            ? (type == SmilTransformType.scale ? '1 1' : '0')
            : null),
    to: element.getAttribute('to'),
    by: element.getAttribute('by'),
  );
  if (rawFrames == null) return null;

  final interpolation = _interpolation(element, rawFrames.length);
  if (interpolation == null) return null;
  final frames = [
    for (final frame in rawFrames) _normalizeTransformComponents(type, frame),
  ];
  if (element.getAttribute('values') == null &&
      element.getAttribute('to') == null &&
      element.getAttribute('by') != null) {
    if (element.getAttribute('from') == null) {
      frames[0] = List.filled(frames[1].length, 0);
    }
    frames[1] = [
      for (var i = 0; i < frames[1].length; i++) frames[0][i] + frames[1][i],
    ];
  }
  final beginSpec = _parseElementBegin(element);
  return SmilTransformAnimation(
    type: type,
    values: frames,
    replacesTransformStack: !_isAdditive(element),
    accumulate:
        !_isToAnimation(element) && element.getAttribute('accumulate') == 'sum',
    duration: duration,
    elementId: element.getAttribute('id'),
    beginSpec: beginSpec,
    begin: beginSpec.offset, // provisional, see _parseAnimate

    fillFreeze: element.getAttribute('fill') == 'freeze',
    repeatCount: _repeatLimit(element, duration),
    calcMode: interpolation.mode,
    keyTimes: interpolation.times,
    keySplines: interpolation.splines,
  );
}

/// Pads/derives a raw `<animateTransform>` keyframe (1-3 numbers, per SVG's
/// per-type shorthand grammar) into the fixed 3-component form
/// [SmilTransformAnimation] expects: `translate` → `[tx, ty(=0)]`, `scale` →
/// `[sx, sy(=sx)]`, `rotate` → `[angle, cx(=0), cy(=0)]`.
///
/// 把原始 `<animateTransform>` 关键帧（1~3 个数字，遵循 SVG 各 type 的简写
/// 语法）填充/派生为 [SmilTransformAnimation] 期望的固定 3 分量形式：
/// `translate` → `[tx, ty(=0)]`，`scale` → `[sx, sy(=sx)]`，`rotate` →
/// `[angle, cx(=0), cy(=0)]`，`skewX`/`skewY` → `[angle]`。
List<double> _normalizeTransformComponents(
  SmilTransformType type,
  List<double> raw,
) {
  switch (type) {
    case SmilTransformType.translate:
      final tx = raw.isNotEmpty ? raw[0] : 0.0;
      final ty = raw.length > 1 ? raw[1] : 0.0;
      return [tx, ty, 0];
    case SmilTransformType.scale:
      final sx = raw.isNotEmpty ? raw[0] : 1.0;
      final sy = raw.length > 1 ? raw[1] : sx;
      return [sx, sy, 0];
    case SmilTransformType.rotate:
      final angle = raw.isNotEmpty ? raw[0] : 0.0;
      final cx = raw.length > 1 ? raw[1] : 0.0;
      final cy = raw.length > 2 ? raw[2] : 0.0;
      return [angle, cx, cy];
    case SmilTransformType.skewX:
    case SmilTransformType.skewY:
      return [raw.isNotEmpty ? raw[0] : 0.0, 0, 0];
  }
}

/// style 标签和行内属性共享的名称。
const _styleAttribute = 'style';

/// 仅行内样式时复用的空索引。
final _inlineCssIndex = CssRuleIndex(const CssStylesheet([], {}));

/// 不经过 XML 类型外泄的元素适配器。
class _XmlCssElement implements CssElement {
  /// 记录原文档元素与当前解析缓存。
  _XmlCssElement(this.element, this.context);

  /// 原文档元素，仅解析期持有。
  final XmlElement element;

  /// 共享父链适配缓存。
  final _ParseContext context;

  /// 元素本地名。
  @override
  String get localName => element.name.local;

  /// 读取原始属性，避免层叠改变选择器匹配。
  @override
  String? attribute(String name) => element.getAttribute(name);

  /// 惰性适配原文档父元素。
  @override
  CssElement? get parent {
    final parent = element.parent;
    return parent is XmlElement ? context.cssElement(parent) : null;
  }
}

/// 无规则与行内样式时直接复用空结果，只查询已建立的属性表。
CssComputed _cascadeAttributes(
  XmlElement element,
  _ParseContext context,
  Map<String, String> attributes,
) {
  final raw = attributes[_styleAttribute];
  if (context.cssIndex == null && raw == null) return CssComputed.empty;
  return _applyElementCss(element, context, attributes, raw);
}

/// 慢路径解析声明并覆盖属性，返回动画与保留属性；调用方随后规范化颜色。
CssComputed _applyElementCss(
  XmlElement element,
  _ParseContext context,
  Map<String, String> attributes,
  String? raw,
) {
  final inline = raw == null || raw.isEmpty
      ? const <CssDeclaration>[]
      : parseCssDeclarations(raw);
  final index = context.cssIndex;
  if (index == null && inline.isEmpty) return CssComputed.empty;
  final css = computeCssStyle(
    index ?? _inlineCssIndex,
    context.cssElement(element),
    inline,
    normalizePresentation: _normalizePaintDeclaration,
  );
  if (css.attributes.isNotEmpty) attributes.addAll(css.attributes);
  return css;
}
