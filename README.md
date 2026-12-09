# shoplab-infra

Infraestructura como código de ShopLab Helpdesk (LAB-98): Terraform contra un AWS emulado en local (Floci)
con un EKS local, ingress-nginx, External Secrets Operator, Argo CD y kube-prometheus-stack.

- Código: `terraform/` (módulos `state`, `eks`, `secrets`, `platform` y un único entorno raíz, `envs/dev`)
- Guía: `docs/terraform-local.md`
- Especificación: `specs/LAB-98-terraform-floci-eks/` en el repositorio `shoplab-helpdesk`

Uso previsto: `make up` crea o reanuda el entorno; `make down` lo detiene sin borrar volúmenes; `make destroy` lo borra.

Tras crear un entorno nuevo (o tras `make destroy`), `make seed` prepara los datos: sube los documentos de la base de
conocimiento y sincroniza el catálogo de productos con el índice de búsqueda (LAB-147). Sin ese paso, la búsqueda de
productos devuelve `results: []`. Muestra el avance y falla con un mensaje claro si la sincronización no termina en
`COMPLETED`.

| | Duración aproximada |
| --- | --- |
| Primera vez (32.951 productos) | ~11 minutos con GPU; varias veces más en CPU (sube `CATALOG_SYNC_TIMEOUT`, 3600 s por defecto) |
| Repetirlo con el catálogo ya indexado | ~1,5 minutos: no recalcula lo que no cambió |

Si se interrumpe (Ctrl+C), la sincronización sigue en el servidor: repetir `make seed` espera a la que está en marcha.
Sin clúster (`make up-all` en `shoplab-helpdesk`): `INGRESS_PORT=8080 bash scripts/catalog-sync.sh`.

## Pipeline de CI (LAB-99)

Cada pull request y cada push a `main` ejecutan `.github/workflows/ci.yml`. La lógica de cada control vive en
`scripts/*.sh` y se invoca con `make`, de modo que en local se obtiene el mismo resultado que en CI.

| Job | Qué hace | Equivalente local |
| --- | --- | --- |
| `static` | `terraform fmt -check`, `validate`, TFLint, estructura/pines y `terraform test` de cada módulo, y las pruebas de los scripts de CI | `make fmt-check validate lint pins tf-test test-ci-scripts` |
| `kustomize` | `kustomize build` de `k8s/overlays/dev`, `kubeconform -strict` y políticas de manifiestos (ver abajo) | `make kustomize policies test-policies` |
| `trivy` | Trivy config sobre `terraform/` (y, en `kustomize`, sobre los manifiestos renderizados); falla con HIGH/CRITICAL no exceptuados y sube el SARIF a Security | `make trivy` |
| `plan` | `terraform plan` contra un Floci efímero; lo publica como un único comentario del PR (se actualiza en cada push) | `make plan` (requiere Docker) |
| `ci-gate` | Resume el resultado: falla si algún job falló o se canceló; los omitidos no bloquean | — |

**La CI no ejecuta la prueba de humo** (LAB-129): dejó de pasar en los runners alojados. `make smoke` (requiere
Docker) hace `terraform apply` sobre Floci, espera a que `shoplab-root` esté `Synced` y `Healthy` y destruye;
ejecútalo en local antes de fusionar cambios de infraestructura o de `k8s/`.

Checks requeridos del ruleset de `main` (`.github/rulesets/main-protection.json`): `ci-gate` y `pr-title`.

### Reproducir en local

```bash
make check-tools   # compara las herramientas instaladas con versions.env
make check         # fmt-check, validate, lint, pins, tf-test, kustomize, policies, test-policies y trivy
```

Sin `make` (Git Bash en Windows): `bash scripts/check-tools.sh`, `bash scripts/test.sh [fmt|checks|modules|validate]`,
`bash scripts/lint.sh`, `bash scripts/trivy.sh`.

### Versiones de las herramientas

`versions.env` es la única fuente de versiones (Terraform, TFLint y su plugin AWS, Trivy, kustomize, kubeconform, yq, imagen de Floci y tiempos
límite). El workflow y `make` la leen; `scripts/check-tools.sh` falla si lo instalado difiere
(`ALLOW_TOOL_DRIFT=1` lo convierte en aviso, solo para uso local). Si cambias la versión del plugin de TFLint o la
imagen de Floci, actualiza también `.tflint.hcl` y `docker-compose.yml`: el script lo comprueba.

### Overlays y políticas de manifiestos

`k8s/base` describe backend, frontend, ingest, Postgres con pgvector, Ollama e ingress; el overlay
`k8s/overlays/dev` fija namespace, imágenes, recursos, HPA y configuración del único ambiente, y
`k8s/argocd/` contiene la `Application` raíz (`root.yaml`, la crea Terraform), la de `dev` y la de los dashboards de
Grafana, que es lo que sincroniza la raíz (ver [docs/kustomize.md](docs/kustomize.md), [docs/gitops.md](docs/gitops.md) y
[docs/observability.md](docs/observability.md)). Langfuse y Grafana son opcionales en dev, y por qué: ver
[docs/capacidad-dev.md](docs/capacidad-dev.md). Hay un solo ambiente; para
añadir otro, el ADR-0008 de `shoplab-helpdesk` lista los pasos, entre ellos listar el overlay en `OVERLAYS` de
`versions.env`. `scripts/policy-check.sh` revisa la salida
renderizada (overlay y Applications) y falla con una línea `regla | overlay | recurso | valor` por violación:

| Regla | Falla si |
| --- | --- |
| `IMAGE_LATEST` | una imagen termina en `:latest` (también con digest) |
| `IMAGE_NO_TAG` | una imagen no tiene tag ni digest (un puerto de registro no cuenta como tag) |
| `TEMPLATE_REPO_URL` | aparece el placeholder `CAMBIA-ESTE-OWNER` |
| `TARGET_REVISION_NOT_MAIN` | el `targetRevision` de una `Application`/`ApplicationSet` no es `main` (ausente = `<unset>`) |
| `PLAIN_SECRET` | aparece un recurso `kind: Secret`; las credenciales se declaran como `ExternalSecret` (LAB-80) |
| `APPLICATION_NO_FINALIZER` | una `Application` no lleva el finalizer `resources-finalizer.argocd.argoproj.io` (LAB-79) |

`kubeconform` valida con el catálogo comunitario de CRDs y rechaza los recursos sin esquema. Las herramientas se
instalan en CI con `scripts/ci-install-tools.sh` (verifica el sha256 de cada descarga).

### Excepciones de Trivy

Se declaran en `.trivyignore`, una por línea, siempre precedidas de comentarios con el motivo, el responsable y la
fecha de revisión. No se acepta una excepción sin justificación; retírala cuando el hallazgo se corrija.

### Plan del PR

El estado de Terraform vive en un Floci nuevo en cada ejecución, así que el plan muestra siempre la creación
completa: sirve para detectar errores y revisar el conjunto de recursos, no un diff contra un entorno vivo. En PR
de forks o de Dependabot (token de solo lectura) el plan se escribe en el resumen del job.

### Ruleset de `main`

Se aplica una sola vez, después de que `ci-gate` y `pr-title` hayan corrido al menos una vez en el repositorio:

```bash
bash scripts/apply-ruleset.sh leandroAmariles/shoplab-infra
```
