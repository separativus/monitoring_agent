#!/usr/bin/env bash
# convention v1.0 — canonical: container-registry/convention/deploy.sh; hier nicht ändern
#
# Der einzige Weg, einen Deploy-Stack auf seinem Host zu ändern (R25). Vertrag: convention/README.md, Abschnitt
# deploy.sh. Liest deploy/stack.sh neben sich (Pfad aus $0, nicht aufgelöst, also die des Release, aus dem es läuft)
# und arbeitet aus jedem Arbeitsverzeichnis im Deploy-Verzeichnis $HOME/<NAME>, auf lab $HOME/deploy/<NAME>.
#   deploy.sh <sha40>                   Bundle holen, prüfen, entpacken; das deploy.sh des neuen Release wendet es an
#   .releases/<sha>/deploy/deploy.sh --apply <sha> [--local]
#                                       Guards aus Schritt 1, dann Schritte 3 bis 11; --local ohne Registry und ohne
#                                       cosign (MODE=local)
#   deploy.sh --rollback                vorheriges lokales Release oder legacy, ohne Registry (MODE=rollback)
#   deploy.sh --status                  Release, Konventionsversion, Drift, Health, Backup-Alter, Revision deploy:main
#   deploy.sh --backup [<label>]        verschlüsselte Sicherung (R28); Label ^[a-z0-9][a-z0-9_-]*$, ohne Label manual
#   deploy.sh --compose <args>          docker compose mit Projektverzeichnis, Release-Compose und compose.env
#   deploy.sh --selfcheck [<pfad>]      Konventionsprüfung des eigenen Repos oder des Checkouts <pfad>
# Ablauf von <sha>: 1 Guards, 2 Bundle, 3 Env-Gate, 4 Config, 5 Images, 6 Backup, 7 stack_pre_up, 8 Umschalten,
# 9 Warten, 10 Rückweg, 11 Erfolg. Vor Schritt 8 ändert sich nichts, was der alte Stack nutzt.
# Übergaben an ein deploy.sh, das per exec weiterläuft (Schritte 2 und 10, --rollback): CONVENTION_LOCK_FD=9 (die Sperre
# bleibt auf Deskriptor 9), CONVENTION_LOG (dieselbe Logdatei) und im Rückweg CONVENTION_ROLLBACK_OF=<gescheiterte sha>.
# Exit: 0 ok · 1 fehlgeschlagen (Deploy: zurückgerollt; --backup, --selfcheck: Fehler oder Befund) · 2 abgelehnt,
# nichts geändert (auch ein falscher Aufruf) · 3 Rückweg gescheitert (Alarm) · 4 angewendet und gesund, stack_post_up
# oder ein anderer Teil von Schritt 11 gescheitert · 5 --status: ungesund, Drift oder nicht auswertbar. --compose endet
# mit dem Code von docker compose.
set -euo pipefail
shopt -s inherit_errexit nullglob
export LC_ALL=C

cosign=$HOME/.local/bin/cosign
step_names=("vor Schritt 1" "in Schritt 1 (Guards)" "in Schritt 2 (Bundle)" "in Schritt 3 (Env-Gate)"
  "in Schritt 4 (Config)" "in Schritt 5 (Images)" "in Schritt 6 (Backup)" "in Schritt 7 (stack_pre_up)"
  "in Schritt 8 (Umschalten)" "in Schritt 9 (Warten)" "in Schritt 10 (Rückweg)" "in Schritt 11 (Erfolg)")
step=0 dir='' HOST='' REGISTRY='' REL='' PREV_SHA='' call=''
switch_utc='' saved_env='' saved_vars='' saved_images='' images_new='' pre_archive='' waited=0 unwell=0 script=''
links=() saved_link=() gated=() nogate=() rebind=() notup=() failed=()
declare -A cid=()

say() { echo "deploy.sh: $*" >&2; }

die() {
  say "Fehler: $*"
  exit 1
}

usage() {
  echo "Aufruf: deploy.sh <sha40> | --apply <sha> [--local] | --rollback | --status | --backup [<label>]" \
    "| --compose <args> | --selfcheck [<pfad>]" >&2
  exit 2
}

finish() {  # EXIT: bis Schritt 7 ist jeder Fehler Exit 2 (nichts geändert), im Rückweg-Aufruf aus Schritt 10 Exit 3;
  #           ein Fehler in 8 oder 9 führt nach Schritt 10, einer in 10 ist Exit 3, einer in 11 Exit 4 (im
  #           Rückweg-Aufruf 3); ein gescheitertes stack_health und ein gescheiterter Aufruf von Compose oder Docker
  #           unter --status sind Exit 5, ein gescheitertes --backup (auch nur die Retention am Ziel) und ein
  #           abgebrochenes --selfcheck Exit 1; sonst gilt der Code, mit dem der Lauf endet
  local rc=$?
  if ((rc == 0)); then exit 0; fi
  case $step in
    [0-7])
      if [[ -n $images_new ]]; then rm -f "$images_new"; fi
      if [[ -n $rollback_of ]]; then
        say "Rückweg nach $rollback_of gescheitert ${step_names[step]}; es folgt kein weiterer Rückweg (Alarm)"
        exit 3
      fi
      say "abgelehnt ${step_names[step]}, nichts geändert"
      exit 2
      ;;
    [89]) step10_back ;;
    10)
      say "Alarm: Rückweg gescheitert; es folgt kein weiterer"
      exit 3
      ;;
    11)
      if [[ -n $rollback_of ]]; then
        say "Alarm: Rückweg nach $rollback_of gescheitert ${step_names[11]}"
        exit 3
      fi
      say "angewendet und gesund, aber gescheitert ${step_names[11]}"
      exit 4
      ;;
    health)
      say "ungesund: stack_health ist gescheitert"
      exit 5
      ;;
    status)
      if [[ -n $call ]]; then
        say "Fehler: --status kann den Stack nicht auswerten, gescheitert ist $call"
        exit 5
      fi
      ;;
    backup)
      say "Backup gescheitert, keine Metrik"
      exit 1
      ;;
    retention)
      say "Backup: Kopie und Metrik stehen, aber die Retention am Ziel ist gescheitert"
      exit 1
      ;;
    selfcheck)
      say "Fehler: --selfcheck abgebrochen"
      exit 1
      ;;
  esac
  exit "$rc"
}

