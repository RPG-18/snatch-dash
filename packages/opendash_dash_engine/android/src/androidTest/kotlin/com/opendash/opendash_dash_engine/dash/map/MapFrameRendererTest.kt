package com.opendash.opendash_dash_engine.dash.map

import android.graphics.Bitmap
import android.graphics.Canvas
import android.location.Location
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.opendash.opendash_dash_engine.DashInputs
import com.opendash.opendash_dash_engine.Destination
import com.opendash.opendash_dash_engine.RouteGeometry
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class MapFrameRendererTest {
    @Test
    fun zoomChangeDuringSignatureTakesEffectOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.zoomOut() }
    }

    @Test
    fun horizontalPanDuringSignatureTakesEffectOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.panBy(20f, 0f) }
    }

    @Test
    fun verticalPanDuringSignatureTakesEffectOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.panBy(0f, 20f) }
    }

    @Test
    fun twoAxisPanDuringSignatureTakesEffectOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.panBy(20f, -20f) }
    }

    @Test
    fun recenterDuringSignatureClearsBothAxesOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.recenter() }
    }

    @Test
    fun followOnDuringSignatureClearsBothAxesOnNextFrame() = runBlocking {
        assertDeferredControlChange { it.setFollowMode(true) }
    }

    private suspend fun assertDeferredControlChange(change: (DashCameraState) -> Unit) {
        for (headingUp in listOf(false, true)) {
            val before = referenceFrame(headingUp) {}
            try {
                val after = referenceFrame(headingUp, change)
                try {
                    assertFalse("Control change must move visible route/pin pixels", before.sameAs(after))
                    var changed = false
                    val fixture = Fixture(headingUp) { camera ->
                        // Route contents stay immutable. Its hash evaluation orders a real control
                        // command after the signature sampled zoom/pan, before the raster camera.
                        val values = listOf(2)
                        object : AbstractList<Int>() {
                            override val size get() = values.size
                            override fun get(index: Int): Int = values[index]
                            override fun hashCode(): Int {
                                if (!changed) {
                                    changed = true
                                    change(camera)
                                }
                                return values.hashCode()
                            }
                        }
                    }
                    try {
                        fixture.prepare()
                        val current = fixture.frame()
                        try {
                            assertTrue("Command must land between signature and render", changed)
                            assertTrue(
                                "Current frame must keep sampled controls (headingUp=$headingUp)",
                                before.sameAs(current),
                            )
                        } finally {
                            current.recycle()
                        }
                        val next = fixture.frame()
                        try {
                            assertTrue(
                                "Next dirty frame must apply the deferred command (headingUp=$headingUp)",
                                after.sameAs(next),
                            )
                        } finally {
                            next.recycle()
                        }
                    } finally {
                        fixture.close()
                    }
                } finally {
                    after.recycle()
                }
            } finally {
                before.recycle()
            }
        }
    }

    private suspend fun referenceFrame(headingUp: Boolean, change: (DashCameraState) -> Unit): Bitmap {
        val fixture = Fixture(headingUp)
        try {
            change(fixture.camera)
            fixture.prepare()
            return fixture.frame()
        } finally {
            fixture.close()
        }
    }

    private class Fixture(
        headingUp: Boolean,
        jamFor: (DashCameraState) -> List<Int> = { listOf(2) },
    ) {
        val camera = DashCameraState(WIDTH, HEIGHT) { 0L }.apply {
            if (!headingUp) toggleHeadingUp()
            panBy(10f, -5f)
        }
        private val inputs = MutableStateFlow(inputs(jamFor(camera)))
        private val snapshots = MapSnapshotProvider(InstrumentationRegistry.getInstrumentation().targetContext)
        private val renderer = MapFrameRenderer(
            inputs, MutableStateFlow<Location?>(null), MutableStateFlow(false),
            camera, snapshots, OverlayRenderer(), WIDTH, HEIGHT, {},
        )

        suspend fun prepare() {
            // Real offline MapLibre projection, no network, packs, glyphs or API keys.
            snapshots.prepare(
                """{"version":8,"sources":{},"layers":[{"id":"background","type":"background","paint":{"background-color":"#eeeeee"}}]}""",
                WIDTH, HEIGHT,
            )
        }

        suspend fun frame(): Bitmap {
            assertTrue("A real MapLibre frame must land", renderer.advance(250L))
            return Bitmap.createBitmap(WIDTH, HEIGHT, Bitmap.Config.ARGB_8888).also {
                renderer.drawInto(Canvas(it))
            }
        }

        suspend fun close() {
            renderer.release()
            snapshots.release(snapshots.currentGeneration())
        }
    }

    companion object {
        private const val WIDTH = 526
        private const val HEIGHT = 300

        private fun inputs(jam: List<Int>) = DashInputs(
            dest = Destination(59.94, 30.31),
            route = RouteGeometry(
                points = listOf(GeoPoint(59.939, 30.308), GeoPoint(59.941, 30.312)),
                jam = jam,
            ),
        )
    }
}
