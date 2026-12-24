//! Complete tus v1.0.0 Resumable Upload Engine with SHA-256 Checksums and Atomic Placement.
use crate::storage::StorageManager;
use axum::body::Body;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::sync::Mutex;

pub const TUS_RESUMABLE_VERSION: &str = "1.0.0";
pub const MAX_CHUNK_BYTES: u64 = 33_554_432; // 32 MiB max per PATCH chunk

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct SessionMeta {
    pub id: String,
    pub filename: String,
    pub sub: String,
    pub dest_path: PathBuf,
    pub total_length: u64,
    pub offset: u64,
    pub expected_sha256: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

pub struct TusEngine {
    pub storage: Arc<StorageManager>,
    pub locks: Mutex<HashMap<String, Arc<Mutex<()>>>>,
}

impl TusEngine {
    pub fn new(storage: Arc<StorageManager>) -> Self {
        Self {
            storage,
            locks: Mutex::new(HashMap::new()),
        }
    }

    pub async fn get_session_lock(&self, id: &str) -> Arc<Mutex<()>> {
        let mut locks = self.locks.lock().await;
        locks
            .entry(id.to_string())
            .or_insert_with(|| Arc::new(Mutex::new(())))
            .clone()
    }

    pub fn part_path(&self, id: &str) -> PathBuf {
        self.storage.incomplete_dir.join(format!("{id}.part"))
    }

    pub fn meta_path(&self, id: &str) -> PathBuf {
        self.storage.incomplete_dir.join(format!("{id}.json"))
    }

    pub fn load_meta(&self, id: &str) -> Option<SessionMeta> {
        let p = self.meta_path(id);
        if let Ok(bytes) = std::fs::read(&p) {
            serde_json::from_slice(&bytes).ok()
        } else {
            None
        }
    }

    pub fn save_meta(&self, meta: &SessionMeta) -> std::io::Result<()> {
        let p = self.meta_path(&meta.id);
        let tmp = self
            .storage
            .incomplete_dir
            .join(format!("{}.json.tmp", meta.id));
        let data = serde_json::to_vec_pretty(meta)?;
        std::fs::write(&tmp, data)?;
        std::fs::rename(tmp, p)
    }

    pub fn delete_session(&self, id: &str) {
        let _ = std::fs::remove_file(self.part_path(id));
        let _ = std::fs::remove_file(self.meta_path(id));
    }
}

fn parse_metadata_header(hdr: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    use base64::Engine;
    for part in hdr.split(',') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        if let Some((k, v)) = part.split_once(' ') {
            if let Ok(decoded) = base64::prelude::BASE64_STANDARD.decode(v.trim()) {
                if let Ok(val_str) = String::from_utf8(decoded) {
                    map.insert(k.trim().to_lowercase(), val_str);
                }
            }
        }
    }
    map
}

/// OPTIONS /files & OPTIONS /files/:id - tus Server Discovery
pub async fn options_discovery(headers: HeaderMap) -> Response {
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    let mut resp = StatusCode::NO_CONTENT.into_response();
    let h = resp.headers_mut();
    h.insert("Tus-Resumable", TUS_RESUMABLE_VERSION.parse().unwrap());
    h.insert("Tus-Version", TUS_RESUMABLE_VERSION.parse().unwrap());
    h.insert("Tus-Max-Size", "107374182400".parse().unwrap()); // 100 GB cap
    h.insert(
        "Tus-Extension",
        "creation,termination,checksum".parse().unwrap(),
    );
    h.insert("Tus-Checksum-Algorithm", "sha256".parse().unwrap());
    crate::auth::apply_cors_headers(h, origin);
    resp
}

