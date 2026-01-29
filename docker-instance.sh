#!/usr/bin/env bash
# Multi-instance Moltbot Docker management script
#
# Usage:
#   ./docker-instance.sh create <instance-name> [base-port]
#   ./docker-instance.sh start <instance-name>
#   ./docker-instance.sh stop <instance-name>
#   ./docker-instance.sh restart <instance-name>
#   ./docker-instance.sh logs <instance-name> [-f]
#   ./docker-instance.sh status [instance-name]
#   ./docker-instance.sh cli <instance-name> [command...]
#   ./docker-instance.sh remove <instance-name>
#   ./docker-instance.sh list
#
# Environment variables:
#   CLAWDBOT_IMAGE          - Docker image (default: moltbot:local)
#   CLAWDBOT_DATA_DIR       - Base data directory (default: ./data)
#   CLAWDBOT_GATEWAY_BIND   - Gateway bind mode (default: lan)

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$ROOT_DIR/docker-compose.multi.yml"
DATA_DIR="${CLAWDBOT_DATA_DIR:-$ROOT_DIR/data}"
IMAGE_NAME="${CLAWDBOT_IMAGE:-moltbot:local}"
INSTANCES_FILE="$DATA_DIR/instances.json"

# Port spacing between instances (must be >= 20 for derived ports)
PORT_SPACING=200
DEFAULT_BASE_PORT=18789

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    log_error "Missing dependency: $1"
    exit 1
  fi
}

require_cmd docker
require_cmd jq

if ! docker compose version >/dev/null 2>&1; then
  log_error "Docker Compose not available (try: docker compose version)"
  exit 1
fi

# Initialize instances registry
init_instances_file() {
  mkdir -p "$DATA_DIR"
  if [[ ! -f "$INSTANCES_FILE" ]]; then
    echo '{"instances":{}}' >"$INSTANCES_FILE"
  fi
}

# Get next available port based on existing instances
get_next_available_port() {
  init_instances_file
  local max_port=$DEFAULT_BASE_PORT
  local ports
  ports=$(jq -r '.instances | to_entries[] | .value.port' "$INSTANCES_FILE" 2>/dev/null || echo "")

  for port in $ports; do
    if [[ $port -ge $max_port ]]; then
      max_port=$((port + PORT_SPACING))
    fi
  done

  echo "$max_port"
}

# Register instance in the registry
register_instance() {
  local name="$1"
  local port="$2"
  local token="$3"

  init_instances_file
  local tmp
  tmp=$(mktemp)
  jq --arg name "$name" \
     --arg port "$port" \
     --arg token "$token" \
     --arg created "$(date -Iseconds)" \
     '.instances[$name] = {port: ($port | tonumber), token: $token, created: $created}' \
     "$INSTANCES_FILE" > "$tmp"
  mv "$tmp" "$INSTANCES_FILE"
}

# Remove instance from registry
unregister_instance() {
  local name="$1"

  if [[ -f "$INSTANCES_FILE" ]]; then
    local tmp
    tmp=$(mktemp)
    jq --arg name "$name" 'del(.instances[$name])' "$INSTANCES_FILE" > "$tmp"
    mv "$tmp" "$INSTANCES_FILE"
  fi
}

# Get instance info
get_instance_info() {
  local name="$1"

  if [[ ! -f "$INSTANCES_FILE" ]]; then
    return 1
  fi

  jq -r --arg name "$name" '.instances[$name] // empty' "$INSTANCES_FILE"
}

# Get instance port
get_instance_port() {
  local name="$1"
  local info
  info=$(get_instance_info "$name")

  if [[ -z "$info" ]]; then
    return 1
  fi

  echo "$info" | jq -r '.port'
}

# Get instance token
get_instance_token() {
  local name="$1"
  local info
  info=$(get_instance_info "$name")

  if [[ -z "$info" ]]; then
    return 1
  fi

  echo "$info" | jq -r '.token'
}

# Generate auth token
generate_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    python3 -c "import secrets; print(secrets.token_hex(32))"
  fi
}

