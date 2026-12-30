import CADCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import PostCore

/// A post file that did not load, and why (listed in Post Processors and by `loftline-cli`).
public struct SkippedPost: Hashable, Sendable {
    public var fileName: String
    public var reason: String
}

/// Built-in post profiles plus user profiles stored as JSON in
/// ~/Library/Application Support/LoftLine/posts/<id>.json (a user file with a built-in's id overrides it).
public struct PostProfileStore {
    public var directory: URL
    /// False = the built-ins only, whatever is in `directory` (the command line's `--builtin-only`).
    public var readsUserFiles = true
    /// How Delete removes a file: to the Trash, so a post (machine output) can be recovered. Tests pass their own.
    public var trash: (URL) throws -> Void = { try Trash.move($0) }
    /// How a new post's bytes are written to the file `saveNew` created (tests make it fail).
    public var write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }

    public init(directory: URL = ToolLibraryStore.supportDirectory.appendingPathComponent("posts", isDirectory: true)) {
        self.directory = directory
    }

    public static let defaultProfileID = BuiltInPosts.avidMach4Inch.id

    /// An id that is a single, plain file name: letters, digits, `.`, `_`, `-`, not starting with a dot.
    public static func isSafeID(_ id: String) -> Bool {
        guard let first = id.first, first != "." else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    public func fileURL(for id: String) -> URL { directory.appendingPathComponent(id).appendingPathExtension("json") }

    private func jsonFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// One scan of the folder: the posts that load (built-ins, overridden by a user file of the same id) and the files that
    /// do not, with the reason. The file name is checked first and only a loaded file claims an id, so Finder's
    /// "x copy.json" holding id "x" is listed and "x.json" still loads.
    public func load() -> (profiles: [PostProfile], skipped: [SkippedPost]) {
        guard readsUserFiles else { return (BuiltInPosts.all, []) }
        var user: [PostProfile] = []
        var skipped: [SkippedPost] = []
        var claimed = Set<String>()
        for url in jsonFiles() {
            let name = url.lastPathComponent
            func skip(_ reason: String) { skipped.append(SkippedPost(fileName: name, reason: reason)) }
            let profile: PostProfile
            do {
                profile = try PostProfile.fromJSON(Data(contentsOf: url))
            } catch let e as SnapshotError {
                skip(e.errorDescription ?? "\(e)"); continue
            } catch {
                skip(error.localizedDescription); continue
            }
            guard Self.isSafeID(profile.id) else {
                skip("its id \"\(profile.id)\" is not a plain file name (letters, digits, . _ -)"); continue
            }
            guard name == "\(profile.id).json" else {
                skip("a post file must be named after its id: \(profile.id).json"); continue
            }
            guard claimed.insert(profile.id).inserted else { skip("another file already has the id \"\(profile.id)\""); continue }
            user.append(profile.normalized)
        }
        let userIDs = Set(user.map(\.id))
        return (BuiltInPosts.all.filter { !userIDs.contains($0.id) } + user, skipped)
    }

    public func allProfiles() -> [PostProfile] { load().profiles }

    public func profile(id: String?) -> PostProfile {
        let all = allProfiles()
        return all.first { $0.id == id } ?? all.first { $0.id == Self.defaultProfileID } ?? BuiltInPosts.avidMach4Inch
    }

    /// Default profile for a document's units (Avid inch/mm).
    public static func defaultID(for units: LengthUnit) -> String {
        units == .inch ? BuiltInPosts.avidMach4Inch.id : BuiltInPosts.avidMach4MM.id
    }

    /// True when `id` is stored as a user file (editable and deletable).
    public func isUserPost(_ id: String) -> Bool { FileManager.default.fileExists(atPath: fileURL(for: id).path) }

    /// A fresh id for a copy of `base`: an existing `-custom-<n>` suffix is dropped first, and every file name in the folder
    /// (whether it loads or not) and every built-in id is avoided, case-folded (the volume usually ignores case).
    public func newID(from base: String) -> String {
        var stem = base
        if let r = stem.range(of: #"(-custom-[0-9]+)+$"#, options: .regularExpression) { stem.removeSubrange(r) }
        let taken = Set(jsonFiles().map { $0.deletingPathExtension().lastPathComponent.lowercased() }
                        + BuiltInPosts.all.map { $0.id.lowercased() })
        if stem != base, !taken.contains(base.lowercased()) { return base }
        var n = 1
        while taken.contains("\(stem)-custom-\(n)".lowercased()) { n += 1 }
        return "\(stem)-custom-\(n)"
    }

    /// The id an imported post is saved under: its own when that is a plain file name no built-in and no file in the folder has
    /// (case-folded, loaded or not), else the next free copy of it (a `-custom-<n>` suffix dropped first, as in `newID`), or of
    /// "imported-post" when it is not a plain name.
    public func importID(for id: String) -> String {
        let base = Self.isSafeID(id) ? id : "imported-post"
        let taken = Set(jsonFiles().map { $0.deletingPathExtension().lastPathComponent.lowercased() }
                        + BuiltInPosts.all.map { $0.id.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var stem = base
        if let r = stem.range(of: #"(-custom-[0-9]+)+$"#, options: .regularExpression) { stem.removeSubrange(r) }
        var n = 1
        while taken.contains("\(stem)-custom-\(n)".lowercased()) { n += 1 }
        return "\(stem)-custom-\(n)"
    }

    public static let maxImportBytes = 1 << 20

    public struct TooLarge: LocalizedError {
        public var errorDescription: String? { "This file is too large to be a post (a post is a few kilobytes)." }
    }

    /// A post file to import: the size checked before reading, then decoded (a newer or malformed file is refused with its
    /// reason) and normalised.
    public func read(_ url: URL) throws -> PostProfile {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maxImportBytes else { throw TooLarge() }
        return try PostProfile.fromJSON(Data(contentsOf: url)).normalized
    }

    public struct UnsafeID: LocalizedError {
        public var id: String
        public var errorDescription: String? { "The post id \"\(id)\" is not a plain file name." }
    }

    /// Saves an edit to a post: replaces its own file.
    @discardableResult
    public func save(_ profile: PostProfile) throws -> URL {
        guard Self.isSafeID(profile.id) else { throw UnsafeID(id: profile.id) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: profile.id)
        try profile.toJSON().write(to: url, options: .atomic)
        return url
    }

    public struct IDTaken: LocalizedError {
        public var id: String
        public var errorDescription: String? {
            "A post with the id \"\(id)\" was just saved elsewhere; it is installed now, or rename that file."
        }
    }

    /// Saves a new post without ever replacing a file: created exclusively, and when the file now exists (another window
    /// saved a post with this id) under the next free id, or, with `keepingID` (a project's post, which the project finds by
    /// its id), not at all. A write that fails removes the file it created, so no partial file holds the id. Returns the post as
    /// saved.
    public func saveNew(_ profile: PostProfile, keepingID: Bool = false) throws -> PostProfile {
        guard Self.isSafeID(profile.id) else { throw UnsafeID(id: profile.id) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var p = profile
        for _ in 0..<1000 {
            let url = fileURL(for: p.id)
            #if os(Windows)
            if try ExclusiveFile.write(try p.toJSON(), to: url) { return p }
            if keepingID { throw IDTaken(id: p.id) }
            p.id = newID(from: p.id)
            #else
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd < 0 {
                guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
                if keepingID { throw IDTaken(id: p.id) }
                p.id = newID(from: p.id)
                continue
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try write(handle, p.toJSON())
                try handle.close()
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return p
            #endif
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Moves the post's file to the Trash (`trash`).
    public func delete(id: String) throws {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try trash(url)
    }
}
