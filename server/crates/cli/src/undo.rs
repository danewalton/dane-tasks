//! Remembers the items from the last capture so `rem undo` can delete them.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use dane_tasks_shared::{Item, ItemId};

/// One captured item as saved on disk. The title lets `rem undo` say what it removed.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Captured {
    pub(crate) id: ItemId,
    pub(crate) title: String,
}

impl From<&Item> for Captured {
    fn from(item: &Item) -> Self {
        Self {
            id: item.id.clone(),
            title: item.title.clone(),
        }
    }
}

/// Replaces the saved capture with `items`.
///
/// # Errors
///
/// Returns [`UndoFileError::Write`] if the file cannot be written.
pub(crate) fn save_to_disk(path: &Path, items: &[Captured]) -> Result<(), UndoFileError> {
    let write = || -> io::Result<()> {
        if let Some(dir) = path.parent() {
            fs::create_dir_all(dir)?;
        }
        let json = serde_json::to_vec(items).map_err(io::Error::other)?;
        fs::write(path, json)
    };
    write().map_err(|source| UndoFileError::Write {
        path: path.to_owned(),
        source,
    })
}

/// Reads the saved capture. Returns an empty list when nothing is saved.
///
/// # Errors
///
/// Returns [`UndoFileError::Read`] if the file exists but cannot be read or parsed.
pub(crate) fn load_from_disk(path: &Path) -> Result<Vec<Captured>, UndoFileError> {
    let read = || -> io::Result<Vec<Captured>> {
        let bytes = match fs::read(path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(error) => return Err(error),
        };
        serde_json::from_slice(&bytes).map_err(io::Error::other)
    };
    read().map_err(|source| UndoFileError::Read {
        path: path.to_owned(),
        source,
    })
}

/// Forgets the saved capture so a second `rem undo` does nothing.
///
/// # Errors
///
/// Returns [`UndoFileError::Write`] if the file exists but cannot be deleted.
pub(crate) fn clear_on_disk(path: &Path) -> Result<(), UndoFileError> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(UndoFileError::Write {
            path: path.to_owned(),
            source: error,
        }),
        _ => Ok(()),
    }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum UndoFileError {
    #[error("cannot read the last capture from {}", path.display())]
    Read {
        path: PathBuf,
        #[source]
        source: io::Error,
    },

    #[error("cannot save the last capture to {}", path.display())]
    Write {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
}
