# 渲染引擎能力清单(静态路径 + 动画路径)

> 从 `CLAUDE.md` 拆出。这是**当前能力边界**的权威参考——支持什么、明确不支持什么、阈值与已知限制是什么。本文件只保留**最终状态**,不放验收/基准记录:
>
> - 耗时、对照、语料统计、测试数量 → `doc/performance-benchmarks.md`「2026-11 review 整改验证数据」。
> - 修了什么 bug → `doc/bugfix-history.md`。
> - 早期中间态的能力清单已被取代,仅在末尾"历史沿革"留背景。

## 结论速览

- **静态路径**由 usvg 解析。原生复杂静态组件可走 CPU 预渲染。GPU 向量路径支持形状、渐变、clip、mask、pattern 和内嵌位图，滤镜支持 `feGaussianBlur`，mask 和 blur 按最近祖先生效。`Xvg` 和 `SvgImageProvider` 将含 `<text>` 的源交给 Dart 引擎，显式 `StaticXvg` 跳过文字。
- **文字源的自动分发限制**:整个源改走 Dart 路径，因此不支持 pattern/marker，filter 只支持 blur（单个 `feGaussianBlur`、单独 CSS blur 及下文限定的透明 Figma 前缀链），无 textPath/嵌入字体；其它限制以本文件“动画路径”章节为准。
- **动画路径**:原创 SMIL 引擎 + SVGator CSS 导出子集;支持 begin 值列表、数值与变换累加、组 opacity 合成与单行 `<tspan>`；事件类 begin 和 textPath 暂不支持。
- **安全边界**:静态路径有输入/嵌套/引用链/CSS/展开预算,超限返回 Err;`<image href>` 只解析内嵌 `data:` URI。
- **同步阻塞**:`parse_svg` 是同步 FRB 调用,不可信 SVG 建议放后台 isolate(见"其它展开预算与同步解析")。
- **未实测平台**:Android/iOS、32 位、wasm 及无线程目标的栈行为均未实测。

## 静态路径

### 原生 CPU 预渲染

- Android、iOS、macOS、Windows 和 Linux 的静态 SVG 组件在可见路径数达到 100 或计入曲线控制点与虚线估算的点数达到 15,000 时可交给 `resvg`。CPU 路径复用 usvg 树，支持 resvg 实现的矢量滤镜、嵌套遮罩和裁剪。Web、`SvgImageProvider` 与动画帧继续沿用各自的渲染路径。
- 在原生端，静态 SVG 组件冷加载或 `getOrRenderAsync` 缓存未命中时，至少 16 Ki 个 UTF-16 码元的源在后台 isolate 分块编码为 UTF-8，随后由 Rust 直接读取暂存缓冲。UI isolate 只传递句柄和长度。
- 含 `<image>` 或引用内嵌栅格资源的文档走 GPU 向量路径，继续支持 PNG、JPEG、GIF 和 WebP。GPU 可按原有规则生成可见分块位图缓存。
- 原生单线程只栅格化可见视口，按物理像素整数尺寸返回预乘 RGBA。单张输出超过 24 MiB 或 8,192 px 边长限制时等比降低分辨率。作业共用 24 MiB 在途预算，等待可用预算后执行。临时图层估算超过 96 MiB 时异步回退 GPU。组件卸载会取消排队或丢弃在途结果，已就绪的未领取结果在 5 s 后归还预算；组件恢复时按当前尺寸重新提交 CPU 作业。
- Android 用 SurfaceProducer 外部纹理，每个 Surface 最多 1,536 行。Surface 重建时重新提交仍显示的位图。其他原生平台每帧上传至多一条 256 KiB 条带，按整张位图先到先服务。解析树保留最近 8 项，原生像素缓存最多 32 MiB，回访时可直接提交或上传已有像素。
- 两轴分辨率比均在 `[0.8, 1.25]` 内时复用当前位图。越界后等待 150 ms 稳定再更新，期间显示旧图。合成继续遵循 `fit`、`alignment`、`colorFilter`、`pixelSnap`，并裁剪到适配视口与组件边界的交集。
- Android 默认只在 CPU 预渲染的加载和呈现阶段限制 Flutter 光栅线程的 CPU 亲和性，结束后恢复原掩码。发现多个 Flutter 光栅线程时跳过绑核。通过 `XvgCpuRaster.pinAndroidRasterThread` 可全局关闭。渲染期间暂留至少 1 MiB 的临时块，总暂留上限为 96 MiB，光栅化后交还系统分配器。Linux 和 Android 只对库自己的匿名输出映射调用 `MADV_DONTNEED`。荣耀上一轮测得的临时块回收幅度需按新释放方式重测。空闲输出缓冲满 5 s 释放，内存紧张时也会清理空闲缓冲和像素缓存。

### GPU 向量路径（Rust usvg → 显示列表 → `ui.Picture`）

支持:

- `<svg>`/`<g>`/基础形状/`<use>`/`<switch>`/`<marker>`(usvg 解析期即展开或求值,xvg 零成本继承)。
- `currentColor`+`PaintOrder`(`parse_svg(data, currentColor)`,`SvgPath.strokeFirst` 控制先描边后填充)。
- 描边按 SVG 用户空间计算。均匀缩放及旋转可展平，非均匀缩放和斜切保留局部路径与仿射矩阵。`stroke-linecap`、`stroke-linejoin`、`stroke-miterlimit` 均参与绘制，`stroke-dasharray` 和 `stroke-dashoffset` 由 usvg 重新导出的 tiny-skia-path 在 Rust 解析时切段。根 SVG 的默认相对字号为 16px。
- 线性和径向渐变保留完整仿射矩阵，支持 `objectBoundingBox`、`userSpaceOnUse` 和 `gradientTransform`。
- `visibility:hidden/collapse` 跳过不可见的路径和图片，分组中的子元素可用 `visibility:visible` 覆盖继承值。
- `<g>` 与元素的 `opacity`（含根 `<svg>`、嵌套）：按 usvg `Group.opacity` 保留成对的入层/出层命令，Dart 用 `saveLayer` 把组整体合成；重叠子元素、同一元素的填充与描边只应用一次 opacity。`fill-opacity`/`stroke-opacity` 保持 paint 级透明度，再与各层 opacity 相乘。
  - `opacity=0` 的子树直接跳过。普通 `opacity=1` 的分组直接绘制。
  - `mix-blend-mode` 和 `isolation:isolate` 复用分组合成命令。需要独立背景的裁剪、遮罩及高斯滤镜组先合成后代。遮罩与滤镜作用于这类分组的合成结果，SVG 图片与外部画布的背景隔离。
  - mask/pattern 子内容保留分组合成边界；图片包含在所属组内。
  - 无合成或裁剪边界的场景沿用扁平快路径，FRB 仍使用 SSE。
- `<clipPath>`、`<mask>`、`<pattern>`。支持 `patternUnits`、`patternContentUnits`、`viewBox` 和 `patternTransform`，贴片原点由 shader 放置。
  - 亮度(luminance)mask 现在正确计入遮罩内容自身的 alpha(此前一律按 255 处理)。
- 单个 `feGaussianBlur` 的输出及内容边界受 `<filter>` 区域约束。支持默认的 −10% / 120%、显式区域及区域的仿射变换，CSS `blur()` 沿用无 SVG 区域的绘制方式。
- `<image>`(内嵌 base64 位图,PNG/JPEG/GIF/WEBP)。

**不支持 / 已牺牲**:

