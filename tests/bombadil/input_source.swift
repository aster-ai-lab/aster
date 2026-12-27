import Carbon
import Cocoa

func identifier(_ source: TISInputSource) -> String? {
  guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
  return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
}

let args = CommandLine.arguments
if args.count == 2 {
  let sources = TISCreateInputSourceList(nil, false).takeRetainedValue() as! [TISInputSource]
  guard let source = sources.first(where: { identifier($0) == args[1] }),
        TISSelectInputSource(source) == noErr else { exit(1) }
}
guard let current = identifier(TISCopyCurrentKeyboardInputSource().takeRetainedValue()) else { exit(1) }
print(current)
