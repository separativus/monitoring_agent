# convention v1 — deploy/stack.sh: only assignments of literals and functions (sourced by deploy.sh, dev.sh, build-push.yml)
PROJECT=monitoring_agent            # Harbor project
NAME=monitoring_agent               # compose project = deploy directory ~/monitoring_agent (lab: ~/deploy/monitoring_agent)
DEPLOY_HOSTS="lab hydra live edge raspberry"   # hostname -s; raspberry is the Pi
IMAGES=()                           # mirror images only; the Harbor project holds just the bundle
BUNDLE_EXTRA=""
KEEP=( "name monitoring_agent: Prometheus label stack (monitoring: prometheus/generate-config.sh, dashboards)"
       "container_name node-exporter: Prometheus label name (monitoring: dashboards, history); stack_health"
       "container_name cadvisor: as node-exporter; diagnosis commands in CLAUDE.md (docker inspect cadvisor)" )
STACK_VARS=()
LEGACY_FILES=()
BACKUP_PG=(); BACKUP_MARIADB=(); BACKUP_PATHS=()   # stateless, no secret: --backup is a no-op
HEALTH_URLS=()                      # the addresses depend on BIND_IP of the host: stack_health checks them
NO_GATE=()
WAIT_SECONDS=120; MIN_FREE_GB=2     # healthcheck interval is 30 s; the stack stores nothing
CRON=()

# The textfile directory that node-exporter binds (deploy/compose.yml, create_host_path: false). Created here as runner
# with the mode its writers use (deploy.sh --backup, backup-pull.sh), so a host without it does not fail the deploy.
stack_pre_up() {
  local d=/home/runner/.local/share/node-exporter/textfile
  if [ ! -d "$d" ]; then
    install -d -m 0755 "$d"
    echo "created $d"
  fi
}

# The scrape address belongs to this host, both exporters answer on it, and cAdvisor sees Docker.
# grep -c reads its input to the end. A reader that exits at the first match (grep -q) makes curl fail (exit 23) and, under pipefail, the pipeline.
stack_health() {
  local addr
  addr=$(sed -n 's/^BIND_IP=//p' .envs/compose.env)
  [[ $(ip -o -4 addr show) == *"inet $addr/"* ]] || { echo "BIND_IP=$addr is not an address of this host"; return 1; }
  curl -fsS --max-time 5 "http://$addr:9100/" >/dev/null &&
    curl -fsS --max-time 5 "http://$addr:8080/healthz" >/dev/null &&
    [ "$(curl -fsS --max-time 15 "http://$addr:8080/metrics" | grep -c '^container_last_seen{.*name="node-exporter"')" -gt 0 ]
}
