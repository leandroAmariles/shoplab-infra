#!/usr/bin/env bash
# Pruebas de scripts/catalog-sync.sh (LAB-147) sin Docker ni red: un `curl` falso en el PATH responde en secuencia lo que
# cada caso deja en un directorio temporal. Lo que garantiza el script: lanza la sincronización del catálogo, espera su
# resultado y termina con código distinto de 0 si no acaba en COMPLETED o si el índice quedó vacío, con un mensaje que
# explica qué pasó.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../catalog-sync.sh"
fail=0

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

ok() { echo "ok    $1"; }
bad() { echo "FALLA $1"; fail=1; }
expect() { # descripción condición(0 = se cumple)
  if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi
}

# curl falso: elige la cola por método y último segmento de la ruta (POST-sync, GET-status). Cada línea es `código|cuerpo`;
# devuelve la primera y la quita, salvo la última, que se repite. Sin cola: falla como una conexión rechazada.
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
method=GET; write=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -w) write="$2"; shift ;;
    -m | -H | -F | -o) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
queue="$FAKE_DIR/$method-$(basename "${url%%\?*}")"
[ -s "$queue" ] || exit 7
line="$(head -1 "$queue")"
if [ "$(wc -l < "$queue")" -gt 1 ]; then tail -n +2 "$queue" > "$queue.next" && mv "$queue.next" "$queue"; fi
code="${line%%|*}"; body="${line#*|}"
[ "$code" != 000 ] || exit 7
printf '%s' "$body"
printf '%b' "${write//%\{http_code\}/$code}"
FAKE
chmod +x "$tmp/bin/curl"

status() { # estado runId leídos indexados sinCambios eliminados fallidos [errorCode errorDetail]
  printf '{"runId":"%s","status":"%s","productsRead":%s,"indexedCount":%s,"unchangedCount":%s,"deletedCount":%s,"failedCount":%s,"errorCode":%s,"errorDetail":%s}' \
    "$2" "$1" "$3" "$4" "$5" "$6" "$7" "${8:+\"$8\"}" "${9:+\"$9\"}" | sed 's/:,/:null,/g; s/:}/:null}/'
}

queue() { # cola línea... ; cada línea es `código|cuerpo`
  local name="$1"; shift
  printf '%s\n' "$@" > "$FAKE_DIR/$name"
}

run() { # ejecuta el script con el curl falso; deja el código en $code y la salida en $out
  out="$(PATH="$tmp/bin:$PATH" FAKE_DIR="$FAKE_DIR" CATALOG_SYNC_POLL=0 CATALOG_SYNC_LOG_EVERY=0 "$@" bash "$script" 2>&1)"
  code=$?
}

new_case() { FAKE_DIR="$tmp/case-$1"; rm -rf "$FAKE_DIR"; mkdir -p "$FAKE_DIR"; }

RUN='11111111-1111-1111-1111-111111111111'
OLD='22222222-2222-2222-2222-222222222222'

# 1. Lo normal: 202, avance y COMPLETED ---------------------------------------------------------------------------------------
new_case 1
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status RUNNING $RUN 500 500 0 0 0)" "200|$(status COMPLETED $RUN 32951 32951 0 0 0)"
run env
expect "202 y COMPLETED: termina bien" "$code"
[[ "$out" == *"leídos 500"* ]]; expect "muestra el avance mientras corre" "$?"
[[ "$out" == *"catálogo sincronizado"* && "$out" == *"leídos 32951"* && "$out" == *"indexados 32951"* ]]; expect "resume los contadores al terminar" "$?"

# 2. Repetir: nada que recalcular ----------------------------------------------------------------------------------------------
new_case 2
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status COMPLETED $RUN 32951 0 32951 0 0)"
run env
[ "$code" -eq 0 ] && [[ "$out" == *"indexados 0"* && "$out" == *"sin cambios 32951"* ]]; expect "segunda ejecución: indexados 0 y todo sin cambios" "$?"

