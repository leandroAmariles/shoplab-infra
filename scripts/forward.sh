#!/usr/bin/env bash
# Deja los servicios del clúster accesibles en el host: port-forward en segundo plano al ingress (Argo CD y la app) y a
# Grafana, Prometheus y Alertmanager, y al final imprime todas las URLs. `forward.sh stop` los detiene.
# INGRESS_PORT cambia el puerto del ingress (por defecto 8080). Los demás puertos son fijos.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PID_FILE="$ENV_DIR/.port-forward.pid"
# En Git Bash (Windows) `kill` solo alcanza a procesos de la propia sesión de bash: los túneles que dejó un make anterior
# sobrevivían y ocupaban los puertos. Se guarda también el PID de Windows para cerrarlos con taskkill.
WINPID_FILE="$ENV_DIR/.port-forward.winpid"
LOG_FILE="$ENV_DIR/.port-forward.log"
INGRESS_PORT="${INGRESS_PORT:-8080}"
KUBECONFIG_FILE="$ENV_DIR/kubeconfig.yaml"

stop_forward() {
  if [ -f "$PID_FILE" ]; then
    while read -r pid; do
      [ -z "$pid" ] || kill "${pid%$'\r'}" >/dev/null 2>&1 || true
    done < "$PID_FILE"
    rm -f "$PID_FILE"
  fi
  if [ -f "$WINPID_FILE" ]; then
    if command -v taskkill >/dev/null 2>&1; then
      while read -r winpid; do
        winpid="${winpid%$'\r'}"
        [ -z "$winpid" ] || taskkill //F //PID "$winpid" >/dev/null 2>&1 || true
      done < "$WINPID_FILE"
    fi
    rm -f "$WINPID_FILE"
  fi
}

if [ "${1:-}" = stop ]; then
  stop_forward
  exit 0
fi

command -v kubectl >/dev/null || die "kubectl no está instalado: no se puede exponer los servicios"
[ -f "$KUBECONFIG_FILE" ] || die "no existe $KUBECONFIG_FILE: ejecuta make up primero"
kc() { kubectl --kubeconfig "$KUBECONFIG_FILE" "$@"; }

stop_forward
: > "$LOG_FILE"
log "esperando al controlador de ingress-nginx"
kc -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=300s >/dev/null

# Un port-forward por servicio: namespace svc/nombre puerto-local:puerto-del-servicio
start_forward() {
  nohup kubectl --kubeconfig "$KUBECONFIG_FILE" -n "$1" port-forward "svc/$2" "$3" >>"$LOG_FILE" 2>&1 &
  echo $! >> "$PID_FILE"
  if [ -r "/proc/$!/winpid" ]; then { tr -d '\r\n' < "/proc/$!/winpid"; echo; } >> "$WINPID_FILE"; fi
  disown 2>/dev/null || true
}

