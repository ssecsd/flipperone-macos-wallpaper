import AppKit
import MetalKit

// MARK: - Scene constants, recovered from the original 3840x2160 picture

/// Lattice cell -> image pixel. Every tile of the original sits on it within 0.02 of a cell.
let H: [Double] = [15.51841712, 3.129330717, 1376.477943, -3.557069498, 9.876912187, 869.1850349, 0.0004091701262, -0.001134558852, 1.018804519]
let imageSize = SIMD2<Double>(3840, 2160)
/// What a tile lifted by one cell moves on the picture, and where its shadow falls at rest.
let up = SIMD2<Double>(0.4, -10.5)
/// The part of the endless LCD that is kept in the UI texture, in cells.
var worldMin = SIMD2<Int>(-125, -125), worldSize = SIMD2<Int>(345, 290)
/// The upright scene for phones: the same LCD seen from further away, with its screens laid out above and below.
var portrait = false
func usePortrait() { portrait = true; worldMin = SIMD2(-130, -330); worldSize = SIMD2(520, 680) }

func project(_ u: Double, _ v: Double) -> SIMD2<Double> {
    let w = H[6] * u + H[7] * v + H[8]
    return SIMD2((H[0] * u + H[1] * v + H[2]) / w, (H[3] * u + H[4] * v + H[5]) / w)
}
func smooth(_ x: Double) -> Double { let t = min(max(x, 0), 1); return t * t * (3 - 2 * t) }
func hash(_ a: Int, _ b: Int) -> Double {
    var x = UInt32(truncatingIfNeeded: a &* 374761393 &+ b &* 668265263)
    x = (x ^ (x >> 13)) &* 1274126177
    return Double((x ^ (x >> 16)) & 0xFFFF) / 65536
}

// MARK: - Colours

/// The glass, the raised tiles, and how the interface shows on it: 1 darker, -1 lighter.
struct Look: Equatable {
    var base: SIMD3<Float>, tile: SIMD3<Float>, ink: Float
    init(_ base: SIMD3<Float>, tile: SIMD3<Float>? = nil) {
        let dark = (base.x + base.y + base.z) / 3 < 0.3
        self.base = base; ink = dark ? -1 : 1
        self.tile = tile ?? (dark ? base + (SIMD3(repeating: 1) - base) * 0.8 : SIMD3(repeating: 30 / 255))
    }
    init(_ r: Float, _ g: Float, _ b: Float, tile: SIMD3<Float>? = nil) { self.init(SIMD3(r, g, b) / 255, tile: tile.map { $0 / 255 }) }
    func moved(to o: Look, _ k: Float) -> Look {
        var l = self
        l.base += (o.base - base) * k; l.tile += (o.tile - tile) * k; l.ink += (o.ink - ink) * k
        return simd_distance(l.base, o.base) + simd_distance(l.tile, o.tile) < 0.002 ? o : l
    }
    static func ns(_ c: SIMD3<Float>) -> NSColor { NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1) }
}
let presets: [(id: String, name: String, look: Look)] = [
    ("green", "Серо-зелёный", Look(112, 134, 120)),
    ("orange", "Оранжевый", Look(232, 136, 58)),
    ("sand", "Песочный", Look(178, 160, 126)),
    ("terracotta", "Терракотовый", Look(178, 106, 90)),
    ("pink", "Розовый", Look(190, 132, 148)),
    ("violet", "Сиреневый", Look(138, 126, 166)),
    ("blue", "Голубой", Look(104, 136, 166)),
    ("grey", "Серый", Look(136, 138, 140)),
    ("graphite", "Графитовый", Look(46, 49, 52)),
    ("night", "Чёрно-оранжевый", Look(30, 30, 32, tile: SIMD3(255, 130, 20))),
]
/// The system's accent colour, toned down to something one can look at all day.
func accentLook() -> Look {
    guard let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return presets[0].look }
    let soft = NSColor(hue: c.hueComponent, saturation: c.saturationComponent * 0.5, brightness: 0.35 + c.brightnessComponent * 0.32, alpha: 1)
    return look(of: soft)
}
func look(of c: NSColor) -> Look {
    guard let s = c.usingColorSpace(.sRGB) else { return presets[0].look }
    return Look(SIMD3(Float(s.redComponent), Float(s.greenComponent), Float(s.blueComponent)))
}
/// `id` is a preset, "accent", or "#rrggbb".
func palette(_ id: String) -> Look {
    if id == "accent" { return accentLook() }
    if id.hasPrefix("#"), id.count == 7, let n = Int(id.dropFirst(), radix: 16) { return Look(Float(n >> 16), Float(n >> 8 & 255), Float(n & 255)) }
    return (presets.first { $0.id == id } ?? presets[0]).look
}

