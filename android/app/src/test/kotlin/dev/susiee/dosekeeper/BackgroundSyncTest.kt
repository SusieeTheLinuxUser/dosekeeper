package dev.susiee.dosekeeper

import android.content.BroadcastReceiver
import android.content.Context
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * BackgroundSync's teardown must recover even when the engine's destroy() throws: the
 * run is freed (a later request starts a new run instead of only setting again), the
 * pending broadcast results are released, and a queued again-rerun is still consumed.
 * The private run state is driven through reflection; the destroy itself through the
 * destroyEngineForTest hook.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class BackgroundSyncTest {
    private lateinit var context: Context

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
    }

    private fun field(name: String) =
        BackgroundSync::class.java.getDeclaredField(name).apply { isAccessible = true }

    /**
     * A PendingResult without a constructor call (goAsync() returns null under
     * Robolectric): Unsafe-allocated, so Robolectric's ShadowBroadcastPendingResult
     * still intercepts finish() and records it in its future.
     */
    private fun newPendingResult(): BroadcastReceiver.PendingResult {
        // sun.misc.Unsafe via name: the Kotlin compiler on this module can't see it.
        val unsafeClass = Class.forName("sun.misc.Unsafe")
        val theUnsafe = unsafeClass.getDeclaredField("theUnsafe").apply { isAccessible = true }.get(null)
        val allocate = unsafeClass.getMethod("allocateInstance", Class::class.java)
        val pending = allocate.invoke(theUnsafe, BroadcastReceiver.PendingResult::class.java)
            as BroadcastReceiver.PendingResult
        // Attach the shadow by hand (Unsafe skipped the constructor): without it the
        // real finish() runs and NPEs; with it, ShadowBroadcastPendingResult records
        // the finish in its future.
        val roboData = BroadcastReceiver.PendingResult::class.java.getDeclaredField("__robo_data__")
        roboData.isAccessible = true
        roboData.set(pending, org.robolectric.shadows.ShadowBroadcastPendingResult())
        return pending
    }

    @Suppress("UNCHECKED_CAST")
    private fun setRunState(running: Boolean, again: Boolean, pending: BroadcastReceiver.PendingResult? = null) {
        field("running").setBoolean(BackgroundSync, running)
        field("again").setBoolean(BackgroundSync, again)
        field("ctx").set(BackgroundSync, context)
        if (pending != null) {
            (field("pendings").get(BackgroundSync) as MutableList<BroadcastReceiver.PendingResult>)
                .add(pending)
        }
    }

    @Test fun aThrowingEngineDestroyStillReleasesTheRunAndPendingResults() {
        val pending = newPendingResult()
        setRunState(running = true, again = false, pending = pending)
        var destroyed = false
        BackgroundSync.destroyEngineForTest = {
            destroyed = true
            throw RuntimeException("simulated destroy failure")
        }
        try {
            BackgroundSync.finish()
        } finally {
            BackgroundSync.destroyEngineForTest = null
        }

        assertTrue(destroyed)
        assertTrue(shadowOf(pending).future.isDone) // the pending broadcast result was finished
        assertTrue((field("pendings").get(BackgroundSync) as List<*>).isEmpty())
        assertNull(field("engine").get(BackgroundSync))
        // running is false again: a later request starts a fresh run instead of just
        // setting again = true forever (the failure mode if the try/finally is removed).
        assertFalse(field("running").getBoolean(BackgroundSync))
    }

    @Test fun anAgainRequestIsStillConsumedAfterATeardownFailure() {
        setRunState(running = true, again = true)
        BackgroundSync.destroyEngineForTest = { throw RuntimeException("simulated") }
        try {
            BackgroundSync.finish()
        } finally {
            BackgroundSync.destroyEngineForTest = null
        }

        assertFalse(field("again").getBoolean(BackgroundSync)) // the rerun branch ran
    }
}
