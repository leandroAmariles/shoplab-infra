# Observabilidad del backend en el clúster

Qué instala y gestiona este repositorio para ver las métricas del backend (LAB-102). Las métricas, los dashboards y su
uso local con docker compose están en `docs/observabilidad.md` de `shoplab-helpdesk`; la decisión, en su ADR-0009.

## Qué hay en el clúster

| Recurso | Dónde se define | Quién lo gestiona |
| --- | --- | --- |
| kube-prometheus-stack con Alertmanager activo | `terraform/modules/platform/monitoring.tf` | Terraform (`make up`) |
| `ServiceMonitor/backend` | `k8s/base/backend/servicemonitor.yaml` | Argo CD (`shoplab-dev`) |
| `PrometheusRule/backend` (alerta `BackendDown`) | `k8s/base/backend/prometheusrule.yaml` | Argo CD (`shoplab-dev`) |
| `ServiceMonitor/litellm` (tokens, coste y salud del gateway de modelos, LAB-65) | `k8s/base/litellm/servicemonitor.yaml` | Argo CD (`shoplab-dev`) |
| Grafana (opcional, LAB-150: `make up OPTIONAL_COMPONENTS=grafana`) | `terraform/modules/platform/monitoring.tf` | Terraform (`make up`) |
| `PrometheusRule/chat-slos` (4 alertas de los SLOs del chat, LAB-97) | `k8s/base/alerts/chat-slos-prometheusrule.yaml` | Argo CD (`shoplab-dev`) |
| Dashboards de Grafana (6 `ConfigMap` en `monitoring`: JVM, HTTP, Pods, Health, LLM & Cost y Chat SLOs) | `infra/observability/` de **shoplab-helpdesk** | Argo CD (`shoplab-observability`) |

- Prometheus selecciona **todos** los `ServiceMonitor` y `PrometheusRule` (`serviceMonitorSelectorNilUsesHelmValues` y
  `ruleSelectorNilUsesHelmValues` en `false`): no hace falta la etiqueta `release: kube-prometheus-stack` en los manifiestos.
- Alertmanager pide 10m de CPU y 32Mi de memoria, sin almacenamiento (el k3s de Floci no trae `StorageClass`) y sin receptores.
- El `ServiceMonitor` recoge el puerto `http` del `Service` `backend` en `/actuator/prometheus` cada 30 s; el `job` es `backend`.
  El ingress no publica esa ruta (solo `/api` y `/`).
