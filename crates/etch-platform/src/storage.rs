//! Only delivered pixels are eligible for history. Metadata is one atomic
//! transaction. File names are always derived from validated UUIDs.
use anyhow::{Context, Result, ensure};
use etch_engine::Color;
use image::RgbaImage;
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
};
use uuid::Uuid;
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Preferences {
    pub history: bool,
    pub ocr: bool,
    pub colors: Vec<Color>,
    pub size: u16,
    pub download: Option<PathBuf>,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            history: false,
            ocr: true,
            colors: vec![],
            size: 28,
            download: None,
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Entry {
    pub id: String,
    pub width: u32,
    pub height: u32,
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Library {
    pub settings: Preferences,
    pub entries: Vec<Entry>,
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct State {
    pub current: Library,
    pub backup: Option<Library>,
    pub revision: u64,
}
pub enum Op {
    History(bool),
    Ocr(bool),
    Color(Color),
    Size(u16),
    Download(Option<PathBuf>),
    Import(PathBuf),
    Rollback,
    Clear,
}
static LOCK: Mutex<()> = Mutex::new(());
fn root() -> Result<PathBuf> {
    Ok(dirs::data_local_dir()
        .context("找不到应用数据目录")?
        .join("com.etch.screenshot.preview")
        .join("library-v1"))
}
fn regular(path: &Path) -> bool {
    path.symlink_metadata().is_ok_and(|m| m.is_file())
}
fn json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T> {
    ensure!(
        regular(path) && fs::metadata(path)?.len() <= 1024 * 1024,
        "配置文件异常，已保留原文件"
    );
    serde_json::from_slice(&fs::read(path)?).context("无法读取配置，已保留原文件")
}
fn entry_path(dir: &Path, id: &str) -> Result<PathBuf> {
    let id = Uuid::parse_str(id).context("无效记录")?;
    Ok(dir.join(format!("etch-{id}.png")))
}
pub fn path(id: &str) -> Result<PathBuf> {
    let p = entry_path(&root()?, id)?;
    ensure!(regular(&p), "找不到历史图片");
    Ok(p)
}
fn read(dir: &Path) -> Result<State> {
    let file = dir.join("manifest.json");
    if !file.try_exists()? {
        return Ok(State::default());
    }
    let mut state: State = json(&file)?;
    for library in std::iter::once(&mut state.current).chain(state.backup.iter_mut()) {
        library
            .entries
            .retain(|e| entry_path(dir, &e.id).is_ok_and(|p| regular(&p)));
        library.entries.truncate(3);
        library.settings.size = library.settings.size.clamp(10, 144);
        library.settings.colors.truncate(6);
    }
    Ok(state)
}
pub fn load() -> Result<State> {
    read(&root()?)
}
fn add(dir: &Path, lib: &mut Library, pixels: &RgbaImage) -> Result<()> {
    let id = Uuid::new_v4().to_string();
    super::save_png(pixels, &entry_path(dir, &id)?)?;
    lib.entries.insert(
        0,
        Entry {
            id,
            width: pixels.width(),
            height: pixels.height(),
        },
    );
    lib.entries.truncate(3);
    Ok(())
}
fn update(dir: &Path, change: impl FnOnce(&mut State) -> Result<()>) -> Result<State> {
    let _guard = LOCK
        .lock()
        .map_err(|_| anyhow::anyhow!("历史记录暂不可用"))?;
    fs::create_dir_all(dir)?;
    ensure!(dir.symlink_metadata()?.is_dir(), "数据目录无效");
    let file = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(dir.join(".lock"))?;
    file.try_lock().context("另一窗口正在更新记录，请重试")?;
    let original = read(dir)?;
    let mut state = original.clone();
    let transaction = (|| -> Result<()> {
        change(&mut state)?;
        state.revision = state.revision.checked_add(1).context("版本号无效")?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(&serde_json::to_vec(&state)?)?;
        tmp.as_file().sync_all()?;
        tmp.persist(dir.join("manifest.json"))?;
        Ok(())
    })();
    let live = if transaction.is_ok() {
        &state
    } else {
        &original
    };
    // Only our v4 UUID PNGs live here. Never follow a persisted path or
    // evict a file owned by the old application.
    if let Ok(files) = fs::read_dir(dir) {
        for f in files.flatten() {
            let name = f.file_name();
            let Some(name) = name.to_str() else { continue };
            let Some(id) = name
                .strip_prefix("etch-")
                .and_then(|s| s.strip_suffix(".png"))
            else {
                continue;
            };
            if Uuid::parse_str(id).is_ok_and(|v| v.get_version_num() == 4 && v.to_string() == id)
                && !std::iter::once(&live.current)
                    .chain(live.backup.iter())
                    .any(|l| l.entries.iter().any(|e| e.id == id))
                && regular(&f.path())
            {
                fs::remove_file(f.path()).context("部分旧记录清理失败")?;
            }
        }
    }
    transaction?;
    Ok(state)
}
pub fn archive(pixels: &RgbaImage) -> Result<State> {
    let dir = root()?;
    update(&dir, |state| {
        if state.current.settings.history {
            add(&dir, &mut state.current, pixels)?;
        }
        Ok(())
    })
}
pub fn apply(op: Op) -> Result<State> {
    apply_at(&root()?, op)
}
fn apply_at(dir: &Path, op: Op) -> Result<State> {
    update(dir, |state| {
        let prefs = &mut state.current.settings;
        match op {
            Op::History(b) => prefs.history = b,
            Op::Ocr(b) => prefs.ocr = b,
            Op::Download(path) => prefs.download = path,
            Op::Size(size) => prefs.size = size.clamp(10, 144),
            Op::Color(c) => {
                prefs.colors.retain(|v| *v != c);
                prefs.colors.insert(0, c);
                prefs.colors.truncate(6);
            }
            Op::Clear => {
                state.current.entries.clear();
                if let Some(previous) = &mut state.backup {
                    previous.entries.clear();
                }
            }
            Op::Import(old) => {
                if state.backup.is_some() {
                    return Ok(());
                }
                let mut next = state.current.clone();
                let settings = old.join("settings.json");
                let history = old.join("history");
                let index = history.join("index.json");
                ensure!(
                    settings.is_file() || index.is_file(),
                    "请选择旧版 com.etch.screenshot 数据文件夹"
                );
                if settings.is_file() {
                    #[derive(Deserialize)]
                    #[serde(rename_all = "camelCase")]
                    struct Legacy {
                        ocr_enabled: Option<bool>,
                        color_presets: Option<Vec<Color>>,
                        download_dir: Option<PathBuf>,
                    }
                    let data: Legacy = json(&settings)?;
                    if let Some(flag) = data.ocr_enabled {
                        next.settings.ocr = flag;
                    }
                    if let Some(colors) = data.color_presets {
                        next.settings.colors = colors.into_iter().take(6).collect();
                    }
                    if let Some(path) = data.download_dir.filter(|p| p.is_absolute() && p.is_dir())
                    {
                        next.settings.download = Some(path);
                    }
                }
                if index.is_file() {
                    ensure!(history.symlink_metadata()?.is_dir(), "旧版历史目录无效");
                    #[derive(Deserialize)]
                    struct Index {
                        entries: Vec<Legacy>,
                    }
                    #[derive(Deserialize)]
                    #[serde(rename_all = "camelCase")]
                    struct Legacy {
                        id: String,
                        created_at: i64,
                    }
                    let mut data: Index = json(&index)?;
                    data.entries
                        .sort_by_key(|e| std::cmp::Reverse(e.created_at));
                    let mut seen = std::collections::HashSet::new();
                    let mut files = vec![];
                    for e in data.entries {
                        let id = Uuid::parse_str(&e.id)?;
                        if !seen.insert(id) {
                            continue;
                        }
                        let p = history.join(format!("{}.png", id.to_string().to_uppercase()));
                        ensure!(regular(&p), "旧版历史文件缺失，未修改当前记录");
                        files.push(p);
                        if files.len() == 3 {
                            break;
                        }
                    }
                    for path in files.into_iter().rev() {
                        add(dir, &mut next, &super::open_image(&path)?)?;
                    }
                }
                state.backup = Some(std::mem::replace(&mut state.current, next));
            }
            Op::Rollback => {
                state.current = state.backup.take().context("没有可撤销的导入")?;
            }
        }
        Ok(())
    })
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn import_is_atomic_idempotent_and_reversible() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("new");
        let old = root.path().join("old");
        let history = old.join("history");
        fs::create_dir_all(&history).unwrap();
        fs::write(
            old.join("settings.json"),
            r#"{"ocrEnabled":false,"colorPresets":[{"r":1,"g":2,"b":3,"a":255}]}"#,
        )
        .unwrap();
        let id = Uuid::new_v4().to_string().to_uppercase();
        fs::write(history.join("index.json"),serde_json::to_vec(&serde_json::json!({"entries":[{"id":id,"createdAt":2,"imagePath":"../../private"}]})).unwrap()).unwrap();
        assert!(apply_at(&dir, Op::Import(old.clone())).is_err());
        assert!(read(&dir).unwrap().current.settings.ocr);
        let image = history.join(format!("{id}.png"));
        super::super::save_png(&RgbaImage::new(80, 90), &image).unwrap();
        for _ in 0..2 {
            let s = apply_at(&dir, Op::Import(old.clone())).unwrap();
            assert!(!s.current.settings.ocr && !s.current.settings.history);
            assert_eq!(s.current.entries.len(), 1);
        }
        let s = apply_at(&dir, Op::Rollback).unwrap();
        assert!(s.current.entries.is_empty() && s.current.settings.ocr && image.is_file());
        assert!(entry_path(&dir, "../escape").is_err());
        for _ in 0..5 {
            update(&dir, |s| add(&dir, &mut s.current, &RgbaImage::new(9, 8))).unwrap();
        }
        assert_eq!(read(&dir).unwrap().current.entries.len(), 3);
        assert_eq!(
            dir.read_dir()
                .unwrap()
                .flatten()
                .filter(|e| e.path().extension().is_some_and(|x| x == "png"))
                .count(),
            3
        );
        fs::write(dir.join("manifest.json"), b"{").unwrap();
        assert!(apply_at(&dir, Op::Clear).is_err());
        assert_eq!(fs::read(dir.join("manifest.json")).unwrap(), b"{");
    }
}
