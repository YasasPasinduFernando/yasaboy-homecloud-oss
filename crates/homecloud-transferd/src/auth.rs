//! Authentication, Token verification, and CORS for HomeCloud Transfer Daemon.
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

static SECRET_KEY: OnceLock<String> = OnceLock::new();

fn config_dir() -> std::path::PathBuf {
    if let Ok(p) = std::env::var("HOMECLOUD_CONFIG_DIR") {
        if !p.trim().is_empty() {
            return std::path::PathBuf::from(p);
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        return std::path::PathBuf::from(home)
            .join(".config")
            .join("homecloud");
    }
    std::path::PathBuf::from("/etc/homecloud")
}

fn auth_user() -> String {
    std::env::var("HOMECLOUD_AUTH_USER").unwrap_or_else(|_| "homecloud".to_string())
}

fn wan_host() -> Option<String> {
    std::env::var("HOMECLOUD_WAN_HOST")
        .ok()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
}

pub fn get_or_create_secret() -> &'static str {
    SECRET_KEY.get_or_init(|| {
        let conf_dir = config_dir();
        let secret_file = conf_dir.join("transfer.secret");
        if let Ok(s) = std::fs::read_to_string(&secret_file) {
            let trimmed = s.trim().to_string();
            if !trimmed.is_empty() {
                return trimmed;
            }
        }
        let _ = std::fs::create_dir_all(&conf_dir);
        let rand_bytes: [u8; 32] = rand_bytes_simple();
        let hex = rand_bytes
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        let _ = std::fs::write(&secret_file, &hex);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&secret_file, std::fs::Permissions::from_mode(0o600));
        }
        hex
    })
}

fn rand_bytes_simple() -> [u8; 32] {
    let mut b = [0u8; 32];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        use std::io::Read;
        let _ = f.read_exact(&mut b);
    } else {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let h = Sha256::digest(now.to_le_bytes());
        b.copy_from_slice(&h);
    }
    b
}

pub fn create_transfer_token(username: &str, valid_duration_secs: u64) -> String {
    let secret = get_or_create_secret();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let exp = now + valid_duration_secs;
    let payload = format!("{username}:{exp}");
    let mut hasher = Sha256::new();
    hasher.update(secret.as_bytes());
    hasher.update(b":");
    hasher.update(payload.as_bytes());
    let sig = format!("{:x}", hasher.finalize());
    let combined = format!("{payload}:{sig}");
    use base64::Engine;
    base64::prelude::BASE64_URL_SAFE_NO_PAD.encode(combined.as_bytes())
}

