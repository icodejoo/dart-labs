// Repeatable micro-benchmark harness for the Rust parsing path. Test-only
// (`#[cfg(test)]` in lib.rs), so nothing here reaches the shipped cdylib.
//
// Deliberately dependency-free (no criterion): adding a dev-dependency that
// needs to link the crate as an `rlib` would force `crate-type = [..., "rlib"]`
// on the library, and rustc refuses LTO for rlib targets — which would silently
// disable the `lto = true` the size work depends on. Plain `std::time::Instant`
// plus a counting global allocator is enough for the "before vs after" deltas
// this harness exists to produce.
//
// Run with (release codegen == shipped codegen, per Cargo's profile-selection
// table `cargo test --release` uses the `release` profile):
//   cargo test --release -- --ignored --nocapture --test-threads=1
//
// Rust 侧解析路径的可重复微基准。仅测试期编译（lib.rs 里 `#[cfg(test)]`），
// 不会进入发布的 cdylib。
//
// 刻意零依赖（不用 criterion）：引入需要把本 crate 当 `rlib` 链接的 dev
// 依赖，就得给 library 加 `crate-type = [..., "rlib"]`，而 rustc 对 rlib 目标
// 拒绝做 LTO——那会悄悄关掉体积优化赖以生效的 `lto = true`。用
// `std::time::Instant` 加一个计数用全局分配器，足够产出本harness要的前后对比。

use std::alloc::{GlobalAlloc, Layout};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;

use crate::api::svg::{parse_svg, scene_from_tree};
#[cfg(not(target_family = "wasm"))]
use crate::raster::deferred::ALLOCATOR as SYSTEM;
#[cfg(target_family = "wasm")]
use std::alloc::System as SYSTEM;

/// Wraps the system allocator to count allocations while [COUNTING] is on.
///
/// Gated by a relaxed flag rather than always-on so the timing pass is not
/// perturbed by the counters; the allocation pass turns it on.
///
/// 包裹系统分配器，在 [COUNTING] 打开时统计分配次数。
///
/// 用一个 relaxed 标志位门控而非始终开启，避免计数器干扰计时那一趟；
/// 统计分配的那一趟再打开。
struct CountingAlloc;

static COUNTING: AtomicBool = AtomicBool::new(false);
static ALLOCS: AtomicU64 = AtomicU64::new(0);
static ALLOC_BYTES: AtomicU64 = AtomicU64::new(0);

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if COUNTING.load(Ordering::Relaxed) {
            ALLOCS.fetch_add(1, Ordering::Relaxed);
            ALLOC_BYTES.fetch_add(layout.size() as u64, Ordering::Relaxed);
        }
        SYSTEM.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        SYSTEM.dealloc(ptr, layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        if COUNTING.load(Ordering::Relaxed) {
            ALLOCS.fetch_add(1, Ordering::Relaxed);
            ALLOC_BYTES.fetch_add(new_size as u64, Ordering::Relaxed);
        }
        SYSTEM.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static GLOBAL: CountingAlloc = CountingAlloc;

/// Number of full passes over a corpus per measured run.
/// 每次测量对整个语料跑几遍。
const PASSES: usize = 20;
/// Warmup passes discarded before measuring. / 测量前丢弃的预热遍数。
const WARMUP: usize = 3;

/// Loads the 1000 real Iconify `Mdi` icon sources the Dart benchmark app uses,
/// straight out of its generated Dart list — the same corpus the numbers in
/// `docs/performance-benchmarks.md` were taken on, not a synthetic stand-in.
///
/// 直接从 Dart 基准应用生成的列表里读出它用的 1000 个真实 Iconify `Mdi` 图标源
/// ——与 `docs/performance-benchmarks.md` 里数据同一套语料，不是合成替代品。
fn mdi_corpus() -> Vec<String> {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../benchmark/bench_app/lib/mdi_icons_1000.dart"
    );
    let src = std::fs::read_to_string(path).expect("mdi_icons_1000.dart must be readable");
    src.lines()
        .filter_map(|l| {
            let l = l.trim();
            let inner = l.strip_prefix('\'')?.strip_suffix("',")?;
            inner.starts_with("<svg").then(|| inner.to_string())
        })
        .collect()
}

