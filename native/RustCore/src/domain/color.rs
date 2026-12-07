use serde::{Deserialize, Serialize};

use super::AppError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Color {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Color {
    #[cfg(test)]
    pub const fn new(r: u8, g: u8, b: u8, a: u8) -> Self {
        Self { r, g, b, a }
    }

    pub fn from_hex(value: &str) -> Result<Self, AppError> {
        let raw = value.trim().trim_start_matches('#');
        if !raw.is_ascii() {
            return Err(AppError::InvalidArg(format!("无效颜色 {value}")));
        }
        let expanded = match raw.len() {
            3 | 4 => raw.chars().flat_map(|c| [c, c]).collect::<String>(),
            6 | 8 => raw.to_owned(),
            _ => {
                return Err(AppError::InvalidArg(format!(
                    "颜色 {value} 应为 #RGB、#RGBA、#RRGGBB 或 #RRGGBBAA"
                )));
            }
        };

        let parse = |start: usize| {
            expanded
                .get(start..start + 2)
                .and_then(|pair| u8::from_str_radix(pair, 16).ok())
                .ok_or_else(|| AppError::InvalidArg(format!("无效颜色 {value}")))
        };
        Ok(Self {
            r: parse(0)?,
            g: parse(2)?,
            b: parse(4)?,
            a: if expanded.len() == 8 { parse(6)? } else { 255 },
        })
    }

    pub fn to_hex(self) -> String {
        if self.a == 255 {
            format!("#{:02X}{:02X}{:02X}", self.r, self.g, self.b)
        } else {
            format!("#{:02X}{:02X}{:02X}{:02X}", self.r, self.g, self.b, self.a)
        }
    }
}

pub fn default_presets() -> Vec<Color> {
    [
        "#FF3B30", "#FF9500", "#FFCC00", "#34C759", "#32D4E0", "#007AFF", "#AF52DE", "#000000",
        "#FFFFFF",
    ]
    .into_iter()
    .filter_map(|value| Color::from_hex(value).ok())
    .collect()
}

pub fn validate_presets(presets: &[Color]) -> Result<(), AppError> {
    if presets.is_empty() || presets.len() > 18 {
        return Err(AppError::InvalidArg(
            "预设颜色数量必须在 1–18 之间".to_owned(),
        ));
    }
    let mut unique = std::collections::HashSet::new();
    for color in presets {
        if !unique.insert(color.to_hex()) {
            return Err(AppError::InvalidArg("预设颜色不能重复".to_owned()));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_opaque_and_translucent_hex() {
        assert_eq!(
            Color::from_hex("#F30").expect("valid color"),
            Color::new(255, 51, 0, 255)
        );
        assert_eq!(
            Color::from_hex("007AFF80").expect("valid color"),
            Color::new(0, 122, 255, 128)
        );
    }

    #[test]
    fn rejects_duplicate_presets() {
        let color = Color::new(1, 2, 3, 255);
        assert!(validate_presets(&[color, color]).is_err());
    }

    #[test]
    fn rejects_multibyte_utf8_without_panicking() {
        assert!(Color::from_hex("中").is_err());
        assert!(Color::from_hex("中文").is_err());
        assert!(Color::from_hex("#🎉").is_err());
    }
}
