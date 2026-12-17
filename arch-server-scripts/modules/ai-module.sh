#!/usr/bin/env bash
# =============================================================================
# ai-module.sh — EXPERIMENTAL local AI image generation.
# TheDisciple9149 Server Builder 1.0.0.
#
# SOURCED by the installer (and by serverupdate). Sourcing this file only
# DEFINES ai_module and its helpers — it runs nothing. The entry script
# owns `set -euo pipefail` and sources lib/common.sh first, which
# provides: DRY_RUN, STATE_DIR, CONFIG_DIR, log/warn/die, run(),
# write_file(), prompt_yes_no(), mark_installed/is_installed,
# state_set/state_get, detect_lan_subnet/ip, check_network, backup_now.
# Globals used: ADMIN_USER, LAN_SUBNET, LAN_IP, SCRIPT_DIR, REPO_DIR.
#
# EXPERIMENTAL — the most optional module in the builder. The caller has
# ALREADY asked the user (default No) before calling ai_module; this
# module does not re-ask whether to install, only which model and a
# disk-space confirmation.
#
# WHAT IT DOES (when a suitable GPU exists)
#   - Detects the GPU (nvidia-smi, falling back to lspci). No GPU, or one
#     too weak for Stable Diffusion: clear warning, return 0, module NOT
#     marked installed, build continues untouched.
#   - Lets the user pick a model from a short list (Stable Diffusion 1.5
#     ~4 GB by default, SDXL base ~6.9 GB, or none/bring-your-own) and
#     confirms free disk space before anything downloads.
#   - Installs python/git deps and AUTOMATIC1111 stable-diffusion-webui
#     to /opt/ai-image, running as the dedicated `aiimage` system user.
#   - systemd ai-image.service on port 7860, UFW rule LAN-only (never
#     opened to the internet, no --share tunnel, no accounts, no tokens,
#     no payments — models are public downloads).
#   - Generated images go to /mnt/media/Photos/ai-generated when the
#     media drive is mounted there, else /opt/ai-image/outputs.
#
# ISOLATED FAILURE: every risky step (clone, model download, first-run
# dependency install, service start) is wrapped. Any failure warns,
# returns 0 unmarked, and leaves the rest of the build exactly as it
# was. Re-running is idempotent: an existing clone/model is kept.
# Dry-run safe: downloads and writes are printed via run()/write_file().
#
# KNOWN ROUGH EDGES (why this is experimental): AUTOMATIC1111 upstream
# targets older Python (3.10/3.11) than Arch ships, so the first-run
# install can break after an Arch Python upgrade; AMD/ROCm support is
# unofficial; the first run downloads several GB of PyTorch. Set
# AI_FORCE=1 in the environment to bypass the GPU gate (testing only —
# generation on CPU is painfully slow).
# =============================================================================

# Detect a usable GPU. Prints one line: "<vendor> <vram-mb> <name>" where
# vendor is nvidia|amd|none and vram-mb may be 0 when unknown. Read-only;
# safe in dry-run.
_ai_detect_gpu() {
    local line vram name
    if command -v nvidia-smi &>/dev/null; then
        line="$(nvidia-smi --query-gpu=memory.total,name --format=csv,noheader,nounits 2>/dev/null | head -n 1)"
        if [[ -n "$line" ]]; then
            vram="$(printf '%s' "$line" | cut -d, -f1 | tr -d ' ')"
            name="$(printf '%s' "$line" | cut -d, -f2- | sed 's/^ *//')"
            [[ "$vram" =~ ^[0-9]+$ ]] || vram=0
            printf 'nvidia %s %s\n' "$vram" "${name:-NVIDIA GPU}"
            return 0
        fi
    fi
    if command -v lspci &>/dev/null; then
        line="$(lspci 2>/dev/null | grep -iE 'vga|3d controller|display controller' | head -n 5)"
        if printf '%s' "$line" | grep -qi 'nvidia'; then
            # NVIDIA card present but nvidia-smi missing/failing: the
            # driver stack is not ready, so VRAM is unknown.
            printf 'nvidia 0 %s\n' "$(printf '%s' "$line" | grep -i 'nvidia' | head -n 1)"
            return 0
        fi
        if printf '%s' "$line" | grep -qiE 'amd|radeon|advanced micro devices'; then
            # Integrated AMD graphics (APU) will not run this usefully;
            # a discrete Radeon might, via unofficial ROCm support.
            if printf '%s' "$line" | grep -qiE 'radeon (rx|pro|vii)|navi|vega 5[0-9]|vega 6[0-9]'; then
                printf 'amd 0 %s\n' "$(printf '%s' "$line" | grep -iE 'amd|radeon' | head -n 1)"
                return 0
            fi
            printf 'none 0 integrated AMD graphics only\n'
            return 0
        fi
        if [[ -n "$line" ]]; then
            printf 'none 0 %s\n' "$(printf '%s' "$line" | head -n 1)"
            return 0
        fi
    fi
    printf 'none 0 no GPU detected\n'
}

