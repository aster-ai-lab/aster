import Cocoa
import WebKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
final class BackgroundPanel: NSPanel {
 override var canBecomeKey: Bool { false }
 override var canBecomeMain: Bool { false }
}
let panel = BackgroundPanel(contentRect:NSRect(x:10,y:50,width:1190,height:785), styleMask:[.nonactivatingPanel,.titled,.resizable],backing:.buffered,defer:false)
panel.title="Aster AX Test"
panel.hidesOnDeactivate=false
panel.becomesKeyOnlyIfNeeded=true
let config=WKWebViewConfiguration()
config.preferences.inactiveSchedulingPolicy = .none
config.websiteDataStore = .nonPersistent()
let web=WKWebView(frame:panel.contentRect(forFrameRect:panel.frame),configuration:config)
panel.contentView=web
let listener = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main){ _ in
 if app.isActive { print("ACTIVATED");fflush(stdout);app.terminate(nil) }
}
let initial = NSEvent.mouseLocation
let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
var samples = 0, moved = 0, changed = 0
let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
    samples += 1
    if NSEvent.mouseLocation != initial { moved += 1 }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != front { changed += 1 }
    if panel.isKeyWindow || app.isActive { print("ACTIVATED"); fflush(stdout); app.terminate(nil) }
}
panel.ignoresMouseEvents = true
panel.orderBack(nil)
print(panel.windowNumber);fflush(stdout)
DispatchQueue.global().async {
 while let command=readLine(){
 DispatchQueue.main.async {
 if command.hasPrefix("http://127.0.0.1:") { web.load(URLRequest(url:URL(string:command)!)) }
 else if command.hasPrefix("snap-") {
 let pdf = WKPDFConfiguration()
 pdf.rect = web.bounds
 web.createPDF(configuration:pdf){result in
 if case let .success(data)=result {
 try? data.write(to:URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/"+command+".pdf"))
 print("SAVED")
 }else{print("FAILED")}
 fflush(stdout)
 }
 }
 else if command=="quit" {
     print("samples",samples,"pointerChanges",moved,"foregroundChanges",changed)
     fflush(stdout)
     app.terminate(nil)
 }
 else {web.evaluateJavaScript(command){value,error in print(String(describing:value ?? error?.localizedDescription ?? ""));fflush(stdout)}}
 }
 }
 DispatchQueue.main.async {app.terminate(nil)}
}
app.run()
