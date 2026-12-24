//! Resumable HTTP Range Downloads, On-the-fly TAR Folder Streaming, and Storage Status.
use crate::storage::StorageManager;
use axum::body::Body;
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncSeekExt};

pub struct DownloadManager {
    pub storage: Arc<StorageManager>,
}

impl DownloadManager {
    pub fn new(storage: Arc<StorageManager>) -> Self {
        Self { storage }
    }
}

/// GET /files/download?path={rel} - Resumable HTTP Range Download
pub async fn download_file(
    State(mgr): State<Arc<DownloadManager>>,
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

    let rel_path = q.get("path").map(String::as_str).unwrap_or("");
    let full_path = match mgr.storage.resolve_rel_path(rel_path) {
        Ok(p) => p,
        Err(_) => {
            let mut r = (StatusCode::NOT_FOUND, "Path not found").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    };

    if !full_path.is_file() {
        let mut r = (StatusCode::BAD_REQUEST, "Target is not a regular file").into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let Ok(md) = tokio::fs::metadata(&full_path).await else {
        let mut r = (StatusCode::NOT_FOUND, "Cannot read file metadata").into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    };
    let total_size = md.len();
    let filename = full_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("download.bin");

    // Check for HTTP Range header: e.g. "bytes=1048576-" or "bytes=0-1048575"
    let range_hdr = headers.get(header::RANGE).and_then(|v| v.to_str().ok());
    let parsed_range = parse_range_header(range_hdr, total_size);

    let (start_offset, end_offset, is_partial) = match parsed_range {
        Some((start, end)) => (start, end, true),
        None => (0, total_size.saturating_sub(1), false),
    };

    if start_offset > end_offset || start_offset >= total_size {
        let mut r = StatusCode::RANGE_NOT_SATISFIABLE.into_response();
        r.headers_mut().insert(
            header::CONTENT_RANGE,
            format!("bytes */{total_size}").parse().unwrap(),
        );
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let content_len = end_offset - start_offset + 1;
    let Ok(mut file) = tokio::fs::File::open(&full_path).await else {
        let mut r = (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Cannot open file for reading",
        )
            .into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    };

    if start_offset > 0 {
        if let Err(e) = file.seek(std::io::SeekFrom::Start(start_offset)).await {
            let mut r = (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("Seek failed: {e}"),
            )
                .into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    }

    // Stream bounded chunks (256 KB)
    let remaining = content_len;
    let stream =
        futures_util::stream::unfold((file, remaining), move |(mut f, mut rem)| async move {
            if rem == 0 {
                return None;
            }
            let chunk_size = std::cmp::min(rem, 262_144) as usize; // 256 KiB
            let mut buf = vec![0u8; chunk_size];
            match f.read_exact(&mut buf).await {
                Ok(n) if n > 0 => {
                    rem -= n as u64;
                    Some((Ok::<_, std::io::Error>(bytes::Bytes::from(buf)), (f, rem)))
                }
                _ => None,
            }
        });

    let status = if is_partial {
        StatusCode::PARTIAL_CONTENT
    } else {
        StatusCode::OK
    };
    let mut resp = (status, Body::from_stream(stream)).into_response();
    let h = resp.headers_mut();
    h.insert(header::ACCEPT_RANGES, "bytes".parse().unwrap());
    h.insert(
        header::CONTENT_LENGTH,
        content_len.to_string().parse().unwrap(),
    );
    h.insert(
        header::CONTENT_TYPE,
        "application/octet-stream".parse().unwrap(),
    );
    h.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());

    if is_partial {
        h.insert(
            header::CONTENT_RANGE,
            format!("bytes {start_offset}-{end_offset}/{total_size}")
                .parse()
                .unwrap(),
        );
    }

    set_attachment_disposition(h, filename);
    crate::auth::apply_cors_headers(h, origin);
    resp
}

fn parse_range_header(hdr: Option<&str>, total_size: u64) -> Option<(u64, u64)> {
    let hdr = hdr?.trim();
    let bytes_str = hdr.strip_prefix("bytes=")?;
    let (start_str, end_str) = bytes_str.split_once('-')?;
    let start = if start_str.is_empty() {
        let suffix_len: u64 = end_str.parse().ok()?;
        total_size.saturating_sub(suffix_len)
    } else {
        start_str.parse().ok()?
    };
    let end = if end_str.is_empty() {
        total_size.saturating_sub(1)
    } else {
        std::cmp::min(end_str.parse().ok()?, total_size.saturating_sub(1))
    };
    Some((start, end))
}

fn set_attachment_disposition(h: &mut HeaderMap, filename: &str) {
    let ascii: String = filename
        .chars()
        .map(|c| {
            if c.is_ascii_graphic() && c != '"' && c != '\\' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let pct_encoded = urlencoding::encode(filename);
    let val = format!("attachment; filename=\"{ascii}\"; filename*=UTF-8''{pct_encoded}");
    if let Ok(hv) = val.parse() {
        h.insert(header::CONTENT_DISPOSITION, hv);
    }
}

/// GET /files/download-tar?path={rel} - Stream on-the-fly uncompressed TAR
pub async fn download_tar_stream(
    State(mgr): State<Arc<DownloadManager>>,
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

    let rel_path = q.get("path").map(String::as_str).unwrap_or("");
    let full_path = match mgr.storage.resolve_rel_path(rel_path) {
        Ok(p) => p,
        Err(_) => {
            let mut r = (StatusCode::NOT_FOUND, "Path not found").into_response();
            crate::auth::apply_cors_headers(r.headers_mut(), origin);
            return r;
        }
    };

    if !full_path.is_dir() {
        let mut r = (StatusCode::BAD_REQUEST, "Target is not a directory").into_response();
        crate::auth::apply_cors_headers(r.headers_mut(), origin);
        return r;
    }

    let folder_name = full_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("folder");
    let (tx, rx) = tokio::sync::mpsc::channel::<std::io::Result<bytes::Bytes>>(8);

    let src_dir = full_path.clone();
    let top_prefix = folder_name.to_string();

    tokio::task::spawn_blocking(move || {
        let mut writer = TarStreamWriter { tx };
        if let Err(e) = write_tar_recursive(&src_dir, &top_prefix, &mut writer) {
            tracing::warn!("Error generating TAR stream: {e}");
        }
        let _ = writer.write_end_of_archive();
    });

    let stream = futures_util::stream::unfold(rx, |mut rx| async move {
        rx.recv().await.map(|item| (item, rx))
    });

    let mut resp = (StatusCode::OK, Body::from_stream(stream)).into_response();
    let h = resp.headers_mut();
    h.insert(header::CONTENT_TYPE, "application/x-tar".parse().unwrap());
    h.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    set_attachment_disposition(h, &format!("{folder_name}.tar"));
    crate::auth::apply_cors_headers(h, origin);
    resp
}

struct TarStreamWriter {
    tx: tokio::sync::mpsc::Sender<std::io::Result<bytes::Bytes>>,
}

impl TarStreamWriter {
    fn write_chunk(&mut self, data: &[u8]) -> std::io::Result<()> {
        let b = bytes::Bytes::copy_from_slice(data);
        self.tx
            .blocking_send(Ok(b))
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::BrokenPipe, "Stream broken"))
    }

    fn write_end_of_archive(&mut self) -> std::io::Result<()> {
        let zeros = [0u8; 1024];
        self.write_chunk(&zeros)
    }
}

fn write_tar_recursive(
    dir: &Path,
    prefix: &str,
    writer: &mut TarStreamWriter,
) -> std::io::Result<()> {
    let entries = std::fs::read_dir(dir)?;
    for e in entries {
        let e = e?;
        let p = e.path();
        let name = e.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let rel_name = format!("{prefix}/{name}");
        let ft = e.file_type()?;
        if ft.is_dir() {
            write_tar_header(&rel_name, 0, 0o40755, b'5', writer)?;
            write_tar_recursive(&p, &rel_name, writer)?;
        } else if ft.is_file() {
            let md = e.metadata()?;
            let size = md.len();
            write_tar_header(&rel_name, size, 0o100644, b'0', writer)?;
            let mut f = std::fs::File::open(&p)?;
            use std::io::Read;
            let mut buf = [0u8; 65536];
            let mut sent: u64 = 0;
            while sent < size {
                let to_read = std::cmp::min(buf.len() as u64, size - sent) as usize;
                let n = f.read(&mut buf[..to_read])?;
                if n == 0 {
                    break;
                }
                writer.write_chunk(&buf[..n])?;
                sent += n as u64;
            }
            // Pad to 512-byte boundary
            let pad = (512 - (size % 512)) % 512;
            if pad > 0 {
                let zeros = [0u8; 512];
                writer.write_chunk(&zeros[..pad as usize])?;
            }
        }
    }
    Ok(())
}

fn write_tar_header(
    name: &str,
    size: u64,
    mode: u32,
    typeflag: u8,
    writer: &mut TarStreamWriter,
) -> std::io::Result<()> {
    let mut header = [0u8; 512];
    let name_bytes = name.as_bytes();
    let name_len = std::cmp::min(name_bytes.len(), 100);
    header[..name_len].copy_from_slice(&name_bytes[..name_len]);

    // Mode (8 bytes octal)
    let mode_str = format!("{mode:07o}\0");
    header[100..108].copy_from_slice(mode_str.as_bytes());

    // UID, GID (1000)
    header[108..116].copy_from_slice(b"0001750\0");
    header[116..124].copy_from_slice(b"0001750\0");

    // Size (12 bytes octal)
    let size_str = format!("{size:011o}\0");
    header[124..136].copy_from_slice(size_str.as_bytes());

    // Mtime (12 bytes octal)
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let mtime_str = format!("{now:011o}\0");
    header[136..148].copy_from_slice(mtime_str.as_bytes());

    // Checksum placeholder (8 spaces)
    header[148..156].copy_from_slice(b"        ");

    // Typeflag
    header[156] = typeflag;

    // Magic: "ustar\0", version: "00"
    header[257..263].copy_from_slice(b"ustar\0");
    header[263..265].copy_from_slice(b"00");

    // Calculate checksum
    let mut sum: u32 = 0;
    for b in &header {
        sum += *b as u32;
    }
    let chk_str = format!("{sum:06o}\0 ");
    header[148..156].copy_from_slice(chk_str.as_bytes());

    writer.write_chunk(&header)
}

/// GET /files/storage - Query storage status
pub async fn storage_status(
    State(mgr): State<Arc<DownloadManager>>,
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

    let available = mgr.storage.get_available_bytes().unwrap_or(0);
    let total = mgr.storage.get_total_bytes().unwrap_or(0);
    let reserved = mgr
        .storage
        .reserved_bytes
        .load(std::sync::atomic::Ordering::Relaxed);

    let body = serde_json::json!({
        "status": "ok",
        "available_bytes": available,
        "total_bytes": total,
        "reserved_bytes": reserved,
        "effective_free_bytes": available.saturating_sub(reserved),
        "root": mgr.storage.root.to_string_lossy(),
        "tus_version": "1.0.0"
    });

    let mut resp = (
        [(header::CONTENT_TYPE, "application/json")],
        body.to_string(),
    )
        .into_response();
    crate::auth::apply_cors_headers(resp.headers_mut(), origin);
    resp
}

mod urlencoding {
    pub fn encode(s: &str) -> String {
        let mut out = String::new();
        for b in s.bytes() {
            if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.' || b == b'~' {
                out.push(b as char);
            } else {
                out.push_str(&format!("%{b:02X}"));
            }
        }
        out
    }
}
