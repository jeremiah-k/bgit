#!/usr/bin/env bash
set -euo pipefail
DEFAULT_OUTPUT="."
REPO_PATH="."
OUTPUT_DIR="${DEFAULT_OUTPUT}"
INCLUDE_SUBMODULES=false
NO_COMPRESS=false
INCLUDE_VENVS=false
VENV_PATHS=()
usage() {
	cat <<'USAGE'
Usage: git-bundle [OPTIONS]
Create a compressed git bundle for offline analysis.
Options:
    -r, --repo PATH          Path to git repository (default: current directory)
    -o, --output DIR         Output directory (default: ~/tmp/dev)
    -s, --submodules         Include git submodules
    -V, --venvs              Auto-discover and bundle Python venvs
        --venv-path PATH     Bundle a specific venv directory (repeatable)
        --no-compress        Skip gzip compression
    -h, --help               Show this help message
Output: {repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]
        {repo-name}_{YYYY-MM-DD_HH-MM-SS}_{venv-name}.tar[.gz]
USAGE
}
parse_args() {
	parsed=$(getopt -o "r:o:sVh" --long "repo:,output:,submodules,venvs,venv-path:,no-compress,help" -n "git-bundle" -- "$@")
	eval set -- "${parsed}"
	while true; do
		case "$1" in
		-r | --repo)
			REPO_PATH="$2"
			shift 2
			;;
		-o | --output)
			OUTPUT_DIR="$2"
			shift 2
			;;
		-s | --submodules)
			INCLUDE_SUBMODULES=true
			shift
			;;
		-V | --venvs)
			INCLUDE_VENVS=true
			shift
			;;
		--venv-path)
			VENV_PATHS+=("$2")
			shift 2
			;;
		--no-compress)
			NO_COMPRESS=true
			shift
			;;
		-h | --help)
			usage
			exit 0
			;;
		--)
			shift
			break
			;;
		*)
			echo "Error: Unknown option: $1" >&2
			usage >&2
			exit 1
			;;
		esac
	done
}
validate_repo() {
	if [[ ! -d "$1/.git" ]] && ! git -C "$1" rev-parse --git-dir &>/dev/null; then
		echo "Error: Not a git repository: $1" >&2
		exit 1
	fi
}
validate_output_dir() {
	if [[ ! -d ${OUTPUT_DIR} ]]; then
		echo "Error: Output directory does not exist: ${OUTPUT_DIR}" >&2
		exit 1
	fi
}
get_repo_name() {
	local name
	name=$(git -C "$1" config --get remote.origin.url 2>/dev/null | sed 's/.*\///' | sed 's/\.git$//' || true)
	if [[ -z ${name} ]]; then
		name=$(basename "$(cd "$1" && pwd)")
	fi
	echo "${name}"
}
get_timestamp() { date '+%Y-%m-%d_%H-%M-%S'; }
is_venv() {
	local dir="$1"
	[[ -f "${dir}/pyvenv.cfg" ]] || return 1
	grep -q '^home *= *' "${dir}/pyvenv.cfg" 2>/dev/null
}
discover_venvs() {
	local root="$1"
	find "${root}" \
		-maxdepth 5 \
		-type f \
		-name "pyvenv.cfg" \
		-not -path "*/.git/*" \
		-not -path "*/node_modules/*" \
		-exec dirname {} \; 2>/dev/null |
		sort -u
}
create_bundle() {
	git -C "$1" bundle create "$2" --all
	if [[ ${INCLUDE_SUBMODULES} == true ]]; then
		while IFS= read -r submodule_path; do
			[[ -z ${submodule_path} ]] && continue
			local sub_bundle
			sub_bundle="${2%.bundle}_$(basename "${submodule_path}").bundle"
			git -C "$1/${submodule_path}" bundle create "${sub_bundle}" --all
		done < <(git -C "$1" config --file .gitmodules --get-regexp path 2>/dev/null | awk '{print $2}' || true)
	fi
}
compress_bundle() {
	gzip -f "$1"
	echo "${1}.gz"
}
bundle_venvs() {
	local repo_path="$1"
	local bundle_base="$2"
	local venvs=()

	# Collect auto-discovered venvs
	if [[ ${INCLUDE_VENVS} == true ]]; then
		local discovered
		discovered="$(discover_venvs "${repo_path}")"
		while IFS= read -r venv_dir; do
			[[ -z ${venv_dir-} ]] && continue
			# shellcheck disable=SC2310
			if is_venv "${venv_dir}"; then
				venvs+=("${venv_dir}")
			fi
		done <<<"${discovered}"
	fi

	# Collect explicitly specified venvs
	local venv_path
	for venv_path in ${VENV_PATHS[@]+"${VENV_PATHS[@]}"}; do
		local resolved
		if [[ ${venv_path} != /* ]]; then
			resolved="${repo_path}/${venv_path}"
		else
			resolved="${venv_path}"
		fi
		# shellcheck disable=SC2310
		if is_venv "${resolved}"; then
			venvs+=("${resolved}")
		else
			echo "Warning: '${venv_path}' is not a valid venv (missing pyvenv.cfg with 'home' key), skipping" >&2
		fi
	done

	[[ ${#venvs[@]} -eq 0 ]] && return 0

	# Deduplicate by real path
	local unique_venvs=()
	local seen_dirs=()
	local venv
	for venv in ${venvs[@]+"${venvs[@]}"}; do
		local venv_real
		venv_real="$(cd "${venv}" && pwd)"
		local seen=false
		local s
		for s in ${seen_dirs[@]+"${seen_dirs[@]}"}; do
			[[ ${s} == "${venv_real}" ]] && seen=true && break
		done
		if [[ ${seen} == false ]]; then
			unique_venvs+=("${venv}")
			seen_dirs+=("${venv_real}")
		fi
	done

	for venv in ${unique_venvs[@]+"${unique_venvs[@]}"}; do
		local venv_rel_path="${venv#"${repo_path}"/}"
		local venv_name="${venv_rel_path//\//_}"
		venv_name="${venv_name#/}"
		[[ -z ${venv_name} || ${venv_name} == "." ]] && venv_name="root"
		local venv_archive="${bundle_base}_${venv_name}.tar"
		echo "Bundling venv: ${venv_name}"
		tar -cf "${venv_archive}" --exclude='__pycache__' -C "$(dirname "${venv}")" "$(basename "${venv}")"
		if [[ ${NO_COMPRESS} == false ]]; then
			gzip -f "${venv_archive}"
			venv_archive="${venv_archive}.gz"
		fi
		echo "Venv bundled: ${venv_archive}"
	done
}
main() {
	parse_args "$@"
	REPO_PATH=$(cd "${REPO_PATH}" && pwd)
	validate_repo "${REPO_PATH}"
	validate_output_dir
	local repo_name
	repo_name=$(get_repo_name "${REPO_PATH}")
	local timestamp
	timestamp=$(get_timestamp)
	local bundle_path="${OUTPUT_DIR}/${repo_name}_${timestamp}.bundle"
	local bundle_base="${bundle_path%.bundle}"
	echo "Creating bundle for: ${repo_name}"
	create_bundle "${REPO_PATH}" "${bundle_path}"
	[[ ${NO_COMPRESS} == false ]] && bundle_path=$(compress_bundle "${bundle_path}")
	echo "Bundle created: ${bundle_path}"

	# Bundle venvs if requested
	if [[ ${INCLUDE_VENVS} == true ]] || [[ ${#VENV_PATHS[@]} -gt 0 ]]; then
		bundle_venvs "${REPO_PATH}" "${bundle_base}"
	fi
}
main "$@"
