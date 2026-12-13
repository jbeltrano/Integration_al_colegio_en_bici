#!/usr/bin/env bash
# Arranque completo del stack ACB en Linux/macOS (equivalente a Start-ACB.ps1).
set -euo pipefail
umask 077

reset=0
rebuild=0
skip_seed=0
tunnel=0
stop=0
prepare_only=0
tls_override=''

usage() {
  cat <<'EOF'
Uso: ./Start-ACB.sh [opciones]

  --reset          Borra contenedores y volumenes antes de arrancar (destructivo).
  --rebuild        Reconstruye las imagenes antes de arrancar.
  --skip-seed      No carga los datos demo.
  --tunnel         Levanta los tuneles de Cloudflare de la app y del web admin.
  --stop           Detiene los cinco stacks sin borrar datos.
  --prepare-only   Prepara .env, secretos y certificados; no arranca contenedores.
  --tls-dir RUTA   Usa otro directorio para los certificados.
  -h, --help       Muestra esta ayuda.
EOF
}

while (($#)); do
  case "$1" in
    --reset) reset=1; shift ;;
    --rebuild) rebuild=1; shift ;;
    --skip-seed) skip_seed=1; shift ;;
    --tunnel) tunnel=1; shift ;;
    --stop) stop=1; shift ;;
    --prepare-only) prepare_only=1; shift ;;
    --tls-dir)
      (($# >= 2)) || { printf 'Falta la ruta tras --tls-dir.\n' >&2; exit 1; }
      tls_override="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Opcion desconocida: %s\n\n' "$1" >&2; usage >&2; exit 1 ;;
  esac
done

root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repos=(adminACB geolocaACB gatewayACB webadminACB presentationACB)

case "${OSTYPE:-}" in
  msys*|cygwin*)
    printf 'Este script es para Linux/macOS. En Windows usa: .\\Start-ACB.ps1\n' >&2
    exit 1
    ;;
esac

fail() { printf 'ACB: %s\n' "$*" >&2; exit 1; }
info() { printf '    %s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
ok() { printf '    OK  %s\n' "$*"; }

compose_for() {
  if [[ "$1" == webadminACB ]]; then printf 'compose.yaml'; else printf 'docker-compose.yml'; fi
}

compose_run() {
  local repo="$1"; shift
  local compose; compose="$(compose_for "$repo")"
  (cd "$root/$repo" && docker compose -f "$compose" "$@")
}

compose_capture() {
  local repo="$1"; shift
  local compose; compose="$(compose_for "$repo")"
  (cd "$root/$repo" && docker compose -f "$compose" "$@" 2>/dev/null)
}

show_admin_bootstrap_diagnostics() {
  printf '\nEstado de adminACB:\n' >&2
  compose_run adminACB ps -a || true
  printf '\nLogs del bootstrap MySQL (ultimas lineas):\n' >&2
  compose_run adminACB logs --tail 120 acb_mysql_replication_bootstrap || true
}

random_urlsafe() {
  openssl rand -base64 "$1" | tr '+/' '-_' | tr -d '=\n'
}

get_env() {
  local path="$1" name="$2" line value result='' seen=0
  [[ -f "$path" ]] || { printf ''; return; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == "$name="* ]] || continue
    value="${line#*=}"; value="${value%$'\r'}"
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then value="${value:1:${#value}-2}"; fi
    if ((seen)) && [[ "$value" != "$result" ]]; then fail "Valores duplicados distintos de $name en $path"; fi
    result="$value"; seen=1
  done < "$path"
  printf '%s' "$result"
}

put_env() {
  local path="$1" name="$2" value="$3" line found=0 tmp count
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || fail "Valor invalido de $name"
  if [[ -f "$path" && "$(get_env "$path" "$name")" == "$value" ]]; then
    count="$(grep -c "^$name=" "$path" || true)"
    [[ "$count" != 1 ]] || return 0
  fi
  tmp="$(mktemp "${path}.XXXXXX")"
  if [[ -f "$path" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "$name="* ]]; then
        if ((!found)); then printf '%s=%s\n' "$name" "$value" >> "$tmp"; found=1; fi
      else printf '%s\n' "$line" >> "$tmp"; fi
    done < "$path"
  fi
  if ((!found)); then printf '%s=%s\n' "$name" "$value" >> "$tmp"; fi
  mv "$tmp" "$path"; chmod 600 "$path"
}

url_decode() {
  local input="$1" out='' head hex
  while [[ -n "$input" ]]; do
    head="${input:0:1}"; input="${input:1}"
    if [[ "$head" == '%' ]]; then
      [[ "$input" =~ ^[[:xdigit:]]{2} ]] || fail 'Contrasena URL de truststore mal codificada.'
      hex="${input:0:2}"; input="${input:2}"
      printf -v head '%b' "\\x$hex"
    fi
    out+="$head"
  done
  printf '%s' "$out"
}

wait_http() {
  local url="$1" label="$2" timeout="$3" start=$SECONDS attempt=0 status code status_num
  while ((SECONDS - start < timeout)); do
    ((attempt++))
    status="$(curl --silent --max-time 10 --cacert "$tls/ca.crt" --output /dev/null --write-out '%{http_code}' "$url" 2>/dev/null)" && code=0 || code=$?
    if ((code == 60)); then fail "Certificado HTTPS rechazado en $url"; fi
    status_num=$((10#${status:-0}))
    if ((code == 0 && status_num >= 200 && status_num < 500)); then
      ok "$label responde ($status_num)"
      return 0
    fi
    if ((attempt % 10 == 0)); then info "Esperando $label... ($((SECONDS - start))s)"; fi
    sleep 3
  done
  fail "Timeout esperando $label ($url)."
}

wait_repo() {
  local repo="$1" expected service line state health ps_output all_ready _service
  local start=$SECONDS attempt=0 init_id init_info init_status init_code
  expected="$(compose_capture "$repo" config --services | grep -E '^[A-Za-z0-9][A-Za-z0-9._-]*$' || true)"
  [[ -n "$expected" ]] || fail "No se pudieron listar los servicios de $repo."

  while :; do
    ((attempt++))
    all_ready=1
    ps_output="$(compose_capture "$repo" ps -a --format '{{.Service}}|{{.State}}|{{.Health}}' || true)"
    while IFS= read -r service; do
      [[ -n "$service" ]] || continue
      line="$(printf '%s\n' "$ps_output" | awk -F'|' -v s="$service" '$1 == s { print; exit }')"
      if [[ -z "$line" ]]; then all_ready=0; break; fi
      IFS='|' read -r _service state health <<< "$line"
      if [[ "$service" == acb_mongo_replica_set_init || "$service" == acb_mysql_replication_bootstrap ]]; then
        init_id="$(compose_capture "$repo" ps -a -q "$service" || true)"
        if [[ -z "$init_id" ]]; then all_ready=0; break; fi
        init_status=''; init_code=''
        init_info="$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$init_id" 2>/dev/null || true)"
        read -r init_status init_code <<< "$init_info" || true
        if [[ "$init_status" == exited ]]; then
          if [[ "${init_code:-1}" != 0 ]]; then
            fail "$service fallo con codigo ${init_code:-desconocido}. Revisa: docker compose -f $repo/$(compose_for "$repo") logs $service"
          fi
          continue
        fi
        all_ready=0; break
      fi
      if [[ "$state" != running ]]; then all_ready=0; break; fi
      if [[ -n "$health" && "$health" != healthy ]]; then all_ready=0; break; fi
    done <<< "$expected"

    if ((all_ready)); then ok "$repo arriba"; return 0; fi
    if ((SECONDS - start > 900)); then
      fail "Timeout esperando los contenedores de $repo. Revisa: docker compose -f $repo/$(compose_for "$repo") ps -a"
    fi
    if ((attempt % 10 == 0)); then info "  esperando $repo... ($((SECONDS - start))s)"; fi
    sleep 3
  done
}

# --- Docker ---
step 'Comprobando Docker'
command -v docker >/dev/null 2>&1 || fail 'Docker no esta instalado.'
if ! docker info >/dev/null 2>&1; then
  fail 'Docker no responde. Inicia el motor de Docker y vuelve a ejecutar el script.'
fi
ok 'Docker disponible'

if ((stop)); then
  step 'Deteniendo contenedores (los datos se conservan)'
  for ((i=${#repos[@]}-1; i>=0; i--)); do
    repo="${repos[$i]}"
    info "$repo"
    if ! compose_run "$repo" --profile tunnel down --remove-orphans; then
      printf 'Aviso: no se pudo detener %s por completo.\n' "$repo" >&2
    fi
  done
  printf '\nStacks detenidos. Los datos se conservaron.\n'
  exit 0
fi

# --- .env ---
for repo in "${repos[@]}"; do
  [[ -d "$root/$repo" ]] || fail "Falta la carpeta $repo en $root."
  env_path="$root/$repo/.env"
  if [[ ! -f "$env_path" ]]; then
    if [[ -f "$root/$repo/.env.example" ]]; then
      cp -- "$root/$repo/.env.example" "$env_path"
      info "Creado $repo/.env desde .env.example"
    else
      printf '# ACB local environment\n' > "$env_path"
    fi
  fi
done

# --- Secretos compartidos ---
command -v openssl >/dev/null 2>&1 || fail 'OpenSSL no esta instalado.'
for spec in SESSION_SIGNING_SECRET:48 SESSION_ENCRYPTION_KEY:32; do
  name="${spec%%:*}"; count="${spec##*:}"
  value="$(get_env "$root/webadminACB/.env" "$name")"
  if [[ -z "$value" ]]; then
    value="$(random_urlsafe "$count")"
    put_env "$root/webadminACB/.env" "$name" "$value"
    info "Generado $name en webadminACB/.env"
  fi
  [[ -z "${!name:-}" || "${!name}" == "$value" ]] || fail "$name del proceso contradice webadminACB/.env."
  export "$name=$value"
done

# --- .env del BFF (desarrollo local) ---
bff_env="$root/webadminACB/apps/bff/.env"
if [[ -d "$root/webadminACB/apps/bff" ]]; then
  if [[ ! -f "$bff_env" ]]; then
    if [[ -f "$root/webadminACB/apps/bff/.env.example" ]]; then
      cp -- "$root/webadminACB/apps/bff/.env.example" "$bff_env"
      put_env "$bff_env" AUTH_BASE_URL 'https://localhost:5062'
      put_env "$bff_env" ADMIN_USERS_BASE_URL 'https://localhost:5062'
      put_env "$bff_env" GEO_BASE_URL 'https://localhost:5062'
      put_env "$bff_env" REDIS_URL 'rediss://localhost:6380'
      info 'Creado webadminACB/apps/bff/.env desde .env.example'
    else
      printf 'Aviso: no se encontro webadminACB/apps/bff/.env.example; se omite su .env.\n' >&2
    fi
  fi
  if [[ -f "$bff_env" ]]; then
    for name in SESSION_SIGNING_SECRET SESSION_ENCRYPTION_KEY SESSION_TTL_SECONDS UPSTREAM_TIMEOUT_MS; do
      value="$(get_env "$root/webadminACB/.env" "$name")"
      [[ -n "$value" ]] || continue
      if [[ "$(get_env "$bff_env" "$name")" != "$value" ]]; then
        put_env "$bff_env" "$name" "$value"
        info "Sincronizado $name en webadminACB/apps/bff/.env"
      fi
    done
    chmod 600 "$bff_env"
  fi
else
  printf 'Aviso: no se encontro webadminACB/apps/bff; se omite su .env.\n' >&2
fi

gateway_token="$(get_env "$root/gatewayACB/.env" GPS_INTERNAL_TOKEN)"
gps_token="$(get_env "$root/geolocaACB/.env" GPS_GATEWAY_INTERNAL_TOKEN)"
[[ -z "$gateway_token" || -z "$gps_token" || "$gateway_token" == "$gps_token" ]] || \
  fail 'GPS_INTERNAL_TOKEN de gatewayACB y GPS_GATEWAY_INTERNAL_TOKEN de geolocaACB no coinciden.'
token="${gateway_token:-${gps_token:-}}"; [[ -n "$token" ]] || token="$(random_urlsafe 32)"
put_env "$root/gatewayACB/.env" GPS_INTERNAL_TOKEN "$token"
put_env "$root/geolocaACB/.env" GPS_GATEWAY_INTERNAL_TOKEN "$token"

if [[ -z "$(get_env "$root/geolocaACB/.env" GPS_CONTROL_CREDENTIAL_KEY)" ]]; then
  put_env "$root/geolocaACB/.env" GPS_CONTROL_CREDENTIAL_KEY "$(random_urlsafe 32)"
  info 'Generado GPS_CONTROL_CREDENTIAL_KEY en geolocaACB/.env'
fi
[[ "$(get_env "$root/geolocaACB/.env" GPS_CONTROL_CREDENTIAL_KEY)" != "$token" ]] || \
  fail 'GPS_CONTROL_CREDENTIAL_KEY debe ser distinto del token interno de Gateway.'
put_env "$root/geolocaACB/.env" GPS_GATEWAY_BASE_URL 'https://api-gateway:5062'

java_jwt="$(sed -n 's/^[[:space:]]*- ACB_JWT_SECRET=\([^[:space:]#]*\).*/\1/p' "$root/adminACB/docker-compose.yml" | sort -u)"
if [[ -n "$java_jwt" && "$java_jwt" != *$'\n'* ]]; then
  gateway_jwt="$(get_env "$root/gatewayACB/.env" ACB_JWT_SECRET)"
  if [[ -z "$gateway_jwt" ]]; then
    put_env "$root/gatewayACB/.env" ACB_JWT_SECRET "$java_jwt"
    info 'Sincronizado ACB_JWT_SECRET con adminACB'
  elif [[ "$gateway_jwt" != "$java_jwt" ]]; then
    fail 'ACB_JWT_SECRET de gatewayACB no coincide con el valor de adminACB.'
  fi
fi

# --- Directorio TLS ---
declared_count=0
declared_value=''
for repo in "${repos[@]}"; do
  value="$(get_env "$root/$repo/.env" ACB_TLS_DIR)"
  [[ -n "$value" ]] || continue
  if ((declared_count == 0)); then
    declared_value="$value"; declared_count=1
  elif [[ "$value" != "$declared_value" ]]; then
    declared_count=2; break
  fi
done

if [[ -n "$tls_override" ]]; then tls="$tls_override"
elif [[ -n "${ACB_TLS_DIR:-}" ]]; then tls="$ACB_TLS_DIR"
elif ((declared_count == 1)); then tls="$declared_value"
elif ((declared_count > 1)); then
  fail 'Los .env usan directorios TLS distintos. Ejecuta con --tls-dir <ruta>.'
else tls="${XDG_DATA_HOME:-$HOME/.local/share}/ACB/tls-dev"; fi

mkdir -p "$tls"
tls="$(CDPATH= cd -- "$tls" && pwd -P)"
case "$tls" in "$root"|"$root"/*) fail 'ACB_TLS_DIR debe estar fuera de la carpeta del proyecto.' ;; esac
chmod 700 "$tls" 2>/dev/null || true
for repo in "${repos[@]}"; do put_env "$root/$repo/.env" ACB_TLS_DIR "$tls"; done
export ACB_TLS_DIR="$tls"
ok "Directorio TLS: $tls"

# --- Contrasena del truststore ---
password_file="$tls/.truststore-password"
truststore="$tls/truststore.p12"
stored=''; [[ ! -f "$password_file" ]] || stored="$(cat "$password_file")"
configured="$(get_env "$root/adminACB/.env" ACB_TLS_TRUSTSTORE_PASSWORD_URL)"
decoded=''; [[ -z "$configured" ]] || decoded="$(url_decode "$configured")"
process_decoded=''; [[ -z "${ACB_TLS_TRUSTSTORE_PASSWORD_URL:-}" ]] || process_decoded="$(url_decode "$ACB_TLS_TRUSTSTORE_PASSWORD_URL")"

for candidate in "$stored" "$decoded" "$process_decoded" "${ACB_TLS_TRUSTSTORE_PASSWORD:-}"; do
  for other in "$stored" "$decoded" "$process_decoded" "${ACB_TLS_TRUSTSTORE_PASSWORD:-}"; do
    [[ -z "$candidate" || -z "$other" || "$candidate" == "$other" ]] || \
      fail 'Hay contrasenas del truststore distintas en .truststore-password, adminACB/.env o el entorno.'
  done
done

if [[ -n "$stored" ]]; then password="$stored"
elif [[ -n "$decoded" ]]; then password="$decoded"
elif [[ -n "$process_decoded" ]]; then password="$process_decoded"
elif [[ -n "${ACB_TLS_TRUSTSTORE_PASSWORD:-}" ]]; then password="$ACB_TLS_TRUSTSTORE_PASSWORD"
elif [[ -f "$truststore" ]]; then
  fail "Existe $truststore pero falta su contrasena (.truststore-password)."
else password="$(random_urlsafe 32)"; fi
[[ "${#password}" -ge 12 ]] || fail 'La contrasena del truststore debe tener al menos 12 caracteres.'

if [[ ! -f "$password_file" ]]; then
  printf '%s\n' "$password" > "$password_file"
  chmod 600 "$password_file"
fi
encoded=''
for ((i=0; i<${#password}; i++)); do
  char="${password:i:1}"
  if [[ "$char" =~ [a-zA-Z0-9_.~-] ]]; then encoded+="$char"
  else printf -v hex '%%%02X' "'$char"; encoded+="$hex"; fi
done
put_env "$root/adminACB/.env" ACB_TLS_TRUSTSTORE_PASSWORD_URL "$encoded"
[[ -z "${ACB_TLS_TRUSTSTORE_PASSWORD_URL:-}" || "$ACB_TLS_TRUSTSTORE_PASSWORD_URL" == "$encoded" ]] || \
  fail 'ACB_TLS_TRUSTSTORE_PASSWORD_URL del proceso contradice adminACB/.env.'
export ACB_TLS_TRUSTSTORE_PASSWORD_URL="$encoded"

for repo in "${repos[@]}"; do chmod 600 "$root/$repo/.env"; done

# --- Certificados ---
step 'Validando certificados TLS'
cert_script="$root/gatewayACB/scripts/new-acb-tls-dev-certificates.sh"
[[ -f "$cert_script" ]] || fail 'No se encontro gatewayACB/scripts/new-acb-tls-dev-certificates.sh.'
ACB_TLS_DIR="$tls" ACB_TLS_TRUSTSTORE_PASSWORD="$password" "$cert_script" --output-dir "$tls" || \
  fail 'Fallo la preparacion de certificados TLS.'

# --- Compose ---
for repo in "${repos[@]}"; do
  compose_run "$repo" config --quiet >/dev/null 2>&1 || fail "Compose invalido: $repo"
done
if ((prepare_only)); then
  printf '\nPreparacion TLS y cinco Compose: OK. Directorio: %s\n' "$tls"
  exit 0
fi

step 'Preparando red Docker'
if ! docker network inspect acb-net >/dev/null 2>&1; then
  info 'Creando red acb-net...'
  docker network create acb-net >/dev/null || fail 'No se pudo crear la red acb-net.'
fi

if ((reset)); then
  printf '\nATENCION: --reset elimina contenedores y volumenes de los 5 stacks.\n'
  step 'Deteniendo y borrando volumenes'
  for ((i=${#repos[@]}-1; i>=0; i--)); do
    repo="${repos[$i]}"
    info "$repo"
    if ! compose_run "$repo" --profile tunnel down --remove-orphans -v; then
      printf 'Aviso: no se pudo reiniciar limpio %s por completo.\n' "$repo" >&2
    fi
  done
fi

# --- Arranque ---
for repo in "${repos[@]}"; do
  needs_build=0
  if ((rebuild)); then
    needs_build=1
  else
    images="$(compose_capture "$repo" config --images 2>/dev/null || true)"
    images="$(printf '%s\n' "$images" | awk 'NF && $0 !~ /[[:space:]]/' | sort -u)"
    if [[ -z "$images" ]]; then
      needs_build=1
    else
      while IFS= read -r image; do
        [[ -n "$image" ]] || continue
        if ! docker image inspect "$image" >/dev/null 2>&1; then
          info "Imagen no encontrada: $image"
          needs_build=1
          break
        fi
      done <<< "$images"
    fi
  fi

  args=(up -d --remove-orphans --quiet-pull)
  if ((tunnel)) && [[ "$repo" == webadminACB || "$repo" == presentationACB ]]; then
    args=(--profile tunnel "${args[@]}")
  fi
  if ((needs_build)); then
    args+=(--build --quiet-build)
    step "$repo: compilando y levantando"
  else
    step "$repo: levantando"
  fi
  log_file="$(mktemp)"
  if ! compose_run "$repo" "${args[@]}" 2>&1 | tee "$log_file"; then
    if grep -qE 'already in use by container|Conflict\. The container name' "$log_file"; then
      info 'Detectado un contenedor huerfano con el mismo nombre; limpiando este stack sin borrar volumenes...'
      compose_run "$repo" --profile tunnel down --remove-orphans || true
      if ! compose_run "$repo" "${args[@]}"; then
        rm -f "$log_file"
        if [[ "$repo" == adminACB ]]; then show_admin_bootstrap_diagnostics; fi
        fail "No se pudo levantar $repo. Revisa el error anterior."
      fi
    else
      rm -f "$log_file"
      if [[ "$repo" == adminACB ]]; then show_admin_bootstrap_diagnostics; fi
      fail "No se pudo levantar $repo. Revisa el error anterior."
    fi
  fi
  rm -f "$log_file"
done

# --- Espera ---
step 'Esperando contenedores'
for repo in "${repos[@]}"; do
  info "$repo"
  wait_repo "$repo"
done

step 'Esperando endpoints HTTPS'
command -v curl >/dev/null 2>&1 || fail 'Se requiere curl para comprobar HTTPS.'
presentation_port="${HTTPS_PORT:-$(get_env "$root/presentationACB/.env" HTTPS_PORT)}"
presentation_port="${presentation_port:-8443}"
web_port="${WEB_PORT:-$(get_env "$root/webadminACB/.env" WEB_PORT)}"
web_port="${web_port:-8280}"

wait_http 'https://localhost:5062/api/v1/health' 'API Gateway' 600
wait_http 'https://localhost:8081/actuator/health' 'admin_operation' 300
wait_http 'https://localhost:8082/actuator/health' 'admin_routes' 300
wait_http 'https://localhost:8083/actuator/health' 'admin_users' 300
wait_http 'https://localhost:8084/actuator/health' 'auth' 300
wait_http "https://localhost:$presentation_port/" 'app de guias' 300
wait_http "https://localhost:$presentation_port/api/geo/routes" 'app de guias -> Gateway -> geoloca' 300
wait_http "https://localhost:$web_port/api/health" 'web admin' 300

# --- Seed ---
seed_status='omitidos'
if ((!skip_seed)); then
  step 'Cargando datos demo'
  if bash "$root/Seed-Demo.sh"; then
    seed_status='cargados'
    ok 'Datos demo cargados'
  else
    seed_status='fallaron'
    printf '\nERROR al cargar datos demo.\n' >&2
    printf 'El stack sigue arriba; reintenta con: bash Seed-Demo.sh\n' >&2
  fi
fi

# --- Resumen ---
printf '\nACB listo\n'
printf '  App guias:    https://localhost:%s\n' "$presentation_port"
printf '  Web admin:    https://localhost:%s\n' "$web_port"
printf '  API Gateway:  https://localhost:5062/api/v1/health\n'
printf '  Usuario demo: jbeltrano / guia2026\n'
printf '  CA local:     %s\n' "$tls/ca.crt"
printf '                (confiar manualmente en el navegador la primera vez)\n'
printf '  Datos demo:   %s\n\n' "$seed_status"
printf 'Detener:        ./Start-ACB.sh --stop\n'
printf 'Reiniciar:      ./Start-ACB.sh\n'
printf 'Borrar datos:   ./Start-ACB.sh --reset\n'
printf 'Recompilar:     ./Start-ACB.sh --rebuild\n'
printf 'Con tunnel:     ./Start-ACB.sh --tunnel\n\n'

[[ "$seed_status" != fallaron ]] || exit 1
