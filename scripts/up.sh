#!/usr/bin/env bash
# De cero a Argo CD: Floci -> bootstrap del estado -> terraform apply. Se puede reanudar tras una interrupción.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v docker >/dev/null || die "Docker no está instalado"
command -v terraform >/dev/null || die "Terraform no está instalado"

# Antes de crear nada: si Docker no tiene memoria para el nodo de dev (8,8 GiB), se avisa aquí y no con el entorno a medias.
bash "$ROOT/scripts/check-memory.sh"

# Componentes opcionales (LAB-150): Langfuse y Grafana no se instalan salvo que se pidan (make up OPTIONAL_COMPONENTS="...").
# Se resuelven y validan antes de levantar nada, y se guardan para que un `make up` a secas conserve la elección.
source "$ROOT/scripts/optional-components.sh"
optional="$(resolve_optional_components)"
printf '%s\n' "${optional:-none}" > "$ENV_DIR/.optional-components"
optional_tf="[$(for c in $optional; do printf '"%s",' "$c"; done)]"; optional_tf="${optional_tf/,]/]}"
log "componentes opcionales: ${optional:-ninguno} (ver docs/capacidad-dev.md)"
case " $optional " in *" langfuse "*)
  log "AVISO: con Langfuse el nodo queda por encima de lo asignable (~100 % de memoria) y los rollouts pueden fallar; ver docs/capacidad-dev.md" ;;
esac

# Los valores de secretos vienen de fuera del repositorio: se avisa antes de levantar nada.
if [ ! -f "$ENV_DIR/secrets.auto.tfvars" ] && [ -z "${TF_VAR_secrets:-}" ]; then
  die "faltan los valores de secretos: copia $ENV_DIR/secrets.auto.tfvars.example como secrets.auto.tfvars y complétalo (o define TF_VAR_secrets)"
fi
# Completa lo que falte (langfuse, litellm y la clave `eval` de LAB-29) sin tocar lo que ya hay: sin ellas el Job
# litellm-bootstrap-keys aborta y el gateway no queda con claves. Si no se puede completar, no se levanta nada a medias.
bash "$ROOT/scripts/ensure-secrets.sh"
# Ollama corre en el host (Docker), fuera del clúster: solo avisa si le faltan modelos.
bash "$ROOT/scripts/check-host-ollama.sh"

# Puerto 4566 ocupado por algo que no es nuestro Floci.
if ! docker ps --format '{{.Names}}' | grep -qx shoplab-floci; then
  if curl -fsS "$EMULATOR_URL/_localstack/health" >/dev/null 2>&1; then
    die "El puerto 4566 ya lo usa otro emulador; deténlo o cambia EMULATOR_URL"
  fi
fi

# down.sh necesita el mismo modo para poder destruir (floci o kind).
CLUSTER_MODE="${CLUSTER_MODE:-floci}"
printf '%s\n' "$CLUSTER_MODE" > "$ENV_DIR/.cluster-mode"

log "levantando Floci"
docker compose -f "$ROOT/docker-compose.yml" up -d
wait_for_emulator

