on run argv
  set promptText to item 1 of argv
  set delaySeconds to 1.5
  if (count of argv) is greater than 1 then
    try
      set delaySeconds to (item 2 of argv) as number
    end try
  end if

  tell application "Codex"
    activate
  end tell

  delay delaySeconds
  set the clipboard to promptText

  tell application "System Events"
    tell process "Codex"
      set frontmost to true
      keystroke "v" using command down
      key code 36
    end tell
  end tell
end run
