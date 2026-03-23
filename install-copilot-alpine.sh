#!/bin/sh
# install-copilot-alpine.sh — Instalador idempotente de GitHub Copilot CLI para Alpine Linux
# Compatible con POSIX sh / BusyBox ash
# Uso: sh install-copilot-alpine.sh [opciones]
#
# Opciones:
#   --version <vX.Y.Z|latest>   Versión a instalar (defecto: latest)
#   --install-dir <path>        Directorio destino del binario (defecto: auto)
#   --method <binary|npm|auto>  Método de instalación (defecto: auto)
#   --user                      Instalar en ~/.local/bin (sin privilegios)
#   --system                    Instalar en /usr/local/bin (requiere privilegios)
#   --force                     Reinstalar aunque ya exista
#   --dry-run                   Mostrar qué se haría sin ejecutar
#   --help                      Mostrar ayuda

set -eu

# ─────────────────────────────────────────────
# Constantes
# ─────────────────────────────────────────────
REPO="github/copilot-cli"
BASE_URL="https://github.com/${REPO}/releases"
BINARY_NAME="copilot"
SCRIPT_NAME="$(basename "$0")"

# ─────────────────────────────────────────────
# Valores por defecto (sobreescritos por flags)
# ─────────────────────────────────────────────
VERSION="latest"
INSTALL_DIR=""
METHOD="auto"
SCOPE=""          # "user" | "system" | "" (auto)
FORCE=0
DRY_RUN=0

# ─────────────────────────────────────────────
# Estado global
# ─────────────────────────────────────────────
ARCH=""
ASSET=""
PRIV_CMD=""       # "" | "sudo" | "doas"
TMPDIR_CLEAN=""

# ─────────────────────────────────────────────
# Colores (solo si la salida es un terminal)
# ─────────────────────────────────────────────
if [ -t 1 ]; then
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_CYAN='\033[0;36m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_BOLD='' C_RESET=''
fi

# ─────────────────────────────────────────────
# Logging
# ─────────────────────────────────────────────
log()  { printf "${C_GREEN}[INFO]${C_RESET}  %s\n" "$*"; }
warn() { printf "${C_YELLOW}[WARN]${C_RESET}  %s\n" "$*" >&2; }
err()  { printf "${C_RED}[ERROR]${C_RESET} %s\n" "$*" >&2; exit 1; }
step() { printf "\n${C_CYAN}${C_BOLD}=> %s${C_RESET}\n" "$*"; }

# ─────────────────────────────────────────────
# Limpieza al salir
# ─────────────────────────────────────────────
cleanup() {
    if [ -n "$TMPDIR_CLEAN" ] && [ -d "$TMPDIR_CLEAN" ]; then
        rm -rf "$TMPDIR_CLEAN"
    fi
}
trap cleanup EXIT INT TERM

# ─────────────────────────────────────────────
# Utilidades
# ─────────────────────────────────────────────
has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

need_cmd() {
    has_cmd "$1" || err "Comando requerido no encontrado: '$1'"
}

run_priv() {
    # Ejecuta un comando con privilegios si es necesario
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif [ -n "$PRIV_CMD" ]; then
        "$PRIV_CMD" "$@"
    else
        err "Se necesitan privilegios de root. Ejecuta como root, con sudo o doas."
    fi
}

make_temp_dir() {
    TMPDIR_CLEAN="$(mktemp -d)"
    log "Directorio temporal: ${TMPDIR_CLEAN}"
}

# ─────────────────────────────────────────────
# Fase 1: Validaciones iniciales
# ─────────────────────────────────────────────
detect_alpine() {
    step "Detectando entorno Alpine Linux"

    if [ ! -f /etc/os-release ]; then
        err "No se encontró /etc/os-release. ¿Es esto un sistema Linux?"
    fi

    # Cargar variables de os-release de forma segura
    _id=""
    _name=""
    _version=""
    while IFS='=' read -r key value; do
        # Eliminar comillas del valor
        value="$(printf '%s' "$value" | sed 's/^"//;s/"$//')"
        case "$key" in
            ID)             _id="$value" ;;
            PRETTY_NAME)    _name="$value" ;;
            VERSION_ID)     _version="$value" ;;
        esac
    done < /etc/os-release

    if [ "$_id" != "alpine" ]; then
        err "Este script es exclusivo para Alpine Linux. Detectado: ID=${_id:-desconocido}"
    fi

    log "Sistema:  ${_name:-Alpine Linux}"
    log "Versión:  ${_version:-desconocida}"
}

