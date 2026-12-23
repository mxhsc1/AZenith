/*
 * Copyright (C) 2026-2027 Zexshia
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package zx.azenith.ui.sidepanel

import android.content.SharedPreferences
import com.topjohnwu.superuser.Shell
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import zx.azenith.ui.util.ConfigUtils

private const val APPLIED_DND = "zx_applied_dnd"
private const val APPLIED_GESTURES = "zx_applied_gestures"
private const val APPLIED_BRIGHTNESS = "zx_applied_brightness_mode"
private const val APPLIED_WIFI = "zx_applied_wifi_ll"
private const val APPLIED_COLOR = "zx_applied_color"

/**
 * Makes the side panel switches act on the system. Everything changed for a
 * game is recorded in preferences, so it is put back when the game is left,
 * even if the service was restarted in between.
 *
 * All functions block on root shell commands: call them off the main thread.
 */
class ZXSidePanelActions(
    private val state: ZXSidePanelStateHolder,
    private val prefs: SharedPreferences
) {
    private var recordPid = ""
    private var apiPackage = ""
    private var apiCheckedAtMs = 0L
    private var bypassCheckedAtMs = 0L

    private fun sh(command: String): String =
        Shell.cmd(command).exec().out.joinToString("\n").trim()

    private fun active(id: String) =
        state.antiInterference.any { it.id == id && it.active }

    /** [game] is the package the panel is showing over, or null outside games. */
    @Synchronized
    fun sync(game: String?) {
        val on = game != null
        dnd(on && active("dnd"))
        gestures(on && active("gestures"))
        brightnessLock(on && active("autobright"))
        wifiLowLatency(on && state.wifiLowLatency)
        color(on)
        if (on && active("calls")) rejectRingingCall()
        if (on && state.liveMonitor.enabled && state.liveMonitor.showApi) detectApi(game!!)
        refreshTools()
    }

    private fun dnd(want: Boolean) {
        val applied = prefs.getBoolean(APPLIED_DND, false)
        if (want && !applied) {
            // Leave a Do Not Disturb the user switched on themselves alone.
            if (sh("settings get global zen_mode") != "0") return
            sh("cmd notification set_dnd priority")
            prefs.edit().putBoolean(APPLIED_DND, true).apply()
        } else if (!want && applied) {
            sh("cmd notification set_dnd off")
            prefs.edit().remove(APPLIED_DND).apply()
        }
    }

    private fun gestures(want: Boolean) {
        val applied = prefs.getBoolean(APPLIED_GESTURES, false)
        if (want && !applied) {
            sh("cmd statusbar send-disable-flag home recents statusbar-expansion notification-peek")
            prefs.edit().putBoolean(APPLIED_GESTURES, true).apply()
        } else if (!want && applied) {
            sh("cmd statusbar send-disable-flag none")
            prefs.edit().remove(APPLIED_GESTURES).apply()
        }
    }

    private fun brightnessLock(want: Boolean) {
        val saved = prefs.getString(APPLIED_BRIGHTNESS, null)
        if (want && saved == null) {
            val mode = sh("settings get system screen_brightness_mode")
            sh("settings put system screen_brightness_mode 0")
            prefs.edit().putString(APPLIED_BRIGHTNESS, if (mode == "0") "0" else "1").apply()
        } else if (!want && saved != null) {
            sh("settings put system screen_brightness_mode $saved")
            prefs.edit().remove(APPLIED_BRIGHTNESS).apply()
        }
    }

    private fun wifiLowLatency(want: Boolean) {
        val applied = prefs.getBoolean(APPLIED_WIFI, false)
        if (want == applied) return
        sh("cmd wifi force-low-latency-mode " + if (want) "enabled" else "disabled")
        prefs.edit().putBoolean(APPLIED_WIFI, want).apply()
    }

    private fun rejectRingingCall() {
        if (sh("dumpsys telephony.registry | grep mCallState").contains("mCallState=1")) {
            sh("input keyevent KEYCODE_ENDCALL")
        }
    }

    private fun matrix(r: Float, g: Float, b: Float, lift: Float) {
        sh(
            "service call SurfaceFlinger 1015 i32 1 f $r f 0 f 0 f 0 f 0 f $g f 0 f 0 " +
                "f 0 f 0 f $b f 0 f $lift f $lift f $lift f 1"
        )
    }

    /** Per-game filter, RGB, saturation and contrast; the global scheme otherwise. */
    private fun color(inGame: Boolean) {
        var r = state.rgbRed / 100f
        var g = state.rgbGreen / 100f
        var b = state.rgbBlue / 100f
        var saturation = state.saturation / 100f
        var contrast = state.contrast / 100f
        var lift = 0f
        when (state.visualFilter) {
            "hdr" -> saturation *= 1.25f
            "night" -> {
                contrast *= 0.85f
                lift = 0.06f
            }
            "warm" -> {
                g *= 0.95f
                b *= 0.82f
            }
        }
        lift += 0.5f * (1f - contrast)
        r *= contrast
        g *= contrast
        b *= contrast

        val neutral = r == 1f && g == 1f && b == 1f && saturation == 1f && lift == 0f
        val applied = prefs.getString(APPLIED_COLOR, null)
        if (inGame && !neutral) {
            val wanted = "$r $g $b $saturation $lift"
            if (wanted == applied) return
            matrix(r, g, b, lift)
            sh("service call SurfaceFlinger 1022 f $saturation")
            prefs.edit().putString(APPLIED_COLOR, wanted).apply()
        } else if (applied != null) {
            val global = ConfigUtils.load().schemeConfig.split(" ").mapNotNull { it.toFloatOrNull() }
            val (gr, gg, gb, gs) = if (global.size >= 4) global else listOf(1000f, 1000f, 1000f, 1000f)
            matrix(gr / 1000f, gg / 1000f, gb / 1000f, 0f)
            sh("service call SurfaceFlinger 1022 f ${gs / 1000f}")
            prefs.edit().remove(APPLIED_COLOR).apply()
        }
    }

    /**
     * GpuService records per app whether it created a Vulkan swapchain or a
     * GLES context. Its statistics are cleared now and then, so a result is
     * kept until the game changes.
     */
    private fun detectApi(game: String) {
        if (game != apiPackage) {
            apiPackage = game
            apiCheckedAtMs = 0L
            state.graphicsApi = ""
        }
        if (state.graphicsApi == "Vulkan API") return
        val now = System.currentTimeMillis()
        if (now - apiCheckedAtMs < 5_000L) return
        apiCheckedAtMs = now
        var current = ""
        var vulkan = false
        var gles = false
        sh("dumpsys gpu --gpustats").lineSequence().forEach { raw ->
            val line = raw.trim()
            if (line.startsWith("appPackageName = ")) {
                current = line.substringAfter("= ").trim()
            } else if (current == game) {
                if (line == "createdVulkanSwapchain = 1") vulkan = true
                if (line == "createdGlesContext = 1") gles = true
            }
        }
        if (vulkan) state.graphicsApi = "Vulkan API"
        else if (gles) state.graphicsApi = "OpenGL API"
    }

    private fun setTool(id: String, on: Boolean) {
        val index = state.quickTools.indexOfFirst { it.id == id }
        if (index >= 0 && state.quickTools[index].active != on) {
            state.quickTools[index] = state.quickTools[index].copy(active = on)
        }
    }

    private fun refreshTools() {
        // screenrecord ends by itself after its time limit.
        if (recordPid.isNotEmpty() && !Shell.cmd("kill -0 $recordPid").exec().isSuccess) {
            recordPid = ""
        }
        setTool("record", recordPid.isNotEmpty())
        val now = System.currentTimeMillis()
        if (now - bypassCheckedAtMs >= 3_000L) {
            bypassCheckedAtMs = now
            setTool("bypass_charging", ConfigUtils.load().standbyChg)
        }
    }

    private fun stamp() = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())

    fun screenshot(): String {
        val dir = "/sdcard/Pictures/Screenshots"
        val file = "$dir/AZenith_${stamp()}.png"
        val ok = Shell.cmd("mkdir -p $dir && screencap -p $file").exec().isSuccess
        if (!ok) return "Screenshot failed"
        sh("am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file://$file")
        return "Screenshot saved to Pictures/Screenshots"
    }

    @Synchronized
    fun toggleRecording(): String {
        if (recordPid.isNotEmpty()) {
            sh("kill -INT $recordPid")
            recordPid = ""
            setTool("record", false)
            return "Recording saved to Movies"
        }
        val file = "/sdcard/Movies/AZenith_${stamp()}.mp4"
        val pid = sh("mkdir -p /sdcard/Movies; screenrecord $file >/dev/null 2>&1 & echo $!")
        if (pid.toIntOrNull() == null) return "Screen recording failed"
        recordPid = pid
        setTool("record", true)
        return "Recording started (no audio, 3 minute limit)"
    }

    fun toggleStandbyCharge(): String {
        val config = ConfigUtils.load(true)
        val turnOn = !config.standbyChg
        if (turnOn && (config.standbyPath.isBlank() || config.standbyPath == "NEED_SETUP")) {
            return "Set up Standby Charge in Tweaks first"
        }
        ConfigUtils.setBool("standby_chg", turnOn)
        setTool("bypass_charging", turnOn)
        return if (turnOn) "Standby Charge on" else "Standby Charge off"
    }
}
