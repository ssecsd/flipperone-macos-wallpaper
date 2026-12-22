import AppKit
import Metal
import ServiceManagement

// MARK: - Rendering to a pipe, for stills, previews and tests

/// `--frames W H FPS START COUNT [still|intro|run] [logo shift] [colour] [luck]`: raw BGRA frames on stdout.
func pipeFrames(_ a: [String]) throws {
    let n = a.prefix(5).compactMap { Double($0) }
    guard n.count == 5 else { fatalError("--frames W H FPS START COUNT [still|intro]") }
    let (w, h, fps, start, count) = (Int(n[0]), Int(n[1]), n[2], n[3], Int(n[4]))
    let mode = a.count > 5 ? a[5] : ""
    let shift = a.count > 6 ? Double(a[6])! : 0        // lets the logo's own timetable run ahead of the menus
    if h > w { usePortrait() }
    let d = MTLCreateSystemDefaultDevice()!, r = try Renderer(d), tg = Renderer.Targets(d, w, h)
    if a.count > 7 { r.colours = palette(a[7]) }
    if a.count > 8 { r.interface.luck = Int(a[8])! }
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
    td.usage = .renderTarget; td.storageMode = .shared
    let out = d.makeTexture(descriptor: td)!
    var px = [UInt8](repeating: 0, count: w * h * 4)
    for i in 0..<count {
        let t = start + Double(i) / fps
        r.advance(t, dt: i == 0 ? 0 : 1 / fps, look: .zero, intro: mode == "intro" ? t - start : 99, still: mode == "still", tileShift: shift)
        let cb = r.queue.makeCommandBuffer()!
        r.encode(cb, to: out, tg, t: t, still: mode == "still")
        cb.commit(); cb.waitUntilCompleted(); r.inFlight.signal()
        out.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        FileHandle.standardOutput.write(Data(px))
    }
}

// MARK: - The app: only carries the wallpaper extension, and shows where to choose it

let args = CommandLine.arguments
if args.count > 1, args[1] == "--frames" { try pipeFrames(Array(args.dropFirst(2))); exit(0) }
// Builds before the first release drew the desktop themselves and could start at login. Nothing needs to any more.
if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")!)
