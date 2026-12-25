import AppKit
import SwiftUI

/// The SSH agent's confirmation: a card that floats over whatever app is in
/// front, because the request comes from a terminal and not from KeeForge.
///
/// It never takes the keyboard by itself, so what the user is typing cannot
/// answer it, and Allow stays disabled for a moment after it appears, so
/// neither can a click meant for what was there before.
@MainActor
final class MacSSHAgentPromptPanelController {
    static let armingDelay: Duration = .milliseconds(700)

    private(set) var panel: NSPanel?
    private let present: @MainActor (NSPanel) -> Void

    /// Tests pass a `present` that never orders the panel front.
    init(present: @escaping @MainActor (NSPanel) -> Void = { panel in
        // A hidden app's windows stay hidden, the panel included.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
    }) {
        self.present = present
    }

    /// `nil` withdraws the confirmation without an answer.
    func present(_ prompt: MacSSHAgentPrompt?, answer: @escaping @MainActor (MacSSHAgentPrompt.Answer) -> Void) {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        guard let prompt else { return }

        let hosting = FirstMouseHostingView(
            rootView: MacSSHAgentPromptView(prompt: prompt, answer: answer).modifier(MacHostingAppearance())
        )
        let panel = MacSSHAgentPromptPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            // Borderless: the privacy cover, which would hide the question, goes over titled windows.
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
        )
        panel.sharingType = ScreenProtectionService.windowSharingType(blockCapture: SettingsService.blockScreenCapture)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .modalPanel
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityIdentifier("ssh-agent.prompt")
        panel.setAccessibilityLabel(prompt.title)
        panel.contentView = hosting
        panel.center()
        self.panel = panel
        present(panel)
    }
}

private final class MacSSHAgentPromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The panel is not key when it is clicked, and the first click has to count.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct MacSSHAgentPromptView: View {
    let prompt: MacSSHAgentPrompt
    let answer: @MainActor (MacSSHAgentPrompt.Answer) -> Void
    @State private var isArmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "terminal")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.tint)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: prompt.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(3)
                    Text(verbatim: prompt.message)
                        .lineLimit(6)
                    Text("Allow it only if you just started something that signs in over SSH.")
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button("Don’t Allow") { answer(.deny) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ssh-agent.prompt.deny")
                Spacer(minLength: 8)
                Button("Allow for 5 Minutes") { answer(.allowForAWhile) }
                    .disabled(isArmed == false)
                    .accessibilityIdentifier("ssh-agent.prompt.allow-for-a-while")
                Button("Allow") { answer(.allow) }
                    .disabled(isArmed == false)
                    .accessibilityIdentifier("ssh-agent.prompt.allow")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .task {
            try? await Task.sleep(for: MacSSHAgentPromptPanelController.armingDelay)
            isArmed = Task.isCancelled == false
        }
    }
}
