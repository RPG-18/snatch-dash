package com.opendash.opendash_dash_engine.util

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.channels.Channels
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardOpenOption.READ
import java.nio.file.attribute.BasicFileAttributes
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

object DiagnosticsExporter {
    private const val TAG = "DiagnosticsExporter"
    private const val MAX_AGE_MS = 24 * 60 * 60 * 1000L
    private val archiveName = Regex("snatchdash-logs-[0-9a-f-]{36}\\.zip")

    fun export(context: Context, appLogPaths: List<String>): File {
        val external = context.getExternalFilesDir(null)
            ?: throw IOException("External diagnostics storage is unavailable")
        val directory = File(context.cacheDir, "diagnostic-exports")
        Files.createDirectories(directory.toPath())
        // Receivers may still be reading a previously shared ZIP. Only expire old exports.
        try {
            val cutoff = System.currentTimeMillis() - MAX_AGE_MS
            val old = directory.listFiles() ?: throw IOException("Cannot list $directory")
            for (file in old) {
                if (archiveName.matches(file.name) &&
                    Files.isRegularFile(file.toPath(), NOFOLLOW_LINKS) &&
                    file.lastModified() < cutoff && !file.delete()
                ) {
                    DebugLog.w(TAG) { "Could not remove expired export $file" }
                }
            }
        } catch (e: Exception) {
            DebugLog.w(TAG) { "Export cleanup failed: $e" }
        }
        val appLogs = appLogPaths.map(::File).filter { file ->
            if (Files.notExists(file.toPath(), NOFOLLOW_LINKS)) false
            else Files.readAttributes(file.toPath(), BasicFileAttributes::class.java, NOFOLLOW_LINKS).isRegularFile
        }
        val target = File(directory, "snatchdash-logs-${UUID.randomUUID()}.zip")
        writeArchive(target, appLogs, File(external, "diag"), formatSysinfo(readSysinfo(context)))
        return target
    }

    internal fun writeArchive(target: File, appLogs: List<File>, diagDir: File, sysinfo: String) {
        // Never truncate or delete an archive from an earlier export, even on a name collision.
        if (!target.createNewFile()) throw IOException("Export already exists: $target")
        try {
            val diagnostics = if (Files.notExists(diagDir.toPath(), NOFOLLOW_LINKS)) {
                emptyList()
            } else {
                if (!Files.isDirectory(diagDir.toPath(), NOFOLLOW_LINKS)) {
                    throw IOException("Not a diagnostics directory: $diagDir")
                }
                (diagDir.listFiles() ?: throw IOException("Cannot list $diagDir")).filter {
                    Files.readAttributes(it.toPath(), BasicFileAttributes::class.java, NOFOLLOW_LINKS).isRegularFile
                }
            }
            val entries = (appLogs.map { it.name to it } + diagnostics.map { "diag/${it.name}" to it })
                .sortedBy { it.first }
            val names = hashSetOf("sysinfo.txt")
            for ((name, _) in entries) {
                if (!names.add(name)) throw IOException("Duplicate ZIP entry: $name")
            }
            val buffer = ByteArray(64 * 1024)
            ZipOutputStream(target.outputStream().buffered()).use { zip ->
                for ((name, file) in entries) {
                    // Capture the open file's size, not a path stat before opening. No writer locks:
                    // this preserves the recorded prefix, including an unfinished pcapng tail.
                    Files.newByteChannel(file.toPath(), READ, NOFOLLOW_LINKS).use { channel ->
                        val size = channel.size()
                        zip.putNextEntry(ZipEntry(name))
                        copyPrefix(Channels.newInputStream(channel), zip, size, buffer)
                        zip.closeEntry()
                    }
                }
                zip.putNextEntry(ZipEntry("sysinfo.txt"))
                zip.write(sysinfo.toByteArray(Charsets.UTF_8))
                zip.closeEntry()
            }
        } catch (failure: Throwable) {
            // Cleanup is secondary; it must never replace the read/write failure.
            try {
                Files.deleteIfExists(target.toPath())
            } catch (cleanup: Exception) {
                failure.addSuppressed(cleanup)
            }
            throw failure
        }
    }

    internal fun copyPrefix(input: InputStream, output: OutputStream, length: Long, buffer: ByteArray) {
        require(length >= 0 && buffer.isNotEmpty())
        var remaining = length
        while (remaining > 0) {
            val count = input.read(buffer, 0, minOf(remaining, buffer.size.toLong()).toInt())
            if (count < 0) throw EOFException("Diagnostics file shortened with $remaining bytes remaining")
            output.write(buffer, 0, count)
            remaining -= count
        }
    }

    internal data class Sysinfo(
        val manufacturer: String,
        val brand: String,
        val model: String,
        val androidRelease: String,
        val androidSdk: Int,
        val hardware: String,
        val socManufacturer: String,
        val socModel: String,
        val abis: List<String>,
        val availableProcessors: Int,
        val totalMemory: Long?,
        val availableMemory: Long?,
        val memoryError: String?,
    )

    private fun readSysinfo(context: Context): Sysinfo {
        var total: Long? = null
        var available: Long? = null
        var memoryError: String? = null
        try {
            val manager = context.getSystemService(ActivityManager::class.java)
                ?: throw IllegalStateException("ActivityManager is unavailable")
            val memory = ActivityManager.MemoryInfo()
            manager.getMemoryInfo(memory)
            total = memory.totalMem
            available = memory.availMem
        } catch (e: Exception) {
            memoryError = e.message ?: e.javaClass.simpleName
        }
        return Sysinfo(
            Build.MANUFACTURER, Build.BRAND, Build.MODEL,
            Build.VERSION.RELEASE, Build.VERSION.SDK_INT, Build.HARDWARE,
            if (Build.VERSION.SDK_INT >= 31) Build.SOC_MANUFACTURER else "unavailable (API < 31)",
            if (Build.VERSION.SDK_INT >= 31) Build.SOC_MODEL else "unavailable (API < 31)",
            Build.SUPPORTED_ABIS.toList(), Runtime.getRuntime().availableProcessors(),
            total, available, memoryError,
        )
    }

    internal fun formatSysinfo(info: Sysinfo): String = buildString {
        fun field(key: String, value: Any?) {
            append(key).append('=').append(value?.toString()?.replace('\r', ' ')?.replace('\n', ' ') ?: "unavailable").append('\n')
        }
        fun hardware(value: String) = value.takeUnless { it.isBlank() || it.equals("unknown", ignoreCase = true) } ?: "unavailable"
        field("manufacturer", info.manufacturer)
        field("brand", info.brand)
        field("model", info.model)
        field("android_release", info.androidRelease)
        field("android_sdk", info.androidSdk)
        field("cpu_hardware", hardware(info.hardware))
        field("cpu_soc_manufacturer", hardware(info.socManufacturer))
        field("cpu_soc_model", hardware(info.socModel))
        field("cpu_abis", info.abis.joinToString(", "))
        field("cpu_available_processors", info.availableProcessors)
        field("mem_total_bytes", info.totalMemory)
        field("mem_available_bytes", info.availableMemory)
        if (info.memoryError != null) field("mem_error", info.memoryError)
    }
}
