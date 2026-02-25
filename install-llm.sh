#!/bin/bash
# =====================================================
# AUTOMATED (IDEMPOTENT) Script: Install LLM + Chat UI on Raspberry Pi 5
# Date: Feb 2026
# Usage: chmod +x install-llm.sh && sudo ./install-llm.sh
#        sudo ./install-llm.sh --reconfig   # Reconfigure without re-downloading
#        sudo ./install-llm.sh --clean      # Remove all traces of the installation
# Re-runnable: skips already completed steps and continues on failures
# =====================================================

set -uo pipefail
# We do NOT use -e: each section manages its own errors to allow continuation

# EDITABLE CONFIGURATION
# ── Model: change these two lines to use any Ollama-compatible model ──
# MODEL_NAME = base model to download from Ollama (e.g. "qwen3:8b", "llama3:8b", "mistral:7b", "phi3:mini")
# MODEL_FINAL = name for the optimized version with Pi 5 tuned parameters
#   Browse models at: https://ollama.com/library
MODEL_NAME="qwen3:8b"
MODEL_FINAL="qwen3-max"
SWAP_SIZE_GB=8
OVERCLOCK=false
WEBUI_PORT=8080
OLLAMA_PORT=11434

# --- Argument parsing ---
RECONFIG=false
CLEAN=false
for arg in "$@"; do
    case "$arg" in
        --reconfig)
            RECONFIG=true
            ;;
        --clean)
            CLEAN=true
            ;;
        --help|-h)
            echo "Usage: sudo ./install-llm.sh [options]"
            echo ""
            echo "Options:"
            echo "  (no args)     Full idempotent installation"
            echo "  --reconfig    Delete and recreate ALL configurations:"
            echo "                  - systemd overrides (ollama, warmup, llm-chat)"
            echo "                  - Custom model ($MODEL_FINAL -> recreated)"
            echo "                  - Warmup script"
            echo "                  - Firewall rules"
            echo "                Does NOT re-download: packages, Ollama, base model, Chat UI"
            echo "  --clean       Remove ALL traces of the installation:"
            echo "                  - Ollama + models"
            echo "                  - Chat UI (Lobe Chat / Open WebUI / SillyTavern / Hollama)"
            echo "                  - systemd services (ollama, llm-chat, llm-warmup)"
            echo "                  - Firewall rules"
            echo "                  - Swap config (restored to default)"
            echo "  --help, -h    Show this help"
            exit 0
            ;;
        *)
            echo "Unknown argument: $arg"
            echo "Use --help to see available options."
            exit 1
            ;;
    esac
done

# COLORS
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1"; }
skip() { echo -e "${CYAN}[SKIP]${NC} $1"; }

# Must run as root
if [ "$EUID" -ne 0 ]; then
    err "Run with sudo: sudo ./install-llm.sh"
    exit 1
fi

# Real user (not root)
REAL_USER="${SUDO_USER:-$(whoami)}"
if [ "$REAL_USER" = "root" ]; then
    err "Do not run as root directly. Use: sudo ./install-llm.sh from your normal user."
    exit 1
fi
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

# FIXED CONFIGURATION 
AI_DATA_DIR="$REAL_HOME/ai-data"
CHATUI_MARKER="$REAL_HOME/.chatui_installed"

# =====================================================
# --clean: REMOVE ALL TRACES
# =====================================================
if [ "$CLEAN" = true ]; then
    echo ""
    echo "WARNING: This will remove ALL components installed by this script:"
    echo "   - Ollama + all downloaded models"
    echo "   - Chat UI (Lobe Chat / Open WebUI / SillyTavern / Hollama)"
    echo "   - systemd services (ollama, llm-chat, llm-warmup)"
    echo "   - Firewall rules (ufw reset)"
    echo "   - Warmup script"
    echo "   - Swap config (restored to default 200MB)"
    echo ""
    echo "   Data directory: $AI_DATA_DIR"
    echo ""
    read -rp "Are you sure? Type 'yes' to confirm: " CONFIRM_CLEAN
    if [ "$CONFIRM_CLEAN" != "yes" ]; then
        echo "Cancelled."
        exit 0
    fi

    echo ""
    log "Starting cleanup..."

    # Stop and disable services
    log "Stopping services..."
    systemctl stop llm-warmup 2>/dev/null || true
    systemctl disable llm-warmup 2>/dev/null || true
    rm -f /etc/systemd/system/llm-warmup.service

    systemctl stop llm-chat 2>/dev/null || true
    systemctl disable llm-chat 2>/dev/null || true
    rm -f /etc/systemd/system/llm-chat.service

    systemctl stop ollama 2>/dev/null || true
    systemctl disable ollama 2>/dev/null || true
    rm -rf /etc/systemd/system/ollama.service.d

    systemctl daemon-reload

    # Remove Ollama
    log "Removing Ollama..."
    pkill -f 'ollama serve' 2>/dev/null || true
    rm -f /usr/local/bin/ollama
    rm -f /usr/bin/ollama
    # Remove ollama systemd service if installed by official script
    rm -f /etc/systemd/system/ollama.service
    userdel -r ollama 2>/dev/null || true
    groupdel ollama 2>/dev/null || true

    # Remove all Chat UI installations
    log "Removing Chat UI..."
    rm -rf "$REAL_HOME/lobe-chat"
    rm -rf "$REAL_HOME/sillytavern"
    rm -rf "$REAL_HOME/hollama"
    rm -rf "$REAL_HOME/open-webui-venv"
    rm -rf "$AI_DATA_DIR/open-webui"

    # Remove data directories
    log "Removing data directory: $AI_DATA_DIR"
    rm -rf "$AI_DATA_DIR"
    # Remove default Ollama data dir (created by official installer before override)
    rm -rf /var/lib/ollama

    # Remove warmup script and fallback logs
    rm -f "$REAL_HOME/warmup-llm.sh"
    rm -f /tmp/ollama-serve.log /tmp/ollama-serve-fallback.log

    # Remove npm cache and chat UI marker
    rm -rf "$REAL_HOME/.npm"
    rm -f "$CHATUI_MARKER"

    # Reset firewall
    log "Resetting firewall..."
    if command -v ufw &>/dev/null; then
        ufw --force reset 2>/dev/null || true
        ufw --force enable 2>/dev/null || true
        ufw allow ssh comment 'SSH' 2>/dev/null || true
    fi

    # Reset swap to default
    log "Resetting swap to default..."
    if command -v dphys-swapfile &>/dev/null; then
        swapoff -a 2>/dev/null || true
        systemctl stop dphys-swapfile 2>/dev/null || true
        sed -i "s/CONF_SWAPSIZE=.*/CONF_SWAPSIZE=200/" /etc/dphys-swapfile 2>/dev/null || true
        dphys-swapfile setup 2>/dev/null || true
        dphys-swapfile swapon 2>/dev/null || true
    fi

    systemctl daemon-reload

    echo ""
    log "Cleanup complete. All LLM components have been removed."
    log "You may want to reboot: sudo reboot"
    exit 0
fi

# =====================================================
# NORMAL / RECONFIG FLOW
# =====================================================

# Per-section result tracking
declare -A RESULT
mark_ok()   { RESULT["$1"]="OK"; log "-- Section $1 completed"; }
mark_fail() { RESULT["$1"]="FAIL"; err "-- Section $1 failed"; }
mark_skip() { RESULT["$1"]="SKIP"; skip "-- Section $1 skipped (already configured)"; }

