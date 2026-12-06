package com.follow.clash

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

private fun batch(id: Long) = """{"id":$id,"entries":[]}"""

private class FakeSource(vararg batches: Long) : UsageSource {
    val waiting = batches.toMutableList()
    val acked = mutableListOf<Long>()
    var takes = 0
    var failAck = false
    var onTake: () -> Unit = {}
    var onAck: (Long) -> Unit = {}

    override fun take(): String {
        takes++
        onTake()
        return batch(waiting.firstOrNull() ?: 0)
    }

    override fun ack(id: Long) {
        onAck(id)
        check(!failAck) { "the Core did not answer" }
        waiting.remove(id)
        acked += id
    }
}

class UsageSpoolTest {
    @get:Rule
    val folder = TemporaryFolder()

    private var clock = 1_000L

    private fun spool(source: UsageSource, limit: Int = 2000, dir: File = File(folder.root, "spool")) =
        UsageSpool(dir, source, log = {}, now = { clock++ }, limit = limit)

    @Test
    fun `a batch is kept before it is acked`() {
        val source = FakeSource(7)
        val spool = spool(source)
        source.onAck = { assertEquals(listOf(batch(7)), spool.pending().map { it.batch }) }

        assertTrue(spool.collect())

        assertEquals(listOf(7L), source.acked)
    }

    @Test
    fun `an empty answer keeps and acks nothing`() {
        val source = FakeSource()
        val spool = spool(source)

        assertFalse(spool.collect())

        assertTrue(spool.pending().isEmpty())
        assertTrue(source.acked.isEmpty())
    }

    @Test
    fun `nothing is taken while an engine is attached`() {
        val source = FakeSource(7)
        val spool = spool(source)
        spool.setEngineAttached(true)

        assertFalse(spool.collect())

        assertEquals(0, source.takes)
        spool.setEngineAttached(false)
        assertTrue(spool.collect())
    }

    @Test
    fun `a step running as the engine attaches ends before the drain answers`() {
        val source = FakeSource(7)
        val spool = spool(source)
        val taking = CountDownLatch(1)
        val release = CountDownLatch(1)
        source.onTake = {
            taking.countDown()
            check(release.await(10, TimeUnit.SECONDS))
        }
        val step = Thread { spool.collect() }.apply { start() }
        assertTrue(taking.await(10, TimeUnit.SECONDS))

        spool.setEngineAttached(true)
        val drained = AtomicReference<List<SpooledUsage>>()
        val drain = Thread { drained.set(spool.pending()) }.apply { start() }
        drain.join(200)
        assertTrue("the drain did not wait for the step", drain.isAlive)
        release.countDown()
        step.join(10_000)
        drain.join(10_000)

        assertEquals(listOf(batch(7)), drained.get().map { it.batch })
        assertEquals(listOf(7L), source.acked)
        source.takes = 0
        assertFalse(spool.collect())
        assertEquals(0, source.takes)
    }

    @Test
    fun `kept batches come oldest first, whatever their numbers`() {
        val source = FakeSource(9, 3, 5)
        val spool = spool(source)

        repeat(3) { spool.collect() }

        assertEquals(listOf(batch(9), batch(3), batch(5)), spool.pending().map { it.batch })
    }

    @Test
    fun `a drain removes nothing and a discard removes only what it names`() {
        val source = FakeSource(1, 2, 3)
        val spool = spool(source)
        repeat(3) { spool.collect() }

        val kept = spool.pending()
        assertEquals(kept, spool.pending())
        spool.discard(listOf(kept[0].file, kept[2].file, "../outside.json"))

        assertEquals(listOf(kept[1]), spool.pending())
    }

    @Test
    fun `a batch the Core gives again is kept once`() {
        val source = FakeSource(7)
        val spool = spool(source)
        source.failAck = true

        runCatching { spool.collect() }
        source.failAck = false
        spool.collect()

        assertEquals(1, spool.pending().size)
        assertEquals(listOf(7L), source.acked)
    }

    @Test
    fun `a batch that cannot be kept is not acked`() {
        val blocked = folder.newFile("blocked")
        val source = FakeSource(7)
        val spool = spool(source, dir = blocked)

        runCatching { spool.collect() }

        assertTrue(source.acked.isEmpty())
    }

    @Test
    fun `the oldest are dropped beyond the limit`() {
        val source = FakeSource(1, 2, 3, 4)
        val spool = spool(source, limit = 3)

        repeat(4) { spool.collect() }

        assertEquals(listOf(batch(2), batch(3), batch(4)), spool.pending().map { it.batch })
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class UsageCollectorTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val state = MutableStateFlow(RunState.STOPPED)
    private var enabled = true
    private val source = FakeSource()

    private fun collector() = UsageCollector(
        spool = UsageSpool(File(folder.root, "spool"), source, log = {}),
        runState = state,
        enabled = { enabled },
        log = {},
        periodMillis = 1_000,
    )

    @Test
    fun `it takes once a period while a run is up and twice as it ends`() = runTest {
        collector().start(backgroundScope)
        advanceTimeBy(5_000)
        assertEquals(0, source.takes)

        state.value = RunState.STARTED
        advanceTimeBy(3_500)
        assertEquals(3, source.takes)

        state.value = RunState.STOPPING
        advanceTimeBy(1)
        state.value = RunState.STOPPED
        advanceTimeBy(5_000)
        assertEquals(5, source.takes)
    }

    @Test
    fun `it takes nothing while the switch is off`() = runTest {
        enabled = false
        collector().start(backgroundScope)

        state.value = RunState.STARTED
        advanceTimeBy(3_500)
        state.value = RunState.STOPPED
        advanceTimeBy(1_000)

        assertEquals(0, source.takes)
    }
}