# Espera a que el puerto responda algo por HTTP. El código sale por stdout porque MSYS_NO_PATHCONV impide usar
# -o /dev/null con el curl de Windows; cualquier código distinto de 000 prueba que el túnel funciona (un 404 también).
wait_http() {
  local code
  for _ in $(seq 1 15); do
    code="$(curl -s -m 3 -w '%{http_code}' -H "Host: ${2:-localhost}" "http://127.0.0.1:$1/" 2>/dev/null || true)"
    if [ -n "$code" ] && [ "${code: -3}" != 000 ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Igual que wait_http, pero para servicios que no hablan HTTP (Postgres): basta con que el puerto acepte la conexión.
wait_tcp() {
  for _ in $(seq 1 15); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}

failed=""
forward() { # nombre namespace servicio puerto-local puerto-servicio host-para-probar ("tcp" = sin HTTP)
  # Tras reanudar el clúster un pod puede seguir reiniciando y el túnel muere en la primera petición: se reintenta.
  local attempt
  for attempt in 1 2 3 4; do
    start_forward "$2" "$3" "$4:$5"
    if if_up "$4" "${6:-localhost}"; then printf -v "st_$1" ok; return 0; fi
    kill "$!" >/dev/null 2>&1 || true
    [ "$attempt" -eq 4 ] || sleep 15
  done
  printf -v "st_$1" FALLO
  failed="$failed $1 ($4)"
}

# Componentes opcionales de dev (LAB-150: Grafana y Langfuse). Si su Service no existe porque están apagados, se omite el
# túnel sin error: no es un fallo del entorno. Activarlos: make up OPTIONAL_COMPONENTS="langfuse grafana".
forward_optional() { # mismos argumentos que forward
  if kc -n "$2" get svc "$3" >/dev/null 2>&1; then forward "$@"; else printf -v "st_$1" apagado; fi
}

if_up() { # puerto host ("tcp" = sin HTTP)
  if [ "$2" = tcp ]; then wait_tcp "$1"; else wait_http "$1" "$2"; fi
}

forward ingress ingress-nginx ingress-nginx-controller "$INGRESS_PORT" 80 argocd.localtest.me
# La observabilidad es opcional para probar la app: si un servicio no existe aún, solo se avisa.
forward_optional grafana monitoring kube-prometheus-stack-grafana 3000 80
forward prometheus monitoring kube-prometheus-stack-prometheus 9090 9090
# Gateway de modelos y Langfuse: los usa `make quality` (LAB-29) y sirven para inspeccionar trazas. Van en el namespace de la app.
# LiteLLM responde 401/404 a la raíz sin clave, y cualquier código distinto de 000 prueba que el túnel funciona.
forward litellm shoplab-dev litellm 4000 4000
forward_optional langfuse shoplab-dev langfuse-web 3001 3000
forward alertmanager monitoring kube-prometheus-stack-alertmanager 9093 9093
# Postgres para clientes SQL del host. Si el Service `postgres` tiene selector, hay un pod: túnel al 5433 (el 5432 lo
# ocupa el Postgres de Docker de shoplab-helpdesk). Si no tiene (dev lo sirve desde Docker, ver docs/kustomize.md), no hay
# pods a los que hacer túnel y basta con comprobar que el Postgres de Docker responda en el 5432.
pg_selector="$(kc -n shoplab-dev get svc postgres -o jsonpath='{.spec.selector}' 2>/dev/null || echo __sin_service__)"
if [ -z "$pg_selector" ]; then
  if wait_tcp 5432; then st_postgres=ok; else st_postgres=FALLO; failed="$failed postgres (5432)"; fi
  pg_where="localhost:5432 (Docker)  base shoplab, usuario shoplab (jdbc:postgresql://localhost:5432/shoplab)"
  pg_pass="la de POSTGRES_PASSWORD en shoplab-helpdesk/infra/.env (por defecto change-me-local-only)"
else
  forward postgres shoplab-dev postgres 5433 5432 tcp
  pg_where="localhost:5433  base shoplab, usuario shoplab (jdbc:postgresql://localhost:5433/shoplab)"
  pg_pass="kubectl --kubeconfig $KUBECONFIG_FILE -n shoplab-dev get secret postgres-credentials -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d"
fi

mark() { # ok / apagado (componente opcional sin desplegar) / FALLO
  local v="st_$1"
  case "${!v:-}" in ok) printf 'ok   ' ;; apagado) printf 'off  ' ;; *) printf 'FALLO' ;; esac
}
# Floci no pasa por port-forward (compose publica 4566 y la consola 4500): solo se comprueba que respondan.
curl -fsS -m 3 "$EMULATOR_URL/_localstack/health" >/dev/null 2>&1 && st_floci=ok || st_floci=FALLO
curl -s -m 3 -w '%{http_code}' "http://127.0.0.1:4500/" 2>/dev/null | grep -qv 000 && st_console=ok || st_console=FALLO
cat >&2 <<SUMMARY

[shoplab-infra] Servicios accesibles en tu máquina
  $(mark ingress)  Argo CD       http://argocd.localtest.me:$INGRESS_PORT        usuario admin / contraseña admin
  $(mark ingress)  App ShopLab   http://shoplab.localtest.me:$INGRESS_PORT       (/api -> gateway, / -> frontend)
  $(mark grafana)  Grafana       http://localhost:3000                       usuario admin / contraseña admin
  $(mark litellm)  LiteLLM       http://localhost:4000/v1                    gateway de modelos (make quality lo usa con la clave eval)
  $(mark langfuse)  Langfuse       http://localhost:3001                       usuario admin@shoplab.local / contraseña admin
  $(mark prometheus)  Prometheus    http://localhost:9090
  $(mark alertmanager)  Alertmanager  http://localhost:9093
  $(mark floci)  Floci (API AWS) http://localhost:4566
  $(mark console)  Floci (consola) http://localhost:4500
  $(mark postgres)  Postgres       $pg_where
                                 contraseña: $pg_pass
  Detener los túneles: bash scripts/forward.sh stop (o make down, que detiene el entorno). Relanzarlos: make forward
SUMMARY

if [ -n "$failed" ]; then
  log "no respondieron:$failed. Revisa $LOG_FILE (¿puerto ocupado?)"
  exit 1
fi
