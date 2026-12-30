# shellcheck shell=bash
# Esperas sobre la aplicación desplegada y comprobación de extremo a extremo.

WAIT_TIMEOUT="300s"

# app_wait_http <url> [opciones de curl]
app_wait_http() {
  local url="$1" attempt
  shift
  for attempt in $(seq 1 60); do
    curl --fail --silent --output /dev/null --max-time 5 "$@" "$url" && return 0
    sleep 2
  done
  die "no hay respuesta en $url (intentos: $attempt)"
}

# Comprueba que Redis responde a PING por el puerto publicado en el equipo.
app_wait_redis() {
  local port="$1" attempt reply
  for attempt in $(seq 1 30); do
    reply="$(
      exec 2>/dev/null 3<>"/dev/tcp/127.0.0.1/$port" || exit 0
      printf 'PING\r\n' >&3
      read -r -t 5 line <&3 && printf '%s' "$line"
    )" || true
    case "$reply" in
      +PONG*) return 0 ;;
    esac
    sleep 2
  done
  die "Redis no responde en 127.0.0.1:$port (intentos: $attempt)"
}

app_wait_deployments() {
  local deployment
  for deployment in redis kafka api web; do
    kc -n "$APP_NAMESPACE" rollout status "deployment/$deployment" --timeout="$WAIT_TIMEOUT" \
      >>"$LOG_DIR/rollout.log" 2>&1 ||
      die "el despliegue '$deployment' no está listo. Revisa:
       kubectl --kubeconfig $KUBECONFIG_FILE -n $APP_NAMESPACE describe deployment/$deployment
       kubectl --kubeconfig $KUBECONFIG_FILE -n $APP_NAMESPACE logs deployment/$deployment"
    info "Listo: $deployment"
  done
}

# app_wait_argocd: Argo CD despliega main; se espera a que lo sincronice y quede sano.
app_wait_argocd() {
  local check
  info "Esperando a que Argo CD sincronice la rama main"
  for check in '{.status.sync.status}=Synced' '{.status.health.status}=Healthy'; do
    kc -n argocd wait "--for=jsonpath=$check" application/quipux-playlist --timeout="$WAIT_TIMEOUT" \
      >>"$LOG_DIR/argocd.log" 2>&1 ||
      die "Argo CD no llegó a ${check#*=}. Revisa:
       kubectl --kubeconfig $KUBECONFIG_FILE -n argocd describe application quipux-playlist"
  done
  info "Argo CD: Synced y Healthy"
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Primer valor de texto de una clave en un JSON.
json_string() {
  sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p"
}

# app_login <url base de la API> <contraseña de admin>: escribe el token, o nada si falla.
app_login() {
  printf '{"username":"admin","password":"%s"}' "$(json_escape "$2")" |
    curl --silent --max-time 15 -X POST "$1/auth/login" -H 'Content-Type: application/json' --data-binary @- |
    json_string accessToken
}

SEED_FILE="scripts/seed/playlists.jsonl"

# seed_playlists <url base de la API> <contraseña de admin>
# Un fallo solo avisa: el entorno ya está listo sin las listas.
seed_playlists() {
  local base="$1" token list status created=0 existing=0 failed=0

  info "Creando las listas de prueba"
  token="$(app_login "$base" "$2")" || true
  if [ -z "$token" ]; then
    warn "no se crearon las listas de prueba: el inicio de sesión como admin falló"
    return 0
  fi

  while IFS= read -r list || [ -n "$list" ]; do
    list="${list%$'\r'}"
    [ -n "$list" ] || continue
    status="$(printf '%s' "$list" |
      curl --silent --output /dev/null --write-out '%{http_code}' --max-time 15 -X POST "$base/lists" \
        -H "Authorization: Bearer $token" -H 'Content-Type: application/json' --data-binary @-)" || true
    case "$status" in
      201) created=$((created + 1)) ;;
      409) existing=$((existing + 1)) ;;
      *) failed=$((failed + 1)) ;;
    esac
  done <"$SEED_FILE"

  info "Listas de prueba: $created creadas, $existing ya existían"
  [ "$failed" -eq 0 ] || warn "$failed listas de prueba no se pudieron crear"
}

SMOKE_LIST_URL=""
SMOKE_AUTH=""

smoke_cleanup() {
  [ -n "$SMOKE_LIST_URL" ] || return 0
  curl --silent --output /dev/null --max-time 15 -X DELETE -H "$SMOKE_AUTH" "$SMOKE_LIST_URL" || true
  SMOKE_LIST_URL=""
}

# smoke_run <url base de la API a través de la web> <contraseña de admin> <ai_enabled>
smoke_run() {
  local base="$1" password="$2" ai="$3" token name body status origin

  token="$(app_login "$base" "$password")" || true
  [ -n "$token" ] || die "el inicio de sesión como admin falló en $base/auth/login"
  info "Inicio de sesión correcto"
  SMOKE_AUTH="Authorization: Bearer $token"

  # Nombre y canción distintos en cada ejecución: las recomendaciones se guardan en caché según las canciones.
  name="smoke-$(date +%s)-$$"
  body="{\"nombre\":\"$name\",\"descripcion\":\"Comprobacion automatica\",\"canciones\":["
  body="$body{\"titulo\":\"Prueba $name\",\"artista\":\"Artista\",\"album\":\"Album\",\"anno\":\"1999\",\"genero\":\"rock\"},"
  body="$body{\"titulo\":\"Bohemian Rhapsody\",\"artista\":\"Queen\",\"album\":\"A Night at the Opera\",\"anno\":\"1975\",\"genero\":\"rock\"}]}"

  trap smoke_cleanup EXIT
  status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 15 -X POST "$base/lists" \
    -H "$SMOKE_AUTH" -H 'Content-Type: application/json' --data-binary "$body")" || true
  [ "$status" = "201" ] || die "crear la lista temporal respondió $status (se esperaba 201)"
  SMOKE_LIST_URL="$base/lists/$name"
  info "Lista temporal creada"

  status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 15 -H "$SMOKE_AUTH" \
    "$SMOKE_LIST_URL")" || true
  [ "$status" = "200" ] || die "consultar la lista temporal respondió $status (se esperaba 200)"

  origin="$(curl --silent --max-time 90 -H "$SMOKE_AUTH" "$SMOKE_LIST_URL/recommendations" |
    json_string origen)" || true
  case "$ai:$origin" in
    true:IA | true:SIMILITUD | false:RESPALDO) info "Recomendaciones correctas (origen: $origin)" ;;
    true:*) die "con la IA activa se esperaba origen IA o SIMILITUD y llegó '${origin:-sin respuesta}'" ;;
    *) die "sin IA se esperaba origen RESPALDO y llegó '${origin:-sin respuesta}'" ;;
  esac

  smoke_cleanup
  info "Lista temporal borrada. Todo correcto"
}
