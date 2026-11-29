# Contrato: red y puertos

```text
equipo (127.0.0.1)
  :4200 ─> nodo kind :30080 ─> Service web-local ─> pod web :8080 ─> Service api
  :8080 ─> nodo kind :30081 ─> Service api-local ─> pod api :8080
  :6379 ─> nodo kind :30379 ─> Service redis-local ─> pod redis :6379
  :8443 ─> nodo kind :30443 ─> Service argocd-server-local ─> pod argocd-server :8080
  :5433 ─> contenedor catalog-db :5432
                                                       │
red Docker "kind"                                      ├─> quipux-litellm:4000
                                                       └─> quipux-catalog-db:5432
equipo (Ollama, no lo gestiona make up)
  litellm ─> host.docker.internal:11434 (ollama_port)
red Docker "quipux-cluster_default"
  catalog-index ─> litellm:4000, catalog-db:5432
```

| Elemento | Publicado en el equipo | Redes Docker |
|---|---|---|
| nodo `kind` | `4200`, `8080`, `6379`, `8443` y el API server, solo en `127.0.0.1` | `kind` |
| `litellm` | no | `kind`, `quipux-cluster_default` |
| `catalog-db` | `5433`, solo en `127.0.0.1` | `kind`, `quipux-cluster_default` |
| `catalog-index` | no | `quipux-cluster_default` |

- Los Service `redis` y `kafka` de `k8s/` siguen como `ClusterIP`; Redis se publica con `redis-local`.
- La composición `quipux-ia` también usa `5433`: para tener las dos a la vez, cambia `catalog_db_port`.
- La red `kind` la crea el clúster y Compose la usa como externa; `make down` no la elimina.
- Comprobación de `make up` con IA: desde el pod `api`, `nc -z` a `quipux-litellm 4000` y `quipux-catalog-db 5432`.
