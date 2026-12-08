#!/bin/sh
# Called by `sudo -A` when a cask needs an admin password.
# Shows a native password dialog and prints the answer for sudo. Nothing is stored or logged.
PROMPT="Homebrew needs your Mac login password to finish upgrading an app."
/usr/bin/osascript <<APPLESCRIPT
try
  set r to (display dialog "$PROMPT" default answer "" with hidden answer with title "Cask Upgrader" with icon caution buttons {"Cancel", "OK"} default button "OK" giving up after 180)
  if gave up of r then error number -128
  return text returned of r
on error
  error number -128
end try
APPLESCRIPT
