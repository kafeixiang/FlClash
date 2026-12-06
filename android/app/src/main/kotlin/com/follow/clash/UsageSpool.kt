package com.follow.clash

import com.google.gson.JsonParser
import java.io.File

internal interface UsageSource {
    fun take(): String

    fun ack(id: Long)
}

internal data class SpooledUsage(val file: String, val batch: String)

// A file is kept before its ack and dropped only once Dart has stored it; [lock] makes a step end before a reader looks.
internal class UsageSpool(
    private val dir: File,
    private val source: UsageSource,
    private val attached: () -> Boolean,
    private val log: (String) -> Unit,
) {
    private val lock = Any()

    fun collect() = synchronized(lock) {
        if (attached() || files().size >= LIMIT) return
        val batch = source.take()
        val id = JsonParser.parseString(batch).asJsonObject.get("id").asLong
        if (id == 0L) return
        keep(File(dir, "$id.json"), batch)
        source.ack(id)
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
        check(dir.deleteRecursively()) { "Unable to clear $dir" }
    }

    private fun keep(file: File, batch: String) {
        check(dir.isDirectory || dir.mkdirs()) { "Unable to create $dir" }
        val temporary = File(dir, "${file.name}.tmp")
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
        val NAME = Regex("""[0-9]{1,18}\.json""")
    }
}
