#!/bin/bash
#
# Build script for Proxmox Datacenter Manager on ARM64
# https://github.com/qemus/proxmox-datacenter-arm64

set -eu

function download_package() {
	repo=${1}
	package=${2}
    if [ -n "${5:-}" ]; then
		version_test=("${3}" "${4}")
		dest=${5}
	else
		version_test=('=' "${3}")
		dest=${4}
	fi

	url=$(select_package "${repo}" "${package}" "${version_test[@]}")

	if [ -z "${url}" ]; then
		echo "Error package ${package} in version " "${version_test[@]}" " not found" >&2
		exit 1
	fi

	file="${dest}/${url##*/}"
	if [ -e "${file}" ]; then
		echo "${package} up-to-date" >&2
		echo "${file}"
		return 0
	fi

	echo "${package} downloading...${url}" >&2

    if ! curl -sSfL "${url}" -o "${file}"; then
        echo "Error: failed to download ${package_name} from ${url}" >&2
        return 1
    fi

	echo "${file}"
}

function download_external_package() {
	url=${1}

	file="${PACKAGES}/${url##*/}"

	if [ -e "${file}" ]; then
		echo "${file##*/} up-to-date"
		return
	fi

	echo "Downloading ${file##*/}"

    if ! curl -sSfL "${url}" -o "${file}"; then
        echo "Error: failed to download ${package_name} from ${url}" >&2
        return 1
    fi
}

function get_base() {
	local repo="$1"

	if [[ "${repo}" == "pdm" ]]; then
		echo "${PACKAGES_PDM}"
	elif [[ "${repo}" == "devel" ]]; then
		echo "${PACKAGES_DEVEL}"
	elif [[ "${repo}" == "pve" ]]; then
		echo "${PACKAGES_PVE}"
	else
		echo "Unknown repo ${repo}" >&2
		exit 1
	fi

	return 0
}

function download_package_max_upstream_no_deps() {
	repo=${1}
	package_name=${2}
	max_upstream_version=${3}
	dest=${4}

	url_base=http://download.proxmox.com/debian/${repo}
	packages_target=$(get_base "${repo}")
	version_target=""
	file_target=""
	upstream_target=""

	while IFS=';' read -r name version file depends; do
		[[ "${name}" == "${package_name}" ]] || continue
		[ -n "${version}" ] || continue

		# Some PDM companion packages, such as UI/docs, are versioned separately
		# from the main source package. Use the newest upstream version that is
		# not newer than the requested PDM source version.
		upstream=${version%%-*}
		if ! dpkg --compare-versions "${upstream}" le "${max_upstream_version}"; then
			continue
		fi

		if [ -z "${version_target}" ] || dpkg --compare-versions "${version}" '>>' "${version_target}"; then
			version_target=${version}
			upstream_target=${upstream}
			file_target=${file}
		fi
	done <<<"${packages_target}"

	if [ -z "${file_target}" ]; then
		echo "Error: package ${package_name} not found in ${repo} with upstream <= ${max_upstream_version}" >&2
		echo "Available ${package_name} versions in ${repo}:" >&2
		while IFS=';' read -r name version file depends; do
			[[ "${name}" == "${package_name}" ]] && echo "  ${version}" >&2
		done <<<"${packages_target}"
		return 1
	fi

	if [ "${upstream_target}" != "${max_upstream_version}" ]; then
		echo "Warning: using ${package_name} ${version_target}; requested source upstream is ${max_upstream_version}" >&2
	else
		echo "Using ${package_name} ${version_target}" >&2
	fi

	url=${url_base}/${file_target}
	file="${dest}/${url##*/}"
	if [ -e "${file}" ]; then
		echo "${package_name} ${version_target} up-to-date" >&2
		echo "${file}"
		return 0
	fi

	echo "${package_name} ${version_target} downloading...${url}" >&2

    if ! curl -sSfL "${url}" -o "${file}"; then
        echo "Error: failed to download ${package_name} from ${url}" >&2
        return 1
    fi

	echo "${file}"
}

function download_arch_all_package_satisfying() {
	repo=${1}
	package_name=${2}
	relation=${3}
	required_version=${4}
	dest=${5}

	url_base=http://download.proxmox.com/debian/${repo}
	packages_target=$(get_base "${repo}")
	version_target=""
	file_target=""

	while IFS=';' read -r name version file depends; do
		[[ "${name}" == "${package_name}" ]] || continue
		[ -n "${version}" ] || continue

		# Only auto-download Architecture:all packages. The package lists are
		# amd64 indices, so downloading Architecture:any packages here would
		# accidentally pull amd64 binaries into an ARM64 release.
		[[ "${file##*/}" == *_all.deb ]] || continue

		if [ -n "${relation}" ] && [ -n "${required_version}" ]; then
			dpkg --compare-versions "${version}" "${relation}" "${required_version}" || continue
		fi

		if [ -z "${version_target}" ] || dpkg --compare-versions "${version}" '>>' "${version_target}"; then
			version_target=${version}
			file_target=${file}
		fi
	done <<<"${packages_target}"

	[ -n "${file_target}" ] || return 1

	url=${url_base}/${file_target}
	file="${dest}/${url##*/}"

	if [ -e "${file}" ]; then
		echo "${package_name} ${version_target} up-to-date" >&2
		echo "${file}"
		return 0
	fi

	echo "${package_name} ${version_target} downloading runtime dependency...${url}" >&2
    if ! curl -sSfL "${url}" -o "${file}"; then
        echo "Error: failed to download ${package_name} from ${url}" >&2
        return 1
    fi
    echo "${file}"
}

function download_runtime_arch_all_dependency() {
	package_name=${1}
	relation=${2:-}
	required_version=${3:-}
	dest=${4}

	# Try the project-specific repositories first, then the shared devel repo.
	for repo in pdm pve devel; do
		if file=$(download_arch_all_package_satisfying "${repo}" "${package_name}" "${relation}" "${required_version}" "${dest}" 2>/dev/null); then
			echo "${file}"
			return 0
		fi
	done

	return 1
}

