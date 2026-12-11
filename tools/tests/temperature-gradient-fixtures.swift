
import Cocoa
let application = NSApplication.shared
var checks = 0
func check(_ condition: @autoclosure()->Bool, _ description:String) {
    checks += 1
    if !condition() { fatalError(description) }
}
let components: [ChartTemperatureAppearance.Component] = [.processor,.battery,.storage,.ambient,.other]
for component in components {
    let bounds = ChartTemperatureAppearance.bounds(for: component)
    check(bounds.upper > bounds.lower, "nonempty Celsius bounds")
    let lower = ChartTemperatureAppearance.evaluate(celsius: bounds.lower, baseline:nil,component:component)!
    let upper = ChartTemperatureAppearance.evaluate(celsius: bounds.upper, baseline:nil,component:component)!
    check(lower.fraction == 0 && upper.fraction == 1, "absolute endpoints")
    check(lower.description == "Cool" && upper.description == "Hot", "absolute classifications")
    for maximumCelsius in [35.0,50,80,120] {
        let y: (Double)->CGFloat = { max(0,$0)/maximumCelsius * 100 }
        let gradient = ChartTemperatureGradient(component:component,x:0,y:y)
        check(gradient != nil, "valid autoscale gradient")
        check(abs(gradient!.end.y-150/maximumCelsius*100) < 0.00001, "Celsius endpoints independent of component/window")
        let flipped=ChartTemperatureGradient(component:component,x:0,y:{100-y($0)})
        check(flipped != nil && flipped!.start.y > flipped!.end.y, "flip preserves directional Celsius mapping")
    }
    let warm = bounds.lower + (bounds.upper-bounds.lower)*0.55
    let hot = bounds.lower + (bounds.upper-bounds.lower)*0.82
    check(ChartTemperatureAppearance.evaluate(celsius:warm+0.001,baseline:nil,component:component)!.description == "Warm", "warm bound stable")
    check(ChartTemperatureAppearance.evaluate(celsius:hot+0.001,baseline:nil,component:component)!.description == "Hot", "hot bound stable")
}
check(ChartTemperatureGradient(component:.processor,x:0,y:{_ in 0}) == nil, "degenerate geometry omitted")
check(ChartTemperatureGradient(component:.processor,x:0,y:{_ in .nan}) == nil, "invalid geometry omitted")
check(ChartTemperatureAppearance.evaluate(celsius:.nan,baseline:nil,component:.processor)==nil,"invalid readings not colored")
check(ChartTemperatureAppearance.evaluate(celsius:151,baseline:nil,component:.processor)==nil,"out-of-range reading not colored")

func rgba(_ color: NSColor)->[Double] {
    let rgb=color.usingColorSpace(.deviceRGB)!
    return [rgb.redComponent,rgb.greenComponent,rgb.blueComponent].map(Double.init)
}
// The palette has no jumps at former hard boundaries.
for boundary in [0.4,0.55,0.82] {
    let a=rgba(ChartTemperatureAppearance.color(fraction:boundary-0.000001))
    let b=rgba(ChartTemperatureAppearance.color(fraction:boundary+0.000001))
    check(zip(a,b).allSatisfy {abs($0-$1)<0.001},"continuous temperature hue")
}


