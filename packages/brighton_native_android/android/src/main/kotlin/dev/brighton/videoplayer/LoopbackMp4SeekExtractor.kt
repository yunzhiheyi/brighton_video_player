package dev.brighton.videoplayer

import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ForwardingExtractor
import androidx.media3.extractor.PositionHolder

@OptIn(UnstableApi::class)
internal class LoopbackMp4SeekExtractor(extractor: Extractor) : ForwardingExtractor(extractor) {
  private var pendingInputPosition: Long? = null

  override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
    val requested = pendingInputPosition
    if (requested != null && input.position != requested) {
      // Media3 can retry a failed DataSource.open at the prior input position.
      // The MP4 extractor already advanced its parser state past that input.
      // Reissue its seek before any bytes from the stale position are parsed.
      Log.d("BrightonRangeSeek", "Restoring extractor seek from ${input.position} to $requested")
      seekPosition.position = requested
      return Extractor.RESULT_SEEK
    }
    pendingInputPosition = null
    val result = super.read(input, seekPosition)
    if (result == Extractor.RESULT_SEEK) pendingInputPosition = seekPosition.position
    return result
  }

  override fun seek(position: Long, timeUs: Long) {
    pendingInputPosition = null
    super.seek(position, timeUs)
  }
}
