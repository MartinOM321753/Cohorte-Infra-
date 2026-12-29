#!/usr/bin/env bash
# Clona la base de datos de PRODUCCION sobre la de STAGING, en el mismo servidor.
#
# Los dos ambientes corren en este host como contenedores distintos
# (cohorte-database y cohorte-staging-database), cada uno en su propia red y con
# su propio volumen. Esto hace un dump del primero y lo restaura en el segundo
# sin tocar nada de produccion mas que una lectura consistente.
#
# Igual que backup-db.sh, no depende de ningun .env del workspace: lee
# MYSQL_ROOT_PASSWORD de dentro de cada contenedor, asi que las contrasenas
# distintas de prod y staging no importan.
#
# Uso:
#     ./scripts/clone-prod-to-staging.sh              # pide confirmacion
#     ./scripts/clone-prod-to-staging.sh --yes        # sin preguntar (cron/CI)
#     ./scripts/clone-prod-to-staging.sh --keep-dump  # conserva el .sql.gz
#
# ADVERTENCIA: borra por completo la base de staging y la reemplaza con los
# datos reales de produccion (incluidos correos de usuarios reales). Antes de
# correrlo, revisa las notas al final del README sobre MAIL_ENABLED y MinIO.

set -euo pipefail

SRC_CONTAINER="${SRC_CONTAINER:-cohorte-database}"
DST_CONTAINER="${DST_CONTAINER:-cohorte-staging-database}"
DST_BACKEND="${DST_BACKEND:-cohorte-staging-backend}"
DB_NAME="${DB_NAME:-cohorte}"
# Respaldo de seguridad de staging antes de sobreescribirla, por si la copia
# salio mal y hacia falta algo que ya solo estaba ahi.
SAFETY_DIR="${SAFETY_DIR:-${HOME}/backups/cohorte-staging}"
# Directorio del dump intermedio. Si no se pasa uno, se crea temporal y se
# borra al salir (OWN_WORK_DIR marca que es nuestro para no borrar el del
# usuario si lo paso por variable de entorno).
if [ -n "${WORK_DIR:-}" ]; then OWN_WORK_DIR=0; else WORK_DIR="$(mktemp -d)"; OWN_WORK_DIR=1; fi

ASSUME_YES=0
KEEP_DUMP=0
for arg in "$@"; do
    case "$arg" in
        --yes|-y)    ASSUME_YES=1 ;;
        --keep-dump) KEEP_DUMP=1 ;;
        *) echo "Argumento desconocido: $arg" >&2; exit 2 ;;
    esac
done

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "[$(timestamp)] [clone-prod-to-staging] $*"; }
die() { log "ERROR: $*"; exit 1; }

running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }

# ── Preflight ─────────────────────────────────────────────────────────────────
# Se verifica TODO antes de tocar staging: no tiene sentido tirar su base y
# descubrir despues que el contenedor de produccion no estaba arriba.
[ "$SRC_CONTAINER" != "$DST_CONTAINER" ] || die "origen y destino son el mismo contenedor ($SRC_CONTAINER)."
running "$SRC_CONTAINER" || die "el contenedor de origen '$SRC_CONTAINER' no esta corriendo."
running "$DST_CONTAINER" || die "el contenedor de destino '$DST_CONTAINER' no esta corriendo."

if [ "$ASSUME_YES" != "1" ]; then
    echo
    echo "  Vas a REEMPLAZAR la base '$DB_NAME' de $DST_CONTAINER (staging)"
    echo "  con una copia de la de $SRC_CONTAINER (PRODUCCION)."
    echo "  Todo lo que haya hoy en staging se pierde."
    echo
    read -r -p "  Escribe 'si' para continuar: " answer
    [ "$answer" = "si" ] || { log "Cancelado por el usuario."; exit 0; }
fi

mkdir -p "$SAFETY_DIR" "$WORK_DIR"
STAMP="$(date +%Y-%m-%d_%H%M%S)"
SAFETY_PATH="$SAFETY_DIR/staging_pre-clone_${STAMP}.sql.gz"
DUMP_PATH="$WORK_DIR/prod_${STAMP}.sql.gz"

