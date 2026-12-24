import Cocoa
import ApplicationServices
import Foundation

// MARK: - Exit codes
// 0: success
// 2: invalid CLI arguments
// 10: missing Accessibility permission
// 11: Gemini.app not installed or failed to launch / no main window
// 12: failed to switch to Task mode / start new task
// 13: failed to connect folder / target outside connected roots / conv not found
// 14: failed to input prompt, submit, rename, stop, or delete
// 18: conversation busy / unhealthy

let kGeminiBundleID = "com.google.GeminiMacOS"
let kGeminiAppPath = "/Applications/Gemini.app"
let kDefaultPlistRelPath = "Library/Preferences/com.google.GeminiMacOS.plist"
let kDefaultAccountConfigRelPath = "Library/Application Support/com.google.GeminiMacOS/account_config"
let kConnectedFoldersPlistKeySuffix = "_connected_folders_bookmarks"
let kConnectedFoldersLastUsedKeySuffix = "_connected_folders_last_used"

let kRecommendedRoots: [String] = {
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PARENT_ROOTS"], !raw.isEmpty {
        let parts = raw.split { $0 == ":" || $0 == "," }
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty { return parts }
    }
    return [
        NSHomeDirectory() + "/work",
        NSHomeDirectory() + "/Projects",
    ]
}()

let kDefaultMaxAXDepth = 25
let kDefaultPollIntervalMs: UInt32 = 80
let kMenuPollIntervalMs: UInt32 = 25
let kFolderMenuPressTimeoutSec: Float = 4.0
let kFolderMenuAppearTimeoutSec: Double = 2.5
let kMenuCloseWaitSec: Double = 3.0
let kMainWindowMinHeight: CGFloat = 200
let kAppLaunchTimeoutSec: Double = 15.0
let kWindowAppearTimeoutSec: Double = 5.0
let kModeSwitchTimeoutSec: Double = 4.0
let kSendEnableTimeoutSec: Double = 3.0
let kSubmitVerifyHalfTimeoutSec: Double = 2.5
let kBackupPromptPostDispatchWaitSec: Double = 1.5
let kSkipPostWaitSettleUs: UInt32 = 150_000
let kSkipPostWaitQuickVerifySec: Double = 0.3
let kBackupPromptDismissWaitSec: Double = 2.0
let kSidebarToggleTimeoutSec: Double = 1.5
let kConvSwitchTimeoutSec: Double = 1.5
let kSidebarScrollStep: Double = 0.08
let kSidebarMaxScrollSteps = 25
let kSidebarOverlayMaxPages = 15
let kSidebarScrollSettleUs: UInt32 = 120_000
let kSidebarScrollRestoreUs: UInt32 = 100_000
let kRenameMenuAppearTimeoutSec: Double = 2.0
let kRenameFieldAppearTimeoutSec: Double = 2.0
let kRenameConfirmWaitSec: Double = 1.5
let kRenameMenuScanDepth = 16
let kRenameMenuItemDepth = 8
let kRenameParentMaxHops = 3
let kRenamePollIntervalMs: UInt32 = 25
let kModelStepTimeoutSec: Double = 0.6
let kModelStepPollUs: UInt32 = 25_000
let kCornerMarginPx: CGFloat = 6.0

struct JSONResult: Codable {
    var ok: Bool
    var code: Int
    var message: String?
    var error: String?
    var folder_mode: String?
    var mount_dir: String?
    var target_dir: String?
    var foreground_sec: Double?
    var prev_app: String?
    var window_title: String?
    var trusted: Bool?
    var gemini_running: Bool?
    var gemini_installed: Bool?
    var connected_folders: [String]?
    var active_user_alias: String?
    var recommended_roots: [String: Bool]?
    var backup_skipped: Bool?
    var conv_id: String?
    var dispatch_mode: String?
    var pool_all_busy: Bool?
    var invalid_convs: [String]?
    var desktop_restored: Bool?
    var gemini_prev_state: String?
    var restore_steps: [String]?
    var restore_sec: Double?
    var conv_found: Bool?
    var in_progress: Bool?
    var needs_attention: Bool?
    var sidebar_busy: Bool?
    var has_stop_button: Bool?
    var sidebar_desc: String?
    var continued: Bool?
    var sidebar_scrolled: Bool?
    var sidebar_scroll_before: Double?
    var sidebar_scroll_after: Double?
    var press_fallback_selected: Bool?
    var stopped: Bool?
    var tool_allowed: String?
    var renamed: Bool?
    var conv_title: String?
    var model_tier: String?
    var model_readable: Bool?
    var model_changed: Bool?
    var available_models: [String]?
    var composer_ready: Bool?
    var composer_has_draft: Bool?
    var composer_draft_len: Int?
    var composer_draft_text: String?
    var slot_idle_ready: Bool?
    var step_timings_ms: [String: Double]?
    var screen_locked: Bool?
    var display_asleep: Bool?
    // v2.0 fields
    var requested_model: String?
    var actual_model: String?
    var model_downgraded: Bool?
    var downgrade_reason: String?
    var quota_reset_hint: String?
    var bookmark_injected: Bool?
    var bookmark_key: String?
    var deleted: Bool?
    var window_restored: Bool?
    var window_frame: [Double]?
    // v2.1 fields
    var maybe_sent: Bool?
    var batch_allowed: [String: String]?
    var protected_pinned: Bool?
    var inline_rename_ms: Double?
}

func emitAndExit(_ res: JSONResult) -> Never {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    if let data = try? encoder.encode(res), let s = String(data: data, encoding: .utf8) {
        print(s)
    } else {
        print("{\"ok\":\(res.ok),\"code\":\(res.code)}")
    }
    fflush(stdout)
    exit(Int32(res.code))
}

// MARK: - State Dir & JSON Persistence Helpers

func stateDirPath() -> String {
    let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_STATE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let dir = (raw?.isEmpty == false) ? raw! : "/tmp/gemini-app-run-state"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: nil)
    return dir
}

func atomicWriteJSON(_ dict: [String: Any], to path: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return }
    let tmp = path + ".\(ProcessInfo.processInfo.processIdentifier).tmp"
    do {
        try data.write(to: URL(fileURLWithPath: tmp), options: [])
        _ = rename(tmp, path)
    } catch {
        try? FileManager.default.removeItem(atPath: tmp)
    }
}

func readJSONDict(from path: String) -> [String: Any]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data, options: []),
          let dict = obj as? [String: Any] else {
        return nil
    }
    return dict
}

// MARK: - Path & Plist / CFPreferences Connected Folder Helpers

func canonicalPath(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s == "~" {
        s = NSHomeDirectory()
    } else if s.hasPrefix("~/") {
        s = NSHomeDirectory() + String(s.dropFirst(1))
    }
    if let resolved = realpath(s, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
    }
    let url = URL(fileURLWithPath: s).standardizedFileURL.resolvingSymlinksInPath()
    return url.path
}

func customTestPlistPath() -> String? {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return canonicalPath(custom)
    }
    return nil
}

func plistPath() -> String {
    if let custom = customTestPlistPath() {
        return custom
    }
    return NSHomeDirectory() + "/" + kDefaultPlistRelPath
}

func isAllowedMountRoot(_ path: String) -> Bool {
    if path == "/" || path == "/Users" || path == "/Volumes" || path == "/tmp" || path == "/private/tmp" {
        return false
    }
    return path.hasPrefix("/")
}

func isPath(_ targetCanonical: String, under rootCanonical: String) -> Bool {
    guard isAllowedMountRoot(rootCanonical) else { return false }
    if targetCanonical == rootCanonical { return true }
    let prefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
    return targetCanonical.hasPrefix(prefix)
}

func relativePath(from baseCanonical: String, to targetCanonical: String) -> String {
    if targetCanonical == baseCanonical { return "." }
    let prefix = baseCanonical.hasSuffix("/") ? baseCanonical : (baseCanonical + "/")
    if targetCanonical.hasPrefix(prefix) {
        return String(targetCanonical.dropFirst(prefix.count))
    }
    return targetCanonical
}

func accountConfigPath() -> String? {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_ACCOUNT_CONFIG"] {
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : canonicalPath(trimmed)
    }
    if customTestPlistPath() != nil {
        return nil
    }
    return NSHomeDirectory() + "/" + kDefaultAccountConfigRelPath
}

func readProtobufVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < bytes.count {
        let byte = bytes[offset]
        offset += 1
        if shift == 63 && byte > 1 { return nil }
        result |= UInt64(byte & 0x7F) << shift
        if (byte & 0x80) == 0 { return result }
        shift += 7
        if shift > 63 { return nil }
    }
    return nil
}

func parseActiveUserAliasFromAccountConfigData(_ data: Data) -> String? {
    let bytes = [UInt8](data)
    var offset = 0
    var activeAlias: String? = nil

    while offset < bytes.count {
        guard let tag = readProtobufVarint(bytes, offset: &offset) else { return nil }
        let fieldNumber = tag >> 3
        let wireType = tag & 0x7
        guard fieldNumber > 0 else { return nil }

        switch wireType {
        case 0:
            guard readProtobufVarint(bytes, offset: &offset) != nil else { return nil }
        case 1:
            guard bytes.count - offset >= 8 else { return nil }
            offset += 8
        case 2:
            guard let lenU64 = readProtobufVarint(bytes, offset: &offset),
                  lenU64 <= UInt64(bytes.count - offset) else { return nil }
            let len = Int(lenU64)
            let start = offset
            offset += len
            if fieldNumber == 4 {
                if len == 0 {
                    activeAlias = nil
                } else {
                    guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          trimmed == raw,
                          trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                        return nil
                    }
                    activeAlias = trimmed
                }
            }
        case 5:
            guard bytes.count - offset >= 4 else { return nil }
            offset += 4
        default:
            return nil
        }
    }
    return activeAlias
}

func resolveActiveUserAlias() -> String? {
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_USER_ALIAS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !raw.isEmpty {
        return raw
    }
    if let cfgPath = accountConfigPath(),
       let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
       let alias = parseActiveUserAliasFromAccountConfigData(data) {
        return alias
    }
    return nil
}

func bookmarkPrefKey(for alias: String?) -> String {
    if let a = alias, !a.isEmpty {
        return a + kConnectedFoldersPlistKeySuffix
    }
    return "connected_folders_bookmarks"
}

func lastUsedPrefKey(for alias: String?) -> String {
    if let a = alias, !a.isEmpty {
        return a + kConnectedFoldersLastUsedKeySuffix
    }
    return "connected_folders_last_used"
}

func connectedFolderBookmarkDicts(in dict: NSDictionary, activeUserAlias: String?) -> [[String: Data]] {
    if let alias = activeUserAlias, !alias.isEmpty {
        let key = alias + kConnectedFoldersPlistKeySuffix
        if let bms = dict[key] as? [String: Data] {
            return [bms]
        }
        return []
    }
    var out: [[String: Data]] = []
    let keys = (dict.allKeys as? [String] ?? []).sorted()
    for key in keys {
        let isBookmarkKey = (key.count > kConnectedFoldersPlistKeySuffix.count && key.hasSuffix(kConnectedFoldersPlistKeySuffix))
            || key == "connected_folders_bookmarks"
        guard isBookmarkKey, let bms = dict[key] as? [String: Data] else { continue }
        out.append(bms)
    }
    return out
}

func resolveBookmarkDataPath(_ data: Data) -> String? {
    var isStale = false
    if let url = try? URL(
        resolvingBookmarkData: data,
        options: [.withoutUI, .withoutMounting],
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
    ), !isStale {
        return canonicalPath(url.path)
    }
    if let vals = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
       let rawPath = vals.path, !rawPath.isEmpty {
        let p = canonicalPath(rawPath)
        if FileManager.default.fileExists(atPath: p) {
            return p
        }
    }
    return nil
}

func readAuthorizedConnectedFolders(activeUserAlias: String? = resolveActiveUserAlias()) -> [String] {
    var paths: Set<String> = []
    if let testPlist = customTestPlistPath() {
        guard let dict = NSDictionary(contentsOfFile: testPlist) else { return [] }
        for bms in connectedFolderBookmarkDicts(in: dict, activeUserAlias: activeUserAlias) {
            for (_, data) in bms {
                if let p = resolveBookmarkDataPath(data), isAllowedMountRoot(p) {
                    paths.insert(p)
                }
            }
        }
        if let testArr = dict["test_connected_folders"] as? [String] {
            for raw in testArr {
                let p = canonicalPath(raw)
                if isAllowedMountRoot(p) { paths.insert(p) }
            }
        }
        return paths.sorted()
    }

    // Live mode: read directly from cfprefsd so freshly injected bookmarks are visible immediately
    let appID = kGeminiBundleID as CFString
    CFPreferencesAppSynchronize(appID)
    var bmDicts: [[String: Data]] = []
    if let alias = activeUserAlias, !alias.isEmpty {
        let key = bookmarkPrefKey(for: alias) as CFString
        if let bms = CFPreferencesCopyAppValue(key, appID) as? [String: Data] {
            bmDicts.append(bms)
        }
    } else if let keys = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] {
        for key in keys.sorted() {
            if (key.count > kConnectedFoldersPlistKeySuffix.count && key.hasSuffix(kConnectedFoldersPlistKeySuffix))
                || key == "connected_folders_bookmarks" {
                if let bms = CFPreferencesCopyAppValue(key as CFString, appID) as? [String: Data] {
                    bmDicts.append(bms)
                }
            }
        }
    }
    if bmDicts.isEmpty, let dict = NSDictionary(contentsOfFile: plistPath()) {
        bmDicts = connectedFolderBookmarkDicts(in: dict, activeUserAlias: activeUserAlias)
    }
    for bms in bmDicts {
        for (_, data) in bms {
            if let p = resolveBookmarkDataPath(data), isAllowedMountRoot(p) {
                paths.insert(p)
            }
        }
    }
    return paths.sorted()
}

func ensureProjectFolderBookmarked(projectDir: String, activeUserAlias: String? = resolveActiveUserAlias()) -> (injected: Bool, key: String, error: String?) {
    let canon = canonicalPath(projectDir)
    guard isAllowedMountRoot(canon) else {
        return (false, "", "目录不允许作为挂载根：\(canon)")
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: canon, isDirectory: &isDir), isDir.boolValue else {
        return (false, "", "目录不存在：\(canon)")
    }

    let bmKeyStr = bookmarkPrefKey(for: activeUserAlias)
    let luKeyStr = lastUsedPrefKey(for: activeUserAlias)

    // Test isolation mode: never touch host cfprefsd when GEMINI_APP_RUN_PLIST is set
    if let testPlist = customTestPlistPath() {
        let dict = (NSMutableDictionary(contentsOfFile: testPlist) ?? NSMutableDictionary())
        var existing = (dict[bmKeyStr] as? [String: Data]) ?? [:]
        var lastUsed = (dict[luKeyStr] as? [String: Any]) ?? [:]
        for (k, data) in existing {
            if let p = resolveBookmarkDataPath(data), p == canon {
                lastUsed[k] = NSNumber(value: Date().timeIntervalSince1970)
                dict[luKeyStr] = lastUsed
                dict.write(toFile: testPlist, atomically: true)
                return (false, k, nil)
            }
        }
        do {
            let url = URL(fileURLWithPath: canon, isDirectory: true)
            let bmData = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let entryKey = UUID().uuidString
            existing[entryKey] = bmData
            lastUsed[entryKey] = NSNumber(value: Date().timeIntervalSince1970)
            dict[bmKeyStr] = existing
            dict[luKeyStr] = lastUsed
            dict.write(toFile: testPlist, atomically: true)
            return (true, entryKey, nil)
        } catch {
            return (false, "", "生成测试书签失败: \(error.localizedDescription)")
        }
    }

    // Live cfprefsd path (Gemini.app is non-sandboxed: com.apple.security.app-sandbox = false)
    let appID = kGeminiBundleID as CFString
    let bmPrefKey = bmKeyStr as CFString
    let luPrefKey = luKeyStr as CFString

    CFPreferencesAppSynchronize(appID)
    var existing = (CFPreferencesCopyAppValue(bmPrefKey, appID) as? [String: Data]) ?? [:]
    var lastUsed = (CFPreferencesCopyAppValue(luPrefKey, appID) as? [String: Any]) ?? [:]

    for (k, data) in existing {
        if let p = resolveBookmarkDataPath(data), p == canon {
            lastUsed[k] = NSNumber(value: Date().timeIntervalSince1970)
            CFPreferencesSetAppValue(luPrefKey, lastUsed as CFDictionary, appID)
            CFPreferencesAppSynchronize(appID)
            return (false, k, nil)
        }
    }

    do {
        let url = URL(fileURLWithPath: canon, isDirectory: true)
        let bmData = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let entryKey = UUID().uuidString
        existing[entryKey] = bmData
        lastUsed[entryKey] = NSNumber(value: Date().timeIntervalSince1970)
        CFPreferencesSetAppValue(bmPrefKey, existing as CFDictionary, appID)
        CFPreferencesSetAppValue(luPrefKey, lastUsed as CFDictionary, appID)
        CFPreferencesAppSynchronize(appID)
        return (true, entryKey, nil)
    } catch {
        return (false, "", "生成书签失败: \(error.localizedDescription)")
    }
}

func removeProjectFolderBookmark(entryKey: String, activeUserAlias: String? = resolveActiveUserAlias()) -> Bool {
    let keyTrim = entryKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !keyTrim.isEmpty else { return false }
    let bmKeyStr = bookmarkPrefKey(for: activeUserAlias)
    let luKeyStr = lastUsedPrefKey(for: activeUserAlias)

    if let testPlist = customTestPlistPath() {
        guard let dict = NSMutableDictionary(contentsOfFile: testPlist) else { return false }
        var existing = (dict[bmKeyStr] as? [String: Data]) ?? [:]
        var lastUsed = (dict[luKeyStr] as? [String: Any]) ?? [:]
        let existed = existing.removeValue(forKey: keyTrim) != nil
        lastUsed.removeValue(forKey: keyTrim)
        if existed {
            dict[bmKeyStr] = existing
            dict[luKeyStr] = lastUsed
            dict.write(toFile: testPlist, atomically: true)
        }
        return existed
    }

    let appID = kGeminiBundleID as CFString
    let bmPrefKey = bmKeyStr as CFString
    let luPrefKey = luKeyStr as CFString
    CFPreferencesAppSynchronize(appID)
    var existing = (CFPreferencesCopyAppValue(bmPrefKey, appID) as? [String: Data]) ?? [:]
    var lastUsed = (CFPreferencesCopyAppValue(luPrefKey, appID) as? [String: Any]) ?? [:]
    let existed = existing.removeValue(forKey: keyTrim) != nil
    lastUsed.removeValue(forKey: keyTrim)
    if existed {
        CFPreferencesSetAppValue(bmPrefKey, existing as CFDictionary, appID)
        CFPreferencesSetAppValue(luPrefKey, lastUsed as CFDictionary, appID)
        CFPreferencesAppSynchronize(appID)
    }
    return existed
}

func findBestConnectedRoot(targetCanonical: String, roots: [String]) -> String? {
    var best: String? = nil
    for raw in roots {
        let r = canonicalPath(raw)
        guard isPath(targetCanonical, under: r) else { continue }
        if best == nil || r.count > best!.count {
            best = r
        }
    }
    return best
}

func recommendedRootsStatus(connected: [String]) -> [String: Bool] {
    var out: [String: Bool] = [:]
    for r in kRecommendedRoots {
        let canon = canonicalPath(r)
        out[canon] = connected.contains(canon)
    }
    return out
}

// MARK: - AX Helpers

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
    return err == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    return axAttr(el, name) as? String ?? ""
}

func axBool(_ el: AXUIElement, _ name: String) -> Bool? {
    if let b = axAttr(el, name) as? Bool { return b }
    if let n = axAttr(el, name) as? NSNumber { return n.boolValue }
    return nil
}

func axDouble(_ el: AXUIElement, _ name: String) -> Double? {
    if let n = axAttr(el, name) as? NSNumber { return n.doubleValue }
    if let d = axAttr(el, name) as? Double { return d }
    if let s = axAttr(el, name) as? String, let d = Double(s) { return d }
    return nil
}

func axParent(_ el: AXUIElement) -> AXUIElement? {
    guard let obj = axAttr(el, kAXParentAttribute) else { return nil }
    return (obj as! AXUIElement)
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] {
        return arr
    }
    return []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard let pVal = axAttr(el, kAXPositionAttribute),
          let sVal = axAttr(el, kAXSizeAttribute) else { return nil }
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

@discardableResult
func axSetPosition(_ el: AXUIElement, _ pt: CGPoint) -> AXError {
    var p = pt
    guard let v = AXValueCreate(.cgPoint, &p) else { return .failure }
    return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
}

@discardableResult
func axSetSize(_ el: AXUIElement, _ sz: CGSize) -> AXError {
    var s = sz
    guard let v = AXValueCreate(.cgSize, &s) else { return .failure }
    return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
}

func axFind(_ el: AXUIElement, maxDepth: Int = kDefaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool) -> AXUIElement? {
    if pred(el) { return el }
    if depth >= maxDepth { return nil }
    for c in axChildren(el) {
        if let f = axFind(c, maxDepth: maxDepth, depth: depth + 1, pred: pred) {
            return f
        }
    }
    return nil
}

func axFindAll(_ el: AXUIElement, maxDepth: Int = kDefaultMaxAXDepth, depth: Int = 0, pred: (AXUIElement) -> Bool, out: inout [AXUIElement]) {
    if pred(el) { out.append(el) }
    if depth >= maxDepth { return }
    for c in axChildren(el) {
        axFindAll(c, maxDepth: maxDepth, depth: depth + 1, pred: pred, out: &out)
    }
}

@discardableResult
func axPress(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXPressAction as CFString)
}

@discardableResult
func axCancel(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXCancelAction as CFString)
}

func waitUntil(timeoutSec: Double, intervalMs: UInt32 = kDefaultPollIntervalMs, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while Date() < deadline {
        if cond() { return true }
        usleep(intervalMs * 1000)
    }
    return cond()
}

// MARK: - Process Helper