function parse_deb_runtime_dependencies() {
	deb=${1}
	[ -e "${deb}" ] || return 0

	fields="$(dpkg-deb -f "${deb}" Pre-Depends Depends Recommends 2>/dev/null || true)"
	[ -n "${fields}" ] || return 0

	local line dep package_name relation required_version version_re

	while IFS= read -r line; do
		# Use the first alternative. If that alternative is not in a Proxmox
		# repo as Architecture:all, it is simply ignored.
		dep="${line%%|*}"

		# trim whitespace
		dep="${dep#"${dep%%[![:space:]]*}"}"
		dep="${dep%"${dep##*[![:space:]]}"}"
		[ -n "${dep}" ] || continue

		package_name="${dep%% *}"
		package_name="${package_name%%:*}"
		[ -n "${package_name}" ] || continue

		relation=""
		required_version=""

		version_re='\(([^[:space:]]+)[[:space:]]+([^)]*)\)'
		if [[ "${dep}" =~ ${version_re} ]]; then
			relation="${BASH_REMATCH[1]}"
			required_version="${BASH_REMATCH[2]}"
		fi

		printf '%s;%s;%s
' "${package_name}" "${relation}" "${required_version}"
	done < <(printf '%s
' "${fields}" | tr ',' '
')

return 0
}

function download_runtime_arch_all_dependencies() {
	if [ "$#" -eq 0 ]; then
		return 0
	fi

	echo "Resolving runtime dependencies recursively from package metadata"

	local queue=() seen=() deb dep package_name relation required_version downloaded_file key already_seen

	queue=("$@")

	while [ "${#queue[@]}" -gt 0 ]; do
		deb="${queue[0]}"
		queue=("${queue[@]:1}")
		[ -e "${deb}" ] || continue

		while IFS=';' read -r package_name relation required_version; do
			[ -n "${package_name}" ] || continue
			key="${package_name};${relation};${required_version}"

			already_seen=false
			for dep in "${seen[@]}"; do
				if [ "${dep}" = "${key}" ]; then
					already_seen=true
					break
				fi
			done
			${already_seen} && continue
			seen+=("${key}")

			if downloaded_file="$(download_runtime_arch_all_dependency "${package_name}" "${relation}" "${required_version}" "${PACKAGES}" 2>/dev/null)"; then
				[ -e "${downloaded_file}" ] && queue+=("${downloaded_file}")
			fi
		done < <(parse_deb_runtime_dependencies "${deb}")
	done

	return 0
}

function dependency_constraint_from_deb() {
	deb=${1}
	wanted=${2}

	fields="$(dpkg-deb -f "${deb}" Pre-Depends Depends Recommends 2>/dev/null || true)"
	[ -n "${fields}" ] || return 1

	local line dep alt package_name relation required_version version_re
	while IFS= read -r line; do
		# Check every alternative, not only the first one, because packages may use
		# alternatives for helper packages.
		while IFS='|' read -r alt; do
			dep="${alt}"
			dep="${dep#"${dep%%[![:space:]]*}"}"
			dep="${dep%"${dep##*[![:space:]]}"}"
			[ -n "${dep}" ] || continue

			package_name="${dep%% *}"
			package_name="${package_name%%:*}"
			[ "${package_name}" = "${wanted}" ] || continue

			relation=""
			required_version=""
			version_re='\(([^[:space:]]+)[[:space:]]+([^)]*)\)'
			if [[ "${dep}" =~ ${version_re} ]]; then
				relation="${BASH_REMATCH[1]}"
				required_version="${BASH_REMATCH[2]}"
			fi

			printf '%s;%s\n' "${relation}" "${required_version}"
			return 0
		done <<<"${line}"
	done < <(printf '%s\n' "${fields}" | tr ',' '\n')

	return 1
}

function dependency_version() {
	constraint=${1}

	if [ -n "${constraint}" ]; then
		echo "${constraint#*;}"
	fi

	return 0
}

function package_version_satisfying() {
	repo=${1}
	package_name=${2}
	relation=${3:-}
	required_version=${4:-}

	packages_target=$(get_base "${repo}")
	version_target=""
	while IFS=';' read -r name version file depends; do
		[[ "${name}" == "${package_name}" ]] || continue
		[ -n "${version}" ] || continue

		if [ -n "${relation}" ] && [ -n "${required_version}" ]; then
			dpkg --compare-versions "${version}" "${relation}" "${required_version}" || continue
		fi

		if [ -z "${version_target}" ] || dpkg --compare-versions "${version}" '>>' "${version_target}"; then
			version_target=${version}
		fi
	done <<<"${packages_target}"

	[ -n "${version_target}" ] || return 1
	echo "${version_target}"
}

function resolve_commit_for_package_version() {
	version=${1}
	repo_path=${2}
	package_name=${3}

	# BinNMUs such as 1.2.3-1+b1 do not normally appear in source changelogs.
	source_version=${version%%+*}
	upstream=${source_version%%-*}

	for pattern in "${source_version}" "${version}" "${upstream}"; do
		for tag in $(git -C "${repo_path}" tag -l "*${pattern}*" 2>/dev/null); do
			commit=$(git -C "${repo_path}" rev-list -n1 "${tag}" 2>/dev/null || true)
			if [ -n "${commit}" ]; then
				echo "${commit}"
				return 0
			fi
		done
	done

	# Search all Debian changelogs in the repository. Some Proxmox repos contain
	# multiple packages below subdirectories, for example pve-xtermjs/termproxy.
	local changelog commit
	while IFS= read -r changelog; do
		commit=$(git -C "${repo_path}" log --all --format="%H" -1 -S "${package_name} (${source_version}" -- "${changelog}" 2>/dev/null || true)
		[ -n "${commit}" ] && { echo "${commit}"; return 0; }

		commit=$(git -C "${repo_path}" log --all --format="%H" -1 -S "${package_name} (${upstream}" -- "${changelog}" 2>/dev/null || true)
		[ -n "${commit}" ] && { echo "${commit}"; return 0; }
	done < <(git -C "${repo_path}" ls-files '*debian/changelog' 2>/dev/null)

	commit=$(git -C "${repo_path}" log --all --format="%H" -1 --grep="bump version to ${source_version}" 2>/dev/null || true)
	[ -n "${commit}" ] && { echo "${commit}"; return 0; }
	commit=$(git -C "${repo_path}" log --all --format="%H" -1 --grep="bump version to ${upstream}" 2>/dev/null || true)
	[ -n "${commit}" ] && { echo "${commit}"; return 0; }

	return 1
}

function latest_package_version() {
	repo=${1}
	package_name=${2}

	packages_target=$(get_base "${repo}")
	version_target=""
	while IFS=';' read -r name version file depends; do
		[[ "${name}" == "${package_name}" ]] || continue
		[ -n "${version}" ] || continue
		if [ -z "${version_target}" ] || dpkg --compare-versions "${version}" '>>' "${version_target}"; then
			version_target=${version}
		fi
	done <<<"${packages_target}"

	[ -n "${version_target}" ] || return 1
	echo "${version_target}"
}

function download_package_latest() {
	repo=${1}
	package=${2}
	dest=${3}
	version=$(latest_package_version "${repo}" "${package}")
	download_package "${repo}" "${package}" "${version}" "${dest}"
}

function latest_github_release_asset() {
	repo=${1}
	package=${2}
	min_version=${3}

	api_url="https://api.github.com/repos/${repo}/releases"

	curl -sSfL "${api_url}" |
		jq -r --arg package "${package}" '
			.[] as $release |
			$release.assets[] |
			select(.name | test("^" + $package + "_[0-9][^_]*_arm64\\.deb$")) |
			[
				.name,
				($release.tag_name // ""),
				.browser_download_url
			] |
			@tsv
		' |
		while IFS=$'\t' read -r asset tag url; do
			version="$(
				echo "${asset}" |
					sed -E "s/^${package}_([^_]+)_arm64\.deb$/\1/"
			)"

			if dpkg --compare-versions "${version}" ge "${min_version}"; then
				echo "${version};${tag};${url};${asset}"
			fi
		done |
		sort -t ';' -k1,1V |
		tail -n1
}

function github_release_asset_by_tag() {
	repo=${1}
	tag=${2}
	package=${3}

	api_url="https://api.github.com/repos/${repo}/releases/tags/${tag}"

	curl -sSfL "${api_url}" |
		jq -r --arg package "${package}" '
			.assets[]
			| select(.name | test("^" + $package + "_[0-9][^_]*_arm64\\.deb$"))
			| [
				.name,
				.browser_download_url
			]
			| @tsv
		' |
		sort -t '_' -k2,2V |
		tail -n1
}

function git_clone_or_fetch() {
	url=${1}              # url/name.git
	name_git=${url##*/}   # name.git
	name=${name_git%.git} # name

	fallback_url=""

	case "${url}" in
		https://git.proxmox.com/git/*)
			fallback_url="https://github.com/proxmox/${name}.git"
			;;
		https://github.com/proxmox/*)
			fallback_url="https://git.proxmox.com/git/${name}.git"
			;;
	esac

	for repo_url in "${url}" "${fallback_url}"; do
		[ -n "${repo_url}" ] || continue

		if [ ! -d "${name}" ]; then
			rm -rf "${name}.tmp"

			if git clone "${repo_url}" "${name}.tmp"; then
				mv "${name}.tmp" "${name}"
				return 0
			fi

			rm -rf "${name}.tmp"
		else
			if git -C "${name}" remote set-url origin "${repo_url}" &&
				git -C "${name}" fetch --all --tags --prune; then
				return 0
			fi
		fi

		echo "Git operation failed for ${repo_url}" >&2
	done

	echo "Error: failed to clone/fetch ${url}" >&2
	return 1
}

function git_clean_and_checkout() {
	commit_id=${1}
	path=${2}
	path_args=()
	if [[ "${path}" != "" ]]; then
		path_args=("-C" "${path}")
	fi

	git "${path_args[@]}" clean -ffdx
	git "${path_args[@]}" reset --hard
	git "${path_args[@]}" checkout "${commit_id}"
}

resolve_dependency_repo_commit() {
	local source_commit=${1}
	local source_path=${2}
	local dependency_repo_path=${3}
	local dependency_crate=${4:-proxmox-sys}
	local dependency_version commit source_date

	# Read dependency crate version from Cargo.toml at the source commit.
	dependency_version="$(
		git -C "${source_path}" show "${source_commit}:Cargo.toml" 2>/dev/null |
			sed -n "s/.*${dependency_crate}.*version[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" |
			head -1
	)"

	if [ -n "${dependency_version}" ]; then
		# Try to find a matching tag in the dependency repository.
		for tag in $(git -C "${dependency_repo_path}" tag -l "*${dependency_version}*" 2>/dev/null); do
			commit="$(git -C "${dependency_repo_path}" rev-list -n1 "${tag}" 2>/dev/null || true)"
			if [ -n "${commit}" ]; then
				echo "${commit}"
				return 0
			fi
		done
	fi

	# Fall back to newest dependency repo commit at or before source commit date.
	source_date="$(git -C "${source_path}" show -s --format=%ci "${source_commit}" 2>/dev/null || true)"
	if [ -n "${source_date}" ]; then
		commit="$(git -C "${dependency_repo_path}" log --all --format="%H" -1 --before="${source_date}" 2>/dev/null || true)"
		if [ -n "${commit}" ]; then
			echo "${commit}"
			return 0
		fi
	fi

	return 1
}

function load_packages() {
	url=${1}
	curl -sSf -H 'Cache-Control: no-cache' "${url}" |
		gzip -d - |
		awk -F": " '/^(Package|Version|Depends|Filename)/ {
				if($1 == "Package") {
					version="";
					depends="";
					filename="";
					package=$2;
				}
				else if($1 == "Version") {
					version=$2;
				}
				else if($1 == "Depends") {
					depends=$2;
				}
				else if($1 == "Filename") {
					filename=$2;
					print package";"version";"filename";"depends;
				}
			}'
}

function select_package() {
	repo=${1}
	package_name=${2}
	version_test=("${3}" "${4}")
	url_base=http://download.proxmox.com/debian/${repo}

	packages_target=$(get_base "${repo}")
	version_target=0.0
	file_target=

	while IFS= read -r line; do
		name=${line%%;*}
		line=${line##*${name};}

		if [[ "${name}" == "${package_name}" ]]; then
			version=${line%%;*}
			line=${line##*${version};}
			file=${line%%;*}
			line=${line##*${file};}
			depends=${line}
			if dpkg --compare-versions "${version}" "${version_test[@]}" &&
				dpkg --compare-versions "${version}" '>>' "${version_target}"; then
				# Do not pre-filter packages by simulating their dependencies here.
				# The local build root might not yet have all repos/arches enabled,
				# which can make apt satisfy reject an otherwise valid downloadable package.
				version_target=${version}
				file_target=${file}
			fi
		fi
	done <<<"${packages_target}"

	if [ -n "${file_target}" ]; then
		url=${url_base}/${file_target}
		echo "${url}"
	fi

	return 0
}

function set_package_info() {
	if [ "$GITHUB_ACTION" ]; then
		sed -i "s#^Maintainer:.*#Maintainer: Github Action <no-reply@github.com>#" debian/control
		sed -i "s#^Homepage:.*#Homepage: https://github.com/qemus/proxmox-datacenter-arm64#" debian/control
	else
		sed -i "s#^\(Maintainer.*\)\$#\1\nOrigin: https://github.com/qemus/proxmox-datacenter-arm64#" debian/control
	fi

	return 0
}

function repack_deb_as_all() {
  local deb="$1"
  local tmp out

  tmp="$(mktemp -d)"
  out="${deb%_amd64.deb}_all.deb"

  if ! dpkg-deb -R "$deb" "$tmp" >&2; then
    rm -rf "$tmp"
    echo "Error: failed to extract $deb" >&2
    return 1
  fi

  if ! sed -i 's/^Architecture: .*/Architecture: all/' "$tmp/DEBIAN/control"; then
    rm -rf "$tmp"
    echo "Error: failed to modify package architecture for $deb" >&2
    return 1
  fi

  if ! dpkg-deb -b "$tmp" "$out" >&2; then
    rm -rf "$tmp"
    echo "Error: failed to rebuild $out" >&2
    return 1
  fi

  rm -rf "$tmp"

  if ! rm -f "$deb"; then
    echo "Error: failed to remove original package $deb" >&2
    return 1
  fi

  echo "$out"
  return 0
}

file_list=()
function download_release() {
	version=${1:-latest}
	release_url="https://api.github.com/repos/qemus/proxmox-datacenter-arm64/releases/${version}"

	echo "Downloading ${version} released files to ${PACKAGES}"

	mapfile -t download_urls < <(
		curl -sSfL "${release_url}" |
			jq -r '
				.assets[]
				| select(
					.name
					| test(
						"static"
						+ "|dbgsym"
						+ "|pve-headers"
						+ "|proxmox-headers"
						+ "|proxmox-default-headers"
						+ "|proxmox-kernel"
						+ "|proxmox-kernel-helper"
						+ "|proxmox-default-kernel"
						+ "|proxmox-datacenter-manager-meta"
					)
					| not
				)
				| .browser_download_url
			'
	)

	if [ "${#download_urls[@]}" -eq 0 ]; then
		echo "Error: no release assets found for ${version}" >&2
		return 1
	fi

	for download_url in "${download_urls[@]}"; do
		file=$(basename "${download_url}")

		if [ -e "${PACKAGES}/${file}" ]; then
			echo "${file} already exists"
		else
			echo "Downloading ${file}"
            if ! curl -sSfL "${download_url}" -o "${PACKAGES}/${file}"; then
                echo "Error: failed to download release from $download_url" >&2
                return 1
			fi
		fi

		file_list+=("${PACKAGES}/${file}")
	done

	return 0
}

function remove_uninstallable_packages() {

  # Kernel/header/meta packages are not needed for this install and may be
  # uninstallable on ARM64 because their meta dependencies are unavailable.
  
  rm -f "${PACKAGES}"/pve-headers_*.deb
  rm -f "${PACKAGES}"/proxmox-headers-*.deb
  rm -f "${PACKAGES}"/proxmox-default-headers_*.deb
  rm -f "${PACKAGES}"/proxmox-kernel-*.deb
  rm -f "${PACKAGES}"/proxmox-kernel-helper_*.deb
  rm -f "${PACKAGES}"/proxmox-default-kernel_*.deb
  rm -f "${PACKAGES}"/proxmox-datacenter-manager-meta_*.deb

  return 0
}

function install_server() {

	if [ "${#file_list[@]}" -eq 0 ]; then
		echo "Error: no files found to install" >&2
		return 1
	fi

    remove_uninstallable_packages
	mapfile -t file_list < <(find "${PACKAGES}" -maxdepth 1 -name '*.deb' -print | sort)

	if [ "${#file_list[@]}" -eq 0 ]; then
		echo "Error: no installable package files found" >&2
		return 1
	fi

	if ! ${SUDO} apt-get install -y "${file_list[@]}"; then
		echo "Error: failed to install downloaded PDM packages" >&2
		return 1
	fi

	rm -f -- "${file_list[@]}"

	return 0
}

SUDO="${SUDO:-sudo -E}"
SCRIPT=$(realpath "${0}")
BASE=$(dirname "${SCRIPT}")
PACKAGES="${BASE}/packages"
PACKAGES_BUILD="${BASE}/packages_build"
PATCHES="${BASE}/patches"
SOURCES="${BASE}/sources"
LOGFILE="build.log"
PACKAGE_ARCH=$(dpkg-architecture -q DEB_BUILD_ARCH)
HOST_ARCH=$(dpkg-architecture -q DEB_HOST_ARCH)
HOST_CPU=$(dpkg-architecture -q DEB_HOST_GNU_CPU)
HOST_SYSTEM=$(dpkg-architecture -q DEB_HOST_GNU_SYSTEM)
BUILD_PACKAGE="server"
BUILD_PROFILES=""
GITHUB_ACTION=""
packages_install=()

export DEB_HOST_RUST_TYPE=${HOST_CPU}-unknown-${HOST_SYSTEM}

. /etc/os-release

[ ! -d "${PACKAGES}" ] && mkdir -p "${PACKAGES}"

while [ "$#" -ge 1 ]; do
	case "$1" in
    client)
	    BUILD_PACKAGE="client"
		BUILD_PROFILES=${BUILD_PROFILES}",nodoc"
 		[[ ${BUILD_PROFILES} =~ nocheck ]] || BUILD_PROFILES=${BUILD_PROFILES}",nocheck"
 		export DEB_BUILD_OPTIONS="nocheck"
		;;
	cross*)
		if [[ "$1" =~ cross=[0-9.-]+ ]]; then
			PROXMOX_DM_VER="${1#cross=}"
		fi

		HOST_ARCH=arm64
		export DEB_HOST_ARCH=arm64		
		BUILD_PROFILES=${BUILD_PROFILES}",cross"
		[[ ${BUILD_PROFILES} =~ nocheck ]] || BUILD_PROFILES=${BUILD_PROFILES}",nocheck"
		export DEB_BUILD_OPTIONS="nocheck"

		${SUDO} dpkg --add-architecture arm64
		${SUDO} apt update
		${SUDO} apt install -y crossbuild-essential-arm64 pkgconf:arm64 libssl-dev:arm64 nettle-dev:arm64 libudev-dev:arm64 \
		                       libcrypt-dev:arm64 libsystemd-dev:arm64 libacl1-dev:arm64 uuid-dev:arm64 libfuse3-dev:arm64 \
							   libldap2-dev:arm64 libzstd-dev:arm64 libpam0g-dev:arm64 zlib1g-dev:arm64 libapt-pkg-dev:arm64 \
						       jq rsync qemu-user qemu-user-binfmt patchelf binutils-aarch64-linux-gnu

		export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=/usr/bin/aarch64-linux-gnu-gcc
		export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUNNER=qemu-aarch64
		export CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu
		export TARGET=aarch64-unknown-linux-gnu
		export PKG_CONFIG=/usr/bin/aarch64-linux-gnu-pkg-config
		export PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig/
		export CC=/usr/bin/aarch64-linux-gnu-gcc
		export DEB_HOST_MULTIARCH=aarch64-linux-gnu
		export DEB_HOST_RUST_TYPE=aarch64-unknown-linux-gnu
		;;

	install*)
		if [[ "$1" =~ install=[0-9.-]+ ]]; then
			download_release tags/${1/*=/}
		else
			download_release
		fi
		install_server
		exit 0
		;;

	download*)
		if [[ "$1" =~ download=[0-9.-]+ ]]; then
			download_release tags/${1/*=/}
		else
			download_release
		fi
		exit 0
		;;
	github*)
		if [[ "$1" =~ github=[0-9.-]+ ]]; then
			PROXMOX_DM_VER="${1#github=}"
		fi
		GITHUB_ACTION="true"
		;;
	nocheck)
		[[ ${BUILD_PROFILES} =~ nocheck ]] || BUILD_PROFILES=${BUILD_PROFILES}",nocheck"
		export DEB_BUILD_OPTIONS="nocheck"
		;;
	debug)
		exec &> >(tee "${LOGFILE}")
		echo "$@"
		cat /etc/os-release
		rustc -V
		cargo -V
		set -x
		;;
	*)
		echo "usage $0 [client] [cross] [nocheck] [debug] [download] [install]"
		exit 1
		;;
	esac
	shift
done

# Docs are downloaded from the PDM repository below, so never build them locally.
[[ ${BUILD_PROFILES} =~ nodoc ]] || BUILD_PROFILES=${BUILD_PROFILES}",nodoc"
[ -n "${BUILD_PROFILES}" ] && BUILD_PROFILES="--build-profiles=${BUILD_PROFILES#,}"

if [ ! -d "${PATCHES}" ]; then
	echo "Directory ${PATCHES} is missing! Have you cloned the repository?"
	exit 1
fi

[ ! -d "${SOURCES}" ] && mkdir -p "${SOURCES}"
[ ! -d "${PACKAGES_BUILD}" ] && mkdir -p "${PACKAGES_BUILD}"

echo "Download packages list from proxmox devel repository"
PACKAGES_DEVEL=$(load_packages http://download.proxmox.com/debian/devel/dists/trixie/main/binary-amd64/Packages.gz)

echo "Download packages list from PDM repository"
PACKAGES_PDM=$(load_packages \
	http://download.proxmox.com/debian/pdm/dists/trixie/pdm-no-subscription/binary-amd64/Packages.gz)

echo "Download packages list from PVE repository"
PACKAGES_PVE=$(load_packages http://download.proxmox.com/debian/pve/dists/trixie/pve-no-subscription/binary-amd64/Packages.gz)

echo "Download dependencies"
if [ "${BUILD_PACKAGE}" = "server" ]; then
	# Build/runtime helper packages are selected dynamically from the loaded
	# repository metadata, instead of pinning minimum versions in this script.
	download_package_latest pdm pdm-i18n "${PACKAGES}" >/dev/null || true
	libjs_extjs="$(download_package_latest pdm libjs-extjs "${PACKAGES}")"
 	proxmox_widget_toolkit="$(download_package_latest pdm proxmox-widget-toolkit "${PACKAGES}")"
	download_package_latest pdm libproxmox-acme-plugins "${PACKAGES}" >/dev/null || true
	download_runtime_arch_all_dependency proxmox-geojson-data "" "" "${PACKAGES}" >/dev/null || true

	packages_install=(
		"${libjs_extjs}"
		"${proxmox_widget_toolkit}"
		"$(download_package_latest devel proxmox-widget-toolkit-dev "${PACKAGES_BUILD}")"
	)
fi

echo "Install build dependencies"
if [ "${#packages_install[@]}" -gt 0 ]; then
	${SUDO} apt install -y "${packages_install[@]}"
fi

cd "${SOURCES}"

PROXMOX_DM_VER="${PROXMOX_DM_VER:-1.1.6}"
PROXMOX_DM_VER="${PROXMOX_DM_VER%%-*}"
PROXMOX_DM_GIT=""
PROXMOX_GIT=""

pdm_deb="${PACKAGES}/proxmox-datacenter-manager_${PROXMOX_DM_VER}_${HOST_ARCH}.deb"

if [ -e "${pdm_deb}" ]; then
  echo "proxmox-datacenter-manager up-to-date"
  exit 0
fi

git_clone_or_fetch https://git.proxmox.com/git/proxmox.git
git_clone_or_fetch https://git.proxmox.com/git/proxmox-datacenter-manager.git

echo "Resolving commit hashes for version ${PROXMOX_DM_VER}..."

PROXMOX_DM_GIT=$(resolve_commit_for_package_version "${PROXMOX_DM_VER}" proxmox-datacenter-manager proxmox-datacenter-manager) || true
if [ -z "${PROXMOX_DM_GIT}" ]; then
  echo "Error: Could not resolve proxmox-datacenter-manager commit for version ${PROXMOX_DM_VER}" >&2
  exit 1
fi

echo "Using proxmox-datacenter-manager commit: ${PROXMOX_DM_GIT}"

PROXMOX_GIT=$(resolve_dependency_repo_commit "${PROXMOX_DM_GIT}" proxmox-datacenter-manager proxmox proxmox-sys) || true
if [ -z "${PROXMOX_GIT}" ]; then
  echo "Error: Could not resolve proxmox commit for version ${PROXMOX_DM_VER}" >&2
  exit 1
fi

echo "Using Proxmox commit: ${PROXMOX_GIT}"

git_clean_and_checkout ${PROXMOX_GIT} proxmox
git_clean_and_checkout ${PROXMOX_DM_GIT} proxmox-datacenter-manager

# Use the project's Rust toolchain file when present. If the source does not
# ship one, fall back to the currently installed rustup toolchain instead of
# hardcoding a compiler version here.
if [ -f proxmox-datacenter-manager/rust-toolchain.toml ]; then
	cp proxmox-datacenter-manager/rust-toolchain.toml "${BASE}/rust-toolchain.toml"
else
	rust_channel="$(rustc -vV 2>/dev/null | awk '/^release:/ { print $2 }')"

	if [ -n "${CARGO_BUILD_TARGET:-}" ]; then
		rust_target="${CARGO_BUILD_TARGET}"
	else
		rust_target="$(rustc -vV 2>/dev/null | awk '/^host:/ { print $2 }')"
	fi

	cat >"${BASE}/rust-toolchain.toml" <<EOF
[toolchain]
channel = "${rust_channel}"
targets = [ "${rust_target}" ]
EOF
fi

sed -i '/dh-cargo\|cargo:native\|rustc:native\|librust-\|libstd-rust-dev/d' proxmox-datacenter-manager/debian/control
sed -i '/libjs-extjs\|libproxmox-acme-plugins\|libsystemd-dev\|proxmox-widget-toolkit[^-]/d' proxmox-datacenter-manager/debian/control
sed -i 's/\(latexmk\|proxmox-widget-toolkit-dev\|python3-sphinx\)/\1:all/' proxmox-datacenter-manager/debian/control
sed -i 's/^Multi-Arch: .*/Multi-Arch: allowed/' proxmox-datacenter-manager/debian/control

cat >>proxmox-datacenter-manager/debian/rules <<'EOF'

override_dh_builddeb:
	perl -0pi -e 's/^Multi-Arch:[^\n]*(?:\n[ \t].*)*/Multi-Arch: allowed/mg' debian/proxmox-datacenter-manager/DEBIAN/control
	dh_builddeb
EOF

cat >proxmox-datacenter-manager/debian/SOURCE <<EOF
This package was built from:

proxmox-datacenter-manager:
  repository: https://git.proxmox.com/git/proxmox-datacenter-manager.git
  commit: ${PROXMOX_DM_GIT}

proxmox:
  repository: https://git.proxmox.com/git/proxmox.git
  commit: ${PROXMOX_GIT}
EOF

sed -i -E '/^\[patch\.crates-io\][[:space:]]*$/,/^[[:space:]]*\[/s/^#([[:space:]]*[[:alnum:]_-]+[[:space:]]*=[[:space:]]*\{[[:space:]]*path[[:space:]]*=)/\1/' proxmox-datacenter-manager/Cargo.toml
sed -i '/\[patch.crates-io\]/a pbs-api-types = { path = "../proxmox/pbs-api-types" }' proxmox-datacenter-manager/Cargo.toml
sed -i '/\[patch.crates-io\]/a pve-api-types = { path = "../proxmox/pve-api-types" }' proxmox-datacenter-manager/Cargo.toml
sed -i '/\[patch.crates-io\]/a proxmox-base64 = { path = "../proxmox/proxmox-base64" }' proxmox-datacenter-manager/Cargo.toml
if [ -f proxmox/proxmox-deb-version/Cargo.toml ] &&
	! sed -n '/^\[patch\.crates-io\][[:space:]]*$/,/^\[/p' proxmox-datacenter-manager/Cargo.toml | grep -Eq '^[[:space:]]*proxmox-deb-version[[:space:]]*='; then
	sed -i '/\[patch.crates-io\]/a proxmox-deb-version = { path = "../proxmox/proxmox-deb-version" }' proxmox-datacenter-manager/Cargo.toml
fi
sed -i '/\[patch.crates-io\]/a proxmox-disks = { path = "../proxmox/proxmox-disks" }' proxmox-datacenter-manager/Cargo.toml
sed -i '/\[patch.crates-io\]/a proxmox-procfs = { path = "../proxmox/proxmox-procfs" }' proxmox-datacenter-manager/Cargo.toml
sed -i '/\[patch.crates-io\]/a proxmox-rrd-api-types = { path = "../proxmox/proxmox-rrd-api-types" }' proxmox-datacenter-manager/Cargo.toml

patch -p1 -d proxmox-datacenter-manager/ <"${PATCHES}/proxmox-datacenter-manager-build.patch"
patch -p1 -d proxmox-datacenter-manager/ <"${PATCHES}/proxmox-datacenter-manager-fido2-arm.patch"

# Docs are downloaded from the PDM repository, so do not install/build docs locally.
# The nodoc build profile alone does not stop upstream make install from entering docs/.
sed -i '/^[[:space:]]*$(MAKE) -C docs install[[:space:]]*$/d' proxmox-datacenter-manager/Makefile

# Without docs install, the generated manpages are absent. They are shipped by
# the downloaded docs package, so do not let dh_install expect them here.
sed -i '\#usr/share/man/#d' \
	proxmox-datacenter-manager/debian/proxmox-datacenter-manager.install \
	proxmox-datacenter-manager/debian/proxmox-datacenter-manager-client.install

if [[ "${BUILD_PROFILES}" =~ cross ]]; then
	# Add COMPILEDIR override for cross-compilation target in Makefile
	sed -i '/^COMPILEDIR := target\/debug$/,/^endif$/{/^endif$/a \\nifdef CARGO_BUILD_TARGET\nCOMPILEDIR := target/$(CARGO_BUILD_TARGET)/$(if $(filter release,$(BUILD_MODE)),release,debug)\nendif
}' proxmox-datacenter-manager/Makefile

	# Add COMPILEDIR override for cross-compilation target in docs/Makefile
	sed -i '/^COMPILEDIR := \.\.\/target\/debug$/,/^endif$/{/^endif$/a \\nifdef CARGO_BUILD_TARGET\nCOMPILEDIR := ../target/$(CARGO_BUILD_TARGET)/$(if $(filter release,$(BUILD_MODE)),release,debug)\nendif
}' proxmox-datacenter-manager/docs/Makefile

	# Use qemu-aarch64 to run cross-compiled binaries in docs/Makefile
	sed -i 's|\t$(COMPILEDIR)/docgen |\tqemu-aarch64 $(COMPILEDIR)/docgen |' proxmox-datacenter-manager/docs/Makefile
	sed -i 's|\t$< printdoc|\tqemu-aarch64 $< printdoc|' proxmox-datacenter-manager/docs/Makefile

	# Add COMPILEDIR override for cross-compilation target in docs/api-viewer/Makefile
	sed -i '/^COMPILEDIR := \.\.\/\.\.\/target\/debug$/,/^endif$/{/^endif$/a \
ifdef CARGO_BUILD_TARGET\
COMPILEDIR := ../../target/$(CARGO_BUILD_TARGET)/$(if $(filter release,$(BUILD_MODE)),release,debug)\
endif
}' proxmox-datacenter-manager/docs/api-viewer/Makefile

	# Use qemu-aarch64 to run the cross-compiled docgen in docs/api-viewer/Makefile
	sed -i 's|$(COMPILEDIR)/docgen apidata.js|qemu-aarch64 $(COMPILEDIR)/docgen apidata.js|' proxmox-datacenter-manager/docs/api-viewer/Makefile
