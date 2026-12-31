#!/usr/bin/env bash
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

PROJECT_ROOT="$(cd "$(dirname "$0")" && pwd)"

info()  { printf "${CYAN}▸${NC} %s\n" "$*"; }
ok()    { printf "${GREEN}✓${NC} %s\n" "$*"; }
warn()  { printf "${YELLOW}⚠${NC} %s\n" "$*"; }
error() { printf "${RED}✗${NC} %s\n" "$*" >&2; }

# Esegue un comando silenziosamente: in caso di successo non stampa nulla,
# in caso di errore mostra l'output catturato per permettere il debug.
run_step() {
    local desc="$1"; shift
    local logfile
    logfile=$(mktemp)
    if "$@" >"$logfile" 2>&1; then
        rm -f "$logfile"
        return 0
    fi
    local code=$?
    error "${desc} fallito"
    cat "$logfile" >&2
    rm -f "$logfile"
    exit "$code"
}

# ---------------------------------------------------------------------------
# Binding nativi npm — auto-riparazione (bug npm/cli#4828).
#
# frontend/node_modules è condiviso da più ambienti: host macOS ('./local.sh
# build', canzonieri, test), container web DDEV (linux/arm64 gnu, eventuali
# 'ddev exec … npm run …') e astro-node (linux/arm64, che lo monta in sola
# lettura e carica sharp a runtime per l'SSR). npm però installa i pacchetti
# nativi — le optionalDependencies con campi os/cpu — solo per la piattaforma
# su cui gira: un 'npm ci'/'npm install' dentro DDEV lascia node_modules senza
# i binding darwin e la build host fallisce con "Cannot find native binding"
# (e viceversa). ensure_native_bindings (chiamata da cmd_build e
# cmd_upgrade_frontend) rileggia le versioni dal lockfile e ripristina tutto
# quello che manca, per l'host e per i container.