func runProcess(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

// MARK: - Quartz Display & Window Frame Persistence (Top-Left Origin Matching AXUIElement)

func mainDisplayQuartzBounds() -> CGRect {
    let b = CGDisplayBounds(CGMainDisplayID())
    if b.width >= 640 && b.height >= 480 {
        return b
    }
    return CGRect(x: 0, y: 0, width: 1470, height: 956)
}

func isNormalUserFrame(_ f: CGRect, screen: CGRect) -> Bool {
    if f.width >= screen.width - 4.0 && f.height >= screen.height - 45.0 {
        return false
    }
    return f.width >= 300 && f.height >= 200 &&
           f.origin.x < screen.maxX - 40 &&
           f.origin.y < screen.maxY - 40 &&
           f.origin.x >= screen.minX - 100 &&
           f.origin.y >= screen.minY
}

func isWindowFullScreen(_ w: AXUIElement) -> Bool {
    return axBool(w, "AXFullScreen") == true
}

func defaultCenteredFrame(screen: CGRect) -> CGRect {
    let w = min(1280.0, max(800.0, screen.width - 120.0))
    let h = min(840.0, max(600.0, screen.height - 100.0))
    let x = screen.minX + (screen.width - w) / 2.0
    let y = max(screen.minY + 32.0, screen.minY + (screen.height - h) / 2.0)
    return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
}

func userWindowFrameFilePath() -> String {
    return stateDirPath() + "/user_window_frame.json"
}

func lastNonGeminiAppFilePath() -> String {
    return stateDirPath() + "/last_non_gemini_app.json"
}

func loadSavedUserWindowFrame(screen: CGRect) -> CGRect {
    if let d = readJSONDict(from: userWindowFrameFilePath()),
       let x = d["x"] as? Double, let y = d["y"] as? Double,
       let w = d["w"] as? Double, let h = d["h"] as? Double {
        let f = CGRect(x: x, y: y, width: w, height: h)
        if isNormalUserFrame(f, screen: screen) {
            return f
        }
    }
    let appID = kGeminiBundleID as CFString
    if let arr = CFPreferencesCopyAppValue("WindowBoundsTracker.fullViewFrame" as CFString, appID) as? [NSNumber],
       arr.count >= 4 {
        let f = CGRect(x: arr[0].doubleValue, y: arr[1].doubleValue, width: arr[2].doubleValue, height: arr[3].doubleValue)
        if isNormalUserFrame(f, screen: screen) {
            return f
        }
    }
    return defaultCenteredFrame(screen: screen)
}

func saveUserWindowFrame(_ f: CGRect, screen: CGRect) {
    guard isNormalUserFrame(f, screen: screen) else { return }
    let payload: [String: Any] = [
        "x": Double(f.origin.x),
        "y": Double(f.origin.y),
        "w": Double(f.size.width),
        "h": Double(f.size.height),
        "updated_at": Date().timeIntervalSince1970,
    ]
    atomicWriteJSON(payload, to: userWindowFrameFilePath())
}

func saveLastNonGeminiApp(_ app: NSRunningApplication) {
    guard let bid = app.bundleIdentifier, bid != kGeminiBundleID, !app.isTerminated else { return }
    let payload: [String: Any] = [
        "bundle_id": bid,
        "pid": Int(app.processIdentifier),
        "name": app.localizedName ?? bid,
        "updated_at": Date().timeIntervalSince1970,
    ]
    atomicWriteJSON(payload, to: lastNonGeminiAppFilePath())
}

func loadLastNonGeminiApp(geminiPID: pid_t) -> (app: NSRunningApplication?, name: String) {
    if let d = readJSONDict(from: lastNonGeminiAppFilePath()) {
        let savedName = (d["name"] as? String) ?? ""
        if let pidNum = d["pid"] as? Int, pidNum > 0, pid_t(pidNum) != geminiPID,
           let byPid = NSRunningApplication(processIdentifier: pid_t(pidNum)),
           byPid.bundleIdentifier != kGeminiBundleID, !byPid.isTerminated {
            return (byPid, byPid.localizedName ?? savedName)
        }
        if let bid = d["bundle_id"] as? String, !bid.isEmpty, bid != kGeminiBundleID,
           let byBid = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) {
            return (byBid, byBid.localizedName ?? savedName)
        }
    }
    // Fallback to any regular non-Gemini GUI app (prefer Antigravity or Finder)
    let preferredBids = ["com.google.antigravity", "com.exafunction.windsurf", "com.todesktop.230313mzl4w4u92", "com.apple.finder"]
    for bid in preferredBids {
        if let cand = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }) {
            return (cand, cand.localizedName ?? bid)
        }
    }
    if let anyRegular = NSWorkspace.shared.runningApplications.first(where: {
        $0.activationPolicy == .regular && $0.bundleIdentifier != kGeminiBundleID && $0.processIdentifier != geminiPID && !$0.isTerminated
    }) {
        return (anyRegular, anyRegular.localizedName ?? "")
    }
    return (nil, "")
}

// MARK: - BackgroundWindowGuard (Corner Stealth Anchor + Mandatory Cmd+H + 25ms ForegroundWatcher)

func restorePreviousNonGeminiApp(_ prevApp: NSRunningApplication, geminiPID: pid_t) -> Bool {
    guard prevApp.bundleIdentifier != kGeminiBundleID,
          prevApp.processIdentifier != geminiPID,
          !prevApp.isTerminated else {
        return false
    }
    if #available(macOS 14.0, *) {
        return prevApp.activate()
    }
    return prevApp.activate(options: NSApplication.ActivationOptions(rawValue: 2))
}

func computeDesktopRestoreSteps(geminiPrevState: String, hasPrevNonGeminiApp: Bool, hasPrevFocus: Bool, keepCornerActive: Bool = false) -> [String] {
    var steps: [String] = []
    if keepCornerActive {
        steps.append("park_corner")
    } else if geminiPrevState == "minimized" {
        steps.append("minimize_gemini")
    } else {
        steps.append("hide_gemini")
    }
    if hasPrevNonGeminiApp {
        steps.append("reactivate_prev_app")
        if hasPrevFocus {
            steps.append("restore_prev_focus")
        }
    }
    return steps
}

struct GuardSummary {
    var foregroundSec: Double
    var prevAppName: String
    var geminiPrevState: String
    var desktopRestored: Bool
    var restoreSteps: [String]
    var restoreSec: Double
}

final class BackgroundWindowGuard {
    let app: NSRunningApplication
    let axApp: AXUIElement
    let keepHidden: Bool
    let keepCornerActive: Bool
    private let screenBounds: CGRect
    private var savedNormalFrame: CGRect
    private var movedToCorner: Bool = false
    private var watcherQueue = DispatchQueue(label: "com.geminidock.fgwatcher", qos: .userInteractive)
    private var watcherTimer: DispatchSourceTimer?
    private var fgSamples: Int = 0
    private var consecutiveFgTicks: Int = 0
    private var lastYieldTs: TimeInterval = 0
    private var finished: Bool = false
    private var cachedSummary: GuardSummary?

    var prevNonGeminiApp: NSRunningApplication?
    var prevFocusedEl: AXUIElement?
    var prevAppName: String = ""
    var geminiPrevState: String = "hidden"

    init(app: NSRunningApplication, axApp: AXUIElement, mw: AXUIElement?, keepHidden: Bool = true, keepCornerActive: Bool = false) {
        self.app = app
        self.axApp = axApp
        self.keepCornerActive = keepCornerActive
        self.keepHidden = keepCornerActive ? false : keepHidden
        self.screenBounds = mainDisplayQuartzBounds()
        self.savedNormalFrame = loadSavedUserWindowFrame(screen: self.screenBounds)

        let frontmost = NSWorkspace.shared.frontmostApplication
        if let w = mw, axBool(w, kAXMinimizedAttribute) == true {
            self.geminiPrevState = "minimized"
        } else if app.isHidden {
            self.geminiPrevState = "hidden"
        } else if frontmost?.bundleIdentifier == kGeminiBundleID || frontmost?.processIdentifier == app.processIdentifier {
            self.geminiPrevState = "front"
        } else {
            self.geminiPrevState = "behind"
        }

        if let w = mw, !isWindowFullScreen(w), let f = axFrame(w), isNormalUserFrame(f, screen: self.screenBounds) {
            self.savedNormalFrame = f
            saveUserWindowFrame(f, screen: self.screenBounds)
        }

        if let fm = frontmost,
           fm.bundleIdentifier != kGeminiBundleID,
           fm.processIdentifier != app.processIdentifier,
           !fm.isTerminated {
            self.prevNonGeminiApp = fm
            self.prevAppName = fm.localizedName ?? (fm.bundleIdentifier ?? "")
            saveLastNonGeminiApp(fm)
            let prevAXApp = AXUIElementCreateApplication(fm.processIdentifier)
            if let focusedObj = axAttr(prevAXApp, kAXFocusedUIElementAttribute) {
                self.prevFocusedEl = (focusedObj as! AXUIElement)
            }
        } else {
            let loaded = loadLastNonGeminiApp(geminiPID: app.processIdentifier)
            self.prevNonGeminiApp = loaded.app
            self.prevAppName = loaded.name
            if self.keepHidden || self.keepCornerActive {
                if let prev = loaded.app {
                    _ = restorePreviousNonGeminiApp(prev, geminiPID: app.processIdentifier)
                }
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
                    usleep(40_000)
                }
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
                    let fallbacks = ["com.google.antigravity", "com.apple.finder"]
                    for bid in fallbacks {
                        if let cand = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }),
                           restorePreviousNonGeminiApp(cand, geminiPID: app.processIdentifier) {
                            self.prevNonGeminiApp = cand
                            self.prevAppName = cand.localizedName ?? bid
                            usleep(30_000)
                            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != kGeminiBundleID {
                                break
                            }
                        }
                    }
                }
            }
        }

        startForegroundWatcher()
    }

    private func activateNonGeminiFallback() {
        let geminiPID = app.processIdentifier
        if let prev = prevNonGeminiApp,
           prev.bundleIdentifier != "com.apple.finder",
           restorePreviousNonGeminiApp(prev, geminiPID: geminiPID) {
            return
        }
        // Prefer real host IDE / regular visible app over windowless Finder when yielding focus away from Gemini
        let fallbacks = ["com.google.antigravity", "com.exafunction.windsurf", "com.todesktop.230313mzl4w4u92", "com.apple.finder"]
        for bid in fallbacks {
            if let cand = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }),
               restorePreviousNonGeminiApp(cand, geminiPID: geminiPID) {
                self.prevNonGeminiApp = cand
                self.prevAppName = cand.localizedName ?? bid
                if bid != "com.apple.finder" {
                    return
                }
            }
        }
        if let prev = prevNonGeminiApp {
            _ = restorePreviousNonGeminiApp(prev, geminiPID: geminiPID)
        }
    }

    private func startForegroundWatcher() {
        let timer = DispatchSource.makeTimerSource(queue: watcherQueue)
        timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.finished else { return }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
                self.fgSamples += 1
                self.consecutiveFgTicks += 1
                let nowTs = Date().timeIntervalSince1970
                if (self.keepHidden || self.keepCornerActive),
                   self.consecutiveFgTicks >= 2,
                   (nowTs - self.lastYieldTs) >= 0.20 {
                    self.lastYieldTs = nowTs
                    self.activateNonGeminiFallback()
                }
            } else {
                self.consecutiveFgTicks = 0
            }
        }
        self.watcherTimer = timer
        timer.resume()
    }

    func prepareForMenuInteraction() {
        let cornerPt = CGPoint(x: screenBounds.maxX - kCornerMarginPx, y: screenBounds.maxY - kCornerMarginPx)
        if app.isHidden {
            _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            _ = waitUntil(timeoutSec: 3.5, intervalMs: 20) { getMainWindow(self.axApp) != nil }
        }
        guard let mw0 = getMainWindow(axApp) else { return }
        let mw = exitFullScreenIfNeeded(mw0, axApp: axApp, screen: screenBounds)
        if !isWindowFullScreen(mw), let curFrame = axFrame(mw), isNormalUserFrame(curFrame, screen: screenBounds) {
            savedNormalFrame = curFrame
            saveUserWindowFrame(curFrame, screen: screenBounds)
        }
        _ = axSetPosition(mw, cornerPt)
        if axBool(mw, kAXMinimizedAttribute) == true {
            _ = AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            usleep(30_000)
            _ = axSetPosition(mw, cornerPt)
        }
        if !isWindowFullScreen(mw),
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
            if let prev = prevNonGeminiApp {
                _ = restorePreviousNonGeminiApp(prev, geminiPID: app.processIdentifier)
                usleep(30_000)
            }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
                for bid in ["com.google.antigravity", "com.apple.finder"] {
                    if let cand = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated }),
                       restorePreviousNonGeminiApp(cand, geminiPID: app.processIdentifier) {
                        prevNonGeminiApp = cand
                        prevAppName = cand.localizedName ?? bid
                        usleep(30_000)
                        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != kGeminiBundleID {
                            break
                        }
                    }
                }
            }
        }
        movedToCorner = true
    }

    @discardableResult
    func finish() -> GuardSummary {
        if let existing = cachedSummary {
            return existing
        }
        finished = true
        let t0 = Date()
        var steps: [String] = []

        cancelAllOpenMenus(axApp)

        if keepCornerActive {
            if let mw = getMainWindow(axApp) {
                let cornerPt = CGPoint(x: screenBounds.maxX - kCornerMarginPx, y: screenBounds.maxY - kCornerMarginPx)
                if !isWindowFullScreen(mw), let curFrame = axFrame(mw), isNormalUserFrame(curFrame, screen: screenBounds) {
                    savedNormalFrame = curFrame
                    saveUserWindowFrame(curFrame, screen: screenBounds)
                }
                _ = axSetPosition(mw, cornerPt)
                steps.append("park_corner")
            }
        } else if keepHidden {
            if AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success {
                steps.append("hide_gemini")
            }
            _ = waitUntil(timeoutSec: 0.15, intervalMs: 15) { self.app.isHidden }
        }

        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID ||
           NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            if let prev = prevNonGeminiApp, restorePreviousNonGeminiApp(prev, geminiPID: app.processIdentifier) {
                steps.append("reactivate_prev_app")
                if let focused = prevFocusedEl {
                    if AXUIElementSetAttributeValue(focused, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                        steps.append("restore_prev_focus")
                    }
                }
            }
        }

        watcherTimer?.cancel()
        watcherTimer = nil
        var samplesSnapshot = 0
        watcherQueue.sync {
            samplesSnapshot = self.fgSamples
        }
        let fgSec = (Double(samplesSnapshot) * 0.025 * 1000.0).rounded() / 1000.0
        let restoreElapsed = (Date().timeIntervalSince(t0) * 1000.0).rounded() / 1000.0

        let summary = GuardSummary(
            foregroundSec: fgSec,
            prevAppName: prevAppName,
            geminiPrevState: geminiPrevState,
            desktopRestored: true,
            restoreSteps: steps,
            restoreSec: restoreElapsed
        )
        cachedSummary = summary
        return summary
    }

    deinit {
        if !finished {
            _ = finish()
        }
    }
}

// MARK: - Gemini Window Helpers

func getGeminiApp() -> NSRunningApplication? {
    return NSRunningApplication.runningApplications(withBundleIdentifier: kGeminiBundleID).first
}

func ensureGeminiRunning() -> NSRunningApplication? {
    if let app = getGeminiApp() {
        return app
    }
    guard FileManager.default.fileExists(atPath: kGeminiAppPath) else { return nil }
    _ = runProcess("/usr/bin/open", ["-g", "-j", "-a", kGeminiAppPath])
    _ = waitUntil(timeoutSec: kAppLaunchTimeoutSec, intervalMs: 250) { getGeminiApp() != nil }
    usleep(800_000)
    return getGeminiApp()
}

func collectCandidateWindows(_ axApp: AXUIElement) -> [AXUIElement] {
    var windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
        if let obj = axAttr(axApp, attr), CFGetTypeID(obj) == AXUIElementGetTypeID() {
            let el = obj as! AXUIElement
            if !windows.contains(where: { CFEqual($0, el) }) {
                windows.append(el)
            }
        }
    }
    return windows
}

func getMainWindow(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = collectCandidateWindows(axApp)
    let candidates = windows.filter { w in
        let sub = axString(w, kAXSubroleAttribute)
        let id = axString(w, "AXIdentifier")
        if sub != "AXStandardWindow" || id == "open-panel" { return false }
        if let f = axFrame(w), f.height < kMainWindowMinHeight { return false }
        return true
    }
    if let main = candidates.first(where: {
        let t = axString($0, kAXTitleAttribute)
        return t == "Gemini" || t.hasPrefix("Gemini -") || t.hasPrefix("Gemini –")
    }) {
        return main
    }
    return candidates.first
}

func exitFullScreenIfNeeded(_ mw: AXUIElement, axApp: AXUIElement, screen: CGRect) -> AXUIElement {
    guard isWindowFullScreen(mw) else { return mw }
    _ = AXUIElementSetAttributeValue(mw, "AXFullScreen" as CFString, kCFBooleanFalse)
    _ = waitUntil(timeoutSec: 1.8, intervalMs: 50) {
        guard let w = getMainWindow(axApp) else { return false }
        return !isWindowFullScreen(w)
    }
    if let w = getMainWindow(axApp) {
        if !isWindowFullScreen(w), let f = axFrame(w), isNormalUserFrame(f, screen: screen) {
            saveUserWindowFrame(f, screen: screen)
        }
        return w
    }
    return mw
}

func waitMainWindow(_ axApp: AXUIElement, timeoutSec: Double = 1.2) -> AXUIElement? {
    if let mw = getMainWindow(axApp) { return mw }
    _ = waitUntil(timeoutSec: timeoutSec, intervalMs: 30) { getMainWindow(axApp) != nil }
    return getMainWindow(axApp)
}

func findModalSheetOrDialog(_ mw: AXUIElement, includePopover: Bool = true) -> AXUIElement? {
    func matchesRole(_ el: AXUIElement) -> Bool {
        let r = axString(el, kAXRoleAttribute)
        return r == "AXSheet" || r == "AXDialog" || (includePopover && r == "AXPopover")
    }
    let direct = axChildren(mw)
    for c in direct {
        if matchesRole(c) { return c }
    }
    for c in direct {
        if axString(c, kAXRoleAttribute) == "AXSplitGroup" { continue }
        for gc in axChildren(c) {
            if matchesRole(gc) { return gc }
        }
    }
    return nil
}

func collectNonHistoryMenus(_ el: AXUIElement, maxDepth: Int, depth: Int = 0, out: inout [AXUIElement]) {
    let role = axString(el, kAXRoleAttribute)
    if role == "AXMenu" {
        out.append(el)
        return
    }
    if depth >= maxDepth { return }
    if role == "AXOutline" || role == "AXTable" { return }
    if role == "AXRow" && axString(el, kAXSubroleAttribute) == "AXTableRow" { return }
    for c in axChildren(el) {
        collectNonHistoryMenus(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
    }
}

func collectAllOpenMenus(_ axApp: AXUIElement) -> [AXUIElement] {
    var menus: [AXUIElement] = []
    for child in axChildren(axApp) {
        if axString(child, kAXRoleAttribute) == "AXMenu" {
            menus.append(child)
        }
    }
    if let mw = getMainWindow(axApp) {
        let direct = axChildren(mw)
        for c in direct {
            let r = axString(c, kAXRoleAttribute)
            if r == "AXMenu" {
                menus.append(c)
            } else if r != "AXSplitGroup" {
                for gc in axChildren(c) where axString(gc, kAXRoleAttribute) == "AXMenu" {
                    menus.append(gc)
                }
            }
        }
        if let outline = findSidebarOutline(mw) {
            axFindAll(outline, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        }
        if let content = findContentContainer(mw) {
            collectNonHistoryMenus(content, maxDepth: 10, out: &menus)
        }
    }
    return menus
}

func cancelAllOpenMenus(_ axApp: AXUIElement, waitTimeoutSec: Double = 0.4) {
    let openMenus = collectAllOpenMenus(axApp)
    guard !openMenus.isEmpty else { return }
    for m in openMenus {
        _ = axCancel(m)
    }
    _ = waitUntil(timeoutSec: waitTimeoutSec, intervalMs: 25) {
        collectAllOpenMenus(axApp).isEmpty
    }
}

func getOpenPanel(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = collectCandidateWindows(axApp)
    return windows.first { axString($0, "AXIdentifier") == "open-panel" }
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber { return num.boolValue }
    return false
}

func isDisplayAsleep() -> Bool {
    return CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

func wakeDisplayIfAsleep() {
    guard !isScreenLocked(), isDisplayAsleep() else { return }
    _ = runProcess("/usr/bin/caffeinate", ["-u", "-t", "2"])
}

func mainWindowUnavailableError(_ fallback: String) -> String {
    if isScreenLocked() {
        return "\(fallback)（macOS 当前处于锁屏状态，WindowServer 不会向 AXUIElement 暴露主窗口；请解锁屏幕后重试）"
    }
    if isDisplayAsleep() {
        return "\(fallback)（macOS 显示器当前处于休眠/息屏状态，请唤醒屏幕后重试）"
    }
    return fallback
}

func ensureMainWindow(_ axApp: AXUIElement, app: NSRunningApplication, stealthCorner: Bool = true, allowNewChatFallback: Bool = false) -> AXUIElement? {
    let screen = mainDisplayQuartzBounds()
    let cornerPt = CGPoint(x: screen.maxX - kCornerMarginPx, y: screen.maxY - kCornerMarginPx)

    func parkIfStealth(_ mwIn: AXUIElement) -> AXUIElement {
        guard stealthCorner else { return mwIn }
        let mwReady = exitFullScreenIfNeeded(mwIn, axApp: axApp, screen: screen)
        if !isWindowFullScreen(mwReady), let f = axFrame(mwReady), isNormalUserFrame(f, screen: screen) {
            saveUserWindowFrame(f, screen: screen)
        }
        _ = axSetPosition(mwReady, cornerPt)
        return mwReady
    }

    if let mw = getMainWindow(axApp) {
        return parkIfStealth(mw)
    }
    if isScreenLocked() { return nil }
    if isDisplayAsleep() {
        wakeDisplayIfAsleep()
        let woke = waitUntil(timeoutSec: 2.0, intervalMs: 100) { getMainWindow(axApp) != nil }
        if woke, let mw = getMainWindow(axApp) {
            return parkIfStealth(mw)
        }
    }

    // macOS 15+ hides kAXWindowsAttribute while app.isHidden == true.
    // Unhide WITHOUT activate() and wait up to 3.5s, immediately snapping to bottom-right corner anchor.
    if app.isHidden {
        _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanFalse)
        let appeared = waitUntil(timeoutSec: 3.5, intervalMs: 20) { getMainWindow(axApp) != nil }
        if appeared, let mw = getMainWindow(axApp) {
            return parkIfStealth(mw)
        }
    }

    var created = false
    if let mb = axAttr(axApp, kAXMenuBarAttribute) {
        let openTitles = Set(["打开应用", "Open App", "Open Gemini"])
        if let openItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: { openTitles.contains(axString($0, kAXTitleAttribute)) }),
           axBool(openItem, kAXEnabledAttribute) != false {
            axPress(openItem)
            created = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 100) { getMainWindow(axApp) != nil }
        }
    }
    if !created && allowNewChatFallback {
        _ = runProcess("/usr/bin/open", ["-g", "googlegemini://newchat"])
        created = waitUntil(timeoutSec: 8.0, intervalMs: 120) { getMainWindow(axApp) != nil }
    }
    guard let mw = getMainWindow(axApp) else { return nil }
    return parkIfStealth(mw)
}

func dismissStaleDialogs(_ axApp: AXUIElement) {
    cancelAllOpenMenus(axApp, waitTimeoutSec: 0.4)
    if let panel = getOpenPanel(axApp) {
        if let cancelBtn = axFind(panel, maxDepth: 6, pred: { axString($0, "AXIdentifier") == "CancelButton" }) {
            axPress(cancelBtn)
            _ = waitUntil(timeoutSec: 1.5) { getOpenPanel(axApp) == nil }
        }
    }
    if let mw = getMainWindow(axApp),
       let sheet = findModalSheetOrDialog(mw, includePopover: false) {
        if let cancelBtn = axFind(sheet, maxDepth: 6, pred: {
            let id = axString($0, "AXIdentifier")
            let d = axString($0, kAXDescriptionAttribute)
            let t = axString($0, kAXTitleAttribute)
            return id == "action-button-2" || id == "tab_stop_取消" || id.lowercased() == "tab_stop_cancel" ||
                   d == "取消" || d == "Cancel" || t == "取消" || t == "Cancel"
        }) {
            axPress(cancelBtn)
        } else {
            axCancel(sheet)
        }
        _ = waitUntil(timeoutSec: 1.5, intervalMs: 40) {
            findModalSheetOrDialog(mw, includePopover: false) == nil
        }
    }
}

// MARK: - Split Panes, Composer & Folder UI Elements

func findSplitGroupChildren(_ mw: AXUIElement) -> [AXUIElement] {
    guard let split = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSplitGroup" }) else {
        return []
    }
    return axChildren(split)
}

func findSplitGroupPanes(_ mw: AXUIElement) -> [AXUIElement] {
    return findSplitGroupChildren(mw).filter { axString($0, kAXRoleAttribute) != "AXSplitter" }
}

func findSidebarContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes[0] }
    if let first = panes.first,
       axFind(first, maxDepth: 4, pred: {
           axString($0, kAXRoleAttribute) == "AXOutline" || axString($0, "AXIdentifier") == "sidebar_toggle"
       }) != nil {
        return first
    }
    return nil
}

func findContentContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes.last }
    if let only = panes.first,
       axFind(only, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) == nil {
        return only
    }
    return nil
}

