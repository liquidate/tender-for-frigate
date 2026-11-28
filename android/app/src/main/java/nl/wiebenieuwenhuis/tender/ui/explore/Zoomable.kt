package nl.wiebenieuwenhuis.tender.ui.explore

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.unit.IntSize
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import nl.wiebenieuwenhuis.tender.app.Prefs

/**
 * One step of a pinch, as in a photo viewer: zooms by `zoom` around the fingers' `centroid` (in the
 * box's pixels) and moves along with them by `pan`, so what was between the fingers stays there.
 * Keeps the content covering the box. For content drawn with `graphicsLayer` scale and translation
 * around its centre.
 *
 * `aspect`: the picture's shape when it is shown fitted in the box with black bars (a video). Panning
 * then stops at the picture's edges instead of the bars, and a picture zoomed past the bars fills the box.
 */
fun pinchStep(scale: Float, offset: Offset, centroid: Offset, pan: Offset, zoom: Float, size: IntSize, maxScale: Float,
              aspect: Float? = null): Pair<Float, Offset> {
    val next = (scale * zoom).coerceIn(1f, maxOf(maxScale, fillScale(size, aspect) * 3))
    if (next <= 1f) return 1f to Offset.Zero
    val c = centroid - Offset(size.width / 2f, size.height / 2f)
    val o = c - (c - pan - offset) * (next / scale)
    return next to clampOffset(o, next, size, aspect)
}

/** The picture's size at scale 1: fitted in the box, or the box itself. */
fun pictureSize(size: IntSize, aspect: Float?): Size {
    val w = size.width.toFloat(); val h = size.height.toFloat()
    if (aspect == null || aspect <= 0f || w <= 0f || h <= 0f) return Size(w, h)
    return if (w / h > aspect) Size(h * aspect, h) else Size(w, w / aspect)
}

/** The scale at which the picture covers the box. */
fun fillScale(size: IntSize, aspect: Float?): Float {
    val p = pictureSize(size, aspect)
    if (p.width <= 0f || p.height <= 0f) return 1f
    return maxOf(size.width / p.width, size.height / p.height)
}

/** Covering the box where the picture is larger than it, centred where it is not. */
fun clampOffset(o: Offset, scale: Float, size: IntSize, aspect: Float?): Offset {
    val p = pictureSize(size, aspect)
    val maxX = maxOf(0f, (p.width * scale - size.width) / 2)
    val maxY = maxOf(0f, (p.height * scale - size.height) / 2)
    return Offset(o.x.coerceIn(-maxX, maxX), o.y.coerceIn(-maxY, maxY))
}

/** The part of the picture on screen: left edge and width, 0...1 of its width. */
fun visibleSpan(scale: Float, offset: Offset, size: IntSize, aspect: Float?): Pair<Float, Float> {
    val w = pictureSize(size, aspect).width * scale
    if (w <= 0f) return 0f to 1f
    val span = minOf(1f, size.width / w)
    val left = ((w / 2 - offset.x - size.width / 2f) / w).coerceIn(0f, 1f - span)
    return left to span
}

/**
 * Cameras much wider than 16:9 (a 180-degree panoramic camera is about 3.3:1). On a phone held
 * upright they get a 16:9 box, filled and panned sideways, instead of a strip a third as tall.
 * Whether a camera starts filled is remembered per camera; filled is the default.
 */
object Panorama {
    fun isPanoramic(aspect: Float) = aspect > 2.2f
    const val BOX_ASPECT = 16f / 9f
    fun fills(camera: String) = Prefs.bool("panoramaFill.$camera", true)
    fun setFills(camera: String, on: Boolean) { if (fills(camera) != on) Prefs.setBool("panoramaFill.$camera", on) }
}

/** Where the filled view is in the panorama: a thin track with the visible part lit. */
@Composable
fun PanoramaPosition(left: Float, span: Float, modifier: Modifier = Modifier) {
    Box(modifier.width(64.dp).height(3.dp).clip(RoundedCornerShape(2.dp)).background(Color.White.copy(alpha = 0.25f))) {
        Box(Modifier.fillMaxHeight().fillMaxWidth(span.coerceAtLeast(0.12f)).offset(x = 64.dp * left)
            .clip(RoundedCornerShape(2.dp)).background(Color.White.copy(alpha = 0.9f)))
    }
}

/**
 * Pinch and pan, calling `onStep` with the fingers' centroid, pan and zoom for each move. Two
 * fingers always; one finger only while `zoomed()`. An event in which a finger goes down or lifts
 * is skipped: the centroid leaps there (to the finger that stays), and following it would throw
 * the picture aside when one finger is lifted while zooming and panning at once.
 */
suspend fun PointerInputScope.detectPinch(zoomed: () -> Boolean, onStep: (centroid: Offset, pan: Offset, zoom: Float) -> Unit) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false)
        do {
            val event = awaitPointerEvent()
            val fingers = event.changes.count { it.pressed }
            val settled = event.changes.none { it.pressed != it.previousPressed }
            if (fingers >= 2 || (fingers == 1 && zoomed())) {
                if (settled) onStep(event.calculateCentroid(), event.calculatePan(), event.calculateZoom())
                // Also while a finger lands or lifts: the screen around it must not start scrolling
                // (or see a tap) in the middle of a pinch.
                event.changes.forEach { if (it.positionChanged()) it.consume() }
            }
        } while (event.changes.any { it.pressed })
    }
}

/**
 * Pinch to zoom a picture, drag to move it while zoomed, double-tap to zoom in or back out.
 * A single finger on an unzoomed picture is left alone, so the screen around it still scrolls.
 * `onTap`: a single tap (a video's controls).
 */
fun Modifier.zoomable(maxScale: Float = 5f, onTap: (() -> Unit)? = null): Modifier = composed {
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    this
        .clipToBounds()
        .pointerInput(Unit) {
            detectPinch({ scale > 1f }) { centroid, pan, zoom ->
                pinchStep(scale, offset, centroid, pan, zoom, size, maxScale).let { (s, o) -> scale = s; offset = o }
            }
        }
        .pointerInput(Unit) {
            detectTapGestures(onTap = onTap?.let { f -> { _ -> f() } }, onDoubleTap = { at ->
                // In on the tapped spot, or back out.
                if (scale > 1f) { scale = 1f; offset = Offset.Zero }
                else pinchStep(1f, Offset.Zero, at, Offset.Zero, 2.5f, size, maxScale).let { (s, o) -> scale = s; offset = o }
            })
        }
        .graphicsLayer {
            scaleX = scale; scaleY = scale
            translationX = offset.x; translationY = offset.y
        }
}
