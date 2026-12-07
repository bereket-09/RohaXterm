import SwiftUI

/// The Docker whale (SF Symbols has none): a hull carrying a stack of containers.
struct DockerWhale: Shape {
    static let symbolName = "docker.whale"

    func path(in r: CGRect) -> Path {
        var p = Path()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        // Hull: flat deck, spout/tail up at the right, round belly.
        p.move(to: pt(0.0, 0.53))
        p.addLine(to: pt(0.80, 0.53))
        p.addQuadCurve(to: pt(0.89, 0.40), control: pt(0.86, 0.50))
        p.addQuadCurve(to: pt(1.0, 0.44), control: pt(0.96, 0.37))
        p.addQuadCurve(to: pt(0.90, 0.56), control: pt(0.96, 0.53))
        p.addCurve(to: pt(0.36, 0.97), control1: pt(0.84, 0.82), control2: pt(0.62, 0.97))
        p.addCurve(to: pt(0.0, 0.53), control1: pt(0.12, 0.97), control2: pt(0.0, 0.80))
        p.closeSubpath()
        // Containers: five on deck, three above, one on top.
        let b: CGFloat = 0.125, gap: CGFloat = 0.025, bh: CGFloat = 0.13
        func box(_ i: Int, row: Int) {
            let x = 0.05 + CGFloat(i) * (b + gap)
            let y = 0.53 - CGFloat(row + 1) * (bh + 0.03)
            p.addRoundedRect(in: CGRect(origin: pt(x, y), size: CGSize(width: b * r.width, height: bh * r.height)),
                             cornerSize: CGSize(width: r.width * 0.015, height: r.width * 0.015))
        }
        for i in 0..<5 { box(i, row: 0) }
        for i in 1...3 { box(i, row: 1) }
        box(3, row: 2)
        return p
    }
}

/// An SF Symbol, or one of TermDeck's own drawn icons (currently the Docker whale).
struct TDSymbol: View {
    let name: String
    var size: CGFloat
    var weight: Font.Weight = .regular

    init(_ name: String, size: CGFloat, weight: Font.Weight = .regular) {
        self.name = name; self.size = size; self.weight = weight
    }

    var body: some View {
        if name == DockerWhale.symbolName || name == DockerWhale.symbolName + ".fill" {
            DockerWhale().frame(width: size * 1.3, height: size * 1.05)
        } else {
            Image(systemName: name).font(.system(size: size, weight: weight))
        }
    }
}
