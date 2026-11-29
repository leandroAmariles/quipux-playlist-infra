# shellcheck shell=bash
# IA en Docker: LiteLLM, PostgreSQL con pgvector e indexación del catálogo. Ollama no se levanta aquí: es el que ya
# tengas en tu equipo.

AI_PROJECT="quipux-cluster"
AI_ENV_FILE="$LOCAL_DIR/compose.env"
# Modelo de embeddings con el que se indexó el catálogo.
AI_INDEXED_MARK="$LOCAL_DIR/catalog-embedding-model"
# listo | sin servidor | faltan modelos | con errores
AI_MODEL_STATUS="sin servidor"

# Las variables de la terminal mandan sobre el archivo de entorno: se quitan para que no lo sustituyan.
ai_compose() {
  (
    unset AI_API_KEY CATALOG_DB_PASSWORD CATALOG_DB_PORT OLLAMA_CHAT_MODEL OLLAMA_EMBEDDING_MODEL OLLAMA_PORT \
      BACKEND_TAG AI_EMBEDDING_MODEL
    docker compose -p "$AI_PROJECT" --env-file "$AI_ENV_FILE" -f compose/compose.cluster.yaml "$@"
  )
}

ai_fail() {
  die "$1. Revisa: docker compose -p $AI_PROJECT logs $2"
}

ai_up() {
  info "Arrancando la pasarela de modelos y el catálogo"
  # --remove-orphans quita el Ollama que levantaban versiones anteriores.
  ai_compose up -d --wait --remove-orphans litellm catalog-db ||
    ai_fail "la pasarela o el catálogo no arrancaron" "litellm catalog-db"
}

# Busca Ollama por la misma ruta que usará la pasarela: desde su contenedor hacia el equipo. Escribe los modelos que
# falten. Termina con 0 si están todos, 4 si falta alguno y otro código si no responde.
ai_check_model() {
  ai_compose exec -T litellm python - 2>/dev/null <<'PYTHON'
import json, os, sys, urllib.request


def full(name):
    return name if ":" in name.rsplit("/", 1)[-1] else name + ":latest"


try:
    with urllib.request.urlopen(os.environ["LITELLM_API_BASE"] + "/api/tags", timeout=5) as response:
        available = {model["name"] for model in json.load(response)["models"]}
except (OSError, ValueError, KeyError):
    sys.exit(3)
wanted = [os.environ[key].split("/", 1)[1] for key in ("LITELLM_CHAT_MODEL", "LITELLM_EMBEDDING_MODEL")]
missing = [name for name in wanted if full(name) not in available]
print(" ".join(missing))
sys.exit(4 if missing else 0)
PYTHON
}

# El backend solo vuelve a indexar si cambia el alias, no el modelo que hay detrás: con otro modelo, los vectores
# guardados no sirven y se borran.
ai_forget_old_vectors() {
  local model="$1"
  [ "$(cat "$AI_INDEXED_MARK" 2>/dev/null || true)" != "$model" ] || return 0
  ai_compose exec -T catalog-db psql -q -U catalog -d catalog -c 'TRUNCATE catalog.song_embedding' \
    >>"$LOG_DIR/ai.log" 2>&1 || ai_fail "no se pudo vaciar el catálogo" catalog-db
  rm -f "$AI_INDEXED_MARK"
}

# ai_prepare_model <puerto> <modelo de embeddings>. Sin Ollama o sin modelos make up no se detiene: la API responde con
# respaldo. Nunca se descarga nada.
ai_prepare_model() {
  local port="$1" model="$2" missing name code=0
  info "Buscando Ollama en el puerto $port"
  missing="$(ai_check_model | tr -d '\r')" || code=$?
  case "$code" in
    0) ;;
    4)
      AI_MODEL_STATUS="faltan modelos"
      warn "Ollama responde, pero faltan modelos. Descárgalos y repite make up:"
      for name in $missing; do
        printf '         ollama pull %s\n' "$name" >&2
      done
      return 0
      ;;
    *)
      AI_MODEL_STATUS="sin servidor"
      warn "Ollama no responde en el puerto $port. Arráncalo y repite make up para indexar el catálogo"
      return 0
      ;;
  esac
  AI_MODEL_STATUS="con errores"

  ai_forget_old_vectors "$model"
  info "Indexando el catálogo de canciones"
  if ! ai_compose run --rm -T --no-deps catalog-index >"$LOG_DIR/catalog-index.log" 2>&1; then
    warn "la indexación falló: revisa que '$model' sea de 768 dimensiones.
       Registro: $LOG_DIR/catalog-index.log"
    return 0
  fi
  printf '%s' "$model" >"$AI_INDEXED_MARK"
  grep -i 'index' "$LOG_DIR/catalog-index.log" | tail -n 1 | sed 's/^.* : /    /' || true

  info "Calentando los modelos"
  if ! ai_compose exec -T litellm python - <scripts/lib/warm_up.py; then
    warn "el modelo no responde dentro de los tiempos del backend.
       Revisa: docker compose -p $AI_PROJECT logs litellm"
    return 0
  fi
  AI_MODEL_STATUS="listo"
}

ai_containers() {
  docker ps --all --quiet --filter "label=com.docker.compose.project=$AI_PROJECT"
}

# ai_down [--volumes]. Sin --volumes conserva los modelos y el catálogo.
ai_down() {
  local containers volumes
  containers="$(ai_containers)"
  if [ -n "$containers" ]; then
    info "Deteniendo la IA en Docker"
    if [ -f "$AI_ENV_FILE" ]; then
      ai_compose down --remove-orphans >>"$LOG_DIR/ai.log" 2>&1 || die "no se pudo detener la IA. Registro: $LOG_DIR/ai.log"
    else
      # Sin el archivo de entorno Compose no puede leer la definición: se borra por la etiqueta del proyecto.
      # shellcheck disable=SC2086
      docker rm --force $containers >>"$LOG_DIR/ai.log" 2>&1 || die "no se pudo detener la IA"
      docker network rm "${AI_PROJECT}_default" >>"$LOG_DIR/ai.log" 2>&1 || true
    fi
  fi
  if [ "${1:-}" = "--volumes" ]; then
    volumes="$(docker volume ls --quiet --filter "label=com.docker.compose.project=$AI_PROJECT")"
    if [ -n "$volumes" ]; then
      info "Borrando el catálogo"
      # shellcheck disable=SC2086
      docker volume rm $volumes >>"$LOG_DIR/ai.log" 2>&1 || die "no se pudieron borrar los volúmenes de la IA"
    fi
  fi
}

# Los pods deben alcanzar la pasarela y el catálogo por la red de kind.
ai_check_from_api() {
  local target attempt reached
  for target in "quipux-litellm 4000" "quipux-catalog-db 5432"; do
    reached="false"
    for attempt in $(seq 1 20); do
      # shellcheck disable=SC2086
      if kc -n "$APP_NAMESPACE" exec deployment/api -- nc -z -w 3 $target >/dev/null 2>&1; then
        reached="true"
        break
      fi
      sleep 3
    done
    [ "$reached" = "true" ] || die "el pod api no llega a ${target/ /:} (intentos: $attempt)"
  done
  info "La API llega a la IA desde el clúster"
}