fi

cd proxmox-datacenter-manager/
set_package_info

if [ "${PACKAGE_ARCH}" != "${HOST_ARCH}" ]; then
  export DEB_BUILD_MAINT_OPTIONS="hardening=+all,-branch"
  export DEB_BUILD_OPTIONS="${DEB_BUILD_OPTIONS:+${DEB_BUILD_OPTIONS} }nostrip"
fi

${SUDO} apt -y build-dep -a${HOST_ARCH} ${BUILD_PROFILES} .

export DEB_VERSION=$(dpkg-parsechangelog -SVersion)
export DEB_VERSION_UPSTREAM=$(dpkg-parsechangelog -SVersion | cut -d- -f1)

echo "Building PDM packages..."
dpkg-buildpackage -a${HOST_ARCH} -B -us -uc ${BUILD_PROFILES}

echo "Downloading UI package..."
ui_deb="$(download_package_max_upstream_no_deps pdm proxmox-datacenter-manager-ui "${DEB_VERSION_UPSTREAM}" "${PACKAGES}")"

if [ "$(dpkg-deb -f "$ui_deb" Architecture)" = "amd64" ]; then
  ui_deb="$(repack_deb_as_all "$ui_deb")" || exit 1
fi

if [ ! -s "$ui_deb" ]; then
  echo "Failed to download UI package!" >&2 && exit 1
