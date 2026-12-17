#!/usr/bin/env bash
# Genera el SBOM (uv export si es proyecto uv; si no, cyclonedx_py sobre el entorno), lo sube a Dependency Track (que lo analiza al recibirlo).
# Reintenta si falla; si agota los intentos avisa por Discord (DT_DISCORD_WEBHOOK_URL, opcional) y sale con error.
# Requiere: DT_API_URL, DT_API_KEY, DT_PROJECT_UUID (env), curl, python y uv (proyectos uv) o un venv con cyclonedx-bom (resto).
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/" && pwd)"
# Se lee el .env junto al script (cron ejecuta con otro cwd).
if [ -f "$BASE_DIR/.env" ]; then set -a; source "$BASE_DIR/.env"; set +a; fi

: "${DT_API_URL:?}" "${DT_API_KEY:?}" "${DT_PROJECT_UUID:?}"
MAX_RETRIES="${MAX_RETRIES:-5}"              # reintentos después del primer intento
RETRY_DELAY_SECONDS="${RETRY_DELAY_SECONDS:-5}"

SBOM="$(mktemp --suffix=.json)"
LOG="$(mktemp)"
trap 'rm -f "$SBOM" "$LOG"' EXIT

dt_post() { curl -sS --fail-with-body -X POST -H "X-Api-Key: $DT_API_KEY" "$@"; }  # no combinar con -f: son excluyentes

# Dentro de un `if`, bash ignora `set -e`: por eso cada paso lleva `|| return`.
run_scan() {
    # Proyecto uv (uv.lock con al menos un paquete): versiones bloqueadas, sin dependencias de desarrollo.
    # Cualquier otro: lo instalado en el venv del proyecto (debe tener las dependencias y cyclonedx-bom).
    if grep -qs '^\[\[package\]\]' "$BASE_DIR/uv.lock"; then
        (cd "$BASE_DIR" && uv export --format cyclonedx1.5 --frozen --no-dev --output-file "$SBOM") || return
    else
        # Se usa el python del venv (no el del PATH) para no escanear por error el Python del sistema.
        local py=""
        for d in .venv venv; do [ -x "$BASE_DIR/$d/bin/python" ] && { py="$BASE_DIR/$d/bin/python"; break; }; done
        [ -n "$py" ] || { echo "No existe un venv (.venv o venv) en $BASE_DIR." >&2; return 1; }
        "$py" -m cyclonedx_py environment --output-file "$SBOM" || return
    fi
    [ -s "$SBOM" ] || { echo "El archivo SBOM generado está vacío." >&2; return 1; }
    echo "SBOM generado correctamente."

    echo "Subiendo SBOM..."
    # Dependency Track analiza el BOM automáticamente al recibirlo; no hace falta llamar a /analyze.
    dt_post "$DT_API_URL/api/v1/bom" -F "project=$DT_PROJECT_UUID" -F "bom=@$SBOM" || return
    echo
}

notify_failure() {  # el aviso nunca debe ocultar el error original
    if [ -z "${DT_DISCORD_WEBHOOK_URL:-}" ]; then
        echo "DT_DISCORD_WEBHOOK_URL no está configurada; no se envió el aviso." >&2; return 0
    fi
    python - "$1" "${PROJECT_CODENAME:-}" "$(tail -c 1500 "$LOG")" <<'PY' |
import json, sys
attempts, project, err = sys.argv[1:4]
print(json.dumps({"embeds": [{
    "title": f"Falló el escaneo de vulnerabilidades {project}".strip(),
    "description": f"Dependency Track falló tras {attempts} intentos.\nÚltimo error: ```{err}```",
    "color": 0xE74C3C,
}]}))
PY
    curl -sS --fail-with-body -H "Content-Type: application/json" -d @- "$DT_DISCORD_WEBHOOK_URL" >/dev/null \
        || echo "No se pudo enviar el aviso a Discord." >&2
}

attempts=$((MAX_RETRIES + 1))
for ((i = 1; i <= attempts; i++)); do
    # pipefail propaga el estado de run_scan; tee conserva la salida para el aviso de Discord.
    if run_scan 2>&1 | tee "$LOG"; then
        echo; echo "Análisis de vulnerabilidades ejecutado con éxito."
        exit 0
    fi
    echo "Intento $i/$attempts falló." >&2
    [ "$i" -lt "$attempts" ] && sleep "$RETRY_DELAY_SECONDS"
done

notify_failure "$attempts"
echo "El escaneo falló tras $attempts intentos." >&2
exit 1
