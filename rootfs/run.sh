#!/usr/bin/bashio
# Cognee API server entrypoint.
# Reads env set by /etc/cont-init.d/10-config, maps to cognee's expected
# variable names, and launches uvicorn against cognee's FastAPI app.
set -e

# ---- v0.2.1: cognee 1.x default auth bypass ----
# Cognee 1.x enables multi-tenant + auth by default. For a single-user
# hassio-addon we want neither. Both flags must be set BEFORE any cognee
# import (they're read at module-import time by get_authenticated_user.py).
# Setting only REQUIRE_AUTHENTICATION=false is not enough — cognee forces
# it back on if ENABLE_BACKEND_ACCESS_CONTROL stays true. See
# cognee/modules/users/methods/get_authenticated_user.py::_resolve_auth_posture.
export ENABLE_BACKEND_ACCESS_CONTROL=false
export REQUIRE_AUTHENTICATION=false



# ---- Sanity & diagnostics ----
echo "[run.sh] uid=$(id -u) cwd=$(pwd) PATH=$PATH"
echo "[run.sh] python: $(command -v python || command -v python3 || echo 'NOT FOUND')"
echo "[run.sh] cognee on PATH: $(command -v cognee || echo 'NOT FOUND')"
echo "[run.sh] DATA_PATH=${DATA_PATH:-<unset>}"
echo "[run.sh] SYSTEM_ROOT_DIRECTORY=${SYSTEM_ROOT_DIRECTORY:-<unset>}"
echo "[run.sh] DATA_ROOT_DIRECTORY=${DATA_ROOT_DIRECTORY:-<unset>}"
echo "[run.sh] CACHE_ROOT_DIRECTORY=${CACHE_ROOT_DIRECTORY:-<unset>}"
echo "[run.sh] COGNEE_PORT=${COGNEE_PORT:-8000} LLM_PROVIDER=${LLM_PROVIDER:-<unset>} LLM_MODEL=${LLM_MODEL:-<unset>}"
echo "[run.sh] EMBEDDING_PROVIDER=${EMBEDDING_PROVIDER:-<unset>} EMBEDDING_MODEL=${EMBEDDING_MODEL:-<unset>} DIM=${EMBEDDING_DIMENSIONS:-<unset>}"
echo "[run.sh] LLM_INSTRUCTOR_MODE=${LLM_INSTRUCTOR_MODE:-<unset>}"
echo "[run.sh] AGENT_MODE=${AGENT_MODE:-false} LOG_LEVEL=${LOG_LEVEL:-INFO}"

# ---- Defensive defaults in case 10-config didn't run ----
: "${DATA_PATH:=/share/cognee}"
: "${COGNEE_PORT:=8000}"
: "${AGENT_MODE:=true}"
: "${LOG_LEVEL:=INFO}"
: "${ENABLE_MCP:=true}"

mkdir -p "${DATA_PATH}/.cognee" "${DATA_PATH}/logs"

# ---- Map addon options to cognee's env vars ----
# Cognee reads LLM_* / EMBEDDING_* prefix vars for provider config.
# See: https://docs.cognee.ai/configuration/environment-variables
export LLM_API_KEY="${LLM_API_KEY:-}"
export EMBEDDING_API_KEY="${EMBEDDING_API_KEY:-${LLM_API_KEY:-}}"

# Provider + model hints — cognee uses these to pick the right client
# v0.1.5: defaults aligned with config.yaml schema defaults so that even if
# 10-config's bashio/jq reads failed, the values are still correct.
export LLM_PROVIDER="${LLM_PROVIDER:-openai}"
export LLM_MODEL="${LLM_MODEL:-minimax/minimax-m3}"
if [ -n "${LLM_BASE_URL:-}" ]; then
    export LLM_ENDPOINT="${LLM_BASE_URL}"
fi

export EMBEDDING_PROVIDER="${EMBEDDING_PROVIDER:-openai}"
export EMBEDDING_MODEL="${EMBEDDING_MODEL:-text-embedding-3-small}"
# v0.2.3: don't default EMBEDDING_DIMENSIONS to anything — cognee/embedding
# provider picks its own default (e.g. Voyage 4-large → 1024). Earlier
# versions defaulted to 1536 which broke Voyage/OpenAI non-default models.
if [ -n "${EMBEDDING_DIMENSIONS:-}" ]; then
    export EMBEDDING_DIMENSIONS
else
    unset EMBEDDING_DIMENSIONS
