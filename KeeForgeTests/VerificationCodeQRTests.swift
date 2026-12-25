#if os(macOS)
import AppKit
import CoreImage
import CryptoKit
import OneTimeCodes
import SwiftUI
import XCTest
@testable import KeeForge

@MainActor
final class VerificationCodeQRTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)
    private static let secret = "JBSWY3DPEHPK3PXP"

    private func entry(_ config: TOTPConfig, title: String = "GitHub", username: String = "alice", otpURL: String? = nil) -> KPEntry {
        KPEntry(title: title, username: username, totpConfig: config, otpURL: otpURL)
    }

    private func seal(_ text: String) throws -> EncryptedValue { try .encrypt(text, using: key) }

    private func decoded(_ image: CGImage, scale side: Int = 10) throws -> [String] {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width * side, height: image.height * side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
        return detector.features(in: CIImage(cgImage: try XCTUnwrap(context.makeImage())))
            .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    func testTheImageDecodesToTheSetupLinkOfEveryStoredFormat() throws {
        let bytes = try EncryptedValue.encrypt(try XCTUnwrap(Base32.decode(Self.secret)), using: key)
        let cases: [(KPEntry, String)] = [
            (entry(TOTPConfig(secret: try seal("jbsw y3dp ehpk 3pxp"))),
             "otpauth://totp/GitHub:alice?secret=\(Self.secret)&period=30&digits=6&issuer=GitHub"),
            // TimeOtp-Secret-Base64, 8 digits, 60 seconds.
            (entry(TOTPConfig(secret: try seal("SGVsbG8h3q2+7w=="), decodedSecret: bytes, keePassSecretField: .base64,
                              period: 60, digits: 8, algorithm: .sha512)),
             "otpauth://totp/GitHub:alice?secret=\(Self.secret)&period=60&digits=8&issuer=GitHub&algorithm=SHA512"),
            (entry(TOTPConfig(secret: try seal(Self.secret), digits: 5, encoder: .steam), title: "A&B: é", username: "a b@c"),
             "otpauth://totp/A%26B%20%C3%A9:a%20b%40c?secret=\(Self.secret)&period=30&digits=5&issuer=A%26B%3A%20%C3%A9&encoder=steam"),
            // The stored link's own names win.
            (entry(TOTPConfig(secret: try seal(Self.secret)),
                   otpURL: "otpauth://totp/Example:bob?secret=\(Self.secret)&issuer=Example"),
             "otpauth://totp/Example:bob?secret=\(Self.secret)&period=30&digits=6&issuer=Example"),
            (entry(TOTPConfig(secret: try seal(Self.secret)), title: "", username: ""),
             "otpauth://totp/KeeForge?secret=\(Self.secret)&period=30&digits=6&issuer=KeeForge"),
        ]
        for (entry, expected) in cases {
            let link = try XCTUnwrap(VerificationCodeQRModel.setupLink(
                for: entry, title: entry.title, username: entry.username, sessionKey: key
            ))
            XCTAssertEqual(link, expected)
            let model = try XCTUnwrap(VerificationCodeQRModel(title: "T", link: link, isSteam: false))
            XCTAssertEqual(try decoded(model.image), [expected])
            // Whoever scans it generates the entry's own code.
            let uri = try OTPAuthURI(string: link)
            let date = Date(timeIntervalSince1970: 59)
            XCTAssertEqual(
                TOTPGenerator.generateCode(config: try XCTUnwrap(entry.totpConfig), sessionKey: key, date: date),
                TOTP.code(for: try XCTUnwrap(TOTPParameters(
                    secret: try XCTUnwrap(Base32.decode(uri.secret)), period: uri.period, digits: uri.digits,
                    algorithm: uri.algorithm, encoder: uri.encoder
                )), at: date)
            )
        }
    }

    func testLongNamesAreCutAndAnUnreadableOrOversizedSecretGivesNoCode() throws {
        let long = String(repeating: "é", count: 5000)
        let link = try XCTUnwrap(VerificationCodeQRModel.setupLink(
            for: entry(TOTPConfig(secret: try seal(Self.secret))), title: long, username: long, sessionKey: key
        ))
        let image = try XCTUnwrap(VerificationCodeQRModel(title: "T", link: link, isSteam: false)).image
        XCTAssertEqual(try decoded(image), [link])

        XCTAssertNil(VerificationCodeQRModel.setupLink(
            for: entry(TOTPConfig(secret: try seal("not base32!"))), title: "T", username: "", sessionKey: key
        ))
        XCTAssertNil(VerificationCodeQRModel(title: "T", link: String(repeating: "x", count: 5000), isSteam: false))
    }

    func testShowingItTakesTheRevealGate() async throws {
        let harness = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
        let entry = entry(TOTPConfig(secret: try seal(Self.secret), digits: 5, encoder: .steam))
        let other = KPEntry(title: "Other")
        let session = try await makeSession([entry, other], secretAccess: harness.gate)
        defer { session.lockRequest(force: true) }
        var copied: [String] = []
        let model = MacEntryDetailModel(source: .live(entry.id), session: session, copyFeedback: MacCopyFeedback(),
                                        currentSession: { session }, copy: { copied.append($0) })
        var presented: [VerificationCodeQRModel] = []
        XCTAssertNil(model.showVerificationCodeQR { presented.append($0) }, "Not while off screen")
        model.appeared()

        harness.promptSucceeds = false
        await model.showVerificationCodeQR { presented.append($0) }?.value
        harness.promptSucceeds = true
        harness.duringPrompt = { session.workspace.selectedEntryID = other.id }
        await model.showVerificationCodeQR { presented.append($0) }?.value
        session.workspace.selectedEntryID = entry.id
        XCTAssertTrue(presented.isEmpty, "A declined prompt or another selection shows nothing")

        harness.duringPrompt = nil
        await model.showVerificationCodeQR { presented.append($0) }?.value
        XCTAssertEqual(presented.map(\.title), ["GitHub"])
        XCTAssertEqual(presented.map(\.isSteam), [true])
        XCTAssertEqual(try presented.map { try decoded($0.image) }, [[
            "otpauth://totp/GitHub:alice?secret=\(Self.secret)&period=30&digits=5&issuer=GitHub&encoder=steam",
        ]])
        XCTAssertEqual(harness.promptReasons, Array(repeating: String(localized: "Show setup QR code"), count: 3))
        XCTAssertTrue(copied.isEmpty)

        let noCode = MacEntryDetailModel(source: .live(other.id), session: session, copyFeedback: MacCopyFeedback(),
                                         currentSession: { session }, copy: { _ in })
        noCode.appeared()
        XCTAssertNil(noCode.showVerificationCodeQR { presented.append($0) })
    }

    func testThePanelBlocksCaptureAndEveryLargeTypeTriggerDropsTheImage() async throws {
        let entry = entry(TOTPConfig(secret: try seal(Self.secret)))
        let other = KPEntry(title: "Other")
        let session = try await makeSession([entry, other])
        defer { session.lockRequest(force: true) }
        let center = NotificationCenter()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let controller = MacLargeTypePanelController(blockCapture: { true }, present: { _ in },
                                                     notificationCenter: center, windowLookup: { _ in nil })
        let model = try XCTUnwrap(VerificationCodeQRModel(title: "GitHub", link: "otpauth://totp/x?secret=\(Self.secret)", isSteam: true))
        let triggers: [(String, () -> Void)] = [
            ("a click or Escape", { controller.panel?.cancelOperation(nil) }),
            ("losing key status", { controller.panel?.resignKey() }),
            ("its window closing", { center.post(name: NSWindow.willCloseNotification, object: window) }),
            ("the app hiding", { center.post(name: NSApplication.didResignActiveNotification, object: nil) }),
            ("another entry", { session.workspace.selectedEntryID = other.id }),
            ("lock", { session.lockRequest(force: true) }),
        ]
        for (name, trigger) in triggers {
            session.workspace.selectedEntryID = entry.id
            controller.showCodeQR(model, ofEntry: entry.id, in: session, over: window)
            let panel = try XCTUnwrap(controller.panel, name)
            XCTAssertEqual(panel.sharingType, .none)
            XCTAssertEqual(panel.accessibilityIdentifier(), "code-qr.panel")
            XCTAssertTrue(controller.isShowing(.codeQR, entryID: entry.id, in: session))
            XCTAssertFalse(controller.isShowing(entryID: entry.id, in: session), "The password's button stays up")
            XCTAssertNil(controller.model)

            trigger()
            for _ in 0..<3 { await Task { @MainActor in }.value }
            XCTAssertNil(controller.codeQR, name)
            XCTAssertNil(controller.panel, name)
            XCTAssertNil(panel.contentView, name)
        }
        controller.showCodeQR(model, ofEntry: entry.id, in: session, over: window)
        XCTAssertNil(controller.panel, "Not while locked")
    }

    /// Scans the panel's content as it is drawn, in dark appearance too.
    func testTheDrawnPanelScans() throws {
        let link = "otpauth://totp/GitHub:alice?secret=\(Self.secret)&period=30&digits=6&issuer=GitHub"
        let model = try XCTUnwrap(VerificationCodeQRModel(title: "GitHub", link: link, isSteam: true))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = NSHostingView(rootView: MacCodeQRView(model: model, onClose: {})
                .frame(width: MacCodeQRView.width).fixedSize())
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(try decoded(try XCTUnwrap(bitmap.cgImage), scale: 1), [link])
        }
    }

    private func makeSession(_ entries: [KPEntry], secretAccess: SecretAccessGate? = nil) async throws -> DatabaseViewModel {
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: entries), key: key,
            secretAccess: secretAccess ?? SecretAccessGate(), bundle: Bundle(for: Self.self)
        )
        session.workspace.selectedEntryID = entries.first?.id
        return session
    }
}
#endif
