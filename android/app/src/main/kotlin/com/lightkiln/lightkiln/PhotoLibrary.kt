package com.lightkiln.lightkiln

import android.annotation.TargetApi
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.graphics.Point
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.provider.MediaStore.Files.FileColumns
import android.provider.MediaStore.MediaColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.FileNotFoundException

/**
 * The photos in the index of the system with their real paths, and the thumbnails that the system keeps of them. Needs
 * access to all files. Calls run in the background, several at a time.
 */
class PhotoLibrary(context: Context, messenger: BinaryMessenger) {

    private companion object {
        val FILES = MediaStore.Files.getContentUri("external")
        val COLUMNS = arrayOf(
            MediaColumns._ID, MediaColumns.DATA, MediaColumns.DATE_TAKEN, MediaColumns.DATE_MODIFIED,
            MediaColumns.WIDTH, MediaColumns.HEIGHT, MediaColumns.ORIENTATION,
        )
    }

    private class Photo(val id: Long, val path: String, val time: Long, val width: Int, val height: Int)

    private val resolver: ContentResolver = context.contentResolver

    init {
        val background = messenger.makeBackgroundTaskQueue(BinaryMessenger.TaskQueueOptions().setIsSerial(false))
        val channel = MethodChannel(messenger, "lightkiln/photos", StandardMethodCodec.INSTANCE, background)
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "list" -> result.success(list(call.argument<List<String>>("raw")!!))
                    "thumbnail" -> {
                        val id = call.argument<Number>("id")!!.toLong()
                        result.success(thumbnail(id, call.argument<Int>("size")!!))
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("photos", e.toString(), null)
            }
        }
    }

    /**
     * All images, newest first, as columns: a list of objects takes long to send. The system does not take every RAW
     * file for an image, so files with the extensions [raw] are listed too, each of four characters with the dot.
     */
    private fun list(raw: List<String>): Map<String, Any> {
        val photos = ArrayList<Photo>()
        // The index can have far more other files than photos, so only the ends of the paths are compared. An image
        // without the media type of one is in a hidden folder.
        val where = "${FileColumns.MEDIA_TYPE} = ${FileColumns.MEDIA_TYPE_IMAGE} OR " +
            "lower(substr(${MediaColumns.DATA}, -4)) IN (${raw.joinToString { "?" }}) AND " +
            "(${MediaColumns.MIME_TYPE} IS NULL OR ${MediaColumns.MIME_TYPE} NOT LIKE 'image/%')"
        val cursor = resolver.query(FILES, COLUMNS, where, raw.toTypedArray(), null)
            ?: throw IllegalStateException("no answer")
        cursor.use {
            while (it.moveToNext()) {
                val path = it.getString(1) ?: continue
                if ("/." in path) continue
                val taken = it.getLong(2)
                val turned = it.getInt(6) % 180 != 0
                photos += Photo(
                    id = it.getLong(0),
                    path = path,
                    time = if (taken > 0) taken else it.getLong(3) * 1000,
                    width = it.getInt(if (turned) 5 else 4),
                    height = it.getInt(if (turned) 4 else 5),
                )
            }
        }
        photos.sortWith(compareByDescending(Photo::time).thenByDescending(Photo::path))
        return mapOf(
            "paths" to photos.joinToString("\u0000") { it.path },
            "ids" to LongArray(photos.size) { photos[it].id },
            "times" to LongArray(photos.size) { photos[it].time },
            "widths" to IntArray(photos.size) { photos[it].width },
            "heights" to IntArray(photos.size) { photos[it].height },
        )
    }

    /** An upright JPEG of about [size] pixels, made now if there is none yet. Null before Android 10. */
    private fun thumbnail(id: Long, size: Int): ByteArray? =
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) null else stored(id, size)

    @TargetApi(Build.VERSION_CODES.Q)
    private fun stored(id: Long, size: Int): ByteArray {
        val photo = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
        val options = Bundle().apply { putParcelable(ContentResolver.EXTRA_SIZE, Point(size, size)) }
        val file = resolver.openTypedAssetFile(photo, "image/*", options, null) ?: throw FileNotFoundException()
        return file.createInputStream().use { it.readBytes() }
    }
}
