package com.forestgis.vn.forest_gis

import android.app.Activity
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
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

                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            val apkUri = FileProvider.getUriForFile(
                                context,
                                "${context.packageName}.fileprovider",
                                file
                            )
                            setDataAndType(apkUri, "application/vnd.android.package-archive")
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION
                        }
                        context.startActivity(intent)
                        result.success(true)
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