// MARK: - Resources

struct Gray {
    let w: Int, h: Int, px: UnsafeMutablePointer<UInt8>     // kept for the life of the process
    init(_ name: String) {
        let url = resourceURL(name + ".png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { fatalError("missing \(url.path)") }
        // The stored bytes, not a colour-managed redraw of them.
        w = im.width; h = im.height
        let data = im.dataProvider!.data! as Data, stride = im.bytesPerRow, bpp = im.bitsPerPixel / 8
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h)
        for y in 0..<h { for x in 0..<w { p[y * w + x] = data[y * stride + x * bpp] } }
        px = p
    }
}
func resourceURL(_ n: String) -> URL {
    if let u = Bundle.main.resourceURL?.appendingPathComponent(n), FileManager.default.fileExists(atPath: u.path) { return u }
    return URL(fileURLWithPath: "Resources/" + n)
}

// MARK: - The interface lying on the background

/// A flipctl menu, scrolled through a fixed selection box.
struct MenuList {
    let normal: Gray, selected: Gray, count: Int
    init(_ n: String) { normal = Gray(n + "_n"); selected = Gray(n + "_s"); count = normal.h / 21 }
}

final class Interface {
    let lists = ["settings": MenuList("settings"), "system": MenuList("system"), "network": MenuList("network")]
    let desk = Gray("desk"), basic = Gray("basic")
    /// ALL YOUR BASE ARE BELONG TO US, letter by letter: the bubble alone, 26 rows a frame.
    let base = Gray("base")
    /// A seed, new at every launch. 0: never said, as in recordings; -1: said every round.
    var luck = 0
    var basicTimes: [Double] = []          // when each frame ends
    // Plain memory: this is walked cell by cell many times a second.
    static let cells = worldSize.x * worldSize.y
    let target = UnsafeMutablePointer<UInt8>.allocate(capacity: cells)
    let shown = UnsafeMutablePointer<Float>.allocate(capacity: cells)
    let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: cells)
    var sinceUpdate = 0.0

    init() {
        target.initialize(repeating: 0, count: Self.cells)
        shown.initialize(repeating: 0, count: Self.cells)
        bytes.initialize(repeating: 0, count: Self.cells)
        let widths = try! String(contentsOf: resourceURL("basic.txt"), encoding: .utf8).split(separator: " ").map { Int($0)! }
        var t = 0.0
        for (i, w) in widths.enumerated() {
            let next = widths[(i + 1) % widths.count]
            t += w == 0 ? (next == 0 ? 0.3 : 6.0) : (next != w ? 3.5 : 0.16)   // rest, type, let it be read
            basicTimes.append(t)
        }
    }

    @inline(__always) func put(_ u: Int, _ v: Int, _ ink: UInt8) {
        let x = u - worldMin.x, y = v - worldMin.y
        if x >= 0, y >= 0, x < worldSize.x, y < worldSize.y { target[y &* worldSize.x &+ x] = ink }
    }

    /// `pos` is the selected row, fractional while moving; `keep` picks the cells drawn.
    func draw(_ l: MenuList, pos: Double, u0: Int, boxV: Int, rows: ClosedRange<Int>, keep: ((Int, Int) -> Bool)?) {
        let shift = Int((pos * 21).rounded()), span = l.count * 21
        func wrap(_ y: Int) -> Int { ((y % span) + span) % span }
        for v in rows where v < boxV || v > boxV + 22 {
            let y = wrap(v - boxV - 1 + shift)
            for x in 0..<l.normal.w where keep?(u0 + x, v) ?? true { put(u0 + x, v, l.normal.px[y * l.normal.w + x]) }
        }
        // The box itself stands still and the bold labels run through it.
        for r in 0..<23 {
            let edge = r < 2 || r > 19
            let y = wrap(r - 1 + shift), row = y / 21, inRow = y % 21 + 1
            for x in 0..<l.selected.w where keep?(u0 + x, boxV + r) ?? true {
                let side = x < 6 || x > l.selected.w - 10
                let s = (edge || side) ? r * l.selected.w + x : (row * 23 + inRow) * l.selected.w + x
                put(u0 + x, boxV + r, (!edge && !side && (inRow < 2 || inRow > 19)) ? 0 : l.selected.px[s])
            }
        }
    }

    typealias Leg = (list: String, from: Int, to: Int, rest: Double)
    static let step = 1.25
    /// Settings, down to System, into it, back out and on to About: where the still picture has it.
    static let settingsTour: [Leg] = [("settings", 4, 8, 5), ("system", 0, 4, 1.2), ("settings", 8, 9, 0.8)]
    static let networkTour: [Leg] = [("network", 3, 7, 4)]

    func tour(_ legs: [Leg], _ time: Double, u0: Int, boxV: Int, rows: ClosedRange<Int>) {
        let len = legs.map { $0.rest + Double($0.to - $0.from) * Self.step + 0.9 }
        var t = time.truncatingRemainder(dividingBy: len.reduce(0, +)), i = 0
        while t >= len[i] { t -= len[i]; i += 1 }
        func at(_ leg: Leg, _ t: Double) -> Double {
            let s = max(0, t - leg.rest) / Self.step, n = min(Double(leg.to - leg.from), s.rounded(.down))
            return Double(leg.from) + min(Double(leg.to - leg.from), n + smooth((s - n) / 0.3))
        }
        let leg = legs[i], prev = legs[(i + legs.count - 1) % legs.count]
        let p = legs.count > 1 ? t / 0.45 : 1
        if p < 1 {   // the page turns pixel by pixel
            draw(lists[prev.list]!, pos: Double(prev.to), u0: u0, boxV: boxV, rows: rows) { hash($0, $1) >= p }
        }
        draw(lists[leg.list]!, pos: at(leg, t), u0: u0, boxV: boxV, rows: rows, keep: p >= 1 ? nil : { hash($0, $1) < p })
    }

    func strip(_ g: Gray, frame: Int, u0: Int, v0: Int, width: Int = .max) {
        for y in 26..<144 { for x in 0..<min(g.w, width) {
            let k = g.px[(frame * 144 + y) * g.w + x]
            if k > 0 { put(u0 + x, v0 + y, k) }
        } }
    }

    func desktop(_ time: Double) {
        strip(desk, frame: Int(time / 0.19) % (desk.h / 144), u0: -140, v0: -140)
        if let k = baseFrame(time) {
            strip(basic, frame: 0, u0: -141, v0: 11)
            for y in 0..<26 { for x in 0..<base.w {
                let ink = base.px[(k * 26 + y) * base.w + x]
                if ink > 0 { put(-13 + x, 81 + y, ink) }
            } }
        } else {
            strip(basic, frame: basicFrame(time), u0: -141, v0: 11)
        }
        tour(Self.settingsTour, time, u0: 23, boxV: -54, rows: -125 ... -13)
        tour(Self.networkTour, time + 2, u0: 124, boxV: 15, rows: -28 ... 80)
    }
    func phone(_ time: Double) {
        strip(desk, frame: Int(time / 0.19) % (desk.h / 144), u0: 62, v0: -262)
        strip(basic, frame: basicFrame(time), u0: -42, v0: 82, width: 133)     // no room for what it says
        tour(Self.settingsTour, time, u0: 46, boxV: -54, rows: -128 ... -13)
    }
    /// Once in some eighty rounds, about half an hour of being looked at, the second line is another one.
    func baseFrame(_ time: Double) -> Int? {
        let len = basicTimes.last!, round = Int(time / len)
        guard luck < 0 || (luck > 0 && hash(round, luck) < 1.0 / 80) else { return nil }
        let s = time - Double(round) * len - (basicTimes[5] - 3)      // it takes part of the silence before, to be read in time
        return s < 0 ? nil : min(Int(s / 0.11), base.h / 26 - 1)
    }
    func basicFrame(_ time: Double) -> Int {
        let bt = time.truncatingRemainder(dividingBy: basicTimes.last!)
        return basicTimes.firstIndex { bt < $0 } ?? 0
    }

    /// Fifteen times a second: the panel this imitates is no faster, and the camera is not held back by it.
    func update(_ time: Double, dt elapsed: Double) {
        sinceUpdate += elapsed
        if elapsed > 0 && sinceUpdate < 0.06 { return }
        let dt = sinceUpdate; sinceUpdate = 0
        target.update(repeating: 0, count: Self.cells)
        if portrait { phone(time) } else { desktop(time) }
        // An LCD this slow smears a little; so does this one.
        let k = Float(dt <= 0 ? 1 : 1 - exp(-dt / 0.07))
        for i in 0..<Self.cells {
            shown[i] += (Float(target[i]) - shown[i]) * k
            bytes[i] = UInt8(truncatingIfNeeded: Int32(shown[i] + 0.5))
        }
    }
}

