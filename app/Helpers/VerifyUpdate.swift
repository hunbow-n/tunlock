import CryptoKit
import Darwin
import Foundation

// Verifies a signed backend/MANIFEST with the embedded Ed25519 release key,
// checks that the manifest version is strictly newer than the installed one,
// and copies only manifested regular files into a 0700 staging directory while
// hashing the staged bytes in one pass (no TOCTOU, no symlinks, no FIFOs).

struct ManifestEntry {
    let sha256: String
    let mode: mode_t
    let path: String
}

struct SemVer: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ raw: String) {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]) else {
            return nil
        }
        major = a
        minor = b
        patch = c
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

func fail(_ reason: String, _ message: String, version: String = "", manifestHash: String = "") -> Never {
    print("status=error")
    print("reason=\(reason)")
    if !version.isEmpty { print("version=\(version)") }
    if !manifestHash.isEmpty { print("manifest_sha256=\(manifestHash)") }
    FileHandle.standardError.write(Data("tunlock-verify: \(message)\n".utf8))
    exit(1)
}

func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func readRegularFile(dirFD: Int32, name: String, maxBytes: Int) -> (data: Data?, errnoValue: Int32) {
    let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0 { return (nil, errno) }
    defer { close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0 else { return (nil, errno) }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return (nil, EINVAL) }
    guard st.st_size >= 0 && st.st_size <= off_t(maxBytes) else { return (nil, EFBIG) }

    var data = Data()
    data.reserveCapacity(Int(st.st_size))
    var buf = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = read(fd, &buf, buf.count)
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            return (nil, errno)
        }
        if data.count + n > maxBytes { return (nil, EFBIG) }
        data.append(buf, count: n)
    }
    return (data, 0)
}

func isValidRelativePath(_ path: String) -> Bool {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/"), !path.contains("//") else {
        return false
    }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-")
    guard path.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
        return false
    }
    let components = path.split(separator: "/", omittingEmptySubsequences: false)
    guard !components.isEmpty else { return false }
    for part in components {
        if part.isEmpty || part == "." || part == ".." { return false }
    }
    return true
}

func parseManifest(_ data: Data) -> (version: SemVer, entries: [ManifestEntry])? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if lines.last == "" { lines.removeLast() }
    guard lines.count >= 3 else { return nil }
    guard lines[0] == "tunlock-backend-manifest v1" else { return nil }
    guard lines[1].hasPrefix("version="),
          let version = SemVer(String(lines[1].dropFirst("version=".count))) else {
        return nil
    }

    var seen = Set<String>()
    var entries: [ManifestEntry] = []
    let hexChars = CharacterSet(charactersIn: "0123456789abcdef")

    for line in lines.dropFirst(2) {
        let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 4, fields[0] == "sha256" else { return nil }
        let hash = fields[1]
        guard hash.count == 64, hash.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else { return nil }
        let mode: mode_t
        switch fields[2] {
        case "644": mode = 0o644
        case "755": mode = 0o755
        default: return nil
        }
        let path = fields[3]
        guard isValidRelativePath(path), seen.insert(path).inserted else { return nil }
        entries.append(ManifestEntry(sha256: hash, mode: mode, path: path))
    }

    guard seen.contains("install.sh"), seen.contains("bin/tunlock") else { return nil }
    return (version, entries)
}

