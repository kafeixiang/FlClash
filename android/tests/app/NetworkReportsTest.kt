package com.follow.clash.plugins

import org.junit.Assert.assertEquals
import org.junit.Test

private val wifi = NetworkPath(default = "wifi a", physical = "wifi a", wifi = true, vpn = false)
private val tunnel = NetworkPath(default = "vpn", physical = "wifi a", wifi = true, vpn = true)
private val nothing = NetworkPath(default = null, physical = null, wifi = false, vpn = false)

class NetworkReportsTest {
    private val sent = mutableListOf<Map<String, Boolean>>()
    private val reports = NetworkReports { sent.add(it) }

    private fun sentFor(vararg paths: NetworkPath): Int {
        sent.clear()
        paths.forEach(reports::offer)
        return sent.size
    }

    @Test
    fun `reports the first snapshot once however often the network repeats it`() {
        assertEquals(1, sentFor(wifi, wifi.copy(), wifi.copy()))
        assertEquals(listOf(mapOf("wifi" to true, "vpn" to false)), sent)
    }

    @Test
    fun `reports another Wi-Fi network`() {
        reports.offer(wifi)

        assertEquals(1, sentFor(wifi.copy(default = "wifi b", physical = "wifi b")))
    }

    @Test
    fun `reports a switch underneath a VPN that stays up`() {
        reports.offer(tunnel)

        assertEquals(1, sentFor(tunnel.copy(), tunnel.copy(physical = "wifi b")))
    }

    @Test
    fun `reports the loss of the network once`() {
        reports.offer(wifi)

        assertEquals(1, sentFor(nothing, nothing.copy()))
    }

    @Test
    fun `sends the snapshot again to a watch that starts over`() {
        reports.offer(wifi)
        reports.reset()

        assertEquals(1, sentFor(wifi))
    }
}
