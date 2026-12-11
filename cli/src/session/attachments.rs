//! A draft's images: what the prompt box attached before it's sent. Each is a file in the daemon's state folder
//! (`attachments/<draft key>/<image id>`), listed in its draft's record in order; they go with the message pi gets
//! (its `images` field) and are removed with their draft. See "Drafts" in docs/design.md.

use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use base64::Engine;
use serde::{Deserialize, Serialize};

use super::DraftKey;

/// The largest image kept, in bytes (pi resizes what's large before the model sees it).
pub const IMAGE_LIMIT: usize = 20 * 1024 * 1024;
/// The most images a draft keeps.
pub const IMAGES_PER_DRAFT: usize = 10;

/// An image type pi takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ImageType {
    #[serde(rename = "image/png")]
    Png,
    #[serde(rename = "image/jpeg")]
    Jpeg,
    #[serde(rename = "image/gif")]
    Gif,
    #[serde(rename = "image/webp")]
    Webp,
}

impl ImageType {
    pub fn parse(mime_type: &str) -> Option<Self> {
        match mime_type {
            "image/png" => Some(ImageType::Png),
            "image/jpeg" => Some(ImageType::Jpeg),
            "image/gif" => Some(ImageType::Gif),
            "image/webp" => Some(ImageType::Webp),
            _ => None,
        }
    }

    pub fn mime_type(self) -> &'static str {
        match self {
            ImageType::Png => "image/png",
            ImageType::Jpeg => "image/jpeg",
            ImageType::Gif => "image/gif",
            ImageType::Webp => "image/webp",
        }
    }
}

/// An image's identity in its draft, which names its file: the client's id for it (so an attach sent again adds one
/// image), or one the daemon makes for images it attaches itself. Checked at the boundary: 1 to 64 characters of
/// letters, digits, `-`, and `_`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(transparent)]
pub struct ImageId(String);

impl<'de> Deserialize<'de> for ImageId {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = String::deserialize(deserializer)?;
        ImageId::parse(&value).ok_or_else(|| serde::de::Error::custom(format!("invalid image id {value:?}")))
    }
}

impl ImageId {
    pub fn parse(value: &str) -> Option<Self> {
        let valid = !value.is_empty()
            && value.len() <= 64
            && value.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
        valid.then(|| ImageId(value.to_string()))
    }

    /// A fresh id, for an image the daemon attaches itself.
    pub fn fresh() -> Self {
        ImageId(crate::agent::random_hex(16))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// One image of a draft, as its record lists it. `id` names its file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attachment {
    pub id: String,
    pub mime_type: ImageType,
    pub size: usize,
}

/// Why an image wasn't attached.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, thiserror::Error)]
#[serde(tag = "refusal", rename_all = "snake_case")]
pub enum AttachError {
    #[error("the image is {size} bytes; the limit is {limit}")]
    TooLarge { size: usize, limit: usize },
    #[error("a prompt takes at most {limit} images")]
    TooMany { limit: usize },
    #[error("{mime_type} isn't an image type the agent takes (PNG, JPEG, GIF, WebP)")]
    UnsupportedType { mime_type: String },
    #[error("the image's data isn't base64: {reason}")]
    Invalid { reason: String },
    #[error("no image {id} in this draft")]
    Unknown { id: String },
    #[error("{message}")]
    Io { message: String },
}

/// The images' folder in the daemon's state folder.
pub struct Store {
    root: PathBuf,
}

impl Store {
    pub fn new(state_dir: &Path) -> Self {
        Store {
            root: state_dir.join("attachments"),
        }
    }

    fn folder(&self, draft: &DraftKey) -> PathBuf {
        self.root.join(draft.as_str())
    }

    fn file(&self, draft: &DraftKey, id: &str) -> PathBuf {
        self.folder(draft).join(id)
    }

    /// Checks and writes one image (base64 `data` of `mime_type`) as `id`, for a draft that has `held` already: its
    /// listing.
    pub fn add(
        &self,
        draft: &DraftKey,
        id: &ImageId,
        held: usize,
        mime_type: &str,
        data: &str,
    ) -> Result<Attachment, AttachError> {
        let kind = ImageType::parse(mime_type).ok_or_else(|| AttachError::UnsupportedType {
            mime_type: mime_type.to_string(),
        })?;
        if held >= IMAGES_PER_DRAFT {
            return Err(AttachError::TooMany {
                limit: IMAGES_PER_DRAFT,
            });
        }
        // Checked before decoding: base64 is a third larger than its bytes.
        if data.len() / 4 * 3 > IMAGE_LIMIT + 3 {
            return Err(AttachError::TooLarge {
                size: data.len() / 4 * 3,
                limit: IMAGE_LIMIT,
            });
        }
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(data)
            .map_err(|e| AttachError::Invalid { reason: e.to_string() })?;
        if bytes.len() > IMAGE_LIMIT {
            return Err(AttachError::TooLarge {
                size: bytes.len(),
                limit: IMAGE_LIMIT,
            });
        }
        let id = id.as_str().to_string();
        let io = |e: std::io::Error| AttachError::Io { message: e.to_string() };
        let folder = self.folder(draft);
        std::fs::create_dir_all(&folder).map_err(io)?;
        let file = self.file(draft, &id);
        std::fs::write(&file, &bytes).map_err(io)?;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).map_err(io)?;
        Ok(Attachment {
            id,
            mime_type: kind,
            size: bytes.len(),
        })
    }