# Verify ARM64 architecture
ARCH=$(uname -m)
if [ "$ARCH" != "aarch64" ]; then
    warn "Detected architecture: $ARCH (expected: aarch64). This script is designed for Raspberry Pi 5."
    read -rp "Continue anyway? (y/N): " CONFIRM_ARCH
    [[ "$CONFIRM_ARCH" =~ ^[yY]$ ]] || exit 1
fi

# State flags (updated during execution)
OLLAMA_RUNNING=false
MODEL_READY=false
CHATUI_NAME=""
CHATUI_DIR=""

# ---------------------------------------------------------
# Helper: ensure Ollama is running and responding
# Tries systemctl -> fallback to ollama serve in background
# ---------------------------------------------------------
ensure_ollama_running() {
    # Already responding -> nothing to do
    if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
        OLLAMA_RUNNING=true
        return 0
    fi

    log "Attempting to start Ollama..."

    # Attempt 1: via systemctl (preferred)
    if systemctl is-active ollama &> /dev/null; then
        warn "Ollama service marked active but not responding, restarting..."
        systemctl restart ollama 2>/dev/null
    elif systemctl list-unit-files ollama.service &> /dev/null 2>&1; then
        systemctl start ollama 2>/dev/null
    fi

    # Brief wait after systemctl
    for i in $(seq 1 15); do
        if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
            log "Ollama responding (via systemctl)."
            OLLAMA_RUNNING=true
            return 0
        fi
        sleep 2
    done

    # Attempt 2: direct fallback with ollama serve
    if command -v ollama &> /dev/null; then
        warn "systemctl failed to start Ollama. Launching 'ollama serve' directly..."
        # Stop systemd retries (Restart=always) to avoid port conflict with our fallback
        systemctl stop ollama 2>/dev/null || true
        pkill -f 'ollama serve' 2>/dev/null || true
        sleep 1

        OLLAMA_HOST="0.0.0.0:${OLLAMA_PORT}" \
        OLLAMA_MODELS="$AI_DATA_DIR/ollama-models" \
        OLLAMA_MAX_LOADED_MODELS=1 \
        OLLAMA_NUM_PARALLEL=1 \
        OLLAMA_FLASH_ATTENTION=1 \
            nohup ollama serve > /tmp/ollama-serve.log 2>&1 &

        for i in $(seq 1 30); do
            if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
                log "Ollama responding (via ollama serve)."
                warn "Note: Ollama is running in background, not as a systemd service."
                warn "Check why the service won't start: systemctl status ollama"
                # Fix permissions in case fallback created files as root
                _fix_ai_data_permissions
                OLLAMA_RUNNING=true
                return 0
            fi
            sleep 2
        done

        err "'ollama serve' did not respond. Log: /tmp/ollama-serve.log"
        err "Log contents:"
        tail -20 /tmp/ollama-serve.log 2>/dev/null | while IFS= read -r line; do
            err "  $line"
        done
    fi

    OLLAMA_RUNNING=false
    return 1
}

echo ""
if [ "$RECONFIG" = true ]; then
    echo "RECONFIGURATION mode: all configs will be deleted and recreated"
    echo "   (packages, Ollama and base model will NOT be re-downloaded)"
else
    echo "Starting LLM installation on Raspberry Pi 5 (idempotent mode)..."
fi
echo "Detected user: $REAL_USER ($REAL_HOME)"
echo "Model: $MODEL_NAME -> $MODEL_FINAL"
echo ""

# Check available disk space (~6GB needed)
AVAIL_GB=$(df -BG "$REAL_HOME" | awk 'NR==2 {print int($4)}')
if [ "$AVAIL_GB" -lt 6 ]; then
    warn "Low disk space: ${AVAIL_GB}GB available (recommended: 6GB+)"
    read -rp "Continue anyway? (y/N): " CONFIRM_SPACE
    [[ "$CONFIRM_SPACE" =~ ^[yY]$ ]] || exit 1
fi
log "Available disk space: ${AVAIL_GB}GB"

echo ""
echo "Press Ctrl+C to cancel or Enter to continue..."
read -r

# Quick internet connectivity check
log "Checking internet connectivity..."
if ! curl -sf --max-time 10 https://ollama.com > /dev/null 2>&1 && \
   ! curl -sf --max-time 10 https://github.com > /dev/null 2>&1 && \
   ! curl -sf --max-time 10 https://deb.debian.org > /dev/null 2>&1; then
    warn "No internet connectivity detected."
    warn "This script requires internet to download packages, Ollama, models, and Chat UI."
    read -rp "Continue offline? Some steps will fail. (y/N): " CONFIRM_NET
    [[ "$CONFIRM_NET" =~ ^[yY]$ ]] || exit 1
fi

