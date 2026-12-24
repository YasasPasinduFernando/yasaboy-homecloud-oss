//! Yasaboy HomeCloud High-Speed Large LAN File Transfer Daemon (50 GB+ Resumable Engine)
mod auth;
mod download;
mod storage;
mod tus;

use axum::routing::{delete, get, head, options, patch, post};
use axum::Router;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::time::{sleep, Duration};

fn bind_addr() -> String {
    std::env::var("HOMECLOUD_TRANSFER_BIND").unwrap_or_else(|_| "127.0.0.1:6902".to_string())
}

fn transfer_root() -> PathBuf {
    if let Ok(p) = std::env::var("HOMECLOUD_TRANSFER_DIR") {
        if !p.trim().is_empty() {
            return PathBuf::from(p);
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join("HomeCloud-Transfer");
    }
    PathBuf::from("/var/lib/homecloud/transfers")
}

pub fn build_app(
    tus_engine: Arc<tus::TusEngine>,
    download_mgr: Arc<download::DownloadManager>,
) -> Router {
    Router::new()
        // tus v1.0.0 creation & options
        .route("/files", options(tus::options_discovery))
        .route("/files", post(tus::post_creation))
        .with_state(tus_engine.clone())
        // tus v1.0.0 offset, patch, delete
        .route("/files/{id}", options(tus::options_discovery))
        .route("/files/{id}", head(tus::head_offset))
        .route("/files/{id}", patch(tus::patch_chunk))
        .route("/files/{id}", delete(tus::delete_termination))
        .with_state(tus_engine)
        // Resumable downloads & storage
        .route("/files/download", options(tus::options_discovery))
        .route("/files/download", get(download::download_file))
        .route("/files/download-tar", options(tus::options_discovery))
        .route("/files/download-tar", get(download::download_tar_stream))
        .route("/files/storage", options(tus::options_discovery))
        .route("/files/storage", get(download::storage_status))
        .route("/files/token", options(tus::options_discovery))
        .route("/files/token", get(auth::get_token))
        .with_state(download_mgr)
        // Health check
        .route(
            "/health",
            get(|| async { "OK - HomeCloud Transfer Daemon v1.2.0" }),
        )
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::fmt()
        .with_env_filter("info,homecloud_transferd=debug")
        .init();

    tracing::info!("Starting HomeCloud Large LAN Transfer Daemon (v1.2.0)...");

    let root_path = transfer_root();
    std::fs::create_dir_all(&root_path)?;

    let storage = Arc::new(storage::StorageManager::new(&root_path));
    let tus_engine = Arc::new(tus::TusEngine::new(storage.clone()));
    let download_mgr = Arc::new(download::DownloadManager::new(storage.clone()));

    // Background Garbage Collection loop for expired incomplete uploads (> 24h)
    let gc_storage = storage.clone();
    let gc_engine = tus_engine.clone();
    tokio::spawn(async move {
        loop {
            sleep(Duration::from_secs(3600)).await; // every hour
            tracing::info!("[transferd-gc] Running expired upload cleanup check...");
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            if let Ok(entries) = std::fs::read_dir(&gc_storage.incomplete_dir) {
                for e in entries.flatten() {
                    let p = e.path();
                    if p.extension().and_then(|s| s.to_str()) == Some("json") {
                        if let Ok(content) = std::fs::read(&p) {
                            if let Ok(meta) = serde_json::from_slice::<tus::SessionMeta>(&content) {
                                // If no activity for > 24h (86400s), purge
                                if now.saturating_sub(meta.updated_at) > 86400 {
                                    tracing::warn!("[transferd-gc] Purging stale incomplete upload: {} (id: {})", meta.filename, meta.id);
                                    gc_storage.release_reserved_space(meta.total_length);
                                    gc_engine.delete_session(&meta.id);
                                }
                            }
                        }
                    }
                }
            }
        }
    });

    let app = build_app(tus_engine, download_mgr);

    let addr: SocketAddr = bind_addr().parse()?;
    tracing::info!("Listening on internal address http://{}", addr);

    let listener = tokio::net::TcpListener::bind(addr).await?;
    axum::serve(listener, app).await?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::{header, Request, StatusCode};
    use base64::Engine;
    use sha2::{Digest, Sha256};
    use std::sync::Once;
    use tower::ServiceExt;

    static ENV_INIT: Once = Once::new();

    fn setup_test_env() -> PathBuf {
        let base =
            std::env::temp_dir().join(format!("homecloud_transferd_test_{}", std::process::id()));
        let conf_dir = base.join("config");
        let xfer_dir = base.join("transfers");
        std::fs::create_dir_all(&conf_dir).unwrap();
        std::fs::create_dir_all(&xfer_dir).unwrap();
        ENV_INIT.call_once(|| {
            std::env::set_var("HOMECLOUD_CONFIG_DIR", &conf_dir);
            std::env::set_var("HOMECLOUD_AUTH_USER", "homecloud");
            std::env::set_var("VOXL_PASSWORD", "test-pass-123");
            std::env::set_var("HOMECLOUD_WAN_HOST", "wan.example.com");
            std::env::set_var("HOMECLOUD_LAN_HOST", "lan.example.com");
        });
        xfer_dir
    }

    fn test_app() -> (Router, Arc<storage::StorageManager>) {
        let xfer_dir = setup_test_env();
        let storage = Arc::new(storage::StorageManager::new(&xfer_dir));
        let tus_engine = Arc::new(tus::TusEngine::new(storage.clone()));
        let download_mgr = Arc::new(download::DownloadManager::new(storage.clone()));
        (build_app(tus_engine, download_mgr), storage)
    }

    #[tokio::test]
    async fn health_check_returns_ok() {
        let (app, _) = test_app();
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn secret_file_created_with_0600_permissions() {
        let _ = setup_test_env();
        let secret = auth::get_or_create_secret();
        assert!(!secret.is_empty());
        let secret_path =
            PathBuf::from(std::env::var("HOMECLOUD_CONFIG_DIR").unwrap()).join("transfer.secret");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&secret_path)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[tokio::test]
    async fn authentication_and_authorization_guards() {
        let (app, _) = test_app();

        // 1. Unauthenticated request rejected
        let r1 = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/files")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r1.status(), StatusCode::UNAUTHORIZED);

        // 2. Spoofed internal header with X-Forwarded-For rejected
        let r2 = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/files/token")
                    .header("x-homecloud-internal", "homecloud-internal-v1")
                    .header("x-forwarded-for", "203.0.113.10")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r2.status(), StatusCode::UNAUTHORIZED);

        // 3. Valid Basic Auth mints token
        let creds = base64::prelude::BASE64_STANDARD.encode("homecloud:test-pass-123");
        let r3 = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/files/token")
                    .header(header::AUTHORIZATION, format!("Basic {creds}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r3.status(), StatusCode::OK);

        // 4. CF-Ray or WAN Host rejected with 403 even with valid token
        let token = auth::create_transfer_token("homecloud", 60);
        assert!(auth::verify_transfer_token(&token));
        assert!(!auth::verify_transfer_token("invalid.token"));

        let r4 = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/files/storage")
                    .header("x-homecloud-transfer-token", &token)
                    .header("cf-ray", "abc123")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r4.status(), StatusCode::FORBIDDEN);

        let r5 = app
            .oneshot(
                Request::builder()
                    .uri("/files/storage")
                    .header("x-homecloud-transfer-token", &token)
                    .header(header::HOST, "wan.example.com")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r5.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn cors_origin_validation() {
        let (app, _) = test_app();

        // Allowed LAN IP origin
        let r1 = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("OPTIONS")
                    .uri("/files")
                    .header(header::ORIGIN, "https://192.168.1.100:6081")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            r1.headers()
                .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
                .unwrap(),
            "https://192.168.1.100:6081"
        );

        // Untrusted external origin -> Access-Control-Allow-Origin omitted
        let r2 = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("OPTIONS")
                    .uri("/files")
                    .header(header::ORIGIN, "https://evil.example.org")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert!(r2
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
            .is_none());
        assert!(r2
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_CREDENTIALS)
            .is_none());

        // WAN host origin -> Access-Control-Allow-Origin omitted
        let r3 = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("OPTIONS")
                    .uri("/files")
                    .header(header::ORIGIN, "https://wan.example.com")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert!(r3
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
            .is_none());

        // Missing Origin -> Access-Control-Allow-Origin omitted
        let r4 = app
            .oneshot(
                Request::builder()
                    .method("OPTIONS")
                    .uri("/files")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert!(r4
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
            .is_none());
    }

    #[tokio::test]
    async fn path_traversal_prevention() {
        let (app, storage) = test_app();
        assert!(storage.resolve_rel_path("../etc/passwd").is_err());
        assert!(storage.resolve_rel_path("/etc/passwd").is_err());
        assert!(storage.resolve_rel_path("bad\0name").is_err());

        let token = auth::create_transfer_token("homecloud", 60);
        let r1 = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/files/download?path=../../etc/passwd")
                    .header("x-homecloud-transfer-token", &token)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r1.status(), StatusCode::NOT_FOUND);

        let r2 = app
            .oneshot(
                Request::builder()
                    .uri("/files/download-tar?path=../../etc")
                    .header("x-homecloud-transfer-token", &token)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r2.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn tus_resumable_upload_and_range_download_and_limits() {
        let (app, _) = test_app();
        let token = auth::create_transfer_token("homecloud", 60);

        // 1. Missing Tus-Resumable -> 412
        let r_bad_ver = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/files")
                    .header("x-homecloud-transfer-token", &token)
                    .header("upload-length", "11")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_bad_ver.status(), StatusCode::PRECONDITION_FAILED);

        // 2. Zero length -> 400
        let r_zero = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/files")
                    .header("x-homecloud-transfer-token", &token)
                    .header("tus-resumable", "1.0.0")
                    .header("upload-length", "0")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_zero.status(), StatusCode::BAD_REQUEST);

        // 3. Exceeds disk space -> 507
        let r_oom = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/files")
                    .header("x-homecloud-transfer-token", &token)
                    .header("tus-resumable", "1.0.0")
                    .header("upload-length", u64::MAX.to_string())
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_oom.status(), StatusCode::INSUFFICIENT_STORAGE);

        // 4. Create valid upload session
        let payload = b"hello world";
        let fname_b64 = base64::prelude::BASE64_STANDARD.encode("unit_test_file.txt");
        let r_create = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/files")
                    .header("x-homecloud-transfer-token", &token)
                    .header("tus-resumable", "1.0.0")
                    .header("upload-length", payload.len().to_string())
                    .header("upload-metadata", format!("filename {fname_b64}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_create.status(), StatusCode::CREATED);
        let loc = r_create
            .headers()
            .get(header::LOCATION)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();

        // 5. Wrong offset on PATCH -> 409 Conflict
        let r_conflict = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("PATCH")
                    .uri(&loc)
                    .header("x-homecloud-transfer-token", &token)
                    .header("tus-resumable", "1.0.0")
                    .header(header::CONTENT_TYPE, "application/offset+octet-stream")
                    .header("upload-offset", "5")
                    .body(Body::from(&payload[..]))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_conflict.status(), StatusCode::CONFLICT);

        // 6. Valid PATCH with SHA-256 checksum -> 204 No Content
        let digest = Sha256::digest(payload);
        let sum_b64 = base64::prelude::BASE64_STANDARD.encode(digest);
        let r_patch = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("PATCH")
                    .uri(&loc)
                    .header("x-homecloud-transfer-token", &token)
                    .header("tus-resumable", "1.0.0")
                    .header(header::CONTENT_TYPE, "application/offset+octet-stream")
                    .header("upload-offset", "0")
                    .header("upload-checksum", format!("sha256 {sum_b64}"))
                    .body(Body::from(&payload[..]))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_patch.status(), StatusCode::NO_CONTENT);
        assert_eq!(r_patch.headers().get("upload-offset").unwrap(), "11");

        // 7. Range download of uploaded file -> 206 Partial Content
        let r_dl = app
            .oneshot(
                Request::builder()
                    .uri("/files/download?path=unit_test_file.txt")
                    .header("x-homecloud-transfer-token", &token)
                    .header(header::RANGE, "bytes=0-4")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(r_dl.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            r_dl.headers().get(header::CONTENT_RANGE).unwrap(),
            "bytes 0-4/11"
        );
    }
}
