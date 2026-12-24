#!/bin/zsh
# Writes Config/Local.xcconfig with your signing team and your own bundle IDs.
#
#   Scripts/configure.sh [--force] [TEAM_ID]
set -euo pipefail

root=${0:A:h:h}
config=$root/Config/Local.xcconfig

force=0
team=
for argument in "$@"; do
  case $argument in
    -f|--force) force=1 ;;
    -h|--help) sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*) print -u2 "Unknown option: $argument"; exit 2 ;;
    *) team=$argument ;;
  esac
done

if [[ -e $config && $force == 0 ]]; then
  print "Config/Local.xcconfig already exists, so nothing was changed:"
  grep -v '^//' "$config" | grep . || true
  print "To replace it: Scripts/configure.sh --force"
  print "New bundle IDs make new apps, without the old ones' settings and permissions."
  exit 0
fi

# Xcode's teams, one "ID<tab>name" per line.
teams() {
  defaults export com.apple.dt.Xcode - 2>/dev/null |
    plutil -extract IDEProvisioningTeamByIdentifier xml1 -o - - 2>/dev/null |
    awk '
      /<key>teamID<\/key>/ { want = "id"; next }
      /<key>teamName<\/key>/ { want = "name"; next }
      /<string>/ && want {
        value = $0; sub(/.*<string>/, "", value); sub(/<\/string>.*/, "", value)
        if (want == "id") id = value; else name = value
        want = ""
      }
      /<\/dict>/ && id { print id "\t" name; id = name = "" }
    ' | sort -u
}

if [[ -z $team ]]; then
  found=(${(f)"$(teams || true)"})
  if (( ${#found} == 0 )); then
    print -u2 "No signing team found. Add your Apple ID in Xcode > Settings > Accounts,"
    print -u2 "then run this again, or pass the team ID: Scripts/configure.sh TEAM_ID"
    exit 1
  elif (( ${#found} > 1 )); then
    print -u2 "Xcode has several teams. Run this again with the one to use:"
    for line in $found; do
      print -u2 "  Scripts/configure.sh ${line%%$'\t'*}    # ${line#*$'\t'}"
    done
    exit 1
  fi
  team=${found[1]%%$'\t'*}
fi

team=${team:u}
if [[ ! $team =~ '^[A-Z0-9]{10}$' ]]; then
  print -u2 "A team ID is ten letters and digits, not \"$team\"."
  exit 1
fi

prefix=com.example.${team:l}
cat > "$config" <<CONFIG
// This machine's signing. Not committed.
DEVELOPMENT_TEAM = $team
APP_BUNDLE_ID = $prefix.macpuppet
HELPER_BUNDLE_ID = $prefix.macpuppethelper
CONFIG
print "Wrote Config/Local.xcconfig for team $team."

if command -v xcodegen >/dev/null; then
  xcodegen --quiet --spec "$root/project.yml"
  print "Generated MacPuppet.xcodeproj."
  print "\nNext: build the Mac helper, then the iPhone app, as in README.md."
else
  print "\nNext: brew install xcodegen, run xcodegen in the project folder, then build the"
  print "Mac helper and the iPhone app, as in README.md."
fi
print "Your iPhone app's bundle ID is $prefix.macpuppet."
