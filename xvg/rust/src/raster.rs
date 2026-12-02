//! Native static raster scheduling and ownership. / 原生静态预渲染调度与所有权。

use crate::api::raster::{SvgRasterDelivery, SvgRasterMapping, SvgRasterPixels, SvgRasterSource};
use flutter_rust_bridge::for_generated::futures::channel::oneshot;
use resvg::tiny_skia::{PixmapMut, Transform, BYTES_PER_PIXEL};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};

#[cfg(target_os = "android")]
mod android;
mod buffer;
pub(crate) mod deferred;
pub(crate) mod scratch;
#[cfg(any(target_os = "android", test))]
mod window_buffer;

use buffer::Buffer;

/// Output budget shared by work and outstanding pixel leases. / 作业与像素租约共享的输出预算。
const OUTPUT_BUDGET: usize = 24 << 20;
/// Upper bound for cached bitmap allocations. / 位图缓存的分配上限。
const BITMAP_CACHE_BUDGET: usize = 32 << 20;
/// Maximum side supported by the renderer and Android textures. / 渲染器及 Android 纹理支持的最大边长。
const MAX_SIDE: u32 = 8192;
/// Time allowed to claim a native result. / 领取原生结果的时间上限。
const CLAIM_TIMEOUT: Duration = Duration::from_secs(5);
/// Time to retain an unused, recyclable allocation. / 空闲可复用分配的保留时间。
const SPARE_TIMEOUT: Duration = Duration::from_secs(5);

/// Finds one raster thread and declines ambiguous engines. / 仅选择唯一光栅线程，多引擎时放弃绑核。
#[cfg(any(target_os = "android", test))]
fn unique_raster_thread<T: AsRef<str>>(threads: impl Iterator<Item = (i32, T)>) -> Option<i32> {
    let mut raster = threads.filter(|(_, name)| name.as_ref().trim().ends_with(".raster"));
    let tid = raster.next()?.0;
    raster.next().is_none().then_some(tid)
}

/// Drops an idle spare or takes it when its capacity covers the new request. / 释放到期缓冲，或在容量满足时复用。
fn take_spare(
    spare: &mut Option<(Instant, Buffer)>,
    requested: usize,
    now: Instant,
) -> Option<Buffer> {
    let (deadline, buffer) = spare.as_ref()?;
    if *deadline <= now {
        *spare = None;
    } else if buffer.capacity() >= requested {
        return spare.take().map(|(_, buffer)| buffer);
    }
    None
}
/// Status notification without a pixel owner. / 不持有像素的完成通知。
type Delivery = Result<SvgRasterDelivery, String>;

/// A lease awaiting synchronous claim. / 等待同步领取的租约。
type PendingPixels = (Instant, Pixels);

/// Cancellation and presentation state shared with the worker. / 与工作线程共享的取消和呈现状态。
#[derive(Default)]
struct Control {
    /// Set when the consumer is no longer interested. / 消费者不再需要结果时置位。
    cancelled: AtomicBool,
    /// Worker-owned output until Dart takes it. / Dart 领取前由原生作业持有的输出。
    pixels: Mutex<Option<PendingPixels>>,
    /// Pin held until presentation or cancellation. / 持有至呈现或取消的绑核租约。
    #[cfg(target_os = "android")]
    affinity: Mutex<Option<android::AffinityLease>>,
}

/// Cancellable handle and its one-shot notification. / 可取消的句柄及其一次性通知。
pub(crate) struct Job {
    /// Shared worker. / 共享工作线程。
    worker: Arc<Worker>,
    /// Associated request state. / 对应的请求状态。
    control: Arc<Control>,
    /// Completion receiver. / 完成接收端。
    ready: Mutex<Option<oneshot::Receiver<Delivery>>>,
}

