#!/usr/bin/env bash
set -euo pipefail

echo "🚀 Installing DeployHub..."
if [ ! -d "backend" ]; then
  echo "Downloading DeployHub release archive..."
  LATEST_URL=$(curl -fsSL https://api.github.com/repos/AdityaPatra-dev/DeployHub/releases/latest | grep -oE 'https://[^"]+deployhub-[^"]+\.tar\.gz' | head -n1)
  curl -fsSL "$LATEST_URL" -o deployhub.tar.gz
  tar -xzf deployhub.tar.gz
  cd deployhub-*
fi

python3 -m venv .venv
source .venv/bin/activate
if [ -f backend/requirements.txt ]; then
  pip install -r backend/requirements.txt
fi
echo "✅ DeployHub environment ready. See README.md or Makefile for running backend/helm/infra."
