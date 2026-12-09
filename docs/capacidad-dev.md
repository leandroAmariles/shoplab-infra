# Capacidad del nodo de dev y componentes opcionales (LAB-150)

El ambiente dev es **un solo nodo**. Floci lo crea como un contenedor k3s con un **límite de memoria de 8,8 GiB** (9,45 GB) y
2 CPU, aunque el Docker del equipo tenga más. Si el nodo llega a ese límite, Docker mata el contenedor entero y con él todo el
clúster. El kubelet lo reserva así:

| Concepto | Valor |
|---|---|
| Memoria del contenedor del nodo | 8,8 GiB (9011 Mi) |
| Memoria asignable a pods | 7436 Mi (lo que usa `kubectl describe node` y el porcentaje de `kubectl top node`) |
| Expulsión de pods | a partir de ~8,9 GiB usados (`memory.available` < 6643 Mi sobre los 15,5 GiB que ve el nodo) |
| CPU asignable | ~1940 m |

## Qué se midió (2026-12-09, dev con todo encendido)

`kubectl top` y `kubectl describe node`, entorno en reposo:

| Medida | Valor |
|---|---|
| Memoria usada del nodo | **8325 Mi (111 %** de lo asignable; 92 % del límite del contenedor) |
| Memoria reservada (requests) | 5878 Mi (79 %) |
| Memoria en límites | 11 562 Mi (155 %) |
| CPU reservada | 1690 m (87 %) |
| Pods | 34 |

Quién consume (memoria real, en Mi): Langfuse 2360 (ClickHouse 1024, web 772, worker 388, MinIO 106, Postgres 56, Redis 14),
LiteLLM 681, Grafana 600, Prometheus 458, retrieval-service 370, ingress-nginx 291, chat-service 271, Argo CD ~350 y el resto de
servicios de la tienda ~200 cada uno. Los pods suman 6605 Mi; el resto (k3s, containerd, caché) son ~1,7 GiB.

Con ese margen (unos 650 Mi hasta el límite) cualquier rollout, que levanta una réplica nueva antes de quitar la vieja, o el
`ml-service` pendiente podían dejar pods `Pending` o expulsados.

## La decisión

**Se hacen opcionales Langfuse y Grafana y no se amplía el nodo** (decisión del responsable, 2026-12-07). Por defecto no se
instalan. Es lo que permite bajar del 80 % con los componentes que usan los servicios de la tienda:

| Configuración | Memoria usada (nodo) | % de lo asignable | ¿< 80 %? |
|---|---|---|---|
| Todo (antes) | 8325 Mi | 111 % | no |
| Solo Langfuse | ~7725 Mi | ~104 % | no |
| Solo Grafana | ~5965 Mi | ~80 % | no, por poco |
| **Ninguno (por defecto)** | **~5365 Mi** | **~72 %** | **sí** |

Las cifras de «después» se **calculan** restando lo que consume cada componente (Langfuse 2360 Mi, Grafana 600 Mi) de la
medición de arriba; falta medirlas con un `make up` real (ver `specs/LAB-150-dev-node-memory/validation.md`). La memoria
reservada baja de 5878 a ~3380 Mi (45 %) y la CPU reservada de 1690 m a ~1040 m (54 %): el cambio no empeora la CPU.

**Langfuse solo no cabe con margen** (~104 %): activarlo exige apagar más cosas o ampliar el nodo (consultar antes, LAB-150).
Por eso `make up` avisa cuando se pide.

## Cómo se activan y se quitan

```bash
make up OPTIONAL_COMPONENTS="langfuse grafana"   # los pide (comas o espacios) y la elección queda guardada
make up                                          # a secas: conserva lo pedido la última vez
make up OPTIONAL_COMPONENTS=none                 # los quita
```

- La elección se guarda en `terraform/envs/dev/.optional-components` (ignorado por git; `make destroy` no lo borra) y se pasa a
  Terraform como `optional_components`. Sin ese archivo, un `make up` a secas apagaría Langfuse sin avisar.
- **Grafana**: Terraform la instala con la pila de monitorización (`grafana_enabled`). Prometheus, Alertmanager y las alertas no
  dependen de ella; los dashboards (`shoplab-observability`) quedan como `ConfigMap` sin visor.
- **Langfuse**: Terraform añade a la Application raíz el componente `k8s/argocd-optional/langfuse`, que crea la Application
  `shoplab-langfuse` (carga `k8s/optional/langfuse`, los mismos manifiestos que antes estaban en el overlay `dev`). Al quitarlo,
  Argo CD elimina esa Application y sus pods. Los PVC de Langfuse no se borran (comportamiento por defecto de los StatefulSet):
  al volver a pedirlo recupera sus datos; `make destroy` sí los borra.
- Los túneles de `make forward` omiten sin error los componentes apagados (salen como `off`). `make quality` pide Langfuse y
  lo dice si falta.
- Al migrar un entorno que ya tenía Langfuse dentro de `shoplab-dev`, Argo CD puede avisar un rato de recursos compartidos
  entre las dos Applications mientras se reparten; los datos se conservan por los PVC.

## Qué sigue funcionando sin ellos

- **Sin Langfuse**: los servicios responden igual. `chat-service` no puede entregar sus trazas y lo registra
  («A batch of chat traces could not be delivered to Langfuse… the chat is not affected»); sus prompts versionados (LAB-85)
  usan los de respaldo. Se comprobó con `langfuse-web` inaccesible: las preguntas nuevas dieron 200 con la respuesta completa.
  No hay trazas ni puntuaciones, y `make quality` no funciona.
- **Sin Grafana**: no hay visor de dashboards; Prometheus (`localhost:9090`) y Alertmanager siguen igual.

## Requisitos del equipo

`make up` mide la memoria de Docker **antes de crear nada** y falla si hay menos de **12 GiB** (8,8 GiB del nodo más
PostgreSQL, Ollama y el resto de contenedores del host; es una estimación, no un cálculo del límite exacto). Se cambia con
`MIN_DOCKER_MEMORY_MIB` y se puede seguir bajo responsabilidad propia con `ALLOW_LOW_MEMORY=1`. En Docker Desktop con WSL2 la
memoria se sube con `memory=` en `.wslconfig`.

## Criterio para lo que viene

Antes de añadir un componente al clúster de dev (por ejemplo `ml-service` o MLflow, que hoy corren en Docker fuera del
clúster), medir su memoria real con `kubectl top` y comprobar que el nodo en reposo sigue por debajo del 80 %. Si no cabe, o
es opcional como estos dos, o se consulta antes de ampliar el nodo.
