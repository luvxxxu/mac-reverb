import AppKit
import SwiftUI

@main
struct UllimApp: App {
    @StateObject private var model = AppModel()

    init() {
        // 진단용: `Ullim --probe <결과 파일>` — 오디오 경로를 2초간 열어 보고 결과를 적은 뒤 종료
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--probe") {
            Probe.run(outputPath: i + 1 < args.count ? args[i + 1] : nil)
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            ContentView().environmentObject(model)
        } label: {
            Image(systemName: model.enabled ? "waveform.circle.fill" : "waveform.circle")
                .accessibilityLabel(model.enabled ? "울림 켜짐" : "울림 꺼짐")
        }
        .menuBarExtraStyle(.window)
    }
}

enum Probe {
    static func run(outputPath: String?) {
        var lines: [String] = []
        let engine = SystemReverb()
        do {
            try engine.start()
            lines.append("start: ok")
            lines.append("device: \(engine.outputDeviceName)")
            lines.append("sampleRate: \(engine.sampleRate)")
            lines.append("extraInputStreams: \(engine.extraInputStreams)")
            var maxIn: Float = 0
            var maxOut: Float = 0
            for _ in 0..<20 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                let p = engine.takePeaks()
                maxIn = max(maxIn, p.input)
                maxOut = max(maxOut, p.output)
            }
            lines.append("framesProcessed: \(engine.framesProcessed)")
            lines.append("inputPeak: \(maxIn)")
            lines.append("outputPeak: \(maxOut)")
            engine.stop()
            lines.append("stop: ok")
        } catch {
            lines.append("start: FAILED — \(error.localizedDescription)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        if let outputPath {
            try? text.write(toFile: outputPath, atomically: true, encoding: .utf8)
        }
        print(text, terminator: "")
    }
}
