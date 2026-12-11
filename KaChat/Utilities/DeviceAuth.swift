import Foundation
import LocalAuthentication
import UIKit

/// Gates sensitive actions (viewing the seed phrase, unlocking a saved account, giving a domain
/// away, deleting an account) behind whatever
/// the device's own lock screen is set to — Face ID/Touch ID, falling back to the device passcode
/// — mirroring Android's `authenticateWithDeviceCredential`.
///
/// A device with no passcode at all used to fall straight through to `onSuccess`: the "gate"
/// on the recovery phrase was then no gate, and anyone holding the unlocked phone could read
/// it. Now it refuses, says why, and calls `onFailure`.
enum DeviceAuth {
    /// Why a check didn't pass, for callers that say something about it (audit 2026-12-10-3 L14).
    enum Refusal: Equatable {
        /// The person (or the system) cancelled: nothing to tell them.
        case cancelled
        /// No passcode on the phone: the passcode alert has already said so.
        case noPasscode
        /// Face ID, Touch ID or the passcode didn't match.
        case failed
    }

    static func authenticate(
        reason: String,
        passcodeMessage: String? = nil,
        onSuccess: @escaping () -> Void,
        onFailure: @escaping () -> Void = {}
    ) {
        authenticate(reason: reason, passcodeMessage: passcodeMessage, onSuccess: onSuccess, onRefusal: { _ in onFailure() })
    }

    /// As above, saying why it didn't pass. `passcodeMessage` (a Localizable.strings key) words the
    /// no-passcode alert for what was asked; the default speaks of deleting and secret keys.
    static func authenticate(
        reason: String,
        passcodeMessage: String? = nil,
        onSuccess: @escaping () -> Void,
        onRefusal: @escaping (Refusal) -> Void
    ) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            presentPasscodeRequired(message: passcodeMessage)
            onRefusal(.noPasscode)
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: AppLocalization.string(reason)) { success, error in
            DispatchQueue.main.async {
                if success {
                    onSuccess()
                } else {
                    switch (error as? LAError)?.code {
                    case .userCancel?, .appCancel?, .systemCancel?:
                        onRefusal(.cancelled)
                    case .passcodeNotSet?:
                        presentPasscodeRequired(message: passcodeMessage)
                        onRefusal(.noPasscode)
                    default:
                        onRefusal(.failed)
                    }
                }
            }
        }
    }

    /// The window the alert below is shown in, while it's up.
    private static var passcodeAlertWindow: UIWindow?

    /// One alert, from wherever the reveal was asked: the callers are spread over several
    /// screens that have no shared message surface.
    ///
    /// In a window of its own, above the app: several callers close a sheet and ask straight
    /// after (Delete Account's `dismiss(); onConfirm()`), and an alert presented from that sheet
    /// went away with it, or was refused while it was closing.
    private static func presentPasscodeRequired(message: String? = nil) {
        guard passcodeAlertWindow == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        let host = UIViewController()
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        passcodeAlertWindow = window

        let alert = UIAlertController(
            title: AppLocalization.string("Passcode Required"),
            message: AppLocalization.string(message ?? "Set a passcode on this iPhone (Settings > Face ID & Passcode) to delete an account or view secret keys in K."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: AppLocalization.string("OK"), style: .default) { _ in
            passcodeAlertWindow?.isHidden = true
            passcodeAlertWindow = nil
        })
        // A turn later, once the new window is on screen and can present.
        DispatchQueue.main.async {
            host.present(alert, animated: true)
        }
    }
}
