mock_provider "helm" {}
mock_provider "kubernetes" {}

variables {
  argocd_initial_app = {
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name       = "shoplab-root"
      namespace  = "argocd"
      finalizers = ["resources-finalizer.argocd.argoproj.io"]
    }
    spec = {
      project = "default"
      source = {
        repoURL        = "https://github.com/leandroAmariles/shoplab-infra"
        targetRevision = "main"
        path           = "k8s/argocd"
      }
      destination = {
        server    = "https://kubernetes.default.svc"
        namespace = "argocd"
      }
      syncPolicy = {
        automated = { prune = true, selfHeal = true }
      }
    }
  }

  chart_versions = {
    ingress_nginx         = "4.15.1"
    external_secrets      = "2.14.0"
    kube_prometheus_stack = "92.13.1"
    argo_cd               = "10.11.1"
  }
}

run "installs_four_platform_components_with_pinned_versions" {
  command = plan

  assert {
    condition     = helm_release.ingress_nginx.version == "4.15.1"
    error_message = "ingress-nginx debe usar la versión exacta recibida"
  }

  assert {
    condition     = helm_release.external_secrets.version == "2.14.0"
    error_message = "external-secrets debe usar la versión exacta recibida"
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.version == "92.13.1"
    error_message = "kube-prometheus-stack debe usar la versión exacta recibida"
  }

  assert {
    condition     = helm_release.argo_cd.version == "10.11.1"
    error_message = "argo-cd debe usar la versión exacta recibida"
  }
}

run "uses_the_given_redis_image_repository_for_argocd" {
  command = plan

  variables {
    argocd_redis_image_repository = "mirror.gcr.io/library/redis"
  }

  assert {
    condition     = one([for s in helm_release.argo_cd.set : s.value if s.name == "redis.image.repository"]) == "mirror.gcr.io/library/redis"
    error_message = "Argo CD debe usar el repositorio de Redis recibido"
  }
}

run "rejects_a_redis_image_repository_with_a_tag" {
  command = plan

  variables {
    argocd_redis_image_repository = "mirror.gcr.io/library/redis:latest"
  }

  expect_failures = [var.argocd_redis_image_repository]
}

run "exposes_installed_components_and_argocd_url" {
  command = plan

  assert {
    condition     = length(output.installed_components) == 4
    error_message = "installed_components debe listar los cuatro componentes"
  }

  assert {
    condition     = output.argocd_url != ""
    error_message = "El módulo debe exponer argocd_url"
  }
}

run "rejects_latest_chart_version" {
  command = plan

  variables {
    chart_versions = {
      ingress_nginx         = "latest"
      external_secrets      = "2.14.0"
      kube_prometheus_stack = "92.13.1"
      argo_cd               = "10.11.1"
    }
  }

  expect_failures = [var.chart_versions]
}

run "rejects_open_range_chart_version" {
  command = plan

  variables {
    chart_versions = {
      ingress_nginx         = "4.15.1"
      external_secrets      = ">= 2.0.0"
      kube_prometheus_stack = "92.13.1"
      argo_cd               = "10.11.1"
    }
  }

  expect_failures = [var.chart_versions]
}

run "creates_the_root_application_from_the_given_manifest" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.argocd_initial_app.values[0]).application.metadata.name == "shoplab-root"
    error_message = "La Application inicial debe ser la raíz recibida"
  }

  assert {
    condition     = yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.source.path == "k8s/argocd"
    error_message = "La raíz debe sincronizar k8s/argocd"
  }

  assert {
    condition = (
      yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.syncPolicy.automated.prune &&
      yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.syncPolicy.automated.selfHeal
    )
    error_message = "La raíz debe sincronizar con prune y selfHeal"
  }

  assert {
    condition     = contains(yamldecode(helm_release.argocd_initial_app.values[0]).application.metadata.finalizers, "resources-finalizer.argocd.argoproj.io")
    error_message = "La raíz debe llevar el finalizer de Argo CD"
  }
}