// MARK: - The dolphin and the word

struct Tile { var u: Float, v: Float, lift: Float, alpha: Float }

final class Logo {
    enum Part { case body, eye, arc(Int), word }
    var cells: [(u: Int, v: Int, part: Part)] = []

    init() {
        let rows = try! String(contentsOf: resourceURL("bitmap.txt"), encoding: .utf8).split(separator: "\n").map(Array.init)
        func on(_ u: Int, _ v: Int) -> Bool { v >= 0 && v < rows.count && u >= 0 && u < rows[v].count && rows[v][u] == "#" }
        var eye = Set<[Int]>(), todo = [[34, 24]]
        while let c = todo.popLast() {
            guard c[1] >= 22, c[1] <= 32, c[0] >= 28, on(c[0], c[1]), eye.insert(c).inserted else { continue }
            todo += [[c[0] + 1, c[1]], [c[0] - 1, c[1]], [c[0], c[1] + 1], [c[0], c[1] - 1]]
        }
        // The eight-connected pieces in the top right corner are the three radio waves.
        var arc: [[Int]: Int] = [:], n = 0
        for v in 0..<17 { for u in 88..<105 where on(u, v) && arc[[u, v]] == nil {
            var st = [[u, v]]
            while let c = st.popLast() {
                guard c[1] < 17, c[0] >= 88, on(c[0], c[1]), arc[c] == nil else { continue }
                arc[c] = n
                for a in -1...1 { for b in -1...1 { st.append([c[0] + a, c[1] + b]) } }
            }
            n += 1
        } }
        for v in rows.indices { for u in rows[v].indices where on(u, v) {
            cells.append((u, v, v > 60 ? .word : eye.contains([u, v]) ? .eye : arc[[u, v]].map { .arc($0) } ?? .body))
        } }
        // The glint is a hole in the eye. Filled here, so that it can be moved about.
        for v in 26...27 { for u in 33...34 { cells.append((u, v, .eye)) } }
    }

