#!/usr/bin/env bash
#
# Production deployment for CaCaBoo.
#
# Images are built on the deployment machine and shipped to the server as image
# tarballs. The server never sees the repository: no git, no source checkout,
# no on-server build. The only files written to the server are the compose file
# (docker-compose.prod.yml, also exposed as docker-compose.yml) and, on request
# only, .env. Data directories (docker/mysql, docker/sms/data, storage/*) and
# named volumes are never removed or rewritten.
#
# Usage:
#   ./deploy.sh build                 build all production images locally
#   ./deploy.sh deploy                build + ship images and start services
#   ./deploy.sh deploy --env          additionally replace the remote .env
#   ./deploy.sh deploy --no-build     ship already built images
#   ./deploy.sh rollback              start the previously deployed revision
#   ./deploy.sh prune-sources         move the old checkout out of the way
#                                     (only after a confirmed deployment)
#   ./deploy.sh status                remote service/image/disk overview
#   ./deploy.sh clean                 drop dangling images on the server
#
# Configuration (environment or defaults below):
#   TARGET      ssh destination of the production host   (default admiloc@192.168.5.28)
#   JUMP        ssh jump host in front of TARGET         (default admiloc@10.0.0.100)
#   REMOTE_DIR  application directory on the server      (default /opt/cacaboo)
#   APP_TAG     image tag to deploy                      (default: current git SHA)
#
# The connection is always made through JUMP: the production host is only
# reachable from there, and its authorised key lives on the jump host.

set -euo pipefail

TARGET=${TARGET:-admiloc@192.168.5.28}
JUMP=${JUMP:-admiloc@10.0.0.100}
REMOTE_DIR=${REMOTE_DIR:-/opt/cacaboo}
SSH_OPTS=${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new}
PREFIX=cacaboo

GIT_SHA=$(git rev-parse --short=8 HEAD 2>/dev/null || echo dev)
APP_TAG=${APP_TAG:-$GIT_SHA}

BUILD=1
SHIP_ENV=0
WITH_BASE=0
DRY_RUN=0
ALLOW_DIRTY=${ALLOW_DIRTY:-0}
ACTION=${1:-}
shift || true