- **静态路径仍不渲染 `<text>`，入口自动分发补足文字**(体积优先的刻意取舍):
  - `usvg` 依赖改为 `default-features = false` 关闭了 `text`/`system-fonts`/`memmap-fonts`,静态路径的 `<text>` 被静默跳过,不产生任何路径几何,不报错。
  - 换来 release DLL 体积从 1.052MiB 降到 0.468MiB(−55.5%)。详细调研见 `doc/size-optimization-history.md`。
  - `Xvg`/`SvgImageProvider` 将含 `<text>` 的整个源自动交给 Dart 引擎，以独立 `TextPainter` 实现文字；无动画的文档渲染后静止，不持续占用 ticker 或安排 provider 帧。
  - 显式 `StaticXvg` 只走 Rust，仍静默跳过文字；含文字时请用 `Xvg` 或 `AnimatedXvg`。
  - 自动分发后的源适用下文“动画路径”的全部边界：无 pattern/marker，filter 仅支持 blur 及限定的透明 Figma 前缀链，无 textPath、嵌入 `@font-face` 字体等。它不会将文字与其余 Rust 渲染内容混合。
  - `currentColor`/theme、colorFilter、width/height、fit/alignment/pixelSnap 继续传递；provider 使用同一尺寸与 scale 计算。文字源现在触发 Dart 路径的 `onLoaded`（零时长），默认隐式控制器短暂初始化后自动 settle；显式外部驱动仍由调用者管理。
  - **根视口映射**：Dart 固有宽高接受无单位、绝对长度和字体相对长度；百分比缺少图像容器基准时，逐轴用有效 viewBox 对应尺寸，否则用默认对象尺寸 300×150。根 viewBox 先应用位置、缩放和 preserveAspectRatio 裁剪，再应用组件 fit/alignment。Rust 缺少宽高与 viewBox 时可用内容边界推导固有尺寸，例如 500×400 的矩形得到 500×400。
  - **图片视口裁剪**：静态与动画都裁到按 `fit`/`alignment` 映射后的 SVG 视口与组件边界的交集。忽略根 `overflow`，保留 `meet` 留边内的内容。
  - `onError` 仍在帧后通知，配置的 errorBuilder 生效；未配置错误处理时沿用 Dart 路径的空盒子及 FlutterError 上报。小源同步解析，大源或内嵌图片就绪前显示 Dart 路径的尺寸占位；theme 变化重绘，不重新解析或重复报告同一解析错误。
- **filter 只做 `feGaussianBlur`**:`feColorMatrix`/`feComposite`/`feOffset`/`feBlend`/`feDropShadow`/光照类图元等全部列为后续工作,当前一律不生效(不是画错,是不画)。多图元滤镜链同样整体忽略。
- **遮罩与模糊的继承**：常规叶子回放使用最近祖先的效果；需要隔离混合背景的分组应用自己的效果。任意嵌套遮罩和滤镜仍有限制。多个祖先的裁剪会求交集。
- **静态分组裁剪**：裁剪几何存于场景级表。多笔绘制先合成，边缘覆盖率应用一次；单笔直接裁剪。已有的合成层可以承担该裁剪。
- **GPU 位图缓存**：独立子树截图使用完整向量。屏幕合成按新旧适配视口映射旧瓦片，裁到当前视口；预算只能容纳新网格时回收旧网格，由向量填补生成中的区域。
- **clip 内部的形状按并集处理**:把一个 `<clipPath>` 的所有子形状塞进同一条 `ui.Path`。重叠 + 反向绕向的极端情况下,非零环绕规则的结果与真正的布尔并集可能不同。
- **`<clipPath>` 内部元素自身再带 `clip-path` 会被忽略**(clipPath 的 `clip-path` 属性本身是支持的,走 `build_clips` 递归)。
- **遮罩矩形在有旋转时取的是变换后 4 角的轴对齐包围盒**,不是真正的旋转矩形。
- **遮罩内容 / 图案贴片内容按"朴素"方式绘制**:不再递归应用它们内部的 clip/mask/blur/pattern。也不支持遮罩内的 `<image>`。
- **`<pattern>` 贴片分辨率上限 1024px/轴**，按图案到 Picture 的矩阵缩放量推算，极端放大时会糊。Picture 录制后释放贴片的 Dart 句柄，shader 持有原生图像引用。
- **不支持嵌套 SVG**(`<image href="...svg">` 或 `ImageKind::SVG`)——静态路径直接跳过。
- **图片 z-order 简化**：无分组合成命令时图片先于路径绘制，有分组合成命令时按文档顺序重放。

### 图片来源与预算(安全策略)

- **`<image href>` 只解析内嵌 `data:` URI**:本地路径、UNC 路径、`file://` 一律不读取(防止不可信 SVG 读本地文件);`data:image/svg+xml` 同样跳过。
- **累计解码图片超过 64 MiB 预算**后,后续图片被**静默丢弃**(不报错,与"嵌套 SVG 跳过"同一类行为)。

### 输入与复杂度上限(畸形/恶意 SVG 防护)

下列检查均在 usvg 递归前执行:先迭代扫描 XML,再用引用图、SCC 与最长链 DP 检查。超限返回 Err(图片预算除外,见上)。

- **输入**:源串 ≤ **32 MiB**,元素嵌套 ≤ **128 层**。
- **引用链**:直接/图内引用链 ≤ **32 条边**。
  - 子元素的结构边权重为零,本地资源引用边权重为一。
  - 重复的平行边不改变 SCC 或最长链。
  - 互不依赖的资源不累加(已移除对独立资源求和的上限);symbol/g 内的 use 会连接成链,互不依赖的 use 数量不累加。
- **引用环**:≥3 个资源的 SCC 环返回 Err;1–2 个资源环保留 usvg 行为。
- **引用的识别范围**:
  - 属性与整个 `style=""` 中逐个提取 `url(...)`,覆盖 clip-path、mask、fill/stroke、filter 列表、marker-start/mid/end 和 marker 简写。
  - 包括注释/星号前缀的内联声明、paint 回退色、单/双引号及空白。
  - `<use>`、`<feImage>`、`<pattern>`、`<filter>` 的 `href`/`xlink:href` 纳入图;渐变 href 链由 usvg 迭代处理,不作为递归边。
  - 包含字面 `url(` 的异常资源 id 被拒绝,防止 URL 词元嵌套漏边。
- **usvg 展开**:usvg 另有 1,000,000 展开节点上限。
- **clip/mask 展开**:展开到每条 path 后累计点数 ≤ **4,000,000**、路径数 ≤ **100,000**。
- **实体**:含实体声明且实体值内有标记的 SVG 被拒绝。

### CSS 扫描与引用图

- **实现方式**:守卫独立实现,不新增依赖,不改写交给 usvg 的 SVG/CSS;词元与错误恢复边界按 usvg 0.44 使用的 **simplecss 0.2.2** registry 源码核对。
- **词元规则**:
  - 注释只在词元间跳过,函数跳到首个 `)`,内部的 `/*`、引号及花括号不另行解释。
  - 字符串按前一字节是否为反斜杠判断闭合;at-rule 按原始花括号计数跳过。
  - 非 ASCII 标识符沿用上游码点 >237 的规则。
  - `font:12px/1.5 Arial`、嵌套函数、自定义属性等虽可能被 simplecss 部分解析或丢弃,但能证明块边界一致时仍按确定图处理。
