package com.follow.clash

import com.google.gson.JsonParser
import java.io.File

internal interface UsageSource {
    fun take(): String

    fun ack(id: Long)
}

internal data class SpooledUsage(val file: String, val batch: String)

// A step under [lock] takes, writes and acks one batch, and reads the attachment flag inside it,
// so a drain waits for a step already running and no step starts once an engine is attached.

internal class UsageSpool(
    private val dir: File,
    private val source: UsageSource,
    private val log: (String) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
    private val limit: Int = SPOOL_LIMIT,
) {
    private val lock = Any()

    @Volatile
    private var engineAttached = false

    private var lastId = 0L

    fun setEngineAttached(attached: Boolean) {
        engineAttached = attached
    }

    fun collect(): Boolean = synchronized(lock) {
        if (engineAttached) return false
        val batch = source.take()
        val id = JsonParser.parseString(batch).asJsonObject.get("id").asLong
        if (id == 0L) return false
        if (id != lastId) {
            write(batch, id)
            lastId = id
        }
        source.ack(id)
        true
    }

    fun pending(): List<SpooledUsage> = synchronized(lock) {
        files().mapNotNull { file ->
            runCatching { SpooledUsage(file.name, file.readText()) }
                .onFailure { log("Unable to read $file: $it") }
                .getOrNull()
        }
    }

    fun discard(names: Collection<String>) = synchronized(lock) {
        names.filter(NAME::matches).forEach { File(dir, it).delete() }
    }

    private fun write(batch: String, id: Long) {
        check(dir.isDirectory || dir.mkdirs()) { "Unable to create $dir" }
        val name = "%013d-%d.json".format(now(), id)
        val temporary = File(dir, "$name.tmp")
        temporary.writeText(batch)
        check(temporary.renameTo(File(dir, name))) { "Unable to keep $name" }
        files().let { kept -> kept.take((kept.size - limit).coerceAtLeast(0)) }.forEach { dropped ->
            log("Dropped ${dropped.name}: more than $limit batches are waiting")
            dropped.delete()
        }
    }

    private fun files(): List<File> =
        dir.listFiles { _, name -> NAME.matches(name) }.orEmpty().sortedBy(File::getName)

    private companion object {
        const val SPOOL_LIMIT = 2000
        val NAME = Regex("""\d{13}-\d+\.json""")
    }
}
