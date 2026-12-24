// Copyright (C) 2026-2027 Zexshia
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Native game preload engine and daemon integration.

pub mod cli;
pub mod dedup;
pub mod fileops;
pub mod filters;
pub mod pages;
pub mod range;
pub mod report;
pub mod size;
pub mod stats;
pub mod walker;

use crate::shell::execute_command;
use crate::{log_debug, log_preload, log_warn};

use std::fs;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};

use self::size::{parse_size, pretty_print_size};

const DEFAULT_BUDGET_BYTES: u64 = 500 * 1024 * 1024;

/// Readahead request size. Kept at or below the kernel's per-call readahead
/// cap so no part of a request is silently dropped.
const READAHEAD_CHUNK: u64 = 128 * 1024;

/// Files to warm, most useful first: native libraries, compiled code, then the
/// APKs (splits before base, since on split installs they hold the libraries).
fn preload_candidates(app_dir: &Path) -> Vec<PathBuf> {
    fn files_in(dir: &Path, exts: &[&str]) -> Vec<PathBuf> {
        let mut out: Vec<PathBuf> = fs::read_dir(dir)
            .map(|entries| {
                entries
                    .flatten()
                    .map(|e| e.path())
                    .filter(|p| {
                        p.is_file()
                            && p.extension()
                                .and_then(|e| e.to_str())
                                .map(|e| exts.contains(&e))
                                .unwrap_or(false)
                    })
                    .collect()
            })
            .unwrap_or_default();
        out.sort();
        out
    }

    let mut files = files_in(&app_dir.join("lib/arm64"), &["so"]);
    files.extend(files_in(&app_dir.join("oat/arm64"), &["odex", "vdex", "art"]));
    let mut apks = files_in(app_dir, &["apk"]);
    apks.sort_by_key(|p| p.file_name().map(|n| n == "base.apk").unwrap_or(false));
    files.extend(apks);
    files
}

/// Asks the kernel to read a file into the page cache. The call only queues the
/// I/O: nothing is copied to userspace and already-cached pages cost nothing.
fn readahead_file(path: &Path, limit: u64) -> u64 {
    let Ok(file) = fs::File::open(path) else {
        return 0;
    };
    let len = file.metadata().map(|m| m.len()).unwrap_or(0).min(limit);
    let mut off = 0;
    while off < len {
        let chunk = READAHEAD_CHUNK.min(len - off);
        let rc = unsafe {
            libc::posix_fadvise(
                file.as_raw_fd(),
                off as libc::off_t,
                chunk as libc::off_t,
                libc::POSIX_FADV_WILLNEED,
            )
        };
        if rc != 0 {
            break;
        }
        off += chunk;
    }
    off
}

/// Preloading more than free memory can hold would evict what was just read,
/// so the budget is also capped at a quarter of MemAvailable.
fn memory_cap() -> u64 {
    fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|s| {
            s.lines()
                .find_map(|l| l.strip_prefix("MemAvailable:"))
                .and_then(|v| v.split_whitespace().next())
                .and_then(|v| v.parse::<u64>().ok())
        })
        .map(|kb| kb * 1024 / 4)
        .unwrap_or(DEFAULT_BUDGET_BYTES)
}

#[allow(non_snake_case)]
pub fn GamePreload(package: &str) {

    if package.is_empty() {
        log_warn!("preload", "package empty, skipping");
        return;
    }

    let apk_path = match execute_command(&format!(
        "cmd package path {package} | head -n1 | cut -d: -f2"
    )) {
        Some(p) => p,
        None => {
            log_warn!("preload", "apk path lookup failed pkg={package}");
            return;
        }
    };

    let apk_path = apk_path.trim();
    if apk_path.is_empty() {
        log_warn!("preload", "apk path lookup failed pkg={package}");
        return;
    }

    let Some(last_slash) = apk_path.rfind('/') else {
        log_warn!("preload", "apk folder resolve failed path={apk_path}");
        return;
    };

    let app_dir = Path::new(&apk_path[..last_slash]);

    let mut budget = archconfig::load().preload_budget;
    if budget.trim().is_empty() {
        budget = "500M".to_string();
    }
    let budget_bytes = match parse_size(&budget) {
        Ok(v) if v >= 0 => v as u64,
        _ => {
            log_warn!("preload", "invalid preloadbudget={budget}, using 500M");
            DEFAULT_BUDGET_BYTES
        }
    };

    let total_budget = budget_bytes.min(memory_cap());
    log_preload!(
        "preload",
        "start pkg={package} path={} budget={budget}",
        app_dir.display()
    );

    let mut remaining = total_budget;
    let mut files = 0usize;
    for path in preload_candidates(app_dir) {
        if remaining == 0 {
            break;
        }
        let queued = readahead_file(&path, remaining);
        if queued > 0 {
            files += 1;
            remaining -= queued;
            log_preload!("preload", "queued file={}", path.display());
        }
    }

    let total_size = pretty_print_size((total_budget - remaining) as i64);
    log_preload!("preload", "done pkg={package} files={files} size={total_size}");
    log_debug!("preload", "done pkg={package} files={files} size={total_size}");
}