pub fn verify_transfer_token(token: &str) -> bool {
    use base64::Engine;
    let Ok(decoded_bytes) = base64::prelude::BASE64_URL_SAFE_NO_PAD.decode(token.trim()) else {
        return false;
    };
    let Ok(decoded_str) = String::from_utf8(decoded_bytes) else {
        return false;
    };
    let parts: Vec<&str> = decoded_str.split(':').collect();
    if parts.len() != 3 {
        return false;
    }
    let (username, exp_str, sig) = (parts[0], parts[1], parts[2]);
    let Ok(exp) = exp_str.parse::<u64>() else {
        return false;
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    if exp < now {
        return false;
    }
    let secret = get_or_create_secret();
    let payload = format!("{username}:{exp}");
    let mut hasher = Sha256::new();
    hasher.update(secret.as_bytes());
    hasher.update(b":");
    hasher.update(payload.as_bytes());
    let expected_sig = format!("{:x}", hasher.finalize());
    sig == expected_sig
}

fn verify_basic_auth(auth_header: &str) -> bool {
    let Some(b64) = auth_header.strip_prefix("Basic ") else {
        return false;
    };
    use base64::Engine;
    let Ok(decoded) = base64::prelude::BASE64_STANDARD.decode(b64.trim()) else {
        return false;
    };
    let Ok(creds) = String::from_utf8(decoded) else {
        return false;
    };
    let Some((user, pass)) = creds.split_once(':') else {
        return false;
    };

    // Check against htpasswd
    if let Ok(content) = std::fs::read_to_string("/etc/novnc/htpasswd") {
        for line in content.lines() {
            let line = line.trim();
            if line.starts_with('#') || line.is_empty() {
                continue;
            }
            if let Some((u, hash)) = line.split_once(':') {
                if u == user {
                    // Check APR1 / crypt hash or plain match
                    if pwhash_verify(pass, hash) {
                        return true;
                    }
                }
            }
        }
    }
    if let Ok(env_pass) = std::env::var("VOXL_PASSWORD") {
        let trimmed = env_pass.trim();
        let expected_user = auth_user();
        if !trimmed.is_empty() && user == expected_user && pass == trimmed {
            return true;
        }
    }
    false
}

#[link(name = "crypt")]
extern "C" {
    fn crypt(key: *const libc::c_char, salt: *const libc::c_char) -> *mut libc::c_char;
}

fn pwhash_verify(password: &str, hash: &str) -> bool {
    if password.is_empty() || hash.is_empty() {
        return false;
    }
    use std::ffi::{CStr, CString};
    let Ok(c_pass) = CString::new(password) else {
        return false;
    };
    let Ok(c_hash) = CString::new(hash) else {
        return false;
    };
    unsafe {
        let res = crypt(c_pass.as_ptr(), c_hash.as_ptr());
        if !res.is_null() {
            let out = CStr::from_ptr(res).to_string_lossy();
            if out == hash {
                return true;
            }
        }
    }
    false
}

pub fn authenticate_request(
    headers: &HeaderMap,
    query_token: Option<&str>,
) -> Result<(), StatusCode> {
    // 0. Defense-in-depth: Reject any request bearing Cloudflare WAN headers or public domain host
    if headers.contains_key("cf-ray") || headers.contains_key("cf-connecting-ip") {
        return Err(StatusCode::FORBIDDEN);
    }
    if let Some(host) = headers.get(header::HOST).and_then(|v| v.to_str().ok()) {
        if let Some(wan) = wan_host() {
            if host.to_lowercase().starts_with(&wan) {
                return Err(StatusCode::FORBIDDEN);
            }
        }
    }

    // 1. Check token in X-HomeCloud-Transfer-Token header
    if let Some(token) = headers
        .get("x-homecloud-transfer-token")
        .and_then(|v| v.to_str().ok())
    {
        if verify_transfer_token(token) {
            return Ok(());
        }
    }
    // 2. Check query token (?token=...)
    if let Some(token) = query_token {
        if verify_transfer_token(token) {
            return Ok(());
        }
    }
    // 3. Check Basic Auth
    if let Some(auth) = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
    {
        if verify_basic_auth(auth) {
            return Ok(());
        }
    }
    Err(StatusCode::UNAUTHORIZED)
}

fn is_allowed_lan_origin(origin: &str) -> bool {
    if let Some(wan) = wan_host() {
        if origin.to_lowercase().contains(&wan) {
            return false;
        }
    }
    let lower = origin.trim().to_ascii_lowercase();
    let Some(rest) = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"))
    else {
        return false;
    };
    let host_port = rest.split('/').next().unwrap_or("");
    let host = if let Some(stripped) = host_port.strip_prefix('[') {
        stripped.split(']').next().unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.ends_with(".local") {
        return true;
    }
    if let Ok(lan) = std::env::var("HOMECLOUD_LAN_HOST") {
        let lan_trimmed = lan.trim().to_ascii_lowercase();
        if !lan_trimmed.is_empty() && host == lan_trimmed {
            return true;
        }
    }
    if let Ok(ip) = host.parse::<std::net::Ipv4Addr>() {
        return ip.is_private() || ip.is_loopback() || ip.is_link_local();
    }
    false
}

pub fn apply_cors_headers(headers: &mut HeaderMap, origin: Option<&str>) {
    if let Some(o) = origin.filter(|o| is_allowed_lan_origin(o)) {
        if let Ok(v) = o.parse() {
            headers.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, v);
            headers.insert(
                header::ACCESS_CONTROL_ALLOW_CREDENTIALS,
                "true".parse().unwrap(),
            );
            headers.insert(header::VARY, "Origin".parse().unwrap());
        }
    }
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_METHODS,
        "POST, GET, HEAD, PATCH, DELETE, OPTIONS".parse().unwrap(),
    );
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        "DNT,User-Agent,X-Requested-With,If-Modified-Since,Cache-Control,Content-Type,Range,Upload-Length,Upload-Offset,Upload-Metadata,Upload-Checksum,Tus-Resumable,X-HomeCloud-Transfer-Token,X-HomeCloud-Action,Authorization".parse().unwrap(),
    );
    headers.insert(
        header::ACCESS_CONTROL_EXPOSE_HEADERS,
        "Content-Length,Content-Range,Upload-Offset,Upload-Length,Tus-Resumable,Upload-Metadata,Location,Accept-Ranges".parse().unwrap(),
    );
}

pub async fn get_token(headers: HeaderMap) -> Result<Response, (StatusCode, HeaderMap)> {
    let mut resp_headers = HeaderMap::new();
    let origin = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok());
    apply_cors_headers(&mut resp_headers, origin);

    let u = auth_user();
    // 0. Internal loopback IPC bridge from Voxl (never trust if proxied via X-Forwarded-For / X-Real-IP / CF headers)
    let is_proxied = headers.contains_key("x-forwarded-for")
        || headers.contains_key("x-real-ip")
        || headers.contains_key("cf-ray")
        || headers.contains_key("cf-connecting-ip");
    if !is_proxied
        && headers
            .get("x-homecloud-internal")
            .and_then(|v| v.to_str().ok())
            == Some("homecloud-internal-v1")
    {
        let token = create_transfer_token(&u, 86400 * 7); // 7 days
        let body = format!(r#"{{"token":"{token}"}}"#);
        resp_headers.insert(header::CONTENT_TYPE, "application/json".parse().unwrap());
        return Ok((StatusCode::OK, resp_headers, body).into_response());
    }

    let auth = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok());
    if let Some(auth_val) = auth {
        if verify_basic_auth(auth_val) {
            let token = create_transfer_token(&u, 86400 * 7); // 7 days
            let body = format!(r#"{{"token":"{token}"}}"#);
            resp_headers.insert(header::CONTENT_TYPE, "application/json".parse().unwrap());
            return Ok((StatusCode::OK, resp_headers, body).into_response());
        }
    }
    if let Some(token) = headers
        .get("x-homecloud-transfer-token")
        .and_then(|v| v.to_str().ok())
    {
        if verify_transfer_token(token) {
            let body = format!(r#"{{"token":"{token}"}}"#);
            resp_headers.insert(header::CONTENT_TYPE, "application/json".parse().unwrap());
            return Ok((StatusCode::OK, resp_headers, body).into_response());
        }
    }
    resp_headers.insert(
        header::WWW_AUTHENTICATE,
        r#"Basic realm="Yasaboy HomeCloud Large LAN Transfers""#
            .parse()
            .unwrap(),
    );
    Err((StatusCode::UNAUTHORIZED, resp_headers))
}
