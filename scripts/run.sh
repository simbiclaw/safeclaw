#!/bin/bash
# Start/reuse container, inject auth tokens, start ttyd web terminal

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SAFECLAW_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/safeclaw"
SECRETS_DIR="$SAFECLAW_DIR/.secrets"
SESSIONS_DIR="$SAFECLAW_DIR/sessions"
SESSION_NAME=""
VOLUME_MOUNT=""
NO_OPEN=false
QUERY=""

# Parse arguments
while getopts "s:v:nq:" opt; do
    case $opt in
        s)
            SESSION_NAME="$OPTARG"
            ;;
        v)
            VOLUME_MOUNT="$OPTARG"
            ;;
        n)
            NO_OPEN=true
            ;;
        q)
            QUERY="$OPTARG"
            ;;
        *)
            echo "Usage: $0 [-s session_name] [-v /host/path:/container/path] [-n] [-q \"question\"]"
            exit 1
            ;;
    esac
done

# Set container name based on session (default to "default")
SESSION_NAME="${SESSION_NAME:-default}"
CONTAINER_NAME="safeclaw-${SESSION_NAME}"

# Find available port (starting from 7681)
find_available_port() {
    local port=7681
    while docker ps --format '{{.Ports}}' | grep -q ":${port}->"; do
        port=$((port + 1))
    done
    echo $port
}

# Get port for this container (reuse existing or find new)
get_container_port() {
    local existing_port=$(docker ps --format '{{.Names}} {{.Ports}}' | grep "^${CONTAINER_NAME} " | sed -n 's/.*:\([0-9]*\)->7681.*/\1/p')
    if [ -n "$existing_port" ]; then
        echo "$existing_port"
    else
        find_available_port
    fi
}

# Allow an explicit host port for new containers (default: next free from 7681).
if [ -n "${SAFECLAW_PORT:-}" ] && ! docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    PORT="$SAFECLAW_PORT"
else
    PORT=$(get_container_port)
fi

# Check if image exists (override via IMAGE_TAG env var for custom tags)
IMAGE_TAG="${IMAGE_TAG:-safeclaw}"
if ! docker images -q "${IMAGE_TAG}" | grep -q .; then
    echo "Error: Image '${IMAGE_TAG}' not found. Run ./scripts/build.sh first."
    exit 1
fi

# If volume mount requested and container exists, remove it to recreate with new mount
if [ -n "$VOLUME_MOUNT" ] && docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    echo "Volume mount requested. Removing existing container..."
    docker rm -f "$CONTAINER_NAME" > /dev/null
fi

# Check if container exists
if docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    if docker ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
        echo "Reusing running container: $CONTAINER_NAME"
        # Restart ttyd/tmux so fresh env vars take effect
        docker exec "$CONTAINER_NAME" pkill -f ttyd 2>/dev/null
        docker exec "$CONTAINER_NAME" tmux kill-server 2>/dev/null
        sleep 1
    else
        echo "Starting existing container: $CONTAINER_NAME"
        docker start "$CONTAINER_NAME" > /dev/null
    fi
else
    echo "Creating container: $CONTAINER_NAME"

    # Create session data directory for Claude history persistence
    SESSION_DATA_DIR="$SESSIONS_DIR/$SESSION_NAME"
    mkdir -p "$SESSION_DATA_DIR"

    VOLUME_FLAGS="-v $SESSION_DATA_DIR:/home/sclaw/.claude/projects"
    if [ -n "$VOLUME_MOUNT" ]; then
        VOLUME_FLAGS="$VOLUME_FLAGS -v $VOLUME_MOUNT"
        echo "Mounting volume: $VOLUME_MOUNT"
    fi
    # Peer mesh: every new container joins the shared session registry and
    # messaging sockets so Claude Code sessions can ListAgents/SendMessage
    # across containers. Named volumes are required (bind mounts cannot
    # carry Unix sockets on Docker Desktop).
    docker volume create safeclaw-peer-sessions >/dev/null
    docker volume create safeclaw-peer-socks >/dev/null
    VOLUME_FLAGS="$VOLUME_FLAGS -v safeclaw-peer-sessions:/home/sclaw/.claude/sessions -v safeclaw-peer-socks:/tmp/cc-socks"
    # Host-shared read-only and read-write directories
    SAFECLAW_SHARED_DIR="${SAFECLAW_SHARED_DIR:-$HOME/workspace/safeclaw-shared}"
    mkdir -p "$SAFECLAW_SHARED_DIR/ro" "$SAFECLAW_SHARED_DIR/rw"
    VOLUME_FLAGS="$VOLUME_FLAGS -v $SAFECLAW_SHARED_DIR/ro:/home/sclaw/shared-ro:ro -v $SAFECLAW_SHARED_DIR/rw:/home/sclaw/shared-rw"
    # --add-host 让容器内可以用 host.docker.internal 访问宿主机的 LiteLLM
    # Optional NET_ADMIN for per-container transparent proxying (proxied worker images)
    CAPS_FLAGS=""
    [ "${SAFECLAW_NET_ADMIN:-0}" = "1" ] && CAPS_FLAGS="--cap-add NET_ADMIN"
    docker run -d --ipc=host ${CAPS_FLAGS} \
        --add-host=host.docker.internal:host-gateway \
        --name "$CONTAINER_NAME" \
        -p "${BIND_ADDR:-127.0.0.1}":${PORT}:7681 \
        ${DASHBOARD_PORT:+-p "${BIND_ADDR:-127.0.0.1}":${DASHBOARD_PORT}:7680} \
        $VOLUME_FLAGS "${IMAGE_TAG}" sleep infinity > /dev/null
