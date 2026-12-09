#!/usr/bin/env bash
# Pruebas de scripts/optional-components.sh (qué componentes opcionales de dev se piden, LAB-150) y de
# scripts/check-memory.sh (aviso previo si Docker no tiene memoria para el nodo). Sin Docker, Terraform ni clúster.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scripts="$here/.."
fail=0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

ok() { echo "ok    $1"; }
bad() { echo "FALLA $1"; fail=1; }
expect() { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; } # descripción condición(0 = se cumple)

# Ejecuta resolve_optional_components en un proceso aparte con ENV_DIR=$tmp/env; deja la salida en $out y el código en $code.
resolve() { # [VAR=valor ...]
  out="$(env -u OPTIONAL_COMPONENTS ENV_DIR="$tmp/env" "$@" bash -c \
    'source "$0/lib.sh"; source "$0/optional-components.sh"; resolve_optional_components' "$scripts" 2>"$tmp/err")"
  code=$?
}

mkdir -p "$tmp/env"

# --- componentes opcionales -----------------------------------------------------------------------------------------------
resolve
{ [ "$code" -eq 0 ] && [ -z "$out" ]; }; expect "sin variable ni archivo no se pide ningún componente" $?

resolve OPTIONAL_COMPONENTS="langfuse"
[ "$out" = "langfuse" ]; expect "OPTIONAL_COMPONENTS=langfuse pide solo Langfuse" $?

resolve OPTIONAL_COMPONENTS="langfuse grafana"
[ "$out" = "grafana langfuse" ]; expect "acepta espacios y devuelve la lista ordenada" $?

resolve OPTIONAL_COMPONENTS="grafana,langfuse,grafana"
[ "$out" = "grafana langfuse" ]; expect "acepta comas y quita repetidos" $?

resolve OPTIONAL_COMPONENTS="none"
{ [ "$code" -eq 0 ] && [ -z "$out" ]; }; expect "none borra la elección" $?

resolve OPTIONAL_COMPONENTS=""
{ [ "$code" -eq 0 ] && [ -z "$out" ]; }; expect "una variable vacía también significa ninguno" $?

resolve OPTIONAL_COMPONENTS="kafka"
{ [ "$code" -ne 0 ] && grep -q "kafka" "$tmp/err" && grep -q "langfuse" "$tmp/err"; }; expect "un componente desconocido falla y lista los válidos" $?

# Sin variable, make up a secas conserva lo que se pidió la vez anterior.
printf '%s\n' "grafana langfuse" > "$tmp/env/.optional-components"
resolve
[ "$out" = "grafana langfuse" ]; expect "sin variable usa el archivo de la ejecución anterior" $?

resolve OPTIONAL_COMPONENTS="grafana"
[ "$out" = "grafana" ]; expect "la variable manda sobre el archivo" $?

printf '%s\r\n' "langfuse" > "$tmp/env/.optional-components"
resolve
[ "$out" = "langfuse" ]; expect "el archivo con fin de línea de Windows se lee bien" $?

printf '%s\n' "kafka" > "$tmp/env/.optional-components"
resolve
[ "$code" -ne 0 ]; expect "un archivo con un componente desconocido también falla" $?
rm -f "$tmp/env/.optional-components"

# --- memoria de Docker -----------------------------------------------------------------------------------------------------
GIB=$((1024 * 1024 * 1024))
memory() { # [VAR=valor ...]
  out="$(env -u ALLOW_LOW_MEMORY -u MIN_DOCKER_MEMORY_MIB "$@" bash "$scripts/check-memory.sh" 2>&1)"
  code=$?
}

memory DOCKER_MEMORY_BYTES=$((16 * GIB))
[ "$code" -eq 0 ]; expect "16 GiB bastan" $?

memory DOCKER_MEMORY_BYTES=$((12 * GIB))
[ "$code" -eq 0 ]; expect "12 GiB, el mínimo, bastan" $?

memory DOCKER_MEMORY_BYTES=$((8 * GIB))
{ [ "$code" -ne 0 ] && grep -q "12 GiB" <<<"$out" && grep -q "ALLOW_LOW_MEMORY" <<<"$out"; }; expect "8 GiB fallan antes de crear nada y dicen cómo seguir" $?

memory DOCKER_MEMORY_BYTES=$((8 * GIB)) ALLOW_LOW_MEMORY=1
{ [ "$code" -eq 0 ] && grep -q "AVISO" <<<"$out"; }; expect "ALLOW_LOW_MEMORY=1 sigue con un aviso" $?

memory DOCKER_MEMORY_BYTES=$((8 * GIB)) MIN_DOCKER_MEMORY_MIB=4096
[ "$code" -eq 0 ]; expect "MIN_DOCKER_MEMORY_MIB cambia el mínimo" $?

memory DOCKER_MEMORY_BYTES=desconocido
{ [ "$code" -eq 0 ] && grep -q "AVISO" <<<"$out"; }; expect "si no se puede medir se avisa y se sigue" $?

[ "$fail" -eq 0 ] && echo "todo en orden"
exit "$fail"