run "rejects_a_template_repo_url_in_the_initial_app" {
  command = plan

  variables {
    argocd_initial_app = {
      kind = "Application"
      spec = { source = { repoURL = "https://github.com/CAMBIA-ESTE-OWNER/shoplab-infra", targetRevision = "main" } }
    }
  }

  expect_failures = [var.argocd_initial_app]
}

run "rejects_an_initial_app_that_does_not_follow_main" {
  command = plan

  variables {
    argocd_initial_app = {
      kind = "Application"
      spec = { source = { repoURL = "https://github.com/leandroAmariles/shoplab-infra", targetRevision = "HEAD" } }
    }
  }

  expect_failures = [var.argocd_initial_app]
}

run "rejects_an_initial_app_that_is_not_an_application" {
  command = plan

  variables {
    argocd_initial_app = {
      kind = "Deployment"
      spec = { source = { repoURL = "https://github.com/leandroAmariles/shoplab-infra", targetRevision = "main" } }
    }
  }

  expect_failures = [var.argocd_initial_app]
}

run "exposes_argocd_through_the_local_ingress" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.argo_cd.values[0]).server.ingress.enabled == true
    error_message = "Argo CD debe publicarse con un ingress"
  }

  assert {
    condition     = yamldecode(helm_release.argo_cd.values[0]).server.ingress.ingressClassName == "nginx"
    error_message = "El ingress de Argo CD debe usar la clase nginx"
  }

  assert {
    condition     = yamldecode(helm_release.argo_cd.values[0]).server.ingress.hostname == "argocd.localtest.me"
    error_message = "El ingress de Argo CD debe usar el host por defecto argocd.localtest.me"
  }

  assert {
    condition     = yamldecode(helm_release.argo_cd.values[0]).configs.params["server.insecure"] == true
    error_message = "Argo CD debe servir HTTP detrás del ingress (server.insecure)"
  }

  assert {
    condition     = output.argocd_url == "http://argocd.localtest.me:8080"
    error_message = "argocd_url debe apuntar al host del ingress"
  }
}

run "uses_the_given_argocd_host" {
  command = plan

  variables {
    argocd_host = "gitops.localtest.me"
  }

  assert {
    condition     = yamldecode(helm_release.argo_cd.values[0]).server.ingress.hostname == "gitops.localtest.me"
    error_message = "El ingress debe usar el host recibido"
  }
}

run "rejects_an_argocd_host_outside_localtest_me" {
  command = plan

  variables {
    argocd_host = "argocd.example.com"
  }

  expect_failures = [var.argocd_host]
}

run "enables_alertmanager_with_minimal_resources" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).alertmanager.enabled == true
    error_message = "Alertmanager debe estar activo: la alerta ServiceDown (LAB-102) llega a él"
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).alertmanager.alertmanagerSpec.resources.requests.cpu == "10m" &&
      yamldecode(helm_release.kube_prometheus_stack.values[0]).alertmanager.alertmanagerSpec.resources.requests.memory == "32Mi"
    )
    error_message = "Alertmanager debe pedir solo 10m de CPU y 32Mi de memoria (el k3s local tiene ~2 CPU)"
  }

  assert {
    condition     = !can(yamldecode(helm_release.kube_prometheus_stack.values[0]).alertmanager.alertmanagerSpec.storage)
    error_message = "Alertmanager no debe pedir almacenamiento: el k3s de Floci no trae StorageClass"
  }
}

run "selects_every_service_monitor_and_rule" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues == false
    error_message = "Prometheus debe seleccionar todos los ServiceMonitor, no solo los del release de Helm"
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues == false
    error_message = "Prometheus debe seleccionar todas las PrometheusRule, no solo las del release de Helm"
  }
}

run "installs_a_default_storage_class_provisioner" {
  command = plan

  assert {
    condition     = helm_release.local_path_storage.namespace == "local-path-storage"
    error_message = "local-path-provisioner debe vivir en su propio namespace"
  }

  # /var/lib/rancher/k3s es el único directorio del nodo respaldado por un volumen de Docker: fuera de él, los datos de
  # los PVC se pierden cuando Floci recrea el contenedor de k3s.
  assert {
    condition     = startswith(yamldecode(file("${path.module}/charts/local-path-storage/values.yaml")).nodePath, "/var/lib/rancher/k3s/")
    error_message = "Los volúmenes deben crearse bajo /var/lib/rancher/k3s para sobrevivir a la recreación del nodo"
  }
}

