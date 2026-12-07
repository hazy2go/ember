#!/bin/bash
# Remove Ember completely.
set -uo pipefail

osascript -e 'quit app "Ember"' 2>/dev/null
pkill -x Ember 2>/dev/null

rm -rf "${HOME}/Applications/Ember.app" /Applications/Ember.app
defaults delete local.ember 2>/dev/null

echo "Ember is gone. Your Mac is on its own now. Good luck."
