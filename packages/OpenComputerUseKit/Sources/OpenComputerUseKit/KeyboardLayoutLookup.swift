import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Which key types a character on the keyboard layout in use. Key presses are sent as key codes (positions),
/// so "*" as shift+8 is only right on a US layout; on others the same position types something else.
enum KeyboardLayoutLookup {
    typealias Key = (keyCode: CGKeyCode, shift: Bool)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (at: Date, generation: UInt64, map: [Character: Key])?
    /// Bumped by input-source change notifications, so a layout switch is seen on the next key instead of
    /// after the cache ages out. Adapted from Cua Driver (MIT, `input_source.rs` generation).
    nonisolated(unsafe) private static var generation: UInt64 = 0
    nonisolated(unsafe) private static var observing = false
    static let maximumAge: TimeInterval = 30

    /// The key (and whether shift is needed) that types `character` now, or nil when the layout cannot be read.
    static func key(for character: Character) -> Key? {
        table()?[character]
    }

    /// A cached table is reusable only for the layout generation it was read under. Without change
    /// notifications the age limit is the only bound, as before.
    static func cacheIsFresh(cachedAt: Date, cachedGeneration: UInt64, now: Date,
                             generation: UInt64, maximumAge: TimeInterval = maximumAge) -> Bool {
        cachedGeneration == generation && now.timeIntervalSince(cachedAt) < maximumAge
    }

    /// Main thread only: distributed notifications arrive on the main run loop.
    private static func observeLayoutChanges() {
        lock.lock()
        let already = observing
        observing = true
        lock.unlock()
        guard !already else { return }
        let center = DistributedNotificationCenter.default()
        for name in [kTISNotifySelectedKeyboardInputSourceChanged, kTISNotifyEnabledKeyboardInputSourcesChanged]
            .compactMap({ $0 as String? }) {
            center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in
                lock.lock(); generation &+= 1; lock.unlock()
            }
        }
    }

    private static func table() -> [Character: Key]? {
        lock.lock()
        let current = generation
        if let cached, cacheIsFresh(cachedAt: cached.at, cachedGeneration: cached.generation,
                                    now: Date(), generation: current) {
            lock.unlock()
            return cached.map
        }
        lock.unlock()
        // The text input APIs belong to the main thread. A caller on another thread asks it and waits briefly;
        // if the main thread is busy, the caller falls back to the US positions.
        var built: [Character: Key]?
        if Thread.isMainThread {
            observeLayoutChanges()
            built = build()
        } else {
            let done = DispatchSemaphore(value: 0)
            let box = Box()
            DispatchQueue.main.async {
                observeLayoutChanges()
                box.map = build()
                done.signal()
            }
            if done.wait(timeout: .now() + 0.3) == .success { built = box.map }
        }
        guard let built, !built.isEmpty else { return nil }
        // Keyed by the generation seen before reading, so a switch during the read forces a re-read.
        lock.lock(); cached = (Date(), current, built); lock.unlock()
        return built
    }

    private final class Box: @unchecked Sendable { var map: [Character: Key]? }

    private static func build() -> [Character: Key]? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        var map: [Character: Key] = [:]
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for shift in [false, true] {
                for code in UInt16(0)..<UInt16(51) {   // the printable keys of ANSI and ISO keyboards
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var characters = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(
                        layout, code, UInt16(kUCKeyActionDown), shift ? UInt32(shiftKey >> 8) & 0xFF : 0,
                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, 4, &length, &characters
                    )
                    guard status == noErr, length == 1, let scalar = UnicodeScalar(characters[0]),
                          !CharacterSet.controlCharacters.contains(scalar) else { continue }
                    let character = Character(scalar)
                    if map[character] == nil { map[character] = (CGKeyCode(code), shift) }
                }
            }
        }
        return map
    }
}
