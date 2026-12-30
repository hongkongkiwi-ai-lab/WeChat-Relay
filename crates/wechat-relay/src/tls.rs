use std::collections::HashMap;
use std::fs;
use std::io::BufReader;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum_server::tls_rustls::RustlsConfig;
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SanType};
use sha2::{Digest, Sha256};

/// Default directory for persisted self-signed TLS cert & key.
pub fn default_tls_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("WeChatRelay")
            .join("tls")
    } else {
        PathBuf::from("/tmp/wechat-relay-tls")
    }
}

/// Loaded TLS configuration + SHA-256 fingerprint of the leaf certificate.
pub struct LoadedTls {
    pub config: RustlsConfig,
    pub cert_path: PathBuf,
    #[allow(dead_code)]
    pub key_path: PathBuf,
    pub fingerprint_sha256: String,
    pub self_signed: bool,
}

/// Ensure a self-signed ECDSA P-256 certificate exists at `cert_path` / `key_path`,
/// generating one with SANs for localhost, LAN IP, Tailscale IP, and hostname if missing.
pub fn ensure_self_signed_cert(
    cert_path: &Path,
    key_path: &Path,
    extra_ips: &[IpAddr],
    hostname: &str,
) -> Result<(PathBuf, PathBuf), String> {
    if cert_path.exists() && key_path.exists() {
        return Ok((cert_path.to_path_buf(), key_path.to_path_buf()));
    }

    if let Some(parent) = cert_path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("Failed to create TLS directory: {}", e))?;
    }
    if let Some(parent) = key_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create TLS key directory: {}", e))?;
    }

    let mut params = CertificateParams::default();
    let mut dn = DistinguishedName::new();
    dn.push(DnType::CommonName, "WeChat Relay Local TLS");
    dn.push(DnType::OrganizationName, "WeChat Relay");
    params.distinguished_name = dn;

    // Add standard loopback + host + LAN/Tailscale IP SANs
    params.subject_alt_names.push(SanType::DnsName(
        "localhost"
            .try_into()
            .map_err(|e| format!("Invalid SAN: {}", e))?,
    ));
    if !hostname.trim().is_empty() && hostname != "localhost" {
        if let Ok(ia5) = hostname.trim().try_into() {
            params.subject_alt_names.push(SanType::DnsName(ia5));
        }
        let local_name = format!("{}.local", hostname.trim().trim_end_matches(".local"));
        if let Ok(ia5) = local_name.try_into() {
            params.subject_alt_names.push(SanType::DnsName(ia5));
        }
    }
    params.subject_alt_names.push(SanType::IpAddress(IpAddr::V4(
        std::net::Ipv4Addr::LOCALHOST,
    )));
    params.subject_alt_names.push(SanType::IpAddress(IpAddr::V6(
        std::net::Ipv6Addr::LOCALHOST,
    )));
    for ip in extra_ips {
        params.subject_alt_names.push(SanType::IpAddress(*ip));
    }

    let key_pair =
        KeyPair::generate().map_err(|e| format!("Failed to generate TLS keypair: {}", e))?;
    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| format!("Failed to self-sign TLS certificate: {}", e))?;

    let cert_pem = cert.pem();
    let key_pem = key_pair.serialize_pem();

    fs::write(cert_path, cert_pem).map_err(|e| format!("Failed to write cert PEM: {}", e))?;

    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(0o600)
            .open(key_path)
            .map_err(|e| format!("Failed to open key PEM: {}", e))?;
        f.write_all(key_pem.as_bytes())
            .map_err(|e| format!("Failed to write key PEM: {}", e))?;
    }
    #[cfg(not(unix))]
    {
        fs::write(key_path, key_pem).map_err(|e| format!("Failed to write key PEM: {}", e))?;
    }

    Ok((cert_path.to_path_buf(), key_path.to_path_buf()))
}

/// Compute colon-separated uppercase SHA-256 fingerprint of the first certificate in a PEM file.
pub fn cert_sha256_fingerprint(cert_path: &Path) -> Result<String, String> {
    let file = fs::File::open(cert_path).map_err(|e| format!("Failed to open cert: {}", e))?;
    let mut reader = BufReader::new(file);
    let certs: Vec<_> = rustls_pemfile::certs(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("Failed to parse PEM cert: {}", e))?;
    let leaf = certs
        .first()
        .ok_or_else(|| "No certificate found in PEM file".to_string())?;
    let digest = Sha256::digest(leaf.as_ref());
    let hex_parts: Vec<String> = digest.iter().map(|b| format!("{:02X}", b)).collect();
    Ok(hex_parts.join(":"))
}

/// Load TLS config from explicit cert/key paths or generate a self-signed cert.
pub async fn load_or_generate_tls(
    cert_opt: Option<PathBuf>,
    key_opt: Option<PathBuf>,
    extra_ips: &[IpAddr],
    hostname: &str,
) -> Result<LoadedTls, String> {
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();

    let (cert_path, key_path, self_signed) = match (cert_opt, key_opt) {
        (Some(c), Some(k)) => (c, k, false),
        (None, None) => {
            let dir = default_tls_dir();
            let (c, k) = ensure_self_signed_cert(
                &dir.join("cert.pem"),
                &dir.join("key.pem"),
                extra_ips,
                hostname,
            )?;
            (c, k, true)
        }
        _ => {
            return Err("Both --tls-cert and --tls-key must be specified together".to_string());
        }
    };

    let fingerprint_sha256 = cert_sha256_fingerprint(&cert_path)?;
    let config = RustlsConfig::from_pem_file(&cert_path, &key_path)
        .await
        .map_err(|e| format!("Failed to load TLS cert/key: {}", e))?;

    Ok(LoadedTls {
        config,
        cert_path,
        key_path,
        fingerprint_sha256,
        self_signed,
    })
}