fi
# v0.2.1: cognee 1.x reads `EMBEDDING_ENDPOINT` for `openai_compatible`.
# Resolve *before* exporting so we can log the final value. Prefer the
# explicit endpoint (set via v0.2.0+ schema field `embedding_endpoint`),
# else fall back to `EMBEDDING_BASE_URL` (v0.1.x compat + the `openai`
# provider, which uses the same field name).
if [ -z "${EMBEDDING_ENDPOINT:-}" ] && [ -n "${EMBEDDING_BASE_URL:-}" ]; then
    export EMBEDDING_ENDPOINT="${EMBEDDING_BASE_URL}"
fi
export EMBEDDING_ENDPOINT

# v0.2.3: instructor mode override. Empty means "cognee default".
# Kilo's BYOK MiniMax routing rejects `response_format: json_object` so
# `md_json` (Instructor's markdown_json_mode) is required for Kilo+M3.
if [ -n "${LLM_INSTRUCTOR_MODE:-}" ]; then
    export LLM_INSTRUCTOR_MODE
else
    unset LLM_INSTRUCTOR_MODE
fi

# v0.2.1: same for LLM. Kilo is exposed OpenAI-compatible but the `openai`
# provider works against any /v1/chat/completions endpoint via LLM_BASE_URL.
# If the user picked `openai_compatible`, cognee 1.x also wants LLM_ENDPOINT.
if [ -z "${LLM_ENDPOINT:-}" ] && [ -n "${LLM_BASE_URL:-}" ]; then
    export LLM_ENDPOINT="${LLM_BASE_URL}"
fi
export LLM_ENDPOINT

# ---- v0.4.0: graph extractor resolution ----
# cognee reads GRAPH_EXTRACTOR to choose the extraction backend.
# - auto: cognee's default (LLM if configured, else GLiNER2)
# - gliner_demo: force GLiNER2 regardless of LLM config
# - llm: force LLM extraction (requires LLM_API_KEY)
#
# When LLM is not configured and graph_extractor is auto/gliner_demo,
# set GRAPH_EXTRACTOR=gliner_demo so cognee uses the local GLiNER2 model
# for entity + relation extraction (no LLM API calls).
# v0.5.1: normalise case ("Llm" from the HA UI used to hit the *) branch).
GRAPH_EXTRACTOR="$(echo "${GRAPH_EXTRACTOR:-auto}" | tr '[:upper:]' '[:lower:]')"
# GLINER_AUTO_INSTALL=false stops cognee from pip-installing gliner2/torch at
# runtime. v0.5.1 removed both from the image (see CHANGELOG), so the GLiNER
# extractor is unavailable; keep this off so a stray run can't block on pip.
export GLINER_AUTO_INSTALL="${GLINER_AUTO_INSTALL:-false}"

case "${GRAPH_EXTRACTOR}" in
    gliner_demo)
        echo "[run.sh] FATAL: graph_extractor=gliner_demo but GLiNER2/torch are not in this image (removed in v0.5.1). Use 'llm' or 'auto'." >&2
        exit 1
        ;;
    llm)
        if [ -z "${LLM_API_KEY:-}" ]; then
            echo "[run.sh] FATAL: graph_extractor=llm but LLM_API_KEY is empty" >&2
            exit 1
        fi
        export GRAPH_EXTRACTOR="llm"
        echo "[run.sh] graph extractor: LLM (forced)"
        ;;
    auto|"")
        unset GRAPH_EXTRACTOR
        if [ -z "${LLM_API_KEY:-}" ]; then
            echo "[run.sh] WARN: graph_extractor=auto without LLM_API_KEY - cognee would pick GLiNER2, which is not installed; cognify will fail until a key is set" >&2
        else
            echo "[run.sh] graph extractor: auto (LLM configured)"
        fi
        ;;
    *)
        echo "[run.sh] WARN: unknown graph_extractor='${GRAPH_EXTRACTOR}', defaulting to auto" >&2
        unset GRAPH_EXTRACTOR
        ;;
esac

# Cognee data root — point all file-based backends (sqlite, kuzu, lancedb)
# at the persistent /share/cognee mount so restart-survival is guaranteed.
# Cognee 0.3.6 reads these three env vars (see cognee/base_config.py):
#   - SYSTEM_ROOT_DIRECTORY  → sqlite metadata
#   - DATA_ROOT_DIRECTORY    → lancedb vector store
#   - CACHE_ROOT_DIRECTORY   → caches
# Without these, cognee falls back to .cognee_system / .data_storage /
# .cognee_cache *relative to the cognee package directory* — which is
# inside the container image and is wiped on restart.
export SYSTEM_ROOT_DIRECTORY="${DATA_PATH}/.cognee_system"
export DATA_ROOT_DIRECTORY="${DATA_PATH}/.data_storage"
export CACHE_ROOT_DIRECTORY="${DATA_PATH}/.cognee_cache"
export HOME="${DATA_PATH}"
# Create all three before uvicorn starts (pydantic-settings validates
# that they're absolute; cognee's lifespan will fail if dirs missing).
mkdir -p "${SYSTEM_ROOT_DIRECTORY}" "${DATA_ROOT_DIRECTORY}" "${CACHE_ROOT_DIRECTORY}" "${DATA_PATH}/.data" "${DATA_PATH}/logs" "${DATA_PATH}/.huggingface"

