package com.opendash.opendash_dash_engine.dash

import android.os.Handler
import android.os.HandlerThread
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.CoroutineContext

@RunWith(AndroidJUnit4::class)
class StreamThreadsTest {
    @Test
    fun frameDispatcherFailureStopsAlreadyStartedHandlerThread() {
        val failure = IllegalStateException("frame dispatcher acquisition failed")
        val resources = object : TrackingResources() {
            override fun createFrameDispatcher(handler: Handler): CoroutineContext {
                assertTrue("Failure must follow a real HandlerThread.start", thread.isAlive)
                assertSame(thread.looper, handler.looper)
                throw failure
            }
        }
        try {
            assertSame(failure, assertThrows(IllegalStateException::class.java) { StreamThreads(resources) })
            resources.assertReleased()
        } finally {
            resources.release()
        }
    }

    @Test
    fun rtpDispatcherFailureStopsThreadAndTerminatesAlreadyRunningExecutor() {
        val failure = IllegalArgumentException("RTP dispatcher acquisition failed")
        val resources = object : TrackingResources() {
            override fun createRtpDispatcher(executor: ExecutorService): ExecutorCoroutineDispatcher {
                assertTrue(thread.isAlive)
                assertTrue("Failure must follow a real executor worker start", worker!!.isAlive)
                assertFalse(executor.isShutdown)
                throw failure
            }
        }
        try {
            assertSame(failure, assertThrows(IllegalArgumentException::class.java) { StreamThreads(resources) })
            resources.assertReleased()
        } finally {
            resources.release()
        }
    }

    @Test
    fun cleanupFailureDoesNotReplacePrimaryFailureOrSkipExecutorRollback() {
        val failure = IllegalStateException("RTP dispatcher acquisition failed")
        val cleanupFailure = IllegalStateException("HandlerThread cleanup failed")
        val resources = object : TrackingResources() {
            override fun createFrameThread(): HandlerThread = object : HandlerThread("dash-frame") {
                override fun quitSafely(): Boolean {
                    super.quitSafely()
                    throw cleanupFailure
                }
            }.also { thread = it }

            override fun createRtpDispatcher(executor: ExecutorService): ExecutorCoroutineDispatcher = throw failure
        }
        try {
            assertSame(failure, assertThrows(IllegalStateException::class.java) { StreamThreads(resources) })
            assertEquals(listOf(cleanupFailure), failure.suppressed.toList())
            resources.assertReleased()
        } finally {
            resources.release()
        }
    }

    @Test
    fun successfulConstructionDispatchesOnOwnedThreadsAndCloseDrainsFrameTasks() = runBlocking {
        val resources = TrackingResources()
        val releaseFrame = CountDownLatch(1)
        var threads: StreamThreads? = null
        try {
            val owned = StreamThreads(resources)
            threads = owned
            withContext(owned.frame) {
                assertSame(resources.thread, Thread.currentThread())
                assertEquals("dash-frame", Thread.currentThread().name)
            }
            withContext(owned.rtp) {
                assertSame(resources.worker, Thread.currentThread())
                assertEquals("dash-rtp", Thread.currentThread().name)
            }
            val frameStarted = CountDownLatch(1)
            val frameDrained = CountDownLatch(1)
            val handler = Handler(resources.thread.looper)
            assertTrue(handler.post {
                frameStarted.countDown()
                releaseFrame.await(TIMEOUT_SECONDS, TimeUnit.SECONDS)
            })
            assertTrue(frameStarted.await(TIMEOUT_SECONDS, TimeUnit.SECONDS))
            assertTrue(handler.post { frameDrained.countDown() })
            owned.close()
            releaseFrame.countDown()
            assertTrue("quitSafely must drain an already queued frame task", frameDrained.await(TIMEOUT_SECONDS, TimeUnit.SECONDS))
            resources.assertReleased()
        } finally {
            releaseFrame.countDown()
            threads?.close()
            resources.release()
        }
    }

    private open class TrackingResources : StreamThreads.ResourceFactory() {
        lateinit var thread: HandlerThread
        private var executor: ExecutorService? = null
        var worker: Thread? = null
            private set

        override fun createFrameThread(): HandlerThread = super.createFrameThread().also { thread = it }

        override fun createRtpExecutor(): ExecutorService = super.createRtpExecutor().also {
            executor = it
            // newSingleThreadExecutor is lazy. Start real owned work before injecting a
            // later acquisition failure, so a leaked executor is a live thread, not a stub.
            worker = it.submit<Thread> { Thread.currentThread() }.get(TIMEOUT_SECONDS, TimeUnit.SECONDS)
        }

        fun assertReleased() {
            thread.join(TimeUnit.SECONDS.toMillis(TIMEOUT_SECONDS))
            assertFalse("The acquired HandlerThread must stop", thread.isAlive)
            executor?.let {
                assertTrue("The acquired executor must terminate", it.awaitTermination(TIMEOUT_SECONDS, TimeUnit.SECONDS))
                assertTrue(it.isShutdown)
                assertThrows(RejectedExecutionException::class.java) { it.submit {} }
            }
            worker?.let {
                it.join(TimeUnit.SECONDS.toMillis(TIMEOUT_SECONDS))
                assertFalse("The acquired executor worker must stop", it.isAlive)
            }
        }

        fun release() {
            // Also clean up after a failing assertion, so a regression cannot leak test threads.
            if (::thread.isInitialized) thread.quit()
            executor?.shutdownNow()
            if (::thread.isInitialized) thread.join(TimeUnit.SECONDS.toMillis(TIMEOUT_SECONDS))
            executor?.awaitTermination(TIMEOUT_SECONDS, TimeUnit.SECONDS)
            worker?.join(TimeUnit.SECONDS.toMillis(TIMEOUT_SECONDS))
        }
    }

    private companion object {
        const val TIMEOUT_SECONDS = 5L
    }
}
