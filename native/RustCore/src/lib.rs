//! `etch-core`: Etch macOS 原生截图应用的核心静态库。
//!
//! 职责边界：
//! - `domain`：标注领域模型、坐标/透明度校验与步骤序号管理；
//! - `services`：快照式撤销/重做服务（`AnnotationService`）与零堆分配长图增量拼接引擎（`DownwardStitcher`）；
//! - `ffi`：面向 Swift (`CEtchCore`) 的 C ABI 导出层，统一隔离 panic 并严格保证跨语言内存所有权。

pub mod domain;
mod ffi;
pub mod services;

pub use ffi::*;