fi

echo "Downloading docs package..."
docs_deb="$(download_package_max_upstream_no_deps pdm proxmox-datacenter-manager-docs "${DEB_VERSION_UPSTREAM}" "${PACKAGES}")"
if [ ! -s "$docs_deb" ]; then
  echo "Failed to download Docs package!" >&2 && exit 1
fi

cd ..

shopt -s nullglob
artifacts=(
  proxmox-datacenter-manager{,-dbgsym}_${PROXMOX_DM_VER}_${HOST_ARCH}.*
  proxmox-datacenter-manager-client{,-dbgsym}_${PROXMOX_DM_VER}_${HOST_ARCH}.*
)
shopt -u nullglob

if [ "${#artifacts[@]}" -eq 0 ]; then
  echo "Error: no build artifacts found" >&2
  ls -lh
  exit 1
fi

mv -f "${artifacts[@]}" "${PACKAGES}"

pdm_runtime_debs=(
  "${PACKAGES}/proxmox-datacenter-manager_${PROXMOX_DM_VER}_${HOST_ARCH}.deb"
  "${PACKAGES}/proxmox-datacenter-manager-client_${PROXMOX_DM_VER}_${HOST_ARCH}.deb"
)

for deb in "${pdm_runtime_debs[@]}"; do
	if [ ! -e "${deb}" ]; then
		echo "Error: missing runtime package ${deb}" >&2
		exit 1
	fi
