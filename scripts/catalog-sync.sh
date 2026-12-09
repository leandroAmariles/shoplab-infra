#!/usr/bin/env bash
# Sincroniza el catálogo de productos con el índice de búsqueda de retrieval-service (LAB-147): lanza
# POST /api/knowledge/catalog/sync, espera el resultado mostrando el avance y termina con código distinto de 0 si no acaba
# en COMPLETED o si el índice queda vacío. La primera vez tarda unos 11 minutos con GPU (varias veces más en CPU); repetirlo
# no recalcula lo que no cambió (con el catálogo ya indexado, ~1,5 minutos). make seed lo ejecuta tras cargar los documentos.
#   INGRESS_PORT            puerto del ingress en el host (por defecto 8080; con make up-all es el del gateway)
#   BASE_URL                dirección base de la API (por defecto http://127.0.0.1:$INGRESS_PORT)
#   CATALOG_SYNC_TIMEOUT    segundos máximos de espera (por defecto 3600; la sincronización sigue en el servidor)
#   CATALOG_SYNC_POLL       segundos entre consultas del estado (por defecto 5)
#   CATALOG_SYNC_LOG_EVERY  segundos entre líneas de avance (por defecto 30)
# Si ya hay una sincronización en marcha (otra ejecución, o un Ctrl+C anterior), espera a esa en lugar de lanzar otra.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INGRESS_PORT="${INGRESS_PORT:-8080}"
BASE_URL="${BASE_URL:-http://127.0.0.1:$INGRESS_PORT}"
CATALOG_SYNC_TIMEOUT="${CATALOG_SYNC_TIMEOUT:-3600}"
CATALOG_SYNC_POLL="${CATALOG_SYNC_POLL:-5}"
CATALOG_SYNC_LOG_EVERY="${CATALOG_SYNC_LOG_EVERY:-30}"
# Se entra por 127.0.0.1 con la cabecera Host: no depende de que se resuelva *.localtest.me (sin red local falla).
HOST_HEADER="Host: shoplab.localtest.me"
MAX_STATUS_MISSES=5

command -v curl >/dev/null || die "curl no está instalado"

# Llama a la API: deja el código HTTP en $code (000 si no hubo respuesta) y el cuerpo en $body. Sin archivos temporales: el
# curl de Windows no entiende las rutas de /tmp de Git Bash.
request() { # método ruta
  local response nl=$'\n'
  response="$(curl -s -m 30 -w '\n%{http_code}' -X "$1" -H "$HOST_HEADER" "$BASE_URL$2" 2>/dev/null || true)"
  code="${response##*"$nl"}"
  body="${response%"$nl"*}"
  [[ "$code" =~ ^[0-9]{3}$ ]] || { code=000; body=""; }
}
number() { local v; v="$(grep -o "\"$1\":[0-9]*" <<<"$body" | head -1 | cut -d: -f2 || true)"; echo "${v:-0}"; }
text() { grep -o "\"$1\":\"[^\"]*\"" <<<"$body" | head -1 | cut -d'"' -f4 || true; }

log "lanzando la sincronización del catálogo en $BASE_URL (la primera vez tarda ~11 min con GPU)"
request POST /api/knowledge/catalog/sync
expected_run=""
case "$code" in
  202) expected_run="$(text runId)"; log "sincronización lanzada" ;;
  409) log "ya hay una sincronización en marcha: se espera a que termine" ;;
  000) die "la API no responde en $BASE_URL (¿make up y make forward ya corrieron?)" ;;
  503) die "la API respondió 503 al lanzar la sincronización: la base de datos de búsqueda no está disponible" ;;
  *) die "la API respondió $code al lanzar la sincronización del catálogo" ;;
esac

deadline=$((SECONDS + CATALOG_SYNC_TIMEOUT))
last_log=$((SECONDS - CATALOG_SYNC_LOG_EVERY))
misses=0
while true; do
  request GET /api/knowledge/catalog/sync/status
  if [ "$code" != 200 ]; then
    misses=$((misses + 1))
    [ "$misses" -le "$MAX_STATUS_MISSES" ] || die "no se pudo consultar el estado de la sincronización (HTTP $code)"
  else
    misses=0
    state="$(text status)"
    # Solo cuenta el resultado de la ejecución lanzada: el estado de una anterior no es el de esta.
    if [ -n "$expected_run" ] && [ "$(text runId)" != "$expected_run" ]; then
      state=RUNNING
    fi
    case "$state" in
      COMPLETED) break ;;
      FAILED) die "la sincronización del catálogo falló: $(text errorCode) $(text errorDetail)" ;;
      RUNNING)
        if [ $((SECONDS - last_log)) -ge "$CATALOG_SYNC_LOG_EVERY" ]; then
          log "  avance: leídos $(number productsRead), indexados $(number indexedCount), sin cambios $(number unchangedCount)"
          last_log=$SECONDS
        fi
        ;;
      *) die "la sincronización quedó en estado ${state:-desconocido} en lugar de COMPLETED" ;;
    esac
  fi
  [ "$SECONDS" -lt "$deadline" ] \
    || die "la sincronización no terminó en ${CATALOG_SYNC_TIMEOUT}s; sigue en el servidor: repite make seed para esperarla o sube CATALOG_SYNC_TIMEOUT"
  sleep "$CATALOG_SYNC_POLL"
done

read_count="$(number productsRead)"
failed="$(number failedCount)"
[ "$read_count" -gt 0 ] || die "la sincronización terminó sin leer productos: catalog-service no tiene el catálogo cargado"
[ "$failed" -eq 0 ] || log "AVISO: $failed producto(s) no se indexaron (revisa los registros de retrieval-service)"
log "catálogo sincronizado: leídos $read_count, indexados $(number indexedCount), sin cambios $(number unchangedCount)," \
  "eliminados $(number deletedCount), fallidos $failed"
