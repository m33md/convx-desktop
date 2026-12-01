/**
 * Convx Project (C) 2026
 * Licensed under GPL-3.0 | See git history for contributors
 */

package com.convx.desktop.player

import com.convx.desktop.core.AppDirs
import com.convx.desktop.core.Log
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import org.bytedeco.ffmpeg.global.avutil
import org.bytedeco.javacv.FFmpegFrameGrabber
import org.bytedeco.javacv.FrameGrabber
import java.io.File
import java.nio.FloatBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.math.PI
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.tan

/**
 * Loudness for songs YouTube gives no figure for: your own files, downloads from a module (FLAC,
 * Dolby's EAC3) and copies saved from one. Normalisation used to leave those as they were, so a
 * loud FLAC master and a quiet Atmos mix played next to each other at their own levels.
 *
 * Each file is measured once, as ITU-R BS.1770 does (K-weighting, 400 ms blocks, gating), decoded
 * to stereo as the player decodes it, so a surround mix is measured as it's heard. The result and
 * the file's peak are kept on disk by the file's path, size and date.
 */
object Loudness {
    private const val Tag = "Loudness"

    /** YouTube's loudness figure is how far a song is above this, in LUFS. */
    const val ReferenceLufs = -14.0

    /** Songs longer than this are measured from their first part only. */
    private const val MaxSeconds = 12 * 60

    @Serializable
    data class Measured(val lufs: Double, val peak: Double)

