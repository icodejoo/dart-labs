use crate::frb_handler::BridgeHandler;
use std::sync::LazyLock;

pub mod raster;
pub mod simple;
pub mod svg;

/// Handler selected by the FRB generator for both platform bindings. / FRB 生成器为两个平台绑定选用的 handler。
#[doc(hidden)]
pub static FLUTTER_RUST_BRIDGE_HANDLER: LazyLock<BridgeHandler> =
    LazyLock::new(BridgeHandler::new);
