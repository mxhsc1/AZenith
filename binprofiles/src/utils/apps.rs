//! Background application handling.

use crate::utils::logging::{log_debug, log_info};
use std::collections::HashSet;
use std::process::Command;

fn command_line(program: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(program).args(args).output().ok()?;
    let line = String::from_utf8_lossy(&out.stdout).lines().last()?.trim().to_string();
    Some(line)
}

/// Packages that must survive a background clear: the game being launched
/// (it may not be visible yet), the keyboard, the launcher and AZenith itself.
fn protected_packages() -> HashSet<String> {
    let mut keep = HashSet::new();
    keep.insert("zx.azenith".to_string());

    if let Ok(info) = std::fs::read_to_string("/data/adb/.config/AZenith/API/gameinfo") {
        if let Some(pkg) = info.split_whitespace().next() {
            keep.insert(pkg.to_string());
        }
    }

    let ime = command_line("settings", &["get", "secure", "default_input_method"]);
    let home = command_line(
        "cmd",
        &[
            "package", "resolve-activity", "--brief",
            "-a", "android.intent.action.MAIN",
            "-c", "android.intent.category.HOME",
        ],
    );
    for component in [ime, home].into_iter().flatten() {
        if let Some((pkg, _)) = component.split_once('/') {
            keep.insert(pkg.to_string());
        }
    }
    keep
}

/// Force-stop every package that is not visible in any window.
pub fn clear_background_apps() {
    // Run dumpsys window displays
    let output = Command::new("dumpsys").args(["window", "displays"]).output();
    let stdout = match output {
        Ok(o) => String::from_utf8_lossy(&o.stdout).into_owned(),
        Err(_) => return,
    };

    let mut visible_pkgs = HashSet::new();
    let mut invisible_pkgs = HashSet::new();

    // Read the output line by line (same as grep "Task{")
    for line in stdout.lines() {
        if line.contains("Task{") {
            // Replicates the sed logic: 's/.*A=[0-9]*:\([^ ]*\).*/\1/p'
            if let Some(a_idx) = line.find("A=") {
                let part = &line[a_idx..];
                if let Some(colon_idx) = part.find(':') {
                    if let Some(space_idx) = part.find(' ') {
                        if colon_idx < space_idx {
                            let pkg = &part[colon_idx + 1..space_idx];

                            if line.contains("visible=true") {
                                visible_pkgs.insert(pkg.to_string());
                            } else if line.contains("visible=false") {
                                invisible_pkgs.insert(pkg.to_string());
                            }
                        }
                    }
                }
            }
        }
    }

    let exclude = ["com.android.systemui", "com.android.settings", "android", "system"];

    let protected = protected_packages();

    for pkg in invisible_pkgs {
        if visible_pkgs.contains(&pkg) || protected.contains(&pkg) {
            continue;
        }

        let is_excluded = exclude.iter().any(|&ex| pkg.contains(ex));

        if !is_excluded {
            let _ = Command::new("am")
                .args(["force-stop", &pkg])
                .status();

            log_debug("apps", &format!("stopped app pkg={}", pkg));
        }
    }

    log_info("apps", "cleared background apps");
}
