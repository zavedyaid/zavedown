#!/bin/sh
# Jalankan service engine AM (am-render). Sengaja di luar repo: paket am-render
# menolak import addon native dari path "private source" (folder repo).
set -e
DIR=/root/zavedown-am-engine
PORT=${AM_ENGINE_PORT:-3560}
export PATH=/root/.hermes/tools/node-26.12.1-linux-x64/bin:$PATH
export EGL_PLATFORM=surfaceless
export AM_ENGINE_PORT=$PORT
export AM_ENGINE_MAX=${AM_ENGINE_MAX:-6}
export AM_ENGINE_IDLE_MS=${AM_ENGINE_IDLE_MS:-900000}
export AM_CACHE_DIR=/root/zavedown/server/.spool/ampreset/engine-cache
cd "$DIR"
exec node engine-service.mjs
