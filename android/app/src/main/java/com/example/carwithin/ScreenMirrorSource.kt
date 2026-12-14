package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.DisplayMetrics

/**
 * 把手机屏幕镜像到仪表：MediaProjection → VirtualDisplay → ImageReader，
 * 每帧转成 Bitmap 后按比例居中画进 800×480 的编码画布。
 * 仪表不支持触摸，所以这里只做「看」，操作都在手机上完成。
 */
internal class ScreenMirrorSource(
    context: Context,
    private val projection: MediaProjection,
) : MirrorSession.FrameSource {

    private val thread = HandlerThread("carwithin-mirror").also { it.start() }
    private val handler = Handler(thread.looper)
    private val imageReader: ImageReader
    private val virtualDisplay: VirtualDisplay?

    private var frame: Bitmap? = null
    private var pending: Bitmap? = null
    private val lock = Any()
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private var updates = 0L
    private val area = android.graphics.RectF()

    val width: Int
    val height: Int

    init {
        val metrics = context.resources.displayMetrics
        val real = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            runCatching {
                val wm = context.getSystemService(android.view.WindowManager::class.java)
                val bounds = wm.maximumWindowMetrics.bounds
                bounds.width() to bounds.height()
            }.getOrDefault(metrics.widthPixels to metrics.heightPixels)
        } else {
            @Suppress("DEPRECATION")
            metrics.widthPixels to metrics.heightPixels
        }
        width = real.first
        height = real.second
        val density = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) metrics.densityDpi else metrics.densityDpi
        imageReader = ImageReader.newInstance(width, height, android.graphics.PixelFormat.RGBA_8888, 3)
        imageReader.setOnImageAvailableListener({ reader -> onImage(reader) }, handler)
        virtualDisplay = projection.createVirtualDisplay(
            "CarWithinMirror",
            width, height, density,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            imageReader.surface, null, handler,
        )
    }

    private fun onImage(reader: ImageReader) {
        val image = try { reader.acquireLatestImage() } catch (_: Exception) { null } ?: return
        try {
            val plane = image.planes[0]
            val buffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val rowPixels = rowStride / pixelStride
            val bitmap = Bitmap.createBitmap(rowPixels, image.height, Bitmap.Config.ARGB_8888)
            bitmap.copyPixelsFromBuffer(buffer)
            val cropped = if (rowPixels == image.width) bitmap
                else Bitmap.createBitmap(bitmap, 0, 0, image.width, image.height)
            synchronized(lock) {
                pending?.recycle()
                pending = cropped
            }
        } catch (_: Throwable) {
            // 掉帧不致命，下一帧继续
        } finally {
            runCatching { image.close() }
        }
    }

    override fun draw(canvas: Canvas, paint: Paint, frameIndex: Int): Boolean {
        val newest = synchronized(lock) {
            pending?.also { pending = null; frame?.recycle(); frame = it } ?: frame
        } ?: return false
        canvas.drawColor(Color.BLACK)
        val scale = minOf(canvas.width.toFloat() / newest.width, canvas.height.toFloat() / newest.height)
        val w = newest.width * scale
        val h = newest.height * scale
        val left = (canvas.width - w) / 2f
        val top = (canvas.height - h) / 2f
        area.set(left, top, left + w, top + h)
        canvas.drawBitmap(newest, null, area, this.paint)
        updates++
        return true
    }

    override fun hasFreshFrame(): Boolean = true
    override fun freshFrame(): Boolean = true
    override fun freshFrames(): Long = updates

    override fun close() {
        runCatching { virtualDisplay?.release() }
        runCatching { imageReader.close() }
        synchronized(lock) {
            pending?.recycle(); pending = null
            frame?.recycle(); frame = null
        }
        runCatching { thread.quitSafely() }
    }
}