# Tras `make down` quedan el volumen del clúster y su registro en Floci, no el contenedor.
resume_cluster() {
  local container="floci-aws-eks-shoplab-$ENV_NAME" kubeconfig="$ENV_DIR/kubeconfig.yaml"
  [ -f "$kubeconfig" ] && command -v kubectl >/dev/null && docker volume inspect "$container" >/dev/null 2>&1 || return 0

  # Si el contenedor sigue existiendo pero parado (p. ej. Docker se reinició o Floci lo detuvo al apagarse), Floci no lo
  # recrea y la API nunca responde; el `docker exec` de modules/eks/scripts/k3s-kubeconfig.sh falla sobre un contenedor
  # parado. Se arranca el mismo contenedor: no se borra ni recrea nada.
  if [ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" = false ]; then
    log "arrancando el contenedor del clúster detenido ($container)"
    docker start "$container" >/dev/null || log "AVISO: no se pudo arrancar $container"
  fi

  # Floci recrea el contenedor desde el volumen al recibir la primera consulta de EKS, no al arrancar.
  log "reanudando el clúster existente"
  curl -s -m 30 -H "Authorization: AWS4-HMAC-SHA256 Credential=test/20260101/us-east-1/eks/aws4_request, SignedHeaders=host, Signature=x" \
    "$EMULATOR_URL/clusters/shoplab-$ENV_NAME" >/dev/null || true
  local ready=""
  for _ in $(seq 1 60); do
    if kubectl --kubeconfig "$kubeconfig" get --raw /readyz --request-timeout=5s >/dev/null 2>&1; then ready=1; break; fi
    sleep 5
  done
  [ -n "$ready" ] || log "AVISO: la API del clúster aún no responde; si el apply falla, repite make up"

  # El contenedor recreado queda solo en la red de la VPC: sin la de compose, los pods no llegan a Floci (External Secrets).
  docker network connect shoplab-infra_default "$container" >/dev/null 2>&1 || true
}
resume_cluster

bash "$ROOT/scripts/bootstrap.sh"
bash "$ROOT/scripts/init-env.sh"

log "aplicando el entorno $ENV_NAME"
# APPLY_TIMEOUT (segundos) acota el apply: lo usa la prueba de humo para no colgarse si el emulador no levanta el clúster.
apply_timeout=()
[ -z "${APPLY_TIMEOUT:-}" ] || apply_timeout=(timeout -k 30 "$APPLY_TIMEOUT")
"${apply_timeout[@]}" terraform -chdir="$ENV_DIR" apply -input=false -auto-approve \
  -var "environment=$ENV_NAME" -var "emulator_endpoint=$EMULATOR_URL" \
  -var "cluster_mode=$CLUSTER_MODE" -var "optional_components=$optional_tf"

# Terraform termina cuando Argo CD está instalado, no cuando ha sincronizado la app: el namespace y los pods de LiteLLM (y
# los de Langfuse, si se pidió) aparecen minutos después. Si forward.sh corre antes, esos túneles salen en FALLO. Se espera
# (acotado por WAIT_APPS_TIMEOUT, 600 s por defecto) y, si no llegan a tiempo, solo se avisa: make forward los relanza.
#   APP_NAMESPACE   namespace de la app (por defecto shoplab-dev, el mismo que usa forward.sh)
wait_for_apps() {
  local ns="${APP_NAMESPACE:-shoplab-dev}" deadline kc deploys=(deploy/litellm) names="litellm"
  command -v kubectl >/dev/null && [ -f "$ENV_DIR/kubeconfig.yaml" ] || return 0
  # Langfuse es opcional (LAB-150): esperar a un Deployment que no se pidió agotaría el plazo entero.
  case " $optional " in *" langfuse "*) deploys+=(deploy/langfuse-web); names="litellm y langfuse-web" ;; esac
  kc=(kubectl --kubeconfig "$ENV_DIR/kubeconfig.yaml")
  deadline=$((SECONDS + ${WAIT_APPS_TIMEOUT:-600}))
  log "esperando a que Argo CD despliegue $names en $ns (hasta ${WAIT_APPS_TIMEOUT:-600} s)"
  until "${kc[@]}" -n "$ns" get "${deploys[@]}" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || { log "AVISO: $names aún no existen en $ns; sus túneles pueden fallar, relánzalos con make forward"; return 0; }
    sleep 5
  done
  "${kc[@]}" -n "$ns" wait --for=condition=Available "${deploys[@]}" --timeout="$((deadline - SECONDS > 1 ? deadline - SECONDS : 1))s" >/dev/null 2>&1     || log "AVISO: $names no quedaron disponibles a tiempo; sus túneles pueden fallar, relánzalos con make forward"
}
wait_for_apps

# Sin kubectl o con el puerto ocupado no se falla: el entorno ya está arriba y se puede reintentar con make forward.
bash "$ROOT/scripts/forward.sh" || log "AVISO: el ingress no quedó expuesto; resuélvelo y ejecuta make forward"

log "listo. kubectl --kubeconfig $ENV_DIR/kubeconfig.yaml get pods -A"