# Calculate derived ports from base port
calc_ports() {
  local base="$1"
  echo "GATEWAY_PORT=$base"
  echo "BRIDGE_PORT=$((base + 1))"
  echo "BROWSER_CONTROL_PORT=$((base + 2))"
  echo "CANVAS_HOST_PORT=$((base + 4))"
  echo "CDP_PORT_START=$((base + 11))"
  echo "CDP_PORT_END=$((base + 110))"
}

# Set environment for instance
set_instance_env() {
  local name="$1"
  local port="$2"
  local token="$3"

  export INSTANCE="$name"
  export CLAWDBOT_GATEWAY_PORT="$port"
  export CLAWDBOT_BRIDGE_PORT="$((port + 1))"
  export CLAWDBOT_BROWSER_CONTROL_PORT="$((port + 2))"
  export CLAWDBOT_CANVAS_HOST_PORT="$((port + 4))"
  export CLAWDBOT_GATEWAY_TOKEN="$token"
  export CLAWDBOT_CONFIG_DIR="$DATA_DIR/$name/config"
  export CLAWDBOT_WORKSPACE_DIR="$DATA_DIR/$name/workspace"
  export CLAWDBOT_GATEWAY_BIND="${CLAWDBOT_GATEWAY_BIND:-lan}"
  export CLAWDBOT_IMAGE="$IMAGE_NAME"
}

# Create a new instance
cmd_create() {
  local name="${1:-}"
  local port="${2:-}"

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 create <instance-name> [base-port]"
    exit 1
  fi

  # Validate instance name
  if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    log_error "Invalid instance name. Use only alphanumeric characters, dashes, and underscores."
    exit 1
  fi

  # Check if instance already exists
  if get_instance_info "$name" >/dev/null 2>&1; then
    log_error "Instance '$name' already exists. Use 'remove' first or choose a different name."
    exit 1
  fi

  # Determine port
  if [[ -z "$port" ]]; then
    port=$(get_next_available_port)
    log_info "Auto-assigned port: $port"
  fi

  # Validate port
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1024 ]] || [[ "$port" -gt 65400 ]]; then
    log_error "Invalid port. Must be between 1024 and 65400."
    exit 1
  fi

  # Check port conflicts with existing instances
  init_instances_file
  local existing_ports
  existing_ports=$(jq -r '.instances | to_entries[] | "\(.key):\(.value.port)"' "$INSTANCES_FILE" 2>/dev/null || echo "")

  for entry in $existing_ports; do
    local existing_name="${entry%%:*}"
    local existing_port="${entry##*:}"
    local port_diff=$((port > existing_port ? port - existing_port : existing_port - port))

    if [[ $port_diff -lt $PORT_SPACING ]]; then
      log_error "Port $port is too close to instance '$existing_name' (port $existing_port)."
      log_error "Minimum spacing is $PORT_SPACING ports. Suggested port: $((existing_port + PORT_SPACING))"
      exit 1
    fi
  done

  # Generate token
  local token
  token=$(generate_token)

  # Create directories
  mkdir -p "$DATA_DIR/$name/config"
  mkdir -p "$DATA_DIR/$name/workspace"

  # Register instance
  register_instance "$name" "$port" "$token"

  log_success "Instance '$name' created"
  echo ""
  echo "Port allocation:"
  calc_ports "$port" | sed 's/^/  /'
  echo ""
  echo "Token: $token"
  echo ""
  echo "Config dir: $DATA_DIR/$name/config"
  echo "Workspace:  $DATA_DIR/$name/workspace"
  echo ""
  echo "Next steps:"
  echo "  1. Run onboarding: $0 cli $name onboard --no-install-daemon"
  echo "  2. Start gateway:  $0 start $name"
}

# Start an instance
cmd_start() {
  local name="${1:-}"

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 start <instance-name>"
    exit 1
  fi

  local port
  port=$(get_instance_port "$name") || {
    log_error "Instance '$name' not found. Create it first with: $0 create $name"
    exit 1
  }

  local token
  token=$(get_instance_token "$name")

  set_instance_env "$name" "$port" "$token"

  log_info "Starting instance '$name' on port $port..."
  docker compose -f "$COMPOSE_FILE" up -d gateway

  log_success "Instance '$name' started"
  echo ""
  echo "Gateway URL: http://localhost:$port"
  echo "Token: $token"
  echo ""
  echo "View logs: $0 logs $name -f"
}