func linearLuminance(_ components:[Double])->Double {
    let c=components.map { $0 <= 0.04045 ? $0/12.92 : pow(($0+0.055)/1.055,2.4) }
    return c[0]*0.2126+c[1]*0.7152+c[2]*0.0722
}
for (appearance,dark) in [(NSAppearance.Name.aqua,false),(.darkAqua,true)] {
    NSAppearance(named:appearance)!.performAsCurrentDrawingAppearance {
        for maximum in [65.0,100] {
            for temperature in [32.0,45,55,60,63,75,80,95] where temperature < maximum {
                let width=400,height=240
                let space=CGColorSpaceCreateDeviceRGB()
                let context=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue)!
                let background=NSColor.windowBackgroundColor.usingColorSpace(.deviceRGB)!
                context.setFillColor(background.cgColor);context.fill(CGRect(x:0,y:0,width:width,height:height))
                let mapY:(Double)->CGFloat={20+max(0,$0)/maximum*180}
                let gradient=ChartTemperatureGradient(component:.processor,x:0,darkMode:dark,y:mapY)!
                let path=NSBezierPath();path.move(to:CGPoint(x:10,y:mapY(temperature)));path.line(to:CGPoint(x:390,y:mapY(temperature)))
                gradient.draw(in:path,context:context,opacity:1,strokeWidth:4)
                let buffer=context.data!.assumingMemoryBound(to:UInt8.self)
                let offset=((height-1-Int(mapY(temperature)))*width+200)*4
                let pixel=(0..<3).map {Double(buffer[offset+$0])/255}
                let expected=rgba(ChartTemperatureAppearance.evaluate(celsius:temperature,baseline:nil,component:.processor)!.displayColor(darkMode:dark))
                check(zip(pixel,expected).allSatisfy {abs($0-$1)<0.045},"raster stroke matches fixed Celsius palette at \(temperature) scale\(maximum) \(appearance)")
                let luminance=linearLuminance(pixel), bg=linearLuminance(rgba(background))
                let contrast=(max(luminance,bg)+0.05)/(min(luminance,bg)+0.05)
                check(contrast >= 3,"readable stroke contrast \(contrast) at\(temperature) \(appearance)")
            }
        }
    }
}
let image=NSImage(size:NSSize(width:900,height:540))
image.lockFocus()
NSColor.windowBackgroundColor.setFill();NSBezierPath(rect:NSRect(x:0,y:0,width:900,height:540)).fill()
let titleAttributes:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:16,weight:.semibold),.foregroundColor:NSColor.labelColor]
let labelAttributes:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:11),.foregroundColor:NSColor.secondaryLabelColor]
"Fixed temperature colors · same readings, different scales".draw(at:NSPoint(x:24,y:505),withAttributes:titleAttributes)
for (row,maximum) in [100.0,65].enumerated() {
    let origin=NSPoint(x:30,y:CGFloat(1-row)*215+50)
    let y:(Double)->CGFloat={origin.y+CGFloat(max(0,$0)/maximum)*170}
    let gradient=ChartTemperatureGradient(component:.processor,x:origin.x,y:y)!
    let context=NSGraphicsContext.current!.cgContext
    let values:[Double]=[32,35,44,55,63,60,48,52,43,34]
    let path=NSBezierPath();path.move(to:NSPoint(x:origin.x,y:y(values[0])))
    for (index,value) in values.enumerated().dropFirst(){path.line(to:NSPoint(x:origin.x+CGFloat(index)*45,y:y(value)))}
    let fill=path.copy() as! NSBezierPath
    fill.line(to:NSPoint(x:origin.x+405,y:origin.y));fill.line(to:origin);fill.close()
    gradient.draw(in:fill,context:context,opacity:0.24)
    gradient.draw(in:path,context:context,opacity:1,strokeWidth:2)
    "Maximum plotted scale: \(Int(maximum))°C — canonical color unchanged".draw(at:NSPoint(x:origin.x,y:origin.y-24),withAttributes:labelAttributes)
    for (index,value) in [35.0,55,65,80,95].enumerated() {
        let x=CGFloat(520+index*68)
        let rectangle=NSRect(x:x,y:origin.y+40,width:46,height:100)
        ChartTemperatureAppearance.evaluate(celsius:value,baseline:nil,component:.processor)!.color.setFill()
        NSBezierPath(roundedRect:rectangle,xRadius:5,yRadius:5).fill()
        "\(Int(value))°C".draw(at:NSPoint(x:x+3,y:origin.y+18),withAttributes:labelAttributes)
    }
}
image.unlockFocus()
let representation=NSBitmapImageRep(data:image.tiffRepresentation!)!
let png=representation.representation(using:.png,properties:[:])!
try! png.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))

let benchmarkContext=CGContext(data:nil,width:600,height:150,bitsPerComponent:8,bytesPerRow:2400,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
let benchmarkCurve=NSBezierPath();benchmarkCurve.move(to:CGPoint(x:0,y:50))
for index in 1..<1200 {
    let x=CGFloat(index)*0.5
    let height=CGFloat(55+20*sin(Double(index)/70))
    benchmarkCurve.curve(to:CGPoint(x:x,y:height),controlPoint1:CGPoint(x:x-0.34,y:height),controlPoint2:CGPoint(x:x-0.16,y:height))
}
let benchmarkFill=benchmarkCurve.copy() as! NSBezierPath
benchmarkFill.line(to:CGPoint(x:600,y:0));benchmarkFill.line(to:.zero);benchmarkFill.close()
let benchmarkStart=ProcessInfo.processInfo.systemUptime
let draws=100
for _ in 0..<draws {
    let gradient=ChartTemperatureGradient(component:.processor,x:0,darkMode:true,y:{ value in CGFloat(value) })!
    gradient.draw(in:benchmarkFill,context:benchmarkContext,opacity:0.24)
    gradient.draw(in:benchmarkCurve,context:benchmarkContext,opacity:1,strokeWidth:1)
}
let milliseconds=(ProcessInfo.processInfo.systemUptime-benchmarkStart)*1000/Double(draws)
print(String(format:"OFFSCREEN 1200cubicsegments gradientfill+stroke mean %.3fms/draw (%d draws)",milliseconds,draws))
print("PASS \(checks) temperature palette/geometry checks")
