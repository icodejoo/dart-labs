## Unreleased

- On native platforms, encode and stage static SVG sources of 16 KiB or larger in the background, so the UI thread avoids encoding and copying costs that scale with source size.

## 0.4.1

- Reclaim native SVG trees and raster buffers on the raster worker to keep widget removal and cache eviction responsive.
- Android: return freed native heap pages on the raster worker after each prerender, so the UI thread no longer pays for the allocator's deferred page release.

## 0.4.0

- Prerender complex static SVG widgets (at least 100 paths or 15,000 points) on a native Rust worker with resvg, keeping the UI thread free while they load. Android presents them through external textures; other native platforms upload frame-paced 256 KiB strips. SVGs that embed raster images, or whose temporary layers would exceed the native budget, stay on the GPU path. Web is unchanged. Remove GPU path merging and its runtime pixel probe.
- Android: the package now registers a Java plugin class (`XvgPlugin`) for the external textures; no Kotlin Gradle plugin is required.
- Add `XvgCpuRaster.pinAndroidRasterThread` (default `true`): while a prerendered SVG loads and presents on Android, Flutter's raster thread is temporarily limited to faster cores.
- Native library size: drop the Flutter Rust Bridge panic-backtrace hook and console logger, which never run with the release `panic=immediate-abort` build, and disable unused bridge features. Android arm64 `libxvg.so` is 698 KB (0.3.1: 510 KB), including resvg.
- Static SVGs without width, height, or a viewBox use a 300 × 150 intrinsic viewport.
- Match browser rendering on the Dart animation path for SVG lengths, nested viewports, symbol instances, single-line text spans, clip and mask units, paint inheritance and order, and embedded image aspect ratio. SVGs without dimensions or a viewBox now default to 300 × 150.
- Support SMIL numeric and transform addition and accumulation, repeat duration, single-begin interval constraints, and point and dash list animation. Reject invalid SMIL timing lists and calibrate dashes with pathLength.

- Match browser SVG image rendering for transformed strokes, line caps and joins, dash patterns, affine linear gradients, visibility, blend modes and isolation, Gaussian blur filter regions, and bounding-box pattern tiles.
- Clip static and animated SVGs to the fitted SVG viewport intersected with the widget bounds. Root `overflow` is ignored, matching SVG loaded via browser `<img>` and the default `flutter_svg` hard-edge clip.
- Automatically cache eligible GPU-rendered SVGs as bitmaps fixed in image coordinates and transformed by Flutter. Once zoom settles, regenerate at the new resolution. Visible textures support unknown content bounds and `ColorFilter` and share a 32 MiB budget.
- Rust emits scoped clip commands for static SVGs, sharing inherited clip geometry across paths and images.
- Large static SVGs now parse on a background Rust worker on native platforms when their picture is uncached, reducing UI-thread work during the first render.

## 0.3.1

- Docs: pubspec `homepage` and `repository` now point to the package directory on the `main` branch.

## 0.3.0

- Fix: macOS builds failed at CodeSign when consuming the package from pub.dev because pub expands the framework's symlinks. The package now ships only `Versions/A`, and the podspec recreates the versioned-bundle symlinks at `pod install`. The archive no longer contains three copies of the binary.
- Fix root viewBox origin, scaling and preserveAspectRatio on the animated (Dart) path, including text dispatch and image-provider rasterization. Root width/height accept unitless and `px` values.
- `Xvg` / `SvgImageProvider` now route static SVGs containing `<text>` to the Dart engine so the text renders; documents without animations settle after the first frame. Explicit `StaticXvg` still skips text. The whole source follows Dart-path limits (no pattern/marker or tspan/textPath; filters limited to blur). `AnimationDetector.hasAnimations` keeps its meaning.
- Upgrade usvg to 0.50 (Windows x64 prebuilt 462 KB → 448 KB).
- **Breaking**: `XvgStatic` renamed to `StaticXvg` and `XvgAnimated` renamed to `AnimatedXvg` (Flutter-style naming; no deprecated aliases). `Xvg` is unchanged.

