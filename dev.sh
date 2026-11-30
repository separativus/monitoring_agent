#!/usr/bin/env bash
# convention v1.0 — canonical: container-registry/convention/dev.sh; hier nicht ändern
#
# Der eine Befehl für den Dev-Stack auf lab (R16):
#   ./dev.sh up [<argument>…]             docker compose up -d --build --wait [<argument>…]
#   ./dev.sh down [<argument>…]           unverändert, etwa down -v
#   ./dev.sh run [<argument>…]            unverändert, etwa run --rm <service> <befehl>
#   ./dev.sh <compose-befehl> [<argument>…]  jeder andere Compose-Befehl unverändert (build, ps, port, config …)
# Globale Compose-Optionen dürfen vor dem Befehl stehen (./dev.sh --profile jobs build studio ist ein build).
# Ablauf: ins Verzeichnis des Skripts (Repo-Root), nur auf lab (hostname -s), .envs/ auf 0700 (R10), Bootstrap aus
# den Samples (R11), deploy/stack.sh sourcen, wenn es existiert, nur vor up und run den Hook dev_prepare, dann
#   docker compose --project-directory . [-f deploy/compose.yml] -f compose.dev.yml --env-file .envs/compose.env …
# dev.sh setzt und exportiert nichts. COMPOSE_PROJECT_NAME und DEV_* aus der Umgebung haben Vorrang (CI, R17).
# Helfer für dev_prepare (R11). Sie lesen Env-Dateien zeilenweise als NAME=wert, nie per source, und schreiben atomar:
#   dev_secret <datei> <NAME>       gibt den Wert von NAME in .envs/<datei> aus; ist er leer, speichert es vorher
#                                   32 Zufallszeichen aus [A-Za-z0-9_-] (eine fehlende Zeile wird angehängt)
#   dev_set <datei> <NAME> <wert>   setzt NAME nur, wenn sein Wert leer ist
#   Es gilt wie bei Compose die letzte Zeile NAME=…; leer ist ein Wert wie im Env-Gate von deploy.sh: ohne CR am Ende
#   und Leerraum am Rand nichts, "" oder '', auch mit Text dahinter (etwa "" # Kommentar).
#   Beide scheitern mit 1, wenn .envs/<datei> fehlt oder sich nicht schreiben lässt; die Datei bleibt dann, wie sie war.
# Exit: 2 abgelehnt (ohne Argument oder nicht auf lab), nichts geändert und docker nicht gerufen. Sonst bricht ein
# Fehler im Bootstrap, in deploy/stack.sh oder in dev_prepare vor dem Compose-Aufruf mit seinem Exit ab, und am Ende
# gilt der Exit von docker compose.
set -euo pipefail

say() { echo "dev.sh: $*" >&2; }
die() {
  say "$*"
  exit 2
}

env_value() { # env_value <pfad> <NAME>: Wert der letzten Zeile NAME=…, leer ohne Zeile
  local line value=
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$2="* ]]; then value=${line#*=}; fi
  done <"$1"
  printf '%s' "$value"
}

env_put() { # env_put <pfad> <NAME> <wert>: ersetzt die letzte Zeile NAME=… oder hängt sie an; alle anderen bleiben
  # Jeder Schritt prüft seinen Exit selbst: unter dev_secret (dev_set … || return) gilt set -e hier nicht.
  local tmp i last=-1 lines=()
  mapfile -t lines <"$1" || return
  for i in "${!lines[@]}"; do
    if [[ ${lines[i]} == "$2="* ]]; then last=$i; fi
  done
  if ((last < 0)); then lines+=("$2=$3"); else lines[last]=$2=$3; fi
  tmp=$(mktemp "$1.XXXXXX") || return
  if ! printf '%s\n' "${lines[@]}" >"$tmp" || ! chmod --reference="$1" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$1"
}

empty_value() { # empty_value <wert>: leer wie im Env-Gate von deploy.sh. Die Funktion nimmt ein CR am Ende und
  #             Leerzeichen und Tabs am Rand weg. Leer ist danach nichts, "" oder '', auch mit Text dahinter
  #             (etwa "" # Kommentar)
  local v=${1%$'\r'}
  v=${v#"${v%%[![:blank:]]*}"}
  v=${v%"${v##*[![:blank:]]}"}
  [[ -z $v || $v == '""'* || $v == "''"* ]]
}

dev_set() { # dev_set <datei> <NAME> <wert>: setzt NAME in .envs/<datei> nur, wenn sein Wert leer ist
  if [[ ! -f .envs/$1 ]]; then
    say "Fehler: .envs/$1 fehlt"
    return 1
  fi
  if empty_value "$(env_value ".envs/$1" "$2")"; then env_put ".envs/$1" "$2" "$3"; fi
}

dev_secret() { # dev_secret <datei> <NAME>: 24 Zufallsbytes als base64url ergeben 32 Zeichen ohne Auffüllung
  dev_set "$1" "$2" "$(head -c 24 /dev/urandom | base64 | tr '/+' '_-')" || return
  printf '%s\n' "$(env_value ".envs/$1" "$2")"
}

cd "$(dirname "$0")"
(($#)) || die "Aufruf: ./dev.sh up | down | run | <compose-befehl> [<argument>…]"
host=$(hostname -s)
[[ $host == lab ]] || die "Fehler: läuft nur auf lab, nicht auf $host"

if [[ -d .envs ]]; then chmod 700 .envs; fi
shopt -s nullglob
for f in .envs/*.sample; do [ -e "${f%.sample}" ] || install -m 600 "$f" "${f%.sample}"; done
shopt -u nullglob

if [[ -e deploy/stack.sh ]]; then
  # shellcheck source=/dev/null # repo-eigen, liegt nicht neben der kanonischen Datei
  source deploy/stack.sh
fi

# Den Compose-Befehl hinter globalen Optionen finden; die hier genannten Optionen nehmen einen Wert.
i=1
while ((i <= $#)); do
  case ${!i} in
    -f | --file | -p | --project-name | --profile | --env-file | --project-directory | --ansi | --progress | --parallel)
      i=$((i + 2)) ;;
    -*) i=$((i + 1)) ;;
    *) break ;;
  esac
done
cmd=${!i:-}
if [[ $cmd == up ]]; then set -- "${@:1:i-1}" up -d --build --wait "${@:i+1}"; fi

# In einer Subshell: was der Hook setzt, exportiert oder wechselt, erreicht docker compose nicht.
if [[ $cmd == up || $cmd == run ]] && declare -F dev_prepare >/dev/null; then
  (dev_prepare)
fi

base=()
if [[ -e deploy/compose.yml ]]; then base=(-f deploy/compose.yml); fi
exec docker compose --project-directory . "${base[@]}" -f compose.dev.yml --env-file .envs/compose.env "$@"
