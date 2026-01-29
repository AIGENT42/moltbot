#!/usr/bin/env bash
# Multi-instance Docker management for Moltbot
# Usage: ./docker-multi.sh <command> [instance-name] [options]
#
# Commands:
#   create <name> [--port <port>]  Create and start a new instance
#   list                           List all instances
#   start <name>                   Start an existing instance
#   stop <name>                    Stop an instance
#   restart <name>                 Restart an instance
#   remove <name>                  Remove an instance (stops and deletes config)
#   status [name]                  Show status of all or specific instance
#   logs <name> [-f]               View instance logs
#   cli <name> [args...]           Run CLI command in instance context
#   ports                          Show port allocations
#
# Environment variables:
#   CLAWDBOT_IMAGE           Docker image (default: moltbot:local)
#   CLAWDBOT_BASE_PORT       Starting port for allocation (default: 18789)
#   CLAWDBOT_INSTANCES_DIR   Base directory for instances (default: ~/.clawdbot/instances)

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_TEMPLATE="$ROOT_DIR/docker-compose.instance.yml"
IMAGE_NAME="${CLAWDBOT_IMAGE:-moltbot:local}"
BASE_PORT="${CLAWDBOT_BASE_PORT:-18789}"
INSTANCES_BASE="${CLAWDBOT_INSTANCES_DIR:-$HOME/.clawdbot/instances}"
REGISTRY_FILE="$INSTANCES_BASE/.registry.json"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() { echo -e "${BLUE}==>${NC} $*"; }
log_success() { echo -e "${GREEN}==>${NC} $*"; }
log_warn() { echo -e "${YELLOW}Warning:${NC} $*"; }
log_error() { echo -e "${RED}Error:${NC} $*" >&2; }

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

# Ensure base directories exist
mkdir -p "$INSTANCES_BASE"

# Initialize registry if it doesn't exist
init_registry() {
  if [[ ! -f "$REGISTRY_FILE" ]]; then
    echo '{"instances":{}}' > "$REGISTRY_FILE"
  fi
}

# Read registry
read_registry() {
  init_registry
  cat "$REGISTRY_FILE"
}

# Write to registry
write_registry() {
  local data="$1"
  echo "$data" > "$REGISTRY_FILE"
}

# Get instance info from registry
get_instance() {
  local name="$1"
  read_registry | jq -r ".instances[\"$name\"] // empty"
}

# Check if instance exists
instance_exists() {
  local name="$1"
  [[ -n "$(get_instance "$name")" ]]
}

