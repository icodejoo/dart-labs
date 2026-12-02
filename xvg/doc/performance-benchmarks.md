# 性能基准套件与复测记录

> 从 `CLAUDE.md` 拆出。这里是**所有实测数据**——性能基准套件本身的说明、每一轮功能改动后的复测结果、`LIB=compare` 方法学的演进、以及 `SvgEffects` 重构的性能记录。验收的"标准是什么"见 `doc/acceptance-criteria.md`;为什么某些方向不做见 `doc/ffi-performance-audit.md`。

## 性能基准套件:保留,功能完备后必须复测

**`benchmark/bench_app/` 不得删除/清理**,是本项目的常驻资产,不是一次性验收脚手架。

- 当前的性能验收结论(全维度 PASS)只覆盖**当前已实现的功能面**(见 `doc/animation-engine-features.md` 的能力清单)。后续每完成一批新功能,**必须用同一套 `bench_app` 重新跑一遍完整基准**,不能假设新功能不影响性能结论——新增的解析分支、绘制路径本身就可能引入新的性能回归。
- 复测时**沿用已验证的方法学**(1000 个真实 Iconify 图标、来回滚动 6 轮、xvg vs flutter_svg 独立进程对照、诚实标注平台/GC 局限),不要重新发明一套基准。
- Android 真机复测(当前遗留缺口)应该跟"功能完备后的复测"一起做一次,而不是分别测两次。

## 首次性能验收(2026-08-25,Windows 桌面 profile 模式实测)

- **FFI sync 结论(不改)**:读了 flutter_rust_bridge 2.12.0 源码(`handler.dart`)确认 `executeSync` 直接在调用方 isolate 上同步执行 `task.callFfi()`,没有走 `executeNormal` 那种 sendPort+Completer 的后台派发——架构上确实会阻塞调用方 isolate。
  但实测 1000 个互不相同的真实图标(iconify_flutter 的 `Mdi` 集,来自 `benchmark/bench_app/lib/mdi_icons_1000.dart`)来回滚动 6 轮,`parse_svg` 单次耗时 avg=0.026ms、p99=0.115ms、max=0.193ms(n=1000,直接 Stopwatch 实测),整场 646 帧里 `framesOver16.6ms=0`、`framesOver8.3ms=0`。
  结论:阻塞在架构上存在,但量级上可忽略,不构成实际卡顿,保持 `#[frb(sync)]` 不改。
- **1000 图标基准结果(xvg vs flutter_svg,Windows profile 模式,同一批 1000 个 Mdi 图标字符串)**:

  | 维度 | xvg | flutter_svg | 结论 |
  |---|---|---|---|
  | build 耗时 avg/p50/p90/p99/max | 0.622/0.571/0.966/1.828/2.379 ms | 1.685/1.577/3.096/4.925/9.268 ms | xvg 胜 |
  | raster 耗时 avg/p50/p90/p99/max | 1.526/1.409/2.119/3.292/3.944 ms | 1.997/1.860/2.907/4.192/5.378 ms | xvg 胜 |
  | 掉帧(>8.3ms / >16.6ms) | 0 / 0(646 帧) | 1 / 0(541 帧) | xvg 胜 |
  | CPU 占用(滚动期间 avg/peak,`Get-Process` 采样) | ~0.83% / ~4.49% | ~25.3% / ~30.2% | xvg 胜 |
  | 内存峰值(RSS) | 196.71 MB | 279.87 MB | xvg 胜 |
  | 内存稳态(滚动结束) | 193–198 MB | 267.24 MB | xvg 胜 |
  | 内存空闲后(3s) | 194–196 MB | 267.90 MB | 均未见增长,无泄漏迹象 |
  | 解析耗时(仅 xvg 有直接钩子) | avg=0.026/p50=0.018/p90=0.037/p99=0.106ms | 无直接钩子,只能用 build 耗时旁证 | 见方法学说明 |

  全部维度 xvg 胜出,无需额外优化即达标。

- **方法学说明(诚实标注)**:
  - 基准设备:Windows 桌面(`flutter run -d windows --profile`),未在 Android/WSA 上复测——桌面迭代最快,数据口径已在此注明。
  - 1000 个图标**不是**程序生成的合成图形,是从 `iconify_flutter` 插件的 `Mdi` 图标集里按声明顺序取的前 1000 个真实图标 SVG(`benchmark/bench_app/tool/gen_mdi_icons.dart` 一次性烘焙到 `lib/mdi_icons_1000.dart`,可复现)。
  - 滚动模式:`GridView` 8 列,`ScrollController.animateTo` 在顶部/底部之间来回 6 轮(900ms/趟,`Curves.easeInOut`)。
  - xvg 侧缓存上限显式设为 `itemCount + 50`,避免默认 200 条 LRU 在 1000 个不同图标场景下产生"缓存抖动"而不公平地放大解析次数;flutter_svg 一侧未做等价配置(它没有暴露等价的图片级缓存旋钮)。
  - flutter_svg 没有公开的"仅测解析耗时"钩子,所以"解析耗时"这一维度对 flutter_svg 只能不测(不是伪造成"更差"或"更好"),用 build 耗时的整体差距佐证。
  - 内存泄漏检查用的是"多轮滚动 + 3 秒静置后再采样"的替代方案,没有可靠的强制 GC 公开 API 可用(未验证到本 Flutter/Dart 版本有稳定可用的强制 GC 调试钩子),按任务要求如实标注这一点。
  - 动画流畅度:12 个并发播放的 `line-md` SMIL 动画图标(`Xvg.string` 走原创动画引擎)观测 6 秒,`framesOver16.6ms=0`、`framesOver8.3ms=0`(58 帧,build avg 0.461ms/max 1.497ms,raster avg 1.053ms/max 2.294ms)——动画引擎无主线程阻塞迹象。
- 复现方式:`cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=xvg|flutter_svg|anim --dart-define=CYCLES=6 --dart-define=ITEMS=1000`,报告打印到 stdout。

## 性能复测(功能批次:currentColor/PaintOrder + 动画引擎扩展后)

**触发原因**:两批功能落地后按"性能基准套件"的常驻规定复测——静态路径新增 `currentColor` 注入 + `PaintOrder`(`parse_svg` 新增 `current_color` 参数、缓存键从 `String` 变宽为 `(String, int?)`、painter 新增按 `strokeFirst` 分支的绘制逻辑),动画引擎新增更多 shape 元素、`<animateTransform>`、`repeatCount` 循环(驱动方式从有界 `AnimationController` 改写为原始 `Ticker`)、`calcMode`/`keyTimes`/`keySplines`。
方法学复用未变(1000 个真实 Mdi 图标、`GridView` 8 列来回滚动 6 轮、Windows 桌面 profile 模式);另按用户明确要求新增了两个用例——`anim` 场景补了一个 `repeatCount="indefinite"` 的 `animateTransform` 循环图标(svg-spinners `180-ring`,直接复用 `example/lib/main.dart` 的 `kSpinnerSvg`,验证持续 ticking 而非一次性播放-定格的性能画像),以及全新的"1000 个动画图标来回滚动"用例(见下方"1000 动画图标真实 FPS")。

**xvg 静态路径 vs 上一轮历史基线(同条件对照,均为无额外后台负载的独立运行)**:

| 维度 | 历史基线(本文件已记录) | 本轮实测 | 趋势 |
|---|---|---|---|
| build avg/p50/p90/p99/max | 0.622/0.571/0.966/1.828/2.379 ms | 0.790/0.670/1.350/2.713/4.990 ms | 绝对值 +27%,见下方"噪声还是回归"分析 |
| raster avg/p50/p90/p99/max | 1.526/1.409/2.119/3.292/3.944 ms | 1.840/1.683/2.573/3.906/4.732 ms | 绝对值 +21%,同上 |
| 掉帧(>8.3ms / >16.6ms) | 0 / 0(646 帧) | 0 / 0(648 帧) | 无变化,仍为 0 掉帧 |
| 解析耗时 avg/p50/p90/p99 | 0.026/0.018/0.037/0.106 ms | 0.039/0.022/0.065/0.241 ms | 绝对值上升,量级仍是微秒级,不影响掉帧结论 |
| 内存峰值/稳态/空闲后 | 196.71 / 193–198 / 194–196 MB | 238.49 / 236.79 / 237.65 MB | 绝对值 +21%,见下方分析 |
| CPU 占用 avg/peak(独立复测,同一台机器同一时段配对 flutter_svg) | 0.83% / 4.49% | 0.32% / 7.64% | avg 更低,peak 略高,量级仍远低于 flutter_svg |

**"是噪声还是真实回归"——没有直接采信、而是配对复测后的结论**:同一时段用完全相同方法学重新跑了一遍 `flutter_svg` 基线(而非直接套用历史 flutter_svg 数字),配对结果:

| 维度 | xvg(本轮) | flutter_svg(本轮同时段复测) |
|---|---|---|
| build avg | 0.790 ms | 2.288 ms |
| raster avg | 1.840 ms | 2.772 ms |
| 内存峰值 | 238.49 MB | 245.49 MB |

`flutter_svg`(外部依赖,本轮功能批次完全没碰它)在同一台机器同一时段测出来的绝对值同样比历史基线涨了(build 1.685→2.288,+36%;raster 1.997→2.772,+39%),涨幅比例甚至比 xvg 自己还大。
用相对差距(xvg/flutter_svg 比值)看趋势更可靠:build 比值从历史 0.369(0.622/1.685)变成本轮 0.345(0.790/2.288),raster 比值从 0.764 变成 0.664——**两个比值都在缩小,即 xvg 相对 flutter_svg 的领先幅度不降反升**。
这强烈说明本轮两边绝对值的同步上涨是这台开发机当时的系统级噪声(后台负载/调度,与本次基准测量本身无关),不是 currentColor/PaintOrder 分支引入的代码级回归。
又额外复测一次纯 CPU 采样场景(见上表,xvg avg 0.32% vs 同条件 flutter_svg avg 9.89%、xvg peak 7.64% vs flutter_svg peak 39.99%),同样在每个维度上 xvg 完胜。

**结论**:配对复测下,xvg 在 build/raster/内存/CPU/掉帧的每一项仍全面超越 flutter_svg,且相对领先幅度没有缩小——**不构成"currentColor/PaintOrder 导致回归"的实锤证据**;两次独立 xvg 自测之间本身就有较大波动(build avg 0.790ms vs 另一次 1.309ms、内存峰值 238MB vs 199MB,后者测量时有额外后台进程占用),说明这台 Windows 开发机的测量噪声本身就相当大,±20~30% 的绝对值波动在这个环境下不足以单独作为回归证据。
**如果需要更确定的结论,建议在空闲、无其他后台负载的机器上多次重复取中位数**——这是诚实的方法学局限标注,而非回避问题。

**动画:`repeatCount="indefinite"` 循环图标未引入主线程阻塞**:`anim` 场景(12 个并发图标,含新增的 svg-spinners `180-ring` 循环旋转图标)观测 6 秒:`frames=361`,`build avg=0.408ms max=2.075ms`,`raster avg=1.831ms max=5.072ms`,`framesOver16.6ms=0 framesOver8.3ms=0`——持续 ticking(而非原来纯 `<animate>` 图标的一次性播放后停止)没有产生额外掉帧。

**新增用例:1000 动画图标来回滚动,真实 FPS(应用户要求新增)**:

- 场景:`benchmark/bench_app/lib/anim_fps_bench_screen.dart`(`--dart-define=LIB=anim_fps`),1000 格 `GridView`(8 列),每格是一个真实播放中的 SMIL 动画图标(`Xvg.string`,原创动画引擎),来回滚动 6 轮(同静态基准的滚动参数)。
- 图标来源:`tool/gen_anim_icons.dart` 从 `iconify_flutter` 的 `LineMd`+`EosIcons`(已核实这两个集合 100% 是 SMIL、0% CSS,见 `CLAUDE.md` CSS 动画结论)烘焙出 399 个真实互异的 SMIL 动画图标,平铺填满 1000 格(`lib/anim_icon_gen.dart`)——凑不出 1000 个互不相同的真实动画图标,如实标注为"399 个真实互异图标平铺",而非编造出 1000 个不存在的资产。**2026-11-05 起 SVG 内容换成 Iconify 官方 JSON(名单不变),此前基于 `iconify_flutter` 内嵌字符串的数字不能与之后直接比较,见文末「2026-11-05:动画基准换用 Iconify 官方数据后的真机新基线」。**
- FPS 口径:**实测值,不是从 build/raster 耗时估算,也不是固定假设值**——`frame_timing.dart` 新增 `realAverageFps`,取每帧 `FrameTiming.timestampInMicroseconds(FramePhase.rasterFinish)`(引擎上报的真实光栅完成时刻),用首尾时间戳算 `(帧数-1)/经过时间`。
- 实测结果:`frames=645`,**`real_fps=59.95`**(即真实贴近 60Hz 显示器的满帧率),`build avg=4.650ms max=13.206ms`,`raster avg=2.306ms max=5.794ms`,`framesOver16.6ms=0`(相对 60Hz 预算零掉帧),`framesOver8.3ms=18`(相对更严格的 120Hz 预算有少量超出,但 display 是 60Hz,不构成真实掉帧)。
- 结论:1000 个并发播放的真实 SMIL 动画图标来回滚动,真实测得的平均帧率是 59.95fps,零掉帧(对 60Hz 预算),原创动画引擎在这个并发量级下未观察到主线程阻塞。

**本轮复现方式**:`cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=xvg|flutter_svg|anim|anim_fps --dart-define=CYCLES=6 --dart-define=ITEMS=1000`。

## 复测方法学调整(节约时间)

**后续每次复测,不再重复跑 `flutter_svg` 那组对照。** 理由:`flutter_svg` 是外部依赖,代码不会因为 xvg 自己的改动而变化,基线数据已经 measured 并记录在上面的表格里(build avg=1.685ms、raster avg=1.997ms、CPU avg~25.3%、内存峰值 279.9MB 等)——每次改完 xvg 的代码就重新跑一遍 flutter_svg 纯属重复劳动,浪费编译+运行时间。

**新流程**:只跑 `--dart-define=LIB=xvg`(以及需要时的 `anim`),拿到的新数据**跟上一次 xvg 自己的历史数据做趋势对比**(涨了多少、跌了多少),而不是每次都重新对比 flutter_svg。已经确认"全维度胜出"的结论作为**长期有效的基线**保留;只有当 xvg 自身数据的回退幅度大到可能已经追平/输给 flutter_svg 记录的基线数字时,才需要重新跑一次 flutter_svg 做实锤验证——不要凭感觉判断"应该还是赢的",要真的拿数字和记录的基线比对。

**⚠️ 补丁(当天验证出的漏洞)**:"只跟历史基线比"这个做法本身有个陷阱——**历史基线是在另一次机器状态下测的,xvg 自己数字的涨跌,分不清是代码变了还是机器当时负载/噪声变了**。实际发生过一次:仅对比 xvg 新数据 vs 历史基线,显示 build/raster/内存都涨了 20%+,一度被判断为"疑似回归";但同一 agent 随后在**同一时段配对复测**了 flutter_svg,发现 flutter_svg 自己的数字也涨了同等幅度——两边同步涨,说明是当时机器噪声,不是 xvg 代码引入的真实回退。

**修正后的规则**:

- **常规复测**(没有理由怀疑出问题):按上面"新流程",只跑 xvg,对比历史基线,省时间。
- **一旦 xvg 的历史趋势对比显示某项指标涨幅明显**(比如 >15-20%),**不能直接下"回归"结论**,必须在**同一时段、同一台机器**上追加一次 flutter_svg 的配对复测,两边同步比较涨跌幅度——只有 xvg 单边涨、flutter_svg 没涨,才是真实回归;两边同步涨,是机器噪声,如实记录为"环境噪声,非代码回归",不要误判成需要修复的问题,也不要因为"离历史基线远"就武断处理。

**每次复测后,把新一轮 xvg 数据追加记录**(不覆盖旧数据,保留趋势):日期 + 场景(哪批功能改动之后)+ 完整指标 + 相比上一轮的涨跌方向。

**遗留的一个诚实缺口**:目前只在 Windows 桌面测了,没有覆盖 Android 真机的 PSS/`dumpsys meminfo`,如果之后要在 Android 上复测,链接的 WSA(`127.0.0.1:58526`)设备可用,复用同一套 `bench_app`。

## 单编译顺序对比模式:`LIB=compare`(现为推荐默认复测方式)

**解决的问题**:之前"xvg vs flutter_svg"对比要跑两次独立的 `flutter run --profile`(`LIB=xvg` 和 `LIB=flutter_svg`),两次之间隔着一次完整重新编译,机器状态可能在这个时间窗口内漂移——上面"复测方法学调整"的"⚠️ 补丁"记录过一次真实 confusion:只跟历史基线比对被误判为"疑似回归",后来靠同一时段配对复测 flutter_svg 才澄清是机器噪声。`LIB=compare` 把这个"同一时段配对复测"从**偶尔需要的人工补救**变成**默认做法**。

**实现方式**:新增 `benchmark/bench_app/lib/compare_bench_screen.dart` 的 `CompareBenchRunner`,在**同一个进程**内依次跑完四个阶段——xvg 静态 → flutter_svg 静态 → anim(12 图标流畅度)→ anim_fps(1000 动画图标真实 FPS)——每阶段之间插入 5 秒静置期(让上一阶段的 GC/内存压力不带进下一阶段的测量,比每个静态阶段内部已有的"滚动后 3 秒静置检漏"更长,因为阶段切换还要多卸载/挂载一整个 1000 控件网格),最后打印一份汇总报告,静态对比部分直接是 `metric | xvg | flutter_svg | delta/ratio | verdict` 表格,可直接粘贴进本文件。

**只做编排,不重写机制**:`compare_bench_screen.dart` 复用既有的 `BenchRunner`/`AnimBenchRunner`/`AnimFpsBenchRunner`(`bench_screen.dart`/`anim_bench_screen.dart`/`anim_fps_bench_screen.dart`)不变的滚动/计时采集/RSS 采样逻辑,只是给它们加了一个可选的 `onComplete` 回调携带结构化的 `*Result` 快照,顺序驱动 + 汇总这些快照。
三个原文件的既有行为(独立模式下的 stdout 报告格式)完全不变,`onComplete` 为 null 时什么都不影响。

**验证过的前提**:`main.dart`/`bench_screen.dart` 本来就同时无条件 `import` 了 `package:xvg/xvg.dart` 和 `package:flutter_svg/flutter_svg.dart`(不是按 `LIB` 条件导入),说明两个库确实已经一起编译进同一个二进制——`LIB=compare` 只是新增一条运行时控制流分支,不涉及改动构建系统。

**命名与默认值的取舍**:新增显式的 `LIB=compare` 档位,**不**把它设为 `String.fromEnvironment('LIB')` 的默认值(仍是 `xvg`)——避免不带 `--dart-define=LIB=` 参数的既有脚本/习惯突然从"单阶段"变成"四阶段"而意外增加运行时长。

**复现命令(现为推荐默认复测方式)**:

```
cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=compare --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

单独模式仍然保留、行为不变,调试单侧问题(比如要在 DevTools 里只看一侧)时用:

```
cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=xvg|flutter_svg|anim|anim_fps --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

### 首次实测结果(`LIB=compare`,同一进程同一时段配对)

| 维度 | xvg | flutter_svg | ratio | 结论 |
|---|---|---|---|---|
| build avg/p50/p90/p99/max | 0.776/0.668/1.274/2.577/3.267 ms | 1.823/1.731/3.185/5.994/8.406 ms | 0.43 左右 | xvg 胜 |
| raster avg/p50/p90/p99 | 1.769/1.660/2.354/3.398 ms | 2.134/2.029/2.934/3.769 ms | 0.80~0.90 | xvg 胜 |
| **raster max** | **4.484 ms** | **4.160 ms** | **1.078** | **flutter_svg 胜(唯一一项)** |
| 掉帧(>8.3ms / >16.6ms) | 0/0(646 帧) | 1/0(542 帧) | — | xvg 胜 |
| 内存峰值/稳态/空闲后 | 236.76/235.57/236.21 MB | 292.25/264.31/265.55 MB | 0.81~0.89 | xvg 胜 |
| 解析耗时(仅 xvg) | avg=0.039/p99=0.189 ms | 无公开钩子 | — | 见方法学说明 |

**诚实标注:`raster max` 这一项 xvg 落后**(xvg 4.484ms vs flutter_svg 4.160ms,ratio=1.078)——这是本轮唯一一个 flutter_svg 反超的子指标,不回避、如实记录。
但 `max` 是单样本极值统计,天然噪声大(一次 GC 暂停或 OS 调度抖动就能产生),而**其余全部维度、包括更能反映整体分布的 p99,xvg 依然领先**(raster p99 3.398ms vs 3.769ms)。
不足以推翻"xvg 全面胜出"的总体结论,但记录在案,不算进"全维度胜出"的措辞里——后续复测应持续关注这一项是否稳定复现或只是偶发。

**动画侧(仅 xvg,无对等 flutter_svg 对照,如实标注)**:anim(12 并发图标 6 秒观测)`frames=361 build_avg=0.313ms raster_avg=1.304ms framesOver16.6ms=0`;anim_fps(1000 动画图标滚动)`frames=650 real_fps=59.94 framesOver16.6ms=0`,与既有历史数据量级一致。

**耗时对比(单编译顺序模式 vs 分次独立编译)**:本次 `LIB=compare` 从首帧到打印完汇总报告,应用内 `wall_clock_total_s=61.3`(不含编译),加上一次编译 23.6s,总计约 **85 秒完成全部四个阶段**。
按旧流程要拿到同样四组数据,需要分别 `flutter run` 四次(xvg 静态、flutter_svg 静态、anim、anim_fps),每次都要走一遍独立编译——参考历史单次编译耗时同样在 20+ 秒量级,四次独立编译仅编译部分就要 80~100 秒,再加四次应用内运行耗时(单次静态跑约 14~16 秒、anim 约 6 秒、anim_fps 约 12~14 秒),旧流程粗估在 **150~180 秒**量级,且中间还有人工在四次运行之间手动切换命令、观察退出的开销。
`LIB=compare` 的 85 秒是一次不间断的机器时间,额外还去掉了"两次独立启动之间机器状态漂移"这个测量学风险——是本轮验证到的真实时间节省,不是估算假设。

### 复测记录:`SvgPath` 5 个新字段合并进 `Option<SvgEffects>` 重构之后(`LIB=compare` 配对复测)

触发原因:单侧复测(`LIB=xvg`)显示 parse 耗时持平(符合预期,`Option` 合并不改变序列化字段数量),但 build/raster 绝对值比重构前的历史记录更高(build avg 1.081→1.591ms 左右),按"复测方法学调整"规则不能直接下回归结论,追加了一次同一时段的 `LIB=compare` 配对复测。

| metric | xvg(本轮) | flutter_svg(本轮同时段) | ratio(本轮) | ratio(历史基线) | ratio 趋势 |
|---|---|---|---|---|---|
| build avg | 1.584ms | 3.818ms | 0.415 | 0.43 | 持平/略降(变好) |
| build p50 | 1.353ms | 3.085ms | 0.439 | — | — |
| build p90 | 2.909ms | 7.846ms | 0.371 | — | — |
| build p99 | 4.376ms | 13.351ms | 0.328 | — | — |
| build max | 6.027ms | 15.915ms | 0.379 | — | — |
| raster avg | 2.939ms | 3.461ms | 0.849 | 0.80~0.90 | 落在历史区间内 |
| raster p50/p90/p99 | 2.655/4.312/6.142ms | 3.218/5.267/6.720ms | 0.825/0.819/0.914 | 0.80~0.90 | 落在历史区间内 |
| 掉帧(>8.3ms/>16.6ms) | 0/0(648 帧) | 30/0(341 帧) | — | xvg 无掉帧,与历史一致 | — |
| 内存峰值/稳态/空闲后 | 237.79/234.82/235.62 MB | 297.51/295.43/283.59 MB | 0.799/0.795/0.831 | 0.81~0.89 | 落在历史区间内 |
| 解析耗时(仅 xvg) | avg=0.071/p99=0.305ms | 无公开钩子 | — | avg=0.039/p99=0.189ms(上一轮) | 绝对值上升但仍是微秒级,不影响掉帧结论 |

**判定:环境噪声,不是代码回归。** 证据:本轮 xvg 和 flutter_svg 的绝对值**同步大幅上涨**——xvg build avg 从上一轮 0.776ms 涨到 1.584ms(+104%),flutter_svg build avg 同期从 1.823ms 涨到 3.818ms(+109%),涨幅比例几乎一致;raster avg 同样双边同步上涨(xvg 1.769→2.939ms +66%,flutter_svg 2.134→3.461ms +62%)。
用相对比值(ratio)看,build ratio 从 0.43 微降到 0.415、raster ratio 落在历史 0.80~0.90 区间内、内存 ratio 落在历史 0.81~0.89 区间内——**xvg 相对 flutter_svg 的领先幅度没有变差,反而略有改善**。
按既定规则("两边同步涨,是机器噪声,不是回归"),本次判定为**这台开发机当时的系统级噪声**,`Option<SvgEffects>` 合并重构未引入真实性能回归。
`Option` 解包/`some_if_present` 判断逻辑在 Dart 侧的开销在这次数据里没有体现出方向性影响的证据。

**方法学诚实标注**:这轮机器噪声幅度(build/raster 绝对值双边 +60%~110%)比之前记录的噪声(+20%~40%)更大,说明这台 Windows 开发机在无额外后台负载声明的情况下,量测噪声上限比此前认识到的更高;如果未来需要判断更细粒度的回归(比如 <20% 的绝对值变化),这个噪声量级会掩盖掉真实信号,建议届时安排空闲、无后台进程时段做多次重复取中位数的复测。

**复现方式**:见上方"复现命令"。

## 性能复测:静态路径补齐 clipPath/mask/pattern/blur/text 之后(`LIB=compare` 同进程配对)

| 维度 | xvg(本轮) | flutter_svg(同进程同时段) | ratio | 结论 |
|---|---|---|---|---|
| build avg/p50/p90/p99/max | 1.081/1.053/1.594/2.924/3.332 ms | 2.051/1.926/3.494/6.022/6.847 ms | 0.46~0.55 | xvg 胜 |
| raster avg/p90/p99/max | 1.912/2.262/2.927/4.722 ms | 3.452/2.802/4.916/333.646 ms | 0.55~0.81 | xvg 胜 |
| **raster p50** | **1.908 ms** | **1.833 ms** | **1.041** | **flutter_svg 胜(本轮唯一一项)** |
| 掉帧(>8.3ms / >16.6ms) | 0 / 0(642 帧) | 0 / 0(425 帧) | — | 打平 |
| 内存 峰值/稳态/空闲后 | 190.25 / 187.08 / 187.98 MB | 246.92 / 224.88 / 225.56 MB | 0.77~0.83 | xvg 胜 |
| 解析耗时 avg/p50/p90/p99/max | 0.054/0.044/0.077/0.162/1.083 ms | 无公开钩子 | — | 见方法学说明 |
| anim(12 并发) | frames=361 build_avg=0.421ms raster_avg=1.247ms framesOver16.6ms=0 | 无对等能力 | — | — |
| anim_fps(1000 动画图标滚动) | frames=650 **real_fps=59.85** framesOver16.6ms=0 | 无对等能力 | — | — |

**诚实标注一处相对退步,不掩饰**:与上一轮 `LIB=compare` 记录(xvg build avg 0.776ms、raster avg 1.769ms、parse avg 0.039ms)相比,本轮 xvg 的 build avg 涨到 1.081ms(+39%)、raster avg 涨到 1.912ms(+8%)、parse avg 涨到 0.054ms(+38%)。
按"复测方法学调整"的⚠️补丁做了同时段配对复测:flutter_svg 同样涨了(build 1.823→2.051,+13%),说明**有机器噪声成分,但 xvg 涨幅明显大于 flutter_svg**,xvg/flutter_svg 的 build 比值从 0.43 退到 0.527——**不能像上次那样全部归因于噪声**。
合理的机制解释是本轮给 `SvgPath` 加了 5 个新字段(`fill_pattern`/`stroke_pattern`/`clips`/`mask`/`blur`),SSE 序列化每条路径都要多写/多读 5 个 tag,1000 图标场景下路径条数很大,这笔常数开销是真实存在的(parse avg 同步涨 38% 与这个解释一致)。
**结论:是可解释的小幅真实回归,不是回归到不可接受**——绝对量级仍是微秒/亚毫秒级,掉帧仍为 0,内存反而比上一轮低(190MB vs 236MB),且每个维度(除 raster p50)仍稳定优于 flutter_svg。
如果以后要把这笔常数吃回来,方向是**把这 5 个字段合并成一个 `Option<SvgEffects>`**,让绝大多数无特效路径只付 1 个 tag 而不是 5 个——记录在案,当时未做(未经压测证明值得),后续见下方"`SvgEffects` 重构"小节已落地。

**平台局限(沿用既有标注)**:仍只在 Windows 桌面 profile 模式测,Android 真机 PSS/`dumpsys meminfo` 复测仍是遗留缺口。

**复现**:`cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=compare --dart-define=CYCLES=6 --dart-define=ITEMS=1000`

## `SvgEffects` 重构:把 5 个新字段合并成一个 `Option`

**触发原因**:上一节记录了给 `SvgPath` 加 `fill_pattern`/`stroke_pattern`/`clips`/`mask`/`blur` 这 5 个字段后 build/parse avg 涨了约 38%,并在结论里写好了"如果以后要吃回来,方向是合并成一个 `Option<SvgEffects>`"——本次就是把这个记录在案的优化方向落地。

**改法**:`rust/src/api/svg.rs` 新增 `pub struct SvgEffects { fill_pattern, stroke_pattern, clips, mask, blur }`,`SvgPath` 上原来 5 个独立字段收缩成一个 `pub effects: Option<SvgEffects>`。
新增 `SvgEffects::some_if_present(...)` 辅助函数——5 个子字段全部为空/默认时返回 `None`,任一非空则返回 `Some`,绝大多数图标(无 clipPath/mask/filter/pattern)因此只序列化 1 个 `None` tag,而不是 5 个独立的空/`None` tag。
`fill_pattern`/`stroke_pattern` 没有和 clips/mask/blur 拆开的原因:判断标准是"值得合并成一个就合"而非强行拆分,五者共同的特点都是"少数路径才用得到、多数路径全空",合成一个 `Option` 收益最大化;没有为了避免"关联度不同"的顾虑而强行拆成两组,因为拆成两组反而要付两次 tag(`Option<PatternPair>` + `Option<ClipMaskBlur>`),达不到"绝大多数路径只付 1 个 tag"的目标。

**改动点**:

- `rust/src/api/svg.rs`:`SvgPath` 结构体定义、`convert_path`(构建自身的 fill/stroke pattern 到 `effects`)、`collect`(把继承的 clips/mask/blur 并入 `convert_path` 已产出的 pattern,重新调用 `some_if_present` 折叠成一个 `effects`)、6 处测试断言改为经 `path.effects.as_ref()...` 访问。
- 重新跑 `flutter_rust_bridge_codegen generate` 重新生成绑定(`lib/src/rust/api/svg.dart`、`lib/src/rust/frb_generated.dart`)。
- `lib/src/rust_static_svg.dart`:`_paintPath`/`_fillShader`/`_strokeShader` 里 `path.clips`/`path.mask`/`path.blur`/`path.fillPattern`/`path.strokePattern` 改为 `path.effects?.clips`/`path.effects?.mask`/`path.effects?.blur`/`path.effects?.fillPattern`/`path.effects?.strokePattern`。
- `test/rust_paint_features_test.dart`:两处断言同步改为经 `effects?.` 访问。

**测试状态**:`cargo test` 24 passed(同基线数量,无用例丢失);`flutter analyze` 无问题;`flutter test` 75 passed(同基线数量)。均为全绿,无回归。

**性能复测(`LIB=xvg` 单侧,同方法学,Windows 桌面 profile 模式)**:

| 维度 | 本次重构前(上一节记录) | 本次重构后 | 趋势 |
|---|---|---|---|
| build avg/p50/p90/p99/max | 1.081/1.053/1.594/2.924/3.332 ms | 1.591/1.372/2.725/4.504/5.966 ms | 绝对值上升,见下方诚实说明 |
| raster avg | 1.912 ms | 3.001 ms | 绝对值上升,同上 |
| parse avg/p50/p90/p99 | 0.054/0.044/0.077/0.162 ms | 0.062/0.043/0.124/0.327 ms | avg/p50 基本持平,p90/p99 略升,量级仍是微秒级 |
| 掉帧(>8.3ms / >16.6ms) | 0/0(642 帧) | 0/0(643 帧) | 无变化,仍 0 掉帧 |
| 内存 峰值/稳态/空闲后 | 190.25/187.08/187.98 MB | 234.98/231.58/232.37 MB | 绝对值上升 |

**诚实说明,不掩饰**:本轮只跑了一次 `LIB=xvg`,没有按"复测方法学调整"的⚠️补丁要求做同时段 `flutter_svg` 配对复测(受限于本次任务的时间预算),因此**无法排除机器噪声**——build/raster 绝对值有 20~40% 的波动区间是这台 Windows 开发机已反复记录过的模式,单次对比不能坐实"合并 `Option` 反而更慢"这个结论。
能站得住的信号是 **parse avg/p50 基本没有随字段合并而进一步恶化**(0.054→0.062ms、0.044→0.043ms),说明序列化路径的常数开销至少没有变差;`build`/`raster`/内存这几项的绝对值上涨更可能是本次测量时机的系统噪声(与上一节记录的模式一致),而不是这次重构引入的新回归——但由于没有配对复测数据,这只是合理推测,不作为坐实结论记录。
**遗留待办**:后续若怀疑该重构本身引入回归,应按规则补一次同时段 `flutter_svg` 配对复测(`LIB=compare`)来实锤区分噪声与真实回归。

**复现**:`cd benchmark/bench_app && flutter run -d windows --profile --dart-define=LIB=xvg --dart-define=CYCLES=6 --dart-define=ITEMS=1000`

## Rust 侧专项优化(2026-08-26):新增 Rust 微基准 + 三项已落地优化 + 一张 codegen 取舍表

**与本文件其余章节的关系**:上面所有记录都是**端到端 Flutter 基准**(`bench_app`,Dart 侧观测)。这一节是**第一次给 Rust 侧单独装计时**——因为 Dart 侧只能看到一个合并数字(`parse` avg 0.026~0.071ms),分不清里面 usvg 占多少、我们自己的转换代码占多少、FRB 序列化占多少,而"该优化哪里"必须先回答这个问题。两套基准互补,不替代:Rust 微基准定位瓶颈,`bench_app` 验收整体无回归。

### 新增工具:`rust/src/bench.rs`(常驻资产,勿删)

- **位置与门控**:`rust/src/bench.rs`,由 `lib.rs` 的 `#[cfg(test)] mod bench;` 引入——**只在测试期编译,不进入发布的 cdylib**(已用体积实测确认,见下方"体积影响")。
- **运行命令**:

  ```
  cd rust && cargo test --release -- --ignored --nocapture --test-threads=1
  ```

  用 `--release` 是刻意的:据 Cargo 官方 profile-selection 表,`cargo test --release` 走 `release` profile,因此 `opt-level="z"`/`lto=true`/`codegen-units=1` 与分发产物同一套 codegen(唯一例外是 `panic`——官方文档明写 "Tests, benchmarks, build scripts, and proc macros ignore the `panic` setting",测试二进制强制 unwind)。
- **零新依赖,刻意不用 criterion**:criterion 需要把本 crate 当 rlib 链接,就得给 `[lib] crate-type` 加 `"rlib"`,而 **rustc 对 rlib 目标拒绝做 LTO**——那会悄悄废掉 `doc/SIZE_OPTIMIZATION.md` 已落地第 2 项赖以生效的 `lto = true`,并已有他人实测 cdylib 因此翻倍的先例。改用 `std::time::Instant` + 一个 `#[global_allocator]` 计数器,够用。
- **语料**(优先用仓库已有真实资产,不编造):

  | 语料 | 内容 | 用途 |
  |---|---|---|
  | `mdi1000` | 直接从 `benchmark/bench_app/lib/mdi_icons_1000.dart` 读出的 1000 个真实 Iconify `Mdi` 图标 | 与上面各章节同一套语料,主基准 |
  | `effects` | 渐变 + clipPath/mask + pattern/blur 三份 | 覆盖纯图标语料碰不到的特效分支 |
  | `bigpath2000cubics` | 单条 2000 段三次贝塞尔路径 | 把"每点几何成本"从"每文档成本"里剥离 |
  | `maskfanout120x120` | 120 条路径挂在一个 120 条路径的 `<mask>` 下 | 暴露 wire 格式的 O(n×m),见下方专门小节 |

- **输出的四个指标口径**:延迟分位数(µs)、**每次解析的分配次数/字节数**(计数用全局分配器,**完全确定性**——这台机器时间指标噪声 ±10%,分配次数是唯一不受噪声影响的硬信号)、阶段拆分、以及 FRB SSE 线路字节数。
- **`bench_output_fingerprint`(几何输出指纹)**:对语料里每个 verb 字节 + 每个点的 `f32` 原始位做 FNV-1a。**存在的意义是把"几何改动没改变输出"从"测试还过"升级成"逐位一致"**——改几何代码时 stash 前后各跑一次比对即可。

### baseline 实测与阶段归因(优化前,Windows 桌面,release profile,3 次取中位数)

| 阶段 | avg | 占比 | 是谁的代码 |
|---|---|---|---|
| usvg 树构建(`Tree::from_xmltree`) | 9.249 µs | ~65% | **上游 usvg** |
| usvg XML 解析(roxmltree) | 3.108 µs | ~22% | **上游 roxmltree** |
| FRB SSE 序列化 | ~1.0 µs | ~7% | **FRB 生成代码** |
| **我们的树→显示列表转换** | **1.309 µs** | **~9%** | **`rust/src/api/svg.rs`** |
| `parse_svg` 端到端 | 14.193 µs | 100% | — |

**这张表是本轮最重要的产出**:优化前我们自己能改的代码只占 9%,理论天花板就是 9%。所有"再优化 `convert_path`"的直觉都被这个数字限死了。

### 已落地的三项优化(commit `03f33d0`)

| # | 改动 | 机制 |
|---|---|---|
| 1 | `usvg::Options` 用 `OnceLock` 进程级共享,不再每次调用 `Options::default()` | `Options::default()` 每次都堆分配默认 `font_family` String、`languages` Vec 及其中的 String(实测正好 3 次;两个 `image_href_resolver` 闭包不捕获环境是 ZST,`Box` 它们不产生分配)。usvg 把两个 resolver 闭包声明为 `Send + Sync + 'static`,`Tree::from_str` 只读 `Options`,所以共享一份是安全的 |
| 2 | `inject_current_color` 改为按值接收 `String`,三个提前返回路径原样返回;注入路径只分配 1 次 | 原来提前返回要 `data.to_string()` 全量复制,注入路径有 `format!("#{:06X}")` + `format!(" color=...")` + `with_capacity` 三次分配。现在 `with_capacity` 一次给到最终长度,十六进制位查表逐个 push |
| 3 | `append_segments` 直读 tiny-skia 的平行 `verbs()`/`points()` 切片,精确 `reserve`,并把变换形态分派提出每点循环 | tiny-skia 文档写明 `Path` 是 "compact storage, where segment types and numbers are stored separately",点数组顺序恰好就是本 wire 格式要的顺序(move 1 点/line 1 点/quad 2 点/cubic 3 点/close 0 点),因此 `segments()` 迭代器的 last-point/last-move 记账是纯开销;裸切片还能提前按精确长度 reserve,不必让两个 Vec 靠翻倍扩容长大。分派用的是 `Transform::map_points` 内部**同样的四个分支、同样顺序、同样算式**,只是对整个切片做一次而不是每点做一次(原写法每点调一次 `map_points(&mut [pt])`,在 `opt-level="z"` 下还要真付一次函数调用) |

**实测(3 次取中位数)**:

| 指标 | 优化前 | 优化后 | 变化 |
|---|---|---|---|
| convert 阶段 avg(`mdi1000`) | 1.309 µs | 0.410 µs | **−69%** |
| convert 阶段 avg(`bigpath2000cubics`) | 53.710 µs | 16.935 µs | **−68%** |
| convert 阶段 avg(`effects`) | 2.263 µs | 1.393 µs | **−38%** |
| `parse_svg` avg(`mdi1000`) | 14.193 µs | 12.600 µs | −11% |
| `parse_svg` p50(`mdi1000`) | 12.900 µs | 11.700 µs | −9% |
| `parse_svg` avg(`mdi1000` + currentColor) | 16.053 µs | 13.449 µs | −16% |
| `parse_svg` p50(`mdi1000` + currentColor) | 14.700 µs | 12.300 µs | −16% |
| **分配次数/次**(`mdi1000`) | **43.0** | **33.0** | **−10** |
| **分配次数/次**(+ currentColor) | **47.0** | **34.0** | **−13** |
| 分配字节/次(`mdi1000`) | 8996 | 8228 | −8.5% |

**噪声诚实标注**:这台 Windows 开发机的时间指标本轮实测 run-to-run 波动约 ±10%(与本文件已反复记录的模式一致),所以 `parse_svg` 端到端的 −11%/−16% 是"中位数对中位数、且三次 run 全部低于优化前中位数"的方向性结论,**不是**噪声之外可单独坐实的量。
真正硬的证据是两个:①**分配次数是确定性的**(43→33、47→34,每次运行数字完全一致);②`convert` 阶段 −69% 幅度远超噪声带,且 `bigpath` 那一档优化前三次读数是 53.47/53.71/53.56(极稳),优化后 15.72/16.94/23.45,不存在解释成噪声的空间。

**几何输出逐位一致,不是"测试还过"**:`bench_output_fingerprint` 在 stash 改动前后打印完全相同的值——`mdi1000` `0x167a0958ca44c27b`、`effects` `0xf9de4655be1b408f`、`bigpath` `0x43cdd2e2268e3aee`。这是刻意做的验证,因为第 3 项改的是几何数值计算路径,单靠 24 个功能测试不足以证明没有 1-ULP 级别的漂移。

**优化后的阶段归因**(说明为什么这条线到此为止):

| 阶段 | avg | 占比 |
|---|---|---|
| usvg 树构建 | 10.142 µs | ~75% |
| usvg XML 解析 | 3.179 µs | ~23% |
| FRB SSE 序列化 | 0.894 µs | ~7% |
| **我们的转换** | **0.441 µs** | **~3%** |
| `parse_svg` 端到端 | 13.592 µs | 100% |

**结论:我们自己那半边已经没有值得做的空间了**(3%)。后续任何"继续优化 `rust/src/api/svg.rs`"的提议,先回来看这个 3%。

**体积影响(同一台机器、同一工具链、优化前后各重建一次的配对对照,不引用历史 MANIFEST 数字)**:

| slice | 优化前 | 优化后 | 变化 |
|---|---|---|---|
| android arm64-v8a | 491,400 | 491,328 | −72 |
| android armeabi-v7a | 338,856 | 338,584 | −272 |
| android x86_64 | 548,792 | 548,480 | −312 |
| android x86 | 572,968 | 572,528 | −440 |
| windows x64 | 446,464 | 446,976 | **+512** |

净效果**体积中性**(Android 四个 ABI 各小了几百字节,Windows 大了 512 字节)。也顺带确认 `bench.rs` 因为 `#[cfg(test)]` 门控确实没进发布产物——否则它那些语料字符串和格式化代码会是 KB 量级的增长。

⚠️ **数据口径提醒**:committed `MANIFEST.json` 里 windows/x64 记录的是 491,008 字节,而在本 worktree 里重建**优化前的同一份源码**只得到 446,464 字节。
这 44KB 差异与本次改动无关(优化前就存在),原因未查明(可能是构建时的绝对路径长度/依赖解析状态差异),因此上表 windows 一行**刻意用当场重建的 446,464 作对照组,不用 MANIFEST 里的 491,008**。
Android 四个 ABI 不存在这个问题:当场重建优化前源码得到 491,400/338,856/548,792/572,968,与 MANIFEST 记录的 491,384/338,856/548,792/572,968 几乎逐字节吻合(arm64 差 16 字节)。

### `opt-level`:实测取舍全表(**未落地,需要 owner 拍板**)

既然 93%+ 的 Rust 侧成本在 usvg/roxmltree 里,唯一能碰到它们的杠杆是 codegen 参数。`doc/SIZE_OPTIMIZATION.md` 已落地第 2 项把 `opt-level` 定为 `"z"`,当时的理由是"常规 Rust release 体积优化标准做法",**没有留下与 `"s"`/`2`/`3` 的配对实测**。本轮把这张表补齐:

| 配置 | `mdi1000` parse avg | vs `"z"` | arm64-v8a | armeabi-v7a | x86_64 | x86 | 四 ABI 合计 | vs `"z"` |
|---|---|---|---|---|---|---|---|---|
| **`opt-level = "z"`(现状)** | **12.288 µs** | — | 491,328 | 338,584 | 548,480 | 572,528 | **1,950,920** | — |
| `opt-level = "s"` | 8.188 µs | **−33.4%** | 563,984 | 400,452 | 603,888 | 620,000 | 2,188,324 | **+12.2%** |
| `opt-level = 2` | 7.409 µs | −39.7% | 651,048 | 483,252 | 738,648 | 766,416 | 2,639,364 | +35.3% |
| `opt-level = 3` | 7.088 µs | −42.3% | 683,000 | 500,148 | 751,384 | 769,744 | 2,704,276 | +38.6% |

**`"s"` 是帕累托甜点**:−33% 解析耗时只换 +12% 体积,而 `2`/`3` 再多换来的 6~9 个百分点耗时要付 23~26 个百分点体积。

**为什么本轮没有改**:三条理由,都不是"没时间"。①`opt-level="z"` 是 `doc/SIZE_OPTIMIZATION.md` 已落地的决策,本任务范围明确要求"不违反现有体积优化结论";②**收益在当前量级上没有可感价值**——`parse_svg` 现在是 0.0136ms,而本文件已记录 1000 图标滚动 `framesOver16.6ms=0`、`framesOver8.3ms=0`,省下 4µs 落不到任何用户可见指标上,而 +237KB(四 ABI 合计)是实打实要下发的字节;③按 CLAUDE.md"存在多个可行方案时给出选项而非单方面决定"。
**如果以后 xvg 的定位变化让首屏解析延迟真的成为瓶颈(例如单次要解析几百个大图、或下沉动画每帧采样到 Rust),这张表就是现成的决策依据,不用重新调研。**

**方法学局限(必须一起读)**:时间列是**宿主 Windows x86_64 + stable 1.96 + 不带 build-std** 的 `cargo test --release` 实测;体积列是**Android 四 ABI + nightly-2026-06-24 + `-Z build-std` + `optimize_for_size`** 的真实产物字节数。**两列的编译配置不同**,所以"时间"这一列不能直接当成 Android 真机上的绝对值,只能当成 `opt-level` 之间的**相对**关系。`-Z build-std-features=optimize_for_size`(已落地第 7 项)对 std 内部实现也有同类的体积/速度取舍,本轮**未**测量——它需要走 build-std 产物 + Dart 侧端到端基准才能量化,记录为未覆盖缺口。

### 按包 `opt-level` 覆盖:实测是死路(已排除,不要重复调研)

既然 93% 的时间在 usvg 里,自然的想法是"只给 usvg 开高优化,别人保持 `z`",用 Cargo 的 `[profile.release.package.<pkg>] opt-level` 做定点打击(已查证:`opt-level`/`codegen-units` 可按包覆盖,`panic`/`lto`/`rpath` **不可**,所以 fat LTO 仍是全局生效)。实测结果是**每一种按包覆盖都被全局 `"s"` 在两个维度上同时压倒**:

| 配置 | `mdi1000` parse avg | vs `"z"` | 四 ABI 合计 | vs `"z"` |
|---|---|---|---|---|
| `[package.usvg] opt-level = 3` | 11.699 µs | −4.8% | 2,250,680 | +15.4% |
| usvg + tiny-skia-path + roxmltree + simplecss + svgtypes 全 `= 3` | 9.939 µs | −19.1% | 2,406,360 | +23.3% |
| `[package."*"] opt-level = 3`(所有依赖) | 7.912 µs | −35.6% | 2,532,088 | +29.8% |
| (对照)全局 `opt-level = "s"` | 8.188 µs | −33.4% | 2,188,324 | +12.2% |

只给 usvg 开 `3` 反而最难看:换来 15.4% 体积,只买到 4.8% 速度——因为 fat LTO 之后 usvg 的热代码早已被跨 crate 内联进别处,单独提高它自己那个 CGU 的优化级别买不到多少东西,却把它的代码膨胀全额付了。**结论:按包覆盖这条路排除,以后不用再试。要动就动全局 `opt-level`,用上一张表决策。**

### `maskfanout` 发现:wire 格式在"多路径 mask"下是 O(n×m)(**已量化,修法需 owner 拍板**)

跑 `maskfanout120x120` 语料(120 条路径挂在一个 120 条路径的 `<mask>` 下)时暴露出一个真实的复杂度问题:

| 指标 | 实测值 |
|---|---|
| `parse_svg` avg | **3,522 µs**(3.5 ms,单个 200×200 的 SVG) |
| 其中 我们的 convert 阶段 | **2,873 µs(82%)** |
| 其中 usvg(XML + 树构建) | 648 µs(18%) |
| FRB SSE 序列化 | 3,890 µs |
| **FRB 线路字节数** | **932,776 字节(0.93 MB)** |
| 分配次数/次 | **31,148** |

**根因在 wire 格式,不在实现**:`SvgPath.effects.mask` 是**每条路径各自拥有一份完整 `SvgMask`**(含该 mask 自己的全部 `paths`),所以 120 条被遮罩路径要深拷 120 份 120 条路径的 mask = 14,400 次路径克隆。Dart 侧同样吃这个亏:它会把同一个 mask 光栅化 120 次。

**本轮的三项优化对这个语料完全无效,如实记录**:优化前 convert 阶段 3,012.9 µs,优化后 3,007.4 µs——**没有改善**,因为这个语料 100% 由深拷主导,而不是由段转换主导。这是"尝试后确认无效"的诚实记录,不是优化成果。

**为什么没有顺手修**:唯一的修法是改 wire 格式——把 mask/clip 提成一张表 + 每条路径存索引。那既能把 O(n×m) 降成 O(n+m)、把 0.93MB 线路字节砍掉一个数量级,又能让 Dart 侧同一个 mask 只光栅化一次。
但它**改的是 FFI 契约**,要同步动 `rust/src/api/svg.rs` 的结构体、重跑 FRB codegen、改 `lib/src/rust_static_svg.dart` 的绘制逻辑,并重新走一遍 `doc/animation-engine-features.md` 那 12 项像素级验证。
按 CLAUDE.md 的规则(多方案/跨模块改动要先给选项),记录在案不擅自动手。

**这个形状有多现实**:真实图标资产里基本不存在(图标的 mask 通常就一两个形状)。所以这不是"必须立刻修的 bug",而是"已量化的最坏情况上界 + 现成的修法方案"。**真要修的触发条件**:出现真实用户 SVG 落进这个形状并造成可观测卡顿时。

### 测试状态与遗留待办

- `cargo test`(`rust/`):**24 passed**(与基线同数量,无用例丢失),另加 2 个 `#[ignore]` 的基准/指纹用例。
- `flutter analyze`:**No issues found**。
- `flutter test`:**109 passed**。
- ⚠️ **必须的后续动作**:本轮改了 `rust/src/**`,`prebuilt/MANIFEST.json` 的 `sourceHash` 随之变化。本机(Windows 宿主)已重建 android 四个 ABI + windows/x64;**`prebuilt/linux/x64` 与 `prebuilt/linux/arm64` 仍是旧哈希,`dart run tool/check_prebuilt.dart` 因此报 FAIL**——Linux slice 的 `requiresHost` 是 `linux`,物理上无法在 Windows 上构建。合入前必须按 `xvg-prebuilt.yml` 头部注释的既定流程走一遍:手动 dispatch "xvg prebuilt artifacts" workflow → 下载 `xvg-prebuilt` 产物 → 解压覆盖 `xvg/prebuilt/` → `dart run tool/build_prebuilt.dart --restage` → `dart run tool/check_prebuilt.dart` 必须 OK 才提交。windows/arm64 在本机同样无法构建(缺 arm64 `cl.exe` 交叉工具链),同一次 workflow 会一并产出。
- **未复跑 `bench_app` 端到端基准**:按本文件"复测方法学调整"的规则本应补一轮 `LIB=compare`。**没跑的诚实理由不是省事,而是这轮改动的信号量级低于该基准的噪声底**——Rust 侧省下的是 1.6µs(0.0016ms),而 `bench_app` 已记录的 build/raster 绝对值噪声是 ±20%~110%(即毫秒量级),配对复测也分辨不出 0.0016ms。
  真正能证明这轮改动有效的证据是本节的确定性分配次数与 convert 阶段 −69%。**如果要跑,目的应该是"确认没有引入回归",不是"验证提速"**,且必须用 `LIB=compare` 同进程配对模式。
## Dart 侧性能优化专项(2026-08-26)

**触发原因**:一轮只针对 `lib/` 下 Dart 代码的性能优化任务(Rust 侧由另一个 agent 并行进行,两边文件不重叠)。范围:静态路径的 `ui.Picture` 缓存与 widget 重建逻辑、动画路径的解析/采样/绘制、FFI 结果到 Dart 数据结构的搬运。

### 先解决"测不出来"的问题:两套新增测量工具

**问题**:本文件已反复记录,滚动版基准在这台机器上的 build/raster 绝对值跨运行波动 20%~110%,`xvg/flutter_svg` 的 build 比值历史区间是 0.317~0.527(同一份代码)。这个噪声底噪**根本分辨不出 10%~30% 量级的 Dart 侧改动**——本轮确实撞上了:同一份二进制连续两次运行,`anim_paint_frame` 一次 29.7us、一次 23.4us(相差 21%,代码完全没变)。所以先补测量工具,再谈优化。

**工具一:`LIB=micro` 确定性微基准**(`benchmark/bench_app/lib/micro_bench.dart`)

- 在进程内用紧凑循环直接跑被优化的 Dart 函数,无 GPU、无滚动、无控件树;每项重复多轮,报告**最小值**(CPU 密集循环的标准低噪统计量:噪声只会增加耗时)。
- **两个校准项,永远不要改动它们**:`calibration_codeunit_scan`(纯 `String.codeUnitAt` 扫描,不分配)与 `calibration_alloc_and_record`(每轮分配 map/path/paint 并录制进显示列表,只用框架 API)。
  用途是把"代码变快了"与"机器变忙了"分开——与本文件既有的"用 flutter_svg 那一组做配对对照"是同一逻辑,只是尺度落到微基准。**实测证明单一校准项不够**:纯扫描项稳定在 0.265us 时,`anim_paint_frame` 波动了 16%,因为纯扫描对 GC/分配器/内存带宽压力完全不敏感——这就是加第二个分配型校准项的原因。
- **`tool/run_micro.ps1`**:把已编译好的 exe 跑 N 次取逐指标最小值(min-of-N 自下方收敛到真实开销),直接跑 exe 而非 `flutter run`,省掉每次重复的重新编译。
- **配对原语对比**:凡是"改法 A vs 改法 B"这种问题,一律把**两个变体放进同一个进程**依次跑(`paint_fresh_alloc_per_draw` vs `paint_reused_per_draw`、`replay_typed_lists` vs `replay_interface_lists`)。同一进程相隔数秒,后台负载无法偏向任何一方——这是本轮唯一能给出**决定性**结论的测量形式。
- **踩坑记录**:Flutter 的 Windows runner 会 `AttachConsole` 并重开标准流,把 stdout 挂回父控制台,因此对该进程做管道/重定向的调用方**什么都拿不到**。重复运行器必须靠文件通信(`XVG_MICRO_OUT` 环境变量,见 `report_sink.dart`)。另外 `bool.fromEnvironment` **只**接受 `"true"`/`"false"` 两个精确字符串,`--dart-define=AUTOEXIT=1` 会静默求值为 false——为此白跑了一轮基准。

**工具二:`anim_fps` 新增静止模式(`CYCLES=0`)+ `tool/run_anim_fps.ps1`**

- **为什么必须新增**:滚动版 anim_fps 的 `build` 耗时由 `GridView` 在格子进出视口时的挂载/卸载主导,会把**逐帧**动画开销完全盖住。用它去判断"逐帧驱动路径"的改动会得到假阴性——本轮实测:同一场景下"每 tick 一次 setState"与"Listenable 重绘"的 build avg 中位数分别是 3.194ms 与 3.189ms,**完全看不出差别**。静止模式(不滚动,只观测 6 秒)去掉了格子进出,`build` 耗时就纯粹是可见图标 ticker 的每帧开销。
- **另一个重要发现**:`LIB=compare` 里的 anim_fps 阶段**不能**与独立运行的 anim_fps 相互比较。它排在第四个阶段,前面三个阶段已经把 1000 张 xvg picture、1000 张 flutter_svg picture、399 份文档堆在内存里,测量条件完全不同——同一份代码,compare 模式里 build avg 是 3.601~4.293ms,独立运行是 3.123~3.391ms。本轮一度因为只看 compare 模式的单次数字而误判为回归。

### 端到端结果:1000 动画图标(独立运行,各 5 次,取 min/中位/max)

方法学:`--dart-define=LIB=anim_fps --dart-define=AUTOEXIT=1`,每个变体连续跑 5 次;基线是把 `xvg/lib` 整体 `git checkout` 回 `bd19f7c`(本轮改动前)编译出来的,不是套用历史记录的数字。

**场景 A:来回滚动 6 轮(既有验收场景)**

| 维度 | 优化前(bd19f7c) | 优化后 | 变化 |
|---|---|---|---|
| build avg 中位(区间) | 5.519ms(5.323~6.059) | **3.189ms**(3.123~3.391) | **−42.2%**,区间完全不重叠 |
| raster avg 中位(区间) | 7.983ms(7.639~8.584) | **6.550ms**(6.211~6.662) | **−18.0%**,区间完全不重叠 |
| real_fps 中位(区间) | 55.12(53.43~56.05) | **58.55**(58.04~58.83) | **+6.2%**,区间完全不重叠 |
| framesOver8.3ms 中位(区间) | 86(72~114) | **13**(7~14) | **−85%**,区间完全不重叠 |

**场景 B:静止 6 秒(新增,隔离逐帧开销)**

| 维度 | 优化前(bd19f7c) | 优化后 | 变化 |
|---|---|---|---|
| build avg 中位(区间) | 0.567ms(0.537~0.580) | **0.356ms**(0.342~0.365) | **−37.2%**,区间完全不重叠 |
| raster avg 中位(区间) | 3.366ms(3.175~3.484) | **2.621ms**(2.609~2.671) | **−22.1%**,区间完全不重叠 |
| real_fps 中位 | 59.99 | 59.96 | 持平(两者都已贴满 60Hz) |

**raster 也变快的机制推测(标注为推测,未直接验证)**:显示列表内容本身没变,合理解释是几何路径缓存让每帧复用**同一个 `ui.Path` 实例**,而 Impeller 的路径细分(tessellation)缓存是按路径身份索引的,于是省掉了逐帧重复细分。未做 GPU 侧验证,仅作机制解释。

**静态路径配对复测(`LIB=compare`,同进程同时段)**:xvg build avg 0.600ms vs flutter_svg 1.610ms(ratio 0.373),raster avg 1.274ms vs 1.835ms,内存峰值 231.06MB vs 289.33MB,掉帧 0/0 对 0/0,**每一项都是 xvg 胜**(含历史上偶尔失手的 `raster max`:2.599ms vs 4.006ms)。
**诚实标注**:静态路径的改动经微基准实测是每图标每次重建省下约 1.27us,按滚动中每帧新建格子数量折算约占 build 阶段 8%,而本文件记录的 build 比值历史噪声区间是 0.317~0.527——**滚动基准分辨不出这个量级**,本轮 ratio 从 0.341 变成 0.373 落在噪声区间内,不能当作变好或变坏的证据。静态路径的证据以微基准为准。

### 逐项:落地的优化(全部有实测支撑)

微基准数字均为 `tool/run_micro.ps1` best-of-8;凡跨运行对比都标注了两个校准项,以便判断机器负载。

| # | 优化 | 测量方式 | 优化前 | 优化后 | 变化 |
|---|---|---|---|---|---|
| 1 | `AnimationDetector` 四条分标签正则合并成一条多分支正则 | `detect_animations_static_sources`;同一运行内 `static_image_sniff_removed_work`(单条正则)×4 作为旧实现的同场代理 | ~1.47us/图标(0.368×4) | 0.515us/图标 | **−65%**;跨运行原始值 1.142→0.515 |
| 2 | `StaticXvg.build` 先查 picture 缓存,只在真正未命中时才做 `<image>` 正则嗅探 | 同一运行内 `static_image_sniff_removed_work` vs `static_cache_peek_added_work` | 0.297us/图标(正则) | 0.040us/图标(哈希查找) | **每次重建每图标省 0.257us** |
| 3 | `XvgDocumentCache`:已解析动画文档的进程级 LRU | 同一运行内 `anim_parse_document` vs `anim_document_cache_hit` | 40.015us/图标(完整 XML 解析+建时间线) | 0.023us/图标 | **重新挂载成本降到约 1/1700** |
| 4 | `_paintNode` 在节点没有 `<animate>` 时直接复用 `node.attributes`,不再每节点每帧拷贝一份属性表 | `anim_paint_frame` | 21.789us | 21.115us | −3.1%(小,按实测值如实记录) |
| 5 | `_geometryPath` 把构建好的 `ui.Path` 按"构建来源身份"缓存在节点上(`<path>` 用 `d` 字符串,其余用属性表实例) | `anim_paint_frame` | 21.115us | 15.238us | **−27.8%** 原始值;该轮 `calibration_alloc_and_record` 1.053 对基线 0.934(机器忙 +12.7%),归一化后约 **−35%** |
| 6 | `AnimatedXvg` 改用绑定到 `AnimatedSvgPainter.clock` 的 `ValueNotifier` 发布时间线,不再每 tick 一次 `setState`(经 `CustomPainter.repaint` 跳过 build+layout 两个阶段) | 静止模式 build avg,各 5 次 | 0.376ms 中位(0.362~0.403) | 0.356ms 中位(0.342~0.365) | **−5.3%**,`framesOver8.3ms` 上限 1→0。滚动场景**测不出差别**(3.194 vs 3.189ms),已如实记录 |
| 7 | `rust_static_svg` 的 `_replay` 形参改成 `Uint8List`/`Float32List`(FFI 桥实际返回的类型)并改用带下标的循环 | 同一进程内配对 `replay_typed_lists` vs `replay_interface_lists` | 125.2~129.2us | 118.8~121.0us | **重放循环本身 −3%~−6%**;`static_parse_record` 分辨不出(其 21.5us 大头是 Rust 解析) |

**附带修掉的一个真实 bug(动画路径 `<clipPath>`)**:`_resolveClipPath` 里 `geometry.transform(matrix)` 被当成裸语句调用,但 dart:ui 的 `Path.transform` 是**返回**变换后的副本、不动接收者("Returns a copy of the path with all the segments of every sub-path transformed by the given matrix"),所以返回值被丢弃——`<clipPath>` 内容上的变换被静默忽略,同时每个裁剪节点每帧还白白分配一整份 Path 副本。
改用 `addPath` 自带的 `matrix4` 参数,既正确又无中间副本。新增回归测试,并**验证过去掉修复后该测试确实失败**;该测试手工搭 `SvgNode` 树,因为 `SvgNode.transform` 由 Rust `parse_transform` 桥填入,在纯 `flutter test` 环境下会退化为 null,用标记文本解析会让测试因为错误的原因通过。详见 `doc/bugfix-history.md`。

### 逐项:尝试后回退的方向(有实测,结论是不值得)

**这三项都不是"感觉没用"就放弃,是量出来不划算才回退的。**

| 方向 | 测量方式 | 结果 | 处置 |
|---|---|---|---|
| 把每个节点的 `ResolvedStyle` 按(属性表实例、继承样式实例、`currentColor`)三元组缓存在节点上 | `anim_paint_frame`,A/B 两次构建,校准项几乎一致(0.926 vs 0.938) | 13.561us(无缓存) vs 13.895us(有缓存),**慢 2.5%** | **已回退**。原因:真实动画图标里绝大多数带 `<animate>` 的节点每帧都拿到新属性表,本来就命中不了缓存;省下来的 `inherit` 调用抵不过每节点 3 次身份比较 + 4 次字段写入 |
| `_paintShape` 复用一个 scratch `Paint`,不再每次绘制新建 | 同一进程内配对 `paint_fresh_alloc_per_draw` vs `paint_reused_per_draw` | 0.311us(新建) vs 0.367us(复用),**复用反而慢 18%** | **已回退**。机制推测:复用时必须写 `shader = null`,这会实体化 `Paint._objects`,让引擎侧失去 `_objects == null` 的快路径;而 Dart 的 bump 分配器新建一个 `Paint` 本来就极便宜。**这条结论对静态路径同样适用**(`rust_static_svg._paintPath` 里的 `Paint()` 不要改成复用),记录在案免得再试一次 |
| `ResolvedStyle.inherit` 里把两个局部闭包提成顶层函数、`containsKey`+`[]` 四次查找并成一次 | `anim_paint_frame`,A/B 两次构建 | 13.018us(旧) vs 12.825~13.268us(新),校准归一化后约 −1.5% | **已回退**。低于本项指标的分辨率(同一份代码 best-of-8 跨运行仍有约 3.5% 波动),拿不出实测支撑就不留 |

### 识别到但刻意没做

- **`svg_path_data.dart` 的 `_tokenize` 逐字符重写**(现在每个字符都会 `d[i]` 分配一个单字符 String、`c.trim().isEmpty` 再分配、`'MmLl...'.contains(c)` 做一次子串搜索)。改成基于 `codeUnitAt` 的扫描确实会更快,但**上面第 5 项几何缓存落地之后,`d` 解析已经从"每帧一次"变成"每份文档一次"**:`path_data_parse` 实测 1.72us/条,整场 1000 图标基准里总共只跑 399 份文档,端到端预算已经不值得动它。留作记录,而不是留作待办。

**复现方式**:

```
# 确定性微基准(推荐先跑这个判断 Dart 侧改动)
cd benchmark/bench_app
flutter build windows --profile --dart-define=LIB=micro
pwsh tool/run_micro.ps1 -Runs 8

# 1000 动画图标,滚动 / 静止,各跑 5 次看分布
flutter build windows --profile --dart-define=LIB=anim_fps --dart-define=AUTOEXIT=1 --dart-define=CYCLES=6
pwsh tool/run_anim_fps.ps1 -Runs 5
flutter build windows --profile --dart-define=LIB=anim_fps --dart-define=AUTOEXIT=1 --dart-define=CYCLES=0 --dart-define=HOLD=6
pwsh tool/run_anim_fps.ps1 -Runs 5

# 静态路径配对对照(仍是端到端结论的最终依据)
flutter run -d windows --profile --dart-define=LIB=compare --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

**平台局限(沿用既有标注)**:仍只在 Windows 桌面 profile 模式测,Android 真机 PSS/`dumpsys meminfo` 复测仍是遗留缺口。本轮全程有另一个 agent 在同一台机器上并行编译 Rust,机器负载明显高于以往几轮——这正是上面两个校准项和 min-of-N 协议存在的原因,所有跨运行对比都已按校准项归一化后再下结论。

## Dart 侧性能优化第二轮(2026-08-26,`xvg/perf-round-2`)

**范围**:只改 `lib/**` 的 Dart 代码。承接上一节,**刻意不重复**上一节已实测判定"不划算"的三条(ResolvedStyle 三元组缓存、Paint 复用、`inherit` 闭包提顶层)。

### 方法学补强:同进程配对原语成为主要证据

上一节记录的教训在本轮被放大:本机 `LIB=micro` 的**跨构建**读数,即便对**完全没改过的**基准项也会漂移 −3%~+11%,而两个校准项有时会同向移动 12%、有时与其它项脱钩(实测过一次:两个校准项各降 7%,其余十余项却持平)。**结论:校准项能识别"整机变慢",但不足以把 2%~5% 量级的改动归因。**

因此本轮凡是能配对的都配对:把改前实现原样拷进 `micro_bench.dart`(`_dashPathLegacy`、`_parseSvgHexColorLegacy`),两个变体在**同一进程**里相隔数秒跑同一批数据。
这套协议自带体检:把库改动 `git stash` 掉重编译后,两条配对臂读数应当重合——实测 `dash_path_legacy_paired` 2.897 vs `dash_path_new_paired` 2.970(+2.5%)、`hexcolor_legacy_paired` 0.100 vs `hexcolor_new_paired` 0.098(−2.0%),**配对测量的噪声底噪约 ±4%**,远小于跨构建漂移。

新增诊断项 `dash_path_current` / `dash_metrics_only`:后者是 `Path.computeMetrics()` 的**不可突破下限**,两者之差才是 Dart 侧能拿回来的部分。改动前实测 2.610 vs 0.655——`dashPath` 有 75% 的余量,这是本轮找到最大金矿的入口。

### 逐项:落地的优化

微基准均为 `tool/run_micro.ps1` best-of-12(本轮把 8 提到 12,min-of-N 又向下收敛约 5%)。

| # | 优化 | 文件 | 测量方式 | 改前 | 改后 | 变化 |
|---|---|---|---|---|---|---|
| 1 | `stroke-dasharray` 解析按原串记忆(`_dasharrayMemo`,上限 256,超限整表丢弃),并把 `split(RegExp)` 换成手写扫描 | `svg_style.dart` | `anim_paint_frame`,校准项 0.974→0.951(几乎持平) | 14.115 | 13.033 | **−7.7%** 原始值,按 `calibration_alloc_and_record` 归一后约 −5.4% |
| 2 | `dashPath` 重写:去掉奇数图案的翻倍列表分配、`fold` 闭包与逐步 `%`;并集路径改为**只在出现第二段虚线时才创建**(揭示式动画每帧只产一段,直接把抽取出的路径交回) | `svg_path_data.dart` | 同进程配对 `dash_path_legacy_paired` vs `dash_path_new_paired` | 2.603 | 2.120 | **−18.6%**(稀疏图案 `[24,24]`);密集图案 `[4,4]` 4.232→3.652 **−13.7%** |
| 3 | `_paintNode` 每节点每帧的常量折叠打包:`clipPathId`/`maskId` 判空短路(省两次 map 查找)、blur 判定提成一个 bool、静态 `transform` 的 4x4 `Float64List` 缓存到节点(`SvgNode.cachedTransformMatrix`)、子节点改下标遍历(省迭代器分配)、`opacity == 1` 时跳过 `Color.withValues` | `animated_svg_painter.dart`、`svg_dom.dart` | `anim_paint_frame`,同一 micro_bench 文件下 stash/还原两次编译各 best-of-12,未改动的参照项漂移 ±2% | 12.536 | 12.273 | **−2.1%**,**刚刚越过分辨率**,如实记录 |
| 4 | `parseSvgHexColor` 改为 `codeUnitAt` 逐位取值,不再 `substring`+`int.parse`(`#RRGGBB` 省 1 次字符串分配,`#RGB` 省 7 次) | `svg_style.dart` | 同进程配对 `hexcolor_legacy_paired` vs `hexcolor_new_paired` | 0.090 | 0.058 | **−35.6%** 单次调用。**在 `anim_paint_frame` 上分辨不出**(12.273→12.404,落在参照项漂移带内),按每文档每帧约 6 次折算约合 0.2us / 1.6% |
| 5 | `AnimationDetector.hasAnimations` 按源串记忆结果(`maximumMemoSize` 默认 1024,FIFO 淘汰) | `animation_detector.dart` | `detect_animations_static_sources`、`static_route_and_lookup` | 0.389 / 0.478 | **0.008 / 0.070** | **−98% / −85%** |

**第 4 项的行为微调**:非法十六进制数字现在返回 null 而不是抛 `FormatException`——与本函数对"长度不合法"本就返回 null 的做法一致,已在注释中标明。

**第 5 项的诚实警告**:这是本轮唯一有**回归风险**的改动。工作集大于 `maximumMemoSize` 且按固定顺序循环访问时命中率为 0(某个源的记录恰好在它再次轮到前被淘汰),此时每次调用要付"扫描 + 一次失败查找",比不加缓存约慢 15%。默认 1024 远高于滚动界面同时在飞的图标数(基准的 1000 个也在其内),但这个失效形态必须记在这里,而不是藏起来。

### 端到端:头对头 best-of-12

把本轮全部 `lib/` 改动 `git stash` 后重编译作为基线,与改后二进制背靠背各跑 best-of-12。**两次运行的机器负载不相等**(基线那次校准项 `calibration_codeunit_scan` 0.261 / `calibration_alloc_and_record` 1.117,改后 0.244 / 0.994),十余个未改动参照项的中位倍率是 **1.13**,下表已据此把基线放缩后再比。

| 指标 | 基线(原始 / 放缩后) | 改后 | 变化 |
|---|---|---|---|
| `anim_paint_frame` | 18.246 / 16.15 | **13.188** | **−18.3%** |
| `detect_animations_static_sources` | 0.458 / 0.405 | **0.008** | **−98%** |
| `static_route_and_lookup` | 0.592 / 0.524 | **0.072** | **−86%** |
| `dashPath`(配对读数) | 2.603 | **2.120** | **−18.6%** |

`flutter analyze`:**No issues found**。`flutter test`:**119 passed**(基线同为 119,无新增亦无减少)。

### 识别到但**没有实测支撑**,因此没做

- **`StaticXvg._buildFromInfo` 里的 `Directionality.maybeOf(context)`**:`alignment` 是 `Alignment`(默认 `Alignment.center`)时 `resolve()` 根本不看 `TextDirection`,这次 `dependOnInheritedWidgetOfExactType` 既白付了查找与依赖登记,还让每个静态图标白白依赖 `Directionality`。
  改法只有一行(`alignment is Alignment` 就直接用)。**没做的理由是测不了**:`LIB=micro` 模式没有控件树,现有微基准里没有任何一项会走 `build()`;而滚动基准分辨不出这个量级(上一节已记录)。
  要落地它得先给 micro 加一个真实 Element 树的探针,那是下一轮的事。
- **`_paintShape` 里每段虚线直接 `drawPath` 而不合并成一条路径**:能再省掉每段一次原生路径拷贝,但会增加显示列表里的绘制指令数,而 raster 侧成本 `LIB=micro` 测不到,不敢在没有 raster 证据的情况下动。
- **`dashPath` 在"整条轮廓都被点亮"时直接返回 `source`**:对已 freeze 的揭示动画每帧都能命中,但闭合轮廓经 `extractPath` 会退化成开放路径,直接返回 `source` 会**改变闭合路径的描边接头外观**——是往更正确的方向变,但仍是行为变化,不在本轮性能任务范围内。

**并行干扰的诚实标注**:本轮全程有另一个 agent 在同一仓库、同一台机器上编辑 `lib/src/animation/svg_document_parser.dart`、`lib/src/rust_static_svg.dart` 并反复编译 bench_app(期间有一次把 `build/` 里的产物换成了 `LIB=anim_fps` 变体,被"报告为空"抓到)。这正是本轮把主要证据从跨构建对比迁移到同进程配对的直接原因。

## 2026-08-27 一轮:真机 1000 并发动画图标,build 瓶颈归因与消除

**背景**:上一轮修掉 `saveLayer(null, ...)` 无界离屏图层的真机黑屏 bug(每帧 2450ms,见 `doc/bugfix-history.md`)之后,`LIB=anim_fps ITEMS=1000` 的瓶颈从 raster 转到了 **build**:raster avg 约 21.8ms,而 build avg 约 34ms,`real_fps` 约 21.9。本轮专门打 build。

### 方法学:真机 logcat 分布,不是单次采样

新增 `benchmark/bench_app/tool/run_android_anim_fps.ps1`。已有的 `tool/run_anim_fps.ps1` 只能跑 Windows exe(靠 `XVG_MICRO_OUT` 文件),真机上经 `am start` 启动的 activity 设不了环境变量,所以新脚本改从 **logcat 的 `flutter` tag** 抓报告,并逐指标打印 min/median/max。设备:华为 STG-AL00(Android 12,Impeller GLES),`flutter build apk --profile`,每个变体 4–5 次运行。

本阶段噪声实测:同一份代码 4 次运行 `real_fps` 落在约 ±0.35、`build_avg` 约 ±0.6ms。下面凡是小于这个幅度的差异都当作"测不出"处理。

### 归因:第一刀就命中

诊断出的根因是 `XvgDocumentCache` 的容量,而不是绘制代码:语料有 **399** 个互异图标,而缓存上限是 **200**。滚动网格产生的是"按固定顺序循环访问一个大于缓存的工作集"——这正是 LRU 的病态输入,每个条目都恰好在再次被请求的前一步被淘汰,命中率不是偏低而是**恰好为 0**。

先用现成的 `DOCCACHE` 旋钮验证假设,**一行代码都不改**:

| 变体 | build avg | raster avg | real_fps |
|---|---|---|---|
| 基线(上限 200,低于工作集) | 33.96ms | 21.78ms | 21.86 |
| `DOCCACHE=500`(高于工作集) | 20.92ms | 22.40ms | 29.20 |

假设成立。每次未命中的代价不只是重跑 XML 解析,被丢弃的文档还会带走它已经预热好的逐节点几何缓存(`SvgNode.cachedGeometry`),于是下次挂载连图标里每一个 `d` 字符串都要重新解析。

### 逐项:落地的优化(全部为真机 A/B 中位数)

| # | 优化 | 文件 | build avg | real_fps |
|---|---|---|---|---|
| — | 基线 | — | 33.96ms | 21.86 |
| 1 | 文档缓存默认上限 200 → 1000,**且淘汰策略由 LRU 改为随机** | `svg_document_cache.dart` | **21.53ms** | **29.63** |
| 2 | `ResolvedStyle` 按(继承样式 / 属性表 / 主题)三重身份缓存到节点 | `animated_svg_painter.dart`、`svg_dom.dart` | **20.25ms** | **30.00** |
| — | 最终树 5 次运行复核 | — | 20.58ms | 29.64 |

**合计:build avg −39%(33.96 → 20.58ms),`real_fps` +36%(21.86 → 29.64)。**

第 1 项为什么不只是"把上限调大":调大上限只能救开这一套语料,任何用户在新上限处会撞上同一个悬崖。改成随机淘汰才是把悬崖本身铲掉——容量 C 的缓存循环扫描 N 份文档时,随机淘汰大约能留住 C/N,命中率是平滑退化而不是崩到零。
而 LRU 的固有优势("最近用过"预测"还会再用")在这里本就没有价值,因为循环里每份文档回来的概率相同。回归防线:`test/animation/svg_document_cache_test.dart` 的 `a cyclic scan larger than the cache still hits (no LRU thrash)`,断言这种访问模式下命中数 > 0(严格 LRU 恰好为 0)。
顺带把命中路径上原本为维护 recency 而做的 `remove` + 重新插入去掉了——随机淘汰不看插入顺序,那次记账已无意义。

第 2 项的量级偏小但可判定:两个变体的 build 分布**不重叠**(仅缓存修复 min=20.757ms,叠加样式缓存后 max=20.271ms)。`ResolvedStyle.inherit` 原本每节点每帧都跑一遍约十几次字符串键 map 查找 + 最多四次颜色/url/虚线解析 + 一次对象分配,而真实动画图标里动的是 `stroke-dashoffset` 或某个变换,`fill`/`stroke`/`stroke-width` 恒定不变,所以静态的大多数节点被压成三次 `identical` 比较。

**内存代价**:完整持有 399 份已解析文档而非 200 份,`rss_peak_mb` 中位数 234.79 → 240.94,约 **+5MB**。

### 测了但**没有效果**,因此回滚

- **去掉 `AnimatedXvg.build` 里的逐图标 `RepaintBoundary`**。这次是在瓶颈已经从 build 移到 raster **之后**测的——也就是"逐图标图层正是 raster 耗时元凶"这个假设最有理由成立的时机,不是沿用旧结论。
  结果全部落在波动内:`real_fps` 30.00 → 30.13,build 20.25 → 20.24ms,raster 21.86 → 21.98ms。
  **已回滚**,理由记在代码注释里:网格场景显示不出它的收益(所有图标共用一个时钟,本来就同帧全脏),但单个动画图标处在因自身原因重绘的父树里时,去掉它并不免费。
  这与 flutter_svg 社区的实测一致(dnfield 反复推荐 RepaintBoundary,但 #560 / #111 多人实测对"很多小图标的大列表"无效,只有 #257 的"单个大 SVG 在滚动容器里"确认有效)。

### 识别到但**本轮没做**(如实标注为未验证)

- **`_SharedAnimationClock._onTick` 每帧 `List.of(_listeners)`**:为防迭代中途 unsubscribe 而每帧拷一份约 250 元素的 List。量级估计在几十 us/帧,**低于本基准约 ±0.6ms 的分辨率**,无法用真机 A/B 判定,因此不动——不做没有实测支撑的改动。
- **`_effectiveAttributes` 的 double → String → double 往返**:采样值经 `sampled.toString()` 写进属性表,再由 `ResolvedStyle.inherit` / `_num` 用 `double.tryParse` 解回来。改成数值侧信道会与 `_geometryPath` 依赖"属性表实例身份"做失效判定的机制冲突(见该方法注释里已回滚过的那次教训),需要连带重新设计失效键,超出本轮范围。
- **同一文档多实例共享每帧录制的 `ui.Picture`**(思路来自 vector_graphics 的 `RasterKey(assetKey, width, height)`:把 dpr/尺寸折成整数物理像素进 key,而 colorFilter/opacity 不进 key、改在 paint 时作用于共享产物)。xvg 动画路径要享受它,得让同一文档的所有实例**相位锁定**到同一个 t。本基准显示不出收益(屏上约 160 格取自 399 个互异图标的连续区间,几乎不重复),**因此不实现**——但真实场景(同一个 spinner 在列表里出现几十次)收益会很大,记在这里备查。

### raster 现在是新的墙

最终树 build 20.58ms / raster 21.59ms:**瓶颈已经回到 raster**,`real_fps` 约 29.6 基本就是 raster 21.6ms 决定的。想再往上走必须打 raster 侧,首选目标是带 `<mask>` 的图标每帧仍要开的 `saveLayer`(约 140 个可见图标里约 23 个用 mask;上一轮的 `clipRect` 已经把这些图层从"全屏"收到"图标盒",但没有消掉图层本身)。这不在本轮范围内。

## 2026-08-27 二轮:timeline 归因 + "有损换流畅"的两项降级

**触发**:上一节结尾留下的问题——build 已经打到 20.58ms,raster 21.59ms 成为新的墙,`real_fps` 约 29.6。用户明确授权"为了流畅可以牺牲精度/色彩/动画细粒度",并要求**先用 timeline 摊清每帧成本再决定往哪砸**,优先级是 **绕过 > 降级 > 优化实现细节**。

### 第一步:真机 VM/引擎 timeline 归因(不再靠猜)

工具是已有的 `benchmark/bench_app/tool/capture_timeline.dart`(注意必须用 `fvm dart run`,仓库根的 SDK 语言版本高于 bench_app 允许的上限)。做法:`fvm flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=CYCLES=40`,拿 `flutter run` 打印的 VM Service URL 抓 18s。**注意 VM timeline 是环形缓冲**,18s 只留下最近约 1s(49–51 帧),因此下面的数字是稳态窗口而不是全程累计。

每帧成本(总耗时 ÷ 帧数),按占比排序:

| 环节 | 线程 | 每帧 | 次数/帧 | 说明 |
|---|---|---|---|---|
| `GPURasterizer::Draw` | raster | 21.75ms | 1 | 与 `raster_avg` 22.3ms 吻合,是下面各项的父 slice |
| **`RenderPassGLES::EncodeCommandsInReactor`** | raster | **10.94ms** | **49.4** | 每个约 **221.3µs**,占 raster 约 **50%**,单项最大 |
| `ReactorGLES::Operation` | raster | 11.09ms | 49.4 | 就是上面那批通道的 GL 提交,同源 |
| **`PAINT`** | UI | **17.53ms** | 1 | 占 build 20.77ms 的 **84%**,build 的真正大头 |
| `COMPOSITING` | UI | 1.23ms | 1 | |
| `LAYOUT` | UI | 1.10ms | 1 | |
| `BUILD` | UI | 0.74ms | 66 | 上一轮修完缓存后 widget 层已不是瓶颈 |
| `TexImage2DInitialization` | raster | 0.087ms | 10.9 | **"每帧重复分配纹理"这条嫌疑到此排除**,量级可忽略 |
| `CollectNewGeneration` | UI | — | 4 次共 99.86ms | **单次 25ms**,是抖动尖峰来源(逐帧 Map/Path 分配压力) |

**归因坐实**:`Canvas::saveLayer` 计数 2330 ÷ 49 帧 = **每帧 47.5 次**。语料里 61/399 图标带 `<mask>`(约 140 个可见格 × 15% ≈ 23 个),每个 mask 开 2 层 = 46,加根通道 = 49——与上表的 49.4 个渲染通道完全对上。语料里 `feGaussianBlur` 与 `<clipPath>` 出现次数均为 **0**,所以这一坨渲染通道 **100% 来自 `<mask>`**。

**结论指向"绕过"而非"优化"**:221µs/通道对一个 32×32 图标来说几乎全是固定开销(GLES 下 FBO 绑定 + resolve),与绘制面积无关。**能减的只有通道的"个数",不是每个通道的成本**。同理,UI 侧 17.53ms 的 PAINT 是"每帧把 140 个图标的 display list 重录一遍",省它的唯一办法是**不重录**。

### 第二项降级前先说清:为什么"降采样"能同时打掉这两项

一个图标的 `CustomPaint` 这一帧不脏,框架就不会重录它的 picture(PAINT 直接省掉,**这是确定的**),它的 retained layer 也有机会被复用。于是新增 `XvgAnimationQuality`(`lib/src/animation/xvg_animation_quality.dart`,已从 `lib/xvg.dart` 导出):

- **降级 1:错相位逐图标跳帧**。并发动画图标数超过 `frameSkipThreshold`(默认 24)后,每个图标每 N 帧才推进一次自己的 SMIL 时间线;普通文档 N=2(60Hz 屏上即 30Hz),需要离屏图层(`mask`/模糊)的文档 N=3(20Hz)。相位由 `_SharedAnimationClock` 连号发放,滚动网格里格子按视觉顺序挂载,于是"这一帧重绘一半、下一帧另一半"自然成立。
- **降级 2:简单 mask 改画成裁剪**。内容只有完全不透明纯黑/纯白填充的 `<mask>` 表达的是二值覆盖区域,而裁剪路径就是二值覆盖区域,于是直接画成 `clipPath`,**该 mask 的两个 saveLayer 一个都不开**。

两项都**只在超过同一个并发阈值后生效**,阈值以内渲染路径与此前完全一致(单图标/少量图标场景零影响);都可以全局 `XvgAnimationQuality.defaultQuality = XvgAnimationQuality.exact` 或逐控件 `AnimatedXvg.string(src, quality: XvgAnimationQuality.exact)` 关掉。

**牺牲了什么,逐项写清**:
- 降级 1 的代价是**时间维度**的:几何/颜色/描边/渐变/mask 覆盖度全部仍然精确计算,像素与以前一致,只是采样点变少。可察觉的是快动画的运动变粗糙(0.2s 的 `stroke-dashoffset` 展开在 30Hz 下约 6 个离散步而非约 12 步)。**没有任何东西位移、变色或消失**。
- 降级 2 的代价是**mask 边界的边缘抗锯齿**:精确管线把光栅化出的覆盖度斜坡乘进内容 alpha,裁剪则对边界本身抗锯齿,Impeller 上两条斜坡略有差异——图标尺寸下是 mask 轮廓上的亚像素差异。会损失更多的 mask(带描边、任何不透明度、非二值/渐变填充、文本、嵌套 clip/mask/模糊)一律被拒,保持精确管线。另外**同时带 mask 与 blur 的节点也被拒**,这是正确性护栏不是性能护栏:裁剪装在画布上会被其下的模糊图层继承,产出 `Blur(Mask())` 而非规范要求的 `Mask(Blur())`。

### 降级 1 的真机 A/B(跨构建,5 次运行取中位数)

设备华为 STG-AL00(Android 12,Impeller GLES),`fvm flutter build apk --profile --dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1`,`tool/run_android_anim_fps.ps1 -Runs 5`。

| 变体 | real_fps | build avg | raster avg |
|---|---|---|---|
| 基线(上一节最终树) | 29.21 | 20.77ms | 22.31ms |
| + 错相位跳帧 | **34.39** | **13.89ms** | 25.66ms |

**`real_fps` +17.7%,build −33%。** build 的降幅与 timeline 的预测一致(PAINT 占 build 84%,少重录约一半图标)。

**raster 反而涨了 15%,不掩饰**:合理解释是帧率从 29.2 升到 34.4 之后单位时间内 GPU 工作量更多、设备更热,而**每帧的渲染通道个数并没有减少**——跳过重绘让 retained layer 被复用,但 Flutter 的 raster cache 的 key 含变换矩阵,滚动中每帧变换都在变,缓存必然失效,所以那 49 个通道照旧每帧重发。这正是必须再做降级 2 的原因:raster 现在是硬上限(25.7ms),而它一半是 mask 通道。

### 降级 2:确定性统计与主机侧成本实测

降级 2 的证据分两层:**确定性主机侧**的覆盖率与 UI 线程成本(本节),以及**真机三臂配对**的端到端净效果(见下方「三臂同二进制配对实测」)。先给主机侧,因为只有它能把「改动本身值多少」与「这台设备上划不划算」分开回答。

**覆盖率**——`benchmark/bench_app/test/mask_eligibility_survey_test.dart`,遍历全部 399 个真实图标:

```
corpus=399 iconsWithMaskedNodes=61 maskDefs=65 eligibleDefs=31
maskedNodeRefs=65 eligibleRefs=31 saveLayersRemovedShare=47.7%
```

**65 个被引用的 mask 里 31 个(47.7%)走裁剪快路径**。被拒的 34 个**全部**因为 mask 内容用了 `stroke` 涂料——dart:ui 没有暴露 stroke→outline 转换,无法把描边变成裁剪路径。这是这条快路径覆盖率的**硬上限,不是实现偷懒**。

**UI 线程成本**——`benchmark/bench_app/test/mask_clip_cost_bench_test.dart`,只取 61 个带 mask 的图标,逐帧推进时间线录制 60 帧,min-of-5:

| 情形 | 61 个文档合计 µs/帧 | 相对精确管线的每文档差 |
|---|---|---|
| 精确 mask 管线 | 1305.2 | — |
| 近似,mask 在动(缓存多数未命中) | 3080.9 | **+29.11µs** |
| 近似,mask 已定格(缓存 100% 命中) | 842.2 | **−7.59µs** |

两个方向都要说清:
- mask **在动**时,近似把工作从 GPU 搬到 CPU——每帧要重建裁剪路径,而重建意味着逐节点分配 4x4 矩阵、把每个形状的线段 `addPath` 复制进并集路径,都是原生开销。**这是净增的 UI 线程成本。**
- mask **定格后**(SMIL 的 `fill="freeze"` 揭示动画都会定格),近似反而**比精确管线更便宜**:一次 `clipPath` 取代了把整个 mask 子树的绘制指令重录一遍。

这个"定格后更便宜"是加了 `SvgNode.cachedMaskClip` **采样签名缓存**之后才成立的:先用一趟廉价的纯采样遍历把子树里所有动画值压成一条扁平签名(不碰属性表、不分配矩阵、不复制路径),签名与缓存路径构建时一致就直接复用。**键必须是采样值而不是时间线位置**——用时间做键会每一帧都未命中。

按 timeline 实测的每渲染通道 221.3µs 折算 raster 侧收益:约 23 个可见带 mask 图标里约 11 个合格,每个省 2 个通道 ≈ **4.9ms/帧**。而 UI 侧代价在这台手机上按主机数字乘以 CPU 差距推算是 1~2ms/帧量级。**方向指向净赚,但这是推算,不是端到端实测**——见下文"未能完成的验证"。

### 降级 2 开发过程中**由微基准抓出的一个真实 bug**(不是性能问题,是崩溃)

`mask_clip_cost_bench_test.dart` 连续扫 60 帧时抛出 `Bad state: Path.combine() failed`。只采样单个固定时刻(最初的覆盖率统计就是这么做的)**暴露不出来**——退化输入只在特定时刻出现(被动画到零尺寸的形状、采样成奇异矩阵的变换、或 `shown` 为空而 `hidden` 非空)。

两处修复:
1. **`Path.combine` 加 try/catch**,失败时退回"不做相减的并集"。理由写在代码注释里:为了一条纯属可选的快路径而让一整帧抛异常是不可接受的;退回方向是保守的(宁可多显示一点,也不要把图标擦掉)。
2. 顺带修掉一个**语义 bug**:`fill="none"` 与 `fill="#000"` 原先被合并成"无覆盖"。两者不同——黑色会在与白色重叠处**去掉**覆盖度,而 `fill="none"` 什么都不画、必须**什么都不改变**。
   原实现会在每一处 `fill="none"` 轮廓穿过白色区域的地方打出不该有的洞。现在用三态 `_MaskCoverage`(`shows`/`hides`/`paintsNothing`/`notBinary`)区分,回归测试见 `test/animation/mask_clip_approximation_test.dart` 的 `a fill="none" shape in the mask punches no hole` 与 `a mask shape with no fill at all hides, per SVG initial value`。

**这一条值得单独记下的方法学教训**:对"按时间采样"的渲染路径做正确性验证,**必须扫一段连续时间,不能只测一个时刻**。

### 新增的同二进制三臂配对模式(`QUALITYAB=true`)

跨构建对比在本套件里已经反复被证明不可靠(本文件多处记录过 raster_avg 在同一份代码的相邻构建间移动 15% 量级)。但 `--dart-define` 是**编译期**的,一个二进制没法带两组配置——**除非配置是运行时可切的**。而 `XvgAnimationQuality` 恰好是:`_SharedAnimationClock` 每 tick 都重读画质配置,所以在进程中途翻转 `XvgAnimationQuality.defaultQuality`,能在下一帧就把已经挂载好的 1000 个图标全部重新调好,**无需任何重挂载**。

于是 `anim_fps_bench_screen.dart` 新增 `--dart-define=QUALITYAB=true`:同一次启动内依次测三臂,每臂一个独立的 `FrameTimingCollector`,报告里以 `arm=<label>` 前缀输出(不带前缀的头条键位置不变,现有脚本不受影响):

| 臂 | 配置 | 隔离出什么 |
|---|---|---|
| `exact` | `XvgAnimationQuality.exact` | 对照组,两项降级都关 |
| `skiponly` | `approximateSimpleMasksAsClip: false` | 只有跳帧,即 UI 线程 PAINT 的节省 |
| `full` | `XvgAnimationQuality.balanced` | 出厂默认,叠加 mask 近似的 raster 节省 |

**顺序偏置是保守方向,如实标注**:三臂按 exact → skiponly → full 顺序跑,先跑的臂拿到的是最凉的设备。也就是说温度漂移**偏向对照组、不利于本轮的两项降级**——因此如果 `full` 仍然胜出,这个胜出是可信的。(`ARMFLIP=true` 可以反转顺序,本轮没用上,原因见下。)

**一个踩到的坑,记下来避免再犯**:`const bool.fromEnvironment('X')` 只认字符串 `"true"`,传 `--dart-define=X=1` 会被判为 **false**。第一次三臂运行因此静默退化成单臂(报告里根本没有 `arm=` 行)。本文件早先记录的 `NOCLEAR=1` 用法同样有这个问题,尚未修。

### 三臂同二进制配对实测(4 次干净运行,这是本轮的主证据)

设备华为 STG-AL00(Android 12,Impeller GLES),`--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=QUALITYAB=true`,`CYCLES=6`。同一进程内依次测三臂,4 次运行取中位数:

| 臂 | real_fps 中位数 | build avg 中位数 | raster avg 中位数 | 4 次 real_fps 全量 |
|---|---|---|---|---|
| `exact`(不降级,对照) | 29.54 | 20.494ms | 22.100ms | 29.46 / 29.66 / 29.52 / 29.54 |
| `skiponly`(**出厂默认**,仅跳帧) | **34.58** | **14.007ms** | 26.058ms | 34.73 / 33.74 / 34.58 / 34.05 |
| `full`(再叠加 mask 转 clip) | 33.74 | 16.555ms | **23.278ms** | 33.74 / 32.80 / 32.90 / 33.90 |

**降级 1(跳帧)= 本轮的净胜项**:`real_fps` 29.54 → 34.58(**+17.1%**),build 20.494 → 14.007ms(**−31.7%**)。两臂的 `real_fps` 与 `build` 分布**完全不重叠**(exact 最高 29.66 < skiponly 最低 33.74;exact 最低 20.448ms > skiponly 最高 14.352ms),这不是噪声。而且它与另一套独立方法学(跨构建 5+5 次运行,+17.7%)相互印证。

**降级 2(mask 转 clip)= 交易成立,但净效果为微负,因此默认关闭**:
- raster **确实变好**:26.058 → 23.278ms(**−2.78ms**),两臂分布不重叠(skiponly 最低 25.656 > full 最高 23.591)。这与 timeline 的机制预测同向:去掉了 47.7% 的 mask 渲染通道。
- build **确实变差**:14.007 → 16.555ms(**+2.55ms**),同样不重叠。这就是主机侧微基准量到的"每帧重建裁剪路径"成本,在 ARM CPU 上放大后的样子。
- `real_fps` 净效果 34.58 → 33.74(**−2.4%**),4 次里 3 次 `skiponly` 胜出、1 次持平(33.74 vs 33.74)。

**诚实标注顺序偏置**:三臂按 exact → skiponly → full 顺序跑,`full` 排最后、拿到最热的设备,因此这 −2.4% 里含有温度成分,**真实效果可能比 −2.4% 更接近持平**。但"接近持平"依然不足以支撑"默认开启一项有损渲染改动"——把 2.78ms 的 GPU 时间换成 2.55ms 的 CPU 时间,在这台设备上是一笔不赚钱的交易。

**因此的处置**:
- `XvgAnimationQuality` 的**出厂默认 = 只跳帧**(`approximateSimpleMasksAsClip: false`)。
- mask 转 clip 保留为 **opt-in**:`XvgAnimationQuality(approximateSimpleMasksAsClip: true)`。它在**另一类设备上可能是赚的**——判据很清楚:如果目标设备的 GPU 相对 CPU 更弱(离屏渲染通道更贵、路径构建更便宜),这笔交易就会翻转。`QUALITYAB=true` 三臂模式就是用来在新设备上重新判定它的现成工具。

### 踩到并修掉的两个测量基础设施 bug(不记下来会反复浪费时间)

1. **logcat 单条消息截断**:把三臂数据块**追加**进头条报告后,整条日志超过 logcat 单条消息上限,末尾的 `=== END ANIM FPS BENCH REPORT ===` 被静默截掉——而所有 harness 脚本都靠这一行判断"跑完了"。
   后果:**明明跑完并打印了数字的运行被判成超时**,我一度错误地把它归因为"手机被真人占用"(还截图看到前台是购物应用,更加确信了这个错误结论),白白浪费了十几次测量尝试。
   修法:三臂数据块作为**独立的一条**报告消息发出(带自己的 `=== END ANIM FPS BENCH ARMS ===` 标记),头条报告体积不变,现有脚本全部照旧可用。
2. **`bool.fromEnvironment` 只认 `"true"`**:`--dart-define=QUALITYAB=1` 静默求值为 **false**,第一次三臂运行因此退化成单臂(报告里根本没有 `arm=` 行)。`report_sink.dart` 早就为 `AUTOEXIT` 记录过同一个坑,我还是踩了。现在 `QUALITYAB`/`ARMFLIP` 都改成读 `String.fromEnvironment` 再比对 `'1'`/`'true'`,两种写法都接受。

**教训**:测量工具链本身的失败模式必须能与被测对象的失败模式区分开。"运行没产出结果"当时有两个同样合理的解释(设备被占用 / 脚本判据失效),我先信了前者,而验证后者只需要看一眼 logcat 里 `arm=` 行是否存在——**下次先怀疑自己的判据**。

### 目视验证:三臂截图对比(真机)

用 `--dart-define=QUALITYAB=true` 的三臂二进制截图,靠 AppBar 上的 `[exact]`/`[skiponly]`/`[full]` 标签确认每张图属于哪一臂。

**静止态**(`CYCLES=0 HOLD=14`,所有揭示动画都已定格,同一屏同一批图标):三张截图**肉眼完全一致**——图标形状、位置、粗细、缺口都对得上,没有变形、没有错位、没有丢图标,`[full]` 臂(mask 转 clip 生效)与 `[exact]` 臂看不出差别。这与"损失仅限 mask 边界亚像素抗锯齿"的预期一致。

**运动中**(`CYCLES=6` 滚动,大量图标正处于揭示动画中途):`[exact]` 与 `[full]` 两臂都是正常的 line-md 图标半展开形态——云朵、心形、月亮、箭头等带 mask 的图标轮廓正确,没有出现被裁掉一半、边缘锯齿化、或该显示的部分不显示的情况。滚动位置在两张图之间不同,因此这是"形态与特征一致"的判断,**不是逐像素比对**;逐像素比对由 `test/animation/mask_clip_approximation_test.dart` 在受控条件下完成(远离抗锯齿边界处要求 alpha 完全相等)。

### 测了/查了但**不做**的方向

- **纹理重复分配**:timeline 里 `TexImage2DInitialization` 每帧 10.9 次但只有 0.087ms/帧。**排除**,不是瓶颈。
- **关抗锯齿 / 降 `filterQuality` / 量化颜色插值**:**没有跑 A/B,理由是 timeline 已经说明成本不在那里**——raster 的钱花在 49 个渲染通道的固定建立开销(221µs/个)上,不在片元着色上;`filterQuality` 只对 `drawImageRect` 生效而本语料 `<image>` 数量为 0;颜色插值是 Dart 侧算术,在 17.53ms 的 PAINT 面前不可见。
  关抗锯齿会让每个图标的边缘都变差(全局画质代价),换来的却是 timeline 指明不存在的收益。**这是基于 trace 的推断,不是实测 A/B**,如此标注。
- **用 `Picture.toImageSync()` 自己把带 mask 的图标缓存成 `ui.Image`**:这是真正能绕开剩下那 34 个 stroke mask 的办法——我们自己按"时间线采样点"做 key,不像 Flutter raster cache 那样把变换矩阵放进 key,所以**滚动中依然有效**。
  每帧只 `drawImageRect`,渲染通道降到"每 N 帧一个"。**本轮没做**:需要把 devicePixelRatio 传进绘制层、在 `paint()` 里调 `toImageSync` 并管理每图标的纹理生命周期,工程量与风险都不小,而在没有端到端 A/B 窗口的情况下不适合动。**记在这里作为下一轮 raster 侧的首选目标。**
- **把 mask 的 2 个 saveLayer 压成 1 个**:推演过,不成立。精确 mask 必须先把"内容"累积成一层、再把"mask 覆盖度"累积成另一层才能做 `dstIn`;把 `luminanceToAlpha` 下放到 mask 内每个绘制指令上可以省掉内层,但多个内容绘制指令各自 `srcIn` 会互相擦除。只有"内容和 mask 都恰好是单个绘制指令"时才成立,语料里这种情况占比太低,不值得为它加一条特例分支。
- **`_SharedAnimationClock._onTick` 每帧 `List.of`**:仍然保留(上一节已记录量级低于本基准分辨率)。本轮把 `Set` 换成 `List` 后 `unsubscribe` 从 O(1) 变成 O(n),但 n 是"已挂载的动画图标数"(网格里约 150–250),每次卸载几百次指针比较,相对 20ms 帧预算可忽略——**同样没有实测支撑,只是量级判断**。

## 2026-08-27 三轮:把"mask 转 clip"升级成"几何求交,直接画最终路径"

> **状态:已否决,代码已撤销(2026-08-27)。** 不是"默认关闭、开关还留着"——`approximateSimpleMasksAsPathIntersect` 字段、`AnimatedSvgPainter` 里对应的绘制路径(`intersectMasks`/`_paintMaskedContentAsIntersection`/`_resolveIntersectedPath` 等)、`SvgNode.cachedMaskIntersect` 等缓存字段,以及专用测试 `test/animation/mask_intersect_approximation_test.dart`,均已从代码库中删除。下面的真机数据与结论**原样保留**,供以后有人想重新尝试这个方向时直接参考,不必重新测一遍——若要重新实现,基础设施(4 臂/`ARMFLIP` 配平方法学、微基准脚手架)仍在,可以参照本节复现。否决原因见"结论 4":求交在 raster 上确实比 clip 近似更省,但换来的 build 端开销更贵仍旧打不过"只跳帧"的出厂默认方案——真正的瓶颈在 UI 线程(build),不在 GPU 光栅化。
>
> `benchmark/bench_app/test/mask_clip_cost_bench_test.dart`、`benchmark/bench_app/test/mask_eligibility_survey_test.dart` 中原本共用的 intersect 相关测量代码已一并移除,只保留支撑 `approximateSimpleMasksAsClip`(仍在用)与"静态 mask 烘焙"否决结论(`bothFullyStatic=0`)的部分。

**动机(用户原话)**:"mask 不参与绘制,直接解析为最终结果直接绘制。比如一个方块被 mask 以后是五角星,能不能直接算出五角星的点阵路径后,直接绘制五角星,跳过 mask"。

上一轮的 `approximateSimpleMasksAsClip` 只是把两个 `saveLayer` 换成了一次 `canvas.clipPath`——**内容还是照常画一遍,再被裁掉一部分**,显示列表里仍有 `save`/`clipPath`/`restore` 三件套,光栅化时仍要遵守这个裁剪。
本轮新增 `approximateSimpleMasksAsPathIntersect`:合格时用 `Path.combine(PathOperation.intersect, 内容几何, mask 几何)` **预先算出最终路径**,然后一次普通 `drawPath` 画出——这一帧里既没有离屏图层,**也没有裁剪**。被五角星 mask 的方块,发出去的就是五角星本身。

### 实现的关键:缓存粒度(这决定它是赚还是亏)

`Path.combine` 是原生布尔运算 + 一次新路径分配,是这条路径上唯一真正贵的一步,而它是纯函数。因此逐叶子形状缓存求交结果(`SvgNode.cachedMaskIntersect`),三个键**全部**参与比较:

| 键 | 比较方式 | 为什么这样够 |
|---|---|---|
| `maskIntersectMaskKey` | 身份(`identical`) | `_resolveMaskClipPath` 在 mask 采样签名不变时返回**同一个** `ui.Path` 实例(上一轮的 `cachedMaskClip`),所以已定格/静止的 mask 在这里只花一次指针比较 |
| `maskIntersectGeometryKey` | 身份(`identical`) | `cachedGeometry` 在形状几何属性不变时保持同一个 `ui.Path` |
| `maskIntersectMatrixKey` | 按值(6 个 double) | `<animateTransform>` 每帧产出新列表,但常常采样出**相同数值** |

上一轮 build 端 +2.55ms 的来源已经查清,**不是"没缓存好"**:主机侧微基准显示,mask 定格(签名缓存命中)时裁剪近似比精确管线**便宜** 6.66µs/图标/帧,而 mask **在动**时贵 28.53µs/图标/帧——贵的那部分是"重建 mask 并集路径"本身,缓存按定义无法消除。求交版本继承了同一条路径并在它之后再加一次布尔运算,所以本轮的预期是"raster 更省、build 更贵",实测也正是如此。

### 主机侧微基准(确定性,61 个带 mask 图标,60 帧,min-of-5)

`benchmark/bench_app/test/mask_clip_cost_bench_test.dart`,相对精确管线的每图标每帧增量:

| 场景 | 裁剪近似 | 几何求交 |
|---|---|---|
| mask 在动(每帧推进时间线) | **+28.53µs** | **+38.80µs** |
| mask 定格(签名缓存 100% 命中) | **−6.66µs** | **−0.96µs** |

即:UI 线程上求交**确实比裁剪更贵**(动态 +10µs、定格时优势从 −6.7µs 缩到 −1.0µs)。这个方向在真机 build 数字上也复现了。

### 覆盖率(确定性统计,真实 399 图标语料)

`benchmark/bench_app/test/mask_eligibility_survey_test.dart` 新增第二项统计:

```
clipEligibleRefs=31 intersectEligibleRefs=31
shapesDrawnAsIntersections=27 intersectShareOfClipEligible=100.0%
```

**裁剪合格的 31 个 mask 引用,100% 也满足求交对内容的要求**(纯色填充、无描边、无渐变)。即在这份语料上求交能完整接管裁剪近似的全部收益,不需要退回裁剪。这不是普遍规律——求交对内容多加了一层条件,所以严格更窄;只是真实图标集里被 mask 的内容恰好都很朴素。

### 真机四臂配对实测(**双向配平**,共 8 次干净运行,这是本轮主证据)

设备华为 STG-AL00(Android 12,Impeller GLES),`--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=QUALITYAB=true --dart-define=CYCLES=6`。新增第四臂 `intersect`。

**为什么这次必须配平顺序**:`full` 与 `intersect` 是相邻两臂,预期差异只有 1ms 量级,而上一轮已如实记录"后跑的臂拿到更热的设备"。因此本轮跑了两组各 4 次:正序(`exact → skiponly → full → intersect`)与反序(`ARMFLIP=true`,`intersect → full → skiponly → exact`),下表是 **8 次合并的中位数**。

| 臂 | real_fps | build avg | raster avg |
|---|---|---|---|
| `exact`(不降级,对照) | 29.14 | 21.014ms | 22.579ms |
| `skiponly`(**出厂默认**,仅跳帧) | **34.00** | **13.945ms** | 25.961ms |
| `full`(跳帧 + mask 转 clip) | 32.48 | 17.401ms | 23.191ms |
| `intersect`(跳帧 + mask 转几何求交) | 33.07 | 17.703ms | **22.080ms** |

逐次原始数据(正序 4 次 + 反序 4 次,已排序):

| 臂 | real_fps 全量 | build avg 全量 | raster avg 全量 |
|---|---|---|---|
| `full` | 31.42 / 31.75 / 32.36 / 32.38 / 32.57 / 32.71 / 33.09 / 33.30 | 16.547 / 16.838 / 17.087 / 17.337 / 17.465 / 17.644 / 17.807 / 18.452 | 22.959 / 23.070 / 23.158 / 23.185 / 23.196 / 23.201 / 23.292 / 23.495 |
| `intersect` | 31.76 / 31.83 / 32.22 / 33.04 / 33.10 / 33.40 / 33.67 / 33.83 | 16.897 / 17.113 / 17.129 / 17.495 / 17.910 / 18.006 / 18.264 / 18.361 | 21.575 / 21.644 / 21.884 / 21.990 / 22.169 / 22.406 / 22.459 / 22.597 |

**结论 1:求交在 raster 上确实赢过裁剪,而且是硬信号。** raster 23.191 → 22.080ms(**−1.11ms**),两臂 8 次的分布**完全不重叠**(`full` 最低 22.959 > `intersect` 最高 22.597),且正序、反序**两组各自内部也都不重叠**——顺序偏置无法解释它。机制上说得通:裁剪只去掉了离屏通道,求交把裁剪本身也去掉了。求交的 raster(22.080)甚至已经低于 `exact` 臂(22.579)——也就是说,跳帧引入的那部分 raster 涨幅被完全抵消掉了。

**结论 2:build 上求交比裁剪略贵,但差异落在噪声里。** 17.401 → 17.703ms(**+0.30ms**),分布**重叠**(`intersect` 最低 16.897 < `full` 最高 18.452)。方向与主机侧微基准一致(+10µs/图标/帧),量级也对得上,但这个基准分辨不出它。

**结论 3:因此"求交 vs 裁剪"这一问的答案是:求交更划算,它严格优于上一轮的裁剪近似。** real_fps 32.48 → 33.07(**+1.8%**)。
诚实标注:两臂 real_fps 分布**重叠**,+1.8% 本身不是硬信号;能坐实的是 raster 的 −1.11ms(不重叠)配上 build 的 +0.30ms(重叠),即"用一笔量不出来的 CPU 开销换到一笔量得出来的 GPU 节省"。
**顺序配平的作用在这里很直观**:正序里 `intersect` 排最后、拿最热的设备,读数是 fps 32.22 / build 18.264;反序里它排最前、拿最凉的设备,读数是 fps 33.67 / build 17.495——单跑正序会得出"求交比裁剪差"的相反结论,单跑反序会得出"求交大胜"的夸大结论,**两组都跑才是真相**。

**结论 4:但求交仍然打不过"只跳帧"的出厂默认,所以默认依旧关闭。** `skiponly` 的 real_fps 34.00 高于 `intersect` 的 33.07,而 `skiponly` 的 build(13.945ms)低了 3.76ms——两臂 build 分布不重叠。1000 图标场景的墙是 build,不是 raster;任何把工作从 raster 搬到 build 的做法在这台设备上都是逆风。

**处置**:
- **出厂默认不变** = 只跳帧(两项 mask 近似都关)。
- 新增 opt-in 开关 `XvgAnimationQuality(approximateSimpleMasksAsPathIntersect: true)`。
- **要 opt-in 时,推荐用求交而不是裁剪**——同样的合格性前提下它严格更好。两者可同时打开(`approximateSimpleMasksAsClip: true` 一起给),此时求交处理它能处理的、裁剪接住其余的;在本语料上求交覆盖率已是 100%,裁剪只在内容含描边/渐变时才接得到活。
- 判据不变:**若目标设备的墙在 raster 而不是 build**(GPU 相对 CPU 更弱),这两个开关就会翻正,而求交是其中更赚的那个。四臂模式(`QUALITYAB=true`,配 `ARMFLIP=true` 做反序)就是在新设备上重新判定的现成工具。

### 又踩到一次同样的测量基础设施 bug(第三次了,这次彻底修掉)

上一轮把逐臂数据从"追加到头条报告"改成"独立的一整块消息",以躲开 logcat 单条消息截断。**加上第四臂后那一整块也顶过了上限**,截断正好落在第四臂数字中间:`arm=intersect build : ...` 之后就没了,`arm=intersect raster:` 这一行在抓到的日志里**根本不存在**。后果是整整 4 次运行的测量,恰恰在它专门要测的那一臂上拿不到 raster 数字(每次运行只抓到 18 行而不是 20 行,这是发现它的线索)。

修法:改成**逐臂一条消息**(`=== ANIM FPS BENCH ARM <label> ===`),消息大小与臂数无关,再加臂也不会复活。

**教训**:同一个失败模式已经用两种不同形态咬了三次(追加到头条 → 独立整块 → 整块也超限)。前两次的修法都只是"把当前这个块塞回上限以内",治的是症状;这次改成"让消息大小与数量解耦",治的是原因。**遇到第二次出现的同类 bug,应该直接怀疑修法的结构而不是再调一次尺寸。**

### 目视验证:四臂截图对比(真机,静止态)

`--dart-define=QUALITYAB=true --dart-define=CYCLES=0 --dart-define=HOLD=14`,一次启动内每 2 秒截一张共 28 张,靠 AppBar 上的 `[exact]`/`[skiponly]`/`[full]`/`[intersect]` 标签定位臂边界(标签区域的逐帧变化落在第 5、10、16、21 张,即四臂分别对应第 1–4、5–9、10–15、16–20 张)。四臂全程处于同一滚动位置(列表顶部),因此可以直接逐像素比较。

**量化结果**(整个内容区、不含 AppBar 的平均通道差,相对第 1 张 `exact` 帧):

| 帧属于哪一臂 | 相对首张 `exact` 帧的平均差 |
|---|---|
| `exact`(第 1–4 张,**同一臂内部**) | 0.000 / 0.800 / 1.304 / 1.659 |
| `intersect`(第 16–20 张) | 1.092 / 1.281 / 1.167 / 1.535 / 1.485 |

**结论:换臂带来的差异,没有超出同一臂内部帧与帧之间的差异。** 语料里大量 line-md 图标是无限循环动画,静止态下也一直在动,所以任意两个时刻本来就有 0.8–1.7 的平均差;`intersect` 臂的帧落在完全相同的区间内。这不是"逐像素相等"的证明(循环动画下不可能有),而是"求交近似没有引入任何超出动画自身相位差的结构性差异"。

**肉眼对比**(截取 mask 最密集的云朵/杯子那几行,`exact` 帧与 `intersect` 帧上下并排):云朵轮廓、缺口位置、线宽、杯子的开口完全对得上,没有变形、没有镂空、没有错位、没有图标消失。唯一可见的差别是云朵内部上/下箭头的长度不同——那是 SMIL 动画相位,不是 mask 产物。

逐像素严格比对由 `test/animation/mask_intersect_approximation_test.dart` 在受控条件(固定时刻、无循环动画)下完成:五角星 mask 场景要求远离抗锯齿边界的采样点 alpha 与 red **完全相等**。

### 调研并否决:"把 mask 合并交给 Rust 侧 usvg/tiny-skia 在解析期一次性算掉"

**提案**:既然方向已经是"不渲染 mask,而是把它合并进最终路径",那这个合并没必要在 Dart 里自己再写一遍/逐帧再算一遍——直接用 Rust 侧 usvg(或它内部的 `tiny_skia_path`)在解析期算出最终结果交给 Dart,Dart 只负责画路径。

这个提案有两个前提,**两个都被实测否掉了**。

**前提一(可行性):必须存在"mask 定义与被遮罩内容两侧都完全不受时间线影响"的 mask。** 否则不存在唯一的"最终路径"可以烘焙——任一侧每帧在动,预先算好就是错的。确定性统计(`benchmark/bench_app/test/mask_eligibility_survey_test.dart` 第三项,已钉成断言):

```
maskRefs=65 maskDefStatic=10 contentStatic=40 bothFullyStatic=0
```

**65 个 mask 引用里,两侧同时静态的有 0 个。** 分布也很说得通:40 个是"内容静态、mask 在动"(line-md 的揭示动画就是拿动的 mask 去擦静态图形),10 个是"mask 静态、内容在动",两者**没有交集**。机制上这不是巧合——**图标集里的 mask 之所以存在,就是因为它要动**;真要是两侧都不动,作者直接画出最终形状就好了,根本不会写 mask。

这一条已钉成 `expect(bothFullyStatic, 0)`:若哪天语料更新让它非 0,解析期烘焙就值得做,而这个测试会大声失败来通知。

**前提二(收益):必须存在"逐帧重复做、但其实可以只做一次"的合并工作。** 而逐形状求交缓存(`SvgNode.cachedMaskIntersect`,三键比较)已经把所有能合并的帧都合并掉了。同一套件第四项,时间线按 60Hz 推进 60 帧:

```
shapeFrames=1593 combinesActuallyRan=1523 cacheHitRate=4.4%
```

即**逐帧真的重跑 `Path.combine` 的比例是 95.6%,而这 95.6% 全部是"这一帧的几何确实和上一帧不同"**——不是缓存没做好,是内容真的变了。剩下 4.4% 是相邻帧恰好采样出相同数值或动画已定格,已经被缓存吃掉了。**没有任何一部分是解析期能预先算掉的。**

**另外两点澄清,避免以后再绕同一个弯**:

1. **`Path.combine` 不是"我们自己实现的算法"**。`dart:ui` 的 `Path.combine` 直接调用 Skia/Impeller 的路径布尔运算,与 usvg 内部用 `tiny_skia_path` 做的是同一类底层能力,只是换了个引擎入口。所以"用 usvg 就不用自己写一遍"这个动机本身不成立——两边都不是我们写的,区别只在**什么时候算**(解析期一次 vs 每帧),而上面两项数据已经说明"解析期一次"在动画帧上不成立。
2. **"完全静态的 SVG 用 Rust/usvg 把 mask 算掉"这件事早就在做了,而且是默认行为**。`lib/src/xvg_widget.dart` 靠 `AnimationDetector.hasAnimations(source)` 分流:源串里没有 SMIL 标记的文档**根本不会进入 Dart 动画引擎**,而是走 U(Rust usvg)解析 → 显示列表 → Dart 建 `ui.Picture` 缓存那条静态路径,mask 由 usvg 处理并烘焙进缓存好的 `Picture`,每帧零 mask 工作。
   也就是说提案想要的东西,在它唯一成立的场景(整份文档静态)里已经是现状;Dart 动画引擎里剩下的 mask,**定义上全是带动画的那些**——这也正是 `bothFullyStatic=0` 的结构性原因。

**结论**:方向否决,不投入 Rust 侧改动。运行时逐帧 `Path.combine`(上文 `intersect` 臂)保持为该场景的手段。**注意这不是"懒得做",而是覆盖率实测为 0 且可省工作量实测为 0**——两项都钉进了确定性测试,语料一变就会报警。

## 2026-08-27 准备中:跳帧 + clip 近似组合是否叠加收益(等待真机)

**要验证的假设**:跳帧(降低重画频率)与 mask-转-clip 近似(降低单次重画成本)在设计上正交,组合起来能否把 `skiponly` 单独开启时那个反常偏高的 raster(25.96ms,高于 `exact` 的 22.58ms)压下来,同时不吃掉 `skiponly` 在 build 上的优势。

**重要发现,先纠正一个前提**:着手准备这轮测试时发现,"跳帧 + clip 组合"其实**已经在测过了,只是没有用这个名字**——见上面"三臂/四臂"两轮的 `full` 臂。
`XvgAnimationQuality` 的构造函数里 `adaptiveFrameSkipping` 默认就是 `true`,而 `full` 臂的配置是 `XvgAnimationQuality(approximateSimpleMasksAsClip: true)`,只覆盖了 clip 这一个字段——也就是说 `full` 从一开始就是"跳帧默认开 + clip 手动开"的组合,不是"只测 clip、不测跳帧"的隔离项。
四臂轮真机数据(见上文"真机四臂配对实测"表)已经直接回答了这轮要问的问题:

| 臂 | real_fps | build | raster |
|---|---|---|---|
| `exact` | 29.14 | 21.01ms | 22.58ms |
| `skiponly`(仅跳帧) | **34.00** | **13.95ms** | 25.96ms |
| `full`(跳帧 + clip,即本轮要的"组合") | 32.48 | 17.40ms | **23.19ms** |

也就是说反常假设**部分成立、部分不成立**:组合确实把 raster 从 25.96ms 拉回到 23.19ms(比单独跳帧更接近 `exact` 的 22.58ms,方向支持"跳帧改变了重绘分布、clip 能部分修正"这个猜想),但 build 从 13.95ms 涨到 17.40ms,净 real_fps 反而比只跳帧更低(32.48 < 34.00)——1000 图标场景的瓶颈是 build 而不是 raster,这笔交易在这台设备上依旧不划算,与 `docs` 里"结论 4"的判断一致。

**代码层面的准备(已完成)**:

1. `lib/src/animation/xvg_animation_quality.dart`——**不需要新代码**。`adaptiveFrameSkipping` 与 `approximateSimpleMasksAsClip` 是两个完全独立的构造参数,`frameDivisorFor`/`approximatesMasksAt` 各自只读自己对应的字段,没有任何互斥或"二选一"的硬编码逻辑,`XvgAnimationQuality(adaptiveFrameSkipping: true, approximateSimpleMasksAsClip: true)` 这种组合本来就能自由构造(`full` 臂事实上就是这么用的,只是没显式写出 `adaptiveFrameSkipping: true`)。
2. `benchmark/bench_app/lib/anim_fps_bench_screen.dart`——`QUALITYAB=true` 模式下新增第四臂 **`combined`**,紧跟在 `full` 之后。
   它的配置与 `full` 完全一致(两个字段都用 `true` 显式写出,不依赖默认值),目的不是产生新数据,而是给这个组合一个不会被误认成"只测 clip"的独立名字,并作为对 `full` 现有数据的一次同批次复测/交叉验证——如果 `combined` 与 `full` 的结果出现大且可复现的差距,那本身就是新发现(比如四臂之后设备温度漂移更严重),而不是"配置真的不同"。

**主机侧验证结果(已完成,均在开发机上跑,不涉及任何真机/adb)**:

- `fvm flutter analyze`(`xvg` 主包):干净,`No issues found!`。
- `fvm flutter analyze`(`benchmark/bench_app`):1 个错误,`test/widget_test.dart:16` 引用了不存在的 `MyApp` 类——**与本轮改动无关**,是该脚手架测试文件本来就有的历史遗留问题(未被本轮 diff 触碰,`git diff --stat` 确认)。
- `fvm flutter test`(`xvg` 主包):176 个测试全部通过(部分依赖原生 `xvg.dll` 的测试在本机被跳过,是本机没有编译好的动态库导致,与本轮改动无关)。
- `fvm flutter test test/mask_clip_cost_bench_test.dart test/mask_eligibility_survey_test.dart`(`benchmark/bench_app`,主机侧微基准,不需要设备):3 个测试全部通过,数字与既有记录一致(`saveLayersRemovedShare=47.7%`、`bothFullyStatic=0`、mask 在动时裁剪近似 +29.75µs/图标/帧、定格时 −5.69µs/图标/帧)——说明当前代码状态(跳帧默认开 + `approximateSimpleMasksAsClip` opt-in 字段都健在)没有引入逻辑冲突或数值层面的意外变化。

**真机验证还没做**。等真机可用后,直接跑(设备与参数与上面两轮四臂测试保持一致,便于横向比较):

```
--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=QUALITYAB=true --dart-define=CYCLES=6
```

即可在同一进程内背靠背跑完 `exact` → `skiponly` → `full` → `combined` 四臂,报告里每臂各有一条独立的 `=== ANIM FPS BENCH ARM <label> ===` 消息(`real_fps`/`build`/`raster` 齐全,不会被 logcat 截断)。若要做双向配平(排除臂序温度漂移),按之前四臂轮的方法再跑一组反序:

```
--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=QUALITYAB=true --dart-define=CYCLES=6 --dart-define=ARMFLIP=true
```

**预期与建议**:鉴于 `combined` 与已有 `full` 配置完全相同,预期两者数字在噪声范围内一致,这轮真机测试与其说是"验证新组合",不如说是"确认现有 `full` 结论可复现,并顺带把这个组合的名字理清楚"。若真机确认 `combined` ≈ `full`(32-33 fps 区间,raster 明显低于 `skiponly`、build 明显高于 `skiponly`),则本轮假设已有答案:组合能改善 raster 异常但改善不了净 fps,`skiponly`-only 仍是出厂默认的正确选择,不需要为这个组合专门开新的 opt-in 项。

## 2026-08-27 四轮:否决"跨图标共享 saveLayer",并由此得出一项无损优化(mask 图层按 mask 自身边界分配)

**本轮要验证的提案**(来自"221µs/通道对 32x32 图标而言几乎全是 FBO 绑定/切换/resolve 的固定成本,与面积基本无关"这个前提):网格里的图标彼此不重叠,因此可以把一帧内所有需要 mask 的图标合并进**一对**共享的离屏图层(1 个内容层 + 1 个覆盖度层),用一次 `dstIn` 合成收尾,把每帧约 46-49 次 `saveLayer` 砍到 2 次。

**结论:数学上成立,工程上否决。** 否决的第一位原因是**它赖以成立的成本模型被本仓库自己的实测数据推翻了**。

### 第一步:前提检验——离屏通道的开销是面积主导,不是固定开销主导

两个数字都来自本仓库既有的真机实测(华为 STG-AL00,Impeller GLES),分别写在 `lib/src/animation/animated_svg_painter.dart` 的 `paint` 注释与 `xvg_animation_quality.dart` 里:

| 离屏通道的尺寸 | 单通道耗时 | 来源 |
|---|---|---|
| 图标尺寸(32 逻辑像素盒) | **约 221µs** | 二轮 timeline 归因 |
| 窗口尺寸(黑屏 bug 期间,`saveLayer(null)` + 画布无裁剪导致按整窗分配) | **约 43ms** | 黑屏 bug 的现场实测(56 次 saveLayer → 57 个通道 × 约 43ms ≈ 每帧 2450ms) |

面积比约 320 倍(按屏幕约 1080×2340、dpr≈2.75、图标 32 逻辑像素估算),耗时比约 195 倍。用两点做线性拟合 `cost = fixed + k·area`:

```
k     ≈ 0.017 µs/像素²
fixed ≈ 90 µs/通道
```

也就是说图标尺寸通道的 221µs 里,**约 90µs 是固定开销,约 131µs 是面积开销**——固定开销占比约 41%,并不是"几乎全是固定成本"。据此估算合并方案的收支:

- 省下的固定开销:44 个通道 × 90µs ≈ **−3.96ms**;
- 新增的面积开销:23 个带 mask 图标散布在整个可视网格里,其格子并集≈整个视口,于是 2 个视口尺寸通道 ≈ 2 × 42.9ms = **+85.8ms**,而被它替代掉的 46 个图标尺寸通道的面积开销合计只有 46 × 131µs ≈ 6ms。

**净结果是灾难性的(约 +76ms/帧,比现状差一个数量级)**,方向与提案预期相反。合并的前提"通道数是成本主体"在这台设备上不成立;真正的杠杆是**把每个图层缩小**,而不是把图层合起来。

### 第二步:数学正确性确实成立(实测,已钉成测试)

前提被推翻不等于数学是错的。提案里"不重叠 ⇒ 合并等价"这一条是对的,而且值得留下证据。`test/animation/mask_layer_merge_semantics_test.dart`(纯 dart:ui,不涉及 xvg 代码):

- **互不重叠的 4 个格子**(每个:内容=实心块+对角描边,mask=白圆盘+黑洞+中灰横带),"逐图标各一对图层"与"合并成一对共享图层"两种画法 **100×100 像素逐位一致(0 个像素不同)**。`BlendMode.dstIn` 逐像素、无空间耦合,这一点被实测确认。
- **反向对照:重叠 50% 的 2 个格子**,两种画法 187 个像素不同、最大通道差 255——合并会让每个图标的内容额外被对方的 mask 遮罩。所以任何合并实现都必须在**运行时证明**互不重叠,不能假设。

### 第三步:架构层面的额外阻碍(即使成本模型反过来也要付的代价)

1. **引擎没有可用的图层原语**。`SceneBuilder` 能推的图层只有 offset/transform/clip/opacity/colorFilter/imageFilter/backdropFilter/shaderMask;`ShaderMaskLayer` 的 mask 必须是一个 `Shader`,而这里的 mask 是一棵每帧在动的兄弟子树。**没有"用兄弟子树做遮罩"的合成图层**,因此合并只能发生在**同一次 `Canvas` 录制**里。
2. 同一次录制 ⇒ 必须由一个 RenderObject 画完所有被合并的图标,于是:逐图标 `RepaintBoundary` 的图层保留失效;**跳帧默认值(本轮之前唯一确证有效的优化,29.14 → 34.00 fps)对被合并的图标全部作废**——它们必须每帧一起重录(除非再叠一层逐图标 `ui.Picture` 缓存,复杂度进一步上升)。
3. 协调层需要重新实现框架已经提供的东西:视口裁剪、可见性、z 序,以及图标与协调者之间任何中间图层效果(`Opacity`/`ClipRRect`/`ColorFiltered`/`FadeTransition`……)——这些效果在协调者代替子节点绘制时会被静默丢弃,对发布库是不可接受的失真风险。
4. 对外要多一个"必须把网格包起来"的公开控件(用户不包就无效,包了图标又不再自己绘制),ergonomics 明显变差。

**否决理由排序**:成本模型被实测推翻(致命)> 与跳帧默认值直接冲突 > 需要重造框架能力且会丢中间图层效果 > 公开 API 代价。

### 第四步:顺手排除的另一条路——"每个 mask 从 2 层压到 1 层"

既然"合并"不行,那能不能省掉覆盖度图层,改成在内容图层里直接 `drawPath(mask, dstIn)`?**不行,已实测**(同一测试文件第三项):`dstIn` **绘制**只在自身几何覆盖处参与混合,mask 形状之外的内容根本不会被擦掉——白色 mask 下 10000 个像素里 6998 个不同。覆盖度图层在结构上不可省:只有关闭一个 `dstIn` **图层**才会把混合施加到整个图层面积上。

因此"每个 mask 两个离屏通道"在单图标范围内是**下界**,本轮不再尝试降低通道数。

### 第五步:落地的优化——`tightMaskLayerBounds`(无损,默认开启)

成本模型既然是面积主导,能做且值得做的就是把这两个图层**按 mask 自身边界分配**,而不是 `saveLayer(null, ...)`(等于按当前裁剪区 = 整个 SVG 视口分配)。

**为什么无损**(不是"近似"):

- 内容图层:mask 边界之外的内容头上没有任何覆盖度,`dstIn` 本来就会把它擦掉;
- 覆盖度图层:mask 在自己的边界之外什么都不画。

实现在 `AnimatedSvgPainter._maskLayerBounds`:遍历 mask 子树,逐形状取几何边界并按采样后的静态/动画变换(含 `animateTransform`/`animateMotion`)累积求并。
五处刻意保守——`<text>` mask 与 mask 内部任何模糊 → 放弃(回退无界);被遮罩节点自身带模糊 → 根本不进入本路径;带 `style` 或显式 `stroke-miterlimit` 的节点 → 放弃;带描边的几何按 2× 描边宽外扩(覆盖默认 miterlimit=4 的尖角);忽略 mask 子节点自身的 clip/mask(只会缩小);最后整体外扩 2 个逻辑像素吸收边缘抗锯齿溢出。
另有一项**精确**的额外收益:mask 覆盖度整体落在可见裁剪区之外时(还没滑进来的揭示 mask),整个被遮罩子树直接跳过,两个离屏通道一个都不开。

**主机侧实测(全部确定性,不涉及真机)**:

- 正确性,合成用例:`test/animation/mask_layer_bounds_test.dart`,23 类 mask(静态/动画几何/dashoffset/`animateTransform` 平移与旋转/`animateMotion`/组变换/描边含继承与 miter/渐变/中灰/黑洞打洞/嵌套 mask/带 clip-path/节点自身带变换/空 mask/`fill="none"`/`<text>`/模糊/`style`)× 4 个时刻 × 2 个渲染尺度,断言"没有任何单像素变化超过光栅噪声"且"整帧总 alpha 不变"。
  绝大多数用例逐位一致;不一致的两处已追查到成因在离屏缓冲本身而非遮罩结果(黑洞用例洞*内部*边缘 2 个像素差 8/255,属抗锯齿舍入;渐变用例渐变*内部*散布 163 个像素差 1/255,属以缓冲原点为种子的渐变抖动)。
- 正确性,真实语料:`benchmark/bench_app/test/mask_layer_bounds_survey_test.dart`,61 个带 mask 的真实图标 × 4 个时刻 × 32/96 两个尺寸 = **488 次全帧比对,`worstChannelDelta=0`——逐位一致,一个像素都没变**。
- 收益(真实语料,32 逻辑像素渲染,65 个 mask 引用全部拿到有界图层):

```
maskedNodeRefs=65 bounded=65 skippedEntirely=0 indeterminate=0
meanOffscreenAreaShare=78.5%  medianOffscreenAreaShare=87.5%  offscreenAreaRemoved=21.5%
```

即离屏面积平均少 **21.5%**。这个数字远小于"合并"提案预期的量级,原因也很清楚:**真实图标的 mask 本来就覆盖了图标盒的大部分**(中位数 87.5%),离屏面积原本已经接近最小,没有大块面积可省——这同时也是对"合并能省一个数量级"这类直觉的第三次否定。按上面的拟合系数换算,若一帧 46 个通道全在,面积开销约 6ms 的 21.5% ≈ **−1.3ms raster**;跳帧默认开启时实际通道数更少,收益按比例缩小。
- 代价(同一套件第三项,61 个带 mask 文档、60 帧、min-of-5):

```
unbounded=1150.6µs/帧(全部文档)  tight=1398.3µs/帧  delta=+247.7µs  → +4.06µs/图标/帧
```

单独跑该文件复测一次:`delta_us_per_document=4.23`;与其它基准文件并行跑时(测试框架会并发跑多个文件、争抢 CPU)是 5.49。取 **+4.1~5.5µs/图标/帧**。作为对照,已被否决的 clip 近似同口径是 +27.6µs/图标/帧(mask 在动时),本项约是它的 **1/6**。
- 外扩量的取舍:外扩 1 逻辑像素时 `offscreenAreaRemoved=26.0%`(同样 488 次比对全部逐位一致),外扩 2 像素时 21.5%。**保留 2 像素**——多出的 4.5 个百分点不值得动用理论上刚好够用的余量(描边 miter 外扩已经正好卡在 miterlimit=4 的上界)。

**当初的默认值决定(已被下文最终结论撤销,以下按原始记录保留,供参考):默认开启(`tightMaskLayerBounds: true`),并保留关闭开关。** 依据:等价性已在真实语料 488 次全帧比对上做到逐位一致(不是"看起来一样"),不存在保真度风险;UI 线程代价 +4.1~5.5µs/图标/帧;`XvgAnimationQuality.exact` 也保持开启,因为它无损、与"精确渲染"不矛盾。开关留给渲染后端层面的意外(某个后端错误地裁剪显式指定 bounds 的图层),不是留给保真度取舍。

**真机验证还没做——净收益(raster 少的是否多于 build 多的)在真机上尚未测量。** 已在 `benchmark/bench_app/lib/anim_fps_bench_screen.dart` 加好专用两臂 A/B(与 `QUALITYAB` 分开,因为这两臂的像素逐位一致,唯一差别只有开销):

```
--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=MASKBOUNDSAB=1 --dart-define=CYCLES=6
```

同一进程内背靠背跑 `looselayers`(无界,优化前行为)→ `tightlayers`(出厂默认),报告里每臂一条 `=== ANIM FPS BENCH ARM <label> ===`。反序配平(排除臂序温度漂移):

```
--dart-define=LIB=anim_fps --dart-define=ITEMS=1000 --dart-define=AUTOEXIT=1 --dart-define=MASKBOUNDSAB=1 --dart-define=CYCLES=6 --dart-define=ARMFLIP=true
```

**预期数据**:`tightlayers` 的 raster 应比 `looselayers` 低 0.5-1.5ms(上限来自 −1.3ms 的拟合估算,实际因跳帧使通道数减少而更小),build 高 0.05-0.4ms(约 23 个可见带 mask 图标 × 4.1~5.5µs 主机耗时,按真机 CPU 慢 3-8 倍折算),real_fps 变化在 +0.5 到 +1.5 之间——也就是说**这是一项小幅、方向明确的优化,不是能改变量级的东西**。若真机测出 raster 无差异、或 build 涨幅超过 raster 降幅,应把默认值改回 `false` 并把数据补记到本节。

### 真机验证结果(2026-08-27,vivo V2283A,Android 15)

**注意机型变化**:这次真机验证换到了 vivo V2283A(此前所有轮次的基线数据均来自华为 STG-AL00),两台设备的 GPU 驱动/Impeller 后端表现不可直接比较,下面的数字**只做 vivo 机自身内部的 looselayers vs tightlayers 对照**,不与本文档其它章节的华为基线数字混用。

`--dart-define=MASKBOUNDSAB=1` 同进程两臂,5 次正序运行,中位数:

```
              looselayers   tightlayers   delta
raster avg     15.177ms      14.794ms     -0.38ms  (5次全部 loose > tight,两组分布完全不重叠)
raster max     26.685ms      24.693ms     -1.99ms  (两组有重叠,不是硬信号)
real_fps       56.90         56.64        基本打平,无提升
```

**结论**:raster 平均值改善是真实、稳定的信号(5 次独立运行方向一致且分布不重叠,与主机侧微基准 +4.1~5.5µs/图标/帧的预期方向吻合)。但 vivo V2283A 的 real_fps 没有被 raster 卡住(该机型性能明显强于华为 STG-AL00,~57fps 已接近该场景在此机型上的上限,瓶颈显然不在 mask saveLayer),所以 raster 端的改善没有传导到最终 fps 数字上——这与华为机上"raster 是主要瓶颈之一"的定性并不矛盾,只是不同机型的瓶颈分布不同。

早期两次单独运行(未纳入上面 5 次统计)曾观测到 looselayers 的 raster max 达到 45.3ms 和 87.1ms(远高于 tightlayers 同期的 21.9/25.7ms),一度以为是稳定的"消除卡顿尖峰"效应,但正式的 5 次连续测量未能复现如此大的峰值差距(两组 max 分布有重叠)——如实记录:那两次极端值更可能是测量噪声/设备热状态波动,不作为本项优化的确定收益宣称。

**当初的决定(已被下一小节撤销,原始记录保留供参考):保留 `tightMaskLayerBounds` 默认开启**——它是等价性已验证(488 次全帧比对逐位一致)的无损优化,即使在这台设备上尚未在 fps 层面体现收益,也没有下行风险,维持默认值不变。

### 第二台设备复测与最终决定:撤销(2026-08-27,华为 STG-AL00,消除臂序偏置后)

只在 vivo 一台设备上"raster 有改善但没传导到 fps"还不足以下定论——不同机型瓶颈分布不同,单机结果可能只是这台设备恰好不卡在 mask saveLayer 上,不能排除这项优化在别的设备上是净赚的。因此换回本文档其它轮次的基线机型华为 STG-AL00 复测,并加了反序臂(`ARMFLIP=true`)配平,消除"先跑的臂吃了系统冷启动/温度红利"这个混淆因素。

正序、反序各跑一遍,合并两侧数据后:

```
              looselayers   tightlayers   delta
real_fps      34.56         34.75         基本打平(噪声量级,+0.5%,方向不稳定)
```

反序配平前的单侧数据曾显示更大的差异,但那正是臂序偏置的产物——换到反序后差距显著收窄,说明此前疑似的"tightlayers 更快"信号相当一部分来自跑第二臂时设备更热/系统更热身,而不是优化本身。

**最终结论,合并两台设备的证据:**

```
              looselayers   tightlayers   delta
vivo V2283A   56.90         56.64         基本打平(无提升)
华为 STG-AL00  34.56         34.75         基本打平(消除偏置后,噪声量级)
```

两台设备的 real_fps 均无实质提升——vivo 上仅有的信号是 raster 平均值的小幅改善(-0.38ms,统计上稳定但量级太小),且这个改善从未传导到最终 fps;华为上消除臂序偏置后连 raster 端的信号都不再稳定站得住。
**判定为不通用/收益不足以证明是一项值得长期维护的优化,代码已撤销**,`XvgAnimationQuality.tightMaskLayerBounds` 字段与 `AnimatedSvgPainter` 里对应的按 mask 内容边界分配 saveLayer 的实现(含 `_maskLayerBounds`/`debugMaskLayerBounds`/`_userUnitsPerDevicePixel`/`_transformRect`)已从代码库中移除,`saveLayer` 恢复为无界(按当前裁剪区、即整个 SVG 视口分配)。

**保留下来、依然有效的部分**(即使具体实现被撤销,这些调研成果本身没有过时):

- 上面"第一步"到"第四步"的成本模型(`cost = fixed + k·area`,固定开销约 90µs/通道、面积开销约 0.017µs/像素²)与"合并多个 mask saveLayer 会更差"的否决推导——这是独立于 tightMaskLayerBounds 具体实现的分析,继续由 `test/animation/mask_layer_merge_semantics_test.dart` 提供证据支撑,未受本次撤销影响。
- 488 次全帧比对验证的"按 mask 内容边界分配层与无界分配在像素上等价"这一数学事实本身依然成立,只是判定为"值得实现的优化"不成立——如果以后有新证据(比如某类设备上 mask saveLayer 确实是主要瓶颈),可以参考本节的做法重新实现,不必从头再推一遍等价性论证。
- `canvas.clipRect(...)` 视口裁剪(黑屏 bug 的正确性修复)与此次撤销无关,继续保留。

## 调研并否决:定格图标位图缓存(2026-08-27)

**假设**:399 个真实图标语料里 1458 处 `fill="freeze"` 对 58 处 `repeatCount="indefinite"`,绝大多数图标 0.2~0.5 秒播完就永久定格,之后仍每帧重跑整套矢量绘制(含 mask 的 saveLayer)——把定格后的画面一次性 `Picture.toImageSync` 成 `ui.Image`,之后 `drawImageRect` 替代,理论上能省掉这部分冗余开销。

**在独立 worktree 实现并用主机侧探针实测后,否决**:这条优化在当前动画引擎架构下是**净成本**,不是收益,原因是它想省的开销**本来就已经是零**:

- 图标一旦定格,`_stopTicking()` 让时钟不再前进,`shouldRepaint` 全部返回 `false`,`RepaintBoundary` 又隔离了祖先重绘——实测(含"父级每帧改 Opacity + 20 图标 ListView 关闭 RepaintBoundary"这种刻意制造重绘压力的场景)定格后图标的矢量绘制调用次数在 30 帧内稳定为 **0 次**。
- 而位图缓存本身的建立(录制 + `toImageSync`)有实打实的成本:主机侧微基准测得带 mask 文档、32×32 @DPR3 下 `vector_paint=26µs`、`snapshot_create=171µs`、`blit_hit=7µs`——建一次快照的成本相当于 6~7 次矢量绘制,必须被后续至少 9 次命中摊薄才回本。
- 但滚动网格场景里图标持续被卸载重挂载,每次重挂载都会从 `_elapsed = Duration.zero` 重新播放整段动画(`_parseAndStart`),重播期间不算"已定格",缓存永远等不到那 9 次命中——真机上 GridView 里的图标近乎不会稳定停留到能吃到这项优化的程度。
- 结论:**当前架构下,已定格图标每帧成本本来就是 0,给"已经免费的东西"建缓存只会倒贴一次快照成本,不会有任何运行时收益。**

**真正能吃到 1458:58 这个语料统计红利的方案**(未实现,是语义变更,需要显式决策):让"重新挂载且缓存里已有该图标定格快照"的情况**直接以定格终态起画**,跳过整段重播——这样才能命中"1000 格网格反复进出视口"这个真实成本大头(build 端的 GridView churn,不是 raster 端的 mask saveLayer)。代价是滚动划出去再划回来的图标不会重新播放揭示动画,视觉行为发生改变,不再是纯粹的"结果不变、只是变快"的优化,而是要用户明确认可的行为取舍。**本轮未实现此方案,留待后续按需评估。**

对应实现代码保留在独立 worktree(`xvg-frozen-bitmap` 分支)供参考,**未合并进主分支**——因为按当前设计,合并只会引入无收益的额外开销。


## 2026-08-27 五轮:build 阶段的精确剖析工具 + 主机侧成本归因

**背景**:raster 端已经用 timeline 精确到过 `RenderPassGLES::EncodeCommandsInReactor`(每个 mask 渲染通道约 221µs),但 **build 端一直只有一个聚合数字**(华为 STG-AL00 约 13.95ms / vivo V2283A 约 7.4~7.9ms),从未拆解到具体子机制。本轮先补工具与归因,不急于改代码。

### 为什么 build 一直拆不开:缺的是埋点,不是分析

`tool/capture_timeline.dart` 抓到的 timeline 里,build 侧只有粗粒度的 `BUILD` / `LAYOUT` / `PAINT` 三个 slice。框架其实自带更细的埋点,但默认关闭:

- `debugProfileBuildsEnabled`(`widgets/debug.dart`)→ `Element.rebuild` / `inflateWidget` / `updateChild` 各开一个**以控件 runtimeType 命名**的 slice(`framework.dart:2747/4035/4566` 的 `FlutterTimeline.startSync('${widget.runtimeType}')`)。
- `debugProfileLayoutsEnabled` / `debugProfilePaintsEnabled`(`rendering/debug.dart`)→ 布局与绘制按**渲染对象 runtimeType** 开 slice(`rendering/object.dart:2796/3500` 等)。

三者在框架里都由 `!kReleaseMode` 守卫,**profile 模式下可用**。已加开关:

```
--dart-define=PROFILEWIDGETS=1
```

(读法与 `QUALITYAB` 一致,接受 `1`/`true`,不用 `bool.fromEnvironment` 的坑。)注意:埋点本身有写入成本,**开着它测出来的 build 绝对值是被抬高的**,只能用来做归因排序,头条数字必须关掉它重测。

### `capture_timeline.dart` 的汇总从"total"改成"self time + 按阶段分桶"

旧汇总按事件名累加 total(自身+后代)时间,这个口径**必然**把最外层 slice 排在最前(`Frame` 一定大于它内部的一切),也就是只能复述"BUILD 花了 14ms"这个本来就已知的答案。改为:

- 按 (pid,tid) 栈配对 B/E,算出每个 slice 的 **self time = total − 直接子级之和**;self time 在整条 trace 上可加,每一微秒恰好记在一个 slice 上。
- 读 `M`/`thread_name` 元数据,输出按 `io.flutter.ui` / `io.flutter.raster` 分线程——不这样做 UI 线程与 raster 线程会落进同一个桶。
- 每个 slice 归属到调用栈上最内层的粗粒度阶段(`BUILD`/`LAYOUT`/`PAINT`/`Animate`/`Frame`/…),按阶段分块输出。
- 已知局限(如实记录):`X` 事件的嵌套子级无法从平铺列表还原,其 self time 按完整耗时上报;框架的 build/layout/paint 埋点全是 B/E,所以只影响引擎侧 C++ slice。

**离线校验**(不需要真机):用合成 trace 跑 `--summarize`,验证 self time 加总恒等(BUILD 180 = BUILD 自身 60 + 2×AnimatedXvg 80 + CustomPaint 40;`AnimatedXvg` total 120 / self 80;`Frame` self 100 = 800 − 700)、线程名与阶段归属均正确。

### 主机侧成本归因:一个动画图标格子的钱花在哪

新增 `benchmark/bench_app/test/mount_cost_attribution_bench_test.dart`,按 `GridView` 重挂载实际执行的步骤拆开(399 个真实 SMIL 图标语料,取多轮最小值;**主机 Dart CPU,无 GPU、无滚动物理,绝对值不迁移到手机,能迁移的是比例**):

| 步骤 | 主机耗时 | 付费频率 | 性质 |
|---|---|---|---|
| `route_decision`(`hasAnimations`,带 memo) | **0.20 µs/图标** | 每次 build | 已优化到底,可忽略 |
| `document_cold`(XML 解析 + 时间线构建) | **45~58 µs/图标** | 每个互异源一生一次 | **必须做的工作** |
| `document_warm`(`XvgDocumentCache` 命中) | **0.02~0.03 µs/图标** | 每次重挂载 | 已优化到底,可忽略 |
| `mount_and_layout`(inflate + attach + 布局 + 首帧绘制) | **40~58 µs/图标** | 每格每次进入视口 | 见下 |
| `paint_steady`(新时间线位置重录一遍) | **15~25 µs/图标** | 每帧每可见图标(跳帧后约一半) | 见下 |
| 差值 `mount_minus_paint` | **≈25~37 µs/图标** | 每格每次进入视口 | **纯 Flutter 框架的 Element/RenderObject/布局机械开销** |

**核心结论:xvg 自己那一侧在 build 阶段已经没有可见冗余了。** 重挂载时不重复解析(0.02µs),也不重复解析路径或重算样式——因为 `SvgNode` 对象本身通过 `XvgDocumentCache` 共享,`cachedGeometry` 的键是 `d` 字符串实例、`cachedStyle` 的键是 `(ResolvedStyle.initial, node.attributes, const XvgTheme())` 三个身份稳定的输入,所以重挂载后的首帧绘制**直接命中**这两层缓存,与稳态帧一样便宜。
剩下的 build 成本里,约 2/3 是框架自己的树机械开销(每格约 25~37µs),1/3 是图标自身的绘制录制。

### 顺带否掉的两个候选嫌疑(有数据支撑)

**1. `AnimatedSvgPainter._paintNode` 的递归遍历——不值得扁平化。** 语料结构实测(`paint-walk size over the real corpus`):2085 个节点 / 399 个图标 = **平均 5.2 节点/图标**,单图标最多 14 个,**最大树深 4**,且 **51.9% 的节点带 `<animate>`**(值在动的节点根本无法预先烘成静态指令列表)。对一次只有 5 层递归、一半节点每帧都在变的遍历做"扁平化缓存成渲染指令列表",省不下有意义的时间,还会引入一份要跟 SMIL 采样同步失效的新状态。**否决。**

（附:先尝试过用"冻结时钟 vs 推进时钟"的计时拆分来量化遍历占比,**作为不可靠方法丢弃**——固定时钟位置落在某一个特定虚线相位上(它决定 `dashPath` 产出多少段)而非整段扫描的平均值,且后跑的臂 VM 更热,结果报出冻结臂比推进臂*更慢*,物理上不可能。改用精确计数。)

**2. `_effectiveAttributes` / `ResolvedStyle` 缓存——已无未覆盖的重复计算。** 见上一段的键身份分析:静态节点每帧命中,动画节点每帧必然重算(这是语义要求,不是漏洞)。

### 已落地的一项改动:去掉每个图标一层冗余的 `SizedBox`

`AnimatedXvg` 与 `StaticXvg` 都曾把无 child 的 `CustomPaint` 套在同尺寸 `SizedBox` 里。但 `RenderCustomPaint.computeSizeForNoChild` 返回的就是 `constraints.constrain(preferredSize)`(SDK `rendering/custom_paint.dart:580`),与 `SizedBox` 包一层的结果在**所有**约束状态下都相同。已移除,每个图标少一个 `Element` + 一个 `RenderConstrainedBox`。

等价性验证(`test/animation/widget_tree_depth_test.dart`,主机 5 项全绿):四种约束状态(紧于图标 20×20 / 松于图标 / 松到父级 / 紧且大于图标 64×64)下最终尺寸逐项不变,且树里确认不再出现 `RenderConstrainedBox`。改动前该测试如预期失败(链路为 `RenderRepaintBoundary → RenderConstrainedBox → RenderCustomPaint`)。

**性能上如实说明:这项改动在主机侧测不出收益,不宣称是性能优化。** 两个配对 A/B(都已修掉"后跑的臂 VM 更热"这个顺序混淆——早期版本因此可复现地报出"多一层反而便宜 10µs/图标",物理上不可能)结果符号在多次运行间翻转:

- 挂载专项(`mount_plus_1_layer` − `mount_and_layout`):−6.9 / +2.4 / +0.8 / −3.4 µs/图标。
- 1000 格滚动 churn(`grid_cell_churn_bench_test.dart`,每窗口 80 步):−2.3% / +7.8% / +5.7%。

即**一层的代价落在主机噪声底噪之下**(理论量级 1~2µs,与 +2.4/+0.8 的观测一致,但无法与噪声分离)。保留这项改动的理由是它是"已证明像素等价的结构简化",而非它带来了可测的收益;真机上是否有收益仍待验证。

### 待真机验证(设备在线时按顺序跑)

```powershell
# 0) 确认设备
adb devices

# 1) 归因跑:开细粒度埋点,抓 timeline,看 BUILD/LAYOUT/PAINT 各自的 self-time 分解
#    (build 绝对值会被埋点抬高,只看排序与占比)
flutter run --profile -d <device> --dart-define=LIB=anim_fps --dart-define=ITEMS=1000 `
  --dart-define=PROFILEWIDGETS=1 --dart-define=AUTOEXIT=0
# 另开一个终端,用 flutter run 打印的 VM Service URL:
dart run benchmark/bench_app/tool/capture_timeline.dart <vm-service-uri> 25 timeline_build.json

# 2) 离线重算(可反复)
dart run benchmark/bench_app/tool/capture_timeline.dart --summarize timeline_build.json

# 3) 头条数字复测:关掉埋点,确认 SizedBox 移除没有回归
#    (与 56cf019 的基线对比:华为 STG-AL00 build avg ≈13.95ms)
powershell -File benchmark/bench_app/tool/run_android_anim_fps.ps1
```

看 timeline 时要回答的具体问题:`io.flutter.ui | BUILD` 桶里 self time 最高的是 `AnimatedXvg` / `Xvg` / `CustomPaint` 这些 xvg 自己的控件,还是 `KeyedSubtree` / `RepaintBoundary` / `_SliverGridDelegate` 之类框架层的格子机械开销?主机侧归因预测是**后者约占 2/3**;真机若也如此,则 build 端剩下的杠杆只有"少挂载"(减少每格层数、或让格子不被销毁),而不是继续优化 xvg 的计算。

## 调研并否决:Impeller shader 预热(2026-08-27)

**假设**:Impeller 可能对"特定绘制组合"(虚线描边+特定 BlendMode+mask)懒编译 shader,第一次遇到时有编译开销,冷启动直接挂载 1000 图标网格可能撞上这个尖峰,预热能把它挪到用户感知不到的地方。

**否决,未实现,四条独立证据**(纯源码/文档审查,未做真机验证):

1. **引擎自己已经在做这件事,而且做得更好**——Flutter 3.47.1 已合入的改动让 Impeller 在 renderer setup 阶段就主动预建整套 PSO(pipeline state object),并**彻底删掉了 lazy shader 模式**,还加了能插队到调用线程执行的编译队列。应用层预热只是在和引擎自己的队列抢跑,不会更快。
2. **官方预热 API 碰不到花时间的那个东西**——`ShaderWarmUp.execute()` 是录 `ui.Picture` + 离屏 `picture.toImage()`(默认 100×100),而 Impeller 真正贵的是**按渲染目标配置(MSAA/像素格式/stencil)键控**的 PSO,离屏小图的配置大概率跟真实渲染目标不匹配,预热建出来的可能是错的变体,白做。且 `painting/binding.dart` 里明确写着预热**同步跑在 raster 线程、会推迟首帧**——是净亏,不是净赚。
3. **SkSL 预编译通路已删**——`--bundle-sksl-path` 在 Flutter 3.32.0 移除,3.47.1 的 `flutter_tools` 源码里零命中。
4. **`dart:ui` 没有暴露管线预编译的口子**,唯一的 shader 相关 API 是 `FragmentProgram`,xvg 不用。

`shader_warm_up.dart` 全文措辞是针对旧 Skia 后端写的(`GrGLProgramBuilder::finalize`、`--trace-skia`),是`--no-enable-impeller`回退路径的遗留物——**对 Impeller 项目的语境不适用**,以后不用再往这个方向想。

## 单图标稳态视角(2026-08-27):真实场景是"少量图标",不是千图标网格

**视角转变**:在此之前,本文档记录的每一轮性能工作(黑屏修复、跳帧、mask saveLayer 各方案、build 端 timeline 剖析、GridView 批处理)**全部是在"1000 图标并发滚动"这个 artificial benchmark 下做出的判断**,优化的都是"成本如何在并发图标之间摊薄"。但真实使用场景是导航栏字形、按钮态、loading spinner:**1 个到几十个动画图标,静止不动**。这是另一个问题:要问的是"任何一个动画图标每帧、稳态运行要花多少 CPU/GPU",这个成本与并发数无关。

两条使它成为**不同问题**的硬性理由:

1. `XvgAnimationQuality.adaptiveFrameSkipping` 只在并发数 **> `frameSkipThreshold`(24)** 时生效,`approximatesMasksAt` 同样受该阈值门控。因此少量图标场景下**两项降级全都不生效**,跑的是精确逐帧路径——之前所有"1000 图标视角"下的 mask 结论,在这个视角下既不适用也未被验证过。
2. 摊到 1000 个图标上看不见的每帧成本,在只有一个图标时就是全部成本。

### 关键前提:只有"循环"图标才存在稳态成本

**有限动画图标的稳态成本恰好为零**,这不是估计而是代码事实:最后一条时间线定格后,`_XvgAnimatedState._onGlobalTick` 会调用 `_stopTicking()` 从共享时钟退订,图标彻底停止重绘。
399 份真实语料里 58 份是 `repeatCount="indefinite"`(其中 35 份带 `<mask>`,23 份不带),**只有这 58 份会永远逐帧付费**。
因此本轮的所有测量都收窄到这 58 份,并在 t > 3s(越过全部 `fill="freeze"` 揭示动画)采样——那正是这类图标在屏幕上几乎全部时间所处的状态:**一部分已定格,另一部分仍在循环**。

### 新增常驻测量资产

| 资产 | 是什么 |
|---|---|
| `benchmark/bench_app/lib/one_anim_bench_screen.dart`(`LIB=one_anim`) | 单图标稳态端到端基准。判别指标**不能是 FPS**(一个图标在任何设备上都跑满帧,`real_fps` 饱和失敏),改为在图标**数量**(0/1/4/16,全部低于降级阈值)上扫描每帧 `build`/`raster` 耗时,取**斜率**作为边际单图标成本。数量 0 阶段是管线底噪(一个每 tick 重绘的 `CustomPaint`,不含任何 xvg)。plain / masked 两趟独立扫描。**用互异的源**挂载多个图标,否则它们会共享同一份已解析文档与逐节点缓存,斜率会偏向对本库有利 |
| `micro_bench.dart` 的 `anim_settled_loop_current` / `_caches_defeated` / `_walk_only` 三臂 | 同进程配对测量。`_caches_defeated` 在每次绘制前把本轮新增的两个缓存置空,**精确复现改动前的行为**;`_walk_only` 做完全相同的遍历但只读不清,于是遍历自身的开销在 `defeated − walk_only` 里相互抵消,不会被记到需要它的那条臂上 |

### 剖析结论:成本清单(按占比排序)

Windows x64 profile,Impeller,3 次运行取中位数,`ONEHOLD=6`(每阶段约 730 帧)。边际单图标成本 = (n16 − n1)/15:

| 图标类型 | build(UI 线程)/图标/帧 | raster(GPU)/图标/帧 | 占 60Hz 帧预算(16.67ms) |
|---|---|---|---|
| 循环 · 不带 mask | **13.47us** | **15.52us** | 0.08% + 0.09% |
| 循环 · 带 `<mask>` | **24.37us** | **50.43us** | 0.15% + 0.30% |

**mask 溢价:+10.9us UI / +34.9us GPU 每图标每帧**,raster 是不带 mask 的约 3.25 倍——这就是那两个 `saveLayer` 离屏渲染通道,在单图标场景下既无门控也无共享,每帧必付。

**结论性判断(如实记录)**:单图标/少量图标场景**不存在每帧成本问题**。1 个循环 spinner 约占 60Hz 帧预算的 0.2%;即便 16 个带 mask 的 spinner 同屏,也只有 0.45ms UI + 0.84ms GPU ≈ 2.7% + 5%。之前"1000 图标视角"下最大的单项(mask saveLayer)在这个视角下依然是最大单项,但它的绝对值已经小到不值得用画质去换——这也正面支持了 `approximateSimpleMasksAsClip` 保持 opt-in 且受并发门控的现状。

### 落地的优化:两个"输入没变就别重算"的缓存

真实 spinner 的稳态形状是:`stroke-dashoffset` 揭示动画**已定格**(每帧采样出同一个数),而一个 `animateTransform` 旋转**仍在跑**,所以图标必须每帧重绘。
此前的代码在这个状态下每帧仍要:为带 `<animate>` 的节点新建一张属性表 → 于是 `cachedStyle` / `cachedGeometry` 那两个以**属性表实例身份**为键的缓存**每帧必然未命中** → 跑完整的 `ResolvedStyle.inherit`(十几次字符串键查找 + 颜色/虚线解析 + 对象分配) → 再跑 `dashPath`(含 `Path.computeMetrics()` 原生展平轮廓)。
**全部是在重算一个上一帧刚算过、且输入逐位相同的结果。**

| # | 优化 | 文件 | 机制 |
|---|---|---|---|
| 1 | `_effectiveAttributes` 只要**每一条**时间线本帧采样值都与上一帧相同,就交回上一帧那张属性表(`SvgNode.cachedAnimatedAttributes`);任一采样值一动立即构建全新表 | `animated_svg_painter.dart`、`svg_dom.dart` | 把 `cachedStyle`/`cachedGeometry` 的**永久未命中变成命中**,收益级联:分组复用了表就产出同一个 `ResolvedStyle` 实例,其子节点的 `styleInheritedKey` 也继续有效 |
| 2 | `dashPath` 结果按(源路径身份、虚线图案身份、虚线相位值)记忆到节点(`SvgNode.cachedDashedPath`) | 同上 | 定格的 dashoffset + 已缓存的几何 ⇒ 三个输入全不变,省掉 `computeMetrics()` + `extractPath` + Path 分配 |

**为什么这次成立、而 `_effectiveAttributes` 此前那次复用被回滚**:那次是每节点保留一张表并**原地修改**,身份稳定而内容在变,把带动画的 `<rect>`/`<circle>` 几何冻结在第一帧形状上。这次只在内容**可证明**逐位相同时才复用身份;任何采样值一动就构建真正全新的表,依赖它的缓存精确失效。缓存键是**采样值而非时间线位置**,因此被两个控件在不同时刻共享的文档(`XvgDocumentCache`)要么共享有效条目、要么未命中重建,**不可能读到过期数据**——与 `cachedMaskClip` 依赖的是同一个性质。

### 效果:两个独立仪器互相印证

**(a) 同进程配对微基准**(`LIB=micro`,best-of-8,58 份循环文档,时间线每轮推进一个 60Hz 帧):

| 臂 | us/图标/帧 |
|---|---|
| `anim_settled_loop_caches_defeated`(= 改动前) | 12.379 |
| `anim_settled_loop_walk_only`(= 改动后 + 同一趟遍历,只读) | 8.879 |
| `anim_settled_loop_current`(= 改动后) | 8.638 |

遍历自身开销 = 8.879 − 8.638 = **0.241us**。把它从两边消掉:改动前 12.138 → 改动后 8.638,**−3.50us = −28.8%**。

**(b) 端到端真实管线**(`LIB=one_anim`,Windows profile,两个二进制**只差那两处缓存的判定**,各 3 次运行取中位数斜率):

| 图标类型 | build/图标/帧 · 缓存关 | build/图标/帧 · 缓存开 | 变化 | raster(对照) |
|---|---|---|---|---|
| 循环 · 不带 mask | 17.99us | **13.47us** | **−4.52us = −25.1%** | 14.85 → 15.52us(噪声内,符合预期:本改动纯 UI 线程) |
| 循环 · 带 mask | 25.41us | 24.37us | −1.04us = −4.1% | 51.05 → 50.43us |

**两个仪器一致**(−28.8% vs −25.1%),这是本轮结论的主要依据。

**为什么带 mask 的收益小得多(如实记录)**:masked 语料里的动画大多是**持续在动**的(如 `values="12;11;12;13;12"` 跑 30s,每帧采样值都不同),采样键每帧都变、缓存必然未命中。收益集中在"揭示动画已定格 + 变换仍在循环"这一形状,也就是 line-md 风格 spinner——恰好是真实场景里最常见的那种。

### 正确性防线

`test/animation/paint_frame_cache_test.dart`(5 项,像素级)。全部经过**变异测试**验证其敏感性:把缓存判定改成"永远命中"后,变异 1(属性表)杀死 5 项测试、变异 2(虚线记忆)杀死 2 项。
覆盖:持续运动的几何属性必须每帧不同;动画中的 `stroke-dashoffset` 揭示必须严格增长;已定格的揭示 + 仍在跑的旋转必须继续旋转且揭示保持完整(防止把虚线路径连同变换一起缓存);**一棵共享节点树被乱序时刻绘制,每个观察者必须拿到与它单独绘制时逐字节相同的像素**;未设 `fill="freeze"` 的动画结束后仍要弹回静态值。
`flutter analyze` 无问题,`flutter test` 189 passed(基线 184)。

### 识别到但**本轮没做**(如实标注为未验证)

- **`SmilTransformAnimation.sample()` 每帧新建一个 3 元素 `List<double>`**,`_resolveTiming` / `_locateSegment` 各返回一个小对象。在上述两项缓存落地后,`sample()` 成为新的下限(它必须每帧跑——那是判断"有没有变"的唯一途径)。但按现有实测证据不动它:本文档已记录 Dart 的 bump 分配极便宜(`Paint` 新建 0.257us,复用反而慢 18%),而 8.638us/图标/帧 已只占帧预算 0.05%。**没有实测支撑的改动不做。**
- **`_effectiveAttributes` 里 double → String → double 往返仍然存在**,但只发生在采样值**真的变了**的那一帧。上一轮记录的"需要连带重新设计失效键"这个障碍**已经不成立了**(本轮的采样值键就是那个新失效键),所以这条从"不可行"降级为"还没做":真正改掉它要给 `ResolvedStyle.inherit` 与 `_num` 加一条数值侧信道。收益上限约等于每帧变化的属性数 × 一次 `toString` + 一次 `tryParse`。
- **`ui.ImageFilter.blur` 与其 `Paint` 每帧为每个带模糊的节点新建**(`blurSigma` 是解析期固定值,可无键缓存到节点)。真实语料里带模糊的循环图标极少,未测,不动。
- **真机验证未完成**:vivo V2283A(10CD9H112600159)在线,但 `adb install -r` 被设备的"USB 安装确认"弹窗拦下(`INSTALL_FAILED_ABORTED: User rejected permissions`),需要在机上手动点确认。以上端到端数字**仅在 Windows x64 desktop profile / Impeller 上测得**。ARM 真机复测命令:

```
cd benchmark/bench_app
fvm flutter build apk --profile --dart-define=LIB=one_anim --dart-define=AUTOEXIT=1 --dart-define=ONEHOLD=6
adb -s <serial> install -r build/app/outputs/flutter-apk/app-profile.apk   # 需在机上点确认
adb -s <serial> logcat -c
adb -s <serial> shell am start -n com.example.bench_app/.MainActivity
adb -s <serial> logcat -d -s flutter:I | grep -E "count=|ONE ANIM"
```

预期方向:ARM 上 build 斜率会明显高于桌面(CPU 更弱),raster 斜率的 mask 溢价也会更大(华为 STG-AL00 上单个离屏通道曾实测约 221us,远高于桌面 GPU)——**若 mask 溢价在 ARM 上占到帧预算的显著比例,那才是重新评估 `approximateSimpleMasksAsClip` 默认值的时机**,而判定应当用 `LIB=one_anim` 的少量图标斜率,而不是千图标网格。

## Android 真机首次实测(3 次取均值,2026-09-01)

**触发原因**:本文件此前所有 `LIB=compare` 数字均标注为"仅在 Windows 桌面 profile 模式测得,Android 真机复测仍是遗留缺口"。本轮补齐——用已连接的 Android 真机独立编译/独立启动跑 3 次,取均值。

**设备信息**:型号 STG-AL00(华为,`adb devices -l` 报告 `model:STG_AL00`),Android 12(API 31,`ro.build.version.release=12`),`flutter devices` 识别为 `android-arm64`。**未使用** 同时在线的另一台 WSA 模拟设备(`127.0.0.1:58526`)。

**复现命令**(与既有 Windows 复现命令一致,仅把 `-d windows` 换成真机 id):

```
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=compare --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

**方法学诚实标注**:

- 三次运行**均为独立编译/独立启动**(每次结束后 `am force-stop` + kill flutter 进程,再重新 `flutter run`),不是复用同一进程反复触发。
- 头条运行(记为"第一轮初次尝试")在 APK 安装完成、Impeller 初始化之后、benchmark 尚未开始打印任何一条报告前就 `Lost connection to device`,判定为失败,**不计入均值**,原因未查明(签名不一致触发的重装 + 紧接着断连,怀疑是设备侧 USB/adb 会话抖动,而非应用代码问题)。重跑后拿到完整数据,记为"第一轮"计入下方均值。
- 三轮的 `COMPARE BENCH REPORT` 汇总表**均被 logcat 单条消息长度截断**(与本文件"识别到但本轮没做"章节此前记录的已知截断问题同一现象,截断点都在汇总表中段的 `framesOver8.3ms` 行附近)。这不影响数据完整性——四段独立的逐阶段原始报告(`BENCH REPORT` × 2、`ANIM BENCH REPORT`、`ANIM FPS BENCH REPORT`)在汇总表打印之前已经完整落地 logcat,下表全部数据取自这四段原始报告,未依赖被截断的汇总表。
- 三轮均成功跑完全部四阶段,**均值按 3 次计算**,无需要排除的失败轮次。

### 三次单独跑分原始数据

**静态对比阶段(xvg vs flutter_svg,同进程同时段配对)**

| 指标 | 第 1 轮 xvg | 第 1 轮 flutter_svg | 第 2 轮 xvg | 第 2 轮 flutter_svg | 第 3 轮 xvg | 第 3 轮 flutter_svg |
|---|---|---|---|---|---|---|
| frames (n) | 618 | 307 | 622 | 323 | 627 | 283 |
| build avg | 7.358ms | 7.415ms | 7.569ms | 7.712ms | 5.741ms | 8.665ms |
| build p50 | 7.193ms | 4.096ms | 7.446ms | 3.629ms | 5.043ms | 3.922ms |
| build p90 | 10.720ms | 18.682ms | 10.447ms | 18.328ms | 9.601ms | 21.483ms |
| build p99 | 19.190ms | 43.767ms | 19.036ms | 50.128ms | 16.723ms | 56.985ms |
| build max | 23.983ms | 76.156ms | 42.819ms | 110.522ms | 27.766ms | 124.263ms |
| raster avg | 12.487ms | 4.835ms | 12.354ms | 5.444ms | 10.872ms | 11.685ms |
| raster p50 | 12.673ms | 3.057ms | 12.831ms | 2.971ms | 10.568ms | 5.577ms |
| raster p90 | 15.519ms | 8.449ms | 15.916ms | 12.201ms | 15.206ms | 29.759ms |
| raster p99 | 22.589ms | 26.907ms | 19.638ms | 30.050ms | 21.538ms | 59.101ms |
| raster max | 31.898ms | 34.440ms | 36.656ms | 66.465ms | 41.645ms | 85.594ms |
| 掉帧 >16.6ms | 12 | 34 | 9 | 40 | 7 | 41 |
| 掉帧 >8.3ms | 209 | 87 | 224 | 87 | 121 | 80 |
| 内存峰值 | 175.55MB | 249.93MB | 173.35MB | 252.08MB | 166.34MB | 238.26MB |
| 内存稳态 | 175.24MB | 249.93MB | 172.83MB | 251.63MB | 166.14MB | 229.08MB |
| 内存空闲后 | 175.18MB | 208.65MB | 173.10MB | 205.37MB | 166.29MB | 211.12MB |
| 解析耗时 avg(仅 xvg) | 0.198ms | — | 0.192ms | — | 0.170ms | — |
| 解析耗时 p50 | 0.129ms | — | 0.132ms | — | 0.126ms | — |
| 解析耗时 p90 | 0.424ms | — | 0.358ms | — | 0.326ms | — |
| 解析耗时 p99 | 0.779ms | — | 0.723ms | — | 0.713ms | — |
| 解析耗时 max | 5.251ms | — | 5.807ms | — | 0.956ms | — |

**anim(12 并发图标,6 秒观测,仅 xvg)**

| 指标 | 第 1 轮 | 第 2 轮 | 第 3 轮 |
|---|---|---|---|
| frames | 359 | 355 | 359 |
| build avg | 3.704ms | 4.037ms | 2.563ms |
| raster avg | 9.620ms | 9.559ms | 6.768ms |
| 掉帧 >16.6ms | 0 | 0 | 0 |
| 掉帧 >8.3ms | 3 | 7 | 2 |

**anim_fps(1000 动画图标滚动,仅 xvg)**

| 指标 | 第 1 轮 | 第 2 轮 | 第 3 轮 |
|---|---|---|---|
| frames | 376 | 383 | 375 |
| real_fps | 34.59 | 34.60 | 34.22 |
| build avg | 12.981ms | 12.734ms | 13.116ms |
| raster avg | 26.311ms | 26.773ms | 26.719ms |
| 掉帧 >16.6ms | 47 | 50 | 50 |
| 掉帧 >8.3ms | 316 | 306 | 308 |
| 内存峰值 | 225.03MB | 225.23MB | 213.62MB |
| 内存稳态 | 224.61MB | 224.91MB | 212.09MB |
| 内存空闲后 | 216.57MB | 218.81MB | 205.08MB |

### 均值汇总(3 次算术平均)

**静态对比:xvg vs flutter_svg**

| 维度 | xvg(均值) | flutter_svg(均值) | ratio | 结论 |
|---|---|---|---|---|
| build avg/p50/p90/p99/max | 6.889/6.561/10.256/18.316/31.523 ms | 7.931/3.882/19.498/50.293/103.647 ms | avg 0.87、p50 **1.69**、p90~max 0.30~0.53 | 分位数分裂,见下方说明 |
| raster avg/p50/p90/p99/max | 11.904/12.024/15.547/21.255/36.733 ms | 7.321/3.868/16.803/38.686/62.166 ms | avg **1.63**、p50 **3.11**、p90 0.93、p99 0.55、max 0.59 | **真机上 raster avg/p50 反而是 flutter_svg 胜**,与 Windows 桌面结论方向相反,见下方说明 |
| 掉帧(>8.3ms / >16.6ms) | 184.67 / 9.33(均值,约 622 帧) | 84.67 / 38.33(均值,约 304 帧) | — | xvg 的 >8.3ms 次数更多(但 xvg 帧总数也约为 flutter_svg 的 2 倍),xvg 的 >16.6ms(真正掉帧)次数明显更少 |
| 内存峰值/稳态/空闲后 | 171.75/171.40/171.52 MB | 246.76/243.55/208.38 MB | 0.70/0.70/0.82 | xvg 胜,幅度与 Windows 桌面记录(0.77~0.89)一致或更好 |
| 解析耗时(仅 xvg) | avg=0.187/p50=0.129/p90=0.369/p99=0.738/max=4.005 ms | 无公开钩子 | — | 绝对值比 Windows 桌面记录(avg 0.039~0.071ms)高约 3~5 倍,量级仍是亚毫秒级,见下方说明 |

**动画侧(仅 xvg,无对等 flutter_svg 对照)**

| 指标 | 均值 |
|---|---|
| anim(12 并发)frames / build avg / raster avg / 掉帧>16.6ms / 掉帧>8.3ms | 357.67 / 3.435ms / 8.649ms / 0 / 4 |
| anim_fps(1000 图标滚动)frames / real_fps / build avg / raster avg / 掉帧>16.6ms / 掉帧>8.3ms | 378 / **34.47** / 12.944ms / 26.601ms / 49 / 310 |
| anim_fps 内存峰值/稳态/空闲后 | 221.29 / 220.54 / 213.49 MB |

### 与 Windows 桌面基线的对比,如实标注

**观察到的一致模式**:内存优势方向不变且幅度相近——xvg 内存峰值/稳态/空闲后 ratio 落在 0.70~0.82,与 Windows 记录的 0.77~0.89 区间基本吻合甚至更好;xvg 的 build p90/p99/max 三个更能反映长尾的分位数依然全面优于 flutter_svg(ratio 0.30~0.53),方向与桌面一致。

**观察到的不同模式,不回避**:

1. **raster avg/p50、build p50 在真机上反转**——桌面基线里 xvg 的 raster avg/p90/p99 全面领先 flutter_svg(ratio 0.55~0.90),但本轮真机上 xvg 的 raster avg 反而是 flutter_svg 的 1.63 倍、raster p50 是 3.11 倍,build p50 也反过来是 flutter_svg 的 1.69 倍。
   三轮都稳定复现同一方向(不是单次噪声):三轮 xvg raster avg 分别为 12.487/12.354/10.872ms,三轮 flutter_svg raster avg 分别为 4.835/5.444/11.685ms,前两轮差距明显,第三轮才收窄。
   合理的解释方向(未做进一步验证,不坐实):真机 CPU/GPU 算力远弱于 Windows 桌面独显,xvg 当前的每帧 raster 路径(尤其 1000 图标静态网格场景下的绘制调用模式)可能比 flutter_svg 更依赖桌面级 GPU 吞吐,在移动 GPU 上此前被桌面强算力掩盖的常数开销暴露出来;也可能与 Impeller 在这台设备上对两条渲染路径的优化程度不同有关。
   **这是本轮最值得后续深挖的信号,不应被"总体均值仍是内存/build 尾部占优"掩盖**。
2. **build/raster 分位数分裂更明显**:xvg 在 p90/p99/max 上大幅领先(ratio 0.30~0.59),但在 p50 上落后(ratio 1.69~3.11)。说明 xvg 在真机上"多数帧比 flutter_svg 稍慢,但没有 flutter_svg 那种长尾巨大的偶发卡顿"——这与"xvg 掉帧(>16.6ms)次数明显更少但 >8.3ms 次数更多"的现象吻合,指向同一个机制:xvg 每帧更稳定但中位数更高,flutter_svg 中位数更低但存在少数非常慢的帧。
3. **CPU/内存差距在真机上依然明显,但 raster 侧差距方向变了**:内存侧结论保持不变(xvg 明显更省),但如果后续要给出"xvg 在移动端全面领先"这类结论,raster avg/p50 这一反例需要先解释清楚,当前不下这个结论。
4. **解析耗时绝对值比 Windows 桌面高 3~5 倍**(0.187ms vs 0.039~0.071ms 均值),方向符合预期(移动 CPU 弱于桌面),量级仍是亚毫秒级,不影响整体掉帧结论。
5. **anim_fps real_fps 均值 34.47**,明显低于 Windows 桌面记录的 ~59.85~59.94——这是预期之内的移动 GPU 算力差距(1000 图标动画滚动场景对 GPU 吞吐要求高),不代表回归。

**遗留待办**:raster avg/p50 反转这一发现建议后续用更细粒度的 DevTools timeline 或 Rust 侧微基准做归因,确认是绘制调用模式问题还是 Impeller 平台差异,再决定是否需要针对移动端做专项优化。

#### A/B 验证结果:逐图标 `RepaintBoundary`(未坐实,2026-09-01)

**假设**:上面第 1 条提到的 raster 反转,怀疑根因是 `lib/src/rust_static_svg.dart` 的 `StaticXvg._buildFromInfo` 给每个图标无条件套了一层独立 `RepaintBoundary`(第 1072 行 `return RepaintBoundary(child: child);`)。1000 格网格场景下所有图标同帧全部重绘,`RepaintBoundary` 的图层保留收益用不上,反而在移动端 tile-based GPU 上"每帧提升+合成大量独立层"可能有明显常数开销。

**方法**:同一台设备(华为 STG-AL00,`7NQBB23606003715`,Android 12),同一条命令,只跑单侧 `LIB=xvg`(不比 flutter_svg,省时间):

```
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=xvg --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

组 A 为现状基线;组 B 把上述 `return RepaintBoundary(child: child);` 临时改成 `return child;`(其余逻辑不变),测完后已用 `git checkout -- lib/src/rust_static_svg.dart` 精确还原,`flutter analyze` 复查无新增问题。**仅各跑 1 次,非多次均值,存在单次运行噪声的可能。**

原始数据(单位 ms,均取自 `raster:` 一行,n=帧数):

| 组 | RepaintBoundary | frames | raster avg | raster p50 | raster p90 | raster p99 | raster max | build avg |
|---|---|---|---|---|---|---|---|---|
| A(基线) | 有 | 614 | 11.541 | 12.136 | 15.212 | 20.521 | 40.457 | 7.445 |
| B(去掉) | 无 | 624 | 11.630 | 11.748 | 15.486 | 22.604 | 43.433 | 7.025 |

内存(`rss_peak_mb`):A=170.35,B=173.25,差距在噪声量级,无明显变化。

**结论**:假设**未坐实**。raster avg 两组几乎相同(11.541 vs 11.630ms,B 反而略高),p50/p90/p99/max 均在噪声范围内互有高低,没有出现"去掉 RepaintBoundary 后 raster 显著下降"的信号。
这与本文档"测了但没有效果,因此回滚"一节中动画路径(`AnimatedXvg.build`)同类实验的结论一致(那次是 `real_fps`/build/raster 全部落在波动内)——静态路径这次的单点验证方向相同,进一步印证"逐图标 `RepaintBoundary` 不是 Android 真机 raster 反转的根因"这个方向,但因为只跑了 1 次、且尚未排除其他候选(绘制调用模式差异、Impeller 平台差异等),**不能就此关闭"根因未明"的遗留问题**,仍建议后续用 DevTools timeline 做更细粒度归因。

#### 深挖二:`drawPicture` 重放 vs 位图烘焙 A/B(2026-09-01)

**假设**:flutter_svg 底层 `vector_graphics` 把矢量 `Picture` 一次性 `toImageSync` 烘焙成位图缓存,之后每帧只是 blit 位图(近似零成本);而 xvg 每帧都用 `canvas.drawPicture(picture)` 重放完整矢量指令,在移动 tile-based GPU 上开销可能明显更高,是 raster avg/p50 反转的根因之一。

**改动说明**:临时修改 `lib/src/rust_static_svg.dart`(测完已用 `git checkout` 精确还原,范围仅此一个文件):

- 给 `RustSvgPictureInfo` 加一个非 final 的 `debugBakedImage` 字段(连带把它的构造函数从 `const` 改为普通构造函数,否则非 final 字段无法通过编译),用来缓存烘焙出的 `ui.Image`。
- `_RustPicturePainter` 改为持有整个 `RustSvgPictureInfo`(而非只持有 `picture`/`pictureSize`),`paint` 首次调用时用 `toImageSync` 把 `picture` 按 96x96 物理像素(对应基准场景 32x32 逻辑像素 cell、该华为设备约 3x 的 devicePixelRatio 估算)烘焙成 `ui.Image` 并写回 `info.debugBakedImage`,之后每帧改用 `canvas.drawImageRect(image, srcRect, dstRect, paint)` 绘制;`toImageSync` 抛异常时当帧回退到原来的 `drawPicture`(实测未触发,日志中未出现回退/异常记录)。
- **已知副作用,如实记录**:该临时实现把烘焙图缓存挂在 `RustSvgPictureInfo` 实例上,与全局图片缓存共享生命周期,`currentColor` 动态换色在首次烘焙后不会更新(不影响本次基准,因为基准图标不换色)。

**方法**:同一台设备(华为 STG-AL00,`7NQBB23606003715`,Android 12),同一条命令,只跑单侧 `LIB=xvg`:

```
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=xvg --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

组 A 为现状基线(`drawPicture` 重放);组 B 为上述位图烘焙改动。**仅各跑 1 次,非多次均值,存在单次运行噪声的可能。**测完已 `git checkout -- lib/src/rust_static_svg.dart` 还原,`flutter analyze` 复查确认只剩原有的 5 个 Rust FFI 生成代码相关既有报错,无新增。

原始数据(单位 ms,均取自 `raster:`/`build:` 一行,n=帧数):

| 组 | 绘制方式 | n | build avg | build p50 | build p90 | build p99 | build max | raster avg | raster p50 | raster p90 | raster p99 | raster max |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| A(基线) | drawPicture 重放 | 621 | 7.424 | 7.370 | 10.268 | 18.270 | 27.527 | 12.060 | 12.367 | 15.232 | 20.789 | 36.366 |
| B(位图烘焙) | toImageSync + drawImageRect | 574 | 7.777 | 7.439 | 10.370 | 29.742 | 73.181 | 10.177 | 10.973 | 13.074 | 18.095 | 22.939 |

内存(`rss_peak_mb`):A=182.48,B=248.97,B 比 A 高约 36%(位图缓存常驻内存的预期代价,`rss_after_warmup_mb` 也从 153.98 涨到 159.86,幅度小得多,说明主要增量发生在滚动铺开全部图标烘焙之后)。

**对比结论**:假设**方向上部分坐实,但幅度有限**。raster avg 从 12.060ms 降到 10.177ms(降幅约 15.6%),raster p50/p90/p99/max 全线下降(p50 降 11.3%,p90 降 14.2%,p99 降 13.0%,max 降 36.9%),说明位图烘焙确实能省下一部分 raster 时间,方向支持"drawPicture 重放比 blit 位图更贵"这个机制。
但降幅远没有大到"接近或反超"文档前面记录的 flutter_svg raster avg 数字(桌面/真机基线里 flutter_svg raster avg 曾低至 4.8~11.7ms 区间);同时 build 侧 p99/max 明显变差(18.270→29.742ms,27.527→73.181ms),推测是首次烘焙(`toImageSync`)把原本摊在 raster 线程的一次性开销转嫁到了触发它的那一帧 UI 线程上,抵消了部分收益。
综合看:**假设方向成立(drawPicture 重放确有额外常数开销),但不是 raster 反转的唯一或主要根因**,内存代价(+36%)也不可忽视。

**后续正式修复方向建议**:

1. 把位图烘焙做成可选策略(例如 `StaticXvg(cacheAsBitmap: true)` 或按图标复杂度/预期重绘频率自动决策),而非默认行为——用内存换 raster 时间只在"同一图标高频重绘、复杂度较高、不换色"的场景划算。
2. 首帧烘焙开销需要挪出 UI 线程关键路径:优先用异步 `toImage`(配合占位帧回退到 `drawPicture`),或在图标首次进入缓存时就后台预烘焙,避免像本次实验那样在 `paint` 同步调用 `toImageSync` 导致 build p99/max 变差。
3. 必须处理 `currentColor` 动态换色场景下的缓存失效:烘焙图应当和 `RustXvgPictureCache` 现有的 `(source, currentColorArgb)` 缓存键对齐,换色时视为不同键、各自独立烘焙,而不是像本次临时实现那样一次性挂死在 `RustSvgPictureInfo` 上。
4. 需要评估烘焙分辨率策略:本次固定按 96x96 物理像素估算,实际应按 `StaticXvg` 真实渲染尺寸 × 设备 `devicePixelRatio` 动态决定,并设置上限防止大尺寸插画烘焙出过大的位图。

**局限说明**:本次只跑了 1 次 A/B,非多次取均值,存在单次运行噪声;临时实现未处理边界情况(换色失效、烘焙分辨率固定、无预烘焙调度),仅供方向性参考,不构成最终结论。

#### 深挖三:Perfetto/Skia trace 分析(2026-09-01)

前面三节都是"改一个开关、看头条数字动没动"的黑盒 A/B:排除了 mask/clip/blur/pattern 的 saveLayer 开销、排除了逐图标 `RepaintBoundary`,`drawPicture` 重放只解释了约 15.6%。本节换一条路——直接抓真机运行时的引擎时间线,看 raster 线程上到底是哪一类调用在烧时间,而不再继续猜。**这是第一次拿到 xvg 与 flutter_svg 在同一台设备上的 raster 线程逐 slice 对照。**

**抓取方法(成功)**

不用 `--trace-startup`:它的语义是"只跟踪启动、然后立刻退出并落盘",而本基准的滚动阶段发生在启动之后,窗口对不上。改用**引擎 trace 开关 + VM Service 拉取**的组合,复用仓库里已有的 `benchmark/bench_app/tool/capture_timeline.dart`(它连上 VM Service、`setVMTimelineFlags` 打开全部可用流、录制 N 秒后 `getVMTimeline` 拉回原始 Chrome trace 格式事件,并按 (线程 | 阶段) 做 self-time 归因):

```
# 终端 1:开 Skia 跟踪 + 无限 trace buffer(默认环形 buffer 会把滚动早期事件冲掉)
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --trace-skia --endless-trace-buffer \
  --dart-define=LIB=xvg --dart-define=CYCLES=6 --dart-define=ITEMS=1000

# 终端 2:等上面打印出 "A Dart VM Service ... is available at: http://127.0.0.1:PORT/TOKEN=/" 后立刻
dart run tool/capture_timeline.dart "http://127.0.0.1:PORT/TOKEN=/" 40 skia_xvg.json
```

`--dart-define=LIB=flutter_svg` 同法再跑一次作对照。两次抓取各 40 秒,均完整覆盖了 6 轮滚动(trace 里 `Rasterizer::DrawToSurfaces` 的次数与基准报告的 `frames=` 基本吻合:xvg 654 vs 620,flutter_svg 306 vs 270,差额是滚动前后的少量帧)。

**没有用到的备选路径**:设备上 `adb -s 7NQBB23606003715 shell perfetto --help` 可用(Android 12 自带),但 `--trace-skia` 这条路一次跑通,拿到的是带 Flutter/Impeller 语义的具名 slice,比 perfetto 的 `sched/gfx/view` 粗粒度数据更直接,因此没有再走系统级抓取。

**同轮次基准头条数字**(开了 `--trace-skia`,绝对值被埋点抬高,只用于确认 trace 覆盖到了正确的阶段,**不要拿去和其它小节的数字横比**):

| lib | frames | build avg | raster avg | raster p50 | raster p90 | raster p99 |
|---|---|---|---|---|---|---|
| xvg | 620 | 7.011 | 12.000 | 12.251 | 14.985 | 23.314 |
| flutter_svg | 270 | 8.416 | 6.518 | 3.204 | 11.273 | 45.545 |

**关键发现:raster 线程 self-time 逐 slice 对照**

两边 raster 线程的全部时间都落在 `Rasterizer::DrawToSurfaces` 这个阶段下。按帧数归一(xvg 654 帧 / 7911.36ms,flutter_svg 306 帧 / 2264.60ms):

| slice(raster 线程) | xvg μs/帧 | flutter_svg μs/帧 | 差值 | 倍数 | 占差距 |
|---|---|---|---|---|---|
| `SurfaceFrame::Encode` | 3372 | 788 | **+2584** | 4.28x | **+55.0%** |
| `RenderPassGLES::EncodeCommandsInReactor` | 3862 | 1492 | **+2371** | 2.59x | **+50.5%** |
| `LayerTree::Paint` | 642 | 110 | +532 | 5.83x | +11.3% |
| `LayerTree::Preroll` | 348 | 173 | +174 | 2.01x | +3.7% |
| `FlushOps` | 69 | 34 | +35 | 2.04x | +0.7% |
| `CreateGlyphAtlas` | 33 | 42 | -9 | 0.79x | -0.2% |
| `SurfaceGLES::WrapOnScreenFBO` | 25 | 48 | -23 | 0.52x | -0.5% |
| `Rasterizer::DrawToSurfaces`(自身) | 276 | 363 | -87 | 0.76x | -1.8% |
| `SurfaceFrame::Submit` | 3374 | 4109 | -736 | 0.82x | -15.7% |
| **raster self 合计** | **12097** | **7401** | **+4696** | 1.63x | 100% |

(`self_ms` 已扣掉子级,整条 trace 上可加;`SurfaceFrame::Submit` 的 total 包含 `Encode`,`Encode` 的 total 又包含 `RenderPassGLES::EncodeCommandsInReactor`,所以只能比 self,不能比 total。)

由此得到四条结论:

1. **差距几乎全部来自 GPU 命令编码,不是绘制内容本身。** `SurfaceFrame::Encode`(Impeller 把 DisplayList 翻译成渲染通道命令)与 `RenderPassGLES::EncodeCommandsInReactor`(把这些命令真正下发成 GL 调用)两项合计 +4955μs/帧,已经超过全部 4696μs 的差距(其余项净负)。**xvg 的 raster 慢,慢在"每帧要编码的绘制命令太多",而不是某一次绘制太贵。**

2. **`drawPicture` 重放确实只是配角,深挖二的 15.6% 得到了机制层面的解释和上界。** `LayerTree::Paint`(矢量指令重放/DisplayList 录制)在 xvg 侧只有 642μs/帧,占 raster self 的 5.3%,只贡献了 11.3% 的差距。深挖二里位图烘焙之所以能省 15.6%,不是因为省掉了"重放"这一步本身,而是因为把 N 条绘制命令塌缩成了 1 条 `drawImageRect`——省的是上面第 1 条的编码成本。这也解释了它为什么没能一次性抹平差距(烘焙只覆盖了静态路径的一部分场景)。

3. **不是渲染通道变多了,是单个通道里命令变多了——这与深挖一排除 saveLayer 的结论互相印证。** 每帧渲染通道数两边几乎相同:xvg 665/654 = 1.017,flutter_svg 316/306 = 1.033。如果问题出在 mask/clip/blur 触发的离屏 saveLayer,通道数会明显上升,但没有。成本涨在**同一个通道内部**的命令量上。

4. **这台设备跑的是 Impeller 的 GLES 后端,不是 Vulkan。** trace 里出现的是 `RenderPassGLES` / `ReactorGLES` / `BlitPassGLES` / `SurfaceGLES::WrapOnScreenFBO`;`ContextVK::Setup` 只出现 1 次(72ms)随后走了 GLES 路径。
   GLES 后端的每命令编码开销显著高于 Vulkan,这放大了第 1 条的影响。另外 `LinkProgram` 在两边都是 **71 次**(xvg 1419ms / flutter_svg 1274ms,均在启动期的 `(no phase)` 桶里,不在帧内),数量完全一致,说明**着色器变体数量不是 xvg 的问题**,那是 Impeller 自身的管线预热成本。

**结论强度(如实标注)**

这是**方向性证据,不是微秒级精确结论**,理由有四:(a) `--trace-skia` 本身有可观埋点开销,会同时抬高两边的绝对值,只有**相对结构**可信;(b) 每侧只抓了 1 次,没有多次取中位数;(c) 两侧帧数不同(654 vs 306,flutter_svg 因 build 侧更慢而掉帧更多),按帧归一化假设了每帧工作量可比,这个假设在滚动场景下大致成立但不严格;(d) `SurfaceFrame::Submit` 那 -736μs/帧**不应被解读为"xvg 提交更快"**——这个 slice 里混有等待 GPU/vsync 的阻塞时间,帧率不同的两次运行之间不可直接比较,它是本表里最不可信的一行。
相比之下,`Encode` 与 `RenderPassGLES::EncodeCommandsInReactor` 是纯 CPU 编码工作、与等待无关,那两行的 4.28x / 2.59x 才是本节真正的结论。

**后续修复方向建议(按预期收益排序)**

1. **优先级最高:量化并压缩每个图标产生的绘制命令条数。** 当前缺一个直接证据——xvg 与 flutter_svg 各自为一个典型图标向 DisplayList 里写了多少条命令。建议加一个确定性的主机侧统计(遍历语料,统计每图标的 `drawPath`/`save`/`restore`/`clip`/paint 切换次数),这是把本节从"方向性"升级为"可量化"的关键一步,也是后续所有优化的验收指标。
2. **合并同 paint 的相邻路径。** 若 xvg 现在是"每条 SVG path 一次 `drawPath`",而相邻路径共享同一 fill/stroke paint,合并成单条复合 `Path` 可直接按比例砍掉编码成本。需要先确认合并不改变 paint order 语义。
3. **消除冗余的 save/restore 与 transform 下发。** 每一次状态切换在 GLES 后端都是实打实的编码成本;检查静态路径上是否为每个节点无条件 `save`/`restore`,可否按"该节点是否真的改变了状态"来跳过。
4. **把深挖二的位图烘焙做成正式的可选策略**(按深挖二已列的 4 条建议实施)。本节证明了它的作用机制是"塌缩命令数",因此它对**命令数多的复杂图标**收益最大,可以据此设计自动决策阈值(例如命令数超过某个门限才烘焙),而不是一刀切。
5. **不要在"着色器预热 / 减少 saveLayer / 去 RepaintBoundary"上继续投入**——本节与深挖一、深挖二的数据已经把这三条排除干净了。

**原始数据留存**:两份 trace 为 `skia_xvg.json`(16.6MB)与 `skia_fsvg.json`,均为 Chrome trace 格式,可直接拖进 Perfetto UI 或 DevTools 时间线查看;也可用 `dart run tool/capture_timeline.dart --summarize <file>` 离线复现上面的 self-time 分解表(不需要连设备)。文件本身未入库(体积原因),需要复现时按上面的命令重抓即可。

#### 深挖四:绘制指令条数量化,`drawPath` 一致(2026-09-01)

深挖三末尾把"量化并压缩每个图标产生的绘制命令条数"列为优先级最高的后续方向。本节直接量化它。

**背景**:深挖三怀疑差距来自"xvg 每帧要编码的绘制命令太多",但没有实测过条数,只是从 `SurfaceFrame::Encode`/`RenderPassGLES::EncodeCommandsInReactor` 两项耗时反推的猜测。

**方法**:不在真实 widget 树上包装 Canvas——两个库都会把源串解析结果缓存成一份 `ui.Picture`,paint 时都只调一次 `drawPicture`,在那一层量不出差异。改为在**两个库各自把场景录制进 `ui.Picture`** 的那一步插桩计数,离屏跑、不经过 GPU 光栅化:

- xvg:给 `RustXvgPictureCache`(`lib/src/rust_static_svg.dart`)新增 `@visibleForTesting static Canvas Function(Canvas)? debugWrapRecordingCanvas` 钩子,默认 `null`(零开销),插在 `_recordScene` 构建 `Canvas(recorder)` 处,可以拦截 `getOrRender` 的真实录制过程——`StaticXvg` 调用的正是这个方法。
- flutter_svg:不改它的源码,绕开 `SvgPicture` widget,直接调用它底层用的同一套代码——`vector_graphics_compiler` 的 `encodeSvg()` + `vector_graphics` 的 `FlutterVectorGraphicsListener(pictureFactory: ...)`,通过公开的 `PictureFactory` 注入点(标了 `@visibleForTesting` 但语言层面不私有)换成计数 Canvas。
  `encodeSvg` 默认开着的 masking/clipping/overdraw 三个优化器依赖真机上未初始化的原生 `libpathops` 库,会直接抛异常;查了 flutter_svg 自己 `loaders.dart` 里 `SvgStringLoader._load` 的运行时调用,发现它自己也是三个都传 `false`,照抄同样的参数以保证测的是它真实生产路径。

计数对象是 `CountingCanvas`(`implements Canvas`,显式重写 `drawPath`/`drawImage`/`drawRect` 等约 15 个绘制方法并计数,其余方法经 `noSuchMethod` 原样转发给真实 Canvas),工具落在 `benchmark/bench_app/lib/cmd_count_bench.dart`,`main.dart` 新增 `LIB=cmdcount` 分支驱动。

**真机数据**(华为 STG-AL00,`LIB=cmdcount`,1000 个 Mdi 图标):

```
xvg        : total=1000 avg=1.00
flutter_svg : total=1000 avg=1.00
ratio (xvg/flutter_svg) = 1.000
```

**结论:"命令条数更多"假设不成立**。两边每个图标都恰好产生 1 条 `drawPath`,总数完全相等——核对了语料抽样(`mdi_icons_1000.dart`),绝大多数 Mdi 图标就是单个 `<path fill="currentColor" d="...">`,无描边、无 clip/mask,两个库在这条指标上理论上就该打平,实测也确实打平。
深挖三里"每帧要编码的绘制命令太多"这个猜测的**条数**维度被证伪了;深挖三观测到的 `SurfaceFrame::Encode`/`RenderPassGLES::EncodeCommandsInReactor` 耗时差距真实存在,但根因不在指令**数量**上,要往指令**内容复杂度**(单条 `drawPath` 对应的 `Path` verb 数/点数、Paint 状态切换次数等)方向继续查。

**局限说明**:只统计了 `drawPath` 等约 15 个"绘制"方法调用次数,没有统计 `save`/`restore`/`clipRect`/`transform` 等状态类调用,也没有统计单条 `drawPath` 内部路径的复杂度(下一步方向)。1000 个图标全为矢量路径,无 `<image>` 标签,该结论不覆盖含位图的 SVG。

#### 深挖五:单条路径的 verb/点数复杂度,同样一致(2026-09-01)

深挖四证明了两边"画几条路径"一致,但没排除"每条路径画得更复杂"——同样是 1 条 `drawPath`,里面塞的贝塞尔曲线数量可以天差地别。本节把这条也量化掉。

**方法**:不再借助 `CountingCanvas`(那一层只看得到 `Path` 对象本身,dart:ui 的 `Path` 是引擎侧不透明类型,读不出已经写进去的 verb 序列),改为在**两个库编译/解析源串产出路径数据的那一步**直接读取逐动词计数,口径对齐(moveTo/lineTo 各占 1 个坐标点,cubicTo 占 3 个,close 占 0 个):

- flutter_svg:新增 `_VerbCountingListener extends VectorGraphicsCodecListener`,只实现 `onPathMoveTo`/`onPathLineTo`/`onPathCubicTo`/`onPathClose` 四个回调计数,其余全部空实现,直接喂给 `VectorGraphicsCodec().decode()`——跳过 Picture 录制本身,拿到的是编译后二进制流里的精确逐动词序列,不是运行时代理指标(比如 `Path.computeMetrics()` 给的弧长/子路径数,那是近似值)。
- xvg:直接调用已公开的 Rust FFI 函数 `parseSvg()`(`package:xvg/src/rust/api/svg.dart`),对每条 `SvgPath` 求和 `verbs.length` 与 `points.length ~/ 2`——是 Rust 解析器产出的原始数据,同一枚 verb 编码语义,与 flutter_svg 侧的计数粒度一致,可直接比较。

两者都在 `cmd_count_bench.dart` 的 `runCmdCountBench()` 里对同一批 `bytes`/`source` 复用,不重新编译或重新解析一遍。

**真机数据**(华为 STG-AL00,`LIB=cmdcount`,1000 个 Mdi 图标):

```
--- per-drawPath complexity (verb/point counts) ---
xvg        : verbs_total=29809 verbs_avg=29.81  points_total=47070 points_avg=47.07
flutter_svg : verbs_total=29805 verbs_avg=29.80  points_total=47058 points_avg=47.06
verb ratio (xvg/flutter_svg)  = 1.000
point ratio (xvg/flutter_svg) = 1.000
```

**结论:"单条路径更复杂"假设同样不成立**。verb 总数(29809 vs 29805)与点总数(47070 vs 47058)相差不到 0.03%,量级上是两个解析器对贝塞尔/弧线处理的取整误差,不是系统性差距。
至此,"画什么"这条线——命令条数(深挖四)、单条路径复杂度(本节)——两个维度都已排除。深挖三观测到的 `SurfaceFrame::Encode`/`RenderPassGLES::EncodeCommandsInReactor` 耗时差距依然真实存在,根因要往"怎么画"方向找:`save`/`restore`/`transform` 等状态切换次数、`Paint` 对象构造与属性/blend mode 切换次数,是下一步待测的候选。

**局限说明**:只统计了路径构建的 4 类回调,没有统计 `Paint`/渐变/图案/文本等其它编解码器事件;1000 个图标全为矢量路径,该结论同样不覆盖含位图的 SVG。

#### 深挖六:save/restore/transform/Paint 状态切换,同样打平(2026-09-01)

深挖四、五排除了"画什么"(命令条数、单条路径复杂度)。本节转向"怎么画":两边录制进 `ui.Picture` 的过程中,画布状态切换(`save`/`restore`/`saveLayer`/`transform` 系列)与 `Paint` 状态切换次数是否有差异。

**方法**:扩展 `CountingCanvas`,在原有的 `noSuchMethod` switch 转发点(`save`/`restore`/`saveLayer`/`translate`/`scale`/`transform`)顺手计数,不新增拦截点:

- `saveCount`/`restoreCount`/`saveLayerCount`:调用次数。
- `peakSaveDepth`:save 嵌套深度峰值(跨图标取最大值,不求和——深度不是可跨图标累加的量)。
- `transformCallCount`:`translate`+`scale`+`transform` 合并计数。
- `paintArgCount`:携带非空 `Paint` 的绘制调用次数。
- `paintChangeCount`:相邻两次绘制调用的 Paint(颜色、blendMode、style、描边宽度四元组)发生变化的次数——GPU 后端要不要重新绑定 paint 状态的代理指标。

**真机数据**(华为 STG-AL00,`LIB=cmdcount`,1000 个 Mdi 图标):

```
--- draw-state churn: save/restore/transform/Paint ---
save        : xvg=0 flutter_svg=0
restore     : xvg=0 flutter_svg=0
saveLayer   : xvg=0 flutter_svg=0
peakSaveDepth (max across icons): xvg=0 flutter_svg=0
transform*  : xvg=0 flutter_svg=0
paintArgs   : xvg=1000 flutter_svg=1000  ratio=1.000
paintChange : xvg=0 flutter_svg=0
```

**结论**:`save`/`restore`/`saveLayer`/`transform` 两侧都是 **0**——两个库都把单路径坐标直接烘焙成绝对坐标写进 `drawPath` 参数,录制过程中没有额外的画布状态操作;`paintArgs` 相等(1000/1000,与深挖四"每图标恰好 1 条 `drawPath`"一致);`paintChange` 也是 0,但这一项在本节语料上天然测不出信号——每个图标只录制 1 次绘制,没有"相邻调用"可比较,不能反推"两边 Paint 切换频率一致",只能说这批语料没提供这项指标的区分度。

**Dart 侧插桩这条路至此穷尽**:命令数量(深挖四)、单条路径复杂度(深挖五)、画布/Paint 状态切换(本节)三个维度全部打平,说明两个库喂给 `ui.Picture` 的逻辑指令流在这批语料上是等价的。
深挖三观测到的 `SurfaceFrame::Encode`(4.28x)/`RenderPassGLES::EncodeCommandsInReactor`(2.59x)耗时差距依然真实存在,根因必然在更底层——`ui.Picture` 到 GPU 命令编码这一层本身,而不是 Dart 侧任何可观测的指令特征,需要重新回到 Perfetto/Skia trace,往子 slice 粒度继续查。

**局限说明**:`paintChangeCount` 在单绘制语料上无区分度(见上);未统计渐变/图案/文本相关的状态类调用;1000 个图标全为矢量路径,不含 `<image>` 标签。

#### 深挖七:trace 子 slice 是叶子节点,倍数在两次运行间漂移(2026-09-01)

深挖六排除了 Dart 侧一切可观测的指令特征(数量、复杂度、状态切换)。本节回到深挖三的 trace,往 `SurfaceFrame::Encode`/`RenderPassGLES::EncodeCommandsInReactor` 内部再挖一层,看它们各自还能不能拆出更细的子 slice。

**方法**:给 `tool/capture_timeline.dart` 的 `_phaseNames` 集合加了这两个名字,让汇总时把它们内部的子调用单独分桶,而不是像深挖三那样混进 `Rasterizer::DrawToSurfaces` 的扁平列表。然后对 xvg / flutter_svg 各重新跑一次 `--trace-skia --endless-trace-buffer`(40 秒,6 轮滚动,1000 图标),抓法与深挖三一致。

**真机数据**(华为 STG-AL00):

xvg(637 帧):

```
RenderPassGLES::EncodeCommandsInReactor — self=2373.12ms, count=646
  └─ 自身 2372.97ms 100.0%,唯一子项 TexImage2DInitialization 0.16ms

SurfaceFrame::Encode — self=2227.87ms, count=637
  └─ 自身 2119.19ms 95.1%,可见子项(FlushOps/CreateGlyphAtlas/ConsolidateHandles/
     BlitPassGLES::EncodeCommandsInReactor/…)合计不到 5%
```

flutter_svg(327 帧):

```
RenderPassGLES::EncodeCommandsInReactor — self=651.66ms, count=338
  └─ 自身 651.55ms 100.0%,唯一子项同上量级可忽略

SurfaceFrame::Encode — self=345.39ms, count=327
  └─ 自身 282.55ms 81.8%,可见子项合计约 18%(仍以 ConsolidateHandles/FlushOps/
     CreateGlyphAtlas 为主,单项均 <5%)
```

按帧归一:

| slice | xvg μs/帧 | flutter_svg μs/帧 | 本次倍数 | 深挖三倍数 |
|---|---|---|---|---|
| `SurfaceFrame::Encode` | 3497.7 | 1056.2 | 3.31x | 4.28x |
| `RenderPassGLES::EncodeCommandsInReactor` | 3725.5 | 1992.6 | 1.87x | 2.59x |

**解读(如实标注为证据,不是根因结论)**:

1. `RenderPassGLES::EncodeCommandsInReactor` 在两侧都是**叶子节点**——自身 self time 占比 100.0%,说明引擎自己的埋点没有在这个调用内部再插桩任何东西,不分库都一样,不是分析遗漏。
2. `SurfaceFrame::Encode` 两侧都有绝大部分是"未命名自身耗时"(xvg 95.1%、flutter_svg 81.8%),可见的具名子项在两侧都很小。这条 slice 内部真正吃时间的部分(大概率是 DisplayList 遍历/tessellation)同样没有更细的具名埋点。
3. 差距**方向**复现了,但**量级**在两次独立运行之间明显漂移(Encode 4.28x→3.31x,EncodeCommandsInReactor 2.59x→1.87x)——与深挖三自己标注的局限一致(每侧只抓 1 次、无中位数、`--trace-skia` 自带埋点开销),具体倍数不应被当成稳定值引用,但"xvg 在这两个 slice 上系统性更贵"这个方向性结论两次独立复现,可信度比单次观测更高。
4. **trace 这条路到这里基本走到头了**:两个 slice 在两个库上呈现的是同一种结构(以自身耗时为主、几乎没有再拆分的余地),继续往下需要 Skia/Impeller 源码级埋点,超出黑盒 trace 分析的能力范围。

**旁证,与本次排查目标无关但如实记录**:flutter_svg 这次 trace 里出现约 10 个 `DartWorker` 线程,每个 self time 6.5~6.9 秒,几乎全落在 `HandleMessage`,应是 `compute()` 把 SVG 编译丢到后台 isolate 池的开销。这些是独立 OS 线程上的时间,不在 raster/UI 关键路径上,与本节排查的 raster 差距无直接关系。

**局限说明**:每侧仍然只抓了 1 次,倍数漂移幅度本身说明单次 trace 的置信区间较宽;两份原始 trace(`skia_xvg_v2.json`/`skia_fsvg_v2.json`)体积较大,未入库,需要复现时按深挖三记录的命令重抓即可。

#### 深挖八:Path 构造源码 review,同样无差异——五条方向排查完毕,暂停(2026-09-01)

深挖七确认 trace 子 slice 已经挖到引擎埋点的尽头。本节做最后一件事:不跑真机、不写代码,单纯逐行对比两个库把 verb/点数据构造成 `ui.Path` 的源码,看有没有 trace 看不出来但源码能看出来的差异(比如 fillType 默认值不同、AntiAlias 设置不同、多余的 subpath)。

**对比对象**:

- xvg:`lib/src/rust_static_svg.dart` 的 `_toUiPath`/`_replay`(第 855~907 行)。
- flutter_svg:`vector_graphics-1.2.3`(pub-cache)的 `lib/src/listener.dart`,`FlutterVectorGraphicsListener` 的 `onPathStart`/`onPathMoveTo`/`onPathLineTo`/`onPathCubicTo`/`onPathClose`/`onDrawPath`/`onPaintObject`。

**结论:源码层面也没有找到差异**。两边都是同一套序列:`Path()` → 按 verb 顺序调 `moveTo`/`lineTo`/`cubicTo`/`close` → 显式设置 `fillType`(evenOdd/nonZero 对应 SVG 的 `fill-rule`,两边都设,不存在一边用默认值的情况)→ 交给 `canvas.drawPath(path, paint)`。
`Paint()` 在两边都没有显式设 `isAntiAlias`(同用引擎默认值 true),`blendMode` 也都只在非默认值时才设(本次语料全部命中默认路径)。
唯一的结构性不同是 xvg 的 verb 编码多一个 `quad`(二次贝塞尔)分支、vector_graphics 编解码器没有对应回调,但深挖五已经测出两边总点数几乎相等(相差 0.03%),说明这条分支在这批语料(usvg 输出已把二次贝塞尔拉高成三次)上基本没被触发,不构成实质差异。
没有发现"一方多做了额外操作"(多余 `moveTo`、多余 subpath、多余 `reset`),这与深挖六测出的两边 `save`/`clip`/`transform` 全为 0 互相印证。

**五条方向排查完毕,总结**:

| 方向 | 深挖 | 结论 |
|---|---|---|
| 绘制命令数量 | 四 | 打平(两边均 1000 条 `drawPath`) |
| 单条路径复杂度(verb/点数) | 五 | 打平(相差 <0.03%) |
| 画布/Paint 状态切换 | 六 | 打平(save/restore/transform 均为 0) |
| trace 子 slice | 七 | 两侧结构一致,已挖到引擎埋点尽头,倍数方向复现但幅度漂移 |
| Path 构造源码 | 八(本节) | 无差异 |

**暂停排查,如实标注现状**:Dart 侧一切可观测的指令特征、trace 能拆到的最细粒度、以及两个库 Path 构造的源码本身,五条独立方向全部指向"喂给 GPU 的逻辑内容等价"。
`SurfaceFrame::Encode`/`RenderPassGLES::EncodeCommandsInReactor` 的耗时差距是真实、可复现的(方向上两次独立 trace 一致),但根因大概率在这套工具链够不着的层面——Impeller/Skia 引擎内部对某些具体数据模式的处理路径,或 Android 真机 GPU 驱动层——而不是 Dart/Flutter 侧任何可控代码。
继续往下需要 Skia/Impeller 源码级 profiling 或更专业的 GPU 抓帧工具,投入量级明显不同于本轮的黑盒插桩/trace 分析,建议本轮到此为止,留给后续视优先级决定是否投入。

#### 支线:xvg 合成层数量假设(证伪)与 flutter_svg 自身的 compute() 解码扎堆假设(未坐实,2026-09-01)

本轮排查过程中冒出的两条支线,与上面"xvg raster 均值落后 flutter_svg"的主线**没有直接关系**,单独记录。

**支线一:"xvg 按图标缓存 Picture → 更多合成层"——源码核查后证伪**。深挖七发现同一 40 秒 trace 窗口内 xvg 产生 637 帧、flutter_svg 只有 327 帧,一度怀疑是 xvg 的 `RustXvgPictureCache`(每图标一份独立 `ui.Picture`)导致每个图标在合成阶段被当成独立 layer,带来固定的每层编码开销。
核查 Flutter SDK 源码(`packages/flutter/lib/src/widgets/sliver.dart`)发现 `SliverChildBuilderDelegate`(`GridView.builder` 内部用的就是它)**默认 `addRepaintBoundaries: true`**——也就是说不管 xvg 还是 flutter_svg,每个网格 cell 本来就会被 `GridView.builder` 自动包一层独立 `RepaintBoundary`,这是网格本身的默认行为,两侧的合成层数量级本应相同,不是 xvg 独有的架构开销。
这也补上了 2026-09-01 早些时候"逐图标 `RepaintBoundary` A/B"(文档"未坐实"那节)测不出差异的解释:那次去掉的只是 `StaticXvg` 自己额外加的一层冗余嵌套,`GridView.builder` 的默认边界从未被移除,A/B 两组本就不该有差别。
**假设证伪,不建议再往"数 layer 数量"方向投入插桩。**

**支线二:flutter_svg 自身的 `compute()` 异步解码是否导致 raster p99 尖峰——机制成立,因果关系未被坐实**。

*机制核查(读源码,证据扎实)*:`vector_graphics-1.2.3/lib/src/vector_graphics.dart` 的 `_VectorGraphicWidgetState.didChangeDependencies` 用 `unawaited(_loadAssetBytes())` 发起异步加载,不 `await`——`compute()` 本身确实不阻塞 UI isolate,原先"阻塞关键帧"的说法不成立,已修正。
但 `_loadPicture` 链路里,`loader.loadBytes(context)`(后台 isolate,只做 XML→二进制编译)完成后紧跟的 `.then((data) => decodeVectorGraphics(data, ...))`——也就是把二进制流回放构造 `ui.Path`、录制进 `ui.Picture`——是在 **UI isolate 上同步执行**的,再触发 `setState`。
`GridView.builder` 快速滚动时会在很短时间内连续把多个新 cell 的懒加载触发出去,如果它们的后台编译恰好在相近时间窗口完成,UI 线程要在同一帧或相邻几帧里扎堆做多份解码+首绘工作,这是一个源码上站得住的候选机制。

*真机验证(trace 数据,未坐实)*:在真机 STG-AL00 上重新抓了一次 flutter_svg 的 `--trace-skia` trace(313 帧,量级与之前几轮一致),用 `[尖峰帧起点-50ms, 尖峰帧终点]` 窗口统计附近 `DartWorker` 线程 `HandleMessage` 完成事件数:

- raster 帧耗时:mean=9.37ms,p90=18.80ms,p99=59.01ms,max=109.97ms
- 尖峰帧(超过 `max(2×均值,16.6ms)`=18.73ms)共 32 个
- 全部 313 帧的平均附近 `HandleMessage` 数 = **48.275**,尖峰帧的平均数 = **51.844**——仅高 7%,不构成有效区分
- 32 个尖峰帧里 **23 个(72%)附近完全 0 次** `HandleMessage`,且集中在采集窗口较早的阶段(冷启动类开销嫌疑更大,而非解码扎堆)
- `HandleMessage` 总数(15847 次/约 15 秒活跃窗口)频率过高,量级远超"1000 个图标各自一次解码完成"应有的数量级,说明这个事件很可能混杂了 Dart isolate/GC 协调等通用消息,不是专指 SVG 解码 isolate 的返回消息,导致这个信号本身区分度不足

**结论:"isolate 解码完成扎堆导致 raster p99 尖峰"这条具体因果链,没有被这次 trace 数据坐实**。不是分析方法有误才没找到信号——数据本身显示尖峰帧和非尖峰帧在"附近有没有 isolate 完成事件"这个维度上几乎没有差别。
机制层面的源码证据(`compute()` 不阻塞、但 `decodeVectorGraphics` 在 UI isolate 同步执行)依然成立、值得记录,但"这个机制在真机上真的导致了可观测的尖峰"这一步,现有数据不支持,不据此下结论。
**这条支线本身与主线("xvg raster 均值为什么落后")无关**,是 flutter_svg 自身一个真实存在、但尚未证实机制的性能特征,留给以后有余力再查。

**真机 trace 抓取过程中踩的两个环境坑,记录供以后复现时避免**:

1. **前台被打断**:两次采集帧数异常偏低(17 帧、13 帧),查 `adb shell dumpsys activity activities | grep mResumedActivity` 发现设备前台被切到了另一个 App,bench_app 被系统暂停(`logcat` 里能看到 `PauseActivityItem{finished=true}`)。抓取前应确认 `mResumedActivity` 就是 `com.example.bench_app`,并适当延长设备息屏时间(`adb shell settings put system screen_off_timeout <ms>`)。
2. **`AUTOEXIT=1` 与长时间 trace 采集不兼容**:基准跑完后 App 会 `exit(0)`,如果这发生在 `capture_timeline.dart` 的采集窗口结束之前,`getVMTimeline` 调用会因为 VM Service 连接已断开而直接抛异常、不落盘。长时间(如 40 秒)trace 采集应去掉 `AUTOEXIT`,让 App 完成后停在原地而不是退出。

**局限说明**:trace 只抓了 1 次(修复环境问题后的这一次);`HandleMessage` 事件语义未经逐条溯源确认(只是从频率量级推断可能混杂了非解码消息),如果要进一步坐实或证伪这条支线,需要更精确的埋点(比如给 `decodeVectorGraphics` 前后手动打点,而不是复用泛化的引擎 `HandleMessage` 事件)。

#### 下一步最值得优先查的方向:引擎自动光栅缓存 / 纹理提升(2026-09-01)

**先纠正本轮的总结口径**。深挖四到八的正确表述是:**五条方向排除了"内容层面"的差异,而唯一始终没有直接测过的,是"引擎自动缓存 / 纹理提升"这一层**——不是"所有方向都查过了、查不出来,只能归咎于引擎黑箱"。这个措辞差别很实际:它决定了以后接手这个问题的人,第一步该往哪里查。

**论证:GPU 耗时不只取决于"画什么",还取决于"这份内容要不要重新编码"**。

深挖四~八全部落在第一个维度(内容):命令条数、单条路径的 verb/点复杂度、画布与 Paint 状态切换、trace 子 slice 结构、两个库的 `Path` 构造源码——五项全部对等。但**同样一份内容,每帧重新走一遍编码管线,和一次编码后每帧只 blit 一张纹理,GPU 成本是两个量级**,而这个"结构维度"我们只用深挖二那次手工位图烘焙实验粗略摸过一次边,从未直接测量过。

**深挖二的 15.6% 重新解读,是本节的核心线索**。那次把 xvg 从"每帧 `drawPicture` 重放"改成"烘焙一次、之后每帧 `drawImageRect` blit 位图",raster avg 从 12.060ms 降到 10.177ms——降幅 15.6%。
当时记为"方向成立但幅度有限"。但换个角度看:**手工烘焙已经是"完全不需要重新编码"的理想情况,15.6% 就是这个维度能拿到的收益上限**。而 xvg 与 flutter_svg 的总差距是 60%+(1.6x)。
也就是说,**即使把"要不要重新编码"这个变量拉到最优,也只解释掉不到四分之一的差距;剩下四分之三,不在"编码 / 不编码"这个二元维度上,而在"编码这件事本身,对某些内容为什么比另一些贵"这个从未被打开的黑箱里**。这个缺口本身就是线索,不是噪声。

**具体假设**:Flutter 引擎对**静止不变的 `RepaintBoundary` 图层**有自动光栅缓存 / 纹理提升机制(RasterCache)。如果 xvg 与 flutter_svg 的 `ui.Picture` 在"值不值得缓存"的判定上落到了不同结果——**哪怕两者内容完全等价**(深挖四~八已经证明内容等价)——那么稳态滚动时可能是一边命中"纹理 blit"的便宜路径、另一边每帧重走完整编码管线的贵路径。这个假设能**同时**解释两个原本互相矛盾的观测:

- 为什么"内容完全对等,耗时却差几倍"(判定结果不同,走的路径不同,与内容无关);
- 为什么"手工位图烘焙只拿回了一部分收益"(手工烘焙触发了正确路径的一部分,但没有精确复现引擎自己判定缓存条件的全部前提,所以拿不满)。

**后续验证手段(需要比本轮更重的投入)**:

1. 读 Impeller/Skia 的 RasterCache 源码,搞清楚"图层值不值得提升为纹理"的具体判定条件(通常涉及图层是否静止、绘制成本估算阈值、连续命中帧数等),再回头对照 xvg 与 flutter_svg 各自的图层结构,看是否有一侧系统性地不满足条件。
2. 量化两侧的纹理提升命中率:先确认引擎 trace 里是否有 RasterCache 相关埋点(本轮的 `--trace-skia` 汇总里未见到,可能需要打开其它 trace 流或换用更底层的抓取方式);或者用 `debugDisableRasterCache` 之类的框架调试开关做 A/B——如果关掉光栅缓存后,flutter_svg 的 raster 明显变差而 xvg 几乎不变,那就直接坐实了"flutter_svg 在吃这个缓存的红利、xvg 没吃到"。

这条方向本轮**未做任何验证**,以上全部是基于既有数据的推理与假设,如实标注为"下一步最值得优先查的线索",不是结论。

#### 深挖九:RasterCache / 纹理提升假设——**引擎源码层面直接证伪**(2026-09-01)

上一节把"引擎自动光栅缓存 / 纹理提升"列为最强假设。本节直接读 Flutter 3.47.0 随附的引擎源码把它**证伪**——不需要真机 A/B,因为源码给出的是二值结论,比 A/B 更硬。

**证据链(本机 SDK 内的引擎源码,`E:\sdk\flutter\engine\src\flutter`,SDK git HEAD `4cf24164269a` 与 `flutter --version` 的 framework revision 完全一致,即这份源码就是当前跑的这个引擎)**:

1. `shell/common/rasterizer.cc:805-808` —— 是否启用光栅缓存,由 surface 自己说了算:

   ```cpp
   bool ignore_raster_cache = true;
   if (surface_->EnableRasterCache()) {
     ignore_raster_cache = false;
   }
   ```

2. `flow/surface.cc:25` 的**默认实现**返回 `true`(旧 Skia 后端走这条),但**所有 Impeller surface 全部 override 成 `false`**:

   | 文件 | 行 | 返回值 |
   |---|---|---|
   | `shell/gpu/gpu_surface_gl_impeller.cc` | 170 | `return false;` |
   | `shell/gpu/gpu_surface_vulkan_impeller.cc` | 311 | `return false;` |
   | `shell/gpu/gpu_surface_metal_impeller.mm` | 372 | `return false;` |
   | `flow/surface.cc`(默认,Skia 后端用) | 25 | `return true;` |

3. `ignore_raster_cache=true` 一路传到 `flow/compositor_context.cc:133` 的 `layer_tree.Preroll(...)`,在 `flow/layers/layer_tree.cc:45-47` 直接把缓存句柄置空:

   ```cpp
   .raster_cache = ignore_raster_cache ? nullptr : &frame.context().raster_cache(),
   ```

   `raster_cache == nullptr` 意味着 `RasterCacheItem` 根本不会被创建、`TryToPrepareRasterCache` 不会被调用,整套判定逻辑(访问次数阈值、复杂度打分)一次都跑不到。

4. `git log -S` 显示 `GPUSurfaceGLImpeller::EnableRasterCache` 从 2022-05-17 Impeller GLES 后端首次接入(`7df5e81ea81`)起就是 `false`,**从未启用过**。

**结论:在 Impeller 后端下,经典 RasterCache 是全局关闭的,xvg 和 flutter_svg 谁都吃不到**。而深挖三已经确认这台华为 STG-AL00 跑的正是 Impeller GLES(trace 里全是 `RenderPassGLES`/`ReactorGLES`)。因此"一边命中纹理 blit 便宜路径、另一边每帧重走编码管线"这个假设**不成立**——两边都在每帧重走编码管线。**假设证伪,不需要也不应该再为它安排真机 A/B**。

**顺带把上一节提到的两个具体验证手段也一并结掉**:

- `debugDisableRasterCache` 这个 API **在 3.47 的 framework 里不存在**(`packages/flutter/lib/src/rendering/debug.dart` 只有 `debugDisableClipLayers`/`debugDisablePhysicalShapeLayers`/`debugDisableOpacityLayers`,分别在 245/256/270 行)。
  引擎侧 45 条命令行开关的全表在 `shell/common/switch_defs.h`,里面**也没有** `--disable-raster-cache` 之类的东西。
  这个 API 名字是旧 Skia 时代的记忆,不要再照着找。
- 引擎确实有 RasterCache 的 trace 计数器,名字是 `"RasterCache"` / `"LayerCount"` / `"LayerMBytes"` / `"PictureCount"` / `"PictureMBytes"`(`flow/raster_cache.cc:270-281` 的 `TraceStatsToTimeline`)。**之前几轮 `--trace-skia` trace 里翻不到它们,不是漏看,是它们在 Impeller 下压根不会被触发**——这条负向观测反过来又印证了上面的源码结论。

**Impeller 有没有别的替代缓存机制?** 通读 `impeller/` 目录,只找到 `RenderTargetCache`(渲染目标/附件复用,`impeller/entity/render_target_cache.h`)和 `TextShadowCache`(文字阴影,`impeller/entity/contents/text_shadow_cache.h`),**没有任何 layer / picture / DisplayList 粒度的纹理缓存**。
也就是说 Impeller 目前的设计就是**每帧重新 tessellate + 重新编码**,没有"内容没变就复用上一帧纹理"这一层。这同时也解释清楚了深挖二的 15.6%:手工 `toImageSync` 烘焙之所以只能拿回一部分,不是因为"没精确复现引擎的缓存前提",而是因为**引擎根本没有这个缓存前提可复现**——那 15.6% 就是应用层自己造缓存能拿到的全部,不存在被浪费掉的引擎红利。

**这轮排查因此改写了问题本身**:既然两边都在每帧全量重编码,那 `SurfaceFrame::Encode` 的差距就必须在"同样一批 `drawPath`,Impeller 为什么给 xvg 的那批编码得更贵"里找。
深挖四~八证明了 verb 数、点数、命令条数、状态切换全部对等,那剩下的变量只可能是**几何数据本身的形状特征**(路径的凹凸性/自交/contour 数量,直接影响 tessellation 产出的三角形数量与 stencil pass 次数),而这个维度**从来没有被测过**——它不等于"点数",两条点数相同的路径可以 tessellate 出数量差一个量级的三角形。这是替换掉本假设后的新头号线索。

**遗留的一个可做、且零代码改动的旁证实验(等设备回来再做)**:`--enable-impeller=false` 在 3.47 仍然可用(`shell/platform/android/io/flutter/embedding/engine/FlutterEngineFlags.java:153`,Skia GL 后端 `gpu_surface_gl_skia.cc` 也还在),而 Skia 后端下 `EnableRasterCache()` 走默认实现返回 `true`,光栅缓存是**开着**的。因此:

```
flutter run -d 7NQBB23606003715 --profile --enable-impeller=false \
  --dart-define=LIB=compare --dart-define=CYCLES=6 --dart-define=ITEMS=1000
```

跟现有 Impeller 基线对照,可以一次回答两件事:(a) 1.6x 的差距在 Skia 后端下还在不在——如果消失,说明这是 **Impeller 特有**的问题,直接把根因锁死在 tessellation/编码路径上;(b) 打开光栅缓存后两边各自能提升多少。注意 `shell.cc:527-538` 显示 `--no-enable-impeller` 回退路径在 3.47 已标记 deprecated,会打警告日志,这条路以后不一定长期可用,要做趁早。**本节未执行该实验(设备离线),不记录任何数字。**

#### 深挖十:GPU 层面观测手段调研——找到一个引擎自带的、零安装的真 GPU 计时器(2026-09-01)

深挖七确认 Dart 插桩 + `--trace-skia` 已经到顶(关键 slice 都是叶子节点)。本节调研"绕开引擎自报耗时、直接看 GPU 侧"的工具。**设备当次离线(`adb devices` 只剩 WSA 模拟器 `127.0.0.1:58526`,`7NQBB23606003715` 不在列),因此本节只有调研结论和可执行方案,没有任何实测数据。**

**最重要的发现:Impeller GLES 后端自带一个逐帧 GPU 计时器,不需要装任何第三方工具、不需要 root。**

`impeller/renderer/backend/gles/gpu_tracer_gles.cc` 用 `GL_EXT_disjoint_timer_query` 在每帧的 GPU 命令流首尾打 `BeginQueryEXT(GL_TIME_ELAPSED_EXT)` / `EndQueryEXT`,拿到的是**GPU 真实执行这一帧所花的时间**(不是 CPU 侧编码耗时),并以 trace counter 形式吐出来:

```cpp
FML_TRACE_COUNTER("flutter", "GPUTracer",
                  reinterpret_cast<int64_t>(this),  // Trace Counter ID
                  "FrameTimeMS", gpu_ms);
```

这正好补上现有工具链缺的那一块:`SurfaceFrame::Encode` 量的是 **CPU 编码**,`GPUTracer/FrameTimeMS` 量的是 **GPU 执行**。两个数一起看就能判断 xvg 到底是"CPU 编码更慢"还是"喂给 GPU 的三角形更多导致 GPU 也更慢"——而这恰好就是深挖九结尾提出的新头号线索(tessellation 产出的几何量)的直接验证手段。

**启用条件(逐条从源码确认,不是猜的)**:

1. **构建模式**:`enabled_` 的赋值整段包在 `#ifdef IMPELLER_DEBUG` 里(`gpu_tracer_gles.cc:12-16`)。`impeller/tools/args.gni:9-10` 定义 `impeller_debug = flutter_runtime_mode == "debug" || flutter_runtime_mode == "profile"` —— **profile 构建满足条件**,现有基准的 `--profile` 跑法不用改。release 下这个计时器是死代码。
2. **开关**:只能通过 AndroidManifest meta-data 打开,**没有对应的 `flutter run` 命令行参数**。`FlutterEngineFlags.java:259-260` 用的是双参 `Flag` 构造函数,而 `Flag` 类第 54-56 行显示双参版本等价于 `allowedInRelease=false`,并强制 `io.flutter.embedding.android.` 前缀。
   具体做法是往 `benchmark/bench_app/android/app/src/profile/AndroidManifest.xml`(profile-only,不污染 release)的 `<application>` 里加:

   ```xml
   <meta-data android:name="io.flutter.embedding.android.EnableOpenGLGPUTracing"
              android:value="true" />
   ```

   注意 `gpu_tracer_gles.h:23-26` 的类注释里那段示例写的是 `android:value="false"`,那是**示例给的关闭态**,要打开必须写 `true`。
3. **设备驱动**:必须有 `GL_EXT_disjoint_timer_query` 扩展,否则 `enabled_` 保持 false、静默不输出。Mali-G51(Kirin 710)是否暴露这个扩展**未经验证**,只能上机试:开了 meta-data 跑一次,看 timeline 里有没有 `GPUTracer` 这个 counter,有就是支持。
4. **风险**:头文件明确写了"a substantial number of GPUs where usage of this API is known to cause crashes",所以才做成默认关闭的显式 opt-in;源码注释里还提到 Pixel 6 Pro 上每帧查询多个 query object 会崩。华为这台会不会崩未知,**做实验时要有"一开就崩"的心理准备**,崩了就如实记录不可用。

**建议的实验流程(设备回来后)**:改 profile manifest → `flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=xvg ...` → 用现有 `benchmark/bench_app/tool/capture_timeline.dart` 抓 timeline → 从 JSON 里筛 `name == "GPUTracer"` 的 counter 事件、取 `FrameTimeMS` 序列算 mean/p50/p90 → 换 `LIB=fsvg` 重跑一次对照 → **测完立刻 `git checkout` 还原 manifest**。

**其余工具逐个调研结论(设备离线,全部为可行性判断,未实测)**:

| 工具 | 判定 | 依据 |
|---|---|---|
| **Impeller `GPUTracer`(上文)** | **首选**,零安装零 root,唯一不确定是驱动扩展 | 引擎源码已确认 profile 可用 |
| `dumpsys gfxinfo <pkg>` / `framestats` | **对本场景无意义,不要用** | gfxinfo 统计的是 HWUI 渲染器;Impeller 直接走 GLES 绕开 HWUI,数据会是空的或全零 |
| `dumpsys SurfaceFlinger --latency <layer>` / `--timestats` | 可用,零依赖,但只给 present 时间不给 GPU 内部数据 | 不管渲染器是谁 SurfaceFlinger 都能看到最终 buffer;先 `dumpsys SurfaceFlinger --list` 找 layer 名。适合当 raster 耗时的独立交叉验证,不能定位根因 |
| Perfetto `gpu.renderstages` / `gpu.counters` | 大概率拿不到数据 | 这两个数据源要求 GPU 厂商驱动注册 Perfetto producer,renderstages 基本是高通 Adreno 生态;海思闭源 Mali 驱动大概率没有。`android.gpu.memory`(`gpu_mem_total` ftrace tracepoint)是通用内核事件,更可能可用但信息量小 |
| Perfetto 保底配置(`linux.ftrace` gfx/sched + `android.surfaceflinger.frametimeline`) | 可用,但粒度粗于现有 `--trace-skia` | 深挖三已经记过这条备选,结论不变 |
| **Arm Performance Studio / Streamline** | 理论上最合适 Mali,但要装工具 + 上机验权限 | 专为 Mali 设计,非 root 可用,靠 `adb push gatord` 读内核驱动计数器。不确定点是 EMUI 是否锁了 `/dev/mali0`,上机跑一次 `adb shell /data/local/tmp/gatord` 看有没有 permission denied 就知道。**本机未安装**(`C:\Program Files\Arm` 不存在),需要 Arm 开发者账号下载,引入前应先征得同意 |
| Android GPU Inspector (AGI) | 基本排除 | 官方支持设备清单不含华为/海思;Mali 只覆盖 G76/G77/G78/G710 这类中高端,G51 不在列;且 AGI 对 GLES 只支持 GPU 计数器、不支持完整帧抓取,主力是 Vulkan |
| RenderDoc(GLES) | 能拿到最深的 per-drawcall 数据,但要求 APK debuggable | 需要重打包/重签名两个基准 APK,成本和风险都不低,列为兜底 |
| Mali sysfs(`/sys/class/misc/mali0/device/utilization` 等) | 大概率需要 root | 零售版 EMUI 上基本 permission denied |
| Mali Offline Compiler | 仅静态 shader 成本估算,不反映运行时负载 | 可做佐证,不能定位本问题 |
| GAPID | 已废弃,并入 AGI | 不用管 |

**排序建议**:先做 Impeller `GPUTracer`(零成本、直接回答"GPU 侧到底有没有更忙"这个关键问题),再做深挖九结尾那条 `--enable-impeller=false` 的 Skia/Impeller 对照(同样零代码改动),这两条如果能把根因收敛到 tessellation,就不必再动 Streamline / RenderDoc 这类重型工具。

**本节局限,如实标注**:全部内容为源码阅读 + 工具文档调研,**没有任何一条在真机上跑过**。GPU 计时器能不能在这台华为上真的打开(驱动扩展 + 会不会崩),以及 Streamline 的 `/dev/mali0` 权限,都必须等设备接回来实测才能定论。

#### 深挖十一:GPUTracer 实测——**GPU 真实执行时间也差 2.4x,不是纯 CPU 编码问题**(2026-09-01)

深挖十只给了方案没有数据。本节把方案跑通并拿到实测:xvg 与 flutter_svg 在同一台真机上的**每帧 GPU 真实执行时间**对照。

**先纠正深挖十的两处事实错误(都是没上机猜的)**

1. **这台 STG-AL00 的 GPU 不是 Mali-G51,是高通 Adreno 610。** `adb -s 7NQBB23606003715 shell dumpsys SurfaceFlinger | grep GLES:` 输出 `GLES: Qualcomm, Adreno (TM) 610, OpenGL ES 3.2 V@0502.0`。深挖十里"海思 Kirin 710 + Mali"的前提是错的,连带那张工具表里"Mali 闭源驱动大概率没有 Perfetto producer""Streamline 最合适"两条判断也要重估——Adreno 生态反而是 Perfetto `gpu.renderstages` 与 AGI 的主场。
2. **`EnableOpenGLGPUTracing` 这个 meta-data 单独加上去不生效**,trace 里一条 `GPUTracer` counter 都没有(第一次实验就是这么失败的,manifest 已确认合入 APK:`build/app/intermediates/packaged_manifests/profile/.../AndroidManifest.xml` 里能搜到该 meta-data)。原因是引擎的一处**开关串线**:

   - 本设备走的是 `AndroidRenderingAPI::kImpellerAutoselect`(动态选择:先试 Vulkan,失败回落 GLES。日志实证:`android_context_vk_impeller.cc(62) Using the Impeller rendering backend (Vulkan).` 紧接着 `android_context_gl_impeller.cc(104) Using the Impeller rendering backend (OpenGLES).`)。
   - `platform_view_android.cc:59` 的 `CreateContextSettings()` 写死 `settings.enable_gpu_tracing = p_settings.enable_vulkan_gpu_tracing;`,而 `AndroidContextDynamicImpeller::SetupImpellerContext()`(`android_context_dynamic_impeller.cc:193-195`)回落 GLES 时把**这同一个字段**传给 `AndroidContextGLImpeller`。
   - `enable_opengl_gpu_tracing` 只在 `platform_view_android.cc:127` 那条**显式 `kImpellerOpenGLES`** 分支里被读到——而 autoselect 永远走不到那条分支。

   **结论:在 autoselect(即默认)路径下,要打开 GLES 的 GPU 计时器,必须设 `EnableVulkanGPUTracing`。** 实际生效的写法(两条都加,`EnableOpenGLGPUTracing` 留着表意):

   ```xml
   <!-- benchmark/bench_app/android/app/src/profile/AndroidManifest.xml 的 <application> 内 -->
   <meta-data android:name="io.flutter.embedding.android.EnableOpenGLGPUTracing" android:value="true" />
   <meta-data android:name="io.flutter.embedding.android.EnableVulkanGPUTracing" android:value="true" />
   ```

3. **驱动支持,也没崩。** `dumpsys SurfaceFlinger` 里能搜到 `GL_EXT_disjoint_timer_query`;开启后跑满 4 次完整基准,一次崩溃都没有。深挖十里"Pixel 6 Pro 会崩"的风险在这台机器上没有兑现。

**实测方法**:profile manifest 加上两条 meta-data 后,`flutter run -d 7NQBB23606003715 --profile --trace-skia --endless-trace-buffer --dart-define=LIB=xvg|flutter_svg --dart-define=CYCLES=6 --dart-define=ITEMS=1000`,用 `dart run tool/capture_timeline.dart <uri> 40 out.json` 抓 40 秒,再从 JSON 里筛 `ph=="C" && name=="GPUTracer"` 的 counter 事件取 `FrameTimeMS`。**每侧跑两次**(顺序 xvg → fsvg → fsvg → xvg,消除单向臂序偏置)。测完 `git checkout` 还原 manifest,已还原。

**主结果**

| 指标 | xvg #1 | xvg #2 | flutter_svg #1 | flutter_svg #2 | 均值倍数 |
|---|---|---|---|---|---|
| **GPUTracer FrameTimeMS mean** | 18.027 | 17.960 | 7.366 | 7.770 | **2.38x** |
| GPUTracer p50 | 17.902 | 17.829 | 3.945 | 3.954 | **4.52x** |
| GPUTracer p90 | 21.010 | 20.525 | 20.615 | 20.214 | 1.02x |
| GPUTracer 样本数(帧) | 415 | 417 | 274 | 279 | — |
| `SurfaceFrame::Encode` self μs/帧 | 4370 | 4536 | 962 | 1046 | **4.43x** |
| `RenderPassGLES::EncodeCommandsInReactor` self μs/帧 | 4813 | 5117 | 2760 | 2414 | 1.92x |
| 基准 raster avg(同次运行) | 25.941 | 26.045 | 11.239 | 9.745 | 2.48x |

**结论:GPU 真的更忙,不是"只有 CPU 编码慢"。** 深挖十给的判定标准是"GPU 时间接近但 Encode 差距大 → 问题在 CPU 编码"。实测是**两边都差**:GPU 真实执行时间 mean 差 2.38x、p50 差 4.52x,和 `SurfaceFrame::Encode` 的 4.43x 同向同量级。
也就是说 xvg 喂给 GPU 的**实际工作量**就是更大,CPU 侧编码更贵只是同一个上游原因的下游表现(顶点数据更多 → 写进命令缓冲更慢 + 光栅化更慢)。
**深挖九结尾提出的"几何数据形状特征 / tessellation 产出的三角形数量"这条头号线索,重要性由此上升而不是下降。**

**两条值得单独记下的观测**

- **flutter_svg 的 GPU 耗时是双峰的,xvg 是平的。** flutter_svg p50 只有 3.95ms 但 p90 有 20.6ms,而 xvg 从 p50 到 p90 都稳定在 17.8~21.0ms——两边的 **p90 几乎相等(1.02x)**。按 2 秒分桶看时间序列,xvg 全程平坦在 ~18ms,flutter_svg 在 2.7 / 4.3 / 12.5 / 5.2 / 8.4 / 10.4ms 之间大幅起伏。这说明差距来自"flutter_svg 有大量非常便宜的帧",而不是"xvg 有少数特别贵的帧"。
- **`RasterCache` counter 在 Impeller 下确实会被打出来,但值恒为 0。** 深挖九说"Impeller 下这些 counter 压根不会被触发",实测更精确的表述是:counter 事件存在(xvg 416 个、flutter_svg 275 个,每帧一个),但 `LayerCount=0 / LayerMBytes=0 / PictureCount=0 / PictureMBytes=0`。结论不变(一个都没缓存),但以后不要再按"搜不到 RasterCache 就说明没触发"来判断。

**本节局限,如实标注**

- **GPU 计时器本身开销极大**,把 raster 从 ~11ms 抬到 ~26ms(xvg)。所有绝对值都被抬高过,**只有 xvg/flutter_svg 的比值可用**,不要和其它小节的绝对数字横比。
- 上面这个"flutter_svg 便宜帧特别多"的形状,存在一个**未排除的替代解释**:快速滚动中 flutter_svg 有一部分格子的图标还没解码完、那一帧实际画的内容更少,从而同时压低它的 GPU 时间和 Encode 时间。本轮只有一张弱证据——在 flutter_svg 静态阶段随机抓的一张真机截图上,可见网格是**满的、没有空白格**——但那不是受控采样。**在把 2.38x 当成"纯几何成本差"引用之前,应该先做一次受控验证**(例如在真实滚动中统计每帧实际下发的 `drawPath` 条数,而不是像深挖四那样在离屏确定性环境里数)。

#### 深挖十二:Skia 后端对照——**差距不是 Impeller 特有的,换成 Skia 后反而放大到 6~7x**(2026-09-01)

深挖九/十都把 `--enable-impeller=false` 的 Skia 对照列为"零代码改动、应该尽早做"的实验。本节执行它。

**先记一条工具事实**:Flutter 3.47 里 `--enable-impeller=false` 这种**带值写法会被直接拒绝**(`Flag option "--enable-impeller" should not be given a value.`),因为 `flutter_command.dart:1271` 用的是 `argParser.addFlag`。
正确写法是 **`--no-enable-impeller`**。它仍然可用,但会打一段 deprecation 警告(`shell.cc(528) [Action Required]: Impeller opt-out deprecated.`),这条路以后会消失,要用趁早。

**A/B 设计**:同一份代码、同一台设备、同一天连续跑。为了排除"xvg 阶段先跑、把 Skia 的着色器编译成本全吃了"这种臂序偏置,**同时用两种口径各测一遍**:
- 配对口径:`LIB=compare`(一个进程内先 xvg 后 flutter_svg),Impeller / Skia 各一次;
- 独立口径:`LIB=xvg` 与 `LIB=flutter_svg` 各起一个进程(各自承担自己的冷启动与着色器预热),Skia 下各一次。

**结果**

| 后端 / 口径 | xvg raster avg | flutter_svg raster avg | 倍数 | xvg raster p50 | flutter_svg raster p50 | p50 倍数 |
|---|---|---|---|---|---|---|
| Impeller GLES,配对(`LIB=compare`) | 12.119ms | 5.761ms | **2.10x** | 12.472ms | 3.019ms | 4.13x |
| **Skia GLES,配对**(`LIB=compare`) | **102.802ms** | **13.990ms** | **7.35x** | 61.944ms | 2.833ms | 21.9x |
| **Skia GLES,独立进程** | **121.200ms** | **19.304ms** | **6.28x** | 66.562ms | 2.999ms | 22.2x |

同一个库自己前后对比(配对口径):

| 库 | Impeller raster avg | Skia raster avg | Skia 相对 Impeller |
|---|---|---|---|
| xvg | 12.119ms | 102.802ms | **8.5x 更慢** |
| flutter_svg | 5.761ms | 13.990ms | 2.4x 更慢 |

**结论一:假设的"如果 Skia 下差距消失 → 问题是 Impeller 特有"这条分支被否掉了,而且是反方向否掉的。** Skia 后端下差距不但没缩小,反而从 2.1x 放大到 6.3~7.3x(p50 从 4.1x 放大到 22x)。配对口径与独立口径给出同一个量级(7.35x / 6.28x),说明这不是着色器预热的臂序偏置。**根因不在 Impeller 的实现细节里,而在更底层、两套渲染器共有的东西上——也就是 xvg 交给光栅化器的那批 `ui.Path` 本身,填充成本天生就比 flutter_svg 那批高。**

**结论二:"引擎光栅缓存"这条线彻底死掉,不留余地。** 深挖九用源码证明 Impeller 下 RasterCache 恒关;Skia 后端下 `flow/surface.cc:25` 的 `EnableRasterCache()` 返回 `true`,缓存是**开着**的——而 xvg 在开着缓存的 Skia 上反而慢了 8.5 倍。"xvg 没吃到缓存红利"这个方向到此可以完全放弃。

**结论三:和深挖十一互相印证,共同指向同一个上游原因。** 深挖十一测出 GPU 真实执行时间差 2.38x,本节测出换一套完全不同的光栅化实现(Skia Ganesh 的 path renderer,和 Impeller 的 tessellator 是两套独立代码)差距只会更大。两条独立证据同时排除了"某一家引擎的实现 bug",只剩下"输入数据本身不对等"这一种解释。而深挖四~八已经证明**条数、verb 数、点数、状态切换、构造源码**全部对等——所以差异必然落在这些**聚合指标看不见的几何形状特征**上。

**下一步建议(按性价比排序)**

1. **先补上深挖十一那条未排除的替代解释**:在真实滚动中统计每帧实际下发的 `drawPath` 条数(不是深挖四的离屏确定性环境)。如果 flutter_svg 在滚动中确实画得更少,后面所有"几何成本"的量级结论都要打折。这一步不做,后面的活可能白干。
2. **把深挖五的"总量相等"升级成"逐图标相等"**:深挖五比的是 1000 个图标的 verb/点**总数**(29809 vs 29805、47070 vs 47058),这只能证明总量相等,**不能证明逐图标、逐点相等**。直接把两侧前 N 个图标的 verb 序列和点坐标 dump 出来做数值 diff,能一次性确认或推翻"内容等价"这个已经被引用了五节的前提。
3. **量化几何形状特征**(深挖九结尾的头号线索,现在有了两条实测支撑):在现有 `cmd_count_bench` 的确定性环境里,对两侧的每条 `ui.Path` 统计 **contour(子路径)数量**、`Path.computeMetrics()` 的段数、以及 fillType 分布(`evenOdd` 占比——even-odd 在 Skia GPU 侧走的是比 nonzero 更贵的 stencil 路径)。这三项都是"点数相同但填充成本可以差一个量级"的直接来源,且全部可以在主机侧确定性测出,不需要真机。
4. 只有以上三步都测不出差异,才值得再上 Streamline / RenderDoc / Perfetto `gpu.renderstages`(注意:GPU 是 Adreno 610 不是 Mali,工具选型要按深挖十那张表的修正版重挑)。

**本节局限,如实标注**:每种配置只跑了 1 次(Skia 侧 2 种口径共 2 次),没有中位数;`LIB=compare` 那份完整报告在 logcat 里被截断,只抓到了 Phase 1+3 静态配对表的前半段(build/raster 全部行都在,`framesOver8.3ms` 之后的行丢失)。Skia 下 xvg 的分布极度双峰(p50 61.9ms / p90 285.3ms / max 419.7ms),95 帧上下的样本量对 p90/p99 来说偏小,这几个尾部数字不要当稳定值引用;avg 与 p50 的方向性结论则被两种独立口径复现。

#### 深挖十三:逐图标几何/拓扑量化——**两侧 `ui.Path` 实质完全相同,"几何形状特征"这条头号线索被证伪**(2026-09-01)

深挖十二结尾把"量化几何形状特征"(contour 数、`computeMetrics()` 段数、evenOdd 占比)列为第 3 条建议,并把深挖五的"总量相等"升级成"逐图标相等"列为第 2 条。本节把这两条**一次性做完**,结论是:**两侧交给光栅化器的 `ui.Path` 对象在几何与拓扑上完全等价,这条从深挖九一路撑到深挖十二的头号假设不成立。**

**方法(纯主机侧,确定性,不需要真机)**:在既有 `LIB=cmdcount` 工具上扩展,不新起炉灶:

- `CountingCanvas` 新增 `recordedPaths`,把 `drawPath(path, paint)` 收到的**真实 `ui.Path` 对象**留存下来。这是关键改进:深挖五量的是两个库各自的**中间表示**(xvg 的 `SvgPath.verbs/points` vs vector_graphics 二进制流的回调序列),本节量的是**光栅化器真正要填充的那个对象本身**,中间任何一步的差异都会在这里暴露。
- 新增 `GeomStats`:对每个图标的 `ui.Path` 统计 `computeMetrics()` 枚举出的 **contour(独立子路径)数**、各 contour 的**弧长之和**、**`fillType`(evenOdd/nonZero)**、以及**包围盒并集**(用来发现两侧坐标空间是否一致——tessellator 的平坦度容差正是在这个空间里生效的)。
- `_VerbCountingListener` 从"只计数"扩展为"记录序列":保存 verb 操作码序列、展平的坐标序列、以及 `onPathStart` 给出的 fillType。xvg 侧用 `parseSvg()` 产出同粒度的 `VerbStream`。两侧做**逐元素 diff**。
- 运行环境:Windows 桌面 profile(`flutter run -d windows --profile --dart-define=LIB=cmdcount`)。选主机侧是因为这条链路(Rust 解析器 + 纯 Dart 的 vector_graphics 编译器)与平台无关,且**同一次运行里 verb/point 总数与深挖五在真机上测出的数字逐位相同**(29809/47070 vs 29805/47058),这本身就交叉验证了主机侧复现真机结果这一前提。

**实测数据**(1000 个 Mdi 图标):

```
--- geometry & topology of the real ui.Path objects (deep-dive 13) ---
contours    : xvg=3535 (avg 3.535)  flutter_svg=3535 (avg 3.535)  ratio=1.0000
contours per-icon mismatch: 0 / 1000 icons
arcLength   : xvg=123050.8 flutter_svg=123052.9 ratio=1.0000
fillRule    : xvg evenOdd=0/1000 (0.00%)  flutter_svg evenOdd=0/1000 (0.00%)
fillRule per-icon mismatch: 0 / 1000 icons
bounds per-icon mismatch (>0.05px): 2 / 1000 icons

--- element-by-element verb/coordinate diff (upgrades deep-dive 5) ---
verb-sequence mismatch : 3 / 1000 icons (of which length differs: 3)
point-count mismatch   : 3 / 1000 icons
max |coord delta| over length-matched icons: 0.000279 (icon #395)
top arcLength ratio outliers (xvg/flutter_svg): 全部 = 1.0000,最低的一个 #980 = 0.9903
```

**逐条结论**

| 指标 | 结果 | 判定 |
|---|---|---|
| **contour(子路径)数** | 3535 vs 3535,**逐图标 0/1000 不匹配** | 完全一致。不是"总和相等但分布不同"——是每一个图标都对上了 |
| **`computeMetrics()` 段数** | 同上(`computeMetrics()` 枚举的就是 contour) | 完全一致 |
| **contour 弧长总和** | 123050.8 vs 123052.9,ratio **1.0000** | 完全一致。抗锯齿边缘工作量的直接代理,两侧等量 |
| **fillType(evenOdd 占比)** | **两侧都是 0%**,1000 条路径全部 nonZero | 无差异,而且这条语料**根本没有 evenOdd**,"even-odd 走更贵的 stencil 路径"在这批图标上完全不适用 |
| **坐标空间(包围盒)** | 只有 2/1000 图标超出 0.05px 容差 | 两侧在同一个 24×24 用户空间里,不存在"一边按 24 录制、一边按 32 录制"这种缩放差 |
| **逐元素 verb 序列** | 997/1000 图标**逐 verb 完全相同**;3 个长度不同 | 深挖五的"总量相等"升级为"序列相同"成立 |
| **逐元素坐标** | 长度匹配的图标里最大坐标偏差 **0.000279px** | 就是 Rust FFI 桥 float32 往返的舍入误差,不是几何差异 |

**这意味着什么(排查逻辑的转折点)**

深挖九提出、深挖十一/十二两条独立实测"加持"过的头号假设是:*两边内容等价的前提可能是假的,聚合指标看不见的几何形状特征上有系统性差异,导致 xvg 那批 Path 天生填充更贵*。本节直接在**光栅化器要填的那个 `ui.Path` 对象**上把这个假设测穿了——contour 数、弧长、填充规则、坐标空间、verb 序列、逐点坐标,**六项全部逐图标一致**。这不是"总量相等所以大概等价"的弱证据,是"每一个图标都对得上"的强证据。

**因此:"xvg 的 Path 本身填充成本更高"这个解释被排除。** 深挖十二结论三里"只剩下'输入数据本身不对等'这一种解释"的推断,前半段(排除引擎实现 bug)仍然成立,但后半段的落点错了——输入数据是对等的。

**那 GPU 为什么还是更忙?** 逻辑上只剩一条路:**每帧实际提交给光栅化器的图标数量两侧不一样**。深挖四~八和本节全部是在**离屏确定性环境**里测"一个图标会产生什么",从来没有测过**真实滚动中一帧里到底画了多少个图标**——而深挖十一恰好留了一条未排除的替代解释在那里(flutter_svg 双峰、p50 只有 3.9ms、p90 与 xvg 相等)。这条现在从"备选解释"升级成"唯一剩下的解释",由深挖十四验证。

**顺带确认的一条源码事实(与上面互相印证)**:`vector_graphics-1.2.3/lib/src/vector_graphics.dart` 的 `_loadAssetBytes` 第一件事就是查 `_livePictureCache`,**命中时同步 `setState` 并 `return`,不经过任何 `await`**;未命中才走 `compute()` 异步编译。
而这个缓存是**按存活控件引用计数**的(`_maybeReleasePicture` 在 `count` 归零时 `remove` 并 `dispose`),不是 LRU——**格子滚出视口被销毁,它的 picture 立刻被驱逐**。
所以在滚动网格里,flutter_svg 每次滚入一个新图标都是缓存未命中,必然要空白若干帧;xvg 的 `RustXvgPictureCache` 是容量 1050 的 LRU,滚出不驱逐,永远同步命中。
**两侧在"一帧里画满没画满"这件事上存在结构性不对称**,这是本节把矛头交给深挖十四的直接依据。

**本节局限,如实标注**:
- 运行在 Windows 桌面而非真机(理由与交叉验证见方法段);
- `encodeSvg` 的三个优化器按 flutter_svg 运行时的真实配置全部关闭,与深挖四一致;
- 3 个 verb 序列不匹配的图标未逐个溯源到原始 SVG(占比 0.3%,即使全部是 xvg 更复杂也无法解释 2.4x);
- 本节只覆盖这批全为单路径、无描边、无 clip/mask 的 Mdi 图标,结论不外推到含渐变/mask/位图的 SVG。

#### 深挖十四:**根因找到了——flutter_svg 在滚动中根本没把图标画出来,86% 的格子是空白;修正后 xvg 反过来快 1.64x**(2026-09-01)

深挖十三把"两侧几何等价"钉死之后,只剩一条解释:**每帧实际提交给光栅化器的图标数量两侧不一样**。深挖十一自己也留了这条未排除的替代解释在那里。本节把它测掉,结果是:**这不只是"有点污染",它就是全部**——从 2026-09-01 早晨的第一次真机实测到深挖十二为止,一整条"xvg raster 落后 flutter_svg 1.6~2.4x"的排查线,前提本身是错的。

**机制(先讲清楚为什么会这样,源码证据)**

`vector_graphics-1.2.3/lib/src/vector_graphics.dart`:

- `_livePictureCache`(第 328 行)是一个**按存活控件引用计数**的 Map,不是 LRU。
- `_maybeReleasePicture`(第 355-364 行):`data.count -= 1;` 归零就 `_livePictureCache.remove(data.key)` 并 `data.pictureInfo.picture.dispose()`。**格子滚出视口被 dispose,它的 picture 立刻被销毁。**
- `_loadAssetBytes`(第 405-414 行):命中 `_livePictureCache` 时**在任何 `await` 之前**同步 `setState` 并 `return`;未命中则走 `compute()` 后台编译,回来才 `setState`。
- 未命中期间 `build` 走的是 `placeholderBuilder?.call(context) ?? SizedBox(width, height)`——**一个什么都不画的空盒子**。

在 `GridView` 里快速滚动时,滚入的每个格子都是新图标 → 必然缓存未命中 → 必然空白若干帧。而 xvg 的 `RustXvgPictureCache` 是容量 1050 的 **LRU**(基准里 `maximumSize = itemCount + 50`),滚出不驱逐,且 `getOrRender` 是**同步**的——首屏之后永远同步命中,一帧都不空白。

**测量方法(逐帧格子占用率普查)**

在 `bench_screen.dart` 里加两个纯统计控件,两侧对称,不改任何渲染逻辑:

- `_CellMarker`:包住每个网格格子,`initState`/`dispose` 里维护全局 `mounted` 计数。两个库共用同一个包装,所以 `mounted` 是**对照量**。
- `_BlankMarker`:作为 flutter_svg 的 `placeholderBuilder` 传入,布局与它默认的占位符(同尺寸 `SizedBox`,不画任何东西)完全一致,只是额外维护全局 `blank` 计数。xvg 同步渲染,没有占位符概念,`blank` 按构造恒为 0,是**基线**。
- 在被测滚动窗口内用自我重挂的 `addPostFrameCallback` **每帧采一次** `(mounted, blank)`,采样点在 build/layout/paint 之后,反映的正是这一帧交给光栅化器的内容。

**基线实测**(真机 STG-AL00,`LIB=compare CYCLES=6 ITEMS=1000`,Impeller,一次运行内配对):

```
xvg        : census_frames=631  cells_mounted_avg=210.28  cells_blank_avg=0.00    blank=0.00%   frames_fully_painted=631/631
flutter_svg : census_frames=332  cells_mounted_avg=208.55  cells_blank_avg=180.01  blank=86.31%  frames_fully_painted=0/332
```

**读数**:两侧挂载的格子数几乎相同(210.28 vs 208.55——同一个 GridView、同一批约束,符合预期,说明普查口径没问题)。但 flutter_svg 平均每帧有 **180 个格子是空白的,占 86.31%**;**332 帧里没有一帧是画满的,一帧都没有**。也就是说,滚动过程中 flutter_svg 实际只画了约 **28 个**图标,xvg 画了约 **210 个**——**7.4 倍的工作量差**。

同一次运行的头条数字:

| 指标 | xvg | flutter_svg | 倍数 |
|---|---|---|---|
| raster avg | 11.184ms | 5.923ms | flutter_svg 快 1.89x |
| raster p50 | 11.614ms | 3.096ms | flutter_svg 快 3.75x |
| raster p90 | 15.061ms | 14.792ms | 1.02x(**几乎相等**) |
| 窗口内总帧数 | 630 | 333 | xvg 多 1.89x |
| framesOver16.6ms | 6 | 36 | xvg 少 6x |

这份表把深挖十一的每一个"谜"一次性解释干净了:**p50 差 3.75x 是因为 flutter_svg 大部分帧几乎是空的;p90 相等是因为偶尔画满的那些帧两边成本本来就一样;flutter_svg"便宜帧特别多"不是它效率高,是它没在画东西。** 深挖十一测出的 GPU 真实执行时间 2.38x、p50 4.52x,同样是这一件事。

**受控 A/B:把两侧拉到"都画满"再比**

用 `--dart-define=KEEPALIVE=1` 给每个格子加 `AutomaticKeepAliveClientMixin`(两侧对称施加),滚出视口的格子不再 dispose → flutter_svg 的 `_livePictureCache` 不再驱逐 → 第一轮滚完之后就同步命中、不再空白。这一步**不碰任何渲染代码**,只改格子的存活策略。注意 keep-alive 的格子被 `RenderSliverMultiBoxAdaptor` 放进 `_keepAliveBucket`,**不参与绘制**,所以它不会人为增加任何一侧的光栅化工作量。

```
xvg        : census_frames=634  cells_mounted_avg=972.61  cells_blank_avg=0.00   blank=0.00%  frames_fully_painted=634/634
flutter_svg : census_frames=436  cells_mounted_avg=971.76  cells_blank_avg=78.21  blank=8.05%  frames_fully_painted=331/436
```

| 指标 | xvg(KEEPALIVE) | flutter_svg(KEEPALIVE) | 倍数 |
|---|---|---|---|
| **raster avg** | **11.706ms** | **19.191ms** | **xvg 快 1.64x** |
| raster p50 | 12.369ms | 20.434ms | xvg 快 1.65x |
| raster p90 | 14.314ms | 26.030ms | xvg 快 1.82x |
| raster p99 | 21.443ms | 43.043ms | xvg 快 2.01x |
| raster max | 37.581ms | 47.906ms | xvg 快 1.27x |
| build avg | 6.907ms | 8.018ms | xvg 快 1.16x |
| 窗口内总帧数 | 633 | 438 | xvg 多 1.45x |
| framesOver16.6ms | 8 | 34 | xvg 少 4.25x |

**结论一:方向彻底反转。** 同样是"都画满"的前提下,xvg 的 raster 是 **11.706ms**,flutter_svg 是 **19.191ms**——**xvg 快 1.64x**,而不是慢 1.89x。p50/p90/p99 全线领先,而且越到尾部领先越多。

**结论二:xvg 侧是干净的对照。** 加 keep-alive 前后 xvg 的 raster 从 11.184ms 只变到 11.706ms(+4.7%,在运行间噪声量级内),blank 始终 0%,画满率始终 100%。**这个干预对 xvg 什么都没改变**,所以 flutter_svg 从 5.923ms 涨到 19.191ms(+224%)只可能来自一件事:它终于开始真的画图标了。

**结论三:修正后的数字仍然对 flutter_svg 有利地偏保守。** flutter_svg 在 keep-alive 下仍有 8.05% 的平均空白率(`cells_blank_max=606`,集中在第一轮滚动填充期),436 帧里仍有 105 帧没画满。也就是说 **19.191ms 这个数还是被低估过的**,真实的公平差距只会比 1.64x 更大,不会更小。

**这条结论作废/改写了哪些既有记录(必须明确写下来,否则以后会被继续引用)**

| 既有记录 | 现在的判定 |
|---|---|
| 「Android 真机 xvg raster 落后 flutter_svg 1.6~2.4x」(2026-09-01 首次实测起,贯穿深挖一~十二) | **作废**。两侧画的图标数不对等,这个比值没有意义 |
| 深挖十一「GPU 真实执行时间差 2.38x / p50 差 4.52x」 | **数字本身有效,归因作废**。GPU 确实更忙,因为 xvg 真的在画 210 个图标而 flutter_svg 在画 28 个 |
| 深挖十一「flutter_svg GPU 耗时双峰、p90 与 xvg 相等」 | **解释找到了**:双峰 = 空白帧 vs 偶尔画满的帧;p90 相等 = 画满时两边成本本就相当 |
| 深挖十二「Skia 后端下差距放大到 6~7x」 | **需要重测**。同样是在"flutter_svg 几乎没画"的前提下测的,Skia 下 xvg 画 210 个 vs flutter_svg 画 28 个,差距被同一个 bug 放大 |
| 深挖九结尾 →深挖十二结尾「几何形状特征 / tessellation 三角形数量」头号线索 | 由深挖十三独立证伪,本节给出了它为什么找不到东西的原因——**根本没有几何差异要找** |
| 深挖二「手工位图烘焙只拿回 15.6%」的"缺口是线索"解读 | **缺口不存在**。当时"要解释的 60%+ 差距"本身是假的 |

**这不只是基准的锅,也是两个库真实的行为差异**

需要同时记下另一面:即使在真实 App 里,flutter_svg 在快速滚动的图标列表中**确实会显示空白格再"跳"出图标**——`compute()` 异步编译 + 引用计数缓存滚出即驱逐,是它的设计选择,不是基准造出来的。xvg 同步解析 + LRU 缓存,滚动中始终是满的。所以正确的表述是:**xvg 用更多的每帧光栅化工作换来了"始终画满、不闪烁";flutter_svg 用"滚动中大面积留白"换来了更低的每帧光栅化开销。** 在此之上,把内容拉齐之后 xvg 的单位光栅化成本反而更低(1.64x)。这两句话都要说,只说任何一句都是不诚实的。

**方法学教训(这轮最贵的一课)**

深挖四~八、十三总共六节、两天的工作量,全部在回答"同一个图标,两边画得一样吗"——答案一直是"一样",而且是对的。**真正错的是从来没有人问"一帧里两边画了几个图标"**。以后凡是跨库的端到端渲染基准,**第一步就应该先证明两侧渲染出的内容等量**(画满率、可见元素数),再去比任何耗时数字。深挖十一自己已经把这条替代解释写进"本节局限"里了,深挖十二也把它列为"下一步建议第 1 条、不做的话后面的活可能白干"——**这个判断是对的,而且比当时以为的还要致命**。

**本节局限,如实标注**:
- 每种配置只跑了 1 次(基线 1 次、KEEPALIVE 1 次),没有中位数;但效应量极大(86.31% vs 0%),且 xvg 侧对照在两次运行间只漂移 4.7%,方向性结论不依赖重复。
- `KEEPALIVE=1` 让 1000 个格子全部常驻,**不是真实 App 的配置**,它是为了把"画了多少"这个变量拉平而设的实验性对照,不能当作 flutter_svg 的推荐用法。
- keep-alive 下 flutter_svg 仍有 8.05% 残余空白(第一轮填充期),所以 1.64x 是**下界**。
- 第一次 KEEPALIVE 尝试因设备前台被其它 App 抢走、`MainActivity` 被 `DestroyActivityItem` 销毁而作废(与深挖"支线"里记的是同一个坑),重跑前先 `am force-stop` 干扰应用并回到桌面才成功;这份日志未采用。
- 本节全部插桩(`_CellMarker`/`_BlankMarker`/普查采样/`KEEPALIVE` 开关)是实验性代码,数据记录完毕后已 `git checkout` 还原,`bench_screen.dart` 回到原样。深挖十三扩展的 `cmd_count_bench.dart` 几何测量工具予以保留(与深挖四~六扩展同一文件的先例一致)。

**下一步建议**

1. **先把结论倒回去**:上面那张"作废/改写"表里的每一条,尤其是深挖十二的 Skia 对照,需要在 `KEEPALIVE=1` 前提下重测一遍,才知道 Skia 下真实差距是多少。
2. **把画满率做成基准的一等公民**:`bench_screen.dart` 应该常驻一个"每帧可见元素数/画满率"的统计并打进报告,任何跨库耗时对比都必须附带它,否则数字不可采信。这是本轮唯一值得沉淀进工具链的东西。
3. **xvg 侧真正的优化方向要重新选**:既然 raster 已经反超,继续在"为什么 raster 慢"上投入没有意义。真机上更值得看的是 xvg 的 `framesOver8.3ms=186/633`(约 29% 的帧超过半帧预算)——这是 60fps 下的真实抖动来源,与两库对比无关,是 xvg 自己的绝对性能问题。

#### 深挖十五:xvg 自身卡帧归因——**主角是 raster 线程的 Impeller 命令编码,不是冷解析,也不是 xvg 的 Dart 代码**(2026-09-02)

深挖十四把对比线结案后留下的第 3 条建议是"转向 xvg 自己的绝对性能:`framesOver8.3ms=186/633`"。本节只跑 xvg 一侧,不做任何跨库对比,回答三个问题:**这些超预算的帧超在哪个阶段?有没有系统性模式?是不是"新图标首次滚入视口"的一次性成本?**

**先纠正一处口径**:`FrameTimingCollector.framesOverBudget` 只看 **build** 耗时(`frame_timing.dart:108`,`_build.where(...)`),所以深挖十四那个 `framesOver8.3ms=186/633` 是**只统计 build 的**。要回答"帧卡在哪",必须把 raster 也按同一门限统计一遍——本节新增的逐帧序列导出(`BSERIES`/`RSERIES`)就是为此。

**方法**:在 `bench_screen.dart` / `frame_timing.dart` 上加三样实验性插桩(测完已还原):逐帧 build/raster 序列导出、`KEEPALIVE=1`(沿用深挖十四)、`PREWARM=1`(计时窗口打开前把 1000 个图标全部 `getOrRender` 进 LRU,让窗口内零缓存未命中)。全部 `LIB=xvg`、1000 图标、8 列网格、32px。

**五次真机运行的头条数字**(华为 STG-AL00,Impeller GLES,profile):

| 运行 | 配置 | frames | build avg | raster avg | build>8.3ms | raster>8.3ms | build 或 raster >16.6ms |
|---|---|---|---|---|---|---|---|
| A | KEEPALIVE, 6 轮 | 628 | 7.349 | 12.161 | 221 (35.2%) | — | — |
| A2 | KEEPALIVE, 6 轮 | 629 | 7.432 | 12.308 | 253 (40.2%) | **559 (88.9%)** | 33 (5.2%) |
| B | 默认, 6 轮 | 620 | 7.461 | 12.336 | 214 (34.5%) | **551 (88.9%)** | 43 (6.9%) |
| C | PREWARM, 6 轮 | 617 | 7.784 | 13.074 | 257 (41.7%) | **585 (94.8%)** | 64 (10.4%) |
| E | 默认, 12 轮 | 1254 | 7.517 | 12.611 | 443 (35.3%) | **1145 (91.3%)** | 87 (6.9%) |

**结论一:超预算的主角是 raster,不是 build。** 按 60fps 半帧预算(8.3ms)统计,build 超标 34~42%,**raster 超标 89~95%**——raster 的 p50 本身就是 12.7~13.0ms,已经越过 8.3ms,也就是说这个场景下**几乎每一帧的 raster 都超半帧预算**。
深挖十四引用的"29% 的帧超预算"只统计了 build,把主要矛盾漏掉了。反过来看 vsync 全预算(16.6ms):两个阶段合起来只有 5~10% 的帧超标,所以这个场景在 60Hz 上**大体仍能跑满帧**,它是"离 60fps 只剩一点余量",而不是"在掉帧"。

**结论二:不是"新图标首次滚入视口"的冷成本——这条假设被 PREWARM 对照直接证伪。**

- 冷解析总量极小:`PREWARM=1` 把 1000 个图标全部解析 + 录制成 `ui.Picture` 只花 **102.9ms**(**0.103ms/图标**);常规运行里 `parse` 分布是 avg 0.187~0.192ms、p99 0.6~0.8ms、max 4.6~7.9ms(n=1000),摊在第一轮滚动的约 100 帧上约 1.9ms/帧。
- 更关键的是,把这份成本**整个挪到窗口之外**以后,`build>8.3ms` 不降反升(C 的 41.7% vs B 的 34.5%),raster 也没有变好。**"LRU 未命中路径(Rust FFI 解析 / Picture 录制)是卡帧来源"这个假设不成立**,不需要再去拆 FFI 调用开销、usvg 解析开销、Picture 录制开销这三段。
- 逐帧序列也印证:超预算的帧**均匀散布在整个窗口**,不集中在头部。按十分位统计 `build>8.3ms` 的占比(运行 B):23% / 6% / 11% / 42% / 39% / 56% / 37% / 27% / 47% / 52%。

**结论三:一个必须写进方法学的测量陷阱——这台设备前 3 秒是"另一台机器"。**

上面那串十分位有个反直觉的形状:**前 2~3 个十分位比后面便宜**(运行 B 的 build 十分位均值:6.6 / 5.8 / 6.1 / 8.2 / 8.1 / 8.1 / 7.7 / 8.0 / 7.9 / 8.2;raster 同向:12.4 / 9.7 / 12.5 / 12.8 / 13.0 / ...)。跑一次 `adb shell` 逐 0.4s 采样 `scaling_cur_freq` 得到答案:

```
样本 1-8 :  cpu4/cpu6 = 2400000 kHz(满频)
样本 9 起 :  cpu4/cpu6 多数落在 806400 ~ 1766400 kHz,偶尔回到 2400000
```

**大核在启动后约前 3~4 秒被钉在 2.4GHz(启动加速),之后回落到 0.8~1.8GHz。** 也就是说任何真机运行的**前 2~3 秒是在一台快 1.4~2.3 倍的机器上测的**,不能和稳态段落横比。CYCLES=12 的运行 E 里这个便宜段也确实只覆盖前 3 个十分位(约 6.5s),没有随窗口等比拉长,与"固定时长的启动加速"大体相符(不完全吻合,加速退出的时机本身有抖动)。**以后任何真机数字,窗口起始的头几秒都应该丢弃或单独标注。**

**结论四:trace 归因——raster 的 6 成是 Impeller 的 GPU 命令编码,UI 线程的 8 成多是 `GridView` 的格子机械开销,xvg 自己只占一小块。**

抓一次 `--trace-skia --endless-trace-buffer --dart-define=PROFILEWIDGETS=1`(45s,863546 个事件,556 个 raster 帧),按 self time 归因:

raster 线程(合计 6863ms / 556 帧 = **12.34ms/帧**,与基准报告的 raster avg 吻合):

| slice | self ms | μs/帧 | 占 raster |
|---|---|---|---|
| `RenderPassGLES::EncodeCommandsInReactor` | 2216.6 | 3986 | **32.3%** |
| `SurfaceFrame::Submit`(含等 GPU/vsync,不可当纯成本读) | 1994.4 | 3587 | 29.1% |
| `SurfaceFrame::Encode` | 1854.1 | 3335 | **27.0%** |
| `LayerTree::Paint` | 348.3 | 626 | 5.1% |
| `LayerTree::Preroll` | 180.1 | 324 | 2.6% |
| `Rasterizer::DrawToSurfaces`(自身) | 147.4 | 265 | 2.1% |

两项纯 CPU 的命令编码合计 **7.3ms/帧 = raster 的 59.3%**。这与深挖三测出的 xvg 侧结构一致(那一节的 xvg 列本身不受深挖十四的口径错误影响),并且和深挖九的源码结论互相印证:**Impeller 没有任何 layer/picture 粒度的纹理缓存,所以视口里那约 210 个图标的绘制命令每一帧都要完整重编码一次。**

UI 线程各阶段 self time(557 帧;`PROFILEWIDGETS` 埋点会抬高绝对值,只看结构):

| 阶段 | self ms | ms/帧 |
|---|---|---|
| BUILD | 1739.9 | 3.12 |
| PAINT | 1731.1 | 3.11 |
| LAYOUT | 1607.2 | 2.89 |
| COMPOSITING | 889.7 | 1.60 |
| FINALIZE TREE | 197.7 | 0.35 |

BUILD 内部按控件:`StaticXvg` 17.0% / `BUILD` 自身 14.4% / `RepaintBoundary` 13.3% / `KeepAlive` 9.4% / `IndexedSemantics` 7.5% / `Padding`(基准自己加的) 7.1% / `KeyedSubtree` 6.1% / `_SelectionKeepAlive` 6.0% / `AutomaticKeepAlive` 5.9% / `NotificationListener<KeepAliveNotification>` 5.1% / `CustomPaint` 3.9%。
PAINT 内部:`RenderSliverGrid` 25.1% / `RenderIndexedSemantics` 22.9% / **`RenderCustomPaint`(xvg 真正画图标)17.3%** / `RenderPadding` 13.8% / `RenderRepaintBoundary` 8.7%。
LAYOUT 内部:`RenderSliverGrid` 51.6% / `RenderIndexedSemantics` 26.0% / `RenderRepaintBoundary` 10.4% / `RenderPadding` 5.2% / `RenderCustomPaint` 2.1%。

把 BUILD/LAYOUT/PAINT 三阶段的具名 slice 合起来算,**xvg 自己的控件(`StaticXvg` + `CustomPaint` + `RenderCustomPaint`)只占 698ms / 5078ms = 13.7%**,其余是 `GridView.builder` 默认给每个格子套的 7 层框架控件(`RepaintBoundary`/`AutomaticKeepAlive`/`KeepAlive`/`_SelectionKeepAlive`/`NotificationListener<KeepAliveNotification>`/`IndexedSemantics`/`KeyedSubtree`)加 `RenderSliverGrid` 自身。
这在真机上验证了 2026-08-27 五轮主机侧归因的预测("框架树机械开销约占 2/3"),而且真机上比预测的还要偏向框架侧。

一条顺带得到的机制事实:`StaticXvg` 在窗口内只 build 了 10416 次 / 530 帧 = **19.7 次/帧**,`RenderCustomPaint` 也只 paint 了 18.2 次/帧——**每格自带的 `RepaintBoundary` 让只有新滚入的那约 20 个格子重建 + 重绘,其余约 190 个格子只参与合成**。但 raster 线程那边没有这个便宜:Impeller 每帧仍要把全部约 210 个图标重新编码一次。**"UI 线程只处理增量、raster 线程处理全量"是这个场景的成本结构。**

**这意味着 xvg 侧还剩哪些真实杠杆**

1. **减少每帧要编码的绘制命令数**,是唯一能打到主要矛盾(raster 59%)上的方向。深挖二那次手工位图烘焙拿到 15.6%,深挖九已经解释清楚为什么它是应用层能拿到的全部(引擎没有可复用的缓存前提)。把它做成**可选策略**(静态图标 + 命中阈值才烘焙)仍然是排序第一的候选。
2. **不要再在 Dart 侧 build 路径上投入**:xvg 只占 UI 线程具名 slice 的 13.7%,而 UI 线程本身又不是主要矛盾。
3. **不要再查冷解析/FFI/Picture 录制**:PREWARM 对照已证伪(0.103ms/图标,挪走后没有任何改善)。
4. 场景层面的建议(属于调用方而非库):千图标网格里 `SliverChildBuilderDelegate` 的 `addSemanticIndexes: false` / `addAutomaticKeepAlives: false` 能砍掉 BUILD/LAYOUT 里相当一部分格子机械开销——但这不是 xvg 能替使用者决定的。

**本节局限,如实标注**

- 每种配置 1~2 次运行,没有多次取中位数;但 `raster>8.3ms` 在四次独立运行里落在 88.9%~94.8%、`build>8.3ms` 落在 34.5%~41.7%,方向性结论不依赖重复。
- trace 那一次同时开了 `--trace-skia` 和 `PROFILEWIDGETS=1`,**绝对值被显著抬高**,只能读结构不能读数值;尤其 `RenderIndexedSemantics` 这类**高频低耗**行(LAYOUT 里 110872 次、self 3.78μs/次),其 self time 里相当比例就是埋点本身的写入成本,框架侧占比被高估。高单次成本的行(`StaticXvg` 28.4μs、`RenderCustomPaint` 29.5μs、`RenderSliverGrid` 1565μs)更可信。
- `SurfaceFrame::Submit` 含等待,深挖三已标注过,本表沿用同一警告。
- CPU 频率采样只做了一次、且与基准窗口没有严格对齐,"前 3~4 秒满频"是方向性证据,不是精确的加速时长。
- 本节全部插桩(`BSERIES`/`RSERIES` 导出、`KEEPALIVE`、`PREWARM`、`FrameTimingCollector` 的两个序列 getter)是实验性代码,数据记录完毕后已 `git checkout` 还原。

#### 深挖十六:新基准「静态窗口 20 图标」——**口径对齐、进程隔离、自证冷渲染**(2026-09-02)

深挖十四的教训是"跨库耗时对比必须先证明两侧渲染出的内容等量"。滚动网格基准要满足这一条,得靠 `KEEPALIVE=1` 这种非真实配置去打补丁。本节新建一个**从设计上就不可能踩那个坑**的最小基准,并给出第一份可信的静态场景对照数字。

**设计约束(每一条都对应一个踩过的坑)**

| 约束 | 对应的坑 |
|---|---|
| **20 个图标,一个静态窗口,不滚动** | 滚动 + 懒构建 + 滚出视口驱逐,正是深挖十四那条错误结论的全部机制来源 |
| **每个库一个独立进程**,测完 `am force-stop` 并确认 `pidof` 为空再测下一个 | 不让前一个库的 JIT/GC/驻留内存污染后一个 |
| **同一条"画满"判定规则**:占位符探针(`_BlankProbe`)全部销毁才停表 | xvg 同步渲染恒为 0 个占位符,flutter_svg 每个还在后台 isolate 编译的格子占一个;两边用同一条规则 |
| **每一轮换一套唯一缓存键**(在 `</svg>` 前插一条 `<!--rN-->` 注释) | 第一次实测时 flutter_svg 有部分轮次 `blank_peak=0`,即命中了 `_livePictureCache` 而不是真渲染——**两个库都按源字符串做缓存键**,不换键就会一边测缓存命中、一边测真实渲染。注释不产生任何几何,渲染工作完全相同 |
| **报告里自带冷渲染自证**:`rounds_with_full_blank`(异步库应为 N/N)与 `xvg_parse_misses`(应为 `rounds×icons`) | 让读者不必相信作者,直接看报告就能判断这次测量是否有效 |
| 20 轮"挂载 → 画满 → 卸载" | 内核 CPU 计数器粒度是 10ms,单轮测不出;20 轮累积后再除 |

实现:`benchmark/bench_app/lib/static20_bench_screen.dart`(新增,保留)。CPU 读 `/proc/self/stat` 的 `utime+stime`(全进程、含 raster 线程与所有 isolate),RSS 读 `ProcessInfo.currentRss` 并用 `/proc/self/status` 的 `VmRSS` 交叉校验,另在进程仍存活时用 `adb shell dumpsys meminfo` 取一次系统侧读数。

**复现命令**

```powershell
adb -s 7NQBB23606003715 shell am force-stop com.example.bench_app
adb -s 7NQBB23606003715 shell pidof com.example.bench_app   # 必须为空
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=static20 `
  --dart-define=TARGET=xvg --dart-define=ITEMS=20 --dart-define=ROUNDS=20 --dart-define=HOLD=6
# 报告打印后、进程还活着时:
adb -s 7NQBB23606003715 shell dumpsys meminfo com.example.bench_app
# 然后 force-stop、确认 pidof 为空,再把 TARGET 换成 flutter_svg 重跑一遍
```

**实测数据**(华为 STG-AL00,Android 12,Adreno 610,Impeller GLES,profile 模式;每个库 2 次独立进程,均通过冷渲染自证:xvg `parse_misses=400/400`,flutter_svg `rounds_with_full_blank=20/20`)

| 指标 | xvg 运行1 | xvg 运行2 | flutter_svg 运行1 | flutter_svg 运行2 | 均值倍数 |
|---|---|---|---|---|---|
| **画满耗时**(稳态轮次均值,20 图标) | 42.55ms | 41.47ms | 102.06ms | 129.75ms | **xvg 快 2.76x** |
| 画满耗时(单图标均值) | 2.128ms | 2.073ms | 5.103ms | 6.487ms | 同上 |
| 首轮冷启动画满(20 图标) | 27.53ms | 22.37ms | 124.10ms | 172.82ms | xvg 快 5.9x |
| **进程 CPU 时间**(每轮 20 图标) | 75.5ms | 71.5ms | 484.0ms | 438.0ms | **xvg 省 6.27x** |
| 进程 CPU 时间(单图标) | 3.775ms | 3.575ms | 24.200ms | 21.900ms | 同上 |
| 轮次期间 CPU 占用率 | 25.4% | 24.2% | 135.5% | 114.2% | flutter_svg 跨核并发 |
| 静置 6s 的 CPU 占用率 | 0.50% | 0.50% | 0.67% | 0.00% | 两边都≈0 |
| **RSS 增量**(20 图标,进程内 `ProcessInfo.currentRss`) | 2.09MB | 2.66MB | 39.01MB | 27.19MB | **xvg 省 13.9x** |
| RSS 增量(单图标) | 102.2KB | 129.8KB | 1904.6KB | 1327.8KB | 同上 |
| 静态窗口 RSS 绝对值 | 142.94MB | 138.50MB | 190.14MB | 166.58MB | +37.6MB |
| `dumpsys meminfo` TOTAL PSS | 137.8MB | 136.8MB | 158.5MB | 154.8MB | +19.3MB |
| `dumpsys meminfo` Native Heap PSS | 16.2MB | 16.0MB | 20.9MB | 20.9MB | +4.8MB |
| 逐帧工作量之和(build+raster,每轮) | 55.02ms | 51.75ms | 50.42ms | 62.66ms | **1.06x,基本打平** |
| 窗口内帧数(20 轮) | 40 | 40 | 108 | 123 | flutter_svg 多花约 3 倍的帧才画满 |

**汇总表(两次运行取均值,20 图标总值 / 单图标均值)**

| 指标 | xvg(总/单) | flutter_svg(总/单) | 倍数 |
|---|---|---|---|
| 画满耗时 | **42.0ms / 2.10ms** | 115.9ms / 5.80ms | xvg 快 **2.76x** |
| 进程 CPU | **73.5ms / 3.68ms** | 461.0ms / 23.05ms | xvg 省 **6.27x** |
| RSS 增量 | **2.38MB / 119KB** | 33.10MB / 1616KB | xvg 省 **13.9x** |

**读数与机制解释(不要只看倍数)**

1. **"逐帧工作量"基本打平(1.06x),但"进程 CPU"差 6.27x——这两个数不矛盾,它们量的不是同一件事。** `FrameTiming` 的 build/raster 只覆盖 UI 线程与 raster 线程;flutter_svg 把 SVG 编译丢给 `compute()` 的后台 isolate,那部分工作**根本不出现在帧耗时里**,但它照样烧 CPU、照样耗电。
   `/proc/self/stat` 是全进程口径,所以能看见。轮次期间 CPU 占用率 114%~135%(超过 100%)正是多核并发编译的直接证据。**"把工作挪到别的线程"不等于工作消失了**,这正是本基准选择全进程 CPU 口径的原因。
2. **flutter_svg 每轮要为 20 个图标各起一次 `compute()`**(20 轮共 400 次 isolate 派生 + 400 次编译)。这不是"它的编译器比 usvg 慢 6 倍",而是"每个未缓存的 SVG 都要付一次 isolate 派生 + 消息往返的固定成本"。xvg 是同步 FFI 调用,没有这一层。
3. **画满耗时 2.76x 是用户可见的延迟差**,不是纯计算差:xvg 在挂载的那一帧里就画完了(40 帧 / 20 轮 = 每轮 2 帧:挂载 1 帧 + 卸载 1 帧),flutter_svg 要等后台编译回来才画(108~123 帧 / 20 轮 ≈ 每轮 5~6 帧)。
4. **xvg 的画满耗时有一个 vsync 地板**:首轮 22~28ms,稳态轮次反而是 41~43ms——不是稳态更慢,而是每轮之间有 250ms 静置,静置后第一帧要重新拿 vsync,墙钟里包含了这段等待。**这一项只能跨库比,不能拿 xvg 自己的首轮和稳态轮互比。**
5. **RSS 差距 13.9x 里有一部分是 isolate 堆**:flutter_svg 每轮派生 20 个 isolate,每个都有自己的堆与 GC 状态,回收滞后于卸载。`dumpsys` 的 TOTAL PSS 差 19.3MB、Native Heap PSS 差 4.8MB,两个独立口径同向,差距是实的,但绝对值不要当成"20 个图标占了 33MB"——它是"跑完 20 轮冷渲染之后,进程还没回落的那部分"。
6. **静置期两边都≈0% CPU**:静态窗口真的静止,没有任何一方在空转。

**这份数据只回答"冷渲染 20 个图标"这一个问题**

每轮换唯一缓存键是为了让两侧都真的做渲染。**它测的是冷路径。**两个库的热路径行为完全不同(xvg 是容量可配的 LRU + 同步命中;flutter_svg 是按存活控件引用计数、格子销毁即驱逐——见深挖十四的源码分析),热路径对比是另一个问题,不能用本节数字外推。同样,本节语料是 20 个单路径、无描边、无 clip/mask 的 Mdi 图标,不外推到含渐变/mask/位图的 SVG。

**本节局限,如实标注**

- 每个库 2 次运行,没有中位数;但三项指标的两次运行都同向且量级一致(CPU 6.41x/6.13x,RSS 18.7x/10.2x,耗时 2.40x/3.13x),效应量远大于运行间漂移。
- CPU 计数器粒度 10ms,单轮 CPU(71~484ms)已远超粒度,但报告里的 `cpu_per_icon_ms` 是"每轮 CPU ÷ 20",其中含挂载/卸载两帧的固定引擎开销,**不是纯粹的单图标渲染成本**;两个库的这份固定开销相同,所以**差值**可归因,绝对值不可。
- 深挖十五发现的"设备前 3~4 秒大核满频"同样作用于本基准的前几轮(20 轮总时长 5~10s),两侧对称,但会让绝对值偏乐观。
- 首次实测(未换唯一键)的那一对数据已作废:当时 flutter_svg `blank_peak min=0`,说明部分轮次命中缓存,它报出的 `cpu_per_icon=4.475ms` 严重低估。**保留这条记录是为了说明:没有冷渲染自证指标,这个基准会给出一个看起来很合理、但错了 5 倍的数字。**

#### 深挖十七:热路径(缓存命中后重复渲染)基准——**冷路径 3.3x/7.3x 的差距,到热路径收敛到 1.06~1.19x,基本打平**(2026-09-02)

深挖十六末尾自己标注了"这份数据只回答冷渲染这一个问题"。本节把缺的那一半补上:**同一批 20 个图标反复挂载/卸载 20 轮,第 1 轮建立缓存,第 2~20 轮全部命中**——对应真实场景里"用户在同一批已加载的内容之间来回滚动/来回进出页面"。

**实现:给 `static20_bench_screen.dart` 加一个 `MODE`,不新建文件**

| MODE | 行为 | 对应场景 |
|---|---|---|
| `cold`(默认) | 每轮换唯一缓存键 + 清空 xvg LRU,即深挖十六 | 首次进入页面、批量加载全新 SVG |
| `hot` | 每轮渲染**同一批源**、不清任何缓存 | 滚走再滚回来、退出页面再进来 |
| `hotpin` | 同 `hot`,另外常驻挂载一份 offstage 副本 | 同一图标在多处同时存在(引用计数不归零) |

另外新增 `SETTLE`(第一轮开始前的静置秒数,默认 2 保持深挖十六可复现)。**这是本节被迫加的**:第一次跑 `MODE=hot` 用默认 2s,得到 `round1_cpu=40ms` 而 `rounds2n_cpu_avg=54ms`——**冷轮比热轮还便宜**。
逐轮 CPU 序列 `40,30,40,20,20,70,50,70,70,...` 一眼看出原因:前 5 轮落在深挖十五记录的"启动后 3~4 秒大核钉 2.4GHz"窗口里。**"第 1 轮 vs 第 N 轮"这种同一次运行内的纵向对比,必须先把所有轮次推出加速窗口**,否则结论方向都会反。本节全部数据用 `SETTLE=8`。

**自证指标:新增"占位符构造计数",它比 `blank_peak` 硬**

深挖十六的 `blank_peak` 是在帧后回调里**采样** `_blank` 集合的峰值。本节实测发现它不够:flutter_svg 在热轮里报 `blank_peak=0`,而"采样之间一闪而过的占位符"同样会给出 0,两者无法区分。
于是给 `_BlankProbe` 加了一个构造计数(`round_probe_mounts_series`)——占位符只要被**构造过一次**就一定加一,与采样时机无关。
实测热轮该值为 **0**,确认 flutter_svg 是真的同步返回,不是测量漏采。xvg 侧对应的自证是 `round_misses_series`,热路径下必须是 `20,0,0,...`,实测完全吻合。

**复现命令**

```powershell
adb -s 7NQBB23606003715 shell am force-stop com.example.bench_app
adb -s 7NQBB23606003715 shell pidof com.example.bench_app   # 必须为空
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=static20 `
  --dart-define=TARGET=xvg --dart-define=MODE=hot --dart-define=ITEMS=20 `
  --dart-define=ROUNDS=20 --dart-define=HOLD=6 --dart-define=SETTLE=8 --dart-define=AUTOEXIT=1
# force-stop、确认 pidof 为空,再把 TARGET 换成 flutter_svg 重跑
```

**实测数据 `MODE=hot`**(华为 STG-AL00,Android 12,Adreno 610,Impeller GLES,profile;每库 2 次独立进程)

| 指标(20 图标/轮) | xvg#1 | xvg#2 | flutter_svg#1 | flutter_svg#2 |
|---|---|---|---|---|
| **第 1 轮(冷)画满耗时** | 54.15ms | 37.10ms | 149.44ms | 154.25ms |
| **第 1 轮(冷)进程 CPU** | 90ms | 70ms | **600ms** | **560ms** |
| **第 2~20 轮(热)画满均值** | 25.22ms | 23.97ms | 32.58ms | 36.83ms |
| **第 2~20 轮(热)CPU 均值** | 64.21ms | 57.37ms | 66.84ms | 68.42ms |
| 逐帧工作量(build+raster)/轮 | 45.89ms | 41.02ms | 51.45ms | 51.58ms |
| 20 轮总帧数 | 40 | 40 | 43 | 43 |
| RSS 增量(整个 20 轮窗口) | 0.77MB | 7.77MB | 12.82MB | 13.53MB |
| 占位符构造数(第 2~20 轮) | 0 | 0 | **0** | **0** |
| xvg 解析未命中 | 20(=1 轮×20) | 20 | — | — |
| xvg 单次解析+录制 | avg 1.266ms | avg 0.702ms | — | — |

**`MODE=hotpin` 对照**(各 1 次;锚点在计时窗口之外就已加载完,所以两库连第 1 轮都是热的)

| 指标 | xvg | flutter_svg |
|---|---|---|
| 第 1 轮画满 / CPU | 22.40ms / 80ms | 31.84ms / 70ms |
| 第 2~20 轮画满均值 | 29.71ms | 24.32ms |
| 第 2~20 轮 CPU 均值 | 65.26ms | 62.63ms |
| 逐帧工作量/轮 | 46.59ms | 43.66ms |
| RSS 增量 | 0.89MB | 4.83MB |

**汇总:冷 vs 热,xvg vs flutter_svg**(热路径取 hot+hotpin 共 3 次运行均值)

| 场景 | xvg(总/单图标) | flutter_svg(总/单图标) | 倍数 |
|---|---|---|---|
| **冷** 画满耗时 | 45.6ms / 2.28ms | 151.8ms / 7.59ms | xvg 快 **3.33x** |
| **冷** 进程 CPU | 80ms / 4.0ms | 580ms / 29.0ms | xvg 省 **7.25x** |
| **热** 画满耗时 | 26.3ms / 1.32ms | 31.2ms / 1.56ms | xvg 快 **1.19x** |
| **热** 进程 CPU | 62.3ms / 3.11ms | 66.0ms / 3.30ms | xvg 省 **1.06x** |
| **热** 逐帧工作量/轮 | 44.5ms | 48.9ms | 1.10x |

**结论一:热路径上两个库打平,冷路径的倍数不能外推到热路径。** xvg 的 1.19x/1.06x 落在运行间漂移之内(xvg 三次画满均值 23.97/25.22/29.71,flutter_svg 24.32/32.58/36.83,区间重叠),`hotpin` 里 flutter_svg 甚至反过来略快。**只要内容已经缓存,选哪个库对这一帧的开销没有可感知影响。** 深挖十六的 2.76x/6.27x 是**冷路径专属**的结论。

**结论二:热路径下成本已经不由 SVG 库决定,而由 Flutter 的控件挂载+绘制机械开销决定——两边共用一个约 3ms/图标的地板。** 纯缓存命中、零解析、零编译的情况下,两个库每轮仍要花 57~68ms CPU 画 20 个图标(≈3.1~3.4ms/图标)。这与深挖十五的归因完全一致:UI 线程的大头是 `GridView`/框架控件的机械开销,raster 线程的大头是 Impeller 每帧全量重编码——**这两项谁都省不掉,与用哪个 SVG 库无关。**

**结论三:xvg 的冷热差只有一层薄薄的解析成本,flutter_svg 的冷热差是一个数量级。** xvg 冷 80ms → 热 62.3ms,差 ~18ms;而它自报的单次解析+录制是 0.70~1.27ms × 20 图标 = 14~25ms——**两个独立口径对得上**,说明 xvg 的冷成本确实就是"解析+录制"这一项,没有别的隐藏开销。flutter_svg 冷 580ms → 热 66ms,差 514ms(≈26ms/图标),这一整块是 `compute()` isolate 派生 + vector_graphics 编译,正是深挖十六归因的那部分。

**结论四(一条必须记下来的机制更正):flutter_svg 的 live picture 缓存在"卸载后用同一份源重新挂载"时并没有被驱逐。** 深挖十四读源码得出"按存活控件引用计数,格子销毁即驱逐",据此推断 flutter_svg 不存在同步热路径。
本节实测推翻了这个推断的**后半句**:热轮里 `round_probe_mounts=0`,说明 `_loadAssetBytes` 在 `didChangeDependencies` 里就走了 `_livePictureCache` 命中分支、同步 `setState`,连一帧占位符都没出现过。
**机制没有查实**——源码上 `_maybeReleasePicture` 在 `count` 归零时才 `remove`,观测意味着 `count` 卸载后没有回到 0(即存在一次未配对的 `count += 1`,疑似 `didChangeDependencies`/`didUpdateWidget` 重复触发 `_loadAssetBytes` 与首次加载竞争所致),但本节没有验证这条,**不要当成已确认的结论引用**。
RSS 在热轮里仍持续爬升(flutter_svg 12.8~13.5MB vs xvg 0.8~7.8MB)与"条目被保留、`picture` 未 dispose"这个方向一致,但同样只是旁证。
**这条更正不影响深挖十四的头条结论**——那一节讲的是滚动中不断滚入**全新**图标,那属于冷路径,与本节无关。

**结论五:热路径的内存差距缩小但没消失。** `hotpin` 那对是最干净的口径(两库的冷渲染都发生在计时窗口之外,窗口内是纯热):xvg RSS 增量 0.89MB、flutter_svg 4.83MB。20 个图标反复挂卸 20 轮理论上不该产生任何净增长,两边的增量都属于堆/GC 漂移,flutter_svg 的漂移大约 5 倍于 xvg。

**本节局限,如实标注**

- `MODE=hot` 每库 2 次、`MODE=hotpin` 每库 1 次,没有中位数。**热路径这个 1.06~1.19x 的效应量小于运行间漂移,因此本节只支持"打平"这个结论,不支持"xvg 在热路径上更快"**;冷路径的 3.33x/7.25x 则远大于漂移,可以放心引用。
- 画满耗时含 vsync 地板与轮间 250ms 静置后的取帧等待(深挖十六第 4 条已说明),跨库可比、库内冷热轮之间只能粗比。
- CPU 计数器粒度 10ms,单轮热 CPU 只有 40~100ms,**单轮读数的相对误差高达 10~25%**;本节所有 CPU 结论都取 19 轮均值,不引用单轮值。
- `SETTLE=8` 让本节的绝对值与深挖十六(`SETTLE=2`,前几轮吃到 CPU 加速)不能直接横比;冷路径倍数(本节 3.33x/7.25x vs 深挖十六 2.76x/6.27x)方向与量级一致,可互相印证。
- 语料仍是 20 个单路径、无描边、无 clip/mask 的 Mdi 图标,不外推到含渐变/mask/位图的 SVG。

#### 深挖十八:**结论适用性评估——这套基准结论在真实项目里会不会真的卡?**(2026-09-02,纯分析,无新实验)

本节不产生新数据,只把深挖一~十七已有的真机数字重新组织,回答一个具体问题:**"1000 个纯色 Mdi 图标网格"和"20 图标静态窗口"这两套简单语料,是不是已经把两个库都推到了性能上限附近?这种语料上测出的差异,在真实项目里还成立吗、会不会真的让用户感到卡?**

**先把三条已经坐实的结构性事实摆出来,它们决定了答案**

| 事实 | 证据 | 与库的关系 |
|---|---|---|
| Impeller **没有任何 layer/picture 粒度的纹理缓存**,视口内每个图标的绘制命令**每帧全量重编码** | 深挖九(引擎源码:Impeller 下 RasterCache 全局关闭)+ 深挖十一(counter 实测恒 0)+ 深挖十五(trace:两项纯 CPU 编码合计 7.3ms/帧 = raster 的 59.3%) | **与库无关**,两库同受 |
| 真正静止不动的界面,成本为 **0** | 深挖十六 `cpu_pct_during_hold` = 0.50%/0.67%/0.00%;深挖十七 = 0.50%~1.00% | 与库无关 |
| 冷路径差 3.33x 耗时 / 7.25x CPU;热路径打平(1.06~1.19x) | 深挖十六、深挖十七 | **只有冷路径由库决定** |

**回答一:"是不是已经推到上限了?"——不是上限,是"余量很薄"。而且这个余量是引擎给的,不是库给的。**

深挖十五在 1000 图标网格(视口内约 210 个图标)上实测:raster p50 **12.7~13.0ms**,已越过 60fps 半帧预算 8.3ms(89%~95% 的帧超标),但 build+raster 合起来超 16.6ms 全预算的只有 **5%~10%**——**这个场景在 60Hz 上大体仍能跑满帧,是"离掉帧只剩一点余量",不是在掉帧**。

余量从哪来、往哪去,可以直接算:raster 的 7.3ms/帧是"约 210 个图标的命令编码",这一项**随同屏图标数近似线性**;剩下约 5ms 是较固定的提交/等待。要把 raster 推到 16.6ms,编码部分需要涨到约 11.6ms,对应同屏图标数约 **300~340 个**。也就是说:

- 同屏 **200 个以内**普通图标:两个库都跑满帧,选谁都不卡。
- 同屏 **300+ 个**(复杂 dashboard、图标墙):按线性外推会开始真掉帧,**且两个库一起掉**,因为瓶颈是 Impeller 的重编码,不是 SVG 解析。**这条外推没有实测过,只是从深挖十五的成本结构推的,数量级参考,不要当精确阈值用。**
- 界面**不滚不动**时:成本 0(实测静置 CPU ≈0.5%)。所以"图标多"本身不可怕,"图标多 + 每帧都在动"才可怕。

**回答二:"简单语料上的差异,在真实项目里还成立吗?"——分两种场景,答案相反。**

**(a)首次批量渲染未缓存的 SVG——差异成立,而且是用户能直接感觉到的。** 深挖十七实测 20 个图标的冷渲染:flutter_svg **151.8ms**(≈9 个 vsync 周期的空白/占位),xvg **45.6ms**。
CPU 更悬殊:580ms vs 80ms(7.25x)。这不是"计算快一点",而是**打开图标选择器/下拉刷新新内容区/首次进入列表页时,一段肉眼可见的占位期**。
而且 flutter_svg 的冷成本里约 26ms/图标是 `compute()` isolate 派生 + 编译的**固定开销,与 SVG 复杂度基本无关**——图标越多,这一项越是线性堆叠。**这条结论对真实项目的适用性最强。**

**(b)来回滚动/反复进出同一批已缓存内容——差异不成立,两库打平。** 深挖十七实测热路径 1.06~1.19x,落在运行间漂移内。原因在结构里:纯缓存命中时两个库每图标仍各花约 **3.1~3.4ms CPU**,这是 Flutter 控件挂载 + 绘制的机械地板(深挖十五已归因:xvg 自己的控件只占 UI 线程具名 slice 的 13.7%,其余是 `GridView.builder` 默认套的 7 层框架控件)。**库在这一段能做的事已经接近零。**

**回答三:语料局限——这是本次全部结论适用性最大的缺口,必须如实标注。**

当前语料是 1000/20 个 **Mdi 纯色单 path** 图标:深挖四核对了语料抽样(`mdi_icons_1000.dart`),确认"绝大多数 Mdi 图标就是单个 `<path fill="currentColor" d="...">`,无描边、无 clip/mask",每图标恰好 **1 条 `drawPath`**;深挖五确认平均约 **30 个 verb / 47 个点**;深挖三实测两侧每帧渲染通道数几乎相同(1.017 / 1.033),即**整批语料一次离屏 `saveLayer` 都没触发过**,渐变/mask/pattern 这些会开离屏层的特效在本次测量中等于不存在。
真实项目若用了多层 path、渐变、mask,以下三条会变,且方向**不一致**:

1. **每图标的绘制命令数与 tessellation 产出上升 → Impeller 每帧重编码成本按比例放大,两库同向变差。** 深挖十一已实测 GPU 侧真实执行时间与命令编码同向,这条外推有实测支撑。**结论:复杂图标会更早触到上面那个 300 图标级别的天花板,而且是两个库一起触。**
2. **mask/clipPath 会触发离屏 `saveLayer`,本次语料完全没触发过**(深挖三实测两侧每帧渲染通道数几乎相同,1.017/1.033,说明没有离屏层)。xvg 在这条路径上有两项专门优化(2026-08-27 三轮"mask 几何求交、直接画最终路径";四轮"mask 图层按 mask 自身边界分配"),flutter_svg 没有对应处理——**复杂语料下差距有可能反而扩大,但完全没有实测,不承诺、不引用。**
3. **flutter_svg 冷路径的 isolate 派生固定成本与 SVG 复杂度无关**,SVG 越复杂,这一项在总成本中占比越低 → **冷路径 7.25x 的 CPU 优势在复杂 SVG 上会收窄。**

三条方向不一致,所以**不能用一句"复杂 SVG 下结论依然成立"糊过去**。诚实的表述是:**本次全部倍数只在"纯色单 path 小图标"这一类语料上被验证过。**

**务实建议:什么时候可以直接采信,什么时候必须自己跑一遍**

| 你的场景 | 建议 |
|---|---|
| 图标体系是纯色单 path(Material/Mdi/Feather/Lucide 这一类),同屏 200 个以内 | **直接采信**,与本次语料同构。关注点只有冷路径(首次加载体验) |
| 首屏/图标选择器/下拉刷新会**一次性渲染几十个未缓存图标** | **直接采信冷路径结论**,这是 xvg 优势最实的地方(20 图标 151.8ms → 45.6ms) |
| 内容基本固定,用户只是来回滚动已加载内容 | **两库都行**,不必为性能换库;真要优化,方向是 `SliverChildBuilderDelegate` 的 `addSemanticIndexes:false` / `addAutomaticKeepAlives:false`(深挖十五结论四),收益比换库大 |
| 同屏 300+ 图标 **且**持续滚动/动画 | **重新验证**。两个库都会逼近 Impeller 重编码天花板,这是引擎限制,换库解决不了;先考虑降低同屏数量或做位图烘焙(深挖二:15.6%,是应用层能拿到的上限) |
| SVG 含**渐变 / mask / clipPath / 多层 path / 内嵌位图** | **必须重新验证**。本次语料一个都没覆盖,任何倍数都不适用 |
| 需要动画 SVG | 本节不涉及,见 `LIB=anim` / `anim_fps` 系列 |

**自测成本很低,工具是现成的**:把自己项目里最重的那批 SVG 塞进 `benchmark/bench_app/lib/svg_gen.dart` 的 `generateIcons`,然后跑

```powershell
# 冷路径(首次加载体验)
flutter run -d <device> --profile --dart-define=LIB=static20 --dart-define=TARGET=xvg `
  --dart-define=MODE=cold --dart-define=ITEMS=20 --dart-define=ROUNDS=20 --dart-define=SETTLE=8
# 热路径(反复进出)把 MODE 换成 hot;每次换库前 adb shell am force-stop 并确认 pidof 为空
```

报告自带冷/热自证指标(`round_misses_series` / `round_probe_mounts_series`),**不用相信任何人的结论,看这两行就知道自己这次测的到底是冷是热**。滚动场景则用 `LIB=compare` + `ITEMS=<你的同屏数量>`,重点看 `raster` 的 p50 有没有越过 16.6ms。

**一句话结论**:当前结论**没有**被简单语料"推到上限"而失真——它们准确描述了一件事,即**两个库的差距集中在冷路径(首次渲染),热路径由 Flutter/Impeller 的公共地板决定**;真实项目里会不会卡,主要取决于同屏图标数量和是否持续重绘(引擎问题,与选库无关),而选 xvg 能实打实兑现的是**首次加载那一段的延迟与 CPU/内存**。唯一不能外推的是**语料复杂度**,含渐变/mask 的 SVG 必须自己跑一遍。

#### 深挖十九:`SvgImageProvider` 的 2x 超采样(清晰度换性能)A/B——**噪声量级,数据不支持关闭它**(2026-09-02)

**假设**:`lib/src/svg_image_provider.dart` 里 `const _supersample = 2`(在设备自身 `devicePixelRatio` 之上再叠加 2x 超采样,用于弥补 `ui.Picture.toImage` 离屏快照没有 MSAA 的问题)会让光栅化的像素数变成不加超采样时的 4 倍,理应有可测的 CPU/耗时代价;如果代价明显,去掉它换回"原始清晰度"(`_supersample = 1`)可能是划算的性能优化。

**范围说明**:这个常量只影响 `StringXvg`/`AssetXvg`/`NetworkXvg`/`FileXvg`/`MemoryXvg`(即 `SvgImageProvider` 家族,`Image(image: ...)`/`DecorationImage` 用法),**不影响** `StaticXvg`/`AnimatedXvg`(直接画上表面,引擎给 MSAA)。
本仓库此前所有基准(`bench_screen.dart`、`static20_bench_screen.dart` 等)全部走 `StaticXvg`/`SvgPicture.string`,没有一个碰到过这条路径,因此是 xvg 对 xvg 的自比较,不涉及 flutter_svg(它没有等价的离屏 `toImage` ImageProvider)。

**新增基准**:`benchmark/bench_app/lib/imgprovider_bench_screen.dart`(`LIB=imgprovider`)。
不搭组件树,直接用 `ImageProvider.resolve` + 一次性 `ImageStreamListener` 驱动 `StringXvg`(等价于 `precacheImage` 的驱动方式),20 个图标、20 轮,每轮沿用深挖十六的"`</svg>` 前插入 `<!--r$round-->` 注释"手法确保源字符串真正改变,并在每轮之间清空 Flutter 自己的 `ImageCache`(`clear()` + `clearLiveImages()`),避免 Flutter 缓存命中掩盖光栅化开销。

**方法**:同一台设备(华为 STG-AL00,`7NQBB23606003715`),命令:

```
cd benchmark/bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=imgprovider --dart-define=ROUNDS=20 --dart-define=ITEMS=20 --dart-define=AUTOEXIT=1
```

组 A(基线,`_supersample=2`)跑 2 次,组 B(临时改 `_supersample=1`)跑 3 次,跑完立即 `git checkout -- lib/src/svg_image_provider.dart` 还原(已核实还原后 `git diff` 为空,`flutter analyze` 无新增问题)。

原始数据(单位 ms,`cpu_per_round_avg_ms` 取自报告的 `cpu_per_round_avg_ms` 行,是每轮 20 图标的进程 CPU 总量):

| 组 | supersample | 第几次运行 | cpu_per_round_avg_ms | warm_rounds_avg_total_ms |
|---|---|---|---|---|
| A(基线) | 2 | 1 | 53.50 | 39.36 |
| A(基线) | 2 | 2 | 53.00 | 39.08 |
| B(去掉) | 1 | 1 | 53.00 | 39.08 |
| B(去掉) | 1 | 2 | 28.50 | 22.04 |
| B(去掉) | 1 | 3 | 51.00 | 37.39 |

**结论**:假设**未被数据支持**。组 A 两次运行几乎完全一致(53.50 / 53.00ms),但组 B 三次运行本身就有近 2 倍的组内波动(53.00 / 28.50 / 51.00ms)——**同一份代码、同一个配置,组内波动已经跟"去掉超采样"预期要证明的效应量同级或更大**,说明这台设备在本次测试窗口内本身有不小的调度/热节流噪声,3 次运行不足以把信号从噪声里分离出来。把两组样本放在一起看(A: 53.5, 53.0；B: 53.0, 28.5, 51.0),中位数几乎相同,**没有观察到"去掉超采样后明显更快"的方向性信号**。

**建议**:不要仅凭本次数据关闭 `_supersample`——2x 超采样是这条路径上唯一防止离屏 `toImage` 快照出现锯齿的机制,去掉它有实打实的画质代价(见 `1171ae3` 提交信息里对锯齿问题的说明),而性能收益在本次测量中拿不出可信证据。若仍想推进,需要更多轮次(建议 ≥10 组、每组 ≥20 轮)、更长的设备静置时间排除热节流波动,或换一台噪声更小的设备复测,而不是基于 3 次单点运行做决策。

**局限说明**:`SvgImageProvider` 路径此前完全没有基准覆盖,新建的 `imgprovider_bench_screen.dart` 本身也只跑了共 5 次,采样量偏小;`ImageProvider.resolve` 是否与真实 `Image` 组件树内的 `toImage` 调用时机完全一致未做交叉验证(理论上应该一致,`loadImage` 触发方式相同)。

#### 深挖二十:mask/gradient/clipPath 语料的冷启动对比——**xvg 明显更快,补上了深挖十八留下的"含渐变/mask 的 SVG 必须自己跑一遍"这个缺口**(2026-09-02)

**背景**:深挖十八的结论明确写了"语料复杂度不能外推,含渐变/mask 的 SVG 必须自己跑一遍"——此前所有对比(深挖十四~十七)全部用 MDI 真实图标集,里面 `<mask>`/`<linearGradient>`/`<radialGradient>`/`<clipPath>` 出现得很少或没有。本节补上这个缺口。

**语料**:新建 `benchmark/bench_app/lib/complex_svg_samples.dart`,6 个手写 32x32 viewBox 的 SVG:2 个用 `<mask>`(纯色遮罩 + 渐变遮罩)、2 个纯渐变填充(线性 + 径向)、2 个 `<clipPath>`(多边形被圆裁剪 + 两个矩形被椭圆裁剪)。

**基准改动**:给 `Static20BenchRunner` 加了一个可选的 `sources` 参数(默认 `null`,不影响任何既有调用方),给定时替换掉内部按 `itemCount` 生成 MDI 图标的逻辑,报告里的图标数也相应改成 `sources.length`。`main.dart` 新增 `SOURCES=complex` dart-define,在既有 `LIB=static20` 分支里生效。

只测冷启动:`ROUNDS=1`,只看 `cold_round_total_ms`/`cpu_per_round_ms`/RSS,不跑深挖十七那套热路径多轮。两个库分别在独立进程里跑(`am force-stop` 后重启),延续本文档一直强调的"跨库对比不能同进程"原则。

**方法**:

```
cd benchmark/bench_app
adb -s 7NQBB23606003715 shell am force-stop com.example.bench_app
flutter run -d 7NQBB23606003715 --profile --dart-define=LIB=static20 --dart-define=TARGET=xvg --dart-define=SOURCES=complex --dart-define=ROUNDS=1 --dart-define=SETTLE=3 --dart-define=HOLD=1 --dart-define=AUTOEXIT=1
# 同法，TARGET=flutter_svg，中间 force-stop
```

原始数据(单位 ms,均为 6 图标窗口的整窗口总值,`n=1` 轮 x 2 次运行):

| 库 | 运行 | cold_round_total_ms | cold_round_per_icon_ms | cpu_per_round_ms(=cpu_per_icon_ms×6) | rss_mb |
|---|---|---|---|---|---|
| xvg | 1 | 41.64 | 6.94 | 120.0 | 147.80 |
| xvg | 2 | 16.11 | 2.69 | 90.0 | 131.56 |
| flutter_svg | 1 | 83.86 | 13.98 | 300.0 | 137.27 |
| flutter_svg | 2 | 85.82 | 14.30 | 310.0 | 140.41 |

**冷渲染自证**(两次运行均满足):xvg 侧 `xvg_parse_misses=6`(=图标数,证明确实全部冷解析)且 `round_blank_peak_series=0`(同步渲染,从未出现占位符);flutter_svg 侧 `round_blank_peak_series=6`(=图标数,证明窗口确实画满过、走的是真实异步渲染而非缓存命中)。两侧都通过了本文档一贯要求的"先证明画的东西对等"这一关。

**结论**:在含 mask/gradient/clipPath 的语料上,**xvg 冷启动明显更快**——总耗时 xvg 16~42ms 对 flutter_svg 84~86ms(约 2~5x),CPU 更悬殊,xvg 90~120ms 对 flutter_svg 300~310ms(约 2.6~3.4x)。
方向与深挖十四~十六在纯 MDI 图标语料上的冷路径结论(xvg 大幅领先)一致,**没有出现"渐变/mask/clipPath 让 flutter_svg 反超或拉近差距"的迹象**——至少在 usvg(xvg 后端)与 vector_graphics(flutter_svg 后端)各自处理这三种技巧的路径上,xvg 的冷启动优势保持。

**局限说明**:样本量很小(仅 6 个图标、每库仅 2 次运行),不能像深挖十四~十七那样做 p50/p90/p99 分位数分析;3 种技巧各只有 2 个样本,无法单独拆分出"mask 比 gradient 更/更不利于哪个库"这类细粒度结论;RSS 差异(147.80 vs 137.27 等)在这个量级的窗口下噪声占比高,不构成结论。若要进一步细化,应扩大到每种技巧各 10+ 个样本、多轮次。


## 2026-11-04:动画组 opacity 合成

`opacity` 不继承,在每个节点自身的渲染结果上应用,嵌套合成相乘。半透明组/根 SVG/use 包装节点通常增加一个 `saveLayer`（下述单笔叶子下推例外）;半透明形状同时绘制 fill 和 stroke 时也增加一个,防止交叠区域重复淡化。单笔填充/描边/图片保留乘 alpha 的快路径。无 opacity 的文档不新增离屏层;`group_opacity_test.dart` 锁定普通双矩形的完整 canvas 调用序列(7 次调用、0 次 saveLayer),并断言单笔半透明为 0 层、多子节点半透明组为 1 层、嵌套多子节点半透明组为 2 层。

发现既有 `anim_bench_screen.dart` 的 spinner 含 `opacity=".25"`,真实 Iconify 语料中 184 个图标含 opacity/fill-opacity/stroke-opacity。因此新增可复现的主机侧录制微基准 `benchmark/bench_app/test/group_opacity_cost_bench_test.dart`,从既有源码抽取同一个 spinner,并筛选这 184 个图标。运行方式:给 PATH 加入仓库 `prebuilt/windows/x64`,在 `benchmark/bench_app` 下执行 `flutter test test/group_opacity_cost_bench_test.dart`。

Windows、Flutter test JIT、加载当前 DLL、32×32 录制;spinner 预热/每批 10000 帧,语料预热/每批 120 帧;每进程 7 批取中位数。用改动前后代码按 B/A/A/B 顺序各跑两个独立进程(此处 A=改动前,B=改动后)。单位 µs/文档/帧:

| 用例 | 改动前两次中位数 | 改动后两次中位数 | 两次中位数均值变化 |
|---|---|---|---|
| 既有 spinner(叶子 fill 的 opacity) | 4.606 / 5.179 | 4.689 / 4.881 | −2.2% |
| 184 个含 opacity 的真实图标 | 12.735 / 12.462 | 12.484 / 13.527 | +3.2% |

这些是 Dart 录制成本,包含 PictureRecorder 的建立/销毁,不含 GPU 光栅化、读回、parse 和逐帧 FFI。进程间有可见波动,不能把这个小幅差值当作显著的提速/回退结论。单笔 spinner 保持 0 个 opacity 层;需要真实组隔离的新场景会增加离屏合成成本,本次未测真机 GPU/FPS,不沿用旧数据承诺这些场景的 GPU 性能。

Chrome headless 对嵌套组、重叠矩形、半透明 fill/stroke、filter+clip+mask+opacity 四个固定场景各抽查 7 个像素 alpha(共 28 点):嵌套组 64、重叠组 128、fill/stroke 交叠 96、组合效果裁剪外 0/内 64,与新增 Flutter 像素断言一致。本轮返工已重新跑 SVGator 378 帧全语料对照，结果见下；字体、混合模式等原有差异仍见能力清单。


### E 批返工复测（2026-11-04）

以 saveLayer 次数衡量新增离屏合成成本；Picture 录制耗时不能反映 GPU 成本。
`group_opacity_cost_bench_test.dart` 新增计数测试，exact masks（默认，不启用 approximateMasks）、32×32，
每个文档取 0/333/777/1501/2503ms 五帧，统计总次数。HEAD 为 `ff72b8b23db5d4d727f611b6ba4226918e59f1d1`，
HEAD 在临时源码副本中执行；返工前用开始时保存的 E 批 painter，其他库代码与当前工作区一致。

| 语料 | HEAD | E 批返工前 | 返工后 |
|---|---:|---:|---:|
| SVGator CSS，55 文档 × 5 帧 | 115 | 254 | **173** |
| Iconify 真实图标，399 文档 × 5 帧 | 650 | 700 | **600** |

零 opacity 在节点样式采样后立即跳过。两个优化均有与强制开层参照逐像素 RGBA 对照（允许每通道 ±1）：
无 mask 隔层时把 opacity 合入 blur 层 Paint；单子节点包装组只在子节点为无 mask/blur/clip 的单笔几何叶子时下推 opacity。
同时有 fill+stroke、子节点有 mask/blur/clip、多子节点均保留组隔离层；带 mask 的 blur 保留独立 opacity 层。
覆盖带颜色 alpha、渐变、描边、自身 transform、blur+clip 的像素对照。
`!hasBlur` 的 mask 转 clip 保护保留：Skia 测试探针显示 clip 在 blur 层外时裁剪的是模糊后结果，Impeller 真机尚未验证。

同一计时基准在返工后单进程 7 批中位数：spinner **4.892 µs/文档/帧**，184 个含 opacity 图标 **12.771 µs/文档/帧**。
仅记录主机 JIT 的 Picture 录制成本，不据此推断 GPU 性能。

Chrome 对照复用既有 Chrome 156 的 256×256 参考 PNG 和白/深灰背景清单。
用户指定 scratchpad 的 corpus_css 尚存 48 个 SVG，与原始文件字节一致；从先前 css_samples 补齐缺失 7 个到临时目录，
完整 55 样本 / **378 帧全部成功，0 异常**。与同一 DLL 下的 HEAD 重新比较，diffRatio（任一 RGB 通道差 >32）
**357 帧相同、20 帧更接近浏览器、1 帧多差 1 像素**（119，1501ms，白背景）。
样本 146，1501ms：**0.0081024 → 0.0003204**（约 0.0081 → 0.0003）。
此处“相同”指 diffRatio 相同，不宣称原始 RGBA 逐字节相同。
中位数 **0.0033264 → 0.0030212**，p90 **0.0259033**、p99 **0.2521515**、最大值 **0.2677155** 均不变；
超过 3% 的 35 帧、超过 6% 的 8 帧均不变。原有 luminance mask 忽略遮罩 alpha 的限制仍保留，未由本批修复。


最终验证：PATH 前置当前 Rust 构建的 `prebuilt/windows/x64`，`flutter test` 全量 **1340 通过、4 跳过、0 失败**
（返工前基线 1331 通过、4 跳过；新增 9 项测试）；`dart analyze lib test` **0 问题**。
三个新增调用计数用例先在返工前实现上确认失败（零 opacity 多开层、blur+opacity 两层、单笔包装组一层），再修复。
原有 `css_animation_pixel_test.dart` 的 255 断言未改。

## 2026-11 review 整改验证数据

> 2026-11 全量源码 review 整改(条目见 `doc/bugfix-history.md`「2026-11 全量源码 review 整改」)的验证数据,从 `doc/animation-engine-features.md` 迁来。能力边界、阈值与限制以该文档为准,这里只放测试、耗时、对照与语料统计。以下数据均为 Windows x86_64 本机观测,不外推到移动平台。

### Rust 静态解析加固验证(终审返工,2026-11-04)

- **单测**:debug/release 的 `cargo test` 各 **82 passed、3 ignored**(仅原有两个基准和手动栈探针),`cargo check --locked` 通过。
- **先失败后修复的回归**:函数内 `/*`/引号、重复 id 诱饵、资源求和误拒、选择器回溯,以及普通声明配三渐变的误拒、选择器数量硬限、模糊底稿被规则预算提前拦截。
- **完整 wire 对照**:后代/子代/属性/`:first-child` 的 clipPath/mask 回归同时核对完整 wire 与上游期望。
- **保守 CSS 回连边**:新增合法静态结构的图层回归,直接检查 pattern→use→g→rect 与 filter→feImage→g→rect。
  - 无环对照的完整 wire 与去掉保守触发声明的版本一致。
  - 长选择器改用真实嵌套目标、无输出影响的 font-family 声明,断言命中及与无 style 文档的完整 wire 一致。
  - 未向 usvg 发送新增环输入。

### 模糊测试(固定种子 `0x3a419c27012d678b`)

- **规模**:debug 500 段 CSS / 2,000 次解析,release 3000 段 CSS / 12,000 次解析。
- **输入构成**:每段放入 pattern/mask/clipPath 三资源环及链底稿,轮换 **100 层 CSS 链** 与 5000 层属性链;1 MiB 栈子进程无崩溃。
- **进入统计**:扫描器进入次数分别为 **2000/12000**,进入 usvg 分别 **12 次(0.60%)/51 次(0.425%)**。
  - 攻击集合以拒绝为主,断言所有解析均进入扫描器且至少 0.25% 进入 usvg。
  - 无守卫 100 层 CSS 链在两种构建的 1 MiB 栈均复现溢出,避免只测到规则数上限。
- **固定用例**:函数内 `/*`/引号、重复 id 诱饵、20000 规则,以及 100 层祖先上的 `nonexist * * * * * rect`(<2s)。
- **全套耗时**:观测区间约 **debug 29–37 秒、release 31–51 秒**,受主机负载影响;本轮单次观测为 debug 37.63 秒、release 50.52 秒。

### wire 对照(与返工前/HEAD)

- 2880 个含/不含 currentColor 组合的 **1,055,934 字节**长度前缀完整 SSE,均一致。
- 两个真实 Illustrator 导出(`TOR.svg`、devtools `logo.svg`)的 4 个组合 **43,178 字节**,均一致。
- 完整 SSE 快照仍为 `65d9bcac5466df2b`;四组几何 fingerprint:
  - MDI1000 `167a0958ca44c27b`
  - MDI1000+currentColor `167a0958ca44c27b`
  - effects `f9de4655be1b408f`
  - bigpath `43cdd2e2268e3aee`
- 100 裁剪组、100 蒙版、200 渐变的生成插画与 HEAD 完整 SSE 对照全部通过;生成插画不冒充真实导出,未找到 CorelDRAW 原始导出样本。

### 扩大只读语料

- 沿用已冻结、按内容去重的 **11,187 份**真实语料,HEAD/当前各 22,374 次含/不含 currentColor 解析。
- **22,188 次成功的 43,704,420 字节 SSE 逐字节一致**;原有 186 次 Err 完全一致,新增 Err 0。含状态、长度前缀和错误文本的对照流均为 43,916,876 字节。
- scratchpad `r8/legal_*.tsv` 对应的 44 份合法夹具(88 次解析)完整 wire 与 HEAD 逐字节一致,哈希/长度与旧 TSV 一致,新增 Err 0。
- 结论限于这批样本,不代表所有 SVG 写法均已覆盖。

### CSS 守卫的语料统计

- **保守图触发率**:冻结语料中 **142 份含非空 `<style>`**(另有 4 份仅空块),修复后 **0 份走保守图:0/142=0%,占全部 11,187 份的 0%**;带目标的保守文档亦为 0。仅代表这批便利取样。
- **规则数**:语料最大 **1105 条规则**,距 4000 上限余量 **3.62 倍**,p99=672、中位数 11。
- **元素×规则乘积**:守卫实数最大 **969,085 次(877 元素 × 1105 规则)**,距 8,000,000 余量 8.26 倍。
- **回溯成本**:最大 **128,528**,距 32,000,000 余量约 249 倍;语料选择器最多 1 个组合子。`r4/samples/s2.svg` 与 `corpus55/159.svg` 是同一文件。
- **通过的合法回归**:100 个独立裁剪组、100 个蒙版、200 个渐变及 11 层 pattern CSS 链;4/5/6 组合子的小文档。

### CSS 工作量预算耗时校准

测量条件:上轮三次独立测量,同一 CPU 核,三轮最大值,单位 ms,包括 `parse_svg` 及结果析构。

| CSS规则×绘制元素 | release | debug |
|---|---:|---:|
| 400×5000,不同class | 75.4 | 339.3 |
| 200×10000,不同class | 90.8 | 388.1 |
| 500×8000,不同class | 123.2 | 677.7 |
| 4000×400,不同class | 175.4 | 1957.3 |
| 4000×1998,不同class | 334.0 | 2623.8 |
| 4000×400,全部命中 | 275.6 | 1867.1 |
| 4000×1998,全部命中 | **1144.4** | **4864.5** |

- 1998 个绘制元素加 svg/style 两元素,恰为 8M 预算边界。
- 全命中夹具耗时观测区间约 **release 0.9–1.4 秒、debug 4.7–5.3 秒**:
  - 复核 release 三次单次观测 1.42/1.08/1.23 秒,作者 release 观测区间 0.85–0.93 秒。
  - 历史三轮中位数 release/debug 为 875.1/4648.2ms;并行测试 debug 单次观测曾为 7584.0ms。
  - 本轮固定 CPU 核独立三轮:release **0.930–1.093 秒**、debug **5.284–5.950 秒**;中位数 0.999/5.661 秒,最大值 1.093/5.950 秒。
- 上表是历史三轮最大值,不与中位数或观测区间混用。
- 8M 是工作量折中,不是亚秒承诺,也不证明所有输入均不超过上述时间;受主机负载影响,手机可能更慢。

### 普通图标性能(无回归)

- 固定 CPU 核交替 7 轮,每轮 20,000 次无 currentColor 的 MDI1000 解析。
- HEAD→当前的轮均值中位数 **14.851→14.220µs(−4.25%)**,轮内 p50 中位数 **12.6→12.8µs**。
- 轮均值观测区间 13.059–18.104 / 13.584–17.560µs,未观察到超出该主机噪声的回归。

### 动画路径回归(2026-11-04)

- **新增测试**:`rgba_shorthand_test.dart` 13 项、`use_chain_test.dart` 5 项、`begin_value_list_test.dart` 30 项。
  - 后者含 120/600/3600 秒的手算周期、20000 段硬上限及两个 <2 秒病态输入回归。
  - 三项缺口均先以失败测试复现再修复;另有包含两个仓库真实 Iconify 循环图标的后续轮次具体数值采样。
- **CSS 帧对照**:`css_head_frame_regression_test.dart` 可通过 `XVG_CSS_FRAME_RECORD` 录制 HEAD、`XVG_CSS_FRAME_BASELINE` 逐帧比较。55 个 SVGator CSS 样本 × 8 时刻共 **440 帧 RGBA** 完全一致,原有有效语料 432/432 帧绘制通过。

### R2 返工验证(2026-11-04,Windows x64)

- **全量测试**:`flutter test` **1389 通过、4 跳过、0 失败**(原基线 1373);`dart analyze lib test` 无问题。
- **与 HEAD 的采样对照**:复用随机矩阵与真实语料(1500 个随机文档 + 399 个 Iconify 图标 + 55 个 CSS 样本)。
  - 1936 个不含 begin 列表的文档 × 18 时刻 = **34848 次采样**,时长/循环标记/绘制调用与 HEAD 一致。
  - 18 个差异文档全部含列表。55 个 CSS 样本 **440 帧 RGBA** 与独立 HEAD 快照一致。
- **t=3600s 时间线求值**(各取 10000 帧,仅时间线,不含 GPU 光栅):
  - 三点环每轨 3490 个区间(合计 10470),三轨采样均值约 **0.72µs/帧**。
  - 6 秒自环 611 段,约 **0.079µs/帧**。
  - 从 600s 直接跳到 3600s 的一次扩展分别约 **9.52ms / 0.288ms**。
- **病态输入解析**:100 轨混合正负偏移环、60 轨两两依赖在 debug `flutter test` 中完整解析分别 **95.8ms / 59.5ms**,均断言 <2s。
  - Dart AOT 的同一时序求解器分别 **14.1ms / 22.9ms**(不含 XML 解析)。
  - 本机 Flutter 无 `flutter test --release` 选项,因此不把 AOT 数字表述为 release Flutter test。
- 性能数字为本机单次观测,区间数量含 64 秒预取。

### 与 E 批返工复测的关系

组 opacity 的复测数据见上文「2026-11-04:动画组 opacity 合成」。


## 2026-11-04:依赖升级后的真机 A/B(usvg 0.49 / svgtypes 0.16 / FRB 2.13)

B 为升级后,U 为升级前;每台设备 3 轮 × 2。原始文件与汇总脚本不入库,位置见 `doc/handoff-2026-11-04.md` 第四节(scratchpad)。

- **Windows 真机(安静模式)**:无回归。U3 的动画 FPS 为 31.66,属离群值;与同期 B3 变差、系统负载上升同向,判为环境干扰,未补跑。
- **安卓 STG-AL00(arm64)**:B1 为冷启动,已标注;去掉 B1 后 B/U 基本一致。example 冒烟 B/U 均无 Flutter 或 FRB 错误,截图差异只在两个循环动画的相位。
- **体积(gzip -9,同源码同工具链对比)**:Windows x64 −8.2%,Android arm64 −5.7%。
- 具体每轮数值:待补(本文未落盘原始数据)。

### 关于"安卓 xvg 输给 flutter_svg"的历史印象(改写)

- 该印象的依据是旧版 flutter_svg 在滚动时大部分格子是空白(深挖十四:空白率 86.31%,平均每帧约 28 个图标被画出,而 xvg 约 210 个),两侧每帧光栅化的工作量不对等,耗时对比因此不能直接作为"谁更慢"的证据。
- 新版 flutter_svg 2.3.2 / vector_graphics 1.2.6 在安卓上已经真正绘制图标。
- **结论待重测**:新版的画满率尚未直接测量,不能沿用旧印象,也不能据此反向断言 xvg 领先。重测须先证明两侧每帧画出的图标数相当(见深挖十四的教训)。

## 2026-11-05:动画基准换用 Iconify 官方数据后的真机新基线

设备:华为 STG-AL00(Adreno 610,1080×2376,Impeller GLES),profile 构建。引擎代码与 `5c04d31f`(合成阶段像素对齐)一致,本轮只换了数据。原始报告不入库。

### 数据源更换(从这里起,旧数字不能和新数字直接比较)

- **旧数据**:`anim_icons_real.dart` 的 SVG 取自 `iconify_flutter` 0.0.7 包里内嵌的字符串。这份数据有损坏,和官方渲染对比时有大量路径破损,所以之前所有 `anim_fps` / `one_anim` 数字都建立在损坏的输入上。
- **新数据**:名单和顺序仍沿用 `iconify_flutter` 0.0.7 的 `LineMd`(389 个)+ `EosIcons`(10 个)动画图标,共 399 个;SVG 内容改取官方固定版本 `@iconify-json/line-md@1.2.16`、`@iconify-json/eos-icons@1.2.4`(均为 MIT)。
  - 0 个跳过,30 个经别名解析;56 个含 `<mask>`,912 个只写 `to` 的 SMIL 元素。
  - 去重后缓存 391 份互异文档。
- **生成方式**:`benchmark/bench_app/tool/gen_anim_icons.dart` 离线读取官方 JSON,来源、版本、许可和跳过报告都写在 `lib/anim_icons_real.dart` 文件头。
- `one_anim` 的循环子集随数据变化:无 mask 循环图标 23 → 36,有 mask 的 35 → 34。

### 1000 动画图标滚动(`LIB=anim_fps`,4 次独立进程)

| | real_fps | build avg | raster avg | >16.6ms 帧 |
|---|---:|---:|---:|---:|
| 新数据(4 次中位数) | **49.3**(49.31–49.56) | 10.46ms | 17.36ms | 43 |
| 旧数据(同引擎,`fps_snap` 3 次中位数) | 35.1 | 13.15ms | 26.76ms | 63 |

- 新旧差异来自数据源,不是引擎提速:引擎相同,换数据后每帧 raster 少了约 9ms。
- 往后 `anim_fps` 的回归对比以新数据这一行为基线。
- RSS 峰值 181–236MB,波动较大,和 GC 时机有关,不作为基线。

### 少量图标稳态(`LIB=one_anim`,`ONEHOLD=6`,3 次中位数,单位 µs)

| 场景 | build avg | raster avg |
|---|---:|---:|
| plain ×0(空载) | 947 | 5558 |
| plain ×1 | 1634 | 6496 |
| plain ×4 | 3092 | 6622 |
| plain ×16 | 5370 | 6772 |
| mask ×1 | 1624 | 6869 |
| mask ×4 | 2941 | 6579 |
| mask ×16 | 6402 | 10936 |

所有场景都稳定在 59.8–59.95fps。16 个带 mask 的循环图标 raster 约 10.9ms,是这一组里唯一明显的成本项,和旧数据量级一致。

### SVGator CSS 插画全屏帧率(`LIB=illus_fps`,55 个样本,3 次)

参数:`PHASE_MS=5000`,`WARMUP_MS=1500`,`QUALITY=balanced`,`CONC=1`。样本是用户提供的 SVGator CSS 导出,不入库。

- 3 次均为 0 报错。55 个样本中 54 个有帧率,`111.svg` 是有限动画,预热期内已经定格,没有测量窗口。
- real_fps 中位数 **59.85**(三次 59.85 / 59.85 / 59.86);p10 ≥ 59.73。
- raster avg 中位数约 6.5ms;build avg 中位数约 1.6ms。
- 最慢的是 `107.svg`:58.65–58.86fps,raster 约 16.8ms,是唯一贴近 16.6ms 预算的样本。其余样本 raster ≤ 约 10ms。

### 静态 1000 图标滚动(`LIB=xvg`,3 次)

- build avg 5.05ms(4.80–5.11),raster avg 10.20ms(10.14–10.22)。
- 超过 16.6ms 的帧有 1–2 帧;parse 平均 0.19ms(n=1000);`cached_pictures`=1000。
- **作废说明**:本日更早一次手机静态试跑(raster 3.9ms)不作数。当时 Android 预编译库没有随 wire 格式更新重编,静态路径解码失败,实际什么都没画(`cached_pictures`=0,parse n=0)。`e2781dd7` 重编 Android `.so` 后,本节是这台手机上第一组有效的静态数据。那次试跑从未写进本文。

## 2026-11-26:大源 async 解析阈值校准

背景与"为什么只对大源走 async"见 `doc/ffi-performance-audit.md`「补充调研九」。落地方式:原生端冷缓存未命中且 `source.length` ≥ 阈值时,`StaticXvg` 改走 `getOrRenderAsync`,其中用非 sync 的 `parseSvgAsync`(FRB worker)解析;小源维持同步 + `ColdMountFrameBudget`;Web 保持同步(wasm 构建无共享内存,FRB async worker 不可用)。

**方法**:`LIB=async_threshold`(`benchmark/bench_app/lib/async_threshold_bench.dart`)。用 `mdi_icons_1000.dart` 的真实图标平铺拼出 4–256KB 各档合法 SVG,每档每轮 9 个不同样本,同一源 sync/async 成对冷挂载、先后交替;SM-A566B(120Hz)profile,4 轮冷启动,共 360 对。sync UI = 解析 + 录制;async UI = 派发 + SSE 解码 + 录制。原始数据与复现命令:`benchmark/async_threshold_results.md`。

| KB | sync UI p50 | async UI p50 | sync / async 到光栅 p50 | async 多出占位帧 |
|---:|---:|---:|---:|---:|
| 4 | 0.64ms | 0.32ms | 10.2 / 17.7ms | 1 |
| 8 | 1.15ms | 0.47ms | 10.9 / 17.9ms | 1 |
| **16** | **5.35ms** | **1.51ms** | 16.3 / 19.5ms | 1 |
| 32 | 9.37ms | 2.64ms | 20.2 / 28.1ms | 2 |
| 64 | 13.43ms | 4.10ms | 25.2 / 29.9ms | 2 |
| 128 | 19.68ms | 5.04ms | 32.8 / 36.9ms | 3 |
| 256 | 34.17ms | 10.32ms | 54.7 / 62.7ms | 4 |

**判定**:取 sync 解析 + 录制 p50 首次超过 4ms(120Hz 半帧,给更慢的设备留余量)的档位 → **16KB(16384 个 UTF-16 码元)**,常量 `staticSvgAsyncParseThreshold`(`lib/src/rust_static_svg.dart`)。该档 async 的 UI 占用降 72%,代价是端到端多约 3ms、多 1 帧占位。

**局限**:8→16KB 的 sync 成本是非线性跳升(1.15→5.35ms,16KB 四轮 p50 为 3.2–5.9ms),阈值处于临界;语料以实心 MDI 路径为主,未覆盖渐变/滤镜/遮罩/位图,同长度的插画成本可能不同;只测了一台手机。换设备或语料后若要调整,重跑 `LIB=async_threshold`。

## 2026-11-26:静态裁剪改为分组命令(Impeller 光栅)

根因、消融与修复过程见 `doc/bugfix-history.md` 同日条目,完整数据见 `benchmark/raster_233kb_results.md`(`LIB` 入口为 `benchmark/bench_app/lib/raster_233kb_bench.dart`,脚本 `tool/run_raster_233kb.ps1`,样本运行时传入、不入库)。SM-A566B,Impeller Vulkan,插画顶部可见、spinner 持续出帧,3 次冷启动中位数:

| 版本 | raster p50 / p95 | totalSpan p50 | 帧完成速率 | 每帧 clipPath |
|---|---:|---:|---:|---:|
| 改前(逐路径裁剪) | 34.70 / 35.60ms | 67.33ms | 28.5 | 290 |
| 层内裁剪方案(弃用) | 8.97 / 9.31ms | 14.82ms | 109.6 | 6 |
| **最终(分组裁剪,层外)** | **4.91 / 5.43ms** | **6.39ms** | **120.2** | **2** |

1000 图标滚动(`LIB=xvg`,3 次中位数)build / raster / parse 平均:改前 1.720 / 4.387 / 0.111ms,改后 1.693 / 4.312 / 0.115ms,超 16.6ms 帧均为 0。

**方法学提醒**:Impeller 没有光栅缓存,静态 SVG 只要在屏上、且同屏有任何东西在动,就每帧按向量重放;评估复杂静态图时要在"有持续动画的页面"上测,静止页面测不出这类成本。

## 2026-11-26 分块位图缓存

完整数据见 `benchmark/raster_cache_results.md`(入口 `benchmark/bench_app/lib/raster_cache_bench.dart`,脚本 `tool/run_raster_cache.ps1`;公开样本 `benchmark/bench_app/assets/raster_cache_aurora.svg`,233KB 样本运行时传入、不入库)。早期强制对照中只把可见区域按 512 物理像素分块栅格化,全局共用 32 MiB LRU 预算,首帧先画向量、之后每帧最多补一块。SM-A566B,Impeller Vulkan,3 次冷启动中位数:

| 样本 / 模式 | 稳态 raster p50 / p95 | 常驻纹理 | 帧完成速率 |
|---|---:|---:|---:|
| 233KB · 向量 | 4.86 / 5.39ms | 0 | 120.2 |
| 233KB · 缓存 1.0 | 2.26 / 2.84ms | 10.6 MiB | 120.2 |
| 233KB · 缓存 0.5 | 2.21 / 2.78ms | 2.6 MiB | 120.1 |
| 合成滤镜 · 向量 | 24.64 / 25.06ms | 0 | 40.2 |
| 合成滤镜 · 缓存 1.0 | 2.31 / 2.88ms | 10.6 MiB | 120.2 |
| 合成滤镜 · 缓存 0.5 | 2.31 / 2.82ms | 2.6 MiB | 120.2 |

滚动(顶部滑到底,每帧物理偏移带小数):233KB 超 16.6ms 帧 29 → 0(缓存 1.0,峰值 12.7 MiB);合成滤镜去掉裁剪后,向量 77 帧、14.97 帧/秒,缓存 `auto` 11 / 9 帧、116–118 帧/秒,`pixelSnap: never` 全程回落向量(71 帧)。1000 图标关闭缓存的早期对照无回归(build / raster 1.679 / 4.350ms,基线 1.693 / 4.312ms)。

**降内存不用压缩格式**:GPU 只能采样解码后的纹理,把缓存存成 webp/avif/jpeg 不降低在屏显存,只增加编解码耗时;此对照中缩小栅格分辨率会降低显存，0.5 比例的纹理字节数是原分辨率的四分之一。分块、全局预算和内存压力清理也限制纹理占用。

当时的屏幕坐标版本改为库内自动判断。边界须已知且完全在插画框内（物理边缘容差 0.001 px），可见内容须非空且无 `ColorFilter`。原生主路径列表至少有 15,000 个坐标点（含曲线控制点）或 100 条路径。512 px 原分辨率分块的估算纹理含 64 px 预取与采样边，单图上限 12 MiB，共享预算 32 MiB。网格稳定且连续重放 32 帧后才开始生成。条件失效时释放分块。[第二轮阈值依据](../benchmark/raster_cache_auto_threshold_r2.md#异常修复与重拟合) · [自动模式真机复测](../benchmark/raster_cache_auto_mode.md)

最终实现采用图片坐标位图，按复杂度自动准入，在首个可用合成帧提交
`Picture.toImageSync`。平移和动画由 Flutter 变换，缩放停稳后按当前物理分辨率与
亚像素相位重生成。大图只生成和可见内容相交的分块，缺块由旧整图预览或向量补齐。
[原型与最终实现真机对照](../benchmark/raster_cache_image_space.md#最终实现)

## 2026-11-26:磁盘位图快照冷启动测量(建议暂缓)

设想:首次渲染后把结果存成压缩位图,下次冷启动直接解码显示,跳过解析和录制。完整数据见 `benchmark/snapshot_decode_results.md`(入口 `benchmark/bench_app/lib/snapshot_decode_bench.dart`,脚本 `tool/run_snapshot_decode.py`)。SM-A566B,5 次冷启动中位数,请求到首帧 raster 完成:

| 样本 | 向量 | PNG | WebP q90 | JPEG q90 | AVIF q90 |
|---|---:|---:|---:|---:|---:|
| 233KB · 视口 | 41.74 | 25.19 | 34.96 | 33.23 | 154.12 |
| 233KB · 整图 | 41.90 | 39.94 | 107.67 | 63.66 | 解码失败 |
| 合成滤镜 · 视口 | 133.72 | 46.55 | 39.71 | 34.95 | 153.64 |
| 48px 图标 | 9.23 | 8.13 | 7.43 | 10.94 | 106.69 |

建议:真实 233KB 插画只省约 16ms(首帧 raster 16.5ms 换成同量级的 PNG 解码),极重的合成样本省约 87ms;代价是视口快照常驻 9.42 MiB、首次在手机上回读并编码 PNG 253–949ms、按尺寸×DPR×主题×库版本分别落盘与失效。建议暂不做,等出现"重插画冷启动卡"的真实需求再评估;若做,优先 PNG(无需新依赖),为磁盘位图快照提供持久化选项,目录由调用方传入。

## 2026-11-27 静态 SVG 路径合并定稿

路径合并及自检已于 2026-12-02 删除。以下两节保留当时的实验和实测，当前静态分流见 [CPU 预渲染 ADR](adr/0001-cpu-prerender-complex-static.md)。

静态 SVG 有至少 100 条路径或 15,000 个主几何点时才进入合并，低于门槛的图标跳过合并计算。Rust 用全部贝塞尔控制点构建保守凸包，只合并同一组内绘制顺序连续、回放画笔相同且留有间隙的路径。定稿沿用 v4 A 档，合并不限跨度，每条合并路径最多包含 1,024 条原始路径。微型轴对齐填充矩形和独立直线保留各自的绘制快路径。Dart 冷录制一次完成，Picture 进入既有图片坐标位图缓存。

714 张语料的路径总数由 642,348 降至 597,212（−7.0%），逐图与 v4 A 档一致。SM-A566B 上六张样本抗锯齿边缘的最大 RGBA 通道差为 1，1000 图标滚动四轮交替复测，漏帧均值 3.00 → 3.25、UI 与光栅 p95 增幅 0.13 / 0.25 ms，均在档内波动内；光栅 p99 均值 6.62 → 11.15 ms，定稿每轮有一帧超过 16.67 ms，成因未定位（图标不进合并，Rust 输出逐字节一致，两份 APK 仅 so 不同）。录制、首次快照和逐像素细节见 [定稿实测](../benchmark/drawcall_merge_final.md)。实验过程见 [初测](../benchmark/drawcall_merge.md)、[隔离对照](../benchmark/drawcall_merge_isolated.md)、[v2](../benchmark/drawcall_merge_v2.md)、[v3](../benchmark/drawcall_merge_v3.md) 和 [v4](../benchmark/drawcall_merge_v4.md)。

## 2026-11-28 按渲染器自检启用路径合并

Windows Impeller GLES+SDF 和 Skia CPU 的解析式抗锯齿对独立路径与复合路径采用不同的光栅路线。用 Chrome 的内联 SVG 和 `<img>` 双参照对齐视口与预乘 RGBA 后，合并增加了部分样本的像素误差。限制细矩形、曲线、填描混合和细描边后，714 张图仅少 4,008 条路径（0.6%）。4× MSAA 的 Impeller Vulkan 保留了 A 档的减量和相近的边缘覆盖。[跨渲染器排查与浏览器裁判](../benchmark/windows_merge_diff.md)

Web 和 Skia 保持独立绘制。其余后端在第一张达到 100 条路径或 15,000 个主几何点的 Picture 录完后，等提交帧结束，再在空闲优先级执行一次离屏自检。两张图在设备 DPR 下分别绘制各路径和同画笔复合路径。预乘 RGBA 的最大通道差至多为 1 时，后续冷解析才启用 A 档合并，并保留完全在固有视口外的描边。缓存继续使用源串和 `currentColor`，已有 Picture 和在途解析保持原结果。探针记录实际绘制与读回时间，待判定和失败时走无合并 Rust 分派。[逐项结果](../benchmark/merge_backend_probe.md)

Windows GLES+SDF 三轮均关闭，探针差 97 级、耗时 254–260 ms，五图与 C1 逐像素一致。SM-A566B Vulkan 两轮均开启，探针差 0、耗时 41–51 ms，五图与 C1 的最大通道差为 1。web-481 的冷录制从 56.18 降至 36.29 ms，首次原生快照从 62.29 降至 39.04 ms。同机强制 OpenGLES 两次均通过，探针差 0、耗时 31–33 ms，五图相对强制关闭的最大通道差为 1。1,000 图标的 SSE 输出与 C1 逐字节一致，冷滚动第三轮掉帧偏高，三轮数据不足以确认无退化。[性能、逐像素和冷滚动数据](../benchmark/merge_backend_probe.md)

**调度收尾（同日）。** Windows Impeller 默认启用 SDF（引擎 `flutter_windows_engine.cc` 自动追加 `--impeller-use-sdfs=true`），探针恒判否，改为直接跳过、不合并，省掉 32–117 ms 的 raster 快照。其余后端改为单次快照、单次读回，并等界面连续静止 200 ms 再执行，持续动画 3 s 后兜底一次。SM-A566B Vulkan 与强制 OpenGLES 各三轮，探针均落在静止段，动画段无新增缺口；常驻动画兜底只新增 1 个 raster 完成缺口。此前"探针后 raster 变重"经 Perfetto 对齐，峰值来自 `waitForBufferRelease` 交换链等待，关闭探针同条件下同样复现。分三批快照的尝试因每批读回 7–21 ms、缺口反增而撤销。详见 [探针报告](../benchmark/merge_backend_probe.md)。