func findComposerTextArea(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 20 : 14
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXTextArea" else { return false }
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        return desc.contains("描述任务") || desc.contains("分配任务") || desc.contains("接下来做什么") || desc.contains("问问") ||
               desc.contains("Assign") || desc.contains("Describe") || desc.contains("Ask") || desc.lowercased().contains("what's next") ||
               help.contains("Gemini") || !desc.isEmpty
    }) ?? axFind(root, maxDepth: depth, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" })
}

func findFolderButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 15 : 12
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        return d == "文件夹" || d == "Folders" || d == "Folder"
    })
}

func hasRemoveFolderButton(_ mw: AXUIElement) -> Bool {
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 15 : 12
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let h = axString(el, kAXHelpAttribute)
        let d = axString(el, kAXDescriptionAttribute)
        return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
    }) != nil
}

func hasExactFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    guard hasRemoveFolderButton(mw) else { return false }
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 15 : 12
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return d == expectedName && h == expectedName
    }) != nil
}

func hasSelectedFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 15 : 12
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return (d == expectedName && h == expectedName) || h == "移除此选择" || h == "Remove this selection"
    }) != nil
}

func isInTaskMode(_ mw: AXUIElement) -> Bool {
    if findFolderButton(mw) != nil { return true }
    if hasRemoveFolderButton(mw) { return true }
    if let ta = findComposerTextArea(mw) {
        let d = axString(ta, kAXDescriptionAttribute)
        if d.contains("描述任务") || d.contains("分配任务") ||
           d.lowercased().contains("assign") || d.lowercased().contains("describe a task") {
            return true
        }
    }
    let root = findContentContainer(mw) ?? mw
    let depth = (root === mw) ? 15 : 12
    if let btn = axFind(root, maxDepth: depth, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
        let h = axString(btn, kAXHelpAttribute)
        if h.contains("切换到对话") || h.lowercased().contains("switch to chat") {
            return true
        }
    }
    return false
}

// MARK: - Sidebar & Overlay Scrollbar Engine

struct SidebarConvItem {
    var id: String
    var desc: String
    var element: AXUIElement
}

func findSidebarOutline(_ mw: AXUIElement) -> AXUIElement? {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 6 : 4
    return axFind(root, maxDepth: depthLimit, pred: { axString($0, kAXRoleAttribute) == "AXOutline" })
}

func listSidebarConversations(_ mw: AXUIElement) -> [SidebarConvItem] {
    let scanRoot: AXUIElement
    let depthLimit: Int
    if let outline = findSidebarOutline(mw) {
        scanRoot = outline
        depthLimit = 4
    } else {
        let side = findSidebarContainer(mw) ?? mw
        scanRoot = side
        depthLimit = (side === mw) ? 12 : 8
    }
    var buttons: [AXUIElement] = []
    axFindAll(scanRoot, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }, out: &buttons)
    return buttons.map { btn in
        SidebarConvItem(
            id: axString(btn, "AXIdentifier"),
            desc: axString(btn, kAXDescriptionAttribute),
            element: btn
        )
    }
}

func findSidebarConversationById(_ mw: AXUIElement, convId: String) -> SidebarConvItem? {
    let scanRoot: AXUIElement
    let depthLimit: Int
    if let outline = findSidebarOutline(mw) {
        scanRoot = outline
        depthLimit = 4
    } else {
        let side = findSidebarContainer(mw) ?? mw
        scanRoot = side
        depthLimit = (side === mw) ? 12 : 8
    }
    guard let btn = axFind(scanRoot, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier") == convId
    }) else {
        return nil
    }
    return SidebarConvItem(
        id: convId,
        desc: axString(btn, kAXDescriptionAttribute),
        element: btn
    )
}

func hasAnySidebarConversation(_ mw: AXUIElement) -> Bool {
    let scanRoot: AXUIElement
    let depthLimit: Int
    if let outline = findSidebarOutline(mw) {
        scanRoot = outline
        depthLimit = 4
    } else {
        let side = findSidebarContainer(mw) ?? mw
        scanRoot = side
        depthLimit = (side === mw) ? 12 : 8
    }
    return axFind(scanRoot, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }) != nil
}

func isSidebarExpanded(_ mw: AXUIElement) -> Bool {
    if axFind(mw, maxDepth: 8, pred: { axString($0, "AXIdentifier") == "sidebar_header_search" }) != nil {
        return true
    }
    if let outline = axFind(mw, maxDepth: 10, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) {
        if let f = axFrame(outline) {
            return f.width >= 60
        }
        return true
    }
    return false
}

func ensureSidebarVisible(_ axApp: AXUIElement) -> Bool {
    // 1. Wait up to 1.2s for SwiftUI main window & AX tree hydration after unhide/transition before ever touching sidebar_toggle
    _ = waitUntil(timeoutSec: 1.2, intervalMs: 40) {
        guard let w = getMainWindow(axApp) else { return false }
        return isSidebarExpanded(w) || hasAnySidebarConversation(w)
    }
    guard let mw = waitMainWindow(axApp, timeoutSec: 1.2) else { return false }

    // 2. Only press sidebar_toggle when sidebar is genuinely collapsed (NEVER close an already-open sidebar!)
    if !isSidebarExpanded(mw) {
        if let toggle = axFind(mw, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "sidebar_toggle" }) {
            _ = axPress(toggle)
            _ = waitUntil(timeoutSec: kSidebarToggleTimeoutSec, intervalMs: 60) {
                guard let w = getMainWindow(axApp) else { return false }
                return isSidebarExpanded(w) || hasAnySidebarConversation(w)
            }
        }
    }

    guard let mw2 = waitMainWindow(axApp, timeoutSec: 1.0), isSidebarExpanded(mw2) else {
        return false
    }

    // 3. Ensure "全部" / "All" section is expanded if collapsed, and wait up to 1.0s for rows to hydrate
    if let side = findSidebarContainer(mw2),
       let allBtn = axFind(side, maxDepth: 6, pred: { el in
           guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
           let d = axString(el, kAXDescriptionAttribute)
           let v = axString(el, kAXValueAttribute)
           return (d == "全部" || d == "All") && (v == "已收起" || v.lowercased() == "collapsed")
       }) {
        _ = axPress(allBtn)
    }

    if hasAnySidebarConversation(mw2) {
        return true
    }
    _ = waitUntil(timeoutSec: 1.0, intervalMs: 50) {
        guard let w = getMainWindow(axApp) else { return false }
        return hasAnySidebarConversation(w)
    }
    return waitMainWindow(axApp, timeoutSec: 0.8).map { isSidebarExpanded($0) } ?? false
}

func isSidebarItemNeedsAttention(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    return desc.contains("需要注意") || lower.contains("needs attention")
}

func isSidebarItemBusy(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    if desc.contains("进行中") || desc.contains("正在") { return true }
    if lower.contains("in progress") || lower.contains("running") { return true }
    return false
}

func isSidebarItemBusyOrNeedsAttention(_ desc: String) -> Bool {
    return isSidebarItemBusy(desc) || isSidebarItemNeedsAttention(desc)
}

func isSidebarDescPinned(_ desc: String) -> Bool {
    let trimmed = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return false }
    if trimmed.contains("📌") || trimmed.contains("已固定") || trimmed.contains("已置顶") {
        return true
    }
    let lower = trimmed.lowercased()
    let suffixes = [", pinned", "，pinned", " (pinned)", "（pinned）", " - pinned", " · pinned"]
    if lower == "pinned" || suffixes.contains(where: { lower.hasSuffix($0) }) {
        return true
    }
    return false
}

func findHostSidebarRow(_ btn: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = btn
    for _ in 0..<4 {
        guard let parent = cur.flatMap({ axParent($0) }) else { break }
        let role = axString(parent, kAXRoleAttribute)
        if role == "AXRow" { return parent }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        cur = parent
    }
    return nil
}

func isSidebarConvPinned(_ item: SidebarConvItem) -> Bool {
    if isSidebarDescPinned(item.desc) { return true }
    if let row = findHostSidebarRow(item.element) {
        let foundPinChild = axFind(row, maxDepth: 3, pred: { el in
            if CFEqual(el, item.element) { return false }
            let all = "\(axString(el, "AXIdentifier")) \(axString(el, kAXDescriptionAttribute)) \(axString(el, kAXHelpAttribute))".lowercased()
            return all.contains("取消固定") || all.contains("取消置顶") || all.contains("unpin") || all.contains("sidebar.pin.pinned")
        })
        if foundPinChild != nil { return true }
    }
    return false
}

func selectNewConversationCandidate(
    beforeIds: Set<String>,
    excludedIds: Set<String>,
    candidates: [(id: String, desc: String)]
) -> String? {
    for cand in candidates {
        if beforeIds.contains(cand.id) { continue }
        if excludedIds.contains(cand.id) { continue }
        if isSidebarDescPinned(cand.desc) { continue }
        return cand.id
    }
    return nil
}

func isElementOrRowSelected(_ btn: AXUIElement) -> (btnSelected: Bool, btnValueSelected: Bool, parentRowSelected: Bool) {
    let btnSel = (axBool(btn, kAXSelectedAttribute) == true)
    let valSel = (axBool(btn, kAXValueAttribute) == true) || (axString(btn, kAXValueAttribute) == "1")
    var rowSel = false
    var cur: AXUIElement? = btn
    for _ in 0..<3 {
        guard let parent = cur.flatMap({ axParent($0) }) else { break }
        let role = axString(parent, kAXRoleAttribute)
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if axBool(parent, kAXSelectedAttribute) == true {
                rowSel = true
                break
            }
        }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        cur = parent
    }
    return (btnSel, valSel, rowSel)
}

func findSidebarScrollArea(_ mw: AXUIElement) -> AXUIElement? {
    if let sidebar = findSidebarContainer(mw) {
        if let area = axFind(sidebar, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXScrollArea" }) {
            return area
        }
    }
    return axFind(mw, maxDepth: 14, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXScrollArea" else { return false }
        return axFind(el, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) != nil
    })
}

func findSidebarVerticalScrollBar(_ mw: AXUIElement) -> AXUIElement? {
    guard let area = findSidebarScrollArea(mw) else { return nil }
    if let obj = axAttr(area, kAXVerticalScrollBarAttribute) {
        return (obj as! AXUIElement)
    }
    if let orient = axFind(area, maxDepth: 3, pred: { el in
        axString(el, kAXRoleAttribute) == "AXScrollBar" &&
        axString(el, kAXOrientationAttribute) == "AXVerticalOrientation"
    }) {
        return orient
    }
    // SwiftUI AXScrollBar often omits AXOrientationAttribute; accept direct vertical-like AXScrollBar
    return axFind(area, maxDepth: 2, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXScrollBar" else { return false }
        let o = axString(el, kAXOrientationAttribute)
        return o.isEmpty || o != "AXHorizontalOrientation"
    })
}

func readSidebarScrollPos(_ mw: AXUIElement) -> Double? {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return nil }
    return axDouble(sb, kAXValueAttribute)
}

@discardableResult
func setSidebarScrollPos(_ mw: AXUIElement, value: Double) -> Bool {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return false }
    let clamped = min(1.0, max(0.0, value))
    return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped) as CFTypeRef) == .success
}

func scrollSidebarToTop(_ axApp: AXUIElement) {
    guard let mw = getMainWindow(axApp) else { return }
    if let pos = readSidebarScrollPos(mw), pos > 0.01 {
        if setSidebarScrollPos(mw, value: 0.0) {
            usleep(80_000)
            return
        }
    }
    if let area = findSidebarScrollArea(mw) {
        var prevFirst = listSidebarConversations(mw).first?.id ?? ""
        for _ in 0..<6 {
            _ = AXUIElementPerformAction(area, "AXScrollUpByPage" as CFString)
            usleep(60_000)
            guard let wNow = getMainWindow(axApp) else { break }
            let curFirst = listSidebarConversations(wNow).first?.id ?? ""
            if curFirst == prevFirst { break }
            prevFirst = curFirst
        }
    }
}

struct SidebarScrollSearchResult {
    var item: SidebarConvItem?
    var scrolled: Bool
    var scrollBefore: Double?
}

/// Dynamic overlapping page scroll for idle cleanup (`delete-conv`) and legacy `continue-conv`.
/// Scrolls from top down using overlapping visible rows (`items[count - 2]`) so >150-row sidebars never skip items.
func scrollSidebarViaOutlineOrPage(_ axApp: AXUIElement, convId: String, scrollBefore: Double?) -> SidebarScrollSearchResult {
    var didScroll = false
    guard let mw0 = getMainWindow(axApp), let area0 = findSidebarScrollArea(mw0) else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: scrollBefore)
    }

    if let pos = scrollBefore, pos > 0.01 {
        scrollSidebarToTop(axApp)
        didScroll = true
    }

    var staleRounds = 0
    var lastSig = ""
    let maxPages = max(kSidebarOverlayMaxPages, 35)
    for _ in 0..<maxPages {
        guard let wNow = getMainWindow(axApp) else { break }
        if let found = findSidebarConversationById(wNow, convId: convId) {
            _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
            return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
        }
        let items = listSidebarConversations(wNow)
        let sig = (items.first?.id ?? "") + "|" + (items.last?.id ?? "") + "|\(items.count)"
        if sig == lastSig {
            staleRounds += 1
            if staleRounds >= 2 { break }
        } else {
            staleRounds = 0
            lastSig = sig
        }
        // Step with >=2-row overlap by scrolling to the 2nd-to-last visible item first, then page down fallback
        let areaNow = findSidebarScrollArea(wNow) ?? area0
        var advanced = false
        if items.count >= 3 && staleRounds == 0 {
            let anchor = items[items.count - 2]
            if AXUIElementPerformAction(anchor.element, "AXScrollToVisible" as CFString) == .success {
                advanced = true
            }
        }
        if !advanced || staleRounds > 0 {
            let downErr = AXUIElementPerformAction(areaNow, "AXScrollDownByPage" as CFString)
            if downErr != .success, let lastItem = items.last {
                _ = AXUIElementPerformAction(lastItem.element, "AXScrollToVisible" as CFString)
            }
        }
        didScroll = true
        usleep(kSidebarScrollSettleUs)
    }

    if let wFinal = getMainWindow(axApp), let found = findSidebarConversationById(wFinal, convId: convId) {
        _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
        return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
    }
    return SidebarScrollSearchResult(item: nil, scrolled: didScroll, scrollBefore: scrollBefore)
}

func findSidebarConversationWithScroll(_ axApp: AXUIElement, convId: String) -> SidebarScrollSearchResult {
    guard let mw = getMainWindow(axApp) else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
    }
    let scrollBefore = readSidebarScrollPos(mw)
    if let direct = findSidebarConversationById(mw, convId: convId) {
        return SidebarScrollSearchResult(item: direct, scrolled: false, scrollBefore: scrollBefore)
    }

    // Prefer dynamic overlapping row/page walk (eliminates fixed 0.08 step blind-spots)
    let pageRes = scrollSidebarViaOutlineOrPage(axApp, convId: convId, scrollBefore: scrollBefore)
    if pageRes.item != nil {
        return pageRes
    }

    // Final scrollbar dynamic step fallback if AXScrollArea actions had no effect
    if scrollBefore != nil, let wCur = getMainWindow(axApp) {
        let visCount = max(4, listSidebarConversations(wCur).count)
        let dynStep = min(0.05, max(0.018, Double(max(2, visCount - 2)) / 240.0))
        var pos = 0.0
        var didScroll = pageRes.scrolled
        var steps = 0
        while pos <= 1.0 && steps < 60 {
            guard let wNow = getMainWindow(axApp) else { break }
            if !setSidebarScrollPos(wNow, value: min(1.0, pos)) { break }
            didScroll = true
            steps += 1
            usleep(kSidebarScrollSettleUs)
            if let wAfter = getMainWindow(axApp), let found = findSidebarConversationById(wAfter, convId: convId) {
                _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
                return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
            }
            if pos >= 1.0 { break }
            pos = min(1.0, pos + dynStep)
        }
        return SidebarScrollSearchResult(item: nil, scrolled: didScroll, scrollBefore: scrollBefore)
    }
    return pageRes
}

func restoreSidebarScrollPosition(_ axApp: AXUIElement, scrollBefore: Double?, didScroll: Bool) -> Double? {
    guard let mw = getMainWindow(axApp) else { return nil }
    if didScroll, let orig = scrollBefore {
        _ = setSidebarScrollPos(mw, value: orig)
        usleep(kSidebarScrollRestoreUs)
        if let wAfter = getMainWindow(axApp) {
            return readSidebarScrollPos(wAfter)
        }
    }
    return readSidebarScrollPos(mw)
}

// MARK: - Content Text & Mount Checks

func collectNonSidebarTexts(_ el: AXUIElement, maxDepth: Int = 16, depth: Int = 0, out: inout [String]) {
    if depth > maxDepth { return }
    let role = axString(el, kAXRoleAttribute)
    if role == "AXOutline" { return }
    if role == "AXHeading" || role == "AXStaticText" {
        let d = axString(el, kAXDescriptionAttribute)
        let v = axString(el, kAXValueAttribute)
        if !d.isEmpty { out.append(d) }
        if !v.isEmpty && v != d { out.append(v) }
    }
    for c in axChildren(el) {
        collectNonSidebarTexts(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
    }
}

func conversationMatchesMountOrProject(_ mw: AXUIElement, convId: String = "", projectCanonical: String, mountCanonical: String) -> Bool {
    let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
    let projBase = URL(fileURLWithPath: projectCanonical).lastPathComponent
    let exactChipOk = hasExactFolderChip(mw, expectedName: projBase) || hasExactFolderChip(mw, expectedName: mountBase)
    let anyChipOk = exactChipOk || hasRemoveFolderButton(mw)
    if !anyChipOk { return false }

    // Primary check (immune to SwiftUI virtualized top prompt unloading in long sessions):
    // Exact folder chip mounted AND target conv_id verified selected in sidebar.
    if exactChipOk && !convId.isEmpty {
        if let item = findSidebarConversationById(mw, convId: convId) {
            let sel = isElementOrRowSelected(item.element)
            if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
                return true
            }
        }
        let winTitle = axString(mw, kAXTitleAttribute)
        if !winTitle.isEmpty && (winTitle.hasPrefix("Gemini - ") || winTitle.hasPrefix("Gemini – ")) {
            return true
        }
    }
    if exactChipOk && convId.isEmpty {
        return true
    }

    // Secondary bonus check via visible content text markers
    let contentRoot = findContentContainer(mw) ?? mw
    var texts: [String] = []
    collectNonSidebarTexts(contentRoot, maxDepth: 16, out: &texts)
    let joined = texts.joined(separator: "\n")
    let markers = [
        ".gemini-task/",
        projectCanonical,
        mountCanonical,
        "项目工作目录是 ",
        "工作目录 ",
    ]
    if markers.contains(where: { joined.contains($0) }) {
        return true
    }
    if !convId.isEmpty, let item = findSidebarConversationById(mw, convId: convId) {
        let sel = isElementOrRowSelected(item.element)
        return sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
    }
    return false
}