detect_arch() {
    step "Detectando arquitectura"
    local raw_arch
    raw_arch="$(uname -m)"

    case "$raw_arch" in
        x86_64)
            ARCH="x64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            err "Arquitectura no soportada: ${raw_arch}. Solo x86_64 y aarch64."
            ;;
    esac

    log "Arquitectura: ${raw_arch} → asset linux-${ARCH}"
}

detect_privilege_escalation() {
    step "Detectando privilegios"

    if [ "$(id -u)" -eq 0 ]; then
        PRIV_CMD=""
        log "Ejecutando como root"
        return
    fi

    if has_cmd sudo && sudo -n true 2>/dev/null; then
        PRIV_CMD="sudo"
        log "Usando sudo para operaciones privilegiadas"
        return
    fi

    if has_cmd sudo; then
        PRIV_CMD="sudo"
        log "sudo disponible (puede pedir contraseña)"
        return
    fi

    if has_cmd doas; then
        PRIV_CMD="doas"
        log "Usando doas para operaciones privilegiadas"
        return
    fi

    PRIV_CMD=""
    if [ "$SCOPE" = "system" ]; then
        err "No se encontró sudo ni doas y se solicitó --system. Ejecuta como root."
    fi
    warn "Sin sudo/doas. Solo se puede instalar con --user (en ~/.local/bin)"
}

resolve_install_dir() {
    step "Resolviendo directorio de instalación"

    # Si el usuario lo especificó, respetar
    if [ -n "$INSTALL_DIR" ]; then
        log "Directorio especificado: ${INSTALL_DIR}"
        return
    fi

    # Auto-resolver según scope
    if [ "$SCOPE" = "user" ]; then
        INSTALL_DIR="${HOME}/.local/bin"
    elif [ "$SCOPE" = "system" ]; then
        INSTALL_DIR="/usr/local/bin"
    elif [ "$(id -u)" -eq 0 ]; then
        INSTALL_DIR="/usr/local/bin"
        SCOPE="system"
    elif [ -n "$PRIV_CMD" ]; then
        INSTALL_DIR="/usr/local/bin"
        SCOPE="system"
    else
        INSTALL_DIR="${HOME}/.local/bin"
        SCOPE="user"
    fi

    log "Directorio destino: ${INSTALL_DIR} (${SCOPE})"
}

# ─────────────────────────────────────────────
# Fase 2: Dependencias
# ─────────────────────────────────────────────
install_apk_deps() {
    step "Verificando dependencias del sistema"
    local missing=""

    for pkg in "$@"; do
        # Mapear binario esperado al paquete apk
        local bin="$pkg"
        case "$pkg" in
            nodejs) bin="node" ;;
        esac

        if ! has_cmd "$bin"; then
            missing="${missing} ${pkg}"
        else
            log "✓ ${pkg} encontrado"
        fi
    done

    if [ -z "$missing" ]; then
        log "Todas las dependencias están presentes"
        return
    fi

    log "Instalando paquetes faltantes:${missing}"

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] apk add --no-cache${missing}"
        return
    fi

    run_priv apk add --no-cache $missing || err "Fallo al instalar dependencias:${missing}"
    log "Dependencias instaladas correctamente"
}

# ─────────────────────────────────────────────
# Fase 3: Resolución del método de instalación
# ─────────────────────────────────────────────
check_existing_installation() {
    if has_cmd "$BINARY_NAME"; then
        local current_version
        current_version="$("$BINARY_NAME" --version 2>/dev/null || echo "desconocida")"
        if [ "$FORCE" -eq 0 ]; then
            log "GitHub Copilot CLI ya instalado: ${current_version}"
            log "Usa --force para reinstalar"
            exit 0
        fi
        warn "Instalación existente detectada (${current_version}), --force activo: se reinstalará"
    fi
}

