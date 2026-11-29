output "web_url" {
  value = "http://localhost:${local.config.web_port}"
}

output "api_url" {
  value = "http://localhost:${local.config.api_port}"
}

output "swagger_url" {
  value = "http://localhost:${local.config.api_port}/swagger-ui.html"
}

output "redis_url" {
  value = "redis://127.0.0.1:${local.config.redis_port}"
}

output "argocd_url" {
  value = local.config.argocd_enabled ? "https://localhost:${local.config.argocd_port}" : null
}
