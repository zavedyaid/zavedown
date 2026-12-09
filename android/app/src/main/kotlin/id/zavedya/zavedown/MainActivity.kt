package id.zavedya.zavedown

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaScannerConnection
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors

/**
 * Hosts the native channels: slide -> video encoding (MediaCodec), video+audio
 * remuxing (MediaMuxer) and APK delta patching (bsdiff). All of them take
 * seconds to a minute, so they never run on the UI thread; every result is
 * posted back to the main looper once the file is written.
 */
class MainActivity : FlutterActivity() {

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pendingPick: MethodChannel.Result? = null
    private var pendingFallback: String? = null

    /** Teks yang dikirim dari share sheet / shortcut, menunggu diambil Dart. */
    private var pendingShare: String? = null
    private var pendingShortcut: String? = null
    private var shareChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "renderSlides") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val paths = call.argument<List<String>>("paths")
                val output = call.argument<String>("output")
                val seconds = call.argument<Int>("secondsPerSlide") ?: 2
                if (paths.isNullOrEmpty() || output.isNullOrEmpty()) {
                    result.error("bad-args", "paths/output kosong", null)
                    return@setMethodCallHandler
                }
                worker.execute {
                    try {
                        SlideshowEncoder.render(paths, output, seconds)
                        main.post { result.success(output) }
                    } catch (t: Throwable) {
                        main.post {
                            result.error("encode-failed", t.message ?: t.toString(), null)
                        }
                    }
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MUX_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "remux") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val video = call.argument<String>("video")
                val audio = call.argument<String>("audio")
                val output = call.argument<String>("output")
                if (video.isNullOrEmpty() || audio.isNullOrEmpty() || output.isNullOrEmpty()) {
                    result.error("bad-args", "video/audio/output kosong", null)
                    return@setMethodCallHandler
                }
                worker.execute {
                    try {
                        MediaMux.remux(video, audio, output)
                        main.post { result.success(output) }
                    } catch (t: Throwable) {
                        main.post {
                            result.error("mux-failed", t.message ?: t.toString(), null)
                        }
                    }
                }
            }

        // Share sheet + app shortcuts: kirim link dari app lain langsung ke
        // ZaveDown, atau buka fitur lewat long-press ikon.
        val share = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL)
        shareChannel = share
        share.setMethodCallHandler { call, result ->
            when (call.method) {
                "take" -> {
                    result.success(
                        mapOf("text" to pendingShare, "shortcut" to pendingShortcut),
                    )
                    pendingShare = null
                    pendingShortcut = null
                }
                else -> result.notImplemented()
            }
        }
        captureIntent(intent)

        // Delta updates: the Dart side rebuilds the APK (bspatch in pure Dart);
        // it only needs the path of the APK this build was installed from.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "baseApk") {
                    result.success(ApkPatch.installedApk(applicationContext))
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PICK_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "pickVideo") {
                    pickVideo(result)
                } else if (call.method == "pickImage") {
                    pickImage(result)
                } else if (call.method == "pickAudio") {
                    pickAudio(result)
                } else if (call.method == "cutout") {
                    cutout(call.argument<String>("path"), result)
                } else {
                    result.notImplemented()
                }
            }

        // Folder simpan publik: /storage/emulated/0/Download/ZaveDown.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "downloadsDir" -> downloadsDir(
                        call.argument<Boolean>("prompt") ?: false,
                        call.argument<String>("kind"),
                        result,
                    )
                    "storageStatus" -> result.success(storageStatus())
                    "requestPermissions" -> {
                        requestStoragePermission()
                        result.success(storageStatus())
                    }
                    "openAllFilesSettings" -> {
                        openAllFilesSettings()
                        result.success(true)
                    }
                    "scanMedia" -> {
                        scanMedia(call.argument<String>("path"), result)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Izin simpan: Android 11+ pakai "akses semua file" (MANAGE_EXTERNAL_STORAGE),
     * Android 6–10 pakai WRITE_EXTERNAL_STORAGE. Dipanggil saat app baru dibuka
     * (bukan pas mau simpan) supaya user tidak kaget di tengah unduhan.
     */
    private fun storageStatus(): Map<String, Any> {
        val granted = when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> Environment.isExternalStorageManager()
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ->
                checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                    PackageManager.PERMISSION_GRANTED
            else -> true
        }
        return mapOf(
            "granted" to granted,
            // Android 11+ tidak punya dialog runtime: satu-satunya jalan lewat Settings.
            "viaSettings" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R),
            "sdk" to Build.VERSION.SDK_INT,
        )
    }

    private fun requestStoragePermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (!Environment.isExternalStorageManager()) openAllFilesSettings()
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_STORAGE,
            )
        }
    }

    /**
     * Returns the absolute path of the public ZaveDown folder for [kind]:
     * image -> Pictures/ZaveDown, video -> Movies/ZaveDown, audio ->
     * Music/ZaveDown, files (null) -> Download/ZaveDown. Pictures/Movies/Music
     * are the folders the Gallery app scans, so downloads show up there;
     * Download alone never appears in the Gallery.
     *
     * The app calls this again after the user comes back from Settings, so a
     * permission error is a prompt, not a dead end.
     */
    private fun downloadsDir(prompt: Boolean, kind: String?, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (!Environment.isExternalStorageManager()) {
                if (prompt) openAllFilesSettings()
                result.error("permission", "Izinkan akses semua file", null)
                return
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                if (prompt) {
                    requestPermissions(
                        arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                        REQ_STORAGE,
                    )
                }
                result.error("permission", "Izinkan penyimpanan", null)
                return
            }
        }
        try {
            // Media (image/video/audio) ke folder yang dipindai Galeri; files ke Download.
            val base = when (kind) {
                "image" -> Environment.DIRECTORY_PICTURES
                "video" -> Environment.DIRECTORY_MOVIES
                "audio" -> Environment.DIRECTORY_MUSIC
                else -> Environment.DIRECTORY_DOWNLOADS
            }
            val dir = File(
                Environment.getExternalStoragePublicDirectory(base),
                "ZaveDown",
            )
            if (!dir.exists() && !dir.mkdirs()) {
                result.error("mkdir", "Tidak bisa membuat ${dir.absolutePath}", null)
                return
            }
            result.success(dir.absolutePath)
        } catch (t: Throwable) {
            result.error("storage", t.message ?: t.toString(), null)
        }
    }

    private fun scanMedia(path: String?, result: MethodChannel.Result) {
        if (path.isNullOrBlank()) {
            result.error("bad-args", "path kosong", null)
            return
        }
        val file = File(path)
        if (!file.isFile || !file.exists()) {
            result.error("not-found", "File tidak ditemukan", null)
            return
        }
        try {
            val mime = getMimeType(path)
            MediaScannerConnection.scanFile(
                applicationContext,
                arrayOf(file.absolutePath),
                if (mime != null) arrayOf(mime) else null,
            ) { _, uri ->
                main.post {
                    result.success(uri?.toString())
                    // Also broadcast for older devices
                    if (uri == null) {
                        val intent = Intent(Intent.ACTION_MEDIA_SCANNER_SCAN_FILE, Uri.fromFile(file))
                        applicationContext.sendBroadcast(intent)
                    }
                }
            }
        } catch (t: Throwable) {
            result.error("scan-failed", t.message ?: t.toString(), null)
        }
    }

    /** Mime type dari ekstensi, dipakai MediaScannerConnection supaya Galeri
     *  langsung mengenali file sebagai image/video/audio. */
    private fun getMimeType(path: String): String? {
        val ext = path.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            "bmp" -> "image/bmp"
            "heic", "heif" -> "image/heic"
            "avif" -> "image/avif"
            "mp4" -> "video/mp4"
            "mkv" -> "video/x-matroska"
            "webm" -> "video/webm"
            "mov" -> "video/quicktime"
            "avi" -> "video/x-msvideo"
            "m4v" -> "video/x-m4v"
            "3gp" -> "video/3gpp"
            "mp3" -> "audio/mpeg"
            "m4a" -> "audio/mp4"
            "aac" -> "audio/aac"
            "ogg", "oga" -> "audio/ogg"
            "opus" -> "audio/opus"
            "wav" -> "audio/wav"
            "flac" -> "audio/flac"
            "zip" -> "application/zip"
            "apk" -> "application/vnd.android.package-archive"
            else -> null
        }
    }

    private fun openAllFilesSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName"),
                ),
            )
        } catch (_: Throwable) {
            try {
                startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            } catch (_: Throwable) {
                // No settings screen: the Dart side falls back to app storage.
            }
        }
    }

    /**
     * Potong orang dari foto (ML Kit selfie segmentation, model ikut APK).
     * Hasilnya PNG transparan seukuran foto (maks 1024 px sisi panjang) yang
     * dipakai poster supaya kartu lagu bisa berada DI BELAKANG karakter.
     */
    private fun cutout(path: String?, result: MethodChannel.Result) {
        if (path.isNullOrEmpty()) {
            result.error("bad-arg", "Path foto kosong", null)
            return
        }
        val src = try {
            BitmapFactory.decodeFile(path)
        } catch (_: Throwable) {
            null
        }
        if (src == null) {
            result.error("decode", "Tidak bisa membaca foto", null)
            return
        }
        worker.execute {
            try {
                val longSide = maxOf(src.width, src.height)
                val scale = if (longSide > 1024) 1024f / longSide else 1f
                val bmp = if (scale < 1f) {
                    Bitmap.createScaledBitmap(
                        src,
                        (src.width * scale).toInt().coerceAtLeast(1),
                        (src.height * scale).toInt().coerceAtLeast(1),
                        true,
                    )
                } else {
                    src
                }

                val options = com.google.mlkit.vision.segmentation.selfie
                    .SelfieSegmenterOptions.Builder()
                    .setDetectorMode(
                        com.google.mlkit.vision.segmentation.selfie
                            .SelfieSegmenterOptions.SINGLE_IMAGE_MODE,
                    )
                    .build()
                val segmenter = com.google.mlkit.vision.segmentation.Segmentation
                    .getClient(options)
                val image = com.google.mlkit.vision.common.InputImage.fromBitmap(bmp, 0)

                segmenter.process(image)
                    .addOnSuccessListener { mask ->
                        try {
                            val w = bmp.width
                            val h = bmp.height
                            val px = IntArray(w * h)
                            bmp.getPixels(px, 0, w, 0, 0, w, h)

                            val mw = mask.width
                            val mh = mask.height
                            // Mask dari ML Kit berupa ByteBuffer of float (0..1 per piksel).
                            val fb = mask.buffer.asFloatBuffer()
                            val conf = FloatArray(mw * mh)
                            fb.get(conf)

                            for (y in 0 until h) {
                                val my = (y.toFloat() / h * mh).toInt().coerceIn(0, mh - 1)
                                for (x in 0 until w) {
                                    val mx = (x.toFloat() / w * mw).toInt().coerceIn(0, mw - 1)
                                    val c = conf[my * mw + mx]
                                    // Tepi dibuat lembut supaya tidak bergerigi.
                                    val a = when {
                                        c <= 0.35f -> 0
                                        c >= 0.65f -> 255
                                        else -> (((c - 0.35f) / 0.30f) * 255f).toInt()
                                    }
                                    val i = y * w + x
                                    px[i] = if (a == 0) 0 else (px[i] and 0x00FFFFFF) or (a shl 24)
                                }
                            }

                            val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                            out.setPixels(px, 0, w, 0, 0, w, h)
                            val file = File(cacheDir, "cutout-${System.currentTimeMillis()}.png")
                            FileOutputStream(file).use {
                                out.compress(Bitmap.CompressFormat.PNG, 100, it)
                            }
                            out.recycle()
                            main.post { result.success(file.absolutePath) }
                        } catch (t: Throwable) {
                            main.post {
                                result.error("cutout", t.message ?: "gagal memotong", null)
                            }
                        }
                    }
                    .addOnFailureListener { e ->
                        main.post {
                            result.error("cutout", e.message ?: "tidak ada orang di foto", null)
                        }
                    }
            } catch (t: Throwable) {
                main.post { result.error("cutout", t.message ?: "gagal", null) }
            }
        }
    }

    override fun onDestroy() {
        worker.shutdownNow()
        pendingPick?.let { it.error("destroyed", "Activity ditutup", null) }
        pendingPick = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureIntent(intent)
    }

    /**
     * Share sheet ("Bagikan ke ZaveDown") dan shortcut long-press ikon.
     * Teks disimpan sampai Dart meminta lewat channel `take`, jadi tidak
     * hilang walau engine belum siap saat intent masuk.
     */
    private fun captureIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action == Intent.ACTION_SEND) {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!text.isNullOrBlank()) {
                pendingShare = text
                shareChannel?.invokeMethod("sharedText", text)
            }
            return
        }
        if (action.startsWith(SHORTCUT_PREFIX)) {
            val id = action.removePrefix(SHORTCUT_PREFIX)
            pendingShortcut = id
            shareChannel?.invokeMethod("shortcut", id)
        }
    }

    /**
     * Opens the system picker (no permission needed) and copies the chosen
     * file into the cache dir so Dart can stream it as a real file.
     */
    private fun pickVideo(result: MethodChannel.Result) = pickMedia("video/*", "video.mp4", "Pilih video", result)

    private fun pickImage(result: MethodChannel.Result) = pickMedia("image/*", "image.jpg", "Pilih foto", result)

    /** Lagu untuk Studio Lirik (mp3/m4a/wav/flac/ogg). */
    private fun pickAudio(result: MethodChannel.Result) = pickMedia("audio/*", "audio.mp3", "Pilih audio", result)

    private fun pickMedia(
        mime: String,
        fallbackName: String,
        title: String,
        result: MethodChannel.Result,
    ) {
        if (pendingPick != null) {
            result.error("busy", "Masih memilih file", null)
            return
        }
        pendingPick = result
        pendingFallback = fallbackName
        val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
            type = mime
            addCategory(Intent.CATEGORY_OPENABLE)
        }
        startActivityForResult(Intent.createChooser(intent, title), REQ_PICK)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK) return
        val result = pendingPick ?: return
        pendingPick = null
        val fallback = pendingFallback ?: "file"
        pendingFallback = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        try {
            val name = displayName(uri) ?: fallback
            val target = File(cacheDir, "picked-${System.currentTimeMillis()}-$name")
            val input = contentResolver.openInputStream(uri)
                ?: throw IllegalStateException("Tidak bisa membaca file")
            input.use { source -> target.outputStream().use { source.copyTo(it) } }
            result.success(
                mapOf(
                    "path" to target.absolutePath,
                    "name" to name,
                    "size" to target.length(),
                ),
            )
        } catch (t: Throwable) {
            result.error("pick-failed", t.message ?: t.toString(), null)
        }
    }

    private fun displayName(uri: Uri): String? {
        return try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && cursor.moveToFirst()) cursor.getString(index) else null
            }
        } catch (_: Throwable) {
            null
        }
    }

    companion object {
        private const val CHANNEL = "id.zavedya.zavedown/slideshow"
        private const val MUX_CHANNEL = "id.zavedya.zavedown/mux"
        private const val PICK_CHANNEL = "id.zavedya.zavedown/picker"
        private const val UPDATE_CHANNEL = "id.zavedya.zavedown/update"
        private const val STORAGE_CHANNEL = "id.zavedya.zavedown/storage"
        private const val SHARE_CHANNEL = "id.zavedya.zavedown/share"
        private const val SHORTCUT_PREFIX = "id.zavedya.zavedown.SHORTCUT."
        private const val REQ_PICK = 4711
        private const val REQ_STORAGE = 4712
    }
}

