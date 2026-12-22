#!/usr/bin/env bash
# Actualiza SIGEC-IGSS. Se ejecuta EN EL SERVIDOR, con el usuario dueño de la app (no root).
#
#   bash desplegar.sh --revisar   Solo comprueba; no cambia la app ni la base de datos.
#   bash desplegar.sh             Respalda, actualiza, reinicia y verifica.
#
# Valores que se pueden cambiar, por ejemplo: APP_DIR=/otra/ruta bash desplegar.sh
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/var/www/sigec-igss}"
PM2_APP="${PM2_APP:-sigec-igss-api}"
RAMA="${RAMA:-main}"
RESPALDOS="${RESPALDOS:-$HOME/respaldos-sigec}"

paso()  { printf '\n==> %s\n' "$*"; }
morir() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

REVISAR=0
case "${1:-}" in
  '') ;;
  --revisar) REVISAR=1 ;;
  *) morir "Opción desconocida: $1 (use --revisar o ninguna)." ;;
esac

ANTERIOR=''
COPIA=''
LOCALES=()
CONSERVAR=()
SOLO_AQUI=()
PRIORIDAD_SERVIDOR=()
USADOS_SERVIDOR=()
MEZCLA=''
FASE=previa   # previa -> codigo -> publicado -> listo

esperar_api() {
  local i
  for ((i = 0; i < 45; i++)); do
    if curl -fs -m 3 "http://127.0.0.1:$PUERTO/api/health" 2>/dev/null | grep -q sigec-backend; then
      return 0
    fi
    sleep 2
  done
  return 1
}

al_salir() {
  local codigo=$?
  trap - EXIT
  set +e
  if [[ $FASE == codigo || $FASE == publicado ]]; then
    printf '\n==> Algo falló. Volviendo a la versión anterior (%s)\n' "${ANTERIOR:0:7}"
    cd "$APP_DIR" || exit 1
    git checkout -q -- backend/package-lock.json frontend/package-lock.json
    local f
    for f in "${LOCALES[@]}"; do
      if git cat-file -e "HEAD:$f" 2>/dev/null; then git checkout -q HEAD -- "$f"; fi
    done
    git reset -q --keep "$ANTERIOR" || echo "AVISO: no se pudo restaurar el código."
    if [[ -n $COPIA ]]; then
      tar -xzf "$COPIA" || echo "AVISO: restaure a mano los archivos del servidor desde $COPIA"
    fi
    (cd backend && npm install --include=dev --no-audit --no-fund) || echo "AVISO: revise las dependencias del backend."
    (cd frontend && npm install --include=dev --no-audit --no-fund) || echo "AVISO: revise las dependencias del frontend."
    if [[ $FASE == publicado ]]; then
      local d
      for d in backend/dist frontend/build; do
        if [[ -d $d.anterior ]]; then rm -rf "$d"; mv "$d.anterior" "$d"; fi
      done
      pm2 restart "$PM2_APP"
      if esperar_api; then
        echo "La versión anterior está funcionando."
      else
        echo "ATENCIÓN: el API no responde. Revise: pm2 logs $PM2_APP --lines 80"
      fi
    else
      echo "El API no se reinició: sigue corriendo la versión anterior."
    fi
    echo "La base de datos NO se revirtió. Respaldo: $DUMP"
    [[ $codigo -eq 0 ]] && codigo=1
  fi
  exit "$codigo"
}
trap al_salir EXIT
trap 'exit 130' INT TERM HUP