# Stop an instance
cmd_stop() {
  local name="${1:-}"

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 stop <instance-name>"
    exit 1
  fi

  local port
  port=$(get_instance_port "$name") || {
    log_error "Instance '$name' not found."
    exit 1
  }

  local token
  token=$(get_instance_token "$name")

  set_instance_env "$name" "$port" "$token"

  log_info "Stopping instance '$name'..."
  docker compose -f "$COMPOSE_FILE" down

  log_success "Instance '$name' stopped"
}

# Restart an instance
cmd_restart() {
  local name="${1:-}"

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 restart <instance-name>"
    exit 1
  fi

  cmd_stop "$name"
  cmd_start "$name"
}

# View logs
cmd_logs() {
  local name="${1:-}"
  shift || true

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 logs <instance-name> [-f]"
    exit 1
  fi

  local port
  port=$(get_instance_port "$name") || {
    log_error "Instance '$name' not found."
    exit 1
  }

  local token
  token=$(get_instance_token "$name")

  set_instance_env "$name" "$port" "$token"

  docker compose -f "$COMPOSE_FILE" logs "$@" gateway
}

# Show status
cmd_status() {
  local name="${1:-}"

  init_instances_file

  if [[ -n "$name" ]]; then
    # Single instance status
    local info
    info=$(get_instance_info "$name") || {
      log_error "Instance '$name' not found."
      exit 1
    }

    local port token created
    port=$(echo "$info" | jq -r '.port')
    token=$(echo "$info" | jq -r '.token')
    created=$(echo "$info" | jq -r '.created')

    echo "Instance: $name"
    echo "Created:  $created"
    echo "Port:     $port"
    echo "Token:    $token"
    echo ""
    echo "Port allocation:"
    calc_ports "$port" | sed 's/^/  /'
    echo ""

    # Check if running
    local container_name="moltbot-${name}-gateway"
    if docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
      echo -e "Status: ${GREEN}Running${NC}"

      # Try health check
      set_instance_env "$name" "$port" "$token"
      if docker compose -f "$COMPOSE_FILE" exec -T gateway node dist/index.js health --token "$token" >/dev/null 2>&1; then
        echo -e "Health: ${GREEN}Healthy${NC}"
      else
        echo -e "Health: ${YELLOW}Unknown${NC}"
      fi
    else
      echo -e "Status: ${RED}Stopped${NC}"
    fi
  else
    # All instances status
    echo "Moltbot Docker Instances"
    echo "========================"
    echo ""

    local instances
    instances=$(jq -r '.instances | to_entries[] | "\(.key)|\(.value.port)|\(.value.created)"' "$INSTANCES_FILE" 2>/dev/null || echo "")

    if [[ -z "$instances" ]]; then
      echo "No instances configured."
      echo ""
      echo "Create one with: $0 create <name> [port]"
      return
    fi

    printf "%-20s %-10s %-12s %s\n" "NAME" "PORT" "STATUS" "CREATED"
    printf "%-20s %-10s %-12s %s\n" "----" "----" "------" "-------"

    for entry in $instances; do
      local inst_name inst_port inst_created status
      inst_name=$(echo "$entry" | cut -d'|' -f1)
      inst_port=$(echo "$entry" | cut -d'|' -f2)
      inst_created=$(echo "$entry" | cut -d'|' -f3 | cut -d'T' -f1)

      local container_name="moltbot-${inst_name}-gateway"
      if docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
        status="${GREEN}Running${NC}"
      else
        status="${RED}Stopped${NC}"
      fi

      printf "%-20s %-10s " "$inst_name" "$inst_port"
      echo -e "$status\t$inst_created"
    done
  fi
}