done

download_runtime_arch_all_dependencies \
	"${pdm_runtime_debs[@]}" \
	"${ui_deb}" \
	"${docs_deb}"

[ "${BUILD_PACKAGE}" = "client" ] && exit 0

PVE_XTERMJS_VER="$(latest_package_version pve pve-xtermjs)"

# Download pve-xtermjs first, then use its package metadata to determine which
# proxmox-termproxy version should be downloaded from the PBS ARM64 release.
echo "Using pve-xtermjs package version: ${PVE_XTERMJS_VER}"
if [ ! -e "${PACKAGES}/pve-xtermjs_${PVE_XTERMJS_VER}_all.deb" ]; then
	echo "Downloading Architecture:all pve-xtermjs package"
	pve_xtermjs_deb="$(download_package pve pve-xtermjs "${PVE_XTERMJS_VER}" "${PACKAGES}")"
else
	echo "pve-xtermjs up-to-date"
	pve_xtermjs_deb="${PACKAGES}/pve-xtermjs_${PVE_XTERMJS_VER}_all.deb"
fi

termproxy_constraint="$(dependency_constraint_from_deb "${pve_xtermjs_deb}" proxmox-termproxy || true)"
if [ -n "${termproxy_constraint}" ]; then
	PROXMOX_TERMPROXY_MIN_VERSION="$(dependency_version "${termproxy_constraint}")"
	PROXMOX_TERMPROXY_MIN_VERSION="${PROXMOX_TERMPROXY_MIN_VERSION%-*}"