resolve_version() {
    step "Resolviendo versión"

    # Permitir override por variable de entorno
    VERSION="${COPILOT_VERSION:-$VERSION}"

    if [ "$VERSION" = "latest" ]; then
        log "Usando la última versión disponible (latest)"
    else
        # Normalizar: aceptar con o sin "v" al inicio
        case "$VERSION" in
            v*) ;;
            *)  VERSION="v${VERSION}" ;;
        esac
        log "Versión solicitada: ${VERSION}"
    fi
}

# ─────────────────────────────────────────────
# Fase 4a: Instalación por binario
# ─────────────────────────────────────────────
download_release() {
    local asset_name="copilot-linux-${ARCH}.tar.gz"
    local sums_name="SHA256SUMS.txt"
    local url_asset url_sums

    if [ "$VERSION" = "latest" ]; then
        url_asset="${BASE_URL}/latest/download/${asset_name}"
        url_sums="${BASE_URL}/latest/download/${sums_name}"
    else
        url_asset="${BASE_URL}/download/${VERSION}/${asset_name}"
        url_sums="${BASE_URL}/download/${VERSION}/${sums_name}"
    fi

    log "Descargando: ${url_asset}"

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] curl -fSL -o ${TMPDIR_CLEAN}/${asset_name} ${url_asset}"
        log "[dry-run] curl -fSL -o ${TMPDIR_CLEAN}/${sums_name} ${url_sums}"
        return 0
    fi

    curl -fSL --progress-bar \
        -o "${TMPDIR_CLEAN}/${asset_name}" \
        "$url_asset" \
    || err "Fallo al descargar ${url_asset}"

    curl -fSL -s \
        -o "${TMPDIR_CLEAN}/${sums_name}" \
        "$url_sums" \
    || warn "No se pudo descargar SHA256SUMS.txt — se omite verificación de integridad"

    ASSET="${TMPDIR_CLEAN}/${asset_name}"
}

verify_sha256() {
    local sums_file="${TMPDIR_CLEAN}/SHA256SUMS.txt"
    local asset_name

    if [ ! -f "$sums_file" ]; then
        warn "SHA256SUMS.txt no disponible, se omite verificación"
        return 0
    fi

    if ! has_cmd sha256sum; then
        warn "sha256sum no encontrado, se omite verificación"
        return 0
    fi

    asset_name="$(basename "$ASSET")"
    log "Verificando integridad de ${asset_name}..."

    # Extraer la línea relevante del archivo de sumas
    local expected_line
    expected_line="$(grep "${asset_name}" "$sums_file" || true)"

    if [ -z "$expected_line" ]; then
        warn "No se encontró suma para ${asset_name} en SHA256SUMS.txt"
        return 0
    fi

    # Crear archivo temporal con solo la línea relevante
    printf '%s\n' "$expected_line" > "${TMPDIR_CLEAN}/check.sha256"

    ( cd "$TMPDIR_CLEAN" && sha256sum -c check.sha256 ) || err "¡Verificación SHA256 falló! El archivo puede estar corrupto."

    log "✓ Integridad verificada (SHA256)"
}

extract_binary() {
    log "Extrayendo archivo..."

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] tar -xzf ${ASSET} -C ${TMPDIR_CLEAN}"
        return 0
    fi

    tar -xzf "$ASSET" -C "$TMPDIR_CLEAN" || err "Fallo al extraer ${ASSET}"

    # Buscar el binario copilot en el directorio extraído
    local found=""
    if [ -f "${TMPDIR_CLEAN}/${BINARY_NAME}" ]; then
        found="${TMPDIR_CLEAN}/${BINARY_NAME}"
    else
        # Buscar recursivamente
        found="$(find "$TMPDIR_CLEAN" -name "$BINARY_NAME" -type f | head -1)"
    fi

    if [ -z "$found" ]; then
        err "No se encontró el binario '${BINARY_NAME}' dentro del archivo descargado"
    fi

    chmod +x "$found"
    # Mover a la raíz del tmp para referencia consistente
    if [ "$found" != "${TMPDIR_CLEAN}/${BINARY_NAME}" ]; then
        mv "$found" "${TMPDIR_CLEAN}/${BINARY_NAME}"
    fi

    log "✓ Binario extraído: ${TMPDIR_CLEAN}/${BINARY_NAME}"
}