# Con varias versiones de PostgreSQL, usar pg_dump y pg_restore de la misma (la más nueva).
PG_BIN=$(ls -d /usr/lib/postgresql/*/bin/pg_restore 2>/dev/null | sort -V | tail -n 1 || true)
if [[ -n $PG_BIN && -x ${PG_BIN%/*}/pg_dump ]]; then PATH="${PG_BIN%/*}:$PATH"; fi

paso "Comprobando el servidor"
[[ $EUID -ne 0 ]] || morir "No lo ejecute como root, sino con el usuario que corre PM2."
for c in git node npm npx pm2 pg_dump pg_restore curl flock; do
  command -v "$c" >/dev/null || morir "No se encontró el comando '$c'."
done
cd "$APP_DIR" 2>/dev/null || morir "No existe $APP_DIR. Indique la ruta con APP_DIR=..."
[[ -d .git ]] || morir "$APP_DIR no es un repositorio git."
[[ -f backend/.env ]]  || morir "Falta backend/.env."
[[ -f frontend/.env ]] || morir "Falta frontend/.env."
[[ -d backend/node_modules/dotenv ]] || morir "Faltan las dependencias del backend."
exec 9>"$APP_DIR/.git/desplegar.lock"
flock -n 9 || morir "Ya hay otro despliegue en curso."
pm2 describe "$PM2_APP" >/dev/null 2>&1 || morir "PM2 no tiene '$PM2_APP' con el usuario $USER. Vea 'pm2 ls' e indíquelo con PM2_APP=..."

leer_env() {
  (cd backend && node -e '
    const e = require("dotenv").parse(require("fs").readFileSync(".env"));
    process.stdout.write(e[process.argv[1]] || process.argv[2] || "");
  ' "$1" "${2:-}")
}
PUERTO=$(leer_env PORT 3001)
DB_HOST=$(leer_env DB_HOST localhost)
DB_PORT=$(leer_env DB_PORT 5432)
DB_USER=$(leer_env DB_USER postgres)
DB_NAME=$(leer_env DB_NAME igss)
DB_SCHEMA=$(leer_env DB_SCHEMA sigec_igss)
PGPASSWORD=$(leer_env DB_PASSWORD); export PGPASSWORD
[[ $(leer_env DB_SYNCHRONIZE) != true ]] || morir "backend/.env tiene DB_SYNCHRONIZE=true. Cámbielo a false antes de actualizar."

[[ $(git branch --show-current) == "$RAMA" ]] || morir "El servidor no está en la rama '$RAMA'. Revise con: git status"
paso "Consultando GitHub"
git fetch origin "$RAMA"
ANTERIOR=$(git rev-parse HEAD)
NUEVA=$(git rev-parse FETCH_HEAD)
echo "Carpeta: $APP_DIR | PM2: $PM2_APP | Puerto: $PUERTO | Base: $DB_NAME ($DB_SCHEMA)"
echo "Versión del servidor: $(git log -1 --format='%h %s' "$ANTERIOR")"
echo "Versión en GitHub:    $(git log -1 --format='%h %s' "$NUEVA")"
if [[ $ANTERIOR == "$NUEVA" ]]; then
  echo "El servidor ya tiene la última versión. No hay nada que actualizar."
  exit 0
fi
git merge-base --is-ancestor "$ANTERIOR" "$NUEVA" || morir "El servidor tiene commits que no están en GitHub."
echo "Cambios que se aplicarán:"
git --no-pager log --oneline "$ANTERIOR..$NUEVA"

# Editados en el servidor que esta actualización no toca: se dejan tal como están.
mapfile -d '' -t CONSERVAR < <(
  git diff -z --name-only --no-renames HEAD -- . ':!backend/package-lock.json' ':!frontend/package-lock.json' |
    while IFS= read -r -d '' f; do
      if git diff --quiet HEAD "$NUEVA" -- "$f"; then printf '%s\0' "$f"; fi
    done
)
if [[ ${#CONSERVAR[@]} -gt 0 ]]; then
  paso "Archivos editados en el servidor que se CONSERVAN (la actualización no los toca)"
  printf '  %s\n' "${CONSERVAR[@]}"
fi
# Editados en el servidor que la actualización sí cambia (npm reescribe los package-lock.json: no cuentan)
# y archivos sin seguimiento que la versión nueva sobrescribiría.
mapfile -d '' -t LOCALES < <(
  git diff -z --name-only --no-renames HEAD -- . ':!backend/package-lock.json' ':!frontend/package-lock.json' |
    while IFS= read -r -d '' f; do
      if ! git diff --quiet HEAD "$NUEVA" -- "$f"; then printf '%s\0' "$f"; fi
    done
  git diff -z --name-only --no-renames --diff-filter=A HEAD "$NUEVA" | while IFS= read -r -d '' f; do
    if [[ -e $f || -L $f ]] && ! git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then printf '%s\0' "$f"; fi
  done
)
# ¿El contenido exacto (ignorando saltos de línea de Windows) existe en el historial de GitHub?
esta_en_github() {
  local h
  [[ -f $1 && ! -L $1 ]] || return 1
  for h in "$(git hash-object --no-filters -- "$1")" "$(tr -d '\r' <"$1" | git hash-object --stdin)"; do
    [[ -z $(git log "$NUEVA" -1 --format=%h --find-object="$h" -- "$1" 2>/dev/null || true) ]] || return 0
  done
  return 1
}
if [[ ${#LOCALES[@]} -gt 0 ]]; then
  paso "Comparando con GitHub los archivos editados en el servidor"
  for f in "${LOCALES[@]}"; do
    if esta_en_github "$f"; then
      echo "  ya está en GitHub:       $f"
    else
      echo "  SOLO EN ESTE SERVIDOR:   $f"; SOLO_AQUI+=("$f")
    fi
  done
  if [[ ${#SOLO_AQUI[@]} -gt 0 ]]; then
    mkdir -p "$RESPALDOS"; chmod 700 "$RESPALDOS"
    # Unir los cambios del servidor con los de GitHub, como un merge de git, sin tocar la app.
    # Los saltos de línea de Windows se ignoran; los archivos unidos quedan con saltos de Linux.
    MEZCLA="$RESPALDOS/mezcla_$(date +%Y-%m-%d_%H%M%S)"
    mkdir -p "$MEZCLA"
    CHOQUES=()
    for f in "${SOLO_AQUI[@]}"; do
      d="$MEZCLA/${f//\//__}"
      if [[ ! -f $f ]] || ! git cat-file -e "HEAD:$f" 2>/dev/null || ! git cat-file -e "$NUEVA:$f" 2>/dev/null; then
        CHOQUES+=("$f"); continue
      fi
      tr -d '\r' <"$f" >"$d.servidor"
      git show "HEAD:$f" | tr -d '\r' >"$d.base"
      git show "$NUEVA:$f" | tr -d '\r' >"$d.github"
      rc=0
      git merge-file -p -L servidor -L anterior -L github "$d.servidor" "$d.base" "$d.github" >"$d.choque" || rc=$?
      if [[ $rc -eq 0 ]]; then
        mv "$d.choque" "$d.unido"
      elif [[ $rc -ge 1 && $rc -le 127 ]]; then
        # Las mismas líneas cambiaron en ambos lados: en esas líneas manda el servidor.
        git merge-file -p --ours "$d.servidor" "$d.base" "$d.github" >"$d.unido" || true
        PRIORIDAD_SERVIDOR+=("$f")
      else
        CHOQUES+=("$f")
      fi
    done
    if [[ ${#CHOQUES[@]} -eq 0 ]]; then
      echo "Los cambios del servidor y los de GitHub se pueden unir:"
      printf '  se unirán: %s\n' "${SOLO_AQUI[@]}"
      if [[ ${#PRIORIDAD_SERVIDOR[@]} -gt 0 ]]; then
        echo "En estos, algunas líneas cambiaron en ambos lados; ahí se conserva la versión del SERVIDOR:"
        printf '  %s\n' "${PRIORIDAD_SERVIDOR[@]}"
        echo "Si con eso no compila, el despliegue vuelve atrás solo. Detalle: $MEZCLA (*.choque)"
      fi
    else
    DIFERENCIAS="$RESPALDOS/diferencias-servidor.txt"
    { echo "# Servidor: $ANTERIOR | GitHub: $NUEVA"
      echo "# (-) servidor, (+) GitHub"
      for f in "${SOLO_AQUI[@]}"; do git --no-pager diff --no-color -R "$NUEVA" -- "$f"; done
    } >"$DIFERENCIAS"
    git --no-pager diff --stat -R "$NUEVA" -- "${SOLO_AQUI[@]}"
    printf '  CHOCA con GitHub: %s\n' "${CHOQUES[@]}"
    morir "Hay cambios del servidor que chocan con los de GitHub; no se tocó nada. Detalle para revisar: $DIFERENCIAS"
    fi
  else
    echo "Todo ya está en GitHub: se puede actualizar sin perder esos cambios."
  fi
fi

if [[ $REVISAR -eq 1 ]]; then
  paso "Revisión terminada. No se cambió la app ni la base de datos."
  exit 0
fi

read -r -p $'\n¿Aplicar estos cambios? Escriba SI para continuar: ' RESPUESTA || RESPUESTA=''
[[ $RESPUESTA == SI ]] || { echo "Cancelado. No se cambió nada."; exit 0; }

paso "Respaldando la base de datos"
mkdir -p "$RESPALDOS"; chmod 700 "$RESPALDOS"
DUMP="$RESPALDOS/sigec_$(date +%Y-%m-%d_%H%M%S)_${ANTERIOR:0:7}.dump"
(umask 077; pg_dump -w -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -n "$DB_SCHEMA" -Fc -f "$DUMP")
pg_restore -l "$DUMP" | grep 'TABLE DATA' >/dev/null || morir "El respaldo no contiene tablas."
echo "Respaldo: $DUMP ($(du -h "$DUMP" | cut -f1))"

paso "Bajando el código"
if [[ ${#CONSERVAR[@]} -gt 0 ]]; then
  EDITADOS="$RESPALDOS/editados-servidor_$(date +%Y-%m-%d_%H%M%S).patch"
  git diff --binary HEAD -- "${CONSERVAR[@]}" >"$EDITADOS"
  echo "Copia de los cambios propios del servidor: $EDITADOS"
fi
if [[ ${#LOCALES[@]} -gt 0 ]]; then
  ARCHIVO="$RESPALDOS/archivos-servidor_$(date +%Y-%m-%d_%H%M%S).tar.gz"
  printf '%s\0' "${LOCALES[@]}" | tar -czf "$ARCHIVO" --null -T -
  echo "Copia de los archivos del servidor: $ARCHIVO"
  COPIA="$ARCHIVO"
fi
FASE=codigo
for f in "${LOCALES[@]}"; do
  if git cat-file -e "HEAD:$f" 2>/dev/null; then git checkout -q HEAD -- "$f"; else git rm -q --cached --ignore-unmatch -- "$f"; rm -f -- "$f"; fi
done
git checkout -q -- backend/package-lock.json frontend/package-lock.json
git merge --ff-only "$NUEVA"
for f in "${SOLO_AQUI[@]}"; do
  cat "$MEZCLA/${f//\//__}.unido" >"$f"
done

# Plan B: si lo unido no compila, usar esos archivos tal como estaban en el servidor.
usar_version_servidor() {
  local f lista=()
  for f in "${PRIORIDAD_SERVIDOR[@]}"; do
    if [[ $f == "$1"/* ]]; then lista+=("$f"); fi
  done
  [[ ${#lista[@]} -gt 0 && -n $COPIA ]] || return 1
  echo "No compiló con los cambios unidos. Se usa la versión del servidor de:"
  printf '  %s\n' "${lista[@]}"
  tar -xzf "$COPIA" -- "${lista[@]}"
  USADOS_SERVIDOR+=("${lista[@]}")
}

paso "Compilando el backend"
rm -rf backend/dist.nuevo frontend/build.nuevo
(cd backend && npm install --include=dev --no-audit --no-fund)
if ! (cd backend && npx tsc --outDir dist.nuevo); then
  usar_version_servidor backend || morir "El backend no compiló."
  rm -rf backend/dist.nuevo
  (cd backend && npx tsc --outDir dist.nuevo) || morir "El backend no compiló."
fi
[[ -f backend/dist.nuevo/index.js ]] || morir "No se generó el backend."

paso "Compilando el frontend (puede tardar varios minutos)"
(cd frontend && npm install --include=dev --no-audit --no-fund)
if ! (cd frontend && BUILD_PATH=build.nuevo npm run build); then
  usar_version_servidor frontend || morir "El frontend no compiló."
  rm -rf frontend/build.nuevo
  (cd frontend && BUILD_PATH=build.nuevo npm run build) || morir "El frontend no compiló."
fi
[[ -f frontend/build.nuevo/index.html ]] || morir "No se generó el frontend."

paso "Publicando y reiniciando el API"
FASE=publicado
for d in backend/dist frontend/build; do
  rm -rf "$d.anterior"
  if [[ -d $d ]]; then mv "$d" "$d.anterior"; fi
  mv "$d.nuevo" "$d"
done
pm2 restart "$PM2_APP"

paso "Verificando que el API responda"
esperar_api || { pm2 logs "$PM2_APP" --lines 40 --nostream || true; morir "El API no respondió."; }
FASE=listo

paso "Listo: $(git log -1 --format='%h %s')"
PENDIENTES=("${CONSERVAR[@]}" "${SOLO_AQUI[@]}")
if [[ ${#PENDIENTES[@]} -gt 0 ]]; then
  PARCHE="$RESPALDOS/cambios-servidor-sin-github.patch"
  git diff --binary HEAD -- "${PENDIENTES[@]}" >"$PARCHE"
  echo "Los cambios propios del servidor siguen aplicados, pero aún no están en GitHub."
  echo "Para subirlos al repositorio, entregue este archivo: $PARCHE"
  if [[ ${#USADOS_SERVIDOR[@]} -gt 0 ]]; then
    echo "AVISO: estos archivos quedaron como estaban en el servidor (lo nuevo de ellos NO se aplicó):"
    printf '  %s\n' "${USADOS_SERVIDOR[@]}"
  elif [[ ${#PRIORIDAD_SERVIDOR[@]} -gt 0 ]]; then
    echo "AVISO: en ${PRIORIDAD_SERVIDOR[*]} se conservó la versión del servidor donde chocaba;"
    echo "       revise que lo nuevo funcione. Detalle del choque en: $MEZCLA"
  fi
fi
echo "Respaldo de la base: $DUMP"
echo "Abra el sistema y recargue con Ctrl+F5."