env_value() {  # <datei> <NAME>: Wert der letzten Zeile NAME=…, zeilenweise gelesen, nie gesourct; Exit 1 ohne Zeile
  grep -q "^$2=" "$1" || return 1
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

registry_read() {  # $REGISTRY aus der Zeile REGISTRY von .envs/compose.env
  REGISTRY=$(env_value "$dir/.envs/compose.env" REGISTRY) || true
  [[ -n $REGISTRY ]] || die "keine Zeile REGISTRY=<host> in $dir/.envs/compose.env"
  [[ $REGISTRY != *[\"\']* ]] || die "REGISTRY ohne Anführungszeichen in $dir/.envs/compose.env (Compose entfernt sie)"
}

stateful() {  # Stack mit Zustand: ein Eintrag in BACKUP_PG, BACKUP_MARIADB oder BACKUP_PATHS oder ein Hook stack_backup
  ((${#BACKUP_PG[@]} + ${#BACKUP_MARIADB[@]} + ${#BACKUP_PATHS[@]})) || declare -F stack_backup >/dev/null
}

among() { [[ " ${*:2} " == *" $1 "* ]]; }  # <wort> <liste…>: steht das Wort in der Liste

hook() {  # <hook> [<arg>…]: optionaler Hook aus stack.sh, im Deploy-Verzeichnis und mit SHA, PREV_SHA, REL, MODE, NAME,
  #         PROJECT und HOST in seiner Umgebung (R41). Er läuft in einer Subshell ohne die Sperren auf den
  #         Deskriptoren 8 und 9: trap, set und exit eines Hooks wirken nicht auf deploy.sh, und was er startet, hält
  #         keine Sperre. Die STACK_VARS aus stack_pre_up holt Schritt 7 über pre_up_vars zurück. Die Übergaben
  #         (lock_fd, log, rollback_of) sieht kein Hook.
  if declare -F "$1" >/dev/null; then
    (
      cd "$dir"
      unset lock_fd log rollback_of
      SHA=$SHA PREV_SHA=$PREV_SHA REL=$REL MODE=$MODE NAME=$NAME PROJECT=$PROJECT HOST=$HOST "$@"
    ) 8>&- 9>&-
  fi
}

pre_up_vars() {  # stack_pre_up, dann jede gesetzte STACK_VARS-Variable als NAME=wert mit NUL auf Deskriptor 3 und
  #              zuletzt ein leerer Eintrag als Ende (endet der Hook per exit, fehlt alles); der Status ist der des
  #              Hooks, auch wenn er errexit abschaltet
  local n rc
  stack_pre_up 3>&-
  rc=$?
  for n in "${STACK_VARS[@]}"; do
    if [[ -v $n ]]; then printf '%s=%s\0' "$n" "${!n}" >&3; fi
  done
  printf '\0' >&3
  return "$rc"
}

plain_value() {  # <NAME> <wert>: ein STACK_VARS-Wert, den Compose aus compose.env genau so liest, wie deploy.sh ihn
  #              schreibt und in den Schritten 4 und 5 übergibt: kein $, kein # nach Leerraum, kein CR oder
  #              Zeilenumbruch, am Rand kein Leerraum und kein Anführungszeichen
  [[ $2 != *[\$$'\r\n']* && $2 != *[[:blank:]]#* && $2 != [\"\'[:blank:]]* && $2 != *[[:blank:]] ]] ||
    die "STACK_VARS: Compose läse den Wert von $1 aus compose.env anders (\$, \" #\", CR, Zeilenumbruch," \
      "Anführungszeichen oder Leerraum am Rand)"
}

start_log() {  # <sha|legacy>: ab hier geht jede Ausgabe auch nach logs/deploy-<utc>-<sha>.log. Ein per exec gestartetes
  #              deploy.sh erbt Logger und Datei (CONVENTION_LOG). Der Logger ignoriert die Signale der Gruppe (INT
  #              mit tee -i, bash setzt es vor dem exec zurück), übersteht einen geschlossenen Leser und hält die
  #              Sperre auf Deskriptor 9 nicht.
  if [[ -z $log ]]; then
    mkdir -p "$dir/logs"
    log=$dir/logs/deploy-$(date -u +%Y%m%dT%H%M%SZ)-$1.log
    exec > >(exec 9>&-; trap '' INT TERM HUP; exec tee -i -a -p "$log") 2>&1
  fi
}

stack_vars_load() {  # Ausgangswerte der STACK_VARS als Shell-Variablen: unter local und rollback aus der .vars des
  #                  Ziels, sonst und wo die .vars fehlt die Werte, die compose.env jetzt hält
  local src=$dir/.envs/compose.env n v
  if [[ $MODE != apply && -f $dir/.releases/$SHA.vars ]]; then src=$dir/.releases/$SHA.vars; fi
  for n in "${STACK_VARS[@]}"; do
    unset "$n"
    if v=$(env_value "$src" "$n"); then
      plain_value "$n" "$v"
      printf -v "$n" '%s' "$v"
    fi
  done
}

compose_err() {  # stderr von docker compose in compose_rel und compose_dep, ohne Werte weiter nach stderr: "failed to
  #              read <datei>: …" nennt den Inhalt einer Zeile, die Warnung "variable is not set" den Teil eines Werts
  #              hinter einem $; statt ihrer steht eine Zeile ohne Wert. In Schritt 4 gilt das für jede Zeile, denn
  #              Fehler der Compose-Datei des Release nennen aufgelöste Werte; sonst geht jede andere Zeile weiter.
  #              Fehlt in Schritt 4 eine Zeile, auch nur eine der beiden ersten Arten, folgt der Handaufruf.
  local line p n unset=0 hidden=0
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $step == 4 ]]; then hidden=$((hidden + 1)); fi
    if [[ $line == 'failed to read '* ]]; then
      p=${line#'failed to read '}
      p=${p%%: *}
      n=''
      if [[ ${line#"failed to read $p: "} =~ ^line\ ([0-9]+): ]]; then n=${BASH_REMATCH[1]}; fi
      say "Compose liest ${p#"$dir/"} nicht${n:+ (Zeile $n laut Compose)}; die Meldung nennt Werte und fehlt hier"
    elif [[ $line == *' variable is not set. Defaulting to a blank string.'* ]]; then
      unset=1
    elif [[ $step != 4 ]]; then
      printf '%s\n' "$line" >&2
    fi
  done
  if ((unset)); then
    say "Warnung: Compose meldet \"variable is not set\" (etwa ein \$ in einem Wert unter .envs/); Name und Wert" \
      "fehlen hier"
  fi
  if ((hidden)); then
    say "Schritt 4: $hidden Zeile(n) von Compose fehlen hier, sie können aufgelöste Werte nennen. Von Hand:" \
      "IMAGE_TAG=$SHA docker compose --project-directory $dir -f $REL/deploy/compose.yml --env-file" \
      "$dir/.envs/compose.env --profile '*' config --quiet"
  fi
}

compose_rel() {  # docker compose mit der Compose-Datei des Ziel-Release (bis Schritt 7). IMAGE_TAG=<sha> und die
  #              STACK_VARS kommen aus der Umgebung, die der --env-file vorgeht; compose.env bleibt unberührt.
  local -a e=("IMAGE_TAG=$SHA")
  local n
  for n in "${STACK_VARS[@]}"; do
    if [[ -v $n ]]; then e+=("$n=${!n}"); fi
  done
  { env "${e[@]}" docker compose --project-directory "$dir" -f "$REL/deploy/compose.yml" \
    --env-file "$dir/.envs/compose.env" "$@" 2>&1 >&3 3>&- | compose_err; } 3>&1
}

compose_dep() {  # docker compose ab Schritt 8 und unter --status: -f über den Symlink deploy, die Werte aus compose.env
  { docker compose --project-directory "$dir" -f "$dir/deploy/compose.yml" --env-file "$dir/.envs/compose.env" "$@" \
    2>&1 >&3 3>&- | compose_err; } 3>&1
}

verified_digest() {  # <ref> <revision>: Digest aus der Payload von cosign verify gegen .envs/cosign.pub (R39)
  local d
  d=$("$cosign" verify --key "$dir/.envs/cosign.pub" --insecure-ignore-tlog=true -a revision="$2" "$1" |
    jq -r '.[0].critical.image."docker-manifest-digest"') || die "$1: cosign verify mit revision=$2 gescheitert"
  [[ $d =~ ^sha256:[0-9a-f]{64}$ ]] || die "$1: kein Digest in der Payload der verifizierten Signatur"
  echo "$d"
}

recorded() {  # <images-datei> <ref>: der Digest, den die Datei für <ref> aufzeichnet, sonst nichts
  awk -v r="$2" '$1 == r { print $2; exit }' "$1" 2>/dev/null || true
}

own_image() {  # <ref> <tag>: Digest eines eigenen Images auf stdout. Unter apply verifiziert (-a revision=<tag>) und
  #              per Digest gezogen, unter local und rollback nur der in .releases/<sha>.images aufgezeichnete, der
  #              schon lokal liegen muss. Danach zeigt das lokale Tag <ref> auf genau diesen Digest, vor Schritt 8
  #              nur, wenn das laufende Release <ref> nicht mit einem anderen Digest aufzeichnet (das Tag hängt dann
  #              retag in Schritt 8 um). Jeder Fehler beendet die Subshell, auch wo errexit nicht gilt.
  local d p
  [[ $2 =~ ^[0-9a-f]{40}$ ]] || die "$1: der Tag ist keine sha mit 40 Hex-Zeichen in Kleinbuchstaben"
  if [[ $MODE == apply ]]; then
    d=$(verified_digest "$1" "$2") || exit
    docker pull "$1@$d" >&2 || die "docker pull $1@$d gescheitert"
  else
    d=$(recorded "$dir/.releases/$SHA.images" "$1")
    [[ $d =~ ^sha256:[0-9a-f]{64}$ ]] || die "$1: kein aufgezeichneter Digest in .releases/$SHA.images"
    docker image inspect "$1@$d" >/dev/null 2>&1 || die "$1@$d liegt nicht lokal; ohne Registry wird nichts gezogen"
  fi
  p=$(recorded "$dir/.releases/$PREV_SHA.images" "$1")
  if [[ $step != [0-7] || -z $p || $p == "$d" ]]; then
    docker tag "$1@$d" "$1" >&2 || die "docker tag $1@$d $1 gescheitert"
  fi
  echo "$d"
}

verify_pull_own() {  # <image> <tag>: für Hooks (stack_pre_up, stack_switch); eigenes Image wie in Schritt 5 mit dem
  #                  lokalen Tag <REGISTRY>/<PROJECT>/<image>:<tag>, unter apply in die Liste des Ziels eingetragen (bis
  #                  Schritt 8 die aus Schritt 5, dann .releases/<sha>.images). Scheitert es, endet der Hook, auch in
  #                  if oder ||.
  local ref=$REGISTRY/$PROJECT/$1:$2 d f=${images_new:-$dir/.releases/$SHA.images}
  d=$(own_image "$ref" "$2") || exit
  if [[ $MODE == apply ]] && ! grep -qxF -- "$ref $d" "$f" 2>/dev/null; then
    echo "$ref $d" >>"$f"
  fi
}

env_write() {  # Schritt 8: IMAGE_TAG=<sha> und jede gesetzte STACK_VARS-Variable atomar nach .envs/compose.env, ein
  #             fehlender Name angehängt, alle anderen Zeilen byte-gleich, kein Wert durch sed; die STACK_VARS-Werte
  #             nach .releases/<sha>.vars. Die vorige compose.env für Schritt 10 sichert der Aufrufer vorher.
  local f=$dir/.envs/compose.env tmp line n
  local -A val=([IMAGE_TAG]=$SHA) put=()
  for n in "${STACK_VARS[@]}"; do
    if [[ -v $n ]]; then val[$n]=${!n}; fi
  done
  tmp=$(mktemp "$dir/.releases/$SHA.vars.XXXXXX")
  for n in "${STACK_VARS[@]}"; do
    if [[ -v val[$n] ]]; then printf '%s=%s\n' "$n" "${val[$n]}"; fi
  done >"$tmp"
  mv "$tmp" "$dir/.releases/$SHA.vars"
  tmp=$(mktemp "$dir/.envs/.compose.env.XXXXXX")
  while IFS= read -r line || [[ -n $line ]]; do
    n=${line%%=*}
    if [[ $line == *=* && $n =~ ^[A-Za-z_][A-Za-z0-9_]*$ && -v val[$n] ]]; then
      printf '%s=%s\n' "$n" "${val[$n]}"
      put[$n]=1
    else
      printf '%s\n' "$line"
    fi
  done <"$f" >"$tmp"
  for n in IMAGE_TAG "${STACK_VARS[@]}"; do
    if [[ -v val[$n] && ! -v put[$n] ]]; then printf '%s=%s\n' "$n" "${val[$n]}"; fi
  done >>"$tmp"
  mv "$tmp" "$f"
}

backup_locked() {  # <label>: die Sicherung unter .backup.lock auf Deskriptor 8; backup gibt die Sperre nach der
  #                Retention in backups/ frei. Sie wartet bis 6 h und nimmt keine andere Sperre, so blockiert Schritt 6
  #                nicht, der daneben .deploy.lock auf Deskriptor 9 hält.
  exec 8>"$dir/.backup.lock"
  flock -w 21600 8 || die "Sperre $dir/.backup.lock nach 6 h nicht frei"
  backup "$1"
}

# --- Schritt 1
step1_guards() {  # scheitert ein Guard, Exit 2; die Logdatei beginnt vor dem ersten Guard, auch ein abgewiesener Lauf
  #               hat eine
  step=1
  local t kb line f files
  local -a fs
  start_log "$SHA"
  [[ " $DEPLOY_HOSTS " == *" $HOST "* ]] || die "Host $HOST steht nicht in DEPLOY_HOSTS (${DEPLOY_HOSTS:-leer})"
  for t in docker jq flock; do
    command -v "$t" >/dev/null || die "$t fehlt"
  done
  if ((${#HEALTH_URLS[@]})); then
    command -v curl >/dev/null || die "curl fehlt, HEALTH_URLS ist gesetzt"
  fi
  if [[ -z $lock_fd ]]; then exec 9>"$dir/.deploy.lock"; fi
  flock -n 9 || die "läuft schon (Sperre $dir/.deploy.lock)"
  say "Schritt 1: Guards für $SHA (MODE=$MODE${rollback_of:+, Rückweg nach dem Scheitern von $rollback_of})"
  if [[ $MODE == apply ]]; then
    [[ $("$cosign" version 2>/dev/null | sed -n 's/^GitVersion: *//p') == v2.6.5 ]] ||
      die "$cosign ist nicht cosign v2.6.5"
  fi
  if [[ -z $rollback_of && $verb != rollback ]]; then
    kb=$(df -Pk "$dir" | awk 'NR == 2 { print $4 }')
    ((kb >= MIN_FREE_GB * 1048576)) ||
      die "nur $((kb / 1048576)) GB frei auf dem Dateisystem von $dir, MIN_FREE_GB ist $MIN_FREE_GB"
  fi
  if [[ -n $PREV_SHA ]]; then
    (cd "$dir/.releases/$PREV_SHA" && sha256sum -c --quiet MANIFEST.sha256) ||
      die "das laufende Release $PREV_SHA besteht sha256sum -c nicht"
  fi
  if stateful; then
    for f in recipient.asc target; do
      [[ -f $HOME/.config/backup/$f ]] || die "$HOME/.config/backup/$f fehlt, der Stack hat Zustand"
    done
  fi
  # Fremd-Stack-Guard: up übernähme auch einen gestoppten Container des Projekts aus einem anderen Verzeichnis.
  files=$(docker ps -a --filter "label=com.docker.compose.project=$NAME" \
    --format '{{.Label "com.docker.compose.project.config_files"}}')
  while IFS= read -r line; do
    IFS=, read -ra fs <<<"$line"
    for f in "${fs[@]}"; do
      if [[ $f != "$dir"/* ]] && ! grep -qxF -- "$f" "$dir/.releases/legacy/config_files" 2>/dev/null; then
        die "Fremd-Stack: Projekt $NAME hat einen Container aus $f, außerhalb von $dir"
      fi
    done
  done <<<"$files"
}

# --- Schritt 2
step2_bundle() {  # Bundle nach Signatur und Manifest als .releases/<sha>, dann exec in dessen deploy.sh
  step=2
  local img d c rc=0 tmp=$dir/.releases/$SHA.tmp
  if [[ -d $REL ]]; then
    say "Schritt 2: Release $SHA liegt schon vor und wird nach sha256sum -c weiter genutzt"
    (cd "$REL" && sha256sum -c --quiet MANIFEST.sha256) || die "das vorhandene Release $SHA besteht sha256sum -c nicht"
  else
    registry_read
    img=$REGISTRY/$PROJECT/deploy:$SHA
    say "Schritt 2: Bundle $img"
    d=$(verified_digest "$img" "$SHA")
    if [[ -e $tmp ]]; then
      chmod -R u+w "$tmp"
      rm -rf "$tmp"
    fi
    docker pull "$img@$d"
    c=$(docker create "$img@$d" /none)
    mkdir -p "$tmp"
    docker cp "$c:/bundle/." "$tmp/" || rc=$?
    docker rm "$c" >/dev/null
    ((rc == 0)) || die "docker cp aus $img@$d gescheitert"
    (cd "$tmp" && sha256sum -c --quiet MANIFEST.sha256) || die "das Bundle $SHA besteht sha256sum -c nicht"
    chmod -R a-w "$tmp"
    mv "$tmp" "$REL"
    docker rmi "$img@$d" >/dev/null || say "Warnung: das Bundle-Image $img@$d bleibt liegen"
  fi
  export CONVENTION_LOCK_FD=9 CONVENTION_LOG="$log"
  exec "$REL/deploy/deploy.sh" --apply "$SHA"
}

# --- Schritt 3
empty_value() {  # <wert>: leer ohne ein CR am Ende und ohne Leerzeichen und Tabs an beiden Rändern; "" und '' sind
  #              leer, auch mit Text dahinter (Compose liest hinter dem schließenden Zeichen nichts, etwa
  #              "" # Kommentar)
  local v=${1%$'\r'}
  v=${v#"${v%%[![:blank:]]*}"}
  v=${v%"${v##*[![:blank:]]}"}
  [[ -z $v || $v == '""'* || $v == "''"* ]]
}

env_literal() {  # <wert>: Compose liest den Wert so, wie er dasteht: ein $ nur als $$ oder in einfachen
  #              Anführungszeichen am Anfang, ein Anführungszeichen am Anfang nur mit seinem Gegenstück in der Zeile.
  #              Ein \ vor einem Zeichen in Anführungszeichen schließt sie nicht (wie bei Compose); ein \ vor einem $
  #              ist ein Befund, denn in "…" macht Compose aus \$ ein $$.
  local v=${1%$'\r'} t
  v=${v#"${v%%[![:blank:]]*}"}
  if [[ $v == [\"\']* ]]; then
    t=${v:1}
    t=${t//\\?/__}
    [[ $t == *"${v:0:1}"* ]] || return 1
    if [[ $v == \'* ]]; then
      t=${t%%\'*}
      v=${v:${#t}+2}
    fi
  fi
  [[ $v != *'\$'* ]] || return 1
  v=${v//\$\$/}
  [[ $v != *\$* ]]
}

step3_env_gate() {  # je Sample des Release, das für diesen Host gilt: Datei in .envs/ mit Modus und Namen (R7 bis R10),
  #                 in einer *.env dazu jede Zeile NAME=wert so, wie Compose sie liest (env_literal)
  step=3
  say "Schritt 3: Env-Gate"
  [[ -d $REL ]] || die "kein Release $REL"
  local s base t hosts mode line name v k samples=0 checked=0 opt
  local -a bad=()
  for s in "$REL"/.envs/*.sample; do
    samples=$((samples + 1))
    base=${s##*/}
    base=${base%.sample}
    t=$dir/.envs/$base
    if [[ $base == *.json ]]; then
      hosts=$(jq -r 'first((._comment // "") | split("\n")[] | select(startswith("# hosts:"))) // ""' "$s")
    else
      hosts=$(grep -m 1 '^# hosts:' "$s" || true)
    fi
    if [[ -n $hosts && " ${hosts#'# hosts:'} " != *" $HOST "* ]]; then continue; fi
    checked=$((checked + 1))
    if [[ ! -f $t ]]; then
      bad+=(".envs/$base fehlt")
      continue
    fi
    mode=$(stat -c %a "$t")
    if [[ $mode != 600 && ($base == *.env || $mode != 644) ]]; then bad+=(".envs/$base hat Modus $mode"); fi
    if [[ $base == *.json ]]; then
      if ! k=$(jq -nr '[inputs | keys] | .[0] - .[1] - ["_comment"] | .[]' "$s" "$t" 2>/dev/null); then
        bad+=(".envs/$base ist kein JSON-Objekt wie sein Sample")
        continue
      fi
      while IFS= read -r name; do
        if [[ -n $name ]]; then bad+=(".envs/$base: $name fehlt"); fi
      done <<<"$k"
    elif [[ $base == *.env ]]; then
      opt=0
      while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == '# optional' ]]; then opt=1; fi
        [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
        name=${BASH_REMATCH[1]}
        if ((opt)); then
          opt=0
        elif ! v=$(env_value "$t" "$name"); then
          bad+=(".envs/$base: $name fehlt")
        elif [[ $name != IMAGE_TAG && $name != COMPOSE_PROFILES && " ${STACK_VARS[*]} " != *" $name "* ]] &&
          empty_value "$v"; then
          bad+=(".envs/$base: $name ist leer")
        fi
      done <"$s"
      while IFS= read -r line || [[ -n $line ]]; do  # jede Zeile NAME=wert der Datei des Hosts
        [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        name=${BASH_REMATCH[1]}
        if ! env_literal "${BASH_REMATCH[2]}"; then
          bad+=(".envs/$base: $name: Compose liest den Wert anders, als er dasteht (\$ oder Anführungszeichen)")
        fi
      done <"$t"
    fi
  done
  if ((samples && !checked)); then bad+=("kein Sample des Release gilt für $HOST, null Dateien geprüft"); fi
  if ((${#bad[@]})); then
    printf 'deploy.sh: Env-Gate: %s\n' "${bad[@]}" >&2
    die "Env-Gate: ${#bad[@]} Befund(e); Werte stehen nie in der Ausgabe"
  fi
}

# --- Schritt 4
step4_config() {  # es zählt nur der Exit-Code von Compose, eine Warnung wie "is not set" nicht; seine Meldungen gehen
  #               nur ohne Werte weiter (compose_err)
  step=4
  say "Schritt 4: Config"
  stack_vars_load
  compose_rel --profile '*' config --quiet
}

# --- Schritt 5
step5_images() {  # jedes Image vor jeder Änderung (R27, R39); unter apply die Liste nach images_new, das Schritt 8 als
  #               .releases/<sha>.images übernimmt: bis dahin bleibt die Liste des laufenden Release, wie sie ist
  step=5
  say "Schritt 5: Images"
  registry_read
  local refs ref tag repo d n ok
  local -a lines=()
  refs=$(compose_rel --profile '*' config --images | sort -u)
  while IFS= read -r ref; do
    case $ref in
      '') ;;
      "$REGISTRY/$PROJECT/"*)
        [[ ${ref#"$REGISTRY/$PROJECT/"} =~ ^[a-z0-9][a-z0-9._-]*:([0-9a-f]{40})$ ]] ||
          die "eigenes Image $ref: erlaubt ist nur ein Tag mit 40 Hex-Zeichen in Kleinbuchstaben"
        tag=${BASH_REMATCH[1]} ok=0
        if [[ $tag == "$SHA" ]]; then ok=1; fi
        for n in "${STACK_VARS[@]}"; do
          if [[ -v $n && ${!n} == "$tag" ]]; then ok=1; fi
        done
        ((ok)) || die "eigenes Image $ref: der Tag ist weder $SHA noch der Wert eines STACK_VARS-Namens"
        d=$(own_image "$ref" "$tag")
        lines+=("$ref $d")
        ;;
      "$REGISTRY/mirror/"*)
        [[ $ref =~ ^(.+):([^:/@]+)@sha256:([0-9a-f]{64})$ ]] ||
          die "Mirror-Image $ref: erlaubt ist nur <repo>:<tag>@sha256:<digest>"
        repo=${BASH_REMATCH[1]} tag=${BASH_REMATCH[2]} d=${BASH_REMATCH[3]}
        if [[ $MODE == apply ]]; then
          docker pull "$ref"
        else
          docker image inspect "$ref" >/dev/null 2>&1 || die "$ref liegt nicht lokal; ohne Registry wird nichts gezogen"
        fi
        docker tag "$ref" "$repo:$tag--${d:0:12}"
        lines+=("$ref")
        ;;
      *) die "Image $ref ist weder eigenes ($REGISTRY/$PROJECT/…) noch Mirror-Image ($REGISTRY/mirror/…)" ;;
    esac
  done <<<"$refs"
  if [[ $MODE == apply ]]; then
    images_new=$(mktemp "$dir/.releases/$SHA.images.XXXXXX")
    if ((${#lines[@]})); then printf '%s\n' "${lines[@]}" >"$images_new"; fi
  fi
}

# --- Schritt 6
backup_running() {  # <label>: Schritt 6, aus einer Subshell gerufen, nach der stack.sh des laufenden Release
  #                  (BACKUP_*, stack_backup), mit MODE=backup, SHA und REL des laufenden Release und leerem PREV_SHA
  local BACKUP_PG=() BACKUP_MARIADB=() BACKUP_PATHS=()
  unset -f stack_backup
  # shellcheck source=/dev/null  # die stack.sh des laufenden Release: nur Zuweisungen mit Literalen und Funktionen
  source "$dir/.releases/$PREV_SHA/deploy/stack.sh"
  if ! stateful; then
    say "Schritt 6: Stack ohne Zustand"
    return 0
  fi
  say "Schritt 6: Backup $1 des laufenden Release $PREV_SHA"
  local MODE=backup SHA=$PREV_SHA REL=$dir/.releases/$PREV_SHA PREV_SHA=''
  backup_locked "$1"
}

step6_backup() {  # läuft ein Release und hat es Zustand: Sicherung pre-<sha> des laufenden Release, nur lokal, nach
  #               dessen stack.sh; pre_archive nennt sie für Schritt 10, nur ein Archiv, das dieser Lauf anlegte, nie
  #               ein älteres pre-<sha>-Archiv eines früheren Versuchs
  step=6
  local label=pre-$SHA a
  local -A old=()
  if [[ -n $rollback_of ]]; then
    say "Schritt 6: entfällt im Rückweg"
  elif [[ ! -L $dir/deploy ]]; then
    say "Schritt 6: kein laufendes Release, es zählt das Backup aus dem Runbook"
  else
    for a in "$dir/backups/$label"-*.tar.gpg; do old[$a]=1; done
    (backup_running "$label")
    for a in "$dir/backups/$label"-*.tar.gpg; do
      if [[ ! -v old[$a] ]]; then pre_archive=$a; fi
    done
  fi
}

# --- Schritt 7
step7_pre_up() {  # stack_pre_up unter apply; unter local nur, wenn .releases/<sha>.vars fehlt (Notweg, erste
  #               Anwendung); unter --rollback nie, dort muss stattdessen die .vars des Ziels da sein
  step=7
  local n e
  local -a kv=()
  if [[ $MODE == rollback ]]; then
    [[ -f $dir/.releases/$SHA.vars ]] || die "--rollback: .releases/$SHA.vars des Ziels fehlt"
  elif [[ $MODE == apply || ! -f $dir/.releases/$SHA.vars ]] && declare -F stack_pre_up >/dev/null; then
    say "Schritt 7: stack_pre_up"
    mapfile -d '' -t kv < <(hook pre_up_vars 3>&1 >&2)
    wait $!
    if ((${#STACK_VARS[@]} && !${#kv[@]})); then
      die "stack_pre_up endete per exit, so liest deploy.sh die STACK_VARS nicht; im Hook return statt exit"
    fi
    for n in "${STACK_VARS[@]}"; do unset "$n"; done
    for e in "${kv[@]}"; do
      if [[ -z $e ]]; then continue; fi
      plain_value "${e%%=*}" "${e#*=}"
      printf -v "${e%%=*}" '%s' "${e#*=}"
    done
  fi
}

# --- Schritt 8
relink() {  # <pfad> <ziel>: Symlink <pfad> im Deploy-Verzeichnis atomar auf <ziel> (temporärer Link, dann rename, nie
  #          ein Moment ohne Link); einen Pfad, der kein Symlink ist, überschreibt deploy.sh nie
  local p=$dir/$1
  [[ -L $p || ! -e $p ]] || die "$1 ist kein Symlink und bleibt, wie er ist; deploy.sh überschreibt ihn nicht"
  mkdir -p "$(dirname -- "$p")"
  ln -sfn "$2" "$p.new-$$"
  mv -T "$p.new-$$" "$p"
}

changed_binds() {  # rebind: die Services, die eine Datei oder ein Verzeichnis des Bundles binden, deren Inhalt sich
  #                laut MANIFEST.sha256 gegenüber dem Release geändert hat, dessen Dateien die Container binden (im
  #                Rückweg-Aufruf das gescheiterte). Binds aus config --format json --no-env-resolution, ohne die
  #                Option aus config --format json, nur in der Pipe nach jq, das nur Service-Namen ausgibt. Auch eine
  #                Datei-Config (configs: mit file:) bindet Compose ohne Swarm, und ihr Inhalt zählt nicht zum Hash.
  local old=${rollback_of:-$PREV_SHA} ch out
  rebind=()
  if [[ -z $old || $old == "$SHA" ]]; then return 0; fi
  ch=$(sort "$dir/.releases/$old/MANIFEST.sha256" "$REL/MANIFEST.sha256" | uniq -u | sed 's/^[0-9a-f]*  \.\///')
  if [[ -z $ch ]]; then return 0; fi
  out=$({ compose_dep config --format json --no-env-resolution 2>/dev/null || compose_dep config --format json; } |
    jq -r --arg d "$dir/" --arg ch "$ch" '. as $root | ($ch | split("\n") | map(select(length > 0) | $d + .)) as $c
      | .services | to_entries[] | [(.value.volumes[]? | select(.type == "bind") | .source),
        (.value.configs[]? | $root.configs[.source].file // empty)] as $s
      | select(any($c[]; . as $f | any($s[]; . as $b | $f == $b or ($f | startswith($b + "/"))))) | .key')
  if [[ -n $out ]]; then mapfile -t rebind <<<"$out"; fi
}

recreate() {  # <svc>…: up --force-recreate --no-deps für die unter ihnen, die rebind nennt; über den Symlink bleibt der
  #            Bind-Pfad gleich, Compose erstellte sie sonst nicht neu
  local s
  local -a r=()
  for s in "$@"; do
    if among "$s" "${rebind[@]}"; then r+=("$s"); fi
  done
  if ((${#r[@]})); then compose_dep up -d --force-recreate --no-deps --pull never "${r[@]}"; fi
}

retag() {  # Schritt 8: die eigenen Tags, die own_image vor Schritt 8 nicht umhängen durfte, auf den Digest des Ziels
  local f=${images_new:-$dir/.releases/$SHA.images} ref d p
  if [[ ! -f $f ]]; then return 0; fi
  while read -r ref d; do
    p=$(recorded "$dir/.releases/$PREV_SHA.images" "$ref")
    if [[ -n $d && -n $p && $p != "$d" ]]; then docker tag "$ref@$d" "$ref" >&2; fi
  done <"$f"
}

step8_switch() {  # sichert zuerst, was Schritt 10 zurücksetzt (compose.env byte-gleich, die Symlinks, bei der laufenden
  #               sha auch ihre .vars und .images); ab dem trap führen jeder Fehler und INT, TERM, HUP über finish
  #               nach Schritt 10
  local p up
  local -a extra
  read -ra extra <<<"$BUNDLE_EXTRA"
  links=(deploy "${extra[@]%/}")
  saved_link=()
  for p in "${links[@]}"; do saved_link+=("$(readlink "$dir/$p" || true)"); done
  saved_env=$(cat "$dir/.envs/compose.env"; echo .)
  if [[ $SHA == "$PREV_SHA" ]]; then
    saved_vars=$(cat "$dir/.releases/$SHA.vars" 2>/dev/null && echo .) || saved_vars=''
    saved_images=$(cat "$dir/.releases/$SHA.images" 2>/dev/null && echo .) || saved_images=''
  fi
  step=8
  trap 'say "Signal empfangen, es folgt Schritt 10"; exit 1' INT TERM HUP
  switch_utc=$(date -u +%Y%m%dT%H%M%SZ)
  say "Schritt 8: Umschalten auf $SHA (MODE=$MODE)"
  if [[ -d $dir/.releases/legacy && ! -L $dir/deploy && -f $dir/.releases/legacy/stop.sh ]]; then
    say "Schritt 8: .releases/legacy/stop.sh"
    "$dir/.releases/legacy/stop.sh" 8>&- 9>&-
  fi
  retag
  if [[ -n $images_new ]]; then
    mv "$images_new" "$dir/.releases/$SHA.images"
    images_new=''
  fi
  env_write
  relink deploy ".releases/$SHA/deploy"
  for p in "${links[@]:1}"; do
    up=${p//[!\/]/}
    relink "$p" "${up//\//../}.releases/$SHA/$p"
  done
  hook stack_switch
  split_services
  if ((${#gated[@]})); then
    compose_dep up -d --remove-orphans --pull never "${gated[@]}"
  else
    say "Schritt 8: außer NO_GATE kein Service, das erste up entfällt"
  fi
  changed_binds
  recreate "${gated[@]}"
}

# --- Schritt 9
split_services() {  # gated und nogate aus config --services mit den Profilen der compose.env des Hosts, nie mit
  #                  --profile '*' (Compose startet einen genannten Service auch in einem inaktiven Profil); auch für
  #                  Schritt 8 und --status
  local all s
  all=$(compose_dep config --services)
  gated=() nogate=()
  while IFS= read -r s; do
    if [[ -z $s ]]; then continue; fi
    if among "$s" "${NO_GATE[@]}"; then nogate+=("$s"); else gated+=("$s"); fi
  done <<<"$all"
}

find_containers() {  # <svc>…: cid[<svc>] ist der Container, den up für den Service erstellt hat (Label
  #                  com.docker.compose.oneoff False), nie ein Rest von compose run; scheitert ps für einen Service
  #                  oder docker inspect für einen Container, sucht es die übrigen und endet mit 1, auch wo errexit
  #                  nicht gilt. Ein Container, den docker ps -a nach dem gescheiterten inspect nicht mehr kennt, endete
  #                  dazwischen (etwa compose run --rm) und zählt nicht.
  local s ids id o g rc=0 fmt='{{index .Config.Labels "com.docker.compose.oneoff"}}'
  cid=()
  for s in "$@"; do
    ids=$(compose_dep ps --all -q "$s") || rc=1
    while IFS= read -r id; do
      if [[ -z $id ]]; then continue; fi
      if ! o=$(docker inspect --format "$fmt" "$id"); then
        if g=$(docker ps -aq --no-trunc --filter "id=$id") && [[ -z $g ]]; then continue; fi
        rc=1
      fi
      if [[ $o == False ]]; then cid[$s]=$id; fi
    done <<<"$ids"
  done
  return "$rc"
}

describe() {  # "restarting/1/always/starting" → "restarting, exit code 1, health starting"
  local run code health
  IFS=/ read -r run code _ health <<<"$1"
  case $run in
    restarting | exited | dead) ;;
    *) code='' ;;
  esac
  echo "$run${code:+, exit code $code}${health:+, health $health}"
}

judge() {  # <frist> <streng> <svc>…: die Regeln von Schritt 9 für die Container aus find_containers, Laufzustand
  #         zuerst: healthy mit Healthcheck, sonst running mit der Restart-Policy always oder unless-stopped; ein
  #         One-shot (Restart-Policy no, on-failure oder leer) besteht nur beendet mit Exit 0, läuft er noch, wartet
  #         judge weiter (unter --status besteht er); unhealthy, jedes andere exited, dead und restarting sind Fehler.
  #         Alle teilen die Frist, gezählt in Runden zu 5 s ab waited. Streng: ein Fehler oder die Frist bricht ab.
  #         Danach nennt notup, was nicht oben ist.
  local limit=$1 strict=$2 s st fmt='{{.State.Status}}/{{.State.ExitCode}}/{{.HostConfig.RestartPolicy.Name}}/'
  fmt+='{{if .State.Health}}{{.State.Health.Status}}{{end}}'
  shift 2
  while :; do
    notup=()
    for s in "$@"; do
      st='kein Container'
      if [[ -n ${cid[$s]:-} ]]; then st=$(docker inspect --format "$fmt" "${cid[$s]}" 2>/dev/null) || st=unbekannt; fi
      case $st in
        exited/0/no/* | exited/0/on-failure/* | exited/0//* | running/*/healthy) continue ;;
        running/*/always/ | running/*/unless-stopped/) continue ;;
        running/*/) if [[ $MODE == status ]]; then continue; fi ;;  # ein One-shot ohne Healthcheck läuft noch
        exited/* | dead/* | restarting/* | */unhealthy)
          if ((strict)); then die "Schritt 9: $s ist nicht oben ($(describe "$st"))"; fi
          ;;
      esac
      notup+=("$s ($(describe "$st"))")
    done
    if ((${#notup[@]} == 0 || waited + 5 >= limit)); then break; fi
    sleep 5
    waited=$((waited + 5))
  done
  if ((strict && ${#notup[@]})); then die "Schritt 9: nach $waited s von $limit s nicht oben: ${notup[*]}"; fi
}

health_urls() {  # <frist> <streng>: jede HEALTH_URLS antwortet mit 2xx, je Versuch höchstens 5 s, alle 5 s neu, in
  #               derselben Frist wie judge, gezählt in Runden zu 5 s: nach einem Versuch schläft es nur den Rest der
  #               Runde (die ganzen Sekunden, die curl nicht brauchte); ohne -L, so bleibt ein 3xx ein Fehler. Nicht
  #               streng: setzt unwell.
  local limit=$1 strict=$2 u code t
  for u in "${HEALTH_URLS[@]}"; do
    while :; do
      t=${EPOCHREALTIME/./}
      code=$(curl -sS -o /dev/null --max-time 5 -w '%{http_code}' "$u") || true
      if [[ $code == 2[0-9][0-9] ]]; then break; fi
      if ((waited + 5 >= limit)); then
        if ((strict)); then die "Schritt 9: $u antwortet nicht mit 2xx (zuletzt ${code:-keine Antwort})"; fi
        say "ungesund: $u antwortet nicht mit 2xx (${code:-keine Antwort})"
        unwell=1
        break
      fi
      t=$((5 - (${EPOCHREALTIME/./} - t) / 1000000))
      if ((t > 5)); then t=5; fi  # höchstens 5 s, auch wenn die Uhr zurückspringt
      if ((t > 0)); then sleep "$t"; fi
      waited=$((waited + 5))
    done
  done
}

step9_wait() {  # die Services außer NO_GATE in WAIT_SECONDS, dann HEALTH_URLS in derselben Frist, dann stack_health;
  #             danach die NO_GATE-Services aktiver Profile, 120 s abgewartet, nur mit Warnung: auch ein gescheitertes
  #             up, Neuerstellen oder Lesen ihrer Container ist nur eine Warnung, nie ein Rückweg
  step=9
  local s
  say "Schritt 9: Warten auf ${gated[*]:-keinen Service} (WAIT_SECONDS=$WAIT_SECONDS)"
  waited=0
  find_containers "${gated[@]}"
  judge "$WAIT_SECONDS" 1 "${gated[@]}"
  health_urls "$WAIT_SECONDS" 1
  hook stack_health
  if ((${#nogate[@]})); then
    say "Schritt 9: NO_GATE ${nogate[*]}, nur mit Warnung"
    compose_dep up -d --pull never "${nogate[@]}" || say "Warnung: Schritt 9: up für NO_GATE ${nogate[*]} gescheitert"
    recreate "${nogate[@]}" || say "Warnung: Schritt 9: Neuerstellen von NO_GATE ${nogate[*]} gescheitert"
    waited=0
    find_containers "${nogate[@]}" || say "Warnung: Schritt 9: die Container von NO_GATE ${nogate[*]} sind nicht lesbar"
    judge 120 0 "${nogate[@]}"
    for s in "${notup[@]}"; do
      say "Warnung: NO_GATE-Service $s ist nach 120 s nicht oben; seine letzten Logzeilen:"
      compose_dep logs --tail 50 --no-color "${s%% *}" || true
    done
  fi
}

# --- Schritt 10
restore_file() {  # <datei> <gesichert>: der Inhalt vor Schritt 8 (mit . am Ende) atomar zurück; leer: die Datei fehlte
  local tmp
  if [[ -z $2 ]]; then
    rm -f "$1"
    return 0
  fi
  tmp=$(mktemp "$1.XXXXXX")
  printf '%s' "${2%.}" >"$tmp"
  mv "$tmp" "$1"
}

restore_switch() {  # compose.env byte-gleich und die Symlinks wie vor Schritt 8, bei der laufenden sha auch ihre .vars
  #                 und .images, damit der Rollback-Aufruf sie so liest, wie sie liefen; ein Symlink, den Schritt 8 neu
  #                 anlegte, geht wieder, ein Pfad, der kein Symlink ist, bleibt
  local tmp i p
  tmp=$(mktemp "$dir/.envs/.compose.env.XXXXXX")
  printf '%s' "${saved_env%.}" >"$tmp"
  mv "$tmp" "$dir/.envs/compose.env"
  if [[ $SHA == "$PREV_SHA" ]]; then
    restore_file "$dir/.releases/$SHA.vars" "$saved_vars"
    restore_file "$dir/.releases/$SHA.images" "$saved_images"
  fi
  if [[ -n $images_new ]]; then rm -f "$images_new"; fi
  for i in "${!links[@]}"; do
    p=$dir/${links[i]}
    if [[ -n ${saved_link[i]} ]]; then
      relink "${links[i]}" "${saved_link[i]}"
    elif [[ -L $p ]]; then
      rm "$p"
    fi
  done
}

restore_hint() {  # DB-Daten spielt deploy.sh nie zurück (R42): es nennt das Archiv pre-<sha> dieses Laufs und die
  #               Befehle aus dem Abschnitt Daten-Restore, je BACKUP_PG- und je BACKUP_MARIADB-Eintrag eine Zeile. Mit
  #               Archiv gelten die Einträge der stack.sh, nach der Schritt 6 es schrieb (das laufende Release, das der
  #               Rückweg wieder anwendet); läuft in der Subshell von back_restore.
  local a='backups/<label>-<utc>.tar.gpg' e svc db role u d f
  if [[ -n $pre_archive ]]; then
    local BACKUP_PG=() BACKUP_MARIADB=() BACKUP_PATHS=()
    # shellcheck source=/dev/null  # die stack.sh des laufenden Release wie in Schritt 6 (backup_running)
    source "$dir/.releases/$PREV_SHA/deploy/stack.sh"
    a=${pre_archive#"$dir/"}
    say "Archiv dieses Laufs vor dem Umschalten: $a"
  elif ! stateful; then
    return 0
  else
    say "dieser Lauf hat kein Archiv pre-$SHA angelegt"
  fi
  say "DB-Daten spielt deploy.sh nie zurück. Daten-Restore von Hand (Betreiber), als Skript mit bash <datei>:"
  cat >&2 <<EOF
set -euo pipefail
cd $dir; T=\$(mktemp -d "\$PWD/.restore.XXXXXX"); trap 'rm -rf "\$T"' EXIT; A=$a
gpg -d "\$A" | tar -x -C "\$T"
(cd "\$T" && sha256sum -c --quiet MANIFEST.sha256)
deploy/deploy.sh --compose stop <writer>      # <writer>: siehe CLAUDE.md des Repos
EOF
  for e in "${BACKUP_PG[@]}"; do  # je Feld der Ersatz, den backup_archive nimmt; ohne db liest die Zeile den Namen
    #                               der Datei wie backup_archive aus POSTGRES_DB im Container
    IFS=: read -r svc db role <<<"$e"
    u="\"\$POSTGRES_USER\"" d="\"\$POSTGRES_DB\""
    f="$svc-\"\$(deploy/deploy.sh --compose exec -T $svc sh -c 'printf %s \"\$POSTGRES_DB\"' </dev/null)\""
    if [[ -n $role ]]; then u=$role; fi
    if [[ -n $db ]]; then d=$db f=$svc-$db; fi
    printf '%s\n' "deploy/deploy.sh --compose exec -T $svc sh -c \\" \
      "  'exec pg_restore -U $u -d $d --clean --if-exists --exit-on-error' < \"\$T\"/db/$f.dump" >&2
  done
  for svc in "${BACKUP_MARIADB[@]}"; do
    printf '%s\n' "gunzip -c \"\$T/mariadb/$svc.sql.gz\" | deploy/deploy.sh --compose exec -T $svc sh -c \\" \
      "  'MYSQL_PWD=\"\${MARIADB_ROOT_PASSWORD:-\$MYSQL_ROOT_PASSWORD}\" exec mariadb -uroot'" >&2
  done
  echo "deploy/deploy.sh <laufende sha>               # startet die gestoppten Writer wieder" >&2
}

back_restore() {  # vor dem Rückweg: letzte 100 Logzeilen des Projekts, compose.env und Symlinks zurück, Restore-Befehle
  compose_dep logs --tail 100 --no-color || say "Warnung: die Logzeilen des Projekts sind nicht lesbar"
  restore_switch
  restore_hint
}

step10_back() {  # Fehler in 8 oder 9, auch INT, TERM, HUP. Läuft im EXIT-trap, ignoriert weitere Signale (auch im
  #               Rollback-Aufruf, der sie erbt) und prüft jeden Schritt selbst: was scheitert, ist Exit 3 (Alarm).
  #               Rückweg: das vorher aktive Release per exec, sonst .releases/legacy/rollback.sh, sonst neue Services
  #               stoppen (Erstinstallation, Volumes bleiben). Gelungen ist Exit 1. Im Rollback-Aufruf und unter
  #               --rollback folgt kein weiterer Rückweg.
  local from=$step t rc
  step=10
  trap '' INT TERM HUP
  set +e
  say "Schritt 10: Rückweg nach dem Fehler ${step_names[from]}"
  (set -e; back_restore)
  rc=$?
  if ((rc)); then
    say "Alarm: compose.env und Symlinks ließen sich nicht zurücksetzen; es folgt kein weiterer Rückweg"
    exit 3
  fi
  if [[ -n $rollback_of || $MODE == rollback ]]; then
    say "Alarm: Fehler ${step_names[from]} von $SHA; compose.env und Symlinks stehen wieder wie vor Schritt 8," \
      "es folgt kein weiterer Rückweg"
    exit 3
  fi
  if [[ -n $PREV_SHA ]]; then
    say "Schritt 10: zurück auf das vorher aktive Release $PREV_SHA (--apply --local)"
    export CONVENTION_LOCK_FD=9 CONVENTION_LOG="$log" CONVENTION_ROLLBACK_OF="$SHA"
    shopt -s execfail
    exec "$dir/.releases/$PREV_SHA/deploy/deploy.sh" --apply "$PREV_SHA" --local
    say "Alarm: exec in das deploy.sh von $PREV_SHA gescheitert"
    exit 3
  fi
  if [[ -d $dir/.releases/legacy ]]; then
    say "Schritt 10: zurück auf Legacy über .releases/legacy/rollback.sh"
    t=$(date -u +%Y%m%dT%H%M%SZ)
    if "$dir/.releases/legacy/rollback.sh" 8>&- 9>&- &&
      printf '%s legacy rollback %s\n' "$t" "$SHA" >>"$dir/logs/releases.log"
    then
      exit 1
    fi
    say "Alarm: der Rückweg über .releases/legacy/rollback.sh ist gescheitert"
    exit 3
  fi
  say "Schritt 10: Erstinstallation ohne vorheriges Release und ohne Legacy: neue Services stoppen, Volumes bleiben"
  if compose_rel stop; then exit 1; fi
  say "Alarm: compose stop der neuen Services ist gescheitert"
  exit 3
}

# --- Schritt 11
part() {  # <teil> <befehl>…: ein Teil von Schritt 11 in einer Subshell mit eigenem errexit; scheitert er, nennt failed
  #        ihn, und die übrigen Teile laufen weiter (#49)
  local rc
  set +e
  (set -e; "${@:2}")
  rc=$?
  set -e
  if ((rc)); then
    say "Fehler: Schritt 11: $1 gescheitert (Exit $rc)"
    failed+=("$1")
  fi
}

cron_converge() {  # R26: der Block zwischen den ganzen Zeilen "# <NAME> begin" und "# <NAME> end" der runner-crontab
  #                wird CRON; ein leeres CRON entfernt ihn, er kommt ans Ende, alle anderen Zeilen bleiben byte-gleich.
  #                Lesen und Schreiben unter der hostweiten Sperre ~/.crontab.lock (Deskriptor 7, bis 60 s), denn alle
  #                Stacks eines Hosts teilen die crontab; die Subshell von part gibt sie am Ende frei. Folgt einer
  #                Zeile "# <NAME> begin" keine Zeile "# <NAME> end", schreibt es nichts und scheitert. Leer ist die
  #                crontab nur, wenn crontab -l scheitert und auf stderr nur "no crontab for <user>" steht; scheitert
  #                es anders, schreibt es nichts und scheitert.
  local b="# $NAME begin" e="# $NAME end" cur none='^no crontab for [^[:space:]]+$'
  exec 7>"$HOME/.crontab.lock"
  flock -w 60 7 || die "Sperre $HOME/.crontab.lock nach 60 s nicht frei"
  cur=$(
    if err=$(LC_ALL=C crontab -l 2>&1 >&3 3>&-); then
      echo .
    elif [[ ! $err =~ $none ]]; then
      printf '%s\n' "$err" >&2
      exit 1
    fi 3>&1
  ) || die "crontab -l ist gescheitert, die crontab ist nicht lesbar; sie bleibt, wie sie ist"
  cur=${cur%.}
  if printf '%s' "$cur" | awk -v b="$b" -v e="$e" '$0 == b { o = 1 } $0 == e { o = 0 } END { exit !o }'; then
    die "in der crontab folgt der Zeile \"$b\" keine Zeile \"$e\"; die crontab bleibt, wie sie ist"
  fi
  {
    if [[ -n $cur ]]; then
      printf '%s' "$cur" | awk -v b="$b" -v e="$e" '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }'
    fi
    if ((${#CRON[@]})); then printf '%s\n' "$b" "${CRON[@]}" "$e"; fi
  } | crontab -
}

release_line() {  # <art>: je Umschalten eine Zeile in logs/releases.log, mit der Zeit des Beginns von Schritt 8
  printf '%s %s %s%s\n' "$switch_utc" "$SHA" "$1" "${rollback_of:+ $rollback_of}" >>"$dir/logs/releases.log"
}

recent() {  # <stackverzeichnis>: die letzten drei verschiedenen Release-shas aus seinem logs/releases.log, neueste
  #          zuerst
  if [[ -f $1/logs/releases.log ]]; then
    tac "$1/logs/releases.log" | awk 'length($2) == 40 && $2 ~ /^[0-9a-f]+$/ && !seen[$2]++ && n++ < 3 { print $2 }'
  fi
}

retain_images() {  # R27: eigene Tags (40 hex) außer denen der .images von aktuell, vorherig und +1; Mirror-Tags
  #                (<tag>--<digest12>) außer denen der letzten drei .images jedes Stacks auf dem Host; alles aus
  #                .releases/legacy/images bleibt; fremde Tags nie; docker rmi ohne -f, eine Ablehnung bleibt stehen
  local s r f ref tag refs
  local -a files=("$dir/.releases/$SHA.images")
  local -A keep=()
  for s in "$HOME"/*/.releases "$HOME"/deploy/*/.releases; do
    s=${s%/.releases}
    files+=("$s/.releases/legacy/images")
    r=$(recent "$s")
    while IFS= read -r f; do
      if [[ -n $f ]]; then files+=("$s/.releases/$f.images"); fi
    done <<<"$r"
  done
  for f in "${files[@]}"; do
    if [[ ! -f $f ]]; then continue; fi
    while read -r ref _ || [[ -n $ref ]]; do
      if [[ -z $ref ]]; then continue; fi
      keep[$ref]=1
      if [[ $ref =~ ^(.+):([^:/@]+)@sha256:([0-9a-f]{12}) ]]; then
        keep[${BASH_REMATCH[1]}:${BASH_REMATCH[2]}--${BASH_REMATCH[3]}]=1
      fi
    done <"$f"
  done
  refs=$(docker image ls --format '{{.Repository}}:{{.Tag}}')
  while IFS= read -r ref; do
    tag=${ref##*:}
    case $ref in
      "$REGISTRY/$PROJECT/"*) [[ $tag =~ ^[0-9a-f]{40}$ ]] || continue ;;
      "$REGISTRY/mirror/"*) [[ $tag =~ --[0-9a-f]{12}$ ]] || continue ;;
      *) continue ;;
    esac
    if [[ -v keep[$ref] ]]; then continue; fi
    if docker rmi "$ref" >/dev/null; then
      say "R27: $ref entfernt"
    else
      say "R27: $ref bleibt (docker rmi lehnt ab)"
    fi
  done <<<"$refs"
}

retain_releases() {  # höchstens 5 .releases/<40 hex> mit ihren .images und .vars, neueste nach releases.log zuerst, nie
  #                  das aktuelle und nie eines, das beim letzten Start eines laufenden Containers aktuell war (letzte
  #                  Zeile von releases.log mit Zeit <= StartedAt; eine legacy-Zeile schützt keines); legacy/ und
  #                  .tmp zählen nicht und bleiben unberührt
  local rl=$dir/logs/releases.log ids starts t r keep=5 d
  local -a order=() all=() logged=()
  local -A prot=([$SHA]=1) seen=()
  ids=$(docker ps -q --filter "label=com.docker.compose.project=$NAME")
  if [[ -n $ids ]]; then
    mapfile -t all <<<"$ids"
    starts=$(docker inspect --format '{{.State.StartedAt}}' "${all[@]}")
    while IFS= read -r t; do
      t=${t//[-:]/}
      t=${t%%.*}
      t=${t%Z}Z
      r=$(awk -v t="$t" '$1 <= t { s = $2 } END { print s }' "$rl")
      if [[ $r =~ ^[0-9a-f]{40}$ ]]; then prot[$r]=1; fi
    done <<<"$starts"
  fi
  r=$(tac "$rl" | awk 'length($2) == 40 && $2 ~ /^[0-9a-f]+$/ { print $2 }')
  mapfile -t logged <<<"$r"
  all=()
  for d in "$dir"/.releases/*/; do
    d=${d%/}
    all+=("${d##*/}")
  done
  for r in "${logged[@]}" "${all[@]}"; do
    if [[ $r =~ ^[0-9a-f]{40}$ && -d $dir/.releases/$r && ! -v seen[$r] ]]; then
      seen[$r]=1
      order+=("$r")
      if [[ -v prot[$r] ]]; then keep=$((keep - 1)); fi
    fi
  done
  for r in "${order[@]}"; do
    if [[ -v prot[$r] ]]; then continue; fi
    if ((keep > 0)); then
      keep=$((keep - 1))
      continue
    fi
    say "Release $r entfernt"
    chmod -R u+w "$dir/.releases/$r"
    rm -rf "$dir/.releases/$r" "$dir/.releases/$r.images" "$dir/.releases/$r.vars"
  done
}

retain_logs() {  # die 20 neuesten logs/deploy-*.log bleiben; jede andere Datei in logs/ bleibt (#31)
  local -a l=("$dir"/logs/deploy-*.log)
  if ((${#l[@]} > 20)); then rm -f -- "${l[@]:0:${#l[@]}-20}"; fi
}

step11_success() {  # stack_post_up, CRON, releases.log und Aufräumen laufen jedes für sich, auch nach einem
  #                  gescheiterten Teil oder einem Signal (es zählt als Teil Signal); dann Exit 4 mit seinem Namen (im
  #                  Rückweg-Aufruf 3). Der Rückweg-Aufruf endet sonst mit Exit 1. Ein Signal merkt sich der trap
  #                  nur: deploy.sh beendet keinen Teil, bash ruft den trap erst nach dem Ende des laufenden Teils.
  local mode=$MODE
  step=11
  failed=()
  trap 'say "Signal empfangen, Schritt 11 läuft zu Ende"; failed+=(Signal)' INT TERM HUP
  if [[ -n $rollback_of ]]; then mode=rollback; fi
  say "Schritt 11: $SHA ist angewendet und gesund"
  part stack_post_up hook stack_post_up
  part CRON cron_converge
  part releases.log release_line "$mode"
  part Aufräumen-Images retain_images
  part Aufräumen-Releases retain_releases
  part Aufräumen-Logs retain_logs
  step=ende
  if ((${#failed[@]})); then
    if [[ -n $rollback_of ]]; then
      say "Alarm: Rückweg auf $SHA angewendet und gesund, aber in Schritt 11 gescheitert: ${failed[*]}"
      exit 3
    fi
    say "angewendet und gesund, in Schritt 11 gescheitert: ${failed[*]}"
    exit 4
  fi
  if [[ -n $rollback_of ]]; then
    say "zurückgerollt: $SHA läuft wieder, $rollback_of ist gescheitert"
    exit 1
  fi
  say "fertig: $SHA ($mode)"
}

# --- --rollback
rollback_verb() {  # MODE=rollback. Ziel: die jüngste sha vor der letzten Zeile des aktiven Release in releases.log, die
  #               nicht die aktive ist und deren .releases/<sha> besteht; dann die Guards ohne sha- und Platzprüfung und
  #               die Schritte 3 bis 5 und 8 bis 11 mit .vars und .images des Ziels, nie stack_pre_up. Läuft das
  #               Skript nicht als .releases/<ziel>/deploy/deploy.sh, übergibt es nach den Guards per exec an dieses
  #               (Sperre und Log wie in Schritt 2), so gilt die stack.sh des Ziels; fehlt es, Exit 2. Ohne solches
  #               Ziel Legacy über .releases/legacy/rollback.sh (Logdatei deploy-<utc>-legacy.log); scheitert es,
  #               Exit 3.
  local t
  local -a back=()
  if [[ -z $PREV_SHA ]]; then die "kein aktives Release (Symlink deploy fehlt); auf ein Release geht es mit --apply"; fi
  if [[ -f $dir/logs/releases.log ]]; then
    t=$(awk -v a="$PREV_SHA" '$2 == a { n = NR } { s[NR] = $2 } END { for (i = n - 1; i > 0; i--) print s[i] }' \
      "$dir/logs/releases.log")
    mapfile -t back <<<"$t"
  fi
  SHA=''
  for t in "${back[@]}"; do
    if [[ $t =~ ^[0-9a-f]{40}$ && $t != "$PREV_SHA" && -d $dir/.releases/$t ]]; then
      SHA=$t
      break
    fi
  done
  if [[ -n $SHA ]]; then
    REL=$dir/.releases/$SHA
    step1_guards
    if [[ $script != "$REL/deploy/deploy.sh" ]]; then
      say "--rollback: weiter mit dem deploy.sh des Ziels, $REL/deploy/deploy.sh"
      export CONVENTION_LOCK_FD=9 CONVENTION_LOG="$log"
      shopt -s execfail
      set +e  # unter errexit beendet ein gescheitertes exec die Shell ohne den EXIT-trap
      exec "$REL/deploy/deploy.sh" --rollback
      die "--rollback: exec in $REL/deploy/deploy.sh gescheitert"
    fi
    step3_env_gate
    step4_config
    step5_images
    step7_pre_up
    step8_switch
    step9_wait
    step11_success
  else
    [[ -f $dir/.releases/legacy/rollback.sh ]] || die "kein vorheriges Release in logs/releases.log und kein Legacy"
    SHA=legacy
    step1_guards
    say "--rollback: Legacy über .releases/legacy/rollback.sh"
    t=$(date -u +%Y%m%dT%H%M%SZ)
    step=10
    "$dir/.releases/legacy/rollback.sh" 8>&- 9>&-
    printf '%s legacy rollback\n' "$t" >>"$dir/logs/releases.log"
    step=ende
    say "zurück auf Legacy"
  fi
}

# --- --status
status_verb() {  # Release, Konventionsversion, Backup-Alter und Revision von deploy:main. Drift (MANIFEST, Config-Hash,
  #               Image-IDs) oder ungesund (ein Durchgang der Regeln von Schritt 9 ohne Warten, jede HEALTH_URLS einmal,
  #               stack_health mit MODE=status) ist Exit 5, ebenso ein gescheiterter Aufruf von Compose oder Docker
  #               (finish nennt ihn). Ohne Symlink deploy Exit 2. Keine Sperre, keine Logdatei. Hooks sehen SHA und REL
  #               des aktiven Release und ein leeres PREV_SHA.
  local drift=0 s t newest='' reg rev out hash ref id want line
  local -a shared=()
  local fmt='{{index .Config.Labels "com.docker.compose.config-hash"}} {{.Config.Image}} {{.Image}}'
  if [[ -z $PREV_SHA ]]; then
    step=ende
    say "kein angewendetes Release (Symlink deploy fehlt)"
    exit 2
  fi
  SHA=$PREV_SHA REL=$dir/.releases/$PREV_SHA PREV_SHA=''
  echo "Release: $SHA"
  echo "Konvention: $(sed -n '2s/^# convention \(v[0-9.]*\) .*/\1/p' "$script")"
  for s in "$dir"/backups/*.tar.gpg; do
    s=${s##*/}
    if [[ $s == pre-* || ! $s =~ ^[a-z0-9][a-z0-9_-]*-([0-9]{8}T[0-9]{6}Z)\.tar\.gpg$ ]]; then continue; fi
    if [[ ${BASH_REMATCH[1]} > $newest ]]; then newest=${BASH_REMATCH[1]}; fi
  done
  if [[ -n $newest ]]; then
    t=$(date -u -d "${newest:0:4}-${newest:4:2}-${newest:6:2} ${newest:9:2}:${newest:11:2}:${newest:13:2}" +%s)
    echo "Backup-Alter: $((($(date -u +%s) - t) / 3600)) h (jüngstes Archiv außer pre-*: $newest)"
  else
    echo "Backup-Alter: kein Archiv außer pre-* in backups/"
  fi
  reg=$(env_value "$dir/.envs/compose.env" REGISTRY) || reg=''
  rev=$("$cosign" verify --key "$dir/.envs/cosign.pub" --insecure-ignore-tlog=true "$reg/$PROJECT/deploy:main" \
    2>/dev/null | jq -r '.[0].optional.revision // empty' 2>/dev/null) || rev=''
  if [[ -z $rev ]]; then
    echo "deploy:main: nicht prüfbar (Registry oder Signatur nicht erreichbar, keine Annotation revision)"
  elif [[ $rev == "$SHA" ]]; then
    echo "deploy:main: Revision $rev, dieses Release"
  else
    echo "deploy:main: trägt eine andere Revision, $rev"
  fi
  if ! (cd "$REL" && sha256sum -c --quiet MANIFEST.sha256) >&2; then
    say "Drift: das Release $SHA besteht sha256sum -c nicht"
    drift=1
  fi
  call='docker compose config --services'  # finish nennt den Aufruf, der scheitert (Exit 5)
  split_services
  call='docker compose ps oder docker inspect'
  find_containers "${gated[@]}" "${nogate[@]}"
  # Einen Service, der einen Namensraum eines anderen teilt (network_mode, ipc oder pid "service:<x>", volumes_from),
  # hasht Compose beim Erstellen mit der Container-ID von <x>: sein Label gleicht config --hash nie und zählt nicht.
  # Das JSON von config kann Werte tragen und geht nur in die Pipe nach jq, das nur Service-Namen ausgibt.
  call='docker compose config --format json'
  out=$({ compose_dep config --format json --no-env-resolution 2>/dev/null || compose_dep config --format json; } |
    jq -r '.services | to_entries[]
      | select(([.value.network_mode, .value.ipc, .value.pid] | any(.[] | strings; startswith("service:")))
          or (.value.volumes_from // [] | any(startswith("container:") | not))) | .key')
  mapfile -t shared <<<"$out"
  for s in "${!cid[@]}"; do
    call="docker inspect für $s"
    out=$(docker inspect --format "$fmt" "${cid[$s]}")
    read -r hash ref id <<<"$out"
    if ! among "$s" "${shared[@]}"; then
      call="docker compose config --hash $s"
      want=$(compose_dep config --hash "$s")
      if [[ $hash != "${want##* }" ]]; then
        say "Drift: $s: das Label com.docker.compose.config-hash weicht von config --hash ab"
        drift=1
      fi
    fi
    line=$(awk -v r="$ref" '$1 == r { print $1 ($2 == "" ? "" : "@" $2); exit }' "$REL.images" 2>/dev/null) || line=''
    want=''
    if [[ -n $line ]]; then want=$(docker image inspect --format '{{.Id}}' "$line" 2>/dev/null) || want=''; fi
    if [[ -z $want || $want != "$id" ]]; then
      say "Drift: $s: die Image-ID weicht von der des Images ab, das .images für $ref aufzeichnet"
      drift=1
    fi
  done
  call=''  # ohne Aufruf von Compose oder Docker gilt in finish der Exit-Code des Fehlers
  waited=0
  judge 0 0 "${gated[@]}"
  if ((${#notup[@]})); then
    say "ungesund: ${notup[*]}"
    unwell=1
  fi
  judge 0 0 "${nogate[@]}"
  if ((${#notup[@]})); then say "Warnung: NO_GATE nicht oben: ${notup[*]}"; fi
  health_urls 0 0
  step=health
  hook stack_health >&2
  step=ende
  if ((drift || unwell)); then
    echo "Status: Drift oder ungesund"
    exit 5
  fi
  echo "Status: gesund, keine Drift"
}

# --- --backup
wipe() {  # <verzeichnis>: Klartext-Temp löschen, auch was darin schreibgeschützt ist; bleibt es, Exit 1 mit dem Pfad
  chmod -R u+w "$1" || true
  rm -rf "$1" || die "Backup: das Klartext-Verzeichnis $1 lässt sich nicht löschen"
}

# shellcheck disable=SC2016  # die Befehle für sh -c expandieren erst im Container, mit dessen Umgebung
backup_archive() (  # <label> <datei>: Klartext nur in .backup-tmp.XXXXXX (0700) im Deploy-Verzeichnis, nie in /tmp;
  #                   verwaiste .backup-tmp.* gehen zuerst. Je BACKUP_PG-Eintrag count(*) je Tabelle in public, dann
  #                   pg_dump -Fc; je BACKUP_MARIADB mariadb-dump als root mit gzip; Dumps per compose exec mit den
  #                   Zugangsdaten des Containers, kein Passwort im argv. Dann BACKUP_PATHS, stack_backup, .envs/ und
  #                   MANIFEST.sha256; tar | gpg nach backups/<datei>.part, dann mv. Eine Subshell, deren trap Klartext
  #                   und .part löscht: Scheitert etwas, entsteht kein Archiv.
  local label=$1 file=$2 part=$dir/backups/$2.part tmp o e svc db role p
  local sql="SELECT tablename, (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM public.%I',"
  sql+=" tablename), false, true, '')))[1]::text FROM pg_tables WHERE schemaname = 'public' ORDER BY 1"
  cd "$dir"
  for o in "$dir"/.backup-tmp.*; do
    wipe "$o"
    say "Backup: verwaistes ${o##*/} entfernt"
  done
  tmp=$(mktemp -d "$dir/.backup-tmp.XXXXXX")
  trap 'trap "" INT TERM HUP; rm -f "$part"; wipe "$tmp"' EXIT
  mkdir "$tmp/db" "$tmp/mariadb" "$tmp/paths" "$tmp/stack"
  for e in "${BACKUP_PG[@]}"; do
    IFS=: read -r svc db role <<<"$e"
    if [[ -z $db ]]; then
      db=$(compose_dep exec -T "$svc" sh -c 'printf "%s" "$POSTGRES_DB"' </dev/null)
      [[ -n $db ]] || die "$svc: POSTGRES_DB ist im Container leer; BACKUP_PG braucht dann service:db:rolle"
    fi
    say "Backup: $svc, Datenbank $db"
    compose_dep exec -T "$svc" sh -c \
      'exec psql -X -q -tA -v ON_ERROR_STOP=1 -U "${1:-$POSTGRES_USER}" -d "${2:-$POSTGRES_DB}" -c "$3"' \
      sh "$role" "$db" "$sql" </dev/null >"$tmp/db/$svc-$db.counts"
    compose_dep exec -T "$svc" sh -c 'exec pg_dump -Fc -U "${1:-$POSTGRES_USER}" -d "${2:-$POSTGRES_DB}"' \
      sh "$role" "$db" </dev/null >"$tmp/db/$svc-$db.dump"
  done
  for svc in "${BACKUP_MARIADB[@]}"; do
    say "Backup: $svc, MariaDB als root"
    compose_dep exec -T "$svc" sh -c \
      'MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" exec mariadb-dump -uroot "$@"' \
      sh --all-databases --single-transaction --routines --triggers --events </dev/null |
      gzip >"$tmp/mariadb/$svc.sql.gz"
  done
  for p in "${BACKUP_PATHS[@]}"; do
    cp -a --parents -- "$p" "$tmp/paths/"
  done
  hook stack_backup "$label" "$tmp/stack"
  cp -a "$dir/.envs" "$tmp/envs"
  cd "$tmp"
  find . -type f ! -path ./MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >MANIFEST.sha256
  mkdir -p "$dir/backups"
  tar -cf - . | gpg --batch --encrypt --recipient-file "$HOME/.config/backup/recipient.asc" >"$part"
  mv "$part" "$dir/backups/$file"
)

newest_first() {  # <name>…: die Namen nach der Archiv-Grammatik, neueste zuerst (Stempel im Namen), je Zeile
  #                "<stempel> <name>"
  local n
  for n in "$@"; do
    if [[ $n =~ ^[a-z0-9][a-z0-9_-]*-([0-9]{8}T[0-9]{6}Z)\.tar\.gpg$ ]]; then echo "${BASH_REMATCH[1]} $n"; fi
  done | sort -r
}

retain_local() {  # backups/: pre-* die 10 neuesten, alle übrigen Labels zusammen die 14 neuesten; nur Archivnamen
  #                zählen, jede andere Datei bleibt
  local list f pre=0 other=0
  local -a names=("$dir"/backups/*)
  list=$(newest_first "${names[@]##*/}")
  while read -r _ f; do
    if [[ -z $f ]]; then continue; fi
    if [[ $f == pre-* ]]; then
      pre=$((pre + 1))
      if ((pre <= 10)); then continue; fi
    else
      other=$((other + 1))
      if ((other <= 14)); then continue; fi
    fi
    rm -f -- "$dir/backups/$f"
    say "Backup: backups/$f entfernt (Retention)"
  done <<<"$list"
}

to_target() {  # <archiv> <zielverzeichnis> <name>: als <name>.part ans Ziel, dann umbenennen; bei
  #             rclone:<remote>:<pfad> per rclone copyto und moveto. Scheitert das, geht <name>.part am Ziel, soweit
  #             das geht, und die Kopie ist gescheitert.
  local r
  if [[ $2 == rclone:* ]]; then
    r=${2#rclone:}
    if ! { rclone copyto "$1" "$r/$3.part" && rclone moveto "$r/$3.part" "$r/$3"; }; then
      rclone deletefile "$r/$3.part" 2>/dev/null || true
      return 1
    fi
  else
    mkdir -p "$2"
    if ! { cp "$1" "$2/$3.part" && mv "$2/$3.part" "$2/$3"; }; then
      rm -f "$2/$3.part"
      return 1
    fi
  fi
}

retain_target() {  # <zielverzeichnis>: die 7 neuesten Archive bleiben, ältere als 14 Tage (Stempel im Namen) fallen;
  #                 nur Archivnamen zählen, Übergangsdateien bleiben; ein Archiv, das ein anderer Lauf schon löschte,
  #                 ist kein Fehler
  local d=$1 cutoff list s f n=0 rest
  local -a names=()
  cutoff=$(date -u -d '14 days ago' +%Y%m%dT%H%M%SZ)
  if [[ $d == rclone:* ]]; then
    list=$(rclone lsf "${d#rclone:}/")
    mapfile -t names <<<"$list"
  else
    names=("$d"/*)
    names=("${names[@]##*/}")
  fi
  list=$(newest_first "${names[@]}")
  while read -r s f; do
    if [[ -z $f ]]; then continue; fi
    n=$((n + 1))
    if ((n <= 7)) || [[ ! $s < $cutoff ]]; then continue; fi
    if [[ $d == rclone:* ]]; then
      if ! rclone deletefile "${d#rclone:}/$f"; then
        rest=$(rclone lsf "${d#rclone:}/")
        if grep -qxF -- "$f" <<<"$rest"; then die "rclone deletefile ${d#rclone:}/$f gescheitert"; fi
      fi
    else
      rm -f -- "$d/$f"
    fi
    say "Backup: $d/$f entfernt (Retention)"
  done <<<"$list"
}

metric_write() {  # backup_<NAME>.prom für den textfile-Collector: node-exporter liest als nobody, also das Verzeichnis
  #                0755, nur angelegt, wenn es fehlt, und die Datei 0644 (mktemp legt 0600 an); kein Label host
  local d=$HOME/.local/share/node-exporter/textfile m=backup_last_success_timestamp_seconds tmp
  if [[ ! -d $d ]]; then install -d -m 0755 "$d"; fi
  tmp=$(mktemp "$d/backup_$NAME.prom.XXXXXX")
  printf '# TYPE %s gauge\n%s{stack="%s"} %s\n' "$m" "$m" "$NAME" "$(date +%s)" >"$tmp"
  chmod 0644 "$tmp"
  mv "$tmp" "$d/backup_$NAME.prom"
}

backup() {  # <label>: das Archiv backups/<label>-<utc>.tar.gpg, dann die Retention in backups/; danach gibt es die
  #          Sperre .backup.lock (Deskriptor 8) frei, Kopie und Retention am Ziel laufen ohne sie. pre-* bleibt lokal,
  #          nur pre-major… kommt zusätzlich nach <target>/_baseline/<NAME>/ (im Ausgang $HOME/backup-outbox mit
  #          <host>- vor dem Namen). Jedes andere Archiv geht nach <target>/<NAME>/<host>/, dann die Metrik, dann dort
  #          die Retention. Ein Fehler ist Exit 1 (finish), in Schritt 6 Exit 2; scheitert nur die Kopie, bleibt das
  #          lokale Archiv, scheitert nur die Retention am Ziel, bleiben Kopie und Metrik.
  local label=$1 file t name
  file=$label-$(date -u +%Y%m%dT%H%M%SZ).tar.gpg
  say "Backup $file${SHA:+ des Release $SHA}"
  backup_archive "$label" "$file"
  say "Backup: backups/$file angelegt"
  retain_local
  exec 8>&-
  if [[ $file == pre-* && $label != pre-major* ]]; then
    say "Backup: $file bleibt lokal"
    return 0
  fi
  t=$(<"$HOME/.config/backup/target")
  [[ $t != *[[:space:]]* && (($t == /* && $t != */) || $t == rclone:?*:*) ]] ||
    die "$HOME/.config/backup/target nennt weder einen absoluten Pfad ohne / am Ende noch rclone:<remote>:<pfad>," \
      "oder enthält Leerraum"
  if [[ $label == pre-major* ]]; then
    name=$file
    if [[ $t == "$HOME/backup-outbox" ]]; then name=$HOST-$file; fi
    to_target "$dir/backups/$file" "$t/_baseline/$NAME" "$name"
    say "Backup: Baseline $t/_baseline/$NAME/$name, keine Metrik"
    return 0
  fi
  to_target "$dir/backups/$file" "$t/$NAME/$HOST" "$file"
  say "Backup: Kopie $t/$NAME/$HOST/$file"
  metric_write
  step=retention
  retain_target "$t/$NAME/$HOST"
}

# --- --selfcheck
# Eingebettet (eine Kopie im Repo kann container-registry nicht lesen): die Ignore-Blöcke und die sha256 von dev.sh
# und build-push.yml, so wie sie in container-registry/convention/ stehen; T-006 hält sie gleich. Die Byte-Vergleiche
# gelten also der Fassung, die dieses deploy.sh mitbringt.
# --- eingebettet: Anfang
canon_sha256_dev=ce96d2d8a30bad3e96ea78d5b0b978be34c3a74128ef981a7ca538e687bdc532
canon_sha256_build_push=dad7152869e35fa9a60ff2e701aba7e3d75bc66b96ff8a366d45f835d685a483
canon_gitignore() {
  cat <<'GITIGNORE_BLOCK'
# convention v1 begin
.env
.env.*
*.env
*.key
*.pem
secrets/
/.envs/*
!/.envs/*.sample
!/.envs/ci.env
/data/
/backups/
/logs/
/.releases/
/.local/
# convention v1 end
GITIGNORE_BLOCK
}
canon_dockerignore() {
  cat <<'DOCKERIGNORE_BLOCK'
# convention v1 begin
.git
.envs/*
!.envs/ci.env
**/.env
**/.env.*
data
# convention v1 end
DOCKERIGNORE_BLOCK
}
# --- eingebettet: Ende

sc_host=hydra.registry.com  # Registry-Host der Mirror- und eigenen Refs außerhalb von Compose (R32)

sc_find() {  # <datei> <regel> [<name>]: ein Befund "<datei>: <regel>[, <name>]"; nie ein Wert
  found+=("$1: $2${3:+, $3}")
}

sc_sha() {  # <datei>: ihre sha256
  local s
  s=$(sha256sum <"$1")
  echo "${s%% *}"
}

sc_starts() {  # <datei> <block-funktion>: die Datei beginnt in Zeile 1 byte-gleich mit dem Block
  local n
  n=$("$2" | wc -l)
  [[ $("$2" | sha256sum) == "$(head -n "$n" "$1" | sha256sum)" ]]
}

sc_need() {  # <datei> <klasse> [<sha256>]: Pflichtdatei der Klasse; mit <sha256> byte-identisch (R3)
  if [[ ! -f $repo/$1 ]]; then
    sc_find "$1" "fehlt (Pflicht für $2)"
  elif [[ -n ${3:-} && $(sc_sha "$repo/$1") != "$3" ]]; then
    sc_find "$1" "nicht byte-identisch mit der Fassung, die dieses deploy.sh mitbringt (R3)"
  fi
}

sc_word() {  # <yaml-wert>: ohne Kommentar am Ende, ohne Anführungszeichen und Leerraum am Ende
  local v=${1%%[[:space:]]#*}
  v=${v//[\"\']/}
  echo "${v%"${v##*[![:space:]]}"}"
}

sc_abs() {  # <pfad relativ zum Repo>: absolut, ohne ./ und / am Ende
  local p=${1#./}
  p=${p#/}
  p=${p%/}
  if [[ -z $p || $p == . ]]; then echo "$repo"; else echo "$repo/$p"; fi
}

sc_legacy() {  # <pfad>: steht in LEGACY_FILES (auch als Verzeichnis); keine Inhaltsprüfung liest ihn
  local e
  for e in "${LEGACY_FILES[@]}"; do
    e=${e#./}
    e=${e%/}
    if [[ -n $e && ($1 == "$e" || $1 == "$e"/*) ]]; then return 0; fi
  done
  return 1
}

sc_is_dockerfile() { [[ ${1##*/} == Dockerfile* && $1 != *.dockerignore && $1 != *.md ]]; }

sc_config() {  # <compose-argument>…: docker compose (nur config) in leerer Umgebung, damit weder Werte der aufrufenden
  #              Shell noch eine .env des Checkouts hineinwirken; stderr verworfen, es kann Werte nennen
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_CONFIG:+"DOCKER_CONFIG=$DOCKER_CONFIG"} docker compose "$@" 2>/dev/null
}

sc_set() {  # <name> <wert>…: setzt die stack.sh-Variable <name> des selfcheck, einen Skalar mit dem ersten Wert
  local -n sc_ref=$1
  # shellcheck disable=SC2034  # Namensreferenz: die Zuweisung setzt die Variable des Aufrufers
  case $1 in
    PROJECT | NAME | DEPLOY_HOSTS | BINFMT) sc_ref=${2:-} ;;
    *) sc_ref=("${@:2}") ;;
  esac
}

sc_stack() {  # deploy/stack.sh in einer leeren Umgebung (env -i bash --noprofile --norc) aus /: was es setzt oder
  #             ausführt, wirkt nicht in dieser Shell und nicht im Checkout. Zurück kommen nur die Werte der Namen,
  #             durch NUL getrennt, je Name zuerst die Anzahl, am Ende ok.
  local -a v=()
  local n i=0
  # shellcheck disable=SC2016  # das Programm expandiert erst in der leeren Shell
  mapfile -d '' -t v < <(cd / && env -i bash --noprofile --norc -c '
    source "$1" >/dev/null 2>&1 </dev/null || exit 1
    for sc_n in PROJECT NAME DEPLOY_HOSTS IMAGES KEEP STACK_VARS LEGACY_FILES BINFMT; do
      declare -n sc_r=$sc_n
      printf "%s\0" "${#sc_r[@]}" "${sc_r[@]}"
      unset -n sc_r
    done
    printf "ok\0"' sc "$repo/deploy/stack.sh")
  if ((${#v[@]} == 0)) || [[ ${v[-1]} != ok ]]; then
    sc_find deploy/stack.sh "lässt sich in einer leeren Umgebung nicht lesen"
    return 0
  fi
  for n in PROJECT NAME DEPLOY_HOSTS IMAGES KEEP STACK_VARS LEGACY_FILES BINFMT; do
    sc_set "$n" "${v[@]:i+1:v[i]}"
    i=$((i + 1 + v[i]))
  done
}

sc_volumes() {  # <datei> <json>: Quellen (relativ zum Repo) und Ziele von Volumes mit einem Pfad namens drive (R1),
  #              die Build-Kontexte für die Pflicht-.dockerignore und die Namen der Services
  local out s
  out=$(jq -r --arg p "$repo/" '[(.services // {}) | to_entries[] | .key as $s | .value.volumes[]?
    | select([(.source // "" | ltrimstr($p)), (.target // "")] | map(split("/") | index("drive") != null) | any)
    | $s] | unique[]' <<<"$2")
  while IFS= read -r s; do
    if [[ -n $s ]]; then sc_find "$1" "Bind mit einem Pfad namens drive (R1)" "$s"; fi
  done <<<"$out"
  out=$(jq -r '(.services // {})[] | .build? | objects | [((.dockerfile // "Dockerfile") as $d
    | (if ($d | startswith("/")) then $d else .context + "/" + $d end) | gsub("/\\./"; "/")), .context,
    ((.additional_contexts // {}) | to_entries[] | "\(.key)=\(.value)")] | join("\t")' <<<"$2")
  while IFS= read -r s; do
    if [[ -n $s ]]; then builds+=("$s"); fi
  done <<<"$out"
  out=$(jq -r '(.services // {}) | keys[]' <<<"$2")
  while IFS= read -r s; do
    if [[ -n $s ]]; then svcs[$s]=1; fi
  done <<<"$out"
}

sc_fails() {  # <datei> <womit>: die interpolierte Auswertung scheitert; fehlt .envs/compose.env.sample, nennt das
  #             schon dessen Pflicht-Befund
  if [[ $envf != /dev/null ]]; then sc_find "$1" "docker compose config scheitert $2"; fi
}

sc_compose() {  # jede Compose-Datei außer LEGACY_FILES und Workflows: deploy/compose.yml mit den Werten aus
  #              .envs/compose.env.sample, roh (jraw, vars) und interpoliert (jdep); compose.dev.yml zusammengeführt
  #              mit deploy/compose.yml (jdev); jede andere für sich ohne Interpolation. Immer --profile '*' und
  #              --no-env-resolution: keine Auswertung liest eine Env-Datei.
  local f j
  local -a a=(--project-directory "$repo" --env-file "$envf" --profile '*') b=()
  if [[ -f $repo/deploy/compose.yml ]]; then b=(-f "$repo/deploy/compose.yml"); fi
  for f in "${content[@]}"; do
    if [[ ${f##*/} != *compose*.y*ml || $f == .github/* ]]; then continue; fi
    case $f in
      deploy/compose.yml)
        if ! jraw=$(sc_config "${a[@]}" "${b[@]}" config --format json --no-env-resolution --no-interpolate) ||
          ! vars=$(sc_config "${a[@]}" "${b[@]}" config --variables --format json); then
          jraw='' vars=''
          sc_find "$f" "docker compose config scheitert"
          continue
        fi
        if ! jdep=$(sc_config "${a[@]}" "${b[@]}" config --format json --no-env-resolution); then
          jdep=''
          sc_fails "$f" "mit den Werten aus .envs/compose.env.sample"
          continue
        fi
        j=$jdep
        ;;
      compose.dev.yml)
        if ! jdev=$(sc_config "${a[@]}" "${b[@]}" -f "$repo/$f" config --format json --no-env-resolution); then
          jdev=''
          sc_fails "$f" "mit deploy/compose.yml und den Werten aus .envs/compose.env.sample"
          continue
        fi
        j=$jdev
        ;;
      *)
        if ! j=$(sc_config --env-file /dev/null --profile '*' -f "$repo/$f" config --format json --no-env-resolution \
          --no-interpolate); then
          sc_find "$f" "docker compose config scheitert"
          continue
        fi
        ;;
    esac
    sc_volumes "$f" "$j"
  done
}

sc_creds() {  # <text>: er enthält eine URL mit Zugangsdaten ://user:pass@, deren Passwort nicht leer und nicht genau
  #             eine Variable ($NAME, ${NAME}) ist
  local s=$1 m p re='://[^/@[:space:]]*:([^/@[:space:]]*)@'
  # shellcheck disable=SC2016  # ein regulärer Ausdruck, keine Expansion
  local var='^\$([A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\})$'
  while [[ $s =~ $re ]]; do
    m=${BASH_REMATCH[0]} p=${BASH_REMATCH[1]}
    if [[ -n $p && ! $p =~ $var ]]; then return 0; fi
    s=${s#*"$m"}
  done
  return 1
}

sc_sample() {  # <.envs/x.sample>: in Env-Samples Werte von Namen nach dem Geheimnis-Muster leer, außer nach
  #              "# not-secret" (Zeile not-secret); in JSON-Samples private_key, client_secret, refresh_token und token
  #              leer ("" oder null; ein Objekt, eine Liste, false oder eine Zahl ist es nicht), in jeder Tiefe (genannt
  #              mit dem Pfad, etwa installed.client_secret); in jedem Sample keine Zugangsdaten ://user:pass@ (R7,
  #              sc_creds); ein leeres JSON-Sample (ohne JSON-Wert) ist kein Objekt
  local f=$repo/$1 line name v k ns=0
  if [[ $1 == *.json.sample ]]; then
    if [[ $(<"$f") != *[![:space:]]* ]] ||
      ! k=$(jq -r 'if type == "object" then . else error("kein Objekt") end | paths as $p
      | select($p[-1] | IN("private_key", "client_secret", "refresh_token", "token"))
      | select(getpath($p) != "" and getpath($p) != null) | $p | map(tostring) | join(".")' "$f" 2>/dev/null); then
      sc_find "$1" "kein JSON-Objekt (R7)"
      return 0
    fi
    while IFS= read -r name; do
      if [[ -n $name ]]; then sc_find "$1" "Wert nicht leer (R7)" "$name"; fi
    done <<<"$k"
  elif [[ $1 == *.env.sample ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line == '# not-secret' ]]; then ns=1; fi
      [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      name=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
      if sc_creds "$v"; then sc_find "$1" "Zugangsdaten in einer URL (://user:pass@)" "$name"; fi
      if [[ $name =~ PASS|SECRET|TOKEN|KEY|PRIVATE|CREDENTIAL|DSN|AUTH ]]; then
        if ((ns)); then
          notsecret+=("$1 $name")
        elif [[ -n $v && $v != '""' && $v != "''" ]]; then
          sc_find "$1" "Wert eines Geheimnis-Namens nicht leer (R7)" "$name"
        fi
      fi
      ns=0
    done <"$f"
    return 0
  fi
  if sc_creds "$(<"$f")"; then sc_find "$1" "Zugangsdaten in einer URL (://user:pass@)"; fi
}

sc_copies() {  # <datei>: die COPY- und ADD-Anweisungen eines Dockerfile als logische Zeilen (mit \ fortgesetzte
  #             verbunden; Kommentarzeilen und in einer Fortsetzung leere Zeilen entfallen vorher, wie bei BuildKit);
  #             die JSON-Form [ … ] ohne Klammern, Kommas und Anführungszeichen wie die Shell-Form
  awk '{ sub(/\r$/, "") }
    /^[[:space:]]*#/ || (cont && /^[[:space:]]*$/) { next }
    cont { buf = buf " " $0 } !cont { buf = $0 }
    { cont = sub(/\\[[:space:]]*$/, "", buf) } cont { next }
    toupper(buf) ~ /^[[:space:]]*(COPY|ADD)[[:space:]]/ {
      if (match(buf, /[[:space:]]\[/)) {
        s = substr(buf, RSTART); gsub(/[][,"\047]/, " ", s); buf = substr(buf, 1, RSTART - 1) s
      }
      print buf
    }' "$1"
}

sc_dockerignore() {  # Pflicht-.dockerignore (#41): überträgt ein COPY oder ADD aus einem Kontext eines Dockerfile ein
  #                  ganzes Verzeichnis mit .git, .envs/ oder data/, braucht der Kontext eine .dockerignore, der
  #                  Hauptkontext stattdessen auch <Dockerfile>.dockerignore. Kontexte: das Verzeichnis des
  #                  Dockerfile, build: der Compose-Dateien und IMAGES mit ihren benannten Kontexten <name>=<pfad>.
  local f b e s c p r from df t
  local -a w n main srcs cs
  local -A named seen
  for e in "${IMAGES[@]}"; do
    IFS='|' read -r _ df _ t <<<"$e"
    b="$(sc_abs "$df")"$'\t'"$(sc_abs "$(dirname -- "$df")")"
    IFS=, read -ra cs <<<"$t"
    for c in "${cs[@]:1}"; do
      if [[ $c == ?*=* && ${c#*=} != docker-image://* ]]; then b+=$'\t'"${c%%=*}=$(sc_abs "${c#*=}")"; fi
    done
    builds+=("$b")
  done
  for f in "${content[@]}"; do
    sc_is_dockerfile "$f" || continue
    main=("$(sc_abs "$(dirname -- "$f")")") named=() seen=()
    for b in "${builds[@]}"; do
      IFS=$'\t' read -ra n <<<"$b"
      [[ ${n[0]} == "$repo/$f" ]] || continue
      main+=("${n[1]}")
      for s in "${n[@]:2}"; do named[${s%%=*}]=${s#*=}; done
    done
    while read -ra w; do
      from='' srcs=()
      for s in "${w[@]:1}"; do
        case $s in
          --from=*) from=${s#--from=} ;;
          --*) ;;
          *) srcs+=("${s//[\"\']/}") ;;
        esac
      done
      if ((${#srcs[@]})); then unset 'srcs[-1]'; fi
      if [[ -z $from ]]; then
        cs=("${main[@]}")
      elif [[ -n ${named[$from]+x} ]]; then
        cs=("${named[$from]}")
      else
        continue
      fi
      for c in "${cs[@]}"; do
        for s in "${srcs[@]}"; do
          if [[ $s == *[\*\?\[\$]* || -n ${seen[$c]+x} ]]; then continue; fi
          s=${s#./}
          s=${s#/}
          s=${s%/}
          p=$c${s:+/$s}
          if [[ $s == . ]]; then p=$c; fi
          if [[ -d $p && (-e $p/.git || -d $p/.envs || -d $p/data) ]]; then
            seen[$c]=1
            if [[ ! -f $c/.dockerignore && (-n $from || ! -f $repo/$f.dockerignore) ]]; then
              r=${c#"$repo"/}
              if [[ $c == "$repo" ]]; then r=.; fi
              sc_find "$f" "COPY oder ADD überträgt $r mit .git, .envs/ oder data/, ohne .dockerignore (R12)"
            fi
          fi
        done
      done
    done < <(sc_copies "$repo/$f")
  done
}

sc_always() {  # in jeder Klasse (R1, R5 bis R12)
  local f p samples=0 cp='^[[:space:]]*(COPY|ADD)[[:space:]](.*[[:space:]])?(\./)?\.envs(/|[[:space:]]|$)'
  local -a ign=() envs=()
  for f in "${tracked[@]}"; do
    if [[ /$f/ == */drive/* ]]; then sc_find "$f" "Pfad namens drive (R1)"; fi
    if [[ $f == .envs/* ]]; then
      envs+=("$f")
      if [[ ! $f =~ ^\.envs/[^/]+\.sample$ && $f != .envs/ci.env ]]; then
        sc_find "$f" "in .envs/ sind nur *.sample und ci.env getrackt (R9)"
      fi
    fi
  done
  for f in "${content[@]}"; do
    if [[ $f =~ ^\.envs/[^/]+\.sample$ ]]; then
      samples=1
      sc_sample "$f"
    elif [[ $f == *.dockerignore ]]; then
      if ! sc_starts "$repo/$f" canon_dockerignore; then
        sc_find "$f" "beginnt nicht mit dem kanonischen Block (R12)"
      fi
    elif [[ ${f##*/} == *compose*.y*ml && $f != .github/* ]]; then
      if grep -q '^[[:space:]]*env_file:' "$repo/$f"; then envs+=("$f"); fi
    elif sc_is_dockerfile "$f"; then
      if sc_copies "$repo/$f" | grep -Ei "$cp" >/dev/null; then envs+=("$f"); fi
    fi
  done
  if ((!samples)); then  # Env- oder Schlüsseldateien gibt es, wenn eine Compose-Datei env_file nennt, unter .envs/
    #                      etwas getrackt ist oder ein Dockerfile aus .envs/ kopiert; dann braucht .envs/ Samples
    for f in "${envs[@]}"; do sc_find "$f" "Env- oder Schlüsseldateien ohne Samples in .envs/ (R7)"; done
  fi
  mapfile -d '' -t ign < <("${git[@]}" ls-files -z -ci --exclude-standard)
  wait $!
  for f in "${ign[@]}"; do sc_find "$f" "getrackt, obwohl .gitignore es ignoriert (R12)"; done
  for p in .envs/a.env a.env x/.env x/cosign.key secrets/a backups/a .releases/a; do
    "${git[@]}" check-ignore -q "$p" || sc_find .gitignore "ignoriert $p nicht (R12)"
  done
  if [[ ! -f $repo/.gitignore ]]; then
    sc_find .gitignore "fehlt (R12)"
  elif ! sc_starts "$repo/.gitignore" canon_gitignore; then
    sc_find .gitignore "beginnt nicht in Zeile 1 mit dem kanonischen Block (R12)"
  fi
  sc_dockerignore
}

sc_hosts() {  # <sample>: es trägt eine Zeile "# hosts:" (ein JSON-Sample im Schlüssel _comment)
  if [[ $1 == *.json.sample ]]; then
    jq -e '(._comment // "") | split("\n") | any(startswith("# hosts:"))' "$repo/$1" >/dev/null 2>&1
  else
    grep -q '^# hosts:' "$repo/$1"
  fi
}

sc_keep() {  # <container_name>: KEEP hat den Eintrag "container_name <name>: <konsument>" mit Konsument (R21)
  local k re='^container_name ([^:]+): *[^[:space:]]'
  for k in "${KEEP[@]}"; do
    if [[ $k =~ $re && ${BASH_REMATCH[1]} == "$1" ]]; then return 0; fi
  done
  return 1
}

sc_deploy() {  # Deploy-Stack, an deploy/compose.yml: Samples für env_file und ${VAR}, kein build:, x-logging, KEEP je
  #             container_name, DB-Ports nur auf 127.0.0.1, environment:-Literale nur als Konstanten (#41), kein dev/
  local f=deploy/compose.yml out p r s
  if [[ -z $jraw ]]; then return 0; fi
  out=$(jq -r '.services[] | .env_file[]? | [.path, (.required != false)] | @tsv' <<<"$jraw")
  while IFS=$'\t' read -r p r; do
    if [[ -z $p ]]; then continue; fi
    p=${p#"$repo"/}
    if [[ $r == false && $p == "\${RENDER_DIR"* ]]; then continue; fi
    if [[ ! -f $repo/$p.sample ]]; then
      sc_find "$f" "env_file ohne Sample (R7)" "$p"
    elif [[ $r == false ]] && ! sc_hosts "$p.sample"; then
      sc_find "$f" "required: false nur unter \${RENDER_DIR} oder mit \"# hosts:\" im Sample" "$p"
    fi
  done <<<"$out"
  if [[ $envf != /dev/null ]]; then
    out=$(jq -r 'keys[]' <<<"$vars")
    while IFS= read -r s; do
      if [[ -n $s ]] && ! grep -q "^$s=" "$envf"; then
        sc_find "$f" "Variable ohne Zeile in .envs/compose.env.sample (R8)" "$s"
      fi
    done <<<"$out"
  fi
  out=$(jq -r '.services | to_entries[] | select(.value.build != null) | .key' <<<"$jraw")
  while IFS= read -r s; do
    if [[ -n $s ]]; then sc_find "$f" "build: im Deploy-Stack (R20)" "$s"; fi
  done <<<"$out"
  if [[ $(jq 'has("x-logging")' <<<"$jraw") != true ]]; then sc_find "$f" "x-logging fehlt (R20)"; fi
  out=$(jq -r '.services[] | .container_name // empty' <<<"$jraw")
  while IFS= read -r s; do
    if [[ -n $s ]] && ! sc_keep "$s"; then sc_find "$f" "container_name ohne KEEP-Eintrag mit Konsument (R21)" "$s"; fi
  done <<<"$out"
  # environment: als Liste (KEY=VAL, ein KEY ohne = hat keinen Wert) wie als Map; IPv6 nur mit :: oder acht Gruppen
  out=$(jq -r --arg sec 'PASS|SECRET|TOKEN|KEY|PRIVATE|CREDENTIAL|DSN|AUTH' '.services[] | .environment // {}
    | (if type == "array" then map(index("=") as $i | if $i == null then {key: ., value: null}
        else {key: .[:$i], value: .[$i + 1:]} end) else to_entries end)[]
    | select(.value != null) | (.value | tostring) as $v | select($v | contains("$") | not)
    | if (.key | test($sec)) then select($v | startswith("/") | not) | "geheim \(.key)"
      elif .key == "TZ" then empty
      elif ($v | test("^[0-9]+([.][0-9]+)?$|^[0-9]{1,3}([.][0-9]{1,3}){3}(:[0-9]+)?$|^\\[[0-9A-Fa-f:.]*\\]"))
        or ($v | test("^(([0-9A-Fa-f]{1,4}:)*[0-9A-Fa-f]{1,4})?::(([0-9A-Fa-f]{1,4}:)*([0-9A-Fa-f]{1,4}"
          + "|[0-9]{1,3}([.][0-9]{1,3}){3}))?$|^[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){7}$"))
        or ($v | test("^[A-Za-z][A-Za-z0-9+.-]*://[^/]"))
      then "wert \(.key)" else empty end' <<<"$jraw")
  while read -r r s; do
    case $r in
      geheim) sc_find "$f" "environment:-Literal unter einem Geheimnis-Namen, nur ein absoluter Pfad (#41)" "$s" ;;
      wert) sc_find "$f" "environment:-Literal ist Adresse, URL oder Zahl, gehört in die Env-Datei (#41)" "$s" ;;
    esac
  done <<<"$out"
  if [[ -z $jdep ]]; then return 0; fi
  out=$(jq -r '.services | to_entries[] | select(.value.image // "" | test("postgres|postgis|mariadb|mysql"))
    | select(any(.value.ports[]?; .host_ip != "127.0.0.1")) | .key' <<<"$jdep")
  while IFS= read -r s; do
    if [[ -n $s ]]; then sc_find "$f" "DB-Port nicht nur auf 127.0.0.1 (R19)" "$s"; fi
  done <<<"$out"
  if [[ $(jq --arg d "$repo/dev" '[.. | strings | select(. == $d or startswith($d + "/"))] | length' <<<"$jdep") != 0 ]]
  then
    sc_find "$f" "verweist auf dev/ (#30)"
  fi
}

sc_dev() {  # Dev-Stack, an der aus Basis und Overlay zusammengeführten Config: restart "no", kein container_name,
  #          kein festes Subnetz, keine feste Adresse (außer in der Sandbox), keine verbotenen Binds (R13); im Overlay
  #          selbst profiles: nur mit !override (außer in der Sandbox)
  local f=compose.dev.yml out line r s nr=0
  if ((!sandbox)); then
    while IFS= read -r line || [[ -n $line ]]; do
      nr=$((nr + 1))
      if [[ $line =~ ^[[:space:]]+profiles: && $line != *'!override'* ]]; then
        sc_find "$f" "profiles: ohne !override (R14)" "Zeile $nr"
      fi
    done <"$repo/$f"
  fi
  if [[ -z $jdev ]]; then return 0; fi
  if ((!sandbox)); then
    out=$(jq -r '[(.services | to_entries[] | select(.value.restart != "no") | "restart \(.key)"),
      (.services | to_entries[] | select(.value.container_name != null) | "container_name \(.key)"),
      (.networks // {} | to_entries[] | select(any(.value.ipam.config[]?; .subnet != null)) | "subnetz \(.key)"),
      (.services | to_entries[] | select(any(.value.networks // {} | .[];
        . != null and (.ipv4_address != null or .ipv6_address != null))) | "adresse \(.key)")] | .[]' <<<"$jdev")
    while read -r r s; do
      case $r in
        restart) sc_find "$f" "restart ist nicht \"no\" (R13)" "$s" ;;
        container_name) sc_find "$f" "container_name ohne !reset (R13)" "$s" ;;
        subnetz) sc_find "$f" "festes Subnetz ohne !reset (R13)" "$s" ;;
        adresse) sc_find "$f" "feste Adresse ohne !reset (R13)" "$s" ;;
      esac
    done <<<"$out"
  fi
  out=$(jq -r --arg e "$repo/.envs" '[.services | to_entries[] | .key as $s | (.value.image // "") as $i
    | .value.volumes[]? | select(.type == "bind") | .source as $b
    | select($b == "/" or $b == $e or ($e | startswith($b + "/")))
    | select((.source == "/" and .read_only == true and ($i | test("node-exporter|cadvisor"))) | not) | $s]
    | unique[]' <<<"$jdev")
  while IFS= read -r s; do
    if [[ -n $s ]]; then sc_find "$f" "verbotener Bind (Quelle ., ./.envs oder ein Elternpfad von .envs/, R13)" "$s"; fi
  done <<<"$out"
}

sc_publisher() {  # Veröffentlicher: build-push.yml byte-identisch, .github/cosign/<PROJECT>.pub; ohne Deploy-Stack
  #               liegt in deploy/ nur stack.sh (die einzige Ausnahme von "mehr nicht" ohne Befund, R2)
  local f
  sc_need .github/workflows/build-push.yml veroeffentlicher "$canon_sha256_build_push"
  sc_need ".github/cosign/$PROJECT.pub" veroeffentlicher
  if [[ -f $repo/deploy/compose.yml ]]; then return 0; fi
  for f in "${files[@]}"; do
    if [[ $f == deploy/* && $f != deploy/stack.sh ]]; then
      sc_find "$f" "ohne Deploy-Stack liegt in deploy/ nur stack.sh (R2)"
    fi
  done
}

# shellcheck disable=SC2016  # der kanonische Job enthält ${{ … }} und $PWD als Text
sc_job() {  # der Job selfcheck in ci.yml Zeichen für Zeichen wie im Vertrag: erlaubt sind ein Repo-Schritt vor
  #          actions/checkout, ein beliebiger Rest der Zeile hinter actions/checkout@ und beliebige Tag und Digest der
  #          gitleaks-Ref. deploy.sh hält den Job nur als Muster aus Bruchstücken, ohne uses:-Zeile und ohne die
  #          gitleaks-Ref (R3).
  local ci=$repo/.github/workflows/ci.yml u=uses i=0 k start line re
  local gl=$sc_host/mirror/docker.io/zricethezav/gitleaks
  local -a job=() want=(
    '  selfcheck:'
    '    runs-on: [self-hosted, "${{ vars.RUNNER_LABEL }}"]'
    '    steps:'
    "      - $u: actions/checkout@"
    '        with:'
    '          persist-credentials: false'
    '      - name: selfcheck'
    '        run: deploy/deploy.sh --selfcheck'
    '      - name: gitleaks'
    '        run: >-'
    '          docker run --rm --network none -v "$PWD:/repo:ro"'
    "          $gl:"
    '          dir --no-banner --redact /repo')
  re="^          ${gl//./\\.}:[^@[:space:]]+@sha256:[0-9a-f]{64}\$"
  start=$(awk '$0 == "  selfcheck:" { print NR; exit }' "$ci")
  if [[ -z $start ]]; then
    sc_find .github/workflows/ci.yml "Job selfcheck fehlt (Pflicht für deploy-stack)"
    return 0
  fi
  mapfile -t job < <(awk -v s="$start" 'NR > s && /^ ? ?[^ ]/ { exit } NR >= s { print }' "$ci")
  while ((${#job[@]})) && [[ -z ${job[-1]//[[:space:]]/} ]]; do unset 'job[-1]'; done
  for ((k = 0; k < ${#want[@]}; k++, i++)); do
    line=${job[i]-}
    if ((k == 3 && i == 3)) && [[ $line == '      - '* && $line != "${want[3]}"* ]]; then
      for ((i++; i < ${#job[@]}; i++)); do
        if [[ ${job[i]} == '      - '* ]]; then break; fi
      done
      line=${job[i]-}
    fi
    case $k in
      3) [[ $line == "${want[3]}"* ]] ;;
      11) [[ $line =~ $re ]] ;;
      *) [[ $line == "${want[k]}" ]] ;;
    esac || break
  done
  if ((k < ${#want[@]} || i < ${#job[@]})); then
    sc_find .github/workflows/ci.yml "Job selfcheck weicht vom kanonischen Text ab (Zeile $((start + i)))"
  fi
}

sc_resolve() {  # <text>: $NAME und ${NAME} aus dem env: des Workflows (envmap) eingesetzt, unbekannte bleiben
  # shellcheck disable=SC2016  # ein regulärer Ausdruck, keine Expansion
  local s=$1 o='' m n re='\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))'
  while [[ $s =~ $re ]]; do
    m=${BASH_REMATCH[0]} n=${BASH_REMATCH[2]}${BASH_REMATCH[3]}
    o+=${s%%"$m"*}
    if [[ -n ${envmap[$n]+x} ]]; then o+=${envmap[$n]}; else o+=$m; fi
    s=${s#*"$m"}
  done
  echo "$o$s"
}

sc_local() {  # <ref>: lokales Tag <NAME>-<svc>:<tag> eines Compose-Service (R13); in der Sandbox auch
  #            django_sandbox-<svc>:<tag>
  local p s
  local -a pre=()
  if [[ -n $NAME ]]; then pre+=("$NAME"); fi
  if ((sandbox)); then pre+=(django_sandbox); fi
  for p in "${pre[@]}"; do
    if [[ $1 == "$p"-?*:?* ]]; then
      s=${1#"$p"-}
      s=${s%%:*}
      if [[ -n ${svcs[$s]+x} ]]; then return 0; fi
    fi
  done
  return 1
}

sc_ci_image() {  # das Repo hat ein eigenes CI-Image: ein IMAGES-Eintrag namens ci oder mit der Endung -ci (R37)
  local e
  for e in "${IMAGES[@]}"; do
    if [[ ${e%%|*} == ci || ${e%%|*} == *-ci ]]; then return 0; fi
  done
  return 1
}

sc_judge() {  # <datei> <art> <ref>: erlaubt sind Mirror-Refs mit Tag und Digest und eigene Refs mit Digest (in Compose
  #            hinter ${REGISTRY…}, in *.sh hinter dem Registry-Host, container-registry.utilia.run, $REGISTRY,
  #            ${REGISTRY} oder ${REGISTRY:?…}, sonst hinter dem Registry-Host literal), in deploy/compose.yml eigene
  #            Refs nach R20 (Tag ${IMAGE_TAG:?} oder ein STACK_VARS-Tag), lokale Tags <NAME>-<svc>:<tag>, Refs, die
  #            dieselbe Datei per docker build -t baut, in Workflows needs-Ausgaben für das eigene CI-Image (R37);
  #            $(…) und in *.sh eine Ref ganz aus Parameterexpansionen ($X, ${X…}, $1, ${a[@]}, auch verschachtelt)
  #            bleiben ungeprüft, ein Registry-Host ohne Pfad ist keine Ref
  local f=$1 r=$3 v=$3 host=${sc_host//./\\.} p d='@sha256:[0-9a-f]{64}$' tag=':[A-Za-z0-9_][A-Za-z0-9._-]*$'
  local r20='^[a-z0-9][a-z0-9._-]*:\$\{([A-Za-z_][A-Za-z0-9_]*):\?\}$'
  local needs='^\$\{\{ *needs\.[^.]+\.outputs\.[^}]+\}\}$'
  # shellcheck disable=SC2016  # ein regulärer Ausdruck, keine Expansion
  local var='\$(\{[^{}]*\}|[A-Za-z_][A-Za-z0-9_]*|[0-9@*])'
  while [[ $2 == shell && $v =~ $var ]]; do v=${v/"${BASH_REMATCH[0]}"/}; done  # das innerste ${…} zuerst
  if [[ $r == *"\$("* || $r == *'`'* || ($r != */* && $r =~ ^[a-z0-9.-]+\.[a-z]+(:[0-9]+)?$) ]] ||
    [[ $2 == shell && -z $v ]]; then
    return 0
  fi
  if [[ $2 == compose ]]; then host='\$\{REGISTRY[^}]*\}'; fi
  if [[ $2 == shell ]]; then
    host="($host|container-registry\\.utilia\\.run|\\\$REGISTRY|\\\$\\{REGISTRY(:\\?[^}]*)?\\})"
  fi
  if [[ $r =~ ^$host/(.+)$d ]]; then
    p=${BASH_REMATCH[-1]}
    if [[ $p == mirror/* && ! $p =~ $tag ]]; then sc_find "$f" "Mirror-Ref ohne Tag (R20, R32)" "$r"; fi
    return 0
  fi
  if [[ $f == configs/truenas/gdrive/docker-compose.yaml && $r =~ $d ]]; then return 0; fi
  if [[ $f == deploy/compose.yml && -n $PROJECT && $r == "\${REGISTRY:?}/$PROJECT/"* ]]; then
    p=${r#"\${REGISTRY:?}/$PROJECT/"}
    if [[ $p =~ $r20 ]] && among "${BASH_REMATCH[1]}" IMAGE_TAG "${STACK_VARS[@]}"; then return 0; fi
  fi
  if sc_local "$r" || [[ -n $r && -n ${built[$r]+x} ]]; then return 0; fi
  if [[ $2 == workflow && $r =~ $needs ]]; then
    sc_ci_image || sc_find "$f" "needs-Ausgabe nur für das eigene CI-Image (R37)" "$r"
    return 0
  fi
  sc_find "$f" "Image-Ref ohne Digest oder nicht aus dem Mirror (R20, R32)" "$r"
}

sc_refs_dockerfile() {  # <datei>: ihre Refs nach sc_refs_from; die benannten Kontexte dieses Dockerfile (IMAGES mit
  #                     Pfad oder docker-image://<ref>{sha}, additional_contexts der Compose-Dateien, deren Werte
  #                     docker-image://<ref> sc_refs_compose prüft) sind keine Refs
  local e df t c b s
  local -a cs n ctx=()
  for e in "${IMAGES[@]}"; do
    IFS='|' read -r _ df _ t <<<"$e"
    [[ $(sc_abs "$df") == "$repo/$1" ]] || continue
    IFS=, read -ra cs <<<"$t"
    for c in "${cs[@]:1}"; do
      if [[ $c == ?*=* && (${c#*=} != docker-image://* || $c == *'{sha}') ]]; then ctx+=("${c%%=*}"); fi
    done
  done
  for b in "${builds[@]}"; do
    IFS=$'\t' read -ra n <<<"$b"
    [[ ${n[0]} == "$repo/$1" ]] || continue
    for s in "${n[@]:2}"; do ctx+=("${s%%=*}"); done
  done
  sc_refs_from "${ctx[@]}" <"$repo/$1"
}

sc_refs_from() {  # [<kontext>…], stdin: Zeilen eines Dockerfile. Nach refs: der Wert der Parser-Direktive syntax vor
  #               der ersten anderen Zeile, FROM außer scratch, früheren Stufen und den benannten Kontexten <kontext>
  #               (nur Namen ohne /, : und @), --from= und from= in --mount (an jeder Stelle) mit /, : oder @ (ohne
  #               sie ist es eine Stufe oder ein benannter Kontext); Kommentarzeilen zählen nicht
  local line s i head=1
  local -a w
  local -A stage=()
  for s in "$@"; do
    if [[ $s != *[/:@]* ]]; then stage[$s]=1; fi
  done
  while IFS= read -r line || [[ -n $line ]]; do
    if ((head)) && [[ $line =~ ^#[[:space:]]*([A-Za-z]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] &&
      among "${BASH_REMATCH[1],,}" syntax escape check; then
      if [[ ${BASH_REMATCH[1],,} == syntax ]]; then refs+=("${BASH_REMATCH[2]}"); fi
      continue
    fi
    head=0
    read -ra w <<<"$line"
    case ${w[0]:-} in
      '#'*) ;;
      [Ff][Rr][Oo][Mm])
        i=1
        if [[ ${w[1]:-} == --platform=* ]]; then i=2; fi
        s=${w[i]:-}
        if [[ -n $s && ${s,,} != scratch && -z ${stage[$s]+x} ]]; then refs+=("$s"); fi
        if [[ ${w[i+1]:-} == [Aa][Ss] && -n ${w[i+2]:-} ]]; then stage[${w[i+2]}]=1; fi
        ;;
      *)
        for s in "${w[@]:1}"; do
          if [[ $s =~ (^--from=|^--mount=from=|,from=)([^,]+) && ${BASH_REMATCH[2]} == *[/:@]* ]]; then
            refs+=("${BASH_REMATCH[2]}")
          fi
        done
        ;;
    esac
  done
}

sc_refs_compose() {  # <datei>: die Werte von image: und die Refs hinter docker-image:// (additional_contexts), nicht in
  #                  Kommentaren
  local line s re='^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]*(.*)$'
  local di='docker-image://((\$\{[^}]*\}|[^][:space:],}])+)'
  while IFS= read -r line || [[ -n $line ]]; do
    s=${line%%[[:space:]]#*}
    if [[ $s =~ ^[[:space:]]*# ]]; then s=''; fi
    while [[ $s =~ $di ]]; do
      refs+=("$(sc_word "${BASH_REMATCH[1]}")")
      s=${s#*"${BASH_REMATCH[0]}"}
    done
    [[ $line =~ $re ]] || continue
    s=$(sc_word "${BASH_REMATCH[2]}")
    if [[ -n $s && $s != '!'* ]]; then refs+=("$s"); fi
  done <"$repo/$1"
}

sc_refs_workflow() {  # <datei>: env: der Datei nach envmap (#37); nach refs die Werte von image: und container:
  #                   außerhalb von matrix: und outputs: (dort ist image ein Name der Matrix oder einer Ausgabe) und
  #                   von uses: docker://<ref>. Auch "- env:" eines Schritts zählt, seine Namen stehen tiefer als env
  local out t k v
  out=$(awk '{ match($0, /^ */); n = RLENGTH }
    $0 ~ /^[[:space:]]*(#.*)?$/ { next }
    on && n <= ind { on = 0 }
    mx && n <= mind { mx = 0 }
    on && /^ *[A-Za-z_][A-Za-z0-9_]*:/ {
      sub(/^ */, ""); k = $0; sub(/:.*/, "", k); v = $0; sub(/^[^:]*:[[:space:]]*/, "", v)
      print "env\t" k "\t" v; next }
    /^ *(- +)?env: *$/ { on = 1; ind = n; if (match($0, /^ *- +/)) ind = RLENGTH; next }
    /^ *(matrix|outputs): *$/ { mx = 1; mind = n; next }
    !mx && match($0, /^ *(- +)?(image|container): */) { print "ref\t" substr($0, RLENGTH + 1); next }
    match($0, /^ *(- +)?uses: *["\047]?docker:\/\//) { print "ref\t" substr($0, RLENGTH + 1) }' "$repo/$1")
  while IFS=$'\t' read -r t k v; do
    if [[ $t == env && -n $k ]]; then envmap[$k]=$(sc_word "$v"); fi
  done <<<"$out"
  while IFS=$'\t' read -r t k; do
    k=$(sc_word "$k")
    if [[ $t == ref && -n $k && $k != '{'* ]]; then refs+=("$(sc_resolve "$k")"); fi
  done <<<"$out"
}

sc_commands() {  # <datei> <yaml>: die einfachen Befehle mit einem Wort docker (oder …/docker), je Befehl eine Zeile,
  #               die Wörter durch \037 getrennt, jedes mit q (es trug Anführungszeichen, nicht erst hinter NAME=)
  #               oder w davor; eine Umleitung fällt samt Ziel weg. In YAML
  #               nur die Werte von run: (Block |, gefalteter Block > als eine Zeile, einzeiliger Wert, Kommentar hinter
  #               dem Kopf), nie der Block eines anderen Schlüssels. Eine Zeile mit \ am Ende setzt sich fort. Ungelesen
  #               bleiben Kommentare, Heredocs bis zur Zeile ihres Worts und nach einer Zeile, die in Anführungszeichen
  #               endet, die Zeilen bis zu der, in der sie schließen. Ein Wort reicht über Leerraum in '…', "…", $'…',
  #               ${…} (auch in "…"), $(…), `…` und ((…)); ein Befehl endet an ;, &, |, ( und ), in
  #               [[ … ]] nur an ;. Der Inhalt eines $(…) (nicht $((…))) oder `…` ohne Anführungszeichen ist ein eigener
  #               Befehl, eine Ebene tief; in $(…) beginnt # am Wortanfang einen Kommentar, <<WORT einen Heredoc.
  awk -v yaml="$2" 'function push(c) { st = st c }; function pop() { st = substr(st, 1, length(st) - 1) }
    function word(   n) {  # das Wort wd endet: Ziel einer Umleitung (das Wort eines Heredoc nach hd) oder ein Wort
      #                      von cw; in YAML ${{ … }} ohne Leerraum
      while (yaml && match(wd, /\$\{\{[^}]*[ \t]/)) { n = RSTART + RLENGTH; wd = substr(wd, 1, n - 2) substr(wd, n) }
      if (ws && rd) { if (rd == 2) { hd[++nh] = wd; ht[nh] = dash }; rd = 0 }
      else if (ws) {
        cw = cw "\037" (wq && !wa ? "q" : "w") wd; if (wd ~ /(^|\/)docker$/) keep = 1
        if (!wq && (wd == "[[" || wd == "]]")) dbl = wd == "[["
      }
      ws = wq = 0; wd = ""
    }
    function cmd() { if (keep && emit) print substr(cw, 2); cw = ""; keep = rd = dbl = 0 }  # der Befehl endet
    function lex(s, m,   i, k, c, t, o, n, h) {  # m: 0 übersprungene Zeile, 1 logische Zeile, 2 Inhalt von $(…)
      n = length(s)                             # oder `…`; st ist der Stapel der offenen Klammern und Anführungszeichen
      for (i = 1; i <= n; i += k) {
        c = substr(s, i, 1); t = substr(st, length(st)); o = st; k = 1
        if (t == "\047") { if (c == "\047") pop() }
        else if (c == "\\") k = 2
        else if (t == "a" || t == "`") { if (c == (t == "a" ? "\047" : "`")) pop() }
        else if (t == "\"" && c == "\"") pop()
        else if (t == "\"" && c != "`" && substr(s, i, 2) !~ /^\$[({]/) ;
        else if (substr(s, i, 2) ~ /^\$[({\047]/) { k = 2; c = substr(s, i + 1, 1); push(c == "\047" ? "a" : c) }
        else if (c ~ /[`"\047]/) push(c)
        else if ((t == "(" && c == "(") || (t == "{" && c == "{") || (t == "" && substr(s, i, 2) == "((")) push(c)
        else if ((t == "(" && c == ")") || (t == "{" && c == "}")) pop()
        else if (t == "(" && c == "#" && substr(" " s, i, 1) ~ /[ \t;&|(]/) break
        else if (t == "(" && !cc && st !~ /\(\($/ && substr(" " s, i, 1) != "<" &&
          match(substr(s, i), /^<<-?[ \t]*("[^"]*"|\047[^\047]*\047|\\.|[^ \t;&|()<>"\047\\])+/)) {  # sonst nest
          k = RLENGTH; h = substr(s, i, k); ht[++nh] = h ~ /^<<-/; gsub(/^<<-?[ \t]*|[\\"\047]/, "", h); hd[nh] = h }
        else if (t != "") ;
        else if (c == " " || c == "\t") { word(); continue }
        else if (c == "#" && !ws) break
        else if (dbl && c ~ /[&|()]/) ;
        else if (c ~ /[;|()]/ || (c == "&" && substr(s, i + 1, 1) != ">")) { word(); cmd(); continue }
        else if (c ~ /[<>&]/) {  # davor nur Ziffern oder {NAME}: der Deskriptor
          if (wd ~ /^([0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\})$/ && !wq) ws = 0
          word(); match(substr(s, i), /^&?(<<<|<<-?|[<>][<>&|]?)/); k = RLENGTH
          rd = substr(s, i, k) ~ /^<<-?$/ ? 2 : 1; dash = substr(s, i, k) == "<<-"; continue
        }
        if (o == "" && !wq && (c == "\\" || st ~ /[\047"a]/)) { wa = wd ~ as; wq = 1 }  # wa: NAME= davor
        if (o == "" && c == "\\") wd = wd substr(s, i + 1, 1)
        else if (!(c ~ /["\047]/ && (o == "" || st == ""))) wd = wd substr(s, i, k)
        if (o == "" && m == 1 && st ~ /[(`]/ && substr(s, i, 3) !~ /^\$?\(\(/) { cs = i + k; cc = 1 }
        if (o != "" && st == "" && cc) { nest[++nn] = substr(s, cs, i - cs); cc = 0 }
        ws = 1
      }
      if (cc) { nest[++nn] = substr(s, cs); cc = 0 }
    }
    function fin() { if (st ~ /[\047"a]/) ws = 0; word(); cmd() }  # Zeilenende; ein offen zitiertes Wort fällt weg
    function feed(l,   q, k) {  # eine Zeile: im Heredoc bis zu seinem Wort, sonst nach einem \ am Ende die nächste dazu
      if (nh) { if (ht[hi]) sub(/^\t+/, "", l); if (l == hd[hi] && ++hi > nh) { nh = 0; hi = 1 }; return }
      if (match(l, /\\+$/) && RLENGTH % 2) { buf = buf substr(l, 1, length(l) - 1); return }
      l = buf l; buf = ""; emit = !sk; lex(l, sk ? 0 : 1); fin()
      for (k = 1; k <= nn; k++) { q = st; st = ""; lex(nest[k], 2); fin(); st = q }
      nn = 0; sk = st ~ /[\047"a]/; if (!sk) st = ""
    }
    function reset() { if (buf != "") feed(""); buf = st = ""; sk = nh = nn = cc = 0; hi = 1 }
    BEGIN { hi = 1; as = "^[A-Za-z_][A-Za-z0-9_]*(\\[.*\\])?\\+?=" }  # as: NAME=, NAME+=, NAME[i]= am Wortanfang
    { gsub(/\0/, ""); match($0, /^ */); n = RLENGTH }  # ein NUL-Byte fällt weg wie beim Lesen durch bash
    blk && (n > ind && n >= bi || $0 ~ /^[[:space:]]*$/) {  # Blockzeilen ohne die Einrückung des Blocks, blk 2:
      #     nicht run:; eine Zeile, die weniger eingerückt ist als die erste des Blocks, beendet ihn wie in YAML
      if (blk > 1) next; if (!bi && $0 ~ /[^[:space:]]/) bi = n
      if (fold) fl = fl " " substr($0, bi + 1); else feed(substr($0, bi + 1)); next
    }
    blk { blk = 0; if (fold) feed(fl); reset() }
    !yaml { feed($0); next }
    /^ *(- +)?[^ #][^#]*: *[|>][-+0-9]*([[:space:]]+#.*)?[[:space:]]*$/ && !/^ *(- +)?run:/ {  # anderer Schlüssel
      match($0, /^ *(- +)?/); ind = RLENGTH; blk = 2; fold = bi = 0; next }
    match($0, /^ *(- +)?run: */) {  # ind: die Spalte von run
      r = substr($0, RLENGTH + 1); ind = index($0, "run:") - 1
      if (r ~ /^[|>][-+0-9]*([[:space:]]+#.*)?[[:space:]]*$/) { blk = 1; fold = r ~ /^>/; bi = 0; fl = "" }
      else { if (r ~ /^".*"$|^\047.*\047$/) r = substr(r, 2, length(r) - 2); feed(r); reset() }
    }
    END { if (blk && fold) feed(fl); reset() }' "$1"
}

sc_slots() {  # <anzahl> <option mit wert>…: die ersten <anzahl> Wörter ab w[i+1], die keine Option (-…), kein Wert
  #            einer Option mit Wert ohne = (auch als letzter Buchstabe kurzer Optionen, -dp 80:80) und keine Array-
  #            oder Positionsexpansion ($@, $*, ${x[@]}, ${x[*]}) sind, als r<ref> nach raw
  # shellcheck disable=SC2016  # ein regulärer Ausdruck, keine Expansion
  local c=0 t s='' ex='^\$([@*]|\{[@*]\}|\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\})$'
  for t in "${@:2}"; do if [[ $t == -? ]]; then s+=${t:1}; fi; done  # s: die Buchstaben der kurzen Optionen mit Wert
  for ((i++; i < ${#w[@]} && c < $1; i++)); do
    t=${w[i]:1}
    if [[ $t == --* ]] && among "$t" "${@:2}" ||
      [[ -n $s && $t == -[!-]* && ${t:1:-1} != *["$s"]* && ${t: -1} == ["$s"] ]]; then i=$((i + 1)); fi
    if [[ $t != -* && ! $t =~ $ex ]]; then raw+=("r$t") c=$((c + 1)); fi
  done
}

sc_refs_shell() {  # <datei> <yaml>: aus sc_commands die Refs von docker run, create, pull und push (eine), tag (zwei),
  #                 rmi und image rm (jede), auch in der Form container … und image …, nach refs; -t und --tag von
  #                 build, image build und buildx build nach built. docker ohne Anführungszeichen ist der Befehl, auch
  #                 hinter {, if, then, else, elif, do, while, until, !, time, exec, sudo, nice, env, command und
  #                 NAME=wert, alle mit w (sc_commands); globale Optionen fallen weg. Shell-Variablen löst er in einer
  #                 *.sh nicht auf, in run:-Blöcken setzt sc_resolve das env: des Workflows ein.
  local i s t out
  local -a w raw=()
  out=$(sc_commands "$repo/$1" "$2")
  while IFS=$'\037' read -ra w; do
    for ((i = 0; i < ${#w[@]}; i++)); do
      [[ ${w[i]} == w* ]] || break
      [[ ${w[i]:1} =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]] ||
        among "${w[i]:1}" \{ 'if' 'then' 'else' 'elif' 'do' 'while' 'until' '!' time exec sudo nice env command || break
    done
    t=${w[i]:-w}
    [[ $t == wdocker || $t == w*/docker ]] || continue
    for ((i++; i < ${#w[@]}; i++)); do
      [[ ${w[i]} == ?-* ]] || break
      if among "${w[i]:1}" --config -c --context -H --host -l --log-level; then i=$((i + 1)); fi
    done
    s=${w[i]:-w} t=${w[i + 1]:-w}
    if among "${s:1}" container image buildx; then s+=" ${t:1}" i=$((i + 1)); fi
    case ${s:1} in
      run | create | 'container run' | 'container create') sc_slots 1 "${runopts[@]}" ;;
      pull | push | 'image pull' | 'image push') sc_slots 1 --platform ;;
      tag | 'image tag') sc_slots 2 ;;
      rmi | 'image rm') sc_slots 1000 --platform ;;
      build | 'image build' | 'buildx build')
        for ((i++; i < ${#w[@]}; i++)); do
          t=${w[i]:1} s=${w[i + 1]:-w}
          if [[ $t == -t || $t == --tag ]]; then raw+=("t${s:1}") i=$((i + 1)); fi
          if [[ $t == -t=* || $t == --tag=* ]]; then raw+=("t${t#*=}"); fi
        done
        ;;
    esac
  done <<<"$out"
  for t in "${raw[@]}"; do  # r<ref> nach refs, t<tag> nach built
    s=$(sc_resolve "${t:1}")
    if [[ -n $s && $t == t* ]]; then built[$s]=1; elif [[ -n $s ]]; then refs+=("$s"); fi
  done
}

sc_copy() {  # <datei>: der Pflichtpfad einer kanonischen Kopie in einer Klasse, die sie verlangt; sc_need vergleicht
  #           sie Byte für Byte (R3), keine Inhaltsprüfung liest sie
  case $1 in
    deploy/deploy.sh) among deploy-stack "${classes[@]}" ;;
    dev.sh) among dev-stack "${classes[@]}" ;;
    .github/workflows/build-push.yml) among veroeffentlicher "${classes[@]}" ;;
    *) return 1 ;;
  esac
}

sc_refs() {  # Image-Refs nur in Dockerfile*, *compose*.y*ml, .github/workflows/* und *.sh; nie in *.md,
  #          convention/tests/fixtures/, LEGACY_FILES und Kopien der kanonischen Dateien (sie prüft der Byte-Vergleich:
  #          byte-gleiche an jedem Pfad, an ihrem Pflichtpfad jede); BINFMT aus deploy/stack.sh wie eine Ref der Datei
  local f kind ref own
  local -a refs=() runopts=(-a -c -e -h -l -m -p -u -v -w --add-host --annotation --attach --blkio-weight
    --blkio-weight-device --cap-add --cap-drop --cgroup-parent --cgroupns --cidfile --cpu-period --cpu-quota
    --cpu-rt-period --cpu-rt-runtime --cpu-shares --cpus --cpuset-cpus --cpuset-mems --detach-keys --device
    --device-cgroup-rule --device-read-bps --device-read-iops --device-write-bps --device-write-iops --dns --dns-opt
    --dns-option --dns-search --domainname --entrypoint --env --env-file --expose --gpus --group-add --health-cmd
    --health-interval --health-retries --health-start-interval --health-start-period --health-timeout --hostname --ip
    --ip6 --ipc --isolation --kernel-memory --label --label-file --link --link-local-ip --log-driver --log-opt
    --mac-address --memory --memory-reservation --memory-swap --memory-swappiness --mount --name --net --net-alias
    --network --network-alias --oom-score-adj --pid --pids-limit --platform --publish --pull --restart --runtime
    --security-opt --shm-size --stop-signal --stop-timeout --storage-opt --sysctl --tmpfs --ulimit --user --userns --uts
    --volume --volume-driver --volumes-from --workdir)
  local -A built=() envmap=()
  own=$(sc_sha "$0")
  for f in "${content[@]}"; do
    if [[ $f == *.md || $f == convention/tests/fixtures/* ]] || sc_copy "$f"; then continue; fi
    if sc_is_dockerfile "$f"; then
      kind=dockerfile
    elif [[ $f == .github/workflows/* ]]; then
      kind=workflow
    elif [[ ${f##*/} == *compose*.y*ml ]]; then
      kind=compose
    elif [[ $f == *.sh ]]; then
      kind=shell
    else
      continue
    fi
    if [[ $kind == shell || $kind == workflow ]] &&
      among "$(sc_sha "$repo/$f")" "$own" "$canon_sha256_dev" "$canon_sha256_build_push"; then
      continue
    fi
    refs=() built=() envmap=()
    case $kind in
      dockerfile) sc_refs_dockerfile "$f" ;;
      compose) sc_refs_compose "$f" ;;
      workflow)
        sc_refs_workflow "$f"
        sc_refs_shell "$f" 1
        ;;
      shell)
        sc_refs_shell "$f" 0
        if [[ $f == deploy/stack.sh && -n $BINFMT ]]; then refs+=("$BINFMT"); fi
        ;;
    esac
    for ref in "${refs[@]}"; do sc_judge "$f" "$kind" "$ref"; done
  done
}

sc_workflows() {  # kein Docker-Ökosystem in dependabot.yml (§6.3); jeder Artefakt-Upload mit if: failure(),
  #               retention-days: 1 und continue-on-error: true (R38), je Schritt als Block bis zur nächsten Zeile,
  #               die nicht tiefer eingerückt ist als sein Strich
  local f out s eco="^[[:space:]]*(-[[:space:]]+)?package-ecosystem:[[:space:]]*[\"']?docker(-compose)?[\"']?"
  if [[ -f $repo/.github/dependabot.yml ]] && ! sc_legacy .github/dependabot.yml &&
    grep -Eq "${eco}[[:space:]]*(#.*)?\$" "$repo/.github/dependabot.yml"; then
    sc_find .github/dependabot.yml "Docker-Ökosystem (§6.3)"
  fi
  for f in "${content[@]}"; do
    if [[ $f != .github/workflows/* ]] || sc_copy "$f"; then continue; fi
    # if: gilt nur, wenn in seinem Wert ohne Anführungszeichen, ${{ }} und Kommentar failure() ein Glied der &&-Kette
    # außerhalb von Klammern und '…' ist und dort kein || steht, auch in einem Paar Klammern um den ganzen Wert; hinter
    # einem Wert darf ein Kommentar stehen
    out=$(awk 'BEGIN { tail = "([[:space:]]+#[^\n]*)?[[:space:]]*(\n|$)" }
      function onfail(v, w,   i, c, d, q, p, ok) {  # 1, wenn failure() ein Glied der obersten &&-Kette ist, ohne ||
        # dort. Mit w steht v zwischen der ersten und der letzten Klammer des Werts: fällt die Tiefe unter 0, sind die
        # beiden kein Paar (0)
        for (i = 1; i <= length(v) + 1; i++) {
          c = substr(v, i, 2)
          if (i > length(v) || (!q && !d && (c == "&&" || c == "||"))) {
            if (c == "||") return 0
            if (p ~ /^[[:space:]]*failure\(\)[[:space:]]*$/) ok = 1
            p = ""; i++; continue
          }
          c = substr(v, i, 1)
          if (c == "\047") q = !q
          else if (!q && c == "(") d++
          else if (!q && c == ")") { d--; if (w && d < 0) return 0 }
          p = p c
        }
        return ok
      }
      function check(   v) {
        if (blk ~ /uses:[[:space:]]*["\047]?actions\/upload-artifact@/) {
          v = ""
          if (match(blk, /(^|\n)[[:space:]]*(-[[:space:]]+)?if:[^\n]*/)) {
            v = substr(blk, RSTART, RLENGTH); sub(/^\n?[[:space:]]*(-[[:space:]]+)?if:[[:space:]]*/, "", v)
            sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
            if (v ~ /^".*"$|^\047.*\047$/) v = substr(v, 2, length(v) - 2)
            if (v ~ /^\$\{\{.*\}\}$/) v = substr(v, 4, length(v) - 5)
            sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v)
          }
          if (!onfail(v) && !(v ~ /^\(.*\)$/ && onfail(substr(v, 2, length(v) - 2), 1))) print "if: failure()"
          if (blk !~ ("(^|\n)[[:space:]]*retention-days:[[:space:]]*[\"\047]?1[\"\047]?" tail))
            print "retention-days: 1"
          if (blk !~ ("(^|\n)[[:space:]]*continue-on-error:[[:space:]]*true" tail)) print "continue-on-error: true"
        }
        blk = ""; open = 0
      }
      { match($0, /^ */); n = RLENGTH }
      open && ($0 ~ /^[[:space:]]*$/ || n > d) { blk = blk "\n" $0; next }
      { check() }
      /^ *- / { open = 1; d = n; blk = $0 }
      END { check() }' "$repo/$f")
    while IFS= read -r s; do
      if [[ -n $s ]]; then sc_find "$f" "Artefakt-Upload nur bei Fehler, es fehlt (R38)" "$s"; fi
    done <<<"$out"
  done
}

selfcheck() {  # [<pfad>]: Konventionsprüfung (README, Abschnitt selfcheck) des Checkouts <pfad> oder des
  #             Git-Toplevels dieses Skripts. Liest nur: kein Deploy-Verzeichnis, keine Guards, keine Sperre, kein
  #             Logger, kein Netz, nichts im geprüften Baum. Ausgabe: die Klassenzeile, je Name, den "# not-secret"
  #             aus der Leer-Regel nimmt, eine Zeile not-secret, je Befund eine Zeile; Exit 0 ohne, 1 mit Befund.
  local repo f envf=/dev/null devname='' sandbox=0 jraw='' jdep='' jdev='' vars=''
  local PROJECT='' NAME='' DEPLOY_HOSTS='' BINFMT=''
  local -a IMAGES=() KEEP=() STACK_VARS=() LEGACY_FILES=() tracked=() all=() files=() content=() found=()
  local -a notsecret=() classes=() builds=() git=()
  local -A svcs=()
  for f in git jq awk docker; do  # fehlt eins, bricht der selfcheck vor jedem Befund ab
    command -v "$f" >/dev/null || die "$f fehlt"
  done
  repo=$(git -C "${1:-$(dirname -- "$0")}" rev-parse --show-toplevel 2>/dev/null) || {
    if (($#)); then  # ein <pfad> außerhalb eines Git-Checkouts ist ein falscher Aufruf
      step=ende
      say "Fehler: $1 ist kein Git-Checkout"
      usage
    fi
    die "$(dirname -- "$0") liegt in keinem Git-Checkout"
  }
  git=(git -C "$repo" -c core.excludesFile=/dev/null)
  if [[ -f $repo/deploy/stack.sh ]]; then sc_stack; fi
  if [[ -f $repo/compose.dev.yml ]]; then
    devname=$(sed -n '/^name:/{s/^name:[[:space:]]*//p;q;}' "$repo/compose.dev.yml")
    devname=$(sc_word "$devname")
    if [[ $devname == django_sandbox ]]; then sandbox=1; fi
    if [[ ! -f $repo/deploy/stack.sh ]]; then NAME=${devname%_dev}; fi
  fi
  mapfile -d '' -t tracked < <("${git[@]}" ls-files -z)
  wait $!
  mapfile -d '' -t all < <("${git[@]}" ls-files -z -co --exclude-standard)
  wait $!
  for f in "${all[@]}"; do
    if [[ ! -f $repo/$f ]]; then continue; fi
    files+=("$f")
    if ! sc_legacy "$f"; then content+=("$f"); fi
  done
  if [[ -f $repo/deploy/compose.yml ]]; then classes+=(deploy-stack); fi
  if [[ -f $repo/compose.dev.yml ]]; then classes+=(dev-stack); fi
  if [[ -n ${DEPLOY_HOSTS//[[:space:]]/} ]] || ((${#IMAGES[@]})); then classes+=(veroeffentlicher); fi
  if ((${#classes[@]} == 0)); then classes=(ohne-container); fi
  if [[ -f $repo/.envs/compose.env.sample ]]; then envf=$repo/.envs/compose.env.sample; fi
  sc_compose
  sc_always
  if among deploy-stack "${classes[@]}" || among dev-stack "${classes[@]}"; then
    sc_need .envs/compose.env.sample "${classes[0]}"
    sc_need .github/workflows/ci.yml "${classes[0]}"
  fi
  if among deploy-stack "${classes[@]}"; then
    sc_need deploy/stack.sh deploy-stack
    sc_need deploy/deploy.sh deploy-stack "$(sc_sha "$0")"
    sc_deploy
    if [[ -f $repo/.github/workflows/ci.yml ]]; then sc_job; fi
  fi
  if among dev-stack "${classes[@]}"; then
    sc_need dev.sh dev-stack "$canon_sha256_dev"
    sc_dev
    if [[ -f $repo/.github/workflows/ci.yml ]] && ! grep -qx '  dev-stack:' "$repo/.github/workflows/ci.yml"; then
      sc_find .github/workflows/ci.yml "Job dev-stack fehlt (Pflicht für dev-stack)"
    fi
  fi
  if among veroeffentlicher "${classes[@]}"; then sc_publisher; fi
  if [[ ${classes[*]} != ohne-container ]]; then
    sc_refs
    sc_workflows
  fi
  echo "klassen: ${classes[*]}"
  if ((${#notsecret[@]})); then printf 'not-secret: %s\n' "${notsecret[@]}"; fi
  if ((${#found[@]})); then printf '%s\n' "${found[@]}"; fi
  step=ende
  if ((${#found[@]})); then exit 1; fi
  exit 0
}

# Aufruf: jedes Verb wird vollständig geprüft, bevor ein anderes Programm läuft. Die Übergaben liest deploy.sh einmal
# und nimmt sie aus der Umgebung, so sieht sie kein Hook und kein Kindprozess.
lock_fd=${CONVENTION_LOCK_FD:-} log=${CONVENTION_LOG:-} rollback_of=${CONVENTION_ROLLBACK_OF:-}
unset CONVENTION_LOCK_FD CONVENTION_LOG CONVENTION_ROLLBACK_OF
verb='' MODE='' SHA='' label=manual
case $#:${1:-} in
  1:--rollback) verb=rollback MODE=rollback ;;
  1:--status) verb=status MODE=status ;;
  [12]:--backup) verb=backup MODE=backup label=${2-manual} ;;
  [12]:--selfcheck) verb=selfcheck ;;
  2:--apply) verb=apply MODE=apply SHA=$2 ;;
  3:--apply) if [[ $3 == --local ]]; then verb=apply MODE=local SHA=$2; else usage; fi ;;
  *:--compose) if (($# > 1)); then verb=compose; else usage; fi ;;
  1:-*) usage ;;
  1:*) verb=sha MODE=apply SHA=$1 ;;
  *) usage ;;
esac
[[ $label =~ ^[a-z0-9][a-z0-9_-]*$ ]] || usage
if [[ $verb == selfcheck && $# == 2 && ! -d $2 ]]; then
  say "Fehler: $2 ist kein Verzeichnis"
  usage
fi
if [[ ($verb == sha || $verb == apply) && ! $SHA =~ ^[0-9a-f]{40}$ ]]; then
  echo "deploy.sh: Fehler: Schritt 1: $SHA ist keine sha mit 40 Hex-Zeichen in Kleinbuchstaben" >&2
  usage
fi
trap finish EXIT
if [[ $verb == selfcheck ]]; then
  step=selfcheck
  selfcheck "${@:2}"
fi
here=$(dirname -- "$0")
[[ -f $here/stack.sh ]] || die "kein stack.sh neben $0"
PROJECT='' NAME='' DEPLOY_HOSTS='' BUNDLE_EXTRA='' WAIT_SECONDS=300 MIN_FREE_GB=5
STACK_VARS=() BACKUP_PG=() BACKUP_MARIADB=() BACKUP_PATHS=() HEALTH_URLS=() NO_GATE=() CRON=()
# shellcheck source=/dev/null  # stack.sh gehört dem Repo: nur Zuweisungen mit Literalen und Funktionen
source "$here/stack.sh"
[[ -n $NAME ]] || die "NAME fehlt in $here/stack.sh"
HOST=$(hostname -s)
if [[ $HOST == lab ]]; then dir=$HOME/deploy/$NAME; else dir=$HOME/$NAME; fi
self=$0
[[ $self == /* ]] || self=$PWD/$self
[[ $self == "$dir"/* && $self != */../* ]] || die "$0 liegt außerhalb des Deploy-Verzeichnisses $dir"
# --apply <sha> läuft nur aus .releases/<sha>/deploy/deploy.sh (das Verzeichnis von $0 über Symlinks aufgelöst), nie
# etwa über den Symlink deploy eines anderen Release
if [[ $verb == apply ]] &&
  [[ $(cd -- "${self%/*}" && pwd -P) != "$(cd -- "$dir/.releases/$SHA/deploy" 2>/dev/null && pwd -P)" ]]; then
  die "--apply $SHA läuft nur aus .releases/$SHA/deploy/deploy.sh: $dir/.releases/$SHA/deploy/deploy.sh $*"
fi
script=$self
cd "$dir"
if [[ $verb != compose && -L $dir/deploy ]]; then
  self=$(readlink "$dir/deploy")
  [[ $self =~ ^\.releases/([0-9a-f]{40})/deploy$ ]] || die "der Symlink deploy zeigt auf kein Release: $self"
  PREV_SHA=${BASH_REMATCH[1]}
fi
# Interpolation, Projektname und Profile kommen nur aus .envs/compose.env (R8): ein exportierter Name des Aufrufers,
# den compose.env setzt, und jedes COMPOSE_* gingen der --env-file vor. IMAGE_TAG und die STACK_VARS übergibt
# compose_rel selbst.
if [[ -f $dir/.envs/compose.env ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] && ! among "${BASH_REMATCH[1]}" PATH HOME DOCKER_CONFIG DOCKER_HOST
    then
      export -n "${BASH_REMATCH[1]}"
    fi
  done <"$dir/.envs/compose.env"
fi
while IFS= read -r line; do
  # shellcheck disable=SC2163  # line nennt den Namen, der nicht mehr exportiert wird
  export -n "$line"
done < <(compgen -e COMPOSE_ || true)

case $verb in
  compose)
    [[ -L $dir/deploy ]] || die "kein Symlink deploy, also kein angewendetes Release"
    exec docker compose --project-directory "$dir" -f "$dir/deploy/compose.yml" --env-file "$dir/.envs/compose.env" \
      "${@:2}"
    ;;
  status)
    step=status
    status_verb
    ;;
  backup)
    SHA=$PREV_SHA REL=${PREV_SHA:+$dir/.releases/$PREV_SHA} PREV_SHA=''
    if ! stateful; then
      say "Stack ohne Zustand (BACKUP_* leer, kein stack_backup): nichts zu sichern"
      exit 0
    fi
    step=backup
    backup_locked "$label"
    ;;
  rollback)
    rollback_verb
    ;;
  *)
    REL=$dir/.releases/$SHA
    step1_guards
    if [[ $verb == sha ]]; then step2_bundle; fi
    step3_env_gate
    step4_config
    step5_images
    step6_backup
    step7_pre_up
    step8_switch
    step9_wait
    step11_success
    ;;
esac