impl Job {
    /// Receives just the ready status. / 只接收就绪状态。
    pub(crate) async fn wait(&self) -> Delivery {
        let channel = self.ready.lock().unwrap().take();
        match channel {
            Some(channel) => channel.await.unwrap_or_else(|_| Ok(discarded())),
            None if self.control.cancelled.load(Ordering::Acquire) => Ok(discarded()),
            None => Err("SVG raster status already received".into()),
        }
    }

    /// Claims pixels while the job still owns a live lease. / 在作业仍持有有效租约时领取像素。
    pub(crate) fn claim(&self) -> Option<SvgRasterPixels> {
        let (deadline, pixels) = self.control.pixels.lock().unwrap().take()?;
        (Instant::now() < deadline && !self.control.cancelled.load(Ordering::Acquire))
            .then_some(SvgRasterPixels { buffer: pixels })
    }

    /// Discards queued work and any unclaimed output. / 丢弃排队作业和未领取的输出。
    pub(crate) fn cancel(&self) {
        self.control.cancelled.store(true, Ordering::Release);
        let removed = {
            let mut state = self.worker.state.lock().unwrap();
            let index = state
                .pending
                .iter()
                .position(|r| Arc::ptr_eq(&r.control, &self.control));
            index.and_then(|index| state.pending.remove(index))
        };
        drop(removed);
        let pixels = self.control.pixels.lock().unwrap().take();
        drop(pixels);
        self.ready.lock().unwrap().take();
        self.worker.changed.notify_one();
        #[cfg(target_os = "android")]
        self.presented();
    }

    /// Releases this job's Android scheduling lease. / 归还此作业的 Android 调度租约。
    #[cfg(target_os = "android")]
    pub(crate) fn presented(&self) {
        self.control.affinity.lock().unwrap().take();
    }
}

