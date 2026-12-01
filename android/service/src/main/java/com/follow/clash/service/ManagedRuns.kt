package com.follow.clash.service

import com.follow.clash.common.RunId
import com.follow.clash.common.RunTicket
import com.follow.clash.service.models.VpnOptions
import java.util.concurrent.atomic.AtomicReference

interface RunResources {
    fun startModules()

    fun stopModules()

    /** Null for a service that has none. */
    fun openTunnel(options: VpnOptions): Tunnel?
}

interface Tunnel {
    fun attach()

    fun discard()

    fun detach()
}

/** [end] invalidates the run at once, never waiting for a start in flight, and releases only what it took. */
class ManagedRuns(private val resources: RunResources) {
    private class Run(val ticket: RunTicket) {
        var modules = false
        var tunnel: Tunnel? = null
    }

    private val lock = Any()
    private val current = AtomicReference<Run?>()
    private var opened: Run? = null

    fun start(ticket: RunTicket, options: VpnOptions) {
        val run = Run(ticket)
        try {
            synchronized(lock) {
                opened?.let(::release)
                opened = run
                current.getAndSet(run)?.ticket?.close()
                resources.startModules()
                run.modules = true
            }
            val tunnel = resources.openTunnel(options) ?: return
            synchronized(lock) {
                // Taken before the Core has it: a Core that fails to take the descriptor still
                // leaves the system routing into it, so the failure has to release it too.
                if (ticket.whileOpen { run.tunnel = tunnel } == null) {
                    tunnel.discard()
                    error("The run ended before its tunnel was handed over")
                }
                tunnel.attach()
            }
        } catch (error: Exception) {
            current.compareAndSet(run, null)
            synchronized(lock) { release(run) }
            throw error
        }
    }

    fun end(): RunId? {
        val run = current.getAndSet(null) ?: return null
        run.ticket.close()
        synchronized(lock) { release(run) }
        return run.ticket.id
    }

    private fun release(run: Run) {
        if (opened === run) {
            opened = null
        }
        try {
            if (run.modules) {
                run.modules = false
                resources.stopModules()
            }
        } finally {
            run.tunnel?.let { tunnel ->
                run.tunnel = null
                tunnel.detach()
            }
        }
    }
}