# =====================================================
# 1. UPDATE SYSTEM AND INSTALL DEPENDENCIES
# =====================================================
section_deps() {
    log "=== 1. System dependencies ==="

    local CORE_PKGS=(curl wget git jq htop vim dphys-swapfile ufw openssl)
    local PKGS_NEEDED=()
    for pkg in "${CORE_PKGS[@]}"; do
        if ! dpkg -s "$pkg" &> /dev/null; then
            PKGS_NEEDED+=("$pkg")
        fi
    done

    if [ ${#PKGS_NEEDED[@]} -eq 0 ]; then
        skip "All base packages are already installed."
        mark_skip "1-deps"
        return 0
    fi

    log "Pending packages: ${PKGS_NEEDED[*]}"

    apt update || warn "apt update had issues, continuing with local cache..."
    apt full-upgrade -y || warn "apt full-upgrade failed, continuing..."

    apt install -y "${CORE_PKGS[@]}" || {
        err "Failed to install essential packages."
        mark_fail "1-deps"
        return 1
    }

    mark_ok "1-deps"
}

# =====================================================
# 2. CONFIGURE SWAP (8GB recommended for large models)
# =====================================================
section_swap() {
    log "=== 2. Swap configuration ==="

    local SWAP_TARGET_MB=$((SWAP_SIZE_GB * 1024))
    local SWAP_CURRENT_MB
    SWAP_CURRENT_MB=$(free -m | awk '/Swap/ {print $2}')

    local SWAP_MIN=$((SWAP_TARGET_MB * 90 / 100))
    if [ "$SWAP_CURRENT_MB" -ge "$SWAP_MIN" ]; then
        skip "Swap already configured: ${SWAP_CURRENT_MB}MB (target: ${SWAP_TARGET_MB}MB)"
        mark_skip "2-swap"
        return 0
    fi

    log "Current swap: ${SWAP_CURRENT_MB}MB -> configuring ${SWAP_TARGET_MB}MB..."

    if ! command -v dphys-swapfile &> /dev/null; then
        warn "dphys-swapfile not available, skipping swap configuration."
        mark_fail "2-swap"
        return 1
    fi

    swapoff -a 2>/dev/null || true
    systemctl stop dphys-swapfile 2>/dev/null || true
    sed -i "s/CONF_SWAPSIZE=.*/CONF_SWAPSIZE=$SWAP_TARGET_MB/" /etc/dphys-swapfile
    sed -i "s|#\?CONF_SWAPFILE=.*|CONF_SWAPFILE=/var/swap|" /etc/dphys-swapfile
    dphys-swapfile setup && dphys-swapfile swapon && systemctl enable dphys-swapfile || {
        warn "Problems configuring swap."
        mark_fail "2-swap"
        return 1
    }

    local SWAP_TOTAL
    SWAP_TOTAL=$(free -m | awk '/Swap/ {print $2}')
    log "Active swap: ${SWAP_TOTAL}MB"
    mark_ok "2-swap"
}

# =====================================================
# 3. OPTIONAL OVERCLOCK
# =====================================================
section_overclock() {
    log "=== 3. Overclock ==="
    if [ "$OVERCLOCK" != true ]; then
        skip "Overclock disabled (OVERCLOCK=false)."
        mark_skip "3-overclock"
        return 0
    fi

    if grep -q "arm_freq=2900" /boot/firmware/config.txt 2>/dev/null; then
        skip "Overclock already configured."
        mark_skip "3-overclock"
        return 0
    fi

    tee -a /boot/firmware/config.txt > /dev/null << 'OCEOF'
# AI Overclock
arm_freq=2900
gpu_freq=900
over_voltage=6
OCEOF
    mark_ok "3-overclock"
}

# ---------------------------------------------------------
# Helper: fix the full permission chain so user 'ollama' can
# reach $AI_DATA_DIR/ollama-models through the parent dirs.
#
# On Kali / hardened Debian, $HOME is mode 700 (drwx------).
# Ollama (running as user 'ollama') cannot even traverse into
# $HOME, causing "permission denied" on startup.
#
# Fix chain:  $HOME (o+x) → ai-data (ollama group, 775) → ollama-models (ollama, 775)
# ---------------------------------------------------------
_fix_ai_data_permissions() {
    if ! id ollama &>/dev/null; then
        # ollama user doesn't exist yet — just set temp ownership to real user
        chown -R "$REAL_USER":"$REAL_USER" "$AI_DATA_DIR" 2>/dev/null || true
        return 0
    fi

    # 1. Home directory: ensure traversable (o+x) so ollama can enter
    local HOME_PERMS
    HOME_PERMS=$(stat -c '%a' "$REAL_HOME" 2>/dev/null || echo "755")
    if [ "$((8#$HOME_PERMS & 8#001))" -eq 0 ]; then
        log "Fixing home directory traversal: chmod o+x $REAL_HOME"
        chmod o+x "$REAL_HOME"
    fi

    # 2. AI data dir: owned by real user, group ollama, so both can access
    chown "$REAL_USER":ollama "$AI_DATA_DIR"
    chmod 775 "$AI_DATA_DIR"

    # 3. ollama-models: fully owned by ollama user+group
    chown -R ollama:ollama "$AI_DATA_DIR/ollama-models"
    chmod -R 775 "$AI_DATA_DIR/ollama-models"

    # 4. Add real user to ollama group (for manual access to model files)
    usermod -aG ollama "$REAL_USER" 2>/dev/null || true
}

# =====================================================
# 4. CREATE DATA DIRECTORIES
# =====================================================
section_dirs() {
    log "=== 4. Data directories ==="

    if [ -d "$AI_DATA_DIR/ollama-models" ]; then
        # Even if they exist, verify the full permission chain
        _fix_ai_data_permissions
        skip "Directories already exist at $AI_DATA_DIR"
        mark_skip "4-dirs"
        return 0
    fi

    mkdir -p "$AI_DATA_DIR/ollama-models"
    _fix_ai_data_permissions
    mark_ok "4-dirs"
}

# =====================================================
# 5. INSTALL OLLAMA (OPTIMIZED)
# =====================================================
section_ollama() {
    log "=== 5. Ollama installation ==="

    # In --reconfig mode: delete existing override and force recreation
    if [ "$RECONFIG" = true ]; then
        log "[reconfig] Removing previous Ollama configuration..."
        systemctl stop ollama 2>/dev/null || true
        pkill -f 'ollama serve' 2>/dev/null || true
        sleep 1
        rm -f /etc/systemd/system/ollama.service.d/override.conf
        systemctl daemon-reload 2>/dev/null
    fi

    # Check if Ollama is already installed and running with correct config
    if [ "$RECONFIG" != true ] && command -v ollama &> /dev/null; then
        if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
            if [ -f /etc/systemd/system/ollama.service.d/override.conf ] && \
               grep -q "$AI_DATA_DIR/ollama-models" /etc/systemd/system/ollama.service.d/override.conf 2>/dev/null; then
                skip "Ollama already installed, configured and responding."
                OLLAMA_RUNNING=true
                mark_skip "5-ollama"
                return 0
            else
                log "Ollama installed but configuration incomplete, reconfiguring..."
            fi
        else
            log "Ollama installed but not responding, reconfiguring..."
        fi
    elif [ "$RECONFIG" != true ]; then
        log "Ollama not found, installing..."
    fi

    # Install/update Ollama
    if ! command -v ollama &> /dev/null; then
        if ! curl -fsSL https://ollama.com/install.sh | sh; then
            err "Failed to install Ollama."
            mark_fail "5-ollama"
            return 1
        fi
    fi

    systemctl stop ollama 2>/dev/null || true

    # Optimized configuration for Pi 5
    mkdir -p /etc/systemd/system/ollama.service.d
    tee /etc/systemd/system/ollama.service.d/override.conf > /dev/null << EOF
[Service]
Environment=
Environment="OLLAMA_HOST=0.0.0.0:${OLLAMA_PORT}"
Environment="OLLAMA_MODELS=$AI_DATA_DIR/ollama-models"
Environment="OLLAMA_MAX_LOADED_MODELS=1"
Environment="OLLAMA_NUM_PARALLEL=1"
Environment="OLLAMA_FLASH_ATTENTION=1"
Restart=always
RestartSec=5
EOF

    systemctl daemon-reload
    systemctl enable ollama

    # Ensure model directory is owned by ollama user
    # AND the full permission chain allows ollama to reach it
    _fix_ai_data_permissions

    # Kill any stale background 'ollama serve' that may hold the port
    pkill -f 'ollama serve' 2>/dev/null || true
    sleep 1

    if ! systemctl start ollama 2>/dev/null; then
        warn "systemctl start ollama failed. Service status:"
        systemctl status ollama --no-pager -l 2>/dev/null | head -20 | while IFS= read -r line; do
            warn "  $line"
        done
    fi

    log "Waiting for Ollama to start..."
    if ensure_ollama_running; then
        mark_ok "5-ollama"
        return 0
    fi

    err "Ollama did not respond. Check: journalctl -u ollama -n 50"
    mark_fail "5-ollama"
    return 1
}

# =====================================================
# 6. DOWNLOAD BASE MODEL AND CREATE OPTIMIZED MODEL
# =====================================================
section_model() {
    log "=== 6. Model $MODEL_FINAL ==="

    # This section NEEDS Ollama running
    if [ "$OLLAMA_RUNNING" != "true" ]; then
        log "Ollama not marked as active. Attempting to start it..."
        if ! ensure_ollama_running; then
            err "Could not start Ollama. Cannot download/create model."
            warn "Diagnostic: run 'ollama serve' manually and check for errors."
            mark_fail "6-model"
            return 1
        fi
    fi

    # In --reconfig mode: delete custom model to recreate
    if [ "$RECONFIG" = true ]; then
        if ollama list 2>/dev/null | grep -qF "$MODEL_FINAL"; then
            log "[reconfig] Removing custom model $MODEL_FINAL..."
            ollama rm "$MODEL_FINAL" 2>/dev/null || true
        fi
    fi

    # Check if the final model already exists
    if ollama list 2>/dev/null | grep -qF "$MODEL_FINAL"; then
        skip "Model $MODEL_FINAL already exists."
        MODEL_READY=true
        mark_skip "6-model"
        return 0
    fi

    # Check if the base model is already downloaded
    if ollama list 2>/dev/null | grep -qF "$MODEL_NAME"; then
        skip "Base model $MODEL_NAME already downloaded."
    else
        log "Downloading $MODEL_NAME..."
        if ! ollama pull "$MODEL_NAME"; then
            err "Failed to download $MODEL_NAME. Check your internet connection."
            mark_fail "6-model"
            return 1
        fi
        # Fix permissions after download (pull runs as root)
        _fix_ai_data_permissions
        log "Base model downloaded successfully."
    fi

    # Create optimized model
    log "Creating optimized $MODEL_FINAL..."
    local MODELFILE_TMP
    MODELFILE_TMP=$(mktemp)
    cat > "$MODELFILE_TMP" << EOF
FROM $MODEL_NAME
PARAMETER num_ctx 8192
PARAMETER num_thread 4
PARAMETER temperature 0.7
PARAMETER top_p 0.9
EOF

    if ollama create "$MODEL_FINAL" -f "$MODELFILE_TMP"; then
        rm -f "$MODELFILE_TMP"
        if ollama list 2>/dev/null | grep -qF "$MODEL_FINAL"; then
            log "Model $MODEL_FINAL created successfully."
            # Fix permissions: model may have been created as root
            _fix_ai_data_permissions
            MODEL_READY=true
            mark_ok "6-model"
            return 0
        fi
    fi

    rm -f "$MODELFILE_TMP"
    err "Could not create $MODEL_FINAL"
    mark_fail "6-model"
    return 1
}

# =====================================================
# 7. WARMUP SCRIPT (preload model via API on boot)
# =====================================================
section_warmup() {
    log "=== 7. Warmup service ==="

    # In --reconfig mode: delete warmup script and service
    if [ "$RECONFIG" = true ]; then
        log "[reconfig] Removing previous warmup configuration..."
        systemctl stop llm-warmup 2>/dev/null || true
        systemctl disable llm-warmup 2>/dev/null || true
        rm -f "$REAL_HOME/warmup-llm.sh"
        rm -f /etc/systemd/system/llm-warmup.service
        systemctl daemon-reload 2>/dev/null
    fi

    # Check if already configured
    if [ -f "$REAL_HOME/warmup-llm.sh" ] && \
       [ -f /etc/systemd/system/llm-warmup.service ] && \
       systemctl is-enabled llm-warmup &> /dev/null; then
        if grep -q "$MODEL_FINAL" "$REAL_HOME/warmup-llm.sh" 2>/dev/null; then
            skip "Warmup service already configured for $MODEL_FINAL."
            mark_skip "7-warmup"
            return 0
        else
            log "Warmup exists but targets a different model, updating..."
        fi
    fi

    cat > "$REAL_HOME/warmup-llm.sh" << 'WARMEOF'
#!/bin/bash
# Warms up the model via API; falls back to 'ollama serve' if systemd fails
OLLAMA_PORT=PLACEHOLDER_PORT
MODEL=PLACEHOLDER_MODEL
MODELS_DIR="PLACEHOLDER_MODELS_DIR"

WAIT_SYSTEMD=30      # seconds to wait for systemd-managed Ollama
WAIT_FALLBACK=60     # seconds to wait after launching ollama serve
INTERVAL=3

ollama_ok() {
    curl -sf "http://localhost:${OLLAMA_PORT}/api/tags" > /dev/null 2>&1
}

# ── Phase 1: wait for systemd-managed Ollama ──
for i in $(seq 1 $((WAIT_SYSTEMD / INTERVAL))); do
    if ollama_ok; then
        logger -t LLM-WARMUP "Ollama responding (via systemd)"
        break
    fi
    sleep "$INTERVAL"
done

# ── Phase 2: fallback to 'ollama serve' if systemd failed ──
if ! ollama_ok; then
    logger -t LLM-WARMUP "Ollama systemd not responding after ${WAIT_SYSTEMD}s — launching 'ollama serve' fallback..."
    # Stop systemd retries (Restart=always) so it doesn't conflict with our fallback
    systemctl stop ollama 2>/dev/null || true
    pkill -f 'ollama serve' 2>/dev/null || true
    sleep 1

    OLLAMA_HOST="0.0.0.0:${OLLAMA_PORT}" \
    OLLAMA_MODELS="${MODELS_DIR}" \
    OLLAMA_MAX_LOADED_MODELS=1 \
    OLLAMA_NUM_PARALLEL=1 \
    OLLAMA_FLASH_ATTENTION=1 \
        nohup ollama serve > /tmp/ollama-serve-fallback.log 2>&1 &

    OLLAMA_PID=$!

    for i in $(seq 1 $((WAIT_FALLBACK / INTERVAL))); do
        if ollama_ok; then
            logger -t LLM-WARMUP "Ollama responding (fallback 'ollama serve', PID=$OLLAMA_PID)"
            # Fix permissions: ollama serve as root may create files owned by root
            if id ollama &>/dev/null; then
                chown -R ollama:ollama "${MODELS_DIR}" 2>/dev/null || true
                # Also fix parent dir so systemd-managed ollama can access it later
                chown "$(stat -c '%U' "$(dirname "${MODELS_DIR}")" 2>/dev/null || echo root)":ollama "$(dirname "${MODELS_DIR}")" 2>/dev/null || true
                chmod 775 "$(dirname "${MODELS_DIR}")" 2>/dev/null || true
                # Ensure home dir is traversable (Kali sets 700 by default)
                HOME_DIR="$(dirname "$(dirname "${MODELS_DIR}")")"
                HOME_PERMS=$(stat -c '%a' "$HOME_DIR" 2>/dev/null || echo "755")
                if [ "$((8#$HOME_PERMS & 8#001))" -eq 0 ]; then
                    chmod o+x "$HOME_DIR" 2>/dev/null || true
                    logger -t LLM-WARMUP "Fixed home dir traversal: chmod o+x $HOME_DIR"
                fi
            fi
            break
        fi
        sleep "$INTERVAL"
    done
fi

# ── Phase 3: warm up the model ──
if ! ollama_ok; then
    logger -t LLM-WARMUP "ERROR: Ollama did not respond after all attempts"
    logger -t LLM-WARMUP "Fallback log: $(tail -5 /tmp/ollama-serve-fallback.log 2>/dev/null)"
    exit 1
fi

RESPONSE=$(curl -sf --max-time 120 "http://localhost:${OLLAMA_PORT}/api/generate" \
    -d '{"model":"'"${MODEL}"'","prompt":"ping","stream":false,"options":{"num_predict":1}}' 2>&1)

if [ $? -eq 0 ]; then
    logger -t LLM-WARMUP "${MODEL} loaded on $(hostname -I | awk '{print $1}'):${OLLAMA_PORT}"
    # Restart Chat UI so it detects available models
    if systemctl is-active llm-chat &>/dev/null; then
        systemctl restart llm-chat 2>/dev/null
        logger -t LLM-WARMUP "Chat UI restarted to refresh models"
    fi
    exit 0
else
    logger -t LLM-WARMUP "Model warmup failed: $RESPONSE"
    exit 1
fi
WARMEOF

    # Replace placeholders with actual values
    sed -i "s/PLACEHOLDER_PORT/${OLLAMA_PORT}/g" "$REAL_HOME/warmup-llm.sh"
    sed -i "s/PLACEHOLDER_MODEL/${MODEL_FINAL}/g" "$REAL_HOME/warmup-llm.sh"
    sed -i "s|PLACEHOLDER_MODELS_DIR|${AI_DATA_DIR}/ollama-models|g" "$REAL_HOME/warmup-llm.sh"

    chmod +x "$REAL_HOME/warmup-llm.sh"
    chown "$REAL_USER":"$REAL_USER" "$REAL_HOME/warmup-llm.sh"

    tee /etc/systemd/system/llm-warmup.service > /dev/null << EOF
[Unit]
Description=Warmup $MODEL_FINAL model
After=ollama.service llm-chat.service
Wants=ollama.service llm-chat.service

[Service]
Type=oneshot
User=root
ExecStart=$REAL_HOME/warmup-llm.sh
RemainAfterExit=yes
TimeoutStartSec=300
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable llm-warmup.service || {
        err "Could not enable llm-warmup.service"
        mark_fail "7-warmup"
        return 1
    }
    mark_ok "7-warmup"
}

# =====================================================
# 8. INSTALL CHAT UI (CASCADING: Lobe Chat → Open WebUI → SillyTavern → Hollama)
# =====================================================

# ── Helper: ensure Node.js 20.x is installed ──
_ensure_nodejs() {
    local NEED_NODE=false
    if ! command -v node &>/dev/null; then
        NEED_NODE=true
    else
        local NODE_MAJOR
        NODE_MAJOR=$(node --version 2>/dev/null | sed 's/v\([0-9]*\).*/\1/')
        if [ "${NODE_MAJOR:-0}" -lt 20 ]; then
            NEED_NODE=true
        fi
    fi
    if [ "$NEED_NODE" = true ]; then
        log "Installing Node.js 20.x..."
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash - || return 1
        apt install -y nodejs || return 1
    fi
    log "Node.js $(node --version 2>/dev/null || echo 'N/A')"
    return 0
}

# ── Helper: clean up a failed chat UI attempt ──
_chatui_cleanup() {
    local dir="$1" name="$2"
    warn "$name failed. Cleaning up..."
    systemctl stop llm-chat 2>/dev/null || true
    systemctl disable llm-chat 2>/dev/null || true
    rm -f /etc/systemd/system/llm-chat.service
    systemctl daemon-reload 2>/dev/null || true
    rm -rf "$dir" 2>/dev/null || true
}

# ── Helper: create systemd service and wait for HTTP response ──
# Usage: _chatui_start "Name" "/work/dir" "/path/to/exec args" "KEY1=val1" "KEY2=val2" ...
_chatui_start() {
    local svc_name="$1" svc_workdir="$2" svc_exec="$3"
    shift 3
    log "Creating $svc_name systemd service (llm-chat)..."

    cat > /etc/systemd/system/llm-chat.service << UNIT_HEAD
[Unit]
Description=$svc_name - LLM Chat Interface
After=network.target ollama.service
Wants=ollama.service

[Service]
Type=simple
User=$REAL_USER
Group=$REAL_USER
WorkingDirectory=$svc_workdir
UNIT_HEAD

    for kv in "$@"; do
        echo "Environment=\"$kv\"" >> /etc/systemd/system/llm-chat.service
    done

    cat >> /etc/systemd/system/llm-chat.service << UNIT_TAIL
ExecStart=$svc_exec
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT_TAIL

    systemctl daemon-reload
    systemctl enable llm-chat
    systemctl stop llm-chat 2>/dev/null || true
    systemctl start llm-chat || { err "Failed to start $svc_name."; return 1; }

    log "Waiting for $svc_name..."
    for i in $(seq 1 30); do
        local code
        code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${WEBUI_PORT}" 2>/dev/null || echo "000")
        if [ "$code" -ge 200 ] 2>/dev/null && [ "$code" -lt 400 ] 2>/dev/null; then
            log "$svc_name responding (HTTP $code)."
            return 0
        fi
        sleep 3
    done
    warn "$svc_name did not respond within 90s."
    return 1
}

# ── 1/4: Lobe Chat (Next.js) ──
_try_lobechat() {
    local DIR="$REAL_HOME/lobe-chat"
    log "[1/4] Trying Lobe Chat (Next.js)..."

    if [ ! -d "$DIR/.git" ]; then
        sudo -u "$REAL_USER" git clone --depth 1 \
            https://github.com/lobehub/lobe-chat.git "$DIR" || return 1
    fi

    if [ -d "$DIR/.next" ] && [ -f "$DIR/.next/BUILD_ID" ]; then
        skip "Lobe Chat already built."
    else
        pushd "$DIR" > /dev/null || return 1
        sudo -u "$REAL_USER" npm install 2>&1 || { popd > /dev/null; return 1; }
        sudo -u "$REAL_USER" NODE_OPTIONS="--max-old-space-size=4096" \
            npm run build 2>&1 || { popd > /dev/null; return 1; }
        popd > /dev/null
    fi

    [ -f "$DIR/.next/standalone/server.js" ] || return 1

    mkdir -p "$DIR/.next/standalone/.next" 2>/dev/null || true
    cp -r "$DIR/.next/static" "$DIR/.next/standalone/.next/static" 2>/dev/null || true
    mkdir -p "$DIR/.next/standalone/public" 2>/dev/null || true
    cp -r "$DIR/public/." "$DIR/.next/standalone/public/" 2>/dev/null || true

    _chatui_start "Lobe Chat" "$DIR/.next/standalone" \
        "/usr/bin/node $DIR/.next/standalone/server.js" \
        "HOSTNAME=0.0.0.0" "PORT=${WEBUI_PORT}" \
        "OLLAMA_PROXY_URL=http://127.0.0.1:${OLLAMA_PORT}" \
        "NODE_ENV=production" || return 1

    CHATUI_NAME="Lobe Chat"
    CHATUI_DIR="$DIR"
    echo "lobechat" > "$CHATUI_MARKER"
    chown "$REAL_USER":"$REAL_USER" "$CHATUI_MARKER"
    return 0
}

# ── 2/4: Open WebUI (pip, best-effort — likely fails on aarch64) ──
_try_openwebui_pip() {
    local VENV="$REAL_HOME/open-webui-venv"
    log "[2/4] Trying Open WebUI (pip — may fail on aarch64)..."

    command -v python3 &>/dev/null || { warn "Python 3 not found, skipping."; return 1; }
    log "Installing Python build dependencies..."
    apt install -y python3-venv python3-pip python3-dev build-essential libffi-dev 2>/dev/null || \
        warn "Some Python build dependencies failed to install (native compilation may fail)"

    if [ -f "$VENV/bin/open-webui" ]; then
        skip "Open WebUI already installed in venv."
    else
        sudo -u "$REAL_USER" python3 -m venv "$VENV" || return 1
        sudo -u "$REAL_USER" "$VENV/bin/pip" install --upgrade pip 2>/dev/null || true
        sudo -u "$REAL_USER" "$VENV/bin/pip" install open-webui 2>&1 || return 1
        [ -f "$VENV/bin/open-webui" ] || return 1
    fi

    local DATA_DIR="$AI_DATA_DIR/open-webui"
    mkdir -p "$DATA_DIR"
    chown -R "$REAL_USER":"$REAL_USER" "$DATA_DIR"
    local SECRET
    SECRET=$(openssl rand -hex 32)

    _chatui_start "Open WebUI" "$REAL_HOME" \
        "$VENV/bin/open-webui serve" \
        "OLLAMA_BASE_URL=http://127.0.0.1:${OLLAMA_PORT}" \
        "WEBUI_SECRET_KEY=$SECRET" \
        "DATA_DIR=$DATA_DIR" \
        "PORT=${WEBUI_PORT}" \
        "HOST=0.0.0.0" || return 1

    CHATUI_NAME="Open WebUI"
    CHATUI_DIR="$VENV"
    echo "openwebui" > "$CHATUI_MARKER"
    chown "$REAL_USER":"$REAL_USER" "$CHATUI_MARKER"
    return 0
}

# ── Helper: configure SillyTavern config.yaml for LAN access ──
_configure_sillytavern_yaml() {
    local DIR="$1" PORT="$2"
    local CFG="$DIR/config.yaml"

    # Start from default config template if available
    if [ ! -f "$CFG" ] && [ -f "$DIR/default/config.yaml" ]; then
        sudo -u "$REAL_USER" cp "$DIR/default/config.yaml" "$CFG"
    fi

    if [ -f "$CFG" ]; then
        # Patch existing config: allow LAN access, set port, disable browser launch
        sed -i 's/^listen:.*$/listen: true/' "$CFG"
        sed -i 's/^whitelistMode:.*$/whitelistMode: false/' "$CFG"
        sed -i 's/^port:.*$/port: '"$PORT"'/' "$CFG"
        sed -i '/^browserLaunch:/{n;s/enabled:.*/enabled: false/}' "$CFG"
        # Ensure keys exist even if sed didn't match (different config format)
        grep -q '^listen:' "$CFG"        || echo 'listen: true' >> "$CFG"
        grep -q '^whitelistMode:' "$CFG" || echo 'whitelistMode: false' >> "$CFG"
        grep -q '^port:' "$CFG"           || echo "port: $PORT" >> "$CFG"
        log "SillyTavern config.yaml patched (whitelistMode=false, listen=true, port=$PORT)."
    else
        # Create minimal config allowing LAN access
        cat > "$CFG" << STCFG
# Auto-generated by install-llm.sh for headless LAN access
dataRoot: ./data
listen: true
port: $PORT
whitelistMode: false
basicAuthMode: false
browserLaunch:
  enabled: false
STCFG
        log "SillyTavern config.yaml created (whitelistMode=false, port=$PORT)."
    fi

    chown "$REAL_USER":"$REAL_USER" "$CFG"
}

# ── 3/4: SillyTavern (Node.js, no build step needed) ──
_try_sillytavern() {
    local DIR="$REAL_HOME/sillytavern"
    log "[3/4] Trying SillyTavern..."

    # ── Method A: git clone ──
    if [ -d "$DIR/node_modules" ] && [ -f "$DIR/server.js" ]; then
        skip "SillyTavern already installed."
    else
        # Clone if directory doesn't exist
        if [ ! -d "$DIR" ]; then
            sudo -u "$REAL_USER" git clone --depth 1 \
                https://github.com/SillyTavern/SillyTavern.git "$DIR" 2>/dev/null || true
        fi
        # Install dependencies if source exists but node_modules is missing
        if [ -d "$DIR" ] && [ ! -d "$DIR/node_modules" ]; then
            pushd "$DIR" > /dev/null || return 1
            if ! sudo -u "$REAL_USER" npm install 2>&1; then
                popd > /dev/null
                rm -rf "$DIR" 2>/dev/null || true
            else
                popd > /dev/null
            fi
        fi
    fi

    if [ -f "$DIR/server.js" ] && [ -d "$DIR/node_modules" ]; then
        _configure_sillytavern_yaml "$DIR" "$WEBUI_PORT"
        if _chatui_start "SillyTavern" "$DIR" \
            "/usr/bin/node $DIR/server.js --port ${WEBUI_PORT} --listen" \
            "NODE_ENV=production"; then
            CHATUI_NAME="SillyTavern"
            CHATUI_DIR="$DIR"
            echo "sillytavern" > "$CHATUI_MARKER"
            chown "$REAL_USER":"$REAL_USER" "$CHATUI_MARKER"
            return 0
        fi
        systemctl stop llm-chat 2>/dev/null || true
        systemctl disable llm-chat 2>/dev/null || true
        rm -f /etc/systemd/system/llm-chat.service
        systemctl daemon-reload 2>/dev/null || true
    fi

    # ── Method B: download latest release tarball ──
    warn "SillyTavern git method failed, trying release tarball..."
    rm -rf "$DIR" 2>/dev/null || true

    local RELEASE_URL
    RELEASE_URL=$(curl -sf https://api.github.com/repos/SillyTavern/SillyTavern/releases/latest \
        | jq -r '.tarball_url' 2>/dev/null)

    if [ -n "$RELEASE_URL" ] && [ "$RELEASE_URL" != "null" ]; then
        mkdir -p "$DIR"
        chown "$REAL_USER":"$REAL_USER" "$DIR"
        if curl -fsSL "$RELEASE_URL" | sudo -u "$REAL_USER" tar xz --strip-components=1 -C "$DIR" 2>&1; then
            pushd "$DIR" > /dev/null || return 1
            if sudo -u "$REAL_USER" npm install --omit=dev 2>&1; then
                popd > /dev/null
                _configure_sillytavern_yaml "$DIR" "$WEBUI_PORT"
                if _chatui_start "SillyTavern" "$DIR" \
                    "/usr/bin/node $DIR/server.js --port ${WEBUI_PORT} --listen" \
                    "NODE_ENV=production"; then
                    CHATUI_NAME="SillyTavern"
                    CHATUI_DIR="$DIR"
                    echo "sillytavern" > "$CHATUI_MARKER"
                    chown "$REAL_USER":"$REAL_USER" "$CHATUI_MARKER"
                    return 0
                fi
            else
                popd > /dev/null
            fi
        fi
    fi

    return 1
}

# ── 4/4: Hollama (SvelteKit — minimal, ~50MB) ──
_try_hollama() {
    local DIR="$REAL_HOME/hollama"
    log "[4/4] Trying Hollama (minimal)..."

    if [ ! -d "$DIR/.git" ]; then
        sudo -u "$REAL_USER" git clone --depth 1 \
            https://github.com/fmaclen/hollama.git "$DIR" || return 1
    fi

    if [ -d "$DIR/build" ] && [ -f "$DIR/build/index.js" ]; then
        skip "Hollama already built."
    else
        pushd "$DIR" > /dev/null || return 1
        sudo -u "$REAL_USER" npm install 2>&1 || { popd > /dev/null; return 1; }
        sudo -u "$REAL_USER" npm run build 2>&1 || { popd > /dev/null; return 1; }
        popd > /dev/null
        [ -f "$DIR/build/index.js" ] || return 1
    fi

    _chatui_start "Hollama" "$DIR" \
        "/usr/bin/node $DIR/build/index.js" \
        "PORT=${WEBUI_PORT}" \
        "HOST=0.0.0.0" || return 1

    CHATUI_NAME="Hollama"
    CHATUI_DIR="$DIR"
    echo "hollama" > "$CHATUI_MARKER"
    chown "$REAL_USER":"$REAL_USER" "$CHATUI_MARKER"
    return 0
}

# ── Main section: cascading install ──
section_chatui() {
    log "=== 8. Chat UI (cascading install) ==="

    # Restore CHATUI_NAME from marker (for summary display on skip/fail paths)
    if [ -f "$CHATUI_MARKER" ]; then
        case "$(cat "$CHATUI_MARKER" 2>/dev/null)" in
            lobechat)    CHATUI_NAME="Lobe Chat"   ; CHATUI_DIR="$REAL_HOME/lobe-chat" ;;
            openwebui)   CHATUI_NAME="Open WebUI"  ; CHATUI_DIR="$REAL_HOME/open-webui-venv" ;;
            sillytavern) CHATUI_NAME="SillyTavern" ; CHATUI_DIR="$REAL_HOME/sillytavern" ;;
            hollama)     CHATUI_NAME="Hollama"      ; CHATUI_DIR="$REAL_HOME/hollama" ;;
        esac
    fi

    # In --reconfig mode: only recreate systemd service
    if [ "$RECONFIG" = true ]; then
        log "[reconfig] Removing previous chat UI service..."
        systemctl stop llm-chat 2>/dev/null || true
        systemctl disable llm-chat 2>/dev/null || true
        rm -f /etc/systemd/system/llm-chat.service
        systemctl daemon-reload 2>/dev/null
    fi

    # Already running?
    if [ "$RECONFIG" != true ] && systemctl is-active llm-chat &>/dev/null; then
        local HTTP_CODE
        HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${WEBUI_PORT}" 2>/dev/null || echo "000")
        if [ "$HTTP_CODE" -ge 200 ] 2>/dev/null && [ "$HTTP_CODE" -lt 400 ] 2>/dev/null; then
            skip "Chat UI already running (HTTP $HTTP_CODE)."
            mark_skip "8-webui"
            return 0
        fi
    fi

    # Node.js is needed by 3 of 4 alternatives
    local NODEJS_OK=true
    if ! _ensure_nodejs; then
        warn "Node.js installation failed. Node.js-based chat UIs will be skipped."
        NODEJS_OK=false
    fi

    # In --reconfig: try the previously installed UI first (fast path)
    if [ "$RECONFIG" = true ] && [ -f "$CHATUI_MARKER" ]; then
        local PREV
        PREV=$(cat "$CHATUI_MARKER" 2>/dev/null)
        log "[reconfig] Previously installed: $PREV — recreating service..."
        case "$PREV" in
            lobechat)    [ "$NODEJS_OK" = true ] && _try_lobechat      && { log "*** $CHATUI_NAME reconfigured ***"; mark_ok "8-webui"; return 0; } ;;
            openwebui)   _try_openwebui_pip  && { log "*** $CHATUI_NAME reconfigured ***"; mark_ok "8-webui"; return 0; } ;;
            sillytavern) [ "$NODEJS_OK" = true ] && _try_sillytavern    && { log "*** $CHATUI_NAME reconfigured ***"; mark_ok "8-webui"; return 0; } ;;
            hollama)     [ "$NODEJS_OK" = true ] && _try_hollama        && { log "*** $CHATUI_NAME reconfigured ***"; mark_ok "8-webui"; return 0; } ;;
        esac
        warn "Reconfig of '$PREV' failed, trying full cascade..."
    fi

    # ── Cascade: try each alternative in order ──

    if [ "$NODEJS_OK" = true ]; then
        if _try_lobechat; then
            log "*** Chat UI installed: $CHATUI_NAME ***"
            mark_ok "8-webui"; return 0
        fi
        _chatui_cleanup "$REAL_HOME/lobe-chat" "Lobe Chat"
    fi

    if _try_openwebui_pip; then
        log "*** Chat UI installed: $CHATUI_NAME ***"
        mark_ok "8-webui"; return 0
    fi
    _chatui_cleanup "$REAL_HOME/open-webui-venv" "Open WebUI"
    rm -rf "$AI_DATA_DIR/open-webui" 2>/dev/null || true

    if [ "$NODEJS_OK" = true ]; then
        if _try_sillytavern; then
            log "*** Chat UI installed: $CHATUI_NAME ***"
            warn "NOTE: In SillyTavern, go to API Connections, select Chat Completion, and add Ollama at http://localhost:${OLLAMA_PORT}"
            mark_ok "8-webui"; return 0
        fi
        _chatui_cleanup "$REAL_HOME/sillytavern" "SillyTavern"

        if _try_hollama; then
            log "*** Chat UI installed: $CHATUI_NAME ***"
            warn "NOTE: In Hollama settings, configure Ollama server URL as http://<this-device-ip>:${OLLAMA_PORT}"
            mark_ok "8-webui"; return 0
        fi
        _chatui_cleanup "$REAL_HOME/hollama" "Hollama"
    fi

    # All failed
    err "All chat UI alternatives failed (Lobe Chat, Open WebUI, SillyTavern, Hollama)."
    warn "The LLM is still accessible via Ollama API: http://localhost:${OLLAMA_PORT}"
    mark_fail "8-webui"
    return 1
}