/// Feature-heavy sources: gradient, clipPath, mask, pattern and blur, i.e. the
/// branches the plain icon corpus never touches.
///
/// 重特效语料：渐变、clipPath、mask、pattern、模糊——纯图标语料碰不到的分支。
fn effects_corpus() -> Vec<String> {
    const GRADIENT: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100">
        <defs>
            <linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="0.5" stop-color="#0f0"/><stop offset="1" stop-color="#00f"/></linearGradient>
            <radialGradient id="r"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#000"/></radialGradient>
        </defs>
        <rect x="0" y="0" width="50" height="100" fill="url(#g)"/>
        <circle cx="70" cy="50" r="25" fill="url(#r)" stroke="url(#g)" stroke-width="3"/>
    </svg>"##;
    const CLIP_MASK: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100">
        <defs>
            <clipPath id="c"><circle cx="50" cy="50" r="30"/></clipPath>
            <mask id="m"><rect x="0" y="0" width="60" height="100" fill="#fff"/><circle cx="80" cy="20" r="15" fill="#888"/></mask>
        </defs>
        <g clip-path="url(#c)" mask="url(#m)">
            <rect x="0" y="0" width="100" height="100" fill="#00f"/>
            <rect x="10" y="10" width="30" height="30" fill="#0f0"/>
            <path d="M5 95 L45 55 L95 95 Z" fill="#f00"/>
        </g>
    </svg>"##;
    const PATTERN_BLUR: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100">
        <defs>
            <pattern id="p" patternUnits="userSpaceOnUse" width="10" height="10"><rect width="5" height="5" fill="#f00"/><circle cx="7" cy="7" r="2" fill="#00f"/></pattern>
            <filter id="b"><feGaussianBlur stdDeviation="2.5"/></filter>
        </defs>
        <rect x="0" y="0" width="100" height="100" fill="url(#p)"/>
        <g filter="url(#b)"><path d="M10 10 C40 0 60 100 90 90 L90 10 Z" fill="#0a0"/></g>
    </svg>"##;
    vec![
        GRADIENT.to_string(),
        CLIP_MASK.to_string(),
        PATTERN_BLUR.to_string(),
    ]
}

/// A single big multi-contour path, to isolate the per-point geometry cost from
/// the per-document XML/tree cost.
///
/// 单个大型多段路径，把"每点几何成本"从"每文档 XML/树成本"里剥离出来。
fn big_path_corpus() -> Vec<String> {
    let mut d = String::from("M0 0");
    for i in 0..2000 {
        let f = i as f32;
        d.push_str(&format!(
            " C{} {} {} {} {} {}",
            f,
            f * 0.5,
            f * 1.5,
            f,
            f * 2.0,
            f * 0.25
        ));
    }
    d.push('Z');
    // Fill only, no stroke: a stroke on a 2000-cubic self-intersecting path
    // makes usvg compute a stroke bounding box (tiny-skia path stroker), which
    // costs ~17ms and would swamp the geometry cost this corpus isolates.
    //
    // 只填充不描边：给 2000 段三次贝塞尔的自相交路径加描边，会让 usvg 去算
    // 描边包围盒（tiny-skia 描边器），单次约 17ms，会把本语料想隔离的几何
    // 成本完全盖掉。
    vec![format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4000\" height=\"4000\" viewBox=\"0 0 4000 4000\"><g transform=\"rotate(13 5 5) scale(1.5)\"><path d=\"{d}\" fill=\"#f80\"/></g></svg>"
    )]
}