fi

# Peer mesh volumes are root-owned on first use; hand them to the container user.
docker exec -u root "$CONTAINER_NAME" sh -c 'mkdir -p /home/sclaw/.claude/sessions /tmp/cc-socks && chown -R sclaw:sclaw /home/sclaw/.claude/sessions /tmp/cc-socks' 2>/dev/null || true

# === Timezone ===
# System-level timezone (no TZ env var needed). The image bakes this in; applying
# it here also covers containers created from older images.
SAFECLAW_TZ="${SAFECLAW_TZ:-America/Los_Angeles}"
docker exec -u root "$CONTAINER_NAME" sh -c "ln -snf /usr/share/zoneinfo/${SAFECLAW_TZ} /etc/localtime && echo ${SAFECLAW_TZ} > /etc/timezone"

# === LiteLLM API Key setup ===
#
# SAFECLAW_AUTH=oauth skips the LiteLLM prompts so Claude Code can use a
# subscription login (/login) against the official Anthropic API instead.
# Prompts are also skipped when stdin is not a TTY (skill/dashboard runs).
AUTH_MODE="${SAFECLAW_AUTH:-litellm}"

mkdir -p "$SECRETS_DIR"

if [ "$AUTH_MODE" = "litellm" ] && [ -t 0 ] && [ ! -f "$SECRETS_DIR/ANTHROPIC_AUTH_TOKEN" ]; then
    echo ""
    echo "=== LiteLLM Virtual Key setup ==="
    echo ""
    echo "Enter your LiteLLM virtual key."
    echo "Generate one from LiteLLM Admin UI or API."
    echo ""
    while true; do
        read -p "Virtual Key (sk-...): " litellm_key
        if [ -n "$litellm_key" ]; then
            echo "$litellm_key" > "$SECRETS_DIR/ANTHROPIC_API_KEY"
            echo "Saved."
            break
        fi
        echo "Key is required."
    done
fi

# === LiteLLM Base URL setup ===

if [ "$AUTH_MODE" = "litellm" ] && [ -t 0 ] && [ ! -f "$SECRETS_DIR/ANTHROPIC_BASE_URL" ]; then
    echo ""
    echo "=== LiteLLM Base URL setup ==="
    echo ""
    echo "Your LiteLLM instances (from inside Docker container):"
    echo ""
    echo "  [1] http://host.docker.internal:4000  (default)"
    echo "  [2] http://host.docker.internal:4001"
    echo ""
    read -p "Choose [1/2] or enter custom URL (default: 1): " url_choice

    case "$url_choice" in
        2)
            echo "http://host.docker.internal:4001" > "$SECRETS_DIR/ANTHROPIC_BASE_URL"
            echo "Saved: http://host.docker.internal:4001"
            ;;
        http*)
            echo "$url_choice" > "$SECRETS_DIR/ANTHROPIC_BASE_URL"
            echo "Saved: $url_choice"
            ;;
        *)
            echo "http://host.docker.internal:4000" > "$SECRETS_DIR/ANTHROPIC_BASE_URL"
            echo "Saved: http://host.docker.internal:4000"
            ;;
    esac
fi

# === GitHub CLI token setup ===

if [ -t 0 ] && [ ! -f "$SECRETS_DIR/GH_TOKEN" ]; then
    echo ""
    echo "=== GitHub CLI setup ==="
    echo ""
    echo "No GitHub token found. Let's set one up."
    echo ""
    echo "We recommend creating a separate GitHub account for SafeClaw"
    echo "so you can scope its permissions independently."
    echo ""
    echo "Once logged in, run this in another terminal:"
    echo ""
    echo "  gh auth token"
    echo ""
    echo "Or create a Personal Access Token at:"
    echo "  https://github.com/settings/tokens"
    echo ""
    echo "Paste the token below."
    echo ""
    read -p "Token: " gh_token

    if [ -n "$gh_token" ]; then
        echo "$gh_token" > "$SECRETS_DIR/GH_TOKEN"
        echo "Saved."
    else
        echo "No token provided, skipping. You can set it up later by re-running this script."
    fi
