use std::path::Path;
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tracing::{info, warn};
use uuid::Uuid;

pub const DEFAULT_UPDATE_REPO: &str = "hongkongkiwi-ai-lab/WeChat-Relay";
pub const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, Serialize)]
pub struct UpdateStatus {
    pub current_version: String,
    pub latest_version: Option<String>,
    pub latest_tag: Option<String>,
    pub release_url: Option<String>,
    pub asset_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset_sha256_url: Option<String>,
    pub auto_update_enabled: bool,
    pub interval_mins: u64,
    pub repo: String,
    pub update_available: bool,
    pub updating: bool,
    pub updated_to: Option<String>,
    pub last_checked_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone)]
pub struct UpdateConfig {
    pub enabled: bool,
    pub interval_mins: u64,
    pub repo: String,
}

#[derive(Clone)]
pub struct AutoUpdater {
    config: UpdateConfig,
    status: Arc<Mutex<UpdateStatus>>,
    http: reqwest::Client,
}

#[derive(Debug, Deserialize)]
struct GitHubRelease {
    tag_name: String,
    html_url: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    assets: Vec<GitHubAsset>,
}

#[derive(Debug, Deserialize)]
struct GitHubAsset {
    name: String,
    browser_download_url: String,
}

/// Parse a semver string like `"v0.1.2"` or `"0.1.2-beta"` into `(major, minor, patch)`.
pub fn parse_semver(raw: &str) -> Option<(u64, u64, u64)> {
    let trimmed = raw.trim().trim_start_matches('v').trim_start_matches('V');
    let core = trimmed.split(['-', '+']).next()?;
    let mut parts = core.split('.');
    let major = parts.next()?.parse::<u64>().ok()?;
    let minor = parts.next()?.parse::<u64>().ok()?;
    let patch = parts.next().unwrap_or("0").parse::<u64>().ok()?;
    Some((major, minor, patch))
}

/// Returns true if `candidate` is strictly newer than `current`.
pub fn is_newer_version(current: &str, candidate: &str) -> bool {
    match (parse_semver(current), parse_semver(candidate)) {
        (Some(c), Some(n)) => n > c,
        _ => false,
    }
}

fn select_macos_tarball_asset(assets: &[GitHubAsset]) -> Option<&GitHubAsset> {
    let arch = std::env::consts::ARCH; // "aarch64" or "x86_64"
    let preferred_arch = match arch {
        "aarch64" => "arm64",
        other => other,
    };

    // Prefer exact macos + arch tarball (e.g. wechat-relay-macos-arm64.tar.gz)
    assets
        .iter()
        .find(|a| {
            let n = a.name.to_ascii_lowercase();
            n.ends_with(".tar.gz") && n.contains("macos") && n.contains(preferred_arch)
        })
        .or_else(|| {
            assets.iter().find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.ends_with(".tar.gz") && n.contains("wechat-relay")
            })
        })
}

