use uuid::Uuid;

use crate::domain::{Annotation, AnnotationDocument, AppError, Color, UndoStack};

// Expand at the call site so the mutation can return directly to the caller.
macro_rules! with_annotation_checkpoint {
    ($service:ident, $method:ident($($arg:expr),*)) => {{
        $service.undo.checkpoint(&$service.document);
        match $service.document.$method($($arg),*) {
            Ok(value) => Ok(value),
            Err(error) => {
                // Keep checkpoint's redo clearing and capacity eviction on failure.
                $service.undo.undo.pop();
                Err(error)
            }
        }
    }};
}

pub struct AnnotationService {
    pub document: AnnotationDocument,
    pub undo: UndoStack,
}

impl AnnotationService {
    pub fn new(document: AnnotationDocument) -> Self {
        Self {
            document,
            undo: UndoStack::default(),
        }
    }

    pub fn add(&mut self, annotation: Annotation) -> Result<Uuid, AppError> {
        with_annotation_checkpoint!(self, add(annotation))
    }

    pub fn update(&mut self, annotation: Annotation) -> Result<(), AppError> {
        with_annotation_checkpoint!(self, update(annotation))
    }

    pub fn remove(&mut self, id: Uuid) -> Result<(), AppError> {
        with_annotation_checkpoint!(self, remove(id))
    }

    pub fn set_z(&mut self, id: Uuid, z: i32) -> Result<(), AppError> {
        with_annotation_checkpoint!(self, set_z(id, z))
    }

    pub fn change_all_colors(&mut self, color: Color) {
        self.undo.checkpoint(&self.document);
        self.document.change_all_colors(color);
    }

    pub fn resequence_steps(&mut self, selected_id: Uuid) -> Result<(), AppError> {
        let previous = self.document.clone();
        if self.document.resequence_steps(selected_id)? {
            self.undo.checkpoint_owned(previous);
        }
        Ok(())
    }

    pub fn undo(&mut self) -> bool {
        self.undo.undo(&mut self.document)
    }

    pub fn redo(&mut self) -> bool {
        self.undo.redo(&mut self.document)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::{Common, PointF, TextAnnotation};

    fn text_annotation() -> Annotation {
        Annotation::Text(TextAnnotation {
            common: Common {
                id: Uuid::from_u128(1),
                z: 0,
                color: Color::new(255, 0, 0, 255),
                opacity: 1.0,
            },
            anchor: PointF { x: 10.0, y: 10.0 },
            text: "备注".to_owned(),
            font_size: 16.0,
        })
    }

    #[test]
    fn successful_mutations_undo_and_redo_each_document() {
        let mut service = AnnotationService::new(AnnotationDocument::new(100, 100));
        let annotation = text_annotation();
        let id = annotation.id();
        let empty = service.document.clone();
        assert_eq!(service.add(annotation.clone()).unwrap(), id);
        let added = service.document.clone();

        let mut updated_annotation = annotation;
        updated_annotation.common_mut().opacity = 0.5;
        service.update(updated_annotation).unwrap();
        let updated = service.document.clone();
        assert_eq!(updated.items[0].common().opacity, 0.5);

        service.set_z(id, 5).unwrap();
        let reordered = service.document.clone();
        assert_eq!(reordered.items[0].common().z, 5);
        service.remove(id).unwrap();
        let removed = service.document.clone();
        assert!(removed.items.is_empty());

        for snapshot in [&reordered, &updated, &added, &empty] {
            assert!(service.undo());
            assert_eq!(&service.document, snapshot);
        }
        assert!(!service.undo());
        for snapshot in [&added, &updated, &reordered, &removed] {
            assert!(service.redo());
            assert_eq!(&service.document, snapshot);
        }
        assert!(!service.redo());
    }

    #[test]
    fn failed_mutations_keep_existing_history_side_effects() {
        type Mutation = fn(&mut AnnotationService, Annotation) -> Result<(), AppError>;
        let cases: [(&str, Mutation); 4] = [
            ("标注 ID 已存在", |service, item| {
                service.add(item).map(|_| ())
            }),
            (
                "标注超出图像范围或内容无效",
                |service, mut item| {
                    let Annotation::Text(text) = &mut item else {
                        unreachable!();
                    };
                    text.anchor.x = -1.0;
                    service.update(item)
                },
            ),
            ("标注不存在", |service, _| service.remove(Uuid::nil())),
            ("标注不存在", |service, _| {
                service.set_z(Uuid::nil(), 5)
            }),
        ];

        for (message, mutate) in cases {
            for limit in [0, 2, 3] {
                let mut service = AnnotationService::new(AnnotationDocument::new(100, 100));
                let item = text_annotation();
                let id = service.add(item.clone()).unwrap();
                service.set_z(id, 2).unwrap();
                service.set_z(id, 3).unwrap();
                assert!(service.undo());
                service.undo.limit = limit;
                let document = service.document.clone();
                let undo = service.undo.undo.clone();
                let redo = service.undo.redo.clone();

                let error = mutate(&mut service, item).unwrap_err();
                assert!(matches!(&error, AppError::InvalidArg(detail) if detail == message));
                assert_eq!(error.to_string(), format!("参数无效：{message}"));
                assert_eq!(service.document, document);
                let expected_undo = match limit {
                    0 => &undo[..1], // No checkpoint was pushed, but failure still pops.
                    2 => &undo[1..], // Checkpoint evicts the oldest snapshot before failure.
                    _ => &undo[..],
                };
                assert_eq!(service.undo.undo, expected_undo);
                assert_eq!(service.undo.redo, if limit == 0 { &redo[..] } else { &[] });
            }
        }
    }
}