func isStopActionButton(_ el: AXUIElement) -> Bool {
    if axString(el, "AXIdentifier") == "stop_button" { return true }
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    let d = axString(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    let t = axString(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    let dl = d.lowercased()
    let tl = t.lowercased()
    return d == "停止" || t == "停止" || dl == "stop" || tl == "stop" ||
           d.hasPrefix("停止回答") || d.hasPrefix("停止生成") || d.hasPrefix("停止任务") ||
           t.hasPrefix("停止回答") || t.hasPrefix("停止生成") || t.hasPrefix("停止任务") ||
           dl.hasPrefix("stop ") || tl.hasPrefix("stop ")
}

// MARK: - Full-Auto Tool Confirmation Engine (D1: Allow in this chat > Allow once > Allow; Deny on cancel)

enum ConfirmationButtonKind: String {
    case allowInChat = "allow_in_chat"
    case allowOnce = "allow_once"
    case allow = "allow"
    case deny = "deny"

    var allowPriority: Int {
        switch self {
        case .allowInChat: return 3
        case .allowOnce: return 2
        case .allow: return 1
        case .deny: return 0
        }
    }
}

func normalizeButtonLabel(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return "" }
    if s.lowercased().hasPrefix("tab_stop_") {
        s = String(s.dropFirst("tab_stop_".count))
    }
    let badges = [
        "(⌥⌘↩)", "（⌥⌘↩）", "⌥⌘↩",
        "(⇧⌘↩)", "（⇧⌘↩）", "⇧⌘↩",
        "(⌃⌘↩)", "（⌃⌘↩）", "⌃⌘↩",
        "(⌘↩)", "（⌘↩）", "⌘↩",
        "(↩)", "（↩）", "↩",
        "(⎋)", "（⎋）", "⎋",
        "(Esc)", "（Esc）", "(ESC)", "（ESC）",
    ]
    for b in badges {
        s = s.replacingOccurrences(of: b, with: " ")
    }
    // Strip trailing "Esc" / "ESC" token (e.g. "不允许 Esc", "拒绝, Esc", "Don't allow Esc")
    if let rx = try? NSRegularExpression(pattern: #"(?:[\s,，]+esc)$"#, options: [.caseInsensitive]) {
        let range = NSRange(s.startIndex..., in: s)
        s = rx.stringByReplacingMatches(in: s, range: range, withTemplate: "")
    }
    let trimSet = CharacterSet(charactersIn: " \t\n\r,，()（）[]【】")
    return s.trimmingCharacters(in: trimSet)
}

func extractButtonTextCandidates(_ el: AXUIElement) -> [String] {
    var cands: [String] = []
    let id = axString(el, "AXIdentifier")
    let title = axString(el, kAXTitleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    if !title.isEmpty { cands.append(title) }
    if !desc.isEmpty && desc != title { cands.append(desc) }
    if !id.isEmpty { cands.append(id) }
    if title.isEmpty && desc.isEmpty {
        var staticTexts: [AXUIElement] = []
        axFindAll(el, maxDepth: 2, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &staticTexts)
        for st in staticTexts {
            for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                let txt = axString(st, attr)
                if !txt.isEmpty { cands.append(txt) }
            }
        }
    }
    return cands
}

func classifyConfirmationButton(id: String, title: String, desc: String, extraTexts: [String] = []) -> (kind: ConfirmationButtonKind, label: String)? {
    let rawList = [title, desc, id] + extraTexts
    let normalizedList = rawList.map { normalizeButtonLabel($0) }.filter { !$0.isEmpty }
    if normalizedList.isEmpty { return nil }

    let denyExact: Set<String> = [
        "拒绝", "不允许", "不接受", "deny", "don't allow", "don’t allow", "do not allow", "reject", "decline",
    ]
    let allowInChatExact: Set<String> = [
        "在此对话中允许", "在此聊天中允许", "本对话中允许", "始终在此对话中允许",
        "allow in this chat", "allow for this chat", "always allow in this chat", "allow in chat",
    ]
    let allowOnceExact: Set<String> = [
        "允许一次", "仅允许一次", "本次允许", "allow once", "allow this time", "allow one time",
    ]
    let allowExact: Set<String> = [
        "允许", "同意", "allow", "approve",
    ]

    // CRITICAL: Check DENY first so "不允许" NEVER gets misclassified as "允许"!
    for norm in normalizedList {
        if denyExact.contains(norm) || denyExact.contains(norm.lowercased()) {
            return (.deny, norm)
        }
    }
    for norm in normalizedList {
        if allowInChatExact.contains(norm) || allowInChatExact.contains(norm.lowercased()) {
            return (.allowInChat, norm)
        }
    }
    for norm in normalizedList {
        if allowOnceExact.contains(norm) || allowOnceExact.contains(norm.lowercased()) {
            return (.allowOnce, norm)
        }
    }
    for norm in normalizedList {
        if allowExact.contains(norm) || allowExact.contains(norm.lowercased()) {
            return (.allow, norm)
        }
    }
    return nil
}

func pickCardActionButton(
    buttons: [(kind: ConfirmationButtonKind, label: String, index: Int)],
    action: String
) -> (kind: ConfirmationButtonKind, label: String, index: Int)? {
    if action == "deny" {
        return buttons.first(where: { $0.kind == .deny })
    }
    return buttons
        .filter { $0.kind.allowPriority > 0 }
        .max(by: { lhs, rhs in
            if lhs.kind.allowPriority != rhs.kind.allowPriority {
                return lhs.kind.allowPriority < rhs.kind.allowPriority
            }
            return lhs.index > rhs.index
        })
}

struct ConfirmationCardInfo {
    var container: AXUIElement
    var allowButtons: [(el: AXUIElement, kind: ConfirmationButtonKind, label: String, order: Int)]
    var denyButtons: [(el: AXUIElement, label: String, order: Int)]
    var sortY: Double
    var orderIndex: Int
}

func isSheetCancelButton(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    let normVals = extractButtonTextCandidates(el).map { normalizeButtonLabel($0).lowercased() }
    return !Set(normVals).isDisjoint(with: ["取消", "cancel"])
}

func findConfirmationCards(_ window: AXUIElement) -> [ConfirmationCardInfo] {
    var roots: [AXUIElement] = [findContentContainer(window) ?? window]
    var sheets: [AXUIElement] = []
    axFindAll(window, maxDepth: 4, pred: {
        let r = axString($0, kAXRoleAttribute)
        return r == "AXSheet" || r == "AXDialog"
    }, out: &sheets)
    for sh in sheets {
        if !roots.contains(where: { CFEqual($0, sh) }) {
            roots.append(sh)
        }
    }

    var allBtns: [AXUIElement] = []
    for r in roots {
        let depth = (r === window) ? 20 : 16
        axFindAll(r, maxDepth: depth, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            if axBool(el, kAXEnabledAttribute) == false { return false }
            return true
        }, out: &allBtns)
    }

    struct TaggedBtn {
        var el: AXUIElement
        var kind: ConfirmationButtonKind
        var label: String
        var order: Int
    }
    var tagged: [TaggedBtn] = []
    for (idx, btn) in allBtns.enumerated() {
        let extras = extractButtonTextCandidates(btn)
        if let cls = classifyConfirmationButton(
            id: axString(btn, "AXIdentifier"),
            title: axString(btn, kAXTitleAttribute),
            desc: axString(btn, kAXDescriptionAttribute),
            extraTexts: extras
        ) {
            tagged.append(TaggedBtn(el: btn, kind: cls.kind, label: cls.label, order: idx))
        }
    }
    if tagged.isEmpty { return [] }

    // Group into smallest enclosing container (1..5 parent hops) holding both an Allow-family button and a Deny button
    var cards: [ConfirmationCardInfo] = []
    for tb in tagged where tb.kind.allowPriority > 0 {
        var cur: AXUIElement? = tb.el
        var matchedContainer: AXUIElement? = nil
        for _ in 0..<5 {
            guard let parent = cur.flatMap({ axParent($0) }), !CFEqual(parent, window) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXGroup" || role == "AXSheet" || role == "AXDialog" || role == "AXCell" || role == "AXRow" {
                var innerBtns: [AXUIElement] = []
                axFindAll(parent, maxDepth: 5, pred: {
                    axString($0, kAXRoleAttribute) == "AXButton" && axBool($0, kAXEnabledAttribute) != false
                }, out: &innerBtns)
                var hasAllow = false
                var hasDeny = false
                for ib in innerBtns {
                    let extras = extractButtonTextCandidates(ib)
                    if let c = classifyConfirmationButton(
                        id: axString(ib, "AXIdentifier"),
                        title: axString(ib, kAXTitleAttribute),
                        desc: axString(ib, kAXDescriptionAttribute),
                        extraTexts: extras
                    ) {
                        if c.kind.allowPriority > 0 { hasAllow = true }
                        if c.kind == .deny { hasDeny = true }
                    } else if (role == "AXSheet" || role == "AXDialog") && isSheetCancelButton(ib) {
                        hasDeny = true
                    }
                }
                if hasAllow && hasDeny {
                    matchedContainer = parent
                    break
                }
            }
            cur = parent
        }
        guard let container = matchedContainer else { continue }
        if cards.contains(where: { CFEqual($0.container, container) }) { continue }

        var innerBtns: [AXUIElement] = []
        axFindAll(container, maxDepth: 5, pred: {
            axString($0, kAXRoleAttribute) == "AXButton" && axBool($0, kAXEnabledAttribute) != false
        }, out: &innerBtns)
        var allows: [(el: AXUIElement, kind: ConfirmationButtonKind, label: String, order: Int)] = []
        var denies: [(el: AXUIElement, label: String, order: Int)] = []
        var maxY: Double = 0.0
        for (i, ib) in innerBtns.enumerated() {
            if let f = axFrame(ib) { maxY = max(maxY, Double(f.midY)) }
            let extras = extractButtonTextCandidates(ib)
            if let c = classifyConfirmationButton(
                id: axString(ib, "AXIdentifier"),
                title: axString(ib, kAXTitleAttribute),
                desc: axString(ib, kAXDescriptionAttribute),
                extraTexts: extras
            ) {
                if c.kind.allowPriority > 0 {
                    allows.append((ib, c.kind, c.label, i))
                } else {
                    denies.append((ib, c.label, i))
                }
            } else if isSheetCancelButton(ib) {
                denies.append((ib, normalizeButtonLabel(axString(ib, kAXTitleAttribute).isEmpty ? axString(ib, kAXDescriptionAttribute) : axString(ib, kAXTitleAttribute)), i))
            }
        }
        if !allows.isEmpty && !denies.isEmpty {
            cards.append(ConfirmationCardInfo(
                container: container,
                allowButtons: allows,
                denyButtons: denies,
                sortY: maxY,
                orderIndex: tb.order
            ))
        }
    }

    // Sort descending by screen Y (bottom-most / latest confirmation card first), tie-break by latest tree order
    cards.sort { lhs, rhs in
        if abs(lhs.sortY - rhs.sortY) > 2.0 {
            return lhs.sortY > rhs.sortY
        }
        return lhs.orderIndex > rhs.orderIndex
    }
    return cards
}

func allowToolConfirmation(_ window: AXUIElement) -> String? {
    let cards = findConfirmationCards(window)
    guard let latest = cards.first else { return nil }
    let flat = latest.allowButtons.enumerated().map { (idx, b) in (kind: b.kind, label: b.label, index: idx) }
    guard let picked = pickCardActionButton(buttons: flat, action: "allow") else { return nil }
    let targetEl = latest.allowButtons[picked.index].el
    guard axPress(targetEl) == .success else { return nil }
    _ = waitUntil(timeoutSec: 0.25, intervalMs: 40) {
        if axBool(targetEl, kAXEnabledAttribute) == false { return true }
        return findConfirmationCards(window).count < cards.count
    }
    return picked.label
}

func denyToolConfirmation(_ window: AXUIElement) -> String? {
    let cards = findConfirmationCards(window)
    guard let latest = cards.first, let denyTarget = latest.denyButtons.first else { return nil }
    guard axPress(denyTarget.el) == .success else { return nil }
    _ = waitUntil(timeoutSec: 0.35, intervalMs: 40) {
        if axBool(denyTarget.el, kAXEnabledAttribute) == false { return true }
        return findConfirmationCards(window).count < cards.count
    }
    return denyTarget.label
}

func isConversationIdleAndReady(_ mw: AXUIElement) -> Bool {
    let contentRoot = findContentContainer(mw) ?? mw
    let depth = (contentRoot === mw) ? 18 : 14
    if axFind(contentRoot, maxDepth: depth, pred: isStopActionButton) != nil {
        return false
    }
    if !findConfirmationCards(mw).isEmpty {
        return false
    }
    if findBackupLimitContinueButton(mw) != nil {
        return false
    }
    guard let ta = findComposerTextArea(mw) else { return false }
    if let enabled = axBool(ta, kAXEnabledAttribute), !enabled {
        return false
    }
    return true
}

// MARK: - Triple Blank New Task Draft Gate & Start New Task (D3)

func evaluateBlankDraftGate(
    selectedConvIds: [String],
    hasStopButton: Bool,
    hasConfirmationCard: Bool,
    hasTurnScrubber: Bool,
    hasFeedbackToolbar: Bool,
    hasWaitingForInput: Bool,
    hasPopulatedHistoryRow: Bool,
    composerExists: Bool,
    composerTrimmedValue: String
) -> (ok: Bool, reason: String) {
    if !selectedConvIds.isEmpty {
        return (false, "sidebar_selected:\(selectedConvIds.joined(separator: ","))")
    }
    if hasStopButton {
        return (false, "active_stop_button_present")
    }
    if hasConfirmationCard {
        return (false, "confirmation_card_present")
    }
    if hasTurnScrubber {
        return (false, "existing_turn_scrubber_present")
    }
    if hasFeedbackToolbar {
        return (false, "existing_response_toolbar_present")
    }
    if hasWaitingForInput {
        return (false, "waiting_for_input_present")
    }
    if hasPopulatedHistoryRow {
        return (false, "existing_history_row_present")
    }
    if !composerExists {
        return (false, "composer_missing")
    }
    if !composerTrimmedValue.isEmpty {
        return (false, "composer_not_empty(len=\(composerTrimmedValue.count))")
    }
    return (true, "ok")
}

func isBlankNewTaskDraft(_ mw: AXUIElement) -> (ok: Bool, reason: String) {
    // Assertion 1: 0 sidebar conversations selected
    var selectedIds: [String] = []
    for item in listSidebarConversations(mw) {
        let sel = isElementOrRowSelected(item.element)
        if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
            selectedIds.append(item.id)
        }
    }
    if selectedIds.isEmpty, let sidebar = findSidebarContainer(mw),
       let outline = axFind(sidebar, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }),
       let selRows = axAttr(outline, kAXSelectedRowsAttribute) as? [AXUIElement] {
        for row in selRows {
            if let btn = axFind(row, maxDepth: 4, pred: {
                axString($0, kAXRoleAttribute) == "AXButton" && axString($0, "AXIdentifier").hasPrefix("sidebar.conversation.")
            }) {
                selectedIds.append(axString(btn, "AXIdentifier"))
            }
        }
    }

    // Assertion 2: 0 active/history elements in content pane
    let contentRoot = findContentContainer(mw) ?? mw
    let depth = (contentRoot === mw) ? 18 : 14
    let hasStop = axFind(contentRoot, maxDepth: depth, pred: isStopActionButton) != nil
    let hasCard = !findConfirmationCards(mw).isEmpty
    let hasScrubber = axFind(contentRoot, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "chat.turnNavigationScrubber" }) != nil
    let feedbackIds: Set<String> = ["thumb-up-unselected", "thumb-down-unselected", "copy-button", "cua_artifact_open_button"]
    let hasFeedback = axFind(contentRoot, maxDepth: depth, pred: { feedbackIds.contains(axString($0, "AXIdentifier")) }) != nil
    let hasWaiting = axFind(contentRoot, maxDepth: depth, pred: { el in
        let r = axString(el, kAXRoleAttribute)
        guard r == "AXStaticText" || r == "AXHeading" else { return false }
        let txt = (axString(el, kAXValueAttribute) + " " + axString(el, kAXDescriptionAttribute)).lowercased()
        return txt.contains("正在等待输入") || txt.contains("waiting for input")
    }) != nil

    var tableRows: [AXUIElement] = []
    axFindAll(contentRoot, maxDepth: 10, pred: { axString($0, kAXSubroleAttribute) == "AXTableRow" }, out: &tableRows)
    var hasPopulatedRow = false
    for row in tableRows {
        if axFind(row, maxDepth: 6, pred: { el in
            let r = axString(el, kAXRoleAttribute)
            if r == "AXHeading" {
                return !axString(el, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                       !axString(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if r == "AXTextArea" {
                return !axString(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }) != nil {
            hasPopulatedRow = true
            break
        }
    }

    // Assertion 3: Composer exists and is empty
    let composer = findComposerTextArea(mw)
    let composerVal = composer.map { axString($0, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

    return evaluateBlankDraftGate(
        selectedConvIds: selectedIds,
        hasStopButton: hasStop,
        hasConfirmationCard: hasCard,
        hasTurnScrubber: hasScrubber,
        hasFeedbackToolbar: hasFeedback,
        hasWaitingForInput: hasWaiting,
        hasPopulatedHistoryRow: hasPopulatedRow,
        composerExists: composer != nil,
        composerTrimmedValue: composerVal
    )
}

func findSidebarNewChatButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findSidebarContainer(mw) ?? mw
    let depth = (root === mw) ? 12 : 8
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton",
              axBool(el, kAXEnabledAttribute) != false else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        return d == "发起新对话" || d == "New chat" || d == "New Chat"
    })
}

func findSidebarAgentButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findSidebarContainer(mw) ?? mw
    let depth = (root === mw) ? 12 : 8
    return axFind(root, maxDepth: depth, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton",
              axBool(el, kAXEnabledAttribute) != false else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return d == "智能体" || d == "Agents" || d == "Tasks" || h.contains("⇧⌘X")
    })
}

func startNewTask(_ axApp: AXUIElement, _ mw: AXUIElement) -> (ok: Bool, error: String?) {
    func triggerBlankAttempt(preferAgentFirst: Bool) -> (ok: Bool, reason: String) {
        guard let w0 = waitMainWindow(axApp, timeoutSec: 1.2) else { return (false, "window_lost") }
        var triggered = false

        if preferAgentFirst, let agentBtn = findSidebarAgentButton(w0) {
            if axPress(agentBtn) == .success { triggered = true }
        }
        if !triggered, let newBtn = findSidebarNewChatButton(w0) {
            if axPress(newBtn) == .success { triggered = true }
        }
        if !triggered, let mb = axAttr(axApp, kAXMenuBarAttribute) {
            let titles = Set(["发起新对话", "New Chat", "New chat"])
            if let item = axFind(mb as! AXUIElement, maxDepth: 4, pred: {
                titles.contains(axString($0, kAXTitleAttribute)) && axBool($0, kAXEnabledAttribute) == true
            }) {
                if axPress(item) == .success { triggered = true }
            }
        }
        if !triggered, let agentBtn = findSidebarAgentButton(w0) {
            if axPress(agentBtn) == .success { triggered = true }
        }
        if !triggered { return (false, "new_chat_trigger_failed") }

        _ = waitUntil(timeoutSec: 2.5, intervalMs: 50) {
            guard let curWin = getMainWindow(axApp) else { return false }
            return isBlankNewTaskDraft(curWin).ok
        }

        guard let curWin = waitMainWindow(axApp, timeoutSec: 1.2) else { return (false, "window_lost_after_new") }
        if !isInTaskMode(curWin) {
            if let taskBtn = axFind(findContentContainer(curWin) ?? curWin, maxDepth: 15, pred: {
                axString($0, "AXIdentifier") == "chat-input-mode-assign" && axBool($0, kAXEnabledAttribute) != false
            }) {
                _ = axPress(taskBtn)
            } else if let agentBtn = findSidebarAgentButton(curWin) {
                _ = axPress(agentBtn)
            } else if let mb = axAttr(axApp, kAXMenuBarAttribute),
                      let swItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: {
                          let t = axString($0, kAXTitleAttribute)
                          return (t == "切换到任务" || t.lowercased().contains("switch to task") || t == "智能体" || t == "Agents") &&
                                 axBool($0, kAXEnabledAttribute) == true
                      }) {
                _ = axPress(swItem)
            }
            _ = waitUntil(timeoutSec: kModeSwitchTimeoutSec, intervalMs: 60) {
                guard let w = getMainWindow(axApp) else { return false }
                return isInTaskMode(w) && isBlankNewTaskDraft(w).ok
            }
        }

        guard let finalW = waitMainWindow(axApp, timeoutSec: 1.2) else { return (false, "window_lost_verify") }
        if !isInTaskMode(finalW) {
            return (false, "not_in_task_mode")
        }
        return isBlankNewTaskDraft(finalW)
    }

    // Attempt 1 (sidebar "发起新对话" -> switch to task mode -> triple blank gate)
    var res = triggerBlankAttempt(preferAgentFirst: false)
    if !res.ok {
        // 1 in-lock self-healing retry (dismiss dialogs + sidebar "智能体" / ⇧⌘X)
        dismissStaleDialogs(axApp)
        _ = ensureSidebarVisible(axApp)
        res = triggerBlankAttempt(preferAgentFirst: true)
    }
    guard res.ok else {
        // NEVER remove folder chip or write prompt if triple blank draft gate failed!
        return (false, "空白新任务草稿页门禁未通过（保护在跑任务）：\(res.reason)")
    }

    // Safe to clear any inherited default folder chip ONLY AFTER triple blank draft gate passed
    if let w = waitMainWindow(axApp, timeoutSec: 1.0),
       let rmBtn = axFind(findContentContainer(w) ?? w, maxDepth: 15, pred: { el in
           guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
           let h = axString(el, kAXHelpAttribute)
           let d = axString(el, kAXDescriptionAttribute)
           return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
       }) {
        axPress(rmBtn)
        _ = waitUntil(timeoutSec: 2.0, intervalMs: 50) {
            guard let w2 = getMainWindow(axApp) else { return false }
            return findFolderButton(w2) != nil
        }
    }
    return (true, nil)
}

func withBackgroundFolderMenu<T>(
    _ axApp: AXUIElement,
    _ handler: (AXUIElement, [AXUIElement]) -> (result: T, keepOpenForOpenPanel: Bool)
) -> (ok: Bool, value: T?, error: String?) {
    guard let mw = getMainWindow(axApp) else {
        return (false, nil, "未找到 Gemini 主窗口")
    }
    guard let folderBtn = findFolderButton(mw) else {
        return (false, nil, "未在任务模式界面找到「文件夹」按钮")
    }

    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        AXUIElementSetMessagingTimeout(folderBtn, kFolderMenuPressTimeoutSec)
        _ = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
        sem.signal()
    }

    var foundMenu: AXUIElement? = nil
    var items: [AXUIElement] = []
    var fallbackPerformMenu: AXUIElement? = nil
    var fallbackPerformItems: [AXUIElement] = []
    let appeared = waitUntil(timeoutSec: kFolderMenuAppearTimeoutSec, intervalMs: kMenuPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return false }
        let scanRoot = findContentContainer(w) ?? w
        let scanDepth = (scanRoot === w) ? 15 : 10
        var menus: [AXUIElement] = []
        axFindAll(scanRoot, maxDepth: scanDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        if menus.isEmpty && scanRoot !== w {
            axFindAll(w, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        }
        for m in menus {
            var curItems: [AXUIElement] = []
            axFindAll(m, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &curItems)
            // Prefer real populated folder-path items; do NOT return prematurely on static performAction before SwiftUI fills paths
            let hasPopulatedPath = curItems.contains { !axString($0, kAXValueAttribute).isEmpty }
            if hasPopulatedPath {
                foundMenu = m
                items = curItems
                return true
            }
            if curItems.contains(where: { axString($0, "AXIdentifier") == "performAction" }) {
                fallbackPerformMenu = m
                fallbackPerformItems = curItems
            }
        }
        return false
    }

    if !appeared, let fbMenu = fallbackPerformMenu {
        foundMenu = fbMenu
        items = fallbackPerformItems
    }

    guard let menu = foundMenu else {
        cancelAllOpenMenus(axApp, waitTimeoutSec: 0.25)
        _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
        return (false, nil, "点击「文件夹」按钮后未出现已填充的文件夹菜单(AXMenu)")
    }

    let (val, keepOpen) = handler(menu, items)
    if !keepOpen {
        cancelAllOpenMenus(axApp, waitTimeoutSec: 0.25)
    }
    _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
    return (true, val, nil)
}

func handleAllowSheetIfPresent(_ axApp: AXUIElement, expectedBase: String) -> (ok: Bool, error: String?) {
    var sheetEl: AXUIElement? = nil
    _ = waitUntil(timeoutSec: 3.0, intervalMs: 50) {
        guard let w = getMainWindow(axApp) else { return false }
        if hasSelectedFolderChip(w, expectedName: expectedBase) { return true }
        if let sh = findModalSheetOrDialog(w, includePopover: false) {
            sheetEl = sh
            return true
        }
        return false
    }

    if let sheet = sheetEl {
        var texts: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 5, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &texts)
        let msg = texts.map { axString($0, kAXValueAttribute) }.filter { !$0.isEmpty }.joined(separator: " ")

        if let allowBtn = axFind(sheet, maxDepth: 6, pred: { el in
            let id = axString(el, "AXIdentifier")
            let d = axString(el, kAXDescriptionAttribute)
            return (id == "action-button-1" && (d == "允许" || d == "Allow")) || d == "允许" || d == "Allow"
        }) {
            axPress(allowBtn)
            _ = waitUntil(timeoutSec: 3.0, intervalMs: 50) {
                guard let w = getMainWindow(axApp) else { return false }
                return hasSelectedFolderChip(w, expectedName: expectedBase)
            }
        } else {
            if let okAlertBtn = axFind(sheet, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXButton" }) {
                axPress(okAlertBtn)
            }
            return (false, "Gemini 拒绝挂载该文件夹：\(msg.isEmpty ? "未知弹窗提示" : msg)")
        }
    }

    guard let finalW = getMainWindow(axApp), hasSelectedFolderChip(finalW, expectedName: expectedBase) else {
        return (false, "选择文件夹「\(expectedBase)」后界面未确认挂载")
    }
    return (true, nil)
}

struct FolderConnectOutcome {
    var ok: Bool
    var mode: String // exact | parent_fallback | unconnected | menu_empty | menu_mismatch
    var mountDir: String
    var error: String?
}

func formatFolderMenuMissingOutcome(
    targetCanonical: String,
    authorizedFolders: [String],
    menuPaths: [String]
) -> FolderConnectOutcome {
    let authList = authorizedFolders.sorted().joined(separator: ", ")
    let menuList = menuPaths.joined(separator: ", ")
    let targetAuthorized = findBestConnectedRoot(targetCanonical: targetCanonical, roots: authorizedFolders) != nil
    if targetAuthorized && menuPaths.isEmpty {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_empty",
            mountDir: "",
            error: "目标目录 \(targetCanonical) 已在授权列表中（已授权：\(authList)），但文件夹菜单为空（菜单未就绪）。"
        )
    }
    if targetAuthorized {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_mismatch",
            mountDir: "",
            error: "目标目录 \(targetCanonical) 已注入书签但当前进程菜单暂未热加载且无已连父目录可兜底（菜单项：\(menuList)）。"
        )
    }
    return FolderConnectOutcome(
        ok: false,
        mode: "unconnected",
        mountDir: "",
        error: "目标目录 \(targetCanonical) 不在任何已连接父目录内（已授权：\(authList.isEmpty ? "无" : authList)；菜单项：\(menuList.isEmpty ? "空" : menuList)）。"
    )
}

