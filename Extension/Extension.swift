import AppKit
import ExtensionFoundation
import IOSurface
import Metal
import os
import QuartzCore

// The wallpaper as WallpaperAgent sees it: it asks for a surface, hosts the layer it is given, says what
// is chosen in System Settings. How to talk to it was learnt from Phosphene (MIT, see LICENSE-Phosphene).

private let logger = Logger(subsystem: "local.flipper.wallpaper", category: "extension")
func log(_ s: String) { logger.notice("\(s, privacy: .public)") }

@main
final class FlipperExtension: NSObject, AppExtension {
    override required init() {
        super.init()
        if dlopen("/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework/WallpaperExtensionKit", RTLD_LAZY) == nil {
            log("no WallpaperExtensionKit: \(String(cString: dlerror()))")
        }
        log("started")
    }
    var configuration: some AppExtensionConfiguration { WallpaperConfiguration() }
}

struct WallpaperConfiguration: AppExtensionConfiguration {
    nonisolated(unsafe) static var told = false
    static let types = ["WallpaperIDXPC", "WallpaperCreationRequestXPC", "WallpaperUpdateRequestXPC", "WallpaperRemoteContextXPC",
                        "WallpaperSnapshotXPC", "WallpaperContentTypeSetXPC", "WallpaperChoiceIDXPC", "WallpaperChoiceIDsXPC",
                        "WallpaperExtensionChoiceRequestXPC", "WallpaperChoiceRequestAdditionResultXPC", "WallpaperDebugRequestXPC",
                        "WallpaperDebugResponseXPC", "WallpaperMigrationVersionXPC", "WallpaperSettingsViewModelsXPC", "AuditTokenXPC"]