test_binary() {
    # Intenta ejecutar el binario. En Alpine (musl), un binario glibc
    # fallará con "not found" si no hay capa de compatibilidad.
    "${TMPDIR_CLEAN}/${BINARY_NAME}" --version >/dev/null 2>&1
}

install_gcompat() {
    log "Binario compilado contra glibc — instalando capa de compatibilidad (gcompat)..."

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] apk add --no-cache gcompat"
        return 0
    fi

    run_priv apk add --no-cache gcompat || {
        warn "No se pudo instalar gcompat"
        return 1
    }

    log "✓ gcompat instalado"
    return 0
}

install_binary_method() {
    step "Instalando desde release binaria oficial"

    install_apk_deps curl tar

    make_temp_dir
    download_release
    verify_sha256
    extract_binary

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] Se omite test de binario"
        return 0
    fi

    # Intentar ejecutar el binario directamente
    if test_binary; then
        log "✓ Binario compatible con este sistema"
        return 0
    fi

    warn "El binario no ejecuta directamente (probable incompatibilidad glibc/musl)"

    # Intentar con gcompat
    if install_gcompat; then
        if test_binary; then
            log "✓ Binario funciona con gcompat"
            return 0
        fi
        warn "El binario sigue sin funcionar tras instalar gcompat"
    fi

    # Falló la ruta binaria
    return 1
}

# ─────────────────────────────────────────────
# Fase 4b: Instalación por npm (fallback)
# ─────────────────────────────────────────────
install_via_npm() {
    step "Instalando mediante npm (fallback)"

    install_apk_deps nodejs npm

    # Verificar versión de Node
    local node_major
    node_major="$(node --version 2>/dev/null | sed 's/^v//' | cut -d. -f1)"
    if [ -n "$node_major" ] && [ "$node_major" -lt 22 ]; then
        warn "GitHub Copilot CLI requiere Node.js >= 22. Detectado: v${node_major}"
        warn "Puedes necesitar un repositorio de paquetes más reciente o instalar Node.js manualmente"
    fi

    local npm_pkg="@github/copilot"
    if [ "$VERSION" != "latest" ]; then
        # Eliminar "v" del prefijo para npm
        local npm_ver
        npm_ver="$(printf '%s' "$VERSION" | sed 's/^v//')"
        npm_pkg="${npm_pkg}@${npm_ver}"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        if [ "$SCOPE" = "user" ]; then
            log "[dry-run] npm install --global --prefix ~/.local ${npm_pkg}"
        else
            log "[dry-run] npm install --global ${npm_pkg}"
        fi
        return 0
    fi

    if [ "$SCOPE" = "user" ]; then
        mkdir -p "${HOME}/.local"
        npm install --global --prefix "${HOME}/.local" "$npm_pkg" \
            || err "Fallo al instalar ${npm_pkg} mediante npm"
    else
        run_priv npm install --global "$npm_pkg" \
            || err "Fallo al instalar ${npm_pkg} mediante npm (global)"
    fi

    # npm ya deja el binario en el PATH global o en ~/.local/bin
    log "✓ Instalado mediante npm"

    # No necesitamos copiar binario manualmente en este caso
    # Marcar para que la fase de instalación lo sepa
    METHOD="npm"
}

# ─────────────────────────────────────────────
# Fase 5: Colocar binario en destino
# ─────────────────────────────────────────────
install_to_destination() {
    # Si la instalación fue por npm, el binario ya está en su sitio
    if [ "$METHOD" = "npm" ]; then
        return 0
    fi

    step "Instalando binario en ${INSTALL_DIR}"

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] mkdir -p ${INSTALL_DIR}"
        log "[dry-run] cp ${TMPDIR_CLEAN}/${BINARY_NAME} ${INSTALL_DIR}/${BINARY_NAME}"
        return 0
    fi

    if [ "$SCOPE" = "system" ]; then
        run_priv mkdir -p "$INSTALL_DIR"
        run_priv cp "${TMPDIR_CLEAN}/${BINARY_NAME}" "${INSTALL_DIR}/${BINARY_NAME}"
        run_priv chmod 755 "${INSTALL_DIR}/${BINARY_NAME}"
    else
        mkdir -p "$INSTALL_DIR"
        cp "${TMPDIR_CLEAN}/${BINARY_NAME}" "${INSTALL_DIR}/${BINARY_NAME}"
        chmod 755 "${INSTALL_DIR}/${BINARY_NAME}"
    fi

    log "✓ Binario instalado en ${INSTALL_DIR}/${BINARY_NAME}"
}

