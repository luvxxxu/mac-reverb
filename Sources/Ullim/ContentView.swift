import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            presets
            sliders
            MeterView(meter: model.meter, enabled: model.enabled)
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 320)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("울림")
                    .font(.title2.weight(.semibold))
                Spacer()
                Toggle(
                    "리버브",
                    isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) })
                )
                .toggleStyle(.switch)
                .labelsHidden()
            }
            if let error = model.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.enabled ? model.status : "꺼짐 — 스위치를 켜면 모든 소리에 리버브가 걸립니다")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var presets: some View {
        HStack(spacing: 6) {
            ForEach(Preset.all) { preset in
                let selected = model.presetID == preset.id
                Button {
                    model.apply(preset)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: preset.symbol)
                            .font(.system(size: 16))
                            .frame(height: 20)
                        Text(preset.name)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(selected ? Color.accentColor : Color.primary.opacity(0.07))
                    )
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.name)
            }
        }
    }

    private var sliders: some View {
        VStack(spacing: 10) {
            ParamSlider(
                title: "잔향량", value: $model.params.mix, range: 0...1,
                text: "\(Int((model.params.mix * 100).rounded()))%")
            ParamSlider(
                title: "잔향 시간", value: $model.params.decay, range: 0.3...15, logarithmic: true,
                text: String(format: "%.1f초", model.params.decay))
            ParamSlider(
                title: "공간 크기", value: $model.params.size, range: 0.4...2.0,
                text: "\(Int((model.params.size * 100).rounded()))%")
            ParamSlider(
                title: "밝기", value: $model.params.damping, range: 1000...16000, logarithmic: true,
                text: String(format: "%.1f kHz", model.params.damping / 1000))
            ParamSlider(
                title: "첫 반사 지연", value: $model.params.predelay, range: 0...150,
                text: "\(Int(model.params.predelay.rounded())) ms")
        }
    }

    private var footer: some View {
        HStack {
            Text(model.presetID == nil ? "사용자 설정" : "")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("종료") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}

struct ParamSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var logarithmic = false
    let text: String

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: position, in: 0...1)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityValue(text)
        }
    }

    /// 슬라이더 위치(0...1) ↔ 실제 값. 시간·주파수는 로그 스케일이 자연스럽다.
    private var position: Binding<Float> {
        Binding(
            get: {
                let v = min(max(value, range.lowerBound), range.upperBound)
                if logarithmic {
                    return log(v / range.lowerBound) / log(range.upperBound / range.lowerBound)
                }
                return (v - range.lowerBound) / (range.upperBound - range.lowerBound)
            },
            set: { p in
                if logarithmic {
                    value = range.lowerBound * pow(range.upperBound / range.lowerBound, p)
                } else {
                    value = range.lowerBound + p * (range.upperBound - range.lowerBound)
                }
            })
    }
}

struct MeterView: View {
    @ObservedObject var meter: LevelMeter
    let enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            bar("입력", meter.input)
            bar("출력", meter.output)
            if enabled && meter.silentSeconds > 4 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("들어오는 소리가 없습니다. 무언가 재생 중인데도 조용하다면 시스템 오디오 녹음 권한을 허용해 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("개인정보 보호 설정 열기") {
                        if let url = URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                        ) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
        .opacity(enabled ? 1 : 0.4)
    }

    private func bar(_ label: String, _ level: Float) -> some View {
        // -60 dB ... 0 dB 를 0...1 로
        let db = 20 * log10(max(level, 0.000_001))
        let frac = CGFloat(min(max((db + 60) / 60, 0), 1))
        return HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(0, geo.size.width * frac))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) 레벨")
        .accessibilityValue("\(Int(db.rounded())) 데시벨")
    }
}