# =====================================================
# 9. FIREWALL AND SECURITY
# =====================================================
section_firewall() {
    log "=== 9. Firewall ==="

    if ! command -v ufw &> /dev/null; then
        warn "ufw not available, skipping firewall configuration."
        mark_fail "9-firewall"
        return 1
    fi

    # In --reconfig mode: reset rules and reapply
    if [ "$RECONFIG" = true ]; then
        log "[reconfig] Resetting firewall rules..."
        ufw --force reset 2>/dev/null || true
    fi

    local UFW_STATUS
    UFW_STATUS=$(ufw status 2>/dev/null || echo "")
    local RULES_NEEDED=0

    for PORT_COMMENT in "22/tcp:SSH" "${OLLAMA_PORT}/tcp:Ollama" "${WEBUI_PORT}/tcp:Chat UI"; do
        local PORT="${PORT_COMMENT%%:*}"
        if ! echo "$UFW_STATUS" | grep -q "$PORT.*ALLOW"; then
            RULES_NEEDED=1
            break
        fi
    done

    if [ "$RULES_NEEDED" -eq 0 ] && echo "$UFW_STATUS" | grep -qi "status: active"; then
        skip "Firewall already configured with all rules."
        mark_skip "9-firewall"
        return 0
    fi

    ufw allow ssh comment 'SSH'
    ufw allow ${OLLAMA_PORT}/tcp comment 'Ollama API'
    ufw allow ${WEBUI_PORT}/tcp comment 'Chat UI'
    ufw --force enable || {
        err "Failed to enable ufw."
        mark_fail "9-firewall"
        return 1
    }
    mark_ok "9-firewall"
}

