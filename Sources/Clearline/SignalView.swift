import SwiftUI

extension Color {
    init(rgb value: Int) {
        self.init(red: Double(value >> 16 & 255) / 255,
                  green: Double(value >> 8 & 255) / 255,
                  blue: Double(value & 255) / 255)
    }
}

// A translucent tint above the system window material. Use opaque colors
// when Reduce Transparency is on, including on older macOS versions.
struct SignalBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let dark = scheme == .dark
        let colors = dark ? [0x233c48, 0x202e41, 0x302f50] : [0xdcfbf3, 0xf2f8ff, 0xe5e5ff]
        LinearGradient(colors: colors.map { Color(rgb: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing)
            .opacity(reduceTransparency ? 1 : dark ? 0.84 : 0.78)
            .overlay {
                RadialGradient(colors: [Color(rgb: dark ? 0x11f2b4 : 0x49f2ca).opacity(dark ? 0.14 : 0.20), .clear],
                               center: UnitPoint(x: 0.95, y: 0.27), startRadius: 0, endRadius: 175)
            }
            .clipped().ignoresSafeArea().allowsHitTesting(false)
    }
}

struct SignalMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for x: CGFloat in [81, 325] {
            path.move(to: CGPoint(x: x, y: 0))
            for point in [CGPoint(x: x+146, y: 0), CGPoint(x: x+338, y: 236),
                          CGPoint(x: x+146, y: 472), CGPoint(x: x, y: 472), CGPoint(x: x+192, y: 236)] {
                path.addLine(to: point)
            }
            path.closeSubpath()
        }
        for (x, y, width) in [(28, 105, 119), (79, 231, 125), (0, 357, 147)] {
            path.addRect(CGRect(x: x, y: y, width: width, height: 42))
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 663, y: rect.height / 472))
    }
}

extension View {
    @ViewBuilder func signalWindow() -> some View {
        if #available(macOS 15, *) {
            self.containerBackground(.thinMaterial, for: .window)
        } else {
            self.background(.thinMaterial)
        }
    }

    @ViewBuilder func signalGlass() -> some View {
        if #available(macOS 26, *) {
            self.background {
                Capsule().fill(.white.opacity(0.001)).glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            self.background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.7))
        }
    }
}

struct TrafficGraph: View {
    let rates: [Traffic.Rate]
    let download: Color
    let upload: Color

    var body: some View {
        Canvas { context, size in
            let width = size.width - 10, height = size.height - 12
            let bottom = 6 + height
            var grid = Path()
            for row in 0...2 {
                let y = 6 + height * CGFloat(row) / 2
                grid.move(to: CGPoint(x: 5, y: y))
                grid.addLine(to: CGPoint(x: width + 5, y: y))
            }
            context.stroke(grid, with: .color(.primary.opacity(0.16)), style: StrokeStyle(lineWidth: 0.7, dash: [1, 4]))
            let peak = rates.reduce(1024.0) { max($0, $1.down, $1.up) }
            func draw(_ key: KeyPath<Traffic.Rate, Double>, color: Color) {
                let points = rates.enumerated().map { i, rate -> CGPoint in
                    let fraction = Double(Traffic.capacity - rates.count + i) / Double(Traffic.capacity - 1)
                    return CGPoint(x: 5 + width * fraction, y: bottom - height * rate[keyPath: key] / peak)
                }
                guard let first = points.first, let last = points.last else { return }
                var line = Path()
                line.move(to: first)
                // Keep the measured values at every sample, with no overshoot.
                for (a, b) in zip(points, points.dropFirst()) {
                    let mid = (a.x + b.x) / 2
                    line.addCurve(to: b, control1: CGPoint(x: mid, y: a.y), control2: CGPoint(x: mid, y: b.y))
                }
                var area = line
                area.addLine(to: CGPoint(x: last.x, y: bottom))
                area.addLine(to: CGPoint(x: first.x, y: bottom))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.24), color.opacity(0.015)]),
                    startPoint: CGPoint(x: 0, y: 4), endPoint: CGPoint(x: 0, y: bottom)))
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
                for radius in [5.0, 2.5] {
                    context.fill(Path(ellipseIn: CGRect(x: last.x-radius, y: last.y-radius, width: 2*radius, height: 2*radius)),
                                 with: .color(color.opacity(radius == 5 ? 0.19 : 1)))
                }
            }
            draw(\.up, color: upload)
            draw(\.down, color: download)
        }.accessibilityLabel("最近一分钟的下载和上传速率")
            .help("每秒采样，下载和上传共用纵轴，按最近一分钟的峰值自动缩放。")
    }
}
