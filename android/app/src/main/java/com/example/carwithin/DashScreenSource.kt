package com.example.carwithin

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 自绘仪表画面：不再依赖 CarLife，直接画一块 800×480 的画面推给 RC401。
 * 目前是 v1 —— 大时钟 + 日期 + 三个占位功能块，先验证「自绘画面能上仪表」这条链路。
 */
internal class DashScreenSource : MirrorSession.FrameSource {
    private val timeFormat = SimpleDateFormat("HH:mm", Locale.CHINA)
    private val dateFormat = SimpleDateFormat("M 月 d 日 EEEE", Locale.CHINA)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        typeface = android.graphics.Typeface.DEFAULT_BOLD
    }
    private val dimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#B8C6D9")
        textSize = 22f
    }
    private val cardPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val area = RectF()
    private var bgShader: Shader? = null
    private var bgHeight = 0

    @Volatile private var lastSecond = -1L
    @Volatile private var lastDrawnSecond = -1L
    @Volatile private var updates = 0L

    override fun draw(canvas: Canvas, paint: Paint, frame: Int): Boolean {
        val now = System.currentTimeMillis()
        lastSecond = now / 1000
        drawBackground(canvas)
        drawClock(canvas, now)
        drawCards(canvas)
        lastDrawnSecond = lastSecond
        updates++
        return true
    }

    private fun drawBackground(canvas: Canvas) {
        if (bgShader == null || bgHeight != canvas.height) {
            bgShader = LinearGradient(
                0f, 0f, 0f, canvas.height.toFloat(),
                intArrayOf(Color.parseColor("#0B1B33"), Color.parseColor("#123A63")),
                null, Shader.TileMode.CLAMP,
            )
            bgHeight = canvas.height
        }
        paint.shader = bgShader
        canvas.drawRect(0f, 0f, canvas.width.toFloat(), canvas.height.toFloat(), paint)
        paint.shader = null

        // 细网格，避免整块纯色显得空
        val grid = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#1E3550")
            strokeWidth = 1f
        }
        val step = canvas.width / 16f
        var x = 0f
        while (x < canvas.width) { canvas.drawLine(x, 0f, x, canvas.height.toFloat(), grid); x += step }
        var y = 0f
        while (y < canvas.height) { canvas.drawLine(0f, y, canvas.width.toFloat(), y, grid); y += step }
    }

    private fun drawClock(canvas: Canvas, now: Long) {
        textPaint.textSize = 132f
        textPaint.color = Color.WHITE
        canvas.drawText(timeFormat.format(Date(now)), 48f, 150f, textPaint)
        textPaint.textSize = 34f
        canvas.drawText(dateFormat.format(Date(now)), 52f, 200f, textPaint)
    }

    private fun drawCards(canvas: Canvas) {
        val labels = arrayOf("导航", "音乐", "电话")
        val hints = arrayOf("搜索目的地", "播放控制", "接听 / 挂断")
        val cardWidth = (canvas.width - 48f * 2 - 24f * 2) / 3f
        val top = 250f
        val height = canvas.height - top - 48f
        for (i in labels.indices) {
            val left = 48f + i * (cardWidth + 24f)
            area.set(left, top, left + cardWidth, top + height)
            cardPaint.color = Color.parseColor("#1B3A5F")
            canvas.drawRoundRect(area, 22f, 22f, cardPaint)
            cardPaint.style = Paint.Style.STROKE
            cardPaint.strokeWidth = 2f
            cardPaint.color = Color.parseColor("#2F5C8A")
            canvas.drawRoundRect(area, 22f, 22f, cardPaint)
            cardPaint.style = Paint.Style.FILL

            textPaint.textSize = 40f
            canvas.drawText(labels[i], left + 28f, top + 74f, textPaint)
            dimPaint.textSize = 22f
            canvas.drawText(hints[i], left + 28f, top + 112f, dimPaint)
        }
    }

    override fun hasFreshFrame(): Boolean = true

    override fun freshFrame(): Boolean = true

    override fun freshFrames(): Long = updates

    override fun submitted() = Unit

    override fun observeFrames(listener: Runnable?): Boolean = false
}
