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
    -V, --venvs              Auto-discover and bundle Python venv packages
        --venv-path PATH     Bundle a specific venv directory (repeatable)
        --no-compress        Skip gzip compression
    -h, --help               Show this help message
Output: {repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]
    or: {repo-name}_{YYYY-MM-DD_HH-MM-SS}.tar[.gz] (with --venvs / --venv-path)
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
		local repo_dir
		repo_dir="$(cd "$1" && pwd)" || true
		name="$(basename "${repo_dir}")"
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
collect_venvs() {
	local repo_path="$1"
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
	if [[ ${#VENV_PATHS[@]} -gt 0 ]]; then
		local venv_path
		for venv_path in "${VENV_PATHS[@]}"; do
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
	fi

	[[ ${#venvs[@]} -eq 0 ]] && return 1

	# Deduplicate by real path
	local unique_venvs=()
	local seen_dirs=()
	local venv
	for venv in "${venvs[@]}"; do
		local venv_real
		venv_real="$(cd "${venv}" && pwd)" || {
			echo "Warning: '${venv}' no longer exists, skipping" >&2
			continue
		}
		local seen=false
		local s
		for s in "${seen_dirs[@]}"; do
			[[ ${s} == "${venv_real}" ]] && seen=true && break
		done
		if [[ ${seen} == false ]]; then
			unique_venvs+=("${venv}")
			seen_dirs+=("${venv_real}")
		fi
	done

	[[ ${#unique_venvs[@]} -eq 0 ]] && return 1

	# Print one path per line
	for venv in "${unique_venvs[@]}"; do
		echo "${venv}"
	done
}
# Export a venv's packages as requirements.txt + wheel cache for offline install.
# Creates a portable snapshot: requirements.txt, wheels/, python_version
export_venv() {
	local venv_path="$1"
	local dest_dir="$2"
	local venv_name="$3"

	# Extract Python version from pyvenv.cfg
	local python_ver
	python_ver="$(sed -n 's/^version *= *//p' "${venv_path}/pyvenv.cfg" | head -1)"
	echo "${python_ver:-unknown}" >"${dest_dir}/python_version"

	# Find pip in the venv
	local pip_cmd=""
	for candidate in "${venv_path}/bin/pip" "${venv_path}/bin/pip3"; do
		if [[ -x ${candidate} ]]; then
			pip_cmd="${candidate}"
			break
		fi
	done

	if [[ -z ${pip_cmd} ]]; then
		echo "  Warning: No pip found in '${venv_name}', writing empty requirements" >&2
		touch "${dest_dir}/requirements.txt"
		return 0
	fi

	# pip freeze — capture installed packages
	echo "  Exporting packages from ${venv_name}..."
	"${pip_cmd}" freeze >"${dest_dir}/requirements.txt"

	# pip download — fetch wheels for offline install
	local req_count
	req_count="$(grep -cvE '^\s*$|^\s*#' "${dest_dir}/requirements.txt" 2>/dev/null || echo 0)"
	if [[ ${req_count} -eq 0 ]]; then
		echo "  No packages to download for ${venv_name}"
		return 0
	fi

	echo "  Downloading ${req_count} package(s) for ${venv_name}..."
	mkdir -p "${dest_dir}/wheels"
	if ! "${pip_cmd}" download -r "${dest_dir}/requirements.txt" -d "${dest_dir}/wheels" 2>/dev/null; then
		echo "  Warning: Some packages could not be downloaded for ${venv_name}" >&2
	fi
}
# Generate a recreate_venvs.sh helper script in the staging directory.
generate_recreate_script() {
	local staging_dir="$1"
	cat >"${staging_dir}/recreate_venvs.sh" <<'RECREATE'
#!/usr/bin/env bash
# Recreate Python virtual environments from exported packages.
#
# Usage: ./recreate_venvs.sh [python-path]
#   python-path  Optional path to Python executable.
#                Defaults to python3 or pythonX based on exported version.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/venvs"

if [[ ! -d "${VENV_DIR}" ]]; then
	echo "Error: No venvs directory found at ${VENV_DIR}" >&2
	exit 1
fi

for venv_export in "${VENV_DIR}"/*/; do
	[[ -d "${venv_export}" ]] || continue

	venv_name="$(basename "${venv_export}")"
	python_ver="$(cat "${venv_export}/python_version" 2>/dev/null || echo "unknown")"
	req_file="${venv_export}/requirements.txt"
	wheels_dir="${venv_export}/wheels"

	echo "=== Recreating venv: ${venv_name} (Python ${python_ver}) ==="

	# Find Python executable
	python_cmd="${1:-}"
	if [[ -z "${python_cmd}" ]]; then
		python_cmd="python${python_ver%%.*}"
		if ! command -v "${python_cmd}" &>/dev/null; then
			python_cmd="python3"
		fi
	fi
	echo "Using: ${python_cmd} ($(${python_cmd} --version 2>&1))"

	"${python_cmd}" -m venv "${venv_name}"

	if [[ -f "${req_file}" ]]; then
		if [[ -d "${wheels_dir}" ]] && [[ -n "$(ls -A "${wheels_dir}" 2>/dev/null)" ]]; then
			echo "Installing from local wheels..."
			"${venv_name}/bin/pip" install --no-index --find-links="${wheels_dir}" -r "${req_file}"
		else
			echo "Installing from PyPI (no local wheels)..."
			"${venv_name}/bin/pip" install -r "${req_file}"
		fi
	fi

	echo "Done: ${venv_name}"
	echo
done

echo "All venvs recreated successfully."
RECREATE
	chmod +x "${staging_dir}/recreate_venvs.sh"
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

	# If venvs requested, export packages and create portable archive
	if [[ ${INCLUDE_VENVS} == true ]] || [[ ${#VENV_PATHS[@]} -gt 0 ]]; then
		local venv_list
		# shellcheck disable=SC2310,SC2312
		if venv_list="$(collect_venvs "${REPO_PATH}")"; then
			# Create staging directory
			local staging
			staging="$(mktemp -d)"
			# shellcheck disable=SC2064
			trap 'rm -rf "${staging}"' EXIT

			# Copy bundle into staging
			cp "${bundle_path}" "${staging}/"

			# Export each venv
			mkdir -p "${staging}/venvs"
			local venv_count=0
			while IFS= read -r venv; do
				[[ -z ${venv-} ]] && continue
				local venv_rel="${venv#"${REPO_PATH}"/}"
				local venv_name="${venv_rel//\//_}"
				[[ -z ${venv_name} || ${venv_name} == "." ]] && venv_name="root"
				mkdir -p "${staging}/venvs/${venv_name}"
				export_venv "${venv}" "${staging}/venvs/${venv_name}" "${venv_name}"
				venv_count=$((venv_count + 1))
			done <<<"${venv_list}"

			# Generate recreate helper script
			generate_recreate_script "${staging}"

			# Package everything into one archive
			local package_path="${bundle_base}.tar"
			echo "Packaging ${venv_count} venv(s) with bundle"
			tar -cf "${package_path}" -C "${staging}" .
			rm -f "${bundle_path}"

			if [[ ${NO_COMPRESS} == false ]]; then
				gzip -f "${package_path}"
				package_path="${package_path}.gz"
			fi
			echo "Package created: ${package_path}"

			# Cleanup staging
			rm -rf "${staging}"
			trap - EXIT
			return 0
		fi
		echo "No venvs found, falling back to bundle-only output"
	fi

	# No venvs — just compress the bundle
	[[ ${NO_COMPRESS} == false ]] && bundle_path=$(compress_bundle "${bundle_path}")
	echo "Bundle created: ${bundle_path}"
}
main "$@"
