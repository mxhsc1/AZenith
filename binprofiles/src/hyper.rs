//! HyperEnhanced features: memory tuning, FPSGO, touch presets, throttling
//! service control and network presets.
//!
//! The daemon owns game detection and calls `hyper sync <0|1> <focused_pkg>`
//! whenever the game state, the focused app or a related setting changes, and
//! periodically while a game session is active. Every step is idempotent.
//! All logging goes to the verbose log.

use crate::utils::*;
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};

/// tmpfs: state is gone after a reboot, like the values it describes.
const STATE_PREFIX: &str = "/dev/.azenith_hyper_";

fn state_path(name: &str) -> String {
    format!("{STATE_PREFIX}{name}")
}

fn state_exists(name: &str) -> bool {
    Path::new(&state_path(name)).exists()
}

fn state_read(name: &str) -> String {
    fs::read_to_string(state_path(name)).unwrap_or_default().trim().to_string()
}

fn state_write(name: &str, value: &str) {
    let _ = fs::write(state_path(name), value);
}

fn state_remove(name: &str) {
    let _ = fs::remove_file(state_path(name));
}

fn run(program: &str, args: &[&str]) -> bool {
    Command::new(program)
        .args(args)
        .env("PATH", MY_PATH)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

/// Sorted glob matches as strings.
fn matches(pattern: &str) -> Vec<String> {
    let mut out = Vec::new();
    if let Ok(paths) = glob::glob(pattern) {
        for path in paths.flatten() {
            if let Some(p) = path.to_str() {
                out.push(p.to_string());
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Reversible node writes
// ---------------------------------------------------------------------------

/// Comparable form of a node's content: the active `[entry]` of a scheduler
/// list, otherwise the whitespace-collapsed text.
fn normalize(raw: &str) -> String {
    if let Some(start) = raw.find('[') {
        if let Some(len) = raw[start..].find(']') {
            return raw[start + 1..start + len].to_string();
        }
    }
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Write every `(path, value)` that differs, remembering the original value in
/// the state file `group` the first time a path is touched.
fn apply_saved(group: &str, pairs: &[(String, String)]) {
    let mut saved = fs::read_to_string(state_path(group)).unwrap_or_default();
    let mut dirty = false;
    for (path, value) in pairs {
        let Ok(raw) = fs::read_to_string(path) else { continue };
        let current = normalize(&raw);
        if !saved.lines().any(|l| l.split('\t').next() == Some(path.as_str())) {
            saved.push_str(&format!("{path}\t{current}\n"));
            dirty = true;
        }
        if current != *value {
            write_unlock(value, path);
        }
    }
    if dirty {
        state_write(group, &saved);
    }
}

fn restore_saved(group: &str) {
    if !state_exists(group) {
        return;
    }
    let saved = fs::read_to_string(state_path(group)).unwrap_or_default();
    for line in saved.lines() {
        if let Some((path, value)) = line.split_once('\t') {
            write_unlock(value, path);
        }
    }
    state_remove(group);
    log_debug("hyper", &format!("restored original values group={group}"));
}

fn pair(path: &str, value: &str) -> (String, String) {
    (path.to_string(), value.to_string())
}

// ---------------------------------------------------------------------------
// Entry points
// ---------------------------------------------------------------------------

pub fn sync(game: bool, focused: &str) {
    let c = cfg();
    let on = !c.disable_tweak;

    state_write("game", if game { "1" } else { "0" });

    throttle(on && c.stop_throttle && game);
    touch(on && c.touch_preset && game);
    if on {
        fpsgo(c.use_fpsgo, game);
    } else {
        restore_saved("fpsgo_sched");
    }
    memory(on && c.memory_tune, game);
    network(on && c.net_presets, game, focused);
}

/// Daemon shutdown: never leave the thermal services or the touch panel in the
/// game state.
pub fn stop() {
    throttle(false);
    touch(false);
    restore_saved("fpsgo_sched");
}

/// Called at the end of each profile: the profile rewrites some of the same
/// nodes (vfs_cache_pressure, uclamp, read_ahead_kb), so put ours back.
pub fn reapply() {
    let c = cfg();
    if c.disable_tweak {
        return;
    }
    let game = state_read("game") == "1";
    if c.use_fpsgo && game {
        apply_saved("fpsgo_sched", &fpsgo_sched_pairs());
    }
    if c.memory_tune {
        apply_saved("mem", &memory_pairs(game, &c.custom_default_io, &c.custom_performance_io));
    }
}

// ---------------------------------------------------------------------------
// FPSGO
// ---------------------------------------------------------------------------

const FPSGO_DIR: &str = "/sys/kernel/fpsgo";

/// `thrm_temp_th`, `margin_mode` and `adopt_low_fps` stay at stock.
const FPSGO_TUNING: [(&str, &str); 4] = [
    ("boost_ta", "1"),
    ("ultra_rescue", "1"),
    ("light_loading_policy", "0"),
    ("enable_switch_down_throttle", "0"),
];

/// Minimum frequency in kHz while a game runs; the maximum is never touched.
const MIN_FREQ_FLOORS: [u64; 3] = [1_200_000, 1_600_000, 1_800_000];

/// One frame at 120 Hz.
const DOWN_RATE_US: &str = "8333";

fn fpsgo_sched_pairs() -> Vec<(String, String)> {
    let mut pairs = vec![
        pair("/dev/cpuctl/top-app/cpu.uclamp.min", "30"),
        pair("/dev/cpuctl/top-app/cpu.uclamp.latency_sensitive", "1"),
    ];
    // Game floors per cluster, in policy order: little, big, prime.
    let policies = matches("/sys/devices/system/cpu/cpufreq/policy*");
    if policies.len() == MIN_FREQ_FLOORS.len() {
        for (policy, floor) in policies.iter().zip(MIN_FREQ_FLOORS) {
            let steps = fs::read_to_string(format!("{policy}/scaling_available_frequencies")).unwrap_or_default();
            let floor = step_at_or_below(&steps, floor);
            pairs.push(pair(&format!("{policy}/scaling_min_freq"), &floor.to_string()));
        }
    }
    for dir in matches("/sys/devices/system/cpu/cpufreq/policy*/*") {
        if Path::new(&format!("{dir}/up_rate_limit_us")).exists() {
            pairs.push(pair(&format!("{dir}/up_rate_limit_us"), "500"));
            pairs.push(pair(&format!("{dir}/down_rate_limit_us"), DOWN_RATE_US));
        } else if Path::new(&format!("{dir}/rate_limit_us")).exists() {
            pairs.push(pair(&format!("{dir}/rate_limit_us"), "1000"));
        }
    }
    pairs
}

/// Highest listed frequency not above `target`; `target` if there is none.
fn step_at_or_below(steps: &str, target: u64) -> u64 {
    steps
        .split_whitespace()
        .filter_map(|s| s.parse().ok())
        .filter(|f| *f <= target)
        .max()
        .unwrap_or(target)
}

fn write_fpsgo_tuning() {
    for (name, value) in FPSGO_TUNING {
        for sub in ["common", "fbt", "fstb"] {
            let path = format!("{FPSGO_DIR}/{sub}/{name}");
            if Path::new(&path).exists() {
                write_lock(value, &path);
            }
        }
    }
}

/// The tuning values are written once per boot and again for every game;
/// only `force_onoff` follows the game state (1 in game, 0 otherwise).
fn fpsgo(enabled: bool, game: bool) {
    if !Path::new(FPSGO_DIR).is_dir() {
        return;
    }
    let force = format!("{FPSGO_DIR}/common/force_onoff");
    let active = enabled && game;

    if enabled && (active || !state_exists("fpsgo_boot")) {
        write_fpsgo_tuning();
        state_write("fpsgo_boot", "1");
    }

    write_lock(if active { "1" } else { "0" }, &force);

    if active {
        apply_saved("fpsgo_sched", &fpsgo_sched_pairs());
    } else {
        restore_saved("fpsgo_sched");
    }
}

// ---------------------------------------------------------------------------
// Throttling services
// ---------------------------------------------------------------------------

const THROTTLE_SERVICES: [&str; 2] = ["mi_thermald", "thermald"];
const CPU_LIMITS: &str = "/sys/class/thermal/thermal_message/cpu_limits";

/// Stopping mi_thermald leaves the limits it last wrote in place, so write the
/// hardware maximum back into `cpu_limits` and clear the Mali cooling state.
fn release_limits() {
    if Path::new(CPU_LIMITS).exists() {
        for policy in matches("/sys/devices/system/cpu/cpufreq/policy*") {
            let Some(cpu) = policy.rsplit("policy").next() else { continue };
            let Ok(max) = fs::read_to_string(format!("{policy}/cpuinfo_max_freq")) else { continue };
            if fs::write(CPU_LIMITS, format!("cpu{cpu} {}\n", max.trim())).is_err() {
                log_debug("hyper-thermal", &format!("cpu_limits write failed cpu={cpu}"));
            }
        }
    }
    for dev in matches("/sys/class/thermal/cooling_device*") {
        let kind = fs::read_to_string(format!("{dev}/type")).unwrap_or_default();
        if kind.starts_with("devfreq-") && kind.contains("mali") {
            let _ = fs::write(format!("{dev}/cur_state"), "0");
        }
    }
}

fn throttle(active: bool) {
    if active {
        let mut stopped: Vec<String> =
            state_read("throttle").split_whitespace().map(str::to_string).collect();
        let mut stopped_now = false;
        for service in THROTTLE_SERVICES {
            if getprop(&format!("init.svc.{service}")) == "running" {
                run("stop", &[service]);
                stopped_now = true;
                log_debug("hyper-thermal", &format!("stopped service={service}"));
                if !stopped.iter().any(|s| s == service) {
                    stopped.push(service.to_string());
                }
            }
        }
        state_write("throttle", &stopped.join(" "));
        if stopped_now {
            std::thread::sleep(std::time::Duration::from_secs(1));
        }
        release_limits();
    } else if state_exists("throttle") {
        for service in state_read("throttle").split_whitespace() {
            run("start", &[service]);
            log_debug("hyper-thermal", &format!("started service={service}"));
        }
        state_remove("throttle");
    }
}

// ---------------------------------------------------------------------------
// Touch presets (Xiaomi touchfeature HAL + Goodix report rate)
// ---------------------------------------------------------------------------

const TOUCH_HAL: &str = "vendor.xiaomi.hw.touchfeature.ITouchFeature/default";
const TOUCH_IC_NODE: &str = "/sys/devices/platform/goodix_ts.0/switch_report_rate";
/// (mode, game value, baseline value). Mode 8 is left alone.
const TOUCH_MODES: [(u32, i32, i32); 8] = [
    (0, 1, 0),
    (1, 1, 0),
    (2, 4, 3),
    (3, 2, 2),
    (4, 2, 2),
    (5, 2, 2),
    (6, 1, 1),
    (7, 2, 2),
];
/// Game Turbo touch switch, reset with the same call Game Turbo uses.
const TOUCH_GAME_SWITCH: &str = "10002";
const TOUCH_SET_CODE: &str = "9";
const TOUCH_RESET_CODE: &str = "7";

fn hal_call(code: &str, args: &[&str]) {
    let mut argv = vec!["call", TOUCH_HAL, code];
    for a in args {
        argv.push("i32");
        argv.push(a);
    }
    run("service", &argv);
}

/// Written once per transition, never at boot and never read back.
fn touch(active: bool) {
    if active == state_exists("touch") {
        return;
    }
    for (mode, game, base) in TOUCH_MODES {
        let value = if active { game } else { base };
        hal_call(TOUCH_SET_CODE, &["0", &mode.to_string(), &value.to_string()]);
    }
    if active {
        hal_call(TOUCH_SET_CODE, &["0", TOUCH_GAME_SWITCH, "1"]);
    } else {
        hal_call(TOUCH_RESET_CODE, &["0", TOUCH_GAME_SWITCH]);
    }
    if Path::new(TOUCH_IC_NODE).exists() {
        // On/off switch: 0 = 240 Hz, anything else = 480 Hz.
        let _ = fs::write(TOUCH_IC_NODE, if active { "480" } else { "0" });
    }
    if active {
        state_write("touch", "1");
    } else {
        state_remove("touch");
    }
    log_debug("hyper-touch", if active { "game touch values written" } else { "baseline touch values written" });
}

// ---------------------------------------------------------------------------
// Memory and disk tuning
// ---------------------------------------------------------------------------

const ZRAM_BYTES: u64 = 6 * 1024 * 1024 * 1024;
const ZRAM_ALGOS: [&str; 2] = ["lz4kd", "lz4"];
const DAILY_IO: &str = "kyber";
const GAME_IO: &str = "mq-deadline";

/// (node, daily, game)
const VM_NODES: [(&str, &str, &str); 11] = [
    ("/proc/sys/vm/swappiness", "120", "90"),
    ("/proc/sys/vm/page-cluster", "0", "0"),
    ("/proc/sys/vm/watermark_scale_factor", "50", "100"),
    ("/proc/sys/vm/watermark_boost_factor", "0", "0"),
    ("/proc/sys/vm/compaction_proactiveness", "10", "0"),
    ("/proc/sys/vm/stat_interval", "10", "20"),
    ("/proc/sys/vm/vfs_cache_pressure", "80", "80"),
    ("/proc/sys/vm/dirty_ratio", "20", "20"),
    ("/proc/sys/vm/dirty_background_ratio", "5", "5"),
    ("/sys/kernel/mm/lru_gen/min_ttl_ms", "1000", "1000"),
    ("/sys/kernel/mm/ksm/run", "0", "0"),
];

fn memory_pairs(game: bool, daily_io: &str, game_io: &str) -> Vec<(String, String)> {
    let mut pairs: Vec<(String, String)> = VM_NODES
        .iter()
        .map(|(path, daily, gaming)| pair(path, if game { gaming } else { daily }))
        .collect();
    // The schedulers follow the Governor Settings screen.
    let scheduler = if game {
        first_or(&[game_io], GAME_IO)
    } else {
        first_or(&[daily_io], DAILY_IO)
    };
    let read_ahead = if game { "256" } else { "128" };
    for queue in matches("/sys/block/sd*/queue").into_iter().chain(matches("/sys/block/mmcblk?/queue")) {
        pairs.push(pair(&format!("{queue}/scheduler"), &scheduler));
        pairs.push(pair(&format!("{queue}/read_ahead_kb"), read_ahead));
        pairs.push(pair(&format!("{queue}/iostats"), "0"));
    }
    pairs
}

/// Turning the feature on selects kyber / mq-deadline in the saved settings so
/// the Governor Settings screen shows them; turning it off puts the old choice
/// back. Returns the (daily, performance) schedulers now configured.
fn memory_io_config(enabled: bool) -> (String, String) {
    let c = cfg();
    if enabled && c.mem_io_saved.is_empty() {
        let saved = format!("{}|{}", c.custom_default_io, c.custom_performance_io);
        let _ = archconfig::update(|c| {
            c.custom_default_io = DAILY_IO.to_string();
            c.custom_performance_io = GAME_IO.to_string();
            c.mem_io_saved = saved;
        });
        return (DAILY_IO.to_string(), GAME_IO.to_string());
    }
    if !enabled && !c.mem_io_saved.is_empty() {
        let (daily, perf) = c.mem_io_saved.split_once('|').unwrap_or(("", ""));
        let (daily, perf) = (daily.to_string(), perf.to_string());
        let _ = archconfig::update(|c| {
            c.custom_default_io = daily;
            c.custom_performance_io = perf;
            c.mem_io_saved = String::new();
        });
    }
    (c.custom_default_io.clone(), c.custom_performance_io.clone())
}

fn memory(enabled: bool, game: bool) {
    let (daily_io, game_io) = memory_io_config(enabled);
    if !enabled {
        restore_saved("mem");
        state_remove("mem_game");
        return;
    }

    apply_saved("mem", &memory_pairs(game, &daily_io, &game_io));

    let was_game = state_read("mem_game") == "1";
    if game && !was_game {
        run("am", &["kill-all"]);
        log_debug("hyper-mem", "game profile applied, cached apps closed");
    } else if !game && was_game {
        log_debug("hyper-mem", "daily profile applied");
    }
    state_write("mem_game", if game { "1" } else { "0" });

    // zram is set once per boot, in its own process: swapoff can take a while.
    if !game && !state_exists("zram") {
        state_write("zram", "1");
        if let Ok(me) = std::env::current_exe() {
            let _ = Command::new(me)
                .args(["hyper", "zram"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn();
        }
    }
}

/// kB of the first `/proc/meminfo` line with this key.
fn meminfo_kb(key: &str) -> u64 {
    fs::read_to_string("/proc/meminfo")
        .unwrap_or_default()
        .lines()
        .find_map(|l| l.strip_prefix(key)?.split_whitespace().next()?.parse().ok())
        .unwrap_or(0)
}

/// Used kB of zram0 swap, `None` when it is not active.
fn zram_used_kb(swaps: &str) -> Option<u64> {
    swaps
        .lines()
        .map(|l| l.split_whitespace().collect::<Vec<_>>())
        .find(|f| f.first().is_some_and(|d| d.ends_with("zram0")))
        .and_then(|f| f.get(3)?.parse().ok())
}

pub fn zram() {
    const SYS: &str = "/sys/block/zram0";
    let dev = if Path::new("/dev/block/zram0").exists() { "/dev/block/zram0" } else { "/dev/zram0" };
    let Ok(list) = fs::read_to_string(format!("{SYS}/comp_algorithm")) else { return };
    let current = normalize(&list);
    let supported: Vec<&str> = list.split_whitespace().map(|a| a.trim_matches(&['[', ']'][..])).collect();
    let algo = ZRAM_ALGOS
        .iter()
        .find(|a| supported.contains(*a))
        .map_or(current.as_str(), |a| *a);
    let size = fs::read_to_string(format!("{SYS}/disksize"))
        .unwrap_or_default()
        .trim()
        .parse::<u64>()
        .unwrap_or(0);

    let used = zram_used_kb(&fs::read_to_string("/proc/swaps").unwrap_or_default());
    if let Some(used) = used {
        if size == ZRAM_BYTES && current == algo {
            log_debug("hyper-mem", "zram already 6G, left untouched");
            return;
        }
        // swapoff pushes swapped pages back into RAM: only when they fit.
        let available = meminfo_kb("MemAvailable:");
        if used > available / 2 {
            log_debug("hyper-mem", &format!("zram resize deferred used={used}kB available={available}kB"));
            state_remove("zram");
            return;
        }
        if !run("swapoff", &[dev]) {
            log_debug("hyper-mem", "zram swapoff failed, left as is");
            return;
        }
    }

    if fs::write(format!("{SYS}/reset"), "1").is_err() {
        run("swapon", &[dev]);
        log_debug("hyper-mem", "zram reset failed, previous zram re-enabled");
        return;
    }
    let _ = fs::write(format!("{SYS}/comp_algorithm"), algo);
    if fs::write(format!("{SYS}/disksize"), ZRAM_BYTES.to_string()).is_err() {
        let _ = fs::write(format!("{SYS}/disksize"), size.to_string());
    }
    run("mkswap", &[dev]);
    if run("swapon", &["-p", "100", dev]) || run("swapon", &[dev]) {
        log_debug("hyper-mem", &format!("zram active algo={algo}"));
    } else {
        log_debug("hyper-mem", "zram swapon failed");
    }
}

// ---------------------------------------------------------------------------
// Network presets
// ---------------------------------------------------------------------------

const NET_APPS_FILE: &str = "/data/adb/.config/AZenith/netapps.txt";
const PINGPIMP_PREFS: &str = "/data/data/org.pingpimp/shared_prefs/pingpimp.xml";

const NET_KEYS: [&str; 25] = [
    "net/core/netdev_max_backlog",
    "net/core/netdev_budget",
    "net/core/netdev_budget_usecs",
    "net/core/rmem_default",
    "net/core/rmem_max",
    "net/core/wmem_default",
    "net/core/wmem_max",
    "net/ipv4/tcp_slow_start_after_idle",
    "net/ipv4/tcp_moderate_rcvbuf",
    "net/ipv4/tcp_mtu_probing",
    "net/ipv4/tcp_rfc1337",
    "net/ipv4/tcp_fastopen",
    "net/ipv4/tcp_reordering",
    "net/ipv4/tcp_ecn",
    "net/ipv4/tcp_tw_reuse",
    "net/ipv4/tcp_syn_retries",
    "net/ipv4/tcp_rmem",
    "net/ipv4/tcp_wmem",
    "net/ipv4/tcp_mem",
    "net/ipv4/udp_rmem_min",
    "net/ipv4/udp_wmem_min",
    "net/ipv4/tcp_notsent_lowat",
    "net/ipv4/tcp_max_reordering",
    "net/ipv4/tcp_adv_win_scale",
    "net/ipv4/tcp_fin_timeout",
];

/// `;`-separated values in `NET_KEYS` order (PingPimp's preset table).
fn net_table(preset: &str) -> &'static str {
    match preset {
        "game" => "1000;6000;2000;131072;524288;131072;524288;0;1;1;1;3;5;0;1;2;4096 87380 2097152;4096 16384 1048576;8192 16384 24576;32768;32768;131072;100;1;10",
        "streaming" => "8192;8192;2000;262144;8388608;262144;8388608;0;1;1;1;3;3;0;1;3;4096 87380 8388608;4096 65536 4194304;65536 131072 196608;32768;32768;131072;200;1;20",
        "social" | "browsing" => "2048;4096;2000;131072;524288;131072;524288;0;1;1;1;3;3;0;1;3;4096 65536 524288;4096 65536 262144;16384 32768 49152;16384;16384;32768;300;1;15",
        "outdoor" => "4096;8000;2000;262144;2097152;262144;2097152;1;1;1;1;3;10;0;1;5;4096 87380 2097152;4096 65536 1048576;32768 65536 98304;16384;16384;65536;600;1;30",
        _ => "16384;16384;2000;524288;16777216;524288;16777216;0;1;1;1;3;3;1;1;5;4096 87380 16777216;4096 65536 16777216;131072 262144 393216;16384;16384;4294967295;300;2;30",
    }
}

const NET_APPS_DEFAULT: &str = "\
# Network preset per app, one package per line. Changes apply within a few seconds.
# Games from the AZenith app list get the game preset. Unlisted apps get download.

[streaming]
com.discord
com.netflix.mediaclient
com.amazon.avod.thirdpartyclient

[social]
com.instagram.android
com.whatsapp

[browsing]

[outdoor]

[download]
";

/// Section of `netapps.txt` that lists `package`.
fn net_category<'a>(list: &'a str, package: &str) -> Option<&'a str> {
    if package.is_empty() {
        return None;
    }
    let mut section = "";
    for line in list.lines() {
        let line = line.split('#').next().unwrap_or("").trim();
        if let Some(name) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            section = name.trim();
        } else if line == package && !section.is_empty() {
            return Some(section);
        }
    }
    None
}

fn net_preset<'a>(list: &'a str, game: bool, focused: &str) -> &'a str {
    match net_category(list, focused) {
        Some(category) => category,
        None if game => "game",
        None => "download",
    }
}

fn network(enabled: bool, game: bool, focused: &str) {
    if !enabled {
        restore_saved("net");
        state_remove("net_preset");
        return;
    }
    // The PingPimp app's Smart Auto writes the same values: do not fight it.
    if fs::read_to_string(PINGPIMP_PREFS)
        .is_ok_and(|p| p.contains("name=\"auto_mode\" value=\"true\""))
    {
        log_debug("hyper-net", "PingPimp Smart Auto is on, presets not applied");
        return;
    }
    if !Path::new(NET_APPS_FILE).exists() {
        let _ = fs::write(NET_APPS_FILE, NET_APPS_DEFAULT);
    }
    let list = fs::read_to_string(NET_APPS_FILE).unwrap_or_default();
    let preset = net_preset(&list, game, focused);
    let pairs: Vec<(String, String)> = NET_KEYS
        .iter()
        .zip(net_table(preset).split(';'))
        .map(|(key, value)| pair(&format!("/proc/sys/{key}"), value))
        .collect();
    apply_saved("net", &pairs);
    if state_read("net_preset") != preset {
        state_write("net_preset", preset);
        log_debug("hyper-net", &format!("preset={preset} app={focused}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tables_cover_every_key() {
        for p in ["game", "streaming", "social", "browsing", "outdoor", "download"] {
            assert_eq!(net_table(p).split(';').count(), NET_KEYS.len(), "{p}");
        }
    }

    #[test]
    fn preset_selection() {
        assert_eq!(net_preset(NET_APPS_DEFAULT, false, "com.discord"), "streaming");
        assert_eq!(net_preset(NET_APPS_DEFAULT, true, "com.whatsapp"), "social");
        assert_eq!(net_preset(NET_APPS_DEFAULT, true, "org.levimc.launcher"), "game");
        assert_eq!(net_preset(NET_APPS_DEFAULT, false, "a.b"), "download");
    }

    #[test]
    fn floors_round_down() {
        assert_eq!(step_at_or_below("2200000 1150000 1250000", 1_200_000), 1_150_000);
        assert_eq!(step_at_or_below("", 1_200_000), 1_200_000);
    }

    #[test]
    fn parsing() {
        assert_eq!(normalize("none [mq-deadline] kyber\n"), "mq-deadline");
        assert_eq!(normalize("4096\t87380  2097152\n"), "4096 87380 2097152");
        assert_eq!(zram_used_kb("Filename Type Size Used Priority\n/dev/block/zram0 partition 100 42 100\n"), Some(42));
    }
}