impl Drop for Job {
    /// Releases native work even when the Dart owner is finalized. / Dart 句柄终结时同样释放原生作业。
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Validated output dimensions. / 已校验的输出尺寸。
#[derive(Clone, Copy)]
struct Geometry {
    /// Width and height in physical pixels. / 物理像素宽高。
    width: u32,
    height: u32,
    /// Bytes charged to the in-flight budget. / 计入在途预算的字节数。
    bytes: usize,
}

impl Geometry {
    /// Checks size and count without integer overflow. / 检查尺寸与字节数并避免整数溢出。
    fn new(width: u32, height: u32) -> Result<Self, String> {
        let bytes = u64::from(width) * u64::from(height.min(MAX_SIDE)) * BYTES_PER_PIXEL as u64;
        if width == 0
            || height == 0
            || width > MAX_SIDE
            || height > MAX_SIDE
            || bytes > OUTPUT_BUDGET as u64
        {
            return Err("SVG raster size exceeds the native output budget".into());
        }
        Ok(Self {
            width,
            height,
            bytes: bytes as usize,
        })
    }
}

/// Computes a validated band length before Android accesses pixel memory. / Android 访问像素前计算已校验的条带字节数。
#[cfg(any(target_os = "android", test))]
fn band_bytes(width: u32, height: u32, rows: u32) -> Result<usize, String> {
    if rows == 0 || rows > height {
        return Err("Invalid SVG texture rows".into());
    }
    (width as usize)
        .checked_mul(rows as usize)
        .and_then(|v| v.checked_mul(BYTES_PER_PIXEL))
        .filter(|&bytes| bytes > 0 && bytes <= OUTPUT_BUDGET)
        .ok_or_else(|| "Invalid SVG texture bytes".into())
}

/// A queued raster or cache replay request. / 等待光栅化或缓存重放的请求。
struct Request {
    /// Shared parsed document and its intrinsic viewport. / 共享解析树及其固有视口。
    tree: Arc<usvg::Tree>,
    viewport: usvg::Size,
    /// Pixel mapping and validated byte count. / 像素映射及已校验的字节数。
    mapping: SvgRasterMapping,
    geometry: Geometry,
    /// Lifetime of the consumer and notification. / 消费者生命周期及完成通知。
    control: Arc<Control>,
    result: oneshot::Sender<Delivery>,
    /// Optional native surface and its band height. / 可选原生 Surface 及条带高度。
    #[cfg(target_os = "android")]
    target: Option<(Arc<android::SurfaceBatch>, u32, bool)>,
}

/// The worker's shared accounting and work queue. / 工作线程的共享计量及请求队列。
#[derive(Default)]
struct Queue {
    /// FIFO rendering requests. / 先进先出的渲染请求。
    pending: VecDeque<Request>,
    /// Bytes reserved by admitted work. / 已准入作业预留的字节数。
    used: usize,
    /// Allocations returned by the last consumer. / 由最后一个消费者归还的分配。
    returned: Vec<Buffer>,
    /// Releases retained storage on the worker. / 请求工作线程释放保留存储。
    trim: bool,
}

impl Queue {
    /// Admits the first job whose turn and budget have arrived. / 队首获得预算后放行。
    fn take_ready(&mut self) -> Option<Request> {
        if self.pending.front()?.geometry.bytes > OUTPUT_BUDGET - self.used {
            return None;
        }
        let request = self.pending.pop_front()?;
        self.used += request.geometry.bytes;
        Some(request)
    }
}

/// One process-wide worker. / 进程唯一的工作线程。
#[derive(Default)]
struct Worker {
    /// Queue and in-flight accounting. / 队列及在途计量。
    state: Mutex<Queue>,
    /// Wakes the worker for new work or released leases. / 有新作业或租约归还时唤醒工作线程。
    changed: Condvar,
}

/// Immutable output shared by a replay cache and its consumers. / 重放缓存与消费者共用的不可变输出。
pub(crate) struct Pixels {
    /// Shared output storage, initialized for exactly reserved bytes. / 已初始化所需字节数的共享输出。
    buffer: Option<Arc<Buffer>>,
    /// Accounting owner and lease size. / 计量所有者及租约大小。
    worker: Arc<Worker>,
    reserved: usize,
}

impl Pixels {
    /// Reads the reserved image bytes. / 读取租约中的图像字节。
    pub(crate) fn bytes(&self) -> &[u8] {
        self.buffer.as_ref().unwrap().bytes(self.reserved)
    }
}

impl Drop for Pixels {
    /// Returns the reservation and exclusively owned storage. / 归还预算及独占分配。
    fn drop(&mut self) {
        let mut state = self.worker.state.lock().unwrap();
        state.used -= self.reserved;
        if let Some(buffer) = self
            .buffer
            .take()
            .and_then(|buffer| Arc::try_unwrap(buffer).ok())
        {
            state.returned.push(buffer);
        }
        self.worker.changed.notify_one();
    }
}

/// Holds recent output without retaining the parsed tree itself. / 保存近期输出且不延长解析树的生命周期。
struct CachedBitmap {
    /// Weak identity prevents reuse of the tree's address. / 弱引用标识防止树地址被复用。
    tree: Weak<usvg::Tree>,
    /// Exact window and physical mapping of this output. / 输出对应的准确窗口及物理映射。
    mapping: SvgRasterMapping,
    /// Immutable pixels until overwritten or evicted. / 不可变像素，直到替换或淘汰。
    buffer: Arc<Buffer>,
}

/// The ready worker or its startup failure. / 已启动的工作线程或启动错误。
static WORKER: OnceLock<Result<Arc<Worker>, String>> = OnceLock::new();

/// Requests immediate reclamation of idle buffers and the bitmap cache. / 请求立即回收空闲缓冲及位图缓存。
pub(crate) fn trim() {
    if let Some(Ok(worker)) = WORKER.get() {
        worker.state.lock().unwrap().trim = true;
        worker.changed.notify_one();
    }
}

/// Enqueues a validated image using the caller's precise pixel mapping. / 按调用方给出的准确像素映射提交有效图像。
pub(crate) fn submit(
    source: &SvgRasterSource,
    mapping: SvgRasterMapping,
    surface_batch: u32,
    band_rows: u32,
    pin_raster_thread: bool,
) -> Result<Job, String> {
    let geometry = Geometry::new(mapping.width, mapping.height)?;
    mapping.validate()?;
    source.scratch.validate(mapping)?;
    #[cfg(target_os = "android")]
    let target = if surface_batch == 0 {
        None
    } else {
        Some((
            android::batch(surface_batch, geometry, band_rows)?,
            band_rows,
            pin_raster_thread,
        ))
    };
    #[cfg(not(target_os = "android"))]
    let _ = (surface_batch, band_rows, pin_raster_thread);
    let worker = WORKER
        .get_or_init(|| {
            let worker = Arc::new(Worker::default());
            let run = worker.clone();
            std::thread::Builder::new()
                .name("xvg-raster".into())
                .stack_size(crate::api::svg::STYLESHEET_STACK_BYTES)
                .spawn(move || run.run())
                .map_err(|e| format!("Cannot start SVG raster worker: {e}"))?;
            Ok(worker)
        })
        .as_ref()
        .map_err(Clone::clone)?;
    let control = Arc::new(Control::default());
    let (result, ready) = oneshot::channel();
    worker.state.lock().unwrap().pending.push_back(Request {
        tree: source.tree.clone(),
        viewport: source.viewport,
        mapping,
        geometry,
        control: control.clone(),
        result,
        #[cfg(target_os = "android")]
        target,
    });
    worker.changed.notify_one();
    Ok(Job {
        worker: worker.clone(),
        control,
        ready: Mutex::new(Some(ready)),
    })
}

impl Worker {
    /// Schedules queued work, unclaimed-result expiration and idle eviction. / 调度排队作业、未领取结果到期及空闲淘汰。
    fn run(self: Arc<Self>) {
        lower_priority();
        let mut spare: Option<(Instant, Buffer)> = None;
        let mut cache = VecDeque::<CachedBitmap>::new();
        let mut expirations = VecDeque::<(Instant, Weak<Control>)>::new();
        loop {
            let now = Instant::now();
            while expirations
                .front()
                .is_some_and(|(deadline, _)| *deadline <= now)
            {
                let (_, control) = expirations.pop_front().unwrap();
                if let Some(control) = control.upgrade() {
                    let pixels = control.pixels.lock().unwrap().take();
                    drop(pixels);
                }
            }
            let _ = take_spare(&mut spare, usize::MAX, now);
            cache.retain(|entry| entry.tree.strong_count() != 0);
            let deadline = [
                spare.as_ref().map(|(d, _)| *d),
                expirations.front().map(|(d, _)| *d),
            ]
            .into_iter()
            .flatten()
            .min();
            let (request, returned, trim) = {
                let mut state = self.state.lock().unwrap();
                let request = state.take_ready();
                if request.is_none() && state.returned.is_empty() && !state.trim {
                    if let Some(deadline) = deadline {
                        drop(
                            self.changed
                                .wait_timeout(state, deadline.saturating_duration_since(now))
                                .unwrap(),
                        );
                    } else {
                        drop(self.changed.wait(state).unwrap());
                    }
                    continue;
                }
                (
                    request,
                    std::mem::take(&mut state.returned),
                    std::mem::take(&mut state.trim),
                )
            };
            if trim {
                spare = None;
                cache.clear();
                drop(returned);
            } else {
                for mut buffer in returned {
                    if spare
                        .as_ref()
                        .is_none_or(|(_, old)| old.capacity() < buffer.capacity())
                    {
                        buffer.discard();
                        spare = Some((Instant::now() + SPARE_TIMEOUT, buffer));
                    }
                }
            }
            let Some(request) = request else { continue };
            let mut pixels = Pixels {
                buffer: None,
                worker: self.clone(),
                reserved: request.geometry.bytes,
            };
            let outcome = self.render(&request, &mut cache, &mut spare, &mut pixels);
            let result = match outcome {
                Ok((posted, cache_hit)) if !request.control.cancelled.load(Ordering::Acquire) => {
                    if let Some(posted) = posted {
                        Ok(SvgRasterDelivery {
                            ready: false,
                            posted,
                            cache_hit,
                        })
                    } else {
                        let mut result = request.control.pixels.lock().unwrap();
                        if request.control.cancelled.load(Ordering::Acquire) {
                            Ok(discarded())
                        } else {
                            let deadline = Instant::now() + CLAIM_TIMEOUT;
                            *result = Some((deadline, pixels));
                            expirations.push_back((deadline, Arc::downgrade(&request.control)));
                            Ok(SvgRasterDelivery {
                                ready: true,
                                posted: false,
                                cache_hit,
                            })
                        }
                    }
                }
                _ if request.control.cancelled.load(Ordering::Acquire) => Ok(discarded()),
                Err(error) => Err(error),
                _ => Ok(discarded()),
            };
            if request.result.send(result).is_err() {
                let pixels = request.control.pixels.lock().unwrap().take();
                drop(pixels);
            }
        }
    }