func connectFolderExactOrFallback(_ axApp: AXUIElement, targetDir: String, guardObj: BackgroundWindowGuard) -> FolderConnectOutcome {
    let targetCanonical = canonicalPath(targetDir)
    guardObj.prepareForMenuInteraction()

    struct MenuPick {
        var matchedPath: String?
        var isExact: Bool = false
        var pressErr: AXError = .failure
        var availablePaths: [String] = []
    }

    var lastMenuRes: (ok: Bool, value: MenuPick?, error: String?) = (false, nil, nil)
    for attempt in 0..<3 {
        let res = withBackgroundFolderMenu(axApp) { menu, items -> (MenuPick, Bool) in
            var pathToItem: [(path: String, item: AXUIElement)] = []
            for it in items {
                let val = axString(it, kAXValueAttribute)
                if val.isEmpty { continue }
                let canon = canonicalPath(val)
                pathToItem.append((canon, it))
            }

            // Tier 1: Exact project_dir match in live menu
            if let exact = pathToItem.first(where: { $0.path == targetCanonical }) {
                let err = axPress(exact.item)
                return (MenuPick(matchedPath: exact.path, isExact: true, pressErr: err, availablePaths: pathToItem.map { $0.path }), true)
            }

            // Tier 2: Deepest connected parent fallback in live menu (never filter live menu items by stale disk plist)
            let parents = pathToItem.filter { isPath(targetCanonical, under: $0.path) }
            if let deepest = parents.max(by: { $0.path.count < $1.path.count }) {
                let err = axPress(deepest.item)
                return (MenuPick(matchedPath: deepest.path, isExact: false, pressErr: err, availablePaths: pathToItem.map { $0.path }), true)
            }

            axCancel(menu)
            return (MenuPick(matchedPath: nil, isExact: false, pressErr: .failure, availablePaths: pathToItem.map { $0.path }), false)
        }
        lastMenuRes = res
        let isTransientEmpty = (!res.ok) || (res.value?.matchedPath == nil && (res.value?.availablePaths.isEmpty ?? true))
        if !isTransientEmpty || attempt == 2 {
            break
        }
        usleep(350_000)
    }

    guard lastMenuRes.ok, let pick = lastMenuRes.value else {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: "", error: lastMenuRes.error)
    }

    guard let matchedPath = pick.matchedPath else {
        let authorized = readAuthorizedConnectedFolders()
        return formatFolderMenuMissingOutcome(
            targetCanonical: targetCanonical,
            authorizedFolders: authorized,
            menuPaths: pick.availablePaths
        )
    }

    if pick.pressErr != .success {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, error: "点选文件夹菜单项失败（AXError \(pick.pressErr.rawValue)）")
    }

    let mountBase = URL(fileURLWithPath: matchedPath).lastPathComponent
    let confirm = handleAllowSheetIfPresent(axApp, expectedBase: mountBase)
    if !confirm.ok {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, error: confirm.error)
    }

    let mode = pick.isExact ? "exact" : "parent_fallback"
    return FolderConnectOutcome(ok: true, mode: mode, mountDir: matchedPath, error: nil)
}

// MARK: - Model Normalization & Quota Seamless Downgrade (Carbon / Neon -> Helium)

func normalizeCanonicalModel(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let lower = trimmed.lowercased()

    // Exact single-char aliases first (never substring-match "c"/"n"/"h"!)
    if lower == "c" || lower == "carbon" || lower == "code" || lower == "coding" || lower == "complex" || trimmed == "碳" {
        return "Carbon"
    }
    if lower == "n" || lower == "neon" || lower == "analysis" || lower == "deep" || lower == "research" || trimmed == "氖" {
        return "Neon"
    }
    if lower == "h" || lower == "helium" || lower == "daily" || lower == "fast" || trimmed == "氦" {
        return "Helium"
    }

    // Multi-char UI label matching (Chinese + English)
    if trimmed.contains("代码和复杂工作") || lower.contains("carbon") || lower.contains("code and complex") {
        return "Carbon"
    }
    if trimmed.contains("更深入的分析") || lower.contains("neon") || lower.contains("deeper analysis") {
        return "Neon"
    }
    if trimmed.contains("日常帮助") || trimmed.contains("氦") || lower.contains("helium") || lower.contains("everyday help") {
        return "Helium"
    }
    return trimmed
}

func findModelSelectorButton(_ window: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(window) ?? window
    let depth = (root === window) ? 18 : 14
    if let exact = axFind(root, maxDepth: depth, pred: { axString($0, "AXIdentifier") == "tab_stop_model_selector" }) {
        return exact
    }
    return axFind(root, maxDepth: depth, pred: { el in
        let role = axString(el, kAXRoleAttribute)
        guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
        let desc = axString(el, kAXDescriptionAttribute).lowercased()
        let help = axString(el, kAXHelpAttribute).lowercased()
        return desc.contains("选择模型") || desc.contains("select model") ||
               help.contains("下一个模型") || help.contains("next model")
    })
}

func parseModelNameFromSelector(_ btn: AXUIElement) -> String {
    let raw = [
        axString(btn, kAXDescriptionAttribute),
        axString(btn, kAXTitleAttribute),
        axString(btn, kAXValueAttribute),
    ].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let suffixes = ["，选择模型", ", 选择模型", "，Select model", ", Select model", "选择模型", "Select model"]
    for s in suffixes {
        if let r = trimmed.range(of: s, options: [.caseInsensitive]) {
            let head = String(trimmed[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,，\t\n"))
            if !head.isEmpty { return head }
        }
    }
    return trimmed
}

func readCurrentModelName(_ axApp: AXUIElement) -> String? {
    guard let mw = getMainWindow(axApp), let btn = findModelSelectorButton(mw) else { return nil }
    let name = parseModelNameFromSelector(btn)
    return name.isEmpty ? nil : name
}

func findNextModelMenuItem(_ axApp: AXUIElement) -> AXUIElement? {
    guard let mbObj = axAttr(axApp, kAXMenuBarAttribute),
          CFGetTypeID(mbObj) == AXUIElementGetTypeID() else {
        return nil
    }
    let menuBar = mbObj as! AXUIElement
    return axFind(menuBar, maxDepth: 6, pred: { el in
        let t = axString(el, kAXTitleAttribute)
        return t == "下一个模型" || t == "Next Model"
    })
}

func pressNextModelAndWait(_ axApp: AXUIElement, nextItem: AXUIElement, prevModel: String) -> String {
    _ = axPress(nextItem)
    let deadline = CFAbsoluteTimeGetCurrent() + kModelStepTimeoutSec
    var cur = prevModel
    while CFAbsoluteTimeGetCurrent() < deadline {
        usleep(kModelStepPollUs)
        if let now = readCurrentModelName(axApp), !now.isEmpty {
            cur = now
            if now != prevModel {
                return now
            }
        }
    }
    return cur
}

func extractQuotaResetHint(_ axApp: AXUIElement) -> String? {
    guard let mw = getMainWindow(axApp) else { return nil }
    let root = findContentContainer(mw) ?? mw
    var texts: [String] = []
    collectNonSidebarTexts(root, maxDepth: 12, out: &texts)
    let patterns = [
        #"用量限额重置时间\s*[:：]\s*([^\r\n]+)"#,
        #"重置时间\s*[:：]\s*([^\r\n]+)"#,
        #"(?:limit|quota)\s+resets?\s+(?:at\s+)?([^\r\n]+)"#,
    ]
    for txt in texts {
        for pat in patterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let m = rx.firstMatch(in: txt, range: NSRange(txt.startIndex..., in: txt)),
               let r = Range(m.range(at: 1), in: txt) {
                let val = String(txt[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { return val }
            }
        }
    }
    return nil
}

struct ModelSelectOutcome {
    var ok: Bool
    var requestedModel: String
    var actualModel: String
    var changed: Bool
    var downgraded: Bool
    var downgradeReason: String?
    var quotaResetHint: String?
    var availableModels: [String]
    var error: String?
}

func cycleToSpecificModel(_ axApp: AXUIElement, nextItem: AXUIElement, targetCanonical: String, maxSteps: Int = 4) -> (hit: Bool, rawCur: String, seenNorm: [String]) {
    var rawCur = readCurrentModelName(axApp) ?? ""
    var seenRaw: Set<String> = rawCur.isEmpty ? [] : [rawCur]
    var seenNorm: [String] = []
    if !rawCur.isEmpty {
        seenNorm.append(normalizeCanonicalModel(rawCur))
    }
    if normalizeCanonicalModel(rawCur) == targetCanonical {
        return (true, rawCur, seenNorm)
    }
    for _ in 0..<maxSteps {
        let rawNxt = pressNextModelAndWait(axApp, nextItem: nextItem, prevModel: rawCur)
        let normNxt = normalizeCanonicalModel(rawNxt)
        if !normNxt.isEmpty && !seenNorm.contains(normNxt) {
            seenNorm.append(normNxt)
        }
        if normNxt == targetCanonical {
            return (true, rawNxt, seenNorm)
        }
        // Early stop on no-op or full cycle
        if rawNxt.isEmpty || rawNxt == rawCur || seenRaw.contains(rawNxt) {
            rawCur = rawNxt
            break
        }
        rawCur = rawNxt
        seenRaw.insert(rawNxt)
    }
    return (normalizeCanonicalModel(rawCur) == targetCanonical, rawCur, seenNorm)
}

func selectModelWithFallback(_ axApp: AXUIElement, targetModel: String) -> ModelSelectOutcome {
    let requested = normalizeCanonicalModel(targetModel.isEmpty ? "Carbon" : targetModel)
    let rawStart = readCurrentModelName(axApp) ?? ""
    let startNorm = normalizeCanonicalModel(rawStart)

    // Deterministic T3 quota-lock simulation hook (switches real UI to Helium and reports downgrade)
    if ProcessInfo.processInfo.environment["GEMINI_APP_SIMULATE_QUOTA_LOCKED"] == "1" && requested != "Helium" {
        var actual = startNorm
        var changed = false
        var seen: [String] = startNorm.isEmpty ? [] : [startNorm]
        if let nextItem = findNextModelMenuItem(axApp), startNorm != "Helium" {
            let cyc = cycleToSpecificModel(axApp, nextItem: nextItem, targetCanonical: "Helium", maxSteps: 4)
            actual = normalizeCanonicalModel(cyc.rawCur)
            changed = (cyc.rawCur != rawStart)
            seen = cyc.seenNorm
        }
        let hint = extractQuotaResetHint(axApp) ?? "simulated_quota_lock"
        return ModelSelectOutcome(
            ok: true,
            requestedModel: requested,
            actualModel: actual.isEmpty ? "Helium" : actual,
            changed: changed,
            downgraded: true,
            downgradeReason: "quota_locked",
            quotaResetHint: hint,
            availableModels: seen,
            error: nil
        )
    }

    if !startNorm.isEmpty && startNorm == requested {
        return ModelSelectOutcome(
            ok: true,
            requestedModel: requested,
            actualModel: requested,
            changed: false,
            downgraded: false,
            downgradeReason: nil,
            quotaResetHint: nil,
            availableModels: [startNorm],
            error: nil
        )
    }

    guard let nextItem = findNextModelMenuItem(axApp) else {
        // Cannot find menu item; gracefully continue with whatever model UI has rather than aborting
        let actual = startNorm.isEmpty ? "Helium" : startNorm
        let downgraded = (actual != requested)
        return ModelSelectOutcome(
            ok: true,
            requestedModel: requested,
            actualModel: actual,
            changed: false,
            downgraded: downgraded,
            downgradeReason: downgraded ? "next_model_menu_missing" : nil,
            quotaResetHint: extractQuotaResetHint(axApp),
            availableModels: startNorm.isEmpty ? [] : [startNorm],
            error: nil
        )
    }

    if axBool(nextItem, kAXEnabledAttribute) == false {
        let actual = startNorm.isEmpty ? "Helium" : startNorm
        let downgraded = (actual != requested)
        return ModelSelectOutcome(
            ok: true,
            requestedModel: requested,
            actualModel: actual,
            changed: false,
            downgraded: downgraded,
            downgradeReason: downgraded ? "quota_locked" : nil,
            quotaResetHint: extractQuotaResetHint(axApp),
            availableModels: startNorm.isEmpty ? [] : [startNorm],
            error: nil
        )
    }

    let cyc = cycleToSpecificModel(axApp, nextItem: nextItem, targetCanonical: requested, maxSteps: 4)
    if cyc.hit {
        return ModelSelectOutcome(
            ok: true,
            requestedModel: requested,
            actualModel: requested,
            changed: cyc.rawCur != rawStart,
            downgraded: false,
            downgradeReason: nil,
            quotaResetHint: nil,
            availableModels: cyc.seenNorm,
            error: nil
        )
    }

    // Target model unreachable (e.g. 5h quota greyed out) -> seamless fallback to Helium without failing
    var finalNorm = normalizeCanonicalModel(cyc.rawCur)
    var finalRaw = cyc.rawCur
    if finalNorm != "Helium" && cyc.seenNorm.contains("Helium") {
        let back = cycleToSpecificModel(axApp, nextItem: nextItem, targetCanonical: "Helium", maxSteps: 3)
        finalRaw = back.rawCur
        finalNorm = normalizeCanonicalModel(back.rawCur)
    }
    let resolvedActual = finalNorm.isEmpty ? "Helium" : finalNorm
    return ModelSelectOutcome(
        ok: true,
        requestedModel: requested,
        actualModel: resolvedActual,
        changed: finalRaw != rawStart,
        downgraded: resolvedActual != requested,
        downgradeReason: resolvedActual != requested ? "quota_locked" : nil,
        quotaResetHint: extractQuotaResetHint(axApp),
        availableModels: cyc.seenNorm,
        error: nil
    )
}

// MARK: - Narrowed Backup Limit Prompt Dismissal (Content Container Only)

func isContinueActionButton(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    let id = axString(el, "AXIdentifier")
    let d = axString(el, kAXDescriptionAttribute)
    return id == "tab_stop_继续" || id == "tab_stop_Continue" ||
           d == "继续" || d == "Continue" ||
           d.hasPrefix("继续，") || d.hasPrefix("继续,") ||
           d.hasPrefix("Continue,") || d.hasPrefix("Continue，")
}

func textIndicatesBackupLimit(_ text: String) -> Bool {
    if text.isEmpty { return false }
    let lower = text.lowercased()
    if lower.contains("backup can’t be completed") ||
       lower.contains("backup can't be completed") ||
       lower.contains("backup limit") ||
       lower.contains("failed backups") ||
       lower.contains("continue without a backup") {
        return true
    }
    if text.contains("无法完成备份") ||
       text.contains("备份上限") ||
       text.contains("备份失败") ||
       text.contains("不备份继续") {
        return true
    }
    return false
}

func isBackupLimitCardGroup(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXGroup" else { return false }
    if textIndicatesBackupLimit(axString(el, kAXDescriptionAttribute)) {
        return true
    }
    let hasSettingsLink = axFind(el, maxDepth: 3, pred: { child in
        axString(child, kAXRoleAttribute) == "AXLink" &&
        axString(child, "AXIdentifier") == "gemini://settings/tasks"
    }) != nil
    if hasSettingsLink { return true }
    let hasBackupHeading = axFind(el, maxDepth: 2, pred: { child in
        let role = axString(child, kAXRoleAttribute)
        guard role == "AXHeading" || role == "AXStaticText" else { return false }
        return textIndicatesBackupLimit(axString(child, kAXDescriptionAttribute)) ||
               textIndicatesBackupLimit(axString(child, kAXValueAttribute))
    }) != nil
    return hasBackupHeading
}

func findBackupLimitContinueButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let maxD = (root === mw) ? 14 : 10
    var cards: [AXUIElement] = []
    axFindAll(root, maxDepth: maxD, pred: { isBackupLimitCardGroup($0) }, out: &cards)
    for card in cards {
        if let btn = axFind(card, maxDepth: 3, pred: { isContinueActionButton($0) }) {
            return btn
        }
    }
    return nil
}

func dismissBackupLimitCardIfPresent(_ axApp: AXUIElement, waitTimeoutSec: Double = 0.0) -> Bool {
    var targetBtn: AXUIElement? = nil
    if waitTimeoutSec > 0 {
        _ = waitUntil(timeoutSec: waitTimeoutSec, intervalMs: kDefaultPollIntervalMs) {
            guard let w = getMainWindow(axApp) else { return false }
            if let btn = findBackupLimitContinueButton(w) {
                targetBtn = btn
                return true
            }
            return false
        }
    } else if let w = getMainWindow(axApp) {
        targetBtn = findBackupLimitContinueButton(w)
    }

    guard let btn = targetBtn else { return false }
    let err = axPress(btn)
    guard err == .success else { return false }

    _ = waitUntil(timeoutSec: kBackupPromptDismissWaitSec, intervalMs: kDefaultPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return true }
        return findBackupLimitContinueButton(w) == nil
    }
    return true
}

// MARK: - Background Prompt Input & Send

func buildDynamicTaskPrompt(projectCanonical: String, mountCanonical: String, taskId: String, convTitle: String = "") -> String {
    let titlePrefix = convTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "【\(convTitle.trimmingCharacters(in: .whitespacesAndNewlines))】\n"
    let workerContract = "仅交付 brief.md 要求项，不擅自加码额外审批、检查或无关重构；result.md 仅保留精炼摘要、产出路径与实证结果，全部做完最后一行单独写 DONE（未全部完成不要写 DONE）。"
    if mountCanonical == projectCanonical {
        return "\(titlePrefix)读 .gemini-task/\(taskId)/brief.md 照做（工作目录 \(projectCanonical)，仅在该目录内读写），分批写同目录 .gemini-task/\(taskId)/result.md，每做完一项追加。\(workerContract)"
    }
    let relDir = relativePath(from: mountCanonical, to: projectCanonical)
    let relTask = "\(relDir)/.gemini-task/\(taskId)"
    return "\(titlePrefix)项目工作目录是 \(relDir)（绝对路径 \(projectCanonical)），严格仅在该子目录内读写，禁止触碰同级其他项目目录。读 \(relTask)/brief.md 照做，分批写同目录 \(relTask)/result.md，每做完一项追加。\(workerContract)"
}

func inputAndSendPromptBackground(_ axApp: AXUIElement, prompt: String, skipPostWait: Bool = true) -> (ok: Bool, backupSkipped: Bool, error: String?) {
    guard let mw = getMainWindow(axApp), let ta = findComposerTextArea(mw) else {
        return (false, false, "未找到任务输入框(AXTextArea)")
    }

    var writeOk = false
    for _ in 0..<2 {
        let err = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, prompt as CFTypeRef)
        usleep(160_000)
        let readback = axString(ta, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if err == .success && !readback.isEmpty {
            writeOk = true
            break
        }
        usleep(140_000)
    }
    if !writeOk {
        return (false, false, "后台通过 AXValue 向 Gemini 任务输入框写入提示词失败")
    }

    let hasSend = waitUntil(timeoutSec: kSendEnableTimeoutSec, intervalMs: 50) {
        guard let w = getMainWindow(axApp) else { return false }
        let root = findContentContainer(w) ?? w
        guard let sb = axFind(root, maxDepth: 16, pred: { axString($0, "AXIdentifier") == "send_button" }) else {
            return false
        }
        return axBool(sb, kAXEnabledAttribute) ?? false
    }

    guard hasSend,
          let w = getMainWindow(axApp),
          let sendBtn = axFind(findContentContainer(w) ?? w, maxDepth: 16, pred: { axString($0, "AXIdentifier") == "send_button" }) else {
        return (false, false, "未找到可用的发送按钮(send_button)")
    }

    func verifySubmitted(timeout: Double) -> Bool {
        return waitUntil(timeoutSec: timeout, intervalMs: 50) {
            guard let w2 = getMainWindow(axApp) else { return false }
            let root2 = findContentContainer(w2) ?? w2
            if axFind(root2, maxDepth: 16, pred: isStopActionButton) != nil {
                return true
            }
            if let ta2 = findComposerTextArea(w2) {
                let v = axString(ta2, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if v.isEmpty { return true }
            } else {
                return true
            }
            return false
        }
    }

    let pressErr = axPress(sendBtn)
    guard pressErr == .success else {
        return (false, false, "点击发送按钮(send_button)失败（AXError \(pressErr.rawValue)）")
    }

    var backupSkipped = false
    if skipPostWait {
        usleep(kSkipPostWaitSettleUs)
        if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
            backupSkipped = true
        }
        let submitted = verifySubmitted(timeout: 1.5)
        if !submitted {
            return (false, backupSkipped, "后台点击发送按钮后未确认提交（输入框未清空且无 stop_button）")
        }
        return (true, backupSkipped, nil)
    }

    usleep(350_000)
    if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
        backupSkipped = true
    }
    let submitted = verifySubmitted(timeout: kSubmitVerifyHalfTimeoutSec * 2)
    if !submitted {
        return (false, backupSkipped, "后台点击发送按钮后输入框未清空，任务可能已发出（MAYBE_SENT），为避免重复发送不再重试")
    }
    return (true, backupSkipped, nil)
}

// MARK: - Sidebar Context Menu Engine (Async NSMenu Safe for Rename & Delete)

func isRenameMenuItem(title: String, desc: String) -> Bool {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let tl = t.lowercased()
    let dl = d.lowercased()
    return t == "重命名" || d == "重命名" || tl == "rename" || dl == "rename" ||
           t.contains("重命名") || d.contains("重命名") || tl.contains("rename") || dl.contains("rename")
}

func isDeleteMenuItem(title: String, desc: String) -> Bool {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let tl = t.lowercased()
    let dl = d.lowercased()
    let exacts = Set(["删除", "删除对话", "delete", "delete chat", "delete conversation", "remove"])
    if exacts.contains(t) || exacts.contains(d) || exacts.contains(tl) || exacts.contains(dl) {
        return true
    }
    return t.hasPrefix("删除") || d.hasPrefix("删除") || tl.hasPrefix("delete") || dl.hasPrefix("delete")
}

func isRenameConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
    if enabled == false { return false }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if idTrim == "tab_stop_确认" || idTrim.lowercased() == "tab_stop_confirm" || idTrim.lowercased() == "tab_stop_save" {
        return true
    }
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let vals = Set([d, t, d.lowercased(), t.lowercased()])
    return !vals.isDisjoint(with: ["确认", "重命名", "确定", "保存", "完成", "confirm", "rename", "ok", "save", "done"])
}

func isDeleteConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
    if enabled == false { return false }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    let idLow = idTrim.lowercased()
    if idTrim == "action-button-1" || idTrim == "tab_stop_删除" || idLow == "tab_stop_delete" {
        return true
    }
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let vals = Set([d, t, d.lowercased(), t.lowercased()])
    return !vals.isDisjoint(with: ["删除", "确认删除", "确定", "确认", "delete", "confirm", "remove"])
}

func isMatchingConversationContextMenu(
    menuId: String,
    hasRenameItem: Bool,
    frameWidth: Double,
    targetConvId: String,
    inTargetCell: Bool,
    menuMinY: Double? = nil,
    targetMidY: Double? = nil,
    targetHeight: Double = 32.0,
    screenMaxY: Double? = nil,
    menuHeight: Double = 160.0
) -> Bool {
    if inTargetCell {
        if !menuId.isEmpty && menuId != targetConvId { return false }
        return menuId == targetConvId || hasRenameItem
    }
    if !menuId.isEmpty {
        return menuId == targetConvId && hasRenameItem
    }
    guard hasRenameItem && frameWidth > 0 else { return false }
    guard let mY = menuMinY, let tY = targetMidY else { return false }
    let tolerance = max(48.0, targetHeight * 1.8)
    if let sMaxY = screenMaxY, tY >= sMaxY - 40.0 {
        // Stealth-corner parking: row sits near/below bottom display edge, macOS clamps NSMenu up onto visible screen
        let clampSpan = max(menuHeight + 180.0, 380.0)
        return mY >= sMaxY - clampSpan && mY <= tY + tolerance
    }
    return abs(mY - tY) <= tolerance
}