# Validate instance name (alphanumeric, dash, underscore only)
validate_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]]; then
    log_error "Invalid instance name: $name"
    echo "Name must start with a letter and contain only letters, numbers, dashes, and underscores"
    exit 1
  fi
  if [[ ${#name} -gt 32 ]]; then
    log_error "Instance name too long (max 32 characters)"
    exit 1
  fi
}

# Find next available port pair
find_available_ports() {
  local registry
  registry=$(read_registry)
  local used_ports
  used_ports=$(echo "$registry" | jq -r '.instances[].gateway_port // empty' | sort -n)

  local port=$BASE_PORT
  while true; do
    local in_use=false
    for used in $used_ports; do
      if [[ "$port" -eq "$used" || "$((port + 1))" -eq "$used" ]]; then
        in_use=true
        break
      fi
    done

    # Also check if port is in use by system
    if ! $in_use; then
      if ! ss -ltn 2>/dev/null | grep -q ":$port " && ! ss -ltn 2>/dev/null | grep -q ":$((port + 1)) "; then
        echo "$port"
        return
      fi
    fi

    port=$((port + 2))
    # Safety limit
    if [[ $port -gt 65530 ]]; then
      log_error "No available ports found"
      exit 1
    fi
  done
}

# Generate gateway token
generate_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    python3 -c "import secrets; print(secrets.token_hex(32))"
  fi
}

# Get compose project name for instance
project_name() {
  local name="$1"
  echo "moltbot-$name"
}

# Get instance directory
instance_dir() {
  local name="$1"
  echo "$INSTANCES_BASE/$name"
}

# Get instance env file path
instance_env_file() {
  local name="$1"
  echo "$(instance_dir "$name")/.env"
}

# Run docker compose for instance
run_compose() {
  local name="$1"
  shift
  local instance_path
  instance_path=$(instance_dir "$name")

  docker compose \
    --project-name "$(project_name "$name")" \
    --env-file "$(instance_env_file "$name")" \
    -f "$COMPOSE_TEMPLATE" \
    "$@"
}

# Create a new instance
cmd_create() {
  local name=""
  local custom_port=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)
        custom_port="$2"
        shift 2
        ;;
      -*)
        log_error "Unknown option: $1"
        exit 1
        ;;
      *)
        if [[ -z "$name" ]]; then
          name="$1"
        else
          log_error "Unexpected argument: $1"
          exit 1
        fi
        shift
        ;;
    esac
  done

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 create <name> [--port <port>]"
    exit 1
  fi

  validate_name "$name"

  if instance_exists "$name"; then
    log_error "Instance '$name' already exists"
    exit 1
  fi

  # Determine ports
  local gateway_port
  local bridge_port
  if [[ -n "$custom_port" ]]; then
    gateway_port="$custom_port"
    bridge_port=$((custom_port + 1))
  else
    gateway_port=$(find_available_ports)
    bridge_port=$((gateway_port + 1))
  fi

  local token
  token=$(generate_token)

  local instance_path
  instance_path=$(instance_dir "$name")
  local config_dir="$instance_path/config"
  local workspace_dir="$instance_path/workspace"

  log_info "Creating instance '$name'"
  echo "  Gateway port: $gateway_port"
  echo "  Bridge port:  $bridge_port"
  echo "  Config:       $config_dir"
  echo "  Workspace:    $workspace_dir"

  # Create directories
  mkdir -p "$config_dir"
  mkdir -p "$workspace_dir"

  # Create env file
  cat > "$(instance_env_file "$name")" <<EOF
INSTANCE_NAME=$name
CLAWDBOT_CONFIG_DIR=$config_dir
CLAWDBOT_WORKSPACE_DIR=$workspace_dir
CLAWDBOT_GATEWAY_PORT=$gateway_port
CLAWDBOT_BRIDGE_PORT=$bridge_port
CLAWDBOT_GATEWAY_BIND=lan
CLAWDBOT_GATEWAY_TOKEN=$token
CLAWDBOT_IMAGE=$IMAGE_NAME
EOF

  # Update registry
  local registry
  registry=$(read_registry)
  registry=$(echo "$registry" | jq \
    --arg name "$name" \
    --arg gport "$gateway_port" \
    --arg bport "$bridge_port" \
    --arg token "$token" \
    --arg config "$config_dir" \
    --arg workspace "$workspace_dir" \
    --arg created "$(date -Iseconds)" \
    '.instances[$name] = {
      gateway_port: ($gport | tonumber),
      bridge_port: ($bport | tonumber),
      token: $token,
      config_dir: $config,
      workspace_dir: $workspace,
      created: $created
    }')
  write_registry "$registry"

  # Build image if needed
  if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    log_info "Building Docker image: $IMAGE_NAME"
    docker build -t "$IMAGE_NAME" -f "$ROOT_DIR/Dockerfile" "$ROOT_DIR"
  fi

  # Run onboarding
  log_info "Running onboarding for instance '$name'"
  echo "When prompted:"
  echo "  - Gateway bind: lan"
  echo "  - Gateway auth: token"
  echo "  - Gateway token: $token"
  echo "  - Tailscale exposure: Off"
  echo "  - Install Gateway daemon: No"
  echo ""

  run_compose "$name" run --rm cli onboard --no-install-daemon

  # Start gateway
  log_info "Starting gateway for instance '$name'"
  run_compose "$name" up -d gateway

  log_success "Instance '$name' created and running"
  echo ""
  echo "Gateway URL: http://localhost:$gateway_port"
  echo "Token: $token"
  echo ""
  echo "Commands:"
  echo "  $0 logs $name -f        # View logs"
  echo "  $0 cli $name providers  # Manage providers"
  echo "  $0 stop $name           # Stop instance"
}

