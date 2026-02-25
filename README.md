# AernusPi — Automated LLM Server for Raspberry Pi 5

Turn your Raspberry Pi 5 into a fully self-contained, local AI chat server — no cloud, no subscriptions, no data leaving your network.

One script installs everything: the inference engine, a language model, a web-based chat interface, and all the plumbing to make it survive reboots and recover from failures automatically.

---

## Features

- **Single-command setup** — one idempotent script handles the entire stack
- **Cascading Chat UI** — automatically tries four web interfaces until one succeeds:  
  Lobe Chat → Open WebUI → SillyTavern → Hollama
- **Boot-resilient** — systemd services with automatic restart + warmup fallback that launches Ollama directly if the service fails
- **Pi 5 optimized** — tuned model parameters (`num_ctx`, `num_thread`, flash attention), 8 GB swap, optional overclock
- **Re-runnable** — safely run it again; completed steps are skipped, failed ones are retried
- **Three modes** — normal install, `--reconfig` (recreate configs only), `--clean` (full removal)
- **LAN-ready** — firewall rules, `0.0.0.0` bindings, and Chat UI configured for network access out of the box

## Requirements

| Component | Minimum |
|---|---|
| Board | Raspberry Pi 5 (aarch64) |
| RAM | 8 GB recommended |
| Storage | 6 GB+ free (model + UI + swap) |
| OS | Raspberry Pi OS / Debian / Kali (64-bit) |
| Network | Internet access during installation |

## Quick Start

```bash
# 1. Clone the repository
git clone https://github.com/<your-user>/AernusPi.git
cd AernusPi

# 2. Make the script executable
chmod +x install-llm.sh

# 3. Run with sudo
sudo ./install-llm.sh
```

The script will prompt you before starting and show a live summary as each section completes.  
After a reboot, everything starts automatically — the model is preloaded and the chat UI is ready within ~60–120 seconds.

## Usage

```
sudo ./install-llm.sh              # Full idempotent installation
sudo ./install-llm.sh --reconfig   # Recreate all configs (no re-download)
sudo ./install-llm.sh --clean      # Remove all traces of the installation
sudo ./install-llm.sh --help       # Show help
```

### `--reconfig`

Deletes and recreates:
- systemd service overrides (Ollama, warmup, Chat UI)
- The custom optimized model
- The warmup script
- Firewall rules

Does **not** re-download packages, Ollama, the base model, or Chat UI source code.  
Useful after changing configuration variables at the top of the script.

### `--clean`

Removes **everything** the script installed:
- Ollama binary, user, group, and all models
- Chat UI (whichever was installed)
- All systemd services (`ollama`, `llm-chat`, `llm-warmup`)
- Firewall rules (reset to SSH-only)
- Swap configuration (restored to 200 MB default)
- Data directory (`~/ai-data`)

Requires interactive confirmation.

## Configuration

Edit the variables at the top of `install-llm.sh` before running:

```bash
# Model selection (browse: https://ollama.com/library)
MODEL_NAME="qwen3:8b"        # Base model to pull from Ollama
MODEL_FINAL="qwen3-max"      # Name for the Pi 5-optimized variant

# System tuning
SWAP_SIZE_GB=8                # Swap size in GB (8 recommended for large models)
OVERCLOCK=false               # Set to true to enable CPU/GPU overclock

# Network
WEBUI_PORT=8080               # Chat UI port
OLLAMA_PORT=11434             # Ollama API port
```

### Changing the model

