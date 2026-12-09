#!/usr/bin/env bash
# Componentes opcionales del ambiente dev (LAB-150). El nodo de dev tiene 8,8 GiB y con todo encendido pasa del 100 % de
# memoria: Langfuse (~2,3 GiB) y Grafana (~0,7 GiB) no se instalan salvo que se pidan. Se carga con `source` (necesita lib.sh).
#
#   make up OPTIONAL_COMPONENTS="langfuse grafana"   los pide (comas o espacios) y queda guardado
#   make up                                          conserva lo pedido la última vez
#   make up OPTIONAL_COMPONENTS=none                 los quita (Terraform y Argo CD los eliminan del clúster)
#
# La elección se guarda en $ENV_DIR/.optional-components (ignorado por git) para que un `make up` a secas no cambie el
# entorno: sin ese archivo, volver a ejecutarlo apagaría Langfuse sin avisar.
OPTIONAL_COMPONENTS_VALID="grafana langfuse"

# Imprime los componentes pedidos, ordenados y sin repetir, separados por espacios (nada si no hay ninguno). Falla si hay uno
# desconocido. La variable OPTIONAL_COMPONENTS manda; si no está definida se lee el archivo de la ejecución anterior.
resolve_optional_components() {
  local raw="" item known valid found=() sorted
  if [ -n "${OPTIONAL_COMPONENTS+x}" ]; then
    raw="$OPTIONAL_COMPONENTS"
  elif [ -f "$ENV_DIR/.optional-components" ]; then
    raw="$(tr -d '\r' < "$ENV_DIR/.optional-components")"
  fi
  raw="${raw//,/ }"
  for item in $raw; do
    case "$item" in none|ninguno) found=(); continue ;; esac
    known=""
    for valid in $OPTIONAL_COMPONENTS_VALID; do [ "$item" = "$valid" ] && known=1; done
    [ -n "$known" ] || die "componente opcional desconocido '$item': los válidos son $OPTIONAL_COMPONENTS_VALID (o none)"
    found+=("$item")
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  sorted="$(printf '%s\n' "${found[@]}" | sort -u | tr '\n' ' ')"
  printf '%s\n' "${sorted% }"
}
