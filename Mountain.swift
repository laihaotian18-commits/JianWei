import SwiftUI

extension Color {
  init(rgb: Int) {
    self.init(
      .sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
      blue: Double(rgb & 255) / 255)
  }
}
struct Palette {
  let light, low: Bool
  var bg: Color { Color(rgb: light ? 0xf8f9fc : 0x101721) }
  var ink: Color { Color(rgb: light ? 0x162237 : 0xf5f8fc) }
  var sub: Color { Color(rgb: light ? 0x596a80 : 0xa0b1c3) }
  var line: Color { ink.opacity(0.1) }
  var colors: [Color] {
    (light ? [0x00786f, 0x2069b4, 0x7552cc, 0xa25112] : [0x83f7df, 0x72c5ff, 0xc2afff, 0xffc183])
      .map { Color(rgb: $0) }
  }
  var accent: Color { colors[low ? 3 : 0] }
}
struct Mountain: View {
  let p: Palette
  var body: some View {
    Canvas { g, _ in
      let sky = [
        Color(rgb: p.light ? 0xfae2d3 : 0x122a40), Color(rgb: p.light ? 0xfed3b0 : 0x134259), p.bg,
      ]
      let glow = Color(rgb: p.light ? 0xfff8c7 : p.low ? 0xffb675 : 0x75fbe6)
      let center = CGPoint(x: p.low ? 368 : 330, y: p.low ? 125 : 98)
      func disc(_ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
      }
      g.fill(
        Path(CGRect(x: 0, y: 0, width: 454, height: 248)),
        with: .linearGradient(
          Gradient(colors: sky), startPoint: .zero, endPoint: CGPoint(x: 0, y: 248)))
      g.fill(
        disc(102),
        with: .radialGradient(
          Gradient(colors: [glow.opacity(0.52), glow.opacity(0)]), center: center, startRadius: 0,
          endRadius: 102))
      for r: CGFloat in [54, 79, 105] {
        g.stroke(
          disc(r), with: .color(glow.opacity(0.26)),
          style: StrokeStyle(lineWidth: 0.7, dash: r == 79 ? [2, 5] : []))
      }
      for j in 0..<51 {
        let w = 0.64 + Double(j % 4) * 0.3
        let dot = CGRect(
          x: Double(185 + j * 113 % 268), y: Double(12 + j * 47 % 130), width: w, height: w)
        g.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.65)))
      }
      g.fill(disc(21), with: .color(Color(rgb: p.light ? 0xfff9df : p.low ? 0xffe1b7 : 0xd9fff5)))
      let ridges =
        p.light
        ? [0xdb947f, 0xc77769, 0x975a6d, 0x6f5069, 0x544660]
        : p.low
          ? [0xaf7a67, 0x925569, 0x644969, 0x333451, 0x192538]
          : [0x368e99, 0x226b80, 0x18536b, 0x123850, 0x112638]
      for i in 0..<5 {
        var path = Path()
        let k = Double(i)
        for j in 0...454 {
          let x = Double(j)
          let v = (x - 337) / 119
          var y = 170 + k * 9 - (48 - k * 3) * exp(-v * v)
          y += 12 * sin(x / 36 + k * 1.53) + 7 * sin(x / 17 - k)
          y += 2 * sin(x / 5 + k) + sin(x * 1.4) * 0.8
          let pt = CGPoint(x: x, y: y)
          if j == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        var fill = path
        fill.addLine(to: CGPoint(x: 454, y: 248))
        fill.addLine(to: CGPoint(x: 0, y: 248))
        fill.closeSubpath()
        g.fill(fill, with: .color(Color(rgb: ridges[i])))
        for j in 0..<8 {
          g.stroke(
            path.offsetBy(dx: 0, dy: CGFloat(j * 2)),
            with: .color(glow.opacity(j == 0 ? 0.8 : 0.16)), lineWidth: 0.55)
        }
      }
      g.fill(
        Path(CGRect(x: 0, y: 157, width: 454, height: 91)),
        with: .linearGradient(
          Gradient(colors: [p.bg.opacity(0), p.bg]), startPoint: CGPoint(x: 0, y: 157),
          endPoint: CGPoint(x: 0, y: 209)))
    }.frame(width: 454, height: 248).accessibilityHidden(true)
  }
}
struct ActivityPlot: View {
  let stats: Stats, color: Color, timeline: Bool, now: Double
  var body: some View {
    Canvas { g, size in
      if timeline {
        for j in 0...3 {
          g.fill(
            Path(CGRect(x: (size.width - 1) * Double(j) / 3, y: 0, width: 1, height: 24)),
            with: .color(.gray.opacity(0.2)))
        }
        for span in stats.spans where span.b > now - 10800 {
          let x = max(0, 1 + (span.a - now) / 10800) * size.width
          let right = (1 + (span.b - now) / 10800) * size.width
          g.fill(
            Path(
              roundedRect: CGRect(x: x, y: 6, width: max(1, right - x), height: 12), cornerRadius: 4
            ), with: .color(color))
        }
      } else {
        let step = size.width / 48
        let peak = Double(max(1, stats.bins.max() ?? 1))
        for (j, n) in stats.bins.enumerated() {
          let h = 1 + 12 * sqrt(Double(n) / peak)
          g.fill(
            Path(
              roundedRect: CGRect(
                x: step * Double(j), y: 13 - h, width: max(1, step - 1), height: h), cornerRadius: 1
            ), with: .color(color.opacity(n == 0 ? 0.22 : 0.55 + h / 30)))
        }
      }
    }.frame(height: timeline ? 24 : 13)
  }
}
