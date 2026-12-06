import AppKit
import Carbon

enum PhotosLocator {
    private static let bundleIdentifier = "com.apple.Photos"

    @MainActor static func reveal(_ identifier: String) async throws {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            throw RevealError.unavailable
        }
        let application: NSRunningApplication
        do {
            application = try await workspace.openApplication(at: url, configuration: .init())
        } catch {
            throw RevealError.unavailable
        }
        let pid = application.processIdentifier
        try await Task.detached(priority: .userInitiated) {
            let event = try spotlightEvent(identifier: identifier, pid: pid)
            let reply: NSAppleEventDescriptor
            do {
                reply = try event.sendEvent(options: [.waitForReply, .canInteract], timeout: 60)
            } catch {
                throw RevealError.appleEvent((error as NSError).code)
            }
            if let status = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, status != 0 {
                throw RevealError.appleEvent(Int(status))
            }
        }.value
    }

    // Photos.sdef defines IPXS/spot, and its media item's ID is the PhotoKit localIdentifier.
    static func spotlightEvent(identifier: String, pid: pid_t) throws -> NSAppleEventDescriptor {
        let item = NSAppleEventDescriptor.record()
        item.setDescriptor(.init(typeCode: 0x49506D69), forKeyword: AEKeyword(keyAEDesiredClass)) // IPmi
        item.setDescriptor(.init(enumCode: OSType(formUniqueID)), forKeyword: AEKeyword(keyAEKeyForm))
        item.setDescriptor(.init(string: identifier), forKeyword: AEKeyword(keyAEKeyData))
        item.setDescriptor(.null(), forKeyword: AEKeyword(keyAEContainer))
        guard let mediaItem = item.coerce(toDescriptorType: typeObjectSpecifier) else {
            throw RevealError.unavailable
        }
        let event = NSAppleEventDescriptor(eventClass: 0x49505853, eventID: 0x73706F74, // IPXS/spot
                                           targetDescriptor: .init(processIdentifier: pid),
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(mediaItem, forKeyword: keyDirectObject)
        return event
    }

    private enum RevealError: LocalizedError {
        case unavailable
        case appleEvent(Int)

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "无法打开照片 App。"
            case .appleEvent(Int(errAEEventNotPermitted)):
                return "请在系统设置 → 隐私与安全性 → 自动化中，允许 PhotoMatch 控制照片 App。"
            case .appleEvent(Int(errAENoSuchObject)):
                return "当前打开的照片图库找不到这张照片，请确认已切换到搜索时使用的图库。"
            case .appleEvent:
                return "照片 App 未能定位这张照片。请确认图库已打开后再试。"
            }
        }
    }
}
