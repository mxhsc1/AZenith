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

package zx.azenith.ui.record

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentValues
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import zx.azenith.R

private const val TAG = "ZXScreenRecord"
private const val CHANNEL_ID = "zx_screen_record"
private const val NOTIFICATION_ID = 4207

private const val MAX_LONG_EDGE = 1920
private const val VIDEO_FPS = 60
private const val VIDEO_BIT_RATE = 16_000_000
private const val SAMPLE_RATE = 48_000
private const val AUDIO_BIT_RATE = 192_000
private const val BYTES_PER_FRAME = 4 // 16 bit stereo
private const val AUDIO_CHUNK = 8192

/**
 * Records the screen together with what apps are playing. Audio comes from
 * playback capture only; no microphone source is ever opened.
 */
class ScreenRecordService : Service() {

    enum class State { IDLE, STARTING, RECORDING, FINISHING, FAILED }

    companion object {
        const val ACTION_STOP = "zx.azenith.record.STOP"
        const val EXTRA_CODE = "code"
        const val EXTRA_DATA = "data"

        @Volatile var state = State.IDLE
        @Volatile var lastSaved = false
        @Volatile private var active: ScreenRecordService? = null

        val isActive get() = state == State.RECORDING || state == State.FINISHING

        fun stop() {
            active?.requestStop()
        }
    }

    private var projection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var surface: Surface? = null
    private var videoCodec: MediaCodec? = null
    private var audioCodec: MediaCodec? = null
    private var audioRecord: AudioRecord? = null
    private var muxer: MediaMuxer? = null
    private var file: ParcelFileDescriptor? = null
    private var uri: Uri? = null
    private var videoThread: Thread? = null
    private var audioThread: Thread? = null

