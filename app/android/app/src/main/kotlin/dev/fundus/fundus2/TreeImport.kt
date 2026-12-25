package dev.fundus.fundus2

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import java.io.File
import java.util.UUID

/** Read once through the system picker. The source remains untouched. */
internal class TreeImport(private val context: Context) {
    private val resolver = context.contentResolver
    private val visited = mutableSetOf<String>()
    private var entries = 0

    fun copy(tree: Uri): String {
        val dest = File(context.filesDir, "Import-" + UUID.randomUUID())
        check(dest.mkdir())
        try {
            copyDirectory(tree, DocumentsContract.getTreeDocumentId(tree), dest, 0)
            return dest.absolutePath
        } catch (failure: Exception) {
            dest.deleteRecursively()
            throw failure
        }
    }

    private fun copyDirectory(tree: Uri, id: String, dest: File, depth: Int) {
        check(depth < 100 && visited.add(id))
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE)
        val cursor = resolver.query(children, columns, null, null, null) ?: error("No listing")
        cursor.use {
            while (it.moveToNext()) {
                entries += 1
                check(entries <= 250000)
                val childId = it.getString(0)
                val name = it.getString(1)
                require(name.isNotBlank() && name != "." && name != ".." && '/' !in name && '\\' !in name)
                val target = File(dest, name)
                require(target.canonicalFile.parentFile == dest.canonicalFile && !target.exists())
                if (it.getString(2) == Document.MIME_TYPE_DIR) {
                    check(target.mkdir())
                    copyDirectory(tree, childId, target, depth + 1)
                } else {
                    val uri = DocumentsContract.buildDocumentUriUsingTree(tree, childId)
                    val input = resolver.openInputStream(uri) ?: error("Cannot read document")
                    val size = if (it.isNull(3)) null else it.getLong(3)
                    input.use { stream ->
                        target.outputStream().use { output ->
                            val buffer = ByteArray(128 * 1024)
                            while (true) {
                                val count = stream.read(buffer)
                                if (count < 0) break
                                check(dest.usableSpace > count + 64L * 1024 * 1024)
                                output.write(buffer, 0, count)
                            }
                        }
                    }
                    if (size != null && size >= 0) check(target.length() == size)
                }
            }
        }
    }
}
