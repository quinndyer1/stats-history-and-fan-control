from pathlib import Path
import subprocess, tempfile
here=Path(__file__).resolve().parent
source=(here.parents[1]/'Modules/Sensors/popup.swift').read_text()
def block(text,start):
 start=text.index(start); pos=text.index('{',start); depth=0
 for i in range(pos,len(text)):
  if text[i]=='{':depth+=1
  elif text[i]=='}':
   depth-=1
   if depth==0:return text[start:i+1]
sensor=block(source,'internal class SensorView:')
chart=block(source,'internal class ChartSensorView:')
classification=block(source,'internal static func temperatureComponent(')
fixtures=r'''
import Cocoa
enum SensorType:String { case temperature,voltage,fan }
enum SensorGroup { case CPU,GPU,other }
protocol Sensor_p { var type:SensorType { get }; var group:SensorGroup { get }; var key:String {get};var name:String{get};var unit:String{get};var value:Double{get};var formattedValue:String{get};var formattedPopupValue:String{get} }
struct Sensor:Sensor_p { var type:SensorType;var group:SensorGroup;var key:String;var name:String;var unit:String;var value:Double;var formattedValue:String{"value"};var formattedPopupValue:String{"popup"} }
class Fan:Sensor_p { let id=1; var type:SensorType{.fan};var group:SensorGroup{.other};var key:String{"F1Ac"};var name:String{"Left"};var unit:String{"RPM"};var value:Double{3000};var formattedValue:String{"3000 RPM"};var formattedPopupValue:String{"3000 RPM"};var percentage:Int{50} }
enum FanValue:String { case percentage,rpm }
class Store { static let shared=Store();func string(key:String,defaultValue:String)->String { defaultValue } }
enum ChartTemperatureAppearance { enum Component:Equatable { case storage,battery,other,ambient,processor } }
struct DoubleValue { let value:Double; var ts=Date();init(_ value:Double){self.value=value} }
enum Scale { case linear }
enum Kit { static var fahrenheit=false;static func temperature(_ value:Double,fractionDigits:Int)->String { fahrenheit ? "\(value*1.8+32)°F" : "\(value)°C" } }
final class LineChartView:NSView {
 var redrawRequests = 0
 override var needsDisplay: Bool {
  get { super.needsDisplay }
  set {
   if newValue { redrawRequests += 1 }
   super.needsDisplay = newValue
  }
 }
 static var created:[LineChartView]=[]
 var component:ChartTemperatureAppearance.Component?;var componentCalls=0;var values:[DoubleValue]=[];var suffix="";var key="";var tooltip:((DoubleValue)->String)?;var smoothingThreshold:Double?
 init(frame:NSRect,num:Int,scale:Scale){super.init(frame:frame);Self.created.append(self)}
 required init?(coder:NSCoder){fatalError()}
 func setSuffix(_ value:String){suffix=value}
 func enableHistory(key:String){self.key=key}
 func setTemperatureComponent(_ value:ChartTemperatureAppearance.Component?){component=value;componentCalls+=1}
 func setDisplaySmoothingThreshold(_ value:Double?){smoothingThreshold=value}
 func setToolTipFunc(_ value:@escaping(DoubleValue)->String){tooltip=value}
 func addValue(_ value:DoubleValue){values.append(value)}
}
class ValueSensorView:NSStackView {
 let callback:()->Void
 init(_ sensor:Sensor_p,width:CGFloat,toggleable:Bool,callback:@escaping()->Void){self.callback=callback;super.init(frame:.zero)}
 required init?(coder:NSCoder){fatalError()}
 var value = ""
 func update(_ value: String, sensor: Sensor_p, isFresh: Bool) { self.value = value }
'''+classification+r'''
}
'''
tests=r'''
let app=NSApplication.shared;app.setActivationPolicy(.prohibited)
var checks=0
func check(_ value:@autoclosure()->Bool,_ text:String){precondition(value(),text);checks+=1}
let cases:[(Sensor,ChartTemperatureAppearance.Component?)]=[
 (Sensor(type:.temperature,group:.CPU,key:"TC0P",name:"CPU die",unit:"°C",value:60),.processor),
 (Sensor(type:.temperature,group:.GPU,key:"TG0D",name:"GPU die",unit:"°C",value:70),.processor),
 (Sensor(type:.temperature,group:.GPU,key:"NAND CH0",name:"NAND",unit:"°C",value:40),.storage),
 (Sensor(type:.temperature,group:.other,key:"TB1T",name:"Battery",unit:"°C",value:32),.battery),
 (Sensor(type:.temperature,group:.other,key:"Ta0P",name:"Ambient",unit:"°C",value:25),.ambient),
 (Sensor(type:.temperature,group:.other,key:"TaLP",name:"Airflow left",unit:"°C",value:35),.other),
 (Sensor(type:.voltage,group:.CPU,key:"VC0C",name:"CPU voltage",unit:"V",value:1.2),nil)
]
let stamp=Date(timeIntervalSince1970:123456)
for (sensor,expected) in cases {
 let before=LineChartView.created.count
 let view=SensorView(sensor,width:264,callback:{})
 let chart=LineChartView.created.last!
 check(LineChartView.created.count==before+1,"init created extra chart")
 check(chart.component==expected && chart.componentCalls==1,"wrong component or repeated polling")
 check(chart.smoothingThreshold==nil,"non-fan chart received RPM smoothing")
 check(chart.values.isEmpty,"init added observation")
 check(chart.key=="sensor.\(sensor.type.rawValue).\(sensor.key)","history key changed")
 view.addHistoryPoint(sensor,date:nil)
 check(chart.values.isEmpty,"missing-date observation recorded")
 view.addHistoryPoint(sensor,date:stamp)
 check(chart.values.count==1 && chart.values[0].value==sensor.value/100 && chart.values[0].ts==stamp,"canonical units/time changed")
 if expected != nil {
  Kit.fahrenheit=false
  check(chart.tooltip!(chart.values[0]).contains("°C"),"Celsius display missing")
  Kit.fahrenheit=true
  check(chart.tooltip!(chart.values[0]).contains("°F"),"Fahrenheit display missing")
  check(chart.values[0].value==sensor.value/100,"Fahrenheit altered stored canonical data")
 }
 check(chart.componentCalls==1,"history append reconfigured/polled color")
}
let fan=ChartSensorView(width:264,suffix:"RPM",key:"fan.0.rpm")
let fanChart=LineChartView.created.last!
fan.update(3000,"RPM",date:stamp)
check(fanChart.component==nil && fanChart.componentCalls==1,"fan incorrectly received temperature color")
check(fanChart.smoothingThreshold==1.5,"fan smoothing threshold differs from 150 RPM")
check(fanChart.tooltip!(fanChart.values[0])=="3000 RPM","fan formatting changed")
#if STATS_HISTORY_ONLY
let fanModel = Fan()
var callbacks = 0
let row = SensorView(fanModel, width:264, callback:{ callbacks+=1 })
guard let series = LineChartView.created.last, let label = row.arrangedSubviews.first as? ValueSensorView else { fatalError("missing RPM row") }
row.update(fanModel)
check(label.value == "3000 RPM","missing RPM in read-only view")
check(series.key=="fan.1.rpm","read-only fan wired to the wrong series")
check(series.suffix=="RPM" && series.smoothingThreshold==1.5,"non-RPM history rendering")
check(row.arrangedSubviews.count == 1,"unexpected controls on fan row")
label.callback()
check(row.arrangedSubviews.count == 2 && callbacks == 1,"RPM chart did not expand")
// A detached AppKit view can clear needsDisplay immediately. Observe
// the invalidation request instead of requiring a visible window.
series.redrawRequests = 0
row.refreshHistory()
check(series.redrawRequests > 0,"RPM chart did not request a redraw")
label.callback()
check(row.arrangedSubviews.count == 1 && callbacks == 2,"RPM chart did not collapse")
print("PASS read-only fan with RPM series and no controls")
#endif
print("PASS \(checks) actual SensorView and ChartSensorView assertions with simulated sensors")
'''
with tempfile.TemporaryDirectory(prefix='stats-sensor-chart-tests-') as directory:
 here=Path(directory)
 (here/'sensor-chart-wiring.swift').write_text(fixtures+'\n'+sensor+'\n'+chart+'\n'+tests)
 for flags in ([], ['-D', 'STATS_HISTORY_ONLY']):
  subprocess.run(['xcrun','swiftc','-swift-version','5',*flags,'-framework','Cocoa',str(here/'sensor-chart-wiring.swift'),'-o',str(here/'test-sensor-chart')],check=True,timeout=180)
  subprocess.run([str(here/'test-sensor-chart')],check=True,timeout=60)
