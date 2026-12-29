// 리버브 DSP 오프라인 검증: 잔향 시간, 레벨, 안정성, 처리 속도를 잰다.
import CoreAudio
import Foundation
import ReverbDSP

let sr = 48000.0
let block = 512

struct Params {
    var name: String
    var mix: Float, decay: Float, size: Float, damp: Float, pre: Float
}

/// 인터리브 스테레오 입력을 IOProc 과 같은 방식으로 흘려보낸다.
func run(_ rv: OpaquePointer, _ input: [Float]) -> [Float] {
    var input = input
    let frames = input.count / 2
    var output = [Float](repeating: 0, count: input.count)
    var off = 0
    input.withUnsafeMutableBufferPointer { inPtr in
        output.withUnsafeMutableBufferPointer { outPtr in
            while off < frames {
                let n = min(block, frames - off)
                var inList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(n * 8),
                        mData: UnsafeMutableRawPointer(inPtr.baseAddress! + off * 2)))
                var outList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(n * 8),
                        mData: UnsafeMutableRawPointer(outPtr.baseAddress! + off * 2)))
                reverb_render(rv, &inList, &outList)
                off += n
            }
        }
    }
    return output
}

func rms(_ x: ArraySlice<Float>) -> Double {
    var s = 0.0
    for v in x { s += Double(v) * Double(v) }
    return (s / Double(max(1, x.count))).squareRoot()
}

func make(_ p: Params, mixOverride: Float? = nil) -> OpaquePointer {
    let rv = reverb_create(sr)!
    reverb_set_params(rv, mixOverride ?? p.mix, p.decay, p.size, p.damp, p.pre)
    _ = run(rv, [Float](repeating: 0, count: Int(sr) * 2))  // 파라미터 스무딩 워밍업
    return rv
}

/// 슈뢰더 역적분으로 -5 ~ -35 dB 구간 기울기에서 RT60 을 추정한다.
func rt60(_ ir: [Float]) -> Double {
    let frames = ir.count / 2
    var energy = [Double](repeating: 0, count: frames)
    var acc = 0.0
    for i in stride(from: frames - 1, through: 0, by: -1) {
        let l = Double(ir[i * 2]), r = Double(ir[i * 2 + 1])
        acc += l * l + r * r
        energy[i] = acc
    }
    guard acc > 0 else { return 0 }
    var t5 = -1, t35 = -1
    for i in 0..<frames {
        let db = 10 * log10(energy[i] / acc + 1e-30)
        if t5 < 0 && db <= -5 { t5 = i }
        if t35 < 0 && db <= -35 { t35 = i; break }
    }
    guard t5 >= 0, t35 > t5 else { return -1 }
    return Double(t35 - t5) / sr * 2.0
}

let presets: [Params] = [
    Params(name: "방", mix: 0.22, decay: 0.8, size: 0.55, damp: 9000, pre: 5),
    Params(name: "콘서트홀", mix: 0.33, decay: 2.4, size: 1.0, damp: 7000, pre: 20),
    Params(name: "대성당", mix: 0.42, decay: 6.0, size: 1.6, damp: 5000, pre: 40),
    Params(name: "아레나", mix: 0.40, decay: 4.0, size: 1.9, damp: 4000, pre: 60),
    Params(name: "동굴", mix: 0.50, decay: 9.0, size: 1.4, damp: 3000, pre: 30),
]

var failed = false
var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
func noise() -> Float {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Float(Int32(truncatingIfNeeded: seed >> 32)) / Float(Int32.max)
}

// 음악과 비슷한 스펙트럼(-3 dB/oct)의 핑크 노이즈
var pk = [Float](repeating: 0, count: 3)
func pink() -> Float {
    let w = noise()
    pk[0] = 0.99765 * pk[0] + w * 0.0990460
    pk[1] = 0.96300 * pk[1] + w * 0.2965164
    pk[2] = 0.57000 * pk[2] + w * 1.0526913
    return (pk[0] + pk[1] + pk[2] + w * 0.1848) * 0.25
}