else
	PROXMOX_TERMPROXY_MIN_VERSION="$(latest_package_version pve proxmox-termproxy)"
	PROXMOX_TERMPROXY_MIN_VERSION="${PROXMOX_TERMPROXY_MIN_VERSION%-*}"
	echo "Warning: pve-xtermjs does not declare proxmox-termproxy dependency; using latest available ${PROXMOX_TERMPROXY_MIN_VERSION}" >&2
fi

if [ -z "${PROXMOX_TERMPROXY_MIN_VERSION}" ]; then
	echo "Could not resolve minimum proxmox-termproxy version" >&2
	exit 1
fi

TERMPROXY_ASSET="$(
	latest_github_release_asset \
		qemus/proxmox-backup-arm64 \
		proxmox-termproxy \
		"${PROXMOX_TERMPROXY_MIN_VERSION}"
)"

if [ -z "${TERMPROXY_ASSET}" ]; then
	echo "Could not find proxmox-termproxy arm64 release >= ${PROXMOX_TERMPROXY_MIN_VERSION}" >&2
	exit 1
fi

PROXMOX_TERMPROXY_VERSION="${TERMPROXY_ASSET%%;*}"
TERMPROXY_ASSET_REST="${TERMPROXY_ASSET#*;}"
PBS_RELEASE_TAG="${TERMPROXY_ASSET_REST%%;*}"
TERMPROXY_ASSET_REST="${TERMPROXY_ASSET_REST#*;}"
TERMPROXY_URL="${TERMPROXY_ASSET_REST%%;*}"
TERMPROXY_FILE="${TERMPROXY_ASSET_REST#*;}"

