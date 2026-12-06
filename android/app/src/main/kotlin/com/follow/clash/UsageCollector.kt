package com.follow.clash

import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/** Drives [spool] from the published run state; it starts, stops and arbitrates nothing. */
internal class UsageCollector(
    private val spool: UsageSpool,
    private val runState: StateFlow<RunState>,
    private val enabled: () -> Boolean,
    private val log: (String) -> Unit,
    private val periodMillis: Long = PERIOD_MILLIS,
) {
    fun start(scope: CoroutineScope): Job = scope.launch {
        var ran = false
        runState.map { it == RunState.STARTED }.distinctUntilChanged().collectLatest { running ->
            if (running) {
                ran = true
                while (true) {
                    delay(periodMillis)
                    step()
                }
            } else if (ran) {
                repeat(ENDING_STEPS) { step() }
            }
        }
    }

    private fun step() {
        if (!enabled()) return
        runCatching { spool.collect() }.onFailure { log("Unable to collect usage: $it") }
    }

    companion object {
        private const val PERIOD_MILLIS = 60_000L
        private const val ENDING_STEPS = 2

        fun launch() {
            UsageCollector(
                spool = spool,
                runState = ServiceState.runState,
                enabled = { ServiceState.machine.trafficStatistics },
                log = GlobalState::log,
            ).start(CoroutineScope(SupervisorJob() + Dispatchers.IO))
        }

        val spool: UsageSpool by lazy {
            UsageSpool(
                dir = java.io.File(GlobalState.application.filesDir, "usage-spool"),
                source = object : UsageSource {
                    override fun take() = Core.takeUsage()

                    override fun ack(id: Long) = Core.ackUsage(id)
                },
                log = GlobalState::log,
            )
        }
    }
}
