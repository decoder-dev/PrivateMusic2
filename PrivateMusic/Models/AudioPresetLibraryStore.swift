import Foundation
import Observation

/// A local sound profile contains only the validated portable settings and
/// a user-chosen title. IDs stay stable when a profile is renamed.
struct SavedAudioPreset: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let preset: AudioSettingsPreset
}

/// Shared across settings presentations, rather than one competing writer per
/// sheet. These are device-wide sound preferences, not VK account data.
@MainActor
@Observable
final class AudioPresetLibraryStore {
    static let shared = AudioPresetLibraryStore()
    static let storageKey = "audio.presetLibrary.v1"
    static let maximumPresets = 50
    static let maximumTitleLength = 64
    static let maximumTitleBytes = 256
    static let maximumStorageBytes = 96 * 1024

    enum Failure: Error, Equatable {
        case invalidTitle
        case duplicateTitle
        case libraryFull
        case missingPreset
        case unreadableLibrary
        case storageLimit
    }

    private struct Snapshot: Codable {
        let version: Int
        let presets: [SavedAudioPreset]
    }

    private let defaults: UserDefaults
    private(set) var presets: [SavedAudioPreset] = []
    /// A broken or newer store is not silently discarded and replaced by an
    /// empty library. Preserve its bytes and disable mutations instead.
    private(set) var loadFailed = false

    var isFull: Bool { presets.count >= Self.maximumPresets }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: Self.storageKey) else { return }
        do {
            guard let data = stored as? Data, data.count <= Self.maximumStorageBytes else {
                throw Failure.unreadableLibrary
            }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard snapshot.version == 1 else { throw Failure.unreadableLibrary }
            try Self.validate(snapshot.presets)
            presets = snapshot.presets
        } catch {
            loadFailed = true
        }
    }

    @discardableResult
    func save(title: String, preset: AudioSettingsPreset) throws -> SavedAudioPreset {
        try checkWritable()
        guard !isFull else { throw Failure.libraryFull }
        let title = try Self.normalizedTitle(title)
        try checkUnique(title, excluding: nil)
        let saved = SavedAudioPreset(id: UUID(), title: title, preset: preset)
        try persist([saved] + presets)
        return saved
    }

    func rename(id: UUID, title: String) throws {
        try checkWritable()
        guard let index = presets.firstIndex(where: { $0.id == id }) else {
            throw Failure.missingPreset
        }
        let title = try Self.normalizedTitle(title)
        try checkUnique(title, excluding: id)
        var updated = presets
        updated[index] = SavedAudioPreset(id: id, title: title, preset: presets[index].preset)
        try persist(updated)
    }

    func delete(id: UUID) throws {
        try checkWritable()
        guard presets.contains(where: { $0.id == id }) else { throw Failure.missingPreset }
        try persist(presets.filter { $0.id != id })
    }

    func preset(id: UUID) -> SavedAudioPreset? {
        presets.first { $0.id == id }
    }

    private func checkWritable() throws {
        guard !loadFailed else { throw Failure.unreadableLibrary }
    }

    private func checkUnique(_ title: String, excluding id: UUID?) throws {
        let key = Self.identity(title)
        guard !presets.contains(where: { $0.id != id && Self.identity($0.title) == key }) else {
            throw Failure.duplicateTitle
        }
    }

    private func persist(_ updated: [SavedAudioPreset]) throws {
        try Self.validate(updated)
        let encoded = try JSONEncoder().encode(Snapshot(version: 1, presets: updated))
        guard encoded.count <= Self.maximumStorageBytes else { throw Failure.storageLimit }
        // Persist the complete validated snapshot as one preference. Update
        // the in-memory list only after encoding succeeds.
        defaults.set(encoded, forKey: Self.storageKey)
        presets = updated
    }

    private static func validate(_ values: [SavedAudioPreset]) throws {
        guard values.count <= maximumPresets else { throw Failure.libraryFull }
        var ids = Set<UUID>()
        var titles = Set<String>()
        for value in values {
            let normalized = try normalizedTitle(value.title)
            guard normalized == value.title, ids.insert(value.id).inserted,
                  titles.insert(identity(normalized)).inserted else {
                throw Failure.unreadableLibrary
            }
        }
    }

    private static func normalizedTitle(_ value: String) throws -> String {
        // Bound the pasted input before doing potentially expensive unicode
        // normalization. A single line of ordinary text or emoji is welcome.
        guard value.utf8.count <= maximumTitleBytes * 2 else { throw Failure.invalidTitle }
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        guard !title.isEmpty, title.count <= maximumTitleLength, title.utf8.count <= maximumTitleBytes,
              title.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.newlines.contains(scalar) && scalar.properties.generalCategory != .control
              }) else {
            throw Failure.invalidTitle
        }
        return title
    }

    private static func identity(_ title: String) -> String {
        // Preset names are device-local labels, not VK artist identities.
        // Use the fixed language-neutral Unicode locale to keep keys stable.
        title.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "und"))
            .precomposedStringWithCanonicalMapping
    }
}
