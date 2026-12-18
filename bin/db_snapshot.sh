#!/usr/bin/env bash

set -euo pipefail
umask 077

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BACKUP_ROOT="$HOME/nexuszero-db-backups"
MEDIA_DIR="$PROJECT_ROOT/public/system"
ENV_FILE="$PROJECT_ROOT/.env.production"
COMPOSE=(docker compose --env-file "$ENV_FILE")

stopped_services=()
apps_stop_requested=0
db_replace_started=0

usage() {
  cat <<'USAGE'
사용법: bin/db_snapshot.sh backup | list | restore <백업 이름>

  backup            현재 PostgreSQL DB와 public/system을 함께 백업합니다.
  list              저장된 백업 이름을 표시합니다.
  restore <이름>     지정한 백업의 DB와 이미지 파일을 함께 복원합니다.

백업 위치: ~/nexuszero-db-backups
USAGE
}

die() {
  printf '오류: %s\n' "$*" >&2
  exit 1
}

env_value() {
  local key=$1
  sed -nE "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)$/\1/p" "$ENV_FILE" |
    tail -n 1 |
    cut -d '#' -f 1 |
    tr -d "[:space:]\"'"
}

check_local_storage() {
  [[ -f "$ENV_FILE" ]] || die ".env.production 파일이 없습니다."

  local setting
  for setting in S3_ENABLED SWIFT_ENABLED AZURE_ENABLED; do
    if [[ "$(env_value "$setting")" == true ]]; then
      die "$setting=true입니다. public/system이 실제 미디어 저장소인지 확인할 수 없어 중단합니다."
    fi
  done

  [[ -z "$(env_value PAPERCLIP_ROOT_PATH)" ]] ||
    die "PAPERCLIP_ROOT_PATH가 설정되어 있어 public/system 백업을 보장할 수 없습니다."
  [[ -d "$MEDIA_DIR" && ! -L "$MEDIA_DIR" ]] || die "public/system 디렉터리가 없습니다."
}

prepare_backup_root() {
  mkdir -p "$BACKUP_ROOT"
  chmod 700 "$BACKUP_ROOT"
}

capture_running_services() {
  local running service db_running=0
  running=$("${COMPOSE[@]}" ps --services --status running)
  stopped_services=()

  while IFS= read -r service; do
    case "$service" in
      db) db_running=1 ;;
      web|streaming|sidekiq) stopped_services+=("$service") ;;
    esac
  done <<< "$running"

  (( db_running == 1 )) || die "db 컨테이너가 실행 중이지 않습니다."
}

