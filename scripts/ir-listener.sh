#!/bin/bash
# ir-listener.sh - Listener para detectar tecla OK del control remoto

set -euo pipefail

# Cargar configuración y funciones comunes
source /etc/smarttv-automation/smarttv.conf || exit 1
source "$COMMON_FUNCTIONS" || exit 1

trap cleanup EXIT

# Verificar dependencias
# check_dependencies evtest || exit 1

log_info "=== Iniciando IR Remote Listener ==="
log_info "Dispositivo: $IR_DEVICE"
log_info "Script a ejecutar: $COMANDOS_SCRIPT"

# Construye la expresión regular que reconoce un scancode en la salida de evtest.
# Acepta el valor en hex (con o sin 0x) o en decimal, con coincidencia exacta
# para no confundirlo con otros códigos.
scancode_regex() {
    local hex="${1#0x}"
    hex="${hex,,}"
    echo "MSC_SCAN.*value (0x)?($hex|$((16#$hex)))([^0-9a-f]|$)"
}

OK_REGEX=$(scancode_regex "${IR_TRIGGER_SCANCODE:-eac7aa}")
POWER_REGEX=$(scancode_regex "${IR_POWER_SCANCODE:-eac717}")
log_info "Tecla OK: scancode ${IR_TRIGGER_SCANCODE:-eac7aa} | Tecla encendido: scancode ${IR_POWER_SCANCODE:-eac717}"

# Tiempo mínimo entre dos alternancias de pantalla, para que una sola pulsación
# (o mantener la tecla apretada) no encienda y apague seguidas.
POWER_DEBOUNCE="${IR_POWER_DEBOUNCE:-2}"
last_power_press=0

# Validar que el script de comandos existe
if [[ ! -f "$COMANDOS_SCRIPT" ]]; then
    log_error "Script de comandos no encontrado: $COMANDOS_SCRIPT"
    exit 1
fi

# Esperar a que dispositivo IR esté listo
if ! wait_for_ir_device "$IR_DEVICE" 30; then
    log_error "Dispositivo IR no disponible"
    exit 1
fi

# Esperar a que ADB esté disponible
if ! wait_for_adb "$ADB_TARGET" 30; then
    log_warning "ADB no disponible al iniciar listener (seguiremos intentando)"
fi

log_info "✓ Sistema listo, escuchando por pulsaciones de OK y encendido..."

# Función para manejar pulsación de OK
handle_ok_press() {
    log_info "🔘 Botón OK presionado, ejecutando comandos.sh..."
    
    # Verificar que ADB está disponible antes de ejecutar comandos.sh
    if ! adb_is_connected "$ADB_TARGET"; then
        log_error "ADB no disponible (estado: $(adb_state "$ADB_TARGET" || true)), saltando ejecución de comandos.sh"
        return 1
    fi
    
    # Ejecutar comandos.sh
    if bash "$COMANDOS_SCRIPT" >> "$COMANDOS_LOG" 2>&1; then
        log_info "✓ comandos.sh ejecutado exitosamente"
    else
        log_error "✗ comandos.sh falló"
    fi
    
    # Rotar logs de comandos.sh si es necesario
    rotate_logs "$COMANDOS_LOG"
}

# Función para manejar pulsación de encendido: apaga la pantalla si está
# encendida y la enciende si está apagada.
handle_power_press() {
    local now
    now=$(date +%s)
    if (( now - last_power_press < POWER_DEBOUNCE )); then
        return 0
    fi
    last_power_press=$now

    log_info "⏻ Botón de encendido presionado"

    if ! adb_is_connected "$ADB_TARGET"; then
        log_error "ADB no disponible (estado: $(adb_state "$ADB_TARGET" || true)), no se puede cambiar la pantalla"
        return 1
    fi

    # Se consulta el estado y se envía una tecla explícita (WAKEUP=224 / SLEEP=223)
    # en lugar de POWER (26), para que el resultado sea predecible.
    local keycode accion
    if "$ADB_COMMAND" shell dumpsys power 2>/dev/null | grep -q "mWakefulness=Awake"; then
        keycode=223; accion="Apagando"
    else
        keycode=224; accion="Encendiendo"
    fi

    log_info "$accion pantalla..."
    if "$ADB_COMMAND" shell input keyevent "$keycode" >/dev/null 2>&1; then
        log_info "✓ $accion pantalla: hecho"
    else
        log_error "✗ $accion pantalla: falló"
    fi
}

# Main loop con timeout
main_loop() {
    # Ejecutar evtest con timeout para evitar cuelgues permanentes
    run_with_timeout "$EVTEST_TIMEOUT" \
        "/usr/bin/evtest '$IR_DEVICE' 2>/dev/null" | while read -r line; do
        
        # Teclas configuradas en smarttv.conf (IR_TRIGGER_SCANCODE / IR_POWER_SCANCODE)
        if echo "$line" | grep -qiE "$OK_REGEX"; then
            handle_ok_press
        elif echo "$line" | grep -qiE "$POWER_REGEX"; then
            handle_power_press
        fi
    done
    
    # Si evtest se termina, reintentar
    log_warning "evtest finalizó, reiniciando en 5 segundos..."
    sleep 5
}

# Loop principal con reintentos
while true; do
    main_loop
done
