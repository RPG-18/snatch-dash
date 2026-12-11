package com.opendash.opendash_dash_engine.util

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.zip.ZipFile
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DiagnosticsExporterTest {
    private lateinit var root: File

    @BeforeTest
    fun setUp() {
        root = Files.createTempDirectory("diagnostics-export").toFile()
    }

    @AfterTest
    fun tearDown() {
        root.deleteRecursively()
    }

    private fun file(path: String, bytes: ByteArray): File = File(root, path).also {
        assertTrue(it.parentFile!!.isDirectory || it.parentFile!!.mkdirs())
        it.writeBytes(bytes)
    }

    @Test
    fun `exports every direct diagnostic and both app logs without changing sources`() {
        val sources = linkedMapOf(
            "app_log.old.txt" to "old application log".toByteArray(),
            "app_log.txt" to "active application log".toByteArray(),
            "diag/ride-one.log" to "first ride".toByteArray(),
            "diag/ride-two.log" to "second ride".toByteArray(),
            "diag/ride-three.log" to "unpaired ride".toByteArray(),
            "diag/ride-one.pcapng" to byteArrayOf(10, 13, 13, 10, 0, -1),
            "diag/orphan.pcapng" to byteArrayOf(0, 1, -128, -1),
            "diag/crash.txt" to "crash evidence".toByteArray(),
        )
        val files = sources.mapValues { (name, bytes) -> file(name, bytes) }
        file("maps/private.pmtiles", byteArrayOf(42))
        file("diag/nested/ignored.log", byteArrayOf(43))
        Files.createSymbolicLink(File(root, "diag/link.log").toPath(), files.getValue("app_log.txt").toPath())
        val target = File(root, "export.zip")
        DiagnosticsExporter.writeArchive(target, listOf(files.getValue("app_log.txt"), files.getValue("app_log.old.txt")), File(root, "diag"), "model=телефон\n")
        ZipFile(target).use { zip ->
            assertEquals(sources.keys.sorted() + "sysinfo.txt", zip.entries().asSequence().map { it.name }.toList())
            for ((name, bytes) in sources) {
                assertContentEquals(bytes, zip.getInputStream(zip.getEntry(name)).use { it.readBytes() })
                assertContentEquals(bytes, files.getValue(name).readBytes())
            }
            assertEquals("model=телефон\n", zip.getInputStream(zip.getEntry("sysinfo.txt")).bufferedReader().use { it.readText() })
        }
    }

    @Test
    fun `first launch still exports system information`() {
        val target = File(root, "empty.zip")
        DiagnosticsExporter.writeArchive(target, emptyList(), File(root, "absent"), "model=phone\n")
        ZipFile(target).use { zip ->
            assertEquals(listOf("sysinfo.txt"), zip.entries().asSequence().map { it.name }.toList())
            assertEquals("model=phone\n", zip.getInputStream(zip.getEntry("sysinfo.txt")).bufferedReader().use { it.readText() })
        }
    }

    @Test
    fun `disappeared selected input removes only the unfinished archive`() {
        val previous = File(root, "previous.zip")
        DiagnosticsExporter.writeArchive(previous, emptyList(), File(root, "diag"), "previous\n")
        val previousBytes = previous.readBytes()
        val input = file("app_log.txt", byteArrayOf(1))
        val selected = listOf(input)
        assertTrue(input.delete())
        val target = File(root, "failed.zip")
        assertFailsWith<IOException> {
            DiagnosticsExporter.writeArchive(target, selected, File(root, "diag"), "new\n")
        }
        assertFalse(target.exists())
        assertContentEquals(previousBytes, previous.readBytes())
        assertFailsWith<IOException> {
            DiagnosticsExporter.writeArchive(previous, emptyList(), File(root, "diag"), "replacement\n")
        }
        assertContentEquals(previousBytes, previous.readBytes())
    }

    @Test
    fun `duplicate basenames and non-directory diagnostics are errors`() {
        val a = file("a/log.txt", byteArrayOf(1))
        val b = file("b/log.txt", byteArrayOf(2))
        val target = File(root, "failed.zip")
        assertFailsWith<IOException> {
            DiagnosticsExporter.writeArchive(target, listOf(a, b), File(root, "diag"), "info")
        }
        assertFalse(target.exists())
        val diag = file("diag", byteArrayOf(3))
        assertFailsWith<IOException> {
            DiagnosticsExporter.writeArchive(target, emptyList(), diag, "info")
        }
        assertFalse(target.exists())
    }

    @Test
    fun `bounded copy ignores appended bytes and rejects premature EOF`() {
        val input = ByteArrayInputStream(byteArrayOf(1, 2, 3, 4, 5))
        val output = ByteArrayOutputStream()
        DiagnosticsExporter.copyPrefix(input, output, 3, ByteArray(2))
        assertContentEquals(byteArrayOf(1, 2, 3), output.toByteArray())
        assertEquals(4, input.read())
        assertFailsWith<EOFException> {
            DiagnosticsExporter.copyPrefix(ByteArrayInputStream(byteArrayOf(1, 2)), ByteArrayOutputStream(), 3, ByteArray(2))
        }
    }

    @Test
    fun `system information preserves Android fields and long RAM values`() {
        val info = DiagnosticsExporter.Sysinfo("maker", "brand", "model", "16", 36, "hardware", "soc maker", "soc model", listOf("arm64-v8a", "armeabi-v7a"), 8, 8589934592L, 4294967296L, null)
        assertEquals(
            "manufacturer=maker\nbrand=brand\nmodel=model\nandroid_release=16\nandroid_sdk=36\n" +
                "cpu_hardware=hardware\ncpu_soc_manufacturer=soc maker\ncpu_soc_model=soc model\n" +
                "cpu_abis=arm64-v8a, armeabi-v7a\ncpu_available_processors=8\n" +
                "mem_total_bytes=8589934592\nmem_available_bytes=4294967296\n",
            DiagnosticsExporter.formatSysinfo(info),
        )
        val unavailable = DiagnosticsExporter.formatSysinfo(info.copy(hardware = "unknown", socManufacturer = "", socModel = "unavailable (API < 31)", totalMemory = null, availableMemory = null, memoryError = "service\nfailed\rnow"))
        assertTrue(unavailable.contains("cpu_hardware=unavailable\n"))
        assertTrue(unavailable.contains("cpu_soc_manufacturer=unavailable\n"))
        assertTrue(unavailable.contains("cpu_soc_model=unavailable (API < 31)\n"))
        assertTrue(unavailable.contains("mem_total_bytes=unavailable\nmem_available_bytes=unavailable\nmem_error=service failed now\n"))
        assertTrue(DiagnosticsExporter.formatSysinfo(info.copy(availableMemory = 0)).contains("mem_available_bytes=0\n"))
    }
}