    /// `look` is the way to the pointer, -1...1 on both axes; `intro` the seconds since the desktop appeared.
    func tiles(_ t: Double, look: SIMD2<Double>, intro: Double) -> [Tile] {
        // A blink every seven seconds or so, now and then a double one.
        let n = Int(t / 7), b = t - Double(n) * 7 - 3 - hash(n, 7) * 2.5
        func lid(_ x: Double) -> Double { x < 0 || x > 0.34 ? 0 : sin(x / 0.34 * .pi) }
        let shut = min(1, 1.4 * max(lid(b), hash(n, 3) > 0.7 ? lid(b - 0.45) : 0))
        let gu = 33 + Int((look.x * 3).rounded()), gv = 26 + Int((look.y * 2.0).rounded())
        let radio = t.truncatingRemainder(dividingBy: 9) - 5

        return cells.map { c in
            let u = Double(c.u), v = Double(c.v)
            var lift = 0.0, alpha = 1.0
            switch c.part {
            case .body, .word:
                break       // both lie still: no waves through the tiles
            case .eye:
                if abs(v - 28.5) > (1 - shut) * 7 + 0.6 { alpha = 0 }
                if shut < 0.5, c.u == gu || c.u == gu + 1, c.v == gv || c.v == gv + 1 { alpha = 0 }
            case .arc(let i):
                // Lying near-to-far in the bitmap order they are found: 0 is the outer one.
                let order = Double(2 - i)
                if radio > 0 {
                    let p = radio.truncatingRemainder(dividingBy: 1.3) - order * 0.24
                    let on = smooth(p / 0.16) * (1 - smooth((p - 0.55) / 0.3))
                    let blend = smooth(radio / 0.2) * (1 - smooth((radio - 3.6) / 0.3))
                    alpha = 1 - blend * (1 - max(0.1, on)); lift += 1.6 * on * blend
                }
            }
            if intro < 4 {   // Tiles rise out of the glass, left to right.
                let p = (intro - 0.15 - u / 105 * 1.1 - hash(c.u, c.v) * 0.35) / 0.75
                let e = min(max(p, 0), 1), back = 1 + 2.7 * pow(e - 1, 3) + 1.7 * pow(e - 1, 2)
                lift = lift * smooth(p) + (back - 1) * 3.2
                alpha *= smooth(p * 2.2)
            }
            return Tile(u: Float(u), v: Float(v), lift: Float(lift), alpha: Float(alpha))
        }
    }
}

