//! Errors the app distinguishes. Each variant maps to one message in the UI;
//! anything without a user-meaningful cause is `Other` and shows its detail
//! only under "显示详细信息".
use serde::Serialize;

#[derive(Debug, Serialize)]
#[serde(tag = "kind", content = "detail", rename_all = "snake_case")]
pub enum ArcError {
    /// Archive is encrypted and no password was given.
    NeedPassword,
    WrongPassword,
    /// The file ends before the archive does (typically an unfinished download).
    Truncated(String),
    /// A volume of a multi-volume set is not next to the others.
    MissingVolume(String),
    /// Not an archive this app can read.
    Unsupported(String),
    /// An entry would be written outside the destination folder.
    UnsafePath(String),
    /// Two entries map to the same file name after fixing names for Windows.
    NameCollision(String),
    DiskFull,
    Cancelled,
    /// A file's stored data is damaged: it cannot be decoded or does not
    /// match its checksum or size. Told apart from `Other` only here, where
    /// an extraction may go on without the file.
    #[serde(rename = "other")]
    Damaged(String),
    Other(String),
}

impl ArcError {
    /// Whether this is about one file's data, not about reading the
    /// archive from disk or writing to it.
    pub fn is_damage(&self) -> bool {
        matches!(self, ArcError::Damaged(_) | ArcError::Truncated(_))
    }

    pub fn other(e: impl std::fmt::Display) -> Self {
        ArcError::Other(e.to_string())
    }
}

impl From<std::io::Error> for ArcError {
    fn from(e: std::io::Error) -> Self {
        // ENOSPC is the one I/O failure with its own message.
        if e.raw_os_error() == Some(libc::ENOSPC) {
            ArcError::DiskFull
        } else {
            ArcError::Other(e.to_string())
        }
    }
}

impl From<zip::result::ZipError> for ArcError {
    fn from(e: zip::result::ZipError) -> Self {
        use zip::result::ZipError as Z;
        match e {
            Z::InvalidPassword => ArcError::WrongPassword,
            Z::Io(io) if io.kind() == std::io::ErrorKind::UnexpectedEof => {
                ArcError::Truncated(io.to_string())
            }
            Z::Io(io) => io.into(),
            Z::InvalidArchive(m) => ArcError::Damaged(m.to_string()),
            other => ArcError::Other(other.to_string()),
        }
    }
}

pub type Result<T> = std::result::Result<T, ArcError>;