## 0.2.0

- **Breaking**: `maxFps` renamed to `fps`: null follows global; 0 freezes at the first frame; `double.infinity` is unlimited and ignores global.
- Add `Xvg.fps` for live global animation frame-rate control; external `animation` drivers and static sources are unaffected.
- `Xvg.ensureInitialized({double? fps})` sets the initial global `Xvg.fps` at startup (non-null only, applied on every call).
- Fix: the macOS prebuilt `xvg.framework/xvg` symlink pointed to the old `Versions/Current/svgx` name, and the published archive stored the framework symlinks as plain files, so linking a macOS app failed with `framework 'xvg' not found`. The link now points to `Versions/Current/xvg`, and releases are published from a Linux GitHub Actions job that keeps real symlinks.

## 0.1.3

- Docs: README wording rewritten in plain language.
- Add an experimental Flutter Web demo using Rust wasm, synchronous web initialization, browser source loading, and main-thread SMIL parsing. Native bridge and supported pub platforms remain unchanged.
- Build and deploy the demo under `xvg/demo/`; wasm artifacts are generated in CI and excluded from the pub package.

## 0.1.2

- Docs: new Chinese README (`README.zh-CN.md`); both READMEs gain a detailed `Xvg.string` guide, a complete API reference (caches, animation controller/events, image providers, `RustLib`) and table of contents. Dartdoc added for `XvgPixelSnap` members.
- A static showcase page is published at https://icodejoo.github.io/dart-labs/xvg/ (not part of the package).

## 0.1.1

- **Fix:** 0.1.0 was published without `lib/src/rust/` (the generated flutter_rust_bridge Dart bindings): an unanchored `rust/` rule in `.pubignore` also excluded it, so the package did not compile. The rule now only excludes the top-level `rust/` crate. Use 0.1.1.

## 0.1.0

Initial release.

* Static SVG: Rust (`usvg`) parsing into a cached `ui.Picture` — shapes,
  gradients, patterns, clip-path, mask, filters (Gaussian blur), `currentColor`,
  group/element opacity, embedded base64 images. Only `data:` URIs are decoded;
  `<image href>` never touches the local file system. Reference graphs and CSS
  are bounded to resist amplification attacks; parse untrusted SVG in a
  background isolate.
* Animated SVG: an original Dart-side engine, parsed once and sampled every
  frame with no per-frame FFI crossing.
  * SMIL: `<animate>`, `<animateTransform>`, `<animateMotion>`, `<set>`, clock
    values, begin-value-lists with syncbase/offset instances, restart rules.
  * CSS (SVGator CSS exports and a general subset): `@keyframes`, `animation`
    shorthand/longhand, per-keyframe `cubic-bezier`/`steps`, `transform` lists,
    `offset-path`, `d: path()` morphing, colors and `stroke-dasharray`.
    `transition-*`, `var()`/`calc()` and SVGator's JS export are not supported.
  * Group opacity, nested masks, clip paths, luminance/alpha masks and blur.
* `Xvg` dispatches to the static or animated path based on the source, with
  `string/asset/network/file/memory` constructors. `NetworkXvg`, `AssetXvg`,
  `FileXvg` and `MemoryXvg` sniff bytes and hand bitmaps to Flutter's decoder.
* Playback control: `XvgAnimationController` (play/pause/stop/seek, signed
  rates, once/loop/ping-pong ranges, duration fitting, cues), Flutter
  `Animation` driving via `XvgAnimated.animation`, and element/loop events
  (`onEvent`, CSS `@keyframes` events included). Animations pause while
  `TickerMode` is disabled.
* `XvgDocumentCache` with async parsing in a persistent isolate and `prewarm`.
* `XvgPixelSnap` viewport pixel alignment (`auto`, `always`, `never`).
* `XvgAnimationQuality` performance trade-offs on the animated path.
* Precompiled native libraries ship in the package (Android ×4 ABIs, iOS
  xcframework, macOS framework, Linux x64/arm64, Windows x64/arm64); consumers
  never compile Rust.
