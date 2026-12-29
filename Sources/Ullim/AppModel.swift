import AppKit
import Combine
import Foundation

struct Preset: Identifiable {
    let id: String
    let name: String
    let symbol: String
    let params: ReverbParams

    static let all: [Preset] = [
        Preset(
            id: "room", name: "방", symbol: "sofa",
            params: ReverbParams(mix: 0.22, decay: 0.8, size: 0.55, damping: 9000, predelay: 5)),
        Preset(
            id: "hall", name: "콘서트홀", symbol: "music.note.house",
            params: ReverbParams(mix: 0.33, decay: 2.4, size: 1.0, damping: 7000, predelay: 20)),
        Preset(
            id: "cathedral", name: "대성당", symbol: "building.columns",
            params: ReverbParams(mix: 0.42, decay: 6.0, size: 1.6, damping: 5000, predelay: 40)),
        Preset(
            id: "arena", name: "아레나", symbol: "sportscourt",
            params: ReverbParams(mix: 0.40, decay: 4.0, size: 1.9, damping: 4000, predelay: 60)),
        Preset(
            id: "cave", name: "동굴", symbol: "mountain.2",
            params: ReverbParams(mix: 0.50, decay: 9.0, size: 1.4, damping: 3000, predelay: 30)),
    ]
}

/// 레벨 미터는 자주 갱신되므로 별도 객체로 분리해 미터 뷰만 다시 그리게 한다.
final class LevelMeter: ObservableObject {
    @Published var input: Float = 0
    @Published var output: Float = 0
    /// 켜진 뒤로 입력 신호가 한 번도 없었던 시간(초)
    @Published var silentSeconds: Double = 0
}

final class AppModel: ObservableObject {
    @Published var enabled = false
    @Published var params = ReverbParams() {
        didSet {
            guard params != oldValue else { return }
            engine.setParams(params)
            if !applyingPreset { presetID = nil }
            saveSoon()
        }
    }
    @Published var presetID: String? = "hall"
    @Published var status = ""
    @Published var errorMessage: String?

    let meter = LevelMeter()

    private let engine = SystemReverb()
    private var applyingPreset = false
    private var timer: Timer?
    private var lastFrames: UInt64 = 0
    private var stalledTicks = 0
    private var restartPending = false
    private var saveWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    private let defaults = UserDefaults.standard

    init() {
        if let data = defaults.data(forKey: "params"),
            let saved = try? JSONDecoder().decode(ReverbParams.self, from: data)
        {
            applyingPreset = true
            params = saved
            applyingPreset = false
            presetID = defaults.string(forKey: "preset")
        } else {
            apply(Preset.all[1])
        }
        engine.setParams(params)

        SystemReverb.installDefaultDeviceListener()
        observers.append(
            NotificationCenter.default.addObserver(
                forName: SystemReverb.routeChanged, object: nil, queue: .main
            ) { [weak self] _ in self?.scheduleRestart(after: 0.4) })
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.scheduleRestart(after: 1.5) })
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.engine.stop() })

        if defaults.bool(forKey: "enabled") {
            DispatchQueue.main.async { [weak self] in self?.setEnabled(true) }
        }
    }

    func apply(_ preset: Preset) {
        applyingPreset = true
        params = preset.params
        applyingPreset = false
        presetID = preset.id
        saveSoon()
    }

    func setEnabled(_ on: Bool) {
        if on {
            do {
                try engine.start()
                errorMessage = nil
                enabled = true
                status = String(
                    format: "%@ · %.1f kHz", engine.outputDeviceName, engine.sampleRate / 1000)
                startTimer()
            } catch {
                enabled = false
                status = ""
                errorMessage = error.localizedDescription
                stopTimer()
            }
        } else {
            engine.stop()
            enabled = false
            status = ""
            errorMessage = nil
            stopTimer()
        }
        defaults.set(enabled, forKey: "enabled")
    }

    // MARK: - 재시작 / 감시

    private func scheduleRestart(after delay: TimeInterval) {
        guard enabled, !restartPending else { return }
        restartPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.restartPending = false
            if self.enabled { self.setEnabled(true) }
        }
    }

    private func startTimer() {
        stopTimer()
        lastFrames = 0
        stalledTicks = 0
        meter.silentSeconds = 0
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        meter.input = 0
        meter.output = 0
        meter.silentSeconds = 0
    }

    private func tick() {
        let peaks = engine.takePeaks()
        // 빠르게 올라가고 천천히 내려오는 미터
        meter.input = max(peaks.input, meter.input * 0.8)
        meter.output = max(peaks.output, meter.output * 0.8)
        if peaks.input > 0.0005 {
            if meter.silentSeconds != -1 { meter.silentSeconds = -1 }  // 신호를 한 번이라도 받음
        } else if meter.silentSeconds >= 0 {
            meter.silentSeconds += 0.1
        }

        // 오디오 콜백이 2초 넘게 멈춰 있으면 다시 연결한다.
        let frames = engine.framesProcessed
        if frames == lastFrames {
            stalledTicks += 1
            if stalledTicks >= 20 {
                stalledTicks = 0
                scheduleRestart(after: 0.1)
            }
        } else {
            stalledTicks = 0
            lastFrames = frames
        }
    }

    // MARK: - 저장

    private func saveSoon() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let data = try? JSONEncoder().encode(self.params) {
                self.defaults.set(data, forKey: "params")
            }
            self.defaults.set(self.presetID, forKey: "preset")
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
}
