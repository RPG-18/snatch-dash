package com.opendash.opendash_dash_engine.dash.map

import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * The camera the joystick drives, on the JVM.
 *
 * It had no tests until 2026-09-16 — it could not have any, because it read `SystemClock`
 * directly — and that is exactly how `setFollowMode(false)` spent its whole life as a silent
 * no-op: the flag was set and the very next frame put it back. Nothing in the app calls that
 * method yet, so nobody saw it either.
 */
class DashCameraStateTest {

    private var now = 10_000L
    private fun camera() = DashCameraState(frameWidth = 526, frameHeight = 300, clock = { now })

    private fun DashCameraState.pan() = FloatArray(2).also(::copyPanInto)

    private fun assertPan(cam: DashCameraState, x: Float, y: Float) {
        val pan = cam.pan()
        assertEquals(x, pan[0])
        assertEquals(y, pan[1])
    }

    // ── Follow mode and the manual window ────────────────────────────────

    @Test
    fun `turning follow off holds, and is not undone by the next frame`() {
        val cam = camera()
        cam.setFollowMode(false)

        assertFalse(cam.releasePanIfIdle(), "the frame right after the press changes nothing")
        assertFalse(cam.followMode)
        now += DashCameraState.MANUAL_IDLE_MS
        assertFalse(cam.releasePanIfIdle(), "and not on the boundary either")
        now += 1
        assertTrue(cam.releasePanIfIdle(), "only once the window has really passed")
        assertTrue(cam.followMode)
    }

    @Test
    fun `a pan starts the same window`() {
        val cam = camera()
        cam.panBy(20f, 0f)

        assertFalse(cam.followMode)
        assertPan(cam, 20f, 0f)
        now += DashCameraState.MANUAL_IDLE_MS + 1
        assertTrue(cam.releasePanIfIdle())
        // Follow means following: the pan goes with it, or the map would keep the rider's
        // offset while claiming to be centred on them.
        assertPan(cam, 0f, 0f)
    }

    @Test
    fun `follow on clears the pan immediately`() {
        val cam = camera()
        cam.panBy(20f, 30f)
        cam.setFollowMode(true)

        assertPan(cam, 0f, 0f)
        now += DashCameraState.MANUAL_IDLE_MS + 1
        assertFalse(cam.releasePanIfIdle(), "nothing left to release")
    }

    @Test
    fun `idle release cannot erase a pan queued during its eligibility check`() {
        assertCommandSurvivesIdleRelease(30f, -20f) { it.panBy(30f, -20f) }
    }

    @Test
    fun `idle release cannot erase follow off queued during its eligibility check`() {
        assertCommandSurvivesIdleRelease(0f, 0f) { it.setFollowMode(false) }
    }

    private fun assertCommandSurvivesIdleRelease(
        expectedX: Float,
        expectedY: Float,
        command: (DashCameraState) -> Unit,
    ) {
        val clock = ClockGate()
        val cam = DashCameraState(526, 300, clock::read)
        cam.panBy(20f, 10f)
        clock.now.addAndGet(DashCameraState.MANUAL_IDLE_MS + 1)
        clock.blockNext.set(true)
        val release = Worker("idle-release") { assertTrue(cam.releasePanIfIdle()) }
        var manual: Worker? = null
        try {
            assertTrue(clock.entered.await(5, TimeUnit.SECONDS), "release must enter eligibility check")
            manual = Worker("manual-command") { command(cam) }
            // A completed new command used to fit between eligibility and reset. Hold the
            // clock inside that check and prove it cannot commit there, without timing sleeps.
            manual.awaitBlocked()
        } finally {
            clock.resume.countDown()
            release.finish()
            manual?.finish()
        }
        assertFalse(cam.followMode, "new command must survive the old idle release")
        assertPan(cam, expectedX, expectedY)
        assertFalse(cam.releasePanIfIdle(), "new command starts a fresh eight-second window")
        clock.now.addAndGet(DashCameraState.MANUAL_IDLE_MS)
        assertFalse(cam.releasePanIfIdle(), "boundary is still manual")
        clock.now.incrementAndGet()
        assertTrue(cam.releasePanIfIdle())
        assertPan(cam, 0f, 0f)
    }

