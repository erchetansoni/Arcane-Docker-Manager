#!/usr/bin/env bash
# ==============================================================================
# Arcane & Traefik Air-Gapped Bundler & Remote SSH Deployer
# Packages Docker images + configs (or --images-only) and pushes via SSH/SCP.
# ==============================================================================

set -euo pipefail

export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL="*"

# ==============================================================================
# CONFIGURATION & VARIABLES (ALL DEFINED AT THE TOP WITH DEFAULT VALUES)
# ==============================================================================

# --- Remote Server SSH & SCP Configuration ---
TARGET_SSH="chetan@172.20.64.101"                      # Target user & IP/hostname
SSH_PORT="22"                                          # SSH port on remote server
SSH_KEY=""                                             # Path to private key (empty = default SSH)
SUDO_PASSWORD="Bhopal#143"                                       # Optional sudo password (empty = prompt/passwordless)
REMOTE_DEST="/home/chetan/arcane-docker-manager"               # Target directory on remote server

# --- Packaging & Output Configuration ---
OUTPUT_BUNDLE="arcane-airgap-bundle.tar.gz"            # Generated full bundle tarball filename
COMPOSE_FILE="compose.yaml"                            # Compose file to discover images from
ENV_FILE=".env"                                        # Environment file
ENV_EXAMPLE_FILE=".env.example"                        # Example environment file
DEPLOY_SCRIPT="deploy_on_server.sh"                    # Server deployment script filename
IMAGE_ARCHIVE_NAME="docker-images.tar.gz"              # Docker images archive filename
INCLUDE_DATA=false                                     # Include arcane-data (SQLite DB) in bundle
AUTO_RUN=true                                          # Auto-run deploy_on_server.sh on remote server
BUNDLE_ONLY=false                                      # Build archive only (skip SSH upload)
IMAGES_ONLY=true                                       # Upload & load Docker images ONLY (no compose/restart)
CODE_ONLY=false                                        # Upload code/configs ONLY (skip pulling/saving images)

# --- Project Directories ---
TRAEFIK_DIR="traefik"
PROJECTS_DIR="projects"
BACKUPS_DIR="arcane-backups"
DATA_DIR="arcane-data"

# --- Docker Images Configuration ---
EXTRA_IMAGES=""                                        # Space-separated extra Docker images
FALLBACK_IMAGES=(
    "ghcr.io/getarcaneapp/manager:v3.3.1"
    "docker.io/traefik:v3.8.1"
)
IMAGES=()

# --- UI & Terminal Colors ---
BOLD='\033[1m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

# --- Runtime Paths & Buffers ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEPLOY_SCRIPT_PATH="${SCRIPT_DIR}/${DEPLOY_SCRIPT}"
OUTPUT_BUNDLE_PATH="${SCRIPT_DIR}/${OUTPUT_BUNDLE}"
IMAGES_ARCHIVE_PATH="${SCRIPT_DIR}/${IMAGE_ARCHIVE_NAME}"
WORK_DIR=""
STAGING_DIR=""
CLI_TARGET_PROVIDED=false
CLI_IMAGES_ONLY=false
CLI_CODE_ONLY=false
CLI_OUTPUT_PROVIDED=false
SSH_OPTS=()
SCP_OPTS=()

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================

log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }

cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

show_help() {
    cat <<EOF
Arcane & Traefik Air-Gap Bundler & Deployer

Usage: ./bundle_and_push.sh [OPTIONS]

Options:
  -t, --target USER@HOST     SSH target (default: ${TARGET_SSH})
  -p, --port PORT            SSH port (default: ${SSH_PORT})
  -i, --identity FILE        SSH private key identity file
  -d, --dest DIR             Remote deployment directory (default: ${REMOTE_DEST})
  -r, --run                  Auto-run deploy_on_server.sh on remote host after transfer
      --bundle-only          Build local archive only (skip SSH upload)
      --images-only          Package/upload & load Docker images ONLY (skip compose/env)
      --code-only            Package/upload code & configs ONLY (skip Docker images)
      --exclude-data         Do not include arcane-data SQLite database in bundle
      --include-data         Include arcane-data SQLite database in bundle
      --extra-images "LIST"  Space-separated list of additional Docker images
  -o, --output FILE          Output bundle filename (default: ${OUTPUT_BUNDLE})
  -h, --help                 Show this help message
EOF
}