    func accept(connection: NSXPCConnection) -> Bool {
        let i = NSXPCInterface(with: (any WallpaperExtensionXPCProtocol).self)
        let all = NSMutableSet(array: [NSString.self, NSNumber.self, NSData.self, NSArray.self, NSDictionary.self, NSURL.self, NSError.self])
        for n in Self.types { if let c = objc_getClass(n) { all.add(c) } else { log("missing type \(n)") } }
        let classes = all as! Set<AnyHashable>
        typealias A = Agent
        // Selector, how many object arguments, whether the reply carries an object.
        let calls: [(Selector, Int, Bool)] = [
            (#selector(A.acquire(withId:request:reply:)), 2, true), (#selector(A.update(withId:request:reply:)), 2, false),
            (#selector(A.invalidate(withId:reply:)), 1, false), (#selector(A.snapshot(withId:reply:)), 1, true),
            (#selector(A.provideSettingsViewModels(withContentTypes:reply:)), 1, true),
            (#selector(A.addChoiceRequest(withChoiceRequest:onBehalfOfProcess:reply:)), 2, true),
            (#selector(A.removeChoiceRequest(withChoiceRequest:reply:)), 1, false), (#selector(A.selectedChoicesDidChange(for:reply:)), 1, false),
            (#selector(A.invokeContextMenuAction(withMenuItemID:groupItemID:reply:)), 2, false),
            (#selector(A.isChoiceDownloaded(with:reply:)), 1, false), (#selector(A.download(withChoiceID:reply:)), 1, false),
            (#selector(A.pauseDownload(for:reply:)), 1, false), (#selector(A.cancelDownload(for:reply:)), 1, false),
            (#selector(A.resumeDownload(for:reply:)), 1, false), (#selector(A.removeDownload(for:reply:)), 1, false),
            (#selector(A.migrateSelectedChoice(for:reply:)), 1, true), (#selector(A.migrate(from:to:reply:)), 2, false),
            (#selector(A.skipShuffledContent(withId:reply:)), 1, false), (#selector(A.canSkipShuffledContent(withId:reply:)), 1, false),
            (#selector(A.handleDebugRequest(for:reply:)), 1, true), (#selector(A.handleNotification(withNamed:reply:)), 1, false),
        ]
        for (s, n, r) in calls {
            for k in 0..<n { i.setClasses(classes, for: s, argumentIndex: k, ofReply: false) }
            if r { i.setClasses(classes, for: s, argumentIndex: 0, ofReply: true) }
        }
        connection.exportedInterface = i
        connection.remoteObjectInterface = NSXPCInterface(with: (any WallpaperExtensionProxyXPCProtocol).self)
        connection.exportedObject = Agent()
        connection.resume()
        // The agent keeps the list on disk and may not ask again after an update: tell it, once a launch.
        if !Self.told, let host = connection.remoteObjectProxy as? any WallpaperExtensionProxyXPCProtocol {
            Self.told = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let m = settings() else { return }
                host.updateSettingsViewModels(m) { e in log("list sent: \(e.map { "\($0)" } ?? "ok")") }
            }
        }
        return true
    }
}

// MARK: - Reading the private request types

func find(_ label: String, in value: Any, depth: Int = 0) -> Any? {
    guard depth < 7 else { return nil }
    for c in Mirror(reflecting: value).children {
        if c.label == label { return c.value }
        if let f = find(label, in: c.value, depth: depth + 1) { return f }
    }
    return nil
}
func findUUID(_ value: Any?, depth: Int = 0) -> UUID? {
    guard let value, depth < 8 else { return nil }
    if let u = value as? UUID { return u }
    for c in Mirror(reflecting: value).children { if let u = findUUID(c.value, depth: depth + 1) { return u } }
    return nil
}
func caseName(_ v: Any) -> String {
    let m = Mirror(reflecting: v)
    return m.displayStyle == .enum ? m.children.first?.label ?? String(describing: v) : String(describing: v)
}
/// The colour picked in System Settings; nil until the menu has been touched.
func pickedColour(_ request: Any?) -> String? {
    guard let request, let o = find("optionValues", in: request), let values = find("values", in: o) else { return nil }
    for e in Mirror(reflecting: values).children {
        let pair = Array(Mirror(reflecting: e.value).children)
        guard pair.count == 2, pair[0].value as? String == "colour", let p = Mirror(reflecting: pair[1].value).children.first, p.label == "picker" else { continue }
        return find("id", in: p.value) as? String
    }
    return nil
}

// MARK: - Making the private reply types

/// An instance of a one-field class, its field written in place.
func reply<T>(_ name: String, _ field: T) -> AnyObject? {
    guard let c = objc_getClass(name) as? AnyClass, 8 + MemoryLayout<T>.size <= class_getInstanceSize(c), let o = class_createInstance(c, 0) else {
        log("cannot make \(name)"); return nil
    }
    let at = (class_getInstanceVariable(c, "box") ?? class_getInstanceVariable(c, "rawValue")).map(ivar_getOffset) ?? 8
    guard at >= 8, at + MemoryLayout<T>.size <= class_getInstanceSize(c) else { log("odd layout of \(name)"); return nil }
    Unmanaged.passUnretained(o as AnyObject).toOpaque().advanced(by: at).storeBytes(of: field, as: T.self)
    return o as AnyObject
}

// MARK: - The entry in System Settings

/// In Russian on a Russian system, in English elsewhere, as the rest of the pane.
let russian = Locale.preferredLanguages.first?.hasPrefix("ru") ?? false
let english = ["green": "Gray Green", "orange": "Orange", "sand": "Sand", "terracotta": "Terracotta", "pink": "Pink", "violet": "Violet",
               "blue": "Blue", "grey": "Gray", "graphite": "Graphite", "night": "Black & Orange"]

func settings() -> AnyObject? {
    let provider = ChoiceProviderID(rawValue: Bundle.main.bundleIdentifier ?? "local.flipper.wallpaper.extension"), id = "flipper"
    let thumb = Thumbnail.image(url: Bundle.main.resourceURL!.appendingPathComponent("thumb.png"))
    let cid = ChoiceID(id: id, descriptor: ChoiceIDDescriptor(provider: provider, identifier: id, files: [], configuration: Data(id.utf8)))
    func pick(_ id: String, _ name: String) -> MenuPickerItemEnum { .item(MenuPickerItem(id: id, localizedName: name, isDownloaded: true)) }
    let colours = MenuPickerOption(id: "colour", localizedLabel: russian ? "Цвет" : "Color", defaultValueID: "green",
                                   items: presets.map { pick($0.id, russian ? $0.name : english[$0.id] ?? $0.name) } + [.divider(MenuPickerDivider(id: "line")), pick("accent", russian ? "Как акцентный цвет" : "Accent Color")])
    let choice = ChoiceDescriptor(id: cid, provider: provider, identifier: id, name: "Flipper", localizedDescription: "Flipper",
                                  thumbnail: thumb, isDownloaded: true, options: [.picker(colours)])
    let item = SettingsItem(id: cid, localizedName: "Flipper", thumbnail: thumb, choice: choice, contentBadge: .dynamic, showInTopLevel: true,
                            sortOrder: -100, disposability: .none, contextMenu: nil)
    // The system's own group, so that it lies next to Macintosh.
    let group = SettingsGroup(id: GroupID(id: "DynamicWallpaperGroup"), items: [item], localizedName: russian ? "Динамические обои" : "Dynamic Wallpapers", disposability: .none, sortOrder: 0,
                              sortID: GroupSortID(id: "com.apple.wallpaper.dynamic"), allChoiceID: nil, shouldHideItemLabels: false, contextMenu: nil, thumbnail: nil)
    let model = SettingsViewModel(groups: [group], refreshPolicy: .default, isModificationDisabled: false)
    do {   // Archived as the stand-in, read back as the real class.
        let d = try NSKeyedArchiver.archivedData(withRootObject: ShimViewModelsXPC(value: SettingsViewModels(desktop: model, screenSaver: model)), requiringSecureCoding: false)
        guard let real = objc_getClass("WallpaperSettingsViewModelsXPC") as? AnyClass else { log("no settings class"); return nil }
        let u = try NSKeyedUnarchiver(forReadingFrom: d)
        u.requiresSecureCoding = false; u.decodingFailurePolicy = .setErrorAndReturn
        u.setClass(real, forClassName: "ShimViewModelsXPC")
        let r = u.decodeObject(forKey: NSKeyedArchiveRootObjectKey)
        if let e = u.error { log("settings: \(e)") }
        return r as AnyObject?
    } catch { log("settings: \(error)"); return nil }
}

// MARK: - Surfaces

final class Surface: NSObject, CAMetalDisplayLinkDelegate {
    let context: CAContext, root = CALayer(), metal = CAMetalLayer()
    let preview: Bool, display: UInt32?
    var targets: Renderer.Targets!
    var link: CAMetalDisplayLink?
    var colourID = "green", colours = presets[0].look, wanted = presets[0].look
    var locked = false, suspended = false, covered = false, awakeUntil = 0.0
    var size = CGSize.zero, scale: CGFloat = 1
    var leaving: DispatchWorkItem?

    init?(display: UInt32?, preview: Bool, size: CGSize, scale: CGFloat) {
        let made: Any? = display.map { CAContext.remoteContext(withOptions: ["displayId": $0]) as Any } ?? CAContext.remoteContext()
        guard let c = made as? CAContext, c.contextId != 0 else { return nil }
        context = c; self.display = display; self.preview = preview
        super.init()
        metal.device = Stage.shared.renderer.device; metal.pixelFormat = .bgra8Unorm; metal.framebufferOnly = true
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB); metal.isOpaque = true
        root.addSublayer(metal); context.layer = root
        fit(size, scale)
    }
    func fit(_ s: CGSize, _ k: CGFloat) {
        guard s != size || k != scale, s.width >= 1, s.height >= 1 else { return }
        size = s; scale = k
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.frame = CGRect(origin: .zero, size: s); root.contentsScale = k
        metal.frame = root.bounds; metal.contentsScale = k
        metal.drawableSize = CGSize(width: (s.width * k).rounded(), height: (s.height * k).rounded())
        CATransaction.commit(); CATransaction.flush()
        targets = Renderer.Targets(metal.device!, Int(metal.drawableSize.width), Int(metal.drawableSize.height))
    }
    func paint(_ id: String, atOnce: Bool = false) {
        colourID = id; wanted = palette(id)
        if atOnce { colours = wanted }
        if colours != wanted { awakeUntil = CACurrentMediaTime() + 1.5; schedule() }
    }
    /// The first frame has to be there before the agent shows the layer.
    func begin() {
        if let d = metal.nextDrawable() { draw(d, dt: 0) }
        let l = CAMetalDisplayLink(metalLayer: metal)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 36, preferred: 30)
        l.delegate = self; l.add(to: .main, forMode: .common); link = l
        schedule()
    }
    func schedule() {
        let rest = suspended || (covered && !locked) || ProcessInfo.processInfo.isLowPowerModeEnabled
        link?.isPaused = rest && CACurrentMediaTime() > awakeUntil
    }
    func metalDisplayLink(_ l: CAMetalDisplayLink, needsUpdate u: CAMetalDisplayLink.Update) {
        draw(u.drawable, dt: Stage.shared.step(u.targetTimestamp))
    }
    func draw(_ d: CAMetalDrawable, dt: Double) {
        if colours != wanted { colours = colours.moved(to: wanted, Float(1 - exp(-max(dt, 1 / 60) * 6))) }
        let r = Stage.shared.renderer, cb = r.queue.makeCommandBuffer()!
        r.colours = colours
        r.encode(cb, to: d.texture, targets, t: Stage.shared.clock)
        cb.present(d); cb.commit()
        if dt == 0 { cb.waitUntilScheduled() }
    }
    func snapshot() -> AnyObject? {
        let w = targets.msaa.width, h = targets.msaa.height, r = Stage.shared.renderer
        guard let s = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        td.usage = .renderTarget
        guard let t = r.device.makeTexture(descriptor: td, iosurface: s, plane: 0) else { return nil }
        let cb = r.queue.makeCommandBuffer()!
        r.colours = colours
        r.encode(cb, to: t, targets, t: Stage.shared.clock)
        cb.commit(); cb.waitUntilCompleted()
        if let p = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() { IOSurfaceSetValue(s, "IOSurfaceColorSpace" as CFString, p) }
        return reply("WallpaperSnapshotXPC", Unmanaged.passRetained(s).toOpaque())
    }
    func end() { link?.invalidate(); link = nil; context.layer = nil }
}

/// The one scene all surfaces look at. Everything here happens on the main thread.
final class Stage {
    static let shared = Stage()
    let renderer = try! Renderer(MTLCreateSystemDefaultDevice()!)
    var surfaces: [UUID: Surface] = [:]
    var clock = 0.0, last = 0.0, introAt = -99.0
    var look = SIMD2<Double>.zero
    var frames = 0
    private var timer: Timer?

    init() {
        renderer.interface.luck = Int.random(in: 1...1_000_000)
        advance(0)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.lookAround() }
    }
    /// Moves on once a refresh, whichever surface asks first.
    func step(_ now: Double) -> Double {
        let dt = last == 0 ? 1 / 30 : min(now - last, 0.1)
        guard dt > 0.012 else { return 1 / 60 }
        last = now; clock += dt; frames += 1
        if let s = NSScreen.main?.frame {
            let m = NSEvent.mouseLocation, x = (m.x - (s.minX + s.width * 0.52)) / s.width * 2.4, y = -(m.y - (s.minY + s.height * 0.53)) / s.height * 2.4
            look += (SIMD2(min(max(x - y * 0.35, -1), 1), min(max(y + x * 0.25, -1), 1)) - look) * (1 - exp(-dt * 5))
        }
        advance(dt)
        return dt
    }
    private func advance(_ dt: Double) {
        renderer.advance(clock, dt: dt, look: look, intro: clock - introAt)
        // Empty, but queued behind the frames that read the buffers before.
        let cb = renderer.queue.makeCommandBuffer()!, s = renderer.inFlight
        cb.addCompletedHandler { _ in s.signal() }; cb.commit()
    }
    func replay() { introAt = clock; advance(0) }

    /// Nothing is drawn for a desktop hidden under windows.
    private func lookAround() {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let rects = list.compactMap { w -> CGRect? in
            guard w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowAlpha as String] as? Double ?? 0 > 0.99, let b = w[kCGWindowBounds as String] else { return nil }
            return CGRect(dictionaryRepresentation: b as! CFDictionary)
        }
        for s in surfaces.values {
            if let d = s.display, !s.preview {
                let b = CGDisplayBounds(d)
                s.covered = !rects.isEmpty && (0..<20).allSatisfy { i in (0..<12).allSatisfy { j in
                    let p = CGPoint(x: b.minX + b.width * (Double(i) + 0.5) / 20, y: b.minY + 40 + (b.height - 40) * (Double(j) + 0.5) / 12)
                    return rects.contains { $0.contains(p) }
                } }
            }
            if s.colourID == "accent", palette("accent") != s.wanted { s.paint("accent") }
            s.schedule()
        }
    }
}

// MARK: - What the agent calls

final class Agent: NSObject, WallpaperExtensionXPCProtocol {
    private func main(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    func acquire(withId id: Any?, request: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) {
        main {
            let stage = Stage.shared, uuid = findUUID(id) ?? UUID()
            let dest = request.flatMap { find("destination", in: $0) }
            let size = dest.flatMap { find("size", in: $0) as? CGSize } ?? CGSize(width: 1920, height: 1080)
            let scale = dest.flatMap { find("scaleFactor", in: $0) as? CGFloat } ?? 2
            let display = dest.flatMap { find("directDisplayID", in: $0) as? UInt32 }
            let preview = request.flatMap { find("isPreview", in: $0) as? Bool } ?? false
            let colour = pickedColour(request) ?? "green"
            log("acquire \(uuid) \(size) @\(scale) display \(display ?? 0) preview \(preview) colour \(colour)")
            let s: Surface
            if let old = stage.surfaces[uuid] {
                s = old; s.leaving?.cancel(); s.leaving = nil; s.suspended = false
                s.fit(size, scale); s.paint(colour); s.schedule()
            } else {
                guard let new = Surface(display: display, preview: preview, size: size, scale: scale) else {
                    done(nil, CocoaError(.featureUnsupported)); return
                }
                s = new; s.paint(colour, atOnce: true)
                if !preview, !stage.surfaces.values.contains(where: { !$0.preview }) { stage.replay() }
                stage.surfaces[uuid] = s; s.begin()
            }
            done(reply("WallpaperRemoteContextXPC", s.context.contextId), nil)
        }
    }
    func update(withId id: Any?, request: Any?, reply done: @escaping ((any Error)?) -> Void) {
        main {
            if let u = findUUID(id), let s = Stage.shared.surfaces[u] {
                let mode = request.flatMap { find("presentationMode", in: $0) }.map(caseName) ?? "default"
                let activity = request.flatMap { find("activityState", in: $0) }.map(caseName) ?? "active"
                log("update \(u) \(mode) \(activity) colour \(pickedColour(request) ?? "-")")
                let was = s.locked
                s.locked = mode != "default"; s.suspended = activity.contains("suspended")
                if was, !s.locked, !s.preview { Stage.shared.replay() }
                if let c = pickedColour(request), c != s.colourID { s.paint(c) }
                s.schedule()
            }
            done(nil)
        }
    }
    func invalidate(withId id: Any?, reply done: @escaping ((any Error)?) -> Void) {
        main {
            if let u = findUUID(id), let s = Stage.shared.surfaces[u] {
                log("invalidate \(u) after \(Stage.shared.frames) frames")
                // It often comes back at once: a display waking, a Space revisited.
                let w = DispatchWorkItem { s.end(); if Stage.shared.surfaces[u] === s { Stage.shared.surfaces[u] = nil } }
                s.leaving?.cancel(); s.leaving = w
                DispatchQueue.main.asyncAfter(deadline: .now() + (s.preview ? 3 : 15), execute: w)
            }
            done(nil)
        }
    }
    func snapshot(withId id: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) {
        main { done(findUUID(id).flatMap { Stage.shared.surfaces[$0] }?.snapshot(), nil) }
    }
    func provideSettingsViewModels(withContentTypes _: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) {
        main { let m = settings(); log("settings asked, \(m == nil ? "FAILED" : "given")"); done(m, nil) }
    }
    func isChoiceDownloaded(with _: Any?, reply done: @escaping (NSNumber?, (any Error)?) -> Void) { done(true, nil) }
    func download(withChoiceID _: Any?, reply done: @escaping ((any Error)?) -> Void) -> Any? { done(nil); return nil }
    // Nothing to do for the rest: no files, no downloads, no shuffling.
    func addChoiceRequest(withChoiceRequest _: Any?, onBehalfOfProcess _: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) { done(nil, nil) }
    func removeChoiceRequest(withChoiceRequest _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func selectedChoicesDidChange(for _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func invokeContextMenuAction(withMenuItemID _: Any?, groupItemID _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func pauseDownload(for _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func cancelDownload(for _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func resumeDownload(for _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func removeDownload(for _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func migrateSelectedChoice(for _: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) { done(nil, nil) }
    func migrate(from _: Any?, to _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func skipShuffledContent(withId _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
    func canSkipShuffledContent(withId _: Any?, reply done: @escaping (Bool, (any Error)?) -> Void) { done(false, nil) }
    func handleDebugRequest(for _: Any?, reply done: @escaping (Any?, (any Error)?) -> Void) { done(nil, nil) }
    func handleNotification(withNamed _: Any?, reply done: @escaping ((any Error)?) -> Void) { done(nil) }
}