    private val json = Json { ignoreUnknownKeys = true }
    private val file by lazy { File(AppDirs.data, "loudness.json") }
    private val known: ConcurrentHashMap<String, Measured> by lazy {
        ConcurrentHashMap<String, Measured>().also { map ->
            runCatching { if (file.isFile) map.putAll(json.decodeFromString(Store, file.readText())) }
                .onFailure { Log.w(Tag, "Couldn't read the saved measurements: ${it.message}") }
        }
    }
    private val Store = MapSerializer(String.serializer(), Measured.serializer())
    private val pending = ConcurrentHashMap.newKeySet<String>()
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "convx-loudness").apply {
            isDaemon = true
            priority = Thread.MIN_PRIORITY
        }
    }

    private fun keyOf(file: File) = "${file.absolutePath}|${file.length()}|${file.lastModified()}"

    /** The measurement of [file] if it has one already. */
    fun known(file: File): Measured? = known[keyOf(file)]

    /** [file]'s measurement, measuring it now (on this thread) the first time. */
    fun of(file: File): Measured? = known(file) ?: measureAndKeep(file)

    /** Measures [file] in the background if it isn't yet, so it starts at the right level when it plays. */
    fun warm(file: File) {
        val key = keyOf(file)
        if (known.containsKey(key) || !pending.add(key)) return
        executor.execute {
            try {
                if (!known.containsKey(key)) measureAndKeep(file)
            } finally {
                pending.remove(key)
            }
        }
    }

    /**
     * The gain in dB that brings [measured] to YouTube's level, as the phone brings YouTube's songs
     * there: down by up to 15 dB, and up by up to 12 dB as far as the song's peak leaves room.
     */
    fun gainDb(measured: Measured): Double {
        val wanted = (ReferenceLufs - measured.lufs).coerceIn(-15.0, 12.0)
        val headroom = if (measured.peak > 1e-6) -20 * log10(measured.peak) - 0.5 else 12.0
        return wanted.coerceAtMost(max(headroom, 0.0))
    }

    private fun measureAndKeep(file: File): Measured? {
        val key = keyOf(file)
        known[key]?.let { return it }
        val started = System.currentTimeMillis()
        val measured = measure(file) ?: return null
        known[key] = measured
        Log.i(
            Tag,
            "${file.name}: ${"%.1f".format(measured.lufs)} LUFS, peak ${"%.1f".format(20 * log10(max(measured.peak, 1e-9)))} dBFS, " +
                "gain ${"%+.1f".format(gainDb(measured))} dB (${System.currentTimeMillis() - started} ms)",
        )
        synchronized(this) { save() }
        return measured
    }

    private fun save() {
        runCatching {
            val temp = File(this.file.parentFile, this.file.name + ".tmp")
            temp.writeText(json.encodeToString(Store, HashMap(known)))
            if (!temp.renameTo(this.file)) {
                this.file.delete()
                temp.renameTo(this.file)
            }
        }.onFailure { Log.w(Tag, "Couldn't save the measurements: ${it.message}") }
    }

    /** Integrated loudness (LUFS) and sample peak of [file], decoded to stereo at its own rate. */
    fun measure(file: File): Measured? {
        val grabber = FFmpegFrameGrabber(file.absolutePath)
        return try {
            grabber.sampleMode = FrameGrabber.SampleMode.FLOAT
            grabber.sampleFormat = avutil.AV_SAMPLE_FMT_FLT
            grabber.audioChannels = 2
            grabber.start()
            val rate = grabber.sampleRate.takeIf { it > 0 } ?: return null
            val meter = Meter(rate)
            val limit = MaxSeconds.toLong() * rate * 2
            var read = 0L
            while (read < limit) {
                val frame = grabber.grabSamples() ?: break
                val buffer = frame.samples?.firstOrNull() as? FloatBuffer ?: continue
                val count = buffer.limit() - buffer.position()
                meter.add(buffer, count)
                read += count
                if (Thread.currentThread().isInterrupted) return null
            }
            meter.result()
        } catch (e: Throwable) {
            Log.w(Tag, "Couldn't measure ${file.name}: ${e.message}")
            null
        } finally {
            runCatching { grabber.stop() }
            runCatching { grabber.release() }
        }
    }

    /** BS.1770's meter for interleaved stereo at [rate]: K-weighting, then gated 400 ms blocks. */
    internal class Meter(rate: Int) {
        private val shelf = Biquad.highShelf(rate, 1681.974450955533, 3.999843853973347, 0.7071752369554196)
        private val highPass = Biquad.highPass(rate, 38.13547087602444, 0.5003270373238773)
        private val shelfR = shelf.fresh()
        private val highPassR = highPass.fresh()
        private val step = rate / 10
        private var inStep = 0
        private var sum = 0.0
        private val steps = ArrayList<Double>()
        var peak = 0.0
            private set

        fun add(buffer: FloatBuffer, count: Int) {
            var i = buffer.position()
            val end = i + count - 1
            while (i < end) {
                val l = buffer.get(i).toDouble()
                val r = buffer.get(i + 1).toDouble()
                val al = kotlin.math.abs(l)
                val ar = kotlin.math.abs(r)
                if (al > peak) peak = al
                if (ar > peak) peak = ar
                val kl = highPass.run(shelf.run(l))
                val kr = highPassR.run(shelfR.run(r))
                sum += kl * kl + kr * kr
                if (++inStep == step) {
                    steps += sum / step
                    sum = 0.0
                    inStep = 0
                }
                i += 2
            }
        }

        fun result(): Measured? {
            if (steps.size < 4) return null
            // 400 ms blocks every 100 ms: four steps each.
            val blocks = DoubleArray(steps.size - 3) { (steps[it] + steps[it + 1] + steps[it + 2] + steps[it + 3]) / 4 }
            fun lufs(power: Double) = -0.691 + 10 * log10(max(power, 1e-12))
            val audible = blocks.filter { lufs(it) > -70.0 }
            if (audible.isEmpty()) return Measured(-70.0, peak)
            val relative = lufs(audible.average()) - 10.0
            val gated = audible.filter { lufs(it) > relative }
            return Measured(lufs(gated.ifEmpty { audible }.average()), peak)
        }
    }

    /** One second-order filter, direct form I. */
    internal class Biquad(private val b0: Double, private val b1: Double, private val b2: Double, private val a1: Double, private val a2: Double) {
        private var x1 = 0.0
        private var x2 = 0.0
        private var y1 = 0.0
        private var y2 = 0.0

        /** The same filter for another channel, with its own state. */
        fun fresh() = Biquad(b0, b1, b2, a1, a2)

        fun run(x: Double): Double {
            val y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1
            x1 = x
            y2 = y1
            y1 = y
            return y
        }

        companion object {
            /** BS.1770's first stage at any rate (its 48 kHz coefficients come out of these). */
            fun highShelf(rate: Int, f0: Double, gainDb: Double, q: Double): Biquad {
                val k = tan(PI * f0 / rate)
                val vh = 10.0.pow(gainDb / 20)
                val vb = vh.pow(0.4996667741545416)
                val a0 = 1 + k / q + k * k
                return Biquad(
                    (vh + vb * k / q + k * k) / a0,
                    2 * (k * k - vh) / a0,
                    (vh - vb * k / q + k * k) / a0,
                    2 * (k * k - 1) / a0,
                    (1 - k / q + k * k) / a0,
                )
            }

            fun highPass(rate: Int, f0: Double, q: Double): Biquad {
                val k = tan(PI * f0 / rate)
                val a0 = 1 + k / q + k * k
                return Biquad(1.0, -2.0, 1.0, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0)
            }
        }
    }

    /** Linear amplitude for [db]. */
    fun amplitude(db: Double): Float = 10.0.pow(db / 20).toFloat()
}
