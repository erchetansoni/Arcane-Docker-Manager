#!/usr/bin/env bash
# ==============================================================================
# Arcane & Traefik Air-Gapped Server Deployment Script
# Target: Ubuntu / Debian Air-Gapped Host (No internet access required)
# Supports --images-only to load Docker images without modifying configs/stack.
# ==============================================================================

set -euo pipefail

export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL="*"

# ==============================================================================
# CONFIGURATION & VARIABLES (ALL DEFINED AT THE TOP WITH DEFAULT VALUES)
# ==============================================================================

# --- Mode Selection ---
IMAGES_ONLY="${IMAGES_ONLY:-false}"                    # true = load Docker images ONLY (skip compose/restart)
CODE_ONLY="${CODE_ONLY:-false}"                        # true = skip loading image tarballs (images already in Docker)
SUDO_PASSWORD="${SUDO_PASSWORD:-}"                     # Optional sudo password (injected by bundle_and_push.sh)

# --- Container & Network Settings ---
NETWORK_NAME="proxy"                                   # Docker network name
COMPOSE_FILE="compose.yaml"                            # Docker compose filename
ENV_FILE=".env"                                        # Environment file
ENV_EXAMPLE_FILE=".env.example"                        # Example environment file

# --- Project Directory Structure ---
DATA_DIR="arcane-data"                                 # Arcane database & runtime storage
PROJECTS_DIR="projects"                                # Arcane projects directory
BACKUPS_DIR="arcane-backups"                           # Arcane backups volume directory
CERTS_DIR="traefik/certs"                              # Traefik TLS certificates directory
DYNAMIC_DIR="traefik/dynamic"                          # Traefik dynamic configuration directory

# --- Offline Image Archive Settings ---
IMAGE_ARCHIVE="docker-images.tar.gz"                   # Default offline Docker images archive name
ARCHIVE_FILE=""                                        # Runtime archive iterator

# --- Health Check & Timeout Settings ---
MAX_WAIT=45                                            # Maximum seconds to wait for Arcane health check
POLL_INTERVAL=3                                        # Seconds between health checks
ELAPSED=0                                              # Health check elapsed timer
ARCANE_HEALTHY=false
ARCANE_STATUS=""

# --- Default Hostnames & Endpoints ---
ARCANE_HOST="dockermgr.chetan.local"
TRAEFIK_HOST="proxy.chetan.local"
HOST_IPS=""
PRIMARY_IP=""

# --- Command Binaries ---
DOCKER_CMD="docker"
COMPOSE_CMD="docker compose"

# --- UI & Terminal Colors ---
BOLD='\033[1m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================

log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }

run_sudo() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif sudo -n true 2>/dev/null; then
        sudo "$@"
    elif [ -n "$SUDO_PASSWORD" ]; then
        echo "$SUDO_PASSWORD" | sudo -S -p '' "$@"
    else
        sudo "$@"
    fi
}

# ==============================================================================
# CLI ARGUMENT PARSING
# ==============================================================================

while [[ $# -gt 0 ]]; do
    case "$1" in
        --images-only) IMAGES_ONLY=true; CODE_ONLY=false; shift ;;
        --code-only)   CODE_ONLY=true; IMAGES_ONLY=false; shift ;;
        -h|--help)
            echo "Usage: ./deploy_on_server.sh [--images-only | --code-only]"
            exit 0
            ;;
        *) log_error "Unknown option: $1"; exit 1 ;;
    esac
done

# ==============================================================================
# MAIN LOGIC
# ==============================================================================

echo -e "${CYAN}${BOLD}"
echo "=========================================================="
echo "    Arcane & Traefik - Air-Gapped Server Deployment       "
echo "=========================================================="
echo -e "${NC}"

cd "$SCRIPT_DIR"
log_info "Working directory: $SCRIPT_DIR"

# 1. Prerequisite Checks
command -v docker >/dev/null 2>&1 || { log_error "Docker is not installed."; exit 1; }
if ! docker info >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1 && run_sudo docker info >/dev/null 2>&1; then
        log_warn "Using sudo for Docker."
        DOCKER_CMD="run_sudo docker"
    else
        log_error "Docker daemon is not accessible."
        exit 1
    fi
fi

if [ "$IMAGES_ONLY" = false ]; then
    if $DOCKER_CMD compose version >/dev/null 2>&1; then
        COMPOSE_CMD="$DOCKER_CMD compose"
        log_success "Found Docker Compose Plugin: $($COMPOSE_CMD version --short 2>/dev/null || echo 'v2')"
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD="docker-compose"
        log_success "Found standalone docker-compose."
    else
        log_error "Docker Compose is required."
        exit 1
    fi
fi

# 2. Load Offline Docker Images (skipped in --code-only mode)
if [ "$CODE_ONLY" = true ]; then
    log_info "Code-Only mode (--code-only): skipping offline Docker image load."
