import AudioToolbox
import CoreAudio
import Foundation
import ReverbDSP

struct ReverbParams: Equatable, Codable {
    var mix: Float = 0.33  // 0...1
    var decay: Float = 2.4  // 초
    var size: Float = 1.0  // 0.4...2.0
    var damping: Float = 7000  // Hz
    var predelay: Float = 20  // ms
}

struct EngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Core Audio HAL 프로퍼티 헬퍼
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultOutputDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &dev)
        return st == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        guard st == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func sampleRate(_ id: AudioObjectID) -> Double? {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let st = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate)
        return st == noErr && rate > 0 ? rate : nil
    }

    static func streamCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreams, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    /// 이 프로세스에 해당하는 HAL 프로세스 객체
    static func ownProcessObject() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(
            system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return st == noErr && obj != kAudioObjectUnknown ? obj : nil
    }
}

/// 시스템에서 나는 모든 소리를 탭으로 가로채(원래 출력은 음소거) 리버브를 건 뒤
/// 현재 출력 장치로 다시 내보낸다.
///
///   다른 앱들의 소리 ──(프로세스 탭, 음소거)──▶ 애그리게이트 장치 입력
///                                              │ IOProc: reverb_render
///   스피커/헤드폰 ◀── 애그리게이트 장치 출력 ◀──┘
final class SystemReverb {
    private(set) var isRunning = false
    private(set) var outputDeviceName = ""
    private(set) var sampleRate: Double = 0
    private(set) var extraInputStreams = 0

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var reverb: OpaquePointer?
    private var params = ReverbParams()

    private var watchedDevice = AudioObjectID(kAudioObjectUnknown)
    private var rateListener: AudioObjectPropertyListenerBlock?

    deinit { stop() }

    func setParams(_ p: ReverbParams) {
        params = p
        if let reverb {
            reverb_set_params(reverb, p.mix, p.decay, p.size, p.damping, p.predelay)
        }
    }

    /// 마지막 호출 이후의 (입력 피크, 출력 피크)
    func takePeaks() -> (input: Float, output: Float) {
        guard let reverb else { return (0, 0) }
        return (reverb_take_input_peak(reverb), reverb_take_output_peak(reverb))
    }

    var framesProcessed: UInt64 {
        guard let reverb else { return 0 }
        return reverb_frames_processed(reverb)
    }

    func start() throws {
        stop()
        do {
            try startInternal()
            isRunning = true
        } catch {
            teardown()
            throw error
        }
    }

    func stop() {
        teardown()
        isRunning = false
    }

