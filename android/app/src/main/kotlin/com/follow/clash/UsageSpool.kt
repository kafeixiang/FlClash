package com.follow.clash

import com.google.gson.JsonParser
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

internal interface UsageSource {
    fun take(): String

    fun ack(id: Long)

    fun stop()
}

internal data class SpooledUsage(val file: String, val batch: String)

// The only taker on Android: a step holds [lock] from take to ack, so a reader never sees half of one.
internal class UsageSpool(private val dir: File, private val source: UsageSource) {
    private val lock = Any()
    private var recording = false

    @Volatile
    private var enabled = false

    private val closeOwed = AtomicBoolean(false)

    // Called under the service's shared-state lock in the order it accepted each switch, so no I/O here.
    fun accept(on: Boolean): Boolean {
        if (on == enabled) return false
        if (!on) closeOwed.set(true)
        enabled = on
        return true
    }

    fun collect() = synchronized(lock) {
        close()
        if (enabled) keepIfRoom()
    }

    fun endRun() = synchronized(lock) {
        close()
        if (enabled) repeat(LAST_TAKES) { keepLast() }
    }

    fun head(): SpooledUsage? = synchronized(lock) {
        files().firstOrNull()?.let { SpooledUsage(it.name, it.readText()) }
    }

    fun discard(name: String) = synchronized(lock) {
        require(NAME.matches(name)) { "Not a kept batch: $name" }
        val file = File(dir, name)
        check(file.delete() || !file.exists()) { "Unable to drop $name" }
    }

    fun clear() = synchronized(lock) {
        stop()
        check(dir.deleteRecursively()) { "Unable to clear $dir" }
    }

    private fun close() {
        if (!(closeOwed.getAndSet(false) || !enabled) || !recording) return
        try {
            repeat(LAST_TAKES) { keepLast() }
        } finally {
            stop()
        }
    }

    private fun stop() {
        source.stop()
        recording = false
    }

    private fun keepIfRoom() {
        val (id, batch) = take() ?: return
        if (files().size < LIMIT) keep(id, batch)
    }

    private fun keepLast() {
        val (id, batch) = take() ?: return
        keep(id, batch)
    }

    private fun take(): Pair<Long, String>? {
        recording = true
        val batch = source.take()
        val id = JsonParser.parseString(batch).asJsonObject.get("id").asLong
        return if (id == 0L) null else id to batch
    }

    private fun keep(id: Long, batch: String) {
        write(File(dir, "$id.json"), batch)
        source.ack(id)
    }

    private fun write(file: File, batch: String) {
        check(dir.isDirectory || dir.mkdirs()) { "Unable to create $dir" }
        val temporary = File(dir, TEMPORARY)
        temporary.writeText(batch)
        check(temporary.renameTo(file)) { "Unable to keep ${file.name}" }
    }

    private fun files(): List<File> {
        if (!dir.exists()) return emptyList()
        val kept = checkNotNull(dir.listFiles { _, name -> NAME.matches(name) }) { "Unable to list $dir" }
        return kept.sortedBy { it.name.removeSuffix(".json").toLong() }
    }

    private companion object {
        const val LIMIT = 2000
        const val LAST_TAKES = 2
        const val TEMPORARY = "kept.tmp"
        val NAME = Regex("""[0-9]{1,18}\.json""")
    }
}