    /// Replays a cache hit or renders into fresh or recycled storage. / 重放缓存命中或渲染到新建或复用的缓冲。
    fn render(
        &self,
        request: &Request,
        cache: &mut VecDeque<CachedBitmap>,
        spare: &mut Option<(Instant, Buffer)>,
        pixels: &mut Pixels,
    ) -> Result<(Option<bool>, bool), String> {
        if request.control.cancelled.load(Ordering::Acquire) {
            return Ok((Some(false), false));
        }
        #[cfg(target_os = "android")]
        if let Some((_, _, true)) = &request.target {
            let affinity = android::AffinityLease::acquire();
            let mut lease = request.control.affinity.lock().unwrap();
            if !request.control.cancelled.load(Ordering::Acquire) {
                *lease = affinity;
            }
        }

        let identity = Arc::downgrade(&request.tree);
        let hit = cache
            .iter()
            .position(|item| item.tree.ptr_eq(&identity) && item.mapping == request.mapping);
        let buffer = if let Some(index) = hit {
            let item = cache.remove(index).unwrap();
            let buffer = item.buffer.clone();
            cache.push_back(item);
            buffer
        } else {
            let mut buffer = match take_spare(spare, pixels.reserved, Instant::now()) {
                Some(buffer) => buffer,
                None => Buffer::new(pixels.reserved)?,
            };
            let data = buffer.bytes_mut(pixels.reserved);
            data.fill(0);
            rasterize(&request.tree, request.viewport, request.mapping, data)?;
            let buffer = Arc::new(buffer);
            if !request.control.cancelled.load(Ordering::Acquire) {
                let mut total = cache
                    .iter()
                    .map(|item| item.buffer.capacity())
                    .sum::<usize>()
                    + buffer.capacity();
                while total > BITMAP_CACHE_BUDGET {
                    let item = cache.pop_front().unwrap();
                    total -= item.buffer.capacity();
                    if let Ok(mut reusable) = Arc::try_unwrap(item.buffer) {
                        reusable.discard();
                        *spare = Some((Instant::now() + SPARE_TIMEOUT, reusable));
                    }
                }
                cache.push_back(CachedBitmap {
                    tree: identity,
                    mapping: request.mapping,
                    buffer: buffer.clone(),
                });
            }
            buffer
        };
        pixels.buffer = Some(buffer);
        #[cfg(target_os = "android")]
        if let Some((surfaces, rows, _)) = &request.target {
            return surfaces
                .post(
                    request.geometry,
                    *rows,
                    pixels.bytes(),
                    &request.control.cancelled,
                )
                .map(|posted| (Some(posted), hit.is_some()));
        }
        Ok((None, hit.is_some()))
    }
}

/// Rasterizes the mapped window and clears pixels outside the intrinsic SVG viewport. / 光栅化指定窗口并清除固有视口之外的像素。
fn rasterize(
    tree: &usvg::Tree,
    viewport: usvg::Size,
    mapping: SvgRasterMapping,
    data: &mut [u8],
) -> Result<(), String> {
    let mut pixmap = PixmapMut::from_bytes(data, mapping.width, mapping.height)
        .ok_or("Invalid SVG raster output geometry")?;
    let transform = Transform::from_row(
        mapping.scale_x as f32,
        0.0,
        0.0,
        mapping.scale_y as f32,
        mapping.translate_x as f32,
        mapping.translate_y as f32,
    );
    deferred::during(|| resvg::render(tree, transform, &mut pixmap));
    let (left, right) = pixel_limits(
        mapping.translate_x,
        mapping.scale_x * f64::from(viewport.width()),
        mapping.width,
    );
    let (top, bottom) = pixel_limits(
        mapping.translate_y,
        mapping.scale_y * f64::from(viewport.height()),
        mapping.height,
    );
    if left != 0 || right != mapping.width as usize || top != 0 || bottom != mapping.height as usize
    {
        for (y, row) in data
            .chunks_exact_mut(mapping.width as usize * BYTES_PER_PIXEL)
            .enumerate()
        {
            if (top..bottom).contains(&y) {
                row[..left * BYTES_PER_PIXEL].fill(0);
                row[right * BYTES_PER_PIXEL..].fill(0);
            } else {
                row.fill(0);
            }
        }
    }
    Ok(())
}

/// Keeps only pixel centres inside a clipped axis. / 只保留中心位于裁剪轴区间内的像素。
fn pixel_limits(origin: f64, span: f64, extent: u32) -> (usize, usize) {
    let limit = |value: f64| (value - 0.5).ceil().clamp(0.0, f64::from(extent)) as usize;
    (limit(origin), limit(origin + span))
}

/// Completion status when the consumer cancelled or the destination vanished. / 取消或目标消失时的完成状态。
fn discarded() -> SvgRasterDelivery {
    SvgRasterDelivery {
        ready: false,
        posted: false,
        cache_hit: false,
    }
}

/// Applies a background scheduling priority to this worker only. / 仅降低当前工作线程的调度优先级。
fn lower_priority() {
    #[cfg(any(target_os = "android", target_os = "linux"))]
    {
        extern "C" {
            fn setpriority(which: i32, who: u32, priority: i32) -> i32;
        }
        const PRIO_PROCESS: i32 = 0;
        const WORKER_NICE: i32 = 10;
        // Linux applies nice to the calling thread when who == 0. / Linux 只降低调用线程的优先级。
        unsafe { setpriority(PRIO_PROCESS, 0, WORKER_NICE) };
    }
    #[cfg(target_vendor = "apple")]
    {
        extern "C" {
            fn pthread_set_qos_class_self_np(class: u32, relative: i32) -> i32;
        }
        const QOS_CLASS_UTILITY: u32 = 0x11;
        unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
    }
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetCurrentThread() -> *mut std::ffi::c_void;
            fn SetThreadPriority(thread: *mut std::ffi::c_void, priority: i32) -> i32;
        }
        const THREAD_PRIORITY_BELOW_NORMAL: i32 = -1;
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flutter_rust_bridge::for_generated::futures::executor::block_on;

