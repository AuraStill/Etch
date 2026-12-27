use super::*;
use etch_platform::storage::{self, Op, State};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Setting {
    Open,
    #[cfg(target_os = "macos")]
    Permissions,
    #[cfg(target_os = "macos")]
    AllowScroll,
    History,
    Recent(usize),
    Ocr,
    Size(i16),
    Clear,
    Folder,
    Import,
    Rollback,
}
pub(super) struct Library(pub State);
impl Global for Library {}
impl Library {
    fn replace(state: State, cx: &mut App) {
        if state.revision >= cx.global::<Self>().0.revision {
            cx.global_mut::<Self>().0 = state;
            cx.refresh_windows();
        }
    }
    pub fn archive(image: Arc<RgbaImage>, cx: &mut AsyncApp) {
        cx.spawn(async move |cx| {
            let result = cx
                .background_spawn(async move { storage::archive(&image) })
                .await;
            cx.update(|cx| match result {
                Ok(state) => Self::replace(state, cx),
                Err(_) => {
                    cx.global_mut::<Self>().0.current.settings.history = false;
                    for window in cx.windows() {
                        let _ = window.update(cx, |root, _, cx| {
                            if let Ok(view) = root.downcast::<Workbench>() {
                                view.update(cx, |app, cx| {
                                    app.message = "已交付，历史写入失败，本次已暂停记录".into();
                                    cx.notify();
                                });
                            }
                        });
                    }
                }
            });
        })
        .detach();
    }
}
impl Workbench {
    pub(super) fn save_color(&mut self, color: etch_engine::Color, cx: &mut Context<Self>) {
        cx.spawn(async move |weak, cx| {
            let result = cx
                .background_spawn(async move { storage::apply(Op::Color(color)) })
                .await;
            if let Ok(state) = result {
                cx.update(|cx| Library::replace(state, cx));
            } else {
                let _ = weak.update(cx, |app, cx| {
                    app.message = "颜色已应用，保存到色板失败".into();
                    cx.notify();
                });
            }
        })
        .detach();
    }
    pub(super) fn change_settings(&mut self, op: Op, cx: &mut Context<Self>) {
        self.busy = true;
        cx.spawn(async move |weak, cx| {
            let result = cx.background_spawn(async move { storage::apply(op) }).await;
            let msg = match result {
                Ok(state) => {
                    cx.update(|cx| Library::replace(state, cx));
                    "已更新本地设置".to_string()
                }
                Err(err) => err.to_string(),
            };
            let _ = weak.update(cx, |app, cx| {
                app.busy = false;
                if app.board.is_none() {
                    app.font_size = cx.global::<Library>().0.current.settings.size;
                }
                app.message = msg;
                cx.notify();
            });
        })
        .detach();
    }
    pub(super) fn setting(&mut self, action: Setting, w: &mut Window, cx: &mut Context<Self>) {
        use Setting::*;
        let data = &cx.global::<Library>().0.current;
        let p = &data.settings;
        let op = match action {
            #[cfg(target_os = "macos")]
            Permissions | AllowScroll => {
                let allowed = etch_platform::can_scroll();
                if action == AllowScroll && !allowed {
                    etch_platform::request_scroll_access();
                    self.message = "请在「隐私与安全性 → 辅助功能」允许本应用，再检查权限".into();
                } else {
                    let status = |ok| if ok { "可用" } else { "未授权" };
                    self.message = format!(
                        "屏幕录制{} · 自动滚动{}",
                        status(etch_platform::can_record_screen()),
                        status(allowed)
                    );
                }
                cx.notify();
                return;
            }
            Open => {
                self.library = !self.library;
                self.message.clear();
                self.focus.focus(w, cx);
                cx.notify();
                return;
            }
            History => Op::History(!p.history),
            Ocr => Op::Ocr(!p.ocr),
            Size(delta) => Op::Size((p.size as i16 + delta).clamp(10, 144) as u16),
            Recent(i) => {
                if let Some(entry) = data.entries.get(i) {
                    match storage::path(&entry.id) {
                        Ok(path) => self.load(Input::File(path), w, cx),
                        Err(err) => self.message = err.to_string(),
                    }
                }
                cx.notify();
                return;
            }
            Folder | Import => {
                let importing = action == Import;
                let picker = cx.prompt_for_paths(PathPromptOptions {
                    files: false,
                    directories: true,
                    multiple: false,
                    prompt: Some(
                        if importing {
                            "选择旧版 com.etch.screenshot 文件夹"
                        } else {
                            "选择保存目录"
                        }
                        .into(),
                    ),
                });
                self.busy = true;
                cx.spawn(async move |this, cx| {
                    let paths = picker.await;
                    let _ = this.update(cx, |app, cx| {
                        app.busy = false;
                        match paths {
                            Ok(Ok(Some(mut paths))) => {
                                if let Some(path) = paths.pop() {
                                    app.change_settings(
                                        if importing {
                                            Op::Import(path)
                                        } else {
                                            Op::Download(Some(path))
                                        },
                                        cx,
                                    );
                                }
                            }
                            Ok(Ok(None)) => {}
                            _ => app.message = "无法选择目录".into(),
                        }
                        cx.notify();
                    });
                })
                .detach();
                return;
            }
            Rollback | Clear => {
                let rollback = action == Rollback;
                let prompt = w.prompt(
                    PromptLevel::Warning,
                    if rollback {
                        "恢复到导入前的设置和历史？"
                    } else {
                        "清空预览版的全部历史图片？"
                    },
                    Some(if rollback {
                        "导入后新增的历史也会移除。原版数据和已另存的文件不受影响。"
                    } else {
                        "此操作不可撤销，已另存的文件不受影响。"
                    }),
                    &["取消", "确认"],
                    cx,
                );
                self.busy = true;
                cx.spawn(async move |weak, cx| {
                    let confirmed = prompt.await == Ok(1);
                    let _ = weak.update(cx, |this, cx| {
                        this.busy = false;
                        if confirmed {
                            this.change_settings(
                                if rollback { Op::Rollback } else { Op::Clear },
                                cx,
                            );
                        }
                        cx.notify();
                    });
                })
                .detach();
                return;
            }
        };
        self.change_settings(op, cx);
        cx.notify();
    }
}
