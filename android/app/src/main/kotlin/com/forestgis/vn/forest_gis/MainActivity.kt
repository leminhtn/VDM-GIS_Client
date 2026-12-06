package com.forestgis.vn.forest_gis

import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.pdf.PdfRenderer
import android.media.ExifInterface
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.vdmgis.vn/app_installer"
    private val PDF_RENDER_CHANNEL = "com.vdmgis.vn/pdf_renderer"
    private val CAMERA_CHANNEL = "com.vdmgis.vn/camera"
    private val CAMERA_REQUEST_CODE = 2026
    private var pendingCameraResult: MethodChannel.Result? = null
    private var pendingPhotoFile: File? = null
    private val pdfExecutor = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "installApk") {
                val filePath = call.argument<String>("filePath")
                if (filePath != null) {
                    try {
                        val file = File(filePath)
                        if (!file.exists()) {
                            result.error("FILE_NOT_FOUND", "Tệp APK không tồn tại tại $filePath", null)
                            return@setMethodCallHandler
                        }

                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !packageManager.canRequestPackageInstalls()
                        ) {
                            val settingsIntent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            ).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(settingsIntent)
                            result.success("NEED_PERMISSION")
                            return@setMethodCallHandler
                        }

                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            val apkUri = FileProvider.getUriForFile(
                                this@MainActivity,
                                "${packageName}.fileprovider",
                                file
                            )
                            setDataAndType(apkUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(intent)
                        result.success("OK")
                    } catch (e: Exception) {
                        result.error("INSTALL_ERROR", e.localizedMessage, null)
                    }
                } else {
                    result.error("INVALID_PATH", "Đường dẫn tệp APK là null", null)
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PDF_RENDER_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "renderPdfPage") {
                val pdfPath = call.argument<String>("pdfPath")
                val outPngPath = call.argument<String>("outPngPath")
                val pageIndex = call.argument<Int>("pageIndex") ?: 0
                val maxDimension = call.argument<Int>("maxDimension") ?: 2400
                val cropLeft = call.argument<Double>("cropLeft") ?: 0.0
                val cropTop = call.argument<Double>("cropTop") ?: 0.0
                val cropRight = call.argument<Double>("cropRight") ?: 1.0
                val cropBottom = call.argument<Double>("cropBottom") ?: 1.0

                if (pdfPath == null || outPngPath == null) {
                    result.error("INVALID_ARGS", "Thiếu pdfPath hoặc outPngPath", null)
                    return@setMethodCallHandler
                }

                pdfExecutor.execute {
                    try {
                        val pdfFile = File(pdfPath)
                        if (!pdfFile.exists()) {
                            runOnUiThread { result.error("FILE_NOT_FOUND", "Không tìm thấy file PDF", null) }
                            return@execute
                        }

                        val pfd = ParcelFileDescriptor.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY)
                        pfd.use { descriptor ->
                            val renderer = PdfRenderer(descriptor)
                            renderer.use { pdfRenderer ->
                                if (pageIndex < 0 || pageIndex >= pdfRenderer.pageCount) {
                                    runOnUiThread { result.error("INVALID_PAGE", "Trang PDF không hợp lệ", null) }
                                    return@execute
                                }

                                val page = pdfRenderer.openPage(pageIndex)
                                page.use { pdfPage ->
                                    val pageW = pdfPage.width.toDouble()
                                    val pageH = pdfPage.height.toDouble()
                                    val scale = maxDimension.toDouble() / max(pageW, pageH)
                                    val renderW = max(1, (pageW * scale).roundToInt())
                                    val renderH = max(1, (pageH * scale).roundToInt())

                                    val fullBitmap = Bitmap.createBitmap(renderW, renderH, Bitmap.Config.ARGB_8888)
                                    try {
                                        val canvas = Canvas(fullBitmap)
                                        canvas.drawColor(Color.WHITE)
                                        pdfPage.render(fullBitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)

                                        val x0 = (cropLeft.coerceIn(0.0, 1.0) * renderW).roundToInt()
                                        val y0 = (cropTop.coerceIn(0.0, 1.0) * renderH).roundToInt()
                                        val x1 = (cropRight.coerceIn(0.0, 1.0) * renderW).roundToInt()
                                        val y1 = (cropBottom.coerceIn(0.0, 1.0) * renderH).roundToInt()

                                        val cropW = x1 - x0
                                        val cropH = y1 - y0
                                        val needsCrop = cropW > 10 && cropH > 10 && (cropW < renderW || cropH < renderH)

                                        val finalBitmap = if (needsCrop) {
                                            Bitmap.createBitmap(fullBitmap, x0, y0, cropW, cropH)
                                        } else {
                                            fullBitmap
                                        }

                                        try {
                                            val outFile = File(outPngPath)
                                            outFile.parentFile?.mkdirs()
                                            FileOutputStream(outFile).use { fos ->
                                                finalBitmap.compress(Bitmap.CompressFormat.PNG, 95, fos)
                                            }
                                            runOnUiThread { result.success(outFile.absolutePath) }
                                        } finally {
                                            if (finalBitmap !== fullBitmap) {
                                                finalBitmap.recycle()
                                            }
                                        }
                                    } finally {
                                        fullBitmap.recycle()
                                    }
                                }
                            }
                        }
                    } catch (e: Exception) {
                        runOnUiThread {
                            result.error("RENDER_ERROR", e.localizedMessage ?: "Lỗi render PDF", null)
                        }
                    }
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CAMERA_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "capturePhoto") {
                if (pendingCameraResult != null) {
                    result.error("CAMERA_BUSY", "Đang mở máy ảnh", null)
                    return@setMethodCallHandler
                }
                try {
                    val photoFile = File(cacheDir, "poi_capture_${System.currentTimeMillis()}.jpg")
                    val photoUri = FileProvider.getUriForFile(
                        context,
                        "${context.packageName}.fileprovider",
                        photoFile
                    )
                    val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
                        putExtra(MediaStore.EXTRA_OUTPUT, photoUri)
                        addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    pendingCameraResult = result
                    pendingPhotoFile = photoFile
                    startActivityForResult(intent, CAMERA_REQUEST_CODE)
                } catch (e: Exception) {
                    pendingCameraResult = null
                    pendingPhotoFile = null
                    result.error("CAMERA_ERROR", e.localizedMessage ?: "Không thể mở máy ảnh", null)
                }
            } else if (call.method == "stampAndSavePhoto") {
                val sourcePath = call.argument<String>("sourcePath")
                val lines = call.argument<List<String>>("lines") ?: emptyList()
                val fileName = call.argument<String>("fileName") ?: "DNKC_${System.currentTimeMillis()}.jpg"
                val internalOutPath = call.argument<String>("internalOutPath")

                if (sourcePath == null) {
                    result.error("INVALID_ARGS", "Thiếu đường dẫn ảnh gốc", null)
                    return@setMethodCallHandler
                }

                pdfExecutor.execute {
                    try {
                        val srcFile = File(sourcePath)
                        if (!srcFile.exists()) {
                            runOnUiThread { result.error("FILE_NOT_FOUND", "Không tìm thấy ảnh vừa chụp", null) }
                            return@execute
                        }

                        var bitmap = BitmapFactory.decodeFile(srcFile.absolutePath)
                            ?: throw Exception("Không đọc được dữ liệu ảnh")

                        // Xoay ảnh đúng chiều theo EXIF
                        val exif = ExifInterface(srcFile.absolutePath)
                        val orientation = exif.getAttributeInt(
                            ExifInterface.TAG_ORIENTATION,
                            ExifInterface.ORIENTATION_NORMAL
                        )
                        val angle = when (orientation) {
                            ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                            ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                            ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                            else -> 0f
                        }
                        if (angle != 0f) {
                            val matrix = Matrix().apply { postRotate(angle) }
                            val rotated = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
                            if (rotated !== bitmap) {
                                bitmap.recycle()
                                bitmap = rotated
                            }
                        }

                        val mutable = bitmap.copy(Bitmap.Config.ARGB_8888, true)
                        if (mutable !== bitmap) {
                            bitmap.recycle()
                        }

                        try {
                            val canvas = Canvas(mutable)
                            val w = mutable.width.toFloat()
                            val h = mutable.height.toFloat()

                            if (lines.isNotEmpty()) {
                                val fontSize = max(24f, w * 0.025f)
                                val padH = fontSize * 0.9f
                                val padV = fontSize * 0.7f
                                val lineHeight = fontSize * 1.38f

                                val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                                    color = Color.WHITE
                                    textSize = fontSize
                                    typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
                                    setShadowLayer(3f, 1.5f, 1.5f, Color.BLACK)
                                }

                                // Tự động xuống dòng nếu dòng quá dài so với chiều rộng ảnh
                                val maxTextWidth = w - padH * 3.0f
                                val wrappedLines = mutableListOf<String>()
                                for (rawLine in lines) {
                                    if (textPaint.measureText(rawLine) <= maxTextWidth) {
                                        wrappedLines.add(rawLine)
                                    } else {
                                        val words = rawLine.split(" ")
                                        var current = ""
                                        for (word in words) {
                                            val test = if (current.isEmpty()) word else "$current $word"
                                            if (textPaint.measureText(test) <= maxTextWidth) {
                                                current = test
                                            } else {
                                                if (current.isNotEmpty()) wrappedLines.add(current)
                                                current = word
                                            }
                                        }
                                        if (current.isNotEmpty()) wrappedLines.add(current)
                                    }
                                }

                                val boxHeight = padV * 2 + wrappedLines.size * lineHeight
                                val margin = max(16f, w * 0.02f)
                                val rect = RectF(
                                    margin,
                                    max(margin, h - boxHeight - margin),
                                    w - margin,
                                    h - margin
                                )

                                val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                                    color = Color.argb(180, 12, 24, 16)
                                }
                                canvas.drawRoundRect(rect, fontSize * 0.6f, fontSize * 0.6f, bgPaint)

                                val accentPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                                    color = Color.rgb(76, 175, 80)
                                }
                                canvas.drawRoundRect(
                                    RectF(rect.left, rect.top, rect.left + fontSize * 0.28f, rect.bottom),
                                    fontSize * 0.14f,
                                    fontSize * 0.14f,
                                    accentPaint
                                )

                                var y = rect.top + padV + fontSize
                                for ((idx, line) in wrappedLines.withIndex()) {
                                    textPaint.color = when {
                                        idx == 0 -> Color.rgb(129, 199, 132)
                                        line.startsWith("WGS 84") -> Color.rgb(128, 216, 255)
                                        line.startsWith("Tên Lô") -> Color.rgb(255, 235, 59)
                                        else -> Color.WHITE
                                    }
                                    canvas.drawText(line, rect.left + padH + fontSize * 0.35f, y, textPaint)
                                    y += lineHeight
                                }
                            }

                            // 1. Lưu bản nội bộ nếu có đường dẫn
                            var savedInternalPath = ""
                            if (internalOutPath != null && internalOutPath.isNotEmpty()) {
                                val outFile = File(internalOutPath)
                                outFile.parentFile?.mkdirs()
                                FileOutputStream(outFile).use { fos ->
                                    mutable.compress(Bitmap.CompressFormat.JPEG, 92, fos)
                                }
                                savedInternalPath = outFile.absolutePath
                            }

                            // 2. Lưu trực tiếp vào bộ nhớ điện thoại (Pictures/DNKC_GIS)
                            var gallerySaved = false
                            try {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                    val cv = ContentValues().apply {
                                        put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                                        put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg")
                                        put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/DNKC_GIS")
                                        put(MediaStore.Images.Media.IS_PENDING, 1)
                                    }
                                    val resolver = applicationContext.contentResolver
                                    val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv)
                                    if (uri != null) {
                                        resolver.openOutputStream(uri)?.use { os ->
                                            mutable.compress(Bitmap.CompressFormat.JPEG, 92, os)
                                        }
                                        cv.clear()
                                        cv.put(MediaStore.Images.Media.IS_PENDING, 0)
                                        resolver.update(uri, cv, null, null)
                                        gallerySaved = true
                                    }
                                } else {
                                    @Suppress("DEPRECATION")
                                    val picturesDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
                                    val appDir = File(picturesDir, "DNKC_GIS")
                                    appDir.mkdirs()
                                    val galleryFile = File(appDir, fileName)
                                    FileOutputStream(galleryFile).use { fos ->
                                        mutable.compress(Bitmap.CompressFormat.JPEG, 92, fos)
                                    }
                                    MediaScannerConnection.scanFile(
                                        applicationContext,
                                        arrayOf(galleryFile.absolutePath),
                                        arrayOf("image/jpeg"),
                                        null
                                    )
                                    gallerySaved = true
                                }
                            } catch (_: Exception) {}

                            runOnUiThread {
                                result.success(
                                    mapOf(
                                        "internalPath" to savedInternalPath,
                                        "gallerySaved" to gallerySaved,
                                        "displayPath" to "Pictures/DNKC_GIS/$fileName"
                                    )
                                )
                            }
                        } finally {
                            mutable.recycle()
                        }
                    } catch (e: Exception) {
                        runOnUiThread {
                            result.error("STAMP_ERROR", e.localizedMessage ?: "Lỗi xử lý ảnh", null)
                        }
                    }
                }
            } else {
                result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == CAMERA_REQUEST_CODE) {
            val res = pendingCameraResult
            val file = pendingPhotoFile
            pendingCameraResult = null
            pendingPhotoFile = null
            if (res != null) {
                if (resultCode == Activity.RESULT_OK && file != null && file.exists() && file.length() > 0) {
                    res.success(file.absolutePath)
                } else {
                    file?.delete()
                    res.success(null)
                }
            }
        }
    }

    override fun onDestroy() {
        pdfExecutor.shutdownNow()
        super.onDestroy()
    }
}
