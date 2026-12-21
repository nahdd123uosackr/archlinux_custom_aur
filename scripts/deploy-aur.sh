#!/usr/bin/env bash
# AUR push (CI/로컬 공용)
#
# CI에서는 워크플로가 secret AUR_SSH_PRIVATE_KEY를 파일로 풀어 AUR_KEY로 넘긴다.
# 로컬에서는 ~/.ssh/aur (AUR 계정에 등록한 키)를 쓴다. 키 값 자체는 어디에도 출력하지 않는다.
#
# 사용법:
#   scripts/deploy-aur.sh              # AUR과 다른 패키지만 push (멱등: 이미 같으면 아무것도 안 함)
#   scripts/deploy-aur.sh --dry-run    # 무엇이 바뀔지 확인
#
# 환경변수:
#   AUR_KEY    SSH 키 경로 (기본: ~/.ssh/aur)
#   AUR_ROOT   AUR 체크아웃 디렉터리 (기본: ~/.cache/aur-push)
#   SKIP_PULL  1이면 미러 저장소 pull 생략 (CI에서는 자동 생략)
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
AUR_KEY=${AUR_KEY:-$HOME/.ssh/aur}
AUR_ROOT=${AUR_ROOT:-$HOME/.cache/aur-push}
DRY_RUN=0
[[ ${1:-} == --dry-run ]] && DRY_RUN=1

# 빈 파일(secret 미등록 시 워크플로가 만든 파일 등)도 여기서 걸러낸다.
if [[ ! -s ${AUR_KEY} ]]; then
  echo "::error::SSH 키가 없거나 비어 있습니다: ${AUR_KEY}" >&2
  echo "CI라면 저장소 secret AUR_SSH_PRIVATE_KEY 등록 여부를 확인하세요." >&2
  exit 1
fi
if ! ssh-keygen -y -P '' -f "${AUR_KEY}" >/dev/null 2>&1; then
  echo "::error::SSH 키를 읽을 수 없습니다 (형식 오류 또는 암호 걸린 키): ${AUR_KEY}" >&2
  exit 1
fi
export GIT_SSH_COMMAND="ssh -i ${AUR_KEY} -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new"

# 인증을 먼저 확인한다. 여기서 실패하면 clone 실패를 '신규 패키지'로 오인하지 않는다.
if ! ssh -i "${AUR_KEY}" -o IdentitiesOnly=yes -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
      aur@aur.archlinux.org help >/dev/null 2>&1; then
  echo "::error::AUR SSH 인증 실패: 이 키의 공개키가 AUR 계정에 등록됐는지 확인하세요." >&2
  exit 1
fi

# 1) 미러 저장소 최신화.
# CI 체크아웃은 detached HEAD라 pull이 실패하므로 건너뛴다.
# (CI 워크스페이스는 방금 커밋·push한 상태 그대로라 pull이 필요 없다.)
# 로컬에서도 브랜치+upstream이 있을 때만 pull한다.
if [[ ${SKIP_PULL:-0} != 1 && -z ${CI:-} ]] \
   && git -C "${REPO_DIR}" symbolic-ref -q HEAD >/dev/null \
   && git -C "${REPO_DIR}" rev-parse -q --verify '@{upstream}' >/dev/null; then
  git -C "${REPO_DIR}" pull --ff-only --quiet || { echo "pull 실패: ${REPO_DIR}" >&2; exit 1; }
fi

changed=0
failures=0
mkdir -p "${AUR_ROOT}"

# PKGBUILD에서 epoch:pkgver-pkgrel 문자열을 뽑는다.
pkg_version() {
  local epoch ver rel
  epoch=$(sed -n 's/^epoch=//p' "$1" | head -1)
  ver=$(sed -n 's/^pkgver=//p' "$1" | head -1)
  rel=$(sed -n 's/^pkgrel=//p' "$1" | head -1)
  [[ -n ${epoch} ]] && printf '%s:' "${epoch}"
  printf '%s-%s' "${ver}" "${rel:-1}"
}

