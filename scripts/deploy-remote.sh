#!/usr/bin/env bash
# Runs ON THE SERVER, called over SSH by .github/workflows/deploy.yaml.
# The workflow has already uploaded a prebuilt bundle to $APP_DIR/.deploy-incoming.
# Nothing here installs or builds: it migrates, swaps files in place, restarts PM2,
# and puts the previous copy back if the new one does not come up.
#
# Usage: deploy-remote.sh <app-dir>
set -euo pipefail

APP_DIR="${1:?usage: deploy-remote.sh <app-dir>}"
INCOMING="$APP_DIR/.deploy-incoming"
PREVIOUS="$APP_DIR/.deploy-previous"
APP_NAME="triads-backend"
ITEMS=(dist node_modules prisma package.json ecosystem.config.js)

# Non-interactive SSH shells skip ~/.bashrc, so set up PATH by hand:
# nvm for Node, and pnpm's global bin (where pm2 is installed with `pnpm add -g`).
export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
export PNPM_HOME="${PNPM_HOME:-$HOME/.local/share/pnpm}"
[ -d "$PNPM_HOME" ] && export PATH="$PNPM_HOME:$PATH"

log() { echo "[deploy] $*"; }

# Fail before touching anything if a tool is missing.
for tool in node pm2 rsync curl; do
	command -v "$tool" >/dev/null || { log "ERROR: '$tool' not found on PATH ($PATH)"; exit 1; }
done

cd "$APP_DIR"
[ -f .env ] || { log "ERROR: $APP_DIR/.env is missing; the server owns it, create it once."; exit 1; }
[ -f "$INCOMING/dist/src/main.js" ] || { log "ERROR: no bundle in $INCOMING"; exit 1; }

PORT="$(grep -E '^APP_PORT=' .env | tail -n1 | cut -d= -f2- | tr -d "\"' \r")"
PORT="${PORT:-3000}"

# Copy the deployable items from $1 to $2, replacing what is there.
# Only these items are touched: .env, data/, logs/ and anything else in APP_DIR stay as they are.
sync_items() {
	local src="$1" dst="$2"
	mkdir -p "$dst"
	for item in "${ITEMS[@]}"; do
		if [ -d "$src/$item" ]; then
			rsync -a --delete "$src/$item/" "$dst/$item/"
		elif [ -e "$src/$item" ]; then
			rsync -a "$src/$item" "$dst/$item"
		fi
	done
}

restart_app() {
	# If PM2 already runs the app from another folder (e.g. the old runner's _work dir),
	# drop it so it is started fresh from APP_DIR.
	local cwd
	cwd="$(pm2 jlist 2>/dev/null | node -e '
		let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{
			try{const p=JSON.parse(s).find(p=>p.name===process.argv[1]);console.log(p?p.pm2_env.pm_cwd:"")}catch{console.log("")}
		})' "$APP_NAME")"
	if [ -n "$cwd" ] && [ "$(realpath "$cwd")" != "$(realpath "$APP_DIR")" ]; then
		log "PM2 runs $APP_NAME from $cwd; moving it to $APP_DIR"
		pm2 delete "$APP_NAME"
	fi
	pm2 startOrRestart ecosystem.config.js --env production --update-env
	pm2 save
}

healthy() {
	for _ in $(seq 1 30); do
		if curl -fs -o /dev/null "http://127.0.0.1:$PORT/docs"; then return 0; fi
		sleep 2
	done
	return 1
}

# 1. Migrate first, with the NEW bundle's Prisma, before any live file changes.
#    If this fails, production is untouched.
log "Running prisma migrate deploy"
(
	set -a
	# shellcheck disable=SC1091
	. ./.env
	set +a
	"$INCOMING/node_modules/.bin/prisma" migrate deploy --schema "$INCOMING/prisma/schema.prisma"
)

# 2. Keep one backup of what is live now.
HAVE_PREVIOUS=0
if [ -f "$APP_DIR/dist/src/main.js" ] && [ -d "$APP_DIR/node_modules" ]; then
	log "Backing up live copy to $PREVIOUS"
	sync_items "$APP_DIR" "$PREVIOUS"
	HAVE_PREVIOUS=1
fi

rollback() {
	trap - ERR
	set +e
	if [ "$HAVE_PREVIOUS" = 1 ]; then
		log "Rolling back to previous copy (database migrations are NOT reverted)"
		sync_items "$PREVIOUS" "$APP_DIR"
		restart_app
		if healthy; then log "Rollback is healthy"; else log "ERROR: rollback is not healthy either"; fi
	else
		log "No previous copy to roll back to"
	fi
	exit 1
}

# 3. Overwrite in place and restart. From here on, ANY failing command rolls back.
set -o errtrace
trap 'log "ERROR: a step failed after the swap (line $LINENO)"; rollback' ERR
log "Installing new bundle in $APP_DIR"
sync_items "$INCOMING" "$APP_DIR"
restart_app

# 4. Health check; roll back on failure.
if healthy; then
	trap - ERR
	log "Healthy on port $PORT"
	pm2 status "$APP_NAME" || true
	exit 0
fi

log "ERROR: health check failed on http://127.0.0.1:$PORT/docs"
pm2 logs "$APP_NAME" --lines 50 --nostream || true
rollback