# =====================================================
# 10. FINAL VERIFICATION
# =====================================================
section_tests() {
    log "=== 10. Final verification ==="

    if [ "${RESULT[8-webui]:-}" = "OK" ] || [ "${RESULT[5-ollama]:-}" = "OK" ]; then
        log "Waiting 15s for services to stabilize..."
        sleep 15
    fi

    # Test Ollama
    if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
        log "  Ollama API responding"
        if curl -sf http://localhost:${OLLAMA_PORT}/api/tags | jq -r '.models[].name' 2>/dev/null | grep -qF "$MODEL_FINAL"; then
            log "  Model $MODEL_FINAL detected"
        else
            warn "  Ollama active but model $MODEL_FINAL not found"
        fi
    else
        warn "  Ollama API not responding. Check: journalctl -u ollama -n 50"
    fi

    # Verify model directory permissions (full chain)
    if [ -d "$AI_DATA_DIR/ollama-models" ]; then
        local PERM_OK=true

        # Check home dir traversal
        local HOME_PERMS
        HOME_PERMS=$(stat -c '%a' "$REAL_HOME" 2>/dev/null || echo "755")
        if [ "$((8#$HOME_PERMS & 8#001))" -eq 0 ]; then
            warn "  Home dir $REAL_HOME not traversable by ollama (mode $HOME_PERMS)"
            PERM_OK=false
        fi

        # Check ai-data group ownership
        local AIDATA_GROUP
        AIDATA_GROUP=$(stat -c '%G' "$AI_DATA_DIR" 2>/dev/null || echo "unknown")
        if [ "$AIDATA_GROUP" != "ollama" ]; then
            warn "  $AI_DATA_DIR group is '$AIDATA_GROUP' (should be 'ollama')"
            PERM_OK=false
        fi

        # Check ollama-models owner
        local MODELS_OWNER
        MODELS_OWNER=$(stat -c '%U' "$AI_DATA_DIR/ollama-models" 2>/dev/null || echo "unknown")
        if [ "$MODELS_OWNER" != "ollama" ]; then
            warn "  ollama-models owned by '$MODELS_OWNER' (should be 'ollama')"
            PERM_OK=false
        fi

        if [ "$PERM_OK" = true ]; then
            log "  Models directory: permissions OK (full chain)"
        else
            warn "  Fixing full permission chain..."
            _fix_ai_data_permissions
            log "  Permissions fixed. Restarting Ollama..."
            systemctl restart ollama 2>/dev/null || true
            sleep 5
        fi
    fi

    # Test Chat UI
    local WEBUI_OK=false
    local HTTP_CODE
    for i in $(seq 1 12); do
        HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' http://localhost:${WEBUI_PORT} 2>/dev/null || echo "000")
        if [ "$HTTP_CODE" -ge 200 ] 2>/dev/null && [ "$HTTP_CODE" -lt 400 ] 2>/dev/null; then
            log "  Chat UI active (HTTP $HTTP_CODE)"
            WEBUI_OK=true
            break
        fi
        sleep 5
    done
    if [ "$WEBUI_OK" = false ]; then
        warn "  Chat UI not responding. Check: journalctl -u llm-chat -n 50"
    fi

    # Test Chat UI <-> Ollama integration
    if [ "$WEBUI_OK" = true ]; then
        if curl -sf http://localhost:${OLLAMA_PORT}/api/tags > /dev/null 2>&1; then
            local MODEL_COUNT
            MODEL_COUNT=$(curl -sf http://localhost:${OLLAMA_PORT}/api/tags 2>/dev/null | jq '.models | length' 2>/dev/null || echo "0")
            if [ "$MODEL_COUNT" -gt 0 ] 2>/dev/null; then
                log "  Ollama has $MODEL_COUNT model(s) available for Chat UI"
            else
                warn "  Ollama active but no models -> Chat UI won't show any"
                warn "  Run: ollama pull $MODEL_NAME"
            fi
        else
            warn "  Chat UI active but Ollama not responding -> models not visible"
            warn "  Start Ollama: sudo systemctl restart ollama"
        fi
    fi

    # Verify services enabled for autostart
    log "Checking autostart services..."
    for SVC in ollama llm-chat llm-warmup; do
        if systemctl is-enabled "$SVC" > /dev/null 2>&1; then
            log "  $SVC enabled at boot"
        else
            warn "  $SVC NOT enabled. Run: systemctl enable $SVC"
        fi
    done

    mark_ok "10-tests"
}

# =====================================================
# MAIN EXECUTION
# =====================================================
# In reconfig mode, skip group A (nothing to reconfigure)
if [ "$RECONFIG" = true ]; then
    log "[reconfig] Skipping package installation, swap, overclock and directories..."
    mark_skip "1-deps"
    mark_skip "2-swap"
    mark_skip "3-overclock"
    mark_skip "4-dirs"
else
    # Group A: System preparation (independent of each other)
    section_deps
    section_swap
    section_overclock
    section_dirs
fi

# Group B: Ollama + Model (6 depends on 5)
section_ollama
section_model

# Group C: Boot services
section_warmup
section_chatui

# Group D: Security (independent)
section_firewall

# Group E: Verification
section_tests

# =====================================================
# RESULTS SUMMARY
# =====================================================
echo ""
echo "=============================================="
echo "          EXECUTION SUMMARY"
echo "=============================================="

FAIL_COUNT=0
for section in "1-deps" "2-swap" "3-overclock" "4-dirs" "5-ollama" "6-model" "7-warmup" "8-webui" "9-firewall" "10-tests"; do
    STATUS="${RESULT[$section]:-NO-RUN}"
    case "$STATUS" in
        OK)   echo -e "  [OK]   $section: ${GREEN}completed${NC}" ;;
        SKIP) echo -e "  [SKIP] $section: ${CYAN}already configured${NC}" ;;
        FAIL) echo -e "  [FAIL] $section: ${RED}failed${NC}"; FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        *)    echo -e "  [----] $section: ${YELLOW}not executed${NC}" ;;
    esac
