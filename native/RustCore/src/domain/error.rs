use serde::ser::{Serialize, Serializer};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum AppError {
    #[error("缺少屏幕录制权限，请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许 Etch")]
    Permission(String),
    #[error("截图失败：{0}")]
    Capture(String),
    #[error("文件操作失败：{0}")]
    Io(String),
    #[error("保存目录不可写：{0}")]
    PathNotWritable(String),
    #[error("OCR 未开启")]
    OcrDisabled,
    #[error("文字识别失败：{0}")]
    Ocr(String),
    #[error("长截图拼接失败：{0}")]
    Stitch(String),
    #[error("参数无效：{0}")]
    InvalidArg(String),
    #[error("内部错误：{0}")]
    Internal(String),
}

impl Serialize for AppError {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.to_string())
    }
}

impl From<std::io::Error> for AppError {
    fn from(value: std::io::Error) -> Self {
        Self::Io(value.to_string())
    }
}

impl From<image::ImageError> for AppError {
    fn from(value: image::ImageError) -> Self {
        Self::Io(value.to_string())
    }
}

impl From<serde_json::Error> for AppError {
    fn from(value: serde_json::Error) -> Self {
        Self::Internal(value.to_string())
    }
}