    @Test
    fun `pan reader waits for both axes of a manual command`() {
        val clock = ClockGate()
        val cam = DashCameraState(526, 300, clock::read)
        cam.panBy(5f, -7f)
        val sample = FloatArray(2)
        clock.blockNext.set(true)
        val writer = Worker("pan-command") { cam.panBy(30f, -20f) }
        var reader: Worker? = null
        try {
            assertTrue(clock.entered.await(5, TimeUnit.SECONDS))
            reader = Worker("pan-reader") { cam.copyPanInto(sample) }
            reader.awaitBlocked()
        } finally {
            clock.resume.countDown()
            writer.finish()
            reader?.finish()
        }
        assertEquals(35f, sample[0])
        assertEquals(-27f, sample[1])
        cam.recenter()
        // Caller-owned samples cannot change underneath a signature/render in progress.
        assertEquals(35f, sample[0])
        assertEquals(-27f, sample[1])
        cam.copyPanInto(sample)
        assertEquals(0f, sample[0])
        assertEquals(0f, sample[1])
    }

    @Test
    fun `pan reader waits for idle reset to clear both axes`() {
        val clock = ClockGate()
        val cam = DashCameraState(526, 300, clock::read)
        cam.panBy(30f, -40f)
        val sample = cam.pan()
        clock.now.addAndGet(DashCameraState.MANUAL_IDLE_MS + 1)
        clock.blockNext.set(true)
        val release = Worker("idle-reset") { assertTrue(cam.releasePanIfIdle()) }
        var reader: Worker? = null
        try {
            assertTrue(clock.entered.await(5, TimeUnit.SECONDS))
            reader = Worker("reset-reader") { cam.copyPanInto(sample) }
            reader.awaitBlocked()
        } finally {
            clock.resume.countDown()
            release.finish()
            reader?.finish()
        }
        assertEquals(0f, sample[0])
        assertEquals(0f, sample[1])
        assertTrue(cam.followMode)
    }

    @Test
    fun `recenter and follow on each clear a two axis pan`() {
        val cam = camera()
        cam.panBy(30f, -40f)
        cam.recenter()
        assertTrue(cam.followMode)
        assertPan(cam, 0f, 0f)
        cam.panBy(-30f, 40f)
        cam.setFollowMode(true)
        assertTrue(cam.followMode)
        assertPan(cam, 0f, 0f)
    }

    /** Pauses one clock read, placing a deterministic barrier inside a manual transaction. */
    private class ClockGate {
        val now = AtomicLong(10_000L)
        val blockNext = AtomicBoolean(false)
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)