# ==============================================================================
# MAIN LOGIC
# ==============================================================================

cd "$PROJECT_ROOT"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--target)       TARGET_SSH="$2"; CLI_TARGET_PROVIDED=true; shift 2 ;;
        -p|--port)         SSH_PORT="$2"; shift 2 ;;
        -i|--identity)     SSH_KEY="$2"; shift 2 ;;
        -d|--dest)         REMOTE_DEST="$2"; shift 2 ;;
        -r|--run)          AUTO_RUN=true; shift ;;
        --bundle-only)     BUNDLE_ONLY=true; shift ;;
        --images-only)     IMAGES_ONLY=true; CODE_ONLY=false; CLI_IMAGES_ONLY=true; shift ;;
        --code-only)       CODE_ONLY=true; IMAGES_ONLY=false; CLI_CODE_ONLY=true; shift ;;
        --exclude-data)    INCLUDE_DATA=false; shift ;;
        --include-data)    INCLUDE_DATA=true; shift ;;
        --extra-images)    EXTRA_IMAGES="$2"; shift 2 ;;
        -o|--output)       OUTPUT_BUNDLE="$2"; OUTPUT_BUNDLE_PATH="${SCRIPT_DIR}/${OUTPUT_BUNDLE}"; CLI_OUTPUT_PROVIDED=true; shift 2 ;;
        -h|--help)         show_help; exit 0 ;;
        *)                 log_error "Unknown option: $1"; show_help; exit 1 ;;
    esac
done

if [ "$CLI_IMAGES_ONLY" = true ] && [ "$CLI_CODE_ONLY" = true ]; then
    log_error "Cannot use --images-only and --code-only together."
    exit 1
fi

echo -e "${CYAN}${BOLD}"
echo "=========================================================="
echo "    Arcane & Traefik - Air-Gap Packager & Deployer        "
echo "=========================================================="
echo -e "${NC}"

if [ "$BUNDLE_ONLY" = false ] && [ "$CLI_TARGET_PROVIDED" = false ]; then
    echo -e "${YELLOW}Interactive Mode (press Enter to accept defaults):${NC}\n"
    read -rp "Target SSH host [Default: ${TARGET_SSH}]: " INPUT_TARGET
    [ -n "$INPUT_TARGET" ] && TARGET_SSH="$INPUT_TARGET"
    read -rp "SSH Port [Default: ${SSH_PORT}]: " INPUT_PORT
    [ -n "$INPUT_PORT" ] && SSH_PORT="$INPUT_PORT"
    read -rp "SSH Identity file (Default: ${SSH_KEY:-system default}): " INPUT_KEY
    [ -n "$INPUT_KEY" ] && SSH_KEY="$INPUT_KEY"
    read -rp "Remote destination directory [Default: ${REMOTE_DEST}]: " INPUT_DEST
    [ -n "$INPUT_DEST" ] && REMOTE_DEST="$INPUT_DEST"
    echo "Package mode: 1) Full (images + code)  2) Images ONLY  3) Code/configs ONLY"
    DEFAULT_MODE_NUM="1"
    [ "$IMAGES_ONLY" = true ] && DEFAULT_MODE_NUM="2"
    [ "$CODE_ONLY" = true ] && DEFAULT_MODE_NUM="3"
    read -rp "Select mode [1/2/3] (Default: ${DEFAULT_MODE_NUM}): " INPUT_PKG_MODE
    INPUT_PKG_MODE="${INPUT_PKG_MODE:-$DEFAULT_MODE_NUM}"
    case "$INPUT_PKG_MODE" in
        2) IMAGES_ONLY=true; CODE_ONLY=false ;;
        3) CODE_ONLY=true; IMAGES_ONLY=false ;;
        *) IMAGES_ONLY=false; CODE_ONLY=false ;;
    esac
    read -rp "Automatically run ${DEPLOY_SCRIPT} on remote server? [y/N] (Default: $([ "$AUTO_RUN" = true ] && echo 'y' || echo 'n')): " INPUT_RUN
    if [ -n "$INPUT_RUN" ]; then
        if [[ "$INPUT_RUN" =~ ^[Yy]$ ]]; then AUTO_RUN=true; else AUTO_RUN=false; fi
    fi
    echo ""
fi

