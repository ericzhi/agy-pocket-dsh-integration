package io.github.ccch1mneyyy.dsh_app

import android.content.Intent
import android.content.ActivityNotFoundException
import android.net.Uri
import android.os.Bundle
import android.content.pm.PackageManager
import android.os.Process
import android.provider.OpenableColumns
import android.system.Os
import android.system.OsConstants
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.UUID

class AgyPocketActivity : FlutterActivity() {
    private var channel: MethodChannel? = null
    private data class MaterialExport(
        val digest: String, val size: Long, val name: String, val backupToken: String? = null, val outputToken: String? = null,
    )
    private data class DocumentRequest(
        val result: MethodChannel.Result, val bytes: ByteArray?, val stage: Boolean,
        val material: MaterialExport?, val projectZip: Boolean,
    )
    private var pending: DocumentRequest? = null
    private var outputBusy = false
    private var shared: Uri? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) receiveShare(intent)
        Thread {
            try {
                val stage = File(cacheDir.canonicalFile, "agy-output-stage")
                val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
                if (stage.canonicalFile == stage.absoluteFile) {
                    stage.listFiles()?.filter {
                        it.name.matches(Regex("[0-9a-f]{32}\\.bin")) &&
                            it.canonicalFile == it.absoluteFile && it.isFile && it.lastModified() < cutoff
                    }?.forEach { it.delete() }
                }
            } catch (_: java.io.IOException) { /* Cache cleanup can wait. */ }
        }.start()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveShare(intent)
    }

    @Suppress("DEPRECATION")
    private fun receiveShare(incoming: Intent?) {
        if (incoming?.action != Intent.ACTION_SEND || shared != null) return
        if (incoming.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION == 0) return
        val clips = incoming.clipData
        if (clips != null && clips.itemCount != 1) return
        val extra = try { incoming.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) }
            catch (_: RuntimeException) { return }
        val clip = clips?.getItemAt(0)?.uri
        if (extra != null && clip != null && extra != clip) return
        val uri = extra ?: clip ?: return
        if (uri.scheme != "content" || uri.authority.isNullOrBlank()) return
        if (checkUriPermission(uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION) !=
            PackageManager.PERMISSION_GRANTED) return
        shared = uri
        channel?.invokeMethod("agySharedDocumentChanged", null)
    }

    private fun readDocument(uri: Uri, limit: Int): Map<String, Any> {
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "附件"
        val bytes = contentResolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            while (true) {
                val n = input.read(buf, 0, minOf(buf.size, limit + 1 - out.size()))
                if (n < 0) break
                check(n > 0)
                out.write(buf, 0, n)
                require(out.size() <= limit)
            }
            out.toByteArray()
        } ?: error("No document stream")
        return mapOf("name" to name.take(160), "bytes" to bytes, "provider" to (uri.authority ?: "Android"))
    }

    private fun stageDocument(uri: Uri, projectZip: Boolean = false): Map<String, Any> {
        val limit = (if (projectZip) 128L else 64L) * 1024 * 1024
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "附件"
        val dir = File(noBackupFilesDir, "agy-pocket/material-stage")
        check(dir.isDirectory || dir.mkdirs() || dir.isDirectory)
        val token = UUID.randomUUID().toString().replace("-", "")
        val temp = File(dir, "$token.part")
        val ready = File(dir, "$token.ready")
        check(temp.createNewFile())
        try {
            var total = 0L
            contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(temp).use { output ->
                    val chunk = ByteArray(64 * 1024)
                    while (true) {
                        val count = input.read(chunk)
                        if (count < 0) break
                        check(count > 0)
                        total += count
                        require(total <= limit)
                        output.write(chunk, 0, count)
                    }
                    require(total > 0)
                    output.fd.sync()
                }
            } ?: error("No document stream")
            check(temp.renameTo(ready))
            return mapOf("name" to name.take(160), "token" to token, "size" to total,
                "provider" to (uri.authority ?: "Android"))
        } finally {
            temp.delete()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/app").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "agyPocketPaths" -> result.success(mapOf(
                        "private" to File(noBackupFilesDir, "agy-pocket").absolutePath,
                        "binary" to File(applicationInfo.nativeLibraryDir, "libagy.so").absolutePath,
                    ))
                    "agyOpenGoogleAuthorization" -> {
                        val uri = call.argument<String>("url")?.let(Uri::parse)
                        if (uri == null || uri.scheme != "https" ||
                            uri.encodedAuthority != "accounts.google.com" || uri.fragment != null ||
                            uri.query.isNullOrEmpty() ||
                            uri.encodedPath !in setOf("/o/oauth2/auth", "/o/oauth2/v2/auth")
                        ) result.error("invalid_url", "Not a Google authorization URL", null)
                        else try {
                            startActivity(Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE))
                            result.success(true)
                        } catch (_: ActivityNotFoundException) { result.success(false) }
                    }
                    "agySharedDocumentAvailable" -> result.success(shared != null)
                    "agyDismissSharedDocument" -> {
                        shared = null
                        result.success(null)
                    }
                    "agyReadSharedDocument" -> {
                        val uri = shared
                        if (uri == null) result.success(null)
                        else {
                            shared = null
                            Thread {
                                try {
                                    val data = stageDocument(uri)
                                    runOnUiThread { result.success(data) }
                                } catch (_: Exception) {
                                    runOnUiThread { result.error("share_io", "Unable to read the shared file", null) }
                                }
                            }.start()
                        }
                    }
                    "agyPickDocument" -> document(result, null)
                    "agyPickMaterial" -> document(result, null, stage = true)
                    "agyListOutputs", "agyExportOutput" -> {
                        val chat = call.argument<String>("chat")
                        val name = call.argument<String>("name")
                        val listing = call.method == "agyListOutputs"
                        if (chat == null || !chat.matches(Regex("[0-9a-f]{32}")) ||
                            (!listing && (name == null || !validOutputName(name)))) {
                            result.error("invalid_output", "Invalid conversation output", null)
                        } else if (!listing && (pending != null || outputBusy)) {
                            result.error("busy", "Another export is active", null)
                        } else {
                            if (!listing) outputBusy = true
                            Thread {
                                try {
                                    if (listing) {
                                        val found = listOutputFiles(chat)
                                        runOnUiThread { result.success(found) }
                                    } else {
                                        val exported = stageOutputFile(chat, name!!)
                                        runOnUiThread {
                                            outputBusy = false
                                            if (isFinishing || isDestroyed || pending != null) {
                                                discardOutput(exported)
                                                result.error("busy", "Export could not start", null)
                                            } else document(result, null, material = exported)
                                        }
                                    }
                                } catch (_: Exception) {
                                    runOnUiThread {
                                        if (!listing) outputBusy = false
                                        result.error("output_io", "Cannot verify selected output", null)
                                    }
                                }
                            }.start()
                        }
                    }

                    "agyExportMaterial" -> {
                        val digest = call.argument<String>("digest")
                        val size = call.argument<Number>("size")?.toLong()
                        val name = call.argument<String>("name")
                            ?.filterNot { it.isISOControl() || it == '/' || it == '\\' }
                            ?.trim()?.take(160)?.takeUnless { it.isEmpty() || it == "." || it == ".." }
                        if (digest == null || !digest.matches(Regex("[0-9a-f]{64}")) ||
                            size == null || size !in 1L..(64L * 1024 * 1024)) {
                            result.error("invalid_export", "Invalid material reference", null)
                        } else document(result, null, material = MaterialExport(digest, size, name ?: "AGY-file"))
                    }
                    "agyPickProjectBackup" -> document(result, null, stage = true, projectZip = true)
                    "agyExportProjectBackup" -> {
                        val token = call.argument<String>("token")
                        val digest = call.argument<String>("digest")
                        val size = call.argument<Number>("size")?.toLong()
                        if (token == null || !token.matches(Regex("[0-9a-f]{32}")) ||
                            digest == null || !digest.matches(Regex("[0-9a-f]{64}")) ||
                            size == null || size !in 1L..(128L * 1024 * 1024)) {
                            result.error("invalid_export", "Invalid project backup reference", null)
                        } else document(result, null, material = MaterialExport(digest, size, "AGY-project.zip", token))
                    }
                    "agySaveDocument" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null || bytes.size > 1048576)
                            result.error("size", "The reply exceeds the private preview limit", null)
                        else document(result, bytes)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }


    private fun validOutputName(name: String): Boolean =
        name.length in 1..150 && !name.startsWith(".") &&
            name.none { it.isISOControl() || it == '/' || it == '\\' || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }

    private val outputLimit = 512L * 1024 * 1024

    // Anchor each child lookup to its already-open parent. Never follow links.
    private fun <T> withOutputDirectory(chat: String, action: (String) -> T): T {
        require(chat.matches(Regex("[0-9a-f]{32}")))
        val flags = OsConstants.O_RDONLY or OsConstants.O_NONBLOCK or OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC
        fun descend(parent: String, names: List<String>): T {
            if (names.isEmpty()) return action(parent)
            val raw = Os.open("$parent/${names.first()}", flags, 0)
            try {
                check(OsConstants.S_ISDIR(Os.fstat(raw).st_mode))
                return android.os.ParcelFileDescriptor.dup(raw).use { dir ->
                    descend("/proc/self/fd/${dir.fd}", names.drop(1))
                }
            } finally {
                Os.close(raw)
            }
        }
        return descend(noBackupFilesDir.canonicalPath, listOf("agy-pocket", "workspaces", chat, "outputs"))
    }

    private fun listOutputFiles(chat: String): List<String> = try {
        withOutputDirectory(chat) { folder ->
            File(folder).listFiles().orEmpty().asSequence()
                .filter { validOutputName(it.name) }
                .mapNotNull { file ->
                    try {
                        val info = Os.lstat(file.path)
                        if (OsConstants.S_ISREG(info.st_mode) && info.st_nlink == 1L && info.st_size in 1L..outputLimit) file.name else null
                    } catch (_: android.system.ErrnoException) { null }
                }.sorted().take(200).toList()
        }
    } catch (error: android.system.ErrnoException) {
        if (error.errno == OsConstants.ENOENT) emptyList() else throw error
    }

    private fun stageOutputFile(chat: String, name: String): MaterialExport {
        require(validOutputName(name))
        val staging = File(cacheDir.canonicalFile, "agy-output-stage").apply { mkdirs() }
        check(staging.canonicalFile == staging.absoluteFile && staging.isDirectory)
        val token = UUID.randomUUID().toString().replace("-", "")
        val snapshot = File(staging, "$token.bin")
        var committed = false
        try {
            val result = withOutputDirectory(chat) { folder ->
                val source = File(folder, name)
                val fd = Os.open(source.path, OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or
                    OsConstants.O_NONBLOCK or OsConstants.O_CLOEXEC, 0)
                try {
                    val before = Os.fstat(fd)
                    val named = Os.lstat(source.path)
                    check(OsConstants.S_ISREG(before.st_mode) &&
                        before.st_nlink == 1L && before.st_size in 1L..outputLimit &&
                        named.st_dev == before.st_dev && named.st_ino == before.st_ino)
                    val digest = MessageDigest.getInstance("SHA-256")
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    check(snapshot.createNewFile())
                    FileOutputStream(snapshot).use { output ->
                        while (true) {
                            val n = Os.read(fd, buffer, 0, buffer.size)
                            if (n == 0) break
                            total += n
                            check(total <= before.st_size)
                            output.write(buffer, 0, n)
                            digest.update(buffer, 0, n)
                        }
                    }
                    val after = Os.fstat(fd)
                    val lastNamed = Os.lstat(source.path)
                    check(total == before.st_size && total == after.st_size &&
                        before.st_mtime == after.st_mtime && before.st_ctime == after.st_ctime &&
                        lastNamed.st_dev == after.st_dev && lastNamed.st_ino == after.st_ino &&
                        after.st_nlink == 1L)
                    MaterialExport(digest.digest().joinToString("") { "%02x".format(it.toInt() and 255) },
                        total, name, outputToken = token)
                } finally {
                    Os.close(fd)
                }
            }
            committed = true
            return result
        } finally {
            if (!committed) snapshot.delete()
        }
    }

    private fun discardOutput(material: MaterialExport?) {
        material?.outputToken?.let {
            File(cacheDir.canonicalFile, "agy-output-stage/$it.bin").delete()
        }
    }

    private fun exportMaterial(uri: Uri, material: MaterialExport) {
        val subdir = if (material.backupToken == null) "materials-v1" else "backup-stage"
        val dir = (if (material.outputToken == null) File(noBackupFilesDir, "agy-pocket/$subdir") else File(cacheDir.canonicalFile, "agy-output-stage")).canonicalFile
        val name = if (material.outputToken != null) "${material.outputToken}.bin" else if (material.backupToken == null) "${material.digest}.bin" else "${material.backupToken}.zip"
        val source = File(dir, name)
        check(source.canonicalFile == source && source.isFile)
        FileInputStream(source).use { input ->
            val buffer = ByteArray(64 * 1024)
            fun transfer(write: ((ByteArray, Int) -> Unit)? = null) {
                val hash = MessageDigest.getInstance("SHA-256")
                var total = 0L
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    check(n > 0)
                    total += n
                    check(total <= material.size)
                    hash.update(buffer, 0, n)
                    write?.invoke(buffer, n)
                }
                check(total == material.size &&
                    hash.digest().joinToString("") { "%02x".format(it.toInt() and 255) } == material.digest)
            }
            transfer()
            input.channel.position(0)
            contentResolver.openOutputStream(uri, "wt")?.use { output ->
                transfer { bytes, size -> output.write(bytes, 0, size) }
            } ?: error("No document stream")
        }
        if (material.backupToken != null || material.outputToken != null) {
            val actual = MessageDigest.getInstance("SHA-256")
            var total = 0L
            val buffer = ByteArray(64 * 1024)
            contentResolver.openInputStream(uri)?.use { input ->
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    check(n > 0)
                    total += n
                    check(total <= material.size)
                    actual.update(buffer, 0, n)
                }
            } ?: error("Cannot reopen saved backup")
            check(total == material.size &&
                actual.digest().joinToString("") { "%02x".format(it.toInt() and 255) } == material.digest)
        }
    }

    private fun document(
        result: MethodChannel.Result, bytes: ByteArray?, stage: Boolean = false,
        material: MaterialExport? = null, projectZip: Boolean = false,
    ) {
        if (pending != null) {
            result.error("busy", "A document dialog is already open", null)
            return
        }
        val save = bytes != null || material != null
        val request = Intent(if (save) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(if (material?.backupToken != null) "application/zip" else if (material != null) "application/octet-stream" else if (save) "text/plain" else "*/*")
        if (projectZip) request.putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"))
        if (save) request.putExtra(Intent.EXTRA_TITLE, material?.name ?: "AGY-结果.txt")
        pending = DocumentRequest(result, bytes, stage, material, projectZip)
        try { startActivityForResult(request, 721) } catch (_: ActivityNotFoundException) {
            pending = null
            discardOutput(material)
            result.error("picker_missing", "Android document picker is unavailable", null)
        }
    }

    @Deprecated("Activity result callback for the Android document picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 721) return
        val (reply, outgoing, stage, material, projectZip) = pending ?: return
        pending = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null || uri.scheme != "content") {
            discardOutput(material)
            reply.success(null)
            return
        }
        Thread {
            try {
                val value: Any = if (material != null) {
                    exportMaterial(uri, material)
                    true
                } else if (outgoing == null) {
                    if (stage) stageDocument(uri, projectZip) else readDocument(uri, 16384)
                } else {
                    contentResolver.openOutputStream(uri)?.use { it.write(outgoing) }
                        ?: error("No document stream")
                    true
                }
                runOnUiThread { reply.success(value) }
            } catch (_: Exception) {
                runOnUiThread { reply.error("document_io", "Unable to read or write the document", null) }
            } finally {
                discardOutput(material)
            }
        }.start()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        pending?.result?.success(null)
        pending = null
        channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