func openSourceFile(rootFD: Int32, relativePath: String) -> Int32 {
    let parts = relativePath.split(separator: "/").map(String.init)
    var dirFD = rootFD
    var openedDirs: [Int32] = []
    defer {
        for fd in openedDirs { close(fd) }
    }
    for part in parts.dropLast() {
        let nextFD = openat(dirFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if nextFD < 0 { return -1 }
        openedDirs.append(nextFD)
        dirFD = nextFD
    }
    return openat(dirFD, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
}

func openStagingFile(rootFD: Int32, relativePath: String, mode: mode_t) -> Int32 {
    let parts = relativePath.split(separator: "/").map(String.init)
    var dirFD = rootFD
    var openedDirs: [Int32] = []
    defer {
        for fd in openedDirs { close(fd) }
    }
    for part in parts.dropLast() {
        if mkdirat(dirFD, part, 0o700) != 0 && errno != EEXIST { return -1 }
        let nextFD = openat(dirFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if nextFD < 0 { return -1 }
        openedDirs.append(nextFD)
        dirFD = nextFD
    }
    return openat(dirFD, parts.last!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
}

func writeAll(fd: Int32, buffer: [UInt8], count: Int) -> Bool {
    var written = 0
    return buffer.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return false }
        while written < count {
            let n = write(fd, base.advanced(by: written), count - written)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            written += n
        }
        return true
    }
}

func checkRootOwnedParent(_ path: String) -> Bool {
    let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
    var st = stat()
    guard lstat(parent, &st) == 0 else { return false }
    guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
    return st.st_uid == 0 && (st.st_mode & 0o022) == 0
}

func readInstalledVersionLine(stagingPath: String) -> String? {
    let cliPath = URL(fileURLWithPath: stagingPath).appendingPathComponent("bin/tunlock").path
    guard let text = try? String(contentsOfFile: cliPath, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n") where line.hasPrefix("VERSION=") {
        return String(line.dropFirst("VERSION=".count))
    }
    return nil
}

// MARK: - CLI

@main
enum VerifyUpdateMain {
    static func main() {
        var sourcePath = ""
        var stagingPath = ""
        var installedVersionRaw = ""
        var overrideKeyBase64: String?

        let args = Array(CommandLine.arguments.dropFirst())
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--source":
                i += 1
                guard i < args.count else { fail("bad_args", "--source requires a path") }
                sourcePath = args[i]
            case "--staging":
                i += 1
                guard i < args.count else { fail("bad_args", "--staging requires a path") }
                stagingPath = args[i]
            case "--installed-version":
                i += 1
                guard i < args.count else { fail("bad_args", "--installed-version requires a version") }
                installedVersionRaw = args[i]
            case "--public-key":
                i += 1
                guard i < args.count else { fail("bad_args", "--public-key requires a base64 key") }
                overrideKeyBase64 = args[i]
            default:
                fail("bad_args", "unknown argument: \(args[i])")
            }
            i += 1
        }

        guard !sourcePath.isEmpty, !stagingPath.isEmpty, !installedVersionRaw.isEmpty else {
            fail("bad_args", "usage: tunlock-verify --source DIR --staging DIR --installed-version X.Y.Z")
        }

        if overrideKeyBase64 != nil && geteuid() == 0 {
            fail("bad_args", "--public-key is not allowed when running as root")
        }

        guard let installedVersion = SemVer(installedVersionRaw) else {
            fail("bad_args", "invalid installed version: \(installedVersionRaw)")
        }

        let keyBase64 = overrideKeyBase64 ?? embeddedReleasePublicKeyBase64
        guard !keyBase64.isEmpty else {
            fail("no_key", "no release public key embedded in this build")
        }
        guard let keyData = Data(base64Encoded: keyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              keyData.count == 32,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            fail("no_key", "invalid release public key")
        }

        let srcDirFD = open(sourcePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard srcDirFD >= 0 else {
            fail("source_missing", "cannot open backend directory \(sourcePath): \(String(cString: strerror(errno)))")
        }
        defer { close(srcDirFD) }

        let (manifestOpt, manifestErr) = readRegularFile(dirFD: srcDirFD, name: "MANIFEST", maxBytes: 65536)
        guard let manifestData = manifestOpt else {
            let reason = manifestErr == ENOENT ? "unsigned" : "manifest_unreadable"
            fail(reason, "cannot read MANIFEST: \(String(cString: strerror(manifestErr)))")
        }
        let manifestHash = hexString(SHA256.hash(data: manifestData))

        let (sigOpt, sigErr) = readRegularFile(dirFD: srcDirFD, name: "MANIFEST.sig", maxBytes: 512)
        guard let sigRawData = sigOpt else {
            let reason = sigErr == ENOENT ? "unsigned" : "bad_signature"
            fail(reason, "cannot read MANIFEST.sig: \(String(cString: strerror(sigErr)))", manifestHash: manifestHash)
        }
        guard let sigText = String(data: sigRawData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let sigBytes = Data(base64Encoded: sigText),
              sigBytes.count == 64 else {
            fail("bad_signature", "MANIFEST.sig is not a valid base64 Ed25519 signature", manifestHash: manifestHash)
        }

        guard publicKey.isValidSignature(sigBytes, for: manifestData) else {
            fail("bad_signature", "MANIFEST signature verification failed", manifestHash: manifestHash)
        }

        guard let parsed = parseManifest(manifestData) else {
            fail("bad_manifest", "MANIFEST format is invalid", manifestHash: manifestHash)
        }

        let targetVersion = parsed.version
        if targetVersion == installedVersion {
            fail("same_version", "manifest version \(targetVersion) equals installed \(installedVersion)",
                 version: targetVersion.description, manifestHash: manifestHash)
        }
        if targetVersion < installedVersion {
            fail("downgrade", "manifest version \(targetVersion) is older than installed \(installedVersion)",
                 version: targetVersion.description, manifestHash: manifestHash)
        }

        if geteuid() == 0 && !checkRootOwnedParent(stagingPath) {
            fail("staging_unsafe", "staging parent directory must be root-owned and not group/world writable",
                 version: targetVersion.description, manifestHash: manifestHash)
        }

        let fm = FileManager.default
        try? fm.removeItem(atPath: stagingPath)
        guard mkdir(stagingPath, 0o700) == 0, chmod(stagingPath, 0o700) == 0 else {
            fail("staging_failed", "cannot create staging directory \(stagingPath): \(String(cString: strerror(errno)))",
                 version: targetVersion.description, manifestHash: manifestHash)
        }

        func abortStaging(_ reason: String, _ message: String) -> Never {
            try? fm.removeItem(atPath: stagingPath)
            fail(reason, message, version: targetVersion.description, manifestHash: manifestHash)
        }

        let stagingDirFD = open(stagingPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard stagingDirFD >= 0 else {
            abortStaging("staging_failed", "cannot open staging directory")
        }
        defer { close(stagingDirFD) }

        let maxFileSize: off_t = 200 * 1024 * 1024
        var buf = [UInt8](repeating: 0, count: 65536)

        for entry in parsed.entries {
            let inFD = openSourceFile(rootFD: srcDirFD, relativePath: entry.path)
            guard inFD >= 0 else {
                abortStaging("file_missing", "cannot open \(entry.path): \(String(cString: strerror(errno)))")
            }
            var st = stat()
            guard fstat(inFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0, st.st_size <= maxFileSize else {
                close(inFD)
                abortStaging("invalid_file", "\(entry.path) is not a valid regular file")
            }

            let outFD = openStagingFile(rootFD: stagingDirFD, relativePath: entry.path, mode: entry.mode)
            guard outFD >= 0 else {
                close(inFD)
                abortStaging("staging_failed", "cannot create staged \(entry.path): \(String(cString: strerror(errno)))")
            }
            _ = fchmod(outFD, entry.mode)

            var hasher = SHA256()
            var total: off_t = 0
            while true {
                let n = read(inFD, &buf, buf.count)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    close(inFD)
                    close(outFD)
                    abortStaging("read_failed", "failed reading \(entry.path): \(String(cString: strerror(errno)))")
                }
                total += off_t(n)
                if total > maxFileSize {
                    close(inFD)
                    close(outFD)
                    abortStaging("invalid_file", "\(entry.path) exceeds maximum allowed size")
                }
                if !writeAll(fd: outFD, buffer: buf, count: n) {
                    close(inFD)
                    close(outFD)
                    abortStaging("staging_failed", "failed writing staged \(entry.path)")
                }
                buf.withUnsafeBytes { raw in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
                }
            }
            close(inFD)
            close(outFD)

            let digest = hexString(hasher.finalize())
            if digest != entry.sha256 {
                abortStaging("hash_mismatch", "SHA-256 mismatch for \(entry.path)")
            }
        }

        guard let stagedCliVersion = readInstalledVersionLine(stagingPath: stagingPath),
              stagedCliVersion == targetVersion.description else {
            abortStaging("version_mismatch", "staged bin/tunlock VERSION does not match MANIFEST version \(targetVersion)")
        }

        print("status=ok")
        print("version=\(targetVersion)")
        print("manifest_sha256=\(manifestHash)")
    }
}
