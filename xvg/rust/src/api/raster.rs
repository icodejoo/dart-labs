//! Static SVG raster bridge. / 静态 SVG 预渲染桥接。

use super::svg::{prepare_svg, try_scene_from_tree, SvgScene, INPUT_TOO_LARGE, MAX_INPUT_BYTES};
#[cfg(not(target_family = "wasm"))]
use crate::raster::RasterTree;
#[cfg(target_family = "wasm")]
type RasterTree = usvg::Tree;

/// Owns a writable input buffer until encoding and parsing complete. / 在编码与解析期间持有可写输入缓冲。
#[flutter_rust_bridge::frb(opaque)]
pub struct SvgRasterInput {
    /// Exclusively owned staging allocation. / 独占的暂存缓冲。
    bytes: Vec<u8>,
}

/// Address and capacity of one native UTF-8 staging buffer. / 一份原生 UTF-8 暂存缓冲的地址和容量。
pub struct SvgRasterInputMemory {
    /// Mutable address valid while the input handle is retained. / 输入句柄保留期间有效的可写地址。
    pub address: u64,
    /// Maximum number of writable bytes. / 可写字节上限。
    pub capacity: u32,
}

/// Reserves native storage for a large Dart string's UTF-8 encoding on a worker. / 在工作线程为大 Dart 字符串的 UTF-8 编码预留原生缓冲。
pub fn allocate_svg_raster_input(utf16_length: u32) -> Result<SvgRasterInput, String> {
    /// Worst-case UTF-8 expansion of one UTF-16 code unit. / 一个 UTF-16 码元最多展开的 UTF-8 字节数。
    const MAX_BYTES_PER_UNIT: usize = 3;
    let length = utf16_length as usize;
    if length > MAX_INPUT_BYTES {
        return Err(INPUT_TOO_LARGE.into());
    }
    let capacity = (length * MAX_BYTES_PER_UNIT).min(MAX_INPUT_BYTES);
    let mut bytes = Vec::new();
    bytes
        .try_reserve_exact(capacity)
        .map_err(|error| format!("Cannot allocate SVG input: {error}"))?;
    bytes.resize(capacity, 0);
    Ok(SvgRasterInput { bytes })
}

impl SvgRasterInput {
    /// Borrows the writable memory until prepare or disposal. / 借用可写内存，直到准备完成或句柄释放。
    #[flutter_rust_bridge::frb(sync)]
    pub fn memory(&mut self) -> SvgRasterInputMemory {
        SvgRasterInputMemory {
            address: self.bytes.as_mut_ptr() as u64,
            capacity: self.bytes.len() as u32,
        }
    }

    /// Consumes the staged UTF-8 content after the Dart writer has finished. / Dart 写完后取走暂存的 UTF-8 内容。
    pub fn prepare(
        &mut self,
        length: u32,
        current_color: Option<u32>,
        min_paths: u32,
        min_points: u32,
    ) -> Result<PreparedSvg, String> {
        let mut bytes = std::mem::take(&mut self.bytes);
        if length as usize > bytes.len() {
            return Err(INPUT_TOO_LARGE.into());
        }
        bytes.truncate(length as usize);
        let data = String::from_utf8(bytes).map_err(|_| "Invalid SVG UTF-8 input")?;
        prepare_svg(data, current_color, min_paths, min_points)
    }
}

/// The intrinsic viewport and the selected renderer input. / 固有视口及选中的渲染输入。
pub struct PreparedSvg {
    /// Intrinsic viewport width. / 固有视口宽度。
    pub width: f32,
    /// Intrinsic viewport height. / 固有视口高度。
    pub height: f32,
    /// Whether clip or mask geometry benefits from automatic pixel snapping. / 裁剪或遮罩是否需要自动像素对齐。
    pub pixel_snap_risk: bool,
    /// Display list for the GPU path. / 供 GPU 路径使用的显示列表。
    pub scene: Option<SvgScene>,
    /// Parsed tree for native rasterization and fallback. / 供原生预渲染与回退使用的解析树。
    pub source: Option<SvgRasterSource>,
}

