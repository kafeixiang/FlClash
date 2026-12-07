package com.follow.clash

import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import java.io.File

/** Drives [spool] from the published run state and the switch [ServiceState] hands to [accept]. */
internal class UsageCollector(
    private val spool: UsageSpool,
    private val runState: StateFlow<RunState>,
    private val scope: CoroutineScope,
    private val log: (String) -> Unit,
) {
    fun start() {
        scope.launch {
            var ran = false
            runState.map { it == RunState.STARTED }.distinctUntilChanged().collectLatest { running ->
                if (running) {
                    ran = true
                    while (true) {
                        step(UsageSpool::collect)
                        delay(PERIOD_MILLIS)
                    }
                } else if (ran) {
                    step(UsageSpool::endRun)
                }
            }
        }
    }

    fun accept(enabled: Boolean) {
        if (spool.accept(enabled)) scope.launch { step(UsageSpool::collect) }
    }

    private fun step(work: UsageSpool.() -> Unit) {
        runCatching { spool.work() }.onFailure { log("Unable to collect usage: $it") }
    }

    companion object {
        private const val PERIOD_MILLIS = 60_000L

        val spool: UsageSpool by lazy {
            UsageSpool(
                dir = File(GlobalState.application.noBackupFilesDir, "usage-spool"),
                source = object : UsageSource {
                    override fun take() = Core.takeUsage()

                    override fun ack(id: Long) = Core.ackUsage(id)

                    override fun stop() = Core.stopUsage()
                },
            )
        }

        private val collector by lazy {
            UsageCollector(spool, ServiceState.runState, GlobalState + Dispatchers.IO, GlobalState::log)
        }

        fun launch() = collector.start()

        fun accept(enabled: Boolean) = collector.accept(enabled)
    }
}
