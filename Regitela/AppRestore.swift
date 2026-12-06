import SwiftUI
import UniformTypeIdentifiers

private let dataParent = "/private/var/mobile/Containers/Data/Application/"
private let groupParent = "/private/var/mobile/Containers/Shared/AppGroup/"
private let containerMetadata = ".com.apple.mobile_container_manager.metadata.plist"

let canRestoreAppData = isUnsandboxed || isIOS27 || isKernelOnly

enum BackupFormat: Equatable {
    case iconTweak(String)      // file name of the data archive in the app's folder
    case iconTweak2
    case iconTweak2Folder
    case appsManager
}

struct BackupInfo {
    let format: BackupFormat
    let source: String
    let bundleID: String
    let name: String
    let date: Date?
    let version: String?
    let groups: [String]
    let hasKeychain: Bool
}

enum RestoreError: LocalizedError {
    case noAccess(String, Int64)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noAccess(let path, let handle):
            return "Couldn't get access to \(path) (handle \(handle))."
        case .failed(let message):
            return message
        }
    }
}

private func readPlist(_ archive: String, _ member: String) -> [String: Any]? {
    guard let data = readArchiveMember(archive, member, 1 << 20) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
}

// A file, or a folder for IconTweak (the app's folder, possibly with several backups)
func readBackups(_ path: String) -> [BackupInfo] {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return [] }
    if isDirectory.boolValue {
        if let info = NSDictionary(contentsOfFile: path + "/Info.plist") as? [String: Any] {
            return iconTweak2Backup(info, format: .iconTweak2Folder, source: path).map { [$0] } ?? []
        }
        return iconTweakBackups(path)
    }
    if let info = readPlist(path, "Info.plist") {
        return iconTweak2Backup(info, format: .iconTweak2, source: path).map { [$0] } ?? []
    }
    return appsManagerBackup(path).map { [$0] } ?? []
}

private func iconTweak2Backup(_ info: [String: Any], format: BackupFormat, source: String) -> BackupInfo? {
    guard let bundleID = info["id"] as? String, !bundleID.isEmpty else { return nil }
    let version = info["version"] as? String
    return BackupInfo(format: format,
                      source: source,
                      bundleID: bundleID,
                      name: info["displayName"] as? String ?? bundleID,
                      date: info["date"] as? Date,
                      version: version?.isEmpty == false ? version : nil,
                      groups: info["groups"] as? [String] ?? [],
                      hasKeychain: info["keychain"] as? Bool == true && hasKeychainItems(
                          format == .iconTweak2 ? readArchiveMember(source, "Keychain.plist", 32 << 20)
                                                : FileManager.default.contents(atPath: source + "/Keychain.plist")))
}

// An empty keychain backup is a plist with an empty array
private func hasKeychainItems(_ data: Data?) -> Bool {
    guard let data, let items = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any] else { return false }
    return !items.isEmpty
}

// Apps Manager (.adbk): a zip with Binfo.plist, <bundleID>/ and ___groups___/<groupID>/
private func appsManagerBackup(_ path: String) -> BackupInfo? {
    guard let info = readPlist(path, "Binfo.plist"), let bundleID = info["id"] as? String, !bundleID.isEmpty else { return nil }
    let names = archiveMemberNames(path).map(relativeEntry)
    var groups: [String] = []
    for name in names where name.hasPrefix(appsManagerGroups) {
        let groupID = String(name.dropFirst(appsManagerGroups.count).prefix { $0 != "/" })
        if !groupID.hasSuffix(".plist") && !groupID.isEmpty && !groups.contains(groupID) {
            groups.append(groupID)
        }
    }
    return BackupInfo(format: .appsManager,
                      source: path,
                      bundleID: bundleID,
                      name: info["displayName"] as? String ?? bundleID,
                      date: info["date"] as? Date,
                      version: nil,
                      groups: groups,
                      hasKeychain: names.contains("__private_info"))
}

