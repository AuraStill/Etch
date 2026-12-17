use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{AppError, Color, PointF, RectF};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Common {
    pub id: Uuid,
    pub z: i32,
    pub color: Color,
    #[serde(default = "default_opacity")]
    pub opacity: f32,
}

fn default_opacity() -> f32 {
    1.0
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Annotation {
    Note(NoteAnnotation),
    Step(StepAnnotation),
    Rect(RectAnnotation),
    Arrow(ArrowAnnotation),
    Text(TextAnnotation),
    Highlight(HighlightAnnotation),
    Mosaic(MosaicAnnotation),
    Pen(PenAnnotation),
    Marker(PenAnnotation),
}

impl Annotation {
    pub fn common(&self) -> &Common {
        match self {
            Self::Note(value) => &value.common,
            Self::Step(value) => &value.common,
            Self::Rect(value) => &value.common,
            Self::Arrow(value) => &value.common,
            Self::Text(value) => &value.common,
            Self::Highlight(value) => &value.common,
            Self::Mosaic(value) => &value.common,
            Self::Pen(value) | Self::Marker(value) => &value.common,
        }
    }

    pub fn common_mut(&mut self) -> &mut Common {
        match self {
            Self::Note(value) => &mut value.common,
            Self::Step(value) => &mut value.common,
            Self::Rect(value) => &mut value.common,
            Self::Arrow(value) => &mut value.common,
            Self::Text(value) => &mut value.common,
            Self::Highlight(value) => &mut value.common,
            Self::Mosaic(value) => &mut value.common,
            Self::Pen(value) | Self::Marker(value) => &mut value.common,
        }
    }

    pub fn id(&self) -> Uuid {
        self.common().id
    }

    pub fn validate(&self, image_w: u32, image_h: u32) -> Result<(), AppError> {
        let opacity = self.common().opacity;
        if !opacity.is_finite() || !(0.0..=1.0).contains(&opacity) {
            return Err(AppError::InvalidArg("透明度必须在 0–1 之间".to_owned()));
        }
        let max_x = image_w as f32;
        let max_y = image_h as f32;
        let valid_point = |point: &PointF| {
            point.is_finite()
                && point.x >= 0.0
                && point.y >= 0.0
                && point.x <= max_x
                && point.y <= max_y
        };
        let valid_rect = |rect: &RectF| {
            rect.is_valid()
                && rect.x >= 0.0
                && rect.y >= 0.0
                && rect.x + rect.w <= max_x + 0.5
                && rect.y + rect.h <= max_y + 0.5
        };
        let positive = |n: f32| n.is_finite() && n > 0.0;
        let text_valid =
            |text: &str, size| positive(size) && text.chars().take(4_001).count() <= 4_000;

        let valid = match self {
            Self::Note(value) => {
                valid_rect(&value.rect)
                    && valid_point(&value.arrow_tip)
                    && value.line_end.as_ref().is_none_or(&valid_point)
                    && valid_point(&value.text_anchor)
                    && text_valid(&value.text, value.font_size)
            }
            Self::Step(value) => {
                valid_point(&value.circle_center)
                    && valid_point(&value.line_end)
                    && valid_point(&value.text_anchor)
                    && value.radius.is_finite()
                    && value.radius > 0.0
                    && text_valid(&value.text, value.font_size)
            }
            Self::Rect(value) => valid_rect(&value.rect) && positive(value.stroke),
            Self::Arrow(value) => {
                valid_point(&value.from) && valid_point(&value.to) && positive(value.stroke)
            }
            Self::Text(value) => {
                valid_point(&value.anchor) && text_valid(&value.text, value.font_size)
            }
            Self::Highlight(value) => {
                (0.0..=1.0).contains(&value.mask_opacity)
                    && !value.areas.is_empty()
                    && value.areas.iter().all(valid_rect)
            }
            Self::Mosaic(value) => valid_rect(&value.rect) && value.block >= 2,
            Self::Pen(value) | Self::Marker(value) => {
                value.points.len() >= 2
                    && value.points.iter().all(valid_point)
                    && positive(value.stroke)
            }
        };
        if !valid {
            return Err(AppError::InvalidArg(
                "标注超出图像范围或内容无效".to_owned(),
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoteAnnotation {
    pub common: Common,
    pub rect: RectF,
    pub arrow_tip: PointF,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_end: Option<PointF>,
    pub text_anchor: PointF,
    pub text: String,
    pub font_size: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepAnnotation {
    pub common: Common,
    pub circle_center: PointF,
    pub radius: f32,
    pub line_end: PointF,
    pub text_anchor: PointF,
    pub text: String,
    pub order: u32,
    pub seq: u64,
    pub font_size: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RectAnnotation {
    pub common: Common,
    pub rect: RectF,
    pub stroke: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArrowAnnotation {
    pub common: Common,
    pub from: PointF,
    pub to: PointF,
    pub stroke: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TextAnnotation {
    pub common: Common,
    pub anchor: PointF,
    pub text: String,
    pub font_size: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HighlightAnnotation {
    pub common: Common,
    pub areas: Vec<RectF>,
    pub mask_opacity: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MosaicAnnotation {
    pub common: Common,
    pub rect: RectF,
    pub block: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PenAnnotation {
    pub common: Common,
    pub points: Vec<PointF>,
    pub stroke: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnnotationDocument {
    pub image_w: u32,
    pub image_h: u32,
    pub items: Vec<Annotation>,
    pub next_seq: u64,
    pub next_z: i32,
    #[serde(default)]
    pub revision: u64,
}

impl AnnotationDocument {
    pub fn new(image_w: u32, image_h: u32) -> Self {
        Self {
            image_w,
            image_h,
            items: Vec::new(),
            next_seq: 0,
            next_z: 1,
            revision: 0,
        }
    }

    pub fn add(&mut self, mut annotation: Annotation) -> Result<Uuid, AppError> {
        let id = annotation.id();
        if self.items.iter().any(|item| item.id() == id) {
            return Err(AppError::InvalidArg("标注 ID 已存在".to_owned()));
        }
        annotation.validate(self.image_w, self.image_h)?;
        let z = self.next_z;
        let seq = self.next_seq;
        annotation.common_mut().z = z;
        if let Annotation::Step(step) = &mut annotation {
            step.seq = seq;
            step.order = self
                .items
                .iter()
                .filter(|item| matches!(item, Annotation::Step(_)))
                .count() as u32
                + 1;
        }
        let next_z = z
            .checked_add(1)
            .ok_or_else(|| AppError::InvalidArg("标注图层已达上限".to_owned()))?;
        let next_seq = seq
            .checked_add(1)
            .ok_or_else(|| AppError::InvalidArg("标注序号已达上限".to_owned()))?;
        self.items.push(annotation);
        self.next_z = next_z;
        self.next_seq = next_seq;
        self.bump();
        Ok(id)
    }

    pub fn update(&mut self, mut annotation: Annotation) -> Result<(), AppError> {
        annotation.validate(self.image_w, self.image_h)?;
        let Some(existing) = self
            .items
            .iter_mut()
            .find(|item| item.id() == annotation.id())
        else {
            return Err(AppError::InvalidArg("标注不存在".to_owned()));
        };
        match (&*existing, &mut annotation) {
            (Annotation::Step(current), Annotation::Step(updated)) => {
                updated.order = current.order;
                updated.seq = current.seq;
            }
            (Annotation::Step(_), _) | (_, Annotation::Step(_)) => {
                return Err(AppError::InvalidArg("不能更改步骤标注的类型".to_owned()));
            }
            _ => {}
        }
        annotation.common_mut().z = existing.common().z;
        if *existing != annotation {
            *existing = annotation;
            self.bump();
        }
        Ok(())
    }

    pub fn remove(&mut self, id: Uuid) -> Result<(), AppError> {
        let Some(index) = self.items.iter().position(|item| item.id() == id) else {
            return Err(AppError::InvalidArg("标注不存在".to_owned()));
        };
        if matches!(self.items.remove(index), Annotation::Step(_)) {
            Self::assign_step_orders(self.steps_in_display_order());
        }
        self.bump();
        Ok(())
    }

    pub fn set_z(&mut self, id: Uuid, z: i32) -> Result<(), AppError> {
        let Some(item) = self.items.iter_mut().find(|item| item.id() == id) else {
            return Err(AppError::InvalidArg("标注不存在".to_owned()));
        };
        if item.common().z != z {
            item.common_mut().z = z;
            self.bump();
        }
        Ok(())
    }

    pub fn change_all_colors(&mut self, color: Color) {
        for item in &mut self.items {
            item.common_mut().color = color;
        }
        self.bump();
    }

    pub fn resequence_steps(&mut self, selected_id: Uuid) -> Result<bool, AppError> {
        let mut steps = self.steps_in_display_order();
        let Some(index) = steps.iter().position(|step| step.common.id == selected_id) else {
            return Err(AppError::InvalidArg("所选步骤不存在".to_owned()));
        };
        if steps.len() == 1 && steps.first().is_some_and(|first| first.order == 1) {
            return Ok(false);
        }
        let target = (index + 1) % steps.len();
        let selected = steps.remove(index);
        steps.insert(target, selected);
        Self::assign_step_orders(steps);
        self.bump();
        Ok(true)
    }

    fn steps_in_display_order(&mut self) -> Vec<&mut StepAnnotation> {
        let mut steps: Vec<_> = self
            .items
            .iter_mut()
            .filter_map(|item| match item {
                Annotation::Step(step) => Some(step),
                _ => None,
            })
            .collect();
        steps.sort_by_key(|step| (step.order, step.seq));
        steps
    }

    fn assign_step_orders(steps: Vec<&mut StepAnnotation>) {
        for (index, step) in steps.into_iter().enumerate() {
            step.order = index as u32 + 1;
        }
    }

    pub fn bump(&mut self) {
        self.revision = self.revision.saturating_add(1);
    }
}

#[derive(Debug, Clone)]
pub struct UndoStack {
    pub undo: Vec<AnnotationDocument>,
    pub redo: Vec<AnnotationDocument>,
    pub limit: usize,
}

impl Default for UndoStack {
    fn default() -> Self {
        Self {
            undo: Vec::new(),
            redo: Vec::new(),
            limit: 100,
        }
    }
}

impl UndoStack {
    pub fn checkpoint(&mut self, document: &AnnotationDocument) {
        self.checkpoint_owned(document.clone());
    }

    pub(crate) fn checkpoint_owned(&mut self, document: AnnotationDocument) {
        if self.limit == 0 {
            return;
        }
        if self.undo.len() >= self.limit {
            self.undo.remove(0);
        }
        self.undo.push(document);
        self.redo.clear();
    }

    pub fn undo(&mut self, current: &mut AnnotationDocument) -> bool {
        let Some(mut previous) = self.undo.pop() else {
            return false;
        };
        std::mem::swap(current, &mut previous);
        self.redo.push(previous);
        true
    }

    pub fn redo(&mut self, current: &mut AnnotationDocument) -> bool {
        let Some(mut next) = self.redo.pop() else {
            return false;
        };
        std::mem::swap(current, &mut next);
        self.undo.push(next);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn common() -> Common {
        Common {
            id: Uuid::new_v4(),
            z: 0,
            color: Color::new(255, 0, 0, 255),
            opacity: 1.0,
        }
    }

    fn step(document: &mut AnnotationDocument) -> Uuid {
        let annotation = Annotation::Step(StepAnnotation {
            common: common(),
            circle_center: PointF { x: 20.0, y: 20.0 },
            radius: 12.0,
            line_end: PointF { x: 60.0, y: 20.0 },
            text_anchor: PointF { x: 68.0, y: 12.0 },
            text: String::new(),
            order: 0,
            seq: 0,
            font_size: 16.0,
        });
        document.add(annotation).expect("valid step")
    }

    #[test]
    fn repeated_step_clicks_cycle_the_selected_number() {
        let mut document = AnnotationDocument::new(500, 500);
        let ids = (0..5).map(|_| step(&mut document)).collect::<Vec<_>>();
        assert_eq!(step_orders(&document), vec![1, 2, 3, 4, 5]);
        document
            .resequence_steps(ids[2])
            .expect("resequence succeeds");
        assert_eq!(step_orders(&document), vec![1, 2, 4, 3, 5]);
        document
            .resequence_steps(ids[2])
            .expect("second resequence succeeds");
        assert_eq!(step_orders(&document), vec![1, 2, 5, 3, 4]);
        document
            .resequence_steps(ids[2])
            .expect("third resequence succeeds");
        assert_eq!(step_orders(&document), vec![2, 3, 1, 4, 5]);
    }

    fn step_orders(document: &AnnotationDocument) -> Vec<u32> {
        document
            .items
            .iter()
            .filter_map(|item| match item {
                Annotation::Step(step) => Some(step.order),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn alternating_clicks_preserve_the_order_of_other_steps() {
        let mut document = AnnotationDocument::new(500, 500);
        let ids = (0..4).map(|_| step(&mut document)).collect::<Vec<_>>();
        document.resequence_steps(ids[3]).unwrap();
        assert_eq!(step_orders(&document), vec![2, 3, 4, 1]);
        document.resequence_steps(ids[1]).unwrap();
        assert_eq!(step_orders(&document), vec![2, 4, 3, 1]);
    }

    #[test]
    fn stale_updates_and_deletions_keep_step_orders_contiguous() {
        let mut document = AnnotationDocument::new(500, 500);
        let ids = (0..3).map(|_| step(&mut document)).collect::<Vec<_>>();
        let mut stale = document.items[0].clone();
        let Annotation::Step(ref mut stale_step) = stale else {
            unreachable!();
        };
        stale_step.text = "edited label".into();
        document.resequence_steps(ids[0]).unwrap();
        document.update(stale).unwrap();
        assert_eq!(step_orders(&document), vec![2, 1, 3]);
        document.remove(ids[1]).unwrap();
        step(&mut document);
        assert_eq!(step_orders(&document), vec![1, 2, 3]);
    }

    #[test]
    fn undo_and_redo_restore_snapshots() {
        let mut document = AnnotationDocument::new(100, 100);
        let mut stack = UndoStack::default();
        stack.checkpoint(&document);
        step(&mut document);
        assert_eq!(document.items.len(), 1);
        assert!(stack.undo(&mut document));
        assert!(document.items.is_empty());
        assert!(stack.redo(&mut document));
        assert_eq!(document.items.len(), 1);
    }
}