if [ "$CODE_ONLY" = true ] && [ "$CLI_OUTPUT_PROVIDED" = false ]; then
    OUTPUT_BUNDLE="arcane-code-bundle.tar.gz"
    OUTPUT_BUNDLE_PATH="${SCRIPT_DIR}/${OUTPUT_BUNDLE}"
fi

# Pre-flight checks
if [ "$CODE_ONLY" = false ]; then
    command -v docker >/dev/null 2>&1 || { log_error "Docker is not installed locally."; exit 1; }
    docker info >/dev/null 2>&1 || { log_error "Docker daemon is not running locally."; exit 1; }
fi
[ "$IMAGES_ONLY" = true ] || [ -f "$DEPLOY_SCRIPT_PATH" ] || { log_error "$DEPLOY_SCRIPT missing from $SCRIPT_DIR."; exit 1; }

if [ "$BUNDLE_ONLY" = false ]; then
    command -v ssh >/dev/null 2>&1 || { log_error "SSH client not found."; exit 1; }
    command -v scp >/dev/null 2>&1 || { log_error "SCP client not found."; exit 1; }
fi

WORK_DIR="${SCRIPT_DIR}/.tmp_bundle_$$"
STAGING_DIR="${WORK_DIR}/staging"
mkdir -p "$STAGING_DIR"

if [ "$CODE_ONLY" = true ]; then
    log_info "Code-Only mode enabled: skipping Docker image pull/save."