# ─────────────────────────────────────────────
# Fase 5b: Asegurar PATH
# ─────────────────────────────────────────────
ensure_path() {
    step "Verificando PATH"

    case ":${PATH}:" in
        *":${INSTALL_DIR}:"*)
            log "✓ ${INSTALL_DIR} ya está en PATH"
            return 0
            ;;
    esac

    warn "${INSTALL_DIR} no está en tu PATH actual"
    printf "\n"
    printf "  Añade esto a tu archivo de perfil de shell:\n"
    printf "\n"
    printf "    ${C_BOLD}export PATH=\"%s:\$PATH\"${C_RESET}\n" "$INSTALL_DIR"
    printf "\n"
    printf "  Archivos comunes en Alpine:\n"
    printf "    ~/.profile   (sh / login shells)\n"
    printf "    ~/.ashrc     (ash interactivo, si ENV=~/.ashrc)\n"
    printf "    ~/.bashrc    (si usas bash)\n"
    printf "\n"
    printf "  Para aplicarlo en la sesión actual:\n"
    printf "\n"
    printf "    ${C_BOLD}export PATH=\"%s:\$PATH\"${C_RESET}\n" "$INSTALL_DIR"
    printf "\n"

    # Exportar para que la verificación posterior funcione en esta sesión
    export PATH="${INSTALL_DIR}:${PATH}"
}

# ─────────────────────────────────────────────
# Fase 6: Verificación
# ─────────────────────────────────────────────
verify_installation() {
    step "Verificando instalación"

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] Se omite verificación"
        return 0
    fi

    if ! has_cmd "$BINARY_NAME"; then
        err "El comando '${BINARY_NAME}' no se encuentra en PATH tras la instalación"
    fi

    local installed_version
    installed_version="$("$BINARY_NAME" --version 2>/dev/null || echo "no disponible")"

    log "✓ Comando '${BINARY_NAME}' encontrado: $(command -v "$BINARY_NAME")"
    log "✓ Versión: ${installed_version}"
}

# ─────────────────────────────────────────────
# Fase 7: Post-instalación
# ─────────────────────────────────────────────
show_next_steps() {
    step "¡Instalación completada!"

    printf "\n"
    printf "  ${C_BOLD}Siguientes pasos:${C_RESET}\n"
    printf "\n"
    printf "  ${C_CYAN}1. Autenticarse:${C_RESET}\n"
    printf "     Ejecuta '${C_BOLD}copilot${C_RESET}' y usa ${C_BOLD}/login${C_RESET} cuando se solicite\n"
    printf "     O exporta un token: ${C_BOLD}export COPILOT_GITHUB_TOKEN=<tu-token>${C_RESET}\n"
    printf "\n"
    printf "  ${C_CYAN}2. Primeros comandos:${C_RESET}\n"
    printf "     ${C_BOLD}copilot suggest \"listar archivos por tamaño\"${C_RESET}\n"
    printf "     ${C_BOLD}copilot explain \"awk '{print \$1}'\"${C_RESET}\n"
    printf "\n"
    printf "  ${C_CYAN}3. Obtener ayuda:${C_RESET}\n"
    printf "     ${C_BOLD}copilot --help${C_RESET}\n"
    printf "\n"
    printf "  ${C_CYAN}4. Desinstalar:${C_RESET}\n"
    if [ "$METHOD" = "npm" ]; then
        if [ "$SCOPE" = "user" ]; then
            printf "     ${C_BOLD}npm uninstall --global --prefix ~/.local @github/copilot${C_RESET}\n"
        else
            printf "     ${C_BOLD}npm uninstall --global @github/copilot${C_RESET}\n"
        fi
    else
        printf "     ${C_BOLD}rm ${INSTALL_DIR}/${BINARY_NAME}${C_RESET}\n"
    fi
    printf "\n"
}

