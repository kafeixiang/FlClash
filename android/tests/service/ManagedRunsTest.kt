package com.follow.clash.service

import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.RunId
import com.follow.clash.common.RunLedger
import com.follow.clash.service.models.AccessControlProps
import com.follow.clash.service.models.VpnOptions
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private val options = VpnOptions(
    enable = true,
    port = 7890,
    ipv6 = false,
    dnsHijacking = false,
    accessControlProps = AccessControlProps(
        enable = false,
        mode = AccessControlMode.ACCEPT_SELECTED,
        acceptList = emptyList(),
        rejectList = emptyList(),
    ),
    allowBypass = false,
    systemProxy = true,
    bypassDomain = emptyList(),
    routeAddress = emptyList(),
)

private class Resources : RunResources {
    val events = mutableListOf<String>()
    var failAttach = false

    override fun startModules() {
        events += "modules up"
    }

    override fun stopModules() {
        events += "modules down"
    }

    override fun openTunnel(options: VpnOptions): Tunnel = object : Tunnel {
        override fun attach() {
            events += "attach"
            check(!failAttach) { "the core is not running" }
        }

        override fun discard() {
            events += "discard"
        }

        override fun detach() {
            events += "detach"
        }
    }
}

class ManagedRunsTest {
    private val resources = Resources()
    private val runs = ManagedRuns(resources)
    private val ledger = RunLedger()

    private fun ticket(serial: Long) = ledger.ticket(RunId(1, serial))

    @Test
    fun `a Core that fails to take the tunnel still has it detached`() {
        resources.failAttach = true

        val error = runCatching { runs.start(ticket(1), options) }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
        assertNull(runs.end())
    }

    @Test
    fun `an end releases that run once and names it`() {
        runs.start(ticket(1), options)

        assertEquals(RunId(1, 1), runs.end())
        assertNull(runs.end())
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
    }

    @Test
    fun `a new run releases what the previous one still held before taking its own`() {
        val first = ticket(1)
        runs.start(first, options)
        runs.start(ticket(2), options)

        assertEquals(
            listOf("modules up", "attach", "modules down", "detach", "modules up", "attach"),
            resources.events,
        )
        assertFalse(first.isOpen)
        assertEquals(RunId(1, 2), runs.end())
    }

    @Test
    fun `a run closed before its tunnel is handed over discards it and never attaches it`() {
        val closed = ticket(1).also { it.close() }

        val error = runCatching { runs.start(closed, options) }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "discard", "modules down"), resources.events)
    }

    @Test
    fun `an end closes the run's ticket`() {
        val run = ticket(1)
        runs.start(run, options)

        runs.end()

        assertFalse(run.isOpen)
    }
}