for arg in "$@"; do
    case "$arg" in
        --no-build) BUILD=0 ;;
        --env) SHIP_ENV=1 ;;
        --with-base) WITH_BASE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --tag=*) APP_TAG=${arg#--tag=} ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

# service -> "dockerfile build-context"; the tag is the same for all of them so
# a deployment is always a consistent set of images.
declare -A IMAGES=(
    [php-fpm]="docker/php-fpm/Dockerfile.prod ."
    [nginx]="docker/nginx/Dockerfile.prod ."
    [sms-service]="sms-service/Dockerfile sms-service"
    [reminder-worker]="docker/reminder-worker/Dockerfile docker/reminder-worker"
    [backup-worker]="docker/backup-worker/Dockerfile docker/backup-worker"
    [telegram-alertbot]="docker/monitoring/telegram-alertbot/Dockerfile docker/monitoring/telegram-alertbot"
    [swagger]="docker/swagger/Dockerfile.prod ."
    [fluent-bit]="docker/monitoring/fluent-bit/Dockerfile.prod ."
    [grafana]="docker/monitoring/grafana/Dockerfile.prod ."
    [victoriametrics]="docker/monitoring/victoriametrics/Dockerfile.prod ."
)

# Images that come from a registry and would only be needed to bootstrap a
# brand-new server.
BASE_IMAGES=(
    mysql:8.0
    opensearchproject/opensearch:2.11.1
    opensearchproject/opensearch-dashboards:2.11.1
    prom/node-exporter:v1.8.2
    gcr.io/cadvisor/cadvisor:v0.49.1
    prom/mysqld-exporter:v0.15.1
    nginx/nginx-prometheus-exporter:1.3.0
    prometheuscommunity/elasticsearch-exporter:v1.7.0
)

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR\033[0m %s\n' "$*" >&2; exit 1; }

# ── remote helpers (always via the jump host) ────────────────────────
# Commands are base64-encoded to survive the second ssh hop intact.
rsh() {
    local payload
    payload=$(printf '%s' "$1" | base64 -w0)
    ssh $SSH_OPTS "$JUMP" "ssh $SSH_OPTS $TARGET 'echo $payload | base64 -d | bash'"
}

# Stream stdin into a file on the target.
rput() { ssh $SSH_OPTS "$JUMP" "ssh $SSH_OPTS $TARGET 'cat > \"$1\"'"; }

image_names() {
    local svc
    for svc in "${!IMAGES[@]}"; do
        printf '%s_%s:%s\n' "$PREFIX" "$svc" "$APP_TAG"
        # The floating tag is shipped as well so that a plain
        # "docker compose up" on the server keeps working without APP_TAG.
        printf '%s_%s:latest\n' "$PREFIX" "$svc"
    done
}

# ── build ────────────────────────────────────────────────────────────
build_images() {
    if [[ -n $(git status --porcelain --untracked-files=no 2>/dev/null) && $ALLOW_DIRTY -eq 0 ]]; then
        die "working tree has uncommitted changes — commit them or set ALLOW_DIRTY=1"
    fi

    local svc dockerfile context
    for svc in php-fpm nginx sms-service reminder-worker backup-worker telegram-alertbot swagger fluent-bit grafana victoriametrics; do
        read -r dockerfile context <<< "${IMAGES[$svc]}"
        local name="${PREFIX}_${svc}:${APP_TAG}"
        log "build $name (dockerfile=$dockerfile context=$context)"
        if [[ $DRY_RUN -eq 1 ]]; then
            continue
        fi
        local extra=()
        if [[ $svc == nginx ]]; then
            extra=(--build-arg "APP_IMAGE=${PREFIX}_php-fpm:${APP_TAG}")
        fi
        docker build -f "$dockerfile" -t "$name" "${extra[@]}" "$context"
        docker tag "$name" "${PREFIX}_${svc}:latest"
    done
}

# ── ship ─────────────────────────────────────────────────────────────
ensure_remote_layout() {
    log "remote: ensuring $REMOTE_DIR layout (data directories are preserved)"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  mkdir -p %s/{docker/mysql,docker/sms/data,storage/{logs,cache,sessions,uploads,backups}}\n' "$REMOTE_DIR"
        return
    fi
    rsh "
set -e
mkdir -p '$REMOTE_DIR'
cd '$REMOTE_DIR'
mkdir -p docker/mysql docker/sms/data \
    storage/logs storage/cache storage/sessions storage/uploads storage/backups
chmod 777 storage storage/logs storage/cache storage/sessions storage/uploads storage/backups 2>/dev/null || true
ls -d docker/mysql docker/sms/data storage/sessions >/dev/null
"
}

ship_compose() {
    log "remote: updating docker-compose.prod.yml"
    if [[ $DRY_RUN -eq 1 ]]; then
        return
    fi
    rput "$REMOTE_DIR/docker-compose.prod.yml.new" < docker-compose.prod.yml
    rsh "
set -e
cd '$REMOTE_DIR'
[ -f docker-compose.prod.yml ] && cp docker-compose.prod.yml docker-compose.prod.yml.prev || true
mv docker-compose.prod.yml.new docker-compose.prod.yml
ln -sf docker-compose.prod.yml docker-compose.yml
"
}

ship_env() {
    [[ -f .env ]] || die ".env not found locally"
    log "remote: replacing .env (previous copy kept as .env.bak.<timestamp>)"
    if [[ $DRY_RUN -eq 1 ]]; then
        return
    fi
    rput "$REMOTE_DIR/.env.new" < .env
    rsh "
set -e
cd '$REMOTE_DIR'
if [ -f .env ]; then
    cp .env \".env.bak.\$(date -u +%Y%m%dT%H%M%SZ)\"
    # keep the local file only when it differs, and never silently lose values
    diff <(sort .env) <(sort .env.new) > .env.diff || true
fi
mv .env.new .env
chmod 600 .env
"
}

ship_images() {
    local names=()
    while read -r name; do names+=("$name"); done < <(image_names)

    if [[ $WITH_BASE -eq 1 ]]; then
        names+=("${BASE_IMAGES[@]}")
    fi

    log "remote: loading ${#names[@]} images over the jump host"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  %s\n' "${names[@]}"
        return
    fi

    # One streamed, compressed layer-transfer: no tar files are left behind on
    # either machine.
    docker save "${names[@]}" | gzip -1 \
        | ssh $SSH_OPTS "$JUMP" "ssh $SSH_OPTS $TARGET 'gunzip | docker load'"
}

remote_start() {
    local tag=$1
    log "remote: compose up (APP_TAG=$tag)"
    if [[ $DRY_RUN -eq 1 ]]; then
        return
    fi
    rsh "
set -e
cd '$REMOTE_DIR'
COMPOSE=\$(docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo 'docker-compose')
if [ ! -f .deploy_tag_current ]; then
    # First image-based deployment: the server used to build the images from
    # the checkout. Keep the locally built images under :legacy so that a
    # rollback to the previous compose file stays possible.
    for svc in php-fpm nginx sms-service reminder-worker backup-worker telegram-alertbot; do
        docker tag ${PREFIX}_\$svc:latest ${PREFIX}_\$svc:legacy 2>/dev/null || true
    done
    echo legacy > .deploy_tag_previous
fi
echo '$tag' > .deploy_tag_current.tmp
if [ -f .deploy_tag_current ]; then mv .deploy_tag_current .deploy_tag_previous; fi
mv .deploy_tag_current.tmp .deploy_tag_current
APP_TAG='$tag' \$COMPOSE -f docker-compose.prod.yml up -d --remove-orphans
"
}

remote_health() {
    log "remote: health check"
    [[ $DRY_RUN -eq 1 ]] && return 0
    rsh "
set -e
COMPOSE=\$(docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo 'docker-compose')
sleep 20
bad=\$(\$COMPOSE -f '$REMOTE_DIR/docker-compose.prod.yml' ps --format '{{.Name}} {{.State}}' | grep -E 'restarting|exited|dead|created' || true)
if [ -n \"\$bad\" ]; then echo 'unhealthy services:'; echo \"\$bad\"; exit 1; fi
code=\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:80/index.php/login 2>/dev/null || echo 000)
echo \"app http status: \$code\"
[ \"\$code\" = 200 ] || [ \"\$code\" = 302 ] || [ \"\$code\" = 307 ]
for port in \$(grep -oE '^(SMS_METRICS|REMINDER_METRICS|BACKUP_METRICS)_PORT=[0-9]+' '$REMOTE_DIR/.env' | cut -d= -f2); do
    curl -fsS \"http://127.0.0.1:\$port/metrics\" > /dev/null && echo \"metrics \$port ok\"
done
"
}

rollback() {
    log "remote: rolling back"
    rsh "
set -e
cd '$REMOTE_DIR'
COMPOSE=\$(docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo 'docker-compose')
[ -f .deploy_tag_previous ] || { echo 'no previous tag recorded, nothing to roll back to'; exit 1; }
prev=\$(cat .deploy_tag_previous)
echo rolling back to \$prev
if [ \"\$prev\" = legacy ]; then
    # Pre-image deployment: the previous compose file built from the checkout
    # and expected the locally built :latest tags.
    [ -f docker-compose.prod.yml.prev ] && cp docker-compose.prod.yml.prev docker-compose.prod.yml
    for svc in php-fpm nginx sms-service reminder-worker backup-worker telegram-alertbot; do
        docker tag ${PREFIX}_\$svc:legacy ${PREFIX}_\$svc:latest 2>/dev/null || true
    done
    ln -sf docker-compose.prod.yml docker-compose.yml
    \$COMPOSE -f docker-compose.prod.yml up -d --remove-orphans
else
    APP_TAG=\$prev \$COMPOSE -f docker-compose.prod.yml up -d --remove-orphans
fi
mv .deploy_tag_current .deploy_tag_rolled_back.\$(date -u +%Y%m%dT%H%M%SZ) 2>/dev/null || true
echo \$prev > .deploy_tag_current
"
}

prune_sources() {
    log "remote: moving repository files out of $REMOTE_DIR (data, .env and compose files stay)"
    if [[ $DRY_RUN -eq 1 ]]; then
        return
    fi
    # Some leftovers (node_modules/, vendor/, assets/) are owned by the
    # container's root user, so the move is done from a root context via docker.
    rsh "
set -e
cd '$REMOTE_DIR'
[ -f .deploy_tag_current ] || { echo 'no image-based deployment recorded — refusing to remove sources'; exit 1; }
bak=.pre-image-deploy.\$(date -u +%Y%m%dT%H%M%SZ)
docker run --rm -v '$REMOTE_DIR':/host alpine:3.20 sh -c '
set -e
cd /host
mkdir -p \"\$1\"
for entry in \$(ls -A); do
    case \"\$entry\" in
        docker|storage|docker-compose.yml|docker-compose.prod.yml|docker-compose.prod.yml.prev|.env|.env.*|.deploy_tag_*|.pre-image-deploy*) continue ;;
    esac
    mv \"\$entry\" \"\$1/\"
done
' _ \"\$bak\"
echo 'sources moved to $REMOTE_DIR/'\"\$bak\"' — delete it once the deployment is confirmed stable'
"
}

status() {
    log "remote: status"
    rsh "
cd '$REMOTE_DIR' 2>/dev/null || exit 1
COMPOSE=\$(docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo 'docker-compose')
echo 'deployed tag: '\$(cat .deploy_tag_current 2>/dev/null || echo 'unknown')
\$COMPOSE -f docker-compose.prod.yml ps --format '{{.Name}}\t{{.Image}}\t{{.State}}\t{{.Status}}'
echo '--- images ---'
docker images --format '{{.Repository}}:{{.Tag}}\t{{.Size}}' | grep '^cacaboo' | head -20
echo '--- disk ---'
df -h / | tail -1
du -sh docker/mysql storage 2>/dev/null
"
}

clean() {
    log "remote: removing dangling images"
    rsh "docker image prune -f"
}

# ── main ─────────────────────────────────────────────────────────────
case "$ACTION" in
    build)
        build_images
        ;;
    deploy)
        [[ $BUILD -eq 1 ]] && build_images
        ensure_remote_layout
        ship_compose
        [[ $SHIP_ENV -eq 1 ]] && ship_env
        ship_images
        remote_start "$APP_TAG"
        if ! remote_health; then
            printf '\033[1;31mhealth check failed\033[0m — attempting rollback\n' >&2
            rollback
            exit 1
        fi
        log "deployed $APP_TAG"
        ;;
    rollback)
        rollback
        ;;
    prune-sources)
        prune_sources
        ;;
    status)
        status
        ;;
    clean)
        clean
        ;;
    *)
        sed -n '3,32p' "$0"
        exit 2
        ;;
esac