stop_apps() {
  if (( ${#stopped_services[@]} > 0 )); then
    apps_stop_requested=1
    "${COMPOSE[@]}" stop "${stopped_services[@]}"
  fi
}

start_apps() {
  if (( ${#stopped_services[@]} > 0 )); then
    "${COMPOSE[@]}" up -d --no-deps "${stopped_services[@]}"
  fi
  apps_stop_requested=0
}

on_exit() {
  local status=$?
  if (( status == 0 || apps_stop_requested == 0 )); then
    return 0
  fi

  if (( db_replace_started == 1 )); then
    printf 'DB 복원이 시작된 뒤 실패했습니다. 데이터 상태를 확인할 때까지 앱 서비스를 중지해 둡니다.\n' >&2
  elif ! start_apps; then
    printf '앱 서비스를 다시 시작하지 못했습니다. docker compose 상태를 확인해 주세요.\n' >&2
  fi
}
trap on_exit EXIT

new_snapshot_name() {
  local name
  while :; do
    name="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%04x' "$RANDOM")"
    if [[ ! -e "$BACKUP_ROOT/$name" && ! -e "$BACKUP_ROOT/.$name.partial" ]]; then
      printf '%s\n' "$name"
      return
    fi
  done
}

make_snapshot() {
  local name partial final
  name=$(new_snapshot_name)
  partial="$BACKUP_ROOT/.$name.partial"
  final="$BACKUP_ROOT/$name"
  mkdir "$partial"

  printf 'DB 백업 중...\n'
  "${COMPOSE[@]}" exec -T db pg_dump -U mastodon -Fc mastodon_production > "$partial/db.dump"
  [[ -s "$partial/db.dump" ]] || die "DB 백업 파일이 비어 있습니다."
  "${COMPOSE[@]}" exec -T db pg_restore --list < "$partial/db.dump" > /dev/null

  printf '이미지 파일 백업 중...\n'
  tar -C "$PROJECT_ROOT/public" -czf "$partial/system.tar.gz" system
  [[ -s "$partial/system.tar.gz" ]] || die "미디어 백업 파일이 비어 있습니다."
  tar -tzf "$partial/system.tar.gz" > /dev/null

  mv "$partial" "$final"
  printf '백업 완료: %s\n' "$final"
}

list_snapshots() {
  local snapshot found=0
  [[ -d "$BACKUP_ROOT" ]] || { printf '백업이 없습니다.\n'; return; }

  shopt -s nullglob
  for snapshot in "$BACKUP_ROOT"/*; do
    if [[ -d "$snapshot" && -f "$snapshot/db.dump" && -f "$snapshot/system.tar.gz" ]]; then
      printf '%s\n' "${snapshot##*/}"
      found=1
    fi
  done
  (( found == 1 )) || printf '백업이 없습니다.\n'
}

validate_snapshot() {
  local snapshot=$1
  [[ -d "$snapshot" && ! -L "$snapshot" ]] || die "지정한 백업이 없습니다."
  [[ -s "$snapshot/db.dump" && ! -L "$snapshot/db.dump" ]] || die "DB 백업 파일이 없습니다."
  [[ -s "$snapshot/system.tar.gz" && ! -L "$snapshot/system.tar.gz" ]] || die "미디어 백업 파일이 없습니다."

  "${COMPOSE[@]}" exec -T db pg_restore --list < "$snapshot/db.dump" > /dev/null ||
    die "DB 백업 파일을 읽을 수 없습니다."
  tar -tzf "$snapshot/system.tar.gz" |
    awk '$0 !~ /^system(\/|$)/ || $0 ~ /(^|\/)\.\.(\/|$)/ { bad = 1 } END { exit bad }' ||
    die "미디어 백업 파일이 손상되었거나 예상하지 않은 경로를 포함합니다."
}

restore_snapshot() {
  local name=$1 snapshot confirmation stage
  [[ "$name" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4}$ ]] || die "백업 이름 형식이 올바르지 않습니다."
  snapshot="$BACKUP_ROOT/$name"
  validate_snapshot "$snapshot"

  printf 'DB와 public/system을 %s 상태로 되돌립니다. 계속하려면 백업 이름을 입력해 주세요: ' "$name"
  IFS= read -r confirmation
  [[ "$confirmation" == "$name" ]] || die "복원을 취소했습니다."

  stop_apps
  printf '복원 전 현재 상태를 추가로 백업합니다.\n'
  make_snapshot

  stage=$(mktemp -d "$PROJECT_ROOT/public/.system-restore.XXXXXXXX")
  "${COMPOSE[@]}" run --rm --no-deps --user 0 \
    --volume "$snapshot:/snapshot:ro" --volume "$stage:/restore" \
    web tar -C /restore -xzf /snapshot/system.tar.gz --same-owner --numeric-owner
  [[ -d "$stage/system" && ! -L "$stage/system" ]] || die "미디어 백업의 system 디렉터리가 올바르지 않습니다."

  db_replace_started=1
  "${COMPOSE[@]}" exec -T db dropdb -U mastodon --force mastodon_production
  "${COMPOSE[@]}" exec -T db createdb -U mastodon -T template0 mastodon_production
  "${COMPOSE[@]}" exec -T db pg_restore -U mastodon --exit-on-error --no-owner --no-acl -d mastodon_production < "$snapshot/db.dump"

  mv "$MEDIA_DIR" "$stage/previous-system"
  if ! mv "$stage/system" "$MEDIA_DIR"; then
    mv "$stage/previous-system" "$MEDIA_DIR" || true
    die "미디어 폴더 교체에 실패했습니다."
  fi

  start_apps
  if ! "${COMPOSE[@]}" run --rm --no-deps --user 0 \
    --volume "$stage:/restore" web rm -rf /restore/previous-system; then
    printf '주의: 이전 미디어 임시 폴더를 삭제하지 못했습니다: %s\n' "$stage" >&2
  elif ! rmdir "$stage"; then
    printf '주의: 미디어 임시 폴더를 삭제하지 못했습니다: %s\n' "$stage" >&2
  fi
  printf '복원 완료: %s\n' "$name"
}

main() {
  local action=${1:-}
  case "$action" in
    list)
      (( $# == 1 )) || { usage; exit 2; }
      list_snapshots
      ;;
    backup|restore)
      if [[ "$action" == backup ]]; then
        (( $# == 1 )) || { usage; exit 2; }
      else
        (( $# == 2 )) || { usage; exit 2; }
      fi
      check_local_storage
      prepare_backup_root
      capture_running_services
      if [[ "$action" == backup ]]; then
        stop_apps
        make_snapshot
        start_apps
      else
        restore_snapshot "$2"
      fi
      ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