else
    # Discover images via docker compose config --images (with regex fallback)
    log_info "Discovering Docker images from ${COMPOSE_FILE}..."
    DISCOVERED_IMAGES=""
    if [ -f "$COMPOSE_FILE" ] && docker compose version >/dev/null 2>&1; then
        if [ -f "$ENV_FILE" ]; then
            DISCOVERED_IMAGES=$(docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" config --images 2>/dev/null || true)
        else
            DISCOVERED_IMAGES=$(docker compose -f "$COMPOSE_FILE" config --images 2>/dev/null || true)
        fi
    fi
    if [ -z "$DISCOVERED_IMAGES" ] && [ -f "$COMPOSE_FILE" ]; then
        DISCOVERED_IMAGES=$(grep -E '^[[:space:]]*image:' "$COMPOSE_FILE" 2>/dev/null | awk '{print $2}' | tr -d '\r"'\''' || true)
    fi

    if [ -n "$DISCOVERED_IMAGES" ]; then
        while IFS= read -r line; do
            line=$(echo "$line" | tr -d '\r ')
            [ -n "$line" ] && IMAGES+=("$line")
        done <<< "$DISCOVERED_IMAGES"
    fi

    if [ ${#IMAGES[@]} -eq 0 ]; then
        log_warn "Could not auto-detect images from ${COMPOSE_FILE}. Using fallback images."
        IMAGES=("${FALLBACK_IMAGES[@]}")
    fi

    if [ -n "$EXTRA_IMAGES" ]; then
        for extra in $EXTRA_IMAGES; do IMAGES+=("$extra"); done
    fi

    UNIQUE_IMAGES=($(printf "%s\n" "${IMAGES[@]}" 2>/dev/null | sort -u))
    IMAGES=("${UNIQUE_IMAGES[@]}")

    log_info "Images to package (${#IMAGES[@]}):"
    for img in "${IMAGES[@]}"; do echo -e "  - ${CYAN}${img}${NC}"; done

    for img in "${IMAGES[@]}"; do
        log_info "Pulling $img..."
        docker pull "$img"
    done
    log_success "All Docker images verified locally."

    if [ "$IMAGES_ONLY" = true ]; then
        log_info "Saving and compressing Docker images ONLY to ${IMAGES_ARCHIVE_PATH}..."
        docker save "${IMAGES[@]}" | gzip > "$IMAGES_ARCHIVE_PATH"
        log_success "Docker images saved ($(du -h "$IMAGES_ARCHIVE_PATH" | awk '{print $1}'))."

        if [ "$BUNDLE_ONLY" = true ]; then
            echo -e "\nTransfer '${IMAGES_ARCHIVE_PATH}' to the target server and run:"
            echo -e "  ${CYAN}gzip -dc ${IMAGE_ARCHIVE_NAME} | sudo docker load${NC}"
            exit 0
        fi

        SSH_OPTS=(-p "$SSH_PORT" -o "StrictHostKeyChecking=accept-new")
        SCP_OPTS=(-P "$SSH_PORT" -o "StrictHostKeyChecking=accept-new")
        [ -n "$SSH_KEY" ] && { SSH_OPTS+=(-i "$SSH_KEY"); SCP_OPTS+=(-i "$SSH_KEY"); }

        log_info "Testing SSH connection to ${TARGET_SSH}..."
        ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "echo 'SSH connection verified'" >/dev/null
        if [ -n "$SUDO_PASSWORD" ]; then
            ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "echo '$SUDO_PASSWORD' | sudo -S -p '' mkdir -p '$REMOTE_DEST' 2>/dev/null || mkdir -p '$REMOTE_DEST'; echo '$SUDO_PASSWORD' | sudo -S -p '' chown \$(id -u):\$(id -g) '$REMOTE_DEST' 2>/dev/null || true"
        else
            ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "sudo mkdir -p '$REMOTE_DEST' && sudo chown -R \$(whoami) '$REMOTE_DEST' 2>/dev/null || mkdir -p '$REMOTE_DEST'"
        fi

        log_info "Uploading ${IMAGE_ARCHIVE_NAME}..."
        scp "${SCP_OPTS[@]}" "$IMAGES_ARCHIVE_PATH" "${TARGET_SSH}:${REMOTE_DEST}/${IMAGE_ARCHIVE_NAME}"
        [ -f "$DEPLOY_SCRIPT_PATH" ] && scp "${SCP_OPTS[@]}" "$DEPLOY_SCRIPT_PATH" "${TARGET_SSH}:${REMOTE_DEST}/${DEPLOY_SCRIPT}"
        log_success "Images archive uploaded."

        if [ "$AUTO_RUN" = true ]; then
            log_info "Loading Docker images on ${TARGET_SSH} (images only)..."
            REMOTE_CMD="cd '$REMOTE_DEST' && chmod +x '$DEPLOY_SCRIPT' 2>/dev/null || true"
            if [ -n "$SUDO_PASSWORD" ]; then
                REMOTE_CMD="$REMOTE_CMD && export SUDO_PASSWORD='$SUDO_PASSWORD' && ./$DEPLOY_SCRIPT --images-only"
            else
                REMOTE_CMD="$REMOTE_CMD && (sudo ./$DEPLOY_SCRIPT --images-only || ./$DEPLOY_SCRIPT --images-only)"
            fi
            ssh -t "${SSH_OPTS[@]}" "$TARGET_SSH" "$REMOTE_CMD"
        else
            echo -e "\nTo load images on the remote server:"
            echo -e "  ${CYAN}cd ${REMOTE_DEST} && gzip -dc ${IMAGE_ARCHIVE_NAME} | sudo docker load${NC}"
        fi
        exit 0
    fi

    log_info "Saving and compressing Docker images into ${STAGING_DIR}/${IMAGE_ARCHIVE_NAME}..."
    docker save "${IMAGES[@]}" | gzip > "${STAGING_DIR}/${IMAGE_ARCHIVE_NAME}"
    log_success "Docker images saved ($(du -h "${STAGING_DIR}/${IMAGE_ARCHIVE_NAME}" | awk '{print $1}'))."
fi

log_info "Assembling project files into staging area..."
[ -f "$COMPOSE_FILE" ]    && cp "$COMPOSE_FILE" "$STAGING_DIR/"
[ -f "$ENV_FILE" ]        && cp "$ENV_FILE" "$STAGING_DIR/"
[ -f "$ENV_EXAMPLE_FILE" ] && cp "$ENV_EXAMPLE_FILE" "$STAGING_DIR/"
[ -d "$TRAEFIK_DIR" ]     && cp -r "$TRAEFIK_DIR" "$STAGING_DIR/"
if [ -d "$PROJECTS_DIR" ]; then cp -r "$PROJECTS_DIR" "$STAGING_DIR/"; else mkdir -p "${STAGING_DIR}/${PROJECTS_DIR}"; fi
if [ -d "$BACKUPS_DIR" ];  then cp -r "$BACKUPS_DIR" "$STAGING_DIR/";  else mkdir -p "${STAGING_DIR}/${BACKUPS_DIR}"; fi

if [ "$INCLUDE_DATA" = true ] && [ -d "$DATA_DIR" ]; then
    log_info "Including ${DATA_DIR}..."
    cp -r "$DATA_DIR" "$STAGING_DIR/"
else
    mkdir -p "${STAGING_DIR}/${DATA_DIR}"
fi

cp "$DEPLOY_SCRIPT_PATH" "$STAGING_DIR/"
chmod +x "${STAGING_DIR}/${DEPLOY_SCRIPT}" 2>/dev/null || true

log_info "Ensuring Unix LF line endings..."
find "$STAGING_DIR" -type f \( -name "*.sh" -o -name "*.yaml" -o -name "*.yml" -o -name ".env*" -o -name "*.conf" -o -name "*.json" \) -exec sed -i 's/\r$//' {} + 2>/dev/null || true

log_info "Creating final bundle: ${OUTPUT_BUNDLE_PATH}..."
tar -czf "$OUTPUT_BUNDLE_PATH" -C "$STAGING_DIR" .
log_success "Bundle created: ${OUTPUT_BUNDLE_PATH} ($(du -h "$OUTPUT_BUNDLE_PATH" | awk '{print $1}'))."

if [ "$BUNDLE_ONLY" = true ]; then
    echo -e "\nTransfer '${OUTPUT_BUNDLE_PATH}' to the target server and run:"
    echo -e "  ${CYAN}mkdir -p ${REMOTE_DEST} && tar -xzf ${OUTPUT_BUNDLE} -C ${REMOTE_DEST}${NC}"
    echo -e "  ${CYAN}cd ${REMOTE_DEST} && sudo ./${DEPLOY_SCRIPT}${NC}"
    exit 0
fi

SSH_OPTS=(-p "$SSH_PORT" -o "StrictHostKeyChecking=accept-new")
SCP_OPTS=(-P "$SSH_PORT" -o "StrictHostKeyChecking=accept-new")
[ -n "$SSH_KEY" ] && { SSH_OPTS+=(-i "$SSH_KEY"); SCP_OPTS+=(-i "$SSH_KEY"); }

log_info "Testing SSH connection to ${TARGET_SSH}..."
ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "echo 'SSH connection verified'" >/dev/null
if [ -n "$SUDO_PASSWORD" ]; then
    ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "echo '$SUDO_PASSWORD' | sudo -S -p '' mkdir -p '$REMOTE_DEST' 2>/dev/null || mkdir -p '$REMOTE_DEST'; echo '$SUDO_PASSWORD' | sudo -S -p '' chown \$(id -u):\$(id -g) '$REMOTE_DEST' 2>/dev/null || true"
else
    ssh "${SSH_OPTS[@]}" "$TARGET_SSH" "sudo mkdir -p '$REMOTE_DEST' 2>/dev/null || mkdir -p '$REMOTE_DEST'"
fi

log_info "Uploading ${OUTPUT_BUNDLE}..."
scp "${SCP_OPTS[@]}" "$OUTPUT_BUNDLE_PATH" "${TARGET_SSH}:${REMOTE_DEST}/${OUTPUT_BUNDLE}"
log_success "Upload complete."

if [ "$AUTO_RUN" = true ]; then
    log_info "Executing ${DEPLOY_SCRIPT} on ${TARGET_SSH}..."
    DEPLOY_FLAGS=""
    [ "$CODE_ONLY" = true ] && DEPLOY_FLAGS="--code-only"
    REMOTE_CMD="cd '$REMOTE_DEST' && tar -xzf '$OUTPUT_BUNDLE' && sed -i 's/\r$//' $DEPLOY_SCRIPT 2>/dev/null || true; chmod +x $DEPLOY_SCRIPT"
    if [ -n "$SUDO_PASSWORD" ]; then
        REMOTE_CMD="$REMOTE_CMD && export SUDO_PASSWORD='$SUDO_PASSWORD' && ./$DEPLOY_SCRIPT $DEPLOY_FLAGS"
    else
        REMOTE_CMD="$REMOTE_CMD && (sudo ./$DEPLOY_SCRIPT $DEPLOY_FLAGS || ./$DEPLOY_SCRIPT $DEPLOY_FLAGS)"
    fi
    ssh -t "${SSH_OPTS[@]}" "$TARGET_SSH" "$REMOTE_CMD"
else
    echo -e "\nTo deploy on the remote server:"
    echo -e "  ${CYAN}cd ${REMOTE_DEST} && tar -xzf ${OUTPUT_BUNDLE} && sudo ./${DEPLOY_SCRIPT}${NC}"
fi