cleanup() {
    if [ "$KEEP_DUMP" = "1" ]; then
        log "Dump de produccion conservado en: $DUMP_PATH"
    else
        rm -f "$DUMP_PATH"
        [ "$OWN_WORK_DIR" = "1" ] && rmdir "$WORK_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# mysqldump/mysql se ejecutan DENTRO del contenedor, donde si existe
# $MYSQL_ROOT_PASSWORD. Por eso va escapado: lo expande ese shell, no este.
DUMP_FLAGS="--single-transaction --no-tablespaces --routines --triggers --events --set-gtid-purged=OFF"

# ── 1. Respaldo de seguridad de staging ───────────────────────────────────────
log "Respaldando la base actual de staging antes de sobreescribirla..."
if docker exec "$DST_CONTAINER" sh -c \
      "exec mysqldump -u root -p\"\$MYSQL_ROOT_PASSWORD\" $DUMP_FLAGS $DB_NAME" \
      2>/dev/null | gzip > "$SAFETY_PATH" && [ -s "$SAFETY_PATH" ]; then
    log "Respaldo de staging: $SAFETY_PATH ($(du -h "$SAFETY_PATH" | cut -f1))"
else
    # Puede fallar legitimamente si staging esta recien levantada y la base aun
    # no existe. No es motivo para abortar la clonacion.
    rm -f "$SAFETY_PATH"
    log "ADVERTENCIA: no se pudo respaldar staging (base vacia o inexistente). Se continua."
fi

# ── 2. Dump de produccion ─────────────────────────────────────────────────────
# --single-transaction: lectura consistente sin bloquear escrituras. Produccion
# sigue atendiendo trafico normal durante el dump.
log "Generando dump consistente de produccion ($SRC_CONTAINER)..."
if ! docker exec "$SRC_CONTAINER" sh -c \
      "exec mysqldump -u root -p\"\$MYSQL_ROOT_PASSWORD\" $DUMP_FLAGS $DB_NAME" \
      | gzip > "$DUMP_PATH"; then
    die "mysqldump de produccion fallo. Staging quedo intacta."
fi
[ -s "$DUMP_PATH" ] || die "el dump de produccion quedo vacio. Staging quedo intacta."
log "Dump de produccion: $(du -h "$DUMP_PATH" | cut -f1)"

# ── 3. Bajar el backend de staging ────────────────────────────────────────────
# Spring tiene su pool de conexiones abierto y puede escribir en medio de la
# restauracion. Se detiene mientras se reemplaza la base y se vuelve a levantar
# al final para que arranque leyendo ya los datos nuevos.
BACKEND_WAS_UP=0
if running "$DST_BACKEND"; then
    BACKEND_WAS_UP=1
    log "Deteniendo $DST_BACKEND..."
    docker stop "$DST_BACKEND" >/dev/null
else
    log "$DST_BACKEND no estaba corriendo — nada que detener."
fi

restore_backend() {
    if [ "$BACKEND_WAS_UP" = "1" ]; then
        log "Levantando $DST_BACKEND de nuevo..."
        docker start "$DST_BACKEND" >/dev/null || log "ADVERTENCIA: no se pudo levantar $DST_BACKEND; hazlo a mano."
    fi
}

# ── 4. Recrear la base de staging y restaurar ─────────────────────────────────
# DROP + CREATE y no solo el dump: mysqldump trae DROP TABLE de las tablas que
# incluye, pero no borra tablas que existan en staging y ya no en produccion.
# Recrear el schema garantiza una copia identica, sin residuos de pruebas.
log "Recreando la base '$DB_NAME' en staging..."
if ! docker exec "$DST_CONTAINER" sh -c \
      "exec mysql -u root -p\"\$MYSQL_ROOT_PASSWORD\" -e \
       'DROP DATABASE IF EXISTS \`$DB_NAME\`; CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;'"; then
    restore_backend
    die "no se pudo recrear la base en staging."
fi

log "Restaurando el dump de produccion en staging..."
if ! gunzip -c "$DUMP_PATH" | docker exec -i "$DST_CONTAINER" sh -c \
      "exec mysql -u root -p\"\$MYSQL_ROOT_PASSWORD\" $DB_NAME"; then
    restore_backend
    die "la restauracion fallo. Staging quedo a medias: restaura su respaldo con
      gunzip -c $SAFETY_PATH | docker exec -i $DST_CONTAINER sh -c 'exec mysql -u root -p\"\$MYSQL_ROOT_PASSWORD\" $DB_NAME'"
fi

# ── 5. Verificacion ───────────────────────────────────────────────────────────
count_tables() {
    docker exec "$1" sh -c \
      "exec mysql -u root -p\"\$MYSQL_ROOT_PASSWORD\" -N -B -e \
       'SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=\"$DB_NAME\";'" 2>/dev/null
}
SRC_TABLES="$(count_tables "$SRC_CONTAINER" || echo '?')"
DST_TABLES="$(count_tables "$DST_CONTAINER" || echo '?')"
log "Tablas -- produccion: $SRC_TABLES | staging: $DST_TABLES"
[ "$SRC_TABLES" = "$DST_TABLES" ] || log "ADVERTENCIA: el conteo de tablas no coincide. Revisa el log de arriba."

restore_backend

log "Clonacion completa. Respaldo previo de staging en: ${SAFETY_PATH}"
log "Recuerda: staging ahora tiene datos reales. Los archivos de MinIO NO se copiaron."