// MARK: - Metal

struct Uniforms {
    var h0, h1, h2: SIMD4<Float>        // cell -> image
    var i0, i1, i2: SIMD4<Float>        // image -> cell
    var camera: SIMD4<Float>            // image centre and half extents in view
    var world: SIMD4<Float>
    var up: SIMD2<Float>, time: Float, ink: Float
    var base, tile: SIMD4<Float>
}

let shaders = """
#include <metal_stdlib>
using namespace metal;
struct U { float4 h0,h1,h2,i0,i1,i2,camera,world; float2 up; float time, ink; float4 base, tile; };
struct Tile { float u,v,lift,alpha; };
constant float2 corner[6] = {{-1,-1},{1,-1},{-1,1},{-1,1},{1,-1},{1,1}};
static float2 toImage(constant U& u, float2 c){ float3 p=float3(c,1); return float2(dot(u.h0.xyz,p),dot(u.h1.xyz,p))/dot(u.h2.xyz,p); }
static float4 toClip(constant U& u, float2 p){ float2 q=(p-u.camera.xy)/u.camera.zw; return float4(q.x,-q.y,0,1); }

struct GOut { float4 pos [[position]]; float2 img; };
vertex GOut groundV(uint i [[vertex_id]], constant U& u [[buffer(0)]]) {
    GOut o; float2 q=corner[i]; o.pos=float4(q,0,1); o.img=u.camera.xy+float2(q.x,-q.y)*u.camera.zw; return o;
}
fragment float4 groundF(GOut in [[stage_in]], constant U& u [[buffer(0)]],
                        texture2d<float> ui [[texture(0)]], texture2d<float> shade [[texture(1)]]) {
    constexpr sampler lin(filter::linear, address::clamp_to_zero), edge(filter::linear, address::clamp_to_edge);
    float3 p=float3(in.img,1); float2 c=float2(dot(u.i0.xyz,p),dot(u.i1.xyz,p))/dot(u.i2.xyz,p);
    float2 cell=floor(c+.5), f=abs(c-cell), w=fwidth(c);
    float2 m=smoothstep(.45+w*.6,.45-w*.6,f); float tile=m.x*m.y;
    float2 at=cell-u.world.xy;
    float ink=0, soft=0;
    if (all(at>=0) && all(at<u.world.zw)) ink=ui.read(uint2(at)).r;
    float2 uv=(c-u.world.xy+.5)/u.world.zw;
    for(int j=-1;j<=1;j++) for(int k=-1;k<=1;k++) soft+=ui.sample(lin,uv+(float2(j,k)*1.3+float2(-.2,-1.7))/u.world.zw).r/9.;
    float3 col=u.base.rgb;
    col*=1.-(1.-tile)*.014;
    float dark=ink*tile*.102+soft*(1.-ink*tile)*.022, light=ink*tile*.38;
    col*=1.+mix(light,-dark,u.ink*.5+.5);
    // Shadows of the raised tiles.
    float s=shade.sample(edge,in.pos.xy/float2(shade.get_width()*4,shade.get_height()*4)).r;
    s=1.-exp(-s*s*1.5-s*.42);
    col*=mix(float3(1),.4*u.base.rgb/max(.05,dot(u.base.rgb,float3(1./3.))),s);
    float n=fract(52.9829189*fract(dot(floor(in.pos.xy),float2(.06711056,.00583715))));
    return float4(col+(n-.5)*1.6/255.,1);
}

struct TOut { float4 pos [[position]]; float2 q; float alpha; };
vertex TOut tileV(uint i [[vertex_id]], uint k [[instance_id]], constant U& u [[buffer(0)]], constant Tile* t [[buffer(1)]]) {
    TOut o; float2 c=float2(t[k].u,t[k].v)+corner[i]*.45;
    o.pos=toClip(u,toImage(u,c)+u.up*t[k].lift); o.q=corner[i]; o.alpha=t[k].alpha; return o;
}
fragment float4 tileF(TOut in [[stage_in]], constant U& u [[buffer(0)]]) { return float4(u.tile.rgb,1)*in.alpha; }

vertex TOut shadeV(uint i [[vertex_id]], uint k [[instance_id]], constant U& u [[buffer(0)]], constant Tile* t [[buffer(1)]]) {
    TOut o; float h=max(.15,1.+t[k].lift*.36), sigma=5.+10.*h;
    float2 p=toImage(u,float2(t[k].u,t[k].v))+float2(6,25)*h;
    o.pos=toClip(u,p+corner[i]*sigma*2.6); o.q=corner[i]*2.6;
    o.alpha=t[k].alpha*190./(6.2832*sigma*sigma); return o;
}
fragment float4 shadeF(TOut in [[stage_in]]) { return float4(exp(-.5*dot(in.q,in.q))*in.alpha); }
"""