/// Per-IP authentication failure rate limiter (prevents token brute-forcing).
#[derive(Clone)]
pub struct AuthRateLimiter {
    inner: Arc<Mutex<HashMap<String, AuthFailureEntry>>>,
    max_failures: u32,
    window: Duration,
    lockout: Duration,
}

struct AuthFailureEntry {
    failures: u32,
    first_failure: Instant,
    locked_until: Option<Instant>,
}

impl AuthRateLimiter {
    pub fn new(max_failures: u32, window: Duration, lockout: Duration) -> Self {
        Self {
            inner: Arc::new(Mutex::new(HashMap::new())),
            max_failures,
            window,
            lockout,
        }
    }

    /// Returns `Some(retry_after_secs)` if this client key is currently locked out.
    pub fn check_locked(&self, key: &str) -> Option<u64> {
        let now = Instant::now();
        let mut map = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = map.get(key)
            && let Some(until) = entry.locked_until
            && now < until
        {
            return Some((until - now).as_secs().max(1));
        }
        // Opportunistic cleanup if map grows large
        if map.len() > 1024 {
            map.retain(|_, v| {
                v.locked_until.map(|u| now < u).unwrap_or(false)
                    || now.duration_since(v.first_failure) < self.window
            });
        }
        None
    }

    /// Record a failed auth attempt; returns `true` if this triggered a lockout.
    pub fn record_failure(&self, key: &str) -> bool {
        const MAX_TRACKED_CLIENTS: usize = 10_000;
        let now = Instant::now();
        let mut map = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if map.len() >= MAX_TRACKED_CLIENTS && !map.contains_key(key) {
            map.retain(|_, v| {
                v.locked_until.map(|u| now < u).unwrap_or(false)
                    || now.duration_since(v.first_failure) < self.window
            });
            while map.len() >= MAX_TRACKED_CLIENTS {
                let evict_key = map
                    .iter()
                    .min_by_key(|(_, v)| v.first_failure)
                    .map(|(k, _)| k.clone());
                if let Some(k) = evict_key {
                    map.remove(&k);
                } else {
                    break;
                }
            }
        }
        let entry = map.entry(key.to_string()).or_insert(AuthFailureEntry {
            failures: 0,
            first_failure: now,
            locked_until: None,
        });
        if now.duration_since(entry.first_failure) > self.window {
            entry.failures = 0;
            entry.first_failure = now;
            entry.locked_until = None;
        }
        entry.failures += 1;
        if entry.failures >= self.max_failures {
            entry.locked_until = Some(now + self.lockout);
            true
        } else {
            false
        }
    }

    /// Clear failure history on successful auth.
    pub fn record_success(&self, key: &str) {
        let mut map = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        map.remove(key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_signed_cert_generates_valid_pem_and_sha256_fingerprint() {
        let dir =
            std::env::temp_dir().join(format!("wechat-relay-tls-test-{}", uuid::Uuid::new_v4()));
        let cert_path = dir.join("cert.pem");
        let key_path = dir.join("key.pem");
        let ips = vec![IpAddr::V4(std::net::Ipv4Addr::new(192, 168, 1, 50))];
        let (c, k) = ensure_self_signed_cert(&cert_path, &key_path, &ips, "test-mac").unwrap();
        assert!(c.exists());
        assert!(k.exists());

        let fp = cert_sha256_fingerprint(&c).unwrap();
        // SHA-256 colon-separated uppercase hex = 32 * 2 + 31 = 95 chars
        assert_eq!(fp.len(), 95);
        assert_eq!(fp.split(':').count(), 32);

        // Calling again reuses the existing cert with the identical fingerprint
        let (c2, _) = ensure_self_signed_cert(&cert_path, &key_path, &ips, "test-mac").unwrap();
        assert_eq!(cert_sha256_fingerprint(&c2).unwrap(), fp);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn auth_rate_limiter_locks_out_after_threshold_and_resets_on_success() {
        let limiter = AuthRateLimiter::new(3, Duration::from_secs(60), Duration::from_secs(30));
        assert!(limiter.check_locked("1.2.3.4").is_none());
        assert!(!limiter.record_failure("1.2.3.4"));
        assert!(!limiter.record_failure("1.2.3.4"));
        assert!(limiter.record_failure("1.2.3.4"));
        assert!(limiter.check_locked("1.2.3.4").is_some());

        // Different IP unaffected
        assert!(limiter.check_locked("5.6.7.8").is_none());

        // Success clears lockout/failures
        limiter.record_success("1.2.3.4");
        assert!(limiter.check_locked("1.2.3.4").is_none());
    }

    #[test]
    fn auth_rate_limiter_enforces_memory_cap() {
        let limiter = AuthRateLimiter::new(5, Duration::from_secs(60), Duration::from_secs(30));
        for i in 0..10_050 {
            limiter.record_failure(&format!("ip-{}", i));
        }
        let len = limiter.inner.lock().unwrap().len();
        assert!(
            len <= 10_000,
            "Expected bounded map size <= 10000, got {}",
            len
        );
    }
}