# Stampa i pacchetti nativi richiesti da una piattaforma npm e assenti da
# node_modules, uno per riga. Argomenti: piattaforma e architettura
# (es. darwin arm64, linux arm64). I container girano con l'architettura
# dell'host su Apple Silicon, quindi arm64 per entrambi.
native_bindings_missing() {
    local platform="$1" arch="$2"
    (cd "${PROJECT_ROOT}/frontend" && \
     NPM_BINDINGS_PLATFORM="$platform" NPM_BINDINGS_ARCH="$arch" \
     node --input-type=module -e '
import { readFileSync, existsSync } from "node:fs";
const PREFIX = "node_modules/";
const platform = process.env.NPM_BINDINGS_PLATFORM;
const arch = process.env.NPM_BINDINGS_ARCH;
const lock = JSON.parse(readFileSync("package-lock.json", "utf8"));
for (const [path, pkg] of Object.entries(lock.packages ?? {})) {
    // Solo pacchetti di primo livello (i binding nativi vengono sempre sollevati).
    if (!path.startsWith(PREFIX) || path.includes(PREFIX, PREFIX.length)) continue;
    if (!pkg.optional || (!pkg.os && !pkg.cpu)) continue;
    if (pkg.os && !pkg.os.includes(platform)) continue;
    if (pkg.cpu && !pkg.cpu.includes(arch)) continue;
    if (!existsSync(PREFIX + path.slice(PREFIX.length))) console.log(path.slice(PREFIX.length));
}') 2>/dev/null
}

# Ripristina i binding linux/arm64 dei container, cancellati da un npm
# ci/update host-side. Versioni pinnate dal lockfile. Due varianti, che
# coesistono in node_modules senza conflitti:
# - *-gnu (glibc): container web DDEV (Debian) per 'ddev exec … npm …';
# - *musl: astro-node (node:22-alpine), che monta node_modules in sola
#   lettura e carica sharp a runtime per le rotte SSR (/canzonieri);
#   sharp altrimenti ricade sul fallback @img/sharp-wasm32, anch'esso
#   rimosso da un npm ci host-side.
# Le varianti wasm sono escluse: sono solo fallback, i nativi bastano.
restore_container_bindings() {
    local specs
    specs=$(cd "${PROJECT_ROOT}/frontend" && node --input-type=module -e '
import { readFileSync } from "node:fs";
const PREFIX = "node_modules/";
const lock = JSON.parse(readFileSync("package-lock.json", "utf8"));
const specs = [];
for (const [path, pkg] of Object.entries(lock.packages ?? {})) {
    if (!path.startsWith(PREFIX) || path.includes(PREFIX, PREFIX.length)) continue;
    if (!pkg.optional || !pkg.os?.includes("linux") || !pkg.cpu?.includes("arm64")) continue;
    if (path.includes("wasm")) continue;
    if (pkg.version) specs.push(`${path.slice(PREFIX.length)}@${pkg.version}`);
}
console.log(specs.join(" "));' 2>/dev/null)
    [[ -z "$specs" ]] && return 0

    local logfile
    logfile=$(mktemp)
    # --force: npm rifiuterebbe i pacchetti con os/cpu di un'altra piattaforma
    # (EBADPLATFORM); --no-save --package-lock=false: installazione fuori dal
    # lockfile, invisibile a git.
    if ! (cd "${PROJECT_ROOT}/frontend" && npm install --no-save --package-lock=false --force $specs) >"$logfile" 2>&1; then
        error "Ripristino binding linux-arm64 dei container fallito"
        cat "$logfile" >&2
        rm -f "$logfile"
        return 1
    fi
    rm -f "$logfile"
}

# Verifica e ripara node_modules: binding dell'host per la build (rolldown,
# lightningcss, oxide, sharp, pagefind…) + binding linux/arm64 per i container
# (SSR di astro-node e npm dentro DDEV). Su un clone fresco funziona da sola:
# node_modules assente → npm ci completo dell'host + binding container.
ensure_native_bindings() {
    local platform arch
    platform="$(node -p process.platform)"
    arch="$(node -p process.arch)"

    local host_missing container_missing
    host_missing=$(native_bindings_missing "$platform" "$arch" || true)
    container_missing=$(native_bindings_missing linux arm64 || true)

    if [[ -z "$host_missing" && -z "$container_missing" ]]; then
        return 0
    fi

    warn "Binding nativi npm mancanti in node_modules (npm eseguito dentro DDEV?)"

    if [[ -n "$host_missing" ]]; then
        info "Mancanti sull'host (${platform}-${arch}): $(echo "$host_missing" | tr '\n' ' ')"
        info "Reinstallo le dipendenze sull'host..."
        local logfile
        logfile=$(mktemp)
        if ! (cd "${PROJECT_ROOT}/frontend" && npm ci --no-audit --no-fund) >"$logfile" 2>&1; then
            error "npm ci fallito"
            cat "$logfile" >&2
            rm -f "$logfile"
            exit 1
        fi
        rm -f "$logfile"

        local still
        still=$(native_bindings_missing "$platform" "$arch" || true)
        if [[ -n "$still" ]]; then
            error "Binding nativi mancanti anche dopo npm ci: $(echo "$still" | tr '\n' ' ')"
            exit 1
        fi
        # npm ci ripulisce node_modules per intero: i binding linux dei
        # container vanno sempre ripristinati dopo.
        info "Ripristino i binding linux-arm64 per i container (SSR astro-node)..."
        restore_container_bindings
    elif [[ -n "$container_missing" ]]; then
        info "Ripristino i binding linux-arm64 per i container (SSR astro-node)..."
        restore_container_bindings
    fi

    ok "node_modules operativo per host e container"
}

cmd_up() {
    info "Avvio ambiente locale..."
    local logfile
    logfile=$(mktemp)
    if ddev start >"$logfile" 2>&1; then
        ok "Ambiente avviato"
        info "Drupal:       https://ildeposito.ddev.site"
        info "Frontend dev: https://ildeposito.ddev.site:4322"
    else
        error "Avvio fallito"
        cat "$logfile"
        rm -f "$logfile"
        exit 1
    fi
    rm -f "$logfile"
}

cmd_stop() {
    info "Arresto ambiente locale..."
    ddev stop
    ok "Ambiente arrestato"
}

cmd_restart() {
    info "Riavvio ambiente locale..."
    ddev restart
    ok "Ambiente riavviato"
}

cmd_build() {
    info "Conto i contenuti pubblicati..."
    local total
    total=$(ddev drush sqlq "SELECT COUNT(*) FROM node_field_data WHERE status = 1" 2>/dev/null | tr -d '[:space:]')

    if [[ -z "$total" || "$total" -eq 0 ]]; then
        error "Impossibile contare i nodi. DDEV è attivo?"
        exit 1
    fi

    info "Nodi pubblicati: ${total}"

    # Auto-riparazione node_modules (binding nativi host + container): dopo
    # un npm ci/install dentro DDEV questo è ciò che rimette in piedi la build.
    ensure_native_bindings

    info "Pulizia cache Vite..."
    rm -rf "${PROJECT_ROOT}/frontend/node_modules/.vite"

    # I canzonieri (./local.sh canzonieri) vivono fuori dal ciclo di build
    # Astro, scritti direttamente in dist/client/pdf/canzonieri — ma Vite
    # svuota dist/ per intero prima di ogni build (emptyOutDir di default,
    # non disattivato in astro.config.mjs), quindi sparirebbero a ogni
    # './local.sh build' finché non si rilancia 'canzonieri' a mano. Stesso
    # problema/soluzione del carry-over in docker-entrypoint.sh per
    # stage/prod: si spostano fuori da dist/ prima della build e si
    # ripristinano subito dopo, successo o fallimento che sia (Vite ha già
    # svuotato dist/ comunque prima di provare a compilare).
    local canzonieri_dir="${PROJECT_ROOT}/frontend/dist/client/pdf/canzonieri"
    local canzonieri_backup="${PROJECT_ROOT}/frontend/.cache/canzonieri"
    if [[ -d "$canzonieri_dir" ]]; then
        rm -rf "$canzonieri_backup"
        mkdir -p "$(dirname "$canzonieri_backup")"
        mv "$canzonieri_dir" "$canzonieri_backup"
    fi

    info "Avvio build Astro..."
    local start_time=$SECONDS

    local logfile
    logfile=$(mktemp)

    set +e
    (cd "${PROJECT_ROOT}/frontend" && npm run build) >"$logfile" 2>&1 &
    local pid=$!

    local count=0 pct=0
    while kill -0 "$pid" 2>/dev/null; do
        count=$(find "${PROJECT_ROOT}/frontend/dist" -name "*.html" 2>/dev/null | wc -l | tr -d ' ')
        if [[ "$count" -gt 0 ]]; then
            pct=$((count * 100 / total))
            [[ "$pct" -gt 100 ]] && pct=100
            printf "\r  ${CYAN}Building...${NC} %d/%d nodi (%d%%)" "$count" "$total" "$pct"
        fi
        sleep 0.5
    done

    wait "$pid"
    local exit_code=$?
    set -e

    if [[ -d "$canzonieri_backup" ]]; then
        mkdir -p "${PROJECT_ROOT}/frontend/dist/client/pdf"
        mv "$canzonieri_backup" "$canzonieri_dir"
    fi

    count=$(find "${PROJECT_ROOT}/frontend/dist" -name "*.html" 2>/dev/null | wc -l | tr -d ' ')

    if [[ $exit_code -eq 0 ]]; then
        local elapsed=$(( SECONDS - start_time ))
        local mins=$(( elapsed / 60 ))
        local secs=$(( elapsed % 60 ))
        printf "\r  ${GREEN}✓${NC} Build completata: %d pagine generate (da %d nodi) in %dm %ds    \n" "$count" "$total" "$mins" "$secs"
        # Marker scritto solo a build completa: il container aspetta questo file
        # prima di avviare Node, evitando race condition sui chunk SSR.
        touch "${PROJECT_ROOT}/frontend/dist/.build-complete"
        # astro-node serve sia lo statico (letto da disco a ogni richiesta,
        # nessun restart necessario) sia l'SSR (manifest delle rotte caricato
        # in memoria all'avvio del processo Node: senza restart continuerebbe
        # a servire le rotte SSR — es. /canzonieri — della build precedente).
        # astro-static non esiste più (vedi docker-compose.astro-nginx.yaml).
        docker restart ddev-ildeposito-astro-node >/dev/null 2>&1
        ok "Container frontend riavviato → https://frontend.ildeposito.ddev.site"
    else
        printf "\n"
        error "Build fallita (exit code: ${exit_code})"
        echo ""
        cat "$logfile"
        rm -f "$logfile"
        exit "$exit_code"
    fi

    rm -f "$logfile"
}

cmd_canzonieri() {
    local dist_client="${PROJECT_ROOT}/frontend/dist/client"
    if [[ ! -d "$dist_client" ]]; then
        error "Build statica non trovata in frontend/dist/client"
        info "Esegui prima: ./local.sh build"
        exit 1
    fi

    if [[ ! -f "${PROJECT_ROOT}/frontend/.env" ]]; then
        error "frontend/.env non trovato"
        exit 1
    fi
    # DRUPAL_API_URL locale (http://ildeposito.ddev.site): lo script gira
    # fuori dalla pipeline Vite/Astro, quindi va eseguito direttamente con
    # node e la env non viene caricata da sola come durante 'npm run build'.
    set -a
    source "${PROJECT_ROOT}/frontend/.env"
    set +a

    info "Generazione canzonieri (può richiedere qualche minuto)..."
    if (cd "${PROJECT_ROOT}/frontend" && CANZONIERI_OUT_DIR="${dist_client}/pdf/canzonieri" node scripts/generate-canzonieri.mjs); then
        ok "Canzonieri generati in frontend/dist/client/pdf/canzonieri"
        # dist/ è montato nel container astro-node: i file nuovi sono serviti
        # subito (lettura da disco a ogni richiesta), nessun restart necessario.
        info "PDF:    https://frontend.ildeposito.ddev.site/pdf/canzonieri/"
        info "Pagina: https://frontend.ildeposito.ddev.site/canzonieri"
    else
        error "Generazione canzonieri fallita"
        exit 1
    fi
}

npm_dryrun_conflicts() {
    local frontend_dir="${PROJECT_ROOT}/frontend"
    local dryrun_output
    dryrun_output=$(cd "$frontend_dir" && npm update --dry-run 2>&1) || true

    local conflicts
    conflicts=$(echo "$dryrun_output" | python3 -c "
import sys, re

lines = sys.stdin.read().splitlines()
changes = {}
peer_warnings = []

for line in lines:
    stripped = line.strip()
    m = re.match(r'^change\s+(\S+)\s+(\S+)\s+=>\s+(\S+)$', stripped)
    if m:
        name, old_ver, new_ver = m.groups()
        changes[name] = (old_ver, new_ver)
    if 'ERESOLVE' in stripped or 'peer dep' in stripped.lower():
        peer_warnings.append(stripped)

critical = ['vite', 'rollup', 'rolldown', 'esbuild', 'lightningcss']
conflicts = []

for name in critical:
    if name in changes:
        old_v, new_v = changes[name]
        old_major = old_v.split('.')[0]
        new_major = new_v.split('.')[0]
        if old_major != new_major:
            conflicts.append(f'{name}: {old_v} -> {new_v} (major {old_major} -> {new_major})')

for w in peer_warnings:
    conflicts.append(f'npm: {w}')

for c in conflicts:
    print(c)
" 2>/dev/null)

    echo "$conflicts"
}

cmd_outdated() {
    local drupal_count=0 npm_count=0 drupal_security=0 npm_security=0

    printf "\n${BOLD}═══ Backend (Drupal/Composer) ═══${NC}\n\n"
    info "Controllo pacchetti drupal/* outdated..."

    local composer_output
    composer_output=$(ddev composer outdated 'drupal/*' --direct --format=json 2>/dev/null) || true

    if [[ -n "$composer_output" ]]; then
        drupal_count=$(echo "$composer_output" | python3 -c "import sys,json; data=json.load(sys.stdin); print(len(data.get('installed',[])))" 2>/dev/null || echo "0")

        if [[ "$drupal_count" -gt 0 ]]; then
            printf "  ${YELLOW}%-40s %-12s %-12s %s${NC}\n" "PACCHETTO" "ATTUALE" "DISPONIBILE" "TIPO"
            echo "$composer_output" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for pkg in data.get('installed', []):
    name = pkg.get('name','')
    current = pkg.get('version','')
    latest = pkg.get('latest','')
    abandoned = ' ⚠ ABBANDONATO' if pkg.get('abandoned') else ''
    # semver major = major upgrade
    cur_parts = current.lstrip('v').split('.')
    lat_parts = latest.lstrip('v').split('.')
    if cur_parts[0] != lat_parts[0]:
        tipo = 'MAJOR'
    elif len(cur_parts) > 1 and len(lat_parts) > 1 and cur_parts[1] != lat_parts[1]:
        tipo = 'MINOR'
    else:
        tipo = 'PATCH'
    print(f'  {name:<40} {current:<12} {latest:<12} {tipo}{abandoned}')
" 2>/dev/null
        else
            ok "Tutti i pacchetti drupal/* sono aggiornati"
        fi
    else
        ok "Tutti i pacchetti drupal/* sono aggiornati"
    fi

    # Drupal security advisories
    info "Controllo vulnerabilità Composer..."
    local composer_audit
    composer_audit=$(ddev composer audit --format=json 2>/dev/null) || true
    if [[ -n "$composer_audit" ]]; then
        drupal_security=$(echo "$composer_audit" | python3 -c "
import sys, json
data = json.load(sys.stdin)
advisories = data.get('advisories', {})
count = sum(len(v) for v in advisories.values())
print(count)
" 2>/dev/null || echo "0")
        if [[ "$drupal_security" -gt 0 ]]; then
            warn "Trovate ${drupal_security} vulnerabilità note!"
            echo "$composer_audit" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for pkg, advs in data.get('advisories', {}).items():
    for adv in advs:
        title = adv.get('title', 'N/A')
        print(f'  \033[0;31m✗\033[0m {pkg}: {title}')
" 2>/dev/null
        else
            ok "Nessuna vulnerabilità nota (composer audit)"
        fi
    else
        ok "Nessuna vulnerabilità nota (composer audit)"
    fi

    printf "\n${BOLD}═══ Frontend (Astro/npm) ═══${NC}\n\n"
    info "Controllo pacchetti npm outdated..."

    local npm_output
    npm_output=$(cd "${PROJECT_ROOT}/frontend" && npm outdated --json 2>/dev/null) || true

    if [[ -n "$npm_output" && "$npm_output" != "{}" ]]; then
        npm_count=$(echo "$npm_output" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")

        if [[ "$npm_count" -gt 0 ]]; then
            printf "  ${YELLOW}%-35s %-12s %-12s %-12s %s${NC}\n" "PACCHETTO" "ATTUALE" "WANTED" "LATEST" "TIPO"
            echo "$npm_output" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for name, info in sorted(data.items()):
    current = info.get('current', '?')
    wanted = info.get('wanted', '?')
    latest = info.get('latest', '?')
    cur_parts = current.split('.')
    lat_parts = latest.split('.')
    if cur_parts[0] != lat_parts[0]:
        tipo = 'MAJOR'
    elif len(cur_parts) > 1 and len(lat_parts) > 1 and cur_parts[1] != lat_parts[1]:
        tipo = 'MINOR'
    else:
        tipo = 'PATCH'
    print(f'  {name:<35} {current:<12} {wanted:<12} {latest:<12} {tipo}')
" 2>/dev/null
        fi
    else
        ok "Tutti i pacchetti npm sono aggiornati"
    fi

    # npm audit
    info "Controllo vulnerabilità npm..."
    local npm_audit
    npm_audit=$(cd "${PROJECT_ROOT}/frontend" && npm audit --json 2>/dev/null) || true
    if [[ -n "$npm_audit" ]]; then
        npm_security=$(echo "$npm_audit" | python3 -c "
import sys, json
data = json.load(sys.stdin)
meta = data.get('metadata', {}).get('vulnerabilities', {})
total = meta.get('low',0) + meta.get('moderate',0) + meta.get('high',0) + meta.get('critical',0)
print(total)
" 2>/dev/null || echo "0")
        if [[ "$npm_security" -gt 0 ]]; then
            warn "Trovate ${npm_security} vulnerabilità!"
            echo "$npm_audit" | python3 -c "
import sys, json
data = json.load(sys.stdin)
meta = data.get('metadata', {}).get('vulnerabilities', {})
for sev in ['critical', 'high', 'moderate', 'low']:
    count = meta.get(sev, 0)
    if count > 0:
        icon = '\033[0;31m✗\033[0m' if sev in ('critical','high') else '\033[0;33m⚠\033[0m'
        print(f'  {icon} {count} {sev}')
" 2>/dev/null
        else
            ok "Nessuna vulnerabilità nota (npm audit)"
        fi
    else
        ok "Nessuna vulnerabilità nota (npm audit)"
    fi

    # Analisi compatibilità
    local npm_conflicts=0
    if [[ "$npm_count" -gt 0 ]]; then
        info "Simulazione aggiornamento (dry-run)..."
        local conflicts
        conflicts=$(npm_dryrun_conflicts)
        if [[ -n "$conflicts" ]]; then
            npm_conflicts=$(echo "$conflicts" | wc -l | tr -d ' ')
            echo ""
            printf "  ${RED}${BOLD}⚠ Incompatibilità rilevate:${NC}\n"
            while IFS= read -r line; do
                printf "    ${RED}✗${NC} %s\n" "$line"
            done <<< "$conflicts"
            echo ""
            warn "upgrade frontend potrebbe rompere la build — aggiornare i pacchetti singolarmente"
        else
            ok "Nessuna incompatibilità rilevata nella simulazione"
        fi
    fi

    # Resoconto finale
    printf "\n${BOLD}═══ Resoconto ═══${NC}\n\n"
    printf "  Drupal (drupal/*):  ${BOLD}%d${NC} pacchetti da aggiornare\n" "$drupal_count"
    printf "  Frontend (npm):     ${BOLD}%d${NC} pacchetti da aggiornare\n" "$npm_count"
    if [[ "$npm_conflicts" -gt 0 ]]; then
        printf "  ${RED}Compatibilità:      %d conflitti — upgrade manuale consigliato${NC}\n" "$npm_conflicts"
    fi
    if [[ "$drupal_security" -gt 0 || "$npm_security" -gt 0 ]]; then
        printf "  ${RED}Sicurezza:          %d composer + %d npm vulnerabilità${NC}\n" "$drupal_security" "$npm_security"
    else
        printf "  ${GREEN}Sicurezza:          Nessuna vulnerabilità nota${NC}\n"
    fi
    echo ""
}

cmd_upgrade() {
    local target="${1:-}"
    if [[ -z "$target" ]]; then
        error "Specificare un target: backend o frontend"
        info "Uso: ./local.sh upgrade <backend|frontend>"
        exit 1
    fi

    case "$target" in
        backend)
            cmd_upgrade_backend
            ;;
        frontend)
            cmd_upgrade_frontend
            ;;
        *)
            error "Target sconosciuto: $target"
            info "Uso: ./local.sh upgrade <backend|frontend>"
            exit 1
            ;;
    esac
}

cmd_upgrade_backend() {
    # Workaround temporaneo per masterminds/html5 (Drupal #3650007):
    # l'alias "2.14.0 as 2.12.0" aggira il vincolo ~2.12.0 di core-recommended
    # finché Drupal core non rilascia una versione che consente html5 >=2.14.
    # Al primo upgrade in cui il core lo permette, va rimosso PRIMA dell'update:
    # con ~2.14.0 l'alias stesso creerebbe un conflitto. Verifichiamo con un
    # dry-run senza alias e lo ripristiniamo se il core è ancora vecchio.
    local composer_json="${PROJECT_ROOT}/backend/composer.json"
    if grep -q '"masterminds/html5": "2.14.0 as 2.12.0"' "$composer_json"; then
        # La prova gira dentro il container su copie temporanee (COMPOSER=...)
        # per non alterare composer.json sull'host: Mutagen sincronizza in
        # asincrono e un rimuovi/ripristina rapido lascerebbe il container
        # con il file vecchio al momento dell'update vero.
        local probe
        probe=$(base64 <<'PROBE'
cp composer.json .composer-probe.json
cp composer.lock .composer-probe.lock
sed -i '/"masterminds\/html5": "2.14.0 as 2.12.0"/d' .composer-probe.json
COMPOSER=.composer-probe.json composer update --with-dependencies 'drupal/*' --dry-run >/dev/null 2>&1
rc=$?
rm -f .composer-probe.json .composer-probe.lock
exit $rc
PROBE
)
        if ddev exec --dir /var/www/html/backend sh -c "echo '$probe' | base64 -d | sh" >/dev/null 2>&1; then
            python3 - "$composer_json" <<'PY'
import sys
path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()
filtered = [line for line in lines if '"masterminds/html5": "2.14.0 as 2.12.0"' not in line]
if len(filtered) != len(lines) - 1:
    sys.exit("Riga dell'alias masterminds/html5 non trovata una sola volta")
with open(path, 'w') as f:
    f.writelines(filtered)
PY
            ddev mutagen sync >/dev/null 2>&1 || true
            ok "Alias masterminds/html5 non più necessario: rimosso automaticamente"
        else
            info "Alias masterminds/html5 ancora necessario (core-recommended vincola ~2.12.0)"
        fi
    fi

    info "Aggiornamento pacchetti drupal/*..."

    ddev composer update --with-dependencies 'drupal/*'
    local exit_code=$?

    if [[ $exit_code -eq 0 ]]; then
        ok "Pacchetti drupal/* aggiornati"
        echo ""
        info "Eseguo database update e cache rebuild..."
        ddev drush updatedb -y
        ddev drush cr
        ok "Database aggiornato e cache pulita"
        echo ""
        warn "Ricorda di verificare il sito e committare composer.json + composer.lock"
    else
        error "Aggiornamento fallito (exit code: ${exit_code})"
        exit "$exit_code"
    fi
}

cmd_upgrade_frontend() {
    local frontend_dir="${PROJECT_ROOT}/frontend"

    # Pre-check: simulazione dry-run per incompatibilità
    info "Simulazione aggiornamento (dry-run)..."
    local conflicts
    conflicts=$(npm_dryrun_conflicts)

    if [[ -n "$conflicts" ]]; then
        echo ""
        printf "  ${RED}${BOLD}⚠ Incompatibilità rilevate:${NC}\n"
        while IFS= read -r line; do
            printf "    ${RED}✗${NC} %s\n" "$line"
        done <<< "$conflicts"
        echo ""
        error "Aggiornamento bloccato — major bump su dipendenze di build"
        info "Aggiorna i pacchetti singolarmente per evitare conflitti:"
        info "  cd frontend && npm install <pacchetto>@<versione>"
        info "Usa ./local.sh outdated per la lista completa"
        exit 1
    fi

    ok "Nessuna incompatibilità rilevata"
    echo ""
    info "Aggiornamento pacchetti npm..."

    # Backup lockfile per rollback in caso di build rotta
    cp "${frontend_dir}/package-lock.json" "${frontend_dir}/package-lock.json.bak"

    (cd "$frontend_dir" && npm update)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        error "npm update fallito (exit code: ${exit_code})"
        mv "${frontend_dir}/package-lock.json.bak" "${frontend_dir}/package-lock.json"
        exit "$exit_code"
    fi

    ok "Pacchetti npm aggiornati (entro i range di package.json)"
    # npm update (host) rimuove i binding linux/arm64 usati dai container.
    ensure_native_bindings
    echo ""
    info "Verifico build..."

    if (cd "$frontend_dir" && npm run build) >/dev/null 2>&1; then
        rm -f "${frontend_dir}/package-lock.json.bak"
        ok "Build completata con successo"
        echo ""
        warn "Ricorda di verificare il sito e committare package.json + package-lock.json"
    else
        warn "Build fallita — rollback del lockfile in corso..."
        mv "${frontend_dir}/package-lock.json.bak" "${frontend_dir}/package-lock.json"
        (cd "$frontend_dir" && npm ci) >/dev/null 2>&1
        ok "Rollback completato, pacchetti ripristinati"
        echo ""
        error "Alcuni aggiornamenti rompono la build"
        info "Aggiorna i pacchetti singolarmente con: cd frontend && npm install <pacchetto>@<versione>"
        exit 1
    fi
}

cmd_linkcheck() {
    local dist="${PROJECT_ROOT}/frontend/dist/client"
    if [[ ! -d "$dist" ]]; then
        error "Build statica non trovata in ${dist}"
        info "Esegui prima: ./local.sh build"
        exit 1
    fi
    if [[ " $* " == *" --check-external "* ]]; then
        info "Verifica link interni ed esterni sul build statico..."
    else
        info "Verifica link interni sul build statico..."
    fi
    node "${PROJECT_ROOT}/frontend/scripts/linkcheck.mjs" "$dist" "$@"
}

cmd_allinea() {
    local env="${1:-}"

    if [[ "$env" != "stage" && "$env" != "prod" ]]; then
        error "Specificare l'ambiente: stage o prod"
        info "Uso: ./local.sh allinea <stage|prod>"
        exit 1
    fi

    local remote_host="ubuntu@ildeposito.org"
    local remote_root="/home/ubuntu/sergej/websites/ildeposito/${env}"
    local remote_dump="${remote_root}/backup/backup.sql"
    local remote_files="${remote_root}/backend/web/sites/default/files/"
    local local_files="${PROJECT_ROOT}/backend/web/sites/default/files/"

    warn "Questo sovrascrive il database e i file locali con quelli di '${env}'."
    if [[ "$env" == "prod" ]]; then
        warn "Stai per scaricare dati di PRODUZIONE sulla macchina locale."
    fi
    read -r -p "Continuare? [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]] || { info "Annullato"; exit 0; }

    info "Avvio DDEV (se non già attivo)..."
    run_step "Avvio DDEV" ddev start
    ok "DDEV attivo"

    info "Scarico il dump da ${env}..."
    local tmp_dump
    tmp_dump=$(mktemp /tmp/ildeposito-allinea-XXXX).sql
    run_step "Download dump (${remote_host}:${remote_dump})" scp "${remote_host}:${remote_dump}" "$tmp_dump"
    ok "Dump scaricato"

    info "Svuoto il database locale..."
    run_step "Svuotamento database" ddev drush sql:drop -y
    ok "Database locale svuotato"

    info "Importo il dump di ${env}..."
    run_step "Import dump" ddev import-db --file="$tmp_dump"
    rm -f "$tmp_dump"
    ok "Dump importato"

    info "Sincronizzo sites/default/files da ${env} (rsync, con --delete)..."
    run_step "Sincronizzazione file" rsync -az --delete "${remote_host}:${remote_files}" "$local_files"
    ok "File sincronizzati"

    info "Sistemo i permessi di sites/default/files..."
    run_step "Fix permessi" ddev exec -u root sh -c "
        chown -R www-data:www-data backend/web/sites/default/files &&
        find backend/web/sites/default/files -type d -exec chmod 2775 {} + &&
        find backend/web/sites/default/files -type f -exec chmod 664 {} +"
    ok "Permessi sistemati"

    info "Composer install..."
    run_step "Composer install" ddev composer install
    ok "Dipendenze installate"

    info "Database update..."
    run_step "Database update" ddev drush updatedb -y
    ok "Database aggiornato"

    info "Import configurazione..."
    run_step "Import configurazione" ddev drush config:import -y
    ok "Configurazione importata"

    info "Cache rebuild..."
    run_step "Cache rebuild" ddev drush cr
    ok "Cache pulita"

    ok "Allineamento da ${env} completato, avvio build frontend..."
    cmd_build
}

usage() {
    printf "%bUso:%b ./local.sh <comando>\n" "$BOLD" "$NC"
    echo ""
    printf "%bComandi:%b\n" "$BOLD" "$NC"
    printf "  %b%-22s%b %s\n" "$CYAN"   "up"               "$NC" "Avvia l'ambiente locale (DDEV)"
    printf "  %b%-22s%b %s\n" "$CYAN"   "stop"             "$NC" "Arresta l'ambiente locale"
    printf "  %b%-22s%b %s\n" "$CYAN"   "restart"          "$NC" "Riavvia l'ambiente locale"
    printf "  %b%-22s%b %s\n" "$CYAN"   "build"            "$NC" "Build statica del frontend Astro (con progresso)"
    printf "  %b%-22s%b %s\n" "$CYAN"   "canzonieri"       "$NC" "Rigenera i canzonieri collettivi in frontend/dist/client/pdf/canzonieri (richiede build)"
    printf "  %b%-22s%b %s\n" "$CYAN"   "linkcheck"        "$NC" "Verifica link interni rotti nel build statico"
    printf "  %b%-22s%b %s\n" "$CYAN"   ""                 "$NC" "  --check-external verifica anche i link esterni via HTTP (YouTube via oEmbed)"
    printf "  %b%-22s%b %s\n" "$CYAN"   ""                 "$NC" "  --timeout=ms --concurrency=n (default 8000ms, 8 richieste parallele)"
    printf "  %b%-22s%b %s\n" "$CYAN"   "outdated"    "$NC" "Verifica aggiornamenti backend e frontend"
    printf "  %b%-22s%b %s\n" "$CYAN"   "upgrade <target>" "$NC" "Aggiorna pacchetti (target: backend | frontend)"
    printf "  %b%-22s%b %s\n" "$CYAN"   "allinea <ambiente>" "$NC" "Allinea DB e file da remoto (ambienti: stage, prod)"
}

cmd_completions() {
    cat <<'COMP'
_local_sh() {
    local commands=(
        'up:Avvia l'\''ambiente locale (DDEV)'
        'stop:Arresta l'\''ambiente locale'
        'restart:Riavvia l'\''ambiente locale'
        'build:Build statica del frontend Astro'
        'canzonieri:Rigenera i canzonieri collettivi'
        'linkcheck:Verifica link interni rotti nel build statico'
        'outdated:Verifica aggiornamenti backend e frontend'
        'upgrade:Aggiorna pacchetti (backend | frontend)'
        'allinea:Allinea DB e file da remoto'
        'help:Mostra l'\''aiuto'
    )

    if (( CURRENT == 2 )); then
        _describe 'comando' commands
    elif (( CURRENT == 3 )) && [[ "${words[2]}" == "upgrade" ]]; then
        local targets=('backend:Aggiorna drupal/*' 'frontend:Aggiorna pacchetti npm')
        _describe 'target' targets
    elif (( CURRENT == 3 )) && [[ "${words[2]}" == "allinea" ]]; then
        local envs=('stage:Allinea da staging' 'prod:Allinea da produzione')
        _describe 'ambiente' envs
    fi
}
compdef _local_sh local.sh
compdef _local_sh ./local.sh
COMP
}

case "${1:-}" in
    up)                cmd_up ;;
    stop)              cmd_stop ;;
    restart)           cmd_restart ;;
    build)             cmd_build ;;
    canzonieri)        cmd_canzonieri ;;
    linkcheck)         shift; cmd_linkcheck "$@" ;;
    outdated)     cmd_outdated ;;
    upgrade)           cmd_upgrade "${2:-}" ;;
    allinea)           cmd_allinea "${2:-}" ;;
    completions)       cmd_completions ;;
    -h | --help | help) usage ;;
    "")                usage; exit 1 ;;
    *)                 error "Comando sconosciuto: $1"; usage; exit 1 ;;
esac
