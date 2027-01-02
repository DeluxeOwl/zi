// Draws the picture that shows which switch to turn on: swift assets/make-help.swift
// allow-27.png has the name macOS 27 gives the list, allow.png the one from before.
import AppKit
import SwiftUI

let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let icon = NSImage(contentsOf: dir.appendingPathComponent("Zi.icns"))!
let red = Color(red: 0.93, green: 0.22, blue: 0.27)

struct Toggle: View {
    var on: Bool
    var body: some View {
        Capsule().fill(on ? Color.blue : Color.white.opacity(0.16)).frame(width: 38, height: 22)
            .overlay(alignment: on ? .trailing : .leading) { Circle().fill(.white.opacity(on ? 1 : 0.55)).padding(2) }
    }
}

// Some other app, or another page in the sidebar.
struct Blank: View {
    var width: CGFloat
    var size: CGFloat = 24
    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: size / 4).fill(.white.opacity(0.13)).frame(width: size, height: size)
            Capsule().fill(.white.opacity(0.13)).frame(width: width, height: 8)
        }
    }
}

struct Step: View {
    var n: Int
    var text: String
    var body: some View {
        HStack(spacing: 9) {
            Text("\(n)").font(.system(size: 13, weight: .bold)).frame(width: 24, height: 24).background(red, in: Circle())
            Text(text).font(.system(size: 15, weight: .medium))
        }
    }
}

struct Help: View {
    var list: String
    var sidebar: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.85)).frame(width: 11, height: 11) }
            }.padding(.bottom, 8)
            Blank(width: 54, size: 18)
            Blank(width: 78, size: 18)
            Blank(width: 62, size: 18)
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").font(.system(size: 11)).frame(width: 18, height: 18)
                    .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 5))
                Text("Privacy & Security").font(.system(size: 12, weight: .semibold))
            }
            .padding(6).frame(maxWidth: .infinity, alignment: .leading)
            .background(.blue, in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, -6)
            Blank(width: 70, size: 18)
            Blank(width: 48, size: 18)
        }
        .padding(16).frame(width: 176).frame(maxHeight: .infinity, alignment: .top).background(.white.opacity(0.05))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 0) {
                sidebar
                VStack(alignment: .leading, spacing: 14) {
                    Text(list).font(.system(size: 14, weight: .bold))
                    VStack(spacing: 0) {
                        HStack { Blank(width: 88); Spacer(); Toggle(on: false) }.padding(12)
                        HStack { Blank(width: 64); Spacer(); Toggle(on: true).opacity(0.35) }.padding(12)
                        HStack(spacing: 9) {
                            Image(nsImage: icon).resizable().frame(width: 32, height: 32).padding(-4)
                            Text("Zi").font(.system(size: 15, weight: .semibold))
                            Spacer()
                            Toggle(on: true)
                        }
                        .padding(12)
                        .background(red.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(red, lineWidth: 2.5) }
                        .overlay(alignment: .bottomTrailing) {
                            Image(nsImage: NSCursor.pointingHand.image).resizable().scaledToFit().frame(width: 30).offset(x: -8, y: 17)
                        }
                        HStack { Blank(width: 102); Spacer(); Toggle(on: false) }.padding(12)
                    }
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(16).frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(height: 262)
            .background(Color(white: 0.15)).clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)) }
            VStack(alignment: .leading, spacing: 10) {
                Step(n: 1, text: "Find Zi in the list")
                Step(n: 2, text: "Turn its switch on")
            }
            Text("Already on, but Zi doesn’t paste? Select Zi, remove it with −, and click Allow… again.")
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
        }
        .foregroundStyle(.white).padding(22).frame(width: 560).background(Color(white: 0.09))
    }
}

MainActor.assumeIsolated {
    for (file, list) in [("allow-27", "Device Control and Data Access"), ("allow", "Accessibility")] {
        let r = ImageRenderer(content: Help(list: list).environment(\.colorScheme, .dark))
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: r.cgImage!)
        try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(file + ".png"))
    }
}
