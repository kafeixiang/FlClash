package com.follow.clash.common

/**
 * One run of a managed service. Each process draws its own [generation], so a broadcast the
 * previous process queued cannot name a run of this one even though both count from one.
 */
data class RunId(val generation: Long, val serial: Long)

/** The one short lock that decides which run is valid; nothing long or locking runs under it. */
class RunLedger {
    @PublishedApi
    internal val lock = Any()

    inline fun <T> settle(block: () -> T): T = synchronized(lock, block)

    fun ticket(id: RunId): RunTicket = RunTicket(id, this)
}

class RunTicket internal constructor(val id: RunId, private val ledger: RunLedger) {
    private var open = true

    val isOpen: Boolean
        get() = ledger.settle { open }

    fun <T> whileOpen(block: () -> T): T? = ledger.settle { if (open) block() else null }

    fun close() = ledger.settle { open = false }
}
