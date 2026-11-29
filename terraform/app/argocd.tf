# Opcional: Argo CD despliega la rama main de GitHub en lugar de los manifiestos locales.

locals {
  argocd_manifest = "https://raw.githubusercontent.com/argoproj/argo-cd/v3.5.9/manifests/install.yaml"
}

resource "terraform_data" "argocd" {
  count = local.config.argocd_enabled ? 1 : 0

  # Al destruir solo se puede leer el propio recurso: la dirección del manifiesto queda guardada en él.
  input            = local.argocd_manifest
  triggers_replace = [var.cluster_instance, local.argocd_manifest]

  provisioner "local-exec" {
    command     = "kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -"
    working_dir = local.repository_dir
    environment = local.kubectl_env
  }

  provisioner "local-exec" {
    command     = "kubectl apply -n argocd --server-side --force-conflicts -f ${local.argocd_manifest}"
    working_dir = local.repository_dir
    environment = local.kubectl_env
  }

  provisioner "local-exec" {
    command     = "kubectl -n argocd rollout status deployment/argocd-server --timeout=300s"
    working_dir = local.repository_dir
    environment = local.kubectl_env
  }

  # La Application se borra primero y no tiene finalizador: lo desplegado permanece.
  provisioner "local-exec" {
    when        = destroy
    command     = "kubectl -n argocd delete application quipux-playlist --ignore-not-found"
    working_dir = "${path.module}/../.."
    environment = { KUBECONFIG = ".local/kubeconfig" }
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "kubectl delete -n argocd --ignore-not-found -f ${self.input}"
    working_dir = "${path.module}/../.."
    environment = { KUBECONFIG = ".local/kubeconfig" }
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "kubectl delete namespace argocd --ignore-not-found"
    working_dir = "${path.module}/../.."
    environment = { KUBECONFIG = ".local/kubeconfig" }
  }
}

# Usuario admin con contraseña fija, pedida para este entorno local: la consola solo escucha en 127.0.0.1.
resource "kubernetes_secret_v1_data" "argocd_admin" {
  count = local.config.argocd_enabled ? 1 : 0

  metadata {
    name      = "argocd-secret"
    namespace = "argocd"
  }

  data = {
    "admin.password"      = bcrypt("admin")
    "admin.passwordMtime" = timestamp()
  }

  # Argo CD ya escribió estas claves al arrancar.
  force = true

  # bcrypt y timestamp cambian en cada plan: solo se escriben al instalar Argo CD.
  lifecycle {
    ignore_changes       = [data]
    replace_triggered_by = [terraform_data.argocd[0]]
  }

  # La contraseña aleatoria inicial deja de servir.
  provisioner "local-exec" {
    command     = "kubectl -n argocd delete secret argocd-initial-admin-secret --ignore-not-found"
    working_dir = local.repository_dir
    environment = local.kubectl_env
  }

  depends_on = [terraform_data.argocd]
}

resource "kubernetes_service_v1" "argocd_local" {
  count = local.config.argocd_enabled ? 1 : 0

  metadata {
    name      = "argocd-server-local"
    namespace = "argocd"
  }

  spec {
    type     = "NodePort"
    selector = { "app.kubernetes.io/name" = "argocd-server" }

    port {
      name        = "https"
      port        = 443
      target_port = "8080"
      node_port   = 30443
    }
  }

  lifecycle {
    replace_triggered_by = [terraform_data.argocd[0]]
  }

  depends_on = [terraform_data.argocd]
}

resource "terraform_data" "argocd_application" {
  count = local.config.argocd_enabled ? 1 : 0

  triggers_replace = [terraform_data.argocd[0].id, filesha256("${path.module}/../../argocd/application.yaml")]

  provisioner "local-exec" {
    command     = "kubectl apply -f argocd/application.yaml"
    working_dir = local.repository_dir
    environment = local.kubectl_env
  }

  depends_on = [kubernetes_secret_v1.playlist]
}
