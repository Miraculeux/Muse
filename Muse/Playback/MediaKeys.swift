import Foundation
import MediaPlayer

enum MediaKeyAction {
    case play, pause, toggle, previous, next

    @MainActor func perform(on model: MuseModel) -> MPRemoteCommandHandlerStatus {
        guard model.current != nil || !model.upcoming.isEmpty else { return .noSuchContent }
        switch self {
        case .play: if !model.playing { model.toggle() }
        case .pause: if model.playing { model.toggle() }
        case .toggle: model.toggle()
        case .previous:
            guard model.current != nil else { return .noSuchContent }
            model.previous()
        case .next: model.next()
        }
        return .success
    }
}

@MainActor
final class MediaKeys {
    private let info = MPNowPlayingInfoCenter.default()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lastSong: Song?
    private var wasPlaying = false
    private var lastPosition = 0.0, lastUpdate = 0.0

    init(model: MuseModel) {
        let center = MPRemoteCommandCenter.shared()
        let actions: [(MPRemoteCommand, MediaKeyAction)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle), (center.previousTrackCommand, .previous),
            (center.nextTrackCommand, .next)
        ]
        for (command, action) in actions {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: Self.handler(for: action, model: model))))
        }
        update(model)
    }

    private nonisolated static func handler(for action: MediaKeyAction, model: MuseModel)
        -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { [weak model] _ in
            let run: @MainActor () -> MPRemoteCommandHandlerStatus = {
                guard let model else { return .commandFailed }
                return action.perform(on: model)
            }
            if Thread.isMainThread { return MainActor.assumeIsolated { run() } }
            return DispatchQueue.main.sync { run() }
        }
    }

    func update(_ model: MuseModel) {
        guard let song = model.current else {
            if lastSong != nil { clear() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let expected = lastPosition + (wasPlaying ? now - lastUpdate : 0)
        guard song != lastSong || model.playing != wasPlaying || abs(expected - model.position) > 1 else { return }
        var metadata: [String: Any] = [
            MPMediaItemPropertyTitle: song.museTitle,
            MPMediaItemPropertyArtist: song.museArtist,
            MPMediaItemPropertyAlbumTitle: song.museAlbum,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: model.position,
            MPNowPlayingInfoPropertyPlaybackRate: model.playing ? 1.0 : 0.0
        ]
        if song.duration > 0 { metadata[MPMediaItemPropertyPlaybackDuration] = song.duration }
        info.nowPlayingInfo = metadata
        info.playbackState = model.playing ? .playing : .paused
        lastSong = song; wasPlaying = model.playing
        lastPosition = model.position; lastUpdate = now
    }

    private func clear() {
        info.playbackState = .stopped
        info.nowPlayingInfo = nil
        lastSong = nil
    }

    func stop() {
        for (command, target) in targets { command.removeTarget(target) }
        targets.removeAll()
        if lastSong != nil { clear() }
    }
}