run "sets_a_fixed_argocd_admin_password_hash" {
  command = plan

  assert {
    condition     = strcontains(helm_release.argo_cd.values[0], "\"argocdServerAdminPassword\": \"$2a$10$")
    error_message = "Argo CD debe recibir el hash bcrypt de la contraseña de admin"
  }
}

run "rejects_a_plaintext_argocd_admin_password" {
  command = plan

  variables {
    argocd_admin_password_hash = "admin"
  }

  expect_failures = [var.argocd_admin_password_hash]
}

# LAB-148: el apiserver de Floci solo verifica los tokens firmados con su clave, y el controller-manager de k3s firma los
# tokens legados (Secret kubernetes.io/service-account-token) con otra. Con el Secret, kubelet y apiserver dan 401.
run "scrapes_the_control_plane_with_the_projected_token" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).prometheus.controlPlaneScrapeClass.enabled == true
    error_message = "Prometheus debe recoger kubelet y apiserver con la scrape class que usa el token proyectado del pod"
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).prometheus.serviceAccount.createTokenSecret == false
    error_message = "No debe crearse el Secret de token legado: su firma no la verifica el apiserver de Floci"
  }
}

# LAB-149: k3s ejecuta scheduler, controller-manager y kube-proxy dentro de su proceso: no hay pods ni endpoints que
# descubrir, así que sus jobs tienen 0 targets y las alertas *Down del chart se disparan siempre (absent(up{...})).
run "does_not_watch_the_components_k3s_runs_inside_its_own_process" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).kubeControllerManager.enabled == false
    error_message = "kube-controller-manager no debe vigilarse por separado: en k3s no es un proceso aparte"
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).kubeScheduler.enabled == false
    error_message = "kube-scheduler no debe vigilarse por separado: en k3s no es un proceso aparte"
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).kubeProxy.enabled == false
    error_message = "kube-proxy no debe vigilarse por separado: en k3s no es un proceso aparte"
  }

  # FR-002: solo se desactivan esos tres; kubelet, apiserver y coredns siguen vigilados (valores por defecto del chart).
  assert {
    condition = alltrue([
      for k in ["kubelet", "kubeApiServer", "coreDns"] :
      try(yamldecode(helm_release.kube_prometheus_stack.values[0])[k].enabled, true)
    ])
    error_message = "Solo deben desactivarse kube-controller-manager, kube-scheduler y kube-proxy"
  }
}

# LAB-150: Grafana y Langfuse son opcionales en dev; sin ellos el nodo (8,8 GiB) queda por debajo del 80 % de memoria.
run "installs_grafana_by_default" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.enabled == true
    error_message = "Grafana debe instalarse por defecto en el módulo; es el ambiente quien lo desactiva"
  }
}

run "does_not_install_grafana_when_disabled" {
  command = plan

  variables {
    grafana_enabled = false
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.enabled == false
    error_message = "Con grafana_enabled = false no debe instalarse Grafana"
  }
}

run "keeps_the_root_application_untouched_without_components" {
  command = plan

  assert {
    condition     = !can(yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.source.kustomize)
    error_message = "Sin componentes opcionales la Application raíz no debe llevar bloque kustomize"
  }
}

run "adds_the_optional_components_to_the_root_application" {
  command = plan

  variables {
    argocd_components = ["../argocd-optional/langfuse"]
  }

  assert {
    condition     = yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.source.kustomize.components == ["../argocd-optional/langfuse"]
    error_message = "La Application raíz debe sincronizar los componentes opcionales pedidos"
  }

  assert {
    condition     = yamldecode(helm_release.argocd_initial_app.values[0]).application.spec.source.path == "k8s/argocd"
    error_message = "Añadir componentes no debe cambiar el directorio que sincroniza la raíz"
  }
}

run "rejects_a_component_outside_the_optional_directory" {
  command = plan

  variables {
    argocd_components = ["../../etc/passwd"]
  }

  expect_failures = [var.argocd_components]
}