/// POST /files - Create upload session
pub async fn post_creation(
    State(engine): State<Arc<TusEngine>>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Err(status) =
        crate::auth::authenticate_request(&headers, q.get("token").map(String::as_str))
    {
        let mut r = status.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let tus_res = headers.get("tus-resumable").and_then(|v| v.to_str().ok());
    if tus_res != Some(TUS_RESUMABLE_VERSION) {
        let mut r = (
            StatusCode::PRECONDITION_FAILED,
            "Unsupported Tus-Resumable version",
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let length: u64 = match headers
        .get("upload-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse().ok())
    {
        Some(l) if l > 0 => l,
        _ => {
            let mut r =
                (StatusCode::BAD_REQUEST, "Missing or invalid Upload-Length").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    };

    // Check disk space across all active sessions
    if let Err(e) = engine.storage.try_reserve_space(length) {
        let mut r = (StatusCode::INSUFFICIENT_STORAGE, e).into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let meta_str = headers
        .get("upload-metadata")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let meta_map = parse_metadata_header(meta_str);

    let raw_name = meta_map
        .get("filename")
        .cloned()
        .unwrap_or_else(|| "unnamed.bin".to_string());
    let clean_name = raw_name.replace(['/', '\\', '\0'], "_").trim().to_string();
    let filename = if clean_name.is_empty() {
        "unnamed.bin".to_string()
    } else {
        clean_name
    };

    let dir = meta_map.get("directory").cloned().unwrap_or_default();
    let relpath = meta_map
        .get("relpath")
        .or_else(|| meta_map.get("sub"))
        .cloned()
        .unwrap_or_default();
    let sub = if !dir.is_empty() && !relpath.is_empty() {
        format!("{dir}/{relpath}")
    } else if !dir.is_empty() {
        dir
    } else {
        relpath
    };
    let dest_dir = match engine.storage.resolve_rel_path(&sub) {
        Ok(p) => p,
        Err(_) => {
            engine.storage.release_reserved_space(length);
            let mut r = (StatusCode::BAD_REQUEST, "Invalid subfolder path").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    };

    let _ = std::fs::create_dir_all(&dest_dir);
    let dest_path = engine.storage.find_unique_destination(&dest_dir, &filename);

    // Generate random 16-byte hex upload id
    let id = format!(
        "{:x}_{}",
        rand::random::<u64>(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis()
    );
    let part_path = engine.part_path(&id);

    // Create empty .part file
    if let Err(e) = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&part_path)
    {
        engine.storage.release_reserved_space(length);
        let mut r = (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Cannot create temporary upload file: {e}"),
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let session = SessionMeta {
        id: id.clone(),
        filename,
        sub,
        dest_path,
        total_length: length,
        offset: 0,
        expected_sha256: meta_map.get("sha256").cloned(),
        created_at: now,
        updated_at: now,
    };

    if let Err(e) = engine.save_meta(&session) {
        engine.delete_session(&id);
        engine.storage.release_reserved_space(length);
        let mut r = (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to save metadata: {e}"),
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let mut resp = StatusCode::CREATED.into_response();
    let h = resp.headers_mut();
    h.insert("Tus-Resumable", TUS_RESUMABLE_VERSION.parse().unwrap());
    h.insert(header::LOCATION, format!("/files/{id}").parse().unwrap());
    h.insert("Upload-Offset", "0".parse().unwrap());
    crate::auth::apply_cors_headers(h, origin);
    resp
}

/// HEAD /files/:id - Query offset
pub async fn head_offset(
    State(engine): State<Arc<TusEngine>>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Err(status) =
        crate::auth::authenticate_request(&headers, q.get("token").map(String::as_str))
    {
        let mut r = status.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let Some(meta) = engine.load_meta(&id) else {
        let mut r = StatusCode::NOT_FOUND.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    };

    let real_offset = std::fs::metadata(engine.part_path(&id))
        .map(|m| m.len())
        .unwrap_or(meta.offset);

    let mut resp = StatusCode::OK.into_response();
    let h = resp.headers_mut();
    h.insert("Tus-Resumable", TUS_RESUMABLE_VERSION.parse().unwrap());
    h.insert("Upload-Offset", real_offset.to_string().parse().unwrap());
    h.insert(
        "Upload-Length",
        meta.total_length.to_string().parse().unwrap(),
    );
    h.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    crate::auth::apply_cors_headers(h, origin);
    resp
}

/// PATCH /files/:id - Stream next chunk
pub async fn patch_chunk(
    State(engine): State<Arc<TusEngine>>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
    body: Body,
) -> Response {
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Err(status) =
        crate::auth::authenticate_request(&headers, q.get("token").map(String::as_str))
    {
        let mut r = status.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let tus_res = headers.get("tus-resumable").and_then(|v| v.to_str().ok());
    if tus_res != Some(TUS_RESUMABLE_VERSION) {
        let mut r = (
            StatusCode::PRECONDITION_FAILED,
            "Unsupported Tus-Resumable version",
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !content_type.starts_with("application/offset+octet-stream") {
        let mut r = (
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "Content-Type must be application/offset+octet-stream",
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let patch_offset: u64 = match headers
        .get("upload-offset")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse().ok())
    {
        Some(o) => o,
        None => {
            let mut r =
                (StatusCode::BAD_REQUEST, "Missing or invalid Upload-Offset").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    };

    // Acquire per-upload Mutex to prevent concurrent write corruption
    let session_lock = engine.get_session_lock(&id).await;
    let _guard = session_lock.lock().await;

    let Some(mut meta) = engine.load_meta(&id) else {
        let mut r = StatusCode::NOT_FOUND.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    };

    // Verify offset against physical file size
    let part_path = engine.part_path(&id);
    let current_disk_offset = std::fs::metadata(&part_path)
        .map(|m| m.len())
        .unwrap_or(meta.offset);
    if patch_offset != current_disk_offset {
        let mut r = (
            StatusCode::CONFLICT,
            format!("Upload-Offset mismatch: expected {current_disk_offset}, got {patch_offset}"),
        )
            .into_response();
        r.headers_mut().insert(
            "Upload-Offset",
            current_disk_offset.to_string().parse().unwrap(),
        );
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    // Parse Upload-Checksum header if present
    let expected_chunk_sha = headers
        .get("upload-checksum")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| {
            if let Some(rest) = s.strip_prefix("sha256 ") {
                use base64::Engine;
                base64::prelude::BASE64_STANDARD.decode(rest.trim()).ok()
            } else {
                None
            }
        });

    let Ok(mut file) = tokio::fs::OpenOptions::new()
        .append(true)
        .open(&part_path)
        .await
    else {
        let mut r = (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Cannot open upload part file for writing",
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    };

    let mut stream = body.into_data_stream();
    let mut written: u64 = 0;
    let mut chunk_hasher = Sha256::new();

    while let Some(chunk_res) = stream.next().await {
        let chunk = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                let mut r = (
                    StatusCode::BAD_REQUEST,
                    format!("Connection interrupted during chunk: {e}"),
                )
                    .into_response();
                crate::auth::apply_cors_headers(r.headers_mut(), origin);
                return r;
            }
        };
        if written.saturating_add(chunk.len() as u64) > MAX_CHUNK_BYTES {
            let mut r = (
                StatusCode::PAYLOAD_TOO_LARGE,
                "Chunk exceeds MAX_CHUNK_BYTES limit",
            )
                .into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
        if patch_offset
            .saturating_add(written)
            .saturating_add(chunk.len() as u64)
            > meta.total_length
        {
            let mut r = (
                StatusCode::BAD_REQUEST,
                "Chunk exceeds declared Upload-Length",
            )
                .into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
        if expected_chunk_sha.is_some() {
            chunk_hasher.update(&chunk);
        }
        if let Err(e) = file.write_all(&chunk).await {
            let mut r = (
                StatusCode::INSUFFICIENT_STORAGE,
                format!("Write failed: {e}"),
            )
                .into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
        written += chunk.len() as u64;
    }

    // Flush and physically commit data to NVMe disk
    let _ = file.flush().await;
    let _ = file.sync_data().await;
    drop(file);

    // Verify chunk checksum if requested
    if let Some(expected_hash) = expected_chunk_sha {
        let computed = chunk_hasher.finalize();
        if computed[..] != expected_hash[..] {
            // Roll back the corrupted chunk!
            if let Ok(f) = std::fs::OpenOptions::new().write(true).open(&part_path) {
                let _ = f.set_len(patch_offset);
            }
            let mut r = (StatusCode::from_u16(460).unwrap(), "Checksum mismatch").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    }

    let new_offset = patch_offset + written;
    meta.offset = new_offset;
    meta.updated_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();

    // Check if upload is 100% complete
    if new_offset >= meta.total_length {
        // Optional whole-file sha256 check
        if let Some(ref expected_full_sha) = meta.expected_sha256 {
            if let Ok(mut f) = tokio::fs::File::open(&part_path).await {
                use tokio::io::AsyncReadExt;
                let mut hasher = Sha256::new();
                let mut buf = vec![0u8; 1024 * 1024]; // 1 MiB read buffer
                while let Ok(n) = f.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    hasher.update(&buf[..n]);
                }
                let computed = format!("{:x}", hasher.finalize());
                if computed.to_lowercase() != expected_full_sha.to_lowercase() {
                    let mut r = (
                        StatusCode::from_u16(460).unwrap(),
                        "Whole-file checksum mismatch",
                    )
                        .into_response();
                    crate::auth::apply_cors_headers(r.headers_mut(), origin);
                    return r;
                }
            }
        }

        // Atomically place file into target destination
        if let Some(parent) = meta.dest_path.parent() {
            let _ = tokio::fs::create_dir_all(parent).await;
        }
        if let Err(e) = tokio::fs::rename(&part_path, &meta.dest_path).await {
            let mut r = (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("Failed to finalize file: {e}"),
            )
                .into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }

        // Release space reservation & clean metadata
        engine.storage.release_reserved_space(meta.total_length);
        let _ = tokio::fs::remove_file(engine.meta_path(&id)).await;
        tracing::info!(
            "Successfully completed upload: {} ({} bytes)",
            meta.dest_path.display(),
            meta.total_length
        );
    } else {
        let _ = engine.save_meta(&meta);
    }

    let mut resp = StatusCode::NO_CONTENT.into_response();
    let h = resp.headers_mut();
    h.insert("Tus-Resumable", TUS_RESUMABLE_VERSION.parse().unwrap());
    h.insert("Upload-Offset", new_offset.to_string().parse().unwrap());
    crate::auth::apply_cors_headers(h, origin);
    resp
}

/// DELETE /files/:id - Cancel upload session
pub async fn delete_termination(
    State(engine): State<Arc<TusEngine>>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    if let Err(status) =
        crate::auth::authenticate_request(&headers, q.get("token").map(String::as_str))
    {
        let mut r = status.into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    if let Some(meta) = engine.load_meta(&id) {
        engine.storage.release_reserved_space(meta.total_length);
    }
    engine.delete_session(&id);

    let mut resp = StatusCode::NO_CONTENT.into_response();
    let h = resp.headers_mut();
    h.insert("Tus-Resumable", TUS_RESUMABLE_VERSION.parse().unwrap());
    crate::auth::apply_cors_headers(h, origin);
    resp
}