# List all instances
cmd_list() {
  local registry
  registry=$(read_registry)
  local instances
  instances=$(echo "$registry" | jq -r '.instances | keys[]' 2>/dev/null || true)

  if [[ -z "$instances" ]]; then
    echo "No instances found"
    echo "Create one with: $0 create <name>"
    return
  fi

  printf "%-20s %-12s %-12s %-10s\n" "NAME" "GATEWAY" "BRIDGE" "STATUS"
  printf "%-20s %-12s %-12s %-10s\n" "----" "-------" "------" "------"

  for name in $instances; do
    local info
    info=$(get_instance "$name")
    local gport bport status
    gport=$(echo "$info" | jq -r '.gateway_port')
    bport=$(echo "$info" | jq -r '.bridge_port')

    # Check container status
    if docker ps --format '{{.Names}}' | grep -q "^moltbot-${name}-gateway$"; then
      status="${GREEN}running${NC}"
    elif docker ps -a --format '{{.Names}}' | grep -q "^moltbot-${name}-gateway$"; then
      status="${YELLOW}stopped${NC}"
    else
      status="${RED}not created${NC}"
    fi

    printf "%-20s %-12s %-12s " "$name" "$gport" "$bport"
    echo -e "$status"
  done
}

# Start an instance
cmd_start() {
  local name="$1"

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 start <name>"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  log_info "Starting instance '$name'"
  run_compose "$name" up -d gateway
  log_success "Instance '$name' started"
}

# Stop an instance
cmd_stop() {
  local name="$1"

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 stop <name>"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  log_info "Stopping instance '$name'"
  run_compose "$name" down
  log_success "Instance '$name' stopped"
}

# Restart an instance
cmd_restart() {
  local name="$1"

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 restart <name>"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  log_info "Restarting instance '$name'"
  run_compose "$name" restart gateway
  log_success "Instance '$name' restarted"
}

# Remove an instance
cmd_remove() {
  local name="$1"
  local force=false

  if [[ "$name" == "-f" || "$name" == "--force" ]]; then
    force=true
    name="${2:-}"
  fi

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 remove [-f] <name>"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  if ! $force; then
    echo -n "Remove instance '$name' and all its data? [y/N] "
    read -r confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
      echo "Aborted"
      exit 0
    fi
  fi

  log_info "Removing instance '$name'"

  # Stop and remove containers
  run_compose "$name" down -v 2>/dev/null || true

  # Remove instance directory
  local instance_path
  instance_path=$(instance_dir "$name")
  if [[ -d "$instance_path" ]]; then
    rm -rf "$instance_path"
  fi

  # Update registry
  local registry
  registry=$(read_registry)
  registry=$(echo "$registry" | jq "del(.instances[\"$name\"])")
  write_registry "$registry"

  log_success "Instance '$name' removed"
}

# Show status
cmd_status() {
  local name="${1:-}"

  if [[ -n "$name" ]]; then
    if ! instance_exists "$name"; then
      log_error "Instance '$name' not found"
      exit 1
    fi

    local info
    info=$(get_instance "$name")

    echo "Instance: $name"
    echo "  Gateway port: $(echo "$info" | jq -r '.gateway_port')"
    echo "  Bridge port:  $(echo "$info" | jq -r '.bridge_port')"
    echo "  Config:       $(echo "$info" | jq -r '.config_dir')"
    echo "  Workspace:    $(echo "$info" | jq -r '.workspace_dir')"
    echo "  Created:      $(echo "$info" | jq -r '.created')"
    echo ""

    # Container status
    echo "Containers:"
    docker ps -a --filter "name=moltbot-${name}-" --format "  {{.Names}}: {{.Status}}"

    # Health check
    local token gport
    token=$(echo "$info" | jq -r '.token')
    gport=$(echo "$info" | jq -r '.gateway_port')

    echo ""
    echo -n "Health: "
    if curl -sf "http://localhost:$gport/health" >/dev/null 2>&1; then
      echo -e "${GREEN}healthy${NC}"
    else
      echo -e "${RED}unreachable${NC}"
    fi
  else
    cmd_list
  fi
}

