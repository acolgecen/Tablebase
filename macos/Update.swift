import AppKit
import Darwin
import Foundation

struct UpdateRelease {
    let version: String
    let asset: UpdateFeed.Asset
}

struct UpdateFeed: Decodable {
    struct Asset: Decodable {
        let url: URL
        let signature: String
    }

    let version: String
    let platforms: [String: Asset]

    func update(for current: String, platform: String) throws -> UpdateRelease? {
        func stableVersion(_ value: String) -> [Int]? {
            let version = value.hasPrefix("v") ? String(value.dropFirst()) : value
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part -> Int? in
                guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                      part == "0" || !part.hasPrefix("0") else { return nil }
                return Int(part)
            }
            return parts.count == 3 && numbers.count == 3 ? numbers : nil
        }

        guard let installed = stableVersion(current), let latest = stableVersion(version) else {
            throw DesktopError(message: "Invalid release version.")
        }
        guard installed.lexicographicallyPrecedes(latest) else { return nil }
        guard let asset = platforms[platform] ?? platforms["darwin-universal"],
              asset.url.scheme == "https" else {
            throw DesktopError(message: "The update feed has no HTTPS package for this Mac.")
        }
        return UpdateRelease(version: latest.map(String.init).joined(separator: "."), asset: asset)
    }
}

final class UpdateClient {
    let currentVersion: String
    private let feed: URL
    private let publicKey: String
    private let appURL: URL
    private let bundleIdentifier: String
    private let session: URLSession

    init?(bundle: Bundle) {
        guard let endpoint = bundle.object(forInfoDictionaryKey: "TablebaseUpdateFeed") as? String,
              let feed = URL(string: endpoint), feed.scheme == "https",
              let encoded = bundle.object(forInfoDictionaryKey: "TablebaseUpdateKey") as? String,
              let publicKey = Self.decoded(encoded),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let identifier = bundle.bundleIdentifier else { return nil }
        self.feed = feed
        self.publicKey = publicKey
        self.currentVersion = version
        self.bundleIdentifier = identifier
        self.appURL = bundle.bundleURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        session = URLSession(configuration: configuration)
    }

    func check(done: @escaping (Result<UpdateRelease?, Error>) -> Void) {
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        session.dataTask(with: request) { data, response, error in
            let result = Result {
                try Self.checkResponse(response, error)
                guard let data = data else { throw DesktopError(message: "The update feed is empty.") }
                if (response as? HTTPURLResponse)?.statusCode == 204 { return nil as UpdateRelease? }
                let feed = try JSONDecoder().decode(UpdateFeed.self, from: data)
                #if arch(arm64)
                let platform = "darwin-aarch64"
                #else
                let platform = "darwin-x86_64"
                #endif
                return try feed.update(for: self.currentVersion, platform: platform)
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    func install(_ release: UpdateRelease, done: @escaping (Result<Void, Error>) -> Void) {
        session.downloadTask(with: release.asset.url) { file, response, error in
            let result = Result {
                try Self.checkResponse(response, error)
                guard let archive = file, let signature = Self.decoded(release.asset.signature) else {
                    throw DesktopError(message: "The download or its signature is missing.")
                }
                try UpdateInstaller.stageAndReplace(
                    archive: archive, key: self.publicKey, signature: signature,
                    version: release.version, app: self.appURL, identifier: self.bundleIdentifier
                )
                try Self.relaunchAfterExit(self.appURL)
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    private static func checkResponse(_ response: URLResponse?, _ error: Error?) throws {
        if let error = error { throw error }
        guard let response = response as? HTTPURLResponse, response.url?.scheme == "https",
              (200..<300).contains(response.statusCode) else {
            throw DesktopError(message: "The update server did not return a valid HTTPS response.")
        }
    }

    private static func decoded(_ value: String) -> String? {
        guard let data = Data(base64Encoded: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func relaunchAfterExit(_ app: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", """
        attempts=0
        while kill -0 "$1" 2>/dev/null && [ "$attempts" -lt 100 ]; do
          sleep .1
          attempts=$((attempts + 1))
        done
        exec /usr/bin/open -n "$2"
        """, "tablebase-relaunch", String(ProcessInfo.processInfo.processIdentifier), app.path]
        try helper.run()
    }
}

enum UpdateInstaller {
    static func stageAndReplace(
        archive: URL, key: String, signature: String, version: String, app: URL, identifier: String
    ) throws {
        let verification = Backend.take(tablebase_verify_update(archive.path, key, signature, version))
        _ = try Backend.value(verification, as: NSNull.self)

        let files = FileManager.default
        // An item replacement directory is allocated on the app's volume, even
        // when the user's temporary directory sits on a different volume.
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: app, create: true)
        let backup = staging.appendingPathComponent("previous.app")
        var retainBackup = false
        defer { if !retainBackup { try? files.removeItem(at: staging) } }
        try run("/usr/bin/tar", ["-xzf", archive.path, "-C", staging.path])
        let children = try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let bundles = try children.filter { item in
            let metadata = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return item.pathExtension == "app" && metadata.isDirectory == true && metadata.isSymbolicLink == false
        }
        guard bundles.count == 1, let bundle = Bundle(url: bundles[0]),
              bundle.bundleIdentifier == identifier,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              bundle.executableURL.map({ files.isExecutableFile(atPath: $0.path) }) == true else {
            throw DesktopError(message: "The signed archive does not contain the expected Tablebase app and version.")
        }
        let replacement = bundles[0]
        try run("/usr/bin/codesign", ["--verify", "--strict", replacement.path])

        if renameatx_np(AT_FDCWD, app.path, AT_FDCWD, replacement.path, UInt32(RENAME_SWAP)) == 0 { return }
        let swapError = errno
        if swapError == EACCES || swapError == EPERM {
            do {
                try replaceWithAuthorization(app: app, replacement: replacement, backup: backup)
            } catch {
                if files.fileExists(atPath: backup.path) && !files.fileExists(atPath: app.path) {
                    retainBackup = true
                    throw DesktopError(message: "The previous app was saved at \(backup.path) after installation failed.")
                }
                throw error
            }
            return
        }

        // Filesystems without atomic exchange still get a rollback on failure.
        try files.moveItem(at: app, to: backup)
        do {
            try files.moveItem(at: replacement, to: app)
        } catch {
            do {
                try files.moveItem(at: backup, to: app)
            } catch {
                retainBackup = true
                throw DesktopError(message: "The previous app was saved at \(backup.path) after installation failed.")
            }
            throw error
        }
    }

    private static func replaceWithAuthorization(app: URL, replacement: URL, backup: URL) throws {
        let script = """
        on run argv
            set original to quoted form of item 1 of argv
            set replacement to quoted form of item 2 of argv
            set backup to quoted form of item 3 of argv
            do shell script "/bin/mv " & original & " " & backup & " && { /bin/mv " & replacement & " " & original & " || { /bin/mv " & backup & " " & original & "; exit 1; }; }" with administrator privileges
        end run
        """
        try run("/usr/bin/osascript", ["-e", script, app.path, replacement.path, backup.path])
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw DesktopError(message: "\(URL(fileURLWithPath: executable).lastPathComponent) could not complete the update.")
        }
    }
}
