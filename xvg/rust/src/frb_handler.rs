//! Configures FRB's dispatch for xvg. / 配置 xvg 的 FRB 分发。

use flutter_rust_bridge::for_generated::{SimpleAsyncRuntime, SimpleThreadPool};
use flutter_rust_bridge::handler::{NoOpErrorListener, SimpleExecutor, SimpleHandler};
use flutter_rust_bridge::Dart2RustMessageSse;
use std::ops::Deref;

#[cfg(not(target_family = "wasm"))]
use flutter_rust_bridge::{BaseAsyncRuntime, JoinHandle};
#[cfg(not(target_family = "wasm"))]
use std::{future::Future, sync::OnceLock};

/// Starts the native async runtime only when FRB dispatches an async Rust function. / 仅在 FRB 分发 Rust 异步函数时启动原生运行时。
#[cfg(not(target_family = "wasm"))]
#[derive(Default)]
pub struct AsyncRuntime;

/// Shared runtime initialized on the first async submission. / 首次提交异步作业时初始化的共享运行时。
#[cfg(not(target_family = "wasm"))]
static ASYNC_RUNTIME: OnceLock<SimpleAsyncRuntime> = OnceLock::new();

#[cfg(not(target_family = "wasm"))]
impl BaseAsyncRuntime for AsyncRuntime {
    /// Dispatches an async task on demand. / 按需分发异步任务。
    fn spawn<F>(&self, future: F) -> JoinHandle<F::Output>
    where
        F: Future + Send + 'static,
        F::Output: Send + 'static,
    {
        ASYNC_RUNTIME
            .get_or_init(SimpleAsyncRuntime::default)
            .spawn(future)
    }
}

/// Uses FRB's Web runtime for WebAssembly. / WebAssembly 沿用 FRB 的 Web 运行时。
#[cfg(target_family = "wasm")]
type AsyncRuntime = SimpleAsyncRuntime;

/// The native pool for ordinary FRB calls. / 执行 FRB 普通调用的原生线程池。
#[cfg(not(target_family = "wasm"))]
type ThreadPool = SimpleThreadPool;

/// FRB's worker pool for the current Web isolate. / 当前 Web isolate 的 FRB 工作池。
#[cfg(target_family = "wasm")]
type ThreadPool = &'static std::thread::LocalKey<SimpleThreadPool>;

/// FRB's standard handler using the selected pool and runtime. / 使用选定工作池和运行时的 FRB 标准 handler。
type StandardHandler =
    SimpleHandler<SimpleExecutor<NoOpErrorListener, ThreadPool, AsyncRuntime>, NoOpErrorListener>;

/// Preserves FRB dispatch and the generated callback export. / 保留 FRB 分发和生成的回调导出入口。
pub struct BridgeHandler(StandardHandler);

impl Deref for BridgeHandler {
    type Target = StandardHandler;

    /// Forwards ordinary and synchronous calls to FRB's handler. / 将普通调用和同步调用转交给 FRB handler。
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl BridgeHandler {
    /// Builds the handler with FRB's platform-specific worker pool. / 使用 FRB 针对平台的工作池创建 handler。
    pub(crate) fn new() -> Self {
        #[cfg(not(target_family = "wasm"))]
        let pool = {
            assert_eq!(
                crate::frb_generated::FLUTTER_RUST_BRIDGE_CODEGEN_VERSION,
                flutter_rust_bridge::for_generated::FLUTTER_RUST_BRIDGE_RUNTIME_VERSION,
                "The FRB generator and runtime versions must match",
            );
            SimpleThreadPool::default()
        };
        #[cfg(target_family = "wasm")]
        let pool = {
            thread_local! {
                /// Owns FRB's Web workers. / 持有 FRB 的 Web 工作线程。
                static POOL: SimpleThreadPool = SimpleThreadPool::default();
            }
            &POOL
        };
        Self(SimpleHandler::new(
            SimpleExecutor::new(NoOpErrorListener, pool, AsyncRuntime::default()),
            NoOpErrorListener,
        ))
    }

    /// Releases an unmatched callback message from the required FRB ABI entry. / 释放由 FRB ABI 入口送来的无匹配回调消息。
    pub fn dart_fn_handle_output(&self, _call_id: i32, _message: Dart2RustMessageSse) {}
}

#[cfg(all(test, not(target_family = "wasm")))]
mod tests {
    use super::*;
    use flutter_rust_bridge::for_generated::futures::executor::block_on;
    use std::sync::LazyLock;

    /// Initializes synchronous dispatch separately from the async runtime. / 验证同步分发初始化与异步运行时启动彼此独立。
    #[test]
    fn initializes_runtime_only_on_async_submission() {
        LazyLock::force(&crate::api::FLUTTER_RUST_BRIDGE_HANDLER);
        assert!(ASYNC_RUNTIME.get().is_none());

        let expected = 42;
        let task = AsyncRuntime.spawn(std::future::ready(expected));
        assert_eq!(block_on(task).unwrap(), expected);
        assert!(ASYNC_RUNTIME.get().is_some());
    }
}