- **何时走保守图**:未闭合注释/字符串/函数、转义、非法控制字节、无法对齐的选择器结构,或声明错误恢复(恢复尾部包含可能改变边界的引号、注释、花括号)。
- **保守图的连边**:
  - 起点:CSS 非渐变目标、pattern/mask/clipPath/filter/marker/symbol,以及任意拥有权重 ≥1 引用入边的节点及其所有后代元素。
  - 终点:非渐变 URL 候选。包括经 `use`/`feImage` 引用的普通 g 子树和 pattern/filter href 继承目标。
  - 渐变及其 stop 子元素不参与全连边。
- **残余风险(误拒)**:文档同时具有 **≥3 个会递归展开的非渐变目标**时,保守图可能误判多资源环并返回 Err,合法文档也可能受影响。其它 XML、引用深度和工作量预算仍独立执行。
- **CSS 匹配与误拒边界**:
  - 已知 tag、`.class`(按 class 词元精确比较)、`#id` 约束及后代/子代/相邻兄弟关系保留。
  - 属性和伪类只放宽自身约束,仍保留同一选择器中的已知约束;未知语法走保守图的全连边分支。
  - 一个 id 对应**全部同名 XML 元素**,覆盖 usvg URL 的末个已知元素和 use 的首个元素查找;重复 id 本身不报错,只有保守图出现超深/环才拒绝。
  - CSS 与属性边共享 **32 条边**的单路径最长链限制。

### CSS 工作量上限

- **规则数**:规则/选择器近似数 **≤4000**(原始左花括号数与解析到的逗号分支数取较大者,累计所有 style);未知错误恢复中的潜在规则头也保守估算。
- **元素×规则**:元素数 × 规则数 **≤8,000,000**;CSS 新增图边同限 8M。
- **回溯成本**:不设组合子数量硬限,仅以 `Σ(元素数 × 最大元素深度^组合子数) ≤32,000,000` 限制累计回溯成本,采用饱和算术。
  - 100 层祖先上的攻击在 2 秒内被成本预算拒绝。
  - 公式是保守上界:成功的纯通配链可短路,缺失前缀的类选择器会回溯,不应当作实际匹配次数预测。
- **残余风险**:预算可能拒绝合法的大型插画或深层复杂选择器,不保证固定 CPU 耗时。
- 语料余量、耗时校准见 `doc/performance-benchmarks.md`「2026-11 review 整改验证数据」。

### 工作线程与栈(仅作兜底)

- **何时启用**:通过检查且 CSS 有非渐变 URL 目标的文档,才在原生大栈线程解析、转换和析构 usvg 树。
  - 栈大小:64 位 **64 MiB**,32 位 **16 MiB**。
  - 确定图和保守图的目标均排除渐变。
  - 普通图标、纯渐变样式、无资源样式仍内联。
- **返回前检查**:wire 的 pattern/mask 链 ≤ **32**;拒绝结果在工作线程析构。
- **失败处理**:spawn 失败或可展开 panic 的 join 错误转为 Err;栈溢出与 `panic="abort"` 无法由 join 恢复。
- **无线程目标**:wasm/none/uefi 仍内联执行相同源图和 CSS 预算检查。
- **标定**:Windows x86_64/usvg 0.44 的无保护 1 MiB 栈子进程:
  - release marker/pattern 32 与 64 层成功;debug 32 层成功、64 层溢出,因此两种构建统一取 **32**。
- **残余风险**:
  - 没有对每种上游递归组合证明固定栈/时间上界;一至二资源环保留上游语义。
  - 未使用资源、重复 id 候选和歧义 CSS 仍可能导致保守误拒。
  - Android/iOS、32 位 16 MiB 栈、wasm 及无线程目标的栈行为均**未实测**,不声称与 Windows 等价。

### 其它展开预算与同步解析

- **`parse_svg` 是同步 FRB 调用**,执行于调用线程(通常是 UI isolate;内部工作线程仍需同步等待)。
- 额度内的重负载输入在本机 release 约 1 秒量级、debug 约 5 秒量级,手机可能更慢;8M 工作量预算是折中,不是亚秒承诺。
- **建议**:在后台 isolate 解析不可信 SVG。
- 图片累计解码预算按上文规则静默丢弃超额图片;其余超限返回 Err。

## 动画路径(原创 SMIL 引擎,`lib/src/animation/`)

**元素**:`<svg>`（含嵌套视口）/`<g>`(含 `transform`)/`<a>`/`<switch>`/`<path>`/`<circle>`/`<rect>`(含 `rx`/`ry`)/`<ellipse>`/`<line>`/`<polyline>`/`<polygon>`/`<use>`/`<symbol>`（经 use）/`<text>`/`<tspan>`/`<image>`/`<linearGradient>`/`<radialGradient>`/`<clipPath>`/`<mask>`。

不支持 `<pattern>` 或 `<marker>`；含文字的静态源自动走本路径时也适用。

**视口与绘制**：

