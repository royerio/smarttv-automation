#!/bin/bash
# adb-autoreconnect.sh - Mantiene conexión ADB activa

set -euo pipefail

# Cargar configuración y funciones comunes
source /etc/smarttv-automation/smarttv.conf || {
    echo "ERROR: No se pudo cargar configuración" >&2
    exit 1
}
source "$COMMON_FUNCTIONS" || {
    echo "ERROR: No se pudo cargar funciones comunes" >&2
    exit 1
}

trap cleanup EXIT

# Verificar dependencias
check_dependencies adb || exit 1

log_info "=== Iniciando ADB Auto-Reconnect Service ==="
log_info "Target: $ADB_TARGET"

# "unauthorized" significa que la TV muestra (o mostró) el mensaje
# "¿Permitir la depuración?". Si se reconecta enseguida, la TV cierra ese
# mensaje y abre otro, y no da tiempo a aceptarlo: se espera este margen
# (segundos) antes de forzar otra reconexión.
UNAUTHORIZED_GRACE="${ADB_UNAUTHORIZED_GRACE:-60}"
last_unauth_reset=0

local_connect() {
    local state now
    state=$(adb_state "$ADB_TARGET" || true)

    if [[ "$state" == "unauthorized" ]]; then
        now=$(date +%s)
        if (( now - last_unauth_reset < UNAUTHORIZED_GRACE )); then
            return 1
        fi
        last_unauth_reset=$now
        log_warning "TV sin autorizar: acepta en la TV el mensaje de depuración (marca 'Permitir siempre')"
    fi

    # Si la TV quedó "offline" o "unauthorized", `adb connect` responde
    # "already connected" y no hace nada: hay que desconectar primero.
    if [[ -n "$state" && "$state" != "device" ]]; then
        log_warning "ADB en estado '$state', forzando desconexión antes de reconectar"
        $ADB_COMMAND disconnect "$ADB_TARGET" >/dev/null 2>&1 || true
    fi

    log_info "Intentando conectar a $ADB_TARGET..."
    
    # `adb connect` devuelve 0 incluso cuando falla ("failed to connect ...:
    # Connection refused"), así que no basta su código de salida: se guarda su
    # mensaje y se comprueba en `adb devices` que la TV quedó realmente usable.
    local output
    output=$(run_with_timeout "$ADB_CONNECT_TIMEOUT" \
        "$ADB_COMMAND connect $ADB_TARGET" 2>&1 | tail -n 1) || true

    if adb_is_connected "$ADB_TARGET"; then
        log_info "✓ Conexión ADB establecida"
        return 0
    fi

    state=$(adb_state "$ADB_TARGET" || true)
    log_warning "✗ Falló conexión ADB: ${output:-sin respuesta}${state:+ (estado: $state)}"
    return 1
}

main_loop() {
    local was_connected=0
    
    while true; do
        # Verificar conexión actual
        if adb_is_connected "$ADB_TARGET"; then
            if [[ $was_connected -eq 0 ]]; then
                log_info "★ ADB conectado después de desconexión"
                
                # Iniciar servicios dependientes
                if systemctl is-active --quiet ir-protocol.service; then
                    log_debug "ir-protocol.service ya está activo"
                else
                    log_info "Iniciando ir-protocol.service..."
                    systemctl start ir-protocol.service || log_warning "Falló al iniciar ir-protocol.service"
                fi
                
                # Esperar a que ir-protocol.service termine (Type=oneshot)
                log_debug "Esperando a ir-protocol.service..."
                sleep 3
                
                # Iniciar listener
                log_info "Iniciando ir-listener.service..."
                systemctl start ir-listener.service || log_warning "Falló al iniciar ir-listener.service"
                
                was_connected=1
            fi
        else
            if [[ $was_connected -eq 1 ]]; then
                log_warning "ADB desconectado"
                was_connected=0
            fi
            
            log_debug "Intentando reconectar..."
            local_connect || true
        fi
        
        sleep "$ADB_CHECK_INTERVAL"
    done
}

main_loop