else
    FOUND_ARCHIVE=""
    if [ -f "$IMAGE_ARCHIVE" ]; then
        FOUND_ARCHIVE="$IMAGE_ARCHIVE"
    elif [ -f "docker-images.tar" ]; then
        FOUND_ARCHIVE="docker-images.tar"
    elif compgen -G "*.tar.gz" > /dev/null; then
        for ARCHIVE_FILE in *.tar.gz; do
            if [[ "$ARCHIVE_FILE" == *"image"* ]]; then
                FOUND_ARCHIVE="$ARCHIVE_FILE"
                break
            fi
        done
    fi

    if [ -n "$FOUND_ARCHIVE" ]; then
        log_info "Loading Docker images from ${BOLD}${FOUND_ARCHIVE}${NC}..."
        if [[ "$FOUND_ARCHIVE" == *.gz ]]; then
            gzip -dc "$FOUND_ARCHIVE" | $DOCKER_CMD load
        else
            $DOCKER_CMD load -i "$FOUND_ARCHIVE"
        fi
        log_success "Docker images loaded successfully."
    elif [ "$IMAGES_ONLY" = true ]; then
        log_error "No image archive found in ${SCRIPT_DIR} to load."
        exit 1
    else
        log_warn "No image archive found; assuming images are already in Docker cache."
    fi

    if [ "$IMAGES_ONLY" = true ]; then
        echo -e "\n${GREEN}${BOLD}Images loaded successfully (IMAGES_ONLY=true).${NC}"
        $DOCKER_CMD images
        exit 0
    fi
fi

# 3. Directory Structure & Permissions Setup
log_info "Verifying directory structure..."
mkdir -p "$DATA_DIR" "$PROJECTS_DIR" "$BACKUPS_DIR" "$CERTS_DIR" "$DYNAMIC_DIR"

if compgen -G "${CERTS_DIR}/*.key" > /dev/null; then
    chmod 600 "${CERTS_DIR}"/*.key 2>/dev/null || true
fi
if compgen -G "${CERTS_DIR}/*.crt" > /dev/null; then
    chmod 644 "${CERTS_DIR}"/*.crt 2>/dev/null || true
fi
chmod 755 "$DATA_DIR" "$PROJECTS_DIR" "$BACKUPS_DIR" 2>/dev/null || true

if [ ! -f "$ENV_FILE" ] && [ -f "$ENV_EXAMPLE_FILE" ]; then
    log_warn "No ${ENV_FILE} found. Creating from ${ENV_EXAMPLE_FILE}..."
    cp "$ENV_EXAMPLE_FILE" "$ENV_FILE"
fi

# 4. Ensure Docker Proxy Network Exists
if ! $DOCKER_CMD network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
    log_info "Creating external Docker network: ${NETWORK_NAME}..."
    $DOCKER_CMD network create "$NETWORK_NAME"
    log_success "Docker network '${NETWORK_NAME}' created."
fi

# 5. Launch Stack
log_info "Stopping existing containers (if any)..."
$COMPOSE_CMD -f "$COMPOSE_FILE" down --remove-orphans 2>/dev/null || true

log_info "Starting Arcane & Traefik services..."
$COMPOSE_CMD -f "$COMPOSE_FILE" up -d

# 6. Wait for Services & Health Check
log_info "Waiting for Arcane container health..."
while [ $ELAPSED -lt $MAX_WAIT ]; do
    ARCANE_STATUS=$($DOCKER_CMD inspect --format '{{json .State.Health.Status}}' arcane 2>/dev/null || echo '"unknown"')
    if [ "$ARCANE_STATUS" = '"healthy"' ]; then
        ARCANE_HEALTHY=true
        break
    fi
    sleep "$POLL_INTERVAL"
    ELAPSED=$((ELAPSED + POLL_INTERVAL))
    echo -n "."
done
echo ""

if [ "$ARCANE_HEALTHY" = true ]; then
    log_success "Arcane health check passed (healthy)."
else
    log_warn "Arcane health check not yet healthy within ${MAX_WAIT}s."
fi

# 7. Summary
echo ""
echo -e "${GREEN}${BOLD}==========================================================${NC}"
echo -e "${GREEN}${BOLD}     Arcane & Traefik Stack Successfully Deployed!        ${NC}"
echo -e "${GREEN}${BOLD}==========================================================${NC}"
$COMPOSE_CMD -f "$COMPOSE_FILE" ps

if [ -f "$ENV_FILE" ]; then
    ARCANE_HOST=$(grep -E '^ARCANE_HOST=' "$ENV_FILE" 2>/dev/null | cut -d '=' -f2 | tr -d '\r "' | tr -d "'" || echo "$ARCANE_HOST")
    TRAEFIK_HOST=$(grep -E '^TRAEFIK_HOST=' "$ENV_FILE" 2>/dev/null | cut -d '=' -f2 | tr -d '\r "' | tr -d "'" || echo "$TRAEFIK_HOST")
fi

HOST_IPS=$(hostname -I 2>/dev/null || ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || echo "")
PRIMARY_IP=$(echo "$HOST_IPS" | awk '{print $1}')

echo -e "\n${BOLD}Access Endpoints:${NC}"
echo -e "  - ${CYAN}Arcane WebUI:${NC}        https://${ARCANE_HOST}"
echo -e "  - ${CYAN}Traefik Dashboard:${NC}   https://${TRAEFIK_HOST}"
[ -n "$PRIMARY_IP" ] && echo -e "  - ${CYAN}Server IP Address:${NC}   ${PRIMARY_IP}"
echo "=========================================================="
