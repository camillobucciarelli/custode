package dev.camillobucciarelli.kdbxKeyVault.autofill

import android.content.Context
import android.content.ContextWrapper
import java.io.File
import kotlin.concurrent.thread
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A clear reports success only when nothing it must forget is left on disk. */
class AndroidAutofillStoreClearTest {
    private val filesDir = java.nio.file.Files.createTempDirectory("autofill").toFile()
    private val context = object : ContextWrapper(null) {
        override fun getApplicationContext(): Context = this
        override fun getFilesDir(): File = this@AndroidAutofillStoreClearTest.filesDir
    }
    private val directory = File(filesDir, "autofill_v2").apply { mkdirs() }
    private val metadata = File(directory, "android_autofill_metadata_v2.json")
    private val encrypted = File(directory, "android_autofill_cache_v2.sealed.json")
    private val declined = File(directory, "android_autofill_declined_saves_v2.json")
    private val pending = File(directory, "android_autofill_pending_associations_v2.json")
    private val session = File(directory, "android_autofill_session_v2.json")
    private val all = listOf(metadata, encrypted, declined)

    @After
    fun tearDown() {
        filesDir.deleteRecursively()
    }

    // No AndroidKeyStore on the JVM, so keychainKeyCleared is always false here.
    private fun clear(databaseId: String? = null) =
        AndroidAutofillStore(context).clearCredentials(databaseId)

    private fun tmpOf(file: File) = File(directory, "${file.name}.tmp")

    /** File.delete() returns false, without throwing, on a non-empty directory. */
    private fun assertLeftBehind(stuck: File, identityStoreCleared: Boolean, warning: String) {
        File(stuck.apply { mkdirs() }, "child").writeText("x")
        val others = all - stuck
        others.forEach { it.writeText("x") }

        val result = clear()

        assertEquals(false, result["cleared"])
        assertEquals(identityStoreCleared, result["identityStoreCleared"])
        assertEquals(listOf(warning, "keystore_key_not_cleared"), result["warnings"])
        others.forEach { assertFalse(it.name, it.exists()) }
    }

    @Test
    fun undeletableMetadataIsNotCleared() =
        assertLeftBehind(metadata, false, "cache_files_not_cleared")

    @Test
    fun undeletableEncryptedCacheIsNotCleared() =
        assertLeftBehind(encrypted, false, "cache_files_not_cleared")

    @Test
    fun undeletableDeclinedSavesIsNotCleared() =
        assertLeftBehind(declined, true, "declined_saves_not_cleared")

    @Test
    fun pendingAssociationsSurviveAClear() {
        (all + pending).forEach { it.writeText("x") }

        assertCleared()

        assertEquals("x", pending.readText())
    }

    @Test
    fun leftoverTempFilesAreRemoved() {
        (all + session).forEach { tmpOf(it).writeText("x") }
        assertCleared()
        (all + session).forEach { assertFalse(it.name, tmpOf(it).exists()) }
    }

    @Test
    fun undeletableTempFileIsNotCleared() {
        listOf(
            Triple(metadata, false, "cache_files_not_cleared"),
            Triple(encrypted, false, "cache_files_not_cleared"),
            Triple(declined, true, "declined_saves_not_cleared"),
        ).forEach { (file, identityStoreCleared, warning) ->
            assertLeftBehind(tmpOf(file), identityStoreCleared, warning)
            tmpOf(file).deleteRecursively()
        }
    }

    @Test
    fun databaseMismatchKeepsPendingAssociations() {
        val cache = AndroidAutofillMetadataCache(ANDROID_AUTOFILL_CACHE_VERSION, "a", 0L, emptyList())
        metadata.writeText(AndroidAutofillJson.metadataCacheToJson(cache))
        pending.writeText("x")

        val result = clear(databaseId = "b")

        assertEquals(false, result["cleared"])
        assertEquals(listOf("database_id_mismatch"), result["warnings"])
        assertTrue(metadata.exists())
        assertTrue(pending.exists())
    }

    private fun save(site: String) =
        AndroidAutofillStore(context).savePendingAssociation(
            metadata = AndroidAutofillCredentialMetadata("entry", "t", "u", "d", emptyList(), 0L),
            requestedTargets = listOf(
                AndroidAutofillServiceIdentifier(AndroidAutofillServiceIdentifierType.Domain, site),
            ),
        )

    private fun publishMetadata() = metadata.writeText(
        AndroidAutofillJson.metadataCacheToJson(
            AndroidAutofillMetadataCache(ANDROID_AUTOFILL_CACHE_VERSION, "a", 0L, emptyList()),
        ),
    )

    @Test
    fun concurrentSavesLoseNoRecord() {
        publishMetadata()

        (0 until 8)
            .map { t -> thread { repeat(10) { save("s$t-$it.example.com") } } }
            .forEach { it.join() }

        assertEquals(80, AndroidAutofillStore(context).readPendingAssociations().size)
    }

    @Test
    fun corruptPendingAssociationsAreReplacedBySave() {
        publishMetadata()
        pending.writeText("{")

        save("example.com")

        assertEquals(1, AndroidAutofillStore(context).readPendingAssociations().size)
    }

    @Test
    fun deletableFilesAreCleared() {
        all.forEach { it.writeText("x") }
        assertCleared()
    }

    @Test
    fun nothingOnDiskIsCleared() = assertCleared()

    private fun assertCleared() {
        val result = clear()

        assertEquals(true, result["cleared"])
        assertEquals(true, result["identityStoreCleared"])
        assertEquals(listOf("keystore_key_not_cleared"), result["warnings"])
        all.forEach { assertFalse(it.name, it.exists()) }
    }
}