/// A group of many paths under one many-path `<mask>`. The wire format carries
/// an owned `SvgMask` (with all of the mask's own paths) on **every** masked
/// path, so this corpus exposes that as O(paths × mask-paths) — a shape real
/// icons do not have, measured here so the cost is documented rather than
/// assumed.
///
/// 一个多路径 `<mask>` 下挂着很多路径的分组。wire 格式让**每条**被遮罩的路径都
/// 带一份自有的 `SvgMask`（含该遮罩自己的全部路径），因此本语料把这一点暴露为
/// O(路径数 × 遮罩路径数)——真实图标不是这个形状，测出来是为了让成本有据可查，
/// 而不是靠假设。
fn mask_fanout_corpus() -> Vec<String> {
    const N: usize = 120;
    let mut mask_body = String::new();
    let mut group_body = String::new();
    for i in 0..N {
        let f = i as f32;
        mask_body.push_str(&format!(
            "<rect x=\"{}\" y=\"{}\" width=\"7\" height=\"7\" fill=\"#fff\"/>",
            f, f
        ));
        group_body.push_str(&format!(
            "<rect x=\"{}\" y=\"{}\" width=\"9\" height=\"9\" fill=\"#00f\"/>",
            f * 1.1,
            f * 1.3
        ));
    }
    vec![format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"200\" viewBox=\"0 0 200 200\"><defs><mask id=\"m\">{mask_body}</mask></defs><g mask=\"url(#m)\">{group_body}</g></svg>"
    )]
}

/// Per-parse latency percentiles in microseconds. / 单次解析延迟分位数（微秒）。
struct Stats {
    n: usize,
    avg: f64,
    p50: f64,
    p90: f64,
    p99: f64,
    max: f64,
}

impl std::fmt::Display for Stats {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "n={} avg={:.3}us p50={:.3}us p90={:.3}us p99={:.3}us max={:.3}us",
            self.n, self.avg, self.p50, self.p90, self.p99, self.max
        )
    }
}