fi

# Persist secrets inside container as /home/sclaw/.env
# This is the single source of truth for env vars - sourced by .bashrc via BASH_ENV
docker exec "$CONTAINER_NAME" sh -c 'rm -f /home/sclaw/.env && touch /home/sclaw/.env && chmod 600 /home/sclaw/.env'
for secret_file in "$SECRETS_DIR"/*; do
    if [ -f "$secret_file" ]; then
        docker exec "$CONTAINER_NAME" sh -c "echo 'export $(basename "$secret_file")=$(cat "$secret_file")' >> /home/sclaw/.env"
    fi
done

# Auto-update Claude Code if a newer release is available (non-fatal).
docker exec "$CONTAINER_NAME" sh -c 'command -v claude >/dev/null 2>&1 && timeout 60 claude update >/dev/null 2>&1 || true'

# Keep the shared argus-wiki skill current and link it into the container.
SYNC_SCRIPT="${SAFECLAW_SYNC_SCRIPT:-$HOME/workspace/repos/argus-wiki/tools/sync-safeclaw.sh}"
if [ -f "$SYNC_SCRIPT" ]; then
    bash "$SYNC_SCRIPT" >/tmp/safeclaw-sync.log 2>&1 || echo "Warning: argus-wiki sync failed (see /tmp/safeclaw-sync.log)" >&2
fi
docker exec "$CONTAINER_NAME" sh -c '[ -f /home/sclaw/shared-ro/argus-wiki/SKILL.md ] && mkdir -p /home/sclaw/.claude/skills/argus-wiki && ln -sf /home/sclaw/shared-ro/argus-wiki/SKILL.md /home/sclaw/.claude/skills/argus-wiki/SKILL.md' 2>/dev/null || true

# Set git config from GitHub account if logged in
if [ -f "$SECRETS_DIR/GH_TOKEN" ]; then
    docker exec "$CONTAINER_NAME" bash -c '
        if gh auth status >/dev/null 2>&1; then
            USER_DATA=$(gh api user 2>/dev/null)
            if [ -n "$USER_DATA" ]; then
                NAME=$(echo "$USER_DATA" | jq -r ".name // .login")
                LOGIN=$(echo "$USER_DATA" | jq -r ".login")
                EMAIL=$(echo "$USER_DATA" | jq -r ".email // empty")
                # Use noreply email if no public email
                [ -z "$EMAIL" ] && EMAIL="${LOGIN}@users.noreply.github.com"
                git config --global user.name "$NAME"
                git config --global user.email "$EMAIL"
            fi
        fi
    '
fi

# Set title based on session name
TITLE="SafeClaw - ${SESSION_NAME}"

# Start ttyd with web terminal
docker exec -d "$CONTAINER_NAME" \
    ttyd -W -t titleFixed="$TITLE" -p 7681 /home/sclaw/ttyd-wrapper.sh

echo ""
echo "SafeClaw is running at: http://localhost:${PORT}"

# Query mode - send query to the interactive session
if [ -n "$QUERY" ]; then
    echo "Starting session and sending query..."
    # Start tmux session directly (same as ttyd-wrapper.sh does)
    docker exec "$CONTAINER_NAME" bash -c '
        if ! tmux has-session -t main 2>/dev/null; then
            tmux -f /dev/null new -d -s main
            tmux set -t main status off
            tmux set -t main mouse on
            tmux send-keys -t main "claude --dangerously-skip-permissions" Enter
            # Auto-accept bypass permissions warning
            sleep 3
            tmux send-keys -t main "2" Enter
        fi
    '
    # Wait for Claude Code to initialize
    sleep 5
    # Send the query
    docker exec "$CONTAINER_NAME" tmux send-keys -t main "$QUERY" Enter
    sleep 0.5
    docker exec "$CONTAINER_NAME" tmux send-keys -t main Enter
    echo "Query sent: $QUERY"
fi
echo ""
echo "To stop: docker stop $CONTAINER_NAME"

# Open in browser (unless -n flag)
if [ "$NO_OPEN" = false ]; then
    if command -v open >/dev/null 2>&1; then
        open "http://localhost:${PORT}"
    elif command -v xdg-open >/dev/null 2>&1; then
        xdg-open "http://localhost:${PORT}"
    fi
fi
