import Foundation

enum ChatTimelineItem: Equatable, Identifiable {
    case daySeparator(Date)
    case message(index: Int, ChatMessage)

    /// A value, not a string: a lazy `ForEach` reads every item's id on every pass, and after
    /// "jump to start" that was thousands of strings built per pass (audit 2026-11-27 C10).
    enum ID: Hashable {
        case day(Int)
        case message(UUID)
    }

    var id: ID {
        switch self {
        case .daySeparator(let day):
            return .day(Int(day.timeIntervalSince1970))
        case .message(_, let message):
            return .message(message.id)
        }
    }
}

enum ChatTimelineLayout {
    static func items(
        for messages: [ChatMessage],
        calendar: Calendar = .autoupdatingCurrent
    ) -> [ChatTimelineItem] {
        var items: [ChatTimelineItem] = []
        items.reserveCapacity(messages.count + 8)
        var previousDay: Date?
        // The day being filled, as a range: a message inside it needs no Calendar call (two per
        // message before, over the whole loaded window on every rebuild).
        var dayRange: Range<Date>?

        for (index, message) in messages.enumerated() {
            if let dayRange, dayRange.contains(message.timestamp) {
                items.append(.message(index: index, message))
                continue
            }
            let messageDay = calendar.startOfDay(for: message.timestamp)
            if let next = calendar.date(byAdding: .day, value: 1, to: messageDay), next > messageDay {
                dayRange = messageDay..<next
            } else {
                dayRange = nil
            }
            if previousDay.map({ calendar.isDate($0, inSameDayAs: messageDay) }) != true {
                items.append(.daySeparator(messageDay))
                previousDay = messageDay
            }
            items.append(.message(index: index, message))
        }

        return items
    }
}

enum MessageDaySeparatorFormatter {
    static func label(
        for date: Date,
        relativeTo referenceDate: Date = Date(),
        calendar inputCalendar: Calendar = .autoupdatingCurrent,
        locale: Locale = preferredLocale
    ) -> String {
        var calendar = inputCalendar
        calendar.locale = locale

        let day = calendar.startOfDay(for: date)
        let referenceDay = calendar.startOfDay(for: referenceDate)
        if calendar.isDate(day, inSameDayAs: referenceDay)
            || calendar.isDate(day, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: referenceDay) ?? referenceDay) {
            return relativeFormatter(calendar: calendar, locale: locale).string(from: day)
        }

        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: referenceDay)
        let template = sameYear ? "EEEE, MMM d" : "MMM d, y"
        let formatter = cachedFormatter(key: "tpl|\(template)|\(locale.identifier)|\(calendar.timeZone.identifier)") {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter
        }
        return formatter.string(from: day)
    }

    /// DateFormatter construction is ICU-backed (~0.1-1ms cold) and this runs inside LazyVStack row
    /// bodies - once per day separator per render pass. Cache per (template, locale, timezone);
    /// formatters aren't thread-safe to share, but these are only ever used from view bodies on the
    /// main thread, and the lock guards the dictionary itself.
    private static var formatterCache: [String: DateFormatter] = [:]
    private static let formatterCacheLock = NSLock()
    private static func cachedFormatter(key: String, make: () -> DateFormatter) -> DateFormatter {
        formatterCacheLock.lock()
        defer { formatterCacheLock.unlock() }
        if let cached = formatterCache[key] { return cached }
        let formatter = make()
        formatterCache[key] = formatter
        return formatter
    }

    static func isToday(
        _ date: Date,
        relativeTo referenceDate: Date = Date(),
        calendar inputCalendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        var calendar = inputCalendar
        calendar.locale = .autoupdatingCurrent
        return calendar.isDate(date, inSameDayAs: referenceDate)
    }

    /// Checks the in-app selected language (see `AppLocalization`) before falling back to the
    /// device's own preferred-localization resolution, so day-separator labels ("Today",
    /// month/weekday names) follow an in-app language switch immediately too, not just `Text`.
    /// Worked out once per language change, not per separator: `AppSettings.load()` decodes the
    /// whole settings on every call, and this ran for each day separator on every pass (audit
    /// 2026-11-27 C12). `.settingsDidChange` is posted whenever the language changes.
    private static var preferredLocale: Locale {
        preferredLocaleCache.locale(resolve: resolvePreferredLocale)
    }

    private final class LocaleCache {
        private let lock = NSLock()
        private var cached: Locale?
        /// Bumped on every change, so a resolve that raced a language switch doesn't keep the old locale
        /// (audit 2026-12-10-4 M2, as `DefaultsBackedCache`).
        private var generation = 0
        private var observer: NSObjectProtocol?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: .settingsDidChange, object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.cached = nil
                self.generation &+= 1
                self.lock.unlock()
            }
        }

        func locale(resolve: () -> Locale) -> Locale {
            lock.lock()
            if let cached { lock.unlock(); return cached }
            let started = generation
            lock.unlock()
            let resolved = resolve()
            lock.lock()
            if generation == started { cached = resolved }
            lock.unlock()
            return resolved
        }
    }
    private static let preferredLocaleCache = LocaleCache()

    private static func resolvePreferredLocale() -> Locale {
        if let appLocale = AppSettings.load().language.locale {
            return appLocale
        }
        if let localization = Bundle.main.preferredLocalizations.first,
           localization != "Base" {
            return Locale(identifier: localization)
        }
        if let language = Locale.preferredLanguages.first {
            return Locale(identifier: language)
        }
        return .autoupdatingCurrent
    }

    private static func relativeFormatter(calendar: Calendar, locale: Locale) -> DateFormatter {
        cachedFormatter(key: "rel|\(locale.identifier)|\(calendar.timeZone.identifier)") {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateStyle = .medium
            formatter.doesRelativeDateFormatting = true
            return formatter
        }
    }
}
