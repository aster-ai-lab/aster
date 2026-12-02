on run argv
	if (count argv) is not 1 then error "Pass the output of tty from the macOS Terminal tab running Aster."
	set targetTty to item 1 of argv
	tell application "Terminal"
		repeat with terminalWindow in windows
			repeat with terminalTab in tabs of terminalWindow
				if tty of terminalTab is targetTty then
					set font name of terminalTab to "FiraCode-Regular"
					if font name of terminalTab is not "FiraCode-Regular" then error "Install Fira Code Regular and retry."
					return font name of terminalTab
				end if
			end repeat
		end repeat
	end tell
	error "No macOS Terminal tab has TTY " & targetTty
end run
