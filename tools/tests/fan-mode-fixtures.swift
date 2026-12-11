let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let output = CommandLine.arguments[1]
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
    checks += 1
}
private func buttons(_ control: ModeSwitch) -> [NSButton] { control.arrangedSubviews.compactMap { $0 as? NSButton } }
private func selected(_ control: ModeSwitch) -> [String] { buttons(control).filter { $0.state == .on }.map { $0.title } }
func snapshot(_ view: NSView) -> NSBitmapImageRep {
    view.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    return bitmap
}
func pixels(_ bitmap: NSBitmapImageRep) -> Data { Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh) }
private let control = ModeSwitch(.automatic)
control.frame = NSRect(x: 0,y: 0,width: 264,height: 28)
expect(selected(control) == ["Automatic"], "initial Automatic selection missing")
control.change(earlyCooling: true)
expect(selected(control) == ["Cooler"], "Cooler selection missing")
var calls: [String] = []
control.autoCallback = { calls.append("Automatic") }
control.manualCallback = { calls.append("Manual") }
control.earlyCoolingCallback = { calls.append("Cooler") }
for title in ["Automatic","Manual","Cooler","Cooler"] {
    buttons(control).first { $0.title == title }!.performClick(nil)
    expect(selected(control) == [title], "click left incorrect/multiple selected state")
}
expect(calls == ["Automatic","Manual","Cooler","Cooler"], "click duplicated or lost callback")
expect(buttons(control).allSatisfy { $0.accessibilityLabel() == $0.title }, "missing accessibility label")
expect(buttons(control).allSatisfy { $0.accessibilityRole() == .radioButton }, "radio selection accessibility was lost")
expect(buttons(control).map { ($0.accessibilityValue() as? NSNumber)?.boolValue } == [false,true,false], "selected accessibility values incorrect")

for theme in ["dark", "light"] {
    let appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)!
    let host = NSView(frame: NSRect(x: 0,y: 0,width: 264,height: 130))
    host.appearance = appearance
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = appearance
    window.contentView = host
    for (index,mode) in ["Automatic","Cooler","Manual"].enumerated() {
        let row = ModeSwitch(.automatic)
        row.frame = NSRect(x:0,y: CGFloat(2-index)*44+7,width:264,height:28)
        row.appearance = appearance
        row.change(auto: mode == "Automatic", manual: mode == "Manual", earlyCooling: mode == "Cooler")
        host.addSubview(row)
        row.layoutSubtreeIfNeeded()
        expect(selected(row) == [mode], "selection did not follow appearance")
        let selectedButton = buttons(row).first { $0.title == mode }!
        let old = pixels(snapshot(selectedButton))
        row.viewDidChangeEffectiveAppearance()
        expect(pixels(snapshot(selectedButton)) == old, "appearance refresh changed stable rendering")
        expect(buttons(row).allSatisfy { $0.bounds.width >= 83 && $0.bounds.height >= 24 }, "segment hit area too small")
        for button in buttons(row) {
            let required = (button.title as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:11,weight:button.state == .on ? .semibold : .medium)]).width + (button.state == .on ? 13 : 0) + 8
            expect(required < button.bounds.width,"title/check clipped")
        }
        // Compare the exact selected and unselected drawings of the same segment.
        // A state must stay visually distinguishable even without a key window.
        selectedButton.state = .off
        expect(pixels(snapshot(selectedButton)) != old,"selected appearance is indistinguishable")
        selectedButton.state = .on
        expect(pixels(snapshot(selectedButton)) == old,"restoring selected state changed drawing")
    }
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 528, pixelsHigh: 260,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = host.bounds.size
    appearance.performAsCurrentDrawingAppearance {
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.windowBackgroundColor.setFill()
        host.bounds.fill()
        host.displayIgnoringOpacity(host.bounds, in: context)
        NSGraphicsContext.restoreGraphicsState()
    }
    let png = bitmap.representation(using:.png,properties:[:])!
    try! png.write(to:URL(fileURLWithPath:output).appendingPathComponent("modes-\(theme).png"))
}
print("PASS \(checks) actual AppKit fan-mode assertions; offscreen renders only, no hardware/settings access")