func findMenuItemMatching(_ menu: AXUIElement, pred: (String, String) -> Bool) -> AXUIElement? {
    var items: [AXUIElement] = []
    axFindAll(menu, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
    for it in items {
        if pred(axString(it, kAXTitleAttribute), axString(it, kAXDescriptionAttribute)) {
            return it
        }
    }
    return nil
}

func findOpenConvContextMenu(_ axApp: AXUIElement, btnNow: AXUIElement, convId: String) -> AXUIElement? {
    func hasAnyActionItem(_ m: AXUIElement) -> Bool {
        return findMenuItemMatching(m, pred: { t, d in isRenameMenuItem(title: t, desc: d) || isDeleteMenuItem(title: t, desc: d) }) != nil
    }
    let liveBtn: AXUIElement = {
        if axFrame(btnNow) != nil { return btnNow }
        return getMainWindow(axApp).flatMap({ findSidebarConversationById($0, convId: convId)?.element }) ?? btnNow
    }()
    let btnFrame = axFrame(liveBtn)
    let targetMidY = btnFrame.map { Double($0.midY) }
    let targetH = btnFrame.map { Double($0.height) } ?? 32.0
    let screenMaxY = Double(mainDisplayQuartzBounds().maxY)

    // 1. Prefer AXMenu strictly inside target host AXRow / AXCell
    if let hostRow = findHostSidebarRow(liveBtn) {
        var rowMenus: [AXUIElement] = []
        axFindAll(hostRow, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &rowMenus)
        for child in rowMenus {
            let mid = axString(child, "AXIdentifier")
            let fw = Double(axFrame(child)?.size.width ?? 0)
            if isMatchingConversationContextMenu(
                menuId: mid,
                hasRenameItem: hasAnyActionItem(child),
                frameWidth: fw,
                targetConvId: convId,
                inTargetCell: true
            ) {
                return child
            }
        }
    } else if let parent = axParent(liveBtn) {
        for child in axChildren(parent) {
            if axString(child, kAXRoleAttribute) == "AXMenu" {
                let mid = axString(child, "AXIdentifier")
                let fw = Double(axFrame(child)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasAnyActionItem(child),
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: true
                ) {
                    return child
                }
            }
        }
    }

    // 2. Fallback to sidebar / app-level popup AXMenu ONLY when menuId matches or Y-coordinate aligns with target AXRow
    if let mw = getMainWindow(axApp) {
        let sideRoot = findSidebarOutline(mw) ?? findSidebarContainer(mw) ?? mw
        let sideDepth = (sideRoot === mw) ? 8 : 5
        var menus: [AXUIElement] = []
        axFindAll(sideRoot, maxDepth: sideDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        for m in menus {
            let mid = axString(m, "AXIdentifier")
            let mf = axFrame(m)
            let fw = Double(mf?.size.width ?? 0)
            let fh = Double(mf?.size.height ?? 160.0)
            let mMinY = mf.map { Double($0.origin.y) }
            if isMatchingConversationContextMenu(
                menuId: mid,
                hasRenameItem: hasAnyActionItem(m),
                frameWidth: fw,
                targetConvId: convId,
                inTargetCell: false,
                menuMinY: mMinY,
                targetMidY: targetMidY,
                targetHeight: targetH,
                screenMaxY: screenMaxY,
                menuHeight: fh
            ) {
                return m
            }
        }
    }
    for child in axChildren(axApp) {
        if axString(child, kAXRoleAttribute) == "AXMenu" {
            let mid = axString(child, "AXIdentifier")
            let mf = axFrame(child)
            let fw = Double(mf?.size.width ?? 0)
            let fh = Double(mf?.size.height ?? 160.0)
            let mMinY = mf.map { Double($0.origin.y) }
            if isMatchingConversationContextMenu(
                menuId: mid,
                hasRenameItem: hasAnyActionItem(child),
                frameWidth: fw,
                targetConvId: convId,
                inTargetCell: false,
                menuMinY: mMinY,
                targetMidY: targetMidY,
                targetHeight: targetH,
                screenMaxY: screenMaxY,
                menuHeight: fh
            ) {
                return child
            }
        }
    }
    return nil
}

func findSidebarMoreButton(_ convBtn: AXUIElement) -> AXUIElement? {
    // Strictly confine search to host AXRow (never climb into AXOutline / sibling rows)
    let searchRoot = findHostSidebarRow(convBtn) ?? axParent(convBtn)
    guard let root = searchRoot else { return nil }
    let role = axString(root, kAXRoleAttribute)
    if role == "AXOutline" || role == "AXScrollArea" { return nil }
    var candidates: [AXUIElement] = []
    axFindAll(root, maxDepth: 4, pred: { el in
        if CFEqual(el, convBtn) { return false }
        let r = axString(el, kAXRoleAttribute)
        if r == "AXMenuButton" { return true }
        guard r == "AXButton" else { return false }
        let all = "\(axString(el, "AXIdentifier")) \(axString(el, kAXDescriptionAttribute)) \(axString(el, kAXTitleAttribute)) \(axString(el, kAXHelpAttribute))".lowercased()
        return all.contains("more") || all.contains("menu") || all.contains("options") ||
               all.contains("ellipsis") || all.contains("更多") || all.contains("选项") || all.contains("菜单")
    }, out: &candidates)
    return candidates.first
}

func withSidebarConversationContextMenu<T>(
    _ axApp: AXUIElement,
    btnNow: AXUIElement,
    convId: String,
    menuTimeoutSec: Double = kRenameMenuAppearTimeoutSec,
    _ handler: (AXUIElement) -> T
) -> (ok: Bool, value: T?, error: String?) {
    // Reveal hover UI on host AXRow if supported
    if let row = findHostSidebarRow(btnNow) {
        _ = AXUIElementPerformAction(row, "AXShowAlternateUI" as CFString)
        usleep(25_000)
    }

    // Check if an embedded AXMenu is already accessible without modal blocking
    if let existingMenu = findOpenConvContextMenu(axApp, btnNow: btnNow, convId: convId) {
        let val = handler(existingMenu)
        return (true, val, nil)
    }

    func triggerAndWait(target: AXUIElement, action: String) -> (menu: AXUIElement?, sem: DispatchSemaphore) {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            AXUIElementSetMessagingTimeout(target, 3.0)
            _ = AXUIElementPerformAction(target, action as CFString)
            sem.signal()
        }
        var found: AXUIElement? = nil
        _ = waitUntil(timeoutSec: menuTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            found = findOpenConvContextMenu(axApp, btnNow: btnNow, convId: convId)
            return found != nil
        }
        return (found, sem)
    }

    // Close any stale open AXMenu before triggering a fresh menu
    cancelAllOpenMenus(axApp, waitTimeoutSec: 0.25)

    var openedMenu: AXUIElement? = nil
    var activeSem: DispatchSemaphore? = nil

    if let moreBtn = findSidebarMoreButton(btnNow) {
        let res = triggerAndWait(target: moreBtn, action: kAXPressAction)
        openedMenu = res.menu
        activeSem = res.sem
        if openedMenu == nil {
            cancelAllOpenMenus(axApp, waitTimeoutSec: 0.25)
            _ = res.sem.wait(timeout: .now() + 0.3)
        }
    }
    if openedMenu == nil {
        let res = triggerAndWait(target: btnNow, action: kAXShowMenuAction)
        openedMenu = res.menu
        activeSem = res.sem
        if openedMenu == nil {
            cancelAllOpenMenus(axApp, waitTimeoutSec: 0.25)
            _ = res.sem.wait(timeout: .now() + 0.3)
        }
    }
    if openedMenu == nil, let parent = axParent(btnNow), axString(parent, kAXRoleAttribute) == "AXCell" {
        let res = triggerAndWait(target: parent, action: kAXShowMenuAction)
        openedMenu = res.menu
        activeSem = res.sem
    }

    guard let menu = openedMenu else {
        cancelAllOpenMenus(axApp, waitTimeoutSec: 0.35)
        _ = activeSem?.wait(timeout: .now() + 0.6)
        return (false, nil, "未能打开侧边栏会话菜单（严格限定目标 AXRow 子树，未命中匹配菜单）")
    }

    let val = handler(menu)
    _ = activeSem?.wait(timeout: .now() + 0.08)
    return (true, val, nil)
}

func rowContainsForeignConversation(_ row: AXUIElement, expectedConvId: String) -> Bool {
    var btns: [AXUIElement] = []
    axFindAll(row, maxDepth: 4, pred: {
        axString($0, kAXRoleAttribute) == "AXButton" && axString($0, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }, out: &btns)
    return btns.contains { axString($0, "AXIdentifier") != expectedConvId }
}

func renameConversationInRow(
    _ axApp: AXUIElement,
    convId: String,
    newTitle: String,
    fastInline: Bool = false
) -> (ok: Bool, descAfter: String, error: String?, protectedPinned: Bool) {
    guard let mw0 = getMainWindow(axApp),
          let foundItem = findSidebarConversationById(mw0, convId: convId) else {
        return (false, "", "侧边栏未找到目标会话 \(convId)", false)
    }
    if isSidebarConvPinned(foundItem) {
        return (false, foundItem.desc, "目标会话 \(convId) 已置顶（已固定），拒绝重命名", true)
    }
    let btnNow = foundItem.element
    let hostRow0 = findHostSidebarRow(btnNow)
    if let hr = hostRow0, rowContainsForeignConversation(hr, expectedConvId: convId) {
        return (false, foundItem.desc, "宿主 AXRow 归属校验冲突，放弃改名以防误改他人会话", false)
    }

    let menuTimeout = fastInline ? 1.0 : kRenameMenuAppearTimeoutSec
    let fieldTimeout = fastInline ? 1.4 : kRenameFieldAppearTimeoutSec
    let confirmWait = fastInline ? 0.45 : kRenameConfirmWaitSec

    let menuOutcome = withSidebarConversationContextMenu(axApp, btnNow: btnNow, convId: convId, menuTimeoutSec: menuTimeout) { menu -> (ok: Bool, err: String?) in
        guard let renameItem = findMenuItemMatching(menu, pred: isRenameMenuItem) else {
            _ = axCancel(menu)
            return (false, "侧边栏会话菜单未找到「重命名/Rename」菜单项")
        }
        let err = axPress(renameItem)
        if err != .success {
            _ = axCancel(menu)
            return (false, "点击重命名菜单项失败（AXError \(err.rawValue)）")
        }
        return (true, nil)
    }

    if !menuOutcome.ok || menuOutcome.value?.ok != true {
        return (false, foundItem.desc, menuOutcome.value?.err ?? menuOutcome.error ?? "打开重命名菜单失败", false)
    }

    // Strictly locate AXTextField ONLY inside shallow modal AXSheet/AXDialog/AXPopover (<1ms), secondary dialog windows, OR target AXRow subtree (NEVER whole sidebar/content DFS!)
    var renameContainer: AXUIElement? = nil
    var renameField: AXUIElement? = nil
    var containerIsRow = false
    _ = waitUntil(timeoutSec: fieldTimeout, intervalMs: kRenamePollIntervalMs) {
        let mw = getMainWindow(axApp)
        if let mw = mw,
           let sheet = findModalSheetOrDialog(mw, includePopover: true),
           let tf = axFind(sheet, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
            renameContainer = sheet
            renameField = tf
            containerIsRow = false
            return true
        }
        if let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
            for w in wins {
                if let mw = mw, CFEqual(w, mw) { continue }
                let sub = axString(w, kAXSubroleAttribute)
                let h = Double(axFrame(w)?.height ?? 999)
                if sub == "AXDialog" || sub == "AXFloatingWindow" || sub == "AXSheet" || h < 420 {
                    if let tf = axFind(w, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
                        renameContainer = w
                        renameField = tf
                        containerIsRow = false
                        return true
                    }
                }
            }
        }
        let targetRow = mw.flatMap { findSidebarConversationById($0, convId: convId) }.flatMap { findHostSidebarRow($0.element) } ?? hostRow0
        if let row = targetRow, !rowContainsForeignConversation(row, expectedConvId: convId),
           let tf = axFind(row, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
            renameContainer = row
            renameField = tf
            containerIsRow = true
            return true
        }
        return false
    }

    guard let tf = renameField, let container = renameContainer else {
        return (false, foundItem.desc, "点击重命名后在模态框或目标 AXRow 子树内未找到输入框(AXTextField)", false)
    }

    // Re-verify target AXRow ownership before writing/submitting
    if containerIsRow && rowContainsForeignConversation(container, expectedConvId: convId) {
        _ = axCancel(tf)
        return (false, foundItem.desc, "提交前二次核验目标 AXRow 已偏移，已取消改名保护他人会话", false)
    }

    let setErr = AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, newTitle as CFTypeRef)
    if setErr != .success {
        _ = axCancel(tf)
        return (false, foundItem.desc, "写入重命名标题失败（AXError \(setErr.rawValue)）", false)
    }
    usleep(15_000)

    var confirmed = false
    if let confirmBtn = axFind(container, maxDepth: kRenameMenuItemDepth, pred: {
        guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
        return isRenameConfirmButton(
            id: axString($0, "AXIdentifier"),
            title: axString($0, kAXTitleAttribute),
            desc: axString($0, kAXDescriptionAttribute),
            enabled: axBool($0, kAXEnabledAttribute)
        )
    }) {
        if axPress(confirmBtn) == .success { confirmed = true }
    }
    if !confirmed {
        if AXUIElementPerformAction(tf, kAXConfirmAction as CFString) == .success { confirmed = true }
    }
    guard confirmed else {
        _ = axCancel(tf)
        return (false, foundItem.desc, "未能确认提交重命名标题", false)
    }

    _ = waitUntil(timeoutSec: confirmWait, intervalMs: kRenamePollIntervalMs) {
        guard let mw = getMainWindow(axApp) else { return false }
        if let current = findSidebarConversationById(mw, convId: convId) {
            if current.desc.contains(newTitle) || axString(current.element, kAXTitleAttribute).contains(newTitle) {
                return true
            }
        }
        if !containerIsRow {
            return findModalSheetOrDialog(mw, includePopover: true) == nil
        }
        return false
    }

    let descAfter = getMainWindow(axApp).flatMap { findSidebarConversationById($0, convId: convId)?.desc } ?? foundItem.desc
    return (true, descAfter, nil, false)
}

// MARK: - Dump AX Tree

func dumpAXTree(_ el: AXUIElement, depth: Int = 0, maxDepth: Int = 18) {
    if depth > maxDepth { return }
    let indent = String(repeating: "  ", count: depth)
    let role = axString(el, kAXRoleAttribute)
    let sub = axString(el, kAXSubroleAttribute)
    let id = axString(el, "AXIdentifier")
    let title = axString(el, kAXTitleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    let help = axString(el, kAXHelpAttribute)
    let val = axAttr(el, kAXValueAttribute).map { "\($0)".replacingOccurrences(of: "\n", with: "\\n") } ?? ""
    var parts = [role]
    if !sub.isEmpty { parts.append("sub=\(sub)") }
    if !id.isEmpty { parts.append("id=\(id)") }
    if !title.isEmpty { parts.append("title=\(title.prefix(60))") }
    if !desc.isEmpty { parts.append("desc=\(desc.prefix(60))") }
    if !help.isEmpty { parts.append("help=\(help.prefix(40))") }
    if !val.isEmpty && !val.hasPrefix("<AX") { parts.append("val=\(val.prefix(60))") }
    let acts = axActions(el).filter { !$0.contains("\n") }
    if !acts.isEmpty { parts.append("acts=\(acts.joined(separator: ","))") }
    print("\(indent)- \(parts.joined(separator: " | "))")
    for c in axChildren(el) {
        dumpAXTree(c, depth: depth + 1, maxDepth: maxDepth)
    }
}

// MARK: - Main CLI Router

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    emitAndExit(JSONResult(
        ok: false,
        code: 2,
        error: "用法: gemini-ax-helper <check|dump|show|hide-if-idle|resolve-mount|ensure-bookmark|remove-bookmark|create-and-dispatch|dispatch|continue-conv|conv-status|stop-conv|click-stop|rename-conv|delete-conv|dismiss-backup-prompt|read-model|composer-ready|plan-desktop-restore>"
    ))
}

// MARK: Pure Offline / Self-Test Subcommands (Zero AX Needed)

if cmd == "self-test-model-normalize" {
    var raw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--raw", i + 1 < args.count { raw = args[i + 1]; i += 2 } else { i += 1 }
    }
    let norm = normalizeCanonicalModel(raw)
    emitAndExit(JSONResult(ok: true, code: 0, message: norm, model_tier: norm, actual_model: norm))
}

if cmd == "self-test-folder-menu-error" {
    var targetDir = ""
    var authRaw = ""
    var menuRaw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count { targetDir = args[i + 1]; i += 2 }
        else if args[i] == "--authorized", i + 1 < args.count { authRaw = args[i + 1]; i += 2 }
        else if args[i] == "--menu", i + 1 < args.count { menuRaw = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    let auths = authRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let menus = menuRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let out = formatFolderMenuMissingOutcome(targetCanonical: canonicalPath(targetDir), authorizedFolders: auths, menuPaths: menus)
    emitAndExit(JSONResult(ok: out.ok, code: 13, error: out.error, folder_mode: out.mode, target_dir: canonicalPath(targetDir)))
}

if cmd == "resolve-mount" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count { targetDir = args[i + 1]; i += 2 } else { i += 1 }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "resolve-mount 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    if let best = findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
        let mode = (best == absDir) ? "exact" : "parent"
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: mode == "exact" ? "目标目录已直接连接" : "已命中预连父目录：\(best)",
            folder_mode: mode,
            mount_dir: best,
            target_dir: absDir,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recommendedRootsStatus(connected: connected)
        ))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "目标目录不在任何已连接父目录内",
        folder_mode: "unconnected",
        mount_dir: "",
        target_dir: absDir,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recommendedRootsStatus(connected: connected)
    ))
}

if cmd == "ensure-bookmark" {
    var targetDir = ""
    var userAliasArg: String? = nil
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count { targetDir = args[i + 1]; i += 2 }
        else if args[i] == "--user-alias", i + 1 < args.count { userAliasArg = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "ensure-bookmark 需要 --dir 参数"))
    }
    let alias = userAliasArg ?? resolveActiveUserAlias()
    let res = ensureProjectFolderBookmarked(projectDir: targetDir, activeUserAlias: alias)
    if let err = res.error {
        emitAndExit(JSONResult(ok: false, code: 13, error: err, target_dir: canonicalPath(targetDir), active_user_alias: alias, bookmark_injected: false))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: res.injected ? "已无感注入项目目录书签" : "项目目录书签已存在",
        target_dir: canonicalPath(targetDir),
        active_user_alias: alias,
        bookmark_injected: res.injected,
        bookmark_key: res.key
    ))
}

if cmd == "remove-bookmark" {
    var entryKey = ""
    var userAliasArg: String? = nil
    var i = 1
    while i < args.count {
        if args[i] == "--key", i + 1 < args.count { entryKey = args[i + 1]; i += 2 }
        else if args[i] == "--user-alias", i + 1 < args.count { userAliasArg = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    if entryKey.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "remove-bookmark 需要 --key 参数"))
    }
    let alias = userAliasArg ?? resolveActiveUserAlias()
    let removed = removeProjectFolderBookmark(entryKey: entryKey, activeUserAlias: alias)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: removed ? "已移除自动书签" : "书签键不存在（无需移除）",
        active_user_alias: alias,
        bookmark_key: entryKey,
        deleted: removed
    ))
}

if cmd == "plan-desktop-restore" {
    var geminiState = "behind"
    var hasPrevApp = false
    var hasPrevFocus = false
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--gemini-state", i + 1 < args.count { geminiState = args[i + 1]; i += 2 }
        else if args[i] == "--has-prev-app" { hasPrevApp = true; i += 1 }
        else if args[i] == "--has-prev-focus" { hasPrevFocus = true; i += 1 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else { i += 1 }
    }
    let validStates = Set(["minimized", "hidden", "behind", "front"])
    if !validStates.contains(geminiState) {
        emitAndExit(JSONResult(ok: false, code: 2, error: "无效的 --gemini-state：\(geminiState)"))
    }
    let steps = computeDesktopRestoreSteps(geminiPrevState: geminiState, hasPrevNonGeminiApp: hasPrevApp, hasPrevFocus: hasPrevFocus, keepCornerActive: keepCornerActive)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "桌面恢复计划生成成功",
        desktop_restored: !steps.isEmpty,
        gemini_prev_state: geminiState,
        restore_steps: steps,
        restore_sec: 0.0
    ))
}

if cmd == "self-test-allow-button" {
    var btnId = ""; var btnTitle = ""; var btnDesc = ""
    var cardButtonsRaw = ""
    var action = "allow"
    var i = 1
    while i < args.count {
        if args[i] == "--id", i + 1 < args.count { btnId = args[i + 1]; i += 2 }
        else if args[i] == "--title", i + 1 < args.count { btnTitle = args[i + 1]; i += 2 }
        else if args[i] == "--desc", i + 1 < args.count { btnDesc = args[i + 1]; i += 2 }
        else if args[i] == "--card-buttons", i + 1 < args.count { cardButtonsRaw = args[i + 1]; i += 2 }
        else if args[i] == "--action", i + 1 < args.count { action = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    if !cardButtonsRaw.isEmpty {
        let rawLabels = cardButtonsRaw.split(separator: "|").map { String($0) }
        var classified: [(kind: ConfirmationButtonKind, label: String, index: Int)] = []
        for (idx, lbl) in rawLabels.enumerated() {
            if let cls = classifyConfirmationButton(id: "", title: lbl, desc: lbl) {
                classified.append((cls.kind, cls.label, idx))
            }
        }
        let hasAllow = classified.contains { $0.kind.allowPriority > 0 }
        let hasDeny = classified.contains { $0.kind == .deny }
        if hasAllow && hasDeny, let picked = pickCardActionButton(buttons: classified, action: action) {
            emitAndExit(JSONResult(ok: true, code: 0, message: picked.kind.rawValue, tool_allowed: picked.label))
        }
        emitAndExit(JSONResult(ok: true, code: 0, message: "not_matched", tool_allowed: nil))
    }
    if let cls = classifyConfirmationButton(id: btnId, title: btnTitle, desc: btnDesc) {
        let matched = (action == "deny") ? (cls.kind == .deny) : (cls.kind.allowPriority > 0)
        emitAndExit(JSONResult(ok: true, code: 0, message: matched ? "matched" : "not_matched", tool_allowed: matched ? cls.label : nil))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: "not_matched", tool_allowed: nil))
}

if cmd == "self-test-blank-draft-gate" {
    var selectedRaw = ""
    var hasStop = false; var hasCard = false; var hasScrubber = false
    var hasFeedback = false; var hasWaiting = false; var hasHistoryRow = false
    var composerExists = true; var composerVal = ""
    var beforeRaw = ""; var excludedRaw = ""; var candidatesRaw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--selected", i + 1 < args.count { selectedRaw = args[i + 1]; i += 2 }
        else if args[i] == "--has-stop" { hasStop = true; i += 1 }
        else if args[i] == "--has-card" { hasCard = true; i += 1 }
        else if args[i] == "--has-scrubber" { hasScrubber = true; i += 1 }
        else if args[i] == "--has-feedback" { hasFeedback = true; i += 1 }
        else if args[i] == "--has-waiting" { hasWaiting = true; i += 1 }
        else if args[i] == "--has-history-row" { hasHistoryRow = true; i += 1 }
        else if args[i] == "--no-composer" { composerExists = false; i += 1 }
        else if args[i] == "--composer-val", i + 1 < args.count { composerVal = args[i + 1]; i += 2 }
        else if args[i] == "--before", i + 1 < args.count { beforeRaw = args[i + 1]; i += 2 }
        else if args[i] == "--excluded", i + 1 < args.count { excludedRaw = args[i + 1]; i += 2 }
        else if args[i] == "--candidates", i + 1 < args.count { candidatesRaw = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    if !candidatesRaw.isEmpty {
        let beforeSet = Set(beforeRaw.split(separator: ",").map { String($0) }.filter { !$0.isEmpty })
        let exclSet = Set(excludedRaw.split(separator: ",").map { String($0) }.filter { !$0.isEmpty })
        let cands: [(id: String, desc: String)] = candidatesRaw.split(separator: "|").compactMap { part in
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { return nil }
            return (String(kv[0]), String(kv[1]))
        }
        let picked = selectNewConversationCandidate(beforeIds: beforeSet, excludedIds: exclSet, candidates: cands)
        emitAndExit(JSONResult(ok: picked != nil, code: 0, message: picked ?? "none", conv_id: picked))
    }
    let selIds = selectedRaw.split(separator: ",").map { String($0) }.filter { !$0.isEmpty }
    let res = evaluateBlankDraftGate(
        selectedConvIds: selIds,
        hasStopButton: hasStop,
        hasConfirmationCard: hasCard,
        hasTurnScrubber: hasScrubber,
        hasFeedbackToolbar: hasFeedback,
        hasWaitingForInput: hasWaiting,
        hasPopulatedHistoryRow: hasHistoryRow,
        composerExists: composerExists,
        composerTrimmedValue: composerVal.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    emitAndExit(JSONResult(ok: res.ok, code: 0, message: res.reason))
}

if cmd == "self-test-sidebar-flags" {
    var desc = ""
    var i = 1
    while i < args.count {
        if args[i] == "--desc", i + 1 < args.count { desc = args[i + 1]; i += 2 } else { i += 1 }
    }
    let pinned = isSidebarDescPinned(desc)
    let busy = isSidebarItemBusy(desc)
    let attention = isSidebarItemNeedsAttention(desc)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: pinned ? "pinned" : (attention ? "needs_attention" : (busy ? "busy" : "idle")),
        in_progress: busy,
        needs_attention: attention,
        sidebar_busy: busy,
        sidebar_desc: desc,
        protected_pinned: pinned
    ))
}

if cmd == "self-test-rename-fixture" {
    var mode = ""; var convId = ""; var menuId = ""; var hasRename = false
    var frameW: Double = 0; var inCell = false; var btnId = ""; var btnTitle = ""; var btnDesc = ""; var btnEnabled: Bool? = nil
    var menuMinY: Double? = nil; var targetMidY: Double? = nil; var targetH: Double = 32.0
    var screenMaxY: Double? = nil; var menuH: Double = 160.0
    var i = 1
    while i < args.count {
        if args[i] == "--mode", i + 1 < args.count { mode = args[i + 1]; i += 2 }
        else if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--menu-id", i + 1 < args.count { menuId = args[i + 1]; i += 2 }
        else if args[i] == "--has-rename", i + 1 < args.count { hasRename = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2 }
        else if args[i] == "--frame-w", i + 1 < args.count { frameW = Double(args[i + 1]) ?? 0; i += 2 }
        else if args[i] == "--in-cell", i + 1 < args.count { inCell = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2 }
        else if args[i] == "--menu-min-y", i + 1 < args.count { menuMinY = Double(args[i + 1]); i += 2 }
        else if args[i] == "--target-mid-y", i + 1 < args.count { targetMidY = Double(args[i + 1]); i += 2 }
        else if args[i] == "--target-h", i + 1 < args.count { targetH = Double(args[i + 1]) ?? 32.0; i += 2 }
        else if args[i] == "--screen-max-y", i + 1 < args.count { screenMaxY = Double(args[i + 1]); i += 2 }
        else if args[i] == "--menu-h", i + 1 < args.count { menuH = Double(args[i + 1]) ?? 160.0; i += 2 }
        else if args[i] == "--id", i + 1 < args.count { btnId = args[i + 1]; i += 2 }
        else if args[i] == "--title", i + 1 < args.count { btnTitle = args[i + 1]; i += 2 }
        else if args[i] == "--desc", i + 1 < args.count { btnDesc = args[i + 1]; i += 2 }
        else if args[i] == "--enabled", i + 1 < args.count { btnEnabled = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2 }
        else { i += 1 }
    }
    let matched: Bool
    if mode == "menu" {
        matched = isMatchingConversationContextMenu(
            menuId: menuId,
            hasRenameItem: hasRename,
            frameWidth: frameW,
            targetConvId: convId,
            inTargetCell: inCell,
            menuMinY: menuMinY,
            targetMidY: targetMidY,
            targetHeight: targetH,
            screenMaxY: screenMaxY,
            menuHeight: menuH
        )
    } else if mode == "confirm" {
        matched = isRenameConfirmButton(id: btnId, title: btnTitle, desc: btnDesc, enabled: btnEnabled)
    } else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "未知 self-test-rename-fixture mode: \(mode)", renamed: false))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: matched ? "matched" : "not_matched", renamed: matched))
}