impl AutoUpdater {
    pub fn new(config: UpdateConfig) -> Self {
        let interval_mins = config.interval_mins.max(5);
        let cfg = UpdateConfig {
            enabled: config.enabled,
            interval_mins,
            repo: config.repo,
        };
        let status = UpdateStatus {
            current_version: CURRENT_VERSION.to_string(),
            latest_version: None,
            latest_tag: None,
            release_url: None,
            asset_url: None,
            asset_sha256_url: None,
            auto_update_enabled: cfg.enabled,
            interval_mins: cfg.interval_mins,
            repo: cfg.repo.clone(),
            update_available: false,
            updating: false,
            updated_to: None,
            last_checked_at: None,
            last_error: None,
        };
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(60))
            .user_agent(format!("wechat-relay/{}", CURRENT_VERSION))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());

        Self {
            config: cfg,
            status: Arc::new(Mutex::new(status)),
            http,
        }
    }

    pub fn snapshot(&self) -> UpdateStatus {
        self.status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Check GitHub Releases for the latest version without modifying binaries.
    pub async fn check_for_update(&self) -> Result<UpdateStatus, String> {
        let url = format!(
            "https://api.github.com/repos/{}/releases/latest",
            self.config.repo
        );
        let mut req = self
            .http
            .get(&url)
            .header("Accept", "application/vnd.github+json");
        if let Ok(token) = std::env::var("GITHUB_TOKEN")
            && !token.trim().is_empty()
        {
            req = req.bearer_auth(token.trim());
        }

        let resp = match req.send().await {
            Ok(r) => r,
            Err(e) => {
                let msg = format!("GitHub release check failed: {}", e);
                self.record_error(&msg);
                return Err(msg);
            }
        };

        if !resp.status().is_success() {
            let msg = format!("GitHub API returned HTTP {}", resp.status());
            self.record_error(&msg);
            return Err(msg);
        }

        let release: GitHubRelease = match resp.json().await {
            Ok(r) => r,
            Err(e) => {
                let msg = format!("Failed to parse GitHub release JSON: {}", e);
                self.record_error(&msg);
                return Err(msg);
            }
        };

        if release.draft || release.prerelease {
            let mut st = self.status.lock().unwrap_or_else(|e| e.into_inner());
            st.last_checked_at = Some(Utc::now());
            st.last_error = None;
            return Ok(st.clone());
        }

        let latest_ver = release
            .tag_name
            .trim()
            .trim_start_matches('v')
            .trim_start_matches('V')
            .to_string();
        let update_available = is_newer_version(CURRENT_VERSION, &latest_ver);
        let picked_asset = select_macos_tarball_asset(&release.assets);
        let asset_url = picked_asset.map(|a| a.browser_download_url.clone());
        let asset_sha256_url = picked_asset
            .and_then(|a| select_sha256_asset(&release.assets, &a.name))
            .map(|a| a.browser_download_url.clone());

        let mut st = self.status.lock().unwrap_or_else(|e| e.into_inner());
        st.latest_version = Some(latest_ver);
        st.latest_tag = Some(release.tag_name);
        st.release_url = Some(release.html_url);
        st.asset_url = asset_url;
        st.asset_sha256_url = asset_sha256_url;
        st.update_available = update_available;
        st.last_checked_at = Some(Utc::now());
        st.last_error = None;
        Ok(st.clone())
    }

    /// Download, verify, and atomically install the latest release binaries.
    /// Returns `Ok(Some(new_version))` if binaries were replaced, or `Ok(None)` if already up to date.
    pub async fn apply_latest_update(&self, force: bool) -> Result<Option<String>, String> {
        let checked = self.check_for_update().await?;
        if !force && !checked.update_available {
            return Ok(None);
        }

        let asset_url = checked.asset_url.clone().ok_or_else(|| {
            "Latest GitHub release has no matching macOS tarball asset".to_string()
        })?;
        let sha256_url = checked.asset_sha256_url.clone();
        let target_version = checked
            .latest_version
            .clone()
            .unwrap_or_else(|| "unknown".to_string());

        {
            let mut st = self.status.lock().unwrap_or_else(|e| e.into_inner());
            if st.updating {
                return Err("An update is already in progress".to_string());
            }
            st.updating = true;
            st.last_error = None;
        }

        let result = self
            .download_and_swap(&asset_url, sha256_url.as_deref(), &target_version)
            .await;

        let mut st = self.status.lock().unwrap_or_else(|e| e.into_inner());
        st.updating = false;
        match result {
            Ok(()) => {
                st.updated_to = Some(target_version.clone());
                st.update_available = false;
                st.last_error = None;
                Ok(Some(target_version))
            }
            Err(e) => {
                st.last_error = Some(e.clone());
                Err(e)
            }
        }
    }

    async fn download_and_swap(
        &self,
        asset_url: &str,
        sha256_url: Option<&str>,
        target_version: &str,
    ) -> Result<(), String> {
        let current_exe = std::env::current_exe()
            .map_err(|e| format!("Failed to locate current executable: {}", e))?;
        let exe_dir = current_exe
            .parent()
            .ok_or_else(|| "Current executable has no parent directory".to_string())?
            .to_path_buf();

        let tmp_dir = std::env::temp_dir().join(format!("wechat-relay-update-{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(&tmp_dir)
            .await
            .map_err(|e| format!("Failed to create temp update dir: {}", e))?;

        let cleanup = || {
            let _ = std::fs::remove_dir_all(&tmp_dir);
        };

        info!(
            "Downloading wechat-relay v{} from {}",
            target_version, asset_url
        );

        let mut req = self.http.get(asset_url);
        if let Ok(token) = std::env::var("GITHUB_TOKEN")
            && !token.trim().is_empty()
        {
            req = req.bearer_auth(token.trim());
        }
        let resp = match req.send().await {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                cleanup();
                return Err(format!("Asset download failed with HTTP {}", r.status()));
            }
            Err(e) => {
                cleanup();
                return Err(format!("Asset download failed: {}", e));
            }
        };

        let bytes = match resp.bytes().await {
            Ok(b) => b,
            Err(e) => {
                cleanup();
                return Err(format!("Failed reading asset download stream: {}", e));
            }
        };

        // Require and verify SHA-256 checksum asset before extracting or executing the release binary
        let checksum_url = match sha256_url {
            Some(url) => url,
            None => {
                cleanup();
                return Err(
                    "Refusing auto-update: release is missing a .sha256 checksum asset".to_string(),
                );
            }
        };
        let mut c_req = self.http.get(checksum_url);
        if let Ok(token) = std::env::var("GITHUB_TOKEN")
            && !token.trim().is_empty()
        {
            c_req = c_req.bearer_auth(token.trim());
        }
        let c_resp = match c_req.send().await {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                cleanup();
                return Err(format!(
                    "SHA-256 checksum download failed with HTTP {}",
                    r.status()
                ));
            }
            Err(e) => {
                cleanup();
                return Err(format!("SHA-256 checksum download failed: {}", e));
            }
        };
        let checksum_text = match c_resp.text().await {
            Ok(t) => t,
            Err(e) => {
                cleanup();
                return Err(format!("Failed reading SHA-256 checksum: {}", e));
            }
        };
        if let Err(e) = verify_sha256_bytes(&bytes, &checksum_text) {
            cleanup();
            return Err(e);
        }
        info!("Verified SHA-256 checksum for downloaded release tarball");

        let tarball_path = tmp_dir.join("release.tar.gz");
        if let Err(e) = tokio::fs::write(&tarball_path, &bytes).await {
            cleanup();
            return Err(format!("Failed to write tarball: {}", e));
        }

        // Run blocking tar extraction, binary verification, and atomic swap on a blocking thread
        let tmp_dir_blocking = tmp_dir.clone();
        let current_exe_blocking = current_exe.clone();
        let exe_dir_blocking = exe_dir.clone();
        let install_res = tokio::task::spawn_blocking(move || -> Result<(), String> {
            let tar_status = Command::new("/usr/bin/tar")
                .args([
                    "-xzf",
                    tarball_path.to_str().unwrap_or_default(),
                    "-C",
                    tmp_dir_blocking.to_str().unwrap_or_default(),
                ])
                .status();

            match tar_status {
                Ok(s) if s.success() => {}
                Ok(s) => return Err(format!("tar extraction exited with status {}", s)),
                Err(e) => return Err(format!("Failed to run tar: {}", e)),
            }

            let new_relay = tmp_dir_blocking.join("wechat-relay");
            let meta = std::fs::symlink_metadata(&new_relay).map_err(|_| {
                "Extracted archive does not contain wechat-relay binary".to_string()
            })?;
            if meta.file_type().is_symlink() || !meta.is_file() {
                return Err(
                    "Refusing auto-update: extracted wechat-relay is not a regular file"
                        .to_string(),
                );
            }

            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ =
                    std::fs::set_permissions(&new_relay, std::fs::Permissions::from_mode(0o755));
            }

            let version_check = Command::new(&new_relay).arg("--version").output();
            match version_check {
                Ok(out) if out.status.success() => {
                    let ver_str = String::from_utf8_lossy(&out.stdout);
                    info!("Verified downloaded binary: {}", ver_str.trim());
                }
                Ok(out) => {
                    return Err(format!(
                        "Downloaded wechat-relay failed --version check (exit {}): {}",
                        out.status,
                        String::from_utf8_lossy(&out.stderr).trim()
                    ));
                }
                Err(e) => return Err(format!("Failed to execute downloaded binary: {}", e)),
            }

            atomic_install_binary(&new_relay, &current_exe_blocking)
                .map_err(|e| format!("Failed to replace wechat-relay binary: {}", e))?;

            let new_mcp = tmp_dir_blocking.join("wechat-mcp");
            if new_mcp.exists() {
                let target_mcp = exe_dir_blocking.join("wechat-mcp");
                if let Err(e) = atomic_install_binary(&new_mcp, &target_mcp) {
                    warn!(
                        "Updated wechat-relay, but failed to update sibling wechat-mcp: {}",
                        e
                    );
                } else {
                    info!("Updated sibling binary {}", target_mcp.display());
                }
            }
            Ok(())
        })
        .await
        .map_err(|e| format!("Updater blocking task panicked: {}", e))
        .and_then(|r| r);

        cleanup();
        install_res?;
        info!(
            "Successfully installed wechat-relay v{} at {}",
            target_version,
            current_exe.display()
        );
        Ok(())
    }

    fn record_error(&self, msg: &str) {
        let mut st = self.status.lock().unwrap_or_else(|e| e.into_inner());
        st.last_checked_at = Some(Utc::now());
        st.last_error = Some(msg.to_string());
    }

    /// Spawn background auto-update loop. When a newer release is installed,
    /// cleanly exits the process so launchd (KeepAlive: true) immediately restarts
    /// the relay on the newly installed binary.
    pub fn spawn_background_loop(self) {
        if !self.config.enabled {
            return;
        }
        let interval = Duration::from_secs(self.config.interval_mins.saturating_mul(60));
        info!(
            "Auto-updater enabled (repo: {}, interval: {}m, current: v{})",
            self.config.repo, self.config.interval_mins, CURRENT_VERSION
        );

        tokio::spawn(async move {
            // Wait 30 seconds after boot before first check so startup stays snappy
            tokio::time::sleep(Duration::from_secs(30)).await;
            let mut ticker = tokio::time::interval(interval);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

            loop {
                ticker.tick().await;
                match self.apply_latest_update(false).await {
                    Ok(Some(new_ver)) => {
                        info!(
                            "Auto-updated wechat-relay from v{} to v{}; exiting for LaunchAgent restart...",
                            CURRENT_VERSION, new_ver
                        );
                        tokio::time::sleep(Duration::from_millis(750)).await;
                        std::process::exit(0);
                    }
                    Ok(None) => {}
                    Err(e) => {
                        warn!("Auto-update check/install failed: {}", e);
                    }
                }
            }
        });
    }
}

