import AppKit
import CoreServices

/// Chrome registers the same bundle ID for independently launched instances.
/// Send its documented scripting events to each running process explicitly.
enum ChromeMediaEvents {
    private typealias Descriptor = NSAppleEventDescriptor
    private static let windowClass = code("cwin")
    private static let tabClass = code("CrTb")
    private static let urlProperty = code("URL ")
    private static let idProperty = code("ID  ")
    // Chromium's scripting error for “Allow JavaScript from Apple Events” being off.
    private static let javaScriptUnsupported = 12

    struct TabReference: Equatable {
        let pid: pid_t
        let windowID: Int
        let tabID: Int

        init(pid: pid_t, windowID: Int, tabID: Int) {
            self.pid = pid
            self.windowID = windowID
            self.tabID = tabID
        }

        init?(_ text: String) {
            let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3, let pid = pid_t(parts[0]), pid > 0,
                  let windowID = Int(parts[1]), let tabID = Int(parts[2]) else { return nil }
            self.init(pid: pid, windowID: windowID, tabID: tabID)
        }

        var string: String { "\(pid)/\(windowID)/\(tabID)" }
    }

    private static var processes: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: BrowserMedia.Browser.chrome.bundleID)
            .filter { !$0.isTerminated }
            .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
    }

    static func permission(askIfNeeded: Bool) -> BrowserMedia.Permission {
        let candidates = processes
        guard !candidates.isEmpty else { return .browserNotRunning }
        let statuses = candidates.map { permission(for: $0.processIdentifier) }
        if askIfNeeded, let index = statuses.firstIndex(of: .notDetermined) {
            let target = Descriptor(processIdentifier: candidates[index].processIdentifier)
            return BrowserMedia.automationPermission(to: target, askIfNeeded: true)
        }
        return statuses.reduce(.unknown, preferredPermission)
    }

    private static func permission(for pid: pid_t) -> BrowserMedia.Permission {
        BrowserMedia.automationPermission(to: Descriptor(processIdentifier: pid), askIfNeeded: false)
    }

    private static func preferredPermission(_ lhs: BrowserMedia.Permission, _ rhs: BrowserMedia.Permission) -> BrowserMedia.Permission {
        let order: [BrowserMedia.Permission] = [.granted, .notDetermined, .denied, .browserNotRunning, .unknown]
        return order.first { $0 == lhs || $0 == rhs } ?? .unknown
    }

    /// Scan only supported tabs. Chrome applies the URL filters before returning
    /// any tab data, so unrelated URLs and tab titles never leave the browser.
    static func scan() -> (BrowserMedia.Scan, BrowserMedia.Permission) {
        var scan = BrowserMedia.Scan()
        var status = BrowserMedia.Permission.browserNotRunning
        for process in processes {
            let pid = process.processIdentifier
            let access = permission(for: pid)
            status = preferredPermission(status, access)
            guard access == .granted else { continue }
            let target = Descriptor(processIdentifier: pid)
            let deadline = ProcessInfo.processInfo.systemUptime + Double(BrowserMedia.scanTimeout)
            do {
                let count = try send(to: target, event: code("cnte"), object: .null(),
                                     argument: (code("kocl"), Descriptor(typeCode: windowClass)), deadline: deadline)?.int32Value ?? 0
                for index in 0..<max(0, count) {
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw EventError(code: -1712) }
                    let window = object(windowClass, form: UInt32(formAbsolutePosition), selector: Descriptor(int32: index + 1), in: .null())
                    do {
                        try scanWindow(window, pid: pid, target: target, deadline: deadline, scan: &scan)
                    } catch {
                        scan.scanError = scan.scanError ?? (error as NSError).code
                    }
                }
            } catch {
                scan.scanError = scan.scanError ?? (error as NSError).code
            }
        }
        return (scan, status)
    }

    private static func scanWindow(_ window: Descriptor, pid: pid_t, target: Descriptor,
                                   deadline: TimeInterval, scan: inout BrowserMedia.Scan) throws {
        let matchingTabs = object(tabClass, form: UInt32(formTest), selector: mediaURLFilter, in: window)
        let reply = try get(idProperty, of: matchingTabs, target: target, deadline: deadline)
        let tabIDs = list(reply).compactMap { $0.stringValue.flatMap(Int.init) }
        guard !tabIDs.isEmpty,
              let windowID = try get(idProperty, of: window, target: target, deadline: deadline)?.stringValue.flatMap(Int.init)
        else { return }
        for tabID in tabIDs {
            let ref = TabReference(pid: pid, windowID: windowID, tabID: tabID)
            let tab = tabObject(ref)
            // A filter result may have navigated or moved before it is read.
            let rawURL: String?
            do {
                rawURL = try get(urlProperty, of: tab, target: target, deadline: deadline)?.stringValue
            } catch let error as NSError where error.code == Int(errAENoSuchObject) {
                continue // The tab closed or moved after the filter ran.
            }
            guard let rawURL, let site = BrowserMedia.site(for: rawURL) else { continue }
            scan.supportedTabCount += 1
            if site == .youtubeMusic { scan.musicTabCount += 1 }
            do {
                guard let js = try execute(BrowserMedia.readJS, site: site, in: tab, target: target, deadline: deadline),
                      js != "blocked" else { continue }
                if let state = BrowserMedia.parseState(js, browser: .chrome, ref: ref.string, site: site, tabTitle: "") {
                    scan.tabs.append(state)
                    continue
                }
                // A real player can briefly have no Media Session title.
                let payload = try? JSONSerialization.jsonObject(with: Data(js.utf8)) as? [String: Any]
                guard payload?["h"] as? Bool == true else { continue }
                let title = try get(code("pnam"), of: tab, target: target, deadline: deadline)?.stringValue ?? ""
                if let state = BrowserMedia.parseState(js, browser: .chrome, ref: ref.string, site: site, tabTitle: title) {
                    scan.tabs.append(state)
                }
            } catch let error as NSError {
                switch error.code {
                case javaScriptUnsupported: scan.issue = .javascriptDisabled
                case Int(errAEEventNotPermitted): scan.issue = .automationDenied
                case Int(errAENoSuchObject): break
                default: scan.unreadableCount += 1
                }
            }
        }
    }

    /// Read or control the exact tab from the scan. Check the current site
    /// again inside the browser before touching the player.
    static func run(ref: String, site: BrowserMedia.Site, command: String? = nil) -> String? {
        guard let ref = TabReference(ref), processes.contains(where: { $0.processIdentifier == ref.pid }),
              permission(for: ref.pid) == .granted else { return "gone" }
        let target = Descriptor(processIdentifier: ref.pid)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(command == nil ? 1 : BrowserMedia.controlTimeout)
        let tab = tabObject(ref)
        do {
            let js = command ?? BrowserMedia.readJS
            guard let result = try execute(js, site: site, in: tab, target: target, deadline: deadline) else { return nil }
            if result == "blocked" { return result }
            if command == nil { return "ok" + BrowserMedia.fieldSeparator + result }
            let readBack = (try? execute(BrowserMedia.readJS, site: site, in: tab, target: target, deadline: deadline)) ?? ""
            return result + BrowserMedia.fieldSeparator + readBack
        } catch let error as NSError where error.code == -1728 || error.code == -600 {
            return "gone"
        } catch {
            // A command may already have run when its reply failed.
            return nil
        }
    }

    private static func execute(_ js: String, site: BrowserMedia.Site, in tab: Descriptor,
                                target: Descriptor, deadline: TimeInterval) throws -> String? {
        try send(to: target, suite: code("CrSu"), event: code("ExJa"), object: tab,
                 argument: (code("JvSc"), Descriptor(string: BrowserMedia.scopedJavaScript(js, site: site))),
                 deadline: deadline)?.stringValue
    }

    private static var mediaURLFilter: Descriptor {
        let terms = Descriptor.list()
        let examined = Descriptor(descriptorType: code("exmn"), data: Data()) ?? .null()
        for (index, prefix) in BrowserMedia.allowedPrefixes.enumerated() {
            let comparison = Descriptor.record()
            comparison.setDescriptor(property(urlProperty, of: examined), forKeyword: code("obj1"))
            comparison.setDescriptor(Descriptor(string: prefix), forKeyword: code("obj2"))
            comparison.setDescriptor(Descriptor(enumCode: code("bgwt")), forKeyword: code("relo"))
            terms.insert(comparison.coerce(toDescriptorType: UInt32(typeCompDescriptor)) ?? comparison, at: index + 1)
        }
        let filter = Descriptor.record()
        filter.setDescriptor(Descriptor(enumCode: UInt32(kAEOR)), forKeyword: UInt32(keyAELogicalOperator))
        filter.setDescriptor(terms, forKeyword: UInt32(keyAELogicalTerms))
        return filter.coerce(toDescriptorType: UInt32(typeLogicalDescriptor)) ?? filter
    }

    private static func tabObject(_ ref: TabReference) -> Descriptor {
        let window = object(windowClass, form: UInt32(formUniqueID), selector: Descriptor(string: String(ref.windowID)), in: .null())
        return object(tabClass, form: UInt32(formUniqueID), selector: Descriptor(string: String(ref.tabID)), in: window)
    }

    private static func get(_ key: UInt32, of parent: Descriptor, target: Descriptor, deadline: TimeInterval) throws -> Descriptor? {
        try send(to: target, event: UInt32(kAEGetData), object: property(key, of: parent), deadline: deadline)
    }

    private static func property(_ key: UInt32, of parent: Descriptor) -> Descriptor {
        object(UInt32(cProperty), form: UInt32(formPropertyID), selector: Descriptor(typeCode: key), in: parent)
    }

    private static func object(_ desired: UInt32, form: UInt32, selector: Descriptor, in parent: Descriptor) -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: desired), forKeyword: UInt32(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: form), forKeyword: UInt32(keyAEKeyForm))
        record.setDescriptor(selector, forKeyword: UInt32(keyAEKeyData))
        record.setDescriptor(parent, forKeyword: UInt32(keyAEContainer))
        return record.coerce(toDescriptorType: UInt32(typeObjectSpecifier)) ?? record
    }

    private static func list(_ descriptor: Descriptor?) -> [Descriptor] {
        guard let descriptor else { return [] }
        guard descriptor.descriptorType == UInt32(typeAEList) else { return [descriptor] }
        return (0..<descriptor.numberOfItems).compactMap { descriptor.atIndex($0 + 1) }
    }

    private static func send(to target: Descriptor, suite: UInt32 = UInt32(kAECoreSuite), event id: UInt32, object: Descriptor,
                             argument: (UInt32, Descriptor)? = nil, deadline: TimeInterval) throws -> Descriptor? {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw EventError(code: -1712) }
        let event = Descriptor(eventClass: suite, eventID: id, targetDescriptor: target, returnID: -1, transactionID: 0)
        event.setParam(object, forKeyword: UInt32(keyDirectObject))
        if let (key, value) = argument { event.setParam(value, forKeyword: key) }
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: min(1, remaining))
        if let error = reply.paramDescriptor(forKeyword: UInt32(keyErrorNumber)), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value),
                          userInfo: reply.paramDescriptor(forKeyword: UInt32(keyErrorString))?.stringValue.map { [NSLocalizedDescriptionKey: $0] })
        }
        return reply.paramDescriptor(forKeyword: UInt32(keyDirectObject))
    }

    private struct EventError: Error, CustomNSError {
        let code: Int
        var errorCode: Int { code }
    }

    private static func code(_ value: String) -> UInt32 {
        value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