    /// Serializes tests of the process-wide worker. / 串行运行进程级工作线程用例。
    static SERIAL: Mutex<()> = Mutex::new(());

    /// Simple filled document that produces known nonzero RGBA. / 生成已知非零 RGBA 的简单图。
    const SOURCE: &str = "<svg xmlns='http://www.w3.org/2000/svg' width='2' height='1'><rect width='2' height='1' fill='red'/></svg>";
    /// Largest square job that makes a second identical job wait. / 会使第二个同尺寸作业排队的正方形尺寸。
    const LARGE_SIDE: u32 = 2048;

    /// Creates a source using the renderer's own tree type. / 使用渲染器的树类型创建源。
    fn source(xml: &str) -> SvgRasterSource {
        let tree = usvg::Tree::from_str(xml, &usvg::Options::default()).unwrap();
        let size = tree.size();
        SvgRasterSource::new(tree, size, false)
    }

    /// Produces a direct pixel mapping with no offset. / 构造无偏移的直接像素映射。
    fn mapping(width: u32, height: u32) -> SvgRasterMapping {
        SvgRasterMapping {
            width,
            height,
            scale_x: 1.0,
            scale_y: 1.0,
            translate_x: 0.0,
            translate_y: 0.0,
        }
    }

    /// Completes a request and claims the actual native output. / 完成请求并领取真实的原生输出。
    fn pixels(job: &Job) -> SvgRasterPixels {
        assert!(block_on(job.wait()).unwrap().ready);
        job.claim().unwrap()
    }