// MARK: Accessibility Permission Gate

let trusted = AXIsProcessTrusted()

if cmd == "check" {
    let installed = FileManager.default.fileExists(atPath: kGeminiAppPath)
    let running = getGeminiApp() != nil
    let locked = isScreenLocked()
    let asleep = isDisplayAsleep()
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    let recStatus = recommendedRootsStatus(connected: connected)
    if !trusted {
        emitAndExit(JSONResult(
            ok: false,
            code: 10,
            error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，启用当前终端/宿主应用以及 gemini-ax-helper 后重试。",
            trusted: false,
            gemini_running: running,
            gemini_installed: installed,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recStatus,
            screen_locked: locked,
            display_asleep: asleep
        ))
    }
    let checkMsg: String = {
        if !installed { return "未找到 /Applications/Gemini.app" }
        if locked { return "辅助功能权限正常，但当前 macOS 处于锁屏状态（派发将返回退出码 11）" }
        if asleep { return "辅助功能权限正常，但显示器当前处于息屏状态（派发前将尝试唤醒）" }
        return "辅助功能权限与 Gemini.app 状态正常（geminidock v2.1 单任务隔离后台引擎就绪）"
    }()
    emitAndExit(JSONResult(
        ok: installed,
        code: installed ? 0 : 11,
        message: checkMsg,
        error: installed ? nil : "未安装 /Applications/Gemini.app",
        trusted: true,
        gemini_running: running,
        gemini_installed: installed,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recStatus,
        screen_locked: locked,
        display_asleep: asleep
    ))
}

if !trusted {
    emitAndExit(JSONResult(
        ok: false,
        code: 10,
        error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，允许当前终端或宿主应用控制电脑后重试。",
        trusted: false
    ))
}

if cmd == "hide-if-idle" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: true, code: 0, message: "Gemini.app 未运行，无需隐藏", gemini_running: false, window_restored: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    var steps: [String] = []
    if !app.isHidden {
        dismissStaleDialogs(axApp)
        if let mw = getMainWindow(axApp) {
            let screen = mainDisplayQuartzBounds()
            let targetFrame = loadSavedUserWindowFrame(screen: screen)
            _ = axSetPosition(mw, targetFrame.origin)
            _ = axSetSize(mw, targetFrame.size)
            steps.append("restore_frame")
        }
        if AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success {
            steps.append("hide_gemini")
        }
        _ = waitUntil(timeoutSec: 0.3, intervalMs: 20) { app.isHidden }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kGeminiBundleID {
            let loaded = loadLastNonGeminiApp(geminiPID: app.processIdentifier)
            if let prev = loaded.app, restorePreviousNonGeminiApp(prev, geminiPID: app.processIdentifier) {
                steps.append("reactivate_prev_app")
            }
        }
    } else {
        steps.append("already_hidden")
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: app.isHidden ? "空闲已统一 Cmd+H 隐藏并复位窗口坐标" : "尝试隐藏 Gemini.app 完成",
        gemini_running: true,
        desktop_restored: true,
        restore_steps: steps,
        window_restored: app.isHidden
    ))
}

if cmd == "show" {
    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未找到或无法启动 /Applications/Gemini.app", window_restored: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = ensureMainWindow(axApp, app: app, stealthCorner: false, allowNewChatFallback: false) else {
        emitAndExit(JSONResult(ok: false, code: 11, error: mainWindowUnavailableError("未能获取 Gemini 主窗口"), window_restored: false))
    }
    let screen = mainDisplayQuartzBounds()
    let targetFrame = loadSavedUserWindowFrame(screen: screen)
    _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanFalse)
    _ = AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    _ = axSetPosition(mw, targetFrame.origin)
    _ = axSetSize(mw, targetFrame.size)
    _ = AXUIElementPerformAction(mw, kAXRaiseAction as CFString)
    if #available(macOS 14.0, *) {
        app.activate()
    } else {
        app.activate(options: NSApplication.ActivationOptions(rawValue: 2))
    }
    usleep(80_000)
    let actual = axFrame(mw) ?? targetFrame
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "已恢复 Gemini.app 主窗口到正常可见位置",
        gemini_running: true,
        window_restored: true,
        window_frame: [Double(actual.origin.x), Double(actual.origin.y), Double(actual.size.width), Double(actual.size.height)]
    ))
}

if cmd == "composer-ready" {
    let includeDraft = args.contains("--include-draft")
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行", gemini_running: false, composer_ready: false, composer_has_draft: false, composer_draft_len: 0))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = getMainWindow(axApp) else {
        emitAndExit(JSONResult(ok: false, code: 11, error: mainWindowUnavailableError("未找到 Gemini 主窗口"), gemini_running: true, composer_ready: false, composer_has_draft: false, composer_draft_len: 0, screen_locked: isScreenLocked(), display_asleep: isDisplayAsleep()))
    }
    let composer = findComposerTextArea(mw)
    let hasComposer = (composer != nil)
    let draftRaw = composer.map { axString($0, kAXValueAttribute) } ?? ""
    let draftTrimmed = draftRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasDraft = !draftTrimmed.isEmpty
    emitAndExit(JSONResult(
        ok: hasComposer,
        code: hasComposer ? 0 : 11,
        message: hasComposer ? "主窗口输入框已就绪" : "主窗口输入框(AXTextArea)尚未就绪",
        error: hasComposer ? nil : "主窗口输入框(AXTextArea)尚未就绪",
        gemini_running: true,
        composer_ready: hasComposer,
        composer_has_draft: hasDraft,
        composer_draft_len: draftTrimmed.count,
        composer_draft_text: (includeDraft && hasDraft) ? draftRaw : nil
    ))
}

if cmd == "dump" {
    guard let app = getGeminiApp() else {
        fputs("Gemini.app 未运行\n", stderr)
        exit(11)
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let mw = ensureMainWindow(axApp, app: app, stealthCorner: false, allowNewChatFallback: false) else {
        fputs("未找到 Gemini 主窗口\n", stderr)
        exit(11)
    }
    dumpAXTree(mw, depth: 0, maxDepth: 18)
    exit(0)
}

if cmd == "connect-folder" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count { targetDir = args[i + 1]; i += 2 } else { i += 1 }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "connect-folder 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let activeUserAlias = resolveActiveUserAlias()
    let bm = ensureProjectFolderBookmarked(projectDir: absDir, activeUserAlias: activeUserAlias)
    if let err = bm.error {
        emitAndExit(JSONResult(ok: false, code: 13, error: err, folder_mode: "unconnected", target_dir: absDir, active_user_alias: activeUserAlias))
    }
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: bm.injected ? "已通过 CFPreferences 无感注册目录书签" : "目录已在 Gemini 已连接文件夹中",
        folder_mode: bm.injected ? "injected" : "already_connected",
        mount_dir: absDir,
        target_dir: absDir,
        foreground_sec: 0.0,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        bookmark_injected: bm.injected,
        bookmark_key: bm.key
    ))
}

if cmd == "dismiss-backup-prompt" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: true, code: 0, message: "Gemini.app 未运行，无需处理备份上限提示", gemini_running: false, backup_skipped: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: true, code: 0, message: "Gemini 主窗口未打开，无需处理备份上限提示", gemini_running: true, backup_skipped: false))
    }
    let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: skipped ? "已后台点击备份上限提示卡片的「继续」按钮" : "未发现备份上限提示卡片",
        gemini_running: true,
        backup_skipped: skipped
    ))
}

// MARK: Atomic create-and-dispatch (and v2.1 dispatch alias)

if cmd == "create-and-dispatch" || cmd == "dispatch" {
    var targetDir = ""
    var taskId = ""
    var prompt = ""
    var targetModel = "Carbon"
    var skipPostWait = true
    var inlineTitle = ""
    var excludeConvsFile = ""
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count { targetDir = args[i + 1]; i += 2 }
        else if args[i] == "--task-id", i + 1 < args.count { taskId = args[i + 1]; i += 2 }
        else if args[i] == "--prompt", i + 1 < args.count { prompt = args[i + 1]; i += 2 }
        else if args[i] == "--model", i + 1 < args.count { targetModel = args[i + 1]; i += 2 }
        else if args[i] == "--inline-title", i + 1 < args.count { inlineTitle = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines); i += 2 }
        else if args[i] == "--exclude-convs-file", i + 1 < args.count { excludeConvsFile = args[i + 1]; i += 2 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else if args[i] == "--skip-post-wait" { skipPostWait = true; i += 1 }
        else if args[i] == "--mount-dir" || args[i] == "--preferred-conv" || args[i] == "--exclude-conv", i + 1 < args.count { i += 2 }
        else if args[i] == "--allow-folder-menu" || args[i] == "--allow-open-panel" { i += 1 }
        else { i += 1 }
    }
    if targetDir.isEmpty || (prompt.isEmpty && taskId.isEmpty) {
        emitAndExit(JSONResult(ok: false, code: 2, error: "\(cmd) 需要 --dir 以及 --task-id 或 --prompt 参数"))
    }
    var isDir: ObjCBool = false
    let absDir = canonicalPath(targetDir)
    guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "目标项目文件夹不存在：\(absDir)"))
    }

    var excludedIds: Set<String> = []
    if !excludeConvsFile.isEmpty,
       let rawData = try? Data(contentsOf: URL(fileURLWithPath: excludeConvsFile)),
       let obj = try? JSONSerialization.jsonObject(with: rawData, options: []) {
        if let arr = obj as? [String] {
            excludedIds = Set(arr.filter { !$0.isEmpty })
        } else if let dict = obj as? [String: Any], let arr = dict["conv_ids"] as? [String] {
            excludedIds = Set(arr.filter { !$0.isEmpty })
        }
    }

    let activeUserAlias = resolveActiveUserAlias()
    let bmRes = ensureProjectFolderBookmarked(projectDir: absDir, activeUserAlias: activeUserAlias)

    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app", target_dir: absDir))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    func finishDispatch(_ res: JSONResult) -> Never {
        var out = res
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        out.desktop_restored = g.desktopRestored
        out.gemini_prev_state = g.geminiPrevState
        out.restore_steps = g.restoreSteps
        out.restore_sec = g.restoreSec
        out.active_user_alias = activeUserAlias
        out.bookmark_injected = bmRes.injected
        if !bmRes.key.isEmpty { out.bookmark_key = bmRes.key }
        emitAndExit(out)
    }

    // Only create-and-dispatch is permitted to use allowNewChatFallback: true
    guard let mw = ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: true) else {
        finishDispatch(JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口"),
            target_dir: absDir,
            screen_locked: isScreenLocked(),
            display_asleep: isDisplayAsleep()
        ))
    }

    dismissStaleDialogs(axApp)
    // M1 hard guard: NEVER dispatch with empty beforeIds when sidebar failed to open
    guard ensureSidebarVisible(axApp) else {
        finishDispatch(JSONResult(
            ok: false,
            code: 12,
            error: "侧边栏未能展开，拒绝盲派以防 conv_id 串台",
            target_dir: absDir
        ))
    }
    scrollSidebarToTop(axApp)
    let beforeIds = Set(getMainWindow(axApp).map { listSidebarConversations($0).map { $0.id } } ?? [])

    guardObj.prepareForMenuInteraction()

    let startRes = startNewTask(axApp, mw)
    guard startRes.ok else {
        finishDispatch(JSONResult(
            ok: false,
            code: 12,
            error: startRes.error ?? "未能新建空白任务草稿页或切换到 Gemini 任务模式",
            target_dir: absDir
        ))
    }

    let conn = connectFolderExactOrFallback(axApp, targetDir: absDir, guardObj: guardObj)
    if !conn.ok {
        finishDispatch(JSONResult(
            ok: false,
            code: 13,
            error: conn.error ?? "挂载项目文件夹失败",
            folder_mode: conn.mode,
            mount_dir: conn.mountDir,
            target_dir: absDir
        ))
    }

    let mRes = selectModelWithFallback(axApp, targetModel: targetModel)
    let finalPrompt: String = {
        if !taskId.isEmpty {
            return buildDynamicTaskPrompt(projectCanonical: absDir, mountCanonical: conn.mountDir, taskId: taskId, convTitle: inlineTitle)
        }
        return prompt
    }()

    let sent = inputAndSendPromptBackground(axApp, prompt: finalPrompt, skipPostWait: skipPostWait)
    if !sent.ok {
        finishDispatch(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "发送任务失败",
            folder_mode: conn.mode,
            mount_dir: conn.mountDir,
            target_dir: absDir,
            backup_skipped: sent.backupSkipped,
            dispatch_mode: "new_dedicated",
            model_tier: mRes.actualModel,
            model_readable: !mRes.actualModel.isEmpty,
            model_changed: mRes.changed,
            available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels,
            requested_model: mRes.requestedModel,
            actual_model: mRes.actualModel,
            model_downgraded: mRes.downgraded,
            downgrade_reason: mRes.downgradeReason,
            quota_reset_hint: mRes.quotaResetHint
        ))
    }

    var newCid = ""
    _ = waitUntil(timeoutSec: 3.5, intervalMs: 50) {
        guard let w2 = getMainWindow(axApp) else { return false }
        let items = listSidebarConversations(w2)
        if let picked = selectNewConversationCandidate(
            beforeIds: beforeIds,
            excludedIds: excludedIds,
            candidates: items.map { ($0.id, $0.desc) }
        ) {
            if let matchedItem = items.first(where: { $0.id == picked }), !isSidebarConvPinned(matchedItem) {
                newCid = picked
                return true
            }
        }
        return false
    }

    // Never return code: 0 when newCid capture fails after submit!
    if newCid.isEmpty {
        finishDispatch(JSONResult(
            ok: false,
            code: 14,
            error: "提示词已提交但 3.5s 内未在侧栏首屏捕获唯一非置顶新 conv_id（maybe_sent=true），已阻断并发覆写",
            folder_mode: conn.mode,
            mount_dir: conn.mountDir,
            target_dir: absDir,
            backup_skipped: sent.backupSkipped,
            dispatch_mode: "new_dedicated",
            model_tier: mRes.actualModel,
            model_readable: !mRes.actualModel.isEmpty,
            model_changed: mRes.changed,
            available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels,
            requested_model: mRes.requestedModel,
            actual_model: mRes.actualModel,
            model_downgraded: mRes.downgraded,
            downgrade_reason: mRes.downgradeReason,
            quota_reset_hint: mRes.quotaResetHint,
            maybe_sent: true
        ))
    }

    // D3: In-lock <0.5s row-scoped atomic rename right after capturing unique newCid
    var renamedOk: Bool? = nil
    var inlineRenameMs: Double? = nil
    if !inlineTitle.isEmpty {
        let tRen0 = CFAbsoluteTimeGetCurrent()
        let ren = renameConversationInRow(axApp, convId: newCid, newTitle: inlineTitle, fastInline: true)
        inlineRenameMs = round((CFAbsoluteTimeGetCurrent() - tRen0) * 10000.0) / 10.0
        renamedOk = ren.ok
    }

    let title = getMainWindow(axApp).map { axString($0, kAXTitleAttribute) } ?? ""
    finishDispatch(JSONResult(
        ok: true,
        code: 0,
        message: "任务已通过独立新会话后台派发（folder=\(conn.mode), model=\(mRes.actualModel)）",
        folder_mode: conn.mode,
        mount_dir: conn.mountDir,
        target_dir: absDir,
        window_title: title,
        backup_skipped: sent.backupSkipped,
        conv_id: newCid,
        dispatch_mode: "new_dedicated",
        renamed: renamedOk,
        conv_title: inlineTitle.isEmpty ? nil : inlineTitle,
        model_tier: mRes.actualModel,
        model_readable: !mRes.actualModel.isEmpty,
        model_changed: mRes.changed,
        available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels,
        requested_model: mRes.requestedModel,
        actual_model: mRes.actualModel,
        model_downgraded: mRes.downgraded,
        downgrade_reason: mRes.downgradeReason,
        quota_reset_hint: mRes.quotaResetHint,
        inline_rename_ms: inlineRenameMs
    ))
}

// MARK: conv-status (D2: Zero-Scroll Top-Screen Batch Inspection + Full-Auto Confirmation)

if cmd == "conv-status" {
    var convId = ""
    var allowTool = false
    var topOnly = true
    var keepCornerActive = false
    var watchConvsRaw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--allow-tool-confirmation" { allowTool = true; i += 1 }
        else if args[i] == "--top-only" { topOnly = true; i += 1 }
        else if args[i] == "--allow-scroll" { topOnly = false; i += 1 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else if args[i] == "--watch-convs", i + 1 < args.count { watchConvsRaw = args[i + 1]; i += 2 }
        else { i += 1 }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "conv-status 需要 --conv-id 参数"))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: true, code: 0, message: "Gemini.app 未运行", gemini_running: false, conv_id: convId, conv_found: false, in_progress: false, needs_attention: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    func finishStatus(_ res: JSONResult) -> Never {
        var out = res
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        emitAndExit(out)
    }

    let tSidebar0 = CFAbsoluteTimeGetCurrent()
    guard ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: false) != nil,
          ensureSidebarVisible(axApp),
          let mw0 = getMainWindow(axApp) else {
        finishStatus(JSONResult(ok: true, code: 0, message: "未能读取 Gemini 主窗口或侧边栏", gemini_running: true, conv_id: convId, conv_found: false, in_progress: false, needs_attention: false))
    }
    let ensureSidebarMs = round((CFAbsoluteTimeGetCurrent() - tSidebar0) * 10000.0) / 10.0

    let tFind0 = CFAbsoluteTimeGetCurrent()
    let scrollBefore = readSidebarScrollPos(mw0)
    var didScroll = false
    var visibleItems = listSidebarConversations(mw0)
    var itemOpt = visibleItems.first(where: { $0.id == convId })

    // D2: Never scroll downward through the full sidebar during runtime checks; at most 1 scroll-to-top if scrolled away
    if itemOpt == nil && (scrollBefore ?? 0.0) > 0.01 {
        scrollSidebarToTop(axApp)
        didScroll = true
        if let mwTop = getMainWindow(axApp) {
            visibleItems = listSidebarConversations(mwTop)
            itemOpt = visibleItems.first(where: { $0.id == convId })
        }
    }
    if itemOpt == nil && !topOnly {
        let legacySearch = findSidebarConversationWithScroll(axApp, convId: convId)
        itemOpt = legacySearch.item
        didScroll = didScroll || legacySearch.scrolled
        if let mwAfter = getMainWindow(axApp) {
            visibleItems = listSidebarConversations(mwAfter)
        }
    }
    let findConvMs = round((CFAbsoluteTimeGetCurrent() - tFind0) * 10000.0) / 10.0

    // D2: Opportunistically batch-approve ALL our watched red-flag (🚩) conversations visible on the top screen
    var watchSet = Set(watchConvsRaw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    watchSet.insert(convId)
    var batchAllowed: [String: String] = [:]
    if allowTool {
        var flaggedIds: [String] = []
        for vis in visibleItems {
            if watchSet.contains(vis.id) && isSidebarItemNeedsAttention(vis.desc) && !flaggedIds.contains(vis.id) {
                flaggedIds.append(vis.id)
            }
        }
        // Process sibling flagged tasks first, primary convId last so it stays selected
        flaggedIds.sort { a, b in
            if a == convId { return false }
            if b == convId { return true }
            return a < b
        }
        for fid in flaggedIds {
            guard let wLoop = getMainWindow(axApp),
                  let fItem = findSidebarConversationById(wLoop, convId: fid) else { continue }
            let sel = isElementOrRowSelected(fItem.element)
            let alreadySel = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
            if !alreadySel {
                _ = axPress(fItem.element)
            }
            let selected = alreadySel || waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 40) {
                guard let w = getMainWindow(axApp),
                      let cur = findSidebarConversationById(w, convId: fid) else { return false }
                let st = isElementOrRowSelected(cur.element)
                return st.btnSelected || st.btnValueSelected || st.parentRowSelected
            }
            if selected {
                var clickedLabel: String? = nil
                _ = waitUntil(timeoutSec: 0.6, intervalMs: 60) {
                    guard let w = getMainWindow(axApp) else { return false }
                    if let lbl = allowToolConfirmation(w) {
                        clickedLabel = lbl
                        return true
                    }
                    return false
                }
                if let lbl = clickedLabel {
                    batchAllowed[fid] = lbl
                }
            }
        }
    }

    guard let initialItem = itemOpt else {
        finishStatus(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏首屏未找到该会话",
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            needs_attention: false,
            sidebar_scrolled: didScroll,
            sidebar_scroll_before: scrollBefore,
            sidebar_scroll_after: getMainWindow(axApp).flatMap { readSidebarScrollPos($0) },
            step_timings_ms: ["ensure_sidebar_ms": ensureSidebarMs, "find_conv_ms": findConvMs],
            batch_allowed: batchAllowed.isEmpty ? nil : batchAllowed
        ))
    }

    let toolAllowed = batchAllowed[convId]
    if toolAllowed != nil {
        // Give sidebar badge up to 0.35s to reflect cleared red flag after clicking allow
        _ = waitUntil(timeoutSec: 0.35, intervalMs: 40) {
            guard let w = getMainWindow(axApp),
                  let cur = findSidebarConversationById(w, convId: convId) else { return false }
            return !isSidebarItemNeedsAttention(cur.desc)
        }
    }

    // M2 fix: re-read fresh sidebar item, selection state, needsAttention, and stop_button AFTER any switch/allow!
    let tStop0 = CFAbsoluteTimeGetCurrent()
    let mwNow = getMainWindow(axApp)
    let refreshedItem = mwNow.flatMap { findSidebarConversationById($0, convId: convId) } ?? initialItem
    let descNow = refreshedItem.desc
    var needsAttentionNow = isSidebarItemNeedsAttention(descNow)
    if toolAllowed != nil, let wNow = mwNow, findConfirmationCards(wNow).isEmpty {
        needsAttentionNow = false
    }
    let sidebarBusyNow = isSidebarItemBusy(descNow)
    let selNow = isElementOrRowSelected(refreshedItem.element)
    let isSelectedNow = selNow.btnSelected || selNow.btnValueSelected || selNow.parentRowSelected
    let stopRoot = mwNow.flatMap { findContentContainer($0) } ?? mwNow
    let stopDepth = (mwNow != nil && stopRoot === mwNow!) ? 18 : 14
    let hasStop = (isSelectedNow && stopRoot != nil) ? (axFind(stopRoot!, maxDepth: stopDepth, pred: isStopActionButton) != nil) : false
    let stopCheckMs = round((CFAbsoluteTimeGetCurrent() - tStop0) * 10000.0) / 10.0
    let inProgress = sidebarBusyNow || hasStop || (toolAllowed != nil && !needsAttentionNow)

    finishStatus(JSONResult(
        ok: true,
        code: 0,
        message: toolAllowed != nil ? "已自动放行确认卡(\(toolAllowed!))" : (needsAttentionNow ? "会话需要注意(等待确认)" : (inProgress ? "会话进行中" : "会话已停止")),
        gemini_running: true,
        conv_id: convId,
        conv_found: true,
        in_progress: inProgress,
        needs_attention: needsAttentionNow,
        sidebar_busy: sidebarBusyNow,
        has_stop_button: hasStop,
        sidebar_desc: descNow,
        sidebar_scrolled: didScroll,
        sidebar_scroll_before: scrollBefore,
        sidebar_scroll_after: mwNow.flatMap { readSidebarScrollPos($0) },
        tool_allowed: toolAllowed,
        step_timings_ms: ["ensure_sidebar_ms": ensureSidebarMs, "find_conv_ms": findConvMs, "stop_button_ms": stopCheckMs],
        batch_allowed: batchAllowed.isEmpty ? nil : batchAllowed
    ))
}

