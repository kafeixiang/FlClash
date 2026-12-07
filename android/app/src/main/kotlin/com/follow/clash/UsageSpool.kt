package com.follow.clash

import com.google.gson.JsonParser
import java.io.File

internal interface UsageSource {
    fun take(): String

    fun ack(id: Long)

    fun stop()
}

internal data class SpooledUsage(val file: String, val batch: String)

// The only taker on Android: a step holds [lock] from take to ack, so a reader never sees half of one.
internal class UsageSpool(
    private val dir: File,
    private val source: UsageSource,
    private val enabled: () -> Boolean,
) {
    private val lock = Any()
    private var recording = false

    fun collect(ending: Boolean = false) = synchronized(lock) {
        if (enabled()) {
            repeat(if (ending) ENDING_STEPS else 1) { keepOne() }
        } else if (recording) {
            try {
                repeat(ENDING_STEPS) { keepOne() }
            } finally {
                stop()
            }
        }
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

    private fun stop() {
        source.stop()
        recording = false
    }

    private fun keepOne() {
        recording = true
        val batch = source.take()
        val id = JsonParser.parseString(batch).asJsonObject.get("id").asLong
        if (id == 0L || files().size >= LIMIT) return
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
        const val ENDING_STEPS = 2
        const val TEMPORARY = "kept.tmp"
        val NAME = Regex("""[0-9]{1,18}\.json""")
    }
}