fn stats(mut samples: Vec<f64>) -> Stats {
    if samples.is_empty() {
        return Stats {
            n: 0,
            avg: 0.0,
            p50: 0.0,
            p90: 0.0,
            p99: 0.0,
            max: 0.0,
        };
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let n = samples.len();
    let pick = |q: f64| samples[((n as f64 * q) as usize).min(n - 1)];
    Stats {
        n,
        avg: samples.iter().sum::<f64>() / n as f64,
        p50: pick(0.50),
        p90: pick(0.90),
        p99: pick(0.99),
        max: samples[n - 1],
    }
}

/// Times `parse_svg` over `corpus`, [PASSES] times, one sample per parse.
/// 对 `corpus` 跑 [PASSES] 遍 `parse_svg` 计时，每次解析一个样本。
fn time_corpus(corpus: &[String], current_color: Option<u32>) -> Stats {
    for _ in 0..WARMUP {
        for s in corpus {
            let _ =
                std::hint::black_box(parse_svg(s.clone(), current_color).map(|s| s.paths.len()));
        }
    }
    let mut samples = Vec::with_capacity(corpus.len() * PASSES);
    for _ in 0..PASSES {
        for s in corpus {
            // `s.clone()` mirrors the FFI boundary, which always hands
            // `parse_svg` a freshly owned String; excluded from the timed
            // window so only parsing is measured.
            //
            // `s.clone()` 复现 FFI 边界——那里总是给 `parse_svg` 一个新拥有的
            // String；克隆放在计时窗口之外，只测解析本身。
            let owned = s.clone();
            let t = Instant::now();
            let out = parse_svg(owned, current_color);
            let dt = t.elapsed();
            let _ = std::hint::black_box(out.map(|s| s.paths.len()));
            samples.push(dt.as_nanos() as f64 / 1000.0);
        }
    }
    stats(samples)
}

/// Times only the usvg-tree → [crate::api::svg::SvgScene] conversion, with the
/// usvg parse hoisted out — i.e. exactly the code in `src/api/svg.rs` that is
/// ours to optimize.
///
/// 只给 usvg 树 → [crate::api::svg::SvgScene] 的转换计时，usvg 解析提到循环外
/// ——也就是 `src/api/svg.rs` 里真正属于我们、可优化的那部分代码。
/// Parses every source in `corpus` into a `usvg::Tree`, silently dropping ones
/// that fail to parse.
///
/// 把 `corpus` 里每个源解析为 `usvg::Tree`，解析失败的静默丢弃。
fn build_trees(corpus: &[String]) -> Vec<usvg::Tree> {
    let opt = usvg::Options::default();
    corpus
        .iter()
        .filter_map(|s| usvg::Tree::from_str(s, &opt).ok())
        .collect()
}

fn time_convert(corpus: &[String]) -> Stats {
    let trees = build_trees(corpus);
    for _ in 0..WARMUP {
        for t in &trees {
            std::hint::black_box(scene_from_tree(t).paths.len());
        }
    }
    let mut samples = Vec::with_capacity(trees.len() * PASSES);
    for _ in 0..PASSES {
        for tree in &trees {
            let t = Instant::now();
            let scene = scene_from_tree(tree);
            let dt = t.elapsed();
            std::hint::black_box(scene.paths.len());
            samples.push(dt.as_nanos() as f64 / 1000.0);
        }
    }
    stats(samples)
}

/// Allocation count / bytes per parse, averaged over one pass of `corpus`.
/// 每次解析的分配次数/字节数，对 `corpus` 跑一遍求平均。
fn alloc_corpus(corpus: &[String], current_color: Option<u32>) -> (f64, f64) {
    // Pre-clone so the Strings the loop feeds in are not counted.
    // 预先克隆，使循环喂进去的 String 不被计入。
    let owned: Vec<String> = corpus.to_vec();
    ALLOCS.store(0, Ordering::Relaxed);
    ALLOC_BYTES.store(0, Ordering::Relaxed);
    COUNTING.store(true, Ordering::Relaxed);
    for s in &owned {
        let scene = parse_svg(s.clone(), current_color);
        let _ = std::hint::black_box(scene.map(|s| s.paths.len()));
    }
    COUNTING.store(false, Ordering::Relaxed);
    let n = owned.len() as f64;
    // Subtract the one `s.clone()` per iteration that the loop itself does.
    // 扣掉循环自身每轮那一次 `s.clone()`。
    (
        (ALLOCS.load(Ordering::Relaxed) as f64 / n) - 1.0,
        ALLOC_BYTES.load(Ordering::Relaxed) as f64 / n,
    )
}

fn report(label: &str, corpus: &[String], current_color: Option<u32>) {
    let t = time_corpus(corpus, current_color);
    let (allocs, bytes) = alloc_corpus(corpus, current_color);
    println!("[{label}] {t} allocs/parse={allocs:.1} alloc_bytes/parse={bytes:.0}");
    println!("[{label}/convert-only] {}", time_convert(corpus));
    let (xml, tree) = time_usvg_phases(corpus);
    println!("[{label}/usvg-xml-only] {xml}");
    println!("[{label}/usvg-tree-only] {tree}");
    let (sse, bytes) = time_sse_encode(corpus);
    println!("[{label}/frb-sse-encode] {sse} wire_bytes/parse={bytes:.0}");
    let p = alloc_phases(corpus);
    println!(
        "[{label}/alloc-phases] xml={:.1}({:.0}B) tree={:.1}({:.0}B) convert={:.1}({:.0}B) sse={:.1}({:.0}B)",
        p[0].0, p[0].1, p[1].0, p[1].1, p[2].0, p[2].1, p[3].0, p[3].1
    );
}

/// Runs `f` with the counting allocator armed, returning its value plus the
/// (allocations, bytes) it made. Everything outside the closure — including the
/// drop of the returned value — is excluded.
///
/// 在打开计数分配器的状态下运行 `f`，返回其结果以及期间的（分配次数, 字节数）。
/// 闭包之外的一切——包括返回值的析构——都不计入。
fn counted<T>(f: impl FnOnce() -> T) -> (T, u64, u64) {
    let a0 = ALLOCS.load(Ordering::Relaxed);
    let b0 = ALLOC_BYTES.load(Ordering::Relaxed);
    COUNTING.store(true, Ordering::Relaxed);
    let v = f();
    COUNTING.store(false, Ordering::Relaxed);
    (
        v,
        ALLOCS.load(Ordering::Relaxed) - a0,
        ALLOC_BYTES.load(Ordering::Relaxed) - b0,
    )
}

/// Per-phase allocation attribution: `[xml, usvg-tree, convert, frb-sse]`,
/// each `(allocs/parse, bytes/parse)`.
///
/// The latency split already exists ([time_usvg_phases] / [time_convert] /
/// [time_sse_encode]) but latency on this machine carries ~10% run-to-run
/// noise, while allocation counts are exactly reproducible. Splitting them by
/// phase is what turns "33 allocations per parse" into an actionable statement
/// about *whose* allocations they are.
///
/// 分阶段的分配归因：`[xml, usvg 树, 转换, FRB SSE]`，各为
/// `(每次解析分配次数, 每次解析字节数)`。
///
/// 延迟拆分已经有了（[time_usvg_phases]/[time_convert]/[time_sse_encode]），
/// 但这台机器的延迟有约 10% 的跨运行噪声，而分配次数是完全可复现的。按阶段
/// 拆开，才能把"每次解析 33 次分配"变成"这些分配分别是谁的"这种可行动的结论。
fn alloc_phases(corpus: &[String]) -> [(f64, f64); 4] {
    use crate::frb_generated::SseEncode;
    use flutter_rust_bridge::for_generated::SseSerializer;

    let opt = usvg::Options::default();
    let mut acc = [(0u64, 0u64); 4];
    let mut n = 0f64;
    for s in corpus {
        let (doc, a0, b0) = counted(|| usvg::roxmltree::Document::parse(s).expect("valid xml"));
        let (tree, a1, b1) = counted(|| usvg::Tree::from_xmltree(&doc, &opt));
        let Ok(tree) = tree else { continue };
        let (scene, a2, b2) = counted(|| scene_from_tree(&tree));
        let (len, a3, b3) = counted(move || {
            let mut ser = SseSerializer::new();
            scene.sse_encode(&mut ser);
            ser.cursor.into_inner().len()
        });
        std::hint::black_box(len);
        for (slot, (a, b)) in acc.iter_mut().zip([(a0, b0), (a1, b1), (a2, b2), (a3, b3)]) {
            slot.0 += a;
            slot.1 += b;
        }
        n += 1.0;
    }
    acc.map(|(a, b)| (a as f64 / n, b as f64 / n))
}

/// Times the FRB SSE serialization of an already-built scene, and reports the
/// wire size. `parse_svg` is `#[frb(sync)]`, so this cost is paid inside the
/// same blocking FFI call the Dart side measures — it is part of the
/// Dart-observed "parse" number even though it is not parsing.
///
/// 给已构建好的 scene 的 FRB SSE 序列化计时，并报告线路字节数。`parse_svg` 是
/// `#[frb(sync)]`，这笔成本就发生在 Dart 侧测量的那次阻塞 FFI 调用内部——它虽
/// 然不是解析，却计入 Dart 观测到的"解析"耗时。
fn time_sse_encode(corpus: &[String]) -> (Stats, f64) {
    // The `SseEncode` trait is generated into `crate::frb_generated` by FRB's
    // `frb_generated_sse_codec!` macro, not exported from the FRB crate itself.
    // `SseEncode` trait 由 FRB 的 `frb_generated_sse_codec!` 宏生成在
    // `crate::frb_generated` 里，并非 FRB crate 自身导出的类型。
    use crate::frb_generated::SseEncode;
    use flutter_rust_bridge::for_generated::SseSerializer;

    let scenes: Vec<crate::api::svg::SvgScene> =
        build_trees(corpus).iter().map(scene_from_tree).collect();
    let mut samples = Vec::with_capacity(scenes.len() * PASSES);
    let mut total_bytes = 0u64;
    for pass in 0..(PASSES + WARMUP) {
        for scene in &scenes {
            // `sse_encode` consumes the scene, so each pass needs its own copy;
            // the clone is outside the timed window.
            // `sse_encode` 会消耗 scene，每遍都得有自己的副本；克隆在计时窗口外。
            let owned = scene.clone();
            let mut ser = SseSerializer::new();
            let t = Instant::now();
            owned.sse_encode(&mut ser);
            let dt = t.elapsed();
            let n = ser.cursor.into_inner().len();
            std::hint::black_box(n);
            if pass >= WARMUP {
                samples.push(dt.as_nanos() as f64 / 1000.0);
                total_bytes += n as u64;
            }
        }
    }
    let bytes = total_bytes as f64 / samples.len() as f64;
    (stats(samples), bytes)
}

/// Splits usvg's cost into "roxmltree XML parse" and "XML → usvg::Tree", to see
/// which upstream phase dominates before deciding whether anything upstream is
/// even worth attacking.
///
/// 把 usvg 的成本拆成"roxmltree XML 解析"与"XML → usvg::Tree"两段，先看清
/// 上游哪一段占主导，再决定上游值不值得动。
fn time_usvg_phases(corpus: &[String]) -> (Stats, Stats) {
    let opt = usvg::Options::default();
    let mut xml = Vec::with_capacity(corpus.len() * PASSES);
    let mut tree = Vec::with_capacity(corpus.len() * PASSES);
    for pass in 0..(PASSES + WARMUP) {
        for s in corpus {
            let t0 = Instant::now();
            let doc = usvg::roxmltree::Document::parse(s).expect("valid xml");
            let d0 = t0.elapsed();
            let t1 = Instant::now();
            let parsed = usvg::Tree::from_xmltree(&doc, &opt);
            let d1 = t1.elapsed();
            std::hint::black_box(parsed.map(|t| t.root().children().len()).unwrap_or(0));
            if pass >= WARMUP {
                xml.push(d0.as_nanos() as f64 / 1000.0);
                tree.push(d1.as_nanos() as f64 / 1000.0);
            }
        }
    }
    (stats(xml), stats(tree))
}

/// FNV-1a over every verb byte and every point's raw `f32` bits across a
/// corpus, so a geometry change can be shown to be **bit-identical** rather
/// than merely "tests still pass". Compare the printed value before and after.
///
/// 对整个语料的每个 verb 字节与每个点的 `f32` 原始位做 FNV-1a，使几何改动能被
/// 证明为**逐位一致**，而不只是"测试还过"。对比改动前后打印的值即可。
fn fingerprint(corpus: &[String], current_color: Option<u32>) -> u64 {
    let mut hash = GeometryFingerprint(0xcbf2_9ce4_8422_2325);
    for source in corpus {
        hash.scene(&parse_svg(source.clone(), current_color).expect("corpus must parse"));
    }
    hash.0
}

/// FNV-1a writer for the replay's geometric structure. / 回放几何结构的 FNV-1a 写入器。
struct GeometryFingerprint(u64);

impl GeometryFingerprint {
    /// Adds bytes in wire order. / 按传输顺序计入字节。
    fn bytes(&mut self, bytes: &[u8]) {
        for byte in bytes {
            self.0 ^= u64::from(*byte);
            self.0 = self.0.wrapping_mul(0x100_0000_01b3);
        }
    }

    /// Preserves length and raw float bits. / 保留长度与浮点原始位。
    fn floats(&mut self, values: &[f32]) {
        self.bytes(&(values.len() as u64).to_le_bytes());
        for value in values {
            self.bytes(&value.to_bits().to_le_bytes());
        }
    }

    /// Encodes one path stream with framing. / 编码一个有边界标记的路径流。
    fn geometry(&mut self, verbs: &[u8], points: &[f32]) {
        self.bytes(&(verbs.len() as u64).to_le_bytes());
        self.bytes(verbs);
        self.floats(points);
    }

    /// Includes draw order, clip ownership and composed layer scopes. / 计入绘制顺序、裁剪归属和合成边界。
    fn commands(&mut self, commands: &[crate::api::svg::SvgCommand]) {
        self.bytes(&(commands.len() as u64).to_le_bytes());
        for command in commands {
            self.bytes(&[command.kind]);
            self.bytes(&command.index.to_le_bytes());
            self.floats(&[command.opacity]);
        }
    }

    /// Walks fill and stroke streams plus reusable subpictures. / 遍历填充、描边流和可复用子图。
    fn paths(&mut self, paths: &[crate::api::svg::SvgPath]) {
        self.bytes(&(paths.len() as u64).to_le_bytes());
        for path in paths {
            self.geometry(&path.verbs, &path.points);
            if let Some(stroke) = &path.stroke_style {
                self.bytes(&[stroke.flags]);
                self.floats(&[stroke.miter_limit]);
                self.floats(stroke.matrix.as_deref().unwrap_or_default());
                if let Some(geometry) = &stroke.geometry {
                    self.geometry(&geometry.verbs, &geometry.points);
                }
            }
            if let Some(effects) = &path.effects {
                self.effects(effects);
            }
        }
    }

    /// Includes geometry and scopes of masks and both pattern paints. / 计入遮罩与两类图案的几何及边界。
    fn effects(&mut self, effects: &crate::api::svg::SvgEffects) {
        if let Some(mask) = &effects.mask {
            self.paths(&mask.paths);
            self.commands(&mask.commands);
        }
        for pattern in [&effects.fill_pattern, &effects.stroke_pattern]
            .into_iter()
            .flatten()
        {
            self.paths(&pattern.paths);
            self.commands(&pattern.commands);
        }
    }

    /// Encodes a standalone display list. / 编码独立显示列表。
    fn scene(&mut self, scene: &crate::api::svg::SvgScene) {
        self.floats(&[scene.width, scene.height]);
        self.paths(&scene.paths);
        if let Some(list) = &scene.display_list {
            self.commands(&list.commands);
            for clip in &list.clips {
                self.bytes(&[u8::from(clip.even_odd)]);
                self.geometry(&clip.verbs, &clip.points);
            }
            for effect in &list.group_effects {
                self.effects(effect);
            }
        }
    }
}

/// Changes only clip ownership or the separate dash stream and checks the hash. / 单独改变裁剪归属或虚线流并核对指纹。
#[test]
fn fingerprint_tracks_clip_scope_and_separate_stroke_stream() {
    let source = "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='40'><defs><clipPath id='c'><circle cx='20' cy='20' r='15'/></clipPath></defs><rect clip-path='url(#c)' width='30' height='30' stroke='red' stroke-dasharray='3 2'/><circle cx='15' cy='15' r='5'/></svg>";
    let original = parse_svg(source.into(), None).unwrap();
    let hash = |scene: &crate::api::svg::SvgScene| {
        let mut hash = GeometryFingerprint(0xcbf2_9ce4_8422_2325);
        hash.scene(scene);
        hash.0
    };
    let mut different_clip = original.clone();
    let commands = &mut different_clip.display_list.as_mut().unwrap().commands;
    let draw = commands
        .iter()
        .position(|command| command.kind == 0)
        .unwrap();
    commands[draw].index = 1;
    assert_ne!(hash(&original), hash(&different_clip));
    let mut different_stroke = original.clone();
    let stroke = different_stroke.paths[0].stroke_style.as_mut().unwrap();
    stroke.geometry.as_mut().unwrap().points[0] += 1.0;
    assert_ne!(hash(&original), hash(&different_stroke));
}

#[test]
#[ignore = "output fingerprint, run explicitly with --ignored"]
fn bench_output_fingerprint() {
    let mdi = mdi_corpus();
    println!("[fingerprint/mdi1000] {:#018x}", fingerprint(&mdi, None));
    println!(
        "[fingerprint/mdi1000+cc] {:#018x}",
        fingerprint(&mdi, Some(0xFFFF7A00))
    );
    println!(
        "[fingerprint/effects] {:#018x}",
        fingerprint(&effects_corpus(), None)
    );
    println!(
        "[fingerprint/bigpath] {:#018x}",
        fingerprint(&big_path_corpus(), None)
    );
}

#[test]
#[ignore = "benchmark, run explicitly with --ignored"]
fn bench_parse_svg() {
    let mdi = mdi_corpus();
    assert_eq!(mdi.len(), 1000, "expected the full 1000-icon corpus");
    println!("--- xvg rust parse benchmark (passes={PASSES}, warmup={WARMUP}) ---");
    report("mdi1000/no-current-color", &mdi, None);
    report("mdi1000/current-color", &mdi, Some(0xFFFF7A00));
    report("effects", &effects_corpus(), None);
    report("bigpath2000cubics", &big_path_corpus(), None);
    report("maskfanout120x120", &mask_fanout_corpus(), None);
}
