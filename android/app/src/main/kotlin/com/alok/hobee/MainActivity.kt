package com.alok.hobee

import android.app.PendingIntent
import android.content.ContentValues
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.content.ComponentName
import android.content.Intent
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.graphics.Bitmap
import android.media.MediaCodec
import android.media.MediaMetadataRetriever
import android.media.MediaExtractor
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.view.WindowManager
import android.webkit.CookieManager
import android.content.ActivityNotFoundException
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

// FragmentActivity: the fingerprint / face prompt (local_auth) needs it.
class MainActivity : FlutterFragmentActivity(), SensorEventListener {
    // Settings -> Redlib: asks SecuRDP for its app-link key (links set to "Only apps I allow"). SecuRDP asks you first.
    private var keyResult: MethodChannel.Result? = null
    private val keyRequest = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        val res = keyResult ?: return@registerForActivityResult
        keyResult = null
        val data = r.data
        val key = data?.getStringExtra("app.securdp.extra.KEY")
        when {
            key != null -> res.success(mapOf("key" to key))
            else -> res.success(mapOf("error" to (data?.getStringExtra("app.securdp.extra.ERROR") ?: "SecuRDP gave no key")))
        }
    }
    // Settings -> Hide Hobees: flip face down, or covered and dark. Sensors are read only while Hobees is on screen.
    private var hideChannel: MethodChannel? = null
    private var hideFlip = false
    private var hideDark = false
    private var flipMs = 500L
    private var darkMs = 1000L
    private var hidden = false // already asked to hide since the last resume
    private var faceDownSince = 0L
    private var darkSince = 0L
    private var lux = Float.MAX_VALUE
    private var near = false
    private val sensorManager by lazy { getSystemService(Context.SENSOR_SERVICE) as SensorManager }
    // Light and proximity only report changes: once covered, a pocket sends nothing more, so a timer ends the wait.
    private val handler by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }
    private val darkDone = Runnable { if (!hidden && hideDark && darkSince != 0L) hide("dark") }

    private fun startSensors() {
        sensorManager.unregisterListener(this)
        handler.removeCallbacks(darkDone)
        faceDownSince = 0L; darkSince = 0L; lux = Float.MAX_VALUE; near = false
        if (hideFlip) sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
            sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
        }
        if (hideDark) {
            sensorManager.getDefaultSensor(Sensor.TYPE_LIGHT)?.let { sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
            sensorManager.getDefaultSensor(Sensor.TYPE_PROXIMITY)?.let { sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
        }
    }

    override fun onResume() {
        super.onResume()
        hidden = false
        if (hideFlip || hideDark) startSensors()
    }

    override fun onPause() {
        sensorManager.unregisterListener(this)
        handler.removeCallbacks(darkDone)
        super.onPause()
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    override fun onSensorChanged(e: SensorEvent) {
        if (hidden) return
        val now = android.os.SystemClock.elapsedRealtime()
        when (e.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> {
                // Screen facing the table: gravity pulls along -z, the phone lies flat.
                val down = e.values[2] < -8.0f && kotlin.math.abs(e.values[0]) < 2.5f && kotlin.math.abs(e.values[1]) < 2.5f
                faceDownSince = if (down) (if (faceDownSince == 0L) now else faceDownSince) else 0L
                if (faceDownSince != 0L && now - faceDownSince >= flipMs) hide("flip")
            }
            Sensor.TYPE_LIGHT -> lux = e.values[0]
            Sensor.TYPE_PROXIMITY -> near = e.values[0] < kotlin.math.min(e.sensor.maximumRange, 5f)
        }
        if (hideDark && e.sensor.type != Sensor.TYPE_ACCELEROMETER) {
            val hasProximity = sensorManager.getDefaultSensor(Sensor.TYPE_PROXIMITY) != null
            // Covered and dark (a pocket, a hand over it), not just a dim room.
            val dark = lux < 3f && (near || !hasProximity && lux < 1f)
            if (dark && darkSince == 0L) {
                darkSince = now
                handler.postDelayed(darkDone, darkMs)
            } else if (!dark && darkSince != 0L) {
                darkSince = 0L
                handler.removeCallbacks(darkDone)
            }
        }
    }

    // A link shared to Hobees (through ShareActivity), until Dart takes it on start or resume.
    private var shared: String? = null

    private fun keepShared(i: Intent?) {
        if (i == null || i.action != Intent.ACTION_SEND) return
        // Reopened from recents: the share was already handled when it first came in.
        if (i.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        shared = i.getStringExtra(Intent.EXTRA_TEXT)?.take(2000)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        keepShared(intent)
    }

    private fun hide(why: String) {
        hidden = true
        // Straight to the background; Dart locks the app (when the lock is on) at the same moment.
        hideChannel?.invokeMethod("hide", why)
        moveTaskToBack(true)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        keepShared(intent)
        // Settings -> Updates: hands a downloaded Hobees release to Android's installer, which asks you first.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/update").setMethodCallHandler { call, result ->
            if (call.method != "install") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                // First time: Android's own "Install unknown apps" switch for Hobees.
                startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                result.success("permission")
                return@setMethodCallHandler
            }
            val file = File(call.argument<String>("path") ?: "")
            val main = Handler(Looper.getMainLooper())
            Thread {
                try {
                    val installer = packageManager.packageInstaller
                    val id = installer.createSession(PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL))
                    installer.openSession(id).use { s ->
                        FileInputStream(file).use { input ->
                            s.openWrite("hobees.apk", 0, file.length()).use { out ->
                                input.copyTo(out)
                                s.fsync(out)
                            }
                        }
                        val flags = PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                        val pending = PendingIntent.getBroadcast(this, id, Intent(this, UpdateReceiver::class.java), flags)
                        s.commit(pending.intentSender)
                    }
                    main.post { result.success("started") }
                } catch (e: Exception) {
                    main.post { result.error("install", e.message, null) }
                }
            }.start()
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/share").setMethodCallHandler { call, result ->
            if (call.method == "take") {
                result.success(shared)
                shared = null
            } else {
                result.notImplemented()
            }
        }
        hideChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/hide").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "configure" -> {
                        hideFlip = call.argument<Boolean>("flip") ?: false
                        hideDark = call.argument<Boolean>("dark") ?: false
                        flipMs = (call.argument<Int>("flipMs") ?: 500).toLong()
                        darkMs = (call.argument<Int>("darkMs") ?: 1000).toLong()
                        if (hideFlip || hideDark) startSensors() else { sensorManager.unregisterListener(this@MainActivity); handler.removeCallbacks(darkDone) }
                        result.success(null)
                    }
                    "sensors" -> result.success(mapOf(
                        "accelerometer" to (sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER) != null),
                        "light" to (sensorManager.getDefaultSensor(Sensor.TYPE_LIGHT) != null),
                        "proximity" to (sensorManager.getDefaultSensor(Sensor.TYPE_PROXIMITY) != null)))
                    "moveToBack" -> {
                        moveTaskToBack(true)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        // Perf samples (pace log): where the memory is, in MB (Android's own split, as in dumpsys meminfo).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/perf").setMethodCallHandler { call, result ->
            if (call.method == "mem") {
                val mi = android.os.Debug.MemoryInfo()
                android.os.Debug.getMemoryInfo(mi)
                fun mb(k: String) = (mi.getMemoryStat(k)?.toIntOrNull() ?: 0) / 1024
                result.success(mapOf(
                    "java" to mb("summary.java-heap"), "native" to mb("summary.native-heap"), "code" to mb("summary.code"),
                    "stack" to mb("summary.stack"), "graphics" to mb("summary.graphics"), "other" to mb("summary.private-other"),
                    "system" to mb("summary.system"), "pss" to mi.totalPss / 1024, "swap" to mb("summary.total-swap")))
            } else {
                result.notImplemented()
            }
        }
        // App lock's "Hide in recent apps": FLAG_SECURE blanks the app-switcher preview and blocks screenshots.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/window").setMethodCallHandler { call, result ->
            if (call.method == "secure") {
                if (call.arguments == true) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
        // Panic profile: deleting it removes its settings, which the Flutter settings API can't reach from
        // your own profile. Only the panic profile's prefix is accepted.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/space").setMethodCallHandler { call, result ->
            val prefix = call.arguments as? String
            if (call.method == "dropPrefs" && prefix != null && prefix.matches(Regex("hobeesP[1-9][0-9]*\\."))) {
                val sp = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                val e = sp.edit()
                for (k in sp.all.keys) if (k.startsWith(prefix)) e.remove(k)
                e.commit()
                result.success(null)
            } else if (call.method == "restart") {
                // Switching profiles: a fresh process, so nothing of the old profile stays in memory.
                startActivity(Intent.makeRestartActivityTask(ComponentName(this, MainActivity::class.java)))
                Runtime.getRuntime().exit(0)
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/securdp").setMethodCallHandler { call, result ->
            when (call.method) {
                "requestKey" -> {
                    keyResult?.success(mapOf("error" to "replaced by a newer request"))
                    keyResult = result
                    val i = Intent("app.securdp.action.REQUEST_LINK_KEY")
                        .putExtra("app.securdp.extra.LINK", call.argument<String>("link"))
                        .putExtra("app.securdp.extra.PORT", call.argument<Int>("port") ?: 0)
                    try {
                        keyRequest.launch(i)
                    } catch (e: ActivityNotFoundException) {
                        keyResult = null
                        result.success(mapOf("error" to "SecuRDP isn't installed, or too old to hand out keys"))
                    }
                }
                else -> result.notImplemented()
            }
        }
        // Reddit session login (Phase 7): read the cookies the in-app login page set (webview_flutter can't).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/web").setMethodCallHandler { call, result ->
            when (call.method) {
                "cookies" -> result.success(CookieManager.getInstance().getCookie(call.argument<String>("url")!!))
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/media").setMethodCallHandler { call, result ->
            Thread {
                try {
                    when (call.method) {
                        "sdk" -> runOnUiThread { result.success(Build.VERSION.SDK_INT) }
                        "mux" -> {
                            mux(call.argument<String>("video")!!, call.argument<String>("audio")!!, call.argument<String>("out")!!)
                            runOnUiThread { result.success(true) }
                        }
                        "frames" -> {
                            val r = frames(call.argument<String>("path")!!,
                                call.argument<List<Int>>("spots") ?: listOf(10, 40, 70, 90))
                            runOnUiThread { result.success(r) }
                        }
                        "poster" -> {
                            val r = poster(call.argument<String>("path")!!, null, call.argument<Int>("width") ?: 360)
                            runOnUiThread { result.success(r) }
                        }
                        "posterUrl" -> {
                            val r = poster(call.argument<String>("url")!!, call.argument<Map<String, String>>("headers") ?: emptyMap(),
                                call.argument<Int>("width") ?: 360)
                            runOnUiThread { result.success(r) }
                        }
                        "save" -> {
                            val uri = save(call.argument<String>("path")!!, call.argument<String>("name")!!,
                                call.argument<String>("mime")!!, call.argument<Boolean>("video")!!)
                            runOnUiThread { result.success(uri) }
                        }
                        "zip" -> {
                            val uri = zip(call.argument<List<String>>("paths")!!, call.argument<List<String>>("names")!!,
                                call.argument<String>("name")!!)
                            runOnUiThread { result.success(uri) }
                        }
                        "download" -> {
                            val path = call.argument<String>("path")!!
                            val uri = toDownloads(call.argument<String>("name")!!, call.argument<String>("mime")!!) { o ->
                                FileInputStream(path).use { it.copyTo(o) }
                            }
                            runOnUiThread { result.success(uri) }
                        }
                        "unzip" -> {
                            val names = unzip(call.argument<String>("src")!!, call.argument<String>("dir")!!)
                            runOnUiThread { result.success(names) }
                        }
                        else -> runOnUiThread { result.notImplemented() }
                    }
                } catch (e: Exception) {
                    runOnUiThread { result.error("ERR", e.toString(), null) }
                }
            }.start()
        }
    }

    /** Merge a video-only mp4 and an audio-only mp4 (Reddit DASH tracks) into one mp4, no re-encode. */
    private fun mux(video: String, audio: String, out: String) {
        val muxer = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        val ve = MediaExtractor().apply { setDataSource(video) }
        val ae = MediaExtractor().apply { setDataSource(audio) }
        fun pick(ex: MediaExtractor, prefix: String): Int {
            for (i in 0 until ex.trackCount) {
                val m = ex.getTrackFormat(i).getString(android.media.MediaFormat.KEY_MIME) ?: ""
                if (m.startsWith(prefix)) { ex.selectTrack(i); return muxer.addTrack(ex.getTrackFormat(i)) }
            }
            return -1
        }
        val vt = pick(ve, "video/"); val at = pick(ae, "audio/")
        muxer.start()
        val buf = ByteBuffer.allocate(4 * 1024 * 1024)
        val info = MediaCodec.BufferInfo()
        for ((ex, t) in listOf(ve to vt, ae to at)) {
            if (t < 0) continue
            while (true) {
                val size = ex.readSampleData(buf, 0)
                if (size < 0) break
                info.offset = 0; info.size = size; info.presentationTimeUs = ex.sampleTime
                info.flags = if (ex.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                muxer.writeSampleData(t, buf, info)
                ex.advance()
            }
        }
        muxer.stop(); muxer.release(); ve.release(); ae.release()
    }

    /** True if a file with this name already exists in Pictures/ or Movies/. */
    private fun taken(coll: android.net.Uri, dir: String, name: String): Boolean {
        contentResolver.query(coll, arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?",
            arrayOf(name, "$dir/"), null)?.use { return it.count > 0 }
        return false
    }

    /** Adds _1, _2, ... before the extension until the name is free. */
    private fun freeName(base: String, exists: (String) -> Boolean): String {
        if (!exists(base)) return base
        val dot = base.lastIndexOf('.')
        val stem = if (dot > 0) base.substring(0, dot) else base
        val ext = if (dot > 0) base.substring(dot) else ""
        var n = 1
        while (exists("${stem}_$n$ext")) n++
        return "${stem}_$n$ext"
    }

    /** Save into plain Pictures/ or Movies/ via MediaStore (API 29+) or legacy public dir. No title or description is set. */
    private fun save(path: String, base: String, mime: String, video: Boolean): String {
        val dir = if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES
        if (Build.VERSION.SDK_INT >= 29) {
            val coll = if (video) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                       else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val name = freeName(base) { taken(coll, dir, it) }
            val v = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$dir/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(coll, v) ?: throw Exception("MediaStore insert failed")
            contentResolver.openOutputStream(uri)!!.use { o -> FileInputStream(path).use { it.copyTo(o) } }
            v.clear(); v.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, v, null, null)
            return uri.toString()
        } else {
            @Suppress("DEPRECATION")
            val d = Environment.getExternalStoragePublicDirectory(dir).apply { mkdirs() }
            val f = File(d, freeName(base) { File(d, it).exists() })
            File(path).copyTo(f, overwrite = true)
            MediaScannerConnection.scanFile(this, arrayOf(f.absolutePath), arrayOf(mime), null)
            return f.absolutePath
        }
    }

    /**
     * One .zip in Downloads/ with [paths] stored under [names] (Hobees gallery export). Stored, not compressed:
     * pictures and videos are already compressed, so this is fast and the zip is about the same size.
     */
    private fun zip(paths: List<String>, names: List<String>, base: String): String {
        fun write(o: OutputStream) {
            ZipOutputStream(BufferedOutputStream(o)).use { z ->
                z.setLevel(Deflater.NO_COMPRESSION)
                for (i in paths.indices) {
                    z.putNextEntry(ZipEntry(names[i]))
                    FileInputStream(paths[i]).use { it.copyTo(z) }
                    z.closeEntry()
                }
            }
        }
        return toDownloads(base, "application/zip", ::write)
    }

    /** Writes a new file named [base] (or "base (1)" and so on) into Downloads; returns its uri or path. */
    private fun toDownloads(base: String, mime: String, write: (OutputStream) -> Unit): String {
        val dir = Environment.DIRECTORY_DOWNLOADS
        if (Build.VERSION.SDK_INT >= 29) {
            val coll = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val name = freeName(base) { taken(coll, dir, it) }
            val v = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$dir/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(coll, v) ?: throw Exception("MediaStore insert failed")
            try {
                contentResolver.openOutputStream(uri)!!.use { write(it) }
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null) // no half-written zip left behind
                throw e
            }
            v.clear(); v.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, v, null, null)
            return uri.toString()
        } else {
            @Suppress("DEPRECATION")
            val d = Environment.getExternalStoragePublicDirectory(dir).apply { mkdirs() }
            val f = File(d, freeName(base) { File(d, it).exists() })
            try {
                FileOutputStream(f).use { write(it) }
            } catch (e: Exception) {
                f.delete()
                throw e
            }
            MediaScannerConnection.scanFile(this, arrayOf(f.absolutePath), arrayOf(mime), null)
            return f.absolutePath
        }
    }

    /**
     * Unpacks a Hobees backup ([src]: a content:// uri from the file picker or a file path) into [dir]. Only plain
     * file names at the top level are written, never paths, so an entry can't land outside [dir].
     */
    private fun unzip(src: String, dir: String): List<String> {
        val root = File(dir).canonicalFile
        val input = if (src.startsWith("content://")) contentResolver.openInputStream(android.net.Uri.parse(src))
                    else FileInputStream(src.removePrefix("file://"))
        val out = ArrayList<String>()
        ZipInputStream(BufferedInputStream(input ?: throw Exception("Can't open the file"))).use { z ->
            while (true) {
                val e = z.nextEntry ?: break
                val name = e.name
                if (e.isDirectory || name.contains('/') || name.contains('\\') || name.startsWith(".")) continue
                val f = File(root, name).canonicalFile
                if (f.parentFile != root) continue
                FileOutputStream(f).use { z.copyTo(it) }
                out.add(name)
            }
        }
        return out
    }

    /**
     * One JPEG frame [width] pixels wide from a local video file, or with [headers] from a web link (the
     * retriever reads only the parts it needs), for a grid tile when the post has no working picture. Taken a
     * tenth of the way in (the very first frame is often black); null when none can be read.
     */
    private fun poster(src: String, headers: Map<String, String>?, width: Int): ByteArray? {
        val r = MediaMetadataRetriever()
        try {
            if (headers == null) r.setDataSource(src) else r.setDataSource(src, headers)
            val ms = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val full = r.getFrameAtTime(ms * 100L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: r.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC) ?: return null
            val w = minOf(width, full.width)
            val h = maxOf(1, full.height * w / maxOf(1, full.width))
            val small = if (w == full.width) full else Bitmap.createScaledBitmap(full, w, h, true)
            val bytes = ByteArrayOutputStream()
            small.compress(Bitmap.CompressFormat.JPEG, 85, bytes)
            if (small !== full) small.recycle()
            full.recycle()
            return bytes.toByteArray()
        } catch (e: Exception) {
            return null
        } finally {
            try { r.release() } catch (e: Exception) { }
        }
    }

    /**
     * Small JPEG frames at [spots] percent of a local video file, for duplicate hashing. Returns
     * durationMs (0 if unknown) and one byte array per spot (empty when that frame could not be read).
     */
    private fun frames(path: String, spots: List<Int>): Map<String, Any> {
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(path)
            val ms = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val out = ArrayList<ByteArray>()
            if (ms > 0) {
                for (p in spots) {
                    val us = ms * 1000L * p / 100L
                    val full = r.getFrameAtTime(us, MediaMetadataRetriever.OPTION_CLOSEST)
                    if (full == null) { out.add(ByteArray(0)); continue }
                    val w = 64
                    val h = maxOf(1, full.height * w / maxOf(1, full.width))
                    val small = Bitmap.createScaledBitmap(full, w, h, true)
                    val bytes = ByteArrayOutputStream()
                    small.compress(Bitmap.CompressFormat.JPEG, 90, bytes)
                    if (small !== full) small.recycle()
                    full.recycle()
                    out.add(bytes.toByteArray())
                }
            }
            return mapOf("durationMs" to ms, "frames" to out)
        } finally {
            try { r.release() } catch (e: Exception) { }
        }
    }
}