# 3. Ya hay una en marcha: espera a la existente ------------------------------------------------------------------------------
new_case 3
queue POST-sync '409|{"code":"SLHD_RETR_00012","message":"A catalog synchronization is already running"}'
queue GET-status "200|$(status RUNNING $OLD 100 100 0 0 0)" "200|$(status COMPLETED $OLD 200 200 0 0 0)"
run env
[ "$code" -eq 0 ] && [[ "$out" == *"ya hay una sincronización en marcha"* && "$out" == *"leídos 200"* ]]; expect "409: espera a la existente sin fallar" "$?"

# 4. Catálogo vacío -------------------------------------------------------------------------------------------------------------
new_case 4
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status COMPLETED $RUN 0 0 0 0 0)"
run env
[ "$code" -ne 0 ] && [[ "$out" == *"sin leer productos"* ]]; expect "COMPLETED sin productos: falla" "$?"

# 5. FAILED ---------------------------------------------------------------------------------------------------------------------
new_case 5
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status FAILED $RUN 10 0 0 0 10 SLHD_RETR_00099 catalog-unreachable)"
run env
[ "$code" -ne 0 ] && [[ "$out" == *SLHD_RETR_00099* && "$out" == *catalog-unreachable* ]]; expect "FAILED: falla con el código y el detalle" "$?"

# 6. Productos fallidos en una ejecución COMPLETED ----------------------------------------------------------------------------
new_case 6
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status COMPLETED $RUN 100 97 0 0 3)"
run env
[ "$code" -eq 0 ] && [[ "$out" == *"3 producto(s)"* ]]; expect "COMPLETED con fallidos: avisa del número y no los oculta" "$?"

# 7. Tiempo máximo --------------------------------------------------------------------------------------------------------------
new_case 7
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status RUNNING $RUN 10 10 0 0 0)"
run env CATALOG_SYNC_TIMEOUT=1 CATALOG_SYNC_POLL=1
[ "$code" -ne 0 ] && [[ "$out" == *"sigue"* && "$out" == *"make seed"* ]]; expect "tiempo agotado: falla y explica que sigue en el servidor" "$?"

# 8. Servicio de búsqueda caído, 503 y otros códigos ---------------------------------------------------------------------------
new_case 8
run env
[ "$code" -ne 0 ] && [[ "$out" == *"no responde"* ]]; expect "sin respuesta: falla pronto y lo dice" "$?"
new_case 9
queue POST-sync '503|{"code":"SLHD_RETR_00001"}'
run env
[ "$code" -ne 0 ] && [[ "$out" == *503* ]]; expect "503 al lanzar: falla y nombra el código" "$?"
new_case 10
queue POST-sync '422|{"code":"SLHD_RETR_00013"}'
run env
[ "$code" -ne 0 ] && [[ "$out" == *422* ]]; expect "otro código al lanzar: falla y nombra el código" "$?"

# 9. Estados que no son de espera -----------------------------------------------------------------------------------------------
new_case 11
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status IDLE $RUN 0 0 0 0 0)"
run env
[ "$code" -ne 0 ] && [[ "$out" == *IDLE* ]]; expect "IDLE tras lanzarla: falla y dice el estado" "$?"

# 10. Fallos al consultar el estado ---------------------------------------------------------------------------------------------
new_case 12
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "500|{}" "200|$(status COMPLETED $RUN 50 50 0 0 0)"
run env
expect "un fallo suelto al consultar el estado se tolera" "$code"
new_case 13
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "500|{}"
run env
[ "$code" -ne 0 ] && [[ "$out" == *"estado de la sincronización"* ]]; expect "consultas fallidas seguidas: falla" "$?"

# 11. Solo cuenta el resultado de la ejecución lanzada --------------------------------------------------------------------------
new_case 14
queue POST-sync "202|$(status RUNNING $RUN 0 0 0 0 0)"
queue GET-status "200|$(status COMPLETED $OLD 999 999 0 0 0)" "200|$(status COMPLETED $RUN 42 42 0 0 0)"
run env
[ "$code" -eq 0 ] && [[ "$out" == *"leídos 42"* && "$out" != *"leídos 999 "* ]]; expect "ignora el resultado de una ejecución anterior" "$?"

[ "$fail" -eq 0 ] && echo "todas las pruebas de catalog-sync.sh pasan" || echo "HAY FALLOS"
exit "$fail"