/// Owns the parsed SVG for multiple resolutions. / 持有可重复用于不同分辨率的解析树。
#[flutter_rust_bridge::frb(opaque)]
pub struct SvgRasterSource {
    /// The shared parsed tree. / 共享的解析树。
    pub(crate) tree: std::sync::Arc<RasterTree>,
    /// The intrinsic viewport used to clip the image. / 用于裁剪图像的固有视口。
    pub(crate) viewport: usvg::Size,
    /// Whether filters have only CSS function origins. / 滤镜是否只来自 CSS 函数。
    only_css_filters: bool,
    /// Parsed scratch estimate before applying the output scale. / 应用输出缩放前的解析树临时内存估算。
    #[cfg(not(target_family = "wasm"))]
    pub(crate) scratch: crate::raster::scratch::Estimate,
}

impl SvgRasterSource {
    /// Retains a parsed tree and its viewport. / 保留解析树和固有视口。
    #[flutter_rust_bridge::frb(ignore)]
    pub(crate) fn new(tree: usvg::Tree, viewport: usvg::Size, only_css_filters: bool) -> Self {
        Self {
            #[cfg(not(target_family = "wasm"))]
            scratch: crate::raster::scratch::Estimate::from_tree(&tree),
            #[cfg(not(target_family = "wasm"))]
            tree: RasterTree::new(tree).into(),
            #[cfg(target_family = "wasm")]
            tree: tree.into(),
            viewport,
            only_css_filters,
        }
    }

    /// Converts the same tree to the vector fallback. / 将同一棵树转换为向量回退场景。
    pub fn vector(&self) -> Result<SvgScene, String> {
        #[cfg(not(target_family = "wasm"))]
        {
            let tree = self.tree.clone();
            let viewport = self.viewport;
            let only_css_filters = self.only_css_filters;
            return std::thread::Builder::new()
                .stack_size(crate::api::svg::STYLESHEET_STACK_BYTES)
                .spawn(move || try_scene_from_tree(&tree, viewport, only_css_filters))
                .map_err(|e| format!("Cannot start SVG fallback worker: {e}"))?
                .join()
                .map_err(|_| "SVG fallback worker panicked".to_owned())?;
        }
        #[cfg(target_family = "wasm")]
        try_scene_from_tree(&self.tree, self.viewport, self.only_css_filters)
    }

    /// Queues the requested physical pixel dimensions for rendering. / 将指定物理像素尺寸提交预渲染队列。
    #[flutter_rust_bridge::frb(sync)]
    pub fn start(
        &self,
        mapping: SvgRasterMapping,
        surface_batch: u32,
        band_rows: u32,
        pin_raster_thread: bool,
    ) -> Result<SvgRasterJob, String> {
        #[cfg(not(target_family = "wasm"))]
        {
            crate::raster::submit(self, mapping, surface_batch, band_rows, pin_raster_thread)
                .map(|job| SvgRasterJob { job })
        }
        #[cfg(target_family = "wasm")]
        {
            let _ = (mapping, surface_batch, band_rows, pin_raster_thread);
            Err("Native SVG rasterization is unavailable".into())
        }
    }
}

/// Explicit mapping from SVG units to pixels in the visible output window. / 从 SVG 单位到可见输出窗口物理像素的显式映射。
#[derive(Clone, Copy, PartialEq)]
pub struct SvgRasterMapping {
    /// Output width and height. / 输出宽高。
    pub width: u32,
    pub height: u32,
    /// Independent physical scales. / 独立的两轴物理缩放。
    pub scale_x: f64,
    pub scale_y: f64,
    /// Origin of the full viewport relative to the visible output. / 完整视口相对于可见输出的原点。
    pub translate_x: f64,
    pub translate_y: f64,
}

impl SvgRasterMapping {
    /// Validates the mapping at tiny-skia precision. / 以 tiny-skia 精度校验映射。
    #[cfg(not(target_family = "wasm"))]
    pub(crate) fn validate(self) -> Result<(), String> {
        let scale = [self.scale_x as f32, self.scale_y as f32];
        let translate = [self.translate_x as f32, self.translate_y as f32];
        if scale.iter().all(|x| x.is_finite() && *x > 0.0)
            && translate.iter().all(|x| x.is_finite())
        {
            Ok(())
        } else {
            Err("Invalid SVG raster mapping".into())
        }
    }
}

/// Releases idle native output and cached bitmaps on memory pressure. / 内存紧张时释放空闲原生输出和缓存位图。
#[flutter_rust_bridge::frb(sync)]
pub fn trim_svg_raster_memory() {
    #[cfg(not(target_family = "wasm"))]
    crate::raster::trim();
}

