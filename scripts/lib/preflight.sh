# shellcheck shell=bash
# Requisitos que se comprueban antes de crear nada.

MIN_TERRAFORM="1.9"
MIN_COMPOSE="2.24"

# version_at_least <actual> <mínima>, comparando mayor y menor.
version_at_least() {
  local major minor min_major min_minor
  IFS=. read -r major minor _ <<<"${1#v}"
  IFS=. read -r min_major min_minor _ <<<"$2"
  [ "$major" -gt "$min_major" ] || { [ "$major" -eq "$min_major" ] && [ "${minor%%[!0-9]*}" -ge "$min_minor" ]; }
}

preflight_tools() {
  local tool missing="" version
  for tool in git docker terraform kind kubectl curl; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  [ -z "$missing" ] || die "faltan herramientas:$missing. Instálalas y abre una terminal nueva (ver README)"

  version="$(terraform version 2>/dev/null | tr -d '\r' | awk 'NR == 1 { print $2 }')"
  version_at_least "$version" "$MIN_TERRAFORM" || die "se necesita Terraform $MIN_TERRAFORM o posterior (hay $version)"

  docker info >/dev/null 2>&1 || die "Docker no responde. Arranca Docker y vuelve a intentarlo"

  version="$(docker compose version --short 2>/dev/null | tr -d '\r')" ||
    die "falta Docker Compose $MIN_COMPOSE o posterior"
  version_at_least "$version" "$MIN_COMPOSE" ||
    die "se necesita Docker Compose $MIN_COMPOSE o posterior (hay $version)"
}

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1
}

# preflight_port <puerto> <contenedor> <puerto interno> <variable>. Vale que ya lo publique el propio entorno.
preflight_port() {
  local port="$1" container="$2" internal_port="$3" variable="$4" published
  published="$(docker port "$container" "$internal_port/tcp" 2>/dev/null | tr -d '\r' || true)"
  [ "$published" = "127.0.0.1:$port" ] && return 0
  if port_in_use "$port"; then
    die "el puerto $port está ocupado. Libéralo o cambia $variable en terraform/local.tfvars"
  fi
}
