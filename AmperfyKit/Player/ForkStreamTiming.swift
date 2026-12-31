//
//  ForkStreamTiming.swift
//  AmperfyKit
//
//  Fork (TASKS F-22, measurement): how long a song takes from the tap to the first sound, when
//  a stream becomes seekable and when the auto-cache file is there. One JSON line per event in
//  `Library/Caches/ForkStreamTiming.jsonl`, copied from the iPhone with
//  `xcrun devicectl device copy from --domain-type appDataContainer`. Only measures, changes
//  nothing in playback.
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

// MARK: - ForkStreamTiming

@MainActor
enum ForkStreamTiming {
  private struct Run {
    let generation: Int
    let playable: AbstractPlayable
    let kind: String
    let requested: CFAbsoluteTime
    var handedToPlayer: CFAbsoluteTime?
    var urlParameters: [String: String] = [:]
  }

  private static var run: Run?
  private static var generation = 0
  private static let log = OSLog(subsystem: "de.knauerleo.drift", category: "StreamTiming")
  private static let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
    .first!.appendingPathComponent("ForkStreamTiming.jsonl")

  /// `kind`: `stream`, `cache` or `preloaded` (gapless, already queued in the player).
  static func requested(_ playable: AbstractPlayable, kind: String) {
    generation += 1
    run = Run(
      generation: generation,
      playable: playable,
      kind: kind,
      requested: CFAbsoluteTimeGetCurrent()
    )
  }

  /// The stream URL is built and handed to AudioStreaming. Keeps its query parameters without
  /// the credentials (u, t, s, p), so the transcoding cache key on the server is visible.
  static func handedToPlayer(url: String) {
    run?.handedToPlayer = CFAbsoluteTimeGetCurrent()
    let items = URLComponents(string: url)?.queryItems ?? []
    for item in items where !["u", "t", "s", "p"].contains(item.name) {
      run?.urlParameters[item.name] = item.value ?? ""
    }
    run?.urlParameters["action"] = URLComponents(string: url)?.path.components(separatedBy: "/").last
  }

  /// AudioStreaming starts the entry, still without data. Then watches for the first sound
  /// (elapsed time moves), a stream length and the auto-cache file.
  static func started(
    duration: @escaping @MainActor () -> Double,
    progress: @escaping @MainActor () -> Double
  ) {
    guard let run else { return }
    write(event: "entry", run: run, values: [
      "toPlayer": run.handedToPlayer.map { round($0 - run.requested) } ?? -1,
      "after": round(CFAbsoluteTimeGetCurrent() - run.requested),
      "url": run.urlParameters,
    ])
    Task { @MainActor in
      var soundAt: Double?
      var seekableAt: Double?
      var cachedAt: Double?
      while !Task.isCancelled {
        let elapsed = CFAbsoluteTimeGetCurrent() - run.requested
        let isCurrent = generation == run.generation
        if soundAt == nil, isCurrent, progress() > 0 {
          soundAt = elapsed
          write(event: "sound", run: run, values: ["after": round(elapsed)])
        }
        if seekableAt == nil, isCurrent, duration() > 0 {
          seekableAt = elapsed
          write(event: "seekable", run: run, values: ["after": round(elapsed)])
        }
        if cachedAt == nil, run.kind == "stream", let rel = run.playable.relFilePath,
           CacheFileManager.shared.fileExits(relFilePath: rel) {
          cachedAt = elapsed
          write(event: "cached", run: run, values: ["after": round(elapsed)])
        }
        let isDone = (soundAt != nil || !isCurrent) && (cachedAt != nil || run.kind != "stream")
        if isDone || elapsed > 300 { return }
        try? await Task.sleep(nanoseconds: soundAt == nil ? 20_000_000 : 500_000_000)
      }
    }
  }

  /// Download URL of the auto-cache, also without credentials. Same parameters as the stream =
  /// same transcoding cache entry on the server.
  static func download(url: String, id: String) {
    var entry: [String: Any] = [
      "event": "download",
      "time": ISO8601DateFormatter().string(from: Date()),
      "id": id,
    ]
    let components = URLComponents(string: url)
    for item in components?.queryItems ?? [] where !["u", "t", "s", "p"].contains(item.name) {
      entry[item.name] = item.value ?? ""
    }
    entry["action"] = components?.path.components(separatedBy: "/").last
    append(entry)
  }

  static func state(_ state: String) {
    guard let run else { return }
    write(event: "state", run: run, values: [
      "state": state, "after": round(CFAbsoluteTimeGetCurrent() - run.requested),
    ])
  }

  static func seek(to second: Double, allowed: Bool, duration: Double) {
    guard let run else { return }
    write(event: "seek", run: run, values: [
      "to": round(second), "allowed": allowed, "streamDuration": round(duration),
    ])
  }

  private static func round(_ value: Double) -> Double {
    (value * 1000).rounded() / 1000
  }

  private static func write(event: String, run: Run, values: [String: Any]) {
    var entry: [String: Any] = [
      "event": event,
      "time": ISO8601DateFormatter().string(from: Date()),
      "kind": run.kind,
      "id": run.playable.id,
      "title": run.playable.displayString,
      "youtube": run.playable.isYouTubeMusicPlaceholder,
    ]
    entry.merge(values) { $1 }
    append(entry)
  }

  private static func append(_ entry: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: entry),
          let line = String(data: data, encoding: .utf8)
    else { return }
    os_log(.default, log: log, "%{public}s", line)
    let lineData = Data((line + "\n").utf8)
    if let handle = try? FileHandle(forWritingTo: fileURL) {
      handle.seekToEndOfFile()
      handle.write(lineData)
      try? handle.close()
    } else {
      try? lineData.write(to: fileURL)
    }
  }
}
