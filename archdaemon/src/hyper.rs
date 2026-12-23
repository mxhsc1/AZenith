//! Keeps the HyperEnhanced features in step with the daemon's game detection.
//! The work itself lives in `sys.azenith-profilesettings hyper`.

use crate::core::DaemonContext;
use crate::shell::systemv;
use std::time::{Duration, Instant};

/// Re-check while gaming (services restarted, limits rewritten).
const GAME_INTERVAL: Duration = Duration::from_secs(10);
const IDLE_INTERVAL: Duration = Duration::from_secs(60);

#[derive(Default)]
pub struct HyperSync {
    last: Option<(String, Instant)>,
}

impl HyperSync {
    pub fn tick(&mut self, ctx: &DaemonContext) {
        if !ctx.is_initialize_complete {
            return;
        }
        let c = &ctx.config;
        let game = ctx.game.gamestart.is_some() && ctx.power.effective_screen_on;
        // The focused app only matters for the network presets.
        let focused: String = if c.net_presets {
            ctx.current_system_cache
                .focused_app_str()
                .chars()
                .filter(|ch| ch.is_ascii_alphanumeric() || *ch == '.' || *ch == '_')
                .collect()
        } else {
            String::new()
        };
        let signature = format!(
            "{game}|{focused}|{}{}{}{}{}{}|{}|{}",
            c.disable_tweak as u8,
            c.memory_tune as u8,
            c.net_presets as u8,
            c.touch_preset as u8,
            c.stop_throttle as u8,
            c.use_fpsgo as u8,
            c.custom_default_io,
            c.custom_performance_io,
        );
        let interval = if game { GAME_INTERVAL } else { IDLE_INTERVAL };
        if let Some((previous, at)) = &self.last {
            if *previous == signature && at.elapsed() < interval {
                return;
            }
        }
        systemv(&format!(
            "sys.azenith-profilesettings hyper sync {} '{focused}'",
            game as u8
        ));
        self.last = Some((signature, Instant::now()));
    }

    /// Daemon shutdown: thermal services and touch values go back to normal.
    pub fn stop() {
        systemv("sys.azenith-profilesettings hyper stop");
    }
}