done

echo "=============================================="

if [ "$FAIL_COUNT" -gt 0 ]; then
    echo ""
    warn "$FAIL_COUNT section(s) had failures."
    warn "You can re-run the script: it will only repeat what's missing."
fi

IP=$(hostname -I | awk '{print $1}')
echo ""
echo "Installation processed."
echo "======================================="
echo "  Chat UI:     http://$IP:${WEBUI_PORT} (${CHATUI_NAME:-not installed})"
echo "  Ollama API:  http://$IP:${OLLAMA_PORT}"
echo "  Model:       $MODEL_FINAL (from $MODEL_NAME)"
echo "  Data:        $AI_DATA_DIR"
echo "  Autostart:   Configured"
echo "======================================="
echo ""
echo "On Raspberry Pi boot:"
echo "   1. systemd starts ollama (if it fails, warmup launches 'ollama serve' as fallback)"
echo "   2. systemd starts llm-chat (Chat UI)"
echo "   3. llm-warmup preloads the model and restarts Chat UI"
echo "   -> Everything ready in ~60-120 seconds"
echo ""
echo "Useful commands:"
echo "   journalctl -u ollama -f        # Ollama logs"
echo "   journalctl -u llm-chat -f     # Chat UI logs"
echo "   journalctl -u llm-warmup       # Warmup logs"
echo "   htop                            # Monitoring"
echo ""
if [ "$FAIL_COUNT" -gt 0 ]; then
    echo "Some sections failed. Review errors and run again:"
    echo "   sudo ./install-llm.sh"
    echo "   sudo ./install-llm.sh --reconfig  # Reconfigure only"
    echo ""
    read -rp "Do you want to reboot now anyway? (y/N): " CONFIRM_REBOOT
else
    echo ""
    read -rp "All done! Do you want to reboot now? (recommended) (y/N): " CONFIRM_REBOOT
fi
if [[ "$CONFIRM_REBOOT" =~ ^[yY]$ ]]; then
    log "Rebooting in 5 seconds..."
    sleep 5
    reboot
else
    log "Reboot skipped. Remember to reboot later: sudo reboot"
fi
