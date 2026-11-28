// Usage: swift Tools/seticon.swift <icns> <file>  — sets a Finder custom icon on a file.
import AppKit
let a = CommandLine.arguments
guard a.count == 3, let img = NSImage(contentsOfFile: a[1]) else { print("usage: seticon <icns> <file>"); exit(1) }
exit(NSWorkspace.shared.setIcon(img, forFile: a[2], options: []) ? 0 : 1)
