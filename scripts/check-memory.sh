#!/usr/bin/env bash
# Avisa antes de crear nada si Docker no tiene memoria para el nodo de dev (LAB-150). El nodo es un contenedor con un límite
# de 8,8 GiB (lo fija Floci) y el mismo Docker aloja PostgreSQL, Ollama y el resto: por debajo de MIN_DOCKER_MEMORY_MIB
# (12 GiB por defecto, una estimación: 8,8 GiB del nodo más lo que usan los contenedores del host) el nodo acaba matado por
# falta de memoria con el entorno a medias.
#   MIN_DOCKER_MEMORY_MIB   mínimo exigido (por defecto 12288)
#   ALLOW_LOW_MEMORY=1      sigue con un aviso en lugar de fallar
#   DOCKER_MEMORY_BYTES     memoria a comprobar en lugar de la que informa `docker info` (para las pruebas)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

min_mib="${MIN_DOCKER_MEMORY_MIB:-12288}"
bytes="${DOCKER_MEMORY_BYTES:-}"
if [ -z "$bytes" ]; then
  bytes="$(docker info --format '{{.MemTotal}}' 2>/dev/null || true)"
fi
if ! [[ "$bytes" =~ ^[0-9]+$ ]]; then
  log "AVISO: no se pudo medir la memoria de Docker; se necesitan al menos $((min_mib / 1024)) GiB para el nodo de dev"
  exit 0
fi

mib=$((bytes / 1024 / 1024))
if [ "$mib" -ge "$min_mib" ]; then
  log "memoria de Docker: $((mib / 1024)) GiB (mínimo $((min_mib / 1024)) GiB)"
  exit 0
fi
msg="Docker tiene $((mib / 1024)) GiB de memoria y el nodo de dev necesita al menos $((min_mib / 1024)) GiB (nodo de 8,8 GiB más PostgreSQL, Ollama y el resto de contenedores). Amplía la memoria de Docker (en Docker Desktop con WSL2, memory= en .wslconfig)"
if [ "${ALLOW_LOW_MEMORY:-}" = 1 ]; then
  log "AVISO: $msg. Sigo porque ALLOW_LOW_MEMORY=1; el nodo puede quedarse sin memoria"
  exit 0
fi
die "$msg, o define ALLOW_LOW_MEMORY=1 para continuar bajo tu responsabilidad"