echo "Resolved proxmox-termproxy:"
echo "  minimum required: ${PROXMOX_TERMPROXY_MIN_VERSION}"
echo "  selected package: ${PROXMOX_TERMPROXY_VERSION}"
echo "  release tag:      ${PBS_RELEASE_TAG}"
echo "  asset file:       ${TERMPROXY_FILE}"

download_external_package "${TERMPROXY_URL}"

JOURNALREADER_ASSET="$(
	github_release_asset_by_tag \
		qemus/proxmox-backup-arm64 \
		"${PBS_RELEASE_TAG}" \
		proxmox-mini-journalreader
)"

if [ -z "${JOURNALREADER_ASSET}" ]; then
	echo "Could not find proxmox-mini-journalreader arm64 asset in PBS release ${PBS_RELEASE_TAG}" >&2
	exit 1
fi

JOURNALREADER_FILE="${JOURNALREADER_ASSET%%$'\t'*}"
JOURNALREADER_URL="${JOURNALREADER_ASSET#*$'\t'}"

echo "Resolved proxmox-mini-journalreader:"
echo "  release tag: ${PBS_RELEASE_TAG}"
echo "  asset file:  ${JOURNALREADER_FILE}"

download_external_package "${JOURNALREADER_URL}"

# Rename platform independent packages to _all.deb
for deb in "${PACKAGES}"/*_amd64.deb; do
  [ -e "$deb" ] || continue
  arch="$(dpkg-deb -f "$deb" Architecture 2>/dev/null || true)"
  [ "$arch" = "all" ] || continue

  fixed="${deb%_amd64.deb}_all.deb"
  mv -f "$deb" "$fixed"
done

# Remove uninstallable packages from output
remove_uninstallable_packages

# Remove debug symbol packages from output directory.
rm -f "${PACKAGES}"/*-dbgsym_*.deb "${PACKAGES}"/*.ddeb
