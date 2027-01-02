import MinerCore
import Observation
import SwiftUI

/// What the panel currently shows. Not part of the miner.
@MainActor
@Observable
final class PanelState {
    var showsSettings = false
}

struct PanelView: View {
    @Bindable var model: MinerModel
    let panel: PanelState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if model.isConfigured { numbers }
            Picker("Mode", selection: $model.mode) {
                Text("Off").tag(MiningMode.off)
                Text("When Idle").tag(MiningMode.automatic)
                Text("Now").tag(MiningMode.always)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let end = model.nowEnds?.formatted(date: .omitted, time: .shortened) {
                Text("Until \(end), then only when idle again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if panel.showsSettings { settings }
            if let problem = model.problem ?? model.stats.lastError {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button(panel.showsSettings ? "Done" : "Settings") { panel.showsSettings.toggle() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(18)
        .frame(width: 320)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: BitcoinSymbol.image(isMining: model.isMining, size: 30))
                .frame(width: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.title).font(.headline)
                Text(status.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var numbers: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row("Hashrate", model.isMining && model.stats.hashRate > 0 ? hashRate(model.stats.hashRate) : "–")
            row("Accepted", "\(model.stats.accepted)")
            row("Best Share", model.stats.bestDifficulty > 0
                ? model.stats.bestDifficulty.formatted(.number.notation(.compactName).precision(.significantDigits(3))) : "–")
            row("Battery", model.batteryTemperature.map { "\($0.formatted(.number.precision(.fractionLength(0)))) °C" } ?? "–")
            if model.stats.blocks > 0 { row("Blocks", "\(model.stats.blocks)") }
        }
    }

    private func row(_ name: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            field("Your Mining Pool") {
                HStack {
                    TextField("192.168.1.20", text: $model.host)
                    TextField("Port", value: $model.port, format: .number.grouping(.never)).frame(width: 60)
                }
            }
            field("Pool Key (Optional)") {
                TextField("9auq…", text: $model.poolKey).font(.system(.body, design: .monospaced))
            }
            if model.poolKeyLooksValid {
                Text("With the key from your pool, the connection is encrypted (Stratum V2).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("This does not look like a pool key.").font(.caption).foregroundStyle(.red)
            }
            field("Your Bitcoin Address") {
                TextField("bc1…", text: $model.address).font(.system(.body, design: .monospaced))
            }
            if !model.address.isEmpty, !model.addressLooksValid {
                Text("This does not look like a Bitcoin address.").font(.caption).foregroundStyle(.red)
            }
            Picker("Power", selection: $model.intensity) {
                Text("Gentle").tag(Intensity.gentle)
                Text("Balanced").tag(Intensity.balanced)
                Text("Full").tag(Intensity.full)
            }
            Picker("Start After", selection: $model.idleMinutes) {
                ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) minutes").tag($0) }
            }
            Toggle("Open at Login", isOn: Binding(
                get: { model.loginItemEnabled }, set: { model.setLoginItem($0) }))
            Text("To protect your Mac, it only mines on mains power, with the battery at 80% or more and below 35 °C.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textFieldStyle(.roundedBorder)
    }

    private func field(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }

    private var status: (title: String, detail: String) {
        guard model.isConfigured else { return (String(localized: "Set Up"), String(localized: "Enter your mining pool and Bitcoin address.")) }
        switch model.decision {
        case .wait(let reason): return (String(localized: "Paused"), reason.text(idleMinutes: model.idleMinutes))
        case .mine:
            switch model.connection {
            case .ready: return (String(localized: "Mining"), model.isEncrypted
                ? String(localized: "Working in your mining pool, encrypted.") : String(localized: "Working in your mining pool."))
            case .failed(let reason): return (String(localized: "No Connection"), reason)
            case .waitingForWork: return (String(localized: "Waiting for Work"), String(localized: "Your mining pool has not sent a job yet."))
            case .connecting, .disconnected: return (String(localized: "Connecting"), String(localized: "Looking for your mining pool."))
            }
        }
    }

    private func hashRate(_ value: Double) -> String {
        "\((value / 1e6).formatted(.number.precision(.fractionLength(0)))) MH/s"
    }
}

private extension WaitReason {
    func text(idleMinutes: Int) -> String {
        switch self {
        case .off: String(localized: "Mining is turned off.")
        case .battery: String(localized: "The Mac is running on battery.")
        case .charging: String(localized: "The battery is still charging. Mining resumes at 80%.")
        case .hot: String(localized: "The Mac is warm and cooling down.")
        case .lowPower: String(localized: "Low Power Mode is on.")
        case .unknown: String(localized: "The battery temperature cannot be read.")
        case .inUse: String(localized: "Starts after \(idleMinutes) minutes without input.")
        case .video: String(localized: "An app is keeping the display awake.")
        }
    }
}