- 几何、描边及字号接受无单位数字和 `px`、`pt`、`pc`、`mm`、`cm`、`in`、`em`、`ex`、`%`。百分比按最近 SVG 视口的用户空间宽、高或归一化对角线换算；字号百分比用继承字号，`ex` 用字体度量不可用时的 0.5em 回退。[SVG 2 坐标与单位](https://www.w3.org/TR/SVG2/coords.html)
- 嵌套 SVG 以及 `<use>` 引用的 symbol/svg 建立自己的视口，应用 viewBox 与 preserveAspectRatio。默认裁剪到视口，`overflow="visible"` 可取消嵌套视口裁剪。`<switch>` 选第一个条件匹配的可绘制子元素。主 isolate 为 `systemLanguage` 获取语言快照，主线程和 worker 共用，文档缓存按语言区分。`<a>` 渲染内容及样式，图片模式下无链接交互。
- `color` 可从属性或 CSS 继承，theme 提供最外层 `currentColor` 默认色。fill/stroke 支持 URL 后的回退色和 `inherit`，无效颜色声明保留原有有效值。支持继承的 `paint-order` 调整填充与描边顺序。
- 裁剪支持 `clipPathUnits`、裁剪定义和形状自身的 `clip-path`。遮罩支持 `maskUnits`、`maskContentUnits` 以及显式区域；默认包围盒区域各边向外扩 10%。精确与近似路径均应用遮罩区域。[CSS Masking](https://www.w3.org/TR/css-masking-1/)
- 内嵌栅格图片支持 preserveAspectRatio 的 `none`、对齐、`meet` 和 `slice`，默认 `xMidYMid meet`。

**SMIL 动画**:

- 时钟值支持 `HH:MM:SS(.fff)`、`MM:SS`、`Nh`、`Nmin`、`Ns`、`Nms` 和纯数字(秒);所有使用 `parseSmilDuration` 的时序字段共用此解析。
  - 非法值沿用零回退;有限时长超过 1e7 秒时饱和至 1e7 秒,正向 `begin` 超限则永不开始。
  - `NaN`/`Infinity` 仍按非法值处理。
- `<animate>`:`values`/`from-to`/仅 `to`(to-animation)/`by`/`from-by`、`dur`、`begin`(数值偏移、syncbase 与分号列表)、`fill="freeze"` vs 复原、`repeatCount`(有限/`indefinite`)、`repeatDur`、`calcMode`(`linear`/`discrete`/`paced`/`spline`)、`keyTimes`、`keySplines`;任意单数值展示属性动画(通用,不限于 `stroke-dashoffset`)。
  - **to-animation 基础值**:解析期取目标自身展示属性、行内 `style` 与已有 `<style>` 级联结果;继承沿用渲染器规则(`stroke-dashoffset`/`stroke-width`/`fill-opacity`/`stroke-opacity` 继承,`opacity` 与几何数值不继承),缺省取现有通道的初始值;`<use>` 取实例祖先链。`fill`/`stroke` 同样支持仅 `to` 的字面颜色插值,fill 缺省 black,stroke 缺省 none 时丢弃;基础涂料为 none/currentColor/渐变引用等无法解析的颜色时也丢弃。
  - 数值 `additive="sum"` 将当前样本加到底值或先前轨道输出，`accumulate="sum"` 将每轮末值累加到后续迭代。`repeatDur` 与 `repeatCount` 同写时以先结束者为准，支持在半轮中定格。
  - 解析时验证 keyTimes 的项数、端点与顺序，以及 spline 的段数和坐标范围。无效时间列表使轨道失效，默认等距时间点仍可搭配有效 spline。[SVG 1.1 动画](https://www.w3.org/TR/SVG11/animate.html)
  - **to-animation 的底值边界**：解析时固定，不跟随同一属性上的其它轨道实时变化。数值及变换通道支持相加，颜色和路径变形仍只支持替换。
- `fill-opacity`/`stroke-opacity`(静态属性与 `<animate>`/`<set>` 驱动均支持):
  - **继承属性**(与不继承的 `opacity` 不同),取值钳制到 `[0, 1]`;纯色、渐变着色器、`<text>` 填充都生效。
  - 最终 alpha = 颜色自身 alpha × `fill-opacity`(描边为 `stroke-opacity`)× `opacity`。
- **组 opacity 合成**(规范见 [SVG 1.1 §14.5](https://www.w3.org/TR/SVG11/masking.html#ObjectAndGroupOpacityProperties),回归见 `test/animation/group_opacity_test.dart`):
  - `opacity` 是**本节点自身的不透明度,不继承**;祖先与子节点在合成时相乘(两层 `.5` 得 `.25`)。
  - 半透明 `<g>`、根 `<svg>`、展开后的 `<use>` 包装节点先用 `saveLayer` 合成整个子树,重叠子元素不会额外加深。
  - 叶子只画 fill 或 stroke 时,把自身 opacity 乘进 Paint/渐变 alpha;同时有 fill 与 stroke 时先合成二者再应用 opacity。
  - 效果顺序统一为 filter → clip → mask → opacity,SMIL/CSS opacity 动画同样适用。
  - 当前帧采样 opacity 为 0 时,在任何节点级 save/saveLayer 前跳过整棵子树;后续非零帧恢复绘制。
  - 无 mask 隔层的 blur 将 opacity 合入模糊层 Paint。
  - **opacity 下推**需同时满足:包装组自身无 blur/clip/mask,且其唯一子节点是单笔几何叶子(非 `<text>`/`<image>`、非组、自身无 blur/clip/mask)。
    - 满足时包装组 opacity 与叶子自身 opacity 相乘后下推给叶子,避免开层。
    - **残余风险**:自重叠 stroke 下推后统一 alpha 的行为只在 Skia 上验证过,Impeller 真机未验证。
  - 带自身 transform 的节点在 transform 后开启 mask/blur 图层:blur sigma 随节点自身 transform 缩放(更符合 SVG 规范),clip 裁剪模糊后的结果,与无自身 transform 的节点统一(此前是先 clip 再模糊)。
- 颜色支持 CSS Color 4 十六进制 `#rgb`/`#rgba`/`#rrggbb`/`#rrggbbaa`:
  - `#rgba` 各位复制为完整字节,alpha 在末位(如 `#36c8` → `0x883366cc`)。
  - 属性、行内 style、CSS、关键帧、渐变 stop-color 与 SMIL 颜色通道共用相同语义。
  - 普通节点的 SMIL `fill`/`stroke`/`stop-color` 也接入颜色通道,支持多段 `values` 与 `calcMode="discrete"`,组上的 fill/stroke 动画可沿子元素继承。
  - `attributeName="color"` 改变沿子树求值的 `currentColor`。

### begin 和活动区间

- **语法**:分号分隔的 offset(`1s`、`+0.5s`、`-1s`)、syncbase(`id.begin`/`id.end` ± offset)与 `indefinite`。
  - 忽略空白、空项和末尾分号;`indefinite` 不产生实例。实例去重并按时间排序。
- **属性生效范围**：单值 begin、begin 列表及其 syncbase 依赖均支持 `restart`、`end`、`min` 和 `max`。显式 end 截断时，freeze 保持截断点的样本。min 延长活动区间时，简单动画结束后 remove 恢复底值，freeze 保持末值。
- **restart**:默认 `always`(新区间截断旧活动区间)、`whenNotActive`(忽略活动期间的实例)、`never`(只用首个实例)。
- **区间语义**:
  - 活动区间为 `[begin,end)`,先丢弃 `end≤0` 的过去区间,再应用 restart 与配额。
  - 所有显式 end 实例均早于 begin 时不建立该区间。
  - 由 dur×repeat、end 实例、min/max 限定;按区间内局部时间采样,fill=freeze 在间隙及最后区间后保持相应区间末值。
- **规范依据**:[SMIL Timing and Synchronization](https://www.w3.org/TR/REC-smil/smil-timing.html)。

### begin 列表的依赖与上限

- **依赖传播**:syncbase 传播目标的所有已接受 begin/end 区间实例,包括依赖列表的单值 syncbase。
- **按需扩展**:正向依赖使用时间堆按需扩展,每块预取 64 秒,历史区间二分定位。
  - 单种子、每轨至多一条同步入边且环周期不短于各轨活动期的负 end 偏移环也可安全按需扩展。
- **持续产生新实例的环**(svg-spinners 三点环、line-md `1s;id.begin+6s` 自环等)把 `hasIndefiniteLoop` 置为 true,不再用展开片段的有限末端停掉 Ticker;无种子/零时间闭环不制造无限实例。
- **硬上限**:
  - 每条动画 **20000 个区间**(1.05 秒周期约 5.8 小时、6 秒周期约 33 小时)。
  - 整个文档最多保存 **100000 个区间**;起点限制在 **±1e7 秒**内。
  - 整个文档共用累计 **600000 工作单位**(引用实例访问、候选处理、通知与排序/比较预留),初始解析和惰性扩展均计入。
- **复杂图**:复杂负偏移、动态 end 与不收敛图使用此预算约束的固定点求解,可能提前触顶。
- **触顶处理**:任何安全预算耗尽都标记**整个连通分量** `instancesTruncated`,保留已接受结果并停止扩展,不提交半成品。超限时间不饱和成伪造 begin。
- **旧路径不变**:无开始列表和时序约束、且不依赖受约束轨道的单值轨道沿用原采样路径。

### begin 列表的残余限制(如实记录)

- **走"固定点求解"的图会在数分钟后停**:
  - syncbase 的 `end=` 依赖、无法提前预知 end 的负偏移环,不能按需无限扩展,只用有预算的固定点求解展开一段,实测约 2–5 分钟(130s/221s/279s)后动画停止。
  - 此时 `hasIndefiniteLoop=false`、Ticker 随之停止。
  - 仓库 399 个 Iconify 图标里没有这类写法;常见的 svg-spinners/line-md 循环(`0;id.end`、`1s;id.begin+6s`)走按需扩展路径,不受此限。
- **触顶后的表现**:每轨 20000 个区间或文档 100000 个区间用尽后,不崩溃、不伪造 begin;动画回到基值(fill=remove)或定格在末值(fill=freeze),Ticker 仍在空转。每个文档的区间内存上限约 10 MB(每区间约 77–114 B)。
- **偶发的假无限循环**:`hasPendingInstances` 只看"图中有环且队列非空",像 `begin="0;100s;a.end" restart="never"` 这种实际只播一次的文档,会被标成 `hasIndefiniteLoop=true`,Ticker 不停。只多耗帧,画面正确。
- **事件类 begin 不支持**:在列表中永不触发,见下文"明确不支持"。
- 长远方向:对环做周期检测、按时间取模外推,可做到常量内存的真无限循环并消除触顶问题。

### 其它 SMIL 元素

- `<animate attributeName="d">`(路径变形):
  - 各关键帧的 `d` 在**解析期**规范化为绝对 `M`/`L`/`C`/`Q`/`A`/`Z`(相对坐标转绝对、`H`/`V`→`L`、`S`→`C`、`T`→`Q`)。
  - 命令序列与参数个数完全一致时逐参数插值,逐帧直接用数值构建 `ui.Path`(不再解析字符串);不一致则退化为**离散**(按规范,`n` 个值把时长等分为 `n` 段切换)。
  - 支持 `values`/`from-to`/仅 `to`(基础值取目标 `<path>` 自身 `d`,缺失时丢弃)、`keyTimes`、`calcMode`(`linear`/`discrete`/`spline`+`keySplines`;`paced` 对路径无定义,按 `linear` 处理)、`begin`(偏移与 syncbase)、`dur`、`repeatCount`、`fill="freeze"`。
  - 计时与数值动画共用同一套设施(`SmilTimed`/`_resolveTiming`/`_locateSegment`)。
- `<set>`:单值离散动画。
  - `begin` 之前不覆盖(显示静态属性);**无 `dur` = 活动期无限**,从 `begin` 起一直保持;有 `dur` 且无 `fill="freeze"` 时结束后撤销覆盖。
  - 数值属性(`opacity`/`fill-opacity` 等,`to` 必须是纯数字)复用数值通道,`d` 复用路径通道。
  - 无 `dur` 的 `<set>` 忽略 `repeatCount`,其结束时刻按 `begin` 计,不会让 Ticker 一直跑。
- `<animateTransform>` 支持 translate/scale/rotate/skewX/skewY、`by`、`from-by` 及 `accumulate="sum"`。默认 replace 以文档顺序覆盖前面的生效变换与底层静态变换；`additive="sum"` 拼接变换。仅 `to` 仍以该类型的恒等值近似起点。
- `<animateMotion>`:自身 `path="..."` 与 `<mpath href="#id">`。
  - 弧长参数化用 `dart:ui` 的 `Path.computeMetrics()`+`getTangentForOffset()`(129 个等弧长采样点,逐帧线性插值)。
  - `rotate="auto"`/`"auto-reverse"`/固定角度;`keyPoints`/`keyTimes`/`keySplines`/`calcMode`。
  - 已知简化(与 SVG 规范默认值不同):无 `keyPoints` 时行为等价默认 `paced`,有 `keyPoints` 但未指定 `calcMode` 时默认 `linear`。
- `<use href>`/`xlink:href`:解析阶段从源 XML 重新解析目标(SVG2"影子树"读法,含目标自身动画)。
  - 前向引用、use→use→g、use→symbol 内含 use、环检测均支持(`_maxUseDepth = 10` 兜底)。
  - 链式 use 同样参与原有整实例展开预算预检和计费。
- 单值 syncbase `begin`(`id.begin`/`id.end` ± 偏移,且不依赖列表):沿用三色 DFS 解析绝对时间,支持任意长依赖链、前向引用。
  - 成环 → 该动画 `begin` 置为 `kSmilNeverBegins`(永不触发)。
  - 引用不存在的 id → 回退纯偏移。
  - 引用 `repeatCount="indefinite"` 动画的 `end` → 同样失效。
- 具名 CSS 颜色、`rgb()`/`hsl()`:靠 Rust 侧 `svgtypes` 一次性归一化为 hex(仅解析阶段调用,逐帧仍是纯 Dart 数值插值)。
- 动画渐变:`<stop>` 的 `stop-color`/`stop-opacity`、渐变自身 `x1/y1/x2/y2/cx/cy/r/fx/fy` 均可被 `<animate>` 驱动,每帧重采样重建 shader(无假设静止的缓存)。
- 动画 `<clipPath>`/`<mask>`:裁剪路径/遮罩内容按当前帧采样(不是只按静止态生效一次)。
- `<text>`/单行 `<tspan>` 继承字号、字体、锚点及填充样式。支持每段一个 `x`/`y`/`dx`/`dy`，按定位块应用 text-anchor；跨段排版、逐字坐标列表、textPath 及文字内容动画仍有限制。
- `<image>`:`resolvedImage` 异步解码 `data:` URI(base64),ticker 等解码完成后才启动,避免动画偷跑进度。
- `feGaussianBlur`(`filter="blur(Npx)"`,或 `filter="url(#id)"` 指向单个 `<feGaussianBlur>`(in 为空或 SourceGraphic)或下文的透明 Figma 前缀 filter):`canvas.saveLayer` + `ui.ImageFilter.blur` 包裹节点子树。

### CSS 动画(SVGator CSS 导出 + 通用子集,2026-11-03 起播放)

- **接入方式**:检测器识别 `@keyframes`(含 `-webkit-`/`-moz-`/`-o-`/`-ms-` 前缀;只有 `@keyframes` 无引用也走动画路径,属保守误判),解析期把 `@keyframes` 编译进现有时间线,不新增运行期通道。
- **层叠**:`<style>`(`#id`、class、标签、后代、子代、属性选择器、`*`、`!important`)与 `style=""`,按特异性与顺序层叠覆盖属性表。
- **`animation` 简写与长写**:
  - `duration`/`delay`/`iteration-count`(含 `infinite`)/`fill-mode`/`direction`(`normal`/`reverse`/`alternate`/`alternate-reverse`)/`timing-function`。
  - 逐关键帧 `animation-timing-function`(`cubic-bezier`/`steps`/关键字),缺省取 `animation` 级缓动;缺端点按元素静态值补齐。
- **可动画属性**:
  - 数值属性(`opacity`、`stroke-width`、`stroke-dashoffset` 等)。
  - `transform` 列表(`translate`/`rotate`/`scale`/`skew`),按"第 k 个函数各自插值"编译为按序叠加的变换动画;CSS `transform` 生效期间**替换**静态 `transform` 属性,未生效时用静态值。
  - `offset-path: path()` + `offset-distance`/`offset-rotate`(自适应等弧长采样 128~2048 段)。
  - `d: path()` 变形(命令不兼容时退化为离散并记为近似)。
  - `fill`/`stroke`/`stop-color` 颜色(含与 `none` 之间的切换,按进度 ≥0.5 翻转)。
  - `stroke-dasharray` 列表(各帧补齐到公倍长度,上限 32)。
- `alternate`/`reverse` 在全部通道(数值、变换、运动、颜色、路径、列表)按时间反转实现;`steps()` 缓动在各通道一致。
- 带颜色动画的节点位于 `<mask>` 内时自动走精确管线;`<mask>` 内的 `transform` 动画经 M2 验证有效。

### 补齐的渲染保真度(2026-11-03,由浏览器逐帧比对发现)

- `fill-rule`/`clip-rule`(`evenodd`,含继承、`style`/`<style>` 来源,混用规则的 clipPath 经 `Path.combine`)。
- `<mask mask-type="alpha">`(精确与近似两条管线都按 alpha 判定)。
- `feGaussianBlur stdDeviation` 双值(`"x y"`,取平均近似,非均匀模糊未实现)。
- 紧凑圆弧标志位(`a1 1 0 011 1` 写法)。
- `opacity` 钳制到 `[0, 1]`;`display="none"` 整棵子树不绘制。
- `clip-path`/`mask` 随节点自身 `transform` 生效(此前落在父坐标系)。
- 根 `<svg>` 的 `background-color`/`background` 纯色背景(含 `style=""` 与 `<style>` 规则来源)铺满整个绘制区域,与浏览器一致;只认十六进制、`rgb()`、`transparent`。

**驱动方式**:原始 `Ticker`(非绑定 `[0,1]` 的 `AnimationController`)——文档含 `repeatCount="indefinite"` 或持续产生 begin 实例的列表环时永久 ticking,否则在所有动画的 `begin + dur * repeatCount` 都结束后自动停止,不白白消耗帧(无 `dur` 的 `<set>` 在 `begin` 之后值即恒定,按 `begin` 计结束)。

## 动画路径:明确不支持与已知限制

### SMIL

- **事件类 `begin`** 不支持:`click`、`id.click`、`repeat(...)` 等,以及 `wallclock()`、`accessKey()`。
  - 在 begin 列表中这些项永不触发,其它有效项继续生效;单值 begin 保留既有零偏移回退(立即开始)。
  - 已评估不做:需要"事件监听 + 时间线动态重触发",与当前"一次性建好全时间线、之后纯按 elapsed 驱动"的架构冲突,属架构级改动,建议单独排期。
- **`<set>` 只支持数值属性与 `d`**:`to` 为非数字(如 `visibility="hidden"`、`fill="red"`、带单位的 `"2px"`)的 `<set>` 解析期丢弃。
  - `<animate>` 支持 `fill`/`stroke`/`stop-color`/`color` 字面颜色插值。
- **路径变形限制**:
  - 各帧命令序列/参数个数不同,或圆弧的 large/sweep 标志位不同,退化为离散(不做点重采样、不做子路径对齐)。
  - 不支持 `by`/`additive`/`accumulate`;`fill-opacity`/`stroke-opacity` 不支持百分比写法。
- **颜色**:OKLCH 等感知色彩空间插值不支持,只做逐字节 ARGB 插值;"作用在渐变属性/`<stop>` 上"的动画仅限 `<animate>`。

### CSS 动画的边界

- `transition-*` 不支持(243 个 SVGator 样本里 0 次)。
- `@media`、`@import` 整块忽略。
- `calc()` 声明直接忽略,保留前面的有效 CSS 值。
- 带逗号回退的 `var(--x, fallback)` 也保留前值,不解析自定义属性、不套用 fallback。
- 无回退 `var()`、`env()` 及 `initial`/`unset`/`revert`/`revert-layer` 仍清除同属性已累计的 CSS 值,随后回落到元素表现属性(未写表现属性时再按继承/默认值处理)。
- SVGator **JS 导出**不支持(闭源播放器、无公开规范,见 `doc/svgator-positioning.md`)。

### CSS 动画的已知限制

- `d` 动画的缓动 y 值过冲时被钳制在 `[0, 1]`。
- `offset-path` 与 `transform` 同时存在时的合成顺序未与浏览器逐项核对。
- 嵌入 `@font-face` 的文字不渲染对应字体(回退到系统字体)。
- **`currentColor` 关键帧**与需要该静态值补端点的颜色动画:当前颜色时间线只保存字面 ARGB,无法逐帧按主题解析,因此整条颜色通道跳过并返回 `currentColorRuntimeUnsupported` 诊断。
  - 静态 `currentColor`(含大小写变体)按元素的计算 `color` 解析，theme 提供外层默认值。
  - 具名颜色、`hsl()` 关键帧复用原生颜色归一化钩子,无 DLL 时按已有颜色解析可用性降级。
- **正延迟配合 `backwards`/`both`**:SMIL 时间线仅有 remove/freeze,延迟期仍显示静态值,返回 `backwardsFillUnsupported` **近似**诊断;开始后的动画和 `both` 的结束定格正常。
- **多个 transform 动画的覆盖顺序**:同一元素的多个 transform 动画按列表顺序覆盖。
  - 仅 `unknownKeyframes`、`noValidValue`、`zeroDurationWithoutForwards`、`iterationCountZero` 允许回落到早先轨道。
  - `paused`、签名不一致、矩阵函数、全 none 及不支持的 origin/box 仍压掉早先轨道,只返回相应诊断(暂停帧尚未编译)。
  - 已知偏差(边角情形):`animation-iteration-count: 0` 且 `fill-mode` 为 `forwards`/`both` 时,浏览器定格在 0% 关键帧并压掉前面轨道,当前实现仍回落到前面的轨道。
- **`transform-origin`**:
  - 支持两个 px/无单位长度(`10px 20px`),通过 `translate(origin) … translate(-origin)` 包裹变换列表。
  - 百分比、关键字、其他形式、关键帧内的 origin/box 变化及显式 `transform-box` 暂不处理,对应 transform 通道跳过并返回 `transformOriginUnsupported`,不静默忽略。
  - `transform-box` 涉及坐标空间,百分比需元素 bbox,不在本批实现。

### 渲染与解析

- **filter**:
  - 支持单个 `feGaussianBlur`(输入为空或 `SourceGraphic`)。
  - 支持恰为 `feFlood`(flood-opacity=0 或颜色 alpha=0) + `feBlend`(mode=normal、in=SourceGraphic,显式 in2 须指向该 flood) + `feGaussianBlur`(in 为空或前一图元的 result) 的 Figma 本体模糊。
  - 其它多图元链、其他输入和投影链(`feOffset` + `feGaussianBlur` + `feMerge`)整体忽略,不再错误渲染为本体模糊。
  - CSS `blur(Npx)` 仅接受单独一个 blur。
- **重复 id 与渐变**:
  - 解析时重复 id 一律取文档中首个元素(包含 `<use>` 引用、渐变、clipPath、mask);渐变 `href`/`xlink:href` 均按 local name 继承。
  - 渐变色标保持文档顺序,offset 逐项按 `max(prev, offset)` 钳制,无效颜色声明按缺省色处理；无法解析的色标与对应动画节点同步跳过。
  - 径向渐变 `r<=0` 使用最后色标的纯色。
- **`stroke-dasharray`**:
  - 描边长度与偏移可用归一化视口对角线百分比，并按有效正值 `pathLength` 校准。非法列表沿用继承值。
  - SMIL 支持等长 `points` 和等长同单位 `stroke-dasharray` 逐项插值。不兼容的列表用离散切换。
  - 虚线预估划线与间隙合计段数超过 5000(约 2500 段实际划线)、全零或总和非正时退化实线。
  - 零长度 dash 配合 round cap 的圆点仍未实现。
- **`<use>` 展开预算**:全局 **100000 单位**(含包装节点),与原有深度/环检测共同生效。
  - 预估与展开均按 `_attributesOf` 的 local-name 后写覆盖规则读取 href/id。
  - 动画子元素、不支持的子元素及无法解析目标的 use 各计额外遍历单位,与实例化节点合计检查同一上限;额外单位单独累计,保留正常文档的 SvgNode 数量及既有节点统计。
  - 展开前饱和估算整个实例,剩余预算不足时整实例跳过,不会画出半个 symbol,后续较小实例仍可使用剩余额度。
  - `SvgDocument.useExpansionTruncated` 仅为内部标识,未从 `lib/xvg.dart` 导出为公共 API。
  - 指数引用、动画及悬空引用放大回归要求解析在 2 秒内完成。
- **裁剪与遮罩边界**：裁剪内容以几何形状构造，文字轮廓与遮罩内容的内嵌位图暂未支持。近似遮罩仍由下文的并发门槛和覆盖度条件控制。

### 高并发下的故意有损降级(`XvgAnimationQuality`)

阈值 24 个并发动画图标以内一律不生效。

1. **逐图标降采样,默认开启**:超过阈值后普通图标按 30Hz、带 `mask`/模糊的文档按 20Hz 推进时间线,像素不变、只是时间采样点变少。
2. **纯黑/白 mask 改用等价 `clipPath`,默认关闭、需手动开启**(另需显式 `approximateSimpleMasksAsClip: true`):
   - 对象:内容为纯不透明黑/白填充的 `<mask>`。
   - 代价:mask 边界的边缘抗锯齿略有差异;真机实测它把 raster 换成了 build、净 real_fps −2.4%。
   - 带描边/任何不透明度/非二值或渐变填充/文本/嵌套 clip-mask-模糊 的 mask 一律保持精确管线;同时带 mask 与 blur 的节点也保持精确管线,因为裁剪会把管线重排成 `Blur(Mask())`。
3. 两项均可用 `XvgAnimationQuality.exact` 全局或逐控件关闭。完整说明与实测归因见 `doc/performance-benchmarks.md`。

**已评估并否决**(代码已撤销,数据见 `doc/performance-benchmarks.md`):

- **mask 与纯色内容几何求交**(`Path.combine`,曾短暂加入为 `approximateSimpleMasksAsPathIntersect`):raster 确实比方案 2 更省,但 build 端开销更贵,仍打不过"只跳帧"的默认方案。详见「2026-08-27 三轮」。
- **多个不重叠带 mask 图标合并进一对共享离屏图层**(每帧约 46 次 `saveLayer` 砍到 2 次):
  - 数学等价性实测成立(不重叠时逐位一致)。
  - 但真机数据显示离屏通道开销是**面积主导**(图标尺寸通道约 221µs vs 窗口尺寸通道约 43ms),合并后图层面积≈整个视口,净开销反而差一个数量级。
  - 还会作废跳帧默认值、丢掉中间图层效果。详见「2026-08-27 四轮」。
- **`tightMaskLayerBounds`**(让 `<mask>` 的两个 `saveLayer` 按 mask 内容自身边界分配,而不是无界即整个 SVG 视口):
  - 像素等价(真实语料 488 次全帧比对逐位一致)、真实语料离屏面积平均少 21.5%,代价 +4.1~5.5µs/图标/帧(主机侧)。
  - 两台真机(vivo V2283A、华为 STG-AL00 消除臂序偏置后)验证 real_fps 均无实质提升,判定为不通用/收益不足。
  - 成本模型分析、合并方案否决推导等底层调研成果依然保留供参考。

## 合成阶段像素对齐(PixelSnap)

- `XvgPixelSnap.auto` 为所有 SVG widget 入口默认值：动画直接读取文档 masks/clipPaths 注册表，静态在 picture 缓存未命中的共用录制出口读取 paths.effects 的 clips/mask 并保存布尔值；不扫描 SVG 源文本、不新建正则。静态未引用的定义可被解析器消去，不视为风险。
- `always` 对所有文档启用；`never` 关闭。auto 无风险及 never 直接保留原 RepaintBoundary，不增加渲染对象或图层。ImageProvider 输出整像素图像，不提供此参数。
- 两条 painter 和 boundary 布局共享可见视口的计算，使用固有 viewport 尺寸、BoxFit、alignment 和组件边界。根 preserveAspectRatio 在 painter 内部应用。painter 的 mask/clip 统一继承根矩阵和外层合成修正。
- 仅在经审计的祖先层链上支持平移、轴对齐正缩放（含根 DPR）。物理原点、宽高取最近整数，半像素原点取下界、尺寸取上界；边缘视觉修正 <1 物理像素，布局、点击和语义仍按原位置。连续移动/缩放可能有像素栅格跳变；小于半物理像素、非有限几何回退。
- 精确类型白名单：OffsetLayer、OpacityLayer、ImageFilterLayer、TransformLayer、PixelSnapLayer、ContainerLayer、ClipRectLayer、ClipRRectLayer、ClipRSuperellipseLayer、ClipPathLayer、ColorFilterLayer、ShaderMaskLayer、BackdropFilterLayer，以及 AnnotatedRegionLayer 的 SystemUiOverlayStyle、MouseCursor、Object、String、int、double、bool 泛型实例。Dart 没有任意泛型类的精确反射；其他实例类型保守回退，不按类型名猜测。已知类的未知子类同样回退。
- 旋转、斜切、反射、透视、未知祖先及 Leader/Follower 祖先回退为普通 offset。后代链接可通过 applyTransform 读取本帧实际修正；图层注释查找使用同一矩阵的逆变换，嵌套对齐使用父层本帧矩阵。
- 每次合成重新计算，不会自行驱动帧或为纯滚动重录 picture；子容器仍可 retained，直接 PictureLayer 复用原 picture。祖先小数裁剪和滤镜扩散不在本修正范围。独立子树截图与屏幕捕获空间不同，应显式 never；完整根 Scene 截图包含修正。

## 驱动 Widget 与加载层(Dart)

### Dart 加载与 Widget 生命周期

- `Xvg`/`SvgImageProvider` 按 SMIL/CSS 动画或 `<text>` 分发，两个检测结论共用一次扫描和短源缓存（超过 4096 字符不缓存），`hasAnimations` 单独遇到文字仍返回 false；`clearMemo` 同时清空两个结论。两条路径均应用 `colorFilter`，Dart 路径未设置滤镜时不添加包装层。
- 网络源按 URL 与排序后的 headers 比较,文件源按路径比较;替换加载期间继续显示上次成功内容。
- 源缓存区分 asset/bundle、file、network 与请求头,并合并同键在途请求。网络连接和响应头等待各有 30 秒超时。
- `XvgTheme` 按全部字段值比较,避免相同主题触发图片缓存失效和多余重绘。
- ImageProvider 异常经 completer 上报;动画帧不重入,监听者离开或销毁后的在途结果被释放。4096 像素上限按比例整体缩放,并校正逻辑尺寸对应的 scale。
- 静态图片逐张解码,坏图跳过,录制失败也释放已解码图片。Picture 淘汰仅移除缓存引用,不 dispose 仍可能被使用的 Picture。
- 静态冷加载按帧计时,异常工作也计入预算;排队按源与颜色去重,执行前跳过已卸载的调用方。
- 动画文档缓存保留随机淘汰策略,运行时缩小上限会持续淘汰至满足限制;含图片的文档不共享。本 State 独占的解码图片在换源、卸载及过期解码完成时释放,解码失败仍展示文档并启动时钟。
- 帧率控制：`Xvg.*` / `AnimatedXvg.string` 的 `fps` 为 `double?`，null 跟随全局 `Xvg.fps.value`（全局 null 不限速）；正数限制采样/重绘帧率；0 冻结首帧；`double.infinity` 不限速且无视全局；负数和 NaN 触发调试断言。实例与全局变化实时生效，正数沿用刷新率跳帧除数。全部挂载控件冻结时才归零暂停，解除后保留播放意图，`autoplay: false` 不会被启动；共享控制器存在非冻结控件时，冻结控件仍跟随共享时间。外部 `animation` 驱动和静态源忽略，不读取系统减少动画设置。回归见 `test/animation/fps_test.dart`。
- 动画在 `TickerMode` 关闭时暂停采样,恢复后进度连续。被 Navigator 覆盖的路由、`TabBarView` 的非当前页等祖先关闭 `TickerMode` 的场景都会触发;单独的 `Offstage` 不会关闭 `TickerMode`,因此不会暂停。回归见 `test/animation/ticker_mode_test.dart`。
- `playbackRate` 运行中切换会累计已播放的虚拟时间并重设基线,时间线保持连续。替换文本布局缓存时释放旧 `TextPainter`。

## 像素级验证结果(12 项已实现功能的真实像素验证)

**验证方式**:主要复用仓库既有的 `test/` 套件(`flutter test`)+ `rust/` 侧 `cargo test`,核查其中标注 "pixel-level" 的用例确实是 `toByteData` 采样 + 对具体像素 alpha/RGB 通道做 `expect` 断言,不是只测 DOM 结构。

| # | 功能 | 静态路径证据 | 动画路径证据 | 结论 |
|---|---|---|---|---|
| 1 | `<image>` base64 位图 | `rust_image_smoke_test.dart` | `image_smoke_test.dart`(11 例,含真实 base64 解码为 `ui.Image`) | 通过 |
| 2 | 具名 CSS 颜色 | Rust 单测 | `transform_and_color_test.dart` | 通过 |
| 3 | `<g transform>` + skewX/skewY | Rust 单测 | `transform_and_color_test.dart` + painter skew 矩阵分支 | 通过 |
| 4 | `<use>`(含引用目标自身动画) | — | `use_element_test.dart`(13 例) | 通过 |
| 5 | syncbase `begin` | — | `syncbase_begin_test.dart`(事件类 `begin` 仍标注为已知差距) | 通过 |
| 6 | `<animateMotion>` | — | `animate_motion_test.dart`(13 例) | 通过 |
| 7 | 静态+动画渐变 | `rust_gradient_smoke_test.dart` | `gradient_test.dart` | 通过 |
| 8 | `<clipPath>` | alpha 断言(内>200/外<16) | 同 + 动画帧采样验证 | 通过 |
| 9 | `<mask>` | 白色/未覆盖区断言 | 同 + 全黑遮罩隐藏 + 动画帧采样 | 通过 |
| 10 | `<pattern>` | tile 重复位置断言 | 未列入原始任务范围(仅要求静态) | 通过 |
| 11 | `feGaussianBlur` | 核心/边缘/远处 alpha 梯度断言 | 见下方"发现并修复"记录 | 通过 |
| 12 | `<text>` | 静默跳过(体积取舍) | 逐字形像素断言(24 采样点精确纯红) | 通过 |

**发现并修复的真实 bug(动画路径 `feGaussianBlur`)**:
核查前 `lib/src/animation/svg_dom.dart`/`svg_document_parser.dart`/`animated_svg_painter.dart` 完全没有 `filter`/`feGaussianBlur` 相关代码——动画路径与静态路径是两条独立渲染管线,`filter` 属性此前在动画路径里被直接丢弃。

- 修复:`SvgNode` 新增 `blurSigma`,`_parseBlurSigma` 识别 `filter="blur(Npx)"` 与 `filter="url(#id)"` 指向单个 `feGaussianBlur`,`animated_svg_painter.dart` 用 `saveLayer`+`ImageFilter.blur` 包裹节点子树。
- 采样验证:无模糊时 255→0 硬跳变(1 像素内完成);`blur(8px)` 时横跨约 30 像素的渐变衰减,且原始几何边缘之外仍有渗出(bleed)。
- 详见 `doc/bugfix-history.md`。

**汇总(2026-08-26 基线)**:`flutter test` 119/119 通过,`flutter analyze` 0 issue,`cargo test`(`rust/`)24/24 通过。
109 → 119 是 2026-08-26 的 Dart 侧性能优化专项新增的 10 个用例:`XvgDocumentCache` 5 例、动画组件不逐帧重建 2 例、`AnimationDetector` 合并正则的标签边界 2 例、`<clipPath>` 内 `transform` 回归 1 例;详见 `doc/performance-benchmarks.md` 与 `doc/bugfix-history.md`。最新验证数据见 `doc/performance-benchmarks.md`「2026-11 review 整改验证数据」。

## 历史沿革(早期能力清单已被取代,不再展开)

- **第二轮扩展**(2026-08-25)记录过一份"当前支持"清单(基础形状 + `<animate>`/`<animateTransform>` 的 `values`/`repeatCount`/`calcMode`/`keyTimes`/`keySplines` 等),已被"第三轮扩展"完全覆盖并取代,不再单独罗列。
- **第三轮扩展**(2026-08-25)一次性补齐了具名颜色、静态 `<g transform>`、`skewX`/`skewY`、`<use>`、syncbase `begin`、`<animateMotion>`、静态渐变共 7 项,并把 `parse_color`/`parse_transform` 值解析下沉到 Rust(`rust/src/api/svg.rs` 新增两个 `#[frb(sync)]` 函数,依赖 `svgtypes` crate,MIT/Apache-2.0,与 usvg 共用同一份 `0.15.3`)。这份清单已被本文件"动画路径"一节的最终状态完全吸收。
- **`<image>` 支持**:最初是已确认的功能缺口(静态/动画路径均不支持,usvg 能解析但显示列表模型没留位图字段),随后按设计补齐——静态路径 `SvgScene` 新增 `images: Vec<SvgImage>` 字段(与 `paths` 并列),动画路径新增 `SvgNodeKind.image`/`resolvedImage`,详见本文件"静态路径"/"动画路径"两节的最终状态描述。
- **静态路径 clipPath/mask/pattern/feGaussianBlur/text 补齐**(2026-08-25):`<marker>`/`<switch>` 实验证实 usvg 解析期已零成本处理,其余 5 项(clipPath/mask/pattern/filter MVP/`<text>`)逐项实现,`<text>` 随后又在体积优化中被撤回(见上方"静态路径"一节)。关键实现决定:
  - **坐标空间**:clipPath/mask/pattern 的内容在 usvg 里是"子根"(subroot),其 `abs_transform()` 相对各自的根,不含引用元素的祖先变换。统一做法是 `base.pre_concat(node.abs_transform())`,`base` 取引用元素分组的 `abs_transform()`。
  - **`patternUnits` 不用自己处理**:usvg 在树公开前已归一到 userSpaceOnUse。
  - **`Inherited` 累加器必须标 `#[frb(ignore)]`**:FRB 2.12 会扫到 api 模块里的私有 struct 并给它生成 codec(然后因字段私有编译失败),已修。
  - **亮度系数**:`0.2125/0.7154/0.0721`(SVG 1.1 `feColorMatrix type="luminanceToAlpha"` 常量)。矩阵排布与 `dstIn`+`ColorFilter.matrix` 的手法改编自 F(`full_svg_flutter`,MIT)的 `animated_svg_painter_mask_luminance.dart::_createLuminanceMaskPaint`,已按硬规则署名来源(F 用 sRGB 系数 0.2126/0.7152/0.0722,差异小于 1 个 8 位色阶)。
- **动画引擎四项功能扩展**(2026-08-25,`lib/src/animation/` 范围内):`<clipPath>`/`<mask>`(像素级验证 8 例)、`<text>`(8 例)、`<animateMotion>` keyPoints/keyTimes/calcMode(4 例)、动画渐变(6 例)。每项独立验证零回归后进入下一项,均在 `example/lib/main.dart` 新增可视化 demo。最终 `flutter test` 101/101、`cargo test` 24/24、`flutter analyze` 0 issue。触及文件:`lib/src/animation/{svg_dom,svg_document_parser,smil_animation,animated_svg_painter,animated_svg_widget,svg_gradient}.dart` 及对应测试。
