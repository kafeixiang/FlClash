package com.follow.clash.service

import com.follow.clash.common.RunId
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
    private class Run(val id: RunId) {
        var modules = false
        var tunnel: Tunnel? = null
    }

    private val lock = Any()
    private val current = AtomicReference<Run?>()
    private var opened: Run? = null

    fun start(id: RunId, options: VpnOptions) {
        val run = Run(id)
        try {
            synchronized(lock) {
                opened?.let(::release)
                opened = run
                current.set(run)
                resources.startModules()
                run.modules = true
            }
            val tunnel = resources.openTunnel(options) ?: return
            synchronized(lock) {
                if (current.get() !== run) {
                    tunnel.discard()
                    error("The run ended while its tunnel was being established")
                }
                // Taken before the Core has it: a Core that fails to take the descriptor still
                // leaves the system routing into it, so the failure has to release it too.
                run.tunnel = tunnel
                tunnel.attach()
            }
        } catch (error: Exception) {
            current.compareAndSet(run, null)
            synchronized(lock) { release(run) }
            throw error
        }
    }

    fun <T> commit(id: RunId, block: () -> T): T? = synchronized(lock) {
        if (current.get()?.id == id) block() else null
    }

    fun isRunning(id: RunId): Boolean = current.get()?.id == id

    fun end(): RunId? {
        val run = current.getAndSet(null) ?: return null
        synchronized(lock) { release(run) }
        return run.id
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