Set `MODEL_NAME` to any model available on [Ollama's library](https://ollama.com/library). The script will pull it and create an optimized variant with Pi 5-tuned parameters:

| Parameter | Value | Purpose |
|---|---|---|
| `num_ctx` | 8192 | Context window (tokens) |
| `num_thread` | 4 | CPU threads (matches Pi 5 cores) |
| `temperature` | 0.7 | Response creativity |
| `top_p` | 0.9 | Nucleus sampling threshold |

## What Gets Installed

The script executes **10 sections** in order, each tracked independently:

| # | Section | Description |
|---|---|---|
| 1 | **Dependencies** | `curl`, `wget`, `git`, `jq`, `htop`, `vim`, `ufw`, `openssl`, `dphys-swapfile` |
| 2 | **Swap** | Configures 8 GB swap via `dphys-swapfile` |
| 3 | **Overclock** | Optional CPU/GPU overclock (disabled by default) |
| 4 | **Directories** | Creates `~/ai-data/ollama-models` with correct ownership chain |
| 5 | **Ollama** | Installs Ollama with optimized systemd override |
| 6 | **Model** | Pulls base model and creates Pi 5-optimized variant |
| 7 | **Warmup** | systemd oneshot service that preloads the model on boot |
| 8 | **Chat UI** | Cascading install of web interface (see below) |
| 9 | **Firewall** | UFW rules for SSH, Ollama API, and Chat UI |
| 10 | **Verification** | End-to-end health checks and permission audit |

### Chat UI Cascade

The script tries four chat interfaces in order, stopping at the first that builds and responds:

1. **Lobe Chat** — Full-featured Next.js interface (heaviest build)
2. **Open WebUI** — Python-based UI (may fail on aarch64 due to native deps)
3. **SillyTavern** — Node.js chat interface (git clone + npm install, no build step)
4. **Hollama** — Minimal SvelteKit client (~50 MB, lightest option)

If one fails, it cleans up and tries the next. The successfully installed UI is registered as the `llm-chat` systemd service.

## Architecture

```
                    ┌─────────────────────────────┐
                    │       Raspberry Pi 5        │
                    │                             │
  Browser ────────► │  :8080  Chat UI (llm-chat)  │
  (any device       │           │                 │
   on LAN)          │           ▼                 │
                    │  :11434 Ollama (ollama)     │
                    │           │                 │
                    │           ▼                 │
                    │  ~/ai-data/ollama-models    │
                    │       qwen3-max             │
                    └─────────────────────────────┘

  Boot sequence:
    1. systemd → ollama.service
    2. systemd → llm-chat.service
    3. systemd → llm-warmup.service
         ├─ Waits for Ollama (up to 30s)
         ├─ Falls back to 'ollama serve' if systemd fails
         ├─ Sends warmup prompt to preload model into RAM
         └─ Restarts Chat UI to refresh model list
```

## After Installation

### Access the Chat UI

Open a browser on any device in your local network:

```
http://<raspberry-pi-ip>:8080
```

Find your Pi's IP with:

```bash
hostname -I
```

### Useful Commands

```bash
# Live logs
journalctl -u ollama -f          # Ollama engine logs
journalctl -u llm-chat -f        # Chat UI logs
journalctl -u llm-warmup          # Warmup service log (oneshot)

# Service management
sudo systemctl restart ollama      # Restart Ollama
sudo systemctl restart llm-chat    # Restart Chat UI
sudo systemctl start llm-warmup    # Re-run warmup manually

# Model management
ollama list                        # List installed models
ollama pull llama3:8b              # Download another model
ollama rm qwen3-max                # Remove a model

# Monitoring
htop                               # CPU / RAM usage
free -h                            # Memory + swap overview
df -h                              # Disk space
```

### Direct API Access

Ollama exposes a REST API on port 11434:

```bash
# List models
curl http://localhost:11434/api/tags

# Generate a response
curl http://localhost:11434/api/generate -d '{
  "model": "qwen3-max",
  "prompt": "Explain quantum computing in one paragraph",
  "stream": false
}'

# Chat conversation
curl http://localhost:11434/api/chat -d '{
  "model": "qwen3-max",
  "messages": [{"role": "user", "content": "Hello!"}],
  "stream": false
}'
```

## Troubleshooting

### Ollama won't start

```bash
# Check service status and recent logs
sudo systemctl status ollama
journalctl -u ollama -n 50 --no-pager

# Common fix: permission chain (especially on Kali / hardened Debian)
sudo chmod o+x /home/<user>
sudo chown -R ollama:ollama /home/<user>/ai-data/ollama-models
```

### Chat UI not responding

```bash
# Check which UI was installed
cat ~/.chatui_installed

# Check service logs
journalctl -u llm-chat -n 50 --no-pager

# Restart
sudo systemctl restart llm-chat
```

### Model not loading / out of memory

- Ensure swap is active: `free -h` should show ~8 GB swap
- Try a smaller model: edit `MODEL_NAME` to `phi3:mini` or `qwen3:4b` and rerun
- Check if the model is actually loaded: `curl http://localhost:11434/api/tags | jq`

### Rerun after a failure

The script is idempotent — just run it again:

```bash
sudo ./install-llm.sh
```

Completed sections are skipped. Only failed or missing sections are retried.

## Security Notes

- **LAN-only by default** — the firewall only opens ports 22 (SSH), 8080 (Chat UI), and 11434 (Ollama API)
- **No authentication** — Ollama and most Chat UIs have no built-in auth; do not expose to the public internet
- **Model data stays local** — all inference happens on-device, nothing is sent to external servers
- The Ollama user gets minimal permissions; the home directory is made traversable (`o+x`) but not readable

## License

[GNU General Public License v3.0](LICENSE)

This is a strong copyleft license: you are free to use, modify, and distribute this software, but any derivative work must also be released under GPL-3.0 with its source code available. There is no warranty of any kind.