    private val stopping = AtomicBoolean(false)
    private val muxerReady = CountDownLatch(1)
    private val muxerLock = Any()
    private var tracks = 0
    @Volatile private var wroteVideo = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            requestStop()
            return START_NOT_STICKY
        }
        if (active != null) return START_NOT_STICKY

        @Suppress("DEPRECATION")
        val data = intent?.getParcelableExtra<Intent>(EXTRA_DATA)
        val code = intent?.getIntExtra(EXTRA_CODE, Activity.RESULT_CANCELED) ?: Activity.RESULT_CANCELED
        try {
            // Android 14 requires the foreground service before the projection.
            startForeground(
                NOTIFICATION_ID,
                buildNotification(),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            )
            begin(code, requireNotNull(data))
        } catch (e: Exception) {
            Log.e(TAG, "recording failed to start", e)
            active = null
            release()
            discardFile()
            state = State.FAILED
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        requestStop()
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Screen recording", NotificationManager.IMPORTANCE_LOW)
        )
        val stopIntent = PendingIntent.getService(
            this,
            0,
            Intent(this, ScreenRecordService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Screen recording")
            .addAction(Notification.Action.Builder(null, "Stop", stopIntent).build())
            .setOngoing(true)
            .build()
    }

    @SuppressLint("MissingPermission")
    private fun begin(code: Int, data: Intent) {
        val session = getSystemService(MediaProjectionManager::class.java)
            .getMediaProjection(code, data) ?: error("no media projection")
        projection = session
        session.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() = requestStop()
        }, Handler(Looper.getMainLooper()))

        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        getSystemService(DisplayManager::class.java)
            .getDisplay(Display.DEFAULT_DISPLAY)
            .getRealMetrics(metrics)
        val scale = minOf(1f, MAX_LONG_EDGE.toFloat() / maxOf(metrics.widthPixels, metrics.heightPixels))
        val width = (metrics.widthPixels * scale).toInt() / 16 * 16
        val height = (metrics.heightPixels * scale).toInt() / 16 * 16

        val videoFormat = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        videoFormat.setInteger(
            MediaFormat.KEY_COLOR_FORMAT,
            MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface
        )
        videoFormat.setInteger(MediaFormat.KEY_BIT_RATE, VIDEO_BIT_RATE)
        videoFormat.setInteger(MediaFormat.KEY_FRAME_RATE, VIDEO_FPS)
        videoFormat.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
        videoFormat.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L)
        // A 120 Hz game must not double the encoder's work.
        videoFormat.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, VIDEO_FPS.toFloat())
        val video = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        videoCodec = video
        video.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        surface = video.createInputSurface()
        video.start()

        val capture = AudioPlaybackCaptureConfiguration.Builder(session)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val pcm = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
            .build()
        val minBuffer = AudioRecord.getMinBufferSize(
            SAMPLE_RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT
        )
        val record = AudioRecord.Builder()
            .setAudioFormat(pcm)
            .setBufferSizeInBytes(maxOf(minBuffer * 4, 65536))
            .setAudioPlaybackCaptureConfig(capture)
            .build()
        audioRecord = record

        val audioFormat = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 2)
        audioFormat.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        audioFormat.setInteger(MediaFormat.KEY_BIT_RATE, AUDIO_BIT_RATE)
        audioFormat.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, AUDIO_CHUNK * 2)
        val audio = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        audioCodec = audio
        audio.configure(audioFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        audio.start()

        val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
        val values = ContentValues().apply {
            put(MediaStore.Video.Media.DISPLAY_NAME, "AZenith_$stamp.mp4")
            put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
            put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES)
            put(MediaStore.Video.Media.IS_PENDING, 1)
        }
        val target = contentResolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values)
            ?: error("cannot create the video file")
        uri = target
        val descriptor = contentResolver.openFileDescriptor(target, "rw") ?: error("cannot open the video file")
        file = descriptor
        muxer = MediaMuxer(descriptor.fileDescriptor, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

        virtualDisplay = session.createVirtualDisplay(
            "AZenithRecord", width, height, metrics.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, null
        )
        record.startRecording()
        // Set before the workers start so either of them can end the session.
        active = this
        state = State.RECORDING

        videoThread = thread(name = "zx-record-video") {
            runCatching { drainVideo(video) }.onFailure { Log.e(TAG, "video failed", it) }
            requestStop()
        }
        audioThread = thread(name = "zx-record-audio") {
            runCatching { encodeAudio(record, audio) }.onFailure { Log.e(TAG, "audio failed", it) }
            requestStop()
        }
    }

    /** Both tracks must be added before the muxer can start. */
    private fun addTrack(format: MediaFormat): Int {
        val track = synchronized(muxerLock) {
            val index = requireNotNull(muxer).addTrack(format)
            if (++tracks == 2) {
                requireNotNull(muxer).start()
                muxerReady.countDown()
            }
            index
        }
        check(muxerReady.await(3, TimeUnit.SECONDS)) { "muxer did not start" }
        return track
    }

    /** Writes one encoded buffer and reports whether it was the last one. */
    private fun write(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo, track: Int): Boolean {
        val buffer = codec.getOutputBuffer(index)
        val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
        if (!isConfig && info.size > 0 && buffer != null && track >= 0) {
            synchronized(muxerLock) { requireNotNull(muxer).writeSampleData(track, buffer, info) }
            if (codec === videoCodec) wroteVideo = true
        }
        codec.releaseOutputBuffer(index, false)
        return info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
    }

    private fun drainVideo(codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        var track = -1
        var endSentAt = 0L
        while (true) {
            if (stopping.get() && endSentAt == 0L) {
                codec.signalEndOfInputStream()
                endSentAt = System.currentTimeMillis()
            }
            val index = codec.dequeueOutputBuffer(info, 10_000)
            if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                track = addTrack(codec.outputFormat)
            } else if (index >= 0 && write(codec, index, info, track)) {
                return
            }
            if (endSentAt != 0L && System.currentTimeMillis() - endSentAt > 2_000L) return
        }
    }

    private fun encodeAudio(record: AudioRecord, codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        var track = -1
        var frames = 0L
        var baseUs = -1L
        var endSentAt = 0L
        while (true) {
            if (endSentAt == 0L) {
                val inputIndex = codec.dequeueInputBuffer(10_000)
                if (inputIndex >= 0) {
                    val input = requireNotNull(codec.getInputBuffer(inputIndex))
                    input.clear()
                    val read = if (stopping.get()) 0 else record.read(input, minOf(input.capacity(), AUDIO_CHUNK))
                    val size = maxOf(read, 0)
                    val chunkFrames = size / BYTES_PER_FRAME
                    val startUs = System.nanoTime() / 1000 - chunkFrames * 1_000_000L / SAMPLE_RATE
                    if (baseUs < 0) baseUs = startUs
                    var timeUs = baseUs + frames * 1_000_000L / SAMPLE_RATE
                    // Count samples for smooth timing, but follow the clock across gaps.
                    if (startUs - timeUs > 100_000L) {
                        baseUs += startUs - timeUs
                        timeUs = startUs
                    }
                    val end = stopping.get()
                    codec.queueInputBuffer(
                        inputIndex, 0, size, timeUs,
                        if (end) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
                    )
                    frames += chunkFrames
                    if (end) endSentAt = System.currentTimeMillis()
                }
            }
            var index = codec.dequeueOutputBuffer(info, if (endSentAt == 0L) 0 else 10_000)
            while (index != MediaCodec.INFO_TRY_AGAIN_LATER) {
                if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    track = addTrack(codec.outputFormat)
                } else if (index >= 0 && write(codec, index, info, track)) {
                    return
                }
                index = codec.dequeueOutputBuffer(info, 0)
            }
            if (endSentAt != 0L && System.currentTimeMillis() - endSentAt > 2_000L) return
        }
    }

    private fun requestStop() {
        if (active !== this || !stopping.compareAndSet(false, true)) return
        state = State.FINISHING
        thread(name = "zx-record-finish") {
            videoThread?.join(5_000)
            audioThread?.join(5_000)
            var saved = false
            synchronized(muxerLock) {
                if (tracks == 2) saved = runCatching { muxer?.stop() }.isSuccess && wroteVideo
            }
            release()
            if (saved) {
                uri?.let {
                    val done = ContentValues().apply { put(MediaStore.Video.Media.IS_PENDING, 0) }
                    runCatching { contentResolver.update(it, done, null, null) }
                }
            } else {
                discardFile()
            }
            lastSaved = saved
            active = null
            state = State.IDLE
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    private fun release() {
        runCatching { virtualDisplay?.release() }
        runCatching { audioRecord?.stop() }
        runCatching { audioRecord?.release() }
        runCatching { videoCodec?.stop() }
        runCatching { videoCodec?.release() }
        runCatching { audioCodec?.stop() }
        runCatching { audioCodec?.release() }
        runCatching { surface?.release() }
        runCatching { muxer?.release() }
        runCatching { file?.close() }
        runCatching { projection?.stop() }
    }

    private fun discardFile() {
        uri?.let { runCatching { contentResolver.delete(it, null, null) } }
    }
}