print("프리셋        목표RT60  측정RT60  잔향/원음(dB)  프리셋믹스 출력피크  NaN")
for p in presets {
    // 1) 임펄스 응답 (잔향만)
    let rvA = make(p, mixOverride: 1.0)
    let len = Int(sr * Double(p.decay) * 2.5 + sr)
    var imp = [Float](repeating: 0, count: len * 2)
    imp[0] = 1
    imp[1] = 1
    let ir = run(rvA, imp)
    let measured = rt60(ir)
    reverb_destroy(rvA)

    // 2) 백색잡음 정상 상태에서 잔향 레벨 (잔향만)
    let rvB = make(p, mixOverride: 1.0)
    let nFrames = Int(sr * Double(p.decay) * 2 + sr * 4)
    var nz = [Float](repeating: 0, count: nFrames * 2)
    for i in 0..<nz.count { nz[i] = pink() * 0.25 }
    let wetOut = run(rvB, nz)
    let tail = (nFrames - Int(sr) * 2) * 2
    let ratio = 20 * log10(rms(wetOut[tail...]) / rms(nz[tail...]))
    reverb_destroy(rvB)

    // 3) 프리셋 믹스 그대로 풀스케일에 가까운 잡음: 피크/NaN 확인
    let rvC = make(p)
    var loud = [Float](repeating: 0, count: Int(sr) * 6 * 2)
    for i in 0..<loud.count { loud[i] = noise() * 0.9 }
    let mixed = run(rvC, loud)
    let peak = mixed.map { abs($0) }.max() ?? 0
    let hasNaN = mixed.contains { !$0.isFinite }
    reverb_destroy(rvC)

    let rtErr = abs(measured - Double(p.decay)) / Double(p.decay)
    if hasNaN || peak > 1.0 || rtErr > 0.35 { failed = true }
    let pad = p.name.padding(toLength: 6, withPad: "　", startingAt: 0)
    print(
        String(
            format: "%@  %6.2fs  %6.2fs   %+7.1f       %4.2f      %5.3f   %@", pad, p.decay, measured,
            ratio, p.mix, peak, hasNaN ? "있음!" : "없음"))
}

// 4) 믹스 0 이면 원음 그대로여야 한다.
do {
    let p = Params(name: "bypass", mix: 0, decay: 3, size: 1, damp: 6000, pre: 20)
    let rv = make(p)
    var x = [Float](repeating: 0, count: Int(sr) * 2)
    for i in 0..<x.count { x[i] = noise() * 0.5 }
    let y = run(rv, x)
    var maxDiff: Float = 0
    for i in 0..<x.count { maxDiff = max(maxDiff, abs(x[i] - y[i])) }
    reverb_destroy(rv)
    print(String(format: "믹스 0%% 원음 보존: 최대 오차 %.2e", maxDiff))
    if maxDiff > 1e-5 { failed = true }
}

// 5) 재생 중에 크기·잔향을 계속 바꿔도 튀지 않는지.
do {
    let rv = reverb_create(sr)!
    var worst: Float = 0
    var bad = false
    for step in 0..<400 {
        let t = Float(step) / 400
        reverb_set_params(
            rv, 0.5, 0.3 + 15 * abs(sin(t * 9)), 0.4 + 1.6 * abs(sin(t * 23)),
            800 + 15000 * abs(sin(t * 5)), 200 * abs(sin(t * 13)))
        var x = [Float](repeating: 0, count: 1024 * 2)
        for i in 0..<x.count { x[i] = noise() * 0.9 }
        let y = run(rv, x)
        for v in y {
            if !v.isFinite { bad = true }
            worst = max(worst, abs(v))
        }
    }
    reverb_destroy(rv)
    print(String(format: "파라미터 급변 스트레스: 피크 %.3f, NaN %@", worst, bad ? "있음!" : "없음"))
    if bad || worst > 1.0 { failed = true }
}

// 6) 처리 속도
do {
    let p = presets[2]
    let rv = make(p)
    let seconds = 60
    var x = [Float](repeating: 0, count: Int(sr) * seconds * 2)
    for i in 0..<x.count { x[i] = noise() * 0.3 }
    let t0 = Date()
    _ = run(rv, x)
    let dt = Date().timeIntervalSince(t0)
    reverb_destroy(rv)
    print(String(format: "처리 속도: 오디오 %d초를 %.3f초에 처리 (실시간의 %.0f배, CPU 약 %.2f%%)", seconds, dt, Double(seconds) / dt, dt / Double(seconds) * 100))
}

print(failed ? "결과: 실패" : "결과: 통과")
exit(failed ? 1 : 0)
