package codeux.design.filepicker.file_picker_writable

import android.app.Activity
import android.app.Activity.RESULT_OK
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.content.UriPermission
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import androidx.annotation.MainThread
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileNotFoundException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

interface ActivityProvider : CoroutineScope {
  val activity: Activity?
  fun logDebug(message: String, e: Throwable? = null)
  @MainThread fun openFile(fileInfo: Map<String, String>)
  @MainThread fun handleOpenUri(uri: Uri)
}

class FilePickerWritableImpl(private val plugin: ActivityProvider) :
        PluginRegistry.ActivityResultListener, PluginRegistry.NewIntentListener {

  companion object {
    const val REQUEST_CODE_OPEN_FILE = 40832
    const val REQUEST_CODE_CREATE_FILE = 40833
    const val REQUEST_CODE_OPEN_DIRECTORY = 40834
  }

  private var filePickerCreateFile: File? = null
  private var filePickerResult: MethodChannel.Result? = null

  private var isInitialized = false
  private var initOpenUrl: Uri? = null

  @MainThread
  fun openFilePicker(result: MethodChannel.Result, allowedExtensions: String) {
    if (filePickerResult != null) {
      throw FilePickerException("Invalid lifecycle, only one call at a time.")
    }
    filePickerResult = result

    // "media" limits the picker to audio and video; anything else ("*", the Dart default, "subtitles") allows every
    // file, as on iOS (UTType.item).
    val mimeTypes = if (allowedExtensions == "media") arrayOf("audio/*", "video/*") else arrayOf("*/*")

    val intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
              addCategory(Intent.CATEGORY_OPENABLE)
              type = "*/*"
              putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
            }

    val activity = requireActivity()
    try {
      activity.startActivityForResult(intent, REQUEST_CODE_OPEN_FILE)
    } catch (e: ActivityNotFoundException) {
      filePickerResult = null
      plugin.logDebug("exception while launcing file picker", e)
      result.error("FilePickerNotAvailable", "Unable to start file picker, $e", null)
    }
  }

  @MainThread
  fun openFilePickerForCreate(result: MethodChannel.Result, path: String) {
    if (filePickerResult != null) {
      throw FilePickerException("Invalid lifecycle, only one call at a time.")
    }
    val file = File(path)
    filePickerResult = result
    filePickerCreateFile = file
    val intent =
            Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
              addCategory(Intent.CATEGORY_OPENABLE)
              //      type = "application/x-keepass"
              type = "*/*"
              putExtra(Intent.EXTRA_TITLE, file.name)
            }
    val activity = requireActivity()
    try {
      activity.startActivityForResult(intent, REQUEST_CODE_CREATE_FILE)
    } catch (e: ActivityNotFoundException) {
      filePickerResult = null
      plugin.logDebug("exception while launcing file picker", e)
      result.error("FilePickerNotAvailable", "Unable to start file picker, $e", null)
    }
  }

  @MainThread
  fun openDirectoryPicker(result: MethodChannel.Result) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
      result.error(
              "UnsupportedOperation",
              "Directory picking requires Android 5.0 (API 21) or higher.",
              null
      )
      return
    }
    if (filePickerResult != null) {
      throw FilePickerException("Invalid lifecycle, only one call at a time.")
    }
    val activity = requireActivity()
    filePickerResult = result

    val intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
              addFlags(
                      Intent.FLAG_GRANT_READ_URI_PERMISSION or
                              Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                              Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
              )
            }

    try {
      activity.startActivityForResult(intent, REQUEST_CODE_OPEN_DIRECTORY)
    } catch (e: ActivityNotFoundException) {
      filePickerResult = null
      plugin.logDebug("exception while launching directory picker", e)
      result.error("FilePickerNotAvailable", "Unable to start directory picker, $e", null)
    }
  }

  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
    if (!arrayOf(REQUEST_CODE_OPEN_FILE, REQUEST_CODE_CREATE_FILE, REQUEST_CODE_OPEN_DIRECTORY)
                    .contains(requestCode)
    ) {
      plugin.logDebug("Unknown requestCode $requestCode - ignore")
      return false
    }

    val result =
            filePickerResult
                    ?: return false.also {
                      plugin.logDebug(
                              "We have no active result, so activity result was not for us."
                      )
                    }
    filePickerResult = null

    plugin.logDebug("onActivityResult($requestCode, $resultCode, ${data?.data})")

    if (resultCode == Activity.RESULT_CANCELED) {
      plugin.logDebug("Activity result was canceled.")
      result.success(null)
      return true
    } else if (resultCode != RESULT_OK) {
      result.error("InvalidResult", "Got invalid result $resultCode", null)
      return true
    }
    plugin.launch {
      try {
        when (requestCode) {
          REQUEST_CODE_OPEN_FILE -> {
            val fileUri = data?.data
            if (fileUri != null) {
              plugin.logDebug("Got result $fileUri")
              handleFileUriResponse(result, fileUri)
            } else {
              plugin.logDebug("Got RESULT_OK with null fileUri?")
              result.success(null)
            }
          }
          REQUEST_CODE_CREATE_FILE -> {
            val initialFileContent =
                    filePickerCreateFile
                            ?: throw FilePickerException(
                                    "illegal state - filePickerCreateFile was null"
                            )
            val fileUri = requireNotNull(data?.data) { "RESULT_OK with null file uri $data" }
            plugin.logDebug("Got result $fileUri")
            handleFileUriCreateResponse(result, fileUri, initialFileContent)
          }
          REQUEST_CODE_OPEN_DIRECTORY -> {
            val treeUri = data?.data
            if (treeUri != null) {
              if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
                result.error(
                        "UnsupportedOperation",
                        "Directory picking requires Android 5.0 (API 21) or higher.",
                        null
                )
              } else {
                plugin.logDebug("Got directory result $treeUri")
                handleDirectoryUriResponse(result, treeUri)
              }
            } else {
              plugin.logDebug("Got RESULT_OK with null treeUri?")
              result.success(null)
            }
          }
          else -> {
            // can never happen, we already checked the result code.
            throw IllegalStateException("Unexpected requestCode $requestCode")
          }
        }
      } catch (e: Exception) {
        plugin.logDebug("Error during handling file picker result.", e)
        result.error("FatalError", "Error handling file picker callback. $e", null)
      }
    }
    return true
  }

  @MainThread
  @RequiresApi(Build.VERSION_CODES.LOLLIPOP)
  private suspend fun handleDirectoryUriResponse(result: MethodChannel.Result, treeUri: Uri) {
    val activity = requireActivity()
    val contentResolver = activity.applicationContext.contentResolver

    val directoryInfo =
            withContext(Dispatchers.IO) {
              var persistable = false
              try {
                contentResolver.takePersistableUriPermission(
                        treeUri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
                persistable = true
              } catch (e: SecurityException) {
                plugin.logDebug("Couldn't take persistable read URI permission on $treeUri", e)
              }

              val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
              val treeDocumentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)

              var queriedFolderName: String? = null
              try {
                contentResolver.query(
                        treeDocumentUri,
                        arrayOf(OpenableColumns.DISPLAY_NAME),
                        null,
                        null,
                        null
                )?.use { cursor ->
                  if (cursor.moveToFirst()) {
                    val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIndex >= 0 && !cursor.isNull(nameIndex)) {
                      queriedFolderName = cursor.getString(nameIndex)
                    }
                  }
                }
              } catch (e: Exception) {
                plugin.logDebug("Couldn't query display name for tree $treeUri", e)
              }

              val folderName =
                      queriedFolderName?.takeIf { it.isNotBlank() }
                              ?: fallbackNameFromDocumentId(treeDocId)

              val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, treeDocId)
              val projection =
                      arrayOf(
                              DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                              DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                              DocumentsContract.Document.COLUMN_MIME_TYPE
                      )
              val files = mutableListOf<Map<String, String>>()
              contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
                val idIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
                val nameIndex =
                        cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                val mimeIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)

                while (cursor.moveToNext()) {
                  val childDocId =
                          if (idIndex >= 0 && !cursor.isNull(idIndex)) cursor.getString(idIndex)
                          else null
                  if (childDocId.isNullOrEmpty()) {
                    continue
                  }
                  val mimeType =
                          if (mimeIndex >= 0 && !cursor.isNull(mimeIndex))
                                  cursor.getString(mimeIndex)
                          else null
                  if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                    continue
                  }
                  val displayName =
                          if (nameIndex >= 0 && !cursor.isNull(nameIndex))
                                  cursor.getString(nameIndex)
                          else null
                  if (displayName != null && displayName.startsWith(".")) {
                    continue
                  }
                  val fileName =
                          displayName?.takeIf { it.isNotEmpty() }
                                  ?: fallbackNameFromDocumentId(childDocId)
                  if (fileName.startsWith(".")) {
                    continue
                  }
                  val childUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, childDocId)
                  files.add(
                          mapOf(
                                  "identifier" to childUri.toString(),
                                  "uri" to childUri.toString(),
                                  "fileName" to fileName,
                                  "persistable" to persistable.toString()
                          )
                  )
                }
              }

              files.sortWith(
                      compareBy<Map<String, String>, String>(String.CASE_INSENSITIVE_ORDER) {
                        it["fileName"].orEmpty()
                      }.thenBy { it["fileName"].orEmpty() }
              )

              mapOf(
                      "name" to folderName,
                      "uri" to treeUri.toString(),
                      "identifier" to treeUri.toString(),
                      "files" to files
              )
            }

    result.success(directoryInfo)
  }

  private fun fallbackNameFromDocumentId(docId: String): String {
    val decoded = Uri.decode(docId).trimEnd('/', ':')
    if (decoded.isEmpty()) {
      return docId
    }
    val afterSlash = decoded.substringAfterLast('/')
    val afterColon = afterSlash.substringAfterLast(':')
    return afterColon.ifBlank { decoded }
  }

  @MainThread
  private suspend fun handleFileUriCreateResponse(
          result: MethodChannel.Result,
          fileUri: Uri,
          initialFileContent: File
  ) {
    val activity = requireActivity()
    val contentResolver = activity.applicationContext.contentResolver
    val takeFlags: Int =
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    contentResolver.takePersistableUriPermission(fileUri, takeFlags)

    writeFileWithIdentifier(result, fileUri.toString(), initialFileContent)
  }

  @MainThread
  private suspend fun handleFileUriResponse(result: MethodChannel.Result, fileUri: Uri) {
    copyContentUriAndReturn(result, fileUri)
  }

  @MainThread
  suspend fun readFileWithIdentifier(result: MethodChannel.Result, identifier: String) {
    val fileUri = Uri.parse(identifier)
    ensureReadable(fileUri)
    copyContentUriAndReturn(result, fileUri)
  }

  /**
   * Opens and closes [fileUri] for reading. A document provider can keep
   * answering metadata queries for a file that was deleted, so only opening
   * it shows that the file is gone. Throws [FileNotFoundException] then,
   * like iOS does when a bookmark no longer resolves.
   */
  private suspend fun ensureReadable(fileUri: Uri) = withContext(Dispatchers.IO) {
    val contentResolver = requireActivity().applicationContext.contentResolver
    contentResolver.openFileDescriptor(fileUri, "r")?.close()
      ?: throw FileNotFoundException("No such file or directory: $fileUri")
  }

  @MainThread
  suspend fun closeFileWithIdentifier(result: MethodChannel.Result, identifier: String) {
    result.success(mapOf("uri" to Uri.parse(identifier).toString()))
  }

  @MainThread
  private suspend fun copyContentUriAndReturn(
    result: MethodChannel.Result,
    fileUri: Uri
  ) {

    result.success(copyContentUriAndReturnFileInfo(fileUri))
  }

  private fun hasPersistedTreeReadPermission(contentResolver: ContentResolver, uri: Uri): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP ||
            uri.scheme != ContentResolver.SCHEME_CONTENT
    ) {
      return false
    }
    val authority = uri.authority ?: return false
    val treeDocId =
            try {
              DocumentsContract.getTreeDocumentId(uri)
            } catch (_: IllegalArgumentException) {
              return false
            }
    val parentTreeUri = DocumentsContract.buildTreeDocumentUri(authority, treeDocId)
    return contentResolver.persistedUriPermissions.any {
      it.isReadPermission && it.uri == parentTreeUri
    }
  }

  @MainThread
  private suspend fun copyContentUriAndReturnFileInfo(
    fileUri: Uri
  ): Map<String, String> {
    val activity = requireActivity()

    val contentResolver = activity.applicationContext.contentResolver

    return withContext(Dispatchers.IO) {
      var persistable = hasPersistedTreeReadPermission(contentResolver, fileUri)
      if (!persistable) {
        try {
          val takeFlags: Int =
                  Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
          contentResolver.takePersistableUriPermission(fileUri, takeFlags)
          persistable = true
        } catch (e: SecurityException) {
          plugin.logDebug(
                  "Couldn't take persistable R/W URI permission on $fileUri, trying read-only",
                  e
          )
          try {
            contentResolver.takePersistableUriPermission(
                    fileUri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
            persistable = true
          } catch (readEx: SecurityException) {
            persistable =
                    contentResolver.persistedUriPermissions.any {
                      it.isReadPermission && it.uri == fileUri
                    }
            if (!persistable) {
              plugin.logDebug("Couldn't take persistable read URI permission on $fileUri", readEx)
            }
          }
        }
      }

      val fileName = readFileInfo(fileUri, contentResolver)

      mapOf(
        "path" to fileUri.toString(),
        "identifier" to fileUri.toString(),
        "persistable" to persistable.toString(),
        "fileName" to fileName,
        "uri" to fileUri.toString()
      )
    }
  }

  private suspend fun readFileInfo(uri: Uri, contentResolver: ContentResolver): String =
          withContext(Dispatchers.IO) {
            // The query, because it only applies to a single document, returns only
            // one row. There's no need to filter, sort, or select fields,
            // because we want all fields for one document.
            val cursor: Cursor? = contentResolver.query(uri, null, null, null, null, null)

            cursor?.use {
              if (!it.moveToFirst()) {
                throw FilePickerException(
                        "Cursor returned empty while trying to read file info for $uri"
                )
              }

              // Note it's called "Display Name". This is
              // provider-specific, and might not necessarily be the file name.
              val nameIndex = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
              val rawDisplayName =
                      if (nameIndex >= 0 && !it.isNull(nameIndex)) {
                        it.getString(nameIndex)
                      } else {
                        null
                      }
              val displayName: String =
                      rawDisplayName?.takeIf { name -> name.isNotEmpty() }
                              ?: Uri.decode(uri.lastPathSegment ?: uri.toString())
              plugin.logDebug("Display Name: $displayName")
              displayName
            }
                    ?: throw FilePickerException("Unable to load file info from $uri")
          }

  fun onDetachedFromActivity(binding: ActivityPluginBinding) {
    binding.removeActivityResultListener(this)
  }

  fun onAttachedToActivity(binding: ActivityPluginBinding) {
    binding.addActivityResultListener(this)
    binding.addOnNewIntentListener(this)
    onNewIntent(binding.activity.intent)
  }

  @MainThread
  suspend fun writeFileWithIdentifier(
          result: MethodChannel.Result,
          identifier: String,
          file: File
  ) {
    if (!file.exists()) {
      throw FilePickerException("File at source not found. $file")
    }
    val fileUri = Uri.parse(identifier)
    val activity = requireActivity()
    val contentResolver = activity.contentResolver
    withContext(Dispatchers.IO) {
      // with Android 10 and later, use wt
      // https://issuetracker.google.com/issues/135714729?pli=1
      // https://github.com/hpoul/file_picker_writable/issues/23
      val writeMode = "wt".takeIf { Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q } ?: "w"
      contentResolver.openOutputStream(fileUri, writeMode).use { output ->
        require(output != null)
        file.inputStream().use { input -> input.copyTo(output) }
      }
    }
    copyContentUriAndReturn(result, fileUri)
  }

  private fun releaseFlagsFor(permission: UriPermission): Int {
    var flags = 0
    if (permission.isReadPermission) {
      flags = flags or Intent.FLAG_GRANT_READ_URI_PERMISSION
    }
    if (permission.isWritePermission) {
      flags = flags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    }
    return flags
  }

  fun disposeIdentifier(identifier: String) {
    val activity = requireActivity()
    val contentResolver = activity.applicationContext.contentResolver
    val uri = Uri.parse(identifier)
    val heldPermission = contentResolver.persistedUriPermissions.firstOrNull { it.uri == uri }
    if (heldPermission != null) {
      val releaseFlags = releaseFlagsFor(heldPermission)
      if (releaseFlags != 0) {
        contentResolver.releasePersistableUriPermission(uri, releaseFlags)
      }
      return
    }
    if (hasPersistedTreeReadPermission(contentResolver, uri)) {
      plugin.logDebug(
              "Skipping disposeIdentifier for tree-child URI $uri; dispose the parent directory identifier to revoke the tree grant."
      )
      return
    }
    val takeFlags =
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    contentResolver.releasePersistableUriPermission(uri, takeFlags)
  }

  fun disposeAllIdentifiers() {
    val activity = requireActivity()
    val contentResolver = activity.applicationContext.contentResolver
    for (permission in contentResolver.persistedUriPermissions) {
      val releaseFlags = releaseFlagsFor(permission)
      if (releaseFlags != 0) {
        plugin.logDebug("Releasing identifier: $permission (flags=$releaseFlags)")
        contentResolver.releasePersistableUriPermission(permission.uri, releaseFlags)
      }
    }
  }

  private fun requireActivity() =
          (plugin.activity
                  ?: throw FilePickerException("Illegal state, expected activity to be there."))

  private val CONTENT_PROVIDER_SCHEMES =
          setOf(
                  ContentResolver.SCHEME_CONTENT,
                  ContentResolver.SCHEME_FILE,
                  ContentResolver.SCHEME_ANDROID_RESOURCE
          )

  override fun onNewIntent(intent: Intent): Boolean {
    val data = intent.data
    val scheme = data?.scheme

    plugin.logDebug("onNewIntent($data)")
    if (data == null) {
      return false
    }
    //    if (scheme == null || !CONTENT_PROVIDER_SCHEMES.contains(scheme)) {
    //      plugin.logDebug("Not handling url $data (no supported scheme
    // $CONTENT_PROVIDER_SCHEMES)")
    //      return false
    //    }
    plugin.launch {
      try {
        if (isInitialized) {
          handleUri(data)
        } else {
          initOpenUrl = data
        }
      } catch (exception: Exception) {
        plugin.logDebug("Error while handling intent for $data", exception)
      }
    }
    return true
  }

  @MainThread
  suspend fun init() {
    isInitialized = true
    initOpenUrl?.let { uri -> handleUri(uri) }
    initOpenUrl = null
  }

  @MainThread
  private suspend fun handleUri(uri: Uri) {
    val scheme = uri.scheme ?: return
    val isFile = CONTENT_PROVIDER_SCHEMES.contains(scheme)
    if (isFile) {
      // Incoming intent (e.g. "Open With"). 
      plugin.openFile(copyContentUriAndReturnFileInfo(uri))
    } else {
      plugin.handleOpenUri(uri)
    }
  }
}
