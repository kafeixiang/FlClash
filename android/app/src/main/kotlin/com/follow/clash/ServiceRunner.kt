package com.follow.clash

import com.follow.clash.common.RunId
import com.follow.clash.common.RunLedger
import com.follow.clash.common.RunTicket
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

data class RunObservation(val options: VpnOptions, val startedAt: Long)

internal data class ServiceRuntime(
    val ticket: RunTicket,
    val options: VpnOptions,
    val startedAtMillis: Long,
    val satisfiedBy: RunRequest,
) {
    val run: RunId
        get() = ticket.id

    val observation: RunObservation
        get() = RunObservation(options, startedAtMillis)

    fun serves(options: VpnOptions): Boolean =
        ticket.isOpen && ServiceMode.of(this.options) == ServiceMode.of(options)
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

internal class ServiceRunner(
    private val system: ServiceSystem,
    private val scope: CoroutineScope,
    private val log: (String) -> Unit,
    private val onLost: suspend (RunRequest) -> Unit,
    private val generation: Long = Random.nextLong(),
    private val clock: () -> Long = System::currentTimeMillis,
    val ledger: RunLedger = RunLedger(),
) {
    private class Bound(val mode: ServiceMode) {
        var binding: ServiceBinding? = null

        @Volatile
        var lost = false
    }

    private val lock = Mutex()
    private var bound: Bound? = null
    private var serial = 0L
    private var admitted: RunTicket? = null

    @Volatile
    var runtime: ServiceRuntime? = null
        private set

    suspend fun start(
        options: VpnOptions,
        request: RunRequest,
        admits: () -> Boolean,
    ): Boolean = lock.withLock {
        val mode = ServiceMode.of(options)
        val reusable = bound?.takeUnless { it.lost || it.mode != mode }
        // A binding being replaced loses its say over the new ticket before it is torn down.
        val (ticket, retired) = ledger.settle {
            val ticket = ledger.ticket(RunId(generation, ++serial)).takeIf { admits() }
                ?: return@withLock false
            val retired = bound.takeIf { reusable == null }?.also { bound = null }
            admitted = ticket
            ticket to retired
        }
        val owner = reusable ?: bindFor(mode, retired) ?: return@withLock false
        val startedAt = runtime?.startedAtMillis ?: clock()
        runCatching {
            val service = requireNotNull(owner.binding).service()
            check(ticket.isOpen) { "A newer request no longer wants this service" }
            service.start(ticket, options)
            system.startListener().getOrThrow()
            ticket.whileOpen { runtime = ServiceRuntime(ticket, options, startedAt, request) }
                ?: error("The run ended before its commit")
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

    fun adopt(request: RunRequest, options: VpnOptions): RunObservation? = ledger.settle {
        runtime?.takeIf { it.serves(options) }?.also { runtime = it.copy(satisfiedBy = request) }?.observation
    }

    fun closeAdmission() = ledger.settle {
        admitted?.takeIf { it !== runtime?.ticket }?.close()
    }

    fun revoke(run: RunId): RunRequest? = ledger.settle {
        runtime?.takeIf { it.run == run }?.also { revoked ->
            revoked.ticket.close()
            runtime = null
        }?.satisfiedBy
    }

    suspend fun stop() = lock.withLock {
        tearDown(ledger.settle { bound.also { bound = null } })
        release()
    }

    private suspend fun bindFor(mode: ServiceMode, retired: Bound?): Bound? {
        if (retired != null) {
            tearDown(retired)
        }
        val next = Bound(mode)
        ledger.settle { bound = next }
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
        val owner = ledger.settle {
            lost.lost = true
            if (bound !== lost) return
            admitted?.close()
            runtime?.satisfiedBy.also { runtime = null }
        }
        scope.launch {
            lock.withLock {
                if (bound === lost) {
                    log("Background service disconnected: $message")
                    release()
                }
            }
            owner?.let { onLost(it) }
        }
    }

    // A service the system started itself — always-on VPN, or the sticky restart
    // after the process was killed — outlives every binding this process holds, so
    // unbinding alone leaves the tunnel up while the app reports it stopped.
    private suspend fun tearDown(target: Bound?) {
        target?.binding?.let { binding ->
            runCatching { binding.service().stop() }
                .onFailure { log("Unable to stop background service: $it") }
            binding.unbind()
        }
        system.stopServices()
    }

    // The Core listens exactly while a run exists, so every path that ends one closes it.
    private fun release() {
        clearBinding()
        ledger.settle {
            admitted?.close()
            runtime = null
        }
        system.stopListener()
    }

    private fun clearBinding() {
        val held = ledger.settle { bound.also { bound = null } }
        held?.binding?.unbind()
    }
}
