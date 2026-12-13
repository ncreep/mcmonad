import AppKit
import ApplicationServices
import Foundation
import os

// Private API declarations via @_silgen_name (same approach as OmniWM)
@_silgen_name("GetProcessForPID")
private func getProcessForPID(_ pid: pid_t, _ psn: inout ProcessSerialNumber) -> OSStatus

@_silgen_name("_SLPSSetFrontProcessWithOptions")
private func _SLPSSetFrontProcessWithOptions(
    _ psn: inout ProcessSerialNumber,
    _ wid: UInt32,
    _ mode: UInt32
) -> OSStatus

@_silgen_name("SLPSPostEventRecordTo")
private func SLPSPostEventRecordTo(
    _ psn: inout ProcessSerialNumber,
    _ bytes: UnsafeMutablePointer<UInt8>
) -> OSStatus

// _AXUIElementGetWindow is declared in AXWindowService.swift

/// kCPSUserGenerated mode flag
private let kCPSUserGenerated: UInt32 = 0x200

// MARK: - WindowFocus

enum WindowFocus {
    static func focus(windowId: UInt32, pid: pid_t) {
        focusWindow(pid: pid, windowId: windowId)
    }

    /// The window macOS currently considers focused: the frontmost
    /// application's AX focused window, mapped back to a CGWindowID via
    /// _AXUIElementGetWindow. Returns nil when it can't be resolved (no
    /// frontmost app, no focused window, or the element has no window id).
    /// Shared by the "jump to active window" query and the window-search
    /// panel's Esc-restores-focus path.
    static func frontmostFocusedWindow() -> (windowId: UInt32, pid: pid_t)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                appElement,
                kAXFocusedWindowAttribute as CFString,
                &focusedRef
              ) == .success,
              let focused = focusedRef,
              CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        let element = unsafeDowncast(focused as AnyObject, to: AXUIElement.self)
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &wid) == .success else { return nil }
        return (UInt32(wid), pid)
    }

    static func focusWindow(pid: pid_t, windowId: UInt32) {
        let tHash = TitleHash.hash(windowId: windowId, pid: pid)

        // Step 1: Set front process with private API
        var psn = ProcessSerialNumber()
        let psnStatus = getProcessForPID(pid, &psn)
        guard psnStatus == noErr else {
            FocusLog.emit(source: .cmdFocusSLPS, windowId: windowId, pid: pid,
                          tHash: tHash,
                          result: "getProcessForPID-failed", extra: "osStatus=\(psnStatus)")
            return
        }
        let slpsStatus = _SLPSSetFrontProcessWithOptions(&psn, windowId, kCPSUserGenerated)
        FocusLog.emit(source: .cmdFocusSLPS, windowId: windowId, pid: pid,
                      tHash: tHash,
                      result: slpsStatus == noErr ? "ok" : "err",
                      extra: "osStatus=\(slpsStatus)")

        // Step 2: Post synthetic key-window events
        makeKeyWindow(psn: &psn, windowId: windowId)
        FocusLog.emit(source: .cmdFocusKey, windowId: windowId, pid: pid,
                      tHash: tHash, result: "ok")

        // Step 3: Raise the window via Accessibility
        let raiseResult = raiseWindow(pid: pid, windowId: windowId)
        FocusLog.emit(source: .cmdFocusRaise, windowId: windowId, pid: pid,
                      tHash: tHash, result: raiseResult)

        // Step 4: activate last — this fires the OS activation notification that
        // external AX observers react to, so doing it last gives the app time to
        // update its own focus state first
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "already-frontmost")
        } else if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "ok")
        } else {
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "no-running-app")
        }
    }

    // MARK: - AXRaise

    /// Returns a short result tag for FocusLog: "ok", "ax-windows-failed",
    /// "wid-not-found-among-N", etc. Caller logs.
    private static func raiseWindow(pid: pid_t, windowId: UInt32) -> String {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let fetchStart = Date()
        let fetchStatus = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsRef
        )
        let fetchMs = Date().timeIntervalSince(fetchStart) * 1000
        guard fetchStatus == .success,
        let windows = windowsRef as? [AXUIElement] else {
            if fetchMs > 15 {
                logStderr("DIAG slow AX windows-fetch: pid=\(pid) ms=\(Int(fetchMs)) result=failed\n")
            }
            return "ax-windows-failed"
        }
        if fetchMs > 15 {
            logStderr("DIAG slow AX windows-fetch: pid=\(pid) ms=\(Int(fetchMs)) count=\(windows.count)\n")
        }

        for window in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(window, &wid) == .success,
               wid == CGWindowID(windowId) {
                let raiseStart = Date()
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                let raiseMs = Date().timeIntervalSince(raiseStart) * 1000
                if raiseMs > 15 {
                    logStderr("DIAG slow AX raise-action: pid=\(pid) wid=\(windowId) ms=\(Int(raiseMs))\n")
                }
                return "ok"
            }
        }
        return "wid-not-found-among-\(windows.count)"
    }

    // MARK: - Synthetic key-window events

    private static func makeKeyWindow(
        psn: inout ProcessSerialNumber,
        windowId: UInt32
    ) {
        var eventBytes = [UInt8](repeating: 0, count: 0xF8)

        eventBytes[0x04] = 0xF8

        for i in 0x20 ..< 0x30 {
            eventBytes[i] = 0xFF
        }

        eventBytes[0x3A] = 0x10

        withUnsafeBytes(of: windowId) { ptr in
            eventBytes[0x3C] = ptr[0]
            eventBytes[0x3D] = ptr[1]
            eventBytes[0x3E] = ptr[2]
            eventBytes[0x3F] = ptr[3]
        }

        eventBytes[0x08] = 0x01
        _ = SLPSPostEventRecordTo(&psn, &eventBytes)

        eventBytes[0x08] = 0x02
        _ = SLPSPostEventRecordTo(&psn, &eventBytes)

        // DIAGNOSTIC: the synthetic events above are only delivered once the
        // target app's own run loop drains its event queue, which macOS may
        // throttle while the window is still occluded. Poll the window's
        // on-screen flag to see whether it stays occluded for however long
        // the delayed second activation notification takes to show up.
        watchOcclusion(windowId: windowId)
    }

    /// DIAGNOSTIC: logs kCGWindowIsOnscreen transitions for `windowId` for a
    /// few seconds after a synthetic key-window post, to correlate against
    /// the delayed second NSWorkspace activation seen in Main.hs's DIAG logs.
    private static func watchOcclusion(windowId: UInt32, sample: Int = 0, lastOnscreen: Bool? = nil) {
        guard sample < 80 else { return } // 80 * 200ms = 16s
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowId)) as? [[String: Any]]
        let onscreen = (info?.first?[kCGWindowIsOnscreen as String] as? Bool) ?? false
        if onscreen != lastOnscreen {
            logStderr("DIAG occlusion wid=\(windowId) sample=\(sample) onscreen=\(onscreen)\n")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            watchOcclusion(windowId: windowId, sample: sample + 1, lastOnscreen: onscreen)
        }
    }
}
