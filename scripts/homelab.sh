#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOMELAB_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=utils/common.sh
source "$SCRIPT_DIR/utils/common.sh"

show_usage() {
    cat << EOF
Homelab Management Script

Usage: $0 [command] [options]

Apps are deployed by Flux from the Git repo, see docs/OPERATIONS.md.

${BLUE}Management Commands:${NC}
  status                 - Show cluster and service status
  nodes [action]         - Manage cluster nodes (add, remove, list, etc.)
  monitor [action]       - Monitoring operations

${BLUE}Utility Commands:${NC}
  config                 - Show current configuration
  logs [service]         - Show service logs
  shell [service]        - Open shell in service container
  help                   - Show this help message

${BLUE}Examples:${NC}
  $0 status                       # Show status
  $0 nodes add worker1            # Add cluster node
  $0 monitor status               # Check monitoring status

${BLUE}Configuration:${NC}
  Create node config: mkdir -p nodes/$(hostname) && cp config/templates/node-config.env.template nodes/$(hostname)/config.env.local

EOF
}

validate_environment() {
    if [[ ! -d "$HOMELAB_ROOT/scripts" ]] || [[ ! -d "$HOMELAB_ROOT/cluster" ]]; then
        log_error "This script must be run from the homelab directory"
        log_error "Current directory: $(pwd)"
        log_error "Expected homelab root: $HOMELAB_ROOT"
        exit 1
    fi

    load_config
}

run_nodes() {
    "$SCRIPT_DIR/manage-nodes.sh" "$@"
}

run_monitor() {
    local action="${1:-status}"
    shift || true

    case "$action" in
        "status")
            "$SCRIPT_DIR/monitor-storage.sh" status "$@"
            ;;
        "check")
            "$SCRIPT_DIR/monitor-storage.sh" check "$@"
            ;;
        *)
            log_error "Unknown monitor action: $action"
            echo "Available actions: status, check"
            exit 1
            ;;
    esac
}

show_status() {
    log_step "Homelab Status"

    validate_environment

    echo ""
    log_info "Configuration:"
    echo "  - Domain: ${DOMAIN:-not set}"
    echo "  - User: ${HOMELAB_USER:-not set}"
    echo "  - Node Role: ${NODE_ROLE:-not set}"
    echo "  - Data Root: ${DATA_ROOT:-not set}"

    echo ""
    log_info "System Status:"

    if command_exists docker; then
        echo "  - Docker: ${GREEN}Installed${NC}"
    else
        echo "  - Docker: ${RED}Not installed${NC}"
    fi

    if command_exists kubectl; then
        echo "  - kubectl: ${GREEN}Installed${NC}"
    else
        echo "  - kubectl: ${RED}Not installed${NC}"
    fi

    if command_exists tailscale; then
        echo "  - Tailscale: ${GREEN}Installed${NC}"
        if tailscale status >/dev/null 2>&1; then
            echo "  - Tailscale Status: ${GREEN}Connected${NC}"
        else
            echo "  - Tailscale Status: ${YELLOW}Not connected${NC}"
        fi
    else
        echo "  - Tailscale: ${RED}Not installed${NC}"
    fi

    if check_k3s_running; then
        echo "  - K3s: ${GREEN}Running${NC}"

        echo ""
        log_info "Cluster Status:"
        kubectl get nodes -o wide 2>/dev/null || echo "  Unable to connect to cluster"

        echo ""
        log_info "Flux:"
        flux get kustomizations 2>/dev/null || echo "  flux CLI missing or Flux not reachable"
        flux get helmreleases -A 2>/dev/null || true
    else
        echo "  - K3s: ${RED}Not running${NC}"
    fi
}

show_config() {
    validate_environment

    log_step "Current Configuration"

    local hostname=$(hostname)
    local node_config="$HOMELAB_ROOT/nodes/$hostname/config.env.local"

    if [[ -f "$node_config" ]]; then
        echo ""
        log_info "Configuration file: $node_config"
        echo ""
        sed 's/\(.*TOKEN.*=\).*/\1***MASKED***/; s/\(.*AUTHKEY.*=\).*/\1***MASKED***/; s/\(.*WEBHOOK.*=\).*/\1***MASKED***/' "$node_config"
    else
        log_warning "Node configuration file not found: $node_config"
        log_info "Create it with: mkdir -p nodes/$hostname && cp config/templates/node-config.env.template nodes/$hostname/config.env.local"
        log_info "Then edit with your values"
    fi
}

show_logs() {
    local service="${1:-}"

    if [[ -z "$service" ]]; then
        log_error "Service name not specified"
        echo "Usage: $0 logs [service-name]"
        echo "Examples: $0 logs jellyfin, $0 logs traefik"
        exit 1
    fi

    validate_environment

    log_info "Showing logs for service: $service"

    local namespaces=("media" "cloud" "infrastructure" "location" "utilities")
    local found=false

    for ns in "${namespaces[@]}"; do
        if kubectl get deployment "$service" -n "$ns" >/dev/null 2>&1; then
            log_info "Found $service in namespace: $ns"
            kubectl logs -f deployment/"$service" -n "$ns"
            found=true
            break
        fi
    done

    if [[ "$found" == "false" ]]; then
        log_error "Service $service not found in any namespace"
        echo ""
        log_info "Available services:"
        for ns in "${namespaces[@]}"; do
            echo "  Namespace $ns:"
            kubectl get deployments -n "$ns" 2>/dev/null | awk 'NR>1 {print "    - " $1}' || echo "    (no deployments)"
        done
    fi
}

open_shell() {
    local service="${1:-}"

    if [[ -z "$service" ]]; then
        log_error "Service name not specified"
        echo "Usage: $0 shell [service-name]"
        exit 1
    fi

    validate_environment

    log_info "Opening shell in service: $service"

    local namespaces=("media" "cloud" "infrastructure" "location" "utilities")
    local found=false

    for ns in "${namespaces[@]}"; do
        if kubectl get deployment "$service" -n "$ns" >/dev/null 2>&1; then
            log_info "Found $service in namespace: $ns"
            kubectl exec -it deployment/"$service" -n "$ns" -- /bin/bash || kubectl exec -it deployment/"$service" -n "$ns" -- /bin/sh
            found=true
            break
        fi
    done

    if [[ "$found" == "false" ]]; then
        log_error "Service $service not found"
    fi
}

main() {
    local command="${1:-help}"
    shift || true

    case "$command" in
        "status")
            show_status
            ;;
        "nodes")
            run_nodes "$@"
            ;;
        "monitor")
            run_monitor "$@"
            ;;
        "config")
            show_config
            ;;
        "logs")
            show_logs "$@"
            ;;
        "shell")
            open_shell "$@"
            ;;
        "help"|"-h"|"--help")
            show_usage
            ;;
        *)
            log_error "Unknown command: $command"
            echo ""
            show_usage
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi