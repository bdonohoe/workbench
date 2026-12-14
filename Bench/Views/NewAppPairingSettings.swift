import BenchKit
import SwiftUI

/// Pairing for the iPhone app from 2.0 (in beta beside 1.x for now): a QR
/// code that holds a one-time code and this Mac's key, never a lasting
/// secret, made fresh every two minutes and after each use.
struct NewAppPairing: View {
    @Environment(Companion.self) private var companion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let offer = companion.enrollOffer(now: context.date)
            if let offer, let url = offer.url, let image = PairingCode.qrCode(for: url.absoluteString) {
                HStack(alignment: .top, spacing: 18) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 168, height: 168)
                        .padding(6)
                        .background(.white, in: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Open Workbench on your iPhone and scan this code.")
                            .font(.ui(size: 13, weight: .medium))
                        Text("The code works once and for two minutes. Each device you pair gets its own key, and you can remove any one of them below without affecting the others.")
                            .font(.ui(size: 12))
                            .foregroundStyle(.secondary)
                        let left = max(0, Int(companion.server.offers.expires.timeIntervalSince(context.date)))
                        Text("A new code in \(left) seconds")
                            .font(.ui(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Getting the pairing code ready…")
                    .font(.ui(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The devices paired with this Mac by their own keys, with a way to take
/// any one of them off.
struct PairedDevicesList: View {
    @Environment(Companion.self) private var companion

    var body: some View {
        let devices = companion.server.devices.devices.sorted { $0.added < $1.added }
        if devices.isEmpty {
            Text("No devices yet. Pair one with the code above.")
                .font(.ui(size: 12))
                .foregroundStyle(.secondary)
        } else {
            ForEach(devices) { device in
                SettingsRow(title: device.name, detail: detail(for: device)) {
                    Button("Remove") { remove(device) }
                }
            }
        }
    }

    private func detail(for device: PairedDevice) -> String {
        let connected = companion.server.connectedPairedDevices.contains(device.id)
        let added = "Added " + device.added.formatted(date: .abbreviated, time: .omitted)
        if connected { return added + " · Connected now" }
        guard let seen = device.lastSeen else { return added }
        return added + " · Last seen " + seen.formatted(.relative(presentation: .named))
    }

    private func remove(_ device: PairedDevice) {
        let alert = BenchAlert()
        alert.messageText = "Remove \(device.name)?"
        alert.informativeText = "It stops connecting right away and has to pair again to come back. Your other devices aren't affected."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        companion.server.removeDevice(device.id)
    }
}
