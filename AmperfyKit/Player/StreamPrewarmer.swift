//
//  StreamPrewarmer.swift
//  AmperfyKit
//
//  Fork (TASKS F-22): warms the transcoding cache of Navidrome for songs that will probably be
//  played next. A HEAD on exactly the stream URL `BackendAudioPlayer` would build (same format,
//  same maxBitRate = same cache key) starts ffmpeg on the server, which then fills the cache
//  entry completely. A later play gets 206 with Content-Length: first sound sooner and the
//  stream can seek from the start.
//  Only songs without a file in the app, no YouTube Music placeholders (`ytm-`), radios or
//  podcasts. Each song once per session, at most 2 conversions at a time (a slot stays taken
//  as long as ffmpeg needs for the song, ~30× real time), a new list cancels the old one.
//  Not in offline mode, not on cellular with Low Data Mode.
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

// MARK: - StreamPrewarmer

@MainActor
public final class StreamPrewarmer {
  public private(set) static var shared: StreamPrewarmer?

  /// Conversions on the server at the same time.
  private static let slotCount = 2
  /// ffmpeg on the Pi converts about 30× faster than real time.
  private static let conversionSpeed = 30.0
  private static let minimumSlotTime: TimeInterval = 2

  private let backendAudioPlayer: BackendAudioPlayer
  private let storage: PersistentStorage
  private let session: URLSession
  private let log = OSLog(subsystem: "de.knauerleo.drift", category: "Prewarm")
  /// Song IDs already warmed (or being warmed) in this session.
  private var warmedIds = Set<String>()
  /// When each server slot is free again, also across list changes.
  private var slotFreeAt = [Date](repeating: .distantPast, count: StreamPrewarmer.slotCount)
  private var listTask: Task<Void, Never>?
  private var requestTasks = [Task<Void, Never>]()

  private init(backendAudioPlayer: BackendAudioPlayer, storage: PersistentStorage) {
    self.backendAudioPlayer = backendAudioPlayer
    self.storage = storage
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    self.session = URLSession(configuration: configuration)
  }

  static func install(backendAudioPlayer: BackendAudioPlayer, storage: PersistentStorage) {
    shared = StreamPrewarmer(backendAudioPlayer: backendAudioPlayer, storage: storage)
  }

  /// Warms `playables` in order, cancels a list that is still running.
  public func prewarm(_ playables: [AbstractPlayable], source: String) {
    cancel()
    guard isAllowed else { return }
    let candidates = playables.filter(isCandidate)
    guard !candidates.isEmpty else { return }
    os_log(.default, log: log, "%{public}s: %d songs", source, candidates.count)
    listTask = Task { @MainActor in
      for playable in candidates {
        guard !Task.isCancelled, isAllowed, !warmedIds.contains(playable.id) else { continue }
        guard let slot = await waitForSlot() else { return }
        guard isCandidate(playable), let request = await headRequest(for: playable) else {
          continue
        }
        warmedIds.insert(playable.id)
        let duration = Double(max(playable.duration, 0))
        slotFreeAt[slot] = Date()
          .addingTimeInterval(max(Self.minimumSlotTime, duration / Self.conversionSpeed))
        let title = playable.displayString
        requestTasks.append(Task { @MainActor in
          await send(request, title: title)
        })
      }
    }
  }

  /// Stops the running list. Conversions the server already started keep running there.
  public func cancel() {
    listTask?.cancel()
    listTask = nil
    requestTasks.forEach { $0.cancel() }
    requestTasks.removeAll()
  }

  // MARK: Private

  private var isAllowed: Bool {
    guard !storage.settings.user.isOfflineMode, !backendAudioPlayer.isOfflineMode else {
      return false
    }
    let networkMonitor = backendAudioPlayer.forkNetworkMonitor
    guard networkMonitor.isConnectedToNetwork else { return false }
    if networkMonitor.isCellular,
       (networkMonitor as? NetworkMonitor)?.forkIsLowDataMode == true {
      return false
    }
    // without transcoding Navidrome sends the file as is, there is nothing to warm
    return backendAudioPlayer.streamingTranscodings
      .getActive(networkMonitor: networkMonitor) != .raw
  }

  private func isCandidate(_ playable: AbstractPlayable) -> Bool {
    guard playable.isSong, !playable.isYouTubeMusicPlaceholder, !playable.isCached,
          !warmedIds.contains(playable.id),
          playable.account?.info != nil
    else { return false }
    if let relFilePath = playable.relFilePath,
       CacheFileManager.shared.fileExits(relFilePath: relFilePath) {
      return false
    }
    return true
  }

  /// Index of the next free slot, nil when cancelled while waiting.
  private func waitForSlot() async -> Int? {
    while !Task.isCancelled {
      let next = slotFreeAt.enumerated().min { $0.element < $1.element }!
      let wait = next.element.timeIntervalSinceNow
      if wait <= 0 { return next.offset }
      try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
    }
    return nil
  }

  /// HEAD on the URL `BackendAudioPlayer.insertStreamPlayable` would play.
  private func headRequest(for playable: AbstractPlayable) async -> URLRequest? {
    guard let accountInfo = playable.account?.info else { return nil }
    let backendApi = backendAudioPlayer.forkBackendApi(accountInfo)
    guard (backendApi as? BackendProxy)?.forkSubsonicServerApi != nil else { return nil }
    let networkMonitor = backendAudioPlayer.forkNetworkMonitor
    guard let url = try? await backendApi.generateUrl(
      forStreamingPlayable: playable.info,
      maxBitrate: backendAudioPlayer.streamingMaxBitrates.getActive(networkMonitor: networkMonitor),
      formatPreference: backendAudioPlayer.streamingTranscodings
        .getActive(networkMonitor: networkMonitor)
    ) else { return nil }
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    for (field, value) in backendApi.httpHeaders {
      request.setValue(value, forHTTPHeaderField: field)
    }
    return request
  }

  private func send(_ request: URLRequest, title: String) async {
    let start = CFAbsoluteTimeGetCurrent()
    do {
      let (_, response) = try await session.data(for: request)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      os_log(
        .default, log: log, "HEAD %d after %.2f s: %{public}s",
        status, CFAbsoluteTimeGetCurrent() - start, title
      )
    } catch {
      os_log(.default, log: log, "HEAD failed: %{public}s", title)
    }
  }
}
