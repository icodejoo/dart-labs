#[flutter_rust_bridge::frb(sync)] // Synchronous mode for simplicity of the demo
pub fn greet(name: String) -> String {
    format!("Hello, {name}!")
}

/// Completes bridge initialization. / 完成桥接初始化。
#[flutter_rust_bridge::frb(init)]
pub fn init_app() {}