// IconTweak: IconTweak/<bundleID>/ holds <date> (tar.gz), <date><groupID>.group and <date>.plist (keychain)
private func iconTweakBackups(_ folder: String) -> [BackupInfo] {
    let bundleID = (folder as NSString).lastPathComponent
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd.HH_mm_ss"
    let backups = names.filter { $0.range(of: #"^\d{4}-\d{2}-\d{2}\.\d{2}_\d{2}_\d{2}$"#, options: .regularExpression) != nil }
    return backups.sorted(by: >).map { date in
        let groups = names.filter { $0.hasPrefix(date) && $0.hasSuffix(".group") }
            .map { String($0.dropFirst(date.count).dropLast(".group".count)) }
            .filter { !$0.isEmpty }
        return BackupInfo(format: .iconTweak(date),
                          source: folder,
                          bundleID: bundleID,
                          name: displayName(forIdentifier: bundleID) ?? bundleID,
                          date: formatter.date(from: date),
                          version: nil,
                          groups: groups,
                          hasKeychain: hasKeychainItems(FileManager.default.contents(atPath: folder + "/" + date + ".plist")))
    }
}

private let appsManagerGroups = "___groups___/"

// Slow on the first call (pathleak); results are shared with Containers.
func cachedContainers(in parent: String, refresh: Bool = false) -> [FoundContainer] {
    cachedScan(parent, refresh: refresh).containers
}

// fresh: scanned just now, so scanning again won't help
private func cachedScan(_ parent: String, refresh: Bool) -> (containers: [FoundContainer], fresh: Bool) {
    if !refresh, let cached = DispatchQueue.main.sync(execute: { scanCache[parent] }) { return (cached, false) }
    let found = sortedContainers(findContainers(in: parent))
    DispatchQueue.main.async { scanCache[parent] = found }
    return (found, true)
}

private func isReachable(_ path: String) -> Bool {
    let handle = issueSandboxExtension(for: path)
    guard handle > 0 else { return false }
    releaseSandboxExtension(handle)
    return true
}

// A reinstalled app gets a new container, so a stale cache is scanned again
func findDataContainer(for bundleID: String) -> String? {
    let scan = cachedScan(dataParent, refresh: false)
    let path = scan.containers.first { $0.identifier == bundleID }?.path
    if scan.fresh { return path }
    if let path, isReachable(path) { return path }
    print("restore: scanning containers again")
    return cachedContainers(in: dataParent, refresh: true).first { $0.identifier == bundleID }?.path
}

func findGroupContainers(for groupIDs: [String]) -> [String: String] {
    guard !groupIDs.isEmpty else { return [:] }
    func match(_ containers: [FoundContainer]) -> [String: String] {
        containers.reduce(into: [String: String]()) { result, container in
            if let identifier = container.identifier, groupIDs.contains(identifier) {
                result[identifier] = container.path
            }
        }
    }
    let scan = cachedScan(groupParent, refresh: false)
    let cached = match(scan.containers)
    if scan.fresh || (cached.count == groupIDs.count && cached.values.allSatisfy(isReachable)) { return cached }
    return match(cachedContainers(in: groupParent, refresh: true))
}

// Entry path relative to the container root, "" for the root or an unsafe name
private func relativeEntry(_ name: String) -> String {
    var path = name
    while path.hasPrefix("./") || path.hasPrefix("/") {
        path.removeFirst(path.hasPrefix("/") ? 1 : 2)
    }
    while path.hasSuffix("/") { path.removeLast() }
    if path == "." || path.split(separator: "/").contains("..") { return "" }
    return path
}

private func isExcluded(_ path: String) -> Bool {
    let first = path.split(separator: "/").first.map(String.init) ?? path
    if [containerMetadata, "StoreKit", "SystemData", "tmp"].contains(first) { return true }
    return ["Library/Caches", "Library/SplashBoard"].contains { path == $0 || path.hasPrefix($0 + "/") }
}

// Path inside the container for an entry relative to its root, nil to skip it
private func containerPath(_ root: String, _ relative: String) -> String? {
    relative.isEmpty || isExcluded(relative) ? nil : root + "/" + relative
}

private let groupDirectories = ["Library/Caches", "Library/Preferences"]

// Where a backup goes: the app's own containers or a LiveContainer container
struct RestoreTarget: Hashable {
    let liveContainerName: String?
    let dataPath: String
    let groupPaths: [String: String]
    let accessPaths: [String]

    var isLiveContainer: Bool { liveContainerName != nil }
    // LiveContainer relinks tmp at launch and keeps its own files next to the data
    var keep: Set<String> {
        let base: Set<String> = [containerMetadata, "StoreKit", "SystemData"]
        return isLiveContainer ? base.union(["tmp", "LCContainerInfo.plist", "LCAppGroup"]) : base
    }
    var dataDirectories: [String] {
        isLiveContainer ? ["Documents", "Library/Caches", "Library/Preferences"]
                        : ["Documents", "Library/Caches", "Library/Preferences", "tmp"]
    }
}

func findTargets(for backup: BackupInfo) -> [RestoreTarget] {
    var targets: [RestoreTarget] = []
    if let data = findDataContainer(for: backup.bundleID) {
        let groups = findGroupContainers(for: backup.groups)
        for groupID in backup.groups where groups[groupID] == nil {
            print("restore: group \(groupID) not found, skipped")
        }
        targets.append(RestoreTarget(liveContainerName: nil, dataPath: data, groupPaths: groups,
                                     accessPaths: [data] + groups.keys.sorted().compactMap { groups[$0] }))
    }
    return targets + findLiveContainerTargets(for: backup)
}

private func isLiveContainerGroup(_ identifier: String) -> Bool {
    ["livecontainer", "sidestore", "altstore"].contains { identifier.lowercased().contains($0) }
}

// Guest data: <LC>/Documents/Data/Application/<UUID>, or <LC group>/LiveContainer/Data/Application/<UUID>
// for shared apps; each folder's LCContainerInfo.plist names the app.
private func findLiveContainerTargets(for backup: BackupInfo) -> [RestoreTarget] {
    let files = FileManager.default
    let installs = cachedContainers(in: dataParent).filter { $0.identifier?.lowercased().contains("livecontainer") == true }
    guard !installs.isEmpty else { return [] }

    let lcGroup = cachedContainers(in: groupParent).first { container in
        guard let identifier = container.identifier, isLiveContainerGroup(identifier) else { return false }
        let handle = issueSandboxExtension(for: container.path)
        guard handle > 0 else { return false }
        defer { releaseSandboxExtension(handle) }
        return files.fileExists(atPath: container.path + "/LiveContainer")
    }?.path

    var targets: [RestoreTarget] = []
    func scan(_ access: String, _ folder: String, lcData: String) {
        let handle = issueSandboxExtension(for: access)
        guard handle > 0 else { return }
        defer { releaseSandboxExtension(handle) }
        for uuid in (try? files.contentsOfDirectory(atPath: folder)) ?? [] {
            let path = folder + "/" + uuid
            guard let info = NSDictionary(contentsOfFile: path + "/LCContainerInfo.plist") as? [String: Any],
                  info["appIdentifier"] as? String == backup.bundleID else { continue }
            let groupBase: String
            if info["isolateAppGroup"] as? Bool == true {
                groupBase = path + "/LCAppGroup"
            } else if let lcGroup {
                groupBase = lcGroup + "/LiveContainer/Data/AppGroup"
            } else {
                groupBase = lcData + "/Documents/Data/AppGroup"
            }
            let groups = backup.groups.reduce(into: [String: String]()) { $0[$1] = groupBase + "/" + $1 }
            let inGroup = { (path: String) in lcGroup.map { path.hasPrefix($0 + "/") } ?? false }
            let usesGroup = inGroup(path) || (!groups.isEmpty && inGroup(groupBase))
            targets.append(RestoreTarget(liveContainerName: info["name"] as? String ?? uuid, dataPath: path, groupPaths: groups,
                                         accessPaths: [lcData] + (usesGroup ? [lcGroup].compactMap { $0 } : [])))
        }
    }
    for install in installs {
        scan(install.path, install.path + "/Documents/Data/Application", lcData: install.path)
    }
    if let lcGroup, let install = installs.first {
        scan(lcGroup, lcGroup + "/LiveContainer/Data/Application", lcData: install.path)
    }
    return targets
}

// Holds access to every container while body runs
private func withAccess(_ paths: [String], _ body: () throws -> Void) throws {
    var handles: [Int64] = []
    defer { handles.forEach(releaseSandboxExtension) }
    for path in paths {
        let handle = issueSandboxExtension(for: path)
        guard handle > 0 else { throw RestoreError.noAccess(path, handle) }
        handles.append(handle)
    }
    try body()
}

private func clearContainer(_ path: String, keep: Set<String>) throws {
    let files = FileManager.default
    try files.createDirectory(atPath: path, withIntermediateDirectories: true)
    for name in (try files.contentsOfDirectory(atPath: path)) where !keep.contains(name) {
        do {
            try files.removeItem(atPath: path + "/" + name)
        } catch {
            print("restore: couldn't remove \(name): \(describeError(error))")
        }
    }
}

private func createDirectories(_ path: String, _ directories: [String]) {
    for directory in directories {
        try? FileManager.default.createDirectory(atPath: path + "/" + directory, withIntermediateDirectories: true)
    }
}

private func extract(_ archive: String, _ mapper: @escaping (String) -> String?) throws {
    if let failure = extractArchiveMapped(archive, mapper) { throw RestoreError.failed(failure) }
}

private let groupKeep: Set<String> = [containerMetadata]

func restoreBackup(_ info: BackupInfo, to target: RestoreTarget) throws {
    let source = info.source
    let groupIDs = Array(target.groupPaths.keys)
    switch info.format {
    case .iconTweak(let date):
        let groups = groupIDs.reduce(into: [String: String]()) { $0[$1] = source + "/" + date + $1 + ".group" }
        try restoreArchives(source + "/" + date, groups: groups, to: target)
    case .iconTweak2:
        try restoreIconTweak2(source, to: target)
    case .iconTweak2Folder:
        let groups = groupIDs.reduce(into: [String: String]()) { $0[$1] = source + "/Group-\($1).tar.gz" }
        try restoreArchives(source + "/Data.tar.gz", groups: groups, to: target)
    case .appsManager:
        try restoreAppsManager(source, bundleID: info.bundleID, to: target)
    }
    print("restore: \(info.bundleID) -> \(target.dataPath)")
}

// groups: group ID -> archive; a missing archive leaves that group as it is
private func restoreArchives(_ dataArchive: String, groups: [String: String], to target: RestoreTarget) throws {
    let files = FileManager.default
    guard files.fileExists(atPath: dataArchive) else {
        throw RestoreError.failed("\((dataArchive as NSString).lastPathComponent) not found")
    }
    let groupPaths = target.groupPaths.filter { groups[$0.key].map(files.fileExists) ?? false }

    try withAccess(target.accessPaths) {
        try clearContainer(target.dataPath, keep: target.keep)
        try extract(dataArchive) { containerPath(target.dataPath, relativeEntry($0)) }
        createDirectories(target.dataPath, target.dataDirectories)
        for (groupID, groupPath) in groupPaths {
            try clearContainer(groupPath, keep: groupKeep)
            try extract(groups[groupID]!) { containerPath(groupPath, relativeEntry($0)) }
            createDirectories(groupPath, groupDirectories)
        }
    }
}

private func restoreIconTweak2(_ archive: String, to target: RestoreTarget) throws {
    let files = FileManager.default
    var work = files.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)").path
    try files.createDirectory(atPath: work, withIntermediateDirectories: true)
    // libarchive refuses to extract through a symlink such as /var
    if let resolved = realpath(work, nil) {
        work = String(cString: resolved)
        free(resolved)
    }
    defer { try? files.removeItem(atPath: work) }

    // The members are already compressed, so only they are copied out
    try extract(archive) { name in
        let member = relativeEntry(name)
        let wanted = member == "Data.tar.gz" || (member.hasPrefix("Group-") && member.hasSuffix(".tar.gz"))
        return wanted && !member.contains("/") ? work + "/" + member : nil
    }
    let groups = target.groupPaths.keys.reduce(into: [String: String]()) { $0[$1] = work + "/Group-\($1).tar.gz" }
    try restoreArchives(work + "/Data.tar.gz", groups: groups, to: target)
}

private func restoreAppsManager(_ archive: String, bundleID: String, to target: RestoreTarget) throws {
    let dataPath = target.dataPath
    let groupPaths = target.groupPaths
    let dataPrefix = bundleID + "/"
    let preferences = "Library/Preferences/"

    try withAccess(target.accessPaths) {
        try clearContainer(dataPath, keep: target.keep)
        for groupPath in groupPaths.values { try clearContainer(groupPath, keep: groupKeep) }

        // <ID>.plist next to a container is a copy of its preferences
        try extract(archive) { name in
            let entry = relativeEntry(name)
            if entry == bundleID + ".plist" {
                return dataPath + "/" + preferences + entry
            }
            if entry.hasPrefix(dataPrefix) {
                return containerPath(dataPath, String(entry.dropFirst(dataPrefix.count)))
            }
            guard entry.hasPrefix(appsManagerGroups) else { return nil }
            let rest = String(entry.dropFirst(appsManagerGroups.count))
            let groupID = String(rest.prefix { $0 != "/" })
            if !rest.contains("/") && groupID.hasSuffix(".plist") {
                let id = String(groupID.dropLast(".plist".count))
                return groupPaths[id].map { $0 + "/" + preferences + groupID }
            }
            guard let groupPath = groupPaths[groupID] else { return nil }
            return containerPath(groupPath, String(rest.dropFirst(groupID.count + 1)))
        }

        createDirectories(dataPath, target.dataDirectories)
        for groupPath in groupPaths.values { createDirectories(groupPath, groupDirectories) }
    }
}

// Kept until the view goes away; switching tabs must not end it
private final class ScopedAccess {
    let url: URL
    private let scoped: Bool

    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

struct RestoreView: View {
    @State private var picking = false
    @State private var access: ScopedAccess?
    @State private var backups: [BackupInfo] = []
    @State private var selected = 0
    @State private var targets: [RestoreTarget] = []
    @State private var targetIndex = 0
    @State private var scanning = false
    @State private var working = false
    @State private var confirming = false
    @State private var message: String?
    @State private var restored = false

    private var busy: Bool { scanning || working }
    private var info: BackupInfo? { backups.indices.contains(selected) ? backups[selected] : nil }
    private var target: RestoreTarget? { targets.indices.contains(targetIndex) ? targets[targetIndex] : nil }

    var body: some View {
        Form {
            Section {
                Button("Choose Backup") { picking = true }
                    .disabled(busy)
            } footer: {
                Text("Restores the app data and App Groups from a backup of IconTweak (the app's folder), IconTweak2 (.tar) or Apps Manager (.adbk). Quit the app first. The keychain isn't restored.")
            }

            if let info {
                Section("Backup") {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(info.name)
                            Text(info.bundleID)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let date = info.date {
                                Text([date.formatted(date: .abbreviated, time: .standard), info.version.map { "v" + $0 }]
                                    .compactMap { $0 }.joined(separator: "  "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        ContainerIcon(identifier: info.bundleID)
                    }
                    if backups.count > 1 {
                        Picker("Backup", selection: $selected) {
                            ForEach(backups.indices, id: \.self) { index in
                                Text(backups[index].date?.formatted(date: .abbreviated, time: .standard) ?? backups[index].source)
                                    .tag(index)
                            }
                        }
                        .disabled(busy)
                    }
                    if info.hasKeychain {
                        Label("This app keeps data in the keychain, which isn't restored. You may need to log in again.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }

                Section("Target") {
                    if scanning {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Scanning… this takes a while")
                                .foregroundStyle(.secondary)
                        }
                    } else if let target {
                        if targets.count > 1 {
                            Picker("Target", selection: $targetIndex) {
                                ForEach(targets.indices, id: \.self) { index in
                                    Text(verbatim: title(for: targets[index], info: info)).tag(index)
                                }
                            }
                            .disabled(busy)
                        } else if target.isLiveContainer {
                            Text(verbatim: title(for: target, info: info))
                        }
                        ForEach([target.dataPath] + target.groupPaths.keys.sorted().compactMap { target.groupPaths[$0] }, id: \.self) { path in
                            Text(path)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section {
                    Button("Restore", role: .destructive) { confirming = true }
                        .disabled(target == nil || busy)
                }
            }

            if working {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Restoring…")
                    }
                }
            } else if restored {
                Section {
                    Button("Done") { reset() }
                }
            } else if let message {
                Section {
                    Text(message)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Restore App Data")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item, .folder]) { result in
            if case .success(let url) = result { load(url) }
        }
        .alert(Text("Replace the current data of \(info?.name ?? "") with this backup?"), isPresented: $confirming) {
            Button("Restore", role: .destructive) { restore() }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: selected) { _, _ in scan() }
    }

    private func title(for target: RestoreTarget, info: BackupInfo) -> String {
        target.liveContainerName.map { "LiveContainer - \($0)" } ?? info.name
    }

    private func load(_ url: URL) {
        access = ScopedAccess(url)
        // A file provider may hand over a placeholder until a coordinated read
        var coordinated: URL?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { coordinated = $0 }
        let path = (coordinated ?? url).path
        backups = readBackups(path)
        print("restore: picked \(path), exists \(FileManager.default.fileExists(atPath: path)), \(backups.count) backup(s)\(error.map { ", " + describeError($0) } ?? "")")
        selected = 0
        restored = false
        if backups.isEmpty {
            targets = []
            message = String(localized: "Not a supported backup")
            return
        }
        scan()
    }

    private func scan() {
        guard let backup = info else { return }
        targets = []
        targetIndex = 0
        message = nil
        restored = false
        print("restore: \(backup.bundleID), groups \(backup.groups), keychain \(backup.hasKeychain)")
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = findTargets(for: backup)
            DispatchQueue.main.async {
                scanning = false
                targets = found
                if found.isEmpty {
                    message = String(localized: "\(backup.name) isn't installed")
                }
            }
        }
    }

    private func restore() {
        guard let info, let target else { return }
        working = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var result: String?
            do {
                try restoreBackup(info, to: target)
            } catch {
                result = String(localized: "Failed to restore: \(describeError(error))")
                print("restore: \(describeError(error))")
            }
            DispatchQueue.main.async {
                working = false
                message = result
                restored = result == nil
            }
        }
    }

    private func reset() {
        access = nil
        backups = []
        selected = 0
        targets = []
        targetIndex = 0
        message = nil
        restored = false
    }
}
