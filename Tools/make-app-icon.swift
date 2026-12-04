// Creates the app icon, an Icon Composer file. Run from the project folder:
//
//     swift Tools/make-app-icon.swift
//
// The icon has no shape or margins of its own. macOS adds its standard rounded shape, and
// makes the dark, clear and tinted versions. An icon that brings its own shape gets shrunk
// and put inside a gray frame.
//
// The arches use the same numbers as EchoMark (Mayu Echo/Shared/Components/EchoMark.swift).
// If you change one, change both.

import CoreGraphics
import Foundation

let icon = URL(fileURLWithPath: "Mayu Echo/AppIcon.icon", isDirectory: true)
let assets = icon.appendingPathComponent("Assets", isDirectory: true)

/// Icon Composer's canvas, in points.
let canvas: CGFloat = 1_024
/// The size of the mark's frame. The mark itself fills about 85% of the width.
let side: CGFloat = 745

/// One arch, as a filled outline. Outlines draw the same everywhere, but strokes may not.
func archOutline(left: CGFloat, start: CGFloat) -> CGPath {
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: (canvas - side) / 2 + x * side, y: (canvas - side) / 2 + y * side)
    }

    let radius: CGFloat = 0.18
    let springLine: CGFloat = 0.26 + radius
    let arch = CGMutablePath()
    arch.move(to: point(left, start))
    arch.addLine(to: point(left, springLine))
    arch.addArc(
        center: point(left + radius, springLine), radius: radius * side,
        startAngle: .pi, endAngle: 0, clockwise: false
    )
    arch.addLine(to: point(left + radius * 2, 0.76))

    return arch
        .copy(strokingWithWidth: side * 0.13, lineCap: .round, lineJoin: .round, miterLimit: 10)
        .normalized(using: .winding)
}

func svg(_ path: CGPath) -> String {
    var data: [String] = []

    path.applyWithBlock { element in
        func points(_ count: Int) -> String {
            (0..<count)
                .map { String(format: "%.2f %.2f", element.pointee.points[$0].x, element.pointee.points[$0].y) }
                .joined(separator: " ")
        }

        switch element.pointee.type {
        case .moveToPoint: data.append("M" + points(1))
        case .addLineToPoint: data.append("L" + points(1))
        case .addQuadCurveToPoint: data.append("Q" + points(2))
        case .addCurveToPoint: data.append("C" + points(3))
        case .closeSubpath: data.append("Z")
        @unknown default: break
        }
    }

    let size = Int(canvas)
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(size)" height="\(size)" viewBox="0 0 \(size) \(size)">
      <path fill="#f7f7f7" d="\(data.joined(separator: " "))"/>
    </svg>

    """
}

// Front to back. The solid arch covers where the two meet.
let layers: [(name: String, outline: CGPath, opacity: Double)] = [
    ("First arch", archOutline(left: 0.14, start: 0.76), 1),
    ("Echo", archOutline(left: 0.50, start: 0.44), 0.38),
]

try? FileManager.default.removeItem(at: icon)
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

var layerSettings: [[String: Any]] = []

for layer in layers {
    let file = layer.name.lowercased().replacingOccurrences(of: " ", with: "-") + ".svg"
    try svg(layer.outline).write(to: assets.appendingPathComponent(file), atomically: true, encoding: .utf8)
    layerSettings.append(["name": layer.name, "image-name": file, "opacity": layer.opacity, "glass": false])
}

let settings: [String: Any] = [
    // Slightly lighter at the top.
    "fill": [
        "linear-gradient": ["extended-gray:0.23000,1.00000", "extended-gray:0.07000,1.00000"],
        "orientation": ["start": ["x": 0.5, "y": 0], "stop": ["x": 0.5, "y": 1]],
    ],
    "groups": [[
        "layers": layerSettings,
        "shadow": ["kind": "none", "opacity": 0.5],
        "translucency": ["enabled": false, "value": 0.5],
    ]],
    "supported-platforms": ["squares": ["macOS"]],
]

try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
    .write(to: icon.appendingPathComponent("icon.json"))
print("Wrote \(icon.path)")
