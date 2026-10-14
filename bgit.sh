#!/usr/bin/env bash
set -euo pipefail
OUTPUT_DIR="."
INCLUDE_SUBMODULES=false
NO_COMPRESS=false
SET_FILE=""
SET_NAME=""
REPO_PATHS=()
STAGING_DIR=""
usage() {
	cat <<'USAGE'
Usage: git-bundle [OPTIONS]
Bundle one or more git repositories for offline analysis.

Options:
    -r, --repo PATH       Path to git repository (repeatable)
        --set FILE        Manifest listing repo paths (one per line, globs allowed)
        --name NAME       Base name for a set archive (default: manifest name or "repos")
    -o, --output DIR      Output directory (default: current directory)
    -s, --submodules      Include git submodules
        --no-compress     Skip gzip compression
    -h, --help            Show this help message

Output:
    single repo   {repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]
    multiple      {set-name}_{YYYY-MM-DD_HH-MM-SS}.tar.gz
                  containing bundles/<repo>.bundle, manifest.tsv, restore.sh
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

echo "Restored ${restored} repo(s), skipped ${skipped}."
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

	echo "Creating bundle set: ${set_name} (${#REPO_PATHS[@]} repo(s))"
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
	trap - EXIT
	rm -rf "${staging_dir}"
	STAGING_DIR=""
	echo "Bundle set created: ${archive}"
	echo "  Repos: ${repo_list}"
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
	if [[ -n ${SET_FILE} && ${#REPO_PATHS[@]} -eq 0 ]]; then
		echo "Error: Set file matched no repositories: ${SET_FILE}" >&2
		exit 1
	fi
	if [[ ${#REPO_PATHS[@]} -eq 0 ]]; then
		REPO_PATHS=(".")
	fi
	validate_output_dir
	resolve_repos
	local timestamp
	timestamp=$(get_timestamp)

	if [[ -n ${SET_FILE} || ${#REPO_PATHS[@]} -gt 1 ]]; then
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
