import BenchKit
import SwiftUI
import VisionKit

/// The first screen: pair with a Mac, or look around with the demo.
///
/// It looks like the website and the 1.x app's welcome: the Sunset behind
/// it, the display face, the cream button. The artwork is always night, so
/// nothing on it follows the theme.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @State private var pairing = false

    var body: some View {
        ZStack {
            Brand.night.ignoresSafeArea()
            NightScene(art: .sunset)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                VStack(spacing: 12) {
                    Text("Workbench, in your pocket")
                        .font(Brand.displayFont(size: 36))
                        .tracking(Brand.tracking(size: 36))
                        .foregroundStyle(Brand.ink)
                        .multilineTextAlignment(.center)
                    Text("See what your agents are doing, answer when they need you, and start new work from anywhere.")
                        .font(.body)
                        .foregroundStyle(Brand.inkSoft)
                        .multilineTextAlignment(.center)
                }
                .shadow(color: Brand.textShadow.opacity(0.7), radius: 14)
                .padding(.horizontal, 28)
                .padding(.top, 72)
                Spacer(minLength: 24)
                if !model.oldMacs.isEmpty {
                    MovingOverCard()
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                        .transition(.opacity)
                }
                VStack(spacing: 6) {
                    Button(model.oldMacs.isEmpty ? "Pair with your Mac" : "Pair another Mac") { pairing = true }
                        .buttonStyle(WelcomeButtonStyle())
                    Button("Try a demo") { model.startDemo() }
                        .font(.body.weight(.medium))
                        .foregroundStyle(Brand.inkSoft)
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: 520)
        }
        .animation(.default, value: model.oldMacs)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $pairing) { PairSheet() }
    }
}

/// The Macs the 1.x app was paired with, coming over by themselves.
private struct MovingOverCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DK.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.isMovingOver ? "Bringing your Macs over" : "Your Macs from Workbench 1")
                    .font(.headline)
                    .foregroundStyle(Brand.ink)
                Text("The Macs you paired in the last version move here by themselves. Nothing to scan.")
                    .font(.footnote)
                    .foregroundStyle(Brand.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.oldMacs) { old in
                HStack(alignment: .top, spacing: 10) {
                    Group {
                        switch old.state {
                        case .moving: ProgressView().tint(Brand.ink)
                        case .moved: Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.mint)
                        case .waiting: Image(systemName: "clock").foregroundStyle(Brand.inkSoft)
                        case .needsCode: Image(systemName: "qrcode.viewfinder").foregroundStyle(Brand.moon)
                        }
                    }
                    .frame(width: 22, height: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(old.name).font(.subheadline.weight(.semibold)).foregroundStyle(Brand.ink)
                        Text(detail(old.state)).font(.footnote).foregroundStyle(Brand.inkSoft)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if model.oldMacs.contains(where: { $0.state == .waiting }), !model.isMovingNow {
                Button("Try Again") { model.moveFromOldApp() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.moon)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.glass, in: shape)
        .overlay(shape.strokeBorder(Brand.glassEdge))
    }

    private func detail(_ state: OldMacMove.State) -> String {
        switch state {
        case .moving: "Moving over"
        case .moved: "Moved over"
        case .waiting: "Waiting for it. Make sure it's awake and running the latest Workbench."
        case .needsCode: "Its pairing code has changed. Scan the new one to pair."
        }
    }
}

/// The welcome's main button: the website's, cream on the night sky with
/// the horizon's glow under it.
private struct WelcomeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Brand.onButton)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Capsule().fill(Brand.button).shadow(color: Brand.ember.opacity(0.45), radius: 16, y: 6))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Scan the code on the Mac, or paste its link.
struct PairSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionPalette) private var palette
    @State private var link = ""
    @State private var working = false
    @State private var problem: String?
    @State private var paired: MacState?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let paired {
                    PairedCard(mac: paired) { dismiss() }
                } else {
                    Text("In Workbench on your Mac, open Settings, then Remote Access. Choose Version 2.0 or later and scan the code.")
                        .font(.subheadline).foregroundStyle(palette.inkMuted).multilineTextAlignment(.center)
                    ZStack {
                        if DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
                            CodeScanner { found in pair(found) }
                        } else {
                            palette.raised
                            Text("The camera isn't available. Paste the link instead.").font(.footnote).foregroundStyle(palette.inkMuted).padding()
                        }
                        if working { Color.black.opacity(0.4); ProgressView().tint(.white) }
                    }
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: DK.Radius.card, style: .continuous))
                    if let problem {
                        Text(problem).font(.footnote).foregroundStyle(DK.error).multilineTextAlignment(.center)
                    }
                    HStack {
                        TextField("Or paste the pairing link", text: $link)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button("Pair") { pair(link) }.disabled(link.isEmpty || working)
                    }
                    Spacer()
                }
            }
            .padding(20)
            .canvas()
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func pair(_ text: String) {
        guard !working, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        working = true
        problem = nil
        Task {
            do {
                paired = try await model.pair(url)
                Haptics.done()
            } catch {
                problem = (error as? LocalizedError)?.errorDescription ?? "Pairing didn't work. Try scanning the code again."
            }
            working = false
        }
    }
}

/// Says the pairing worked and how the phone can reach the Mac.
private struct PairedCard: View {
    let mac: MacState
    let done: () -> Void
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(palette.done)
            Text("Paired with \(mac.name)").font(DK.display(22)).foregroundStyle(palette.ink)
            VStack(alignment: .leading, spacing: 10) {
                row("house", "At home", mac.pairing.mac != nil ? "Connects directly over your Wi-Fi." : "Not set up on this Mac.")
                row("globe", "Away", away)
            }
            .padding()
            .cardPlate(DK.Radius.card)
            Button("Done", action: done).buttonStyle(PrimaryButtonStyle())
            Spacer()
        }
    }

    private var away: String {
        if mac.pairing.relay != nil { return "Connects through the encrypted relay when you're out." }
        if !mac.pairing.host.hasSuffix(".local-only.workbench") { return "Connects through Tailscale when you're out." }
        return "Turn on the relay or Tailscale in Workbench's settings to connect when you're out."
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(palette.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                Text(detail).font(.footnote).foregroundStyle(palette.inkMuted)
            }
        }
    }
}

private struct CodeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in added {
                if case .barcode(let code) = item, let text = code.payloadStringValue, text.hasPrefix("bench://") {
                    found(text)
                    return
                }
            }
        }
    }
}
