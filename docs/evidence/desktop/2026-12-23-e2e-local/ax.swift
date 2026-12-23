import Carbon
import Cocoa

let args = CommandLine.arguments
let pid = pid_t(args[1])!
let root = AXUIElementCreateApplication(pid)
func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
  var v: CFTypeRef?
  if AXUIElementCopyAttributeValue(el, name as CFString, &v) != .success { return nil }
  return v
}
func desc(_ el: AXUIElement) -> String {
  ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXHelp", "AXSelectedText"]
    .compactMap { attr(el, $0) as? String }.filter { !$0.isEmpty }.joined(separator: " ").prefix(160).description
}
var tree: [AXUIElement] = []
func walk(_ el: AXUIElement, _ depth: Int) {
  if depth > 35 || tree.count > 800 { return }
  tree.append(el)
  if args[2] == "tree" { print(tree.count - 1, String(repeating: " ", count: depth), desc(el)) }
  for c in attr(el, "AXChildren") as? [AXUIElement] ?? [] { walk(c, depth + 1) }
}
func key(_ n: UInt16, _ flags: CGEventFlags = [], _ str: String = "") {
  for down in [true, false] {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: n, keyDown: down)!
    e.flags = flags
    if !str.isEmpty {
      let u = Array(str.utf16)
      e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
    }
    if args[2] == "input" {
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { exit(2) }
      e.post(tap: .cghidEventTap)
    } else {
      e.postToPid(pid)
    }
  }
  usleep(85000)
}
switch args[2] {
case "active":
  print(
    AXIsProcessTrusted(),
    NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false)
case "key", "input": for k in args.dropFirst(3) { key(UInt16(k)!) }
case "cmd": key(UInt16(args[3])!, .maskCommand)
case "text": for ch in args[3] { key(0, [], String(ch)) }
case "ime":
  let list = TISCreateInputSourceList(nil, false).takeRetainedValue() as! [TISInputSource]
  for s in list {
    guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { continue }
    let id = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    if args[3] == "current"
      && TISGetInputSourceProperty(s, kTISPropertyInputSourceIsSelected)
        == Unmanaged.passUnretained(kCFBooleanTrue!).toOpaque()
    {
      print(id)
    }
  }
default:
  for w in attr(root, "AXWindows") as? [AXUIElement] ?? [] { walk(w, 0) }
  if let bar = attr(root, "AXExtrasMenuBar") { walk(bar as! AXUIElement, 0) }
  if args.count > 3 {
    guard let el = tree.first(where: { desc($0).hasPrefix(args[3]) }) else { exit(5) }
    if args[2] == "right" || args[2] == "left" {
      guard desc(el).contains("AXMenuExtra") || desc(el) == "AXMenuItem Quit" else { exit(3) }
      var pos = CGPoint.zero
      var size = CGSize.zero
      AXValueGetValue(attr(el, "AXPosition") as! AXValue, .cgPoint, &pos)
      AXValueGetValue(attr(el, "AXSize") as! AXValue, .cgSize, &size)
      pos.x += size.width / 2
      pos.y += size.height / 2
      print(pos, size)
      guard size.width > 0 && size.height > 0 && pos.x > 0 && pos.y < 280 else { exit(4) }
      let right = args[2] == "right"
      for down in [true, false] {
        let e = CGEvent(
          mouseEventSource: nil,
          mouseType: right
            ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp),
          mouseCursorPosition: pos, mouseButton: right ? .right : .left)!
        e.post(tap: .cghidEventTap)
        usleep(90000)
      }
    } else if args[2] == "setfocus" {
      print(AXUIElementSetAttributeValue(el, "AXFocused" as CFString, kCFBooleanTrue).rawValue)
    } else if args[2] == "value" {
      print(attr(el, "AXValue") as? String ?? "")
    } else {
      print(AXUIElementPerformAction(el, args[2] as CFString).rawValue)
    }
  }
}