# --- The module ---------------------------------------------------------------
ai_module() {
    local AI_DIR="/opt/ai-image"
    local AI_WEBUI_DIR="/opt/ai-image/webui"
    local AI_USER="aiimage"
    local AI_PORT="7860"
    local WEBUI_REPO="https://github.com/AUTOMATIC1111/stable-diffusion-webui.git"

    log ""
    log "AI image generation — EXPERIMENTAL, entirely optional."
    log "This installs AUTOMATIC1111 Stable Diffusion WebUI locally."
    log "It needs a real GPU, several GB of disk, and patience on first run."
    log "No accounts, no tokens, no payments; the web UI stays LAN-only."
    if is_installed ai; then
        log "AI image generation is already marked installed — re-running to verify/repair; existing files are kept."
    fi

    # --- GPU gate: no/weak GPU = warn, return 0 unmarked, never break build ---
    local gpu_info gpu_vendor gpu_vram gpu_name
    gpu_info="$(_ai_detect_gpu)"
    read -r gpu_vendor gpu_vram gpu_name <<< "$gpu_info"
    [[ "$gpu_vram" =~ ^[0-9]+$ ]] || gpu_vram=0

    if [[ "${AI_FORCE:-0}" == "1" ]]; then
        warn "AI_FORCE=1 set — bypassing the GPU check (detected: $gpu_vendor, ${gpu_vram} MB VRAM, $gpu_name)."
        warn "Generation without a suitable GPU will be extremely slow or fail."
    elif [[ "$gpu_vendor" == "none" ]]; then
        warn "No suitable GPU found ($gpu_name)."
        warn "Stable Diffusion needs a discrete NVIDIA GPU (about 4 GB VRAM minimum)."
        warn "Skipping AI image generation — nothing was installed or marked. The rest of the build is unaffected."
        return 0
    elif [[ "$gpu_vendor" == "nvidia" && "$gpu_vram" -gt 0 && "$gpu_vram" -lt 4000 ]]; then
        warn "GPU found ($gpu_name) but only ${gpu_vram} MB VRAM — Stable Diffusion needs about 4 GB minimum."
        warn "Skipping AI image generation — nothing was installed or marked. The rest of the build is unaffected."
        return 0
    elif [[ "$gpu_vendor" == "nvidia" && "$gpu_vram" -eq 0 ]]; then
        warn "An NVIDIA GPU is present but nvidia-smi could not read it — the driver may not be installed/loaded."
        warn "AI image generation will likely fail until the NVIDIA driver works (check: nvidia-smi)."
        if ! prompt_yes_no "Try installing AI image generation anyway?" N; then
            warn "Skipping AI image generation — nothing was installed or marked."
            return 0
        fi
    elif [[ "$gpu_vendor" == "amd" ]]; then
        warn "AMD GPU found ($gpu_name). AUTOMATIC1111 on AMD needs ROCm and is unofficial/flaky."
        if ! prompt_yes_no "Try installing AI image generation anyway?" N; then
            warn "Skipping AI image generation — nothing was installed or marked."
            return 0
        fi
    else
        log "GPU detected: $gpu_name (${gpu_vram} MB VRAM)."
    fi

    # --- Model choice -----------------------------------------------------------
    # name|file|url|size-gb|vram-note
    local -a MODELS=(
        "Stable Diffusion 1.5 (recommended, ~4 GB download)|v1-5-pruned-emaonly.safetensors|https://huggingface.co/stable-diffusion-v1-5/stable-diffusion-v1-5/resolve/main/v1-5-pruned-emaonly.safetensors|4|runs in ~4 GB VRAM"
        "Stable Diffusion XL base 1.0 (~6.9 GB download, better quality)|sd_xl_base_1.0.safetensors|https://huggingface.co/stabilityai/stable-diffusion-xl-base-1.0/resolve/main/sd_xl_base_1.0.safetensors|7|wants 8+ GB VRAM"
        "No model — I will add my own .safetensors later||0|0|drop files in $AI_WEBUI_DIR/models/Stable-diffusion"
    )
    log "Choose a model:"
    local i m_name m_file m_url m_size m_note
    for i in "${!MODELS[@]}"; do
        IFS='|' read -r m_name m_file m_url m_size m_note <<< "${MODELS[$i]}"
        log "  $((i + 1))) $m_name — $m_note"
    done
    local model_choice=""
    while [[ -z "$model_choice" ]]; do
        read -rp "Model number [1]: " model_choice || model_choice=""
        [[ -z "$model_choice" ]] && model_choice="1"
        if [[ ! "$model_choice" =~ ^[1-3]$ ]]; then
            warn "Please enter 1, 2, or 3."
            model_choice=""
        fi
    done
    IFS='|' read -r m_name m_file m_url m_size m_note <<< "${MODELS[$((model_choice - 1))]}"
    log "Selected: $m_name"

    # --- Disk-space confirmation before any download -----------------------------
    # Budget: model + ~12 GB for the webui clone, Python venv, and PyTorch.
    local needed_gb=$(( m_size + 12 ))
    local free_gb=""
    if [[ -d "$AI_DIR" ]]; then
        free_gb="$(df -Pk "$AI_DIR" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')"
    else
        free_gb="$(df -Pk /opt 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')"
    fi
    [[ "$free_gb" =~ ^[0-9]+$ ]] || free_gb=""
    if [[ -n "$free_gb" ]]; then
        log "Disk space: ${free_gb} GB free where $AI_DIR will live; this install needs roughly ${needed_gb} GB"
        log "  (model ~${m_size} GB + web UI, Python environment, and PyTorch ~12 GB)."
        if [[ "$free_gb" -lt "$needed_gb" ]]; then
            warn "Not enough free disk space (${free_gb} GB free, ~${needed_gb} GB needed)."
            warn "Skipping AI image generation — nothing was downloaded or marked."
            return 0
        fi
    else
        warn "Could not read free disk space — this install needs roughly ${needed_gb} GB."
    fi
    if ! prompt_yes_no "Download and install AI image generation (roughly ${needed_gb} GB total)?" Y; then
        warn "Skipping AI image generation — nothing was downloaded or marked."
        return 0
    fi

    # --- Packages ------------------------------------------------------------------
    if ! run pacman -S --needed --noconfirm python git curl; then
        warn "Package install failed — skipping AI image generation. The rest of the build is unaffected."
        return 0
    fi
    warn "Heads-up: AUTOMATIC1111 upstream targets Python 3.10/3.11; Arch ships newer."
    warn "If the first-run install below fails on Python, that is the usual reason — it will not affect anything else."

    # --- Dedicated user and folders --------------------------------------------------
    run mkdir -p "$AI_DIR"
    if ! id "$AI_USER" &>/dev/null; then
        run useradd --system --home-dir "$AI_DIR" --shell /usr/sbin/nologin "$AI_USER"
    fi

    # Output folder: media drive when mounted, else local.
    local output_dir
    if mountpoint -q /mnt/media 2>/dev/null; then
        output_dir="/mnt/media/Photos/ai-generated"
        log "Media drive is mounted — generated images will go to $output_dir."
    else
        output_dir="$AI_DIR/outputs"
        log "Media drive not mounted at /mnt/media — generated images will go to $output_dir."
    fi
    run mkdir -p "$output_dir"

    # --- Clone AUTOMATIC1111 (as the service user, never as root) ---------------------
    run chown -R "$AI_USER:$AI_USER" "$AI_DIR"
    if [[ -d "$AI_WEBUI_DIR/.git" ]]; then
        log "AUTOMATIC1111 already cloned at $AI_WEBUI_DIR, keeping it."
    elif [[ -e "$AI_WEBUI_DIR/webui.sh" ]]; then
        log "AUTOMATIC1111 already present at $AI_WEBUI_DIR, keeping it."
    else
        log "Cloning AUTOMATIC1111 stable-diffusion-webui into $AI_WEBUI_DIR ..."
        if ! run runuser -u "$AI_USER" -- git clone "$WEBUI_REPO" "$AI_WEBUI_DIR"; then
            warn "Git clone failed — skipping AI image generation. Nothing was marked; re-run to retry."
            return 0
        fi
    fi

    # --- Model download ------------------------------------------------------------------
    if [[ -n "$m_file" ]]; then
        local model_dest="$AI_WEBUI_DIR/models/Stable-diffusion/$m_file"
        run mkdir -p "$AI_WEBUI_DIR/models/Stable-diffusion"
        if [[ -f "$model_dest" ]]; then
            log "Model already downloaded: $model_dest"
        else
            log "Downloading $m_name (~${m_size} GB) — this can take a while..."
            if ! run curl -fL -o "$model_dest.part" "$m_url"; then
                warn "Model download failed: $m_url"
                warn "Skipping AI image generation — nothing was marked. Re-run to retry; the partial file is kept for inspection."
                return 0
            fi
            run mv "$model_dest.part" "$model_dest"
            if [[ "${DRY_RUN:-0}" != "1" ]]; then
                local model_bytes
                model_bytes="$(stat -c %s "$model_dest" 2>/dev/null || echo 0)"
                if [[ "$model_bytes" -lt 100000000 ]]; then
                    warn "Downloaded model is suspiciously small (${model_bytes} bytes) — the URL may have moved."
                    warn "Skipping AI image generation — nothing was marked. Check $model_dest and re-run."
                    return 0
                fi
            fi
            log "Model downloaded: $model_dest"
        fi
    else
        log "No model selected. Add .safetensors files to $AI_WEBUI_DIR/models/Stable-diffusion before generating."
    fi
    run chown -R "$AI_USER:$AI_USER" "$AI_DIR"
    # The output folder may live on the media drive; only the ai-generated
    # folder itself changes owner, never the whole drive.
    run chown "$AI_USER:$AI_USER" "$output_dir"

    # --- First-run dependency install (venv + PyTorch; the risky, slow part) ---------------
    if [[ -d "$AI_WEBUI_DIR/venv" ]]; then
        log "Python environment already exists at $AI_WEBUI_DIR/venv, skipping first-run install."
    else
        log "Running AUTOMATIC1111 first-run install (Python venv + PyTorch, several GB)..."
        log "This is the slow part. It runs as user '$AI_USER' and exits when installed."
        if ! run runuser -u "$AI_USER" -- bash -c 'cd "$1" && HOME="$2" bash webui.sh --exit --skip-torch-cuda-test' _ "$AI_WEBUI_DIR" "$AI_DIR"; then
            warn "AUTOMATIC1111 first-run install failed (common causes: Arch Python too new, network, disk)."
            warn "AI image generation is NOT marked installed. Files are left in $AI_DIR for inspection/retry."
            warn "The rest of the build is unaffected."
            return 0
        fi
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
            log "[DRY-RUN] would verify $AI_WEBUI_DIR/venv exists after first-run install"
        elif [[ ! -d "$AI_WEBUI_DIR/venv" ]]; then
            warn "First-run install finished but $AI_WEBUI_DIR/venv is missing — treating AI setup as failed."
            warn "Nothing was marked installed; the rest of the build is unaffected."
            return 0
        fi
    fi

    # --- systemd service (LAN only; no --share, no public tunnel) ----------------------------
    write_file /etc/systemd/system/ai-image.service <<EOF
[Unit]
Description=AI Image Generation - AUTOMATIC1111 Stable Diffusion WebUI (experimental, TheDisciple9149 Server Builder)
After=network.target

[Service]
User=$AI_USER
WorkingDirectory=$AI_WEBUI_DIR
Environment=HOME=$AI_DIR
ExecStart=/bin/bash $AI_WEBUI_DIR/webui.sh --listen --port $AI_PORT --outdir-txt2img $output_dir --outdir-img2img $output_dir --outdir-extras-images $output_dir
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF

    run systemctl daemon-reload
    run systemctl enable ai-image.service

    # --- Firewall: LAN only ----------------------------------------------------------------------
    local lan_subnet="${LAN_SUBNET:-}"
    if [[ -z "$lan_subnet" ]] && declare -F detect_lan_subnet &>/dev/null; then
        lan_subnet="$(detect_lan_subnet 2>/dev/null || true)"
    fi
    if [[ -n "$lan_subnet" ]]; then
        run ufw allow from "$lan_subnet" to any port "$AI_PORT" proto tcp
        log "Firewall: port $AI_PORT open to the LAN ($lan_subnet) only."
    else
        warn "Could not detect the LAN subnet — NOT opening port $AI_PORT in the firewall."
        warn "The web UI will only be reachable from this machine until you add a LAN-only UFW rule."
    fi

    # --- Start -------------------------------------------------------------------------------------
    if ! run systemctl restart ai-image.service; then
        warn "ai-image.service did not start. Check with: systemctl status ai-image"
        warn "Logs: journalctl -u ai-image -f"
        warn "AI image generation is NOT marked installed; the rest of the build is unaffected."
        return 0
    fi

    mark_installed ai

    local lan_ip="${LAN_IP:-}"
    if [[ -z "$lan_ip" ]] && declare -F detect_lan_ip &>/dev/null; then
        lan_ip="$(detect_lan_ip 2>/dev/null || true)"
    fi
    log ""
    log "AI image generation installed (experimental)."
    log "Web UI (LAN only): http://${lan_ip:-<server-LAN-IP>}:$AI_PORT"
    log "First page load can take a minute while the model loads."
    log "Generated images: $output_dir"
    log "Service: systemctl status ai-image   Logs: journalctl -u ai-image -f"
    log "Reminder: LAN-only by design — do not port-forward $AI_PORT to the internet."
    return 0
}