final class Renderer {
    let device: MTLDevice, queue: MTLCommandQueue
    let ground, tile, shade: MTLRenderPipelineState
    let logo = Logo(), interface = Interface()
    let ui: [MTLTexture]
    let tiles: [MTLBuffer]
    var slot = 0
    var colours = presets[0].look
    let inFlight = DispatchSemaphore(value: 3)

    init(_ d: MTLDevice) throws {
        device = d; queue = d.makeCommandQueue()!
        let lib = try d.makeLibrary(source: shaders, options: nil)
        func pipe(_ v: String, _ f: String, _ fmt: MTLPixelFormat, samples: Int, add: Bool?) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: v); p.fragmentFunction = lib.makeFunction(name: f)
            p.rasterSampleCount = samples
            let c = p.colorAttachments[0]!; c.pixelFormat = fmt
            if let add {
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
                c.destinationRGBBlendFactor = add ? .one : .oneMinusSourceAlpha
                c.destinationAlphaBlendFactor = c.destinationRGBBlendFactor
            }
            return try d.makeRenderPipelineState(descriptor: p)
        }
        ground = try pipe("groundV", "groundF", .bgra8Unorm, samples: 4, add: nil)
        tile = try pipe("tileV", "tileF", .bgra8Unorm, samples: 4, add: false)
        shade = try pipe("shadeV", "shadeF", .r16Float, samples: 1, add: true)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: worldSize.x, height: worldSize.y, mipmapped: false)
        ui = (0..<3).map { _ in d.makeTexture(descriptor: td)! }
        let n = logo.cells.count * MemoryLayout<Tile>.stride
        tiles = (0..<3).map { _ in d.makeBuffer(length: n, options: .storageModeShared)! }
    }

    /// The textures a view of one size needs besides its drawable.
    final class Targets {
        let msaa, shade: MTLTexture
        init(_ d: MTLDevice, _ w: Int, _ h: Int) {
            let m = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            m.textureType = .type2DMultisample; m.sampleCount = 4; m.usage = .renderTarget; m.storageMode = .memoryless
            msaa = d.makeTexture(descriptor: m)!
            let s = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: (w + 3) / 4, height: (h + 3) / 4, mipmapped: false)
            s.usage = [.renderTarget, .shaderRead]; s.storageMode = .private
            shade = d.makeTexture(descriptor: s)!
        }
    }

    func uniforms(_ t: Double, _ size: SIMD2<Double>, still: Bool) -> Uniforms {
        // Aspect-fill, then a slow camera that never reaches the picture's edge.
        let scale = max(size.x / imageSize.x, size.y / imageSize.y)
        let zoom = still ? 1 : 1.03 + 0.014 * sin(t * 0.09)
        let drift = still ? .zero : SIMD2(22 * sin(t * 0.071), 12 * sin(t * 0.053 + 1))
        var half = size / (scale * zoom) / 2, c = imageSize / 2 + drift
        if portrait {
            half = SIMD2(975, 975 * size.y / size.x) / (still ? 1 : zoom / 1.03)
            c = SIMD2(2500, 1060) + drift
        }
        let m = simd_double3x3(rows: [SIMD3(H[0], H[1], H[2]), SIMD3(H[3], H[4], H[5]), SIMD3(H[6], H[7], H[8])])
        let i = m.inverse
        func row(_ m: simd_double3x3, _ r: Int) -> SIMD4<Float> { SIMD4(Float(m[0][r]), Float(m[1][r]), Float(m[2][r]), 0) }
        return Uniforms(h0: row(m, 0), h1: row(m, 1), h2: row(m, 2), i0: row(i, 0), i1: row(i, 1), i2: row(i, 2),
                        camera: SIMD4(Float(c.x), Float(c.y), Float(half.x), Float(half.y)),
                        world: SIMD4(Float(worldMin.x), Float(worldMin.y), Float(worldSize.x), Float(worldSize.y)),
                        up: SIMD2(Float(up.x), Float(up.y)), time: Float(t), ink: colours.ink,
                        base: SIMD4(colours.base, 1), tile: SIMD4(colours.tile, 1))
    }

    /// Moves the scene on. Once a frame, however many displays then draw it.
    func advance(_ t: Double, dt: Double, look: SIMD2<Double>, intro: Double, still: Bool = false, tileShift: Double = 0) {
        inFlight.wait()
        slot = (slot + 1) % 3
        interface.update(t, dt: dt)
        ui[slot].replace(region: MTLRegionMake2D(0, 0, worldSize.x, worldSize.y), mipmapLevel: 0, withBytes: interface.bytes, bytesPerRow: worldSize.x)
        var a = logo.tiles(t + tileShift, look: look, intro: intro)
        if still { for i in a.indices { a[i].lift = 0 } }
        tiles[slot].contents().copyMemory(from: a, byteCount: a.count * MemoryLayout<Tile>.stride)
    }

    func encode(_ cb: MTLCommandBuffer, to out: MTLTexture, _ tg: Targets, t: Double, still: Bool = false) {
        var u = uniforms(t, SIMD2(Double(out.width), Double(out.height)), still: still)
        let len = MemoryLayout<Uniforms>.stride, n = logo.cells.count
        let sp = MTLRenderPassDescriptor()
        sp.colorAttachments[0].texture = tg.shade; sp.colorAttachments[0].loadAction = .clear; sp.colorAttachments[0].storeAction = .store
        let s = cb.makeRenderCommandEncoder(descriptor: sp)!
        s.setRenderPipelineState(shade)
        s.setVertexBytes(&u, length: len, index: 0); s.setVertexBuffer(tiles[slot], offset: 0, index: 1)
        s.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: n)
        s.endEncoding()
        let mp = MTLRenderPassDescriptor()
        mp.colorAttachments[0].texture = tg.msaa; mp.colorAttachments[0].resolveTexture = out
        mp.colorAttachments[0].loadAction = .dontCare; mp.colorAttachments[0].storeAction = .multisampleResolve
        let e = cb.makeRenderCommandEncoder(descriptor: mp)!
        e.setRenderPipelineState(ground)
        e.setVertexBytes(&u, length: len, index: 0); e.setFragmentBytes(&u, length: len, index: 0)
        e.setFragmentTexture(ui[slot], index: 0); e.setFragmentTexture(tg.shade, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        e.setRenderPipelineState(tile)
        e.setVertexBuffer(tiles[slot], offset: 0, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: n)
        e.endEncoding()
    }
}