shopt -s nullglob
for pkgdir in "${REPO_DIR}"/*/; do
  [[ -f ${pkgdir}PKGBUILD ]] || continue
  pkgbase=$(sed -n 's/^pkgbase = //p' "${pkgdir}.SRCINFO" 2>/dev/null | head -1)
  [[ -z ${pkgbase} ]] && pkgbase=$(basename "${pkgdir}")

  aur_dir="${AUR_ROOT}/${pkgbase}"
  new_pkg=0
  if [[ -d ${aur_dir}/.git ]]; then
    git -C "${aur_dir}" pull --ff-only --quiet || true
  elif ! git clone --quiet "ssh://aur@aur.archlinux.org/${pkgbase}.git" "${aur_dir}" 2>/dev/null; then
    # AUR은 빈 저장소를 미리 만들어 주지 않는다. 최초 push가 곧 패키지 등록이다.
    # (위에서 인증을 확인했으므로 clone 실패는 미등록 패키지로 본다.)
    new_pkg=1
    rm -rf "${aur_dir}"
    git init --quiet -b master "${aur_dir}"
    git -C "${aur_dir}" remote add origin "ssh://aur@aur.archlinux.org/${pkgbase}.git"
  fi

  # 커밋 identity가 없으면 채운다 (CI는 전역 설정이 있지만 로컬 신규 clone 대비).
  git -C "${aur_dir}" config user.name >/dev/null 2>&1 \
    || git -C "${aur_dir}" config user.name "aur-bot"
  git -C "${aur_dir}" config user.email >/dev/null 2>&1 \
    || git -C "${aur_dir}" config user.email "aur-bot@users.noreply.github.com"

  # .SRCINFO 일치 검증 후 복사
  if ! diff -q "${pkgdir}PKGBUILD" "${aur_dir}/PKGBUILD" >/dev/null 2>&1 \
     || ! diff -q "${pkgdir}.SRCINFO" "${aur_dir}/.SRCINFO" >/dev/null 2>&1; then
    ver=$(sed -n 's/^pkgver=//p' "${pkgdir}PKGBUILD")
    rel=$(sed -n 's/^pkgrel=//p' "${pkgdir}PKGBUILD")
    echo "변경 감지: ${pkgbase} ${ver}-${rel}"

    # 미러 버전이 AUR보다 낮으면(버전 기록을 되돌린 경우 등) AUR이 다운그레이드
    # push를 거부한다. 그 패키지만 건너뛰고 나머지는 계속 배포한다.
    if (( ! new_pkg )) && [[ -f ${aur_dir}/PKGBUILD ]] && command -v vercmp >/dev/null; then
      mirror_ver=$(pkg_version "${pkgdir}PKGBUILD")
      aur_ver=$(pkg_version "${aur_dir}/PKGBUILD")
      if [[ $(vercmp "${mirror_ver}" "${aur_ver}") -lt 0 ]]; then
        echo "::warning::${pkgbase}: 미러 ${mirror_ver} < AUR ${aur_ver} 라 다운그레이드를 건너뜁니다. 미러 버전을 AUR 이상으로 맞추세요."
        continue
      fi
    fi

    if (( DRY_RUN )); then
      if (( new_pkg )); then
        echo "  (AUR 최초 등록 예정: ${pkgbase})"
      else
        diff -u "${aur_dir}/PKGBUILD" "${pkgdir}PKGBUILD" || true
      fi
      changed=1
      continue
    fi

    cp "${pkgdir}PKGBUILD" "${pkgdir}.SRCINFO" "${aur_dir}/"
    git -C "${aur_dir}" add PKGBUILD .SRCINFO
    if (( new_pkg )); then
      git -C "${aur_dir}" commit -q -m "Initial import: ${pkgbase} ${ver}-${rel}"
    else
      git -C "${aur_dir}" commit -q -m "upgpkg: ${pkgbase} ${ver}-${rel}"
    fi
    # upstream이 없는 신규 저장소에서도 되도록 대상 브랜치를 명시한다.
    # 한 패키지 push가 실패해도 나머지 패키지 배포는 계속하고, 마지막에 실패로 끝낸다.
    if git -C "${aur_dir}" push -q origin HEAD:master; then
      if (( new_pkg )); then
        echo "AUR 최초 등록 완료: ${pkgbase} ${ver}-${rel}"
      else
        echo "AUR push 완료: ${pkgbase} ${ver}-${rel}"
      fi
      changed=1
    else
      echo "::error::${pkgbase} AUR push 실패 (${ver}-${rel})" >&2
      failures=$((failures + 1))
    fi
  fi
done

(( changed )) || echo "AUR에 반영할 변경 없음"
if (( failures )); then
  echo "${failures}개 패키지 배포 실패" >&2
  exit 1
fi