# ─────────────────────────────────────────────
# Ayuda
# ─────────────────────────────────────────────
show_help() {
    cat <<'EOF'
install-copilot-alpine.sh — Instalador de GitHub Copilot CLI para Alpine Linux

Uso:
  sh install-copilot-alpine.sh [opciones]

Opciones:
  --version <vX.Y.Z|latest>   Versión a instalar (defecto: latest)
                               También configurable con COPILOT_VERSION=...
  --install-dir <path>        Directorio destino del binario
  --method <binary|npm|auto>  Método de instalación (defecto: auto)
  --user                      Instalar en ~/.local/bin (sin privilegios)
  --system                    Instalar en /usr/local/bin (requiere privilegios)
  --force                     Reinstalar aunque ya exista
  --dry-run                   Mostrar qué se haría sin ejecutar
  --help                      Mostrar esta ayuda

Variables de entorno:
  COPILOT_VERSION              Override para --version

Ejemplos:
  sh install-copilot-alpine.sh
  sh install-copilot-alpine.sh --user --method binary
  sh install-copilot-alpine.sh --version v1.0.11-1 --force
  COPILOT_VERSION=v1.0.10 sh install-copilot-alpine.sh --dry-run
EOF
    exit 0
}

# ─────────────────────────────────────────────
# Parseo de argumentos
# ─────────────────────────────────────────────
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --version)
                [ $# -ge 2 ] || err "--version requiere un argumento"
                VERSION="$2"
                shift 2
                ;;
            --version=*)
                VERSION="${1#--version=}"
                shift
                ;;
            --install-dir)
                [ $# -ge 2 ] || err "--install-dir requiere un argumento"
                INSTALL_DIR="$2"
                shift 2
                ;;
            --install-dir=*)
                INSTALL_DIR="${1#--install-dir=}"
                shift
                ;;
            --method)
                [ $# -ge 2 ] || err "--method requiere un argumento"
                METHOD="$2"
                shift 2
                ;;
            --method=*)
                METHOD="${1#--method=}"
                shift
                ;;
            --user)
                SCOPE="user"
                shift
                ;;
            --system)
                SCOPE="system"
                shift
                ;;
            --force)
                FORCE=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --help|-h)
                show_help
                ;;
            *)
                err "Opción desconocida: $1 (usa --help para ver las opciones)"
                ;;
        esac
    done

    # Validar método
    case "$METHOD" in
        auto|binary|npm) ;;
        *) err "Método inválido: '${METHOD}'. Usa: auto, binary o npm" ;;
    esac
}

# ─────────────────────────────────────────────
# Función principal
# ─────────────────────────────────────────────
main() {
    parse_args "$@"

    printf "${C_BOLD}╔══════════════════════════════════════════════════╗${C_RESET}\n"
    printf "${C_BOLD}║  GitHub Copilot CLI — Instalador para Alpine    ║${C_RESET}\n"
    printf "${C_BOLD}╚══════════════════════════════════════════════════╝${C_RESET}\n"

    if [ "$DRY_RUN" -eq 1 ]; then
        warn "Modo dry-run: no se realizarán cambios"
    fi

    # Fase 1: Validaciones
    detect_alpine
    detect_arch
    detect_privilege_escalation
    resolve_install_dir
    resolve_version

    # Idempotencia
    check_existing_installation

    # Fase 4: Instalación según método
    local binary_ok=0
    case "$METHOD" in
        binary)
            install_binary_method || err "La instalación por binario falló y --method=binary fue especificado"
            binary_ok=1
            ;;
        npm)
            install_via_npm
            ;;
        auto)
            if install_binary_method; then
                binary_ok=1
            else
                warn "Ruta binaria falló, intentando fallback npm..."
                install_via_npm
            fi
            ;;
    esac

    # Fase 5: Colocar en destino + PATH
    if [ "$binary_ok" -eq 1 ]; then
        install_to_destination
    fi
    ensure_path

    # Fase 6 y 7: Verificar + mensajes finales
    verify_installation
    show_next_steps
}

main "$@"