# View logs
cmd_logs() {
  local name="$1"
  shift || true

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 logs <name> [-f]"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  run_compose "$name" logs "$@" gateway
}

# Run CLI command
cmd_cli() {
  local name="$1"
  shift || true

  if [[ -z "$name" ]]; then
    log_error "Instance name required"
    echo "Usage: $0 cli <name> [command...]"
    exit 1
  fi

  if ! instance_exists "$name"; then
    log_error "Instance '$name' not found"
    exit 1
  fi

  run_compose "$name" --profile cli run --rm cli "$@"
}

# Show port allocations
cmd_ports() {
  local registry
  registry=$(read_registry)
  local instances
  instances=$(echo "$registry" | jq -r '.instances | keys[]' 2>/dev/null || true)

  if [[ -z "$instances" ]]; then
    echo "No instances found"
    return
  fi

  echo "Port allocations:"
  printf "  %-20s %-8s %-8s\n" "INSTANCE" "GATEWAY" "BRIDGE"
  printf "  %-20s %-8s %-8s\n" "--------" "-------" "------"

  for name in $instances; do
    local info
    info=$(get_instance "$name")
    local gport bport
    gport=$(echo "$info" | jq -r '.gateway_port')
    bport=$(echo "$info" | jq -r '.bridge_port')
    printf "  %-20s %-8s %-8s\n" "$name" "$gport" "$bport"
  done
}

# Show help
cmd_help() {
  cat <<EOF
Moltbot Multi-Instance Docker Manager

Usage: $0 <command> [arguments]

Commands:
  create <name> [--port <port>]  Create and start a new instance
  list                           List all instances
  start <name>                   Start an existing instance
  stop <name>                    Stop an instance
  restart <name>                 Restart an instance
  remove [-f] <name>             Remove an instance (stops and deletes data)
  status [name]                  Show status of all or specific instance
  logs <name> [-f]               View instance logs
  cli <name> [args...]           Run CLI command in instance context
  ports                          Show port allocations
  help                           Show this help

Environment variables:
  CLAWDBOT_IMAGE           Docker image (default: moltbot:local)
  CLAWDBOT_BASE_PORT       Starting port for allocation (default: 18789)
  CLAWDBOT_INSTANCES_DIR   Base directory for instances (default: ~/.clawdbot/instances)

Examples:
  $0 create prod                        # Create instance 'prod' with auto-assigned ports
  $0 create staging --port 19000        # Create instance with custom port
  $0 list                               # List all instances
  $0 cli prod providers login           # Login to provider for 'prod' instance
  $0 logs prod -f                       # Follow logs for 'prod'
  $0 stop staging                       # Stop 'staging' instance
  $0 remove -f old-instance             # Force remove an instance

Documentation: https://docs.molt.bot/install/docker
EOF
}

# Main
main() {
  local cmd="${1:-help}"
  shift || true

  case "$cmd" in
    create)  cmd_create "$@" ;;
    list|ls) cmd_list ;;
    start)   cmd_start "${1:-}" ;;
    stop)    cmd_stop "${1:-}" ;;
    restart) cmd_restart "${1:-}" ;;
    remove|rm) cmd_remove "$@" ;;
    status)  cmd_status "${1:-}" ;;
    logs)    cmd_logs "$@" ;;
    cli)     cmd_cli "$@" ;;
    ports)   cmd_ports ;;
    help|-h|--help) cmd_help ;;
    *)
      log_error "Unknown command: $cmd"
      echo "Run '$0 help' for usage"
      exit 1
      ;;
  esac
}

main "$@"
