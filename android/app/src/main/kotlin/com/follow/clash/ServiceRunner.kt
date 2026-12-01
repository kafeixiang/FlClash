package com.follow.clash

import com.follow.clash.common.RunId
import com.follow.clash.service.ManagedService
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.random.Random

internal enum class ServiceMode {
    VPN,
    PROXY,
    ;

    companion object {
        fun of(options: VpnOptions): ServiceMode = if (options.enable) VPN else PROXY
    }
}

internal data class ServiceRuntime(
    val run: RunId,
    val mode: ServiceMode,
    val startedAtMillis: Long,
    val satisfiedBy: RunRequest,
) {
    fun serves(options: VpnOptions): Boolean = mode == ServiceMode.of(options)
}

internal interface ServiceSystem {
    /** [onLost] may come on any thread, even before this returns. */
    suspend fun bind(mode: ServiceMode, onLost: (String) -> Unit): ServiceBinding

    fun stopServices()

    fun startListener(): Result<Unit>

    fun stopListener()
}

internal interface ServiceBinding {
    /** Waits for the connection; fails once it is lost or does not come in time. */
    suspend fun service(): ManagedService

    fun connectedService(): ManagedService?

    fun unbind()
}

/** Loss, commit and adoption serialize on [record]: a loss either refuses the commit or settles it. */
internal class ServiceRunner(
    private val system: ServiceSystem,
    private val scope: CoroutineScope,
    private val log: (String) -> Unit,
    private val onLost: suspend (RunRequest) -> Unit,
    private val generation: Long = Random.nextLong(),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class Bound(val mode: ServiceMode) {
        var binding: ServiceBinding? = null

        @Volatile
        var lost = false
    }

    private val lock = Mutex()
    private val record = Any()
    private var bound: Bound? = null
    private var serial = 0L

    @Volatile
    var runtime: ServiceRuntime? = null
        private set

    suspend fun start(
        options: VpnOptions,
        request: RunRequest,
        admits: () -> Boolean,
    ): Boolean = lock.withLock {
        val mode = ServiceMode.of(options)
        val run = RunId(generation, ++serial)
        val owner = bound?.takeUnless { it.lost || it.mode != mode }
            ?: bindFor(mode)
            ?: return@withLock false
        val startedAt = runtime?.startedAtMillis ?: clock()
        runCatching {
            val service = requireNotNull(owner.binding).service()
            check(admits()) { "A newer request no longer wants this service" }
            service.start(run, options)
            system.startListener().getOrThrow()
            service.commit(run) {
                synchronized(record) {
                    check(!owner.lost && admits()) { "The service ended before its commit" }
                    runtime = ServiceRuntime(run, mode, startedAt, request)
                }
            } ?: error("The service was stopped before its commit")
        }.onFailure { error ->
            log("Unable to start background service: $error")
            owner.binding?.connectedService()?.let { service ->
                runCatching(service::stop).onFailure {
                    log("Unable to clean up failed background service start: $it")
                }
            }
            release()
        }.isSuccess
    }

    fun adopt(request: RunRequest): Boolean {
        val held = runtime ?: return false
        val service = bound?.binding?.connectedService() ?: return false
        return service.commit(held.run) {
            synchronized(record) {
                (runtime === held).also { same ->
                    if (same) runtime = held.copy(satisfiedBy = request)
                }
            }
        } == true
    }

    fun isLive(): Boolean {
        val held = runtime ?: return false
        return bound?.binding?.connectedService()?.isRunning(held.run) == true
    }

    suspend fun stop() = lock.withLock {
        tearDown()
        release()
    }

    private suspend fun bindFor(mode: ServiceMode): Bound? {
        if (bound != null) {
            tearDown()
        }
        val next = Bound(mode)
        synchronized(record) { bound = next }
        return runCatching {
            next.binding = system.bind(mode) { message -> lose(next, message) }
            next
        }.getOrElse { error ->
            log("Unable to bind background service: $error")
            release()
            null
        }
    }

    private fun lose(lost: Bound, message: String) {
        val owner = synchronized(record) {
            lost.lost = true
            if (bound !== lost) return
            runtime?.satisfiedBy.also { runtime = null }
        }
        scope.launch {
            lock.withLock {
                if (bound === lost) {
                    log("Background service disconnected: $message")
                    release()
                }
            }
            // A run never committed answered no request, so losing it decides nothing.
            owner?.let { onLost(it) }
        }
    }

    // A service the system started itself — always-on VPN, or the sticky restart
    // after the process was killed — outlives every binding this process holds, so
    // unbinding alone leaves the tunnel up while the app reports it stopped.
    private suspend fun tearDown() {
        bound?.binding?.let { binding ->
            runCatching { binding.service().stop() }
                .onFailure { log("Unable to stop background service: $it") }
        }
        clearBinding()
        system.stopServices()
    }

    // The Core listens exactly while a run exists, so every path that ends one closes it.
    private fun release() {
        clearBinding()
        synchronized(record) { runtime = null }
        system.stopListener()
    }

    private fun clearBinding() {
        val held = synchronized(record) { bound.also { bound = null } }
        held?.binding?.unbind()
    }
}