    // MARK: -

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            throw EngineError(message: "\(what) 실패 (오류 \(status))")
        }
    }

    private func startInternal() throws {
        guard let outDev = HAL.defaultOutputDevice(),
            let outUID = HAL.string(outDev, kAudioDevicePropertyDeviceUID)
        else {
            throw EngineError(message: "출력 장치를 찾을 수 없습니다")
        }
        outputDeviceName = HAL.string(outDev, kAudioObjectPropertyName) ?? "출력 장치"

        // 1) 내 프로세스를 뺀 시스템 전체 소리의 탭. 탭을 읽는 동안에만 원래 소리가 음소거되므로
        //    앱이 죽더라도 소리는 원래대로 돌아온다.
        guard let me = HAL.ownProcessObject() else {
            throw EngineError(message: "오디오 시스템에 프로세스를 등록하지 못했습니다")
        }
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        tapDesc.uuid = UUID()
        tapDesc.name = "Ullim Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(tapDesc, &tapID), "시스템 오디오 탭 생성")

        // 2) 출력 장치 + 탭을 하나로 묶은 비공개 애그리게이트 장치.
        //    같은 IO 사이클 안에서 탭을 읽고 스피커로 쓰므로 지연이 매우 짧다.
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Ullim Reverb",
            kAudioAggregateDeviceUIDKey: "ullim.aggregate." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                ]
            ],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID), "가상 장치 생성")

        sampleRate = HAL.sampleRate(aggID) ?? HAL.sampleRate(outDev) ?? 48000

        // 3) 리버브
        guard let rv = reverb_create(sampleRate) else {
            throw EngineError(message: "리버브 엔진을 만들지 못했습니다")
        }
        reverb = rv
        reverb_set_params(rv, params.mix, params.decay, params.size, params.damping, params.predelay)

        // 4) IOProc — 실시간 스레드에서 C 함수만 호출한다.
        var newProc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggID, nil) {
            _, inInputData, _, outOutputData, _ in
            reverb_render(rv, inInputData, outOutputData)
        }
        try check(status, "오디오 콜백 등록")
        procID = newProc

        disableSubDeviceInputs()

        // 애그리게이트 장치는 만들어진 직후 잠깐 시작이 안 될 수 있다.
        var startStatus: OSStatus = noErr
        for attempt in 0..<12 {
            startStatus = AudioDeviceStart(aggID, procID)
            if startStatus == noErr { break }
            usleep(attempt < 4 ? 50_000 : 150_000)
        }
        try check(startStatus, "오디오 시작")

        watchSampleRate(of: outDev)
    }

    /// 출력 장치에 마이크가 같이 달려 있으면(헤드셋, 오디오 인터페이스 등) 그 입력 스트림은
    /// 쓰지 않도록 꺼 둔다. 블루투스 헤드셋이 통화 모드(저음질)로 바뀌는 것을 막기 위함.
    private func disableSubDeviceInputs() {
        guard let procID else { return }
        let n = HAL.streamCount(aggID, scope: kAudioObjectPropertyScopeInput)
        extraInputStreams = max(0, n - 1)
        guard n > 1 else { return }

        // struct AudioHardwareIOProcStreamUsage { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let headerSize = MemoryLayout<UnsafeRawPointer>.size + MemoryLayout<UInt32>.size
        let byteCount = headerSize + n * MemoryLayout<UInt32>.size
        let mem = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
        defer { mem.deallocate() }
        mem.storeBytes(of: unsafeBitCast(procID, to: UnsafeRawPointer.self), as: UnsafeRawPointer.self)
        mem.storeBytes(of: UInt32(n), toByteOffset: 8, as: UInt32.self)
        for i in 0..<n {
            // 탭 스트림은 맨 뒤에 붙는다.
            mem.storeBytes(of: i == n - 1 ? 1 : 0, toByteOffset: 12 + i * 4, as: UInt32.self)
        }
        var addr = HAL.address(
            kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        _ = AudioObjectSetPropertyData(aggID, &addr, 0, nil, UInt32(byteCount), mem)
    }

    private func watchSampleRate(of device: AudioObjectID) {
        var addr = HAL.address(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            NotificationCenter.default.post(name: SystemReverb.routeChanged, object: nil)
        }
        if AudioObjectAddPropertyListenerBlock(device, &addr, .main, block) == noErr {
            watchedDevice = device
            rateListener = block
        }
    }

    private func teardown() {
        if watchedDevice != kAudioObjectUnknown, let rateListener {
            var addr = HAL.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &addr, .main, rateListener)
        }
        watchedDevice = AudioObjectID(kAudioObjectUnknown)
        rateListener = nil

        if aggID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggID, procID)
                AudioDeviceDestroyIOProcID(aggID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if let reverb {
            reverb_destroy(reverb)
            self.reverb = nil
        }
    }

    // MARK: - 출력 장치 변경 감시

    static let routeChanged = Notification.Name("UllimRouteChanged")

    /// 기본 출력 장치가 바뀌면 routeChanged 알림을 보낸다. 앱 시작 시 한 번만 호출.
    static func installDefaultDeviceListener() {
        var addr = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(HAL.system, &addr, .main) { _, _ in
            NotificationCenter.default.post(name: routeChanged, object: nil)
        }
    }
}
