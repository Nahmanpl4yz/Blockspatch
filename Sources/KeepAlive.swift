import AVFoundation

/// Plays endless silence so iOS keeps the app (and its server) running in the background.
final class KeepAlive {
    static let shared = KeepAlive()
    private var player: AVAudioPlayer?

    func start() {
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.begin()
        }
        begin()
    }

    private func begin() {
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try s.setActive(true)
            let p = try AVAudioPlayer(data: KeepAlive.silentWav())
            p.numberOfLoops = -1
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            Log.write("keep-alive failed: \(error)")
        }
    }

    /// 1 second of 8 kHz mono 16-bit silence as an in-memory WAV file.
    static func silentWav() -> Data {
        let rate: UInt32 = 8000
        let n = Int(rate)
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(Data("RIFF".utf8)); u32(UInt32(36 + n * 2))
        d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(UInt32(n * 2))
        d.append(Data(count: n * 2))
        return d
    }
}