/// One cancellable render and its presentation lease. / 一个可取消的渲染请求及其呈现租约。
#[flutter_rust_bridge::frb(opaque)]
pub struct SvgRasterJob {
    /// Native job control. / 原生作业控制。
    #[cfg(not(target_family = "wasm"))]
    job: crate::raster::Job,
}

impl SvgRasterJob {
    /// Returns completion without waiting, or None while pending. / 无等待读取完成状态，未结束时返回 None。
    #[flutter_rust_bridge::frb(sync)]
    pub fn poll(&self) -> Option<SvgRasterDelivery> {
        #[cfg(not(target_family = "wasm"))]
        return self.job.poll();
        #[cfg(target_family = "wasm")]
        None
    }

    /// Takes details for a failed completion. / 领取失败作业的错误详情。
    #[flutter_rust_bridge::frb(sync)]
    pub fn take_error(&self) -> Option<String> {
        #[cfg(not(target_family = "wasm"))]
        return self.job.take_error();
        #[cfg(target_family = "wasm")]
        None
    }

    /// Takes the ready pixel lease synchronously within its native lifetime. / 在原生租约有效期内同步领取已就绪的像素。
    #[flutter_rust_bridge::frb(sync)]
    pub fn claim(&self) -> Option<SvgRasterPixels> {
        #[cfg(not(target_family = "wasm"))]
        return self.job.claim();
        #[cfg(target_family = "wasm")]
        None
    }

    /// Cancels queued work and discards any pending result. / 取消排队作业并丢弃待领取结果。
    #[flutter_rust_bridge::frb(sync)]
    pub fn cancel(&self) {
        #[cfg(not(target_family = "wasm"))]
        self.job.cancel();
    }

    /// Releases the Android raster scheduling lease after presentation. / 呈现后归还 Android 光栅线程调度租约。
    #[flutter_rust_bridge::frb(sync)]
    pub fn presented(&self) {
        #[cfg(target_os = "android")]
        self.job.presented();
    }
}

/// Render result for Flutter uploads or Android surfaces. / 供 Flutter 上传或 Android Surface 使用的结果。
pub struct SvgRasterDelivery {
    /// A pixel lease can be synchronously claimed. / 可以同步领取像素租约。
    pub ready: bool,
    /// Whether all Android surfaces received their pixels. / Android Surface 是否都已收到像素。
    pub posted: bool,
    /// Whether the worker replayed existing pixels. / 工作线程是否重放已有像素。
    pub cache_hit: bool,
    /// Whether the worker failed and has an error to report. / 工作线程是否失败并记录了错误。
    pub failed: bool,
}

/// Keeps Rust-owned, premultiplied RGBA bytes alive. / 持有 Rust 分配的预乘 RGBA 字节。
#[flutter_rust_bridge::frb(opaque)]
pub struct SvgRasterPixels {
    /// Lease on the native allocation and in-flight budget. / 原生缓冲及在途预算租约。
    #[cfg(not(target_family = "wasm"))]
    pub(crate) buffer: crate::raster::Pixels,
}

impl SvgRasterPixels {
    /// Returns the byte address, valid until this lease is disposed. / 返回字节地址，有效期至租约释放。
    #[flutter_rust_bridge::frb(sync)]
    pub fn address(&self) -> u64 {
        #[cfg(not(target_family = "wasm"))]
        return self.buffer.bytes().as_ptr() as u64;
        #[cfg(target_family = "wasm")]
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Parses the staged bytes exactly once and relinquishes their allocation. / 只解析一次暂存字节，并移交其缓冲。
    #[test]
    fn staged_input_consumes_encoded_svg() {
        const SOURCE: &str = "<svg xmlns='http://www.w3.org/2000/svg' width='2' height='2'><title>图稿</title><rect width='2' height='2' fill='currentColor'/></svg>";
        const COLOR: u32 = 0xffff0000;
        let mut input = allocate_svg_raster_input(SOURCE.encode_utf16().count() as u32).unwrap();
        assert!(input.memory().capacity as usize >= SOURCE.len());
        input.bytes[..SOURCE.len()].copy_from_slice(SOURCE.as_bytes());
        let prepared = input
            .prepare(SOURCE.len() as u32, Some(COLOR), 100, 15_000)
            .unwrap();
        assert_eq!(prepared.scene.unwrap().paths[0].fill_argb, COLOR);
        assert_eq!(input.memory().capacity, 0);
        assert!(input
            .prepare(SOURCE.len() as u32, None, 100, 15_000)
            .is_err());
    }
}
