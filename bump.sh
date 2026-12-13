#!/bin/sh
# Run before each publish so open apps offer "New version available".
v=$(date -u +%Y-%m-%d.%H%M%S)
sed -i "s/^const APP_VERSION='[^']*'/const APP_VERSION='$v'/" "$(dirname "$0")/index.html"
echo "$v"
