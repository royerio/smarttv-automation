#!/bin/bash
# comandos.sh - Enciende la pantalla y abre la app de IPTV en el televisor.
# La app (IPTV_APP en smarttv.conf) vuelve sola al último canal visto, pero
# en la lista de canales: se pulsa OK IPTV_OK_PRESSES veces para verlo en grande.
# Al final deja el volumen en IPTV_VOL_UP_PRESSES (lo baja a 0 y lo sube).

set -euo pipefail

# Cargar configuración y funciones comunes
source /etc/smarttv-automation/smarttv.conf 2>/dev/null || {
    # Fallback si no está en /etc
    ADB_COMMAND="/usr/bin/adb"
    IPTV_APP="ar.tvplayer.tv"
    IPTV_WAIT=5
    IPTV_OK_PRESSES=2
    IPTV_OK_DELAY=1
    IPTV_VOL_DOWN_PRESSES=100
    IPTV_VOL_UP_PRESSES=5
    COMANDOS_LOG="/var/log/comandos.log"
}
source "${COMMON_FUNCTIONS:-/usr/local/bin/smarttv/common-functions.sh}" 2>/dev/null || {
    # Fallback simplificado sin funciones
    log_info()    { echo "[$(date '+%Y-%m-%d %H:%M:%S')] INFO: $*"    >> "$COMANDOS_LOG"; }
    log_warning() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARNING: $*" >> "$COMANDOS_LOG"; }
    log_error()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*"   >> "$COMANDOS_LOG"; }
    cleanup()     { :; }
}

trap cleanup EXIT

log_info "=== Ejecutando comandos.sh ==="

# Validar que ADB está disponible
if ! command -v "$ADB_COMMAND" >/dev/null 2>&1; then
    log_error "ADB no encontrado"
    exit 1
fi

# Función auxiliar para ejecutar comando ADB con validación
adb_cmd() {
    local description="$1"
    shift
    local output

    log_info "→ $description"

    if ! output=$("$ADB_COMMAND" "$@" 2>&1); then
        log_error "✗ Falló: $description"
        log_error "Output: $output"
        return 1
    fi

    return 0
}

# 1. Encender la pantalla
# KEYCODE_WAKEUP (224) solo enciende: si la pantalla ya está encendida no hace nada.
# (No usar KEYCODE_POWER (26): alterna encendido/apagado y apagaría una TV ya encendida.)
if "$ADB_COMMAND" shell dumpsys power 2>/dev/null | grep -q "mWakefulness=Awake"; then
    log_info "Pantalla ya encendida"
else
    adb_cmd "Encendiendo pantalla" shell input keyevent 224 || {
        log_error "Falló encender la pantalla"
        exit 1
    }
    sleep 3
fi

# 2. Ir a la pantalla principal, para partir siempre del mismo estado
adb_cmd "Ir a pantalla principal" shell input keyevent 3 || {
    log_error "Falló ir a home"
    exit 1
}
sleep 2

# 3. Abrir la app de IPTV (retoma el último canal)
adb_cmd "Abriendo $IPTV_APP" shell monkey -p "$IPTV_APP" -c android.intent.category.LAUNCHER 1 || {
    log_error "Falló abrir $IPTV_APP"
    exit 1
}
sleep "${IPTV_WAIT:-5}"

# 4. Comprobar que la app quedó en primer plano
if ! "$ADB_COMMAND" shell dumpsys window 2>/dev/null | grep "mCurrentFocus" | grep -q "$IPTV_APP"; then
    log_warning "La app $IPTV_APP no aparece en primer plano tras ${IPTV_WAIT:-5}s"
    exit 1
fi
log_info "$IPTV_APP en pantalla (lista de canales)"

# 5. Pulsar OK varias veces para pasar de la lista de canales a pantalla completa
ok_presses="${IPTV_OK_PRESSES:-2}"
for ((i = 1; i <= ok_presses; i++)); do
    adb_cmd "Pulsando OK ($i/$ok_presses)" shell input keyevent 23 || {
        log_error "Falló pulsar OK"
        exit 1
    }
    sleep "${IPTV_OK_DELAY:-1}"
done

# Repite un keycode N veces en una sola llamada a `input keyevent` (mucho más
# rápido que una llamada ADB por pulsación).
repeat_key() {
    local keycode="$1" times="$2"
    printf "$keycode %.0s" $(seq 1 "$times")
}

# 6. Dejar el volumen en un nivel fijo: bajarlo del todo y subir unas unidades
vol_down="${IPTV_VOL_DOWN_PRESSES:-100}"
vol_up="${IPTV_VOL_UP_PRESSES:-5}"
if (( vol_down > 0 )); then
    adb_cmd "Bajando volumen a 0 ($vol_down × volumen -)" \
        shell input keyevent $(repeat_key 25 "$vol_down") || log_warning "Falló bajar el volumen"
    sleep 1
fi
if (( vol_up > 0 )); then
    adb_cmd "Subiendo volumen $vol_up unidades" \
        shell input keyevent $(repeat_key 24 "$vol_up") || log_warning "Falló subir el volumen"
fi

log_info "✓ comandos.sh completado: $IPTV_APP en pantalla completa"
exit 0
