import UIKit
import AVFoundation
import AVKit

/// Drives VideoEngine the way Ice does and prints what happened. Server: EngineTest/server.py.
final class Remote: VideoEngineRemote {
    var playing = true, time = 0.0
    var pipPlaying: Bool { playing }
    var pipTime: Double { time }
    var pipLength: Double { 60 }
    func pipSetPlaying(_ on: Bool) { playing = on }
    func pipSkip(_ seconds: Double) {}
}

final class App: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let video = UIView()
    let remote = Remote()
    var e: VideoEngine?
    var states: [String] = []
    var time = -1.0
    var pipReady = false, pipOn = false
    var fails = 0

    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let w = UIWindow(frame: UIScreen.main.bounds)
        let vc = UIViewController()
        vc.view.backgroundColor = .darkGray
        video.frame = CGRect(x: 0, y: 100, width: w.bounds.width, height: w.bounds.width * 9 / 16)
        vc.view.addSubview(video)
        w.rootViewController = vc
        w.makeKeyAndVisible()
        window = w
        Task { @MainActor in if CommandLine.arguments.contains("home") { await self.home() } else { await self.run() } }
        return true
    }

    let t0 = Date()
    func say(_ s: String) { print("TEST \(Int(Date().timeIntervalSince(t0)))s " + s); fflush(stdout) }
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { fails += 1 }
        say((ok ? "ok    " : "FAIL  ") + name + "  " + detail)
    }
    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// Up to `max` seconds for something to come true (the test Mac can be very slow).
    @MainActor func until(_ max: Double, _ ok: () -> Bool) async { let t = Date(); while !ok(), Date().timeIntervalSince(t) < max { await wait(0.2) } }

    @MainActor func open(_ path: String, start: Int = 0) {
        e?.close()
        states = []; time = -1
        let o = [":network-caching=1200", ":sub-language=none", ":audio-language=en,eng,English"]
        let n = VideoEngine(url: URL(string: "http://127.0.0.1:8099/" + path)!, options: o, startAt: Double(start), view: video, autoPiP: true)
        n.onState = { [weak self] s in self?.states.append("\(s)") }
        n.onTime = { [weak self] t in self?.time = t; self?.remote.time = t }
        n.onPiPReady = { [weak self] in self?.pipReady = true }
        n.onPiPChange = { [weak self] on in self?.pipOn = on }
        n.remote = remote
        e = n
        n.play()
    }

    /// Leaving the app: does the small window open by itself? The script goes to another app at each GOHOME and
    /// back at each GOBACK.
    @MainActor func home() async {
        say("PiP support \(AVPictureInPictureController.isPictureInPictureSupported())")
        func leave(_ name: String, opens: Bool = true) async {
            say("\(name): \(e!.pipStatus), time \(time)")
            say("GOHOME"); await until(90) { UIApplication.shared.applicationState == .background }
            guard UIApplication.shared.applicationState == .background else { check("LEFT THE APP: \(name)", false); return }
            await until(8) { self.pipOn }
            check("\(opens ? "opens" : "stays closed"): \(name)", pipOn == opens, e!.pipStatus)
            say("GOBACK"); await until(90) { UIApplication.shared.applicationState == .active }
            await wait(3); if pipOn { e!.stopPiP(); await until(10) { !self.pipOn } }; await wait(2)
        }
        // Nothing here calls refreshPiP: the player layer has to keep iOS informed by itself.
        open("b.mkv"); await until(40) { self.time > 4 && self.pipReady }
        await leave("a video that just plays")
        video.frame = window!.bounds; await wait(2)
        await leave("full screen, second time")
        remote.playing = false; e!.pause(); await wait(2)
        await leave("paused", opens: false)
        remote.playing = true; e!.play(); await wait(3)
        await leave("playing again after a pause")
        remote.playing = false; pipReady = false
        open("b.mkv", start: 60); await until(40) { self.pipReady }
        remote.playing = true; await until(40) { self.time > 62 }
        await leave("next video, 'playing' came late")
        say("DONE fails \(fails)"); exit(0)
    }

    @MainActor func run() async {
        say("engine with PiP: \(VideoEngine.hasPiP), device PiP support: \(AVPictureInPictureController.isPictureInPictureSupported())")
        open("a.mkv")
        await until(60) { self.time > 2 }
        check("starts", states.contains("playing") && time > 2 && time < 7, "time \(time) states \(states)")
        check("video size", e!.videoSize.width == 1280, "\(e!.videoSize)")
        check("length", abs(e!.length - 60) < 1.5, "\(e!.length)")
        say("audio \(e!.audioTracks) now \(e!.audioTrack)")
        say("subs  \(e!.subtitleTracks) now \(e!.subtitleTrack)")
        let eng = e!.audioTracks.first { $0.1.lowercased().contains("english") }
        check("English sound picked by itself", eng != nil && e!.audioTrack == eng!.0)
        check("subtitles off", e!.subtitleTrack == -1)
        if let other = e!.audioTracks.first(where: { $0.0 >= 0 && $0.0 != eng?.0 }) {
            e!.audioTrack = other.0; await wait(1)
            check("switch sound", e!.audioTrack == other.0, "\(e!.audioTrack)")
        }
        if let s = e!.subtitleTracks.first(where: { $0.0 >= 0 }) {
            e!.subtitleTrack = s.0; await wait(1)
            check("subtitle on", e!.subtitleTrack == s.0, "\(e!.subtitleTrack)")
            e!.subtitleTrack = -1; await wait(1)
            check("subtitle off again", e!.subtitleTrack == -1, "\(e!.subtitleTrack)")
        }
        e!.addSubtitle(URL(string: "http://127.0.0.1:8099/x.srt")!, select: true); await until(15) { self.e!.subtitleTracks.count >= 3 && self.e!.subtitleTrack >= 0 }
        check("added subtitle file is on", e!.subtitleTracks.count >= 3 && e!.subtitleTrack >= 0, "\(e!.subtitleTracks) now \(e!.subtitleTrack)")
        e!.setAudioDelay(ms: -200); e!.setSubtitleDelay(ms: 300)

        e!.pause(); await wait(1); var t = time; await wait(2)
        check("pause holds", abs(time - t) < 0.3, "\(t) → \(time)")
        e!.play(); await until(10) { self.time > t + 0.8 }
        check("play carries on", time > t + 0.8 && time < t + 4, "\(t) → \(time)")
        e!.seek(to: 40); await wait(3)
        check("jump forward", time > 39 && time < 44, "\(time)")
        e!.seek(to: 10); await wait(3)
        check("jump back", time > 9 && time < 14, "\(time)")
        if VideoEngine.hasPiP { say("pip ready: \(pipReady)") }
        if pipReady {
            say("before: \(e!.pipStatus), app active \(UIApplication.shared.applicationState == .active)")
            await until(15) { self.e!.pipStatus.contains("possible true") }; say("then: \(e!.pipStatus)")
            e!.startPiP(); await until(15) { self.pipOn }; say("after: \(e!.pipStatus)"); check("small window opens", pipOn)
            e!.pause(); await wait(2); e!.play(); await wait(2)
            e!.stopPiP(); await until(20) { !self.pipOn }; check("small window closes", !pipOn)
            await wait(2); say("again: \(e!.pipStatus)"); e!.startPiP(); await until(15) { self.pipOn }; say("after: \(e!.pipStatus)"); check("opens again", pipOn)
            pipReady = false
            open("a.mkv", start: 10); await until(20) { self.time > 11 }; check("next video while it's open", time > 11, "\(time) ready again \(pipReady)")
            await until(10) { self.pipReady }
        }

        e!.seek(to: 55); await until(30) { self.states.contains("ended") }; await wait(1)
        check("end reported once", states.filter { $0 == "ended" }.count == 1, "\(states) time \(time)")

        open("a.mkv", start: 30); await until(40) { self.time > 30.5 }
        check("resume spot", time > 30 && time < 36, "\(time)")
        check("subtitles off after resume", e!.subtitleTrack == -1)
        e!.seek(to: 20); await wait(3)
        check("back before the resume spot", time > 19 && time < 24, "\(time)")

        _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8099/hold")!)
        open("stall.mkv"); await until(40) { self.time > 2 }; await wait(14); t = time; await wait(5)
        check("a stall shows as a stall", abs(time - t) < 0.5, "\(t) → \(time)")
        _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8099/go")!)
        await until(25) { self.time > t + 1.5 }
        check("carries on after the stall", time > t + 1.5, "\(t) → \(time) \(states)")
        check("from the same spot", time < t + 6, "\(time)")

        open("nothing.mkv"); await until(15) { !self.states.isEmpty }
        check("bad address reports failure", states.contains("failed") || states.contains("ended"), "\(states)")

        for i in 0..<12 { open("a.mkv", start: i * 3); await wait(0.6); say("switch \(i)") }
        await until(40) { self.time > 33.5 }
        check("12 quick switches", states.contains("playing") && time > 32, "\(time)")
        e!.close(); e = nil; await wait(1)
        check("closed", true)
        say("DONE fails \(fails)")
        exit(0)
    }
}
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(App.self))