# ---- Launch ----
PY="$(command -v python || command -v python3)"

# v0.5.0: pre-migration guard for Cognee >=1.6.6 (alembic b7e4c2a9d6f1).
# Pre-#4518 SQLite tables declare id as UUID (NUMERIC affinity): a hex UUID
# like "1234e567..." was stored as REAL (here: inf). SQLAlchemy then fails
# with "'float' object has no attribute 'replace'" and the migration aborts
# startup (why v0.3.4 / 1.6.6 was rolled back). Upstream fix is PR #6817,
# still open on 1.6.19. pipeline_runs rows are run history only; drop the
# unreadable ones (value is unrecoverable anyway). Other tables: log only.
DB="${SYSTEM_ROOT_DIRECTORY}/databases/cognee_db"
if [ -f "${DB}" ]; then
  "${PY}" - "${DB}" <<'PYEOF' || echo "[run.sh] WARN: uuid guard failed, continuing"
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
tabs = [r[0] for r in c.execute("select name from sqlite_master where type='table'")]
for t in tabs:
    for col in [r[1] for r in c.execute(f'pragma table_info("{t}")') if str(r[2]).upper() == "UUID"]:
        n = c.execute(f'select count(*) from "{t}" where typeof("{col}") in ("real","integer")').fetchone()[0]
        if not n:
            continue
        if t == "pipeline_runs" and col == "id":
            c.execute(f'delete from "{t}" where typeof("{col}") in ("real","integer")')
            print(f"[run.sh] uuid guard: deleted {n} unreadable pipeline_runs row(s)")
        else:
            print(f"[run.sh] uuid guard: WARN {n} numeric UUID(s) in {t}.{col} (not touched)")
c.commit()
PYEOF
fi
# v0.5.1: Ladybug WAL guard. A damaged graph WAL crashes the native library
# (segfault / std::bad_alloc), which cognee's own "wal" RuntimeError handler does
# not catch -> startup loop. Probe in a subprocess (a crash can't take run.sh
# down); on failure move the WAL aside so the main file opens. Uncommitted writes
# of the previous session are lost; the .bad-* copy is kept.
GRAPH="${SYSTEM_ROOT_DIRECTORY}/databases/cognee_graph_ladybug"
if [ -f "${GRAPH}.wal" ] && [ -s "${GRAPH}" ]; then
  if ! "${PY}" -c 'import sys, ladybug; db = ladybug.Database(sys.argv[1], buffer_pool_size=256<<20, max_num_threads=1, max_db_size=1<<34); ladybug.Connection(db).execute("RETURN 1")' "${GRAPH}" >/dev/null 2>&1; then
    BAD="${GRAPH}.wal.bad-$(date +%Y%m%d-%H%M%S)"
    mv "${GRAPH}.wal" "${BAD}" && echo "[run.sh] WAL guard: graph failed to open with its WAL; moved WAL to ${BAD}" >&2
  else
    echo "[run.sh] WAL guard: graph opens fine"
  fi
fi
echo "[run.sh] effective endpoints: LLM_ENDPOINT=${LLM_ENDPOINT:-<unset>} EMBEDDING_ENDPOINT=${EMBEDDING_ENDPOINT:-<unset>}"
echo "[run.sh] auth bypass: ENABLE_BACKEND_ACCESS_CONTROL=${ENABLE_BACKEND_ACCESS_CONTROL} REQUIRE_AUTHENTICATION=${REQUIRE_AUTHENTICATION}"
echo "[run.sh] mcp: ENABLE_MCP=${ENABLE_MCP}"
echo "[run.sh] starting on 0.0.0.0:${COGNEE_PORT}"
echo "[run.sh] agent_mode=${AGENT_MODE} (auto-shutdown when no agent is active)"

# v0.3.1: use the combined ASGI app (cognee + MCP SSE on same port).
# The combined app at /usr/sbin/cognee_combined_app.py exposes an `app`
# ASGI callable that dispatches /sse and /messages/ to MCP, everything
# else to cognee. When ENABLE_MCP=false, only cognee starts.
#
# See /usr/sbin/cognee_combined_app.py for the full architecture.
exec "${PY}" -m uvicorn cognee_combined_app:app \
    --app-dir /usr/sbin \
    --host 0.0.0.0 \
    --port "${COGNEE_PORT}" \
    --log-level "$(echo "${LOG_LEVEL}" | tr '[:upper:]' '[:lower:]')" \
    --no-access-log