fn select_sha256_asset<'a>(
    assets: &'a [GitHubAsset],
    tarball_name: &str,
) -> Option<&'a GitHubAsset> {
    let exact = format!("{}.sha256", tarball_name).to_lowercase();
    let exact_sum = format!("{}.sha256sum", tarball_name).to_lowercase();
    assets.iter().find(|a| {
        let n = a.name.to_lowercase();
        n == exact || n == exact_sum
    })
}

fn verify_sha256_bytes(bytes: &[u8], checksum_file_text: &str) -> Result<(), String> {
    let expected = checksum_file_text
        .split_whitespace()
        .next()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    if expected.len() != 64 || !expected.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("Invalid SHA-256 checksum asset format".to_string());
    }
    let digest = Sha256::digest(bytes);
    let actual: String = digest.iter().map(|b| format!("{:02x}", b)).collect();
    if actual != expected {
        return Err(format!(
            "SHA-256 checksum mismatch: expected {}, got {}",
            expected, actual
        ));
    }
    Ok(())
}

fn atomic_install_binary(src: &Path, dst: &Path) -> Result<(), String> {
    let parent = dst
        .parent()
        .ok_or_else(|| format!("Destination {} has no parent directory", dst.display()))?;
    let file_name = dst
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("wechat-relay");
    let staged = parent.join(format!(".{}.new.{}", file_name, std::process::id()));

    std::fs::copy(src, &staged).map_err(|e| {
        format!(
            "copy {} -> {} failed: {}",
            src.display(),
            staged.display(),
            e
        )
    })?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o755))
            .map_err(|e| format!("chmod failed: {}", e))?;
    }

    // Re-sign ad-hoc on macOS if codesign is available so Gatekeeper/Apple Silicon is happy
    let _ = Command::new("/usr/bin/codesign")
        .args([
            "--force",
            "--sign",
            "-",
            staged.to_str().unwrap_or_default(),
        ])
        .output();

    if let Err(e) = std::fs::rename(&staged, dst) {
        let _ = std::fs::remove_file(&staged);
        return Err(format!(
            "rename {} -> {} failed: {}",
            staged.display(),
            dst.display(),
            e
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_comparison_works() {
        assert_eq!(parse_semver("v0.1.0"), Some((0, 1, 0)));
        assert_eq!(parse_semver("0.2.3-beta.1"), Some((0, 2, 3)));
        assert!(is_newer_version("0.1.0", "v0.1.1"));
        assert!(is_newer_version("0.1.9", "0.2.0"));
        assert!(is_newer_version("0.9.9", "1.0.0"));
        assert!(!is_newer_version("0.1.1", "v0.1.1"));
        assert!(!is_newer_version("0.2.0", "0.1.9"));
    }

    #[test]
    fn selects_macos_tarball() {
        let assets = vec![
            GitHubAsset {
                name: "WeChatDesktop.dmg".into(),
                browser_download_url: "https://example.com/app.dmg".into(),
            },
            GitHubAsset {
                name: "wechat-relay-macos-arm64.tar.gz".into(),
                browser_download_url: "https://example.com/relay.tar.gz".into(),
            },
        ];
        let picked = select_macos_tarball_asset(&assets).unwrap();
        assert_eq!(picked.name, "wechat-relay-macos-arm64.tar.gz");
    }

    #[test]
    fn verifies_sha256_checksum_asset() {
        let data = b"hello wechat-relay";
        let digest = Sha256::digest(data);
        let hex: String = digest.iter().map(|b| format!("{:02x}", b)).collect();
        let line = format!("{}  wechat-relay-macos-arm64.tar.gz\n", hex);
        assert!(verify_sha256_bytes(data, &line).is_ok());
        assert!(verify_sha256_bytes(b"tampered", &line).is_err());
        assert!(verify_sha256_bytes(data, "not-a-hex-digest").is_err());
    }
}
