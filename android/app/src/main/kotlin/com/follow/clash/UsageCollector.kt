package com.follow.clash

import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import java.io.File

/** Reads the published run state and switch to drive [spool]; the service lifecycle stays with [ServiceState]. */
internal class UsageCollector(
    private val spool: UsageSpool,
    private val runState: StateFlow<RunState>,
    private val enabled: StateFlow<Boolean>,
    private val log: (String) -> Unit,
) {
    fun start(scope: CoroutineScope) {
        scope.launch {
            var ran = false
            runState.map { it == RunState.STARTED }.distinctUntilChanged().collectLatest { running ->
                if (running) {
                    ran = true
                    while (true) {
                        step()
                        delay(PERIOD_MILLIS)
                    }
                } else if (ran) {
                    step(ending = true)
                }
            }
        }
        scope.launch {
            enabled.filter { !it }.collect { step() }
        }
    }

    private fun step(ending: Boolean = false) {
        runCatching { spool.collect(ending) }.onFailure { log("Unable to collect usage: $it") }
    }

    companion object {
        private const val PERIOD_MILLIS = 60_000L

        fun launch() {
            UsageCollector(
                spool = spool,
                runState = ServiceState.runState,
                enabled = ServiceState.machine.trafficStatistics,
                log = GlobalState::log,
            ).start(GlobalState + Dispatchers.IO)
        }

        val spool: UsageSpool by lazy {
            UsageSpool(
                dir = File(GlobalState.application.noBackupFilesDir, "usage-spool"),
                source = object : UsageSource {
                    override fun take() = Core.takeUsage()

                    override fun ack(id: Long) = Core.ackUsage(id)

                    override fun stop() = Core.stopUsage()
                },
                enabled = { ServiceState.machine.trafficStatistics.value },
            )
        }
    }
}
