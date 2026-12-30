#!/bin/bash
# Publishes the server for Linux, swaps it into ~/danrems-stack/app on Lexapro (the last build is kept
# in app.old), recreates the container and prints the running version.
set -euo pipefail
cd "$(dirname "$0")"
out=/private/tmp/danrems-server-publish
rm -rf "$out"
~/.dotnet/dotnet publish DanRemsServer.csproj -c Release -r linux-x64 --self-contained -o "$out" -v q --nologo
host=dano@danolxpc-26
ssh "$host" 'mkdir -p ~/danrems-stack/app.new'
rsync -a --delete "$out"/ "$host":danrems-stack/app.new/
scp -q compose.yml "$host":danrems-stack/compose.yml
ssh "$host" 'cd ~/danrems-stack && rm -rf app.old && { [ -d app ] && mv app app.old || true; } && mv app.new app && docker compose up -d --force-recreate 2>&1 | tail -1 && sleep 3 && curl -s http://100.92.253.126:5076/api/version'
echo
