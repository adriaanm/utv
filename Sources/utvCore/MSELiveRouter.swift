import Foundation

// Phase 3b (macOS) and Phase 3c (tvOS) of docs/mse-shim.md.
//
// Singleton router for live MSE bytes. WebPlayerView's utvMSE message handler
// dispatches parsed events here when MSEBridgeMode is .live or .both.
// MSELiveRouter owns one MSELivePlayer per active MediaSource (msId), evicting
// older ones when a newer msId begins appending — Phase 2 confirmed YouTube
// constructs a dry-run msId before the live one.

@MainActor
public final class MSELiveRouter {
    public static let shared = MSELiveRouter()

    private var players: [Int: MSELivePlayer] = [:]
    private var sbIndex: [Int: Int] = [:]   // sbId -> msId
    private var liveMsId: Int?

    private init() {}

    public func handleAddSourceBuffer(msId: Int, sbId: Int, type: String) {
        let player = ensurePlayer(msId: msId)
        sbIndex[sbId] = msId
        player.addStream(sbId: sbId, mime: type)
    }

    public func handleAppendBuffer(msId: Int, sbId: Int, data: Data) {
        // Promote this msId to "live" once it actually starts feeding bytes.
        // YouTube constructs a dry-run MS first; only the one that gets
        // appendBuffers is the real one. Tear down any older live players.
        if liveMsId != msId {
            for (otherId, otherPlayer) in players where otherId != msId {
                otherPlayer.tearDown()
                players[otherId] = nil
            }
            sbIndex = sbIndex.filter { $0.value == msId }
            liveMsId = msId
        }
        let player = ensurePlayer(msId: msId)
        player.append(sbId: sbId, data: data)
    }

    public func handleEndOfStream(msId: Int) {
        players[msId]?.finish()
    }

    public func handleNavigationAway() {
        for (_, player) in players { player.tearDown() }
        players.removeAll()
        sbIndex.removeAll()
        liveMsId = nil
    }

    private func ensurePlayer(msId: Int) -> MSELivePlayer {
        if let p = players[msId] { return p }
        let p = MSELivePlayer(msId: msId)
        players[msId] = p
        return p
    }
}
