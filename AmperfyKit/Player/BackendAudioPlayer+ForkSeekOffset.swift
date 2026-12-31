//
//  BackendAudioPlayer+ForkSeekOffset.swift
//  AmperfyKit
//
//  Fork (TASKS F-22): seeking in a stream that can't seek itself. Navidrome sends a transcoded
//  stream without Content-Length and Range while ffmpeg is still running, AudioStreaming can
//  only seek per Range. Fallback:
//  - the auto-cache file is already there: switch to the file and continue at the position,
//  - otherwise restart the stream with `&timeOffset=<s>` (ffmpeg -ss on the server). The player
//    then counts from 0 again, `offset` shifts elapsed time and duration of `BackendAudioPlayer`,
//    so UI, Now Playing, lyrics, play queue sync and the preload check stay consistent.
//  Not for YouTube Music placeholders (`ytm-`) until their file is there, not for radios and
//  podcasts. A restart neither counts a play nor scrobbles, only `AudioPlayer` does that.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <http://www.gnu.org/licenses/>.
//

import Foundation
import os.log

// MARK: - ForkSeekOffsetState

@MainActor
final class ForkSeekOffsetState {
  /// Seconds of the song before the start of the running stream (`timeOffset`), 0 otherwise.
  fileprivate(set) var offset: Double = 0
  /// The playable of the running entry, set with every request.
  fileprivate(set) var playable: AbstractPlayable?
  /// The player was paused when the seek restarted the stream.
  fileprivate var pauseWhenStarted = false
  /// Increases with every restart, an older pending restart is dropped.
  fileprivate var generation = 0

  func reset(for playable: AbstractPlayable?) {
    offset = 0
    pauseWhenStarted = false
    generation += 1
    self.playable = playable
  }

  /// Duration of the song as the player sees it: a stream with length starts at `offset`.
  func duration(stream: Double) -> Double {
    stream.isFinite && stream > 0 ? offset + stream : stream
  }
}

// MARK: - BackendAudioPlayer

extension BackendAudioPlayer {
  private static let forkLog = OSLog(subsystem: "de.knauerleo.drift", category: "SeekOffset")

  /// A song stream without length can still be sought: per file or per `timeOffset`.
  var forkCanSeekWithOffset: Bool {
    guard let playable = forkSeekOffset.playable, playable.isSong, playType == .stream else {
      return false
    }
    if forkCachedFileURL(of: playable) != nil { return true }
    return forkCanRestartStream(of: playable)
  }

  /// Handles the seek when the running stream can't seek itself. Returns false when the normal
  /// path of `seek(toSecond:)` applies.
  func forkSeekWithOffset(toSecond: Double) -> Bool {
    guard let playable = forkSeekOffset.playable, playable.isSong, playType == .stream,
          forkHasStarted
    else { return false }
    let target = max(0, toSecond)
    let offset = forkSeekOffset.offset
    if forkStreamDuration.isFinite, forkStreamDuration > 0 {
      // the stream knows its length now (complete cache entry on the server)
      guard offset > 0 else { return false }
      if target >= offset {
        forkSeekTimeWhenStarted = nil
        forkPlayerSeek(to: target - offset)
        return true
      }
    }
    if let fileURL = forkCachedFileURL(of: playable) {
      forkSwitchToFile(playable: playable, fileURL: fileURL, at: target)
      return true
    }
    guard forkCanRestartStream(of: playable) else { return false }
    forkRestartStream(playable: playable, at: target)
    return true
  }

  /// `didStartPlaying` with a pending seek (e.g. resume of the last position): a stream
  /// without length takes the fallback instead of `player.seek`, which would do nothing.
  func forkDidStartPlaying() {
    if forkSeekOffset.pauseWhenStarted {
      forkSeekOffset.pauseWhenStarted = false
      pause()
    }
    guard let second = forkSeekTimeWhenStarted,
          forkStreamDuration <= 0 || !forkStreamDuration.isFinite
    else { return }
    if forkSeekWithOffset(toSecond: second) {
      forkSeekTimeWhenStarted = nil
    }
  }

  // MARK: Private

  private func forkCachedFileURL(of playable: AbstractPlayable) -> URL? {
    guard let relFilePath = playable.relFilePath,
          CacheFileManager.shared.fileExits(relFilePath: relFilePath),
          playable.isPlayableOniOS
    else { return nil }
    return forkFileURL(for: playable)
  }

  private func forkCanRestartStream(of playable: AbstractPlayable) -> Bool {
    guard !isOfflineMode,
          !playable.isYouTubeMusicPlaceholder,
          PlayerDurationResolver.knownDuration(of: playable) > 0,
          let accountInfo = playable.account?.info,
          (forkBackendApi(accountInfo) as? BackendProxy)?.forkSubsonicServerApi != nil
    else { return false }
    return true
  }

  private func forkSwitchToFile(playable: AbstractPlayable, fileURL: URL, at second: Double) {
    os_log(.default, log: Self.forkLog, "Seek per file: %{public}s at %.0f s", playable.displayString, second)
    ForkStreamTiming.requested(playable, kind: "seek-file") // Fork: F-22 measurement
    let wasPlaying = isPlaying
    forkSeekOffset.reset(for: playable)
    forkSeekOffset.pauseWhenStarted = !wasPlaying
    forkReplace(playable: playable, url: fileURL, playType: .cache, seekWhenStarted: second)
  }

  private func forkRestartStream(playable: AbstractPlayable, at second: Double) {
    guard let accountInfo = playable.account?.info else { return }
    let wholeSecond = Int(second.rounded(.down))
    os_log(.default, log: Self.forkLog, "Seek per timeOffset: %{public}s at %d s", playable.displayString, wholeSecond)
    ForkStreamTiming.requested(playable, kind: "seek-stream") // Fork: F-22 measurement
    let wasPlaying = isPlaying
    forkSeekOffset.generation += 1
    let generation = forkSeekOffset.generation
    let backendApi = forkBackendApi(accountInfo)
    let maxBitrate = streamingMaxBitrates.getActive(networkMonitor: forkNetworkMonitor)
    let format = streamingTranscodings.getActive(networkMonitor: forkNetworkMonitor)
    Task { @MainActor in
      do {
        let url = try await backendApi.generateUrl(
          forStreamingPlayable: playable.info,
          maxBitrate: maxBitrate,
          formatPreference: format
        )
        // a newer seek or another song came in the meantime
        guard forkSeekOffset.generation == generation, forkSeekOffset.playable == playable,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        var items = (components.queryItems ?? []).filter { $0.name != "timeOffset" }
        if wholeSecond > 0 {
          items.append(URLQueryItem(name: "timeOffset", value: String(wholeSecond)))
        }
        components.queryItems = items
        guard let offsetURL = components.url else { return }
        forkSeekOffset.offset = Double(wholeSecond)
        forkSeekOffset.pauseWhenStarted = !wasPlaying
        forkReplace(
          playable: playable,
          url: offsetURL,
          playType: .stream,
          httpHeaders: backendApi.httpHeaders,
          seekWhenStarted: nil
        )
      } catch {
        os_log(.error, log: Self.forkLog, "Seek per timeOffset failed: %{public}s", error.localizedDescription)
      }
    }
  }
}
