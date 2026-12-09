resource "helm_release" "kube_prometheus_stack" {
  name             = "kube-prometheus-stack"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.chart_versions.kube_prometheus_stack

  # Pila base reducida para una máquina de desarrollo.
  values = [yamlencode({
    # Alertmanager recibe la alerta ServiceDown (LAB-102). Sin almacenamiento: el k3s de Floci no trae StorageClass, así
    # que un PVC dejaría el pod en Pending; las alertas silenciadas se pierden al reiniciar, aceptable en el laboratorio.
    alertmanager = {
      enabled = true
      alertmanagerSpec = {
        resources = { requests = { cpu = "10m", memory = "32Mi" } }
      }
    }
    # node-exporter necesita montajes del host que no existen en k3s dentro de Docker (CreateContainerError).
    nodeExporter = { enabled = false }
    "prometheus-node-exporter" = {
      enabled = false
    }
    # k3s ejecuta kube-controller-manager, kube-scheduler y kube-proxy dentro de su propio proceso: no hay pods ni
    # endpoints que Prometheus pueda descubrir. Con el chart por defecto sus jobs tienen 0 targets y las alertas
    # KubeControllerManagerDown, KubeSchedulerDown y KubeProxyDown (críticas) se disparan siempre. Se desactiva solo la
    # vigilancia de esos tres (ServiceMonitor, Service, reglas y paneles); kubelet, apiserver y coredns siguen igual (LAB-149).
    kubeControllerManager = { enabled = false }
    kubeScheduler         = { enabled = false }
    kubeProxy             = { enabled = false }
    prometheus = {
      # kubelet y apiserver se recogen con el token proyectado del pod de Prometheus, que rota el kubelet. El chart por
      # defecto usa un Secret de token legado, y en el k3s de Floci ese token da 401: el controller-manager lo firma con
      # la clave propia de k3s y el apiserver solo verifica con la que Floci le pasa en service-account-key-file (LAB-148).
      serviceAccount          = { createTokenSecret = false }
      controlPlaneScrapeClass = { enabled = true }
      prometheusSpec = {
        retention = "6h"
        # Con los valores por defecto del chart, Prometheus solo selecciona ServiceMonitor y PrometheusRule con la
        # etiqueta release: kube-prometheus-stack y descarta el resto en silencio. Se abre a todos para no acoplar los
        # manifiestos de k8s/ al nombre del release de Helm.
        serviceMonitorSelectorNilUsesHelmValues = false
        ruleSelectorNilUsesHelmValues           = false
        resources                               = { requests = { cpu = "100m", memory = "400Mi" } }
      }
    }
    # Grafana es opcional (LAB-150): consume ~0,7 GiB del nodo de 8,8 GiB. El ambiente dev la desactiva por defecto.
    grafana = {
      enabled = var.grafana_enabled
      # Contraseña fija en dev local (como Argo CD): la que genera el chart cambia en cada instalación.
      adminPassword = "admin"
      resources     = { requests = { cpu = "50m", memory = "128Mi" } }
    }
  })]

  wait    = true
  timeout = 900

  depends_on = [helm_release.external_secrets]
}