    /// Checks one-time claims and that dropped or expired results unblock later jobs. / 检查单次领取，以及未领结果到期或释放后放行后续作业。
    #[test]
    fn unclaimed_output_expires_and_releases_budget() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let big = mapping(LARGE_SIDE, LARGE_SIDE);
        let abandoned = submit(&svg, big, 0, 0, false).unwrap();
        assert!(block_on(abandoned.wait()).unwrap().ready);
        let following = submit(&svg, big, 0, 0, false).unwrap();
        assert_eq!(following.worker.state.lock().unwrap().pending.len(), 1);
        let next = pixels(&following);
        assert!(abandoned.claim().is_none());
        assert!(following.claim().is_none());
        drop(next);
        let cancelled = submit(&svg, big, 0, 0, false).unwrap();
        assert!(block_on(cancelled.wait()).unwrap().ready);
        drop(cancelled);
        assert_eq!(following.worker.state.lock().unwrap().used, 0);
    }

    /// A waiting request completes once the first consumer disposes its lease. / 首个消费者释放租约后，后续排队请求可完成。
    #[test]
    fn disposing_claimed_output_resumes_waiting_job() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let extent = mapping(LARGE_SIDE, LARGE_SIDE);
        let first = submit(&svg, extent, 0, 0, false).unwrap();
        let lease = pixels(&first);
        let next = submit(&svg, extent, 0, 0, false).unwrap();
        assert_eq!(first.worker.state.lock().unwrap().pending.len(), 1);
        drop(lease);
        assert!(!pixels(&next).buffer.bytes().is_empty());
    }

    /// Verifies cache identity, byte content and trim invalidation. / 核验缓存标识、字节内容以及低内存失效。
    #[test]
    fn same_tree_replays_pixels_then_trim_invalidates() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let extent = mapping(2, 1);
        let first = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(!block_on(first.wait()).unwrap().cache_hit);
        let first = first.claim().unwrap();
        let second = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(block_on(second.wait()).unwrap().cache_hit);
        let second = second.claim().unwrap();
        assert_eq!(first.buffer.bytes(), second.buffer.bytes());
        assert_eq!(
            first.buffer.bytes().as_ptr(),
            second.buffer.bytes().as_ptr()
        );
        trim();
        let third = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(!block_on(third.wait()).unwrap().cache_hit);
        assert_ne!(
            first.buffer.bytes().as_ptr(),
            third.claim().unwrap().buffer.bytes().as_ptr()
        );
    }

    /// Exercises exclusive reuse of a larger allocation without retaining previous pixels. / 验证更大缓冲的独占复用且没有遗留像素。
    #[test]
    fn output_storage_can_clear_and_reuse_owned_pages() {
        let size = 64 * 1024;
        let mut storage = Buffer::new(size).unwrap();
        storage.bytes_mut(size).fill(0xcc);
        storage.discard();
        let smaller = size / 2;
        storage.bytes_mut(smaller).fill(0);
        assert_eq!(storage.capacity(), size);
        assert!(storage.bytes(smaller).iter().all(|&value| value == 0));
        #[cfg(any(target_os = "android", target_os = "linux"))]
        assert!(storage.bytes(size)[smaller..]
            .iter()
            .all(|&value| value == 0));
    }

    /// Rejects impossible row counts before multiplication or surface lookup. / 在乘法或查找 Surface 前拒绝不合规的行数。
    #[test]
    fn native_band_length_rejects_oversized_rows() {
        assert_eq!(band_bytes(64, 64, 63).unwrap(), 64 * 63 * BYTES_PER_PIXEL);
        assert!(band_bytes(8192, 8192, u32::MAX).is_err());
        assert!(band_bytes(64, 64, 0).is_err());
        assert!(band_bytes(u32::MAX, u32::MAX, u32::MAX).is_err());
    }

    /// Reuses larger buffers before their deadline and drops them at the deadline. / 到期前复用较大缓冲，到期时释放。
    #[test]
    fn spare_reuses_larger_capacity_and_expires_when_idle() {
        const LARGE: usize = 32;
        const SMALL: usize = 16;
        let now = Instant::now();
        let deadline = now + SPARE_TIMEOUT;
        let mut slot = Some((deadline, Buffer::new(LARGE).unwrap()));
        let buffer = take_spare(&mut slot, SMALL, now).unwrap();
        assert_eq!(buffer.capacity(), LARGE);
        slot = Some((deadline, buffer));
        assert!(take_spare(&mut slot, SMALL, deadline).is_none());
        assert!(slot.is_none());
    }

    /// Declines to pin when several engines advertise raster threads. / 多个引擎都有光栅线程时放弃绑核。
    #[test]
    fn affinity_declines_multiple_raster_threads() {
        assert_eq!(
            unique_raster_thread([(1, "main"), (2, "5.raster\n")].into_iter()),
            Some(2)
        );
        assert_eq!(
            unique_raster_thread([(1, "1.raster"), (2, "5.raster")].into_iter()),
            None
        );
    }

    /// Blocks a filter with huge scratch space despite a valid output budget. / 即使输出合法也拒绝超大滤镜临时内存。
    #[test]
    fn large_filter_is_rejected_before_work_is_enqueued() {
        let svg = source("<svg xmlns='http://www.w3.org/2000/svg' width='1536' height='1536'><defs><filter id='f' x='-200%' y='-200%' width='500%' height='500%'><feGaussianBlur stdDeviation='20'/></filter></defs><rect width='1536' height='1536' filter='url(#f)'/></svg>");
        let extent = mapping(1536, 1536);
        assert!(Geometry::new(extent.width, extent.height).is_ok());
        assert!(submit(&svg, extent, 0, 0, false)
            .err()
            .unwrap()
            .contains("scratch"));
        assert!(svg
            .scratch
            .validate(SvgRasterMapping {
                scale_x: 0.1,
                scale_y: 0.1,
                ..extent
            })
            .is_ok());
    }

    /// Checks independent axes, visible offsets and clipping of overflowing geometry. / 核对独立轴缩放、可见区偏移及外溢几何裁剪。
    #[test]
    fn mapped_pixels_use_independent_axes_and_intrinsic_clip() {
        let svg = source("<svg xmlns='http://www.w3.org/2000/svg' width='2' height='1'><rect x='-1' width='2' height='1' fill='red'/><rect x='1' width='2' height='1' fill='blue'/></svg>");
        let extent = SvgRasterMapping {
            scale_x: 2.0,
            translate_x: 1.0,
            ..mapping(6, 1)
        };
        let mut bytes = [0; 24];
        rasterize(&svg.tree, svg.viewport, extent, &mut bytes).unwrap();
        assert_eq!(
            bytes,
            [
                0, 0, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0,
                0, 0
            ]
        );
        let crop = SvgRasterMapping {
            translate_x: -2.0,
            ..mapping(2, 1)
        };
        rasterize(
            &svg.tree,
            svg.viewport,
            SvgRasterMapping {
                scale_x: 2.0,
                ..crop
            },
            &mut bytes[..8],
        )
        .unwrap();
        assert_eq!(&bytes[..8], &[0, 0, 255, 255, 0, 0, 255, 255]);
    }
}