    /// One image's data, base64, as pi and the apps take it.
    pub fn read(&self, draft: &DraftKey, image: &Attachment) -> Result<String, AttachError> {
        let bytes = std::fs::read(self.file(draft, &image.id)).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                AttachError::Unknown { id: image.id.clone() }
            } else {
                AttachError::Io { message: e.to_string() }
            }
        })?;
        Ok(base64::engine::general_purpose::STANDARD.encode(bytes))
    }

    /// pi's `images` for a message: each as `{type: "image", data, mimeType}`.
    pub fn for_pi(&self, draft: &DraftKey, images: &[Attachment]) -> Result<Vec<serde_json::Value>, AttachError> {
        images
            .iter()
            .map(|image| {
                Ok(serde_json::json!({
                    "type": "image",
                    "data": self.read(draft, image)?,
                    "mimeType": image.mime_type.mime_type(),
                }))
            })
            .collect()
    }

    pub fn remove(&self, draft: &DraftKey, id: &str) {
        let _ = std::fs::remove_file(self.file(draft, id));
    }

    /// Removes a draft's images, all of them.
    pub fn remove_all(&self, draft: &DraftKey) {
        let _ = std::fs::remove_dir_all(self.folder(draft));
    }

    /// Removes the folders of drafts that aren't in `kept` (their draft went while the daemon was down), and the files
    /// a kept draft doesn't list.
    pub fn keep_only(&self, kept: &[(DraftKey, Vec<Attachment>)]) {
        let Ok(entries) = std::fs::read_dir(&self.root) else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            match kept.iter().find(|(key, _)| key.as_str() == name) {
                None => {
                    let _ = std::fs::remove_dir_all(entry.path());
                }
                Some((_, images)) => {
                    let Ok(files) = std::fs::read_dir(entry.path()) else {
                        continue;
                    };
                    for file in files.flatten() {
                        let id = file.file_name().to_string_lossy().into_owned();
                        if !images.iter().any(|image| image.id == id) {
                            let _ = std::fs::remove_file(file.path());
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png(size: usize) -> String {
        base64::engine::general_purpose::STANDARD.encode(vec![7u8; size])
    }

    #[test]
    fn images_are_kept_read_and_removed() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path());
        let key = DraftKey::parse("d1").unwrap();
        let image = store.add(&key, &ImageId::fresh(), 0, "image/png", &png(10)).unwrap();
        assert_eq!((image.mime_type, image.size), (ImageType::Png, 10));
        assert_eq!(store.read(&key, &image).unwrap(), png(10));
        let pi = store.for_pi(&key, std::slice::from_ref(&image)).unwrap();
        assert_eq!(pi[0]["mimeType"], "image/png");
        assert_eq!(pi[0]["type"], "image");
        store.remove(&key, &image.id);
        assert!(matches!(store.read(&key, &image), Err(AttachError::Unknown { .. })));
    }

    #[test]
    fn limits_and_types_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path());
        let key = DraftKey::parse("d1").unwrap();
        let id = ImageId::fresh();
        assert!(matches!(
            store.add(&key, &id, 0, "image/heic", &png(1)),
            Err(AttachError::UnsupportedType { .. })
        ));
        assert_eq!(
            store.add(&key, &id, IMAGES_PER_DRAFT, "image/png", &png(1)),
            Err(AttachError::TooMany {
                limit: IMAGES_PER_DRAFT
            })
        );
        assert!(matches!(
            store.add(&key, &id, 0, "image/png", &png(IMAGE_LIMIT + 1)),
            Err(AttachError::TooLarge { .. })
        ));
        assert!(matches!(
            store.add(&key, &id, 0, "image/png", "not base64!"),
            Err(AttachError::Invalid { .. })
        ));
    }

    #[test]
    fn image_ids_are_checked() {
        assert!(ImageId::parse("a1-B_2").is_some());
        for bad in ["", "a/b", "..", "a b", &"x".repeat(65)] {
            assert!(ImageId::parse(bad).is_none(), "{bad:?}");
        }
        assert!(serde_json::from_str::<ImageId>("\"../x\"").is_err());
    }

    #[test]
    fn orphans_go_at_start() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path());
        let kept = DraftKey::parse("kept").unwrap();
        let gone = DraftKey::parse("gone").unwrap();
        let listed = store.add(&kept, &ImageId::fresh(), 0, "image/png", &png(1)).unwrap();
        let unlisted = store.add(&kept, &ImageId::fresh(), 1, "image/png", &png(1)).unwrap();
        let orphan = store.add(&gone, &ImageId::fresh(), 0, "image/png", &png(1)).unwrap();
        store.keep_only(&[(kept.clone(), vec![listed.clone()])]);
        assert!(store.read(&kept, &listed).is_ok());
        assert!(store.read(&kept, &unlisted).is_err());
        assert!(store.read(&gone, &orphan).is_err());
    }
}
