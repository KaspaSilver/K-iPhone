//
//  MessageNotification.swift
//  In the app and in the notification extension.
//
//  A message's notification shows who sent it (owner, 2026-12-03, as Discord does): their picture, with K's icon
//  small in its corner. iOS calls these communication notifications: the content is built from an
//  INSendMessageIntent, K's Info.plist names that intent under NSUserActivityTypes, and the app has the
//  Communication Notifications capability.
//

import CryptoKit
import Foundation
import Intents
import UIKit
import UserNotifications

enum MessageNotification {
    /// In the notification's userInfo: who sent it, as it was worded before the sender became the title.
    static let senderNameKey = "kachat_sender_name"

    /// The sender's name of a group's or room's notification, whichever way round its title and subtitle are.
    static func senderName(of content: UNNotificationContent) -> String {
        (content.userInfo[senderNameKey] as? String) ?? content.subtitle
    }

    /// `content` with its sender's picture. `isInPlace`: a group's or a room's, titled with the place and
    /// subtitled with the sender; it then reads the sender first, the place under them. Anything that can't be
    /// dressed goes out as it was.
    static func dressed(_ content: UNNotificationContent, sender address: String, isInPlace: Bool, picture: Data?) -> UNNotificationContent {
        let name = isInPlace ? content.subtitle : content.title
        guard !address.isEmpty, !name.isEmpty, !content.body.isEmpty,
              let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        let image = (picture ?? SenderPictures.placeholder).map { INImage(imageData: $0) }
        let sender = INPerson(
            personHandle: INPersonHandle(value: address, type: .unknown),
            nameComponents: nil,
            displayName: name,
            image: image,
            contactIdentifier: nil,
            customIdentifier: address
        )
        // iOS shows the place's name only when a message has more than one recipient.
        let others = isInPlace ? ["me", "others"].map {
            INPerson(personHandle: INPersonHandle(value: $0, type: .unknown), nameComponents: nil, displayName: nil,
                     image: nil, contactIdentifier: nil, customIdentifier: $0)
        } : nil
        let intent = INSendMessageIntent(
            recipients: others,
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: isInPlace ? INSpeakableString(spokenPhrase: content.title) : nil,
            conversationIdentifier: content.threadIdentifier.isEmpty ? address : content.threadIdentifier,
            serviceName: nil,
            sender: sender,
            attachments: nil
        )
        if isInPlace {
            copy.userInfo[senderNameKey] = name
            // With more than one recipient iOS shows the place's picture, never the sender's: it's given theirs.
            intent.setImage(image, forParameterNamed: \.speakableGroupName)
        }
        // Not donated: the system keeps no record of who wrote to whom.
        return (try? copy.updating(from: intent)) ?? content
    }
}

/// K's bots by address, and what each is called (owner, 2026-12-04: locked in). The name is this one everywhere, the
/// notification extension too, whatever a contact, the Address Book or a username says.
enum BotNames {
    /// Address to the name's key in Localizable.strings, which both targets have.
    static let keys: [String: String] = [
        "kaspa:qram07v34rnfwthwc7vssvgapxtdy9mheg8mz0v0yudqtm8z94sv5upwasd8q": "Block Reward Tracker",
        "kaspa:qzh3m296f44ez75avxd4k0dyvv5hj6sf06cuzaty5hk89w9nsprr6nngjsfvq": "Wallet Tracker",
        "kaspa:qzk2jrk7wq3zdw2n0260v87fglky82cg5u3pwy73wpktk3u864yecm5djll40": "Price Bot",
        "kaspa:qqj0vdfxv66xad0j382jeur2jpdpsjej2qzqzwaxtw66h2f3zg0djndh8ypq8": "Kaspa Answers",
    ]

    static func key(for address: String) -> String? { keys[address] ?? keys[address.lowercased()] }
}

/// The pictures of people this account knows, small, where the extension can read them: the App Group, one folder
/// per account (a photo you gave someone is that account's own). Written by the app (`SenderPictureSync`).
enum SenderPictures {
    static let appGroup = "group.com.kachat.app"
    static let side: CGFloat = 160

    static var root: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("SenderPictures", isDirectory: true)
    }

    static func folder(account: String) -> URL? {
        root?.appendingPathComponent(hash(account), isDirectory: true)
    }

    static func fileName(_ address: String) -> String { hash(address) + ".jpg" }

    /// nil when K knows no picture for them.
    static func data(for address: String, account: String?) -> Data? {
        guard let account, !account.isEmpty, let folder = folder(account: account) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(fileName(address)))
    }

    /// K's own picture for someone without one (`KNSAvatarView.fallbackAvatar`).
    static let placeholder: Data? = symbol("person.fill").pngData()

    /// An SF Symbol as the app's circles show it.
    static func symbol(_ name: String) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let teal = UIColor(red: 0.439, green: 0.780, blue: 0.729, alpha: 1)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor(red: 0.11, green: 0.18, blue: 0.17, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let symbol = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.42, weight: .medium))?
                .withTintColor(teal, renderingMode: .alwaysOriginal)
            guard let symbol else { return }
            symbol.draw(at: CGPoint(x: (side - symbol.size.width) / 2, y: (side - symbol.size.height) / 2))
        }
    }

    /// Square and small, filled.
    static func prepared(_ image: UIImage) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let scale = max(side / image.size.width, side / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).jpegData(withCompressionQuality: 0.85) { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
    }

    private static func hash(_ text: String) -> String {
        CryptoKit.SHA256.hash(data: Data(text.lowercased().utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