- El `ServiceMonitor/litellm` recoge el puerto `http` del `Service` `litellm` en `/metrics/` (con la barra final: sin ella
  redirige) cada 30 s; el `job` es `litellm`. `/metrics/` no pide clave
  ([ADR-0042](https://github.com/leandroAmariles/shoplab-helpdesk/blob/main/docs/adr/0042-metricas-de-litellm-sin-autenticacion.md)
  de `shoplab-helpdesk`): la `NetworkPolicy` `litellm-ingress` admite solo a los pods `app.kubernetes.io/name: prometheus` del
  namespace `monitoring`. Las etiquetas que identifican al llamante las excluye la configuración del gateway.
- En `dev` Prometheus guarda 6 h y sin volumen: `ShopLab · LLM & Cost` muestra como mucho las últimas 6 h y las pierde al
  reiniciar Prometheus. Grafana no se instala por defecto: `make up OPTIONAL_COMPONENTS=grafana`.
- La Application `shoplab-observability` (`k8s/argocd/application-observability.yaml`) lee `infra/observability` de
  `shoplab-helpdesk` en `main`, con `prune`, `selfHeal` y `ServerSideApply`. Un dashboard fusionado allí llega solo al
  clúster; la PR de `shoplab-helpdesk` debe fusionarse antes que la que añade esta Application.

## Componentes del plano de control que no se vigilan (LAB-149)

`monitoring.tf` desactiva `kubeControllerManager`, `kubeScheduler` y `kubeProxy` del chart. Con el chart por defecto, un
entorno sano tenía permanentemente `KubeControllerManagerDown`, `KubeSchedulerDown` y `KubeProxyDown` (críticas): son
`absent(up{job="..."})` y esos jobs no tienen ningún target.

- **Por qué no hay targets**: k3s ejecuta esos tres componentes dentro de su propio proceso. En `kube-system` no hay pods de
  ellos y los `Service` que crea el chart se quedan sin endpoints.
- **Qué se decidió**: desactivar, no exponer. Exponerlos exige abrir sus puertos de métricas en los argumentos de k3s (que
  generan Floci o `kind`, no este repositorio) y no aporta nada a un laboratorio. Dejarlas disparadas enseña a ignorar todas
  las alertas críticas.
- **Qué desaparece**: sus `ServiceMonitor` y `Service`, las 6 reglas de alerta (`*Down` y `*InstanceUnreachable`), las reglas de
  grabación del scheduler y sus tres paneles de Grafana. El chart ata todo eso a `kubeX.enabled`, así que queda coherente.
- **Qué se conserva**: `kubelet`, `apiserver`, `coredns`, kube-state-metrics y todas las demás reglas, y `ServiceDown`.
- **Modo `kind`**: se aplica igual. En `kind` esos componentes sí son pods, pero escuchan en `127.0.0.1` por defecto, así que
  Prometheus tampoco los alcanza sin reconfigurarlos. Para vigilarlos allí habría que volver a activarlos y exponer sus
  puertos; no se hace.
- **Si hace falta volver a vigilarlos** (otro tipo de clúster): quitar esas tres líneas de `monitoring.tf` y exponer las
  métricas de cada componente. La prueba `does_not_watch_the_components_k3s_runs_inside_its_own_process` del módulo avisará.

En un entorno sano, la única alerta disparada es `Watchdog`, que está pensada para estarlo.

## La alerta BackendDown

`up{job="backend",namespace="shoplab-dev"} == 0 or absent(up{...})` durante 2 minutos, severidad `critical`. El `absent()`
cubre 0 réplicas o un `Deployment` borrado, caso en el que la serie `up` desaparece y `up == 0` nunca se cumpliría.

Prueba local, sin clúster: `make prom-rules` renderiza el overlay `dev`, extrae la regla y ejecuta `promtool check rules` y
`promtool test rules` con `rules-tests/backend-down.test.yaml` (5 casos). `promtool` se fija en `versions.env`
(`PROMTOOL_VERSION`) y lo instala `scripts/ci-install-tools.sh` en el CI. Ajustar el umbral (`for`) o la expresión exige
actualizar esa prueba en la misma PR.

## Alertas de los SLOs del chat (LAB-97)

`PrometheusRule/chat-slos`, grupo `chat-slos`. Las definiciones y el porqué de cada umbral están en
`docs/capacidad-chat.md` de `shoplab-helpdesk`.

| Alerta | Condición | `for` | Severidad |
| --- | --- | --- | --- |
| `ChatFirstTokenLatencySLOBreach` | p95 del primer token > 4 s (5 min) | 5m | `warning` |
| `ChatTurnLatencySLOBreach` | p95 de un turno completado > 20 s (5 min) | 5m | `warning` |
| `ChatErrorRateSLOBreach` | turnos con error > 2 % (5 min) | 5m | `critical` |
| `ChatCostPerConversationSLOBreach` | coste de referencia de 3 turnos > $0,005 (15 min, solo claves `chat-*`) | 10m | `warning` |

Todas exigen al menos 5 eventos en su ventana. Se ven en Prometheus (`/alerts`), Alertmanager y, con
`OPTIONAL_COMPONENTS=grafana`, en *Alerting → Alert rules* de Grafana. **No hay receptores externos**: nadie recibe un
aviso.

**Calibración** ([`docs/capacidad-chat.md`](https://github.com/leandroAmariles/shoplab-helpdesk/blob/main/docs/capacidad-chat.md)
de `shoplab-helpdesk`): el 2026-12-29 se midió la carga en el clúster local con una RTX 5070 y se confirmaron los
umbrales sin cambios. Con hasta 6 usuarios virtuales no hubo errores, el p95 del primer token llegó a 1,9 s y el de un
turno a 2,6 s, y el coste de referencia por conversación a $0,0007. **No se ha medido** una máquina sin GPU ni el punto de
saturación.

`make prom-rules` une los grupos de todas las `PrometheusRule` del overlay `dev` y ejecuta `promtool check rules` y
`promtool test rules` con `rules-tests/*.test.yaml` (las del chat, en `chat-slos.test.yaml`). Cambiar un umbral exige
actualizar la prueba en la misma PR.

## Verlo en el clúster local

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 &
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80 &
kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093:9093 &
curl -s localhost:9090/api/v1/targets | jq '.data.activeTargets[] | select(.labels.job=="backend") | .health'
kubectl -n argocd get applications     # shoplab-root, shoplab-dev y shoplab-observability en Synced
```

Los nombres de los `Service` dependen del release (`kube-prometheus-stack`). Si el backend aparece como caído justo tras
fusionar, es lo esperado hasta que el despliegue continuo (LAB-81) publique una imagen que ya expone `/actuator/prometheus`.

## Langfuse (LAB-64)

> **Opcional desde LAB-150**: por defecto no se instala (consume ~2,3 GiB del nodo de 8,8 GiB). `make up
> OPTIONAL_COMPONENTS=langfuse` lo despliega; ver [capacidad-dev.md](capacidad-dev.md). Lo mismo para Grafana.

Langfuse guarda una traza por cada turno del chat (pregunta, prompt, fragmentos recuperados con su puntuación, herramientas,
tokens y coste). Cuando se pide, Argo CD lo despliega con su propia Application (`shoplab-langfuse`) desde `k8s/optional/langfuse/`
(que reutiliza `k8s/base/langfuse/`): seis cargas, todas con versión fija y `securityContext` endurecido:

| Carga | Tipo | Imagen | Datos |
|---|---|---|---|
| `langfuse-web` (3000) y `langfuse-worker` (3030) | Deployment | `langfuse:4.77.0`, `langfuse-worker:4.77.0` | sin estado |
| `langfuse-postgres` | StatefulSet | `postgres:17.7` | PVC `local-path` de 2Gi |
| `langfuse-clickhouse` | StatefulSet | `clickhouse-server:26.3.62.3` | PVC de 5Gi |
| `langfuse-redis` | StatefulSet | `redis:7.4.6` | PVC de 1Gi |
| `langfuse-minio` | StatefulSet | `chainguard/minio` por digest | PVC de 2Gi |

Todos los `Service` son `ClusterIP`: **no hay Ingress ni NodePort** (los almacenes nunca se publican). El backend de dev
envía las trazas a `http://langfuse-web:3000/api/public/otel` (ver `SHOPLAB_CHAT_TRACING_*` en el overlay `dev`) con las
claves del proyecto, que salen del mismo secreto que usa Langfuse para crearlo.

### Acceso a la interfaz

```bash
kubectl -n shoplab-dev port-forward svc/langfuse-web 3001:3000
# http://localhost:3001  (usuario admin@shoplab.local, contraseña admin: `make up` la fija en dev local)
```

Es el puerto 3001 porque `NEXTAUTH_URL` vale `http://localhost:3001`; con otro puerto local el inicio de sesión falla.

### El secreto `/shoplab/dev/langfuse`

Un solo secreto de Secrets Manager con un JSON de diez claves (Terraform lo crea al ser `langfuse` un secreto requerido de
`terraform/modules/secrets`). Cada clave se convierte en una clave del Secret `langfuse-credentials`:

| Clave | Uso |
|---|---|
| `POSTGRES_PASSWORD`, `CLICKHOUSE_PASSWORD`, `REDIS_AUTH`, `MINIO_ROOT_PASSWORD` | contraseñas de los cuatro almacenes |
| `SALT`, `NEXTAUTH_SECRET` | secretos de la aplicación |
| `ENCRYPTION_KEY` | 64 caracteres hexadecimales (`openssl rand -hex 32`) |
| `LANGFUSE_INIT_PROJECT_PUBLIC_KEY`, `LANGFUSE_INIT_PROJECT_SECRET_KEY` | claves del proyecto (`pk-lf-…`, `sk-lf-…`); también las lee el backend |
| `LANGFUSE_INIT_USER_PASSWORD` | contraseña del usuario inicial (`ensure-secrets.sh` genera `admin`; solo se aplica al crear el usuario, no cambia la de uno existente) |

Cárgalo desde `terraform/envs/dev/secrets.auto.tfvars` (no versionado; el ejemplo está en
`secrets.auto.tfvars.example`) como una cadena JSON en la entrada `langfuse`. Evita caracteres especiales en
`POSTGRES_PASSWORD`: va dentro de la `DATABASE_URL`.

### Qué se conserva

Los datos viven en PVC `local-path` del nodo: sobreviven a reinicios de los pods, y a `make down`, **no** a `make destroy`.
Tras `make destroy && make up` Langfuse vuelve sin pasos manuales (organización, proyecto y claves los crea `LANGFUSE_INIT_*`),
pero sin las trazas anteriores.
