import Foundation

enum EmojiInputSupport {
    static func shouldShowDesktopEmojiButton(isMacCatalyst: Bool) -> Bool {
        isMacCatalyst
    }

    static var shouldShowDesktopEmojiButton: Bool {
        shouldShowDesktopEmojiButton(isMacCatalyst: isCurrentPlatformMacCatalyst)
    }

    private static var isCurrentPlatformMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

}
