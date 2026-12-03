#!/usr/bin/env bash
set -euo pipefail
OUTPUT_DIR="."
INCLUDE_SUBMODULES=false
NO_COMPRESS=false
SET_FILE=""
SET_NAME=""
REPO_PATHS=()
PYPI_SPECS=()
STAGING_DIR=""
usage() {
	cat <<'USAGE'
Usage: git-bundle [OPTIONS]
Bundle one or more git repositories and pinned PyPI source artifacts for
offline analysis.

Options:
    -r, --repo PATH       Path to git repository (repeatable)
        --set FILE        Manifest of repo paths and pypi:name==version entries
                          (one per line; paths support ~ and globs)
        --name NAME       Base name for a set archive (default: manifest name or "repos")
    -o, --output DIR      Output directory (default: current directory)
    -s, --submodules      Include git submodules
        --no-compress     Skip gzip compression
    -h, --help            Show this help message

Output:
    single repo   {repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]
    multiple      {set-name}_{YYYY-MM-DD_HH-MM-SS}.tar.gz
                  containing bundles/, pypi/, manifest.tsv, pypi.tsv, restore.sh
USAGE
}
parse_args() {
	local parsed
	parsed=$(getopt -o "r:o:sh" --long "repo:,set:,name:,output:,submodules,no-compress,help" -n "git-bundle" -- "$@")
	eval set -- "${parsed}"
	while true; do
		case "$1" in
		-r | --repo)
			REPO_PATHS+=("$2")
			shift 2
			;;
		--set)
			SET_FILE="$2"
			shift 2
			;;
		--name)
			SET_NAME="$2"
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
# Expand a path token from a manifest line: handle ~, globs, and plain paths.
# Prints zero or more absolute paths, one per line.
expand_path_token() {
	local token="$1"
	local rest="${token#\~}"
	if [[ ${rest} != "${token}" && ${rest:0:1} == "/" ]]; then
		token="${HOME}${rest}"
	fi
	[[ -z ${token} ]] && return 0
	if [[ ${token} == *[\*\?\[]* ]]; then
		local match
		local found=0
		while IFS= read -r match; do
			found=1
			(cd "${match}" && pwd)
		done < <(compgen -G "${token}" || true)
		[[ ${found} -eq 1 ]] || echo "Warning: manifest pattern matched nothing: ${1}" >&2
	else
		echo "${token}"
	fi
}
# Append every repo path listed in a manifest file.
load_set_file() {
	local file="$1"
	if [[ ! -f ${file} ]]; then
		echo "Error: Set file does not exist: ${file}" >&2
		exit 1
	fi
	local line
	while IFS= read -r line || [[ -n ${line} ]]; do
		line="${line%%#*}"
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[[ -z ${line} ]] && continue
		if [[ ${line} == pypi:* ]]; then
			local spec="${line#pypi:}"
			spec="${spec#"${spec%%[![:space:]]*}"}"
			spec="${spec%"${spec##*[![:space:]]}"}"
			if [[ -z ${spec} ]]; then
				echo "Error: Empty PyPI entry in ${file}" >&2
				exit 1
			fi
			PYPI_SPECS+=("${spec}")
			continue
		fi
		local expansions
		expansions=$(expand_path_token "${line}")
		local expanded
		while IFS= read -r expanded; do
			[[ -n ${expanded} ]] && REPO_PATHS+=("${expanded}")
		done <<<"${expansions}"
	done <"${file}"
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
	local url name abs
	url=$(git -C "$1" config --get remote.origin.url 2>/dev/null || true)
	name="${url##*/}"
	name="${name%.git}"
	if [[ -z ${name} ]]; then
		abs=$(cd "$1" && pwd)
		name=$(basename "${abs}")
	fi
	echo "${name}"
}
get_timestamp() { date '+%Y-%m-%d_%H-%M-%S'; }
is_dirty() {
	local status
	status=$(git -C "$1" status --porcelain 2>/dev/null) || return 1
	[[ -n ${status} ]]
}
require_pypi_tools() {
	if ! command -v curl >/dev/null 2>&1; then
		echo "Error: curl is required for pypi: entries" >&2
		exit 1
	fi
	if ! command -v jq >/dev/null 2>&1; then
		echo "Error: jq is required for pypi: entries" >&2
		exit 1
	fi
}
validate_pypi_specs() {
	local spec name version seen=()
	local seen_spec
	for spec in ${PYPI_SPECS[@]+"${PYPI_SPECS[@]}"}; do
		if [[ ${spec} != *"=="* ]]; then
			echo "Error: PyPI entry must be name==version: pypi:${spec}" >&2
			exit 1
		fi
		name="${spec%%==*}"
		version="${spec#*==}"
		if [[ -z ${name} || -z ${version} || ${version} == *"=="* ]]; then
			echo "Error: PyPI entry must be a single exact pin: pypi:${spec}" >&2
			exit 1
		fi
		if [[ ! ${name} =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
			echo "Error: Invalid PyPI package name: ${name}" >&2
			exit 1
		fi
		if [[ ! ${version} =~ ^[A-Za-z0-9][A-Za-z0-9._+!-]*$ ]]; then
			echo "Error: Invalid PyPI version: ${version}" >&2
			exit 1
		fi
		for seen_spec in ${seen[@]+"${seen[@]}"}; do
			if [[ ${seen_spec} == "${name,,}==${version}" ]]; then
				echo "Error: Duplicate PyPI entry: pypi:${spec}" >&2
				exit 1
			fi
		done
		seen+=("${name,,}==${version}")
	done
}
safe_artifact_name() {
	local name="$1"
	if [[ -z ${name} || ${name} == */* || ${name} == "." || ${name} == ".." ]]; then
		echo "Error: Unsafe artifact filename from PyPI: ${name}" >&2
		exit 1
	fi
}
verify_sha256() {
	local file="$1" expected="$2" actual
	if command -v sha256sum >/dev/null 2>&1; then
		actual=$(sha256sum "${file}" | awk '{print $1}')
	elif command -v shasum >/dev/null 2>&1; then
		actual=$(shasum -a 256 "${file}" | awk '{print $1}')
	else
		echo "Warning: no SHA256 tool available; not verifying ${file}" >&2
		return 0
	fi
	if [[ ${actual} != "${expected}" ]]; then
		echo "Error: SHA256 mismatch for ${file}" >&2
		return 1
	fi
}
# Download the sdist and a wheel for one pypi:name==version entry into pypi_dir.
# Prints a pypi.tsv row and keeps progress messages on stderr.
stage_pypi_package() {
	local spec="$1"
	local pypi_dir="$2"
	local name="${spec%%==*}"
	local version="${spec#*==}"
	local json
	json=$(mktemp "${TMPDIR:-/tmp}/bgit-pypi.XXXXXX")
	local json_url="https://pypi.org/pypi/${name}/${version}/json"
	if ! curl -fsSL "${json_url}" -o "${json}"; then
		echo "Error: Could not fetch PyPI metadata for ${name} ${version}" >&2
		rm -f "${json}"
		exit 1
	fi
	local sdist_file sdist_url sdist_sha wheel_file wheel_url wheel_sha uploaded
	sdist_file=$(jq -r '.urls[] | select(.packagetype == "sdist") | .filename' "${json}" | head -n 1)
	wheel_file=$(jq -r '.urls[] | select(.packagetype == "bdist_wheel" and (.filename | endswith("-py3-none-any.whl"))) | .filename' "${json}" | head -n 1)
	if [[ -z ${wheel_file} ]]; then
		wheel_file=$(jq -r '.urls[] | select(.packagetype == "bdist_wheel") | .filename' "${json}" | head -n 1)
		if [[ -n ${wheel_file} ]]; then
			echo "Warning: ${name} ${version} has no py3-none-any wheel; using ${wheel_file}" >&2
		fi
	fi
	if [[ -z ${sdist_file} || -z ${wheel_file} ]]; then
		echo "Error: ${name} ${version} must publish both an sdist and a wheel" >&2
		rm -f "${json}"
		exit 1
	fi
	safe_artifact_name "${sdist_file}"
	safe_artifact_name "${wheel_file}"
	sdist_url=$(jq -r --arg f "${sdist_file}" '.urls[] | select(.filename == $f) | .url' "${json}" | head -n 1)
	sdist_sha=$(jq -r --arg f "${sdist_file}" '.urls[] | select(.filename == $f) | .digests.sha256' "${json}" | head -n 1)
	uploaded=$(jq -r --arg f "${sdist_file}" '.urls[] | select(.filename == $f) | .upload_time_iso_8601' "${json}" | head -n 1)
	wheel_url=$(jq -r --arg f "${wheel_file}" '.urls[] | select(.filename == $f) | .url' "${json}" | head -n 1)
	wheel_sha=$(jq -r --arg f "${wheel_file}" '.urls[] | select(.filename == $f) | .digests.sha256' "${json}" | head -n 1)
	if [[ -z ${sdist_url} || -z ${wheel_url} || -z ${sdist_sha} || -z ${wheel_sha} ]]; then
		echo "Error: Incomplete PyPI metadata for ${name} ${version}" >&2
		rm -f "${json}"
		exit 1
	fi
	if ! curl -fsSL "${sdist_url}" -o "${pypi_dir}/${sdist_file}"; then
		echo "Error: Could not download ${sdist_file}" >&2
		rm -f "${json}"
		exit 1
	fi
	if ! curl -fsSL "${wheel_url}" -o "${pypi_dir}/${wheel_file}"; then
		echo "Error: Could not download ${wheel_file}" >&2
		rm -f "${json}"
		exit 1
	fi
	verify_sha256 "${pypi_dir}/${sdist_file}" "${sdist_sha}"
	verify_sha256 "${pypi_dir}/${wheel_file}" "${wheel_sha}"
	rm -f "${json}"
	echo "  ${name} ${version} (sdist + wheel)" >&2
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${name}" "${version}" "${sdist_file}" "${wheel_file}" "${sdist_sha}" "${wheel_sha}" "${uploaded}"
}
# Resolve repo paths to absolute form, validate, collapse repeats of the same
# directory, and reject distinct repos that would collide on a bundle name.
resolve_repos() {
	local resolved=()
	local path
	for path in ${REPO_PATHS[@]+"${REPO_PATHS[@]}"}; do
		if [[ ! -d ${path} ]]; then
			echo "Error: Repository path does not exist: ${path}" >&2
			exit 1
		fi
		local abs
		abs="$(cd "${path}" && pwd -P)"
		validate_repo "${abs}"
		local prior
		for prior in ${resolved[@]+"${resolved[@]}"}; do
			[[ ${prior} == "${abs}" ]] && continue 2
		done
		resolved+=("${abs}")
	done
	REPO_PATHS=("${resolved[@]}")
	# A set must produce unique bundle filenames.
	local seen_names=()
	for path in "${REPO_PATHS[@]}"; do
		local name
		name=$(get_repo_name "${path}")
		local prior
		for prior in ${seen_names[@]+"${seen_names[@]}"}; do
			if [[ ${prior} == "${name}" ]]; then
				echo "Error: Duplicate repo name '${name}' in set: ${path}" >&2
				exit 1
			fi
		done
		seen_names+=("${name}")
	done
}
# Write bundles/<repo>.bundle (and submodule bundles) into staging_dir.
stage_repo() {
	local repo="$1"
	local repo_name="$2"
	local bundle_path="$3"
	local bundle_dir
	bundle_dir=$(dirname "${bundle_path}")
	local bundle_file
	bundle_file=$(basename "${bundle_path}")
	local sha branch
	sha=$(git -C "${repo}" rev-parse HEAD)
	branch=$(git -C "${repo}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")
	git -C "${repo}" bundle create "${bundle_path}" --all
	if [[ ${INCLUDE_SUBMODULES} == true ]]; then
		local submodule_path
		while IFS= read -r submodule_path; do
			[[ -z ${submodule_path} ]] && continue
			local sub_name
			sub_name=$(basename "${submodule_path}")
			git -C "${repo}/${submodule_path}" bundle create "${bundle_dir}/${repo_name}.${sub_name}.bundle" --all
		done < <(git -C "${repo}" config --file .gitmodules --get-regexp path 2>/dev/null | awk '{print $2}' || true)
	fi
	printf '%s\t%s\t%s\t%s\n' "${repo_name}" "${bundle_file}" "${sha}" "${branch}"
}
# Emit the restore script that clones every bundled repo into a destination.
generate_restore_script() {
	local staging_dir="$1"
	cat >"${staging_dir}/restore.sh" <<'RESTORE'
#!/usr/bin/env bash
# Restore repositories from this bundle set.
# Usage: ./restore.sh [destination-dir]   (default: current directory)
set -euo pipefail

SET_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLES="${SET_DIR}/bundles"
MANIFEST="${SET_DIR}/manifest.tsv"
PYPI_MANIFEST="${SET_DIR}/pypi.tsv"
PYPI_DIR="${SET_DIR}/pypi"
DEST="${1:-.}"

if [[ ! -f ${MANIFEST} ]]; then
	echo "Error: Missing manifest: ${MANIFEST}" >&2
	exit 1
fi

mkdir -p "${DEST}"
restored=0
skipped=0
while IFS=$'\t' read -r repo bundle sha branch; do
	[[ ${repo} == "repo" ]] && continue
	if [[ -e ${DEST}/${repo} ]]; then
		echo "Skipping ${repo}: ${DEST}/${repo} already exists"
		skipped=$((skipped + 1))
		continue
	fi
	if [[ ! -f ${BUNDLES}/${bundle} ]]; then
		echo "Error: Missing bundle for ${repo}: ${BUNDLES}/${bundle}" >&2
		exit 1
	fi
	git clone --quiet "${BUNDLES}/${bundle}" "${DEST}/${repo}"
	if [[ ${branch} != "HEAD" ]]; then
		# Land on the recorded branch name, pinned to the recorded sha.
		git -C "${DEST}/${repo}" checkout --quiet -B "${branch}" "${sha}"
	else
		git -C "${DEST}/${repo}" checkout --quiet "${sha}"
	fi
	echo "Restored ${repo} @ ${sha:0:10} (${branch})"
	restored=$((restored + 1))
done <"${MANIFEST}"

if [[ -f ${PYPI_MANIFEST} ]]; then
	while IFS=$'\t' read -r name version sdist wheel sdist_sha wheel_sha uploaded; do
		[[ ${name} == "#name" ]] && continue
		target="${DEST}/${name}-${version}"
		if [[ -e ${target} ]]; then
			echo "Skipping ${name} ${version}: ${target} already exists"
			skipped=$((skipped + 1))
			continue
		fi
		if [[ ! -f ${PYPI_DIR}/${sdist} || ! -f ${PYPI_DIR}/${wheel} ]]; then
			echo "Error: Missing PyPI artifact for ${name} ${version}" >&2
			exit 1
		fi
		mkdir -p "${target}"
		tar -xzf "${PYPI_DIR}/${sdist}" -C "${target}"
		top="${target}/${name}-${version}"
		if [[ ! -d ${top} ]]; then
			top=$(find "${target}" -mindepth 1 -maxdepth 1 -type d | head -n 1)
		fi
		if [[ -n ${top} && -d ${top} ]]; then
			shopt -s dotglob
			mv "${top}"/* "${target}"/
			rmdir "${top}"
			shopt -u dotglob
		fi
		mkdir -p "${target}/dist"
		cp "${PYPI_DIR}/${wheel}" "${target}/dist/"
		git -C "${target}" init -q
		git -C "${target}" add -A
		git -C "${target}" add -f "dist/${wheel}"
		if [[ -n ${uploaded} ]]; then
			GIT_AUTHOR_DATE="${uploaded}" GIT_COMMITTER_DATE="${uploaded}" \
				git -C "${target}" -c user.name=bgit -c user.email=bgit@localhost \
				commit -qm "Import ${name} ${version} from PyPI"
		else
			git -C "${target}" -c user.name=bgit -c user.email=bgit@localhost \
				commit -qm "Import ${name} ${version} from PyPI"
		fi
		echo "Extracted ${name} ${version} (${sdist})"
		restored=$((restored + 1))
	done <"${PYPI_MANIFEST}"
fi

echo "Restored ${restored} item(s), skipped ${skipped}."
RESTORE
	chmod +x "${staging_dir}/restore.sh"
}
create_set_archive() {
	local set_name="$1"
	local timestamp="$2"
	local staging_dir
	staging_dir=$(mktemp -d "${TMPDIR:-/tmp}/bgit.XXXXXX")
	STAGING_DIR="${staging_dir}"
	trap 'rm -rf "${STAGING_DIR}"' EXIT
	mkdir -p "${staging_dir}/bundles"

	local summary="${#REPO_PATHS[@]} repo(s)"
	if [[ ${#PYPI_SPECS[@]} -gt 0 ]]; then
		summary="${summary}, ${#PYPI_SPECS[@]} PyPI package(s)"
	fi
	echo "Creating bundle set: ${set_name} (${summary})"
	local manifest="${staging_dir}/manifest.tsv"
	printf 'repo\tbundle\tsha\tbranch\n' >"${manifest}"
	local path
	for path in "${REPO_PATHS[@]}"; do
		local repo_name
		repo_name=$(get_repo_name "${path}")
		echo "  ${repo_name} (${path})"
		stage_repo "${path}" "${repo_name}" "${staging_dir}/bundles/${repo_name}.bundle" >>"${manifest}"
		# shellcheck disable=SC2310
		if is_dirty "${path}"; then
			echo "    Note: ${repo_name} has uncommitted changes (not included in bundle)"
		fi
	done

	if [[ ${#PYPI_SPECS[@]} -gt 0 ]]; then
		mkdir -p "${staging_dir}/pypi"
		local pypi_manifest="${staging_dir}/pypi.tsv"
		printf '#name\tversion\tsdist\twheel\tsdist_sha256\twheel_sha256\tuploaded\n' >"${pypi_manifest}"
		local spec
		for spec in "${PYPI_SPECS[@]}"; do
			echo "  pypi:${spec}"
			stage_pypi_package "${spec}" "${staging_dir}/pypi" >>"${pypi_manifest}"
		done
	fi

	generate_restore_script "${staging_dir}"

	local archive="${OUTPUT_DIR}/${set_name}_${timestamp}.tar.gz"
	if [[ ${NO_COMPRESS} == true ]]; then
		archive="${OUTPUT_DIR}/${set_name}_${timestamp}.tar"
		tar -cf "${archive}" -C "${staging_dir}" .
	else
		tar -czf "${archive}" -C "${staging_dir}" .
	fi
	local repo_list
	repo_list=$(awk 'NR > 1 { printf "%s ", $1 }' "${manifest}")
	local pypi_list=""
	if [[ -f ${staging_dir}/pypi.tsv ]]; then
		pypi_list=$(awk 'NR > 1 { printf "%s==%s ", $1, $2 }' "${staging_dir}/pypi.tsv")
	fi
	trap - EXIT
	rm -rf "${staging_dir}"
	STAGING_DIR=""
	echo "Bundle set created: ${archive}"
	if [[ -n ${repo_list} ]]; then
		echo "  Repos: ${repo_list}"
	fi
	if [[ -n ${pypi_list} ]]; then
		echo "  PyPI: ${pypi_list}"
	fi
	echo "  Restore: tar xf $(basename "${archive}") && ./restore.sh ./repos"
}
create_single_bundle() {
	local repo="$1"
	local timestamp="$2"
	local repo_name
	repo_name=$(get_repo_name "${repo}")
	echo "Creating bundle for: ${repo_name}"
	local bundle_path="${OUTPUT_DIR}/${repo_name}_${timestamp}.bundle"
	stage_repo "${repo}" "${repo_name}" "${bundle_path}" >/dev/null
	# shellcheck disable=SC2310
	if is_dirty "${repo}"; then
		echo "  Note: ${repo_name} has uncommitted changes (not included in bundle)"
	fi
	if [[ ${NO_COMPRESS} == false ]]; then
		gzip -f "${bundle_path}"
		bundle_path="${bundle_path}.gz"
	fi
	echo "Bundle created: ${bundle_path}"
}
main() {
	parse_args "$@"
	if [[ -n ${SET_NAME} && ${SET_NAME} == */* ]]; then
		echo "Error: --name must not contain '/': ${SET_NAME}" >&2
		exit 1
	fi
	[[ -n ${SET_FILE} ]] && load_set_file "${SET_FILE}"
	if [[ -n ${SET_FILE} && ${#REPO_PATHS[@]} -eq 0 && ${#PYPI_SPECS[@]} -eq 0 ]]; then
		echo "Error: Set file matched no repositories or PyPI packages: ${SET_FILE}" >&2
		exit 1
	fi
	if [[ ${#REPO_PATHS[@]} -eq 0 && ${#PYPI_SPECS[@]} -eq 0 ]]; then
		REPO_PATHS=(".")
	fi
	validate_output_dir
	if [[ ${#PYPI_SPECS[@]} -gt 0 ]]; then
		require_pypi_tools
		validate_pypi_specs
	fi
	if [[ ${#REPO_PATHS[@]} -gt 0 ]]; then
		resolve_repos
	fi
	local timestamp
	timestamp=$(get_timestamp)

	if [[ -n ${SET_FILE} || ${#REPO_PATHS[@]} -gt 1 || ${#PYPI_SPECS[@]} -gt 0 ]]; then
		local set_name="${SET_NAME}"
		if [[ -z ${set_name} ]]; then
			if [[ -n ${SET_FILE} ]]; then
				set_name=$(basename "${SET_FILE}")
				set_name="${set_name%.*}"
			else
				set_name="repos"
			fi
		fi
		create_set_archive "${set_name}" "${timestamp}"
	else
		create_single_bundle "${REPO_PATHS[0]}" "${timestamp}"
	fi
}
main "$@"
