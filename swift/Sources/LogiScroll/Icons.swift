// The icons of the window's pages: a gear, and mice as seen from above (the MX
// Vertical from the side). Outlines only, drawn in a 24 x 24 box.

import SwiftUI

/// What an icon is made of.
enum IconPart {
    case path(String, bold: Bool = false)  // an SVG path, of the commands M L H V C Z; bold = the wheel
    case rect(x: Double, y: Double, width: Double, height: Double, radius: Double)
    case circle(x: Double, y: Double, radius: Double)
}

func gear() -> String {
    var points: [String] = []
    for tooth in 0..<8 {  // each tooth: up its flank, across its top, down, along the rim
        for (turn, radius) in [(-0.21, 7.0), (-0.12, 9.6), (0.12, 9.6), (0.21, 7.0)] {
            let angle = (Double(tooth) + turn) * Double.pi / 4
            points.append(String(format: "%.2f %.2f", 12 + radius * cos(angle), 12 + radius * sin(angle)))
        }
    }
    return "M" + points.joined(separator: " L") + " Z"
}

let icons: [String: [IconPart]] = [
    "general": [.path(gear()), .circle(x: 12, y: 12, radius: 3.2)],
    // Tall, with the thumb rest sweeping out to the left and the thumb wheel on it.
    "master": [.path("M10 2.5 H15.5 C18.5 2.5 20 4.5 20 8 V15.5 C20 19 18 21.5 15 21.5 H11 "
                     + "C9 21.5 7.8 20.8 7 19.5 C4 19 2.5 17.5 2.5 15 C2.5 12.8 4.2 11.6 6.8 11.2 "
                     + "V7 C6.8 4.2 8 2.5 10 2.5 Z"),
               .path("M13.4 5.6 V9.2", bold: true),
               .path("M4.7 14.9 L6.6 14.2")],
    // Small and symmetrical.
    "anywhere": [.rect(x: 7, y: 4.5, width: 10, height: 15.5, radius: 5),
                 .path("M12 7.4 V10.6", bold: true)],
    // From the side: a tall slanted grip on a flat base.
    "vertical": [.path("M8.5 3 C11.5 2 14.5 3.5 16.5 7.5 C18.5 11.5 20 15 20 18 "
                       + "C20 19.6 19 20.5 17.5 20.5 H6 C4.6 20.5 4 19.6 4 18.5 C4 16 6 14.5 6.2 11 "
                       + "C6.4 7.5 6.5 4 8.5 3 Z"),
                 .path("M14.4 7.4 L15.9 10.6", bold: true)],
    "mouse": [.rect(x: 6, y: 2.5, width: 12, height: 19, radius: 6),
              .path("M12 5.8 V9.4", bold: true)],
]

/// The icon to use for a page, going by the page's name.
func iconKind(_ page: String) -> String {
    if page == "General" { return "general" }
    let name = page.lowercased()
    return ["master", "anywhere", "vertical"].first { name.contains($0) } ?? "mouse"
}

/// An SVG path (absolute M L H V C Z only) as a path.
func svgPath(_ d: String) -> Path {
    var path = Path()
    var numbers: [Double] = []
    var command: Character = " "
    var at = CGPoint.zero

    func flush() {
        switch command {
        case "M" where numbers.count >= 2:
            at = CGPoint(x: numbers[0], y: numbers[1])
            path.move(to: at)
        case "L" where numbers.count >= 2:
            at = CGPoint(x: numbers[0], y: numbers[1])
            path.addLine(to: at)
        case "H" where numbers.count >= 1:
            at.x = numbers[0]
            path.addLine(to: at)
        case "V" where numbers.count >= 1:
            at.y = numbers[0]
            path.addLine(to: at)
        case "C" where numbers.count >= 6:
            at = CGPoint(x: numbers[4], y: numbers[5])
            path.addCurve(to: at, control1: CGPoint(x: numbers[0], y: numbers[1]),
                          control2: CGPoint(x: numbers[2], y: numbers[3]))
        case "Z":
            path.closeSubpath()
        default:
            break
        }
        numbers = []
    }

    var token = ""
    func number() {
        if let value = Double(token) { numbers.append(value) }
        token = ""
    }
    for character in d {
        if character.isLetter {
            number()
            flush()
            command = character
        } else if character == " " || character == "," {
            number()
        } else {
            token.append(character)
        }
    }
    number()
    flush()
    return path
}

/// A page's icon, in the colour of the text around it.
struct PageIcon: View {
    let page: String

    var body: some View {
        GeometryReader { box in
            let scale = min(box.size.width, box.size.height) / 24
            let fit = CGAffineTransform(scaleX: scale, y: scale)
            ZStack {
                ForEach(Array((icons[iconKind(page)] ?? []).enumerated()), id: \.offset) { _, part in
                    switch part {
                    case .path(let d, let bold):
                        svgPath(d).applying(fit)
                            .stroke(style: StrokeStyle(lineWidth: (bold ? 2.2 : 1.5) * scale,
                                                       lineCap: .round, lineJoin: .round))
                    case .rect(let x, let y, let width, let height, let radius):
                        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height),
                             cornerRadius: radius, style: .circular).applying(fit)
                            .stroke(style: StrokeStyle(lineWidth: 1.5 * scale, lineJoin: .round))
                    case .circle(let x, let y, let radius):
                        Path(ellipseIn: CGRect(x: x - radius, y: y - radius,
                                               width: 2 * radius, height: 2 * radius)).applying(fit)
                            .stroke(style: StrokeStyle(lineWidth: 1.5 * scale))
                    }
                }
            }
        }
    }
}
