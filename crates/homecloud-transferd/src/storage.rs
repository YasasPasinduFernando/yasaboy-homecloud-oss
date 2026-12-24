//! Storage safety, path sanitization, disk space reservation and collision handling.
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

pub struct StorageManager {
    pub root: PathBuf,
    pub incomplete_dir: PathBuf,
    pub reserved_bytes: Arc<AtomicU64>,
}

impl StorageManager {
    pub fn new(root_dir: impl Into<PathBuf>) -> Self {
        let root = root_dir.into();
        let incomplete_dir = root.join(".incomplete");
        let _ = std::fs::create_dir_all(&incomplete_dir);
        Self {
            root,
            incomplete_dir,
            reserved_bytes: Arc::new(AtomicU64::new(0)),
        }
    }

    /// Resolves and canonicalizes a relative subpath inside the shared transfer root.
    /// Strictly rejects path traversals (`..`), absolute paths, null bytes,
    /// or symlinks pointing outside the root.
    pub fn resolve_rel_path(&self, rel_path: &str) -> Result<PathBuf, &'static str> {
        if rel_path.contains('\0') {
            return Err("Path contains null byte");
        }
        let mut target = self.root.clone();
        for comp in Path::new(rel_path).components() {
            match comp {
                Component::Normal(c) => target.push(c),
                Component::CurDir => {}
                _ => return Err("Invalid path component"),
            }
        }
        // If target already exists, verify canonical path starts with root
        if target.exists() {
            let canon = target
                .canonicalize()
                .map_err(|_| "Failed to resolve path")?;
            if !canon.starts_with(&self.root) {
                return Err("Path escapes transfer root");
            }
            Ok(canon)
        } else {
            // Check parent canonicalization if parent exists
            if let Some(parent) = target.parent() {
                if parent.exists() {
                    let canon_parent = parent
                        .canonicalize()
                        .map_err(|_| "Failed to resolve parent path")?;
                    if !canon_parent.starts_with(&self.root) {
                        return Err("Parent path escapes transfer root");
                    }
                }
            }
            Ok(target)
        }
    }

    /// Queries the filesystem free space on the transfer partition.
    pub fn get_available_bytes(&self) -> Result<u64, String> {
        use std::ffi::CString;
        let c_path =
            CString::new(self.root.to_string_lossy().as_bytes()).map_err(|e| e.to_string())?;
        unsafe {
            let mut stat: libc::statvfs = std::mem::zeroed();
            if libc::statvfs(c_path.as_ptr(), &mut stat) == 0 {
                let avail = (stat.f_bavail as u64) * (stat.f_frsize as u64);
                Ok(avail)
            } else {
                Err("statvfs call failed".to_string())
            }
        }
    }

    /// Queries the total filesystem capacity on the transfer partition.
    pub fn get_total_bytes(&self) -> Result<u64, String> {
        use std::ffi::CString;
        let c_path =
            CString::new(self.root.to_string_lossy().as_bytes()).map_err(|e| e.to_string())?;
        unsafe {
            let mut stat: libc::statvfs = std::mem::zeroed();
            if libc::statvfs(c_path.as_ptr(), &mut stat) == 0 {
                let total = (stat.f_blocks as u64) * (stat.f_frsize as u64);
                Ok(total)
            } else {
                Err("statvfs call failed".to_string())
            }
        }
    }

    /// Checks if sufficient free disk space exists to reserve `size_bytes` across
    /// all active upload sessions, preserving at least 1 GB of emergency disk space.
    pub fn try_reserve_space(&self, size_bytes: u64) -> Result<(), &'static str> {
        let avail = self
            .get_available_bytes()
            .map_err(|_| "Cannot determine disk space")?;
        let currently_reserved = self.reserved_bytes.load(Ordering::Relaxed);
        let safety_buffer: u64 = 1_073_741_824; // 1 GB reserve

        let total_needed = currently_reserved
            .saturating_add(size_bytes)
            .saturating_add(safety_buffer);
        if avail < total_needed {
            return Err("Insufficient disk storage space");
        }
        self.reserved_bytes.fetch_add(size_bytes, Ordering::Relaxed);
        Ok(())
    }

    pub fn release_reserved_space(&self, size_bytes: u64) {
        let mut cur = self.reserved_bytes.load(Ordering::Relaxed);
        while cur > 0 {
            let new_val = cur.saturating_sub(size_bytes);
            match self.reserved_bytes.compare_exchange_weak(
                cur,
                new_val,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => break,
                Err(actual) => cur = actual,
            }
        }
    }

    /// Generates a collision-free filename if a file with the same name exists:
    /// e.g. "archive.zip" -> "archive (1).zip" -> "archive (2).zip".
    pub fn find_unique_destination(&self, dest_dir: &Path, filename: &str) -> PathBuf {
        let base_path = dest_dir.join(filename);
        if !base_path.exists() {
            return base_path;
        }
        let p = Path::new(filename);
        let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or(filename);
        let ext = p
            .extension()
            .and_then(|s| s.to_str())
            .map(|e| format!(".{e}"))
            .unwrap_or_default();

        for i in 1..10000 {
            let candidate = dest_dir.join(format!("{stem} ({i}){ext}"));
            if !candidate.exists() {
                return candidate;
            }
        }
        dest_dir.join(format!(
            "{stem}_{}{ext}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis()
        ))
    }
}
