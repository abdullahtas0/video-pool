package com.videopool

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

/// Extracts a JPEG thumbnail from the first sync frame of a local video.
class ThumbnailExtractor {
    companion object {
        private val mainHandler = Handler(Looper.getMainLooper())

        fun register(channel: MethodChannel) {
            channel.setMethodCallHandler { call, result ->
                if (call.method != "extractThumbnail") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val videoPath = call.argument<String>("videoPath")
                val outputPath = call.argument<String>("outputPath")

                if (videoPath == null || outputPath == null) {
                    result.error("INVALID_ARGS", "Missing videoPath or outputPath", null)
                    return@setMethodCallHandler
                }

                Thread {
                    val path = try {
                        extract(videoPath, outputPath)
                    } catch (e: Exception) {
                        null
                    }
                    mainHandler.post { result.success(path) }
                }.start()
            }
        }

        fun unregister(channel: MethodChannel) {
            channel.setMethodCallHandler(null)
        }

        private fun extract(videoPath: String, outputPath: String): String? {
            val retriever = MediaMetadataRetriever()
            val bitmap = try {
                retriever.setDataSource(videoPath)
                retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            } finally {
                retriever.release()
            } ?: return null
            try {
                FileOutputStream(File(outputPath)).use { out ->
                    bitmap.compress(Bitmap.CompressFormat.JPEG, 70, out)
                }
            } finally {
                bitmap.recycle()
            }
            return outputPath
        }
    }
}