# Run CLI command
cmd_cli() {
  local name="${1:-}"
  shift || true

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 cli <instance-name> [command...]"
    exit 1
  fi

  local port
  port=$(get_instance_port "$name") || {
    log_error "Instance '$name' not found. Create it first with: $0 create $name"
    exit 1
  }

  local token
  token=$(get_instance_token "$name")

  set_instance_env "$name" "$port" "$token"

  docker compose -f "$COMPOSE_FILE" --profile cli run --rm cli "$@"
}

# Remove an instance
cmd_remove() {
  local name="${1:-}"
  local force="${2:-}"

  if [[ -z "$name" ]]; then
    log_error "Usage: $0 remove <instance-name> [--force]"
    exit 1
  fi

  local port
  port=$(get_instance_port "$name") || {
    log_error "Instance '$name' not found."
    exit 1
  }

  local token
  token=$(get_instance_token "$name")

  # Stop if running
  local container_name="moltbot-${name}-gateway"
  if docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
    log_info "Stopping running instance..."
    set_instance_env "$name" "$port" "$token"
    docker compose -f "$COMPOSE_FILE" down
  fi

  # Remove containers and network
  docker rm -f "moltbot-${name}-gateway" "moltbot-${name}-cli" 2>/dev/null || true
  docker network rm "moltbot-${name}-network" 2>/dev/null || true

  # Remove from registry
  unregister_instance "$name"

  # Remove data if --force
  if [[ "$force" == "--force" ]]; then
    log_warn "Removing data directory: $DATA_DIR/$name"
    rm -rf "${DATA_DIR:?}/$name"
  else
    log_info "Data preserved at: $DATA_DIR/$name"
    log_info "Use --force to remove data as well."
  fi

  log_success "Instance '$name' removed"
}

# List all instances
cmd_list() {
  cmd_status
}

# Show help
cmd_help() {
  cat <<'EOF'
Moltbot Multi-Instance Docker Manager

Usage:
  ./docker-instance.sh <command> [arguments]

Commands:
  create <name> [port]   Create a new instance (auto-assigns port if not specified)
  start <name>           Start an instance
  stop <name>            Stop an instance
  restart <name>         Restart an instance
  logs <name> [-f]       View instance logs
  status [name]          Show status of one or all instances
  cli <name> [cmd...]    Run CLI command in instance context
  remove <name> [--force] Remove an instance (--force removes data too)
  list                   List all instances
  help                   Show this help

Examples:
  # Create and start a main instance
  ./docker-instance.sh create main 18789
  ./docker-instance.sh cli main onboard --no-install-daemon
  ./docker-instance.sh start main

  # Create a rescue bot on a different port
  ./docker-instance.sh create rescue 19000
  ./docker-instance.sh cli rescue onboard --no-install-daemon
  ./docker-instance.sh start rescue

  # Manage instances
  ./docker-instance.sh status
  ./docker-instance.sh logs main -f
  ./docker-instance.sh stop rescue

Port Allocation:
  Each instance uses a base port and derives additional ports:
    - Gateway:         base
    - Bridge:          base + 1
    - Browser Control: base + 2
    - Canvas Host:     base + 4
    - CDP Range:       base + 11 to base + 110

  Minimum spacing between instances: 200 ports (configurable via PORT_SPACING)

Environment Variables:
  CLAWDBOT_IMAGE          Docker image (default: moltbot:local)
  CLAWDBOT_DATA_DIR       Base data directory (default: ./data)
  CLAWDBOT_GATEWAY_BIND   Gateway bind mode (default: lan)

EOF
}

# Main
main() {
  local cmd="${1:-help}"
  shift || true

  case "$cmd" in
    create)   cmd_create "$@" ;;
    start)    cmd_start "$@" ;;
    stop)     cmd_stop "$@" ;;
    restart)  cmd_restart "$@" ;;
    logs)     cmd_logs "$@" ;;
    status)   cmd_status "$@" ;;
    cli)      cmd_cli "$@" ;;
    remove)   cmd_remove "$@" ;;
    list)     cmd_list "$@" ;;
    help|--help|-h) cmd_help ;;
    *)
      log_error "Unknown command: $cmd"
      echo ""
      cmd_help
      exit 1
      ;;
  esac
}

main "$@"