        fun read(): Long {
            val value = now.get()
            if (blockNext.compareAndSet(true, false)) {
                entered.countDown()
                assertTrue(resume.await(5, TimeUnit.SECONDS), "clock gate must be released")
            }
            return value
        }
    }

    private class Worker(name: String, action: () -> Unit) {
        private val task = FutureTask<Unit> { action() }
        private val thread = Thread(task, name).apply {
            isDaemon = true
            start()
        }

        fun awaitBlocked() {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (thread.state != Thread.State.BLOCKED && thread.isAlive && System.nanoTime() < deadline) {
                Thread.yield()
            }
            assertEquals(Thread.State.BLOCKED, thread.state, "operation must wait for the manual transaction")
        }

        fun finish() {
            thread.join(5_000)
            assertFalse(thread.isAlive, "worker must finish after the gate opens")
            task.get(1, TimeUnit.SECONDS)
        }
    }

    // ── Bounds ───────────────────────────────────────────────────────────

    @Test
    fun `pan saturates at the bound instead of running away`() {
        val cam = camera()
        val max = 526 * DashCamera.MAX_PAN_FRACTION
        repeat(50) { cam.panBy(100f, 100f) }

        assertPan(cam, max, 300 * DashCamera.MAX_PAN_FRACTION)
    }

    @Test
    fun `zoom stops at both ends of the ladder`() {
        val cam = camera()
        assertEquals(DashCameraState.ZOOM_DEFAULT, cam.zoom)
        // The default IS the ceiling, so zooming in is inert until the rider zooms out —
        // by construction, not by fault. See ZOOM_DEFAULT.
        cam.zoomIn()
        assertEquals(DashCameraState.ZOOM_MAX, cam.zoom)

        repeat(50) { cam.zoomOut() }
        assertEquals(DashCameraState.ZOOM_MIN, cam.zoom, "the floor holds")
    }

    // ── What the dash is told about the zoom (задача 7.11) ──────────────

    @Test
    fun `a press that moves the camera reports Applied, and only that`() {
        val cam = camera()
        cam.zoomOut()                                   // off the ceiling first
        val step = cam.zoomOut()
        assertTrue(step.moved)
        assertFalse(step.atMax, "two steps below the ceiling is not the ceiling")
        assertFalse(step.atMin)
    }

    @Test
    fun `a press that lands on a stop reports both, because the camera did move`() {
        val cam = camera()
        // ZOOM_MAX..ZOOM_MIN is 500 hundredths at a step of 50, so the tenth press is the
        // one that arrives. Stop one short, and the next both moves AND lands on the stop.
        repeat(9) { cam.zoomOut() }
        assertTrue(cam.zoom > DashCameraState.ZOOM_MIN, "not there yet")
        val step = cam.zoomOut()
        assertEquals(DashCameraState.ZOOM_MIN, cam.zoom)
        assertTrue(step.moved, "it moved — 'Applied' is about the camera, not about the button")
        assertTrue(step.atMin)
        assertFalse(step.atMax)
    }

    @Test
    fun `a press into a stop reports the stop and NOT Applied`() {
        // The whole point of the packet: 110 zoom-out presses went into the floor on the
        // 2026-09-05 ride and the dash was told nothing about any of them.
        val cam = camera()
        repeat(50) { cam.zoomOut() }
        val step = cam.zoomOut()
        assertFalse(step.moved, "nothing moved, so the dash must not be told 'applied'")
        assertTrue(step.atMin)

        // And the same at the other end — where the FIRST press already lands, because
        // ZOOM_DEFAULT equals ZOOM_MAX.
        val fresh = camera()
        val up = fresh.zoomIn()
        assertFalse(up.moved)
        assertTrue(up.atMax)
    }

    @Test
    fun `the lower stop is the pack floor, not the constant`() {
        // A rider on z11-14 packs is at the stop at 11.00, whatever ZOOM_MIN says — the
        // dash has to grey the icon there, not 200 hundredths later.
        val cam = camera()
        assertEquals(1100, cam.applyPackFloor(11))
        repeat(8) { cam.zoomOut() }                     // 1500 → 1100 at a step of 50
        assertEquals(1100, cam.zoom)
        val step = cam.zoomOut()
        assertFalse(step.moved, "the pack floor stops it just as the constant would")
        assertTrue(step.atMin)
        assertTrue(cam.zoom > DashCameraState.ZOOM_MIN, "and the stop is genuinely above ZOOM_MIN")
    }

    @Test
    fun `a degenerate ladder cannot report both stops at once`() {
        // applyPackFloor takes a byte out of a pack header, and its own KDoc says that byte
        // is 0..255 rather than "something sensible". A pack claiming minzoom 15 collapses
        // the ladder onto ZOOM_MAX, where a direction-agnostic bound would tell the dash
        // "at the ceiling" and "at the floor" for the same press.
        val cam = camera()
        cam.applyPackFloor(15)
        assertEquals(DashCameraState.ZOOM_MAX, cam.zoom)

        val up = cam.zoomIn()
        assertTrue(up.atMax)
        assertFalse(up.atMin, "a zoom-in never reports the floor")

        val down = cam.zoomOut()
        assertTrue(down.atMin)
        assertFalse(down.atMax, "a zoom-out never reports the ceiling")
    }

    @Test
    fun `packs raise the floor and pull the current zoom up with it`() {
        val cam = camera()
        repeat(50) { cam.zoomOut() }
        assertEquals(DashCameraState.ZOOM_MIN, cam.zoom)

        // A rider still holding z11-14 packs: below 11.00 MapLibre has no tile to draw and
        // the dash goes blank rather than coarse.
        assertEquals(1100, cam.applyPackFloor(11))
        assertEquals(1100, cam.zoom, "a zoom below the new floor is lifted, not left to render nothing")
        cam.zoomOut()
        assertEquals(1100, cam.zoom, "and the floor holds afterwards")
    }

    @Test
    fun `a corrupt pack header cannot take the zoom buttons out`() {
        val cam = camera()
        // packMinZoom comes out of a PMTiles header, so its range is 0..255, not "sensible".
        // A floor above the ceiling would make the next coerceIn throw and kill both buttons
        // for the whole ride.
        assertEquals(DashCameraState.ZOOM_MAX, cam.applyPackFloor(20))
        cam.zoomOut()
        assertEquals(DashCameraState.ZOOM_MAX, cam.zoom)
        cam.zoomIn()
        assertEquals(DashCameraState.ZOOM_MAX, cam.zoom)
    }

    @Test
    fun `a stream forgets where the camera was pointing but not where it is`() {
        val cam = camera()
        cam.initialiseAt(60.0, 30.0, 90f)
        assertTrue(cam.initialised)

        cam.beginStream()

        assertFalse(cam.initialised, "the next tick snaps to the rider instead of smoothing")
        assertEquals(60.0, cam.lat, "but the centre survives: a reconnect must not swing the map")
        assertEquals(30.0, cam.lng)
    }
}