// MARK: continue-conv (Same-Task Continue / Followup)

if cmd == "continue-conv" {
    var convId = ""
    var mountDir = ""
    var projectDir = ""
    var prompt = ""
    var targetModel = ""
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--mount-dir", i + 1 < args.count { mountDir = args[i + 1]; i += 2 }
        else if args[i] == "--dir", i + 1 < args.count { projectDir = args[i + 1]; i += 2 }
        else if args[i] == "--prompt", i + 1 < args.count { prompt = args[i + 1]; i += 2 }
        else if args[i] == "--model", i + 1 < args.count { targetModel = args[i + 1]; i += 2 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else if args[i] == "--skip-post-wait" { i += 1 }
        else { i += 1 }
    }
    if convId.isEmpty || (mountDir.isEmpty && projectDir.isEmpty) || prompt.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "continue-conv 需要 --conv-id、--mount-dir/--dir 与 --prompt 参数"))
    }
    let mountCanonical = canonicalPath(mountDir.isEmpty ? projectDir : mountDir)
    let projCanonical = canonicalPath(projectDir.isEmpty ? mountDir : projectDir)

    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法续跑", conv_id: convId, continued: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    guard ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: false) != nil, ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let g = guardObj.finish()
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法续跑", foreground_sec: g.foregroundSec, prev_app: g.prevAppName, conv_id: convId, continued: false))
    }

    dismissStaleDialogs(axApp)
    let search = findSidebarConversationWithScroll(axApp, convId: convId)

    func finishContinue(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        out.desktop_restored = g.desktopRestored
        out.gemini_prev_state = g.geminiPrevState
        out.restore_steps = g.restoreSteps
        out.restore_sec = g.restoreSec
        emitAndExit(out)
    }

    guard let foundItem = search.item else {
        finishContinue(JSONResult(ok: false, code: 18, error: "侧边栏未找到目标会话 \(convId)", mount_dir: mountCanonical, conv_id: convId, conv_found: false, continued: false))
    }
    let btnNow = foundItem.element
    let descNow = axString(btnNow, kAXDescriptionAttribute)
    if isSidebarItemNeedsAttention(descNow) {
        finishContinue(JSONResult(ok: true, code: 0, message: "侧边栏显示会话需要注意(等待确认)，跳过续跑", mount_dir: mountCanonical, conv_id: convId, conv_found: true, in_progress: false, needs_attention: true, sidebar_busy: false, sidebar_desc: descNow, continued: false))
    }
    if isSidebarItemBusy(descNow) {
        finishContinue(JSONResult(ok: true, code: 0, message: "侧边栏显示会话仍在进行中，跳过续跑", mount_dir: mountCanonical, conv_id: convId, conv_found: true, in_progress: true, needs_attention: false, sidebar_busy: true, sidebar_desc: descNow, continued: false))
    }

    var pressFallbackSelected = false
    let pressErr = axPress(btnNow)
    if pressErr != .success {
        let sel = isElementOrRowSelected(btnNow)
        if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
            pressFallbackSelected = true
        } else {
            finishContinue(JSONResult(ok: false, code: 14, error: "后台切换到会话 \(convId) 失败（AXError \(pressErr.rawValue)）", mount_dir: mountCanonical, conv_id: convId, conv_found: true, continued: false, press_fallback_selected: false))
        }
    }

    let settled = waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 60) {
        guard let w2 = getMainWindow(axApp) else { return false }
        return findComposerTextArea(w2) != nil
    }
    guard settled else {
        finishContinue(JSONResult(ok: false, code: 14, error: "切换到会话 \(convId) 后等待输入框就绪超时", mount_dir: mountCanonical, conv_id: convId, conv_found: true, continued: false, press_fallback_selected: pressFallbackSelected))
    }
    usleep(120_000)

    guard let wCheck = getMainWindow(axApp) else {
        finishContinue(JSONResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", conv_id: convId, continued: false))
    }

    let contentRoot = findContentContainer(wCheck) ?? wCheck
    if axFind(contentRoot, maxDepth: 16, pred: isStopActionButton) != nil {
        finishContinue(JSONResult(ok: true, code: 0, message: "正文检测到 stop_button，会话仍在进行中，跳过续跑", mount_dir: mountCanonical, conv_id: convId, conv_found: true, in_progress: true, sidebar_busy: false, has_stop_button: true, sidebar_desc: descNow, continued: false, press_fallback_selected: pressFallbackSelected))
    }

    if findBackupLimitContinueButton(wCheck) != nil {
        if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
            finishContinue(JSONResult(ok: true, code: 0, message: "切入会话发现备份上限提示并已后台点击继续", mount_dir: mountCanonical, backup_skipped: true, conv_id: convId, conv_found: true, in_progress: true, sidebar_busy: false, has_stop_button: false, sidebar_desc: descNow, continued: false, press_fallback_selected: pressFallbackSelected))
        }
    }

    if !conversationMatchesMountOrProject(wCheck, convId: convId, projectCanonical: projCanonical, mountCanonical: mountCanonical) {
        finishContinue(JSONResult(ok: false, code: 13, error: "防串话护栏拦截：会话 \(convId) 未匹配本件目录 \(projCanonical) / \(mountCanonical)", mount_dir: mountCanonical, conv_id: convId, conv_found: true, in_progress: false, continued: false, press_fallback_selected: pressFallbackSelected))
    }

    if !isConversationIdleAndReady(wCheck) {
        finishContinue(JSONResult(ok: false, code: 14, error: "会话 \(convId) 当前输入框不可用", mount_dir: mountCanonical, conv_id: convId, conv_found: true, in_progress: false, continued: false, press_fallback_selected: pressFallbackSelected))
    }

    var finalModel = normalizeCanonicalModel(readCurrentModelName(axApp) ?? "")
    var requestedModelOut: String? = nil
    var modelChanged = false
    var modelDowngraded = false
    var downgradeReason: String? = nil
    var quotaResetHint: String? = nil
    if !targetModel.isEmpty {
        let mRes = selectModelWithFallback(axApp, targetModel: targetModel)
        finalModel = mRes.actualModel
        requestedModelOut = mRes.requestedModel
        modelChanged = mRes.changed
        modelDowngraded = mRes.downgraded
        downgradeReason = mRes.downgradeReason
        quotaResetHint = mRes.quotaResetHint
    }

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: true)
    if !sent.ok {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "在原会话发送提示失败",
            mount_dir: mountCanonical,
            backup_skipped: sent.backupSkipped,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged,
            requested_model: requestedModelOut,
            actual_model: finalModel,
            model_downgraded: modelDowngraded,
            downgrade_reason: downgradeReason,
            quota_reset_hint: quotaResetHint
        ))
    }

    finishContinue(JSONResult(
        ok: true,
        code: 0,
        message: pressFallbackSelected ? "会话已处于选中态，已在原会话发送提示" : "已在原会话发送提示",
        mount_dir: mountCanonical,
        backup_skipped: sent.backupSkipped,
        conv_id: convId,
        conv_found: true,
        in_progress: false,
        sidebar_busy: false,
        has_stop_button: false,
        sidebar_desc: descNow,
        continued: true,
        press_fallback_selected: pressFallbackSelected,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged,
        requested_model: requestedModelOut,
        actual_model: finalModel,
        model_downgraded: modelDowngraded,
        downgrade_reason: downgradeReason,
        quota_reset_hint: quotaResetHint
    ))
}

// MARK: stop-conv / click-stop (D1: Deny confirmation cards on cancel to eliminate write-after-cancel)

if cmd == "stop-conv" || cmd == "click-stop" {
    var convId = ""
    var waitSec: Double = 8.0
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--wait-sec", i + 1 < args.count { if let v = Double(args[i + 1]), v > 0 { waitSec = v }; i += 2 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else { i += 1 }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "\(cmd) 需要 --conv-id 参数", stopped: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法停止会话", conv_id: convId, stopped: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    guard ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: false) != nil, ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let g = guardObj.finish()
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法停止会话", foreground_sec: g.foregroundSec, prev_app: g.prevAppName, conv_id: convId, stopped: false))
    }
    dismissStaleDialogs(axApp)
    // Prefer top screen first to avoid unnecessary scrolling
    let mw0 = getMainWindow(axApp)
    let scrollBefore = mw0.flatMap { readSidebarScrollPos($0) }
    var search = SidebarScrollSearchResult(item: mw0.flatMap { findSidebarConversationById($0, convId: convId) }, scrolled: false, scrollBefore: scrollBefore)
    if search.item == nil {
        search = findSidebarConversationWithScroll(axApp, convId: convId)
    }

    func finishStop(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        out.desktop_restored = g.desktopRestored
        emitAndExit(out)
    }

    guard let foundItem = search.item else {
        finishStop(JSONResult(ok: false, code: 13, error: "侧边栏未找到会话 \(convId)，无法停止", conv_id: convId, conv_found: false, in_progress: false, stopped: false))
    }
    let btnNow = foundItem.element
    let sel0 = isElementOrRowSelected(btnNow)
    if !(sel0.btnSelected || sel0.btnValueSelected || sel0.parentRowSelected) {
        axPress(btnNow)
        let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
            guard let mw = getMainWindow(axApp),
                  let current = findSidebarConversationById(mw, convId: convId) else { return false }
            let st = isElementOrRowSelected(current.element)
            return st.btnSelected || st.btnValueSelected || st.parentRowSelected
        }
        guard selected else {
            finishStop(JSONResult(ok: false, code: 14, error: "未确认已切到目标会话", conv_id: convId, stopped: false))
        }
    }
    usleep(120_000)
    guard let mw = getMainWindow(axApp) else {
        finishStop(JSONResult(ok: false, code: 11, error: "切换会话后主窗口句柄失效", conv_id: convId, conv_found: true, stopped: false))
    }
    let stopRoot = findContentContainer(mw) ?? mw
    let stopDepth = (stopRoot === mw) ? 18 : 14
    let stopBtn = axFind(stopRoot, maxDepth: stopDepth, pred: isStopActionButton)
    let cardsBefore = findConfirmationCards(mw)
    let descBefore = findSidebarConversationById(mw, convId: convId)?.desc ?? axString(btnNow, kAXDescriptionAttribute)

    // Fix ghost writes: must check BOTH stop_button, confirmation cards, AND isSidebarItemBusyOrNeedsAttention!
    if stopBtn == nil && cardsBefore.isEmpty && !isSidebarItemBusyOrNeedsAttention(descBefore) {
        finishStop(JSONResult(ok: true, code: 0, message: "会话已处于停止状态", conv_id: convId, conv_found: true, in_progress: false, needs_attention: false, sidebar_busy: false, has_stop_button: false, sidebar_desc: descBefore, stopped: true))
    }

    var deniedLabel: String? = nil
    if !cardsBefore.isEmpty || isSidebarItemNeedsAttention(descBefore) {
        _ = waitUntil(timeoutSec: 1.0, intervalMs: 60) {
            guard let wNow = getMainWindow(axApp) else { return false }
            if let lbl = denyToolConfirmation(wNow) {
                deniedLabel = lbl
                return true
            }
            return findConfirmationCards(wNow).isEmpty && !isSidebarItemNeedsAttention(findSidebarConversationById(wNow, convId: convId)?.desc ?? "")
        }
    }

    if let wMid = getMainWindow(axApp),
       let sbtn = axFind(findContentContainer(wMid) ?? wMid, maxDepth: 16, pred: isStopActionButton) {
        let perr = axPress(sbtn)
        if perr != .success && deniedLabel == nil {
            finishStop(JSONResult(ok: false, code: 14, error: "点击 stop_button 失败（AXError \(perr.rawValue)）", conv_id: convId, conv_found: true, in_progress: true, has_stop_button: true, stopped: false))
        }
    }

    let stoppedOk = waitUntil(timeoutSec: waitSec, intervalMs: 150) {
        guard let wNow = getMainWindow(axApp) else { return false }
        let rootNow = findContentContainer(wNow) ?? wNow
        let hasStopNow = axFind(rootNow, maxDepth: 16, pred: isStopActionButton) != nil
        let hasCardsNow = !findConfirmationCards(wNow).isEmpty
        if hasCardsNow {
            _ = denyToolConfirmation(wNow)
            return false
        }
        let descNow = findSidebarConversationById(wNow, convId: convId)?.desc ?? axString(btnNow, kAXDescriptionAttribute)
        return !hasStopNow && !isSidebarItemBusyOrNeedsAttention(descNow)
    }
    let descAfter = getMainWindow(axApp).flatMap { findSidebarConversationById($0, convId: convId)?.desc } ?? axString(btnNow, kAXDescriptionAttribute)
    if stoppedOk {
        let msg = deniedLabel != nil ? "已点击确认卡「\(deniedLabel!)」并确认会话停下" : "已点击停止并确认会话停下"
        finishStop(JSONResult(ok: true, code: 0, message: msg, conv_id: convId, conv_found: true, in_progress: false, needs_attention: false, sidebar_busy: false, has_stop_button: false, sidebar_desc: descAfter, stopped: true))
    }
    finishStop(JSONResult(ok: false, code: 14, error: "点击停止/拒绝后等待 \(String(format: "%.1f", waitSec))s 超时，会话仍未完全停止", conv_id: convId, conv_found: true, in_progress: isSidebarItemBusy(descAfter), needs_attention: isSidebarItemNeedsAttention(descAfter), sidebar_busy: isSidebarItemBusy(descAfter), has_stop_button: true, sidebar_desc: descAfter, stopped: false))
}

// MARK: rename-conv (D3: Row-Scoped Subtree Isolation & Pinned Protection)

if cmd == "rename-conv" {
    var convId = ""
    var newTitle = ""
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--title", i + 1 < args.count { newTitle = args[i + 1]; i += 2 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else { i += 1 }
    }
    newTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if convId.isEmpty || newTitle.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "rename-conv 需要 --conv-id 与 --title 参数", renamed: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法重命名会话", conv_id: convId, renamed: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    guard ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: false) != nil, ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let g = guardObj.finish()
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法重命名会话", foreground_sec: g.foregroundSec, prev_app: g.prevAppName, conv_id: convId, renamed: false))
    }
    dismissStaleDialogs(axApp)
    let mw0 = getMainWindow(axApp)
    let scrollBefore = mw0.flatMap { readSidebarScrollPos($0) }
    var search = SidebarScrollSearchResult(item: mw0.flatMap { findSidebarConversationById($0, convId: convId) }, scrolled: false, scrollBefore: scrollBefore)
    if search.item == nil {
        search = findSidebarConversationWithScroll(axApp, convId: convId)
    }

    func finishRename(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        out.desktop_restored = g.desktopRestored
        emitAndExit(out)
    }

    guard search.item != nil else {
        finishRename(JSONResult(ok: false, code: 13, error: "侧边栏未找到会话 \(convId)，无法重命名", conv_id: convId, conv_found: false, renamed: false))
    }

    guardObj.prepareForMenuInteraction()
    let ren = renameConversationInRow(axApp, convId: convId, newTitle: newTitle, fastInline: false)
    if ren.protectedPinned {
        finishRename(JSONResult(ok: false, code: 18, error: ren.error, conv_id: convId, conv_found: true, sidebar_desc: ren.descAfter, renamed: false, protected_pinned: true))
    }
    if !ren.ok {
        finishRename(JSONResult(ok: false, code: 14, error: ren.error ?? "重命名会话失败", conv_id: convId, conv_found: true, sidebar_desc: ren.descAfter, renamed: false))
    }
    finishRename(JSONResult(
        ok: true,
        code: 0,
        message: "已重命名会话",
        conv_id: convId,
        conv_found: true,
        sidebar_desc: ren.descAfter,
        renamed: true,
        conv_title: newTitle
    ))
}

// MARK: delete-conv (D4: For Idle Whitelisted Pruning Only; 100% Protects Pinned & Active)

if cmd == "delete-conv" {
    var convId = ""
    var keepCornerActive = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count { convId = args[i + 1]; i += 2 }
        else if args[i] == "--keep-corner-active" { keepCornerActive = true; i += 1 }
        else { i += 1 }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "delete-conv 需要 --conv-id 参数", deleted: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法删除会话", conv_id: convId, deleted: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let guardObj = BackgroundWindowGuard(app: app, axApp: axApp, mw: getMainWindow(axApp), keepHidden: !keepCornerActive, keepCornerActive: keepCornerActive)
    guard ensureMainWindow(axApp, app: app, stealthCorner: true, allowNewChatFallback: false) != nil, ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let g = guardObj.finish()
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口或侧边栏，无法删除会话", foreground_sec: g.foregroundSec, prev_app: g.prevAppName, conv_id: convId, deleted: false))
    }
    dismissStaleDialogs(axApp)
    let search = findSidebarConversationWithScroll(axApp, convId: convId)

    func finishDelete(_ res: JSONResult) -> Never {
        var out = res
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        let g = guardObj.finish()
        out.foreground_sec = g.foregroundSec
        out.prev_app = g.prevAppName
        out.desktop_restored = g.desktopRestored
        emitAndExit(out)
    }

    guard let foundItem = search.item else {
        finishDelete(JSONResult(ok: true, code: 0, message: "侧边栏已不存在该会话", conv_id: convId, conv_found: false, deleted: false))
    }
    if isSidebarConvPinned(foundItem) {
        finishDelete(JSONResult(ok: false, code: 18, error: "会话 \(convId) 已置顶（已固定），100% 保护拒绝删除", conv_id: convId, conv_found: true, sidebar_desc: foundItem.desc, deleted: false, protected_pinned: true))
    }
    if isSidebarItemBusyOrNeedsAttention(foundItem.desc) {
        finishDelete(JSONResult(ok: false, code: 18, error: "会话 \(convId) 正在运行或等待确认中，拒绝删除", conv_id: convId, conv_found: true, in_progress: isSidebarItemBusy(foundItem.desc), needs_attention: isSidebarItemNeedsAttention(foundItem.desc), sidebar_desc: foundItem.desc, deleted: false))
    }

    guardObj.prepareForMenuInteraction()
    let btnNow = getMainWindow(axApp).flatMap { findSidebarConversationById($0, convId: convId)?.element } ?? foundItem.element

    let menuOutcome = withSidebarConversationContextMenu(axApp, btnNow: btnNow, convId: convId) { menu -> (ok: Bool, err: String?) in
        guard let delItem = findMenuItemMatching(menu, pred: isDeleteMenuItem) else {
            _ = axCancel(menu)
            return (false, "侧边栏会话菜单未找到「删除/Delete」菜单项")
        }
        let err = axPress(delItem)
        if err != .success {
            _ = axCancel(menu)
            return (false, "点击删除菜单项失败（AXError \(err.rawValue)）")
        }
        return (true, nil)
    }

    if !menuOutcome.ok || menuOutcome.value?.ok != true {
        finishDelete(JSONResult(ok: false, code: 14, error: menuOutcome.value?.err ?? menuOutcome.error ?? "打开删除菜单失败", conv_id: convId, conv_found: true, deleted: false))
    }

    // Handle confirmation dialog / sheet if shown
    let goneOrSheet = waitUntil(timeoutSec: 2.5, intervalMs: 40) {
        guard let mw = getMainWindow(axApp) else { return false }
        if let sheet = findModalSheetOrDialog(mw, includePopover: false) {
            if let confirmBtn = axFind(sheet, maxDepth: 6, pred: {
                guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
                return isDeleteConfirmButton(
                    id: axString($0, "AXIdentifier"),
                    title: axString($0, kAXTitleAttribute),
                    desc: axString($0, kAXDescriptionAttribute),
                    enabled: axBool($0, kAXEnabledAttribute)
                )
            }) {
                _ = axPress(confirmBtn)
                return true
            }
        }
        return findSidebarConversationById(mw, convId: convId) == nil
    }

    let disappeared = waitUntil(timeoutSec: 2.5, intervalMs: 50) {
        guard let mw = getMainWindow(axApp) else { return false }
        return findSidebarConversationById(mw, convId: convId) == nil
    }

    if goneOrSheet && disappeared {
        finishDelete(JSONResult(ok: true, code: 0, message: "已从侧边栏删除自动化会话", conv_id: convId, conv_found: true, deleted: true))
    }
    finishDelete(JSONResult(ok: false, code: 14, error: "点击删除后未能确认会话 \(convId) 已从侧边栏移除", conv_id: convId, conv_found: true, deleted: false))
}

// MARK: read-model

if cmd == "read-model" {
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法读取模型档位", model_readable: false))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard getMainWindow(axApp) != nil else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "未能读取 Gemini 主窗口，无法读取模型档位", model_readable: false))
    }
    if let raw = readCurrentModelName(axApp) {
        let norm = normalizeCanonicalModel(raw)
        emitAndExit(JSONResult(ok: true, code: 0, message: "读取到模型档位控件（raw=\(raw)）", model_tier: norm, model_readable: true, actual_model: norm))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: "AX 树未暴露模型档位控件", model_readable: false))
}

emitAndExit(JSONResult(ok: false, code: 2, error: "未知子命令：\(cmd)"))
