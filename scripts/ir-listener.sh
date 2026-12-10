#!/bin/bash
# ir-listener.sh - Escucha las teclas del control remoto del proyecto
# (mute = abrir IPTV, encendido = pantalla, canal +/-, OK, home) y actúa sobre la TV por ADB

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

TRIGGER_REGEX=$(scancode_regex "${IR_TRIGGER_SCANCODE:-eac720}")
POWER_REGEX=$(scancode_regex "${IR_POWER_SCANCODE:-eac717}")
CH_UP_REGEX=$(scancode_regex "${IR_CH_UP_SCANCODE:-eac719}")
CH_DOWN_REGEX=$(scancode_regex "${IR_CH_DOWN_SCANCODE:-eac733}")
OK_REGEX=$(scancode_regex "${IR_OK_SCANCODE:-eac72a}")
HOME_REGEX=$(scancode_regex "${IR_HOME_SCANCODE:-eac762}")
log_info "Tecla IPTV (mute): scancode ${IR_TRIGGER_SCANCODE:-eac720} | Tecla encendido: scancode ${IR_POWER_SCANCODE:-eac717}"
log_info "Canal +: scancode ${IR_CH_UP_SCANCODE:-eac719} → keyevent ${IPTV_CH_UP_KEY:-166} | Canal -: scancode ${IR_CH_DOWN_SCANCODE:-eac733} → keyevent ${IPTV_CH_DOWN_KEY:-167}"
log_info "OK: scancode ${IR_OK_SCANCODE:-eac72a} → keyevent 23 | Home: scancode ${IR_HOME_SCANCODE:-eac762} → keyevent 3"

# Tiempo mínimo entre dos alternancias de pantalla, para que una sola pulsación
# (o mantener la tecla apretada) no encienda y apague seguidas.
POWER_DEBOUNCE="${IR_POWER_DEBOUNCE:-2}"
last_power_press=0

# Segundos, tras terminar comandos.sh, durante los que se ignora la tecla IPTV
TRIGGER_DEBOUNCE="${IR_TRIGGER_DEBOUNCE:-2}"
last_trigger_end=0

# Tiempo mínimo (milisegundos) entre dos envíos de la misma tecla (canal +/-, OK, home).
# Al mantener la tecla apretada el control repite el código cada ~110 ms; así
# se repite a un ritmo razonable en lugar de muchas veces de golpe.
KEY_DEBOUNCE_MS="${IR_KEY_DEBOUNCE_MS:-${IR_CH_DEBOUNCE_MS:-200}}"
declare -A last_key_press=()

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

log_info "✓ Sistema listo, escuchando teclas (mute, encendido, canal +/-, OK, home)..."

# Función para manejar la tecla que abre la IPTV (mute): ejecuta comandos.sh.
# Las pulsaciones que llegan mientras comandos.sh trabaja (quedan en cola) o
# hasta TRIGGER_DEBOUNCE segundos después se ignoran, para no abrir la app
# varias veces si se mantiene la tecla apretada o se pulsa dos veces.
handle_iptv_press() {
    # Hora real de la pulsación, tomada de la línea de evtest
    # ("Event: time 1733786951.436049, ..."); si no se puede leer, la hora actual.
    # Así las pulsaciones que quedaron en cola mientras corría comandos.sh se
    # reconocen como antiguas aunque se procesen después.
    local press_time
    press_time=$(sed -nE 's/.*time ([0-9]+)\..*/\1/p' <<< "$1")
    press_time="${press_time:-$(date +%s)}"

    if (( press_time < last_trigger_end + TRIGGER_DEBOUNCE )); then
        return 0
    fi

    log_info "🔘 Botón de mute presionado, ejecutando comandos.sh..."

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
    
    last_trigger_end=$(date +%s)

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

# Hora de la pulsación en milisegundos, tomada de la línea de evtest
# ("Event: time 1733786951.436049, ..."). Si no se puede leer, la hora actual.
event_time_ms() {
    if [[ "$1" =~ time\ ([0-9]+)\.([0-9]{3}) ]]; then
        echo $(( BASH_REMATCH[1] * 1000 + 10#${BASH_REMATCH[2]} ))
    else
        date +%s%3N
    fi
}

# Función para las teclas que se reenvían tal cual a la TV (canal +/-, OK, home):
# envía la tecla de Android indicada. Cada keycode lleva su propio control de
# repetición, para que pulsar OK justo después de cambiar de canal no se pierda.
# Se compara la hora real de cada pulsación (no la de procesarla), así las
# pulsaciones rápidas hechas a mano no se pierden aunque el listener vaya con
# retraso, y solo se filtran las repeticiones de mantener la tecla apretada.
handle_key_press() {
    local keycode="$1" label="$2" line="$3" now
    now=$(event_time_ms "$line")
    if (( now - ${last_key_press[$keycode]:-0} < KEY_DEBOUNCE_MS )); then
        return 0
    fi
    last_key_press[$keycode]=$now

    if ! adb_is_connected "$ADB_TARGET"; then
        log_error "$label: ADB no disponible (estado: $(adb_state "$ADB_TARGET" || true))"
        return 1
    fi

    if "$ADB_COMMAND" shell input keyevent "$keycode" >/dev/null 2>&1; then
        log_info "📺 $label (keyevent $keycode)"
    else
        log_error "✗ $label: falló enviar keyevent $keycode"
    fi
}

# Main loop con timeout
main_loop() {
    # Ejecutar evtest con timeout para evitar cuelgues permanentes.
    # `stdbuf -oL`: cuando la salida de evtest va a un pipe, la acumula en un
    # búfer de ~4 KB y solo la entrega al llenarse, así que las pulsaciones
    # llegaban tarde o nunca. Con -oL entrega cada línea al momento.
    run_with_timeout "$EVTEST_TIMEOUT" \
        "stdbuf -oL /usr/bin/evtest '$IR_DEVICE' 2>/dev/null" | while read -r line; do
        
        # Solo interesan las líneas con scancode (descarta EV_SYN y demás)
        [[ "$line" == *MSC_SCAN* ]] || continue

        # Teclas configuradas en smarttv.conf (IR_*_SCANCODE)
        if echo "$line" | grep -qiE "$TRIGGER_REGEX"; then
            handle_iptv_press "$line"
        elif echo "$line" | grep -qiE "$POWER_REGEX"; then
            handle_power_press
        elif echo "$line" | grep -qiE "$CH_UP_REGEX"; then
            handle_key_press "${IPTV_CH_UP_KEY:-166}" "Canal +" "$line"
        elif echo "$line" | grep -qiE "$CH_DOWN_REGEX"; then
            handle_key_press "${IPTV_CH_DOWN_KEY:-167}" "Canal -" "$line"
        elif echo "$line" | grep -qiE "$OK_REGEX"; then
            handle_key_press 23 "OK" "$line"
        elif echo "$line" | grep -qiE "$HOME_REGEX"; then
            handle_key_press 3 "Home" "$line"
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
