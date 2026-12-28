// swiftc apps/ios/MoteIOS/Audio/OpusAudioPlayer.swift tests/AudioPlaybackTests.swift -o /tmp/mote-audio-playback && /tmp/mote-audio-playback
@main
struct AudioPlaybackTests {
    static func main() {
        var player = AudioPlaybackState()
        precondition(!player.shouldPlay && player.reserve() == nil)
        player.requestPlayback()
        let old = player.reserve()!
        for _ in 1..<9 { precondition(player.reserve() != nil) }
        precondition(player.reserve() == nil && player.freeSlots == 0)
        player.beginInterruption()
        precondition(player.freeSlots == 9 && !player.shouldPlay && player.reserve() == nil)
        player.endInterruption(shouldResume: true)
        let current = player.reserve()!
        player.complete(old)
        precondition(player.queued == 1)
        player.complete(current)
        precondition(player.queued == 0)

        player.beginInterruption()
        player.stop()
        player.endInterruption(shouldResume: true)
        precondition(!player.shouldPlay)
        player.requestPlayback()
        player.beginInterruption()
        player.endInterruption(shouldResume: false)
        precondition(!player.shouldPlay)
        player.requestPlayback()
        let beforeRouteChange = player.reserve()!
        player.flush()
        precondition(player.shouldPlay && player.reserve() != nil)
        player.complete(beforeRouteChange)
        precondition(player.queued == 1)
        print("Audio interruption, stale callbacks and buffer limit tests passed")
    }
}
